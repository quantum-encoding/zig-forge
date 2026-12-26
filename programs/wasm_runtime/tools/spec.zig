//! Runs the WebAssembly specification's test suite, as `wast2json` (wabt) writes it.
//! spec SUITE.tar.gz | FILE.json   prints a line for each command that did not go
//! as the suite says. test/spec-2.0.tar.gz is the tag wg-2.0 without SIMD, with
//! the suite's licence (Apache 2.0).

const std = @import("std");
const wasm = @import("wasm_runtime");
const Value = wasm.Value;
const Json = std.json.Value;

const Loaded = struct { module: wasm.Module, instance: wasm.Instance, live: bool };

const Suite = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    /// The archive's files, when there is one.
    files: ?*const std.StringHashMapUnmanaged([]const u8) = null,
    current: ?*Loaded = null,
    named: std.StringHashMapUnmanaged(*Loaded) = .empty,
    registered: std.StringHashMapUnmanaged(*Loaded) = .empty,
    /// A module that was not linked would have written to those it imports from.
    shared: bool = false,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    line: i64 = 0,

    fn fail(s: *Suite, comptime fmt: []const u8, args: anytype) void {
        s.failed += 1;
        std.debug.print("  line {d}: " ++ fmt ++ "\n", .{s.line} ++ args);
    }

    fn read(s: *Suite, name: []const u8) ![]const u8 {
        if (s.files) |f| return f.get(name) orelse error.FileNotFound;
        const path = try std.fs.path.join(s.arena, &.{ s.dir, name });
        return std.Io.Dir.cwd().readFileAlloc(s.io, path, s.arena, .limited(1 << 28));
    }

    fn load(s: *Suite, bytes: []const u8) !*Loaded {
        const l = try s.arena.create(Loaded);
        l.module = try wasm.parse(s.gpa, bytes);
        l.live = false;
        errdefer l.module.deinit();
        try s.supply(&l.module);
        l.instance = try wasm.Instance.initOptions(s.gpa, &l.module, .{ .globals = try s.globals(&l.module), .limits = .{ .memory_pages = 65536, .table_entries = 100_000_000, .fuel = 1_000_000_000 } });
        l.instance.import_resolver = resolve;
        l.instance.import_resolver_ctx = s;
        l.live = true;
        try l.instance.start();
        return l;
    }

    /// The library links no modules to one another. Functions of a registered
    /// module go through the import resolver; a module that shares anything else
    /// is not judged, nor what it may have done to the others. "spectest"'s memory has 1 page of at most 2,
    /// its table 10 entries of at most 20.
    fn supply(s: *Suite, m: *wasm.Module) !void {
        for (m.imports) |i| {
            if (std.mem.eql(u8, i.module, "spectest")) continue;
            const from = s.registered.get(i.module) orelse return error.NotLinked;
            const e = from.module.findExport(i.name) orelse return error.NotLinked;
            if (i.desc != .func or e.desc.kind != .func) return error.NotLinked;
            if (!m.types[i.desc.func].eql(from.module.getFuncType(e.desc.idx).?)) return error.NotLinked;
        }
        for (m.mems[0..m.import_mem_count]) |*x| x.limits = .{ .min = 1, .max = 2 };
        for (m.tables_all[0..m.import_table_count]) |*x| x.limits = .{ .min = 10, .max = 20 };
    }

    /// The suite's own module "spectest" has 666 in all its globals.
    fn globals(s: *Suite, m: *const wasm.Module) ![]const Value {
        var list: std.ArrayList(Value) = .empty;
        for (m.imports) |i| switch (i.desc) {
            .global => |g| try list.append(s.arena, switch (g.val_type) {
                .i32 => .{ .i32 = 666 },
                .i64 => .{ .i64 = 666 },
                .f32 => .{ .f32 = 666.6 },
                .f64 => .{ .f64 = 666.6 },
                .funcref => .{ .funcref = null },
                .externref => .{ .externref = null },
            }),
            else => {},
        };
        return list.items;
    }

    fn resolve(ctx: *anyopaque, module: []const u8, name: []const u8, args: []const Value) wasm.TrapError!?Value {
        const s: *Suite = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, module, "spectest")) return null;
        return s.registered.get(module).?.instance.call(name, args);
    }

    const Outcome = union(enum) { value: []const Value, trap: anyerror, none };

    fn action(s: *Suite, a: Json) !Outcome {
        const l = if (a.object.get("module")) |m| s.named.get(m.string) orelse return .none else s.current orelse return .none;
        if (s.shared and a.object.get("module") != null) return .none;
        const field = a.object.get("field").?.string;
        if (std.mem.eql(u8, a.object.get("type").?.string, "get")) {
            const e = l.module.findExport(field) orelse return .{ .trap = error.NoExport };
            return .{ .value = try s.arena.dupe(Value, &.{l.instance.globals[e.desc.idx].value}) };
        }
        var args: std.ArrayList(Value) = .empty;
        for (a.object.get("args").?.array.items) |x| try args.append(s.arena, try value(x));
        const e = l.module.findExport(field) orelse return .{ .trap = error.NoExport };
        const results = try s.arena.alloc(Value, l.module.getFuncType(e.desc.idx).?.results.len);
        l.instance.callResults(e.desc.idx, args.items, results) catch |err| return .{ .trap = err };
        return .{ .value = results };
    }

    fn command(s: *Suite, c: std.json.ObjectMap) !void {
        s.line = c.get("line").?.integer;
        const kind = c.get("type").?.string;
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        if (is(kind, "module")) {
            const l = s.load(try s.read(c.get("filename").?.string)) catch |e| {
                s.current = null;
                if (c.get("name")) |n| _ = s.named.remove(n.string);
                if (e == error.NotLinked) {
                    s.shared = true;
                    s.skipped += 1;
                    return;
                }
                return s.fail("module refused: {t}", .{e});
            };
            s.current = l;
            if (c.get("name")) |n| try s.named.put(s.arena, n.string, l);
            s.passed += 1;
        } else if (is(kind, "assert_unlinkable")) {
            s.skipped += 1;
        } else if (is(kind, "assert_malformed") or is(kind, "assert_invalid") or is(kind, "assert_uninstantiable")) {
            if (c.get("module_type")) |t| if (is(t.string, "text")) return;
            const l = s.load(try s.read(c.get("filename").?.string)) catch |e| {
                if (e == error.NotLinked) s.shared = true;
                if (e == error.NotLinked) s.skipped += 1 else s.passed += 1;
                return;
            };
            _ = l;
            s.fail("{s}: accepted ({s})", .{ kind, c.get("text").?.string });
        } else if (is(kind, "register")) {
            const l = if (c.get("name")) |n| s.named.get(n.string) else s.current;
            if (l) |x| try s.registered.put(s.arena, c.get("as").?.string, x);
        } else if (is(kind, "action")) {
            switch (try s.action(c.get("action").?)) {
                .value => s.passed += 1,
                .trap => |e| s.fail("action trapped: {t}", .{e}),
                .none => s.skipped += 1,
            }
        } else if (is(kind, "assert_return")) {
            const a = c.get("action").?;
            const want = c.get("expected").?.array.items;
            switch (try s.action(a)) {
                .value => |v| {
                    var good = v.len == want.len;
                    if (good) for (want, v) |w, g| {
                        good = good and matches(w, g);
                    };
                    if (good) s.passed += 1 else s.fail("{s}: got {any}", .{ a.object.get("field").?.string, v });
                },
                .trap => |e| s.fail("{s}: trapped {t}", .{ a.object.get("field").?.string, e }),
                .none => s.skipped += 1,
            }
        } else if (is(kind, "assert_trap") or is(kind, "assert_exhaustion")) {
            const a = c.get("action").?;
            switch (try s.action(a)) {
                .value => s.fail("{s}: no trap ({s})", .{ a.object.get("field").?.string, c.get("text").?.string }),
                .trap => s.passed += 1,
                .none => s.skipped += 1,
            }
        } else return error.UnknownCommand;
    }
};

