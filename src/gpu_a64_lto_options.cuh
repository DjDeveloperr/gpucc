#pragma once
#include "gpu_a64_lto.cuh"

// Independent, uncompressed GCC 16 .gnu.lto_.opts and .gnu.lto_.lto.<id>
// payloads for little-endian AArch64 Linux, LP64. Input is a sequence of
// unquoted, joined C compiler switches in driver order. The caller supplies
// valid option values and the compiler configuration, never section bytes.
namespace a64_lto {
enum class Compression : uint8_t { Zlib, Zstd };

struct Options {
    const Text* args;
    uint32_t count;
    bool default_pie;
    Compression compression;
};

constexpr uint32_t header_size=8;

namespace opts {
template<uint32_t N>
__device__ inline bool starts(Text s, const char (&prefix)[N]) {
    if (s.length<N-1) return false;
    for (uint32_t i=0; i<N-1; ++i)
        if (s.data[i]!=prefix[i]) return false;
    return true;
}

template<uint32_t N>
__device__ inline bool is(Text s, const char (&word)[N]) {
    return s.length==N-1 && starts(s,word);
}

template<uint32_t N>
__device__ inline bool joined(Text s, const char (&prefix)[N]) {
    return s.length>=N && starts(s,prefix);
}

__device__ inline Text drop(Text s, uint32_t n) {
    return {s.data+n,s.length-n};
}

// GCC groups switches before streaming them. Within each group retain
// driver order, pruning superseded boolean switches at their old positions.
enum Group : char {
    Invalid, Ignore, Debug='g', Machine='m', Optimize='O', Warning='W',
    Feature='f', Param='-', Assembler='a'
};
enum Key {
    OpenMP, OpenACC, Relocation, Lto, Fat, Common, Alias, Overflow,
    Frame, Stack, Unwind, AsyncUnwind, Functions, Data, Plt, Exceptions, Inline,
    Arch, Tune, Align, Outline, Leaf, Error,
    // Keys from Repeat onward suppress no earlier occurrences.
    Repeat, Abi, Endian, Protection, KeyCount
};
struct Selection {
    Group group;
    Key key=Repeat;
};

__device__ inline Selection select(Text a) {
    if (is(a,"-g") || is(a,"-g0") || is(a,"-g1") || is(a,"-g2") || is(a,"-g3"))
        return {Debug};
    if (is(a,"-O") || is(a,"-Os") || is(a,"-Oz") || is(a,"-Og") || is(a,"-Ofast") ||
        (a.length==3 && starts(a,"-O") && a.data[2]>='0' && a.data[2]<='3'))
        return {Optimize};
    if (is(a,"-Werror") || is(a,"-Wno-error")) return {Warning,Error};
    if (joined(a,"-Werror=") || joined(a,"-Wno-error=")) return {Warning};
    if (starts(a,"-Wa,")) return {Assembler};
    if (joined(a,"--param=")) return {Param};
    if (is(a,"-pipe") || is(a,"-Wall") || is(a,"-Wextra") || joined(a,"-std=") ||
        joined(a,"-D") || joined(a,"-U") || joined(a,"-I") || is(a,"-nostdinc") ||
        is(a,"-ffreestanding") || is(a,"-fno-builtin") || joined(a,"-fno-builtin-") ||
        joined(a,"-fdebug-prefix-map=") || joined(a,"-ffile-prefix-map=") ||
        joined(a,"-fmacro-prefix-map="))
        return {Ignore};
    if (starts(a,"-m")) {
        if (is(a,"-mlittle-endian")) return {Machine,Endian};
        if (is(a,"-mabi=lp64")) return {Machine,Abi};
        if (starts(a,"-march=armv8") || starts(a,"-march=armv9")) return {Machine,Arch};
        if (joined(a,"-mtune=") && !is(a,"-mtune=native")) return {Machine,Tune};
        if (joined(a,"-mbranch-protection=") || joined(a,"-mcmodel=")) return {Machine};
        Text name=drop(a,starts(a,"-mno-") ? 5 : 2);
        if (is(name,"strict-align")) return {Machine,Align};
        if (is(name,"outline-atomics")) return {Machine,Outline};
        if (is(a,"-mgeneral-regs-only")) return {Machine};
        if (is(name,"omit-leaf-frame-pointer")) return {Machine,Leaf};
    }
    if (starts(a,"-f")) {
        if (is(a,"-fcf-protection=none")) return {Feature,Protection};
        if (joined(a,"-flto=") || joined(a,"-flto-partition=") ||
            joined(a,"-flto-compression-level=") || joined(a,"-frandom-seed=") ||
            joined(a,"-fvisibility=") || joined(a,"-falign-functions="))
            return {Feature};
        Text name=drop(a,starts(a,"-fno-") ? 5 : 2);
        if (is(name,"openmp")) return {Feature,OpenMP};
        if (is(name,"openacc")) return {Feature,OpenACC};
        if (is(name,"pic") || is(name,"PIC") || is(name,"pie") || is(name,"PIE"))
            return {Feature,Relocation};
        if (is(name,"lto")) return {Feature,Lto};
        if (is(name,"fat-lto-objects")) return {Feature,Fat};
        if (is(name,"common")) return {Feature,Common};
        if (is(name,"strict-aliasing")) return {Feature,Alias};
        if (is(name,"strict-overflow")) return {Feature,Overflow};
        if (is(name,"omit-frame-pointer")) return {Feature,Frame};
        if (is(name,"stack-protector")) return {Feature,Stack};
        if (is(name,"unwind-tables")) return {Feature,Unwind};
        if (is(name,"asynchronous-unwind-tables")) return {Feature,AsyncUnwind};
        if (is(name,"function-sections")) return {Feature,Functions};
        if (is(name,"data-sections")) return {Feature,Data};
        if (is(name,"plt")) return {Feature,Plt};
        if (is(name,"exceptions")) return {Feature,Exceptions};
        if (is(name,"inline")) return {Feature,Inline};
    }
    return {Invalid};
}

struct Plan {
    uint32_t last[KeyCount]; // one-based, zero means implicit/absent
    uint8_t debug;
    bool fat, disable_a53_fixes;
};

__device__ inline bool prepare(const Options& options, Plan& p) {
    if (!options.args || !options.count || options.count==UINT32_MAX ||
        options.compression>Compression::Zstd) return false;
    bool lto=false;
    for (uint32_t i=0; i<options.count; ++i) {
        Text a=options.args[i];
        if (a.length<2 || a.length>UINT32_MAX-3 || !valid_text(a) ||
            a.data[0]!='-') return false;
        Selection s=select(a);
        if (s.group==Invalid) return false;
        if (s.key!=Repeat) p.last[s.key]=i+1;
        if (s.group==Debug) p.debug=a.length==2 ? 2 : a.data[2]-'0';
        if (s.key==Fat) p.fat=is(a,"-ffat-lto-objects");
        if (s.key==Lto || joined(a,"-flto=")) lto=!is(a,"-fno-lto");
        if (s.key==Arch)
            p.disable_a53_fixes=!(is(a,"-march=armv8-a") || starts(a,"-march=armv8-a+"));
        if (s.group==Assembler) {
            for (uint32_t j=3; j<a.length; ++j)
                if (a.data[j]==',' && (j+1==a.length || a.data[j+1]==',')) return false;
        }
    }
    return lto;
}

// Use the same traversal for measurement and output. An apostrophe ends
// the quoted run, emits an escaped quote, then starts another quoted run.
struct Stream {
    uint8_t* out;
    uint64_t size=0;

