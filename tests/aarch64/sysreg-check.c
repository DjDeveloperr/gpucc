#include <errno.h>
#include <sys/syscall.h>
#include <unistd.h>
extern long request(void *, unsigned long, unsigned, long);
extern unsigned reverse32(unsigned);
extern unsigned long reverse64(unsigned long);
extern void barriers(void);
int main(void) {
    if (request(0, 0, 0, SYS_getpid) != getpid()) return 1;
    char buf[16];
    if (request(buf, sizeof(buf), 0, SYS_getrandom) != sizeof(buf)) return 2;
    if (request(buf, sizeof(buf), ~0u, SYS_getrandom) != -EINVAL) return 3;
    if (reverse32(0x1000a) != 0x50008000) return 4;
    if (reverse64(0x1000a) != 0x5000800000000000ul) return 5;
    barriers();
    return 0;
}
