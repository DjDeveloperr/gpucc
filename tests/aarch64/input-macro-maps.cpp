#include "input_macro_maps.hpp"
#include <cassert>

struct Output {
    std::string value;
    void putc(char c) { value.push_back(c); }
};

int main() {
    InputMacroMaps maps;
    for (auto bad : {"", "0", ":old=new", "-1:a=b", "1:old", "2:a=b", "1a:x=y", "18446744073709551616:x=y"})
        assert(!resolve_input_maps(2, {bad}, maps));
    assert(resolve_input_maps(4, {"0:/obj/=fallback/", "2:/obj/=new:=/", "0:/obj/sub/=",
                                  "2:/inc/=a\"b\\", "1:=all/"}, maps));
    std::string paths = "existing paths";
    auto offsets = pack_input_maps(maps, paths);
    assert(offsets.size() == 4 && !offsets[3]);
    auto check = [&](unsigned root, std::string path, std::string expected, bool hit = true) {
        Output out;
        assert(put_input_macro_path(out, paths.data() + offsets[root], path.data(), path.size()) == hit);
        assert(out.value == expected);
    };
    // The same file can be reached by several roots in any wave order.
    check(2, "/obj/sub/shared.h", "new:=/sub/shared.h");
    check(0, "/obj/sub/shared.h", "shared.h");
    check(1, "/obj/sub/shared.h", "all//obj/sub/shared.h");
    check(0, "/obj/a.c", "fallback/a.c");
    check(0, "/obj", "", false);
    check(0, "/inc/header.h", "", false);
    check(2, "/inc/\n\r\"x", R"(a\"b\\\n\r\"x)");
    check(2, "/obj/", "new:=/");
    assert(resolve_input_maps(3, {}, maps) && maps.empty());
}
