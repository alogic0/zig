#include "abi-sysv.h"
struct pair gp(struct pair x) { x.x += x.y; return x; }
struct mixed both(struct mixed x) { x.i += 1; x.f += 0.5; return x; }
#ifndef SDK_C_REGISTER_PAIR_ONLY
struct big stack(struct big x, long n) { x.a += n; x.c -= x.b; return x; }
long exhausted(long a,long b,long c,long d,long e,long f,struct mixed m) {
#ifdef SDK_C_DEFAULT_ABI
    return a + b + c + d + e + f + m.i + (m.f == 2.0 ? 2 : 0);
#else
    return a + b + c + d + e + f + m.i + (long)m.f;
#endif
}
double collect(int mode, ...) {
    __builtin_va_list ap, copy;
    __builtin_va_start(ap,mode);
    int total = __builtin_va_arg(ap,int);
    double fp = __builtin_va_arg(ap,double);
    __builtin_va_copy(copy,ap);
    total += __builtin_va_arg(copy,int);
    __builtin_va_end(copy);
    __builtin_va_end(ap);
    return total + fp;
}
#endif
