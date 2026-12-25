//! The reader: prints the log, follows it, verifies it. Needs only read access to the directory.
const std = @import("std");
const zlog = @import("zlog");
const std_storage = @import("std_storage.zig");
const filter_mod = zlog.filter;
const render = zlog.render;
const Io = std.Io;
const Stream = zlog.entry.Stream;

const usage =
    \\usage: zlog [options]             print entries, oldest first
    \\       zlog verify [--expect HEAD]... check every entry and both hash chains
    \\       zlog head                  print each chain's last entry: number and value (a HEAD)
    \\       zlog boots                 list the boots in the log
    \\
    \\  --dir DIR             the log directory (default /var/log/zlog)
    \\  -u, --unit NAME       entries of this unit, as init or the kernel attests it
    \\  -t, --tag NAME        entries whose sender called itself this (anyone can)
    \\  --uid UID             entries sent by this user
    \\  -p, --priority LEVEL  this severe or worse: emerg alert crit err warning notice info debug, or 0-7
    \\  -k, --kernel          the kernel's own messages
    \\  --since T, --until T  by time recorded: 2026-12-25, "2026-12-25 08:00", an RFC 3339 time
    \\                        with zone, now, or an age such as 90s 15m 2h 3d; UTC
    \\  -b, --boot N|ID       0 is the newest boot, -1 the one before; or an id from `zlog boots`
    \\  -n, --lines N         only the last N (at most 100000)
    \\  -f, --follow          keep printing as entries arrive
    \\  -o, --output FORMAT   short (default), verbose, json
    \\
;

const Mode = enum { print, verify, head, boots };
const Output = enum { short, verbose, json };

const Config = struct {
    mode: Mode = .print,
    dir: []const u8 = "/var/log/zlog",
    filter: filter_mod.Filter = .{},
    boot: ?[]const u8 = null,
    lines: ?usize = null,
    follow: bool = false,
    output: Output = .short,
    /// By stream.
    expect: [2]?zlog.verify.Head = @splat(null),
};

const max_lines = 100_000;

fn parseArgs(c: *Config, it: *std.process.Args.Iterator, now: i64) error{Usage}!void {
    _ = it.next();
    var first = true;
    while (it.next()) |arg| {
        defer first = false;
        if (first and arg.len > 0 and arg[0] != '-') {
            c.mode = std.meta.stringToEnum(Mode, arg) orelse return error.Usage;
            continue;
        }
        const is = struct {
            arg: []const u8,
            fn one(s: @This(), names: []const []const u8) bool {
                for (names) |n| if (std.mem.eql(u8, s.arg, n)) return true;
                return false;
            }
        }{ .arg = arg };
        if (is.one(&.{ "-k", "--kernel" })) {
            c.filter.kernel_only = true;
            continue;
        }
        if (is.one(&.{ "-f", "--follow" })) {
            c.follow = true;
            continue;
        }
        const known = [_][]const u8{ "--dir", "-u", "--unit", "-t", "--tag", "--uid", "-p", "--priority", "--since", "--until", "-b", "--boot", "-n", "--lines", "-o", "--output", "--expect" };
        if (!is.one(&known)) return error.Usage;
        const v = it.next() orelse return error.Usage;
        if (is.one(&.{"--dir"})) {
            c.dir = v;
        } else if (is.one(&.{ "-u", "--unit" })) {
            c.filter.unit = v;
        } else if (is.one(&.{ "-t", "--tag" })) {
            c.filter.tag = v;
        } else if (is.one(&.{"--uid"})) {
            c.filter.uid = std.fmt.parseInt(u32, v, 10) catch return error.Usage;
        } else if (is.one(&.{ "-p", "--priority" })) {
            c.filter.severity = filter_mod.parseSeverity(v) orelse return error.Usage;
        } else if (is.one(&.{"--since"})) {
            c.filter.since = zlog.time.parseUser(v, now) catch return error.Usage;
        } else if (is.one(&.{"--until"})) {
            c.filter.until = zlog.time.parseUser(v, now) catch return error.Usage;
        } else if (is.one(&.{ "-b", "--boot" })) {
            c.boot = v;
        } else if (is.one(&.{ "-n", "--lines" })) {
            c.lines = std.fmt.parseInt(usize, v, 10) catch return error.Usage;
            if (c.lines.? > max_lines) return error.Usage;
        } else if (is.one(&.{ "-o", "--output" })) {
            c.output = std.meta.stringToEnum(Output, v) orelse return error.Usage;
        } else {
            const user = std.mem.startsWith(u8, v, user_prefix);
            c.expect[@intFromBool(user)] = parseHead(if (user) v[user_prefix.len..] else v) orelse return error.Usage;
        }
    }
    if ((c.expect[0] != null or c.expect[1] != null) and c.mode != .verify) return error.Usage;
}