fn value(j: Json) !Value {
    const t = std.meta.stringToEnum(wasm.ValType, j.object.get("type").?.string) orelse return error.UnknownType;
    const text = j.object.get("value").?.string;
    return switch (t) {
        .i32 => .{ .i32 = @bitCast(try std.fmt.parseInt(u32, text, 10)) },
        .i64 => .{ .i64 = @bitCast(try std.fmt.parseInt(u64, text, 10)) },
        .f32 => .{ .f32 = @bitCast(try std.fmt.parseInt(u32, text, 10)) },
        .f64 => .{ .f64 = @bitCast(try std.fmt.parseInt(u64, text, 10)) },
        .funcref => .{ .funcref = if (std.mem.eql(u8, text, "null")) null else try std.fmt.parseInt(u32, text, 10) },
        .externref => .{ .externref = if (std.mem.eql(u8, text, "null")) null else @ptrFromInt(0x1000 + 16 * try std.fmt.parseInt(usize, text, 10)) },
    };
}

fn matches(want: Json, got: Value) bool {
    const name = want.object.get("type").?.string;
    if (!std.mem.eql(u8, name, @tagName(got))) return false;
    const text = (want.object.get("value") orelse return true).string;
    const nan_canonical = std.mem.eql(u8, text, "nan:canonical");
    if (nan_canonical or std.mem.eql(u8, text, "nan:arithmetic")) return switch (got) {
        .f32 => |f| if (nan_canonical) @as(u32, @bitCast(f)) & 0x7fff_ffff == 0x7fc0_0000 else @as(u32, @bitCast(f)) & 0x7fc0_0000 == 0x7fc0_0000,
        .f64 => |f| if (nan_canonical) @as(u64, @bitCast(f)) & 0x7fff_ffff_ffff_ffff == 0x7ff8_0000_0000_0000 else @as(u64, @bitCast(f)) & 0x7ff8_0000_0000_0000 == 0x7ff8_0000_0000_0000,
        else => false,
    };
    const v = value(want) catch return false;
    return switch (got) {
        .f32 => |f| @as(u32, @bitCast(f)) == @as(u32, @bitCast(v.f32)),
        .f64 => |f| @as(u64, @bitCast(f)) == @as(u64, @bitCast(v.f64)),
        else => got.eql(v),
    };
}

