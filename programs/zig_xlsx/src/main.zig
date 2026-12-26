// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! zig-xlsx: General-purpose XLSX to JSON converter

const std = @import("std");
const xlsx = @import("xlsx");

extern "c" fn fdopen(fd: c_int, mode: [*:0]const u8) ?*FILE;
const FILE = std.c.FILE;

/// Exit codes: 0 done, 1 something could not be read or written, 2 wrong usage.
pub fn main(init: std.process.Init) !u8 {
    const allocator = std.heap.c_allocator;

    var args_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer args_list.deinit(allocator);
    var args_iter = std.process.Args.Iterator.init(init.minimal.args);
    while (args_iter.next()) |arg| {
        try args_list.append(allocator, arg);
    }

    const parsed = parseArgs(args_list.items) catch |err| return if (err == error.Help) 0 else 2;

    var file = xlsx.XlsxFile.open(allocator, parsed.file_path) catch |err| {
        std.debug.print("Error opening '{s}': {}\n", .{ parsed.file_path, err });
        return 1;
    };
    defer file.close();

    var selected: ?usize = null;
    if (parsed.sheet_name) |requested| {
        selected = for (file.workbook.sheets, 0..) |sheet, i| {
            if (std.mem.eql(u8, sheet.name, requested)) break i;
        } else {
            std.debug.print("Error: no sheet named '{s}'\n", .{requested});
            return 1;
        };
    }

    const output: *FILE = if (parsed.output_path) |path| blk: {
        const path_z = try allocator.allocSentinel(u8, path.len, 0);
        defer allocator.free(path_z);
        @memcpy(path_z, path);
        break :blk std.c.fopen(path_z.ptr, "wb") orelse {
            std.debug.print("Error: cannot write '{s}'\n", .{path});
            return 1;
        };
    } else fdopen(1, "wb") orelse {
        std.debug.print("Error: cannot open stdout\n", .{});
        return 1;
    };

    var writer = xlsx.JsonWriter.init(output, parsed.pretty);
    const complete = if (parsed.list_only) list: {
        writer.beginArray();
        for (file.workbook.sheets) |sheet| writer.string(sheet.name);
        writer.endArray();
        break :list true;
    } else try writeSheets(allocator, &writer, &file, parsed.headers, selected);
    writer.newline();

    if (std.c.fclose(output) != 0 or writer.failed) {
        std.debug.print("Error: the output could not be written\n", .{});
        return 1;
    }
    return if (complete) 0 else 1;
}

/// Writes every sheet, or the one `selected`, and says whether all could be read.
fn writeSheets(allocator: std.mem.Allocator, writer: *xlsx.JsonWriter, file: *const xlsx.XlsxFile, headers: bool, selected: ?usize) !bool {
    var complete = true;
    var budget: xlsx.Budget = .{};
    writer.beginObject();
    writer.key("sheets");
    writer.beginArray();
    for (file.workbook.sheets, 0..) |info, i| {
        if (selected != null and selected.? != i) continue;
        if (writer.failed) break;
        var sheet = file.readSheetAt(allocator, i, &budget) catch |err| {
            std.debug.print("Error reading sheet {d} '{f}': {}\n", .{ i + 1, std.zig.fmtString(info.name), err });
            complete = false;
            continue;
        };
        defer sheet.deinit(allocator);

        writer.beginObject();
        writer.key("name");
        writer.string(info.name);
        writer.key("rows");
        writer.beginArray();
        if (headers and sheet.rows.len > 0) {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            var width: usize = 0;
            for (sheet.rows) |row| width = @max(width, row.len);
            const keys = try headerKeys(arena.allocator(), sheet.rows[0], width);
            for (sheet.rows[1..]) |row| {
                writer.beginObject();
                for (row, keys[0..row.len]) |cell, key| {
                    writer.key(key);
                    if (cell) |v| writer.string(v) else writer.writeNull();
                }
                writer.endObject();
            }
        } else {
            for (sheet.rows) |row| {
                writer.beginArray();
                for (row) |cell| if (cell) |v| writer.string(v) else writer.writeNull();
                writer.endArray();
            }
        }
        writer.endArray();
        writer.endObject();
    }
    writer.endArray();
    writer.endObject();
    return complete;
}

