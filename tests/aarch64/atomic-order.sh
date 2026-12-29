#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu )

# Match within one function so an operation elsewhere cannot mask a wrong order.
check_op() {
    if ! grep -Eq "[[:space:]]$2([[:space:]]|$)" "$tmp/$1.s"; then
        cat "$tmp/$1.s" >&2
        echo "missing $2 in $1" >&2
        exit 1
    fi
}
for march in armv8-a armv8.2-a; do
    "${target[@]}" -O2 -march="$march" -c tests/aarch64/atomic-order.c -o "$tmp/order.o"
    test -z "$(aarch64-linux-gnu-nm -u "$tmp/order.o")"
    for fn in old8 new16 old32 new64 relaxed acquire release both dynamic publish transfer \
              advance reserve replace change legacy_take set_byte take drop read_fence write_fence compiler_only; do
        aarch64-linux-gnu-objdump -d --disassemble="$fn" "$tmp/order.o" >"$tmp/$fn.s"
        grep -q "<$fn>:" "$tmp/$fn.s"
    done
    check_op old8 ldxrb
    check_op new16 stlxrh
    check_op old32 mvn
    check_op new64 ldaxr
    for op in stlr stlrb ldar ldarb; do check_op publish "$op"; done
    check_op transfer stlr
    check_op transfer ldar
    check_op drop stlrb
    check_op read_fence 'dmb[[:space:]]+ishld'
    check_op write_fence 'dmb[[:space:]]+ish'
    if grep -qw dmb "$tmp/compiler_only.s"; then exit 1; fi
    if [[ $march == armv8-a ]]; then
        cpu=cortex-a53
        for fn in relaxed reserve; do check_op "$fn" ldxr; check_op "$fn" stxr; done
        check_op acquire ldaxr
        check_op acquire stxr
        for fn in release replace; do check_op "$fn" ldxr; check_op "$fn" stlxr; done
        for fn in both dynamic advance; do check_op "$fn" ldaxr; check_op "$fn" stlxr; done
        check_op change ldaxr
        check_op change stlxr
        check_op legacy_take ldaxr
        check_op legacy_take stxr
        check_op set_byte ldxrb
        check_op set_byte stxrb
        check_op take ldaxrb
        check_op take stxrb
    else
        cpu=max
        check_op relaxed cas
        check_op acquire casa
        check_op release casl
        check_op both casal
        check_op dynamic casal
        check_op advance ldaddal
        check_op reserve ldadd
        check_op replace casl
        check_op change ldeoral
        check_op change ldaddal
        check_op legacy_take swpa
        check_op set_byte swpb
        check_op take swpab
    fi
    aarch64-linux-gnu-gcc -O2 -static tests/aarch64/atomic-order-check.c "$tmp/order.o" -o "$tmp/order"
    timeout 10 qemu-aarch64-static -cpu "$cpu" "$tmp/order"
done

for expr in '__atomic_load_n(p, 3)' '__atomic_store_n(p, 1, 2)' \
            '__atomic_fetch_nand(p, 1, 6)' '__atomic_compare_exchange_n(p, q, 1, 0, 5, 4)' \
            '__atomic_clear(p, 2)' '__atomic_fetch_nand((__int128 *)p, 1, 0)' \
            '__atomic_fetch_add((_Atomic(int *) *)p, 1, 6)'; do
    echo "void bad(int *p, int *q) { $expr; }" >"$tmp/bad.c"
    if "${target[@]}" -c "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/error"; then
        echo "unexpected success for $expr" >&2
        exit 1
    fi
    grep -q 'gpucc: AArch64: unsupported' "$tmp/error"
    test ! -e "$tmp/bad.o"
done
