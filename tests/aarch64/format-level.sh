#!/bin/bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -c)
cat >"$tmp/format.c" <<'SRC'
extern int printf(const char *, ...);
extern int snprintf(char *, unsigned long, const char *, ...);
extern unsigned long strftime(char *, unsigned long, const char *, const void *);
int f(char *b, const char *fmt, const void *date) {
#ifdef DYNAMIC
    return snprintf(b, 32, fmt, 17);
#elif defined(UNSAFE)
    return printf(fmt);
#elif defined(YEAR)
    return strftime(b, 32, "%y", date);
#elif defined(BAD)
    return printf("%d", b);
#else
    return printf("%s", fmt) + strftime(b, 32, "%%y %Y", date);
#endif
}
SRC
reject() {
    local reason=$1
    shift
    if "${target[@]}" "$@" "$tmp/format.c" -o "$tmp/bad.o" 2>"$tmp/err"; then exit 1; fi
    grep -F -- "[-Werror=$reason]" "$tmp/err"
    test ! -e "$tmp/bad.o"
}
reject format-nonliteral -DDYNAMIC -Werror=format=2
reject format-nonliteral -DDYNAMIC -Werror=format-nonliteral -Wformat=1
reject format-security -DUNSAFE -Werror=format=2 -Wno-format-nonliteral
reject format -DBAD -Werror=format=2 -Wno-format-nonliteral
reject format -DYEAR -Werror=format=2
for flags in '-Wformat=2 -Wno-format-nonliteral' '-Wno-format-nonliteral -Werror=format=2' \
             '-Wformat=2 -Wformat=1'; do
    "${target[@]}" -DDYNAMIC $flags "$tmp/format.c" -o "$tmp/ok.o" 2>"$tmp/err"
    if grep -F 'format-nonliteral]' "$tmp/err"; then exit 1; fi
done
"${target[@]}" -Werror=format=2 "$tmp/format.c" -o "$tmp/ok.o"
"${target[@]}" -Wformat=2 -Wno-error=format-nonliteral -DDYNAMIC "$tmp/format.c" -o "$tmp/ok.o" 2>"$tmp/err"
grep -F -- '[-Wformat-nonliteral]' "$tmp/err"
