#!/bin/bash
# Exercise both dynamic TLS resolution in a DSO and static linker relaxation.
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++20 -ffunction-sections -Wl,--gc-sections -Isrc -Itests/aarch64/coff \
    tests/aarch64/local-tls.cpp -o "$tmp/local-tls"
"$tmp/local-tls"
if [[ ${1:-} == --cpu ]]; then exit 0; fi

cat >"$tmp/worker.c" <<'SRC'
struct counters { unsigned long first, second; };
extern __thread struct counters stats;
__thread struct counters stats;
_Thread_local unsigned long seed = 17;
extern _Thread_local unsigned long imported;
unsigned long *address(void) { return &stats.second; }
typedef unsigned long long total_t;
total_t accumulate(unsigned n) {
    static __thread total_t sum;
    static _Thread_local unsigned weight = 3;
    sum += n * ++weight;
    return sum;
}
unsigned independent(void) {
    static __thread unsigned weight;
    return ++weight;
}
unsigned long update(unsigned long n) {
    stats.first += n;
    stats.second = stats.first + ++seed;
    imported += 3;
    return stats.second + imported;
}
SRC
cat >"$tmp/check.c" <<'SRC'
#include <pthread.h>
#include <stdint.h>
struct counters { unsigned long first, second; };
extern __thread struct counters stats;
extern __thread unsigned long seed;
__thread unsigned long imported = 41;
extern unsigned long *address(void);
extern unsigned long update(unsigned long);
extern unsigned long long accumulate(unsigned);
extern unsigned independent(void);
static void *worker(void *arg) {
    unsigned long n=(uintptr_t)arg;
    if (independent()!=1 || accumulate(n)!=4*n || accumulate(2)!=4*n+10) return (void *)4;
    if (stats.first || stats.second || seed!=17 || imported!=41) return (void *)1;
    if (address()!=&stats.second || update(n)!=n+62) return (void *)2;
    if (stats.first!=n || stats.second!=n+18 || seed!=18 || imported!=44) return (void *)3;
    return 0;
}
int main(void) {
    if (worker((void *)7)) return 1;
    pthread_t id;
    void *error;
    if (pthread_create(&id,0,worker,(void *)29) || pthread_join(id,&error) || error) return 2;
    if (independent()!=2 || accumulate(1)!=44) return 3;
    return stats.first!=7 || stats.second!=25 || seed!=18 || imported!=44;
}
SRC
for layout in gnu llvm native; do
    opts=(-fPIC -fdata-sections --elf-layout="$layout")
    if [[ $layout == native ]]; then opts=(-fno-PIE); fi
    "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 "${opts[@]}" \
        -c "$tmp/worker.c" -o "$tmp/worker.o"
    aarch64-linux-gnu-readelf -Ws "$tmp/worker.o" >"$tmp/sym"
    for name in seed stats imported; do grep -E "TLS +GLOBAL +DEFAULT +[^ ]+ +$name$" "$tmp/sym"; done
    test "$(grep -Ec 'TLS +LOCAL +DEFAULT ' "$tmp/sym")" -eq 3
    aarch64-linux-gnu-readelf -SW "$tmp/worker.o" >"$tmp/sec"
    grep -E '\.tbss.*NOBITS.*WAT' "$tmp/sec"
    grep -E '\.tdata.*PROGBITS.*WAT' "$tmp/sec"
    aarch64-linux-gnu-gcc -O2 -pthread -static "$tmp/check.c" "$tmp/worker.o" -o "$tmp/check"
    timeout 12 qemu-aarch64-static "$tmp/check"
    if [[ $layout != native ]]; then
        aarch64-linux-gnu-readelf -Wr "$tmp/worker.o" >"$tmp/rel"
        grep -q R_AARCH64_TLSDESC_CALL "$tmp/rel"
        aarch64-linux-gnu-gcc -shared "$tmp/worker.o" -o "$tmp/libworker.so"
        aarch64-linux-gnu-gcc -O2 -pthread "$tmp/check.c" -L"$tmp" -lworker -Wl,-rpath,"$tmp" -o "$tmp/check"
        timeout 12 qemu-aarch64-static -L /usr/aarch64-linux-gnu "$tmp/check"
    fi
done
