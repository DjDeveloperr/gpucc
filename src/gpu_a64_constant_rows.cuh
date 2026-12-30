#pragma once

// LLVM replaces a nonzero aggregate initializer when it needs explicit
// padding. For a private array of such rows, its public descriptor and
// any row-local constants are then defined before the array itself.
static __device__ inline bool a64_row_padding(const TuEnv& env, const TypeRec& row, bool& padding,
                                               bool allow_union=false) {
    if (row.kind!=TY_STRUCT || !row.members_count || row.members_start>=env.num_fields ||
        row.members_count>env.num_fields-row.members_start) return false;
    unsigned end=0;
    padding=false;
    for (unsigned i=0; i<row.members_count; ++i) {
        const auto& f=env.fields[row.members_start+i];
        if (f.type_id>=env.num_types || f.bit_width || f.offset<end ||
            (f.is_anon && !(allow_union && env.types[f.type_id].kind==TY_UNION)) ||
            f.offset>=row.size || env.types[f.type_id].size>row.size-f.offset) return false;
        if (end<f.offset) padding=true;
        end=f.offset+env.types[f.type_id].size;
    }
    padding|=end<row.size;
    return true;
}

// LLVM's anonymous strings and compound literals have distinct base
// names but share a suffix counter when a base has already been used.
static __device__ inline void a64_literal_label(TuEnv& env, SymRec& s, unsigned suffix) {
    char* dst=env.synth_names+(s.name_off & 0x7fffffffu);
    const char prefix[]=".compoundliteral";
    unsigned len=sizeof(prefix)-1;
    for (unsigned i=0; i<len; ++i) dst[i]=prefix[i];
    if (suffix) {
        dst[len++]='.';
        unsigned digits=1;
        for (unsigned v=suffix; v>=10; v/=10) ++digits;
        len+=digits;
        for (unsigned j=1; j<=digits; ++j) {
            dst[len-j]='0'+suffix%10;
            suffix/=10;
        }
    }
    dst[len]=0;
    s.name_len=len;
    s.name_hash=fnv1a_hash(dst,len);
}

// With two private arrays, the dense records retain their original
// initializer position. Only the array needing explicit padding is
// replaced after its public descriptor. Require one label per padded row
// and direct descriptor references to both tables.
static __device__ inline void a64_order_mixed_rows(TuEnv& env) {
    auto* items=env.cdata_items;
    unsigned dense=3, padded=3, stride=0, label=UINT32_MAX;
    for (unsigned i=0; i<3; ++i) {
        const auto& it=items[i];
        const auto& s=env.syms[it.sym_id];
        const auto& t=env.types[s.type_id];
        if (s.is_alias || s.is_tls || s.used_object || s.explicit_section ||
            s.compound_literal || t.size!=it.size) return;
        if (!i) {
            if (s.linkage!=LINK_GLOBAL || it.size<16) return;
            continue;
        }
        if (t.kind!=TY_ARRAY || t.base>=env.num_types || it.data_off+it.size>items[0].data_off ||
            (i==2 && items[1].data_off+items[1].size>it.data_off)) return;
        const auto& row=env.types[t.base];
        bool pad=false;
        if (!row.size || it.size%row.size || !a64_row_padding(env,row,pad,true)) return;
        if (pad) {
            padded=i;
            stride=row.size;
            for (unsigned j=0; j<row.members_count; ++j) {
                const auto& f=env.fields[row.members_start+j];
                const auto& type=env.types[f.type_id];
                if (type.kind!=TY_PTR) continue;
                if (label!=UINT32_MAX || type.size!=8 || type.base>=env.num_types ||
                    env.types[type.base].size!=1) return;
                label=f.offset;
            }
        } else {
            for (unsigned j=0; j<row.members_count; ++j)
                if (!ty_is_int(env.types[env.fields[row.members_start+j].type_id])) return;
            if (a64_zero_data(env.data+it.data_off,it.size)) return;
            dense=i;
        }
    }
    if (dense==3 || padded==3 || label==UINT32_MAX || env.num_data_relocs>256) return;
    const auto& owner=items[0];
    const auto& rows=items[padded];
    unsigned labels=0, row_refs=0, dense_refs=0;
    for (unsigned i=0; i<env.num_data_relocs; ++i) {
        const auto& r=env.data_relocs[i];
        if (r.src_sec!=SEC_FIRST_CUSTOM || r.type_hi || r.type!=R_X86_64_64 || r.addend ||
            r.offset%8) return;
        for (unsigned j=0; j<i; ++j) if (env.data_relocs[j].offset==r.offset) return;
        if (r.target_kind==REL_RODATA) {
            if (r.target_id>=env.rodata_size || r.offset<rows.data_off ||
                r.offset-rows.data_off>=rows.size || (r.offset-rows.data_off)%stride!=label) return;
            ++labels;
        } else if (r.target_kind!=REL_SYM || r.target_id>=env.num_syms ||
                   r.offset<owner.data_off || r.offset-owner.data_off>owner.size-8) return;
        else if (r.target_id==rows.sym_id) ++row_refs;
        else if (r.target_id==items[dense].sym_id) ++dense_refs;
        else if (env.syms[r.target_id].is_defined || env.syms[r.target_id].linkage!=LINK_EXTERN) return;
    }
    if (labels!=rows.size/stride || row_refs!=1 || dense_refs!=1) return;
    CustomDataItem pub=owner, table=rows;
    items[0]=items[dense];
    items[1]=pub;
    items[2]=table;
    env.custom_secs[0].ordered_tables=1;
}

