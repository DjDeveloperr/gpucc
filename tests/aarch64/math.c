extern double sqrt(double);
extern float sqrtf(float);

float square_rootf(float x) { return sqrtf(x); }
double square_root(double x) { return sqrt(x); }
double mag(double x) { return __builtin_fabs(x); }
float magf(float x) { return __builtin_fabsf(x); }

struct point { int x, y; };
typedef struct point coords;
struct box { int id; coords; };
int read_y(struct box *p) { return p->y; }

#if defined(__NO_MATH_ERRNO__) && defined(__NO_TRAPPING_MATH__)
int no_errno = 1;
#else
int no_errno = 0;
#endif
