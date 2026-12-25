// The types of another kernel, as far as core.bpf.c is concerned.
typedef unsigned int u32;
typedef unsigned long long u64;

struct inner {
    long before;
    int b, a;
};

struct moved {
    char *pointer;
    long inserted;
    int second, first;
    struct inner many[5];
    struct {
        union {
            short deep;
            long u1;
        };
    };
    struct inner in;
    int list[4];
    u64 grows;
    long signed_grows;
    char *to_pointer;
    u32 pad : 9;
    u32 bits1 : 5;
    int bits2 : 20;
    u64 bits3 : 14;
    signed char sc;
    u32 wide;
    int tail[];
};

struct variant {
    int other;
    long renamed;
};

enum colour { GREEN = 7, RED = -1 };
enum colour64 : unsigned long long { FAR = 0x300000000ull, NEAR = 6 };
typedef struct moved moved_t;
typedef int (*callback)(int, struct inner *);
typedef int (*callback2)(int, int);

struct moved moved;
struct variant variant;
enum colour colour;
enum colour64 colour64;
moved_t moved_too;
callback cb;
callback2 cb2;
