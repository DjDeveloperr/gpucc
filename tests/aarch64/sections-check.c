extern int exported(int), startup(void), zero;
int main(void) {
    if (exported(1) != 12) return 1;
    zero = 7;
    return exported(2) != 23 || startup() != 13;
}
