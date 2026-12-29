#!/bin/bash
# Exercise the LP64 scalar ABI, C linkage, and TLS storage in a C++ object.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/worker.cpp" <<'CPP'
#include <stddef.h>
#include <stdarg.h>
extern "C" {
    extern int feedback(int n) noexcept (true) __attribute__((__pure__));
    extern int bias;
}
thread_local int (*compare)(const void *, const void *, void *);
thread_local void *context;
thread_local unsigned counter = 7;
unsigned sum(wchar_t a, char16_t b, char32_t c) {
    return a + b + c;
}
extern "C" unsigned width() { return sizeof(wchar_t); }
extern "C" unsigned measure(wchar_t x) {
    return sum(x, 65535, 1);
}
extern "C" unsigned run(const void *a, const void *b) {
    counter = feedback(counter) + bias;
    return compare(a, b, context) + counter;
}
CPP
cat >"$tmp/check.c" <<'C'
#include <pthread.h>
#include <stddef.h>
extern __thread int (*compare)(const void *, const void *, void *);
extern __thread void *context;
extern __thread unsigned counter;
int bias = 3;
int feedback(int n) { return n + 1; }
unsigned width(void);
unsigned measure(wchar_t);
unsigned run(const void *, const void *);
static int difference(const void *a, const void *b, void *ctx) {
    return *(const int *)a - *(const int *)b + *(int *)ctx;
}
static void *worker(void *opaque) {
    int a=9, b=6;
    if (counter != 7 || compare || context) return (void *)1;
    compare = difference;
    context = opaque;
    if (run(&a, &b) != 14u + *(int *)opaque || counter != 11) return (void *)2;
    return 0;
}
int main(void) {
    if (width()!=sizeof(wchar_t) || measure((wchar_t)-1)!=(unsigned)(wchar_t)-1 + 65536u) return 1;
    int a=4, b=3;
    if (worker(&a)) return 2;
    pthread_t id;
    void *error;
    if (pthread_create(&id,0,worker,&b) || pthread_join(id,&error) || error) return 3;
    return counter!=11 || context!=&a;
}
C
for abi in default short; do
    opts=()
    if [[ $abi == short ]]; then opts=(-fshort-wchar); fi
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -std=c++17 -fPIC -O2 -nostdinc -Iinclude \
        "${opts[@]}" -c "$tmp/worker.cpp" -o "$tmp/worker.o"
    aarch64-linux-gnu-readelf -Ws "$tmp/worker.o" >"$tmp/sym"
    for name in compare context counter; do
        grep -E "TLS +GLOBAL +DEFAULT +[^ ]+ +$name$" "$tmp/sym"
    done
    grep -E 'FUNC +GLOBAL +DEFAULT +[^ ]+ +_Z3sumwDsDi$' "$tmp/sym"
    aarch64-linux-gnu-gcc -static -O2 -pthread "${opts[@]}" "$tmp/check.c" "$tmp/worker.o" -o "$tmp/check"
    timeout 15 qemu-aarch64-static "$tmp/check"
done
