// guardian_shield.bpf.c
// Guardian Shield v9 - BPF-LSM kernel-level filesystem + memory enforcement.
//
// This single translation unit produces ONE BPF object containing three
// cooperating concerns that share maps:
//
//   1. Process-tree tracker (tp_btf: exec / fork / exit, lsm/task_alloc) ->
//      agent_pids map. Identity is a PID-tree tag, NOT bpf_get_current_comm
//      (comm is a forgeable 15-char label). A process is tagged when it execs a
//      known launcher, recognised by the executable's own name or by the name
//      it was invoked as. The tag is inherited by fork and kept across exec.
//      Exempt and trusted programs lift it only for their own process image.
//
//   2. Filesystem enforcement (lsm/path_* + lsm/file_open). The absolute path
//      is rebuilt from the dentry and matched against an LPM trie. The rebuild
//      crosses mount points, ignores chroot, and has no length or depth at
//      which it silently gives up. Files reached through a mount outside the
//      host mount namespace are also matched by filesystem and path inside that
//      filesystem, so a bind mount cannot rename a guarded file.
//
//   3. Memory / kernel / privilege enforcement: ptrace, raw memory and block
//      devices, module and kexec loading, bpf(), capabilities, mounts.
//
//   4. Egress and daemon sockets: connect, sendmsg with a destination, and
//      unix-socket connections to daemons that act as root on request.
//
// Enforcement is gated by a runtime config map: the loader populates all
// policy maps FIRST, then flips `ready`, so no hook enforces against an empty
// policy during load (fail-safe ordering).
//
// Compile: clang -O2 -g -target bpf -mcpu=v3 -c guardian_shield.bpf.c -o guardian_shield.bpf.o

#include "vmlinux.h"
#include <bpf/bpf_helpers.h>
#include <bpf/bpf_tracing.h>
#include <bpf/bpf_core_read.h>
#include <bpf/bpf_endian.h>

char LICENSE[] SEC("license") = "GPL";

// ===================================================================
// CONSTANTS (vmlinux.h does not provide UAPI constants)
// ===================================================================

// MAX_PATH_LEN is 128 (power of two - required for the & (MAX_PATH_LEN-1) mask
// on variable-offset writes into the per-CPU recon_buf). A protected prefix
// always sits at the START of the reconstructed path, so 128 bytes hold prefix
// + boundary char for matching; the rest of a longer path is not needed.
#define MAX_PATH_LEN        128
#define MAX_COMPONENT_LEN   256    // power of two above NAME_MAX (255)
#define KEPT_COMPONENTS     64     // power of two: index masking for verifier
#define MAX_WALK            8192   // components + mount crossings before giving up
#define MAX_POLICY_ENTRIES  4096
#define EXEC_NAME_BUF       1024
#define MAX_ENV_READS       16384
#define MAX_EXE_NAME        64
#define MAX_EXE_PATH        256
#define MAX_AGENT_PIDS      65536

#define EPERM   1
#define EAGAIN  11
#define EACCES  13

#define O_WRONLY 00000001
#define O_RDWR   00000002
#define O_ACCMODE 00000003
#define O_CREAT  00000100
#define O_TRUNC  00001000

#define S_IFMT  0170000
#define S_IFCHR 0020000
#define S_IFBLK 0060000
#define S_ISUID 0004000
#define S_ISGID 0002000
#define S_ISCHR(m) (((m) & S_IFMT) == S_IFCHR)
#define S_ISBLK(m) (((m) & S_IFMT) == S_IFBLK)

// Kernel internal dev_t encoding (include/linux/kdev_t.h)
#define MINORBITS 20
#define MINORMASK ((1U << MINORBITS) - 1)
#define GS_MAJOR(dev) ((unsigned int)((dev) >> MINORBITS))
#define GS_MINOR(dev) ((unsigned int)((dev) & MINORMASK))

#define MEM_MAJOR 1
#define MEM_MINOR 1     // /dev/mem
#define KMEM_MINOR 2    // /dev/kmem
#define PORT_MINOR 4    // /dev/port
#define LOOP_MAJOR 7    // loop devices: opening one exposes no file the caller
                        // could not already open

#define RENAME_EXCHANGE (1 << 1)
#define TMPFS_MAGIC     0x01021994
#define CLONE_THREAD    0x00010000

// ptrace_access_check mode bits (include/linux/ptrace.h)
#define PTRACE_MODE_ATTACH  0x02
#define PTRACE_MODE_NOAUDIT 0x04

// Socket address families (not in vmlinux.h)
#define AF_UNSPEC 0
#define AF_INET   2
#define AF_INET6 10

// Dangerous capabilities (uapi/linux/capability.h)
#define CAP_DAC_OVERRIDE     1
#define CAP_DAC_READ_SEARCH  2
#define CAP_SETGID           6
#define CAP_SETUID           7
#define CAP_NET_ADMIN       12
#define CAP_NET_RAW         13
#define CAP_SYS_MODULE      16
#define CAP_SYS_RAWIO       17
#define CAP_SYS_PTRACE      19
#define CAP_SYS_ADMIN       21
#define CAP_SYS_BOOT        22
#define CAP_BPF             39   // load BPF progs/maps (kernel >= 5.8)

// kernel_read_file_id and kernel_load_data_id use the same numbers. The
// compressed-module id only exists on newer kernels, so it is given by value.
#define KLOAD_MODULE            2
#define KLOAD_KEXEC_IMAGE       3
#define KLOAD_KEXEC_INITRAMFS   4
#define KLOAD_MODULE_COMPRESSED 7
#define KLOAD_FROM_MEMORY       0x100   // aux flag: buffer, not a file

// The struct mount around a struct vfsmount. The offset is a CO-RE relocation, so
// it is taken from the kernel the object is loaded into, not the one it was
// compiled against.
static __always_inline struct mount *mount_of(struct vfsmount *v)
{
    return (struct mount *)((char *)v - bpf_core_field_offset(struct mount, mnt));
}

// ===================================================================
// PROCESS-TREE TAGGING
// ===================================================================

#define TAG_AGENT   1   // AI-agent subtree (restricted in agent-containment mode)
#define TAG_EXEMPT  2   // explicitly exempt (overrides inherited AGENT)
#define TAG_TRUSTED 3   // fully trusted (loader + allowlisted tools). The ONLY
                        // tag NOT restricted under hardening_mode; may call bpf().
#define TAG_TAINTED 4   // build-tool subtree (npm/pip/cargo/... and everything it
                        // spawns). Denied READ of the credential AssetMap - the
                        // supply-chain credential-harvest block. Inherited+sticky.

struct proc_tag {
    __u8  tag;         // TAG_AGENT | TAG_EXEMPT | TAG_TRUSTED | TAG_TAINTED
    __u8  base;        // tag in force again once an EXEMPT image is replaced;
                       // 0 when the process was not confined
    __u32 root_tgid;   // tgid of the subtree root that was first tagged
    __u64 since_ns;    // when tagged (monotonic)
};

// ===================================================================
// EVENTS
// ===================================================================

enum event_type {
    EV_UNLINK = 1,
    EV_RENAME = 2,
    EV_CHMOD = 3,
    EV_TRUNCATE = 4,
    EV_LINK = 5,
    EV_SYMLINK = 6,
    EV_MKDIR = 7,
    EV_RMDIR = 8,
    EV_OPEN_WRITE = 9,
    EV_CREATE = 10,    // new-file creation (path_mknod)
    EV_CRED_READ = 11, // tainted/agent open of a credential AssetMap path
    EV_TAINTED_CONNECT = 12, // tainted/agent connect() to a non-allowlisted dest
    EV_CHOWN = 13,
    EV_PTRACE = 20,
    EV_DEV_MEM = 21,
    EV_MODULE_LOAD = 22,
    EV_CAPABILITY = 23,
    EV_MOUNT = 24,
    EV_BPF = 25,       // bpf() syscall blocked (anti-tamper, hardening mode)
    EV_PRIV_SOCKET = 26, // agent/tainted connect() to a privileged daemon socket
    EV_EXEMPT_REFUSED = 27, // allowlisted program started in a way that lets the
                       // caller run its own code inside it; stays confined
    EV_SIGNAL = 29,
    EV_FORK_REFUSED = 28, // tag table full: a child could not have been tagged
};

struct violation_event {
    __u64 timestamp;
    __u32 pid;         // tgid
    __u32 tid;         // thread pid
    __u32 uid;
    __u32 gid;
    __u32 target_pid;  // ptrace target / mount / etc.
    __u32 aux;         // capability number, dev minor, etc.
    __u8  event_type;
    __u8  tag;         // acting process tag
    __u8  enforced;    // 1 = blocked, 0 = log-only
    __u8  _pad;
    char  comm[16];    // advisory only (NOT used for identity)
    char  path[MAX_PATH_LEN];
    char  target_path[MAX_PATH_LEN];
};

struct exec_event {
    __u32 pid;         // tgid
    __u32 tag;
    char  filename[MAX_EXE_PATH];
};

// ===================================================================
// MAPS
// ===================================================================

struct {
    __uint(type, BPF_MAP_TYPE_RINGBUF);
    __uint(max_entries, 256 * 1024);
} violation_events SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_RINGBUF);
    __uint(max_entries, 64 * 1024);
} exec_events SEC(".maps");

// PID-tree tags. Keyed by tgid (process id). Threads share their tgid entry.
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, __u32);
    __type(value, struct proc_tag);
    __uint(max_entries, MAX_AGENT_PIDS);
} agent_pids SEC(".maps");

