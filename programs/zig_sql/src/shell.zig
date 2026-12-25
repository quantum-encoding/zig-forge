//! `zig-sql [options] [FILE] [SQL...]`: run SQL against a database file, or in memory when
//! no file is named, from the arguments or line by line from standard input.

const std = @import("std");
const sql = @import("zig_sql");
const zdb = sql.zig_db;
const Allocator = std.mem.Allocator;

const Mode = enum { list, csv, tabs, quote, line, column };

const help =
    \\.help                 this text
    \\.headers on|off       show column names
    \\.mode MODE            list, csv, tabs, quote, line or column
    \\.nullvalue TEXT       what to show for NULL
    \\.quit                 leave
    \\.read FILE            run the statements in FILE
    \\.schema [TABLE]       the CREATE statements
    \\.separator TEXT       between columns in list mode
    \\.tables               names of tables and views
    \\
;

const usage =
    \\usage: zig-sql [-bail] [-header] [-mode MODE] [-nullvalue TEXT] [-readonly] [FILE] [SQL...]
    \\Without FILE, or with :memory:, the database lives in memory. Without SQL, statements
    \\and dot-commands (.help) are read from standard input.
    \\
;

const Shell = struct {
    a: Allocator,
    io: std.Io,
    c: *sql.Connection,
    out: *std.Io.Writer,
    mode: Mode = .list,
    headers: bool = false,
    null_text: []const u8 = "",
    separator: []const u8 = "|",
    bail: bool = false,
    failed: bool = false,
    quit: bool = false,
    read_depth: u8 = 0,

    fn fail(s: *Shell, comptime fmt: []const u8, args: anytype) !void {
        s.failed = true;
        try s.out.flush();
        std.debug.print("Error: " ++ fmt ++ "\n", args);
        if (s.bail) s.quit = true;
    }

    /// Run every statement in `text`.
    fn run(s: *Shell, text: []const u8) !void {
        var rest = text;
        while (rest.len > 0 and !s.quit) {
            var end: usize = 0;
            const st = (s.c.prepare(rest, &end) catch {
                try s.fail("{s}", .{s.c.errorMessage()});
                // Go on after the statement that did not compile.
                rest = rest[statementEnd(rest) orelse return ..];
                continue;
            }) orelse return;
            defer st.deinit();
            rest = rest[end..];
            s.show(st) catch |e| switch (e) {
                error.WriteFailed => return e,
                error.OutOfMemory => return error.OutOfMemory,
                else => try s.fail("{s}", .{s.c.errorMessage()}),
            };
        }
    }

    fn show(s: *Shell, st: *sql.Statement) !void {
        var arena = std.heap.ArenaAllocator.init(s.a);
        defer arena.deinit();
        if (s.mode == .column) return s.showColumns(st, arena.allocator());
        var first = true;
        while (try st.step()) {
            _ = arena.reset(.retain_capacity);
            if (first and s.headers and s.mode != .line) {
                for (0..st.columnCount()) |i| {
                    if (i > 0) try s.out.writeAll(s.between());
                    if (s.mode == .quote) try s.cell(arena.allocator(), .{ .text = st.columnName(i) }) else try s.field(st.columnName(i));
                }
                try s.out.writeByte('\n');
            }
            if (s.mode == .line and !first) try s.out.writeByte('\n');
            first = false;
            for (st.values(), 0..) |v, i| {
                if (s.mode == .line) {
                    try s.out.print("{s} = ", .{st.columnName(i)});
                } else if (i > 0) try s.out.writeAll(s.between());
                try s.cell(arena.allocator(), v);
                if (s.mode == .line) try s.out.writeByte('\n');
            }
            if (s.mode != .line) try s.out.writeByte('\n');
        }
    }

    fn between(s: *const Shell) []const u8 {
        return switch (s.mode) {
            .csv, .quote => ",",
            .tabs => "\t",
            else => s.separator,
        };
    }

    fn cell(s: *Shell, a: Allocator, v: sql.Value) !void {
        if (s.mode == .quote) {
            if (v == .blob) return s.out.print("x'{x}'", .{v.blob});
            var b: std.ArrayList(u8) = .empty;
            try sql.appendQuoted(&b, a, v);
            return s.out.writeAll(b.items);
        }
        try s.field((try v.asText(a)) orelse return s.out.writeAll(s.null_text));
    }

    fn field(s: *Shell, t: []const u8) !void {
        if (s.mode != .csv or std.mem.findAny(u8, t, ",\"\r\n") == null) return s.out.writeAll(t);
        try s.out.writeByte('"');
        for (t) |c| {
            if (c == '"') try s.out.writeByte('"');
            try s.out.writeByte(c);
        }
        try s.out.writeByte('"');
    }

    /// Needs every row to know the widths.
    fn showColumns(s: *Shell, st: *sql.Statement, a: Allocator) !void {
        const n = st.columnCount();
        var rows: std.ArrayList([][]const u8) = .empty;
        const widths = try a.alloc(usize, n);
        for (widths, 0..) |*w, i| w.* = if (s.headers) st.columnName(i).len else 0;
        while (try st.step()) {
            const row = try a.alloc([]const u8, n);
            for (st.values(), row, widths) |v, *o, *w| {
                o.* = if (try v.asText(a)) |t| try a.dupe(u8, t) else s.null_text;
                w.* = @max(w.*, std.unicode.utf8CountCodepoints(o.*) catch o.len);
            }
            try rows.append(a, row);
        }
        if (rows.items.len == 0) return;
        if (s.headers) {
            for (widths, 0..) |w, i| try s.padded(st.columnName(i), w, i + 1 == n);
            for (widths, 0..) |w, i| {
                try s.out.splatByteAll('-', w);
                try s.out.writeAll(if (i + 1 == n) "\n" else "  ");
            }
        }
        for (rows.items) |row| for (row, widths, 0..) |t, w, i| try s.padded(t, w, i + 1 == n);
    }

    fn padded(s: *Shell, t: []const u8, width: usize, last: bool) !void {
        try s.out.writeAll(t);
        if (last) return s.out.writeByte('\n');
        try s.out.splatByteAll(' ', width -| (std.unicode.utf8CountCodepoints(t) catch t.len) + 2);
    }

    fn dot(s: *Shell, line: []const u8) anyerror!void {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = it.next().?;
        const arg = std.mem.trim(u8, it.rest(), " \t'\"");
        const on = std.mem.eql(u8, arg, "on");
        if (is(cmd, ".help")) {
            try s.out.writeAll(help);
        } else if (is(cmd, ".quit") or is(cmd, ".exit")) {
            s.quit = true;
        } else if (is(cmd, ".headers") or is(cmd, ".header")) {
            s.headers = on;
        } else if (is(cmd, ".mode")) {
            s.mode = std.meta.stringToEnum(Mode, arg) orelse return s.fail("no such mode: {s}", .{arg});
        } else if (is(cmd, ".nullvalue")) {
            s.null_text = try s.a.dupe(u8, arg);
        } else if (is(cmd, ".separator")) {
            s.separator = try s.a.dupe(u8, arg);
        } else if (is(cmd, ".tables")) {
            try s.run("SELECT name FROM sqlite_schema WHERE type IN ('table', 'view') ORDER BY name");
        } else if (is(cmd, ".schema")) {
            const st = (s.c.prepare("SELECT sql || ';' FROM sqlite_schema WHERE sql IS NOT NULL AND (?1 = '' OR tbl_name = ?1 COLLATE NOCASE)", null) catch
                return s.fail("{s}", .{s.c.errorMessage()})).?;
            defer st.deinit();
            try st.bindValue(1, .{ .text = arg });
            while (st.step() catch return s.fail("{s}", .{s.c.errorMessage()})) try s.out.print("{s}\n", .{st.values()[0].text});
        } else if (is(cmd, ".read")) {
            if (s.read_depth >= 8) return s.fail(".read nested too deeply", .{});
            s.read_depth += 1;
            defer s.read_depth -= 1;
            const f = std.Io.Dir.cwd().openFile(s.io, arg, .{}) catch |e| return s.fail("cannot open {s}: {t}", .{ arg, e });
            defer f.close(s.io);
            try s.readFrom(f, false);
        } else try s.fail("unknown command: {s} (try .help)", .{cmd});
    }

    fn is(x: []const u8, y: []const u8) bool {
        return std.mem.eql(u8, x, y);
    }

    /// Statements end with a semicolon at the end of a line; dot-commands take one line.
    fn readFrom(s: *Shell, f: std.Io.File, prompt: bool) !void {
        const buf = try s.a.alloc(u8, 64 << 10);
        defer s.a.free(buf);
        var r = f.readerStreaming(s.io, buf);
        var pending: std.ArrayList(u8) = .empty;
        defer pending.deinit(s.a);
        var scan: Complete = .{};
        while (!s.quit) {
            if (prompt) try s.out.writeAll(if (pending.items.len == 0) "zig-sql> " else "    ...> ");
            try s.out.flush();
            const from = pending.items.len;
            const more = try readLine(&r.interface, &pending, s.a);
            const line = pending.items[from..];
            if (!more and line.len == 0) break;
            if (from == 0 and std.mem.startsWith(u8, line, ".")) {
                const cmd = try s.a.dupe(u8, std.mem.trimEnd(u8, line, "\r\n"));
                defer s.a.free(cmd);
                pending.clearRetainingCapacity();
                try s.dot(cmd);
                continue;
            }
            if (scan.feed(line) or !more) {
                try s.run(pending.items);
                pending.clearRetainingCapacity();
                scan = .{};
            }
            if (!more) break;
        }
        if (pending.items.len > 0 and !s.quit) try s.run(pending.items);
    }
};

