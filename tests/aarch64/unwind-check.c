#include <unwind.h>
#include <stdint.h>
extern int middle(int), outer(int);
static unsigned seen;
static _Unwind_Reason_Code frame(struct _Unwind_Context *ctx, void *arg) {
    uintptr_t pc = _Unwind_GetRegionStart(ctx);
    if (pc == (uintptr_t)middle) seen |= 1;
    if (pc == (uintptr_t)outer) seen |= 2;
    return _URC_NO_REASON;
}
int capture(int n) {
    _Unwind_Backtrace(frame, 0);
    return n;
}
int main(void) { return outer(7) != 15 || seen != 3; }
