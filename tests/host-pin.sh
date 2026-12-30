#!/usr/bin/env bash
# The background registration thread outlives the lambda that starts it.
# Run the production launch code with a slow pre-fault step and let
# AddressSanitizer reject any read of that lambda's dead stack frame.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

sed -n '/^    uint8_t\* h_pinned\[2\] = {nullptr, nullptr};/,/^    if (!daemon && total_tus >= 16)/p' \
    "${1:-src/main.cu}" | sed '$d' >"$tmp/launch.inc"
grep -q 'bg_reg_thr = std::thread' "$tmp/launch.inc"

cat >"$tmp/check.cpp" <<'SRC'
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <sys/mman.h>
#include <thread>

enum { cudaHostRegisterDefault, cudaSuccess = 0 };
static std::atomic<unsigned> calls, bad;
static uint8_t* const* slots;
static int cudaHostRegister(void* p, size_t, int) {
    unsigned n = calls++;
    if (n > 1 || p != slots[n]) ++bad;
    return cudaSuccess;
}
struct Dev { uint64_t vram_bytes; };
static Dev gpu_dev_info() { return {0}; }
struct Pool {
    template <class F> void parallel_for(size_t, F, size_t) {
        // Give the launching frame time to return and be reused.
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
};
static Pool& global_vfs_pool() { static Pool p; return p; }

static bool run(unsigned num_waves, unsigned total_tus) {
    struct { unsigned batch_size = 1; } opt;
    void* daemon = nullptr;
    calls = bad = 0;
#include "launch.inc"
    slots = h_pinned;
    launch_bg_reg();
    if (bg_reg_thr.joinable()) bg_reg_thr.join();
    if (bg_pin_thr.joinable()) bg_pin_thr.join();
    unsigned want = num_waves > 1 ? 2 : 0;
    for (auto* p : h_pinned) if (p) ::munmap(p, h_pinned_cap);
    return calls == want && !bad && h_pinned_registered == (want != 0);
}

int main() {
    for (unsigned waves : {1u, 2u, 4u, 9u})
        if (!run(waves, waves)) {
            std::printf("waves=%u registered %u buffers, %u invalid\n", waves, calls.load(), bad.load());
            return 1;
        }
}
SRC
"${CXX:-c++}" -std=c++17 -O0 -g -fsanitize=address -pthread -I"$tmp" "$tmp/check.cpp" -o "$tmp/check"
ASAN_OPTIONS=detect_stack_use_after_return=1:detect_leaks=0 timeout 60 "$tmp/check"
