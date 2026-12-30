//! `Intl` against ICU: anchors.txt holds what Node answers (tools/intl.js).
const std = @import("std");
const js = @import("../root.zig");
const t = std.testing;

fn eval(rt: *js.Runtime, src: []const u8) ![]u8 {
    const x = js.evalScript(rt, src) catch |e| {
        if (e != error.Throw) return e;
        const s = try rt.toStr(try rt.catchValue());
        return js.string.toUtf8(t.allocator, try s.view(rt));
    };
    const s = try rt.toStr(x);
    return js.string.toUtf8(t.allocator, try s.view(rt));
}

test "what Intl formats is what ICU formats" {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, @embedFile("anchors.txt"), "\n"), '\n');
    _ = lines.next();
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    t.allocator.free(try eval(rt, lines.next().?));
    var wrong: usize = 0;
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        const tab = std.mem.indexOfScalar(u8, line, '\t').?;
        const src = try std.fmt.allocPrint(t.allocator, "JSON.stringify(({s}))", .{line[0..tab]});
        defer t.allocator.free(src);
        const got = try eval(rt, src);
        defer t.allocator.free(got);
        if (std.mem.eql(u8, got, line[tab + 1 ..])) continue;
        wrong += 1;
        std.debug.print("{s}\n  ICU:  {s}\n  here: {s}\n", .{ line[0..tab], line[tab + 1 ..], got });
    }
    try t.expect(n > 280);
    try t.expectEqual(@as(usize, 0), wrong);
}

fn expect(rt: *js.Runtime, src: []const u8, want: []const u8) !void {
    const got = try eval(rt, src);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

test "a locale without data gives English, and never an error" {
    const rt = try js.Runtime.create(t.allocator, .{});
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    try expect(rt, "['de', 'fr-CA', 'zh-Hans-CN', 'ar-EG-u-nu-arab', 'tlh', 'x'.repeat(8), ['de', 'en-GB']].map(l => new Intl.NumberFormat(l).resolvedOptions().locale).join()", "en-US,en-US,en-US,en-US,en-US,en-US,en-GB");
    try expect(rt, "(1234.5).toLocaleString('de-DE') + ' ' + new Date(0).toLocaleDateString('de')", "1,234.5 1/1/1970");
    try expect(rt, "Intl.NumberFormat.supportedLocalesOf(['de', 'en-AU', 'en-GB']).join()", "en-AU,en-GB");
}

test "local time is the host's, under the name it gives" {
    const zone = struct {
        fn offset(_: ?*anyopaque, ms: f64, _: bool) f64 {
            // Summer from 29 March to 25 October 2026.
            return if (ms >= 1774746000000 and ms < 1792890000000) 120 else 60;
        }
        fn name(_: ?*anyopaque) []const u8 {
            return "Europe/Berlin";
        }
    };
    const src = "[Date.UTC(2026, 0, 1), Date.UTC(2026, 6, 1)].map(x => new Date(x).toLocaleTimeString('en-GB', {timeZoneName: 'short'})).join() + ' ' + new Intl.DateTimeFormat().resolvedOptions().timeZone";
    {
        const rt = try js.Runtime.create(t.allocator, .{ .host = .{ .tz_offset = zone.offset, .tz_name = zone.name } });
        defer rt.destroy();
        rt.enter();
        defer rt.leave();
        try expect(rt, src, "01:00:00 CET,02:00:00 CEST Europe/Berlin");
    }
    const rt = try js.Runtime.create(t.allocator, .{ .host = .{ .tz_offset = zone.offset } });
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    try expect(rt, src, "01:00:00 GMT+1,02:00:00 GMT+2 +01:00");
}

test "formatters live and die with the collector, at every step of their making" {
    var opts: js.Options = .{};
    opts.gc_stress = true;
    const rt = try js.Runtime.create(t.allocator, opts);
    defer rt.destroy();
    rt.enter();
    defer rt.leave();
    try expect(rt,
        \\var f = new Intl.NumberFormat('en', {get style() { return 'cur' + 'rency' }, currency: {toString() { return 'e' + 'ur' }}}).format;
        \\var d = new Intl.DateTimeFormat('en', {timeZone: 'Asia/' + 'Tokyo', dateStyle: 'medium'}).format;
        \\var s = [...new Intl.Segmenter('en', {granularity: 'word'}).segment('one ' + 'two')].map(x => x.segment);
        \\var l = new Intl.ListFormat('en').formatToParts(function* () { yield 'a' + 1; yield 'b' + 2 }()).map(x => x.value);
        \\var c = ['b' + 1, 'a' + 1].sort(new Intl.Collator().compare);
        \\[f(1.5), d(0), ...s, ...l, ...c, new Intl.Locale(new String('en-' + 'gb'), {calendar: 'greg' + 'ory'})].join('|')
    , "€1.50|Jan 1, 1970|one| |two|a1| and |b2|a1|b1|en-GB-u-ca-gregory");
}

test "work on long input is counted" {
    for ([_][]const u8{
        "var s = 'a'.repeat(1 << 20); for (;;) s.localeCompare(s)",
        "var s = '\\u00e9'.repeat(1 << 20); for (;;) s.localeCompare(s)",
        "var n = 10n ** 100000n; for (;;) n.toLocaleString()",
        "var g = new Intl.Segmenter('en', {granularity: 'sentence'}).segment('a'.repeat(1 << 20)); for (;;) g.containing(1)",
        "var g = new Intl.Segmenter().segment('a' + '\\u0301'.repeat(1 << 20)); for (;;) g.containing(1)",
        "Intl.getCanonicalLocales({length: 2 ** 53 - 1})",
        "new Intl.ListFormat().format(function* () { for (;;) yield 'a' }())",
    }) |src| {
        const rt = try js.Runtime.create(t.allocator, .{ .instruction_limit = 20_000_000, .memory_limit = 256 << 20 });
        defer rt.destroy();
        rt.enter();
        defer rt.leave();
        const e = if (js.evalScript(rt, src)) |_| return error.TestUnexpectedResult else |e| e;
        try t.expect(e == error.Terminated or e == error.OutOfMemory);
    }
}
