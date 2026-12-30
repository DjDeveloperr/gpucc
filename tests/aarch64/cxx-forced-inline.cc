inline __attribute__((__always_inline__)) int lane_count(void) { return 7; }
inline __attribute__((always_inline)) int origin() { return 0; }

extern "C" int span(int n) { return lane_count() * n + lane_count(); }
extern "C" int offset(int n) { return n == origin(); }
