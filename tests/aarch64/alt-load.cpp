// Single-lane test of the real function parser, lowerer and alternatives
// writer. Supply token spans and a minimal relocatable ELF container.
#include "emitter-test.hpp"
#include <cstdio>
#include <string>
#include <vector>
struct uint4 { unsigned x,y,z,w; };
void __syncthreads();
int __syncthreads_or(bool);
using std::min;
template<class T> T atomicOr(T* p,T v) { return *p|=v; }
#include "gpu_elf.cuh"

static std::string alt(std::string original, std::string replacement, unsigned cap) {
    return "661:\n\t"+original+"\n662:\n.pushsection .altinstructions,\"a\"\n"
           " .word 661b - .\n .word 663f - .\n .hword "+std::to_string(cap)+
           "\n .byte 662b-661b\n .byte 664f-663f\n.popsection\n.subsection 1\n663:\n\t"+
           replacement+"\n664:\n\t.org\t. - (664b-663b) + (662b-661b)\n"
           "\t.org\t. - (662b-661b) + (664b-663b)\n\t.previous\n";
}

static TuEnv env;
static SymRec syms[4];
static FuncJob jobs[4];
static unsigned bumps[48];
alignas(16) static uint8_t code[4096];
static FuncScratch scratch;

// T readN(void *p, T v) { asm volatile(template : "=r"(v) : "r"(p)); return v; }
static int compile(std::string text, unsigned type, int index=-1,
                   std::string output="=r", std::string input="r", bool pointer=true,
                   std::string clobber="") {
    uint8_t kinds[23]={TK_LBRACE,TK_ASM,TK_VOLATILE,TK_LPAREN,TK_STR,TK_COLON,TK_STR,
        TK_LPAREN,TK_IDENT,TK_RPAREN,TK_COLON,TK_STR,TK_LPAREN,TK_IDENT,TK_RPAREN,
        TK_RPAREN,TK_SEMI,TK_RETURN,TK_IDENT,TK_SEMI,TK_RBRACE};
    unsigned n=21;
    uint32_t off[23]{},len[23]{},match[23]{};
    uint16_t flags[23]{};
    uint64_t val[23]{};
    std::string src="pv";
    auto literal=[&](unsigned i, const std::string& s) {
        off[i]=src.size();
        src+='"';
        for (char c:s) {
            if (c=='\n') src+="\\n";
            else if (c=='\t') src+="\\t";
            else if (c=='"') src+="\\\"";
            else src+=c;
        }
        src+='"';
        len[i]=src.size()-off[i];
    };
    literal(4,text);
    literal(6,output);
    literal(11,input);
    if (!clobber.empty()) {
        std::move_backward(kinds+15,kinds+n,kinds+n+2);
        kinds[15]=TK_COLON;
        kinds[16]=TK_STR;
        literal(16,clobber);
        n+=2;
    }
    off[8]=off[n-3]=1;
    len[8]=len[13]=len[n-3]=1;
    val[8]=val[n-3]=fnv1a_hash("v",1);
    val[13]=fnv1a_hash("p",1);
    match[0]=n-1;
    TokenStreamSoA ts{};
    ts.d_src=src.data(); ts.d_kind=kinds; ts.d_off=off; ts.d_len=len;
    ts.d_flags=flags; ts.d_val=val; ts.d_match=match; ts.total_tokens=n;
    FuncParamRec params[]={{val[13],0,1,pointer ? tu_make_ptr(env,TID_VOID) : unsigned(TID_U64)},
                           {val[8],1,1,type}};
    env.params=params;
    env.max_params=env.num_params=2;
    unsigned ft=env.num_types++;
    env.types[ft].kind=TY_FUNC;
    env.types[ft].base=type;
    env.types[ft].members_count=2;
    FuncCompilerT<X64IrRec,true,false> fc{};
    fc.cur=TokCursor{&ts,0,n,&scratch.dscr};
    fc.env=&env;
    fc.sc=&scratch;
    std::fill_n(scratch.local_hash,256,-1);
    IrOp ops[128]{};
    fc.a={ops,0,128};
    fc.func_type_id=ft;
    fc.compile_function();
    assert(!fc.a.overflow);
    if (index<0) return fc.err_code;
    assert(!fc.err_code && fc.cur.pos==n);
    auto& job=jobs[index];
    job.sym_id=index;
    job.type_id=ft;
    job.body_end=n-1;
    IrFuncMeta fm{0,fc.a.pos};
    unsigned offsets[128]{};
    TuDesc tu{};
    k_arch_d_lower_a64(&job,1,&env,ops,&fm,offsets,code,bumps,sizeof(code),nullptr,0,ts,&tu,nullptr);
    assert(!job.error_code && job.jump_head && job.code_len);
    return 0;
}