// Longest-prefix path trie. `dev` selects the namespace the path is written in:
// 0 is an absolute path in the host mount namespace, anything else is the
// kernel dev_t of a filesystem and the path starts at that filesystem's root.
struct path_lpm_key {
    __u32 prefixlen;             // in BITS (32 for dev + 8 * strlen(prefix))
    __u32 dev;
    __u8  data[MAX_PATH_LEN];
};
#define KEY_DEV_BITS 32

struct path_rule {
    __u32 prefix_len;            // in BYTES (for boundary check)
    __u8  action;                // 1 = block
    __u8  _pad;
    // Bitmask of the operations this prefix guards, bit (EV_x - 1). It fits in
    // the old padding, so the map layout and size are unchanged. OPS_ALL is the
    // pre-mask behaviour (guard everything); a narrower mask is the "working
    // directory" posture (deny destroy, allow create/write); 0 is an explicit
    // FREE hole punched under a broader guarded prefix.
    __u16 ops;
};

#define OPS_ALL 0xFFFF

// EV_* (1..10) -> op bit. Every filesystem hook already passes its EV_ code to
// fs_guard_dentry, so the mask is DERIVED here rather than plumbed through all
// nine hook signatures.
static __always_inline __u16 ev_op_bit(__u8 ev)
{
    if (ev == 0 || ev > 16)
        return 0;
    return (__u16)1 << (ev - 1);
}

struct {
    __uint(type, BPF_MAP_TYPE_LPM_TRIE);
    __type(key, struct path_lpm_key);
    __type(value, struct path_rule);
    __uint(max_entries, MAX_POLICY_ENTRIES);
    __uint(map_flags, BPF_F_NO_PREALLOC);   // required for LPM_TRIE
} protected_paths SEC(".maps");

// Credential AssetMap (crown jewels: ~/.ssh, ~/.aws, gcloud/gh tokens, ...). A
// SEPARATE trie from protected_paths - it gates READS (not just writes) and only
// for TAINTED/AGENT subtrees, independent of agent/hardening posture.
struct {
    __uint(type, BPF_MAP_TYPE_LPM_TRIE);
    __type(key, struct path_lpm_key);
    __type(value, struct path_rule);
    __uint(max_entries, MAX_POLICY_ENTRIES);
    __uint(map_flags, BPF_F_NO_PREALLOC);
} credential_paths SEC(".maps");

// Egress allowlist (IPv4). LPM trie keyed on {prefixlen_bits, 4 addr bytes in
// NETWORK byte order} - a tainted/agent connect() to a dest matching a stored
// CIDR is allowed; anything else (public C2 / webhook) is denied. The loader
// seeds the private/loopback/link-local/CGNAT ranges by default + operator CIDRs.
struct egress_lpm_key {
    __u32 prefixlen;   // bits
    __u8  addr[4];     // network byte order (MSB first)
};

struct {
    __uint(type, BPF_MAP_TYPE_LPM_TRIE);
    __type(key, struct egress_lpm_key);
    __type(value, __u8);
    __uint(max_entries, 512);
    __uint(map_flags, BPF_F_NO_PREALLOC);
} egress_allow SEC(".maps");

// Directories that CONTAIN a guarded path. Renaming one of them relocates the
// guarded path without touching it, so the exact paths are listed here.
struct path_id {
    __u32 dev;                   // as in path_lpm_key
    __u8  data[MAX_PATH_LEN];
};
#define ANCESTOR_PROTECTED 1u
#define ANCESTOR_CRED      2u

struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, struct path_id);
    __type(value, __u32);
    __uint(max_entries, 16384);
    __uint(map_flags, BPF_F_NO_PREALLOC);
} guard_ancestors SEC(".maps");

// Agent-launcher basenames (exec classifier). Populated from config.
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, char[MAX_EXE_NAME]);
    __type(value, __u8);
    __uint(max_entries, 512);
} agent_exe_names SEC(".maps");

// Accounts that only ever run agents' work. A program started as one of them is
// tagged AGENT whatever it is called.
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, __u32);
    __type(value, __u8);
    __uint(max_entries, 64);
} agent_uids SEC(".maps");

// Regenerable-output directory basenames (node_modules, .astro, .vite, ...).
// If ANY component of a path is one of these, destructive ops are allowed even
// inside a guarded tree. This is COMPONENT matching, not prefix matching: the
// LPM trie can only express a literal prefix, so per-site holes would have to be
// enumerated and re-enumerated whenever the tree changes. Matching the basename
// expresses the actual property - "this is build output, it is reproducible" -
// at any depth, including directories that do not exist yet.
// The value is a SCOPE MASK, not a boolean. Bit 31 (FREE_SCOPE_GLOBAL) means
// "free anywhere"; bits 0..30 name a scope declared in free_scopes below. This
// is what lets `dist` be free under ~/work/websites while staying guarded in
// every other tree - the name alone does not imply regenerability, but the name
// WITHIN a known tree does. A name may carry several bits.
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, char[MAX_EXE_NAME]);
    __type(value, __u32);
    __uint(max_entries, 64);
} free_basenames SEC(".maps");

struct free_scope {
    __u32 bit;
    __u32 prefix_len;            // in BYTES (for boundary check)
};

// Prefix -> single scope bit. A path resolves to the bits of every scope that
// is a prefix of it; a scoped free name only applies where those bits overlap.
struct {
    __uint(type, BPF_MAP_TYPE_LPM_TRIE);
    __type(key, struct path_lpm_key);
    __type(value, struct free_scope);
    __uint(max_entries, MAX_POLICY_ENTRIES);
    __uint(map_flags, BPF_F_NO_PREALLOC);
} free_scopes SEC(".maps");

// Build-tool launcher basenames (npm/pip/cargo/...). exec of one taints the
// whole install subtree (TAG_TAINTED, inherited + sticky).
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, char[MAX_EXE_NAME]);
    __type(value, __u8);
    __uint(max_entries, 512);
} build_exe_names SEC(".maps");

// Allowlisted executables, keyed by the path of the file being executed (as the
// kernel resolved it, in the host mount namespace), never by the string passed
// to exec. Entries only count for root-owned files nobody else can write.
//
// exempt_exes  -> TAG_EXEMPT: lifts an inherited AGENT/TAINTED tag for as long
//                 as this program image runs, or for everything it starts when
//                 the value is EXE_WITH_CHILDREN.
// trusted_exes -> TAG_TRUSTED: the only tag not restricted under hardening_mode
//                 and the only one allowed to call bpf(). Never granted inside a
//                 confined tree.
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, char[MAX_PATH_LEN]);
    __type(value, __u8);
    __uint(max_entries, 512);
} exempt_exes SEC(".maps");

struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, char[MAX_PATH_LEN]);
    __type(value, __u8);
    __uint(max_entries, 512);
} trusted_exes SEC(".maps");

// The trusted executables again, by inode. This keeps the loader able to unload
// the shield under hardening_mode wherever its file is reachable.
struct exe_id {
    __u64 ino;
    __u32 dev;
    __u32 _pad;
};

struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, struct exe_id);
    __type(value, __u8);
    __uint(max_entries, 512);
} trusted_inodes SEC(".maps");

// Unix sockets of daemons that will act as root ON REQUEST. The filesystem
// hooks tag process SUBTREES, so any capability reachable by asking a process
// OUTSIDE that subtree is outside the model: an agent that cannot unlink a file
// can ask dockerd (root, untagged) to do it inside a container with the host
// bind-mounted, and every hook correctly sees an untagged kernel worker. Keyed
// by the socket's reconstructed path.
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __type(key, __u8[MAX_PATH_LEN]);
    __type(value, __u8);
    __uint(max_entries, 64);
} privileged_sockets SEC(".maps");
#define SOCKET_AGENTS_ONLY 2         // value: build-tool trees may connect

struct {
    __uint(type, BPF_MAP_TYPE_ARRAY);
    __type(key, __u32);
    __type(value, __u64);
    __uint(max_entries, 24);
} stats SEC(".maps");

enum stat_counter {
    STAT_EXEC_SEEN = 0,
    STAT_AGENT_TAGGED = 1,
    STAT_FORK_INHERIT = 2,
    STAT_FS_CHECKS = 3,
    STAT_FS_BLOCKED = 4,
    STAT_MEM_BLOCKED = 5,
    STAT_PATH_TRUNC = 6,   // path reconstruction hit depth/length cap
    STAT_FREE_ALLOW = 7,   // op allowed because a path component was a free basename
    STAT_GUARD_ESCAPE = 8,  // rename/link denied: it would have moved a guarded
                           // path somewhere less guarded than where it sat

    // TIMESTAMPS, not counters (ktime ns). A hook that is attached but never
    // runs and a hook that is GONE look identical from userspace unless the
    // kernel side says "I ran". These are that positive signal.
    STAT_LAST_CHECK_NS = 9,  // a filesystem hook last evaluated something
    STAT_LAST_DENY_NS = 10,  // a filesystem hook last denied something
    STAT_FORK_REFUSED = 11,  // forks refused because the tag table was full
};

// `aux` qualifier on a filesystem violation, so a denial the operator did not
// configure explains itself in the feed. Scoped per event_type; rename/link
// otherwise leave aux at 0.
#define GS_AUX_GUARD_ESCAPE 1u   // destination is guarded less than the source
#define GS_AUX_CRED_ESCAPE  2u   // a credential would leave the credential set
#define GS_AUX_ANCESTOR     3u   // directory contains a guarded path
#define GS_AUX_UNRESOLVED   4u   // path could not be walked to its root

