//! What an embedder needs to put objects of its own among a script's: properties an object answers
//! for itself, collection across the border, and imports that take time.
const std = @import("std");
const js = @import("root.zig");
const t = std.testing;
const Poison = js.testing.Poison;

fn define(rt: *js.Runtime, name: []const u8, f: js.NativeFn) !void {
    const o = try js.function.newNative(rt, f, name, 0, 0, &.{});
    try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = name }) }, .{ .object = o }, .hidden);
}

fn expectEval(rt: *js.Runtime, src: []const u8, want: []const u8) !void {
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    const x = js.evalScript(rt, src) catch |e| {
        if (e == error.Throw) std.debug.print("{f}\n", .{rt.fmtStr(try rt.toStr(try rt.catchValue()))});
        return e;
    };
    const s = try js.string.toUtf8(t.allocator, try (try rt.toStr(x)).view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings(want, s);
}

/// Three numbers at 0..2 and one name, `sum`. Writing to an index stores it, writing `sum` is
/// refused, deleting an index zeroes it. `never` is not there and cannot be made.
const Trio = struct {
    items: [3]f64 = .{ 1, 2, 3 },

    const class: js.HostClass = .{ .name = "Trio", .exotic = &.{ .get_own = getOwn, .set = set, .delete = delete, .keys = keys } };
    const fixed: js.HostClass = .{ .name = "FixedTrio", .exotic = &.{ .get_own = getOwn, .keys = keys } };

    fn of(o: *js.Object) *Trio {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }
    fn isSum(k: js.Key) bool {
        return k == .string and k.string.flat().eqlAscii("sum");
    }
    fn getOwn(_: *js.Runtime, o: *js.Object, k: js.Key) js.Error!?js.Prop {
        const x = of(o).items;
        if (k == .index and k.index < 3) return .{ .value = .{ .number = x[k.index] }, .attr = .all };
        if (isSum(k)) return .{ .value = .{ .number = x[0] + x[1] + x[2] }, .attr = .{ .configurable = true } };
        return null;
    }
    fn set(rt: *js.Runtime, o: *js.Object, k: js.Key, v: js.Value) js.Error!?bool {
        if (isSum(k) or k == .string and k.string.flat().eqlAscii("never")) return false;
        if (k != .index or k.index >= 3) return null;
        of(o).items[k.index] = try rt.toNumber(v);
        return true;
    }
    fn delete(_: *js.Runtime, o: *js.Object, k: js.Key) js.Error!?bool {
        if (isSum(k)) return false;
        if (k != .index or k.index >= 3) return null;
        of(o).items[k.index] = 0;
        return true;
    }
    fn keys(rt: *js.Runtime, _: *js.Object, out: *std.ArrayList(js.Key)) js.Error!void {
        for (0..3) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
        try out.append(rt.gpa, .{ .string = try rt.intern(.{ .latin1 = "sum" }) });
    }
};

test "a host object answers for properties of its own" {
    for ([_]bool{ false, true }) |stress| {
        const rt = try js.Runtime.create(t.allocator, .{ .gc_stress = stress });
        defer rt.destroy();
        rt.enter();
        defer rt.leave();
        var a: Trio = .{};
        var b: Trio = .{};
        const op = rt.realm.get(.object_prototype);
        for ([_][]const u8{ "o", "f" }, [_]*const js.HostClass{ &Trio.class, &Trio.fixed }, [_]*Trio{ &a, &b }) |n, c, p| {
            const o = try js.Object.create(rt, op, .{ .host = .{ .ptr = p, .tag = c } });
            try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = n }) }, .{ .object = o }, .hidden);
        }
        try expectEval(rt, "[o[0], o['1'], o[3], o.sum, 'sum' in o, 3 in o, o.toString()].join()", "1,2,,6,true,false,[object Object]");
        try expectEval(rt, "o[0] = '10'; o.extra = 5; o[7] = 6; [o[0], o.sum, o.extra, o[7], Reflect.set(o, 'sum', 1)].join()", "10,15,5,6,false");
        try expectEval(rt, "o.never = 1; [o.never, 'never' in o, Reflect.set(o, 'never', 1)].join()", ",false,false");
        // The host's word counts before a setter further up.
        try expectEval(rt, "let up = 0; Object.defineProperty(Object.prototype, 'never', {set() { up++ }, configurable: true}); let refused = Reflect.set(o, 'never', 1); delete Object.prototype.never; [refused, up].join()", "false,0");
        try expectEval(rt, "Reflect.ownKeys(o).join()", "0,1,2,sum,7,extra");
        try expectEval(rt, "Object.keys(o).join()", "0,1,2,7,extra");
        try expectEval(rt, "(() => { 'use strict'; try { o.sum = 1 } catch (e) { return e.name } })()", "TypeError");
        try expectEval(rt, "[delete o[1], o[1], delete o.sum, delete o.extra, o.extra, delete o.nothing].join()", "true,0,false,true,,true");
        try expectEval(rt, "Object.defineProperty(o, 2, {value: 9}); [o[2], Reflect.defineProperty(o, 'sum', {value: 1}), Reflect.defineProperty(o, 'sum', {get() {}})].join()", "9,false,false");
        // Reading through a cache must not outlive a change only the host knows of.
        try expectEval(rt, "function p(x) { return x.sum } let q = []; for (let i = 0; i < 4; i++) q.push(p({})); Object.prototype.sum = 'wrong'; for (let i = 0; i < 4; i++) q.push(p(o)); delete Object.prototype.sum; q.join()", ",,,,19,19,19,19");
        try expectEval(rt, "function r(x) { return x.sum } let s = []; for (let i = 0; i < 4; i++) { s.push(r(o)); o[0]++ } s.join()", "19,20,21,22");
        try expectEval(rt, "let c = Object.create(o), d = []; for (let i = 0; i < 3; i++) { d.push(c.sum); o[0]++ } d.join()", "23,24,25");
        try expectEval(rt, "c[0] = 1; [Object.hasOwn(c, 0), c[0], o[0]].join()", "true,1,17");
        try expectEval(rt, "f[0] = 5; f.own = 1; [f[0], f.own, delete f[0], Reflect.defineProperty(f, 0, {value: 4}), delete f.own].join()", "1,1,false,false,true");
    }
}

