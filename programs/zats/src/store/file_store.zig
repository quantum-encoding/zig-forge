//! File-Backed Message Storage for JetStream
//!
//! An append-only log with CRC32 checksums, read once when it is opened.
//!
//! File format:
//!   Header: magic(4) + version(2) = 6 bytes
//!   Record:
//!     [4 bytes: total_len LE] — size of everything after total_len up to (not including) CRC32
//!     [8 bytes: seq LE]
//!     [8 bytes: timestamp_ns LE]
//!     [2 bytes: subject_len LE]
//!     [subject_bytes]
//!     [4 bytes: header_len LE] — 0 if no headers
//!     [header_bytes]
//!     [4 bytes: data_len LE]
//!     [data_bytes]
//!     [4 bytes: CRC32 over bytes from seq through data_bytes]
//!
//!   Tombstone: the message is deleted, and there were sequences up to this one.
//!     [4 bytes: total_len = 8 (just the seq)]
//!     [8 bytes: seq LE]
//!     [4 bytes: CRC32 over the 8 seq bytes]
//!
//! A write reaches the disk with `sync`. What cannot be read when opening is never thrown away:
//! see `recover`.

const std = @import("std");
const store = @import("store.zig");
const c = std.c;
const StoredMessage = store.StoredMessage;
const MessageStore = store.MessageStore;
const StoreError = store.StoreError;

const header: [6]u8 = "ZATS".* ++ .{ 1, 0 };
const tombstone_body = 8;
const tombstone_size = 16;
/// seq, timestamp, and the three lengths.
const fixed_body = 26;
/// Longer ones are damage: nothing that long is ever written.
const max_body = 256 << 20;
/// Dead bytes that are not worth a rewrite.
const idle_waste = 1 << 20;

const log = std.log.scoped(.zats);

const Place = struct {
    offset: u64,
    /// Of the whole record.
    size: u32,
    subject_len: u16,
    header_len: u32,
};
const Index = @import("index.zig").Index(Place);

const Record = struct {
    seq: u64,
    timestamp_ns: i64,
    subject: []const u8,
    headers: []const u8,
    data: []const u8,

    fn parse(body: []const u8) ?Record {
        if (body.len < fixed_body) return null;
        const subject_len = std.mem.readInt(u16, body[16..18], .little);
        var rest = body[18..];
        if (rest.len < @as(usize, subject_len) + 8) return null;
        const subject = rest[0..subject_len];
        rest = rest[subject_len..];
        const header_len = std.mem.readInt(u32, rest[0..4], .little);
        rest = rest[4..];
        if (rest.len < @as(u64, header_len) + 4) return null;
        const headers = rest[0..header_len];
        rest = rest[header_len..];
        if (std.mem.readInt(u32, rest[0..4], .little) != rest.len - 4) return null;
        return .{
            .seq = std.mem.readInt(u64, body[0..8], .little),
            .timestamp_ns = std.mem.readInt(i64, body[8..16], .little),
            .subject = subject,
            .headers = headers,
            .data = rest[4..],
        };
    }
};

