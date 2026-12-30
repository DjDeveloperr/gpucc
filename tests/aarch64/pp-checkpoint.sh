#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Compile the actual iterative expander, checkpoint and counter kernels
# with scalar CUDA intrinsics. Omit the launch sites and unrelated passes.
sed -n '
    /#include <cub/d
    1,/^struct PpIfVal {/ { /^struct PpIfVal {/!p; }
    /^struct PpIfVal {/,/^};/p
    /^__device__ __noinline__ bool pp_parse_simple_int_lit(/,/^}/p
    /^__device__ __noinline__ void pp_strip_comments_and_splice(/,/^}/p
    /^__device__ __noinline__ uint32_t vfs_parse_define_shared(/,/^}/p
    /^__global__ void k_vfs_classify_macros(/,/^}/p
    /^static constexpr uint32_t STAGE_TAG_HCACHE/p
    /^#include "pp_checkpoint.cuh"/,/^\/\/ Phase 2b:/p
' src/gpu_preprocess.cuh >"$tmp/pp-device.hpp"
sed -n '/^inline void pp_save_checkpoint(/,/^}/p' src/gpu_preprocess.cuh >"$tmp/pp-save.hpp"
"${CXX:-c++}" -std=c++17 -fno-strict-aliasing -I"$tmp" -Isrc -Itests/aarch64/coff \
    tests/aarch64/pp-checkpoint.cpp -o "$tmp/check"
"$tmp/check"
if [[ ${1:-} == --host-only ]]; then exit 0; fi

# GPU integration. Each input is its own wave. Compare against independent
# preprocessing with checkpoints disabled, including the zero-base replay
# when the preceding conditional switches from __COUNTER__ to a literal.
cc=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 --elf-layout=llvm -c -MD)
mkdir "$tmp/inc"
cat >"$tmp/inc/shared.h" <<'SRC'
#define PLUS(x) (x+1)
enum { late_token = 7 };
int nested = PLUS(PLUS(PLUS(PLUS(PLUS(PLUS(PLUS(PLUS(PLUS(PLUS(late_token))))))))));
#define ALIAS TAG
#define INDIRECT ALIAS
int private_value = INDIRECT;
#if TAG == 7
int prefix = __COUNTER__;
#else
int prefix = 123;
#endif
SRC
for ((i=0; i<300; ++i)); do
    printf '#define V_%d %d\nint v_%d = V_%d + __COUNTER__;\n' "$i" "$i" "$i" "$i"
done >>"$tmp/inc/shared.h"
cat >>"$tmp/inc/shared.h" <<'SRC'
const char origin[] = __FILE__;
#if TAG == 7
#include "left.h"
#else
#include "right.h"
#endif
int selected = LIVE;
#undef LIVE
#define LIVE 42
int later = LIVE;
#if TAG == 7
#define late_token 99
#endif
SRC
echo '#define LIVE 3' >"$tmp/inc/left.h"
echo '#define LIVE 9' >"$tmp/inc/right.h"
for unit in a b c d; do
    echo 'int last = __COUNTER__ + ALIAS;' >"$tmp/$unit.c"
done
args=(-include "$tmp/inc/shared.h" -I"$tmp/inc" --batch-size 1
      --input-define=0:TAG=7 --input-define=1:TAG=8 --input-define=2:TAG=7 --input-define=3:TAG=9
      "--input-macro-prefix-map=0:$tmp/inc/=one/" "--input-macro-prefix-map=1:$tmp/inc/=one/"
      "--input-macro-prefix-map=2:$tmp/inc/=one/" "--input-macro-prefix-map=3:$tmp/inc/=two/"
      "$tmp"/{a,b,c,d}.c)
unset GPUCC_NO_PCH
GPUCC_NO_PCH=1 "${cc[@]}" "${args[@]}" --outdir "$tmp/plain"
GPUCC_TRACE=1 "${cc[@]}" "${args[@]}" --outdir "$tmp/reuse" 2>&1 | tee "$tmp/trace"
if grep -Fq '[CUDA ERROR]' "$tmp/trace"; then exit 1; fi
grep -Eq 'TRACE-PP-CHECKPOINT.* restored=[1-9]' "$tmp/trace"
echo 'extern int nested; int main(void) { return nested != 17; }' >"$tmp/check.c"
for unit in a b c d; do
    cmp "$tmp/plain/$unit.o" "$tmp/reuse/$unit.o"
    aarch64-linux-gnu-gcc -static "$tmp/check.c" "$tmp/reuse/$unit.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
    deps="$tmp/reuse/$unit.d"
    grep -Fq "$tmp/inc/shared.h" "$deps"
    case "$unit" in
        a|c) yes=left no=right ;;
        b|d) yes=right no=left ;;
    esac
    grep -Fq "$tmp/inc/$yes.h" "$deps"
    if grep -Fq "$tmp/inc/$no.h" "$deps" || grep -Fq 'input-define' "$deps"; then exit 1; fi
done
