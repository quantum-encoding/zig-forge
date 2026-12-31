//! Scripts that turn the engine's own steps against it: replaced globals, traps that free or
//! collect in the middle of an operation, and memory that runs out at every possible point.
const std = @import("std");
const js = @import("root.zig");
const Poison = @import("poison.zig").Poison;
const t = std.testing;

fn expectWith(opts: js.Options, src: []const u8, want: []const u8) !void {
    var poison: Poison = .{ .child = t.allocator };
    defer poison.deinit();
    const rt = try js.Runtime.create(poison.allocator(), opts);
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    const v = js.evalScript(rt, src) catch return error.ScriptFailed;
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings(want, s);
}

fn expectString(src: []const u8, want: []const u8) !void {
    return expectWith(.{ .instruction_limit = 10_000_000 }, src, want);
}

const Files = struct {
    names: []const []const u8,
    sources: []const []const u8,
    made: [8]?*js.Module = @splat(null),

    fn load(ctx: ?*anyopaque, rt: *js.Runtime, _: ?*js.Module, r: js.module.Request) js.Error!*js.Module {
        const f: *Files = @ptrCast(@alignCast(ctx.?));
        for (f.names, f.sources, 0..) |n, s, i| if ((try r.spec.view(rt)).eqlAscii(n)) {
            if (f.made[i]) |m| return m;
            const m = try js.module.compile(rt, try js.string.fromUtf8(rt, s));
            f.made[i] = m;
            return m;
        };
        return rt.throwType("no such module", .{});
    }
};

/// Run `src` and its jobs with the parent allocator failing once `n` allocations were served.
/// Leaks and double frees are caught by the testing allocator below it.
fn runFailingAt(src: []const u8, files: ?Files, n: usize) !bool {
    var poison: Poison = .{ .child = t.allocator };
    defer poison.deinit();
    var failing = std.testing.FailingAllocator.init(poison.allocator(), .{ .fail_index = n });
    var f: Files = files orelse .{ .names = &.{}, .sources = &.{} };
    const rt = js.Runtime.create(failing.allocator(), .{
        .instruction_limit = 10_000_000,
        .host = .{ .ctx = &f, .load_module = Files.load },
    }) catch return true;
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = js.evalScript(rt, src) catch {};
    // The host carries on after a refusal: whatever state is left must still be sound.
    rt.runJobs() catch {};
    rt.heap.collect();
    return failing.has_induced_failure;
}

fn allocationsToStart() !usize {
    var poison: Poison = .{ .child = t.allocator };
    defer poison.deinit();
    var counting = std.testing.FailingAllocator.init(poison.allocator(), .{});
    const rt = try js.Runtime.create(counting.allocator(), .{});
    defer rt.destroy();
    return counting.alloc_index;
}

/// Each run builds a realm, which Debug does slowly: it samples, release builds try them all.
const stride = if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) 7 else 1;

/// Fail the allocations the script makes, one run each.
fn sweep(src: []const u8, files: ?Files) !void {
    const first = try allocationsToStart();
    var n = first;
    while (try runFailingAt(src, files, n)) n += stride;
    try t.expect(n > first);
}

test "matchAll and split do not depend on the global RegExp binding" {
    try expectString("RegExp = 1; [...'a1b2'.matchAll(/\\d/g)].join() + 'a-b'.split(/-/).join('+')", "1,2a+b");
}

test "SharedArrayBuffer slice does not depend on the prototype's constructor" {
    try expectString("SharedArrayBuffer.prototype.constructor = 1; var b = new SharedArrayBuffer(8); try { '' + b.slice(1, 4).byteLength } catch (e) { e.name }", "TypeError");
    try expectString("delete SharedArrayBuffer.prototype.constructor; delete Object.prototype.constructor; '' + new SharedArrayBuffer(8).slice(1, 4).byteLength", "3");
}

test "for-in over a proxy whose ownKeys trap throws" {
    try expectString("var n = 0; for (var i = 0; i < 3; i++) try { for (var k in new Proxy({}, { ownKeys() { throw 1 } })); } catch (e) { n += e } '' + n", "3");
}

test "a proxy trap result that deletes the target's property while it is read" {
    try expectWith(.{ .gc_stress = true, .instruction_limit = 10_000_000 },
        \\var target = {}; Object.defineProperty(target, 'x', { value: 'long enough to be a rope '.repeat(9) + [1, 2].join('-'.repeat(40)), configurable: true });
        \\var p = new Proxy(target, { getOwnPropertyDescriptor() {
        \\  return { configurable: true, get value() { delete target.x; for (var i = 0; i < 9; i++) [i + 'zz'].join('y'); return 'a-b' } } } });
        \\Object.getOwnPropertyDescriptor(p, 'x').value
    , "a-b");
}

test "a module that could await but did not lets its importers run" {
    var f: Files = .{
        .names = &.{ "top", "child", "leaf" },
        .sources = &.{ "import { x } from 'child'; globalThis.log += 'top' + x;", "import 'leaf'; if (0) await 0; export let x = 1; globalThis.log += 'child ';", "globalThis.log += 'leaf ';" },
    };
    const rt = try js.Runtime.create(t.allocator, .{ .host = .{ .ctx = &f, .load_module = Files.load }, .instruction_limit = 10_000_000 });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "var log = ''; import('top').then(() => log += ' done')");
    try rt.runJobs();
    const v = try js.evalScript(rt, "log");
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings("leaf child top1 done", s);
}

test "memory refused at every point: collections" {
    try sweep("var k = {}; new Map([[k, 1], ['a', 2]]); new Set([1, 'b']); new WeakMap([[k, 1]]); new WeakSet([k]); new WeakRef(k); new FinalizationRegistry(() => 0).register(k, 1);", null);
}

test "memory refused at every point: iteration, generators and async" {
    try sweep("for (var k in { a: 1, b: [2] }); function* g() { try { yield [1]; yield 2 } finally { k = {} } } [...g()]; async function f() { for await (var x of g()) await x; throw 1 } f().catch(() => [k]); async function* h() { yield 1; yield* g() } (async () => { for await (var y of h()); })();", null);
}

test "memory refused at every point: text, numbers and binary data" {
    try sweep("'a1b22'.replace(/\\d+/g, m => m + m).split(/b/); JSON.stringify(JSON.parse('{\"a\":[1,{\"b\":\"c\"}]}')); (2n ** 200n / 3n).toString(); new Uint8Array([1, 2, 3]).map(x => x * 2).slice(1); new ArrayBuffer(8).slice(2); [3, 1, 2].sort((a, b) => a - b); new Date(0).toISOString(); eval('class A { #x = 1; get x() { return this.#x } } new A().x');", null);
}

test "memory refused at every point: modules" {
    try sweep("import('a').then(n => Object.keys(n)).catch(() => 0)", .{
        .names = &.{ "a", "b", "c" },
        .sources = &.{ "import { y } from 'b'; import * as c from 'c'; export let x = y + c.z; export * from 'c'", "import 'c'; export let y = await 1", "import 'a'; export let z = 3" },
    });
}

/// Work units `body` costs after `setup` has run.
fn cost(setup: []const u8, body: []const u8) !u64 {
    const limit = 1 << 40;
    const rt = try js.Runtime.create(t.allocator, .{ .instruction_limit = limit });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = js.evalScript(rt, setup) catch return error.SetupFailed;
    const before = rt.fuel_left.? + rt.fuel;
    _ = js.evalScript(rt, body) catch {};
    return before - (rt.fuel_left.? + rt.fuel) + rt.debt;
}

