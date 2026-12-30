// Run the device function parser, IR recorder, lowerer and section pass on CPU.
// Only a single lane is needed for these routines.
#include <algorithm>
#include <atomic>
#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include "ir-test.hpp"
Threads threadIdx, blockIdx, blockDim, gridDim;
ulonglong2 make_ulonglong2(uint64_t x, uint64_t y) { return {x, y}; }
uint64_t clock64() { return 0; }
template <class T> T atomicAdd(T* p, T v) { return std::atomic_ref(*p).fetch_add(v); }
template <class T> T atomicCAS(T* p, T c, T v) {
    std::atomic_ref(*p).compare_exchange_strong(c, v);
    return c;
}
template <class T> T atomicExch(T* p, T v) { return std::atomic_ref(*p).exchange(v); }
void __threadfence() {}
template <class T> T __ldg(const T* p) { return *p; }
template <class T> unsigned __match_any_sync(unsigned, T);
unsigned __ballot_sync(unsigned, bool);
#define __popc __builtin_popcount
#define __popcll __builtin_popcountll
#define __clz __builtin_clz
#define __clzll __builtin_clzll
#define __ffs __builtin_ffs
#define __ffsll __builtin_ffsll
template <class T> T atomicMin(T* p, T v) { return *p = std::min(*p, v); }
#define GPUCC_ARCH_D_ONLY 1
#include "gpu_func_codegen.cuh"
#include "gpu_aarch64.cuh"

