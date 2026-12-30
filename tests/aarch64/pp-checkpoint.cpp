#include "cuda_runtime.h"
#include <algorithm>
#include <cassert>
#include <cstdint>
#include <string>
#define __constant__
struct uint4 { unsigned x, y, z, w; };
uint4 make_uint4(unsigned x, unsigned y, unsigned z, unsigned w) { return {x, y, z, w}; }
struct Index { unsigned x, y; };
Index blockIdx{}, threadIdx{}, blockDim{1, 1};
template<class T> T __ldg(const T* p) { return *p; }
template<class T> T atomicAdd(T* p, T n) { T old = *p; *p += n; return old; }
void atomicOr(unsigned* p, unsigned n) { *p |= n; }
void atomicMin(unsigned* p, unsigned n) { *p = std::min(*p, n); }
int __ffs(int x) { return __builtin_ffs(x); }
unsigned __popcll(uint64_t x) { return __builtin_popcountll(x); }
unsigned __vcmpeq4(unsigned, unsigned);
unsigned __funnelshift_r(unsigned lo, unsigned hi, unsigned shift) {
    return ((uint64_t(hi) << 32) | lo) >> (shift & 31);
}
#include "pp-device.hpp"

// Model the owning slab independently of the mutable wave buffers.
#undef CUDA_CHECK
#define CUDA_CHECK(expr) (expr)
enum { cudaMemcpyDeviceToHost, cudaMemcpyDeviceToDevice };
void cudaMemcpy(void* dest, const void* src, size_t n, int) { memcpy(dest, src, n); }
void cudaMemcpyAsync(void* dest, const void* src, size_t n, int) { memcpy(dest, src, n); }
struct GpuPpCache {
    unsigned num_vmd_defs, num_vmd_params, vmd_bytes;
    PpCheckpoint checkpoint{};
    struct {
        alignas(16) char bytes[4096];
        template<class T> T* ensure(size_t n) {
            assert(n <= sizeof(bytes));
            return reinterpret_cast<T*>(bytes);
        }
    } checkpoint_slab;
};
#include "pp-save.hpp"

static void private_lookups() {
    char text[128] = "TAG\0" "73\0" "ALIAS\0" "WRAP\0" "ALIAS + 1";
    VfsMacroDef defs[3]{};
    auto define = [&](int i, unsigned name, unsigned body, unsigned flags, unsigned extra) {
        auto& m = defs[i];
        m.name_off = name;
        m.name_len = strlen(text + name);
        m.name_hash = fnv1a_hash(text + name, m.name_len);
        m.body_off = body;
        m.body_len = strlen(text + body);
        m.num_params = -1;
        m.flags = flags;
        m.extra_flags = extra;
    };
    define(0, 0, 4, VMD_SIMPLE_LIT, VMDX_INPUT);
    define(1, 7, 0, 0, VMDX_SINGLE_IDENT);
    define(2, 13, 18, 0, 0);
    PpVfsShared sh{defs, nullptr, text};
    uint16_t heads[16];
    memset(heads, 0xff, sizeof(heads));
    alignas(16) PpMacroVer versions[4]{};
    uint32_t bloom[PP_BLOOM_WORDS]{};
    PpTuState st{heads, 16, 0, versions, 0, 4, bloom};
    for (unsigned i = 0; i < 3; ++i) pp_install_macro_def(st, sh, i);
    pp_undef_macro(st, sh, text, 3, defs[0].name_hash);
    GpuVfs vfs{};
    vfs.strict_pp = true;
    auto check = [&](std::string source, unsigned epoch, bool used, std::string expected) {
        char buf[256]{};
        alignas(16) char scratch[65536]{};
        PpScratch scr{scratch, 0, sizeof(scratch)};
        PpOutBuf out{buf, sizeof(buf)};
        PpExpCtx ctx{&st, &sh, &vfs, bloom, &scr};
        ctx.epoch = epoch;
        PpIterFrame frames[PP_ITER_MAX_STK]{};
        pp_expand_iter(ctx, 1, source.data(), source.size(), out, frames);
        assert(!out.overflow && !ctx.incomplete && ctx.private_read == used);
        std::string result;
        for (unsigned i = 0; i < out.len; ++i) if (!pp_is_gap(buf[i])) result += buf[i];
        assert(result == expected);
    };
    check("TAG", 3, true, "73");
    check("ALIAS", 3, true, "73");
    check("WRAP", 3, true, "73+1");
    check("WRAP", 4, false, "TAG+1");
    check("\"TAG\" __COUNTER__", 3, false, "\"TAG\"0");
}

