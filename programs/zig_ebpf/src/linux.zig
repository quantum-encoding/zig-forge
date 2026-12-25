//! The kernel's side, through bpf(2) and nothing else: maps, loading, test runs. Little-endian
//! machines only.

const std = @import("std");
const builtin = @import("builtin");
const insn = @import("insn.zig");
const Insn = insn.Insn;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

pub const Fd = linux.fd_t;
pub const MapType = linux.BPF.MapType;
pub const ProgType = linux.BPF.ProgType;

comptime {
    if (builtin.cpu.arch.endian() != .little) @compileError("zig_ebpf's kernel side is for little-endian machines");
}

pub const Error = error{
    /// Needs root, or CAP_BPF with CAP_NET_ADMIN or CAP_PERFMON.
    PermissionDenied,
    /// The kernel does not have this, or an argument is wrong. It does not say which.
    Invalid,
    NotSupported,
    NotFound,
    Exists,
    Busy,
    /// A map is full, or a program too large.
    TooBig,
    NoMemory,
    /// A buffer is too small for the answer.
    NoSpace,
    Unexpected,
};

pub fn errorOf(e: linux.E) Error {
    return switch (e) {
        .PERM, .ACCES => error.PermissionDenied,
        .INVAL => error.Invalid,
        .OPNOTSUPP, .NOSYS => error.NotSupported,
        .NOENT, .NODEV, .SRCH => error.NotFound,
        .EXIST => error.Exists,
        .BUSY, .AGAIN, .INTR => error.Busy,
        .@"2BIG" => error.TooBig,
        .NOMEM => error.NoMemory,
        .NOSPC => error.NoSpace,
        else => error.Unexpected,
    };
}

pub const Cmd = enum(u32) {
    map_create = 0,
    map_lookup_elem = 1,
    map_update_elem = 2,
    map_delete_elem = 3,
    map_get_next_key = 4,
    prog_load = 5,
    prog_attach = 8,
    prog_detach = 9,
    prog_test_run = 10,
    raw_tracepoint_open = 17,
    btf_load = 18,
    map_freeze = 22,
    link_create = 28,
    link_update = 29,
};

/// The parts of the kernel's `union bpf_attr` that are used here. tools/abi.py compares them
/// with the kernel's header.
pub const attr = struct {
    pub const MapCreate = extern struct {
        map_type: u32 = 0,
        key_size: u32 = 0,
        value_size: u32 = 0,
        max_entries: u32 = 0,
        map_flags: u32 = 0,
        inner_map_fd: u32 = 0,
        numa_node: u32 = 0,
        map_name: [16]u8 = @splat(0),
        map_ifindex: u32 = 0,
        btf_fd: u32 = 0,
        btf_key_type_id: u32 = 0,
        btf_value_type_id: u32 = 0,
        btf_vmlinux_value_type_id: u32 = 0,
        map_extra: u64 = 0,
    };
    pub const MapElem = extern struct {
        map_fd: u32 = 0,
        _pad: u32 = 0,
        key: u64 = 0,
        /// Or the next key.
        value: u64 = 0,
        flags: u64 = 0,
    };
    pub const ProgLoad = extern struct {
        prog_type: u32 = 0,
        insn_cnt: u32 = 0,
        insns: u64 = 0,
        license: u64 = 0,
        log_level: u32 = 0,
        log_size: u32 = 0,
        log_buf: u64 = 0,
        kern_version: u32 = 0,
        prog_flags: u32 = 0,
        prog_name: [16]u8 = @splat(0),
        prog_ifindex: u32 = 0,
        expected_attach_type: u32 = 0,
        prog_btf_fd: u32 = 0,
        func_info_rec_size: u32 = 0,
        func_info: u64 = 0,
        func_info_cnt: u32 = 0,
        line_info_rec_size: u32 = 0,
        line_info: u64 = 0,
        line_info_cnt: u32 = 0,
        attach_btf_id: u32 = 0,
        attach_prog_fd: u32 = 0,
        core_relo_cnt: u32 = 0,
        fd_array: u64 = 0,
    };
    pub const TestRun = extern struct {
        prog_fd: u32 = 0,
        retval: u32 = 0,
        data_size_in: u32 = 0,
        data_size_out: u32 = 0,
        data_in: u64 = 0,
        data_out: u64 = 0,
        repeat: u32 = 0,
        duration: u32 = 0,
        ctx_size_in: u32 = 0,
        ctx_size_out: u32 = 0,
        ctx_in: u64 = 0,
        ctx_out: u64 = 0,
    };
    pub const LinkCreate = extern struct {
        prog_fd: u32 = 0,
        /// Or the number of a network interface.
        target_fd: u32 = 0,
        attach_type: u32 = 0,
        flags: u32 = 0,
        /// The cookie of a perf link; zero elsewhere.
        extra: u64 = 0,
        extra2: u64 = 0,
    };
    pub const LinkUpdate = extern struct {
        link_fd: u32 = 0,
        new_prog_fd: u32 = 0,
        flags: u32 = 0,
        old_prog_fd: u32 = 0,
    };
    pub const ProgAttach = extern struct {
        target_fd: u32 = 0,
        attach_bpf_fd: u32 = 0,
        attach_type: u32 = 0,
        attach_flags: u32 = 0,
        replace_bpf_fd: u32 = 0,
    };
    pub const RawTracepoint = extern struct {
        name: u64 = 0,
        prog_fd: u32 = 0,
        _pad: u32 = 0,
    };
    pub const BtfLoad = extern struct {
        btf: u64 = 0,
        btf_log_buf: u64 = 0,
        btf_size: u32 = 0,
        btf_log_size: u32 = 0,
        btf_log_level: u32 = 0,
        _pad: u32 = 0,
    };
};

