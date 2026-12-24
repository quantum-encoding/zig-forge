// guardian_shield_loader.zig
// Guardian Shield v9 userspace loader / policy manager.
//
// Responsibilities:
//   1. Verify kernel prerequisites (>=5.19, BPF in the active LSM stack, BTF).
//   2. Resolve and open the BPF object (relative to the executable, or --obj).
//   3. Load it, populate all policy maps, then flip the runtime `ready` flag so
//      no hook enforces against an empty policy.
//   4. Attach every program (LSM + tp_btf) and PIN each link under
//      /sys/fs/bpf/guardian_shield/ so enforcement PERSISTS if the loader dies
//      (LSM links otherwise detach on fd close -> fail-open). FAIL-CLOSED: if
//      any single hook fails to attach, all links are torn down and the loader
//      refuses to run with partial protection.
//   5. Consume the violation + exec ring buffers and append JSON-Lines events.
//   6. `--unpin` tears the whole thing down (removes pins -> links detach).
//
// Build: see build.zig (targets glibc 2.39, links -lbpf, _FORTIFY_SOURCE=0).

const std = @import("std");
const evlog = @import("evidence_log.zig");
const pmounts = @import("policy_mounts.zig");

const c = @import("c");

// ===================================================================
// Kernel-mirrored structures (must match guardian_shield.bpf.c byte-for-byte)
// ===================================================================

// Must match guardian_shield.bpf.c. MAX_PATH_LEN was reduced to 128 so recon_ctx
// fits the BPF stack (bpf_loop requires a stack context).
const MAX_PATH_LEN = 128;
const MAX_EXE_NAME = 64;
const MAX_EXE_PATH = 256;

const PathLpmKey = extern struct {
    prefixlen: u32, // in BITS: 32 for dev + 8 per path byte
    dev: u32, // 0 = absolute path, else the filesystem `data` starts in
    data: [MAX_PATH_LEN]u8,
};

const PathId = extern struct {
    dev: u32,
    data: [MAX_PATH_LEN]u8,
};
const ANCESTOR_PROTECTED: u32 = 1;
const ANCESTOR_CRED: u32 = 2;

const FreeScope = extern struct {
    bit: u32,
    prefix_len: u32,
};

const PathRule = extern struct {
    prefix_len: u32, // in BYTES
    action: u8,
    _pad: u8,
    // Bitmask of guarded operations, bit (EV_x - 1). Occupies the old padding,
    // so the map value layout and size are unchanged.
    ops: u16,
};

// Operation bits, mirroring enum event_type in the BPF object (bit = EV - 1).
const OP_UNLINK: u16 = 1 << 0;
const OP_RENAME: u16 = 1 << 1;
const OP_CHMOD: u16 = 1 << 2;
const OP_TRUNCATE: u16 = 1 << 3;
const OP_LINK: u16 = 1 << 4;
const OP_SYMLINK: u16 = 1 << 5;
const OP_MKDIR: u16 = 1 << 6;
const OP_RMDIR: u16 = 1 << 7;
const OP_OPEN_WRITE: u16 = 1 << 8;
const OP_CREATE: u16 = 1 << 9;
const OP_CHOWN: u16 = 1 << 12;
const OPS_ALL: u16 = 0xFFFF;
// The set that stops a runaway `rm -rf` while leaving a working tree writable.
const OPS_DESTROY: u16 = OP_UNLINK | OP_RMDIR | OP_RENAME | OP_TRUNCATE;

fn opFromName(name: []const u8) ?u16 {
    const eq = std.mem.eql;
    if (eq(u8, name, "*") or eq(u8, name, "all")) return OPS_ALL;
    if (eq(u8, name, "destroy")) return OPS_DESTROY;
    if (eq(u8, name, "unlink") or eq(u8, name, "delete")) return OP_UNLINK;
    if (eq(u8, name, "rename") or eq(u8, name, "move")) return OP_RENAME;
    if (eq(u8, name, "chmod")) return OP_CHMOD;
    if (eq(u8, name, "chown")) return OP_CHOWN;
    if (eq(u8, name, "truncate")) return OP_TRUNCATE;
    if (eq(u8, name, "link")) return OP_LINK;
    if (eq(u8, name, "symlink")) return OP_SYMLINK;
    if (eq(u8, name, "mkdir")) return OP_MKDIR;
    if (eq(u8, name, "rmdir")) return OP_RMDIR;
    if (eq(u8, name, "open_write") or eq(u8, name, "write")) return OP_OPEN_WRITE;
    if (eq(u8, name, "create")) return OP_CREATE;
    return null;
}

fn specsFromCredentials(list: []const std.json.Value) ![]const PathSpec {
    const marked = try markedPaths("credential_paths", "readable", list);
    const out = try g_alloc.alloc(PathSpec, list.len);
    for (marked.paths, marked.flags, 0..) |p, readable, i|
        out[i] = .{ .path = p, .ops = if (readable) 0 else OPS_ALL };
    return out;
}

/// Plain string list -> all-ops specs (critical_paths).
fn specsFromStrings(list: []const []const u8) ![]const PathSpec {
    const out = try g_alloc.alloc(PathSpec, list.len);
    for (list, 0..) |p, i| out[i] = .{ .path = p, .ops = OPS_ALL };
    return out;
}

/// protected_paths entries: a bare string guards everything (back-compatible
/// with every config written before op masks existed); an object selects ops.
/// An unknown op name is a hard error - silently guarding less than the operator
/// asked for is the one failure mode this must never have.
fn specsFromValues(list: []const std.json.Value) ![]const PathSpec {
    const out = try g_alloc.alloc(PathSpec, list.len);
    for (list, 0..) |v, i| {
        switch (v) {
            .string => |s| out[i] = .{ .path = s, .ops = OPS_ALL },
            .object => |obj| {
                const pv = obj.get("path") orelse {
                    std.log.err("protected_paths[{d}]: object entry has no \"path\"", .{i});
                    return error.InvalidConfig;
                };
                const p = switch (pv) {
                    .string => |s| s,
                    else => {
                        std.log.err("protected_paths[{d}]: \"path\" must be a string", .{i});
                        return error.InvalidConfig;
                    },
                };
                var mask: u16 = OPS_ALL;
                if (obj.get("block")) |bv| {
                    switch (bv) {
                        .array => |arr| {
                            mask = 0; // empty list => FREE hole, intentionally
                            for (arr.items) |ov| {
                                const name = switch (ov) {
                                    .string => |s| s,
                                    else => {
                                        std.log.err("protected_paths[{d}]: \"block\" entries must be strings", .{i});
                                        return error.InvalidConfig;
                                    },
                                };
                                mask |= opFromName(name) orelse {
                                    std.log.err("protected_paths[{d}]: unknown operation '{s}'", .{ i, name });
                                    return error.InvalidConfig;
                                };
                            }
                        },
                        else => {
                            std.log.err("protected_paths[{d}]: \"block\" must be an array", .{i});
                            return error.InvalidConfig;
                        },
                    }
                }
                out[i] = .{ .path = p, .ops = mask };
            },
            else => {
                std.log.err("protected_paths[{d}]: must be a string or an object", .{i});
                return error.InvalidConfig;
            },
        }
    }
    return out;
}

/// exempt_exes entries. By default the exemption covers the program itself and
/// ends when a process it started runs something else. `children` extends it to
/// everything below the program while it runs as real root - package managers need that when the trees their
/// install scripts write to are guarded - and so hands an exemption to any code
/// the program can be told to run.
fn specsFromExempt(list: []const std.json.Value) !struct { paths: []const []const u8, children: []const bool } {
    const marked = try markedPaths("exempt_exes", "children", list);
    return .{ .paths = marked.paths, .children = marked.flags };
}

const MarkedPaths = struct { paths: []const []const u8, flags: []const bool };

/// A list whose entries are a path, or an object with "path" and one optional
/// boolean. A misspelled or mistyped entry is an error, never a silent default.
fn markedPaths(list_name: []const u8, flag_name: []const u8, list: []const std.json.Value) !MarkedPaths {
    const paths = try g_alloc.alloc([]const u8, list.len);
    const flags = try g_alloc.alloc(bool, list.len);
    for (list, 0..) |v, i| {
        flags[i] = false;
        switch (v) {
            .string => |s| paths[i] = s,
            .object => |obj| {
                const pv = obj.get("path") orelse .null;
                const cv = obj.get(flag_name);
                const known: usize = if (cv == null) 1 else 2;
                if (pv != .string or (cv != null and cv.? != .bool) or obj.count() != known) {
                    std.log.err("{s}[{d}]: an object needs a string \"path\" and may have a boolean \"{s}\", nothing else", .{ list_name, i, flag_name });
                    return error.InvalidConfig;
                }
                paths[i] = pv.string;
                if (cv) |v2| flags[i] = v2.bool;
            },
            else => {
                std.log.err("{s}[{d}]: must be a string or an object", .{ list_name, i });
                return error.InvalidConfig;
            },
        }
    }
    return .{ .paths = paths, .flags = flags };
}

/// One protected-path entry after normalisation. JSON accepts either form:
///   "/some/path"                                -> guards ALL operations
///   {"path": "/p", "block": ["unlink","rmdir"]} -> guards only those
/// An EMPTY block list is meaningful rather than a no-op: because the trie is
/// longest-prefix, it punches a FREE hole under a broader guarded prefix.
const PathSpec = struct {
    path: []const u8,
    ops: u16,
};

const ScopedFree = struct {
    scope: []const u8,
    names: []const []const u8 = &.{},
};

const FREE_SCOPE_GLOBAL: u32 = 0x8000_0000;

const GsConfig = extern struct {
    ready: u8,
    enforce_fs: u8,
    enforce_mem: u8,
    enforce_priv: u8,
    log_only: u8,
    hardening_mode: u8,
    enforce_cred_read: u8,
    enforce_egress: u8,
    exempt_env_check: u8,
    egress_loopback_only: u8,
    enforce_signals: u8,
    _pad: [1]u8 = .{0},
    host_mnt_ns: u32,
};

// Mirrors struct egress_lpm_key (egress_allow trie key). addr in network order.
const EgressKey = extern struct {
    prefixlen: u32, // bits
    addr: [4]u8,
};

// Mirrors struct proc_tag in guardian_shield.bpf.c (agent_pids value).
const ProcTag = extern struct {
    tag: u8,
    base: u8 = 0,
    root_tgid: u32,
    since_ns: u64,
};

// Mirrors struct exe_id (trusted_inodes key). Kernel s_dev is MKDEV(maj,min) =
// (maj << 20) | min (MINORBITS=20).
const ExeId = extern struct {
    ino: u64,
    dev: u32,
    _pad: u32 = 0,
};

// Mirror TAG_* in guardian_shield.bpf.c.
const EXE_LISTED: u8 = 1;
const EXE_WITH_CHILDREN: u8 = 2;
const SOCKET_AGENTS_ONLY: u8 = 2;
const TAG_AGENT: u8 = 1;
const TAG_EXEMPT: u8 = 2;
const TAG_TRUSTED: u8 = 3;
const TAG_TAINTED: u8 = 4;
const MINORBITS: u5 = 20;

const ViolationEvent = extern struct {
    timestamp: u64,
    pid: u32,
    tid: u32,
    uid: u32,
    gid: u32,
    target_pid: u32,
    aux: u32,
    event_type: u8,
    tag: u8,
    enforced: u8,
    _pad: u8,
    comm: [16]u8,
    path: [MAX_PATH_LEN]u8,
    target_path: [MAX_PATH_LEN]u8,
};

const ExecEvent = extern struct {
    pid: u32,
    tag: u32,
    filename: [MAX_EXE_PATH]u8,
};

// ===================================================================
// Config
// ===================================================================

