#pragma once
#include "gpu_elf_format.cuh"

// Bounded, single-section AArch64 instruction assembler. All scratch storage
// lives in the zeroed device allocation, including the two-pass fixup table.
namespace a64_text_asm {
constexpr unsigned max_words=4096, max_symbols=256, max_fixups=512, max_macros=128;
constexpr unsigned capacity=128*1024;

struct Token {
    const char* s;
    unsigned n;
    __device__ bool is(const char* v) const { return dev_streq_cstr(s,n,v); }
    __device__ bool local() const { return n>=2 && s[0]=='.' && s[1]=='L'; }
    __device__ bool numeric() const { return n && is_digit_ch(s[0]); }
};

struct Cursor {
    const char *p, *end;
    __device__ void spaces() {
        while (p<end && (*p==' ' || *p=='\t' || *p=='\r')) ++p;
    }
    __device__ bool done() { spaces(); return p==end; }
    __device__ bool take(char ch) {
        spaces();
        if (p==end || *p!=ch) return false;
        ++p;
        return true;
    }
    __device__ Token token() {
        spaces();
        const char* start=p;
        while (p<end && (is_ident_cont_ch(*p) || *p=='.')) ++p;
        return {start,unsigned(p-start)};
    }
    __device__ bool word(const char* v) {
        const char* save=p;
        if (token().is(v)) return true;
        p=save;
        return false;
    }
    __device__ Cursor next(unsigned& line) {
        const char* start=p;
        while (p<end && *p!='\n' && *p!=';') ++p;
        Cursor stmt{start,p};
        if (p<end && *p++=='\n') ++line;
        return stmt;
    }
    __device__ bool integer(unsigned& v) {
        spaces();
        if (p==end || !is_digit_ch(*p)) return false;
        unsigned base=10;
        if (*p=='0' && p+1<end) {
            if (is_digit_ch(p[1])) return false;
            if (p[1]=='x' || p[1]=='X') { p+=2; base=16; }
        }
        const char* start=p;
        v=0;
        while (p<end && is_xdigit_ch(*p)) {
            unsigned d=is_digit_ch(*p) ? *p-'0' : (*p|32)-'a'+10;
            if (d>=base || v>(~0u-d)/base) return false;
            v=v*base+d;
            ++p;
        }
        return start!=p;
    }
};

struct Reg {
    unsigned id, bits;
    bool sp;
    __device__ bool zero() const { return id==31 && !sp; }
    __device__ unsigned sf() const { return bits==64 ? 0x80000000u : 0; }
};

struct Symbol {
    char name[128];
    unsigned value, size, index;
    bool global, declared, defined, function, constant, sized;
};
struct Fixup {
    unsigned pc, target, width, line;
};
struct Macro { Token name; Cursor params, body; };
struct Plan {
    unsigned code[max_words], count, alignment, nsym, nfix, nrel, nmacro, nalias, line;
    Symbol symbols[max_symbols];
    Fixup fix[max_fixups];
    Macro macros[max_macros];
    struct Alias { char name[64]; Reg reg; } aliases[64];
    char expanded[512];
    bool crc;
    a64_layout::NameTable<max_symbols+5> names;

