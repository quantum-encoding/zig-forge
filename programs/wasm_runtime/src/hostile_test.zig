//! What a guest may try. The modules in testdata/ are wat2wasm's (wabt) output
//! for the .wat beside them; the values due are the specification's, and
//! wasmtime gives the same.

const std = @import("std");
const testing = std.testing;
const binary = @import("core/binary.zig");
const interpreter = @import("core/interpreter.zig");
const wasi = @import("wasi/wasi.zig");
const Value = @import("core/types.zig").Value;
const Instance = interpreter.Instance;
const Limits = interpreter.Limits;

const Guest = struct {
    module: binary.Module,
    instance: Instance,

    fn init(g: *Guest, comptime name: []const u8, limits: Limits) !void {
        g.module = try binary.parse(testing.allocator, @embedFile("testdata/" ++ name ++ ".wasm"));
        errdefer g.module.deinit();
        g.instance = try Instance.initOptions(testing.allocator, &g.module, .{ .limits = limits });
    }

    fn deinit(g: *Guest) void {
        g.instance.deinit();
        g.module.deinit();
    }

    fn i32s(g: *Guest, name: []const u8, args: []const i32) !i32 {
        var list: [4]Value = undefined;
        for (args, 0..) |a, i| list[i] = .{ .i32 = a };
        const r = try g.instance.call(name, list[0..args.len]) orelse return 0;
        return r.i32;
    }
};

test "branches out of loops, over arms and with values" {
    var g: Guest = undefined;
    try g.init("control", .{ .fuel = 100_000 });
    defer g.deinit();
    try testing.expectEqual(@as(i32, 5050), try g.i32s("while", &.{100}));
    try testing.expectEqual(@as(i32, 50), try g.i32s("if_in_loop", &.{100}));
    try testing.expectEqual(@as(i32, 12), try g.i32s("return", &.{}));
    try testing.expectEqual(@as(i32, 15), try g.i32s("br_value", &.{}));
    try testing.expectEqual(@as(i32, 26), try g.i32s("sub_pair", &.{}));

    const pair = g.module.findExport("pair").?.desc.idx;
    var two: [2]Value = undefined;
    try g.instance.callResults(pair, &.{}, &two);
    try testing.expectEqual(@as(i32, 30), two[0].i32);
    try testing.expectEqual(@as(i32, 4), two[1].i32);
    try testing.expectError(error.ArgumentMismatch, g.instance.callFunc(pair, &.{}));
}

test "the least integer divided by -1" {
    var g: Guest = undefined;
    try g.init("numeric", .{});
    defer g.deinit();
    try testing.expectEqual(@as(i32, 0), try g.i32s("rem32", &.{ std.math.minInt(i32), -1 }));
    const wide = [_]Value{ .{ .i64 = std.math.minInt(i64) }, .{ .i64 = -1 } };
    try testing.expectEqual(@as(i64, 0), (try g.instance.call("rem64", &wide)).?.i64);
    try testing.expectError(error.IntegerOverflow, g.instance.call("div64", &wide));
}

test "min, max and nearest at NaN, the zeros and halves" {
    var g: Guest = undefined;
    try g.init("numeric", .{});
    defer g.deinit();
    const nan = std.math.nan(f64);
    for ([_][]const u8{ "min", "max" }) |op| {
        try testing.expect(std.math.isNan((try g.instance.call(op, &.{ .{ .f64 = nan }, .{ .f64 = 1 } })).?.f64));
        try testing.expect(std.math.isNan((try g.instance.call(op, &.{ .{ .f64 = 1 }, .{ .f64 = nan } })).?.f64));
        for ([_][2]f64{ .{ 0.0, -0.0 }, .{ -0.0, 0.0 } }) |z| {
            const r = (try g.instance.call(op, &.{ .{ .f64 = z[0] }, .{ .f64 = z[1] } })).?.f64;
            try testing.expectEqual(op[1] == 'i', std.math.signbit(r));
        }
    }
    for ([_][2]f32{ .{ 0.5, 0 }, .{ 1.5, 2 }, .{ 2.5, 2 }, .{ -3.5, -4 }, .{ 8388609, 8388609 }, .{ 0.49999997, 0 } }) |c| {
        try testing.expectEqual(c[1], (try g.instance.call("nearest", &.{.{ .f32 = c[0] }})).?.f32);
    }
    try testing.expect(std.math.signbit((try g.instance.call("nearest", &.{.{ .f32 = -0.25 }})).?.f32));
}

