#pragma once

// Scalar read-modify-write builtins. The exclusive loop stays in one IR
// operation so spilling and scheduling cannot split the reservation.
struct A64Rmw {
    enum Op : uint8_t { None, Add, Sub, And, Or, Xor, Nand, Swap, CasVal, CasBool, Compare };
    enum Family : uint8_t { Gnu, Legacy, C11 };
    Op op;
    bool after;
    Family family;

    __device__ static A64Rmw find(uint64_t h) {
        if (h == decl_fnv1a_cstr("__c11_atomic_fetch_add")) return {Add,false,C11};
        if (h == decl_fnv1a_cstr("__c11_atomic_fetch_sub")) return {Sub,false,C11};
#define GPUCC_RMW(name, kind) \
        if (h == decl_fnv1a_cstr("__atomic_fetch_" name)) return {kind,false,Gnu}; \
        if (h == decl_fnv1a_cstr("__atomic_" name "_fetch")) return {kind,true,Gnu}; \
        if (h == decl_fnv1a_cstr("__sync_fetch_and_" name)) return {kind,false,Legacy}; \
        if (h == decl_fnv1a_cstr("__sync_" name "_and_fetch")) return {kind,true,Legacy};
        GPUCC_RMW("add",Add)
        GPUCC_RMW("sub",Sub)
        GPUCC_RMW("and",And)
        GPUCC_RMW("or",Or)
        GPUCC_RMW("xor",Xor)
        GPUCC_RMW("nand",Nand)
#undef GPUCC_RMW
        if (h == decl_fnv1a_cstr("__atomic_exchange_n")) return {Swap,false,Gnu};
        if (h == decl_fnv1a_cstr("__atomic_compare_exchange_n")) return {Compare,false,Gnu};
        if (h == decl_fnv1a_cstr("__sync_lock_test_and_set")) return {Swap,false,Legacy};
        if (h == decl_fnv1a_cstr("__sync_val_compare_and_swap")) return {CasVal,false,Legacy};
        if (h == decl_fnv1a_cstr("__sync_bool_compare_and_swap")) return {CasBool,false,Legacy};
        return {};
    }

    enum Order : unsigned { Relaxed, Consume, Acquire, Release, AcqRel, SeqCst };
    enum Flag : unsigned { LoadAcquire=1, StoreRelease=2, ReturnNew=4, Lse=8 };

    __device__ static unsigned ordering(unsigned success, unsigned failure=Relaxed) {
        // Consume uses acquire. A failed CAS only performs a load, so its
        // order can require acquire but never release.
        return ((failure || (success && success!=Release)) ? LoadAcquire : 0) |
               (success>=Release ? StoreRelease : 0);
    }

    template<class Emitter>
    __device__ static void lower(Emitter& a, unsigned op, unsigned width, unsigned flags) {
        unsigned size = width==8 ? 3 : width==4 ? 2 : width==2 ? 1 : 0;
        unsigned field = size<<30;
        bool lse = flags & Lse;
        // x3 = address, x8 = operand, x10 = expected value or pointer.
        unsigned load = field | 0x085f7c6c | ((flags&LoadAcquire) ? 0x8000 : 0); // ld[a]xr x12,[x3]
        unsigned store = field | 0x080b7c68 | ((flags&StoreRelease) ? 0x8000 : 0); // st[l]xr w11,x8,[x3]
        if (op >= CasVal) {
            const unsigned extend[] = {0x53001d4d,0x53003d4d,0x2a0a03ed,0xaa0a03ed};
            a.emit(op==Compare ? field | 0x3940014d : extend[size]); // expected -> x13
            if (lse) {
                // CAS returns the old object in the expected register.
                if (op!=CasVal) a.emit(0xaa0d03ec); // mov x12,x13
                a.emit(field | 0x08ad7c68 | (flags&LoadAcquire ? 1u<<22 : 0) |
                       (flags&StoreRelease ? 1u<<15 : 0));
                if (op==CasVal) a.emit(0xaa0d03e8);
                else {
                    a.emit(0xeb0d019f);
                    a.emit(0x1a9f17e8); // cset w8,eq
                    if (op==Compare) {
                        a.emit(0x54000040); // b.eq done
                        a.emit(field | 0x3900014d); // str x13,[x10]
                    }
                }
                return;
            }
            a.emit(load);
            a.emit(0xeb0d019f); // cmp x12,x13
            a.emit(0x540000a1); // b.ne mismatch
            a.emit(store);
            a.emit(0x35ffff8b); // cbnz w11,retry
            a.emit(0x52800028); // true
            a.emit(op==Compare ? 0x14000004 : 0x14000003);
            a.emit(0xd5033f5f); // mismatch: clrex
            if (op==Compare) a.emit(field | 0x3900014c); // str x12,[x10]
            a.emit(0x52800008); // false
            if (op==CasVal) a.emit(0xaa0c03e8);
        } else {
            const unsigned alu[] = {0,0x8b080189,0xcb080189,0x8a080189,0xaa080189,0xca080189,0x8a080189,0xaa0803e9};
            // LSE has no NAND. Keep its AND and inversion in the exclusive loop.
            if (lse && op!=Nand) {
                // LDADD, LDCLR, LDSET, LDEOR and SWP. Keep the original
                // operand in x8 to compute the post-update result.
                const unsigned kind[] = {0,0,0,1,3,2,0,8};
                if (op==Sub) a.emit(0xcb0803e9); // neg x9,x8
                if (op==And) a.emit(0xaa2803e9); // mvn x9,x8
                unsigned src = op==Sub || op==And ? 9 : 8;
                a.emit(field | 0x3820006c | (flags&LoadAcquire ? 1u<<23 : 0) | (flags&StoreRelease ? 1u<<22 : 0) |
                       src<<16 | kind[op]<<12);
                if (flags&ReturnNew) a.emit(alu[op]);
            } else {
                a.emit(load);
                a.emit(alu[op]); // x9 = x12 op x8
                if (op==Nand) a.emit(0xaa2903e9); // mvn x9,x9
                a.emit(store | 1); // st[l]xr w11,x9,[x3]
                a.emit(op==Nand ? 0x35ffff8b : 0x35ffffab); // cbnz w11,retry
            }
            a.emit(flags&ReturnNew ? 0xaa0903e8 : 0xaa0c03e8);
        }
    }
};
