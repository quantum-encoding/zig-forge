//! Pages that take apart what is being worked on, in the middle of it. Each is read by the parser of
//! real pages, and its freed memory is filled and watched.

const std = @import("std");
const bind = @import("bind.zig");
const Live = @import("tests.zig").Live;
const js = bind.js;
const testing = std.testing;
const options = @import("build_options");
const dom = @import("../html/dom.zig");

fn gc(rt: *js.Runtime, _: *const js.Call) bind.Error!js.Value {
    rt.heap.collect();
    return .undefined;
}

const first = "function LONG(c) { return c.repeat(300) } function name(f) { try { f(); return 'ok' } catch (e) { return e.name } }";

/// The page as it is when its first script, which only makes the parser wait, has not come yet.
/// From then on scripts have `gc()`, and with `stress` every allocation collects.
const Hostile = struct {
    counted: std.heap.DebugAllocator(.{ .safety = true, .stack_trace_frames = 0 }) = .init,
    poison: js.testing.Poison,
    live: *Live,

    fn open(html: []const u8, stress: bool) !*Hostile {
        const h = try testing.allocator.create(Hostile);
        errdefer testing.allocator.destroy(h);
        h.* = .{ .poison = undefined, .live = undefined };
        h.poison = .{ .child = h.counted.allocator() };
        const page = try std.mem.concat(testing.allocator, u8, &.{ "<!doctype html><script src=/first.js></script>", html });
        defer testing.allocator.free(page);
        h.live = try Live.load(h.poison.allocator(), .{ .url = "http://localhost:3000/", .bytes = page, .source = .this_computer });
        h.live.files = &.{.{ "/first.js", first, "text/javascript" }};
        const rt = h.live.engine.world.rt;
        rt.enter();
        defer rt.leave();
        try bind.putMethod(rt, rt.realm.global, .{ .name = "gc", .f = gc });
        rt.heap.stress = stress;
        return h;
    }

    fn close(h: *Hostile) !void {
        h.live.engine.world.rt.heap.stress = false;
        h.live.close();
        h.poison.deinit();
        const left = h.counted.deinit();
        testing.allocator.destroy(h);
        try testing.expectEqual(.ok, left);
    }
};

/// Load the page and compare what its scripts logged. A `|` ends each line.
fn expect(html: []const u8, want: []const u8) !void {
    for ([_]bool{ false, true }) |stress| {
        const h = try Hostile.open(html, stress);
        if (stress) h.live.engine.task_ms = 1e9;
        if (stress) h.live.engine.total_limit = null;
        try h.live.finish();
        _ = try h.live.engine.view.fresh();
        const got = try testing.allocator.dupe(u8, try h.live.plain());
        defer testing.allocator.free(got);
        try h.close();
        errdefer std.debug.print("with stress {}\n", .{stress});
        try testing.expectEqualStrings(want, got);
    }
}

test "formatting elements that are opened again keep apart from the first" {
    // The copy is made while the first has attributes a script wrote.
    try expect(
        \\<body><div id=d><p><b class=a>one<script>
        \\document.querySelector('b').className = LONG('x'); document.querySelector('b').title = LONG('t');
        \\</script><p>two</div><script>
        \\let [b1, b2] = document.querySelectorAll('b'); console.log(b1.className.length, b2.className, b2.title.length);
        \\b1.remove(); b1 = null; gc(); console.log(b2.className); b2.setAttribute('class', LONG('y')); gc(); b2.removeAttribute('class');
        \\b2.title = 'z'; b2.remove(); b2 = null; gc(); console.log(document.querySelectorAll('b').length)</script>
    , "300 a 0|a|0|");
    try expect(
        \\<body><p><b id=x><script>x.setAttribute('k', LONG('v'))</script></p><p>two<script>
        \\const [b1, b2] = document.querySelectorAll('b'); b1.setAttribute('k2', 'w'); gc(); b1.setAttribute('k', LONG('u')); gc();
        \\console.log(b2.attributes.length, b2.id, b1.attributes.length); b2.setAttribute('id', 'y'); console.log(b1.id, b2.id)</script>
    , "1 x 3|x y|");
    // The same by the adoption agency: a misnested end tag.
    try expect(
        \\<body><a href=q class=c><script>document.querySelector('a').href = LONG('h')</script><div>in</a>after<script>
        \\const l = [...document.querySelectorAll('a')]; console.log(l.length, l[0].getAttribute('href').length, l[1].getAttribute('href'));
        \\l[0].removeAttribute('href'); l[0].remove(); l[0] = 0; gc(); l[1].setAttribute('class', LONG('d')); l[1].removeAttribute('href'); gc(); console.log(l[1].attributes.length)</script>
    , "2 300 q|1|");
}

test "tags for elements that are there already add to what scripts wrote" {
    try expect(
        \\<script>document.documentElement.setAttribute('x', LONG('y'))</script><body><html foo=1 x=2><script>
        \\const e = document.documentElement; gc(); console.log(e.getAttribute('x').length, e.getAttribute('foo'));
        \\e.setAttribute('foo', LONG('z')); gc(); e.removeAttribute('x'); e.setAttribute('bar', '3'); gc(); console.log(e.attributes.length)</script>
    , "300 1|2|");
    try expect(
        \\<body id=b><script>document.body.title = LONG('t')</script><body foo=1 id=c><script>
        \\const e = document.body; gc(); console.log(e.title.length, e.id, e.getAttribute('foo')); e.removeAttribute('id'); e.foo = 1; e.setAttribute('foo', LONG('f')); gc();
        \\console.log(e.attributes.length)</script>
    , "300 b 1|2|");
}

const taken =
    \\<body><script>
    \\let hook = null; const at = () => { const h = hook; hook = null; if (h) { h(); gc() } };
    \\customElements.define('x-a', class extends HTMLElement { disconnectedCallback() { at() } });
    \\</script>
;

