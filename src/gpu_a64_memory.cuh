#pragma once

namespace a64_memory {
enum Kind : unsigned char { None, Copy, Fill, Zero };
constexpr unsigned MaxBytes = 256;

// x0 = destination, x1 = source or int fill, x8 = result. Use only GPRs
// even for paired transfers so this also works with -mgeneral-regs-only.
template<class Emitter>
__device__ void lower(Emitter& a, unsigned kind, unsigned bytes) {
    a.emit(0xaa0003e8); // mov x8,x0
    if (!bytes) return;
    bool copy = kind == Copy;
    if (a.strict) {
        // Neither pointer is known aligned. Keep the expansion bounded.
        a.emit(0xd280000c | (bytes << 5)); // mov x12,#bytes
        if (copy) a.emit(0x38401429); // ldrb w9,[x1],#1
        a.emit(0x38001400 | (copy ? 9 : kind == Zero ? 31 : 1)); // strb wN,[x0],#1
        a.emit(0xf100058c); // subs x12,x12,#1
        a.emit(copy ? 0x54ffffa1 : 0x54ffffc1); // b.ne
        return;
    }

    unsigned data = kind == Zero ? 31 : 9;
    if (kind == Fill) {
        // Replicate only the low byte of the converted int.
        if (bytes == 1) data = 1;
        else {
            a.emit(0x53001c29); // uxtb w9,w1
            for (unsigned n=1; n<8 && n*2<=bytes; n*=2)
                a.emit(0xaa090129 | (n*8 << 10)); // orr x9,x9,x9,lsl #shift
        }
    }

    unsigned offset = 0;
    for (; offset+16<=bytes; offset+=16) {
        unsigned disp = (offset/8) << 15;
        if (copy) a.emit(0xa9403029 | disp); // ldp x9,x12,[x1,#offset]
        a.emit(0xa9000000 | disp | ((copy ? 12 : data) << 10) | data); // stp
    }
    // Exactly decompose the remainder. Neither end may cross a page boundary
    // outside the requested interval, even when the pointers are unaligned.
    for (int shift=3; shift>=0; --shift) {
        if (!(bytes & (1u << shift))) continue;
        unsigned field = (unsigned(shift) << 30) | ((offset >> shift) << 10);
        if (copy) a.emit(0x39400029 | field); // ldr[b/h] w9/x9,[x1,#offset]
        a.emit(0x39000000 | field | data); // str[b/h] w/x,[x0,#offset]
        offset += 1u << shift;
    }
}
} // namespace a64_memory
