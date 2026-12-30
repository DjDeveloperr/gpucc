// Compile the driver through parse_cli_opts with the CPU-only CUDA shim.
// No allocation or transfer through the CUDA runtime is allowed here.
#include <cassert>
#include <cstdlib>
#include <string>
#include <vector>
using cudaError_t = int;
enum { cudaSuccess, cudaMemcpyHostToDevice, cudaMemcpyDeviceToHost };
const char* cudaGetErrorString(cudaError_t) { std::abort(); }
int cudaFree(void*);
template<class T> int cudaMalloc(T**, size_t);
int cudaMemcpy(void*, const void*, size_t, int) { std::abort(); }
int cudaFreeHost(void*) { std::abort(); }
int cudaMallocHost(char**, size_t) { std::abort(); }

#include "driver.inc"

using Args = std::vector<std::string>;

static bool parse(Args args, CliOpts& opt) {
    std::vector<char*> argv;
    for (auto& arg : args) argv.push_back(arg.data());
    return parse_cli_opts(argv.size(), argv.data(), opt);
}

static std::string predefs(const Args& args) {
    CliOpts opt;
    assert(parse(args, opt));
    HostVfsBuilder vfs;
    auto ids = vfs.build_host(opt.inputs, opt.inc_dirs, opt.builtin_inc, opt.defines,
                              opt.force_includes, opt.nostdinc, opt.compile_flags, opt.is_c11,
                              nullptr, 0, nullptr, opt.macro_maps, opt.cxx, opt.input_defines,
                              opt.coff_undefines);
    assert(ids.size() == 1);
    return {vfs.upload_ptr + vfs.off_predefs, vfs.predefs.size()};
}

static void reject(const Args& args) {
    CliOpts opt;
    assert(!parse(args, opt));
}

