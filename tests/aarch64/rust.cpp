// Single-process CPU harness for the production lexer and device parser.
#include <cassert>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
#include "../lexer-device.hpp"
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
            if (!(i % LEX_CHUNK)) starts[i / LEX_CHUNK] = find_chunk_safe_start(src.data(), n, i, state, !rust);
            state = dfa_apply(dfa_char_trans(src[i], !rust), state);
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

static void check(const std::string& rust, const std::string& c = "", const uint32_t* cfg = nullptr,
                  RustOptions options = {}) {
    Input input(rust);
    auto& ts = input.ts;
    ts.rust_options=options;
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

static void edition_tests() {
    const std::string pre="#![no_std]\n", api="pub extern \"C\" fn ";
    const std::string bare="#[no_mangle]", wrapped="#[unsafe(no_mangle)]";
    const std::string item="unit()->u32{1}", result="unsigned int unit(void){return 1U;}";
    for (uint16_t year : {2018,2021,2024}) {
        RustOptions opts{false,false,year};
        check(pre+bare+api+item,year==2024 ? "" : result,nullptr,opts);
        check(pre+"#[export_name=\"unit\"]"+api+"renamed()->u32{1}",year==2024 ? "" : result,nullptr,opts);
        check(pre+wrapped+api+item,result,nullptr,opts);
        check(pre+"#[unsafe(export_name=\"unit\")]"+api+"other()->u32{1}",result,nullptr,opts);
        check(pre+wrapped+"pub extern\"C\" fn "+item,year==2018 ? result : "",nullptr,opts);
        check(pre+wrapped+api+"gen()->u32{1}",year==2024 ? "" : "unsigned int gen(void){return 1U;}",nullptr,opts);
        check(pre+wrapped+api+"f(gen:u32)->u32{gen}",year==2024 ? "" :
              "unsigned int f(unsigned int gen){return gen;}",nullptr,opts);
        check(pre+"#[unsafe(export_name=\"gen\")]"+api+item,"unsigned int gen(void){return 1U;}",nullptr,opts);
        for (auto name : {"async","await","try","dyn","r#gen"})
            check(pre+wrapped+api+name+"()->u32{1}","",nullptr,opts);
        check(pre+wrapped+"unsafe extern \"C\" { fn x(); }","",nullptr,opts);
        check(pre+"#[track_caller]"+wrapped+"pub fn fail(s:&'static str)->!{panic!(s)}","",nullptr,opts);
    }
    RustOptions checked{false,true,2021};
    auto body=pre+bare+api+"f(x:i32)->i32{";
    for (auto expr : {"x+1","x-1","x*2","-x","let y=x+1; y","if cfg!(OK){x}else{x-1}"})
        check(body+expr+"}","",nullptr,checked);
    check(body+"x & -1}","unsigned int f(unsigned int x){return x & -1U;}",nullptr,checked);
    check(pre+"const X:u32=1+2;"+bare+api+"unit()->u32{X}","unsigned int unit(void){return 3U;}",nullptr,checked);
}

static void export_tests() {
    const std::string pre = "#![no_std]\n", api = "pub extern \"C\" fn ";
    const std::string fn = api + "local(x:u32)->u32{x}";
    const std::string attr = "#[export_name = \"abi_v2\"]";
    const std::string first = attr + fn;
    const std::string abi = "unsigned int abi_v2(unsigned int x){return x;}";
    check(pre + first, abi);
    check(pre + "/// Alias.\r\ntype Word=u32;\n///\nconst N:Word=3;\n"
                "/// Exported entry.\n#[unsafe(export_name=\"entry_2\")]"
                "/// Additional docs.\n#[cfg(all())]\n///\n" + api +
                "local(x:Word)->u32{x+N} /// More.\n#[no_mangle]" + api + "zero()->u64{0}",
          "unsigned int entry_2(unsigned int x){return x+3U;}"
          "unsigned long zero(void){return 0UL;}");
    check(pre + "#[cfg(any())]" + first + first, abi);
    check(pre + first + attr + "#[cfg(any())]" + fn, abi);
    check(pre + first + "#[unsafe(export_name=\"local\")]" + api + "abi_v2()->u32{0}",
          abi + "unsigned int local(void){return 0U;}");

    // The source name and the external symbol must each remain unique even
    // after in-place emission has overwritten the original function tokens.
    const std::string middle = "#[no_mangle]" + api + "middle(a:u64,b:u64)->u64{a+b}";
    check(pre + first + middle + "#[export_name=\"other\"]" + fn);
    check(pre + first + middle + attr + api + "other()->u32{1}");
    check(pre + first + "#[no_mangle]" + api + "abi_v2()->u32{1}");
    check(pre + "#[no_mangle]" + api + "abi_v2()->u32{1}" + first);
    check(pre + "const local:u32=1;" + first);
    check(pre + attr + "pub fn local()->u32{0}");
    check(pre + attr + "pub const fn local()->u32{0}");
    for (auto bad : {"#[inline]", "#[inline(always)]", "#[inline()]", "#[inline(never,)]",
                     "#[cold()]", "#[cold]#[cold]", "#[inline(never)]#[inline(never)]",
                     "#[unsafe(cold)]", "#[unsafe(inline(never))]"})
        check(pre + bad + first);
    check(pre + "#[track_caller]" + first);
    check(pre + "#[cfg(any())]#[inline(always)]" + first + first);
    check(pre + "#[inline(never)]#[no_mangle]" + api + "sum(a:i32,b:i32)->i32{a+b}"
          "#[no_mangle]" + api + "swapped(x:i32,y:i32)->i32{sum(y,x)}");
    check(pre + "#[cfg(any())]#[inline(never)]#[cold]" + first + first, abi);
    const std::string target = "#[inline(never)]#[no_mangle]" + fn;
    check(pre + "#[inline(never)]" + first + "#[no_mangle]" + api + "g(x:u32)->u32{local(x)}");
    check(pre + "#[cfg(any())]" + target + "#[no_mangle]" + api + "g(x:u32)->u32{local(x)}");
    check(pre + "#[no_mangle]" + fn + "#[no_mangle]" + api + "g(x:u32)->u32{local(x)}");
    for (auto bad : {"g()->u32{local()}", "g(x:u64)->u64{local(x)}", "g(x:u32)->u32{local(1)}",
                     "g(x:u32)->u32{local(x)+1}", "g(x:u32)->u32{local(x,x)}",
                     "g(x:u32)->u32{other(x)}", "g(x:u32)->u32{let y=x; local(y)}",
                     "g(local:u32)->u32{local(local)}", "g(x:u32)->u32{g(x)}"})
        check(pre + target + "#[no_mangle]" + api + bad);
    check(pre + "#[no_mangle]" + first);
    check(pre + attr + "#[unsafe(no_mangle)]" + fn);
    check(pre + attr + attr + fn);
    check(pre + "#[cfg(any())]#[export_name=\"x-y\"]" + fn + first);
    check(pre + "#[cfg(any())]" + attr + api + "bad()->u32{invalid()}" + first);
    for (auto bad : {"", "=", "(\"sym\")", "=name", "=L\"sym\"", "=r\"sym\"", "=\"\"",
                     "=\"sym\"x", "=\"1bad\"", "=\"_\"", "=\"__builtin_bad\"", "=\"a$b\"",
                     "=\"fn\"", "=\"signed\"", "=\"two words\"", "=\"bad-name\"",
                     "=\"bad\\x20\"", "=\"bad\\0\"", "=\"bad\nname\"", "=\"ok\",", "=\"a\"\"b\""})
        check(pre + "#[export_name" + bad + "]" + fn);
    std::string longest(63, 's');
    check(pre + "#[export_name=\"" + longest + "\"]" + fn,
          "unsigned int " + longest + "(unsigned int x){return x;}");
    check(pre + "#[export_name=\"" + longest + "z\"]" + fn);
    check("/// before crate\n" + pre + first);
    check(pre + first + "\n/// dangling");
    check(pre + "/// bad\rdoc\n" + first);
    check(pre + attr + "pub /// misplaced\nextern \"C\" fn local()->u32{0}");
    check(pre + attr + api + "f(x:/// misplaced\nu32)->u32{x}");
    check(pre + attr + api + "f()->u32{let x=1; /// misplaced\nx}");
    check(pre + "#[export_name=/// misplaced\n\"entry\"]" + fn);
    check(pre + first + "\n//// ordinary", abi);
}

static void caller_tests() {
    const std::string pre = "#![no_std]\n", track = "#[track_caller]#[no_mangle]pub ";
    const std::string line = "core::panic::Location::caller().line()";
    const std::string leaf = "fn read(x:u32)->u32{" + line + "}";
    const std::string target = "#[inline(never)]" + track + leaf;
    const std::string call = "fn call(a:u32)->u32{read(a)}";
    const std::string c = "#[no_mangle]pub extern \"C\" ";
    check(pre + "#[track_caller]" + target);
    check(pre + "#[track_caller()]#[no_mangle]pub " + leaf);
    check(pre + "#[track_caller]" + c + leaf);
    check(pre + c + leaf);
    check(pre + "type core=u32;" + target);
    check(pre + target + c + call);
    check(pre + "#[inline(never)]" + c + "fn read(x:u32)->u32{x}" + track + call);
    check(pre + target + track + "const " + call);
    check(pre + track + leaf + track + call);
    check(pre + "#[cfg(any())]" + target + track + call);
    check(pre + target + track + "fn call(a:u32)->u32{read(a,a)}");
    check(pre + "const L:u32=read(1);" + track + "const " + leaf);
    check(pre + track + "fn wide()->u64{" + line + "}");
    check(pre + track + "fn wide(a:u32,b:u32,c:u32,d:u32,e:u32,f:u32,g:u32,h:u32)->u32{" + line + "}");
    for (auto bad : {"core: :panic::Location::caller().line()", "core::panic::Location::caller().file()",
                     "std::panic::Location::caller().line()", "core::panic::Location::caller(x).line()",
                     "core::panic::Location::caller().line(1)", "core::panic::Location::caller().line()+1",
                     "Location::caller().line()", "panic!(\"{}\",x);", "x", "caller()"})
        check(pre + "#[cfg(any())]" + track + "fn invalid(x:u32)->u32{" + bad + "}" + target);

    // No explicit arguments and seven of them exercise both register bounds.
    for (auto args : {"", "a:u32,b:u32,c:u32,d:u32,e:u32,f:u32,g:u32,"}) {
        Input input(pre + "type Word=u32;" + track + "const fn coord(" + args + ")->Word{" + line + "}");
        auto& ts = input.ts;
        TuDesc tu{};
        gpu_rust::k_lower(ts, &tu, nullptr);
        assert(!tu.error_code && tu.tok_count && tu.tok_count <= ts.total_tokens);
        for (unsigned i = 1; i < tu.tok_count; ++i) assert(ts.d_off[i-1] <= ts.d_off[i]);
        // Two return tokens, name, '(', four tokens per explicit
        // parameter (including comma), then 'unsigned int *'.
        unsigned pointer = 6 + 4 * (*args ? 7 : 0);
        assert(pointer+7 < tu.tok_count);
        assert(ts.d_kind[pointer] == TK_STAR && ts.d_kind[pointer+1] == TK_IDENT);
        assert(ts.d_kind[pointer+2] == TK_RPAREN && ts.d_kind[pointer+5] == TK_IDENT);
        assert(ts.d_val[pointer+1] == ts.d_val[pointer+5]);
        assert(ts.d_kind[pointer+7] == TK_INT && ts.d_val[pointer+7] == 4);
    }
}

static void str_tests() {
    const std::string pre = "#![no_std]\n", track = "#[track_caller]#[no_mangle]pub ";
    const std::string leaf = "fn size(s:&'static str)->usize{s.len()}";
    const std::string target = "#[inline(never)]" + track + "const " + leaf;
    const std::string wrapper = track + "fn call(t:&'static str)->usize{size(t)}";
    const std::string line = "core::panic::Location::caller().line()";
    const std::string coord = "#[inline(never)]" + track + "fn read(s:&'static str)->u32{" + line + "}";
    auto accept = [](const std::string& text) {
        Input input(text);
        TuDesc tu{};
        gpu_rust::k_lower(input.ts, &tu, nullptr);
        assert(!tu.error_code && tu.tok_count && tu.tok_count <= input.ts.total_tokens);
        for (unsigned i = 1; i < tu.tok_count; ++i)
            assert(input.offsets[i-1] <= input.offsets[i]);
    };
    // Slide the lifetime over every chunk boundary. A following comment
    // must stay a comment even with quotes and whitespace inside.
    for (unsigned i = 0; i < LEX_CHUNK; ++i)
        accept(pre + std::string(i, ' ') + target + " // ' \" text \n" + wrapper);
    accept(pre + "type Count=usize;" + track + "fn len(msg:& 'static\nstr,)->Count{return msg.len();}");
    accept(pre + coord + track + "fn next(x:&'static str)->u32{read(x)}");
    accept(pre + target + wrapper + "#[no_mangle]pub extern \"C\" fn id(x:u32)->u32{x}");
    check(pre + "type str=u32;" + target);
    check(pre + "#[no_mangle]pub extern \"C\" " + leaf);
    check(pre + track + leaf + wrapper);
    check(pre + coord + track + "fn next(x:u32)->u32{read(x)}");
    check(pre + "#[inline(never)]" + track + "fn read(x:u32)->u32{" + line + "}" +
          track + "fn next(s:&'static str)->u32{read(s)}");
    check(pre + target + track + "const fn call(x:usize)->usize{size(x)}");
    check(pre + target + track + "fn call(s:&'static str)->usize{size(s.len())}");
    check(pre + target + track + "fn call(s:&'static str)->usize{size(\"s\")}");
    check(pre + target + track + "fn call(s:&'static str)->usize{size(s,s)}");
    check(pre + target + track + "fn call(s:&'static str)->usize{size(t)}");
    check(pre + target + track + "fn call(s:&'static str)->!{panic!(\"{}\",s);}");
    check(pre + track + "fn bad(s:&'static str)->u32{s.len()}");
    check(pre + track + "fn bad(s:&'static str)->u64{s.len()}");
    check(pre + track + "fn bad(s:usize)->usize{s.len()}");
    for (auto bad : {"str", "&str", "&'a str", "&'_ str", "&' static str", "&'staticstr",
                     "&'static str'", "&&'static str", "&'static mut str", "&'static [u8]",
                     "&'static u32", "&'static str,t:u32", "u32,t:&'static str", "&'static str,t:&'static str"})
        check(pre + "#[cfg(any())]" + track + "fn bad(s:" + bad + ")->u32{" + line + "}" + target);
    for (auto bad : {"s", "s.len", "s.len(1)", "t.len()", "s.len()+1", "s.as_ptr()", "s[0]",
                     "return s.len()", "s.len();", "s.len() @", "s.len() 'ignored", "panic!(\"{}\",s);"})
        check(pre + "#[cfg(any())]" + track + "fn bad(s:&'static str)->usize{" + bad + "}" + target);
    // Many minimal forwarding bodies would overtake unread source tokens.
    std::string many = pre + target;
    for (unsigned i = 0; i < 24; ++i)
        many += track + "fn call" + std::to_string(i) + "(s:&'static str)->usize{size(s)}";
    check(many);
}

static void panic_tests() {
    using gpu_rust::core_id;
    for (auto bad : {"", "core", "Cs_", "Cs0_", "Cs01_", "Cs1", "Cs_1_", "Cs-1_",
                     "CsZZZZZZZZZZZ_", "Cs123456789abc_", "Cs1_4core"})
        assert(!core_id(bad));
    assert(core_id("Cs1_")==1 && core_id("Cs10_")==62 && core_id("CsZ_")==61);
    const std::string pre = "#![no_std]\n", track = "#[track_caller]#[no_mangle]pub ";
    const std::string sig = track + "const fn fail(s:&'static str)->!{";
    const std::string other = track + "fn len(t:&'static str)->usize{t.len()}";
    const std::string call = "panic!(\"{}\",s)";
    auto lower = [&](const std::string& src, uint64_t id, int error, unsigned count) {
        Input input(pre+src);
        TuDesc tu{};
        gpu_rust::k_lower(input.ts,&tu,nullptr,id);
        assert(tu.error_code==error);
        if (error) {
            assert(!tu.tok_count && tu.error_line);
            if (error==gpu_rust::missing_core) assert(tu.error_line==3);
            return;
        }
        assert(tu.tok_count && tu.tok_count<=input.ts.total_tokens);
        unsigned seen=0;
        for (unsigned i=1; i<tu.tok_count; ++i) {
            assert(input.offsets[i-1]<=input.offsets[i]);
            if (input.kinds[i]!=TK_RUST_PANIC_STR) continue;
            assert(input.kinds[i-1]==TK_LBRACE && (input.flags[i-1]&TF_RUST_PANIC));
            assert(input.values[i]==id && input.kinds[i+1]==TK_RBRACE);
            ++seen;
        }
        assert(seen==count);
    };
    if (auto path=getenv("GPUCC_TEST_RUST_BUILD_ERROR")) {
        std::ifstream file(path);
        assert(file);
        std::ostringstream text;
        text << file.rdbuf();
        Input input(text.str());
        TuDesc tu{};
        gpu_rust::k_lower(input.ts,&tu,nullptr,1);
        assert(!tu.error_code && tu.tok_count>3 && input.kinds[tu.tok_count-3]==TK_RUST_PANIC_STR);
        puts("Linux build_error.rs passed chunked Rust lexing and panic lowering");
    }
    lower(sig+"\n"+call+";}",0,gpu_rust::missing_core,0);
    lower("#[cfg(any())]"+sig+call+";}"+other,0,0,0);
    for (unsigned i=0; i<LEX_CHUNK; ++i)
        lower(sig+std::string(i,' ')+call+";}"+other,1,0,1);
    lower(sig+call+"}"+track+"fn stop(s:&'static str)->!{"+call+";}",UINT64_MAX,0,2);
    for (auto bad : {"", "return;", "loop{}", "s.len()", "panic!()", "panic!(s)",
                     "panic!(\"{}\",t)", "panic!(\"{}\",s.len())", "panic!(\"{}\",s,s)",
                     "panic!(\"{:?}\",s)", "panic!(\"{s}\")", "panic!(\"{} {}\",s,s)",
                     "panic!(\"{}\",s);;", "panic!(\"{}\",s);s.len()", "panic!(\"{}\",s) @",
                     "panic!(\"{}\",s", "panic(\"{}\",s)", "abort!(\"{}\",s)"}) {
        lower(sig+bad+"}",1,-1,0);
        lower("#[cfg(any())]"+sig+bad+"}"+other,1,-1,0);
    }
    for (auto bad : {"fn fail(s:u32)->!", "fn fail()->!", "fn fail(s:&str)->!",
                     "fn fail(s:&'static str)->usize", "fn fail(s:&'static str)->!!"})
        lower(track+bad+"{"+call+";}",1,-1,0);
    lower("#[no_mangle]pub extern \"C\" fn fail(s:u32)->!{"+call+";}",1,-1,0);
}

static void alias_tests() {
    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    const std::string types = "type __count = usize; pub type Count = __count; type Delta = isize;";
    const std::string valid = api + "id(x:usize)->usize{x}";
    const std::string id = "unsigned long id(unsigned long x){return x;}";
    // Reuse source names after multiple functions overwrite the alias tokens.
    check("// comment\n//! Crate docs.\r\n//!\n" + pre + types +
          api + "bump(n:Count)->usize{1usize+n}" +
          api + "delta(n:isize)->Delta{0isize-n}" +
          api + "max()->__count{18446744073709551615usize}" +
          api + "min()->Delta{-9223372036854775808isize}" +
          api + "mask(n:__count)->Count{n & 0xffusize}",
          "unsigned long bump(unsigned long n){return 1UL+n;}"
          "unsigned long delta(unsigned long n){return 0UL-n;}"
          "unsigned long max(void){return 18446744073709551615UL;}"
          "unsigned long min(void){return -9223372036854775808UL;}"
          "unsigned long mask(unsigned long n){return n & 255UL;}");
    check(pre + "type T = i32; pub type U = T;" + api + "f(T:U)->T{T + 1i32}",
          "unsigned int f(unsigned int T){return T + 1U;}");
    check(pre + types + "#[cfg(any())]" + api + "disabled(x:Count)->usize{x}" + valid, id);
    check(pre + types + "#[cfg(any())]" + api + "disabled(x:Count)->u64{x}" + valid);

    check(pre + types); // no active export
    check(pre + valid + types);
    check("//! bad\rdoc\n" + pre + valid);
    check(pre + types + "//! misplaced\n" + valid);
    check(pre + api + "f()->usize{//! misplaced\n1}");
    for (auto decl : {"type A = A;", "type A = B; type B = A;", "type A = B; type B = i32;",
                      "type A = i32; type A = i32;", "type usize = u64;", "type i32 = u32;",
                      "type A = missing;", "type A = ffi::c_long;", "type A = u8;", "type A = &u32;",
                      "type A<T> = T;", "type A = [i32; 2];", "type A = i32", "pub type A;",
                      "type _ = u32;", "type let = u32;", "type A$ = i64;", "#[cfg(any())] type A = i32;"})
        check(pre + decl + valid);
    for (auto sig : {"f(x:Count)->u64{x}", "f(x:i64)->Delta{x}", "f(x:__count)->Delta{x}",
                     "f(x:Count,y:u64)->usize{x}", "f(x:Unknown)->Count{x}", "f()->Count{Count}",
                     "f(__count:Count)->Count{__count}", "__count()->Count{1}", "f()->Count{1Count}",
                     "f()->Count{1u64}", "f()->u64{1usize}", "f()->Delta{1i64}", "f()->Count{-1}",
                     "f()->Count{18446744073709551616usize}", "f()->Delta{9223372036854775808isize}",
                     "f()->Delta{-9223372036854775809}", "f()->Count{1.0usize}", "f()->Count{1e+2}",
                     "f()->Delta{1isizee-2}", "f()->Count{0x1p+1}", "f()->Count{1usize+}"})
        check(pre + types + api + sig);

    std::string chain = pre, last = "usize";
    for (unsigned i = 0; i < gpu_rust::max_aliases; ++i) {
        std::string next = "T" + std::to_string(i);
        chain += "type " + next + " = " + last + ";\n";
        last = next;
    }
    check(chain + api + "id(x:" + last + ")->usize{x}", id);
    check(chain + "type More = usize;" + valid);

    // C preprocessing numbers still absorb a sign after an exponent marker.
    Input numbers("1e+2 0x1p-3", false);
    assert(numbers.ts.total_tokens == 3 && numbers.kinds[0] == TK_FLOAT &&
           numbers.kinds[1] == TK_FLOAT);
}

static void constant_tests() {
    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    const std::string id = api + "id(x:u32)->u32{x}";
    const std::string decls =
        "type Word = u32; pub const FLAGS:Word = KIND << 24 | 1 << 9 | LOW;"
        "const LOW:u32 = 0x_00_0f_u32; const KIND:Word = 0x81;"
        "const COUNT:usize = LIMIT; type Length = usize; const LIMIT:Length = 1_024usize;"
        "const MIN:i32 = -2_147_483_648i32; const NEG:i64 = -5_000;"
        "const HIGH:u64 = 0xab << 5_6; const CLEAR:Word = !FLAGS;";
    // Use both forward and backward references, including after compaction
    // has overwritten the declarations. Check the actual scalar token bits.
    check(pre + decls + api + "filter(x:Word)->u32{(x & CLEAR) | FLAGS}" +
          api + "size(x:usize)->Length{return COUNT + x;}" +
          api + "min()->i32{MIN}" + api + "delta()->i64{NEG}" +
          api + "high()->u64{HIGH}" + api + "direct()->u32{0x12_34 + 5_000_u32}",
          "unsigned int filter(unsigned int x){return (x & 2130705904U) | 2164261391U;}"
          "unsigned long size(unsigned long x){return 1024UL + x;}"
          "unsigned int min(void){return 2147483648U;}"
          "unsigned long delta(void){return 18446744073709546616UL;}"
          "unsigned long high(void){return 12321848580485677056UL;}"
          "unsigned int direct(void){return 4660U + 5000U;}");
    check(pre + "const TOP:i32=1<<31; const V:i32=TOP<<1 | 7;" +
          api + "f()->i32{if cfg!(any()) {TOP} else {V}}",
          "unsigned int f(void){return 7U;}");
    check(pre + "const V:usize=0xffff_ffff_ffff_ffffusize;" + api + "f()->usize{V}",
          "unsigned long f(void){return 18446744073709551615UL;}");
    check(pre + decls);
    check(pre + id + decls);
    check(pre + decls + api + "FLAGS()->u32{1}");
    check(pre + decls + api + "f(FLAGS:u32)->u32{FLAGS}");
    check(pre + decls + api + "f()->u64{COUNT}");
    check(pre + decls + api + "f()->u32{if cfg!(all()){FLAGS}else{MIN}}");
    check(pre + decls + "#[cfg(any())]" + api + "bad()->u32{COUNT}" + id);
    for (auto bad : {"const X:u32=X;", "const X:u32=1|Y; const Y:u32=X<<2;",
                     "const X:u32=MISSING;", "const X:u32=1; pub const X:u32=2;",
                     "const X:usize=Y; const Y:u64=2;", "const X:u32=1i32;",
                     "const X:u32=0x___u32;", "const X:u32=4_294_967_296;",
                     "const X:i64=-9_223_372_036_854_775_809;", "const X:u32=-1;",
                     "const X:i32=-Y; const Y:i32=-2147483648;",
                     "const X:u32=1<<32;", "const X:u64=1<<64;", "const X:u32=1<<-1;",
                     "const X:u32=1<<2u32;", "const X:u32=1<<;", "const X:u32=1|;",
                     "const X:u32=1/2;", "const X:u32=call();", "const X:u32=1.0;",
                     "const X=1;", "const X:u8=1;", "const _:u32=1;", "const X:u32=;",
                     "const X:u32=2", "#[cfg(any())] const X:u32=3;"})
        check(pre + bad + id);

    std::string chain = pre;
    for (unsigned i = 0; i < gpu_rust::max_constants; ++i) {
        chain += "const K" + std::to_string(i) + ":u32=";
        chain += i+1 == gpu_rust::max_constants ? "42;" : "K" + std::to_string(i+1) + ";";
    }
    check(chain + api + "f()->u32{K0}", "unsigned int f(void){return 42U;}");
    check(chain + "const MORE:u32=0;" + id);
    std::string mask = pre + "const X:u32=!0";
    for (unsigned i = 2; i < gpu_rust::max_expr; i += 2) mask += "|1";
    check(mask + ";" + api + "f()->u32{X}", "unsigned int f(void){return 4294967295U;}");
    check(mask + "|1;" + id);
}

static void constant_arithmetic_tests() {
    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    const std::string id = api + "id(x:u32)->u32{x}";

    // Layouts and masks can depend on later declarations. Shift counts
    // have their own type, independent of the value being shifted.
    check(pre + "type Size=usize; const BYTES:Size=3*(1<<ORDER)+HEADER;"
          "const MASK:u64=(1<<ORDER)-1; const HEADER:usize=8; const ORDER:u32=10;"
          "const FLAGS:u32=1|6^3&1<<1;"
          + api + "bytes()->usize{BYTES}" + api + "mask()->u64{MASK}"
          + api + "flags()->u32{FLAGS}",
          "unsigned long bytes(void){return 3080UL;}"
          "unsigned long mask(void){return 1023UL;}"
          "unsigned int flags(void){return 5U;}");
    check(pre + "const X:u32=20-3-2*4; const Y:u32=2+1<<2|1; const Z:u32=1<<3<<2;"
          "const M:u32=!0 & (15^3) | (7 & 1);"
          + api + "values()->u32{X+Y+Z+M}",
          "unsigned int values(void){return 9U+13U+32U+13U;}");
    check(pre + "const A:i32=-32768*65536; const B:i32=-7 * -3 + A;"
          "const C:isize=-9223372036854775808*1; const D:i64=-1- -9223372036854775808;"
          "const E:u64=4294967295*4294967297; const F:i64=0*C64; const C64:i64=-9223372036854775808;"
          + api + "a()->i32{B}" + api + "b()->isize{C}" + api + "c()->i64{D+F}"
          + api + "d()->u64{E}",
          "unsigned int a(void){return 2147483669U;}"
          "unsigned long b(void){return 9223372036854775808UL;}"
          "unsigned long c(void){return 9223372036854775807UL+0UL;}"
          "unsigned long d(void){return 18446744073709551615UL;}");
    check(pre + "const SHIFT:i64=31; const HI:u32=3<<SHIFT; const LO:u32=(HI<<1)+1;"
          + api + "bits()->u32{HI|LO}",
          "unsigned int bits(void){return 2147483648U|1U;}");

    // Even unused declarations and intermediate results must be checked.
    for (auto bad : {"u32=4294967295+1-1", "u32=0-1", "u32=65536*65536",
                     "u64=18446744073709551615+1", "usize=0-1", "u64=4294967296*4294967296",
                     "i32=2147483647+1", "i32=-2147483648-1", "i32=0- -2147483648",
                     "i32=-2147483648+ -1", "i32=32768*65536", "i32=-32769*65536",
                     "i64=-9223372036854775808 * -1", "isize=9223372036854775807+1",
                     "i64=-9223372036854775808-1", "i64=3037000500*3037000500",
                     "usize=3*2u64", "u32=(1+2", "u32=1+2)", "u32=()", "u32=2(3)",
                     "u32=(1*)", "u32=1+", "u32=+1", "u32=1<<1+2", "u32=1<<MISSING", "u32=1<<X",
                     "u32=1<<N; const N:u64=32", "u64=1<<N; const N:i32=-1",
                     "u32=1<<N; const N:u64=4294967297", "u32=1<<N*2; const N:u32=1",
                     "u32=(1+Y)*3; const Y:u32=X-1", "usize=1+N; const N:u64=2"})
        check(pre + "const X:" + bad + ";" + id);
    check(pre + "const X:u32=((((((((1))))))));" + api + "f()->u32{X}",
          "unsigned int f(void){return 1U;}");
    check(pre + "const X:u32=(((((((((1)))))))));" + id);
}

static void constant_cast_tests() {
    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    // Kernel-style table bounds, masks and sizes cross the usize/u32/u64
    // boundary. A cast binds more tightly than multiplication and addition.
    check(pre + "type Size=usize; type Word=u32;"
          "const END:Word=COUNT as Word+1; const MASK:u64=(COUNT-1) as u64;"
          "const TOTAL:u64=(COUNT * STRIDE) as u64; const COUNT:Size=512;"
          "const STRIDE:usize=8; const OFFSET:Size=4+END as usize*8;"
          + api + "end()->u32{END}" + api + "mask()->u64{MASK}"
          + api + "bytes()->u64{TOTAL}" + api + "offset()->Size{OFFSET}",
          "unsigned int end(void){return 513U;}"
          "unsigned long mask(void){return 511UL;}"
          "unsigned long bytes(void){return 4096UL;}"
          "unsigned long offset(void){return 4108UL;}");
    check(pre + "const N:i32=-2; const W:u64=N as u64; const Z:u64=N as u32 as u64;"
          "const T:u32=0x1_0000_0005u64 as u32; const S:isize=0x80000000u32 as i32 as isize;"
          "const R:i64=-1isize as usize as i64; const B:u64=(T as u64)<<40;"
          + api + "wide()->u64{W}" + api + "zero()->u64{Z}" + api + "low()->u32{T}"
          + api + "signed_min()->isize{S}" + api + "bits()->i64{R}" + api + "high()->u64{B}",
          "unsigned long wide(void){return 18446744073709551614UL;}"
          "unsigned long zero(void){return 4294967294UL;}"
          "unsigned int low(void){return 5U;}"
          "unsigned long signed_min(void){return 18446744071562067968UL;}"
          "unsigned long bits(void){return 18446744073709551615UL;}"
          "unsigned long high(void){return 5497558138880UL;}");
    // Before a cast, unconstrained integer expressions fall back to i32.
    // A later typed operand can instead determine the whole source width.
    check(pre + "const A:u64=(!0) as u64; const B:u64=!0u32 as u64;"
          "const C:u32=((1<<40)+3usize) as u32; const D:u64=(1<<31) as u64;"
          "const E:u64=((1+2u32) as usize+4) as u64; const F:i64=-2147483648 as i64;"
          + api + "a()->u64{A+B+D+E}" + api + "b()->u32{C}" + api + "c()->i64{F}",
          "unsigned long a(void){return 18446744073709551615UL+4294967295UL+18446744071562067968UL+7UL;}"
          "unsigned int b(void){return 3U;}"
          "unsigned long c(void){return 18446744071562067968UL;}");

    std::string chain = pre + "const X:u64=-1";
    for (unsigned i = 2; i < gpu_rust::max_expr; i += 2) chain += " as u64";
    check(chain + ";" + api + "f()->u64{X}",
          "unsigned long f(void){return 18446744073709551615UL;}");
    const std::string id = api + "id(x:u32)->u32{x}";
    check(chain + " as u64;" + id);
    for (auto bad : {"u32=1 as", "u32=as u32", "u32=1 as Unknown", "u32=1 as u8",
                     "u32=1 as u64", "usize=1 as u64", "u32=1 as u32 as", "u32=X as u32",
                     "u32=MISSING as u32", "u32=1u64+2 as u32", "u32=(1u64+2usize) as u32",
                     "u32=(1u32 as u64+2u32) as u32", "u32=1.0 as u32", "u32=1Word as u32",
                     "u32=-1u32 as u32", "u64=4294967296u32 as u64", "u64=2147483648 as u64",
                     "u64=(2147483647+1) as u64", "u64=(4294967295u32+1) as u64",
                     "u32=(1<<32) as u32", "u32=1 as u32 << 3", "u32=1<<2 as u32",
                     "u32=(0x1_ffff_ffffu64 as u32)+1", "i64=-N as i64; const N:i32=-2147483648"})
        check(pre + "type Word=u32; const X:" + bad + ";" + id);
}

static void const_function_tests() {
    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    const std::string get = api + "get()->usize{X}", zero = api + "get()->usize{0}";
    const std::string id = "const fn id(x:usize)->usize{x}";
    check(pre + "type Size=usize; const X:Size=round(N,64,);"
          "const fn round(x:Size,b:usize,)->Size{(x+b-1)&!(b-1)}"
          "const N:Size=round(73,8); const T:usize=!(0usize|1);"
          + api + "size()->usize{X^N^T}",
          "unsigned long size(void){return 128UL^80UL^18446744073709551614UL;}");
    check(pre + "const fn offset(i:u32,d:usize)->usize{BASE+(i*16) as usize+d}"
          "const X:usize=offset(4u32,2);const BASE:usize=7;" + get,
          "unsigned long get(void){return 73UL;}");
    check(pre + "const fn bits(x:i32)->usize{x as usize}"
          "const X:usize=bits(-2147483648i32);" + get,
          "unsigned long get(void){return 18446744071562067968UL;}");
    check(pre + "const fn fixed()->u64{!(1+2)}const V:u64=fixed();"
          "const fn shift(x:u64,n:i32)->u64{x<<n}const W:u64=shift(V,-SHIFT);"
          "const SHIFT:i32=-2;" + api + "flags()->u64{W}",
          "unsigned long flags(void){return 18446744073709551600UL;}");
    check(pre + "const fn last(a:u32,b:u32,c:u32,d:u32,e:u32,f:u32,g:u32,h:usize)->usize{h}"
          "const X:usize=last(1,2,3,4,5,6,7,8);" + get,
          "unsigned long get(void){return 8UL;}");

    for (auto bad : {"id()", "id(1,2)", "id(1,,)", "id(-1)", "id(1u64)", "id(MISSING)",
                     "id(1)+1", "id(1+1)", "id(id(1))", "id(X)", "id(1", "id", "id(18446744073709551616)"})
        check(pre + id + "const X:usize=" + bad + ";" + get);
    check(pre + id + zero); // unused body would bypass evaluation
    check(pre + "pub " + id + "const X:usize=id(1);" + get);
    check(pre + id + id + "const X:usize=id(1);" + get);
    check(pre + id + "const id:usize=2; const X:usize=id(1);" + get);
    check(pre + "const id:usize=2;" + id + "const X:usize=id(1);" + get);
    check(pre + id + "const X:usize=id(1);" + api + "id()->usize{X}");
    check(pre + id + "const X:usize=id(1);const x:usize=2;" + get);
    check(pre + id + "const X:usize=id(1);" + api + "rt()->usize{id(2)}");
    check(pre + id + "const X:usize=id(Y);const Y:usize=id(X);" + get);
    check(pre + id + "const X:u64=id(1);" + zero);
    check(pre + id + "const X:usize=id(Y);const Y:u64=0;" + get);
    for (auto bad : {"(x:u32,x:u32)->usize{x as usize}", "(x:u32)->usize{x}", "(x:u8)->usize{0}",
                     "(x:u32)->usize{panic!()}", "(x:u32)->usize{1;2}", "(x:u32)->usize{{2}}",
                     "(x:u32)->usize{x+1usize}", "(x:u32)->usize{!(x+1)}", "(x:u32)->usize{X}",
                     "(x:u32)->usize{bad(x)}", "(x:u32)->usize{(x+4294967295) as usize}",
                     "(x:u32)->usize{(x-2) as usize}", "(x:u32)->usize{!()}",
                     "(x:u32)->usize{!(1}", "(x:u32)->usize{1)}"})
        check(pre + "const fn bad" + bad + "const X:usize=bad(1);" + get);
    check(pre + "const fn neg(x:i64)->i64{-x} const X:i64=neg(-9223372036854775808);" + zero);
    check(pre + "const fn neg(x:i64)->i64{x} const Y:i64=-9223372036854775808;"
          "const X:i64=neg(-Y);" + zero);
    check(pre + "const fn add(x:u32)->u32{x+1} const A:u32=add(1);"
          "const B:u32=add(4294967295);" + zero); // every call checked

    std::string chain = pre;
    for (unsigned i = 0; i < gpu_rust::max_helpers; ++i) {
        std::string name = "f" + std::to_string(i);
        chain += "const fn " + name + "()->usize{1}const K" + std::to_string(i) + ":usize=" + name + "();";
    }
    check(chain + zero, "unsigned long get(void){return 0UL;}");
    check(chain + id + "const X:usize=id(1);" + get);
    std::string expr = "x";
    for (unsigned i = 1; i < gpu_rust::max_expr-1; i += 2) expr += "+x";
    const std::string head = pre + "const fn f(x:usize)->usize{";
    check(head + expr + "} const X:usize=f(1);" + get, "unsigned long get(void){return 32UL;}");
    check(head + expr + "+x} const X:usize=f(1);" + get);
}

static void local_tests() {
    const std::string pre = "#![no_std]\n", api = "#[no_mangle] pub extern \"C\" fn ";
    const std::string decls = pre + "type Word=usize; const MASK:Word=3; const OTHER:u64=2;";
    const std::string body = decls + api + "mix(x:Word)->usize{";
    const std::string id = api + "id(x:usize)->usize{x}";
    const std::string c_id = "unsigned long id(unsigned long x){return x;}";
    check(body + "let y:Word=x & !MASK; let z=y+1usize; return z*y;}" +
          api + "next(x:i32)->i32{let y=-3; y+x}",
          "unsigned long mix(unsigned long x){__auto_type y=x & ~3UL; __auto_type z=y+1UL;"
          "return z*y;}unsigned int next(unsigned int x){__auto_type y=-3U; return y+x;}");
    check(body + "let a=1; let b=a+2; let c=if cfg!(any()){b}else{x};"
          "if cfg!(all()){c}else{a}}",
          "unsigned long mix(unsigned long x){__auto_type a=1UL; __auto_type b=a+2UL;"
          "__auto_type c=x; return c;}");
    // Each of these independently constrains an otherwise unused binding.
    check(body + "let a=1usize; let b=MASK; let c=x; let d:Word=4;"
          "let e=if cfg!(all()){5}else{x}; x}",
          "unsigned long mix(unsigned long x){__auto_type a=1UL; __auto_type b=3UL;"
          "__auto_type c=x; __auto_type d=4UL; __auto_type e=5UL; return x;}");
    check(pre + api + "f()->i32{let unused=1; 0}",
          "unsigned int f(void){__auto_type unused=1U; return 0U;}");
    check(pre + "#[cfg(any())]" + api + "f()->usize{let y=7; y}" + id, c_id);
    check(pre + "#[cfg(any())]" + api + "f()->usize{let y=y; y}" + id);
    check(body + "let y=x; y}" + api + "leak()->usize{y}");
    for (auto bad : {"let x=x; x", "let y=x; let y=y+1; y", "let MASK=x; x",
                     "let y=y; y", "let y=z; let z=x; y", "let y=missing; x",
                     "let y:u64=x; y", "let y:Unknown=x; y", "let y=OTHER; y",
                     "let y=1u64; x", "let y=-1; y", "let y=18446744073709551616; y",
                     "let y=1; x", "let y=1; let z=y; x", "let y:Word; y", "let y=; y",
                     "let mut y=x; y", "let _=x; x", "let __tmp=x; x", "let let=x; x",
                     "let y=x; y=1; y", "let y=x y", "let y=x;", "let y=(x; y",
                     "let y=if cfg!(all()){x}else{OTHER}; y",
                     "let y=if cfg!(any()){y}else{x}; y", "let y=x; return let z=y;"})
        check(body + bad + "}");

    // Maximum-length dependency chain, inferred backwards from the return.
    std::string chain = pre + api + "f()->u64{", c = "unsigned long f(void){";
    std::string last;
    for (unsigned i = 0; i < gpu_rust::max_locals; ++i) {
        std::string next = "v" + std::to_string(i);
        chain += "let " + next + "=" + (i ? last : "4_294_967_296") + ";";
        c += "__auto_type " + next + "=" + (i ? last : "4294967296UL") + ";";
        last = next;
    }
    check(chain + last + "}", c + "return " + last + ";}");
    check(chain + "let extra=" + last + "; extra}");
}

int main() {
    cfg_tests();
    edition_tests();
    export_tests();
    caller_tests();
    str_tests();
    panic_tests();
    alias_tests();
    constant_tests();
    constant_arithmetic_tests();
    constant_cast_tests();
    const_function_tests();
    local_tests();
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
                      "let y = x; y;", "x as i32", "if x {1} else {2}", "x / 2", "x << 1",
                      "x && x", "x == x", "((x)", "x)", "()", "x @", "x \\", "x /*",
                      "0x", "3u", "3u32", "123abc", "1.0", "1e2", "2147483648", "-2147483649",
                      "1_i_32", "x /* nested /* */", "((((( ((((x)))) )))))"})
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
    check(pre + "/// doc\n" + f, "unsigned int f(unsigned int x){return x;}");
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