const user_prefix = std_storage.user_dir ++ "/";

fn prefix(stream: Stream) []const u8 {
    return if (stream == .user) user_prefix else "";
}

/// `SEQ:HEX`, as `zlog head` prints it.
fn parseHead(s: []const u8) ?zlog.verify.Head {
    const colon = std.mem.findScalar(u8, s, ':') orelse return null;
    var h: zlog.verify.Head = .{ .seq = std.fmt.parseInt(u64, s[0..colon], 10) catch return null, .chain = undefined };
    if (s.len - colon - 1 != 64) return null;
    _ = std.fmt.hexToBytes(&h.chain, s[colon + 1 ..]) catch return null;
    return h;
}

const Boot = struct { id: [16]u8, first: i64, last: i64, entries: u64 };

/// One of the two logs, read from its oldest entry on.
const Source = struct {
    app: *App,
    stream: Stream,
    files: std_storage.DirStorage,
    ids_buf: [zlog.log.segments_cap]u64 = undefined,
    ids: []const u64 = &.{},
    /// Segments of `ids` begun.
    begun: usize = 0,
    reader: ?zlog.SegmentReader = null,
    current: ?Item = null,
    /// Number of the last entry read.
    last_seq: u64 = 0,
    /// Boots whose entries have been read, as far as a different one followed.
    passed: std.ArrayList([16]u8) = .empty,
    boot: ?[16]u8 = null,
    buf: [zlog.format.block_len]u8 = undefined,

    const Item = struct { entry: zlog.reader.Entry, view: zlog.entry.View };

    fn list(s: *Source) !void {
        s.ids = try s.files.storage().list(&s.ids_buf);
    }

    fn rewind(s: *Source) void {
        s.begun = 0;
        s.reader = null;
        s.current = null;
        s.last_seq = 0;
        s.passed.clearRetainingCapacity();
        s.boot = null;
    }

    /// After the end: look for what was appended since.
    fn refresh(s: *Source) !void {
        // Listed first, then read to the end: once a newer segment exists this one is complete,
        // so nothing is left behind in it.
        try s.list();
        s.begun = 0;
        if (s.reader) |*r| {
            r.refresh() catch |err| switch (err) {
                error.NotFound => {},
                else => return err,
            };
            while (s.begun < s.ids.len and s.ids[s.begun] <= r.segment) s.begun += 1;
        }
    }

    /// Whether there is an entry in `current`.
    fn peek(s: *Source) !bool {
        while (s.current == null) {
            if (s.reader) |*r| switch (try r.next()) {
                .entry => |e| {
                    const v = zlog.entry.View.decode(e.payload) catch {
                        s.app.damage(s.stream, e.segment, e.offset, e.payload.len);
                        continue;
                    };
                    s.current = .{ .entry = e, .view = v };
                },
                .damage => |d| s.app.damage(s.stream, d.segment, d.offset, d.len),
                .end => |e| {
                    if (s.begun == s.ids.len) return false;
                    if (e.unfinished > 0) s.app.damage(s.stream, r.segment, e.offset, e.unfinished);
                    s.reader = null;
                },
            } else {
                if (s.begun == s.ids.len) return false;
                const id = s.ids[s.begun];
                s.begun += 1;
                s.reader = zlog.SegmentReader.open(s.files.storage(), id, &s.buf) catch |err| switch (err) {
                    error.NotFound => continue, // removed to make room since it was listed
                    else => return err,
                };
            }
        }
        return true;
    }

    fn take(s: *Source) !void {
        const now = s.current.?.view.head.boot;
        if (s.boot) |b| if (!std.mem.eql(u8, &b, &now) and !s.hasPassed(b)) try s.passed.append(s.app.gpa, b);
        s.boot = now;
        s.last_seq = s.current.?.entry.seq;
        s.current = null;
    }

    fn hasPassed(s: *const Source, boot: [16]u8) bool {
        for (s.passed.items) |b| if (std.mem.eql(u8, &b, &boot)) return true;
        return false;
    }

    /// Whether a boot comes later in this log than `current`.
    fn ahead(s: *Source, boot: [16]u8, buf: *[zlog.format.block_len]u8) !bool {
        for (s.ids[s.begun -| 1..]) |id| {
            var r = zlog.SegmentReader.open(s.files.storage(), id, buf) catch |err| switch (err) {
                error.NotFound => continue,
                else => return err,
            };
            while (true) switch (try r.next()) {
                .entry => |e| {
                    const v = zlog.entry.View.decode(e.payload) catch continue;
                    if (std.mem.eql(u8, &v.head.boot, &boot) and e.seq > s.last_seq) return true;
                },
                .damage => {},
                .end => break,
            };
        }
        return false;
    }
};

