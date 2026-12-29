#pragma once
#include "gpu_elf_format.cuh"
#include "gpu_a64_exports.cuh"

// LLVM ELF layout for paired PREL32 export records and used, byte-aligned
// .modinfo strings, with AArch64 PAC return signing and address significance.
// The caller owns Scratch in device memory. No per-record stack allocation.
namespace a64_exports {
// Each worker accounts for contiguous ranges of exports and module records.
// A prefix sum of those counts determines all variable-length write positions.
struct Sizes {
    uint64_t strings, info, pool, sig;
    __device__ void append(const Sizes& s) {
        strings+=s.strings;
        info+=s.info;
        pool+=s.pool;
        sig+=s.sig;
    }
};

struct Scratch {
    enum Name { Reloc, Ksym, Kflags, String, Namespace, Symbol, Flags, External, Stride };
    static constexpr unsigned export_limit = (0xff00-1-11)/3;
    static constexpr unsigned shared_names = 12;
    static constexpr unsigned limit = 1u << 18;
    a64_layout::NameTable<limit> names;
    uint64_t keys[limit];
    char pool[8u << 20];
    Sizes sizes[max_workers];

    // The ksymtab and external names can point into .rela___ksymtab+NAME.
    static constexpr unsigned prefixes = sizeof(".rela___ksymtab+") + sizeof("___kflagstab+")
        + sizeof("__kstrtab_") + sizeof("__kstrtabns_") + sizeof("__ksymtab_") + sizeof("__flags_");

    __device__ void set(unsigned id, const char* p, unsigned len) {
        names.text[id]=p;
        names.len[id]=len;
        names.order[id]=id;
        // Most comparisons end within eight trailing bytes. Zero padding
        // preserves the ordering of a strict suffix before the full tie-break.
        uint64_t key=0;
        for (unsigned i=0; i<8 && i<len; ++i)
            key|=uint64_t(uint8_t(p[len-1-i]))<<(56-8*i);
        keys[id]=key;
    }

    __device__ void add(unsigned id, const char* prefix, const char* src, Span s, unsigned& used) {
        unsigned n=dev_strlen(prefix);
        char* p=pool+used;
        for (unsigned j=0; j<n; ++j) p[j]=prefix[j];
        for (unsigned j=0; j<s.len; ++j) p[n+j]=src[s.off+j];
        p[n+s.len]=0;
        used+=n+s.len+1;
        set(id,p,n+s.len);
    }

    __device__ void entry(unsigned id, const char* src, Span name, unsigned& used) {
        add(id+Reloc,".rela___ksymtab+",src,name,used);
        const char* rela=names.text[id+Reloc];
        set(id+Ksym,rela+sizeof(".rela")-1,name.len+sizeof("___ksymtab+")-1);
        add(id+Kflags,"___kflagstab+",src,name,used);
        add(id+String,"__kstrtab_",src,name,used);
        add(id+Namespace,"__kstrtabns_",src,name,used);
        add(id+Symbol,"__ksymtab_",src,name,used);
        add(id+Flags,"__flags_",src,name,used);
        set(id+External,rela+sizeof(".rela___ksymtab+")-1,name.len);
    }

    __device__ bool before(unsigned a, unsigned b) const {
        if (keys[a]!=keys[b]) return keys[a]>keys[b];
        // Equal keys already cover the first eight reverse-order bytes.
        unsigned na=names.len[a], nb=names.len[b];
        for (unsigned i=8; i<na && i<nb; ++i) {
            uint8_t x=names.text[a][na-i-1], y=names.text[b][nb-i-1];
            if (x!=y) return x>y;
        }
        return na>nb;
    }

    // Find the stable partition at output rank k within two sorted runs.
    // Equals from the left run precede equals from the right run.
    __device__ void merge(const unsigned* in, unsigned* out, unsigned width,
                          unsigned pos, unsigned end, unsigned count) const {
        unsigned lo=pos & ~(2*width-1);
        unsigned mid=lo+width<count ? lo+width : count;
        unsigned hi=lo+2*width<count ? lo+2*width : count;
        unsigned k=pos-lo;
        unsigned left=k>hi-mid ? k-(hi-mid) : 0;
        unsigned right=k<mid-lo ? k : mid-lo;
        while (left<right) {
            unsigned a=(left+right)/2;
            if (before(in[mid+k-a-1],in[lo+a])) right=a;
            else left=a+1;
        }
        unsigned a=lo+left, b=mid+k-left;
        for (; pos<end; ++pos)
            out[pos]=(b==hi || (a<mid && !before(in[b],in[a]))) ? in[a++] : in[b++];
    }

