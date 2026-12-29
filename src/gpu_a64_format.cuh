#pragma once

// Only ordinary calls have the individual operands available. A vprintf
// variant instead passes a va_list whose contents are unknown here.
__device__ inline int a64_format_index(uint64_t name) {
    if (name==decl_fnv1a_cstr("printf")) return 0;
    if (name==decl_fnv1a_cstr("fprintf") || name==decl_fnv1a_cstr("sprintf") ||
        name==decl_fnv1a_cstr("dprintf") || name==decl_fnv1a_cstr("asprintf")) return 1;
    if (name==decl_fnv1a_cstr("snprintf")) return 2;
    return -1;
}

// strftime conversions that use two-digit years or a locale-dependent
// date representation. Escaped percent signs consume no conversion.
__device__ inline bool a64_short_year(const char* p) {
    while (*p) {
        if (*p++!='%') continue;
        if (*p=='%') { ++p; continue; }
        while (*p=='_' || *p=='-' || *p=='^' || *p=='#' || (*p>='0' && *p<='9')) ++p;
        if (*p=='E' || *p=='O') ++p;
        if (!*p) break;
        char c=*p++;
        if (c=='y' || c=='g' || c=='D' || c=='x' || c=='c') return true;
    }
    return false;
}

// Check ordinary narrow printf literals against the promoted variadic
// arguments. Stop at positional notation, which needs a separate index
// for each conversion, field width and precision.
template<class Arg>
__device__ __noinline__ bool a64_printf_matches(const TuEnv& env, const char* fmt,
                                                int next, int count, const Arg* args) {
    auto digit = [](char c) { return c>='0' && c<='9'; };
    auto integer = [&](unsigned width) {
        if (next>=count) return false;
        const TypeRec& t=env.types[args[next++].tid];
        return ty_is_int(t) && t.size==width;
    };
    while (*fmt) {
        if (*fmt++!='%') continue;
        if (*fmt=='%') { ++fmt; continue; }
        while (*fmt=='+' || *fmt=='-' || *fmt=='#' || *fmt==' ' || *fmt=='0' || *fmt=='\'') ++fmt;
        for (int field=0; field<2; ++field) {
            if (field) {
                if (*fmt!='.') break;
                ++fmt;
            }
            if (*fmt=='*') {
                ++fmt;
                if (digit(*fmt)) return true;
                if (!integer(4)) return false;
            } else {
                while (digit(*fmt)) ++fmt;
                if (*fmt=='$') return true;
            }
        }
        int width=4;
        bool wide=false, extended=false;
        if (*fmt=='h') {
            ++fmt;
            if (*fmt=='h') ++fmt;
        } else if (*fmt=='l') {
            ++fmt;
            if (*fmt=='l') ++fmt;
            width=8;
            wide=true;
        } else if (*fmt=='j' || *fmt=='z' || *fmt=='t') {
            ++fmt;
            width=8;
        } else if (*fmt=='L') {
            ++fmt;
            extended=true;
        }
        if (!*fmt) return false;
        char c=*fmt++;
        if (c=='m') continue;
        if (next>=count) return false;
        const TypeRec& t=env.types[args[next].tid];
        if (c=='i' || c=='u' || c=='x' || c=='X' || c=='o' || c=='d' || c=='b' || c=='B' || c=='c') {
            if (!integer(c=='c' ? 4 : width)) return false;
        } else if (c=='s' || c=='p' || c=='n') {
            if (t.kind!=TY_PTR) return false;
            const TypeRec& elem=env.types[t.base];
            if (c=='s' && (!ty_is_int(elem) || elem.size!=(wide ? 4 : 1))) return false;
            if (c=='n' && !ty_is_int(elem)) return false;
            ++next;
        } else if (c=='a' || c=='A' || c=='f' || c=='F' || c=='g' || c=='G' || c=='e' || c=='E') {
            if (t.kind!=(extended ? TY_F80 : TY_F64)) return false;
            ++next;
        } else return false;
    }
    return next==count;
}

// A conservative lower bound for successful, non-positional narrow
// formatting. Count the terminating byte and constant field widths.
// Unknown conversions and dynamic precisions cannot prove overflow.
__device__ __noinline__ uint64_t a64_min_format_size(const char* p, bool& pointer_format) {
    uint64_t bytes = 1;
    auto digit = [](char c) { return c>='0' && c<='9'; };
    while (*p) {
        if (*p++ != '%') { ++bytes; continue; }
        if (*p=='%') { ++p; ++bytes; continue; }
        while (*p=='+' || *p=='-' || *p=='#' || *p==' ' || *p=='0') ++p;
        unsigned width = 0;
        while (digit(*p)) {
            if (width>100000000) return 0;
            width = 10*width + (*p++ - '0');
        }
        bool precision = *p=='.';
        if (precision) {
            ++p;
            while (digit(*p)) ++p;
        }
        while (*p=='h' || *p=='l' || *p=='z' || *p=='t' || *p=='j') ++p;
        if (!*p) return 0;
        switch (*p++) {
        case 'c': bytes += width ? width : 1; break;
        case 's': bytes += width; break;
        case 'p':
            // A pointer needs at least a prefix and one digit. Suffixes
            // such as %pK have a different meaning for Linux printk.
            pointer_format=true;
            bytes += width>3 ? width : 3;
            break;
        case 'u': case 'd': case 'i': case 'o': case 'x': case 'X':
            bytes += width || precision ? width : 1;
            break;
        default: return 0;
        }
    }
    return bytes;
}
