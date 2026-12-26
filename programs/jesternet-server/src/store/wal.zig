// Write-Ahead Log — durable + batched append paths.
//
// NOT a literal lift from zig_ai_server/src/store/wal.zig. That impl
// reads the whole file, appends one entry, writes the whole file
// back — O(N) per write, a known scale ceiling. jesternet writes WAL
// on every ref update + every event during pushes; the AI server's
// pattern would die under load. This impl keeps a long-lived
// append-cursor + positional writes + the durability discipline the
// principal architect spelled out.
//
// On-disk format:
//
//   [4 bytes BE: magic "WAL1"]                   ┐ file header (once)
//   [4 bytes LE: version = 1]                    ┘
//   [1 byte: op_code]    ┐
//   [4 bytes LE: paylen] │ entry header (per entry)
//   [4 bytes LE: crc32]  │
//   [paylen bytes: payload]                      ┘
//   ... (repeat)
//
// Each in-memory entry sequence number (`seq`) is the count of
// successfully-appended entries since file inception. It is the
// value the events log writes into EventRow.seq, which becomes the
// SSE `id:` field. The durable-replay canary's `Last-Event-ID`
// reconnect path is satisfied by this — on reconnect with id=N,
// replay() walks from the start and emits entries with seq > N.
//
// Durability discipline (principal architect's #62 note):
//
//   appendDurable(io, op, payload):
//     hold mutex → write entry → fsync(file) → release mutex → return seq.
//     The fsync happens BEFORE the seq is returned, so any caller
//     that subsequently sends 200 OK (e.g. git-receive-pack handler)
//     can trust that the entry survives a crash. Skipping the fsync
//     here would mean a crash between "200 OK" and OS flush could
//     lose an acknowledged push — the ref-update WAL entry isn't on
//     disk, but the client has already deleted its local branch.
//
//   appendBatched(io, op, payload):
//     hold mutex → write entry → release mutex → return seq.
//     No fsync. The OS may buffer; the background sync thread runs
//     fsync periodically. On crash we lose ≤(periodic_interval +
//     OS write-back delay) of batched writes. Caller accepts that
//     for non-durability-critical ops (token_audit, last_used_at,
//     loc updates, event_seen flips).

const std = @import("std");
const types = @import("types.zig");

const Io = std.Io;
const WAL_MAGIC = [4]u8{ 'W', 'A', 'L', '1' };
const WAL_VERSION: u32 = 1;
const HEADER_LEN: u64 = 8; // magic + version
const ENTRY_HEADER = 9;

/// Of one entry. Rows take about 1 KiB at most.
pub const MAX_PAYLOAD = 64 << 10;

pub const Callback = *const fn (ctx: ?*anyopaque, seq: u64, op: types.WalOp, payload: []const u8) anyerror!void;

/// The payload length that an entry's header gives, if it can be one.
fn payloadLen(header: *const [ENTRY_HEADER]u8) ?u32 {
    const len = std.mem.readInt(u32, header[1..5], .little);
    // A file that grew without its data is all zeros, and zeros have the checksum of nothing.
    return if (len == 0 or len > MAX_PAYLOAD) null else len;
}

/// Whether a durable entry starts anywhere in `bytes`.
fn hasDurable(bytes: []const u8) bool {
    for (0..bytes.len -| ENTRY_HEADER) |i| {
        const op = std.enums.fromInt(types.WalOp, bytes[i]) orelse continue;
        if (!op.isDurable()) continue;
        const len = payloadLen(bytes[i..][0..ENTRY_HEADER]) orelse continue;
        const rest = bytes[i + ENTRY_HEADER ..];
        if (len > rest.len) continue;
        if (std.hash.Crc32.hash(rest[0..len]) == std.mem.readInt(u32, bytes[i + 5 ..][0..4], .little)) return true;
    }
    return false;
}

