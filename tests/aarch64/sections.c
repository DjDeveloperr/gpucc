int value = 7;
int *pointer = &value;
int zero;
const int lookup[3] = {3, 5, 9};
__attribute__((visibility("default"))) int exported(int x);
int exported(int x) { return *pointer + lookup[x] + zero; }
int unused(void) { return 42; }
__attribute__((section(".init.text"))) int startup(void) { return 13; }
