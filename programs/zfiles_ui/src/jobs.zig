//! What is done to files, one step after another, in a process of its own, as the window goes on
//! meanwhile. A job that is stopped gives up the copy it is at and removes that. `mv`, told to end,
//! does the same as long as it has not begun to remove the original, and else finishes.
//!
//! Three rules hold whatever fails, and wherever it is stopped:
//! - Nothing is ever replaced. A file goes to its name by a rename that fails if the name is taken;
//!   where the user wants another replaced, that one goes to the trash first.
//! - A copy has its name only when it is whole and on the disk. Until then it is a hidden file
//!   beside its place, which is removed if the job does not end well.
//! - The original goes only by that same rename, or by `mv`, which compares before it removes.
//!
//! Copying, and moving and removing across file systems, is for the system's own `cp`, `mv` and
//! `rm`. Symbolic links are taken as links throughout, never followed.

const std = @import("std");
const names = @import("names.zig");
const trash = @import("trash.zig");

pub const Fault = error{ Exists, NotThere, NotAllowed, ReadOnly, DiskFull, DiskFailed, OtherDisk, IntoItself, NameTooLong, NoTrash, NoTools, Stopped, Failed, OutOfMemory };

/// The system, as jobs see it. Paths are absolute.
pub const Sys = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        /// Never replaces: `Exists`. On another file system: `OtherDisk`.
        rename: *const fn (*anyopaque, from: []const u8, to: []const u8) Fault!void,
        /// A new file with these bytes, on the disk when it returns. `Exists` if the name is taken. Nobody else
        /// can read a `private` one; the others are as the user's umask has it.
        create: *const fn (*anyopaque, path: []const u8, bytes: []const u8, private: bool) Fault!void,
        /// A new folder. `Exists` if the name is taken.
        makeDir: *const fn (*anyopaque, path: []const u8, private: bool) Fault!void,
        /// The first bytes of a file.
        read: *const fn (*anyopaque, path: []const u8, buf: []u8) Fault![]const u8,
        /// Remove a file. Not a folder.
        remove: *const fn (*anyopaque, path: []const u8) Fault!void,
        /// Whether there is anything of this name; true if that cannot be told.
        there: *const fn (*anyopaque, path: []const u8) bool,
        /// Everything under this path is on its disk when it returns.
        flush: *const fn (*anyopaque, path: []const u8) Fault!void,
        /// Run a program to its end. On failure its words are in `said`. If the job is to stop and
        /// `may_stop`, the program is ended: `Stopped`.
        run: *const fn (*anyopaque, argv: []const []const u8, may_stop: bool, said: *Text) Fault!void,
        /// Whether the job is to stop.
        stopping: *const fn (*anyopaque) bool,
    };
};

/// What a program said, cut if it says a lot.
pub const Text = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn slice(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
    pub fn add(t: *Text, s: []const u8) void {
        const n = @min(s.len, t.buf.len - t.len);
        @memcpy(t.buf[t.len..][0..n], s[0..n]);
        t.len += n;
    }
};

pub const Tools = struct { cp: []const u8, mv: []const u8, rm: []const u8 };

pub const Item = struct {
    /// Absolute, but for `make_dir` and `make_file`, where there is none.
    from: []const u8 = "",
    /// Absolute; none for `trash`, `restore` and `erase`.
    to: []const u8 = "",
    /// What is at `to` goes to the trash first.
    replace: bool = false,
};

pub const Kind = enum(u8) { copy, move, rename, make_dir, trash, restore, erase, make_file };

pub const Job = struct { kind: Kind, items: []const Item };

pub const Report = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque, Message) void,
};

pub const Message = union(enum) {
    /// Beginning with this item.
    begin: usize,
    /// This is being made, and has to go if the job is stopped now. "": it has its name.
    unfinished: []const u8,
    /// This item was not done, and why, for the user to read.
    failed: struct { item: usize, why: []const u8 },
};