/// `a` points to one of the structs in `attr`. The kernel accepts one that is longer than it
/// knows as long as the rest is zero.
pub fn call(cmd: Cmd, a: anytype) Error!usize {
    // Padding would hold whatever was in memory, and the kernel wants zeros there.
    comptime {
        var used: usize = 0;
        const T = @TypeOf(a.*);
        for (std.meta.fieldNames(T)) |name| used += @sizeOf(@FieldType(T, name));
        std.debug.assert(used == @sizeOf(T));
    }
    var attempts: usize = 5;
    while (true) {
        attempts -= 1;
        const rc = linux.syscall3(.bpf, @intFromEnum(cmd), @intFromPtr(a), @sizeOf(@TypeOf(a.*)));
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            // The verifier stops for signals.
            .AGAIN, .INTR => |e| if (attempts == 0) return errorOf(e),
            else => |e| return errorOf(e),
        }
    }
}

fn address(p: anytype) u64 {
    return @intFromPtr(p);
}

pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}

/// What the kernel takes for a name: at most 15 characters of a small set.
fn objectName(name: []const u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    for (name[0..@min(name.len, 15)], 0..) |c, i| out[i] = if (std.ascii.isAlphanumeric(c) or c == '.') c else '_';
    return out;
}

/// The CPUs that maps with a value for each CPU have room for.
pub fn possibleCpus() Error!u32 {
    var buf: [64]u8 = undefined;
    const fd = try sys(linux.open("/sys/devices/system/cpu/possible", .{ .CLOEXEC = true }, 0));
    defer close(@intCast(fd));
    const n = try sys(linux.read(@intCast(fd), &buf, buf.len));
    // "0-7"; whatever the ranges, the last number is the highest.
    const text = std.mem.trim(u8, buf[0..n], " \n");
    const at = if (std.mem.lastIndexOfAny(u8, text, "-,")) |i| i + 1 else 0;
    return (std.fmt.parseInt(u16, text[at..], 10) catch return error.Unexpected) + @as(u32, 1);
}

pub fn sys(rc: usize) Error!usize {
    const e = linux.errno(rc);
    return if (e == .SUCCESS) rc else errorOf(e);
}

pub const MapSpec = struct {
    name: []const u8 = "",
    type: MapType,
    key_size: u32,
    value_size: u32,
    max_entries: u32,
    flags: u32 = 0,
    extra: u64 = 0,
    /// Numbers of the types in the BTF object `btf_fd`.
    btf_fd: Fd = 0,
    btf_key_type: u32 = 0,
    btf_value_type: u32 = 0,
};