    __device__ bool emit(unsigned op) {
        if (count==max_words) return false;
        code[count++]=op;
        return true;
    }
    // Numeric labels may repeat. Forward references share the next definition.
    __device__ Symbol* symbol(Token name, bool create, bool backward=false) {
        if (!name.n || name.n>=sizeof(symbols[0].name) ||
            (name.s[0]=='.' && !name.local()) || name.s[0]=='$') return nullptr;
        for (unsigned i=nsym; i; --i) {
            Symbol& s=symbols[i-1];
            if (name.numeric() && s.defined!=backward) continue;
            if (name.is(s.name)) return &s;
        }
        if (!create || nsym==max_symbols) return nullptr;
        Symbol& s=symbols[nsym++];
        for (unsigned i=0; i<name.n; ++i) s.name[i]=name.s[i];
        return &s;
    }
    __device__ bool resolve() {
        for (unsigned i=0; i<nfix; ++i) {
            auto& f=fix[i];
            auto& s=symbols[f.target];
            line=f.line;
            if (s.constant) return false;
            if (s.global) {
                if (f.width!=26) return false;
                ++nrel;
            } else {
                int delta=int(s.value/4)-int(f.pc);
                int limit=1<<(f.width-1);
                if (!s.defined || delta < -limit || delta>=limit) return false;
                code[f.pc]|=(unsigned(delta)&((1u<<f.width)-1))<<(f.width==26 ? 0 : 5);
            }
        }
        return count!=0;
    }
};

__device__ inline bool builtin_reg(Token t, Reg& r) {
    if (t.is("sp") || t.is("wsp")) { r={31,t.n==2 ? 64u : 32u,true}; return true; }
    if (t.is("lr")) { r={30,64,false}; return true; }
    if (t.n<2 || t.n>3 || (t.s[0]!='x' && t.s[0]!='w')) return false;
    r={31,t.s[0]=='x' ? 64u : 32u,false};
    if (t.is("xzr") || t.is("wzr")) return true;
    Cursor c{t.s+1,t.s+t.n};
    return c.integer(r.id) && c.done() && r.id<31;
}

__device__ inline int condition(Token t) {
    const char* names="eq ne cs cc mi pl vs vc hi ls ge lt gt le al nv";
    if (t.is("hs")) return 2;
    if (t.is("lo")) return 3;
    if (t.n==2)
        for (int i=0; i<16; ++i)
            if (t.s[0]==names[3*i] && t.s[1]==names[3*i+1]) return i;
    return -1;
}

struct Parser : Cursor {
    Plan& a;
    __device__ bool reg(Reg& r, unsigned width=0, bool sp=false) {
        Token t=token();
        bool ok=builtin_reg(t,r);
        for (unsigned i=0; !ok && i<a.nalias; ++i)
            if (t.is(a.aliases[i].name)) { r=a.aliases[i].reg; ok=true; }
        return ok && (sp || !r.sp) && (!width || r.bits==width);
    }
    __device__ bool immediate(unsigned& v) {
        if (!take('#')) return false;
        if (take('(')) {
            unsigned shift;
            if (!integer(v) || !take('<') || !take('<') || !integer(shift) ||
                !take(')') || shift>=32 || v>(~0u>>shift)) return false;
            v<<=shift;
            return true;
        }
        if (p<end && *p=='.') {
            auto* s=a.symbol(token(),false);
            if (!s || !s->constant) return false;
            v=s->value;
            return true;
        }
        return integer(v);
    }
    __device__ bool branch(unsigned op, unsigned width) {
        Token target=token();
        bool back=false;
        if (target.numeric()) {
            char direction=target.s[--target.n];
            if (direction!='b' && direction!='f') return false;
            back=direction=='b';
            if (!target.n || (target.n>1 && target.s[0]=='0')) return false;
            for (unsigned i=0; i<target.n; ++i) if (!is_digit_ch(target.s[i])) return false;
        }
        auto* s=a.symbol(target,!back,back);
        if (!s || a.nfix==max_fixups) return false;
        if (!target.local() && !target.numeric()) s->global=true;
        a.fix[a.nfix++]={a.count,unsigned(s-a.symbols),width,a.line};
        return a.emit(op);
    }
    __device__ bool memory(Token op) {
        bool load=op.s[0]=='l', pair=op.is("ldp") || op.is("stp");
        bool byte=op.is("ldrb") || op.is("strb"), half=op.is("ldrh") || op.is("strh");
        Reg t,u{},base;
        if (!reg(t,(byte || half) ? 32 : 0) || !take(',')) return false;
        if (pair && (!reg(u,t.bits) || !take(',') || (load && u.id==t.id))) return false;
        if (!take('[') || !reg(base,64,true) || base.zero()) return false;
        bool inside=take(','), post=false, pre=false;
        if (!inside) {
            if (!take(']')) return false;
            post=take(',');
        }
        int offset=0;
        if (inside || post) {
            if (!take('#')) return false;
            bool negative=take('-');
            unsigned n;
            if (!integer(n) || n>32760) return false;
            offset=negative ? -int(n) : int(n);
        }
        if (inside) {
            if (!take(']')) return false;
            pre=take('!');
        }
        if ((pre || post) && !base.sp && (base.id==t.id || (pair && base.id==u.id))) return false;
        unsigned bits=(unsigned(load)<<22)|(base.id<<5)|t.id;
        if (pair) {
            int scale=t.bits/8;
            if (offset%scale || offset/scale < -64 || offset/scale>63) return false;
            return a.emit(0x28000000|t.sf()|bits|((pre ? 3u : post ? 1u : 2u)<<23)|
                          ((unsigned(offset/scale)&127)<<15)|(u.id<<10));
        }
        unsigned size=byte ? 0 : half ? 1 : t.bits==32 ? 2 : 3;
        bits|=0x38000000|(size<<30);
        if (!pre && !post && offset>=0 && !(offset&((1<<size)-1)) && (offset>>size)<4096)
            return a.emit(bits|0x01000000|(unsigned(offset>>size)<<10));
        if (offset < -256 || offset>255) return false;
        return a.emit(bits|((unsigned(offset)&511)<<12)|(pre ? 0xc00 : post ? 0x400 : 0));
    }
    __device__ bool arithmetic(Token op) {
        bool cmp=op.is("cmp"), sub=cmp || op.is("sub") || op.is("subs");
        bool flags=cmp || op.is("subs") || op.is("adds");
        Reg d{},n,m;
        if (!cmp && (!reg(d,0,true) || !take(','))) return false;
        if (!reg(n,d.bits,true) || !take(',')) return false;
        if (cmp) d={31,n.bits,false};
        unsigned bits=d.sf()|(unsigned(sub)<<30)|(unsigned(flags)<<29)|(n.id<<5)|d.id;
        spaces();
        if (p<end && *p=='#') {
            unsigned imm;
            if (n.zero() || (flags ? d.sp : d.zero()) || !immediate(imm) || imm>=4096) return false;
            return a.emit(bits|0x11000000|(imm<<10));
        }
        if (n.sp || d.sp || !reg(m,d.bits)) return false;
        if (take(',')) {
            Token shift=token();
            unsigned amount;
            if (!immediate(amount) || amount>=d.bits) return false;
            if (shift.is("lsr")) bits|=1<<22;
            else if (shift.is("asr")) bits|=2<<22;
            else if (!shift.is("lsl")) return false;
            bits|=amount<<10;
        }
        return a.emit(bits|0x0b000000|(m.id<<16));
    }
    __device__ bool logical(Token op) {
        bool test=op.is("tst");
        Reg d{},n,m;
        if (!test && (!reg(d) || !take(','))) return false;
        if (!reg(n,d.bits) || !take(',')) return false;
        if (test) d={31,n.bits,false};
        unsigned opc=op.is("and") ? 0 : op.is("orr") ? 1 : op.is("eor") ? 2 : 3;
        unsigned bits=d.sf()|(opc<<29)|(n.id<<5)|d.id;
        spaces();
        if (p<end && *p=='#') {
            // One contiguous run of ones, without repetition or wraparound.
            unsigned v;
            if (!immediate(v) || !v || (d.bits==32 && v==~0u) || (opc!=3 && d.zero())) return false;
            unsigned start=0,len=0;
            while (!(v&1)) { ++start; v>>=1; }
            while (v&1) { ++len; v>>=1; }
            if (v) return false;
            return a.emit(bits|0x12000000|(d.bits==64 ? 1<<22 : 0)|
                          (((d.bits-start)%d.bits)<<16)|((len-1)<<10));
        }
        return reg(m,d.bits) && a.emit(bits|0x0a000000|(m.id<<16));
    }
    __device__ bool instruction(Token op) {
        Reg d,n,m;
        unsigned imm;
        if (op.is("nop")) return a.emit(0xd503201f);
        if (op.is("isb")) return a.emit(0xd5033fdf);
        if (op.is("dsb")) return word("sy") && a.emit(0xd5033f9f);
        if (op.is("hint")) return immediate(imm) && imm<128 && a.emit(0xd503201f|(imm<<5));
        if (op.is("bti")) {
            if (done()) return a.emit(0xd503241f);
            if (word("c")) return a.emit(0xd503245f);
            if (word("j")) return a.emit(0xd503249f);
            return word("jc") && a.emit(0xd50324df);
        }
        if (op.is("ret") && done()) return a.emit(0xd65f03c0);
        if (op.is("ret") || op.is("br") || op.is("blr")) {
            unsigned bits=op.is("ret") ? 0xd65f0000 : op.is("br") ? 0xd61f0000 : 0xd63f0000;
            return reg(n,64) && a.emit(bits|(n.id<<5));
        }
        if (op.is("b") || op.is("bl")) return branch(op.n==1 ? 0x14000000 : 0x94000000,26);
        if (op.n==4 && op.s[0]=='b' && op.s[1]=='.') {
            int cond=condition({op.s+2,2});
            return cond>=0 && branch(0x54000000|cond,19);
        }
        if (op.is("cbz") || op.is("cbnz"))
            return reg(d) && take(',') && branch(d.sf()|0x34000000|(op.n==4 ? 1<<24 : 0)|d.id,19);
        if (op.is("tbz") || op.is("tbnz"))
            return reg(d) && take(',') && immediate(imm) && imm<d.bits && take(',') &&
                   branch(0x36000000|(op.n==4 ? 1<<24 : 0)|((imm&32)<<26)|((imm&31)<<19)|d.id,14);
        if (op.is("ldr") || op.is("str") || op.is("ldp") || op.is("stp") ||
            op.is("ldrb") || op.is("strb") || op.is("ldrh") || op.is("strh")) return memory(op);
        if (op.is("add") || op.is("sub") || op.is("adds") || op.is("subs") || op.is("cmp"))
            return arithmetic(op);
        if (op.is("and") || op.is("orr") || op.is("eor") || op.is("ands") || op.is("tst"))
            return logical(op);
        if (op.is("mov")) {
            if (!reg(d,0,true) || !take(',')) return false;
            spaces();
            if (p<end && *p=='#') {
                if (d.sp || !immediate(imm)) return false;
                unsigned shift=0;
                if (imm>65535) {
                    if (imm&65535) return false;
                    imm>>=16;
                    shift=1<<21;
                }
                return a.emit(d.sf()|0x52800000|shift|(imm<<5)|d.id);
            }
            if (!reg(n,d.bits,true)) return false;
            if (d.sp || n.sp)
                return !n.zero() && !d.zero() && a.emit(d.sf()|0x11000000|(n.id<<5)|d.id);
            return a.emit(d.sf()|0x2a0003e0|(n.id<<16)|d.id);
        }
        if (a.crc && (op.n==6 || op.n==7) && dev_streq_cstr(op.s,5,"crc32")) {
            bool castagnoli=op.n==7;
            if (castagnoli && op.s[5]!='c') return false;
            char suffix=op.s[op.n-1];
            unsigned size=suffix=='b' ? 0 : suffix=='h' ? 1 : suffix=='w' ? 2 : 3;
            return (size!=3 || suffix=='x') && reg(d,32) && take(',') && reg(n,32) &&
                   take(',') && reg(m,size==3 ? 64 : 32) &&
                   a.emit(m.sf()|0x1ac04000|(unsigned(castagnoli)<<12)|(size<<10)|
                          (m.id<<16)|(n.id<<5)|d.id);
        }
        if (!reg(d) || !take(',') || !reg(n,d.bits)) return false;
        unsigned bits=d.sf()|(n.id<<5)|d.id;
        if (op.is("neg")) return a.emit(d.sf()|0x4b0003e0|(n.id<<16)|d.id);
        if (op.is("rbit")) return a.emit(bits|0x5ac00000);
        if (op.is("rev")) return a.emit(bits|(d.bits==64 ? 0x5ac00c00 : 0x5ac00800));
        if (op.is("clz")) return a.emit(bits|0x5ac01000);
        if (!take(',')) return false;
        if (op.is("bfi") || op.is("ubfx")) {
            unsigned width;
            if (!immediate(imm) || imm>=d.bits || !take(',') || !immediate(width) ||
                !width || width>d.bits-imm) return false;
            bits|=d.bits==64 ? 1<<22 : 0;
            if (op.is("bfi"))
                return a.emit(bits|0x33000000|(((d.bits-imm)%d.bits)<<16)|((width-1)<<10));
            return a.emit(bits|0x53000000|(imm<<16)|((imm+width-1)<<10));
        }
        if (op.is("lsl") || op.is("lsr") || op.is("asr")) {
            spaces();
            if (p<end && *p=='#') {
                if (!immediate(imm) || imm>=d.bits) return false;
                bits|=(d.bits==64 ? 1<<22 : 0)|(op.is("asr") ? 0x13000000 : 0x53000000);
                unsigned r=op.is("lsl") ? (d.bits-imm)%d.bits : imm;
                unsigned hi=op.is("lsl") ? d.bits-1-imm : d.bits-1;
                return a.emit(bits|(r<<16)|(hi<<10));
            }
            unsigned type=op.is("lsl") ? 0 : op.is("lsr") ? 1 : 2;
            return reg(m,d.bits) && a.emit(bits|0x1ac02000|(type<<10)|(m.id<<16));
        }
        if (op.is("ccmp")) {
            if (!immediate(imm) || imm>15 || !take(',')) return false;
            int cond=condition(token());
            return cond>=0 && a.emit(d.sf()|0x7a400000|(n.id<<16)|(cond<<12)|(d.id<<5)|imm);
        }
        if (!reg(m,d.bits)) return false;
        if (op.is("mul")) return a.emit(bits|0x1b007c00|(m.id<<16));
        if (!op.is("csel") || !take(',')) return false;
        int cond=condition(token());
        return cond>=0 && a.emit(bits|0x1a800000|(m.id<<16)|(cond<<12));
    }

