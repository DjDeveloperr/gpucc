// Exercise the device writer directly with non-terminated input spans.
// Emit equivalent source so the shell test can compare the entire ELF to Clang.
#include "gpu_a64_exports_elf.cuh"
#include <algorithm>
#include <atomic>
#include <pthread.h>
#include <thread>
#include <cassert>
#include <fstream>
#include <string>
#include <vector>

using namespace a64_exports;
static Scratch scratch;

// CPU implementation of the two block collectives in k_export_write.
// Failure is terminal. The second barrier prevents a later vote from
// changing the previous vote while other workers are still reading it.
struct TestBlock {
    unsigned lane, workers;
    pthread_barrier_t* barrier;
    std::atomic<bool>* error;
    void sync() const { pthread_barrier_wait(barrier); }
    bool failed(bool bad) const {
        if (bad) *error=true;
        sync();
        bool result=*error;
        sync();
        return result;
    }
};

int main(int argc, char** argv) {
    assert(argc==4);
    unsigned n=std::stoul(argv[1]), m=std::stoul(argv[2]);
    std::string pool;
    auto span=[&](const std::string& s) {
        Span result{unsigned(pool.size()),unsigned(s.size())};
        pool+=s;
        return result;
    };
    std::vector<Entry> entries;
    std::vector<Info> info;
    std::ofstream c("sample.c");
    for (unsigned i=0; i<n; ++i) {
        std::string name=i ? "unit_"+std::to_string(i)+"_tail" : "tail";
        std::string ns=i%2 ? "component:group" : "";
        unsigned flag=(255-i)&255;
        entries.push_back({span(name),span(ns),flag});
        c << "asm(\".section __ksymtab_strings,\\\"aMS\\\",%progbits,1\\n"
          << "__kstrtab_" << name << ": .asciz \\\"" << name << "\\\"\\n"
          << "__kstrtabns_" << name << ": .asciz \\\"" << ns << "\\\"\\n.previous\\n"
          << ".section \\\"___ksymtab+" << name << "\\\",\\\"a\\\"\\n.balign 4\\n"
          << "__ksymtab_" << name << ": .long " << name << " - .\\n"
          << ".long __kstrtab_" << name << " - .\\n"
          << ".long __kstrtabns_" << name << " - .\\n.previous\\n\");\n"
          << "asm(\".section \\\"___kflagstab+" << name << "\\\",\\\"a\\\"\\n"
          << "__flags_" << name << ": .byte " << flag << "\\n.previous\\n\");\n";
    }
    for (unsigned i=0; i<m; ++i) {
        std::string name="meta_"+std::to_string(i), value="alias=kind"+std::to_string(i%3);
        info.push_back({span(name),span(value)});
        c << "static const char " << name << "[] __attribute__((used,section(\".modinfo\"),aligned(1)))"
          << " = \"" << value << "\";\n";
    }
    c.close();
    assert(c);
    Table table{pool.data(),entries.data(),info.data(),n,m};
    std::vector<uint8_t> bytes(4u<<20,0xa5);
    auto emit=[&](unsigned cap, unsigned workers=7) {
        pthread_barrier_t barrier;
        assert(!pthread_barrier_init(&barrier,nullptr,workers));
        std::atomic<bool> error{false};
        std::vector<std::thread> threads;
        std::vector<unsigned> results(workers);
        for (unsigned i=0; i<workers; ++i)
            threads.emplace_back([&,i] {
                results[i]=a64_exports::write(table,"path/sample.c",argv[3],bytes.data(),cap,
                                              scratch,TestBlock{i,workers,&barrier,&error});
            });
        for (auto& t:threads) t.join();
        assert(!pthread_barrier_destroy(&barrier));
        for (auto result:results) assert(result==results[0]);
        return results[0];
    };
    unsigned size=emit(bytes.size());
    assert(size && size<bytes.size());
    auto expected=bytes;
    std::fill(bytes.begin(),bytes.end(),0x5a);
    assert(!emit(size-1) && bytes[size-1]==0x5a);
    assert(emit(size,1)==size && bytes[size]==0x5a);
    assert(!memcmp(bytes.data(),expected.data(),size));
    assert(fwrite(bytes.data(),1,size,stdout)==size);

    if (m) {
        pool[info.back().name.off]='\0';
        assert(!emit(bytes.size()));
        pool[info.back().name.off]='m';
    }
    if (n>1) {
        entries[1].flags=256;
        assert(!emit(bytes.size()));
        entries[1]=entries[0];
        assert(!emit(bytes.size()));
        entries[0].name.len=UINT32_MAX;
        assert(!emit(bytes.size()));
    }
    table.nentry=0xffff;
    assert(!emit(bytes.size()));
}
