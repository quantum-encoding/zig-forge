//! The `zsearch` command.
const std = @import("std");
const zdb = @import("zig_db");
const zs = @import("zig_search");
const Io = std.Io;

const usage =
    \\usage: zsearch COMMAND FILE.db ...
    \\
    \\  create DB [--fields A,B,...] [--strip-marks]   make an index (default: one field, text)
    \\         [--vectors DIM [--i8] [--dot] [--max-norm X]]   with a vector for each document
    \\  add DB FILE...                                 index files; the key is the path
    \\  add DB --jsonl FILE                            one object a line: "key", the fields, "vector"; - is stdin
    \\  delete DB KEY...
    \\  graph DB on|off                                approximate vector search
    \\  search DB QUERY [-n N] [--all] [--plain]       score and key of the best N (10)
    \\         [--vector JSON] [--exact] [--ef N]      by a vector as well; QUERY "": only by it
    \\  run DB QUERIES.tsv [-n N] [--all] [--plain]    number, query and vector, with tabs; TREC run format
    \\  count DB QUERY [--all] [--plain]               how many documents match
    \\  stats DB
    \\  check DB                                       read and compare every record
    \\
    \\query: words, "a phrase", pre*, field:word, +must, -not, AND, OR, NOT, ( ), word^2
    \\
;

const index_name = "main";
const Exit = error{Reported};

const App = struct {
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: Io,
    out: *Io.Writer,
    err: *Io.Writer,

    fn fail(app: *App, comptime fmt: []const u8, args: anytype) Exit {
        app.err.print("zsearch: " ++ fmt ++ "\n", args) catch {};
        return error.Reported;
    }
};

pub fn main(init: std.process.Init) u8 {
    var out_buf: [1 << 16]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &out_buf);
    var err = Io.File.stderr().writerStreaming(init.io, &err_buf);
    var app: App = .{ .arena = init.arena.allocator(), .gpa = init.gpa, .io = init.io, .out = &out.interface, .err = &err.interface };
    const ok = if (run(&app, init)) |_| true else |e| blk: {
        if (e != error.Reported) app.err.print("zsearch: {s}\n", .{explain(e)}) catch {};
        break :blk false;
    };
    out.interface.flush() catch return 1;
    err.interface.flush() catch {};
    return if (ok) 0 else 1;
}

/// Someone else's key or path on one line, without what drives a terminal: control characters,
/// `\` and bytes that are not UTF-8 as `\xNN`; spaces too where they part columns.
const Shown = struct {
    bytes: []const u8,
    column: bool = false,

    pub fn format(s: Shown, out: *Io.Writer) Io.Writer.Error!void {
        var i: usize = 0;
        while (i < s.bytes.len) {
            const n = std.unicode.utf8ByteSequenceLength(s.bytes[i]) catch 0;
            const cp: ?u21 = if (n > 0 and n <= s.bytes.len - i) std.unicode.utf8Decode(s.bytes[i..][0..n]) catch null else null;
            const plain = if (cp) |c| switch (c) {
                0...0x1F, 0x7F...0x9F, '\\', 0x2028, 0x2029 => false,
                ' ' => !s.column,
                else => true,
            } else false;
            const part = s.bytes[i..][0..if (cp == null) 1 else n];
            if (plain) try out.writeAll(part) else for (part) |b| try out.print("\\x{x:0>2}", .{b});
            i += part.len;
        }
    }
};

fn shown(bytes: []const u8) Shown {
    return .{ .bytes = bytes };
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.Corrupt => "the index is damaged",
        error.NotADatabase => "not an index",
        error.FileNotFound => "no such file",
        error.WriterActive => "another process is writing to the index",
        error.UnbalancedQuote => "the query has a \" without its partner",
        error.UnbalancedParenthesis => "the query has a parenthesis without its partner",
        error.MissingOperand => "the query has an operator without a word",
        error.InvalidBoost => "a boost is a number from 0 to 1000, as in word^2",
        error.NoVectors => "the index keeps no vectors",
        error.DimensionMismatch => "the vector has the wrong number of coordinates",
        error.VectorTooLong => "the vector is longer than --max-norm",
        error.InvalidVector => "a coordinate is not a number, or far too large",
        error.GraphUnsupported => "a graph for --dot needs --max-norm",
        error.InvalidVectorConfig => "--vectors takes 1 to 16383, --max-norm needs --dot and no --i8",
        error.PrefixTooBroad => "too many terms begin with the query's prefixes",
        error.TooManyMatches => "the query's phrases and prefixes match too often",
        else => @errorName(e),
    };
}

