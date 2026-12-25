// One CO-RE relocation of each kind and case against the types in target.c.
// Compiled by tools/objects.sh.
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long long u64;
#define SEC(name) __attribute__((section(name), used))
#define CORE __attribute__((preserve_access_index))
enum { OFFSET, SIZE, EXISTS, SIGNED, LSHIFT, RSHIFT };

struct inner {
    int a, b;
} CORE;

struct moved {
    int first;
    int second;
    struct inner in;
    int list[4];
    struct inner many[3];
    union {
        int u1;
        struct {
            short deep;
        };
    };
    int gone;
    u32 grows;
    int signed_grows;
    char *pointer;
    int to_pointer;
    u32 bits1 : 3;
    int bits2 : 17;
    u32 bits3 : 12;
    signed char sc;
    u64 wide;
    int tail[];
} CORE;

struct variant___two {
    long renamed;
} CORE;

struct variant {
    int original;
} CORE;

struct missing {
    int x;
} CORE;

enum colour { RED = 1, GREEN = 2, BLUE = 3 };
enum colour64 : unsigned long long { FAR = 0x100000000ull, NEAR = 5 };
enum lost { NOWHERE = 1 };
typedef struct moved moved_t;
typedef int (*callback)(int, struct inner *);
typedef int (*callback2)(int);

#define OFF(x) __builtin_preserve_field_info(x, OFFSET)
#define FIELD(x, k) __builtin_preserve_field_info(x, k)
#define TYPE(t, k) __builtin_preserve_type_info(*(typeof(t) *)0, k)
#define ID(t, k) __builtin_btf_type_id(*(typeof(t) *)0, k)
#define ENUM(t, v, k) __builtin_preserve_enum_value(*(typeof(t) *)v, k)

extern int dummy;
struct ctx {
    u64 out;
};
static volatile u64 result[80];

SEC("socket")
int offsets(struct moved *m) {
    result[0] = OFF(m->second);
    result[1] = OFF(m->in.b);
    result[2] = OFF(m->list[2]);
    result[3] = OFF(m->many[1].b);
    result[4] = OFF(m->deep);
    result[5] = OFF(m[2].second);
    result[6] = OFF(m->tail[5]);
    result[7] = OFF(m->pointer);
    result[8] = OFF(((struct variant___two *)m)->renamed);
    result[9] = OFF(((moved_t *)m)->first);
    result[10] = OFF(m->many[2]);
    return 0;
}

SEC("socket")
int fields(struct moved *m) {
    result[11] = FIELD(m->second, SIZE);
    result[12] = FIELD(m->grows, SIZE);
    result[13] = FIELD(m->second, EXISTS);
    result[14] = FIELD(m->gone, EXISTS);
    result[15] = FIELD(m->to_pointer, EXISTS);
    result[16] = FIELD(((struct missing *)m)->x, EXISTS);
    result[17] = FIELD(m->sc, SIGNED);
    result[18] = FIELD(m->grows, SIGNED);
    result[19] = FIELD(m->list, SIZE);
    result[20] = FIELD(m->list[3], EXISTS);
#define BITS(n, f)                                                                                                     \
    result[n] = FIELD(m->f, OFFSET);                                                                                   \
    result[n + 1] = FIELD(m->f, SIZE);                                                                                 \
    result[n + 2] = FIELD(m->f, SIGNED);                                                                               \
    result[n + 3] = FIELD(m->f, LSHIFT);                                                                               \
    result[n + 4] = FIELD(m->f, RSHIFT)
    BITS(21, bits1);
    BITS(26, bits2);
    BITS(31, bits3);
    BITS(36, sc);
    BITS(41, wide);
    return 0;
}

SEC("socket")
int types(void *ctx) {
    result[46] = TYPE(struct moved, 0);
    result[47] = TYPE(struct missing, 0);
    result[48] = TYPE(enum colour, 0);
    result[49] = TYPE(struct moved, 1);
    result[50] = TYPE(moved_t, 1);
    result[51] = TYPE(struct missing, 1);
    result[52] = TYPE(callback, 0);
    result[53] = TYPE(callback2, 0);
    result[54] = ID(struct inner, 1);
    result[55] = ID(struct missing, 1);
    result[56] = ID(struct inner, 0);
    return 0;
}

SEC("socket")
int enums(void *ctx) {
    result[60] = ENUM(enum colour, GREEN, 0);
    result[61] = ENUM(enum colour, GREEN, 1);
    result[62] = ENUM(enum colour, BLUE, 0);
    result[63] = ENUM(enum colour64, FAR, 1);
    result[64] = ENUM(enum colour64, NEAR, 1);
    result[65] = ENUM(enum lost, NOWHERE, 0);
    return 0;
}

SEC("socket")
int accesses(struct moved *m) {
    int x = m->second + m->in.b;
    m->first = 5;
    m->second = x;
    x += m->grows;
    x += m->list[1];
    return x + (m->pointer != 0);
}

SEC("socket")
int absent(struct moved *m) {
    int x = m->gone + m->signed_grows;
    result[70] = ENUM(enum colour, BLUE, 1);
    result[71] = OFF(((struct missing *)m)->x);
    return x;
}

char LICENSE[] SEC("license") = "GPL";
