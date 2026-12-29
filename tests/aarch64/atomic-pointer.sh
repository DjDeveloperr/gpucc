#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu )

# Require a 64-bit atomic update in each function, including direct operators.
check_rmw() {
    aarch64-linux-gnu-objdump -d --disassemble="$1" "$tmp/ptr.o" >"$tmp/fn.s"
    if [[ $march == armv8-a ]]; then
        grep -Eq "[[:space:]]$2[[:space:]]+x" "$tmp/fn.s"
        grep -Eq "[[:space:]]$3[[:space:]]+w[0-9]+, x" "$tmp/fn.s"
        grep -qw cbnz "$tmp/fn.s"
    else
        grep -Eq "[[:space:]]$4[[:space:]]+x" "$tmp/fn.s"
    fi
}

for march in armv8-a armv8.2-a; do
    "${target[@]}" -O2 -march="$march" -c tests/aarch64/atomic-pointer.c -o "$tmp/ptr.o"
    test -z "$(aarch64-linux-gnu-nm -u "$tmp/ptr.o")"
    check_rmw fetch_forward ldxr stxr ldadd
    check_rmw fetch_back ldxr stlxr ldaddl
    check_rmw fetch_row ldaxr stxr ldadda
    check_rmw gnu_before ldxr stxr ldadd
    for fn in take_items return_items post_inc post_dec pre_inc pre_dec advance_by retreat_by \
              fetch_once next_color next_slot gnu_after legacy_after; do
        check_rmw "$fn" ldaxr stlxr ldaddal
    done
    aarch64-linux-gnu-gcc -static -O2 tests/aarch64/atomic-pointer-check.c "$tmp/ptr.o" -o "$tmp/ptr"
    cpu=cortex-a53
    if [[ $march == armv8.2-a ]]; then cpu=max; fi
    timeout 10 qemu-aarch64-static -cpu "$cpu" "$tmp/ptr"
done

reject() {
    cat >"$tmp/bad.c" <<SRC
#include <stdatomic.h>
struct opaque;
union unknown;
enum pending;
typedef int function(void);
typedef int incomplete[];
void bad(_Atomic($1 *) *p) { $2; }
${3:-}
SRC
    if "${target[@]}" -c "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/error"; then
        echo "unexpected success for $1 pointer update $2" >&2
        exit 1
    fi
    grep -q 'gpucc: AArch64: unsupported' "$tmp/error"
    test ! -e "$tmp/bad.o"
}

reject 'struct opaque' 'atomic_fetch_add(p, 0)'
reject 'struct opaque' '(*p)++' 'struct opaque { int i; };'
reject 'union unknown' '*p -= 2'
reject 'enum pending' 'atomic_fetch_sub(p, 1)'
reject incomplete '++*p'
reject void 'atomic_fetch_sub_explicit(p, 1, memory_order_relaxed)'
reject function 'atomic_fetch_add(p, 1)'
reject int '*p ^= 1'
reject int 'atomic_fetch_or(p, 1)'
reject int 'atomic_fetch_add(p, p)'
reject int '*p += 1.5'