const Args = struct {
    list: []const []const u8,
    n: usize = 10,
    options: zs.Options = .{},
    fields: []const u8 = "text",
    strip_marks: bool = false,
    jsonl: ?[]const u8 = null,
    vectors: ?zs.vectors.Config = null,
    vector: ?[]const u8 = null,
    nearest: zs.vectors.Options = .{},

    fn parse(app: *App, args: []const []const u8) !Args {
        var a: Args = .{ .list = &.{} };
        var list: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        var config: zs.vectors.Config = .{ .dim = 0 };
        while (i < args.len) : (i += 1) {
            const x = args[i];
            if (std.mem.eql(u8, x, "--")) {
                try list.appendSlice(app.arena, args[i + 1 ..]);
                break;
            }
            if (std.mem.eql(u8, x, "--all")) a.options.default = .all //
            else if (std.mem.eql(u8, x, "--plain")) a.options.plain = true //
            else if (std.mem.eql(u8, x, "--exhaustive")) a.options.exhaustive = true //
            else if (std.mem.eql(u8, x, "--strip-marks")) a.strip_marks = true //
            else if (std.mem.eql(u8, x, "--exact")) a.nearest.exact = true //
            else if (std.mem.eql(u8, x, "--i8")) config.kind = .i8 //
            else if (std.mem.eql(u8, x, "--dot")) config.metric = .dot //
            else if (value(x)) |v| {
                i += 1;
                if (i == args.len) return app.fail("{s} needs a value", .{x});
                const y = args[i];
                switch (v) {
                    .vector => a.vector = y,
                    .vectors => config.dim = std.fmt.parseInt(u32, y, 10) catch return app.fail("--vectors takes a number", .{}),
                    .ef => a.nearest.ef = std.fmt.parseInt(u32, y, 10) catch return app.fail("--ef takes a number", .{}),
                    .@"max-norm" => config.max_norm = std.fmt.parseFloat(f32, y) catch return app.fail("--max-norm takes a number", .{}),
                }
            } else if (std.mem.eql(u8, x, "-n") or std.mem.eql(u8, x, "--fields") or std.mem.eql(u8, x, "--jsonl")) {
                i += 1;
                if (i == args.len) return app.fail("{s} needs a value", .{x});
                if (x[1] == 'n') {
                    a.n = std.fmt.parseInt(usize, args[i], 10) catch return app.fail("-n takes a number", .{});
                    if (a.n == 0 or a.n > 1_000_000) return app.fail("-n takes 1 to 1000000", .{});
                } else if (x[2] == 'f') a.fields = args[i] else a.jsonl = args[i];
            } else if (std.mem.startsWith(u8, x, "--")) {
                return app.fail("unknown option {s}", .{x});
            } else try list.append(app.arena, x);
        }
        a.list = list.items;
        if (config.dim != 0) a.vectors = config else if (config.kind == .i8 or config.metric == .dot or config.max_norm != null)
            return app.fail("--i8, --dot and --max-norm need --vectors", .{});
        return a;
    }

    fn value(x: []const u8) ?enum { vector, vectors, ef, @"max-norm" } {
        if (!std.mem.startsWith(u8, x, "--")) return null;
        return std.meta.stringToEnum(@typeInfo(@typeInfo(@TypeOf(value)).@"fn".return_type.?).optional.child, x[2..]);
    }
};

const Command = enum { create, add, delete, graph, search, run, count, stats, check };