pub const Map = struct {
    fd: Fd,
    type: MapType,
    key_size: u32,
    /// Of one entry as system calls copy it: with a value for each CPU, all of them.
    value_size: u32,
    max_entries: u32,

    pub fn create(spec: MapSpec) Error!Map {
        const a: attr.MapCreate = .{
            .map_type = @intFromEnum(spec.type),
            .key_size = spec.key_size,
            .value_size = spec.value_size,
            .max_entries = spec.max_entries,
            .map_flags = spec.flags,
            .map_extra = spec.extra,
            .map_name = objectName(spec.name),
            .btf_fd = @bitCast(spec.btf_fd),
            .btf_key_type_id = spec.btf_key_type,
            .btf_value_type_id = spec.btf_value_type,
        };
        const per_cpu = switch (spec.type) {
            .percpu_hash, .percpu_array, .lru_percpu_hash, .percpu_cgroup_storage => true,
            else => false,
        };
        // Each CPU's value starts at a multiple of 8.
        const size = if (per_cpu)
            std.math.cast(u32, std.mem.alignForward(u64, spec.value_size, 8) * try possibleCpus()) orelse return error.TooBig
        else
            spec.value_size;
        const fd = try call(.map_create, &a);
        return .{
            .fd = @intCast(fd),
            .type = spec.type,
            .key_size = spec.key_size,
            .value_size = size,
            .max_entries = spec.max_entries,
        };
    }

    pub fn close(m: Map) void {
        _ = linux.close(m.fd);
    }

    /// The kernel copies as much as the map was made with, so the lengths have to be right.
    fn sizes(m: Map, key: []const u8, value: ?[]const u8) Error!void {
        if (key.len != m.key_size) return error.Invalid;
        if (value) |v| if (v.len != m.value_size) return error.Invalid;
    }

    /// False when there is no such entry.
    pub fn lookup(m: Map, key: []const u8, value: []u8) Error!bool {
        try m.sizes(key, value);
        const a: attr.MapElem = .{ .map_fd = @bitCast(m.fd), .key = address(key.ptr), .value = address(value.ptr) };
        _ = call(.map_lookup_elem, &a) catch |e| return if (e == error.NotFound) false else e;
        return true;
    }

    pub const When = enum(u64) { any = 0, absent = 1, present = 2 };

    pub fn update(m: Map, key: []const u8, value: []const u8, when: When) Error!void {
        try m.sizes(key, value);
        const a: attr.MapElem = .{ .map_fd = @bitCast(m.fd), .key = address(key.ptr), .value = address(value.ptr), .flags = @intFromEnum(when) };
        _ = try call(.map_update_elem, &a);
    }

    /// False when there was no such entry.
    pub fn delete(m: Map, key: []const u8) Error!bool {
        try m.sizes(key, null);
        const a: attr.MapElem = .{ .map_fd = @bitCast(m.fd), .key = address(key.ptr) };
        _ = call(.map_delete_elem, &a) catch |e| return if (e == error.NotFound) false else e;
        return true;
    }

    /// The key after `key`, or the first one for null. False at the end.
    pub fn next(m: Map, key: ?[]const u8, out: []u8) Error!bool {
        try m.sizes(key orelse out, null);
        try m.sizes(out, null);
        const a: attr.MapElem = .{ .map_fd = @bitCast(m.fd), .key = if (key) |k| address(k.ptr) else 0, .value = address(out.ptr) };
        _ = call(.map_get_next_key, &a) catch |e| return if (e == error.NotFound) false else e;
        return true;
    }

    /// No system call can change it any more.
    pub fn freeze(m: Map) Error!void {
        const a: attr.MapElem = .{ .map_fd = @bitCast(m.fd) };
        _ = try call(.map_freeze, &a);
    }
};

/// Gives type information to the kernel, for maps and programs to refer to.
pub fn loadBtf(bytes: []const u8) Error!Fd {
    const a: attr.BtfLoad = .{ .btf = address(bytes.ptr), .btf_size = std.math.cast(u32, bytes.len) orelse return error.TooBig };
    return @intCast(try call(.btf_load, &a));
}

pub const ProgSpec = struct {
    name: []const u8 = "",
    type: ProgType,
    /// A number of the kernel's `enum bpf_attach_type`. Some types need it.
    attach_type: u32 = 0,
    /// Many helpers are only for programs under the GPL.
    license: [:0]const u8 = "Proprietary",
    flags: u32 = 0,
    btf_fd: Fd = 0,
    /// In the layout of `struct bpf_func_info` and `struct bpf_line_info`.
    func_info: []const [2]u32 = &.{},
    line_info: []const [4]u32 = &.{},
    /// The type in the kernel's BTF that fentry, LSM and similar programs attach to.
    attach_btf_id: u32 = 0,
};

/// What the verifier says about a program it refuses.
pub const Log = struct {
    buf: []u8,
    len: usize = 0,
    /// 2 for every step it takes.
    level: u32 = 1,
    /// Also when it accepts.
    always: bool = false,

    pub fn text(l: *const Log) []const u8 {
        return l.buf[0..l.len];
    }
};

