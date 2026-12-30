#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -O0 -Isrc -Itests/aarch64/coff tests/aarch64/rust.cpp -o "$tmp/unit"
"$tmp/unit"
sed '/^#include "gpu_a64_data_asm.cuh"/d; /^struct DaemonState {/,$d' src/main.cu >"$tmp/driver.inc"
"${CXX:-c++}" -std=c++17 -Isrc -Itests/aarch64/coff -I"$tmp" tests/aarch64/rust-driver.cpp -o "$tmp/driver"
"$tmp/driver" 2>"$tmp/driver.log" || { cat "$tmp/driver.log" >&2; exit 1; }
echo 'Rust ARM64 driver and soft-float option checks passed'
"${CXX:-c++}" -std=c++20 -O0 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff -I"$tmp" \
    tests/aarch64/rust-attributes.cpp -o "$tmp/attributes"
"$tmp/attributes"
echo 'Rust ARM64 cold placement, non-inlined calls and caller locations passed'

# Opt in to a real AArch64 Rust caller against the host-recorded instructions.
for target in aarch64-unknown-linux-gnu aarch64-unknown-none-softfloat; do
    if [[ $target == aarch64-unknown-none-softfloat ]]; then
        [[ ${GPUCC_TEST_RUST_SOFTFLOAT:-0} == 1 ]] || continue
        opts=(-Cpanic=abort -Cforce-unwind-tables=n -Crelocation-model=static -Zfunction-sections=n
              -Zmerge-functions=disabled --target="$target" -Cforce-unwind-tables=n -Zbranch-protection=pac-ret
              -Cforce-frame-pointers=y)
        levels=(-Copt-level=0 -Copt-level=2)
    else
        [[ ${GPUCC_TEST_RUST_ABI:-0} == 1 ]] || continue
        opts=(--target=aarch64-linux-gnu)
        levels=(-O0 -O3)
    fi
    (
        if [[ -n ${GPUCC_TEST_RUST_BUILD_ERROR:-} ]]; then
            GPUCC_TEST_RUST_BUILD_ERROR=$(realpath "$GPUCC_TEST_RUST_BUILD_ERROR")
            export GPUCC_TEST_RUST_BUILD_ERROR
        fi
        if [[ -n ${GPUCC_TEST_RUST_CFG:-} ]]; then
            GPUCC_TEST_RUST_CFG=$(realpath "$GPUCC_TEST_RUST_CFG")
            export GPUCC_TEST_RUST_CFG
            opts+=("@$GPUCC_TEST_RUST_CFG")
        fi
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
        rustc --edition 2021 --target "$target" -C panic=abort -O \
            --crate-type lib --emit=obj caller.rs
        for opt in "${levels[@]}"; do
            flags=$(./driver "${opts[@]}" "$opt" -c exports.rs)
            ./attributes "$flags" >recorded.s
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
            echo "Rust ARM64 str ABI passed for $target $opt"
        done

        # Rust core symbols are specific to the target library build. Obtain
        # only the v0 crate ID from its public symbol table.
        if [[ $(rustc --version) != "rustc 1.100."* ]]; then
            echo "panic ABI test requires Rust 1.100" >&2
            exit 1
        fi
        lib=$(rustc --target "$target" --print target-libdir)
        core=$(aarch64-linux-gnu-nm -g --defined-only "$lib"/libcore-*.rlib 2>/dev/null |
            sed -n 's/.* T _RNvNt\(Cs[0-9a-zA-Z]*_\)4core9panicking9panic_fmt$/\1/p')
        [[ $core =~ ^Cs[0-9a-zA-Z]+_$ ]]
        if [[ $target == aarch64-unknown-none-softfloat ]]; then
            # Exercise dependency discovery without copying the library.
            mkdir deps
            ln -s "$lib"/libcore-*.rmeta deps/libcore.rmeta
            ln -s "$lib"/libcompiler_builtins-*.rmeta deps/libcompiler_builtins.rmeta
            cat >entry.rs <<'RS'
//! Example library.
#![no_std]
/// Report a failure.
#[unsafe(export_name="dispatch_fault")] #[track_caller] #[cold] #[inline(never)]
pub const fn dispatch(reason:&'static str)->!{panic!("{}",reason)}
RS
            base=(--target="$target" -Cpanic=abort -Copt-level=2 -Cforce-frame-pointers=y
                  -Zfunction-sections=n -Csymbol-mangling-version=v0 -Ccodegen-units=1
                  --crate-type rlib --sysroot=/dev/null -L./deps --emit=obj=reference.o entry.rs)
            neutral=(-Zbinary_dep_depinfo=y -Astable_features -Aunused_features -Dnon_ascii_idents
                     -Dunsafe_op_in_unsafe_fn -Wmissing_docs -Wrust_2018_idioms -Wunreachable_pub
                     -Wclippy::all -Wclippy::as_ptr_cast_mut -Wclippy::as_underscore -Wclippy::cast_lossless
                     -Aclippy::collapsible_if -Aclippy::collapsible_match -Aclippy::comparison_chain
                     -Wclippy::ignored_unit_patterns -Aclippy::incompatible_msrv -Wclippy::mut_mut
                     -Wclippy::needless_bitwise_bool -Aclippy::needless_lifetimes
                     -Wclippy::no_mangle_with_rust_abi -Wclippy::ptr_as_ptr -Wclippy::ptr_cast_constness
                     -Wclippy::ref_as_ptr -Wclippy::undocumented_unsafe_blocks -Aclippy::uninlined_format_args
                     -Wclippy::unnecessary_safety_comment -Wclippy::unnecessary_safety_doc
                     -Aclippy::unwrap_or_default -Wrustdoc::missing_crate_level_docs
                     -Wrustdoc::unescaped_backticks -Wclippy::float_arithmetic -Cembed-bitcode=n -Clto=n
                     -Cforce-unwind-tables=n -Crelocation-model=static -Zmerge-functions=disabled
                     -Cforce-unwind-tables=n -Cdebug-assertions=n -Coverflow-checks=y
                     --remap-path-prefix="$PWD/"= --remap-path-scope=macro -Zunstable-options)
            for crate in example _alpha; do
                args=(--edition=2024 "${base[@]}" --crate-name "$crate")
                RUSTC_BOOTSTRAP=1 rustc "${args[@]}" "${neutral[@]}"
                ./attributes --object "${args[@]}" "${neutral[@]}" >unit.o
                cmp reference.o unit.o
                ./attributes --object "${args[@]}" >plain.o
                cmp plain.o unit.o
            done
            if ./attributes --object "${args[@]}" --emit=dep-info=unit.d --emit=metadata=unit.rmeta >bad.o 2>err; then
                exit 1
            fi
            grep -q 'dep-info.*metadata' err
            [[ ! -s bad.o && ! -e unit.d && ! -e unit.rmeta ]]
            if ./driver "${args[@]}" --rust-core-1-100=Cs1_ 2>err; then exit 1; fi
            # Wrong crate in place of core, then a truncated metadata file.
            ln -sf "$lib"/libcompiler_builtins-*.rmeta deps/libcore.rmeta
            if ./driver "${args[@]}" 2>err; then exit 1; fi
            rm deps/libcore.rmeta
            printf rust >deps/libcore.rmeta
            if ./driver "${args[@]}" 2>err; then exit 1; fi
            echo "Rust ARM64 named library objects match rustc, unsupported outputs and dependencies rejected"
        fi
        cat >panic.rs <<'RS'
#![no_std]
#![no_main]
use core::arch::{asm, global_asm};
use core::fmt::{self, Write};
use core::panic::{Location, PanicInfo};

extern "Rust" {
    #[track_caller] fn rust_build_error(msg: &'static str) -> !;
}

global_asm!(".global _start", "_start:", "ldr x0,[sp]", "b trigger");
static mut EXPECTED: Option<&'static Location<'static>> = None;

#[track_caller]
unsafe fn invoke(msg: &'static str) -> ! {
    EXPECTED = Some(Location::caller());
    rust_build_error(msg)
}

#[no_mangle]
unsafe extern "C" fn trigger(argc: usize) -> ! {
    match argc {
        1 => invoke(""),
        2 => invoke("error: {}"),
        _ => invoke("a\0é🦀"),
    }
}

struct Output;
impl Write for Output {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        let count: usize;
        unsafe {
            asm!("svc 0", in("x8") 64, inlateout("x0") 1usize => count,
                 in("x1") s.as_ptr(), in("x2") s.len());
        }
        if count == s.len() { Ok(()) } else { Err(fmt::Error) }
    }
}

#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
    let site = match (info.location(), unsafe { EXPECTED }) {
        (Some(site), Some(expected)) => core::ptr::eq(site, expected),
        _ => false,
    };
    let ok = site && info.message().as_str().is_none() && write!(Output, "{}", info.message()).is_ok();
    unsafe { asm!("svc 0", in("x8") 93, in("x0") (!ok) as usize, options(noreturn)); }
}
RS
        for opt in "${levels[@]}"; do
            if [[ $opt == -Copt-level=2 ]]; then
                cat >export.rs <<'RS'
