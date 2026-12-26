//! Core files: what gdb says about the variables of programs that crashed.

const std = @import("std");
const zdbg = @import("zdbg");
const data = @import("data");
const exercise = @import("exercise");
const testing = std.testing;
const variables = zdbg.variables;
const Allocator = std.mem.Allocator;

const Crash = struct {
    core: zdbg.core.Core,
    im: *const zdbg.Image,
    s: zdbg.Symbolizer,
    frames: []variables.Frame,

    fn open(arena: Allocator, x: data.Crash) !*Crash {
        const file = try unpacked(arena, x.core);
        const im = try arena.create(zdbg.Image);
        im.* = try zdbg.parse(arena, x.file, null);
        const c = try arena.create(Crash);
        c.* = .{ .core = try zdbg.core.parse(arena, file), .im = im, .s = try .init(testing.allocator, arena, im.*, im.*, .{}), .frames = &.{} };
        errdefer c.s.deinit();
        const memory: zdbg.machine.Memory = .{ .ctx = c, .readFn = read };
        const modules = try arena.create([1]zdbg.unwind.Module);
        modules.* = .{try .init(arena, testing.allocator, im, im, 0)};
        const t = &c.core.threads[0];
        var w: zdbg.unwind.Walker = .init(modules, memory, t.registers);
        var frames: std.ArrayList(variables.Frame) = .empty;
        var f: ?*const zdbg.unwind.Frame = &w.frame;
        while (f) |y| : (f = w.next()) {
            const registers = try arena.create(zdbg.machine.Registers);
            registers.* = y.registers;
            try frames.append(arena, .{
                .d = &c.s.info.?,
                .slide = 0,
                .pc = y.registers.pc() -% @intFromBool(!y.exact),
                .registers = registers,
                .vectors = if (frames.items.len == 0) (if (t.vectors) |*v| v else null) else null,
                .memory = memory,
                .cfa = w.cfa(),
                .host = .{ .ctx = c, .function = function },
            });
        }
        for (frames.items, 0..) |*y, i| if (i + 1 < frames.items.len) {
            y.caller = &frames.items[i + 1];
            y.return_pc = frames.items[i + 1].pc +% 1;
        };
        c.frames = frames.items;
        return c;
    }

    fn read(ctx: *anyopaque, addr: u64, out: []u8) bool {
        const c: *Crash = @ptrCast(@alignCast(ctx));
        return c.core.read(addr, out) or c.im.memory(addr, out);
    }

    fn function(ctx: *anyopaque, addr: u64) ?[]const u8 {
        const c: *Crash = @ptrCast(@alignCast(ctx));
        return c.im.symbolName((c.im.symbolAt(addr) orelse return null));
    }
};

fn unpacked(arena: Allocator, b: []const u8) ![]u8 {
    var in: std.Io.Reader = .fixed(b);
    var d: std.compress.flate.Decompress = .init(&in, .gzip, try arena.alloc(u8, std.compress.flate.max_window_len));
    return d.reader.allocRemaining(arena, .limited(16 << 20));
}

test "the variables of crashed programs, as gdb has them" {
    for (data.crashes) |x| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const c = try Crash.open(arena, x);
        defer c.s.deinit();
        try testing.expectEqual(11, c.core.threads[0].signal);
        var lines = std.mem.tokenizeScalar(u8, x.variables, '\n');
        var have: std.StringHashMapUnmanaged(void) = .empty;
        var i: usize = 0;
        var level: usize = 0;
        var compared: usize = 0;
        while (lines.next()) |l| {
            if (l[0] == '@') {
                try expectEmpty(&have);
                if (l[1] != '0') {
                    level += 1;
                    if (level == (try c.s.lookup(c.frames[i].pc, arena)).locations.len) {
                        level = 0;
                        i += 1;
                    }
                }
                var list: std.ArrayList(variables.Variable) = .empty;
                const f = &c.frames[i];
                try variables.list(f, level, arena, &list);
                for (list.items) |v| {
                    var out: std.Io.Writer.Allocating = .init(arena);
                    try out.writer.print("{s} = ", .{v.name});
                    var p: variables.Printer = .{ .f = f, .w = &out.writer, .arena = arena };
                    if (v.value) |y| try p.value(y) else |e| try out.writer.writeAll(variables.explain(e));
                    try have.put(arena, out.written(), {});
                }
                continue;
            }
            compared += 1;
            // Without the length gdb takes one element.
            const wanted = if (std.mem.eql(u8, l, "vla = {0}")) "vla = <unknown length>" else l;
            if (!have.remove(wanted)) {
                var it = have.keyIterator();
                while (it.next()) |k| std.debug.print("have {s}\n", .{k.*});
                try testing.expectEqualStrings(wanted, "");
            }
        }
        try testing.expect(compared >= 12);
        try testing.expectEqual(i, c.frames.len - 1);
    }
}