// A later definition sets the TU bloom even though it is invisible at
// the expansion epoch. Neither that hint nor the stack boundary may
// change the argument at an earlier use.
static void nested_arguments() {
    char text[512]{};
    VfsMacroDef defs[8]{};
    VfsMacroParam params[8]{};
    VfsNrSeg segs[32]{};
    uint32_t global[PP_GBLOOM_WORDS]{}, nd=0, np=0, nt=0, ns=0;
    for (auto d : {"F(x) (x+1)", "later 99"})
        vfs_parse_define_shared(d, strlen(d), defs, &nd, 8, params, &np, 8, text, &nt, 512, global);
    for (unsigned i=0; i<nd; ++i) {
        blockIdx.x=i;
        k_vfs_classify_macros(defs, nd, params, text, global, nullptr, segs, &ns, 32);
    }
    blockIdx.x=0;
    assert(nd==2 && (defs[0].flags & VMD_FUNC_NO_RESCAN));
    PpVfsShared sh{defs, params, text, nullptr, 0, nullptr, segs};
    GpuVfs vfs{};
    vfs.strict_pp=true;
    for (unsigned wave : {0u,1u}) {
        uint16_t heads[32];
        memset(heads, 0xff, sizeof(heads));
        alignas(16) PpMacroVer versions[4]{};
        uint32_t bloom[PP_BLOOM_WORDS]{};
        PpTuState st{heads, 32, 0, versions, 0, 4, bloom};
        pp_install_macro_def(st, sh, 0);
        if (!wave) pp_install_macro_def(st, sh, 1);
        for (bool segments : {true,false}) {
            sh.nr_segs = segments ? segs : nullptr;
            for (unsigned n : {9u,10u,11u,32u,33u}) {
                std::string source="later", expected=source;
                for (unsigned j=0; j<n; ++j) {
                    source="F("+source+")";
                    expected="("+expected+"+1)";
                }
                alignas(16) char scratch[1048576]{};
                char output[2048]{};
                PpScratch scr{scratch, 0, sizeof(scratch)};
                PpOutBuf out{output, sizeof(output)};
                PpExpCtx ctx{&st, &sh, &vfs, bloom, &scr, nullptr, global};
                ctx.epoch=1;
                PpIterFrame frames[PP_ITER_MAX_STK]{};
                pp_expand_iter(ctx, 1, source.data(), source.size(), out, frames);
                if (n>32 || (n==32 && (!wave || !segments))) {
                    assert(ctx.incomplete);
                    continue;
                }
                assert(!ctx.incomplete && !out.overflow);
                std::string result;
                for (unsigned i=0; i<out.len; ++i) if (!pp_is_gap(output[i])) result+=output[i];
                assert(result==expected);
            }
        }
    }
}

// Verify the shortcut against the full rescan predicate on the slices
// actually returned by the argument collector and expansion probe.
static void unexpanded_arguments() {
    uint32_t bloom[PP_BLOOM_WORDS]{};
    PpTuState st{};
    VfsMacroDef m{};
    m.num_params = 1;
    enum Result { incomplete, needs_expansion, rescan, skip };
    auto check = [&](std::string input, Result expected, bool variadic = false) {
        m.is_variadic = variadic;
        uint32_t k = 0, lines = 0, off[4], len[4];
        int n = pp_collect_func_args(input.data(), input.size(), k, m, off, len, 4, lines);
        if (expected == incomplete) { assert(n == 0); return; }
        assert(n == (variadic ? 2 : 1));
        const char* a = input.data() + off[n - 1];
        unsigned al = len[n - 1];
        pp_trim_arg(a, al);
        bool expand = pp_slice_needs_expand_fast(a, al, st, bloom, nullptr, nullptr, 0);
        assert(expand == (expected == needs_expansion));
        if (!expand) {
            bool clean = pp_clean_unexpanded_arg(a, al);
            assert(clean == pp_is_clean_span(a, al) && clean == (expected == skip));
        }
    };
    const std::string prefix(127, '+');
    check(prefix + ")", rescan);
    check(prefix + ";)", skip);
    check(prefix + "x  )", rescan);
    check(prefix + "0" + PP_PAD + ")", rescan);
    check(" /*leading*/ " + prefix + R"(("),(", '\'', "/*"))" + " /*tail*/ )", skip);
    check("one," + prefix + ", (two, three)\n)", skip, true);
    check(prefix + " / 2;)", needs_expansion);
    check(prefix + " /*inside*/ ;)", needs_expansion);
    check(prefix + "\\\n;)", needs_expansion);
    check(prefix + "__COUNTER__;)", needs_expansion);
    check(prefix + "(x)", incomplete);
    check(prefix + "\"unterminated)", incomplete);
}

