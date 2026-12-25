// One program for each way to attach, for tools/live.zig. Those on the network drop UDP to one
// port each; the others report a system call of one process. Compiled by tools/objects.sh.
typedef unsigned char u8;
typedef unsigned short u16;
typedef unsigned int u32;
typedef unsigned long long u64;
#define SEC(name) __attribute__((section(name), used))
#define __uint(name, val) int(*name)[val]
#define __type(name, val) typeof(val) *name
#define CORE __attribute__((preserve_access_index))

struct xdp_md {
    u32 data, data_end;
};
struct __sk_buff {
    u32 before[19], data, data_end;
};
struct bpf_sock_addr {
    u32 user_family, user_ip4, user_ip6[4], user_port;
};
struct pt_regs {
    unsigned long di, ax;
} CORE;
struct task_struct {
    int tgid;
} CORE;

struct event {
    u32 kind, pid;
    u64 value;
};

struct {
    __uint(type, 27); // ring buffer
    __uint(max_entries, 4096);
} events SEC(".maps");

struct {
    __uint(type, 6); // array with a value for each CPU
    __uint(max_entries, 8);
    __type(key, u32);
    __type(value, u64);
} dropped SEC(".maps");

static void *(*bpf_map_lookup_elem)(void *map, const void *key) = (void *)1;
static u64 (*bpf_get_current_pid_tgid)(void) = (void *)14;
static u64 (*bpf_get_current_task)(void) = (void *)35;
static long (*bpf_probe_read_kernel)(void *dst, u32 size, const void *from) = (void *)113;
static long (*bpf_skb_load_bytes)(const void *skb, u32 at, void *to, u32 len) = (void *)26;
static void *(*bpf_ringbuf_reserve)(void *map, u64 size, u64 flags) = (void *)131;
static void (*bpf_ringbuf_submit)(void *data, u64 flags) = (void *)132;

const volatile u32 watched = 0;

static __attribute__((always_inline)) void count(u32 what) {
    u64 *n = bpf_map_lookup_elem(&dropped, &what);
    if (n)
        *n += 1;
}

// The destination port of IPv4 UDP behind an Ethernet header, else 0.
static __attribute__((always_inline)) u32 port(u32 start, u32 finish) {
    u8 *p = (u8 *)(long)start, *end = (u8 *)(long)finish;
    if (p + 42 > end || p[12] != 8 || p[13] != 0 || p[14] != 0x45 || p[23] != 17)
        return 0;
    return p[36] << 8 | p[37];
}

SEC("xdp")
int on_xdp(struct xdp_md *ctx) {
    if (port(ctx->data, ctx->data_end) != 9999)
        return 2;
    count(0);
    return 1;
}

SEC("tcx/ingress")
int on_ingress(struct __sk_buff *ctx) {
    if (port(ctx->data, ctx->data_end) != 9998)
        return -1;
    count(1);
    return 2;
}

SEC("tcx/egress")
int on_egress(struct __sk_buff *ctx) {
    if (port(ctx->data, ctx->data_end) != 9997)
        return -1;
    count(2);
    return 2;
}

SEC("tc")
int on_tc(struct __sk_buff *ctx) {
    if (port(ctx->data, ctx->data_end) != 9996)
        return 0;
    count(3);
    return 2;
}

SEC("cgroup_skb/egress")
int on_cgroup(struct __sk_buff *ctx) {
    u8 p[24];
    if (bpf_skb_load_bytes(ctx, 0, p, sizeof(p)) || p[0] != 0x45 || p[9] != 17 || (p[22] << 8 | p[23]) != 9995)
        return 1;
    count(4);
    return 0;
}

SEC("cgroup/connect4")
int on_connect(struct bpf_sock_addr *ctx) {
    return ctx->user_port != __builtin_bswap16(9994);
}

static __attribute__((always_inline)) void say(u32 kind, u64 value) {
    u32 pid = bpf_get_current_pid_tgid() >> 32;
    if (pid != watched)
        return;
    struct event *e = bpf_ringbuf_reserve(&events, sizeof(*e), 0);
    if (!e)
        return;
    e->kind = kind;
    e->pid = pid;
    e->value = value;
    bpf_ringbuf_submit(e, 0);
}

struct sys_enter {
    u64 common;
    long number;
    u64 args[6];
};

SEC("tracepoint/syscalls/sys_enter_getpgid")
int on_tracepoint(struct sys_enter *ctx) {
    say(1, ctx->args[0]);
    return 0;
}

SEC("raw_tp/sys_enter")
int on_raw(u64 *ctx) {
    if (ctx[1] != 121)
        return 0;
    // Through the kernel's own types.
    struct task_struct *task = (void *)bpf_get_current_task();
    int tgid = 0;
    bpf_probe_read_kernel(&tgid, sizeof(tgid), &task->tgid);
    say(2, tgid);
    return 0;
}

SEC("kprobe/__x64_sys_getpgid")
int on_entry(struct pt_regs *ctx) {
    struct pt_regs *regs = (void *)ctx->di;
    u64 first = 0;
    bpf_probe_read_kernel(&first, sizeof(first), &regs->di);
    say(3, first);
    return 0;
}

SEC("kretprobe/__x64_sys_getpgid")
int on_return(struct pt_regs *ctx) {
    say(4, ctx->ax);
    return 0;
}

char LICENSE[] SEC("license") = "GPL";
