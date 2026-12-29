#pragma once
#include "common.cuh"

// A whole-unit recognizer between the parallel lexer and structural indexer.
// No macro expansion, implicit declarations, or pass-through Rust tokens.
namespace gpu_rust {
constexpr unsigned max_functions = 32, max_params = 8, max_depth = 8, max_expr = 64;
enum Scalar { Invalid, I32, U32, I64, U64 };

struct Parser {
    TokenStreamSoA& ts;
    unsigned pos = 0, out = 0;
    unsigned functions[max_functions]{}, params[max_params]{};
    unsigned nfunc = 0, nargs = 0;
    Scalar type = Invalid;

    __device__ TokKind kind() const {
        return pos < ts.total_tokens ? TokKind(ts.d_kind[pos]) : TK_EOF;
    }
    __device__ bool take(TokKind k) {
        if (kind() != k) return false;
        ++pos;
        return true;
    }
    __device__ bool spelling(const char* s) const {
        return pos < ts.total_tokens && dev_streq_cstr(ts.d_src + ts.d_off[pos], ts.d_len[pos], s);
    }
    __device__ bool word(const char* s) {
        if (!spelling(s)) return false;
        ++pos;
        return true;
    }
    __device__ bool separated() const {
        return pos < ts.total_tokens && ts.d_off[pos] > ts.d_off[pos-1] + ts.d_len[pos-1];
    }

    // C lexing discards comments and stray bytes. Account for every gap so
    // neither unknown punctuation nor a skipped attribute can disappear.
    __device__ bool coverage() {
        unsigned end = 0;
        for (pos = 0; pos < ts.total_tokens; ++pos) {
            unsigned off = ts.d_off[pos], len = ts.d_len[pos];
            if (off < end || off >= ts.src_size || !len || len > ts.src_size-off) return false;
            while (end < off) {
                const char* s = ts.d_src + end;
                if (is_space_ch(*s)) { ++end; continue; }
                if (off-end < 2 || s[0] != '/' || s[1] != '/' ||
                    (off-end > 2 && (s[2] == '/' || s[2] == '!'))) return false;
                end += 2;
                while (end < off && ts.d_src[end] != '\n') {
                    unsigned char c = ts.d_src[end++];
                    if (!c || c >= 128) return false;
                }
            }
            end = off + len;
            if (kind() == TK_EOF)
                return pos+1 == ts.total_tokens && end == ts.src_size && len == 1 && !ts.d_src[off];
        }
        return false;
    }

    __device__ bool name() const {
        if (kind() != TK_IDENT || ts.d_len[pos] > 63) return false;
        const char* s = ts.d_src + ts.d_off[pos];
        unsigned len = ts.d_len[pos];
        if (len > 1 && s[0] == '_' && s[1] == '_') return false; // backend builtins
        for (unsigned i = 0; i < len; ++i) if (s[i] == '$') return false;
        // Also exclude reserved words which the C lexer treats as identifiers.
        const char* p = "_ as async await become box crate dyn false final fn gen impl in let loop "
                        "macro match mod move mut override priv pub ref self Self super trait true "
                        "try type union unsafe unsized use virtual where yield abstract";
        while (*p) {
            const char* start = p;
            while (*p && *p != ' ') ++p;
            if (dev_streq(s, len, start, unsigned(p-start))) return false;
            if (*p) ++p;
        }
        return true;
    }
    __device__ bool contains(const unsigned* names, unsigned n) const {
        for (unsigned i = 0; i < n; ++i) {
            unsigned j = names[i];
            if (dev_streq(ts.d_src + ts.d_off[pos], ts.d_len[pos],
                          ts.d_src + ts.d_off[j], ts.d_len[j])) return true;
        }
        return false;
    }
    __device__ Scalar scalar() {
        if (word("i32")) return I32;
        if (word("u32")) return U32;
        if (word("i64")) return I64;
        if (word("u64")) return U64;
        return Invalid;
    }
    __device__ bool wide() const { return type == I64 || type == U64; }
    __device__ bool signed_type() const { return type == I32 || type == I64; }

    // Compact into the consumed prefix. The attribute and ABI qualifiers
    // alone pay for all synthetic tokens. Keep source offsets in order.
    __device__ void emit(TokKind k, unsigned at) {
        ts.d_kind[out] = k;
        ts.d_off[out] = ts.d_off[at];
        ts.d_len[out] = ts.d_len[at];
        ts.d_val[out] = (k == TK_IDENT || k == TK_INT) ? ts.d_val[at] : 0;
        ts.d_flags[out++] = k == TK_INT ? TF_UNSIGNED | (wide() ? TF_LONG : 0) : 0;
    }
    __device__ void emit_type(unsigned at) {
        // All supported operations are modulo 2^N, including on signed
        // inputs. Unsigned LP64 tokens preserve the AAPCS64 register bits.
        emit(TK_UNSIGNED, at);
        emit(wide() ? TK_LONG : TK_INT_KW, at);
    }
    __device__ bool literal(bool negative) {
        const char* s = ts.d_src + ts.d_off[pos];
        unsigned len = ts.d_len[pos];
        bool hex = len > 2 && s[0] == '0' && s[1] == 'x';
        unsigned base = hex ? 16 : 10, first = hex ? 2 : 0, i = first;
        uint64_t limit = wide() ? UINT64_MAX : UINT32_MAX;
        if (signed_type()) limit = (limit >> 1) + negative;
        uint64_t value = 0;
        while (i < len && (hex ? is_xdigit_ch(s[i]) : is_digit_ch(s[i]))) {
            unsigned c = s[i++], digit = c <= '9' ? c-'0' : (c|32u)-'a'+10;
            if (value > (limit-digit)/base) return false;
            value = value*base + digit;
        }
        if (i == first) return false;
        if (i < len && !dev_streq_cstr(s+i, len-i, type == I32 ? "i32" : type == U32 ? "u32" :
                                                     type == I64 ? "i64" : "u64")) return false;
        ts.d_val[pos] = value; // Rust leading zeroes are decimal.
        return true;
    }

