#!/bin/bash
# Version-sensitive by design. Check the actual local compilers, including
# unwind metadata, relocations, symbol order, section padding and .comment.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cp tests/aarch64/{count,export-count}.c "$tmp/"
cp "$tmp/export-count.c" "$tmp/patched.c"
cat >"$tmp/leaf-constants.c" <<'SRC'
int unavailable(void *a, void *b, const void *c, void *d, int *n) { return -95; }
int lower_limit(void) { return -65536; }
_Bool enabled(void *unused) { return 1; }
SRC
cat >"$tmp/sign-clear.c" <<'SRC'
float magnitude32(float x) {
    union { float value; unsigned bits; } slot = {x};
    slot.bits &= -1U / 2;
    return slot.value;
}
double magnitude64(double x) {
    union { double value; unsigned long long bits; } slot = {x};
    slot.bits &= -1ULL / 2;
    return slot.value;
}
SRC
cat >"$tmp/prototypes.c" <<'SRC'
int third(void);
int second(void);
int first(void);
int first(void) { return 7; }
int second(void) { return 2; }
int third(void) { return 9; }
SRC
cat >"$tmp/alternating.c" <<'SRC'
extern const char *const labels[3];
extern const unsigned widths[3];
const char *const labels[3] = {"red", "green", "blue"};
static const void *a __attribute__((used,section(".anchors"))) = &labels;
const unsigned widths[3] = {3, 5, 4};
static const void *b __attribute__((used,section(".anchors"))) = &widths;
SRC
cat >"$tmp/records.c" <<'SRC'
static const _Bool unused = 1;
struct record { unsigned tag, value; _Bool active; };
extern const struct record zed, alpha, beta;
const struct record beta = { 3, 22, 1 };
static const void *p __attribute__((used,section(".anchors"))) = &beta;
asm(".section \".export_symbol\",\"a\" ; __export_symbol_beta: ; .asciz \"\" ; .ascii \"\" \"\\0\" ; .balign 8 ; .quad beta ; .previous");
const struct record zed = { 1, 33 };
static const void *q __attribute__((used,section(".anchors"))) = &zed;
asm(".section \".export_symbol\",\"a\" ; __export_symbol_zed: ; .asciz \"\" ; .ascii \"\" \"\\0\" ; .balign 8 ; .quad zed ; .previous");
const struct record alpha = { 2, 44, 1 };
static const void *r __attribute__((used,section(".anchors"))) = &alpha;
asm(".section \".export_symbol\",\"a\" ; __export_symbol_alpha: ; .asciz \"\" ; .ascii \"\" \"\\0\" ; .balign 8 ; .quad alpha ; .previous");
SRC
cat >"$tmp/attach.c" <<'SRC'
struct result;
extern struct result *lookup(const char *, struct result *);
struct result *current;
static void *anchor __attribute__((used,section(".pointers"))) = &current;
asm(".section \".export_symbol\",\"a\" ; __export_symbol_current: ; .asciz \"\" ; .ascii \"\" \"\\0\" ; .balign 8 ; .quad current ; .previous");
__attribute__((section(".startup.text"),cold))
int attach(void) {
    current=lookup("probe",(void *)0);
    if (!current) return -37;
    return 0;
}
SRC
sed 's/int attach/void attach/; /return/d' "$tmp/attach.c" >"$tmp/attach-void.c"
cat >"$tmp/guarded-call.c" <<'SRC'
extern int next_check(unsigned long);
extern _Bool reject(unsigned long);
int allowed(unsigned long index) {
    if (reject(index << 12)) return 0;
    if (!next_check(index)) return 1;
    return 0;
}
SRC
cat >"$tmp/compare-call.c" <<'SRC'
typedef signed int integer;
typedef integer code;
extern int read_code(void);
int classify(void) {
    code value=read_code();
    if (value==0x12345678) return 9;
    return 0;
}
SRC
cat >"$tmp/retained-pairs.c" <<'SRC'
int first, second, third;
static int *a __attribute__((used,section(".anchors"))) = &first;
static int *b __attribute__((used,section(".anchors"))) = &second;
static int *c __attribute__((used,section(".anchors"))) = &third;
SRC
cat >"$tmp/tail-align.c" <<'SRC'
int item __attribute__((section(".items"))) = 23;
unsigned char storage[17] __attribute__((aligned(32)));
SRC
cat >"$tmp/late.c" <<'SRC'
struct item { struct item *next; int value; };
struct item root __attribute__((section(".roots"),aligned(64))) = {&root, 7};
static struct item *hold __attribute__((used, section(".anchors"))) = &root;
int scratch[11] __attribute__((aligned(64)));
SRC
cat >"$tmp/held.c" <<'SRC'
struct record { unsigned tag; unsigned char bytes[16]; };
struct info { const char *name; const unsigned char *data; };
extern const struct info catalog;
static const struct record entry = {1,{8,6,4,2}};
const struct info catalog = {"letters",entry.bytes};
static const struct info *keep __attribute__((used,section(".handles"))) = &catalog;
SRC
# Ordinary non-PIC readonly objects share a section and relocation
# list. Keep a separate control with the same alignment and split data.
cat >"$tmp/ro-pair.c" <<'SRC'
struct part { const char *name; unsigned value; };
const struct part first = {"one",1};
const struct part second __attribute__((aligned(32))) = {"two",2};
SRC
# A custom initializer shares staging storage with a writable object.
# Its bytes must appear exactly once, without shifting the self pointer.
cat >"$tmp/staged.c" <<'SRC'
struct entry { unsigned long value; struct entry *next; };
struct entry active = { 17, &active };
static const char tag[] __attribute__((used, section(".tags"), aligned(1))) = "tag";
SRC
cat >"$tmp/writable-ref.c" <<'SRC'
static unsigned entries[] = {9, 17, 25, 33};
struct range { unsigned *begin; unsigned *end; };
const struct range selection = { entries, entries + 3 };
SRC
# Declaration order differs from the definitions. A dead private
# initializer at the front of the data arena must not shift the tables.
cat >"$tmp/data-order.c" <<'SRC'
extern unsigned char third[], first[], second[];
static const char dead[] __attribute__((unused)) = "unreferenced";
unsigned char first[] = {1, 2, 3};
unsigned char second[] = {4, 5, 6, 7};
unsigned char third[] = {8, 9};
SRC
cat >"$tmp/ro-forward.c" <<'SRC'
struct row { const char *key; unsigned code; };
struct group { const char *key; const struct row *rows; };
extern const struct group group;
static const struct row rows[] = {{"hello", 1}, {"world", 2}};
const struct group group = {"group",rows};
SRC
# The definition order differs from the declaration order. Seven trailing
# zeros retain an integer array, eight can produce a packed initializer.
for length in 9 10; do
cat >"$tmp/ro-array-$length.c" <<SRC
struct group { const unsigned *values; unsigned char count; };
extern const struct group entry;
static const unsigned values[$length] = {3,5};
const struct group entry = {values, sizeof(values) / sizeof(values[0])};
SRC
done
# Private arrays in one explicit read-only section are materialized
# at first use. Exercise a three-cycle and two nonzero section addends.
cat >"$tmp/ro-custom.c" <<'SRC'
struct group { const unsigned char *x, *y, *z; };
extern const struct group entry;
static const unsigned char a[] __attribute__((section(".const.tables"))) = {1,2,3,4,5};
static const unsigned char b[] __attribute__((section(".const.tables"))) = {7,8};
static const unsigned char c[] __attribute__((section(".const.tables"))) = {9,10,11};
const struct group entry __attribute__((section(".const.tables"))) = {b,c,a};
SRC
# A custom section uses deferred aggregate initialization. Adjacent
# bit-fields must retain the bytes written by preceding designators.
cat >"$tmp/bit-init.c" <<'SRC'
struct bits { unsigned char a:1, b:1, :2, c:4; unsigned short d:12; };
struct bits flags __attribute__((section(".data.flags"))) = {.a=1,.b=1,.c=10,.d=257};
SRC
# A writable descriptor references a callback array, which refers to
# padded records. Selecting a different anonymous record in one element
# changes when the array is materialized relative to the descriptor.
for member in first alternate; do
cat >"$tmp/nested-$member.c" <<SRC
struct range { unsigned char type, validation; unsigned short len;
               union { unsigned short code; const int *other; }; };
