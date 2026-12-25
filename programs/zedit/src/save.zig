//! Writing a file so that no crash, full disk or lost permission costs the user their text.
//!
//! The usual way: write a new file beside the old one, give it the old one's owner, mode and
//! attributes, make its bytes durable, rename it over the old name, and make the rename
//! durable. At every moment the name leads to all of the old text or all of the new.
//!
//! Where that cannot work (the directory cannot be written, the file has other hard links, its
//! owner could not be kept, the name is a mount point) the file is written in place, after a
//! full copy of the new text is durable in the recovery directory. A crash in the middle then
//! leaves a damaged file and a good copy, which the next start offers.
//!
//! Symbolic links are followed, never replaced.

const std = @import("std");
const fs_mod = @import("fs.zig");
const text_mod = @import("text.zig");

const Fs = fs_mod.Fs;
const Text = text_mod.Text;
pub const Hash = std.hash.XxHash3;

pub const Error = fs_mod.Error || error{
    /// The path is a directory, a device, a pipe or a socket.
    NotRegular,
    /// The file is not the one that was read, or exists when it should not.
    ChangedOnDisk,
    /// Only writing in place would work, and no copy could be made first.
    NoSafeWay,
    /// Writing in place failed part way: the file is damaged; the copy is good.
    Damaged,
};

/// Keeps the whole new text somewhere durable while a file is written in place.
pub const Backup = struct {
    ctx: *anyopaque,
    /// Must not return before the copy is durable.
    keep: *const fn (*anyopaque, text: *const Text) fs_mod.Error!void,
    /// The file is written and durable; the copy can go.
    drop: *const fn (*anyopaque) void,
};

pub const Request = struct {
    path: []const u8,
    text: *const Text,
    /// What the file was when last read or written; null for one that did not exist.
    expect: ?fs_mod.Identity,
    /// Write whatever is there now. The user was asked.
    overwrite: bool = false,
    /// Write in place even with no copy. The user was asked.
    without_backup: bool = false,
    /// Permissions of a new file.
    new_mode: u16 = 0o644,
    /// Random, for the temporary name.
    nonce: u64,
    backup: ?Backup = null,
    /// Told the hash and size just before the file changes.
    ctx: ?*anyopaque = null,
    beforeCommit: ?*const fn (*anyopaque, hash: u64, size: u64) void = null,
};

pub const Result = struct {
    identity: fs_mod.Identity,
    hash: u64,
    how: enum { renamed, in_place },
    /// The directory could not be made durable: after a power cut the old text may be back.
    dir_synced: bool,
};

const buffer_size = 1 << 16;

/// Write `text` from `from` to `to` in large pieces, at `base` plus the same offsets of `h`.
pub fn writeRange(f: Fs, h: fs_mod.Handle, base: u64, text: *const Text, from: u64, to: u64, hash: ?*Hash) fs_mod.Error!void {
    var buf: [buffer_size]u8 = undefined;
    var r = text.reader(from);
    var held: usize = 0;
    var at = base + from;
    while (r.off < to) {
        var s = r.slice();
        s = s[0..@intCast(@min(s.len, to - r.off))];
        r.off += s.len;
        if (hash) |x| x.update(s);
        if (held + s.len > buf.len) {
            try f.writeAll(h, at, buf[0..held]);
            at += held;
            held = 0;
        }
        if (s.len >= buf.len / 2) {
            // `held` may still have bytes that go first.
            try f.writeAll(h, at, buf[0..held]);
            at += held;
            held = 0;
            try f.writeAll(h, at, s);
            at += s.len;
        } else {
            @memcpy(buf[held..][0..s.len], s);
            held += s.len;
        }
    }
    try f.writeAll(h, at, buf[0..held]);
}

pub fn hashText(text: *const Text) u64 {
    var x = Hash.init(0);
    var r = text.reader(0);
    while (true) {
        const s = r.slice();
        if (s.len == 0) break;
        x.update(s);
        r.off += s.len;
    }
    return x.final();
}

/// Write all of `text` to a new open file and make it durable.
pub fn writeNew(f: Fs, h: fs_mod.Handle, text: *const Text, hash: ?*Hash) fs_mod.Error!void {
    try writeRange(f, h, 0, text, 0, text.len(), hash);
    try f.sync(h);
}

pub fn save(f: Fs, req: Request) Error!Result {
    var path_buf: [fs_mod.max_path]u8 = undefined;
    const path = try fs_mod.resolve(f, req.path, &path_buf);
    const old = try current(f, path);
    if (old) |s| if (s.kind != .file) return error.NotRegular;
    if (!req.overwrite) try unchanged(old, req.expect);

    if (old) |s| {
        if (s.nlink > 1) return inPlace(f, req, path, s);
    }
    return replace(f, req, path, old) catch |e| switch (e) {
        error.CannotReplace => if (old) |s| inPlace(f, req, path, s) else error.AccessDenied,
        else => |other| other,
    };
}

fn current(f: Fs, path: []const u8) fs_mod.Error!?fs_mod.Stat {
    return f.stat(path) catch |e| switch (e) {
        error.NotFound => null,
        else => e,
    };
}

