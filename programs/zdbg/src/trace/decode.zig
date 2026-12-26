//! Writes system calls the way strace does. The traced program chooses every number and
//! every byte here: what is read of its memory is bounded, and strings are escaped.

const std = @import("std");
const machine = @import("../machine.zig");
const calls = @import("calls.zig");
const names = @import("names.zig");
const Io = std.Io;
const Arch = machine.Arch;
const Error = Io.Writer.Error;
const hex = names.hex;

pub const Call = struct { number: u64, args: [6]u64, sp: u64 = 0 };

pub const Return = struct {
    value: i64,
    failed: bool,
};

const path_max = 4096;
const list_max = 32;

pub const Decoder = struct {
    arch: Arch,
    memory: machine.Memory,
    out: *Io.Writer,
    /// How much of a string or buffer is shown. Paths are shown whole.
    text_max: usize = 32,

    /// The name of the call and its arguments up to the first that the kernel fills in.
    /// Gives the number of arguments written, for `leave`.
    pub fn enter(d: Decoder, c: *const Call) Error!usize {
        const name = calls.name(d.arch, c.number) orelse {
            try d.out.print("syscall_0x{x}(", .{c.number});
            try d.plain(c);
            return c.args.len;
        };
        try d.out.print("{s}(", .{name});
        const spec = calls.spec(name) orelse {
            try d.plain(c);
            return c.args.len;
        };
        for (spec[1], 0..) |kind, i| {
            if (kind.isOutput()) {
                if (i > 0 and kind != .clone_rest) try d.out.writeAll(", ");
                return i;
            }
            try d.argument(kind, c, i, .{ .value = 0, .failed = false }, i > 0);
        }
        return spec[1].len;
    }

    /// The other arguments and the result, without the end of the line.
    pub fn leave(d: Decoder, c: *const Call, written: usize, r: Return) Error!void {
        const name = calls.name(d.arch, c.number);
        const spec: ?*const calls.Spec = if (name) |n| calls.spec(n) else null;
        if (spec) |s| if (written < s[1].len) {
            for (s[1][written..], written..) |kind, i| try d.argument(kind, c, i, r, i > written);
        };
        try d.out.writeByte(')');
    }

    pub fn result(d: Decoder, c: *const Call, r: Return) Error!void {
        const w = d.out;
        const name = calls.name(d.arch, c.number) orelse "";
        const spec = calls.spec(name);
        if (r.failed) {
            const n: u64 = @abs(r.value);
            for (names.errors) |e| if (e[0] == n) {
                // Those above 511 are never seen by the program: the kernel repeats the call.
                if (n >= 512) return w.print("? {s} ({s})", .{ e[1], e[2] });
                return w.print("-1 {s} ({s})", .{ e[1], e[2] });
            };
            return w.print("-1 (errno {d})", .{n});
        }
        const v: u64 = @bitCast(r.value);
        switch (if (spec) |s| s[2] else .dec) {
            .hex => try w.print("{f}", .{hex(v)}),
            .octal => try octal(w, v),
            .none => try w.writeByte('?'),
            .dec => if (std.mem.eql(u8, name, "fcntl") and (c.args[1] == 3 or c.args[1] == 1 and v != 0)) {
                try w.print("{f} (flags ", .{hex(v)});
                try (if (c.args[1] == 1) names.fd_flags else names.open(d.arch)).write(w, v);
                try w.writeByte(')');
            } else try w.print("{d}", .{r.value}),
        }
        const polling = std.mem.eql(u8, name, "poll") or std.mem.eql(u8, name, "ppoll");
        if (r.value == 0 and (polling or std.mem.endsWith(u8, name, "select") or std.mem.eql(u8, name, "pselect6"))) try w.writeAll(" (Timeout)");
        if (r.value > 0 and polling) try d.ready(c.args[0], c.args[1]);
    }

    fn plain(d: Decoder, c: *const Call) Error!void {
        for (c.args, 0..) |a, i| {
            if (i > 0) try d.out.writeAll(", ");
            try d.out.print("{f}", .{hex(a)});
        }
    }

    fn argument(d: Decoder, kind: calls.Kind, c: *const Call, i: usize, r: Return, comma: bool) Error!void {
        const w = d.out;
        const v = c.args[i];
        const next = if (i + 1 < c.args.len) c.args[i + 1] else 0;
        const as_int: i32 = @bitCast(@as(u32, @truncate(v)));
        // Without a file to create there is no mode.
        if (kind == .open_mode and c.args[i - 1] & (0o100 | 0o20000000) == 0) return;
        if (kind == .new_place and c.args[i - 1] & 2 == 0) return;
        if (comma) try w.writeAll(", ");
        switch (kind) {
            .fd, .int => try w.print("{d}", .{as_int}),
            .dirfd => if (as_int == -100) try w.writeAll("AT_FDCWD") else try w.print("{d}", .{as_int}),
            .uint => try w.print("{d}", .{@as(u32, @truncate(v))}),
            .long => try w.print("{d}", .{@as(i64, @bitCast(v))}),
            .size => try w.print("{d}", .{v}),
            .hex => try w.print("{f}", .{hex(v)}),
            .pointer, .new_place => try d.address(v),
            .octal, .open_mode => try octal(w, v & 0xffffffff),
            .signal => try names.signal(w, v),
            .path => try d.string(v, path_max),
            .text => try d.string(v, d.text_max),
            .data => try d.buffer(v, next, false),
            .argv => try d.strings(v),
            .envp => {
                try d.address(v);
                if (v == 0) return;
                var n: usize = 0;
                while (n < 100_000) : (n += 1) if ((d.memory.int(v +% n * 8, 8) orelse return) == 0) break;
                try w.print(" /* {d} var{s} */", .{ n, if (n == 1) "" else "s" });
            },
            .open_flags => try names.open(d.arch).write(w, v & 0xffffffff),
            .prot => try names.prot.write(w, v),
            .map => try names.map.write(w, v),
            .mremap => try names.mremap.write(w, v),
            .msync => try names.msync.write(w, v),
            .access => try names.access.write(w, v & 0xffffffff),
            .at => try names.at.write(w, v & 0xffffffff),
            .at_access => try names.at_access.write(w, v & 0xffffffff),
            .statx_flags => try names.statx.write(w, v & 0xffffffff),
            .statx_mask => try names.statx_mask.write(w, v & 0xffffffff),
            .wait_flags => try names.wait.write(w, v & 0xffffffff),
            .wait4_flags => try names.wait4.write(w, v & 0xffffffff),
            .pipe_flags => try names.pipe.write(w, v & 0xffffffff),
            .random_flags => try names.random.write(w, v & 0xffffffff),
            .eventfd_flags => try names.eventfd.write(w, v & 0xffffffff),
            .epoll_flags => try names.epoll_create.write(w, v & 0xffffffff),
            .accept_flags => try names.accept.write(w, v & 0xffffffff),
            .msg_flags => try names.msg.write(w, v & 0xffffffff),
            .rename_flags => try names.rename.write(w, v & 0xffffffff),
            .memfd_flags => try names.memfd.write(w, v & 0xffffffff),
            .fallocate_flags => try names.fallocate.write(w, v & 0xffffffff),
            .splice_flags => try names.splice.write(w, v & 0xffffffff),
            .flock => try names.flock.write(w, v & 0xffffffff),
            .close_range_flags => try names.close_range.write(w, v & 0xffffffff),
            .rseq_flags => try names.rseq.write(w, v & 0xffffffff),
            .timer_flags => try names.timer.write(w, v & 0xffffffff),
            .xattr_flags => try names.xattr.write(w, v & 0xffffffff),
            .inotify_flags => try names.inotify.write(w, v & 0xffffffff),
            .mlock_flags => try names.mlock.write(w, v & 0xffffffff),
            .whence => try names.one(w, names.whence, v & 0xffffffff),
            .madvise => try names.one(w, names.madvise, v & 0xffffffff),
            .fadvise => try names.one(w, names.fadvise, v & 0xffffffff),
            .rlimit_name => try names.one(w, names.rlimit, v & 0xffffffff),
            .clock => try names.one(w, names.clock, v & 0xffffffff),
            .mask_how => try names.one(w, names.sigmask_how, v & 0xffffffff),
            .arch_prctl => try names.one(w, names.arch_prctl, v),
            .family => try names.one(w, names.family, v & 0xffffffff),
            .socket_type => try names.socket_type.write(w, v & 0xffffffff),
            .protocol => switch (c.args[0]) {
                2, 10 => try names.one(w, names.ip, v),
                16 => try names.one(w, names.netlink, v),
                else => try w.print("{d}", .{as_int}),
            },
            .shutdown => try names.one(w, names.shutdown, v),
            .level => try names.one(w, names.level, v),
            .option => try names.one(w, switch (c.args[1]) {
                1 => names.socket_option,
                6 => names.tcp_option,
                270 => names.netlink_option,
                else => &.{},
            }, v),
            .option_value => try d.option(v, @min(next, 0xffffffff)),
            .epoll_op => try names.one(w, names.epoll_op, v),
            .epoll_event => if (c.args[1] == 2) try d.address(v) else try d.epollEvent(v),
            .iov => try d.vectors(v, next, null),
            .msghdr => try d.message(v, null),
            .sockaddr => try d.socketAddress(v, @min(next, 0xffffffff)),
            .sigset => try d.signalSet(v, true),
            .sigaction => try d.signalAction(v),
            .rlimit => try d.limits(v),
            .timespec => try d.time(v, "tv_nsec"),
            .timeval => try d.time(v, "tv_usec"),
            .itimerval => try d.interval(v),
            .fdset => try d.descriptors(v, c.args[0]),
            .idtype => try names.one(w, &.{ .{ 0, "P_ALL" }, .{ 1, "P_PID" }, .{ 2, "P_PGID" }, .{ 3, "P_PIDFD" } }, v),
            .who => try names.one(w, &.{ .{ 0, "PRIO_PROCESS" }, .{ 1, "PRIO_PGRP" }, .{ 2, "PRIO_USER" } }, v),
            .clone => {
                try w.writeAll("child_stack=");
                try d.address(next);
                try w.writeAll(", flags=");
                try cloneFlags(w, v & 0xffffffff & ~@as(u64, 0xff), v & 0xff);
            },
            .clone3 => try d.clone3(v, next),
            .futex => try d.futex(c),
            .fcntl => try d.fcntl(c),
            .ioctl => {
                try names.one(w, names.ioctl, v & 0xffffffff);
                try w.writeAll(", ");
                try d.address(next);
            },
            .prctl => {
                try names.one(w, names.prctl, v & 0xffffffff);
                switch (v & 0xffffffff) {
                    2...4, 7, 8, 21, 36, 39 => {
                        if (v & 1 == 0 and v != 2) try w.print(", {d}", .{next});
                    },
                    23, 24 => {
                        try w.writeAll(", ");
                        if (next < names.capabilities.len) try w.print("CAP_{s}", .{names.capabilities[@intCast(next)]}) else try w.print("0x{x} /* CAP_??? */", .{next});
                    },
                    15 => {
                        try w.writeAll(", ");
                        try d.string(next, 15);
                    },
                    else => {
                        try w.writeAll(", ");
                        try d.address(next);
                    },
                }
            },
            .frame => {
                // In struct rt_sigframe. The siginfo comes before the rest on AArch64 only.
                const mask = d.memory.int(c.sp +% @as(u64, if (d.arch == .aarch64) 168 else 296), 8) orelse return;
                try w.writeAll("{mask=");
                try writeSet(w, mask);
                try w.writeByte('}');
            },
            .outputs => unreachable,
            .data_out => if (r.failed) try d.address(v) else try d.buffer(v, @min(next, @as(u64, @bitCast(r.value))), false),
            .random_out => if (r.failed) try d.address(v) else try d.buffer(v, @min(next, @as(u64, @bitCast(r.value))), true),
            .counted_out => if (r.failed) try d.address(v) else {
                var n: u64 = @min(next, @as(u64, @bitCast(r.value)));
                // getcwd counts the zero at the end.
                if (i == 0 and n > 0) n -= 1;
                try d.quoted(v, n, if (i == 0) path_max else d.text_max, false);
            },
            .text_out => if (r.failed) try d.address(v) else try d.string(v, d.text_max),
            .iov_out => try d.vectors(v, next, if (r.failed) 0 else @bitCast(r.value)),
            .msghdr_out => if (r.failed) try d.address(v) else try d.message(v, @bitCast(r.value)),
            .sockaddr_out => {
                const size = d.memory.int(next, 4);
                if (r.failed or v == 0 or size == null) try d.address(v) else try d.socketAddress(v, size.?);
            },
            .socklen_out => try d.number(v, r),
            .int_out => try d.number(v, r),
            .option_value_out => {
                const size = d.memory.int(next, 4);
                if (r.failed or size == null) try d.address(v) else try d.option(v, size.?);
            },
            .pair_out => {
                const x = d.memory.int(v, 8);
                if (r.failed or x == null) return d.address(v);
                try w.print("[{d}, {d}]", .{ @as(i32, @bitCast(@as(u32, @truncate(x.?)))), @as(i32, @bitCast(@as(u32, @truncate(x.? >> 32)))) });
            },
            .stat_out => if (r.failed) try d.address(v) else try d.status(v),
            .statx_out => if (r.failed) try d.address(v) else try d.statx(v),
            .status_out => if (r.failed or r.value == 0) try d.address(v) else {
                const x = d.memory.int(v, 4) orelse return d.address(v);
                try w.writeByte('[');
                try waitStatus(w, @truncate(x));
                try w.writeByte(']');
            },
            .siginfo_out => {
                var b: [128]u8 = undefined;
                if (r.failed or !d.memory.read(v, &b)) return d.address(v);
                if (std.mem.readInt(u32, b[0..4], .little) == 0) return w.writeAll("{}");
                try signalInfo(w, &b);
            },
            .sigset_out => if (r.failed) try d.address(v) else try d.signalSet(v, true),
            .sigaction_out => if (r.failed) try d.address(v) else try d.signalAction(v),
            .rlimit_out => if (r.failed) try d.address(v) else try d.limits(v),
            .timespec_out => if (r.failed) try d.address(v) else try d.time(v, "tv_nsec"),
            .left_out => if (r.failed and (r.value == -4 or r.value == -516)) try d.time(v, "tv_nsec") else try d.address(v),
            .timeval_out => if (r.failed) try d.address(v) else try d.time(v, "tv_usec"),
            .itimerval_out => if (r.failed) try d.address(v) else try d.interval(v),
            .uname_out => {
                if (r.failed or v == 0) return d.address(v);
                for ([_][]const u8{ "{sysname=", ", nodename=" }, 0..) |field, n| {
                    try w.writeAll(field);
                    try d.string(v +% n * 65, 64);
                }
                try w.writeAll(", ...}");
            },
            .sysinfo_out => {
                var b: [112]u8 = undefined;
                if (r.failed or !d.memory.read(v, &b)) return d.address(v);
                const field = struct {
                    fn get(x: *const [112]u8, at: usize) u64 {
                        return std.mem.readInt(u64, x[at..][0..8], .little);
                    }
                }.get;
                try w.print("{{uptime={d}, loads=[{d}, {d}, {d}]", .{ field(&b, 0), field(&b, 8), field(&b, 16), field(&b, 24) });
                for ([_][]const u8{ "totalram", "freeram", "sharedram", "bufferram", "totalswap", "freeswap" }, 4..) |n, at| try w.print(", {s}={d}", .{ n, field(&b, at * 8) });
                try w.print(", procs={d}, totalhigh={d}, freehigh={d}, mem_unit={d}}}", .{ std.mem.readInt(u16, b[80..82], .little), field(&b, 88), field(&b, 96), std.mem.readInt(u32, b[104..108], .little) });
            },
            .dirents_out => {
                try d.address(v);
                if (r.failed) return;
                const end: u64 = @min(next, @as(u64, @bitCast(r.value)));
                var at: u64 = 0;
                var n: usize = 0;
                while (at < end) : (n += 1) {
                    const size = d.memory.int(v +% at +% 16, 2) orelse return;
                    if (size == 0) return;
                    at += size;
                }
                try w.print(" /* {d} entr{s} */", .{ n, if (n == 1) "y" else "ies" });
            },
            .poll => {
                if (v == 0) return d.address(v);
                const count = next & 0xffffffff;
                try w.writeByte('[');
                for (0..@intCast(@min(count, list_max))) |n| {
                    if (n > 0) try w.writeAll(", ");
                    const x = d.memory.int(v +% n * 8, 8) orelse {
                        try d.address(v +% n * 8);
                        break;
                    };
                    const fd: i32 = @bitCast(@as(u32, @truncate(x)));
                    try w.print("{{fd={d}", .{fd});
                    if (fd >= 0) {
                        try w.writeAll(", events=");
                        try names.poll.write(w, x >> 32 & 0xffff);
                    }
                    try w.writeByte('}');
                } else if (count > list_max) try w.writeAll(", ...");
                try w.writeByte(']');
            },
            .epoll_out => {
                if (r.failed) return d.address(v);
                const count: u64 = @bitCast(r.value);
                try w.writeByte('[');
                for (0..@intCast(@min(count, list_max))) |n| {
                    if (n > 0) try w.writeAll(", ");
                    try d.epollEvent(v +% n * d.epollSize());
                }
                if (count > list_max) try w.writeAll(", ...");
                try w.writeByte(']');
            },
            .clone_rest => try d.cloneRest(c, r),
            .hex_out => try d.address(v),
        }
    }

    fn address(d: Decoder, v: u64) Error!void {
        if (v == 0) try d.out.writeAll("NULL") else try d.out.print("0x{x}", .{v});
    }

    fn number(d: Decoder, v: u64, r: Return) Error!void {
        const x = d.memory.int(v, 4);
        if (r.failed or v == 0 or x == null) return d.address(v);
        try d.out.print("[{d}]", .{@as(i32, @bitCast(@as(u32, @truncate(x.?))))});
    }

    /// Up to the zero, or `max` bytes and "...".
    fn string(d: Decoder, at: u64, max: usize) Error!void {
        if (at == 0) return d.out.writeAll("NULL");
        var b: [path_max + 1]u8 = undefined;
        var n: usize = 0;
        while (n <= max) {
            // Not over the end of a page, behind which there may be nothing.
            const step: usize = @intCast(@min(max + 1 - n, 256, 4096 - (at +% n) % 4096));
            if (!d.memory.read(at +% n, b[n..][0..step])) return d.address(at);
            if (std.mem.findScalar(u8, b[n..][0..step], 0)) |end| {
                return quote(d.out, b[0 .. n + end], false, false);
            }
            n += step;
        }
        try quote(d.out, b[0..max], true, false);
    }

    fn strings(d: Decoder, at: u64) Error!void {
        if (at == 0) return d.out.writeAll("NULL");
        if (d.memory.int(at, 8) == null) return d.address(at);
        try d.out.writeByte('[');
        for (0..list_max + 1) |i| {
            const x = d.memory.int(at +% i * 8, 8) orelse {
                try d.out.print("{s}0x{x}", .{ if (i > 0) ", " else "", at +% i * 8 });
                break;
            };
            if (x == 0) break;
            if (i > 0) try d.out.writeAll(", ");
            if (i == list_max) {
                try d.out.writeAll("...");
                break;
            }
            try d.string(x, d.text_max);
        }
        try d.out.writeByte(']');
    }

    fn buffer(d: Decoder, at: u64, size: u64, all_hex: bool) Error!void {
        if (at == 0) return d.out.writeAll("NULL");
        try d.quoted(at, size, d.text_max, all_hex);
    }

    fn quoted(d: Decoder, at: u64, size: u64, max: usize, all_hex: bool) Error!void {
        var b: [path_max]u8 = undefined;
        const n: usize = @intCast(@min(size, max, b.len));
        if (!d.memory.read(at, b[0..n])) return d.address(at);
        try quote(d.out, b[0..n], n < size, all_hex);
    }

    /// `total` is what the call has filled, over all of them.
    fn vectors(d: Decoder, at: u64, count: u64, total: ?u64) Error!void {
        const w = d.out;
        if (at == 0 or count == 0) return if (at == 0) w.writeAll("NULL") else w.writeAll("[]");
        var left = total orelse std.math.maxInt(u64);
        try w.writeByte('[');
        for (0..@intCast(@min(count, list_max))) |i| {
            if (i > 0) try w.writeAll(", ");
            var b: [16]u8 = undefined;
            if (!d.memory.read(at +% i * 16, &b)) {
                try d.address(at +% i * 16);
                break;
            }
            const base = std.mem.readInt(u64, b[0..8], .little);
            const size = std.mem.readInt(u64, b[8..16], .little);
            try w.writeAll("{iov_base=");
            if (total == 0) try d.address(base) else try d.buffer(base, @min(size, left), false);
            try w.print(", iov_len={d}}}", .{size});
            left -|= size;
        } else if (count > list_max) try w.writeAll(", ...");
        try w.writeByte(']');
    }

    fn message(d: Decoder, at: u64, total: ?u64) Error!void {
        const w = d.out;
        var b: [56]u8 = undefined;
        if (!d.memory.read(at, &b)) return d.address(at);
        const name = std.mem.readInt(u64, b[0..8], .little);
        const name_size = std.mem.readInt(u32, b[8..12], .little);
        const vector = std.mem.readInt(u64, b[16..24], .little);
        const count = std.mem.readInt(u64, b[24..32], .little);
        const control = std.mem.readInt(u64, b[32..40], .little);
        const control_size = std.mem.readInt(u64, b[40..48], .little);
        try w.writeAll("{msg_name=");
        try d.socketAddress(name, name_size);
        try w.print(", msg_namelen={d}, msg_iov=", .{name_size});
        // A result of zero is a message without bytes, and not a failure.
        if (total == 0) try d.address(vector) else try d.vectors(vector, count, total);
        try w.print(", msg_iovlen={d}", .{count});
        if (control_size != 0) {
            try w.writeAll(", msg_control=");
            try d.address(control);
        }
        try w.print(", msg_controllen={d}, msg_flags=", .{control_size});
        try names.msg.write(w, std.mem.readInt(u32, b[48..52], .little));
        try w.writeByte('}');
    }

    fn socketAddress(d: Decoder, at: u64, size: u64) Error!void {
        const w = d.out;
        var b: [128]u8 = @splat(0);
        const n: usize = @intCast(@min(size, b.len));
        if (at == 0 or n < 2 or !d.memory.read(at, b[0..n])) return d.address(at);
        const family = std.mem.readInt(u16, b[0..2], .little);
        try w.writeAll("{sa_family=");
        try names.one(w, names.family, family);
        const port = std.mem.readInt(u16, b[2..4], .big);
        switch (family) {
            1 => if (n > 2) {
                try w.writeAll(", sun_path=");
                // An abstract name starts with a zero, and all of it counts.
                if (b[2] == 0) {
                    try w.writeByte('@');
                    try quote(w, b[3..n], false, false);
                } else try quote(w, std.mem.sliceTo(b[2..n], 0), false, false);
            },
            2 => if (n >= 8) try w.print(", sin_port=htons({d}), sin_addr=inet_addr(\"{d}.{d}.{d}.{d}\")", .{ port, b[4], b[5], b[6], b[7] }),
            10 => if (n >= 24) {
                try w.print(", sin6_port=htons({d}), sin6_flowinfo=htonl({d}), inet_pton(AF_INET6, \"", .{ port, std.mem.readInt(u32, b[4..8], .big) });
                try address6(w, b[8..24]);
                try w.print("\", &sin6_addr), sin6_scope_id={d}", .{std.mem.readInt(u32, b[24..28], .little)});
            },
            16 => if (n >= 12) {
                try w.print(", nl_pid={d}, nl_groups=", .{std.mem.readInt(u32, b[4..8], .little)});
                // strace writes this one with eight digits.
                try w.print("{x:0>8}", .{std.mem.readInt(u32, b[8..12], .little)});
            },
            else => {
                try w.writeAll(", sa_data=");
                try quote(w, b[2..n], false, false);
            },
        }
        try w.writeByte('}');
    }

    fn option(d: Decoder, at: u64, size: u64) Error!void {
        if (size == 4) if (d.memory.int(at, 4)) |x| return d.out.print("[{d}]", .{@as(i32, @bitCast(@as(u32, @truncate(x))))});
        try d.buffer(at, size, false);
    }

    fn signalSet(d: Decoder, at: u64, pointer: bool) Error!void {
        const x = d.memory.int(at, 8);
        if ((pointer and at == 0) or x == null) return d.address(at);
        try writeSet(d.out, x.?);
    }

    fn signalAction(d: Decoder, at: u64) Error!void {
        const w = d.out;
        var b: [32]u8 = undefined;
        if (at == 0 or !d.memory.read(at, &b)) return d.address(at);
        const handler = std.mem.readInt(u64, b[0..8], .little);
        const flags = std.mem.readInt(u64, b[8..16], .little);
        try w.writeAll("{sa_handler=");
        switch (handler) {
            0 => try w.writeAll("SIG_DFL"),
            1 => try w.writeAll("SIG_IGN"),
            else => try d.address(handler),
        }
        try w.writeAll(", sa_mask=");
        try writeSet(w, std.mem.readInt(u64, b[24..32], .little));
        try w.writeAll(", sa_flags=");
        try names.sa.write(w, flags);
        if (flags & 0x04000000 != 0) {
            try w.writeAll(", sa_restorer=");
            try d.address(std.mem.readInt(u64, b[16..24], .little));
        }
        try w.writeByte('}');
    }

    fn limits(d: Decoder, at: u64) Error!void {
        const soft = d.memory.int(at, 8);
        const hard = d.memory.int(at +% 8, 8);
        if (at == 0 or soft == null or hard == null) return d.address(at);
        try d.out.writeAll("{rlim_cur=");
        try limit(d.out, soft.?);
        try d.out.writeAll(", rlim_max=");
        try limit(d.out, hard.?);
        try d.out.writeByte('}');
    }

    fn time(d: Decoder, at: u64, fraction: []const u8) Error!void {
        const s = d.memory.int(at, 8);
        const f = d.memory.int(at +% 8, 8);
        if (at == 0 or s == null or f == null) return d.address(at);
        try d.out.print("{{tv_sec={d}, {s}=", .{ @as(i64, @bitCast(s.?)), fraction });
        // What utimensat takes instead of a time.
        switch (f.?) {
            0x3fffffff => try d.out.writeAll("UTIME_NOW"),
            0x3ffffffe => try d.out.writeAll("UTIME_OMIT"),
            else => try d.out.print("{d}", .{@as(i64, @bitCast(f.?))}),
        }
        try d.out.writeByte('}');
    }

    fn interval(d: Decoder, at: u64) Error!void {
        if (at == 0) return d.address(at);
        try d.out.writeAll("{it_interval=");
        try d.time(at, "tv_usec");
        try d.out.writeAll(", it_value=");
        try d.time(at +% 16, "tv_usec");
        try d.out.writeByte('}');
    }

    fn descriptors(d: Decoder, at: u64, count: u64) Error!void {
        var b: [128]u8 = undefined;
        const n: usize = @intCast(@min(count & 0xffffffff, b.len * 8));
        const size = (n + 63) / 64 * 8;
        if (at == 0 or !d.memory.read(at, b[0..size])) return d.address(at);
        try d.out.writeByte('[');
        var first = true;
        for (0..n) |fd| if (b[fd / 8] >> @intCast(fd % 8) & 1 != 0) {
            try d.out.print("{s}{d}", .{ if (first) "" else " ", fd });
            first = false;
        };
        try d.out.writeByte(']');
    }

    fn epollSize(d: Decoder) u64 {
        return if (d.arch == .x86_64) 12 else 16;
    }

    fn epollEvent(d: Decoder, at: u64) Error!void {
        const events = d.memory.int(at, 4);
        const data = d.memory.int(at +% d.epollSize() -% 8, 8);
        if (at == 0 or events == null or data == null) return d.address(at);
        try d.out.writeAll("{events=");
        try names.epoll.write(d.out, events.?);
        try d.out.print(", data={{u32={d}, u64={d}}}}}", .{ @as(u32, @truncate(data.?)), data.? });
    }

    fn ready(d: Decoder, at: u64, count: u64) Error!void {
        const w = d.out;
        try w.writeAll(" ([");
        var shown: usize = 0;
        for (0..@intCast(@min(count & 0xffffffff, 4096))) |n| {
            const x = d.memory.int(at +% n * 8, 8) orelse break;
            if (x >> 48 == 0) continue;
            if (shown > 0) try w.writeAll(", ");
            shown += 1;
            if (shown > list_max) {
                try w.writeAll("...");
                break;
            }
            try w.print("{{fd={d}, revents=", .{@as(i32, @bitCast(@as(u32, @truncate(x))))});
            try names.poll.write(w, x >> 48);
            try w.writeByte('}');
        }
        try w.writeAll("])");
    }

    fn status(d: Decoder, at: u64) Error!void {
        const arm = d.arch == .aarch64;
        const mode = d.memory.int(at +% @as(u64, if (arm) 16 else 24), 4);
        const device = d.memory.int(at +% @as(u64, if (arm) 32 else 40), 8);
        const size = d.memory.int(at +% 48, 8);
        if (at == 0 or mode == null or device == null or size == null) return d.address(at);
        try d.out.writeAll("{st_mode=");
        try fileMode(d.out, mode.?);
        switch (mode.? & 0o170000) {
            0o020000, 0o060000 => {
                const x = device.?;
                const major = (x >> 8 & 0xfff) | (x >> 32 & ~@as(u64, 0xfff));
                const minor = (x & 0xff) | (x >> 12 & 0xffffff00);
                try d.out.print(", st_rdev=makedev({f}, {f})", .{ hex(major), hex(minor) });
            },
            else => try d.out.print(", st_size={d}", .{size.?}),
        }
        try d.out.writeAll(", ...}");
    }

    fn statx(d: Decoder, at: u64) Error!void {
        var b: [48]u8 = undefined;
        if (at == 0 or !d.memory.read(at, &b)) return d.address(at);
        try d.out.writeAll("{stx_mask=");
        try names.statx_mask.write(d.out, std.mem.readInt(u32, b[0..4], .little));
        try d.out.print(", stx_attributes={f}, stx_mode=", .{hex(std.mem.readInt(u64, b[8..16], .little))});
        try fileMode(d.out, std.mem.readInt(u16, b[28..30], .little));
        try d.out.print(", stx_size={d}, ...}}", .{std.mem.readInt(u64, b[40..48], .little)});
    }

    fn cloneRest(d: Decoder, c: *const Call, r: Return) Error!void {
        const w = d.out;
        const flags = c.args[0];
        if (flags & 0x1381000 == 0) return;
        try w.writeAll(", ");
        // The last two are the other way round on AArch64.
        const tls = c.args[if (d.arch == .x86_64) 4 else 3];
        const child = c.args[if (d.arch == .x86_64) 3 else 4];
        var first = true;
        if (flags & 0x101000 != 0) {
            try w.writeAll("parent_tid=");
            try d.number(c.args[2], r);
            first = false;
        }
        if (flags & 0x80000 != 0) {
            if (!first) try w.writeAll(", ");
            try w.writeAll("tls=");
            try d.address(tls);
            first = false;
        }
        if (flags & 0x1200000 != 0) {
            if (!first) try w.writeAll(", ");
            try w.writeAll("child_tidptr=");
            try d.address(child);
        }
    }

    fn clone3(d: Decoder, at: u64, size: u64) Error!void {
        const w = d.out;
        var b: [64]u8 = undefined;
        if (size < b.len or !d.memory.read(at, &b)) return d.address(at);
        const field = struct {
            fn get(x: *const [64]u8, n: usize) u64 {
                return std.mem.readInt(u64, x[n..][0..8], .little);
            }
        }.get;
        const flags = field(&b, 0);
        try w.writeAll("{flags=");
        try cloneFlags(w, flags, 0);
        for ([_]struct { u64, usize, []const u8 }{ .{ 0x1000, 8, "pidfd" }, .{ 0x1200000, 16, "child_tid" }, .{ 0x100000, 24, "parent_tid" } }) |f| {
            if (flags & f[0] == 0) continue;
            try w.print(", {s}=", .{f[2]});
            try d.address(field(&b, f[1]));
        }
        try w.writeAll(", exit_signal=");
        if (field(&b, 32) == 0) try w.writeByte('0') else try names.signal(w, field(&b, 32));
        try w.writeAll(", stack=");
        try d.address(field(&b, 40));
        try w.print(", stack_size={f}", .{hex(field(&b, 48))});
        if (flags & 0x80000 != 0) {
            try w.writeAll(", tls=");
            try d.address(field(&b, 56));
        }
        try w.writeByte('}');
    }

    fn futex(d: Decoder, c: *const Call) Error!void {
        const w = d.out;
        try d.address(c.args[0]);
        try w.writeAll(", ");
        const op = c.args[1] & 0x7f;
        try names.one(w, names.futex_op, op);
        if (c.args[1] & 0x80 != 0) try w.writeAll("_PRIVATE");
        if (c.args[1] & 0x100 != 0) try w.writeAll("|FUTEX_CLOCK_REALTIME");
        // FUTEX_UNLOCK_PI and FUTEX_TRYLOCK_PI take nothing else.
        if (op == 7 or op == 8) return;
        const value: u32 = @truncate(c.args[2]);
        if (op != 6 and op != 13) try w.print(", {d}", .{value});
        switch (op) {
            0, 6, 9, 11, 13 => {
                try w.writeAll(", ");
                try d.time(c.args[3], "tv_nsec");
            },
            3, 4, 5, 12 => try w.print(", {d}", .{@as(u32, @truncate(c.args[3]))}),
            else => {},
        }
        switch (op) {
            3, 4, 5, 11, 12 => {
                try w.writeAll(", ");
                try d.address(c.args[4]);
            },
            else => {},
        }
        const last: u32 = @truncate(c.args[5]);
        switch (op) {
            4, 12 => try w.print(", {d}", .{last}),
            5 => try w.print(", 0x{x}", .{last}),
            9, 10 => if (last == 0xffffffff) try w.writeAll(", FUTEX_BITSET_MATCH_ANY") else try w.print(", 0x{x}", .{last}),
            else => {},
        }
    }

    fn fcntl(d: Decoder, c: *const Call) Error!void {
        const w = d.out;
        const v = c.args[2];
        const op = c.args[1] & 0xffffffff;
        try names.one(w, names.fcntl, op);
        switch (op) {
            // F_GETFD, F_GETFL, F_GETOWN, F_GETSIG, F_GETLEASE, F_GETPIPE_SZ, F_GET_SEALS
            1, 3, 9, 11, 1025, 1032, 1034 => return,
            else => try w.writeAll(", "),
        }
        switch (op) {
            2 => try names.fd_flags.write(w, v),
            4 => try names.open(d.arch).write(w, v),
            10 => try names.signal(w, v),
            0, 8, 1030, 1031 => try w.print("{d}", .{@as(i32, @bitCast(@as(u32, @truncate(v))))}),
            6, 7, 37, 38 => {
                var b: [32]u8 = undefined;
                if (!d.memory.read(v, &b)) return d.address(v);
                try w.writeAll("{l_type=");
                try names.one(w, &.{ .{ 0, "F_RDLCK" }, .{ 1, "F_WRLCK" }, .{ 2, "F_UNLCK" } }, std.mem.readInt(u16, b[0..2], .little));
                try w.writeAll(", l_whence=");
                try names.one(w, names.whence, std.mem.readInt(u16, b[2..4], .little));
                try w.print(", l_start={d}, l_len={d}}}", .{ std.mem.readInt(i64, b[8..16], .little), std.mem.readInt(i64, b[16..24], .little) });
            },
            else => try d.address(v),
        }
    }
};