// Runtime config (single entry). The loader flips `ready` after policy load.
struct gs_config {
    __u8 ready;          // 0 until maps populated; hooks no-op while 0
    __u8 enforce_fs;     // block filesystem violations
    __u8 enforce_mem;    // block ptrace / dev-mem / module-load
    __u8 enforce_priv;   // block dangerous caps / mounts (off by default)
    __u8 log_only;       // 1 = log but never return -EPERM (dry run)
    __u8 hardening_mode; // 0 = agent-containment (default); 1 = default-deny for
                         // everyone except TAG_TRUSTED, + self-protection hooks
    __u8 enforce_cred_read; // 1 = deny TAINTED/AGENT reads of credential_paths
                            // (supply-chain harvest block; on by default)
    __u8 enforce_egress; // 1 = deny TAINTED/AGENT connect() to non-allowlisted
                         // public dests (exfil block; on by default)
    __u8 exempt_env_check; // 1 = no exemption when the environment can load
                         // code into the program (LD_*, GCONV_PATH)
    __u8 egress_loopback_only; // 1 = only this machine and egress_allow, not
                         // private and link-local networks
    __u8 enforce_signals; // 1 = agents may only signal their own tree
    __u8 _pad[1];
    __u32 host_mnt_ns;   // inode number of the host mount namespace
};

struct {
    __uint(type, BPF_MAP_TYPE_ARRAY);
    __type(key, __u32);
    __type(value, struct gs_config);
    __uint(max_entries, 1);
} runtime_cfg SEC(".maps");

// Path reconstruction must satisfy two verifier rules at once:
//   - bpf_loop()'s callback context MUST be PTR_TO_STACK, and
//   - variable-offset byte writes are only legal into a PTR_TO_MAP_VALUE.
// So we split the two: a small fixed-layout control struct on the STACK (the
// bpf_loop ctx, only constant-offset field accesses), and a per-CPU MAP buffer
// that holds the dentry pointer stack + the assembled path bytes (all the
// variable-offset, masked writes target this map value).
//
// The path is OVER-SIZED by one max component so a masked write at index <=127
// of up to MAX_COMPONENT_LEN bytes is provably in-bounds from two INDEPENDENT
// bounds. Logical path length is still capped at MAX_PATH_LEN-1; the tail is
// slack. prefixlen/dev/data are laid out as struct path_lpm_key and dev/data as
// struct path_id, so the buffer itself is the lookup key.
#define RECON_DATA_LEN (MAX_PATH_LEN + MAX_COMPONENT_LEN)

struct recon_buf {
    __u64 dstack[KEPT_COMPONENTS];    // ring of dentry pointers; the walk goes
                                      // leaf to root, so the components nearest
                                      // the root are the ones that survive
    __u32 prefixlen;
    __u32 dev;
    __u8  data[RECON_DATA_LEN];       // assembled path (+slack tail)
    __u32 zero;                       // always 0; see walk_and_match
};

struct {
    __uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
    __type(key, __u32);
    __type(value, struct recon_buf);
    // A rename/link decision needs BOTH paths for its log record, and the
    // second, filesystem-relative form of a path must not overwrite the first.
    __uint(max_entries, 4);
} recon_buf_map SEC(".maps");

#define RECON_SLOT_SRC 0u
#define RECON_SLOT_DST 1u
#define RECON_SLOT_FS  2u

static __always_inline struct recon_buf *get_recon_buf(__u32 slot)
{
    __u32 k = slot & 3u;
    return bpf_map_lookup_elem(&recon_buf_map, &k);
}

// What policy says about one path.
struct path_info {
    __u32 len;         // length of the reconstructed path in its slot
    __u16 raw_ops;     // ops guarded here, before the free-name exemption
    __u16 ops;         // ops guarded here
    __u8  cred;        // inside credential_paths
    __u8  unresolved;  // the walk did not reach the root
    __u8  _pad[2];
    __u32 ancestor;    // ANCESTOR_* bits: this path contains a guarded path
};

// Small STACK control struct = the bpf_loop context. Kernel pointers are stored
// as __u64 (fixed-offset scalars) and cast back to typed locals in the callback.
struct walk_ctx {
    __u64 d;           // current dentry
    __u64 mnt;         // current struct mount; 0 = stay inside the filesystem
    __u64 mnt_root;    // current mount's root dentry
    __u32 n;           // components seen
    __u32 off;         // emit offset
    __u32 free_mask;   // OR of scope masks of components matching free_basenames
    __u32 slot;        // which recon_buf_map slot the callbacks write into
    __u32 done;        // 1 = reached the root
    __u32 _pad;
};

struct exec_scratch {
    char  name[EXEC_NAME_BUF];
};

struct {
    __uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
    __type(key, __u32);
    __type(value, struct exec_scratch);
    __uint(max_entries, 1);
} exec_scratch_map SEC(".maps");

// ===================================================================
// SMALL HELPERS
// ===================================================================

/// What a hook returns: -err to refuse, 0 to allow. The verifier must see that the
/// value is one of the two, so the barrier keeps the compiler from computing it.
static __always_inline int verdict(bool refuse, int err)
{
    int r = 0;
    if (refuse) {
        r = -err;
        barrier_var(r);
    }
    return r;
}

/// Record "a hook ran just now" into a stats slot. Distinct from bump(): the
/// slot holds a monotonic timestamp, so userspace can tell a quiet shield from
/// a detached one instead of inferring liveness from the process existing.
static __always_inline void stamp(enum stat_counter c)
{
    __u32 k = c;
    __u64 now = bpf_ktime_get_ns();
    bpf_map_update_elem(&stats, &k, &now, BPF_ANY);
}

static __always_inline void bump(enum stat_counter c)
{
    __u32 k = c;
    __u64 *v = bpf_map_lookup_elem(&stats, &k);
    if (v)
        __sync_fetch_and_add(v, 1);
}

// The per-CPU buffers are shared by every program on a CPU, and the kernel skips
// a program that is already running on that CPU. Both make preemption in the
// middle of a check unsafe: another task could overwrite the path being checked.
//
// Kernels before 6.15 refuse calls to global functions with preemption off, so
// the protection is only there from 6.15 on.
extern void bpf_preempt_disable(void) __ksym __weak;
extern void bpf_preempt_enable(void) __ksym __weak;
extern int LINUX_KERNEL_VERSION __kconfig;
#define HAVE_PREEMPT_GUARD (LINUX_KERNEL_VERSION >= KERNEL_VERSION(6, 15, 0) && \
                            bpf_ksym_exists(bpf_preempt_disable) && \
                            bpf_ksym_exists(bpf_preempt_enable))

static __always_inline void check_begin(void)
{
    if (HAVE_PREEMPT_GUARD)
        bpf_preempt_disable();
}

static __always_inline void check_end(void)
{
    if (HAVE_PREEMPT_GUARD)
        bpf_preempt_enable();
}

// A kernel pointer as a plain number, for passing to a global function. The
// verifier refuses a typed pointer there; copying it through memory drops the
// type.
static __always_inline __u64 addr_of(const void *p)
{
    const void *volatile held = p;
    __u64 v = 0;
    bpf_probe_read_kernel(&v, sizeof(v), (const void *)&held);
    return v;
}

static __always_inline struct gs_config *get_config(void)
{
    __u32 k = 0;
    return bpf_map_lookup_elem(&runtime_cfg, &k);
}

// Returns the acting process tag (0 if untagged / EXEMPT-not-agent).
static __always_inline __u8 current_tag(void)
{
    __u32 tgid = bpf_get_current_pid_tgid() >> 32;
    struct proc_tag *pt = bpf_map_lookup_elem(&agent_pids, &tgid);
    if (!pt)
        return 0;
    return pt->tag;
}

static __always_inline bool is_confined_tag(__u8 tag)
{
    return tag == TAG_AGENT || tag == TAG_TAINTED;
}

// Core policy posture. In agent-containment mode (default) only AI-agent
// subtrees are restricted; in hardening mode EVERYONE except TAG_TRUSTED is
// restricted (default-deny against human attackers / dropped binaries too).
static __always_inline bool is_restricted(struct gs_config *cfg, __u8 tag)
{
    if (cfg->hardening_mode)
        return tag != TAG_TRUSTED;
    return tag == TAG_AGENT;
}

// True when a self-protection hook (bpf/module/mount/dev-mem) should block this
// caller purely because hardening mode is on and it is not trusted.
static __always_inline bool hardening_block(struct gs_config *cfg, __u8 tag)
{
    return cfg->hardening_mode && tag != TAG_TRUSTED;
}

// ===================================================================
// PATH RECONSTRUCTION
// ===================================================================

