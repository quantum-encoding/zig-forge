//! zparquet: look into Parquet files.

const std = @import("std");
const Io = std.Io;
const parquet = @import("parquet");

const usage =
    \\Usage: zparquet COMMAND [OPTIONS] FILE
    \\
    \\Commands:
    \\  schema   The columns, their types and levels
    \\  meta     The footer: row groups and column chunks
    \\  pages    The page index: rows, bounds and nulls of each page
    \\  cat      Rows, one JSON object per line
    \\  check    Decode everything and report the first error
    \\  rewrite  Write the same rows to another file: rewrite [OPTIONS] FILE NEW
    \\
    \\Options of cat:
    \\  -s N          Skip N rows
    \\  -n N          At most N rows
    \\  -c A,B.C      Only these columns or groups
    \\  --row-max N   Values that one row may have; 64 bytes of a string count
    \\                as one more (default 33554432)
    \\  --memory-max N  Bytes that the columns may take together (default 2147483648)
    \\
    \\Options of rewrite:
    \\  --codec NAME      uncompressed, snappy, gzip, zstd (default) or lz4_raw
    \\  --level N         Of gzip or zstd (default 3)
    \\  --encoding NAME   auto (default), plain, rle, delta_binary_packed,
    \\                    delta_length_byte_array, delta_byte_array or
    \\                    byte_stream_split, for the columns that can have it
    \\  --page-size N     Bytes of a page before encoding (default 1048576)
    \\  --page-rows N     Rows of a page (default 20000)
    \\  --bloom N         Bloom filters for N different values in a row group
    \\  --v2              Data pages of version 2
    \\Of rewrite for Arrow:
    \\  --codec NAME      none (default), lz4 or zstd
    \\  --level N         Of zstd (default 1)
    \\  --stream, --file  The format (default: as it was)
    \\
;

const Failure = error{Reported};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [64 << 10]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &buffer);
    run(init, args, &out.interface) catch |e| switch (e) {
        error.Reported => {
            out.interface.flush() catch {};
            return 1;
        },
        error.WriteFailed => return if (out.err != null and out.err.? == error.BrokenPipe) 0 else 1,
        error.OutOfMemory => return fail("out of memory", .{}) catch 1,
    };
    out.interface.flush() catch return 1;
    return 0;
}

fn fail(comptime f: []const u8, args: anytype) Failure {
    std.debug.print("zparquet: " ++ f ++ "\n", args);
    return error.Reported;
}

const Reader = struct {
    file: Io.File,
    io: Io,

    fn read(context: *anyopaque, offset: u64, out: []u8) parquet.Source.Error!void {
        const r: *Reader = @ptrCast(@alignCast(context));
        const n = r.file.readPositionalAll(r.io, out, offset) catch return error.ReadFailed;
        if (n != out.len) return error.ReadFailed;
    }
};

