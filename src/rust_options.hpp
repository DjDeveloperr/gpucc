#pragma once
#include "compiler_api.hpp"
#include <fstream>
#include <string>

namespace gpu_rust {
constexpr char version[] = "1.100.1 (20ddd0171 2026-11-25)";

// rustc StableCrateId for library crates without -Cmetadata. Rust strings
// hash with a 0xff terminator. Hash64 takes the first output word of the
// zero-key SipHash-1-3 128-bit variant used by rustc_stable_hash.
inline uint64_t library_id(const std::string& name) {
    std::string bytes=name+"\xff" "metadatalib"+version;
    uint64_t a=0x736f6d6570736575ull, b=0x646f72616e646f6dull ^ 0xee;
    uint64_t c=0x6c7967656e657261ull, d=0x7465646279746573ull;
    auto rotate=[](uint64_t v,unsigned n) { return (v<<n)|(v>>(64-n)); };
    auto round=[&] {
        a+=b; b=rotate(b,13)^a; a=rotate(a,32);
        c+=d; d=rotate(d,16)^c;
        a+=d; d=rotate(d,21)^a;
        c+=b; b=rotate(b,17)^c; c=rotate(c,32);
    };
    size_t length=bytes.size();
    bytes.resize(length+(8-length%8),0);
    bytes.back()=char(length);
    for (size_t i=0; i<bytes.size(); i+=8) {
        uint64_t m=0;
        for (unsigned j=0; j<8; ++j) m|=uint64_t(uint8_t(bytes[i+j]))<<(8*j);
        d^=m;
        round();
        a^=m;
    }
    c^=0xee;
    round(); round(); round();
    return a^b^c^d;
}

// Read only the version and CrateRoot prefix of standalone Rust 1.100.1
// metadata. Restrict discovery to the preinterned core and compiler_builtins
// names in this compiler, built for the selected target with panic=abort.
inline bool dependency(const std::string& dir, bool core, uint64_t& id) {
    std::ifstream in(dir+(core ? "/libcore.rmeta" : "/libcompiler_builtins.rmeta"),std::ios::binary);
    auto word=[&]() {
        uint64_t n=0;
        for (unsigned i=0; i<8; ++i) n|=uint64_t(uint8_t(in.get()))<<(8*i);
        return n;
    };
    auto string=[&](const std::string& expected) {
        if (in.get()!=int(expected.size())) return false;
        for (char c : expected) if (in.get()!=c) return false;
        return in.get()==0xc1;
    };
    constexpr char magic[]="rust\0\0\0\x0b", trailer[]="rust-end-file";
    for (size_t i=0; i<sizeof(magic)-1; ++i) if (in.get()!=magic[i]) return false;
    uint64_t root=word(), unhashed=word();
    in.seekg(40);
    if (!string(std::string("rustc ")+version) || root<uint64_t(in.tellg()) || unhashed<=root)
        return false;
    in.seekg(-std::streamoff(sizeof(trailer)-1),std::ios::end);
    if (!in || unhashed>=uint64_t(in.tellg())) return false;
    for (size_t i=0; i<sizeof(trailer)-1; ++i) if (in.get()!=trailer[i]) return false;
    in.seekg(root);
    if (in.get()!=0 || !string("aarch64-unknown-none-softfloat") || in.get()!=2) return false;
    // Symbol::preinterned, unsigned LEB128 index, then proc-macro and stub flags.
    if (in.get()!=(core ? 0x97 : 0xcb) || in.get()!=(core ? 5 : 4) ||
        in.get()!=0 || in.get()!=0) return false;
    id=word();
    return id>2 && in.get()==1 && in.get()==1;
}

// Exact object-neutral lint switches. The frontend rejects non-ASCII
// identifiers, features and unsafe functions. Tool lints are inert outside
// clippy/rustdoc. Warning-only levels do not change object code.
inline bool object_lint(const std::string& a) {
    if (a.size()<3 || a[0]!='-' || (a[1]!='A' && a[1]!='D' && a[1]!='W')) return false;
    for (auto known : {
        "-Astable_features","-Aunused_features","-Dnon_ascii_idents","-Dunsafe_op_in_unsafe_fn",
        "-Wmissing_docs","-Wrust_2018_idioms","-Wunreachable_pub","-Wclippy::all",
        "-Wclippy::as_ptr_cast_mut","-Wclippy::as_underscore","-Wclippy::cast_lossless",
        "-Aclippy::collapsible_if","-Aclippy::collapsible_match","-Aclippy::comparison_chain",
        "-Wclippy::ignored_unit_patterns","-Aclippy::incompatible_msrv","-Wclippy::mut_mut",
        "-Wclippy::needless_bitwise_bool","-Aclippy::needless_lifetimes","-Wclippy::no_mangle_with_rust_abi",
        "-Wclippy::ptr_as_ptr","-Wclippy::ptr_cast_constness","-Wclippy::ref_as_ptr",
        "-Wclippy::undocumented_unsafe_blocks","-Aclippy::uninlined_format_args",
        "-Wclippy::unnecessary_safety_comment","-Wclippy::unnecessary_safety_doc","-Aclippy::unwrap_or_default",
        "-Wrustdoc::missing_crate_level_docs","-Wrustdoc::unescaped_backticks","-Wclippy::float_arithmetic"})
        if (a==known) return true;
    return false;
}

struct ObjectOptions {
    std::string name, output;
    bool rlib=false, object=false, metadata=false, deps=false;
    bool no_sysroot=false, unstable=false, macro_scope=false, remap=false;