fn run(app: *App, init: std.process.Init) !void {
    const argv = try init.minimal.args.toSlice(app.arena);
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "--help")) return app.out.writeAll(usage);
    if (argv.len < 3) {
        try app.err.writeAll(usage);
        return error.Reported;
    }
    const command = std.meta.stringToEnum(Command, argv[1]) orelse return app.fail("unknown command {s}", .{argv[1]});
    const path = argv[2];
    const rest = try app.arena.alloc([]const u8, argv.len - 3);
    for (argv[3..], rest) |x, *o| o.* = x;
    const args = try Args.parse(app, rest);
    const wants: usize = switch (command) {
        .search, .run, .count, .graph => 1,
        .create, .stats, .check => 0,
        .add, .delete => args.list.len,
    };
    if (args.list.len != wants or (command == .add and (args.jsonl != null) == (args.list.len > 0)) or (command == .delete and args.list.len == 0)) {
        try app.err.writeAll(usage);
        return error.Reported;
    }
    const writes = command == .create or command == .add or command == .delete or command == .graph;
    if (command != .create) Io.Dir.cwd().access(app.io, path, .{}) catch |e| return app.fail("{s}: {s}", .{ path, explain(e) });
    const db = try zdb.Db.openPath(app.gpa, path, .{ .read_only = !writes });
    defer db.close();
    switch (command) {
        .create => {
            var txn = try db.beginWrite();
            errdefer txn.abort();
            var names: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, args.fields, ',');
            while (it.next()) |f| try names.append(app.arena, f);
            const ix = try zs.Index.create(&txn, index_name, .{ .fields = names.items, .analyzer = .{ .strip_marks = args.strip_marks } });
            if (args.vectors) |v| _ = try zs.Vectors.create(&ix, &txn, v);
            try txn.commit();
        },
        .add => if (args.jsonl) |from| try addLines(app, db, from) else try addFiles(app, db, args.list),
        .delete => {
            var b: Batch = undefined;
            try b.begin(app, db);
            errdefer b.abort();
            var n: usize = 0;
            for (args.list) |key| n += @intFromBool(try b.writer.delete(key));
            try b.commit();
            try app.out.print("deleted {d} of {d}\n", .{ n, args.list.len });
        },
        .graph => {
            const on = std.mem.eql(u8, args.list[0], "on");
            if (!on and !std.mem.eql(u8, args.list[0], "off")) return app.fail("graph takes on or off", .{});
            var txn = try db.beginWriteWait(10_000);
            errdefer txn.abort();
            const ix = (try zs.Index.open(&txn, index_name)) orelse return app.fail("{s} holds no index", .{path});
            const v = (try zs.Vectors.open(&ix, &txn)) orelse return error.NoVectors;
            if (on) try v.enableGraph(&txn, .{}) else try v.disableGraph(&txn);
            try txn.commit();
        },
        else => {
            var txn = try db.beginRead();
            defer txn.end();
            const ix = (try zs.Index.open(&txn, index_name)) orelse return app.fail("{s} holds no index", .{path});
            try read(app, command, &ix, &txn, args);
        },
    }
}

fn parseVector(app: *App, json: []const u8) ![]f32 {
    return std.json.parseFromSliceLeaky([]f32, app.arena, json, .{}) catch return app.fail("a vector is a JSON array of numbers", .{});
}

/// The best by words, by a vector or by both.
fn either(app: *App, ix: *const zs.Index, txn: *zdb.Txn, text: []const u8, x: ?[]const f32, args: Args, out: []zs.Hit) !usize {
    const q = x orelse return zs.find(ix, txn, app.gpa, text, args.options, out);
    const v = (try zs.Vectors.open(ix, txn)) orelse return error.NoVectors;
    if (text.len == 0) return v.top(txn, app.gpa, q, args.nearest, out);
    const hits = try app.gpa.alloc(zs.hybrid.Hit, out.len);
    defer app.gpa.free(hits);
    const n = try zs.hybrid.find(ix, &v, txn, app.gpa, text, q, .{ .text = args.options, .vector = args.nearest }, hits);
    for (hits[0..n], out[0..n]) |h, *o| o.* = .{ .doc = h.doc, .score = h.score };
    return n;
}

fn read(app: *App, command: Command, ix: *const zs.Index, txn: *zdb.Txn, args: Args) !void {
    switch (command) {
        .search => {
            const hits = try app.arena.alloc(zs.Hit, args.n);
            const x = if (args.vector) |v| try parseVector(app, v) else null;
            const n = try either(app, ix, txn, args.list[0], x, args, hits);
            for (hits[0..n]) |h| try app.out.print("{d:.4}\t{f}\n", .{ h.score, shown(try ix.keyOf(txn, h.doc)) });
        },
        .count => {
            var s: zs.Search = undefined;
            try s.init(ix, txn, app.gpa, args.list[0], args.options);
            defer s.deinit();
            try app.out.print("{d}\n", .{try s.count()});
        },
        .run => {
            const text = try Io.Dir.cwd().readFileAlloc(app.io, args.list[0], app.arena, .limited(1 << 30));
            const hits = try app.arena.alloc(zs.Hit, args.n);
            var lines = std.mem.splitScalar(u8, text, '\n');
            var queries: usize = 0;
            var busy: i96 = 0;
            while (lines.next()) |line| {
                const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
                var parts = std.mem.splitScalar(u8, line[tab + 1 ..], '\t');
                const words = parts.first();
                const x = if (parts.next()) |v| try parseVector(app, v) else null;
                const from = Io.Clock.awake.now(app.io).nanoseconds;
                const n = either(app, ix, txn, words, x, args, hits) catch |e| return app.fail("query {f}: {s}", .{ shown(line[0..tab]), explain(e) });
                busy += Io.Clock.awake.now(app.io).nanoseconds - from;
                queries += 1;
                for (hits[0..n], 1..) |h, rank| try app.out.print("{f} Q0 {f} {d} {d:.9} zsearch\n", .{ Shown{ .bytes = line[0..tab], .column = true }, Shown{ .bytes = try ix.keyOf(txn, h.doc), .column = true }, rank, h.score });
            }
            try app.err.print("{d} queries, {d:.1} us each\n", .{ queries, @as(f64, @floatFromInt(busy)) / 1e3 / @as(f64, @floatFromInt(@max(1, queries))) });
        },
        .stats => {
            const s = try ix.stats(txn);
            try app.out.print("documents\t{d}\nunicode\t{s}\n", .{ s.docs, ix.unicodeVersion() });
            for (0..ix.field_count) |f| try app.out.print("field {s}\t{d} words\n", .{ ix.fieldName(f), s.tokens[f] });
            if (try zs.Vectors.open(ix, txn)) |v| try app.out.print("vectors\t{d} of {d} {t}, {t}{s}\n", .{ try v.count(txn), v.config.dim, v.config.kind, v.config.metric, if (try v.graph(txn) != null) ", graph" else "" });
        },
        .check => {
            const r = try zs.check(ix, txn, app.gpa);
            try app.out.print("sound: {d} documents, {d} terms, {d} blocks, {d} postings, {d} positions, {d} vectors\n", .{ r.docs, r.terms, r.blocks, r.postings, r.positions, r.vectors });
        },
        else => unreachable,
    }
}

