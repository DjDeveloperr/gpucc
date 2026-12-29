#pragma once
#include "common.cuh"
#include "gpu_a64_mangle.cuh"

// A positive grammar for C wrappers and scalar C++ free functions. Run after
// lexing and before indexing so linkage braces never change function depths.
// ABI names live beyond the preprocessed bytes. Keep the original source spans
// for C++ lookup, and redirect just the resolved identifier tokens for the C
// declaration pass, call lookup, relocations and ELF writer.
// An unrecognized declaration or expression fails the entire translation unit.
namespace gpu_cxx {
using a64_mangle::Kind;
enum Role : uint8_t { Alias, Opaque, Record, Function, Definition, Value, ThreadValue, Callback };
struct Scalar {
    Kind kind; // Invalid for a pointer. base keeps the builtin pointee type.
    bool is_const;
    Kind base;
    uint8_t pointers, const_mask;
    bool restricted;

    __device__ bool same_as(const Scalar& other) const {
        return kind == other.kind && is_const == other.is_const && base == other.base &&
               pointers == other.pointers && const_mask == other.const_mask && restricted == other.restricted;
    }

    __device__ bool signature(a64_mangle::Type& t) const {
        // Opaque tags need their fully qualified ABI names. A pointer to
        // such a tag is still legal in a C linkage declaration.
        t.kind = pointers ? base : kind;
        if (t.kind == Kind::Invalid || restricted) return false;
        unsigned depth = 0;
        for (unsigned i = 0; i < pointers; ++i) {
            if (const_mask & (1u << i)) {
                if (depth == a64_mangle::MaxLayers) return false;
                t.layers[depth++] = a64_mangle::Layer::Const;
            }
            if (depth == a64_mangle::MaxLayers) return false;
            t.layers[depth++] = a64_mangle::Layer::Pointer;
        }
        return true; // function parameters discard top-level const
    }
};
struct Symbol {
    uint32_t name, start, arity;
    uint32_t off, len; // original spelling, even after rewriting token 'name'
    Role role;
    Scalar type;
    bool cxx;
    bool nothrow;
    bool internal;
};
constexpr unsigned max_symbols = 256;
constexpr unsigned max_params = a64_mangle::detail::MaxParams;
// _Z[L] + decimal length + identifier + parameter encodings + NUL.
// A parameter has at most MaxLayers qualifiers and a builtin or Sxx_ substitution.
// One extra slot allows checking a redeclaration even when the table is full.
constexpr unsigned name_bytes = 3 + 3 + a64_mangle::detail::MaxId +
                                (a64_mangle::MaxLayers + 4) * max_params + 1;
constexpr unsigned source_tail = (max_symbols + 1) * name_bytes;

struct Parser {
    TokenStreamSoA& ts;
    Symbol* symbols;
    uint32_t pos = 0, count = 0;
    uint32_t next_name = ts.src_size;
    bool short_wchar = false;
    uint32_t wide = 0, narrow = 0;

    __device__ TokKind kind() const {
        return pos < ts.total_tokens ? TokKind(ts.d_kind[pos]) : TK_EOF;
    }
    __device__ bool take(TokKind k) {
        if (kind() != k) return false;
        ++pos;
        return true;
    }
    __device__ bool spelling(const char* text) const {
        return pos < ts.total_tokens &&
               dev_streq_cstr(ts.d_src + ts.d_off[pos], ts.d_len[pos], text);
    }
    __device__ bool same(uint32_t a, uint32_t b) const {
        return ts.d_kind[a] == ts.d_kind[b] &&
               (ts.d_kind[a] != TK_IDENT ||
                dev_streq(ts.d_src + ts.d_off[a], ts.d_len[a],
                          ts.d_src + ts.d_off[b], ts.d_len[b]));
    }
    __device__ Symbol* lookup() {
        if (kind() == TK_IDENT) {
            for (uint32_t i = count; i; --i) {
                Symbol& s = symbols[i-1];
                if (dev_streq(ts.d_src + s.off, s.len, ts.d_src + ts.d_off[pos], ts.d_len[pos]))
                    return &s;
            }
        }
        return nullptr;
    }
    __device__ bool reserved() const {
        // The C lexer leaves these C++17 keywords as identifiers. Reserve
        // the ABI prefix too, so a source name can never alias a lowered one.
        const char* id = ts.d_src + ts.d_off[pos];
        if (ts.d_len[pos] >= 2 && id[0] == '_' && id[1] == 'Z') return true;
        const char* words =
            "alignas alignof and and_eq bitand bitor bool catch char16_t char32_t class "
            "compl constexpr const_cast decltype delete dynamic_cast explicit export false "
            "friend mutable namespace new noexcept not not_eq nullptr operator or or_eq "
            "private protected public reinterpret_cast static_assert static_cast template "
            "this thread_local throw true try typeid typename using virtual wchar_t xor xor_eq";
        while (*words) {
            const char* begin = words;
            while (*words && *words != ' ') ++words;
            if (dev_streq(id, ts.d_len[pos], begin, words - begin)) return true;
            if (*words) ++words;
        }
        return false;
    }
    __device__ bool add(Role role, Scalar type = {}) {
        if (kind() != TK_IDENT || count == max_symbols || lookup() || reserved()) return false;
        symbols[count++] = {pos, 0, 0, ts.d_off[pos], ts.d_len[pos], role, type, false, false, false};
        ++pos;
        return true;
    }

