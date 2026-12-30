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
#include <vector>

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

// Generate tokens and evaluate the same list in declaration order. Keep all
// names in one bucket so any change in publication order is visible too.
struct Enumerator {
    uint8_t kind = 0; // implicit, TK_INT, TK_CHAR, TK_PLUS or TK_MINUS
    int64_t literal = 0;
};

static void check_enum(const std::vector<Enumerator>& items, bool arm,
                       unsigned capacity = 96, bool expr = false) {
    TuEnv env{};
    TypeRec types[TID_FIRST_CUSTOM + 1]{};
    SymRec symbols[96]{};
    int32_t heads[TU_SYM_HASH_CAP], tags[TU_SYM_HASH_CAP];
    std::fill_n(heads, TU_SYM_HASH_CAP, -1);
    std::fill_n(tags, TU_SYM_HASH_CAP, -1);
    env.sym_hash = heads; env.tag_hash = tags;
    env.syms = symbols; env.max_syms = capacity;
    env.types = types; env.num_types = TID_FIRST_CUSTOM;
    env.max_types = TID_FIRST_CUSTOM + 1;
    env.single_threaded = 1;
    env.compile_flags = arm ? CF_AARCH64 : 0;

    TokenStreamSoA ts{};
    char names[96]{};
    uint8_t kinds[512]{TK_IDENT, TK_LBRACE};
    uint64_t vals[512]{1};
    uint32_t offsets[512]{}, lengths[512]{1};
    ts.d_val = vals; ts.d_src = names; ts.d_kind = kinds;
    ts.d_off = offsets; ts.d_len = lengths;
    assert(!items.empty() && items.size() < 96 && capacity > 0 && capacity <= 96);
    int64_t expected[96]{}, next = 0;
    unsigned p = 2, n = 0;
    for (auto item : items) {
        kinds[p] = TK_IDENT;
        vals[p] = uint64_t(++n) << 32;
        offsets[p] = n; lengths[p++] = 1;
        if (item.kind) {
            kinds[p++] = TK_ASSIGN;
            if (item.kind == TK_MINUS || item.kind == TK_PLUS) kinds[p++] = item.kind;
            kinds[p] = item.kind == TK_CHAR ? TK_CHAR : TK_INT;
            vals[p++] = item.literal;
            next = item.kind == TK_MINUS ? -item.literal : item.literal;
        }
        expected[n] = next++;
        kinds[p++] = TK_COMMA;
    }
    kinds[p] = TK_RBRACE;
    run_warp([&] { exec_fast_enum_warp_dev(ts, env, 1, p, 0, expr, tid); });

    unsigned kept = std::min(n, capacity - 1);
    assert(env.num_syms == kept + 1 && bool(env.symbols_exhausted) == (kept < n));
    assert(tags[1] == 0 && symbols[0].type_id == TID_FIRST_CUSTOM);
    assert(heads[0] == (kept ? int(kept) : -1));
    for (unsigned i = 1; i <= kept; ++i) {
        assert(symbols[i].kind == SYM_ENUMVAL && symbols[i].name_off == i);
        assert(symbols[i].val == expected[i]);
        assert(symbols[i].next_hash == (i == 1 ? -1 : int(i - 1)));
    }
    auto [lo, hi] = std::minmax_element(expected + 1, expected + n + 1);
    const TypeRec& type = types[TID_FIRST_CUSTOM];
    unsigned width = (*lo < INT32_MIN || *hi > UINT32_MAX) ? 8 : 4;
    assert(type.size == width && type.align == width && type.definition_end == p + 1);
    assert(bool(type.is_unsigned) == (*lo >= 0 && (arm || *hi > INT32_MAX)));
}

// Compare the bounded scan with a full walk, including unmatched prefixes,
// an early close followed by more tokens, and identifiers in nested arguments.
static void check_attributes() {
    constexpr uint8_t alphabet[] = {TK_LPAREN, TK_RPAREN, TK_IDENT, TK_COMMA};
    uint8_t tokens[10] = {TK_ATTRIBUTE, TK_LPAREN};
    for (unsigned code = 0; code < (1u << 16); ++code) {
        for (unsigned i = 0; i < 8; ++i) tokens[i + 2] = alphabet[(code >> (2 * i)) & 3];
        for (unsigned end = 2; end <= 10; ++end) {
            unsigned pos = 2, depth = 1, first = end, limit = end;
            while (pos < end && depth) {
                if (tokens[pos] == TK_LPAREN) ++depth;
                if (tokens[pos] == TK_RPAREN) --depth;
                if (tokens[pos] == TK_IDENT) {
                    first = std::min(first, pos);
                    limit = pos + 1;
                }
                ++pos;
            }
            auto span = scan_decl_attrs(tokens, 1, end);
            assert(span.end == pos && span.closed == (depth == 0));
            assert(span.first == first && span.limit == limit);
        }
    }

    // Adjacent lists reuse the full argument range for aligned(32). Both
    // the single identifier and the last identifier must reach the handler.
    uint8_t kinds[] = {
        TK_EXTERN, TK_ATTRIBUTE, TK_LPAREN, TK_LPAREN, TK_IDENT, TK_RPAREN, TK_RPAREN,
        TK_ATTRIBUTE, TK_LPAREN, TK_LPAREN, TK_IDENT, TK_LPAREN, TK_INT, TK_RPAREN,
        TK_COMMA, TK_IDENT, TK_RPAREN, TK_RPAREN, TK_INT_KW, TK_IDENT, TK_SEMI
    };
    uint64_t values[21]{};
    values[4] = decl_fnv1a_cstr("used");
    values[10] = decl_fnv1a_cstr("aligned");
    values[12] = 32;
    values[15] = decl_fnv1a_cstr("weak");
    TokenStreamSoA ts{};
    ts.d_kind = kinds;
    ts.d_val = values;
    TuEnv env{};
    TokCursor cur{&ts, 1, 20};
    uint16_t flags = 0, align = 0;
    skip_gnu_attrs(cur, env, flags, align);
    assert(cur.pos == 18 && flags == (SF_USED | SF_WEAK) && align == 32);
    assert(!try_exec_fast_extern_var_dev(ts, env, 0, 20)); // weak needs full parsing
    values[15] = decl_fnv1a_cstr("used");
    assert(!try_exec_fast_extern_var_dev(ts, env, 0, 17)); // missing outer close
}

