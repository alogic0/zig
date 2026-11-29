#include "abi-sysv.h"
int check(void) {
    struct pair p = {3,4};
    struct mixed m = {8, 1.5};
#ifdef SDK_C_REGISTER_PAIR_ONLY
    p=gp(p); m=both(m);
    return p.x!=7 || p.y!=4 || m.i!=9 || m.f!=2.0;
#else
    struct big b = {5,3,9};
    p=gp(p); m=both(m); b=stack(b,7);
    if (p.x!=7 || p.y!=4 || m.i!=9 || m.f!=2.0) return 1;
    if (b.a!=12 || b.b!=3 || b.c!=6) return 2;
    if (exhausted(1,2,3,4,5,6,m)!=32) return 3;
    signed char promoted = -2;
    float fp = 3.5f;
    return collect(1,promoted,fp,7) != 8.5;
#endif
}
