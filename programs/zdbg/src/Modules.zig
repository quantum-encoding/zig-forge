//! The program and libraries that a process has loaded, with their debugging information,
//! found through /proc/PID/maps.

const std = @import("std");
const zdbg = @import("zdbg");
const files = @import("files.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Modules = @This();

gpa: Allocator,
io: Io,
/// What is loaded now; `files` keeps what was read, also for the next program.
list: std.ArrayList(*Module) = .empty,
unwind: std.ArrayList(zdbg.unwind.Module) = .empty,
known: std.StringArrayHashMapUnmanaged(?*Module) = .empty,
arena: std.heap.ArenaAllocator,
/// What may still be read, in bytes.
left: u64 = files.file_max,
/// Files that were too large for that.
skipped: u32 = 0,

pub const Module = struct {
    path: []const u8,
    program: files.Program,
    slide: u64 = 0,
    module: zdbg.unwind.Module,
    /// Made when it is first asked for.
    symbolizer: ?zdbg.Symbolizer = null,
};

pub fn init(gpa: Allocator, io: Io) Modules {
    return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
}

pub fn deinit(m: *Modules) void {
    for (m.known.values()) |x| if (x) |k| if (k.symbolizer) |*s| s.deinit();
    m.known.deinit(m.gpa);
    m.list.deinit(m.gpa);
    m.unwind.deinit(m.gpa);
    m.arena.deinit();
}

/// Reads the map again. `memory` is for the part that is in no file, the kernel's vDSO.
pub fn refresh(m: *Modules, pid: i32, memory: zdbg.machine.Memory) !void {
    var name: [64]u8 = undefined;
    const maps = try readProc(m.io, m.gpa, try std.fmt.bufPrint(&name, "/proc/{d}/maps", .{pid}));
    defer m.gpa.free(maps);
    m.clear();
    var it = std.mem.tokenizeScalar(u8, maps, '\n');
    var last: []const u8 = "";
    while (it.next()) |l| {
        // start-end rights offset device inode path
        var parts = std.mem.tokenizeScalar(u8, l, ' ');
        const range = parts.next() orelse continue;
        _ = parts.next();
        const offset = std.fmt.parseInt(u64, parts.next() orelse continue, 16) catch continue;
        _ = parts.next();
        _ = parts.next();
        const path = std.mem.trimStart(u8, parts.rest(), " ");
        // The first part of a file has its headers.
        if (path.len == 0 or offset != 0 or std.mem.eql(u8, path, last)) continue;
        last = path;
        const dash = std.mem.findScalar(u8, range, '-') orelse continue;
        const start = std.fmt.parseInt(u64, range[0..dash], 16) catch continue;
        if (path[0] == '/') try m.load(path, start) else if (std.mem.eql(u8, path, "[vdso]")) try m.loadVdso(memory, start);
    }
}

pub fn clear(m: *Modules) void {
    m.list.clearRetainingCapacity();
    m.unwind.clearRetainingCapacity();
}

/// Adds a file whose first byte is at `start`.
pub fn load(m: *Modules, path: []const u8, start: u64) !void {
    try m.add(try m.file(path) orelse return, start);
}

/// Adds the code that the kernel maps into each process and that is in no file.
pub fn loadVdso(m: *Modules, memory: zdbg.machine.Memory, start: u64) !void {
    try m.add(try m.vdso(memory, start) orelse return, start);
}

/// These files say that their size is 0, which readFileAlloc believes.
pub fn readProc(io: Io, gpa: Allocator, path: []const u8) ![]u8 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var b: [4096]u8 = undefined;
    var r = f.readerStreaming(io, &b);
    return r.interface.allocRemaining(gpa, .limited(64 << 20));
}

fn add(m: *Modules, x: *Module, start: u64) !void {
    x.slide = start -% x.program.image.base();
    x.module.slide = x.slide;
    try m.list.append(m.gpa, x);
    try m.unwind.append(m.gpa, x.module);
}

fn file(m: *Modules, path: []const u8) !?*Module {
    if (m.known.get(path)) |x| return x;
    const arena = m.arena.allocator();
    const own = try arena.dupe(u8, path);
    // Anything can be mapped; what is not a program is skipped from here on.
    const x: ?*Module = if (files.open(m.io, arena, own, .{ .left = &m.left })) |p| try m.make(own, p) else |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileTooBig => x: {
            m.skipped += 1;
            break :x null;
        },
        else => null,
    };
    try m.known.put(m.gpa, own, x);
    return x;
}

fn vdso(m: *Modules, memory: zdbg.machine.Memory, start: u64) !?*Module {
    if (m.known.get("[vdso]")) |x| return x;
    const arena = m.arena.allocator();
    // One or two pages, of which the headers do not tell.
    const b = try arena.alloc(u8, 16384);
    var size: usize = 0;
    while (size < b.len and memory.read(start +% size, b[size..][0..4096])) size += 4096;
    const im = zdbg.parse(arena, b[0..size], null) catch return null;
    const x = try m.make("[vdso]", .{ .image = im, .debug = im, .debug_path = "[vdso]" });
    try m.known.put(m.gpa, "[vdso]", x);
    return x;
}

fn make(m: *Modules, path: []const u8, p: files.Program) !?*Module {
    const arena = m.arena.allocator();
    const x = try arena.create(Module);
    x.* = .{ .path = path, .program = p, .module = undefined };
    x.module = zdbg.unwind.Module.init(arena, m.gpa, &x.program.image, &x.program.debug, 0) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return x;
}

pub fn at(m: *const Modules, addr: u64) ?*Module {
    for (m.list.items, m.unwind.items) |x, *u| if (u.holds(addr)) return x;
    return null;
}

pub fn symbolizer(m: *Modules, x: *Module) ?*zdbg.Symbolizer {
    if (x.symbolizer == null) x.symbolizer = zdbg.Symbolizer.init(m.gpa, m.arena.allocator(), x.program.image, x.program.debug, .{}) catch return null;
    return &x.symbolizer.?;
}

pub fn lookup(m: *Modules, addr: u64, arena: Allocator) !?zdbg.Symbolizer.Result {
    const x = m.at(addr) orelse return null;
    const s = m.symbolizer(x) orelse return null;
    return s.lookup(addr -% x.slide, arena) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

test "all files together have a limit" {
    var m: Modules = .init(std.testing.allocator, std.testing.io);
    defer m.deinit();
    const paths = [_][]const u8{ "tests/threads.c", "tests/./threads.c", "tests/../tests/threads.c" };
    const size = (try files.read(m.io, m.arena.allocator(), paths[0], files.file_max, null)).len;
    m.left = size * 2;
    for (paths, [_]u32{ 0, 0, 1 }) |p, skipped| {
        try m.load(p, 0);
        try std.testing.expectEqual(skipped, m.skipped);
    }
    try std.testing.expectEqual(0, m.left);
}
