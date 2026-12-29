#pragma once

// Selected MRS forms for the ARM64 Linux system-register macros.
// The operand is the integer accumulator x8. Keep the whitelist exact
// so a second instruction or an unknown register is diagnosed.
__device__ inline unsigned a64_mrs(const char* text, unsigned n) {
    if (n < 9 || !dev_streq_cstr(text,4,"mrs ")) return 0;
    unsigned start = dev_streq_cstr(text+4,4,"%0, ") ? 8 :
                     dev_streq_cstr(text+4,5,"%x0, ") ? 9 : 0;
    if (!start) return 0;
    auto reg = [&](const char* name) { return dev_streq_cstr(text+start,n-start,name); };
    if (reg("sp_el0")) return 0xd5384108;
    if (reg("ctr_el0")) return 0xd53b0028;
    if (reg("tpidr_el0")) return 0xd53bd048;
    if (reg("tpidr_el1")) return 0xd538d088;
    if (reg("tpidr_el2")) return 0xd53cd048;
    if (reg("cntvct_el0")) return 0xd53be048;
    if (reg("cntpct_el0")) return 0xd53be028;
    if (reg("cntfrq_el0")) return 0xd53be008;
    if (reg("midr_el1")) return 0xd5380008;
    if (reg("mpidr_el1")) return 0xd53800a8;
    if (reg("daif")) return 0xd53b4228;
    if (reg("tcr_el1")) return 0xd5382048;
    if (reg("CurrentEL") || reg("currentel")) return 0xd5384248;
    if (reg("cntkctl_el1")) return 0xd538e108;
    if (reg("cntp_ctl_el0")) return 0xd53be228;
    if (reg("cntv_ctl_el0")) return 0xd53be328;
    if (reg("cpacr_el1")) return 0xd5381048;
    if (reg("sctlr_el1")) return 0xd5381008;
    return 0;
}
