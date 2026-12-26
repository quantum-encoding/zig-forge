//! Runs a module's exported functions in order, for tools/compare.py, which has
//! wasmtime do the same: compare FILE.wasm < CALLS
//! One call a line: EXPORT TYPE:BITS ...   One answer a line: the results' bits
//! or `trap NAME`; at the end the memory and globals that are exported.
//! compare - : modules on standard input, each after its length in 4 bytes;
//! for each a line, `valid` or the error.

const std = @import("std");
const wasm = @import("wasm_runtime");
const Value = wasm.Value;

pub fn main(init: std.process.Init) !void {
    const gpa = std.heap.c_allocator;
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next();
    const path = it.next() orelse return error.NoFile;
    const io = std.Io.Threaded.global_single_threaded.io();
    if (std.mem.eql(u8, path, "-")) return verdicts(gpa, io);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 28));
    const calls = try std.Io.Dir.cwd().readFileAlloc(io, "/dev/stdin", gpa, .limited(1 << 28));

    var buffer: [65536]u8 = undefined;
    var file = std.Io.File.stdout().writer(io, &buffer);
    const out = &file.interface;
    defer out.flush() catch {};

    var module = wasm.parse(gpa, bytes) catch |e| return out.print("refused {t}\n", .{e});
    defer module.deinit();
    var globals: std.ArrayList(Value) = .empty;
    defer globals.deinit(gpa);
    for (module.imports) |i| if (i.desc == .global) try globals.append(gpa, .fromSlot(i.desc.global.val_type, 0));
    var instance = wasm.Instance.initOptions(gpa, &module, .{
        .globals = globals.items,
        .limits = .{ .fuel = 20_000_000, .memory_pages = 1024, .table_entries = 100_000 },
    }) catch |e| return out.print("init {t}\n", .{e});
    defer instance.deinit();
    instance.import_resolver = zero;
    instance.import_resolver_ctx = &module;
    instance.start() catch |e| return out.print("start {t}\n", .{e});

    var lines = std.mem.tokenizeScalar(u8, calls, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const f = module.findExport(words.next().?).?.desc.idx;
        const t = module.getFuncType(f).?;
        var args: std.ArrayList(Value) = .empty;
        defer args.deinit(gpa);
        for (t.params) |p| try args.append(gpa, .fromSlot(p, try std.fmt.parseInt(u64, words.next().?, 10)));
        const results = try gpa.alloc(Value, t.results.len);
        defer gpa.free(results);
        instance.fuel = 20_000_000;
        if (instance.callResults(f, args.items, results)) {
            try out.writeAll("ok");
            for (results) |r| try show(out, r);
            try out.writeAll("\n");
        } else |e| try out.print("trap {t}\n", .{e});
    }
    for (module.exports) |e| if (e.desc.kind == .mem) {
        const m = instance.memories[0];
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(m.data, &h, .{});
        try out.print("memory {d} {x}\n", .{ m.size(), &h });
        break;
    };
    for (module.exports) |e| if (e.desc.kind == .global) {
        try out.writeAll("global");
        try show(out, instance.globals[e.desc.idx].value);
        try out.writeAll("\n");
    };
}

fn verdicts(gpa: std.mem.Allocator, io: std.Io) !void {
    var in_buffer: [65536]u8 = undefined;
    var in_file = std.Io.File.stdin().readerStreaming(io, &in_buffer);
    const in = &in_file.interface;
    var out_buffer: [256]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &out_file.interface;
    while (true) {
        const len = in.takeInt(u32, .little) catch return;
        const bytes = try in.readAlloc(gpa, len);
        defer gpa.free(bytes);
        if (wasm.parse(gpa, bytes)) |m| {
            var module = m;
            module.deinit();
            try out.writeAll("valid\n");
        } else |e| try out.print("{t}\n", .{e});
        try out.flush();
    }
}

/// A NaN's bits are not the same everywhere, and a reference has none outside.
fn show(out: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .f32 => |f| if (std.math.isNan(f)) return out.writeAll(" nan"),
        .f64 => |f| if (std.math.isNan(f)) return out.writeAll(" nan"),
        .funcref, .externref => return out.writeAll(if (v.toSlot() == 0) " null" else " ref"),
        else => {},
    }
    try out.print(" {d}", .{v.toSlot()});
}

/// Every imported function gives its type's zero.
fn zero(ctx: *anyopaque, module: []const u8, name: []const u8, _: []const Value) wasm.TrapError!?Value {
    const m: *const wasm.Module = @ptrCast(@alignCast(ctx));
    for (m.imports) |i| {
        if (i.desc != .func or !std.mem.eql(u8, i.module, module) or !std.mem.eql(u8, i.name, name)) continue;
        const t = m.types[i.desc.func];
        return if (t.results.len == 0) null else .fromSlot(t.results[0], 0);
    }
    unreachable;
}
