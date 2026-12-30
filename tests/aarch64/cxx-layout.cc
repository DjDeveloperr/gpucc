typedef __signed__ __int128 Wide __attribute__((__aligned__(16)));
typedef unsigned __int128 Length __attribute__((aligned(16)));
typedef Length Count;
static_assert(sizeof(Wide) == 16);
static_assert(alignof(Count) == 16);
static_assert(sizeof(unsigned __int128) == 16);

typedef struct {
    char lead;
    Count data[3];
    Wide last;
} Frame;
typedef struct {
    char tag;
    int :32;
    int :32;
    unsigned end:7;
} Pad;
typedef struct {
    unsigned start:4;
    unsigned :3;
    unsigned finish:5;
} Flags;
typedef struct { int :32; } Hole;

extern "C" unsigned long frame_size() { return sizeof(Frame); }
extern "C" unsigned long frame_alignment() { return alignof(Frame); }
extern "C" unsigned long count_size() { return sizeof(Count); }
extern "C" unsigned long wide_alignment() { return alignof(Wide); }
extern "C" unsigned long pad_size() { return sizeof(Pad); }
extern "C" unsigned long flags_size() { return sizeof(Flags); }
extern "C" unsigned long hole_alignment() { return alignof(Hole); }

typedef struct chain {
    void (*release)(void *);
    void *context;
    int status;
    struct chain *next;
} Chain;
typedef struct {
    int (*read)(const char *, unsigned);
    void *(*make)(int);
    int (*ready)(void);
} Api;
extern "C" unsigned long chain_bytes() { return sizeof(Chain); }
extern "C" unsigned long api_bytes() { return sizeof(Api); }
extern "C" unsigned long chain_alignment() { return alignof(Chain); }
extern "C" unsigned long api_alignment() { return alignof(Api); }

typedef struct PayloadTag { long slots[3]; } Payload __attribute__((__aligned__));
typedef Payload Item;
typedef struct { char first; Item item; char tail; } Envelope;
typedef union { unsigned data; } Word __attribute__((aligned));
static_assert(alignof(Item) == 16);
extern "C" unsigned long payload_size() { return sizeof(Payload); }
extern "C" unsigned long payload_alignment() { return alignof(Item); }
extern "C" unsigned long envelope_size() { return sizeof(Envelope); }
extern "C" unsigned long envelope_alignment() { return alignof(Envelope); }
extern "C" unsigned long word_size() { return sizeof(Word); }
extern "C" unsigned long word_alignment() { return alignof(Word); }
