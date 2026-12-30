inline __attribute__((__always_inline__)) int lane_count(void) { return 7; }
inline __attribute__((always_inline)) int origin() { return 0; }

extern "C" int span(int n) { return lane_count() * n + lane_count(); }
extern "C" int offset(int n) { return n == origin(); }

typedef unsigned long Index;
extern "C" {
    int lookup_slot(Index, void **);
    int retire_slot(Index) noexcept;
    Index current_slot(void) noexcept;
    int advance_slot(void);
    int same_slot(Index, Index) noexcept;
    extern inline __attribute__((__gnu_inline__)) int
    __attribute__((__leaf__)) same_slot(Index first, Index second) noexcept {
        return first == second;
    }
}

inline __attribute__((always_inline)) int locate(Index id, void **out) { return lookup_slot(id, out); }
inline __attribute__((always_inline)) int retire(Index id) { return retire_slot(id); }
inline __attribute__((always_inline)) Index current() { return current_slot(); }
inline __attribute__((always_inline)) int next_slot() { return advance_slot(); }
inline __attribute__((always_inline)) int matches(Index a, Index b) { return same_slot(a, b); }

extern "C" int find_item(Index key, void **value) { return locate(key, value); }
extern "C" int remove_item(Index key) { return retire(key); }
extern "C" Index item_key() { return current(); }
extern "C" void skip_item() { next_slot(); }
extern "C" int check_keys(Index x, Index y) { return matches(x, y); }
