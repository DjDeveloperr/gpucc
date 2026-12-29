// The outer function and nested callback signatures share parser scratch.
// The callback needs a double-to-float conversion before an indirect call.
double dispatch(int bias, double (*apply)(float), double x) {
    return apply(x) + bias;
}

int roundtrip(int (*first)(double), int (*second)(int), float x) {
    return second(first(x));
}
