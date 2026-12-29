#pragma once
#include "compiler_api.hpp"
#include "gpu_elf_format.cuh"
#include "gpu_a64_text_asm.cuh"
#include <filesystem>
#include <fstream>

// AArch64 preprocessed assembly, one read-only data or executable section.
// The host supplies only the bytes requested by .incbin. Both parsing and
// object construction stay on device. Unsupported statements fail the TU.
namespace a64_data_asm {
constexpr unsigned max_ops=512, max_labels=64, max_files=16;
constexpr unsigned max_payload=64u<<20, max_align=4096;
constexpr unsigned metadata=16384;
enum Kind { Align, Label, Blob, Byte, Zero };
struct Op { Kind kind; unsigned arg, offset; };
struct Plan {
    Op ops[max_ops];
    char labels[max_labels][128], paths[max_files][1024];
    bool defined[max_labels];
    unsigned nops, nlabels, nfiles, line, alignment, text_size;
    bool valid;
};

struct Parser {
    const char *p, *end;
    Plan& plan;

    __device__ void spaces() {
        while (p<end && (*p==' ' || *p=='\t' || *p=='\r')) ++p;
    }
    __device__ bool take(const char* s) {
        spaces();
        const char* q=p;
        while (*s) if (q==end || *q++!=*s++) return false;
        p=q;
        return true;
    }
    __device__ bool word(const char* s) {
        const char* start=p;
        if (take(s) && p<end && (*p==' ' || *p=='\t')) return true;
        p=start;
        return false;
    }
    __device__ bool symbol(bool declare, unsigned& id) {
        spaces();
        const char* start=p;
        while (p<end && ((*p>='a' && *p<='z') || (*p>='A' && *p<='Z') ||
                         *p=='_' || (p!=start && (*p=='.' || (*p>='0' && *p<='9'))))) ++p;
        unsigned n=p-start;
        if (!n || n>=sizeof(plan.labels[0])) return false;
        for (id=0; id<plan.nlabels; ++id)
            if (dev_streq_cstr(start,n,plan.labels[id])) break;
        if (declare) {
            if (id!=plan.nlabels || id>=max_labels) return false;
            ++plan.nlabels;
            for (unsigned i=0; i<n; ++i) plan.labels[id][i]=start[i];
            return true;
        }
        if (id==plan.nlabels || plan.defined[id] || !take(":")) return false;
        plan.defined[id]=true;
        return true;
    }
    __device__ bool number(unsigned& value) {
        spaces();
        if (p==end || *p<'0' || *p>'9') return false;
        if (*p=='0' && p+1<end && p[1]>='0' && p[1]<='9') return false;
        value=0;
        while (p<end && *p>='0' && *p<='9') {
            value=value*10+(*p++-'0');
            if (value>max_payload) return false;
        }
        return true;
    }
    __device__ bool statement() {
        if (!plan.alignment) {
            if (!word(".section") || !take(".rodata") || !take(",") || !take("\"a\"")) return false;
            plan.alignment=1;
            return true;
        }
        unsigned id;
        if (word(".global") || word(".globl")) return symbol(true,id);
        if (plan.nops==max_ops) return false;
        Op& op=plan.ops[plan.nops++];
        if (word(".balign")) {
            op.kind=Align;
            if (!number(op.arg) || !op.arg || op.arg>max_align || (op.arg & (op.arg-1))) return false;
            if (op.arg>plan.alignment) plan.alignment=op.arg;
        } else if (word(".incbin")) {
            if (plan.nfiles==max_files || !take("\"")) return false;
            op.kind=Blob;
            op.arg=plan.nfiles++;
            unsigned n=0;
            while (p<end && *p!='"') {
                if ((unsigned char)*p<32 || *p=='\\' || n>=sizeof(plan.paths[0])-1) return false;
                plan.paths[op.arg][n++]=*p++;
            }
            if (!n || p==end) return false;
            ++p;
        } else if (word(".zero")) {
            op.kind=Zero;
            if (!number(op.arg)) return false;
        } else if (word(".byte")) {
            op.kind=Byte;
            if (!number(op.arg) || op.arg>255) return false;
        } else {
            op.kind=Label;
            if (!symbol(false,op.arg)) return false;
        }
        return true;
    }
    __device__ bool parse() {
        for (plan.line=1; p<end; ++plan.line) {
            spaces();
            if (p==end) break;
            if (*p!='\n' && !statement()) return false;
            spaces();
            if (p!=end && *p++!='\n') return false;
        }
        for (unsigned i=0; i<plan.nlabels; ++i)
            if (!plan.defined[i]) return false;
        return plan.nops!=0;
    }
};

struct Blobs {
    unsigned size[max_files], input[max_files];
};
struct Image {
    Plan plan;
    Blobs blobs;
    unsigned length;
    a64_layout::NameTable<max_labels+5> names;
    a64_text_asm::Plan text;
};

__global__ void parse(const char* src, unsigned n, Image* image) {
    auto& plan=image->plan;
    if (src[n]) return;
    Parser data{src,src+n,plan};
    data.spaces();
    while (data.p<data.end && *data.p=='\n') { ++data.p; data.spaces(); }
    if (data.word(".section") && data.take(".rodata")) {
        data.p=src;
        plan.valid=data.parse();
    } else {
        a64_text_asm::Parser text{{},image->text};
        plan.valid=text.parse({src,src+n});
        plan.line=image->text.line;
        plan.text_size=4*image->text.count;
    }
}

__device__ unsigned align_up(unsigned v, unsigned a) { return (v+a-1)&~(a-1); }

// Compute addresses after obtaining the sizes of all external binary files.
// Host zero-initialization of device memory supplies padding and ELF nulls.
__global__ void layout(Image* image, uint8_t* dst, unsigned cap) {
    auto& plan=image->plan;
    if (plan.text_size) {
        image->length=a64_text_asm::layout(image->text,dst,cap);
        return;
    }
    unsigned pos=0, base=align_up(64,plan.alignment);
    for (unsigned i=0; i<plan.nops; ++i) {
        auto& op=plan.ops[i];
        op.offset=pos;
        switch (op.kind) {
            case Label: break;
            case Align: pos=align_up(pos,op.arg); break;
            case Byte: dst[base+pos++]=op.arg; break;
            case Blob: pos+=image->blobs.size[op.arg]; break;
            case Zero: pos+=op.arg; break;
        }
        if (pos>max_payload) return;
    }
    if (!pos) return;
    unsigned symoff=align_up(base+pos,8), symsize=(plan.nlabels+2)*sizeof(Elf64_Sym_Dev);
    unsigned stroff=symoff+symsize;
    auto& names=image->names;
    unsigned str=names.add(".strtab"), text=names.add(".text"), data=names.add(".rodata");
    unsigned sym=names.add(".symtab"), mapping=names.add("$d");
    for (unsigned j=0; j<plan.nlabels; ++j) names.add(plan.labels[j]);
    unsigned len=names.write((char*)dst+stroff,cap-stroff,0,names.count,true);
    unsigned shoff=align_up(stroff+len,8);
    if (!len || shoff+5*sizeof(Elf64_Shdr_Dev)>cap) return;
    auto* hdr=(Elf64_Ehdr_Dev*)dst;
    *hdr={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,5,1};
    auto* sec=(Elf64_Shdr_Dev*)(dst+shoff);
    sec[1]={names.offset[str],3,0,0,stroff,len,0,0,1,0};
    sec[2]={names.offset[text],1,6,0,64,0,0,0,4,0};
    sec[3]={names.offset[data],1,2,0,base,pos,0,0,plan.alignment,0};
    sec[4]={names.offset[sym],2,0,0,symoff,symsize,1,2,8,sizeof(Elf64_Sym_Dev)};
    auto* tab=(Elf64_Sym_Dev*)(dst+symoff);
    tab[1]={names.offset[mapping],0,0,3,0,0};
    for (unsigned i=0; i<plan.nops; ++i) {
        auto& op=plan.ops[i];
        if (op.kind==Label) tab[op.arg+2]={names.offset[mapping+1+op.arg],16,0,3,op.offset,0};
    }
    image->length=shoff+5*sizeof(Elf64_Shdr_Dev);
}

__global__ void emit_blobs(const Image* image, const uint8_t* inputs, uint8_t* dst) {
    const auto& op=image->plan.ops[blockIdx.y];
    if (!image->length || op.kind!=Blob) return;
    unsigned base=align_up(64,image->plan.alignment)+op.offset;
    for (unsigned i=blockIdx.x*blockDim.x+threadIdx.x; i<image->blobs.size[op.arg]; i+=gridDim.x*blockDim.x)
        dst[base+i]=inputs[image->blobs.input[op.arg]+i];
}

struct Buffers {
    Image* image=nullptr;
    uint8_t *inputs=nullptr, *output=nullptr;
    ~Buffers() {
        if (image) CUDA_CHECK(cudaFree(image));
        if (inputs) CUDA_CHECK(cudaFree(inputs));
        if (output) CUDA_CHECK(cudaFree(output));
    }
};

inline bool assemble(const TokenStreamSoA& ts, CompiledObjResult& out,
                     const std::vector<std::string>& dirs, std::vector<std::string>& deps) {
    if (!ts.src_size) return false;
    Buffers device;
    Plan plan{};
    Blobs blobs{};
    unsigned length;
    CUDA_CHECK(cudaMalloc(&device.image,sizeof(Image)));
    CUDA_CHECK(cudaMemset(device.image,0,sizeof(Image)));
    parse<<<1,1>>>(ts.d_src,ts.src_size-1,device.image);
    CUDA_CHECK(cudaGetLastError());
    CUDA_CHECK(cudaMemcpy(&plan,&device.image->plan,sizeof(Plan),cudaMemcpyDeviceToHost));
    if (!plan.valid) {
        fprintf(stderr,"gpucc: AArch64: unsupported or invalid data assembly or instruction at preprocessed line %u\n",
                plan.line);
        return false;
    }

    std::vector<uint8_t> bytes;
    namespace fs=std::filesystem;
    for (unsigned i=0; i<plan.nfiles; ++i) {
        fs::path name=plan.paths[i], path=name;
        std::error_code ec;
        for (const auto& dir: dirs) {
            if (path.is_absolute() && name.is_absolute()) break;
            if (fs::exists(path,ec)) break;
            path=fs::path(dir)/name;
        }
        auto len=fs::is_regular_file(path,ec) ? fs::file_size(path,ec) : uintmax_t(-1);
        if (ec || !len || len>max_payload-bytes.size()) {
            fprintf(stderr,"gpucc: AArch64: missing, empty or oversized .incbin '%s'\n",path.c_str());
            return false;
        }
        blobs.size[i]=len;
        blobs.input[i]=bytes.size();
        bytes.resize(bytes.size()+len);
        std::ifstream file(path,std::ios::binary);
        if (!file.read((char*)bytes.data()+blobs.input[i],len) || file.peek()!=EOF) {
            fprintf(stderr,"gpucc: AArch64: could not read .incbin '%s'\n",path.c_str());
            return false;
        }
        deps.push_back(path.string());
    }
    if (!bytes.empty()) {
        CUDA_CHECK(cudaMemcpy(&device.image->blobs,&blobs,sizeof(Blobs),cudaMemcpyHostToDevice));
        CUDA_CHECK(cudaMalloc(&device.inputs,bytes.size()));
        CUDA_CHECK(cudaMemcpy(device.inputs,bytes.data(),bytes.size(),cudaMemcpyHostToDevice));
    }
    unsigned cap=plan.text_size ? a64_text_asm::capacity : max_payload+metadata;
    CUDA_CHECK(cudaMalloc(&device.output,cap));
    CUDA_CHECK(cudaMemset(device.output,0,cap));
    layout<<<1,1>>>(device.image,device.output,cap);
    CUDA_CHECK(cudaGetLastError());
    if (!bytes.empty()) {
        emit_blobs<<<dim3(32,plan.nops),256>>>(device.image,device.inputs,device.output);
        CUDA_CHECK(cudaGetLastError());
    }
    CUDA_CHECK(cudaMemcpy(&length,&device.image->length,sizeof(unsigned),cudaMemcpyDeviceToHost));
    if (!length || length>cap) {
        fprintf(stderr,"gpucc: AArch64: empty or oversized assembly section\n");
        return false;
    }
    out.total_bytes=length;
    out.tu_off={0};
    out.tu_size={length};
    out.tu_text_size={plan.text_size};
    out.elf_buf.resize(length);
    CUDA_CHECK(cudaMemcpy(out.elf_buf.data(),device.output,length,cudaMemcpyDeviceToHost));
    return true;
}
} // namespace a64_data_asm
