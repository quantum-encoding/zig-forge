//! zsym: which function and source line an address belongs to.

const std = @import("std");
const zdbg = @import("zdbg");
const files = @import("files.zig");
const shown = files.shown;
const Io = std.Io;

const usage =
    \\usage: zsym [options] FILE [ADDRESS...]
    \\
    \\Prints the function and source line of each address, inlined functions first.
    \\Without addresses it reads them from standard input, one per line. An address is
    \\a hexadecimal number, or SYMBOL+OFFSET.
    \\
    \\  -b, --base ADDRESS   where the file was loaded; the addresses are from that run
    \\  -r, --return         the addresses are return addresses: look up the call before
    \\  -d, --debug FILE     the separate debug file
    \\      --arch ARCH      x86_64 or aarch64, from a universal file
    \\  -j, --json           one JSON object per address
    \\  -i, --info           describe the file
    \\  -h, --help
    \\
;

fn die(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zsym: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

fn number(s: []const u8) ?u64 {
    const digits = if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X")) s[2..] else s;
    // parseInt takes signs and underscores.
    for (digits) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u64, digits, 16) catch null;
}

const Tool = struct {
    s: *zdbg.Symbolizer,
    out: *Io.Writer,
    gpa: std.mem.Allocator,
    slide: u64,
    back: bool,
    json: bool,

    fn address(t: *Tool, text: []const u8) ?u64 {
        if (number(text)) |n| return n -% t.slide;
        const plus = std.mem.findScalarLast(u8, text, '+') orelse text.len;
        const offset = if (plus == text.len) 0 else number(text[plus + 1 ..]) orelse return null;
        const im = &t.s.symbols;
        for (im.symbols) |x| if (std.mem.eql(u8, im.symbolName(x), text[0..plus])) return x.addr +% offset;
        return null;
    }

    fn one(t: *Tool, text: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        const addr = t.address(text) orelse {
            if (t.json) {
                try std.json.Stringify.value(.{ .address = text, .@"error" = "no such address" }, .{}, t.out);
                return t.out.writeByte('\n');
            }
            return t.out.print("{f}: no such address\n", .{shown(text)});
        };
        const r = try t.s.lookup(if (t.back) addr -% 1 else addr, arena.allocator());
        if (t.json) return t.asJson(arena.allocator(), text, r);
        try t.out.print("{f}:", .{shown(text)});
        if (r.locations.len == 0) {
            if (r.symbol) |x| try t.out.print(" {f}+0x{x}\n", .{ shown(x.name), x.offset }) else try t.out.writeAll(" ??\n");
            return;
        }
        for (r.locations) |l| {
            const name = if (l.function) |f| f.name else if (r.symbol) |x| x.name else "??";
            try t.out.print(" {f}", .{shown(if (name.len != 0) name else "??")});
            if (l.file) |f| {
                try t.out.print(" at {f}", .{shown(try std.fmt.allocPrint(arena.allocator(), "{f}", .{f}))});
                if (l.line != 0) try t.out.print(":{d}", .{l.line});
                if (l.line != 0 and l.column != 0) try t.out.print(":{d}", .{l.column});
            }
            try t.out.writeAll(if (l.inlined) ", inlined into\n   " else "\n");
        }
    }

    const Frame = struct { function: ?[]const u8, linkage: ?[]const u8, file: ?[]const u8, line: u32, column: u16, discriminator: u32, declared: u32, inlined: bool };

    fn asJson(t: *Tool, arena: std.mem.Allocator, text: []const u8, r: zdbg.Symbolizer.Result) !void {
        const list = try arena.alloc(Frame, r.locations.len);
        for (list, r.locations) |*f, l| f.* = .{
            .function = if (l.function) |x| x.name else null,
            .linkage = if (l.function) |x| x.best() else null,
            .file = if (l.file) |x| try std.fmt.allocPrint(arena, "{f}", .{x}) else null,
            .line = l.line,
            .column = l.column,
            .discriminator = l.discriminator,
            .declared = if (l.function) |x| x.decl_line else 0,
            .inlined = l.inlined,
        };
        try std.json.Stringify.value(.{ .address = text, .symbol = if (r.symbol) |x| x.name else null, .offset = if (r.symbol) |x| x.offset else null, .frames = list }, .{}, t.out);
        try t.out.writeByte('\n');
    }
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var o: files.Options = .{};
    var base: ?u64 = null;
    var back = false;
    var json = false;
    var info = false;
    var path: ?[]const u8 = null;
    var addresses: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        const is = struct {
            fn is(x: []const u8, short: []const u8, long: []const u8) bool {
                return std.mem.eql(u8, x, short) or std.mem.eql(u8, x, long);
            }
        }.is;
        if (is(a, "-h", "--help")) {
            try Io.File.stdout().writeStreamingAll(init.io, usage);
            return 0;
        } else if (is(a, "-r", "--return")) {
            back = true;
        } else if (is(a, "-j", "--json")) {
            json = true;
        } else if (is(a, "-i", "--info")) {
            info = true;
        } else if (is(a, "-b", "--base") or is(a, "-d", "--debug") or is(a, "", "--arch")) {
            i += 1;
            if (i == args.len) die("{s} needs a value", .{a});
            if (is(a, "-b", "--base")) {
                base = number(args[i]) orelse die("not an address: {f}", .{shown(args[i])});
            } else if (is(a, "-d", "--debug")) {
                o.debug = args[i];
            } else o.arch = std.meta.stringToEnum(zdbg.image.Arch, args[i]) orelse die("unknown architecture: {f}", .{shown(args[i])});
        } else if (a.len > 1 and a[0] == '-') {
            die("unknown option: {f}", .{shown(a)});
        } else if (path == null) path = a else try addresses.append(arena, a);
    }
    const file = path orelse die("no file\n{s}", .{usage});
    const p = files.open(init.io, arena, file, o) catch |e| die("{f}: {s}", .{ shown(file), @errorName(e) });

    var buffer: [16384]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    if (info) {
        try describe(out, p);
        try out.flush();
        return 0;
    }
    var s = zdbg.Symbolizer.init(init.gpa, arena, p.image, p.debug, .{}) catch |e| die("{f}: {s}", .{ shown(p.debug_path), @errorName(e) });
    defer s.deinit();
    var t: Tool = .{ .s = &s, .out = out, .gpa = init.gpa, .slide = if (base) |b| b -% p.image.base() else 0, .back = back, .json = json };
    for (addresses.items) |a| try t.one(a);
    if (addresses.items.len == 0) {
        var in_buffer: [65536]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(init.io, &in_buffer);
        while (try stdin.interface.takeDelimiter('\n')) |l| {
            const text = std.mem.trim(u8, l, " \t\r");
            if (text.len != 0) try t.one(text);
        }
    }
    try out.flush();
    return 0;
}

fn describe(out: *Io.Writer, p: files.Program) !void {
    try out.print("{s} {s} {s}\n", .{ @tagName(p.image.format), @tagName(p.image.arch), @tagName(p.image.kind) });
    if (p.image.build_id.len != 0) try out.print("build ID {x}\n", .{p.image.build_id});
    try out.print("base 0x{x}, entry 0x{x}\n", .{ p.image.base(), p.image.entry });
    if (p.image.debug_link) |l| try out.print("debug link {f}\n", .{shown(l.name)});
    if (p.debug.file.ptr != p.image.file.ptr) try out.print("debug file {f}\n", .{shown(p.debug_path)});
    const symbols = if (p.debug.symbols.len != 0) p.debug.symbols else p.image.symbols;
    try out.print("{d} symbols\n", .{symbols.len});
    for (p.debug.sections) |x| if (x.data.len != 0 and std.mem.find(u8, x.name, "debug_") != null) {
        try out.print("{f} {d} bytes{s}\n", .{ shown(x.name), x.data.len, if (x.compression != .none) ", compressed" else "" });
    };
}
