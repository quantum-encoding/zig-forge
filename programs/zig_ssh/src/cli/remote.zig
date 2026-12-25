//! Files on the other machine, over SFTP: single requests, and whole files and directories.

const std = @import("std");
const ssh = @import("zig_ssh");
const login = @import("login.zig");
const sftp = ssh.sftp;
const system = ssh.system;
const shown = ssh.text.shown;
const say = login.say;
const fail = login.fail;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The server said no: `Remote.why` has the reason.
pub const Refused = error{Refused};

/// Requests under way for one file.
const in_flight = 32;
const max_depth = 64;

pub const Remote = struct {
    c: *login.Connection,
    gpa: Allocator,
    io: Io,
    id: ssh.channels.Id,
    client: sftp.Client = .{},
    /// From the server and not looked at yet: `in[in_at..]`.
    in: std.ArrayList(u8) = .empty,
    in_at: usize = 0,
    out: std.ArrayList(u8) = .empty,
    message: [1024 + 2 * 4096 + sftp.max_data]u8 = undefined,
    reason: [200]u8 = undefined,
    reason_len: usize = 0,

    pub fn open(c: *login.Connection) !*Remote {
        const ch = &c.client.channels;
        const t = &c.client.t;
        const r = try c.gpa.create(Remote);
        r.* = .{ .c = c, .gpa = c.gpa, .io = c.io, .id = undefined };
        errdefer r.close();
        r.id = try ch.openSession(t);
        while (true) switch (try c.wait()) {
            .channel => |e| switch (e) {
                .opened => try ch.send(t, r.id, .{ .subsystem = "sftp" }),
                .open_failed => |f| return fail("the server opens no session: {f}", .{shown(f.text)}),
                .reply => |a| if (a.ok) break else return fail("the server has no SFTP", .{}),
                .closed => return fail("the server has no SFTP", .{}),
                else => {},
            },
            .disconnect => |d| return fail("the server ended the connection: {f}", .{shown(d.text)}),
            else => {},
        };
        try r.out.appendSlice(r.gpa, &sftp.client_hello);
        if (try r.event() != .ready) return error.Unexpected;
        return r;
    }

    pub fn close(r: *Remote) void {
        r.client.deinit(r.gpa);
        r.in.deinit(r.gpa);
        r.out.deinit(r.gpa);
        r.gpa.destroy(r);
    }

    /// Why the last request was refused.
    pub fn why(r: *const Remote) []const u8 {
        return r.reason[0..r.reason_len];
    }

    fn event(r: *Remote) !sftp.Client.Event {
        const c = r.c;
        const ch = &c.client.channels;
        const t = &c.client.t;
        while (true) {
            var unread: []const u8 = r.in.items[r.in_at..];
            const before = unread.len;
            const e = r.client.next(r.gpa, &unread) catch |e| return fail("the server's SFTP makes no sense: {t}", .{e});
            const used = before - unread.len;
            r.in_at += used;
            try ch.consumed(t, r.id, used);
            if (e) |found| return found;
            r.in.clearRetainingCapacity();
            r.in_at = 0;

            while (c.client.next() catch |x| return c.broken(x)) |x| switch (x) {
                .channel => |y| switch (y) {
                    .data => |d| try r.in.appendSlice(r.gpa, d.bytes),
                    .extended_data => |d| {
                        say("{f}", .{ssh.text.shownLines(std.mem.trimEnd(u8, d.bytes, "\r\n"))});
                        try ch.consumed(t, r.id, d.bytes.len);
                    },
                    .request => try ch.reply(t, r.id, true),
                    .eof, .closed => return fail("the server ended SFTP", .{}),
                    else => {},
                },
                .disconnect => |d| return fail("the server ended the connection: {f}", .{shown(d.text)}),
                else => {},
            };
            if (r.in.items.len != 0) continue;
            if (r.out.items.len != 0) {
                const n = try ch.write(t, r.id, r.out.items);
                r.out.replaceRangeAssumeCapacity(0, n, &.{});
            }
            var p: system.Poll = .{};
            const i = p.add(c.fd(), true, t.pendingOutput().len != 0);
            try p.wait(-1);
            try c.move(&p, i);
        }
    }

    fn send(r: *Remote, request: sftp.Request) !u32 {
        const m = r.client.request(&r.message, request) catch |e| switch (e) {
            error.MessageTooLong => return r.refuse("the name is too long", .{}),
            else => return e,
        };
        try r.out.appendSlice(r.gpa, m.bytes);
        return m.id;
    }

    fn answer(r: *Remote) !sftp.Answer {
        return switch (try r.event()) {
            .ready => fail("the server's SFTP makes no sense", .{}),
            .answer => |a| a,
        };
    }

    fn refuse(r: *Remote, comptime format: []const u8, args: anytype) Refused {
        const text = std.fmt.bufPrint(&r.reason, format, args) catch &r.reason;
        r.reason_len = text.len;
        return error.Refused;
    }

    fn refusal(r: *Remote, reply: sftp.Reply) anyerror {
        if (reply != .status) return fail("the server's SFTP makes no sense", .{});
        return switch (reply.status.code) {
            .no_such_file => r.refuse("no such file or directory", .{}),
            .permission_denied => r.refuse("permission denied", .{}),
            .op_unsupported => r.refuse("the server cannot do that", .{}),
            .eof => r.refuse("end of file", .{}),
            else => r.refuse("{f}", .{shown(if (reply.status.text.len != 0) reply.status.text[0..@min(reply.status.text.len, 40)] else "failure")}),
        };
    }

    /// For requests one at a time. What it returns is valid until the next one.
    fn ask(r: *Remote, request: sftp.Request, comptime want: std.meta.Tag(sftp.Reply)) !@FieldType(sftp.Reply, @tagName(want)) {
        _ = try r.send(request);
        const a = try r.answer();
        if (a.reply != want) return r.refusal(a.reply);
        return @field(a.reply, @tagName(want));
    }

    /// A request that is answered by yes or no.
    pub fn do(r: *Remote, request: sftp.Request) !void {
        const s = try r.ask(request, .status);
        if (s.code != .ok) return r.refusal(.{ .status = s });
    }

    pub fn stat(r: *Remote, path: []const u8) !sftp.Attrs {
        return r.ask(.{ .stat = path }, .attrs);
    }

    pub fn lstat(r: *Remote, path: []const u8) !sftp.Attrs {
        return r.ask(.{ .lstat = path }, .attrs);
    }

    pub fn realPath(r: *Remote, arena: Allocator, path: []const u8) ![]const u8 {
        var names = try r.ask(.{ .realpath = path }, .names);
        const name = names.next() orelse return r.refuse("no answer", .{});
        return arena.dupe(u8, name.name);
    }

    const Handle = struct {
        buf: [sftp.max_handle]u8,
        len: usize,

        fn get(h: *const Handle) []const u8 {
            return h.buf[0..h.len];
        }
    };

    fn openHandle(r: *Remote, request: sftp.Request) !Handle {
        const got = try r.ask(request, .handle);
        var h: Handle = .{ .buf = undefined, .len = got.len };
        @memcpy(h.buf[0..got.len], got);
        return h;
    }

    pub const Entry = struct { name: []const u8, attrs: sftp.Attrs };

    /// What is in a directory, in order, but for itself and the one above. Names that are no
    /// names are an error: they would lead elsewhere.
    pub fn list(r: *Remote, arena: Allocator, path: []const u8) ![]Entry {
        const h = try r.openHandle(.{ .opendir = path });
        defer r.do(.{ .close = h.get() }) catch {};
        var out: std.ArrayList(Entry) = .empty;
        while (true) {
            _ = try r.send(.{ .readdir = h.get() });
            const a = try r.answer();
            switch (a.reply) {
                .names => |n| {
                    var names = n;
                    if (names.left == 0) return r.refuse("an empty answer", .{});
                    while (names.next()) |name| {
                        if (std.mem.eql(u8, name.name, ".") or std.mem.eql(u8, name.name, "..")) continue;
                        if (!sftp.isPlainName(name.name)) return fail("STOP: the server sends a name that is a path: {f}", .{shown(name.name)});
                        if (out.items.len == 1 << 20) return r.refuse("too many files", .{});
                        try out.append(arena, .{ .name = try arena.dupe(u8, name.name), .attrs = name.attrs });
                    }
                },
                .status => |s| if (s.code == .eof) break else return r.refusal(a.reply),
                else => return r.refusal(a.reply),
            }
        }
        std.mem.sort(Entry, out.items, {}, struct {
            fn less(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        return out.items;
    }

    // ---- whole files ----

    const Piece = struct { id: u32, offset: u64, len: u32 };

    const Pieces = struct {
        list: [in_flight]Piece = undefined,
        len: usize = 0,

        fn add(p: *Pieces, piece: Piece) void {
            p.list[p.len] = piece;
            p.len += 1;
        }

        fn take(p: *Pieces, id: u32) ?Piece {
            for (p.list[0..p.len], 0..) |x, i| if (x.id == id) {
                p.len -= 1;
                p.list[i] = p.list[p.len];
                return x;
            };
            return null;
        }
    };

    /// After an error in the middle: the answers that are still to come are of no interest.
    fn drain(r: *Remote, pieces: *Pieces) !void {
        while (pieces.len != 0) _ = pieces.take((try r.answer()).id);
    }

    fn download(r: *Remote, h: *const Handle, file: Io.File, progress: *Progress) !void {
        var pieces: Pieces = .{};
        r.downloadPieces(h, file, progress, &pieces) catch |e| {
            if (e != error.Told) try r.drain(&pieces);
            return e;
        };
    }

    fn downloadPieces(r: *Remote, h: *const Handle, file: Io.File, progress: *Progress, pieces: *Pieces) !void {
        var offset: u64 = 0;
        // Where the server says the file ends, and how far there was data.
        var end: ?u64 = null;
        var high: u64 = 0;
        while (true) {
            while (end == null and pieces.len < in_flight) {
                const id = try r.send(.{ .read = .{ .handle = h.get(), .offset = offset, .len = sftp.max_data } });
                pieces.add(.{ .id = id, .offset = offset, .len = sftp.max_data });
                offset += sftp.max_data;
            }
            if (pieces.len == 0) break;
            const a = try r.answer();
            const piece = pieces.take(a.id) orelse return error.Unexpected;
            switch (a.reply) {
                .data => |bytes| {
                    if (bytes.len == 0 or bytes.len > piece.len) return fail("the server's SFTP makes no sense", .{});
                    try file.writePositionalAll(r.io, bytes, piece.offset);
                    high = @max(high, piece.offset + bytes.len);
                    progress.add(bytes.len);
                    if (bytes.len < piece.len) {
                        // The rest, or the word that there is none.
                        const rest: Piece = .{ .id = undefined, .offset = piece.offset + bytes.len, .len = piece.len - @as(u32, @intCast(bytes.len)) };
                        const id = try r.send(.{ .read = .{ .handle = h.get(), .offset = rest.offset, .len = rest.len } });
                        pieces.add(.{ .id = id, .offset = rest.offset, .len = rest.len });
                    }
                },
                .status => |s| if (s.code == .eof) {
                    end = @min(end orelse piece.offset, piece.offset);
                } else return r.refusal(a.reply),
                else => return r.refusal(a.reply),
            }
        }
        if (high != end.?) return r.refuse("the file changed while it was read", .{});
    }

    fn upload(r: *Remote, h: *const Handle, file: Io.File, progress: *Progress) !void {
        var pieces: Pieces = .{};
        r.uploadPieces(h, file, progress, &pieces) catch |e| {
            if (e != error.Told) try r.drain(&pieces);
            return e;
        };
    }

    fn uploadPieces(r: *Remote, h: *const Handle, file: Io.File, progress: *Progress, pieces: *Pieces) !void {
        var offset: u64 = 0;
        var ended = false;
        while (true) {
            while (!ended and pieces.len < in_flight) {
                var buf: [sftp.max_data]u8 = undefined;
                const n = try file.readPositionalAll(r.io, &buf, offset);
                ended = n < buf.len;
                if (n == 0) break;
                const id = try r.send(.{ .write = .{ .handle = h.get(), .offset = offset, .data = buf[0..n] } });
                pieces.add(.{ .id = id, .offset = offset, .len = @intCast(n) });
                offset += n;
            }
            if (pieces.len == 0) return;
            const a = try r.answer();
            const piece = pieces.take(a.id) orelse return error.Unexpected;
            if (a.reply != .status or a.reply.status.code != .ok) return r.refusal(a.reply);
            progress.add(piece.len);
        }
    }

    // ---- copies ----

    pub const Options = struct {
        recursive: bool = false,
        /// Times, and all permissions but set-user-id and the like.
        preserve: bool = false,
        quiet: bool = false,
    };

    /// Says what went wrong with one file, and goes on: false. An error is the end of the connection.
    fn failed(r: *Remote, e: anyerror, path: []const u8) error{ Told, OutOfMemory }!bool {
        switch (e) {
            error.Told => return error.Told,
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => say("{f}: {s}", .{ shown(path), r.why() }),
            else => say("{f}: {t}", .{ shown(path), e }),
        }
        return false;
    }

    /// False if something was not copied, which has been said.
    pub fn get(r: *Remote, from: []const u8, to: []const u8, o: Options) !bool {
        const attrs = r.stat(from) catch |e| return r.failed(e, from);
        return r.getTree(from, to, attrs, o, 0);
    }

    fn getTree(r: *Remote, from: []const u8, to: []const u8, attrs: sftp.Attrs, o: Options, depth: u32) error{ Told, OutOfMemory }!bool {
        switch (attrs.kind()) {
            .directory => {
                if (!o.recursive) {
                    say("{f}: is a directory (-r copies it)", .{shown(from)});
                    return false;
                }
                return r.getDirectory(from, to, attrs, o, depth) catch |e| r.failed(e, from);
            },
            .file, .unknown => {
                r.getFile(from, to, attrs, o) catch |e| return r.failed(e, from);
                return true;
            },
            .link, .other => {
                say("{f}: is not a file", .{shown(from)});
                return false;
            },
        }
    }

    fn getDirectory(r: *Remote, from: []const u8, to: []const u8, attrs: sftp.Attrs, o: Options, depth: u32) !bool {
        if (depth == max_depth) return r.refuse("too many directories in each other", .{});
        var arena_state: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const cwd = Io.Dir.cwd();
        const entries = try r.list(arena, from);
        cwd.createDir(r.io, to, .fromMode(0o777)) catch |e| switch (e) {
            error.PathAlreadyExists => if ((try cwd.statFile(r.io, to, .{})).kind != .directory) return error.NotDir,
            else => return e,
        };
        var all = true;
        for (entries) |entry| {
            const path = try std.fs.path.join(arena, &.{ from, entry.name });
            // Links are followed; the depth ends those that lead round in a circle.
            const its = if (entry.attrs.kind() == .link or entry.attrs.kind() == .unknown) r.stat(path) catch |e| {
                all = try r.failed(e, path);
                continue;
            } else entry.attrs;
            if (!try r.getTree(path, try std.fs.path.join(arena, &.{ to, entry.name }), its, o, depth + 1)) all = false;
        }
        if (o.preserve) {
            if (attrs.permissions) |m| try cwd.setFilePermissions(r.io, to, .fromMode(@intCast(m & 0o777)), .{});
            if (attrs.times) |t| try cwd.setTimestamps(r.io, to, .{ .access_timestamp = stamp(t.access), .modify_timestamp = stamp(t.modification) });
        }
        return all;
    }

    fn getFile(r: *Remote, from: []const u8, to: []const u8, attrs: sftp.Attrs, o: Options) !void {
        const h = try r.openHandle(.{ .open = .{ .path = from, .flags = .{ .read = true } } });
        defer r.do(.{ .close = h.get() }) catch {};
        const mode = (attrs.permissions orelse 0o666) & 0o777;
        // Writable for us until it is written.
        const fd = try std.posix.openat(std.posix.AT.FDCWD, to, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @intCast(mode | 0o200));
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(r.io);
        var progress: Progress = .init(from, attrs.size, o.quiet);
        defer progress.end();
        try r.download(&h, file, &progress);
        if (o.preserve) {
            if (attrs.permissions != null) try file.setPermissions(r.io, .fromMode(@intCast(mode)));
            if (attrs.times) |t| try file.setTimestamps(r.io, .{ .access_timestamp = stamp(t.access), .modify_timestamp = stamp(t.modification) });
        }
    }

    /// As `get`, the other way.
    pub fn put(r: *Remote, from: []const u8, to: []const u8, o: Options) !bool {
        return r.putTree(from, to, o, 0);
    }

    fn putTree(r: *Remote, from: []const u8, to: []const u8, o: Options, depth: u32) error{ Told, OutOfMemory }!bool {
        const path = r.gpa.dupeSentinel(u8, from, 0) catch return error.OutOfMemory;
        defer r.gpa.free(path);
        const st = system.stat(std.posix.AT.FDCWD, path, true) catch |e| return r.failed(e, from);
        switch (st.mode & 0o170000) {
            0o040000 => {
                if (!o.recursive) {
                    say("{f}: is a directory (-r copies it)", .{shown(from)});
                    return false;
                }
                return r.putDirectory(from, to, st, o, depth) catch |e| r.failed(e, from);
            },
            0o100000 => {
                r.putFile(from, to, st, o) catch |e| return r.failed(e, from);
                return true;
            },
            else => {
                say("{f}: is not a file", .{shown(from)});
                return false;
            },
        }
    }

    fn timesOf(st: system.FileStat) sftp.Attrs {
        return .{ .permissions = st.mode & 0o777, .times = .{ .access = seconds(st.accessed), .modification = seconds(st.modified) } };
    }

    fn putDirectory(r: *Remote, from: []const u8, to: []const u8, st: system.FileStat, o: Options, depth: u32) !bool {
        if (depth == max_depth) return r.refuse("too many directories in each other", .{});
        r.do(.{ .mkdir = .{ .path = to } }) catch |e| {
            if (e != error.Refused) return e;
            // Most servers do not say that it is there already.
            const there = r.stat(to) catch |x| return if (x == error.Refused) r.refuse("cannot make the directory", .{}) else x;
            if (there.kind() != .directory) return r.refuse("{f} is not a directory", .{shown(to[0..@min(to.len, 40)])});
        };
        var arena_state: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var dir = try Io.Dir.cwd().openDir(r.io, from, .{ .iterate = true });
        defer dir.close(r.io);
        var it = dir.iterate();
        var all = true;
        while (try it.next(r.io)) |entry| {
            if (!try r.putTree(try std.fs.path.join(arena, &.{ from, entry.name }), try std.fs.path.join(arena, &.{ to, entry.name }), o, depth + 1)) all = false;
        }
        if (o.preserve) try r.do(.{ .setstat = .{ .path = to, .attrs = timesOf(st) } });
        return all;
    }

    fn putFile(r: *Remote, from: []const u8, to: []const u8, st: system.FileStat, o: Options) !void {
        const file = try Io.Dir.cwd().openFile(r.io, from, .{});
        defer file.close(r.io);
        const h = try r.openHandle(.{ .open = .{
            .path = to,
            .flags = .{ .write = true, .creat = true, .trunc = true },
            .attrs = .{ .permissions = st.mode & 0o777 | 0o200 },
        } });
        {
            errdefer r.do(.{ .close = h.get() }) catch {};
            var progress: Progress = .init(from, st.size, o.quiet);
            defer progress.end();
            try r.upload(&h, file, &progress);
            if (o.preserve) try r.do(.{ .fsetstat = .{ .handle = h.get(), .attrs = timesOf(st) } });
        }
        // A full disk may show only here.
        try r.do(.{ .close = h.get() });
    }

    /// Paths there that a pattern in the last part stands for; the path itself if it is none, or
    /// if there is a file of that name.
    pub fn expand(r: *Remote, arena: Allocator, path: []const u8) ![]const []const u8 {
        const base = std.fs.path.basename(path);
        const itself = try arena.dupe([]const u8, &.{path});
        if (std.mem.indexOfAny(u8, base, "*?") == null) return itself;
        if (r.lstat(path)) |_| return itself else |e| if (e != error.Refused) return e;
        const dir = std.fs.path.dirname(path);
        var out: std.ArrayList([]const u8) = .empty;
        for (try r.list(arena, dir orelse ".")) |entry| {
            if (entry.name[0] == '.' and base[0] != '.') continue;
            if (!ssh.text.globMatches(base, entry.name, .exact)) continue;
            try out.append(arena, if (dir) |d| try std.fs.path.join(arena, &.{ d, entry.name }) else entry.name);
        }
        if (out.items.len == 0) return r.refuse("no such file or directory", .{});
        return out.items;
    }
};

fn stamp(t: u32) Io.File.SetTimestamp {
    return .{ .new = .{ .nanoseconds = @as(i96, t) * std.time.ns_per_s } };
}

fn seconds(t: i64) u32 {
    return @intCast(std.math.clamp(t, 0, std.math.maxInt(u32)));
}

/// A line on a terminal that says how far a file is.
const Progress = struct {
    name: []const u8,
    size: ?u64,
    done: u64 = 0,
    show: bool,
    last: u64 = 0,

    fn init(name: []const u8, size: ?u64, quiet: bool) Progress {
        return .{ .name = std.fs.path.basename(name), .size = size, .show = !quiet and system.isTerminal(2) };
    }

    fn add(p: *Progress, n: usize) void {
        p.done += n;
        if (!p.show) return;
        const now = system.milliseconds();
        if (now - p.last < 200) return;
        p.last = now;
        p.print();
    }

    fn print(p: *const Progress) void {
        var buf: [400]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        const name = p.name[0..@min(p.name.len, 50)];
        w.print("\r{f}  {Bi:.1}", .{ shown(name), p.done }) catch return;
        if (p.size) |size| if (size != 0) w.print("  {d}%", .{@min(100, @as(u128, p.done) * 100 / size)}) catch return;
        w.writeAll("\x1b[K") catch return;
        system.writeAll(2, w.buffered()) catch return;
    }

    fn end(p: *Progress) void {
        if (!p.show) return;
        p.print();
        system.writeAll(2, "\n") catch return;
    }
};