typedef int (*fn)(void);
extern int one(void), two(void), three(void);
struct row { union { struct { fn first; }; struct { fn alternate; }; };
             const struct range *table; };
struct group { unsigned char ready:1, active:1; const struct row *rows; const char *names; };
extern struct group entry;
static const struct range left[3] = {[2]={.type=12}};
static const struct range right[2] = {[1]={.type=8}};
static const struct row rows[] = {
    {.first=one,.table=left}, {.$member=two}, {.first=three,.table=right}
};
static const char names[] = "names";
struct group entry __attribute__((section(".data.groups"))) = {
    .ready=1,.active=1,.rows=rows,.names=names
};
SRC
done
# A private record refers back to an already defined public table.
# The anonymous union determines the emission point of the callbacks.
for member in read write; do
cat >"$tmp/nested-public-$member.c" <<SRC
struct part { unsigned char kind; unsigned count; const struct part *sub; };
typedef int (*fn)(void);
extern int read_item(void), write_item(void);
struct row { union { struct { fn read; }; struct { fn write; }; };
             const struct part *parts; };
struct group { const struct row *rows; const char *name; };
extern const struct part outer[];
extern struct group entry;
const struct part outer[2] = {{1,4},{2,6}};
static const struct part local[2] = {[1]={.kind=5,.sub=outer}};
static const struct row rows[] = {{.read=read_item},{.$member=write_item,.parts=local}};
static const char name[] = "label";
struct group entry __attribute__((section(".data.groups"))) = {rows,name};
SRC
done
# The writable pointer array refers to padded records. The zero table
# is defined before the nonzero tables despite appearing last at first use.
cat >"$tmp/padded.c" <<'SRC'
struct config { unsigned x,y,z; unsigned char a,b; };
typedef int (*callback)(void);
extern int run(void);
struct group { const struct config **cfg; const char *const *names; unsigned count; callback start; };
extern const struct group info;
static const struct config big[] = {{2,3,4,5,6},{7,8,9,1,2},{0}};
static const struct config small[] = {{4,5,6,0,7},{0}};
static const struct config empty[] = {{0}};
static const struct config *configs[] = {big, 0, small, empty};
static const char *const labels[] = {"marker"};
const struct group info = {configs, labels, 1, run};
SRC
cat >"$tmp/callback.c" <<'SRC'
struct hook { int (*check)(void *); };
static int available(void *data) { return 0; }
const struct hook first = {available};
const struct hook next = {available};
SRC
cp "$tmp/ro-pair.c" "$tmp/ro-split.c"
# Two local tables share .rodata. The second needs a nonzero addend,
# and two different reductions refer to it across patch sites.
cat >"$tmp/parameters.c" <<'SRC'
static const char meta[] __attribute__((used,section(".tags"),aligned(1))) = "module";
static _Bool active;
static const char label[] = "active";
extern const unsigned mode;
struct option { const char *name; const unsigned *mode; _Bool *value; };
static const struct option entry __attribute__((used,section(".options"))) = {label,&mode,&active};
static const char alias[] __attribute__((used,section(".tags"),aligned(1))) = "alias";
SRC
cat >"$tmp/zero-leaf.c" <<'SRC'
int available(void *opaque) { return 0; }
_Bool valid(const unsigned *p, const void *q) { return 0; }
int mask(const char *a, const char *b, unsigned start, unsigned end) { return 0; }
SRC
cat >"$tmp/literal.c" <<'SRC'
const char *label(void) { return "build identifier"; }
SRC
# Exercise both declaration orders for a mixed anonymous string pool.
cat >"$tmp/custom-first.c" <<'SRC'
__attribute__((section(".init.text"))) const char *custom(void) { return "executable"; }
const char *saved = "writable";
SRC
cat >"$tmp/custom-last.c" <<'SRC'
const char *saved = "writable";
__attribute__((section(".init.text"))) const char *custom(void) { return "executable"; }
SRC
cat >"$tmp/lookup.c" <<'SRC'
typedef unsigned char B;
typedef unsigned short H;
static const B perm[256] = {17, 241, 31, 5, 7, 89, [255]=97};
B walk(B s, const B *in, unsigned long n) {
    while (n--) s = perm[s ^ *in++];
    return s;
}
static const H words[256] = {323, 901, 113, 271, 317, [251]=7};
H mix(H s, const B *in, unsigned long n) {
    while (n--) s = (s >> 8) ^ words[(s & 255) ^ *in++];
    return s;
}
H reverse(H s, const B *in, unsigned long n) {
    while (n--) s = (s << 8) ^ words[(s >> 8) ^ *in++];
    return s;
}
SRC
cp "$tmp/lookup.c" "$tmp/lookup-patched.c"
cat >"$tmp/field.c" <<'SRC'
unsigned extract_byte(unsigned char x) {
    return (x & 7) + (x >> 3) * 19;
}
SRC
cat >"$tmp/retained.c" <<'SRC'
extern void helper(void);
static void * __attribute__((used,section(".discard.addressable"))) target =
    (void *)(unsigned long)&helper;
