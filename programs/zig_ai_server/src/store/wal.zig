// Write-Ahead Log — append-only, CRC32-checked entries
// Every mutation is written here before updating in-memory state.
// On crash recovery, replay from last snapshot.
//
// Entry format:
//   [1 byte: op_type] [4 bytes: payload_len LE] [4 bytes: CRC32] [N bytes: payload]

const std = @import("std");
const Io = std.Io;
const Dir = std.Io.Dir;
const types = @import("types.zig");

pub const WAL_MAGIC: u32 = 0x57414C31; // "WAL1"

pub const WalWriter = struct {
    allocator: std.mem.Allocator,
    file_path: []const u8,
    entry_count: u64,
    /// Where the file has to be cut before the next append: set when an
    /// append failed and what it wrote could not be taken back.
    cut_at: ?u64 = null,

    /// Append a WAL entry. Writes op + payload_len + CRC32 + payload.
    /// Uses std.Io for file operations.
    ///
    /// Audit H4: open with `createFile(.truncate=false)` so the file is
    /// created if absent, otherwise re-opened in write mode without
    /// dropping its contents. The new entry is written at the current
    /// end-of-file via `writePositionalAll(len)` — no read of the
    /// existing WAL into memory. The previous implementation read the
    /// entire WAL, appended bytes in a heap buffer, and wrote it back
    /// in full, which is O(file_size) per append and turns a hot
    /// billing path into a disk-I/O DoS as the WAL grows.
    pub fn append(self: *WalWriter, io: Io, op: types.WalOp, payload: []const u8) !void {
        return self.appendEntry(io, op, payload, false);
    }

    /// Like `append`, and the entry has reached the disk when it returns.
    pub fn appendSynced(self: *WalWriter, io: Io, op: types.WalOp, payload: []const u8) !void {
        return self.appendEntry(io, op, payload, true);
    }

    fn appendEntry(self: *WalWriter, io: Io, op: types.WalOp, payload: []const u8, sync: bool) !void {
        // Guard against payloads > 4GB (u32 length field)
        if (payload.len > std.math.maxInt(u32)) return error.PayloadTooLarge;

        // Build header: [1 op][4 len][4 crc32]
        var header: [9]u8 = undefined;
        header[0] = @intFromEnum(op);
        std.mem.writeInt(u32, header[1..5], @intCast(payload.len), .little);
        const crc = std.hash.Crc32.hash(payload);
        std.mem.writeInt(u32, header[5..9], crc, .little);

        var file = try Dir.cwd().createFile(io, self.file_path, .{ .truncate = false });
        defer file.close(io);

        if (self.cut_at) |at| {
            try file.setLength(io, at);
            self.cut_at = null;
        }
        const end = try file.length(io);
        // Replay stops at a partial entry, so one must not stay in front of
        // the entries that follow.
        errdefer file.setLength(io, end) catch {
            self.cut_at = end;
        };
        // Write header then payload at the file's end. We do two
        // positional writes (rather than splatting through writer
        // buffers) so we never allocate a heap copy of the WAL or the
        // entry. Header + payload are < 4GB by the guard above.
        try file.writePositionalAll(io, &header, end);
        if (payload.len > 0) {
            try file.writePositionalAll(io, payload, end + header.len);
        }
        if (sync) try file.sync(io);

        self.entry_count += 1;
    }

    pub const Replayed = struct {
        /// Entries given to the callback.
        count: u64 = 0,
        /// Entries follow that cannot be read. They were set aside in
        /// `<file>.damaged` if `set_aside`; else the file is as it was.
        damaged: bool = false,
        set_aside: bool = false,
    };

    /// Give every entry after `covered` to the callback, in order. An entry cut
    /// off by a crash at the end of the file is removed, so that what is
    /// appended next can be read back.
    pub fn replay(
        self: *WalWriter,
        io: Io,
        allocator: std.mem.Allocator,
        covered: Prefix,
        context: ?*anyopaque,
        callback: *const fn (ctx: ?*anyopaque, op: types.WalOp, payload: []const u8) void,
    ) !Replayed {
        const data = Dir.cwd().readFileAlloc(io, self.file_path, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{}, // Fresh start
            else => return err,
        };
        defer allocator.free(data);

        var result: Replayed = .{};
        var pos: usize = if (covered.isStartOf(data)) @intCast(covered.len) else 0;

        const end: enum { whole, torn, damaged } = while (pos < data.len) {
            const rest = data[pos..];
            if (rest.len < 9) break .torn;
            const payload_len = std.mem.readInt(u32, rest[1..5], .little);
            const stored_crc = std.mem.readInt(u32, rest[5..9], .little);
            if (payload_len > rest.len - 9) break .torn;

            const payload = rest[9..][0..payload_len];
            // A file can grow before its data arrives: then the last entry,
            // even inside its header, turns into zeros. Those can read as an
            // entry without payload, whose CRC is 0.
            const after = rest[9 + payload.len ..];
            const zeros_after = std.mem.allEqual(u8, after, 0);
            if (payload.len == 0 and stored_crc == 0 and after.len > 0 and zeros_after) break .torn;
            if (std.hash.Crc32.hash(payload) != stored_crc) break if (zeros_after) .torn else .damaged;
            const op = std.enums.fromInt(types.WalOp, rest[0]) orelse break .damaged;

            callback(context, op, payload);
            pos += 9 + payload.len;
            result.count += 1;
        } else .whole;

        self.entry_count = result.count;
        switch (end) {
            .whole => {},
            .torn => try self.cut(io, pos),
            .damaged => {
                result.damaged = true;
                result.set_aside = if (self.setAside(io, allocator, data)) true else |_| false;
                if (result.set_aside) try self.cut(io, pos);
            },
        }
        return result;
    }

    fn cut(self: *WalWriter, io: Io, len: u64) !void {
        var file = try Dir.cwd().openFile(io, self.file_path, .{ .mode = .read_write });
        defer file.close(io);
        try file.setLength(io, len);
        try file.sync(io);
    }

    fn setAside(self: *WalWriter, io: Io, allocator: std.mem.Allocator, data: []const u8) !void {
        const path = try std.fmt.allocPrint(allocator, "{s}.damaged", .{self.file_path});
        defer allocator.free(path);
        // Not a replacement: an earlier one is evidence too.
        var file = try Dir.cwd().createFile(io, path, .{ .exclusive = true });
        defer file.close(io);
        try file.writePositionalAll(io, data, 0);
        try file.sync(io);
    }

    /// The start of a WAL file, known by its content: what a snapshot covers.
    pub const Prefix = struct {
        len: u64 = 0,
        sha256: [32]u8 = @splat(0),

        fn isStartOf(self: Prefix, data: []const u8) bool {
            if (self.len == 0 or self.len > data.len) return false;
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(data[0..@intCast(self.len)], &hash, .{});
            return std.mem.eql(u8, &hash, &self.sha256);
        }
    };

    /// The whole file as it is now.
    pub fn prefix(self: *const WalWriter, io: Io, allocator: std.mem.Allocator) !Prefix {
        const data = Dir.cwd().readFileAlloc(io, self.file_path, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer allocator.free(data);
        const whole = data[0..@intCast(@min(data.len, self.cut_at orelse data.len))];
        var result: Prefix = .{ .len = whole.len };
        std.crypto.hash.sha2.Sha256.hash(whole, &result.sha256, .{});
        return result;
    }

    /// Truncate the WAL file (called after snapshot)
    pub fn truncate(self: *WalWriter, io: Io) void {
        Dir.cwd().writeFile(io, .{
            .sub_path = self.file_path,
            .data = "",
        }) catch return; // The snapshot says how much of the file it covers.
        self.entry_count = 0;
        self.cut_at = null;
    }

    /// Current size of the WAL file in bytes. Returns 0 if the file doesn't exist.
    /// Audit H4: stat the file via length() instead of reading the full
    /// contents into a heap buffer — the background flush thread calls
    /// this every 60s, so the old implementation read the entire WAL
    /// each minute just to compare against a 10MB rotation threshold.
    pub fn sizeBytes(self: *const WalWriter, io: Io) usize {
        var file = Dir.cwd().openFile(io, self.file_path, .{ .mode = .read_only }) catch return 0;
        defer file.close(io);
        const len = file.length(io) catch return 0;
        return @intCast(@min(len, std.math.maxInt(usize)));
    }
};