test "an address and its offset do not come round past 4 GiB" {
    var g: Guest = undefined;
    try g.init("memory", .{});
    defer g.deinit();
    for ([_]i32{ 0, 1, 17, -1 }) |a| {
        try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s("far", &.{a}));
        try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s("far_store", &.{a}));
    }
    try testing.expect(std.mem.allEqual(u8, g.instance.memories[0].data, 0));
}

test "bulk memory: bounds, overlap, dropped segments, narrow 64-bit access" {
    var g: Guest = undefined;
    try g.init("memory", .{});
    defer g.deinit();
    const data = g.instance.memories[0].data;
    const end = 65536;

    _ = try g.i32s("init", &.{ 0, 1, 5 });
    try testing.expectEqualStrings("bcdef\x00", data[0..6]);
    try testing.expectEqual(@as(i32, 1), try g.i32s("copy", &.{ 2, 0, 5 }));
    try testing.expectEqualStrings("bcbcdef\x00", data[0..8]);
    try testing.expectEqual(@as(i32, 1), try g.i32s("copy", &.{ 0, 2, 5 }));
    try testing.expectEqualStrings("bcdefef\x00", data[0..8]);
    try testing.expectEqual(@as(i32, 1), try g.i32s("fill", &.{ 1, 0x1FF, 2 }));
    try testing.expectEqualStrings("b\xff\xffef", data[0..5]);

    // Nothing is written when a part does not fit; a length of 0 fits at the end only.
    for ([_][]const u8{ "copy", "fill" }) |op| {
        _ = try g.i32s(op, &.{ end, 0, 0 });
        try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s(op, &.{ end - 1, 7, 2 }));
        try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s(op, &.{ end + 1, 0, 0 }));
        try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s(op, &.{ -1, 0, 1 }));
        try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s(op, &.{ 1, 0, -1 }));
    }
    try testing.expectEqual(@as(u8, 0), data[end - 1]);
    try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s("copy", &.{ 0, end - 1, 2 }));
    try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s("init", &.{ 0, 4, 3 }));
    try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s("init", &.{ end - 2, 0, 3 }));

    _ = try g.instance.call("store", &.{ .{ .i32 = 100 }, .{ .i64 = -2 } });
    try testing.expectEqualStrings("\xfe\xff\x00", data[100..103]);
    try testing.expectEqual(@as(i64, -2), (try g.instance.call("load", &.{.{ .i32 = 100 }})).?.i64);

    try testing.expectEqual(@as(i32, 0), try g.i32s("drop", &.{}));
    _ = try g.i32s("init", &.{ 0, 0, 0 });
    try testing.expectError(error.OutOfBoundsMemoryAccess, g.i32s("init", &.{ 0, 0, 1 }));
    try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tinit", &.{ 0, 0, 1 }));
}

test "tables: bounds, null, growth" {
    var g: Guest = undefined;
    try g.init("memory", .{ .table_entries = 5 });
    defer g.deinit();
    try testing.expectError(error.UninitializedElement, g.i32s("tcall", &.{0}));
    try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tcall", &.{2}));
    try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tcall", &.{-1}));
    _ = try g.i32s("tinit", &.{ 0, 1, 1 });
    try testing.expectEqual(@as(i32, 11), try g.i32s("tcall", &.{0}));
    _ = try g.i32s("tcopy", &.{ 1, 0, 1 });
    try testing.expectEqual(@as(i32, 11), try g.i32s("tcall", &.{1}));
    for ([_][3]i32{ .{ 1, 0, 2 }, .{ 0, 1, 2 }, .{ 0, 0, -1 }, .{ -1, 0, 1 } }) |c| {
        try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tinit", &c));
        try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tcopy", &c));
    }
    try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tfill", &.{ 1, 2 }));
    try testing.expectError(error.OutOfBoundsTableAccess, g.i32s("tset", &.{2}));
    _ = try g.i32s("tfill", &.{ 0, 1 });
    try testing.expectError(error.UninitializedElement, g.i32s("tcall", &.{0}));

    // The module lets it have 6, the host 5.
    try testing.expectEqual(@as(i32, -1), try g.i32s("tgrow", &.{4}));
    try testing.expectEqual(@as(i32, -1), try g.i32s("tgrow", &.{-1}));
    try testing.expectEqual(@as(i32, 2), try g.i32s("tgrow", &.{3}));
    try testing.expectEqual(@as(i32, 11), try g.i32s("tcall", &.{1}));
    try testing.expectError(error.UninitializedElement, g.i32s("tcall", &.{4}));
}

