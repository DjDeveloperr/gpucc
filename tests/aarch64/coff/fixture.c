#if !defined(_WIN64) || !defined(_WIN32) || defined(__LP64__) || defined(__ELF__) || defined(__linux__)
#error wrong target
#endif
#if __SIZEOF_LONG__ != 4 || __SIZEOF_WCHAR_T__ != 2 || __SIZEOF_POINTER__ != 8 || defined(__CHAR_UNSIGNED__)
#error wrong data model
#endif
int answer(void) { return 42; }
extern double scale(double);
double forward_scale(double x) { return scale(x); }
int initialized = 17;
int zeroed;
extern int foreign_counter;
int *counter_pointer = &foreign_counter;
const int readonly_value = 9;
