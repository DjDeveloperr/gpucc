// Single-lane run of the Rust lowering, declaration pass and ARM64 recorder.
// Panic ABI tests also run the production ELF layout and emission kernels.
#include <chrono>
#include "emitter-test.hpp"
#include "driver-test.hpp"
#define GPUCC_LEXER_DEVICE_ONLY
#define __syncthreads() ((void)0)
#include "gpu_rust.cuh"
#include <fstream>
#include <iterator>
#include <string>
#include <vector>
template<class T> T atomicOr(T* p,T v) { return std::atomic_ref(*p).fetch_or(v); }
template<class T> T atomicMax(T* p,T v) { return *p=std::max(*p,v); }

#include "elf-block-test.hpp"
#define __syncthreads() elf_test::suspend(elf_test::barrier)
#include "gpu_a64_layout.cuh"
#undef __syncthreads

static void write_object(TuDesc& tu, TuEnv& env, FuncJob& job, const char* src,
                         const uint8_t* code, const RelocRec* relocs, A64LayoutOptions opts) {
    unsigned failed=UINT32_MAX, bytes=0, offset=0;
    assert(tu.func_count==(opts.kind ? 2 : 1) && !tu.func_start);
    k_a64_split_sections(&env,src,&failed,&tu,&job,relocs,opts.kind==1);
    assert(failed==UINT32_MAX);
    ElfOutputDesc desc{};
    elf_test::run([&] { k_elf_layout_tus(&tu,1,&env,&job,tu.func_count,src,&desc,&bytes); });
    assert(bytes && bytes==desc.out_size && desc.has_cust_exec && bool(desc.text_size)==bool(opts.kind));
    std::vector<uint8_t> out(bytes);
    std::vector<unsigned> map(env.max_syms);
    elf_test::run([&] {
        k_elf_emit_tus(&tu,1,&env,&job,code,relocs,src,&desc,&offset,out.data(),
                       map.data(),env.max_syms,0,{},&failed);
    });
    assert(failed==UINT32_MAX);
    if (opts.kind) {
        gridDim.x=1;
        for (threadIdx.x=0; threadIdx.x<128; ++threadIdx.x)
            k_elf_emit_funcs(&env,&job,tu.func_count,code,relocs,&desc,out.data(),map.data(),env.max_syms,&failed);
        assert(failed==UINT32_MAX);
        VfsFileEntry file{};
        opts.files=&file;
        opts.paths="test.rs";
        std::vector<uint8_t> formatted(2*bytes+a64_layout::extra_bytes);
        static a64_layout::Writer writer;
        elf_test::run([&] {
            a64_layout::k_write(opts,&tu,&env,&desc,out.data(),formatted.data(),&writer,1,map.data(),env.max_syms);
        });
        assert(desc.out_size && !desc.out_off);
        formatted.resize(desc.out_size);
        out.swap(formatted);
    }
    if (fwrite(out.data(),1,out.size(),stdout)!=out.size()) std::abort();
}

static std::string fixture(uint64_t flags, int tracked_job, bool strings, bool panic) {
    if (panic) {
        if (const char* path=getenv("GPUCC_TEST_RUST_BUILD_ERROR")) {
            std::ifstream input(path);
            assert(input);
            return {std::istreambuf_iterator<char>(input),{}};
        }
        return R"rs(#![no_std]
#[inline(never)] #[cold] #[export_name="rust_build_error"] #[track_caller]
pub const fn fail(text:&'static str)->!{panic!("{}",text);}
)rs";
    }
    std::string src = R"rs(#![no_std]
#[cfg(any())] #[cold] #[no_mangle] pub extern "C" fn removed()->u32{1}
#[inline(never)] #[cold] #[no_mangle] pub extern "C" fn isolated(x:u32)->u32{x+7}
#[no_mangle] pub extern "C" fn invoke(y:u32)->u32{isolated(y)}
#[cold] #[export_name="signal_error"] pub extern "C" fn signal()->u32{7}
)rs";
    if (strings) src = R"rs(#![no_std]
