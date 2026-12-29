// Compare both kernels at EL1, including each CRC8 polynomial and direction.
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned long size;
#define PAIR(type, name, args) extern type name args, ref_##name args
PAIR(u8, crc7_be, (u8, const u8 *, size));
PAIR(void, crc8_populate_msb, (u8 *, u8));
PAIR(void, crc8_populate_lsb, (u8 *, u8));
PAIR(u8, crc8, (const u8 *, const u8 *, size, u8));
PAIR(u16, crc16, (u16, const u8 *, size));
PAIR(u16, crc_itu_t, (u16, const u8 *, size));

const char *compare(void) {
    u8 data[1056], table[258], control[258];
    unsigned state = 17;
    for (unsigned i=0; i<sizeof data; ++i) {
        state = state * 1664525u + 1013904223u;
        data[i] = state >> 24;
    }
    for (unsigned i=0; i<512; ++i) {
        for (unsigned j=0; j<258; ++j) {
            table[j] = 0x55;
            control[j] = 0xaa;
        }
        if (i<256) {
            crc8_populate_lsb(table+1,i);
            ref_crc8_populate_lsb(control+1,i);
        } else {
            crc8_populate_msb(table+1,i);
            ref_crc8_populate_msb(control+1,i);
        }
        if (table[0]!=0x55 || table[257]!=0x55 || control[0]!=0xaa || control[257]!=0xaa)
            return "crc8 guard";
        for (unsigned j=1; j<=256; ++j)
            if (table[j]!=control[j]) return "crc8 polynomial";
        for (unsigned j=0; j<32; ++j) {
            state = state * 1664525u + 1013904223u;
            u16 seed = state >> 16;
            unsigned n = j<16 ? j : (state & 1023);
            const u8 *p = data+j;
            if (crc7_be(seed,p,n)!=ref_crc7_be(seed,p,n)) return "crc7_be";
            if (crc8(table+1,p,n,seed)!=ref_crc8(control+1,p,n,seed)) return "crc8";
            if (crc16(seed,p,n)!=ref_crc16(seed,p,n)) return "crc16";
            if (crc_itu_t(seed,p,n)!=ref_crc_itu_t(seed,p,n)) return "crc_itu_t";
        }
    }
    return 0;
}
