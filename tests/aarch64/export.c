int first(int x) { return x + 1; }
int second(int x) { return x + 2; }

asm(".section \".export_symbol\",\"a\" ; __export_symbol_first: ; "
    ".asciz \"GPL\" ; .ascii \"SUBSYSTEM\" \"\\0\" ; "
    ".balign 8 ; .quad first ; .previous");
asm(".section \".export_symbol\",\"a\" ; __export_symbol_second: ; "
    ".asciz \"\" ; .asciz \"\" ; .balign 8 ; .quad second ; .previous");
