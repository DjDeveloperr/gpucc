#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -O0 -Isrc -Itests/aarch64/coff tests/aarch64/rust.cpp -o "$tmp/unit"
"$tmp/unit"
"${CXX:-c++}" -std=c++20 -O0 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff \
    tests/aarch64/rust-attributes.cpp -o "$tmp/attributes"
"$tmp/attributes"
echo 'Rust ARM64 cold placement, non-inlined calls and caller locations passed'

# Opt in to a real AArch64 Rust caller against the host-recorded instructions.
if [[ ${GPUCC_TEST_RUST_ABI:-0} == 1 ]]; then
    (
        cd "$tmp"
        cat >caller.rs <<'RS'
#![no_std]
extern "Rust" {
    #[track_caller] fn isolated(s: &'static str) -> usize;
    #[track_caller] fn invoke(s: &'static str) -> usize;
    #[track_caller] fn signal_error(s: &'static str) -> u32;
    #[track_caller] fn probe(s: &'static str) -> usize;
}
static MESSAGE: &str = "a\0é🦀";
#[track_caller]
#[no_mangle]
pub fn inspect(s: &'static str) -> usize {
    if s.as_ptr() != MESSAGE.as_ptr() || s.len() != MESSAGE.len() { return 0; }
    core::panic::Location::caller().line() as usize
}
#[no_mangle]
pub unsafe extern "C" fn check() -> u32 {
    if isolated("") != 0 || isolated(MESSAGE) != 8 { return 1; }
    if invoke("foo") != 3 || invoke(MESSAGE) != 8 { return 2; }
    if signal_error(MESSAGE) != line!() { return 3; }
    if probe(MESSAGE) != line!() as usize { return 4; }
    0
}
RS
        rustc --edition 2021 --target aarch64-unknown-linux-gnu -C panic=abort -O \
            --crate-type lib --emit=obj caller.rs
        for opt in 0 1; do
            ./attributes "$opt" >recorded.s
            # Also link a copy of the wrapper to a rustc callee that
            # observes all three registers at the original call site.
            sed -n '/^\.global invoke$/,/^\.reloc invoke+/p' recorded.s |
                sed 's/invoke/probe/g; s/isolated/inspect/g' >probe.s
            cat >start.s <<'ASM'
.text
.global _start
_start:
    bl check
    mov x8, #93
    svc #0
ASM
            aarch64-linux-gnu-as start.s recorded.s probe.s -o recorded.o
            aarch64-linux-gnu-ld -Ttext=0x100010000 -o abi recorded.o caller.o
            timeout 5 qemu-aarch64-static ./abi
            echo "Rust ARM64 str ABI passed with emitter setting $opt"
        done
    )
fi

