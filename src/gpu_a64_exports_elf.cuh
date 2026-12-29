#pragma once
#include "gpu_elf_format.cuh"
#include "gpu_a64_exports.cuh"

// LLVM ELF layout for paired PREL32 export records and used, byte-aligned
// .modinfo strings, with AArch64 PAC return signing and address significance.
// The caller owns Scratch in device memory. No per-record stack allocation.
namespace a64_exports {
struct Scratch {
    enum Name { Reloc, Ksym, Kflags, String, Namespace, Symbol, Flags, External, Stride };
    // Up to eleven fixed sections, and twelve shared names including
    // the filename and the data mapping symbol.
    static constexpr unsigned export_limit = (0xff00-1-11)/3;
    static constexpr unsigned shared_names = 12;
    static constexpr unsigned limit = 1u << 18;
    a64_layout::NameTable<limit> names;
    char pool[8u << 20];
    unsigned used;

    // The parser supplies spans, while NameTable expects terminated strings.
    __device__ bool add(const char* prefix, const char* src, Span s) {
        unsigned n=dev_strlen(prefix);
        if (!s.len || s.off>UINT32_MAX-s.len || uint64_t(n)+s.len+1>sizeof(pool)-used) return false;
        char* p=pool+used;
        for (unsigned j=0; j<n; ++j) p[j]=prefix[j];
        for (unsigned j=0; j<s.len; ++j) p[n+j]=src[s.off+j];
        p[n+s.len]=0;
        used+=n+s.len+1;
        unsigned id=names.add(p);
        return names.len[id]==n+s.len;
    }

    __device__ bool entry(const char* src, Span name) {
        if (!add(".rela___ksymtab+",src,name)) return false;
        // Both the target section and the undefined symbol are suffixes
        // of the relocation section. Still sort them to get LLVM's owner.
        const char* rela=names.text[names.count-1];
        names.add(rela+sizeof(".rela")-1);
        if (!add("___kflagstab+",src,name) || !add("__kstrtab_",src,name) ||
            !add("__kstrtabns_",src,name) || !add("__ksymtab_",src,name) ||
            !add("__flags_",src,name)) return false;
        names.add(rela+sizeof(".rela___ksymtab+")-1);
        return true;
    }
};

__device__ unsigned put_string(uint8_t* out, const char* src, Span s) {
    for (unsigned j=0; j<s.len; ++j) out[j]=src[s.off+j];
    out[s.len]=0;
    return s.len+1;
}

__device__ unsigned write(const Table& t, const char* filename, const char* ident,
                          uint8_t* out, unsigned cap, Scratch& tmp) {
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

    auto& names=tmp.names;
    tmp.used=names.count=0;
    unsigned file=names.add(filename), mapping=names.add("$d");
    unsigned str=names.add(".strtab"), text=names.add(".text"), note=names.add(".note.gnu.property");
    unsigned strings=n ? names.add("__ksymtab_strings") : 0;
    unsigned metadata=m ? names.add(".modinfo") : 0;
    unsigned producer=names.add(".comment"), stack=names.add(".note.GNU-stack");
    unsigned attr=names.add(".ARM.attributes"), sig=names.add(".llvm_addrsig"), sym=names.add(".symtab");
    unsigned entries=names.count;
    uint64_t strbytes=0, infobytes=0;
    for (unsigned i=0; i<n; ++i) {
        const auto& e=t.entries[i];
        if (e.flags>255 || e.ns.off>UINT32_MAX-e.ns.len || !tmp.entry(t.strings,e.name)) return 0;
        strbytes+=uint64_t(e.name.len)+e.ns.len+2;
    }
    unsigned info_names=names.count, sigsize=0;
    for (unsigned i=0; i<m; ++i) {
        const auto& info=t.info[i];
        if (info.value.off>UINT32_MAX-info.value.len || !tmp.add("",t.strings,info.name)) return 0;
        infobytes+=uint64_t(info.value.len)+1;
        unsigned id=first_info+i+(i!=0);
        do { ++sigsize; id>>=7; } while (id);
    }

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
    unsigned len=names.write((char*)out+stroff,cap-shsize-stroff,0,names.count,true);
    uint64_t shoff=(stroff+len+7)&~7ull;
    if (!len || shoff+shsize>cap) return 0;
    // Adjacent equal names in the sorted table would define a label
    // twice or resolve an intended external to a local definition.
    const auto* off=names.offset;
    for (unsigned i=1; i<names.count; ++i) {
        unsigned a=names.order[i-1], b=names.order[i];
        if (a>=entries && b>=entries && off[a]==off[b]) return 0;
    }

    auto* sec=(Section*)(out+shoff);
    auto* syms=(Sym*)(out+symoff);
    auto* rela=(Rela*)(out+rel);
    *(Elf64_Ehdr_Dev*)out={{0x7f,'E','L','F',2,1,1},1,183,1,0,0,shoff,0,64,0,0,64,(uint16_t)nsec,1};
    sec[0]={};
    sec[1]={off[str],3,0,0,stroff,len,0,0,1,0};
    sec[2]={off[text],1,6,0,64,0,0,0,4,0};
    sec[3]={off[note],7,2,0,64,sizeof(property),0,0,8,0};
    for (unsigned i=0; i<sizeof(property); ++i) out[64+i]=((const uint8_t*)property)[i];
    syms[0]={};
    syms[1]={off[file],4,0,0xfff1,0,0};
    syms[2]={off[mapping],0,0,3,0,0};
    unsigned local=3;
    if (n) {
        sec[4]={off[strings],1,0x32,0,base,strbytes,0,0,1,1};
        syms[local++]={0,3,0,4,0,0};
    }
    for (unsigned j=base+strbytes; j<modoff; ++j) out[j]=0;
    unsigned pos=0;
    for (unsigned i=0; i<n; ++i) {
        const auto& e=t.entries[i];
        const auto* name=off+entries+Scratch::Stride*i;
        uint16_t k=5+3*i, f=k+2;
        uint64_t rec=records+16*i;
        sec[k]={name[Scratch::Ksym],1,2,0,rec,12,0,0,4,0};
        sec[k+1]={name[Scratch::Reloc],4,0x40,0,rel+3*i*sizeof(Rela),3*sizeof(Rela),tab,k,8,sizeof(Rela)};
        sec[f]={name[Scratch::Kflags],1,2,0,rec+12,1,0,0,1,0};
        out[rec+12]=e.flags;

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

    if (m) sec[mod]={off[metadata],1,2,0,modoff,infobytes,0,0,1,0};
    pos=0;
    unsigned bytes=0;
    for (unsigned i=0; i<m; ++i) {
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