fn octal(w: *Io.Writer, v: u64) Error!void {
    if (v == 0) try w.writeByte('0') else try w.print("0{o:0>2}", .{v});
}

fn limit(w: *Io.Writer, v: u64) Error!void {
    if (v == std.math.maxInt(u64)) return w.writeAll("RLIM64_INFINITY");
    if (v > 1024 and v % 1024 == 0) return w.print("{d}*1024", .{v / 1024});
    try w.print("{d}", .{v});
}

fn cloneFlags(w: *Io.Writer, flags: u64, signal: u64) Error!void {
    const set: names.Set = .{ .flags = names.clone };
    if (flags != 0 or signal == 0) try set.write(w, flags);
    if (signal == 0) return;
    if (flags != 0) try w.writeByte('|');
    try names.signal(w, signal);
}

fn fileMode(w: *Io.Writer, mode: u64) Error!void {
    try names.one(w, &.{ .{ 0o140000, "S_IFSOCK" }, .{ 0o120000, "S_IFLNK" }, .{ 0o100000, "S_IFREG" }, .{ 0o060000, "S_IFBLK" }, .{ 0o040000, "S_IFDIR" }, .{ 0o020000, "S_IFCHR" }, .{ 0o010000, "S_IFIFO" } }, mode & 0o170000);
    for ([_]names.Name{ .{ 0o4000, "S_ISUID" }, .{ 0o2000, "S_ISGID" }, .{ 0o1000, "S_ISVTX" } }) |x| if (mode & x[0] != 0) try w.print("|{s}", .{x[1]});
    try w.writeByte('|');
    try octal(w, mode & 0o777);
}