pub const FileStore = struct {
    fd: c.fd_t,
    lock_fd: c.fd_t,
    data_dir: []const u8, // owned
    size: u64,
    index: Index,
    /// Bytes of records that count.
    live: u64 = 0,
    /// Not tried again before the file is this long.
    compact_above: u64 = 0,
    unsynced: bool = false,
    /// Records skipped, and bytes set aside, when the file was opened.
    damaged: u64 = 0,
    set_aside: u64 = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, data_dir: []const u8) !*FileStore {
        if (std.mem.indexOfScalar(u8, data_dir, 0) != null) return error.StoreFailed;
        const fs = try allocator.create(FileStore);
        errdefer allocator.destroy(fs);
        const dir = try allocator.dupe(u8, data_dir);
        errdefer allocator.free(dir);
        fs.* = .{ .fd = -1, .lock_fd = -1, .data_dir = dir, .size = 0, .index = .{ .allocator = allocator }, .allocator = allocator };
        errdefer fs.index.deinit();

        const dir_z = try allocator.dupeSentinel(u8, dir, 0);
        defer allocator.free(dir_z);
        _ = c.mkdir(dir_z.ptr, 0o700);
        // Two that write one log would destroy it.
        fs.lock_fd = try fs.open("lock", .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true });
        errdefer _ = c.close(fs.lock_fd);
        if (c.flock(fs.lock_fd, c.LOCK.EX | c.LOCK.NB) != 0) return error.StoreInUse;
        fs.unlink("stream.wal.tmp");

        fs.fd = try fs.open("stream.wal", .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true });
        errdefer _ = c.close(fs.fd);
        try fs.recover();
        return fs;
    }

    pub fn deinit(self: *FileStore) void {
        syncImpl(self);
        _ = c.close(self.fd);
        _ = c.close(self.lock_fd);
        self.index.deinit();
        self.allocator.free(self.data_dir);
        self.allocator.destroy(self);
    }

    /// Takes the files away too. What was set aside stays, and with it the directory.
    pub fn destroyFiles(self: *FileStore) void {
        self.unlink("stream.wal");
        self.unlink("lock");
        const dir_z = self.allocator.dupeSentinel(u8, self.data_dir, 0) catch return;
        defer self.allocator.free(dir_z);
        _ = c.rmdir(dir_z.ptr);
    }

    pub fn messageStore(self: *FileStore) MessageStore {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    // ---- files ----

    fn path(self: *FileStore, name: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ self.data_dir, name }, 0);
    }

    fn open(self: *FileStore, name: []const u8, flags: c.O) !c.fd_t {
        const p = try self.path(name);
        defer self.allocator.free(p);
        const fd = c.open(p.ptr, flags, @as(c.mode_t, 0o600));
        return if (fd < 0) error.StoreFailed else fd;
    }

    fn unlink(self: *FileStore, name: []const u8) void {
        const p = self.path(name) catch return;
        defer self.allocator.free(p);
        _ = c.unlink(p.ptr);
    }

    fn syncDir(self: *FileStore) void {
        const fd = self.open(".", .{ .CLOEXEC = true }) catch return;
        _ = c.fsync(fd);
        _ = c.close(fd);
    }

    fn readAll(fd: c.fd_t, buf: []u8, offset: u64) bool {
        var done: usize = 0;
        while (done < buf.len) {
            const n = c.pread(fd, buf[done..].ptr, buf.len - done, @intCast(offset + done));
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n <= 0) return false;
            done += @intCast(n);
        }
        return true;
    }

    fn writeAll(fd: c.fd_t, data: []const u8, offset: u64) bool {
        var done: usize = 0;
        while (done < data.len) {
            const n = c.pwrite(fd, data[done..].ptr, data.len - done, @intCast(offset + done));
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            if (n <= 0) return false;
            done += @intCast(n);
        }
        return true;
    }

    /// All of it or nothing.
    fn append(self: *FileStore, record: []const u8) StoreError!u64 {
        const at = self.size;
        if (!writeAll(self.fd, record, at)) {
            _ = c.ftruncate(self.fd, @intCast(at));
            return error.StoreFailed;
        }
        self.size += record.len;
        self.unsynced = true;
        return at;
    }

    // ---- opening ----

    const Window = struct {
        fd: c.fd_t,
        size: u64,
        buf: std.ArrayListUnmanaged(u8) = .empty,
        start: u64 = 0,

        /// `len` bytes at `at`, which must be in the file.
        fn get(w: *Window, a: std.mem.Allocator, at: u64, len: usize) ![]const u8 {
            if (at < w.start or at + len > w.start + w.buf.items.len) {
                const n: usize = @intCast(@min(w.size - at, @max(len, 1 << 20)));
                try w.buf.resize(a, n);
                if (!readAll(w.fd, w.buf.items, at)) return error.StoreFailed;
                w.start = at;
            }
            return w.buf.items[@intCast(at - w.start)..][0..len];
        }
    };

    const Found = union(enum) {
        message: Record,
        tombstone: u64,
        /// The length can be right, the content is not.
        damaged,
        /// Nothing here says where the next would begin.
        lost,
    };

    fn look(self: *FileStore, w: *Window, at: u64) !struct { Found, u64 } {
        const left = w.size - at;
        if (left < tombstone_size) return .{ .lost, left };
        const body_len = std.mem.readInt(u32, (try w.get(self.allocator, at, 4))[0..4], .little);
        const whole = @as(u64, body_len) + 8;
        if ((body_len != tombstone_body and body_len < fixed_body) or body_len > max_body or whole > left) return .{ .lost, left };
        const record = try w.get(self.allocator, at, @intCast(whole));
        const body = record[4..][0..body_len];
        if (std.hash.Crc32.hash(body) != std.mem.readInt(u32, record[4 + body_len ..][0..4], .little)) {
            // The checksum doesn't cover the length. It is believed if the lengths inside agree with it.
            const agrees = body_len == tombstone_body or Record.parse(body) != null;
            return if (agrees) .{ .damaged, whole } else .{ .lost, left };
        }
        if (body_len == tombstone_body) return .{ .{ .tombstone = std.mem.readInt(u64, body[0..8], .little) }, whole };
        return .{ .{ .message = Record.parse(body) orelse return .{ .damaged, whole } }, whole };
    }

    /// A record that is damaged is skipped when its length is right and a good one follows it. Where no next one can be
    /// found, as after a cut, the rest of the file goes into a file of its own beside the log.
    fn recover(self: *FileStore) !void {
        const a = self.allocator;
        const end = c.lseek(self.fd, 0, c.SEEK.END);
        if (end < 0) return error.StoreFailed;
        const size: u64 = @intCast(end);

        var start: [header.len]u8 = undefined;
        const have = start[0..@min(size, header.len)];
        if (!readAll(self.fd, have, 0)) return error.StoreFailed;
        // Not ours, or of a later version: it is left as it is.
        if (!std.mem.eql(u8, have, header[0..have.len])) return error.CorruptStore;
        if (have.len < header.len) {
            if (!writeAll(self.fd, &header, 0)) return error.StoreFailed;
            self.size = header.len;
            self.unsynced = true;
            self.syncDir();
            return;
        }

        var w: Window = .{ .fd = self.fd, .size = size };
        defer w.buf.deinit(a);
        var at: u64 = header.len;
        while (at < size) {
            const found, const len = try self.look(&w, at);
            switch (found) {
                .message => |m| {
                    const subject = try self.index.prepare(m.subject);
                    self.put(m.seq, .{
                        .subject = subject,
                        .timestamp_ns = m.timestamp_ns,
                        .raw_size = m.headers.len + m.data.len,
                        .place = .{ .offset = at, .size = @intCast(len), .subject_len = @intCast(m.subject.len), .header_len = @intCast(m.headers.len) },
                    });
                },
                .tombstone => |seq| {
                    if (self.index.remove(seq)) |e| self.live -= e.place.size;
                    self.index.last_seq = @max(self.index.last_seq, seq);
                },
                .damaged, .lost => {
                    const next_good = found == .damaged and at + len < size and switch ((try self.look(&w, at + len))[0]) {
                        .message, .tombstone => true,
                        else => false,
                    };
                    if (!next_good) break;
                    self.damaged += 1;
                },
            }
            at += len;
        }
        if (at < size) {
            try self.setAside(at, size - at);
            if (c.ftruncate(self.fd, @intCast(at)) != 0) return error.StoreFailed;
            self.unsynced = true;
        }
        self.size = at;
        if (self.damaged > 0 or self.set_aside > 0)
            log.warn("{s}: {d} damaged records skipped, {d} bytes at the end set aside", .{ self.data_dir, self.damaged, self.set_aside });
    }

    fn setAside(self: *FileStore, from: u64, len: u64) !void {
        const fd = for (0..1000) |i| {
            var name: [40]u8 = undefined;
            break self.open(
                try std.fmt.bufPrint(&name, "stream.wal.damaged-{d}", .{i}),
                .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
            ) catch continue;
        } else return error.CorruptStore;
        defer _ = c.close(fd);
        const buf = try self.allocator.alloc(u8, 1 << 20);
        defer self.allocator.free(buf);
        var done: u64 = 0;
        while (done < len) {
            const part = buf[0..@intCast(@min(buf.len, len - done))];
            if (!readAll(self.fd, part, from + done) or !writeAll(fd, part, done)) return error.StoreFailed;
            done += part.len;
        }
        if (c.fsync(fd) != 0) return error.StoreFailed;
        self.syncDir();
        self.set_aside = len;
    }

    /// After `prepare`.
    fn put(self: *FileStore, seq: u64, entry: Index.Entry) void {
        if (self.index.add(seq, entry)) |old| self.live -= old.place.size;
        self.live += entry.place.size;
    }

    // ---- space ----

    fn tombstone(seq: u64) [tombstone_size]u8 {
        var t: [tombstone_size]u8 = undefined;
        std.mem.writeInt(u32, t[0..4], tombstone_body, .little);
        std.mem.writeInt(u64, t[4..12], seq, .little);
        std.mem.writeInt(u32, t[12..16], std.hash.Crc32.hash(t[4..12]), .little);
        return t;
    }

    fn compactIfWorth(self: *FileStore) void {
        const waste = self.size - header.len - self.live;
        if (waste <= idle_waste or waste <= self.live or self.size < self.compact_above) return;
        self.compact() catch {
            self.compact_above = self.size +| self.size / 2;
        };
    }

    /// Writes what counts into a new file, which then takes the place of the old one.
    fn compact(self: *FileStore) !void {
        const a = self.allocator;
        const seqs = try self.index.select(null);
        defer a.free(seqs);
        const offsets = try a.alloc(u64, seqs.len);
        defer a.free(offsets);

        self.unlink("stream.wal.tmp");
        const fd = try self.open("stream.wal.tmp", .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true });
        errdefer {
            _ = c.close(fd);
            self.unlink("stream.wal.tmp");
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(a);
        try out.appendSlice(a, &header);
        var written: u64 = 0;
        for (seqs, offsets) |seq, *offset| {
            const place = self.index.entries.get(seq).?.place;
            offset.* = written + out.items.len;
            if (!readAll(self.fd, try out.addManyAsSlice(a, place.size), place.offset)) return error.StoreFailed;
            if (out.items.len < 1 << 20) continue;
            if (!writeAll(fd, out.items, written)) return error.StoreFailed;
            written += out.items.len;
            out.clearRetainingCapacity();
        }
        // Sequences are not used twice, even when nothing is left that has the last one.
        if (seqs.len == 0 or seqs[seqs.len - 1] != self.index.last_seq) try out.appendSlice(a, &tombstone(self.index.last_seq));
        if (!writeAll(fd, out.items, written)) return error.StoreFailed;
        written += out.items.len;
        if (c.fsync(fd) != 0) return error.StoreFailed;

        const from = try self.path("stream.wal.tmp");
        defer a.free(from);
        const to = try self.path("stream.wal");
        defer a.free(to);
        if (c.rename(from.ptr, to.ptr) != 0) return error.StoreFailed;
        self.syncDir();
        _ = c.close(self.fd);
        self.fd = fd;
        self.size = written;
        self.unsynced = false;
        for (seqs, offsets) |seq, offset| self.index.entries.getPtr(seq).?.place.offset = offset;
    }

    // ---- the store ----

    fn writeBody(w: *std.Io.Writer, body_len: u32, m: Record) !void {
        try w.writeInt(u32, body_len, .little);
        try w.writeInt(u64, m.seq, .little);
        try w.writeInt(i64, m.timestamp_ns, .little);
        try w.writeInt(u16, @intCast(m.subject.len), .little);
        try w.writeAll(m.subject);
        try w.writeInt(u32, @intCast(m.headers.len), .little);
        try w.writeAll(m.headers);
        try w.writeInt(u32, @intCast(m.data.len), .little);
        try w.writeAll(m.data);
    }

    fn cast(ptr: *anyopaque) *FileStore {
        return @ptrCast(@alignCast(ptr));
    }

    fn storeImpl(ptr: *anyopaque, seq: u64, subject: []const u8, headers: ?[]const u8, data: []const u8, timestamp_ns: i64) StoreError!void {
        const self = cast(ptr);
        const h = headers orelse "";
        if (subject.len > std.math.maxInt(u16) or h.len > max_body or data.len > max_body) return error.StoreFailed;
        const body_len = fixed_body + subject.len + h.len + data.len;
        if (body_len > max_body) return error.StoreFailed;

        const name = try self.index.prepare(subject);
        errdefer self.index.forget(name);
        const record = try self.allocator.alloc(u8, body_len + 8);
        defer self.allocator.free(record);
        var w: std.Io.Writer = .fixed(record);
        writeBody(&w, @intCast(body_len), .{ .seq = seq, .timestamp_ns = timestamp_ns, .subject = subject, .headers = h, .data = data }) catch return error.StoreFailed;
        std.mem.writeInt(u32, record[4 + body_len ..][0..4], std.hash.Crc32.hash(record[4..][0..body_len]), .little);

        const at = try self.append(record);
        self.put(seq, .{
            .subject = name,
            .timestamp_ns = timestamp_ns,
            .raw_size = h.len + data.len,
            .place = .{ .offset = at, .size = @intCast(record.len), .subject_len = @intCast(subject.len), .header_len = @intCast(h.len) },
        });
        self.compactIfWorth();
    }

    fn loadImpl(ptr: *anyopaque, seq: u64) ?StoredMessage {
        const self = cast(ptr);
        const e = self.index.entries.get(seq) orelse return null;
        const record = self.allocator.alloc(u8, e.place.size) catch return null;
        const m = m: {
            if (!readAll(self.fd, record, e.place.offset)) break :m null;
            const body = record[4 .. record.len - 4];
            if (std.hash.Crc32.hash(body) != std.mem.readInt(u32, record[record.len - 4 ..][0..4], .little)) break :m null;
            const m = Record.parse(body) orelse break :m null;
            break :m if (m.seq == seq) m else null;
        } orelse {
            self.allocator.free(record);
            return null;
        };
        return .{
            .sequence = seq,
            .subject = m.subject,
            .headers = if (m.headers.len > 0) m.headers else null,
            .data = m.data,
            .timestamp_ns = m.timestamp_ns,
            .raw_size = m.headers.len + m.data.len,
            .owned = record,
        };
    }

    fn deleteImpl(ptr: *anyopaque, seq: u64) bool {
        const self = cast(ptr);
        if (!self.index.entries.contains(seq)) return false;
        _ = self.append(&tombstone(seq)) catch return false;
        self.live -= self.index.remove(seq).?.place.size;
        self.compactIfWorth();
        return true;
    }

    fn purgeImpl(ptr: *anyopaque, filter: ?[]const u8) u64 {
        const self = cast(ptr);
        const list = self.index.select(filter) catch return 0;
        defer self.allocator.free(list);
        var purged: u64 = 0;
        for (list) |seq| purged += @intFromBool(deleteImpl(ptr, seq));
        if (filter == null) self.compact() catch {};
        return purged;
    }

    fn loadBySubjectImpl(ptr: *anyopaque, subject: []const u8) ?StoredMessage {
        return loadImpl(ptr, cast(ptr).index.lastOf(subject) orelse return null);
    }

    fn bytesImpl(ptr: *anyopaque) u64 {
        return cast(ptr).index.bytes;
    }

    fn countImpl(ptr: *anyopaque) u64 {
        return cast(ptr).index.entries.count();
    }

    fn timeImpl(ptr: *anyopaque, seq: u64) ?i64 {
        return (cast(ptr).index.entries.get(seq) orelse return null).timestamp_ns;
    }

    fn subjectImpl(ptr: *anyopaque, seq: u64) ?[]const u8 {
        return (cast(ptr).index.entries.get(seq) orelse return null).subject.name;
    }

    fn lastSeqImpl(ptr: *anyopaque) u64 {
        return cast(ptr).index.last_seq;
    }

    fn footprintImpl(ptr: *anyopaque) store.Footprint {
        const self = cast(ptr);
        return .{ .memory = self.index.footprint(), .storage = self.size };
    }

    fn syncImpl(ptr: *anyopaque) void {
        const self = cast(ptr);
        if (!self.unsynced) return;
        if (c.fsync(self.fd) == 0) self.unsynced = false;
    }

    const vtable = MessageStore.VTable{
        .store = &storeImpl,
        .load = &loadImpl,
        .delete = &deleteImpl,
        .purge = &purgeImpl,
        .loadBySubject = &loadBySubjectImpl,
        .bytes = &bytesImpl,
        .count = &countImpl,
        .time = &timeImpl,
        .subject = &subjectImpl,
        .lastSeq = &lastSeqImpl,
        .footprint = &footprintImpl,
        .sync = &syncImpl,
    };
};