    // Capture canonical C++ types before TypeRec collapses long/long long
    // and char/signed char/unsigned char to their machine representations.
    __device__ bool type(Scalar& out, bool field = false) {
        bool prefix = take(TK_CONST);
        bool opaque = false;
        out = {};
        if (kind() == TK_IDENT && spelling("bool")) ts.d_kind[pos] = TK_BOOL;
        if (kind() == TK_IDENT && (spelling("wchar_t") || spelling("char16_t") || spelling("char32_t"))) {
            out.kind = spelling("wchar_t") ? Kind::WChar : spelling("char16_t") ? Kind::Char16 : Kind::Char32;
            bool half = out.kind == Kind::Char16 || (out.kind == Kind::WChar && short_wchar);
            // Preserve the original spelling for C linkage redeclaration checks.
            ts.d_flags[pos++] = TF_WIDE | (half ? TF_UNSIGNED : 0);
            ++wide;
            if (half) ++narrow;
        } else if (kind() == TK_IDENT) {
            Symbol* sym = lookup();
            if (!sym || (sym->role != Alias && sym->role != Opaque && sym->role != Record)) return false;
            opaque = sym->role == Opaque || (sym->role == Record && !field);
            out = sym->type;
            ++pos;
        } else if (take(TK_VOID)) out.kind = Kind::Void;
        else if (take(TK_BOOL)) out.kind = Kind::Bool;
        else if (take(TK_FLOAT_KW)) out.kind = Kind::Float;
        else if (take(TK_DOUBLE)) out.kind = Kind::Double;
        else {
            bool uns = false, sig = false, has_int = false, short_int = false, character = false;
            unsigned longs = 0;
            for (;;) {
                if (!sig && !uns && take(TK_UNSIGNED)) uns = true;
                else if (!sig && !uns && take(TK_SIGNED)) sig = true;
                else if (!character && !has_int && take(TK_INT_KW)) has_int = true;
                else if (!character && !short_int && longs < 2 && take(TK_LONG)) ++longs;
                else if (!character && !longs && !short_int && take(TK_SHORT)) short_int = true;
                else if (!character && !longs && !short_int && !has_int && take(TK_CHAR_KW)) character = true;
                else break;
            }
            if (character) out.kind = uns ? Kind::UChar : sig ? Kind::SChar : Kind::Char;
            else if (short_int) out.kind = uns ? Kind::UShort : Kind::Short;
            else if (longs == 2) out.kind = uns ? Kind::ULongLong : Kind::LongLong;
            else if (longs == 1) out.kind = uns ? Kind::ULong : Kind::Long;
            else if (uns || sig || has_int) out.kind = uns ? Kind::UInt : Kind::Int;
            else return false;
        }
        bool suffix = take(TK_CONST);
        if (prefix && suffix) return false;
        out.is_const = out.is_const || prefix || suffix;
        if (opaque && kind() != TK_STAR) return false;
        while (take(TK_STAR)) {
            if (out.pointers == 8) return false;
            if (!out.pointers) out.base = out.kind;
            if (out.is_const) out.const_mask |= 1u << out.pointers;
            ++out.pointers;
            out.kind = Kind::Invalid;
            out.is_const = take(TK_CONST);
            if (kind() == TK_RESTRICT && !spelling("restrict")) {
                out.restricted = true;
                ++pos;
            }
        }
        return true;
    }