// GNU aligned on the typedef controls placement of a field, without
// introducing padding into the alias or changing the original tag.
static void check_typedef_alignment() {
    uint8_t kinds[] = {TK_ATTRIBUTE, TK_LPAREN, TK_LPAREN, TK_IDENT, TK_RPAREN, TK_RPAREN, TK_SEMI};
    uint64_t values[7]{};
    TokenStreamSoA ts{};
    ts.d_kind = kinds;
    ts.d_val = values;
    TuEnv env{};
    TypeRec types[TID_FIRST_CUSTOM + 8]{};
    FieldRec fields[4]{};
    env.types = types;
    env.max_types = TID_FIRST_CUSTOM + 8;
    env.fields = fields;
    env.max_fields = 4;
    env.single_threaded = 1;
    env.compile_flags = CF_AARCH64;
    tu_init_builtin_types(env);
    TokCursor cur{&ts, 0, 7};
    for (uint64_t name : {decl_fnv1a_cstr("aligned"), decl_fnv1a_cstr("__aligned__")}) {
        cur.pos = 0;
        values[3] = name;
        uint16_t flags = SF_TYPEDEF, align = 0;
        skip_gnu_attrs(cur, env, flags, align);
        assert(cur.pos == 6 && align == 16);
    }
    TypeRec tag{};
    tag.kind = TY_STRUCT;
    tag.is_complete = 1;
    tag.align = 8;
    tag.size = 24;
    tag.members_count = 1;
    fields[0].type_id = tu_make_array(env, TID_I64, 3, true);
    unsigned original = tu_alloc_type(env, tag);
    unsigned ptr = tu_make_ptr(env, original);
    unsigned alias = aligned_typedef(env, cur, original, 16);
    assert(types[original].align == 8 && types[original].ptr_tid == ptr);
    assert(alias != original && types[alias].size == 24 && types[alias].align == 16);
    assert(types[alias].members_count == 1 && types[alias].ptr_tid == UINT32_MAX);
    assert(aligned_typedef(env, cur, alias, 16) == alias);
    assert(types[aligned_typedef(env, cur, TID_I32, 16)].size == 4);
    TypeRec wrapper{};
    wrapper.kind = TY_STRUCT;
    wrapper.members_start = 1;
    wrapper.members_count = 3;
    fields[1].type_id = fields[3].type_id = TID_I8;
    fields[2].type_id = alias;
    unsigned outer = tu_alloc_type(env, wrapper);
    assert(layout_struct_fields_dev(env, outer, false, false, 0, true));
    assert(fields[2].offset == 16 && fields[3].offset == 40);
    assert(types[outer].size == 48 && types[outer].align == 16);
}

int main() {
    check_attributes();
    check_typedef_alignment();
    {
        TuEnv target{};
        target.compile_flags=CF_AARCH64 | CF_KERNEL_MODEL;
        assert(!decl_section_const(target, SF_PTR_DECL | SF_CONST));
        assert(decl_section_const(target, SF_PTR_DECL | SF_PTR_CONST));
        assert(decl_section_const(target, SF_PTR_DECL | SF_PTR_CONST | SF_CONST));
        assert(!decl_section_const(target, SF_PTR_DECL));
        assert(decl_section_const(target, SF_CONST));
        assert(!decl_section_const(target, 0));
    }
    // The second assignment starts in lane 31 and spans the window boundary.
    // Its run crosses an implicit-only window before several more resets.
    std::vector<Enumerator> mixed(48);
    mixed[0] = {TK_PLUS, 7};
    mixed[14] = {TK_MINUS, 11};
    mixed[36] = {TK_CHAR, 65};
    mixed[38] = {TK_INT, UINT32_MAX};
    mixed[41] = {TK_INT, 0};
    check_enum(mixed, true);
    check_enum(mixed, false, 20); // overflow still contributes to type selection
    check_enum({{}, {TK_INT, INT32_MAX}, {}}, false);
    check_enum({{TK_INT, UINT32_MAX}, {}}, true);
    check_enum({{}, {TK_MINUS, 2147483648LL}, {}}, true);
    check_enum({{}, {TK_MINUS, 2147483649LL}, {TK_INT, 1}}, false);
    check_enum({{}, {TK_INT, 20}, {}}, false);
    check_enum({{}, {TK_INT, 20}, {}}, true);
    check_enum({{TK_INT, 20}}, true, 96, true); // ordered expression path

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
