//! `zig-db-selftest`: no arguments. Runs a bounded slice of the fuzz/consistency suite on
//! the real file interface, then a reopen check, prints progress and SELFTEST PASS or
//! SELFTEST FAIL, deletes its file and exits 0 on pass. Built for Linux (and Zigix) with
//! no libc; the only syscalls it makes are openat, pread64, pwrite64, fsync, ftruncate,
//! lseek, close, unlinkat, mmap (memory, never unmapped), clock_gettime, write and
//! exit_group.

const std = @import("std");
const builtin = @import("builtin");
const zdb = @import("root.zig");
const clock = @import("clock.zig");
const fuzz = @import("fuzz.zig");
const fuzz_db = @import("fuzz_db.zig");

const raw_linux = builtin.os.tag == .linux and !builtin.link_libc;

pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };

pub const panic = std.debug.FullPanic(panicExit);

fn panicExit(msg: []const u8, _: ?usize) noreturn {
    write("SELFTEST FAIL: panic: ");
    write(msg);
    write("\n");
    exit(1);
}

fn write(s: []const u8) void {
    var rest = s;
    while (rest.len > 0) {
        if (raw_linux) {
            const rc = std.os.linux.write(1, rest.ptr, rest.len);
            if (std.os.linux.errno(rc) != .SUCCESS or rc == 0) return;
            rest = rest[rc..];
        } else {
            const rc = std.c.write(1, rest.ptr, rest.len);
            if (rc <= 0) return;
            rest = rest[@intCast(rc)..];
        }
    }
}

fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    write(std.fmt.bufPrint(&buf, fmt, args) catch "(line too long)\n");
}

fn exit(code: u8) noreturn {
    if (raw_linux) std.os.linux.exit_group(code);
    std.c.exit(code);
}

/// Size-class allocator over anonymous mmap: memory is recycled, never returned to the
/// kernel, so the self-test needs no munmap.
const RegionAllocator = struct {
    const min_shift = 4;
    const max_shift = 26; // 64 MiB blocks
    const chunk = 8 << 20;
    free_lists: [max_shift + 1]?*FreeNode = @splat(null),
    cur: [*]u8 = undefined,
    left: usize = 0,

    const FreeNode = struct { next: ?*FreeNode };

    fn classOf(len: usize, alignment: std.mem.Alignment) ?u6 {
        const need = @max(len, alignment.toByteUnits(), @as(usize, 1) << min_shift);
        const shift = std.math.log2_int_ceil(usize, need);
        if (shift > max_shift) return null;
        return @intCast(shift);
    }

    fn mapBytes(len: usize) ?[*]u8 {
        if (raw_linux) {
            const linux = std.os.linux;
            const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
            if (linux.errno(rc) != .SUCCESS) return null;
            return @ptrFromInt(rc);
        }
        const p = std.c.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (p == std.c.MAP_FAILED) return null;
        return @ptrCast(p);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const self: *RegionAllocator = @ptrCast(@alignCast(ctx));
        const shift = classOf(len, alignment) orelse return null;
        if (self.free_lists[shift]) |node| {
            self.free_lists[shift] = node.next;
            return @ptrCast(node);
        }
        const size = @as(usize, 1) << shift;
        if (size >= chunk) return mapBytes(size);
        // Blocks are size-aligned within a chunk because chunks are page aligned and
        // carved in descending size order only by alignment-padding.
        const pad = (size - (@intFromPtr(self.cur) & (size - 1))) & (size - 1);
        if (self.left < pad + size) {
            self.cur = mapBytes(chunk) orelse return null;
            self.left = chunk;
            return self.carve(size, 0);
        }
        return self.carve(size, pad);
    }

    fn carve(self: *RegionAllocator, size: usize, pad: usize) [*]u8 {
        const p = self.cur + pad;
        self.cur = p + size;
        self.left -= pad + size;
        return p;
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, _: usize) bool {
        const a = classOf(memory.len, alignment) orelse return false;
        const b = classOf(new_len, alignment) orelse return false;
        return a == b;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ra)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        const self: *RegionAllocator = @ptrCast(@alignCast(ctx));
        const shift = classOf(memory.len, alignment) orelse return;
        const node: *FreeNode = @ptrCast(@alignCast(memory.ptr));
        node.next = self.free_lists[shift];
        self.free_lists[shift] = node;
    }

    fn allocator(self: *RegionAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
};

var region: RegionAllocator = .{};
var start_ns: u64 = 0;
var last_ns: u64 = 0;
var seed_now: u64 = 0;

fn progress(_: ?*anyopaque, s: *const fuzz.Stats) void {
    const now = clock.nowNs();
    if (now - last_ns < 2 * std.time.ns_per_s) return;
    last_ns = now;
    print("  [{d}s] seed {d}: {d} ops, {d} commits, {d} reopens\n", .{ (now - start_ns) / std.time.ns_per_s, seed_now, s.ops, s.commits, s.reopens });
}

