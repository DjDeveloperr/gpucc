#include <stddef.h>
#include <stdatomic.h>

int *fetch_forward(_Atomic(int *) *p, int n) {
    return atomic_fetch_add_explicit(p, n, memory_order_relaxed);
}

int *fetch_back(int * _Atomic *p, ptrdiff_t n) {
    return atomic_fetch_sub_explicit(p, n, memory_order_release);
}

struct item;
typedef _Atomic(struct item *) cursor;
struct item { int key; int data[2]; };

struct item *take_items(volatile cursor *p, ptrdiff_t n) {
    return atomic_fetch_add(p, n);
}

struct item *return_items(cursor *p, int n) {
    return atomic_fetch_sub(p, n);
}

struct item *post_inc(cursor *p) { return (*p)++; }
struct item *post_dec(cursor *p) { return (*p)--; }
struct item *pre_inc(cursor *p) { return ++*p; }
struct item *pre_dec(cursor *p) { return --*p; }
struct item *advance_by(cursor *p, int n) { return *p += n; }
struct item *retreat_by(cursor *p, long n) { return *p -= n; }

typedef short row[3];
row *fetch_row(_Atomic(row *) *p, int n) {
    return atomic_fetch_add_explicit(p, n, memory_order_acquire);
}

int *fetch_once(_Atomic(int *) *p, int *args) {
    return atomic_fetch_add_explicit(&p[args[0]++], args[1]++, args[2]++);
}

enum color { RED, BLUE };
enum color *next_color(_Atomic(enum color *) *p) { return ++*p; }

struct opaque;
struct opaque **next_slot(_Atomic(struct opaque **) *p) { return (*p)++; }

struct opaque *swap_opaque(_Atomic(struct opaque *) *p, struct opaque *next) {
    return atomic_exchange(p, next);
}

// GNU builtins count bytes even when the pointer object is atomic.
int *gnu_before(_Atomic(int *) *p, long bytes) {
    return __atomic_fetch_add(p, bytes, __ATOMIC_RELAXED);
}

int *gnu_after(int **p, long bytes) {
    return __atomic_sub_fetch(p, bytes, __ATOMIC_ACQ_REL);
}

int *legacy_after(int **p, long bytes) {
    return __sync_add_and_fetch(p, bytes);
}