// Expanded text can be safe to rescan as a unit but still change the
// argument count or spelling lines. Check both decisions independently.
static void expanded_arguments() {
    const std::string prefix(127, '+');
    auto check = [&](std::string text, PpArgMemo expected) {
        // Give the classifier exactly len bytes, with no sentinel or padding.
        unsigned len = text.size();
        char* bytes = new char[len];
        memcpy(bytes, text.data(), len);
        assert(pp_classify_expanded_arg<true>(bytes, len) == expected);
        assert(pp_is_clean_span(bytes, len) == (expected >= ARG_RESCAN_SKIP));
        delete[] bytes;

        // Use ordinary collection as the reference for clean expansions.
        if (expected == ARG_COPY) return;
        text += ')';
        VfsMacroDef m{};
        m.num_params = 2;
        uint32_t k = 0, lines = 0, off[2], lengths[2];
        int n = pp_collect_func_args(text.data(), text.size(), k, m, off, lengths, 2, lines);
        assert(k == text.size());
        assert((n == 1 && lengths[0] == len && lines == 0) == (expected == ARG_FORWARDED));
    };
    check("", ARG_COPY);
    check(std::string(128, ' '), ARG_COPY);
    check(prefix, ARG_COPY);
    check(prefix + ";", ARG_FORWARDED);
    check(prefix + "x ", ARG_COPY);
    check(prefix + "(", ARG_COPY);
    check(prefix + ")(", ARG_COPY);
    check(prefix + "\"unfinished\\", ARG_COPY);
    check(prefix + "/*comment*/;", ARG_COPY);
    check(prefix + "\\\n;", ARG_COPY);
    check(prefix + "/", ARG_FORWARDED);
    check(prefix + R"src((a, "x),y", '\''))src", ARG_FORWARDED);
    check(prefix + "\"a\nb,\"", ARG_FORWARDED);
    check(prefix + ",(extra)", ARG_RESCAN_SKIP);
    check(prefix + "(a,\nb)", ARG_RESCAN_SKIP);
    check(prefix + ";\n " + PP_PAD, ARG_RESCAN_SKIP);
    check(prefix + ",(", ARG_COPY);
}