test "the host's limits on memory and tables" {
    var g: Guest = undefined;
    try testing.expectError(error.MemoryLimit, g.init("memory", .{ .memory_pages = 0 }));
    try testing.expectError(error.TableLimit, g.init("memory", .{ .table_entries = 1 }));
    // The module's maximum is 3.
    for ([_][2]u32{ .{ 2, 2 }, .{ 1000, 3 } }) |c| {
        try g.init("memory", .{ .memory_pages = c[0] });
        defer g.deinit();
        try testing.expectEqual(@as(i32, -1), try g.i32s("grow", &.{@intCast(c[1])}));
        try testing.expectEqual(@as(i32, -1), try g.i32s("grow", &.{-1}));
        try testing.expectEqual(@as(i32, 1), try g.i32s("grow", &.{@intCast(c[1] - 1)}));
        try testing.expectEqual(@as(i32, -1), try g.i32s("grow", &.{1}));
        try testing.expectEqual(@as(i32, @intCast(c[1])), try g.i32s("grow", &.{0}));
    }
}

test "a guest that never ends runs out of fuel, however much one instruction does" {
    for ([_][]const u8{ "spin", "push", "fill", "copy", "grow", "tgrow" }) |name| {
        var g: Guest = undefined;
        try g.init("endless", .{ .fuel = 1_000_000 });
        defer g.deinit();
        // The big ones cost 16384 for their mebibyte; without that these would be
        // 200,000 of them.
        try testing.expectError(error.OutOfFuel, g.i32s(name, &.{}));
        try testing.expectEqual(@as(u64, 0), g.instance.fuel);
        try testing.expectError(error.OutOfFuel, g.i32s(name, &.{}));
    }
    var g: Guest = undefined;
    try g.init("endless", .{ .fuel = 16384 });
    defer g.deinit();
    try testing.expectError(error.OutOfFuel, g.i32s("fill", &.{}));
}

test "endless calls end at the depth or at the stack, and leave the instance usable" {
    var g: Guest = undefined;
    try g.init("endless", .{ .call_depth = 1000 });
    defer g.deinit();
    try testing.expectError(error.CallStackExhaustion, g.i32s("deep", &.{}));
    g.instance.limits.call_depth = 1 << 30;
    g.instance.limits.stack_slots = 8192;
    try testing.expectError(error.StackOverflow, g.i32s("deep", &.{}));
    try testing.expect(g.instance.stack.len <= 8192);

    // A trap leaves neither operands nor frames behind.
    for (0..10_000) |_| try testing.expectError(error.Unreachable, g.i32s("trap", &.{ 1, 2 }));
    try testing.expectEqual(@as(usize, 0), g.instance.sp);
    try testing.expectEqual(@as(usize, 0), g.instance.frames.items.len);
}

const Env = struct {
    instance: *Instance,
    calls: u32 = 0,
    wrong: enum { no, none, type } = .no,

    fn resolve(ctx: *anyopaque, module: []const u8, name: []const u8, args: []const Value) interpreter.TrapError!?Value {
        const env: *Env = @ptrCast(@alignCast(ctx));
        env.calls += 1;
        std.debug.assert(std.mem.eql(u8, module, "env") and std.mem.eql(u8, name, "up"));
        switch (env.wrong) {
            .no => {},
            .none => return null,
            .type => return .{ .i64 = 1 },
        }
        // Back into the guest while it waits for us.
        const twice = (try env.instance.call("double", args)).?.i32;
        return .{ .i32 = twice + 1 };
    }
};