    // AAPCS64 wchar_t and char32_t are unsigned int. The short-wchar ABI
    // and char16_t need two C specifiers. Expand backwards before indexing
    // so the lexer spans stay valid and all token arrays move together.
    __device__ bool lower_wide_types() {
        if (!wide) return true;
        if (ts.total_tokens > ts.cap_tokens || narrow > ts.cap_tokens - ts.total_tokens) return false;
        uint32_t dst = ts.total_tokens + narrow;
        for (uint32_t src = ts.total_tokens; src;) {
            --src;
            bool mark = ts.d_kind[src] == TK_IDENT && (ts.d_flags[src] & TF_WIDE);
            bool half = mark && (ts.d_flags[src] & TF_UNSIGNED);
            if (mark) {
                if (!wide || (half && !narrow)) return false;
                --wide;
                ts.d_flags[src] = 0;
                ts.d_kind[src] = half ? TK_SHORT : TK_UNSIGNED;
            }
            --dst;
            if (dst != src) {
                ts.d_kind[dst] = ts.d_kind[src];
                ts.d_off[dst] = ts.d_off[src];
                ts.d_len[dst] = ts.d_len[src];
                // The lexer writes values only for names and literals.
                uint8_t k = ts.d_kind[src];
                ts.d_val[dst] = (k == TK_IDENT || k == TK_INT || k == TK_FLOAT || k == TK_CHAR)
                    ? ts.d_val[src] : 0;
                ts.d_flags[dst] = ts.d_flags[src];
            }
            if (half) {
                --narrow;
                --dst;
                ts.d_kind[dst] = TK_UNSIGNED;
                ts.d_off[dst] = ts.d_off[src];
                ts.d_len[dst] = ts.d_len[src];
                ts.d_val[dst] = 0;
                ts.d_flags[dst] = 0;
                ++ts.total_tokens;
            }
        }
        pos = ts.total_tokens - 1;
        return !dst && !wide && !narrow;
    }

    __device__ void use_name(uint32_t token, const Symbol& fn) {
        ts.d_off[token] = ts.d_off[fn.name];
        ts.d_len[token] = ts.d_len[fn.name];
        ts.d_val[token] = ts.d_val[fn.name];
    }

    __device__ bool mangle(const Symbol& fn, uint32_t token, const a64_mangle::Type* params) {
        a64_mangle::Function signature{};
        signature.name.id = {ts.d_src + fn.off, fn.len};
        if (fn.internal) signature.linkage = a64_mangle::Linkage::Internal;
        signature.params = params;
        signature.count = fn.arity;
        if (next_name >= ts.src_cap) return false;
        char* dst = ts.d_src + next_name;
        unsigned len = 0;
        if (a64_mangle::mangle(signature, dst, ts.src_cap - next_name, len) !=
            a64_mangle::Status::Ok) return false;
        if (token != fn.name) {
            // Exactly one signature per source name. Compare bytes, not hashes.
            if (!dev_streq(dst, len, ts.d_src + ts.d_off[fn.name], ts.d_len[fn.name])) return false;
            use_name(token, fn);
        } else {
            ts.d_off[token] = next_name;
            ts.d_len[token] = len;
            ts.d_val[token] = fnv1a_hash(dst, len);
            next_name += len + 1;
        }
        return true;
    }

    // The C lexer consumes identifier characters as part of a pp-number.
    // In particular a C++ user-defined literal must never become a plain int.
    __device__ bool integer() {
        if (kind() != TK_INT) return false;
        const char* text = ts.d_src + ts.d_off[pos];
        uint32_t len = ts.d_len[pos], i = 0;
        if (len > 2 && text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) {
            i = 2;
            while (i < len && is_xdigit_ch(text[i])) ++i;
            if (i == 2) return false;
        } else {
            while (i < len && is_digit_ch(text[i])) {
                if (text[0] == '0' && text[i] > '7') return false;
                ++i;
            }
        }
        bool uns = i < len && (text[i] == 'u' || text[i] == 'U');
        if (uns) ++i;
        if (i < len && (text[i] == 'l' || text[i] == 'L')) {
            ++i;
            if (i < len && text[i] == text[i-1]) ++i;
        }
        if (!uns && i < len && (text[i] == 'u' || text[i] == 'U')) ++i;
        if (i != len) return false;
        ++pos;
        return true;
    }

