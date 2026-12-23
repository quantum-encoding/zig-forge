// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! Build gate: proves http_sentinel carries no C.
//!
//!   no-c-gate <source-root> [elf...]
//!
//! Fails when any .zig/.zon file under <source-root> uses a C binding, libc or
//! system-library link, or C source compilation; when any C, C++ or
//! Objective-C source or header is present; or when a given ELF has a program
//! interpreter (PT_INTERP) or names a shared library (DT_NEEDED). The patterns
//! are assembled at comptime so this file does not trip its own scan.

const std = @import("std");

const Finding = struct { path: []const u8, line: usize, what: []const u8 };

/// Text that marks C in Zig source or a build script. Matched anywhere,
/// comments included, so the gate cannot be satisfied by wording alone.
const banned = [_][]const u8{
    "@c" ++ "Import",
    "@c" ++ "Include",
    "extern \"" ++ "c\"",
    "extern \"" ++ "C\"",
    "std." ++ "c.",
    "linkSystem" ++ "Library",
    "linkLib" ++ "C",
    "addCSource" ++ "File",
    "addCSource" ++ "Files",
};

const c_extensions = [_][]const u8{ ".c", ".h", ".cc", ".cpp", ".cxx", ".hh", ".hpp", ".hxx", ".m", ".mm" };
const skip_dirs = [_][]const u8{ ".zig-cache", "zig-cache", "zig-out", ".git" };

/// `link_libc` followed by `=` and `true`, any spacing.
fn linksLibc(line: []const u8) bool {
    const key = "link_" ++ "libc";
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, line, start, key)) |at| {
        start = at + key.len;
        var rest = std.mem.trimStart(u8, line[start..], " \t");
        if (rest.len == 0 or rest[0] != '=') continue;
        rest = std.mem.trimStart(u8, rest[1..], " \t");
        if (std.mem.startsWith(u8, rest, "true")) return true;
    }
    return false;
}

fn scanText(gpa: std.mem.Allocator, findings: *std.ArrayList(Finding), path: []const u8, text: []const u8) !void {
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        line_no += 1;
        for (banned) |pattern| {
            if (std.mem.indexOf(u8, line, pattern) != null)
                try findings.append(gpa, .{ .path = try gpa.dupe(u8, path), .line = line_no, .what = pattern });
        }
        if (linksLibc(line))
            try findings.append(gpa, .{ .path = try gpa.dupe(u8, path), .line = line_no, .what = "link_" ++ "libc = true" });
    }
}

fn walk(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    prefix: []const u8,
    findings: *std.ArrayList(Finding),
    scanned: *usize,
) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const rel = try std.fs.path.join(gpa, &.{ prefix, entry.name });
        defer gpa.free(rel);
        switch (entry.kind) {
            .directory => {
                var skip = false;
                for (skip_dirs) |s| if (std.mem.eql(u8, entry.name, s)) {
                    skip = true;
                };
                if (skip) continue;
                var sub = try dir.openDir(io, entry.name, .{ .iterate = true });
                defer sub.close(io);
                try walk(gpa, io, sub, rel, findings, scanned);
            },
            .file => {
                const ext = std.fs.path.extension(entry.name);
                for (c_extensions) |c| if (std.mem.eql(u8, ext, c)) {
                    try findings.append(gpa, .{ .path = try gpa.dupe(u8, rel), .line = 0, .what = "C/C++/Objective-C source file" });
                };
                if (std.mem.eql(u8, ext, ".zig") or std.mem.eql(u8, ext, ".zon")) {
                    const text = try dir.readFileAlloc(io, entry.name, gpa, .limited(64 * 1024 * 1024));
                    defer gpa.free(text);
                    try scanText(gpa, findings, rel, text);
                    scanned.* += 1;
                }
            },
            else => {},
        }
    }
}

const ElfVerdict = struct { interp: bool, needed: usize };

