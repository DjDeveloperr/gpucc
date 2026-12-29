extern const unsigned char table[];
const unsigned char table[] = {3, 1, 4, 1, 5};
const int blank;
int target = 13;
const int *mutable_slots[] = {&target};
int *const fixed_slots[] = {&target};
const int *const fixed = &target;
const int aligned __attribute__((aligned(64))) = 17;
int lookup(void) { return table[2] + blank + *mutable_slots[0] + *fixed_slots[0] + *fixed + aligned; }