test "a host's names give way to what inherits from it, and an object can stay extensible" {
    const lax: js.HostClass = .{ .name = "LaxTrio", .exotic = &.{ .get_own = Trio.getOwn, .keys = Trio.keys, .names_give_way = true } };
    for ([_]bool{ false, true }) |stress| {
        const rt = try js.Runtime.create(t.allocator, .{ .gc_stress = stress });
        defer rt.destroy();
        rt.enter();
        defer rt.leave();
        var a: Trio = .{};
        for ([_][]const u8{ "firm", "lax" }, [_]*const js.HostClass{ &Trio.fixed, &lax }) |n, c| {
            const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .{ .host = .{ .ptr = &a, .tag = c } });
            try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = n }) }, .{ .object = o }, .hidden);
        }
        // `sum` is not writable, which stops an heir's assignment unless the name gives way.
        try expectEval(rt, "[firm, lax].map(x => { let h = Object.create(x); return [Reflect.set(h, 'sum', 4), Object.hasOwn(h, 'sum'), h.sum] }).join('|')", "false,false,6|true,true,4");
        // Its indexes do not, and what is stored on it counts as ever.
        try expectEval(rt, "Object.defineProperty(lax, 'kept', {value: 1}); let h = Object.create(lax); [Reflect.set(h, 0, 7), h[0], Reflect.set(h, 'kept', 2), h.kept].join()", "true,7,false,1");
        try expectEval(rt, "Object.defineProperty(lax, 'up', {set(v) { this.got = v }}); h.up = 3; [Object.hasOwn(h, 'up'), h.got].join()", "false,3");

        const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
        o.flags.stays_extensible = true;
        try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = "open" }) }, .{ .object = o }, .hidden);
        try expectEval(rt, "[Object.preventExtensions, Object.seal, Object.freeze].map(f => { try { f(open); return 'done' } catch (e) { return e.name } }).join()", "TypeError,TypeError,TypeError");
        try expectEval(rt, "[Reflect.preventExtensions(open), Object.isExtensible(open), open.x = 1, Object.isFrozen(open)].join()", "false,true,1,false");
    }
}

