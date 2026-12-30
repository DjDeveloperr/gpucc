#pragma once
#include "gpu_lexer.cuh"
#include "rust_cfg.hpp"

// A whole-unit recognizer between the parallel lexer and structural indexer.
// No macro expansion, implicit declarations, or pass-through Rust tokens.
namespace gpu_rust {
constexpr unsigned max_functions = 32, max_params = 8, max_depth = 8, max_expr = 64;
constexpr unsigned max_aliases = 32, max_constants = 64, max_locals = 16, max_helpers = 16;
enum Scalar : uint8_t { Invalid, I32, U32, I64, U64, ISize, USize, Never };
constexpr int missing_core = -2;
constexpr int checked_arithmetic = -3;

struct Parser {
    TokenStreamSoA& ts;
    const uint32_t* cfg;
    uint64_t core = 0;
    int error = -1;
    unsigned pos = 0, out = 0;
    // In-place lowering retains the exported identifier token. The original
    // Rust name can be different, so keep its immutable span as well.
    enum Abi : uint8_t { CAbi, Tracked, TrackedConst };
    struct Function { unsigned off, len, symbol, arity; Scalar result; bool noinline, str_param; Abi abi; };
    unsigned attributed = 0;
    Function functions[max_functions]{};
    unsigned params[max_params]{};
    unsigned nfunc = 0, nargs = 0;
    Scalar type = Invalid;
    bool str_param = false;

    // Each scalar expression equates the types of its local operands. An
    // annotation, parameter, constant, literal suffix or return fixes that
    // group to the function's type, including through later uses.
    static_assert(max_locals < 32, "local references must fit the bit mask");
    struct Constraint { unsigned refs; bool fixed; };
    unsigned locals[max_locals]{}, nlocal = 0;

    // In-place emission overwrites the alias tokens before later signatures
    // are parsed. Retain spans in the immutable source instead of token IDs.
    struct Alias { unsigned off, len; Scalar target; };
    Alias aliases[max_aliases]{};
    unsigned nalias = 0;

    // Keep the initializer token index only until resolution. The name
    // and value must survive in-place compaction of the declarations.
    struct Constant { unsigned off, len; Scalar type; unsigned init; uint64_t value; };
    Constant constants[max_constants]{};
    unsigned nconst = 0;

