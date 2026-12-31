//! Containment and embedding tests: limits hold, and nothing leaks when they do.
//! `Runtime.destroy` asserts that every byte was returned, so each test is a leak test too.
const std = @import("std");
const js = @import("root.zig");
const t = std.testing;

/// How the script ended: null when it completed.
fn outcome(opts: js.Options, src: []const u8) !?js.Error {
    const rt = try js.Runtime.create(t.allocator, opts);
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = js.evalScript(rt, src) catch |e| return @as(?js.Error, e);
    return null;
}

fn expectString(src: []const u8, want: []const u8) !void {
    return expectWith(.{ .instruction_limit = 10_000_000 }, src, want);
}

fn expectWith(opts: js.Options, src: []const u8, want: []const u8) !void {
    const rt = try js.Runtime.create(t.allocator, opts);
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    const v = js.evalScript(rt, src) catch return error.ScriptFailed;
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings(want, s);
}

test "an endless loop ends with Terminated, and try/finally cannot catch it" {
    try t.expectEqual(@as(?js.Error, error.Terminated), try outcome(.{ .instruction_limit = 100_000 }, "for(;;){}"));
    try t.expectEqual(@as(?js.Error, error.Terminated), try outcome(.{ .instruction_limit = 100_000 }, "for(;;){ try { for(;;){} } catch (e) {} finally { continue } }"));
}

test "native loops are charged too" {
    try t.expectEqual(@as(?js.Error, error.Terminated), try outcome(.{ .instruction_limit = 100_000 }, "Array.prototype.indexOf.call({length: 2**53 - 1}, 1)"));
    try t.expectEqual(@as(?js.Error, error.Terminated), try outcome(.{ .instruction_limit = 1_000_000 }, "/(a*)*b/.test('a'.repeat(5000))"));
}

test "the memory limit stops a growing script" {
    try t.expectEqual(@as(?js.Error, error.OutOfMemory), try outcome(.{ .memory_limit = 16 << 20, .instruction_limit = 20_000_000 }, "var a = []; for (;;) a.push({ x: [1, 2, 3] })"));
}

test "runaway recursion is a RangeError scripts can catch" {
    try expectString("function f() { return f() } try { f() } catch (e) { e.name }", "RangeError");
    try expectString("var o = []; for (var i = 0; i < 1e5; i++) o = [o]; try { o.flat(Infinity); 'ok' } catch (e) { e.name }", "RangeError");
    try expectString("try { eval('('.repeat(1e5)) } catch (e) { e.name }", "RangeError");
}

test "without host capabilities nothing leaks in" {
    try expectString("Date.now() + ',' + new Date(0).getTimezoneOffset()", "0,0");
    try expectString("[typeof require, typeof process, typeof fetch, typeof console].join()", "undefined,undefined,undefined,undefined");
}

// Crashes the first whole test262 run found. Each was memory unsafety or a panic a script
// could reach.

test "return into a generator suspended in the middle of an expression" {
    try expectString(
        \\var log = '';
        \\var it = { [Symbol.iterator]() { return this }, next() { return { done: false } }, return() { log += 'closed '; return {} } };
        \\function* a() { [...{}[yield]] = it }
        \\function* b() { try { [1, 2, yield 3, 4] } finally { log += 'fin ' } }
        \\for (var g of [a(), b()]) { g.next(); var r = g.return('r').value; log += r + ' ' }
        \\log
    , "closed r fin r ");
}

test "converting wrapped primitives in place" {
    try expectString("JSON.stringify([new Number(8.5), new String('s')], null, new String('-'))", "[\n-8.5,\n-\"s\"\n]");
    try expectString("'ab'.replace(/b/, { toString() { return 'X' } })", "aX");
}

test "powers of ten are the nearest doubles" {
    try expectString("var bad = 0; for (var i = -300; i <= 300; i++) if (Math.pow(10, i) !== Number('1e' + i)) bad++; [bad, 10 ** -5, 2 ** 0.5, (-8) ** 3, (-8) ** 0.5, 2 ** -1074, 2 ** 1024].join()", "0,0.00001,1.4142135623730951,-512,NaN,5e-324,Infinity");
}

test "comparing a BigInt with the largest doubles" {
    try expectString("[1n < Number.MAX_VALUE, 1n == Number.MAX_VALUE, -(2n**1023n) > -Number.MAX_VALUE].join()", "true,false,true");
}

