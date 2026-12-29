typedef unsigned long U;
typedef unsigned __int128 W;
typedef __int128 S;

void wide(U a, U b, U c, U d, unsigned n, U *out) {
    W x = ((W)a << 64) | b;
    W y = ((W)c << 64) | d;
    W p = x * y + a;
    W q = y - x;
    W t = (x << n) ^ (y >> n);
    W m = (W)b * d + c;
    out[0] = p;
    out[1] = p >> 64;
    out[2] = q;
    out[3] = q >> 64;
    out[4] = t;
    out[5] = t >> 64;
    out[6] = m;
    out[7] = m >> 64;
    out[8] = (S)x >> n;
    out[9] = ((S)x >> n) >> 64;
    out[10] = (x < y) + 2*(x == y) + 4*((S)x > (S)y);
    out[11] = ((W)(long)b + y) >> 64;
    out[12] = ((S)b + (S)d) >> 64;
    out[13] = ((x & y) | ((W)(long)a ^ x)) >> 64;
    out[14] = (x >= y) + 2*(x != y) + 4*((S)x <= (S)y);
}
