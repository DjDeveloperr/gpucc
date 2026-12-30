extern "C" {
    enum { Ready = 2 };
    extern int update(int, int *);

    class Reporter {
        int level;
        void *context;
        void (*emit)(void *);
    public:
        Reporter(int n, void *data, void (*sink)(void *))
            : level(n), context(data), emit(sink) {}
        void refresh() { update(Ready, &level); }
        void set(int n) { level = n; }
        void send() const { if (level) emit(context); }
        ~Reporter() { update(level, 0); }
    };
}

class Limits {
    int low;
    int high;
    int enabled;
public:
    Limits(int a, int b) : low(a), high(b), enabled(1) {}
    void reset() { low = 0; high = low; enabled = 0; }
};

extern "C" unsigned long reporter_size() { return sizeof(Reporter); }
extern "C" unsigned long reporter_align() { return alignof(Reporter); }
extern "C" unsigned long limits_size() { return sizeof(Limits); }
extern "C" unsigned long limits_align() { return alignof(Limits); }
