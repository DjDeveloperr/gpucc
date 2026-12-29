extern int callee(void);
int answer(void) { return 42; }
int increment(void) { return callee() + 1; }
int forward(void) { return callee(); }
