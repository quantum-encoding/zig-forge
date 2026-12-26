//! One value that is replaced without a moment at which neither the old nor the new one is readable:
//! two files, each with a sequence number and a digest. The older one is overwritten in place.

const std = @import("std");
const vfs = @import("vfs.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Allocator = std.mem.Allocator;

pub const magic = "ZPKGSLOT";
/// magic, sequence number, length, SHA-256 of all of it but itself.
pub const header_len = 8 + 8 + 8 + 32;

pub const Decoded = struct {
    seq: u64,
    payload: []const u8,
    /// Only this one of the two could be read: there may have been a newer one.
    alone: bool = false,
};

pub fn digest(seq: u64, payload: []const u8) [32]u8 {
    var h: Sha256 = .init(.{});
    h.update(magic);
    var n: [16]u8 = undefined;
    std.mem.writeInt(u64, n[0..8], seq, .little);
    std.mem.writeInt(u64, n[8..16], payload.len, .little);
    h.update(&n);
    h.update(payload);
    return h.finalResult();
}

/// Null unless `bytes` starts with a whole, undamaged slot.
pub fn decode(bytes: []const u8) ?Decoded {
    if (bytes.len < header_len or !std.mem.eql(u8, bytes[0..8], magic)) return null;
    const seq = std.mem.readInt(u64, bytes[8..16], .little);
    const len = std.mem.readInt(u64, bytes[16..24], .little);
    if (len > bytes.len - header_len) return null;
    const payload = bytes[header_len..][0..@intCast(len)];
    if (!std.mem.eql(u8, bytes[24..56], &digest(seq, payload))) return null;
    return .{ .seq = seq, .payload = payload };
}

pub fn encode(out: []u8, seq: u64, payload: []const u8) void {
    std.debug.assert(out.len >= header_len + payload.len);
    @memcpy(out[0..8], magic);
    std.mem.writeInt(u64, out[8..16], seq, .little);
    std.mem.writeInt(u64, out[16..24], payload.len, .little);
    @memcpy(out[24..56], &digest(seq, payload));
    @memcpy(out[header_len..][0..payload.len], payload);
    @memset(out[header_len + payload.len ..], 0);
}

pub const Pair = struct {
    fs: vfs.Fs,
    /// The files are `path`.0 and `path`.1.
    path: []const u8,
    max: usize,
    /// Every write is padded to this, so that the files never change size.
    fixed: usize = 0,

    const Both = struct { slot: [2]?Decoded, there: [2]bool };

    fn load(p: Pair, a: Allocator) vfs.Error!Both {
        var both: Both = .{ .slot = .{ null, null }, .there = .{ false, false } };
        for (0..2) |i| {
            const name = try p.file(a, i);
            both.there[i] = try p.fs.lstat(name) != null;
            const bytes = try p.fs.readFile(a, name, header_len + @max(p.max, p.fixed)) orelse continue;
            both.slot[i] = decode(bytes);
        }
        return both;
    }

    fn file(p: Pair, a: Allocator, i: usize) vfs.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}.{d}", .{ p.path, i });
    }

    pub fn read(p: Pair, a: Allocator) vfs.Error!?Decoded {
        const s = (try p.load(a)).slot;
        var d = s[newestOf(s)] orelse return null;
        d.alone = s[0] == null or s[1] == null;
        return d;
    }

    fn newestOf(s: [2]?Decoded) usize {
        return if (s[0] == null) 1 else if (s[1] == null) 0 else @intFromBool(s[1].?.seq > s[0].?.seq);
    }

    /// When this returns, what `read` returns survives a power cut. A writer that was ended before its
    /// flush leaves a value that can be read and may yet be lost, and then the other one is all there is.
    pub fn settle(p: Pair, a: Allocator) vfs.Error!void {
        return p.flush(a, try p.load(a));
    }

    fn flush(p: Pair, a: Allocator, both: Both) vfs.Error!void {
        const i = newestOf(both.slot);
        if (both.slot[i] == null) return;
        const h = try p.fs.openWrite(try p.file(a, i));
        defer p.fs.close(h);
        try p.fs.sync(h);
        // Its name too: the first writing makes it, and so does one after the file was lost.
        try p.fs.syncDir(vfs.parentOf(p.path));
    }

    /// When this returns, the new value survives a power cut; when it fails, the old one does or
    /// the new one does.
    pub fn write(p: Pair, a: Allocator, payload: []const u8) vfs.Error!void {
        if (payload.len > p.max) return error.IoFailed;
        const both = try p.load(a);
        const s = both.slot;
        const newest = newestOf(s);
        try p.flush(a, both);
        const seq = if (s[newest]) |v| v.seq + 1 else 1;
        const i = 1 - newest;
        const out = try a.alloc(u8, @max(header_len + payload.len, p.fixed));
        encode(out, seq, payload);
        const name = try p.file(a, i);
        const h = if (both.there[i]) try p.fs.openWrite(name) else try p.fs.createNew(name, 0o644);
        defer p.fs.close(h);
        try p.fs.write(h, 0, out);
        try p.fs.sync(h);
        if (!both.there[i]) try p.fs.syncDir(vfs.parentOf(p.path));
    }
};
