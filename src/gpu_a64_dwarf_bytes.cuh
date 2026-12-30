#pragma once

// Shared DWARF32 stream. A null output sizes the section before allocation.
struct A64DwarfBytes {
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

    __device__ void string(const char* s, unsigned len) {
        if (out) for (unsigned i=0; i<len; ++i) out[pos+i] = s[i];
        pos += len;
        byte(0);
    }
};
