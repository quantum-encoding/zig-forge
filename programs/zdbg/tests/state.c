/* Variables of many types, for the debugger to show. With an argument it crashes. */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum color { RED, GREEN = 5, BLUE };
enum { READ = 1, WRITE = 2, EXEC = 4 };
typedef enum { F_A = 1, F_B = 2, F_C = 4 } flags_t;
typedef unsigned long word;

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
static const char *const words[] = { "one", "two", "three" };
_Thread_local long mine = 77;

static int add(int a, int b) { return a + b; }

static int crash(struct node *n, int depth, word *seen)
{
    int local = depth * 2;
    char text[16] = "abc\n\"q\"";
    if (depth > 0)
        return crash(n->next ? n->next : n, depth - 1, seen) + local;
    seen[1] = 9;
    if (counter == 1000)
        *(volatile int *)8 = local + text[0];
    return local;
}

int main(int argc, char **argv)
{
    struct node b = { .name = "second", .at = { -3, 4 }, .weight = 0.1, .color = BLUE, .flags = F_A | F_C };
    struct node a = { .name = "first", .next = &b, .at = { 1, 2 }, .inner = -7, .wide = 1L << 40, .n.f = 1.5f,
                      .weight = 1e100, .call = add, .color = GREEN, .flags = F_B, .tag = "tag" };
    struct bits bits = { 5, -9, 0x123456789aUL };
    int table[3][4] = { { 1, 2, 3, 4 }, { 5, 6, 7, 8 }, { 9, 10, 11, 12 } };
    long many[300] = { 1, 2, 3 };
    int length = argc + 4;
    int vla[length];
    unsigned char byte = 200;
    char letter = 'z';
    _Bool yes = 1;
    long double precise = 2.25L;
    struct point *nowhere = NULL;
    word seen[2] = { 3, 4 };
    for (int i = 0; i < length; i++)
        vla[i] = add(i, i);
    many[299] = 5;
    if (argc > 1)
        counter = atoi(argv[1]);
    int r = crash(&a, 3, seen);
    printf("%d %d %s %ld\n", r, vla[2], words[1], mine);
    (void)bits; (void)table; (void)byte; (void)letter; (void)yes; (void)precise; (void)nowhere;
    return r;
}
