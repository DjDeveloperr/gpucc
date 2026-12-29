typedef struct { unsigned long lo, hi; } pair;
typedef struct { int x, y, z; } triple;
typedef struct { unsigned char a, b, c; } bytes;
typedef struct { int i; } single;

pair swap(pair p) {
    pair q = { p.hi, p.lo };
    return q;
}
triple rotate(triple p) {
    triple q = { p.y, p.z, p.x };
    return q;
}
bytes tail(const bytes *p) { return *p; }
int get_i(single p) { return p.i; }

extern pair callback(pair p);
pair round_trip(pair p) { return callback(p); }

unsigned long spill(long a, long b, long c, long d, long e, long f, long g, pair p, long h) {
    return a + b + c + d + e + f + g + p.lo + 2*p.hi + 3*h;
}
extern unsigned long sum(long, long, long, long, long, long, long, pair, long);
unsigned long call_spill(pair p) { return sum(1, 2, 3, 4, 5, 6, 7, p, 9); }

typedef struct { long x, y, z; } big;
extern big expand(long a, big b, long c);

big transform(long a, big b, long c) {
    b.x += a;
    b.z -= c;
    return b;
}
big use_expand(long a, big p, long b) { return expand(a, p, b); }

typedef struct { long tag; const void *link; } record;
typedef struct { record info; unsigned char indices[16]; } selection;
extern selection adjust(selection, int);
selection change_selection(selection a, int index) {
    a.indices[index] += 3;
    a.info.tag -= 1;
    return a;
}
selection forward_selection(selection a, int index) {
    return adjust(a, index);
}
long spilled_selection(long a, long b, long c, long d, long e, long f, long g, long h,
                       selection s, int index) {
    return a + h + s.info.tag + s.indices[index];
}
