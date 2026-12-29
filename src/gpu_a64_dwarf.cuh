#pragma once

// DWARF 4. Section relocations keep code references valid across partial
// links and --gc-sections.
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
    __device__ void leb(unsigned v) {
        do {
            bool more = v >= 128u;
            byte((v&127) | (more ? 128 : 0));
            v >>= 7;
            if (!more) break;
        } while (true);
    }
    __device__ void sleb(int64_t v) {
        while (v < -64 || v > 63) {
            byte((v & 127) | 128);
            v >>= 7;
        }
        byte(v & 127);
    }

    // GNU as uses four-byte address units, line_base -5 and line_range 14.
    // A special opcode both advances the registers and emits a row.
    __device__ void gnu_row(unsigned instructions, int64_t delta) {
        bool explicit_line = delta < -5 || delta > 8;
        if (explicit_line) {
            byte(3); sleb(delta); // DW_LNS_advance_line
            delta = 0;
        }
        if (!instructions && !delta) { byte(1); return; } // DW_LNS_copy
        unsigned opcode = 18 + delta;
        unsigned limit = (255 - opcode) / 14;
        if (instructions > limit) {
            if (instructions <= limit + 17) {
                byte(8); // DW_LNS_const_add_pc
                instructions -= 17;
            } else {
                byte(2); leb(instructions); // DW_LNS_advance_pc
                if (explicit_line) { byte(1); return; }
                instructions = 0;
            }
        }
        byte(opcode + 14 * instructions);
    }

    // Bound per-thread storage, not the number of files. Entries beyond
    // the cache use full paths and one index per occurrence in job order.
    struct Files {
        static constexpr unsigned capacity = 32;
        unsigned ids[capacity];
        unsigned count;

        __device__ unsigned find(unsigned id) const {
            for (unsigned i=0; i<count; ++i)
                if (ids[i] == id) return i+1;
            return 0;
        }
        __device__ unsigned index(unsigned id, unsigned& next) const {
            unsigned n = find(id);
            return n ? n : ++next;
        }
    };

    __device__ void string(const char* s, unsigned len) {
        if (out) for (unsigned i=0; i<len; ++i) out[pos+i] = s[i];
        pos += len;
        byte(0);
    }

    template<class Sections>
    __device__ __noinline__ void write(Sections& sec, const TuEnv& env, const TuDesc& td,
                                      const FuncJob* jobs, unsigned symtab, A64DebugInput input) {
        const bool gnu = env.compile_flags & CF_A64_GNU;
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
        Files files;
        files.count = 0;
        // GCC assigns file 1 to the translation unit, even when the
        // first emitted function is defined in an included header.
        if (gnu) files.ids[files.count++] = td.vfs_file_id;
        unsigned n = 0, code_section = 0, low = 0, high = 0;
        for (unsigned i=0; i<td.func_count; ++i) {
            const FuncJob& job = jobs[td.func_start+i];
            if (!job.code_len) continue;
            ++n;
            if (!gnu) continue;
            if (files.count<Files::capacity && !files.find(job.debug_file))
                files.ids[files.count++] = job.debug_file;
            unsigned s = env.syms[job.sym_id].section;
            if (n == 1) code_section = s;
            else if (code_section != s) code_section = 0;
            if (n == 1 || job.text_sec_off+prefix < low) low = job.text_sec_off+prefix;
            if (job.text_sec_off+job.code_len > high) high = job.text_sec_off+job.code_len;
        }
        // A single low_pc relocation cannot describe independently movable
        // sections. In that case only the individual subprograms have ranges.
        const bool cu_range = code_section != 0;
        const unsigned start = pos;
        const bool children = n || !gnu;
        byte(1); byte(0x11); byte(children); // DW_TAG_compile_unit
        byte(0x25); byte(8); // producer
        byte(0x13); byte(5); // language
        byte(3); byte(8); // name
        if (cu_range) {
            byte(0x11); byte(1); // low_pc, DW_FORM_addr
            byte(0x12); byte(7); // high_pc, DW_FORM_data8
        }
        byte(0x10); byte(0x17); // stmt_list
        byte(0); byte(0);
        if (children) {
            // DW_TAG_subprogram: name, external, file, line, low_pc, high_pc.
            const uint8_t subprogram[] = {
                2,0x2e,0, 3,8, 0x3f,0x0c, 0x3a,0x0f, 0x3b,0x0f, 0x11,1, 0x12
            };
            for (unsigned i=0; i<sizeof(subprogram); ++i) byte(subprogram[i]);
            byte(gnu ? 7 : 6); // DW_FORM_data8 or DW_FORM_data4
            byte(0); byte(0);
        }
        byte(0);
        section(".debug_abbrev",start);

        const unsigned line = pos;
        word(0); byte(4); byte(0);
        unsigned header = pos;
        word(0);
        // Minimum instruction size, maximum operations, is_stmt,
        // line_base, line_range, opcode_base and standard opcode lengths.
        byte(gnu ? 4 : 1);
        const uint8_t prologue[] = {1,1,251,14,13, 0,1,1,1,1,0,0,0,1,0,0,1};
        for (unsigned i=0; i<sizeof(prologue); ++i) byte(prologue[i]);

        uint8_t dirs[Files::capacity];
        unsigned dir_count = 0;
        for (unsigned i=0; i<files.count; ++i) {
            const auto& f = input.files[files.ids[i]];
            dirs[i] = 0;
            // Preserve bare names and paths directly under '/' verbatim.
            if (f.dir_len+1 >= f.path_len || input.paths[f.path_off+f.dir_len] != '/') continue;
            for (unsigned k=0; k<i; ++k) {
                const auto& prev = input.files[files.ids[k]];
                if (!dirs[k] || prev.dir_len != f.dir_len) continue;
                unsigned j = 0;
                while (j<f.dir_len && input.paths[f.dir_off+j] == input.paths[prev.dir_off+j]) ++j;
                if (j == f.dir_len) { dirs[i] = dirs[k]; break; }
            }
            if (!dirs[i]) {
                string(input.paths+f.dir_off,f.dir_len);
                dirs[i] = ++dir_count;
            }
        }
        byte(0);
        for (unsigned i=0; i<files.count; ++i) {
            const auto& f = input.files[files.ids[i]];
            unsigned skip = dirs[i] ? f.dir_len+1 : 0;
            string(input.paths+f.path_off+skip,f.path_len-skip);
            leb(dirs[i]); byte(0); byte(0);
        }
        if (!gnu || files.count == Files::capacity) {
            for (unsigned i=0; i<td.func_count; ++i) {
                const FuncJob& job = jobs[td.func_start+i];
                if (!job.code_len || files.find(job.debug_file)) continue;
                file(job.debug_file);
                byte(0); byte(0); byte(0);
            }
        }
        byte(0);
        length(header);
        // Reserve the relocation array after sizing the line program.
        const unsigned program = pos;
        auto lines = [&](Elf64_Rela_Dev* rels) {
            unsigned sequences = 0, next = files.count;
            unsigned section_id = 0, address = 0, end = 0, line_no = 1, file_no = 1;
            auto finish = [&]() {
                unsigned units = (end-address)/(gnu ? 4 : 1);
                if (gnu && units == 17) byte(8);
                else { byte(2); leb(units); }
                byte(0); byte(1); byte(1); // DW_LNE_end_sequence
            };
            for (unsigned i=0; i<td.func_count; ++i) {
                const FuncJob& job = jobs[td.func_start+i];
                if (!job.code_len) continue;
                unsigned s = env.syms[job.sym_id].section;
                unsigned pc = job.text_sec_off+prefix;
                // Section changes need independent relocations. Keep patch
                // slots outside all line ranges, even within one section.
                bool start = !sequences || !gnu || prefix || s != section_id || pc < end;
                if (start) {
                    if (sequences) finish();
                    section_id = s;
                    address = pc;
                    line_no = file_no = 1;
                }
                unsigned id = files.index(job.debug_file,next);
                if (gnu && id != file_no) { byte(4); leb(id); } // DW_LNS_set_file
                if (start) {
                    byte(0); byte(9); byte(2); // DW_LNE_set_address
                    if (rels) elf_write_rela_64(rels,sequences,pos-line,((uint64_t)s<<32)|257,pc);
                    ++sequences;
                    word(0); word(0);
                }
                if (gnu) {
                    gnu_row((pc-address)/4, int64_t(job.debug_line)-line_no);
                } else {
                    byte(4); leb(id);
                    byte(3); sleb(job.debug_line-1);
                    byte(1);
                }
                address = pc;
                end = job.text_sec_off+job.code_len;
                line_no = job.debug_line;
                file_no = id;
            }
            if (sequences) finish();
            return sequences;
        };
        unsigned sequences = lines(nullptr);
        length(line);
        section(".debug_line",line);
        if (n) {
            unsigned line_rels = relocations(".rela.debug_line",sequences);
            unsigned end = pos;
            if (out) { pos=program; lines((Elf64_Rela_Dev*)(out+line_rels)); pos=end; }
        }

        const unsigned info = pos;
        word(0); byte(4); byte(0);
        word(0); byte(8);
        byte(1); string("gpucc",5);
        byte(0x1d); byte(0); // DW_LANG_C11
        file(td.vfs_file_id);
        unsigned cu_pc = pos-info;
        if (cu_range) {
            word(0); word(0);
            word(high-low); word(0);
        }
        unsigned statement = pos-info;
        word(0);
        unsigned entries = pos;
        unsigned first_function_rel = cu_range ? 3 : 2;
        auto functions = [&](Elf64_Rela_Dev* rels) {
            unsigned j = first_function_rel, next = files.count;
            for (unsigned i=0; i<td.func_count; ++i) {
                const FuncJob& job = jobs[td.func_start+i];
                if (!job.code_len) continue;
                const SymRec& s = env.syms[job.sym_id];
                byte(2);
                string(tu_str_ptr(env,input.src,s.name_off),s.name_len);
                byte(s.linkage!=LINK_STATIC);
                leb(files.index(job.debug_file,next)); leb(job.debug_line);
                if (rels) elf_write_rela_64(rels,j++,pos-info,((uint64_t)s.section<<32)|257,
                                             job.text_sec_off+prefix);
                word(0); word(0); word(job.code_len-prefix);
                if (gnu) word(0);
            }
        };
        functions(nullptr);
        if (children) byte(0);
        length(info);
        section(".debug_info",info);
        unsigned info_rels = relocations(".rela.debug_info",n+first_function_rel);
        sec.pos = pos;
        if (out) {
            // Two extra local STT_SECTION symbols follow the ordinary ones.
            auto rels = (Elf64_Rela_Dev*)(out+info_rels);
            elf_write_rela_64(rels,0,6,((uint64_t)symtab<<32)|258,0);
            if (cu_range) elf_write_rela_64(rels,1,cu_pc,((uint64_t)code_section<<32)|257,low);
            elf_write_rela_64(rels,first_function_rel-1,statement,((uint64_t)(symtab+1)<<32)|258,0);
            pos=entries;
            functions(rels);
        }
    }
};