test "custom elements that change the tree while they are taken out of it" {
    // The new parent of all would be its own child.
    try expect(taken ++
        \\<div id=p><x-a id=a></x-a></div><script>
        \\const x = document.createElement('div'); hook = () => console.log(name(() => x.append(p)));
        \\a.replaceWith(x); console.log(document.contains(x), x.parentNode === p, x.childNodes.length)</script>
    , "HierarchyRequestError|true true 0|");
    try expect(taken ++
        \\<div id=p><x-a id=a></x-a><i></i></div><script>
        \\const x = document.createElement('div'); hook = () => console.log(name(() => x.append(p)));
        \\p.replaceChildren(x); console.log(document.contains(x), x.parentNode === p, p.childNodes.length)</script>
    , "HierarchyRequestError|true true 1|");
    // Its neighbour goes to another list.
    try expect(taken ++
        \\<div id=p><x-a id=a></x-a><i id=i></i></div><div id=q></div><script>
        \\const x = document.createElement('u'); hook = () => { q.append(i) };
        \\a.replaceWith(x); console.log(p.innerHTML, q.innerHTML)</script>
    , "<u></u> <i id=\"i\"></i>|");
    try expect(taken ++
        \\<div id=p><x-a id=a></x-a><i id=i></i></div><script>
        \\const e = p; hook = () => { e.remove(); }; e.textContent = 'text'; console.log(e.isConnected, e.textContent);
        \\</script>
    , "false text|");
    try expect(taken ++
        \\<div id=p><x-a id=a></x-a></div><script>
        \\hook = () => { p.outerHTML = '<s></s>' }; a.outerHTML = '<u>1</u><u>2</u>'; console.log(document.querySelectorAll('u, s').length);
        \\</script>
    , "1|");
}

test "ranges whose nodes go while they are emptied" {
    try expect(taken ++
        \\<div id=p><b id=b>one</b><x-a id=a></x-a><i id=i>two</i><u id=u>three</u></div><script>
        \\const r = new Range(); r.setStart(b.firstChild, 1); r.setEnd(u.firstChild, 2);
        \\const l = [i, u, b, p], e = p; hook = () => { for (const x of l) x.remove() };
        \\r.deleteContents(); console.log(e.innerHTML, r.collapsed)</script>
    , " true|");
    try expect(taken ++
        \\<div id=p><b id=b>one</b><x-a id=a></x-a><i id=i>two</i><u id=u>three</u></div><script>
        \\const r = new Range(); r.setStart(b.firstChild, 1); r.setEnd(u.firstChild, 2);
        \\hook = () => { p.textContent = '' };
        \\const f = r.extractContents(); console.log(f.textContent, f.childNodes.length, p.childNodes.length)</script>
    , "netwoth 4 0|");
    try expect(taken ++
        \\<div id=p><x-a id=a>x</x-a></div><script>
        \\const r = new Range(), s = document.createElement('s'); r.selectNodeContents(p);
        \\hook = () => { document.body.textContent = '' };
        \\console.log(name(() => r.surroundContents(s)), s.innerHTML)</script>
    , "ok <x-a id=\"a\">x</x-a>|");
    // What goes round it is a script, and takes itself out.
    try expect(
        \\<body><div id=p>text</div><script>
        \\const r = new Range(), s = document.createElement('script'); r.selectNodeContents(p); s.textContent = 'gone'; let ran = 0;
        \\p.firstChild.data = 'ran++; document.currentScript.remove(); document.body.textContent = ""; gc()';
        \\console.log(name(() => r.surroundContents(s)), ran)</script>
    , "InvalidNodeTypeError 1|");
}

test "lists whose prototype is a proxy that empties them" {
    try expect(
        \\<body><p id=a1></p><p id=a2></p><p id=a3></p><p id=a4></p><script>
        \\const l = document.getElementsByTagName('p'); let n = 0;
        \\Object.setPrototypeOf(l, new Proxy({}, { has(t, k) { if (typeof k === 'string' && k[0] === 'a') { n++; for (const e of [...document.querySelectorAll('p')]) e.remove(); for (let i = 0; i < 50; i++) document.getElementsByTagName('q' + i).length; document.body.append(LONG('t')); Reflect.get(HTMLCollection.prototype, 'length', l); gc() } return false } }));
        \\console.log(Object.getOwnPropertyNames(l).join(), n)</script>
    , "0,1,2,3,a1,a2,a3,a4 4|");
    try expect(
        \\<body><p id=p b=1 c=2 d=3 e=4></p><script>
        \\const l = p.attributes; let n = 0;
        \\Object.setPrototypeOf(l, new Proxy({}, { has(t, k) { n++; for (const a of ['b', 'c', 'd', 'e']) p.removeAttribute(a); gc(); return false } }));
        \\console.log(name(() => Object.getOwnPropertyNames(l)), n > 0, [...p.getAttributeNames()].length)</script>
    , "ok true 1|");
}

test "filters and conversions that take the node away they are asked about" {
    try expect(
        \\<body><div id=t><b><i>1</i></b><u>2</u></div><script>
        \\const w = document.createTreeWalker(t, 1, { get acceptNode() { const e = t.firstChild; if (e) e.remove(); gc(); return () => 3 } }); let n = 0;
        \\while (w.nextNode()) n++; console.log(n);
        \\const it = document.createNodeIterator(document.body, 1, { get acceptNode() { document.body.textContent = ''; gc(); return () => 1 } });
        \\it.nextNode(); it.nextNode(); it.previousNode(); console.log(document.body.childNodes.length)</script>
    , "0|0|");
    try expect(
        \\<body><p id=p></p><script>
        \\const long = 'data-' + LONG('n'); p.setAttribute(long, 'v'); p.toggleAttribute(long); gc(); p.setAttributeNS(null, long, 'v'); p.removeAttribute(long);
        \\p.setAttribute(long, 'v'); const a = p.attributes[1]; p.removeAttributeNode(a); gc(); console.log(a.name.length, a.value, p.attributes.length);
        \\new MutationObserver((l) => console.log(l.length, l[0].attributeName.length)).observe(p, { attributes: true }); p.setAttribute(long, 'v'); p.removeAttribute(long)</script>
    , "305 v 1|2 305|");
    try expect(
        \\<body><div id=o><p id=p></p></div><script>
        \\const e = p; let o2 = o; const s = { toString() { e.remove(); o2?.remove(); o2 = null; gc(); return 'x' } };
        \\e.insertAdjacentText('afterend', s); console.log(e.parentNode); document.body.append(e); o2 = e; e.replaceWith(s, s); console.log(document.querySelector('p')); o2 = e;
        \\e.before(s); o2 = e; e.after(s); console.log(e.parentNode)</script>
    , "null|null|null|");
    try expect(
        \\<body><script>
        \\document.dir = { toString() { document.documentElement.remove(); gc(); return 'rtl' } }; console.log(document.dir, document.documentElement)</script>
    , " null|");
    try expect(
        \\<body><script>
        \\function* g() { yield 1 } const seen = []; const list = { [Symbol.iterator]() { return { next() { return { get done() { gc(); return seen.length > 2 }, get value() { gc(); seen.push(1); return ['k' + seen.length, 'v'] } } } } } };
        \\console.log(new URLSearchParams(list).toString())</script>
    , "k1=v&k2=v&k3=v|");
}

