#pragma once
#include "gpu_elf.cuh"
#include "gpu_a64_data_window.cuh"
#include "gpu_a64_addrsig.cuh"

// An opt-in ELF writer for comparing AArch64 objects with
// LLVM MC and GNU as. Input is the GPU's own ELF and symbol metadata. No
// reference object or assembler is involved in producing the output.
namespace a64_layout {
using Header = Elf64_Ehdr_Dev;
using Section = Elf64_Shdr_Dev;
using Symbol = Elf64_Sym_Dev;
using Rela = Elf64_Rela_Dev;
constexpr unsigned extra_bytes = 8192;
// Each split section can also have its own relocation section.
constexpr unsigned max_sec = 2 * MAX_CUSTOM_SECS_TU + 128, max_sym = 16384, max_names = max_sec + max_sym;

// AArch64 pools narrow strings in increasing initializer address
// order, interspersed with object pointers. Require one ABS64
// reference to the start of each string. Any interior pointer, embedded
// NUL, wide string, named object or code reference keeps the native pool.
struct LiteralPool {
    static constexpr unsigned limit=4096;
    uint16_t order[limit], slots[2*limit];
    unsigned offset[limit], count, size;
    uint16_t group[limit], begin[max_sec];
    const Rela* refs[limit];

    __device__ void sort(uint16_t* tmp, bool by_target) {
        for (unsigned w=1; w<count; w*=2) {
            for (unsigned lo=0; lo<count; lo+=2*w) {
                unsigned mid=lo+w<count ? lo+w : count;
                unsigned hi=mid+w<count ? mid+w : count;
                unsigned a=lo,b=mid;
                for (unsigned j=lo; j<hi; ++j) {
                    bool left=b==hi;
                    if (!left && a<mid) {
                        const auto& x=*refs[order[a]];
                        const auto& y=*refs[order[b]];
                        unsigned u=group[order[a]], v=group[order[b]];
                        left=by_target ? x.r_addend<=y.r_addend :
                             u!=v ? u<v : x.r_offset<=y.r_offset;
                    }
                    tmp[j]=left ? order[a++] : order[b++];
                }
            }
            for (unsigned i=0; i<count; ++i) order[i]=tmp[i];
        }
    }

    // LLVM places an anonymous narrow string pool before the globals
    // that first use it. Preserve each literal and every address into it.
    // Require one absolute pointer or one ADRP/ADD pair to the start
    // of each complete string. Return 2 for the ordinary pool position
    // following text, or the first initializer section for data-only use.
    __device__ __noinline__ unsigned llvm_owner(const uint8_t* src, const Section* in, unsigned n,
                                               const TuEnv& env, const Symbol* syms, unsigned ns,
                                               unsigned& code_section, unsigned& code_first) {
        if (!in[2].sh_size || ns<=2 || syms[2].st_info!=3 || syms[2].st_shndx!=2 ||
            !(env.compile_flags & CF_A64_OPT)) return 0;
        unsigned expected=0, owner=0, code_uses=0;
        const Rela* custom=nullptr;
        unsigned executable=0;
        for (unsigned i=0; i<env.num_data_relocs; ++i) {
            const auto& rec=env.data_relocs[i];
            if (rec.target_kind!=REL_RODATA) continue;
            if (rec.addend || ++expected>limit) return 0;
        }
        for (unsigned i=1; i<n; ++i) {
            if (in[i].sh_type!=4) continue;
            const auto* r=(const Rela*)(src+in[i].sh_offset);
            unsigned entries=in[i].sh_size/sizeof(Rela);
            for (unsigned j=0; j<entries; ++j) {
                const Rela& ref=r[j];
                if ((ref.r_info>>32)!=2) continue;
                unsigned k=in[i].sh_info;
                if (!k || k==2 || k>=n || count>=limit || in[k].sh_type!=1 ||
                    in[k].sh_size<8 || ref.r_offset>in[k].sh_size-8) return 0;
                if (in[k].sh_flags & 4) {
                    // Only accept the adjacent, register-matched page
                    // materialization emitted for anonymous addresses.
                    if (k!=1) {
                        unsigned c=k-SEC_FIRST_CUSTOM;
                        if (!(env.compile_flags & CF_KERNEL_MODEL) || c>=env.num_custom_secs ||
                            c>=env.max_custom_secs || !env.custom_secs[c].is_exec ||
                            env.custom_secs[c].asm_data || in[k].sh_flags!=6) return 0;
                        custom=&ref;
                        executable=k;
                    }
                    ++code_uses;
                    if ((unsigned)ref.r_info!=275 || (ref.r_offset&3) ||
                        ++j>=entries || r[j].r_info!=((2ull<<32)|277) ||
                        r[j].r_offset!=ref.r_offset+4 || r[j].r_addend!=ref.r_addend) return 0;
                    uint32_t words[2];
                    memcpy(words,src+in[k].sh_offset+ref.r_offset,sizeof(words));
                    unsigned rd=words[0]&31;
                    if (rd==31 || words[0]!=(0x90000000u|rd) ||
                        words[1]!=(0x91000000u|rd<<5|rd)) return 0;
                    owner=2;
                } else {
                    if ((unsigned)ref.r_info!=257 || !expected) return 0;
                    --expected;
                    if (!owner || k<owner) owner=k;
                }
                order[count]=count;
                refs[count++]=&ref;
            }
        }
        if (!count || expected || !complete_strings(src+in[2].sh_offset,in)) return 0;
        // Initializers are allocated before function literals. LLVM delays
        // private tables until use. If a global object precedes the function
        // or an alias can force early emission, keep the original order.
        if (custom && code_uses==1) {
            code_section=executable;
            if (refs[order[count-1]]!=custom || !custom->r_addend) return owner;
            if (env.num_syms>env.max_syms) return owner;
            for (unsigned i=0; i<env.num_syms; ++i)
                if (env.syms[i].is_alias) return owner;
            for (unsigned i=1; i<ns; ++i) {
                const auto& s=syms[i];
                if (s.st_shndx==executable && (s.st_info&15)==2) {
                    code_first=custom->r_addend;
                    break;
                }
                if (s.st_shndx && (s.st_info&15)==1 && (s.st_info>>4)) break;
            }
        }
        return owner;
    }

    // The native relocation list follows initializer parsing order,
    // which may differ from final placement after earlier declarations.
    // Reorder only disjoint ABS64 slots. Repack the strings only when
    // llvm_owner proved that this section owns every string reference.
    __device__ bool order_initializers(const uint8_t* src, const Section* in, unsigned ri,
                                       bool& strings) {
        unsigned expected=count;
        const Section& section=in[in[ri].sh_info];
        if (in[ri].sh_size>limit*sizeof(Rela) || in[ri].sh_size%sizeof(Rela) ||
            section.sh_size<8) return false;
        count=in[ri].sh_size/sizeof(Rela);
        unsigned literals=0;
        const auto* reloc=(const Rela*)(src+in[ri].sh_offset);
        for (unsigned i=0; i<count; ++i) {
            if ((uint32_t)reloc[i].r_info!=257 || reloc[i].r_offset>section.sh_size-8) return false;
            if ((reloc[i].r_info>>32)==2) ++literals;
            order[i]=i;
            group[i]=0;
            refs[i]=reloc+i;
        }
        sort(slots,false);
        strings=strings && literals==expected;
        if (strings) return pack(src+in[2].sh_offset,1);
        for (unsigned i=1; i<count; ++i)
            if (refs[order[i]]->r_offset<refs[order[i-1]]->r_offset+8) return false;
        return true;
    }

    __device__ bool complete_strings(const uint8_t* data, const Section* in) {
        // Prove each interval is exactly one NUL-terminated string.
        // The hash table is unused until both merge sorts have finished.
        sort(slots,true);
        unsigned end=0;
        for (unsigned i=0; i<count; ++i) {
            if ((refs[order[i]]->r_info>>32) != 2) continue;
            if (refs[order[i]]->r_addend!=end) return false;
            while (end<in[2].sh_size && data[end]) ++end;
            if (end==in[2].sh_size) return false;
            ++end;
        }
        return end==in[2].sh_size;
    }

    __device__ __noinline__ bool plan(const uint8_t* src, const Section* in, unsigned n,
                                      const TuEnv& env, const Symbol* syms, unsigned ns,
                                      const unsigned* sections, unsigned num_sections) {
        count=env.num_data_relocs;
        if (!count || count>limit || count>env.max_data_relocs || ns<=2 ||
            syms[2].st_info!=3 || syms[2].st_shndx!=2 ||
            !in[2].sh_size || !(env.compile_flags & CF_A64_OPT)) return false;
        unsigned literals=0;
        for (unsigned i=0; i<count; ++i) {
            const auto& rec=env.data_relocs[i];
            if (rec.target_kind!=REL_RODATA) continue;
            if (rec.addend) return false;
            ++literals;
        }
        if (!literals) return false;
        // Walk the final section order, which may differ from both the
        // declaration order and the order of the original relocation list.
        unsigned used=0;
        for (unsigned k=1; k<num_sections; ++k) {
            unsigned i=sections[k];
            if (in[i].sh_size && (in[i].sh_flags & 4)) return false;
            if (in[i].sh_type!=4 || !in[i].sh_size) continue;
            unsigned owner=in[i].sh_info;
            if (!owner || owner>=n || owner==2 || in[i].sh_size%sizeof(Rela) ||
                in[i].sh_size/sizeof(Rela)>count-used) return false;
            begin[i]=used;
            const auto* r=(const Rela*)(src+in[i].sh_offset);
            for (unsigned j=0; j<in[i].sh_size/sizeof(Rela); ++j) {
                if ((uint32_t)r[j].r_info!=257 || in[owner].sh_size<8 ||
                    r[j].r_offset>in[owner].sh_size-8) return false;
                if ((r[j].r_info>>32) == 2) {
                    if (!literals || (uint64_t)r[j].r_addend>=in[2].sh_size) return false;
                    --literals;
                }
                order[used]=used;
                group[used]=k;
                refs[used++]=r+j;
            }
        }
        if (used!=count || literals) return false;
        const auto* data=src+in[2].sh_offset;
        if (!complete_strings(data,in)) return false;
        sort(slots,false);
        return pack(data,8);
    }

    // Both layouts intern complete narrow literals by first use. The
    // GNU string section aligns each distinct string to eight bytes,
    // whereas LLVM packs them without intervening padding. Reuse the
    // merge scratch as a hash table with at most half its slots full.
    __device__ __noinline__ bool pack(const uint8_t* data, unsigned align) {
        static_assert((limit&(limit-1))==0, "hash capacity must fit the merge scratch");
        unsigned capacity=2;
        while (capacity<2*count) capacity*=2;
        for (unsigned i=0; i<capacity; ++i) slots[i]=0;
        size=0;
        for (unsigned i=0; i<count; ++i) {
            const auto& ref=*refs[order[i]];
            if (i && group[order[i-1]]==group[order[i]] &&
                ref.r_offset<refs[order[i-1]]->r_offset+8) return false;
            if ((ref.r_info>>32) != 2) continue;
            const auto* p=data+ref.r_addend;
            unsigned hash=2166136261u, len=0;
            while (p[len]) hash=(hash^p[len++])*16777619u;
            unsigned slot=hash&(capacity-1);
            while (slots[slot]) {
                unsigned prev=slots[slot]-1;
                const auto* q=data+refs[order[prev]]->r_addend;
                unsigned k=0;
                while (p[k] && p[k]==q[k]) ++k;
                if (p[k]==q[k]) { offset[i]=offset[prev]; break; }
                slot=(slot+1)&(capacity-1);
            }
            if (!slots[slot]) {
                slots[slot]=i+1;
                offset[i]=(size+align-1)&~(align-1);
                size=offset[i]+len+1;
            }
        }
        return true;
    }

