extern int capture(int);
long leaf(long n) { return n+1; }
__attribute__((section(".text.unwind_test")))
int middle(int n) {
    volatile char scratch[600];
    scratch[0] = n;
    return capture(n) + scratch[0];
}
int outer(int n) { return middle(n)+1; }
