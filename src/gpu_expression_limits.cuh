#pragma once
#include "common.cuh"

// Check long runs after macro expansion, before entering the recursive
// parser. One lane per starting token, with bounded, allocation-free
// lookahead. Never follow a run across a translation unit boundary.
// Mixed expressions still use the individual parser depth checks.
__device__ inline bool excessive_expression_run(const uint8_t* k, uint32_t i, uint32_t n) {
    uint8_t first=k[i];
    unsigned count=0;
    if (first==TK_TILDE || first==TK_BANG || first==TK_PLUS ||
        first==TK_MINUS || first==TK_EXTENSION) {
        for (;i<n;++i) {
            uint8_t t=k[i];
            if (t!=TK_TILDE && t!=TK_BANG && t!=TK_PLUS &&
                t!=TK_MINUS && t!=TK_EXTENSION) break;
            if (++count>128) return true;
        }
    } else if (first==TK_LPAREN) {
        // Simple cast chains. Types with qualifiers and pointer declarators
        // are handled by the type parser.
        while (n-i>=3 && k[i]==TK_LPAREN && k[i+2]==TK_RPAREN) {
            uint8_t t=k[i+1];
            if (t!=TK_IDENT && t!=TK_BOOL && t!=TK_CHAR_KW && t!=TK_INT_KW &&
                t!=TK_SHORT && t!=TK_LONG && t!=TK_UNSIGNED && t!=TK_SIGNED &&
                t!=TK_FLOAT_KW && t!=TK_DOUBLE && t!=TK_VOID) break;
            if (++count>32) return true;
            i+=3;
        }
    } else if (first>=TK_ASSIGN && first<=TK_OR_ASSIGN) {
        while (n-i>=2 && k[i]>=TK_ASSIGN && k[i]<=TK_OR_ASSIGN && k[i+1]==TK_IDENT) {
            if (++count>32) return true;
            i+=2;
        }
    } else if (first==TK_QUEST) {
        // Only nested true arms consume recursive constant-evaluator
        // frames. Flat chains such as 0 ? 1 : 0 ? 2 : ... stay iterative.
        while (n-i>=2 && k[i]==TK_QUEST && (k[i+1]==TK_INT || k[i+1]==TK_IDENT)) {
            if (++count>32) return true;
            i+=2;
        }
    }
    return false;
}