/// Read the program headers of a 64-bit ELF (both Zigix targets are 64-bit)
/// and report PT_INTERP and the number of DT_NEEDED entries.
fn inspectElf(bytes: []const u8) !ElfVerdict {
    if (bytes.len < 64 or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.NotElf;
    if (bytes[4] != 2) return error.NotElf64; // EI_CLASS: ELFCLASS64
    const endian: std.builtin.Endian = switch (bytes[5]) { // EI_DATA
        1 => .little,
        2 => .big,
        else => return error.BadElfData,
    };
    const phoff = std.mem.readInt(u64, bytes[0x20..][0..8], endian);
    const phentsize = std.mem.readInt(u16, bytes[0x36..][0..2], endian);
    const phnum = std.mem.readInt(u16, bytes[0x38..][0..2], endian);
    if (phentsize < 56) return error.BadElfPhdr;

    var verdict: ElfVerdict = .{ .interp = false, .needed = 0 };
    for (0..phnum) |i| {
        const at = std.math.add(u64, phoff, std.math.mul(u64, i, phentsize) catch return error.BadElfPhdr) catch return error.BadElfPhdr;
        if (at + 56 > bytes.len) return error.BadElfPhdr;
        const ph = bytes[@intCast(at)..][0..56];
        const p_type = std.mem.readInt(u32, ph[0..4], endian);
        const p_offset = std.mem.readInt(u64, ph[8..16], endian);
        const p_filesz = std.mem.readInt(u64, ph[32..40], endian);
        switch (p_type) {
            3 => verdict.interp = true, // PT_INTERP
            2 => { // PT_DYNAMIC: 16-byte (d_tag, d_val) pairs
                if (p_offset + p_filesz > bytes.len) return error.BadElfDynamic;
                const dyn = bytes[@intCast(p_offset)..][0..@intCast(p_filesz)];
                var off: usize = 0;
                while (off + 16 <= dyn.len) : (off += 16) {
                    const tag = std.mem.readInt(i64, dyn[off..][0..8], endian);
                    if (tag == 0) break; // DT_NULL
                    if (tag == 1) verdict.needed += 1; // DT_NEEDED
                }
            },
            else => {},
        }
    }
    return verdict;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(gpa);
    var it = std.process.Args.Iterator.init(init.minimal.args);
    while (it.next()) |a| try args.append(gpa, a);
    if (args.items.len < 2) {
        std.debug.print("usage: no-c-gate <source-root> [elf...]\n", .{});
        return error.Usage;
    }

    var findings: std.ArrayList(Finding) = .empty;
    defer {
        for (findings.items) |f| gpa.free(f.path);
        findings.deinit(gpa);
    }
    var scanned: usize = 0;
    var root = try std.Io.Dir.cwd().openDir(io, args.items[1], .{ .iterate = true });
    defer root.close(io);
    try walk(gpa, io, root, "", &findings, &scanned);
    if (scanned == 0) {
        std.debug.print("no-c-gate: no .zig/.zon files under {s}; refusing to pass an empty scan\n", .{args.items[1]});
        return error.EmptyScan;
    }

    var elf_failures: usize = 0;
    for (args.items[2..]) |elf_path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, elf_path, gpa, .limited(512 * 1024 * 1024));
        defer gpa.free(bytes);
        const v = try inspectElf(bytes);
        if (v.interp or v.needed > 0) {
            elf_failures += 1;
            std.debug.print("no-c-gate: {s}: PT_INTERP={} DT_NEEDED={d}\n", .{ elf_path, v.interp, v.needed });
        }
    }

    for (findings.items) |f| std.debug.print("no-c-gate: {s}:{d}: {s}\n", .{ f.path, f.line, f.what });
    if (findings.items.len > 0 or elf_failures > 0) {
        std.debug.print("no-c-gate: FAIL ({d} source findings, {d} ELF failures)\n", .{ findings.items.len, elf_failures });
        return error.CFound;
    }
    var out_buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out.interface.print("no-c-gate: ok ({d} Zig files scanned, {d} ELF files static with no interpreter)\n", .{ scanned, args.items.len - 2 });
    try out.interface.flush();
}

test "linksLibc matches any spacing, not other fields" {
    try std.testing.expect(linksLibc("    .link_" ++ "libc = true,"));
    try std.testing.expect(linksLibc("m.link_" ++ "libc=true;"));
    try std.testing.expect(!linksLibc(".link_" ++ "libc = false,"));
    try std.testing.expect(!linksLibc(".link_" ++ "libcxx = true,"));
}
