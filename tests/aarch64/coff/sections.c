static int x(void) { return 42; }
int (*ptr)(void) = x;
extern double scale_by(double, int);
double forward_scale(double x) { return scale_by(x, 7); }
double answer(double x) { return forward_scale(x); }
int unused(void) { return 31; }