pub const WalWriter = struct {
    allocator: std.mem.Allocator,
    file: Io.File,
    path: []const u8,

    /// Position of next write (== current file size).
    cursor: u64,
    /// Monotonic entry counter. Incremented after each successful
    /// append; returned to callers. Survives restart via replay() at
    /// boot (replay sets next_seq to the highest seen seq + 1).
    next_seq: u64,

    /// Serializes cursor-and-write. Two threads doing positional
    /// writes at the same cursor would interleave bytes. A parking
    /// mutex (`std.Io.Mutex`), NOT a spin loop: `appendInternal` holds
    /// this lock across `file.sync(io)` on the durable path, so a busy
    /// spin would burn a full core per contending thread for the whole
    /// fsync. `appendInternal` already has the request's `io`, so it
    /// parks/wakes through that.
    mutex: Io.Mutex = .init,

    /// What is on disk is not known any more, so nothing is added to it.
    broken: bool = false,

    /// Open or create the WAL file at `path`. If the file exists it's
    /// opened in append-without-truncate mode; if it's new, the header
    /// is written. Caller must invoke `replay()` after open to rebuild
    /// the seq counter; see `Store.recover()`.
    pub fn open(allocator: std.mem.Allocator, io: Io, path: []const u8) !WalWriter {
        const dir = Io.Dir.cwd();
        // Two servers on one file would write over each other's entries.
        const file = dir.createFile(io, path, .{ .truncate = false, .read = true, .lock = .exclusive, .lock_nonblocking = true }) catch |err| return switch (err) {
            error.WouldBlock => error.WalInUse,
            else => err,
        };
        errdefer file.close(io);

        const existing_len = try file.length(io);
        var cursor: u64 = existing_len;

        if (existing_len == 0) {
            // Fresh file — write the magic + version header.
            var header: [HEADER_LEN]u8 = undefined;
            @memcpy(header[0..4], &WAL_MAGIC);
            std.mem.writeInt(u32, header[4..8], WAL_VERSION, .little);
            try file.writePositionalAll(io, &header, 0);
            try file.sync(io); // header is durability-critical
            cursor = HEADER_LEN;
        } else if (existing_len < HEADER_LEN) {
            return error.WalCorrupt;
        } else {
            // Verify magic. A short read would leave `hdr_buf` partly
            // undefined and the magic compare could pass on stack
            // garbage — treat anything less than a full header as
            // corruption rather than trusting the leftover bytes.
            var hdr_buf: [HEADER_LEN]u8 = undefined;
            const got = try file.readPositionalAll(io, &hdr_buf, 0);
            if (got < HEADER_LEN) return error.WalCorrupt;
            if (!std.mem.eql(u8, hdr_buf[0..4], &WAL_MAGIC)) return error.WalCorrupt;
            if (std.mem.readInt(u32, hdr_buf[4..8], .little) != WAL_VERSION) return error.WalVersion;
        }

        return .{
            .allocator = allocator,
            .file = file,
            .path = path,
            .cursor = cursor,
            .next_seq = 1, // updated by replay()
        };
    }

    pub fn close(self: *WalWriter, io: Io) void {
        const files: [1]Io.File = .{self.file};
        io.vtable.fileClose(io.userdata, &files);
    }

    /// Sync the file. The background flush thread calls this; callers
    /// can also call directly during graceful shutdown.
    pub fn sync(self: *WalWriter, io: Io) !void {
        try self.file.sync(io);
    }

    /// Durable append. Writes entry, fsyncs, returns seq. CRITICAL
    /// for ref updates and commit.pushed events — see the durability
    /// discipline note at the top of this file.
    pub fn appendDurable(
        self: *WalWriter,
        io: Io,
        op: types.WalOp,
        payload: []const u8,
    ) !u64 {
        std.debug.assert(op.isDurable()); // catch caller-side classification mistakes early
        return self.appendInternal(io, op, payload, true);
    }

    /// Batched append. Writes entry, returns seq. No fsync. The
    /// background sync thread (or a manual sync() call) flushes
    /// eventually. Caller accepts a small loss window on crash.
    pub fn appendBatched(
        self: *WalWriter,
        io: Io,
        op: types.WalOp,
        payload: []const u8,
    ) !u64 {
        std.debug.assert(!op.isDurable());
        return self.appendInternal(io, op, payload, false);
    }

    fn appendInternal(
        self: *WalWriter,
        io: Io,
        op: types.WalOp,
        payload: []const u8,
        do_sync: bool,
    ) !u64 {
        if (payload.len == 0 or payload.len > MAX_PAYLOAD) return error.PayloadTooLarge;

        var header: [ENTRY_HEADER]u8 = undefined;
        header[0] = @intFromEnum(op);
        std.mem.writeInt(u32, header[1..5], @intCast(payload.len), .little);
        const crc = std.hash.Crc32.hash(payload);
        std.mem.writeInt(u32, header[5..9], crc, .little);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        if (self.broken) return error.WalBroken;
        const start = self.cursor;
        // Part of an entry must not stay behind a shorter one that is written over it.
        errdefer self.file.setLength(io, start) catch {
            self.broken = true;
        };

        // Two-part write: header first, then payload. We write the
        // header at `start` and the payload at `start + 9`. A torn
        // write between these is detectable on replay via the CRC32
        // (payload won't match the recorded checksum).
        try self.file.writePositionalAll(io, &header, start);
        if (payload.len > 0) {
            try self.file.writePositionalAll(io, payload, start + header.len);
        }

        if (do_sync) self.file.sync(io) catch |err| {
            // A second try can succeed without the data ever having been written.
            self.broken = true;
            return err;
        };

        self.cursor = start + header.len + payload.len;
        const seq = self.next_seq;
        self.next_seq += 1;
        return seq;
    }

    /// Replay entries from the start of the file, calling `callback` for each in seq order. Used
    /// at boot, once, to rebuild in-memory state. Sets `next_seq` to last_seen_seq + 1.
    ///
    /// What a crash left of an unfinished entry is cut off. Damage before a durable entry is
    /// `error.WalCorrupt`: to go on without that entry could bring back a revoked token.
    pub fn replay(self: *WalWriter, io: Io, ctx: ?*anyopaque, callback: Callback) !u64 {
        const total = try self.file.length(io);
        const end = try self.walk(io, total, ctx, callback);
        if (end.pos < total) {
            const rest = try self.allocator.alloc(u8, std.math.cast(usize, total - end.pos) orelse return error.WalCorrupt);
            defer self.allocator.free(rest);
            if (try self.file.readPositionalAll(io, rest, end.pos) != rest.len) return error.WalCorrupt;
            if (hasDurable(rest)) return error.WalCorrupt;
            try self.file.setLength(io, end.pos);
            try self.file.sync(io);
        }
        self.next_seq = end.seq + 1;
        self.cursor = end.pos;
        return end.seq;
    }

    /// The entries so far, for a caller that lets nobody append meanwhile.
    pub fn read(self: *const WalWriter, io: Io, ctx: ?*anyopaque, callback: Callback) !void {
        const end = try self.walk(io, self.cursor, ctx, callback);
        if (end.pos != self.cursor) return error.WalCorrupt;
    }

    fn walk(self: *const WalWriter, io: Io, total: u64, ctx: ?*anyopaque, callback: Callback) !struct { pos: u64, seq: u64 } {
        const buf = try self.allocator.alloc(u8, MAX_PAYLOAD);
        defer self.allocator.free(buf);
        var pos: u64 = HEADER_LEN;
        var seq: u64 = 0;
        while (pos + ENTRY_HEADER <= total) {
            var header: [ENTRY_HEADER]u8 = undefined;
            if (try self.file.readPositionalAll(io, &header, pos) != header.len) return error.WalCorrupt;
            const len = payloadLen(&header) orelse break;
            if (pos + ENTRY_HEADER + len > total) break;
            const payload = buf[0..len];
            if (try self.file.readPositionalAll(io, payload, pos + ENTRY_HEADER) != len) return error.WalCorrupt;
            if (std.hash.Crc32.hash(payload) != std.mem.readInt(u32, header[5..9], .little)) break;

            // Whole, but from a version that knows more.
            const op = std.enums.fromInt(types.WalOp, header[0]) orelse return error.WalVersion;
            seq += 1;
            try callback(ctx, seq, op, payload);
            pos += ENTRY_HEADER + len;
        }
        return .{ .pos = pos, .seq = seq };
    }

    pub fn sizeBytes(self: *const WalWriter) u64 {
        return self.cursor;
    }
};