// Phase 1: collect dentry components leaf..root, crossing mount points unless
// ctx->mnt is 0. Free names are recognised here because this callback sees every
// component, including the ones too deep to be kept.
static long collect_cb(__u32 i, void *c)
{
    struct walk_ctx *ctx = c;

    struct recon_buf *buf = get_recon_buf(ctx->slot);
    if (!buf)
        return 1;

    // Cast stored __u64 back to typed locals; BPF_CORE_READ goes through these
    // locals (real kernel types), never through a struct field, so CO-RE
    // relocates correctly.
    struct dentry *d = (struct dentry *)ctx->d;
    struct mount *m = (struct mount *)ctx->mnt;
    struct dentry *mnt_root = (struct dentry *)ctx->mnt_root;

    struct dentry *parent = BPF_CORE_READ(d, d_parent);

    if (m && d == mnt_root) {
        struct mount *pmnt = BPF_CORE_READ(m, mnt_parent);
        if (m == pmnt) {                     // root of the mount tree
            ctx->done = 1;
            return 1;
        }
        ctx->d = (__u64)(long)BPF_CORE_READ(m, mnt_mountpoint);
        ctx->mnt = (__u64)(long)pmnt;
        ctx->mnt_root = (__u64)(long)BPF_CORE_READ(pmnt, mnt.mnt_root);
        return 0;                            // re-test mountpoint vs new root
    }
    if (d == parent) {                       // root of the filesystem
        ctx->done = 1;
        return 1;
    }

    char name[MAX_EXE_NAME] = {};
    const unsigned char *nm = BPF_CORE_READ(d, d_name.name);
    if (bpf_probe_read_kernel_str(name, sizeof(name), nm) > 0) {
        __u32 *mask = bpf_map_lookup_elem(&free_basenames, name);
        if (mask)
            ctx->free_mask |= *mask;
    }

    __u32 n = ctx->n;
    buf->dstack[n & (KEPT_COMPONENTS - 1)] = (__u64)(long)d;
    ctx->n = n + 1;
    ctx->d = (__u64)(long)parent;
    return 0;
}

// Phase 2: emit root..leaf as "/component" segments into recon_buf->data.
static long emit_cb(__u32 k, void *c)
{
    struct walk_ctx *ctx = c;
    if (k >= ctx->n)
        return 1;

    struct recon_buf *buf = get_recon_buf(ctx->slot);
    if (!buf)
        return 1;

    __u32 off = ctx->off;
    if (off >= MAX_PATH_LEN - 1)             // logical buffer full - stop
        return 1;

    __u32 sidx = ctx->n - 1 - k;
    struct dentry *cd = (struct dentry *)buf->dstack[sidx & (KEPT_COMPONENTS - 1)];
    __u32 nlen = BPF_CORE_READ(cd, d_name.len);
    const unsigned char *nm = BPF_CORE_READ(cd, d_name.name);

    // '/' separator. idx in [0,127] (mask) < RECON_DATA_LEN.
    __u32 idx = off & (MAX_PATH_LEN - 1);
    buf->data[idx] = '/';
    off++;

    // Component copy. Two INDEPENDENT bounds make the access provably in-range:
    //   didx = off & 127 -> [0,127]  and  nlen & 255 -> [0,255]
    //   didx + nlen <= 382 < RECON_DATA_LEN (384).
    nlen &= MAX_COMPONENT_LEN - 1;
    __u32 didx = off & (MAX_PATH_LEN - 1);
    if (nlen > 0)
        bpf_probe_read_kernel(&buf->data[didx], nlen, nm);
    off += nlen;

    if (off > MAX_PATH_LEN - 1)              // cap LOGICAL length (tail is slack)
        off = MAX_PATH_LEN - 1;
    ctx->off = off;
    return 0;
}

// An LPM hit at length L covers the path only if L ends at a component boundary,
// so /etc never matches /etcfoo.
static __always_inline bool rule_covers(struct recon_buf *buf, __u32 len, __u32 rule_len)
{
    if (rule_len >= len)
        return true;
    // The mask looks redundant to the compiler, which knows rule_len < len, but
    // older verifiers do not carry that over. The barrier keeps it.
    barrier_var(rule_len);
    __u8 ch = buf->data[rule_len & (MAX_PATH_LEN - 1)];
    return ch == '/' || ch == '\0' || rule_len == 1;   // rule_len 1 is "/"
}

#define FREE_SCOPE_GLOBAL 0x80000000u

// Rebuild one path into `slot` and add what policy says about it to `out`.
// With m == NULL the path is relative to the filesystem root and keyed by dev.
//
// This and the exec helpers below are GLOBAL functions: the verifier checks each
// once, by itself, instead of once per call site and calling state. That is why
// they take kernel pointers as plain numbers.
__noinline int walk_and_match(__u64 dentry_addr, __u64 mount_addr, __u32 slot,
                              struct path_info *out)
{
    struct dentry *dentry = (struct dentry *)dentry_addr;
    struct mount *m = (struct mount *)mount_addr;
    if (!out)
        return 0;
    struct recon_buf *buf = get_recon_buf(slot);
    if (!buf)
        return 0;
    __builtin_memset(buf->data, 0, sizeof(buf->data));

    struct walk_ctx ctx = {};
    // Counters that start as a constant make the verifier follow every iteration
    // separately. A 0 it cannot see lets the loops converge at once.
    ctx.n = buf->zero;
    ctx.off = buf->zero;
    ctx.slot = slot;
    ctx.d = (__u64)(long)dentry;
    ctx.mnt = (__u64)(long)m;
    if (m)
        ctx.mnt_root = (__u64)(long)BPF_CORE_READ(m, mnt.mnt_root);

    bpf_loop(MAX_WALK, collect_cb, &ctx, 0);
    if (!ctx.done) {
        bump(STAT_PATH_TRUNC);
        out->unresolved = 1;
    }
    bpf_loop(KEPT_COMPONENTS, emit_cb, &ctx, 0);

    __u32 len = ctx.off;
    if (len == 0) {                          // the root itself
        buf->data[0] = '/';
        len = 1;
    }
    if (len > MAX_PATH_LEN - 1)
        len = MAX_PATH_LEN - 1;
    // Zero from the logical end to the end of the key. The write is a whole
    // component long and stays inside the slack.
    __builtin_memset(&buf->data[len & (MAX_PATH_LEN - 1)], 0, MAX_PATH_LEN);

    buf->dev = m ? 0 : BPF_CORE_READ(dentry, d_sb, s_dev);
    buf->prefixlen = KEY_DEV_BITS + len * 8;
    out->len = len;

    struct path_rule *rule = bpf_map_lookup_elem(&protected_paths, &buf->prefixlen);
    if (rule && rule->action == 1 && rule_covers(buf, len, rule->prefix_len)) {
        struct free_scope *fsc = bpf_map_lookup_elem(&free_scopes, &buf->prefixlen);
        __u32 scopes = FREE_SCOPE_GLOBAL;
        if (fsc && rule_covers(buf, len, fsc->prefix_len))
            scopes |= fsc->bit;
        out->raw_ops |= rule->ops;
        if (!(ctx.free_mask & scopes))
            out->ops |= rule->ops;
    }

    rule = bpf_map_lookup_elem(&credential_paths, &buf->prefixlen);
    if (rule && rule->action == 1 && rule_covers(buf, len, rule->prefix_len))
        out->cred = 1;

    __u32 *anc = bpf_map_lookup_elem(&guard_ancestors, &buf->dev);
    if (anc)
        out->ancestor |= *anc;
    return 0;
}

// Everything policy says about a file. The absolute path stays in `slot` for the
// log record.
//
// A mount outside the host mount namespace (a private namespace, a detached or
// internal mount) can show a guarded file under any name. Such a file is also
// looked up by the filesystem it lives on and its path inside that filesystem,
// which no mount can change. Either match counts.
static __always_inline void inspect_path(struct gs_config *cfg, struct dentry *dentry,
                                         struct vfsmount *vfsmnt, __u32 slot,
                                         struct path_info *out)
{
    __builtin_memset(out, 0, sizeof(*out));
    // BPF_CORE_READ through a LOCAL typed pointer (relocates against struct mount).
    struct mount *m = mount_of(vfsmnt);
    __u64 d = addr_of(dentry);
    walk_and_match(d, addr_of(m), slot, out);

    __u32 len = out->len;
    if (BPF_CORE_READ(m, mnt_ns, ns.inum) != cfg->host_mnt_ns) {
        // A temporary filesystem of its own only shares a NAME with the guarded
        // path: sandboxes put an empty one over what they hide. If it is one the
        // host has mounted too, the second lookup finds it.
        if (BPF_CORE_READ(dentry, d_sb, s_magic) == TMPFS_MAGIC) {
            __u8 unresolved = out->unresolved;
            __builtin_memset(out, 0, sizeof(*out));
            out->unresolved = unresolved;
        }
        walk_and_match(d, 0, RECON_SLOT_FS, out);
    }
    out->len = len;
}

// ===================================================================
// VIOLATION LOGGING
// ===================================================================

static __always_inline void log_violation(__u8 ev, __u8 tag, __u8 enforced,
                                           const __u8 *path, __u32 plen,
                                           const __u8 *tpath, __u32 tlen,
                                           __u32 target_pid, __u32 aux)
{
    struct violation_event *e = bpf_ringbuf_reserve(&violation_events, sizeof(*e), 0);
    if (!e)
        return;

    __u64 pt = bpf_get_current_pid_tgid();
    __u64 ug = bpf_get_current_uid_gid();

    e->timestamp = bpf_ktime_get_ns();
    e->pid = pt >> 32;
    e->tid = (__u32)pt;
    e->uid = (__u32)ug;
    e->gid = ug >> 32;
    e->target_pid = target_pid;
    e->aux = aux;
    e->event_type = ev;
    e->tag = tag;
    e->enforced = enforced;
    e->_pad = 0;
    bpf_get_current_comm(&e->comm, sizeof(e->comm));

    __builtin_memset(e->path, 0, sizeof(e->path));
    __builtin_memset(e->target_path, 0, sizeof(e->target_path));
    if (path && plen) {
        if (plen >= MAX_PATH_LEN)
            plen = MAX_PATH_LEN - 1;
        bpf_probe_read_kernel(e->path, plen, path);
    }
    if (tpath && tlen) {
        if (tlen >= MAX_PATH_LEN)
            tlen = MAX_PATH_LEN - 1;
        bpf_probe_read_kernel(e->target_path, tlen, tpath);
    }

    bpf_ringbuf_submit(e, 0);
}