fn unpack(arena: std.mem.Allocator, archive: []const u8) !std.StringHashMapUnmanaged([]const u8) {
    var files: std.StringHashMapUnmanaged([]const u8) = .empty;
    var in: std.Io.Reader = .fixed(archive);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var gzip: std.compress.flate.Decompress = .init(&in, .gzip, window);
    var name_buffer: [1024]u8 = undefined;
    var link_buffer: [1024]u8 = undefined;
    var it: std.tar.Iterator = .init(&gzip.reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    while (try it.next()) |file| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try it.streamRemaining(file, &out.writer);
        try files.put(arena, try arena.dupe(u8, file.name), out.written());
    }
    return files;
}

pub fn main(init: std.process.Init) !void {
    var it = std.process.Args.Iterator.init(init.minimal.args);
    _ = it.next();
    const path = it.next() orelse return error.NoFile;
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    var s: Suite = .{ .gpa = std.heap.c_allocator, .arena = arena.allocator(), .io = io, .dir = std.fs.path.dirname(path) orelse "." };

    var names: std.ArrayList([]const u8) = .empty;
    if (std.mem.endsWith(u8, path, ".tar.gz")) {
        const files = try s.arena.create(std.StringHashMapUnmanaged([]const u8));
        files.* = try unpack(s.arena, try s.read(std.fs.path.basename(path)));
        s.files = files;
        var keys = files.keyIterator();
        while (keys.next()) |k| if (std.mem.endsWith(u8, k.*, ".json")) try names.append(s.arena, k.*);
    } else try names.append(s.arena, std.fs.path.basename(path));

    var failed: usize = 0;
    var total: usize = 0;
    for (names.items) |name| {
        var one = s;
        const doc = try std.json.parseFromSliceLeaky(Json, s.arena, try s.read(name), .{});
        for (doc.object.get("commands").?.array.items) |c| try one.command(c.object);
        total += one.passed;
        failed += one.failed;
        if (names.items.len == 1 or one.failed != 0)
            std.debug.print("{s}: passed {d} failed {d} skipped {d}\n", .{ name, one.passed, one.failed, one.skipped });
    }
    // An archive that lost its files must not pass.
    if (s.files != null and total < 27_000) {
        std.debug.print("only {d} commands were judged\n", .{total});
        std.process.exit(1);
    }
    if (failed != 0) std.process.exit(1);
}