test "imports: refused when missing, checked when given, and the host may call back" {
    var module = try binary.parse(testing.allocator, @embedFile("testdata/start.wasm"));
    defer module.deinit();
    try testing.expectError(error.UnknownImport, Instance.init(testing.allocator, &module));
    try testing.expectError(error.ArgumentMismatch, Instance.initOptions(testing.allocator, &module, .{ .globals = &.{.{ .i64 = 1 }} }));

    {
        var i = try Instance.initOptions(testing.allocator, &module, .{ .globals = &.{.{ .i32 = 20 }} });
        defer i.deinit();
        try testing.expectError(error.UnknownImport, i.call("get", &.{}));
    }

    var i = try Instance.initOptions(testing.allocator, &module, .{ .globals = &.{.{ .i32 = 20 }} });
    defer i.deinit();
    var env: Env = .{ .instance = &i };
    i.import_resolver = Env.resolve;
    i.import_resolver_ctx = &env;
    // The start function has run, once, before the first call.
    try testing.expectEqual(@as(i32, 41), (try i.call("get", &.{})).?.i32);
    try testing.expectEqual(@as(i32, 41), (try i.call("get", &.{})).?.i32);
    try testing.expectEqual(@as(u32, 1), env.calls);
    try testing.expectEqual(@as(i32, 7), (try i.call("up", &.{.{ .i32 = 3 }})).?.i32);
    env.wrong = .none;
    try testing.expectError(error.HostResultMismatch, i.call("up", &.{.{ .i32 = 3 }}));
    env.wrong = .type;
    try testing.expectError(error.HostResultMismatch, i.call("up", &.{.{ .i32 = 3 }}));

    try testing.expectError(error.ArgumentMismatch, i.call("up", &.{}));
    try testing.expectError(error.ArgumentMismatch, i.call("up", &.{.{ .i64 = 3 }}));
}

test "a start function that traps leaves nothing to call" {
    var g: Guest = undefined;
    try g.init("start_traps", .{});
    defer g.deinit();
    try testing.expectError(error.Unreachable, g.i32s("f", &.{}));
    try testing.expectError(error.StartFailed, g.i32s("f", &.{}));
}

const header = binary.MAGIC ++ binary.VERSION;

