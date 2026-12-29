#pragma once
#include "gpu_types.cuh"

// Small integrated assembler for non-temporal pair-transfer loops. Each
// named, read/write operand maps to x0..x2. Only backward branches to the
// one local label are accepted, so instruction offsets are known in one pass.
struct A64PairAsm {
    const char* text;
    unsigned len, pos;
    const char* names[3];
    unsigned sizes[3];

    __device__ bool take(const char* s) {
        while (pos < len && text[pos] == ' ') ++pos;
        unsigned i = pos;
        while (*s) if (i == len || text[i++] != *s++) return false;
        pos = i;
        return true;
    }
    __device__ int operand() {
        if (!take("%[")) return -1;
        unsigned begin = pos;
        while (pos < len && text[pos] != ']') ++pos;
        if (pos == len) return -1;
        unsigned n = pos++ - begin;
        for (int i=0; i<3; ++i)
            if (dev_streq(text+begin,n,names[i],sizes[i])) return i;
        return -1;
    }
    __device__ int imm() {
        if (!take("#") || pos == len || text[pos] < '0' || text[pos] > '9') return -1;
        int v = 0;
        do {
            v = v*10 + text[pos++] - '0';
            if (v > 4095) return -1;
        } while (pos < len && text[pos] >= '0' && text[pos] <= '9');
        return v;
    }
    __device__ unsigned ident() {
        unsigned start = pos;
        while (pos < len) {
            char c = text[pos];
            if (c != '_' && !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') &&
                !(pos > start && c >= '0' && c <= '9')) break;
            ++pos;
        }
        return pos-start;
    }

    template<class Recorder>
    __device__ __noinline__ bool assemble(Recorder& out) {
        unsigned pc = 0, label_pc = 0, label = 0, label_len = 0;
        bool flags = false;
        while (pos < len) {
            if (take("\n")) continue;
            if (pos == len) break;
            unsigned word;
            bool load;
            if (take("dmb ")) {
                if (!take("nshld")) return false;
                word = 0xd50335bf;
            } else if (take("b.pl ")) {
                if (!flags || !label_len || label_pc >= pc) return false;
                unsigned start = pos, n = ident();
                if (!dev_streq(text+start,n,text+label,label_len)) return false;
                word = 0x54000005 | (((label_pc-pc) & 0x7ffff) << 5);
            } else if ((load = take("ldnp ")) || take("stp ")) {
                if (!take("q0") || !take(",") || !take("q1") || !take(",") || !take("[")) return false;
                int base = operand();
                int off = take(",") ? imm() : 0;
                if (base < 0 || off < 0 || off > 1008 || off % 16 || !take("]")) return false;
                word = (load ? 0xac400400 : 0xad000400) | ((off/16) << 15) | (base << 5);
            } else {
                unsigned op = take("add ") ? 0x91000000 : take("sub ") ? 0xd1000000 :
                              take("subs ") ? 0xf1000000 : 0;
                if (!op) {
                    if (label_len) return false;
                    label_pc = pc;
                    label = pos;
                    label_len = ident();
                    if (!label_len || !take(":") || !take("\n")) return false;
                    continue;
                }
                int rd = operand();
                if (rd < 0 || !take(",")) return false;
                int rn = operand();
                if (rn < 0 || !take(",")) return false;
                int val = imm();
                if (val < 0) return false;
                if (op == 0xf1000000) flags = true;
                word = op | (val << 10) | (rn << 5) | rd;
            }
            if (!take("\n") && pos != len) return false;
            out.a64_system(word);
            ++pc;
        }
        return pc > 0;
    }
};
