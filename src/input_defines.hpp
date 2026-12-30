#pragma once

#include <charconv>
#include <map>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

inline std::string_view object_define_name(std::string_view def) {
    const auto name = def.substr(0, def.find('='));
    // __KERNEL__ changes the shared language defaults in HostVfsBuilder.
    if (name.empty() || name == "__KERNEL__" || def.find_first_of("\r\n") != std::string::npos ||
        def.back() == '\\') return {};
    for (size_t i = 0; i < name.size(); ++i) {
        char c = name[i];
        if (c != '_' && !(c >= 'A' && c <= 'Z') && !(c >= 'a' && c <= 'z') &&
            !(i && c >= '0' && c <= '9')) return {};
    }
    return name;
}

inline bool valid_coff_identifier(std::string_view name) {
    return !name.empty() && object_define_name(name) == name &&
           name != "defined" && name != "__LINE__" && name != "__FILE__" &&
           name != "__COUNTER__" && name != "__GPUCC_STEM__" &&
           name != "__has_include" && name != "__has_include_next";
}

inline bool valid_coff_define(std::string_view def) {
    const auto name = def.substr(0, def.find('='));
    if (!valid_coff_identifier(name)) return false;
    if (def.size() <= name.size() + 1) return true;
    auto value = def.substr(name.size() + 1);
    if (value.front() == '"') {
        // The preprocessor copies a quoted token verbatim. Keep the quotes
        // and exclude escapes, trigraphs and any second token.
        if (value.size() < 2 || value.back() != '"') return false;
        auto body = value.substr(1, value.size() - 2);
        for (unsigned char c : body)
            if (c < ' ' || c > '~' || c == '"' || c == '\\') return false;
        return body.find("??") == std::string_view::npos;
    }
    // Preserve a single identifier for rescanning at the point of use.
    // Its definition may come from a later -D or a source header.
    if (value.front() < '0' || value.front() > '9')
        return valid_coff_identifier(value) && value != "__has_attribute" &&
               value != "__INCLUDE_LEVEL__";

    // Larger unsuffixed literals can depend on the width of long.
    int base = 10;
    if (value.size() > 1 && value.front() == '0') {
        if (value[1] != 'x' && value[1] != 'X') return false;
        value.remove_prefix(2);
        base = 16;
    }
    unsigned n;
    const auto end = value.data() + value.size();
    const auto parsed = std::from_chars(value.data(), end, n, base);
    return parsed.ec == std::errc() && parsed.ptr == end && n <= 0x7fffffffU;
}

// Each -U removes all builtins and definitions of that name preceding it.
// Record the first index in cli_defines that survives the last -U.
using CoffUndefines = std::map<std::string, size_t, std::less<>>;

// Indices refer to the expanded input list, before the scheduler reorders it.
// Each pending option records how many ordinary -Ds preceded it.
using InputDefines = std::vector<std::vector<std::string>>;
using PendingInputDefines = std::vector<std::pair<size_t, std::string>>;

inline bool resolve_input_defines(size_t count, const std::vector<std::string>& common,
                                  const PendingInputDefines& pending, InputDefines& out) {
    out.clear();
    if (pending.empty()) return true;
    out.resize(count);
    for (const auto& [pos, arg] : pending) {
        const auto colon = arg.find(':');
        if (colon == std::string::npos) return false;
        size_t index = 0;
        const auto parsed = std::from_chars(arg.data(), arg.data() + colon, index);
        if (parsed.ec != std::errc() || parsed.ptr != arg.data() + colon || index >= count)
            return false;

        const std::string def = arg.substr(colon+1);
        const auto name = object_define_name(def);
        if (name.empty()) return false;

        // All command-line definitions precede forced includes. A later
        // ordinary -D with this name overrides the local definition too.
        bool shadowed = false;
        for (size_t k = pos; k < common.size(); ++k) {
            if (common[k].compare(0, common[k].find_first_of("=("), name) == 0) {
                shadowed = true;
                break;
            }
        }
        if (!shadowed) out[index].push_back(def);
    }
    return true;
}
