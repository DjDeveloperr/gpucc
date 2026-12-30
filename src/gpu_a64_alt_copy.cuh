#pragma once
#include "gpu_a64_forward.cuh"
#include "gpu_a64_jump.cuh"
#include "gpu_a64_subtract.cuh"

namespace a64_alt_copy {
// The inline assembler records a load using x8 as both address and
// destination. A copy loop keeps the end pointer there instead. Rename
// both versions of the patch site together, after the sizing pass.
struct Plan {
    unsigned barrier, load, shift;

    __device__ void emit(A64Emitter& a, uint32_t* head) const {
        constexpr unsigned dst=0, src=1, count=2, end=8, next=9, value=10;
        unsigned stride=1u<<shift;
        a.emit(0x8b000000 | count<<16 | shift<<10 | src<<5 | end); // add end,src,count,lsl
        a.emit(0xeb00001f | end<<16 | src<<5); // cmp src,end
        unsigned length=6+unsigned(barrier!=0);
        a.emit(0x54000002 | (length+1)<<5); // b.hs exit
        unsigned loop=a.pos;
        a.emit(0x91000000 | stride<<10 | src<<5 | next);
        if (barrier) {
            if (head) {
                auto& b=a64_jump_site(*a.env,barrier);
                b.pc=4*a.pos;
                *head=barrier;
                head=&b.next;
            }
            a.emit(0xd503201f);
        }
        unsigned operands=src<<5 | value;
        if (head) {
            auto& l=a64_jump_site(*a.env,load);
            l.pc=4*a.pos;
            l.key=(l.key & ~1023u) | operands;
            *head=load;
        }
        a.emit(0x39400000u | shift<<30 | operands); // ldr
        a.emit(0xeb00001f | end<<16 | next<<5);
        a.emit(0xaa0003e0 | next<<16 | src);
        a.emit(0x38000400u | shift<<30 | stride<<12 | dst<<5 | value); // str [dst],stride
        a.emit(0x54000003 | ((loop-a.pos)&0x7ffff)<<5); // b.lo loop
        a.emit(0xd65f03c0);
    }
};

struct Reader : a64_subtract::Reader {
    __device__ bool advance(uint64_t slot, unsigned width) {
        return take(IR_MOV_RM64,RAX,RBP,slot) && take(IR_MOV_RR64,R11,RAX) &&
               take(IR_ADD_RI64,RAX,0,width) && take(IR_MOV_MR64,RBP,RAX,slot) &&
               take(IR_MOV_RR64,RAX,R11);
    }
    __device__ bool site(const TuEnv& env, unsigned original, unsigned replacement, unsigned& id) {
        if (i>=n || !env.asm_text) return false;
        id=ops[i].aux;
        unsigned off=id-1;
        if ((off&3) || off>env.asm_text_used || env.asm_text_used>env.asm_text_cap ||
            env.asm_text_used-off<sizeof(A64JumpSite) || !take(IR_A64_ALTERNATIVE,0,0,original))
            return false;
        const auto& s=a64_jump_site(env,id);
        if (!s.replacement() || s.pc!=UINT32_MAX || s.target!=UINT32_MAX || s.next || s.addend ||
            s.capability>=A64JumpSite::Inline+32768) return false;
        if (replacement) return s.key==replacement;
        return (s.key & ~0xf20u)==0xd503309f; // dsb or dmb
    }
    __device__ bool match(const TuEnv& env, Plan& p) {
        if (n<46 || n>51 || ops[2].imm>128 || (ops[2].imm&15)) return false;
        for (unsigned j=0;j<n;++j)
            if ((ops[j].flags & ~1u) || (ops[j].aux && ops[j].op!=IR_A64_ALTERNATIVE)) return false;
        uint64_t dst,src,end,arg,result;
        if (!start() || !take(IR_MOV_RM64,RAX,RBP,x) || !spill(dst,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,divisor) || !spill(src,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,src) || !take(IR_MOV_RR64,RCX,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,output)) return false;
        if (take(IR_IMUL_RRI64,RAX,RAX,4)) p.shift=2;
        else if (take(IR_IMUL_RRI64,RAX,RAX,8)) p.shift=3;
        else return false;
        if (!take(IR_ADD_RR64,RAX,RCX) || !spill(end,RAX)) return false;
        unsigned loop=i, width=1u<<p.shift;
        if (!take(IR_MOV_RM64,RAX,RBP,src) || !take(IR_MOV_RR64,RCX,RAX) ||
            !take(IR_MOV_RM64,RAX,RBP,end) || !take(IR_CMP_RR64,RCX,RAX) ||
            !take(IR_SETCC,CC_B,RAX) || !take(IR_TEST_RR64,RAX,RAX) ||
            !take(IR_JCC,CC_E,0,n-2) || !advance(dst,width) || !take(IR_PUSH,RAX) ||
            !advance(src,width) || !spill(arg,RAX)) return false;
        bool word=width==4;
        bool zero=take(IR_XOR_RR32,RAX,RAX);
        if ((zero && !spill(result,RAX,word)) || !take(IR_MOV_RM64,RAX,RBP,arg) ||
            !take(IR_ASM_BARRIER)) return false;
        if (i<n && ops[i].imm==0xd503201f && !site(env,0xd503201f,0,p.barrier)) return false;
        unsigned bits=p.shift<<30;
        return site(env,0x39400108u | bits,0x08dffd08u | bits,p.load) &&
            take(IR_ASM_BARRIER) &&
            (zero ? take(word ? IR_MOV_MR32 : IR_MOV_MR64,RBP,RAX,result) : spill(result,RAX,word)) &&
            take(word ? IR_MOV_RM32 : IR_MOV_RM64,RAX,RBP,result) &&
            take(IR_JMP,0,0,i+1) && take(IR_POP,RCX) && take(word ? IR_MOV_MR32 : IR_MOV_MR64,RCX,RAX) &&
            take(IR_JMP,0,0,loop) && take(IR_LEAVE) && take(IR_RET) && i==n;
    }
};

// In addition to the caller's slots, check the inlined helper's parameter
// and result. The pointee may be volatile, but the two private slots must
// be plain. The recorder already checked the full assembly and constraints.
__device__ inline bool plain(const TuEnv& env, const TokenStreamSoA& ts,
                             const TuDesc& tu, const FuncJob& job) {
    if (!a64_forward::plain_slots(env,ts,tu,job)) return false;
    const auto* k=ts.d_kind;
    bool found=false;
    for (unsigned j=job.body_start+1;j<job.body_end;++j) {
        if (k[j]!=TK_IDENT || k[j+1]!=TK_LPAREN) continue;
        int id=tu_find_sym_ro(env,ts.d_src,env.sym_hash,ts.d_val[j],ts.d_src+ts.d_off[j],ts.d_len[j]);
        if (found || id<0) return false;
        const auto& s=env.syms[id];
        unsigned b=s.body_start, e=s.body_end;
        if (s.kind!=SYM_FUNC || s.is_inline_asm!=1 || e>=job.body_start || b>=e ||
            b<tu.tok_start+3 || k[b-1]!=TK_RPAREN || k[b-2]!=TK_IDENT || k[b-3]!=TK_STAR ||
            k[b]!=TK_LBRACE || e-b<9 || k[e]!=TK_RBRACE) return false;
        unsigned t=b+1;
        if (k[t]==TK_IDENT && a64_forward::plain_alias(env,ts,tu.tok_start,t,8)) ++t;
        else while (t<e && a64_forward::integer_spec(k[t])) ++t;
        if (t==b+1 || t+3>=e || k[t]!=TK_IDENT || k[t+1]!=TK_SEMI || k[t+2]!=TK_ASM ||
            k[t+3]!=TK_VOLATILE || k[e-3]!=TK_RETURN || k[e-2]!=TK_IDENT || k[e-1]!=TK_SEMI)
            return false;
        found=true;
    }
    return found;
}

__device__ __noinline__ bool select(const TuEnv& env, const TypeRec& ft,
                                    const IrOp* ops, unsigned n, Plan& plan) {
    constexpr uint64_t flags=CF_KERNEL_MODEL|CF_A64_OPT;
    if ((env.compile_flags&flags)!=flags ||
        (env.compile_flags&(CF_A64_GNU|CF_A64_COFF|CF_A64_PIC|CF_A64_UNWIND|CF_A64_DWARF4|CF_STRICT_ALIGN)) ||
        !a64_forward::fixed_signature(env,ft) || ft.base!=TID_VOID || ft.members_count!=3) return false;
    for (unsigned j=0;j<3;++j) {
        unsigned id=env.params[ft.members_start+j].type_id;
        if (a64_forward::scalar_width(env,id)!=8 || env.types[id].kind!=(j==2 ? TY_U64 : TY_PTR))
            return false;
    }
    Reader reader{{ops,n}};
    return reader.match(env,plan);
}
} // namespace a64_alt_copy