test "observers of what is gone make room while others are added" {
    try expect(
        \\<body><div id=d><p id=p></p></div><script>
        \\const o = new MutationObserver((l) => console.log(l.length)); o.observe(document, { childList: true, subtree: true });
        \\for (let i = 0; i < 31; i++) o.observe(document.createElement('i'), { childList: true, subtree: true });
        \\const e = d; gc(); p.remove(); e.remove(); gc(); e.append('x')</script>
    , "3|");
}

test "a script that is gone before it is run" {
    // The parser itself puts back what holds an element that has a class by then.
    try expect(
        \\<body><a><div id=q><x-b></x-b><script>{ const e = q; e.remove(); customElements.define('x-b', class extends HTMLElement { constructor() { super(); console.log('made'); const take = () => { const s = document.getElementById('s'); s?.remove(); return !!s }; if (take()) { gc(); window.kept = Array.from({ length: 9 }, () => document.createElement('script')); for (const o of kept) o.append("console.log('other')") } } }) }
        \\</script></a><script id=s>console.log('ran')</script><script>console.log('last')</script>
    , "made|last|");
    try expect(
        \\<body><script>
        \\customElements.define('x-b', class extends HTMLElement { constructor() { super(); const s = document.getElementById('s'); if (s) { s.remove(); gc() } } });
        \\const t = document.createElement('template'); t.innerHTML = '<x-b></x-b>'; new MutationObserver(() => { document.getElementById('s')?.remove(); gc() }).observe(document, { childList: true, subtree: true });
        \\</script><body onload="gc()"><x-b></x-b><script id=s>console.log('ran')</script><script>console.log('last')</script>
    , "last|");
}

test "handlers that take away what is clicked, typed in, chosen and sent" {
    const h = try Hostile.open(
        \\<body style="margin: 0"><form id=f><input id=i required style="display: block; width: 200px; height: 30px"><button id=b style="display: block; width: 200px; height: 30px">b</button></form>
        \\<select id=s><option>1<option>2</select><script>
        \\const wipe = (id, kind) => document.getElementById(id).addEventListener(kind, () => { console.log(kind); document.body.textContent = ''; for (const k of 'fibs') delete window[k]; gc() });
        \\</script>
    , false);
    try h.live.finish();
    const e = h.live.engine;
    e.task_ms = 1e9;
    e.total_limit = null;
    e.world.rt.heap.stress = true;
    const steps = [_]struct { []const u8, []const u8 }{ .{ "i", "invalid" }, .{ "i", "beforeinput" }, .{ "s", "input" }, .{ "b", "mouseup" }, .{ "b", "pointerdown" }, .{ "i", "focus" }, .{ "f", "submit" } };
    for (steps) |s| {
        const src = try std.fmt.allocPrint(testing.allocator,
            \\document.body.innerHTML = '<form id=f><input id=i required><button id=b>b</button></form><select id=s><option>1<option>2</select>'; wipe('{s}', '{s}'); document.getElementById('{s}').focus()
        , .{ s[0], s[1], if (s[0][0] == 's') "s" else "i" });
        defer testing.allocator.free(src);
        e.task(src, struct {
            fn f(x: []const u8, w: *@TypeOf(e.world)) bind.Error!void {
                _ = try w.runSource(x, "", 1, "");
            }
        }.f);
        _ = try e.view.fresh();
        if (s[0][0] == 's') _ = e.give(.{ .pick = 1 }) else if (s[0][0] == 'b') try h.live.click("b") else {
            if (s[1][0] != 'i') _ = e.give(.{ .text = "ab" });
            _ = e.give(.{ .key_down = .{ .key = "Enter" } });
            _ = e.give(.{ .key_up = .{ .key = "Enter" } });
        }
        _ = try e.view.fresh();
    }
    try testing.expectEqual(null, e.ended);
    for (steps) |s| {
        errdefer std.debug.print("{s} in {s}\n", .{ s[1], h.live.log.items });
        try testing.expect(std.mem.find(u8, h.live.log.items, s[1]) != null);
    }
    try h.close();
}

test "dates of years far away" {
    try expect(
        \\<body><style>input:invalid { color: red } input:in-range { top: 0 }</style><input id=i type=date min=999999999-01-01 max=292277026-12-31><script>
        \\const out = [];
        \\for (const [t, s] of [['date', '-01-01'], ['month', '-01'], ['week', '-W01'], ['datetime-local', '-01-01T00:00']]) for (const y of ['275760', '275761', '999999999', '292277026']) { i.type = t; i.min = i.max = y + s; i.value = y + s; out.push(i.value ? 1 : 0, i.valueAsNumber > 0 ? 1 : 0); i.checkValidity(); getComputedStyle(i).color }
        \\console.log(out.join(''))</script>
    , "11000000110000001100000011000000|");
}

/// Load a page whose script asks for very much at once. It has to end by the limit on time.
fn expectEnd(html: []const u8, script: []const u8) !void {
    const page = try std.mem.concat(testing.allocator, u8, &.{ "<!doctype html><body>", html, "<script>", script, "</script>" });
    defer testing.allocator.free(page);
    const from = std.Io.Clock.awake.now(testing.io);
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = page, .source = .this_computer, .task_ms = 1000 });
    defer l.close();
    const ms = from.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
    errdefer std.debug.print("{s}\n{d} ms: {s}\n", .{ script, ms, l.log.items });
    try testing.expect(l.engine.ended == .time);
    try testing.expect(ms < 8000);
}

test "work in one call is counted like the script's own" {
    try expectEnd("<p id=p>", "p.setAttribute('style', Array.from({ length: 6e4 }, (_, i) => '--a' + i + ':1').join(';')); for (;;) p.style.length");
    const many = "const s = document.body.appendChild(document.createElement('select')); s.multiple = false; s.name = 'n'; s.append(...Array.from({ length: 2e4 }, () => document.createElement('option')));";
    try expectEnd("<form id=f>", many ++ "f.append(s); for (;;) new FormData(f)");
    try expectEnd("", many ++ "for (;;) { s.append(''); s.selectedOptions.length }");
    try expectEnd("", many ++ "for (;;) s.selectedIndex");
    try expectEnd("<style>form:valid { color: red }</style>", "const d = document.createElement('div'); d.innerHTML = '<form></form><input>'.repeat(4e3); document.body.append(d); for (;;) { d.id += 1; document.querySelectorAll('form:invalid').length }");
    try expectEnd("", "let e = document.body; for (let i = 0; i < 2e4; i++) e = e.appendChild(document.createElement('i')); for (;;) { e.isConnected; e.isConnected }");
    try expectEnd("", "const x = new XMLHttpRequest, t = 'a/b' + Array.from({ length: 6e4 }, (_, i) => ';p' + i + '=1').join(''); for (;;) x.overrideMimeType(t)");
}

