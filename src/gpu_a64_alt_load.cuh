#pragma once
#include "gpu_a64_jump.cuh"
#include "gpu_a64_system.cuh"

// One base-register load, optionally preceded by a patchable barrier.
// The original and replacement share x8 for the address and result. This
// overlap is valid for "=r" because the load consumes the last input.
struct A64AltLoad {
    const char* text;
    unsigned size, pos, width, barrier, barrier_cap, load_cap;

    __device__ void spaces() {
        while (pos<size && (text[pos]==' ' || text[pos]=='\t')) ++pos;
    }
    __device__ bool take(const char* s) {
        spaces();
        unsigned i=pos;
        while (*s) if (i==size || text[i++]!=*s++) return false;
        pos=i;
        return true;
    }
    __device__ bool capability(unsigned& cap) {
        spaces();
        unsigned start=pos;
        cap=0;
        while (pos<size && text[pos]>='0' && text[pos]<='9') {
            if (pos!=start && !cap) return false; // no octal
            cap=10*cap+text[pos++]-'0';
            if (cap>=0x8000) return false; // callback bit
        }
        return pos!=start;
    }
    // Check both PREL32 expressions, both length fields and the two
    // .org assertions. The accepted instructions are each exactly 4 bytes.
    __device__ bool record(unsigned& cap) {
        return take("\n") && take("662:") && take("\n") &&
            take(".pushsection ") && take(".altinstructions") && take(",") && take("\"a\"") && take("\n") &&
            take(".word ") && take("661b") && take("-") && take(".") && take("\n") &&
            take(".word ") && take("663f") && take("-") && take(".") && take("\n") &&
            take(".hword ") && capability(cap) && take("\n") &&
            take(".byte ") && take("662b-661b") && take("\n") &&
            take(".byte ") && take("664f-663f") && take("\n") &&
            take(".popsection") && take("\n") && take(".subsection ") && take("1") && take("\n") &&
            take("663:") && take("\n");
    }
    __device__ bool finish() {
        return take("\n") && take("664:") && take("\n") &&
            take(".org ") && take(".") && take("-") && take("(664b-663b)") && take("+") && take("(662b-661b)") && take("\n") &&
            take(".org ") && take(".") && take("-") && take("(662b-661b)") && take("+") && take("(664b-663b)") && take("\n") &&
            take(".previous");
    }
    __device__ unsigned load(bool acquire) {
        unsigned w=take(acquire ? "ldarb " : "ldrb ") ? 1 :
                   take(acquire ? "ldarh " : "ldrh ") ? 2 :
                   take(acquire ? "ldar " : "ldr ") ? 4 : 0;
        if (!w) return 0;
        if (!take("%w0")) {
            if (w!=4 || (!take("%0") && !take("%x0"))) return 0;
            w=8;
        }
        return take(",") && take("[") && (take("%1") || take("%x1")) && take("]") ? w : 0;
    }
    __device__ __noinline__ bool parse() {
        if (!take("661:") || !take("\n")) return false;
        if (take("nop")) {
            if (!record(barrier_cap)) return false;
            spaces();
            unsigned start=pos;
            while (pos<size && text[pos]!='\n') ++pos;
            barrier=a64_data_barrier(text+start,pos-start);
            if (!barrier || !finish() || !take("\n") || !take("661:") || !take("\n")) return false;
        }
        width=load(false);
        if (!width || !record(load_cap) || load(true)!=width || !finish()) return false;
        spaces();
        return pos==size;
    }
    template<class Recorder>
    __device__ bool emit(TuEnv& env, Recorder& out) const {
        unsigned base=tu_alloc_asm_text(env,(barrier ? 2 : 1)*sizeof(A64JumpSite)+3);
        if (base==UINT32_MAX) return false;
        unsigned id=((base+3)&~3u)+1;
        auto patch=[&](unsigned original, unsigned replacement, unsigned cap) {
            a64_jump_site(env,id)={replacement,0,UINT32_MAX,UINT32_MAX,0,A64JumpSite::Inline | cap};
            out.a64_alternative(original,id);
            id+=sizeof(A64JumpSite);
        };
        if (barrier) patch(0xd503201f,barrier,barrier_cap);
        unsigned bits=(width==8 ? 3u : width==4 ? 2u : width==2 ? 1u : 0u)<<30;
        patch(0x39400108u | bits,0x08dffd08u | bits,load_cap);
        return true;
    }
};
