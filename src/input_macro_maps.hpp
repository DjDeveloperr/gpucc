#pragma once
#include <charconv>
#include <cstdint>
#include <string>
#include <vector>

// Each input has an ordered suffix of the shared macro prefix maps.
using InputMacroMaps = std::vector<std::vector<std::string>>;

inline bool resolve_input_maps(size_t count, const std::vector<std::string>& args, InputMacroMaps& maps) {
    maps.clear();
    if (args.empty()) return true;
    maps.resize(count);
    for (const auto& arg : args) {
        auto colon = arg.find(':');
        if (colon == std::string::npos || arg.find('=', colon + 1) == std::string::npos) return false;
        size_t index = 0;
        auto parsed = std::from_chars(arg.data(), arg.data() + colon, index);
        if (parsed.ec != std::errc() || parsed.ptr != arg.data() + colon || index >= count) return false;
        maps[index].push_back(arg.substr(colon + 1));
    }
    return true;
}

// Store NUL-terminated OLD=NEW strings in lookup order, followed by an
// empty string. Offset zero is reserved for the shared spelling.
inline std::vector<uint32_t> pack_input_maps(const InputMacroMaps& maps, std::string& paths) {
    std::vector<uint32_t> offsets(maps.size());
    for (size_t i = 0; i < maps.size(); ++i) {
        if (maps[i].empty()) continue;
        if (paths.empty()) paths.push_back('\0');
        offsets[i] = paths.size();
        for (auto it = maps[i].rbegin(); it != maps[i].rend(); ++it) {
            paths.append(*it);
            paths.push_back('\0');
        }
        paths.push_back('\0');
    }
    return offsets;
}

template<class Output>
#ifdef __CUDACC__
__device__
#endif
inline void put_escaped_path(Output& out, const char* path, uint32_t n) {
    for (uint32_t i = 0; i < n; ++i) {
        char c = path[i];
        if (c == '\n' || c == '\r') {
            out.putc('\\');
            out.putc(c == '\n' ? 'n' : 'r');
        } else {
            if (c == '\\' || c == '"') out.putc('\\');
            out.putc(c);
        }
    }
}

// Match the original lookup key, including for shared and forced headers.
// On a miss the caller uses the already escaped shared spelling.
#ifdef __CUDACC__
__device__
#endif
inline const char* matching_input_map(const char* maps, const char* path, uint32_t n, uint32_t& prefix) {
    while (maps && *maps) {
        uint32_t k = 0;
        while (k < n && maps[k] != '=' && maps[k] == path[k]) ++k;
        if (maps[k] == '=') {
            prefix = k;
            return maps + k + 1;
        }
        while (*maps) ++maps;
        ++maps;
    }
    return nullptr;
}

template<class Output>
#ifdef __CUDACC__
__device__
#endif
inline bool put_input_macro_path(Output& out, const char* maps, const char* path, uint32_t n) {
    uint32_t k = 0;
    const char* replacement = matching_input_map(maps, path, n, k);
    if (!replacement) return false;
    uint32_t len = 0;
    while (replacement[len]) ++len;
    put_escaped_path(out, replacement, len);
    put_escaped_path(out, path + k, n - k);
    return true;
}