test "patterns of fields are tried with limits when the page is drawn" {
    const deep: [20_000]u8 = @splat('(');
    const page = "<!doctype html><style>input:invalid { color: red }</style><input id=i value=x pattern=\"" ++ deep ++ "\"><input value=" ++ "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!" ++ " pattern=\"(a|a|aa)+\">";
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = page, .source = .this_computer, .task_ms = 500 });
    defer l.close();
    // Drawn on another stack than the one the page was read on.
    const from = std.Io.Clock.awake.now(testing.io);
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, struct {
        fn f(x: *Live) void {
            _ = x.engine.view.fresh() catch {};
        }
    }.f, .{l});
    t.join();
    try testing.expect(from.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() < 8000);
}

/// The page `make` builds, whose `go()` is `script`.
fn made(html: []const u8, make: []const u8, script: []const u8) !*Live {
    const page = try std.mem.concat(testing.allocator, u8, &.{ "<!doctype html><body>", html, "<script>", chain, make, "; console.log('made')</script><script>function go() { ", script, " }</script>" });
    defer testing.allocator.free(page);
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = page, .source = .this_computer, .task_ms = 60_000 });
    errdefer l.close();
    try testing.expectEqualStrings("made|", try l.plain());
    l.engine.total_limit = null;
    return l;
}

/// `chain(n, name)` is the first and the last of `n` elements, each in the one before. Halves are
/// joined, as adding one at a time looks at all that are there.
const chain = "function chain(n, name) { if (n < 2) { const e = document.createElement(name); return [e, e] } const a = chain(n >> 1, name), b = chain(n - (n >> 1), name); a[1].append(b[0]); return [a[0], b[1]] } ";

fn callGo(l: *Live) anyerror!void {
    l.engine.task({}, struct {
        fn f(_: void, w: *@import("world.zig").World) bind.Error!void {
            _ = try w.runSource("go()", "", 1, "");
        }
    }.f);
}

/// End `script`, which is one call for very much, by the limit on time.
fn expectStopped(html: []const u8, make: []const u8, script: []const u8) !void {
    return expectStoppedBy(html, make, script, callGo);
}

fn expectStoppedBy(html: []const u8, make: []const u8, script: []const u8, act: *const fn (*Live) anyerror!void) !void {
    const l = try made(html, make, script);
    defer l.close();
    l.engine.task_ms = 300;
    l.engine.world.longest = 0;
    l.engine.world.paid = l.engine.world.steps;
    const before = l.engine.world.steps;
    const from = std.Io.Clock.awake.now(testing.io);
    try act(l);
    const ms = from.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
    const longest = @max(l.engine.world.longest, l.engine.world.steps - l.engine.world.paid);
    errdefer std.debug.print("{s}\n{d} ms, {d} steps at one time\n", .{ script, ms, longest });
    // A fast machine may be done in time, but not without the work.
    try testing.expect(l.engine.ended == .time or ms <= 300 and l.engine.world.steps - before > 100_000);
    try testing.expect(ms < 3000);
    // One walk may be charged when it is over, a walk from each of many may not.
    try testing.expect(longest < 1_000_000);
}

/// `act` goes past at least so many nodes, and they are counted.
fn expectWalked(html: []const u8, make: []const u8, script: []const u8, act: *const fn (*Live) anyerror!void, least: u64) !void {
    const l = try made(html, make, script);
    defer l.close();
    const before = l.engine.world.steps;
    try act(l);
    const n = l.engine.world.steps - before;
    errdefer std.debug.print("{s}\n{d} steps\n", .{ script, n });
    try testing.expect(l.engine.ended == null);
    try testing.expect(n >= least);
}

fn mouseAt(l: *Live, id: []const u8) ![2]f32 {
    const r = try l.rectOf(id);
    return .{ r.x + r.w / 2 - l.engine.world.scroll[0], r.y + r.h / 2 - l.engine.world.scroll[1] };
}

test "walks from each of many to what is far above them end by the limit on time" {
    const deep = "let e = document.createElement('select'), list = e; for (let i = 0; i < 4e3; i++) e = e.appendChild(document.createElement('div')); const f = document.createDocumentFragment(); for (let i = 0; i < 1e5; i++) f.append(document.createElement('option')); e.append(f)";
    for ([_][]const u8{ "list.selectedIndex", "list.length", "list.options[9e4]", "list.item(9e4)", "list.namedItem('x')", "list.value = 'x'", "list.selectedIndex = 9e4", "list.value" }) |x| try expectStopped("", deep, x);
    try expectStopped("", "let e = document.body.appendChild(document.createElement('form')); for (let i = 0; i < 4e3; i++) e = e.appendChild(document.createElement('div')); const f = document.createDocumentFragment(); for (let i = 0; i < 1e5; i++) f.append(document.createElement('input')); e.append(f)", "document.querySelector('form:invalid')");
}

test "a click in many controls that a fieldset turns off ends by the limit on time" {
    const off = "const all = chain(2e5, 'select'), set = document.createElement('fieldset'); set.disabled = true; set.append(all[0]);";
    try expectStopped("<input id=x><label id=l for=x></label>", off ++ "const s = document.createElement('span'); all[1].append(s); l.append(set)", "s.click()");
    try expectStopped("", off ++ "document.body.append(set)", "document.querySelectorAll('select:disabled')");
    try expectStoppedBy("", off ++ "document.body.append(set)", "", struct {
        fn f(l: *Live) anyerror!void {
            _ = try l.engine.view.fresh();
            l.engine.world.paid = l.engine.world.steps;
            l.engine.world.longest = 0;
            _ = l.engine.give(.{ .key_down = .{ .key = "Tab", .code = "Tab" } });
        }
    }.f);
    try expectStoppedBy("<div id=s style='height: 20px'>x</div>", off ++ "s.onmousedown = () => all[1].append(s)", "", struct {
        fn f(l: *Live) anyerror!void {
            const at = try mouseAt(l, "s");
            _ = l.engine.give(.{ .press = .{ .x = at[0], .y = at[1] } });
        }
    }.f);
}

test "a form whose controls are far below the top of their tree ends by the limit on time" {
    // The parser gave them to the form, which does not hold them; they stay its own when all move.
    const inputs: [20_000][7]u8 = @splat("<input>".*);
    const page = try std.mem.concat(testing.allocator, u8, &.{ "<div id=g><table><form id=f><tr><td>", @as(*const [140_000]u8, @ptrCast(&inputs)), "</table></div>" });
    defer testing.allocator.free(page);
    try expectStopped(page, "const all = chain(1e3, 'div'), form = f; all[1].append(g); if (form.elements.length !== 2e4 || form.firstChild) console.log('not its own')", "form.checkValidity()");
}

