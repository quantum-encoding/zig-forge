//! Runs sqllogictest scripts (https://sqlite.org/sqllogictest/) against zig_sql, as the
//! engine named "sqlite", whose semantics it follows. Each script gets a new database in
//! memory. Counts every `statement` and `query` record that applies.

const std = @import("std");
const sql = @import("zig_sql");
const zdb = sql.zig_db;

pub const Stats = struct {
    passed: u64 = 0,
    failed: u64 = 0,
    /// Records meant for other engines.
    skipped: u64 = 0,
};

const Sort = enum { nosort, rowsort, valuesort };

const Lines = struct {
    text: []const u8,
    at: usize = 0,
    no: usize = 0,

    fn next(l: *Lines) ?[]const u8 {
        if (l.at >= l.text.len) return null;
        const end = std.mem.findScalarPos(u8, l.text, l.at, '\n') orelse l.text.len;
        const line = l.text[l.at..end];
        l.at = end + 1;
        l.no += 1;
        return std.mem.trimEnd(u8, line, "\r");
    }
};

pub const Runner = struct {
    a: std.mem.Allocator,
    /// Failures to describe on stderr.
    report: u32 = 20,
    name: []const u8 = "",

    pub fn run(r: *Runner, script: []const u8) !Stats {
        var mem: zdb.MemStorage = .init(r.a);
        defer mem.deinit();
        const db = try zdb.Db.open(r.a, mem.storage(), .{});
        defer db.close();
        const c = try sql.Connection.init(r.a, db, .{});
        defer c.close();
        var arena = std.heap.ArenaAllocator.init(r.a);
        defer arena.deinit();
        var stats: Stats = .{};
        var lines: Lines = .{ .text = script };
        var threshold: usize = 0;
        var skip = false;
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0 or line[0] == '#') continue;
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const verb = words.next().?;
            if (eql(verb, "skipif")) {
                if (eql(words.next() orelse "", "sqlite")) skip = true;
                continue;
            }
            if (eql(verb, "onlyif")) {
                if (!eql(words.next() orelse "", "sqlite")) skip = true;
                continue;
            }
            defer skip = false;
            if (eql(verb, "halt")) {
                if (skip) continue;
                break;
            }
            if (eql(verb, "hash-threshold")) {
                threshold = try std.fmt.parseInt(usize, words.next() orelse "0", 10);
                continue;
            }
            const is_query = eql(verb, "query");
            if (!is_query and !eql(verb, "statement")) return error.BadScript;
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const at = lines.no;
            const what = words.next() orelse "";
            const sort = std.meta.stringToEnum(Sort, words.next() orelse "nosort") orelse .nosort;

            var text: std.ArrayList(u8) = .empty;
            var has_result = false;
            while (lines.next()) |l| {
                if (l.len == 0) break;
                if (is_query and eql(l, "----")) {
                    has_result = true;
                    break;
                }
                try text.appendSlice(a, l);
                try text.append(a, '\n');
            }
            var want: std.ArrayList([]const u8) = .empty;
            if (has_result) while (lines.next()) |l| {
                if (l.len == 0) break;
                try want.append(a, l);
            };
            if (skip) {
                stats.skipped += 1;
                continue;
            }
            const problem = if (is_query) try query(a, c, text.items, what, sort, threshold, want.items) else statement(c, text.items, eql(what, "ok"));
            if (problem) |p| {
                stats.failed += 1;
                if (r.report > 0) {
                    r.report -= 1;
                    std.debug.print("{s}:{d}: {s}\n{s}\n", .{ r.name, at, p, text.items });
                }
            } else stats.passed += 1;
        }
        return stats;
    }

    fn statement(c: *sql.Connection, text: []const u8, ok: bool) ?[]const u8 {
        c.exec(text) catch return if (ok) c.errorMessage() else null;
        return if (ok) null else "succeeded, but an error was expected";
    }

    /// Null when the result is as expected.
    fn query(a: std.mem.Allocator, c: *sql.Connection, text: []const u8, types: []const u8, sort: Sort, threshold: usize, want: []const []const u8) !?[]const u8 {
        const st = (c.prepare(text, null) catch return try a.dupe(u8, c.errorMessage())) orelse return "no statement";
        defer st.deinit();
        var cells: std.ArrayList([]const u8) = .empty;
        while (st.step() catch return try a.dupe(u8, c.errorMessage())) {
            const row = st.values();
            if (row.len != types.len) return "wrong number of columns";
            for (row, types) |v, t| try cells.append(a, try cell(a, v, t));
        }
        const n = types.len;
        switch (sort) {
            .nosort => {},
            .valuesort => std.mem.sortUnstable([]const u8, cells.items, {}, less),
            .rowsort => {
                const rows = try a.alloc([]const []const u8, cells.items.len / n);
                for (rows, 0..) |*r, i| r.* = cells.items[i * n ..][0..n];
                std.mem.sort([]const []const u8, rows, {}, lessRow);
                const flat = try a.alloc([]const u8, cells.items.len);
                for (rows, 0..) |r, i| @memcpy(flat[i * n ..][0..n], r);
                cells.items = flat;
            },
        }
        const hashed = want.len == 1 and std.mem.find(u8, want[0], " values hashing to ") != null;
        if (hashed or (threshold > 0 and cells.items.len > threshold)) {
            var md5 = std.crypto.hash.Md5.init(.{});
            for (cells.items) |x| {
                md5.update(x);
                md5.update("\n");
            }
            var sum: [16]u8 = undefined;
            md5.final(&sum);
            const got = try std.fmt.allocPrint(a, "{d} values hashing to {s}", .{ cells.items.len, &std.fmt.bytesToHex(sum, .lower) });
            if (want.len == 1 and eql(got, want[0])) return null;
            return try std.fmt.allocPrint(a, "got {s}, want {s}", .{ got, if (want.len > 0) want[0] else "nothing" });
        }
        const same = cells.items.len == want.len and for (cells.items, want) |x, y| {
            if (!eql(x, y)) break false;
        } else true;
        if (same) return null;
        return try std.fmt.allocPrint(a, "got\n  {s}\nwant\n  {s}", .{ try std.mem.join(a, "\n  ", cells.items), try std.mem.join(a, "\n  ", want) });
    }

    /// A value as the C runner prints it for sqlite.
    fn cell(a: std.mem.Allocator, v: sql.Value, t: u8) ![]const u8 {
        if (v == .null) return "NULL";
        switch (t) {
            'I' => return std.fmt.allocPrint(a, "{d}", .{v.asInt()}),
            'R' => {
                var buf: [sql.format.fixed_buf_len]u8 = undefined;
                return a.dupe(u8, sql.format.formatFixed(&buf, v.asReal(), 3, 16));
            },
            else => {
                const s = (try v.asText(a)).?;
                if (s.len == 0) return "(empty)";
                const out = try a.dupe(u8, s);
                for (out) |*ch| if (ch.* < ' ' or ch.* > '~') {
                    ch.* = '@';
                };
                return out;
            },
        }
    }

    fn eql(x: []const u8, y: []const u8) bool {
        return std.mem.eql(u8, x, y);
    }
    fn less(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.lessThan(u8, x, y);
    }
    fn lessRow(_: void, x: []const []const u8, y: []const []const u8) bool {
        for (x, y) |p, q| switch (std.mem.order(u8, p, q)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
        return false;
    }
};

/// `zig-sql-slt FILE...`: one line per script and a total. Exit 1 when anything failed.
pub fn main(init: std.process.Init) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var total: Stats = .{};
    var scripts: usize = 0;
    var clean: usize = 0;
    for (argv[1..]) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(init.io, path, std.heap.smp_allocator, .limited(1 << 30));
        defer std.heap.smp_allocator.free(text);
        var r: Runner = .{ .a = std.heap.smp_allocator, .name = path, .report = 5 };
        const s = r.run(text) catch |e| {
            std.debug.print("{s}: {t}\n", .{ path, e });
            return 2;
        };
        scripts += 1;
        if (s.failed == 0) clean += 1 else std.debug.print("{s}: passed {d} failed {d} skipped {d}\n", .{ path, s.passed, s.failed, s.skipped });
        total.passed += s.passed;
        total.failed += s.failed;
        total.skipped += s.skipped;
    }
    std.debug.print("TOTAL scripts {d} clean {d} passed {d} failed {d} skipped {d}\n", .{ scripts, clean, total.passed, total.failed, total.skipped });
    return if (total.failed == 0) 0 else 1;
}