int main() {
    TypeRec types[128]{};
    int heads[TU_SYM_HASH_CAP];
    std::fill_n(heads,TU_SYM_HASH_CAP,-1);
    alignas(4) char arena[1024]{};
    env.asm_text=arena; env.asm_text_cap=sizeof(arena);
    env.syms=syms; env.num_syms=env.max_syms=4; env.sym_hash=heads;
    env.types=types; env.max_types=128; env.single_threaded=1;
    env.compile_flags=CF_AARCH64|CF_NO_SSE|CF_A64_OPT|CF_STRICT_ALIGN;
    tu_init_builtin_types(env);
    auto barrier=alt("nop","dmb osh",132);
    auto word=alt("ldr %w0, [%1]","ldar %w0, [%1]",129);
    auto full=barrier+word;
    for (auto [from,to]:std::vector<std::pair<std::string,std::string>>{
        {"661b - .","661b + ."},{"663f","663b"},{"664f-663f","664f-663f+4"},
        {".org",".org 1+"},{"132","32768"},{"129","0129"},{"dmb osh","dmb bogus"},
        {"ldar ","ldarh "},{"%w0","%x0"},{"[%1]","[%0]"},{"nop","nop; nop"},
        {".subsection 1",".subsection 2"},{".previous",".text"},{"\"a\"","\"aw\""}}) {
        auto bad=full;
        bad.replace(bad.find(from),from.size(),to);
        assert(compile(bad,TID_U32)==-102);
    }
    assert(compile(full+"ret",TID_U32)==-102);
    assert(compile(barrier,TID_U32)==-102);
    assert(compile(full,TID_U16)==-102);
    assert(compile(full,TID_U32,-1,"=&r")==-102);
    assert(compile(full,TID_U32,-1,"=r","m")==-102);
    assert(compile(full,TID_U32,-1,"=r","r",false)==-102);
    assert(compile(full,TID_U32,-1,"=r","r",true,"x8")==-102);
    env.compile_flags|=CF_A64_COFF;
    assert(compile(full,TID_U32)==-102);
    env.compile_flags&=~CF_A64_COFF;
    assert(!env.asm_text_used);
    env.asm_text_cap=sizeof(A64JumpSite);
    assert(compile(full,TID_U32)==-102);
    env.asm_text_used=0;
    env.asm_text_cap=sizeof(arena);
    compile(alt("ldrb %w0, [%1]","ldarb %w0, [%1]",0),TID_U8,0);
    compile(alt("ldrh %w0, [%1]","ldarh %w0, [%1]",32767),TID_U16,1,"=r","r",true,"memory");
    compile(full,TID_U32,2);
    compile(alt("ldr %0, [%1]","ldar %x0, [%x1]",7),TID_U64,3);

    alignas(16) uint8_t out[8192]{};
    auto eh=(Elf64_Ehdr_Dev*)out;
    auto sh=(Elf64_Shdr_Dev*)(out+64);
    auto symbols=(Elf64_Sym_Dev*)(out+1024);
    char* names=(char*)out+1280;
    A64Sections writer{4096,1,6,out,names,sh};
    TuDesc td{};
    td.func_count=4;
    unsigned size[2]{};
    for (unsigned i=0; i<4; ++i) {
        unsigned sec=syms[i].section=i<2 ? 1 : 5;
        auto& job=jobs[i];
        job.text_sec_off=size[i/2];
        size[i/2]+=job.code_len;
        elf_write_sym_64(symbols,6+i,writer.name(("read"+std::to_string(i)).c_str()),0x12,0,sec,
                         job.text_sec_off,job.code_len);
    }
    a64_layout_replacements(env,td,jobs,size[0],size+1);
    sh[1]={writer.name(".text"),1,6,0,2048,size[0],0,0,4,0};
    sh[5]={writer.name(".text.split"),1,6,0,3072,size[1],0,0,4,0};
    sh[2]={writer.name(".symtab"),2,0,0,1024,240,3,6,8,24};
    sh[3]={writer.name(".strtab"),3,0,0,1280,0,0,0,1,0};
    sh[4]={writer.name(".note.GNU-stack"),1,0,0,2048,0,0,0,1,0};
    for (unsigned i=1; i<=5; ++i) elf_write_sym_64(symbols,i,0,3,0,i,0,0);
    A64Sections layout{writer.pos,writer.names,writer.count,nullptr,nullptr,nullptr};
    layout.jump_table(env,td,jobs,2);
    writer.jump_table(env,td,jobs,2);
    assert(layout.pos==writer.pos && layout.names==writer.names && layout.count==writer.count);
    assert(writer.alt_count==5 && !writer.jump_count);
    auto rel=(Elf64_Rela_Dev*)(out+writer.alt_rela);
    for (unsigned i=0; i<5; ++i) {
        assert(a64_resolve_alternative(out,sh,rel+2*i,nullptr,0));
        assert(rel[2*i].r_info==rel[2*i+1].r_info && uint32_t(rel[2*i].r_info)==261);
    }
    // Callback entries still resolve their second PREL32 via the symbol map.
    Elf64_Rela_Dev cb[2]={{0,(1ull<<32)|261,0},{4,(2ull<<32)|261,0}};
    unsigned map[]={0,0,7};
    assert(!a64_resolve_alternative(out,sh,cb,map,2));
    assert(a64_resolve_alternative(out,sh,cb,map,3) && cb[1].r_info==((7ull<<32)|261));
    for (auto& job:jobs)
        memcpy(out+sh[syms[job.sym_id].section].sh_offset+job.text_sec_off,code+job.code_off,job.code_len);
    sh[3].sh_size=writer.names;
    memcpy(eh->e_ident,"\177ELF\2\1\1",7);
    eh->e_type=1; eh->e_machine=183; eh->e_version=1; eh->e_shoff=64; eh->e_ehsize=64;
    eh->e_shentsize=64; eh->e_shnum=writer.count; eh->e_shstrndx=3;
    assert(fwrite(out,1,writer.pos,stdout)==writer.pos);
}