    // For this operator set Rust and C have the same binary precedence.
    // Rust integer ! is a complement. Unary minus requires a signed scalar.
    __device__ bool expression() {
        unsigned start = pos, depth = 0;
        bool operand = true;
        while (kind() != TK_RBRACE && kind() != TK_SEMI) {
            if (pos-start >= max_expr) return false;
            TokKind k = kind();
            if (operand) {
                if (k == TK_LPAREN) {
                    if (++depth > max_depth) return false;
                } else {
                    bool negative = k == TK_MINUS;
                    if (negative && !signed_type()) return false;
                    if (negative || k == TK_BANG) {
                        emit(negative ? TK_MINUS : TK_TILDE, pos++);
                        if (pos-start >= max_expr) return false;
                        k = kind();
                    }
                    if (k == TK_INT) {
                        if (!literal(negative)) return false;
                    } else if (k != TK_IDENT || !contains(params, nargs)) return false;
                    operand = false;
                }
            } else if (k == TK_RPAREN && depth) {
                --depth;
            } else if (k == TK_PLUS || k == TK_MINUS || k == TK_STAR ||
                       k == TK_AMP || k == TK_PIPE || k == TK_CARET) {
                operand = true;
            } else return false;
            emit(k, pos++);
        }
        return !operand && !depth;
    }

    __device__ bool function() {
        unsigned start = pos;
        if (nfunc == max_functions || !take(TK_HASH) || !take(TK_LBRACK)) return false;
        bool wrapped = word("unsafe");
        if ((wrapped && !take(TK_LPAREN)) || !word("no_mangle") ||
            (wrapped && !take(TK_RPAREN)) || !take(TK_RBRACK) ||
            !word("pub") || !word("extern") || !separated() || !word("\"C\"") ||
            !separated() || !word("fn") || !name() || contains(functions, nfunc)) return false;
        unsigned fn = pos++;
        if (!take(TK_LPAREN)) return false;
        nargs = 0;
        type = Invalid;
        while (kind() != TK_RPAREN) {
            if (nargs == max_params || !name() || contains(params, nargs)) return false;
            params[nargs++] = pos++;
            if (!take(TK_COLON)) return false;
            Scalar arg = scalar();
            if (!arg || (type && type != arg)) return false;
            type = arg;
            if (!take(TK_COMMA)) break;
        }
        unsigned close = pos;
        if (!take(TK_RPAREN) || !take(TK_ARROW)) return false;
        Scalar result = scalar();
        if (!result || (type && type != result) || !take(TK_LBRACE)) return false;
        type = result;

        emit_type(start);
        functions[nfunc++] = out;
        emit(TK_IDENT, fn);
        emit(TK_LPAREN, fn+1);
        if (!nargs) emit(TK_VOID, close);
        for (unsigned i = 0; i < nargs; ++i) {
            unsigned arg = params[i];
            if (i) emit(TK_COMMA, arg-1);
            emit_type(arg);
            params[i] = out;
            emit(TK_IDENT, arg);
        }
        emit(TK_RPAREN, close);
        emit(TK_LBRACE, pos-1);
        emit(TK_RETURN, pos);
        bool explicit_return = word("return");
        if (!expression() || (explicit_return && !take(TK_SEMI)) || !take(TK_RBRACE)) return false;
        emit(TK_SEMI, pos-1);
        emit(TK_RBRACE, pos-1);
        return true;
    }

    __device__ bool lower() {
        if (!coverage()) return false;
        pos = 0;
        if (!take(TK_HASH) || !take(TK_BANG) || !take(TK_LBRACK) ||
            !word("no_std") || !take(TK_RBRACK)) return false;
        while (kind() != TK_EOF) if (!function()) return false;
        if (!nfunc) return false;
        emit(TK_EOF, pos);
        return true;
    }
};

static __global__ void k_lower(TokenStreamSoA ts, TuDesc* tu) {
    Parser parser{ts};
    tu->pp_off = 0;
    tu->pp_len = ts.src_size;
    if (parser.lower()) {
        tu->tok_count = parser.out;
        return;
    }
    tu->error_code = -1;
    unsigned off = parser.pos < ts.total_tokens ? ts.d_off[parser.pos] : ts.src_size;
    tu->error_line = 1;
    for (unsigned i = 0; i < off && i < ts.src_size; ++i)
        if (ts.d_src[i] == '\n') ++tu->error_line;
}

} // namespace gpu_rust
