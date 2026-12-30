// Exercise the recorder, both emitter passes, native ELF and LLVM layout
// on a single live C function with an optional inlined assembly helper.
#include "emitter-test.hpp"
#include "compiler_api.hpp"
#include "lexer-helpers.h"
#include <iostream>
#include <vector>
template<class T> T atomicOr(T* p,T v) { return std::atomic_ref(*p).fetch_or(v); }
template<class T> T atomicMax(T* p,T v) { return *p=std::max(*p,v); }
#include "elf-block-test.hpp"
#define __CUDACC__
#define __syncthreads() elf_test::suspend(elf_test::barrier)
#define __syncthreads_or(v) elf_test::suspend(elf_test::vote,v)
#include "gpu_a64_data_order.cuh"
#undef __syncthreads_or
#undef __syncthreads
#undef __CUDACC__
void __syncthreads();
#include "gpu_a64_layout.cuh"

static FuncScratch scratch;
static a64_layout::Writer layout;

int main(int argc,char** argv) {
    assert(argc==3);
    std::string mode=argv[1];
    bool store=mode=="store" || mode=="store-negative";
    bool negative=mode=="negative" || mode=="store-negative";
    TuEnv env{};
    TypeRec types[128]{};
    SymRec syms[32]{};
    std::vector<int> heads(TU_SYM_HASH_CAP,-1),tags(TU_SYM_HASH_CAP,-1);
    env.sym_hash=heads.data(); env.tag_hash=tags.data(); env.syms=syms; env.max_syms=32;
    env.types=types; env.max_types=128; env.single_threaded=1;
    env.compile_flags=CF_AARCH64|CF_A64_OPT|CF_KERNEL_MODEL|CF_NO_SSE|CF_A64_PAC_RET|
        CF_A64_NO_TAIL|CF_STACK_SYSREG|(512ull<<16)|CF_AUTO_ZERO|CF_ALIGN_8;
    if (store) env.compile_flags|=CF_A64_PATCH_4_2;
    tu_init_builtin_types(env);
    char synth[1024]{};
    alignas(4) char arena[1024]{};
    env.asm_text=arena; env.asm_text_cap=sizeof(arena);
    env.synth_names=synth; env.synth_cap=sizeof(synth);
    CustomSecRec sections[4]{};
    CustomDataItem items[8]{};
    env.custom_secs=sections; env.max_custom_secs=4;
    env.cdata_items=items; env.max_cdata_items=8;
    FieldRec fields[32]{};
    env.fields=fields; env.max_fields=32;
    FuncParamRec params[16]{};
    env.params=params; env.max_params=16;
    uint8_t data[2048]{}, ro[2048]{};
    RelocRec dr[16]{};
    env.data_relocs=dr; env.max_data_relocs=16;
    env.data=data; env.data_cap=sizeof(data);
    env.rodata=ro; env.rodata_cap=sizeof(ro);
    std::string source((std::istreambuf_iterator<char>(std::cin)),{});
    unsigned n=source.size()+1;
    source.resize(n+128);
    std::vector<uint8_t> kinds(n);
    std::vector<uint32_t> off(n),len(n),match(n,UINT32_MAX);
    std::vector<uint16_t> flags(n);
    std::vector<uint64_t> val(n);
    TokenStreamSoA ts{};
    env.wave_src=ts.d_src=source.data();
    ts.src_size=ts.cap_tokens=n;
    ts.src_cap=source.size();
    ts.d_kind=kinds.data(); ts.d_off=off.data(); ts.d_len=len.data();
    ts.d_flags=flags.data(); ts.d_val=val.data(); ts.d_match=match.data();
    ts.total_tokens=tokenize_range<true>(ts.d_src,n,0,n,0,ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
    std::vector<unsigned> stack;
    for (unsigned i=0;i<ts.total_tokens;++i) {
        lex_classify_and_store_one(ts.d_src,i,kinds[i],flags[i],off[i],len[i],
                                   ts.d_kind,ts.d_off,ts.d_len,ts.d_val,ts.d_flags);
        if (kinds[i]==TK_LBRACE) stack.push_back(i);
        if (kinds[i]==TK_RBRACE) {
            assert(!stack.empty());
            match[i]=stack.back(); match[stack.back()]=i; stack.pop_back();
        }
    }
    assert(stack.empty());
    TuDesc tu{};
    FuncJob jobs[2]{};
    tu.tok_count=ts.total_tokens;
    run_tu_decl_pass_dev(ts,tu,env,jobs,2,tu.func_count,&scratch.dscr);
    assert(!tu.error_code && tu.func_count==(store ? 1 : 2));
    auto& job=jobs[tu.func_count-1];
    if (!store) {
        auto& helper=syms[jobs[0].sym_id];
        assert(jobs[0].func_flags&1);
        helper.is_inline_asm=1;
        helper.body_start=jobs[0].body_start;
        helper.body_end=jobs[0].body_end;
    }
    tu.func_count=1;
    IrOp ops[128]{};
    scratch.dscr.init();
    FuncCompilerT<X64IrRec,true,true> fc{};
    fc.cur=TokCursor{&ts,job.body_start,job.body_end+1,&scratch.dscr};
    fc.env=&env; fc.sc=&scratch;
    std::fill_n(scratch.local_hash,256,-1);
    fc.a={ops,0,128}; fc.func_sym_id=job.sym_id; fc.func_type_id=job.type_id;
    fc.compile_function();
    assert(!fc.err_code && !fc.a.overflow && fc.cur.pos==job.body_end+1);
    if (!store) {
        auto& helper=syms[jobs[0].sym_id];
        helper.is_defined=0;
        helper.linkage=LINK_LOCAL;
    }
    IrFuncMeta fm{0,fc.a.pos};
    auto select=[&] {
        if (store) {
            a64_global_store::Plan plan{};
            return a64_global_store::select(env,types[job.type_id],ops,fm.ir_len,plan) &&
                   a64_global_store::plain(env,ts,tu,job,plan);
        }
        a64_alt_copy::Plan plan{};
        return a64_alt_copy::select(env,types[job.type_id],ops,fm.ir_len,plan) &&
               a64_alt_copy::plain(env,ts,tu,job);
    };
    if (negative) {
        assert(!select());
        return 0;
    }
    assert(select());
    for (unsigned i=0;i<fm.ir_len;++i) {
        auto& op=ops[i];
        auto saved=op;
        op.flags=0x10; assert(!select()); op=saved;
        op={IR_CALL_R64,RAX}; assert(!select()); op=saved;
        if (op.op==IR_JCC || op.op==IR_JMP || op.op==IR_ADD_RI64 || op.op==IR_IMUL_RRI64) {
            ++op.imm; assert(!select()); op=saved;
        }
        if (op.op==IR_A64_ALTERNATIVE) {
            auto& site=a64_jump_site(env,op.aux);
            site.key^=1; assert(!select()); site.key^=1;
            op.aux=0; assert(!select()); op=saved;
        }
    }
    unsigned bumps[48]{},positions[128]{};
    alignas(16) uint8_t code[1024]{};
    RelocRec rel[16]{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,positions,code,bumps,sizeof(code),rel,16,ts,&tu,nullptr);
    assert(!job.error_code && (store ? job.reloc_count==2 : job.jump_head!=0));
    unsigned failed=UINT32_MAX,bytes=0,offset=0,map[32]{};
    k_a64_split_sections(&env,ts.d_src,&failed,&tu,&job,rel,true);
    assert(failed==UINT32_MAX);
    ElfOutputDesc desc{};
    gridDim.x=1;
    elf_test::run([&] { k_elf_layout_tus(&tu,1,&env,&job,1,ts.d_src,&desc,&bytes); });
    assert(bytes && bytes==desc.out_size);
    RelocRec tmp[16]{};
    assert(env.num_data_relocs<=16);
    elf_test::run([&] { a64_data_order::order(&env,1,tmp,16); });
    std::vector<uint8_t> native(bytes),out(2*bytes+a64_layout::extra_bytes);
    elf_test::run([&] {
        k_elf_emit_tus(&tu,1,&env,&job,code,rel,ts.d_src,&desc,&offset,native.data(),map,32,0,{},&failed);
    });
    elf_test::run([&] { k_elf_emit_funcs(&env,&job,1,code,rel,&desc,native.data(),map,32,&failed); });
    assert(failed==UINT32_MAX);
    A64LayoutOptions opts{};
    opts.kind=1;
    assert(strlen(argv[2])<sizeof(opts.ident));
    strcpy(opts.ident,argv[2]);
    unsigned size=layout.emit(native.data(),out.data(),out.size(),env,"sample.c",8,opts,map);
    assert(size);
    for (unsigned i=1;i<layout.nsec;++i)
        if (layout.copy_from[i]) memcpy(out.data()+layout.sec[i].sh_offset,layout.copy_from[i],layout.sec[i].sh_size);
    assert(fwrite(out.data(),1,size,stdout)==size);
}
