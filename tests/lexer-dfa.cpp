// Check the packed function for every incoming state, including pending
// escapes and comment delimiters carried across a chunk boundary.
#include <cassert>
#include <cstring>
#include "lexer-device.hpp"

static void check(const uint32_t* words, unsigned len) {
    const auto* bytes = reinterpret_cast<const unsigned char*>(words);
    uint64_t expected = DFA_IDENTITY;
    for (unsigned i = 0; i < len; ++i)
        expected = DfaComposeOp{}(expected, dfa_char_trans(bytes[i]));
    assert(lex_chunk_transition(words, len) == expected);
    expected = DFA_IDENTITY;
    for (unsigned i = 0; i < len; ++i)
        expected = DfaComposeOp{}(expected, dfa_char_trans(bytes[i] == '\'' ? 'a' : bytes[i]));
    assert(lex_chunk_transition(words, len, false) == expected);
}

int main() {
    uint32_t words[LEX_CHUNK / 4];
    auto* bytes = reinterpret_cast<unsigned char*>(words);
    const uint64_t ordinary = dfa_char_trans('a');
    assert(DfaComposeOp{}(ordinary, ordinary) == ordinary);
    for (unsigned c = 0; c < 256; ++c) {
        assert(lex_dfa_special(c) == (dfa_char_trans(c) != ordinary));
        memset(bytes, c, LEX_CHUNK);
        check(words, LEX_CHUNK);
        for (unsigned pos = 0; pos < LEX_CHUNK; ++pos) {
            memset(bytes, 'a', LEX_CHUNK);
            bytes[pos] = c;
            check(words, LEX_CHUNK);
        }
    }

    // Adjacent special bytes, ordinary runs, NUL resets, and every tail.
    const unsigned char classes[] = {'/', '*', '"', '\'', '\\', '\n', 0, 'a', 'b'};
    uint32_t seed = 1;
    for (unsigned trial = 0; trial < 4096; ++trial) {
        for (unsigned i = 0; i < LEX_CHUNK; ++i) {
            seed = seed * 1664525u + 1013904223u;
            bytes[i] = classes[seed % sizeof(classes)];
        }
        check(words, LEX_CHUNK);
        check(words, trial % LEX_CHUNK);
    }
}