test "nodes that go or come deep in a tree are charged for one by one" {
    const deep = "const all = chain(1e3, 'div'), many = (name, n, set) => { const f = document.createDocumentFragment(); for (let i = 0; i < n; i++) f.append(set(document.createElement(name))); return f };";
    try expectStopped("", deep ++ "const s = document.createElement('select'); s.append(all[0]); const f = many('option', 2e4, (x) => (x.defaultSelected = true, x))", "all[1].append(f)");
    try expectStopped("", deep ++ "const s = document.createElement('select'); s.append(document.createElement('option')); s.selectedIndex = -1; all[1].append(many('b', 2e4, (x) => x))", "all[1].textContent = ''");
    try expectStopped("", deep ++ "document.body.append(all[0]); all[1].append(many('style', 2e4, (x) => x))", "document.styleSheets");
    try expectStopped("", deep ++ "document.body.append(all[0]); const f = many('script', 2e4, (x) => (x.type = 'x', x.text = '1', x))", "all[1].append(f)");
    // Radio buttons that name a form are asked for when another element of that name comes or goes.
    try expectStopped("", deep ++ "const low = chain(2e4, 'div'); document.body.append(low[0]); low[1].append(many('input', 1e3, (x) => (x.type = 'radio', x.setAttribute('form', 'x'), x.checked = true, x)));  const b = document.body.appendChild(document.createElement('b'))", "b.remove()");
}

test "what goes costs by its own size, however many controls the parser gave to a form" {
    const inputs: [20_000][7]u8 = @splat("<input>".*);
    const page = try std.mem.concat(testing.allocator, u8, &.{ "<div id=g><table><form id=f><tr><td>", @as(*const [140_000]u8, @ptrCast(&inputs)), "</table></div>" });
    defer testing.allocator.free(page);
    const l = try made(page, "const form = f, all = chain(1e3, 'div'); all[1].append(g); const b = document.createElement('b'); all[0].append(b); if (form.elements.length !== 2e4) console.log('lost')", "b.remove()");
    defer l.close();
    const before = l.engine.world.steps;
    try callGo(l);
    try testing.expect(l.engine.ended == null);
    try testing.expect(l.engine.world.steps - before < 10_000);
}

test "controls the parser gave to a form stay its own while they move together" {
    try expect(
        \\<body><div id=x></div><div id=g><table><form id=f><tr id=r><td id=c><input id=i><input id=j></td></tr></form></table></div><script>
        \\const { x: to, f: form, g: all, i: one, j: two, r: row } = Object.fromEntries(['x', 'f', 'g', 'i', 'j', 'r'].map((n) => [n, document.getElementById(n)]));
        \\const say = () => console.log(one.form === form, two.form === form, form.elements.length);
        \\say(); to.append(all); say(); all.remove(); say(); to.append(all); one.remove(); say(); all.append(one); say(); row.remove(); say(); all.append(row); say()</script>
        \\<table><form id=k><tr><td><input id=m></td></tr></table><script>const kept = document.getElementById('m'), own = document.getElementById('k'); console.log(kept.form === own); own.remove(); console.log(kept.form)</script>
    , "true true 2|true true 2|true true 2|false true 1|false true 1|false false 0|false false 0|true|null|");
}

test "walks over siblings and ancestors are counted" {
    try expectWalked("", "for (let i = 0; i < 5e3; i++) document.insertBefore(document.createComment(''), document.documentElement)", "document.body", callGo, 5000);
    try expectWalked("<details id=d></details>", "for (let i = 0; i < 5e3; i++) d.append(document.createComment('')); const s = d.appendChild(document.createElement('summary'))", "s.click()", callGo, 5000);
    try expectWalked("<input id=x><label id=l for=x></label>", "const c = chain(5e3, 'div'); l.append(c[0])", "c[1].click()", callGo, 5000);
    // Two places deep in the page with nothing in common: each step up from one looks for the other.
    const two = "const a = chain(400, 'div'), b = chain(400, 'div'); a[1].id = 'a'; b[1].id = 'b'; for (const e of [a[1], b[1]]) e.style.height = '20px'; document.body.append(a[0], b[0])";
    try expectWalked("", two, "", struct {
        fn f(l: *Live) anyerror!void {
            for ([_][]const u8{ "a", "b" }) |id| {
                const at = try mouseAt(l, id);
                _ = l.engine.give(.{ .move = .{ .x = at[0], .y = at[1] } });
            }
        }
    }.f, 4 * 400 * 400);
    const l = try made("", two, "");
    defer l.close();
    const a = try mouseAt(l, "a");
    const b = try mouseAt(l, "b");
    _ = l.engine.give(.{ .press = .{ .x = a[0], .y = a[1] } });
    _ = l.engine.give(.{ .move = .{ .x = b[0], .y = b[1] } });
    const before = l.engine.world.steps;
    _ = l.engine.give(.{ .release = .{ .x = b[0], .y = b[1] } });
    try testing.expect(l.engine.ended == null);
    try testing.expect(l.engine.world.steps - before >= 400 * 400);
}

test "states that style rules ask for outside of a script have limits of their own" {
    const deep: [200_000]u8 = @splat('(');
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = "<!doctype html><input id=i value=x pattern=\"" ++ deep ++ "\"><script>1</script>", .source = .this_computer });
    defer l.close();
    const t = try std.Thread.spawn(.{ .stack_size = 16 << 20 }, struct {
        fn f(x: *Live) void {
            const rt = x.engine.world.rt;
            // The stack of the thread before this one was somewhere else.
            rt.native_limit = 0;
            const d = &x.engine.page.doc;
            const d_id = for (d.nodes.items, 0..) |*n, i| {
                if (n.kind == .element and n.tag == .input) break i;
            } else unreachable;
            _ = d.asks.?.f(d.asks.?.ctx, @intCast(d_id), .invalid);
        }
    }.f, .{l});
    t.join();
    try testing.expectEqual(@as(u32, 0), l.engine.world.rt.entry_depth);
}

test "walks that charge in the middle of a style rule are counted once" {
    try expect(
        \\<style>input:invalid { color: red }</style><body><div><div><input type=radio name=a required id=r></div></div><script>
        \\for (let i = 0; i < 9; i++) { document.body.isConnected; console.log(r.matches('input:invalid'), document.querySelectorAll('div input:invalid').length) }</script>
    , "true 1|true 1|true 1|true 1|true 1|true 1|true 1|true 1|true 1|");
}