/// The names without "SIG"; when most are in it, the others after a "~".
fn writeSet(w: *Io.Writer, set: u64) Error!void {
    const most = @popCount(set) >= 64 * 2 / 3;
    const x = if (most) ~set else set;
    try w.writeAll(if (most) "~[" else "[");
    var first = true;
    for (0..64) |i| if (x >> @intCast(i) & 1 != 0) {
        if (!first) try w.writeByte(' ');
        first = false;
        var b: [16]u8 = undefined;
        var name: Io.Writer = .fixed(&b);
        names.signal(&name, i + 1) catch {};
        try w.writeAll(name.buffered()[3..]);
    };
    try w.writeByte(']');
}

pub fn waitStatus(w: *Io.Writer, s: u32) Error!void {
    const signal = s & 0x7f;
    if (signal == 0) return w.print("{{WIFEXITED(s) && WEXITSTATUS(s) == {d}}}", .{s >> 8 & 0xff});
    if (s == 0xffff) return w.writeAll("{WIFCONTINUED(s)}");
    try w.writeAll(if (signal == 0x7f) "{WIFSTOPPED(s) && WSTOPSIG(s) == " else "{WIFSIGNALED(s) && WTERMSIG(s) == ");
    try names.signal(w, if (signal == 0x7f) s >> 8 & 0xff else signal);
    if (signal != 0x7f and s & 0x80 != 0) try w.writeAll(" && WCOREDUMP(s)");
    try w.writeByte('}');
}