// A space before the delimiter in CONTROL keeps the same trimmed
// arguments but forces ordinary collection of the copied text.
static void forwarded_arguments() {
    char text[2048]{};
    VfsMacroDef defs[16]{};
    VfsMacroParam params[32]{};
    VfsNrSeg segs[64]{};
    uint32_t global[PP_GBLOOM_WORDS]{}, nd=0, np=0, nt=0, ns=0;
    for (auto d : {"PAIR(a,b) [a][b]", "FORWARD(x) PAIR(x,tail)", "CONTROL(x) PAIR(x ,tail)",
                   "MORE(x) FORWARD(x)", "SPLIT(x) x,(extra)", "VAR(...) PAIR(__VA_ARGS__,tail)",
                   "SUFFIX(x) PAIR(x+1,tail)", "PREFIX(x) PAIR(!x,tail)",
                   "REPEAT(x) PAIR((x,x), x)", "LATER(x) PAIR(head, x)",
                   "THREE(a,b,c) [a][b][c]", "AFTER(x) THREE(head, x)", "REUSE(x) THREE((x),x)",
                   "BOTH(x,y) PAIR(x,tail) PAIR(y,tail)", "REST(...) [__VA_ARGS__]", "LAST(x) REST(x)"})
        vfs_parse_define_shared(d, strlen(d), defs, &nd, 16, params, &np, 32, text, &nt, 2048, global);
    for (unsigned i=0; i<nd; ++i) {
        blockIdx.x=i;
        k_vfs_classify_macros(defs, nd, params, text, global, nullptr, segs, &ns, 64);
    }
    blockIdx.x=0;
    PpVfsShared sh{defs, params, text, nullptr, 0, nullptr, segs};
    GpuVfs vfs{};
    vfs.strict_pp=true;
    uint16_t heads[32];
    memset(heads, 0xff, sizeof(heads));
    alignas(16) PpMacroVer versions[16]{};
    uint32_t bloom[PP_BLOOM_WORDS]{};
    PpTuState st{heads, 32, 0, versions, 0, 16, bloom};
    for (unsigned i=0; i<nd; ++i) pp_install_macro_def(st, sh, i);
    auto expand = [&](std::string source) {
        // Match the VFS upload's tail padding for aligned word loads.
        unsigned size = source.size();
        source.resize(size + 16, '\0');
        alignas(16) char scratch[262144]{};
        char output[2048]{};
        PpScratch scr{scratch, 0, sizeof(scratch)};
        PpOutBuf out{output, sizeof(output)};
        PpExpCtx ctx{&st, &sh, &vfs, bloom, &scr, nullptr, global};
        ctx.epoch=st.epoch;
        PpIterFrame frames[PP_ITER_MAX_STK]{};
        pp_expand_iter(ctx, 1, source.data(), size, out, frames);
        assert(!ctx.incomplete && !out.overflow);
        return std::string(output, out.len);
    };
    const std::string arg = std::string(128, '+') + R"src((a, "x),y", '\''))src";
    for (auto a : {arg, " /*leading*/ " + arg + " /*tail*/", arg + "\n+2;", arg + " / 2;"})
        assert(expand("FORWARD(" + a + ")") == expand("CONTROL(" + a + ")"));
    auto check = [&](std::string source, std::string expected) {
        std::string result;
        for (char c : expand(source)) if (c != PP_PAD) result += c;
        assert(result == expected);
    };
    check("MORE(" + arg + ")", "[" + arg + "][tail]");
    check("LAST(" + arg + ")", "[" + arg + "]");
    check("BOTH(" + arg + ",!" + arg + ")", "[" + arg + "][tail] [!" + arg + "][tail]");
    check("SUFFIX(" + arg + ")", "[" + arg + "+1][tail]");
    check("PREFIX(" + arg + ")", "[!" + arg + "][tail]");
    check("REPEAT(" + arg + ")", "[(" + arg + "," + arg + ")][" + arg + "]");
    // Force a fresh expansion, then reuse it at two different depths.
    const std::string line_arg = "1+" + arg;
    check("REPEAT(__LINE__+" + arg + ")", "[(" + line_arg + "," + line_arg + ")][" + line_arg + "]");
    check("LATER(" + arg + ")", "[head][" + arg + "]");
    // Expansion and variadic tails can introduce top-level commas,
    // including on a second use of a memoized expansion.
    check("VAR(" + arg + ",(extra))", "[" + arg + "][(extra)]");
    check("FORWARD(SPLIT(" + arg + "))", "[" + arg + "][(extra)]");
    check("AFTER(SPLIT(" + arg + "))", "[head][" + arg + "][(extra)]");
    check("REUSE(SPLIT(" + arg + "))", "[(" + arg + ",(extra))][" + arg + "][(extra)]");
}

static void macro_history() {
    char text[64] = "TAG\0" "13\0" "FN\0" "a\0" "b\0" "a+1";
    char next[64];
    memcpy(next, text, sizeof(text));
    VfsMacroParam param{0, 10, 1}, other = param;
    VfsMacroDef defs[2]{};
    defs[0].num_params = -1;
    defs[0].extra_flags = VMDX_INPUT;
    defs[0].name_len = 3;
    defs[0].body_off = 4;
    defs[0].body_len = 2;
    defs[1].num_params = 1;
    defs[1].name_off = 7;
    defs[1].name_len = 2;
    defs[1].body_off = 14;
    defs[1].body_len = 3;
    VfsMacroDef reordered[] = {defs[1], defs[0]};
    PpMacroVer a[] = {{0, 1, UINT32_MAX}, {1, 2, 6}};
    PpMacroVer b[] = {{1, 1, UINT32_MAX}, {0, 2, 6}, {0, 8, UINT32_MAX}};
    PpCheckpoint old{a, 2, defs, &param, text};
    PpVfsShared sh{reordered, &other, next};
    PpTuState st{};
    st.macros = b;
    st.num_macros = 2;
    auto changed = [&]() {
        uint32_t cutoff = UINT32_MAX;
        for (unsigned i = 0; i < 3; ++i) {
            blockIdx.x = i;
            k_pp_compare_versions(old, sh, &st, &cutoff);
        }
        return cutoff;
    };
    next[4] = '9';
    assert(changed() == UINT32_MAX); // only an unread private value changed
    next[0] = 'B';
    assert(changed() == 1); // name change also invalidates negative lookups
    next[0] = 'T';
    reordered[1].extra_flags = 0;
    assert(changed() == 1);
    reordered[1].extra_flags = VMDX_INPUT;
    other.off = 12;
    assert(changed() == 2); // identical replacement tokens, different parameter
    other = param;
    next[16] = '2';
    assert(changed() == 2);
    next[16] = '1';
    b[1].undef_epoch = 4;
    assert(changed() == 4);
    b[1].undef_epoch = UINT32_MAX;
    assert(changed() == 6);
    b[1].undef_epoch = 6;
    st.num_macros = 1;
    assert(changed() == 2);
    st.num_macros = 3;
    assert(changed() == 8);
}

