typedef union { int value; } Gate;
typedef union { int value; } Event;
typedef Gate NestedGate;
struct Deadline { long ticks; };
typedef struct Deadline Timeout;

extern "C" {
int open_once(int *slot, void (*notify)(void)) __attribute__((__nonnull__(1, 2)));
int claim_key(unsigned *key, void (*cleanup)(void *)) noexcept;
void *read_key(unsigned key) noexcept;
int write_key(unsigned key, const void *value) noexcept;
int init_gate(Gate *gate, const void *options) __attribute__((__nonnull__(1)));
int wait_gate(Gate *__restrict gate, const struct Deadline *__restrict when);
int await_event(Event *event, Gate *gate, const struct Deadline *when);
}

inline __attribute__((always_inline)) int enabled() { return 1; }
inline __attribute__((always_inline)) int open_slot(int *out, void (*run)(void)) {
    if (enabled()) return open_once(out, run);
    else return -1;
}
inline __attribute__((always_inline)) int create_key(unsigned *out, void (*drop)(void *)) {
    return claim_key(out, drop);
}
inline __attribute__((always_inline)) void *get_value(unsigned id) { return read_key(id); }
inline __attribute__((always_inline)) int set_value(unsigned id, const void *data) {
    return write_key(id, data);
}
inline __attribute__((always_inline)) void prepare(Gate *lock) {
    if (enabled()) init_gate(lock, __null);
}
inline __attribute__((always_inline)) int wait_until(Gate *lock, const Timeout *limit) {
    if (enabled()) return wait_gate(lock, limit);
    else return 0;
}
inline __attribute__((always_inline)) int nested_wait(NestedGate *item, const Timeout *end) {
    return wait_until(item, end);
}
inline __attribute__((always_inline)) int wait_event(Event *ev, Gate *lock, const Timeout *end) {
    return await_event(ev, lock, end);
}

extern "C" int use_open(int *slot, void (*fn)(void)) { return open_slot(slot, fn); }
extern "C" int use_claim(unsigned *key, void (*fn)(void *)) { return create_key(key, fn); }
extern "C" void *use_read(unsigned key) { return get_value(key); }
extern "C" int use_write(unsigned key, const void *p) { return set_value(key, p); }
extern "C" void use_prepare(Gate *g) { prepare(g); }
extern "C" int use_wait(Gate *g, const struct Deadline *d) { return nested_wait(g, d); }
extern "C" int use_event(Event *e, Gate *g, const Timeout *d) { return wait_event(e, g, d); }
