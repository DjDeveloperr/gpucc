extern "C" {
unsigned ones(unsigned x) { return __builtin_popcount(x); }
unsigned high(unsigned x) { return x == 0 ? 0 : 32 - __builtin_clz(x); }

unsigned weight(const unsigned *data, unsigned bits, unsigned size) {
    unsigned sum = 0;
    for (unsigned j = 0; j < size; ++j) {
        if ((j + 1) * 32 <= bits) {
            sum += ones(data[j]);
        } else {
            sum += ones(data[j] & ((bits - j * 32) == 32 ? (~0u) : (1u << ((bits - j * 32) & 31)) - 1));
            break;
        }
    }
    return sum;
}

bool present(const unsigned *data, int size) {
    for (int j = 0; j < size; j++) {
        if (data[j]) return true;
    }
    return false;
}

int leading(const unsigned *data, int size) {
    for (int j = 0; j < size; j++) {
        if (data[j]) return __builtin_ffs(data[j]) + 32 * j;
    }
    return 0;
}

int trailing(const unsigned *data, int size) {
    for (int j = size - 1; j >= 0; j--) {
        if (data[j]) return high(data[j]) + 32 * j;
    }
    return 0;
}

int clipped(const unsigned *data, int bits) {
    int words = bits / 32;
    int rest = bits % 32;
    if (rest) {
        unsigned top = data[words] & ((rest) == 32 ? (~0u) : (1u << ((rest) & 31)) - 1);
        if (top) return high(top) + words * 32;
    }
    return trailing(data, words);
}
}
