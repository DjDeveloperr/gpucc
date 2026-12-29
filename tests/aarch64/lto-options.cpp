// CPU harness for the device code. No ELF reader or compiler invocation.
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>
#define __device__
#include "gpu_a64_lto_options.cuh"
#undef __device__

using namespace a64_lto;

static void bounds() {
    const char seed[]="-frandom-seed=a'b";
    Text args[]={{"-flto",5},{seed,sizeof seed-1}};
    Options options{args,2,true,Compression::Zlib};
    uint32_t size=0;
    assert(measure_options(options,size));
    std::vector<uint8_t> out(size+1,0xaa), header(header_size+1,0xbb);
    assert(!write_options(options,out.data(),size-1,header.data(),header_size));
    assert(!write_options(options,out.data(),size,header.data(),header_size-1));
    assert(!write_options(options,nullptr,size,header.data(),header_size));
    assert(!write_options(options,out.data(),size,nullptr,header_size));

    auto reject=[&](Options bad) {
        uint32_t bytes=37;
        assert(!measure_options(bad,bytes) && bytes==37);
        assert(!write_options(bad,out.data(),size,header.data(),header_size));
    };
    reject({nullptr,2,true,Compression::Zstd});
    reject({args,0,true,Compression::Zstd});
    reject({args,UINT32_MAX,true,Compression::Zstd});
    reject({args,2,true,static_cast<Compression>(2)});
    reject({args+1,1,true,Compression::Zstd});
    for (Text bad : {Text{},Text{nullptr,6},Text{"-Dxx\0y",6},Text{"-O",UINT32_MAX},
                     Text{"-flto=",6},Text{"-fno-lto",8},Text{"-Wa,,x",6},Text{"-Wa,x,",6},
                     Text{"-mbig-endian",12},Text{"-mabi=ilp32",11},Text{"-funknown",9}}) {
        args[1]=bad;
        reject(options);
    }
    for (auto c : out) assert(c==0xaa);
    for (auto c : header) assert(c==0xbb);
    args[1]={seed,sizeof seed-1};
    assert(write_options(options,out.data(),size,header.data(),header_size));
    assert(out.back()==0xaa && header.back()==0xbb);
    assert(out[size-1]==0 && strlen(reinterpret_cast<char*>(out.data()))==size-1);
    assert(strstr(reinterpret_cast<char*>(out.data()),R"('-frandom-seed=a'\''b')"));
    assert(header[0]==16 && header[4]==1 && header[6]==0);
}

int main(int argc, char** argv) {
    if (argc==1) {
        bounds();
        return 0;
    }
    assert(argc>=4);
    std::vector<Text> args;
    for (int i=3; i<argc; ++i)
        args.push_back({argv[i],static_cast<uint32_t>(strlen(argv[i]))});
    Options options{args.data(),static_cast<uint32_t>(args.size()),!strcmp(argv[1],"pie"),
                    !strcmp(argv[2],"zstd") ? Compression::Zstd : Compression::Zlib};
    uint32_t size;
    assert(measure_options(options,size));
    std::vector<uint8_t> out(size);
    uint8_t header[header_size];
    assert(write_options(options,out.data(),size,header,sizeof header));
    return fwrite(header,1,sizeof header,stdout)==sizeof header &&
           fwrite(out.data(),1,size,stdout)==size ? 0 : 1;
}