const RawConfig = struct {
    // Elements are either a JSON string (guard all ops) or an object
    // {"path": ..., "block": [...]}. Kept as Value so both forms parse; see
    // specsFromValues().
    protected_paths: []const std.json.Value = &.{},
    critical_paths: []const []const u8 = &.{},
    // Each entry is a path, or {"path": ..., "readable": true} for a folder inside
    // a closed one that stays open.
    credential_paths: []const std.json.Value = &.{},
    // Unix sockets of daemons that act as root on request. An agent that can
    // reach one of these can ask it to do what the agent itself is denied.
    // Each entry is a path, or {"path": ..., "agents_only": true} for a socket
    // that ordinary programs started by build tools need, such as the session bus.
    privileged_sockets: []const std.json.Value = &.{},
    agent_exes: []const []const u8 = &.{},
    // Accounts (names or numbers) whose every program is an agent's, such as the
    // user of a service that runs agents' commands.
    agent_users: []const []const u8 = &.{},
    // Each entry is a path, or {"path": ..., "children": true} to let the programs
    // it starts keep the exemption too. See specsFromExempt().
    exempt_exes: []const std.json.Value = &.{},
    trusted_exes: []const []const u8 = &.{},
    build_exes: []const []const u8 = &.{},
    // Regenerable-output directory basenames. Any path with one of these as a
    // COMPONENT is exempt from the destructive guard, at any depth.
    free_basenames: []const []const u8 = &.{},
    // Per-tree exemptions. A name here is free ONLY under its scope, so `dist`
    // can be regenerable output under a websites tree and still be guarded
    // source anywhere else. Each scope declares its own names; up to 31 scopes.
    scoped_free_basenames: []const ScopedFree = &.{},
    egress_allow: []const []const u8 = &.{},
    enforce_fs: bool = true,
    enforce_mem: bool = true,
    enforce_priv: bool = false,
    log_only: bool = false,
    hardening_mode: bool = false,
    enforce_cred_read: bool = true,
    enforce_egress: bool = true,
    // Guard the shield's own files (pins, loader, object, config, logs) against
    // whoever the posture restricts, whatever the path lists say.
    self_protect: bool = true,
    // Withhold an exemption from a program started with LD_* or GCONV_PATH set.
    exempt_env_check: bool = true,
    // Leave private and link-local networks out of the built-in egress allowlist.
    // Cloud metadata servers, which hand out the machine's credentials, answer on
    // link-local addresses.
    egress_loopback_only: bool = false,
    // Refuse signals from an agent to processes it did not start.
    enforce_signals: bool = false,
    // Size of the process tag table. A confined process cannot fork while it is
    // full.
    max_tagged_processes: u32 = 65536,
    pin_dir: []const u8 = "/sys/fs/bpf/guardian_shield",
    log_file: []const u8 = "/var/log/guardian_shield.jsonl",
    // Bounded logging (evidence_log.zig). `log_file` stays the world-readable
    // live feed `baton shield` tails, now capped; the complete, hash-chained
    // record goes to `evidence_dir`, which must be on its own filesystem.
    feed_max_bytes: u64 = 64 << 20,
    evidence_dir: []const u8 = "",
    evidence_segment_bytes: u64 = 256 << 20,
    evidence_min_free_bytes: u64 = 1 << 30,
    // Only for a DEDICATED evidence volume: refuse evidence writes while its
    // mount is absent, instead of writing into the bare mount point on /.
    evidence_require_mount: bool = false,
    repeat_window_s: u32 = 30,
};

// ===================================================================
// Globals for the C-ABI ring buffer callbacks
// ===================================================================

/// The event sink: repeat suppression, capped feed, chained evidence record.
/// A global because the ring-buffer callbacks are C-ABI with no context.
var g_sink: evlog.Sink = undefined;
var g_sink_ready = false;
const g_alloc = std.heap.c_allocator;

const MAX_PATH_BYTES = 4096;

/// Name of the process tag table in the pin directory, next to the links.
const TAG_MAP_PIN = "agent_pids";

/// Hand one event to the sink. Returns true if it was written (first sighting
/// in its window), false if it was counted as a repeat.
fn logRecord(key: u64, json: []const u8) bool {
    if (!g_sink_ready) return true;
    return g_sink.record(key, json, monotonicNs());
}

// ===================================================================
// main
// ===================================================================

const STATUS_MAX_AGE_S = 60;

const Args = struct {
    config_path: []const u8 = "config.json",
    obj_override: ?[]const u8 = null,
    unpin: bool = false,
    verbose: bool = false,
    status: bool = false,
    verify_evidence: bool = false,
};

/// Print the enforcement verdict and exit non-zero when it is not ENFORCING.
///
/// Reads the snapshot the running loader publishes rather than the kernel, so
/// it needs no privilege - and so a STALE file is itself a finding: if the
/// loader is gone the verdict stops being refreshed, and saying so is more
/// honest than reporting whatever it last said.
fn printStatus(cfg: RawConfig) !u8 {
    var path_buf: [512]u8 = undefined;
    var zpath_buf: [512]u8 = undefined;
    const stats_path = std.fmt.bufPrint(&path_buf, "{s}.stats", .{cfg.log_file}) catch return 2;

    var buf: [4096]u8 = undefined;
    const txt = readSmall(stats_path, &buf) catch {
        std.debug.print("verdict     : UNKNOWN - no status snapshot at {s}\n", .{stats_path});
        std.debug.print("              The loader publishes this every ~10s; its absence means it is\n", .{});
        std.debug.print("              not running, or never got far enough to publish one.\n", .{});
        return 2;
    };

    // The file outlives the loader that wrote it, so its age decides whether it
    // says anything about now.
    var st: c.struct_stat = undefined;
    const now = c.time(null);
    const zpath = std.fmt.bufPrintSentinel(&zpath_buf, "{s}", .{stats_path}, 0) catch return 2;
    if (c.stat(zpath.ptr, &st) != 0) return 2;
    const age = now - st.st_mtim.tv_sec;
    if (age > STATUS_MAX_AGE_S or age < -STATUS_MAX_AGE_S) {
        std.debug.print("verdict     : UNKNOWN - the last status is {d}s old\n", .{age});
        std.debug.print("              The loader refreshes it every ~10s, so it is not running. Pinned hooks\n", .{});
        std.debug.print("              may still enforce: check the pin directory as root.\n", .{});
        return 2;
    }

    const field = struct {
        fn get(hay: []const u8, key: []const u8) ?[]const u8 {
            var kb: [64]u8 = undefined;
            const pat = std.fmt.bufPrint(&kb, "\"{s}\":", .{key}) catch return null;
            const i = std.mem.indexOf(u8, hay, pat) orelse return null;
            var rest = hay[i + pat.len ..];
            if (rest.len > 0 and rest[0] == '"') {
                rest = rest[1..];
                const e = std.mem.indexOfScalar(u8, rest, '"') orelse return null;
                return rest[0..e];
            }
            const e = std.mem.indexOfAny(u8, rest, ",}") orelse return null;
            return rest[0..e];
        }
    };

    const verdict = field.get(txt, "verdict") orelse "UNKNOWN";
    const expected = field.get(txt, "hooks_expected") orelse "?";
    const pinned = field.get(txt, "hooks_pinned") orelse "?";
    const missing = field.get(txt, "missing_hook") orelse "";
    const check_age = field.get(txt, "last_check_age_s") orelse "-1";
    const deny_age = field.get(txt, "last_deny_age_s") orelse "-1";
    const uptime = field.get(txt, "uptime_s") orelse "?";

    std.debug.print("verdict     : {s}  ({s}/{s} hooks pinned)\n", .{ verdict, pinned, expected });
    if (!std.mem.eql(u8, verdict, "ENFORCING"))
        std.debug.print("              MISSING HOOK: {s} - enforcement is INCOMPLETE.\n", .{missing});
    std.debug.print("uptime      : {s}s (counters below are for THIS instance, not all time)\n", .{uptime});

    // Positive evidence that the kernel side is live, not just attached.
    if (std.mem.eql(u8, check_age, "-1")) {
        std.debug.print("activity    : NO filesystem check has run since load.\n", .{});
        std.debug.print("              Hooks can be attached and still see nothing if process\n", .{});
        std.debug.print("              tagging is broken - treat a long silence as suspect.\n", .{});
    } else {
        // "-1" means not since this instance loaded. Printing it as "-1s ago"
        // is the same class of misleading output this verdict exists to kill.
        var dbuf: [48]u8 = undefined;
        const deny_txt = if (std.mem.eql(u8, deny_age, "-1"))
            "never (this instance)"
        else
            std.fmt.bufPrint(&dbuf, "{s}s ago", .{deny_age}) catch "?";
        std.debug.print("activity    : last check {s}s ago, last denial {s}\n", .{ check_age, deny_txt });
    }

    return if (std.mem.eql(u8, verdict, "ENFORCING")) 0 else 1;
}

pub fn main(init: std.process.Init) !void {
    var args = Args{};
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next(); // argv[0]
    var expect_obj = false;
    while (it.next()) |a| {
        if (expect_obj) {
            args.obj_override = try g_alloc.dupe(u8, a);
            expect_obj = false;
        } else if (std.mem.eql(u8, a, "--status")) {
            args.status = true;
        } else if (std.mem.eql(u8, a, "--verify-evidence")) {
            args.verify_evidence = true;
        } else if (std.mem.eql(u8, a, "--unpin")) {
            args.unpin = true;
        } else if (std.mem.eql(u8, a, "--verbose")) {
            args.verbose = true;
        } else if (std.mem.eql(u8, a, "--obj")) {
            expect_obj = true;
        } else if (std.mem.startsWith(u8, a, "--")) {
            return fail("unknown flag");
        } else {
            args.config_path = try g_alloc.dupe(u8, a);
        }
    }
    if (expect_obj) return fail("--obj requires a path argument");

    // Quiet libbpf's info/debug chatter unless --verbose (default keeps the
    // built-in warn/err handler which is useful for verifier diagnostics).
    if (!args.verbose)
        _ = c.libbpf_set_print(null);

    // Load config first (needed for pin_dir in both modes).
    const parsed = loadConfig(args.config_path) catch |e| {
        std.log.err("failed to load config '{s}': {t}", .{ args.config_path, e });
        return e;
    };
    defer parsed.deinit();
    const cfg = parsed.value;

    if (args.status) {
        const rc = try printStatus(cfg);
        std.process.exit(rc);
    }

    if (args.verify_evidence) {
        if (cfg.evidence_dir.len == 0) return fail("no evidence_dir in the config");
        const r = evlog.verifyDir(g_alloc, cfg.evidence_dir) catch |e| {
            std.log.err("cannot read evidence in '{s}': {t}", .{ cfg.evidence_dir, e });
            std.process.exit(2);
        };
        if (r.bad_segment) |seg| {
            std.debug.print("evidence    : CHAIN BROKEN at {s} line {d} ({d} lines verified before it, {d} segments)\n", .{ seg, r.bad_line, r.lines, r.segments });
            std.process.exit(1);
        }
        std.debug.print("evidence    : INTACT - {d} lines across {d} segments, hash chain verified\n", .{ r.lines, r.segments });
        std.process.exit(0);
    }

    if (args.unpin) {
        try teardown(cfg.pin_dir);
        var sbuf: [512]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&sbuf, "{s}.stats", .{cfg.log_file}, 0)) |z| {
            _ = c.unlink(z.ptr); // it described the hooks that were just removed
        } else |_| {}
        std.log.info("Guardian Shield v9: unpinned and detached.", .{});
        return;
    }

    try prereqChecks();

    const obj_path = try resolveObjPath(g_alloc, args.obj_override);
    defer g_alloc.free(obj_path);
    std.log.info("Guardian Shield v9 loader: object = {s}", .{obj_path});

    var loader = Loader.init(cfg);
    defer loader.deinit();

    try loader.collectSelfPaths(args.config_path, obj_path);
    try loader.open(obj_path);
    try loader.load();
    try loader.populateMaps();
    try loader.tagSelfTrusted(); // loader tree = TAG_TRUSTED before enforcement
    loader.started_ns = monotonicNs();
    // The tracker must be attached before the sweep, or a process forked in
    // between would be seen by neither. The previous instance's pins are only
    // replaced once this one enforces, so a reload leaves no gap.
    try loader.attachAll(); // fail-closed
    try loader.adoptTags(); // what the previous instance knew
    try loader.retagRunningProcesses(); // agents that predate any instance
    try loader.setReady(); // enforcement goes live here
    try loader.pinAll(); // fail-closed

    std.log.info("Guardian Shield v9 ACTIVE: {d} hooks pinned under {s} (mode={s}, enforce_fs={}, enforce_mem={}, enforce_priv={}, log_only={}).", .{
        loader.link_count, cfg.pin_dir,
        if (cfg.hardening_mode) "HARDENING (default-deny, self-protecting)" else "agent-containment",
        cfg.enforce_fs, cfg.enforce_mem, cfg.enforce_priv, cfg.log_only,
    });

    g_sink.init(.{
        .feed_path = cfg.log_file,
        .feed_max_bytes = cfg.feed_max_bytes,
        .evidence_dir = cfg.evidence_dir,
        .segment_max_bytes = cfg.evidence_segment_bytes,
        .min_free_bytes = cfg.evidence_min_free_bytes,
        .require_mount = cfg.evidence_require_mount,
        .repeat_window_ns = @as(u64, cfg.repeat_window_s) * std.time.ns_per_s,
    }, monotonicNs());
    g_sink_ready = true;
    defer if (g_sink_ready) g_sink.deinit(monotonicNs());

    // Note: no SIGINT handler is installed. On termination the pinned LSM links
    // PERSIST (that is the whole point); use `--unpin` to remove enforcement.
    _ = c.signal(c.SIGHUP, onHangup);
    try loader.eventLoop();

    // SIGHUP: start over in the same process, so that the new policy takes over
    // from this one without a moment in which nothing enforces.
    std.log.info("reloading: the current policy stays in force until the new one is.", .{});
    g_sink.deinit(monotonicNs());
    g_sink_ready = false;
    try reexec(init.minimal.args);

}