    __device__ void write(const uint8_t* src, const Section* in, uint8_t* out) const {
        unsigned end=0;
        for (unsigned i=0; i<count; ++i) {
            if ((refs[order[i]]->r_info>>32) != 2 || offset[i]<end) continue;
            const auto* p=src+in[2].sh_offset+refs[order[i]]->r_addend;
            while (end<offset[i]) out[end++]=0;
            do { out[end++]=*p; } while (*p++);
        }
    }
};

struct Writer {
    LiteralPool pool;
    Section sec[max_sec];
    const uint8_t* copy_from[max_sec];
    Symbol sym[max_sym];
    unsigned old_sec[max_sec], new_sec[max_sec], new_sym[max_sym];
    bool needed[max_sym], significant[max_sym];
    static_assert(max_sec <= 65536 && max_sym <= 65536);
    uint16_t first_local[max_sec], first_global[max_sec], next_sym[max_sym];
    uint16_t first_rela[max_sec], next_rela[max_sec];
    unsigned nsec, nsym;
    NameTable<max_names> names;
    char file[256];
    char literal_section[256];

    // GCC places a private string next to its function when both are
    // split. Prove the whole pool is one narrow literal with exactly one
    // page-address pair. Named arrays and __func__ cannot be merged.
    __device__ __noinline__ bool function_literal(const uint8_t* src, const Section* in,
            const Symbol* syms, unsigned ns, unsigned n, const char* strings,
            const char* str, const TuEnv& env) {
        constexpr uint64_t required=CF_FUNC_SECTIONS|CF_A64_GNU|CF_A64_OPT;
        if ((env.compile_flags & required)!=required || env.num_top_asms || env.has_real_asm ||
            env.num_data_relocs || env.storage_exhausted || !env.first_narrow_literal ||
            in[2].sh_size!=env.first_narrow_literal || env.rodata_size!=in[2].sh_size ||
            in[2].sh_flags!=2 || in[2].sh_type!=1 || ns<=2 || syms[2].st_info!=3 ||
            syms[2].st_shndx!=2 || in[1].sh_size) return false;
        unsigned code=0;
        for (unsigned i=SEC_FIRST_CUSTOM; i<n; ++i) {
            if (in[i].sh_type!=1 || !(in[i].sh_flags&4) || !in[i].sh_size) continue;
            if (code || in[i].sh_flags!=6 || in[i].sh_size<8) return false;
            code=i;
        }
        if (!code) return false;
        unsigned fn=first_global[code] ? first_global[code] : first_local[code];
        if (!fn || next_sym[fn] || (first_global[code] && first_local[code]) ||
            (syms[fn].st_info&15)!=2 || syms[fn].st_value || syms[fn].st_size!=in[code].sh_size)
            return false;
        const char* text=strings+in[code].sh_name;
        unsigned len=dev_strlen(text);
        if (len<=6 || len+10>=sizeof(literal_section) || !dev_streq_cstr(text,6,".text.") ||
            !dev_streq_cstr(text+6,len-6,str+syms[fn].st_name)) return false;
        unsigned uses=0;
        for (unsigned i=1; i<n; ++i) {
            if (in[i].sh_type!=4) continue;
            if (in[i].sh_size%sizeof(Rela)) return false;
            const auto* r=(const Rela*)(src+in[i].sh_offset);
            for (unsigned j=0; j<in[i].sh_size/sizeof(Rela); ++j) {
                if ((r[j].r_info>>32)!=2) continue;
                if (in[i].sh_info!=code || r[j].r_addend || r[j].r_offset>in[code].sh_size-4 ||
                    (r[j].r_offset&3) || uses>=2 || unsigned(r[j].r_info)!=(uses ? 277u : 275u))
                    return false;
                ++uses;
            }
        }
        if (uses!=2) return false;
        const auto* data=src+in[2].sh_offset;
        if (data[in[2].sh_size-1]) return false;
        for (unsigned i=0; i+1<in[2].sh_size; ++i) if (!data[i]) return false;
        memcpy(literal_section,".rodata.",8);
        memcpy(literal_section+8,text+6,len-6);
        memcpy(literal_section+len+2,".str1.8",8);
        return true;
    }
    char patch_label[max_sec/2][10];

    __device__ unsigned section(const char* name, Section header, unsigned old = 0) {
        unsigned id = nsec++;
        sec[id] = header;
        sec[id].sh_name = names.add(name);
        old_sec[id] = old;
        if (old) new_sec[old] = id;
        return id;
    }

    __device__ void symbol(const char* name, Symbol s, unsigned old = 0) {
        if (old) new_sym[old] = nsym;
        s.st_name = name ? names.add(name) : UINT32_MAX;
        sym[nsym++] = s;
    }

    // A retained pointer can reserve its section before the shared
    // constants are packed. Recover the original alternating definitions
    // using staging offsets, independent of any earlier extern declarations.
    __device__ __noinline__ unsigned retained_constants(const uint8_t* src, const Section* in,
            const Symbol* syms, unsigned ns, unsigned shared, const TuEnv& env,
            const unsigned* sym_map) {
        if (!sym_map || first_local[shared] || !first_global[shared] ||
            env.num_cdata_items>env.max_cdata_items) return 0;
        unsigned k=0;
        for (unsigned i=SEC_FIRST_CUSTOM; i<shared; ++i) {
            if (new_sec[i]) continue; // already emitted module assembly
            if (k || in[i].sh_type!=1 || in[i].sh_flags!=3 || first_global[i] ||
                !first_local[i] || !first_rela[i] || next_rela[first_rela[i]]) return 0;
            k=i;
        }
        if (!k || in[k].sh_size<16 || in[k].sh_size%8 || in[k].sh_size>8ull*ns ||
            in[first_rela[k]].sh_size!=in[k].sh_size/8*sizeof(Rela)) return 0;
        // The name offsets are not needed until the final string-table pass.
        auto* offset=names.offset;
        for (unsigned j=0; j<ns; ++j) offset[j]=UINT32_MAX;
        for (unsigned i=0; i<env.num_cdata_items; ++i) {
            const auto& item=env.cdata_items[i];
            if (item.sym_id>=env.num_syms || item.sym_id>=env.max_syms) return 0;
            unsigned j=sym_map[item.sym_id];
            if (!j || j>=ns || offset[j]!=UINT32_MAX) return 0;
            offset[j]=item.data_off;
        }
        auto refs=(const Rela*)(src+in[first_rela[k]].sh_offset);
        unsigned l=first_local[k], g=first_global[shared];
        for (unsigned i=0; i<in[k].sh_size/8; ++i) {
            if (!l || !g || !significant[l] || syms[l].st_info!=1 ||
                syms[l].st_size!=8 || syms[l].st_value!=8*i || syms[g].st_info!=17 ||
                !syms[g].st_size || refs[i].r_offset!=8*i || refs[i].r_addend ||
                refs[i].r_info!=((uint64_t(g)<<32)|257) || offset[l]==UINT32_MAX ||
                offset[g]>=offset[l] || (next_sym[g] && offset[l]>=offset[next_sym[g]])) return 0;
            g=next_sym[g];
            l=next_sym[l];
        }
        return !l && !g ? k : 0;
    }

    // Order private callback pointers within block statics by field offset.
    // Require whole private functions and disjoint ABS64 slots. Designated
    // initializers may be written in any order.
    __device__ __noinline__ bool order_callbacks(const uint8_t* src, const Section* in,
            const Symbol* syms, unsigned first, unsigned ns, unsigned table, const unsigned* blocks,
            bool& reorder) {
        pool.count=0;
        bool direct=true;
        for (unsigned k=SEC_FIRST_CUSTOM; k<table; ++k) {
            unsigned ri=first_rela[k];
            if (!blocks[k] || !ri) continue;
            if (next_rela[ri] || in[k].sh_size<8 || in[ri].sh_size%sizeof(Rela) ||
                in[ri].sh_size/sizeof(Rela)>pool.limit-pool.count) return false;
            const auto* refs=(const Rela*)(src+in[ri].sh_offset);
            // Store one-based starts. Other relocation lists remain native.
            pool.begin[ri]=pool.count+1;
            for (unsigned i=0; i<in[ri].sh_size/sizeof(Rela); ++i) {
                const auto& r=refs[i];
                unsigned j=r.r_info>>32;
                if (uint32_t(r.r_info)!=257 || r.r_addend || r.r_offset>in[k].sh_size-8 ||
                    j>=first || syms[j].st_info!=2 || syms[j].st_value) return false;
                unsigned fn=syms[j].st_shndx;
                if (fn<SEC_FIRST_CUSTOM || fn>=table || in[fn].sh_type!=1 ||
                    in[fn].sh_flags!=6 || first_local[fn]!=j || next_sym[j] || first_global[fn] ||
                    !syms[j].st_size || syms[j].st_size!=in[fn].sh_size || new_sec[fn]) return false;
                // Wrappers with a single direct external call are visited
                // backwards. Constant-return callbacks keep declaration order.
                unsigned ci=first_rela[fn];
                if (!ci || next_rela[ci] || in[ci].sh_size!=sizeof(Rela)) direct=false;
                else {
                    const auto& call=*(const Rela*)(src+in[ci].sh_offset);
                    unsigned target=call.r_info>>32, type=call.r_info;
                    if ((type!=282 && type!=283) || call.r_addend || target<first ||
                        target>=ns || syms[target].st_shndx) direct=false;
                }
                unsigned n=pool.count++;
                pool.refs[n]=refs+i;
                pool.group[n]=k;
                pool.order[n]=n;
            }
        }
        if (!pool.count) return false;
        pool.sort(pool.slots,false);
        for (unsigned i=1; i<pool.count; ++i) {
            unsigned a=pool.order[i-1], b=pool.order[i];
            if (pool.group[a]==pool.group[b] && pool.refs[a]->r_offset+8>pool.refs[b]->r_offset)
                return false;
        }
        reorder=direct;
        return true;
    }

    // Native GNU unwind records share one 20-byte CIE. Move complete FDEs
    // with their functions, fixing the backwards CIE pointer and retaining a
    // permutation for PREL32. Shared text or unfamiliar CFI stays untouched.
    __device__ __noinline__ bool order_frames(const uint8_t* data, unsigned size, uint8_t* out,
            const Rela* refs, unsigned count, const Symbol* syms, unsigned ns, unsigned table) {
        if (!count || count>pool.limit || size<20 || *(const uint32_t*)data!=16) return false;
        auto* index=names.temp;
        for (unsigned i=0; i<nsec; ++i) index[i]=UINT32_MAX;
        unsigned pos=20;
        for (unsigned j=0; j<count; ++j) {
            const auto& r=refs[j];
            unsigned k=r.r_info>>32;
            if (k<SEC_FIRST_CUSTOM || k>=table || k>=ns || syms[k].st_info!=3 ||
                syms[k].st_shndx!=k || !new_sec[k] || index[new_sec[k]]!=UINT32_MAX ||
                uint32_t(r.r_info)!=261 || r.r_addend || r.r_offset!=pos+8 || size-pos<20) return false;
            const auto* fde=(const uint32_t*)(data+pos);
            if (fde[0]<16 || (fde[0]&3) || fde[0]>size-pos-4 || fde[1]!=pos+4) return false;
            index[new_sec[k]]=j;
            pos+=4+fde[0];
        }
        if (pos!=size) return false;
        memcpy(out,data,20);
        pos=20;
        unsigned used=0;
        for (unsigned i=1; i<nsec; ++i) {
            unsigned j=index[i];
            if (j==UINT32_MAX) continue;
            const auto* fde=data+refs[j].r_offset-8;
            unsigned len=4+*(const uint32_t*)fde;
            memcpy(out+pos,fde,len);
            *(uint32_t*)(out+pos+4)=pos+4;
            pool.slots[used++]=j;
            pos+=len;
        }
        return true;
    }