test "native work is charged in proportion to its size" {
    const x = "var a = 'x'.repeat(1e6), b = a + 'y', c = a + 'z';";
    const chain = "var o = {}; for (var i = 0; i < 1e4; i++) o = Object.create(o);";
    const sparse = "var a = []; for (var i = 0; i < 1e4; i++) a[i * 1000 + 1e6] = 1;";
    const big = "var a = 1n << 1000000n, b = a + 1n;";
    // The least each may cost; far more than the handful of instructions it takes to ask.
    for ([_]struct { []const u8, []const u8, u64 }{
        .{ chain, "o.nope", 1e4 },
        .{ chain, "'nope' in o", 1e4 },
        .{ chain, "Reflect.set(o, 'q', 1, 1)", 1e4 },
        .{ sparse, "a.length = 4e9; a.length = 3e9", 1e4 },
        .{ sparse, "Object.keys(a)", 1e4 },
        .{ x, "b == c", 1e6 / 16 },
        .{ x, "b < c", 1e6 / 4 },
        .{ x, "b.charCodeAt(0)", 1e6 / 32 },
        .{ x, "new Map().get(a)", 1e6 / 4 },
        .{ x, "({})[a]", 1e6 / 4 },
        .{ x, "a.slice(1)", 1e6 / 32 },
        .{ x, "a.localeCompare(b)", 1e6 / 4 },
        .{ "var a = 'x'.repeat(1e6), b = a.toUpperCase();", "a.localeCompare(b)", 4e6 },
        .{ x, "new Intl.Collator('en', {numeric: true}).compare(a, b)", 4e6 },
        .{ x, "a.localeCompare('x')", 1e6 / 8 },
        .{ x, "a.localeCompare('\\u00e9')", 8e6 },
        .{ x, "a.trim(); ' '.repeat(1e6).trim()", 1e6 / 4 },
        .{ x, "+a", 1e6 / 4 },
        .{ x, "parseFloat(a)", 1e6 / 4 },
        .{ x, "parseInt(a)", 1e6 / 4 },
        .{ x, "a.toUpperCase()", 1e6 / 2 },
        .{ x, "a.isWellFormed()", 1e6 / 4 },
        .{ x, "escape(a)", 1e6 / 2 },
        .{ x, "JSON.stringify(a)", 1e6 / 2 },
        .{ x, "JSON.parse(a)", 1e6 / 4 },
        .{ x, "a.startsWith(a)", 1e6 / 16 },
        .{ x, "(0, eval)(a)", 1e6 },
        .{ x, "[a, a].join()", 1e6 / 4 },
        .{ x, "'a'.replace('a', a)", 1e6 / 4 },
        .{ "var a = 'a'.repeat(1e4), b = 'a'.repeat(5e3) + 'b';", "a.indexOf(b)", 1e7 },
        .{ "var a = 'a'.repeat(1e4), b = 'a'.repeat(5e3) + 'b';", "a.includes(b)", 1e7 },
        .{ "var a = 'a'.repeat(1e4), b = 'a'.repeat(5e3) + 'b';", "a.split(b)", 1e7 },
        .{ "var a = 'a'.repeat(1e4), b = 'a'.repeat(5e3) + 'b';", "a.replaceAll(b, '')", 1e7 },
        .{ "var a = 'a'.repeat(1e4), b = 'b' + 'a'.repeat(5e3);", "a.lastIndexOf(b)", 5e3 },
        .{ "var s = '$<'.repeat(1e4);", "'a'.replace(/(?<n>a)/, s)", 1e6 },
        .{ big, "a + 1n", 4e3 },
        .{ big, "a >> 1n", 4e3 },
        .{ big, "a < b", 3.9e3 },
        .{ big, "a == b", 3.9e3 },
        .{ "", "new ArrayBuffer(1e7)", 1e7 / 32 },
        .{ "var b = new ArrayBuffer(1e7);", "b.slice(0)", 1e7 / 32 },
        .{ "var r = new FinalizationRegistry(() => 0), k = {}; for (var i = 0; i < 1e4; i++) r.register(k, 1, k);", "r.unregister({})", 1e4 },
        .{ "var k = {}, ms = []; for (var i = 0; i < 1e4; i++) ms.push(new WeakMap([[k, 1]]));", "ms[9999].delete(k); ms[9999].set(k, 1)", 5e3 },
        .{ "", "RegExp('[\\\\p{L}\\\\p{Lu}\\\\P{Ll}]', 'iu')", 1e4 },
        .{ "", "BigInt('1'.repeat(1e6))", 1e6 },
    }) |x3| {
        const got = try cost(x3[0], x3[1]);
        if (got < x3[2]) {
            std.debug.print("{s}: {d} units, expected {d}\n", .{ x3[1], got, x3[2] });
            return error.NotCharged;
        }
    }
}

test "a Map used as a queue, and one emptied from the front, stay cheap" {
    try t.expect(try cost("var m = new Map; for (var i = 0; i < 2e4; i++) m.set(i, 1);", "for (var i = 0; i < 2e4; i++) m.delete(m.keys().next().value)") < 2e6);
    try expectString("var m = new Map([[1, 'a'], [2, 'b'], [3, 'c']]), it = m.keys(), out = []; for (var i = 4; i < 99; i++) m.set(i, 0); out.push(it.next().value); for (var i = 1; i < 90; i++) m.delete(i); out.push(it.next().value); m.set(1, 'z'); for (var k of it) out.push(k); out.join()", "1,90,91,92,93,94,95,96,97,98,1");
    // Emptied after its first entries were deleted one by one.
    try expectString("var m = new Map([[1, 1], [2, 2], [3, 3]]); m.delete(1); m.delete(2); m.clear(); m.set(4, 4); [...m.keys(), m.size].join()", "4,1");
}

test "a collection near the memory limit is charged" {
    // Every allocation there may force one, so the budget has to end it.
    const rt = try js.Runtime.create(t.allocator, .{ .memory_limit = 16 << 20, .instruction_limit = 1 << 40 });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "var a = []; for (var i = 0; i < 3e4; i++) a.push({})");
    rt.setInstructionLimit(1 << 30);
    rt.heap.collect();
    try t.expect(rt.debt > 6e4);
}

test "BigInt text: leading zeros and the size limit" {
    try expectString("[BigInt('0'.repeat(2e6) + '7'), BigInt('000'), BigInt('0x00ff')].join()", "7,0,255");
    try expectString("try { BigInt('9'.repeat(4e5)) } catch (e) { e.name }", "RangeError");
}

test "async generator requests queued together settle in order" {
    var f: Files = .{ .names = &.{}, .sources = &.{} };
    const rt = try js.Runtime.create(t.allocator, .{ .host = .{ .ctx = &f }, .instruction_limit = 50_000_000 });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "var n = 0, bad = 0, g = (async function*() { var i = 0; while (i < 3000) yield i++ })(); for (let i = 0; i < 3010; i++) g.next().then(r => { if (r.value !== (i < 3000 ? i : undefined) || n++ !== i) bad++ })");
    try rt.runJobs();
    const v = try js.evalScript(rt, "n + ',' + bad");
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings("3010,0", s);
}

test "a point without decimals before an exponent, in long numbers" {
    // Expected values from Node v26.
    try expectString("[Number('1' + '0'.repeat(70) + '.e5'), Number('1' + '0'.repeat(70) + '.'), Number('1' + '2'.repeat(70) + '.e-60'), parseFloat('1' + '0'.repeat(70) + '.e5x'), eval('1' + '0'.repeat(70) + '.e5'), Number('5.e1'), Number('.5e1')].join()", "1e+75,1e+70,12222222222.222221,1e+75,1e+75,50,5");
}