test "ill-typed and malformed modules are refused" {
    // One function () -> () with this body.
    const body = struct {
        fn f(comptime b: []const u8) []const u8 {
            return header ++ "\x01\x04\x01\x60\x00\x00\x03\x02\x01\x00\x0a" ++ [_]u8{b.len + 4} ++ "\x01" ++ [_]u8{ b.len + 2, 0 } ++ b ++ "\x0b";
        }
    }.f;
    const cases = [_]struct { anyerror, []const u8 }{
        .{ error.TypeMismatch, body("\x6a\x1a") }, // i32.add of nothing
        .{ error.TypeMismatch, body("\x41\x00\x42\x00\x6a\x1a") }, // i32.add of an i64
        .{ error.TypeMismatch, body("\x41\x00") }, // a value left over
        .{ error.TypeMismatch, body("\x02\x7f\x0b\x1a") }, // block without its result
        .{ error.TypeMismatch, body("\x41\x00\x02\x40\x1a\x0b") }, // block takes from outside
        .{ error.TypeMismatch, body("\x41\x00\x04\x7f\x41\x00\x0b\x1a") }, // if without else gives a value
        .{ error.UnknownLabel, body("\x0c\x01") },
        .{ error.UnknownLocal, body("\x20\x00\x1a") },
        .{ error.UnknownGlobal, body("\x23\x00\x1a") },
        .{ error.UnknownFunction, body("\x10\x01") },
        .{ error.UnknownTable, body("\x41\x00\x11\x00\x00") },
        .{ error.UnknownMemory, body("\x3f\x00\x1a") },
        .{ error.UndeclaredReference, body("\xd2\x00\x1a") },
        .{ error.InvalidCode, body("\x05") }, // else without if
        .{ error.InvalidCode, body("\xfd\x0c") }, // SIMD
        .{ error.InvalidCode, body("\x0b\x01") }, // code after the last end
        .{ error.InvalidCode, body("\x06") }, // no such instruction
        // (table 1 funcref) (elem (i32.const 0) funcref (i32.const 7))
        .{ error.TypeMismatch, header ++ "\x04\x04\x01\x70\x00\x01\x09\x09\x01\x04\x41\x00\x0b\x01\x41\x07\x0b" },
        // Two memories.
        .{ error.MultipleMemories, header ++ "\x05\x05\x02\x00\x01\x00\x01" },
        // A custom section whose name is longer than itself, and one not in UTF-8.
        .{ error.InvalidSection, header ++ "\x00\x04\xff\x01\x05\x00" },
        .{ error.InvalidSection, header ++ "\x00\x02\x01\xff" },
        .{ error.InvalidSection, header ++ "\x0d\x00" }, // no such section
        .{ error.InvalidSection, header ++ "\x01\x02\x00\x00" }, // a byte after the last type
        .{ error.InvalidCode, header ++ "\x01\x04\x01\x60\x00\x00\x03\x02\x01\x00" }, // no code
        .{ error.InvalidData, header ++ "\x0c\x01\x01" }, // one data segment said, none there
        .{ error.UnknownType, header ++ "\x02\x07\x01\x01a\x01b\x00\x00" },
        .{ error.DuplicateExport, header ++ "\x05\x03\x01\x00\x01\x07\x09\x02\x01m\x02\x00\x01m\x02\x00" },
        .{ error.TooMany, header ++ "\x01\x04\x01\x60\x00\x00\x03\x02\x01\x00\x0a\x08\x01\x06\x01\xa0\x8d\x06\x7f\x0b" }, // 100,000 locals
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try testing.expectError(c[0], binary.parse(testing.allocator, c[1]));
    }
    // The data count stands before the code.
    var ok = try binary.parse(testing.allocator, header ++ "\x05\x03\x01\x00\x01\x0c\x01\x01\x0a\x01\x00\x0b\x03\x01\x01\x00");
    ok.deinit();
}

test "a type of a thousand results does not make checking slow" {
    const a = testing.allocator;
    var m: std.ArrayList(u8) = .empty;
    defer m.deinit(a);
    const blocks = 100_000;
    try m.appendSlice(a, header ++ "\x01\xf0\x07\x02\x60\x00\x00\x60\x00\xe8\x07");
    try m.appendNTimes(a, 0x7f, 1000);
    try m.appendSlice(a, "\x03\x02\x01\x00\x0a");
    try leb(&m, blocks * 5 + 8);
    try m.append(a, 1);
    try leb(&m, blocks * 5 + 2);
    try m.append(a, 0);
    // (block (type 1) (unreachable)) (unreachable)
    for (0..blocks) |_| try m.appendSlice(a, "\x02\x01\x00\x0b\x00");
    try m.append(a, 0x0b);
    try testing.expectError(error.FunctionTooComplex, binary.parse(a, m.items));
}

/// Five bytes always, so that sizes can be worked out before.
fn leb(m: *std.ArrayList(u8), value: usize) !void {
    var b: [5]u8 = undefined;
    std.leb.writeUnsignedFixed(5, &b, @intCast(value));
    const n: usize = if (value == 0) 1 else 5;
    try m.appendSlice(testing.allocator, b[0..n]);
}

test "WASI: exit ends the guest, and a second code is never set" {
    var module = try binary.parse(testing.allocator, @embedFile("testdata/wasi.wasm"));
    defer module.deinit();
    var w = try wasi.WasiInstance.init(testing.allocator, &module, .{});
    defer w.deinit();
    w.setupImports();
    try testing.expectEqual(@as(u32, 3), try w.run());
    try testing.expectEqual(@as(i32, 0), try w.instance.memories[0].load(i32, 64));
}

