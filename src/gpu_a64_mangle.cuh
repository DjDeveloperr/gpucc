#pragma once
#include <stdint.h>

// AArch64 ELF, Itanium ABI subset for ordinary free functions. Supply resolved
// identifiers and canonical C++ types (including parameter adjustments). C
// TypeRec alone loses e.g. char vs signed char and long vs long long.
// No parsing, allocation, recursion, or dependency on a host ABI.
namespace a64_mangle {

struct Text {
    const char* data = nullptr;
    unsigned size = 0;
};

struct Name {
    Text id;
    Text scope = {}; // optional single namespace (std only for ordinary functions)
};

enum class Kind : uint8_t {
    Invalid, Void, Bool, Char, SChar, UChar, Short, UShort, Int, UInt, Long, ULong,
    LongLong, ULongLong, Int128, UInt128, Float, Double, LongDouble, WChar,
    Char16, Char32, NullPtr, BFloat16, Float32, Float64, Float128, Float32x, Float64x,
    Named, TemplateParam
};

enum class Layer : uint8_t { End, Const, Volatile, ConstVolatile, Pointer, LRef, RRef };

constexpr unsigned MaxLayers = 8;

struct Type {
    Kind kind = Kind::Invalid;
    Layer layers[MaxLayers] = {}; // inside out, End-padded. Combine adjacent cv qualifiers.
    Name name = {};       // Named: class, struct, union or enum
    unsigned index = 0;   // TemplateParam: zero-based position in template argument list
};

enum class ArgKind : uint8_t { Type, UInt, Bool };

struct TemplateArg {
    ArgKind kind;
    unsigned value = 0; // UInt or Bool
    Type type = {};
};

enum class Linkage : uint8_t { External, Internal, C };
enum class Dialect : uint8_t { GCC, Clang };

struct Function {
    Name name;
    const Type* params = nullptr;
    unsigned count = 0; // empty list for (void)
    Linkage linkage = Linkage::External;
    bool variadic = false;
    // Function template specialization: encode the primary's dependent
    // signature, not the instantiated parameter and result types.
    const TemplateArg* args = nullptr;
    unsigned arg_count = 0;
    Type result = {}; // required for templates, ignored for non-templates
};

enum class Status : uint8_t { Ok, Invalid, Limit, NoSpace };

namespace detail {
constexpr unsigned MaxParams = 64, MaxArgs = 8, MaxSubs = 96, MaxId = 255;

__device__ inline bool equal(Text a, Text b) {
    if (a.size != b.size) return false;
    for (unsigned i = 0; i < a.size; ++i)
        if (a.data[i] != b.data[i]) return false;
    return true;
}

__device__ inline bool cv(Layer l) {
    return l == Layer::Const || l == Layer::Volatile || l == Layer::ConstVolatile;
}

__device__ inline char builtin(Kind k) {
    switch (k) {
    case Kind::Void: return 'v';
    case Kind::Bool: return 'b';
    case Kind::Char: return 'c';
    case Kind::SChar: return 'a';
    case Kind::UChar: return 'h';
    case Kind::Short: return 's';
    case Kind::UShort: return 't';
    case Kind::Int: return 'i';
    case Kind::UInt: return 'j';
    case Kind::Long: return 'l';
    case Kind::ULong: return 'm';
    case Kind::LongLong: return 'x';
    case Kind::ULongLong: return 'y';
    case Kind::Int128: return 'n';
    case Kind::UInt128: return 'o';
    case Kind::Float: return 'f';
    case Kind::Double: return 'd';
    case Kind::LongDouble: return 'e';
    case Kind::WChar: return 'w';
    default: return 0;
    }
}

// A substitution refers back into the caller's signature. Keep just the
// source index and layer count, comparing exact names rather than hashes.
constexpr unsigned Result = MaxParams, FirstArg = Result + 1;
constexpr unsigned FunctionScope = 254, TemplateName = 255, Scope = 255;
struct Sub { uint8_t source, depth; };

struct Encoder {
    const Function& fn;
    char* out;
    unsigned cap;
    unsigned used = 0;
    Status status = Status::Ok;
    unsigned count = 0;
    Sub subs[MaxSubs];

    // Only entries below count are live. Avoid clearing the per-thread table.
    __device__ Encoder(const Function& f, char* dst, unsigned capacity)
        : fn(f), out(dst), cap(capacity) {}

