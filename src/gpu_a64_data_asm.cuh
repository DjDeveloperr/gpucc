#pragma once
#include "compiler_api.hpp"
#include "gpu_elf_format.cuh"
#include "gpu_a64_text_asm.cuh"
#include <filesystem>
#include <fstream>

// AArch64 preprocessed assembly, including named code and data sections.
// The host supplies only the bytes requested by .incbin. Both parsing and
// object construction stay on device. Unsupported statements fail the TU.
namespace a64_data_asm {
constexpr unsigned max_ops=512, max_labels=64, max_files=16;
constexpr unsigned max_payload=64u<<20, max_align=65536, max_sections=16;
constexpr unsigned metadata=32768;
enum Kind { Align, Label, Blob, Byte, Zero, Delta32, Delta64 };
struct Op { Kind kind; unsigned arg, rhs, offset, section; };
struct Section {
    char name[128];
    unsigned alignment, base, size;
    bool mapped;
};
struct Plan {
    Section sections[max_sections];
    unsigned nsections, values[max_labels], owners[max_labels];
    Op ops[max_ops];
    char labels[max_labels][128], paths[max_files][1024];
    bool defined[max_labels], global[max_labels];
    unsigned nops, nlabels, nfiles, line, text_size;
    bool valid, use_text_layout;
};

struct Parser {
    const char *p, *end;
    Plan& plan;
    a64_text_asm::Parser& macros;
    bool previous=false;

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
    enum Use { Declare, Define, Refer };
    __device__ bool symbol(Use use, unsigned& id) {
        spaces();
        const char* start=p;
        while (p<end && ((*p>='a' && *p<='z') || (*p>='A' && *p<='Z') ||
                         *p=='_' || (p!=start && (*p=='.' || (*p>='0' && *p<='9'))))) ++p;
        unsigned n=p-start;
        if (!n || n>=sizeof(plan.labels[0])) return false;
        for (id=0; id<plan.nlabels; ++id)
            if (dev_streq_cstr(start,n,plan.labels[id])) break;
        if (use==Refer) return id<plan.nlabels && plan.defined[id];
        if (id==plan.nlabels) {
            if (id==max_labels) return false;
            ++plan.nlabels;
            for (unsigned i=0; i<n; ++i) plan.labels[id][i]=start[i];
        }
        if (plan.defined[id]) return false;
        if (use==Declare) {
            if (plan.global[id]) return false;
            plan.global[id]=true;
        } else {
            if (!take(":")) return false;
            plan.defined[id]=true;
            plan.owners[id]=plan.nsections-1;
        }
        return true;
    }
    __device__ bool section() {
        if (plan.nsections==max_sections) return false;
        bool quoted=take("\"");
        const char* start=p;
        if (!take(".rodata") && !take(".init.")) return false;
        if (start[1]=='i') {
            const char* suffix=p;
            while (p<end && (is_ident_cont_ch(*p) || *p=='.')) ++p;
            if (suffix==p) return false;
        }
        auto& sec=plan.sections[plan.nsections];
        unsigned n=p-start;
        if (n>=sizeof(sec.name) || (quoted && !take("\""))) return false;
        for (unsigned i=0; i<plan.nsections; ++i)
            if (dev_streq_cstr(start,n,plan.sections[i].name)) return false;
        if (take(",")) {
            if (!take("\"a\"") || (take(",") && !take("%progbits"))) return false;
        } else if (!dev_streq_cstr(start,n,".rodata")) return false;
        for (unsigned i=0; i<n; ++i) sec.name[i]=start[i];
        sec.alignment=1;
        ++plan.nsections;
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
        if (take(".previous")) {
            if (!plan.nsections || previous) return false;
            previous=true;
            return true;
        }
        a64_text_asm::Cursor c{p,end};
        if (auto* m=macros.lookup(c.token())) {
            auto body=m->body;
            while (body.p<body.end) {
                unsigned line=0;
                if (!body.next(line).done()) return false;
            }
            auto args=m->params;
            if (!args.done()) {
                args.take(',');
                unsigned v;
                if (!args.token().n || !args.take('=') || !args.integer(v) || !args.done()) return false;
            }
            p=c.p;
            return true;
        }
        if (previous) return false;
        if (word(".section")) return section();
        unsigned id;
        if (word(".global") || word(".globl")) {
            do { if (!symbol(Declare,id)) return false; } while (take(","));
            return true;
        }
        if (!plan.nsections || plan.nops==max_ops) return false;
        Op& op=plan.ops[plan.nops++];
        op.section=plan.nsections-1;
        auto& sec=plan.sections[op.section];
        bool quad=word(".quad");
        bool exponent=!quad && (word(".align") || word(".p2align"));
        if (exponent || word(".balign")) {
            op.kind=Align;
            if (!exponent && take("(")) {
                if (!take("1") || !take("<<") || !number(op.arg) || !take(")")) return false;
                exponent=true;
            } else if (!number(op.arg)) return false;
            if (exponent) {
                if (op.arg>16) return false;
                op.arg=1u<<op.arg;
            }
            if (!op.arg || op.arg>max_align || (op.arg & (op.arg-1))) return false;
            if (op.arg>sec.alignment) sec.alignment=op.arg;
        } else if (quad || word(".long")) {
            op.kind=quad ? Delta64 : Delta32;
            if (!symbol(Refer,op.arg) || !take("-") || !symbol(Refer,op.rhs) ||
                plan.owners[op.arg]!=plan.owners[op.rhs]) return false;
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
            if (!symbol(Define,op.arg)) return false;
        }
        return true;
    }
    __device__ bool parse() {
        for (; p<end; ++plan.line) {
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
    a64_layout::NameTable<max_labels+4+max_sections> names;
    a64_text_asm::Plan text;
};
// One allocation per assembly input, shared by parse and layout. Keep the
// bounded tables and macro buffers here, off the device call stack.
static_assert(sizeof(Image)<=1024*1024, "assembly scratch exceeds 1 MiB");

__global__ void parse(const char* src, unsigned n, Image* image) {
    auto& plan=image->plan;
    if (src[n]) return;
    a64_text_asm::Parser pre{{},image->text};
    a64_text_asm::Cursor cursor{src,src+n};
    // Consume header declarations once. An .irp can also emit actual
    // code, in which case the text parser must keep everything it emitted.
    pre.a.alignment=4;
    unsigned line=1;
    while (cursor.p<cursor.end) {
        auto start=cursor.p;
        plan.line=line;
        static_cast<a64_text_asm::Cursor&>(pre)=cursor.next(line);
        if (pre.done()) continue;
        auto op=pre.token();
        if (op.is(".macro") || op.is(".irp")) {
            if (!pre.block(op,cursor,line)) return;
        } else if (op.is(".equ") || (op.n && *op.s!='.' && pre.p<pre.end &&
                   a64_text_asm::Cursor{pre.p,pre.end}.word(".req"))) {
            if (!pre.simple(op) || !pre.done()) return;
        } else {
            cursor.p=start;
            line=plan.line;
            break;
        }
    }
    Parser data{cursor.p,src+n,plan,pre};
    data.spaces();
    while (data.p<data.end && *data.p=='\n') { ++data.p; data.spaces(); }
    bool header=!pre.a.count && !pre.a.nfix && !pre.a.nexport && !pre.a.crc &&
                !pre.a.section_flags && !pre.a.mops && !pre.a.memtag && !pre.a.crypto && !pre.a.sha2 &&
                pre.a.alignment==4;
    // The data-only path has no absolute ELF symbols. A named .equ
    // must reach the text layout even when it precedes the first section.
    for (unsigned i=0; i<pre.a.nsym; ++i)
        if (!pre.a.symbols[i].constant || pre.a.symbols[i].named_label) header=false;
    if (header && (data.word(".section") || data.word(".globl") || data.word(".global"))) {
        data.p=cursor.p;
        plan.valid=data.parse();
        if (plan.valid || plan.nsections) return;
        plan.nfiles=0;
    }
    {
        a64_text_asm::Parser text{{},image->text};
        plan.valid=text.parse(cursor,line);
        plan.line=image->text.line;
        plan.use_text_layout=true;
        auto& a=image->text;
        plan.text_size=a.data_only() ? 0 : 4*(a.count+a.nested.count+a.resumed.count);
    }
}

__device__ unsigned align_up(unsigned v, unsigned a) { return (v+a-1)&~(a-1); }

// Compute addresses after obtaining the sizes of all external binary files.
// Host zero-initialization of device memory supplies padding and ELF nulls.
__global__ void layout(Image* image, uint8_t* dst, unsigned cap) {
    auto& plan=image->plan;
    if (plan.use_text_layout) {
        image->length=a64_text_asm::layout(image->text,dst,cap);
        return;
    }
    // A section is opened once. Label differences refer to earlier
    // definitions in one section, even if the result lives in another.
    unsigned end=64, locals=1;
    for (unsigned i=0; i<plan.nsections; ++i) {
        auto& sec=plan.sections[i];
        sec.base=align_up(end,sec.alignment);
        for (unsigned j=0; j<plan.nops; ++j) {
            auto& op=plan.ops[j];
            if (op.section!=i) continue;
            op.offset=sec.base+sec.size;
            unsigned n=0;
            switch (op.kind) {
                case Label:
                    plan.values[op.arg]=sec.size;
                    if (!plan.global[op.arg]) ++locals;
                    break;
                case Align: n=align_up(sec.size,op.arg)-sec.size; break;
                case Blob: n=image->blobs.size[op.arg]; break;
                case Byte: n=1; break;
                case Zero: n=op.arg; break;
                case Delta32: n=4; break;
                case Delta64: n=8; break;
            }
            if (op.offset>max_payload+64 || n>max_payload+64-op.offset) return;
            if (op.kind==Byte) dst[op.offset]=op.arg;
            if (op.kind==Delta32 || op.kind==Delta64) {
                uint64_t v=uint64_t(plan.values[op.arg])-plan.values[op.rhs];
                for (unsigned k=0; k<n; ++k) dst[op.offset+k]=uint8_t(v>>(8*k));
            }
            if (n && !sec.mapped) {
                sec.mapped=true;
                ++locals;
            }
            sec.size+=n;
        }
        if (!sec.size) return;
        end=sec.base+sec.size;
    }
    unsigned symoff=align_up(end,8), symsize=(plan.nlabels+1+plan.nsections)*sizeof(Elf64_Sym_Dev);
    unsigned stroff=symoff+symsize;
    if (stroff>=cap) return;
    auto& names=image->names;
    unsigned str=names.add(".strtab"), text=names.add(".text"), sym=names.add(".symtab");
    unsigned mapping=names.add("$d");
    for (unsigned j=0; j<plan.nlabels; ++j) names.add(plan.labels[j]);
    unsigned data=names.count;
    for (unsigned i=0; i<plan.nsections; ++i) names.add(plan.sections[i].name);
    unsigned len=names.write((char*)dst+stroff,cap-stroff,0,names.count,true);
    unsigned shoff=align_up(stroff+len,8), count=plan.nsections+4;
    if (!len || shoff+count*sizeof(Elf64_Shdr_Dev)>cap) return;
    auto* hdr=(Elf64_Ehdr_Dev*)dst;
    *hdr={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,(uint16_t)count,1};
    auto* sec=(Elf64_Shdr_Dev*)(dst+shoff);
    sec[1]={names.offset[str],3,0,0,stroff,len,0,0,1,0};
    sec[2]={names.offset[text],1,6,0,64,0,0,0,4,0};
    for (unsigned i=0; i<plan.nsections; ++i) {
        auto& d=plan.sections[i];
        sec[i+3]={names.offset[data+i],1,2,0,d.base,d.size,0,0,d.alignment,0};
    }
    sec[count-1]={names.offset[sym],2,0,0,symoff,symsize,1,locals,8,sizeof(Elf64_Sym_Dev)};
    auto* tab=(Elf64_Sym_Dev*)(dst+symoff);
    unsigned next=1;
    for (unsigned i=0; i<plan.nops; ++i) {
        auto& op=plan.ops[i];
        auto& d=plan.sections[op.section];
        uint16_t idx=op.section+3;
        if (op.kind==Label) {
            if (!plan.global[op.arg])
                tab[next++]={names.offset[mapping+1+op.arg],0,0,idx,plan.values[op.arg],0};
        } else if (d.mapped && op.kind!=Align && !(op.kind==Zero && !op.arg) &&
                   !(op.kind==Blob && !image->blobs.size[op.arg])) {
            tab[next++]={names.offset[mapping],0,0,idx,0,0};
            d.mapped=false;
        }
    }
    if (next!=locals) return;
    for (unsigned i=0; i<plan.nlabels; ++i)
        if (plan.global[i])
            tab[next++]={names.offset[mapping+1+i],16,0,(uint16_t)(plan.owners[i]+3),plan.values[i],0};
    image->length=shoff+count*sizeof(Elf64_Shdr_Dev);
}

__global__ void emit_blobs(const Image* image, const uint8_t* inputs, uint8_t* dst) {
    const auto& op=image->plan.ops[blockIdx.y];
    if (!image->length || op.kind!=Blob) return;
    unsigned base=op.offset;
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
        if (ec || len>max_payload-bytes.size()) {
            fprintf(stderr,"gpucc: AArch64: missing or oversized .incbin '%s'\n",path.c_str());
            return false;
        }
        blobs.size[i]=len;
        blobs.input[i]=bytes.size();
        bytes.resize(bytes.size()+len);
        std::ifstream file(path,std::ios::binary);
        if (!file || (len && !file.read((char*)bytes.data()+blobs.input[i],len)) || file.peek()!=EOF) {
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
    unsigned cap=plan.use_text_layout ? a64_text_asm::capacity : max_payload+metadata;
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