    bool emit(const std::string& list) {
        size_t start=0;
        do {
            size_t comma=list.find(',',start);
            std::string item=list.substr(start,comma-start);
            auto eq=item.find('=');
            auto kind=item.substr(0,eq);
            if (kind=="dep-info") deps=true;
            else if (kind=="metadata") metadata=true;
            else if (kind=="obj" && !object) {
                object=true;
                if (eq!=std::string::npos) {
                    output=item.substr(eq+1);
                    if (output.empty() || output=="-") return false;
                }
            } else return false;
            if (comma==std::string::npos) return true;
            start=comma+1;
        } while (start<list.size());
        return false;
    }

    bool configure(const std::string& source, const std::vector<std::string>& search,
                   uint64_t& core, A64LayoutOptions& layout, std::string& out) {
        if (macro_scope!=remap || (macro_scope && !unstable)) {
            fprintf(stderr,"gpucc: Rust path remapping requires --remap-path-scope=macro and -Zunstable-options\n");
            return false;
        }
        if (!search.empty() || no_sysroot) {
            uint64_t id, builtins;
            if (!no_sysroot || search.size()!=1 || search[0].compare(0,2,"-L") || search[0].size()==2 ||
                !dependency(search[0].substr(2),true,id) || !dependency(search[0].substr(2),false,builtins) ||
                builtins==id || (core && core!=id-2)) {
                fprintf(stderr,"gpucc: Rust requires --sysroot=/dev/null and one -L directory with compatible soft-float core and compiler_builtins .rmeta headers\n");
                return false;
            }
            // v0 encodes the nonzero disambiguator minus two in base 62.
            core=id-2;
        }
        if (!object && !rlib && name.empty()) return true;
        if (name.empty()) {
            name=source.substr(source.rfind('/')+1);
            auto dot=name.rfind('.');
            if (dot!=std::string::npos) name.resize(dot);
            for (auto& ch : name) if (ch=='-') ch='_';
        }
        if (name.empty() || name.size()>=sizeof(layout.rust.name) || name=="_" ||
            name.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789")!=std::string::npos ||
            (name[0]>='0' && name[0]<='9') || (!out.empty() && !output.empty())) {
            fprintf(stderr,"gpucc: invalid Rust crate name or conflicting object output\n");
            return false;
        }
        if (!output.empty()) out=output;
        if (object && out.empty()) out=name+".o";
        layout.kind=1;
        layout.addrsig=false;
        static_assert(sizeof("rustc version ")+sizeof(version)-1<=sizeof(layout.ident));
        memcpy(layout.ident,"rustc version ",sizeof("rustc version ")-1);
        memcpy(layout.ident+sizeof("rustc version ")-1,version,sizeof(version));
        memcpy(layout.rust.name,name.c_str(),name.size()+1);
        layout.rust.id=library_id(name);
        return layout.rust.id>2;
    }
};
} // namespace gpu_rust
