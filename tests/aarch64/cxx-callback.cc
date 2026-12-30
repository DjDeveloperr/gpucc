extern "C" {
typedef int (*Visitor)(const void *, unsigned, void *);
typedef Visitor Action;
void visit(void *base, unsigned count, unsigned step, Action op, void *context)
    __attribute__((__nonnull__(1, 4)));

void traverse(void *items, unsigned n, unsigned stride,
              int (*apply)(const void *, unsigned, void *), void *state) {
    visit(items, n, stride, apply, state);
}

typedef void (*Notify)(int);
void signal_value(Notify, int);
void publish(Notify notify, int value) {
    signal_value(notify, value);
}
}
