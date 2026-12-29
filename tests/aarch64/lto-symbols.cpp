// Exercise the device serializer in isolation, without a CUDA runtime.
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
#define __device__
#include "gpu_a64_lto.cuh"
#undef __device__

using namespace a64_lto;

static void test_bounds_and_encoding() {
    Sizes size{};
    uint8_t version=0;
    assert(measure(nullptr,0,size) && size.symtab==0 && size.ext_symtab==1);
    assert(write(nullptr,0,nullptr,&version,size) && version==1);

    const Symbol common={{"obj",3},{},0x8ace1234,Binding::Common,Storage::Bss,true,2,0x0102030405060708ULL};
    const Symbol weak={{"fn",2},{"group",5},17,Binding::Weak,Storage::Function,false,3,42};
    Symbol symbols[]={common,weak};
    const uint8_t expected[]={
        'o','b','j',0,0,4,3,8,7,6,5,4,3,2,1,0x34,0x12,0xce,0x8a,
        'f','n',0,'g','r','o','u','p',0,3,1,0,0,0,0,0,0,0,0,17,0,0,0
    };
    const uint8_t extension[]={1,2,1,1,0};
    uint8_t out[sizeof expected]={}, ext[sizeof extension]={};
    assert(measure(symbols,2,size));
    assert(size.symtab==sizeof out && size.ext_symtab==sizeof ext);
    assert(!write(symbols,2,out,ext,{size.symtab-1,size.ext_symtab}));
    assert(!write(symbols,2,out,ext,{size.symtab,size.ext_symtab-1}));
    assert(!write(symbols,2,nullptr,ext,size));
    assert(!write(symbols,2,out,nullptr,size));
    assert(!measure(nullptr,1,size));
    assert(!measure(symbols,UINT32_MAX,size));
    for (Text bad : {Text{},Text{nullptr,1},Text{"a\0b",3},Text{"a",UINT32_MAX}}) {
        symbols[1].name=bad;
        assert(!write(symbols,2,out,ext,size));
    }
    symbols[1]=weak;
    symbols[1].visibility=4;
    assert(!write(symbols,2,out,ext,size));
    symbols[1]=common;
    symbols[1].defined=false;
    assert(!write(symbols,2,out,ext,size));
    symbols[1]=weak;
    for (auto byte : out) assert(byte==0);
    for (auto byte : ext) assert(byte==0);
    assert(write(symbols,2,out,ext,size));
    assert(!memcmp(expected,out,sizeof out) && !memcmp(extension,ext,sizeof ext));
}

int main(int argc, char** argv) {
    test_bounds_and_encoding();
    if (argc==1) return 0;

    // Fixed declarations corresponding to the test C file, in GCC 16 stream
    // order. The test supplies only declaration slots from the linker.
    using B=Binding;
    using S=Storage;
    Symbol symbols[]={
        {{"weak",4},{},0,B::Weak,S::Function,true,2,0},
        {{"entry",5},{},0,B::Global,S::Function,true,2,0},
        {{"internal",8},{},0,B::Global,S::Variable,true,1,4},
        {{"protected",9},{},0,B::Global,S::Variable,true,3,4},
        {{"weak_object",11},{},0,B::Weak,S::Bss,true,2,4},
        {{"initialized",11},{},0,B::Global,S::Variable,true,2,4},
        {{"bss",3},{},0,B::Global,S::Bss,true,2,4},
        {{"tentative",9},{},0,B::Common,S::Bss,true,2,12},
        {{"weak_import",11},{},0,B::Weak,S::Bss,false,0,0},
        {{"storage",7},{},0,B::Global,S::Bss,false,0,0},
        {{"import",6},{},0,B::Global,S::Function,false,0,0}
    };
    constexpr unsigned count=sizeof symbols/sizeof *symbols;
    assert(argc==count+1);
    for (unsigned i=0; i<count; ++i) {
        char* end;
        auto slot=strtoul(argv[i+1],&end,10);
        assert(end!=argv[i+1] && !*end && slot<=UINT32_MAX);
        symbols[i].decl_slot=slot;
    }
    Sizes size;
    assert(measure(symbols,count,size));
    std::vector<uint8_t> out(size.symtab+size.ext_symtab);
    assert(write(symbols,count,out.data(),out.data()+size.symtab,size));
    return fwrite(out.data(),1,out.size(),stdout)==out.size() ? 0 : 1;
}