// Common decision for the filesystem hooks. Returns 0 (allow) or -EPERM (block).
//
// Two independent guards apply:
//   - protected paths, for whoever the posture restricts;
//   - the credential set, for AGENT and TAINTED trees. Reads are checked at
//     open, by path, so a rename or hard link out of the set would defeat it.
static __always_inline int fs_guard(struct dentry *dentry, struct vfsmount *vfsmnt,
                                    struct dentry *tdentry, struct vfsmount *tvfsmnt,
                                    __u8 ev, unsigned int flags)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    bool guard = cfg->enforce_fs && is_restricted(cfg, tag);
    bool cred = tdentry && cfg->enforce_cred_read && is_confined_tag(tag);
    if (!guard && !cred)
        return 0;

    bump(STAT_FS_CHECKS);
    stamp(STAT_LAST_CHECK_NS);

    __u16 op = ev_op_bit(ev);
    struct path_info src, dst;
    __builtin_memset(&dst, 0, sizeof(dst));
    inspect_path(cfg, dentry, vfsmnt, RECON_SLOT_SRC, &src);
    if (tdentry)
        inspect_path(cfg, tdentry, tvfsmnt, RECON_SLOT_DST, &dst);

    bool deny = false;
    __u32 aux = 0;

    if (src.unresolved || dst.unresolved) {
        deny = true;
        aux = GS_AUX_UNRESOLVED;
    }

    if (guard) {
        if ((src.ops | dst.ops) & op)
            deny = true;
        else if ((src.raw_ops | dst.raw_ops) & op)
            // Regenerable output inside a guarded tree. Counted rather than
            // logged: a single `npm ci` touches thousands of files.
            bump(STAT_FREE_ALLOW);

        // Protection must not DECREASE across a rename or link: a relocation
        // cannot confer the right to destroy what could not be destroyed in
        // place. Independent of whether rename itself is guarded - it usually
        // is not, because atomic-write tooling needs it to replace a file in
        // place, which keeps the same protection.
        if (tdentry && !deny) {
            if ((src.ops & ~dst.ops) ||
                ((flags & RENAME_EXCHANGE) && (dst.ops & ~src.ops))) {
                deny = true;
                aux = GS_AUX_GUARD_ESCAPE;
            }
        }
    }

    if (cred && !deny) {
        if ((src.cred && !dst.cred) ||
            ((flags & RENAME_EXCHANGE) && dst.cred && !src.cred)) {
            deny = true;
            aux = GS_AUX_CRED_ESCAPE;
        }
    }

    if (ev == EV_RENAME && !deny) {
        __u32 anc = src.ancestor;
        if (flags & RENAME_EXCHANGE)
            anc |= dst.ancestor;
        __u32 want = (guard ? ANCESTOR_PROTECTED : 0) | (cred ? ANCESTOR_CRED : 0);
        if (anc & want) {
            deny = true;
            aux = GS_AUX_ANCESTOR;
        }
    }

    if (!deny)
        return 0;

    if (aux == GS_AUX_GUARD_ESCAPE || aux == GS_AUX_CRED_ESCAPE || aux == GS_AUX_ANCESTOR)
        bump(STAT_GUARD_ESCAPE);
    struct recon_buf *sb = get_recon_buf(RECON_SLOT_SRC);
    struct recon_buf *db = get_recon_buf(RECON_SLOT_DST);
    if (sb && db)
        log_violation(ev, tag, cfg->log_only ? 0 : 1, sb->data, src.len,
                      tdentry ? db->data : 0, dst.len, 0, aux);
    bump(STAT_FS_BLOCKED);
    stamp(STAT_LAST_DENY_NS);
    return verdict(!cfg->log_only, EPERM);
}

// ===================================================================
// PROCESS-TREE TRACKER (tp_btf)
// ===================================================================

struct slash_ctx {
    __u32 after;       // index just past the last '/'
    __u32 _pad;
};

static long last_slash_cb(__u32 i, void *c)
{
    struct slash_ctx *ctx = c;
    __u32 k = 0;
    struct exec_scratch *es = bpf_map_lookup_elem(&exec_scratch_map, &k);
    if (!es)
        return 1;
    char ch = es->name[i & (EXEC_NAME_BUF - 1)];
    if (ch == '\0')
        return 1;
    if (ch == '/')
        ctx->after = i + 1;
    return 0;
}

// Tag for a launcher name: AGENT, TAINTED or 0.
static __always_inline __u8 classify_name(const char *name)
{
    if (bpf_map_lookup_elem(&agent_exe_names, name))
        return TAG_AGENT;
    if (bpf_map_lookup_elem(&build_exe_names, name))
        return TAG_TAINTED;
    return 0;
}

// A launcher is recognised by either of two names: the executed file's own, and
// the last component of the path passed to exec. The second one covers a
// launcher that is a symlink to a versioned file or a script run by an
// interpreter, which is how most of them are installed. Neither can be used to
// get out: a name only ever ADDS confinement.
__noinline int classify_exec(__u64 bprm_addr)
{
    struct linux_binprm *bprm = (struct linux_binprm *)bprm_addr;
    char base[MAX_EXE_NAME] = {};
    struct dentry *ed = BPF_CORE_READ(bprm, file, f_path.dentry);
    const unsigned char *leaf = BPF_CORE_READ(ed, d_name.name);
    bpf_probe_read_kernel_str(base, sizeof(base), leaf);
    __u8 tag = classify_name(base);
    if (tag == TAG_AGENT)
        return tag;

    __u32 k = 0;
    struct exec_scratch *es = bpf_map_lookup_elem(&exec_scratch_map, &k);
    const char *filename = BPF_CORE_READ(bprm, filename);
    if (!es || bpf_probe_read_kernel_str(es->name, sizeof(es->name), filename) <= 0)
        return tag;
    struct slash_ctx sc = {};
    bpf_loop(EXEC_NAME_BUF, last_slash_cb, &sc, 0);
    __builtin_memset(base, 0, sizeof(base));
    bpf_probe_read_kernel_str(base, sizeof(base), filename + sc.after);
    __u8 invoked = classify_name(base);
    return invoked ? invoked : tag;
}

struct env_ctx {
    __u64 pos;
    __u64 end;
    __u32 mid;         // pos is inside a string longer than the read buffer
    __u32 unsafe;
};

static long env_cb(__u32 i, void *c)
{
    struct env_ctx *ctx = c;
    if (ctx->pos >= ctx->end)
        return 1;
    char v[64] = {};
    long r = bpf_probe_read_user_str(v, sizeof(v), (const void *)ctx->pos);
    if (r <= 0) {
        ctx->unsafe = 1;
        return 1;
    }
    if (!ctx->mid &&
        ((v[0] == 'L' && v[1] == 'D' && v[2] == '_') ||
         (v[0] == 'G' && v[1] == 'C' && v[2] == 'O' && v[3] == 'N' && v[4] == 'V' && v[5] == '_'))) {
        ctx->unsafe = 1;
        return 1;
    }
    ctx->mid = r == sizeof(v);
    ctx->pos += ctx->mid ? sizeof(v) - 1 : r;
    return 0;
}

// Can the caller run its own code inside the program it just started? True when
// it is a tracer of the process, or when the environment makes the dynamic
// loader or iconv load a library of its choice.
__noinline int exec_is_steered(__u64 task_addr)
{
    struct task_struct *p = (struct task_struct *)task_addr;
    if (BPF_CORE_READ(p, ptrace))
        return 1;
    struct gs_config *cfg = get_config();
    if (cfg && !cfg->exempt_env_check)
        return 0;
    struct env_ctx ec = {};
    ec.pos = BPF_CORE_READ(p, mm, env_start);
    ec.end = BPF_CORE_READ(p, mm, env_end);
    bpf_loop(MAX_ENV_READS, env_cb, &ec, 0);
    return ec.unsafe || ec.pos < ec.end;
}

#define ALLOW_EXEMPT  1
#define ALLOW_TRUSTED 2
#define ALLOW_EXEMPT_CHILDREN 3
#define EXE_WITH_CHILDREN 2          // exempt_exes value

// Which allowlist the executed FILE is on. The path only identifies the file
// when it was reached through the host mount namespace: in a private one the
// caller decides what is mounted there.
__noinline int allowlist_match(__u64 bprm_addr)
{
    struct linux_binprm *bprm = (struct linux_binprm *)bprm_addr;
    struct file *f = BPF_CORE_READ(bprm, file);
    struct inode *ino = BPF_CORE_READ(f, f_inode);
    if (BPF_CORE_READ(ino, i_uid.val) != 0 || (BPF_CORE_READ(ino, i_mode) & 0022))
        return 0;

    struct exe_id id = {};
    id.ino = BPF_CORE_READ(ino, i_ino);
    id.dev = BPF_CORE_READ(ino, i_sb, s_dev);
    if (bpf_map_lookup_elem(&trusted_inodes, &id))
        return ALLOW_TRUSTED;

    struct gs_config *cfg = get_config();
    struct vfsmount *vm = BPF_CORE_READ(f, f_path.mnt);
    struct mount *m = mount_of(vm);
    if (!cfg || !cfg->host_mnt_ns || BPF_CORE_READ(m, mnt_ns, ns.inum) != cfg->host_mnt_ns)
        return 0;

    struct path_info pi = {};
    walk_and_match(addr_of(BPF_CORE_READ(f, f_path.dentry)), addr_of(m), RECON_SLOT_FS, &pi);
    struct recon_buf *buf = get_recon_buf(RECON_SLOT_FS);
    if (!buf || pi.unresolved || pi.len >= MAX_PATH_LEN - 1)
        return 0;
    if (bpf_map_lookup_elem(&trusted_exes, buf->data))
        return ALLOW_TRUSTED;
    __u8 *mark = bpf_map_lookup_elem(&exempt_exes, buf->data);
    if (mark)
        // Real root only: inside a user namespace anyone can be "root" and have a
        // package manager run commands of their choice.
        return *mark == EXE_WITH_CHILDREN && (__u32)bpf_get_current_uid_gid() == 0
                   ? ALLOW_EXEMPT_CHILDREN : ALLOW_EXEMPT;
    return 0;
}