test "a module with more imports than a slot number can hold is refused" {
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    try src.appendSlice(t.allocator, "import {");
    for (0..65600) |i| {
        var buf: [32]u8 = undefined;
        try src.appendSlice(t.allocator, try std.fmt.bufPrint(&buf, "a as v{d},", .{i}));
    }
    try src.appendSlice(t.allocator, "} from 'x'; v0");
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    try t.expectError(error.Throw, js.module.compile(rt, try js.string.fromUtf8(rt, src.items)));
}

test "indices that collide without the seed do not collide with it" {
    // Indices whose unseeded hashes share their low 14 bits; the table must still spread them.
    const Sparse = @import("object.zig").Sparse;
    var s: Sparse = .{ .seed = 0x1234567 };
    defer s.map.deinit(t.allocator);
    var low: std.AutoHashMapUnmanaged(u16, void) = .empty;
    defer low.deinit(t.allocator);
    var n: u32 = 0;
    var i: u32 = 0;
    while (n < 512) : (i += 1) if (std.hash.int(@as(u64, i)) & 0x3fff == 7) {
        try low.put(t.allocator, @truncate(std.hash.int(@as(u64, s.seed) << 32 | i) & 0x3fff), {});
        n += 1;
    };
    try t.expect(low.count() > 480);
}

/// Functions the host adds for the tests below.
const Extra = struct {
    fn detach(rt: *js.Runtime, c: *const js.Call) js.Error!js.Value {
        js.binary.detach(rt, c.arg(0).object);
        return .undefined;
    }
    fn seven(_: *js.Runtime, _: *const js.Call) js.Error!js.Value {
        return .num(7);
    }
    fn gc(rt: *js.Runtime, _: *const js.Call) js.Error!js.Value {
        rt.heap.collect();
        return .undefined;
    }

    /// The names of the errors that `bodies` end with, or "ok", one per body.
    fn run(opts: js.Options, setup: []const u8, bodies: []const [2][]const u8) !void {
        for (bodies) |b| {
            var poison: Poison = .{ .child = t.allocator };
            defer poison.deinit();
            const rt = try js.Runtime.create(poison.allocator(), opts);
            defer rt.destroy();
            rt.enter();
            defer rt.leave();
            inline for (.{ .{ "detach", detach }, .{ "gc", gc }, .{ "Seven", seven } }) |x| {
                const f = try js.function.newNative(rt, x[1], x[0], 0, 0, &.{});
                f.flags.constructor = true;
                try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = x[0] }) }, .{ .object = f }, .hidden);
            }
            _ = try js.evalScript(rt, setup);
            rt.leave();
            const jobs = rt.runJobs();
            rt.enter();
            try jobs;
            const src = try std.fmt.allocPrint(t.allocator, "var r; try {{ r = '' + ({s}) }} catch (e) {{ r = e.name }} r", .{b[0]});
            defer t.allocator.free(src);
            const v = js.evalScript(rt, src) catch |e| {
                std.debug.print("{t} from {s}\n", .{ e, b[0] });
                return e;
            };
            const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
            defer t.allocator.free(s);
            t.expectEqualStrings(b[1], s) catch |e| {
                std.debug.print("in {s}\n", .{b[0]});
                return e;
            };
        }
    }
};

test "a buffer that shrinks or grows while an operand is converted" {
    try Extra.run(.{ .instruction_limit = 10_000_000 },
        \\var b = new ArrayBuffer(64, { maxByteLength: 128 }), a = new Int32Array(b), f = new Int32Array(b, 0, 16), d = new DataView(b, 16);
        \\var to = (n, r = 1) => ({ valueOf() { b.resize(n); return r } }), x = to(8);
        \\function kind(n) { return { constructor: { [Symbol.species]: function (l) { b.resize(n); return new Int32Array(l) } } } }
        \\function shrinking(C, n) { return new Proxy(C, { get(q, k) { b.resize(n); return q[k] } }) }
    , &.{
        .{ "a.fill(7, x).join()", "0,7" },
        .{ "f.fill(7, x)", "TypeError" },
        .{ "a.copyWithin(x, 2).length", "2" },
        .{ "a.copyWithin(0, x).length", "2" },
        .{ "Object.assign(a, kind(8)).slice(4).length", "12" },
        .{ "Object.assign(a, kind(128)).slice(4).length", "12" },
        .{ "Object.assign(f, kind(8)).slice(4)", "TypeError" },
        .{ "a.subarray(x).length", "1" },
        .{ "a.subarray(to(0, 4))", "RangeError" },
        .{ "a.sort((p, q) => (b.resize(8), 1)).length", "2" },
        .{ "a.sort((p, q) => (b.resize(128), 1)).length", "32" },
        .{ "a.map(v => (b.resize(8), 1)).length", "16" },
        .{ "a.map(v => (b.resize(128), 1)).length", "16" },
        .{ "a.includes(undefined, x)", "true" },
        .{ "a.indexOf(0, to(8, 5))", "-1" },
        .{ "a.lastIndexOf(0, to(8, 5))", "1" },
        .{ "a.set([x, 1]), a.join()", "1,1" },
        .{ "a.with(5, x)", "RangeError" },
        .{ "a[5] = x, a.length", "2" },
        .{ "(() => { let n = 0; for (const q of a) { b.resize(4); n++ } return n })()", "1" },
        .{ "Atomics.add(a, 5, x)", "RangeError" },
        .{ "Atomics.add(f, 0, x)", "TypeError" },
        .{ "d.getInt8(x)", "TypeError" },
        .{ "d.setInt32(0, to(18))", "RangeError" },
        .{ "Reflect.construct(DataView, [b, 16], shrinking(DataView, 8))", "RangeError" },
        .{ "Reflect.construct(DataView, [b, 0, 16], shrinking(DataView, 8))", "RangeError" },
        .{ "Reflect.construct(Int32Array, [b, 16], shrinking(Int32Array, 8))", "RangeError" },
        .{ "b.slice(to(8, 0)).byteLength", "64" },
        .{ "b.resize({ valueOf() { b.transfer(); return 1 } })", "TypeError" },
        .{ "b.transfer({ valueOf() { b.resize(4); return 8 } }).byteLength", "8" },
    });
}

test "a buffer detached while an operand is converted" {
    // ECMA-262 23.2.3 (TypedArray methods), 25.3.1 (DataView), 25.4.3 (Atomics), 25.1.5.3 (slice).
    try Extra.run(.{ .instruction_limit = 10_000_000 },
        \\var b = new ArrayBuffer(64), a = new Int32Array(b), d = new DataView(b), x = { valueOf() { detach(b); return 1 } };
        \\function kind(n) { return { constructor: { [Symbol.species]: function (l) { detach(b); return new Int32Array(n ?? l) } } } }
    , &.{
        .{ "a.fill(x)", "TypeError" },
        .{ "a.fill(1, x)", "TypeError" },
        .{ "a.copyWithin(0, x)", "TypeError" },
        .{ "a.copyWithin(x, 2)", "TypeError" },
        .{ "a[0] = x, a.length", "0" },
        .{ "a.set([x, 1]), a.length", "0" },
        .{ "a.with(0, x)", "RangeError" },
        .{ "a.indexOf(1, x)", "-1" },
        .{ "a.includes(undefined, x)", "true" },
        .{ "a.join({ toString() { detach(b); return '-' } }).length", "15" },
        .{ "a.sort((p, q) => { if (b.byteLength) detach(b); return 1 }).length", "0" },
        .{ "a.map(v => (b.byteLength && detach(b), 1)).length", "16" },
        .{ "Object.assign(a, kind()).slice(1).length", "TypeError" },
        .{ "d.setInt32(0, x)", "TypeError" },
        .{ "d.getInt32(x)", "TypeError" },
        .{ "new DataView(b, x)", "TypeError" },
        .{ "Reflect.construct(DataView, [b], new Proxy(DataView, { get(q, k) { detach(b); return q[k] } }))", "TypeError" },
        .{ "new Int32Array(b, 0, x)", "TypeError" },
        .{ "Reflect.construct(Int32Array, [b], new Proxy(Int32Array, { get(q, k) { detach(b); return q[k] } }))", "TypeError" },
        .{ "Atomics.add(a, 0, x)", "TypeError" },
        .{ "Atomics.store(a, 0, x)", "TypeError" },
        .{ "Atomics.compareExchange(a, 0, 0, x)", "TypeError" },
        .{ "b.slice(x)", "TypeError" },
    });
}

