#pragma once
// Included after the common AArch64 assembly parser. Keep register
// arrangements explicit: a scalar D register is distinct from Vn.1D.
namespace a64_text_asm {
struct VectorReg {
    unsigned id, size, lanes;
    bool scalar;

    __device__ unsigned bytes() const { return lanes<<size; }
    __device__ unsigned q() const { return bytes()==16 ? 1u<<30 : 0; }
    __device__ bool same(VectorReg r) const {
        return scalar==r.scalar && size==r.size && lanes==r.lanes;
    }
    __device__ static bool decimal(const char*& p, const char* end, unsigned& v) {
        const char* start=p;
        v=0;
        while (p<end && is_digit_ch(*p)) {
            if (p!=start && *start=='0') return false;
            v=10*v+(*p++-'0');
            if (v>31) return false;
        }
        return p!=start;
    }
    __device__ bool parse(Parser& parser) {
        Token t=parser.token();
        const char* p=t.s, *end=t.s+t.n;
        while (p<end && *p!='.') ++p;
        char kind=parser.vector_class({t.s,unsigned(p-t.s)},id);
        if (!kind) return false;
        scalar=kind!='v';
        if (scalar) {
            size=kind=='q' ? 4 : kind=='s' ? 2 : 3;
            lanes=1;
            return p==end;
        }
        if (p==end || *p++!='.' || p==end) return false;
        lanes=0; // A lane operand has a suffix and a separate [index].
        if (is_digit_ch(*p) && (!decimal(p,end,lanes) || !lanes)) return false;
        if (end-p!=1) return false;
        size=*p=='b' ? 0 : *p=='h' ? 1 : *p=='s' ? 2 : *p=='d' ? 3 : 4;
        if (size==4) return *p=='q' && lanes==1;
        return !lanes || bytes()==8 || bytes()==16;
    }
    __device__ bool lane(Cursor& c, unsigned& imm5) const {
        unsigned index;
        if (scalar || lanes || !c.take('[') || !c.integer(index) ||
            index>=(16u>>size) || !c.take(']')) return false;
        imm5=(2*index+1)<<size;
        return true;
    }
};

__device__ __noinline__ bool Parser::vector_instruction(Token op) {
    VectorReg d,n,m;
    Reg r;
    unsigned imm;
    bool replicate=op.is("ld1r") || op.is("ld2r") || op.is("ld3r") || op.is("ld4r");
    if (op.is("ld1") || op.is("st1") || replicate) {
        if (!take('{') || !d.parse(*this) || d.scalar || !d.lanes || d.size==4) return false;
        unsigned count=1;
        if (take('-')) {
            if (!n.parse(*this) || !n.same(d)) return false;
            count=((n.id-d.id)&31)+1;
            if (count<2 || count>4) return false;
        } else while (take(',')) {
            if (count==4 || !n.parse(*this) || !n.same(d) || n.id!=((d.id+count)&31))
                return false;
            ++count;
        }
        if (!take('}') || !take(',') || !take('[') || !reg(r,64,true) ||
            r.zero() || !take(']')) return false;
        if (replicate && count!=unsigned(op.s[2]-'0')) return false;
        unsigned form=replicate ? (count>=3 ? 14 : 12) : count==1 ? 7 : count==2 ? 10 : count==3 ? 6 : 2;
        unsigned code=(replicate ? 0x0d400000 : 0x0c000000)|d.q()|(unsigned(op.is("ld1"))<<22)|
                      (form<<12)|(d.size<<10)|(r.id<<5)|d.id;
        if (replicate && !(count&1)) code|=1<<21;
        if (take(',')) {
            Reg post;
            unsigned index=31;
            if (starts_immediate()) {
                if (!immediate(imm,true) || imm!=count*(replicate ? 1u<<d.size : d.bytes())) return false;
            } else {
                if (!reg(post,64)) return false;
                index=post.id;
            }
            code|=0x00800000|(index<<16);
        }
        return a.emit(code);
    }
    const char* start=p;
    if (op.is("sminv")) {
        Token dst=token();
        if (dst.n<2) return false;
        unsigned size=*dst.s=='b' ? 0 : *dst.s=='h' ? 1 : *dst.s=='s' ? 2 : 3;
        const char* digits=dst.s+1;
        if (size==3 || !VectorReg::decimal(digits,dst.s+dst.n,imm) || digits!=dst.s+dst.n ||
            !take(',') || !n.parse(*this) || n.scalar || n.size!=size || n.lanes<4) return false;
        return a.emit(0x0e31a800|n.q()|(size<<22)|(n.id<<5)|imm);
    }
    bool smov=op.is("smov");
    if ((smov || op.is("umov") || op.is("mov")) && reg(r)) {
        if (!take(',') || !n.parse(*this) || !n.lane(*this,imm) ||
            (op.is("mov") && n.size<2) ||
            (smov ? (8u<<n.size)>=r.bits : r.bits!=(n.size==3 ? 64u : 32u))) return false;
        return a.emit((smov ? 0x0e002c00 : 0x0e003c00)|(r.bits==64 ? 1<<30 : 0)|
                      (imm<<16)|(n.id<<5)|r.id);
    }
    p=start;
    if (!d.parse(*this)) return false;
    if (!d.lanes) {
        if ((!op.is("ins") && !op.is("mov")) || !d.lane(*this,imm) || !take(',')) return false;
        const char* start=p;
        if (reg(r,d.size==3 ? 64 : 32)) return a.emit(0x4e001c00|(imm<<16)|(r.id<<5)|d.id);
        p=start;
        unsigned src;
        return n.parse(*this) && n.size==d.size && n.lane(*this,src) &&
               a.emit(0x6e000400|(imm<<16)|((src-(1u<<d.size))<<10)|(n.id<<5)|d.id);
    }
    if (!take(',')) return false;
    if (d.scalar && (op.is("ldp") || op.is("stp"))) {
        bool load=op.is("ldp");
        if (!n.parse(*this) || !n.same(d) || (load && n.id==d.id) || !take(',') ||
            !take('[') || !reg(r,64,true) || r.zero()) return false;
        int offset=0, scale=int(d.bytes());
        bool inner=take(',');
        if ((inner && !memory_offset(offset)) || !take(']')) return false;
        unsigned form=0x2d000000;
        if (take('!')) form=0x2d800000;
        else if (!inner && take(',')) {
            if (!memory_offset(offset)) return false;
            form=0x2c800000;
        }
        if (offset%scale || offset/scale < -64 || offset/scale>63) return false;
        return a.emit(form|((d.size-2)<<30)|(unsigned(load)<<22)|
                      ((unsigned(offset/scale)&127)<<15)|(n.id<<10)|(r.id<<5)|d.id);
    }
    if (d.scalar && (op.is("ldr") || op.is("str"))) {
        if (!take('['))
            return op.is("ldr") && branch(0x1c000000|((d.size-2)<<30)|d.id,19);
        if (!reg(r,64,true) || r.zero()) return false;
        unsigned code=d.size==4 ? 0x3d800000 : d.size==3 ? 0xfd000000 : 0xbd000000;
        code|=(unsigned(op.is("ldr"))<<22)|(r.id<<5)|d.id;
        int offset=0;
        bool inner=take(',');
        if (inner) {
            if (take(':'))
                return word("lo12") && take(':') &&
                       relocated(code,d.size==4 ? 299 : d.size==3 ? 286 : 285) && take(']');
            if (!memory_offset(offset)) return false;
        }
        if (!take(']')) return false;
        unsigned mode=0;
        if (take('!')) mode=3;
        else if (!inner && take(',')) {
            if (!memory_offset(offset)) return false;
            mode=1;
        }
        if (mode || offset<0 || unsigned(offset)%d.bytes())
            return offset>=-256 && offset<256 &&
                   a.emit((code&~(1u<<24))|((unsigned(offset)&511)<<12)|(mode<<10));
        return (offset>>d.size)<4096 && a.emit(code|((unsigned(offset)>>d.size)<<10));
    }
    if (op.is("mov") && d.scalar && d.size<=3)
        return n.parse(*this) && n.size==d.size && n.lane(*this,imm) &&
               a.emit(0x5e000400|(imm<<16)|(n.id<<5)|d.id);
    if (op.is("fmov") && d.scalar && (d.size==2 || d.size==3))
        return reg(r,d.size==3 ? 64 : 32) &&
               a.emit((d.size==3 ? 0x9e670000 : 0x1e270000)|(r.id<<5)|d.id);
    if (a.crypto && (op.is("pmull") || op.is("pmull2")) && !d.scalar && d.size==4) {
        unsigned lanes=op.is("pmull") ? 1 : 2;
        if (!n.parse(*this) || n.scalar || n.size!=3 || n.lanes!=lanes ||
            !take(',') || !m.parse(*this) || !m.same(n)) return false;
        return a.emit(0x0ee0e000|n.q()|(m.id<<16)|(n.id<<5)|d.id);
    }
    bool sha256=a.sha2 && (op.is("sha256h") || op.is("sha256h2"));
    bool sha512=a.sha3 && (op.is("sha512h") || op.is("sha512h2"));
    if (sha256 || sha512) {
        if (!d.scalar || d.size!=4 || !n.parse(*this) || !n.same(d) || !take(',') ||
            !m.parse(*this) || m.scalar || m.bytes()!=16 || m.size!=(sha256 ? 2u : 3u)) return false;
        unsigned base=sha256 ? (op.is("sha256h") ? 0x5e004000 : 0x5e005000) :
                               (op.is("sha512h") ? 0xce608000 : 0xce608400);
        return a.emit(base|(m.id<<16)|(n.id<<5)|d.id);
    }
    if (a.sha2 && d.scalar && op.is("sha1h"))
        return d.size==2 && n.parse(*this) && d.same(n) && a.emit(0x5e280800|(n.id<<5)|d.id);
    if (a.sha2 && d.scalar && (op.is("sha1c") || op.is("sha1p") || op.is("sha1m"))) {
        if (d.size!=4 || !n.parse(*this) || !n.scalar || n.size!=2 || !take(',') ||
            !m.parse(*this) || m.size!=2 || m.lanes!=4) return false;
        unsigned kind=op.is("sha1c") ? 0 : op.is("sha1p") ? 1 : 2;
        return a.emit(0x5e000000|(kind<<12)|(m.id<<16)|(n.id<<5)|d.id);
    }
    if (d.scalar || d.lanes==1) {
        if (!d.scalar || d.size!=3 || (!op.is("add") && !op.is("sub")) || !n.parse(*this) ||
            !n.same(d) || !take(',') || !m.parse(*this) || !m.same(d)) return false;
        return a.emit((op.is("add") ? 0x5ee08400 : 0x7ee08400)|(m.id<<16)|(n.id<<5)|d.id);
    }
    // Modified immediates use even cmode values for MOVI, odd ones for ORR.
    bool or_imm=op.is("orr") && (d.size==1 || d.size==2);
    if (op.is("movi") || or_imm) {
        if (d.size==3) {
            uint64_t mask;
            if (!mask_value(mask,64)) return false;
            imm=0;
            for (unsigned i=0; i<8; ++i) {
                unsigned byte=(mask>>(8*i))&255;
                if (byte!=0 && byte!=255) return false;
                if (byte) imm|=1u<<i;
            }
            return a.emit(0x6f00e400|((imm>>5)<<16)|((imm&31)<<5)|d.id);
        }
        if (!immediate(imm,true) || imm>255) return false;
        unsigned cmode=d.size==0 ? 14 : d.size==1 ? 8 : 0;
        if (take(',')) {
            unsigned shift;
            if (!d.size || !word("lsl") || !immediate(shift,true) ||
                (shift&7) || shift>=(8u<<d.size)) return false;
            cmode+=shift>>2;
        }
        if (or_imm) ++cmode;
        return a.emit(0x0f000400|d.q()|((imm>>5)<<16)|(cmode<<12)|((imm&31)<<5)|d.id);
    }
    if (op.is("dup"))
        return reg(r,d.size==3 ? 64 : 32) &&
               a.emit(0x0e000c00|d.q()|(1u<<(16+d.size))|(r.id<<5)|d.id);
    if (op.is("tbl") || op.is("tbx")) {
        if (d.size || !take('{') || !n.parse(*this) || n.lanes!=16) return false;
        unsigned extra=0;
        if (take('-')) {
            if (!m.parse(*this) || !m.same(n)) return false;
            extra=(m.id-n.id)&31;
            if (!extra || extra>3) return false;
        } else while (take(',')) {
            if (++extra>3 || !m.parse(*this) || !m.same(n) || m.id!=((n.id+extra)&31)) return false;
        }
        if (!take('}') || !take(',') || !m.parse(*this) || !m.same(d)) return false;
        return a.emit(0x0e000000|d.q()|(m.id<<16)|(extra<<13)|(unsigned(op.is("tbx"))<<12)|(n.id<<5)|d.id);
    }
    if (op.is("pmull") || op.is("pmull2")) {
        unsigned lanes=op.is("pmull") ? 8 : 16;
        if (d.size!=1 || d.lanes!=8 || !n.parse(*this) || n.size || n.lanes!=lanes ||
            !take(',') || !m.parse(*this) || !m.same(n)) return false;
        return a.emit(0x0e20e000|n.q()|(m.id<<16)|(n.id<<5)|d.id);
    }
    if (!n.parse(*this) || !n.same(d)) return false;
    unsigned bits=d.q()|(n.id<<5)|d.id;
    if (a.sha2 && op.is("sha256su0"))
        return d.size==2 && d.lanes==4 && a.emit(0x5e282800|bits);
    if (a.sha3 && op.is("sha512su0"))
        return d.size==3 && d.lanes==2 && a.emit(0xcec08000|bits);
    if (a.sha2 && op.is("sha1su1"))
        return d.size==2 && d.lanes==4 && a.emit(0x1e281800|bits);
    if (op.is("mvn") || op.is("not")) return !d.size && a.emit(0x2e205800|bits);
    if (op.is("mov")) return !d.size && a.emit(0x0ea01c00|bits|(n.id<<16));
    if (op.is("rev32") || op.is("rev64"))
        return d.size<(op.is("rev32") ? 2u : 3u) &&
               a.emit((op.is("rev32") ? 0x2e200800 : 0x0e200800)|bits|(d.size<<22));
    if (a.crypto && d.lanes==16) {
        unsigned kind=op.is("aese") ? 4 : op.is("aesd") ? 5 : op.is("aesmc") ? 6 :
                      op.is("aesimc") ? 7 : 0;
        if (kind) return a.emit(0x0e280800|bits|(kind<<12));
    }
    if (!take(',')) return false;
    if (op.is("shl") || op.is("sli") || op.is("sri") || op.is("ushr") || op.is("sshr")) {
        unsigned width=8u<<d.size;
        bool left=op.is("shl") || op.is("sli");
        if (!immediate(imm,true) || (left ? imm>=width : !imm || imm>width)) return false;
        unsigned code=op.is("shl") ? 0x0f005400 : op.is("sli") ? 0x2f005400 :
                      op.is("sri") ? 0x2f004400 : op.is("sshr") ? 0x0f000400 : 0x2f000400;
        return a.emit(code|bits|((left ? width+imm : 2*width-imm)<<16));
    }
    if (!m.parse(*this) || !m.same(d)) return false;
    bits|=m.id<<16;
    if (a.sha2 && op.is("sha256su1"))
        return d.size==2 && d.lanes==4 && a.emit(0x5e006000|bits);
    if (a.sha3 && op.is("sha512su1"))
        return d.size==3 && d.lanes==2 && a.emit(0xce608800|bits);
    if (a.sha2 && op.is("sha1su0"))
        return d.size==2 && d.lanes==4 && a.emit(0x1e003000|bits);
    if (op.is("ext"))
        return !d.size && take(',') && immediate(imm,true) && imm<d.lanes &&
               a.emit(0x2e000000|bits|(imm<<11));
    if (op.is("eor")) return !d.size && a.emit(0x2e201c00|bits);
    if (op.is("and")) return !d.size && a.emit(0x0e201c00|bits);
    if (op.is("orr")) return !d.size && a.emit(0x0ea01c00|bits);
    if (op.is("pmul")) return !d.size && a.emit(0x2e209c00|bits);
    if (op.is("bsl")) return !d.size && a.emit(0x2e601c00|bits);
    if (op.is("bit")) return !d.size && a.emit(0x2ea01c00|bits);
    if (op.is("bif")) return !d.size && a.emit(0x2ee01c00|bits);
    bits|=d.size<<22;
    if (op.is("cmtst")) return a.emit(0x0e208c00|bits);
    if (op.is("cmeq")) return a.emit(0x2e208c00|bits);
    if (op.is("add") || op.is("sub"))
        return a.emit((op.is("add") ? 0x0e208400 : 0x2e208400)|bits);
    unsigned permute=op.is("uzp1") ? 1 : op.is("trn1") ? 2 : op.is("zip1") ? 3 :
                     op.is("uzp2") ? 5 : op.is("trn2") ? 6 : op.is("zip2") ? 7 : 0;
    return permute && a.emit(0x0e000800|bits|(permute<<12));
}
} // namespace a64_text_asm
