#pragma once

// Accept a complete scalar exclusive retry loop. Check every reference against
// the operand list before evaluating expressions (nested asm reuses asm_tpl).
struct A64ExclusiveAsm {
    struct Operand {
        const char* name;
        unsigned len, begin, end;
        char constraint[8];
        unsigned size;
    } args[5];
    const char* text;
    unsigned len, pos, outputs, inputs, width;
    bool memory, prefetch, acquire, release, fence;
    enum Op { Invalid, Add, Sub, And, Or, Xor, Bic, Cas } op;

    __device__ bool take(const char* s) {
        while (pos<len && (text[pos]==' ' || text[pos]=='\t')) ++pos;
        unsigned i=pos;
        while (*s) if (i==len || text[i++]!=*s++) return false;
        pos=i;
        return true;
    }

    // A mnemonic must be separated from its operands.
    __device__ bool mnemonic(const char* s) {
        unsigned start=pos;
        if (take(s) && pos<len && (text[pos]==' ' || text[pos]=='\t')) return true;
        pos=start;
        return false;
    }

    __device__ bool operand(unsigned index, unsigned bytes) {
        if (!take("%") || pos==len) return false;
        if (bytes && bytes<=4) {
            if (text[pos++]!='w') return false;
        } else if (bytes==8 && text[pos]=='x') ++pos;
        if (pos==len) return false;
        if (text[pos]!='[') return text[pos++]==char('0'+index);
        unsigned start=++pos;
        while (pos<len && text[pos]!=']') ++pos;
        const auto& arg=args[index];
        if (pos==len || !arg.len || !dev_streq(text+start,pos-start,arg.name,arg.len)) return false;
        ++pos;
        return true;
    }

    __device__ bool constraint(unsigned index, const char* s) const {
        return dev_streq_cstr(args[index].constraint,args[index].size,s);
    }

    __device__ __noinline__ bool parse() {
        if (!((outputs==3 && (inputs==1 || inputs==2)) || (outputs==4 && inputs==1)))
            return false;
        bool cas=inputs==2;
        unsigned mem=outputs-1, status=cas ? 0 : mem-1, result=cas ? 1 : 0;
        unsigned updated=outputs==4 ? 1 : 0;
        for (unsigned i=0; i<mem; ++i)
            if (!constraint(i,"=&r")) return false;
        if (!constraint(mem,"+Q") || (cas && !constraint(4,"r"))) return false;

        if (take("//")) {
            while (pos<len && text[pos]!='\n') {
                if (text[pos]=='%' || !text[pos]) return false;
                ++pos;
            }
            if (!take("\n")) return false;
        }
        prefetch=mnemonic("prfm");
        if (prefetch && (!take("pstl1strm") || !take(",") || !operand(mem,0) || !take("\n")))
            return false;
        if (!take("1:")) return false;
        acquire=take("ldaxr");
        if (!acquire && !take("ldxr")) return false;
        width=4;
        if (cas && pos<len && (text[pos]=='b' || text[pos]=='h'))
            width=text[pos++]=='b' ? 1 : 2;
        if (pos==len || (text[pos]!=' ' && text[pos]!='\t')) return false;
        unsigned start=pos;
        if (!operand(result,width)) {
            if (width!=4) return false;
            pos=start;
            width=8;
            if (!operand(result,width)) return false;
        }
        if (!take(",") || !operand(mem,0) || !take("\n")) return false;
        if (cas) {
            op=Cas;
            if (!mnemonic("eor") || !operand(status,width) || !take(",") || !operand(result,width) ||
                !take(",") || !operand(3,width) || !take("\n") ||
                !mnemonic("cbnz") || !operand(status,width) || !take(",") || !take("2f") || !take("\n"))
                return false;
        } else {
            op=mnemonic("add") ? Add : mnemonic("sub") ? Sub : mnemonic("and") ? And :
               mnemonic("orr") ? Or : mnemonic("eor") ? Xor : mnemonic("bic") ? Bic : Invalid;
            if (!op || !operand(updated,width) || !take(",") || !operand(result,width) ||
                !take(",") || !operand(outputs,width) || !take("\n")) return false;
        }
        // Always choose the register alternative, including for constants.
        if (!constraint(outputs,"r") && (op==Bic || !constraint(outputs,
            op==Add ? "Ir" : op==Sub ? "Jr" : width==8 ? "Lr" : "Kr"))) return false;
        release=take("stlxr");
        if (!release && !take("stxr")) return false;
        if (width<=2 && (pos==len || text[pos++]!=(width==1 ? 'b' : 'h'))) return false;
        if (pos==len || (text[pos]!=' ' && text[pos]!='\t') || !operand(status,4) ||
            !take(",") || !operand(cas ? 4 : updated,width) || !take(",") || !operand(mem,0) ||
            !take("\n") || !mnemonic("cbnz") || !operand(status,4) || !take(",") || !take("1b"))
            return false;
        bool newline=take("\n");
        fence=newline && mnemonic("dmb");
        if (fence && !take("ish")) return false;
        if (cas) {
            if (!newline || (fence && !take("\n"))) return false;
            while (take("\n")) {}
            if (!take("2:")) return false;
        }
        while (take("\n")) {}
        return pos==len && (memory || !(acquire || release || fence));
    }

    // One IR_A64_SYSTEM per word, with no operand evaluation or spills inside
    // the loop. x3 = address, x8 = input/replacement, x10 = expected (CAS).
    // On exit x8 = updated/read value, x10 = fetch result, x11 = status/XOR.
    template<class Recorder>
    __device__ void assemble(Recorder& a) const {
        unsigned field=(width==8 ? 3u : width==4 ? 2u : width==2 ? 1u : 0u)<<30;
        unsigned wide=width==8 ? 0x80000000u : 0;
        bool cas=op==Cas;
        if (prefetch) a.a64_system(0xf9800071); // prfm pstl1strm,[x3]
        a.a64_system(field | 0x085f7c60 | (acquire ? 0x8000 : 0) | (cas ? 9 : 10));
        if (cas) {
            a.a64_system(wide | 0x4a0a012b); // eor w11,w9,w10
            a.a64_system(wide | (fence ? 0x3500008b : 0x3500006b)); // cbnz w11,2f
        } else {
            const unsigned alu[]={0,0x0b080149,0x4b080149,0x0a080149,0x2a080149,0x4a080149,0x0a280149};
            a.a64_system(wide | alu[op]); // w9 = w10 op w8
        }
        a.a64_system(field | 0x080b7c60 | (release ? 0x8000 : 0) | (cas ? 8 : 9));
        a.a64_system(cas ? 0x35ffff8b : 0x35ffffab); // cbnz w11,1b
        if (fence) a.a64_system(0xd5033bbf); // dmb ish
        a.a64_system(0xaa0903e8); // 2: mov x8,x9
    }
};
