//! Damages workbooks and reads them.
//!
//!     zig build fuzz -- SEED SECONDS
//!
//! What must hold: no crash and no leak, also when memory runs out; the
//! output is JSON; no file takes long. The damage is mostly done to the
//! parts, before the archive is made, since an archive that is damaged
//! itself is refused early.

const std = @import("std");
const convert = @import("convert.zig");
const test_zip = @import("test_zip.zig");
const Allocator = std.mem.Allocator;

const rel = "<Relationship Id=\"r1\" Type=\"/worksheet\" Target=\"worksheets/sheet1.xml\"/>";
const parts = [_]test_zip.File{
    .{ .name = "xl/workbook.xml", .data = "<workbook><workbookPr date1904=\"1\"/><sheets><sheet name=\"S&amp;\" sheetId=\"1\" r:id=\"r1\"/><sheet name=\"T\" r:id=\"r1\"/></sheets></workbook>" },
    .{ .name = "xl/_rels/workbook.xml.rels", .data = "<Relationships>" ++ rel ++ "<Relationship Id=\"r2\" Type=\"/sharedStrings\" Target=\"/xl/./s/../s.xml\"/><Relationship Id=\"r3\" Type=\"/styles\" Target=\"t.xml\"/></Relationships>" },
    .{ .name = "xl/worksheets/sheet1.xml", .data = "<?xml version=\"1.0\"?><!DOCTYPE w [<!ENTITY a \"b\">]><w><sheetData><row r=\"1\"><c r=\"A1\" s=\"1\"><v>46259.7</v></c><c r=\"XFD1\" t=\"s\"><v>1</v></c></row><!-- c --><row><c t=\"inlineStr\"><is><r><t>a&#x1F600;\r\n</t></r><rPh><t>b</t></rPh></is></c><c t=\"b\"><v>1</v></c><c t=\"str\"><v><![CDATA[_xD83D__xDE00_]]></v></c><c s=\"3\"><v>-1.5</v></c><c s=\"2\"><v>0.99999999999</v></c></row><row r=\"1\"><c r=\"B1\" t=\"e\"><v>#N/A</v></c></row></sheetData></w>" },
    .{ .name = "xl/s.xml", .data = "<sst><si><t>x</t></si><si><r><t>_x000D_ </t></r></si></sst>" },
    .{ .name = "xl/t.xml", .data = "<s><numFmts><numFmt numFmtId=\"170\" formatCode=\"[$-409]yyyy\\-mm;@\"/></numFmts><cellXfs><xf numFmtId=\"0\"/><xf numFmtId=\"170\"/><xf numFmtId=\"22\"/><xf numFmtId=\"46\"/></cellXfs></s>" },
};
const pieces = [_][]const u8{ "<", ">", "/>", "\"", "'", "=", "&", ";", "&#", "&#x", "]]>", "<![CDATA[", "<!--", "-->", "<?", "<!DOCTYPE [", "_x", "_xD83D_", "\xff\xfe", "\xfe\xff", "\x00", "\r", " r=\"", "XFD1048576", "1048576", "2958465.9999999999", "1e308", "-1e99", "nan", "18446744073709551616", "<row>", "</row>", "<c>", "</c>", "<sheetData>", "../" };

fn damaged(a: Allocator, r: std.Random, whole: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, whole);
    for (0..r.uintAtMost(usize, 3)) |_| {
        const at = r.uintAtMost(usize, out.items.len);
        const n = @min(out.items.len - at, r.uintAtMost(usize, if (r.boolean()) 4 else 60));
        switch (r.uintLessThan(u8, 5)) {
            0 => try out.replaceRange(a, at, n, ""),
            1 => try out.replaceRange(a, at, 0, try a.dupe(u8, out.items[at..][0..n])),
            2 => if (n != 0) {
                out.items[at] = r.int(u8);
            },
            3 => {
                const from = r.uintAtMost(usize, out.items.len);
                const piece = try a.dupe(u8, out.items[from..@min(out.items.len, from + n)]);
                try out.replaceRange(a, at, 0, piece);
            },
            else => try out.replaceRange(a, at, @min(n, 1), pieces[r.uintLessThan(usize, pieces.len)]),
        }
    }
    return out.items;
}

fn seconds() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

fn round(r: std.Random, read: *usize) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var files = parts;
    const one = r.uintLessThan(usize, files.len);
    for (&files, 0..) |*f, i| if (i == one or r.uintLessThan(u8, 8) == 0) {
        f.data = try damaged(a, r, f.data);
    };
    const whole = try test_zip.build(a, files[0..]);
    const bytes = if (r.uintLessThan(u8, 4) == 0) try damaged(a, r, whole) else whole;

    var checked: std.heap.DebugAllocator(.{}) = .init;
    var failing: std.testing.FailingAllocator = .init(checked.allocator(), .{ .fail_index = if (r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, 80) else std.math.maxInt(usize) });
    const start = seconds();
    if (convert.xlsxToJson(failing.allocator(), bytes)) |json| {
        defer failing.allocator().free(json);
        if (failing.has_induced_failure) return error.FailureNotSaid;
        read.* += 1;
        const value = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        if (value.value.object.get("sheets").?.array.items.len > 1000) return error.ManySheets;
    } else |err| if (err == error.OutOfMemory and !failing.has_induced_failure) return err;
    if (seconds() - start > 10) return error.Slow;
    if (checked.deinit() != .ok) return error.Leak;
}

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const first = try std.fmt.parseInt(u64, args.next() orelse "1", 10);
    const limit = try std.fmt.parseFloat(f64, args.next() orelse "10");
    const start = seconds();
    var read: usize = 0;
    var seed = first;
    while (seconds() - start < limit) : (seed += 1) {
        var prng: std.Random.DefaultPrng = .init(seed);
        round(prng.random(), &read) catch |err| {
            std.debug.print("seed {d}: {}\n", .{ seed, err });
            return err;
        };
    }
    std.debug.print("{d} workbooks from seed {d}, {d} of them read, no failure\n", .{ seed - first, first, read });
}
