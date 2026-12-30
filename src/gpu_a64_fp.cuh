#pragma once

// AAPCS64 ELF passes one binary128 scalar in q0 and returns it there.
// TID_F80 describes 16-byte long double storage on this target. It is
// intentionally still rejected by the shared expression and call paths.
__device__ inline bool a64_quad_unary(const TuEnv& env, const TypeRec& ft) {
    return (env.compile_flags & CF_AARCH64) && !(env.compile_flags & CF_A64_COFF) &&
           ft.kind==TY_FUNC && ft.base==TID_F80 && !ft.is_variadic && ft.members_count==1 &&
           ft.members_start<env.num_params && ft.members_start<env.max_params &&
           env.params[ft.members_start].type_id==TID_F80;
}

// Scalar operations on binary16/binary32/binary64. Earlier arguments are reloaded
// in reverse order, leaving the final argument (and result) in h0/s0/d0.
struct A64Fp {
    enum Op : uint8_t {
        None, Abs, Sqrt, Lrint, Ceil, Floor, Trunc, Rint, Min, Max, CopySign, Fma,
        Ldexp, Neg, FromSigned, FromUnsigned, ToSigned, ToUnsigned, ToHalf, HalfToDouble
    };
    Op op;
    bool single, builtin;

    __device__ static A64Fp find(uint64_t h) {
#define GPUCC_FP(name, kind) \
        if (h==decl_fnv1a_cstr(name)) return {kind,false,false}; \
        if (h==decl_fnv1a_cstr(name "f")) return {kind,true,false}; \
        if (h==decl_fnv1a_cstr("__builtin_" name)) return {kind,false,true}; \
        if (h==decl_fnv1a_cstr("__builtin_" name "f")) return {kind,true,true};
        GPUCC_FP("sqrt", Sqrt)
        GPUCC_FP("fabs", Abs)
        GPUCC_FP("lrint", Lrint)
        GPUCC_FP("ceil", Ceil)
        GPUCC_FP("floor", Floor)
        GPUCC_FP("trunc", Trunc)
        GPUCC_FP("rint", Rint)
        GPUCC_FP("fmin", Min)
        GPUCC_FP("fmax", Max)
        GPUCC_FP("copysign", CopySign)
        GPUCC_FP("fma", Fma)
#undef GPUCC_FP
        if (h==decl_fnv1a_cstr("ldexp")) return {Ldexp,false,false};
        if (h==decl_fnv1a_cstr("ldexpf")) return {Ldexp,true,false};
        return {};
    }

    __device__ unsigned arity() const {
        return op==Fma ? 3 : (op==Min || op==Max || op==CopySign || op==Ldexp) ? 2 : 1;
    }

    template<class Emitter>
    __device__ static void lower(Emitter& a, unsigned op, bool single, bool wide) {
        unsigned fp = single ? 0 : 0x400000;
        unsigned integer = wide ? 0x80000000u : 0;
        switch (op) {
        case Abs:   a.emit(0x1e20c000 | fp); break; // fabs
        case Neg:   a.emit(0x1e214000 | fp); break; // fneg
        case Sqrt:  a.emit(0x1e21c000 | fp); break; // fsqrt
        case Ceil:  a.emit(0x1e24c000 | fp); break; // frintp
        case Floor: a.emit(0x1e254000 | fp); break; // frintm
        case Trunc: a.emit(0x1e25c000 | fp); break; // frintz
        case Lrint: case Rint:
            a.emit(0x1e274000 | fp); // frintx uses FPCR and raises inexact
            if (op==Lrint) a.emit(0x9e380008 | fp); // fcvtzs x8,s0/d0
            break;
        case Min: a.emit(0x1e207820 | fp); break; // fminnm s0,s1,s0
        case Max: a.emit(0x1e206820 | fp); break; // fmaxnm s0,s1,s0
        case Fma: a.emit(0x1f010040 | fp); break; // fmadd s0,s2,s1,s0
        case CopySign:
            // Keep only the sign of the second argument. Integer bitfield
            // insertion copies the payload without quieting a signaling NaN.
            a.emit(single ? 0x1e260029 : 0x9e660029); // fmov w9,s1
            a.emit(single ? 0x1e26000c : 0x9e66000c); // fmov w12,s0
            a.emit(single ? 0x3300792c : 0xb340f92c); // bfxil w12,w9,0,31 (or 63)
            a.emit(single ? 0x1e270180 : 0x9e670180); // fmov s0,w12
            break;
        // Baseline AArch64 FCVT supports half conversions without FP16
        // arithmetic. Never route a double through single precision.
        case ToHalf: a.emit(0x1e23c000 | fp); break; // fcvt h0,s0/d0
        case HalfToDouble: a.emit(0x1ee2c000); break; // fcvt d0,h0
        case FromSigned:   a.emit(0x1e220100 | fp | integer); break; // scvtf s0,w8
        case FromUnsigned: a.emit(0x1e230100 | fp | integer); break; // ucvtf s0,w8
        case ToSigned:     a.emit(0x1e380008 | fp | integer); break; // fcvtzs w8,s0
        case ToUnsigned:   a.emit(0x1e390008 | fp | integer); break; // fcvtzu w8,s0
        default: a.error=-102; break;
        }
    }
};
