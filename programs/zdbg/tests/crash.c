/* A small program without a C library that crashes, for tests of core files. */
#if defined(__x86_64__)
__asm__(".globl _start\n_start: .cfi_startproc\n .cfi_undefined rip\n xor %ebp,%ebp\n and $-16,%rsp\n call begin\n .cfi_endproc\n");
#else
__asm__(".globl _start\n_start: .cfi_startproc\n .cfi_undefined x30\n mov x29,#0\n mov x30,#0\n bl begin\n .cfi_endproc\n");
#endif

enum color { RED, GREEN = 5, BLUE };
typedef enum { F_A = 1, F_B = 2, F_C = 4 } flags_t;
struct point { int x, y; };
struct bits { unsigned a : 3; int b : 5; unsigned long c : 40; };
union number { int i; float f; unsigned char raw[4]; };
struct node {
    const char *name;
    struct node *next;
    struct point at;
    struct { short inner; long wide; };
    union number n;
    double weight;
    int (*call)(int, int);
    enum color color;
    flags_t flags;
    char tag[8];
};

int counter = 42;
static volatile int sink;

__attribute__((noinline)) static int add(int a, int b) { return a + b + sink; }

static inline int twice(int v)
{
    int doubled = v * 2;
    sink = doubled;
    return doubled;
}

__attribute__((noinline)) static int walk(const struct node *n, int depth, unsigned long key)
{
    int local = twice(depth);
    if (n->next) {
        char text[16] = "abc\n\"q\"";
        sink = text[depth & 7];
        return walk(n->next, depth + 1, key * 3) + local;
    }
    sink = *(volatile int *)(key & 8);
    return local;
}

__attribute__((noinline, used)) static void begin(void)
{
    struct node b = { .name = "second", .at = { -3, 4 }, .weight = 0.1, .color = BLUE, .flags = F_A | F_C };
    struct node a = { .name = "first", .next = &b, .at = { 1, 2 }, .inner = -7, .wide = 1L << 40, .n.f = 1.5f,
                      .weight = 1e100, .call = add, .color = GREEN, .flags = F_B, .tag = "tag" };
    struct bits bits = { 5, -9, 0x123456789aUL };
    int table[3][4] = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 } };
    long many[40] = { 1, 2, 3 };
    int length = add(2, 3);
    int vla[length];
    unsigned char byte = 200;
    char letter = 'z';
    _Bool yes = 1;
    for (int i = 0; i < length; i++)
        vla[i] = add(i, i);
    many[39] = vla[2];
    int r = walk(&a, 3, 10);
    sink = r + bits.b + table[1][1] + byte + letter + yes + (int)many[39];
    for (;;)
        ;
}

#ifdef __aarch64__
/* GCC calls it, and there is no library. */
__attribute__((optimize("no-tree-loop-distribute-patterns"))) void *memset(void *p, int c, unsigned long n)
{
    for (char *q = p; n > 0; n--)
        *q++ = c;
    return p;
}
#endif
