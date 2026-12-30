//! Runs test262 files named on stdin and prints one result line each:
//!     PASS|FAIL|SKIP <tab> path <tab> mode <tab> detail
//! `START <path>` goes out first, so the driver knows which test a crash belongs to.
//! Usage: test262-worker <test262 dir> <skipped features file> [--stress]
const std = @import("std");
const js = @import("zig_js");
const Runtime = js.Runtime;
const Value = js.Value;
const Error = js.Error;
const Allocator = std.mem.Allocator;

const Meta = struct {
    includes: std.ArrayList([]const u8) = .empty,
    features: std.ArrayList([]const u8) = .empty,
    only_strict: bool = false,
    no_strict: bool = false,
    module: bool = false,
    raw: bool = false,
    is_async: bool = false,
    can_block: bool = false,
    negative_phase: ?[]const u8 = null,
    negative_type: []const u8 = "",
};

/// One script file or one mode of it, with its own runtime.
const Case = struct {
    io: std.Io,
    arena: Allocator,
    root: []const u8,
    dir: []const u8,
    out: std.ArrayList(u8) = .empty,
    modules: std.StringHashMapUnmanaged(*js.Module) = .empty,
    names: std.AutoHashMapUnmanaged(*js.Module, []const u8) = .empty,
};

fn list(arena: Allocator, out: *std.ArrayList([]const u8), text: []const u8) !void {
    var it = std.mem.tokenizeAny(u8, text, "[], \r\n\t");
    while (it.next()) |x| if (!std.mem.eql(u8, x, "-")) try out.append(arena, x);
}

fn parseMeta(arena: Allocator, src: []const u8) !Meta {
    var m: Meta = .{};
    const a = std.mem.indexOf(u8, src, "/*---") orelse return m;
    const b = std.mem.indexOfPos(u8, src, a, "---*/") orelse return m;
    var key: []const u8 = "";
    var flags: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, src[a + 5 .. b], "\r\n");
    while (it.next()) |line| {
        const nested = line[0] == ' ' or line[0] == '\t' or line[0] == '-';
        var rest = line;
        if (!nested) {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            key = line[0..colon];
            rest = line[colon + 1 ..];
        }
        if (std.mem.eql(u8, key, "includes")) try list(arena, &m.includes, rest);
        if (std.mem.eql(u8, key, "features")) try list(arena, &m.features, rest);
        if (std.mem.eql(u8, key, "flags")) try list(arena, &flags, rest);
        if (std.mem.eql(u8, key, "negative") and nested) {
            const t = std.mem.trim(u8, rest, " \t");
            if (std.mem.startsWith(u8, t, "phase:")) m.negative_phase = std.mem.trim(u8, t[6..], " ");
            if (std.mem.startsWith(u8, t, "type:")) m.negative_type = std.mem.trim(u8, t[5..], " ");
        }
    }
    for (flags.items) |f| {
        if (std.mem.eql(u8, f, "onlyStrict")) m.only_strict = true;
        if (std.mem.eql(u8, f, "noStrict")) m.no_strict = true;
        if (std.mem.eql(u8, f, "module")) m.module = true;
        if (std.mem.eql(u8, f, "raw")) m.raw = true;
        if (std.mem.eql(u8, f, "async")) m.is_async = true;
        if (std.mem.eql(u8, f, "CanBlockIsTrue")) m.can_block = true;
    }
    return m;
}

fn read(c: *Case, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(16 << 20));
}

fn clock(ctx: ?*anyopaque) f64 {
    const c: *Case = @ptrCast(@alignCast(ctx.?));
    return @floatFromInt(std.Io.Clock.real.now(c.io).toMilliseconds());
}

