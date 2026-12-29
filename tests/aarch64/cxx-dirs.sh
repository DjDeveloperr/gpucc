#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/test.cpp" <<'CPP'
#include "arm64_cxx_dirs.hpp"
#include <cassert>
#include <fstream>
int main(int argc, char** argv) {
    assert(argc==2);
    namespace fs=std::filesystem;
    const fs::path root(argv[1]);
    auto file=[](const fs::path& p) {
        fs::create_directories(p.parent_path());
        std::ofstream(p) << "marker";
    };
    auto cross=root/"aarch64-linux-gnu/include/c++", host=root/"include/c++";
    file(host/"27/cstddef");
    file(root/"include/x86_64-linux-gnu/c++/27/bits/c++config.h");
    std::vector<std::string> dirs={"explicit"};
    arm64_cxx_dirs(dirs,root);
    assert(dirs.size()==1);
    for (const char* version : {"9","12.1.0","12.10.0","12.2.0","16.broken"}) {
        file(cross/version/"cstddef");
        file(cross/version/"aarch64-linux-gnu/bits/c++config.h");
    }
    arm64_cxx_dirs(dirs,root);
    assert(dirs.size()==3 && dirs[1]==cross/"12.10.0" &&
           dirs[2]==cross/"12.10.0/aarch64-linux-gnu");
    file(host/"16/cstddef");
    file(root/"include/aarch64-linux-gnu/c++/16/bits/c++config.h");
    fs::create_directories(host/"16/backward");
    dirs.clear();
    arm64_cxx_dirs(dirs,root);
    assert(dirs.size()==3 && dirs[0]==host/"16" && dirs[2]==host/"16/backward");
}
CPP
"${CXX:-c++}" -std=c++17 -Isrc -Wall -Wextra -Werror "$tmp/test.cpp" -o "$tmp/test"
"$tmp/test" "$tmp/root"