static void check(uint64_t flags, uint8_t storage = TK_STATIC, uint8_t init = TK_INT,
                  uint8_t qualifier = TK_UNSIGNED) {
    TuEnv env{};
    TypeRec types[64]{};
    SymRec syms[8]{};
    CustomSecRec secs[8]{};
    CustomDataItem items[8]{};
    char synth[256]{}, names[] = "xyz";
    uint8_t data[64]{};
    int32_t heads[TU_SYM_HASH_CAP];
    std::fill_n(heads, TU_SYM_HASH_CAP, -1);
    env.sym_hash = heads;
    env.syms = syms;
    env.max_syms = 8;
    env.types = types;
    env.max_types = 64;
    env.custom_secs = secs;
    env.max_custom_secs = 8;
    env.cdata_items = items;
    env.max_cdata_items = 8;
    env.synth_names = synth;
    env.synth_cap = sizeof(synth);
    env.data = data;
    env.data_cap = sizeof(data);
    env.compile_flags = CF_AARCH64 | flags;
    env.single_threaded = 1;
    tu_init_builtin_types(env);

    // static __thread unsigned long x, y; static _Thread_local unsigned z = 7;
    // ++z; x = z; return x;
    uint8_t kinds[] = {TK_LBRACE, storage, TK_THREAD, qualifier,   TK_LONG,     TK_IDENT, TK_COMMA,
                       TK_IDENT,  TK_SEMI, TK_STATIC, TK_THREAD,   TK_UNSIGNED, TK_IDENT, TK_ASSIGN,
                       init,      TK_SEMI, TK_INC,    TK_IDENT,    TK_SEMI,     TK_IDENT, TK_ASSIGN,
                       TK_IDENT,  TK_SEMI, TK_RETURN, TK_IDENT,    TK_SEMI,     TK_RBRACE};
    constexpr unsigned n = sizeof(kinds);
    uint32_t off[n]{}, len[n]{}, match[n];
    std::fill_n(match, n, UINT32_MAX);
    uint16_t tf[n]{};
    uint64_t val[n]{};
    match[0] = n - 1;
    match[n - 1] = 0;
    off[7] = 1;
    off[12] = off[17] = off[21] = 2;
    val[14] = 7;
    for (unsigned i = 0; i < n; ++i)
        if (kinds[i] == TK_IDENT) {
            len[i] = 1;
            val[i] = fnv1a_hash(names + off[i], 1);
        }
    TokenStreamSoA ts{};
    ts.d_src = names;
    ts.d_kind = kinds;
    ts.d_val = val;
    ts.d_flags = tf;
    ts.d_off = off;
    ts.d_len = len;
    ts.d_match = match;
    ts.total_tokens = n;
    FuncScratch scratch{};
    FuncCompilerT<X64IrRec, false, false> fc{};
    fc.cur = TokCursor{&ts, 0, n, &scratch.dscr};
    fc.env = &env;
    fc.sc = &scratch;
    fc.local_hash_ptr = scratch.local_hash;
    std::fill_n(fc.local_hash_ptr, 256, -1);
    IrOp ops[64]{};
    fc.a = {ops, 0, 64};
    fc.func_type_id = env.num_types++;
    types[fc.func_type_id].kind = TY_FUNC;
    types[fc.func_type_id].base = TID_U64;
    fc.compile_function();
    if (storage != TK_STATIC || qualifier != TK_UNSIGNED || init != TK_INT ||
        (flags & (CF_A64_COFF | CF_A64_TINY))) {
        assert(fc.err_code == -102);
        return;
    }
    assert(!fc.err_code && !fc.a.overflow && fc.cur.pos == n);
    assert(env.num_syms == 3 && syms[0].val != syms[1].val);
    assert(syms[0].type_id == TID_U64 && syms[2].type_id == TID_U32);
    for (unsigned i = 0; i < 3; ++i) {
        assert(syms[i].is_tls && syms[i].linkage == LINK_STATIC);
        assert(syms[i].section == (i == 2 ? SEC_DATA : SEC_BSS));
        assert(scratch.locals[i].kind == 1 && scratch.locals[i].rbp_off == int(i));
    }
    assert(data[syms[2].val] == 7);

    // Both lowering passes must agree on the footprint of each TLS access.
    unsigned seen = 0;
    IrFuncMeta fm{};
    fm.ir_len = fc.a.pos;
    A64Emitter out{};
    unsigned words[512]{}, offsets[64]{};
    RelocRec rel[64]{};
    out.env = &env;
    out.entry(env.compile_flags, true);
    for (unsigned i = 0; i < fc.a.pos; ++i) {
        offsets[i] = out.pos;
        out.lower(ops[i], fc.a.pos - i, fm, nullptr);
    }
    assert(!out.error && out.pos <= 512 && out.nr <= 64);
    out = {};
    out.env = &env;
    out.code = words;
    out.rel = rel;
    out.entry(env.compile_flags, true);
    for (unsigned i = 0; i < fc.a.pos; ++i) {
        assert(out.pos == offsets[i]);
        unsigned first = out.nr;
        out.lower(ops[i], fc.a.pos - i, fm, offsets);
        assert(!out.error);
        if (ops[i].op != IR_LEA_RIP_RELOC)
            continue;
        bool pic = flags & CF_A64_PIC;
        assert(out.nr - first == (pic ? 4 : 2));
        unsigned id = ops[i].imm;
        assert(id == 0 || id == 2);
        seen |= 1u << id;
        unsigned desc[] = {562, 563, 564, 569}, ie[] = {541, 542};
        for (unsigned r = first; r < out.nr; ++r) {
            assert(rel[r].target_kind == REL_SYM && rel[r].target_id == id);
            assert((rel[r].type | (rel[r].type_hi << 8)) == (pic ? desc : ie)[r - first]);
        }
        assert(words[out.pos - 2] == 0xd53bd04c); // mrs x12,tpidr_el0
        assert(words[out.pos - 1] == (0x8b090180 | out.reg(ops[i].r1)));
    }
    assert(seen == ((1u << 0) | (1u << 2))); // x and z
    unsigned failed = UINT32_MAX;
    TuDesc tu{};
    k_a64_split_sections(&env, names, &failed, &tu, nullptr, nullptr, false);
    assert(failed == UINT32_MAX);
    for (unsigned i = 0; i < 3; ++i) {
        assert(syms[i].section >= SEC_FIRST_CUSTOM);
        auto& sec = secs[syms[i].section - SEC_FIRST_CUSTOM];
        assert(sec.is_tls && sec.is_write && sec.is_nobits == (i != 2));
    }
}

int main() {
    check(0);
    check(CF_A64_PIC | CF_A64_OPT);
    check(CF_A64_PIC | CF_DATA_SECTIONS | CF_A64_GNU);
    check(CF_A64_COFF);
    check(CF_A64_TINY);
    check(0, TK_STATIC, TK_INT, TK_AUTO);
    check(0, TK_STATIC, TK_INT, TK_REGISTER);
    check(0, TK_CONST);            // missing static
    check(0, TK_STATIC, TK_IDENT); // z = x is not a constant initializer
}
