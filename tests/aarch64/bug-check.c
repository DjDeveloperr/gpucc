#include <stdint.h>
#include <string.h>

struct record { int32_t pc, file; uint16_t line, flags; };
extern const struct record __start___bug_table[], __stop___bug_table[];
extern int check_a(int);
extern void check_b(void);

int main(void) {
    if (__stop___bug_table - __start___bug_table != 3 || check_a(7) != 7) return 1;
    unsigned mask = 0;
    for (const struct record *p = __start___bug_table; p < __stop___bug_table; ++p) {
        uintptr_t pc = (uintptr_t)&p->pc + p->pc;
        const char *file = (const char *)((uintptr_t)&p->file + p->file);
        if (strcmp(file, "unit.c") || *(const uint32_t *)pc != 0xd4210000) return 2;
        uintptr_t fn = p->line == 400 ? (uintptr_t)check_b : (uintptr_t)check_a;
        if (pc < fn || pc - fn >= 256) return 3;
        if (p->line == 33 && p->flags == 0x901) mask |= 1;
        if (p->line == 37 && p->flags == 0x909) mask |= 2;
        if (p->line == 400 && p->flags == 0) mask |= 4;
    }
    return mask != 7;
}
