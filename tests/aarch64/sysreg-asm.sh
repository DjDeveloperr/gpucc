#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"/../..
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"${CXX:-c++}" -std=c++17 -Wall -Wextra -Werror -Wno-unknown-pragmas -Isrc -Itests/aarch64/coff \
    tests/aarch64/encoded-mrs.cpp -o "$tmp/encoded-mrs"
"$tmp/encoded-mrs"
if [[ ${1:-} == --cpu ]]; then exit 0; fi

target=("${GPUCC:-./build/gpucc}" --target=aarch64-linux-gnu -O2 -mgeneral-regs-only -c)
cat >"$tmp/sys.c" <<'SRC'
typedef unsigned long word;

// The syscall number and arguments are all fixed-register inputs.
// The first argument is also the result, so it must be loaded before SVC.
long invoke(long number, long fd, void *buffer, word length) {
    register long io asm("x0") = fd;
    register void *p asm("x1") = buffer;
    register word size asm("x2") = length;
    register long opt asm("x3") = 0;
    register long fourth asm("x4") = 0;
    register long fifth asm("x5") = 0;
    register long nr asm("x8") = number;
    asm volatile("svc #0" : "+r"(io)
                 : "r"(p), "r"(size), "r"(opt), "r"(fourth), "r"(fifth), "r"(nr) : "memory");
    return io;
}

word counter(void) {
    word ticks;
    asm volatile("isb\n\tisb\n\tisb\n\tisb");
    asm volatile("isb\n\tmrs %0, cntvct_el0" : "=r"(ticks));
    return ticks;
}

// The privileged instructions are checked in the object, never executed.
void privileged(word value, word *out) {
    asm volatile("mrs %0, " "clidr_el1" : "=r"(out[0]));
    asm volatile("msr " "CPACR_EL1" ", %x0" : : "rZ"(value));
    asm volatile("msr S3_0_C2_C0_3, %x0" : : "r"(value) : "memory");
    asm volatile("mrs %x0, pmevcntr30_el0" : "=r"(out[1]));
    asm volatile("msr\tdaifset, #0xf\t// mask exceptions\n" ::: "memory");
    asm volatile("msr daifclr, #3");
    asm volatile("dsb " "ishst" ::: "memory");
    asm volatile("dsb nsh" ::: "memory");
    asm volatile("dsb ld" ::: "memory");
    asm volatile("dsb st" ::: "memory");
    asm volatile("dmb osh" ::: "memory");
    asm volatile("dmb oshld" ::: "memory");
    asm volatile("dmb oshst" ::: "memory");
    asm volatile("isb sy" ::: "memory");
    asm volatile("hint #6" ::: "memory");
    asm volatile("wfi" ::: "memory");
    word id;
    asm volatile(".inst " "0xd5300000 | 0x4020 << 5" "\n\t" "mov %0, x0" : "=r"(id) :: "x0");
    out[2]=id;
}

#define WRITE_STATUS(rt) \
    "\t.irp\tnum,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30\n" \
    ".equ .L__gpr_num_x\\num, \\num\n" \
    ".equ .L__gpr_num_w\\num, \\num\n" \
    ".endr\n" \
    ".equ .L__gpr_num_xzr, 31\n" \
    ".equ .L__gpr_num_wzr, 31\n" \
    ".macro msr_s, sreg, rt\n" \
    ".inst (0xd5000000|(\\sreg)|(.L__gpr_num_\\rt))\n\t" \
    ".endm\n" \
    "msr_s (((3) << 19) | ((3) << 16) | ((4) << 12) | ((4) << 8) | ((1) << 5)), " rt "\n" \
    ".purgem msr_s\n"