fn expectEmpty(have: *const std.StringHashMapUnmanaged(void)) !void {
    var it = have.keyIterator();
    while (it.next()) |k| std.debug.print("gdb does not have {s}\n", .{k.*});
    try testing.expectEqual(0, have.count());
}

fn expectPath(c: *Crash, arena: Allocator, frame: usize, path: []const u8, wanted: []const u8) !void {
    const f = &c.frames[frame];
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer std.debug.print("in {s}\n", .{path});
    switch (try variables.Path.evaluate(f, 0, path, arena)) {
        .number, .address => return error.NotAValue,
        .value => |v| {
            var p: variables.Printer = .{ .f = f, .w = &out.writer, .arena = arena };
            try p.value(v);
        },
    }
    try testing.expectEqualStrings(wanted, out.written());
}

fn expectType(c: *Crash, arena: Allocator, frame: usize, path: []const u8, wanted: []const u8) !void {
    const f = &c.frames[frame];
    var out: std.Io.Writer.Allocating = .init(arena);
    try variables.typeName(f.d, (try variables.Path.evaluate(f, 0, path, arena)).value.type, &out.writer);
    try testing.expectEqualStrings(wanted, out.written());
}

test "paths to values, and the names of types" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = try Crash.open(arena, data.crashes[0]);
    defer c.s.deinit();
    // As in tests/crash.c. Frame 0 is walk(&b, 4, 30), frame 1 walk(&a, 3, 10), 2 is begin.
    try expectPath(c, arena, 0, "key", "30");
    try expectPath(c, arena, 0, "n->at.x", "-3");
    try expectPath(c, arena, 1, "n->next->at.y", "4");
    try expectPath(c, arena, 1, "(*n).tag[1]", "97 'a'");
    try expectPath(c, arena, 2, "a.inner", "-7");
    try expectPath(c, arena, 2, "bits.b", "-9");
    try expectPath(c, arena, 2, "*a.name", "102 'f'");
    try expectPath(c, arena, 2, "many[bits.a]", "0");
    try expectPath(c, arena, 2, "many[2]", "3");
    try expectPath(c, arena, 2, "counter", "42");
    try expectPath(c, arena, 2, " * & a . color ", "GREEN");
    try expectPath(c, arena, 2, "(&a)->at.x", "1");
    const f = &c.frames[2];
    for ([_]struct { []const u8, anyerror }{
        .{ "nothing", error.NoSuchName },
        .{ "a.nothing", error.NoSuchName },
        .{ "counter.x", error.NotAStructure },
        .{ "*counter", error.NotAPointer },
        .{ "&bits.a", error.NotAPointer },
        .{ "a.", error.NoSuchName },
        .{ "a b", error.NotAnExpression },
        .{ "many[2", error.NotAnExpression },
        .{ "", error.NotAnExpression },
        .{ "(", error.NotAnExpression },
        .{ "$nothing", error.NoSuchName },
    }) |x| testing.expectError(x[1], variables.Path.evaluate(f, 0, x[0], arena)) catch |e| {
        std.debug.print("in {s}\n", .{x[0]});
        return e;
    };
    try expectPath(c, arena, 2, "((counter))", "42");
    const deep: [40]u8 = @splat('(');
    const end: [40]u8 = @splat(')');
    try testing.expectError(error.NotAnExpression, variables.Path.evaluate(f, 0, &deep ++ "counter" ++ &end, arena));

    // An array that is not in memory has nothing before its first element.
    const other = try Crash.open(arena, data.crashes[1]);
    defer other.s.deinit();
    try expectPath(other, arena, 1, "many[1]", "2");
    try testing.expectError(error.Unavailable, variables.Path.evaluate(&other.frames[1], 0, "many[-1]", arena));

    try expectType(c, arena, 2, "a", "struct node");
    try expectType(c, arena, 2, "a.name", "const char *");
    try expectType(c, arena, 2, "a.next", "struct node *");
    try expectType(c, arena, 2, "a.call", "int (*)(int, int)");
    try expectType(c, arena, 2, "a.flags", "flags_t");
    try expectType(c, arena, 2, "a.color", "enum color");
    try expectType(c, arena, 2, "table", "int [3][4]");
    try expectType(c, arena, 0, "key", "long unsigned int");
}

