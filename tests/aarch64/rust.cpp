// Single-process CPU harness for the production lexer and device parser.
#include <cassert>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
#include "cuda_runtime.h"
#define GPUCC_LEXER_DEVICE_ONLY
#define __shared__
#define __syncthreads() ((void)0)
template<class T> T __ldg(const T* p) { return *p; }
struct Index { unsigned x; };
static Index blockIdx{}, threadIdx{}, blockDim{1};
#include "gpu_lexer.cuh"
#include "gpu_rust.cuh"

struct Input {
    TokenStreamSoA ts{};
    std::string src;
    std::vector<uint8_t> kinds;
    std::vector<uint32_t> offsets, lengths;
    std::vector<uint64_t> values;
    std::vector<uint16_t> flags;

    explicit Input(std::string text, bool rust = true) : src(text + '\n') {
        src.push_back(0);
        ts.d_src = src.data();
        unsigned n = ts.src_size = src.size();
        kinds.resize(n);
        offsets.resize(n);
        lengths.resize(n);
        values.resize(n);
        flags.resize(n);
        ts.d_kind = kinds.data();
        ts.d_off = offsets.data();
        ts.d_len = lengths.data();
        ts.d_val = values.data();
        ts.d_flags = flags.data();

        // Serial prefix scan, real chunk boundaries, count and emit helpers.
        unsigned chunks = (n + LEX_CHUNK - 1) / LEX_CHUNK;
        std::vector<unsigned> starts(chunks), counts(chunks), packed(n);
        std::vector<uint16_t> packed_kinds(n);
        uint8_t state = S_CODE;
        for (unsigned i = 0; i < n; ++i) {
            if (!(i % LEX_CHUNK)) starts[i / LEX_CHUNK] = find_chunk_safe_start(src.data(), n, i, state);
            state = dfa_apply(dfa_char_trans(src[i]), state);
        }
        for (unsigned i = 0; i < chunks; ++i) {
            threadIdx.x = i;
            k_lex_count_chunks(src.data(), n, starts.data(), counts.data(), chunks, !rust);
            unsigned end = i+1 < chunks ? starts[i+1] : n;
            unsigned count = tokenize_range<true>(src.data(), n, starts[i], end, ts.total_tokens,
                ts.d_kind, ts.d_off, ts.d_len, nullptr, ts.d_flags, 0, nullptr, nullptr, !rust);
            assert(count == counts[i]);
            unsigned packed_count = tokenize_range<true, true>(src.data(), n, starts[i], end, 0,
                nullptr, nullptr, nullptr, nullptr, nullptr, starts[i], packed.data(), packed_kinds.data(), !rust);
            assert(packed_count == count);
            for (unsigned j = 0; j < count; ++j) {
                unsigned k = ts.total_tokens + j;
                assert(offsets[k] == starts[i] + (packed[j] >> 16));
                assert(lengths[k] == (packed[j] & 65535));
                assert(kinds[k] == (packed_kinds[j] & 255));
                assert(flags[k] == (packed_kinds[j] >> 8));
            }
            ts.total_tokens += count;
        }
        for (threadIdx.x = 0; threadIdx.x < ts.total_tokens; ++threadIdx.x)
            k_lex_classify_tokens(ts.d_src, ts.d_kind, ts.d_off, ts.d_len, ts.d_val, ts.d_flags, ts.total_tokens);
    }
};

static void check(const std::string& rust, const std::string& c = "", const uint32_t* cfg = nullptr) {
    Input input(rust);
    auto& ts = input.ts;
    TuDesc tu{};
    gpu_rust::k_lower(ts, &tu, cfg);
    bool ok = !tu.error_code;
    if (ok != !c.empty()) {
        fprintf(stderr, "unexpected %s at line %u in %s\n", ok ? "acceptance" : "rejection",
                tu.error_line, rust.c_str());
        abort();
    }
    if (!ok) {
        assert(tu.error_line && !tu.tok_count);
        return;
    }
    assert(tu.pp_len == ts.src_size && tu.pp_off == 0);
    Input reference(c, false);
    assert(tu.tok_count <= ts.total_tokens && tu.tok_count == reference.ts.total_tokens);
    for (unsigned i = 0; i < tu.tok_count; ++i) {
        assert(ts.d_kind[i] == reference.kinds[i]);
        assert(ts.d_flags[i] == reference.flags[i]);
        assert(!i || ts.d_off[i-1] <= ts.d_off[i]);
        assert(ts.d_off[i] + ts.d_len[i] <= ts.src_size);
        if (ts.d_kind[i] == TK_IDENT || ts.d_kind[i] == TK_INT)
            assert(ts.d_val[i] == reference.values[i]);
        if (ts.d_kind[i] == TK_IDENT)
            assert(input.src.substr(ts.d_off[i], ts.d_len[i]) ==
                   reference.src.substr(reference.offsets[i], reference.lengths[i]));
    }
}

