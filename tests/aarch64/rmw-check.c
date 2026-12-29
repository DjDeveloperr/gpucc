#include <assert.h>
#include <pthread.h>
#include <stdint.h>

#define CHECK(suffix, type) do { \
    extern long add##suffix(type *,long), sub##suffix(type *,long), swap##suffix(type *,long); \
    extern long cas##suffix(type *,long,long); \
    extern int match##suffix(type *,type *,long); \
    type x=(type)i; \
    assert(add##suffix(&x,77)==(type)(i+77) && x==(type)(i+77)); \
    assert(sub##suffix(&x,77)==(type)(i+77) && x==(type)i); \
    assert(swap##suffix(&x,-21)==(type)i && x==-21); \
    assert(cas##suffix(&x,-22,7)==-21 && x==-21); \
    assert(cas##suffix(&x,-21,7)==-21 && x==7); \
    type expected=0; \
    assert(!match##suffix(&x,&expected,-90) && x==7 && expected==7); \
    assert(match##suffix(&x,&expected,-90) && x==-90 && expected==7); \
} while (0)

extern unsigned tick(unsigned *), flip(unsigned *,unsigned), set(unsigned *,unsigned), clear(unsigned *,unsigned);
extern int legacy(int *), compare(int *,int,int);
extern void *exchange_pointer(void **,void *,void *);
extern unsigned runtime_order(unsigned *,unsigned *);
extern void fence(void);
static unsigned counter;
static int total;
static void *worker(void *unused) {
    uintptr_t sum=0;
    for (int i=0; i<8192; ++i) {
        sum+=tick(&counter);
        int old;
        do { old=__atomic_load_n(&total,__ATOMIC_RELAXED); } while (!compare(&total,old,old+1));
    }
    return (void *)sum;
}
int main(void) {
    for (long i=-100000; i<=100000; i+=37) {
        CHECK(8,signed char);
        CHECK(16,short);
        CHECK(32,int);
        CHECK(64,long);
    }
    unsigned u=0xf0, order=1;
    assert(flip(&u,0x32)==0xc2 && u==0xc2);
    assert(set(&u,0x0d)==0xc2 && u==0xcf);
    assert(clear(&u,0x4b)==0x84 && u==0x84);
    assert(runtime_order(&u,&order)==0x87 && order==2);
    int v=1;
    assert(!legacy(&v) && v==0);
    void *p=&v;
    assert(exchange_pointer(&p,&order,&u)==&v && p==&v);
    assert(exchange_pointer(&p,&v,&u)==&v && p==&u);
    fence();
    pthread_t t[4];
    uintptr_t sum=0;
    for (int i=0; i<4; ++i) assert(!pthread_create(&t[i],0,worker,0));
    for (int i=0; i<4; ++i) {
        void *result;
        assert(!pthread_join(t[i],&result));
        sum+=(uintptr_t)result;
    }
    assert(counter==32768 && total==32768 && sum==32768ul*32767/2);
}
