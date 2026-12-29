extern int leaf(int), caller(int), init_func(int), variable;
int callback(int x) { return x * 5; }
int main(void) {
    return leaf(2) != 3 || caller(4) != 23 || init_func(6) != 12 || variable != 5;
}
