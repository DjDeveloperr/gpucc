struct Buffer {
    int *data __attribute__((__counted_by__(length)));
    unsigned length;
};
struct Flex {
    unsigned count;
    short values[] __attribute__((counted_by(count)));
};
unsigned long dynamic(struct Buffer *p) { return __builtin_dynamic_object_size(p->data, 1); }
unsigned long dynflex(struct Flex *p) { return __builtin_dynamic_object_size(p->values, 1); }
unsigned counter(struct Flex *p) { return *__builtin_counted_by_ref(p->values); }
unsigned long local_count(unsigned n) {
    struct Buffer b = {0, n};
    int bytes = __builtin_dynamic_object_size(b.data, 1);
    return bytes;
}