// --- Tests ---

const testing = std.testing;
const Scratch = @import("../testing_scratch.zig").Scratch;

fn expectMessage(s: MessageStore, seq: u64, subject: []const u8, headers: ?[]const u8, data: []const u8) !void {
    const m = s.load(seq) orelse return error.Missing;
    defer m.release(testing.allocator);
    try testing.expectEqual(seq, m.sequence);
    try testing.expectEqualStrings(subject, m.subject);
    try testing.expectEqualStrings(headers orelse "", m.headers orelse "");
    try testing.expectEqualStrings(data, m.data);
}

test "stored, read and stored again, in any order, and after opening again" {
    const dir = try Scratch.init();
    defer dir.deinit();
    for (0..3) |round| {
        const fs = try FileStore.init(testing.allocator, dir.path);
        defer fs.deinit();
        const s = fs.messageStore();
        const from = round * 10;
        for (from + 1..from + 11) |seq| {
            var data: [20]u8 = undefined;
            try s.store(seq, if (seq % 2 == 0) "even" else "odd", if (seq % 3 == 0) "h" else null, try std.fmt.bufPrint(&data, "message {d}", .{seq}), @intCast(seq));
            // Reading must not move where the next one goes.
            try expectMessage(s, 1, "odd", null, "message 1");
            for (1..seq + 1) |i| {
                var want: [20]u8 = undefined;
                try expectMessage(s, i, if (i % 2 == 0) "even" else "odd", if (i % 3 == 0) "h" else null, try std.fmt.bufPrint(&want, "message {d}", .{i}));
            }
        }
        try testing.expectEqual(from + 10, s.count());
        try testing.expectEqual(from + 10, s.lastSeq());
        const last = s.loadBySubject("odd").?;
        defer last.release(testing.allocator);
        try testing.expectEqual(from + 9, last.sequence);
    }
}