// ── Tests ──

const testing = std.testing;

fn collectAll(ctx: ?*anyopaque, seq: u64, op: types.WalOp, payload: []const u8) anyerror!void {
    const list: *std.ArrayListUnmanaged(struct {
        seq: u64,
        op: types.WalOp,
        payload: []u8,
    }) = @alignCast(@ptrCast(ctx orelse return));
    const dup = testing.allocator.dupe(u8, payload) catch return;
    list.append(testing.allocator, .{ .seq = seq, .op = op, .payload = dup }) catch {};
}

test "open creates file with header, sizeBytes reflects it" {
    var io_threaded: Io.Threaded = .init(testing.allocator, .{});
    const io = io_threaded.io();

    const path = "test-wal-fresh.log";
    Io.Dir.cwd().deleteFile(io, path) catch {};
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);
    try testing.expectEqual(@as(u64, HEADER_LEN), wal.sizeBytes());
}

test "appendDurable + replay round-trip" {
    var io_threaded: Io.Threaded = .init(testing.allocator, .{});
    const io = io_threaded.io();

    const path = "test-wal-durable.log";
    Io.Dir.cwd().deleteFile(io, path) catch {};
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    {
        var wal = try WalWriter.open(testing.allocator, io, path);
        defer wal.close(io);

        const seq1 = try wal.appendDurable(io, .ref_update, "ref-payload-1");
        const seq2 = try wal.appendDurable(io, .event_insert, "event-payload-2");
        try testing.expectEqual(@as(u64, 1), seq1);
        try testing.expectEqual(@as(u64, 2), seq2);
    }

    // Reopen and replay.
    {
        var wal = try WalWriter.open(testing.allocator, io, path);
        defer wal.close(io);

        const Entry = struct {
            seq: u64,
            op: types.WalOp,
            payload: []u8,
        };
        var collected: std.ArrayListUnmanaged(Entry) = .empty;
        defer {
            for (collected.items) |e| testing.allocator.free(e.payload);
            collected.deinit(testing.allocator);
        }

        const last_seq = try wal.replay(io, &collected, collectAll);
        try testing.expectEqual(@as(u64, 2), last_seq);
        try testing.expectEqual(@as(usize, 2), collected.items.len);
        try testing.expectEqual(types.WalOp.ref_update, collected.items[0].op);
        try testing.expectEqualStrings("ref-payload-1", collected.items[0].payload);
        try testing.expectEqual(types.WalOp.event_insert, collected.items[1].op);
        try testing.expectEqualStrings("event-payload-2", collected.items[1].payload);
        // next_seq should be set so subsequent appends continue from 3.
        try testing.expectEqual(@as(u64, 3), wal.next_seq);
    }
}

