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
enum Role : uint8_t { Alias, Opaque, Function, Definition, Value };
struct Scalar {
    Kind kind; // Invalid for pointers, which remain available to C wrappers
    bool is_const;
};
struct Symbol {
    uint32_t name, start, arity;
    uint32_t off, len; // original spelling, even after rewriting token 'name'
    Role role;
    Scalar type;
    bool cxx;
};
constexpr unsigned max_symbols = 256;
constexpr unsigned max_params = a64_mangle::detail::MaxParams;
// _Z + decimal length + identifier + one byte per parameter + NUL.
// One extra slot allows checking a redeclaration even when the table is full.
constexpr unsigned name_bytes = 2 + 3 + a64_mangle::detail::MaxId + max_params + 1;
constexpr unsigned source_tail = (max_symbols + 1) * name_bytes;

struct Parser {
    TokenStreamSoA& ts;
    Symbol* symbols;
    uint32_t pos = 0, count = 0;
    uint32_t next_name = ts.src_size;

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
        symbols[count++] = {pos, 0, 0, ts.d_off[pos], ts.d_len[pos], role, type, false};
        ++pos;
        return true;
    }

    // Capture canonical C++ types before TypeRec collapses long/long long
    // and char/signed char/unsigned char to their machine representations.
    __device__ bool type(Scalar& out) {
        bool prefix = take(TK_CONST);
        bool opaque = false;
        out = {Kind::Invalid, false};
        if (kind() == TK_IDENT && spelling("bool")) ts.d_kind[pos] = TK_BOOL;
        if (kind() == TK_IDENT) {
            Symbol* sym = lookup();
            if (!sym || (sym->role != Alias && sym->role != Opaque)) return false;
            opaque = sym->role == Opaque;
            out = sym->type;
            ++pos;
        } else if (take(TK_VOID)) out.kind = Kind::Void;
        else if (take(TK_BOOL)) out.kind = Kind::Bool;
        else if (take(TK_FLOAT_KW)) out.kind = Kind::Float;
        else if (take(TK_DOUBLE)) out.kind = Kind::Double;
        else {
            bool uns = take(TK_UNSIGNED);
            bool sig = !uns && take(TK_SIGNED);
            if (take(TK_LONG)) {
                if (take(TK_LONG)) out.kind = uns ? Kind::ULongLong : Kind::LongLong;
                else out.kind = uns ? Kind::ULong : Kind::Long;
                take(TK_INT_KW);
            } else if (take(TK_SHORT)) {
                out.kind = uns ? Kind::UShort : Kind::Short;
                take(TK_INT_KW);
            } else if (take(TK_CHAR_KW)) {
                out.kind = uns ? Kind::UChar : sig ? Kind::SChar : Kind::Char;
            } else if (take(TK_INT_KW) || uns || sig) out.kind = uns ? Kind::UInt : Kind::Int;
            else return false;
        }
        bool suffix = take(TK_CONST);
        if (prefix && suffix) return false;
        out.is_const = out.is_const || prefix || suffix;
        if (opaque && kind() != TK_STAR) return false;
        while (take(TK_STAR)) out = {Kind::Invalid, take(TK_CONST)};
        return true;
    }

    __device__ void use_name(uint32_t token, const Symbol& fn) {
        ts.d_off[token] = ts.d_off[fn.name];
        ts.d_len[token] = ts.d_len[fn.name];
        ts.d_val[token] = ts.d_val[fn.name];
    }

    __device__ bool mangle(const Symbol& fn, uint32_t token, const a64_mangle::Type* params) {
        a64_mangle::Function signature{};
        signature.name.id = {ts.d_src + fn.off, fn.len};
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
                    if (!s || s->role != Value) return false;
                    ++pos;
                    if (!take(TK_RPAREN)) return false;
                } else if (k == TK_IDENT && (spelling("true") || spelling("false"))) {
                    ts.d_val[pos] = spelling("true");
                    ts.d_kind[pos++] = TK_INT;
                } else if (k == TK_IDENT) {
                    Symbol* s = lookup();
                    if (!s || s->role == Alias || s->role == Opaque) return false;
                    ++pos;
                    if (s->role == Value) {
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

    __device__ bool declaration(bool single, bool block) {
        uint32_t start = pos;
        Scalar result;
        if (!type(result) || kind() != TK_IDENT) return false;
        if (pos + 1 < ts.total_tokens && ts.d_kind[pos+1] != TK_LPAREN) {
            // A single linkage declaration without an initializer declares
            // an external object. Inside a linkage block it defines storage.
            // Namespace-scope const can have internal linkage in C++.
            if ((!single && !block) || result.kind == Kind::Void || ts.d_kind[start] == TK_CONST ||
                ts.d_kind[pos-1] == TK_CONST || ts.d_kind[start] == TK_IDENT || !add(Value)) return false;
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
            if ((single || block) && prior->cxx) return false;
            ++pos;
        } else if (!add(Function, result)) return false;
        Symbol& fn = prior ? *prior : symbols[count-1];
        if (!prior) fn.cxx = !block && !single;
        if (entry && (!fn.cxx || result.kind != Kind::Int || result.is_const)) return false;
        if (fn.cxx && (result.kind == Kind::Invalid || result.kind != fn.type.kind ||
                       result.is_const != fn.type.is_const)) return false;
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
                    if (t.kind == Kind::Invalid) return false;
                    params[arity].kind = t.kind; // top-level const is discarded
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
                if (s && (s->role == Function || s->role == Definition)) {
                    if (!expression(Discard)) return false;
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
        unsigned blocks = 0;
        while (kind() != TK_EOF) {
            if (take(TK_SEMI)) continue;
            if (kind() == TK_RBRACE && blocks) {
                --blocks;
                ts.d_kind[pos++] = TK_SEMI;
                continue;
            }
            if (take(TK_TYPEDEF)) {
                if (take(TK_STRUCT)) {
                    if (!take(TK_IDENT) || !add(Opaque)) return false;
                } else {
                    Scalar t;
                    if (!type(t) || !add(Alias, t)) return false;
                }
                if (!take(TK_SEMI)) return false;
                continue;
            }
            bool single = take(TK_EXTERN);
            if (single && kind() != TK_STR) {
                // Ordinary extern is a storage specifier, not C linkage.
                if (blocks) return false;
                single = false;
            }
            if (single) {
                if (!spelling("\"C\"")) return false;
                ts.d_kind[pos-1] = TK_SEMI;
                ts.d_kind[pos++] = TK_SEMI;
                if (kind() == TK_LBRACE) {
                    ++blocks;
                    ts.d_kind[pos++] = TK_SEMI;
                    continue;
                }
            }
            if (!declaration(single, blocks != 0)) return false;
        }
        return !blocks && pos + 1 == ts.total_tokens;
    }
};
} // namespace gpu_cxx