    // Private helpers can only be called by const initializers. Resolve
    // every call before compaction invalidates parameter and body tokens.
    struct Helper {
        unsigned off, len, body, count;
        unsigned names[max_params];
        Scalar args[max_params], result;
        bool called;
    };
    Helper helpers[max_helpers]{};
    unsigned nhelper = 0;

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
                if (off-end < 2 || s[0] != '/' || s[1] != '/') return false;
                bool inner = off-end > 2 && s[2] == '!';
                bool outer = off-end > 2 && s[2] == '/' && (off-end == 3 || s[3] != '/');
                if (inner && pos) return false;
                if (outer) {
                    // A line doc attaches to an item, including between
                    // attributes. Do not discard docs in signatures or bodies.
                    if (!pos || !(kind() == TK_HASH || spelling("pub") ||
                                  spelling("type") || spelling("const"))) return false;
                    TokKind prev = TokKind(ts.d_kind[pos-1]);
                    if (prev != TK_RBRACK && prev != TK_RBRACE && prev != TK_SEMI) return false;
                }
                end += 2;
                while (end < off && ts.d_src[end] != '\n') {
                    unsigned char c = ts.d_src[end++];
                    if (!c || c >= 128) return false;
                    if ((inner || outer) && c == '\r' && (end == off || ts.d_src[end] != '\n')) return false;
                }
            }
            end = off + len;
            if (kind() == TK_EOF)
                return pos+1 == ts.total_tokens && end == ts.src_size && len == 1 && !ts.d_src[off];
        }
        return false;
    }

    __device__ bool name(bool type_name = false, bool link_name = false) const {
        if (kind() != TK_IDENT || ts.d_len[pos] > 63) return false;
        const char* s = ts.d_src + ts.d_off[pos];
        unsigned len = ts.d_len[pos];
        if (!type_name && len > 1 && s[0] == '_' && s[1] == '_') return false; // backend builtins
        for (unsigned i = 0; i < len; ++i) if (s[i] == '$') return false;
        // Also exclude reserved words which the C lexer treats as identifiers.
        // gen became reserved in 2024. The contents of an export_name
        // string are not Rust identifiers. Preserve the legacy default.
        if (spelling("gen") && (!ts.rust_options.edition ||
            (!link_name && ts.rust_options.edition>=2024))) return false;
        const char* p = "_ as async await become box crate dyn false final fn impl in let loop "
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
    __device__ unsigned find_name(const unsigned* names, unsigned n) const {
        for (unsigned i = 0; i < n; ++i) {
            unsigned j = names[i];
            if (dev_streq(ts.d_src + ts.d_off[pos], ts.d_len[pos],
                          ts.d_src + ts.d_off[j], ts.d_len[j])) return i;
        }
        return n;
    }
    __device__ bool contains(const unsigned* names, unsigned n) const {
        return find_name(names, n) != n;
    }
    __device__ Scalar primitive(const char* s, unsigned len) const {
        if (dev_streq_cstr(s, len, "i32")) return I32;
        if (dev_streq_cstr(s, len, "u32")) return U32;
        if (dev_streq_cstr(s, len, "i64")) return I64;
        if (dev_streq_cstr(s, len, "u64")) return U64;
        if (dev_streq_cstr(s, len, "isize")) return ISize;
        if (dev_streq_cstr(s, len, "usize")) return USize;
        return Invalid;
    }
    __device__ Scalar lookup_scalar() const {
        if (kind() != TK_IDENT) return Invalid;
        const char* s = ts.d_src + ts.d_off[pos];
        unsigned len = ts.d_len[pos];
        if (Scalar result = primitive(s, len)) return result;
        for (unsigned i = 0; i < nalias; ++i) {
            const Alias& a = aliases[i];
            if (dev_streq(s, len, ts.d_src + a.off, a.len)) return a.target;
        }
        return Invalid;
    }
    __device__ Scalar scalar() {
        Scalar result = lookup_scalar();
        if (result) ++pos;
        return result;
    }
    __device__ bool type_alias() {
        if (!word("type") || nalias == max_aliases || !name(true) || lookup_scalar()) return false;
        unsigned id = pos++;
        if (!take(TK_ASSIGN)) return false;
        // Resolve against earlier aliases only. A cycle or an unresolved
        // target fails here even if the alias is never used.
        Scalar target = scalar();
        if (!target || !take(TK_SEMI)) return false;
        aliases[nalias++] = {ts.d_off[id], ts.d_len[id], target};
        return true;
    }

    // The AArch64 Linux ABI uses 64-bit pointers. Rust still distinguishes
    // pointer-sized integers from i64/u64 in signatures and literal suffixes.
    __device__ bool wide() const {
        return type == I64 || type == U64 || type == ISize || type == USize;
    }
    __device__ bool signed_type() const { return type == I32 || type == I64 || type == ISize; }

    // Compact into the consumed prefix. Keep source offsets in order.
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
    __device__ bool in_range(uint64_t value, bool negative) const {
        uint64_t limit = wide() ? UINT64_MAX : UINT32_MAX;
        if (signed_type()) limit = (limit >> 1) + negative;
        return value <= limit;
    }
    __device__ bool literal(uint64_t& value, Scalar& suffix) const {
        if (kind() != TK_INT && kind() != TK_FLOAT) return false;
        const char* s = ts.d_src + ts.d_off[pos];
        unsigned len = ts.d_len[pos];
        bool hex = len > 2 && s[0] == '0' && s[1] == 'x';
        unsigned base = hex ? 16 : 10, i = hex ? 2 : 0;
        value = 0; // Rust leading zeroes are decimal.
        bool digits = false;
        while (i < len) {
            if (s[i] == '_') { ++i; continue; }
            if (!(hex ? is_xdigit_ch(s[i]) : is_digit_ch(s[i]))) break;
            digits = true;
            unsigned c = s[i++], digit = c <= '9' ? c-'0' : (c|32u)-'a'+10;
            if (value > (UINT64_MAX-digit)/base) return false;
            value = value*base + digit;
        }
        if (!digits) return false;
        suffix = i == len ? Invalid : primitive(s+i, len-i);
        return i == len || suffix;
    }

    __device__ const Constant* lookup_constant() const {
        if (kind() != TK_IDENT) return nullptr;
        for (unsigned i = 0; i < nconst; ++i) {
            const Constant& c = constants[i];
            if (dev_streq(ts.d_src + ts.d_off[pos], ts.d_len[pos], ts.d_src + c.off, c.len))
                return &c;
        }
        return nullptr;
    }
    __device__ Helper* lookup_helper() {
        if (kind() != TK_IDENT) return nullptr;
        for (unsigned i = 0; i < nhelper; ++i) {
            Helper& h = helpers[i];
            if (dev_streq(ts.d_src + ts.d_off[pos], ts.d_len[pos], ts.d_src + h.off, h.len))
                return &h;
        }
        return nullptr;
    }
    __device__ bool const_function() {
        if (nhelper == max_helpers || !name() || lookup_helper() || lookup_constant()) return false;
        Helper& h = helpers[nhelper++];
        h.off = ts.d_off[pos];
        h.len = ts.d_len[pos++];
        if (!take(TK_LPAREN)) return false;
        while (kind() != TK_RPAREN) {
            if (h.count == max_params || !name() || contains(h.names, h.count)) return false;
            h.names[h.count] = pos++;
            if (!take(TK_COLON)) return false;
            Scalar arg = scalar();
            if (!arg) return false;
            h.args[h.count++] = arg;
            if (!take(TK_COMMA)) break;
        }
        if (!take(TK_RPAREN) || !take(TK_ARROW)) return false;
        h.result = scalar();
        if (!h.result || !take(TK_LBRACE)) return false;
        h.body = pos;
        while (kind() != TK_RBRACE) {
            if (kind() == TK_EOF || pos-h.body == max_expr || kind() == TK_LBRACE) return false;
            ++pos;
        }
        ++pos;
        return true;
    }
    __device__ bool constant_item(bool visible) {
        if (!word("const")) return false;
        if (word("fn")) return !visible && const_function();
        if (nconst == max_constants || !name(true) || lookup_constant() || lookup_helper()) return false;
        unsigned id = pos++;
        if (!take(TK_COLON)) return false;
        Scalar declared = scalar();
        if (!declared || !take(TK_ASSIGN)) return false;
        unsigned init = pos;
        while (kind() != TK_SEMI) {
            if (kind() == TK_EOF || pos-init == max_expr) return false;
            ++pos;
        }
        ++pos;
        constants[nconst++] = {ts.d_off[id], ts.d_len[id], declared, init, 0};
        return true;
    }

    __device__ unsigned precedence(TokKind op) const {
        switch (op) {
            case TK_PIPE: return 1;
            case TK_CARET: return 2;
            case TK_AMP: return 3;
            case TK_SHL: return 4;
            case TK_PLUS: case TK_MINUS: return 5;
            case TK_STAR: return 6;
            default: return 0;
        }
    }

    // Keep operands as width-masked bits. Rust checks each arithmetic
    // intermediate in a const item, even when runtime arithmetic wraps.
    __device__ bool fold(TokKind op, uint64_t a, uint64_t& b, uint64_t mask) const {
        uint64_t sign = (mask >> 1) + 1;
        switch (op) {
            case TK_PIPE: b |= a; return true;
            case TK_CARET: b ^= a; return true;
            case TK_AMP: b &= a; return true;
            case TK_SHL:
                if (b >= (wide() ? 64u : 32u)) return false;
                b = (a << b) & mask;
                return true;
            case TK_PLUS: case TK_MINUS: {
                bool add = op == TK_PLUS;
                uint64_t result = (add ? a+b : a-b) & mask;
                if (signed_type()) {
                    // Overflow requires like signs for + and unlike signs
                    // for -, with a result sign different from the left.
                    bool same_sign = !((a ^ b) & sign);
                    if (same_sign == add && ((a ^ result) & sign)) return false;
                } else if (add ? a > mask-b : a < b) return false;
                b = result;
                return true;
            }
            case TK_STAR: {
                // Unsigned magnitudes also represent abs(MIN) exactly.
                bool neg_a = signed_type() && (a & sign);
                bool neg_b = signed_type() && (b & sign);
                uint64_t x = neg_a ? (0-a) & mask : a;
                uint64_t y = neg_b ? (0-b) & mask : b;
                uint64_t limit = signed_type() ? (sign-1) + (neg_a != neg_b) : mask;
                if (y && x > limit/y) return false;
                b = (a*b) & mask;
                return true;
            }
            default: return false;
        }
    }

    // Store operands before their users. Casts separate type constraints:
    // (N - 1) as u64 must check the subtraction in N's type, even when
    // the literal precedes N. Each node consumes at least one input token.
    struct Term {
        enum Kind : uint8_t { Literal, Reference, Cast, Binary, Complement } kind;
        Scalar type;
        TokKind op;
        uint8_t lhs, rhs, offset;
    };
    static_assert(max_expr <= 255, "initializer indices must fit in a byte");

    __device__ bool evaluate(Constant& c, unsigned start, Term* terms, uint64_t* values, unsigned n) {
        Term& root = terms[n-1];
        if (root.type && root.type != c.type) return false;
        root.type = c.type;
        // Propagate the contextual type into unsuffixed operands. Shift
        // counts and cast inputs have independent types, defaulting to i32.
        for (unsigned i = n; i-- > 0;) {
            Term& t = terms[i];
            if (!t.type) t.type = I32;
            if (t.kind == Term::Binary || t.kind == Term::Complement)
                terms[t.lhs].type = t.type;
            if (t.kind == Term::Binary && t.op != TK_SHL) terms[t.rhs].type = t.type;
        }
        for (unsigned i = 0; i < n; ++i) {
            const Term& t = terms[i];
            pos = start + t.offset;
            type = t.type;
            uint64_t mask = wide() ? UINT64_MAX : UINT32_MAX;
            uint64_t& value = values[i];
            if (t.kind == Term::Binary) {
                value = values[t.rhs];
                if (!fold(t.op, values[t.lhs], value, mask)) return false;
            } else if (t.kind == Term::Complement) {
                value = ~values[t.lhs] & mask;
            } else if (t.kind == Term::Cast) {
                value = values[t.lhs];
                // Only i32 needs sign extension. All other sources are
                // already zero-extended or occupy the full LP64 width.
                if (terms[t.lhs].type == I32 && (value & (1ull << 31)))
                    value |= UINT64_MAX << 32;
                value &= mask;
            } else {
                bool negative = t.op == TK_MINUS;
                if (negative && !signed_type()) return false;
                if (t.kind == Term::Literal) {
                    if (!in_range(value, negative)) return false;
                } else if (negative && value == (mask >> 1) + 1) return false;
                if (negative) value = (0-value) & mask;
                if (t.op == TK_BANG) value = ~value & mask;
            }
        }
        c.value = values[n-1];
        c.init = 0;
        return true;
    }

    // Reduce ties left to right, stopping at parentheses. Leave init set
    // on forward references so no partial result can escape.
    __device__ bool initializer(Constant& c) {
        pos = c.init;
        Helper* h = lookup_helper();
        uint64_t args[max_params];
        if (h) {
            // A call must be the complete initializer. Each input is a
            // literal or another const item. No nested evaluation stack.
            ++pos;
            if (h->result != c.type || !take(TK_LPAREN)) return false;
            for (unsigned i = 0; i < h->count; ++i) {
                if (i && !take(TK_COMMA)) return false;
                type = h->args[i];
                bool negative = take(TK_MINUS);
                if (negative && !signed_type()) return false;
                if (const Constant* ref = lookup_constant()) {
                    if (type != ref->type) return false;
                    if (ref->init) return true;
                    args[i] = ref->value;
                    if (negative && args[i] == (1ull << (wide() ? 63 : 31))) return false;
                } else {
                    Scalar suffix;
                    if (!literal(args[i], suffix) || (suffix && suffix != type) ||
                        !in_range(args[i], negative)) return false;
                }
                if (negative) args[i] = (0-args[i]) & (wide() ? UINT64_MAX : UINT32_MAX);
                ++pos;
            }
            if (h->count) take(TK_COMMA);
            if (!take(TK_RPAREN) || kind() != TK_SEMI) return false;
            pos = h->body;
        }
        unsigned start = pos;
        Term terms[max_expr];
        uint64_t values[max_expr];
        // For a parenthesis marker, lhs records a leading complement.
        struct Frame { TokKind op; uint8_t lhs, offset; };
        Frame stack[max_expr/2];
        unsigned n = 0, count = 0, depth = 0;
        for (;;) {
            bool shift = count && stack[count-1].op == TK_SHL;
            while (!shift) {
                bool invert = kind() == TK_BANG && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_LPAREN;
                if (invert) ++pos;
                if (!take(TK_LPAREN)) break;
                if (++depth > max_depth || count == max_expr/2) return false;
                stack[count++] = {TK_LPAREN, uint8_t(invert), uint8_t(pos-1-start)};
            }
            TokKind prefix = TK_EOF;
            if (!shift && (kind() == TK_MINUS || kind() == TK_BANG)) {
                prefix = kind();
                ++pos;
            }
            Term& atom = terms[n];
            atom = {Term::Literal, Invalid, prefix, 0, 0, uint8_t(pos-start)};
            if (kind() == TK_IDENT) {
                atom.kind = Term::Reference;
                unsigned arg = h ? find_name(h->names, h->count) : 0;
                if (h && arg < h->count) {
                    atom.type = h->args[arg];
                    values[n] = args[arg];
                } else {
                    const Constant* ref = lookup_constant();
                    if (!ref) return false;
                    if (ref->init) return true;
                    atom.type = ref->type;
                    values[n] = ref->value;
                }
            } else if (!literal(values[n], atom.type) || (shift && atom.type)) return false;
            ++n;
            ++pos;
            // Only a single independent atom is supported as a shift count.
            if (shift && (spelling("as") || precedence(kind()) > precedence(TK_SHL))) return false;

            for (;;) {
                // Casts bind above all supported binary operations. Rust
                // requires parentheses before << following a cast type.
                while (word("as")) {
                    Scalar dest = scalar();
                    if (!dest || kind() == TK_SHL) return false;
                    terms[n] = {Term::Cast, dest, TK_EOF, uint8_t(n-1), 0, uint8_t(pos-2-start)};
                    ++n;
                }
                unsigned rank = precedence(kind());
                while (count && stack[count-1].op != TK_LPAREN &&
                       precedence(stack[count-1].op) >= rank) {
                    Frame frame = stack[--count];
                    Scalar result = terms[frame.lhs].type;
                    Scalar rhs = terms[n-1].type;
                    if (frame.op != TK_SHL) {
                        if (result && rhs && result != rhs) return false;
                        if (!result) result = rhs;
                    }
                    terms[n] = {Term::Binary, result, frame.op, frame.lhs, uint8_t(n-1), frame.offset};
                    ++n;
                }
                if (take(TK_RPAREN)) {
                    if (!depth) return false;
                    --depth;
                    Frame open = stack[--count];
                    if (open.lhs) {
                        terms[n] = {Term::Complement, terms[n-1].type, TK_BANG, uint8_t(n-1), 0, open.offset};
                        ++n;
                    }
                } else if (kind() == (h ? TK_RBRACE : TK_SEMI)) {
                    if (depth || !evaluate(c, start, terms, values, n)) return false;
                    if (h) h->called = true;
                    return true;
                } else {
                    if (!rank || count == max_expr/2) return false;
                    stack[count++] = {kind(), uint8_t(n-1), uint8_t(pos-start)};
                    ++pos;
                    break;
                }
            }
        }
    }
    __device__ bool resolve_constants() {
        unsigned end = pos, pending = nconst;
        for (unsigned i = 0; i < nhelper; ++i) {
            const Helper& h = helpers[i];
            for (unsigned j = 0; j < h.count; ++j) {
                pos = h.names[j];
                if (lookup_constant()) return false; // includes later declarations
            }
        }
        while (pending) {
            unsigned before = pending;
            for (unsigned i = 0; i < nconst; ++i) {
                Constant& c = constants[i];
                if (!c.init) continue;
                if (!initializer(c)) return false;
                if (!c.init) --pending;
            }
            if (before == pending) return false; // cycle, even in unused constants
        }
        // Do not discard a body that was never checked by evaluation.
        for (unsigned i = 0; i < nhelper; ++i)
            if (!helpers[i].called) { pos = helpers[i].body; return false; }
        pos = end;
        return true;
    }

    // For this operator set Rust and C have the same binary precedence.
    // Rust integer ! is a complement. Unary minus requires a signed scalar.
    __device__ bool expression(Constraint& group) {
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
                        // A signed literal (including MIN) is checked below.
                        // Negating an arbitrary binding may overflow.
                        if (negative && ts.rust_options.overflow_checks && k==TK_IDENT) {
                            error=checked_arithmetic;
                            return false;
                        }
                    }
                    // The C classifier treats the final 'e' in decimal
                    // usize/isize literals as an exponent. Reparse the
                    // entire spelling and emit only verified integers.
                    if (k == TK_INT || k == TK_FLOAT) {
                        Scalar suffix;
                        if (!literal(ts.d_val[pos], suffix) || (suffix && suffix != type) ||
                            !in_range(ts.d_val[pos], negative)) return false;
                        if (suffix) group.fixed = true;
                        k = TK_INT;
                    } else if (k != TK_IDENT) return false;
                    else if (contains(params, nargs)) group.fixed = true;
                    else {
                        unsigned local = find_name(locals, nlocal);
                        if (local != nlocal) group.refs |= 1u << local;
                        else {
                            const Constant* c = lookup_constant();
                            if (!c || c->type != type) return false;
                            group.fixed = true;
                            ts.d_val[pos] = c->value;
                            k = TK_INT;
                        }
                    }
                    operand = false;
                }
            } else if (k == TK_RPAREN && depth) {
                --depth;
            } else if (k == TK_PLUS || k == TK_MINUS || k == TK_STAR ||
                       k == TK_AMP || k == TK_PIPE || k == TK_CARET) {
                // The ordinary scalar IR wraps. Never lower a requested
                // overflow panic to wrapping arithmetic.
                if (ts.rust_options.overflow_checks &&
                    (k==TK_PLUS || k==TK_MINUS || k==TK_STAR)) {
                    error=checked_arithmetic;
                    return false;
                }
                operand = true;
            } else return false;
            emit(k, pos++);
        }
        return !operand && !depth;
    }

    __device__ bool cfg_atom(bool& value) {
        if (kind() != TK_IDENT || ts.d_len[pos] > max_cfg_bytes) return false;
        char key[max_cfg_bytes];
        unsigned n = ts.d_len[pos];
        for (unsigned i = 0; i < n; ++i) key[i] = ts.d_src[ts.d_off[pos] + i];
        ++pos;
        if (take(TK_ASSIGN)) {
            if (kind() != TK_STR || n + 1 + ts.d_len[pos] > max_cfg_bytes) return false;
            key[n++] = '=';
            for (unsigned i = 0; i < ts.d_len[pos]; ++i) key[n++] = ts.d_src[ts.d_off[pos] + i];
            ++pos;
        }
        if (!valid_cfg(key, n)) return false;
        value = configured(cfg, key, n);
        return true;
    }

    // Evaluate every predicate, even under a false all() or true any().
    // Use an explicit stack to bound device storage and avoid recursion.
    __device__ bool predicate(bool& value) {
        enum Op { All, Any, Not };
        struct Frame { Op op; bool acc; };
        Frame stack[max_depth];
        unsigned depth = 0;
        for (;;) {
            if (spelling("all") || spelling("any") || spelling("not")) {
                Op op = spelling("all") ? All : spelling("any") ? Any : Not;
                ++pos;
                if (depth == max_depth || !take(TK_LPAREN)) return false;
                if (!take(TK_RPAREN)) {
                    stack[depth++] = {op, op == All};
                    continue;
                }
                if (op == Not) return false;
                value = op == All;
            } else if (!cfg_atom(value)) return false;

            while (depth) {
                Frame& frame = stack[depth-1];
                if (frame.op == All) frame.acc &= value;
                else if (frame.op == Any) frame.acc |= value;
                else frame.acc = !value;
                if (take(TK_COMMA) && kind() != TK_RPAREN) {
                    if (frame.op == Not) return false;
                    break;
                }
                if (!take(TK_RPAREN)) return false;
                value = frame.acc;
                --depth;
            }
            if (!depth) return true;
        }
    }

    __device__ bool result_expression(Constraint& group) {
        if (!word("if")) return expression(group);
        bool condition;
        if (!word("cfg") || !take(TK_BANG) || !take(TK_LPAREN) || !predicate(condition))
            return false;
        take(TK_COMMA);
        if (!take(TK_RPAREN) || !take(TK_LBRACE)) return false;
        // cfg! is constant, but both arms must type-check as scalar expressions.
        unsigned mark = out;
        if (!expression(group) || !take(TK_RBRACE) || !word("else") || !take(TK_LBRACE)) return false;
        if (!condition) out = mark;
        mark = out;
        if (!expression(group) || !take(TK_RBRACE)) return false;
        if (condition) out = mark;
        return true;
    }

    // A closing paren supplies a one-byte name that cannot collide with a
    // Rust identifier. Use the local occurrence at each use to keep offsets
    // monotone and the same hash as the hidden parameter in the declaration.
    __device__ void emit_caller(unsigned close) {
        emit(TK_IDENT, close);
        ts.d_val[out-1] = fnv1a_hash(")", 1);
    }

    // For a single &'static str, name the data pointer with the opening
    // paren and retain the Rust parameter name for its usize byte length.
    __device__ void emit_str_data(unsigned open) {
        emit(TK_IDENT, open);
        ts.d_val[out-1] = fnv1a_hash("(", 1);
    }

    __device__ bool str_length() {
        if (!str_param || kind() != TK_IDENT || !contains(params, nargs)) return false;
        unsigned receiver = pos++;
        if (!take(TK_DOT) || !word("len") || !take(TK_LPAREN) || !take(TK_RPAREN)) return false;
        emit(TK_IDENT, receiver);
        return true;
    }

    __device__ bool path_separator() {
        return take(TK_COLON) && !separated() && take(TK_COLON);
    }

    // On AArch64 the caller passes &Location after all explicit arguments.
    // Its file &str occupies two LP64 words, followed by line and column
    // as u32. Lower the accessor to an indexed load through that pointer.
    __device__ bool caller_coordinate() {
        if (type != U32 || lookup_scalar() || !word("core") || !path_separator() ||
            !word("panic") || !path_separator() || !word("Location") || !path_separator() ||
            !word("caller") || !take(TK_LPAREN) || !take(TK_RPAREN)) return false;
        unsigned close = pos-1;
        if (!take(TK_DOT)) return false;
        bool column = word("column");
        if ((!column && !word("line")) || !take(TK_LPAREN) || !take(TK_RPAREN)) return false;
        emit_caller(close);
        emit(TK_LBRACK, close+1);
        emit(TK_INT, close+2);
        ts.d_val[out-1] = column ? 5 : 4;
        emit(TK_RBRACK, pos-1);
        return true;
    }

    // One direct return to a previous non-inlinable export. Require the
    // same source and ABI name, and every parameter in original order.
    __device__ bool forward(unsigned previous, Abi abi) {
        if (nlocal || contains(params, nargs)) return false;
        for (unsigned i = 0; i < previous; ++i) {
            const Function& f = functions[i];
            if (!dev_streq(ts.d_src + f.off, f.len, ts.d_src + ts.d_off[pos], ts.d_len[pos])) continue;
            // Untracked callers cannot synthesize a location. A const
            // definition must be callable during constant evaluation too.
            if ((abi == CAbi) != (f.abi == CAbi) ||
                (abi == TrackedConst && f.abi != TrackedConst)) return false;
            if (!f.noinline || f.arity != nargs || f.str_param != str_param || f.result != type ||
                !dev_streq(ts.d_src + f.off, f.len, ts.d_src + ts.d_off[f.symbol], ts.d_len[f.symbol]))
                return false;
            // A string call grows by two data tokens, two location
            // tokens and the tail semicolon. Repeated short wrappers
            // can exhaust the space saved by earlier declarations.
            if (str_param && out + 5 > pos) return false;
            emit(TK_IDENT, pos++);
            emit(TK_LPAREN, pos++);
            if (str_param) {
                emit_str_data(pos-1);
                emit(TK_COMMA, pos-1);
            }
            for (unsigned j = 0; j < nargs; ++j) {
                if (j) {
                    if (!take(TK_COMMA)) return false;
                    emit(TK_COMMA, pos-1);
                }
                if (kind() != TK_IDENT || find_name(params, nargs) != j) return false;
                emit(TK_IDENT, pos++);
            }
            if (!take(TK_RPAREN)) return false;
            if (abi != CAbi) {
                if (nargs) emit(TK_COMMA, pos-1);
                emit_caller(pos-1);
            }
            emit(TK_RPAREN, pos-1);
            return true;
        }
        return false;
    }

    // Only this macro form has a checked diverging lowering. The sole
    // placeholder must refer to the one &'static str binding. Consume the
    // entire block, including disabled definitions and trailing tokens.
    __device__ bool panic_body(bool enabled, uint16_t& attrs) {
        unsigned start = pos;
        if (!word("panic") || !take(TK_BANG) || !take(TK_LPAREN) ||
            kind()!=TK_STR || !word("\"{}\"") || !take(TK_COMMA) || kind()!=TK_IDENT || !contains(params,nargs))
            return false;
        ++pos;
        if (!take(TK_RPAREN)) return false;
        take(TK_SEMI);
        if (!take(TK_RBRACE)) return false;
        if (enabled && !core) {
            error = missing_core;
            pos = start;
            return false;
        }
        attrs |= TF_RUST_PANIC;
        emit(TK_RUST_PANIC_STR, start);
        ts.d_val[out-1] = core;
        emit(TK_RBRACE, pos-1);
        return true;
    }

    __device__ bool body(unsigned previous, uint16_t& attrs, Abi abi) {
        Constraint groups[max_locals];
        nlocal = 0;
        while (abi == CAbi && word("let")) {
            unsigned start = pos-1;
            if (nlocal == max_locals || !name() || contains(params, nargs) ||
                contains(locals, nlocal) || lookup_constant()) return false;
            unsigned id = pos++;
            bool annotated = take(TK_COLON);
            if (annotated && scalar() != type) return false;
            if (!take(TK_ASSIGN)) return false;

            // All checked operands lower to the same unsigned register width.
            // __auto_type replaces let without growing the token stream.
            emit(TK_AUTO_TYPE, start);
            unsigned name_token = out;
            emit(TK_IDENT, id);
            emit(TK_ASSIGN, pos-1);
            Constraint& group = groups[nlocal];
            group = {1u << nlocal, annotated};
            if (!result_expression(group) || !take(TK_SEMI)) return false;
            emit(TK_SEMI, pos-1);
            // The new name is not visible in its own initializer.
            locals[nlocal++] = name_token;
        }
        emit(TK_RETURN, pos);
        bool explicit_return = word("return");
        Constraint result{0, true};
        if (kind() == TK_IDENT && pos+1 < ts.total_tokens && ts.d_kind[pos+1] == TK_LPAREN) {
            if (!forward(previous, abi)) return false;
            attrs |= TF_RUST_FORWARD;
        } else if (abi != CAbi) {
            if (type == USize ? !str_length() : !caller_coordinate()) return false;
        } else if (!result_expression(result)) return false;
        if ((explicit_return && !take(TK_SEMI)) || !take(TK_RBRACE)) return false;
        emit(TK_SEMI, pos-1);
        emit(TK_RBRACE, pos-1);

        // Unsuffixed integers default to i32 when disconnected from every
        // fixed type. Reject such groups for other widths or signedness.
        if (type == I32) return true;
        unsigned fixed = result.refs, before;
        do {
            before = fixed;
            for (unsigned i = 0; i < nlocal; ++i)
                if (groups[i].fixed || (groups[i].refs & fixed)) fixed |= groups[i].refs;
        } while (fixed != before);
        return fixed == (1u << nlocal) - 1;
    }

    // Accept a literal identifier only. Reuse the interior source span and
    // supply exactly the identifier hash expected by the structural indexer.
    __device__ bool export_name() {
        if (!take(TK_ASSIGN) || kind() != TK_STR) return false;
        unsigned len = ts.d_len[pos];
        const char* s = ts.d_src + ts.d_off[pos];
        if (len < 3 || len > 65 || s[0] != '"' || s[len-1] != '"') return false;
        ++s;
        len -= 2;
        if (!is_ident_start_ch(s[0])) return false;
        for (unsigned i = 1; i < len; ++i)
            if (!is_ident_cont_ch(s[i])) return false;
        uint64_t hash = fnv1a_hash(s, len);
        if (classify_keyword_hash_fast(s[0], hash, len) != TK_IDENT) return false;
        ++ts.d_off[pos];
        ts.d_len[pos] = len;
        ts.d_kind[pos] = TK_IDENT;
        ts.d_val[pos] = hash;
        if (!name(false,true)) return false;
        ++pos;
        return true;
    }

    __device__ bool register_function(unsigned fn, unsigned symbol, uint16_t attrs, Abi abi) {
        if (nfunc == max_functions) return false;
        for (unsigned i = 0; i < nfunc; ++i) {
            const Function& prev = functions[i];
            if (dev_streq(ts.d_src + prev.off, prev.len, ts.d_src + ts.d_off[fn], ts.d_len[fn]) ||
                dev_streq(ts.d_src + ts.d_off[prev.symbol], ts.d_len[prev.symbol],
                          ts.d_src + ts.d_off[symbol], ts.d_len[symbol])) return false;
        }
        functions[nfunc++] = {ts.d_off[fn], ts.d_len[fn], out, nargs, type, bool(attrs & TF_RUST_NOINLINE), str_param, abi};
        return true;
    }

    __device__ bool function() {
        unsigned start = pos, previous_out = out, symbol = 0;
        bool enabled = true, exported = false;
        Abi abi = CAbi;
        uint16_t attrs = 0;
        while (take(TK_HASH)) {
            if (!take(TK_LBRACK)) return false;
            if (word("cfg")) {
                bool value;
                if (!take(TK_LPAREN) || !predicate(value)) return false;
                take(TK_COMMA);
                if (!take(TK_RPAREN)) return false;
                enabled &= value;
            } else if (word("track_caller")) {
                if (abi != CAbi) return false;
                abi = Tracked;
            } else if (word("cold")) {
                if (attrs & TF_RUST_COLD) return false;
                attrs |= TF_RUST_COLD;
            } else if (word("inline")) {
                if ((attrs & TF_RUST_NOINLINE) || !take(TK_LPAREN) ||
                    !word("never") || !take(TK_RPAREN)) return false;
                attrs |= TF_RUST_NOINLINE;
            } else {
                bool wrapped = word("unsafe");
                if (ts.rust_options.edition>=2024 && !wrapped) return false;
                if (exported || (wrapped && !take(TK_LPAREN))) return false;
                if (word("export_name")) {
                    if (!export_name()) return false;
                    symbol = pos-1;
                } else if (!word("no_mangle")) return false;
                if (wrapped && !take(TK_RPAREN)) return false;
                exported = true;
            }
            if (!take(TK_RBRACK)) return false;
        }
        if (!exported || !word("pub")) return false;
        if (abi == CAbi) {
            // Rust 2021 reserves adjacent identifier/string prefixes.
            if (!word("extern") || (ts.rust_options.edition!=2018 && !separated()) ||
                !word("\"C\"") || !separated()) return false;
        } else if (word("const")) abi = TrackedConst;
        if (!word("fn") || !name() ||
            (enabled && (lookup_constant() || lookup_helper()))) return false;
        unsigned fn = pos++;
        if (!symbol) symbol = fn;
        if (!take(TK_LPAREN)) return false;
        nargs = 0;
        str_param = false;
        type = Invalid;
        while (kind() != TK_RPAREN) {
            if (nargs == max_params || !name() || contains(params, nargs) || lookup_constant())
                return false;
            params[nargs++] = pos++;
            if (!take(TK_COLON)) return false;
            if (abi != CAbi && take(TK_AMP)) {
                if (nargs != 1 || !take(TK_APOSTROPHE) || separated() || !word("static") ||
                    lookup_scalar() || !word("str")) return false;
                str_param = true;
                take(TK_COMMA);
                break;
            }
            Scalar arg = scalar();
            if (!arg || (type && type != arg)) return false;
            type = arg;
            if (!take(TK_COMMA)) break;
        }
        // Keep every argument, including the pointer, in x0..x7.
        if (abi != CAbi && nargs == max_params) return false;
        unsigned close = pos;
        if (!take(TK_RPAREN) || !take(TK_ARROW)) return false;
        Scalar result = str_param && take(TK_BANG) ? Never : scalar();
        if (!result || (type && type != result) || !take(TK_LBRACE)) return false;
        type = result;

        if (type == Never) emit(TK_VOID, start); // no result register, marked no_return at declaration
        else emit_type(start);
        unsigned previous = nfunc;
        if (enabled && !register_function(fn, symbol, attrs, abi)) return false;
        emit(TK_IDENT, symbol);
        emit(TK_LPAREN, fn+1);
        if (!nargs && abi == CAbi) emit(TK_VOID, close);
        if (str_param) {
            // AArch64 Rust ABI: x0 = bytes, x1 = length, x2 = &Location.
            emit(TK_UNSIGNED, fn+1);
            emit(TK_CHAR_KW, fn+1);
            emit(TK_STAR, fn+1);
            emit_str_data(fn+1);
            emit(TK_COMMA, fn+1);
        }
        for (unsigned i = 0; i < nargs; ++i) {
            unsigned arg = params[i];
            if (i) emit(TK_COMMA, arg-1);
            if (str_param) {
                emit(TK_UNSIGNED, arg);
                emit(TK_LONG, arg);
            } else emit_type(arg);
            params[i] = out;
            emit(TK_IDENT, arg);
        }
        if (abi != CAbi) {
            if (nargs) emit(TK_COMMA, close);
            emit(TK_UNSIGNED, close);
            emit(TK_INT_KW, close);
            emit(TK_STAR, close);
            emit_caller(close);
        }
        emit(TK_RPAREN, close);
        unsigned brace = out;
        emit(TK_LBRACE, pos-1);
        if (type == Never) {
            if (!panic_body(enabled, attrs)) return false;
        } else if (!body(previous, attrs, abi)) return false;
        if (enabled && attrs) {
            ts.d_flags[brace] = attrs;
            ++attributed;
        }
        // Disabled items must still pass the complete grammar and type checks.
        if (!enabled) out = previous_out;
        return true;
    }

    __device__ bool lower() {
        unsigned edition=ts.rust_options.edition;
        if (edition && edition!=2018 && edition!=2021 && edition!=2024) return false;
        if (!coverage()) return false;
        pos = 0;
        if (!take(TK_HASH) || !take(TK_BANG) || !take(TK_LBRACK) ||
            !word("no_std") || !take(TK_RBRACK)) return false;
        while (spelling("type") || spelling("const") || spelling("pub")) {
            bool visible = word("pub");
            if (spelling("const")) {
                if (!constant_item(visible)) return false;
            } else if (!type_alias()) return false;
        }
        if (!resolve_constants()) return false;
        while (kind() != TK_EOF) if (!function()) return false;
        if (!nfunc) return false;
        emit(TK_EOF, pos);
        if (attributed) {
            ts.d_flags[out-1] = TF_RUST_ATTRS;
            ts.d_val[out-1] = (uint64_t(nfunc) << 32) | attributed;
        }
        return true;
    }
};

static __global__ void k_lower(TokenStreamSoA ts, TuDesc* tu, const uint32_t* cfg, uint64_t core = 0) {
    Parser parser{ts, cfg, core};
    tu->pp_off = 0;
    tu->pp_len = ts.src_size;
    if (parser.lower()) {
        tu->tok_count = parser.out;
        return;
    }
    tu->tok_count = 0;
    tu->error_code = parser.error;
    unsigned off = parser.pos < ts.total_tokens ? ts.d_off[parser.pos] : ts.src_size;
    tu->error_line = 1;
    for (unsigned i = 0; i < off && i < ts.src_size; ++i)
        if (ts.d_src[i] == '\n') ++tu->error_line;
}

} // namespace gpu_rust
