/* A loop with an exclusive load and store, for a debugger that goes through it in steps.
   For AArch64: gcc -g -O0 -march=armv8-a -mno-outline-atomics. */
#include <stdio.h>

int main(void)
{
    static int count;
    for (int i = 0; i < 3; i++)
        __atomic_fetch_add(&count, 2, __ATOMIC_SEQ_CST);
    int seen = 6;
    __atomic_compare_exchange_n(&count, &seen, 40, 0, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST);
    printf("%d\n", count);
    return 0;
}