pub const Runner = struct {
    sys: Sys,
    tools: Tools,
    report: Report,
    /// "$HOME/.local/share/Trash", or null where there is no home.
    trash_dir: ?[]const u8,
    /// Local time for trash records.
    when: []const u8,
    /// Tells this job's unfinished files from others'.
    tag: u32,
    said: Text = .{},
    arena: std.heap.ArenaAllocator,

    /// All of it: an item that cannot be done does not keep the next from it.
    pub fn work(r: *Runner, job: Job) void {
        for (job.items, 0..) |item, i| {
            defer _ = r.arena.reset(.retain_capacity);
            if (r.sys.vt.stopping(r.sys.ctx)) return;
            r.said.len = 0;
            r.tell(.{ .begin = i });
            r.one(job.kind, item, i) catch |e| {
                if (e == error.Stopped) return;
                var b: [1400]u8 = undefined;
                r.tell(.{ .failed = .{ .item = i, .why = explain(&b, e, r.said.slice()) } });
            };
        }
    }

    fn tell(r: *Runner, m: Message) void {
        r.report.f(r.report.ctx, m);
    }

    fn one(r: *Runner, kind: Kind, item: Item, i: usize) Fault!void {
        const s = r.sys;
        switch (kind) {
            .make_dir => try s.vt.makeDir(s.ctx, item.to, false),
            .make_file => try s.vt.create(s.ctx, item.to, "", false),
            .rename => try s.vt.rename(s.ctx, item.from, item.to),
            .trash => _ = try r.discard(item.from),
            .copy, .move => {
                if (names.within(item.to, item.from)) return error.IntoItself;
                const part = if (kind == .copy) try r.copyBeside(item, i) else null;
                errdefer if (part) |p| r.undo(p);
                const old = if (item.replace) r.discard(item.to) catch |e| switch (e) {
                    // It went by itself.
                    error.NotThere => null,
                    else => return e,
                } else null;
                r.arrive(part orelse item.from, item.to) catch |e| {
                    // What was to be replaced comes back, unless its place is taken by now.
                    if (old) |name| r.bringBack(name, item.to) catch {};
                    return e;
                };
                if (part != null) r.tell(.{ .unfinished = "" });
            },
            .restore => try r.restore(item.from),
            .erase => try r.erase(item.from),
        }
    }

    fn join(r: *Runner, dir: []const u8, name: []const u8) Fault![]u8 {
        return names.join(r.arena.allocator(), dir, name);
    }

    /// A whole copy of `item.from` in the folder of `item.to`, under a name of its own.
    fn copyBeside(r: *Runner, item: Item, i: usize) Fault![]const u8 {
        const s = r.sys;
        var b: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&b, ".unfinished-{x:0>8}-{d}", .{ r.tag, i }) catch return error.Failed;
        const part = try r.join(names.parent(item.to), name);
        r.tell(.{ .unfinished = part });
        s.vt.run(s.ctx, &.{ r.tools.cp, "-a", "-T", "--update=none-fail", "--", item.from, part }, true, &r.said) catch |e| {
            r.undo(part);
            return e;
        };
        s.vt.flush(s.ctx, part) catch |e| {
            r.undo(part);
            return e;
        };
        return part;
    }

    /// Remove a copy that is not to be. If even that fails there is no more to do than to have
    /// said what its name is.
    fn undo(r: *Runner, part: []const u8) void {
        var quiet: Text = .{};
        r.sys.vt.run(r.sys.ctx, &.{ r.tools.rm, "-r", "-f", "--one-file-system", "--", part }, false, &quiet) catch return;
        r.tell(.{ .unfinished = "" });
    }

    /// `from` gets the name `to`, on whatever disk that is, and never in place of another.
    fn arrive(r: *Runner, from: []const u8, to: []const u8) Fault!void {
        const s = r.sys;
        s.vt.rename(s.ctx, from, to) catch |e| switch (e) {
            error.OtherDisk => {
                // `mv` copies to a private name, flushes and compares that, renames it, and removes
                // the original last.
                try s.vt.run(s.ctx, &.{ r.tools.mv, "-T", "--update=none-fail", "--", from, to }, true, &r.said);
            },
            else => return e,
        };
    }

    /// Why there is no trash: the disk, or that it is not the user's to make.
    fn noTrash(e: Fault) Fault {
        return switch (e) {
            error.DiskFull, error.DiskFailed, error.ReadOnly, error.OutOfMemory => e,
            else => error.NoTrash,
        };
    }

    /// Into the trash; the name it has there.
    fn discard(r: *Runner, path: []const u8) Fault![]const u8 {
        const s = r.sys;
        const dir = r.trash_dir orelse return error.NoTrash;
        if (names.within(dir, path)) return error.IntoItself;
        // Each folder down to the trash. That one is there is no fault, nor that the ones on top are
        // not the user's to make; but one that could not be made is why the next has no place.
        var above: Fault = error.NotThere;
        var i: usize = 1;
        while (i <= dir.len) : (i += 1) if (i == dir.len or dir[i] == '/') s.vt.makeDir(s.ctx, dir[0..i], true) catch |e| {
            if (e == error.Exists) continue;
            if (i == dir.len) return noTrash(if (e == error.NotThere) above else e);
            if (e != error.NotThere) above = e;
        };
        const files = try r.join(dir, "files");
        const info = try r.join(dir, "info");
        for ([_][]const u8{ files, info }) |d| s.vt.makeDir(s.ctx, d, true) catch |e| if (e != error.Exists) return noTrash(e);
        var text: [trash.max_record]u8 = undefined;
        const record = trash.record(&text, path, r.when) catch return error.NameTooLong;
        const a = r.arena.allocator();
        var n: usize = 1;
        while (n < 10_000) : (n += 1) {
            var b: [names.max]u8 = undefined;
            var name = if (n == 1) names.base(path) else names.numbered(&b, names.base(path), n);
            // Its record's name is longer by the suffix.
            if (name.len + trash.suffix.len > names.max) name = try short(a, name, n) else name = try a.dupe(u8, name);
            const rec = try r.join(info, try std.fmt.allocPrint(a, "{s}" ++ trash.suffix, .{name}));
            // The record first: who has made it has the name.
            s.vt.create(s.ctx, rec, record, true) catch |e| if (e == error.Exists) continue else return e;
            const place = try r.join(files, name);
            r.arrive(path, place) catch |e| {
                // A file without a record has the name.
                if (e == error.Exists) {
                    s.vt.remove(s.ctx, rec) catch {};
                    continue;
                }
                // Across disks it may have arrived all the same, and only the original stayed: then
                // the record is needed.
                if (!s.vt.there(s.ctx, place)) s.vt.remove(s.ctx, rec) catch {};
                return e;
            };
            return name;
        }
        return error.Failed;
    }

    /// A name that leaves room for the suffix, cut between characters.
    fn short(a: std.mem.Allocator, name: []const u8, n: usize) Fault![]const u8 {
        var len = names.max - trash.suffix.len - 24;
        while (len > 0 and name[len] & 0xc0 == 0x80) len -= 1;
        return std.fmt.allocPrint(a, "{s} ({d})", .{ name[0..len], n });
    }

    fn recordOf(r: *Runner, name: []const u8) Fault![]const u8 {
        return std.fmt.allocPrint(r.arena.allocator(), "{s}/info/{s}" ++ trash.suffix, .{ r.trash_dir.?, name });
    }

    fn bringBack(r: *Runner, name: []const u8, to: []const u8) Fault!void {
        try r.arrive(try std.fmt.allocPrint(r.arena.allocator(), "{s}/files/{s}", .{ r.trash_dir.?, name }), to);
        r.sys.vt.remove(r.sys.ctx, try r.recordOf(name)) catch {};
    }

    /// The name in the trash of a path that is right in it.
    fn inTrash(r: *Runner, path: []const u8) Fault![]const u8 {
        const files = try r.join(r.trash_dir orelse return error.NoTrash, "files");
        if (!std.mem.eql(u8, names.parent(path), files)) return error.NotAllowed;
        return names.base(path);
    }

    fn restore(r: *Runner, path: []const u8) Fault!void {
        const name = try r.inTrash(path);
        const s = r.sys;
        var text: [trash.max_record]u8 = undefined;
        var b: [trash.max_path]u8 = undefined;
        const to = trash.origin(&b, try s.vt.read(s.ctx, try r.recordOf(name), &text)) orelse {
            r.said.add("There is no record of where it was.");
            return error.Failed;
        };
        try r.bringBack(name, to);
    }

    /// For good. Only what is in the trash.
    fn erase(r: *Runner, path: []const u8) Fault!void {
        const name = try r.inTrash(path);
        const s = r.sys;
        try s.vt.run(s.ctx, &.{ r.tools.rm, "-r", "-f", "--one-file-system", "--", path }, true, &r.said);
        // After the file: a record without one is only litter, the other way round it is lost.
        s.vt.remove(s.ctx, try r.recordOf(name)) catch |e| if (e != error.NotThere) return e;
    }
};