pub const LoadError = Error || error{ Refused, UnknownMap, OutOfMemory };

pub const Prog = struct {
    fd: Fd,

    /// `maps` are what `map_idx` in the code counts. The kernel's verifier decides; `log` gets
    /// what it says when it refuses.
    pub fn load(gpa: Allocator, code: []const Insn, maps: []const Fd, spec: ProgSpec, log: ?*Log) LoadError!Prog {
        if (log) |l| l.len = 0;
        const own = try gpa.dupe(Insn, code);
        defer gpa.free(own);
        try useMaps(own, maps);
        var a: attr.ProgLoad = .{
            .prog_type = @intFromEnum(spec.type),
            .insn_cnt = std.math.cast(u32, own.len) orelse return error.TooBig,
            .insns = address(own.ptr),
            .license = address(spec.license.ptr),
            .prog_flags = spec.flags,
            .prog_name = objectName(spec.name),
            .expected_attach_type = spec.attach_type,
            .prog_btf_fd = @bitCast(spec.btf_fd),
            .func_info_rec_size = if (spec.func_info.len != 0) 8 else 0,
            .func_info = if (spec.func_info.len != 0) address(spec.func_info.ptr) else 0,
            .func_info_cnt = @intCast(spec.func_info.len),
            .line_info_rec_size = if (spec.line_info.len != 0) 16 else 0,
            .line_info = if (spec.line_info.len != 0) address(spec.line_info.ptr) else 0,
            .line_info_cnt = @intCast(spec.line_info.len),
            .attach_btf_id = spec.attach_btf_id,
        };
        // First without the log, which makes loading slow.
        var failure: LoadError = error.Unexpected;
        if (log == null or !log.?.always) {
            failure = if (call(.prog_load, &a)) |fd| return .{ .fd = @intCast(fd) } else |e| e;
        }
        const l = log orelse return failure;
        // The kernel wants room for 128 bytes at least.
        if (l.buf.len < 128) return if (l.always) error.NoSpace else failure;
        a.log_level = l.level;
        a.log_size = @intCast(@min(l.buf.len, std.math.maxInt(u32) >> 2));
        a.log_buf = address(l.buf.ptr);
        l.buf[0] = 0;
        // Kernels before 6.4 say NoSpace when the log does not fit, later ones keep its end.
        const again = call(.prog_load, &a);
        l.len = std.mem.indexOfScalar(u8, l.buf, 0) orelse l.buf.len;
        const fd = again catch |e| return if (l.len != 0 and e != error.NoSpace) error.Refused else if (l.always) e else if (l.len != 0) error.Refused else failure;
        return .{ .fd = @intCast(fd) };
    }

    pub fn close(p: Prog) void {
        _ = linux.close(p.fd);
    }

    pub const Run = struct {
        data: []const u8 = &.{},
        /// Where the packet goes as the program leaves it.
        out: []u8 = &.{},
        context: []const u8 = &.{},
        repeat: u32 = 1,
    };
    pub const Ran = struct { result: u32, out: []u8, nanoseconds: u32 };

    /// Runs the program in the kernel on made-up input. Not every type can.
    pub fn run(p: Prog, r: Run) Error!Ran {
        var a: attr.TestRun = .{
            .prog_fd = @bitCast(p.fd),
            .data_size_in = @intCast(r.data.len),
            .data_size_out = @intCast(r.out.len),
            .data_in = if (r.data.len != 0) address(r.data.ptr) else 0,
            .data_out = if (r.out.len != 0) address(r.out.ptr) else 0,
            .repeat = r.repeat,
            .ctx_size_in = @intCast(r.context.len),
            .ctx_in = if (r.context.len != 0) address(r.context.ptr) else 0,
        };
        _ = try call(.prog_test_run, &a);
        return .{ .result = a.retval, .out = r.out[0..@min(a.data_size_out, r.out.len)], .nanoseconds = a.duration };
    }
};

/// Puts file descriptors where the code has indexes.
fn useMaps(code: []Insn, maps: []const Fd) error{UnknownMap}!void {
    var at: usize = 0;
    while (at < code.len) : (at += 1) {
        const i = &code[at];
        if (i.code != 0x18) continue;
        at += 1;
        const to: insn.Reg = switch (@intFromEnum(i.src)) {
            5 => .r1,
            6 => .r2,
            else => continue,
        };
        const n: u32 = @bitCast(i.imm);
        if (n >= maps.len) return error.UnknownMap;
        i.src = to;
        i.imm = maps[n];
    }
}
