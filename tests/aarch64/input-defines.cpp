#include "input_defines.hpp"
#include <cassert>

int main() {
    for (auto good : {"FEATURE", "_API=", "__BUILD__", "VERSION=0", "A1=2147483647",
                      "HEX=0x0700", "HEX=0X7fFFffff", "X=abc", "API=_API_V2",
                      "CALL=__stdcall", "ALIAS=ALIAS", "WIDTH=__SIZEOF_INT__",
                      "X=\"abc\"", "X=\"\"", "X=\"a=b c\"", "X=\"/* // # $ { } ?\""})
        assert(valid_coff_define(good));
    for (auto bad : {"", "=1", "3BAD", "A-B", "FUNC(x)=x", "A=1\n#define B", "X=1\r",
                     "X=\\", "__KERNEL__", "defined", "__LINE__=3", "__FILE__", "__COUNTER__",
                     "X=+1", "X=-1", "X=01", "X=0x", "X=0x-1", "X=1U", "X=2147483648",
                     "X=0x80000000", "X=4294967296", "X=1+2",
                     "X=\"", "X=\"abc", "X=abc\"", "X=\"a\"\"b\"", "X=\"a\" b", "X=\"a\"/*x*/",
                     "X=L\"x\"", "X=u8\"x\"", "X='a'", "X=\"a\\\"b\"", "X=\"a\\n\"", "X=\"a\\\"",
                     "X=\"a\n#define Y\"", "X=\"a\r\"", "X=\"\t\"", "X=\"\x7f\"", "X=\"\x80\"",
                     "X=\"?" "?/\"",
                     "X=abc=1", "X=abc=", "X=abc def", "X=abc()", "X=abc+1", "X=abc/*x*/",
                     "X=abc\n#define Y", "X=abc\\", "X=2abc", "X=defined", "X=__KERNEL__",
                     "X=__LINE__", "X=__FILE__", "X=__COUNTER__", "X=__GPUCC_STEM__",
                     "X=__has_include", "X=__has_include_next", "X=__has_attribute", "X=__INCLUDE_LEVEL__"})
        assert(!valid_coff_define(bad));

    assert(!valid_coff_define(std::string_view("X=\"a\0b\"", 7)));

    InputDefines local;
    assert(resolve_input_defines(2, {"COMMON", "OLD=4", "LATER=3"},
           {{1, "1:SHORT"}, {2, "0:OLD=7"}, {2,"1:LATER=6"}, {3, "0:F="},
            {3, "0:LINE=\"a:b=c\""}, {3,"1:SHORT=17"}}, local));
    assert((local == InputDefines{{"OLD=7", "F=", "LINE=\"a:b=c\""}, {"SHORT", "SHORT=17"}}));
    for (auto bad : {"", "0", ":NAME", "-1:X", "+0:X", "2:X", "18446744073709551616:X",
                     "0:", "0:=value", "1:3B=4", "0:BAD-MACRO", "1:FUNC(x)=x", "0:A=a\n#define B",
                     "1:A=v\r", "1:A=v\\", "0:__KERNEL__"}) {
        assert(!resolve_input_defines(2, {}, {{0,bad}}, local));
    }
    assert(resolve_input_defines(2, {}, {}, local));
    assert(local.empty());
}
