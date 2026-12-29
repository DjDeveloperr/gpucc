#pragma once
#include "common.cuh"

// A small positive grammar for C ABI wrappers. Run after macro expansion and
// lexing, before indexing, so linkage braces never change function depths.
// Replacing linkage tokens with empty declarations preserves source offsets.
// An unrecognized declaration or expression fails the entire translation unit.
namespace gpu_cxx {
enum Role { Alias, Opaque, Function, Definition, Value };
struct Symbol {
    uint32_t name, start, arity;
    Role role;
};
constexpr unsigned max_symbols = 256;

struct Parser {
    TokenStreamSoA& ts;
    Symbol* symbols;
    uint32_t pos = 0, count = 0;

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
        if (kind() == TK_IDENT)
            for (uint32_t i = count; i; --i)
                if (same(symbols[i-1].name, pos)) return &symbols[i-1];
        return nullptr;
    }
    __device__ bool add(Role role) {
        if (kind() != TK_IDENT || count == max_symbols || lookup() ||
            spelling("true") || spelling("false") || spelling("bool") ||
            spelling("operator") || spelling("new") || spelling("delete")) return false;
        symbols[count++] = {pos++, 0, 0, role};
        return true;
    }
    __device__ bool type() {
        take(TK_CONST);
        bool opaque = false;
        if (kind() == TK_IDENT && spelling("bool")) ts.d_kind[pos] = TK_BOOL;
        if (kind() == TK_IDENT) {
            Symbol* sym = lookup();
            if (!sym || (sym->role != Alias && sym->role != Opaque)) return false;
            opaque = sym->role == Opaque;
            ++pos;
        } else if (!take(TK_VOID) && !take(TK_BOOL) && !take(TK_FLOAT_KW) && !take(TK_DOUBLE)) {
            bool sign = take(TK_UNSIGNED) || take(TK_SIGNED);
            if (take(TK_LONG)) { take(TK_LONG); take(TK_INT_KW); }
            else if (take(TK_SHORT)) take(TK_INT_KW);
            else if (!take(TK_CHAR_KW) && !take(TK_INT_KW) && !sign) return false;
        }
        take(TK_CONST);
        if (opaque && kind() != TK_STAR) return false;
        while (take(TK_STAR)) take(TK_CONST);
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
            while (i < len && is_digit_ch(text[i])) ++i;
        }
        for (; i < len; ++i)
            if (text[i] != 'u' && text[i] != 'U' && text[i] != 'l' && text[i] != 'L') return false;
        ++pos;
        return true;
    }

    // Parentheses and calls are bounded independently of the GPU call stack.
    // Only declared functions may be called. No implicit C declarations.
    __device__ bool expression() {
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
                        if (!take(TK_LPAREN)) return false;
                        if (s->arity) {
                            if (depth == 32) return false;
                            remaining[depth++] = int(s->arity);
                            continue;
                        }
                        if (!take(TK_RPAREN)) return false;
                    }
                } else if (!integer()) return false;
                operand = false;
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
        if (!type() || !add(Value)) return false;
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
        if (!type() || kind() != TK_IDENT) return false;
        if (pos + 1 < ts.total_tokens && ts.d_kind[pos+1] != TK_LPAREN) {
            // A single linkage declaration without an initializer declares
            // an external object. Inside a linkage block it defines storage.
            // Namespace-scope const can have internal linkage in C++.
            if ((!single && !block) || ts.d_kind[start] == TK_CONST ||
                ts.d_kind[pos-1] == TK_CONST || ts.d_kind[start] == TK_IDENT || !add(Value)) return false;
            if (take(TK_ASSIGN)) {
                if (!integer()) return false;
            } else if (single) ts.d_kind[start-1] = TK_EXTERN;
            return take(TK_SEMI);
        }
        bool returns_void = pos == start + 1 && ts.d_kind[start] == TK_VOID;
        Symbol* prior = lookup();
        if (prior) {
            if (prior->role != Function) return false;
            ++pos;
        } else if ((!block && !single) || !add(Function)) return false;
        Symbol& fn = prior ? *prior : symbols[count-1];
        uint32_t globals = count;
        // A definition outside the linkage block inherits C linkage only
        // from a matching prior declaration. Parameter names may differ.
        uint32_t prev = fn.start;
        if (prior) {
            for (uint32_t i = start; i < pos; ++i)
                if (!same(prev++, i)) return false;
            if (ts.d_kind[prev++] != TK_LPAREN) return false;
        }
        if (!take(TK_LPAREN)) return false;
        unsigned arity = 0;
        if (kind() != TK_RPAREN) {
            do {
                uint32_t arg = pos;
                if (!type()) return false;
                if (!arity && pos == arg + 1 && ts.d_kind[arg] == TK_VOID && kind() == TK_RPAREN) break;
                if (prior) {
                    if (arity >= fn.arity) return false;
                    for (uint32_t i = arg; i < pos; ++i)
                        if (!same(prev++, i)) return false;
                    if (ts.d_kind[prev] == TK_IDENT) ++prev;
                    if (ts.d_kind[prev++] != (arity+1 < fn.arity ? TK_COMMA : TK_RPAREN)) return false;
                }
                if (kind() == TK_IDENT && !add(Value)) return false;
                ++arity;
            } while (take(TK_COMMA));
        }
        if (!take(TK_RPAREN)) return false;
        if (prior && arity != fn.arity) return false;
        fn.start = start;
        fn.arity = arity;
        if (!take(TK_SEMI)) {
            if (!take(TK_LBRACE)) return false;
            fn.role = Definition;
            bool returned = false;
            while (kind() != TK_RBRACE) {
                if (take(TK_RETURN)) {
                    if (!(returns_void && take(TK_SEMI)) && !expression()) return false;
                    returned = true;
                    break;
                }
                Symbol* s = lookup();
                if (s && (s->role == Function || s->role == Definition)) {
                    if (!expression()) return false;
                } else if (!local()) return false;
            }
            if ((!returns_void && !returned) || !take(TK_RBRACE)) return false;
        }
        count = globals;
        return true;
    }

    __device__ bool lower() {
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
                } else if (!type() || !add(Alias)) return false;
                if (!take(TK_SEMI)) return false;
                continue;
            }
            bool single = take(TK_EXTERN);
            if (single) {
                if (kind() != TK_STR || !spelling("\"C\"")) return false;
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