/// A key for each column: its header, or its letters if it has none. No two
/// are equal, since a JSON object keeps one value for each key: a name that
/// is taken gets `_2`, `_3` and so on.
fn headerKeys(a: std.mem.Allocator, header: []const ?[]const u8, width: usize) ![]const []const u8 {
    const keys = try a.alloc([]const u8, width);
    var taken: std.StringHashMapUnmanaged(usize) = .empty;
    // Headers have the first choice, letters what is left.
    for ([_]bool{ true, false }) |from_header| for (keys, 0..) |*key, col| {
        const text = if (col < header.len) header[col] orelse "" else "";
        if ((text.len != 0) != from_header) continue;
        var letters: [4]u8 = undefined;
        const name = if (from_header) text else try a.dupe(u8, columnLabel(col, &letters));
        const first = try taken.getOrPut(a, name);
        if (!first.found_existing) {
            first.value_ptr.* = 2;
            key.* = name;
            continue;
        }
        var n = first.value_ptr.*;
        while (true) : (n += 1) {
            const candidate = try std.fmt.allocPrint(a, "{s}_{d}", .{ name, n });
            const other = try taken.getOrPut(a, candidate);
            if (other.found_existing) continue;
            other.value_ptr.* = 2;
            key.* = candidate;
            break;
        }
        taken.getPtr(name).?.* = n + 1;
    };
    return keys;
}

test "headerKeys: no key twice, headers before letters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const keys = try headerKeys(arena.allocator(), &.{ "k", null, "k", "B", "k_2", "" }, 7);
    for (keys, [_][]const u8{ "k", "B_2", "k_2", "B", "k_2_2", "F", "G" }) |got, want| try std.testing.expectEqualStrings(want, got);
}

const Args = struct {
    file_path: []const u8,
    sheet_name: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    headers: bool = false,
    list_only: bool = false,
    pretty: bool = false,
};

fn parseArgs(args: []const []const u8) error{ Help, Usage }!Args {
    var result = Args{ .file_path = "" };
    var got_file = false;

    var i: usize = 1; // skip program name
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            return error.Help;
        } else if (std.mem.eql(u8, arg, "--list") or std.mem.eql(u8, arg, "-l")) {
            result.list_only = true;
        } else if (std.mem.eql(u8, arg, "--headers") or std.mem.eql(u8, arg, "-H")) {
            result.headers = true;
        } else if (std.mem.eql(u8, arg, "--pretty") or std.mem.eql(u8, arg, "-p")) {
            result.pretty = true;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--sheet")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: -s requires a sheet name\n", .{});
                return error.Usage;
            }
            result.sheet_name = args[i];
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--output")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: -o requires a file path\n", .{});
                return error.Usage;
            }
            result.output_path = args[i];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            result.file_path = arg;
            got_file = true;
        } else {
            std.debug.print("Unknown option: {s}\n", .{arg});
            return error.Usage;
        }
    }

    if (!got_file) {
        std.debug.print("Error: No input file specified\n\n", .{});
        printHelp();
        return error.Usage;
    }

    return result;
}

fn columnLabel(col: usize, buf: []u8) []const u8 {
    var c = col;
    var len: usize = 0;
    while (true) {
        buf[len] = @intCast('A' + @as(u8, @intCast(c % 26)));
        len += 1;
        if (c < 26) break;
        c = c / 26 - 1;
    }
    // Reverse
    var lo: usize = 0;
    var hi: usize = len - 1;
    while (lo < hi) {
        const tmp = buf[lo];
        buf[lo] = buf[hi];
        buf[hi] = tmp;
        lo += 1;
        hi -= 1;
    }
    return buf[0..len];
}

fn printHelp() void {
    const help =
        \\zig-xlsx - XLSX to JSON converter
        \\
        \\Usage:
        \\  zig-xlsx <file.xlsx> [options]
        \\
        \\Options:
        \\  -s, --sheet <name>    Output only the named sheet
        \\  -o, --output <path>   Write JSON to file (default: stdout)
        \\  -H, --headers         Use first row as object keys
        \\  -l, --list            List sheet names only
        \\  -p, --pretty          Pretty-print JSON output
        \\  -h, --help            Show this help
        \\
        \\Examples:
        \\  zig-xlsx data.xlsx
        \\  zig-xlsx data.xlsx --list
        \\  zig-xlsx data.xlsx -s "Sheet1" --headers --pretty
        \\  zig-xlsx data.xlsx -o output.json
        \\
    ;
    std.debug.print("{s}", .{help});
}