test "appendBatched works (no fsync, but writes are visible immediately)" {
    var io_threaded: Io.Threaded = .init(testing.allocator, .{});
    const io = io_threaded.io();

    const path = "test-wal-batched.log";
    Io.Dir.cwd().deleteFile(io, path) catch {};
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);

    const seq = try wal.appendBatched(io, .token_audit_insert, "audit-row");
    try testing.expectEqual(@as(u64, 1), seq);
    try testing.expect(wal.sizeBytes() > HEADER_LEN);
}

test "appendDurable rejects batched op codes in debug" {
    // The isDurable assertion is debug-build only, so the test
    // documents the classification rather than panicking. Run-time
    // check: passing a batched op to appendDurable hits the
    // std.debug.assert; passing a durable op to appendBatched hits
    // the same. This guards against the WAL writer being misused
    // (e.g. token_audit accidentally fsync'd on every push, killing
    // throughput).
    try testing.expect(types.WalOp.ref_update.isDurable());
    try testing.expect(!types.WalOp.token_audit_insert.isDurable());
}

test "replay stops at corrupt entry (CRC mismatch)" {
    var io_threaded: Io.Threaded = .init(testing.allocator, .{});
    const io = io_threaded.io();

    const path = "test-wal-corrupt.log";
    Io.Dir.cwd().deleteFile(io, path) catch {};
    defer Io.Dir.cwd().deleteFile(io, path) catch {};

    // Write two good entries, then corrupt the second's payload byte.
    {
        var wal = try WalWriter.open(testing.allocator, io, path);
        defer wal.close(io);
        _ = try wal.appendDurable(io, .ref_update, "good-1");
        _ = try wal.appendDurable(io, .ref_update, "good-2");
    }

    // Flip one byte in the second entry's payload region.
    const dir = Io.Dir.cwd();
    var f = try dir.createFile(io, path, .{ .truncate = false, .read = true });
    defer {
        const arr: [1]Io.File = .{f};
        io.vtable.fileClose(io.userdata, &arr);
    }
    // First entry: header at HEADER_LEN(8), payload at 8+9=17, len 6.
    // Second entry: header at 8+9+6=23, payload at 23+9=32, len 6.
    // Flip byte at offset 32 (start of second payload).
    var byte: [1]u8 = undefined;
    const rd: [1][]u8 = .{&byte};
    _ = try f.readPositional(io, &rd, 32);
    byte[0] ^= 0xff;
    try f.writePositionalAll(io, &byte, 32);
    try f.sync(io);

    // Reopen and replay; expect only 1 entry recovered.
    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);

    const Entry = struct { seq: u64, op: types.WalOp, payload: []u8 };
    var collected: std.ArrayListUnmanaged(Entry) = .empty;
    defer {
        for (collected.items) |e| testing.allocator.free(e.payload);
        collected.deinit(testing.allocator);
    }
    const last_seq = try wal.replay(io, &collected, collectAll);
    try testing.expectEqual(@as(u64, 1), last_seq);
    try testing.expectEqual(@as(usize, 1), collected.items.len);
    try testing.expectEqualStrings("good-1", collected.items[0].payload);
}

