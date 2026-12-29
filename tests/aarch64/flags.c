extern int callback(int x);
int leaf(int x) { return x + 1; }
int caller(int x) { return callback(x) + 3; }
__attribute__((section(".init.text"))) int init_func(int x) { return x * 2; }
int variable = 5;