fn run(init: std.process.Init, args: []const [:0]const u8, w: *Io.Writer) (Failure || Io.Writer.Error || error{OutOfMemory})!void {
    if (args.len < 2) return fail("no command; see zparquet --help", .{});
    const command = args[1];
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) return w.writeAll(usage);
    if (std.mem.eql(u8, command, "rewrite")) return if (try isArrow(init, args[2..])) rewriteArrow(init, args[2..]) else rewrite(init, args[2..]);
    var path: ?[]const u8 = null;
    var most: u64 = std.math.maxInt(u64);
    var skip: u64 = 0;
    var columns: ?[]const u8 = null;
    var row_max: usize = parquet.value.Effort.default;
    var memory_max: ?usize = null;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--row-max")) {
            i += 1;
            if (i == args.len) return fail("{s} needs a value", .{a});
            row_max = try number(usize, a, args[i]);
        } else if (std.mem.eql(u8, a, "--memory-max")) {
            i += 1;
            if (i == args.len) return fail("{s} needs a value", .{a});
            memory_max = try number(usize, a, args[i]);
        } else if (std.mem.eql(u8, a, "-n") or std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "-c")) {
            i += 1;
            if (i == args.len) return fail("{s} needs a value", .{a});
            if (a[1] == 'c') {
                columns = args[i];
                continue;
            }
            const n = std.fmt.parseInt(u64, args[i], 10) catch return fail("not a number: {s}", .{args[i]});
            if (a[1] == 'n') most = n else skip = n;
        } else if (a.len > 1 and a[0] == '-') {
            return fail("unknown option {s}", .{a});
        } else if (path != null) {
            return fail("more than one file", .{});
        } else path = a;
    }
    const name = path orelse return fail("no file", .{});

    const io = init.io;
    const f = Io.Dir.cwd().openFile(io, name, .{}) catch |e| return fail("{s}: {t}", .{ name, e });
    defer f.close(io);
    var reader: Reader = .{ .file = f, .io = io };
    const size = f.length(io) catch |e| return fail("{s}: {t}", .{ name, e });
    const source: parquet.Source = .{ .size = size, .from = .{ .reader = .{ .context = &reader, .read = Reader.read } } };
    var head: [8]u8 = @splat(0);
    source.read(0, head[0..@min(size, head.len)]) catch |e| return fail("{s}: {t}", .{ name, e });
    if (arrowFormat(&head, size)) |format| {
        if (columns != null) return fail("-c is only for Parquet files", .{});
        if (memory_max != null) return fail("--memory-max is only for Parquet files", .{});
        return arrow(init, w, name, f, &source, format == .stream, command, skip, most, row_max);
    }
    var file = parquet.File.open(init.gpa, &source, .{}) catch |e| return fail("{s}: {t}", .{ name, e });
    defer file.deinit();

    if (std.mem.eql(u8, command, "schema")) {
        try schema(w, &file);
    } else if (std.mem.eql(u8, command, "meta")) {
        try meta(w, &file);
    } else if (std.mem.eql(u8, command, "pages")) {
        try pages(w, name, &file);
    } else if (std.mem.eql(u8, command, "cat")) {
        try cat(init, w, name, &file, columns, skip, most, row_max, .{ .memory_max = memory_max orelse parquet.Rows.memory_default });
    } else if (std.mem.eql(u8, command, "check")) {
        try check(w, name, &file);
    } else return fail("unknown command {s}; see zparquet --help", .{command});
}

/// Batches of a stream or file of Arrow.
const Batches = union(enum) {
    stream: parquet.ipc.Stream,
    file: struct { of: parquet.ipc.File, at: usize = 0, memory: std.heap.ArenaAllocator },

    fn next(b: *Batches) !?parquet.arrow.Batch {
        switch (b.*) {
            .stream => |*s| return s.next(),
            .file => |*f| {
                if (f.at == f.of.batches.len) return null;
                _ = f.memory.reset(.retain_capacity);
                defer f.at += 1;
                return try f.of.batch(f.memory.allocator(), f.at);
            },
        }
    }

    fn schema(b: *const Batches) *const parquet.arrow.Schema {
        return switch (b.*) {
            .stream => |*s| s.schema(),
            .file => |*f| f.of.schema(),
        };
    }

    fn deinit(b: *Batches) void {
        switch (b.*) {
            .stream => |*s| s.deinit(),
            .file => |*f| {
                f.of.deinit();
                f.memory.deinit();
            },
        }
    }
};

const ArrowFormat = @FieldType(parquet.ipc.Writer.Options, "format");

fn arrowFormat(head: *const [8]u8, size: u64) ?ArrowFormat {
    if (std.mem.startsWith(u8, head, "ARROW1")) return .file;
    const start = std.mem.readInt(u32, head[0..4], .little);
    // A stream begins with the mark of a message, or, if it is old, with its length alone.
    return if (start == 0xffffffff or start > 0 and start < 1 << 24 and size > 8) .stream else null;
}

/// Whether the first file of the arguments is one of Arrow.
fn isArrow(init: std.process.Init, args: []const [:0]const u8) Failure!bool {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len < 2 or a[0] != '-') {
            const f = Io.Dir.cwd().openFile(init.io, a, .{}) catch |e| return fail("{s}: {t}", .{ a, e });
            defer f.close(init.io);
            var head: [8]u8 = @splat(0);
            _ = f.readPositionalAll(init.io, &head, 0) catch |e| return fail("{s}: {t}", .{ a, e });
            const size = f.length(init.io) catch |e| return fail("{s}: {t}", .{ a, e });
            return arrowFormat(&head, size) != null;
        }
        if (std.mem.eql(u8, a, "--v2") or std.mem.eql(u8, a, "--stream") or std.mem.eql(u8, a, "--file")) continue;
        i += 1;
    }
    return false;
}