test "ranges of buffers and views" {
    try Extra.run(.{ .instruction_limit = 10_000_000 },
        \\var b = new ArrayBuffer(16);
        \\function small(c, r) { c.constructor = { [Symbol.species]: function () { return r } }; return c }
    , &.{
        .{ "new DataView(b).getFloat64(9)", "RangeError" },
        .{ "new DataView(b, 8).getFloat64(1)", "RangeError" },
        .{ "new DataView(b, 8, 9)", "RangeError" },
        .{ "new DataView(b, 17)", "RangeError" },
        .{ "new DataView(b).setInt8(2 ** 53 - 1, 1)", "RangeError" },
        .{ "new Int32Array(b, 8, 3)", "RangeError" },
        .{ "new Int32Array(b, 20)", "RangeError" },
        .{ "new Float64Array(b, 8, 2 ** 53 - 1)", "RangeError" },
        .{ "new Float64Array(2 ** 32)", "RangeError" },
        .{ "small(new ArrayBuffer(16), new ArrayBuffer(15)).slice()", "TypeError" },
        .{ "small(b, b).slice()", "TypeError" },
        .{ "small(new Int8Array(9), new Int8Array(8)).slice()", "TypeError" },
        .{ "small(new Int8Array(9), new Int8Array(8)).map(q => q)", "TypeError" },
        .{ "small(new Int8Array(2), new BigInt64Array(2)).map(q => 1n)", "TypeError" },
        .{ "small(new BigInt64Array(2), new Int8Array(2)).slice()", "TypeError" },
    });
}

test "a host constructor that returns a primitive" {
    try Extra.run(.{ .instruction_limit = 10_000_000 }, "", &.{
        .{ "new Seven()", "TypeError" },
        .{ "Reflect.construct(Object, [], Seven) instanceof Object", "true" },
        .{ "Array.from.call(Seven, [1])", "TypeError" },
        .{ "Promise.resolve.call(Seven, 1)", "TypeError" },
    });
}

test "nesting, argument lists and sizes end in a RangeError" {
    try Extra.run(.{ .instruction_limit = 400_000_000 },
        \\function nest(n) { var o = 1; while (n--) o = [o]; return o }
        \\function f() { return arguments.length } function* g() { yield f }
        \\function deep(k) { try { return deep(k) } catch (e) { return k() } }
    , &.{
        .{ "JSON.parse('['.repeat(1e5))", "RangeError" },
        .{ "JSON.stringify(nest(3e4))", "RangeError" },
        .{ "'' + nest(3e4)", "RangeError" },
        .{ "nest(3e4).flat(Infinity)", "RangeError" },
        .{ "RegExp('(?:'.repeat(3e4) + ')'.repeat(3e4))", "RangeError" },
        .{ "eval('('.repeat(1e5))", "RangeError" },
        .{ "f.apply(null, { length: 3e6 })", "RangeError" },
        .{ "Reflect.construct(f, { length: 3e6 })", "RangeError" },
        .{ "deep(() => { try { f(...Array(5e3)) } catch (e) {} return 1 })", "1" },
        .{ "(() => { for (var s = 'x', i = 0; i < 29; i++) s += s; return s })()", "RangeError" },
        .{ "'x'.padEnd(2 ** 30)", "RangeError" },
        .{ "(1n << 600000n) * (1n << 600000n)", "RangeError" },
        .{ "3n ** 1000000n", "RangeError" },
        .{ "2n ** (2n ** 70n)", "RangeError" },
        .{ "1n << 1048577n", "RangeError" },
        .{ "1n << (1n << 70n)", "RangeError" },
        // Refused before the work: these would need far more than the memory limit.
        .{ "1n << 4294967295n", "RangeError" },
        .{ "(1n << 1000000n) ** 4000000000n", "RangeError" },
        // Refused after it: the size is only known then.
        .{ "(1n << 1048575n) + (1n << 1048575n)", "RangeError" },
        .{ "-1n >> (1n << 70n)", "-1" },
        .{ "1n / 0n", "RangeError" },
    });
}

test "calls and generators where the value stack is nearly full" {
    // Frames of every size, so that some leave exactly too little room for what comes next.
    try Extra.run(.{ .instruction_limit = 400_000_000, .stack_values = 2000 },
        \\function* wide() { for (;;) [1, 2, 3, [4, 5, [6, 7, [8, 9, yield 1]]]] }
        \\function count() { return arguments.length }
        \\function native() { return Math.max.apply(null, arguments) }
        \\var last, its = Array.from({ length: 9 }, () => { var i = wide(); i.next(); return i });
        \\function fill(what, rest) { try { fill(what, rest, ...rest) } catch (e) { last = e.name } try { what(rest) } catch (e) { last = e.name } }
        \\function all(what) { for (var n = 0; n < 48; n++) { last = ''; try { fill(what, Array(n).fill(n)) } catch (e) { last = e.name } if (last != 'RangeError') return n + last } return 'done' }
    , &.{
        .{ "all(r => its[r.length % 9].next(r))", "done" },
        .{ "all(r => count(...r, ...r))", "done" },
        .{ "all(r => count.apply(null, r))", "done" },
        .{ "all(r => new count(...r))", "done" },
        .{ "all(r => native(...r))", "done" },
        .{ "all(r => r.sort((a, b) => a - b))", "done" },
    });
}

test "weak references and ropes across a collection" {
    try Extra.run(.{ .instruction_limit = 10_000_000 },
        \\var w; (function () { w = new WeakRef({}) })();
    , &.{
        .{ "(gc(), gc(), w.deref())", "undefined" },
        .{ "(() => { var l = 'ab'.repeat(20), r = l + 'c'.repeat(40); gc(); for (var i = 0; i < 99; i++) [i, 'q'].join('p'.repeat(9)); return r.slice(38, 42) })()", "abcc" },
        .{ "(() => { var p = Proxy.revocable({}, { get(q, k) { p.revoke(); p = null; gc(); for (var i = 0; i < 99; i++) ({ [i + 'k']: i }); return Object.keys(q).length + this.z }, z: 'z' }); return p.proxy.a })()", "0z" },
        .{ "(() => { var p = Proxy.revocable({ y: 1 }, { get get() { p.revoke(); gc(); for (var i = 0; i < 99; i++) ({ [i + 'k']: i }); return function (q) { return Object.keys(q) + Object.keys(this) } } }); return p.proxy.a })()", "yget" },
    });
}