# Optional integration test for a CUDA host with the ARM64 test toolchain.
if (( !$# )); then exit 0; fi
gpucc=$1
cc=("$gpucc" --target=aarch64-linux-gnu)
cat >"$tmp/api.rs" <<'RS'
//! Scalar ABI checks.
#![no_std]
type __count = usize;
pub type Count = __count;
type Delta = isize;
const fn slot_index(base: u32, slot: u32) -> usize { (base + slot * 8) as usize }
const INDEX: usize = slot_index(7, 5);
#[no_mangle]
pub extern "C" fn position() -> usize { INDEX }
#[inline(never)]
#[cold]
#[no_mangle]
pub extern "C" fn isolated(x: u32) -> u32 { x + 7 }
#[no_mangle]
pub extern "C" fn invoke(y: u32) -> u32 { isolated(y) }
#[inline(never)]
#[cold]
#[no_mangle]
#[track_caller]
pub const fn caller_line(x: u32, y: u32) -> u32 { core::panic::Location::caller().line() }
#[track_caller]
#[no_mangle]
pub fn forward_line(a: u32, b: u32) -> u32 { caller_line(a, b) }
#[track_caller]
#[no_mangle]
pub fn caller_column() -> u32 { core::panic::Location::caller().column() }
#[no_mangle]
pub extern "C" fn increment(n: Count) -> usize { 1usize+n }
#[no_mangle]
pub extern "C" fn negate(n: isize) -> Delta { 0isize-n }
#[no_mangle]
pub extern "C" fn add(a: i32, b: i32) -> i32 { a + b }
#[unsafe(no_mangle)]
pub extern "C" fn mix(a: u64, b: u64) -> u64 {
    let bits = !a ^ b;
    let factor: u64 = 3;
    return bits * factor;
}
/// Give this function an ABI name distinct from its Rust name.
#[export_name = "answer"]
pub extern "C" fn internal_answer() -> u32 { 00042 }
#[cfg(all(MODULE, CONFIG_FAST = "y"))]
#[no_mangle]
pub extern "C" fn mode() -> u32 { if cfg!(CONFIG_FAST) { 1 } else { 2 } }
#[cfg(not(all(MODULE, CONFIG_FAST = "y")))]
#[no_mangle]
pub extern "C" fn mode() -> u32 { 3 }
RS
cat >"$tmp/check.c" <<'C'
// Exercise the trailing Rust ABI argument with an explicit AArch64 Location.
struct location { const char *file; unsigned long length; unsigned line, column; };
extern unsigned forward_line(unsigned, unsigned, const struct location *);
extern unsigned caller_column(const struct location *);
extern unsigned long position(void);
extern unsigned invoke(unsigned);
extern unsigned long increment(unsigned long);
extern long negate(long);
extern int add(int, int);
extern unsigned long mix(unsigned long, unsigned long);
extern unsigned answer(void);
extern unsigned mode(void);
int main(void) {
    unsigned long a = 0x100000001UL, b = 42;
    static const struct location site = {"check.rs", 8, 127, 31};
    if (forward_line(7, 9, &site) != site.line || caller_column(&site) != site.column) return 1;
    return invoke(9) != 16 || position() != 47 || increment(a) != a + 1 || increment(~0UL) != 0 || negate(-4294967297L) != 4294967297L ||
           add(-8, 3) != -5 || add(2147483647, 1) != (-2147483647-1) ||
           mix(a, b) != (~a ^ b) * 3UL || answer() != 42 || mode() != 2;
}
C
printf '%s\n' '--cfg=CONFIG_FAST="y"' >"$tmp/cfg"
"${cc[@]}" -O2 --cfg MODULE @"$tmp/cfg" -c "$tmp/api.rs" -o "$tmp/api.o"
aarch64-linux-gnu-objdump -t "$tmp/api.o" >"$tmp/symbols"
grep -E '[[:space:]]\.text\.unlikely\.[[:space:]].* isolated$' "$tmp/symbols"
aarch64-linux-gnu-readelf -SW "$tmp/api.o" >"$tmp/sections"
grep -E '[[:space:]]\.text\.unlikely\.[[:space:]].* AX .* 4$' "$tmp/sections"
aarch64-linux-gnu-readelf -rW "$tmp/api.o" >"$tmp/relocations"
grep -E 'R_AARCH64_(JUMP|CALL)26 .* isolated ' "$tmp/relocations"
"${cc[@]}" -static "$tmp/check.c" "$tmp/api.o" -o "$tmp/check"
timeout 15 qemu-aarch64-static "$tmp/check"
cp "$tmp/api.rs" "$tmp/forced.c"
"${cc[@]}" -x rust -c "$tmp/forced.c" -o "$tmp/forced.o"
aarch64-linux-gnu-nm "$tmp/forced.o" >"$tmp/symbols"
grep ' T mix$' "$tmp/symbols"
grep ' T answer$' "$tmp/symbols"
if grep -q ' internal_answer$' "$tmp/symbols"; then exit 1; fi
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
sed 's/type __count = usize;/type __count = u64;/' "$tmp/api.rs" >"$tmp/mismatch.rs"
reject --target=arm64 -c "$tmp/mismatch.rs"
grep -q 'unsupported Rust syntax' "$tmp/err"
printf '\n#[cfg(any())]\n' >>"$tmp/api.rs"
reject --target=arm64 -c "$tmp/api.rs"
grep -q 'unsupported Rust syntax' "$tmp/err"