    __device__ bool label(Token name) {
        if (name.numeric()) {
            if (name.n>1 && name.s[0]=='0') return false;
            for (unsigned i=0; i<name.n; ++i) if (!is_digit_ch(name.s[i])) return false;
        }
        auto* s=a.symbol(name,name.local() || name.numeric());
        if (!s || s->defined || (!s->declared && !name.local() && !name.numeric())) return false;
        s->value=4*a.count;
        s->defined=true;
        return true;
    }
    __device__ bool directive(Token op) {
        if (op.is(".text")) return true;
        if (op.is(".section")) {
            if (!word(".text")) return false;
            if (!take(',')) return true;
            spaces();
            if (end-p<4 || !dev_streq_cstr(p,4,"\"ax\"")) return false;
            p+=4;
            return !take(',') || (take('%') && word("progbits"));
        }
        if (op.is(".arch") || op.is(".cpu")) {
            if (op.is(".arch") ? !(word("armv8") && take('-') && word("a")) : !word("generic"))
                return false;
            a.crc=false;
            while (take('+')) {
                if (word("crc")) a.crc=true;
                else if (!word("crypto")) return false;
            }
            return true;
        }
        if (op.is(".balign") || op.is(".p2align") || op.is(".align")) {
            unsigned align;
            if (!integer(align)) return false;
            if (!op.is(".balign")) {
                if (align>12) return false;
                align=1u<<align;
            }
            if (!align || align>4096 || (align&(align-1))) return false;
            if (align>a.alignment) a.alignment=align;
            while ((4*a.count)&(align-1)) if (!a.emit(0xd503201f)) return false;
            return true;
        }
        Token name=token();
        if (name.numeric()) return false;
        if (op.is(".global") || op.is(".globl")) {
            auto* s=a.symbol(name,true);
            if (!s || name.local() || s->constant) return false;
            s->declared=s->global=true;
            return true;
        }
        if (op.is(".set") || op.is(".equ")) {
            auto* s=a.symbol(name,true);
            if (!name.local() || !s || !take(',')) return false;
            if (s->defined) {
                unsigned value;
                return s->constant && integer(value) && value==s->value;
            }
            if (word(".")) {
                if (!take('-')) return false;
                auto* start=a.symbol(token(),false);
                if (!start || !start->defined || start->constant) return false;
                s->value=4*a.count-start->value;
            } else if (!integer(s->value)) return false;
            s->constant=s->defined=true;
            return true;
        }
        auto* s=a.symbol(name,false);
        if (!s || !s->global) return false;
        if (op.is(".type")) {
            take(',');
            s->function=word("STT_FUNC") || (take('%') && word("function"));
            return s->function;
        }
        if (!op.is(".size") || !s->defined || s->sized || !take(',')) return false;
        s->sized=true;
        if (word(".")) {
            if (!take('-') || !token().is(s->name)) return false;
            s->size=4*a.count-s->value;
        } else {
            auto* size=a.symbol(token(),false);
            if (!size || !size->constant) return false;
            s->size=size->value;
        }
        return true;
    }
    __device__ Macro* lookup(Token name) {
        for (unsigned i=0; i<a.nmacro; ++i) {
            auto& m=a.macros[i];
            if (dev_streq(name.s,name.n,m.name.s,m.name.n)) return &m;
        }
        return nullptr;
    }
    __device__ bool simple(Token op) {
        if (!op.n || lookup(op)) return false;
        if (*op.s=='.') return directive(op);
        if (word(".req")) {
            Reg r,old;
            if (op.n>=sizeof(a.aliases[0].name) || op.numeric() || !reg(r) || a.nalias==64) return false;
            if (builtin_reg(op,old)) return old.id==r.id && old.bits==r.bits && old.sp==r.sp;
            for (unsigned i=0; i<a.nalias; ++i) if (op.is(a.aliases[i].name)) return false;
            auto& alias=a.aliases[a.nalias++];
            for (unsigned i=0; i<op.n; ++i) alias.name[i]=op.s[i];
            alias.reg=r;
            return true;
        }
        return instruction(op);
    }
    // One-level substitution. Expanded statements cannot create macros, nest
    // repetitions, or retain pointers into the shared expansion buffer.
    __device__ bool expand(Cursor body, Token param, Token arg) {
        unsigned ignored=0;
        while (body.p<body.end) {
            Cursor stmt=body.next(ignored);
            unsigned n=0;
            while (stmt.p<stmt.end) {
                if (*stmt.p=='\\') {
                    ++stmt.p;
                    if (!param.n || unsigned(stmt.end-stmt.p)<param.n ||
                        !dev_streq(stmt.p,param.n,param.s,param.n)) return false;
                    stmt.p+=param.n;
                    if (stmt.p<stmt.end && is_ident_cont_ch(*stmt.p)) return false;
                    if (arg.n>sizeof(a.expanded)-n) return false;
                    for (unsigned i=0; i<arg.n; ++i) a.expanded[n++]=arg.s[i];
                } else {
                    if (n==sizeof(a.expanded)) return false;
                    a.expanded[n++]=*stmt.p++;
                }
            }
            p=a.expanded;
            end=p+n;
            if (!done() && (!simple(token()) || !done())) return false;
        }
        return true;
    }
    __device__ bool block(Token op, Cursor& src, unsigned& line) {
        bool repeat=op.is(".irp");
        Token name=token();
        if (!name.n || name.numeric() || *name.s=='.') return false;
        Cursor args{p,end}, body{src.p,src.p};
        for (;;) {
            if (src.p==src.end) return false;
            body.end=src.p;
            Cursor stmt=src.next(line);
            if (stmt.word(repeat ? ".endr" : ".endm")) {
                if (!stmt.done()) return false;
                break;
            }
            if (stmt.word(".macro") || (repeat && stmt.word(".irp"))) return false;
        }
        if (!repeat) {
            if (a.nmacro==max_macros || lookup(name)) return false;
            a.macros[a.nmacro++]={name,args,body};
            return true;
        }
        unsigned count=0;
        do {
            if (!args.take(',') || ++count>64) return false;
            Token arg=args.token();
            if (!arg.n || !expand(body,name,arg)) return false;
        } while (!args.done());
        return true;
    }
    __device__ bool parse(Cursor src) {
        unsigned line=1;
        a.alignment=4;
        while (src.p<src.end) {
            a.line=line;
            static_cast<Cursor&>(*this)=src.next(line);
            if (done()) continue;
            Token op=token();
            if (take(':')) {
                if (!label(op)) return false;
                if (done()) continue;
                op=token();
            }
            if (op.is(".macro") || op.is(".irp")) {
                if (!block(op,src,line)) return false;
            } else if (auto* macro=lookup(op)) {
                Cursor params=macro->params;
                params.take(',');
                Token param=params.token(), arg=token();
                if (!params.done() || !done() || bool(param.n)!=bool(arg.n) ||
                    !expand(macro->body,param,arg)) return false;
            } else if (!simple(op) || !done()) return false;
        }
        return a.resolve();
    }
};

// LLVM's AArch64 ET_REL layout. .L and numeric labels have already been
// resolved. Global B/BL targets retain JUMP26/CALL26 relocations.
__device__ inline unsigned layout(Plan& a, uint8_t* dst, unsigned cap) {
    auto& names=a.names;
    unsigned str=names.add(".strtab"), text=names.add(".text"), sym=names.add(".symtab");
    unsigned mapping=names.add("$x"), rela=a.nrel ? names.add(".rela.text") : 0;
    unsigned first_global=names.count, nsyms=2, symidx=a.nrel ? 4 : 3;
    for (unsigned i=0; i<a.nsym; ++i) {
        auto& s=a.symbols[i];
        if (!s.global) continue;
        s.index=nsyms++;
        names.add(s.name);
    }
    unsigned base=(64+a.alignment-1)&~(a.alignment-1);
    unsigned symoff=(base+a.count*4+7)&~7u, symsize=nsyms*sizeof(Elf64_Sym_Dev);
    unsigned reloff=symoff+symsize, relsize=a.nrel*sizeof(Elf64_Rela_Dev);
    unsigned stroff=reloff+relsize;
    if (stroff>=cap) return 0;
    unsigned len=names.write((char*)dst+stroff,cap-stroff,0,names.count,true);
    unsigned shoff=(stroff+len+7)&~7u, length=shoff+(symidx+1)*sizeof(Elf64_Shdr_Dev);
    if (!len || length>cap) return 0;
    auto* hdr=(Elf64_Ehdr_Dev*)dst;
    *hdr={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,uint16_t(symidx+1),1};
    auto* sec=(Elf64_Shdr_Dev*)(dst+shoff);
    sec[1]={names.offset[str],3,0,0,stroff,len,0,0,1,0};
    sec[2]={names.offset[text],1,6,0,base,4*a.count,0,0,a.alignment,0};
    if (a.nrel) sec[3]={names.offset[rela],4,0x40,0,reloff,relsize,symidx,2,8,sizeof(Elf64_Rela_Dev)};
    sec[symidx]={names.offset[sym],2,0,0,symoff,symsize,1,2,8,sizeof(Elf64_Sym_Dev)};
    auto* tab=(Elf64_Sym_Dev*)(dst+symoff);
    tab[1]={names.offset[mapping],0,0,2,0,0};
    for (unsigned i=0; i<a.nsym; ++i) {
        auto& s=a.symbols[i];
        if (s.global) tab[s.index]={names.offset[first_global+s.index-2],
            uint8_t(s.function ? 18 : 16),0,uint16_t(s.defined ? 2 : 0),s.value,s.size};
    }
    auto* rel=(Elf64_Rela_Dev*)(dst+reloff);
    for (unsigned i=0; i<a.nfix; ++i) {
        auto& f=a.fix[i];
        auto& s=a.symbols[f.target];
        if (!s.global) continue;
        unsigned type=a.code[f.pc]>>31 ? 283 : 282;
        *rel++={f.pc*4,(uint64_t(s.index)<<32)|type,0};
    }
    for (unsigned i=0; i<a.count; ++i) ((uint32_t*)(dst+base))[i]=a.code[i];
    return length;
}
} // namespace a64_text_asm
