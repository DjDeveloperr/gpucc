#pragma once
#include "common.cuh"
#include <algorithm>
#include <istream>
#include <string>
#include <vector>

namespace gpu_rust {
// Kbuild's bare and key="value" switches are independent set members.
// Restrict keys to an uppercase initial so target and compiler predicates
// (target_arch, unix, debug_assertions, ...) never silently test false.
constexpr unsigned max_cfg_bytes = 255;
__host__ __device__ inline bool valid_cfg(const char* s, unsigned n) {
    if (!n || n > max_cfg_bytes || s[0] < 'A' || s[0] > 'Z') return false;
    unsigned i = 1;
    while (i < n && is_ident_cont_ch(s[i]) && s[i] != '$') ++i;
    if (dev_streq_cstr(s, i, "Self")) return false;
    if (i == n) return true;
    if (n-i < 3 || s[i] != '=' || s[i+1] != '"' || s[n-1] != '"') return false;
    for (i += 2; i < n-1; ++i)
        if (s[i] < ' ' || s[i] > '~' || s[i] == '"' || s[i] == '\\') return false;
    return true;
}

// The Rust ABI is toolchain-specific. Carry the nonzero base-62 digits of
// the v0 core crate identifier (Cs..._) losslessly in one device token.
// This is independent of cfg keys and cannot be enabled by a response file.
inline uint64_t core_id(const std::string& id) {
    if (id.size()<4 || id.size()>14 || id.compare(0,2,"Cs") || id.back()!='_' || id[2]=='0') return 0;
    uint64_t value = 0;
    for (unsigned i=2; i+1<id.size(); ++i) {
        char c = id[i];
        unsigned digit = c>='0' && c<='9' ? c-'0' : c>='a' && c<='z' ? c-'a'+10 :
                         c>='A' && c<='Z' ? c-'A'+36 : 62;
        if (digit>=62 || value>(UINT64_MAX-digit)/62) return 0;
        value = value*62 + digit;
    }
    return value;
}

struct CfgOptions {
    std::vector<std::string> entries;

    bool add(const std::string& arg) {
        if (entries.size() >= 65536 || arg.size() > max_cfg_bytes ||
            !valid_cfg(arg.data(), arg.size())) return false;
        entries.push_back(arg);
        return true;
    }

    // rustc response files have one literal argument per line, with no
    // shell unquoting. Accept only the generated --cfg=... format.
    bool response(std::istream& input, std::string line) {
        do {
            if (!line.empty() && line.back() == '\r') line.pop_back();
            if (line.compare(0, 6, "--cfg=") || !add(line.substr(6))) return false;
        } while (std::getline(input, line));
        return input.eof() && !input.bad();
    }

    // Single transfer: count, byte offsets from the base, then sorted
    // NUL-terminated strings. Device lookup compares full spellings.
    std::vector<uint32_t> pack() {
        if (entries.empty()) return {};
        std::sort(entries.begin(), entries.end());
        entries.erase(std::unique(entries.begin(), entries.end()), entries.end());
        unsigned bytes = (entries.size()+1) * sizeof(uint32_t);
        for (const auto& entry : entries) bytes += entry.size()+1;
        std::vector<uint32_t> data((bytes+3)/4);
        data[0] = entries.size();
        unsigned offset = (data[0]+1) * sizeof(uint32_t);
        for (unsigned i = 0; i < data[0]; ++i) {
            data[i+1] = offset;
            memcpy(reinterpret_cast<char*>(data.data()) + offset,
                   entries[i].c_str(), entries[i].size()+1);
            offset += entries[i].size()+1;
        }
        return data;
    }
};

__device__ inline bool configured(const uint32_t* data, const char* key, unsigned length) {
    if (!data) return false;
    unsigned lo = 1, hi = data[0]+1;
    while (lo < hi) {
        unsigned mid = (lo + hi)/2;
        const char* entry = reinterpret_cast<const char*>(data) + data[mid];
        unsigned i = 0;
        while (i < length && key[i] == entry[i]) ++i;
        if (i == length && !entry[i]) return true;
        if (i < length && key[i] > entry[i]) lo = mid+1;
        else hi = mid;
    }
    return false;
}
} // namespace gpu_rust