    template<class Block>
    __device__ unsigned pack(char* dst, unsigned cap, unsigned count, unsigned fixed, Block block) {
        unsigned lane=block.lane, workers=block.workers;
        unsigned *in=names.order, *out=names.temp;
        for (unsigned width=1; width<count; width*=2) {
            // Keep the last merge parallel too. Each tile writes disjoint
            // output positions and reads only the previous pass.
            unsigned tile=width<8 ? 2*width : 16;
            for (unsigned pos=lane*tile; pos<count; pos+=workers*tile)
                merge(in,out,width,pos,pos+tile<count ? pos+tile : count,count);
            block.sync();
            unsigned* tmp=in;
            in=out;
            out=tmp;
        }
        unsigned begin=count*lane/workers, end=count*(lane+1)/workers;
        bool duplicate=false;
        unsigned size=0;
        for (unsigned i=begin; i<end; ++i) {
            unsigned id=in[i], len=names.len[id];
            bool suffix=i && names.common_suffix(id,in[i-1])==len;
            if (suffix && id>=fixed && in[i-1]>=fixed && names.len[in[i-1]]==len)
                duplicate=true;
            names.offset[id]=suffix ? 0 : len+1;
            size+=names.offset[id];
        }
        sizes[lane].pool=size;
        if (block.failed(duplicate)) return 0;
        uint64_t total=1, pos=1;
        for (unsigned i=0; i<workers; ++i) {
            if (i==lane) pos=total;
            total+=sizes[i].pool;
        }
        if (total>cap) return 0;
        if (!lane) dst[0]=0;
        for (unsigned i=begin; i<end; ++i) {
            unsigned id=in[i], bytes=names.offset[id];
            for (unsigned j=0; j<bytes; ++j) dst[pos+j]=names.text[id][j];
            pos+=bytes;
            // LLVM suffixes share the immediately preceding terminator,
            // even across worker boundaries or chains of nested suffixes.
            names.offset[id]=unsigned(pos)-1-names.len[id];
        }
        block.sync();
        return unsigned(total);
    }
};

__device__ unsigned put_string(uint8_t* out, const char* src, Span s) {
    for (unsigned j=0; j<s.len; ++j) out[j]=src[s.off+j];
    out[s.len]=0;
    return s.len+1;
}

template<class Block>
__device__ unsigned write(const Table& t, const char* filename, const char* ident,
                          uint8_t* out, unsigned cap, Scratch& tmp, Block block) {
    using Section=Elf64_Shdr_Dev;
    using Sym=Elf64_Sym_Dev;
    using Rela=Elf64_Rela_Dev;
    unsigned n=t.nentry, m=t.ninfo;
    // shnum and st_shndx must fit the ordinary (non-SHN_XINDEX) ELF form.
    if ((!n && !m) || !t.strings || (n && !t.entries) || (m && !t.info) ||
        !filename || !ident || !out || n>Scratch::export_limit ||
        m>Scratch::limit-Scratch::shared_names-Scratch::Stride*n) return 0;
    for (const char* p=filename; *p; ++p)
        if (*p=='/') filename=p+1;
    if (!*filename) return 0;

    const unsigned mod=4+(n ? 1+3*n : 0), comment=mod+(m!=0), tab=comment+4;
    const unsigned nsec=tab+1, shsize=nsec*sizeof(Section);
    // Locals start with null, file, and the property note mapping symbol.
    // Each string section gets one $d immediately after its first label.
    const unsigned first_info=3+(n ? 2+6*n : 0);
    const unsigned global=first_info+m+(m!=0)+2;
    const unsigned symsize=(global+n)*sizeof(Sym);
    if (cap<shsize+symsize) return 0;

    unsigned lane=block.lane, workers=block.workers;
    if (workers>max_workers || !workers) return 0;
    const unsigned entry_start=n*lane/workers, entry_end=n*(lane+1)/workers;
    const unsigned info_start=m*lane/workers, info_end=m*(lane+1)/workers;
    Sizes subtotal{};
    bool bad=false;
    for (unsigned i=entry_start; i<entry_end; ++i) {
        const auto& e=t.entries[i];
        if (e.flags>255 || e.ns.off>UINT32_MAX-e.ns.len || !e.name.len ||
            e.name.off>UINT32_MAX-e.name.len) bad=true;
        subtotal.strings+=uint64_t(e.name.len)+e.ns.len+2;
        subtotal.pool+=uint64_t(e.name.len)*6+Scratch::prefixes;
    }
    for (unsigned i=info_start; i<info_end; ++i) {
        const auto& info=t.info[i];
        if (info.value.off>UINT32_MAX-info.value.len || !info.name.len ||
            info.name.off>UINT32_MAX-info.name.len) bad=true;
        subtotal.pool+=uint64_t(info.name.len)+1;
        subtotal.info+=uint64_t(info.value.len)+1;
        unsigned id=first_info+i+(i!=0);
        do { ++subtotal.sig; id>>=7; } while (id);
    }
    tmp.sizes[lane]=subtotal;
    if (block.failed(bad)) return 0;
    Sizes total{}, previous{};
    for (unsigned i=0; i<workers; ++i) {
        if (i==lane) previous=total;
        total.append(tmp.sizes[i]);
    }
    if (total.pool>sizeof(tmp.pool)) return 0;
    uint64_t strbytes=total.strings, infobytes=total.info, sigsize=total.sig;

    enum { file, mapping, str, text, note, producer, stack, attr, sig, sym, strings };
    const unsigned metadata=strings+(n!=0);
    const unsigned entries=metadata+(m!=0), info_names=entries+Scratch::Stride*n;
    if (!lane) {
        const char* fixed[]={filename,"$d",".strtab",".text",".note.gnu.property",".comment",
                             ".note.GNU-stack",".ARM.attributes",".llvm_addrsig",".symtab",
                             "__ksymtab_strings"};
        for (unsigned j=0; j<metadata; ++j)
            tmp.set(j,fixed[j],dev_strlen(fixed[j]));
        if (m) tmp.set(metadata,".modinfo",sizeof(".modinfo")-1);
    }
    unsigned used=previous.pool;
    for (unsigned i=entry_start; i<entry_end; ++i) {
        Span s=t.entries[i].name;
        for (unsigned j=0; j<s.len; ++j)
            if (!t.strings[s.off+j]) bad=true;
        tmp.entry(entries+i*Scratch::Stride,t.strings,s,used);
    }
    for (unsigned i=info_start; i<info_end; ++i) {
        Span s=t.info[i].name;
        for (unsigned j=0; j<s.len; ++j)
            if (!t.strings[s.off+j]) bad=true;
        tmp.add(info_names+i,"",t.strings,s,used);
    }
    if (block.failed(bad)) return 0;

    // As in gpu_elf.cuh, emit GNU_PROPERTY_AARCH64_FEATURE_1_PAC and
    // the matching optional AEABI tags (BTI=0, PAC=1, GCS=0).
    const uint32_t property[]={4,16,5,0x00554e47,0xc0000000,4,2,0};
    const char attrs[]="A\x23\0\0\0" "aeabi_feature_and_bits\0\1\0\0\0\1\1\2";
    const unsigned base=sizeof(Elf64_Ehdr_Dev)+sizeof(property);
    // Each 12-byte ksymtab record is followed by one flag and padding
    // only when another 4-byte-aligned record follows.
    uint64_t records=(base+strbytes+3)&~3ull;
    uint64_t modoff=records+(n ? 16*n-3 : 0);
    uint64_t cmt=modoff+infobytes, attroff=cmt+dev_strlen(ident)+2;
    uint64_t symoff=(attroff+sizeof(attrs)+7)&~7ull;
    uint64_t rel=symoff+symsize, sigoff=rel+3*n*sizeof(Rela), stroff=sigoff+sigsize;
    if (stroff>=cap-shsize) return 0;
    unsigned len=tmp.pack((char*)out+stroff,cap-shsize-stroff,info_names+m,entries,block);
    uint64_t shoff=(stroff+len+7)&~7ull;
    if (!len || shoff+shsize>cap) return 0;
    const auto* off=tmp.names.offset;

    auto* sec=(Section*)(out+shoff);
    auto* syms=(Sym*)(out+symoff);
    auto* rela=(Rela*)(out+rel);
    if (!lane) {
        *(Elf64_Ehdr_Dev*)out={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,(uint16_t)nsec,1};
        sec[0]={};
        sec[1]={off[str],3,0,0,stroff,len,0,0,1,0};
        sec[2]={off[text],1,6,0,64,0,0,0,4,0};
        sec[3]={off[note],7,2,0,64,sizeof(property),0,0,8,0};
        for (unsigned i=0; i<sizeof(property); ++i) out[64+i]=((const uint8_t*)property)[i];
        syms[0]={};
        syms[1]={off[file],4,0,0xfff1,0,0};
        syms[2]={off[mapping],0,0,3,0,0};
        if (n) {
            sec[4]={off[strings],1,0x32,0,base,strbytes,0,0,1,1};
            syms[3]={0,3,0,4,0,0};
        }
        for (unsigned j=base+strbytes; j<records; ++j) out[j]=0;
    }
    unsigned local=4+6*entry_start+(entry_start!=0), pos=previous.strings;
    for (unsigned i=entry_start; i<entry_end; ++i) {
        const auto& e=t.entries[i];
        const auto* name=off+entries+Scratch::Stride*i;
        uint16_t k=5+3*i, f=k+2;
        uint64_t rec=records+16*i;
        sec[k]={name[Scratch::Ksym],1,2,0,rec,12,0,0,4,0};
        sec[k+1]={name[Scratch::Reloc],4,0x40,0,rel+3*i*sizeof(Rela),3*sizeof(Rela),tab,k,8,sizeof(Rela)};
        sec[f]={name[Scratch::Kflags],1,2,0,rec+12,1,0,0,1,0};
        for (unsigned j=0; j<12; ++j) out[rec+j]=0;
        out[rec+12]=e.flags;
        if (i+1<n)
            for (unsigned j=13; j<16; ++j) out[rec+j]=0;

        unsigned start=pos;
        pos+=put_string(out+base+pos,t.strings,e.name);
        unsigned ns=pos;
        pos+=put_string(out+base+pos,t.strings,e.ns);
        syms[local++]={name[Scratch::String],0,0,4,start,0};
        if (!i) syms[local++]={off[mapping],0,0,4,0,0};
        syms[local++]={name[Scratch::Namespace],0,0,4,ns,0};
        syms[local++]={name[Scratch::Symbol],0,0,k,0,0};
        syms[local++]={off[mapping],0,0,k,0,0};
        syms[local++]={name[Scratch::Flags],0,0,f,0,0};
        syms[local++]={off[mapping],0,0,f,0,0};
        syms[global+i]={name[Scratch::External],16,0,0,0,0};
        // R_AARCH64_PREL32 references to the local labels use the
        // __ksymtab_strings section symbol and byte offsets as addends.
        rela[3*i]={0,(uint64_t(global+i)<<32)|261,0};
        rela[3*i+1]={4,(3ull<<32)|261,start};
        rela[3*i+2]={8,(3ull<<32)|261,ns};
    }

    local=first_info+info_start+(info_start!=0);
    pos=previous.info;
    unsigned bytes=previous.sig;
    for (unsigned i=info_start; i<info_end; ++i) {
        unsigned size=put_string(out+modoff+pos,t.strings,t.info[i].value);
        unsigned id=local;
        syms[local++]={off[info_names+i],1,0,(uint16_t)mod,pos,size};
        if (!i) syms[local++]={off[mapping],0,0,(uint16_t)mod,0,0};
        pos+=size;
        do {
            out[sigoff+bytes++]=(id&127) | (id>=128 ? 128 : 0);
            id>>=7;
        } while (id);
    }
    if (lane) return shoff+shsize;
    if (m) sec[mod]={off[metadata],1,2,0,modoff,infobytes,0,0,1,0};
    local=global-2;
    syms[local++]={off[mapping],0,0,(uint16_t)comment,0,0};
    syms[local++]={off[mapping],0,0,(uint16_t)(comment+2),0,0};
    sec[comment]={off[producer],1,0x30,0,cmt,attroff-cmt,0,0,1,1};
    sec[comment+1]={off[stack],1,0,0,attroff,0,0,0,1,0};
    sec[comment+2]={off[attr],0x70000003,0,0,attroff,sizeof(attrs),0,0,1,0};
    sec[comment+3]={off[sig],0x6fff4c03,0x80000000,0,sigoff,sigsize,tab,0,1,0};
    sec[tab]={off[sym],2,0,0,symoff,symsize,1,global,8,sizeof(Sym)};
    out[cmt]=0;
    for (unsigned j=1; j<attroff-cmt; ++j) out[cmt+j]=ident[j-1];
    for (unsigned j=0; j<sizeof(attrs); ++j) out[attroff+j]=attrs[j];
    for (unsigned j=attroff+sizeof(attrs); j<symoff; ++j) out[j]=0;
    for (unsigned j=stroff+len; j<shoff; ++j) out[j]=0;
    return shoff+shsize;
}
} // namespace a64_exports
