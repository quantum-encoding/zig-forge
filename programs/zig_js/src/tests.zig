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
    const rt = try js.Runtime.create(t.allocator, .{ .instruction_limit = 10_000_000 });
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