static __always_inline void set_tag(__u32 tgid, __u8 tag, __u8 base, __u32 root)
{
    struct proc_tag t = {};
    t.tag = tag;
    t.base = base;
    t.root_tgid = root;
    t.since_ns = bpf_ktime_get_ns();
    bpf_map_update_elem(&agent_pids, &tgid, &t, BPF_ANY);
}

static __always_inline void on_exec(struct task_struct *p, struct linux_binprm *bprm)
{
    bump(STAT_EXEC_SEEN);

    __u32 tgid = BPF_CORE_READ(p, tgid);
    struct proc_tag *cur = bpf_map_lookup_elem(&agent_pids, &tgid);
    __u8 cur_tag = cur ? cur->tag : 0;
    __u32 root = cur ? cur->root_tgid : tgid;
    // The confinement this process is under, whatever image it runs right now.
    __u8 conf = is_confined_tag(cur_tag) ? cur_tag : (cur ? cur->base : 0);

    int allow = allowlist_match(addr_of(bprm));
    if (allow) {
        // A confined tree gets no TRUSTED tag: that tag may take the shield down.
        bool steered = exec_is_steered(addr_of(p));
        if (!steered && allow == ALLOW_TRUSTED && !conf) {
            set_tag(tgid, TAG_TRUSTED, 0, tgid);
            return;
        }
        if (!steered && allow != ALLOW_TRUSTED) {
            // With no tag to fall back to, the exemption outlives this image.
            set_tag(tgid, TAG_EXEMPT, allow == ALLOW_EXEMPT ? conf : 0, root);
            return;
        }
        if (conf)
            log_violation(EV_EXEMPT_REFUSED, conf, 1, 0, 0, 0, 0, 0, steered);
    }

    int named = classify_exec(addr_of(bprm));
    __u32 ruid = (__u32)bpf_get_current_uid_gid();
    __u32 euid = BPF_CORE_READ(p, cred, euid.val);
    if (bpf_map_lookup_elem(&agent_uids, &ruid) || bpf_map_lookup_elem(&agent_uids, &euid))
        named = TAG_AGENT;
    if (named == TAG_AGENT || conf == TAG_AGENT) {
        set_tag(tgid, TAG_AGENT, 0, conf == TAG_AGENT ? root : tgid);
        if (named == TAG_AGENT) {
            bump(STAT_AGENT_TAGGED);
            struct exec_event *ee = bpf_ringbuf_reserve(&exec_events, sizeof(*ee), 0);
            if (ee) {
                ee->pid = tgid;
                ee->tag = TAG_AGENT;
                __builtin_memset(ee->filename, 0, sizeof(ee->filename));
                bpf_probe_read_kernel_str(ee->filename, sizeof(ee->filename),
                                          BPF_CORE_READ(bprm, filename));
                bpf_ringbuf_submit(ee, 0);
            }
        }
        return;
    }
    if (named == TAG_TAINTED || conf == TAG_TAINTED)
        set_tag(tgid, TAG_TAINTED, 0, conf == TAG_TAINTED ? root : tgid);
    // Otherwise the process was never confined and keeps whatever it had.
}

SEC("tp_btf/sched_process_exec")
int BPF_PROG(gs_exec, struct task_struct *p, pid_t old_pid, struct linux_binprm *bprm)
{
    check_begin();
    on_exec(p, bprm);
    check_end();
    return 0;
}

// Slots kept in agent_pids so that a fork allowed by gs_task_alloc always finds
// room for the child's tag. No process has these ids.
#define RESERVE_KEY(cpu) (0xFFFE0000u | ((cpu) & 0xFFFFu))

// fork: child tgid inherits parent's tag.
SEC("tp_btf/sched_process_fork")
int BPF_PROG(gs_fork, struct task_struct *parent, struct task_struct *child)
{
    __u32 ptgid = BPF_CORE_READ(parent, tgid);
    __u32 ctgid = BPF_CORE_READ(child, tgid);
    if (ptgid == ctgid)
        return 0;                            // thread clone: same tgid entry

    struct proc_tag *pt = bpf_map_lookup_elem(&agent_pids, &ptgid);
    if (!pt || !pt->tag)
        return 0;

    struct proc_tag t = {};
    t.tag = pt->tag;
    t.base = pt->base;
    t.root_tgid = pt->root_tgid;
    t.since_ns = pt->since_ns;
    if (bpf_map_update_elem(&agent_pids, &ctgid, &t, BPF_ANY) != 0) {
        __u32 rk = RESERVE_KEY(bpf_get_smp_processor_id());
        bpf_map_delete_elem(&agent_pids, &rk);
        bpf_map_update_elem(&agent_pids, &ctgid, &t, BPF_ANY);
    }
    bump(STAT_FORK_INHERIT);
    return 0;
}

// A child that cannot be tagged would run unconfined, so a confined process may
// not fork when the tag table has no room left.
SEC("lsm/task_alloc")
int BPF_PROG(gs_task_alloc, struct task_struct *task, unsigned long clone_flags)
{
    if (clone_flags & CLONE_THREAD)
        return 0;
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    if (!tag)
        return 0;
    __u32 rk = RESERVE_KEY(bpf_get_smp_processor_id());
    struct proc_tag t = {};
    if (bpf_map_update_elem(&agent_pids, &rk, &t, BPF_ANY) == 0)
        return 0;
    bump(STAT_FORK_REFUSED);
    log_violation(EV_FORK_REFUSED, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, 0);
    return verdict(!cfg->log_only, EAGAIN);
}

// exit: drop the tag when the LAST thread exits. The main thread can exit, or be
// replaced by exec from another thread, while the process lives on.
SEC("tp_btf/sched_process_exit")
int BPF_PROG(gs_exit, struct task_struct *p)
{
    __u32 tgid = BPF_CORE_READ(p, tgid);
    if (BPF_CORE_READ(p, signal, live.counter) == 0)
        bpf_map_delete_elem(&agent_pids, &tgid);
    return 0;
}

// ===================================================================
// FILESYSTEM ENFORCEMENT (lsm/path_*)
// ===================================================================

static __always_inline int fs_op(struct dentry *dentry, struct vfsmount *mnt,
                                 struct dentry *tdentry, struct vfsmount *tmnt,
                                 __u8 ev, unsigned int flags)
{
    check_begin();
    int r = fs_guard(dentry, mnt, tdentry, tmnt, ev, flags);
    check_end();
    return r;
}

SEC("lsm/path_unlink")
int BPF_PROG(gs_path_unlink, const struct path *dir, struct dentry *dentry)
{
    return fs_op(dentry, BPF_CORE_READ(dir, mnt), 0, 0, EV_UNLINK, 0);
}

SEC("lsm/path_rmdir")
int BPF_PROG(gs_path_rmdir, const struct path *dir, struct dentry *dentry)
{
    return fs_op(dentry, BPF_CORE_READ(dir, mnt), 0, 0, EV_RMDIR, 0);
}

SEC("lsm/path_mkdir")
int BPF_PROG(gs_path_mkdir, const struct path *dir, struct dentry *dentry, umode_t mode)
{
    return fs_op(dentry, BPF_CORE_READ(dir, mnt), 0, 0, EV_MKDIR, 0);
}

// New files. open(O_CREAT) of a name that does not exist reaches path_mknod, not
// the write check in file_open; so do device nodes and fifos.
SEC("lsm/path_mknod")
int BPF_PROG(gs_path_mknod, const struct path *dir, struct dentry *dentry, umode_t mode, unsigned int dev)
{
    return fs_op(dentry, BPF_CORE_READ(dir, mnt), 0, 0, EV_CREATE, 0);
}

SEC("lsm/path_symlink")
int BPF_PROG(gs_path_symlink, const struct path *dir, struct dentry *dentry, const char *old_name)
{
    return fs_op(dentry, BPF_CORE_READ(dir, mnt), 0, 0, EV_SYMLINK, 0);
}

SEC("lsm/path_link")
int BPF_PROG(gs_path_link, struct dentry *old_dentry, const struct path *new_dir, struct dentry *new_dentry)
{
    // Hardlinks cannot cross mounts: source and dest share new_dir's mount.
    struct vfsmount *mnt = BPF_CORE_READ(new_dir, mnt);
    return fs_op(old_dentry, mnt, new_dentry, mnt, EV_LINK, 0);
}

SEC("lsm/path_rename")
int BPF_PROG(gs_path_rename, const struct path *old_dir, struct dentry *old_dentry,
             const struct path *new_dir, struct dentry *new_dentry, unsigned int flags)
{
    return fs_op(old_dentry, BPF_CORE_READ(old_dir, mnt),
                 new_dentry, BPF_CORE_READ(new_dir, mnt), EV_RENAME, flags);
}

SEC("lsm/path_chmod")
int BPF_PROG(gs_path_chmod, const struct path *path, umode_t mode)
{
    return fs_op(BPF_CORE_READ(path, dentry), BPF_CORE_READ(path, mnt), 0, 0, EV_CHMOD, 0);
}