static void cfg_tests() {
    gpu_rust::CfgOptions options;
    assert(options.pack().empty());
    std::istringstream input("--cfg=CONFIG_NET\r\n--cfg=CONFIG_NET=\"y\"\n"
                             "--cfg=CONFIG_ID=\"a b=c\"\n--cfg=CONFIG_NET_DEV=\"m\"");
    std::string first;
    std::getline(input, first);
    assert(options.response(input, first));
    assert(options.add("MODULE"));
    assert(options.add("CONFIG_NET")); // a repeat does not replace the valued entry
    assert(options.add("CONFIG_NET=\"m\""));
    const auto data = options.pack();
    assert(data[0] == 6);
    for (const auto& key : options.entries)
        assert(gpu_rust::configured(data.data(), key.data(), key.size()));
    for (const auto& key : {"CONFIG", "CONFIG_NET_D", "CONFIG_NET_DEV", "MODULES",
                            "CONFIG_NET=\"n\"", "CONFIG_ID=\"a b\""})
        assert(!gpu_rust::configured(data.data(), key, strlen(key)));
    for (auto arg : {"", "A=B", "A=1", "A=\"x\" ", "A=\"x\"junk", "A=\"a\\n\"", "A=\"x\n\"",
                     "A=\x01", "CFG-X", "Self", "target_arch=\"aarch64\"", "unix", "A$B"})
        assert(!options.add(arg));
    assert(!options.add(std::string("X\0Y",3)));
    assert(!options.add(std::string(gpu_rust::max_cfg_bytes+1,'X')));
    for (auto line : {"--cfg=BAD=unquoted", "--cfg=UNTERMINATED=\"a", "", "-Coverflow-checks=y",
                      "--cfg=A --cfg=B", "@more", "other.rs"}) {
        std::istringstream bad(line + std::string("\n"));
        assert(!options.response(bad, "--cfg=OK"));
    }

    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    const std::string one = api + "pick()->u32{1}", two = api + "pick()->u32{2}";
    const std::string c1 = "unsigned int pick(void){return 1U;}";
    const std::string c2 = "unsigned int pick(void){return 2U;}";
    const std::string variants = pre + "#[cfg(MODULE)]" + one + "#[cfg(not(MODULE))]" + two;
    check(variants, c1, data.data());
    check(variants, c2);
    check(pre + "#[cfg(all(CONFIG_NET, CONFIG_NET = \"y\", CONFIG_NET=\"m\","
          "any(CONFIG_NET_DEV, CONFIG_NET_DEV=\"m\",), not(CONFIG_NET_DEV),))]"
          "#[cfg(CONFIG_ID = \"a b=c\")]" + one, c1, data.data());
    check(pre + "#[cfg(any())]" + one + "#[unsafe(no_mangle)] #[cfg(all())]"
          "pub extern \"C\" fn pick()->u32{2}", c2);
    check(pre + "#[cfg(CONFIG_NET)] #[cfg(MISSING)]" + one + two, c2, data.data());
    check(pre + one + "#[cfg(MISSING)]" + two, c1, data.data());
    check(pre + "#[cfg(MODULE)]" + one + two, "", data.data()); // duplicate active symbol
    check(pre + "#[cfg(MISSING)]" + one, "", data.data()); // no active symbol
    check(pre + "#[cfg(MISSING)]" + api + "bad()->u32{unknown()}" + two, "", data.data());
    check(pre + "#[cfg(MISSING)] #[allow(dead_code)]" + one + two, "", data.data());
    check(pre + "#[cfg(MISSING)]" + api + "bad(x:i32)->u32{x}" + two, "", data.data());
    check(pre + "#[no_mangle]" + one);
    for (auto pred : {"", "not()", "not(A,B)", "A,B", "any(,)", "all(A,,B)", "A==\"y\"",
                      "A=1", "A=L\"y\"", "A=\"a\\n\"", "unknown(A)", "target_os=\"linux\"",
                      "any(MODULE, unsupported())", "all(MISSING, X=bad)", "unix", "CONFIG$A",
                      "not(not(not(not(not(not(not(not(not(A)))))))))"})
        check(pre + "#[cfg(" + pred + ")]" + one + api + "ok()->u32{2}", "", data.data());
    check(pre + "#[cfg(not(not(not(not(not(not(not(not(MODULE)))))))))]" + one, c1, data.data());

    const std::string body = pre + api + "choose(x:i32)->i32{";
    const std::string select = body + "if cfg!(all(MODULE,CONFIG_NET=\"m\")) {x+2} else {!x}}";
    check(select, "unsigned int choose(unsigned int x){return x+2U;}", data.data());
    check(select, "unsigned int choose(unsigned int x){return ~x;}");
    check(body + "return if cfg!(not(MODULE)) {0} else {x};}",
          "unsigned int choose(unsigned int x){return x;}", data.data());
    for (auto expr : {"if cfg!(MODULE) {x} else {bad()}", "if cfg!(MISSING) {1u32} else {x}",
                      "if cfg!(MODULE) {x}", "if cfg!(MODULE) {x;} else {x}", "cfg!(MODULE)",
                      "if cfg!(MODULE,FOO) {x} else {1}", "if cfg!(MODULE) {x} else {1} + 1"})
        check(body + expr + "}", "", data.data());

    // Optional read-only check with a generated Kbuild response file.
    if (auto path = getenv("GPUCC_TEST_RUST_CFG")) {
        std::ifstream file(path);
        gpu_rust::CfgOptions generated;
        assert(std::getline(file, first) && generated.response(file, first));
        const auto table = generated.pack();
        for (const auto& key : generated.entries)
            assert(gpu_rust::configured(table.data(), key.data(), key.size()));
        printf("Verified %u generated Rust cfg entries\n", table[0]);
    }
}

