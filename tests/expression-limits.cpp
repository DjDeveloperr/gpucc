// c++ -std=c++17 -Itests/aarch64/coff -Isrc tests/expression-limits.cpp
#include "gpu_expression_limits.cuh"
#include <cassert>
#include <vector>

static bool check(unsigned n, std::initializer_list<uint8_t> pattern) {
    std::vector<uint8_t> k;
    while (n--) k.insert(k.end(),pattern);
    for (unsigned i=0;i<k.size();++i)
        if (excessive_expression_run(k.data(),i,k.size())) return true;
    return false;
}

int main() {
    assert(!check(128,{TK_TILDE}));
    assert(check(129,{TK_TILDE}));
    assert(check(80,{TK_BANG,TK_PLUS}));
    assert(!check(256,{TK_INT,TK_QUEST,TK_INT,TK_COLON}));
    assert(!check(100,{TK_ASSIGN,TK_IDENT,TK_COMMA}));
    assert(!check(100,{TK_LPAREN,TK_INT_KW,TK_RPAREN,TK_INT}));
    assert(!check(100,{TK_ASSIGN,TK_IDENT,TK_EOF}));
    assert(!check(32,{TK_ASSIGN,TK_IDENT}));
    assert(check(33,{TK_ADD_ASSIGN,TK_IDENT}));
    assert(check(48,{TK_QUEST,TK_INT}));
    assert(check(96,{TK_LPAREN,TK_INT_KW,TK_RPAREN}));
}