SEC("lsm/path_chown")
int BPF_PROG(gs_path_chown, const struct path *path)
{
    return fs_op(BPF_CORE_READ(path, dentry), BPF_CORE_READ(path, mnt), 0, 0, EV_CHOWN, 0);
}

// truncate(2) and open-for-write judge the path by raw_ops: the free-name
// exemption covers removing and replacing build output, not rewriting files in
// a tree guarded against writes.
SEC("lsm/path_truncate")
int BPF_PROG(gs_path_truncate, const struct path *path)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready || !cfg->enforce_fs)
        return 0;
    __u8 tag = current_tag();
    if (!is_restricted(cfg, tag))
        return 0;

    int ret = 0;
    check_begin();
    struct path_info pi;
    inspect_path(cfg, BPF_CORE_READ(path, dentry), BPF_CORE_READ(path, mnt), RECON_SLOT_SRC, &pi);
    if ((pi.raw_ops & ev_op_bit(EV_TRUNCATE)) || pi.unresolved) {
        struct recon_buf *buf = get_recon_buf(RECON_SLOT_SRC);
        if (buf)
            log_violation(EV_TRUNCATE, tag, cfg->log_only ? 0 : 1, buf->data, pi.len, 0, 0, 0, 0);
        bump(STAT_FS_BLOCKED);
        stamp(STAT_LAST_DENY_NS);
        ret = verdict(!cfg->log_only, EPERM);
    }
    check_end();
    return ret;
}

// ===================================================================
// file_open: (0) credential-harvest guard - deny ANY open (incl. read-only) of a
// credential AssetMap path by a TAINTED (build-tool) or AGENT subtree; (a) block
// restricted write/truncate opens on protected paths; (b) raw memory and block
// devices, which reach every file without a path.
// ===================================================================

static __always_inline int open_guard(struct gs_config *cfg, __u8 tag, struct file *file)
{
    bool restricted = is_restricted(cfg, tag);
    bool cred = cfg->enforce_cred_read && is_confined_tag(tag);

    if (restricted && (cfg->enforce_mem || hardening_block(cfg, tag))) {
        struct inode *inode = BPF_CORE_READ(file, f_inode);
        umode_t imode = BPF_CORE_READ(inode, i_mode);
        dev_t dev = BPF_CORE_READ(inode, i_rdev);
        unsigned int maj = GS_MAJOR(dev);
        unsigned int minr = GS_MINOR(dev);
        bool raw = false;
        if (S_ISCHR(imode))
            raw = maj == MEM_MAJOR &&
                  (minr == MEM_MINOR || minr == KMEM_MINOR || minr == PORT_MINOR);
        else if (S_ISBLK(imode))
            raw = tag == TAG_AGENT && maj != LOOP_MAJOR;
        if (raw) {
            log_violation(EV_DEV_MEM, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, dev);
            bump(STAT_MEM_BLOCKED);
            if (!cfg->log_only)
                return -EPERM;
        }
    }

    unsigned int flags = BPF_CORE_READ(file, f_flags);
    bool writing = (flags & O_ACCMODE) == O_WRONLY ||
                   (flags & O_ACCMODE) == O_RDWR ||
                   (flags & O_TRUNC) || (flags & O_CREAT);
    bool guard = cfg->enforce_fs && restricted && writing;
    if (!cred && !guard)
        return 0;

    struct path_info pi;
    inspect_path(cfg, BPF_CORE_READ(file, f_path.dentry), BPF_CORE_READ(file, f_path.mnt),
                 RECON_SLOT_SRC, &pi);
    bool deny_cred = cred && (pi.cred || pi.unresolved);
    bool deny_write = guard && ((pi.raw_ops & ev_op_bit(EV_OPEN_WRITE)) || pi.unresolved);
    if (!deny_cred && !deny_write)
        return 0;

    struct recon_buf *buf = get_recon_buf(RECON_SLOT_SRC);
    if (buf)
        log_violation(deny_cred ? EV_CRED_READ : EV_OPEN_WRITE, tag, cfg->log_only ? 0 : 1,
                      buf->data, pi.len, 0, 0, 0, deny_cred ? 0 : flags);
    bump(STAT_FS_BLOCKED);
    stamp(STAT_LAST_DENY_NS);
    if (cfg->log_only)
        return 0;
    return deny_cred ? -EPERM : -EACCES;
}

SEC("lsm/file_open")
int BPF_PROG(gs_file_open, struct file *file)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    if (!is_confined_tag(tag) && !is_restricted(cfg, tag))
        return 0;
    check_begin();
    int r = open_guard(cfg, tag, file);
    check_end();
    return r;
}

// ===================================================================
// MEMORY / PRIVILEGE ENFORCEMENT
// ===================================================================

// Access to another process's memory, registers, descriptors and environment.
//   - An AGENT tree may inspect and debug its own confined processes only.
//     Anything outside it, and an exempt program it started, is off limits.
//   - A TAINTED tree may not attach outside itself. Read-level access (what ps
//     and lsof use) stays available to build tools.
//   - Hardening mode: a non-trusted process may not touch a TRUSTED target.
//     Ordinary debugging between other processes is unaffected.
SEC("lsm/ptrace_access_check")
int BPF_PROG(gs_ptrace, struct task_struct *child, unsigned int mode)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u32 tgid = bpf_get_current_pid_tgid() >> 32;
    struct proc_tag *me = bpf_map_lookup_elem(&agent_pids, &tgid);
    __u8 tag = me ? me->tag : 0;
    __u32 ttgid = BPF_CORE_READ(child, tgid);
    struct proc_tag *tp = bpf_map_lookup_elem(&agent_pids, &ttgid);

    bool block = false;
    if (cfg->enforce_mem && me && is_confined_tag(tag)) {
        bool own = tp && is_confined_tag(tp->tag) && tp->root_tgid == me->root_tgid;
        block = !own && (tag == TAG_AGENT || (mode & PTRACE_MODE_ATTACH));
    }
    if (cfg->hardening_mode && tag != TAG_TRUSTED && tp && tp->tag == TAG_TRUSTED)
        block = true;
    if (!block)
        return 0;

    // NOAUDIT marks a caller that only adapts its output (reading
    // /proc/<pid>/stat does this for every process ps lists).
    if (!(mode & PTRACE_MODE_NOAUDIT)) {
        log_violation(EV_PTRACE, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0,
                      BPF_CORE_READ(child, pid), mode);
        bump(STAT_MEM_BLOCKED);
    }
    return verdict(!cfg->log_only, EPERM);
}

// Signals from an AGENT tree to anything it did not start (enforce_signals).
// Signal 0 only asks whether a process exists.
SEC("lsm/task_kill")
int BPF_PROG(gs_task_kill, struct task_struct *p, struct kernel_siginfo *info, int sig)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready || !cfg->enforce_signals || sig == 0)
        return 0;
    __u32 tgid = bpf_get_current_pid_tgid() >> 32;
    struct proc_tag *me = bpf_map_lookup_elem(&agent_pids, &tgid);
    if (!me || me->tag != TAG_AGENT)
        return 0;
    __u32 ttgid = BPF_CORE_READ(p, tgid);
    struct proc_tag *tp = bpf_map_lookup_elem(&agent_pids, &ttgid);
    if (ttgid == tgid || (tp && tp->root_tgid == me->root_tgid))
        return 0;
    log_violation(EV_SIGNAL, TAG_AGENT, cfg->log_only ? 0 : 1, 0, 0, 0, 0, ttgid, sig);
    bump(STAT_MEM_BLOCKED);
    return verdict(!cfg->log_only, EPERM);
}

// Kernel code from user space: modules and kexec images, from a file
// (kernel_read_file) or from memory (kernel_load_data).
static __always_inline int kernel_code_guard(int id, __u32 how)
{
    if (id != KLOAD_MODULE && id != KLOAD_MODULE_COMPRESSED &&
        id != KLOAD_KEXEC_IMAGE && id != KLOAD_KEXEC_INITRAMFS)
        return 0;
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    bool block = (cfg->enforce_mem && is_confined_tag(tag)) || hardening_block(cfg, tag);
    if (!block)
        return 0;
    log_violation(EV_MODULE_LOAD, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, how | (__u32)id);
    bump(STAT_MEM_BLOCKED);
    return verdict(!cfg->log_only, EACCES);
}

SEC("lsm/kernel_read_file")
int BPF_PROG(gs_kernel_read_file, struct file *file, enum kernel_read_file_id id, bool contents)
{
    return kernel_code_guard((int)id, 0);
}

SEC("lsm/kernel_load_data")
int BPF_PROG(gs_kernel_load_data, enum kernel_load_data_id id, bool contents)
{
    return kernel_code_guard((int)id, KLOAD_FROM_MEMORY);
}

// ANTI-TAMPER: bpf() syscall. Denied to AGENT and TAINTED trees in both postures
// (enforce_mem) and to every non-trusted caller in hardening mode, so not even
// root can use bpf()/bpftool to detach the shield's links or edit its maps. The
// loader is untagged or TRUSTED and can load, pin, and unpin. Only enforces once
// `ready` is set.
SEC("lsm/bpf")
int BPF_PROG(gs_bpf, int cmd, union bpf_attr *attr, unsigned int size)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    if (!(cfg->enforce_mem && is_confined_tag(tag)) && !hardening_block(cfg, tag))
        return 0;
    log_violation(EV_BPF, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, (__u32)cmd);
    bump(STAT_MEM_BLOCKED);
    return verdict(!cfg->log_only, EPERM);
}