int main() {
    cfg_tests();
    const std::string pre = "#![no_std]\n", api = "#[no_mangle]\npub extern \"C\" fn ";
    const std::string f = api + "f(x:i32)->i32{x}", body = pre + api + "f(x:i32)->i32{";
    check(pre + f, "# 1 \"file\"\nunsigned int f(unsigned int x){return x;}");
    check("// ordinary comment\r\n" + pre + f +
          "\n#[unsafe(no_mangle)] pub extern \"C\" fn mask(a:u64, b:u64,)->u64{\n"
          "return (!a ^ b) & 0xffu64; // mask\n}\n" + api + "answer()->u32{00042}",
          "unsigned int f(unsigned int x){return x;}"
          "unsigned long mask(unsigned long a,unsigned long b){return (~a ^ b) & 255UL;}"
          "unsigned int answer(void){return 42U;}");
    check(pre + api + "sub(a:i64,b:i64)->i64{a - b * 3i64}" +
          api + "minimum()->i64{-9223372036854775808}" +
          api + "maximum()->u64{18446744073709551615u64}",
          "unsigned long sub(unsigned long a,unsigned long b){return a - b * 3UL;}"
          "unsigned long minimum(void){return -9223372036854775808UL;}"
          "unsigned long maximum(void){return 18446744073709551615UL;}");
    check(pre + api + "mix(a:u32,b:u32,c:u32,d:u32,e:u32,f:u32,g:u32,h:u32)->u32{(a+b)*(g|h)}",
          "unsigned int mix(unsigned int a,unsigned int b,unsigned int c,unsigned int d,"
          "unsigned int e,unsigned int f,unsigned int g,unsigned int h){return (a+b)*(g|h);}");
    for (auto expr : {"", "x;", "return x", "return x; x", "x y", "x +", "x()", "unknown",
                      "let y = x; y", "x as i32", "if x {1} else {2}", "x / 2", "x << 1",
                      "x && x", "x == x", "((x)", "x)", "()", "x @", "x \\", "x /*",
                      "0x", "3u", "3u32", "123abc", "1.0", "1e2", "2147483648", "-2147483649",
                      "1_0", "x /* nested /* */", "((((( ((((x)))) )))))"})
        check(body + expr + "}");
    for (auto sig : {"f(a:u32)->i32{a}", "f(a:u32,b:i32)->u32{a}", "f(x:i32,x:i32)->i32{x}",
                     "f(_:u32)->u32{1}", "f(mut x:i32)->i32{x}", "f(a:&i32)->i32{*a}",
                     "f()->u32{-1}", "f()->u32{4294967296}", "f()->u64{18446744073709551616}",
                     "f()->bool{true}", "f<T>(x:T)->T{x}", "f()->i64{1i32}", "let()->u32{1}",
                     "a$b()->u32{1}", "__builtin_fake()->u32{1}", "f(match:i32)->i32{match}",
                     "f(a:u32,b:u32,c:u32,d:u32,e:u32,f:u32,g:u32,h:u32,i:u32)->u32{i}"})
        check(pre + api + sig);
    check("");
    check(pre);
    check(f);
    check(pre + f + f);
    check(pre + f + std::string(1, '\0') + f);
    check(pre + f + " @");
    check(pre + f + " /* unterminated");
    check(pre + f + "\nuse core::ptr;");
    check(pre + "#[cfg(any())]\n" + f);
    check(pre + "/// doc\n" + f);
    check(pre + "#define x 1\n" + f);
    check(pre + "pub extern \"C\" fn f()->i32{1}");
    check(pre + "#[no_mangle] pub extern \"Rust\" fn f()->i32{1}");
    check(pre + "#[no_mangle] pub extern \"C\"fn f()->i32{1}");
    check(pre + "#[no_mangle] pub fn f()->i32{1}");
    check(pre + api + std::string(64, 'a') + "()->i32{1}");

    std::string many = pre, expected;
    for (unsigned i = 0; i < gpu_rust::max_functions; ++i) {
        std::string name = "f" + std::to_string(i);
        many += api + name + "()->i32{1}\n";
        expected += "unsigned int " + name + "(void){return 1U;}";
    }
    check(many, expected);
    check(many + f);
    std::string chain = "x";
    for (int i = 0; i < 31; ++i) chain += "+x";
    check(body + "!" + chain + "}", "unsigned int f(unsigned int x){return ~" + chain + ";}");
    check(body + chain + "+x}");
    puts("Rust device lexer and lowering tests passed");
}