/// Why something was not done, in words for the user. `said` is what a program said of it.
pub fn explain(buf: []u8, e: Fault, said: []const u8) []const u8 {
    const words: []const u8 = switch (e) {
        error.Exists => "There is something of that name already.",
        error.NotThere => "It is no longer there.",
        error.NotAllowed => "You are not allowed to do that.",
        error.ReadOnly => "This disk cannot be written to.",
        error.DiskFull => "The disk is full.",
        error.DiskFailed => "The disk failed: it may be damaged or gone.",
        error.OtherDisk => "It is on another disk.",
        error.IntoItself => "A folder cannot go into itself.",
        error.NameTooLong => "The name is too long.",
        error.NoTrash => "There is no trash to put it in: a folder for it cannot be made in your home.",
        error.OutOfMemory => "There is not enough memory.",
        error.NoTools => "The programs that copy, move and remove files are not on this machine.",
        error.Stopped => "It was stopped.",
        error.Failed => return names.safe(buf, firstWords(said)),
    };
    return words;
}

/// A program's first line, without its own name before it.
fn firstWords(said: []const u8) []const u8 {
    var s = said[0 .. std.mem.indexOfScalar(u8, said, '\n') orelse said.len];
    if (std.mem.indexOf(u8, s, ": ")) |i| if (i > 0 and i < 12 and std.mem.indexOfScalar(u8, s[0..i], ' ') == null) {
        s = s[i + 2 ..];
    };
    return if (s.len == 0) "It failed, and nothing says why." else s;
}