test "where to stop for a line or a function, as gdb has it" {
    for (data.crashes) |x| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const c = try Crash.open(arena, x);
        defer c.s.deinit();
        const d = &c.s.info.?;
        var lines = std.mem.tokenizeScalar(u8, x.places, '\n');
        while (lines.next()) |l| {
            errdefer std.debug.print("in {s}: {s}\n", .{ x.name, l });
            const place = l[0 .. std.mem.findScalar(u8, l, ' ') orelse l.len];
            var found: std.ArrayList(u64) = .empty;
            if (std.mem.findScalar(u8, place, ':')) |i| {
                _ = try zdbg.places.ofLine(d, place[0..i], try std.fmt.parseInt(u32, place[i + 1 ..], 10), arena, &found);
            } else try zdbg.places.ofFunction(d, place, arena, &found);
            std.mem.sort(u64, found.items, {}, std.sort.asc(u64));
            var out: std.Io.Writer.Allocating = .init(arena);
            try out.writer.writeAll(place);
            for (found.items) |a| try out.writer.print(" {x}", .{a});
            try testing.expectEqualStrings(l, out.written());
        }
    }
}

test "behind the prologue, where Clang says it ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = for (data.programs) |p| {
        if (std.mem.eql(u8, p.name, "clang5")) break p;
    } else unreachable;
    const im = try zdbg.parse(arena, p.file, null);
    var s: zdbg.Symbolizer = try .init(testing.allocator, arena, im, im, .{});
    defer s.deinit();
    // The rows that llvm-dwarfdump --debug-line marks prologue_end.
    for ([_]struct { []const u8, u64 }{ .{ "crash", 0x1160 }, .{ "main", 0x1185 }, .{ "recurse", 0x1337 }, .{ "variadic", 0x13ed }, .{ "dynamic_frame", 0x14a6 } }) |x| {
        var found: std.ArrayList(u64) = .empty;
        try zdbg.places.ofFunction(&s.info.?, x[0], arena, &found);
        try testing.expect(std.mem.findScalar(u64, found.items, x[1]) != null);
    }
}

test "notes of a core file that are shorter than they should be" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try unpacked(arena, data.crashes[0].core);
    // Size, type and owner of a note.
    const status = std.mem.find(u8, file, "\x01\x00\x00\x00CORE\x00").?;
    const size = file[status - 4 ..][0..4];
    const right = size.*;
    std.mem.writeInt(u32, size, 300, .little);
    try testing.expectEqual(0, (try zdbg.core.parse(arena, file)).threads.len);
    size.* = right;
    try testing.expectEqual(1, (try zdbg.core.parse(arena, file)).threads.len);

    const files = std.mem.find(u8, file, "ELIFCORE\x00").?;
    const count = file[files + 12 ..][0..8];
    try testing.expect((try zdbg.core.parse(arena, file)).files.len > 0);
    std.mem.writeInt(u64, count, 1 << 62, .little);
    try testing.expectEqual(0, (try zdbg.core.parse(arena, file)).files.len);
}

test "damaged core files, and variables of damaged programs" {
    var prng: std.Random.DefaultPrng = .init(20261226);
    const random = prng.random();
    for (data.crashes) |x| for (0..150) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const core = exercise.damage(try unpacked(arena_state.allocator(), x.core), random);
        try exercise.all(testing.allocator, core, null, random);
        const file = exercise.damage(try arena_state.allocator().dupe(u8, x.file), random);
        try exercise.all(testing.allocator, file, null, random);
    };
}
