#pragma once
#include "gpu_types.cuh"

// Keep Linux static keys, callbacks and replacement instructions in
// emission order until function and section offsets are known.
struct A64JumpSite {
    // Bit 16 is internal and distinguishes inline alternatives (including
    // capability zero) from callbacks (bit 15) and static keys (zero).
    static constexpr unsigned Inline = 1u<<16;
    uint32_t key, addend, pc, target, next;
    uint32_t capability;
    // For inline alternatives key holds the replacement word and target
    // is its byte offset in the containing executable section.
    __device__ bool replacement() const { return capability & Inline; }
};

__device__ inline A64JumpSite& a64_jump_site(const TuEnv& env, unsigned id) {
    return *reinterpret_cast<A64JumpSite*>(env.asm_text + id - 1);
}

// Require the complete arm64 jump-label template. Do not accept additional
// instructions, alternate expressions, a second label or different flags.
static __device__ __noinline__ bool a64_parse_jump(const char* text, unsigned length,
                                                  const char* name, unsigned size, bool& branch, bool alternative = false) {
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
    // Linux arm64 callback alternative. The original instruction is a
    // branch and the callback replaces it with a NOP if the cap is set.
    // This template has no replacement instruction bytes.
    if (alternative) {
        branch = true;
        if (!accept("661:") || !accept("\n") || !accept("b") || !label() ||
            !accept("\n") || !accept("662:") || !accept("\n") ||
            !accept(".pushsection") || !accept(".altinstructions") || !accept(",") ||
            !accept("\"a\"") || !accept("\n") ||
            !accept(".word") || !accept("661b") || !accept("-") || !accept(".") || !accept("\n") ||
            !accept(".word") || !accept("alt_cb_patch_nops") || !accept("-") || !accept(".") || !accept("\n") ||
            !accept(".hword") || !accept("(") || !accept("1") || !accept("<<") || !accept("15") ||
            !accept(")") || !accept("|") || !accept("(") || !accept("%[cpucap]") ||
            !accept(")") || !accept("\n") ||
            !accept(".byte") || !accept("662b-661b") || !accept("\n") ||
            !accept(".byte") || !accept("664f-663f") || !accept("\n") ||
            !accept(".popsection") || !accept("\n") || !accept("663:") ||
            !accept("\n") || !accept("664:")) return false;
        accept("\n");
        space();
        return i==length;
    }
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