var g_reload = std.atomic.Value(bool).init(false);

fn onHangup(_: c_int) callconv(.c) void {
    g_reload.store(true, .monotonic);
}

/// Replace this process with the loader file as it is on disk now, same
/// arguments. A failed reload exits; the pinned hooks keep the old policy.
fn reexec(args: std.process.Args) !void {
    const exe = realPath("/proc/self/exe") orelse return error.NoSelfPath;
    // After an upgrade the running file is gone and the kernel marks its path.
    const path = if (std.mem.endsWith(u8, exe, " (deleted)")) exe[0 .. exe.len - 10] else exe;
    var argv: std.ArrayListUnmanaged(?[*:0]u8) = .empty;
    var it = std.process.Args.Iterator.init(args);
    while (it.next()) |a| try argv.append(g_alloc, try g_alloc.dupeSentinel(u8, a, 0));
    try argv.append(g_alloc, null);
    _ = c.execv((try g_alloc.dupeSentinel(u8, path, 0)).ptr, @ptrCast(argv.items.ptr));
    std.log.err("reload failed: cannot execute '{s}'", .{path});
    return error.ReloadFailed;
}

fn fail(msg: []const u8) error{InvalidArgs} {
    std.log.err("{s}", .{msg});
    std.log.err("usage: guardian_shield_loader <config.json> [--obj <path>] [--verbose] [--unpin] [--status] [--verify-evidence]", .{});
    return error.InvalidArgs;
}

// ===================================================================
// Prerequisites
// ===================================================================

fn prereqChecks() !void {
    // 1. Kernel >= 5.19: bpf_loop (5.17) and the flags argument of path_rename.
    var buf: [128]u8 = undefined;
    const rel = readSmall("/proc/sys/kernel/osrelease", &buf) catch {
        std.log.err("cannot read /proc/sys/kernel/osrelease", .{});
        return error.PrereqFailed;
    };
    const major, const minor = parseKernel(rel) orelse {
        std.log.err("cannot parse kernel version from '{s}'", .{rel});
        return error.PrereqFailed;
    };
    if (major < 5 or (major == 5 and minor < 19)) {
        std.log.err("kernel {d}.{d} < 5.19 - the shield's hooks cannot attach. Upgrade the kernel.", .{ major, minor });
        return error.PrereqFailed;
    }

    // 2. bpf in the active LSM stack
    var lbuf: [512]u8 = undefined;
    const lsm = readSmall("/sys/kernel/security/lsm", &lbuf) catch {
        std.log.err("cannot read /sys/kernel/security/lsm (securityfs not mounted?)", .{});
        printLsmRemediation();
        return error.PrereqFailed;
    };
    if (!lsmHasBpf(lsm)) {
        std.log.err("'bpf' is NOT in the active LSM stack: {s}", .{lsm});
        printLsmRemediation();
        return error.PrereqFailed;
    }

    // 3. Kernel BTF present (CO-RE)
    if (c.access("/sys/kernel/btf/vmlinux", c.F_OK) != 0) {
        std.log.err("/sys/kernel/btf/vmlinux missing - kernel lacks CONFIG_DEBUG_INFO_BTF.", .{});
        return error.PrereqFailed;
    }

    std.log.info("prereqs OK: kernel {d}.{d}, bpf-LSM active, BTF present.", .{ major, minor });
}

fn printLsmRemediation() void {
    std.log.err("Remediation: add bpf to the LSM list on the kernel cmdline, e.g.", .{});
    std.log.err("  GRUB_CMDLINE_LINUX=\"... lsm=landlock,lockdown,yama,integrity,apparmor,bpf\"", .{});
    std.log.err("  then: sudo grub-mkconfig -o /boot/grub/grub.cfg  (or update-grub) && reboot", .{});
}

fn parseKernel(rel: []const u8) ?struct { u32, u32 } {
    var it = std.mem.splitScalar(u8, rel, '.');
    const maj_s = it.next() orelse return null;
    const min_s = it.next() orelse return null;
    const maj = std.fmt.parseInt(u32, std.mem.trim(u8, maj_s, " \n\r\t"), 10) catch return null;
    // minor may carry a suffix like "1-arch2"; take the leading digits.
    var end: usize = 0;
    while (end < min_s.len and std.ascii.isDigit(min_s[end])) : (end += 1) {}
    if (end == 0) return null;
    const min = std.fmt.parseInt(u32, min_s[0..end], 10) catch return null;
    return .{ maj, min };
}

fn lsmHasBpf(lsm: []const u8) bool {
    var it = std.mem.splitScalar(u8, std.mem.trim(u8, lsm, " \n\r\t"), ',');
    while (it.next()) |tok| {
        if (std.mem.eql(u8, tok, "bpf")) return true;
    }
    return false;
}

// Read a whole small (proc/sys) file into `buf` via libc; return trimmed slice.
fn readSmall(path: []const u8, buf: []u8) ![]const u8 {
    var zbuf: [MAX_PATH_BYTES]u8 = undefined;
    const zpath = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0);
    const fd = c.open(zpath.ptr, c.O_RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var total: usize = 0;
    while (total < buf.len) {
        const n = c.read(fd, buf.ptr + total, buf.len - total);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        total += @intCast(n);
    }
    return std.mem.trim(u8, buf[0..total], " \n\r\t");
}

// ===================================================================
// Object path resolution
// ===================================================================

fn resolveObjPath(alloc: std.mem.Allocator, override: ?[]const u8) ![]u8 {
    if (override) |o| return alloc.dupe(u8, o);

    // Resolve <exe_dir> via /proc/self/exe, then probe candidates next to it.
    var exe_buf: [MAX_PATH_BYTES]u8 = undefined;
    const n = c.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    const dir = if (n > 0)
        (std.fs.path.dirname(exe_buf[0..@intCast(n)]) orelse ".")
    else
        ".";

    const candidates = [_][]const u8{
        "guardian_shield.bpf.o",
        "build/guardian_shield.bpf.o",
        "bpf/guardian_shield.bpf.o",
    };
    for (candidates) |cand| {
        const p = try std.fs.path.join(alloc, &.{ dir, cand });
        var zbuf: [MAX_PATH_BYTES]u8 = undefined;
        const zp = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{p}, 0) catch {
            alloc.free(p);
            continue;
        };
        if (c.access(zp.ptr, c.F_OK) == 0) return p;
        alloc.free(p);
    }
    return alloc.dupe(u8, "build/guardian_shield.bpf.o");
}

// ===================================================================
// Loader
// ===================================================================