fn rewriteArrow(init: std.process.Init, args: []const [:0]const u8) (Failure || error{OutOfMemory})!void {
    const io = init.io;
    var options: parquet.ipc.Writer.Options = .{};
    var wanted: ?ArrowFormat = null;
    var paths: [2][]const u8 = undefined;
    var given: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len < 2 or a[0] != '-') {
            if (given == 2) return fail("rewrite takes two files", .{});
            paths[given] = a;
            given += 1;
        } else if (std.mem.eql(u8, a, "--stream")) {
            wanted = .stream;
        } else if (std.mem.eql(u8, a, "--file")) {
            wanted = .file;
        } else if (std.mem.eql(u8, a, "--codec") or std.mem.eql(u8, a, "--level")) {
            i += 1;
            if (i == args.len) return fail("{s} needs a value", .{a});
            if (a[2] == 'l') {
                options.level = try number(i32, a, args[i]);
            } else options.codec = std.meta.stringToEnum(parquet.ipc.Writer.Codec, args[i]) orelse return fail("unknown codec {s}", .{args[i]});
        } else return fail("unknown option for Arrow {s}", .{a});
    }
    if (given != 2) return fail("rewrite takes two files", .{});
    const cwd = Io.Dir.cwd();
    const f = cwd.openFile(io, paths[0], .{}) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    defer f.close(io);
    var reader: Reader = .{ .file = f, .io = io };
    const size = f.length(io) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    const source: parquet.Source = .{ .size = size, .from = .{ .reader = .{ .context = &reader, .read = Reader.read } } };
    var head: [8]u8 = @splat(0);
    source.read(0, head[0..@min(size, head.len)]) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    const format = arrowFormat(&head, size) orelse return fail("{s}: NotArrow", .{paths[0]});
    options.format = wanted orelse format;
    var in_buffer: [64 << 10]u8 = undefined;
    var in = f.reader(io, &in_buffer);
    var new = cwd.createFileAtomic(io, paths[1], .{ .replace = false }) catch |e| return fail("{s}: {t}", .{ paths[1], e });
    defer new.deinit(io);
    var buffer: [64 << 10]u8 = undefined;
    var out = new.file.writer(io, &buffer);
    writeArrow(init.gpa, format, &in.interface, &source, &out.interface, options) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    new.link(io) catch |e| return fail("{s}: {t}", .{ paths[1], e });
}

fn writeArrow(gpa: std.mem.Allocator, format: ArrowFormat, in: *Io.Reader, source: *const parquet.Source, out: *Io.Writer, options: parquet.ipc.Writer.Options) !void {
    var all: Batches = if (format == .stream)
        .{ .stream = try .init(gpa, in, .{}) }
    else
        .{ .file = .{ .of = try .open(gpa, source, .{}), .memory = .init(gpa) } };
    defer all.deinit();
    var w: parquet.ipc.Writer = try .init(gpa, out, all.schema(), options);
    defer w.deinit();
    while (try all.next()) |b| try w.batch(&b);
    try w.finish();
    try out.flush();
}

fn arrow(init: std.process.Init, w: *Io.Writer, name: []const u8, f: Io.File, source: *const parquet.Source, stream: bool, command: []const u8, skip: u64, most: u64, row_max: usize) !void {
    const Command = enum { schema, cat, check };
    const what = std.meta.stringToEnum(Command, command) orelse return fail("{s} is not for Arrow files", .{command});
    var buffer: [64 << 10]u8 = undefined;
    var in = f.reader(init.io, &buffer);
    var all: Batches = if (stream)
        .{ .stream = parquet.ipc.Stream.init(init.gpa, &in.interface, .{}) catch |e| return fail("{s}: {t}", .{ name, e }) }
    else
        .{ .file = .{ .of = parquet.ipc.File.open(init.gpa, source, .{}) catch |e| return fail("{s}: {t}", .{ name, e }), .memory = .init(init.gpa) } };
    defer all.deinit();
    if (what == .schema) return arrowFields(w, all.schema().fields, 0);
    var checker: parquet.arrow.Checker = .{ .gpa = init.gpa };
    defer checker.deinit();
    var before: u64 = skip;
    var left = most;
    var rows: u64 = 0;
    var batches: u64 = 0;
    while (all.next() catch |e| return fail("{s}: batch {d}: {t}", .{ name, batches, e })) |b| : (batches += 1) {
        rows += b.len;
        if (what == .check) {
            checker.check(&b) catch |e| return fail("{s}: batch {d}: {t}", .{ name, batches, e });
            continue;
        }
        var i: usize = @intCast(@min(before, b.len));
        before -= i;
        while (i < b.len and left > 0) : (i += 1) {
            parquet.arrow.writeRow(w, &b, i, .{ .row_max = row_max }) catch |e| switch (e) {
                error.WriteFailed => return error.WriteFailed,
                else => return fail("{s}: batch {d}, row {d}: {t}", .{ name, batches, i, e }),
            };
            try w.writeByte('\n');
            left -= 1;
        }
        if (left == 0) return;
    }
    if (what == .check) try w.print("{s}: {d} rows in {d} batches\n", .{ name, rows, batches });
}