    __device__ unsigned emit(const uint8_t* src, uint8_t* dst, unsigned cap, const TuEnv& env, const char* path,
                             unsigned length, const A64LayoutOptions& opts, const uint32_t* sym_map) {
        const Header& h = *(const Header*)src;
        const Section* in = (const Section*)(src + h.e_shoff);
        if (h.e_shnum + 4u > max_sec) return 0;
        const char* strings = (const char*)src + in[h.e_shstrndx].sh_offset;
        unsigned table = 0;
        for (unsigned i = 1; i < h.e_shnum; ++i)
            if (in[i].sh_type == 2) table = i;
        if (!table) return 0;
        unsigned ns = in[table].sh_size / sizeof(Symbol);
        if (ns + 2 * h.e_shnum + 8 > max_sym) return 0;
        const Symbol* syms = (const Symbol*)(src + in[table].sh_offset);
        const char* str = (const char*)src + in[in[table].sh_link].sh_offset;
        bool llvm = opts.kind == 1;
        bool rust = llvm && env.rust_cgu;
        const char* file_name=file;
        if (rust) {
            if (!env.synth_names || env.rust_cgu>env.synth_used || env.synth_used>env.synth_cap) return 0;
            file_name=env.synth_names+env.rust_cgu-1;
        } else {
            unsigned start = length;
            while (start && path[start - 1] != '/') --start;
            if (length - start >= sizeof(file)) return 0;
            for (unsigned i = start; i < length; ++i) file[i - start] = path[i];
            file[length - start] = 0;
        }
        auto named = [&](unsigned i, const char* name) {
            const char* p = strings + in[i].sh_name;
            return dev_streq_cstr(p, dev_strlen(p), name);
        };
        auto module_asm = [&](unsigned i) {
            unsigned k=i-SEC_FIRST_CUSTOM;
            return (k<env.num_custom_secs && k<env.max_custom_secs && env.custom_secs[k].asm_data) ||
                   named(i,".export_symbol");
        };
        nsec = nsym = 1;
        Section st{0, 3, 0, 0, 0, 0, 0, 0, 1, 0};
        unsigned strtab = llvm ? section(".strtab", st) : 0;
        unsigned shstr = 0, tab = 0;
        // Reserve the three BFD table names before any input section.
        if (!llvm) {
            names.add(".symtab");
            names.add(".strtab");
            names.add(".shstrtab");
        }
        // Borrow merge scratch until the section and symbol orders are fixed.
        static_assert(2*max_sec<=max_names);
        unsigned* blocks=names.temp+max_sec;
        bool have_blocks=false, custom_code=false, address_argument=false;
        unsigned align[5] = {0, 4, 1, 1, 1};
        for (unsigned i = 0; i < env.num_syms && i < env.max_syms; ++i) {
            const SymRec& s = env.syms[i];
            if (s.kind==SYM_FUNC && s.is_defined && s.explicit_section) custom_code=true;
            if (s.kind != SYM_VAR || !s.is_defined) continue;
            // LLVM preserves the identity of every object named by
            // llvm.compiler.used, even without a relocation to it.
            if (s.is_referenced & REF_ADDRESS_ARG) address_argument=true;
            if (llvm && opts.addrsig && (s.used_object || (s.is_referenced & REF_ADDRESS_ARG))) {
                unsigned j = sym_map[i];
                if (j >= ns) return 0;
                if (j) significant[j] = true;
            }
            if (!llvm && s.function_static && s.section>=SEC_FIRST_CUSTOM && s.section<table &&
                s.linkage==LINK_STATIC && !s.is_tls && !s.explicit_section && !s.is_alias) {
                blocks[s.section]=1;
                have_blocks=true;
            }
            if (s.section < 2 || s.section > 4) continue;
            unsigned a = s.object_align;
            if (!a && s.type_id < env.num_types) a = env.types[s.type_id].align;
            if (a > align[s.section]) align[s.section] = a;
        }
        // Build stable per-section chains once. With -ffunction-sections
        // and -fdata-sections, rescanning all symbols and relocations for
        // each section made this pass quadratic even for small functions.
        const unsigned first_nonlocal = in[table].sh_info;
        if (!first_nonlocal || first_nonlocal > ns) return 0;
        for (unsigned j=ns; j-- > 1;) {
            unsigned i = syms[j].st_shndx;
            if (!i || i>=h.e_shnum || syms[j].st_info==3) continue;
            auto& head = j < first_nonlocal ? first_local[i] : first_global[i];
            next_sym[j] = head;
            head = j;
        }
        for (unsigned j=h.e_shnum; j-- > 1;) {
            if (in[j].sh_type!=4 || !in[j].sh_size) continue;
            unsigned i = in[j].sh_info;
            if (!i || i>=h.e_shnum) return 0;
            next_rela[j] = first_rela[i];
            first_rela[i] = j;
        }
        DataWindow data_window{};
        if (llvm && env.num_cdata_items && (env.compile_flags & CF_KERNEL_MODEL) &&
            !(env.compile_flags & (CF_A64_PIC | CF_DATA_SECTIONS | CF_A64_DWARF4)) && named(3,".data"))
            data_window=DataWindow::plan(src,in,h.e_shnum,syms,ns);
        bool anonymous = !first_local[2] && !first_global[2] && named(2,".rodata");
        bool split_literal=!llvm && anonymous && !custom_code &&
            function_literal(src,in,syms,ns,h.e_shnum,strings,str,env);
        unsigned code_section=0, code_first=0;
        unsigned owner = llvm && anonymous ?
            pool.llvm_owner(src,in,h.e_shnum,env,syms,ns,code_section,code_first) : 0;
        if (owner && (module_asm(owner) || named(owner,".note.GNU-stack"))) owner=0;
        bool ordered_tables=llvm && env.num_custom_secs==1 && env.max_custom_secs &&
                            env.custom_secs[0].ordered_tables;
        unsigned shared=0;
        if (llvm && (env.compile_flags & CF_KERNEL_MODEL) && !(env.compile_flags & CF_DATA_SECTIONS))
            for (unsigned i=SEC_FIRST_CUSTOM; i<table; ++i)
                if (in[i].sh_type==1 && in[i].sh_flags==2 &&
                    (named(i,".rodata") || (ordered_tables && i==SEC_FIRST_CUSTOM)) && !module_asm(i))
                    shared=i;
        unsigned descriptor=shared==SEC_FIRST_CUSTOM+1 && env.num_custom_secs==2 &&
                            env.max_custom_secs>=2 && env.custom_secs[1].nested_tables ?
                            SEC_FIRST_CUSTOM : 0;
        bool pointer_tables=shared==SEC_FIRST_CUSTOM && env.num_custom_secs==1 &&
                            env.max_custom_secs && env.custom_secs[0].pointer_tables &&
                            owner==shared && data_window.object;
        bool late_pool=pointer_tables || (ordered_tables && !env.num_compound_literals &&
                                         shared && owner==shared);
        // LLVM MC resolves absolute pointers to ordinary local definitions
        // through their section symbol. Keep the original symbol separately
        // for address significance, including nonzero offsets and addends.
        auto local_section = [&](unsigned i, const Rela& r) -> unsigned {
            unsigned j=r.r_info>>32;
            if (!j || j>=first_nonlocal) return 0;
            const auto& s=syms[j];
            unsigned k=s.st_shndx;
            if (!k || k>=table || k>=ns || syms[k].st_info!=3 || syms[k].st_shndx!=k) return 0;
            // A local function pointer denotes the entry, after any patch
            // prefix. Preserve that offset for both C pointers and .long
            // function - . in module assembly.
            unsigned type=r.r_info;
            if (rust && (type==275 || type==277) && s.st_info==2 &&
                in[k].sh_flags==6 && in[i].sh_flags==6) return k;
            if (llvm && (env.compile_flags & CF_KERNEL_MODEL) && s.st_info==2 &&
                in[k].sh_type==1 && in[k].sh_flags==6 && in[i].sh_type==1 &&
                (in[i].sh_flags&~1ull)==2 && ((type==261 && module_asm(i)) || type==257))
                return k;
            if (!shared || (i!=shared && i!=descriptor && !(pointer_tables && i==SEC_DATA)) ||
                type!=257 || !((s.st_info==1 && (k==shared || j==data_window.object)) ||
                               (s.st_info==2 && k==1))) return 0;
            return k;
        };
        auto append = [&](unsigned i) {
            Section x = in[i];
            if (i==3 && data_window.object) x.sh_size=data_window.size;
            if (i < 5 && (!x.sh_size || i != 1)) x.sh_addralign = (!llvm && !x.sh_size) ? 1 : align[i];
            if (!llvm && x.sh_size && (x.sh_flags & 4) && (env.compile_flags & CF_A64_OPT3) &&
                !(env.compile_flags & (CF_ALIGN_4 | CF_ALIGN_8 | CF_ALIGN_16)) && x.sh_addralign < 32)
                x.sh_addralign = 32;
            // LLVM keeps pointer-bearing custom data writable for dynamic
            // relocation. Kernel objects resolve their pointers at link time.
            if (llvm && !(env.compile_flags & CF_KERNEL_MODEL) && i>=SEC_FIRST_CUSTOM &&
                first_rela[i] && x.sh_type==1 && x.sh_flags==2 &&
                (first_local[i] || first_global[i]) && !module_asm(i))
                x.sh_flags |= 1;
            const char* name = strings + x.sh_name;
            if ((owner || split_literal) && i==2) {
                name=split_literal ? literal_section : ".rodata.str1.1";
                x.sh_flags=0x32; // SHF_ALLOC | SHF_MERGE | SHF_STRINGS
                x.sh_addralign=split_literal ? 8 : 1;
                x.sh_entsize=1;
            }
            unsigned id = section(name, x, i);
            for (unsigned j = first_rela[i]; j; j = next_rela[j]) {
                unsigned ri = section(strings + in[j].sh_name, in[j], j);
                sec[ri].sh_info = id;
                const Rela* r = (const Rela*)(src + in[j].sh_offset);
                for (unsigned k = 0; k < in[j].sh_size / sizeof(Rela); ++k) {
                    unsigned target = r[k].r_info >> 32;
                    if (target < ns) {
                        needed[target] = true;
                        unsigned local=local_section(i,r[k]);
                        if (local) needed[local]=true;
                        // An assembler-only reference need not take the
                        // address in C. A separate addressable initializer
                        // will independently mark the same symbol.
                        if ((uint32_t)r[k].r_info == 257 && !(owner && target==2) && !module_asm(i) &&
                            !named(i,"__patchable_function_entries"))
                            significant[target] = true;
                    }
                }
            }
        };
        append(1);
        if (!llvm) {
            append(3);
            append(4);
        }
        for (unsigned i = 5; i < h.e_shnum; ++i)
            if (in[i].sh_type == 7) append(i);
        // Emit all Rust functions before the anonymous template pool.
        if (rust)
            for (unsigned i=SEC_FIRST_CUSTOM; i<table; ++i)
                if (in[i].sh_type==1 && in[i].sh_flags==6) append(i);
        // Module-level assembly precedes compiler-generated definitions.
        for (unsigned i = 5; i < h.e_shnum; ++i)
            if (module_asm(i)) append(i);
        // The native ELF groups patch sites by text section. LLVM MC
        // emits a link-order section and relocation for each site. Split
        // the primary group and one custom group, preferring the section
        // that owns the code reference to a mergeable literal pool.
        unsigned patch=0, sites=0, custom_patch=0, custom_sites=0, custom_text=0;
        if (llvm && (env.compile_flags & CF_A64_PATCH_4_2)) {
            unsigned primary=0, custom=0;
            for (unsigned i=5; i<h.e_shnum; ++i) {
                if (!named(i,"__patchable_function_entries") || in[i].sh_flags!=0x83) continue;
                unsigned k=in[i].sh_link;
                if (k==1) {
                    if (primary) return 0;
                    primary=i;
                } else if (k>=SEC_FIRST_CUSTOM && k<table && k<ns && in[k].sh_flags==6 &&
                           syms[k].st_info==3 && syms[k].st_shndx==k &&
                           (!code_section || k==code_section) && !custom) custom=i;
            }
            auto group = [&](unsigned i, unsigned& first, unsigned& count) {
                if (!i) return true;
                unsigned text=in[i].sh_link, ri=first_rela[i];
                count=in[i].sh_size/8;
                if (!count || !ri || next_rela[ri] || in[i].sh_size!=8ull*count ||
                    in[ri].sh_size!=sizeof(Rela)*count || count>max_sec/2 ||
                    sites+custom_sites>max_sec/2 ||
                    h.e_shnum+4+2*(sites+custom_sites-1)>max_sec ||
                    ns+2*h.e_shnum+8+2*(sites+custom_sites)>max_sym) return false;
                if (!new_sec[text]) append(text);
                first=nsec;
                const auto* rel=(const Rela*)(src+in[ri].sh_offset);
                for (unsigned k=0; k<count; ++k) {
                    if (rel[k].r_offset!=8*k || rel[k].r_info!=((uint64_t(text)<<32)|257) ||
                        (uint64_t)rel[k].r_addend>=in[text].sh_size) return false;
                    unsigned data=section(strings+in[i].sh_name,in[i],i);
                    unsigned refs=section(strings+in[ri].sh_name,in[ri],ri);
                    sec[data].sh_size=8;
                    sec[refs].sh_info=data;
                    sec[refs].sh_size=sizeof(Rela);
                }
                needed[text]=true;
                return true;
            };
            if (custom) custom_text=in[custom].sh_link;
            if (code_section && !group(custom,custom_patch,custom_sites)) return 0;
            if (!group(primary,patch,sites)) return 0;
            if (!code_section && !group(custom,custom_patch,custom_sites)) return 0;
        }
        // Inline alternatives switch sections while emitting the function,
        // before C data. Both PREL32 references use the primary text section
        // symbol, which MC creates when it opens .text at file start.
        bool text_alternatives=false;
        if (llvm && !custom_code && in[1].sh_size) {
            for (unsigned i=table+1; i<h.e_shnum; ++i) {
                unsigned ri=first_rela[i];
                if (new_sec[i] || !ri || next_rela[ri] || in[i].sh_type!=1 || in[i].sh_flags!=2 ||
                    !named(i,".altinstructions") || in[i].sh_size%12 ||
                    in[ri].sh_size!=in[i].sh_size/12*2*sizeof(Rela)) continue;
                const auto* refs=(const Rela*)(src+in[ri].sh_offset);
                bool primary=true;
                for (unsigned j=0; j<in[ri].sh_size/sizeof(Rela); ++j)
                    if (refs[j].r_info!=((1ull<<32)|261)) primary=false;
                if (primary) {
                    append(i);
                    text_alternatives=true;
                }
            }
        }
        if (code_section && !new_sec[code_section]) append(code_section);
        auto patch_group = [&](unsigned i) {
            if (patch && i>=patch && i<patch+2*sites) return patch;
            if (custom_patch && i>=custom_patch && i<custom_patch+2*custom_sites) return custom_patch;
            return 0u;
        };
        // GCC emits optimized data objects in reverse definition
        // order after code. Restrict reordering to separate object sections,
        // leaving pools, custom sections and their relocations intact.
        bool reverse_data = !llvm && (env.compile_flags & CF_A64_OPT) &&
                            (env.compile_flags & CF_DATA_SECTIONS);
        auto split_object = [&](unsigned i) {
            if (!reverse_data || i<5 || in[i].sh_type!=1) return false;
            unsigned object = first_global[i] ? first_global[i] : first_local[i];
            if (!object) return false;
            const Symbol& s = syms[object];
            if ((s.st_info & 15)!=1 || s.st_value || s.st_size!=in[i].sh_size) return false;
            const char* name = strings + in[i].sh_name;
            unsigned len=dev_strlen(name), suffix=dev_strlen(str+s.st_name);
            if (suffix>=len || !dev_streq_cstr(name+len-suffix,suffix,str+s.st_name)) return false;
            unsigned prefix=len-suffix;
            return dev_streq_cstr(name,prefix,".rodata.") ||
                   (first_rela[i] && (dev_streq_cstr(name,prefix,".data.rel.ro.local.") ||
                                      dev_streq_cstr(name,prefix,".data.rel.ro.") ||
                                      dev_streq_cstr(name,prefix,".data.rel.local.") ||
                                      dev_streq_cstr(name,prefix,".data.rel.")));
        };
        // A block static has its own split section even for plain writable
        // or zero-initialized storage, which has no initializer relocations.
        auto block_object = [&](unsigned i) {
            if (!reverse_data || i<SEC_FIRST_CUSTOM || !blocks[i]) return false;
            unsigned j=first_local[i];
            return j && !next_sym[j] && !first_global[i] && syms[j].st_info==1 &&
                   !syms[j].st_value && syms[j].st_size==in[i].sh_size &&
                   (in[i].sh_type==1 || in[i].sh_type==8) && (in[i].sh_flags&~1ull)==2 &&
                   !module_asm(i);
        };
        // A private object referenced solely by a retained initializer is
        // materialized when that initializer is evaluated. Delay only a
        // whole single-object section, never part of a shared pool.
        unsigned deferred[5]={};
        unsigned first_use[5]={};
        bool have_deferred=false;
        if (llvm && !anonymous && (env.compile_flags & CF_KERNEL_MODEL)) {
            for (unsigned k=2; k<=4; ++k) {
                unsigned j=first_local[k];
                if (!j || first_global[k] || next_sym[j] || first_rela[k] || needed[j] ||
                    significant[j] || syms[j].st_info!=1 || syms[j].st_value ||
                    !in[k].sh_size || syms[j].st_size!=in[k].sh_size || k>=ns ||
                    syms[k].st_info!=3 || syms[k].st_shndx!=k || needed[k] ||
                    (in[k].sh_flags & ~3ull)) continue;
                unsigned source=0;
                bool valid=true;
                for (unsigned ri=1; ri<h.e_shnum && valid; ++ri) {
                    if (in[ri].sh_type!=4) continue;
                    unsigned i=in[ri].sh_info;
                    const auto* rel=(const Rela*)(src+in[ri].sh_offset);
                    for (unsigned r=0; r<in[ri].sh_size/sizeof(Rela); ++r) {
                        unsigned target=rel[r].r_info>>32;
                        if (target!=j && target!=k) continue;
                        if (target!=j || (uint32_t)rel[r].r_info!=257 ||
                            i<SEC_FIRST_CUSTOM || i>=h.e_shnum || new_sec[i] || in[i].sh_type!=1 ||
                            (in[i].sh_flags & 4) || !first_local[i] || first_global[i] ||
                            next_sym[first_local[i]] || !significant[first_local[i]] ||
                            (source && source!=i)) { valid=false; break; }
                        if (!source) first_use[k]=r;
                        source=i;
                    }
                }
                if (valid && source) {
                    deferred[k]=source;
                    have_deferred=true;
                }
            }
        }
        auto retained_pointer = [&](unsigned k, unsigned target) {
            unsigned j=first_local[k], ri=first_rela[k];
            if (!j || first_global[k] || next_sym[j] || !significant[j] || syms[j].st_info!=1 ||
                syms[j].st_value || syms[j].st_size!=8 || in[k].sh_type!=1 || in[k].sh_flags!=3 ||
                in[k].sh_size!=8 || module_asm(k) || !ri || next_rela[ri] ||
                in[ri].sh_size!=sizeof(Rela)) return false;
            const auto& r=*(const Rela*)(src+in[ri].sh_offset);
            return !r.r_offset && !r.r_addend && r.r_info==((uint64_t(target)<<32)|257);
        };
        unsigned zero=first_global[4];
        // A retained initializer preceding a custom function can
        // materialize a tentative definition before the function's
        // string literal. Require a single pointer to the entire BSS
        // object and a pool used exclusively by this code section.
        unsigned before_literal=0;
        if (owner==2 && code_section && pool.count==1 && !in[1].sh_size &&
            !in[3].sh_size && zero && !first_local[4] && !next_sym[zero] &&
            !syms[zero].st_value && syms[zero].st_info==17 && syms[zero].st_size==in[4].sh_size) {
            for (unsigned k=SEC_FIRST_CUSTOM; k<code_section; ++k)
                if (retained_pointer(k,zero)) before_literal=k;
        }
        // LLVM materializes an unreferenced tentative definition at
        // end of file. Keep a referenced BSS object at its first use,
        // including references through the section symbol.
        bool late_bss=llvm && (env.compile_flags & CF_KERNEL_MODEL) &&
            !in[1].sh_size && in[4].sh_type==8 && in[4].sh_size && zero &&
            !first_local[4] && !next_sym[zero] && !first_rela[4] &&
            !significant[zero] && !needed[zero] && !needed[4] &&
            syms[zero].st_info==17 && !syms[zero].st_value &&
            (syms[zero].st_size==in[4].sh_size ||
             (syms[zero].st_size && syms[zero].st_size<in[4].sh_size &&
              align[4] && !(align[4] & (align[4]-1)) &&
              in[4].sh_size%align[4]==0 && in[4].sh_size-syms[zero].st_size<align[4]));
        if (late_bss) {
            for (unsigned i=SEC_FIRST_CUSTOM; i<h.e_shnum && late_bss; ++i) {
                if (in[i].sh_flags & 4) late_bss=false;
                if (in[i].sh_type!=4) continue;
                const auto* refs=(const Rela*)(src+in[i].sh_offset);
                for (unsigned j=0; j<in[i].sh_size/sizeof(Rela); ++j) {
                    unsigned target=refs[j].r_info>>32;
                    if (target==zero || target==4) { late_bss=false; break; }
                }
            }
        }
        // Direct constant dependencies precede the public writable descriptor.
        if (descriptor) append(shared);
        // A retained pointer to a constant descriptor can reserve a
        // custom section before the read-only initializer pool is packed.
        // LLVM emits the descriptor and its pool before the pointer. A
        // private padded record after the descriptor is address-significant
        // only after the retained pointer has been materialized.
        unsigned retained=0, alternating=0;
        if (shared && owner==shared && !descriptor && !pointer_tables && !in[1].sh_size) {
            alternating=retained_constants(src,in,syms,ns,shared,env,sym_map);
            if (alternating) retained=alternating;
            unsigned g=first_global[shared], local=first_local[shared];
            if (g && !next_sym[g] && syms[g].st_info==17 && !syms[g].st_value &&
                local && !next_sym[local] && syms[local].st_info==1 &&
                syms[local].st_value>=syms[g].st_size && syms[local].st_size>=8 &&
                syms[local].st_value+syms[local].st_size==in[shared].sh_size) {
                const auto* end=src+in[shared].sh_offset+in[shared].sh_size;
                bool padded=true;
                for (unsigned i=1; i<=8; ++i) padded&=end[-int(i)]==0;
                for (unsigned k=SEC_FIRST_CUSTOM; padded && k<shared; ++k) {
                    if (retained_pointer(k,g)) {
                        retained=k;
                        break;
                    }
                }
            }
        }
        // A writable callback may be defined between retained pointers in
        // one custom section. The ELF symbol partitions lose that order,
        // but the original initializer offsets survive section packing.
        // Recognize a single complete pointer table spanning the callback.
        unsigned resume=0;
        auto callback_table = [&]() -> unsigned {
            unsigned g=data_window.object, ri=first_rela[SEC_DATA];
            if (!g || !sym_map || data_window.size!=8 || syms[g].st_info!=17 || !ri || next_rela[ri] ||
                in[ri].sh_size!=sizeof(Rela) || shared || custom_patch || !in[1].sh_size ||
                env.num_cdata_items>env.max_cdata_items) return 0;
            const auto& ref=*(const Rela*)(src+in[ri].sh_offset);
            if (ref.r_offset!=data_window.begin || ref.r_addend || local_section(SEC_DATA,ref)!=1)
                return 0;
            unsigned section=0, next=0, offset=0, end=0, returning=0;
            for (unsigned i=0; i<env.num_cdata_items; ++i) {
                const auto& item=env.cdata_items[i];
                unsigned k=SEC_FIRST_CUSTOM+item.sec_idx;
                if (k>=table || item.sec_idx>=env.num_custom_secs || item.sec_idx>=env.max_custom_secs)
                    return 0;
                if (module_asm(k)) continue;
                if (!section) {
                    if (first_global[k] || in[k].sh_type!=1 || in[k].sh_flags!=3 ||
                        item.data_off>=data_window.begin || new_sec[k]) return 0;
                    section=k;
                    next=first_local[k];
                }
                unsigned id=item.sym_id;
                if (section!=k || !next || item.size!=8 || item.sec_off!=offset ||
                    item.data_off<end || uint64_t(item.data_off)+8>in[SEC_DATA].sh_size ||
                    id>=env.num_syms || id>=env.max_syms || !env.syms[id].used_object ||
                    sym_map[id]!=next || syms[next].st_info!=1 ||
                    syms[next].st_value!=offset || syms[next].st_size!=8) return 0;
                end=item.data_off+8;
                if (end>data_window.begin) {
                    if (item.data_off<data_window.begin+8) return 0;
                    if (!returning) returning=next;
                }
                offset+=8;
                next=next_sym[next];
            }
            ri=first_rela[section];
            if (!returning || next || in[section].sh_size!=offset || !ri || next_rela[ri] ||
                in[ri].sh_size!=sizeof(Rela)*(offset/8)) return 0;
            const auto* ptr=(const Rela*)(src+in[ri].sh_offset);
            for (unsigned i=0; i<offset/8; ++i) {
                unsigned target=ptr[i].r_info>>32;
                if (ptr[i].r_offset!=8*i || ptr[i].r_addend || uint32_t(ptr[i].r_info)!=257 ||
                    target>=ns || (target!=g && (syms[target].st_shndx!=1 || syms[target].st_info!=18)))
                    return 0;
            }
            resume=returning;
            return section;
        };
        unsigned callbacks=callback_table();
        bool local_callbacks=false, reorder_callbacks=false;
        if (reverse_data && have_blocks && !custom_code && (env.compile_flags & CF_FUNC_SECTIONS) &&
            !(env.compile_flags & (CF_A64_PATCH_4_2 | CF_A64_DWARF4)) &&
            !env.num_top_asms && !env.has_real_asm && env.num_data_relocs) {
            for (unsigned k=SEC_FIRST_CUSTOM; k<table; ++k)
                if (blocks[k] && !block_object(k)) blocks[k]=0;
            local_callbacks=order_callbacks(src,in,syms,first_nonlocal,ns,table,blocks,reorder_callbacks);
        }
        if (reorder_callbacks) {
            // Collect unique targets in forward order, then visit backwards.
            // Repeated pointers do not move the first occurrence.
            auto* seen=names.offset;
            for (unsigned i=0; i<table; ++i) seen[i]=0;
            for (unsigned i=0; i<pool.count;) {
                unsigned group=pool.group[pool.order[i]], count=0;
                do {
                    unsigned j=pool.refs[pool.order[i]]->r_info>>32;
                    unsigned k=syms[j].st_shndx;
                    if (!seen[k]) pool.slots[count++]=k;
                    seen[k]=1;
                } while (++i<pool.count && pool.group[pool.order[i]]==group);
                while (count) append(pool.slots[--count]);
            }
        }
        unsigned unwind = 0;
        for (unsigned i = 2; i < h.e_shnum; ++i) {
            if ((i<=4 && deferred[i]) || (i==4 && late_bss)) continue;
            if (have_deferred && i>=SEC_FIRST_CUSTOM) {
                for (;;) {
                    unsigned next=0;
                    for (unsigned k=2; k<=4; ++k)
                        if (deferred[k]==i && !new_sec[k] && (!next || first_use[k]<first_use[next])) next=k;
                    if (!next) break;
                    append(next);
                }
            }
            if (i==SEC_DATA && callbacks) append(callbacks);
            if (i==retained || ((owner>2 || before_literal) && i==2)) continue;
            if (owner>2 && i==owner && !late_pool) append(2);
            if (!llvm && i > table && named(i, ".eh_frame")) { unwind = i; continue; }
            if (new_sec[i] || named(i, ".note.GNU-stack") || (i <= 4 && !in[i].sh_size)) continue;
            if ((in[i].sh_type == 1 || in[i].sh_type == 8) && !split_object(i) && !block_object(i)) append(i);
            if (i==before_literal) append(2);
        }
        if (retained) append(retained);
        if (late_pool) append(2);
        if (late_bss) {
            append(4);
            // tu_alloc_aligned rounds both ends of the allocation. ELF
            // records the object's extent and its start alignment separately.
            sec[new_sec[4]].sh_size=syms[zero].st_size;
        }
        if (reverse_data) {
            // An extern declaration reserves a symbol before its actual
            // definition. Staging offsets preserve the definition order.
            // Name offsets and merge scratch are free until write_names.
            unsigned* definition=names.offset;
            unsigned* constants=names.temp;
            for (unsigned i=0; i<h.e_shnum; ++i) definition[i]=UINT32_MAX;
            if (env.num_cdata_items>env.max_cdata_items) return 0;
            for (unsigned i=0; i<env.num_cdata_items; ++i) {
                const auto& item=env.cdata_items[i];
                unsigned k=SEC_FIRST_CUSTOM+item.sec_idx;
                if (k<h.e_shnum) definition[k]=item.data_off;
            }
            unsigned count=0;
            for (unsigned i=h.e_shnum; i-- > 5;) {
                if (new_sec[i] || (!split_object(i) && !block_object(i))) continue;
                // Block statics follow file-scope declarations in the
                // native symbol list. Keep their reverse order across
                // staging arenas, including BSS with no data offset.
                if (blocks[i]) definition[i]=UINT32_MAX;
                unsigned j=count++;
                while (j && definition[constants[j-1]]<definition[i]) {
                    constants[j]=constants[j-1];
                    --j;
                }
                constants[j]=i;
            }
            // A compound literal is defined before its enclosing initializer
            // finishes, although its staging allocation follows the owner's.
            // In GCC's reversed order the owner must precede those children.
            // Reuse the now-dead sort keys for parent edges and a bounded path.
            if (env.num_compound_literals) {
                static_assert(2 * max_sec <= max_names);
                unsigned* parent=definition;
                unsigned* path=definition+max_sec;
                for (unsigned i=0; i<h.e_shnum; ++i) parent[i]=0;
                if (env.num_data_relocs>env.max_data_relocs) return 0;
                for (unsigned i=0; i<env.num_data_relocs; ++i) {
                    const auto& r=env.data_relocs[i];
                    if (r.target_kind!=REL_SYM || r.target_id>=env.num_syms ||
                        r.src_sec>=h.e_shnum || new_sec[r.src_sec]) continue;
                    const auto& sym=env.syms[r.target_id];
                    unsigned child=sym.section;
                    if (sym.compound_literal && child>=SEC_FIRST_CUSTOM && child<h.e_shnum &&
                        split_object(r.src_sec)) parent[child]=r.src_sec;
                }
                for (unsigned i=0; i<count; ++i) {
                    unsigned depth=0;
                    for (unsigned j=constants[i]; j && !new_sec[j]; j=parent[j]) {
                        if (depth==count) return 0;
                        path[depth++]=j;
                    }
                    while (depth) append(path[--depth]);
                }
            } else {
                for (unsigned i=0; i<count; ++i) append(constants[i]);
            }
        }
        bool pooled = !llvm && !local_callbacks && anonymous && new_sec[2] &&
                      pool.plan(src,in,h.e_shnum,env,syms,ns,old_sec,nsec);
        if (pooled) {
            auto& x=sec[new_sec[2]];
            names.text[x.sh_name]=".rodata.str1.8";
            names.len[x.sh_name]=dev_strlen(names.text[x.sh_name]);
            x.sh_flags=0x32;
            x.sh_addralign=8;
            x.sh_entsize=1;
            x.sh_size=pool.size;
        }
        unsigned ordered=shared ? first_rela[shared] : 0;
        bool repack=shared && owner==shared;
        if (!ordered || next_rela[ordered] || !pool.order_initializers(src,in,ordered,repack)) {
            ordered=0;
            repack=false;
        }
        if (repack) sec[new_sec[2]].sh_size=pool.size;
        auto relocation = [&](unsigned old, unsigned index) -> const Rela& {
            if (local_callbacks && pool.begin[old]) return *pool.refs[pool.order[pool.begin[old]-1+index]];
            if (pooled || (ordered && old==ordered)) return *pool.refs[pool.order[pool.begin[old]+index]];
            return ((const Rela*)(src+in[old].sh_offset))[index];
        };
        unsigned comment = section(".comment", {0, 1, 0x30, 0, 0, dev_strlen(opts.ident) + 2u, 0, 0, 1, 1});
        unsigned stack = section(".note.GNU-stack", {0, 1, 0, 0, 0, 0, 0, 0, 1, 0});
        if (unwind) append(unwind);
        const char attrs[] = "A\x23\0\0\0"
                             "aeabi_feature_and_bits\0\1\0\0\0\1\0\2";
        unsigned old_attr = 0;
        for (unsigned i = 5; i < h.e_shnum; ++i)
            if (in[i].sh_type == 0x70000003) old_attr = i;
        unsigned attr = 0;
        if (!llvm || old_attr)
            attr = section(".ARM.attributes", {0, 0x70000003, 0, 0, 0, sizeof(attrs), 0, 0, 1, 0}, old_attr);
        unsigned sig = 0;
        if (llvm && opts.addrsig) sig = section(".llvm_addrsig", {0, 0x6fff4c03, 0x80000000, 0, 0, 0, 0, 0, 1, 0});
        if (llvm) {
            tab = section(".symtab", in[table]);
            shstr = strtab;
        } else {
            tab = nsec++;
            sec[tab] = in[table];
            sec[tab].sh_name = 0;
            strtab = nsec++;
            sec[strtab] = st;
            sec[strtab].sh_name = 1;
            shstr = nsec++;
            sec[shstr] = st;
            sec[shstr].sh_name = 2;
        }
        // LLVM emits local data symbols in definition order even when
        // declarations switch back to a previous section. Link subsequent
        // objects after the most recently introduced section's first
        // object. Keep each symbol's own section index.
        if (ordered_tables || descriptor || pointer_tables) {
            // Rebuild the chain in packing order. When a variant record
            // follows a writable descriptor, its first use is after that
            // descriptor's mapping symbol.
            if (!shared || env.num_cdata_items>env.max_cdata_items || env.num_cdata_items<2) return 0;
            unsigned head=0;
            for (unsigned i=env.num_cdata_items; i-- > 0;) {
                unsigned id=env.cdata_items[i].sym_id;
                if (id>=env.num_syms || id>=env.max_syms) return 0;
                unsigned j=sym_map[id];
                if (!j || j>=ns) return 0;
                if (j>=first_nonlocal) {
                    if (descriptor && i+1<env.num_cdata_items &&
                        env.syms[env.cdata_items[i+1].sym_id].variant_array) {
                        first_local[descriptor]=head;
                        head=0;
                    }
                    continue;
                }
                if (syms[j].st_shndx!=shared || syms[j].st_info!=1) return 0;
                next_sym[j]=head;
                head=j;
            }
            first_local[shared]=head;
        } else if (llvm) {
            // A global-only section also introduces a mapping symbol. The
            // custom initializer list preserves order across the local and
            // global partitions of the ELF symbol table. Defer the next
            // returning local until after that mapping symbol.
            unsigned* after=names.offset;
            for (unsigned j=0; j<first_nonlocal; ++j) after[j]=0;
            unsigned pending=0;
            if (env.num_cdata_items>env.max_cdata_items) return 0;
            for (unsigned i=0; i<env.num_cdata_items; ++i) {
                const auto& item=env.cdata_items[i];
                unsigned k=SEC_FIRST_CUSTOM+item.sec_idx;
                if (k>=h.e_shnum || !new_sec[k] || !item.size ||
                    item.sym_id>=env.num_syms || item.sym_id>=env.max_syms ||
                    in[k].sh_type!=1 || (in[k].sh_flags & 4) || module_asm(k)) continue;
                unsigned j=sym_map[item.sym_id];
                if (!j || j>=ns || syms[j].st_shndx!=k) continue;
                if (j<first_nonlocal) {
                    if (first_local[k]!=j && pending && new_sec[pending]>new_sec[k]) after[j]=pending;
                    pending=0;
                } else if (!first_local[k] && first_global[k]==j && !syms[j].st_value) pending=k;
            }
            if (callbacks) after[resume]=SEC_DATA;
            // Assembly and C globals are emitted in separate passes even
            // when their declarations are interleaved in the source.
            unsigned last[2]={};
            for (unsigned j=1; j<first_nonlocal; ++j) {
                unsigned k=syms[j].st_shndx;
                if (!k || k>=h.e_shnum || !new_sec[k] || syms[j].st_info==3 ||
                    (in[k].sh_flags & 4) || in[k].sh_type==7 || named(k,".export_symbol")) continue;
                unsigned& previous=last[module_asm(k)];
                if (after[j] && !first_local[after[j]]) first_local[after[j]]=j;
                else if (first_local[k]!=j && previous) next_sym[previous]=j;
                next_sym[j]=0;
                previous=j;
            }
        }
        // Both assemblers intern a local object at first instruction use
        // and resolve ADRP/ADD through its section. On GNU targets limit
        // this to whole split objects, excluding TLS and mergeable pools.
        auto page_section = [&](const Rela& r) -> unsigned {
            unsigned j=r.r_info>>32, type=r.r_info;
            if ((type!=275 && type!=277) || j>=first_nonlocal || syms[j].st_info!=1)
                return 0;
            unsigned k=syms[j].st_shndx;
            if (!k || k>=table || k>=ns || syms[k].st_info!=3 ||
                syms[k].st_shndx!=k || !new_sec[k]) return 0;
            if (data_window.object==j) return k;
            if (llvm) return in[k].sh_type==1 && in[k].sh_flags==2 ? k : 0;
            if (!reverse_data || k<SEC_FIRST_CUSTOM || module_asm(k) ||
                (in[k].sh_type!=1 && in[k].sh_type!=8) || (in[k].sh_flags & ~1ull)!=2 ||
                first_local[k]!=j || next_sym[j] || first_global[k] ||
                syms[j].st_value || syms[j].st_size!=in[k].sh_size) return 0;
            return k;
        };
        unsigned section_names = names.count;
        symbol(file_name, {0, 4, 0, 0xfff1, 0, 0});
        if (patch || text_alternatives || (rust && needed[1])) symbol(nullptr,{0,3,0,(uint16_t)new_sec[1],0,0},1);
        // LLVM emits module assembly and its mapping symbols before
        // function bodies. Section numbering still starts with .text.
        for (unsigned pass = 0; pass < (llvm ? 3u : 1u); ++pass)
        for (unsigned pos = llvm ? 2 : 1; pos < comment; ++pos) {
            unsigned i=pos;
            if (pass==1 && custom_patch && code_section) {
                if (pos==new_sec[1]) i=new_sec[custom_text];
                else if (pos==new_sec[custom_text]) i=new_sec[1];
            }
            unsigned old = old_sec[i];
            if (llvm) {
                unsigned phase = (sec[i].sh_type == 7 || module_asm(old)) ? 0 :
                                 (sec[i].sh_flags & 4) ? 1 : 2;
                if (pass != phase) continue;
            }
            if (sec[i].sh_type == 4 || patch_group(i)) continue;
            // Relocations within a text section are in instruction order.
            // Consume each once, before the mapping symbol of the patch
            // entry for its function (or at the end of unpatched text).
            unsigned ri=first_rela[old], cursor=0;
            auto code_constants = [&](uint64_t end) {
                if ((!llvm && !reverse_data) || !(sec[i].sh_flags & 4)) return;
                while (ri) {
                    const auto* refs=(const Rela*)(src+in[ri].sh_offset);
                    while (cursor<in[ri].sh_size/sizeof(Rela)) {
                        const auto& r=refs[cursor];
                        if (r.r_offset>=end) return;
                        ++cursor;
                        unsigned k=page_section(r);
                        if (!k) continue;
                        needed[k]=true;
                        unsigned j=r.r_info>>32;
                        if (new_sym[j]) continue;
                        Symbol s=syms[j];
                        s.st_shndx=new_sec[k];
                        symbol(str+s.st_name,s,j);
                    }
                    ri=next_rela[ri];
                    cursor=0;
                }
            };
            unsigned group=old==1 ? patch : old==custom_text ? custom_patch : 0;
            if (group) {
                unsigned count=old==1 ? sites : custom_sites;
                unsigned base=old==1 ? (code_section ? custom_sites : 0) : (code_section ? 0 : sites);
                const auto* rel=(const Rela*)(src+in[old_sec[group+1]].sh_offset);
                unsigned fn=first_local[old];
                if (old!=1 && !new_sym[old])
                    symbol(nullptr,{0,3,0,(uint16_t)i,0,0},old);
                for (unsigned k=0; k<count; ++k) {
                    // A local function's label precedes its patch site.
                    if (fn && syms[fn].st_info==2 && syms[fn].st_value==uint64_t(rel[k].r_addend)+8) {
                        Symbol s=syms[fn];
                        s.st_shndx=i;
                        if (!new_sym[fn]) symbol(str+s.st_name,s,fn);
                        fn=next_sym[fn];
                    }
                    char* end=patch_label[base+k]+sizeof(patch_label[0]);
                    *--end=0;
                    unsigned value=base+k;
                    do { *--end='0'+value%10; value/=10; } while (value);
                    *--end='p'; *--end='m'; *--end='t'; *--end='L'; *--end='.';
                    symbol(end,{0,0,0,(uint16_t)i,(uint64_t)rel[k].r_addend,0});
                    if (!k) symbol("$x",{0,0,0,(uint16_t)i,0,0});
                    code_constants(k+1<count ? (uint64_t)rel[k+1].r_addend : sec[i].sh_size);
                    symbol("$d",{0,0,0,(uint16_t)(group+2*k),0,0});
                }
            }
            unsigned section_sym = old < table && syms[old].st_info == 3 ? old : 0;
            if (env.compile_flags & CF_A64_DWARF4)
                for (unsigned j=table; j<table+2; ++j)
                    if (syms[j].st_shndx == old) section_sym = j;
            bool delayed_section=old>=2 && old<=4 && deferred[old];
            // In shared data the label at offset zero comes before the
            // section and mapping symbols. Further labels are interned at
            // first use, even for forward references to later definitions.
            bool first_in_window=old==3 && data_window.object && first_local[old]==data_window.object;
            if (((shared && old==shared && first_local[old] && !syms[first_local[old]].st_value) ||
                 (first_in_window && needed[old])) && syms[first_local[old]].st_shndx==old &&
                !new_sym[first_local[old]]) {
                unsigned j=first_local[old];
                Symbol s=syms[j];
                s.st_shndx=i;
                symbol(str+s.st_name,s,j);
            }
            if (!llvm || (!delayed_section && section_sym && needed[section_sym] && !new_sym[section_sym]))
                symbol(nullptr, {0, 3, 0, (uint16_t)i, 0, 0}, section_sym);
            bool mapped = group!=0;
            // GAS creates the code mapping symbol at alignment, before the
            // .type directive for a private function in its own section.
            unsigned fn=first_local[old];
            if (!llvm && (env.compile_flags & CF_FUNC_SECTIONS) && old>=SEC_FIRST_CUSTOM &&
                sec[i].sh_size && !module_asm(old) &&
                sec[i].sh_flags==6 && fn && !next_sym[fn] && !first_global[old] &&
                syms[fn].st_info==2 && !syms[fn].st_value && syms[fn].st_size==sec[i].sh_size) {
                symbol("$x",{0,0,0,(uint16_t)i,0,0});
                mapped=true;
            }
            if (llvm && sec[i].sh_size && ((shared && old==shared) ||
                (first_local[old] && syms[first_local[old]].st_shndx!=old))) {
                symbol("$d", {0,0,0,(uint16_t)i,0,0});
                mapped=true;
            }
            unsigned use=0;
            for (unsigned j = first_local[old]; j; j = next_sym[j]) {
                if (ordered && old==shared && syms[j].st_shndx==shared) {
                    while (use<pool.count && relocation(ordered,use).r_offset<syms[j].st_value) {
                        const auto& ref=relocation(ordered,use++);
                        unsigned target=ref.r_info>>32;
                        if (local_section(shared,ref)!=shared || new_sym[target]) continue;
                        Symbol s=syms[target];
                        s.st_shndx=i;
                        symbol(str+s.st_name,s,target);
                    }
                }
                if (new_sym[j]) continue;
                Symbol s = syms[j];
                s.st_shndx = new_sec[s.st_shndx];
                if (named(old, ".export_symbol")) {
                    s.st_info = 0;
                    s.st_size = 0;
                }
                symbol(str + s.st_name, s, j);
                if (delayed_section && j==first_local[old])
                    symbol(nullptr, {0,3,0,(uint16_t)i,0,0}, section_sym);
                if (llvm && !mapped && sec[i].sh_size && !s.st_value) {
                    symbol(sec[i].sh_flags & 4 ? "$x" : "$d", {0, 0, 0, (uint16_t)i, 0, 0});
                    mapped = true;
                }
            }
            if (sec[i].sh_size && !mapped) {
                // For byte-aligned strings GNU as emits no mapping
                // symbol for the string directive itself. A trailing
                // zero-fill directive starts a data mapping at its offset.
                unsigned offset=0;
                if (!llvm && sec[i].sh_addralign==1 && split_object(old)) {
                    const uint8_t* data=src+in[old].sh_offset;
                    unsigned end=in[old].sh_size;
                    while (end && !data[end-1]) --end;
                    if (end) offset=end+(end<in[old].sh_size);
                }
                if (offset<sec[i].sh_size)
                    symbol(sec[i].sh_flags & 4 ? "$x" : "$d", {0, 0, 0, (uint16_t)i, offset, 0});
            }
            // Intern the writable table's local targets at first use.
            // Their definitions can follow in a different packing order.
            if (pointer_tables && old==SEC_DATA) {
                unsigned id=first_rela[old];
                if (!id || next_rela[id]) return 0;
                for (unsigned k=0; k<in[id].sh_size/sizeof(Rela); ++k) {
                    const auto& ref=relocation(id,k);
                    if (local_section(old,ref)!=shared) return 0;
                    unsigned j=ref.r_info>>32;
                    if (new_sym[j]) continue;
                    Symbol s=syms[j];
                    s.st_shndx=new_sec[shared];
                    symbol(str+s.st_name,s,j);
                }
            }
            if (!group) code_constants(sec[i].sh_size);
            // MC interns a local label on first use in module assembly,
            // even when its definition belongs to a later text section.
            if (llvm && module_asm(old)) {
                for (unsigned id=first_rela[old]; id; id=next_rela[id]) {
                    const auto* refs=(const Rela*)(src+in[id].sh_offset);
                    for (unsigned k=0; k<in[id].sh_size/sizeof(Rela); ++k) {
                        const auto& r=refs[k];
                        unsigned target=local_section(old,r);
                        unsigned j=r.r_info>>32;
                        if (!target || new_sym[j] || syms[j].st_info!=2) continue;
                        Symbol s=syms[j];
                        s.st_shndx=new_sec[target];
                        symbol(str+s.st_name,s,j);
                    }
                }
            }
            // GNU as interns the local object name at its first use,
            // even when the referenced array is defined later.
            if (!llvm && sec[i+1].sh_type==4) {
                for (unsigned k=0; k<sec[i+1].sh_size/sizeof(Rela); ++k) {
                    const auto& ref=relocation(old_sec[i+1],k);
                    unsigned j = ref.r_info >> 32;
                    if (!j || j>=first_nonlocal || new_sym[j] || (uint32_t)ref.r_info!=257) continue;
                    Symbol s = syms[j];
                    if (s.st_info!=1 || s.st_shndx>=h.e_shnum || !split_object(s.st_shndx)) continue;
                    s.st_shndx = new_sec[s.st_shndx];
                    symbol(str+s.st_name,s,j);
                }
            }
        }
        if (llvm) {
            symbol("$d", {0, 0, 0, (uint16_t)comment, 0, 0});
            if (attr) symbol("$d", {0, 0, 0, (uint16_t)attr, 0, 0});
        } else {
            symbol(nullptr, {0, 3, 0, (uint16_t)stack, 0, 0});
            if (unwind) {
                auto eh = (uint16_t)new_sec[unwind];
                symbol("$d", {0, 0, 0, eh, 20, 0});
                symbol(nullptr, {0, 3, 0, eh, 0, 0});
            }
            symbol(nullptr, {0, 3, 0, (uint16_t)comment, 0, 0});
            symbol(nullptr, {0, 3, 0, (uint16_t)attr, 0, 0});
        }
        sec[tab].sh_info = nsym;
        unsigned object_refs=0;
        // LLVM first sees exported globals in module assembly. For
        // data-only units the assembler encounters an object's label
        // before any references in its initializer. Header declarations
        // alone do not fix the order of the undefined symbols.
        if (llvm) {
            auto intern = [&](unsigned j) {
                if (j>=ns) return false;
                if (j<first_nonlocal || new_sym[j]) return true;
                Symbol s=syms[j];
                if (s.st_shndx) {
                    if (s.st_shndx>=h.e_shnum || !new_sec[s.st_shndx]) return false;
                    s.st_shndx=new_sec[s.st_shndx];
                }
                symbol(str+s.st_name,s,j);
                return true;
            };
            bool data_only=true;
            for (unsigned i=2; i<comment; ++i) {
                unsigned old=old_sec[i];
                // In a Rust codegen unit, a private monomorphization can
                // reference an external before the first public definition.
                if (rust && (sec[i].sh_flags&4)) {
                    for (unsigned j=first_global[old]; j; j=next_sym[j])
                        if (!intern(j)) return 0;
                    for (unsigned ri=first_rela[old]; ri; ri=next_rela[ri]) {
                        const auto* refs=(const Rela*)(src+in[ri].sh_offset);
                        for (unsigned k=0; k<in[ri].sh_size/sizeof(Rela); ++k)
                            if (!intern(refs[k].r_info>>32)) return 0;
                    }
                }
                if ((sec[i].sh_flags & 4) && sec[i].sh_size) data_only=false;
                if (sec[i].sh_type!=4 || !module_asm(in[old].sh_info)) continue;
                const auto* rel=(const Rela*)(src+in[old].sh_offset);
                for (unsigned k=0; k<in[old].sh_size/sizeof(Rela); ++k)
                    if (!intern(rel[k].r_info>>32)) return 0;
            }
            // A single public wrapper defines its label before the
            // external callees, which appear in first-call order even
            // if the prototypes appeared in a different order.
            if (!custom_code && !env.num_top_asms && !first_local[1] &&
                first_global[1] && !next_sym[first_global[1]]) {
                unsigned ri=first_rela[1];
                if (ri && !next_rela[ri] && in[ri].sh_size && !(in[ri].sh_size%sizeof(Rela)) &&
                    !env.num_custom_secs && !in[2].sh_size && !in[3].sh_size && !in[4].sh_size) {
                    const auto* rel=(const Rela*)(src+in[ri].sh_offset);
                    unsigned count=in[ri].sh_size/sizeof(Rela);
                    bool calls=true;
                    for (unsigned i=0; i<count; ++i) {
                        unsigned j=rel[i].r_info>>32;
                        if (uint32_t(rel[i].r_info)!=283 || rel[i].r_addend || j<first_nonlocal ||
                            j>=ns || syms[j].st_shndx || (i && rel[i-1].r_offset>=rel[i].r_offset)) {
                            calls=false;
                            break;
                        }
                    }
                    if (calls) {
                        if (!intern(first_global[1])) return 0;
                        for (unsigned i=0; i<count; ++i)
                            if (!intern(rel[i].r_info>>32)) return 0;
                    }
                }
                // For a sole page-address pair, MC encounters the function
                // label before the public object, regardless of prototypes.
                if (ri && !next_rela[ri] && in[ri].sh_size==2*sizeof(Rela) &&
                    (env.compile_flags & CF_KERNEL_MODEL)) {
                    const auto* pair=(const Rela*)(src+in[ri].sh_offset);
                    unsigned target=pair[0].r_info>>32;
                    if (target>=first_nonlocal && target<ns && syms[target].st_info==17 &&
                        (syms[target].st_shndx==SEC_DATA || syms[target].st_shndx==SEC_BSS) &&
                        uint32_t(pair[0].r_info)==275 && pair[1].r_info==((uint64_t(target)<<32)|277) &&
                        pair[1].r_offset==pair[0].r_offset+4 && pair[1].r_addend==pair[0].r_addend) {
                        if (!intern(first_global[1]) || !intern(target)) return 0;
                        // A sole writable definition can refer to itself
                        // and imports. Intern the imports in field order.
                        unsigned data=first_rela[SEC_DATA];
                        if (target==first_global[SEC_DATA] && !next_sym[target] && !first_local[SEC_DATA] &&
                            data && !next_rela[data] && (data_window.object==target ||
                            (!syms[target].st_value && syms[target].st_size==in[SEC_DATA].sh_size))) {
                            const auto* refs=(const Rela*)(src+in[data].sh_offset);
                            unsigned count=in[data].sh_size/sizeof(Rela);
                            object_refs=data;
                            for (unsigned j=0; j<count; ++j) {
                                unsigned id=refs[j].r_info>>32;
                                if (uint32_t(refs[j].r_info)!=257 || id<first_nonlocal || id>=ns ||
                                    (id!=target && syms[id].st_shndx) ||
                                    (j && refs[j-1].r_offset>=refs[j].r_offset)) {
                                    object_refs=0;
                                    break;
                                }
                            }
                            if (object_refs) for (unsigned j=0; j<count; ++j)
                                if (!intern(refs[j].r_info>>32)) return 0;
                        }
                    }
                }
                if (address_argument && !intern(first_global[1])) return 0;
            }
            // Patch-site relocations only reference the section symbol,
            // as checked in group(). Other uses can intern labels early.
            if (in[1].sh_size && !first_rela[1] && first_global[1] && !custom_patch) {
                bool labels=true;
                for (unsigned k=2; k<h.e_shnum; ++k) {
                    if (!in[k].sh_size) continue;
                    if (in[k].sh_type==9 || (in[k].sh_type==4 &&
                        (!patch || k!=old_sec[patch+1])) || module_asm(k)) {
                        labels=false;
                        break;
                    }
                }
                if (labels && text_definitions(syms,ns,first_nonlocal,in[1].sh_size,
                                               names.temp,names.offset))
                    for (unsigned i=0; i<ns-first_nonlocal; ++i)
                        if (!intern(names.temp[i])) return 0;
            }
            // With a sole custom text section, its public function labels
            // precede the public objects even when declared after them.
            if (code_section && !in[1].sh_size)
                for (unsigned j=first_global[code_section]; j; j=next_sym[j])
                    if (!intern(j)) return 0;
            if (data_only && !env.num_cdata_items && new_sec[3] && (env.compile_flags & CF_KERNEL_MODEL) &&
                !(env.compile_flags & (CF_A64_PIC | CF_DATA_SECTIONS | CF_A64_DWARF4)) && named(3,".data") &&
                DataWindow::tables(in,h.e_shnum,syms,ns,first_nonlocal,align[3],names.temp,names.offset)) {
                data_window.begin=syms[names.temp[0]].st_value;
                sec[new_sec[3]].sh_size-=data_window.begin;
                for (unsigned i=0; i<ns-first_nonlocal; ++i) {
                    unsigned j=names.temp[i];
                    if (!intern(j)) return 0;
                    sym[new_sym[j]].st_value-=data_window.begin;
                }
            }
            if (data_only) {
                // Track the next initializer relocation in each section
                // even when the source switches back and forth.
                unsigned* cursor=names.temp;
                for (unsigned i=0; i<h.e_shnum; ++i) cursor[i]=0;
                for (unsigned i=0; i<env.num_cdata_items; ++i) {
                    const auto& item=env.cdata_items[i];
                    unsigned k=SEC_FIRST_CUSTOM+item.sec_idx;
                    if (k>=h.e_shnum || !new_sec[k] || item.sym_id>=env.num_syms ||
                        item.sym_id>=env.max_syms || module_asm(k)) continue;
                    unsigned j=sym_map[item.sym_id];
                    if (!j || j>=ns || syms[j].st_shndx!=k) continue;
                    if (!intern(j)) return 0;
                    unsigned id=first_rela[k];
                    if (!id) continue;
                    auto& pos=cursor[k];
                    while (pos<in[id].sh_size/sizeof(Rela) &&
                           relocation(id,pos).r_offset<syms[j].st_value+item.size) {
                        if (!intern(relocation(id,pos).r_info>>32)) return 0;
                        ++pos;
                    }
                }
            }
        }
        // GNU as interns undefined targets when their reference is first
        // encountered in the defining function, before later definitions.
        if (!llvm) {
            for (unsigned i = 1; i < comment; ++i) {
                if (!(sec[i].sh_flags & 4) && !split_object(old_sec[i])) continue;
                for (unsigned j = first_global[old_sec[i]]; j; j = next_sym[j]) {
                    Symbol s = syms[j];
                    s.st_shndx = i;
                    symbol(str + s.st_name, s, j);
                }
                if (sec[i+1].sh_type != 4) continue;
                for (unsigned k=0; k<sec[i+1].sh_size/sizeof(Rela); ++k) {
                    const auto& ref=relocation(old_sec[i+1],k);
                    unsigned j = ref.r_info >> 32;
                    if (j>=ns || j<in[table].sh_info || syms[j].st_shndx || new_sym[j]) continue;
                    symbol(str + syms[j].st_name, syms[j], j);
                }
            }
        }
        for (unsigned j = in[table].sh_info; j < ns; ++j) {
            if (new_sym[j]) continue;
            Symbol s = syms[j];
            if (s.st_shndx) {
                if (s.st_shndx >= h.e_shnum || !new_sec[s.st_shndx]) return 0;
                s.st_shndx = new_sec[s.st_shndx];
            }
            symbol(str + s.st_name, s, j);
        }
        if (data_window.object) {
            unsigned j=new_sym[data_window.object];
            if (!j || sym[j].st_shndx!=new_sec[3]) return 0;
            sym[j].st_value=0;
        }
        unsigned frame_rela=0;
        unsigned pos = sizeof(Header);
        auto reserve = [&](unsigned i) {
            Section& x = sec[i];
            unsigned a = x.sh_addralign;
            // BFD caps file padding at the ELF word size for relocatable output.
            if (!llvm && a > 8) a = 8;
            pos = (pos + a - 1) & ~(a - 1);
            x.sh_offset = pos;
            if (x.sh_type != 8) pos += x.sh_size;
            return pos <= cap;
        };
        for (unsigned i = 1; i <= (attr ? attr : stack); ++i) {
            Section& x = sec[i];
            if (i == strtab || x.sh_type == 4) continue;
            if (x.sh_link) {
                if (x.sh_link >= h.e_shnum || !new_sec[x.sh_link]) return 0;
                x.sh_link = new_sec[x.sh_link];
            }
            if (!reserve(i)) return 0;
            if (x.sh_type == 8) continue;
            uint8_t* out = dst + x.sh_offset;
            if (i == comment) {
                for (unsigned j = 1; j < x.sh_size; ++j)
                    out[j] = opts.ident[j - 1];
            } else if (reorder_callbacks && unwind && old_sec[i]==unwind && first_rela[unwind] &&
                       !next_rela[first_rela[unwind]]) {
                unsigned ri=first_rela[unwind];
                const auto* refs=(const Rela*)(src+in[ri].sh_offset);
                const auto* data=src+in[unwind].sh_offset;
                if (!(in[ri].sh_size%sizeof(Rela)) &&
                    order_frames(data,x.sh_size,out,refs,in[ri].sh_size/sizeof(Rela),syms,ns,table))
                    frame_rela=ri;
                else copy_from[i]=data;
            } else if (code_first && old_sec[i]==2) {
                auto data=src+in[2].sh_offset;
                unsigned tail=in[2].sh_size-code_first;
                memcpy(out,data+code_first,tail);
                memcpy(out+tail,data,code_first);
            } else if ((pooled || repack) && old_sec[i]==2) {
                pool.write(src,in,out);
            } else if (i == attr && !old_sec[i]) {
                for (unsigned j = 0; j < sizeof(attrs); ++j)
                    out[j] = attrs[j];
            } else {
                const uint8_t* data = src + in[old_sec[i]].sh_offset;
                if (old_sec[i]==3) data+=data_window.begin;
                if (unsigned site=patch_group(i)) data+=8*((i-site)/2);
                // Only unchanged payloads can be copied after all offsets
                // are final. Leave synthetic sections and relocations above
                // or below to their dedicated encoders.
                copy_from[i] = data;
            }
        }
        sec[tab].sh_size = nsym * sizeof(Symbol);
        sec[tab].sh_link = strtab;
        if (!reserve(tab)) return 0;
        auto write_names = [&](unsigned i, unsigned begin, unsigned end) {
            sec[i].sh_offset = pos;
            unsigned size = names.write((char*)dst + pos, cap - pos, begin, end, llvm);
            sec[i].sh_size = size;
            pos += size;
            return size != 0;
        };
        if (!llvm && !write_names(strtab, section_names, names.count)) return 0;
        for (unsigned i = 1; i < tab; ++i)
            if (sec[i].sh_type == 4) {
                if (!reserve(i)) return 0;
                sec[i].sh_link = tab;
                auto r = (const Rela*)(src + in[old_sec[i]].sh_offset);
                unsigned site=patch_group(i);
                if (site) r+=(i-site)/2;
                auto out = (Rela*)(dst + sec[i].sh_offset);
                bool frames=frame_rela && old_sec[i]==frame_rela;
                unsigned fde=20;
                for (unsigned j = 0; j < sec[i].sh_size / sizeof(Rela); ++j) {
                    const auto& ref = site ? r[j] : frames ? r[pool.slots[j]] : relocation(old_sec[i],j);
                    unsigned old = ref.r_info >> 32;
                    if (old >= ns || !new_sym[old]) return 0;
                    out[j] = ref;
                    if (frames) {
                        out[j].r_offset=fde+8;
                        fde+=4+*(const uint32_t*)(src+in[unwind].sh_offset+ref.r_offset-8);
                    }
                    if (in[old_sec[i]].sh_info==3) out[j].r_offset-=data_window.begin;
                    if (code_first && old==2)
                        out[j].r_addend=ref.r_addend==code_first ? 0 : ref.r_addend+in[2].sh_size-code_first;
                    else if ((pooled || (repack && old_sec[i]==ordered)) && old==2)
                        out[j].r_addend=pool.offset[pool.begin[old_sec[i]]+j];
                    unsigned local=local_section(in[old_sec[i]].sh_info,ref);
                    if (local) {
                        if (!new_sym[local]) return 0;
                        // A compacted writable object starts at offset zero.
                        // Keep an interior pointer's original relative addend.
                        if (old!=data_window.object)
                            out[j].r_addend=uint64_t(ref.r_addend)+syms[old].st_value;
                        old=local;
                    }
                    if (site) out[j].r_offset=0;
                    unsigned page=page_section(ref);
                    if (page && new_sym[page]) {
                        if (old!=data_window.object) out[j].r_addend+=syms[old].st_value;
                        old=page;
                    }
                    // Resolve local ABS64 references to single-object
                    // data sections through the section symbol. The
                    // predicate proves zero offset, preserving the addend.
                    unsigned target = syms[old].st_shndx;
                    if (target>=2 && target<=4 && deferred[target] && old==first_local[target] &&
                        (uint32_t)ref.r_info==257 && new_sym[target])
                        old=target;
                    else if (!llvm && (uint32_t)ref.r_info==257 && syms[old].st_info==1 &&
                        !syms[old].st_value && target<table && target<ns && split_object(target) &&
                        syms[target].st_info==3 && syms[target].st_shndx==target && new_sym[target])
                        old = target;
                    out[j].r_info = ((uint64_t)new_sym[old] << 32) | (uint32_t)ref.r_info;
                }
            }
        if (sig) {
            sec[sig].sh_link = tab;
            sec[sig].sh_offset = pos;
            // Write address-significant globals in final symbol order.
            // Section liveness is complete, so reuse its scratch bitmap.
            for (unsigned i=0; i<nsym; ++i) needed[i]=false;
            for (unsigned i=1; i<ns; ++i) {
                if (!significant[i]) continue;
                if (!new_sym[i] || new_sym[i]>=nsym) return 0;
                needed[new_sym[i]]=true;
            }
            auto address = [&](unsigned value) {
                if (!value || value>=nsym || !needed[value]) return true;
                if (pos+2>cap) return false;
                needed[value]=false;
                if (value >= 128) {
                    dst[pos++] = (value & 127) | 128;
                    value >>= 7;
                }
                dst[pos++] = value;
                return true;
            };
            // A page reference does not take the object's address. Its
            // initializer does, in field order, even for self references.
            if (object_refs) {
                const auto* refs=(const Rela*)(src+in[object_refs].sh_offset);
                for (unsigned j=0; j<in[object_refs].sh_size/sizeof(Rela); ++j)
                    if (!address(new_sym[refs[j].r_info>>32])) return 0;
            }
            // Fixed read-only records were packed in definition order.
            // Use the retained pointer relocation, since extern declarations
            // can put the native global symbols in a different order.
            if (llvm && env.num_custom_secs==2 && env.max_custom_secs>=2 &&
                env.custom_secs[0].retained_constants) {
                unsigned ri=first_rela[SEC_FIRST_CUSTOM], n=env.num_cdata_items;
                if (!ri || next_rela[ri] || !sym_map || n>env.max_cdata_items || n%2 ||
                    in[ri].sh_size!=sizeof(Rela)*(n/2)) return 0;
                auto refs=(const Rela*)(src+in[ri].sh_offset);
                for (unsigned i=0; i<n/2; ++i) {
                    unsigned id=env.cdata_items[2*i].sym_id;
                    if (id>=env.num_syms || id>=env.max_syms) return 0;
                    unsigned l=sym_map[id], g=refs[i].r_info>>32;
                    if (l>=ns || g>=ns || !significant[l] || !significant[g] ||
                        refs[i].r_offset!=8*i || refs[i].r_addend || uint32_t(refs[i].r_info)!=257 ||
                        syms[g].st_shndx!=SEC_RODATA || syms[l].st_value!=8*i ||
                        !address(new_sym[g]) || !address(new_sym[l])) return 0;
                }
            }
            if (alternating) {
                unsigned g=first_global[shared];
                for (unsigned l=first_local[alternating]; l; l=next_sym[l],g=next_sym[g])
                    if (!address(new_sym[g]) || !address(new_sym[l])) return 0;
            }
            if (callbacks) {
                // LLVM records function addresses in definition order,
                // then the three runs of globals in initializer order.
                unsigned l=first_local[1], g=first_global[1];
                while (l || g) {
                    unsigned& j=(!g || (l && syms[l].st_value<syms[g].st_value)) ? l : g;
                    if (!address(new_sym[j])) return 0;
                    j=next_sym[j];
                }
                for (unsigned j=first_local[callbacks]; j; j=next_sym[j])
                    if (!address(new_sym[j])) return 0;
                if (!address(new_sym[data_window.object])) return 0;
                for (unsigned j=resume; j; j=next_sym[j])
                    if (!address(new_sym[j])) return 0;
            }
            if (!have_deferred && !in[1].sh_size && first_global[4] && !first_local[4] &&
                (env.compile_flags & CF_KERNEL_MODEL)) {
                unsigned live=0;
                for (unsigned j=1; j<ns; ++j) live+=significant[j];
                for (unsigned k=SEC_FIRST_CUSTOM; k<table; ++k) {
                    unsigned ri=first_rela[k];
                    if (!ri || next_rela[ri] || first_global[k] || !first_local[k] ||
                        module_asm(k) || in[k].sh_type!=1 || in[k].sh_flags!=3 ||
                        in[k].sh_size!=4ull*live || in[ri].sh_size!=sizeof(Rela)*(live/2) ||
                        (live&1)) continue;
                    auto refs=(const Rela*)(src+in[ri].sh_offset);
                    unsigned j=first_local[k], g=first_global[4];
                    if (!retained_pairs(syms,ns,next_sym,significant,k,j,g,refs,live/2)) continue;
                    for (; j; j=next_sym[j],g=next_sym[g])
                        if (!address(new_sym[g]) || !address(new_sym[j])) return 0;
                    break;
                }
            }
            if (have_deferred) {
                // External declarations may be interleaved with the private
                // definitions at first use, before the initializer's label.
                for (unsigned i=sec[tab].sh_info; i<nsym; ++i)
                    if (sym[i].st_shndx && !address(i)) return 0;
                for (unsigned i=1; i<sec[tab].sh_info; ++i) {
                    for (unsigned k=2; k<=4; ++k) {
                        if (!deferred[k] || new_sym[first_local[k]]!=i) continue;
                        unsigned ri=first_rela[deferred[k]];
                        const auto* rel=(const Rela*)(src+in[ri].sh_offset);
                        for (unsigned r=0; r<in[ri].sh_size/sizeof(Rela); ++r) {
                            unsigned j=rel[r].r_info>>32;
                            if (j>=ns || !address(new_sym[j])) return 0;
                        }
                    }
                    if (!address(i)) return 0;
                }
            }
            // LLVM emits address-significant function declarations before
            // the public constant arrays referenced by nested records.
            if (descriptor && first_global[shared])
                for (unsigned i=sec[tab].sh_info; i<nsym; ++i)
                    if (!sym[i].st_shndx && !address(i)) return 0;
            for (unsigned i=sec[tab].sh_info; i<nsym; ++i) if (!address(i)) return 0;
            // Address significance follows the definitions, independent
            // of the order in which their names were first referenced.
            if (custom_patch) {
                // A module-assembly use may have interned a later function
                // first. The patch groups still follow definition order.
                unsigned order[2]={code_section ? custom_text : 1u, code_section ? 1u : custom_text};
                for (unsigned text : order)
                    for (unsigned j=first_local[text]; j; j=next_sym[j])
                        if (syms[j].st_info==2 && !address(new_sym[j])) return 0;
            }
            if (retained && !address(new_sym[first_local[retained]])) return 0;
            if (descriptor || pointer_tables || ordered_tables) {
                if (pointer_tables && !address(new_sym[data_window.object])) return 0;
                for (unsigned i=0; i<env.num_cdata_items; ++i) {
                    unsigned j=sym_map[env.cdata_items[i].sym_id];
                    if (j<first_nonlocal && !address(new_sym[j])) return 0;
                }
            } else if (shared) {
                for (unsigned j=1; j<first_nonlocal; ++j)
                    if (syms[j].st_info==2 && !address(new_sym[j])) return 0;
                for (unsigned j=1; j<first_nonlocal; ++j)
                    if (syms[j].st_shndx==shared && !address(new_sym[j])) return 0;
            }
            for (unsigned i=1; i<sec[tab].sh_info; ++i) if (!address(i)) return 0;
            sec[sig].sh_size = pos - sec[sig].sh_offset;
        }
        if (!write_names(shstr, 0, llvm ? names.count : section_names)) return 0;
        pos = (pos + 7) & ~7u;
        if (pos + nsec * sizeof(Section) > cap) return 0;
        auto result = (Header*)dst;
        *result = h;
        result->e_shoff = pos;
        result->e_shnum = nsec;
        result->e_shstrndx = shstr;
        for (unsigned i = 1; i < nsec; ++i) {
            sec[i].sh_name = names.offset[sec[i].sh_name];
            ((Section*)(dst + pos))[i] = sec[i];
        }
        for (unsigned i = 1; i < nsym; ++i) {
            sym[i].st_name = sym[i].st_name == UINT32_MAX ? 0 : names.offset[sym[i].st_name];
            ((Symbol*)(dst + sec[tab].sh_offset))[i] = sym[i];
        }
        return pos + nsec * sizeof(Section);
    }
};

// Keep the bounded per-worker tables in the GPU scan scratch arena.
// Reuse them across TUs so memory usage is independent of batch size.
__global__ void k_write(A64LayoutOptions opts, const TuDesc* tus, const TuEnv* envs, ElfOutputDesc* desc,
                        const uint8_t* src, uint8_t* dst, Writer* workers, unsigned count,
                        const uint32_t* sym_map, unsigned stride) {
    Writer& writer = workers[blockIdx.x];
    for (unsigned t=blockIdx.x; t<count; t+=gridDim.x) {
        for (unsigned i=threadIdx.x; i<sizeof(Writer)/4; i+=blockDim.x)
            ((uint32_t*)&writer)[i] = 0;
        __syncthreads();
        if (!threadIdx.x) {
            auto& d = desc[t];
            const auto& f = opts.files[tus[t].vfs_file_id];
            unsigned off = 2*d.out_off + t*extra_bytes;
            d.out_size = writer.emit(src+d.out_off, dst+off, 2*d.out_size + extra_bytes, envs[t],
                                     opts.paths + f.path_off, f.path_len, opts, sym_map + (size_t)t * stride);
            d.out_off = off;
        }
        __syncthreads();
        // The output ranges are disjoint. Split sections among warps and
        // use byte accesses even for packed and unaligned data.
        if (desc[t].out_size) {
            for (unsigned i=1+threadIdx.x/32; i<writer.nsec; i+=blockDim.x/32) {
                const uint8_t* data=writer.copy_from[i];
                if (!data) continue;
                const auto& s=writer.sec[i];
                uint8_t* out=dst+desc[t].out_off+s.sh_offset;
                for (unsigned j=threadIdx.x%32; j<s.sh_size; j+=32)
                    out[j]=data[j];
            }
        }
        __syncthreads();
    }
}
} // namespace a64_layout