const Loader = struct {
    cfg: RawConfig,
    obj: ?*c.bpf_object = null,
    links: std.ArrayListUnmanaged(*c.bpf_link) = .empty,
    v_rb: ?*c.ring_buffer = null,
    link_count: usize = 0,
    // Allowlists AFTER vetting, kept so the /proc re-tag classifies live
    // processes by exactly what was loaded - not by what the config asked for.
    vetted_exempt: []const []const u8 = &.{},
    vetted_trusted: []const []const u8 = &.{},
    // Pin paths this instance created, kept so the watchdog can re-verify that
    // the hooks it reported are STILL there. Without this the loader's only
    // claim about enforcement is one it made once, at startup, and never
    // rechecked.
    pin_paths: std.ArrayListUnmanaged([]const u8) = .empty,
    degraded: bool = false,
    started_ns: u64 = 0,
    /// The shield's own files, guarded in addition to the configured paths.
    self_paths: []const []const u8 = &.{},
    /// This executable may carry the TRUSTED tag (root-owned, nobody else can
    /// write it or replace it).
    self_trusted: bool = false,
    host_mnt_ns: u32 = 0,
    /// Everything loaded by absolute path, kept to derive the per-filesystem
    /// entries again when the mount table changes.
    policy: std.ArrayListUnmanaged(PolicyEntry) = .empty,
    mounts_hash: u64 = 0,
    fs_table: FsTable = .empty,
    prog_fds: std.ArrayListUnmanaged(c_int) = .empty,
    agent_uids: std.ArrayListUnmanaged(u32) = .empty,

    fn init(cfg: RawConfig) Loader {
        return .{ .cfg = cfg };
    }

    fn deinit(self: *Loader) void {
        if (self.v_rb) |rb| c.ring_buffer__free(rb);
        // Note: we intentionally do NOT destroy links on normal exit - they are
        // pinned and must persist. Links are only destroyed on the fail-closed
        // error path (see attachAndPin) before deinit runs.
        self.links.deinit(g_alloc);
        if (self.obj) |o| c.bpf_object__close(o);
    }

    fn open(self: *Loader, path: []const u8) !void {
        var pbuf: [MAX_PATH_BYTES]u8 = undefined;
        const z = try std.fmt.bufPrintSentinel(&pbuf, "{s}", .{path}, 0);
        const o = c.bpf_object__open_file(z.ptr, null);
        if (o == null) {
            std.log.err("bpf_object__open_file failed for {s}", .{path});
            return error.OpenFailed;
        }
        self.obj = o;
        const tags = c.bpf_object__find_map_by_name(o, "agent_pids") orelse return error.MapNotFound;
        if (c.bpf_map__set_max_entries(tags, @max(self.cfg.max_tagged_processes, 256)) != 0)
            return error.MapUpdateFailed;
    }

    /// Work out which files are the shield's own and whether this executable is
    /// safe to trust.
    fn collectSelfPaths(self: *Loader, config_path: []const u8, obj_path: []const u8) !void {
        const exe = realPath("/proc/self/exe") orelse return error.NoSelfPath;
        const chk = exeEntryCheck(exe);
        self.self_trusted = chk.verdict == .ok;
        if (!self.self_trusted) {
            if (self.cfg.hardening_mode) {
                std.log.err("refusing hardening_mode: this loader ('{s}') is {s}. It must be trusted to unload the shield, and whoever can write it would get that trust. Install it root-owned (./install.sh).", .{ exe, chk.reason });
                return error.UnsafeLoaderPath;
            }
            std.log.warn("this loader ('{s}') is {s}: it gets no TRUSTED tag. Install it root-owned.", .{ exe, chk.reason });
        }
        if (!self.cfg.self_protect) return;

        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        try list.append(g_alloc, self.cfg.pin_dir);
        if (self.self_trusted) {
            try list.append(g_alloc, exe);
            for ([_][]const u8{ config_path, obj_path }) |p|
                if (realPath(p)) |r| try list.append(g_alloc, r);
        }
        // Under hardening_mode the guard also applies to log rotation tools, so
        // the logs are left to the configured critical_paths.
        if (!self.cfg.hardening_mode) {
            if (self.cfg.evidence_dir.len > 0) try list.append(g_alloc, self.cfg.evidence_dir);
            if (self.cfg.log_file.len > 0) {
                try list.append(g_alloc, self.cfg.log_file);
                for ([_][]const u8{ ".1", ".stats" }) |suffix|
                    try list.append(g_alloc, try std.mem.concat(g_alloc, u8, &.{ self.cfg.log_file, suffix }));
            }
        }
        self.self_paths = list.items;
    }

    fn load(self: *Loader) !void {
        const o = self.obj orelse return error.NoObject;
        const rc = c.bpf_object__load(o);
        if (rc != 0) {
            std.log.err("bpf_object__load failed rc={d} (need root/CAP_BPF+CAP_SYS_ADMIN; check verifier log with --verbose)", .{rc});
            return error.LoadFailed;
        }
    }

    fn mapFd(self: *Loader, name: [:0]const u8) !c_int {
        const o = self.obj orelse return error.NoObject;
        const fd = c.bpf_object__find_map_fd_by_name(o, name.ptr);
        if (fd < 0) {
            std.log.err("map not found: {s}", .{name});
            return error.MapNotFound;
        }
        return fd;
    }

    fn populateMaps(self: *Loader) !void {
        // --- protected_paths (LPM trie). In hardening mode the trie protects
        // the CRITICAL set against everyone-but-trusted; otherwise the agent-mode
        // protected_paths against agents. ---
        // critical_paths is a plain string list (hardening is deliberately
        // all-or-nothing); protected_paths carries per-entry operation masks.
        const path_src: []const PathSpec = if (self.cfg.hardening_mode)
            try specsFromStrings(self.cfg.critical_paths)
        else
            try specsFromValues(self.cfg.protected_paths);
        var st: c.struct_stat = undefined;
        if (c.stat("/proc/1/ns/mnt", &st) == 0) {
            self.host_mnt_ns = @truncate(st.st_ino);
        } else {
            std.log.warn("cannot read the host mount namespace: exempt programs will stay confined.", .{});
        }
        const n_paths = try self.addPolicy(.protected, path_src);
        _ = try self.addPolicy(.protected, try specsFromStrings(self.self_paths));

        // --- credential_paths (LPM trie). The crown-jewel AssetMap; read-denied
        // for TAINTED/AGENT subtrees regardless of posture. Read-gating is not an
        // op in the mask, so these are always all-ops. ---
        const n_creds = try self.addPolicy(.credential, try specsFromCredentials(self.cfg.credential_paths));

        // --- basename classifiers ---
        try self.populateBasenameMap("agent_exe_names", self.cfg.agent_exes);
        try self.populateAgentUsers();
        try self.populateBasenameMap("build_exe_names", self.cfg.build_exes);
        try self.populateFreeNames();

        // --- full-path allowlists ---
        // Vetted before they are loaded: these two lists are matched on the exec
        // path string, so an entry the confined uid can write is an escape.
        const exempt = try specsFromExempt(self.cfg.exempt_exes);
        const exempt_ok = try vetExeAllowlist("exempt_exes", exempt.paths, false);
        const trusted_ok = try vetExeAllowlist("trusted_exes", self.cfg.trusted_exes, true);
        try self.populateSocketMap();
        self.vetted_exempt = exempt_ok;
        self.vetted_trusted = trusted_ok;
        try self.populateExeMap("exempt_exes", exempt_ok, EXE_LISTED);
        for (exempt.paths, exempt.children) |p, children| {
            if (!children) continue;
            const one = try vetExeAllowlist("exempt_exes", &.{p}, false);
            if (one.len == 0) continue;
            std.log.warn("exempt program '{s}': as root, everything it starts is exempt too.", .{one[0]});
            try self.populateExeMap("exempt_exes", one, EXE_WITH_CHILDREN);
        }
        try self.populateExeMap("trusted_exes", trusted_ok, EXE_LISTED); // MUST include the loader
        // --- trusted_inodes ({ino,dev}). Trust the loader by exe identity so a
        // relative-path --unpin still matches (path-string match would fail). ---
        try self.populateTrustedInodes();

        // --- the same policy keyed by filesystem, for private mount namespaces ---
        _ = try self.syncMounts();

        // --- egress_allow (IPv4 CIDR trie): built-in private ranges + operator ---
        const n_egress = try self.populateEgress();

        // --- runtime_cfg (flags set, ready=0 until attach completes) ---
        const cfg_fd = try self.mapFd("runtime_cfg");
        var k0: u32 = 0;
        var gc = self.buildConfig(0);
        if (c.bpf_map_update_elem(cfg_fd, &k0, &gc, c.BPF_ANY) != 0)
            return error.MapUpdateFailed;

        std.log.info("policy loaded: {d} {s} paths, {d} credential paths, {d} agent exes, {d} build exes, {d} trusted, {d} egress CIDRs, {d} free basenames (hardening={}, cred_read={}, egress={}).", .{
            n_paths,
            if (self.cfg.hardening_mode) "critical" else "protected",
            n_creds,
            self.cfg.agent_exes.len,
            self.cfg.build_exes.len,
            trusted_ok.len, // what actually loaded, not what was configured
            n_egress,
            self.cfg.free_basenames.len,
            self.cfg.hardening_mode,
            self.cfg.enforce_cred_read,
            self.cfg.enforce_egress,
        });

        // A free basename is a deliberate hole in every guarded prefix. Name
        // them individually at load time: a count in a summary line is too easy
        // to skim past for something that disables enforcement by path shape.
        for (self.cfg.free_basenames) |b|
            std.log.warn("free basename '{s}': destructive ops are ALLOWED at any depth under a component of this name.", .{b});
    }

    // Built-in egress allowlist: loopback, RFC1918 private, link-local, CGNAT.
    // Always inserted so LAN/localhost/registry-mirror-on-LAN work even if the
    // operator's egress_allow omits them; operator CIDRs are added on top.
    const EGRESS_DEFAULTS = [_][]const u8{
        "127.0.0.0/8",   "10.0.0.0/8",     "172.16.0.0/12",
        "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10",
    };

    fn populateEgress(self: *Loader) !usize {
        const fd = try self.mapFd("egress_allow");
        var n: usize = 0;
        const defaults: []const []const u8 = if (self.cfg.egress_loopback_only) EGRESS_DEFAULTS[0..1] else &EGRESS_DEFAULTS;
        for (defaults) |cidr| {
            if (insertCidr(fd, cidr)) n += 1;
        }
        for (self.cfg.egress_allow) |cidr| {
            if (insertCidr(fd, cidr)) n += 1;
        }
        return n;
    }

    /// Load a list of path prefixes (trailing '/' stripped; stored WITHOUT it, as
    /// the kernel boundary check requires). Returns how many were loaded.
    ///
    /// The kernel matches resolved paths, so an entry that goes through a symlink
    /// is loaded a second time under its real path. An entry that guards nothing
    /// (a FREE hole) is not: following the link would let whoever owns it move
    /// the hole. A path listed explicitly always wins over a derived one.
    fn addPolicy(self: *Loader, kind: PolicyKind, list: []const PathSpec) !usize {
        var n: usize = 0;
        for (list) |spec| {
            const p = stripSlash(spec.path);
            if (p.len == 0 or p[0] != '/' or p.len >= MAX_PATH_LEN) {
                std.log.err("{s} entry '{s}' must be an absolute path shorter than {d} bytes - NOT GUARDED", .{ kind.mapName(), spec.path, MAX_PATH_LEN });
                continue;
            }
            try self.policy.append(g_alloc, .{ .kind = kind, .path = p, .value = spec.ops });
            try self.putPolicy(kind, 0, p, spec.ops, .replace);
            n += 1;
        }
        for (list) |spec| {
            const p = stripSlash(spec.path);
            if (spec.ops == 0 or p.len == 0 or p[0] != '/' or p.len >= MAX_PATH_LEN) continue;
            const real = realPath(p) orelse continue;
            if (std.mem.eql(u8, real, p)) continue;
            if (real.len >= MAX_PATH_LEN) {
                std.log.err("{s} entry '{s}' resolves to '{s}', which is too long - NOT GUARDED", .{ kind.mapName(), p, real });
                continue;
            }
            std.log.info("{s}: '{s}' resolves to '{s}'; both are guarded.", .{ kind.mapName(), p, real });
            try self.policy.append(g_alloc, .{ .kind = kind, .path = real, .value = spec.ops });
            try self.putPolicy(kind, 0, real, spec.ops, .keep_existing);
        }
        return n;
    }

    /// Write one entry, and for a guarding entry the directories above it.
    fn putPolicy(self: *Loader, kind: PolicyKind, dev: u32, path: []const u8, value: u32, mode: enum { replace, keep_existing }) !void {
        const fd = try self.mapFd(kind.mapName());
        var key = std.mem.zeroes(PathLpmKey);
        key.prefixlen = @intCast(32 + path.len * 8);
        key.dev = dev;
        @memcpy(key.data[0..path.len], path);
        // LPM tries reject BPF_NOEXIST semantics on some kernels, so look first.
        // The lookup is longest-prefix: compare the length it matched.
        if (mode == .keep_existing) {
            var found: FreeScope = undefined;
            if (c.bpf_map_lookup_elem(fd, &key, &found) == 0) {
                const len = if (kind == .scope) found.prefix_len else @as(*const PathRule, @ptrCast(&found)).prefix_len;
                if (len == path.len) return;
            }
        }
        try self.writePolicy(kind, dev, path, value);
        const flag = ancestorFlag(kind, value);
        if (flag == 0) return;
        const afd = try self.mapFd("guard_ancestors");
        var end = path.len;
        while (parentEnd(path, end)) |up| {
            end = up;
            var id = std.mem.zeroes(PathId);
            id.dev = dev;
            @memcpy(id.data[0..end], path[0..end]);
            var bits: u32 = 0;
            _ = c.bpf_map_lookup_elem(afd, &id, &bits);
            bits |= flag;
            if (c.bpf_map_update_elem(afd, &id, &bits, c.BPF_ANY) != 0)
                return error.MapUpdateFailed;
        }
    }

    fn writePolicy(self: *Loader, kind: PolicyKind, dev: u32, path: []const u8, value: u32) !void {
        const fd = try self.mapFd(kind.mapName());
        var key = std.mem.zeroes(PathLpmKey);
        key.prefixlen = @intCast(32 + path.len * 8);
        key.dev = dev;
        @memcpy(key.data[0..path.len], path);
        var rule = PathRule{ .prefix_len = @intCast(path.len), .action = if (kind == .credential and value == 0) 0 else 1, ._pad = 0, .ops = @truncate(value) };
        var scope = FreeScope{ .bit = value, .prefix_len = @intCast(path.len) };
        const val: *const anyopaque = if (kind == .scope) @ptrCast(&scope) else @ptrCast(&rule);
        if (c.bpf_map_update_elem(fd, &key, val, c.BPF_ANY) != 0) {
            std.log.err("failed to insert {s} '{s}'", .{ kind.mapName(), path });
            return error.MapUpdateFailed;
        }
    }

    /// Derive the per-filesystem form of the policy from the host's mount table.
    /// Does nothing while the table is unchanged. Entries of filesystems that are
    /// gone are removed: the kernel gives their device numbers to new ones, which
    /// would inherit the guard.
    fn syncMounts(self: *Loader) !bool {
        const text = readWhole("/proc/1/mountinfo") catch {
            std.log.warn("cannot read /proc/1/mountinfo: guarded files are not recognised inside private mount namespaces.", .{});
            return false;
        };
        defer g_alloc.free(text);
        const h = std.hash.Wyhash.hash(1, text);
        if (h == self.mounts_hash) return false;

        var arena_state = std.heap.ArenaAllocator.init(g_alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const mounts = try pmounts.parse(arena, text);

        var next: FsTable = .empty;
        errdefer next.deinit(g_alloc);
        for (self.policy.items) |e| {
            const fsp = (try pmounts.locate(arena, mounts, e.path)) orelse continue;
            try addFsPolicy(&next, e.kind, fsp, e.value, e.path);
        }
        // A filesystem mounted below a guarded directory is guarded from its own
        // mounted root by the closest entry above the mount point.
        for (mounts) |m| {
            for ([_]PolicyKind{ .protected, .credential }) |kind| {
                var best: ?PolicyEntry = null;
                for (self.policy.items) |e| {
                    if (e.kind != kind or !pmounts.within(e.path, m.point)) continue;
                    if (best == null or e.path.len > best.?.path.len) best = e;
                }
                const e = best orelse continue;
                if (e.path.len == m.point.len or e.value == 0) continue;
                try addFsPolicy(&next, kind, .{ .dev = m.dev, .path = m.root }, e.value, m.point);
            }
        }
        // New entries first, so nothing is unguarded in between.
        var it = next.iterator();
        while (it.next()) |kv| {
            if (self.fs_table.get(kv.key_ptr.*)) |old| if (old == kv.value_ptr.*) continue;
            const k = kv.key_ptr;
            if (k.ancestor) {
                var id = PathId{ .dev = k.dev, .data = k.data };
                if (c.bpf_map_update_elem(try self.mapFd("guard_ancestors"), &id, kv.value_ptr, c.BPF_ANY) != 0)
                    return error.MapUpdateFailed;
            } else try self.writePolicy(k.kind, k.dev, k.data[0..k.len], kv.value_ptr.*);
        }
        var gone = self.fs_table.keyIterator();
        while (gone.next()) |k| {
            if (next.contains(k.*)) continue;
            if (k.ancestor) {
                var id = PathId{ .dev = k.dev, .data = k.data };
                _ = c.bpf_map_delete_elem(try self.mapFd("guard_ancestors"), &id);
            } else {
                var key = PathLpmKey{ .prefixlen = 32 + k.len * 8, .dev = k.dev, .data = k.data };
                _ = c.bpf_map_delete_elem(try self.mapFd(k.kind.mapName()), &key);
            }
        }
        self.fs_table.deinit(g_alloc);
        self.fs_table = next;
        self.mounts_hash = h;
        return true;
    }

    /// The first entry for a path wins, as it comes from the more specific source.
    fn addFsPolicy(table: *FsTable, kind: PolicyKind, fsp: pmounts.FsPath, value: u32, shown: []const u8) !void {
        if (fsp.path.len >= MAX_PATH_LEN) {
            std.log.warn("'{s}' is too deep in its filesystem to be recognised inside private mount namespaces.", .{shown});
            return;
        }
        const e = try table.getOrPut(g_alloc, FsKey.init(kind, false, fsp.dev, fsp.path));
        if (e.found_existing) return;
        e.value_ptr.* = value;
        const flag = ancestorFlag(kind, value);
        if (flag == 0) return;
        var end = fsp.path.len;
        while (parentEnd(fsp.path, end)) |up| {
            end = up;
            const a = try table.getOrPut(g_alloc, FsKey.init(.protected, true, fsp.dev, fsp.path[0..end]));
            a.value_ptr.* = if (a.found_existing) a.value_ptr.* | flag else flag;
        }
    }

    /// An account that cannot be resolved is an error: skipping it would leave
    /// everything that runs as it unconfined.
    fn populateAgentUsers(self: *Loader) !void {
        const fd = try self.mapFd("agent_uids");
        for (self.cfg.agent_users) |name| {
            const uid = std.fmt.parseInt(u32, name, 10) catch blk: {
                var zbuf: [256]u8 = undefined;
                const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{name}, 0) catch return error.InvalidConfig;
                const pw = c.getpwnam(z.ptr);
                if (pw == null) {
                    std.log.err("agent_users: there is no account '{s}'", .{name});
                    return error.InvalidConfig;
                }
                break :blk pw.*.pw_uid;
            };
            if (uid == 0) {
                std.log.err("agent_users: '{s}' is root, which also runs this machine's own services", .{name});
                return error.InvalidConfig;
            }
            var key = uid;
            var one: u8 = 1;
            if (c.bpf_map_update_elem(fd, &key, &one, c.BPF_ANY) != 0) return error.MapUpdateFailed;
            try self.agent_uids.append(g_alloc, uid);
            std.log.info("everything run as '{s}' (uid {d}) is treated as an agent.", .{ name, uid });
        }
    }

    fn populateBasenameMap(self: *Loader, map_name: [:0]const u8, list: []const []const u8) !void {
        const fd = try self.mapFd(map_name);
        for (list) |name| {
            if (name.len >= MAX_EXE_NAME) {
                std.log.warn("{s} entry '{s}' too long, skipping", .{ map_name, name });
                continue;
            }
            var key = std.mem.zeroes([MAX_EXE_NAME]u8);
            @memcpy(key[0..name.len], name);
            var one: u8 = 1;
            _ = c.bpf_map_update_elem(fd, &key, &one, c.BPF_ANY);
        }
    }

    /// free_basenames (name -> scope mask) and free_scopes (prefix -> scope bit).
    /// A bare name gets FREE_SCOPE_GLOBAL; a scoped one gets only its scope's
    /// bit, so it cannot fire outside the tree that declared it.
    fn populateFreeNames(self: *Loader) !void {
        const names_fd = try self.mapFd("free_basenames");

        var masks = std.StringHashMap(u32).init(g_alloc);
        defer masks.deinit();

        for (self.cfg.free_basenames) |n| {
            const e = try masks.getOrPut(n);
            e.value_ptr.* = if (e.found_existing) e.value_ptr.* | FREE_SCOPE_GLOBAL else FREE_SCOPE_GLOBAL;
        }

        if (self.cfg.scoped_free_basenames.len > 31) {
            std.log.err("scoped_free_basenames: {d} scopes, max 31", .{self.cfg.scoped_free_basenames.len});
            return error.InvalidConfig;
        }
        for (self.cfg.scoped_free_basenames, 0..) |sc, i| {
            var p = sc.scope;
            if (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
            if (p.len == 0 or p.len >= MAX_PATH_LEN) {
                std.log.err("scoped_free_basenames: invalid scope '{s}'", .{sc.scope});
                return error.InvalidConfig;
            }
            const bit: u32 = @as(u32, 1) << @intCast(i);
            try self.policy.append(g_alloc, .{ .kind = .scope, .path = p, .value = bit });
            try self.putPolicy(.scope, 0, p, bit, .replace);

            for (sc.names) |n| {
                const e = try masks.getOrPut(n);
                e.value_ptr.* = if (e.found_existing) e.value_ptr.* | bit else bit;
            }
            std.log.warn("free scope '{s}': {d} name(s) exempt from the destructive guard INSIDE this tree only.", .{ p, sc.names.len });
        }

        var it = masks.iterator();
        while (it.next()) |kv| {
            const n = kv.key_ptr.*;
            if (n.len == 0 or n.len >= MAX_EXE_NAME) {
                std.log.warn("free basename '{s}' too long, skipping", .{n});
                continue;
            }
            var key = std.mem.zeroes([MAX_EXE_NAME]u8);
            @memcpy(key[0..n.len], n);
            var mask = kv.value_ptr.*;
            if (c.bpf_map_update_elem(names_fd, &key, &mask, c.BPF_ANY) != 0)
                return error.MapUpdateFailed;
        }
    }

    fn populateExeMap(self: *Loader, map_name: [:0]const u8, list: []const []const u8, mark: u8) !void {
        const fd = try self.mapFd(map_name);
        for (list) |name| {
            var key = std.mem.zeroes([MAX_PATH_LEN]u8);
            @memcpy(key[0..name.len], name);
            var v = mark;
            if (c.bpf_map_update_elem(fd, &key, &v, c.BPF_ANY) != 0)
                return error.MapUpdateFailed;
        }
    }

    /// Load the privileged-daemon socket list. Keyed by the socket's absolute
    /// path, matched against the kernel's own reconstruction at connect time.
    /// The directory part is resolved (/var/run is a symlink to /run on most
    /// systems); the socket itself need not exist yet.
    fn populateSocketMap(self: *Loader) !void {
        const fd = try self.mapFd("privileged_sockets");
        var n: usize = 0;
        const list = try markedPaths("privileged_sockets", "agents_only", self.cfg.privileged_sockets);
        for (list.paths, list.flags) |p, agents_only| {
            if (p.len == 0 or p.len >= MAX_PATH_LEN) {
                std.log.warn("privileged_sockets entry '{s}' too long, skipping", .{p});
                continue;
            }
            var scope: u8 = if (agents_only) SOCKET_AGENTS_ONLY else 1;
            var key = std.mem.zeroes([MAX_PATH_LEN]u8);
            @memcpy(key[0..p.len], p);
            if (c.bpf_map_update_elem(fd, &key, &scope, c.BPF_ANY) != 0) return error.MapUpdateFailed;
            n += 1;
            const dir = realPath(std.fs.path.dirname(p) orelse continue) orelse continue;
            var rbuf: [MAX_PATH_BYTES]u8 = undefined;
            const real = std.fmt.bufPrint(&rbuf, "{s}/{s}", .{ dir, std.fs.path.basename(p) }) catch continue;
            if (real.len >= MAX_PATH_LEN) continue;
            key = std.mem.zeroes([MAX_PATH_LEN]u8);
            @memcpy(key[0..real.len], real);
            if (c.bpf_map_update_elem(fd, &key, &scope, c.BPF_ANY) != 0) return error.MapUpdateFailed;
        }
        if (n > 0)
            std.log.info("privileged sockets: {d} daemon socket(s) denied to agent subtrees, and to build-tool subtrees unless marked agents_only.", .{n});
    }

    fn populateTrustedInodes(self: *Loader) !void {
        const fd = try self.mapFd("trusted_inodes");
        // Every trusted exe that passed vetting...
        var buf: [MAX_PATH_BYTES]u8 = undefined;
        for (self.vetted_trusted) |p| {
            const zp = std.fmt.bufPrintSentinel(&buf, "{s}", .{p}, 0) catch continue;
            insertInode(fd, zp);
        }
        // ...AND the loader's own binary, so it trusts itself no matter what the
        // config says or how it was invoked.
        if (self.self_trusted) insertInode(fd, "/proc/self/exe");
    }

    fn buildConfig(self: *Loader, ready: u8) GsConfig {
        return GsConfig{
            .ready = ready,
            .enforce_fs = @intFromBool(self.cfg.enforce_fs),
            .enforce_mem = @intFromBool(self.cfg.enforce_mem),
            .enforce_priv = @intFromBool(self.cfg.enforce_priv),
            .log_only = @intFromBool(self.cfg.log_only),
            .hardening_mode = @intFromBool(self.cfg.hardening_mode),
            .enforce_cred_read = @intFromBool(self.cfg.enforce_cred_read),
            .enforce_egress = @intFromBool(self.cfg.enforce_egress),
            .exempt_env_check = @intFromBool(self.cfg.exempt_env_check),
            .egress_loopback_only = @intFromBool(self.cfg.egress_loopback_only),
            .enforce_signals = @intFromBool(self.cfg.enforce_signals),
            .host_mnt_ns = self.host_mnt_ns,
        };
    }

    // Tag the loader's OWN process tree TAG_TRUSTED directly, so the running
    // loader can call bpf() (and touch critical paths like the pin dir) even in
    // hardening mode. The loader exec'd before gs_exec was attached, so it is
    // not otherwise in agent_pids. Belt-and-suspenders with trusted_exes.
    fn tagSelfTrusted(self: *Loader) !void {
        const fd = try self.mapFd("agent_pids");
        var tgid: u32 = @intCast(c.getpid());
        var t = ProcTag{ .tag = TAG_TRUSTED, .root_tgid = tgid, .since_ns = 0 };
        if (c.bpf_map_update_elem(fd, &tgid, &t, c.BPF_ANY) != 0)
            std.log.warn("could not self-tag loader tgid {d} as trusted", .{tgid});
    }

    /// Tag processes that were ALREADY RUNNING when this instance loaded.
    ///
    /// Tags are assigned at exec, and `agent_pids` is created fresh on every
    /// load, so any agent alive across a restart would otherwise be untagged -
    /// and therefore unconfined. That gap is INVISIBLE in the violation feed:
    /// every hook returns at `is_restricted()` before it logs or counts
    /// anything, so an untagged agent looks exactly like a quiet one.
    ///
    /// This matters beyond a manual restart. The unit carries
    /// `Restart=on-failure`, so any loader crash re-loads with an empty map,
    /// and policy changes require a restart because the config is read once.
    /// Without this sweep, crashing the loader would be a way to shed
    /// containment.
    ///
    /// Runs with the tracker attached and BEFORE `ready` flips, and repeats until
    /// a pass finds nothing new: a child forked by a process that was not tagged
    /// yet is picked up by the next pass.
    ///
    /// A process is confined when it or any ancestor is a launcher. An exempt or
    /// trusted program does not cut the chain: its exemption ends with its own
    /// image, and whether that image was started safely can no longer be told.
    fn retagRunningProcesses(self: *Loader) !void {
        var total: u32 = 0;
        for (0..5) |_| {
            const n = try self.sweepProc();
            total += n;
            if (n == 0) break;
        }
        if (total > 0)
            std.log.info("tagged {d} already-running process(es) from /proc (they exec'd before this instance loaded).", .{total});
    }

    /// Take over the tags of the instance whose pins are still in place. /proc
    /// cannot replace them: a process whose parents have exited no longer shows
    /// where it came from. The old hooks keep that table current until pinAll.
    fn adoptTags(self: *Loader) !void {
        var zbuf: [MAX_PATH_BYTES]u8 = undefined;
        const zp = try std.fmt.bufPrintSentinel(&zbuf, "{s}/{s}", .{ self.cfg.pin_dir, TAG_MAP_PIN }, 0);
        const old = c.bpf_obj_get(zp.ptr);
        if (old < 0) return;
        defer _ = c.close(old);
        const fd = try self.mapFd("agent_pids");
        var total: usize = 0;
        for (0..5) |_| {
            var added: usize = 0;
            var key: u32 = undefined;
            var prev: ?*u32 = null;
            var prev_key: u32 = undefined;
            while (c.bpf_map_get_next_key(old, prev, &key) == 0) {
                prev_key = key;
                prev = &prev_key;
                var t: ProcTag = undefined;
                var have: ProcTag = undefined;
                if (c.bpf_map_lookup_elem(old, &key, &t) != 0) continue;
                const conf = if (t.tag == TAG_AGENT or t.tag == TAG_TAINTED) t.tag else t.base;
                if (conf == 0) continue;
                if (c.bpf_map_lookup_elem(fd, &key, &have) == 0) continue;
                if (c.bpf_map_update_elem(fd, &key, &t, c.BPF_NOEXIST) != 0) return error.MapUpdateFailed;
                if (!pidAlive(key)) {
                    _ = c.bpf_map_delete_elem(fd, &key);
                    continue;
                }
                added += 1;
            }
            total += added;
            if (added == 0) break;
        }
        std.log.info("took over {d} process tag(s) from the previous instance.", .{total});
    }

    fn sweepProc(self: *Loader) !u32 {
        const fd = try self.mapFd("agent_pids");

        var procs = std.ArrayListUnmanaged(LiveProc).empty;
        defer procs.deinit(g_alloc);

        const dir = c.opendir("/proc") orelse {
            std.log.warn("cannot open /proc: already-running processes stay untagged until they re-exec.", .{});
            return 0;
        };
        defer _ = c.closedir(dir);

        var exe_buf: [MAX_EXE_PATH]u8 = undefined;
        while (c.readdir(dir)) |ent| {
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.*.d_name)), 0);
            const pid = std.fmt.parseInt(u32, name, 10) catch continue; // non-numeric = not a pid
            const exe = readProcExe(pid, &exe_buf) orelse continue; // kernel thread / exited

            const named = if (std.mem.indexOfScalar(u32, self.agent_uids.items, readProcUid(pid)) != null)
                TAG_AGENT
            else
                self.launcherTag(pid, exe);
            const own: u8 = if (named != 0)
                named
            else if (listHasPath(self.vetted_trusted, exe))
                TAG_TRUSTED
            else if (listHasPath(self.vetted_exempt, exe))
                TAG_EXEMPT
            else
                0;
            try procs.append(g_alloc, .{ .pid = pid, .ppid = readProcPpid(pid), .own = own });
        }

        var by_pid = std.AutoHashMapUnmanaged(u32, usize).empty;
        defer by_pid.deinit(g_alloc);
        for (procs.items, 0..) |pr, i| try by_pid.put(g_alloc, pr.pid, i);

        const self_pid: u32 = @intCast(c.getpid());
        var changed: u32 = 0;
        for (procs.items) |pr| {
            if (pr.pid == self_pid) continue;
            var confined: u8 = 0;
            var lifted: u8 = 0;
            var root = pr.pid;
            var cur = pr;
            for (0..1024) |_| {
                switch (cur.own) {
                    TAG_AGENT => {
                        confined = TAG_AGENT;
                        root = cur.pid;
                    },
                    TAG_TAINTED => if (confined != TAG_AGENT) {
                        confined = TAG_TAINTED;
                        root = cur.pid;
                    },
                    TAG_TRUSTED, TAG_EXEMPT => if (lifted == 0) {
                        lifted = cur.own;
                    },
                    else => {},
                }
                if (cur.ppid == 0) break;
                cur = procs.items[by_pid.get(cur.ppid) orelse break];
            }
            const tag = if (confined != 0) confined else lifted;
            if (tag == 0) continue;

            // The tracker's own entries are more precise, except that it cannot
            // see an ancestor that was already running.
            var key = pr.pid;
            var old: ProcTag = undefined;
            if (c.bpf_map_lookup_elem(fd, &key, &old) == 0 and
                (old.tag == tag or old.tag == TAG_AGENT or confined == 0)) continue;
            var t = ProcTag{ .tag = tag, .root_tgid = root, .since_ns = 0 };
            if (c.bpf_map_update_elem(fd, &key, &t, c.BPF_ANY) != 0) {
                std.log.err("cannot tag pid {d}: the tag table is full (max_tagged_processes = {d}).", .{ pr.pid, self.cfg.max_tagged_processes });
                return error.MapUpdateFailed;
            }
            // Gone in the meantime: its exit has already been handled, so the
            // entry would otherwise wait for an unrelated process to reuse the id.
            if (!pidAlive(pr.pid)) {
                _ = c.bpf_map_delete_elem(fd, &key);
                continue;
            }
            changed += 1;
        }
        return changed;
    }

    /// Launcher tag of a running process, by the names the exec hook uses: the
    /// executable's own and the one it was invoked as. The latter survives in
    /// comm, in argv[0], and for a script in the interpreter's first argument.
    fn launcherTag(self: *Loader, pid: u32, exe: []const u8) u8 {
        var pbuf: [64]u8 = undefined;
        var comm_buf: [64]u8 = undefined;
        var arg_buf: [4096]u8 = undefined;
        const base = baseNameOf(exe);
        var names: [4][]const u8 = .{ base, "", "", "" };
        if (std.fmt.bufPrint(&pbuf, "/proc/{d}/comm", .{pid})) |p| {
            names[1] = readSmall(p, &comm_buf) catch "";
        } else |_| {}
        if (std.fmt.bufPrint(&pbuf, "/proc/{d}/cmdline", .{pid})) |p| {
            var it = std.mem.splitScalar(u8, readSmall(p, &arg_buf) catch "", 0);
            names[2] = baseNameOf(it.first());
            if (isInterpreter(base)) {
                const script = it.next() orelse "";
                if (std.mem.indexOfScalar(u8, script, '/') != null) names[3] = baseNameOf(script);
            }
        } else |_| {}
        for ([_]struct { []const []const u8, u8 }{
            .{ self.cfg.agent_exes, TAG_AGENT },
            .{ self.cfg.build_exes, TAG_TAINTED },
        }) |set| {
            for (set[0]) |want| {
                for (names, 0..) |have, i| {
                    // comm holds at most 15 bytes.
                    const w = if (i == 1) want[0..@min(want.len, 15)] else want;
                    if (w.len > 0 and std.mem.eql(u8, w, have)) return set[1];
                }
            }
        }
        return 0;
    }

    /// Attach every program. Nothing enforces until `ready` is set.
    fn attachAll(self: *Loader) !void {
        const o = self.obj orelse return error.NoObject;
        var prog: ?*c.bpf_program = c.bpf_object__next_program(o, null);
        while (prog) |p| : (prog = c.bpf_object__next_program(o, p)) {
            const name = c.bpf_program__name(p);
            const link = c.bpf_program__attach(p);
            if (link == null) {
                std.log.err("ATTACH FAILED for program '{s}' - tearing down (fail-closed).", .{name});
                self.teardownLinks();
                return error.AttachFailed;
            }
            self.links.append(g_alloc, link.?) catch {
                _ = c.bpf_link__destroy(link.?);
                self.teardownLinks();
                return error.OutOfMemory;
            };

            self.prog_fds.append(g_alloc, c.bpf_program__fd(p)) catch {
                self.teardownLinks();
                return error.OutOfMemory;
            };
        }
        if (self.links.items.len == 0) {
            std.log.err("no programs attached - refusing to run.", .{});
            return error.NoPrograms;
        }
    }

    /// Pin every link so it survives loader exit, replacing the pins of a
    /// previous instance.
    fn pinAll(self: *Loader) !void {
        const o = self.obj orelse return error.NoObject;
        makePinDir(self.cfg.pin_dir) catch |e| {
            std.log.err("cannot create pin dir '{s}': {t} (is /sys/fs/bpf a bpffs mount?)", .{ self.cfg.pin_dir, e });
            self.teardownLinks();
            return error.PinDirFailed;
        };
        // attachAll walked the programs in the same order.
        var prog: ?*c.bpf_program = null;
        for (self.links.items) |link| {
            prog = c.bpf_object__next_program(o, prog);
            const name = c.bpf_program__name(prog);
            var pbuf: [MAX_PATH_BYTES]u8 = undefined;
            const pin_path = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ self.cfg.pin_dir, std.mem.span(name) }, 0) catch {
                self.teardownLinks();
                return error.PinPathTooLong;
            };
            _ = c.unlink(pin_path.ptr);
            const prc = c.bpf_link__pin(link, pin_path.ptr);
            if (prc != 0) {
                std.log.err("bpf_link__pin failed for '{s}' rc={d} - tearing down.", .{ name, prc });
                self.teardownLinks();
                return error.PinFailed;
            }
            self.link_count += 1;
            // Remember the pin so the watchdog can re-verify it later.
            const owned = g_alloc.dupe(u8, std.mem.span(pin_path.ptr)) catch {
                self.teardownLinks();
                return error.OutOfMemory;
            };
            self.pin_paths.append(g_alloc, owned) catch {
                g_alloc.free(owned);
                self.teardownLinks();
                return error.OutOfMemory;
            };
        }

        // The tag table, for adoptTags of the next instance.
        var mbuf: [MAX_PATH_BYTES]u8 = undefined;
        const map_pin = try std.fmt.bufPrintSentinel(&mbuf, "{s}/{s}", .{ self.cfg.pin_dir, TAG_MAP_PIN }, 0);
        _ = c.unlink(map_pin.ptr);
        if (c.bpf_obj_pin(try self.mapFd("agent_pids"), map_pin.ptr) != 0)
            std.log.warn("cannot pin the tag table: a reload will not recognise detached agent processes.", .{});

        // All links pinned. Drop the loader's own link fds so the PINS are the
        // sole owners. LSM links cannot be force-detached (no LINK_DETACH), so
        // the only way to remove one is to release every reference; making the
        // pins the sole reference means `--unpin` (which removes the pins) fully
        // detaches all hooks even while a logger instance is still running.
        // The bpf_object stays open (its maps back the ring buffers).
        const dropped = self.links.items.len;
        for (self.links.items) |l| _ = c.bpf_link__destroy(l);
        self.links.clearRetainingCapacity();
        std.log.info("released {d} loader-held link fds; pins are the sole owners (--unpin fully detaches).", .{dropped});
    }

    // Destroy + unpin all links (fail-closed path only).
    fn teardownLinks(self: *Loader) void {
        for (self.links.items) |l| {
            _ = c.bpf_link__unpin(l); // no-op if not pinned
            _ = c.bpf_link__destroy(l);
        }
        self.links.clearRetainingCapacity();
        self.link_count = 0;
    }

    fn setReady(self: *Loader) !void {
        const cfg_fd = try self.mapFd("runtime_cfg");
        var k0: u32 = 0;
        var gc = self.buildConfig(1);
        if (c.bpf_map_update_elem(cfg_fd, &k0, &gc, c.BPF_ANY) != 0)
            return error.MapUpdateFailed;
    }

    fn eventLoop(self: *Loader) !void {
        const v_fd = try self.mapFd("violation_events");
        const rb = c.ring_buffer__new(v_fd, handleViolation, null, null);
        if (rb == null) return error.RingBufferInit;
        self.v_rb = rb;

        const e_fd = try self.mapFd("exec_events");
        _ = c.ring_buffer__add(rb, e_fd, handleExec, null);

        // The stats map lives in the kernel and needs CAP_BPF to read, but
        // `baton shield status` is deliberately an unprivileged reader. Since
        // this loop already owns the map fds, snapshot them to a world-readable
        // file instead of making the CLI privileged. 250ms poll * 40 = ~10s.
        const snapshot_every = 40;
        var ticks: u32 = snapshot_every; // publish at once, then every period
        const mounts_fd = c.open("/proc/1/mountinfo", c.O_RDONLY | c.O_CLOEXEC);
        defer if (mounts_fd >= 0) {
            _ = c.close(mounts_fd);
        };
        _ = try self.syncMounts(); // whatever changed since the policy was loaded
        while (!g_reload.load(.monotonic)) {
            const rc = c.ring_buffer__poll(rb, 250);
            if (rc < 0 and rc != -4) { // -EINTR is fine
                std.log.err("ring_buffer__poll error rc={d}", .{rc});
                return error.PollFailed;
            }
            if (g_sink_ready) g_sink.tick(monotonicNs());
            // The kernel flags the open file when the mount table has changed.
            var pfd = c.struct_pollfd{ .fd = mounts_fd, .events = c.POLLPRI, .revents = 0 };
            if (mounts_fd < 0 or c.poll(&pfd, 1, 0) != 0) {
                _ = self.syncMounts() catch |e|
                    std.log.warn("could not follow a change of the mount table: {t}", .{e});
            }
            ticks += 1;
            if (ticks >= snapshot_every) {
                ticks = 0;
                // Re-verify the hooks, not just the counters. If enforcement
                // has been lost, exiting non-zero is deliberate: a silent,
                // healthy-looking loader is the failure being fixed here.
                if (!self.watchdogTick()) return error.EnforcementLost;
            }
        }
    }

    /// Re-verify that every hook this instance pinned is STILL pinned.
    ///
    /// This is the whole liveness question. A loader that attached 20 hooks and
    /// then lost one keeps running, keeps consuming the ring buffer, and keeps
    /// emitting events from the 19 that remain - so "process alive" and "events
    /// flowing" both stay true while a guard is gone. Only asking the kernel
    /// whether the pins are there can tell the difference.
    ///
    /// Returns the number of MISSING pins and, via out_first, the first one.
    fn verifyPins(self: *Loader, out_first: *?[]const u8) usize {
        var missing: usize = 0;
        out_first.* = null;
        for (self.pin_paths.items) |path| {
            var zbuf: [MAX_PATH_BYTES]u8 = undefined;
            const zp = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch continue;
            if (c.access(zp.ptr, c.F_OK) != 0) {
                missing += 1;
                if (out_first.* == null) out_first.* = path;
            }
        }
        return missing;
    }

    /// Check the hooks and publish the verdict. Called on the snapshot tick.
    /// Returns false once enforcement is degraded, so the caller can stop.
    fn watchdogTick(self: *Loader) bool {
        var first: ?[]const u8 = null;
        const missing = self.verifyPins(&first);
        if (missing > 0 and !self.degraded) {
            self.degraded = true;
            // Loud, and at error level, because every other signal an operator
            // has - systemctl, the process list, the event feed - still looks
            // healthy at this moment.
            std.log.err("NOT ENFORCING: {d} of {d} hooks are no longer pinned (first missing: {s}). Enforcement is INCOMPLETE. The loader is exiting non-zero so this surfaces in systemctl status instead of looking healthy.", .{ missing, self.pin_paths.items.len, first orelse "?" });
        }
        self.writeStats();
        return !self.degraded;
    }

    /// Times the kernel skipped one of our programs because it was already
    /// running on that CPU. A skipped check is an allowed operation.
    fn skippedChecks(self: *Loader) u64 {
        var sum: u64 = 0;
        for (self.prog_fds.items) |fd| {
            // struct bpf_prog_info has bitfields, which translate-c cannot
            // express. recursion_misses is the 64-bit field at this offset of the
            // stable layout in uapi/linux/bpf.h.
            const off = 208;
            var info: [256]u8 align(8) = @splat(0);
            var len: u32 = info.len;
            if (c.bpf_obj_get_info_by_fd(fd, @ptrCast(&info), &len) == 0 and len >= off + 8)
                sum += std.mem.readInt(u64, info[off..][0..8], .native);
        }
        return sum;
    }

    /// Dump the stats array to `<log_file>.stats` as a single JSON object,
    /// atomically (write temp + rename) so a reader never sees a partial file.
    /// Best-effort: a failed snapshot must never take enforcement down.
    fn writeStats(self: *Loader) void {
        const fd = self.mapFd("stats") catch return;
        var vals: [stat_names.len]u64 = undefined;
        for (0..stat_names.len) |i| {
            var k: u32 = @intCast(i);
            var v: u64 = 0;
            if (c.bpf_map_lookup_elem(fd, &k, &v) != 0) v = 0;
            vals[i] = v;
        }

        var buf: [2048]u8 = undefined;
        var n: usize = 0;
        buf[n] = '{';
        n += 1;
        for (stat_names, 0..) |name, i| {
            // zig-lens-ignore: JSON-IN-FMT the counters' fixed names and numbers
            const seg = std.fmt.bufPrint(buf[n..], "{s}\"{s}\":{d}", .{
                if (i == 0) "" else ",",
                name,
                vals[i],
            }) catch return;
            n += seg.len;
        }
        // The VERDICT, not just counters. A reader must not have to infer
        // "is it enforcing" from a process being alive or a feed moving -
        // both stay true with hooks missing. Ages are seconds since a hook
        // last ran / last denied, or -1 for "not since this instance loaded",
        // which is what distinguishes a quiet shield from a blind one.
        var first: ?[]const u8 = null;
        const missing = self.verifyPins(&first);
        const total = self.pin_paths.items.len;
        const now = monotonicNs();
        const check_age: i64 = if (vals[STAT_LAST_CHECK] == 0) -1 else @intCast((now -| vals[STAT_LAST_CHECK]) / 1_000_000_000);
        const deny_age: i64 = if (vals[STAT_LAST_DENY] == 0) -1 else @intCast((now -| vals[STAT_LAST_DENY]) / 1_000_000_000);

        // zig-lens-ignore: JSON-IN-FMT fixed words, numbers and the name of one of this program's own hooks
        const seg2 = std.fmt.bufPrint(buf[n..], ",\"verdict\":\"{s}\",\"hooks_expected\":{d},\"hooks_pinned\":{d},\"missing_hook\":\"{s}\",\"last_check_age_s\":{d},\"last_deny_age_s\":{d},\"uptime_s\":{d},\"skipped_checks\":{d}", .{
            if (missing == 0) "ENFORCING" else "NOT_ENFORCING",
            total,
            total - missing,
            if (first) |f| std.fs.path.basename(f) else "",
            check_age,
            deny_age,
            (now -| self.started_ns) / 1_000_000_000,
            self.skippedChecks(),
        }) catch return;
        n += seg2.len;

        const tail = std.fmt.bufPrint(buf[n..], "}}\n", .{}) catch return;
        n += tail.len;
        const written = buf[0..n];

        var tmp_path: [512]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tmp_path, "{s}.stats.tmp", .{self.cfg.log_file}, 0) catch return;
        var final_path: [512]u8 = undefined;
        const final = std.fmt.bufPrintSentinel(&final_path, "{s}.stats", .{self.cfg.log_file}, 0) catch return;

        const tfd = c.open(tmp.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
        if (tfd < 0) return;
        _ = c.write(tfd, written.ptr, written.len);
        _ = c.close(tfd);
        _ = std.c.rename(tmp.ptr, final.ptr);
    }
};

