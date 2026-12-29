extern long consume(char *p, long x);

long guarded(long x) {
    char array[37];
    array[0] = 7;
    return consume(array, x);
}

__attribute__((no_stack_protector))
long unguarded(long x) {
    char array[37];
    array[0] = 9;
    return consume(array, x);
}

long leaf(long x) { return x + 3; }