test "the document of a node taken out of a template that has moved" {
    try expect(
        \\<body><script>
        \\let one = document.implementation.createHTMLDocument(''); let t = one.createElement('template'); t.innerHTML = '<i><b></b></i><u></u>'; const x = t.content.firstChild, y = t.content.lastChild;
        \\document.adoptNode(t); one = null; gc(); x.remove(); gc(); const z = Array.from({ length: 9 }, () => document.createElement('p')); gc();
        \\console.log(x.ownerDocument.nodeType, x.ownerDocument === t.content.ownerDocument); y.replaceWith('a'); gc(); console.log(y.ownerDocument === t.content.ownerDocument);
        \\const s = t.content.lastChild; const u = s.splitText(1); gc(); console.log(u.ownerDocument === t.content.ownerDocument)</script>
    , "9 true|true|true|");
}

test "nodes replaced and split in a template whose document has no other for templates yet" {
    try expect(
        \\<body><script>
        \\// Asking for the content makes that other document, so it is asked for before the template moves.
        \\function made(html) { const t = document.implementation.createHTMLDocument('').createElement('template'); t.innerHTML = html; const c = t.content; document.implementation.createHTMLDocument('').adoptNode(t); return [t, c, c.firstChild] }
        \\let [t, c, x] = made('one'); const u = x.splitText(1); gc(); console.log(x.data, u.data, u.ownerDocument === t.content.ownerDocument);
        \\[t, c, x] = made('<u></u>'); const p = document.createElement('p'); c.replaceChild(p, x); gc(); console.log(x.parentNode, x.ownerDocument === t.content.ownerDocument, t.innerHTML);
        \\[t, c, x] = made('<u></u>'); x.outerHTML = '<b></b>'; gc(); console.log(x.parentNode, x.ownerDocument === t.content.ownerDocument, t.innerHTML); document.createElement('p')</script>
    , "o ne true|null true <p></p>|null true <b></b>|");
}

test "reactions run when an assignment by name throws" {
    const custom = @import("custom.zig");
    const h = try Hostile.open("<body><x-a id=a></x-a><script>customElements.define('x-a', class extends HTMLElement { static observedAttributes = ['title']; attributeChangedCallback() { console.log('told') } })</script>", false);
    try h.live.finish();
    const X = struct {
        fn none(_: *js.Runtime, _: *js.Object, _: js.Key) bind.Error!?js.Prop {
            return null;
        }
        fn keys(_: *js.Runtime, _: *js.Object, _: *std.ArrayList(js.Key)) bind.Error!void {}
        fn set(rt: *js.Runtime, _: *js.Object, _: js.Key, _: js.Value) bind.Error!?bool {
            const w = bind.ofRuntime(rt);
            const id = for (w.doc.nodes.items, 0..) |*n, i| {
                if (n.kind == .element and std.mem.eql(u8, n.data, "x-a")) break i;
            } else unreachable;
            try @import("element.zig").setAttr(w, @intCast(id), .none, "title", "x");
            return rt.throwType("no", .{});
        }
    };
    const rt = h.live.engine.world.rt;
    rt.enter();
    const e = comptime custom.reactingExotic(.{ .get_own = X.none, .set = X.set, .keys = X.keys });
    const got = e.set.?(rt, rt.realm.global, .{ .index = 0 }, .undefined);
    _ = rt.catchValue() catch {};
    rt.leave();
    const s = try testing.allocator.dupe(u8, try h.live.plain());
    defer testing.allocator.free(s);
    try h.close();
    try testing.expectError(error.Throw, got);
    try testing.expectEqualStrings("told|", s);
}

test "shadow trees made while one is taken over, and slots whose nodes go" {
    try expect(
        \\<body><div id=h><template shadowrootmode=open><x-a></x-a><i></i></template></div><script>
        \\customElements.define('x-a', class extends HTMLElement { disconnectedCallback() { for (let i = 0; i < 40; i++) document.createElement('div').attachShadow({ mode: 'open' }); gc() } });
        \\const was = h.shadowRoot, s = h.attachShadow({ mode: 'open' }); gc(); console.log(s === was, s === h.shadowRoot, s.childNodes.length, s.host === h);
        \\const m = document.createElement('div'), r = m.attachShadow({ mode: 'open', slotAssignment: 'manual' }); r.innerHTML = '<slot></slot><slot></slot>'; const [a, b] = r.children;
        \\let x = document.createElement('b'); m.append(x); a.assign(x, x); b.assign(x); console.log(a.assignedNodes().length, b.assignedNodes()[0] === x);
        \\x.remove(); x = null; gc(); m.append(document.createElement('u')); console.log(b.assignedNodes().length); b.assign(); b.remove(); gc(); a.assign(m.firstChild); console.log(a.assignedNodes().length)</script>
    , "true true 0 true|0 true|0|1|");
}

test "slots and trees in great number end by the limit on time" {
    const many = "const h = document.body.appendChild(document.createElement('div')), s = h.attachShadow({ mode: 'open' }), f = document.createDocumentFragment(); for (let i = 0; i < 3e4; i++) f.append(document.createElement('b'), document.createElement('slot')); s.append(f); const l = document.createDocumentFragment(); for (let i = 0; i < 3e4; i++) { const e = document.createElement('i'); e.slot = 'none'; l.append(e) }";
    try expectStopped("", many, "h.append(l)");
    try expectStopped("", many, "h.append('x'); s.append(...Array.from(s.querySelectorAll('slot'), (x, i) => (x.name = 'n' + i, x)))");
}

test "states are strings, and only their own methods change them" {
    try expect(
        \\<style>x-a:state(b) { color: red }</style><x-a id=e></x-a><script>
        \\let i; customElements.define('x-a', class extends HTMLElement { constructor() { super(); i = this.attachInternals() } });
        \\let once = true; const key = () => ({ toString() { if (once) { once = false; i.states.clear(); for (let n = 0; n < 2e3; n++) document.createElement('b'); document.body.offsetWidth } return 'a' } });
        \\for (let k = 0; k < 9; k++) try { Set.prototype.add.call(i.states, key()) } catch (e) { if (!k) console.log(e.name) }
        \\document.body.offsetWidth; document.querySelector(':state(b)'); console.log(once, i.states.size);
        \\for (const m of ['delete', 'clear']) try { i.states.add('b'); Set.prototype[m].call(i.states, 'b'); console.log(m) } catch (e) { console.log(e.name, getComputedStyle(e_()).color) }
        \\function e_() { return document.querySelector('x-a') }
        \\const own = new Set; try { i.states.add.call(own, 'x') } catch (e) { console.log(e.name, own.size) }
        \\i.states.add('\u00e9t'); console.log([...i.states].join(), i.states.has('b'), e_().matches(':state(\u00e9t)'), e_().matches(':state(t)'), i.states.delete('b'), e_().matches(':state(b)'))</script>
    , "TypeError|true 0|TypeError rgb(255, 0, 0)|TypeError rgb(255, 0, 0)|TypeError 0|b,\u{e9}t true true false true false|");
}

