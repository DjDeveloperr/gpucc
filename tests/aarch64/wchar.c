#include <stddef.h>
#include <stdint.h>

const wchar_t letters[] = "a" L"\u03a9" L"é" L"\U0001f680" "\0z";
const wchar_t *suffix = L"AB\x20ac" + 1;
const wchar_t bounded[2] = L"BC";

unsigned literal_bytes(void) { return sizeof(L"A\U0001f680"); }
unsigned letters_bytes(void) { return sizeof(letters); }
unsigned char_bytes(void) { return sizeof(L'\x03a9'); }
unsigned wide_char(void) { return L'\u03a9'; }
unsigned wide_max(void) { return WCHAR_MAX; }
unsigned wide_width(void) { return __WCHAR_WIDTH__; }
unsigned wide_size(void) { return __SIZEOF_WCHAR_T__; }
unsigned local(unsigned i) {
    wchar_t buf[6] = L"ģ" "D" L"\t";
    return buf[i];
}
unsigned indexed(unsigned i) { return L"ABC\u03a9"[i]; }
