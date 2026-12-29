#pragma once

namespace a64_memory {
enum Kind : unsigned char { None, Copy, Fill, Zero, Move, MoveRuntime };
constexpr unsigned MaxBytes = 256;

// x12 is a nonzero byte count divisible by the step. Copy from the high
// end when dst > src, so a store never destroys a pending load.
template<class Emitter>
__device__ void move_loop(Emitter& a, bool wide) {
    unsigned sub = wide ? 0xf100218c : 0xf100058c; // subs x12,x12,#8 or #1
    a.emit(0xeb01001f); // cmp x0,x1
    a.emit(0x540000c9); // b.ls forward
    a.emit(sub);
    a.emit(wide ? 0xf86c6829 : 0x386c6829); // ldr[b] x9/w9,[x1,x12]
    a.emit(wide ? 0xf82c6809 : 0x382c6809); // str[b] x9/w9,[x0,x12]
    a.emit(0x54ffffa1); // b.ne -12
    a.emit(0x14000005); // b done
    a.emit(wide ? 0xf8408429 : 0x38401429); // forward: ldr[b] x9/w9,[x1],#step
    a.emit(wide ? 0xf8008409 : 0x38001409); // str[b] x9/w9,[x0],#step
    a.emit(sub);
    a.emit(0x54ffffa1); // b.ne -12
}

// x0 = destination, x1 = source or int fill, x8 = result. Use only GPRs
// even for paired transfers so this also works with -mgeneral-regs-only.
template<class Emitter>
__device__ void lower(Emitter& a, unsigned kind, unsigned bytes) {
    if (kind == MoveRuntime) a.emit(0xaa0803ec); // mov x12,x8 (size)
    a.emit(0xaa0003e8); // mov x8,x0
    if (kind == MoveRuntime) {
        a.emit(0xb400018c); // cbz x12,done
        move_loop(a,false);
        return;
    }
    if (!bytes) return;
    if (kind == Move) {
        if (a.strict || bytes > 16) {
            // Save the last word before either loop. It may overlap the
            // prefix, but both stores write identical bytes there.
            static_assert(MaxBytes - 8 <= 255, "LDUR/STUR tail needs a signed 9-bit offset");
            unsigned prefix = a.strict ? bytes : (bytes & ~7u);
            if (prefix != bytes) a.emit(0xf840002d | ((bytes-8)<<12)); // ldur x13,[x1,#tail]
            a.emit(0xd280000c | (prefix << 5)); // mov x12,#prefix
            move_loop(a,!a.strict);
            if (prefix != bytes) a.emit(0xf800010d | ((bytes-8)<<12)); // stur x13,[x8,#tail]
            return;
        }
        if (bytes & (bytes-1)) {
            // Load both ends before storing anything, even for a one-byte overlap.
            unsigned shift = bytes < 4 ? 1 : bytes < 8 ? 2 : 3;
            unsigned size_field = shift << 30;
            unsigned tail = (bytes - (1u << shift)) << 12;
            a.emit(0x39400029 | size_field);        // ldr[h] w9/x9,[x1]
            a.emit(0x3840002c | size_field | tail); // ldur[h] w12/x12,[x1,#tail]
            a.emit(0x39000009 | size_field);        // str[h] w9/x9,[x0]
            a.emit(0x3800000c | size_field | tail); // stur[h] w12/x12,[x0,#tail]
            return;
        }
        kind = Copy; // One load/store or a single LDP/STP pair.
    }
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