/// A siginfo_t.
pub fn signalInfo(w: *Io.Writer, b: *const [128]u8) Error!void {
    const signal = std.mem.readInt(u32, b[0..4], .little);
    const code = std.mem.readInt(i32, b[8..12], .little);
    try w.writeAll("{si_signo=");
    try names.signal(w, signal);
    try w.writeAll(", si_code=");
    const generic: []const struct { i32, []const u8 } = &.{ .{ 0, "SI_USER" }, .{ 0x80, "SI_KERNEL" }, .{ -1, "SI_QUEUE" }, .{ -2, "SI_TIMER" }, .{ -3, "SI_MESGQ" }, .{ -4, "SI_ASYNCIO" }, .{ -5, "SI_SIGIO" }, .{ -6, "SI_TKILL" } };
    const own: []const []const u8 = switch (signal) {
        4 => &.{ "ILL_ILLOPC", "ILL_ILLOPN", "ILL_ILLADR", "ILL_ILLTRP", "ILL_PRVOPC", "ILL_PRVREG", "ILL_COPROC", "ILL_BADSTK" },
        5 => &.{ "TRAP_BRKPT", "TRAP_TRACE", "TRAP_BRANCH", "TRAP_HWBKPT", "TRAP_UNK", "TRAP_PERF" },
        7 => &.{ "BUS_ADRALN", "BUS_ADRERR", "BUS_OBJERR", "BUS_MCEERR_AR", "BUS_MCEERR_AO" },
        8 => &.{ "FPE_INTDIV", "FPE_INTOVF", "FPE_FLTDIV", "FPE_FLTOVF", "FPE_FLTUND", "FPE_FLTRES", "FPE_FLTINV", "FPE_FLTSUB" },
        11 => &.{ "SEGV_MAPERR", "SEGV_ACCERR", "SEGV_BNDERR", "SEGV_PKUERR", "SEGV_ACCADI", "SEGV_ADIDERR", "SEGV_ADIPERR", "SEGV_MTEAERR", "SEGV_MTESERR", "SEGV_CPERR" },
        17 => &.{ "CLD_EXITED", "CLD_KILLED", "CLD_DUMPED", "CLD_TRAPPED", "CLD_STOPPED", "CLD_CONTINUED" },
        31 => &.{ "SYS_SECCOMP", "SYS_USER_DISPATCH" },
        else => &.{},
    };
    for (generic) |g| {
        if (g[0] != code) continue;
        try w.writeAll(g[1]);
        break;
    } else if (code > 0 and code <= own.len) try w.writeAll(own[@intCast(code - 1)]) else try w.print("{d}", .{code});
    const pid = std.mem.readInt(i32, b[16..20], .little);
    const uid = std.mem.readInt(u32, b[20..24], .little);
    if (signal == 17 and code > 0) {
        const value = std.mem.readInt(u32, b[24..28], .little);
        try w.print(", si_pid={d}, si_uid={d}, si_status=", .{ pid, uid });
        if (code == 1) try w.print("{d}", .{value}) else try names.signal(w, value);
        try w.writeAll(", si_utime=");
        try ticks(w, std.mem.readInt(u64, b[32..40], .little));
        try w.writeAll(", si_stime=");
        try ticks(w, std.mem.readInt(u64, b[40..48], .little));
    } else if (own.len != 0 and code > 0 and code < 0x80 and signal != 31) {
        const at = std.mem.readInt(u64, b[16..24], .little);
        try w.writeAll(", si_addr=");
        if (at == 0) try w.writeAll("NULL") else try w.print("0x{x}", .{at});
    } else if (code == -2) {
        try w.print(", si_timerid={f}, si_overrun={d}", .{ hex(@as(u32, @bitCast(pid))), uid });
    } else if (code == 0 or code == -1 or code == -6) {
        try w.print(", si_pid={d}, si_uid={d}", .{ pid, uid });
        if (code == -1) {
            const value = std.mem.readInt(u64, b[24..32], .little);
            try w.print(", si_int={d}, si_ptr={f}", .{ @as(i32, @bitCast(@as(u32, @truncate(value)))), hex(value) });
        }
    }
    try w.writeByte('}');
}