/// The fault in what `cp`, `mv` or `rm` said, by the C library's words at the end of the line.
pub fn faultOf(said: []const u8) Fault {
    const line = std.mem.trimEnd(u8, said[0 .. std.mem.indexOfScalar(u8, said, '\n') orelse said.len], "\r ");
    // After the program's name, where no file's name can be.
    if (std.mem.indexOf(u8, line, ": ")) |i| if (std.mem.startsWith(u8, line[i + 2 ..], "not replacing ")) return error.Exists;
    const Pair = struct { []const u8, Fault };
    for ([_]Pair{
        .{ "No space left on device", error.DiskFull },
        .{ "Disk quota exceeded", error.DiskFull },
        .{ "Input/output error", error.DiskFailed },
        .{ "No such device", error.DiskFailed },
        .{ "No such device or address", error.DiskFailed },
        .{ "Read-only file system", error.ReadOnly },
        .{ "Permission denied", error.NotAllowed },
        .{ "Operation not permitted", error.NotAllowed },
        .{ "No such file or directory", error.NotThere },
        .{ "File name too long", error.NameTooLong },
    }) |p| if (std.mem.endsWith(u8, line, p[0]) and (line.len == p[0].len or std.mem.endsWith(u8, line[0 .. line.len - p[0].len], ": "))) return p[1];
    return error.Failed;
}