const budget_ns = 14 * std.time.ns_per_s;

pub fn main() u8 {
    start_ns = clock.nowNs();
    last_ns = start_ns;
    const a = region.allocator();
    print("zig-db-selftest: {s}-{s}, {s}\n", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag), zdb.crc32c.implName() });

    var path: []const u8 = "zig-db-selftest.db";
    zdb.unlink(path) catch {};
    var fs = zdb.FileStorage.open(path, .full) catch blk: {
        path = "/tmp/zig-db-selftest.db";
        zdb.unlink(path) catch {};
        break :blk zdb.FileStorage.open(path, .full) catch {
            write("SELFTEST FAIL: cannot create a database file in . or /tmp\n");
            return 1;
        };
    };
    print("file: {s}\n", .{path});
    const ok = run(a, &fs);
    fs.close();
    zdb.unlink(path) catch {
        print("SELFTEST FAIL: could not delete {s}\n", .{path});
        return 1;
    };
    const secs = (clock.nowNs() - start_ns) / std.time.ns_per_ms;
    if (!ok) {
        print("SELFTEST FAIL ({d} ms)\n", .{secs});
        return 1;
    }
    print("SELFTEST PASS ({d} ms)\n", .{secs});
    return 0;
}

fn run(a: std.mem.Allocator, fs: *zdb.FileStorage) bool {
    // 1. Randomised operations against the oracle on the real file, with clean reopens.
    var total: fuzz.Stats = .{};
    var seed: u64 = 1;
    while (seed <= 6 and clock.nowNs() - start_ns < budget_ns / 2) : (seed += 1) {
        seed_now = seed;
        // Each seed starts from an empty file.
        fs.storage().truncate(0) catch {
            write("SELFTEST FAIL: ftruncate\n");
            return false;
        };
        var f = fuzz_db.DbFuzzer.initFile(a, .{ .seed = seed, .ops = 3000, .reopen_permille = 20 }, fs.storage());
        defer f.deinit();
        f.progress = progress;
        f.run() catch |e| {
            print("SELFTEST FAIL: fuzz {t}: {s}\n", .{ e, f.failureMessage() });
            return false;
        };
        total.add(f.stats);
        print("  seed {d}: {d} ops, {d} commits, {d} reopens, {d} reader checks: ok\n", .{ seed, f.stats.ops, f.stats.commits, f.stats.reopens, f.stats.reader_checks });
    }
    print("fuzz: {d} ops, {d} commits, {d} reopens on the real file: ok\n", .{ total.ops, total.commits, total.reopens });

    // 2. Reopen check: known contents, closed, reopened read-only, compared.
    fs.storage().truncate(0) catch return false;
    reopenCheck(a, fs) catch |e| {
        print("SELFTEST FAIL: reopen check: {t}\n", .{e});
        return false;
    };
    write("reopen: 2000 keys and a 100 KiB value intact after close and reopen: ok\n");
    return true;
}

fn reopenCheck(a: std.mem.Allocator, fs: *zdb.FileStorage) !void {
    var kb: [16]u8 = undefined;
    const big = try a.alloc(u8, 100 * 1024);
    defer a.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    {
        const db = try zdb.Db.open(a, fs.storage(), .{});
        defer db.close();
        var w = try db.beginWrite();
        var i: u32 = 0;
        while (i < 2000) : (i += 1) try w.put(try std.fmt.bufPrint(&kb, "key{d:0>6}", .{i}), std.mem.asBytes(&i));
        try w.put("big", big);
        try w.commit();
        var w2 = try db.beginWrite();
        i = 0;
        while (i < 2000) : (i += 2) _ = try w2.delete(try std.fmt.bufPrint(&kb, "key{d:0>6}", .{i}));
        try w2.commit();
    }
    const db = try zdb.Db.open(a, fs.storage(), .{ .read_only = true });
    defer db.close();
    var r = try db.beginRead();
    defer r.end();
    var c = r.cursor();
    defer c.deinit();
    var e = try c.seek("key");
    var n: u32 = 1;
    while (e) |kv| : (e = try c.next()) {
        if (!std.mem.startsWith(u8, kv.key, "key")) break;
        const want = try std.fmt.bufPrint(&kb, "key{d:0>6}", .{n});
        if (!std.mem.eql(u8, kv.key, want) or !std.mem.eql(u8, kv.value, std.mem.asBytes(&n))) return error.WrongData;
        n += 2;
    }
    if (n != 2001) return error.WrongCount;
    const got = (try r.get("big")) orelse return error.Missing;
    if (!std.mem.eql(u8, got, big)) return error.WrongData;
}