/// Append one line with its newline; false at the end of the input.
fn readLine(r: *std.Io.Reader, out: *std.ArrayList(u8), a: Allocator) !bool {
    while (true) {
        const have = r.peekGreedy(1) catch |e| return if (e == error.EndOfStream) false else e;
        const nl = std.mem.findScalar(u8, have, '\n');
        const n = if (nl) |i| i + 1 else have.len;
        try out.appendSlice(a, have[0..n]);
        r.toss(n);
        if (nl != null) return true;
    }
}

/// Finds semicolons outside literals and comments, a piece of input at a time.
const Complete = struct {
    state: enum { code, line_comment, block_comment, quoted } = .code,
    quote: u8 = 0,
    /// The character before, 0 if it was part of a comment mark: each belongs to one mark only.
    prev: u8 = 0,
    /// Nothing but blanks and comments since the last semicolon.
    ended: bool = false,
    /// `ended` before a character that may begin a comment.
    ended_before: bool = false,

    /// Whether the text so far ends with a complete statement.
    fn feed(c: *Complete, text: []const u8) bool {
        for (text) |ch| _ = c.one(ch);
        return c.state == .code and c.ended;
    }

    /// True when `ch` is a semicolon that ends a statement.
    fn one(c: *Complete, ch: u8) bool {
        const prev = c.prev;
        c.prev = ch;
        switch (c.state) {
            .line_comment => if (ch == '\n') {
                c.state = .code;
            },
            .block_comment => if (ch == '/' and prev == '*') {
                c.state = .code;
                c.prev = 0;
            },
            .quoted => if (ch == c.quote) {
                c.state = .code;
            },
            .code => switch (ch) {
                '\'', '"', '`', '[' => {
                    c.state = .quoted;
                    c.quote = if (ch == '[') ']' else ch;
                    c.ended = false;
                },
                ';' => {
                    c.ended = true;
                    return true;
                },
                '-' => if (prev == '-') {
                    c.state = .line_comment;
                    c.ended = c.ended_before;
                } else {
                    c.ended_before = c.ended;
                    c.ended = false;
                },
                '*' => if (prev == '/') {
                    c.state = .block_comment;
                    c.prev = 0;
                    c.ended = c.ended_before;
                } else {
                    c.ended = false;
                },
                ' ', '\t', '\r', '\n' => {},
                '/' => {
                    c.ended_before = c.ended;
                    c.ended = false;
                },
                else => c.ended = false,
            },
        }
        return false;
    }
};

