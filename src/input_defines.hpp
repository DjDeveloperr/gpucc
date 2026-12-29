#pragma once

#include <charconv>
#include <string>
#include <utility>
#include <vector>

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
        const std::string name = def.substr(0, def.find('='));
        // __KERNEL__ changes the shared language defaults in HostVfsBuilder.
        if (name.empty() || name == "__KERNEL__" || def.find_first_of("\r\n") != std::string::npos ||
            def.back() == '\\') return false;
        for (size_t i = 0; i < name.size(); ++i) {
            char c = name[i];
            if (c != '_' && !(c >= 'A' && c <= 'Z') && !(c >= 'a' && c <= 'z') &&
                !(i && c >= '0' && c <= '9')) return false;
        }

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