/// A log with the given entries, and then `more`.
fn testLog(io: Io, path: []const u8, entries: []const struct { types.WalOp, []const u8 }, more: []const u8) !void {
    Io.Dir.cwd().deleteFile(io, path) catch {};
    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);
    for (entries) |e| _ = try wal.appendInternal(io, e[0], e[1], false);
    try wal.file.writePositionalAll(io, more, wal.cursor);
}

fn countEntries(ctx: ?*anyopaque, _: u64, _: types.WalOp, _: []const u8) anyerror!void {
    const n: *usize = @ptrCast(@alignCast(ctx.?));
    n.* += 1;
}

fn testReplay(io: Io, path: []const u8) !struct { usize, u64 } {
    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);
    var n: usize = 0;
    _ = try wal.replay(io, &n, countEntries);
    return .{ n, try wal.file.length(io) };
}

test "what a crash leaves is cut off, and damage before a durable entry is refused" {
    const io = testing.io;
    const path = "test-wal-damage.log";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    const two = [_]struct { types.WalOp, []const u8 }{ .{ .token_insert, "one" }, .{ .token_revoke, "two" } };
    const end = HEADER_LEN + 2 * (ENTRY_HEADER + 3);

    const unfinished = [_]u8{ 0x18, 3, 0, 0, 0 };
    const zeros: [40]u8 = @splat(0);
    const too_long = [_]u8{ 0x18, 255, 255, 255, 255 } ++ @as([20]u8, @splat(1));
    for ([_][]const u8{ "", &unfinished, &zeros, &too_long }) |more| {
        try testLog(io, path, &two, more);
        const got = try testReplay(io, path);
        try testing.expectEqual(2, got[0]);
        try testing.expectEqual(end, got[1]);
    }

    // Any byte of the first entry but its op: the second must not be lost for it.
    for (HEADER_LEN + 1..HEADER_LEN + ENTRY_HEADER + 3) |at| {
        try testLog(io, path, &two, "");
        {
            const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
            defer file.close(io);
            var byte: [1]u8 = undefined;
            _ = try file.readPositionalAll(io, &byte, at);
            byte[0] ^= 0x41;
            try file.writePositionalAll(io, &byte, at);
        }
        try testing.expectError(error.WalCorrupt, testReplay(io, path));
    }

    // Before entries that may be lost, damage is an unfinished write like any other.
    try testLog(io, path, two[0..1], &(too_long ++ [_]u8{ 0x83, 1, 0, 0, 0 } ++ std.mem.toBytes(std.mem.nativeToLittle(u32, std.hash.Crc32.hash("x"))) ++ "x".*));
    try testing.expectEqual(1, (try testReplay(io, path))[0]);
}