test "a runtime with next to nothing to work with is refused or runs" {
    const src = "try { [1, 2].map(x => [x].concat(1)).join() + `${/a(b)/.exec('ab')}` } catch (e) { e.name }";
    var made: u32 = 0;
    for ([_]usize{ 0, 1, 64, 1 << 10, 4 << 10, 16 << 10, 64 << 10 }) |native_stack| {
        for ([_]usize{ 0, 1, 12, 40, 1000 }) |stack_values| for ([_]usize{ 0, 1, 2 }) |max_frames| {
            const rt = js.Runtime.create(t.allocator, .{ .native_stack = native_stack, .stack_values = stack_values, .max_frames = max_frames, .instruction_limit = 1_000_000 }) catch continue;
            defer rt.destroy();
            made += 1;
            rt.enter();
            defer rt.leave();
            _ = js.evalScript(rt, src) catch {};
            rt.runJobs() catch {};
        };
    }
    var limit: usize = 1 << 10;
    while (limit < 4 << 20) : (limit += limit / 3) {
        const rt = js.Runtime.create(t.allocator, .{ .memory_limit = limit, .stack_values = 1000, .max_frames = 10 }) catch continue;
        defer rt.destroy();
        made += 1;
        rt.enter();
        defer rt.leave();
        _ = js.evalScript(rt, src) catch {};
    }
    try t.expect(made > 10);
}

test "growing in place counts against the memory limit" {
    const buf = try std.heap.page_allocator.alloc(u8, 32 << 20);
    defer std.heap.page_allocator.free(buf);
    var fixed: std.heap.FixedBufferAllocator = .init(buf);
    const rt = try js.Runtime.create(fixed.allocator(), .{ .memory_limit = 8 << 20 });
    defer rt.destroy();
    var m = try rt.gpa.alloc(u8, 1 << 20);
    // The parent can extend its last allocation up to 32 MiB; the runtime may not.
    try t.expect(rt.gpa.resize(m, 2 << 20));
    m.len = 2 << 20;
    m = rt.gpa.remap(m, 3 << 20) orelse return error.NotInPlace;
    try t.expect(!rt.gpa.resize(m, 16 << 20));
    try t.expect(rt.gpa.remap(m, 16 << 20) == null);
    rt.gpa.free(m);
}

test "a matcher step costs a unit" {
    // 2^16 ways to split sixteen letters, each tried before the match fails.
    try t.expect(try cost("var r = /^(?:a|a)*b/, s = 'a'.repeat(16)", "r.test(s)") > 1 << 17);
}

test "the methods behind for await check their receiver" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = "P" }) }, .{ .object = rt.realm.get(.async_from_sync_prototype) }, .hidden);
    _ = try js.evalScript(rt, "var log = []; for (let m of ['next', 'return', 'throw']) for (let o of [{}, 1, [], new Map]) P[m].call(o).then(() => log.push('ok'), e => log.push(e.name))");
    try rt.runJobs();
    const v = try js.evalScript(rt, "[...new Set(log)] + log.length");
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings("TypeError12", s);
}

test "inline caches notice every change they rest on" {
    // Each site runs once to fill its cache, then again after the change.
    try Extra.run(.{ .instruction_limit = 10_000_000 },
        \\var P = { __proto__: { deep: 'deep' }, near: 'near' }, o = { __proto__: P, own: 'own' };
        \\function big(n) { var o = {}; for (var i = 0; i < n; i++) o['k' + i] = i; return o }
        \\function around(read, change) { var a = [read(), read()]; change(); return a.concat(read()).join() }
        \\let L = 'L'; const C = 'C'; var G = 'G';
    , &.{
        .{ "around(() => o.own, () => { delete o.own })", "own,own," },
        .{ "around(() => o.own, () => { o.own = 1 })", "own,own,1" },
        .{ "around(() => o.own, () => { Object.defineProperty(o, 'own', { get() { return 'got' } }) })", "own,own,got" },
        .{ "around(() => o.near, () => { o.near = 'mine' })", "near,near,mine" },
        .{ "around(() => o.near, () => { P.near = 'new' })", "near,near,new" },
        .{ "around(() => o.near, () => { delete P.near })", "near,near," },
        .{ "around(() => o.near, () => { Object.setPrototypeOf(o, { near: 'other' }) })", "near,near,other" },
        .{ "around(() => o.near, () => { Object.setPrototypeOf(o, null) })", "near,near," },
        .{ "around(() => o.deep, () => { P.deep = 'mid' })", "deep,deep,mid" },
        .{ "around(() => o.deep, () => { Object.setPrototypeOf(P, null) })", "deep,deep," },
        .{ "around(() => o.deep, () => { P.__proto__.deep = 2 })", "deep,deep,2" },
        .{ "around(() => o.deep, () => { Object.setPrototypeOf(P, new Proxy({}, { get: () => 'trap' })) })", "deep,deep,trap" },
        // A dictionary gains and loses properties without a new shape.
        .{ "(() => { var d = big(300); d.__proto__ = { x: 'proto' }; return around(() => d.x, () => { d.x = 'own' }) })()", "proto,proto,own" },
        .{ "(() => { var d = big(300); d.x = 1; return around(() => d.x, () => { for (var i = 0; i < 299; i++) delete d['k' + i]; d.y = 2; d.z = 3 }) })()", "1,1,1" },
        .{ "(() => { var d = big(300); d.x = 1; return around(() => d.x, () => { delete d.x; d.y = 2 }) })()", "1,1," },
        // Stores.
        .{ "(() => { var a = []; for (var i = 0; i < 3; i++) { if (i == 2) Object.freeze(o); o.own = i; a.push(o.own) } return a.join() })()", "0,1,1" },
        .{ "(() => { 'use strict'; for (var i = 0; i < 3; i++) { if (i == 2) Object.defineProperty(o, 'own', { writable: false }); o.own = i } })()", "TypeError" },
        .{ "(() => { var f = {}; Object.defineProperty(f, 'x', { value: 1 }); for (var i = 0; i < 3; i++) f.x += 1; return f.x })()", "1" },
        .{ "(() => { var n = 0, a = []; for (var i = 0; i < 4; i++) { var q = {}; if (i == 2) Object.defineProperty(Object.prototype, 'x', { set() { n++ }, configurable: true }); q.x = i; a.push(q.x) } return a + ':' + n })()", "0,1,,:2" },
        .{ "(() => { var a = []; for (var i = 0; i < 4; i++) { var q = {}; if (i > 1) Object.preventExtensions(q); q.x = i; a.push(q.x) } return a.join() })()", "0,1,," },
        .{ "(() => { var a = []; for (var i = 0; i < 4; i++) { var q = i < 2 ? { __proto__: {} } : { __proto__: new Proxy({}, { set() { a.push('trap'); return true } }) }; q.x = i; a.push(q.x) } return a.join() })()", "0,1,trap,,trap," },
        .{ "(() => { var a = []; for (var i = 0; i < 4; i++) { var q = i < 2 ? {} : new Proxy({}, { set() { a.push('trap'); return true } }); q.x = i; a.push(q.x) } return a.join() })()", "0,1,trap,,trap," },
        // An object with a shape of its own keeps it while its attributes change.
        .{ "(() => { var d = big(300), a = []; d.x = 0; for (var i = 1; i < 4; i++) { if (i == 3) Object.defineProperty(d, 'x', { writable: false }); d.x = i; a.push(d.x) } return a.join() })()", "1,2,2" },
        // The chain grows beyond the prototypes a store looked at.
        .{ "(() => { var r = Object.create(null), q = Object.create(r), a = []; for (var i = 0; i < 4; i++) { if (i == 2) Object.setPrototypeOf(r, { set x(v) { a.push('set') } }); var z = Object.create(q); z.x = i; a.push(Object.hasOwn(z, 'x')) } return a.join() })()", "true,true,set,false,set,false" },
        // Kinds of object that share a set of named properties, none.
        .{ "[{}, [], [7], 'ab', new String('abc'), new Uint8Array(4), (function () { return arguments })(1, 2), () => 1, { length: 'own' }, [1, 2]].map(x => x.length).join()", ",0,1,2,3,4,2,0,own,2" },
        .{ "Array.prototype.NaN = 'p', [[], new Uint8Array(1), [], { __proto__: Array.prototype }].map(x => { Object.setPrototypeOf(x, Array.prototype); return x.NaN }).join()", "p,,p,p" },
        .{ "Object.prototype.length = 'p', [{}, [], { __proto__: [] }, new String('a')].map(x => x.length).join()", "p,0,0,1" },
        // Primitives.
        .{ "around(() => 'x'.own, () => { String.prototype.own = 1 })", ",,1" },
        .{ "(() => { String.prototype.me = function () { 'use strict'; return typeof this }; Number.prototype.me = function () { return typeof this }; return ['a', 1, { me: 3 }, 'b', 2].map(x => typeof x.me == 'function' ? x.me() : x.me).join() })()", "string,object,3,string,object" },
        .{ "Object.defineProperty(String.prototype, 'g', { get() { 'use strict'; return typeof this }, configurable: true }), ['a', 'b', 'c'].map(x => x.g).join()", "string,string,string" },
        .{ "(() => { var s = new String('ab'); Object.setPrototypeOf(String.prototype, { deep: 1 }); return ['x', 'x', s, 'x'].map(x => x.deep).join() })()", "1,1,1,1" },
        // Defining.
        .{ "(() => { class A extends Array { static get [Symbol.species]() { return function () { return Object.freeze([]) } } } return new A(1, 2).map(x => x) })()", "TypeError" },
        .{ "(() => { var a = [1, 2, 3].map((x, i) => i == 1 ? 'b' : x); return a.length + a.join() + [1, , 3].map(x => x).hasOwnProperty(1) })()", "31,b,3false" },
        .{ "(() => { class A extends Array { static get [Symbol.species]() { return function () { return Object.preventExtensions([]) } } } return new A(1, 2).map(x => x) })()", "TypeError" },
        .{ "(() => { class A { constructor(o) { return o } } class B extends A { x = 1 } var a = [], q; for (var i = 0; i < 4; i++) { q = {}; if (i == 2) Object.freeze(q); if (i == 3) Object.preventExtensions(q); try { new B(q) } catch (e) { a.push(e.name) } a.push(Object.keys(q).length) } return a.join() })()", "1,1,TypeError,0,TypeError,0" },
        .{ "(() => { var a = []; for (var i = 0; i < 3; i++) try { class C { static a = 1; static b = i == 2 && Object.preventExtensions(C); static c = a.push(i) } } catch (e) { a.push(e.name) } return a.join() })()", "0,1,TypeError" },
        // Built-in functions in the place of other built-in functions.
        .{ "(() => { var i = [7][Symbol.iterator](); i.next = Object; var [x] = { [Symbol.iterator]: () => i }; return x })()", "undefined" },
        .{ "(() => { var i = new Set([1]).values(); i.next = new Map().entries().next; for (var x of { [Symbol.iterator]: () => i }) return x })()", "TypeError" },
        .{ "(() => { var r = /a/; r.exec = Object; return r.test('z') })()", "true" },
        // What replace reads from the regular expression.
        .{ "(() => { var r = /a/g; Object.defineProperty(r, 'flags', { value: '' }); r.lastIndex = 1; return 'aaa'.replace(r, 'b') + r.lastIndex })()", "aba2" },
        .{ "(() => { var n = 0, r = /a/; r.lastIndex = { valueOf() { n++; return 0 } }; return 'aa'.replace(r, 'b') + n })()", "ba1" },
        // Globals.
        .{ "around(() => G, () => { G = 2 })", "G,G,2" },
        .{ "around(() => G, () => { Object.defineProperty(globalThis, 'G', { get: () => 'got' }) })", "TypeError" },
        .{ "globalThis.H = 1, around(() => H, () => { Object.defineProperty(globalThis, 'H', { get: () => 'got' }) })", "1,1,got" },
        .{ "globalThis.H = 1, around(() => H, () => { delete globalThis.H })", "ReferenceError" },
        .{ "around(() => L, () => { L = 2 })", "L,L,2" },
        .{ "(() => { for (var i = 0; i < 2; i++) C; C = 1 })()", "TypeError" },
        .{ "(() => { for (var i = 0; i < 3; i++) NaN = i; return NaN })()", "NaN" },
    });
}

