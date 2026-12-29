#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

extern const wchar_t letters[], bounded[], *suffix;
unsigned literal_bytes(void), letters_bytes(void), char_bytes(void), wide_char(void);
unsigned wide_max(void), wide_width(void), wide_size(void), local(unsigned), indexed(unsigned);

#define CHECK(expr) do { if (!(expr)) { puts(#expr); return 1; } } while (0)
int main(void) {
    const wchar_t expected[] = L"aΩé🚀\0z";
    const wchar_t buf[6] = L"ģD\t";
    CHECK(wide_size() == sizeof(wchar_t));
    CHECK(wide_width() == 8 * sizeof(wchar_t));
    CHECK(wide_max() == WCHAR_MAX);
    CHECK(letters_bytes() == sizeof(expected));
    CHECK(literal_bytes() == sizeof(L"A🚀"));
    CHECK(char_bytes() == sizeof(L'Ω'));
    CHECK(wide_char() == 0x3a9);
    for (unsigned i = 0; i < sizeof(expected)/sizeof(wchar_t); i++)
        CHECK(letters[i] == expected[i]);
    CHECK(bounded[0] == 'B' && bounded[1] == 'C');
    CHECK((uintptr_t)suffix % _Alignof(wchar_t) == 0);
    CHECK(suffix[0] == 'B' && suffix[1] == 0x20ac && suffix[2] == 0);
    for (unsigned i = 0; i < 6; i++) CHECK(local(i) == buf[i]);
    for (unsigned i = 0; i < 5; i++) CHECK(indexed(i) == L"ABCΩ"[i]);
    return 0;
}
