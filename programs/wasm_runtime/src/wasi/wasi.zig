//! ═══════════════════════════════════════════════════════════════════════════
//! WASI - WebAssembly System Interface Preview 1
//! ═══════════════════════════════════════════════════════════════════════════
//!
//! Implements WASI preview1 syscalls for WebAssembly modules.
//! https://github.com/WebAssembly/WASI/blob/main/legacy/preview1/docs.md
//!
//! Supported functions:
//! • fd_write - Write to file descriptor
//! • fd_read - Read from file descriptor
//! • fd_close - Close file descriptor
//! • proc_exit - Exit process
//! • args_get, args_sizes_get - Command line arguments
//! • environ_get, environ_sizes_get - Environment variables
//! • clock_time_get - Get current time
//! • random_get - Get random bytes
//!
//! Every other function answers ENOSYS. There are no files and no directories:
//! a guest has the three standard descriptors and no way to open another.

const std = @import("std");
const builtin = @import("builtin");
const interpreter = @import("../core/interpreter.zig");
const binary = @import("../core/binary.zig");
const types = @import("../core/types.zig");

/// Cross-platform secure random bytes.
///
/// Returns an error rather than falling back to anything weaker. The previous
/// fallback zero-filled the buffer on unsupported targets and still reported
/// success, so a guest asking for cryptographic randomness silently received
/// an all-zero key. A guest that cannot be given real entropy must be told so
/// (WASI `ENOSYS`), never handed predictable bytes.
fn getRandomBytes(buf: []u8) error{RandomSourceUnavailable}!void {
    switch (builtin.os.tag) {
        .macos, .ios, .tvos, .watchos => {
            std.c.arc4random_buf(buf.ptr, buf.len);
        },
        .linux => {
            // getrandom may return a short count; loop until the buffer is
            // filled and surface any hard failure.
            var filled: usize = 0;
            while (filled < buf.len) {
                const rc = std.os.linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
                const signed: isize = @bitCast(rc);
                if (signed <= 0) return error.RandomSourceUnavailable;
                filled += @intCast(signed);
            }
        },
        else => return error.RandomSourceUnavailable,
    }
}

const Instance = interpreter.Instance;
const Memory = interpreter.Memory;
const Value = types.Value;
const Module = binary.Module;

/// WASI error codes
pub const Errno = enum(u16) {
    success = 0,
    toobig = 1,
    access = 2,
    addrinuse = 3,
    addrnotavail = 4,
    afnosupport = 5,
    again = 6,
    already = 7,
    badf = 8,
    badmsg = 9,
    busy = 10,
    canceled = 11,
    child = 12,
    connaborted = 13,
    connrefused = 14,
    connreset = 15,
    deadlk = 16,
    destaddrreq = 17,
    dom = 18,
    dquot = 19,
    exist = 20,
    fault = 21,
    fbig = 22,
    hostunreach = 23,
    idrm = 24,
    ilseq = 25,
    inprogress = 26,
    intr = 27,
    inval = 28,
    io = 29,
    isconn = 30,
    isdir = 31,
    loop = 32,
    mfile = 33,
    mlink = 34,
    msgsize = 35,
    multihop = 36,
    nametoolong = 37,
    netdown = 38,
    netreset = 39,
    netunreach = 40,
    nfile = 41,
    nobufs = 42,
    nodev = 43,
    noent = 44,
    noexec = 45,
    nolck = 46,
    nolink = 47,
    nomem = 48,
    nomsg = 49,
    noprotoopt = 50,
    nospc = 51,
    nosys = 52,
    notconn = 53,
    notdir = 54,
    notempty = 55,
    notrecoverable = 56,
    notsock = 57,
    notsup = 58,
    notty = 59,
    nxio = 60,
    overflow = 61,
    ownerdead = 62,
    perm = 63,
    pipe = 64,
    proto = 65,
    protonosupport = 66,
    prototype = 67,
    range = 68,
    rofs = 69,
    spipe = 70,
    srch = 71,
    stale = 72,
    timedout = 73,
    txtbsy = 74,
    xdev = 75,
    notcapable = 76,
};

/// WASI clock IDs
pub const ClockId = enum(u32) {
    realtime = 0,
    monotonic = 1,
    process_cputime_id = 2,
    thread_cputime_id = 3,
};

/// WASI configuration
pub const Config = struct {
    args: []const []const u8 = &.{},
    env: []const [2][]const u8 = &.{},
    stdin: ?std.Io.File = null,
    stdout: ?std.Io.File = null,
    stderr: ?std.Io.File = null,
    limits: interpreter.Limits = .{},
};