fn statementEnd(text: []const u8) ?usize {
    var c: Complete = .{};
    for (text, 1..) |ch, end| if (c.one(ch)) return end;
    return null;
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(a);
    var buf: [16 << 10]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    var s: Shell = .{ .a = std.heap.smp_allocator, .io = init.io, .c = undefined, .out = &stdout.interface };
    var db_opts: zdb.Options = .{};
    var i: usize = 1;
    while (i < argv.len and std.mem.startsWith(u8, argv[i], "-")) : (i += 1) {
        const o = std.mem.trimStart(u8, argv[i], "-");
        if (std.mem.eql(u8, o, "bail")) {
            s.bail = true;
        } else if (std.mem.eql(u8, o, "header")) {
            s.headers = true;
        } else if (std.mem.eql(u8, o, "readonly")) {
            db_opts.read_only = true;
        } else if (std.mem.eql(u8, o, "mode") and i + 1 < argv.len) {
            i += 1;
            s.mode = std.meta.stringToEnum(Mode, argv[i]) orelse return badUsage();
        } else if (std.mem.eql(u8, o, "nullvalue") and i + 1 < argv.len) {
            i += 1;
            s.null_text = argv[i];
        } else return badUsage();
    }
    const path: []const u8 = if (i < argv.len) argv[i] else ":memory:";
    var mem: zdb.MemStorage = .init(s.a);
    defer mem.deinit();
    var seed: [8]u8 = undefined;
    init.io.random(&seed);
    const opts: sql.Options = .{ .seed = @bitCast(seed), .busy_wait_ms = 5000 };
    const in_memory = std.mem.eql(u8, path, ":memory:");
    const db = if (in_memory) try zdb.Db.open(s.a, mem.storage(), .{}) else null;
    defer if (db) |d| d.close();
    s.c = (if (db) |d| sql.Connection.init(s.a, d, opts) else sql.Connection.openPath(s.a, path, db_opts, opts)) catch |e| {
        std.debug.print("Error: cannot open {s}: {s}\n", .{ path, switch (e) {
            error.NotADatabase => "file is not a database",
            error.Busy => "another process has it open exclusively",
            else => @errorName(e),
        } });
        return 1;
    };
    defer s.c.close();
    if (i + 1 < argv.len) {
        for (argv[i + 1 ..]) |text| {
            if (s.quit) break;
            if (std.mem.startsWith(u8, text, ".")) try s.dot(text) else try s.run(text);
        }
    } else {
        const in = std.Io.File.stdin();
        try s.readFrom(in, in.isTty(init.io) catch false);
    }
    try s.out.flush();
    return @intFromBool(s.failed);
}

fn badUsage() u8 {
    std.debug.print("{s}", .{usage});
    return 2;
}