test "file store delete, purge and counting" {
    const dir = try Scratch.init();
    defer dir.deinit();
    {
        const fs = try FileStore.init(testing.allocator, dir.path);
        defer fs.deinit();
        const s = fs.messageStore();
        for (1..7) |seq| try s.store(seq, if (seq % 2 == 0) "a.x" else "b", null, "12345", 0);
        try testing.expect(s.delete(1));
        try testing.expect(!s.delete(1));
        try testing.expectEqual(25, s.bytes());
        try testing.expectEqual(3, s.purge("a.*"));
        try testing.expectEqual(10, s.bytes());
        try testing.expectEqual(null, s.load(2));
        try testing.expect(s.delete(5));
    }
    {
        const fs = try FileStore.init(testing.allocator, dir.path);
        defer fs.deinit();
        const s = fs.messageStore();
        try testing.expectEqual(1, s.count());
        try testing.expectEqual(5, s.bytes());
        try testing.expectEqual(1, s.purge(null));
        try testing.expectEqual(header.len + tombstone_size, fs.size);
    }
    const fs = try FileStore.init(testing.allocator, dir.path);
    defer fs.deinit();
    // A sequence is not given twice.
    try testing.expectEqual(6, fs.messageStore().lastSeq());
}

/// Five messages, the third deleted.
fn sample(dir: Scratch) ![]u8 {
    const fs = try FileStore.init(testing.allocator, dir.path);
    const s = fs.messageStore();
    for (1..6) |seq| try s.store(seq, "s", "h", &.{ 'm', '0' + @as(u8, @intCast(seq)) }, 7);
    _ = s.delete(3);
    fs.deinit();
    return (try dir.read("stream.wal")).?;
}
const sample_record = 8 + fixed_body + 1 + 1 + 2;

