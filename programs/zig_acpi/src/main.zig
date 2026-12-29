//! acpi [-e PATH]... [-r] [-s] [-t] [-m BYTE] TABLE...: loads tables from files, the DSDT first, and
//! prints the names, or evaluates those asked for. Nothing touches the machine's own
//! hardware: regions are memory of this program, filled with BYTE, and -t prints each access.
//! With -s, before the tables, writes stay in a Shadow, and one that gets out ends the program.
//! With -r an error calls \_ERR and goes on, as acpiexec does.
const std = @import("std");
const acpi = @import("root.zig");

const Machine = struct {
    gpa: std.mem.Allocator,
    out: *std.Io.Writer,
    bytes: std.AutoHashMapUnmanaged(struct { u8, u64 }, u8) = .empty,
    fill: u8 = 0,
    trace: bool = false,
    shadowed: bool = false,
    clock: u64 = 1_000_000_000,
    i: *acpi.Interpreter = undefined,

    fn of(ctx: ?*anyopaque) *Machine {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn read(ctx: ?*anyopaque, at: acpi.Place) error{Refused}!u64 {
        const m = of(ctx);
        var x: u64 = 0;
        for (0..at.bytes) |k| x |= @as(u64, m.bytes.get(.{ at.space, at.address + k }) orelse m.fill) << @intCast(8 * k);
        if (m.trace) m.out.print("read  {x} {x} {d} {x}\n", .{ at.space, at.address, at.bytes, x }) catch return error.Refused;
        return x;
    }
    fn write(ctx: ?*anyopaque, at: acpi.Place, x: u64) error{Refused}!void {
        const m = of(ctx);
        if (m.shadowed) @panic("a write got out of the shadow");
        if (m.trace) m.out.print("write {x} {x} {d} {x}\n", .{ at.space, at.address, at.bytes, x }) catch return error.Refused;
        for (0..at.bytes) |k| m.bytes.put(m.gpa, .{ at.space, at.address + k }, @truncate(x >> @intCast(8 * k))) catch return error.Refused;
    }
    fn plain(_: ?*anyopaque, _: u64, _: u8) bool {
        return true;
    }
    fn now(ctx: ?*anyopaque) u64 {
        of(ctx).clock += 1000;
        return of(ctx).clock;
    }
    fn notify(ctx: ?*anyopaque, node: *acpi.namespace.Node, x: u64) void {
        of(ctx).out.print("notify {s} {x}\n", .{ node.name, x }) catch {};
    }
    fn debug(ctx: ?*anyopaque, v: acpi.Value) void {
        const out = of(ctx).out;
        out.print("debug ", .{}) catch {};
        value(of(ctx).i, out, v) catch {};
        out.writeByte('\n') catch {};
    }
};

var told: ?*std.Io.Writer = null;

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(io, &buffer);
    const out = &file.interface;
    defer out.flush() catch {};
    var machine: Machine = .{ .gpa = gpa, .out = out };
    defer machine.bytes.deinit(gpa);
    var i: acpi.Interpreter = try .init(gpa, .{ .memory = 256 << 20, .steps = 200_000_000, .wait_ns = 3600 * std.time.ns_per_s }, .{
        .ctx = &machine,
        .read = Machine.read,
        .write = Machine.write,
        .now = Machine.now,
        .notify = Machine.notify,
        .debug = Machine.debug,
    });
    var shadow: acpi.Shadow = .{ .gpa = gpa, .machine = i.host, .plain = Machine.plain, .most = 16 << 20 };
    defer shadow.deinit();
    defer i.deinit();
    machine.i = &i;
    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.skip();
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);
    var failed = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "-e")) {
            try paths.append(gpa, args.next() orelse return usage(out));
            continue;
        }
        if (std.mem.eql(u8, arg, "-t")) {
            machine.trace = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-s")) {
            const version = i.host.version;
            i.host = shadow.of();
            i.host.version = version;
            machine.shadowed = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-r")) {
            told = out;
            i.on_error = number;
            i.host.version = 0x20261217;
            continue;
        }
        if (std.mem.eql(u8, arg, "-m")) {
            machine.fill = std.fmt.parseInt(u8, args.next() orelse return usage(out), 0) catch return usage(out);
            continue;
        }
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, arg, gpa, .limited(16 << 20));
        defer gpa.free(bytes);
        // A file may hold several, one after another.
        var rest: []const u8 = bytes;
        while (rest.len != 0) {
            i.load(rest, .all) catch |e| {
                try out.print("REFUSED {s} at {x}: {t}\n", .{ arg, bytes.len - rest.len, e });
                failed = true;
            };
            if (rest.len < 8) break;
            const len = std.mem.readInt(u32, rest[4..8], .little);
            if (len < 36 or len > rest.len) break;
            rest = rest[len..];
        }
    }
    if (paths.items.len == 0) try all(&i, out);
    for (i.problems[0..@min(i.problem_count, i.problems.len)]) |p| try out.print("LEFT OUT table {d} at {x}: {t}\n", .{ p.table, p.at, p.why });
    for (paths.items) |path| {
        const v = evaluate(&i, &machine, path) catch |e| {
            try out.print("{s}: FAILED {t} in {s} at {x}\n", .{ path, e, i.failed.method, i.failed.at });
            failed = true;
            continue;
        };
        defer i.drop(v);
        try out.print("{s} = ", .{path});
        try value(&i, out, v);
        try out.writeByte('\n');
    }
    if (paths.items.len == 0) try out.print("{d} names, {d} left out, {d} bytes\n", .{ i.space.count, i.problem_count, i.memory.used });
    return if (failed) 1 else 0;
}
/// acpiexec's number and name for an error (ACPICA, acexcep.h).
fn number(i: *const acpi.Interpreter, e: acpi.Error) acpi.Named {
    told.?.print("error {t} in {s} at {x}\n", .{ e, i.failed.method, i.failed.at }) catch {};
    return switch (e) {
        error.NotFound => .{ .number = 0x0005, .name = "AE_NOT_FOUND" },
        error.NoHandler => .{ .number = 0x0006, .name = "AE_NOT_EXIST" },
        error.Exists => .{ .number = 0x0007, .name = "AE_ALREADY_EXISTS" },
        error.NotSupported => .{ .number = 0x000F, .name = "AE_SUPPORT" },
        error.BadOperator => .{ .number = 0x3001, .name = "AE_AML_BAD_OPCODE" },
        error.WrongKind => .{ .number = 0x3003, .name = "AE_AML_OPERAND_TYPE" },
        error.BadValue => .{ .number = 0x3004, .name = "AE_AML_OPERAND_VALUE" },
        error.Uninitialized => .{ .number = 0x3005, .name = "AE_AML_UNINITIALIZED_LOCAL" },
        error.OutsideRegion => .{ .number = 0x3009, .name = "AE_AML_REGION_LIMIT" },
        error.OutOfRange => .{ .number = 0x300A, .name = "AE_AML_BUFFER_LIMIT" },
        error.OutsidePackage => .{ .number = 0x300B, .name = "AE_AML_PACKAGE_LIMIT" },
        error.DivideByZero => .{ .number = 0x300C, .name = "AE_AML_DIVIDE_BY_ZERO" },
        error.NoValue => .{ .number = 0x3012, .name = "AE_AML_NO_RETURN_VALUE" },
        error.BadLock => .{ .number = 0x3015, .name = "AE_AML_MUTEX_ORDER" },
        error.NotHeld => .{ .number = 0x3016, .name = "AE_AML_MUTEX_NOT_ACQUIRED" },
        error.BadResource => .{ .number = 0x301C, .name = "AE_AML_NO_RESOURCE_END_TAG" },
        error.Circular => .{ .number = 0x301E, .name = "AE_AML_CIRCULAR_REFERENCE" },
        else => .{ .number = 0x0001, .name = "AE_ERROR" },
    };
}
fn usage(out: *std.Io.Writer) !u8 {
    try out.print("acpi [-e PATH]... [-r] [-s] [-t] [-m BYTE] TABLE...\n", .{});
    return 2;
}
fn evaluate(i: *acpi.Interpreter, machine: *Machine, path: []const u8) !acpi.Value {
    try i.begin(try i.named(i.space.root, path), &.{}, .all);
    while (true) switch (try i.run()) {
        .done => |v| return v,
        // Nobody has to wait here: the clock goes on by itself.
        .again => |t| machine.clock = @max(machine.clock, t),
    };
}
fn all(i: *acpi.Interpreter, out: *std.Io.Writer) !void {
    var w = i.space.walk();
    while (true) {
        const depth = w.depth;
        const n = w.next() orelse break;
        if (depth == 0) continue;
        try out.print("{d} {s} ", .{ depth - 1, n.name });
        try show(out, n.object);
        try out.writeByte('\n');
    }
}
/// With everything in it.
fn value(i: *acpi.Interpreter, out: *std.Io.Writer, v: acpi.Value) !void {
    var stack: [64]struct { items: []const acpi.Value, at: usize = 0 } = undefined;
    var depth: usize = 0;
    var next: ?acpi.Value = v;
    var kept: std.ArrayList(acpi.Value) = .empty;
    defer {
        for (kept.items) |x| i.drop(x);
        kept.deinit(i.gpa);
    }
    while (true) {
        if (next) |x| {
            next = null;
            switch (x) {
                .none => try out.print("none", .{}),
                .integer => |n| try out.print("{x}", .{n}),
                .string => |s| try out.print("\"{s}\"", .{s.data}),
                .buffer => |b| try out.print("<{x}>", .{b.data}),
                // Looked up as an operand would be.
                .name => if (kept.items.len == 10_000) try out.print("...", .{}) else if (i.elementOf(x)) |there| {
                    try kept.append(i.gpa, there);
                    next = there;
                    continue;
                } else |_| try out.print("none", .{}),
                .ref => |r| switch (r) {
                    .node => |n| try out.print("ref:{s}", .{n.name}),
                    else => try out.print("ref:{t}", .{r}),
                },
                .package => |p| if (depth == stack.len) try out.print("...", .{}) else {
                    try out.print("[", .{});
                    stack[depth] = .{ .items = p.items };
                    depth += 1;
                },
            }
        }
        if (depth == 0) return;
        const t = &stack[depth - 1];
        if (t.at == t.items.len) {
            try out.print("]", .{});
            depth -= 1;
            continue;
        }
        if (t.at != 0) try out.print(" ", .{});
        next = t.items[t.at];
        t.at += 1;
    }
}
fn show(out: *std.Io.Writer, object: acpi.namespace.Object) !void {
    switch (object) {
        .method => |m| try out.print("Method {d}", .{m.arguments}),
        .native => try out.print("Method 1", .{}),
        .region => |r| if (r.table != null) try out.print("Region table {x}", .{r.length}) else try out.print("Region {x} {x} {x}", .{ r.space, r.address, r.length }),
        .field => |f| {
            switch (f.in) {
                .region => |r| try out.print("RegionField {s}", .{r.name}),
                .index => |x| try out.print("IndexField {s} {s}", .{ x.index.name, x.data.name }),
                .buffer => try out.print("BufferField", .{}),
                .bank => |b| try out.print("BankField {s} {s}", .{ b.region.name, b.bank.name }),
            }
            try out.print(" {x} {x} {d}", .{ f.at, f.len, f.access.width });
        },
        .processor => |p| try out.print("Processor {x} {x} {x}", .{ p.id, p.length, p.address }),
        .alias => |n| try out.print("Alias {s}", .{n.name}),
        .data => |v| switch (v) {
            .integer => |x| try out.print("Integer {x}", .{x}),
            .string => |s| try out.print("String {x} {x}", .{ s.data.len, s.data }),
            .buffer => |b| try out.print("Buffer {x} {x}", .{ b.data.len, b.data[0..@min(b.data.len, 12)] }),
            .package => |p| try out.print("Package {x}", .{p.items.len}),
            .none, .name, .ref => try out.print("Name", .{}),
        },
        else => try out.print("{t}", .{object}),
    }
}