#![no_std]
#[export_name="rust_build_error"] #[track_caller] #[cold] #[inline(never)]
pub const fn fail(reason:&'static str)->!{panic!("{}",reason)}
RS
                ./attributes --object --edition=2021 "${opts[@]}" "$opt" --rust-core-1-100="$core" \
                    --crate-type rlib --crate-name failures --emit=obj=panic.o "${GPUCC_TEST_RUST_BUILD_ERROR:-export.rs}" >panic.o
            else
                flags=$(./driver "${opts[@]}" "$opt" --rust-core-1-100="$core" -c "${GPUCC_TEST_RUST_BUILD_ERROR:-exports.rs}")
                ./attributes "$flags" "$core" >panic.o
            fi
            aarch64-linux-gnu-readelf -SWrn panic.o >elf.log
            grep -Eq '\.text\.unlikely\. +PROGBITS .* AX .* 4$' elf.log
            grep -q "R_AARCH64_JUMP26 .*_RNvXsi_Nt${core}4core3fmteNtB5_7Display3fmt " elf.log
            grep -q "R_AARCH64_CALL26 .*_RNvNt${core}4core9panicking9panic_fmt " elf.log
            if grep -q '\.eh_frame' elf.log; then exit 1; fi
            if [[ $target == aarch64-unknown-none-softfloat ]]; then
                grep -q 'AArch64 feature: PAC' elf.log
                grep -q '\.ARM.attributes' elf.log
            elif grep -Eq '\.note.gnu.property|\.ARM.attributes' elf.log; then
                exit 1
            fi
            rustc --edition 2021 --target "$target" -C panic=abort -O \
                -C relocation-model=static -C linker=aarch64-linux-gnu-ld -C linker-flavor=ld \
                -C link-args="-static -Ttext=0x100010000 panic.o" panic.rs -o panic
            timeout 5 qemu-aarch64-static ./panic >empty
            test ! -s empty
            timeout 5 qemu-aarch64-static ./panic a >ascii
            printf '%s' 'error: {}' | cmp - ascii
            timeout 5 qemu-aarch64-static ./panic a b >unicode
            printf 'a\0é🦀' | cmp - unicode
            echo "Rust ARM64 panic formatting and caller location passed for $target $opt"
        done
    )
done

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
cat >"$tmp/panic.rs" <<'RS'
#![no_std]
#[track_caller] #[no_mangle]
pub fn fail(msg: &'static str) -> ! { panic!("{}", msg) }
RS
reject --target=arm64 -c "$tmp/panic.rs"
grep -q -- '--rust-core-1-100' "$tmp/err"
reject --target=arm64 --rust-core-1-100=invalid -c "$tmp/panic.rs"
reject --target=arm64 --rust-core-1-100=Cs1_ --rust-core-1-100=Cs2_ -c "$tmp/panic.rs"
reject --target=arm64 --rust-core-1-100=Cs1_ -c "$tmp/check.c"
"${cc[@]}" -O2 --rust-core-1-100=Cs1_ -c "$tmp/panic.rs" -o "$tmp/panic.o"
aarch64-linux-gnu-readelf -rW "$tmp/panic.o" >"$tmp/relocations"
grep -E 'R_AARCH64_JUMP26 .* _RNvXsi_NtCs1_4core3fmteNtB5_7Display3fmt ' "$tmp/relocations"
grep -E 'R_AARCH64_CALL26 .* _RNvNtCs1_4core9panicking9panic_fmt ' "$tmp/relocations"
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
