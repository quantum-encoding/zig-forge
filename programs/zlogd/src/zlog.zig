//! The reader: prints the log, follows it, verifies it. Needs only read access to the directory.
const std = @import("std");
const zlog = @import("zlog");
const std_storage = @import("std_storage.zig");
const filter_mod = zlog.filter;
const render = zlog.render;
const Io = std.Io;

const usage =
    \\usage: zlog [options]             print entries, oldest first
    \\       zlog verify [--expect HEAD] check every entry and the hash chain
    \\       zlog head                  print the last entry's number and chain value (a HEAD)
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
    expect: ?zlog.verify.Head = null,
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
            c.expect = parseHead(v) orelse return error.Usage;
        }
    }
    if (c.expect != null and c.mode != .verify) return error.Usage;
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

const App = struct {
    gpa: std.mem.Allocator,
    io: Io,
    config: Config,
    storage: zlog.Storage,
    out: *Io.Writer,
    err: *Io.Writer,
    line: Io.Writer.Allocating,
    ids: [zlog.log.segments_cap]u64 = undefined,
    buf: [zlog.format.block_len]u8 = undefined,
    /// Last entry seen, to skip nothing and repeat nothing while following.
    boots: std.ArrayList(Boot) = .empty,

    fn list(a: *App) ![]const u64 {
        return a.storage.list(&a.ids);
    }

    fn damage(a: *App, segment: u64, offset: u64, len: u64) void {
        a.err.print("zlog: {d} unreadable bytes at offset {d} of {s}\n", .{ len, offset, std_storage.segmentName(segment) }) catch {};
        a.err.flush() catch {};
    }

    fn emit(a: *App, seq: u64, v: *const zlog.entry.View) !void {
        // Built apart from `out`, which may be a slow pipe.
        a.line.clearRetainingCapacity();
        const w = &a.line.writer;
        switch (a.config.output) {
            .short => try render.short(w, v),
            .verbose => try render.verbose(w, seq, v),
            .json => try render.json(w, seq, v),
        }
        try a.out.writeAll(a.line.written());
    }

    /// Read one segment to its end, calling `visit` for each valid entry.
    fn scan(a: *App, r: *zlog.SegmentReader, newest: bool, ctx: anytype, comptime visit: fn (@TypeOf(ctx), zlog.reader.Entry, *const zlog.entry.View) anyerror!void) !void {
        while (true) switch (try r.next()) {
            .entry => |e| {
                const v = zlog.entry.View.decode(e.payload) catch {
                    a.damage(e.segment, e.offset, e.payload.len);
                    continue;
                };
                try visit(ctx, e, &v);
            },
            .damage => |d| a.damage(d.segment, d.offset, d.len),
            .end => |e| {
                if (e.unfinished > 0 and !newest) a.damage(r.segment, e.offset, e.unfinished);
                return;
            },
        };
    }

    /// Every segment in turn; returns the reader of the newest, to follow it.
    fn scanAll(a: *App, ids: []const u64, ctx: anytype, comptime visit: fn (@TypeOf(ctx), zlog.reader.Entry, *const zlog.entry.View) anyerror!void) !?zlog.SegmentReader {
        var last: ?zlog.SegmentReader = null;
        for (ids, 0..) |id, i| {
            var r = zlog.SegmentReader.open(a.storage, id, &a.buf) catch |err| switch (err) {
                error.NotFound => continue, // removed to make room since we listed it
                else => return err,
            };
            try a.scan(&r, i + 1 == ids.len, ctx, visit);
            last = r;
        }
        return last;
    }

    fn collectBoot(a: *App, _: zlog.reader.Entry, v: *const zlog.entry.View) !void {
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
    fn chooseBoot(a: *App, ids: []const u64) !bool {
        const want = a.config.boot orelse return true;
        if (want.len == 32) {
            var id: [16]u8 = undefined;
            _ = std.fmt.hexToBytes(&id, want) catch return error.Usage;
            a.config.filter.boot = id;
            return true;
        }
        const n = std.fmt.parseInt(i32, want, 10) catch return error.Usage;
        if (n > 0) return error.Usage;
        _ = try a.scanAll(ids, a, collectBoot);
        const back: usize = @abs(n);
        if (back >= a.boots.items.len) return false;
        a.config.filter.boot = a.boots.items[a.boots.items.len - 1 - back].id;
        return true;
    }

    fn show(a: *App, e: zlog.reader.Entry, v: *const zlog.entry.View) !void {
        if (a.config.filter.matches(v)) try a.emit(e.seq, v);
    }

    const Tail = struct {
        a: *App,
        ring: []u64,
        /// Matching entries seen.
        count: usize = 0,
        fn note(t: *Tail, e: zlog.reader.Entry, v: *const zlog.entry.View) !void {
            if (!t.a.config.filter.matches(v)) return;
            if (t.ring.len > 0) t.ring[t.count % t.ring.len] = e.seq;
            t.count += 1;
        }
    };

    const From = struct {
        a: *App,
        seq: u64,
        fn show(f: From, e: zlog.reader.Entry, v: *const zlog.entry.View) !void {
            if (e.seq >= f.seq) try f.a.show(e, v);
        }
    };

    fn print(a: *App) !void {
        const ids = try a.list();
        if (!try a.chooseBoot(ids)) {
            try a.err.writeAll("zlog: the log does not go back that many boots\n");
            return error.Reported;
        }
        var from: u64 = 0;
        if (a.config.lines) |n| {
            var t: Tail = .{ .a = a, .ring = try a.gpa.alloc(u64, n) };
            defer a.gpa.free(t.ring);
            _ = try a.scanAll(ids, &t, Tail.note);
            // The oldest of the last n; past everything when n is 0.
            from = if (n == 0) std.math.maxInt(u64) else if (t.count > n) t.ring[t.count % n] else 0;
        }
        var last = try a.scanAll(ids, From{ .a = a, .seq = from }, From.show);
        try a.out.flush();
        if (a.config.follow) try a.follow(&last);
    }

    fn follow(a: *App, last: *?zlog.SegmentReader) !void {
        while (true) {
            try a.out.flush();
            try a.io.sleep(.fromMilliseconds(200), .awake);
            const ids = try a.list();
            // Listed first, then read to the end: once a newer segment exists this one is
            // complete, so nothing is left behind in it.
            const done: u64 = if (last.*) |*r| done: {
                r.refresh() catch |err| switch (err) {
                    error.NotFound => {},
                    else => return err,
                };
                const newest = ids.len == 0 or ids[ids.len - 1] <= r.segment;
                try a.scan(r, newest, a, show);
                break :done r.segment;
            } else 0;
            for (ids, 0..) |id, i| if (id > done) {
                var r = zlog.SegmentReader.open(a.storage, id, &a.buf) catch |err| switch (err) {
                    error.NotFound => continue,
                    else => return err,
                };
                try a.scan(&r, i + 1 == ids.len, a, show);
                last.* = r;
            };
        }
    }

    fn problem(a: *App, p: zlog.verify.Problem) void {
        const w = a.out;
        const file = std_storage.segmentName(p.segment);
        (switch (p.kind) {
            .damage => w.print("{s}: {d} unreadable bytes at offset {d}\n", .{ file, p.value, p.offset }),
            .bad_header => w.print("{s}: the header is damaged or belongs to another file\n", .{file}),
            .missing => w.print("{s}: {d} entries are missing before entry {d}\n", .{ file, p.value, p.seq }),
            .altered => w.print("{s}: entry {d} at offset {d} is not the one the chain was made with\n", .{ file, p.seq, p.offset }),
            .broken_link => w.print("{s}: does not continue the file before it (at entry {d})\n", .{ file, p.seq }),
            .invalid_entry => w.print("{s}: entry {d} at offset {d} is not a valid entry\n", .{ file, p.seq, p.offset }),
            .expectation_failed => w.print("{s}: entry {d} is not the one whose chain value was given\n", .{ file, p.seq }),
        }) catch {};
    }

    fn verify(a: *App) !u8 {
        const r = try zlog.verify.verify(a.storage, try a.list(), &a.buf, a.config.expect, a, problem);
        try a.out.print("{d} entries ({d} to {d}), {d} problems\n", .{ r.entries, r.first_seq, r.head.seq, r.problems });
        if (r.unfinished > 0) try a.out.print("{d} bytes after the last entry: a write in progress, or cut short by a crash\n", .{r.unfinished});
        switch (r.expectation) {
            .none => try a.out.writeAll("the chain has no key: without --expect a rewritten log looks the same as an honest one\n"),
            .met => try a.out.print("entry {d} has the expected chain value\n", .{a.config.expect.?.seq}),
            .failed => {},
            .not_in_log => try a.out.print("entry {d} is not in the log: removed for space, lost, or never written\n", .{a.config.expect.?.seq}),
        }
        try a.out.flush();
        return if (r.problems > 0 or r.expectation == .not_in_log) 1 else 0;
    }

    fn remember(h: *zlog.verify.Head, e: zlog.reader.Entry, _: *const zlog.entry.View) !void {
        h.* = .{ .seq = e.seq, .chain = e.chain };
    }

    fn head(a: *App) !u8 {
        const ids = try a.list();
        var h: zlog.verify.Head = .{ .seq = 0, .chain = zlog.format.zero_chain };
        var i = ids.len;
        while (i > 0 and h.seq == 0) {
            i -= 1;
            _ = try a.scanAll(ids[i..][0..1], &h, remember);
        }
        if (h.seq == 0) {
            try a.err.writeAll("zlog: the log is empty\n");
            return 1;
        }
        try a.out.print("{d}:{x}\n", .{ h.seq, h.chain });
        try a.out.flush();
        return 0;
    }

    fn listBoots(a: *App) !void {
        _ = try a.scanAll(try a.list(), a, collectBoot);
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
    var files: std_storage.DirStorage = .{ .io = io, .dir = dir, .writable = false };
    const gpa = std.heap.page_allocator;
    var out_buf: [32 * 1024]u8 = undefined;
    var out_file = Io.File.stdout().writerStreaming(io, &out_buf);
    const app = gpa.create(App) catch return 1;
    app.* = .{
        .gpa = gpa,
        .io = io,
        .config = c,
        .storage = files.storage(),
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
