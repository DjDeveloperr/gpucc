#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/enum.c" <<'SRC'
enum width { SMALL=0, NORMAL=1, WIDE=2 };
enum direction { BACK=-1, STILL=0, FORWARD=1 };
enum mask { NONE=0, HIGH=1<<2, ALL=HIGH|3 };
typedef enum { FIRST=1, LAST=3 } index_type;
struct fields {
    unsigned value;
    unsigned flags:9;
    enum width width:2;
    enum direction delta:2;
    enum mask mask:3;
    index_type pos:2;
};
int read_fields(struct fields *f) {
    if (f->width != WIDE) return 1;
    if (f->delta != BACK) return 2;
    if (f->mask != ALL) return 3;
    if (f->pos != LAST) return 4;
    return 0;
}
int write_fields(struct fields *f) {
    if ((f->width=WIDE)!=2) return 5;
    if ((f->delta=BACK)!=-1) return 6;
    if ((f->mask=ALL)!=7) return 7;
    if ((f->pos=LAST)!=3) return 8;
    return 0;
}
int test_width(enum width w) { return w < 0; }
SRC
sed '/^int read_fields/,$d' "$tmp/enum.c" >"$tmp/check.c"
cat >>"$tmp/check.c" <<'SRC'
extern int read_fields(struct fields *), write_fields(struct fields *), test_width(enum width);
int main(void) {
    struct fields src={123,77,WIDE,BACK,ALL,LAST}, dst={123,77};
    int e=read_fields(&src);
    if (e) return e;
    e=write_fields(&dst);
    if (e) return e;
    if (dst.value!=123 || dst.flags!=77 || dst.width!=WIDE || dst.delta!=BACK ||
        dst.mask!=ALL || dst.pos!=LAST) return 9;
    return test_width((enum width)-1) ? 10 : 0;
}
SRC
for compiler in aarch64-linux-gnu-gcc clang "${GPUCC:-./build/gpucc}";do
    flags=()
    if [[ $compiler != aarch64-linux-gnu-gcc ]];then flags+=(--target=aarch64-linux-gnu);fi
    "$compiler" "${flags[@]}" -O2 -fPIC -c "$tmp/enum.c" -o "$tmp/enum.o"
    aarch64-linux-gnu-gcc -static -O2 "$tmp/check.c" "$tmp/enum.o" -o "$tmp/check"
    timeout 10 qemu-aarch64-static "$tmp/check"
done
