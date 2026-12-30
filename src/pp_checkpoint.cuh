#pragma once

// A Pass 2 checkpoint owns a copy of the first TU of a successful private
// wave. The next wave may have a completely different VFS slab, pool IDs,
// roots, includes and scheduling order. Never import its Pass 1 state.
struct PpExpansion {
    uint32_t count, base;
    bool private_read;
};

struct PpCheckpoint {
    const PpMacroVer* versions;
    uint32_t num_versions;
    const VfsMacroDef* defs;
    const VfsMacroParam* params;
    const char* text;
    const VfsFileEntry* files;
    const char* paths;
    uint32_t map_off;
    const char* data;
    const PpChunk* chunks;
    uint32_t num_chunks;
    const PpExpansion* expansions;
    const uint32_t* offsets;
    const char* output;
    bool macro_end_line;
};

__device__ inline bool pp_same_definition(const PpCheckpoint& old, const VfsMacroDef& a,
                                          const PpVfsShared& sh, const VfsMacroDef& b) {
    if (a.name_len != b.name_len || a.name_hash != b.name_hash ||
        !pp_streq_global(old.text + a.name_off, sh.text + b.name_off, a.name_len)) return false;

    // A private object-like definition can change value without changing
    // lookup (including negative lookup). Record every expansion that sees
    // one, including alias hops, and never reuse those chunks.
    if ((a.extra_flags & b.extra_flags & VMDX_INPUT) && a.num_params < 0 && b.num_params < 0)
        return true;
    if (a.num_params != b.num_params || a.is_variadic != b.is_variadic ||
        a.has_named_va != b.has_named_va || a.body_len != b.body_len ||
        a.flags != b.flags || a.extra_flags != b.extra_flags || a.nr_seg_cnt != b.nr_seg_cnt ||
        a.paste_sfx_off != b.paste_sfx_off || a.paste_sfx_len != b.paste_sfx_len ||
        a._pad_vmd != b._pad_vmd ||
        ((a.extra_flags & VMDX_SIMPLE_PASTE) && a.nr_seg_off != b.nr_seg_off) ||
        !pp_streq_global(old.text + a.body_off, sh.text + b.body_off, a.body_len)) return false;
    // Rescan segments are derived from this body and ordered parameters.
    if (a.num_params + a.has_named_va > int(PP_MAX_PARAMS)) return false;
    for (int k = 0; k < a.num_params + a.has_named_va; ++k) {
        auto p = old.params[a.param_start + k], q = sh.params[b.param_start + k];
        if (p.len != q.len || !pp_streq_global(old.text + p.off, sh.text + q.off, p.len)) return false;
    }
    return true;
}

// First epoch at which this pair of macro histories may differ. Compare
// installation order because Pass 0 assigns pool IDs nondeterministically.
__device__ inline uint32_t pp_changed_epoch(const PpCheckpoint& old, const PpVfsShared& sh,
                                           const PpTuState& st, uint32_t i) {
    if (i >= old.num_versions) return i < st.num_macros ? st.macros[i].def_epoch : UINT32_MAX;
    const auto a = old.versions[i];
    if (i >= st.num_macros) return a.def_epoch;
    const auto b = st.macros[i];
    if (a.def_epoch != b.def_epoch || !pp_same_definition(old, old.defs[a.def_id], sh, sh.defs[b.def_id]))
        return a.def_epoch < b.def_epoch ? a.def_epoch : b.def_epoch;
    if (a.undef_epoch == b.undef_epoch) return UINT32_MAX;
    return a.undef_epoch < b.undef_epoch ? a.undef_epoch : b.undef_epoch;
}

__global__ void k_pp_compare_versions(PpCheckpoint old, PpVfsShared sh,
                                      const PpTuState* states, uint32_t* changed) {
    uint32_t tu = blockIdx.y, i = blockIdx.x * blockDim.x + threadIdx.x;
    uint32_t epoch = pp_changed_epoch(old, sh, states[tu], i);
    if (epoch != UINT32_MAX) atomicMin(changed + tu, epoch);
}

// The key path also determines __GPUCC_STEM__. For __FILE__ compare
// the winning private rule, or the escaped shared spelling on a miss.
// A map for some other root directory need not invalidate this header.
__device__ inline bool pp_same_spelling(const PpCheckpoint& old, const VfsFileEntry& x,
                                        const GpuVfs& vfs, const VfsFileEntry& y, uint32_t map_off) {
    const char* path = old.paths + x.path_off;
    if (x.path_len != y.path_len || !pp_streq_global(path, vfs.d_paths + y.path_off, x.path_len)) return false;
    uint32_t p = 0, q = 0;
    const char* a = matching_input_map(old.map_off ? old.paths + old.map_off : nullptr, path, x.path_len, p);
    const char* b = matching_input_map(map_off ? vfs.d_paths + map_off : nullptr, path, x.path_len, q);
    if (a || b) {
        if (!a || !b || p != q) return false;
        while (*a && *a == *b) { ++a; ++b; }
        return *a == *b;
    }
    return x.macro_len == y.macro_len &&
           pp_streq_global(old.paths + x.macro_off, vfs.d_paths + y.macro_off, x.macro_len);
}

__device__ inline bool pp_can_restore(const PpCheckpoint& old, uint32_t i, const GpuVfs& vfs,
                                      uint32_t map_off, const PpChunk& c, uint32_t changed) {
    if (i >= old.num_chunks || c.epoch >= changed || old.expansions[i].private_read) return false;
    const auto a = old.chunks[i];
    // A continuation's effective input includes following chunks, so the
    // leader's bytes alone cannot prove equality.
    if ((a.flags | c.flags) & (CHK_RAW_COPY_SAFE | CHK_TMPL_BLOB | CHK_TU_END | CHK_HAS_CONT | CHK_CONT_PREV))
        return false;
    if (a.file_id < 0 || c.file_id < 0 || a.epoch != c.epoch || a.line_start != c.line_start ||
        a.src_len != c.src_len || !pp_streq_global(old.data + a.src_off, vfs.d_data + c.src_off, a.src_len))
        return false;
    return pp_same_spelling(old, old.files[a.file_id], vfs, vfs.d_files[c.file_id], map_off);
}

__global__ void k_pp_restore_expansions(PpCheckpoint old, GpuVfs vfs, const PpTuState* states,
        const uint32_t* changed, const PpChunk* chunks, const uint32_t* starts,
        const uint32_t* candidates, const uint32_t* size, uint32_t* misses, uint32_t* remaining,
        uint32_t* lengths, uint64_t* stage, uint32_t* counts, PpExpansion* current) {
    uint32_t j = blockIdx.x * blockDim.x + threadIdx.x;
    if (j >= *size) return;
    uint32_t cid = candidates[j];
    const auto c = chunks[cid];
    uint32_t i = cid - starts[c.tu_id];
    if (!pp_can_restore(old, i, vfs, states[c.tu_id].input_map_off, c, changed[c.tu_id])) {
        misses[atomicAdd(remaining, 1u)] = cid;
        return;
    }
    // Private waves have no header cache. Borrow its gather tag for the
    // previous output, which remains immutable until gather has finished.
    lengths[cid] = old.offsets[i + 1] - old.offsets[i];
    stage[cid] = (uint64_t(STAGE_TAG_HCACHE) << 32) | old.offsets[i];
    current[cid] = old.expansions[i];
    counts[cid] = current[cid].count;
}