/// WASI-enabled instance wrapper
pub const WasiInstance = struct {
    allocator: std.mem.Allocator,
    instance: Instance,
    config: Config,

    /// Standard input, output and error, by descriptor.
    files: [3]std.Io.File,

    /// Exit code (set by proc_exit)
    exit_code: ?u32 = null,

    pub fn init(allocator: std.mem.Allocator, module: *const Module, config: Config) !WasiInstance {
        return .{
            .allocator = allocator,
            .instance = try Instance.initOptions(allocator, module, .{ .limits = config.limits }),
            .config = config,
            .files = .{
                config.stdin orelse std.Io.File.stdin(),
                config.stdout orelse std.Io.File.stdout(),
                config.stderr orelse std.Io.File.stderr(),
            },
        };
    }

    /// Set up the import resolver on the instance
    /// Must be called after init to wire up WASI imports
    pub fn setupImports(self: *WasiInstance) void {
        self.instance.import_resolver = resolveImport;
        self.instance.import_resolver_ctx = @ptrCast(self);
    }

    /// Import resolver callback
    fn resolveImport(
        ctx: *anyopaque,
        module_name: []const u8,
        func_name: []const u8,
        args: []const Value,
    ) interpreter.TrapError!?Value {
        const self: *WasiInstance = @ptrCast(@alignCast(ctx));

        // Only handle wasi_snapshot_preview1 and wasi_unstable
        if (!std.mem.eql(u8, module_name, "wasi_snapshot_preview1") and
            !std.mem.eql(u8, module_name, "wasi_unstable"))
        {
            return error.InvalidFunction;
        }

        return self.callWasi(func_name, args);
    }

    pub fn deinit(self: *WasiInstance) void {
        self.instance.deinit();
    }

    /// Run the _start function
    pub fn run(self: *WasiInstance) !u32 {
        return self.runEntry("_start");
    }

    /// Run an exported function without parameters; its exit code.
    pub fn runEntry(self: *WasiInstance, name: []const u8) !u32 {
        _ = self.instance.call(name, &.{}) catch |err| {
            if (err == error.Exit) return self.exit_code.?;
            return err;
        };
        return 0;
    }

    /// Call a WASI function
    pub fn callWasi(self: *WasiInstance, name: []const u8, args: []const Value) interpreter.TrapError!?Value {
        const calls = std.StaticStringMap(*const fn (*WasiInstance, []const Value) interpreter.TrapError!?Value).initComptime(.{
            .{ "fd_write", fdWrite },
            .{ "fd_read", fdRead },
            .{ "fd_close", fdClose },
            .{ "proc_exit", procExit },
            .{ "args_sizes_get", argsSizesGet },
            .{ "args_get", argsGet },
            .{ "environ_sizes_get", environSizesGet },
            .{ "environ_get", environGet },
            .{ "clock_time_get", clockTimeGet },
            .{ "random_get", randomGet },
        });
        // A call to the system is worth about a hundred instructions.
        try self.instance.charge(64 * 100);
        const f = calls.get(name) orelse return errno(.nosys);
        return f(self, args);
    }

    fn errno(e: Errno) Value {
        return .{ .i32 = @intFromEnum(e) };
    }

    fn getMemory(self: *WasiInstance) ?*Memory {
        if (self.instance.memories.len == 0) return null;
        return &self.instance.memories[0];
    }

    // ═══════════════════════════════════════════════════════════════════════
    // WASI Functions
    // ═══════════════════════════════════════════════════════════════════════

    /// The most buffers one call takes, as Linux's IOV_MAX.
    const max_iovs = 1024;

    /// The guest's next buffer of the list at `iovs`, cut so that the sum still
    /// fits the i32 a caller gets.
    fn iov(self: *WasiInstance, mem: *Memory, iovs: u32, i: u32, sum: usize) (interpreter.TrapError || error{Fault})![]u8 {
        const at = @as(u64, iovs) + @as(u64, i) * 8;
        const ptr = mem.load(u32, at) catch return error.Fault;
        const len = mem.load(u32, at + 4) catch return error.Fault;
        const buf = mem.slice(ptr, len) catch return error.Fault;
        // An empty buffer is work too.
        try self.instance.charge(64 + @as(u64, buf.len));
        return buf[0..@min(buf.len, std.math.maxInt(i32) - sum)];
    }

    /// fd_write(fd, iovs_ptr, iovs_len, nwritten_ptr) -> errno
    fn fdWrite(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        return self.transfer(args, .write);
    }

    /// fd_read(fd, iovs_ptr, iovs_len, nread_ptr) -> errno
    fn fdRead(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        return self.transfer(args, .read);
    }

    fn transfer(self: *WasiInstance, args: []const Value, way: enum { read, write }) interpreter.TrapError!?Value {
        if (args.len < 4) return errno(.inval);
        const fd = args[0].asU32();
        const iovs = args[1].asU32();
        const count = args[2].asU32();
        const done_ptr = args[3].asU32();

        if (fd >= self.files.len or (fd == 0) != (way == .read)) return errno(.badf);
        if (count > max_iovs) return errno(.inval);
        const mem = self.getMemory() orelse return errno(.fault);
        // Before anything is read or written: what the guest can't be told of
        // must not have happened.
        _ = mem.slice(done_ptr, 4) catch return errno(.fault);

        const io = std.Io.Threaded.global_single_threaded.io();
        const file = self.files[fd];
        var sum: usize = 0;
        var to: [max_iovs][]u8 = undefined;
        var n_to: usize = 0;
        for (0..count) |i| {
            const buf = self.iov(mem, iovs, @intCast(i), sum) catch |e| switch (e) {
                error.Fault => return errno(.fault),
                else => |x| return x,
            };
            if (buf.len == 0) continue;
            if (way == .write) {
                file.writeStreamingAll(io, buf) catch return errno(.io);
            } else {
                to[n_to] = buf;
                n_to += 1;
            }
            sum += buf.len;
        }
        // One read for all buffers: a second one could wait while the guest has bytes to work on.
        if (n_to != 0) sum = file.readStreaming(io, to[0..n_to]) catch |e| switch (e) {
            error.EndOfStream => 0,
            else => return errno(.io),
        };
        mem.store(u32, done_ptr, @intCast(sum)) catch return errno(.fault);
        return errno(.success);
    }

    /// fd_close(fd) -> errno. The standard descriptors are the host's.
    fn fdClose(_: *WasiInstance, _: []const Value) interpreter.TrapError!?Value {
        return errno(.badf);
    }

    /// proc_exit(code) -> noreturn
    fn procExit(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        self.exit_code = if (args.len < 1) 1 else args[0].asU32();
        return error.Exit;
    }

    /// args_sizes_get(argc_ptr, argv_buf_size_ptr) -> errno
    fn argsSizesGet(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        if (args.len < 2) return errno(.inval);

        const argc_ptr: u32 = @bitCast(args[0].asI32());
        const argv_buf_size_ptr: u32 = @bitCast(args[1].asI32());

        const mem = self.getMemory() orelse return errno(.fault);

        var buf_size: u32 = 0;
        for (self.config.args) |arg| {
            buf_size += @intCast(arg.len + 1); // +1 for null terminator
        }

        mem.store(i32, argc_ptr, @intCast(self.config.args.len)) catch {
            return errno(.fault);
        };
        mem.store(i32, argv_buf_size_ptr, @intCast(buf_size)) catch {
            return errno(.fault);
        };

        return errno(.success);
    }

    /// args_get(argv_ptr, argv_buf_ptr) -> errno
    fn argsGet(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        if (args.len < 2) return errno(.inval);

        const argv_ptr: u32 = @bitCast(args[0].asI32());
        const argv_buf_ptr: u32 = @bitCast(args[1].asI32());

        const mem = self.getMemory() orelse return errno(.fault);

        // All pointer arithmetic below mixes guest-supplied base pointers with
        // host-side lengths. Compute in usize and bounds-check against the
        // guest memory before every write: the previous u32 adds panicked in
        // safe builds on a large argv_ptr / argv_buf_ptr.
        var buf_offset: usize = 0;
        for (self.config.args, 0..) |arg, i| {
            const slot = @as(usize, argv_ptr) + i * 4;
            const dest_start = @as(usize, argv_buf_ptr) + buf_offset;
            if (slot + 4 > mem.data.len) return errno(.fault);
            if (dest_start + arg.len + 1 > mem.data.len) {
                return errno(.fault);
            }
            if (dest_start > std.math.maxInt(u32)) return errno(.fault);

            // Write pointer to argv array
            mem.store(i32, @intCast(slot), @bitCast(@as(u32, @intCast(dest_start)))) catch {
                return errno(.fault);
            };

            @memcpy(mem.data[dest_start..][0..arg.len], arg);
            mem.data[dest_start + arg.len] = 0; // null terminator

            buf_offset += arg.len + 1;
        }

        return errno(.success);
    }

    /// environ_sizes_get(environ_count_ptr, environ_buf_size_ptr) -> errno
    fn environSizesGet(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        if (args.len < 2) return errno(.inval);

        const count_ptr: u32 = @bitCast(args[0].asI32());
        const buf_size_ptr: u32 = @bitCast(args[1].asI32());

        const mem = self.getMemory() orelse return errno(.fault);

        var buf_size: u32 = 0;
        for (self.config.env) |kv| {
            buf_size += @intCast(kv[0].len + 1 + kv[1].len + 1); // KEY=VALUE\0
        }

        mem.store(i32, count_ptr, @intCast(self.config.env.len)) catch {
            return errno(.fault);
        };
        mem.store(i32, buf_size_ptr, @intCast(buf_size)) catch {
            return errno(.fault);
        };

        return errno(.success);
    }

    /// environ_get(environ_ptr, environ_buf_ptr) -> errno
    fn environGet(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        if (args.len < 2) return errno(.inval);

        const environ_ptr: u32 = @bitCast(args[0].asI32());
        const environ_buf_ptr: u32 = @bitCast(args[1].asI32());

        const mem = self.getMemory() orelse return errno(.fault);

        // See argsGet: usize arithmetic plus an explicit bounds check on every
        // guest pointer, rather than u32 adds that panic before the check.
        var buf_offset: usize = 0;
        for (self.config.env, 0..) |kv, i| {
            // Write KEY=VALUE\0
            const key = kv[0];
            const val = kv[1];
            const total_len = key.len + 1 + val.len + 1;

            const slot = @as(usize, environ_ptr) + i * 4;
            const dest_start = @as(usize, environ_buf_ptr) + buf_offset;
            if (slot + 4 > mem.data.len) return errno(.fault);
            if (dest_start + total_len > mem.data.len) {
                return errno(.fault);
            }
            if (dest_start > std.math.maxInt(u32)) return errno(.fault);

            // Write pointer
            mem.store(i32, @intCast(slot), @bitCast(@as(u32, @intCast(dest_start)))) catch {
                return errno(.fault);
            };

            @memcpy(mem.data[dest_start..][0..key.len], key);
            mem.data[dest_start + key.len] = '=';
            @memcpy(mem.data[dest_start + key.len + 1 ..][0..val.len], val);
            mem.data[dest_start + key.len + 1 + val.len] = 0;

            buf_offset += total_len;
        }

        return errno(.success);
    }

    /// clock_time_get(clock_id, precision, time_ptr) -> errno
    fn clockTimeGet(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        if (args.len < 3) return errno(.inval);

        const clock_id: u32 = @bitCast(args[0].asI32());
        // precision is args[1] - ignored
        const time_ptr: u32 = @bitCast(args[2].asI32());

        const mem = self.getMemory() orelse return errno(.fault);

        // The guest picks the clock id; an unknown one must return EINVAL
        // rather than panic on an invalid enum conversion.
        const clock: ClockId = std.enums.fromInt(ClockId, clock_id) orelse
            return errno(.inval);
        const timestamp: i64 = switch (clock) {
            .realtime => blk: {
                var ts: std.c.timespec = undefined;
                if (std.c.clock_gettime(.REALTIME, &ts) != 0) {
                    break :blk 0;
                }
                break :blk ts.sec * 1_000_000_000 + ts.nsec;
            },
            .monotonic => blk: {
                var ts: std.c.timespec = undefined;
                if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) {
                    break :blk 0;
                }
                break :blk ts.sec * 1_000_000_000 + ts.nsec;
            },
            else => return errno(.inval),
        };

        mem.store(i64, time_ptr, timestamp) catch {
            return errno(.fault);
        };

        return errno(.success);
    }

    /// random_get(buf_ptr, buf_len) -> errno
    fn randomGet(self: *WasiInstance, args: []const Value) interpreter.TrapError!?Value {
        if (args.len < 2) return errno(.inval);

        const buf_ptr: u32 = @bitCast(args[0].asI32());
        const buf_len: u32 = @bitCast(args[1].asI32());

        const mem = self.getMemory() orelse return errno(.fault);

        // Widen before adding: both operands are guest-controlled u32 and the
        // non-wrapping add panicked in safe builds.
        const end = @as(usize, buf_ptr) + @as(usize, buf_len);
        if (end > mem.data.len) {
            return errno(.fault);
        }

        // The kernel takes some 2 ns for a byte: one unit each.
        try self.instance.charge(@as(u64, buf_len) * 64);
        getRandomBytes(mem.data[buf_ptr..][0..buf_len]) catch {
            return errno(.nosys);
        };

        return errno(.success);
    }
};

// ═══════════════════════════════════════════════════════════════════════════
// Tests
// ═══════════════════════════════════════════════════════════════════════════

test "errno values" {
    try std.testing.expectEqual(@as(u16, 0), @intFromEnum(Errno.success));
    try std.testing.expectEqual(@as(u16, 8), @intFromEnum(Errno.badf));
    try std.testing.expectEqual(@as(u16, 52), @intFromEnum(Errno.nosys));
}
