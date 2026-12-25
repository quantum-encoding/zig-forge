//! The `zbt` command.

const std = @import("std");
const builtin = @import("builtin");
const bt = @import("zig_bittorrent");
const store = @import("store.zig");
const scan = @import("scan.zig");
const net = @import("net.zig");
const os = @import("os.zig");
const channel = @import("channel.zig");
const items = @import("item.zig");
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
    \\  get [OPTIONS] FILE|MAGNET...    download from peers
    \\  seed [OPTIONS] FILE...          check the data and serve it
    \\      -d DIR               where the data is or goes (.)
    \\      --peer ADDR:PORT     may be repeated; [ADDR]:PORT for IPv6
    \\      --peers FILE         one ADDR:PORT per line
    \\      --listen ADDR:PORT   may be repeated (seed: 0.0.0.0:6881; get: none)
    \\      --utp                uTP as well as TCP; it gives way to other traffic
    \\      --dht                look for peers with a DHT too
    \\      --dht-node ADDR:PORT a node to begin with; may be repeated
    \\      --local-dht          its nodes may have private addresses
    \\      --closed             only the peers given
    \\      --local-trackers     trackers may have private addresses
    \\      --no-trackers        do not ask the torrent's trackers
    \\      --key FILE           encrypt, with this secret key
    \\      --trust FILE         public keys of the others, one per line
    \\      --stay               get: serve after the download
    \\      --timeout SECONDS    get: give up after so long without progress
    \\      --slots N            peers served at one time (8)
    \\      --quiet
    \\  item get [OPTIONS] HEX   a small text from a DHT, by its hash or its key
    \\  item put [OPTIONS] TEXT  store one, for about two hours
    \\      --dht-node ADDR:PORT a node to begin with; may be repeated
    \\      --local-dht          its nodes may have private addresses
    \\      --key FILE           put: sign it, so that it can be replaced
    \\      --seq N              put: with --key, higher than the last one
    \\      --salt TEXT          tells apart the items of one key
    \\  key FILE                 make a secret key; prints the public key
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
    const command = std.meta.stringToEnum(enum { create, show, magnet, verify, get, seed, item, key, help, @"--help", @"-h" }, args[0]) orelse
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
        .get => try transfer(app, rest, false),
        .seed => try transfer(app, rest, true),
        .item => try item(app, rest),
        .key => try makeKey(app, rest),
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

/// Lines of a small text file, without empty ones and comments.
fn lines(app: *App, name: []const u8) !std.ArrayList([]const u8) {
    const text = Io.Dir.cwd().readFileAlloc(app.io, name, app.arena, .limited(1 << 20)) catch |e| return app.fail("{s}: {t}", .{ name, e });
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t\r");
        if (t.len != 0) try out.append(app.arena, t);
    }
    return out;
}

fn oneKey(app: *App, name: []const u8, text: []const u8) !channel.Key {
    var k: channel.Key = undefined;
    if (text.len != 64) return app.fail("{s}: a key is 64 hexadecimal digits", .{name});
    _ = std.fmt.hexToBytes(&k, text) catch return app.fail("{s}: a key is 64 hexadecimal digits", .{name});
    return k;
}

fn secretKey(app: *App, name: []const u8) !channel.Key {
    const st = Io.Dir.cwd().statFile(app.io, name, .{}) catch |e| return app.fail("{s}: {t}", .{ name, e });
    if (st.permissions.toMode() & 0o077 != 0) return app.fail("{s}: others can read this key", .{name});
    const l = try lines(app, name);
    if (l.items.len != 1) return app.fail("{s}: one key is wanted", .{name});
    return oneKey(app, name, l.items[0]);
}

fn checkNodes(app: *App, nodes: []const bt.address.Address, local: bool) !void {
    for (nodes) |a| if (!local and !bt.address.isPublic(a)) return app.fail("{f}: a private address; --local-dht allows it", .{a});
}

