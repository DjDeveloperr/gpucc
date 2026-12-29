#define END(...) __LINE__
#define WRAP(a,...) __LINE__, __VA_ARGS__, END(), __LINE__
#define PAIR(a,b) __LINE__, a, b, __LINE__
int lines[] = {
 END(abc,
 abc),
 WRAP(0,
  __LINE__,
  __LINE__),
 PAIR(
  __LINE__,
  __LINE__),
 __LINE__,
#define FORWARD(a, ...) INNER(a, __VA_ARGS__)
#define INNER(a, ...) __VA_ARGS__, END(x), a
 FORWARD(3,
         4,
         5),
 __LINE__
};
