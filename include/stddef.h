#ifndef _GPUCC_STDDEF_H
#define _GPUCC_STDDEF_H

typedef unsigned long size_t;
typedef long ptrdiff_t;
#if !defined(__cplusplus) && !defined(__wchar_t_defined)
#define __wchar_t_defined 1
typedef __WCHAR_TYPE__ wchar_t;
#endif
typedef struct {
    long long __ll;
    long double __ld;
} max_align_t;

#ifndef NULL
#ifdef __cplusplus
#define NULL __null
#else
#define NULL ((void *)0)
#endif
#endif

#define offsetof(type, member) __builtin_offsetof(type, member)

#endif