test "a log cut at any byte keeps what was whole, sets the rest aside, and goes on" {
    testing.log_level = .err;
    const first = try Scratch.init();
    defer first.deinit();
    const whole = try sample(first);
    defer testing.allocator.free(whole);
    for (0..whole.len) |cut| {
        const dir = try Scratch.init();
        defer dir.deinit();
        try dir.write("stream.wal", whole[0..cut]);
        const good: usize = if (cut < header.len) 0 else @min(5, (cut - header.len) / sample_record);
        {
            const fs = try FileStore.init(testing.allocator, dir.path);
            defer fs.deinit();
            const s = fs.messageStore();
            try testing.expectEqual(good, s.count());
            for (1..good + 1) |i| try expectMessage(s, i, "s", "h", &.{ 'm', '0' + @as(u8, @intCast(i)) });
            const next = s.lastSeq() + 1;
            try s.store(next, "s", null, "new", 8);
            try expectMessage(s, next, "s", null, "new");
        }
        const left = if (cut < header.len) 0 else cut - header.len - good * sample_record;
        const aside = try dir.read("stream.wal.damaged-0");
        defer if (aside) |x| testing.allocator.free(x);
        try testing.expectEqualStrings(whole[cut - left .. cut], aside orelse "");
        const fs = try FileStore.init(testing.allocator, dir.path);
        defer fs.deinit();
        try testing.expectEqual(good + 1, fs.messageStore().count());
        try testing.expectEqual(0, fs.set_aside + fs.damaged);
    }
}