/// One write transaction after the other, each of about `max_bytes` of text.
const Batch = struct {
    app: *App,
    db: *zdb.Db,
    txn: zdb.Txn,
    ix: zs.Index,
    writer: zs.Writer,
    bytes: usize,
    docs: usize = 0,
    max_bytes: usize = 128 << 20,
    /// Whether `txn` and `writer` are there to be ended.
    live: bool = false,

    fn begin(b: *Batch, app: *App, db: *zdb.Db) !void {
        b.* = .{ .app = app, .db = db, .txn = undefined, .ix = undefined, .writer = undefined, .bytes = 0 };
        try b.open();
    }

    fn open(b: *Batch) !void {
        b.txn = try b.db.beginWriteWait(10_000);
        errdefer b.txn.abort();
        b.ix = (try zs.Index.open(&b.txn, index_name)) orelse return b.app.fail("the file holds no index", .{});
        b.writer = try .init(b.ix, &b.txn, b.app.gpa, .{});
        b.live = true;
        b.bytes = 0;
    }

    fn put(b: *Batch, key: []const u8, fields: []const []const u8, vector: ?[]const f32) !void {
        _ = b.writer.put(key, fields) catch |e| return b.app.fail("{f}: {s}", .{ shown(key), explain(e) });
        if (vector) |v| {
            _ = b.writer.setVector(key, v) catch |e| return b.app.fail("{f}: {s}", .{ shown(key), explain(e) });
            b.bytes += 4 * v.len;
        }
        b.docs += 1;
        for (fields) |f| b.bytes += f.len;
        if (b.bytes < b.max_bytes) return;
        try b.commit();
        try b.open();
    }

    fn commit(b: *Batch) !void {
        try b.writer.finish();
        try b.txn.commit();
        b.writer.deinit();
        b.live = false;
    }

    fn abort(b: *Batch) void {
        if (!b.live) return;
        b.live = false;
        b.writer.deinit();
        b.txn.abort();
    }
};

fn addFiles(app: *App, db: *zdb.Db, paths: []const []const u8) !void {
    var b: Batch = undefined;
    try b.begin(app, db);
    errdefer b.abort();
    if (b.ix.field_count != 1) return app.fail("files go into an index with one field; use --jsonl", .{});
    for (paths) |p| {
        const text = Io.Dir.cwd().readFileAlloc(app.io, p, app.gpa, .limited(zs.index.max_text)) catch |e| return app.fail("{f}: {s}", .{ shown(p), explain(e) });
        defer app.gpa.free(text);
        try b.put(p, &.{text}, null);
    }
    try b.commit();
    try app.out.print("added {d}\n", .{b.docs});
}