/// Pairs of host objects that know each other only on the host's side.
const Pairs = struct {
    const Half = struct { pairs: *Pairs, object: ?*js.Object, other: ?*Half };
    /// Not a root: `marked` takes the dead out.
    all: std.ArrayList(*Half) = .empty,
    root: ?*js.Object = null,
    finalized: usize = 0,

    const class: js.HostClass = .{ .name = "Half", .trace = trace, .finalize = finalize };

    fn of(ctx: ?*anyopaque) *Pairs {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn half(p: ?*anyopaque) *Half {
        return @ptrCast(@alignCast(p.?));
    }
    fn trace(p: ?*anyopaque, h: *js.Heap) void {
        if (half(p).other) |x| if (x.object) |o| h.visit(&o.cell);
    }
    fn finalize(p: ?*anyopaque) void {
        const x = half(p);
        x.pairs.finalized += 1;
        t.allocator.destroy(x);
    }
    fn roots(ctx: ?*anyopaque, h: *js.Heap) void {
        if (of(ctx).root) |o| h.visit(&o.cell);
    }
    fn marked(ctx: ?*anyopaque, _: *js.Heap) void {
        const s = of(ctx);
        var n: usize = 0;
        for (s.all.items) |x| if (x.object.?.cell.marked) {
            s.all.items[n] = x;
            n += 1;
        };
        s.all.shrinkRetainingCapacity(n);
    }
    fn make(rt: *js.Runtime, _: *const js.Call) js.Error!js.Value {
        const s = of(rt.host.ctx);
        var made: [2]*Half = undefined;
        for (&made) |*x| {
            const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
            x.* = try t.allocator.create(Half);
            x.*.* = .{ .pairs = s, .object = o, .other = null };
            o.data = .{ .host = .{ .ptr = x.*, .tag = &class } };
            try s.all.append(t.allocator, x.*);
        }
        made[0].other = made[1];
        made[1].other = made[0];
        return .{ .object = made[0].object.? };
    }
    fn other(_: *js.Runtime, c: *const js.Call) js.Error!js.Value {
        return .{ .object = half(c.arg(0).object.data.host.ptr).other.?.object.? };
    }
};

test "one collector for both sides: cycles through the host live and die whole" {
    var poison: Poison = .{ .child = t.allocator };
    defer poison.deinit();
    var s: Pairs = .{};
    defer s.all.deinit(t.allocator);
    const rt = try js.Runtime.create(poison.allocator(), .{ .host = .{ .ctx = &s, .roots = Pairs.roots, .marked = Pairs.marked } });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    try define(rt, "make", Pairs.make);
    try define(rt, "other", Pairs.other);
    const m = rt.heap.mark();
    // The second half is reachable only through the host, its property only through it, and
    // that property leads back to the first half.
    _ = try js.evalScript(rt, "var a = make(); other(a).back = { a, word: 'kept' }; for (let i = 0; i < 50; i++) { let b = make(); other(b).back = b; b.fwd = other(b) }");
    rt.heap.release(m);
    rt.heap.collect();
    try t.expectEqual(@as(usize, 2), s.all.items.len);
    try t.expectEqual(@as(usize, 100), s.finalized);
    try expectEval(rt, "other(a).back.word + (other(a).back.a === a)", "kepttrue");
    // A root of the host's own, then nothing.
    s.root = s.all.items[1].object;
    _ = try js.evalScript(rt, "a = null");
    rt.heap.release(m);
    rt.heap.collect();
    try t.expectEqual(@as(usize, 2), s.all.items.len);
    s.root = null;
    rt.heap.collect();
    try t.expectEqual(@as(usize, 0), s.all.items.len);
    try t.expectEqual(@as(usize, 102), s.finalized);
}

/// Imports are answered when the test says so.
const Slow = struct {
    promise: ?*js.Object = null,
    module: ?*js.Module = null,

    fn of(ctx: ?*anyopaque) *Slow {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn import(ctx: ?*anyopaque, rt: *js.Runtime, _: ?*js.Module, r: js.module.Request, p: *js.Object) js.Error!void {
        if ((try r.spec.view(rt)).eqlAscii("bad")) return rt.throwType("bad specifier", .{});
        of(ctx).promise = p;
    }
    fn meta(_: ?*anyopaque, rt: *js.Runtime, _: *js.Module, o: *js.Object) js.Error!void {
        try o.put(rt, .{ .string = try rt.intern(.{ .latin1 = "url" }) }, .{ .string = try js.string.fromLatin1(rt, "http://a/b.js") }, .all);
    }
    fn roots(ctx: ?*anyopaque, h: *js.Heap) void {
        if (of(ctx).promise) |p| h.visit(&p.cell);
        if (of(ctx).module) |m| h.visit(&m.cell);
    }
};

test "import() waits for the host, and import.meta is the host's to fill" {
    var s: Slow = .{};
    const rt = try js.Runtime.create(t.allocator, .{ .gc_stress = true, .host = .{ .ctx = &s, .import_module = Slow.import, .import_meta = Slow.meta, .roots = Slow.roots } });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "var got = []; import('x').then(m => got.push(m.default, m.same), e => got.push(e)); import('bad').catch(e => got.push(e.message))");
    try rt.runJobs();
    try expectEval(rt, "got.join()", "bad specifier");
    s.module = try js.module.compile(rt, try js.string.fromUtf8(rt, "export default import.meta.url; export const same = import.meta === import.meta"));
    try js.module.finishImport(rt, s.module.?, s.promise.?);
    try rt.runJobs();
    try expectEval(rt, "got.join()", "bad specifier,http://a/b.js,true");
}

test "a host matches a pattern without running what scripts put in RegExp's place" {
    const rt = try js.Runtime.create(t.allocator, .{ .gc_stress = true });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "RegExp.prototype.exec = RegExp.prototype.test = () => { throw 1 }");
    const s = try js.string.fromUtf8(rt, "ab\u{1f310}");
    try rt.heap.root(&s.cell);
    for ([_]struct { []const u8, bool }{ .{ "^(?:a|ab.)$", true }, .{ "^b", false }, .{ "\\p{Emoji}$", true } }) |x|
        try t.expectEqual(x[1], try js.regexp.matches(rt, try js.string.fromUtf8(rt, x[0]), .{ .unicode = true }, s));
    try t.expectError(error.Throw, js.regexp.matches(rt, try js.string.fromUtf8(rt, "("), .{ .unicode = true }, s));
    _ = try rt.catchValue();
}

