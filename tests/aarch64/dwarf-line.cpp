// Exercise the device serializer's sizing and writing passes without CUDA.
// Only the input fields read by the serializer and the ELF container are mocked.
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <elf.h>
#include <string>
#include <vector>

#define __device__
#define __noinline__
enum { CF_A64_GNU = 1, CF_A64_PATCH_4_2 = 2, LINK_STATIC = 3 };
struct VfsFileEntry { unsigned path_off, path_len, dir_off, dir_len; };
struct SymRec { unsigned section, name_off, name_len, linkage; };
struct TuEnv { unsigned compile_flags; const SymRec* syms; };
struct TuDesc { unsigned vfs_file_id, func_start, func_count; };
struct FuncJob { unsigned sym_id, code_len, text_sec_off, debug_file, debug_line; };
const char* tu_str_ptr(const TuEnv&, const char* src, unsigned off) { return src+off; }
using Elf64_Rela_Dev = Elf64_Rela;
void elf_write_rela_64(Elf64_Rela* r, unsigned i, uint64_t off, uint64_t info, int64_t add) {
    r[i] = {off,info,add};
}
#include "../../src/gpu_a64_dwarf.cuh"

struct Sections {
    unsigned pos = 0, count = 5;
    Elf64_Shdr headers[10]{};
    std::string names = std::string(1,0);
    unsigned name(const char* s) {
        unsigned off = names.size();
        names.append(s).push_back(0);
        return off;
    }
};

int main(int argc, char** argv) {
    assert(argc == 2);
    std::string mode = argv[1], paths;
    std::vector<VfsFileEntry> files;
    auto file = [&](std::string path) {
        unsigned off = paths.size();
        std::string dir = path.substr(0,path.rfind('/'));
        if (dir == path) dir = ".";
        if (dir.empty()) dir = "/";
        paths += path + dir;
        files.push_back({off,unsigned(path.size()),off+unsigned(path.size()),unsigned(dir.size())});
    };
    file("/include/a.h");
    file("/src/main.c");
    file("/include/b.h");
    file("bare.h");
    file("/root.h");
    SymRec syms[] = {{1,0,1,0},{2,0,1,LINK_STATIC}};
    unsigned flags = mode == "native" ? 0 : CF_A64_GNU;
    std::vector<FuncJob> jobs = {
        {0,8,0,0,100}, {0,0,8,999,0}, {0,68,8,2,3}, {0,72,76,1,3},
        {0,140,148,1,4}, {0,140,288,3,4}, {0,68,428,4,128},
        {1,68,0,0,1}, {1,68,68,1,9}, {1,68,136,1,8}
    };
    if (mode == "patch") {
        flags |= CF_A64_PATCH_4_2;
        jobs = {{0,16,0,1,10},{0,20,16,1,20}};
    } else if (mode == "many") {
        jobs.clear();
        for (unsigned i=0; i<140; ++i) {
            file("inc/header"+std::to_string(i)+".h");
            jobs.push_back({0,4,4*i,5+i,i+1});
        }
        jobs.push_back({0,4,560,5,200});
        jobs.push_back({0,4,564,144,201});
    } else if (mode == "empty") jobs.clear();

    TuDesc td{1,0,unsigned(jobs.size())};
    TuEnv env{flags,syms};
    A64DebugInput input{files.data(),paths.data(),"f"};
    // Supply two executable sections and matching section symbols. As in
    // gpu_elf.cuh the next two symbols name .debug_abbrev and .debug_line.
    constexpr unsigned begin = 64+1024+256;
    Sections size, sec;
    A64Dwarf{nullptr,begin}.write(size,env,td,jobs.data(),3,input);
    std::vector<uint8_t> obj(size.pos);
    A64Dwarf{obj.data(),begin}.write(sec,env,td,jobs.data(),3,input);
    assert(size.pos == sec.pos && size.names == sec.names && size.count == sec.count);
    Elf64_Sym symbols[5]{};
    for (unsigned i=1; i<=4; ++i) {
        symbols[i].st_info = STT_SECTION;
        symbols[i].st_shndx = i<3 ? i : i+2;
    }
    sec.headers[1] = {sec.name(".text"),1,6,0,64,1024,0,0,4,0};
    sec.headers[2] = {sec.name(".text.more"),1,6,0,1088,256,0,0,4,0};
    sec.headers[3] = {sec.name(".symtab"),2,0,0,sec.pos,sizeof(symbols),4,5,8,24};
    unsigned strings = sec.name(".strtab");
    while (sec.names.size() % 8) sec.names.push_back(0);
    sec.headers[4] = {strings,3,0,0,sec.pos+sizeof(symbols),sec.names.size(),0,0,1,0};
    Elf64_Ehdr header{};
    memcpy(header.e_ident,ELFMAG,SELFMAG);
    header.e_ident[EI_CLASS] = ELFCLASS64;
    header.e_ident[EI_DATA] = ELFDATA2LSB;
    header.e_ident[EI_VERSION] = header.e_version = EV_CURRENT;
    header.e_machine = EM_AARCH64;
    header.e_type = ET_REL;
    header.e_ehsize = sizeof(header);
    header.e_shoff = sec.pos+sizeof(symbols)+sec.names.size();
    header.e_shentsize = sizeof(Elf64_Shdr);
    header.e_shnum = sec.count;
    header.e_shstrndx = 4;
    memcpy(obj.data(),&header,sizeof(header));
    fwrite(obj.data(),1,obj.size(),stdout);
    fwrite(symbols,1,sizeof(symbols),stdout);
    fwrite(sec.names.data(),1,sec.names.size(),stdout);
    fwrite(sec.headers,sizeof(Elf64_Shdr),sec.count,stdout);
}