    __device__ void byte(uint8_t c) {
        if (out) *out++=c;
        ++size;
    }

    __device__ void word(Text s) {
        if (size) byte(' ');
        byte('\'');
        for (uint32_t i=0; i<s.length; ++i) {
            if (s.data[i]=='\'') {
                byte('\'');
                byte('\\');
                byte('\'');
            }
            byte(s.data[i]);
        }
        byte('\'');
    }

    template<uint32_t N>
    __device__ void word(const char (&s)[N]) { word(Text{s,N-1}); }
};

__device__ inline void emit(const Options& options, const Plan& p, Stream& stream) {
    if (!p.last[OpenMP]) stream.word("-fno-openmp");
    if (!p.last[OpenACC]) stream.word("-fno-openacc");
    if (!p.last[Relocation] && options.default_pie) stream.word("-fPIE");
    if (!p.last[Protection]) stream.word("-fcf-protection=none");
    if (p.debug) stream.word("-g");
    if (p.debug==3) stream.word("-dD");
    if (p.disable_a53_fixes) {
        stream.word("-mno-fix-cortex-a53-835769");
        stream.word("-mno-fix-cortex-a53-843419");
    }
    constexpr Group order[]={Machine,Optimize,Warning,Feature,Param,Assembler};
    for (Group group : order) {
        for (uint32_t i=0; i<options.count; ++i) {
            Text a=options.args[i];
            // Only -W... and -Wa,... share a prefix between groups.
            if (a.data[1]!=(group==Assembler ? Warning : group)) continue;
            Selection s=select(a);
            if (s.group!=group || (s.key<Repeat && p.last[s.key]!=i+1)) continue;
            if (group==Assembler) {
                uint32_t start=4;
                for (uint32_t j=start; j<=a.length; ++j) {
                    if (j==a.length || a.data[j]==',') {
                        stream.word("-Xassembler");
                        stream.word(Text{a.data+start,j-start});
                        start=j+1;
                    }
                }
            } else stream.word(a);
            if (stream.size>UINT32_MAX) return;
        }
        if (group==Machine) {
            if (!p.last[Endian]) stream.word("-mlittle-endian");
            if (!p.last[Abi]) stream.word("-mabi=lp64");
        }
    }
    stream.byte(0);
}

__device__ inline bool measure(const Options& options, Plan& plan, uint32_t& bytes) {
    if (!prepare(options,plan)) return false;
    Stream counter{nullptr};
    emit(options,plan,counter);
    if (counter.size>UINT32_MAX) return false;
    bytes=(uint32_t)counter.size;
    return true;
}
} // namespace opts

__device__ inline bool measure_options(const Options& options, uint32_t& bytes) {
    opts::Plan plan{};
    return opts::measure(options,plan,bytes);
}

// Outputs and input must be disjoint. Neither output changes on failure.
__device__ inline bool write_options(const Options& options, uint8_t* out, uint32_t capacity,
                                     uint8_t* header, uint32_t header_capacity) {
    opts::Plan plan{};
    uint32_t bytes;
    if (!out || !header || header_capacity<header_size ||
        !opts::measure(options,plan,bytes) || capacity<bytes) return false;
    opts::Stream stream{out};
    opts::emit(options,plan,stream);
    // GCC lto_section: LE16 major/minor, slim, padding, LE16 compression.
    header[0]=16;
    header[1]=header[2]=header[3]=0;
    header[4]=!plan.fat;
    header[5]=0;
    header[6]=static_cast<uint8_t>(options.compression);
    header[7]=0;
    return true;
}
} // namespace a64_lto