    // A pp-number containing 'e' can also be a user-defined literal. Validate
    // the entire decimal float spelling before accepting the lexer's value.
    __device__ bool floating() {
        if (kind() != TK_FLOAT) return false;
        const char* text = ts.d_src + ts.d_off[pos];
        uint32_t len = ts.d_len[pos], i = 0;
        while (i < len && is_digit_ch(text[i])) ++i;
        bool point = i < len && text[i] == '.';
        if (point) {
            ++i;
            while (i < len && is_digit_ch(text[i])) ++i;
        }
        if (i < len && (text[i] == 'e' || text[i] == 'E')) {
            ++i;
            if (i < len && (text[i] == '+' || text[i] == '-')) ++i;
            if (i == len || !is_digit_ch(text[i])) return false;
            while (i < len && is_digit_ch(text[i])) ++i;
        } else if (!point) return false;
        if (i < len && (text[i] == 'f' || text[i] == 'F')) ++i;
        if (i != len) return false;
        ++pos;
        return true;
    }

    // Parentheses and calls are bounded independently of the GPU call stack.
    // Only declared functions may be called. No implicit C declarations.
    enum Use { NeedValue, Discard, ReturnVoid };
    __device__ bool expression(Use use = NeedValue) {
        const uint32_t start = pos;
        bool void_call = false;
        int remaining[32];
        unsigned depth = 0;
        bool operand = true;
        for (;;) {
            TokKind k = kind();
            if (operand) {
                if (k == TK_PLUS || k == TK_MINUS || k == TK_STAR || k == TK_AMP ||
                    k == TK_BANG || k == TK_TILDE) { ++pos; continue; }
                if (take(TK_LPAREN)) {
                    if (depth == 32) return false;
                    remaining[depth++] = -1;
                    continue;
                }
                if (take(TK_SIZEOF)) {
                    if (!take(TK_LPAREN)) return false;
                    Symbol* s = lookup();
                    if (s && (s->role == Value || s->role == ThreadValue || s->role == Record)) ++pos;
                    else {
                        Scalar measured;
                        if (!type(measured) || measured.kind == Kind::Void) return false;
                    }
                    if (!take(TK_RPAREN)) return false;
                } else if (k == TK_IDENT && (spelling("true") || spelling("false"))) {
                    ts.d_val[pos] = spelling("true");
                    ts.d_kind[pos++] = TK_INT;
                } else if (k == TK_IDENT) {
                    Symbol* s = lookup();
                    if (!s || s->role == Alias || s->role == Opaque || s->role == Record) return false;
                    ++pos;
                    if (s->role == Value || s->role == ThreadValue) {
                        if (take(TK_LBRACK) && (!integer() || !take(TK_RBRACK))) return false;
                    } else {
                        const uint32_t callee = pos - 1;
                        if (dev_streq_cstr(ts.d_src + s->off, s->len, "main")) return false;
                        if (s->type.kind == Kind::Void) {
                            if (use == NeedValue || callee != start) return false;
                            void_call = true;
                        }
                        if (!take(TK_LPAREN)) return false;
                        if (s->cxx) use_name(callee, *s);
                        if (s->arity) {
                            if (depth == 32) return false;
                            remaining[depth++] = int(s->arity);
                            continue;
                        }
                        if (!take(TK_RPAREN)) return false;
                    }
                } else if (!integer() && !floating()) return false;
                operand = false;
            } else if (!depth && (void_call || use == ReturnVoid)) {
                return void_call && take(TK_SEMI);
            } else if (depth && take(TK_RPAREN)) {
                if (remaining[--depth] > 1) return false;
            } else if (depth && take(TK_COMMA)) {
                if (--remaining[depth-1] < 1) return false;
                operand = true;
            } else if (k == TK_AMP || k == TK_STAR || k == TK_PLUS || k == TK_MINUS ||
                       (k >= TK_SLASH && k <= TK_LOR)) {
                ++pos;
                operand = true;
            } else return depth == 0 && take(TK_SEMI);
        }
    }

