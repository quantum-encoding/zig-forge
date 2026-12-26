//! Core files of Linux: the threads of a program that crashed, and its memory.

const std = @import("std");
const bytes = @import("bytes.zig");
const elf = @import("elf.zig");
const image = @import("image.zig");
const machine = @import("machine.zig");
const Cursor = bytes.Cursor;

pub const Error = elf.Error || error{NotACore};

pub const Thread = struct {
    id: i32,
    signal: u16,
    registers: machine.Registers,
    /// xmm0 to xmm15, or v0 to v31.
    vectors: ?[32][16]u8 = null,
    /// Where the thread's own variables are.
    thread_pointer: ?u64 = null,
};

/// A part of a file in memory. The core file does not have the contents when they are the
/// same as in the file.
pub const Mapped = struct { start: u64, end: u64, offset: u64, path: []const u8 };

pub const Core = struct {
    arch: image.Arch,
    segments: []const image.Segment,
    /// The one that crashed is the first.
    threads: []const Thread,
    files: []const Mapped,
    /// The name and arguments, cut off at 15 and 79 bytes.
    name: []const u8 = "",
    arguments: []const u8 = "",
    signal_info: ?*const [128]u8 = null,
    auxv: []const u8 = "",

    /// Reads what the core file has. False when it lacks one of the bytes.
    pub fn read(c: *const Core, addr: u64, out: []u8) bool {
        var at = addr;
        var rest = out;
        while (rest.len > 0) {
            const s = c.segment(at) orelse return false;
            const from: usize = @intCast(at - s.addr);
            const n = @min(rest.len, s.data.len - from);
            @memcpy(rest[0..n], s.data[from..][0..n]);
            rest = rest[n..];
            at = std.math.add(u64, at, n) catch return rest.len == 0;
        }
        return true;
    }

    fn segment(c: *const Core, addr: u64) ?*const image.Segment {
        const i = std.sort.upperBound(image.Segment, c.segments, addr, struct {
            fn order(a: u64, s: image.Segment) std.math.Order {
                return std.math.order(a, s.addr);
            }
        }.order);
        if (i == 0) return null;
        const s = &c.segments[i - 1];
        return if (addr - s.addr < s.data.len) s else null;
    }

    /// The file whose contents are at an address, and where in it.
    pub fn mapped(c: *const Core, addr: u64) ?struct { *const Mapped, u64 } {
        for (c.files) |*m| if (addr >= m.start and addr < m.end) return .{ m, m.offset +% (addr - m.start) };
        return null;
    }

    /// An entry of the auxiliary vector, AT_ENTRY for example.
    pub fn auxiliary(c: *const Core, id: u64) ?u64 {
        var x: Cursor = .{ .b = c.auxv };
        while (x.left() >= 16) {
            const k = x.int(u64) catch return null;
            const v = x.int(u64) catch return null;
            if (k == id) return v;
            if (k == 0) return null;
        }
        return null;
    }
};

const threads_max = 1 << 16;
const note_segments_max = 16;

/// Everything but the file itself belongs to `arena`.
pub fn parse(arena: std.mem.Allocator, file: []const u8) Error!Core {
    const im = try elf.parse(arena, file);
    if (im.kind != .core) return error.NotACore;
    if (im.arch == .other) return error.Unsupported;
    const segments = try arena.dupe(image.Segment, im.segments);
    std.mem.sort(image.Segment, segments, {}, struct {
        fn before(_: void, a: image.Segment, b: image.Segment) bool {
            return a.addr < b.addr;
        }
    }.before);
    var c: Core = .{ .arch = im.arch, .segments = segments, .threads = &.{}, .files = &.{} };
    var threads: std.ArrayList(Thread) = .empty;
    var places = elf.SegmentNotes.of(file);
    for (0..note_segments_max) |_| {
        const s = places.next() orelse break;
        var notes: elf.Notes = .{ .c = .{ .b = s.data }, .alignment = s.alignment };
        while (notes.next()) |n| {
            if (!std.mem.eql(u8, n.owner, "CORE") and !std.mem.eql(u8, n.owner, "LINUX")) continue;
            const last: ?*Thread = if (threads.items.len > 0) &threads.items[threads.items.len - 1] else null;
            switch (n.type) {
                1 => { // NT_PRSTATUS begins a thread: signal, pid, four times, registers.
                    const size: usize = if (im.arch == .aarch64) 272 else 216;
                    if (n.desc.len < 112 + size) continue;
                    if (threads.items.len == threads_max) return error.Unsupported;
                    const regs = machine.fromLinux(im.arch, n.desc[112..][0..size]) orelse continue;
                    try threads.append(arena, .{
                        .id = std.mem.readInt(i32, n.desc[32..36], .little),
                        .signal = std.mem.readInt(u16, n.desc[12..14], .little),
                        .registers = regs,
                        .thread_pointer = if (im.arch == .x86_64) std.mem.readInt(u64, n.desc[112 + 21 * 8 ..][0..8], .little) else null,
                    });
                },
                2 => if (last) |t| {
                    t.vectors = machine.vectorsFromLinux(im.arch, n.desc);
                },
                0x401 => if (last) |t| if (im.arch == .aarch64 and n.desc.len >= 8) {
                    t.thread_pointer = std.mem.readInt(u64, n.desc[0..8], .little);
                },
                3 => if (n.desc.len >= 136) { // NT_PRPSINFO
                    c.name = std.mem.sliceTo(n.desc[40..56], 0);
                    c.arguments = std.mem.trimEnd(u8, std.mem.sliceTo(n.desc[56..136], 0), " ");
                },
                6 => c.auxv = n.desc,
                0x53494749 => if (n.desc.len >= 128 and c.signal_info == null) {
                    c.signal_info = n.desc[0..128];
                },
                0x46494c45 => c.files = mappedFiles(arena, n.desc) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => &.{},
                },
                else => {},
            }
        }
    }
    c.threads = threads.items;
    return c;
}

/// NT_FILE: count, page size, then start, end and page of each, then the names.
fn mappedFiles(arena: std.mem.Allocator, b: []const u8) (bytes.Error || std.mem.Allocator.Error)![]const Mapped {
    var c: Cursor = .{ .b = b };
    const n = try c.int(u64);
    const page = try c.int(u64);
    if (n > c.left() / 24) return error.Malformed;
    const list = try arena.alloc(Mapped, @intCast(n));
    for (list) |*m| m.* = .{ .start = try c.int(u64), .end = try c.int(u64), .offset = (try c.int(u64)) *| page, .path = "" };
    for (list) |*m| m.path = try c.string();
    return list;
}
