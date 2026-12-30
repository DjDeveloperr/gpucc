#pragma once
// Parse fixed-width table rows independently over byte ranges of the input.
// A dense range owns lines by their first byte, even if a line ends in the
// next range. The main parser still handles every non-table statement.
struct Row {
    a64_text_asm::Token target;
    unsigned width, value;

    __device__ bool read(a64_text_asm::Cursor& c) {
        target={};
        width=c.word(".long") ? 4 : c.word(".short") ? 2 : 0;
        if (!width) return false;
        c.spaces();
        if (c.p<c.end && is_digit_ch(*c.p))
            return c.integer(value) && (width==4 || value<=65535);
        if (width!=4) return false;
        target=c.token();
        if (!target.n || target.numeric() || !c.take('-') || !c.word(".")) return false;
        value=0;
        if (c.take('+')) {
            bool paren=c.take('(');
            if (!c.integer(value) || value>INT32_MAX || (paren && !c.take(')'))) return false;
        }
        return true;
    }
};

struct Rows {
    // The shortest complete row is ".long 0\n". A final unterminated
    // line, if any, is handled by the ordinary statement parser.
    static constexpr unsigned span=256, limit=span/8;
    unsigned begin,end,count,lines,width,values[limit];
    a64_text_asm::Token target;
    unsigned operation, offset, relocation, symbol;

    __device__ void scan(const char* src, unsigned size, unsigned id) {
        count=lines=operation=0;
        unsigned start=id*span;
        unsigned boundary=start+span<size ? start+span : size;
        while (start<boundary && start && src[start-1]!='\n') ++start;
        begin=start;
        while (start<boundary && count<limit) {
            unsigned stop=start;
            while (stop<size && stop-start<span && src[stop]!='\n') ++stop;
            if (stop==size || src[stop]!='\n') break;
            a64_text_asm::Cursor c{src+start,src+stop};
            // Expanded preprocessing chunks can leave blank lines between
            // rows. Keep the table contiguous without emitting any bytes
            // for whitespace, and count every consumed line for diagnostics.
            if (c.done()) {
                ++lines;
                end=start=stop+1;
                continue;
            }
            Row row;
            if (!row.read(c) || !c.done()) break;
            if (!count) {
                width=row.width;
                target=row.target;
            } else if (width!=row.width ||
                       !dev_streq(target.s,target.n,row.target.s,row.target.n)) break;
            values[count++]=row.value;
            ++lines;
            end=start=stop+1;
        }
    }
};

__global__ void scan_rows(const char* src, unsigned size, Rows* groups, unsigned n) {
    unsigned id=blockIdx.x*blockDim.x+threadIdx.x;
    if (id<n) groups[id].scan(src,size,id);
}