test "a store whose value nobody uses reports the line it is on" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    for ([_][]const u8{
        "'use strict'; var a;\na = 1; a = 2;\nnowhere = 3;\na = 4;",
        "var a; function f() { a = 1; a = 2;\na = 3;\nlate = 4; }\nf(); let late;",
        "{ let a = 1; a = 2;\na = 3;\nlate = 4;\nlet late; }",
        "const c = 1; var a;\na = 1; a = 2;\nc = 3;\na = 4;",
        "'use strict'; var a, o = Object.freeze({});\na = 1; a = 2;\no.x = a = 3;\na = 4;",
    }) |src| {
        rt.enter();
        defer rt.leave();
        try t.expectError(error.Throw, js.evalScript(rt, src));
        const pos = rt.exception.object.data.err.pos;
        try t.expectEqual(2, std.mem.count(u8, src[0..pos], "\n"));
    }
}

test "a cache keeps the shape it leads to" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "function add(o) { o.x = 'x'; return o } function lit() { return { y: 'y', z: 'z' } } add({}); add({}); lit(); lit()");
    rt.heap.collect();
    const s = try js.evalScript(rt, "[add({}).x, lit().y, lit().z, Object.keys(add(lit()))].join()");
    try t.expect((try s.string.view(rt)).eqlAscii("x,y,z,y,z,x"));
}

test "calls with many locals end at the value stack" {
    try Extra.run(.{ .instruction_limit = 100_000_000 },
        \\var names = Array.from({ length: 2000 }, (_, i) => 'v' + i).join();
        \\var deep = Function('n', 'var ' + names + '; deep.top = n; return deep(n + 1)');
    , &.{
        .{ "deep(0)", "RangeError" },
        .{ "(() => { try { deep(0) } catch {} return deep.top > 1 })()", "true" },
    });
}

test "a later script's let hides a global the first one cached" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    var last: js.Value = .undefined;
    for ([_][]const u8{ "globalThis.x = 'global'; function get() { return x } get(); get()", "let x = 'let'; get()", "let a1, a2, a3, a4, a5, a6, a7, a8, a9; x = 'again'; get()" }, [_][]const u8{ "global", "let", "again" }) |src, want| {
        last = try js.evalScript(rt, src);
        try t.expect((try last.string.view(rt)).eqlAscii(want));
    }
    try t.expectError(error.Throw, js.evalScript(rt, "function late() { return y } try { late() } catch (e) {} late(); let y = 1"));
}