// Gaps the mutation run found: each rule below could be broken with every test still green.

test "values held only by native code survive a collection at every allocation" {
    try expectWith(.{ .gc_stress = true, .instruction_limit = 10_000_000 },
        \\var a = ['b', 'a', 'c'].map(x => ({ k: x + x })).sort((x, y) => x.k < y.k ? -1 : 1);
        \\class A { #p = [1, 2]; get p() { return this.#p.concat([3]) } }
        \\a.map(x => x.k).join() + 'x1y22'.replace(/\d+/g, m => '<' + m + '>') + JSON.stringify({ q: new A().p })
    , "aa,bb,ccx<1>y<22>{\"q\":[1,2,3]}");
}

test "WeakMap values live exactly as long as their keys" {
    try expectWith(.{ .gc_stress = true, .instruction_limit = 10_000_000 },
        \\var w = new WeakMap(), k1 = {}, v = new WeakMap(), k2 = {};
        \\w.set(k1, { n: 'one' }); v.set(k2, k1); w.set(k2, { n: 'two' });
        \\for (var i = 0; i < 20; i++) [i, {}];
        \\w.get(v.get(k2)).n + w.get(k2).n
    , "onetwo");
}

test "loops that match nothing end, and lookahead is atomic" {
    try expectString("JSON.stringify([/(a*)*/.exec('b'), /(?:a?)*?b/.exec('aab')[0], /(?:)*x/.exec('x')[0]])", "[[\"\",null],\"aab\",\"x\"]");
    // The example in ECMA-262: the lookahead is not re-entered to try a shorter capture.
    try expectString("/(?=(a+))a*b\\1/.exec('baaabac').join()", "aba,a");
}

test "exact halves round away from zero" {
    try expectString("[2.5.toFixed(0), 1.25.toFixed(1), 0.5.toFixed(0), 1.45.toFixed(1), 25..toPrecision(1), 1.255.toExponential(2), (-2.5).toFixed(0)].join()", "3,1.3,1,1.4,3e+1,1.25e+0,-3");
}

test "the bytecode verifier refuses malformed code" {
    const bytecode = @import("bytecode.zig");
    const op = struct {
        fn b(o: bytecode.Op) u8 {
            return @intFromEnum(o);
        }
    }.b;
    const bad = error.BadBytecode;
    // Sound: two values at most, plus the verifier's margin of two.
    try t.expectEqual(@as(u32, 4), try bytecode.verify(t.allocator, &.{ op(.undef), op(.dup), op(.pop), op(.ret_value) }));
    // The join at 7 is reached with one value and with two.
    try t.expectError(bad, bytecode.verify(t.allocator, &.{ op(.undef), op(.undef), op(.jt), 8, 0, 0, 0, op(.undef), op(.ret_value) }));
    try t.expectError(bad, bytecode.verify(t.allocator, &.{op(.ret_value)})); // underflow
    try t.expectError(bad, bytecode.verify(t.allocator, &.{op(.undef)})); // runs off the end
    try t.expectError(bad, bytecode.verify(t.allocator, &.{ op(.jmp), 200, 0, 0, 0 })); // outside
    try t.expectError(bad, bytecode.verify(t.allocator, &.{ op(.jmp), 0 })); // truncated operand
    try t.expectError(bad, bytecode.verify(t.allocator, &.{255})); // no such instruction
}

test "a yielded or returned value survives until its result object is made" {
    try expectWith(.{ .gc_stress = true, .instruction_limit = 10_000_000 },
        \\function* g() { yield [1, 2].concat(3); yield 'a'.repeat(40) + 'b'; return { r: [4] } }
        \\var i = g(), a = i.next().value, b = i.next().value, c = i.next().value;
        \\a.join() + b.length + c.r[0]
    , "1,2,3414");
}

const Embedder = struct {
    calls: u32 = 0,
    /// Rejections nobody has handled yet.
    unhandled: i32 = 0,
    /// Imports that a module asked for.
    from_module: u32 = 0,

    fn from(ctx: ?*anyopaque) *Embedder {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn interrupt(ctx: ?*anyopaque) bool {
        from(ctx).calls += 1;
        return from(ctx).calls == 5;
    }
    fn now(_: ?*anyopaque) f64 {
        return 1_000_000_000_000;
    }
    fn rejection(ctx: ?*anyopaque, _: *js.Runtime, _: js.Value, _: js.Value, handled: bool) void {
        from(ctx).unhandled += if (handled) -1 else 1;
    }
    fn load(ctx: ?*anyopaque, rt: *js.Runtime, referrer: ?*js.Module, r: js.module.Request) js.Error!*js.Module {
        if (referrer != null) from(ctx).from_module += 1;
        if (r.kind) |k| {
            if (!(try k.view(rt)).eqlAscii("json")) return rt.throwType("no such type", .{});
            return js.module.json(rt, r.spec);
        }
        if (!(try r.spec.view(rt)).eqlAscii("answer")) return rt.throwType("no such module", .{});
        return js.module.compile(rt, try js.string.fromUtf8(rt, "export default 42"));
    }
    fn add(rt: *js.Runtime, c: *const js.Call) js.Error!js.Value {
        return .{ .number = try rt.toNumber(c.arg(0)) + try rt.toNumber(c.arg(1)) };
    }
};

test "the host can interrupt a script that has no other limit" {
    var e: Embedder = .{};
    try t.expectEqual(@as(?js.Error, error.Terminated), try outcome(.{ .host = .{ .ctx = &e, .interrupt = Embedder.interrupt } }, "for(;;) try { for(;;); } catch {}"));
    try t.expectEqual(@as(u32, 5), e.calls);
}

test "the host grants a clock, a function, a module loader and rejection reports" {
    var e: Embedder = .{};
    const rt = try js.Runtime.create(t.allocator, .{ .host = .{ .ctx = &e, .now = Embedder.now, .load_module = Embedder.load, .rejection = Embedder.rejection } });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    const f = try js.function.newNative(rt, Embedder.add, "add", 2, 0, &.{});
    try rt.realm.global.put(rt, .{ .string = try rt.intern(.{ .latin1 = "add" }) }, .{ .object = f }, .hidden);
    _ = try js.evalScript(rt, "var got = [add(2, 3), Date.now()]; import('answer').then(m => got.push(m.default)); import('other').catch(e => got.push(e.message)); Promise.reject(1);");
    try rt.runJobs();
    const v = try js.evalScript(rt, "got.join()");
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings("5,1000000000000,no such module,42", s);
    // `import('other')` is reported rejected, then handled once `catch` is attached.
    try t.expectEqual(@as(i32, 1), e.unhandled);
}

test "text a module evaluates imports as the module does" {
    var e: Embedder = .{};
    const rt = try js.Runtime.create(t.allocator, .{ .gc_stress = true, .host = .{ .ctx = &e, .load_module = Embedder.load } });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    const m = try js.module.compile(rt, try js.string.fromUtf8(rt,
        \\globalThis.got = []; const add = (m) => got.push(m.default); globalThis.late = Function("return import('answer')");
        \\import('answer').then(add); eval("import('answer')").then(add); (0, eval)("eval(\"import('answer')\")").then(add); late().then(add);
    ));
    try rt.heap.root(&m.cell);
    try js.module.link(rt, m);
    _ = try js.module.evaluate(rt, m);
    try rt.runJobs();
    try t.expectEqual(@as(u32, 4), e.from_module);
    // Called from outside, the function is still the module's; a script's own text is nobody's.
    _ = try js.evalScript(rt, "late(); eval(\"import('answer')\")");
    try rt.runJobs();
    try t.expectEqual(@as(u32, 5), e.from_module);
    const v = try js.evalScript(rt, "got.join()");
    try t.expect((try v.string.view(rt)).eqlAscii("42,42,42,42"));
}

test "import attributes: the type, what is not known, and JSON modules" {
    var e: Embedder = .{};
    const rt = try js.Runtime.create(t.allocator, .{ .gc_stress = true, .host = .{ .ctx = &e, .load_module = Embedder.load } });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    // The host takes the name of a JSON module for its text.
    const m = try js.module.compile(rt, try js.string.fromUtf8(rt,
        \\import a from '{"n":[1,2]}' with { type: 'json' }; import { default as b } from 'answer' with {}; import * as c from ' "x" '
        \\with { "type": 'json', }; import '3' with { type: 'json' }; export { default as d } from 'null' with { type: 'json' };
        \\globalThis.got = [a.n.join(), b, c.default, Object.keys(c)]; const say = (f) => f.then((m) => got.push(m.default), (x) => got.push(x.name));
        \\say(import('{"n":4}', { with: { type: 'json' } }).then((m) => ({ default: m.default.n }))); say(import('answer', {})); say(import('5', { with: { type: 'css' } }));
        \\say(import('5', { with: { type: 1 } })); say(import('5', { with: { kind: 'json' } })); say(import('{', { with: { type: 'json' } })); say(import('5', { with: 1 }));
    ));
    try rt.heap.root(&m.cell);
    try js.module.link(rt, m);
    _ = try js.module.evaluate(rt, m);
    try rt.runJobs();
    const v = try js.evalScript(rt, "got.map(String).sort().join('|')");
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings("1,2|4|42|42|SyntaxError|TypeError|TypeError|TypeError|TypeError|default|x", s);
    for ([_][]const u8{ "import 'a' with { type: 'json', type: 'json' }", "import 'a' with { type: json }", "import 'a' with", "import 'a' with { [type]: 'json' }", "export * from 'a' with { , }" }) |bad| {
        try t.expectError(error.Throw, js.module.compile(rt, try js.string.fromUtf8(rt, bad)));
        _ = try rt.catchValue();
    }
    const unknown = try js.module.compile(rt, try js.string.fromUtf8(rt, "import 'answer' with { kind: 'x' }"));
    try rt.heap.root(&unknown.cell);
    try t.expectError(error.Throw, js.module.link(rt, unknown));
}

test "library functions of ES2024 and later" {
    try expectString(
        \\const out = [];
        \\const log = (...x) => out.push(x.join());
        \\const g = Object.groupBy([1, 2, 3, 4], (x) => x % 2 ? 'odd' : 'even'); log(Object.getPrototypeOf(g), Object.keys(g), g.odd);
        \\log(Map.groupBy([0, -0, 1], (x) => x).get(0).length);
        \\log(JSON.stringify(Object.groupBy([1.5, 2, 1.5, null, true, 2n], (x) => x), (k, v) => typeof v === 'bigint' ? 'big' : v));
        \\const a = new Set([1, 2, 3]), b = new Set([3, 4]);
        \\log([...a.union(b)], [...a.intersection(b)], [...a.difference(b)], [...a.symmetricDifference(b)]);
        \\log(new Set([3]).isSubsetOf(a), a.isSupersetOf(b), a.isDisjointFrom(new Map([[9, 1]])));
        \\const m = new Map(); log(m.getOrInsert('a', 1), m.getOrInsertComputed('a', () => 2), m.getOrInsertComputed('b', (k) => k + 1));
        \\log(RegExp.escape('a.b-c'), new RegExp(RegExp.escape('1+1')).test('1+1'), Error.isError(new TypeError), Error.isError({ name: 'Error' }));
        \\const w = new Uint8Array([1, 2, 3]), moved = w.buffer.transfer(2); log(w.length, moved.byteLength, w.buffer.detached);
        \\let closed = 0; const many = () => ({ __proto__: Iterator.prototype, n: 0, next() { return { value: this.n++, done: false } }, return() { closed++; return {} } });
        \\log(many().filter((x) => x % 2).map((x) => x * 10).drop(1).take(2).toArray(), closed);
        \\log(many().flatMap((x) => [x, x]).take(3).toArray(), many().some((x) => x > 3), many().find((x) => x > 6), closed);
        \\log([1, 2, 3].values().reduce((x, y) => x + y), Iterator.from({ next: () => ({ done: true }) }).toArray().length);
        \\const h = many().map(() => { throw new RangeError }); try { h.next() } catch (e) { log(e.name, closed, h.next().done) }
        \\const p = Promise.resolve(); log(Promise.try(() => p) === p); let read = 0;
        \\log({ __proto__: Iterator.prototype, n: 0, next() { return { done: this.n++ > 3, get value() { return ++read } } } }.drop(3).next().value);
        \\const gone = new ArrayBuffer(4), view = new DataView(gone, 1); gone.transfer(); log(view.byteLength, view.byteOffset);
        \\for (const n of [2 ** 53, 2 ** 53 - 1, Infinity]) try { log(typeof [].values().take(n)) } catch (e) { log(e.name) }
        \\const again = many().map(() => again.next()); try { again.next() } catch (e) { log(e.name) }
        \\out.join('|')
    , ",odd,even,1,3|2|{\"2\":[2,\"big\"],\"1.5\":[1.5,1.5],\"null\":[null],\"true\":[true]}|1,2,3,4,3,1,2,1,2,4|true,false,true|1,1,b1|\\x61\\.b\\x2dc,true,true,false|0,2,true|30,50,1|0,0,1,true,7,4|6,0|RangeError,5,true|true|1|0,0|RangeError|object|object|TypeError");
}

test "buffers that change their size, and the views that follow" {
    try expectString(
        \\const out = [], log = (...x) => out.push(x.join()), b = new ArrayBuffer(4, { maxByteLength: 16 });
        \\const whole = new Uint8Array(b), part = new Uint16Array(b, 2, 1), rest = new Uint32Array(b, 4), v = new DataView(b, 1), w = new DataView(b, 0, 4);
        \\const see = () => log(b.byteLength, whole.length, part.length, part.byteOffset, rest.length, (() => { try { return v.byteLength } catch (e) { return e.name } })(), (() => { try { return w.getUint8(3) } catch (e) { return e.name } })());
        \\whole.set([1, 2, 3, 4]); see(); b.resize(11); see(); b.resize(3); see(); b.resize(16); see(); log(whole.join(''));
        \\log(whole.subarray(2).length, whole.subarray(2, 5).length); const tail = whole.subarray(2); b.resize(8); log(tail.length);
        \\log(b.resizable, b.maxByteLength, new ArrayBuffer(3).resizable, new ArrayBuffer(3).maxByteLength);
        \\for (const f of [() => b.resize(17), () => new ArrayBuffer(1).resize(1), () => new ArrayBuffer(2, { maxByteLength: 1 })]) try { f() } catch (e) { log(e.name) }
        \\const m = b.transfer(), x = m.transferToFixedLength(); log(b.byteLength, b.maxByteLength, m.detached, x.resizable, x.byteLength);
        \\const s = new SharedArrayBuffer(2, { maxByteLength: 4 }); s.grow(4); try { s.grow(3) } catch (e) { log(e.name, s.growable, s.byteLength) }
        \\out.join('|')
    , "4,4,1,2,0,3,4|11,11,1,2,1,10,4|3,3,0,0,0,2,TypeError|16,16,1,2,3,15,0|1230000000000000|14,3|6|true,16,false,3|RangeError|TypeError|RangeError|0,0,true,false,8|RangeError,true,4");
}

test "regular expressions with sets, strings in them, modifiers and names used twice" {
    try expectString(
        \\const out = [], log = (...x) => out.push(x.join()), all = (re, s) => log((s.match(re) ?? ['-']).join(''));
        \\all(/[\p{L}--[a-z]]/gv, 'aBcD\u00e9'); all(/[\w&&\d]/gv, 'a1_2'); all(/[[a-z]--[aeiou]]/gv, 'hello'); all(/[^\d\s]/gv, '1 a2 b');
        \\all(/^[\q{abc|d|}x]$/v, 'abc'); log(/^[\q{abc|d|}x]$/v.test(''), /^[\q{abc}]$/v.test('ab')); all(/[\q{a|ab|abc}]/gv, 'abcab');
        \\all(/[[a-c]\-\&]/gv, 'ab-&-z'); all(/[^\P{Lu}]/giv, 'aB1'); all(/\P{Lu}/giv, 'aB1'); all(/[\w--k]/giv, 'k\u212aKs\u017f');
        \\const family = '\u{1f468}\u200d\u{1f469}\u200d\u{1f467}'; log(/^\p{RGI_Emoji}$/v.test(family), /^\p{Emoji_Keycap_Sequence}$/v.test('1\ufe0f\u20e3'), /^\p{RGI_Emoji_Flag_Sequence}$/v.test('\u{1f1e6}\u{1f1ff}'), new RegExp('^[\\p{RGI_Emoji}--\\q{' + family + '}]$', 'v').test(family));
        \\const bad = ['[a--b&&c]', '[a-z--b]', '[ab--c]', '[^\\q{ab}]', '[(]', '[a&&&b]', '[--a]', '\\P{RGI_Emoji}', '[&&]', '[a!!b]', '[a-]'];
        \\log(bad.filter((s) => { try { new RegExp(s, 'v'); return true } catch (e) { return !(e instanceof SyntaxError) } }).length);
        \\const v = /a/gv; log(v.flags, v.unicodeSets, v.unicode); try { new RegExp('a', 'uv') } catch (e) { log(e.name) }
        \\log(/(?i:a)b/.test('Ab'), /(?i:a)b/.test('AB'), /(?-i:a)b/i.test('AB'), /(?-i:a)b/i.test('aB'), /^(?m:^b$)/m.test('b'), /(?s:.)./.test('\n\n'), /(?s-m:.)$/m.test('\n'));
        \\for (const s of ['(?i-i:a)', '(?ii:a)', '(?-:a)', '(?g:a)', '(?i)']) try { new RegExp(s); log('no', s) } catch (e) {}
        \\const d = /(?<y>\d{4})-(?<m>\d\d)|(?<m>\d\d)\/(?<y>\d{4})/d, r = d.exec('07/2026'); log(r.groups.y, r.groups.m, Object.keys(r.groups), r.indices.groups.y);
        \\log('2026-07'.replace(d, '$<m>.$<y>'), /(?:(?<q>')|(?<q>"))x\k<q>/.exec(`'x"x"`)[0]); try { new RegExp('(?:(?<a>x)|y)(?<a>z)') } catch (e) { log(e.name) }
        \\out.join('|')
    , "BD\u{e9}|12|hll|ab|abc|true,false|abcab|ab-&-|aB|1|s\u{17f}|true,true,true,false|0|gv,true,false|SyntaxError|true,false,false,true,true,false,true|2026,07,y,m,3,7|07.2026,\"x\"|SyntaxError");
}

test "bytes as base64 and hex, and numbers of two bytes" {
    // The first seven are the test vectors of RFC 4648 section 10.
    try expectString(
        \\const out = [], log = (...x) => out.push(x.join()), bytes = (s) => Uint8Array.from(s, (c) => c.charCodeAt(0));
        \\log(['', 'f', 'fo', 'foo', 'foob', 'fooba', 'foobar'].map((s) => bytes(s).toBase64())); log(bytes('foobar').toHex(), Uint8Array.fromHex('666F6f').length);
        \\log(new Uint8Array([251, 255]).toBase64({ alphabet: 'base64url', omitPadding: true }), Uint8Array.fromBase64('-_8', { alphabet: 'base64url' }), Uint8Array.fromBase64(' Zm9 v\nYg = = '));
        \\for (const [s, how] of [['Zg', 'strict'], ['Zh==', 'strict'], ['Z', 'loose'], ['Zg=', 'loose'], ['Zm9v=', 'loose'], ['-_8', 'loose']]) try { log(Uint8Array.fromBase64(s, { lastChunkHandling: how })) } catch (e) { log(e.name) }
        \\log(Uint8Array.fromBase64('Zm9vZg', { lastChunkHandling: 'stop-before-partial' }));
        \\const a = new Uint8Array(4), r = a.setFromBase64('Zm9vYmFy'); log(a, r.read, r.written); try { a.setFromHex('0102zz') } catch (e) { log(e.name, a) }
        \\const f = new Float16Array([1.1, 65520, 1e-8, -0, NaN]); log(f, Object.is(f[3], -0), Math.f16round(1.1), new DataView(f.buffer).getFloat16(0, true));
        \\out.join('|')
    , ",Zg==,Zm8=,Zm9v,Zm9vYg==,Zm9vYmE=,Zm9vYmFy|666f6f626172,3|-_8,251,255,102,111,111,98|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|SyntaxError|102,111,111|102,111,111,0,4,3|SyntaxError,1,2,111,0|1.099609375,Infinity,0,0,NaN,true,1.099609375,1.099609375");
}

test "promises that are settled from outside" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    _ = try js.evalScript(rt, "var got = []; const w = Promise.withResolvers(); w.promise.then((x) => got.push(x)); w.resolve(1);" ++
        "Promise.try((x) => x + 1, 1).then((x) => got.push(x)); Promise.try(() => { throw 3 }).catch((x) => got.push(x));");
    try rt.runJobs();
    const v = try js.evalScript(rt, "got.join()");
    const s = try js.string.toUtf8(t.allocator, try v.string.view(rt));
    defer t.allocator.free(s);
    try t.expectEqualStrings("1,2,3", s);
}