test "sheets and parts of shadow trees in great number are counted" {
    const trees = "const trees = []; { const f = document.createDocumentFragment(); for (let i = 0; i < 2e4; i++) { const h = document.createElement('div'); f.append(h); trees.push(h.attachShadow({ mode: 'open' })); trees[i].adoptedStyleSheets } document.body.append(f) } document.body.offsetWidth;";
    try expectWalked("", trees, "for (let i = 0; i < 50; i++) document.body.offsetWidth", callGo, 50 * 2e4);
    try expectWalked("<div id=h></div>", "h.attachShadow({ mode: 'open' }).innerHTML = '<style>' + '::part(a b){top:0}'.repeat(10) + '</style>' + '<i part=a></i>'.repeat(10)", "document.body.offsetWidth", callGo, 100);
}

/// `script` takes no longer than what is there once would.
fn expectQuick(html: []const u8, make: []const u8, script: []const u8) !void {
    const l = try made(html, make, script);
    defer l.close();
    const from = std.Io.Clock.awake.now(testing.io);
    try callGo(l);
    const ms = from.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds();
    errdefer std.debug.print("{s}\n{d} ms\n", .{ script, ms });
    try testing.expect(l.engine.ended == null);
    try testing.expect(ms < 3_000);
}

test "a part is looked for by its name" {
    try expectQuick("<div id=h></div>", "const n = document.createElement('style'); n.textContent = '::part(a){top:0}'.repeat(2e5); document.head.append(n); h.attachShadow({ mode: 'open' }).innerHTML = '<i part=b></i>'.repeat(2e4)", "document.body.offsetWidth");
}

const most_read = @import("../page.zig").limits.max_css + @import("../page.zig").limits.max_scoped_css;

fn expectRead(html: []const u8, make: []const u8, script: []const u8, most: usize) !void {
    const l = try made(html, make, script);
    defer l.close();
    try callGo(l);
    try testing.expect(l.engine.ended == null);
    const n = l.engine.page.css_read;
    errdefer std.debug.print("{s}\n{d} bytes read\n", .{ script, n });
    try testing.expect(n > 0 and n <= most);
}

test "a sheet that a tree names many times is read once" {
    try expectRead("", "const s = new CSSStyleSheet(); s.replaceSync('p{color:red}'.repeat(2e4)); const trees = []; for (let i = 0; i < 300; i++) trees.push(document.body.appendChild(document.createElement('div')).attachShadow({ mode: 'open' }))", "trees.forEach((t) => { t.adoptedStyleSheets = Array(256).fill(s) }); document.body.offsetWidth", 2 * 13 * 2e4);
    // Each with one of its own beside it.
    try expectRead("", "const s = new CSSStyleSheet(); s.replaceSync('p{color:red}'.repeat(2e4)); const trees = []; for (let i = 0; i < 400; i++) trees.push(document.body.appendChild(document.createElement('div')).attachShadow({ mode: 'open' }))", "trees.forEach((t, i) => { const own = new CSSStyleSheet(); own.replaceSync('b{top:' + i + 'px}'); t.adoptedStyleSheets = [s, own] }); document.body.offsetWidth", most_read);
}

test "a sheet that sheets of many trees import counts for each list of sheets" {
    const rule = "p{color:red}";
    const big = try testing.allocator.alloc(u8, 20_000 * rule.len);
    defer testing.allocator.free(big);
    for (big, 0..) |*c, i| c.* = rule[i % rule.len];
    const page = "<!doctype html><body><script>for (let i = 0; i < 256; i++) document.body.appendChild(document.createElement('div')).attachShadow({ mode: 'open' }).innerHTML = '<style>@import \"big.css\";</style>' + Array.from({ length: 8 }, (_, k) => i >> k & 1 ? `<style>b{top:${k}px}</style>` : '').join('') + '<p>x</p>'; const first = document.querySelector('div').shadowRoot.querySelector('p')</script>";
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = page, .source = .this_computer, .task_ms = 60_000 });
    defer l.close();
    l.files = &.{.{ "/big.css", big, "text/css" }};
    try l.finish();
    l.engine.world.version += 1;
    try testing.expect((try l.engine.view.fresh()).css_read <= most_read);
    // The first tree has it.
    l.engine.task({}, struct {
        fn f(_: void, w: *@import("world.zig").World) bind.Error!void {
            _ = try w.runSource("console.log(getComputedStyle(first).color)", "", 1, "");
        }
    }.f);
    try testing.expectEqualStrings("rgb(255, 0, 0)|", try l.plain());
}

test "shadow trees to write are looked up in what is given" {
    try expectQuick("", "const r = document.createElement('div').attachShadow({ mode: 'open' }), l = Array(2e5).fill(r); for (let i = 0; i < 2e4; i++) document.body.appendChild(document.createElement('div')).attachShadow({ mode: 'open' })", "document.body.getHTML({ shadowRoots: l })");
}

test "a state is looked for by its name" {
    try expectQuick("<style id=s></style>", "let i; customElements.define('x-a', class extends HTMLElement { constructor() { super(); i = this.attachInternals() } }); document.body.append(document.createElement('x-a')); for (let k = 0; k < 1e5; k++) i.states.add('s' + k); s.textContent = Array.from({ length: 2e3 }, (_, k) => `x-a:state(n${k}) { top: 0 }`).join('') + 'x-a:state(s99999) { color: rgb(1, 2, 3) }'", "const c = getComputedStyle(document.querySelector('x-a')).color; if (c !== 'rgb(1, 2, 3)') for (;;);");
}

test "a search that ends in the middle of slots leaves nothing behind" {
    const h = try Hostile.open(
        \\<body><script>
        \\const r = document.body.appendChild(document.createElement('div')).attachShadow({ mode: 'open' }); r.innerHTML = '<slot></slot>'; r.host.append('x');
        \\let deep = document.createElement('i'); const low = deep; for (let i = 0; i < 2e4; i++) { const e = document.createElement('i'); e.append(deep); deep = e } deep = low;
        \\console.log('made')</script><script>for (;;) deep.querySelector('u:has-slotted')</script>
    , false);
    h.live.engine.task_ms = 300;
    try h.live.finish();
    const ended = h.live.engine.ended;
    try h.close();
    try testing.expect(ended == .time);
}