test "each fast instruction gives what the general one does" {
    // Every operand kind through every operator, twice: `slow` hides the operands behind a proxy.
    try Extra.run(.{ .instruction_limit = 100_000_000 },
        \\var ops = '+ - * / % ** & | ^ << >> >>> == != === !== < <= > >= && || ?? ,'.split(' ');
        \\var xs = [0, -0, 1, -1, 2, 7.5, 2147483647, 2147483648, 4294967295, 4294967296, -2147483649, 1e21, 5e-324, NaN, Infinity, -Infinity, 9007199254740993, true, false, null, undefined, '', 'a', '1', 'ab' + 1];
        \\function same(p, q) { return Object.is(p, q) }
        \\function wrap(x) { return { [Symbol.toPrimitive]() { return x } } }
    , &.{
        .{ "ops.slice(0, 12).concat(ops.slice(16, 20)).map(op => { var f = Function('a', 'b', 'return a ' + op + ' b'); return xs.every(a => xs.every(b => same(f(a, b), f(wrap(a), wrap(b))))) }).join('')", "truetruetruetruetruetruetruetruetruetruetruetruetruetruetruetrue" },
        .{ "ops.slice(20, 23).map(op => { var f = Function('a', 'b', 'return a ' + op + ' b'), g = Function('a', 'b', op == '&&' ? 'if (Boolean(a)) return b; return a' : op == '||' ? 'if (Boolean(a)) return a; return b' : 'if (a === null || a === undefined) return b; return a'); return xs.every(a => xs.every(b => same(f(a, b), g(a, b)))) }).join()", "true,true,true" },
        .{ "xs.map(x => !x).join() === xs.map(x => Boolean(x) ? false : true).join() && xs.map(x => !x).filter(Boolean).length", "7" },
        .{ "xs.every(x => { var a = -x, b = +x, c = ~x, d = x; d++; var e = x; e--; var w = wrap(x); return same(a, -w) && same(b, +w) && same(c, ~w) && same(d, +w + 1) && same(e, w - 1) })", "true" },
        .{ "xs.every(a => xs.every(b => (a === b) === (a === a && Object.is(a, b) || a === 0 && b === 0) && (a !== b) === !(a === b)))", "true" },
        .{ "(() => { var a = [1, , 3], r = []; for (var i of [0, 1, 2, 3, -1, 1.5, NaN, '1', '-0', -0]) r.push(a[i]); return r.join('|') })()", "1||3|||||||1" },
        .{ "(() => { var a = new Float32Array([1.5, NaN]), r = []; a[0] = 0.1; a[5] = 1; a[-0] += 1; for (var i of [0, 1, 2, -1, 0.5, -0]) r.push(a[i]); return r.join('|') })()", "1.100000023841858|NaN||||1.100000023841858" },
        .{ "(() => { var a = new Uint8ClampedArray(4); [300, -5, 1.5, 2.5].forEach((x, i) => { a[i] = x }); return a.join() })()", "255,0,2,2" },
    });
}

test "arrays grow and iterators step the same when a script has changed the rules" {
    const setup =
        \\var log = [];
        \\function take(it) { var r = []; for (var x of it) r.push(String(x)); return r.join() }
    ;
    try Extra.run(.{ .instruction_limit = 10_000_000 }, setup, &.{
        // Appending.
        .{ "(() => { var a = []; for (var i = 0; i < 5; i++) a[i] = i; a[7] = 7; a[8] = 8; return a.length + ':' + a.join() })()", "9:0,1,2,3,4,,,7,8" },
        .{ "(() => { var a = [1]; Object.preventExtensions(a); try { a.push(2) } catch (e) { log.push(e.name) } a[1] = 2; return log + a.length })()", "TypeError1" },
        .{ "(() => { var a = [1]; Object.defineProperty(a, 'length', { writable: false }); try { a.push(2) } catch (e) { log.push(e.name) } a[1] = 2; return log + a.length + a.join() })()", "TypeError11" },
        .{ "(() => { Object.defineProperty(Array.prototype, 3, { set(x) { log.push('set' + x) }, configurable: true }); var a = [0, 1]; for (var i = 2; i < 5; i++) a[i] = i; var b = [0, 1, 2]; b.push(9); return a.length + log.join() + b.length })()", "5set3,set94" },
        .{ "(() => { var a = [0], p = new Proxy([], { set(t, k, v) { log.push(k); return Reflect.set(t, k, v) } }); Object.setPrototypeOf(a, p); a[1] = 1; a.push || 0; return log + ':' + a.length })()", "1:1" },
        .{ "(() => { var a = []; a.length = 4294967295; try { Array.prototype.push.call(a, 1) } catch (e) { log.push(e.name) } return log + a.length })()", "RangeError4294967295" },
        .{ "(() => { class A extends Array {} var a = new A; a.push(1, 2, 3); a[3] = 4; return a.length + a.join() })()", "41,2,3,4" },
        // Iterating.
        .{ "take([1, , 3])", "1,undefined,3" },
        .{ "(() => { var a = [1, 2]; var r = []; for (var x of a) { r.push(x); if (a.length < 5) a.push(x * 10) } return r.join() })()", "1,2,10,20,100" },
        .{ "take([5, 6].entries()) + take(new Map([[1, 2]])) + take(new Set([3]).entries())", "0,5,1,61,23,3" },
        .{ "(() => { var p = Object.getPrototypeOf([][Symbol.iterator]()), old = p.next; p.next = function () { var r = old.call(this); if (!r.done) r.value *= 2; return r }; var s = take([1, 2]); p.next = old; return s + '|' + take([1, 2]) })()", "2,4|1,2" },
        .{ "(() => { var it = [1, 2, 3].values(); var a = it.next(); return take(it) + JSON.stringify([a, it.next()]) })()", "2,3[{\"value\":1,\"done\":false},{\"done\":true}]" },
        .{ "(() => { var m = new Map([[1, 1], [2, 2], [3, 3]]), r = []; for (var [k] of m) { r.push(k); m.delete(k); if (k == 1) { m.delete(2); m.set(9, 9) } } return r.join() })()", "1,3,9" },
        .{ "(() => { var it = new Set([1]).values(); it.__proto__ = { next: Object.getPrototypeOf(new Map().values()).next, [Symbol.iterator]() { return this } }; return take(it) })()", "TypeError" },
        .{ "(() => { function* g() { try { yield 1; yield* [2, 3]; yield* { [Symbol.iterator]() { return { next() { return { get value() { log.push('v'); return 4 }, get done() { log.push('d'); return log.length > 3 } } } } } }; return 5 } finally { log.push('f') } } return take(g()) + log.join('') })()", "1,2,3,4ddvdvf" },
        .{ "(() => { function* g() { for (var x of it) yield x } var it = g(); return take(it) })()", "TypeError" },
        .{ "(() => { function* g() { yield 1; throw new RangeError } for (var x of g()) log.push(x) })()", "RangeError" },
        .{ "(() => { function* g() { try { yield 1; yield 2 } finally { log.push('closed') } } for (var x of g()) break; return log.join() })()", "closed" },
        .{ "(() => { var t = new Uint8Array(3), n = 0; for (var x of t) { n++; if (n == 2) detach(t.buffer) } })()", "TypeError" },
        .{ "Object.keys([1].values().next()).join()", "value,done" },
        // Asking for an instance.
        .{ "(() => { function F() {} var f = new F, r = [f instanceof F]; Object.defineProperty(F, Symbol.hasInstance, { value: Array.isArray }); return r.concat(f instanceof F, [] instanceof F).join() })()", "true,false,true" },
        .{ "(() => { function F() {} var f = new F, r = [f instanceof F, new F instanceof F]; F.prototype = {}; r.push(f instanceof F, new F instanceof F); F.prototype = 1; try { f instanceof F } catch (e) { r.push(e.name) } return r.push(Object.getPrototypeOf(new F) === Object.prototype), r.join() })()", "true,true,false,true,TypeError,true" },
        .{ "(() => { function f(a) { arguments.length = 7; var x = arguments; a = 5; return [x.length, x[0], Object.keys(x), x.callee === f, [...x].length, Object.getOwnPropertyNames(x)].join('|') } return f(1, 2) + f(3) })()", "7|5|0,1|true|7|0,1,length,callee7|5|0|true|7|0,length,callee" },
    });
}

