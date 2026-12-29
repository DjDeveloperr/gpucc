#include <assert.h>
#include <sys/mman.h>
#include <unistd.h>
typedef struct { unsigned long lo, hi; } pair;
typedef struct { int x, y, z; } triple;
typedef struct { unsigned char a, b, c; } bytes;
typedef struct { int i; } single;
pair swap(pair), round_trip(pair);
triple rotate(triple);
bytes tail(const bytes *);
int get_i(single);
unsigned long spill(long, long, long, long, long, long, long, pair, long);
unsigned long call_spill(pair);

pair callback(pair p) { return (pair){p.hi + 1, p.lo - 2}; }
unsigned long sum(long a, long b, long c, long d, long e, long f, long g, pair p, long h) {
    return a + b + c + d + e + f + g + p.lo + 2*p.hi + 3*h;
}
typedef struct { long x, y, z; } big;
big transform(long, big, long), use_expand(long, big, long);
big expand(long a, big b, long c) { return (big){b.y - c, b.z + a, b.x - 3}; }

typedef struct { long tag; const void *link; } record;
typedef struct { record info; unsigned char indices[16]; } selection;
selection change_selection(selection, int), forward_selection(selection, int);
long spilled_selection(long, long, long, long, long, long, long, long, selection, int);
selection adjust(selection a, int index) {
    a.info.tag += 5;
    a.indices[index] ^= 0x80;
    return a;
}

int main(void) {
    int marker;
    selection sel = {{23, &marker}, {0}};
    sel.indices[15] = 255;
    selection changed = change_selection(sel, 15);
    assert(changed.info.tag == 22 && changed.info.link == &marker && changed.indices[15] == 2);
    changed = forward_selection(sel, 15);
    assert(changed.info.tag == 28 && changed.info.link == &marker && changed.indices[15] == 127);
    assert(spilled_selection(1,2,3,4,5,6,7,8,sel,15) == 287);
    assert(sel.info.tag == 23 && sel.indices[15] == 255);
    big orig = {12, 21, 35};
    big r = transform(5, orig, 7);
    assert(r.x == 17 && r.y == 21 && r.z == 28);
    r = use_expand(5, orig, 7);
    assert(r.x == 14 && r.y == 40 && r.z == 9);
    assert(orig.x == 12 && orig.y == 21 && orig.z == 35);
    assert(get_i((single){-91}) == -91);
    pair p = {0x1234567887654321ul, 0x98765432abcdef01ul};
    pair q = swap(p);
    assert(q.lo == p.hi && q.hi == p.lo);
    q = round_trip(p);
    assert(q.lo == p.hi + 1 && q.hi == p.lo - 2);
    triple t = rotate((triple){-10, 13, 21});
    assert(t.x == 13 && t.y == 21 && t.z == -10);
    unsigned long expected = sum(1,2,3,4,5,6,7,p,9);
    assert(spill(1,2,3,4,5,6,7,p,9) == expected);
    assert(call_spill(p) == expected);

    long page = sysconf(_SC_PAGESIZE);
    char *base = mmap(NULL, 2*page, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0);
    assert(base != MAP_FAILED && !mprotect(base+page, page, PROT_NONE));
    bytes *end = (bytes *)(base + page - sizeof(bytes));
    *end = (bytes){1,2,3};
    bytes copy = tail(end);
    assert(copy.a == 1 && copy.b == 2 && copy.c == 3);
    munmap(base, 2*page);
}