fn unchanged(now: ?fs_mod.Stat, expect: ?fs_mod.Identity) error{ChangedOnDisk}!void {
    const s = now orelse {
        // Deleted since: writing it again loses nothing.
        return;
    };
    const want = expect orelse return error.ChangedOnDisk;
    if (!want.eql(s.identity())) return error.ChangedOnDisk;
}

fn sameFile(a: ?fs_mod.Stat, b: ?fs_mod.Stat) bool {
    if (a == null or b == null) return a == null and b == null;
    return a.?.identity().eql(b.?.identity());
}

fn tempName(buf: *[fs_mod.max_path]u8, path: []const u8, nonce: u64) fs_mod.Error![]u8 {
    const base = fs_mod.baseName(path);
    var name: [255]u8 = undefined;
    // A long name is cut so that ours fits in 255 bytes.
    const keep = base[0..@min(base.len, 200)];
    const n = std.fmt.bufPrint(&name, ".{s}.zedit-{x:0>16}", .{ keep, nonce }) catch return error.NameTooLong;
    return fs_mod.join(buf, fs_mod.dirName(path), n);
}

fn replace(f: Fs, req: Request, path: []const u8, old: ?fs_mod.Stat) (Error || error{CannotReplace})!Result {
    var temp_buf: [fs_mod.max_path]u8 = undefined;
    var temp: []u8 = undefined;
    var h: fs_mod.Handle = undefined;
    var tries: u64 = 0;
    while (true) : (tries += 1) {
        temp = try tempName(&temp_buf, path, req.nonce +% tries);
        h = f.open(temp, .create_new, 0o600) catch |e| switch (e) {
            error.Exists => if (tries < 16) continue else return e,
            error.AccessDenied, error.ReadOnly => return error.CannotReplace,
            else => return e,
        };
        break;
    }
    var opened = true;
    errdefer {
        if (opened) f.close(h) catch {};
        f.unlink(temp) catch {};
    }

    var hash = Hash.init(0);
    try writeRange(f, h, 0, req.text, 0, req.text.len(), &hash);
    if (old) |s| {
        const mine = try f.statHandle(h);
        if (mine.uid != s.uid or mine.gid != s.gid) {
            f.chown(h, s.uid, s.gid) catch return error.CannotReplace;
        }
        f.copyAttributes(path, h) catch return error.CannotReplace;
        // After the owner: changing that clears the set-id bits.
        f.chmod(h, s.mode) catch return error.CannotReplace;
    } else {
        try f.chmod(h, req.new_mode);
    }
    try f.sync(h);
    const done = try f.statHandle(h);
    opened = false;
    try f.close(h);

    // Somebody may have written the file while we wrote ours.
    if (!sameFile(old, try current(f, path))) return error.ChangedOnDisk;
    const sum = hash.final();
    if (req.beforeCommit) |cb| cb(req.ctx.?, sum, req.text.len());
    f.rename(temp, path) catch |e| switch (e) {
        // A mount point, or a sticky directory with somebody else's file.
        error.Busy, error.AccessDenied => return error.CannotReplace,
        else => return e,
    };
    const synced = if (f.syncDir(fs_mod.dirName(path))) true else |_| false;
    return .{ .identity = done.identity(), .hash = sum, .how = .renamed, .dir_synced = synced };
}

fn inPlace(f: Fs, req: Request, path: []const u8, old: fs_mod.Stat) Error!Result {
    const h = try f.open(path, .write_existing, 0);
    var opened = true;
    defer if (opened) f.close(h) catch {};
    // The name may lead elsewhere by now.
    const at_open = try f.statHandle(h);
    if (!at_open.identity().eql(old.identity())) return error.ChangedOnDisk;

    const n = req.text.len();
    if (req.backup) |b| {
        b.keep(b.ctx, req.text) catch |e| if (!req.without_backup) {
            return if (e == error.NoSpace) e else error.NoSafeWay;
        };
    } else if (!req.without_backup) return error.NoSafeWay;
    const sum = hashText(req.text);
    if (req.beforeCommit) |cb| cb(req.ctx.?, sum, n);

    // The part past the old end first: if there is no room for it, the old text is whole.
    if (n > old.size) {
        const grown = blk: {
            writeRange(f, h, 0, req.text, old.size, n, null) catch |e| break :blk e;
            f.sync(h) catch |e| break :blk e;
        };
        grown catch |e| {
            f.truncate(h, old.size) catch return error.Damaged;
            if (req.backup) |b| b.drop(b.ctx);
            return e;
        };
    }
    writeRange(f, h, 0, req.text, 0, @min(n, old.size), null) catch return error.Damaged;
    if (n < old.size) f.truncate(h, n) catch return error.Damaged;
    f.sync(h) catch return error.Damaged;
    const done = f.statHandle(h) catch return error.Damaged;
    opened = false;
    f.close(h) catch return error.Damaged;
    if (req.backup) |b| b.drop(b.ctx);
    return .{ .identity = done.identity(), .hash = sum, .how = .in_place, .dir_synced = true };
}
