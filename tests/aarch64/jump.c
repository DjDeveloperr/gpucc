struct key { long enabled; };
struct wrapped { long prefix; struct key inner; };
struct wrapped main_key = { 47, { 1 } };
extern struct key second_key;

#define ENTRY ".pushsection __jump_table, \"aw\"\n\t" \
              ".align 3\n\t" \
              ".long 1b - ., %l[yes] - .\n\t" \
              ".quad %c0 - .\n\t" \
              ".popsection\n\t"

static inline __attribute__((always_inline)) int query(struct key *key, _Bool flag) {
    char *address = &((char *)key)[flag];
    asm goto("1: nop\n\t" ENTRY : : "i"(address) : : yes);
    return 0;
yes:
    return 1;
}

int from_nop(void) { return query(&(&main_key)->inner, 1); }
int from_branch(void) {
    asm goto("1: b %l[yes]\n\t" ENTRY : : "i"(&second_key) : : yes);
    return 0;
yes:
    return 1;
}
