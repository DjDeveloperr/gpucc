// CPU-only check of the actual Phase 3A batch routines.
// c++ -std=c++20 -pthread -Itests/aarch64/coff -Isrc -ffunction-sections -Wl,--gc-sections tests/decl-batch.cpp -o /tmp/decl-batch
#include <algorithm>
#include <atomic>
#include <barrier>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <thread>

// Emulate the full-warp collectives used by registration and simple enums.
static std::barrier warp(32);
static thread_local unsigned tid;
static uint64_t values[32];
void __syncwarp() { warp.arrive_and_wait(); }
template<class T> T __shfl_sync(unsigned mask, T v, int src) {
    assert(mask == UINT32_MAX && src >= 0 && src < 32);
    values[tid] = v;
    __syncwarp();
    T result = values[src];
    __syncwarp();
    return result;
}
template<class T> unsigned __match_any_sync(unsigned mask, T v) {
    assert(mask == UINT32_MAX);
    values[tid] = v;
    __syncwarp();
    unsigned result = 0;
    for (unsigned i = 0; i < 32; ++i)
        if (values[i] == v) result |= 1u << i;
    __syncwarp();
    return result;
}
unsigned __ballot_sync(unsigned mask, bool v) {
    unsigned peers = __match_any_sync(mask, v);
    return v ? peers : ~peers;
}
template<class F> void run_warp(F f) {
    std::thread lanes[32];
    for (unsigned i = 0; i < 32; ++i)
        lanes[i] = std::thread([&,i] { tid = i; f(); });
    for (auto& lane : lanes) lane.join();
}

template<class T> T atomicAdd(T* p, T v) { return std::atomic_ref(*p).fetch_add(v); }
template<class T> T atomicCAS(T*, T, T) { std::abort(); }
template<class T> T atomicExch(T*, T) { std::abort(); }
void __threadfence() { std::abort(); }
struct Dim { unsigned x; };
Dim blockIdx, blockDim, threadIdx;
uint64_t clock64();
template<class T> T __ldg(const T* p) { return *p; }
bool __any_sync(unsigned, bool);
template<class T> T __shfl_up_sync(unsigned, T, int);
template<class T> T __shfl_down_sync(unsigned, T, int);
#define __popc __builtin_popcount
#define __popcll __builtin_popcountll
#define __clz __builtin_clz
#define __clzll __builtin_clzll
#define __ffs __builtin_ffs
#define __ffsll __builtin_ffsll
#include "gpu_x86_enc.cuh"
#include "gpu_decl_pass.cuh"

int main() {
    TuEnv env{};
    DeclHotCache cache{};
    SymRec symbols[64]{};
    int32_t heads[TU_SYM_HASH_CAP];
    std::fill_n(heads, TU_SYM_HASH_CAP, -1);
    env.sym_hash = heads;
    env.syms = symbols;
    env.max_syms = 64;
    env.single_threaded = 1;
    env.hot_cache = &cache;

    TokenStreamSoA ts{};
    char names[64]{};
    uint64_t hashes[64]{};
    uint32_t offsets[64]{}, lengths[64]{};
    uint8_t kinds[64]{};
    ts.d_val = hashes; ts.d_src = names; ts.d_kind = kinds;
    ts.d_off = offsets; ts.d_len = lengths;
    WarpDeclSmem ws{};
    FuncJob jobs[32]{};
    DeferredFuncDecl deferred[96]{};
    unsigned count = 0, njobs = 0;
    auto flush = [&](unsigned n) {
        ws.fb_n = n;
        run_warp([&] {
            unsigned base = 0, remaining = 0;
            warp_flush_func_batch_inline(ts, 0, env, jobs, 8192, njobs, ws,
                                         deferred, &count, 96, base, remaining, tid);
        });
        assert(ws.fb_n == 0);
    };

    // Identical low 32 bits, distinct names and full hashes, including zero.
    // The first batch must invalidate a stale negative cache entry.
    for (unsigned i = 0; i < 32; ++i) {
        hashes[i] = uint64_t(i) << 32;
        offsets[i] = i; lengths[i] = 1; names[i] = 'A' + i;
        ws.fb_ntok[i] = i;
        ws.fb_meta[i] = 1u << 16;
    }
    cache.sym_h[0] = 0;
    cache.sym_meta[0] = (1u << 8) | 0xffu;
    flush(1);
    assert(heads[0] == 0 && cache.sym_meta[0] == 0);
    // Upgrade the first prototype, insert new symbols through lane 31.
    cache.sym_meta[0] = (1u << 8) | SYM_FUNC;
    ws.fb_meta[0] = 2u << 16;
    ws.fb_body_e[0] = 3;
    flush(32);
    assert(cache.sym_meta[0] == 0 && deferred[0].skip && symbols[0].prior_declaration);
    assert(njobs == 1 && jobs[0].sym_id == 0 && env.num_syms == 32 && heads[0] == 31);
    for (int i = 31; i >= 0; --i) assert(symbols[i].next_hash == i - 1);

    // A prototype and definition of the same name must use the ordered path.
    hashes[32] = 1; offsets[32] = 32; lengths[32] = 1; names[32] = 'z';
    ws.fb_ntok[0] = ws.fb_ntok[1] = 32;
    ws.fb_meta[0] = 1u << 16;
    ws.fb_meta[1] = 2u << 16;
    ws.fb_body_e[1] = 3;
    flush(2);
    assert(env.num_syms == 33 && njobs == 2 && jobs[1].sym_id == 32);
    assert(symbols[32].is_defined && deferred[64].skip);

    // Interleave two buckets that alias in the hot cache. Repeat a full hash
    // and truncate the second window at capacity. Only valid IDs may link.
    for (unsigned i = 1; i < 42; i += 2) {
        kinds[i] = TK_IDENT;
        hashes[i] = (i & 2) ? DHC_SYM_CAP : 0;
    }
    cache.sym_h[0] = DHC_SYM_CAP;
    cache.sym_meta[0] = 123;
    env.max_syms = 52;
    run_warp([&] { exec_fast_enum_warp_dev(ts, env, 0, 42, UINT32_MAX, false, tid); });
    assert(env.symbols_exhausted && env.num_syms == 52 && cache.sym_meta[0] == 0);
    assert(heads[0] == 51 && heads[DHC_SYM_CAP] == 50);
    for (int i = 33; i < 52; ++i) {
        assert(symbols[i].val == i - 33);
        assert(symbols[i].next_hash == (i == 33 ? 31 : i == 34 ? -1 : i - 2));
    }
}