    // Generated wrappers often pass a constant word table and a short array
    // of input pointers to another C function. Dynamic statics need guards.
    __device__ bool local() {
        bool storage = take(TK_STATIC);
        if (storage && kind() != TK_CONST) return false;
        Scalar t;
        if (!type(t) || t.kind == Kind::Void || !add(Value, t)) return false;
        if (!storage && take(TK_ASSIGN)) return expression();
        if (!take(TK_LBRACK) || !integer()) return false;
        uint64_t size = ts.d_val[pos-1];
        if (!size || !take(TK_RBRACK) || !take(TK_ASSIGN) || !take(TK_LBRACE)) return false;
        while (kind() != TK_RBRACE) {
            if (!size) return false;
            --size;
            if (!integer()) {
                Symbol* s = lookup();
                if (storage || !s || s->role != Value) return false;
                ++pos;
            }
            if (!take(TK_COMMA)) break;
        }
        return take(TK_RBRACE) && take(TK_SEMI);
    }

    // C-compatible header records, including the unnamed max_align_t and
    // nested unions in libc typedefs. Leave the fields and layout to the
    // declaration pass. Do not admit constructors or by-value record ABI.
    __device__ bool record_typedef() {
        if (kind() == TK_IDENT) {
            if (reserved()) return false;
            ++pos;
            if (kind() != TK_LBRACE) return add(Opaque);
        }
        if (!take(TK_LBRACE)) return false;
        uint32_t bases[8];
        unsigned depth = 1;
        bases[0] = count;
        for (;;) {
            const uint32_t field_start = pos;
            if (take(TK_RBRACE)) {
                if (count == bases[depth-1]) return false;
                count = bases[--depth];
                if (!depth) return add(Record);
            } else if (take(TK_STRUCT) || take(TK_UNION)) {
                if (depth == 8 || !take(TK_LBRACE)) return false;
                bases[depth++] = count;
                continue;
            } else if (kind() == TK_LONG && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_DOUBLE) {
                pos += 2; // layout only, no long double expressions
            } else {
                Scalar t;
                if (!type(t, true) || t.kind == Kind::Void) return false;
            }
            const uint32_t field_end = pos;
            if (!add(Value)) return false;
            if (take(TK_ATTRIBUTE)) {
                // GCC's max_align_t repeats each field type in its natural
                // alignment attribute. Require the exact type and preserve
                // the expression for the declaration pass.
                if (ts.d_kind[field_start] == TK_RBRACE || !take(TK_LPAREN) || !take(TK_LPAREN) ||
                    !spelling("__aligned__") || !take(TK_IDENT) || !take(TK_LPAREN) ||
                    !take(TK_ALIGNOF) || !take(TK_LPAREN)) return false;
                for (uint32_t i = field_start; i < field_end; ++i) {
                    if (kind() == TK_EOF || !same(i, pos) ||
                        (kind() == TK_IDENT && (ts.d_flags[i] & TF_WIDE))) return false;
                    ++pos;
                }
                for (unsigned i = 0; i < 4; ++i)
                    if (!take(TK_RPAREN)) return false;
            }
            if (take(TK_LBRACK) && (!integer() || !ts.d_val[pos-1] ||
                ts.d_val[pos-1] > 65535 || !take(TK_RBRACK))) return false;
            if (!take(TK_SEMI)) return false;
        }
    }

    // Only definitions with static initialization. Imported C++ thread
    // locals can require initialization wrappers, even for scalar types.
    __device__ bool thread_definition() {
        ts.d_kind[pos++] = TK_THREAD;
        Scalar result;
        if (!type(result)) return false;
        if (take(TK_LPAREN)) {
            if (!take(TK_STAR) || !add(Callback, result) || !take(TK_RPAREN) || !take(TK_LPAREN)) return false;
            Symbol& fn = symbols[count-1];
            if (kind() != TK_RPAREN) {
                do {
                    Scalar param;
                    if (!type(param) || param.kind == Kind::Void || fn.arity == max_params) return false;
                    ++fn.arity;
                } while (take(TK_COMMA));
            }
            return take(TK_RPAREN) && take(TK_SEMI);
        }
        if (result.kind == Kind::Void || result.is_const || !add(ThreadValue, result)) return false;
        if (take(TK_ASSIGN)) {
            if (result.kind == Kind::Float || result.kind == Kind::Double || !integer() ||
                (result.kind == Kind::Invalid && ts.d_val[pos-1]) ||
                (result.kind == Kind::Bool && ts.d_val[pos-1] > 1)) return false;
        }
        return take(TK_SEMI);
    }