fn item(app: *App, args: []const [:0]const u8) !void {
    if (args.len == 0) return app.fail("item: get or put?", .{});
    const putting = std.mem.eql(u8, args[0], "put");
    if (!putting and !std.mem.eql(u8, args[0], "get")) return app.fail("item: get or put?", .{});
    var nodes: std.ArrayList(bt.address.Address) = .empty;
    var given: ?[]const u8 = null;
    var key: ?channel.Key = null;
    var seq: ?i64 = null;
    var salt: []const u8 = "";
    var local = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const flag = std.meta.stringToEnum(enum { @"--dht-node", @"--local-dht", @"--key", @"--seq", @"--salt" }, a) orelse {
            if (a.len > 1 and a[0] == '-') return app.fail("item: no option \"{s}\"", .{a});
            if (given != null) return app.fail("item: one text or number only", .{});
            given = a;
            continue;
        };
        if (flag == .@"--local-dht") {
            local = true;
            continue;
        }
        i += 1;
        if (i == args.len) return app.fail("{s} wants a value", .{a});
        switch (flag) {
            .@"--local-dht" => unreachable,
            .@"--dht-node" => try nodes.append(app.arena, try address(app, args[i])),
            .@"--key" => key = try secretKey(app, args[i]),
            .@"--seq" => seq = std.fmt.parseInt(u63, args[i], 10) catch return app.fail("not a number: {s}", .{args[i]}),
            .@"--salt" => salt = args[i],
        }
    }
    const text = given orelse return app.fail("item: which one?", .{});
    if (nodes.items.len == 0) return app.fail("item: --dht-node is wanted", .{});
    try checkNodes(app, nodes.items, local);
    if (salt.len > bt.dht.max_salt) return app.fail("--salt has at most {d} bytes", .{bt.dht.max_salt});
    if ((key == null) != (seq == null) or (!putting and key != null)) return app.fail("--key and --seq go together, with put", .{});
    if (putting and key == null and salt.len != 0) return app.fail("--salt goes with --key", .{});
    os.catchSignals();

    if (!putting) {
        var target: bt.dht.Id = undefined;
        if (text.len == 64) {
            target = bt.dht.targetOf(&try oneKey(app, "item", text), salt);
        } else if (text.len != 40 or salt.len != 0) {
            return app.fail("item: 40 digits of a hash or 64 of a key are wanted", .{});
        } else _ = std.fmt.hexToBytes(&target, text) catch return app.fail("not hexadecimal: {s}", .{text});
        const got = items.run(app.gpa, app.arena, nodes.items, local, .{ .get = .{ .target = target, .salt = salt } }, 30_000) catch |e| return app.fail("{t}", .{e});
        const x = got.item orelse return app.fail("not found; {d} nodes answered", .{got.answered});
        if (x.signed) |s| try app.err.print("number {d}\n", .{s.seq});
        // Anyone can store anything: nothing in it reaches the terminal as it is.
        const v = try bt.bencode.parse(app.arena, x.value, .{});
        try app.out.print("{f}\n", .{std.ascii.hexEscape(if (v == .string) v.string else x.value, .lower)});
        return;
    }
    const value = try std.fmt.allocPrint(app.arena, "{d}:{s}", .{ text.len, text });
    if (value.len > bt.dht.max_value) return app.fail("item: {d} bytes at most", .{bt.dht.max_value - 4});
    var x: bt.dht.Item = .{ .value = value, .salt = salt };
    if (key) |*k| {
        // Not the same key for two purposes.
        var seed: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&seed, "zbt item", k);
        defer std.crypto.secureZero(u8, &seed);
        const pair = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed) catch return app.fail("this key cannot be used", .{});
        x.signed = bt.dht.sign(pair, salt, seq.?, value) catch return app.fail("cannot sign", .{});
    }
    const got = items.run(app.gpa, app.arena, nodes.items, local, .{ .put = &x }, 30_000) catch |e| return app.fail("{t}", .{e});
    if (got.stored == 0) return app.fail("no node to store it on; {d} answered", .{got.answered});
    if (got.item) |y| if (y.signed) |s| if (s.seq != seq.?) return app.fail("number {d} is stored already", .{s.seq});
    if (x.signed) |*s| try app.out.print("{x}\n", .{&s.key}) else try app.out.print("{x}\n", .{&x.target()});
    try app.err.print("sent to {d} nodes\n", .{got.stored});
}