test "the host learns where an uncaught value was thrown and where a source is wrong" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    for ([_]struct { []const u8, [2]usize }{
        .{ "let a = 1;\n  throw 'bar';", .{ 2, 3 } },
        .{ "\nthrow new Error('x')", .{ 2, 1 } },
        .{ "let a;\n\nlet b = ;", .{ 3, 9 } },
    }) |c| {
        try t.expectError(error.Throw, js.evalScript(rt, c[0]));
        const v = try rt.catchValue();
        const at = try rt.placeOf(v);
        rt.heap.collect();
        const lc = js.lineColumn(try at.source.?.view(rt), at.pos);
        try t.expectEqual(c[1], lc);
    }
    // Another value of the same kind was thrown nowhere.
    try t.expectError(error.Throw, js.evalScript(rt, "throw 1"));
    _ = try rt.catchValue();
    try t.expectEqual(null, (try rt.placeOf(.{ .number = 2 })).source);
}

test "a set the embedder keeps is read by the built-in methods and changed by none" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    const o = (try js.evalScript(rt, "globalThis.s = new Set(['a', '\u{e9}\u{4e16}', '\u{1f600}', '', 5]); s")).object;
    const m = o.data.set;
    m.guarded = true;
    const s = try js.evalScript(rt,
        \\const out = [];
        \\for (const [n, a] of [['add', 'b'], ['delete', 'a'], ['clear']]) try { Set.prototype[n].call(s, a); out.push(n) } catch (e) { out.push(e.name) }
        \\out.push(s.has('a'), s.size, [...s].length, new Set(s).add('b').size); out.join()
    );
    try t.expect((try s.string.view(rt)).eqlAscii("TypeError,TypeError,TypeError,true,5,5,6"));
    for ([_][]const u8{ "a", "\u{e9}\u{4e16}", "\u{1f600}", "" }) |x| try t.expect(m.hasText(rt, x));
    for ([_][]const u8{ "b", "5", "\u{e9}", "\u{1f601}", "aa" }) |x| try t.expect(!m.hasText(rt, x));
}
