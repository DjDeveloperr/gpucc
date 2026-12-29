void hint(char **p) {
    asm volatile("prfm pldl1keep, %a0\n" : : "p" (*p));
    asm volatile("prfm pstl1keep, %a0\n" : : "p" (*p));
    __builtin_prefetch((*p)++);
    __builtin_prefetch(*p, 1);
    __builtin_prefetch(*p, 0, 0);
    __builtin_prefetch(*p, 1, 1);
    __builtin_prefetch(*p, 0, 2);
}
int main(void) {
    char bytes[64];
    char *p = bytes;
    hint(&p);
    return p != bytes + 1;
}
