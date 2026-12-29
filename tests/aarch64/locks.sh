#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=( "${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -Werror=unknown-warning-option -O2 -c )
cat >"$tmp/decl.h" <<'SRC'
typedef struct __attribute__((capability("mutex"))) { int held; } Mutex;
extern Mutex first;
extern Mutex second __attribute__((acquired_after(first)));
extern int data __attribute__((guarded_by(first)));
extern int *ptr __attribute__((pt_guarded_by(first)));
extern void enter(Mutex *m) __attribute__((acquire_capability(m)));
extern void leave(Mutex *m) __attribute__((release_capability(m)));
extern void need(void) __attribute__((requires_capability(first)));
extern void exclude(void) __attribute__((locks_excluded(first)));
SRC
reject() {
    echo '#include "decl.h"' >"$tmp/test.c"
    echo "$2" >>"$tmp/test.c"
    if "${target[@]}" "-Werror=$1" "$tmp/test.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "accepted $2" >&2
        exit 1
    fi
    grep -F -- "[-Werror=$1]" "$tmp/err"
    test ! -e "$tmp/bad.o"
}
reject thread-safety 'void f(void) { data=1; }'
reject thread-safety 'void f(void) { *ptr=2; }'
reject thread-safety 'void f(void) { enter(&first); enter(&first); leave(&first); }'
reject thread-safety 'void f(void) { leave(&first); }'
reject thread-safety 'void f(void) { enter(&first); }'
reject thread-safety 'void f(void) { need(); }'
reject thread-safety 'void f(void) { enter(&first); exclude(); leave(&first); }'
reject thread-safety-pointer 'int *f(void) { return &data; }'
reject thread-safety-beta 'void f(void) { enter(&second); enter(&first); leave(&first); leave(&second); }'
reject thread-safety 'void f(void) { enter(&second); enter(&first); leave(&first); leave(&second); }'

cat >"$tmp/ok.c" <<'SRC'
#include "decl.h"
void good(void) {
    exclude();
    enter(&first);
    enter(&second);
    need();
    data=2;
    *ptr=3;
    leave(&second);
    leave(&first);
}
void unchecked(void) __attribute__((no_thread_safety_analysis)) { data=4; }
SRC
"${target[@]}" -Werror=thread-safety -Werror=thread-safety-pointer -Werror=thread-safety-beta \
    "$tmp/ok.c" -o "$tmp/ok.o"
mkdir "$tmp/include"
echo 'void unsafe(void) { need(); }' >"$tmp/include/locks.h"
printf '#include "decl.h"\n#include "include/locks.h"\n' >"$tmp/use.c"
printf '[thread-safety]\nsrc:*include/*\n' >"$tmp/map"
opts=( -Werror=thread-safety "--warning-suppression-mappings=$tmp/map" )
"${target[@]}" "${opts[@]}" "$tmp/use.c" -o "$tmp/use.o"
echo 'src:*include/locks*.h=emit' >>"$tmp/map"
if "${target[@]}" "${opts[@]}" "$tmp/use.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
grep -F -- '[-Werror=thread-safety]' "$tmp/err"
echo 'invalid' >>"$tmp/map"
if "${target[@]}" "${opts[@]}" "$tmp/use.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
grep -F 'unsupported warning suppression mapping' "$tmp/err"
test ! -e "$tmp/bad.o"
echo 'ARM64 capability diagnostics passed'
