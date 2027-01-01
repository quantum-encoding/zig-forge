//! Opening and saving on pretend files where every step in turn fails, or is the last one before
//! the machine stops. How zedit writes a file has tests of its own beside it; these are of what
//! the window promises: the old file or the new one, whole, and the text still there.

const std = @import("std");
const zedit = @import("zedit");
const e = @import("zedit_ui");
const MemFs = zedit.memfs.MemFs;
const File = e.file.File;
const testing = std.testing;
const expect = testing.expect;
const equal = testing.expectEqual;
const eq = testing.expectEqualStrings;
const gpa = testing.allocator;

const path = "/home/u/a.txt";
const old = "one\r\ntwo";
const new = "one!\r\ntwo";

fn disk(a: std.mem.Allocator) !MemFs {
    var m: MemFs = .{ .a = a };
    for ([_][]const u8{ "/", "/home", "/home/u", "/state" }) |p| _ = try m.put(p, .{ .kind = .dir });
    _ = try m.put(path, .{ .data = old, .mode = 0o640, .uid = 1000, .gid = 50 });
    return m;
}

fn begin(f: *File, m: *MemFs) !void {
    try f.init(gpa, .{ .fs = m.fs(), .state_dir = "/state", .seed = 3 });
}

fn type_(f: *File, off: u64, s: []const u8, ms: u64) !void {
    _ = try f.doc.replace(off, 0, s, .typing, .at(off), .at(off + s.len));
    f.keep(ms);
}

fn has(f: *File, want: []const u8) !void {
    const got = try f.doc.text.dupeRange(gpa, 0, f.doc.len());
    defer gpa.free(got);
    try eq(want, got);
}

test "what is saved is the text, byte for byte, with the file's mode and owner; a link stays one" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var m = try disk(arena.allocator());
    _ = try m.put("/home/u/link", .{ .kind = .link, .link = path });
    var f: File = undefined;
    try begin(&f, &m);
    defer f.deinit();
    try f.open("/home/u/link");
    try expect(!f.read_only and !f.unsaved());
    try type_(&f, 3, "!", 0);
    try expect(f.unsaved());
    try f.save(.{});
    try expect(!f.unsaved());
    try eq(new, m.content(path).?);
    const i = m.inodes.items[m.names.get(path).?];
    try equal(0o640, i.mode);
    try equal(50, i.gid);
    try equal(.link, m.inodes.items[m.names.get("/home/u/link").?].kind);
    // Nothing else is left behind.
    for (m.names.keys()) |k| try expect(std.mem.indexOf(u8, k, "zedit-") == null and !std.mem.startsWith(u8, k, "/state/"));
    // And again, over what it wrote itself.
    try type_(&f, 0, "x", 0);
    try f.save(.{});
    try eq("x" ++ new, m.content(path).?);
}

test "unsaved text of a file is found by either of its names" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var m = try disk(arena.allocator());
    _ = try m.put("/home/u/link", .{ .kind = .link, .link = path });
    var f: File = undefined;
    try begin(&f, &m);
    try f.open("/home/u/link");
    try type_(&f, 3, "!", 0);
    f.keep(2000);
    f.deinit();
    try begin(&f, &m);
    defer f.deinit();
    try f.open(path);
    try expect(f.offers());
}

test "a step that fails leaves the old file whole, and the text to be saved again" {
    for ([_]zedit.core.fs.Error{ error.NoSpace, error.Io }) |why| for ([_]bool{ false, true }) |from_then_on| {
        var step: usize = 0;
        while (true) : (step += 1) {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var m = try disk(arena.allocator());
            var f: File = undefined;
            try begin(&f, &m);
            defer f.deinit();
            try f.open(path);
            try type_(&f, 3, "!", 0);
            m.fail_at = m.ops + step;
            m.fail_with = why;
            m.fail_on = from_then_on;
            const r = f.save(.{});
            const never = m.ops <= m.fail_at.?;
            m.fail_at = null;
            if (r) |_| {
                try eq(new, m.content(path).?);
                if (never) break;
                continue;
            } else |_| {}
            try eq(old, m.content(path).?);
            try expect(f.unsaved());
            try has(&f, new);
            try f.save(.{});
            try eq(new, m.content(path).?);
        }
        try expect(step > 5);
    };
}

test "the machine stops at any step: the file is the old or the new one, and nothing typed is gone" {
    var step: usize = 0;
    while (true) : (step += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var m = try disk(arena.allocator());
        var f: File = undefined;
        try begin(&f, &m);
        try f.open(path);
        try type_(&f, 3, "!", 0);
        f.keep(2000);
        try expect(f.journal.failure == null and f.journal.file != null);
        m.crash_at = m.ops + step;
        f.save(.{}) catch {};
        const stopped = m.crashed;
        f.deinit();
        for ([_]zedit.memfs.Torn{ .old, .new, .half, .zeros }) |torn| for (0..@as(usize, 1) << @intCast(m.undecided())) |kept| {
            var after = try m.afterCrash(kept, torn);
            const now = after.content(path).?;
            try expect(std.mem.eql(u8, now, old) or std.mem.eql(u8, now, new));
            var g: File = undefined;
            try begin(&g, &after);
            defer g.deinit();
            try g.open(path);
            if (std.mem.eql(u8, now, new)) continue;
            try expect(g.offers());
            g.restore();
            try has(&g, new);
            try expect(g.unsaved());
            try g.save(.{});
            try eq(new, after.content(path).?);
        };
        if (!stopped) break;
    }
    try expect(step > 5);
}

test "what is refused, and in which words" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = try disk(a);
    _ = try m.put("/home/u/nul", .{ .data = "a\x00b" });
    _ = try m.put("/home/u/latin", .{ .data = "caf\xe9" });
    _ = try m.put("/home/u/pipe", .{ .kind = .other });
    const large = try a.alloc(u8, e.file.largest + 1);
    @memset(large, 'x');
    _ = try m.put("/home/u/large", .{ .data = large });
    _ = try m.put("/home/u/most", .{ .data = large[1..] });
    var f: File = undefined;
    try begin(&f, &m);
    defer f.deinit();
    try testing.expectError(error.NotText, f.open("/home/u/nul"));
    try testing.expectError(error.NotText, f.open("/home/u/latin"));
    const before = m.open_files.items.len;
    try testing.expectError(error.NotAFile, f.open("/home/u/pipe"));
    try equal(before, m.open_files.items.len);
    try testing.expectError(error.IsFolder, f.open("/home/u"));
    try testing.expectError(error.NotFound, f.open("/home/nobody/x"));
    try testing.expectError(error.TooLargeFile, f.open("/home/u/large"));
    try expect(std.mem.indexOf(u8, e.file.explain(error.TooLargeFile), "64 MB") != null);
    try expect(f.path == null);
    try f.open("/home/u/most");
    try equal(e.file.largest, f.doc.len());
}

test "characters cut by the parts a file is read in are whole" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..5) |shift| for ([_][]const u8{ "\u{20ac}", "\u{1f600}", "\u{e9}" }) |c| {
        var m = try disk(a);
        const s = try a.alloc(u8, (1 << 20) + 20);
        @memset(s, 'x');
        @memcpy(s[(1 << 20) - shift ..][0..c.len], c);
        _ = try m.put("/home/u/b", .{ .data = s });
        var f: File = undefined;
        try begin(&f, &m);
        defer f.deinit();
        try f.open("/home/u/b");
        try expect(f.doc.len() == s.len);
        // The same, damaged.
        s[(1 << 20) - shift + c.len - 1] = 'x';
        try testing.expectError(error.NotText, f.open("/home/u/b"));
    };
}