    __device__ void put(char c) {
        if (status != Status::Ok) return;
        if (used >= cap - 1) status = Status::NoSpace;
        else out[used++] = c;
    }

    __device__ void number(unsigned n, unsigned base = 10) {
        char digits[10];
        unsigned len = 0;
        do {
            unsigned d = n % base;
            digits[len++] = char(d < 10 ? '0' + d : 'A' + d - 10);
            n /= base;
        } while (n);
        while (len) put(digits[--len]);
    }

    __device__ bool identifier(Text id) {
        if (id.size > MaxId) { status = Status::Limit; return false; }
        if (!id.data || !id.size) return false;
        for (unsigned i = 0; i < id.size; ++i) {
            char c = id.data[i];
            if (!(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (i && c >= '0' && c <= '9'))) return false;
        }
        return true;
    }

    __device__ bool valid(Name n) {
        if (!identifier(n.id)) return false;
        return !n.scope.size || (identifier(n.scope) && !equal(n.scope, {"std", 3}));
    }

    __device__ void write(Text id, bool prefix = true) {
        if (prefix) number(id.size);
        for (unsigned i = 0; i < id.size; ++i) put(id.data[i]);
    }

    __device__ const Type& type(unsigned src) const {
        if (src < Result) return fn.params[src];
        if (src == Result) return fn.result;
        return fn.args[src - FirstArg].type;
    }

    __device__ void remember(unsigned src, unsigned depth) {
        if (count == MaxSubs) { status = Status::Limit; return; }
        subs[count++] = {uint8_t(src), uint8_t(depth)};
    }

    __device__ void substitute(unsigned i) {
        put('S');
        if (i) number(i - 1, 36);
        put('_');
    }

    __device__ void scope(unsigned src, Text name) {
        for (unsigned i = 0; i < count; ++i) {
            Sub s = subs[i];
            if (s.depth != Scope) continue;
            Text prev = s.source == FunctionScope ? fn.name.scope : type(s.source).name.scope;
            if (equal(prev, name)) { substitute(i); return; }
        }
        write(name);
        remember(src, Scope);
    }

    __device__ bool matches(const Type& a, const Type& b, unsigned depth) const {
        if (a.kind != b.kind) return false;
        if (a.kind == Kind::TemplateParam && a.index != b.index) return false;
        for (unsigned i = 0; i < depth; ++i)
            if (a.layers[i] != b.layers[i]) return false;
        return a.kind != Kind::Named ||
               (equal(a.name.id, b.name.id) && equal(a.name.scope, b.name.scope));
    }

    __device__ bool encode(unsigned src) {
        const Type& t = type(src);
        unsigned depth = 0;
        for (unsigned i = 0; i < MaxLayers; ++i) {
            Layer l = t.layers[i];
            if (l == Layer::End) continue;
            if (i != depth || l > Layer::RRef) return false;
            if (i) {
                Layer prev = t.layers[i - 1];
                if (prev == Layer::LRef || prev == Layer::RRef || (cv(prev) && cv(l)))
                    return false;
            }
            ++depth;
        }
        if (src < Result && depth && cv(t.layers[depth - 1])) --depth;
        if (t.kind == Kind::Void) {
            unsigned first = depth && cv(t.layers[0]) ? 1 : 0;
            if (first == depth && src < Result) return false; // bare void parameter
            if (first < depth && t.layers[first] != Layer::Pointer) return false;
        }
        if (t.kind == Kind::Named && !valid(t.name)) return false;
        if (t.kind == Kind::TemplateParam &&
            (src > Result || t.index >= fn.arg_count ||
             fn.args[t.index].kind != ArgKind::Type)) return false;

        // Emit outside-in down to the longest previously seen prefix,
        // then enter new candidates inside-out in ABI traversal order.
        unsigned best = count, start = 0;
        for (unsigned i = 0; i < count; ++i) {
            Sub s = subs[i];
            if (s.source == TemplateName || s.depth == Scope) continue;
            if (s.depth > depth || s.depth < start) continue;
            if (matches(t, type(s.source), s.depth)) {
                best = i;
                start = s.depth + 1;
            }
        }
        unsigned stop = best == count ? 0 : start - 1;
        for (unsigned i = depth; i > stop; --i) {
            switch (t.layers[i - 1]) {
            case Layer::ConstVolatile: put('V'); put('K'); break;
            case Layer::Const: put('K'); break;
            case Layer::Volatile: put('V'); break;
            case Layer::Pointer: put('P'); break;
            case Layer::LRef: put('R'); break;
            case Layer::RRef: put('O'); break;
            default: return false;
            }
        }
        if (best != count) {
            substitute(best);
        } else if (t.kind == Kind::Named) {
            if (t.name.scope.size) {
                put('N');
                scope(src, t.name.scope);
                write(t.name.id);
                put('E');
            } else write(t.name.id);
        } else if (t.kind == Kind::TemplateParam) {
            put('T');
            if (t.index) number(t.index - 1);
            put('_');
        } else {
            start = 1; // unqualified builtins are never substituted
            if (t.kind == Kind::BFloat16) {
                put('u'); write({"__bf16", 6});
            } else if (t.kind >= Kind::Float32 && t.kind <= Kind::Float64x) {
                put('D'); put('F');
                number(t.kind == Kind::Float128 ? 128 :
                       t.kind == Kind::Float32 || t.kind == Kind::Float32x ? 32 : 64);
                put(t.kind == Kind::Float32x || t.kind == Kind::Float64x ? 'x' : '_');
            } else if (t.kind == Kind::Char16 || t.kind == Kind::Char32 || t.kind == Kind::NullPtr) {
                put('D'); put(t.kind == Kind::Char16 ? 's' : t.kind == Kind::Char32 ? 'i' : 'n');
            } else {
                char c = builtin(t.kind);
                if (!c) return false;
                put(c);
            }
        }
        for (unsigned i = start; i <= depth; ++i) remember(src, i);
        return status == Status::Ok;
    }

