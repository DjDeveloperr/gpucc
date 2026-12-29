struct Flex { int n; int data[]; };
struct Zero { int n; int data[0]; };
struct One { int n; int data[1]; };
const struct Flex flex = {3, {17, 23, 29}};
const struct Zero zero = {0};
const struct One one = {1, {31}};
int fetch(int i) { return flex.data[i] + one.data[0]; }