test "entries and files of another version are left alone" {
    const io = testing.io;
    const path = "test-wal-version.log";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    try testLog(io, path, &.{}, &([_]u8{ 0x40, 1, 0, 0, 0 } ++ std.mem.toBytes(std.mem.nativeToLittle(u32, std.hash.Crc32.hash("x"))) ++ "x".*));
    try testing.expectError(error.WalVersion, testReplay(io, path));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "WAL1\x02\x00\x00\x00" });
    try testing.expectError(error.WalVersion, testReplay(io, path));
}

test "one server for a file" {
    const io = testing.io;
    const path = "test-wal-lock.log";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    var wal = try WalWriter.open(testing.allocator, io, path);
    try testing.expectError(error.WalInUse, WalWriter.open(testing.allocator, io, path));
    wal.close(io);
    var again = try WalWriter.open(testing.allocator, io, path);
    again.close(io);
}

test "a payload that would not be read again is not written" {
    const io = testing.io;
    const path = "test-wal-size.log";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);
    try testing.expectError(error.PayloadTooLarge, wal.appendDurable(io, .token_insert, ""));
    const long: [MAX_PAYLOAD + 1]u8 = @splat('x');
    try testing.expectError(error.PayloadTooLarge, wal.appendDurable(io, .token_insert, &long));
    _ = try wal.appendDurable(io, .token_insert, long[1..]);
    var n: usize = 0;
    try wal.read(io, &n, countEntries);
    try testing.expectEqual(1, n);
}

test "a failed append leaves nothing, and ends the log if that is not sure" {
    const io = testing.io;
    const path = "test-wal-fail.log";
    defer Io.Dir.cwd().deleteFile(io, path) catch {};
    var wal = try WalWriter.open(testing.allocator, io, path);
    defer wal.close(io);

    // The header is written and the payload is not.
    const Failing = struct {
        fn write(ctx: ?*anyopaque, file: Io.File, header: []const u8, data: []const []const u8, splat: usize, at: u64) Io.File.WritePositionalError!usize {
            if (data[0].len == 100) return error.NoSpaceLeft;
            return testing.io.vtable.fileWritePositional(ctx, file, header, data, splat, at);
        }
        fn sync(_: ?*anyopaque, _: Io.File) Io.File.SyncError!void {
            return error.InputOutput;
        }
    };
    var vtable = io.vtable.*;
    vtable.fileWritePositional = Failing.write;
    var failing: Io = .{ .userdata = io.userdata, .vtable = &vtable };
    const hundred: [100]u8 = @splat('x');
    try testing.expectError(error.NoSpaceLeft, wal.appendDurable(failing, .token_insert, &hundred));
    try testing.expectEqual(HEADER_LEN, try wal.file.length(io));
    try testing.expectEqual(1, try wal.appendDurable(io, .token_insert, "a"));

    vtable = io.vtable.*;
    vtable.fileSync = Failing.sync;
    failing.vtable = &vtable;
    try testing.expectError(error.InputOutput, wal.appendDurable(failing, .token_insert, "b"));
    try testing.expectError(error.WalBroken, wal.appendDurable(io, .token_insert, "c"));
}