    __device__ bool run(Dialect dialect) {
        if (fn.linkage > Linkage::C || dialect > Dialect::Clang) return false;
        bool standard = fn.name.scope.data && equal(fn.name.scope, {"std", 3});
        if (standard) {
            if (!identifier(fn.name.id) || fn.arg_count || fn.linkage == Linkage::C) return false;
        } else if (!valid(fn.name)) return false;
        if (fn.linkage == Linkage::C) {
            if (fn.arg_count) return false;
            write(fn.name.id, false);
            return status == Status::Ok;
        }
        if (fn.count > MaxParams || fn.arg_count > MaxArgs) {
            status = Status::Limit;
            return false;
        }
        if ((fn.count && !fn.params) || (fn.arg_count && !fn.args)) return false;
        put('_'); put('Z');
        bool nested = !standard && fn.name.scope.size != 0;
        if (standard) { put('S'); put('t'); }
        if (nested) { put('N'); scope(FunctionScope, fn.name.scope); }
        // GCC omits L on global static function template specializations.
        if (fn.linkage == Linkage::Internal &&
            (nested || !fn.arg_count || dialect == Dialect::Clang)) put('L');
        write(fn.name.id);
        if (fn.arg_count) {
            remember(TemplateName, 0); // template prefix occupies a sequence number
            put('I');
            for (unsigned i = 0; i < fn.arg_count; ++i) {
                const TemplateArg& arg = fn.args[i];
                if (arg.kind == ArgKind::Type) {
                    if (!encode(FirstArg + i)) return false;
                } else {
                    if (arg.kind > ArgKind::Bool || (arg.kind == ArgKind::Bool && arg.value > 1))
                        return false;
                    put('L'); put(arg.kind == ArgKind::UInt ? 'j' : 'b');
                    number(arg.value); put('E');
                }
            }
            put('E');
        }
        if (nested) put('E');
        if (fn.arg_count && !encode(Result)) return false;
        for (unsigned i = 0; i < fn.count; ++i)
            if (!encode(i)) return false;
        if (fn.variadic) put('z');
        else if (!fn.count) put('v');
        return status == Status::Ok;
    }
};
} // namespace detail

// Input spans must remain readable and disjoint from output. Capacity includes
// the terminator. On failure length is zero and any writable output is empty.
__device__ inline Status mangle(const Function& fn, char* out, unsigned capacity,
                                unsigned& length, Dialect dialect = Dialect::GCC) {
    length = 0;
    if (!out) return Status::Invalid;
    if (!capacity) return Status::NoSpace;
    detail::Encoder encoder(fn, out, capacity);
    bool ok = encoder.run(dialect);
    if (ok) length = encoder.used;
    out[length] = 0;
    if (!ok && encoder.status == Status::Ok) return Status::Invalid;
    return encoder.status;
}

} // namespace a64_mangle