fn loadModule(ctx: ?*anyopaque, rt: *Runtime, referrer: ?*js.Module, r: js.module.Request) Error!*js.Module {
    const c: *Case = @ptrCast(@alignCast(ctx.?));
    const name = try js.string.toUtf8(c.arena, try r.spec.view(rt));
    const base = if (referrer) |m| std.fs.path.dirname(c.names.get(m) orelse c.dir).? else c.dir;
    const path = try std.fs.path.resolve(c.arena, &.{ base, name });
    const kind = r.kind orelse return moduleAt(c, rt, path);
    if (!(try kind.view(rt)).eqlAscii("json")) return rt.throwType("Unknown module type", .{});
    const key = try std.mem.concat(c.arena, u8, &.{ path, "#json" });
    if (c.modules.get(key)) |m| return m;
    const src = read(c, path) catch return rt.throwType("Cannot find module", .{});
    const m = try js.module.json(rt, try js.string.fromUtf8(rt, src));
    try rt.pinned.put(rt.gpa, &m.cell, 1);
    try c.modules.put(c.arena, key, m);
    return m;
}

fn moduleAt(c: *Case, rt: *Runtime, path: []const u8) Error!*js.Module {
    if (c.modules.get(path)) |m| return m;
    const src = read(c, path) catch return rt.throwType("Cannot find module", .{});
    const m = try js.module.compile(rt, try js.string.fromUtf8(rt, src));
    try rt.pinned.put(rt.gpa, &m.cell, 1);
    try c.modules.put(c.arena, path, m);
    try c.names.put(c.arena, m, path);
    return m;
}

// $262 ------------------------------------------------------------------------------------

fn print(rt: *Runtime, c: *const js.Call) Error!Value {
    const case: *Case = @ptrCast(@alignCast(rt.host.ctx.?));
    const s = try js.string.toUtf8(case.arena, try (try rt.toStr(c.arg(0))).view(rt));
    try case.out.appendSlice(case.arena, s);
    try case.out.append(case.arena, '\n');
    return .undefined;
}

fn evalIn(rt: *Runtime, r: *js.Realm, x: Value) Error!Value {
    const saved = rt.realm;
    rt.realm = r;
    defer rt.realm = saved;
    const code = try js.compiler.compile(rt, try rt.toStr(x), .{});
    return js.runScript(rt, code);
}

fn returnNull(_: *Runtime, _: *const js.Call) Error!Value {
    return .null;
}

fn evalScript(rt: *Runtime, c: *const js.Call) Error!Value {
    return evalIn(rt, c.native().realm, c.arg(0));
}

fn createRealm(rt: *Runtime, _: *const js.Call) Error!Value {
    const saved = rt.realm;
    defer rt.realm = saved;
    const r = try js.Realm.create(rt);
    rt.realm = r;
    return .{ .object = try install(rt, r) };
}

fn detach(rt: *Runtime, c: *const js.Call) Error!Value {
    if (c.arg(0) != .object or c.arg(0).object.data != .array_buffer) return rt.throwType("not an ArrayBuffer", .{});
    const b = c.arg(0).object.data.array_buffer;
    b.detached = true;
    b.len = 0;
    return .null;
}

fn gc(rt: *Runtime, _: *const js.Call) Error!Value {
    rt.heap.collect();
    return .undefined;
}

fn install(rt: *Runtime, r: *js.Realm) Error!*js.Object {
    const o = try rt.newObject();
    const hidden: @import("zig_js").Attr = .hidden;
    inline for (.{ .{ "evalScript", evalScript, 1 }, .{ "createRealm", createRealm, 0 }, .{ "detachArrayBuffer", detach, 1 }, .{ "gc", gc, 0 } }) |x|
        try o.put(rt, .{ .string = try rt.intern(.{ .latin1 = x[0] }) }, .{ .object = try js.function.newNative(rt, x[1], x[0], x[2], 0, &.{}) }, hidden);
    const dda = try js.function.newNative(rt, returnNull, "", 0, 0, &.{});
    dda.flags.html_dda = true;
    try o.put(rt, .{ .string = try rt.intern(.{ .latin1 = "IsHTMLDDA" }) }, .{ .object = dda }, hidden);
    try o.put(rt, rt.key(.global), .{ .object = r.global }, hidden);
    try r.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = "$262" }) }, .{ .object = o }, hidden);
    try r.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = "print" }) }, .{ .object = try js.function.newNative(rt, print, "print", 1, 0, &.{}) }, hidden);
    return o;
}