/// The kernel gives program times in hundredths of a second.
fn ticks(w: *Io.Writer, v: u64) Error!void {
    try w.print("{d}", .{v});
    if (v != 0) try w.print(" /* {d}.{d:0>2} s */", .{ v / 100, v % 100 });
}

fn quote(w: *Io.Writer, s: []const u8, more: bool, all_hex: bool) Error!void {
    try w.writeByte('"');
    for (s, 0..) |c, i| {
        if (all_hex) {
            try w.print("\\x{x:0>2}", .{c});
            continue;
        }
        switch (c) {
            '"', '\\' => try w.writeAll(&.{ '\\', c }),
            '\t' => try w.writeAll("\\t"),
            '\n' => try w.writeAll("\\n"),
            0x0b => try w.writeAll("\\v"),
            0x0c => try w.writeAll("\\f"),
            '\r' => try w.writeAll("\\r"),
            else => if (c >= 0x20 and c < 0x7f) {
                try w.writeByte(c);
            } else if (i + 1 < s.len and s[i + 1] >= '0' and s[i + 1] <= '9') {
                try w.print("\\{o:0>3}", .{c});
            } else try w.print("\\{o}", .{c}),
        }
    }
    try w.writeByte('"');
    if (more) try w.writeAll("...");
}

/// Colons for the longest run of zeros, as in RFC 5952.
fn address6(w: *Io.Writer, b: *const [16]u8) Error!void {
    var words: [8]u16 = undefined;
    for (&words, 0..) |*x, i| x.* = std.mem.readInt(u16, b[i * 2 ..][0..2], .big);
    if (std.mem.allEqual(u8, b[0..10], 0) and words[5] == 0xffff) return w.print("::ffff:{d}.{d}.{d}.{d}", .{ b[12], b[13], b[14], b[15] });
    var best: usize = 0;
    var best_n: usize = 1;
    for (0..8) |i| {
        var n: usize = 0;
        while (i + n < 8 and words[i + n] == 0) n += 1;
        if (n > best_n) {
            best = i;
            best_n = n;
        }
    }
    var i: usize = 0;
    while (i < 8) {
        if (best_n > 1 and i == best) {
            try w.writeAll("::");
            i += best_n;
            continue;
        }
        if (i > 0 and !(best_n > 1 and i == best + best_n)) try w.writeByte(':');
        try w.print("{x}", .{words[i]});
        i += 1;
    }
}