#[inline(never)] #[cold] #[no_mangle] #[track_caller]
pub const fn isolated(msg:&'static str)->usize{msg.len()}
#[track_caller] #[no_mangle] pub const fn invoke(text:&'static str)->usize{isolated(text)}
#[cold] #[export_name="signal_error"] #[track_caller]
pub const fn signal(s:&'static str)->u32{return core::panic::Location::caller().line();}
)rs";
    else if (tracked_job >= 0) src = R"rs(#![no_std]
#[inline(never)] #[cold] #[no_mangle] #[track_caller]
pub const fn isolated(x:u32,y:u32)->u32{core::panic::Location::caller().line()}
#[track_caller] #[no_mangle] pub const fn invoke(a:u32,b:u32)->u32{isolated(a,b)}
#[cold] #[export_name="signal_error"] #[track_caller]
pub const fn signal()->u32{return core::panic::Location::caller().column();}
)rs";
    else if (flags) src.replace(src.find("{isolated(y)}"),13,"{return isolated(y);}");
    return src;
}

static void run(uint64_t flags, bool capacity, int tracked_job = -1, bool strings = false,
                bool dump = false, const char* core = nullptr, bool frame = false, const CliOpts* opt=nullptr) {
    std::string src;
    if (opt) {
        std::ifstream input(opt->inputs.at(0));
        assert(input);
        src.assign(std::istreambuf_iterator<char>(input),{});
    } else src=fixture(flags,tracked_job,strings,core);
    uint64_t id=core ? gpu_rust::core_id(core) : 0;
    assert(!core || id);
    unsigned n=src.size()+1;
    src.resize(n+128);
    std::vector<uint8_t> kinds(n);
    std::vector<uint32_t> off(n),len(n),match(n,UINT32_MAX);
    std::vector<uint16_t> tf(n);
    std::vector<uint64_t> val(n);
    TokenStreamSoA ts{};
    ts.rust=true;
    ts.rust_options.force_frame_pointers=frame;
    if (opt) ts.rust_options=opt->rust_options;
    ts.d_src=src.data(); ts.src_size=ts.cap_tokens=n; ts.src_cap=src.size();
    ts.d_kind=kinds.data(); ts.d_off=off.data(); ts.d_len=len.data();
    ts.d_val=val.data(); ts.d_flags=tf.data(); ts.d_match=match.data();
    ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags,0,nullptr,nullptr,false);
    for (unsigned i=0;i<ts.total_tokens;++i)
        lex_classify_and_store_one(ts.d_src,i,kinds[i],tf[i],off[i],len[i],
                                   ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    TuDesc tu{};
    static const auto packed=[] {
        gpu_rust::CfgOptions cfg;
        if (const char* path=getenv("GPUCC_TEST_RUST_CFG")) {
            std::ifstream input(path);
            std::string line;
            assert(std::getline(input,line) && cfg.response(input,line));
        }
        return cfg.pack();
    }();
    const auto& cfg=opt ? opt->rust_cfg : packed;
    gpu_rust::k_lower(ts,&tu,cfg.empty() ? nullptr : cfg.data(),id);
    assert(!tu.error_code && tu.tok_count);
    ts.total_tokens=tu.tok_count;
    assert(tf[tu.tok_count-1]==TF_RUST_ATTRS);

    TuEnv env{};
    TypeRec types[64]{};
    FuncParamRec params[16]{};
    SymRec syms[8]{};
    std::vector<int> heads(TU_SYM_HASH_CAP,-1);
    env.sym_hash=heads.data(); env.wave_src=ts.d_src; env.single_threaded=1;
    env.types=types; env.max_types=64; env.params=params; env.max_params=16;
    env.syms=syms; env.max_syms=8;
    env.compile_flags=CF_AARCH64|CF_FREESTANDING|CF_NO_BUILTIN|flags;
    CustomSecRec sections[1]{};
    char names[384]{};
    uint8_t rodata[16]{};
    env.rodata=rodata; env.rodata_cap=sizeof(rodata);
    env.custom_secs=sections; env.max_custom_secs=capacity;
    env.synth_names=names; env.synth_cap=sizeof(names);
    static FuncScratch scratch;
    FuncJob jobs[3]{};
    run_tu_decl_pass_dev(ts,tu,env,jobs,3,tu.func_count,&scratch.dscr);
    assert(!tu.error_code && tu.func_count==(core ? 1 : 3) && env.num_syms==tu.func_count);
    assert(!a64_rust_attributes(ts,tu,env,jobs,tu.func_count-1));
    // The production warp scanner can reserve a definition before its
    // signature has been parsed. Exercise that ordering on optimized runs.
    bool deferred=core && (flags & CF_A64_OPT);
    if (deferred) {
        jobs[0].type_id=0;
        syms[0].type_id=UINT32_MAX;
        env.num_params=0;
        tu_init_builtin_types(env);
    }
    if (core && !capacity) {
        env.max_custom_secs=1;
        env.synth_cap=56; // room for only one core symbol
    }
    unsigned bad=0;
    k_a64_decl_capacity(&env,1,&bad,ts,&tu,jobs,3,opt ? opt->layout.rust : RustCrate{});
    if (!capacity) { assert(bad==UINT32_MAX); return; }
    if (deferred) {
        assert(!bad && !jobs[0].type_id && syms[0].type_id==UINT32_MAX);
        DeferredFuncDecl df{0,0,jobs[0].body_start,jobs[0].body_end,0,0,1,0,0};
        FuncParamRec buf[8]{};
        run_deferred_func_decl_dev(ts,df,env,jobs,buf,8,&df);
        assert(jobs[0].type_id && jobs[0].type_id==syms[0].type_id);
    }
    assert(!bad && env.num_custom_secs==1 && sections[0].is_exec && !sections[0].is_write);
    assert(!strcmp(tu_str_ptr(env,ts.d_src,sections[0].name_off),".text.unlikely."));
    assert(syms[0].is_inline_asm==INLINE_NEVER && syms[0].section==SEC_FIRST_CUSTOM);

    assert(sections[0].align==4 && custom_function_alignment(env.compile_flags,jobs[0].func_flags)==4);
    assert(custom_function_alignment(CF_ALIGN_8,FJ_RUST_COLD)==8);
    assert(custom_function_alignment(CF_ALIGN_16,FJ_RUST_COLD)==16);
    assert(custom_function_alignment(CF_ALIGN_32,FJ_RUST_COLD)==32);
    assert(custom_function_alignment(0,0)==16);
    auto symbol=[&](unsigned i) {
        assert(i<env.num_syms);
        return std::string(tu_str_ptr(env,ts.d_src,syms[i].name_off),syms[i].name_len);
    };
    if (core) {
        assert(env.num_params==(opt ? 11 : 9));
        for (unsigned i=1; i<=2; ++i) {
            const auto& target=types[syms[i].type_id];
            assert(target.members_count==3 && params[target.members_start+1].type_id==(i==1 ? TID_U64 : TID_VOIDPTR));
            // A definition at either reserved path would hijack a core call.
            auto saved=syms[i];
            syms[i].linkage=LINK_GLOBAL;
            syms[i].is_defined=1;
            assert(a64_rust::core_function(env,ts.d_src,id,i==2)<0);
            syms[i]=saved;
        }
        assert(env.num_syms==(opt ? 4 : 3) && jobs[0].func_flags==(FJ_RUST_COLD|FJ_RUST_PANIC));
        assert(syms[0].no_return && (opt || symbol(0)=="rust_build_error"));
        assert(!syms[1].no_return && symbol(1)=="_RNvXsi_Nt"+std::string(core)+"4core3fmteNtB5_7Display3fmt");
        assert(syms[2].no_return && symbol(2)=="_RNvNt"+std::string(core)+"4core9panicking9panic_fmt");
    } else {
        assert(jobs[0].func_flags==FJ_RUST_COLD && jobs[2].func_flags==FJ_RUST_COLD);
        assert(syms[1].section==SEC_TEXT && jobs[1].func_flags==FJ_RUST_FORWARD);
        assert(syms[2].section==SEC_FIRST_CUSTOM && !syms[2].is_inline_asm);
        assert(symbol(2)=="signal_error");
    }
    auto& job=jobs[tracked_job == -2 ? 2 : tracked_job < 0 ? 1 : tracked_job];
    if (!core && tracked_job >= 0) {
        const auto& fn=types[job.type_id];
        unsigned explicit_args=tracked_job==2 && !strings ? 0 : 2;
        assert(fn.members_count==explicit_args+1);
        const auto& location=params[fn.members_start+explicit_args];
        const auto& ptr=types[location.type_id];
        assert(ptr.kind==TY_PTR && ptr.size==8 && ptr.base==TID_U32);
        if (strings) {
            const auto& data=params[fn.members_start];
            const auto& len=params[fn.members_start+1];
            const auto& bytes=types[data.type_id];
            assert(bytes.kind==TY_PTR && bytes.base==TID_U8 && bytes.size==8);
            assert(len.type_id==TID_U64 && fn.base==(tracked_job==2 ? TID_U32 : TID_U64));
            assert(data.name_hash!=len.name_hash && data.name_hash!=location.name_hash);
            if (tracked_job==0) assert(val[job.body_start+2]==len.name_hash);
            if (tracked_job==1) {
                assert(val[job.body_start+4]==data.name_hash);
                assert(val[job.body_start+6]==len.name_hash);
            }
        }
        // { return isolated(a,b,ptr); } or { return ptr[index]; }
        if (!strings || tracked_job!=0) {
            unsigned use=job.body_start+(tracked_job==1 ? 8 : 2);
            assert(use+1<job.body_end);
            assert(kinds[use]==TK_IDENT && val[use]==location.name_hash);
            if (tracked_job==1) assert(kinds[use+1]==TK_RPAREN);
            else {
                assert(kinds[use+1]==TK_LBRACK && kinds[use+2]==TK_INT && kinds[use+3]==TK_RBRACK);
                assert(val[use+2]==(tracked_job==0 || strings ? 4 : 5));
            }
        }
    }
    IrOp ops[128]{};
    scratch.dscr.init();
    std::fill_n(scratch.local_hash,256,-1);
    FuncCompilerT<X64IrRec,false,false> fc{};
    fc.cur={&ts,job.body_start,job.body_end+1,&scratch.dscr};
    fc.env=&env; fc.sc=&scratch; fc.a={ops,0,128};
    fc.func_type_id=job.type_id; fc.func_sym_id=job.sym_id;
    fc.compile_function();
    assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==fc.cur.end);
    IrFuncMeta fm{0,fc.a.pos};
    unsigned positions[128]{},bumps[48]{},words[512]{};
    RelocRec relocs[8]{};
    auto lower=[&] {
        k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,reinterpret_cast<uint8_t*>(words),
                           bumps,sizeof(words),relocs,8,ts,&tu,nullptr);
    };
    lower();
    assert(!job.error_code && job.code_len);
    if (opt) {
        assert(job.reloc_count==5 && env.rust_formatter==4 && env.rodata_size==2);
        auto finish=[&](unsigned code_cap,unsigned rel_cap) {
            a64_rust::k_formatter(&env,&tu,jobs,1,reinterpret_cast<uint8_t*>(words),code_cap,
                                  relocs,rel_cap,bumps,frame);
        };
        finish(bumps[2],8);
        assert(bumps[40]==UINT32_MAX && tu.func_count==1);
        finish(sizeof(words),bumps[3]);
        assert(bumps[40]==UINT32_MAX && tu.func_count==1);
        finish(sizeof(words),8);
        assert(bumps[40]==1 && jobs[1].reloc_count==1);
        write_object(tu,env,job,ts.d_src,reinterpret_cast<const uint8_t*>(words),relocs,opt->layout);
        return;
    }
    if (frame) {
        const bool pac=flags & CF_A64_PAC_RET;
        if (core) {
            unsigned start=pac+1, end=relocs[0].offset/4;
            assert(words[pac]==(0x14000000 | (end+1-pac)));
            if (pac) assert(words[start]==0xd503233f && words[end-1]==0xd50323bf);
            assert(words[start+pac]==0xa9bf7bfd && words[start+pac+2]==0x910003fd);
            assert(words[end-1-pac]==0xa8c17bfd && words[end+1]==0xa9bc7bfd);
        } else {
            assert(words[pac]==0xa9bf7bfd);
            assert(words[pac+1]==0x910003fd || (words[pac+1]==0x910003ef && words[pac+2]==0xaa0f03fd));
            assert(words[job.code_len/4-1]==0xd65f03c0);
        }
    }
    if (tracked_job==-2) {
        // The scalar constant is selected as a one-instruction leaf.
        unsigned pac=frame && (flags&CF_A64_PAC_RET);
        assert(job.code_len==4*(2+3*frame+2*pac) && !job.reloc_count);
        if (frame) {
            assert(words[pac+1]==0x910003fd && words[pac+2]==0x528000e0 && words[pac+3]==0xa8c17bfd);
            if (pac) assert(words[0]==0xd503233f && words[5]==0xd50323bf);
            env.compile_flags |= CF_A64_UNWIND;
            lower();
            assert(job.error_code==-118);
        }
        return;
    }
    if (flags & CF_A64_PAC_RET) {
        bool framed=core || tracked_job==1 ||
            std::find(words,words+job.code_len/4,0xa9bf7bfdu)!=words+job.code_len/4;
        assert((words[0]==0xd503233f)==framed); // PACIASP before saving LR
        if (!core && framed) assert(words[job.code_len/4-2]==0xd50323bf); // AUTIASP
    }
    if (dump && core) {
        write_object(tu,env,job,ts.d_src,reinterpret_cast<const uint8_t*>(words),relocs,{});
    } else if (dump) {
        // Assemble the recorded words and branch relocation for a rustc
        // caller without running the GPU driver or translating the body.
        auto name=symbol(job.sym_id);
        printf(".text\n.global %s\n%s:\n",name.c_str(),name.c_str());
        assert(!(job.code_len%4));
        for (unsigned i=0; i<job.code_len/4; ++i) printf(".inst 0x%08x\n",words[i]);
        for (unsigned i=0; i<job.reloc_count; ++i) {
            const auto& r=relocs[i];
            unsigned kind=(unsigned(r.type_hi)<<8)|r.type;
            assert((kind==282 || kind==283) && !r.addend && r.target_kind==REL_SYM);
            printf(".reloc %s+%u, R_AARCH64_%s26, %s\n",name.c_str(),r.offset,
                   kind==283 ? "CALL" : "JUMP",symbol(r.target_id).c_str());
        }
    }
    if (core) {
        assert(fm.ir_len==3 && ops[0].op==IR_A64_RUST_PANIC_STR && job.reloc_count==2);
        for (unsigned i=0; i<2; ++i) {
            const auto& r=relocs[i];
            assert(r.target_kind==REL_SYM && r.target_id==1+i && !r.addend && r.offset<job.code_len);
            assert((unsigned(r.type_hi)*256+r.type)==282+i);
            assert(words[r.offset/4]==(i ? 0x94000000 : 0x14000000));
        }
        assert(relocs[1].offset+4==job.code_len);
        auto& count=params[types[job.type_id].members_start+1].type_id;
        count=TID_U32;
        lower();
        assert(job.error_code==-118);
        job.error_code=0;
        count=TID_U64;
        ops[1].imm=ops[2].imm;
        lower();
        assert(job.error_code==-118);
        job.error_code=0;
        ops[1].imm=1;
        ops[2].op=IR_NOP;
        lower();
        assert(job.error_code==-118);
        return;
    }
    if (tracked_job==0 || tracked_job==2) {
        assert(!job.reloc_count);
        if (flags & CF_NO_SSE) {
            // Inject a vector load via a raw word to bypass the IR FP filter.
            // The final soft-float code check must still reject the job.
            fm.ir_len=1;
            ops[0]={IR_A64_SYSTEM,0,0,0,0,0x3dc00000u};
            lower();
            assert(job.error_code==-105);
        }
        return;
    }
    assert(job.reloc_count==1);
    assert(relocs[0].target_kind==REL_SYM && relocs[0].target_id==jobs[0].sym_id);
    unsigned at=0;
    while (at<fm.ir_len && ops[at].op!=IR_CALL_SYM) ++at;
    assert(at<fm.ir_len);
    // Redirecting to a different non-inlinable symbol must also fail.
    syms[2].is_inline_asm=INLINE_NEVER;
    ops[at].imm=jobs[2].sym_id;
    lower();
    assert(job.error_code==-118);
    job.error_code=0;
    // Even an optimizer that silently drops a call must fail closed.
    ops[at].op=IR_NOP;
    lower();
    assert(job.error_code==-118);
    job.error_code=0;
    job.func_flags |= 16u;
    lower();
    assert(job.error_code==-118);
}