test "a log with any one byte damaged loses at most one message, or all is still there" {
    testing.log_level = .err;
    const first = try Scratch.init();
    defer first.deinit();
    const whole = try sample(first);
    defer testing.allocator.free(whole);
    for (0..whole.len) |at| {
        const dir = try Scratch.init();
        defer dir.deinit();
        const bad = try testing.allocator.dupe(u8, whole);
        defer testing.allocator.free(bad);
        bad[at] ^= 0x41;
        try dir.write("stream.wal", bad);
        const fs = FileStore.init(testing.allocator, dir.path) catch |err| {
            try testing.expectEqual(error.CorruptStore, err);
            try testing.expect(at < header.len);
            const now = (try dir.read("stream.wal")).?;
            defer testing.allocator.free(now);
            try testing.expectEqualStrings(bad, now);
            continue;
        };
        defer fs.deinit();
        try testing.expect(at >= header.len);
        try testing.expectEqual(@as(c.off_t, @intCast(fs.size)), c.lseek(fs.fd, 0, c.SEEK.END));
        const s = fs.messageStore();
        for ([_]u64{ 1, 2, 4, 5 }) |i| {
            if (s.time(i) != null) try expectMessage(s, i, "s", "h", &.{ 'm', '0' + @as(u8, @intCast(i)) });
        }
        // Its length is right and a good record follows: only this one is lost.
        const in_record = (at - header.len) % sample_record;
        const in_length = in_record < 4 or (in_record >= 20 and in_record < 22) or (in_record >= 23 and in_record < 27) or (in_record >= 28 and in_record < 32);
        if (at < header.len + 2 * sample_record and !in_length) try testing.expectEqual(0, fs.set_aside);
        if (fs.set_aside == 0) {
            try testing.expectEqual(1, fs.damaged);
            try testing.expect(s.count() >= 3);
        } else {
            const aside = (try dir.read("stream.wal.damaged-0")).?;
            defer testing.allocator.free(aside);
            try testing.expectEqualStrings(bad[@intCast(fs.size)..], aside);
        }
    }
}