/// Index-aligned with enum stat_counter in guardian_shield.bpf.c.
const stat_names = [_][]const u8{
    "exec_seen",
    "agent_tagged",
    "fork_inherit",
    "fs_checks",
    "fs_blocked",
    "mem_blocked",
    "path_trunc",
    "free_allow",
    "guard_escape",
    "last_check_ns",
    "last_deny_ns",
    "fork_refused",
};

/// Index of the timestamp slots in `stat_names` / enum stat_counter.
const STAT_LAST_CHECK: usize = 9;
const STAT_LAST_DENY: usize = 10;

/// Monotonic now, in ns - the same clock the BPF side stamps with.
fn monotonicNs() u64 {
    // std.time.Instant/Timer do not exist in this Zig; time.h is not in the
    // cImport either, so go through std.c (same clock the BPF side stamps).
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Why a path-keyed allowlist entry cannot be trusted, or that it is absent.
const EntryCheck = struct {
    verdict: enum { ok, absent, unsafe },
    reason: []const u8 = "",
};

/// A path-keyed allowlist entry is only as trustworthy as the weakest link in
/// its own path. `exempt_exes` and `trusted_exes` are matched on the exec'd
/// path STRING, so whoever can write that path chooses what runs under the tag
/// - and these two tags are exactly what containment rests on. A file a
/// non-root uid can rewrite, or a file inside a directory a non-root uid can
/// write (the file can be unlinked and replaced), is an entry the confined
/// process can point at its own binary.
///
/// Checks the leaf and every parent directory up to "/", because a root-owned
/// file under a user-writable directory is not protected by its own mode.
fn exeEntryCheck(path: []const u8) EntryCheck {
    if (path.len == 0 or path[0] != '/') return .{ .verdict = .unsafe, .reason = "not an absolute path" };
    if (path.len >= MAX_PATH_LEN - 1) return .{ .verdict = .unsafe, .reason = "longer than the map key" };

    var buf: [MAX_EXE_PATH + 1]u8 = undefined;
    var end: usize = path.len;
    var is_leaf = true;
    while (true) {
        const zp = std.fmt.bufPrintSentinel(&buf, "{s}", .{path[0..end]}, 0) catch
            return .{ .verdict = .unsafe, .reason = "longer than the map key" };

        var st: c.struct_stat = undefined;
        if (c.stat(zp.ptr, &st) != 0) {
            // An absent leaf grants nothing today - nothing can exec it. It is
            // still reported, because the day anything creates that path the
            // entry starts handing out a tag nobody re-reviewed. A missing
            // PARENT is different: the entry cannot be evaluated at all.
            if (is_leaf) return .{ .verdict = .absent };
            return .{ .verdict = .unsafe, .reason = "a parent directory does not exist" };
        }
        if (st.st_uid != 0) return .{ .verdict = .unsafe, .reason = "owned by a non-root uid" };
        const mode: u32 = @intCast(st.st_mode);
        if (mode & 0o022 != 0) return .{ .verdict = .unsafe, .reason = "writable by group or other" };

        is_leaf = false;
        if (end <= 1) break;
        end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse break;
        if (end == 0) end = 1; // keep the root slash
    }
    return .{ .verdict = .ok };
}

/// Vet an allowlist before it reaches the kernel. An unsafe entry is DROPPED,
/// never fatal, in EITHER list - a shield that refuses to start protects
/// nothing, so failing the load would trade a narrow hole for an unguarded
/// machine. Dropping is the fail-secure direction: the tag is simply not
/// granted, and whatever relied on it gets denied rather than silently
/// escaping.
///
/// Dropping a TRUSTED entry does not lock the operator out of their own
/// teardown: the loader additionally trusts itself by exe INODE
/// (populateTrustedInodes inserts /proc/self/exe), which no path check can
/// take away, so `--unpin` keeps working under hardening_mode even when a
/// badly-placed trusted_exes path is rejected.
///
/// The kernel matches the file that ends up executing, so entries are resolved
/// first, and a script is useless here: what executes is its interpreter.
fn vetExeAllowlist(list_name: []const u8, list: []const []const u8, critical: bool) ![]const []const u8 {
    const kept = try g_alloc.alloc([]const u8, list.len);
    var n: usize = 0;
    for (list) |configured| {
        const p = realPath(configured) orelse configured;
        var chk = exeEntryCheck(p);
        if (chk.verdict == .ok and isScript(p)) chk = .{ .verdict = .unsafe, .reason = "a script" };
        switch (chk.verdict) {
            .ok => {
                kept[n] = p;
                n += 1;
            },
            .absent => std.log.warn("{s}: '{s}' does not exist - entry has no effect", .{ list_name, p }),
            .unsafe => {
                // Louder for trusted_exes: that tag may call bpf(), so a
                // writable path there is a route to dismantling the shield.
                if (critical) {
                    std.log.err("{s}: '{s}' is {s} - DROPPED. A trusted exe may call bpf(); a path the confined uid can write must never carry that tag. Install it root-owned.", .{ list_name, p, chk.reason });
                } else {
                    std.log.warn("{s}: '{s}' is {s} - DROPPED (that path would let the confined uid claim this tag).", .{ list_name, p, chk.reason });
                }
            },
        }
    }
    return kept[0..n];
}

// ===================================================================
// Startup re-tag of ALREADY-RUNNING processes
// ===================================================================

/// One live process as seen in /proc during the startup sweep.
const LiveProc = struct {
    pid: u32,
    ppid: u32,
    own: u8, // tag earned from this process's OWN exe; 0 = no direct match
};

fn pidAlive(pid: u32) bool {
    var pbuf: [32]u8 = undefined;
    const pz = std.fmt.bufPrintSentinel(&pbuf, "/proc/{d}", .{pid}, 0) catch return false;
    return c.access(pz.ptr, c.F_OK) == 0;
}

/// PPid from /proc/<pid>/status. 0 when unreadable (process exited mid-sweep).
fn readProcPpid(pid: u32) u32 {
    return readProcStatus(pid, "\nPPid:");
}

/// Real uid from /proc/<pid>/status. 0 when unreadable.
fn readProcUid(pid: u32) u32 {
    return readProcStatus(pid, "\nUid:");
}

fn readProcStatus(pid: u32, field: []const u8) u32 {
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&pbuf, "/proc/{d}/status", .{pid}) catch return 0;
    var buf: [4096]u8 = undefined;
    const txt = readSmall(path, &buf) catch return 0;
    const idx = std.mem.indexOf(u8, txt, field) orelse return 0;
    const rest = std.mem.trimStart(u8, txt[idx + field.len ..], " \t");
    const end = std.mem.indexOfAny(u8, rest, " \n\r\t") orelse rest.len;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch 0;
}