const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    system: Source,
    /// Null in a log from before there were two, and when --dir names one of them.
    user: ?Source,
    out: *Io.Writer,
    err: *Io.Writer,
    line: Io.Writer.Allocating,
    boots: std.ArrayList(Boot) = .empty,
    /// The last answer of `Source.ahead`.
    asked: ?struct { boot: [16]u8, ahead: bool } = null,
    ahead_buf: [zlog.format.block_len]u8 = undefined,

    fn sources(a: *App) [2]?*Source {
        return .{ &a.system, if (a.user) |*u| u else null };
    }

    fn damage(a: *App, stream: Stream, segment: u64, offset: u64, len: u64) void {
        a.err.print("zlog: {d} unreadable bytes at offset {d} of {s}{s}\n", .{ len, offset, prefix(stream), std_storage.segmentName(segment) }) catch {};
        a.err.flush() catch {};
    }

    fn emit(a: *App, stream: Stream, seq: u64, v: *const zlog.entry.View) !void {
        // Built apart from `out`, which may be a slow pipe.
        a.line.clearRetainingCapacity();
        const w = &a.line.writer;
        switch (a.config.output) {
            .short => try render.short(w, v),
            .verbose => try render.verbose(w, stream, seq, v),
            .json => try render.json(w, stream, seq, v),
        }
        try a.out.writeAll(a.line.written());
    }

    /// The log whose next entry is the older one.
    fn older(a: *App) !?*Source {
        const s = &a.system;
        const u = if (a.user) |*u| u else return if (try s.peek()) s else null;
        if (!try u.peek()) return if (try s.peek()) s else null;
        if (!try s.peek()) return u;
        const sh = s.current.?.view.head;
        const uh = u.current.?.view.head;
        if (std.mem.eql(u8, &sh.boot, &uh.boot)) return if (uh.monotonic < sh.monotonic) u else s;
        // Of two boots the clock may have been wrong in one, so their order in the logs decides,
        // and the time only where the logs do not say.
        if (s.hasPassed(uh.boot) or (s.boot != null and std.mem.eql(u8, &s.boot.?, &uh.boot))) return u;
        if (u.hasPassed(sh.boot) or (u.boot != null and std.mem.eql(u8, &u.boot.?, &sh.boot))) return s;
        if (a.asked == null or !std.mem.eql(u8, &a.asked.?.boot, &uh.boot))
            a.asked = .{ .boot = uh.boot, .ahead = try s.ahead(uh.boot, &a.ahead_buf) };
        if (a.asked.?.ahead) return s;
        return if (uh.realtime < sh.realtime) u else s;
    }

    /// Both logs from where they are to their ends, oldest entry first.
    fn scan(a: *App, ctx: anytype, comptime visit: fn (@TypeOf(ctx), Stream, zlog.reader.Entry, *const zlog.entry.View) anyerror!void) !void {
        while (try a.older()) |s| {
            const item = &s.current.?;
            try visit(ctx, s.stream, item.entry, &item.view);
            try s.take();
        }
    }

    fn rewind(a: *App) void {
        for (a.sources()) |s| if (s) |x| x.rewind();
        a.asked = null;
    }

    fn collectBoot(a: *App, _: Stream, _: zlog.reader.Entry, v: *const zlog.entry.View) !void {
        const h = v.head;
        var i = a.boots.items.len;
        while (i > 0) {
            i -= 1;
            const b = &a.boots.items[i];
            if (std.mem.eql(u8, &b.id, &h.boot)) {
                b.first = @min(b.first, h.realtime);
                b.last = @max(b.last, h.realtime);
                b.entries += 1;
                return;
            }
        }
        try a.boots.append(a.gpa, .{ .id = h.boot, .first = h.realtime, .last = h.realtime, .entries = 1 });
    }

    /// Turn --boot into an id.
    fn chooseBoot(a: *App) !bool {
        const want = a.config.boot orelse return true;
        if (want.len == 32) {
            var id: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&id, want) catch return error.Usage;
            a.config.filter.boot = id;
            return true;
        }
        const n = std.fmt.parseInt(i32, want, 10) catch return error.Usage;
        if (n > 0) return error.Usage;
        try a.scan(a, collectBoot);
        a.rewind();
        const back: usize = @abs(n);
        if (back >= a.boots.items.len) return false;
        a.config.filter.boot = a.boots.items[a.boots.items.len - 1 - back].id;
        return true;
    }

    fn show(a: *App, stream: Stream, e: zlog.reader.Entry, v: *const zlog.entry.View) !void {
        if (a.config.filter.matches(v)) try a.emit(stream, e.seq, v);
    }

    const Tail = struct {
        a: *App,
        ring: []Place,
        /// Matching entries seen.
        count: usize = 0,
        const Place = struct { stream: Stream, seq: u64 };

        fn note(t: *Tail, stream: Stream, e: zlog.reader.Entry, v: *const zlog.entry.View) !void {
            if (!t.a.config.filter.matches(v)) return;
            if (t.ring.len > 0) t.ring[t.count % t.ring.len] = .{ .stream = stream, .seq = e.seq };
            t.count += 1;
        }
    };

    const From = struct {
        a: *App,
        /// By stream.
        seq: [2]u64,
        fn show(f: From, stream: Stream, e: zlog.reader.Entry, v: *const zlog.entry.View) !void {
            if (e.seq >= f.seq[@backingInt(stream)]) try f.a.show(stream, e, v);
        }
    };

    fn print(a: *App) !void {
        if (!try a.chooseBoot()) {
            try a.err.writeAll("zlog: the log does not go back that many boots\n");
            return error.Reported;
        }
        var from: [2]u64 = @splat(0);
        if (a.config.lines) |n| {
            var t: Tail = .{ .a = a, .ring = try a.gpa.alloc(Tail.Place, n) };
            defer a.gpa.free(t.ring);
            try a.scan(&t, Tail.note);
            if (t.count > n) {
                // In each log the oldest of the last n; past what was read where there is none.
                for (a.sources(), &from) |s, *f| if (s) |x| {
                    f.* = x.last_seq +| 1;
                };
                for (t.ring) |place| {
                    const f = &from[@backingInt(place.stream)];
                    f.* = @min(f.*, place.seq);
                }
            }
            a.rewind();
        }
        try a.scan(From{ .a = a, .seq = from }, From.show);
        try a.out.flush();
        if (a.config.follow) try a.follow();
    }

    fn follow(a: *App) !void {
        while (true) {
            try a.out.flush();
            try a.io.sleep(.fromMilliseconds(200), .awake);
            for (a.sources()) |s| if (s) |x| try x.refresh();
            a.asked = null;
            try a.scan(a, show);
        }
    }

    fn problem(s: *Source, p: zlog.verify.Problem) void {
        const w = s.app.out;
        const name = std_storage.segmentName(p.segment);
        w.print("{s}{s}: ", .{ prefix(s.stream), &name }) catch return;
        (switch (p.kind) {
            .damage => w.print("{d} unreadable bytes at offset {d}\n", .{ p.value, p.offset }),
            .bad_header => w.print("the header is damaged or belongs to another file\n", .{}),
            .missing => w.print("{d} entries are missing before entry {d}\n", .{ p.value, p.seq }),
            .altered => w.print("entry {d} at offset {d} is not the one the chain was made with\n", .{ p.seq, p.offset }),
            .broken_link => w.print("does not continue the file before it (at entry {d})\n", .{p.seq}),
            .invalid_entry => w.print("entry {d} at offset {d} is not a valid entry\n", .{ p.seq, p.offset }),
            .expectation_failed => w.print("entry {d} is not the one whose chain value was given\n", .{p.seq}),
        }) catch {};
    }

    fn verify(a: *App) !u8 {
        var bad = false;
        for (a.sources(), a.config.expect) |source, expect| {
            const s = source orelse {
                if (expect != null) {
                    try a.out.writeAll("there is no log of users' messages\n");
                    bad = true;
                }
                continue;
            };
            const r = try zlog.verify.verify(s.files.storage(), s.ids, &s.buf, expect, s, problem);
            try a.out.print("{t}: {d} entries ({d} to {d}), {d} problems\n", .{ s.stream, r.entries, r.first_seq, r.head.seq, r.problems });
            if (r.unfinished > 0) try a.out.print("{d} bytes after the last entry: a write in progress, or cut short by a crash\n", .{r.unfinished});
            switch (r.expectation) {
                .none, .failed => {},
                .met => try a.out.print("entry {s}{d} has the expected chain value\n", .{ prefix(s.stream), expect.?.seq }),
                .not_in_log => try a.out.print("entry {s}{d} is not in the log: removed for space, lost, or never written\n", .{ prefix(s.stream), expect.?.seq }),
            }
            if (expect == null) try a.out.print("{t}: the chain has no key: without --expect a rewritten log looks the same as an honest one\n", .{s.stream});
            bad = bad or r.problems > 0 or r.expectation == .not_in_log;
        }
        try a.out.flush();
        return @intFromBool(bad);
    }

    fn head(a: *App) !u8 {
        var empty = true;
        for (a.sources()) |source| {
            const s = source orelse continue;
            var h: zlog.verify.Head = .{ .seq = 0, .chain = zlog.format.zero_chain };
            var i = s.ids.len;
            while (i > 0 and h.seq == 0) {
                i -= 1;
                var r = zlog.SegmentReader.open(s.files.storage(), s.ids[i], &s.buf) catch |err| switch (err) {
                    error.NotFound => continue,
                    else => return err,
                };
                while (true) switch (try r.next()) {
                    .entry => |e| h = .{ .seq = e.seq, .chain = e.chain },
                    .damage => |d| a.damage(s.stream, d.segment, d.offset, d.len),
                    .end => break,
                };
            }
            if (h.seq == 0) continue;
            empty = false;
            try a.out.print("{s}{d}:{x}\n", .{ prefix(s.stream), h.seq, h.chain });
        }
        if (empty) {
            try a.err.writeAll("zlog: the log is empty\n");
            return 1;
        }
        try a.out.flush();
        return 0;
    }

    fn listBoots(a: *App) !void {
        try a.scan(a, collectBoot);
        var b1: [30]u8 = undefined;
        var b2: [30]u8 = undefined;
        for (a.boots.items, 0..) |b, i| try a.out.print("{d} {x} {s} to {s} {d} entries\n", .{
            @as(i64, @intCast(i)) + 1 - @as(i64, @intCast(a.boots.items.len)),
            b.id,
            zlog.time.format(&b1, b.first, .seconds),
            zlog.time.format(&b2, b.last, .seconds),
            b.entries,
        });
        try a.out.flush();
    }

    fn run(a: *App) !u8 {
        for (a.sources()) |s| if (s) |x| try x.list();
        switch (a.config.mode) {
            .print => try a.print(),
            .verify => return a.verify(),
            .head => return a.head(),
            .boots => try a.listBoots(),
        }
        return 0;
    }
};

