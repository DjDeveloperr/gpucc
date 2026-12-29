#include <assert.h>
#include <stdatomic.h>

#define CHECK_NAND(width, T) do { \
    extern T old##width(T *, T), new##width(T *, T); \
    T data[] = {1, (T)0xf3661234beef357aUL, 2}; \
    T a = data[1], b = (T)0xdeadbeef0077a5e1UL, c = (T)~(a & b); \
    assert(old##width(data+1, b) == a && data[1] == c); \
    assert(new##width(data+1, a) == (T)~(c & a) && data[1] == (T)~(c & a)); \
    assert(data[0] == 1 && data[2] == 2); \
} while (0)

typedef int cas_fn(unsigned *, unsigned *, unsigned);
extern cas_fn relaxed, acquire, release, both;
extern int dynamic(unsigned *, unsigned *, unsigned, int *);
struct state { atomic_int value; atomic_bool ready; };
extern long publish(struct state *, int);
extern int transfer(struct state *, int);
extern unsigned advance(atomic_uint *), reserve(atomic_uint *);
extern int replace(atomic_uint *, unsigned *, unsigned);
extern unsigned change(atomic_uint *, unsigned);
extern unsigned long legacy_take(unsigned long *, unsigned long);
extern int set_byte(void *);
extern int take(atomic_flag *);
extern void drop(atomic_flag *);
extern void read_fence(void), write_fence(void), compiler_only(void);

int main(void) {
    CHECK_NAND(8, unsigned char);
    CHECK_NAND(16, short);
    CHECK_NAND(32, unsigned);
    CHECK_NAND(64, unsigned long);
    cas_fn *ops[] = {relaxed, acquire, release, both};
    for (int i = 0; i < 4; ++i) {
        unsigned x = 0xdeadbeef, expected = 0;
        assert(!ops[i](&x, &expected, 1) && expected == x && x == 0xdeadbeef);
        assert(ops[i](&x, &expected, 1) && expected == 0xdeadbeef && x == 1);
    }
    unsigned x = 42, expected = 0;
    int args[] = {0, __ATOMIC_RELEASE, __ATOMIC_RELAXED};
    assert(!dynamic(&x, &expected, 5, args) && expected == x && x == 42);
    assert(args[0] == 1 && args[1] == 4 && args[2] == 1);
    assert(dynamic(&x, &expected, 5, args) && x == 5 && expected == 42);
    assert(args[0] == 2 && args[1] == 5 && args[2] == 2);

    struct state s = {0};
    assert(publish(&s, -19) == -19 && s.value == -19 && s.ready);
    assert(transfer(&s, -31) == -31 && s.value == -31);
    atomic_uint count = 0;
    assert(advance(&count) == 0 && reserve(&count) == 1 && count == 2);
    assert(!replace(&count, &expected, 7) && expected == 2);
    assert(replace(&count, &expected, 7) && count == 7);
    assert(change(&count, 3) == 3 && count == 3);
    unsigned long word = 0xabcdef0987654321UL;
    assert(legacy_take(&word, 0x123456789abcdef0UL) == 0xabcdef0987654321UL);
    assert(word == 0x123456789abcdef0UL);
    unsigned char bytes[] = {9, 0, 8};
    assert(!set_byte(bytes+1) && set_byte(bytes+1));
    assert(bytes[0] == 9 && bytes[1] == 1 && bytes[2] == 8);
    atomic_flag flag = ATOMIC_FLAG_INIT;
    assert(!take(&flag) && take(&flag));
    drop(&flag);
    assert(!take(&flag));
    read_fence();
    write_fence();
    compiler_only();
}