test "WASI: no way to a file, by path or by descriptor" {
    var module = try binary.parse(testing.allocator, @embedFile("testdata/wasi.wasm"));
    defer module.deinit();
    var w = try wasi.WasiInstance.init(testing.allocator, &module, .{});
    defer w.deinit();
    w.setupImports();
    const nosys = @intFromEnum(wasi.Errno.nosys);
    const badf = @intFromEnum(wasi.Errno.badf);
    for ([_]i32{ 0, 1, 3, -1 }) |fd| {
        try testing.expectEqual(@as(i32, nosys), (try w.instance.call("open", &.{.{ .i32 = fd }})).?.i32);
        try testing.expectEqual(@as(i32, nosys), (try w.instance.call("prestat", &.{.{ .i32 = fd }})).?.i32);
    }
    // Reading is for 0, writing for 1 and 2.
    for ([_]i32{ 1, 2, 3, 100, -1 }) |fd| {
        try testing.expectEqual(@as(i32, badf), (try w.instance.call("read", &.{ .{ .i32 = fd }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 64 } })).?.i32);
    }
    for ([_]i32{ 0, 3, 100, -1 }) |fd| {
        try testing.expectEqual(@as(i32, badf), (try w.instance.call("write", &.{ .{ .i32 = fd }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 64 } })).?.i32);
    }
}

fn nullDevice() !std.Io.File {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .read_write });
}

test "WASI: buffers outside the memory, too many of them, and more than can be told" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = try nullDevice();
    defer file.close(io);
    var module = try binary.parse(testing.allocator, @embedFile("testdata/wasi.wasm"));
    defer module.deinit();
    var w = try wasi.WasiInstance.init(testing.allocator, &module, .{ .stdin = file, .stdout = file, .limits = .{ .fuel = 1_000_000_000 } });
    defer w.deinit();
    w.setupImports();
    const mem = &w.instance.memories[0];
    const E = wasi.Errno;
    const Case = struct { E, i32, i32, i32 };

    for ([_]Case{
        .{ .success, 0, 0, 64 },
        .{ .success, 65528, 1, 64 },
        .{ .fault, 65529, 1, 64 },
        .{ .fault, -1, 1, 64 },
        .{ .fault, 65528, 2, 64 },
        .{ .fault, 0, 0, 65533 },
        .{ .fault, 0, 0, -1 },
        .{ .inval, 1024, 1025, 64 },
        .{ .inval, 1024, -1, 64 },
        .{ .success, 1024, 1024, 64 },
    }) |c| for ([_][]const u8{ "read", "write" }) |op| {
        const fd: i32 = if (op[0] == 'r') 0 else 1;
        const r = try w.instance.call(op, &.{ .{ .i32 = fd }, .{ .i32 = c[1] }, .{ .i32 = c[2] }, .{ .i32 = c[3] } });
        try testing.expectEqual(@as(i32, @intFromEnum(c[0])), r.?.i32);
    };

    // One buffer that ends past the memory.
    try mem.store(u32, 1024, 65530);
    try mem.store(u32, 1028, 7);
    try testing.expectEqual(@as(i32, @intFromEnum(E.fault)), (try w.instance.call("write", &.{ .{ .i32 = 1 }, .{ .i32 = 1024 }, .{ .i32 = 1 }, .{ .i32 = 64 } })).?.i32);

    // The end of the input is no error.
    try mem.store(u32, 1028, 5);
    try mem.store(u32, 64, 99);
    try testing.expectEqual(@as(i32, 0), (try w.instance.call("read", &.{ .{ .i32 = 0 }, .{ .i32 = 1024 }, .{ .i32 = 1 }, .{ .i32 = 64 } })).?.i32);
    try testing.expectEqual(@as(u32, 0), try mem.load(u32, 64));

    try testing.expectEqual(@as(i32, @intFromEnum(E.fault)), (try w.instance.call("random", &.{ .{ .i32 = -1 }, .{ .i32 = 2 } })).?.i32);
    try testing.expectEqual(@as(i32, 0), (try w.instance.call("random", &.{ .{ .i32 = 65504 }, .{ .i32 = 32 } })).?.i32);

    // Nothing is read when the guest can't be told how much.
    const zeros = try std.Io.Dir.cwd().openFile(io, "/dev/zero", .{});
    defer zeros.close(io);
    w.files[0] = zeros;
    try mem.store(u32, 1024, 2048);
    try mem.store(u32, 2048, 0xFFFFFFFF);
    for ([_]i32{ -1, 64 }, [_]E{ .fault, .success }, [_]u32{ 0xFFFFFFFF, 0 }) |told, e, left| {
        const r = try w.instance.call("read", &.{ .{ .i32 = 0 }, .{ .i32 = 1024 }, .{ .i32 = 1 }, .{ .i32 = told } });
        try testing.expectEqual(@as(i32, @intFromEnum(e)), r.?.i32);
        try testing.expectEqual(left, try mem.load(u32, 2048));
    }

    // 1024 times 3 MiB is more than an i32 counts, and each byte is paid for.
    try testing.expectEqual(@as(i32, 1), mem.grow(48));
    for (0..1024) |i| {
        try mem.store(u32, 1024 + 8 * i, 65536);
        try mem.store(u32, 1028 + 8 * i, 48 * 65536);
    }
    const before = w.instance.fuel;
    try testing.expectEqual(@as(i32, 0), (try w.instance.call("write", &.{ .{ .i32 = 1 }, .{ .i32 = 1024 }, .{ .i32 = 1024 }, .{ .i32 = 64 } })).?.i32);
    try testing.expectEqual(@as(u32, std.math.maxInt(i32)), try mem.load(u32, 64));
    try testing.expect(before - w.instance.fuel >= 1024 * 48 * 65536 / 64);
    w.instance.fuel = 1000;
    try testing.expectError(error.OutOfFuel, w.instance.call("write", &.{ .{ .i32 = 1 }, .{ .i32 = 1024 }, .{ .i32 = 1024 }, .{ .i32 = 64 } }));
}

