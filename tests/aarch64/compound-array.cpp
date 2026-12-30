// Exercise the device constant evaluator on sizeof((unsigned T[]){...}).
#include "emitter-test.hpp"
#include <vector>
static void check(unsigned type, unsigned len, unsigned designator, unsigned unit, bool index = false) {
    TuEnv env{};
    TypeRec types[64]{};
    SymRec syms[8]{};
    int32_t heads[TU_SYM_HASH_CAP];
    std::fill_n(heads, TU_SYM_HASH_CAP, -1);
    env.sym_hash = heads;
    env.syms = syms;
    env.max_syms = 8;
    env.types = types;
    env.max_types = 64;
    env.compile_flags = CF_AARCH64;
    env.single_threaded = 1;
    tu_init_builtin_types(env);
    std::vector<uint8_t> kinds;
    uint32_t off[64]{}, lens[64]{}, m[64];
    uint16_t flags[64]{};
    uint64_t vals[64]{};
    char names[] = "a";
    std::fill_n(m, 64, UINT32_MAX);
    auto push = [&](unsigned k, unsigned v = 0) {
        vals[kinds.size()] = v;
        kinds.push_back(k);
    };
    push(TK_SIZEOF);
    push(TK_LPAREN);
    push(TK_LPAREN);
    if (type == TK_IDENT) {
        auto hash = fnv1a_hash(names, 1);
        syms[0].kind = SYM_TYPEDEF;
        syms[0].name_len = 1;
        syms[0].name_hash = hash;
        syms[0].type_id = TID_U8;
        syms[0].next_hash = -1;
        env.num_syms = 1;
        heads[hash & (TU_SYM_HASH_CAP - 1)] = 0;
        lens[kinds.size()] = 1;
        push(TK_IDENT);
        vals[kinds.size() - 1] = hash;
    } else {
        push(TK_UNSIGNED);
        push(type);
    }
    push(TK_LBRACK);
    if (len)
        push(TK_INT, len);
    push(TK_RBRACK);
    push(TK_RPAREN);
    push(TK_LBRACE);
    if (designator) {
        push(TK_LBRACK);
        push(TK_INT, designator);
        push(TK_RBRACK);
        push(TK_ASSIGN);
    }
    push(TK_INT, 1);
    push(TK_COMMA);
    push(TK_INT, 2);
    push(TK_COMMA);
    push(TK_INT, 3);
    push(TK_RBRACE);
    if (index) {
        push(TK_LBRACK);
        push(TK_INT, 1);
        push(TK_RBRACK);
    }
    push(TK_RPAREN);
    std::vector<unsigned> stack;
    for (unsigned i = 0; i < kinds.size(); ++i) {
        auto k = kinds[i];
        if (k == TK_LPAREN || k == TK_LBRACE || k == TK_LBRACK)
            stack.push_back(i);
        if (k == TK_RPAREN || k == TK_RBRACE || k == TK_RBRACK) {
            m[i] = stack.back();
            m[stack.back()] = i;
            stack.pop_back();
        }
    }
    TokenStreamSoA ts{};
    ts.d_kind = kinds.data();
    ts.d_off = off;
    ts.d_len = lens;
    ts.d_src = names;
    ts.d_match = m;
    ts.d_flags = flags;
    ts.d_val = vals;
    ts.total_tokens = kinds.size();
    TokCursor cur{&ts, 0, (unsigned)kinds.size()};
    auto got = parse_const_expr(cur, env, 0);
    unsigned expected = unit * (index ? 1 : len ? len : 3 + designator);
    assert(got == expected && cur.pos == kinds.size());
    assert(!env.data_size && !env.rodata_size && !env.num_compound_literals && !env.num_data_relocs);
}
int main() {
    check(TK_IDENT, 0, 0, 1);
    check(TK_CHAR_KW, 0, 0, 1);
    check(TK_SHORT, 0, 5, 2);
    check(TK_INT_KW, 8, 0, 4);
    check(TK_LONG, 0, 3, 8);
    check(TK_CHAR_KW, 0, 0, 1, true);
}