/// Absolute exe path from /proc/<pid>/exe. Null for kernel threads (no exe) and
/// for processes that exit mid-sweep - both are simply skipped.
fn readProcExe(pid: u32, buf: []u8) ?[]const u8 {
    var pbuf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pbuf, "/proc/{d}/exe", .{pid}, 0) catch return null;
    const n = c.readlink(path.ptr, buf.ptr, buf.len);
    if (n <= 0) return null;
    var len: usize = @intCast(n);
    if (len >= buf.len) return null;

    // The kernel appends " (deleted)" when the executable has been replaced or
    // unlinked since exec - which is the NORMAL state for anything installed by
    // a package manager that rewrites in place (npm does this to claude.exe).
    // Leaving the suffix on silently defeats every basename match, so the sweep
    // would report a tally and tag nothing that mattered.
    const deleted_suffix = " (deleted)";
    if (len > deleted_suffix.len and
        std.mem.eql(u8, buf[len - deleted_suffix.len .. len], deleted_suffix))
    {
        len -= deleted_suffix.len;
    }
    return buf[0..len];
}

fn baseNameOf(path: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[i + 1 ..];
}

fn listHasPath(list: []const []const u8, path: []const u8) bool {
    for (list) |e| if (std.mem.eql(u8, e, path)) return true;
    return false;
}

