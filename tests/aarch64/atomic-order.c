#include <stdatomic.h>

#define NAND(width, T) \
T old##width(T *p, T mask) { return __atomic_fetch_nand(p, mask, __ATOMIC_RELAXED); } \
T new##width(T *p, T mask) { return __atomic_nand_fetch(p, mask, __ATOMIC_ACQ_REL); }
NAND(8, unsigned char)
NAND(16, short)
NAND(32, unsigned)
NAND(64, unsigned long)

#define CAS(name, success, failure) \
int name(unsigned *p, unsigned *expected, unsigned next) { \
    return __atomic_compare_exchange_n(p, expected, next, 1, success, failure); \
}
CAS(relaxed, (__ATOMIC_RELAXED), __ATOMIC_RELAXED)
CAS(acquire, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)
CAS(release, __ATOMIC_RELEASE, __ATOMIC_RELAXED)
CAS(both, __ATOMIC_RELEASE, __ATOMIC_ACQUIRE)

int dynamic(unsigned *p, unsigned *expected, unsigned next, int *args) {
    return __atomic_compare_exchange_n(p, expected, next, args[0]++, args[1]++, args[2]++);
}

struct state { atomic_int value; atomic_bool ready; };
long publish(struct state *s, int n) {
    s->value = n;
    s->ready = 1;
    return s->ready ? s->value : 0;
}

int transfer(struct state *s, int value) {
    atomic_store_explicit(&s->value, value, memory_order_release);
    return atomic_load_explicit(&s->value, memory_order_acquire);
}

unsigned advance(atomic_uint *p) {
    return (*p)++;
}

unsigned reserve(atomic_uint *p) {
    return atomic_fetch_add_explicit(p, 1, memory_order_relaxed);
}

int replace(atomic_uint *p, unsigned *expected, unsigned next) {
    return atomic_compare_exchange_weak_explicit(p, expected, next,
                                                 memory_order_release, memory_order_relaxed);
}

unsigned change(_Atomic(unsigned) *p, unsigned bits) {
    *p ^= bits;
    return --*p;
}

unsigned long legacy_take(unsigned long *p, unsigned long n) {
    return __sync_lock_test_and_set(p, n);
}

int set_byte(void *p) {
    return __atomic_test_and_set(p, __ATOMIC_RELAXED);
}

int take(atomic_flag *p) {
    return atomic_flag_test_and_set_explicit(p, memory_order_acquire);
}

void drop(atomic_flag *p) {
    atomic_flag_clear_explicit(p, memory_order_release);
}

void read_fence(void) { atomic_thread_fence(memory_order_acquire); }
void write_fence(void) { __atomic_thread_fence(__ATOMIC_RELEASE); }
void compiler_only(void) {
    atomic_signal_fence(memory_order_seq_cst);
    __atomic_thread_fence(__ATOMIC_RELAXED);
}