test "a wrong length doesn't pass over good records unsaid" {
    testing.log_level = .err;
    const dir = try Scratch.init();
    defer dir.deinit();
    const whole = try sample(dir);
    defer testing.allocator.free(whole);
    // The first says that it ends where the second does.
    std.mem.writeInt(u32, whole[header.len..][0..4], 2 * sample_record - 8, .little);
    try dir.write("stream.wal", whole);
    const fs = try FileStore.init(testing.allocator, dir.path);
    defer fs.deinit();
    try testing.expectEqual(whole.len - header.len, fs.set_aside);
}

test "a record whose lengths do not agree is damage, whatever its checksum" {
    testing.log_level = .err;
    const dir = try Scratch.init();
    defer dir.deinit();
    var file: [header.len + 8 + 30]u8 = @splat(0);
    file[0..header.len].* = header;
    for ([_][3]u32{ .{ 60000, 0, 0 }, .{ 0, 0xffffffff, 0 }, .{ 0, 0, 0xffffffff }, .{ 4, 0, 1 }, .{ 0, 5, 0 } }) |lens| {
        std.mem.writeInt(u32, file[6..10], 30, .little);
        const body = file[10..40];
        std.mem.writeInt(u16, body[16..18], @intCast(lens[0]), .little);
        std.mem.writeInt(u32, body[18..22], lens[1], .little);
        std.mem.writeInt(u32, body[22..26], lens[2], .little);
        std.mem.writeInt(u32, file[40..44], std.hash.Crc32.hash(body), .little);
        try dir.write("stream.wal", &file);
        const fs = try FileStore.init(testing.allocator, dir.path);
        defer fs.deinit();
        try testing.expectEqual(0, fs.messageStore().count());
        try testing.expectEqual(38, fs.set_aside);
    }
}