fn listHasName(list: []const []const u8, name: []const u8) bool {
    for (list) |e| if (std.mem.eql(u8, e, name)) return true;
    return false;
}

// ===================================================================
// Pin helpers / teardown
// ===================================================================

const PolicyKind = enum {
    protected,
    credential,
    scope,

    fn mapName(k: PolicyKind) [:0]const u8 {
        return switch (k) {
            .protected => "protected_paths",
            .credential => "credential_paths",
            .scope => "free_scopes",
        };
    }
};

/// One entry derived from the mount table: a policy path inside a filesystem, or
/// a directory above one.
const FsKey = struct {
    kind: PolicyKind,
    ancestor: bool,
    dev: u32,
    len: u32,
    data: [MAX_PATH_LEN]u8,

    fn init(kind: PolicyKind, ancestor: bool, dev: u32, path: []const u8) FsKey {
        var k = FsKey{ .kind = kind, .ancestor = ancestor, .dev = dev, .len = @intCast(path.len), .data = @splat(0) };
        @memcpy(k.data[0..path.len], path);
        return k;
    }
};
const FsTable = std.AutoHashMapUnmanaged(FsKey, u32);

fn ancestorFlag(kind: PolicyKind, value: u32) u32 {
    if (value == 0) return 0;
    return switch (kind) {
        .protected => ANCESTOR_PROTECTED,
        .credential => ANCESTOR_CRED,
        .scope => 0,
    };
}