static __device__ inline void a64_order_constant_rows(TuEnv& env) {
    unsigned n=env.num_cdata_items;
    bool mixed=n==3 && !env.num_compound_literals;
    if (env.num_custom_secs!=1 || n<2 || n>env.max_cdata_items || !env.rodata_size ||
        (!mixed && n-2!=env.num_compound_literals) || env.num_data_relocs>4096) return;
    auto& sec=env.custom_secs[0];
    if (sec.is_write || sec.is_exec || sec.is_nobits || sec.is_tls || sec.asm_data || sec.merge_strings) return;
    bool nested=n>2;
    unsigned pub=n, table=n;
    unsigned name_capacity=sizeof(".compoundliteral.");
    for (unsigned v=env.num_data_relocs; v>=10; v/=10) ++name_capacity;
    auto* items=env.cdata_items;
    for (unsigned i=0; i<n; ++i) {
        auto& it=items[i];
        if (it.sec_idx || it.sym_id>=env.num_syms || !it.size ||
            it.data_off>env.data_size || it.size>env.data_size-it.data_off) return;
        const auto& s=env.syms[it.sym_id];
        if (s.kind!=SYM_VAR || !s.is_defined || !s.read_only || s.retain_object || s.is_weak ||
            s.type_id>=env.num_types || s.section!=SEC_FIRST_CUSTOM || s.val!=it.data_off) return;
        if (s.linkage==LINK_GLOBAL) {
            if (pub!=n || s.compound_literal || env.types[s.type_id].kind!=TY_STRUCT || it.size<8) return;
            pub=i;
        } else if (s.linkage!=LINK_STATIC) return;
        else if (!s.compound_literal) {
            if (!mixed && table!=n) return;
            table=i;
        } else {
            // Only generated, TU-private names have spare storage. Reserve
            // room for a suffix up to the relocation count before renaming.
            unsigned off=s.name_off & 0x7fffffffu;
            if (!(s.name_off & 0x80000000u) || env.synth_used>env.synth_cap || off>=env.synth_used ||
                s.name_len>=env.synth_used-off || s.name_len<name_capacity) return;
        }
    }
    if (pub==n || table==n) return;
    if (mixed) return a64_order_mixed_rows(env);
    auto& owner=items[pub];
    auto& rows=items[table];
    const auto& array=env.types[env.syms[rows.sym_id].type_id];
    if (array.kind!=TY_ARRAY || array.base>=env.num_types || array.size!=rows.size) return;
    const auto& row=env.types[array.base];
    bool padded=false;
    if (row.size<8 || !a64_row_padding(env,row,padded) || rows.size%row.size) return;
    unsigned count=rows.size/row.size;
    if (nested && (!padded || row.size<16 || count!=(n-2)/2 || n!=2+2*count ||
                   uint64_t(n)*env.num_data_relocs>MAX_CDATA_ITEMS_TU*16u)) return;
    if (env.num_data_relocs!=(nested ? 3*count+2 : count+1)) return;
    unsigned strings=0, links=0, labels=0;
    for (unsigned i=0; i<env.num_data_relocs; ++i) {
        const auto& r=env.data_relocs[i];
        if (r.src_sec!=SEC_FIRST_CUSTOM || r.type_hi || r.type!=R_X86_64_64 || r.addend) return;
        if (r.target_kind==REL_RODATA) {
            if (r.target_id>=env.rodata_size) return;
            // Duplicate strings can be folded and no longer consume
            // distinct LLVM suffixes. Do not rename literals in that case.
            if (nested) {
                for (unsigned j=0; j<i; ++j) {
                    const auto& other=env.data_relocs[j];
                    if (other.target_kind!=REL_RODATA) continue;
                    unsigned a=r.target_id, b=other.target_id;
                    while (a<env.rodata_size && b<env.rodata_size && env.rodata[a]==env.rodata[b]) {
                        if (!env.rodata[a]) return;
                        ++a;
                        ++b;
                    }
                    if (a==env.rodata_size || b==env.rodata_size) return;
                }
            }
            if (r.offset==owner.data_off) ++labels;
            else {
                if (r.offset<rows.data_off || r.offset-rows.data_off>=rows.size ||
                    (r.offset-rows.data_off)%row.size) return;
                ++strings;
            }
        } else if (r.target_kind!=REL_SYM || r.target_id>=env.num_syms) return;
        else if (r.target_id==rows.sym_id) {
            if (r.offset<owner.data_off || r.offset-owner.data_off>owner.size-8) return;
            ++links;
        } else if (!nested || !env.syms[r.target_id].compound_literal) return;
    }
    if (strings!=count || links!=1 || labels!=unsigned(nested)) return;
    if (nested) {
        // Require one complete chain per row: row -> padded struct ->
        // scalar array. Validate every edge before changing any names.
        for (unsigned i=0; i<n; ++i) items[i].sec_off=UINT32_MAX;
        for (unsigned i=0; i<env.num_data_relocs; ++i) {
            const auto& r=env.data_relocs[i];
            if (r.target_kind!=REL_SYM || r.offset<rows.data_off || r.offset-rows.data_off>=rows.size) continue;
            unsigned pos=r.offset-rows.data_off;
            if (pos%row.size!=8) return;
            unsigned id=r.target_id;
            for (unsigned depth=0; depth<2; ++depth) {
                unsigned j=0;
                while (j<n && items[j].sym_id!=id) ++j;
                if (j==n || !env.syms[id].compound_literal || items[j].sec_off!=UINT32_MAX) return;
                auto& it=items[j];
                const auto& t=env.types[env.syms[id].type_id];
                it.sec_off=2*(pos/row.size)+2-depth;
                if (depth) {
                    if (!a64_dense_integer_table(env,it,env.syms[id])) return;
                } else {
                    bool pad=false;
                    if (!a64_row_padding(env,t,pad) || !pad || it.size<8) return;
                    unsigned k=0;
                    while (k<env.num_data_relocs && env.data_relocs[k].offset!=it.data_off) ++k;
                    if (k==env.num_data_relocs || env.data_relocs[k].target_kind!=REL_SYM) return;
                    id=env.data_relocs[k].target_id;
                }
            }
        }
        owner.sec_off=0;
        rows.sec_off=n-1;
        for (unsigned i=0; i<n; ++i) {
            if (items[i].sec_off>=n) return;
            for (unsigned j=0; j<i; ++j) if (items[i].sec_off==items[j].sec_off) return;
        }
        a64_sort_table_items(items,n);
        unsigned suffix=0;
        for (unsigned i=1; i+1<n; i+=2) {
            ++suffix; // The row's string follows the descriptor's string.
            a64_literal_label(env,env.syms[items[i].sym_id],i==1 ? 0 : ++suffix);
            a64_literal_label(env,env.syms[items[i+1].sym_id],++suffix);
        }
    } else if ((pub==0)!=padded) {
        CustomDataItem tmp=owner;
        owner=rows;
        rows=tmp;
    }
    sec.ordered_tables=1;
}
