#if __ATOMIC_RELAXED != 0 || __ATOMIC_CONSUME != 1 || __ATOMIC_ACQUIRE != 2 || __ATOMIC_RELEASE != 3 || __ATOMIC_ACQ_REL != 4 || __ATOMIC_SEQ_CST != 5
#error invalid memory order definitions
#endif
#define OPS(suffix, type) \
long add##suffix(type *p, long n) { return __atomic_add_fetch(p,n,__ATOMIC_ACQ_REL); } \
long sub##suffix(type *p, long n) { return __atomic_fetch_sub(p,n,__ATOMIC_RELAXED); } \
long swap##suffix(type *p, long n) { return __atomic_exchange_n(p,n,__ATOMIC_RELEASE); } \
long cas##suffix(type *p, long e, long n) { return __sync_val_compare_and_swap(p,e,n); } \
int match##suffix(type *p, type *e, long n) { \
    return __atomic_compare_exchange_n(p,e,n,0,__ATOMIC_SEQ_CST,__ATOMIC_ACQUIRE); \
}
OPS(8, signed char)
OPS(16, short)
OPS(32, int)
OPS(64, long)
unsigned tick(unsigned *p) { return __atomic_fetch_add(p,1,__ATOMIC_RELAXED); }
unsigned flip(unsigned *p, unsigned bits) { return __atomic_xor_fetch(p,bits,__ATOMIC_ACQUIRE); }
unsigned set(unsigned *p, unsigned bits) { return __sync_fetch_and_or(p,bits); }
unsigned clear(unsigned *p, unsigned bits) { return __atomic_and_fetch(p,~bits,__ATOMIC_RELEASE); }
int legacy(int *p) { return __sync_sub_and_fetch(p,1); }
int compare(int *p,int e,int n) { return __sync_bool_compare_and_swap(p,e,n); }
void *exchange_pointer(void **p, void *e, void *n) { return __sync_val_compare_and_swap(p,e,n); }
unsigned runtime_order(unsigned *p, unsigned *order) { return __atomic_add_fetch(p,3,(*order)++); }
void fence(void) { __atomic_thread_fence(__ATOMIC_SEQ_CST); }
