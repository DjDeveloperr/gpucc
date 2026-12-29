#define ORDERED(name, type, load, store) \
type load_##name(type *p) { \
    type out; \
    __asm__ volatile(load : "=r"(out) : "Q"(*p) : "memory"); \
    return out; \
} \
void store_##name(type *p, type value) { \
    __asm__ volatile(store : "=Q"(*p) : "rZ"(value) : "memory"); \
}
ORDERED(byte, unsigned char, "ldarb %w0, %1", "stlrb %w1, %0")
ORDERED(half, unsigned short, "ldarh %w0, %1", "stlrh %w1, %0")
ORDERED(word, unsigned, "ldar %w0, %1", "stlr %w1, %0")
ORDERED(wide, unsigned long, "ldar %0, %1", "stlr %x1, %0")

unsigned long read_task(void) {
    unsigned long task;
    __asm__("mrs %0, sp_el0" : "=r"(task));
    return task;
}
unsigned long read_tls(void) {
    unsigned long tls;
    __asm__("mrs %0, tpidr_el0" : "=r"(tls));
    return tls;
}
void relax(void) { __asm__ volatile("yield" ::: "memory"); }
