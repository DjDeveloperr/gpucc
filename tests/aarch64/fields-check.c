#include <assert.h>

typedef struct {
    unsigned short tag, key;
    unsigned index;
    const void *link;
    unsigned long spare;
} entry;
typedef struct { unsigned pad; unsigned short dim[3]; } box;

int key_diff(const void *, const void *);
int reverse_index(const entry *, const entry *);
int indirect_diff(const void *, const void *);
int nested_diff(const entry *const *, const entry *const *);
_Bool different_link(const entry *, const void *);
_Bool same_link(entry, entry);
_Bool accept(const entry *, const void *);
unsigned volume(const box *);
int change_key(entry *, const entry *);
int signed_diff(const short *, const short *);
unsigned square_area(const box *);

int main(void) {
    entry a = {1, 0, 0, &a, 81}, b = {2, 0, 0, &b, 82};
    const entry *p = &a, *q = &b;
    assert(accept(0, 0));
    // Identical low words must not turn a pointer comparison into a match.
    b.link = (const void *)((unsigned long)a.link ^ (1ul << 36));
    assert(different_link(&a, b.link) && !same_link(a, b));
    unsigned state = 41;
    for (unsigned i = 0; i < 4096; ++i) {
        state = state * 1664525u + 1013904223u;
        a.key = state;
        b.key = state >> 16;
        a.index = state & 0x7fffffff;
        b.index = (state >> 1) ^ 0x45678;
        b.link = i % 3 == 0 ? &a : i % 3 == 1 ? &b : 0;
        assert(key_diff(&a, &b) == a.key - b.key);
        int diff = (int)a.index - (int)b.index;
        assert(reverse_index(&a, &b) == -diff);
        assert(indirect_diff(&p, &q) == diff);
        assert(nested_diff(&p, &q) == diff);
        assert(nested_diff(&p, &p) == 0);
        assert(different_link(&a, b.link) == (a.link != b.link));
        assert(same_link(a, b) == (a.link == b.link));
        box bounds = {17, {a.key & 1023, b.key & 1023, i & 1023}};
        assert(volume(&bounds) == (a.key & 1023u) * (b.key & 1023u) * (i & 1023u));
        assert(square_area(&bounds) == (a.key & 1023u) * (a.key & 1023u) * (i & 1023u));
        short x = a.key, y = b.key;
        assert(signed_diff(&x, &y) == x - y);
        assert(change_key(&a, &b) == 3 - b.key && a.key == 3);
    }
}
