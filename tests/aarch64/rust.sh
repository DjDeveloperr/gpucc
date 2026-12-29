#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -O0 -Isrc -Itests/aarch64/coff tests/aarch64/rust.cpp -o "$tmp/unit"
"$tmp/unit"

# Optional integration test for a CUDA host with the ARM64 test toolchain.
if (( !$# )); then exit 0; fi
gpucc=$1
cc=("$gpucc" --target=aarch64-linux-gnu)
cat >"$tmp/api.rs" <<'RS'
#![no_std]
#[no_mangle]
pub extern "C" fn add(a: i32, b: i32) -> i32 { a + b }
#[unsafe(no_mangle)]
pub extern "C" fn mix(a: u64, b: u64) -> u64 { return (!a ^ b) * 3; }
#[no_mangle]
pub extern "C" fn answer() -> u32 { 00042 }
#[cfg(all(MODULE, CONFIG_FAST = "y"))]
#[no_mangle]
pub extern "C" fn mode() -> u32 { if cfg!(CONFIG_FAST) { 1 } else { 2 } }
#[cfg(not(all(MODULE, CONFIG_FAST = "y")))]
#[no_mangle]
pub extern "C" fn mode() -> u32 { 3 }
RS
cat >"$tmp/check.c" <<'C'
extern int add(int, int);
extern unsigned long mix(unsigned long, unsigned long);
extern unsigned answer(void);
extern unsigned mode(void);
int main(void) {
    unsigned long a = 0x100000001UL, b = 42;
    return add(-8, 3) != -5 || add(2147483647, 1) != (-2147483647-1) ||
           mix(a, b) != (~a ^ b) * 3UL || answer() != 42 || mode() != 2;
}
C
printf '%s\n' '--cfg=CONFIG_FAST="y"' >"$tmp/cfg"
"${cc[@]}" -O2 --cfg MODULE @"$tmp/cfg" -c "$tmp/api.rs" -o "$tmp/api.o"
"${cc[@]}" -static "$tmp/check.c" "$tmp/api.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
cp "$tmp/api.rs" "$tmp/forced.c"
"${cc[@]}" -x rust -c "$tmp/forced.c" -o "$tmp/forced.o"
aarch64-linux-gnu-nm "$tmp/forced.o" | grep ' T mix$'
reject() {
    if "$gpucc" "$@" -o "$tmp/bad.o" 2>"$tmp/err" || test -e "$tmp/bad.o"; then
        echo "unexpected success or object for $*" >&2
        exit 1
    fi
    grep -q Rust "$tmp/err"
}
reject -c "$tmp/api.rs"
reject --target=arm64 "$tmp/api.rs"
reject --target=arm64 -c "$tmp/api.rs" "$tmp/check.c"
reject --target=arm64 -c -DUNSUPPORTED "$tmp/api.rs"
reject --target=arm64 -E -P "$tmp/api.rs"
reject --target=arm64 -c --cfg=target_arch "$tmp/api.rs"
reject --target=arm64 -c -Coverflow-checks=y "$tmp/api.rs"
reject --target=arm64 -c --emit=metadata "$tmp/api.rs"
reject --target=arm64 -c --cfg MODULE "$tmp/check.c"
reject --target=arm64 -c @"$tmp/missing" "$tmp/api.rs"
printf '%s\n' '-Coverflow-checks=y' >>"$tmp/cfg"
reject --target=arm64 -c @"$tmp/cfg" "$tmp/api.rs"
reject --target=aarch64-w64-mingw32 -c "$tmp/api.rs"
printf '\n#[cfg(any())]\n' >>"$tmp/api.rs"
reject --target=arm64 -c "$tmp/api.rs"
grep -q 'unsupported Rust syntax' "$tmp/err"
