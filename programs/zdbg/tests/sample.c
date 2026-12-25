/* A program with inlining, recursion, tail calls, frames of many shapes and variables of many
   types. Written for these tests. */
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum color { RED, GREEN = 5, BLUE = -3 };

union number {
    int32_t i;
    float f;
    unsigned char raw[4];
};

struct point {
    int x, y;
};

struct shape {
    const char *name;
    struct point corners[4];
    enum color color;
    unsigned solid : 1;
    signed depth : 5;
    unsigned layer : 10;
    union number weight;
    struct shape *next;
    int (*area)(const struct shape *);
};

typedef struct shape shape_t;

int global_counter = 7;
static double static_ratio = 0.5;
const char *const banner = "sample";
int matrix[2][3] = {{1, 2, 3}, {4, 5, 6}};
_Thread_local int per_thread = 11;

static inline __attribute__((always_inline)) int square(int v)
{
    int r = v * v;
    global_counter += r & 1;
    return r;
}

static inline __attribute__((always_inline)) int sum_of_squares(int a, int b)
{
    return square(a) +
           square(b + global_counter);
}

__attribute__((noinline)) static int area(const shape_t *s)
{
    int w = abs(s->corners[2].x - s->corners[0].x);
    int h = abs(s->corners[2].y - s->corners[0].y);
    return w * h + sum_of_squares(w, h);
}

__attribute__((noinline)) static long recurse(int n, long total)
{
    volatile char pad[48];
    pad[n % 48] = (char)n;
    if (n == 0)
        return total + pad[0];
    long r = recurse(n - 1, total + n);
    return r + pad[n % 48] - n % 128;
}

__attribute__((noinline)) static int variadic(int count, ...)
{
    va_list ap;
    int total = 0;
    va_start(ap, count);
    for (int i = 0; i < count; i++)
        total += va_arg(ap, int);
    va_end(ap);
    return total;
}

__attribute__((noinline)) static double floats(float a, double b, long double c)
{
    double mixed = a * b + (double)c;
    static_ratio += mixed;
    return static_ratio;
}

__attribute__((noinline)) static int dynamic_frame(int n)
{
    int *v = __builtin_alloca((size_t)n * sizeof *v);
    int total = 0;
    for (int i = 0; i < n; i++)
        v[i] = sum_of_squares(i, n);
    for (int i = 0; i < n; i++) {
        int shadow = v[i];
        total += shadow;
    }
    return total;
}

__attribute__((noinline)) static int compare(const void *a, const void *b)
{
    int x = *(const int *)a, y = *(const int *)b;
    return x < y ? -1 : x > y;
}

__attribute__((noinline)) void crash(int *where)
{
    *where = 42;
}

int main(int argc, char **argv)
{
    shape_t box = {.name = "box", .corners = {{0, 0}, {4, 0}, {4, 3}, {0, 3}}, .color = GREEN, .solid = 1, .depth = -4, .layer = 513, .weight = {.f = 1.5f}, .next = 0, .area = area};
    int numbers[] = {5, 3, 9, -1, 0};
    uint64_t big = 0xfedcba9876543210u;
    signed char small = -5;

    box.next = &box;
    qsort(numbers, 5, sizeof numbers[0], compare);
    printf("%d %ld %d %.2f %d %d\n", box.area(&box), recurse(20, 0), variadic(3, 1, 2, 3), floats(1.5f, 2.0, 3.0L), dynamic_frame(argc + 5), numbers[0]);
    printf("%s %d %d %llx %d\n", banner, matrix[1][2], per_thread, (unsigned long long)big, small);
    if (argc > 1 && strcmp(argv[1], "crash") == 0)
        crash(NULL);
    return 0;
}