// Running ---------------------------------------------------------------------------------

const Outcome = struct { phase: enum { none, parse, resolution, runtime }, name: []const u8 = "", message: []const u8 = "" };

fn describe(c: *Case, rt: *Runtime) !Outcome {
    const x = rt.exception;
    rt.exception = .undefined;
    var out: Outcome = .{ .phase = .runtime, .name = "?" };
    if (x == .object) {
        const ctor = x.object.get(rt, rt.key(.constructor)) catch .undefined;
        if (ctor == .object) {
            const n = ctor.object.get(rt, rt.key(.name)) catch .undefined;
            if (n == .string) out.name = try js.string.toUtf8(c.arena, n.string.view(rt) catch return out);
        }
        const m = x.object.get(rt, rt.key(.message)) catch .undefined;
        if (m == .string) out.message = try js.string.toUtf8(c.arena, m.string.view(rt) catch return out);
    } else out.message = try std.fmt.allocPrint(c.arena, "{f}", .{rt.fmtValue(x)});
    rt.exception = .undefined;
    return out;
}

fn failure(c: *Case, rt: *Runtime, e: anyerror, phase: @FieldType(Outcome, "phase")) !Outcome {
    if (e != error.Throw) return .{ .phase = phase, .name = @errorName(e), .message = "engine limit" };
    var o = try describe(c, rt);
    o.phase = phase;
    return o;
}

fn runSource(rt: *Runtime, src: []const u8) Error!void {
    _ = try js.evalScript(rt, src);
}

fn execute(c: *Case, rt: *Runtime, m: *const Meta, path: []const u8, src: []const u8, strict: bool) !Outcome {
    rt.enter();
    defer rt.leave();
    _ = install(rt, rt.realm) catch |e| return failure(c, rt, e, .runtime);
    if (!m.raw) {
        const base = [_][]const u8{ "assert.js", "sta.js" };
        for (base) |f| runSource(rt, try read(c, try std.fs.path.join(c.arena, &.{ c.root, "harness", f }))) catch |e| return failure(c, rt, e, .runtime);
        if (m.is_async) runSource(rt, try read(c, try std.fs.path.join(c.arena, &.{ c.root, "harness", "doneprintHandle.js" }))) catch |e| return failure(c, rt, e, .runtime);
        for (m.includes.items) |f| runSource(rt, try read(c, try std.fs.path.join(c.arena, &.{ c.root, "harness", f }))) catch |e| return failure(c, rt, e, .runtime);
    }
    if (m.module) {
        const mod = moduleAt(c, rt, path) catch |e| return failure(c, rt, e, .parse);
        js.module.link(rt, mod) catch |e| return failure(c, rt, e, .resolution);
        const p = js.module.evaluate(rt, mod) catch |e| return failure(c, rt, e, .runtime);
        rt.runJobs() catch |e| return failure(c, rt, e, .runtime);
        if (p.data.promise.state == .rejected) {
            rt.exception = p.data.promise.result;
            return describe(c, rt);
        }
        return .{ .phase = .none };
    }
    const text = if (strict) try std.mem.concat(c.arena, u8, &.{ "\"use strict\";\n", src }) else src;
    const s = js.string.fromUtf8(rt, text) catch |e| return failure(c, rt, e, .runtime);
    const code = js.compiler.compile(rt, s, .{}) catch |e| return failure(c, rt, e, .parse);
    _ = js.runScript(rt, code) catch |e| return failure(c, rt, e, .runtime);
    rt.runJobs() catch |e| return failure(c, rt, e, .runtime);
    return .{ .phase = .none };
}

