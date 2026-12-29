typedef struct {
    unsigned short tag, key;
    unsigned index;
    const void *link;
    unsigned long spare;
} entry;

int key_diff(const void *x, const void *y) {
    const entry *a = x, *b = y;
    return a->key - b->key;
}

int reverse_index(const entry *a, const entry *b) {
    return b->index - a->index;
}

int indirect_diff(const void *x, const void *y) {
    const entry *a = *(const entry *const *)x;
    const entry *b = *(const entry *const *)y;
    return (int)a->index - (int)b->index;
}

int nested_diff(const entry *const *a, const entry *const *b) {
    return (int)(*a)->index - (int)(*b)->index;
}

_Bool different_link(const entry *a, const void *b) {
    return a->link != b;
}

_Bool same_link(entry a, entry b) {
    return a.link == b.link;
}

_Bool accept(const entry *a, const void *b) {
    (void)a;
    (void)b;
    return 1;
}

typedef struct { unsigned pad; unsigned short dim[3]; } box;
unsigned volume(const box *p) {
    return p->dim[0] * p->dim[1] * p->dim[2];
}

// Similar shapes with observable stores, signed loads and reused factors.
int change_key(entry *a, const entry *b) {
    a->key = 3;
    return a->key - b->key;
}
int signed_diff(const short *a, const short *b) {
    return *a - *b;
}
unsigned square_area(const box *p) {
    unsigned side = p->dim[0];
    return side * side * p->dim[2];
}