fn arrowFields(w: *Io.Writer, fields: []const parquet.arrow.Field, depth: usize) Io.Writer.Error!void {
    for (fields) |*f| {
        try w.splatByteAll(' ', 2 * depth);
        try parquet.value.writeString(w, f.name);
        try w.print(" {t}", .{f.type});
        switch (f.type) {
            .int => |t| try w.print("({s}{d})", .{ if (t.signed) "i" else "u", t.bits }),
            .float => |t| try w.print("({t})", .{t}),
            .decimal => |t| try w.print("({d},{d})", .{ t.precision, t.scale }),
            .date => |t| try w.print("({t})", .{t}),
            .time => |t| try w.print("({t})", .{t.unit}),
            .duration => |t| try w.print("({t})", .{t}),
            .interval => |t| try w.print("({t})", .{t}),
            .timestamp => |t| {
                try w.print("({t}", .{t.unit});
                if (t.zone) |z| {
                    try w.writeByte(',');
                    try parquet.value.writeString(w, z);
                }
                try w.writeByte(')');
            },
            .fixed_size_binary, .fixed_size_list => |n| try w.print("({d})", .{n}),
            .@"union" => |t| try w.writeAll(if (t.dense) "(dense)" else "(sparse)"),
            else => {},
        }
        if (f.dictionary) |d| try w.print(" dictionary {d} by {s}{d}", .{ d.id, if (d.index.signed) "i" else "u", d.index.bits });
        if (!f.nullable) try w.writeAll(" not null");
        try w.writeByte('\n');
        try arrowFields(w, f.children, depth + 1);
    }
}

fn number(comptime T: type, name: []const u8, v: []const u8) Failure!T {
    return std.fmt.parseInt(T, v, 10) catch return fail("{s}: not a number that is allowed: {s}", .{ name, v });
}

fn rewrite(init: std.process.Init, args: []const [:0]const u8) (Failure || error{OutOfMemory})!void {
    const io = init.io;
    const gpa = init.gpa;
    var options: parquet.Writer.Options = .{};
    var paths: [2][]const u8 = undefined;
    var given: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len < 2 or a[0] != '-') {
            if (given == 2) return fail("rewrite takes two files", .{});
            paths[given] = a;
            given += 1;
            continue;
        }
        if (std.mem.eql(u8, a, "--v2")) {
            options.page_version = .v2;
            continue;
        }
        const Option = enum { @"--codec", @"--level", @"--encoding", @"--page-size", @"--page-rows", @"--bloom" };
        const o = std.meta.stringToEnum(Option, a) orelse return fail("unknown option {s}", .{a});
        i += 1;
        if (i == args.len) return fail("{s} needs a value", .{a});
        const v = args[i];
        switch (o) {
            .@"--codec" => options.column.codec = std.meta.stringToEnum(parquet.format.Codec, v) orelse return fail("unknown codec {s}", .{v}),
            .@"--encoding" => options.column.encoding = std.meta.stringToEnum(parquet.Writer.Encoding, v) orelse return fail("unknown encoding {s}", .{v}),
            .@"--level" => options.level = try number(i32, a, v),
            .@"--page-size" => options.page_size = try number(u31, a, v),
            .@"--page-rows" => options.page_rows = @max(1, try number(u31, a, v)),
            .@"--bloom" => options.column.bloom = try number(u32, a, v),
        }
    }
    if (given != 2) return fail("rewrite takes two files", .{});
    const cwd = Io.Dir.cwd();
    const f = cwd.openFile(io, paths[0], .{}) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    defer f.close(io);
    var reader: Reader = .{ .file = f, .io = io };
    const size = f.length(io) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    const source: parquet.Source = .{ .size = size, .from = .{ .reader = .{ .context = &reader, .read = Reader.read } } };
    var file = parquet.File.open(gpa, &source, .{}) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    defer file.deinit();

    const s = &file.schema;
    const columns = try gpa.alloc(parquet.Writer.ColumnOptions, s.leaves.len);
    defer gpa.free(columns);
    for (columns, s.leaves) |*c, l| {
        c.* = options.column;
        if (!parquet.Writer.allowed(s.nodes[l].type.?, c.encoding)) c.encoding = .auto;
        if (s.nodes[l].type == .boolean) c.bloom = null;
    }
    options.columns = columns;

    // The new file has its name only when it is complete.
    var new = cwd.createFileAtomic(io, paths[1], .{ .replace = false }) catch |e| return fail("{s}: {t}", .{ paths[1], e });
    defer new.deinit(io);
    var buffer: [64 << 10]u8 = undefined;
    var out = new.file.writer(io, &buffer);
    write(gpa, &file, &out.interface, options) catch |e| return fail("{s}: {t}", .{ paths[0], e });
    new.link(io) catch |e| return fail("{s}: {t}", .{ paths[1], e });
}