fn addLines(app: *App, db: *zdb.Db, from: []const u8) !void {
    const stdin = std.mem.eql(u8, from, "-");
    const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(app.io, from, .{}) catch |e| return app.fail("{s}: {s}", .{ from, explain(e) });
    defer if (!stdin) file.close(app.io);
    const buf = try app.gpa.alloc(u8, 1 << 20);
    defer app.gpa.free(buf);
    var reader = file.readerStreaming(app.io, buf);
    var b: Batch = undefined;
    try b.begin(app, db);
    errdefer b.abort();
    var line: Io.Writer.Allocating = .init(app.gpa);
    defer line.deinit();
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    var number: usize = 0;
    var more = true;
    while (more) {
        line.clearRetainingCapacity();
        _ = reader.interface.streamDelimiterLimit(&line.writer, '\n', .limited(2 * zs.index.max_text)) catch |e| return app.fail("line {d}: {s}", .{ number + 1, explain(e) });
        if (reader.interface.takeByte()) |_| {} else |e| switch (e) {
            error.EndOfStream => more = false,
            else => return e,
        }
        number += 1;
        if (std.mem.trim(u8, line.written(), " \t\r").len == 0) continue;
        _ = arena.reset(.retain_capacity);
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line.written(), .{}) catch |e| return app.fail("line {d}: {s}", .{ number, explain(e) });
        if (v != .object) return app.fail("line {d}: not an object", .{number});
        const key = v.object.get("key") orelse return app.fail("line {d}: no \"key\"", .{number});
        if (key != .string) return app.fail("line {d}: \"key\" is not a string", .{number});
        var fields: [zs.index.max_fields][]const u8 = undefined;
        for (fields[0..b.ix.field_count], 0..) |*f, i| {
            const x = v.object.get(b.ix.fieldName(i)) orelse {
                f.* = "";
                continue;
            };
            if (x != .string) return app.fail("line {d}: \"{s}\" is not a string", .{ number, b.ix.fieldName(i) });
            f.* = x.string;
        }
        const vector = if (v.object.get("vector")) |x| std.json.parseFromValueLeaky([]f32, arena.allocator(), x, .{}) catch return app.fail("line {d}: \"vector\" is not an array of numbers", .{number}) else null;
        try b.put(key.string, fields[0..b.ix.field_count], vector);
    }
    try b.commit();
    try app.out.print("added {d}\n", .{b.docs});
}

test "zsearch: a batch that cannot go on is ended once" {
    const gpa = std.testing.allocator;
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var app: App = .{ .arena = gpa, .gpa = gpa, .io = std.testing.io, .out = &out.writer, .err = &err.writer };
    var mem = zdb.MemStorage.init(gpa);
    defer mem.deinit();
    const db = try zdb.Db.open(gpa, mem.storage(), .{});
    defer db.close();
    {
        var txn = try db.beginWrite();
        errdefer txn.abort();
        _ = try zs.Index.create(&txn, index_name, .{});
        try txn.commit();
    }
    {
        var b: Batch = undefined;
        try b.begin(&app, db);
        b.max_bytes = 5;
        // Committed, and opened again.
        try b.put("a", &.{"red apple"}, null);
        try std.testing.expect(b.live);
        // Committed, but the index is gone when the next transaction looks for it.
        var kb: zs.index.KeyBuf = undefined;
        try std.testing.expect(try b.txn.deleteRaw(b.ix.recordKey(&kb, .config, "")));
        try std.testing.expectError(error.Reported, b.put("b", &.{"red apple"}, null));
        try std.testing.expect(!b.live);
        b.abort();
        b.abort();
    }
    {
        var txn = try db.beginWrite();
        errdefer txn.abort();
        _ = try zs.Index.create(&txn, index_name, .{});
        try txn.commit();
    }
    // As when printing fails behind the last commit.
    var b: Batch = undefined;
    try b.begin(&app, db);
    try b.commit();
    b.abort();
    var txn = try db.beginWrite();
    txn.abort();
}

test "zsearch: keys cannot forge lines or drive the terminal" {
    var buf: [200]u8 = undefined;
    for ([_][3][]const u8{
        .{ "docs/a b.txt", "docs/a b.txt", "docs/a\\x20b.txt" },
        .{ "a\n9.9\tb", "a\\x0a9.9\\x09b", "a\\x0a9.9\\x09b" },
        .{ "\x1b[2J\x7f\r", "\\x1b[2J\\x7f\\x0d", "\\x1b[2J\\x7f\\x0d" },
        // CSI as one character, a cut-off sequence, a backslash.
        .{ "\u{9b}2J", "\\xc2\\x9b2J", "\\xc2\\x9b2J" },
        .{ "\xe2\x82", "\\xe2\\x82", "\\xe2\\x82" },
        .{ "\\x0a", "\\x5cx0a", "\\x5cx0a" },
        .{ "Größe 猫", "Größe 猫", "Größe\\x20猫" },
    }) |c| {
        try std.testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{Shown{ .bytes = c[0] }}));
        try std.testing.expectEqualStrings(c[2], try std.fmt.bufPrint(&buf, "{f}", .{Shown{ .bytes = c[0], .column = true }}));
    }
}
