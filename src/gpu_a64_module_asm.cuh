#pragma once

// File-scope AArch64 data assembly. The declaration pass owns the TU while
// parsing. A failed statement invalidates the entire TU, including any records
// already emitted by earlier directives in the same string.
struct A64ModuleAsm {
    TuEnv& env;
    const char* src;
    const char* text;
    unsigned len, p;

    __device__ bool space() {
        unsigned start=p;
        while (p<len && (text[p]==' ' || text[p]=='\t' || text[p]=='\r')) ++p;
        return p!=start;
    }
    __device__ bool end_statement() {
        space();
        if (p==len) return true;
        if (text[p]!='\n' && text[p]!=';') return false;
        do { ++p; space(); } while (p<len && (text[p]=='\n' || text[p]==';'));
        return true;
    }
    __device__ bool take(const char* word) {
        unsigned i=p;
        for (; *word; ++word)
            if (i>=len || text[i++]!=*word) return false;
        p=i;
        return true;
    }
    __device__ bool quoted(unsigned& start, unsigned& size) {
        if (!take("\"")) return false;
        start=p;
        while (p<len && text[p]!='"') {
            if (text[p]=='\\' || (unsigned char)text[p]<32) return false;
            ++p;
        }
        size=p-start;
        return take("\"");
    }
    __device__ bool byte_value(unsigned& value) {
        unsigned base=(take("0x") || take("0X")) ? 16 : 10;
        unsigned start=p;
        value=0;
        while (p<len) {
            char c=text[p];
            unsigned d=c>='0' && c<='9' ? c-'0' :
                       c>='A' && c<='F' ? c-'A'+10 :
                       c>='a' && c<='f' ? c-'a'+10 : 16;
            if (d>=base) break;
            if (base==10 && p!=start && text[start]=='0') return false;
            value=value*base+d;
            if (value>255) return false;
            ++p;
        }
        return p!=start;
    }
    __device__ unsigned save(unsigned start, unsigned size) {
        unsigned off=tu_alloc_synth(env,size+1);
        if (off==UINT32_MAX) return off;
        for (unsigned i=0; i<size; ++i) env.synth_names[off+i]=text[start+i];
        env.synth_names[off+size]=0;
        return off | 0x80000000u;
    }
    __device__ int symbol(unsigned section) {
        if (p>=len || !is_ident_start_ch((unsigned char)text[p])) return -1;
        unsigned start=p++;
        while (p<len && (is_ident_cont_ch((unsigned char)text[p]) || text[p]=='.')) ++p;
        unsigned size=p-start;
        uint64_t hash=fnv1a_hash(text+start,size);
        int id=tu_find_sym(env,src,env.sym_hash,hash,text+start,size);
        if (id>=0) {
            const auto& s=env.syms[id];
            if (section || (s.kind!=SYM_VAR && s.kind!=SYM_FUNC) || s.is_tls || s.asm_name_len) return -1;
            return id;
        }
        SymRec s{};
        s.name_hash=hash;
        s.name_off=save(start,size);
        if (s.name_off==UINT32_MAX) return -1;
        s.name_len=size;
        s.kind=SYM_VAR;
        s.type_id=TID_U8;
        s.linkage=section ? LINK_STATIC : LINK_EXTERN;
        s.section=section;
        s.is_defined=s.retain_object=section!=0;
        return tu_add_sym(env,env.sym_hash,s);
    }
    __device__ bool record(uint16_t section, unsigned align, bool strings) {
        if (!env.cdata_items || env.num_cdata_items>=env.max_cdata_items) return false;
        int label=symbol(section);
        space();
        if (label<0 || !take(":")) return false;
        end_statement(); // A directive can also follow ':' on the same line.
        unsigned size=0, start=0, value=0, first=env.num_data_relocs;
        bool string=take(".asciz");
        if (string) {
            if (!space() || !quoted(start,size) || !end_statement()) return false;
            ++size;
        } else if (strings) return false;
        else if (take(".byte")) {
            if (!space() || !byte_value(value) || !end_statement()) return false;
            size=1;
        } else {
            while (take(".long")) {
                if (!space() || env.num_data_relocs>=env.max_data_relocs) return false;
                int target=symbol(0);
                space();
                if (target<0 || !take("-")) return false;
                space();
                if (!take(".") || !end_statement()) return false;
                env.data_relocs[env.num_data_relocs++] =
                    RelocRec{size,(unsigned)target,0,R_X86_64_PC32,REL_SYM,section,0};
                env.syms[target].is_referenced |= 4u;
                size+=4;
            }
            if (!size) return false;
        }
        unsigned off=tu_alloc_data(env,size,align);
        if (env.storage_exhausted) return false;
        for (unsigned i=0; i<size; ++i)
            env.data[off+i]=string && i+1<size ? (uint8_t)text[start+i] : (uint8_t)value;
        for (unsigned i=first; i<env.num_data_relocs; ++i) env.data_relocs[i].offset+=off;
        env.syms[label].val=off;
        env.cdata_items[env.num_cdata_items++] = CustomDataItem{
            (unsigned)label,off,size,align,0,(uint16_t)(section-SEC_FIRST_CUSTOM),{0,0}};
        return true;
    }
    __device__ bool parse() {
        end_statement();
        if (p==len) return false;
        while (p<len) {
            unsigned start, size;
            if (!take(".section") || !space() || !quoted(start,size) || !size) return false;
            // Dotted names include reserved ELF sections processed by the
            // layout writer. Keep those under their dedicated handlers.
            if (!is_ident_start_ch((unsigned char)text[start])) return false;
            space();
            if (!take(",")) return false;
            space();
            bool strings=take("\"aMS\",%progbits,1");
            if (!strings && !take("\"a\"")) return false;
            if (!end_statement()) return false;
            unsigned align=1;
            if (take(".balign")) {
                if (!space() || !byte_value(align) || !align || (align & (align-1)) ||
                    !end_statement()) return false;
            }
            unsigned name=save(start,size);
            if (name==UINT32_MAX) return false;
            uint16_t section=tu_get_or_add_custom_sec(env,src,name,size,false,true,false,align,true,strings);
            if (section<SEC_FIRST_CUSTOM) return false;
            do {
                if (!record(section,align,strings)) return false;
                align=1;
            } while (!take(".previous"));
            if (!end_statement()) return false;
        }
        return true;
    }
};

static __device__ __noinline__ bool try_emit_a64_module_asm_dev(
    TuEnv& env, const char* src, const char* text, unsigned len)
{
    return (env.compile_flags & CF_AARCH64) && A64ModuleAsm{env,src,text,len,0}.parse();
}
