#define RECORD(line, flags) \
    asm volatile(".pushsection __bug_table,\"aw\"; .align 2; 14470: .long 14471f - .; " \
                 ".pushsection .rodata.str,\"aMS\",@progbits,1; 14472: .string \"unit.c\"; " \
                 ".popsection; .long 14472b - .; .short " line "; .short " flags "; " \
                 ".align 2; .popsection; 14471: brk 0x800")

int check_a(int a) {
    if (a == 3) RECORD("33", "(1 << 0) |( (( 9 ) << 8) )");
    if (a == 4) RECORD("37", "(1 << 0)|((1 << 3) | ((9) << 8))");
    return a;
}
__attribute__((section(".text.second")))
void check_b(void) { RECORD("400", "0"); }
