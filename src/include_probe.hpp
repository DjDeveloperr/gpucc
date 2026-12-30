#pragma once

// Use the same literal header syntax when staging files and when evaluating
// an active probe. A probe must never act as an unconditional include.
struct IncludeProbe {
    const char* name;
    unsigned length;
    bool quoted;
    const char* end;
};

__host__ __device__ inline bool parse_include_probe(const char* p, const char* end, IncludeProbe& out) {
    auto spaces = [&]() {
        while (p != end && (*p == ' ' || *p == '\t' || *p == '\r')) ++p;
    };
    spaces();
    if (p == end || *p++ != '(') return false;
    spaces();
    if (p == end || (*p != '"' && *p != '<')) return false;
    bool quoted = *p++ == '"';
    const char* start = p;
    while (p != end && *p != (quoted ? '"' : '>')) {
        if (*p == '\\' || *p == '\n' || *p == '\r' || !*p) return false;
        ++p;
    }
    if (p == end || p == start || *start == '/' || p - start >= 384) return false;
    unsigned length = unsigned(p - start);
    ++p;
    spaces();
    if (p == end || *p++ != ')') return false;
    out = {start, length, quoted, p};
    return true;
}