fn write(gpa: std.mem.Allocator, file: *const parquet.File, out: *Io.Writer, options: parquet.Writer.Options) !void {
    var w: parquet.Writer = try .init(gpa, out, file.meta.schema, options);
    defer w.deinit();
    for (0..file.meta.row_groups.len) |g| {
        try w.appendGroup(file, g, .{});
        try w.endGroup();
    }
    try w.finish(file.meta.key_value_metadata);
    try out.flush();
}

/// Names come from the file: nothing in them reaches the terminal as it is.
fn schema(w: *Io.Writer, file: *const parquet.File) Io.Writer.Error!void {
    const s = &file.schema;
    for (s.nodes[1..], 1..) |*n, k| {
        var at: u32 = @intCast(k);
        while (s.nodes[at].parent != 0) : (at = s.nodes[at].parent) try w.writeAll("  ");
        try parquet.value.writeString(w, n.name);
        try w.print(" {t}", .{n.repetition});
        if (n.type) |t| try w.print(" {t}", .{t}) else try w.writeAll(" group");
        if (n.type == .fixed_len_byte_array) try w.print("({d})", .{n.length});
        switch (n.logical) {
            .none => {},
            .decimal => |d| try w.print(" decimal({d},{d})", .{ d.precision, d.scale }),
            .time, .timestamp => |t| try w.print(" {t}({t}{s})", .{ n.logical, t.unit, if (t.utc) ",utc" else "" }),
            .int => |t| try w.print(" {s}{d}", .{ if (t.signed) "int" else "uint", t.bits }),
            .finite_vector => |x| try w.print(" finite_vector({d})", .{x}),
            else => try w.print(" {t}", .{n.logical}),
        }
        if (n.type != null) try w.print(" def={d} rep={d}", .{ n.def, n.rep });
        try w.writeByte('\n');
    }
}

fn meta(w: *Io.Writer, file: *const parquet.File) Io.Writer.Error!void {
    const m = &file.meta;
    try w.print("{{\"version\":{d},\"created_by\":", .{m.version});
    if (m.created_by) |c| try parquet.value.writeString(w, c) else try w.writeAll("null");
    try w.print(",\"rows\":{d},\"columns\":{d},\"row_groups\":[", .{ m.num_rows, file.schema.leaves.len });
    for (m.row_groups, 0..) |*g, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("\n {{\"rows\":{d},\"bytes\":{d},\"columns\":[", .{ g.num_rows, g.total_byte_size });
        for (g.columns, 0..) |*c, k| {
            if (k > 0) try w.writeByte(',');
            try w.writeAll("\n  {\"path\":[");
            const x = if (c.meta_data) |*x| x else {
                try w.writeAll("],\"encrypted\":true}");
                continue;
            };
            for (x.path_in_schema, 0..) |p, j| {
                if (j > 0) try w.writeByte(',');
                try parquet.value.writeString(w, p);
            }
            try w.writeAll("],\"type\":");
            try writeName(w, x.type);
            try w.writeAll(",\"codec\":");
            try writeName(w, x.codec);
            try w.writeAll(",\"encodings\":[");
            for (x.encodings, 0..) |e, j| {
                if (j > 0) try w.writeByte(',');
                try writeName(w, e);
            }
            try w.print("],\"values\":{d},\"compressed\":{d},\"uncompressed\":{d}}}", .{ x.num_values, x.total_compressed_size, x.total_uncompressed_size });
        }
        try w.writeAll("]}");
    }
    try w.writeAll("]}\n");
}

/// The name of an enum's value, or its number.
fn writeName(w: *Io.Writer, e: anytype) Io.Writer.Error!void {
    if (std.enums.tagName(@TypeOf(e), e)) |n| try w.print("\"{s}\"", .{n}) else try w.print("{d}", .{@intFromEnum(e)});
}

