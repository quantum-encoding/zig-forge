//! Where to stop: the addresses of a source line or a function.

const std = @import("std");
const dwarf = @import("dwarf.zig");
const line = @import("line.zig");
const Dwarf = dwarf.Dwarf;
const Unit = dwarf.Unit;
const Allocator = std.mem.Allocator;

pub const Error = dwarf.Error;

/// Whether a path from the file is the one that the user means: the same, or its last parts.
pub fn sameFile(path: line.Path, wanted: []const u8) bool {
    var b: [4096]u8 = undefined;
    const full = std.fmt.bufPrint(&b, "{f}", .{path}) catch return false;
    if (!std.mem.endsWith(u8, full, wanted)) return false;
    return full.len == wanted.len or full[full.len - wanted.len - 1] == '/' or wanted.len > 0 and wanted[0] == '/';
}

/// The addresses at which the code of a line begins: one in each function, inlined call and
/// block that has some. When there is no code for the line, that of the next one that has.
/// Returns the line, or null when the file has none from there on.
pub fn ofLine(d: *Dwarf, file: []const u8, wanted: u32, arena: Allocator, out: *std.ArrayList(u64)) Error!?u32 {
    var best: u32 = std.math.maxInt(u32);
    const Found = struct { addr: u64, scope: u64 };
    var found: std.ArrayList(Found) = .empty;
    for (d.units) |*u| {
        // Damaged units are left out, the others are still good.
        d.prepare(u) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
        const t = (d.linesOf(u) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue) orelse continue;
        const same = try arena.alloc(bool, t.files.len + 1);
        var any = false;
        for (same, 0..) |*s, i| {
            s.* = if (t.path(i, u.comp_dir)) |p| sameFile(p, file) else false;
            any = any or s.*;
        }
        if (!any) continue;
        for (t.sequences) |s| for (t.rows[s.first..][0..s.count]) |r| {
            if (!r.flags.is_stmt or r.flags.end_sequence or r.line < wanted or r.line > best) continue;
            if (r.file >= same.len or !same[r.file]) continue;
            if (r.line < best) {
                best = r.line;
                found.clearRetainingCapacity();
            }
            const scope = try scopeAt(d, u, r.addr, arena);
            for (found.items) |*f| {
                if (f.scope != scope) continue;
                f.addr = @min(f.addr, r.addr);
                break;
            } else try found.append(arena, .{ .addr = r.addr, .scope = scope });
        };
    }
    if (found.items.len == 0) return null;
    for (found.items) |f| {
        const a = try afterEntry(d, f.addr, arena);
        if (std.mem.findScalar(u64, out.items, a) == null) try out.append(arena, a);
    }
    return best;
}

/// The innermost function, inlined call or block, as a number; 0 for none.
fn scopeAt(d: *Dwarf, u: *Unit, pc: u64, arena: Allocator) Error!u64 {
    var scopes: std.ArrayList(dwarf.Scope) = .empty;
    d.scopesAt(u, pc, arena, &scopes) catch |e| if (e == error.OutOfMemory) return e;
    return if (scopes.items.len == 0) 0 else scopes.items[scopes.items.len - 1].entry;
}

/// `fold` also means all of `fold<int>`, `fold<char>`.
fn sameFunction(name: []const u8, wanted: []const u8) bool {
    if (!std.mem.startsWith(u8, name, wanted)) return false;
    return name.len == wanted.len or wanted.len > 0 and name[wanted.len] == '<';
}

/// The functions with a name, and the places where they were inlined.
pub fn ofFunction(d: *Dwarf, name: []const u8, arena: Allocator, out: *std.ArrayList(u64)) Error!void {
    for (d.units) |*u| {
        d.prepare(u) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
        const s = d.scopesOf(u) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
        for (s.list) |x| {
            if (x.kind == .block or x.range_count == 0) continue;
            const n = d.nameOf(x.entry) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else continue;
            if (!sameFunction(n.name, name) and !(n.linkage.len != 0 and std.mem.eql(u8, n.linkage, name))) continue;
            // Compilers list the part first that has the beginning; the others, for unlikely
            // cases, may be at lower addresses.
            const low = s.ranges[x.ranges].low;
            const a = if (x.kind == .function) try afterEntry(d, low, arena) else low;
            if (std.mem.findScalar(u64, out.items, a) == null) try out.append(arena, a);
        }
    }
}

/// How many of the innermost inlined calls begin at `pc`. A debugger says of such a place
/// that the call is about to be made.
pub fn beginning(d: *Dwarf, u: *Unit, pc: u64, scopes: []const dwarf.Scope) usize {
    const all = d.scopesOf(u) catch return 0;
    var n: usize = 0;
    var i = scopes.len;
    outer: while (i > 0) {
        i -= 1;
        const s = scopes[i];
        if (s.kind == .function) break;
        const ranges = all.ranges[s.ranges..][0..s.range_count];
        for (ranges) |r| if (r.low < pc and pc <= r.high) {
            // The instruction before is in it as well.
            if (s.kind == .inlined) break :outer;
        };
        n += @intFromBool(s.kind == .inlined);
    }
    return n;
}

/// When `pc` is the first instruction of a function, the place where its variables have
/// their values: behind the instructions that make the frame. Otherwise `pc`.
pub fn afterEntry(d: *Dwarf, pc: u64, arena: Allocator) Error!u64 {
    const u = d.unitAt(pc) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return pc;
    } orelse return pc;
    var scopes: std.ArrayList(dwarf.Scope) = .empty;
    d.scopesAt(u, pc, arena, &scopes) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else pc;
    // DW_LANG_Mips_Assembler, which all assemblers use: there is no frame to wait for.
    if (scopes.items.len == 0 or u.language == 0x8001) return pc;
    const s = d.scopesOf(u) catch return pc;
    const f = scopes.items[0];
    const range = for (s.ranges[f.ranges..][0..f.range_count]) |r| {
        if (r.low == pc) break r;
    } else return pc;
    const t = (d.linesOf(u) catch return pc) orelse return pc;
    const sequence = for (t.sequences) |x| {
        if (pc >= x.low and pc < x.high) break t.rows[x.first..][0..x.count];
    } else return pc;
    for (sequence) |r| {
        if (r.addr >= range.high) break;
        if (r.addr >= pc and r.flags.prologue_end) return r.addr;
    }
    // With optimization the parts of a line are not in order, and where variables are is
    // known at each instruction: there is no better place than the first one.
    if (try optimized(d, u)) return pc;
    for (sequence) |r| {
        if (r.addr > pc and r.addr < range.high and r.flags.is_stmt) return r.addr;
    }
    return pc;
}

/// GCC writes its options into the file. Other compilers mark the end of the prologue.
fn optimized(d: *Dwarf, u: *Unit) Error!bool {
    var e: dwarf.Entry = .{};
    _ = try d.entryAt(u.root, &e);
    const p = d.string(u, e.get(.producer) orelse return false) orelse return false;
    var it = std.mem.tokenizeScalar(u8, p, ' ');
    var yes = false;
    while (it.next()) |x| if (std.mem.startsWith(u8, x, "-O")) {
        yes = !std.mem.eql(u8, x, "-O0");
    };
    return yes;
}
