#include <assert.h>
#include <math.h>
#include <errno.h>
extern float square_rootf(float), magf(float);
extern double square_root(double), mag(double);
extern int no_errno;
struct box { int id, x, y; };
extern int read_y(struct box *);
int main(void) {
    struct box b = {1, 2, 3};
    assert(read_y(&b) == 3);
    for (int i=0;i<2000;i++) {
        double v=i / 5.0;
        assert(square_root(v)==sqrt(v));
        assert(square_rootf(v)==sqrtf(v));
        assert(mag(-v)==v && magf(-v)==(float)v);
    }
    assert(!signbit(mag(-0.0)) && !signbit(magf(-0.0f)));
    errno=0;
    assert(isnan(square_root(-1)));
#ifdef NO_ERRNO
    assert(no_errno && !errno);
#else
    assert(!no_errno && errno == EDOM);
#endif
}
