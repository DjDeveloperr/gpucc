#pragma once

// DWARF 4, one sequence per function. All code references are section
// relocations, so a partial link or --gc-sections can move functions.
struct A64DebugInput {
    const VfsFileEntry* files;
    const char* paths;
    const char* src;
};

struct A64Dwarf {
    uint8_t* out;
    unsigned pos;

    __device__ void byte(unsigned b) {
        if (out) out[pos] = b;
        ++pos;
    }
    __device__ void word(unsigned v) {
        for (unsigned i=0; i<4; ++i) byte(v>>(8*i));
    }
    __device__ void length(unsigned at) {
        if (!out) return;
        unsigned len = pos-at-4;
        for (unsigned i=0; i<4; ++i) out[at+i] = len>>(8*i);
    }
    __device__ void leb(unsigned v, bool positive_signed = false) {
        do {
            bool more = v >= (positive_signed ? 64u : 128u);
            byte((v&127) | (more ? 128 : 0));
            v >>= 7;
            if (!more) break;
        } while (true);
    }
    __device__ void string(const char* s, unsigned len) {
        if (out) for (unsigned i=0; i<len; ++i) out[pos+i] = s[i];
        pos += len;
        byte(0);
    }

    template<class Sections>
    __device__ __noinline__ void write(Sections& sec, const TuEnv& env, const TuDesc& td,
                                      const FuncJob* jobs, unsigned symtab, A64DebugInput input) {
        const unsigned prefix = (env.compile_flags & CF_A64_PATCH_4_2) ? 8 : 0;
        auto file = [&](unsigned id) {
            const auto& f = input.files[id];
            string(input.paths + f.path_off, f.path_len);
        };
        auto section = [&](const char* name, unsigned at) {
            unsigned off = sec.name(name);
            if (out) sec.headers[sec.count] = {off,1,0,0,at,pos-at,0,0,1,0};
            ++sec.count;
        };
        auto relocations = [&](const char* name, unsigned n) {
            const unsigned off = sec.name(name);
            pos = (pos+7u)&~7u;
            const unsigned start = pos;
            pos += n*24;
            if (out) sec.headers[sec.count] = {off,4,0x40,0,start,24u*n,symtab,sec.count-1,8,24};
            ++sec.count;
            return start;
        };
        // DW_TAG_compile_unit: producer, language, name, stmt_list.
        // DW_TAG_subprogram: name, external, file, line, low_pc, high_pc.
        const uint8_t abbrev[] = {
            1,0x11,1, 0x25,8, 0x13,5, 3,8, 0x10,0x17, 0,0,
            2,0x2e,0, 3,8, 0x3f,0x0c, 0x3a,0x0f, 0x3b,0x0f,
            0x11,1, 0x12,6, 0,0, 0
        };
        const unsigned start = pos;
        for (unsigned i=0; i<sizeof(abbrev); ++i) byte(abbrev[i]);
        section(".debug_abbrev",start);

        const unsigned line = pos;
        word(0); byte(4); byte(0);
        unsigned header = pos;
        word(0);
        // Minimum instruction size, maximum operations, is_stmt,
        // line_base, line_range, opcode_base and standard opcode lengths.
        const uint8_t prologue[] = {1,1,1,251,14,13, 0,1,1,1,1,0,0,0,1,0,0,1, 0};
        for (unsigned i=0; i<sizeof(prologue); ++i) byte(prologue[i]);
        unsigned n = 0;
        for (unsigned i=0; i<td.func_count; ++i) {
            const FuncJob& job = jobs[td.func_start+i];
            if (!job.code_len) continue;
            file(job.debug_file);
            byte(0); byte(0); byte(0);
            ++n;
        }
        byte(0);
        length(header);
        // Reserve the relocation array after sizing the line program.
        const unsigned program = pos;
        unsigned line_rels = 0;
        auto lines = [&](bool relocate) {
            unsigned j = 0;
            for (unsigned i=0; i<td.func_count; ++i) {
                const FuncJob& job = jobs[td.func_start+i];
                if (!job.code_len) continue;
                byte(0); byte(9); byte(2); // DW_LNE_set_address
                if (relocate) {
                    unsigned s = env.syms[job.sym_id].section;
                    elf_write_rela_64((Elf64_Rela_Dev*)(out+line_rels),j,pos-line,
                                      ((uint64_t)s<<32)|257,job.text_sec_off+prefix);
                }
                word(0); word(0);
                byte(4); leb(++j); // DW_LNS_set_file
                byte(3); leb(job.debug_line-1,true);
                byte(1); // DW_LNS_copy
                byte(2); leb(job.code_len-prefix);
                byte(0); byte(1); byte(1); // DW_LNE_end_sequence
            }
        };
        lines(false);
        length(line);
        section(".debug_line",line);
        if (n) {
            line_rels = relocations(".rela.debug_line",n);
            unsigned end = pos;
            if (out) { pos=program; lines(true); pos=end; }
        }

        const unsigned info = pos;
        word(0); byte(4); byte(0);
        word(0); byte(8);
        byte(1); string("gpucc",5);
        byte(0x1d); byte(0); // DW_LANG_C11
        file(td.vfs_file_id);
        unsigned statement = pos-info;
        word(0);
        unsigned entries = pos;
        auto functions = [&](Elf64_Rela_Dev* rels) {
            unsigned j = 0;
            for (unsigned i=0; i<td.func_count; ++i) {
                const FuncJob& job = jobs[td.func_start+i];
                if (!job.code_len) continue;
                const SymRec& s = env.syms[job.sym_id];
                byte(2);
                string(tu_str_ptr(env,input.src,s.name_off),s.name_len);
                byte(s.linkage!=LINK_STATIC);
                leb(++j); leb(job.debug_line);
                if (rels) elf_write_rela_64(rels,j+1,pos-info,((uint64_t)s.section<<32)|257,
                                             job.text_sec_off+prefix);
                word(0); word(0); word(job.code_len-prefix);
            }
        };
        functions(nullptr);
        byte(0);
        length(info);
        section(".debug_info",info);
        unsigned info_rels = relocations(".rela.debug_info",n+2);
        sec.pos = pos;
        if (out) {
            // Two extra local STT_SECTION symbols follow the ordinary ones.
            auto rels = (Elf64_Rela_Dev*)(out+info_rels);
            elf_write_rela_64(rels,0,6,((uint64_t)symtab<<32)|258,0);
            elf_write_rela_64(rels,1,statement,((uint64_t)(symtab+1)<<32)|258,0);
            pos=entries;
            functions(rels);
        }
    }
};
