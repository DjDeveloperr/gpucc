#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -c)
cat >"$tmp/ok.c" <<'SRC'
#if !__has_attribute(noreturn)
#error noreturn unavailable
#endif
__attribute__((__noreturn__)) void fail(int);
extern void stop(void) __attribute__((noreturn));
_Noreturn void end(void);
extern void end(void);
int terminal(int x) {
    switch (x) {
    case 1: do { __builtin_unreachable(); } while (0);
    case 2: do { (void)0; fail(x); } while (0);
    case 3: __builtin_trap();
    case 4: stop();
    default: end();
    }
}
int nested(int x) {
    if (x > 0) return 1;
    else if (x < 0) return -1;
    else fail(x);
}
SRC
"${target[@]}" -Werror=return-type -Werror=implicit-fallthrough "$tmp/ok.c" -o "$tmp/ok.o"
for sym in fail stop end; do aarch64-linux-gnu-nm -u "$tmp/ok.o" | grep -w "$sym"; done
reject() {
    printf '%s\n' 'extern void fail(int) __attribute__((noreturn));' "$2" >"$tmp/bad.c"
    if "${target[@]}" "-Werror=$1" "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/log"; then exit 1; fi
    grep -F -- "[-Werror=$1]" "$tmp/log"
    test ! -e "$tmp/bad.o"
}
reject return-type 'int f(int x) { if (x) fail(x); }'
reject return-type 'int f(int x) { x ? fail(x) : (void)0; }'
reject return-type 'int f(void (*fail)(int)) { fail(0); }'
reject return-type 'int f(int x) { do { if (x) break; fail(x); } while (0); }'
reject return-type 'int f(int x) { do { if (x) continue; fail(x); } while (0); }'
reject implicit-fallthrough 'int f(int x) { switch(x) { case 1: do { break; } while (0); default: return 2; } }'
reject implicit-fallthrough 'int f(int x) { switch(x) { case 1: do { continue; } while (0); default: return 2; } }'