test "matching gives the same with and without a script watching" {
    // `each` runs f with an untouched expression, then with one whose own `exec` calls the engine's.
    try Extra.run(.{ .instruction_limit = 20_000_000 },
        \\var exec = RegExp.prototype.exec, log = [];
        \\function each(re, f) { re.lastIndex = 0; var a, b, r2 = new RegExp(re.source, re.flags); r2.exec = function (s) { return exec.call(this, s) }; var show = x => JSON.stringify(x); try { a = show([f(re), re.lastIndex]) } catch (e) { a = e.name } try { b = show([f(r2), r2.lastIndex]) } catch (e) { b = e.name } return a === b ? a : 'DIFFERS ' + a + ' ' + b }
    , &.{
        .{ "[/a/, /a/g, /(b)|(a)/g, /x*/g, /(?:)/gu, /a/y, /a/gy, /(?<n>a)(b)?/g, /./gs, /\\b/g, /$/gm, /^/gm].map(r => { var s = 'aab\\u{1f600}\\naxb'; return ['$1', '[$&|$`|$1|$2|$3|$01|$10|$$|$<n>|$]', (...a) => a.slice(0, -1).join('/')].map(w => each(r, r => s.replace(r, w))).concat(each(r, r => s.match(r)), each(r, r => [r.test(s), r.test(s), r.lastIndex]), each(r, r => s.split(r)), each(r, r => s.search(r)), each(r, r => [...s.matchAll(new RegExp(r.source, 'g'))])) }).flat().filter(x => x.startsWith('DIFFERS')).join()", "" },
        .{ "each(/a/g, r => 'aXa'.replace(r, 'b'))", "[\"bXb\",0]" },
        .{ "'aXbX'.replace(/([a-z])X/g, '$1$1')", "aabb" },
        .{ "'\\u{1f600}\\u{1f600}'.replace(/(?:)/gu, '-') + '\\u{1f600}'.replace(/(?:)/g, '-').length", "-\u{1f600}-\u{1f600}-5" },
        .{ "(() => { var r = /a/g; r.lastIndex = 1; var x = 'aa'.replace(r, (m, i) => { log.push(i, r.lastIndex); r.compile('b'); return 'c' }); return x + log })()", "cc0,0,1,0" },
        .{ "(() => { var r = /a/; r.lastIndex = { valueOf() { log.push('read'); return 0 } }; return 'ba'.replace(r, 'c') + log })()", "bcread" },
        .{ "(() => { var r = Object.freeze(/a/g); return 'a'.replace(r, 'c') })()", "TypeError" },
        .{ "(() => { var r = /a/; Object.defineProperty(r, 'flags', { value: 'g' }); r.exec = function (s) { return log.push(1) > 2 ? null : exec.call(this, s) }; return 'aa'.replace(r, 'c') + log })()", "ca1,1,1" },
        .{ "(() => { Object.defineProperty(RegExp.prototype, 'exec', { get() { log.push('get'); return exec }, configurable: true }); return 'aa'.replace(/a/g, 'c') + log })()", "ccget,get,get" },
        .{ "(() => { RegExp.prototype.exec = null; return /a/.test('a') })()", "true" },
        .{ "(() => { class R extends RegExp { exec(s) { log.push(this.lastIndex); return super.exec(s) } } return 'aba'.replace(new R('a', 'g'), 'c') + log })()", "cbc0,1,3" },
        .{ "'abc'.replace(/(?<x>b)/, '[$<x>]') + 'abc'.replace(/(?<x>b)/, (...a) => typeof a[4] + a[4].x)", "a[b]caobjectbc" },
        .{ "'x'.repeat(5).replace(/x/g, (m, i, s) => i === 2 ? { toString() { return s.length } } : '')", "5" },
    });
}

test "a call costs what clearing its variables takes" {
    const setup = "var f = Function(Array.from({ length: 2e4 }, (_, i) => 'var a' + i).join(';')), g = Function(...Array.from({ length: 2e4 }, (_, i) => 'a' + i), '')";
    try t.expect(try cost(setup, "for (var i = 0; i < 1000; i++) f()") > 2e6);
    try t.expect(try cost(setup, "for (var i = 0; i < 1000; i++) g()") > 2e6);
}

test "reading a variable costs the scopes in between" {
    const body = "function nest(use, n) { var s = use; for (var i = 0; i < n; i++) s = '{let a' + i + '=1;(()=>a' + i + ');' + s + '}'; return Function('var top=0;(()=>top);' + s) } var ";
    try t.expect(try cost(body ++ "f = nest('for(var i=0;i<1e4;i++)top', 100)", "f()") > 1.5e5);
    try t.expect(try cost(body ++ "f = nest('for(var i=0;i<1e4;i++)top=i', 100)", "f()") > 1.5e5);
}

/// Slots of a hash map that hold only the mark of a removed entry.
fn marks(map: anytype) usize {
    var n: usize = 0;
    for (0..map.capacity()) |i| n += @intFromBool(map.metadata.?[i].isTombstone());
    return n;
}

test "tables that lose entries as fast as they gain them stay clean" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt,
        \\var a = [], d = {}, m = new Map, w = new WeakMap, ks = []; a[4e9] = 1;
        \\for (var i = 0; i < 200; i++) d['p' + i] = 1;
        \\for (var i = 0; i < 4000; i++) {
        \\  a[5000 + i * 7] = 1; delete a[5000 + (i - 20) * 7];
        \\  d['k' + i] = 1; delete d['k' + (i - 20)];
        \\  m.set(i, 1); m.delete(i - 20);
        \\  var k = ks[i % 20]; if (k) w.delete(k); ks[i % 20] = k = {}; w.set(k, 1);
        \\  var o = {}; o['s' + i] = 1;
        \\}
    );
    rt.heap.collect();
    const tables = struct {
        fn clean(map: anytype) !void {
            try t.expect(map.capacity() != 0);
            try t.expect(marks(map) <= map.capacity() / 4);
        }
    };
    const get = struct {
        fn get(r: *js.Runtime, src: []const u8) !*js.Object {
            return (try js.evalScript(r, src)).object;
        }
    }.get;
    try tables.clean(&(try get(rt, "a")).sparse.?.map);
    try tables.clean(&(try get(rt, "d")).shape.props.map);
    try tables.clean(&(try get(rt, "m")).data.map.index);
    try tables.clean(&(try get(rt, "w")).data.weak_map.map);
    try tables.clean(&rt.root_shapes.get(.plain).transitions);
    try tables.clean(&rt.atoms.set);
    try tables.clean(&rt.heap.ephemerons);
    const s = try js.evalScript(rt, "[a[5000 + 3999 * 7], a[5001], d.k3999, d.k5, m.get(3999), m.get(1), w.get(ks[3])].join()");
    try t.expect((try s.string.view(rt)).eqlAscii("1,,1,,1,,1"));
}

test "every level of a bound function costs a unit" {
    try t.expect(try cost("var f = () => 1; for (var i = 0; i < 100; i++) f = f.bind(null)", "for (var i = 0; i < 1000; i++) f()") > 1e5);
    try t.expect(try cost("var f = function () {}; for (var i = 0; i < 100; i++) f = f.bind(null)", "for (var i = 0; i < 1000; i++) Reflect.construct(Object, [], f)") > 1e5);
}

test "imports compared with all before them are charged" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(t.allocator);
    for (0..20_000) |i| try src.print(t.allocator, "import '{d}';", .{100_000 + i});
    rt.setInstructionLimit(100_000_000);
    try t.expectError(error.Terminated, js.module.compile(rt, try js.string.fromUtf8(rt, src.items)));
}
