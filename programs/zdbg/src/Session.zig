//! What is being debugged, stopped: threads, their stacks, and what the user looks at. A
//! core file, or with `Live` a process.

const std = @import("std");
const zdbg = @import("zdbg");
const Modules = @import("Modules.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const machine = zdbg.machine;
const variables = zdbg.variables;
const Session = @This();

gpa: Allocator,
io: Io,
modules: Modules,
arch: machine.Arch = .x86_64,
memory: machine.Memory = nothing,
threads: std.ArrayList(Thread) = .empty,
/// Index of the current thread.
current: usize = 0,
/// Belongs to one stop.
arena: std.heap.ArenaAllocator,
/// The stack of the current thread, once asked for.
stack: ?Stack = null,
/// Index into `stack.frames`.
selected: usize = 0,
/// So many inlined calls begin where the thread is, and are not shown as entered.
hidden: usize = 0,

pub const Thread = struct {
    id: i32,
    registers: machine.Registers,
    vectors: ?[32][16]u8 = null,
    thread_pointer: ?u64 = null,
};

/// One function call as the source has it. Inlined calls share what is below them.
pub const Frame = struct {
    physical: usize,
    /// 0 for the innermost inlined function at this place.
    level: usize,
    location: ?zdbg.dwarf.Location,
    symbol: ?zdbg.Symbolizer.Result.Symbol,
    module: ?*Modules.Module,
    how: zdbg.unwind.How,
};

pub const Stack = struct {
    frames: []Frame,
    physical: []variables.Frame,
    pcs: []u64,
    exact: []bool,
    registers: []machine.Registers,
    ended: ?zdbg.unwind.Walker.End,
};

pub const nothing: machine.Memory = .{ .ctx = @constCast(@as(*const anyopaque, "")), .readFn = struct {
    fn read(_: *anyopaque, _: u64, _: []u8) bool {
        return false;
    }
}.read };

const frames_max = 20_000;

pub fn init(gpa: Allocator, io: Io) Session {
    return .{ .gpa = gpa, .io = io, .modules = .init(gpa, io), .arena = .init(gpa) };
}

pub fn deinit(s: *Session) void {
    s.modules.deinit();
    s.threads.deinit(s.gpa);
    s.arena.deinit();
}

/// Forgets what belongs to the last stop.
pub fn moved(s: *Session) void {
    s.stack = null;
    s.selected = 0;
    s.hidden = 0;
    _ = s.arena.reset(.retain_capacity);
}

pub fn thread(s: *Session) ?*Thread {
    return if (s.current < s.threads.items.len) &s.threads.items[s.current] else null;
}

/// The calls of the current thread, or only the innermost ones.
pub fn frames(s: *Session, max: usize) !*Stack {
    if (s.stack) |*x| if (x.ended != null or x.physical.len >= max) return x;
    const t = s.thread() orelse return error.NoProcess;
    const arena = s.arena.allocator();
    var physical: std.ArrayList(variables.Frame) = .empty;
    var registers: std.ArrayList(machine.Registers) = .empty;
    var cfas: std.ArrayList(?u64) = .empty;
    var exact: std.ArrayList(bool) = .empty;
    var hows: std.ArrayList(zdbg.unwind.How) = .empty;
    var walk: zdbg.unwind.Walker = .init(s.modules.unwind.items, s.memory, t.registers);
    walk.code_mask = codeMask(s.arch);
    var next: ?*const zdbg.unwind.Frame = &walk.frame;
    while (next) |f| {
        try registers.append(arena, f.registers);
        try exact.append(arena, f.exact);
        try hows.append(arena, f.how);
        try cfas.append(arena, walk.cfa());
        if (registers.items.len >= @min(max, frames_max)) break;
        next = walk.next();
    }
    const pcs = try arena.alloc(u64, registers.items.len);
    var list: std.ArrayList(Frame) = .empty;
    for (registers.items, 0..) |*r, i| {
        pcs[i] = r.pc();
        const at = if (exact.items[i]) pcs[i] else pcs[i] -% 1;
        const module = s.modules.at(at);
        const symbolizer = if (module) |m| s.modules.symbolizer(m) else null;
        const found = try s.modules.lookup(at, arena);
        const locations = if (found) |x| x.locations else &.{};
        const first = if (i == 0) @min(s.hidden, locations.len -| 1) else 0;
        for (first..@max(locations.len, 1)) |level| try list.append(arena, .{
            .physical = i,
            .level = level,
            .location = if (level < locations.len) locations[level] else null,
            .symbol = if (found) |x| x.symbol else null,
            .module = module,
            .how = hows.items[i],
        });
        if (i == 0 and first == 0) if (list.items[0].location) |*l| if (s.row(at)) |x| {
            l.line = x.row.line;
            l.file = x.table.path(x.row.file, x.unit.comp_dir) orelse l.file;
        };
        try physical.append(arena, .{
            .d = if (symbolizer) |x| (if (x.info) |*d| d else &no_info) else &no_info,
            .slide = if (module) |m| m.slide else 0,
            .pc = at -% if (module) |m| m.slide else 0,
            .registers = r,
            .vectors = if (i == 0) (if (t.vectors) |*v| v else null) else null,
            .memory = s.memory,
            .cfa = cfas.items[i],
            .host = .{ .ctx = s, .threadLocal = threadLocal, .function = functionAt },
        });
    }
    for (physical.items, 0..) |*f, i| if (i + 1 < physical.items.len) {
        f.caller = &physical.items[i + 1];
        f.return_pc = if (exact.items[i + 1]) null else physical.items[i + 1].pc +% 1;
    };
    s.stack = .{ .frames = list.items, .physical = physical.items, .pcs = pcs, .exact = exact.items, .registers = registers.items, .ended = walk.ended };
    return &s.stack.?;
}

/// Shows or hides the inlined calls that begin here.
pub fn hide(s: *Session, n: usize) void {
    if (s.hidden == n) return;
    s.stack = null;
    s.hidden = n;
}

pub const Row = struct { table: *const zdbg.line.Table, row: *const zdbg.line.Row, unit: *zdbg.dwarf.Unit, d: *zdbg.Dwarf, module: *Modules.Module };

/// The row of the line table for an address in memory.
pub fn row(s: *Session, pc: u64) ?Row {
    const m = s.modules.at(pc) orelse return null;
    const x = s.modules.symbolizer(m) orelse return null;
    const d = if (x.info) |*d| d else return null;
    const a = pc -% m.slide;
    const u = (d.unitAt(a) catch null) orelse return null;
    const t = (d.linesOf(u) catch null) orelse return null;
    return .{ .table = t, .row = t.statement(a) orelse return null, .unit = u, .d = d, .module = m };
}

/// Stands for a module without debugging information. It has no units, so that nothing is
/// ever written to it.
var no_info: zdbg.Dwarf = .{ .gpa = undefined, .arena = undefined, .s = .{}, .code_start = 0, .units = &.{}, .work = 0 };

/// Pointer authentication codes are in the bits that addresses of programs do not use.
fn codeMask(a: machine.Arch) u64 {
    return if (a == .aarch64) ~@as(u64, (1 << 48) - 1) else 0;
}

pub fn frame(s: *Session) !*Frame {
    const x = try s.frames(if (s.selected == 0) 1 else std.math.maxInt(usize));
    return &x.frames[@min(s.selected, x.frames.len - 1)];
}

/// The function that the user looks at. Callers are needed for what the optimizer left to
/// be derived from them.
pub fn scope(s: *Session) !struct { *variables.Frame, usize } {
    const x = try s.frames(std.math.maxInt(usize));
    const f = x.frames[@min(s.selected, x.frames.len - 1)];
    return .{ &x.physical[f.physical], f.level };
}

/// Works for the program itself, whose block is at a known distance from the thread pointer.
/// Those of libraries are wherever the dynamic linker put them.
fn threadLocal(ctx: *anyopaque, slide: u64, offset: u64) ?u64 {
    const s: *Session = @ptrCast(@alignCast(ctx));
    const t = s.thread() orelse return null;
    const tp = t.thread_pointer orelse return null;
    const m = s.modules.list.items;
    if (m.len == 0 or m[0].slide != slide) return null;
    const tls = m[0].program.image.tls orelse return null;
    const alignment = @max(tls.alignment, 1);
    if (!std.math.isPowerOfTwo(alignment) or tls.size > 1 << 40 or alignment > 1 << 30) return null;
    return if (s.arch == .x86_64) tp -% std.mem.alignForward(u64, tls.size, alignment) +% offset else tp +% std.mem.alignForward(u64, 16, alignment) +% offset;
}

fn functionAt(ctx: *anyopaque, addr: u64) ?[]const u8 {
    const s: *Session = @ptrCast(@alignCast(ctx));
    const r = (s.modules.lookup(addr, s.arena.allocator()) catch return null) orelse return null;
    const x = r.symbol orelse return null;
    const arena = s.arena.allocator();
    return if (x.offset == 0) x.name else std.fmt.allocPrint(arena, "{s}+{d}", .{ x.name, x.offset }) catch null;
}

pub const CoreFile = struct {
    core: zdbg.core.Core,
    session: *Session,

    /// Loads the threads and the files that the core file names.
    pub fn open(s: *Session, arena: Allocator, data: []const u8, program: ?[]const u8) !*CoreFile {
        const c = try arena.create(CoreFile);
        c.* = .{ .core = try zdbg.core.parse(arena, data), .session = s };
        s.arch = c.core.arch;
        s.memory = .{ .ctx = c, .readFn = read };
        s.threads.clearRetainingCapacity();
        for (c.core.threads) |t| try s.threads.append(s.gpa, .{ .id = t.id, .registers = t.registers, .vectors = t.vectors, .thread_pointer = t.thread_pointer });
        s.modules.clear();
        const entry = c.core.auxiliary(9) orelse 0; // AT_ENTRY
        var last: []const u8 = "";
        var found = false;
        for (c.core.files, 0..) |m, i| {
            if (m.offset != 0 or std.mem.eql(u8, m.path, last)) continue;
            last = m.path;
            // The program itself, which may have moved since.
            var end = m.end;
            for (c.core.files[i..]) |n| {
                if (!std.mem.eql(u8, n.path, m.path)) break;
                end = n.end;
            }
            const main = entry >= m.start and entry < end;
            try s.modules.load(if (main and program != null) program.? else m.path, m.start);
            // Thread-local variables need to know which one is the program.
            if (main and s.modules.list.items.len > 1) {
                std.mem.swap(*Modules.Module, &s.modules.list.items[0], &s.modules.list.items[s.modules.list.items.len - 1]);
                std.mem.swap(zdbg.unwind.Module, &s.modules.unwind.items[0], &s.modules.unwind.items[s.modules.unwind.items.len - 1]);
            }
            found = found or main;
        }
        // Without a list of files there is still the program, if it is not moved.
        if (!found) if (program) |p| {
            const before = s.modules.list.items.len;
            try s.modules.load(p, 0);
            if (s.modules.list.items.len > before) {
                const x = s.modules.list.items[before];
                x.slide = if (entry != 0) entry -% x.program.image.entry else 0;
                s.modules.unwind.items[before].slide = x.slide;
            }
        };
        if (c.core.auxiliary(33)) |a| try s.modules.loadVdso(s.memory, a); // AT_SYSINFO_EHDR
        s.moved();
        return c;
    }

    fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
        const c: *CoreFile = @ptrCast(@alignCast(ctx));
        if (c.core.read(addr, out)) return true;
        // Code and constants are only in the file they came from.
        const m = c.session.modules.at(addr) orelse return false;
        return m.program.image.memory(addr -% m.slide, out);
    }

    /// Modules whose file is not the one that ran.
    pub fn different(c: *const CoreFile, m: *const Modules.Module) bool {
        const id = m.program.image.build_id;
        if (id.len == 0 or id.len > 64) return false;
        for (m.program.image.sections) |x| {
            if (!std.mem.eql(u8, x.name, ".note.gnu.build-id") or x.data.len < id.len) continue;
            var b: [64]u8 = undefined;
            if (!c.core.read(x.addr +% (x.data.len - id.len) +% m.slide, b[0..id.len])) return false;
            return !std.mem.eql(u8, b[0..id.len], id);
        }
        return false;
    }
};
