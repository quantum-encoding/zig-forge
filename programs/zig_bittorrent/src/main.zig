//! The `zbt` command.

const std = @import("std");
const builtin = @import("builtin");
const bt = @import("zig_bittorrent");
const store = @import("store.zig");
const scan = @import("scan.zig");
const Io = std.Io;

const usage =
    \\usage: zbt COMMAND
    \\
    \\  create [OPTIONS] PATH    make a torrent file of a file or a directory
    \\      -o FILE              where to write it (NAME.torrent)
    \\      --v1, --hybrid       instead of version 2 only
    \\      --piece-length N     bytes, a power of two (chosen by size)
    \\      --private            peers only from the torrent's own tracker
    \\      --tracker URL        may be repeated
    \\      --comment TEXT
    \\  show FILE                what is in a torrent file
    \\  magnet FILE              its magnet link
    \\  verify FILE [DIR]        check the files below DIR (.) against it
    \\
;

const Exit = error{Reported};

/// Zigix ends a program's second thread.
const one_thread = builtin.os.tag == .linux and builtin.abi == .none;

const App = struct {
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,

    fn fail(app: *App, comptime fmt: []const u8, args: anytype) Exit {
        app.err.print("zbt: " ++ fmt ++ "\n", args) catch {};
        return error.Reported;
    }

    fn load(app: *App, name: []const u8) !bt.Metainfo {
        const bytes = Io.Dir.cwd().readFileAlloc(app.io, name, app.arena, .limited(bt.limits.max_metainfo)) catch |e|
            return app.fail("{s}: {t}", .{ name, e });
        return bt.metainfo.parse(app.arena, bytes) catch |e| app.fail("{s}: {t}", .{ name, e });
    }
};

pub fn main(init: std.process.Init) u8 {
    var alone: Io.Threaded = .init_single_threaded;
    const io = if (one_thread) alone.io() else init.io;
    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(io, &out_buf);
    var err = Io.File.stderr().writerStreaming(io, &err_buf);
    var app: App = .{ .arena = init.arena.allocator(), .gpa = init.gpa, .io = io, .out = &out.interface, .err = &err.interface };
    defer app.err.flush() catch {};
    const args = init.minimal.args.toSlice(app.arena) catch return 1;
    run(&app, args[1..]) catch |e| {
        app.out.flush() catch {};
        if (e != error.Reported) app.err.print("zbt: {t}\n", .{e}) catch {};
        return 1;
    };
    app.out.flush() catch return 1;
    return 0;
}

fn run(app: *App, args: []const [:0]const u8) !void {
    if (args.len == 0) {
        try app.err.writeAll(usage);
        return error.Reported;
    }
    const command = std.meta.stringToEnum(enum { create, show, magnet, verify, help, @"--help", @"-h" }, args[0]) orelse
        return app.fail("no command \"{s}\"; see zbt help", .{args[0]});
    const rest = args[1..];
    switch (command) {
        .create => try create(app, rest),
        .show => try show(app, try only(app, rest)),
        .magnet => {
            const m = try app.load(try only(app, rest));
            try bt.magnet.write(app.out, &m);
            try app.out.writeByte('\n');
        },
        .verify => {
            if (rest.len == 0 or rest.len > 2) return app.fail("verify wants a torrent file and a directory", .{});
            try verify(app, rest[0], if (rest.len == 2) rest[1] else ".");
        },
        .help, .@"--help", .@"-h" => try app.out.writeAll(usage),
    }
}

fn only(app: *App, args: []const [:0]const u8) ![]const u8 {
    if (args.len != 1) return app.fail("one torrent file is wanted", .{});
    return args[0];
}

