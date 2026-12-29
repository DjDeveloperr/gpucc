#include <assert.h>
#include <stddef.h>
#include <stdatomic.h>

struct item { int key; int data[2]; };
typedef _Atomic(struct item *) cursor;
typedef short row[3];
enum color { RED, BLUE };
struct opaque { long value; };

extern int *fetch_forward(_Atomic(int *) *, int);
extern int *fetch_back(_Atomic(int *) *, ptrdiff_t);
extern struct item *take_items(volatile cursor *, ptrdiff_t);
extern struct item *return_items(cursor *, int);
extern struct item *post_inc(cursor *), *post_dec(cursor *);
extern struct item *pre_inc(cursor *), *pre_dec(cursor *);
extern struct item *advance_by(cursor *, int), *retreat_by(cursor *, long);
extern row *fetch_row(_Atomic(row *) *, int);
extern int *fetch_once(_Atomic(int *) *, int *);
extern enum color *next_color(_Atomic(enum color *) *);
extern struct opaque **next_slot(_Atomic(struct opaque **) *);
extern struct opaque *swap_opaque(_Atomic(struct opaque *) *, struct opaque *);
extern int *gnu_before(_Atomic(int *) *, long);
extern int *gnu_after(int **, long), *legacy_after(int **, long);

int main(void) {
    int ints[16];
    _Atomic(int *) p = ints + 6;
    assert(fetch_forward(&p, -3) == ints + 6 && p == ints + 3);
    assert(fetch_back(&p, -2) == ints + 3 && p == ints + 5);
    assert(fetch_forward(&p, 0) == ints + 5 && p == ints + 5);

    struct item items[16];
    cursor c = items + 3;
    assert(take_items(&c, 5) == items + 3 && c == items + 8);
    assert(return_items(&c, 2) == items + 8 && c == items + 6);
    assert(post_inc(&c) == items + 6 && c == items + 7);
    assert(post_dec(&c) == items + 7 && c == items + 6);
    assert(pre_inc(&c) == items + 7 && c == items + 7);
    assert(pre_dec(&c) == items + 6 && c == items + 6);
    assert(advance_by(&c, -3) == items + 3 && c == items + 3);
    assert(retreat_by(&c, -7) == items + 10 && c == items + 10);

    row rows[8];
    _Atomic(row *) r = rows;
    assert(fetch_row(&r, 5) == rows && r == rows + 5);
    _Atomic(int *) slots[2] = {ints, ints + 1};
    int args[3] = {1, 3, memory_order_acquire};
    assert(fetch_once(slots, args) == ints + 1);
    assert(slots[0] == ints && slots[1] == ints + 4);
    assert(args[0] == 2 && args[1] == 4 && args[2] == memory_order_acquire + 1);

    enum color colors[2];
    _Atomic(enum color *) color = colors;
    assert(next_color(&color) == colors + 1 && color == colors + 1);

    struct opaque *addresses[2];
    _Atomic(struct opaque **) address = addresses;
    assert(next_slot(&address) == addresses && address == addresses + 1);
    struct opaque o[2];
    _Atomic(struct opaque *) q = o;
    assert(swap_opaque(&q, o + 1) == o && q == o + 1);

    assert(gnu_before(&p, sizeof(int)) == ints + 5 && p == ints + 6);
    int *plain = ints + 6;
    assert(gnu_after(&plain, sizeof(int)) == ints + 5 && plain == ints + 5);
    assert(legacy_after(&plain, sizeof(int)) == ints + 6 && plain == ints + 6);
}