    // Header prototypes use nonthrowing declarations with GNU access
    // contracts. They do not change the call ABI. Keep the attributes in
    // the token stream and reject unknown names, arguments and definitions.
    __device__ bool prototype_suffix(Symbol& fn, bool prior) {
        const uint32_t start = pos;
        bool nothrow = kind() == TK_IDENT && spelling("noexcept");
        if (prior && nothrow != fn.nothrow) return false;
        fn.nothrow = nothrow;
        if (nothrow) {
            ++pos;
            if (take(TK_LPAREN)) {
                if (kind() != TK_IDENT || !spelling("true")) return false;
                ++pos;
                if (!take(TK_RPAREN)) return false;
            }
            for (uint32_t i = start; i < pos; ++i) ts.d_kind[i] = TK_EXTENSION;
        }
        while (take(TK_ATTRIBUTE)) {
            if (!take(TK_LPAREN) || !take(TK_LPAREN)) return false;
            if (spelling("__pure__") || spelling("__const__")) ++pos;
            else {
                bool access = spelling("__access__");
                if (!access && !spelling("__nonnull__")) return false;
                ++pos;
                if (!take(TK_LPAREN)) return false;
                if (access) {
                    if (!spelling("__write_only__") && !spelling("__read_only__") &&
                        !spelling("__read_write__")) return false;
                    ++pos;
                    if (!take(TK_COMMA)) return false;
                }
                unsigned n = 0;
                do {
                    if (!integer() || !ts.d_val[pos-1] || ts.d_val[pos-1] > fn.arity) return false;
                    ++n;
                } while (take(TK_COMMA));
                if ((access && n > 2) || !take(TK_RPAREN)) return false;
            }
            if (!take(TK_RPAREN) || !take(TK_RPAREN)) return false;
        }
        return start == pos || kind() == TK_SEMI;
    }

    enum Linkage { Inherit, C, Cxx };
    __device__ bool declaration(bool single, Linkage linkage, bool external, bool internal) {
        uint32_t start = pos;
        Scalar result;
        if (!type(result) || kind() != TK_IDENT) return false;
        if (pos + 1 < ts.total_tokens && ts.d_kind[pos+1] != TK_LPAREN) {
            // A single linkage declaration without an initializer declares
            // an external object. Inside a linkage block it defines storage.
            // Namespace-scope const can have internal linkage in C++.
            if (internal || (!single && linkage != C && !external) || result.kind == Kind::Void ||
                result.is_const || !add(Value, result)) return false;
            if (take(TK_ASSIGN)) {
                if (!integer()) return false;
            } else if (single) ts.d_kind[start-1] = TK_EXTERN;
            return take(TK_SEMI);
        }
        const bool returns_void = result.kind == Kind::Void;
        const bool entry = spelling("main");
        const uint32_t name = pos;
        Symbol* prior = lookup();
        if (prior) {
            if (prior->role != Function && prior->role != Definition) return false;
            if (linkage != Inherit && (linkage == Cxx) != prior->cxx) return false;
            if (internal && !prior->internal) return false;
            ++pos;
        } else if (!add(Function, result)) return false;
        Symbol& fn = prior ? *prior : symbols[count-1];
        if (!prior) {
            fn.cxx = linkage != C;
            fn.internal = internal;
        }
        if (entry && (!fn.cxx || fn.internal || result.kind != Kind::Int || result.is_const)) return false;
        if (fn.cxx && (!result.same_as(fn.type) || result.restricted ||
                       (result.pointers && result.base == Kind::Invalid))) return false;
        uint32_t globals = count;
        // C wrappers may have pointer types. Keep exact token matching for
        // those signatures, including C linkage inherited by a definition.
        uint32_t prev = fn.start;
        if (prior && !fn.cxx) {
            for (uint32_t i = start; i < pos; ++i)
                if (!same(prev++, i)) return false;
            if (ts.d_kind[prev++] != TK_LPAREN) return false;
        }
        if (!take(TK_LPAREN)) return false;
        a64_mangle::Type params[max_params];
        unsigned arity = 0;
        if (kind() != TK_RPAREN) {
            do {
                uint32_t arg = pos;
                Scalar t;
                if (!type(t)) return false;
                if (!arity && pos == arg + 1 && ts.d_kind[arg] == TK_VOID && kind() == TK_RPAREN) break;
                if (arity == max_params || t.kind == Kind::Void) return false;
                if (fn.cxx) {
                    if (!t.signature(params[arity])) return false;
                } else if (prior) {
                    if (arity >= fn.arity) return false;
                    for (uint32_t i = arg; i < pos; ++i)
                        if (!same(prev++, i)) return false;
                    if (ts.d_kind[prev] == TK_IDENT) ++prev;
                    if (ts.d_kind[prev++] != (arity+1 < fn.arity ? TK_COMMA : TK_RPAREN)) return false;
                }
                if (kind() == TK_IDENT && !add(Value, t)) return false;
                ++arity;
            } while (take(TK_COMMA));
        }
        if (!take(TK_RPAREN) || (prior && arity != fn.arity) || (entry && arity)) return false;
        fn.start = start;
        fn.arity = arity;
        if (fn.cxx && !entry && !mangle(fn, name, params)) return false;
        if (!prototype_suffix(fn, prior != nullptr)) return false;
        if (!take(TK_SEMI)) {
            if (fn.role == Definition || !take(TK_LBRACE)) return false;
            fn.role = Definition;
            bool returned = false;
            while (kind() != TK_RBRACE) {
                if (take(TK_RETURN)) {
                    if (returns_void) {
                        if (!take(TK_SEMI) && !expression(ReturnVoid)) return false;
                    } else if (!expression()) return false;
                    returned = true;
                    break;
                }
                Symbol* s = lookup();
                if (s && (s->role == Function || s->role == Definition || s->role == Callback)) {
                    if (!expression(Discard)) return false;
                } else if (s && s->role == ThreadValue) {
                    ++pos;
                    if (!take(TK_ASSIGN) || !expression()) return false;
                } else if (!local()) return false;
            }
            if ((!returns_void && !returned) || !take(TK_RBRACE)) return false;
        }
        count = globals;
        return true;
    }