// FPSR is accessible at EL0. Check both directions, including side effects
// in the input expression and the destination address.
word round_trip(word *values, word *out) {
    word i=0, j=0;
    asm volatile("msr fpsr, %x0" : : "rZ"(values[i++]) : "memory");
    asm volatile("mrs %0, fpsr" : "=r"(out[j++]) : : "memory");
    asm volatile(WRITE_STATUS("%x0") : : "r"(values[i++]));
    asm volatile("mrs %0, fpsr" : "=r"(out[j++]));
    word snapshot;
    asm volatile(".inst 0xd5200000 | 0xda21 << 5\nmov %x0,x0" : "=r"(snapshot) :: "x0");
    asm volatile(WRITE_STATUS("xzr"));
    asm volatile("mrs %0, fpsr" : "=r"(out[j++]));
    return snapshot==values[1] ? i*10+j : 0;
}
SRC
cat >"$tmp/check.c" <<'SRC'
#include <errno.h>
#include <sys/syscall.h>
#include <unistd.h>
typedef unsigned long word;
extern long invoke(long, long, void *, word);
extern word round_trip(word *, word *);
int main(void) {
    int pair[2];
    char in_byte='K', out_byte=0;
    if (pipe(pair)) return 2;
    if (invoke(SYS_write,pair[1],&in_byte,1)!=1) return 3;
    if (invoke(SYS_read,pair[0],&out_byte,1)!=1 || out_byte!=in_byte) return 4;
    if (invoke(SYS_read,-1,&out_byte,1)!=-EBADF) return 5;
    close(pair[0]);
    close(pair[1]);
    word in[]={1,0x8000010}, out[]={7,7,7,7};
    return round_trip(in,out)!=23 || out[0]!=in[0] || out[1]!=in[1] || out[2] || out[3]!=7;
}
SRC
"${target[@]}" "$tmp/sys.c" -o "$tmp/sys.o"
# Compare the ordered system instruction words, including Rt. Ignore padding.
for function in privileged round_trip counter; do
    aarch64-linux-gnu-objdump -d --disassemble="$function" "$tmp/sys.o" |
        awk 'next_move { print $2; next_move=0; next }
             $2 ~ /^d5/ && $2 != "d503201f" { print $2; next_move=($2=="d5380400" || $2=="d53b4420") }'
done >"$tmp/words"
diff -u - "$tmp/words" <<'WORDS'
d5390028
d5181048
d5182068
d53bebc8
d5034fdf
d50343ff
d5033a9f
d503379f
d5033d9f
d5033e9f
d50333bf
d50331bf
d50332bf
d5033fdf
d50320df
d503207f
d5380400
aa0003e8
d51b4428
d53b4428
d51b4428
d53b4428
d53b4420
aa0003e8
d51b443f
d53b4428
d5033fdf
d5033fdf
d5033fdf
d5033fdf
d5033fdf
d53be048
WORDS
aarch64-linux-gnu-gcc -O2 -static "$tmp/check.c" "$tmp/sys.o" -o "$tmp/check"
timeout 10 qemu-aarch64-static "$tmp/check"

for change in 's/"+r"(io)/"r"(io)/' 's/"r"(p)/"r"(io)/' 's/"r"(nr)/"r"(fourth)/' \
              's/"r"(nr) : "memory"/"r"(nr) : "cc"/' 's/asm("x0") = fd/asm("x1") = fd/' \
              's/cntvct_el0/cntvct_el0; nop/' 's/mrs %0, cntvct_el0/msr fpsr, %0/' \
              's/CPACR_EL1/midr_el1/' 's/pmevcntr30/pmevcntr31/' 's/S3_0_C2/S3_0_C16/' \
              's/#0xf/#16/' 's/daifclr, #3/daifclr, #3; nop/' 's/oshld/oshx/' \
              's/"rZ"(value)/"i"(value)/' 's/"rZ"(value)/"rZ"((int)value)/' \
              's/"=r"(out\[0\])/"+r"(out[0])/' 's/"r"(value) : "memory"/"r"(value) : "cc"/' \
              's/0xd5000000/0xd5200000/' 's/(4) << 8/(16) << 8/' \
              's/<< 19/<< 18/' 's/WRITE_STATUS("xzr")/WRITE_STATUS("%x0")/' \
              's/0xd5300000/0xd5100000/' 's/0x4020/0x8000/' 's/0xda21/0x10000/' \
              's/mov %0, x0/mov %0, x1/' 's/mov %0, x0/mov %0, x0; nop/' \
              's/"=r"(id)/"+r"(id)/' 's/word id;/unsigned id;/' 's/word id;/double id;/' \
              's/word id;/register word id asm("x0");/' 's/(id) :: "x0"/(id)/' \
              's/(id) :: "x0"/(id) :: "x1"/' 's/(id) :: "x0"/(id) :: "x0", "memory"/' \
              's/(id) :: "x0"/(id) : "r"(value) : "x0"/' \
              's/\.purgem msr_s/.purgem msr_s; nop/'; do
    sed "$change" "$tmp/sys.c" >"$tmp/bad.c"
    if cmp -s "$tmp/sys.c" "$tmp/bad.c" || "${target[@]}" "$tmp/bad.c" -o "$tmp/bad.o" 2>"$tmp/err"; then
        echo "expected unsupported assembly after $change" >&2
        exit 1
    fi
    grep -F 'unsupported assembly' "$tmp/err"
    test ! -e "$tmp/bad.o"
done
