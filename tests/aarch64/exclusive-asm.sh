#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
base=tests/aarch64/exclusive-asm

# --cpu only exercises the parser/encoder and checks the C fixtures with GCC.
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -Wno-unknown-pragmas -Isrc -Itests/aarch64/coff "$base.cpp" -o "$tmp/encode"
"$tmp/encode" "$tmp/reference.s" >"$tmp/actual"
aarch64-linux-gnu-as "$tmp/reference.s" -o "$tmp/reference.o"
aarch64-linux-gnu-objcopy -j .text -O binary "$tmp/reference.o" "$tmp/expected"
cmp "$tmp/expected" "$tmp/actual"

target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu)
if [[ ${1:-} == --cpu ]]; then target=(aarch64-linux-gnu-gcc); fi
flags=(-O2 -march=armv8.2-a -mgeneral-regs-only -mstrict-align -c)
"${target[@]}" "${flags[@]}" "$base.c" -o "$tmp/loops.o"
test -z "$(aarch64-linux-gnu-nm -u "$tmp/loops.o")"
aarch64-linux-gnu-gcc -static -O2 "$base-check.c" "$tmp/loops.o" -o "$tmp/check"
timeout 5 qemu-aarch64-static -cpu cortex-a53 "$tmp/check"
if [[ ${1:-} == --cpu ]]; then exit 0; fi

# An LSE-capable target must still preserve explicit exclusive instructions.
for spec in 'increment ldxr stlxr dmb' 'fetch_diff ldaxr stxr' 'remove_bits ldxr stxr bic' \
            'change8 ldaxrb stlxrb dmb' 'change16 ldaxrh stlxrh' 'change32 ldaxr stlxr dmb' \
            'change64 ldaxr stlxr'; do
    read -ra parts <<<"$spec"
    aarch64-linux-gnu-objdump -d --disassemble="${parts[0]}" "$tmp/loops.o" >"$tmp/loop.s"
    for op in "${parts[@]:1}" cbnz; do grep -qw "$op" "$tmp/loop.s"; done
    if [[ $spec != *dmb* ]] && grep -qw dmb "$tmp/loop.s"; then exit 1; fi
done

for change in 's/"=\&r"(result)/"=r"(result)/' 's/"=\&r"(ok)/"=\&r"(result)/' \
              's/"+Q"(p->value)/"=Q"(p->value)/' 's/p->value/p->value + 1/' \
              's/p->value/result/' 's/p->value/missing/' 's/unsigned pad, value;/unsigned pad, value:17;/' 's/unsigned result;/unsigned long result;/' \
              's/"I" "r"(n)/"I"(n)/' 's/"I" "r"(n)/"r"((float)n)/' \
              's/"I" "r"(n)/"r"(n), "r"(n)/' 's/: "memory"/: "cc"/' \
              's/%w1, %w0, %2/%w1, %w0, %3/' 's/%w1, 1b/%w1, 2b/' 's/%w0, %w0, %w3/%w0, %w1, %w3/' \
              's/dmb ish/dmb ish\\nret/' 's/ldxr/ldxrb/' 's/stlxr/stxrX/' \
              's/\[diff\] "=/[read] "=/' 's/%\[cell\]/%[next]/' 's/, 2f/, 1b/' 's/2:/3:/'; do
    sed "$change" "$base.c" >"$tmp/bad.c"
    if cmp -s "$base.c" "$tmp/bad.c"; then echo "ineffective change $change" >&2; exit 1; fi
    if "${target[@]}" "${flags[@]}" "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/error"; then
        echo "accepted $change" >&2
        exit 1
    fi
    grep -q 'gpucc: AArch64: unsupported' "$tmp/error"
    test ! -e "$tmp/bad.o"
done