/// Length of the directory part of path[0..end]; null at the root.
fn parentEnd(path: []const u8, end: usize) ?usize {
    const slash = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse return null;
    return if (slash == 0) null else slash;
}

/// `value` is the op mask, or the scope bit for a scope.
const PolicyEntry = struct { kind: PolicyKind, path: []const u8, value: u32 };

fn stripSlash(p: []const u8) []const u8 {
    return if (p.len > 1 and p[p.len - 1] == '/') p[0 .. p.len - 1] else p;
}

/// The path with every symlink resolved; null when it does not exist. The result
/// lives as long as the process.
fn realPath(p: []const u8) ?[]const u8 {
    var zbuf: [MAX_PATH_BYTES]u8 = undefined;
    const zp = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{p}, 0) catch return null;
    const r = c.realpath(zp.ptr, null) orelse return null;
    return std.mem.span(@as([*:0]const u8, @ptrCast(r)));
}

fn isScript(p: []const u8) bool {
    var buf: [2]u8 = undefined;
    const head = readSmall(p, &buf) catch return false;
    return std.mem.eql(u8, head, "#!");
}

fn isInterpreter(base: []const u8) bool {
    for ([_][]const u8{ "sh", "bash", "dash", "zsh", "node", "bun", "deno", "python", "ruby", "perl", "env" }) |n|
        if (std.mem.eql(u8, n, base)) return true;
    return std.mem.startsWith(u8, base, "python3") or std.mem.startsWith(u8, base, "python2");
}

fn readWhole(path: [:0]const u8) ![]u8 {
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(g_alloc);
    while (true) {
        try out.ensureUnusedCapacity(g_alloc, 16384);
        const room = out.unusedCapacitySlice();
        const n = c.read(fd, room.ptr, room.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) return out.toOwnedSlice(g_alloc);
        out.items.len += @intCast(n);
    }
}

// Stat `path` and insert its {ino, dev} identity into the trusted_inodes map
// (dev re-encoded to the kernel's MKDEV form so it matches inode->i_sb->s_dev).
fn insertInode(fd: c_int, path: [:0]const u8) void {
    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) != 0) {
        std.log.warn("cannot stat trusted exe '{s}' for inode-trust", .{path});
        return;
    }
    const maj: u32 = @intCast(c.gnu_dev_major(st.st_dev));
    const min: u32 = @intCast(c.gnu_dev_minor(st.st_dev));
    var id = ExeId{
        .ino = @intCast(st.st_ino),
        .dev = (maj << MINORBITS) | (min & ((@as(u32, 1) << MINORBITS) - 1)),
    };
    var one: u8 = 1;
    _ = c.bpf_map_update_elem(fd, &id, &one, c.BPF_ANY);
}

// Parse "a.b.c.d/prefix" and insert into the egress_allow LPM trie. addr bytes
// are network order (inet_pton output = MSB first), matching the BPF key + the
// dest's sin_addr.s_addr. Returns true on success.
fn insertCidr(fd: c_int, cidr: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, cidr, '/') orelse {
        std.log.warn("egress_allow '{s}' missing /prefix, skipping", .{cidr});
        return false;
    };
    const ip_str = cidr[0..slash];
    const prefix = std.fmt.parseInt(u32, cidr[slash + 1 ..], 10) catch {
        std.log.warn("egress_allow '{s}' bad prefix, skipping", .{cidr});
        return false;
    };
    if (prefix > 32) {
        std.log.warn("egress_allow '{s}' prefix > 32 (IPv6 not supported in the trie), skipping", .{cidr});
        return false;
    }
    var zip: [64]u8 = undefined;
    const zip_s = std.fmt.bufPrintSentinel(&zip, "{s}", .{ip_str}, 0) catch return false;
    var key = std.mem.zeroes(EgressKey);
    key.prefixlen = prefix;
    if (c.inet_pton(c.AF_INET, zip_s.ptr, &key.addr) != 1) {
        std.log.warn("egress_allow '{s}' not a valid IPv4, skipping", .{cidr});
        return false;
    }
    return c.bpf_map_update_elem(fd, &key, &@as(u8, 1), c.BPF_ANY) == 0;
}

fn makePinDir(dir: []const u8) !void {
    var zbuf: [MAX_PATH_BYTES]u8 = undefined;
    const zdir = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{dir}, 0);
    if (c.mkdir(zdir.ptr, 0o755) != 0) {
        const e = std.c._errno().*;
        if (e != c.EEXIST) return error.MkdirFailed;
    }
}

fn teardown(pin_dir: []const u8) !void {
    var zbuf: [MAX_PATH_BYTES]u8 = undefined;
    const zdir = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{pin_dir}, 0);

    // Collect pin names first (do not mutate the dir mid-iteration).
    var names: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (names.items) |n| g_alloc.free(n);
        names.deinit(g_alloc);
    }
    const dp = c.opendir(zdir.ptr);
    if (dp == null) {
        std.log.info("pin dir '{s}' not present; nothing to unpin.", .{pin_dir});
        return;
    }
    while (true) {
        const ent = c.readdir(dp);
        if (ent == null) break;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&ent.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        const dup = g_alloc.dupe(u8, name) catch continue;
        names.append(g_alloc, dup) catch {
            g_alloc.free(dup);
        };
    }
    _ = c.closedir(dp);

    // LSM/tracing links have NO LINK_DETACH op (kernel: bpf_tracing_link has
    // _release/_dealloc but no _detach), so the ONLY way to detach is to drive
    // the link refcount to 0. Re-open each pinned link (fresh fd we control,
    // ref++), then unpin (drop the bpffs pin ref) and destroy our fd LAST -
    // this forces the final deref through a reference we own rather than relying
    // on bpffs inode-eviction timing after a bare unlink(). Requires this
    // process to be TAG_TRUSTED (bpf_link__open is a bpf() call) - it is, via
    // trusted_inodes inode-trust, regardless of relative/absolute invocation.
    var detached: usize = 0;
    for (names.items) |name| {
        var fbuf: [MAX_PATH_BYTES]u8 = undefined;
        const fp = std.fmt.bufPrintSentinel(&fbuf, "{s}/{s}", .{ pin_dir, name }, 0) catch continue;
        const link = c.bpf_link__open(fp.ptr);
        if (link != null and c.libbpf_get_error(link) == 0) {
            _ = c.bpf_link__detach(link); // no-op (-EOPNOTSUPP) for LSM; harmless
            _ = c.bpf_link__unpin(link); // unlink the bpffs pin
            _ = c.bpf_link__destroy(link); // close our fd -> last ref -> release
            detached += 1;
        } else {
            if (c.unlink(fp.ptr) == 0) detached += 1; // fallback
        }
    }
    std.log.info("detached {d} pinned links from {s} (refcount-to-zero teardown).", .{ detached, pin_dir });
    _ = c.rmdir(zdir.ptr);
}

// ===================================================================
// Ring buffer callbacks (C ABI)
// ===================================================================

fn eventName(t: u8) []const u8 {
    return switch (t) {
        1 => "unlink",
        2 => "rename",
        3 => "chmod",
        4 => "truncate",
        5 => "link",
        6 => "symlink",
        7 => "mkdir",
        8 => "rmdir",
        9 => "open_write",
        10 => "create",
        11 => "cred_read",
        12 => "tainted_connect",
        13 => "chown",
        20 => "ptrace",
        21 => "dev_mem",
        22 => "module_load",
        23 => "capability",
        24 => "mount",
        25 => "bpf",
        26 => "privileged_socket",
        27 => "exempt_refused",
        28 => "fork_refused",
        29 => "signal",
        else => "unknown",
    };
}

fn cstr(buf: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..end];
}

fn handleViolation(_: ?*anyopaque, data: ?*anyopaque, size: usize) callconv(.c) c_int {
    if (data == null or size < @sizeOf(ViolationEvent)) return 0;
    const ev: *const ViolationEvent = @ptrCast(@alignCast(data.?));

    // Emit JSON via std.json.Stringify (never format-string interpolation).
    const record = .{
        .ts_ns = ev.timestamp,
        .event = eventName(ev.event_type),
        .enforced = ev.enforced != 0,
        .pid = ev.pid,
        .tid = ev.tid,
        .uid = ev.uid,
        .gid = ev.gid,
        .tag = ev.tag,
        .comm = cstr(&ev.comm),
        .path = cstr(&ev.path),
        .target_path = cstr(&ev.target_path),
        .target_pid = ev.target_pid,
        .aux = ev.aux,
    };
    const json = std.json.Stringify.valueAlloc(g_alloc, record, .{}) catch return 0;
    defer g_alloc.free(json);

    // "The same event" is every field except the timestamp and the thread.
    var h = std.hash.Wyhash.init(0x6755_6172_6469_616e);
    h.update(std.mem.asBytes(&ev.pid));
    h.update(std.mem.asBytes(&ev.uid));
    h.update(std.mem.asBytes(&ev.target_pid));
    h.update(&[_]u8{ ev.event_type, ev.tag, ev.enforced });
    h.update(cstr(&ev.comm));
    h.update(&[_]u8{0});
    h.update(cstr(&ev.path));
    h.update(&[_]u8{0});
    h.update(cstr(&ev.target_path));
    // A repeat is counted, not printed: the journal must not amplify a
    // flood the file log no longer does.
    if (!logRecord(h.final(), json)) return 0;
    std.debug.print("[guardian] {s} {s} pid={d} tag={d} path={s}\n", .{
        if (ev.enforced != 0) "BLOCKED" else "AUDIT",
        eventName(ev.event_type),
        ev.pid,
        ev.tag,
        cstr(&ev.path),
    });
    return 0;
}

fn handleExec(_: ?*anyopaque, data: ?*anyopaque, size: usize) callconv(.c) c_int {
    if (data == null or size < @sizeOf(ExecEvent)) return 0;
    const ev: *const ExecEvent = @ptrCast(@alignCast(data.?));

    const record = .{
        .event = "agent_tagged",
        .pid = ev.pid,
        .tag = ev.tag,
        .exe = cstr(&ev.filename),
    };
    const json = std.json.Stringify.valueAlloc(g_alloc, record, .{}) catch return 0;
    defer g_alloc.free(json);
    var h = std.hash.Wyhash.init(0x6578_6563);
    h.update(std.mem.asBytes(&ev.pid));
    h.update(std.mem.asBytes(&ev.tag));
    h.update(cstr(&ev.filename));
    _ = logRecord(h.final(), json);
    return 0;
}

// ===================================================================
// Misc
// ===================================================================

fn loadConfig(path: []const u8) !std.json.Parsed(RawConfig) {
    var zbuf: [MAX_PATH_BYTES]u8 = undefined;
    const zpath = try std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0);
    const fd = c.open(zpath.ptr, c.O_RDONLY);
    if (fd < 0) return error.ConfigOpenFailed;
    defer _ = c.close(fd);

    const size = c.lseek(fd, 0, c.SEEK_END);
    if (size < 0 or size > (1 << 20)) return error.ConfigTooLarge;
    _ = c.lseek(fd, 0, c.SEEK_SET);

    const content = try g_alloc.alloc(u8, @intCast(size));
    defer g_alloc.free(content);
    var total: usize = 0;
    while (total < content.len) {
        const n = c.read(fd, content.ptr + total, content.len - total);
        if (n < 0) return error.ConfigReadFailed;
        if (n == 0) break;
        total += @intCast(n);
    }
    // alloc_always: copy every string into the Parsed arena so it stays valid
    // after `content` is freed (default alloc_if_needed references the input).
    return std.json.parseFromSlice(RawConfig, g_alloc, content[0..total], .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}