fn create(app: *App, args: []const [:0]const u8) !void {
    var o: bt.create.Options = .{ .name = "" };
    var trackers: std.ArrayList([]const u8) = .empty;
    var given: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const Flag = enum { @"-o", @"--v1", @"--hybrid", @"--private", @"--piece-length", @"--tracker", @"--comment" };
        const flag = std.meta.stringToEnum(Flag, a) orelse {
            if (a.len > 1 and a[0] == '-') return app.fail("create: no option \"{s}\"", .{a});
            if (given != null) return app.fail("create: one file or directory only", .{});
            given = a;
            continue;
        };
        switch (flag) {
            .@"--v1" => o.format = .v1,
            .@"--hybrid" => o.format = .hybrid,
            .@"--private" => o.private = true,
            else => {
                i += 1;
                if (i == args.len) return app.fail("{s} wants a value", .{a});
                switch (flag) {
                    .@"-o" => target = args[i],
                    .@"--piece-length" => o.piece_length = std.fmt.parseInt(u32, args[i], 10) catch return app.fail("not a piece length: {s}", .{args[i]}),
                    .@"--tracker" => try trackers.append(app.arena, args[i]),
                    .@"--comment" => o.comment = args[i],
                    else => unreachable,
                }
            },
        }
    }
    o.trackers = trackers.items;
    const path = given orelse return app.fail("create: which file or directory?", .{});
    o.name = std.fs.path.basename(path);
    if (o.name.len == 0 or std.mem.eql(u8, o.name, ".") or std.mem.eql(u8, o.name, "..")) return app.fail("create: name the file or directory itself, not \"{s}\"", .{path});
    const name = target orelse try std.fmt.allocPrint(app.arena, "{s}.torrent", .{o.name});

    var made: Io.Writer.Allocating = .init(app.arena);
    var problem: scan.Problem = .{};
    scan.create(app.gpa, app.arena, app.io, path, o, &made.writer, &problem) catch |e| return app.fail("{s}: {t}", .{ problem.path, e });
    // What it says is read back before anyone relies on it.
    const m = bt.metainfo.parse(app.arena, made.written()) catch |e| return app.fail("the torrent made cannot be read: {t}", .{e});
    Io.Dir.cwd().writeFile(app.io, .{ .sub_path = name, .data = made.written() }) catch |e| return app.fail("{s}: {t}", .{ name, e });
    try hashes(app, &m);
}

fn hashes(app: *App, m: *const bt.Metainfo) !void {
    if (m.v1) |h| try app.out.print("v1 info hash  {x}\n", .{&h});
    if (m.v2) |h| try app.out.print("v2 info hash  {x}\n", .{&h});
}

fn show(app: *App, name: []const u8) !void {
    const m = try app.load(name);
    try app.out.print("name          {s}\n", .{m.name});
    try hashes(app, &m);
    try app.out.print("size          {d} bytes\npieces        {d} of {d} bytes\nprivate       {s}\n", .{
        m.data_total, m.piece_count, m.piece_length, if (m.private) "yes" else "no",
    });
    if (!m.layersComplete()) try app.out.writeAll("piece hashes  incomplete\n");
    for (m.trackers) |tier| for (tier) |t| try app.out.print("tracker       {s}\n", .{t});
    for (m.files) |*f| if (!f.padding) try app.out.print("{d: >14}  {s}{s}\n", .{ f.length, f.path, if (f.executable) " (executable)" else "" });
}

fn verify(app: *App, name: []const u8, below: []const u8) !void {
    const m = try app.load(name);
    if (!m.layersComplete()) return app.fail("{s}: piece hashes are missing", .{name});
    const dir = Io.Dir.cwd().openDir(app.io, below, .{}) catch |e| return app.fail("{s}: {t}", .{ below, e });
    defer dir.close(app.io);
    var s: store.Store = .init(app.io, dir, &m, m.top(), false);
    defer s.deinit();
    const buffer = try app.gpa.alloc(u8, m.piece_length);
    defer app.gpa.free(buffer);
    var bad: u32 = 0;
    for (0..m.piece_count) |i| {
        const piece: u32 = @intCast(i);
        if (try s.check(piece, buffer) == .good) continue;
        bad += 1;
        if (bad > 10) continue;
        var it = m.extents(piece, 0, m.pieceLength(piece));
        while (it.next()) |x| if (!m.files[x.file].padding) try app.out.print("damaged  {s}, {d} bytes from {d}\n", .{ m.files[x.file].path, x.length, x.offset });
    }
    const lengths = try s.lengthsRight();
    if (!lengths) try app.out.writeAll("a file is missing or has another length\n");
    try app.out.print("{d} of {d} pieces good\n", .{ m.piece_count - bad, m.piece_count });
    if (bad != 0 or !lengths) return error.Reported;
}