/// Null on success, else what went wrong.
fn judge(c: *Case, m: *const Meta, o: Outcome) !?[]const u8 {
    if (m.negative_phase) |want| {
        if (o.phase == .none) return try std.fmt.allocPrint(c.arena, "expected {s} at {s}", .{ m.negative_type, want });
        if (!std.mem.eql(u8, @tagName(o.phase), want) or !std.mem.eql(u8, o.name, m.negative_type))
            return try std.fmt.allocPrint(c.arena, "expected {s} at {s}, got {s} at {t}: {s}", .{ m.negative_type, want, o.name, o.phase, o.message });
        return null;
    }
    if (o.phase != .none) return try std.fmt.allocPrint(c.arena, "{s}: {s}", .{ o.name, o.message });
    if (m.is_async) {
        if (std.mem.indexOf(u8, c.out.items, "Test262:AsyncTestFailure") != null or
            std.mem.indexOf(u8, c.out.items, "Test262:AsyncTestComplete") == null)
            return try std.fmt.allocPrint(c.arena, "async: {s}", .{if (c.out.items.len == 0) "never completed" else c.out.items});
    }
    return null;
}

pub fn main(init: std.process.Init) !void {
    // The engine may use up to 4 MiB of native stack; do not depend on the shell's ulimit.
    const t = try std.Thread.spawn(.{ .stack_size = 64 << 20 }, worker, .{init});
    t.join();
}

fn worker(init: std.process.Init) void {
    work(init) catch |e| std.debug.panic("worker: {t}", .{e});
}

fn work(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const root = args[1];
    const stress = args.len > 3 and std.mem.eql(u8, args[3], "--stress");
    var skip: std.StringHashMapUnmanaged(void) = .empty;
    const skips = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], init.arena.allocator(), .limited(1 << 20));
    var lines = std.mem.tokenizeScalar(u8, skips, '\n');
    while (lines.next()) |l| {
        const w = std.mem.sliceTo(l, ' ');
        if (w.len > 0 and w[0] != '#') try skip.put(init.arena.allocator(), w, {});
    }
    var in_buf: [8192]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(init.io, &in_buf);
    var out_buf: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &out_buf);
    const w = &out.interface;
    while (try in.interface.takeDelimiter('\n')) |line| {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const rel = try arena.dupe(u8, line);
        try w.print("START\t{s}\n", .{rel});
        try w.flush();
        const path = try std.fs.path.join(arena, &.{ root, "test", rel });
        const src = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(16 << 20));
        const m = try parseMeta(arena, src);
        const skipped: ?[]const u8 = for (m.features.items) |f| {
            if (skip.contains(f)) break f;
        } else if (m.can_block) "CanBlockIsTrue" else if (std.mem.indexOf(u8, src, "$262.agent") != null) "agents" else null;
        if (skipped) |f| {
            try w.print("SKIP\t{s}\t-\t{s}\n", .{ rel, f });
            try w.flush();
            continue;
        }
        const modes: []const bool = if (m.module or m.raw or m.no_strict) &.{false} else if (m.only_strict) &.{true} else &.{ false, true };
        for (modes) |strict| {
            var c: Case = .{ .io = init.io, .arena = arena, .root = root, .dir = std.fs.path.dirname(path).? };
            var poison: js.testing.Poison = .{ .child = std.heap.smp_allocator };
            defer poison.deinit();
            const rt = try Runtime.create(if (stress) poison.allocator() else std.heap.smp_allocator, .{
                .host = .{ .ctx = &c, .load_module = loadModule, .now = clock },
                .native_stack = 4 << 20,
                .instruction_limit = if (stress) null else 200_000_000,
                .gc_stress = stress,
            });
            const o = try execute(&c, rt, &m, path, src, strict);
            const bad = try judge(&c, &m, o);
            rt.destroy();
            const mode = if (m.module) "module" else if (strict) "strict" else "sloppy";
            if (bad) |msg| {
                const one = try arena.dupe(u8, msg[0..@min(msg.len, 300)]);
                for (one) |*ch| if (ch.* < ' ') {
                    ch.* = ' ';
                };
                try w.print("FAIL\t{s}\t{s}\t{s}\n", .{ rel, mode, one });
            } else try w.print("PASS\t{s}\t{s}\t\n", .{ rel, mode });
        }
        try w.flush();
    }
}
