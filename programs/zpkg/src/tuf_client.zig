//! The client the TUF conformance suite drives (its CLIENT-CLI.md). A test tool, not installed:
//! it accepts every signature scheme, and takes the time from ZPKG_TEST_TIME.

const std = @import("std");
const zpkg = @import("zpkg");
const fetch = @import("fetch.zig");
const tuf = zpkg.tuf;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const Store = struct {
    io: Io,
    dir: Io.Dir,

    fn name(buf: []u8, role: []const u8) tuf.StoreError![]const u8 {
        return std.fmt.bufPrint(buf, "{s}.json", .{role}) catch error.StoreFailed;
    }
    fn load(ctx: *anyopaque, arena: Allocator, role: []const u8) tuf.StoreError!?[]u8 {
        const s: *Store = @ptrCast(@alignCast(ctx));
        var buf: [512]u8 = undefined;
        return s.dir.readFileAlloc(s.io, try name(&buf, role), arena, .limited(zpkg.limits.max_targets)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => error.StoreFailed,
        };
    }
    fn save(ctx: *anyopaque, role: []const u8, bytes: []const u8) tuf.StoreError!void {
        const s: *Store = @ptrCast(@alignCast(ctx));
        var buf: [512]u8 = undefined;
        s.dir.writeFile(s.io, .{ .sub_path = try name(&buf, role), .data = bytes }) catch return error.StoreFailed;
    }
    fn delete(ctx: *anyopaque, role: []const u8) tuf.StoreError!void {
        const s: *Store = @ptrCast(@alignCast(ctx));
        var buf: [512]u8 = undefined;
        s.dir.deleteFile(s.io, try name(&buf, role)) catch |e| if (e != error.FileNotFound) return error.StoreFailed;
    }
};

pub fn main(init: std.process.Init) u8 {
    run(init) catch |e| {
        std.debug.print("tuf-client: {t}\n", .{e});
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var metadata_dir: ?[]const u8 = null;
    var metadata_url: []const u8 = "";
    var target_url: []const u8 = "";
    var target_dir: []const u8 = "";
    var names: std.ArrayList([]const u8) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) {
            try words.append(a, arg);
            continue;
        }
        i += 1;
        if (i == args.len) return error.Usage;
        if (std.mem.eql(u8, arg, "--metadata-dir")) metadata_dir = args[i] //
        else if (std.mem.eql(u8, arg, "--metadata-url")) metadata_url = args[i] //
        else if (std.mem.eql(u8, arg, "--target-base-url")) target_url = args[i] //
        else if (std.mem.eql(u8, arg, "--target-dir")) target_dir = args[i] //
        else if (std.mem.eql(u8, arg, "--target-name")) try names.append(a, args[i]) //
        else return error.Usage;
    }
    if (words.items.len == 0 or metadata_dir == null) return error.Usage;
    var store: Store = .{ .io = io, .dir = try Io.Dir.cwd().openDir(io, metadata_dir.?, .{}) };
    const command = words.items[0];
    if (std.mem.eql(u8, command, "init")) {
        if (words.items.len != 2) return error.Usage;
        return Store.save(&store, "root", try Io.Dir.cwd().readFileAlloc(io, words.items[1], a, .limited(zpkg.limits.max_root)));
    }

    var now: i64 = @intCast(@divFloor(Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    if (init.environ_map.get("ZPKG_TEST_TIME")) |t| now = try std.fmt.parseInt(i64, t, 10);
    var http: fetch.HttpFetcher = .init(init.gpa, io, metadata_url, target_url);
    defer http.deinit();
    var u: tuf.Updater = .{
        .arena = a,
        .fetcher = http.fetcher(),
        .store = .{ .ctx = &store, .load = Store.load, .save = Store.save, .delete = Store.delete },
        .now = now,
        .policy = .{ .ed25519_only = false, .computed_keyids = true },
    };
    try u.refresh();
    if (std.mem.eql(u8, command, "refresh")) return;
    if (!std.mem.eql(u8, command, "download")) return error.Usage;

    const dir = try Io.Dir.cwd().openDir(io, target_dir, .{});
    for (names.items) |path| {
        const target = try u.find(path);
        // One flat name for each target, whatever is in its path.
        const file = try tuf.quote(a, path);
        if (dir.readFileAlloc(io, file, a, .limited(1 << 26))) |have| {
            if (have.len == target.length) if (target.hashes.check(have)) continue else |_| {};
        } else |_| {}
        var out: Io.Writer.Allocating = .init(a);
        try u.download(path, target, &out.writer);
        try dir.writeFile(io, .{ .sub_path = file, .data = out.written() });
    }
}