pub fn main(init: std.process.Init.Minimal) u8 {
    var threaded: Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var err_buf: [512]u8 = undefined;
    var err_file = Io.File.stderr().writerStreaming(io, &err_buf);
    const err = &err_file.interface;
    defer err.flush() catch {};

    var c: Config = .{};
    const now: i64 = @intCast(std.math.clamp(Io.Timestamp.now(io, .real).nanoseconds, std.math.minInt(i64), std.math.maxInt(i64)));
    var it = init.args.iterate();
    parseArgs(&c, &it, now) catch {
        err.writeAll(usage) catch {};
        return 2;
    };
    const dir = Io.Dir.cwd().openDir(io, c.dir, .{ .iterate = true }) catch |e| {
        err.print("zlog: {s}: {t}\n", .{ c.dir, e }) catch {};
        return 1;
    };
    const user_dir: ?Io.Dir = dir.openDir(io, std_storage.user_dir, .{ .iterate = true, .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => null,
        else => {
            err.print("zlog: {s}/{s}: {t}\n", .{ c.dir, std_storage.user_dir, e }) catch {};
            return 1;
        },
    };
    const gpa = std.heap.page_allocator;
    var out_buf: [32 * 1024]u8 = undefined;
    var out_file = Io.File.stdout().writerStreaming(io, &out_buf);
    const app = gpa.create(App) catch return 1;
    app.* = .{
        .gpa = gpa,
        .io = io,
        .config = c,
        .system = .{ .app = app, .stream = .system, .files = .{ .io = io, .dir = dir, .writable = false } },
        .user = if (user_dir) |d| .{ .app = app, .stream = .user, .files = .{ .io = io, .dir = d, .writable = false } } else null,
        .out = &out_file.interface,
        .err = err,
        .line = .init(gpa),
    };
    return app.run() catch |e| switch (e) {
        error.Usage => {
            err.writeAll(usage) catch {};
            return 2;
        },
        error.Reported => return 1,
        // The reader of a pipe has gone away.
        error.WriteFailed => return 1,
        else => {
            err.print("zlog: {t}\n", .{e}) catch {};
            return 1;
        },
    };
}
