extern "C" {
    extern char *labels[1 + 2];
    extern char *labels[3];
    extern const char *fallback;
    extern int counter;
    extern long *entries;
}
extern "C" const int codes[sizeof(long) / 2];
extern unsigned short samples[2];
extern char **catalog;
typedef unsigned long long Slots[22];
typedef struct { Slots data; int valid; } Snapshot;
static_assert(sizeof(labels) == 24);
static_assert(sizeof(labels[0]) == 8);
static_assert(sizeof(codes) == 16);
static_assert(sizeof(catalog) == 8);
static_assert(sizeof(fallback[0]) == 1);
static_assert(sizeof(Slots) == 176);
static_assert(alignof(Slots) == 8);

extern "C" char *middle() { return labels[1]; }
extern "C" char *choose(unsigned i) { return labels[i]; }
extern "C" char **all_labels() { return labels; }
extern "C" const char *default_label() { return fallback; }
extern "C" char *first_entry() { return catalog[0]; }
extern "C" int last_code() { return codes[3]; }
extern "C" const int *all_codes() { return codes; }
extern "C" unsigned short sample() { return samples[0]; }
extern "C" long read_entry(unsigned i) { return entries[i]; }
extern "C" int read_counter() { return counter; }
extern "C" unsigned long label_bytes() { return sizeof(labels); }
extern "C" unsigned long item_bytes() { return sizeof(labels[0]); }
extern "C" unsigned long slot_bytes() { return sizeof(Slots); }
extern "C" unsigned long snapshot_bytes() { return sizeof(Snapshot); }