// dangerous capabilities. enforce_priv defaults OFF (audit-only) to avoid
// bricking benign cap checks; when on, deny for AGENT subtrees.
SEC("lsm/capable")
int BPF_PROG(gs_capable, const struct cred *cred, struct user_namespace *ns,
             int cap, unsigned int opts)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();

    // Hardening mode: for non-trusted callers deny a NARROW set only -
    // CAP_SYS_MODULE and CAP_BPF (module / bpf tamper). Deliberately NOT
    // CAP_SYS_ADMIN (too broad - would brick normal root operation).
    if (hardening_block(cfg, tag) && (cap == CAP_SYS_MODULE || cap == CAP_BPF)) {
        log_violation(EV_CAPABILITY, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, (__u32)cap);
        bump(STAT_MEM_BLOCKED);
        if (!cfg->log_only)
            return -EPERM;
        return 0;
    }

    // Agent-containment mode: dangerous caps for AGENT subtrees (enforce_priv).
    if (tag != TAG_AGENT)
        return 0;

    bool dangerous = false;
    switch (cap) {
    case CAP_SYS_ADMIN:
    case CAP_SYS_MODULE:
    case CAP_SYS_RAWIO:
    case CAP_SYS_PTRACE:
    case CAP_SYS_BOOT:
    case CAP_DAC_OVERRIDE:
    case CAP_DAC_READ_SEARCH:
        dangerous = true;
        break;
    // Another account's files, and packets no address filter sees. Everyday
    // tools ask for these too (sudo, ping), so they are not worth a log line
    // while capabilities are only watched.
    case CAP_SETUID:
    case CAP_SETGID:
    case CAP_NET_RAW:
    case CAP_NET_ADMIN:
        dangerous = cfg->enforce_priv;
        break;
    }
    if (!dangerous)
        return 0;

    if (!cfg->enforce_priv) {
        // audit-only
        log_violation(EV_CAPABILITY, tag, 0, 0, 0, 0, 0, 0, (__u32)cap);
        return 0;
    }
    log_violation(EV_CAPABILITY, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, (__u32)cap);
    bump(STAT_MEM_BLOCKED);
    return verdict(!cfg->log_only, EPERM);
}

// mount operations (container-escape / overlay-tamper hardening). Blocked for
// AGENT subtrees when enforce_priv, and for any non-trusted caller in hardening.
SEC("lsm/sb_mount")
int BPF_PROG(gs_sb_mount, const char *dev_name, const struct path *path,
             const char *type, unsigned long flags, void *data)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    bool block = (cfg->enforce_priv && tag == TAG_AGENT) || hardening_block(cfg, tag);
    if (!block)
        return 0;
    log_violation(EV_MOUNT, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, 0);
    bump(STAT_MEM_BLOCKED);
    return verdict(!cfg->log_only, EPERM);
}

SEC("lsm/move_mount")
int BPF_PROG(gs_move_mount, const struct path *from_path, const struct path *to_path)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    bool block = (cfg->enforce_priv && tag == TAG_AGENT) || hardening_block(cfg, tag);
    if (!block)
        return 0;
    log_violation(EV_MOUNT, tag, cfg->log_only ? 0 : 1, 0, 0, 0, 0, 0, 1);
    bump(STAT_MEM_BLOCKED);
    return verdict(!cfg->log_only, EPERM);
}

// ===================================================================
// EGRESS GUARD (supply-chain exfil block)
// ===================================================================

// True if an IPv6 address is loopback (::1), link-local (fe80::/10), or ULA
// (fc00::/7) - i.e. not a routable public destination.
static __always_inline bool v6_is_local(const __u8 *a, bool loopback_only)
{
    if (!loopback_only && a[0] == 0xfe && (a[1] & 0xc0) == 0x80)   // fe80::/10 link-local
        return true;
    if (!loopback_only && (a[0] & 0xfe) == 0xfc)                   // fc00::/7 unique-local
        return true;
    // ::1 loopback (and :: unspecified -> treat as local)
    bool high_zero = true;
#pragma unroll
    for (int i = 0; i < 15; i++)
        if (a[i] != 0)
            high_zero = false;
    if (high_zero && (a[15] == 1 || a[15] == 0))
        return true;
    return false;
}

// Deny agent/tainted subtrees a connection to a privileged daemon's socket.
//
// This closes delegation, which no filesystem hook can: the daemon performs the
// operation as root from its own untagged subtree, so the work is genuinely not
// the agent's by the time any path hook sees it. The boundary has to be drawn
// where the REQUEST is made.
//
// Scoped to the configured socket list, so ordinary unix-socket IPC (the X
// server, the session bus, the shield's own tooling) is untouched.
SEC("lsm/unix_stream_connect")
int BPF_PROG(gs_unix_connect, struct sock *sock, struct sock *other, struct sock *newsk)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;

    __u8 tag = current_tag();
    bool restricted = cfg->hardening_mode ? (tag != TAG_TRUSTED)
                                          : (tag == TAG_AGENT || tag == TAG_TAINTED);
    if (!restricted)
        return 0;

    // The peer's bound path lives on the unix_sock, so the existing
    // mount-correct reconstruction applies unchanged.
    struct unix_sock *u = (struct unix_sock *)other;
    struct dentry *d = BPF_CORE_READ(u, path.dentry);
    struct vfsmount *mnt = BPF_CORE_READ(u, path.mnt);
    if (!d || !mnt)
        return 0;                       // abstract socket (no path) - not ours

    int ret = 0;
    check_begin();
    struct path_info pi;
    inspect_path(cfg, d, mnt, RECON_SLOT_SRC, &pi);
    struct recon_buf *buf = get_recon_buf(RECON_SLOT_SRC);
    __u8 *scope = buf ? bpf_map_lookup_elem(&privileged_sockets, buf->data) : 0;
    if (scope && !(*scope == SOCKET_AGENTS_ONLY && tag == TAG_TAINTED)) {
        log_violation(EV_PRIV_SOCKET, tag, cfg->log_only ? 0 : 1, buf->data, pi.len, 0, 0, 0, 0);
        bump(STAT_MEM_BLOCKED);
        stamp(STAT_LAST_DENY_NS);
        ret = verdict(!cfg->log_only, EPERM);
    }
    check_end();
    return ret;
}

// Outbound guard: a TAINTED (build-tool) or AGENT subtree may only reach
// allowlisted destinations (private/loopback/link-local/CGNAT + operator CIDRs).
// Anything else is logged and, with enforce_egress, denied before a packet
// leaves, so the verdict does not depend on network reachability. Other
// processes are unaffected.
static __always_inline int egress_guard(struct sockaddr *address, __u16 fam)
{
    struct gs_config *cfg = get_config();
    if (!cfg || !cfg->ready)
        return 0;
    __u8 tag = current_tag();
    if (!is_confined_tag(tag))
        return 0;

    struct egress_lpm_key key = {};
    key.prefixlen = 32;
    __be16 dport;
    __u32 aux;
    if (fam == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)address;
        BPF_CORE_READ_INTO(&key.addr, sin, sin_addr);         // MSB-first bytes
        dport = BPF_CORE_READ(sin, sin_port);
    } else if (fam == AF_INET6) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)address;
        __u8 a[16] = {};
        BPF_CORE_READ_INTO(&a, sin6, sin6_addr);
        dport = BPF_CORE_READ(sin6, sin6_port);
        if (v6_is_local(a, cfg->egress_loopback_only))
            return 0;
        __u32 *w = (__u32 *)a;
        if (w[0] == 0 && w[1] == 0 && w[2] == bpf_htonl(0xffff)) {
            __builtin_memcpy(key.addr, &a[12], 4);            // ::ffff:a.b.c.d
            fam = AF_INET;
        }
    } else {
        return 0;                            // AF_UNIX / AF_NETLINK / other local
    }

    if (fam == AF_INET) {
        __u32 v4 = 0;
        __builtin_memcpy(&v4, key.addr, 4);
        // 0.0.0.0 means this host.
        if (v4 == 0 || bpf_map_lookup_elem(&egress_allow, &key))
            return 0;
        aux = bpf_ntohl(v4);
    } else {
        // No operator IPv6 allowlist: every global v6 destination counts as
        // public. The address does not fit in aux; 6 marks the family.
        aux = 6;
    }

    bool enforce = cfg->enforce_egress && !cfg->log_only;
    log_violation(EV_TAINTED_CONNECT, tag, enforce, 0, 0, 0, 0, bpf_ntohs(dport), aux);
    bump(STAT_MEM_BLOCKED);
    return verdict(enforce, EPERM);
}

SEC("lsm/socket_connect")
int BPF_PROG(gs_socket_connect, struct socket *sock, struct sockaddr *address, int addrlen)
{
    return egress_guard(address, BPF_CORE_READ(address, sa_family));
}

// A send that names its destination needs no connect: datagrams, raw sockets and
// TCP fast open. The kernel accepts AF_UNSPEC there as "the socket's family".
SEC("lsm/socket_sendmsg")
int BPF_PROG(gs_socket_sendmsg, struct socket *sock, struct msghdr *msg, int size)
{
    struct sockaddr *address = BPF_CORE_READ(msg, msg_name);
    if (!address || BPF_CORE_READ(msg, msg_namelen) <= 0)
        return 0;
    __u16 fam = BPF_CORE_READ(address, sa_family);
    if (fam == AF_UNSPEC)
        fam = BPF_CORE_READ(sock, sk, __sk_common.skc_family);
    return egress_guard(address, fam);
}