static const char author[] __attribute__((used,section(".meta"),aligned(1))) = "team";
static const char mode[] __attribute__((__used__,section(".meta"),aligned(1))) = "test";
SRC
cat >"$tmp/ordered.c" <<'SRC'
extern void stop(void), start(void);
static const char first[] __attribute__((used,section(".tags"),aligned(1))) = "first";
struct hooks { char name[8]; void (*start)(void); void (*stop)(void); };
struct hooks callbacks __attribute__((section(".hooks"),aligned(64))) = {"driver", start, stop};
static const char second[] __attribute__((used,section(".tags"),aligned(1))) = "second";
static const char third[] __attribute__((used,section(".tags"),aligned(1))) = "third";
SRC
cat >"$tmp/metadata.c" <<'SRC'
extern void notify(void);
static const char before[] __attribute__((used,section(".meta"),aligned(1))) = "first";
struct record { const char *key; void (*callback)(void); const char *value; };
static const struct record info __attribute__((used,section(".records"))) =
    { "category", notify, "sample" };
static const char after[] __attribute__((used,section(".meta"),aligned(1))) = "last";
SRC
cat >"$tmp/tables.c" <<'SRC'
const unsigned char small[7] = { 1 };
const unsigned char packed[20] __attribute__((aligned(1))) = { 1 };
const unsigned exact[5] __attribute__((aligned(4))) = { 2 };
const unsigned char steps[64] = { 0, 1, 3, 6, 10 };
const unsigned scale[16] = { 0x100, 0x1000, 0x10000 };
const unsigned char larger[256] __attribute__((aligned(32))) = { 127, 255 };
SRC
cat >"$tmp/ratios.c" <<'SRC'
struct sample { double values[2][3]; float bounds[2]; };
const struct sample samples[] = {
    { {{7.0/11.0, 0x25/63.0, 9}, {1.0f/3.0f, -(5.0/8), 5/2}}, {1.0/7.0, 4} },
    { {{(__builtin_nanf("")), -(__builtin_nanf("")), 2}, {__builtin_inf(), -__builtin_inff(), 3}},
      {-__builtin_nanf(""), __builtin_inff()} },
    { {{-3/7.0, 6.0/-5.0, 1}, {0, 1, 2}}, {3, 4} },
    { {{1, 2, 3}, {4, 5, 6}}, {7, 8} },
};
SRC
cat >"$tmp/pointers.c" <<'SRC'
struct coord { unsigned x, y; };
struct index {
    const unsigned char *tags;
    const struct coord *coord;
    const unsigned *offsets;
};
static const struct coord points[3] = {{1,2}, {3,4}, {5,6}};
static const unsigned offsets[4] = { 3, 6, 9, 12 };
static const unsigned char tags[5] = { 2, 3, 5, 7, 11 };
const struct index entries = { tags, points, offsets };
SRC
cat >"$tmp/anonymous.c" <<'SRC'
struct entry { const unsigned short *values; };
const struct entry items[] = {
    { (const unsigned short []){2,3} },
    { (const unsigned short []){7,11,13,17,19,23,29,31,37} },
    { (const unsigned short []){43} },
    { (const unsigned short []){61,67} },
};
SRC
cp "$tmp/anonymous.c" "$tmp/groups.c"
cat >>"$tmp/groups.c" <<'SRC'
static const unsigned short middle[] = {3,5};
const struct entry more[] = {
    { (const unsigned short []){6,8} }, { middle }, { (const unsigned short []){1,2} },
};
SRC
cat >"$tmp/strings.c" <<'SRC'
struct entry { const char *name, *description; unsigned id; };
const struct entry names[] = {
    [2] = { "gamma", "a repeated description", 7 },
    [0] = { "alpha", "first", 1 },
    [3] = { "delta", "last", 2 },
    [1] = { "beta", "a repeated description", 4 },
};
SRC
# A forward declaration reserves a symbol before its definition. Pool
# strings by final section and byte offset, retaining external references,
# local section symbols, and the nonzero pointer-array addend.
cat >"$tmp/mixed.c" <<'SRC'
struct entry { const char *label, *key; const unsigned **indices; };
struct group { const char *name; const struct entry *entries; };
extern const unsigned last, first;
extern const struct group upper;
static const unsigned *indices[] = { &first, &last };
static const struct entry entries[] = {
    { "low", "", indices }, { "center", "same", indices + 1 },
};
const struct group lower = { "lower", entries };
static const struct entry extra[] = { { "high", "same", indices } };
const struct group upper = { "upper", extra };
SRC
cat >"$tmp/wrappers.c" <<'SRC'
extern long pull(void);
long get(void) { return pull(); }
extern void drain(void);
void flush(void) { drain(); }
extern int close_handle(int);
void release(int h) { close_handle(h); }
extern int *locate(void *, unsigned);
int *find(void *p, unsigned i) { return locate(p, i); }
extern long step(long, long);
void run(long a, long b) { step(a,b); }
extern int send_buf(int, const void *, unsigned long, int);
int send_all(int f, const void *s, unsigned long n, int flags) { return send_buf(f,s,n,flags); }
extern void write_buf(void *, long, unsigned, int);
void store(void *s, long n, unsigned d, int e) { write_buf(s,n,d,e); }
extern unsigned mix(int, unsigned, long, void *, unsigned long, unsigned);
unsigned combine(int a, unsigned b, long c, void *p, unsigned long d, unsigned e) { return mix(a,b,c,p,d,e); }
extern void draw(int, unsigned, long, void *, unsigned long, unsigned);
void paint(int a, unsigned b, long c, void *p, unsigned long d, unsigned e) { draw(a,b,c,p,d,e); }
SRC
cat >"$tmp/projection.c" <<'SRC'
typedef unsigned long length;
typedef enum scope { one, two } scope;
extern void *reserve(length);
void *request(void *state, length n, length stride, scope s) {
    ((void)(0));
    return reserve(n);
}
extern void *resize(void *, length);
void *grow(void *state, void *p, length n, length stride, scope s) {
    return resize(p,n);
}
extern void drop(void *);
void dispose(void *state, void *p) { drop(p); }
extern long triple(long, long, long);
long skip(int a, int b, long x, long y, long z, unsigned tag) { return triple(x,y,z); }
SRC
cat >"$tmp/sibling.c" <<'SRC'
extern float convert(double, _Bool);
float normal(double d) { return convert(d, 0); }
float alternate(double d) { return convert(d, 1); }
struct pair { unsigned first, second; };
extern int observe(unsigned *);
extern int combine(unsigned *, const void *);
int forward(struct pair *p) { return observe(&p->first); }
int forward_null(struct pair *p) { return combine(&p->first, ((void *)0)); }
int direct(unsigned *p) { return observe(p); }
SRC
python3 - "$tmp" <<'PY'
import json, subprocess, sys
from pathlib import Path
root = Path(sys.argv[1])
# More than 8192 symbols in a relatively small source. Forward declarations,
# nested string initializers, zero padding and the final enum value must all
# survive the declaration and initialization passes.
with (root/'dense.c').open('w') as f:
    print('enum key {', file=f)
    for i in range(9001):
        print(f'    K{i},', file=f)
    print('};', file=f)
    print('struct entry { char name[256]; unsigned version; };', file=f)
    for name in ('long_table', 'short_table'):
        print(f'extern const struct entry {name}[];', file=f)
    for name, count in [('short_table', 43), ('long_table', 439)]:
        print(f'const struct entry {name}[{count}] = {{', file=f)
        for i in range(count):
            print(f'    {{"feature_{i}", K{9000-i}}},', file=f)
        print('};', file=f)
