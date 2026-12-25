// Everything an object can have that zig_ebpf reads. Compiled by tools/objects.sh.
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long long u64;
#define SEC(name) __attribute__((section(name), used))
#define __uint(name, val) int(*name)[val]
#define __type(name, val) typeof(val) *name
#define noinline __attribute__((noinline))

struct xdp_md {
    u32 data, data_end, data_meta, ingress_ifindex, rx_queue_index, egress_ifindex;
};

struct stat {
    u64 packets, bytes;
};

struct {
    __uint(type, 2); // array
    __uint(max_entries, 256);
    __type(key, u32);
    __type(value, struct stat);
} per_protocol SEC(".maps");

struct {
    __uint(type, 1); // hash
    __uint(max_entries, 1024);
    __uint(map_flags, 1);
    __uint(key_size, 8);
    __uint(value_size, 4);
} pairs SEC(".maps");

static void *(*bpf_map_lookup_elem)(void *map, const void *key) = (void *)1;
static long (*bpf_map_update_elem)(void *map, const void *key, const void *value, u64 flags) = (void *)2;
static long (*bpf_loop)(u32 n, void *fn, void *ctx, u64 flags) = (void *)181;

const volatile u32 limit = 64;
volatile u32 dropped;
volatile u64 seen = 1000;
static volatile u32 local_one = 7;

static noinline u32 fold(u32 x) {
    return (x & 0xffff) + (x >> 16);
}

static noinline u32 twice(u32 x) {
    return fold(x) + fold(x * 3);
}

static long step(u32 i, u32 *sum) {
    *sum += i;
    return 0;
}

SEC("xdp")
int count(struct xdp_md *ctx) {
    u8 *p = (u8 *)(long)ctx->data, *end = (u8 *)(long)ctx->data_end;
    if (p + 34 > end)
        return 1;
    u32 key = p[23];
    struct stat *s = bpf_map_lookup_elem(&per_protocol, &key);
    if (s) {
        __sync_fetch_and_add(&s->packets, 1);
        __sync_fetch_and_add(&s->bytes, end - p);
    }
    seen += 1;
    if (p[22] < limit) {
        dropped += 1;
        return 1;
    }
    u64 pair = *(u64 *)(p + 26);
    u32 one = twice(*(u32 *)(p + 26)) + local_one;
    bpf_map_update_elem(&pairs, &pair, &one, 0);
    return 2;
}

SEC("xdp")
int sum(struct xdp_md *ctx) {
    u32 total = 0;
    bpf_loop(10, step, &total, 0);
    return total + fold(0x10002);
}

char LICENSE[] SEC("license") = "GPL";