fn makeKey(app: *App, args: []const [:0]const u8) !void {
    if (args.len != 1) return app.fail("key: one file name is wanted", .{});
    var secret: channel.Key = undefined;
    defer std.crypto.secureZero(u8, &secret);
    os.random.bytes(&secret);
    const pair: channel.KeyPair = .fromSecret(secret);
    const file = Io.Dir.cwd().createFile(app.io, args[0], .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |e| return app.fail("{s}: {t}", .{ args[0], e });
    defer file.close(app.io);
    var text = std.fmt.bytesToHex(secret, .lower) ++ "\n".*;
    defer std.crypto.secureZero(u8, &text);
    file.writeStreamingAll(app.io, &text) catch |e| return app.fail("{s}: {t}", .{ args[0], e });
    try app.out.print("{x}\n", .{&pair.public});
}

fn address(app: *App, text: []const u8) !bt.address.Address {
    return bt.address.parse(text) orelse app.fail("not an address and port: {s}", .{text});
}

fn transfer(app: *App, args: []const [:0]const u8, seeding: bool) !void {
    var o: net.Options = .{ .log = app.err, .stay = seeding };
    var listen: std.ArrayList(bt.address.Address) = .empty;
    var peers: std.ArrayList(bt.address.Address) = .empty;
    var nodes: std.ArrayList(bt.address.Address) = .empty;
    var trust: std.ArrayList(channel.Key) = .empty;
    var given: std.ArrayList([]const u8) = .empty;
    var below: []const u8 = ".";
    const Flag = enum { @"-d", @"--peer", @"--peers", @"--listen", @"--closed", @"--utp", @"--dht", @"--dht-node", @"--local-dht", @"--no-trackers", @"--local-trackers", @"--key", @"--trust", @"--stay", @"--timeout", @"--slots", @"--quiet" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const flag = std.meta.stringToEnum(Flag, a) orelse {
            if (a.len > 1 and a[0] == '-') return app.fail("no option \"{s}\"", .{a});
            try given.append(app.arena, a);
            continue;
        };
        switch (flag) {
            .@"--closed" => o.closed = true,
            .@"--utp" => o.utp = true,
            .@"--dht" => o.dht = true,
            .@"--local-dht" => o.local_dht = true,
            .@"--stay" => o.stay = true,
            .@"--no-trackers" => o.trackers = false,
            .@"--local-trackers" => o.local_trackers = true,
            .@"--quiet" => o.log = null,
            else => {
                i += 1;
                if (i == args.len) return app.fail("{s} wants a value", .{a});
                const v = args[i];
                switch (flag) {
                    .@"-d" => below = v,
                    .@"--peer" => try peers.append(app.arena, try address(app, v)),
                    .@"--peers" => for ((try lines(app, v)).items) |l| try peers.append(app.arena, try address(app, l)),
                    .@"--listen" => try listen.append(app.arena, try address(app, v)),
                    .@"--dht-node" => try nodes.append(app.arena, try address(app, v)),
                    .@"--key" => o.key = .fromSecret(try secretKey(app, v)),
                    .@"--trust" => for ((try lines(app, v)).items) |l| try trust.append(app.arena, try oneKey(app, v, l)),
                    .@"--timeout" => o.patience = 1000 * @as(u64, std.fmt.parseInt(u32, v, 10) catch return app.fail("not a number of seconds: {s}", .{v})),
                    .@"--slots" => {
                        o.upload_slots = std.fmt.parseInt(u16, v, 10) catch 0;
                        if (o.upload_slots == 0) return app.fail("not a number of peers: {s}", .{v});
                    },
                    else => unreachable,
                }
            },
        }
    }
    if (given.items.len == 0) return app.fail("which torrent?", .{});
    if ((o.key == null) != (trust.items.len == 0)) return app.fail("--key and --trust go together", .{});
    if (o.closed and peers.items.len == 0) return app.fail("--closed wants --peer or --peers", .{});
    if (nodes.items.len != 0) o.dht = true;
    try checkNodes(app, nodes.items, o.local_dht);
    o.dht_nodes = nodes.items;
    if (o.closed and o.dht) return app.fail("--closed and --dht exclude each other", .{});
    if (seeding and listen.items.len == 0) try listen.append(app.arena, bt.address.parse("0.0.0.0:6881").?);
    o.listen = listen.items;
    o.trust = trust.items;

    const dir = Io.Dir.cwd().openDir(app.io, below, .{}) catch |e| return app.fail("{s}: {t}", .{ below, e });
    defer dir.close(app.io);
    os.catchSignals();
    var s = net.Session.init(app.gpa, app.arena, app.io, o) catch |e| return app.fail("cannot listen: {t}", .{e});
    defer s.deinit();
    for (given.items) |name| {
        if (std.ascii.startsWithIgnoreCase(name, "magnet:")) {
            if (seeding) return app.fail("seed wants a torrent file", .{});
            const link = bt.magnet.parse(app.arena, name) catch |e| return app.fail("magnet link: {t}", .{e});
            var all: std.ArrayList(bt.address.Address) = .empty;
            try all.appendSlice(app.arena, peers.items);
            // Names are not looked up. A closed group is only who the user says.
            if (!o.closed) for (link.peers) |p| if (bt.address.parse(p)) |a| try all.append(app.arena, a);
            const tiers = try app.arena.alloc([]const []const u8, link.trackers.len);
            for (link.trackers, tiers) |*t, *tier| tier.* = t[0..1];
            _ = try s.add(.{ .hashes = .{ .v1 = link.v1, .v2 = link.v2 } }, dir, all.items, tiers);
            continue;
        }
        const m = try app.load(name);
        const j = try s.add(.{ .metainfo = m }, dir, peers.items, m.trackers);
        (if (seeding) s.seed(j) else s.fetch(j)) catch |e| return app.fail("{s}: {t}", .{ name, e });
        if (o.log) |w| {
            try w.print("{s}: {d} of {d} pieces\n", .{ j.swarm.m.?.name, j.swarm.have_count, j.swarm.m.?.piece_count });
            try w.flush();
        }
    }
    s.run() catch |e| {
        // A seed runs until it is told to stop.
        if (e == error.Stopped and seeding) return;
        return app.fail("{t}", .{e});
    };
}