/// Every node that is there is linked the same way from all sides, and nothing is under itself.
fn checkTree(d: *const dom.Document) !void {
    for (d.nodes.items, 0..) |*n, i| {
        if (n.kind == .free) continue;
        const id: dom.NodeId = @intCast(i);
        var last: dom.NodeId = dom.none;
        var c = n.first;
        var count: usize = 0;
        while (c != dom.none) : (c = d.get(c).next) {
            try testing.expect(d.get(c).kind != .free);
            try testing.expectEqual(id, d.get(c).parent);
            try testing.expectEqual(last, d.get(c).prev);
            last = c;
            count += 1;
            try testing.expect(count <= d.nodes.items.len);
        }
        try testing.expectEqual(last, n.last);
        var up = id;
        count = 0;
        while (up != dom.none) : (up = d.get(up).parent) {
            count += 1;
            try testing.expect(count <= d.nodes.items.len);
        }
    }
}

fn randomPage(seed: u64, stress: bool) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    const pieces = [_][]const u8{
        "<b class=a>one",          "<i id=b title=t>",     "<p>two",         "</b>",  "</i>",    "</a>",      "<a href=q>",       "<div>",      "</div>", "<table>", "<tr><td>", "text", "</table>",
        "<x-a id=a title=t>",      "<x-b class=c>",        "</x-a>",         "</x-b>", "<form id=a>", "</form>", "<input name=b required>", "<select>", "<option>1<option selected>2", "</select>",
        "<html lang=en class=h>",  "<body title=u class=d onload=inside()>", "<template><x-a>", "</template>", "<svg><g id=c>", "</svg>", "<nobr>", "<textarea>q</textarea>", "<style>input:invalid { top: 0 }</style>", "</body>", "<button>",
    };
    for (0..30) |_| {
        for (0..r.uintLessThan(usize, 4)) |_| try html.appendSlice(testing.allocator, pieces[r.uintLessThan(usize, pieces.len)]);
        try html.appendSlice(testing.allocator, "<script>for (let i = 0; i < 4; i++) act()</script>");
    }
    const h = try Hostile.open(html.items, false);
    const e = h.live.engine;
    e.task_ms = 1e9;
    e.total_limit = null;
    const source = try std.fmt.allocPrint(testing.allocator, "const seed = {d};\n{s}", .{ @as(u32, @truncate(seed *% 2654435761)), @embedFile("hostile_tests.js") });
    defer testing.allocator.free(source);
    h.live.files = &.{.{ "/first.js", source, "text/javascript" }};
    e.world.rt.heap.stress = stress;
    errdefer std.debug.print("seed {d}\n", .{seed});
    try h.live.finish();
    for (0..5) |_| {
        h.live.clock += 20;
        h.live.run();
        e.frame();
        _ = try e.view.fresh();
    }
    // It did not stop at the first line.
    errdefer std.debug.print("{s}\n", .{h.live.log.items[0..@min(h.live.log.items.len, 2000)]});
    try testing.expect(std.mem.find(u8, h.live.log.items, "SyntaxError") == null and std.mem.find(u8, h.live.log.items, "act is not defined") == null);
    try checkTree(&e.page.doc);
    try h.close();
}

test "random calls from inside of everything that calls a script" {
    for (0..options.rounds / 5) |i| {
        if (options.trace) std.debug.print("seed {d}\n", .{options.seed +% i});
        try randomPage(options.seed +% i, i % 4 == 3);
    }
}

test "animations of no length that never end leave time for the page" {
    const l = try Live.load(testing.allocator, .{ .url = "http://localhost/", .source = .this_computer, .bytes =
        \\<!doctype html><style>@keyframes k{to{left:0}} p { animation: k infinite } #a { animation-duration: 1e-9ms } #b { animation-duration: 1e-300ms } #c { animation: k 1e-9ms 1e12, k 0s infinite } #d { animation-duration: 5ms }</style><p id=a><p id=b><p id=c><p id=d>
        \\<script>const seen = {}; for (const t of ['start', 'iteration', 'end']) document.addEventListener('animation' + t, e => { const k = e.target.id + ' ' + t; seen[k] = (seen[k] || 0) + 1 }); document.body.offsetWidth</script>
    });
    defer l.close();
    for (0..1500) |ms| {
        l.clock = @floatFromInt(ms);
        var n: usize = 0;
        while (l.engine.turn()) n += 1;
        try testing.expect(n < 20);
        // What is still to come lies ahead.
        if (l.engine.wait()) |x| try testing.expect(x > 0);
    }
    l.engine.task({}, struct {
        fn f(_: void, w: *@import("world.zig").World) bind.Error!void {
            _ = try w.runSource("const n = seen; console.log(n['a start'], n['a iteration'] > 50 && n['a iteration'] < 100, n['b start'], n['b iteration'] < 100, n['c start'], n['c end'], n['d iteration'] > 50 && n['d iteration'] < 100)", "", 1, "");
        }
    }.f);
    try testing.expectEqualStrings("1 true 1 true 2 2 true|", try l.plain());
}

test "long lists of animations, and many that come and go, end by the limit on time" {
    const all = "<style>@keyframes a{to{left:0}} .t { transition: all 1s, color 1s 1s }</style>";
    // One list of a megabyte, for many elements.
    try expectEnd(all, "const s = document.createElement('style'); s.textContent = 'p { animation: ' + 'a 1s,'.repeat(2e5) + 'a; transition: ' + 'color 1s,'.repeat(1e5) + 'all 1s }'; document.head.append(s); document.body.insertAdjacentHTML('beforeend', '<p>'.repeat(3e3)); for (let i = 0; ; i++) { document.body.style.color = i % 2 ? 'red' : 'blue'; document.body.offsetWidth }");
    // Each element its own.
    try expectEnd(all, "for (let i = 0; i < 300; i++) { const p = document.createElement('p'); p.style.animation = 'a 1s,'.repeat(500 + i) + 'a'; document.body.append(p) } for (let i = 0; ; i++) { document.body.style.color = i % 2 ? 'red' : 'blue'; document.body.offsetWidth }");
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .source = .this_computer, .task_ms = 1000, .bytes = "<!doctype html><body>" ++ all ++
        "<script>document.body.innerHTML += '<p class=t>x'.repeat(5e3); document.body.offsetWidth; for (let i = 0; ; i++) { document.body.style = i % 2 ? 'color: red; opacity: 1' : 'color: blue; opacity: .5'; document.body.offsetWidth }</script>" });
    defer l.close();
    try testing.expect(l.engine.ended == .time);
    const m = &l.engine.world.motion;
    try testing.expect(m.count > 0 and m.untold.items.len <= 2 * @import("policy.zig").limits.timers);
}