int main() {
    const std::string src = "tests/aarch64/coff/fixture.c";
    const std::string elf = "--target=aarch64-linux-gnu";
    for (bool client : {false, true}) {
        auto alignment = [&](Args flags) {
            Args args = {"gpucc", elf, "-O2", "-c", src};
            if (client) args.push_back("--client");
            args.insert(args.end(), flags.begin(), flags.end());
            CliOpts request;
            assert(parse(args, request));
            return function_alignment(request.compile_flags);
        };
        assert(alignment({}) == 16);
        assert(alignment({"--elf-layout=gnu"}) == 16);
        assert(alignment({"--elf-layout=llvm"}) == 4);
        for (unsigned a : {4u, 8u, 16u, 32u}) {
            auto flag = "-falign-functions=" + std::to_string(a);
            assert(alignment({"--elf-layout=llvm", "-falign-functions=8", flag}) == a);
            assert(alignment({flag, "--elf-layout=gnu"}) == a);
        }
        auto severity = [&](Args options, bool deprecated = false) {
            Args args = {"gpucc", elf, "-Werror=unknown-warning-option", "-x", "c++", "-c", src};
            if (client) args.push_back("--client");
            args.insert(args.end(), options.begin(), options.end());
            CliOpts request;
            assert(parse(args, request));
            return deprecated ? request.deprecated_severity : request.unused_result_severity;
        };
        assert(severity({"-Werror=unused-result"}) == 2);
        assert(severity({"-Wno-unused-result"}) == 0);
        assert(severity({}) == 1);
        assert(severity({"-Werror=unused-result", "-Wno-error=unused-result"}) == 1);
        assert(severity({"-Wno-unused-result", "-Wno-error=unused-result"}) == 0);
        assert(severity({"-Werror=unused-result", "-Wno-unused-result", "-Wunused-result"}) == 2);
        assert(severity({"-Wno-unused", "-Wno-all"}) == 1);
        assert(severity({}, true) == 1);
        assert(severity({"-Werror=deprecated-declarations", "-Wno-error"}, true) == 2);
        assert(severity({"-Werror=deprecated-declarations", "-Wno-error=deprecated-declarations"}, true) == 1);
        assert(severity({"-Wno-deprecated-declarations", "-Wno-error=deprecated-declarations"}, true) == 0);
        assert(severity({"-Werror=deprecated-declarations", "-Wno-deprecated-declarations",
                         "-Wdeprecated-declarations"}, true) == 2);
        assert(severity({"-Wno-unused-result", "-Werror=deprecated-declarations"}) == 0);
        assert(severity({"-Werror=unused-result", "-Wno-deprecated-declarations"}, true) == 0);
        assert(severity({}, true) == 1);
    }
    reject({"gpucc", elf, "-Werror=unused-result", "-c", src});
    reject({"gpucc", elf, "-Werror=deprecated-declarations", "-c", src});
    const auto c = predefs({"gpucc", elf, "-nostdinc", "-c", src});
    const auto cpp = predefs({"gpucc", elf, "-nostdinc", "-x", "c++", "-c", src});
    assert(c.find("#define _Float128 long double\n") != std::string::npos);
    assert(cpp.find("#define _Float128 ") == std::string::npos);
    assert(c.find("#define __GNUC__ 4\n#define __GNUC_MINOR__ 4\n") != std::string::npos);
    assert(c.find("#define __GNUG__ ") == std::string::npos);
    assert(cpp.find("#define __GNUC__ 13\n#define __GNUC_MINOR__ 0\n") != std::string::npos);
    assert(cpp.find("#define __GNUG__ 13\n") != std::string::npos);
    assert(cpp.find("#define static_assert ") == std::string::npos);

    assert(cpp.find("#define __has_include(x) __GPUCC_HEADER_PROBE(x)") != std::string::npos);
    assert(c.find("#define __has_include(") == std::string::npos);
    std::vector<VfsIncReq> probes;
    std::string query = R"probe(#if __has_include(<x.h>) && __has_include ( "foo.h" )
#elif __has_include(BAD)
#endif
)probe";
    HostVfsBuilder::scan_cr_and_includes_avx2(query.data(), query.size(), probes);
    assert(probes.size() == 2);
    assert(!probes[0].is_quoted && !probes[0].pre_def && probes[0].rel == "x.h");
    assert(probes[1].is_quoted && !probes[1].pre_def && probes[1].rel == "foo.h");

    const std::string win = "--target=aarch64-windows";
    const auto defaults = predefs({"gpucc", win, "-O2", "-c", src});
    assert(defaults.find("#define _M_ARM64 1\n") != std::string::npos);
    assert(defaults.find("#define _WIN32 1\n") != std::string::npos);
    assert(defaults.find("#define __OPTIMIZE__ 1\n") != std::string::npos);
    assert(defaults == predefs({"gpucc", "-UABSENT", win, "-O2", "-c", src}));

    const std::string maytrap = "-ffp-exception-behavior=maytrap";
    for (const auto& target : {win, std::string("--target=aarch64-w64-mingw32")}) {
        CliOpts plain, bounded;
        assert(parse({"gpucc", target, "-O2", "-c", src}, plain));
        assert(parse({"gpucc", "-fuse-ld=lld", maytrap, target, "-O2", "-c", src,
                      "-fno-strict-aliasing"}, bounded));
        assert(bounded.compile_flags == (plain.compile_flags | CF_A64_COFF_MAYTRAP));
        CliOpts combined;
        assert(parse({"gpucc", "-ffunction-sections", target, maytrap,
                      "-O2", "-c", src}, combined));
        assert(combined.compile_flags==(bounded.compile_flags | CF_FUNC_SECTIONS));
        if (target==win) {
            CliOpts msvc;
            assert(parse({"gpucc", target, "-ffunction-sections", "-fasync-exceptions", maytrap,
                          "-O2", "-c", src}, msvc));
            assert(msvc.compile_flags==(bounded.compile_flags | CF_FUNC_SECTIONS | CF_A64_COFF_ASYNC));
        }
        assert(bounded.link_flags.size()==1 && bounded.link_flags.front()=="-fuse-ld=lld");
        assert(predefs({"gpucc", target, "-O2", "-c", src}) ==
               predefs({"gpucc", target, "-O2", "-fno-strict-aliasing", "-c", src, maytrap}));
        reject({"gpucc", target, maytrap, "-fno-trapping-math", "-c", src});
        reject({"gpucc", target, "-fuse-ld=bfd", "-c", src});
        reject({"gpucc", target, "-fuse-ld=lld", src});
    }
    for (auto target : {"--target=aarch64-windows", "--target=arm64-pc-windows-msvc",
                        "--target=aarch64-w64-mingw32", "--target=aarch64-windows-gnu"}) {
        CliOpts plain, split, reset;
        assert(parse({"gpucc", target, "-c", src}, plain));
        assert(parse({"gpucc", "-fno-function-sections", target, "-c", src, "-ffunction-sections"}, split));
        assert(parse({"gpucc", "-ffunction-sections", target, "-fno-function-sections", "-c", src}, reset));
        assert(!(plain.compile_flags & CF_FUNC_SECTIONS));
        assert(plain.compile_flags==reset.compile_flags);
        assert(split.compile_flags==(plain.compile_flags | CF_FUNC_SECTIONS));
        CliOpts debug, pair, reverse, off, restored;
        assert(parse({"gpucc", target, "-gdwarf-4", "-c", src}, debug));
        assert(debug.compile_flags==(plain.compile_flags | CF_A64_DWARF4));
        assert(parse({"gpucc", "-gdwarf-4", target, "-g", "-c", src}, pair));
        assert(parse({"gpucc", "-g", target, "-gdwarf-4", "-c", src}, reverse));
        assert(parse({"gpucc", target, "-gdwarf-4", "-g", "-g0", "-c", src}, off));
        assert(parse({"gpucc", target, "-gdwarf-4", "-g0", "-g", "-c", src}, restored));
        assert(pair.compile_flags==debug.compile_flags && reverse.compile_flags==debug.compile_flags);
        assert(off.compile_flags==plain.compile_flags && restored.compile_flags==debug.compile_flags);
        for (auto bad : {"-g", "-gdwarf-5", "-gcodeview", "-gline-tables-only"})
            reject({"gpucc", bad, target, "-c", src});
        bool gnu=std::string(target).find("mingw")!=std::string::npos ||
                 std::string(target).find("-gnu")!=std::string::npos;
        assert(bool(split.compile_flags & CF_A64_COFF_MINGW)==gnu);
        for (auto bad : {"-ffunction-sections=1", "-fno-function-sections=0", "-fdata-sections",
                         "-fno-data-sections", "-fno-unique-section-names", "-funwind-tables"})
            reject({"gpucc", "-ffunction-sections", target, "-c", src, bad});
    }
    assert(defaults==predefs({"gpucc", "-ffunction-sections", win, "-O2", "-c", src}));

    // MSVC C mode changes exception semantics but no predefines.
    const std::string async = "-fasync-exceptions";
    assert(defaults == predefs({"gpucc", async, win, "-O2", "-c", src}));
    assert(defaults == predefs({"gpucc", win, "-O2", "-c", src, async}));
    CliOpts checked, ordinary;
    assert(parse({"gpucc", "-target", "aarch64-windows", "-O2", async, "-c", src}, checked));
    assert(parse({"gpucc", win, "-O2", "-c", src}, ordinary));
    assert(!(ordinary.compile_flags & CF_A64_COFF_ASYNC));
    assert(checked.compile_flags == (ordinary.compile_flags | CF_A64_COFF_ASYNC));
    for (auto target : {"--target=aarch64-w64-mingw32", "--target=aarch64-windows-gnu",
                        "--target=arm64ec-windows", "--target=aarch64-linux-gnu", "--target=x86_64"})
        reject({"gpucc", async, target, "-c", src});
    reject({"gpucc", async, "-c", src});
    reject({"gpucc", win, async, "-fno-unwind-tables", "-c", src});

    const auto defs = predefs({"gpucc", "-DOLD", "-DOLD=3", "-U_WIN32", "-U", "_M_ARM64",
                               "-U__OPTIMIZE__", "-target", "aarch64-windows", "-O2", "-c", src,
                               "-UOLD", "-DOLD=9", "-U", "OLD", "-DOLD_SUFFIX", "-UABSENT",
                               "-D_WIN32=2", "-D", "EMPTY=", "-UEMPTY", "-DEMPTY="});
    assert(defs.find("#define OLD ") == std::string::npos);
    assert(defs.find("#define OLD_SUFFIX 1\n") != std::string::npos);
    assert(defs.find("#define _M_ARM64 ") == std::string::npos);
    assert(defs.find("#define __OPTIMIZE__ ") == std::string::npos);
    assert(defs.find("#define _WIN32 1\n") == std::string::npos);
    assert(defs.find("#define _WIN64 1\n") != std::string::npos);
    assert(defs.find("#define _WIN32 2\n#define EMPTY \n") != std::string::npos);
    const auto mingw = predefs({"gpucc", "-U__MINGW32__", "--target=aarch64-w64-mingw32",
                                "-c", src, "-DNAME", "-UNAME", "-DNAME=7", "-U_WIN64"});
    assert(mingw.find("#define __MINGW32__ ") == std::string::npos);
    assert(mingw.find("#define __MINGW64__ 1\n") != std::string::npos);
    assert(mingw.find("#define _WIN64 ") == std::string::npos);
    assert(mingw.find("#define NAME 1\n") == std::string::npos);
    assert(mingw.find("#define NAME 7\n") != std::string::npos);

    // The target of an alias can disappear or change without rewriting the alias.
    const auto aliases = predefs({"gpucc", "-DLEVEL=_LEVEL_2", "-D_LEVEL_2=5", win,
                                  "-U_LEVEL_2", "-D", "API=__stdcall", "-c", src,
                                  "-DVALUE=LEVEL", "-DOLD=LEVEL", "-UOLD", "-D_LEVEL_2=7"});
    assert(aliases.find("#define LEVEL _LEVEL_2\n#define API __stdcall\n"
                        "#define VALUE LEVEL\n#define _LEVEL_2 7\n") != std::string::npos);
    assert(aliases.find("#define OLD ") == std::string::npos);
    assert(aliases.find("#define _LEVEL_2 5\n") == std::string::npos);

    const auto strings = predefs({"gpucc", "-DOLD=\"old\"", "-DLABEL=\"x=${VALUE} // #\"",
                                  win, "-UOLD", "-D", "OLD=\"\"", "-DVALUE=9", "-c", src});
    assert(strings.find("#define LABEL \"x=${VALUE} // #\"\n#define OLD \"\"\n"
                        "#define VALUE 9\n") != std::string::npos);
    assert(strings.find("#define OLD \"old\"") == std::string::npos);
    reject({"gpucc", "-DBAD=\"open", "-UBAD", win, "-c", src});
    reject({"gpucc", win, "-D", "BAD=\"a\"\"b\"", "-c", src});
    reject({"gpucc", "-DLABEL=\"ok\"", win, "-c", src, async, "-fexceptions"});

    for (auto bad : {"-U", "-U=", "-UFOO=", "-UFOO=1", "-U1", "-UA-B", "-UF(x)",
                     "-UX\n#define Y", "-U__KERNEL__", "-Udefined", "-U__FILE__", "-U__LINE__",
                     "-U__COUNTER__", "-U__has_include", "-U__has_attribute", "-fno-async-exceptions",
                     "-fexceptions", "-ffp-exception-behavior=strict", "-ffp-exception-behavior=ignore", "-mabi=arm64ec"})
        reject({"gpucc", "-UOTHER", win, "-c", src, bad});
    reject({"gpucc", win, "-c", src, "-U", "-fasync-exceptions"});
    reject({"gpucc", "-DBAD=abc()", "-UBAD", win, "-c", src});
    reject({"gpucc", win, "-D", "BAD=abc=1", "-c", src});
    reject({"gpucc", "-DLEVEL=_LEVEL_2", win, "-c", src, async, "-fasync-exceptions=1"});
    reject({"gpucc", "-UOTHER", "-target", "arm64ec-windows", "-c", src});
    reject({"gpucc", "-UOTHER", "--target=x86_64-windows", "-c", src});
    reject({"gpucc", "-UOTHER", "--target=aarch64-linux-gnu", "-c", src});
    Args limit = {"gpucc", win, "-c", src, "-DVALUE=1"};
    limit.insert(limit.end(), 1023, "-UVALUE");
    assert(predefs(limit).find("#define VALUE ") == std::string::npos);
    limit.push_back("-UVALUE");
    reject(limit);
}
