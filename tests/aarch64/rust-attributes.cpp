// Single-lane run of the Rust lowering, declaration pass and ARM64 recorder.
// Check the actual section and final branch relocation before ELF packing.
#include "emitter-test.hpp"
#define GPUCC_LEXER_DEVICE_ONLY
#define __syncthreads() ((void)0)
#include "gpu_rust.cuh"
#include <string>
#include <vector>
template<class T> T atomicOr(T* p,T v) { return std::atomic_ref(*p).fetch_or(v); }
template<class T> T atomicMax(T* p,T v) { return *p=std::max(*p,v); }

static void run(uint64_t flags, bool capacity, int tracked_job = -1, bool strings = false, bool dump = false) {
    std::string src = R"rs(#![no_std]
#[cfg(any())] #[cold] #[no_mangle] pub extern "C" fn removed()->u32{1}
#[inline(never)] #[cold] #[no_mangle] pub extern "C" fn isolated(x:u32)->u32{x+7}
#[no_mangle] pub extern "C" fn invoke(y:u32)->u32{isolated(y)}
#[cold] #[export_name="signal_error"] pub extern "C" fn signal(x:u32)->u32{x}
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
    unsigned n=src.size()+1;
    src.resize(n+128);
    std::vector<uint8_t> kinds(n);
    std::vector<uint32_t> off(n),len(n),match(n,UINT32_MAX);
    std::vector<uint16_t> tf(n);
    std::vector<uint64_t> val(n);
    TokenStreamSoA ts{};
    ts.d_src=src.data(); ts.src_size=ts.cap_tokens=n; ts.src_cap=src.size();
    ts.d_kind=kinds.data(); ts.d_off=off.data(); ts.d_len=len.data();
    ts.d_val=val.data(); ts.d_flags=tf.data(); ts.d_match=match.data();
    ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags,0,nullptr,nullptr,false);
    for (unsigned i=0;i<ts.total_tokens;++i)
        lex_classify_and_store_one(ts.d_src,i,kinds[i],tf[i],off[i],len[i],
                                   ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    TuDesc tu{};
    gpu_rust::k_lower(ts,&tu,nullptr);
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
    char names[32]{};
    env.custom_secs=sections; env.max_custom_secs=capacity;
    env.synth_names=names; env.synth_cap=sizeof(names);
    static FuncScratch scratch;
    FuncJob jobs[3]{};
    run_tu_decl_pass_dev(ts,tu,env,jobs,3,tu.func_count,&scratch.dscr);
    assert(!tu.error_code && tu.func_count==3 && env.num_syms==3);
    assert(!a64_rust_attributes(ts,tu,env,jobs,2));
    unsigned bad=0;
    k_a64_decl_capacity(&env,1,&bad,ts,&tu,jobs,3);
    if (!capacity) { assert(bad==UINT32_MAX); return; }
    assert(!bad && env.num_custom_secs==1 && sections[0].is_exec && !sections[0].is_write);
    assert(!strcmp(tu_str_ptr(env,ts.d_src,sections[0].name_off),".text.unlikely."));
    assert(syms[0].is_inline_asm==INLINE_NEVER && syms[0].section==SEC_FIRST_CUSTOM);
    assert(jobs[0].func_flags==FJ_RUST_COLD && jobs[2].func_flags==FJ_RUST_COLD);
    assert(sections[0].align==4 && custom_function_alignment(env.compile_flags,jobs[0].func_flags)==4);
    assert(custom_function_alignment(CF_ALIGN_8,FJ_RUST_COLD)==8);
    assert(custom_function_alignment(CF_ALIGN_16,FJ_RUST_COLD)==16);
    assert(custom_function_alignment(CF_ALIGN_32,FJ_RUST_COLD)==32);
    assert(custom_function_alignment(0,0)==16);
    assert(syms[1].section==SEC_TEXT && jobs[1].func_flags==FJ_RUST_FORWARD);
    assert(syms[2].section==SEC_FIRST_CUSTOM && !syms[2].is_inline_asm);
    assert(std::string(ts.d_src+syms[2].name_off,syms[2].name_len)=="signal_error");

    auto& job=jobs[tracked_job < 0 ? 1 : tracked_job];
    if (tracked_job >= 0) {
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
    if (dump) {
        // Assemble the recorded words and branch relocation for a rustc
        // caller without running the GPU driver or translating the body.
        const char* names[]={"isolated","invoke","signal_error"};
        const char* name=names[tracked_job];
        printf(".text\n.global %s\n%s:\n",name,name);
        assert(!(job.code_len%4));
        for (unsigned i=0; i<job.code_len/4; ++i) printf(".inst 0x%08x\n",words[i]);
        if (job.reloc_count) {
            unsigned kind=(unsigned(relocs[0].type_hi)<<8)|relocs[0].type;
            assert(kind==282 || kind==283);
            printf(".reloc %s+%u, R_AARCH64_%s26, isolated\n",name,relocs[0].offset,kind==283 ? "CALL" : "JUMP");
        }
    }
    if (tracked_job==0 || tracked_job==2) {
        assert(!job.reloc_count);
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
    if (argc==2) {
        assert(!strcmp(argv[1],"0") || !strcmp(argv[1],"1"));
        for (int job=0; job<3; ++job)
            run(argv[1][0]=='0' ? 0 : CF_A64_OPT|CF_A64_OPT3,true,job,true,true);
        return 0;
    }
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
