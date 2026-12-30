// CPU checks of the device template, explicit clobber and emitted word pair.
#include <cassert>
#include <cstdio>
#include <cstring>
#include <string>
struct RelocRec;
#include "gpu_types.cuh"
#include "gpu_a64_system.cuh"

static A64SysInsn parse(const std::string& text) {
    return A64SysReg{text.data(),unsigned(text.size()),0}.parse();
}

struct Words {
    unsigned words[2], count;
    void a64_system(unsigned word) {
        assert(count<2);
        words[count++]=word;
    }
};

struct Cursor {
    unsigned pos=0, end=8;
    unsigned tokens[9]={TK_COLON,TK_STR,TK_LPAREN,TK_IDENT,TK_RPAREN,TK_COLON,TK_COLON,TK_STR,TK_COMMA};
    unsigned kind() const { return pos<end ? tokens[pos] : unsigned(TK_EOF); }
    bool match(unsigned k) {
        if (kind()!=k) return false;
        ++pos;
        return true;
    }
};

static bool operands(Cursor cur, const char* constraint="=r", const char* clobber="x0") {
    auto decode=[&](char* out, unsigned size) {
        if (!cur.match(TK_STR)) return 0u;
        const char* s=cur.pos==2 ? constraint : clobber;
        assert(strlen(s)<size);
        strcpy(out,s);
        return unsigned(strlen(s));
    };
    return A64SysInsn::x0_output(cur,decode,[] { return 17; })==17;
}

int main() {
    const std::string suffix=" << 5\n mov %0, x0";
    for (unsigned i=0; i<65536; ++i) {
        char field[16];
        snprintf(field,sizeof(field),"0x%x",i);
        auto lo=parse(".inst 0xd5300000 | "+std::string(field)+suffix);
        auto full=parse(".inst 0xd5200000|"+std::to_string(i)+"<<5\nmov %x0,x0");
        auto read=i<32768 ? lo : full;
        assert(!(i<32768 ? full : lo).word);
        assert(read.operand==A64SysInsn::OutputViaX0);
        Words out{};
        read.read_via_x0(out);
        assert(out.count==2 && out.words[0]==(0xd5300000u | i<<5) && out.words[1]==0xaa0003e8);
    }
    std::string prefix=".inst 0xd5300000 | 0x4020", valid=prefix+suffix;
    for (unsigned i=0; i<valid.size(); ++i) assert(!parse(valid.substr(0,i)).word);
    for (auto tail : {"; ret","\nnop","0"," // hidden\nret"}) assert(!parse(valid+tail).word);
    for (auto bad : {"0x","0x10000","-1","0x8000","00","008","7+3","4294967296","0x20U"})
        assert(!parse(".inst 0xd5300000 | "+std::string(bad)+suffix).word);
    for (auto bad : {" << 6\nmov %0,x0"," << 5\nmov %w0,x0"," << 5\nmov %0,x1",
                     " << 5\nmov %1,x0"," << 5\nmov %0,xzr"," << 5;mov %0,x0"})
        assert(!parse(prefix+bad).word);
    assert(!parse(".inst 0xd5100000 | 0x4020"+suffix).word);
    assert(!parse(".inst 0xd5300001 | 0x4020"+suffix).word);
    assert(!parse(".inst 0xd5200000 | 65536"+suffix).word);
    assert(parse("mrs %0, ctr_el0").word==0xd53b0028);
    auto barriers=[](const std::string& text,unsigned expected,unsigned word) {
        A64SysInsn tail{};
        assert(a64_isb_prefix(text.data(),unsigned(text.size()),tail)==expected);
        assert(tail.word==word);
        assert(tail.operand==(word && word!=0xd5033fdf ? A64SysInsn::Output : A64SysInsn::None));
    };
    barriers("isb",0,0xd5033fdf);
    barriers("isb\n isb sy\n isb\n isb",3,0xd5033fdf);
    barriers("isb\n mrs %0, cntvct_el0",1,0xd53be048);
    barriers("isb sy\n isb\n mrs %x0, s3_3_c14_c0_6",2,0xd53be0c8);
    for (auto suffix : {"", " ", "isb #5", "isb;ret", "isb\n ret", "mrs %1, cntvct_el0",
                        "msr fpsr, %0", "mrs %0, cntvct_el0\nret", "mrs %0, cntvct_el0; nop"})
        barriers("isb\n "+std::string(suffix),0,0);
    assert(operands({}));
    for (auto bad : {"r","+r","=&r","=m","=w","=rr"}) assert(!operands({},bad));
    for (auto bad : {"","x1","w0","x00","memory","cc"}) assert(!operands({},"=r",bad));
    for (unsigned i=0; i<8; ++i) {
        Cursor c;
        c.tokens[i]=TK_COMMA;
        assert(!operands(c));
    }
    Cursor extra;
    extra.end=9;
    assert(!operands(extra));
}
