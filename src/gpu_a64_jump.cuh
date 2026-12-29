#pragma once
#include "gpu_types.cuh"

// A Linux static key selects a single, runtime-patchable NOP or B.
// Keep the instruction and its alternate edge together through lowering.
struct A64JumpSite {
    uint32_t key, addend, pc, target, next;
};

__device__ inline A64JumpSite& a64_jump_site(const TuEnv& env, unsigned id) {
    return *reinterpret_cast<A64JumpSite*>(env.asm_text + id - 1);
}

// Require the complete arm64 jump-label template. Do not accept additional
// instructions, alternate expressions, a second label or different flags.
static __device__ __noinline__ bool a64_parse_jump(const char* text, unsigned length,
                                                  const char* name, unsigned size, bool& branch) {
    unsigned i=0;
    auto space = [&]() {
        while (i<length && (text[i]==' ' || text[i]=='\t')) ++i;
    };
    auto accept = [&](const char* value) {
        space();
        unsigned j=i;
        while (*value) if (j>=length || text[j++]!=*value++) return false;
        i=j;
        return true;
    };
    auto label = [&]() {
        if (!accept("%l[") || i+size>=length) return false;
        for (unsigned j=0; j<size; ++j) if (text[i++]!=name[j]) return false;
        return text[i++]==']';
    };
    if (!accept("1:")) return false;
    branch=accept("b");
    if (branch ? !label() : !accept("nop")) return false;
    if (!accept("\n") || !accept(".pushsection") || !accept("__jump_table") ||
        !accept(",") || !accept("\"aw\"") || !accept("\n") ||
        !accept(".align") || !accept("3") || !accept("\n") ||
        !accept(".long") || !accept("1b") || !accept("-") || !accept(".") || !accept(",") ||
        !label() || !accept("-") || !accept(".") || !accept("\n") ||
        !accept(".quad") || !accept("%c0") || !accept("-") || !accept(".") ||
        !accept("\n") || !accept(".popsection")) return false;
    accept("\n");
    space();
    return i==length;
}