static void restore_and_replay() {
    char paths[128] = "/inc/h\0" "shared\0";
    std::string packed(paths, 14);
    auto maps = pack_input_maps({{"/inc/=old/"}, {"/inc/=old/", "/obj/=x/"}, {"/inc/=new/"}}, packed);
    memcpy(paths, packed.data(), packed.size());
    VfsFileEntry files[2]{};
    files[0].path_len = 6;
    files[0].macro_off = 7;
    files[0].macro_len = 6;
    files[1] = files[0];
    char source[64] = "BODY__BODY";
    PpChunk chunk{0, 0, 0, 4, 10, 3, 0};
    PpExpansion saved{2, 8, false};
    uint32_t offsets[] = {0, 11};
    GpuVfs vfs{};
    vfs.d_files = files;
    vfs.num_files = 2;
    vfs.d_paths = paths;
    vfs.paths_size = sizeof(paths);
    vfs.d_data = source;
    vfs.data_size = sizeof(source);
    GpuPpCache cache{};
    PpTuState first{};
    first.input_map_off = maps[0];
    char output[12] = "saved text!";
    pp_save_checkpoint(cache, vfs, {}, first, &chunk, 1, &saved, offsets, output);
    auto& old = cache.checkpoint;
    output[0] = '?';
    offsets[1] = 1;
    source[0] = 'X';
    assert(old.output[0] == 's' && old.offsets[1] == 11 && old.data[0] == 'B');
    PpChunk now{1, 1, 6, 4, 10, 3, 0};
    auto valid = [&](unsigned map, unsigned cutoff = 4) {
        return pp_can_restore(old, 0, vfs, map, now, cutoff);
    };
    assert(valid(maps[1]) && !valid(maps[2]) && !valid(0) && !valid(maps[1], 3));
    old.map_off = 0;
    assert(valid(0));
    files[1].macro_off = 0;
    assert(!valid(0));
    files[1] = files[0];
    old.map_off = maps[0];
    source[7] = 'X';
    assert(!valid(maps[1]));
    source[7] = 'O';
    now.flags = CHK_HAS_CONT;
    assert(!valid(maps[1]));
    now.flags = 0;
    PpExpansion used{2, 8, true};
    old.expansions = &used;
    assert(!valid(maps[1]));
    old.expansions = &saved;
    now.line_start++;
    assert(!valid(maps[1]));
    now.line_start--;

    PpTuState states[2]{};
    states[0].input_map_off = maps[2];
    states[1].input_map_off = maps[1];
    source[0] = 'B';
    PpChunk chunks[] = {chunk, now};
    uint32_t cutoffs[] = {4, 4}, starts[] = {0, 1, 2}, ids[] = {1, 0};
    uint32_t n = 2, misses[2]{}, remaining = 0, lengths[2]{}, counts[2]{};
    uint64_t stage[2]{};
    PpExpansion current[2]{};
    for (blockIdx.x = 0; blockIdx.x < 2; ++blockIdx.x)
        k_pp_restore_expansions(old, vfs, states, cutoffs, chunks, starts, ids, &n, misses,
                                &remaining, lengths, stage, counts, current);
    assert(remaining == 1 && misses[0] == 0 && !counts[0] && !lengths[0]);
    assert(lengths[1] == 11 && stage[1] == uint64_t(STAGE_TAG_HCACHE) << 32 && counts[1] == 2);
    uint32_t bases[2]{}, replay[2]{}, size = 0, overlaps = 0;
    blockIdx.x = 1;
    k_pp_counter_bases(starts, 2, 8, counts, bases, replay, &size, current, stage, &overlaps);
    assert(!size && !overlaps);
    k_pp_counter_bases(starts, 2, 0, counts, bases, replay, &size, current, stage, &overlaps);
    assert(size == 1 && replay[0] == 1 && bases[1] == 0 && overlaps == 1);
    size = 0;
    stage[1] = 0;
    k_pp_counter_bases(starts, 2, 9, counts, bases, replay, &size, current, stage, &overlaps);
    assert(size == 1 && bases[1] == 9 && overlaps == 1);
    vfs.data_size = 64u << 20;
    pp_save_checkpoint(cache, vfs, {}, first, &chunk, 1, &saved, offsets, output);
    assert(cache.checkpoint.num_chunks == 0);
}

int main() {
    unexpanded_arguments();
    expanded_arguments();
    forwarded_arguments();
    nested_arguments();
    private_lookups();
    macro_history();
    restore_and_replay();
}