fn wholeWay(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var module = try binary.parse(allocator, bytes);
    defer module.deinit();
    var i = try Instance.init(allocator, &module);
    defer i.deinit();
    _ = try i.callFunc(module.findExport("grow").?.desc.idx, &.{.{ .i32 = 0 }});
    _ = try i.callFunc(module.findExport("tset").?.desc.idx, &.{.{ .i32 = 0 }});
    _ = try i.callFunc(module.findExport("tcall").?.desc.idx, &.{.{ .i32 = 0 }});
}

test "memory that is refused at any point leaves nothing behind" {
    try testing.checkAllAllocationFailures(testing.allocator, wholeWay, .{@embedFile("testdata/memory.wasm")});
}

test "WASI: what has come is given at once, in several buffers" {
    const io = std.Io.Threaded.global_single_threaded.io();
    var fds: [2]std.c.fd_t = undefined;
    try testing.expectEqual(0, std.c.pipe(&fds));
    const in: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    const out: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer in.close(io);
    // Open until the end: a second read would wait for ever.
    defer out.close(io);
    var module = try binary.parse(testing.allocator, @embedFile("testdata/wasi.wasm"));
    defer module.deinit();
    var w = try wasi.WasiInstance.init(testing.allocator, &module, .{ .stdin = in });
    defer w.deinit();
    w.setupImports();
    const mem = &w.instance.memories[0];
    // An empty buffer, one of 3 bytes and one of 8.
    for ([_]u32{ 0, 0, 2048, 3, 3072, 8 }, 0..) |word, i| try mem.store(u32, 1024 + 4 * i, word);
    for ([_][]const u8{ "abc", "ab", "abcde" }) |sent| {
        try out.writeStreamingAll(io, sent);
        try testing.expectEqual(@as(i32, 0), (try w.instance.call("read", &.{ .{ .i32 = 0 }, .{ .i32 = 1024 }, .{ .i32 = 3 }, .{ .i32 = 64 } })).?.i32);
        try testing.expectEqual(@as(u32, @intCast(sent.len)), try mem.load(u32, 64));
        const first = @min(3, sent.len);
        try testing.expectEqualStrings(sent[0..first], try mem.slice(2048, first));
        try testing.expectEqualStrings(sent[first..], try mem.slice(3072, @intCast(sent.len - first)));
    }
}
