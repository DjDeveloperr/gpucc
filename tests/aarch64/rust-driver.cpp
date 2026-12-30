#include "driver-test.hpp"

int main(int argc, char** argv) {
    // Feed the real driver flags to the single-lane emission tests.
    if (argc>1) {
        CliOpts opt;
        if (!parse_cli_opts(argc,argv,opt) || !opt.rust) return 1;
        printf("%llu%s\n",(unsigned long long)opt.compile_flags,
               opt.rust_options.force_frame_pointers ? ":fp" : "");
        return 0;
    }
    const std::string target="--target=aarch64-unknown-none-softfloat";
    const std::string linux_target="--target=aarch64-linux-gnu";
    const std::string pac="-Zbranch-protection=pac-ret";
    CliOpts opt;
    assert(parse({"gpucc","-Cpanic=abort","-Cforce-unwind-tables=n","-Crelocation-model=static",
                  "-Zfunction-sections=n","-Zmerge-functions=disabled",target,"-Cforce-unwind-tables=n",
                  pac,"-Copt-level=2","-Cforce-frame-pointers=y","--rust-core-1-100=Cs1_","-c","input.rs"},opt));
    assert(opt.rust_options.force_frame_pointers);
    constexpr uint64_t required=CF_AARCH64 | CF_NO_SSE | CF_STRICT_ALIGN | CF_KERNEL_MODEL |
        CF_ALIGN_4 | CF_FREESTANDING | CF_NO_BUILTIN | CF_A64_PAC_RET | CF_A64_NO_ICF | CF_A64_OPT;
    assert(opt.rust && opt.rust_core==1 && opt.nostdinc && (opt.compile_flags&required)==required);
    assert(!(opt.compile_flags&(CF_A64_COFF|CF_A64_PIC|CF_FUNC_SECTIONS|CF_A64_OPT3|CF_A64_UNWIND)));
    CliOpts plain;
    assert(parse({"gpucc","--target","aarch64-unknown-none-softfloat","-c","-x","rust","input"},plain));
    assert((plain.compile_flags&(CF_STRICT_ALIGN|CF_NO_SSE))==(CF_STRICT_ALIGN|CF_NO_SSE));
    assert(!(plain.compile_flags&(CF_A64_PAC_RET|CF_A64_OPT)));
    assert(!plain.rust_options.force_frame_pointers);
    reject({"gpucc",target,"-Cforce-frame-pointers=y","-Cforce-unwind-tables=y","-c","input.rs"});
    reject({"gpucc","-Cforce-frame-pointers=y",target,"-c","input.c"});
    for (auto src : {"input.c","input.cpp","input.S"}) reject({"gpucc",target,"-c",src});
    reject({"gpucc",target,linux_target,"-c","input.rs"});
    reject({"gpucc",target,"input.rs"});
    reject({"gpucc",target,"-x","c","-c","input.rs"});
    reject({"gpucc",linux_target,pac,"-c","input.rs"});
    reject({"gpucc",pac,linux_target,"-c","input.c"});
    for (auto bad : {"-Cpanic=unwind","-Cforce-unwind-tables=y","-Crelocation-model=pic",
                     "-Copt-level=s","-Zfunction-sections=y","-Zmerge-functions=aliases",
                     "-Zbranch-protection=pac-ret,leaf","-Zbranch-protection=bti","-Ctarget-feature=+neon",
                     "-mno-strict-align","-Coverflow-checks=y","-Cforce-frame-pointers=invalid",
                     "--emit=metadata","--crate-type=rlib","--extern=core=core.rmeta",
                     "--rust-core-1-100=invalid"})
        reject({"gpucc",bad,target,pac,"-c","input.rs"});
}