test "one log has one writer" {
    const dir = try Scratch.init();
    defer dir.deinit();
    const fs = try FileStore.init(testing.allocator, dir.path);
    defer fs.deinit();
    try testing.expectError(error.StoreInUse, FileStore.init(testing.allocator, dir.path));
}

test "space of deleted messages comes back" {
    const dir = try Scratch.init();
    defer dir.deinit();
    const data = try testing.allocator.alloc(u8, 10_000);
    defer testing.allocator.free(data);
    @memset(data, 'd');
    {
        const fs = try FileStore.init(testing.allocator, dir.path);
        defer fs.deinit();
        const s = fs.messageStore();
        for (1..2001) |seq| {
            try s.store(seq, "s", null, data, @intCast(seq));
            if (seq > 10) try testing.expect(s.delete(seq - 10));
            try testing.expect(fs.size < 3 << 20);
        }
        for (1991..2001) |seq| try expectMessage(s, seq, "s", null, data);
    }
    const fs = try FileStore.init(testing.allocator, dir.path);
    defer fs.deinit();
    try testing.expectEqual(10, fs.messageStore().count());
    try testing.expectEqual(2000, fs.messageStore().lastSeq());
    try expectMessage(fs.messageStore(), 1995, "s", null, data);
}

test "a store that is destroyed leaves nothing" {
    const dir = try Scratch.init();
    defer dir.deinit();
    const sub = try dir.file("S");
    defer testing.allocator.free(sub);
    const fs = try FileStore.init(testing.allocator, sub);
    try fs.messageStore().store(1, "s", null, "x", 0);
    fs.destroyFiles();
    fs.deinit();
    try testing.expectEqual(0, c.rmdir(dir.path.ptr));
    try testing.expectEqual(0, c.mkdir(dir.path.ptr, 0o700));
}
