#include "input_defines.hpp"
#include <cassert>

int main() {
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
