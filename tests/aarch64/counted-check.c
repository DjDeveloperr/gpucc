struct Buffer { int *data; unsigned length; };
struct Flex { unsigned count; short values[]; };
extern unsigned long dynamic(struct Buffer *), dynflex(struct Flex *), local_count(unsigned);
extern unsigned counter(struct Flex *);
int main(void) {
    int data[129];
    struct Buffer buf = {data, 0};
    struct Flex flex = {0};
    for (unsigned n = 0; n < 130; ++n) {
        buf.length = flex.count = n;
        if (dynamic(&buf) != n*4ul) return 1;
        if (dynflex(&flex) != n*2ul) return 2;
        if (counter(&flex) != n) return 3;
        if (local_count(n) != n*4ul) return 4;
    }
    return 0;
}