    __device__ bool lower() {
        // The top two bits of backend name offsets identify PCH/synthetic strings.
        if (ts.src_size > 0x40000000u - source_tail) return false;
        Linkage scopes[32];
        unsigned blocks = 0;
        while (kind() != TK_EOF) {
            if (take(TK_SEMI)) continue;
            if (kind() == TK_RBRACE && blocks) {
                --blocks;
                ts.d_kind[pos++] = TK_SEMI;
                continue;
            }
            if ((kind() == TK_STRUCT || kind() == TK_UNION) && pos + 2 < ts.total_tokens &&
                ts.d_kind[pos+1] == TK_IDENT && ts.d_kind[pos+2] == TK_SEMI) {
                ++pos;
                if (reserved()) return false;
                pos += 2; // preserve the forward declaration for the C tag table
                continue;
            }
            if (take(TK_TYPEDEF)) {
                if (take(TK_STRUCT) || take(TK_UNION)) {
                    if (!record_typedef()) return false;
                } else if (take(TK_BUILTIN_VA_LIST)) {
                    if (!add(Opaque)) return false;
                } else {
                    Scalar t;
                    if (!type(t)) return false;
                    Symbol* prior = lookup();
                    if (prior) {
                        if (prior->role != Alias || t.kind == Kind::Invalid ||
                            prior->type.kind != t.kind || prior->type.is_const != t.is_const) return false;
                        ++pos;
                    } else if (!add(Alias, t)) return false;
                }
                if (!take(TK_SEMI)) return false;
                continue;
            }
            if (kind() == TK_IDENT && spelling("thread_local")) {
                if (!thread_definition()) return false;
                continue;
            }
            bool external = take(TK_EXTERN);
            bool single = external && kind() == TK_STR;
            Linkage linkage = blocks ? scopes[blocks-1] : Inherit;
            if (single) {
                if (spelling("\"C\"")) linkage = C;
                else if (spelling("\"C++\"")) linkage = Cxx;
                else return false;
                ts.d_kind[pos-1] = TK_SEMI;
                ts.d_kind[pos++] = TK_SEMI;
                if (kind() == TK_LBRACE) {
                    if (blocks == 32) return false;
                    scopes[blocks++] = linkage;
                    ts.d_kind[pos++] = TK_SEMI;
                    continue;
                }
            }
            bool internal = !external && linkage != C && take(TK_STATIC);
            if (!declaration(single, linkage, external && !single, internal)) return false;
        }
        return !blocks && pos + 1 == ts.total_tokens && lower_wide_types();
    }
};
} // namespace gpu_cxx