/// A line for each page, or for the whole column chunk where there is no index.
fn pages(w: *Io.Writer, path: []const u8, file: *const parquet.File) !void {
    for (file.meta.row_groups, 0..) |*g, i| for (file.schema.leaves, 0..) |node, l| {
        const found = file.pages(i, l) catch |e| return fail("{s}: row group {d}, column {d}: {t}", .{ path, i, l, e });
        if (found) |f| {
            var p = f;
            defer p.deinit();
            for (p.pages) |*x| {
                try pageHead(w, file, i, node, x.first_row, x.rows);
                try w.print(",\"offset\":{d},\"size\":{d}", .{ x.offset, x.size });
                try pageBounds(w, &file.schema.nodes[node], &x.bounds);
            }
        } else {
            const b = file.bounds(i, l) catch |e| return fail("{s}: row group {d}, column {d}: {t}", .{ path, i, l, e });
            try pageHead(w, file, i, node, 0, @intCast(g.num_rows));
            try pageBounds(w, &file.schema.nodes[node], &b);
        }
    };
}

fn pageHead(w: *Io.Writer, file: *const parquet.File, group: usize, node: u32, first: u64, rows: u64) !void {
    try w.print("{{\"group\":{d},\"column\":", .{group});
    var buffer: [4096]u8 = undefined;
    var name: Io.Writer = .fixed(&buffer);
    // What does not fit is cut off.
    file.schema.writePath(node, &name) catch {};
    try parquet.value.writeString(w, name.buffered());
    try w.print(",\"first_row\":{d},\"rows\":{d}", .{ first, rows });
}

fn pageBounds(w: *Io.Writer, node: *const parquet.Schema.Node, b: *const parquet.Bounds) !void {
    inline for (.{ "min", "max" }) |name| if (@field(b, name)) |x| {
        try w.writeAll(",\"" ++ name ++ "\":");
        parquet.value.writePlain(w, node, x) catch |e| switch (e) {
            error.WriteFailed => return error.WriteFailed,
            error.ValueTooLong => try w.writeAll("null"),
        };
    };
    if (b.nulls) |n| try w.print(",\"nulls\":{d}", .{n});
    if (b.nans) |n| try w.print(",\"nans\":{d}", .{n});
    try w.writeAll("}\n");
}

fn cat(init: std.process.Init, w: *Io.Writer, path: []const u8, file: *const parquet.File, columns: ?[]const u8, skip: u64, most: u64, row_max: usize, options: parquet.Rows.Options) !void {
    const s = &file.schema;
    const wanted = try init.gpa.alloc(bool, s.leaves.len);
    defer init.gpa.free(wanted);
    @memset(wanted, columns == null);
    if (columns) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |c| {
            const node = s.findNode(c) orelse return fail("{s}: no column {s}", .{ path, c });
            @memset(wanted[s.nodes[node].first_leaf..s.nodes[node].end_leaf], true);
        }
    }
    var left = most;
    var before = skip;
    for (0..file.meta.row_groups.len) |g| {
        if (left == 0) return;
        const size: u64 = @intCast(file.meta.row_groups[g].num_rows);
        if (before > 0 and before >= size) {
            before -= size;
            continue;
        }
        defer before = 0;
        const start = if (before > 0) parquet.Rows.initFromWith(init.gpa, file, g, wanted, before, options) else parquet.Rows.initWith(init.gpa, file, g, wanted, options);
        var rows = start catch |e| return fail("{s}: row group {d}: {t}", .{ path, g, e });
        defer rows.deinit();
        rows.row_max = row_max;
        while (left > 0) : (left -= 1) {
            const more = rows.next(w) catch |e| switch (e) {
                error.WriteFailed => |x| return x,
                else => |x| return fail("{s}: row group {d}: {t}", .{ path, g, x }),
            };
            if (!more) break;
            try w.writeByte('\n');
        }
    }
}

fn check(w: *Io.Writer, path: []const u8, file: *const parquet.File) !void {
    var values: u64 = 0;
    for (0..file.meta.row_groups.len) |g| for (0..file.schema.leaves.len) |l| {
        var c = file.column(g, l, .{}) catch |e| return fail("{s}: row group {d}, column {d}: {t}", .{ path, g, l, e });
        defer c.deinit();
        while (c.next() catch |e| return fail("{s}: row group {d}, column {d}: {t}", .{ path, g, l, e })) |b| values += b.values.len();
    };
    try w.print("{d} rows, {d} columns, {d} values\n", .{ file.meta.num_rows, file.schema.leaves.len, values });
}
