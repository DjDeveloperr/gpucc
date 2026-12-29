typedef unsigned short u16;
typedef __fp16 storage_half;
union bits16 { storage_half h; u16 u; };

u16 pack16(float x) {
    union bits16 v;
    v.h = (__fp16)x;
    return v.u;
}

float unpack16(u16 x) {
    union bits16 v;
    v.u = x;
    return v.h;
}

_Float16 narrow16(double x) { return (_Float16)x; }
double widen16(_Float16 x) { return x; }
u16 copy_bits16(float x) {
    _Float16 h = x;
    u16 bits;
    __builtin_memcpy(&bits, &h, sizeof(h));
    return bits;
}

float round16(float x) { return (float)(__fp16)x; }
float assign16(storage_half *p, float x) { return p[1] = x; }
void copy16(_Float16 *dst, const _Float16 *src) { dst[1] = src[1]; }
int layout16(void) {
    return sizeof(__fp16) + 10 * sizeof(_Float16) +
           100 * __alignof__(__fp16) + 1000 * __alignof__(_Float16);
}

int to_int16(storage_half x) { return (int)x; }
storage_half from_int16(unsigned x) { return (storage_half)x; }
float promote16(storage_half x, storage_half y) { return x + y; }

extern _Float16 receive16(_Float16, _Float16, _Float16, _Float16, _Float16,
                          _Float16, _Float16, _Float16, _Float16);
float send16(float x) { return receive16(1, 2, 3, 4, 5, 6, 7, 8, x); }

_Float16 constants16[] = {
    -0.0, 0x1p-25, 0x1p-24, 0x1p-14, 0x1.002p0, 0x1.006p0,
    0x1.0020000000001p0, 0x1.0020000000001p0f, 65504, 65520,
    1.0 / 3.0, -__builtin_inf(), __builtin_nan("")
};
