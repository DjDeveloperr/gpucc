#include <stdint.h>
#include <unistd.h>
#include <sys/mman.h>

struct key { long enabled; };
struct wrapped { long prefix; struct key inner; };
extern struct wrapped main_key;
struct key second_key = { 0 };
struct entry { int32_t pc, target; int64_t key; };
extern struct entry __start___jump_table[], __stop___jump_table[];
extern int from_nop(void), from_branch(void);

int main(void) {
    struct entry *entries = __start___jump_table;
    if (__stop___jump_table - entries != 2 || from_nop() != 0 || from_branch() != 1) return 1;
    long page = sysconf(_SC_PAGESIZE);
    for (int round=0; round<2; ++round) {
        int seen = 0;
        for (int j=0; j<2; ++j) {
            struct entry *e = entries + j;
            uintptr_t pc = (uintptr_t)&e->pc + e->pc;
            uintptr_t target = (uintptr_t)&e->target + e->target;
            uintptr_t key = (uintptr_t)&e->key + e->key;
            int initial;
            if (key == (uintptr_t)&main_key.inner + 1) initial = 0;
            else if (key == (uintptr_t)&second_key) initial = 1;
            else return 2;
            seen |= 1 << initial;
            if ((pc | target) & 3) return 3;
            int64_t delta = (int64_t)(target-pc)/4;
            if (delta < -(1<<25) || delta >= (1<<25)) return 4;
            uint32_t code[] = { 0xd503201f, 0x14000000 | (delta & 0x3ffffff) };
            uint32_t *insn = (uint32_t *)pc;
            if (*insn != code[initial ^ round]) return 5;
            void *base = (void *)(pc & -(uintptr_t)page);
            if (mprotect(base, page, PROT_READ|PROT_WRITE|PROT_EXEC)) return 6;
            *insn = code[initial ^ round ^ 1];
            __builtin___clear_cache((char *)pc, (char *)pc + 4);
            if (mprotect(base, page, PROT_READ|PROT_EXEC)) return 7;
        }
        if (seen != 3 || from_nop() != 1-round || from_branch() != round) return 8;
    }
    return 0;
}