int main(int argc, char** argv) {
    if (argc>1 && !strcmp(argv[1],"--object")) {
        CliOpts opt;
        if (!parse_cli_opts(argc-1,argv+1,opt) || !opt.rust || !opt.rust_core || !opt.layout.rust.name[0]) return 1;
        char core[16]="Cs";
        unsigned n=2;
        a64_rust::base62(core,n,opt.rust_core);
        core[n]='_';
        run(opt.compile_flags,true,0,true,true,core,opt.rust_options.force_frame_pointers,&opt);
        return 0;
    }
    if (argc==2 || argc==3) {
        uint64_t flags=std::stoull(argv[1]);
        assert(flags & CF_AARCH64);
        bool frame=strstr(argv[1],":fp")!=nullptr;
        if (argc==3) run(flags,true,0,true,true,argv[2],frame);
        else for (int job=0; job<3; ++job) run(flags,true,job,true,true,nullptr,frame);
        return 0;
    }
    for (unsigned word : {0x1e202800u,0x4e208400u,0x3dc00000u,0xfd000000u,0x04a00000u}) {
        A64Emitter a{};
        a.code=&word;
        a.pos=1;
        assert(!a64_rust::integer_code(a)); // FP, NEON, vector load/store, SVE
    }
    constexpr uint64_t soft=CF_KERNEL_MODEL|CF_NO_SSE|CF_STRICT_ALIGN|CF_ALIGN_4|CF_A64_PAC_RET;
    for (uint64_t features : {soft,soft & ~CF_A64_PAC_RET}) {
        run(features|CF_A64_OPT,true,-2);
        run(features|CF_A64_OPT,true,-2,false,false,nullptr,true);
        run(features|CF_A64_OPT,true,0,true,false,"Cs1_",true);
    }
    run(soft|CF_A64_OPT,true);
    run(soft|CF_A64_OPT,true,0,true,false,"Cs1_");
    for (int job=0; job<3; ++job) {
        run(soft,true,job,true);
        run(soft|CF_A64_OPT,true,job,true);
    }
    run(0,false,0,true,false,"Cs1_");
    run(0,true,0,true,false,"Cs1_");
    run(CF_A64_OPT|CF_A64_OPT3,true,0,true,false,"Cs1aAZ9_");
    run(0,false);
    run(0,true);
    run(CF_A64_OPT|CF_A64_OPT3,true);
    for (int job=0; job<3; ++job) {
        run(0,true,job);
        run(CF_A64_OPT|CF_A64_OPT3,true,job);
        run(0,true,job,true);
        run(CF_A64_OPT|CF_A64_OPT3,true,job,true);
    }
}