db = []
for stem, command in [
    ('parameters', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                     '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('zero-leaf', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                   '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                   '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('literal', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
                 '-fno-PIE', '-mgeneral-regs-only', '-mbranch-protection=pac-ret',
                 '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('custom-first', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=16',
                       '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('custom-last', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=16',
                      '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('lookup', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
                '-fno-PIE', '-mgeneral-regs-only', '-mbranch-protection=pac-ret',
                '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('lookup-patched', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
                        '-fno-PIE', '-mgeneral-regs-only', '-mbranch-protection=pac-ret',
                        '-fpatchable-function-entry=4,2', '-fno-asynchronous-unwind-tables',
                        '-fno-unwind-tables']),
    ('field', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
               '-mbranch-protection=pac-ret', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('ordered', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE',
                 '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('metadata', ['clang', '--target=aarch64-linux-gnu', '-O2', '-mgeneral-regs-only',
                  '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('retained', ['clang', '--target=aarch64-linux-gnu', '-O2', '-mgeneral-regs-only',
                  '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('patched', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
                 '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                 '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('export-count', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
                      '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('leaf-constants', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                        '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                        '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('sign-clear', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE',
                    '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('prototypes', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                        '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                        '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('alternating', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                        '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                        '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('retained-pairs', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                  '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('late', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
              '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('tail-align', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
              '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('held', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
              '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('count', ['clang', '--target=aarch64-linux-gnu', '-O2', '-falign-functions=8',
               '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('dense', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fvisibility=hidden',
               '-ffunction-sections', '-fdata-sections']),
    ('anonymous', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fdata-sections', '-fvisibility=hidden']),
    ('groups', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fdata-sections', '-fvisibility=hidden']),
    ('ratios', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fvisibility=hidden', '-fdata-sections']),
    ('pointers', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fvisibility=hidden', '-fdata-sections']),
    ('tables', ['aarch64-linux-gnu-gcc', '-O3', '-fdata-sections', '-fPIC', '-fvisibility=hidden']),
    ('strings', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fvisibility=hidden', '-fdata-sections']),
    ('mixed', ['aarch64-linux-gnu-gcc', '-O3', '-fPIC', '-fvisibility=hidden', '-fdata-sections']),
    ('wrappers', ['aarch64-linux-gnu-gcc', '-O3', '-ffunction-sections', '-fPIC', '-fvisibility=hidden']),
    ('projection', ['aarch64-linux-gnu-gcc', '-O3', '-ffunction-sections', '-fdata-sections', '-fPIC', '-fvisibility=hidden']),
    ('sibling', ['aarch64-linux-gnu-gcc', '-O3', '-ffunction-sections', '-fPIC', '-fvisibility=hidden']),
    ('ro-pair', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                 '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('ro-split', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                  '-fdata-sections', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('data-order', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                    '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('staged', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('writable-ref', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                      '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('ro-forward', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                    '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    *[(f'ro-array-{length}', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE',
                              '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables',
                              '-fno-unwind-tables']) for length in (9, 10)],
    ('ro-custom', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                   '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('bit-init', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                  '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    *[(f'nested-{member}', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE',
                            '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables',
                            '-fno-unwind-tables']) for member in ('first','alternate','public-read','public-write')],
    ('padded', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-mgeneral-regs-only',
                '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('callback', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                  '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                  '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    ('records', ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                        '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                        '-mgeneral-regs-only', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']),
    *[(stem, ['clang', '--target=aarch64-linux-gnu', '-O2', '-fno-PIE', '-falign-functions=8',
                '-mbranch-protection=pac-ret', '-fpatchable-function-entry=4,2',
                '-fstack-protector-strong', '-mstack-protector-guard=sysreg',
                '-mstack-protector-guard-reg=sp_el0', '-mstack-protector-guard-offset=512',
                '-fno-optimize-sibling-calls', '-mgeneral-regs-only',
                '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']) for stem in ('attach','attach-void','compare-call','guarded-call')],
]:
    source = stem + '.c'
    args = command + ['-c', source, '-o', stem + '.o']
    subprocess.run(args, cwd=root, check=True)
    db.append(dict(directory=str(root), file=source, arguments=args))
(root/'db.json').write_text(json.dumps(db))
PY
python3 scripts/arm64_parity.py capture "$tmp/db.json" "$tmp/capture" --verify-reference
status=0
python3 scripts/arm64_parity.py check "$tmp/capture" "$tmp/report.jsonl" \
    --source-db "$tmp/db.json" --gpucc "${GPUCC:-./build/gpucc}" \
    --repeat 3 --match-elf --objects "$tmp/objects" || status=$?
cat "$tmp/report.jsonl"
exit "$status"
