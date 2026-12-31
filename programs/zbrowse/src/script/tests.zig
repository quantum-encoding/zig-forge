//! Scripts against pages, without a window, a network or files.

const std = @import("std");
const dom = @import("../html/dom.zig");
const parser = @import("../html/parser.zig");
const bind = @import("bind.zig");
const events = @import("events.zig");
const host = @import("host.zig");
const interfaces = @import("interfaces.zig");
const World = @import("world.zig").World;
const js = bind.js;
const testing = std.testing;
const zr = @import("zraster");
const NodeId = dom.NodeId;

const Page = struct {
    arena: std.heap.ArenaAllocator,
    prng: std.Random.DefaultPrng = .init(1),
    time: f64 = 0,
    doc: dom.Document,
    world: World,
    errors: usize = 0,
    log: std.ArrayList(u8) = .empty,

    fn open(html: []const u8, stress: bool) !*Page {
        const p = try testing.allocator.create(Page);
        errdefer testing.allocator.destroy(p);
        p.* = .{ .arena = .init(testing.allocator), .doc = undefined, .world = undefined };
        errdefer p.arena.deinit();
        p.doc = try parser.parse(p.arena.allocator(), testing.allocator, html, .{ .scripting = true });
        try p.world.init(testing.allocator, &p.doc, .{ .ctx = p, .now = now, .spent = now, .random = random, .post = post });
        errdefer p.world.deinit();
        p.world.on_error = onError;
        const rt = p.world.rt;
        rt.enter();
        defer rt.leave();
        try interfaces.install(&p.world);
        rt.heap.stress = stress;
        // Stands in for `document` until there is one: `node('id')`, `cut(node)`, `put(node, node)`.
        try bind.putMethod(rt, rt.realm.global, .{ .name = "node", .f = node });
        try bind.putMethod(rt, rt.realm.global, .{ .name = "cut", .f = cut });
        try bind.putMethod(rt, rt.realm.global, .{ .name = "put", .f = put });
        try bind.putMethod(rt, rt.realm.global, .{ .name = "gc", .f = gc });
        return p;
    }

    fn close(p: *Page) void {
        p.log.deinit(testing.allocator);
        p.world.deinit();
        p.arena.deinit();
        testing.allocator.destroy(p);
    }

    fn of(ctx: *anyopaque) *Page {
        return @ptrCast(@alignCast(ctx));
    }
    fn now(ctx: *anyopaque) f64 {
        return of(ctx).time;
    }
    fn random(ctx: *anyopaque, out: []u8) void {
        of(ctx).prng.random().bytes(out);
    }
    fn post(ctx: *anyopaque, m: host.Message) error{OutOfMemory}!void {
        if (m != .log) return;
        const l = &of(ctx).log;
        try l.print(testing.allocator, "{s}{d}:{s}\n", .{ @tagName(m.log.level)[0..1], m.log.line, m.log.text });
    }

    fn expectLog(p: *Page, want: []const u8) !void {
        defer p.log.clearRetainingCapacity();
        try testing.expectEqualStrings(want, p.log.items);
    }
    fn onError(w: *World, v: js.Value) bind.Error!void {
        const p: *Page = @fieldParentPtr("world", w);
        p.errors += 1;
        const s = try bind.text(w.rt, v);
        defer s.deinit();
        if (!std.mem.startsWith(u8, s.s, "Error: expected")) std.debug.print("uncaught: {s}\n", .{s.s});
    }

    fn node(rt: *js.Runtime, c: *const js.Call) bind.Error!js.Value {
        const w = bind.ofRuntime(rt);
        const t = try bind.text(rt, c.arg(0));
        defer t.deinit();
        for (w.doc.nodes.items, 0..) |*n, i| {
            if (n.kind != .element) continue;
            const id = w.doc.attr(@intCast(i), "id") orelse continue;
            if (std.mem.eql(u8, id, t.s)) return w.value(@intCast(i));
        }
        return .null;
    }
    fn idOf(v: js.Value) NodeId {
        return bind.cast(@import("world.zig").Wrap, v).?.id;
    }
    fn cut(rt: *js.Runtime, c: *const js.Call) bind.Error!js.Value {
        bind.ofRuntime(rt).doc.detach(idOf(c.arg(0)));
        return .undefined;
    }
    fn put(rt: *js.Runtime, c: *const js.Call) bind.Error!js.Value {
        const d = bind.ofRuntime(rt).doc;
        d.detach(idOf(c.arg(1)));
        d.append(idOf(c.arg(0)), idOf(c.arg(1)));
        return .undefined;
    }
    fn gc(rt: *js.Runtime, _: *const js.Call) bind.Error!js.Value {
        rt.heap.collect();
        return .undefined;
    }

    fn run(p: *Page, src: []const u8, want: []const u8) !void {
        const rt = p.world.rt;
        rt.enter();
        defer rt.leave();
        const v = js.evalScript(rt, src) catch |e| {
            if (e != error.Throw) return e;
            const s = try bind.text(rt, try rt.catchValue());
            defer s.deinit();
            std.debug.print("{s}\nthrew {s}\n", .{ src, s.s });
            return error.ScriptThrew;
        };
        try rt.rootValue(v);
        try p.world.checkpoint();
        const s = try bind.text(rt, v);
        defer s.deinit();
        try testing.expectEqualStrings(want, s.s);
    }
};

const small = "<!doctype html><body id=body><div id=a><p id=b><span id=c>x</span></p></div><template id=t><i id=i></i></template>";

test "an element is the same object each time, and keeps what a script puts on it" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        try p.run("node('a').mark = 7; gc(); node('a') === node('a') && node('a').mark", "7");
        try p.run("[node('a') instanceof HTMLDivElement, node('b') instanceof HTMLParagraphElement, node('a') instanceof Node, node('a') instanceof EventTarget, Object.prototype.toString.call(node('c'))].join()", "true,true,true,true,[object HTMLSpanElement]");
        try p.run("try { new HTMLDivElement() } catch (e) { String(e) }", "TypeError: Illegal constructor");
        try p.run("try { EventTarget.prototype.addEventListener.call({}, 'x', null) } catch (e) { String(e) }", "TypeError: Illegal invocation");
    }
}

test "nodes live while something can reach them, and no longer" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        const before = p.doc.alive;
        // One object of the cut tree keeps all of it, its other nodes' objects included.
        try p.run("node('a').tag = 'a'; var c = node('c'); cut(node('a')); gc(); node('a').tag", "a");
        try testing.expectEqual(before, p.doc.alive);
        try p.run("c = null; gc(); node('a')", "null");
        // div, p, span and the text in it
        try testing.expectEqual(before - 4, p.doc.alive);
        // The template's contents live with the template, and it with them.
        try p.run("var i = node('i'); cut(node('t')); gc(); node('t') !== null", "true");
        try p.run("i = null; gc(); [node('t'), node('i')].join()", ",");
        // A node and a script that hold each other are garbage all the same.
        try p.run("(function () { var b = node('body'); cut(b); b.self = b; b.addEventListener('x', function () { return b }) })(); gc(); node('body')", "null");
    }
}

test "events: capture, target, bubble, in the order of the standard" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        try p.run(
            \\var log = [];
            \\for (const n of ['a', 'b', 'c']) for (const capture of [false, true])
            \\  node(n).addEventListener('hit', e => log.push(n + e.eventPhase + (e.currentTarget === node(n))), capture);
            \\globalThis.addEventListener('hit', e => log.push('window' + e.eventPhase), true);
            \\node('c').dispatchEvent(new Event('hit', { bubbles: true })) + ' ' + log.join()
        , "true window1,a1true,b1true,c2true,c2true,b3true,a3true");
        try p.run("log = []; node('c').dispatchEvent(new Event('hit')); log.join()", "window1,a1true,b1true,c2true,c2true");
        try p.run(
            \\log = []; var t = new EventTarget(), f = { handleEvent(e) { log.push(this === f, e.detail) } };
            \\t.addEventListener('x', f, { once: true }); t.addEventListener('x', f);
            \\t.dispatchEvent(new CustomEvent('x', { detail: 5 })); t.dispatchEvent(new CustomEvent('x', { detail: 6 })); log.join()
        , "true,5");
        try p.run(
            \\var stop = new Event('y', { cancelable: true }); t.addEventListener('y', e => e.preventDefault(), { passive: true });
            \\var first = t.dispatchEvent(stop); t.addEventListener('y', e => e.preventDefault()); first + ',' + t.dispatchEvent(stop)
        , "true,false");
        try p.run(
            \\log = []; var ac = new AbortController();
            \\t.addEventListener('z', () => { log.push(1); ac.abort() }, { signal: ac.signal });
            \\t.addEventListener('z', () => log.push(2), { signal: ac.signal }); t.addEventListener('z', () => log.push(3));
            \\t.dispatchEvent(new Event('z')); t.dispatchEvent(new Event('z')); log.join() + ac.signal.reason.name
        , "1,3,3AbortError");
        try testing.expectEqual(@as(usize, 0), p.errors);
        try p.run(
            \\log = []; t.addEventListener('w', () => { throw new Error('expected') }); t.addEventListener('w', () => log.push('next'));
            \\t.dispatchEvent(new Event('w')); log.join()
        , "next");
        try testing.expectEqual(@as(usize, 1), p.errors);
    }
}

test "a page taken apart during its own event" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        // The path was fixed when the event set out, so removed ancestors still hear of it.
        try p.run(
            \\var log = [];
            \\node('c').addEventListener('hit', function (e) { cut(this); cut(node('b')); cut(node('a')); gc(); log.push('c') });
            \\node('b').addEventListener('hit', function (e) { log.push('b'); gc() });
            \\node('a').addEventListener('hit', function (e) { log.push(e.composedPath().length) });
            \\node('c').dispatchEvent(new Event('hit', { bubbles: true })); gc(); [node('a'), node('b'), node('c'), log.join()].join()
        , ",,,c,b,7");
        try p.run(
            \\log = []; var t = new EventTarget();
            \\function second() { log.push(2) }
            \\t.addEventListener('x', () => { log.push(1); t.removeEventListener('x', second); t.addEventListener('x', () => log.push('late')) });
            \\t.addEventListener('x', second); t.dispatchEvent(new Event('x')); log.join()
        , "1");
        try p.run(
            \\var n = 0, deep = new EventTarget(); deep.addEventListener('x', () => { n++; deep.dispatchEvent(new Event('x')) });
            \\deep.dispatchEvent(new Event('x')); n > 10 && n <= 200
        , "true");
        try p.run("var same = new Event('x'), r; t = new EventTarget(); t.addEventListener('x', () => { try { t.dispatchEvent(same) } catch (e) { r = e.name + e.code } }); t.dispatchEvent(same); r", "InvalidStateError11");
    }
}

test "the tree: moving, copying, comparing and refusing" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        try p.run(
            \\var a = node('a'), b = node('b'), c = node('c'), body = node('body');
            \\[a.nodeType, a.nodeName, a.firstChild === b, b.parentNode === a, c.textContent, a.isConnected, a.ownerDocument.nodeName, a.ownerDocument.parentNode].join()
        , "1,DIV,true,true,x,true,#document,");
        try p.run("body.insertBefore(c, a) === c && c.nextSibling === a && b.firstChild === null && a.previousSibling === c", "true");
        try p.run("function name(f) { try { f(); return 'ok' } catch (e) { return e.name } } [name(() => b.appendChild(a)), name(() => a.appendChild(a)), name(() => a.insertBefore(c, body)), name(() => a.removeChild(c)), name(() => a.appendChild({})), name(() => a.ownerDocument.appendChild(c)), name(() => c.firstChild.appendChild(b))].join()", "HierarchyRequestError,HierarchyRequestError,NotFoundError,NotFoundError,TypeError,HierarchyRequestError,HierarchyRequestError");
        try p.run("var i = node('i'), t = node('t'); name(() => i.appendChild(t))", "HierarchyRequestError");
        try p.run("var d = t.cloneNode(true); [d !== t, d.isEqualNode(t), t.cloneNode().isEqualNode(t), d.isConnected].join()", "true,true,true,false");
        try p.run("[a.compareDocumentPosition(b), b.compareDocumentPosition(a), c.compareDocumentPosition(a), a.compareDocumentPosition(c), a.contains(b), a.contains(null)].join()", "20,10,4,2,true,false");
        try p.run("a.append('one', c, 'two'); a.normalize(); a.textContent + a.lastChild.nodeName", "onextwo#text");
        try p.run("c.replaceWith('-', b, '-'); a.textContent + (c.parentNode === null)", "one--twotrue");
        try p.run("var f = new DocumentFragment; f.append('p', 'q'); a.replaceChildren(f); a.textContent + f.hasChildNodes()", "pqfalse");
        try p.run("a.textContent = ''; a.hasChildNodes()", "false");
        // Offsets count UTF-16 units, and the page's text is UTF-8.
        try p.run("var x = new Text('a\u{1F600}\u{e9}z'); [x.length, x.substringData(3, 1), name(() => x.deleteData(6, 1))].join()", "5,\u{e9},IndexSizeError");
        try p.run("x.replaceData(1, 2, '-'); var y = x.splitText(2); [x.data, y.data, y.parentNode].join()", "a-,\u{e9}z,");
        try testing.expectEqual(@as(usize, 0), p.errors);
    }
}

test "a tree 100,000 deep is copied, compared, collected and heard through without recursion" {
    const p = try Page.open(small, false);
    defer p.close();
    try p.run(
        \\var root = node('i').cloneNode(), at = root;
        \\for (let n = 0; n < 1e5; n++) { const x = root.cloneNode(); at.appendChild(x); at = x }
        \\gc(); var copy = root.cloneNode(true); [copy.isEqualNode(root), copy.contains(at), root.contains(at), at.getRootNode() === root].join()
    , "true,false,true,true");
    const before = p.doc.alive;
    try p.run("var heard = 0; root.addEventListener('x', () => heard++); at.dispatchEvent(new Event('x', { bubbles: true })); heard", "1");
    try p.run("at = root = copy = null; gc(); 1", "1");
    try testing.expect(p.doc.alive + 200_000 <= before);
}

test "finding elements, and lists that follow the tree" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open("<!doctype html><body id=body><ul id=u class='x y'><li id=one class=a>1<li class='a b'>2<li name=three>3</ul><svg id=s><g class=a></g></svg>", stress);
        defer p.close();
        try p.run("var u = node('u'), d = u.ownerDocument, all = d.querySelectorAll('.a'); [all.length, all[0].id, all[3], d.querySelector('li + .a') === all[1], all instanceof NodeList].join()", "3,one,,true,true");
        try p.run("[u.matches('.x.y'), u.matches(':root'), u.firstChild.closest('ul') === u, u.closest('li'), u.querySelector(':scope > .b') === all[1], u.querySelectorAll('ul li').length].join()", "true,false,true,,true,3");
        try p.run("var e; try { u.querySelector('li >') } catch (x) { e = x } [e.name, e.code, e instanceof DOMException, e instanceof Error].join()", "SyntaxError,12,true,true");
        try p.run("var kids = u.children, li = u.getElementsByTagName('LI'), a = d.getElementsByClassName('a'); [kids === u.children, kids.length, li.length, a.length, kids.three === kids[2], kids.namedItem('one') === kids.item(0), 'length' in kids].join()", "true,3,3,3,true,true,true");
        try p.run("u.append(kids[0]); u.append('t'); [kids[2].id, li[2].id, a[0] === all[1], u.childNodes.length, all[0].id, u.lastElementChild === kids[2], u.childElementCount].join()", "one,one,true,4,one,true,3");
        try p.run("[[...kids].length, Object.keys(kids).join(''), [...u.childNodes.entries()].length, typeof kids.forEach, typeof all.forEach].join()", "3,012,4,undefined,function");
        // A detached element is no root, and what a list holds lives on.
        try p.run("u.remove(); u = kids = li = a = null; gc(); [all[0].matches(':root'), all[0].closest('ul').id, all.length].join()", "false,u,3");
        try testing.expectEqual(@as(usize, 0), p.errors);
    }
}

test "attributes, classes and data" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        try p.run("var a = document.getElementById('a'); a.setAttribute('TITLE', 5); a.className = 'x  y'; [a.getAttribute('title'), a.hasAttribute('Title'), a.getAttribute('no'), a.getAttributeNames().join('+'), a.id].join()", "5,true,,id+title+class,a");
        try p.run("var l = a.classList; l.add('z', 'x'); l.remove('y'); [l === a.classList, a.className, l.length, l[1], l.contains('z'), l.toggle('q'), l.toggle('q'), l.toggle('q', false), l.replace('x', 'w'), String(l), [...l].join('+')].join()", "true,x z,2,z,true,true,false,false,true,w z,w+z");
        try p.run("function name(f) { try { f(); return 'ok' } catch (e) { return e.name } } [name(() => l.add('')), name(() => l.add('a b')), name(() => a.setAttribute('a b', '')), name(() => a.dataset['a-b'] = 1), name(() => document.createElement('1x'))].join()", "SyntaxError,InvalidCharacterError,InvalidCharacterError,SyntaxError,InvalidCharacterError");
        try p.run("a.dataset.fooBar = 7; [a.getAttribute('data-foo-bar'), a.dataset.fooBar, 'fooBar' in a.dataset, Object.keys(a.dataset).join(), delete a.dataset.fooBar, a.hasAttribute('data-foo-bar'), a.dataset.none].join()", "7,7,true,fooBar,true,false,");
        try p.run("[a.toggleAttribute('hidden'), a.getAttribute('hidden'), a.toggleAttribute('hidden'), a.toggleAttribute('hidden', false)].join()", "true,,false,false");
        try p.run("var use = document.createElementNS('http://www.w3.org/2000/svg', 'use'); use.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', '#x'); [use.getAttribute('xlink:href'), use.tagName, use instanceof SVGElement, use.outerHTML].join()", "#x,use,true,<use xlink:href=\"#x\"></use>");
    }
}

test "markup in and out" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        try p.run("var a = document.getElementById('a'); a.innerHTML", "<p id=\"b\"><span id=\"c\">x</span></p>");
        try p.run("a.innerHTML = '<b title=\"&lt;&quot;\">1 &lt; 2 &amp;&nbsp;3</b><br><!--c-->'; [a.innerHTML, a.firstChild.title, a.childNodes.length].join('|')", "<b title=\"&lt;&quot;\">1 &lt; 2 &amp;&nbsp;3</b><br><!--c-->|<\"|3");
        // The context decides: rows belong in tables and vanish elsewhere.
        try p.run("var t = document.createElement('table'); t.innerHTML = '<tr><td>1'; a.innerHTML = '<tr><td>1'; t.innerHTML + a.innerHTML", "<tbody><tr><td>1</td></tr></tbody>1");
        try p.run("var m = document.createElement('template'); m.innerHTML = '<tr><td>1</td></tr><i></i>'; [m.childNodes.length, m.innerHTML, m.outerHTML].join()", "0,<tr><td>1</td></tr><i></i>,<template><tr><td>1</td></tr><i></i></template>");
        try p.run("a.innerHTML = '<i></i>'; a.firstChild.insertAdjacentHTML('beforebegin', '1<u></u>'); a.firstChild.nextSibling.insertAdjacentText('afterbegin', '<'); a.insertAdjacentElement('beforeend', t.cloneNode()); a.innerHTML", "1<u>&lt;</u><i></i><table></table>");
        try p.run("a.lastChild.outerHTML = '<s>2</s>3'; a.innerHTML", "1<u>&lt;</u><i></i><s>2</s>3");
        try p.run("var x = document.createElement('script'); x.textContent = 'a<b&&c'; x.outerHTML", "<script>a<b&&c</script>");
        try p.run("document.title = ' a  b '; [document.title, document.head.innerHTML, document.body.id, document.documentElement.tagName, window === globalThis, self.document === document].join()", "a b,<title> a  b </title>,body,HTML,true,true");
    }
}

test "the console writes values out and runs nothing while it does" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open(small, stress);
        defer p.close();
        try p.run("console.log('a', 1, -0, null, undefined, 5n, Symbol('s'), 'b');\nconsole.warn([1, 'x', [2]], { k: 'v', f() {} }); console.error(new TypeError('no')); 1", "1");
        try p.expectLog("l1:a 1 -0 null undefined 5n Symbol(s) b\nw2:[1, \"x\", [2]] {k: \"v\", f: function f()}\ne2:TypeError: no\n");
        try p.run("console.log('%s is %d%% of %o%c', 'x', 5.7, 'y', 'color: red', document.body); console.assert(1, 'no'); console.assert(0, 'yes'); console.count(); console.count(); console.group('g'); console.log('in'); console.groupEnd(); console.log('out'); 1", "1");
        try p.expectLog("l1:x is 5% of y HTMLBodyElement\ne1:Assertion failed: yes\nl1:default: 1\nl1:default: 2\nl1:g\nl1:  in\nl1:out\n");
        try p.run(
            \\var ran = 0, loop = {}; loop.self = loop;
            \\console.log({ get a() { ran++ }, toString() { ran++ } }, new Proxy({}, { ownKeys() { ran++; return [] }, get() { ran++ } }), loop); ran
        , "0");
        try p.expectLog("l2:{a: (...), toString: function toString()} Proxy {} {self: {self: {self: {…}}}}\n");
        try p.run("console.log('x'.repeat(1e6)); 1", "1");
        try testing.expect(p.log.items.len < 5000);
        p.log.clearRetainingCapacity();
        if (stress) continue;
        try p.run("for (let i = 0; i < 1e4; i++) console.log(i); 1", "1");
        try testing.expect(std.mem.endsWith(u8, p.log.items, "Further console messages are not shown\n"));
        try testing.expect(std.mem.count(u8, p.log.items, "\n") <= 1001);
    }
}

const text = @import("../text.zig");
const page_mod = @import("../page.zig");
const View = @import("view.zig").View;

test "a thousand changes make one layout, and nothing changed makes none" {
    const fonts = try text.Fonts.init(testing.allocator);
    defer fonts.deinit();
    const page = try page_mod.Page.init(testing.allocator, fonts, "http://localhost/", "<!doctype html><style>p { margin: 0; height: 10px }</style><body style='margin: 0'><div id=d></div>", null);
    defer page.deinit();
    const Clock = struct {
        fn now(_: *anyopaque) f64 {
            return 0;
        }
        fn random(_: *anyopaque, out: []u8) void {
            @memset(out, 7);
        }
        fn post(_: *anyopaque, _: host.Message) error{OutOfMemory}!void {}
    };
    var none: u8 = 0;
    var w: World = undefined;
    try w.init(testing.allocator, &page.doc, .{ .ctx = &none, .now = Clock.now, .spent = Clock.now, .random = Clock.random, .post = Clock.post });
    defer w.deinit();
    var v: View = .init(&w, page, .{ .width = 300, .height = 200 });
    defer v.deinit();
    const rt = w.rt;
    rt.enter();
    defer rt.leave();
    try interfaces.install(&w);
    const d = blk: {
        for (page.doc.nodes.items, 0..) |*n, i| if (n.kind == .element and n.tag == .div) break :blk @as(NodeId, @intCast(i));
        unreachable;
    };
    _ = try js.evalScript(rt, "var d = document.getElementById('d'); for (let i = 0; i < 1000; i++) { const p = document.createElement('p'); p.textContent = 'row ' + i; d.append(p) }");
    try testing.expectEqual(@as(f32, 10_000), (try v.rect(d)).h);
    try testing.expectEqual(@as(u64, 1), v.layouts);
    _ = try v.rect(d);
    _ = try v.boxOf(d);
    try testing.expectEqual(@as(u64, 1), v.layouts);
    // Writing what is there already changes nothing.
    _ = try js.evalScript(rt, "d.id = 'd'");
    _ = try v.fresh();
    try testing.expectEqual(@as(u64, 1), v.layouts);
    // Sheets come and go with their elements, and their places are used again.
    const slots = page.sheets.items.len;
    for (0..20) |_| {
        _ = try js.evalScript(rt, "var s = document.createElement('style'); s.textContent = 'p { height: 20px !important }'; document.head.append(s)");
        try testing.expectEqual(@as(f32, 20_000), (try v.rect(d)).h);
        _ = try js.evalScript(rt, "s.textContent = 'p { height: 30px !important }'");
        try testing.expectEqual(@as(f32, 30_000), (try v.rect(d)).h);
        _ = try js.evalScript(rt, "s.remove(); s = null");
        try testing.expectEqual(@as(f32, 10_000), (try v.rect(d)).h);
    }
    try testing.expect(page.sheets.items.len <= slots + 2);
    _ = try js.evalScript(rt, "d.textContent = ''; d = null");
    try testing.expectEqual(@as(f32, 0), (try v.rect(d)).h);
}

const Engine = @import("engine.zig").Engine;
const policy = @import("policy.zig");

const network = @import("network.zig");
const Asked = struct { arena: std.heap.ArenaAllocator, request: host.Request };

pub const Live = struct {
    fonts: *text.Fonts,
    engine: *Engine = undefined,
    log: std.ArrayList(u8) = .empty,
    clock: f64 = 0,
    /// For scripts that use no processor time: what the clock goes on each time it is read.
    waits: ?f64 = null,
    /// The server: what is at an address of the page's origin.
    files: []const File = &.{},
    asked: std.ArrayList(Asked) = .empty,

    const File = struct { []const u8, []const u8, []const u8 };
    const js_type = "text/javascript";

    fn open(html: []const u8) !*Live {
        return from(testing.allocator, html, "http://localhost:3000/", .this_computer);
    }

    fn from(gpa: std.mem.Allocator, html: []const u8, url: []const u8, source: policy.Source) !*Live {
        return load(gpa, .{ .url = url, .bytes = html, .source = source });
    }

    pub fn load(gpa: std.mem.Allocator, page: @import("engine.zig").Load) !*Live {
        const l = try testing.allocator.create(Live);
        errdefer testing.allocator.destroy(l);
        l.* = .{ .fonts = try text.Fonts.init(testing.allocator) };
        errdefer l.fonts.deinit();
        errdefer l.log.deinit(testing.allocator);
        l.engine = try Engine.load(gpa, l.fonts, page, .{ .ctx = l, .now = zero, .spent = spent, .random = random, .post = post }, .{ .width = 400, .height = 300 });
        return l;
    }

    pub fn close(l: *Live) void {
        l.engine.deinit();
        l.fonts.deinit();
        for (l.asked.items) |x| x.arena.deinit();
        l.asked.deinit(testing.allocator);
        l.log.deinit(testing.allocator);
        testing.allocator.destroy(l);
    }

    fn zero(ctx: *anyopaque) f64 {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.waits) |ms| l.clock += ms;
        return l.clock;
    }

    /// What was logged, without lines and levels.
    pub fn plain(l: *Live) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(testing.allocator);
        var it = std.mem.tokenizeScalar(u8, l.log.items, '\n');
        while (it.next()) |x| {
            try out.appendSlice(testing.allocator, x[(std.mem.indexOfScalar(u8, x, ':') orelse 0) + 1 ..]);
            try out.append(testing.allocator, '|');
        }
        l.log.clearRetainingCapacity();
        try l.log.appendSlice(testing.allocator, out.items);
        return l.log.items;
    }
    fn spent(ctx: *anyopaque) f64 {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (l.waits != null) return 0;
        return @as(f64, @floatFromInt(std.Io.Clock.cpu_thread.now(testing.io).nanoseconds)) / std.time.ns_per_ms;
    }
    fn random(_: *anyopaque, out: []u8) void {
        testing.io.random(out);
    }
    fn post(ctx: *anyopaque, m: host.Message) error{OutOfMemory}!void {
        const l: *Live = @ptrCast(@alignCast(ctx));
        switch (m) {
            .log => |x| try l.log.print(testing.allocator, "{s}{d}:{s}\n", .{ @tagName(x.level)[0..1], x.line, x.text }),
            .ended => |s| try l.log.print(testing.allocator, "ended:{s}\n", .{s}),
            .navigate => |x| try l.log.print(testing.allocator, "n:go {s}{s}\n", .{ x.url, if (x.replace) " instead" else "" }),
            .address => |x| try l.log.print(testing.allocator, "a:{t} {s}\n", .{ x.how, x.url }),
            .go => |n| try l.log.print(testing.allocator, "a:beyond {d}\n", .{n}),
            .ask => |x| {
                var arena: std.heap.ArenaAllocator = .init(testing.allocator);
                errdefer arena.deinit();
                const own = try x.copy(arena.allocator());
                try l.asked.append(testing.allocator, .{ .arena = arena, .request = own });
            },
            .cancel => |id| {
                for (l.asked.items, 0..) |x, i| if (x.request.id == id) {
                    x.arena.deinit();
                    _ = l.asked.orderedRemove(i);
                    break;
                };
                try l.log.print(testing.allocator, "c:cancelled\n", .{});
            },
            else => {},
        }
    }

    pub fn serve(html: []const u8, files: []const File) !*Live {
        const l = try open(html);
        l.files = files;
        try l.finish();
        return l;
    }

    /// Answer request `i` of those waiting.
    pub fn answer(l: *Live, i: usize) !void {
        var x = l.asked.orderedRemove(i);
        defer x.arena.deinit();
        const a = x.arena.allocator();
        const reply = try network.answer(a, .{ .ctx = l, .send = send }, l.engine.world.page_url, policy.rules, x.request);
        try l.engine.answer(x.request.id, &reply);
    }

    /// Answer everything, in order, until nothing is left to do.
    pub fn finish(l: *Live) !void {
        var n: usize = 0;
        while (n < 200) : (n += 1) {
            l.run();
            for (l.engine.page.takeWants()) |w| {
                if (w.kind == .sheet) try l.engine.page.giveSheet(w.slot, l.fileAt(w.url), "text/css");
                if (w.kind == .image) l.engine.page.giveImage(w.url, null);
                try l.engine.view.arrived(w.url, l.fileAt(w.url) != null);
            }
            if (l.asked.items.len > 0) {
                try l.answer(0);
                continue;
            }
            try l.engine.proceed();
            _ = try l.engine.view.fresh();
            if (l.engine.page.wants.items.len + l.asked.items.len > 0) continue;
            const was = l.engine.world.ready;
            l.engine.loaded();
            if (was == l.engine.world.ready and l.engine.wait() == null) return;
            if (was == l.engine.world.ready) return;
        }
    }

    fn fileAt(l: *Live, url: []const u8) ?[]const u8 {
        for (l.files) |f| if (std.mem.endsWith(u8, url, f[0])) return f[1];
        return null;
    }

    fn send(ctx: *anyopaque, a: std.mem.Allocator, h: network.Hop) error{OutOfMemory}!network.Raw {
        const l: *Live = @ptrCast(@alignCast(ctx));
        if (std.mem.endsWith(u8, h.url, "/echo")) {
            var out: std.ArrayList(u8) = .empty;
            try out.print(a, "{s}", .{h.method});
            for (h.headers) |x| try out.print(a, " {s}={s}", .{ x.name, x.value });
            if (h.body) |b| try out.print(a, " [{s}]", .{b});
            const list = try a.dupe(host.Header, &.{ .{ .name = "Content-Type", .value = "text/plain" }, .{ .name = "X-One", .value = "1" }, .{ .name = "x-one", .value = "2" } });
            return .{ .status = 200, .body = out.items, .headers = list };
        }
        for (l.files) |f| if (std.mem.endsWith(u8, h.url, f[0])) {
            const list = try a.dupe(host.Header, &.{.{ .name = "Content-Type", .value = f[2] }});
            return .{ .status = 200, .body = f[1], .headers = list };
        };
        return .{ .status = 404, .body = "none" };
    }

    pub fn rectOf(l: *Live, id: []const u8) !@import("view.zig").Rect {
        const d = &l.engine.page.doc;
        for (d.nodes.items, 0..) |*n, i| if (n.kind == .element and d.isConnected(@intCast(i))) if (d.attr(@intCast(i), "id")) |x| if (std.mem.eql(u8, x, id)) return l.engine.view.rect(@intCast(i));
        return error.NoSuchElement;
    }

    fn heightOf(l: *Live, id: []const u8) !f32 {
        return (try l.rectOf(id)).h;
    }

    /// Click the middle of the element with this `id`, as a user does.
    pub fn click(l: *Live, id: []const u8) !void {
        const r = try l.rectOf(id);
        const x = r.x + r.w / 2 - l.engine.world.scroll[0];
        const y = r.y + r.h / 2 - l.engine.world.scroll[1];
        _ = l.engine.give(.{ .press = .{ .x = x, .y = y } });
        _ = l.engine.give(.{ .release = .{ .x = x, .y = y } });
        l.run();
    }

    fn @"type"(l: *Live, s: []const u8) void {
        var it = std.unicode.Utf8View.initUnchecked(s).iterator();
        while (it.nextCodepointSlice()) |c| {
            _ = l.engine.give(.{ .key_down = .{ .key = c, .text = c } });
            _ = l.engine.give(.{ .key_up = .{ .key = c } });
        }
        l.run();
    }

    fn press(l: *Live, name: []const u8) void {
        _ = l.engine.give(.{ .key_down = .{ .key = name } });
        _ = l.engine.give(.{ .key_up = .{ .key = name } });
        l.run();
    }

    /// The page as it is drawn, at two device pixels to one of its own.
    fn paint(l: *Live) !zr.Surface {
        const p = try l.engine.view.fresh();
        var s = try zr.Surface.init(testing.allocator, 800, 600);
        errdefer s.deinit(testing.allocator);
        var r: @import("../paint/render.zig").Renderer = .{ .gpa = testing.allocator, .fonts = l.fonts };
        defer r.deinit();
        r.draw(s, &p.display, .{ .scale = 2, .area = s.bounds() }, &.empty, &.{});
        return s;
    }

    /// Everything that is due, without moving the clock.
    /// Let `ms` milliseconds go by, with a frame every 16.
    fn pass(l: *Live, ms: usize) void {
        for (0..ms) |i| {
            l.run();
            l.clock += 1;
            if (i % 16 == 15) l.engine.frame();
        }
        l.run();
    }

    pub fn run(l: *Live) void {
        while (l.engine.turn()) {}
    }

    /// The log since the last call must be `want`, lines ending in `|`.
    fn expect(l: *Live, want: []const u8) !void {
        try testing.expectEqualStrings(want, try l.plain());
        l.log.clearRetainingCapacity();
    }
};

test "scripts run as the parser reaches them, and the page is drawn as they left it" {
    const l = try Live.open(
        \\<!doctype html><style>div { height: 10px }</style><div id=a></div>
        \\<script>console.log(document.getElementById('a') !== null, document.getElementById('b')); let shared = 1;</script>
        \\<div id=b></div><script type="text/plain">nonsense(</script><noscript><div id=c></div></noscript>
        \\<script>console.log(++shared, document.getElementById('b').nodeName, document.getElementById('c'), document.body.lastChild.nodeName);
        \\document.getElementById('a').style = 'x'; document.getElementById('a').setAttribute('style', 'height: 70px');
        \\nothing.here;</script><script>console.log('still')</script><script src=x.js></script>
    );
    defer l.close();
    try testing.expectEqualStrings("l2:true null\nl4:2 DIV null SCRIPT\ne6:Uncaught ReferenceError: nothing is not defined\nl6:still\n", l.log.items);
    try testing.expectEqual(@as(f32, 70), try l.heightOf("a"));
    try testing.expectEqual(@as(f32, 10), try l.heightOf("b"));
}

test "a page that is not local gets no engine" {
    for ([_]struct { []const u8, policy.Source }{ .{ "https://example.com/", .elsewhere }, .{ "http://localhost/", .elsewhere }, .{ "http://example.com/", .this_computer } }) |c| {
        try testing.expectError(error.Refused, Live.from(testing.allocator, "<script>1</script>", c[0], c[1]));
    }
}

test "hostile scripts cost their page its scripts, and nothing else" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "for (;;);", "ended:Scripts stopped: they ran for too long\n" },
        .{ "try { for (;;); } finally { for (;;); }", "ended:Scripts stopped: they ran for too long\n" },
        .{ "var a = []; for (;;) a.push(new Array(1000).fill(a));", "ended:Scripts stopped: they used too much memory\n" },
        // Down to the last bytes: the page is laid out all the same.
        .{ "var a = []; for (let n = 1e6; n >= 1; n = n / 2 | 0) try { for (;;) a.push(new Uint8Array(n)) } catch {} for (;;) a.push({})", "ended:Scripts stopped: they used too much memory\n" },
        .{ "var s = 'xxxxxxxx'; for (;;) { s += s; document.body.append(s) }", "" },
        .{ "for (;;) document.body.append(document.createElement('p'))", "e1:Uncaught RangeError: The page has too many nodes\n" },
        .{ "(function f() { f() })()", "e1:Uncaught RangeError: Maximum call stack size exceeded\n" },
        .{ "var t = document.body; t.addEventListener('x', function f() { t.dispatchEvent(new Event('x')) }); t.dispatchEvent(new Event('x'));", "" },
        .{ "var d = document.body; for (let i = 0; i < 3e4; i++) { const n = document.createElement('div'); d.append(n); d = n }", "" },
        .{ "document.documentElement.remove(); document.append(document.createElement('html'))", "" },
        .{ "new MutationObserver(() => document.body.append('x')).observe(document.body, { childList: true }); document.body.append('x')", "ended:Scripts stopped: they ran for too long\n" },
        .{ "const o = new MutationObserver(() => 1); for (let i = 0, d = document.body; i < 3e3; i++) { o.observe(d, { attributes: true, subtree: true }); d = d.appendChild(document.createElement('i')); d.id = 1 }", "" },
        .{ "(async function f() { for (;;) await 0 })()", "ended:Scripts stopped: they ran for too long\n" },
    };
    for (cases) |c| {
        const page = try std.fmt.allocPrint(testing.allocator, "<!doctype html><body><p id=p style='height: 40px'>before</p><script>{s}</script><p id=q>after</p><script>console.log('alive')</script>", .{c[0]});
        defer testing.allocator.free(page);
        // Quicker than the allocator that looks for leaks: some of these allocate until they are stopped.
        const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = page, .source = .this_computer, .task_ms = if (std.mem.find(u8, c[1], "memory") != null or std.mem.find(u8, c[1], "nodes") != null) 20_000 else 400 });
        defer l.close();
        const ended = l.engine.ended != null;
        if (c[1].len > 0 and !std.mem.startsWith(u8, l.log.items, c[1])) {
            std.debug.print("{s}\ngot {s}\n", .{ c[0], l.log.items });
            return error.WrongEnd;
        }
        // Where scripts were not ended, the next one runs, unless its place in the page is gone or the page is full;
        // either way the page is there to draw.
        const gone = std.mem.startsWith(u8, c[0], "document.documentElement.remove()") or std.mem.find(u8, c[1], "too many nodes") != null;
        if ((ended or gone) == std.mem.endsWith(u8, l.log.items, "alive\n")) {
            std.debug.print("{s}\ngot {s}\n", .{ c[0], l.log.items });
            return error.WrongEnd;
        }
        _ = try l.engine.view.fresh();
    }
}

test "the time limits count processor time, and six times as much by the clock" {
    const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = "<!doctype html><button id=a>a</button><button id=b>b</button><button id=c>c</button><script>" ++
        "a.onclick = () => { const t = performance.now(); while (performance.now() < t + 2500); console.log('done') };" ++
        "b.onclick = () => { for (;;) performance.now() }; c.onclick = () => console.log('alive')</script>", .source = .this_computer, .task_ms = 1000 });
    defer l.close();
    // Beside other programs a script has little of the processor: over the limit by the clock alone.
    l.waits = 10;
    try l.click("a");
    try l.click("c");
    try l.expect("done|alive|");
    // What only waits is stopped as well.
    const from = l.clock;
    try l.click("b");
    try testing.expect(l.clock - from > 6000);
    try testing.expectEqual(Engine.Ended.time, l.engine.ended.?);
}

test "element.style" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open("<!doctype html><p id=p style='color: red; MARGIN: 1px !important; nonsense: 1; width: blue; background: url(a;b)'>", stress);
        defer p.close();
        try p.run("var e = document.getElementById('p'), s = e.style; [s === e.style, s.color, s.margin, s.getPropertyPriority('margin'), s.length, s[0], s.width, s.nonsense].join('|')", "true|red|1px|important|3|color||");
        try p.run("s.backgroundColor = 'rgb(1, 2, 3)'; s.color = ''; s.width = 'what'; s.height = '5px; color: blue'; s['font-size'] = '20px'; s.cssFloat = 'left'; s.cssText", "margin: 1px !important; background: url(a;b); background-color: rgb(1, 2, 3); font-size: 20px; float: left;");
        try p.run("s.setProperty('--Own', 'a b'); s.setProperty('margin', '2px'); s.setProperty('x;y', '1'); [s.getPropertyValue('--Own'), s.getPropertyValue('--own'), s.margin, s.removeProperty('float'), s.cssFloat, 'transition' in s, 'whatever' in s].join('|')", "a b||2px|left||true|false");
        try p.run("s.cssText = 'top: 1px; top: 2px'; [e.getAttribute('style'), s.top, [...s].join()].join('|')", "top: 2px;|2px|top");
        try p.run("e.style = 'left: 3px'; e.setAttribute('style', 'right: 4px'); [s.left, s.right].join('|')", "|4px");
    }
}

test "handlers as properties and in the markup" {
    for ([_]bool{ false, true }) |stress| {
        const p = try Page.open("<!doctype html><body id=body onload='log.push(\"body\")'><p id=p onclick='log.push(this.id, event.type); return false'><b id=b>", stress);
        defer p.close();
        // Nobody has asked for the paragraph yet, and it still hears the click.
        try p.run("var log = []; document.getElementById('b').dispatchEvent(new Event('click', { bubbles: true, cancelable: true })) + log.join()", "falsep,click");
        try p.run("var e = document.getElementById('p'), k = () => e.dispatchEvent(new Event('click')); log = []; e.addEventListener('click', () => log.push('l')); e.onclick = () => log.push('new'); k(); [log.join(), typeof e.onclick].join()", "new,l,function");
        // A handler set to null loses its place in the order.
        try p.run("log = []; e.onclick = null; k(); e.setAttribute('onclick', 'log.push(1)'); k(); e.removeAttribute('onclick'); k(); [log.join(), e.onclick].join('|')", "l,l,1,l|");
        try p.run("[typeof document.body.onload, document.body.onload === window.onload, e.onload].join()", "function,true,");
        try p.run("log = []; window.onerror = (m, f, l, c, x) => { log.push(m, x); return true }; dispatchEvent(new ErrorEvent('error', { message: 'm', error: 5, cancelable: true })) + log.join()", "falsem,5");
        try testing.expectEqual(@as(usize, 0), p.errors);
    }
}

test "sizes and computed styles are those of the page as it is" {
    const l = try Live.open(
        \\<!doctype html><style>body { margin: 0 } #a { width: 100px; height: 40px; padding: 5px; border: 2px solid red; margin: 3px 7px; --gap: 4px; color: rgba(0, 0, 0, .5) }
        \\#b { position: relative; left: 10px; width: 50%; line-height: 18px } #c { display: none }</style><div id=a><div id=b>text</div></div><div id=c></div><div id=t style="width: 20px; height: 20px; transform: translate(5px, 6px)"></div>
        \\<script>
        \\const $ = i => document.getElementById(i), r = i => { const b = $(i).getBoundingClientRect(); return [b.x, b.y, b.width, b.height].join() };
        \\console.log(r('a'), r('b'), r('c'), r('t'));
        \\console.log($('a').offsetWidth, $('a').clientWidth, $('a').offsetLeft, $('b').offsetTop, $('b').offsetParent.tagName, $('c').offsetParent, innerWidth, document.documentElement.clientHeight);
        \\const s = getComputedStyle($('a')); console.log(s.width, s.color, s.marginLeft, s.margin, s.getPropertyValue('--gap'), s.borderTopWidth, s.display, getComputedStyle($('t')).transform, s.transitionDuration);
        \\$('a').style.width = '200px'; console.log($('a').offsetWidth, s.width);
        \\try { s.width = '1px' } catch (e) { console.log(e.name) }
        \\document.body.style.height = '2000px'; scrollTo(0, 9999); console.log(scrollY, $('a').getBoundingClientRect().y, JSON.stringify(new DOMRect(1, 2, -3, 4)));
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings(
        \\l5:7,3,114,54 24,10,50,18 0,0,0,0 5,66,20,20
        \\l6:114 110 7 10 BODY null 400 300
        \\l7:100px rgba(0, 0, 0, 0.5) 7px 3px 7px 4px 2px block matrix(1, 0, 0, 1, 5, 6) 0s
        \\l8:214 200px
        \\l9:NoModificationAllowedError
        \\l10:1703 -1700 {"x":1,"y":2,"width":-3,"height":4,"top":2,"right":1,"bottom":6,"left":-2}
        \\
    , l.log.items);
}

test "timers, tasks, microtasks and frames in the order of the standard" {
    const l = try Live.open(
        \\<!doctype html><body><script>
        \\const log = x => console.log(x);
        \\document.addEventListener('DOMContentLoaded', () => log('content ' + document.readyState));
        \\addEventListener('load', () => log('load ' + document.readyState)); addEventListener('pageshow', () => log('show'));
        \\setTimeout(() => { log('t0'); Promise.resolve().then(() => log('micro of t0')) }, 0);
        \\setTimeout(x => log('t0b ' + x), 0, 'arg'); setTimeout(() => log('t20'), 20); setTimeout(() => log('t10'), 10);
        \\const c = new MessageChannel(); c.port1.onmessage = e => log('message ' + JSON.stringify(e.data)); c.port2.postMessage({ a: [1, new Date(0)] });
        \\let n = 0; const iv = setInterval(() => { log('i' + ++n); if (n == 3) clearInterval(iv) }, 30);
        \\const never = setTimeout(() => log('never'), 1); clearTimeout(never);
        \\requestAnimationFrame(t => { log('frame ' + typeof t); requestAnimationFrame(() => log('frame 2')) });
        \\queueMicrotask(() => { log('micro 1'); queueMicrotask(() => log('micro 2')) }); Promise.reject(new Error('lost')); setTimeout('log("text")', 200);
        \\Promise.reject(1).catch(() => log('caught')); log('end');
        \\</script>
    );
    defer l.close();
    const e = l.engine;
    e.loaded();
    while (e.wait() != null or e.wantsFrame()) {
        if (e.turn()) continue;
        l.clock += 5;
        if (@mod(l.clock, 15) == 0) e.frame();
    }
    try testing.expectEqualStrings("end|micro 1|caught|micro 2|content interactive|load complete|show|t0|micro of t0|t0b arg|message {\"a\":[1,\"1970-01-01T00:00:00.000Z\"]}|Uncaught Error: lost|t10|frame number|t20|frame 2|i1|i2|i3|text|", try l.plain());
}

const to_console = "<script>const log = (...a) => console.log(...a), $ = id => document.getElementById(id);</script>";

test "the mouse: what is hit, in which order events come, and what a click does" {
    const l = try Live.open("<!doctype html><style>* { margin: 0 } div, button, a, label { display: block; height: 20px } #over { position: absolute; top: 0; left: 0; width: 400px; height: 300px; pointer-events: none }</style>" ++ to_console ++
        \\<div id=out><div id=in>text</div></div><button id=b>press</button><a id=a href="/next?x=1#y">link</a><a id=h href="#in">here</a><a id=stop href="/no">no</a>
        \\<label id=lab>label <input type=checkbox id=c></label><button id=off disabled>off</button><div id=over></div>
        \\<script>
        \\for (const k of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) $('out').addEventListener(k, e => log(k, e.target.id, e.currentTarget.id, e.eventPhase, e.isTrusted, e.button, e.buttons));
        \\$('b').onclick = function (e) { log('b', this === e.target, e instanceof PointerEvent, e.clientX, e.offsetY, e.detail); return false };
        \\$('stop').addEventListener('click', e => e.preventDefault()); document.addEventListener('click', e => log('doc', e.target.id, e.defaultPrevented), false);
        \\$('c').addEventListener('change', e => log('change', e.target.checked)); $('c').addEventListener('input', e => log('input', e.target.checked));
        \\addEventListener('hashchange', e => log('hash', location.hash, new URL(e.oldURL).hash === '')); $('off').onclick = () => log('never');
        \\</script>
    );
    defer l.close();
    try l.click("in");
    try l.expect("pointerdown in out 3 true 0 1|mousedown in out 3 true 0 1|pointerup in out 3 true 0 0|mouseup in out 3 true 0 0|click in out 3 true 0 0|doc in false|");
    try l.click("b");
    try l.expect("b true true 200 10 1|doc b true|");
    try l.click("a");
    try l.expect("doc a false|go http://localhost:3000/next?x=1#y|");
    try l.click("stop");
    try l.expect("doc stop true|");
    try l.click("h");
    try l.expect("doc h false|push http://localhost:3000/#in|hash #in true|");
    try l.click("lab");
    try l.expect("doc lab false|doc c false|input true|change true|");
    try l.click("c");
    try l.expect("doc c false|input false|change false|");
    try l.click("off");
    try l.expect("");
}

test "checkboxes and radio buttons go back when the click is refused" {
    const l = try Live.open("<!doctype html>" ++ to_console ++
        \\<input type=checkbox id=c><input type=radio name=r id=r1 checked><input type=radio name=r id=r2><details id=d><summary id=s>more</summary><p id=p>x</p></details>
        \\<script>let no = true; for (const id of ['c', 'r2']) $(id).addEventListener('click', e => { log(id, e.target.checked, $('r1').checked); if (no) e.preventDefault() });
        \\$('d').addEventListener('toggle', () => log('toggle', $('d').open))</script>
    );
    defer l.close();
    try l.click("c");
    try l.click("r2");
    try l.expect("c true true|r2 true false|");
    const w = &l.engine.world;
    l.engine.task({}, struct {
        fn run(_: void, x: *World) bind.Error!void {
            _ = try x.runSource("log($('c').checked, $('r1').checked, $('r2').checked); no = false", "", 1, "");
        }
    }.run);
    try l.expect("false true false|");
    try l.click("r2");
    try l.expect("r2 true false|");
    try testing.expect(w.doc.attr(1, "checked") == null);
    try l.click("s");
    try l.expect("toggle true|");
    try testing.expect(try l.heightOf("p") > 0);
}

test "typing: keys, input, change, focus and forms" {
    const l = try Live.open("<!doctype html>" ++ to_console ++
        \\<form id=f action="/find"><input id=q name=q value="a" maxlength=6><input id=n name=n type=number><select id=s name=s><option>one<option value=2 selected>two</select><textarea id=t name=t></textarea>
        \\<input type=checkbox name=c checked><button id=go name=go value=1>Go</button></form><p id=out></p>
        \\<script>for (const k of ['focusin', 'focusout', 'input', 'change', 'submit']) document.addEventListener(k, e => log(k, e.target.id, String(e.target.value).replace('\n', '/'), e.data === undefined ? '' : e.data));
        \\$('q').addEventListener('keydown', e => { log('down', e.key, e.keyCode); if (e.key == 'x') e.preventDefault() }); $('q').addEventListener('input', e => $('out').textContent = $('q').value)</script>
    );
    defer l.close();
    try l.click("q");
    try l.expect("focusin q a |");
    l.type("bx\u{e9}");
    try l.expect("down b 66|input q ab b|down x 88|down \u{e9} 0|input q ab\u{e9} \u{e9}|");
    l.press("ArrowLeft");
    l.press("Backspace");
    try l.expect("down ArrowLeft 37|down Backspace 8|input q a\u{e9} null|");
    l.type("12345678");
    l.log.clearRetainingCapacity();
    try testing.expectEqualStrings("a1234\u{e9}", l.engine.page.doc.liveValue(l.engine.page.doc.deref(l.engine.page.doc.focus)).?);
    l.press("Tab");
    try l.expect("down Tab 9|change q a1234\u{e9} |focusout q a1234\u{e9} |focusin n  |");
    l.type("4");
    l.press("Tab");
    l.press("ArrowUp");
    try l.expect("input n 4 4|change n 4 |focusout n 4 |focusin s 2 |input s one |change s one |");
    l.press("Tab");
    l.type("x");
    l.press("Enter");
    l.type("y");
    try l.expect("focusout s one |focusin t  |input t x x|input t x/ null|input t x/y y|");
    try l.click("go");
    try l.expect("change t x/y |focusout t x/y |focusin go 1 |submit f undefined |go http://localhost:3000/find?q=a1234%C3%A9&n=4&s=one&t=x%0Ay&c=on&go=1|");
}

test "history, location and the address of the page" {
    const l = try Live.from(testing.allocator, "<!doctype html>" ++ to_console ++
        \\<a id=a href="other">x</a><script>
        \\addEventListener('popstate', e => log('pop', JSON.stringify(e.state), location.pathname, e.state === history.state));
        \\log(location.href, location.origin, location.host, location.pathname, location.search, location.hash, history.length, history.state);
        \\const s = { a: [1] }; history.pushState(s, '', '/one?q=2'); s.a.push(2); log(history.length, JSON.stringify(history.state), document.URL, $('a').href);
        \\history.replaceState(2, '', 'two#z'); log(history.length, history.state, location.hash);
        \\for (const u of ['http://localhost:3001/', 'https://localhost:3000/', 'http://example.com/']) try { history.pushState(1, '', u); log('shown', u) } catch (e) { log(e.name) }
        \\log(String(window.location === location && document.location === location), location.toString()); history.back(); log('not yet');
        \\</script>
    , "http://localhost:3000/app/index.html?x#h", .this_computer);
    defer l.close();
    l.run();
    try l.expect("http://localhost:3000/app/index.html?x#h http://localhost:3000 localhost:3000 /app/index.html ?x #h 1 null|" ++
        "push http://localhost:3000/one?q=2|2 {\"a\":[1]} http://localhost:3000/one?q=2 http://localhost:3000/other|" ++
        "replace http://localhost:3000/two#z|2 2 #z|SecurityError|SecurityError|SecurityError|true http://localhost:3000/two#z|not yet|" ++
        "moved http://localhost:3000/app/index.html?x#h|pop null /app/index.html true|");
    _ = l.engine.give(.{ .go = 1 });
    try l.expect("pop 2 /two true|");
}

test "a page cannot fill the memory with addresses, or leave for other schemes" {
    const l = try Live.open("<!doctype html>" ++ to_console ++
        \\<script>let n = 0; try { for (;;) { history.replaceState(null, '', '/' + 'x'.repeat(60000) + n); n++ } } catch (e) { log(e.name, n < 200) }
        \\location.href = 'file:///etc/passwd'; location.href = 'data:text/html,x'; document.cookie = 'a=1'; log(document.cookie === '', typeof localStorage, typeof XMLHttpRequest)</script>
    );
    defer l.close();
    const s = try l.plain();
    try testing.expect(std.mem.endsWith(u8, s, "SecurityError true|Only http and https addresses are opened|Only http and https addresses are opened|Cookie not set: cookies are not supported|true undefined function|"));
}

test "URL and URLSearchParams" {
    const p = try Page.open("<!doctype html>", false);
    defer p.close();
    try p.run("var u = new URL('../b?x=1&y=2#z', 'https://me:pw@example.com:8080/a/c/d'); [u.href, u.origin, u.protocol, u.username, u.password, u.host, u.hostname, u.port, u.pathname, u.search, u.hash].join(' ')", "https://me:pw@example.com:8080/a/b?x=1&y=2#z https://example.com:8080 https: me pw example.com:8080 example.com 8080 /a/b ?x=1&y=2 #z");
    try p.run("u.searchParams.append('x', 'a b&\u{e9}'); u.searchParams.delete('y'); [u.search, u.searchParams.getAll('x').join('|'), u.searchParams.has('y')].join(' ')", "?x=1&x=a+b%26%C3%A9 1|a b&\u{e9} false");
    try p.run("u.search = '?q=2'; u.port = '443'; u.hash = ''; u.pathname = 'k l?'; u.username = ''; u.password = ''; [u.href, [...u.searchParams].join(';')].join(' ')", "https://example.com/k%20l%3F?q=2 q,2");
    try p.run("[URL.canParse('x'), URL.canParse('x', 'http://a/'), URL.parse('::'), (() => { try { new URL('nope') } catch (e) { return e.name } })()].join()", "false,true,,TypeError");
    try p.run("var s = new URLSearchParams({ b: 1, a: 'z' }); s.append('b', 2); s.sort(); [s, s.size, [...s.keys()], new URLSearchParams([['x', 'y']]), new URLSearchParams('?a=%zz&b+c=d')].join(' ')", "a=z&b=1&b=2 3 a,b,b x=y a=%25zz&b+c=d");
}

test "windows: media queries, sizes, and the objects there is one of" {
    const l = try Live.open("<!doctype html>" ++ to_console ++
        \\<script>const q = matchMedia('(min-width: 500px)'); q.addEventListener('change', e => log('change', e.matches, q.matches, e.media)); addEventListener('resize', () => log('resize', innerWidth));
        \\log(q.matches, matchMedia('(prefers-color-scheme: dark)').matches, navigator === window.navigator, performance.now() >= 0, document.defaultView === window, document.activeElement === document.body, new Image(3).width, new Option('t', 'v').value)</script>
    );
    defer l.close();
    try l.expect("false false true true true true 3 v|");
    l.engine.resize(.{ .width = 600, .height = 300 });
    try l.expect("resize 600|change true true (min-width: 500px)|");
}

test "scripts from files: the order of blocking, defer, async and inserted ones" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script>document.addEventListener('readystatechange', () => log(document.readyState)); document.addEventListener('DOMContentLoaded', () => log('content')); onload = () => log('load');
        \\addEventListener('error', e => log('window', e.message, e.filename, e.lineno))</script>
        \\<script src=defer.js defer onload="log('defer loaded')"></script><script src=block.js></script><script>log('inline', typeof fromBlock)</script>
        \\<script src=missing.js onerror="log('missing', event.type)"></script><script src=bad.js></script><script src="http://localhost:3001/x.js"></script><script src="https://cdn.example/x.js"></script>
        \\<script>for (const n of ['one', 'two']) { const s = document.createElement('script'); s.src = n + '.js'; s.async = false; s.onload = () => log(n, 'loaded'); document.head.append(s); log(s.async) }
        \\const i = document.createElement('script'); i.textContent = "log('at once', document.currentScript === i)"; document.head.append(i); log('after');
        \\const h = document.createElement('div'); h.innerHTML = '<script>log("never")<\/script>'; document.head.append(h.firstChild)</script><p id=p>end</p>
        \\<script nomodule>log('never')</script><script type=text/template>log('never')</script><script src=image.js></script>
    , &.{
        .{ "/defer.js", "log('defer', !!document.getElementById('p'), document.currentScript.src)", Live.js_type },
        .{ "/block.js", "var fromBlock = 1; log('block', document.getElementById('p'))", Live.js_type },
        .{ "/bad.js", "\nlog('bad');\nnowhere()", Live.js_type },
        .{ "/one.js", "log('one')", Live.js_type },
        .{ "/two.js", "log('two')", Live.js_type },
        .{ "/image.js", "log('never')", "image/png" },
    });
    defer l.close();
    try l.expect("block null|inline number|Script not loaded: There is no such file: http://localhost:3000/missing.js|missing error|bad|window Uncaught ReferenceError: nowhere is not defined http://localhost:3000/bad.js 3|" ++
        "Uncaught ReferenceError: nowhere is not defined|Script not loaded: Scripts are loaded only from the page's own origin: http://localhost:3001/x.js|Script not loaded: Scripts are loaded only from the page's own origin: https://cdn.example/x.js|" ++
        "false|false|at once true|after|one|one loaded|two|two loaded|Script not loaded: The answer is not a script: http://localhost:3000/image.js|interactive|defer true http://localhost:3000/defer.js|defer loaded|content|complete|load|");
}

test "modules: graphs, cycles, import(), import.meta, import maps and what fails" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script type=importmap>{"imports": {"lib": "/vendor/lib.js", "pkg/": "/pkg/"}}</script>
        \\<script type=module>import { a, count } from './a.js'; import lib from 'lib'; import x from 'pkg/x.js'; log('main', a, count(), lib, x, import.meta.url, document.currentScript, typeof this, import.meta.resolve('./q.js'));
        \\import('./lazy.js').then(m => log('lazy', m.default, m.meta)); import('./none.js').catch(e => log('none', e.name)); import('bare').catch(e => log(e.name, e.message)); import('./syntax.js').catch(e => log(e.name));
        \\import('./deep.js').catch(e => log('deep', e.name)); import('https://cdn.example/m.js').catch(e => log('cdn', e.name)); const again = await import('./a.js'); log('same', again.a === a, again.count())</script>
        \\<script type=module src=b.js></script><script type=module>import { missing } from './a.js'</script><script type=module>log('broken'</script><script type=module src=css.js onerror="log('no type')"></script>
        \\<script>log('classic'); import('./a.js').then(m => log('from classic', m.count()))</script><script type=module async>log('async')</script>
    , &.{
        .{ "/a.js", "import { b } from './b.js'; let n = 0; export const a = 'a' + b(); export function count() { return ++n } log('a runs')", Live.js_type },
        .{ "/b.js", "import { a } from './a.js'; export function b() { return 'b' } log('b runs'); export const late = () => a", Live.js_type },
        .{ "/vendor/lib.js", "export default 'library'", Live.js_type },
        .{ "/pkg/x.js", "export { default } from '../vendor/lib.js'", Live.js_type },
        .{ "/lazy.js", "export default await new Promise(r => setTimeout(r, 0, 'later')); export const meta = import.meta.url", Live.js_type },
        .{ "/syntax.js", "export const", Live.js_type },
        .{ "/deep.js", "import './none.js'", Live.js_type },
        .{ "/css.js", "body {}", "text/css" },
    });
    defer l.close();
    const s = try l.plain();
    for ([_][]const u8{
        "|main ab 2 library library http://localhost:3000/ null undefined http://localhost:3000/q.js|", "|same true 3|", "|from classic 1|", "|lazy later http://localhost:3000/lazy.js|", "|none TypeError|",
        "|TypeError Failed to resolve module specifier \"bare\"|", "|SyntaxError|", "|deep TypeError|", "|cdn TypeError|", "|no type|", "|async|", "|Uncaught SyntaxError",
    }) |x| if (std.mem.indexOf(u8, s, x) == null) {
        std.debug.print("missing {s} in\n{s}\n", .{ x, s });
        return error.TestUnexpectedResult;
    };
    // Each runs once, those imported first.
    try testing.expect(std.mem.indexOf(u8, s, "b runs|a runs|") != null);
    try testing.expectEqual(1, std.mem.count(u8, s, "a runs"));
}

test "fetch: requests, answers, bodies, and what is refused" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script>(async () => {
        \\  let r = await fetch('/data.json'); log(r.status, r.ok, r.type, r.url, r.headers.get('CONTENT-type'), JSON.stringify(await r.json()), r.bodyUsed); try { await r.text() } catch (e) { log(e.name) }
        \\  r = await fetch('/nothing'); log(r.status, r.ok, await r.clone().text(), await r.text());
        \\  r = await fetch('echo', { method: 'post', headers: { 'X-A': 'b', Cookie: 'x' }, body: JSON.stringify({ a: 1 }) }); log(await r.text(), r.headers.get('x-one'), [...r.headers].join(';'));
        \\  r = await fetch('echo', { method: 'PUT', body: new URLSearchParams({ q: 'a b' }) }); log(await r.text());
        \\  const f = new FormData(); f.append('n', 'v'); f.append('f', new File(['data'], 'a"b.txt', { type: 'text/plain' }));
        \\  r = await fetch('echo', { method: 'POST', body: f }); log((await r.text()).replace(/-+zbrowse\w+/g, 'B').replace(/\r\n/g, '/'));
        \\  r = await fetch('data:text/plain;base64,aGk='); log(await r.text(), r.headers.get('content-type'));
        \\  for (const x of ['http://localhost:3001/', 'http://10.0.0.1/', 'file:///etc/passwd', 'http://', 'https://api.example/']) try { await fetch(x); log('no') } catch (e) { log(e.name) }
        \\  try { await fetch('/', { method: 'TRACE' }) } catch (e) { log(e.name) } try { await fetch('/', { headers: { 'a b': 'c' } }) } catch (e) { log(e.name) } try { new Headers({ a: 'b\nc' }) } catch (e) { log(e.name) }
        \\  r = await fetch('/data.json'); const rd = r.body.getReader(); let n = 0; for (;;) { const { value, done } = await rd.read(); if (done) break; n += value.length } log('read', n, r.bodyUsed);
        \\  r = await fetch('/data.json'); n = 0; for await (const c of r.body) n += c.length; log('iterated', n);
        \\  log(new TextDecoder().decode(await new Response(new ReadableStream({ start(c) { for (const s of ['a', 'b']) c.enqueue(new TextEncoder().encode(s)); c.close() } })).arrayBuffer()));
        \\  const c = new AbortController(); const p = fetch('/data.json', { signal: c.signal }); c.abort(); try { await p } catch (e) { log(e.name, e instanceof DOMException) }
        \\})().catch(e => log('failed', e, e.stack))</script>
    , &.{.{ "/data.json", "{\"a\": [1]}", "application/json" }});
    defer l.close();
    try l.expect("200 true basic http://localhost:3000/data.json application/json {\"a\":[1]} true|TypeError|404 false none none|" ++
        "POST X-A=b Content-Type=text/plain;charset=UTF-8 Origin=http://localhost:3000 [{\"a\":1}] 1, 2 content-type,text/plain;x-one,1, 2|" ++
        "PUT Content-Type=application/x-www-form-urlencoded;charset=UTF-8 Origin=http://localhost:3000 [q=a+b]|" ++
        "POST Content-Type=multipart/form-data; boundary=B Origin=http://localhost:3000 [B/Content-Disposition: form-data; name=\"n\"//v/B/Content-Disposition: form-data; name=\"f\"; filename=\"a%22b.txt\"/Content-Type: text/plain//data/B--/]|" ++
        "hi text/plain|Request failed: This address is not one the page may ask: http://localhost:3001/|TypeError|Request failed: This address is not one the page may ask: http://10.0.0.1/|TypeError|" ++
        "Request failed: This address is not one the page may ask: file:///etc/passwd|TypeError|TypeError|Request failed: The other origin does not let this page read the answer: https://api.example/|TypeError|" ++
        "TypeError|TypeError|TypeError|read 10 true|iterated 10|ab|cancelled|AbortError true|");
}

test "XMLHttpRequest" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script>const x = new XMLHttpRequest(); for (const k of ['readystatechange', 'loadstart', 'progress', 'load', 'loadend', 'error', 'abort', 'timeout']) x.addEventListener(k, e => log(k, x.readyState, e.loaded ?? ''));
        \\x.open('GET', '/data.json'); x.responseType = 'json'; x.send(); let n = 0;
        \\x.onloadend = () => { if (n++) return; log(x.status, x.response.a[0], x.response === x.response, x.getResponseHeader('content-type'), x.getAllResponseHeaders().trim()); x.open('POST', 'echo'); x.responseType = ''; x.setRequestHeader('A', '1'); x.setRequestHeader('a', '2'); x.send('body'); x.onload = () => { log(x.responseText);
        \\x.open('GET', '/data.json'); x.send(); x.abort(); log(x.readyState, x.status); try { x.open('GET', '/', false) } catch (e) { log(e.name) } } }</script>
    , &.{.{ "/data.json", "{\"a\": [1]}", "application/json" }});
    defer l.close();
    try l.expect("readystatechange 1 |loadstart 1 0|readystatechange 2 |readystatechange 3 |progress 3 10|readystatechange 4 |load 4 10|loadend 4 10|200 1 true application/json content-type: application/json|" ++
        "readystatechange 1 |loadstart 1 0|readystatechange 2 |readystatechange 3 |progress 3 85|readystatechange 4 |load 4 85|POST A=1, 2 Content-Type=text/plain;charset=UTF-8 Origin=http://localhost:3000 [body]|" ++
        "readystatechange 1 |loadstart 1 0|cancelled|readystatechange 4 |abort 4 0|loadend 4 0|0 0|NotSupportedError|");
}

test "sheets and pictures tell when they are there, and scripts wait for sheets" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<link rel=stylesheet href=a.css onload="log('a')"><p id=p>x</p><script>log(getComputedStyle($('p')).color)</script>
        \\<script>const k = document.createElement('link'); k.rel = 'stylesheet'; k.href = 'b.css'; k.onload = () => log('b', getComputedStyle($('p')).color); document.head.append(k);
        \\const m = document.createElement('link'); m.rel = 'stylesheet'; m.href = 'none.css'; m.onerror = () => log('none'); document.head.append(m);
        \\const i = new Image(); i.onerror = () => log('picture', i.complete); i.src = 'x.png'; log(i.complete); const d = new Image(); d.onload = () => log('data', d.naturalWidth); d.src = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7'</script>
    , &.{ .{ "/a.css", "p { color: rgb(1, 2, 3) }", "text/css" }, .{ "/b.css", "p { color: rgb(4, 5, 6) }", "text/css" } });
    defer l.close();
    const s = try l.plain();
    for ([_][]const u8{ "rgb(1, 2, 3)|", "a|", "b rgb(4, 5, 6)|", "none|", "false|", "picture true|", "data 1|" }) |x| if (std.mem.indexOf(u8, s, x) == null) {
        std.debug.print("missing {s} in\n{s}\n", .{ x, s });
        return error.TestUnexpectedResult;
    };
}

test "text and bytes: encoders, decoders, blobs, base64, random" {
    const p = try Page.open("<!doctype html>", false);
    defer p.close();
    try p.run("[...new TextEncoder().encode('a\\u20ac')].join() + ' ' + JSON.stringify(new TextEncoder().encodeInto('\\u20ac\\u20ac', new Uint8Array(4)))", "97,226,130,172 {\"read\":1,\"written\":3}");
    try p.run("var d = new TextDecoder(); d.decode(new Uint8Array([0xe2, 0x82]), { stream: true }) + '|' + d.decode(new Uint8Array([0xac, 0xff]))", "|\u{20ac}\u{fffd}");
    try p.run("(() => { try { new TextDecoder('utf-8', { fatal: true }).decode(new Uint8Array([0xff])) } catch (e) { return e.name } })() + new TextDecoder('latin1').encoding + new TextDecoder('utf-16le').decode(new Uint8Array([0x41, 0]))", "TypeErrorwindows-1252A");
    try p.run("[btoa('hi\\xff'), atob(' aGn/ '), atob('YQ'), (() => { try { btoa('\\u20ac') } catch (e) { return e.name } })(), (() => { try { atob('a') } catch (e) { return e.name } })()].join()", "aGn/,hi\u{ff},a,InvalidCharacterError,InvalidCharacterError");
    try p.run("var b = new Blob(['ab', new Uint8Array([99]), new Blob(['d'])], { type: 'Text/X' }); [b.size, b.type, b.slice(1, -1).size, new File(['x'], 'n').name, b instanceof Blob].join()", "4,text/x,2,n,true");
    try p.run("/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(crypto.randomUUID()) + ',' + crypto.getRandomValues(new Uint8Array(32)).some(x => x)", "true,true");
    try p.run("var f = new FormData(); f.append('a', 1); f.append('a', 2); f.set('b', 3); f.set('a', 4); JSON.stringify([...f])", "[[\"a\",\"4\"],[\"b\",\"3\"]]");
}

test "mutation observers: records, filters, old values and nodes that were taken out" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<div id=a class=x><p id=p>text</p></div><script>
        \\const show = r => [r.type, r.target.id || r.target.nodeName, r.attributeName, r.oldValue, [...r.addedNodes].map(n => n.id || n.nodeName).join('+'), [...r.removedNodes].map(n => n.id || n.nodeName).join('+'), r.previousSibling && r.previousSibling.nodeName, r.nextSibling && r.nextSibling.nodeName].join(',');
        \\const o = new MutationObserver((l, me) => { log('told', me === o, l.length); l.forEach(r => log(show(r))) }), a = $('a'), p = $('p');
        \\o.observe(a, { childList: true, attributeOldValue: true, characterDataOldValue: true, subtree: true });
        \\a.className = 'y'; a.className = 'y'; p.firstChild.data = 'other'; const b = document.createElement('b'); a.append(b, 'tail'); a.insertBefore(p, b); p.textContent = 'new'; a.removeChild(p); p.id = 'q'; Promise.resolve().then(() => log('later'));
        \\setTimeout(() => { p.title = 'unseen'; a.replaceChildren(); a.innerHTML = '<i id=i></i>'; log(o.takeRecords().map(show).join(' ')); o.observe(a, { attributeFilter: ['title'] }); a.id = 'z'; a.title = 't'; a.append('unseen') });
        \\setTimeout(() => { o.disconnect(); a.title = 'u' }, 5); for (const x of [{}, { attributes: false, attributeOldValue: true }]) try { o.observe(a, x) } catch (e) { log(e.name) }</script>
    , &.{});
    defer l.close();
    try l.expect("TypeError|TypeError|told true 9|attributes,a,class,x,,,,|attributes,a,class,y,,,,|characterData,#text,,text,,,,|childList,a,,,B+#text,,P,|childList,a,,,,q,,B|childList,a,,,q,,,B|childList,q,,,#text,#text,,|childList,a,,,,q,,B|attributes,q,id,p,,,,|later|" ++
        "childList,a,,,,B+#text,, childList,a,,,i,,,|told true 1|attributes,z,title,,,,,|");
}

test "resize and intersection observers" {
    const l = try Live.serve("<!doctype html><style>body { margin: 0 } #a { width: 100px; height: 50px; padding: 5px; border: 1px solid } #low { height: 40px; margin-top: 500px } #clip { overflow: hidden; height: 10px } #in { margin-top: 20px; height: 10px }</style><div id=a></div><div id=clip><div id=in></div></div><div id=low></div>" ++ to_console ++
        \\<script>const r = new ResizeObserver(l => l.forEach(e => { log(e.target.id, e.contentRect.width, e.contentRect.height, e.contentRect.x, e.borderBoxSize[0].inlineSize, e.contentBoxSize[0].blockSize); if (e.contentRect.width === 60) $('low').style.height = '80px' }));
        \\r.observe($('a')); const i = new IntersectionObserver(l => l.forEach(e => log('seen', e.target.id, e.isIntersecting, e.intersectionRatio, e.boundingClientRect.top)), { threshold: [0, 0.5, 1] });
        \\log(i.rootMargin, i.thresholds.join(), i.root); i.observe($('a')); i.observe($('low')); i.observe($('in'));
        \\setTimeout(() => $('a').style.width = '60px', 100); setTimeout(() => scrollTo(0, 300), 200); setTimeout(() => { r.disconnect(); $('a').style.width = '10px' }, 300);
        \\new IntersectionObserver(l => log('margin', l[0].isIntersecting, l[0].rootBounds.height), { rootMargin: '0px 0px 300px' }).observe($('low'))</script>
    , &.{});
    defer l.close();
    for (0..5) |_| {
        l.engine.frame();
        l.run();
        l.clock += 100;
        l.run();
    }
    try l.expect("0px 0px 0px 0px 0,0.5,1 null|a 100 50 5 112 50|seen a true 1 0|seen low false 0 572|seen in false 0 82|margin true 600|a 60 50 5 72 50|seen a false 0 -300|seen low true 0.35 272|");
}

test "what is hidden gives the focus up at the next frame, though nothing else asks for one" {
    const l = try Live.serve("<!doctype html><style>.off { display: none }</style><button id=a>a</button><button id=b>b</button>" ++ to_console ++
        \\<script>const a = $('a'); a.onblur = () => log('blur', document.activeElement.localName); a.focus();
        \\setTimeout(() => { a.className = 'off'; log(getComputedStyle(a).display, document.activeElement.id) }, 10);</script>
    , &.{});
    defer l.close();
    l.pass(60);
    try l.expect("none a|blur body|");
    try testing.expect(!l.engine.wantsFrame());
}

test "animations take their time and tell of their end" {
    const l = try Live.serve("<!doctype html><p id=p>" ++ to_console ++
        \\<script>const a = $('p').animate([{ opacity: 0 }, { opacity: 1 }], { duration: 100, delay: 20, fill: 'forwards' }); log(a.playState, a.currentTime, document.getAnimations().length, $('p').getAnimations()[0] === a);
        \\a.onfinish = e => log('finish', e.currentTime, a.playState, document.getAnimations().length); a.finished.then(x => log('finished', x === a));
        \\const b = $('p').animate(null, 50); b.oncancel = () => log('cancel', b.playState); b.finished.catch(e => log(e.name)); b.cancel(); $('p').animate({}, { duration: 10, iterations: Infinity });
        \\setTimeout(() => { log(a.currentTime); a.pause() }, 60); setTimeout(() => a.play(), 200)</script>
    , &.{});
    defer l.close();
    try l.expect("running 0 1 true|AbortError|cancel idle|");
    for ([_]f64{ 60, 200, 259, 260 }) |t| {
        l.clock = t;
        l.run();
    }
    try l.expect("60|finished true|finish 120 finished 1|");
}

const motion_page = "<!doctype html><style>#a{opacity:0;width:auto;transition:opacity 100ms,width 1s}#a.on{opacity:1;width:9px}#b{color:#000}#b.on{color:#fff;margin:1px;transition:color .05s 20ms,margin-top 80ms}" ++
    "@keyframes k{to{left:0}}#c.on{animation:k 40ms 2 10ms,none-such 9ms}</style><p id=a>a</p><p id=b>b</p><p id=c>c</p>" ++ to_console ++
    \\<script>for (const k of ['run', 'start', 'end', 'cancel']) document.addEventListener('transition' + k, e => log(k, e.target.id, e.propertyName, e.elapsedTime));
    \\for (const k of ['start', 'iteration', 'end', 'cancel']) document.addEventListener('animation' + k, e => log(k, e.target.id, e.animationName, e.elapsedTime));
    \\const see = () => document.body.offsetWidth;</script>
;

test "transitions and animations tell of their start and their end, though nothing moves on the way" {
    const l = try Live.serve(motion_page ++
        \\<script>const s = id => getComputedStyle($(id)); log(s('a').transitionDuration, s('a').transitionProperty, s('b').transitionDuration);
        \\setTimeout(() => { for (const x of ['a', 'b', 'c']) $(x).className = 'on'; log(s('a').opacity, s('c').animationName, s('c').animationDuration) }, 10)</script>
    , &.{});
    defer l.close();
    try l.expect("0.1s, 1s opacity, width 0s|");
    // From `auto` nothing moves.
    l.clock = 10;
    l.run();
    try l.expect("1 k, none-such 0.04s, 0.009s|run a opacity 0|start a opacity 0|run b color 0|run b margin-top 0|start b margin-top 0|");
    l.clock = 20;
    l.run();
    try l.expect("start c k 0|");
    for ([_]f64{ 30, 60, 79, 90, 100, 110 }) |t| {
        l.clock = t;
        l.run();
    }
    try l.expect("start b color 0|iteration c k 0.04|end b color 0.05|end b margin-top 0.08|end c k 0.08|end a opacity 0.1|");
}

test "the old names of these events are for listeners who find nothing under the new one" {
    const l = try Live.serve("<!doctype html><style>@keyframes k{to{left:0}}p{animation:k 10ms}</style><p id=a onwebkitanimationend='log(event.type)'>a</p><p id=b>b</p>" ++ to_console ++
        \\<script>for (const t of ['animationstart', 'webkitAnimationStart']) $('a').addEventListener(t, e => log(e.type, e.target.id));
        \\$('b').addEventListener('webkitAnimationEnd', e => log(e.type, e.isTrusted)); document.addEventListener('animationend', e => log(e.type, e.target.id));
        \\$('b').dispatchEvent(new AnimationEvent('animationend', { bubbles: true })); document.body.offsetWidth</script>
    , &.{});
    defer l.close();
    l.run();
    l.clock = 20;
    l.run();
    try l.expect("animationend b|animationstart a|webkitAnimationEnd|animationend a|webkitAnimationEnd true|animationend b|");
}

test "the first transition of a page, written with what it moves" {
    const l = try Live.serve("<!doctype html><p id=a>a</p><p id=b>b</p>" ++ to_console ++
        \\<script>document.addEventListener('transitionrun', e => log(e.type, e.target.id, e.propertyName)); getComputedStyle($('a')).color;
        \\const n = document.createElement('p'); n.id = 'n'; $('b').replaceWith(n); n.style.opacity = '0';
        \\$('a').style.opacity = '0'; $('a').style.transition = n.style.transition = 'opacity 30ms'; document.body.offsetWidth</script>
    , &.{});
    defer l.close();
    l.run();
    try l.expect("transitionrun a opacity|");
}

test "a running animation takes new times, and waits while it is paused" {
    const l = try Live.serve("<!doctype html><style>@keyframes k{to{left:0}}p{animation:k 100ms 2}#b{animation-play-state:paused}</style><p id=a>a</p><p id=b>b</p>" ++ to_console ++
        \\<script>for (const t of ['start', 'iteration', 'end', 'cancel']) document.addEventListener('animation' + t, e => log(t, e.target.id, e.elapsedTime));
        \\const see = () => document.body.offsetWidth, a = $('a').style, b = $('b').style; see();
        \\setTimeout(() => { a.animationDelay = '-100ms'; see() }, 10); setTimeout(() => { a.animationPlayState = 'paused'; b.animationPlayState = 'running'; see() }, 50);
        \\setTimeout(() => { a.animationPlayState = 'running'; see() }, 500)</script>
    , &.{});
    defer l.close();
    for ([_]struct { f64, []const u8 }{ .{ 0, "start a 0|start b 0|" }, .{ 10, "iteration a 0.1|" }, .{ 50, "" }, .{ 149, "" }, .{ 150, "iteration b 0.1|" }, .{ 250, "end b 0.2|" }, .{ 500, "" }, .{ 549, "" }, .{ 550, "end a 0.2|" } }) |x| {
        l.clock = x[0];
        l.run();
        try l.expect(x[1]);
    }
}

test "a transition ends early when its element goes, hides, or changes once more" {
    const l = try Live.serve(motion_page ++
        \\<script>const a = $('a'), b = $('b'), c = $('c'), later = (t, f) => setTimeout(() => { f(); see() }, t); see();
        \\later(0, () => a.className = 'on'); later(10, () => a.style.opacity = .5); later(20, () => a.style.display = 'none'); later(30, () => { a.className = ''; a.style.display = '' });
        \\later(40, () => c.className = 'on'); later(55, () => c.className = ''); later(60, () => b.className = 'on'); later(70, () => b.remove());
        \\// Nobody has heard of these before they are over.
        \\later(80, () => { for (let i = 0; i < 5; i++) { a.className = c.className = 'on'; see(); a.className = c.className = ''; see() } })</script>
    , &.{});
    defer l.close();
    for ([_]struct { f64, []const u8 }{
        .{ 0, "run a opacity 0|start a opacity 0|" },
        .{ 10, "cancel a opacity 0.01|run a opacity 0|start a opacity 0|" },
        .{ 20, "cancel a opacity 0.01|" },
        .{ 30, "" },
        .{ 40, "" },
        .{ 50, "start c k 0|" },
        .{ 55, "cancel c k 0.005|" },
        .{ 60, "run b color 0|run b margin-top 0|start b margin-top 0|" },
        // One that has left is told, but not the document.
        .{ 500, "" },
    }) |x| {
        l.clock = x[0];
        l.run();
        try l.expect(x[1]);
    }
}

test "observers end with what they look at, and a page of them cannot crash" {
    const p = try Page.open("<!doctype html><div id=a></div>", false);
    defer p.close();
    try p.run("var a = document.getElementById('a'); for (var i = 0; i < 2000; i++) { var d = document.createElement('div'); new MutationObserver(() => d).observe(d, { childList: true, subtree: true }); new ResizeObserver(() => d).observe(d); d.append('x') } d = null; 1", "1");
    try p.run("for (var i = 0; i < 200; i++) new MutationObserver(l => a.title = l.length).observe(a, { childList: true }); a.append('x'); 1", "1");
}

test "custom elements: definitions, upgrades, reactions, and what goes wrong" {
    const l = try Live.serve("<!doctype html><x-early id=e at=1></x-early>" ++ to_console ++
        \\<script>class X extends HTMLElement { static observedAttributes = ['at']; constructor() { super(); this.n = 1; log('made', this.localName, this.id) }
        \\connectedCallback() { log('in', this.id, this.isConnected) } disconnectedCallback() { log('out', this.id, this.isConnected) } attributeChangedCallback(...a) { log(...a) } }
        \\customElements.whenDefined('x-early').then(c => log('defined', c === X)); customElements.define('x-early', X); log($('e') instanceof X, $('e').n, customElements.get('x-early') === X, customElements.getName(X));
        \\const b = document.createElement('x-early'); b.id = 'b'; b.setAttribute('at', '2'); b.setAttribute('at', '2'); b.removeAttribute('at'); document.body.append(b); document.body.prepend(b); b.remove();
        \\const d = document.createElement('div'); d.innerHTML = '<x-early id=i></x-early>'; log(d.firstChild instanceof X); document.body.append(d); d.textContent = ''; const n = new X(); log(n.outerHTML);
        \\for (const f of [() => customElements.define('x-early', class extends HTMLElement {}), () => customElements.define('nodash', class extends HTMLElement {}), () => customElements.define('x-y', X), () => new HTMLElement(), () => new (class extends HTMLElement {})()]) try { f() } catch (e) { log(e.name) }
        \\customElements.define('x-bad', class extends HTMLElement { constructor() { super(); throw new Error('no') } }); const w = document.createElement('x-bad'); log(w.localName)</script><x-early id=late></x-early><p id=p></p>
    , &.{});
    defer l.close();
    try l.expect("made x-early e|at null 1 null|in e true|true 1 true x-early|made x-early |at null 2 null|at 2 2 null|at 2 null null|in b true|out b true|in b true|out b false|made x-early i|true|in i true|out i false|made x-early |<x-early></x-early>|" ++
        "NotSupportedError|SyntaxError|NotSupportedError|TypeError|TypeError|Uncaught Error: no|x-bad|defined true|made x-early |in late true|");
}

test "SVG elements have their interfaces" {
    const p = try Page.open("<!doctype html><svg id=s class=c><a id=a xlink:href=#x><path id=p /></a></svg>", false);
    defer p.close();
    try p.run("var $ = i => document.getElementById(i); [$('s') instanceof SVGSVGElement, $('a') instanceof SVGAElement, $('a').href.baseVal, $('p') instanceof SVGPathElement, $('p') instanceof SVGGraphicsElement, $('p').ownerSVGElement === $('s'), $('s').className.baseVal, document.createElementNS('http://www.w3.org/2000/svg', 'g') instanceof SVGGElement].join()", "true,true,#x,true,true,true,c,true");
}

test "ranges and the selection follow the tree" {
    const p = try Page.open("<!doctype html><p id=a>Hello <b id=b>bold</b> end</p><p id=c>second</p>", false);
    defer p.close();
    try p.run("var $ = i => document.getElementById(i), a = $('a'), b = $('b'), r = document.createRange(); r.setStart(a.firstChild, 3); r.setEnd(b.firstChild, 2); [String(r), r.collapsed, r.commonAncestorContainer.id, r.intersectsNode(b), r.isPointInRange(b, 0), r.comparePoint(a, 0), r.comparePoint($('c'), 0)].join()", "lo bo,false,a,true,true,-1,1");
    try p.run("var k = document.createElement('div'); k.append(r.cloneContents()); k.innerHTML + a.innerHTML.length", "lo <b id=\"b\">bo</b>28");
    try p.run("k.replaceChildren(r.extractContents()); k.innerHTML + '|' + a.innerHTML + '|' + r.startContainer.id + r.startOffset + r.collapsed", "lo <b id=\"b\">bo</b>|Hel<b id=\"b\">ld</b> end|a1true");
    try p.run("r.insertNode(document.createElement('i')); a.innerHTML + r.endOffset", "Hel<i></i><b id=\"b\">ld</b> end2");
    try p.run("r.selectNodeContents(b); r.surroundContents(document.createElement('u')); b.innerHTML + r.startContainer.id", "<u>ld</u>b");
    try p.run("var t = $('c').firstChild; r.setStart(t, 2); r.setEnd(t, 5); t.insertData(0, 'xx'); var x = [r.startOffset, r.endOffset]; t.deleteData(3, 2); x.push(r.startOffset, r.endOffset); var t2 = t.splitText(4); x.push(r.endContainer === t2, r.endOffset); $('c').normalize(); x.push(r.endContainer === t, r.endOffset); $('c').remove(); x.push(r.startContainer === t); x.join()", "4,7,3,5,true,1,true,5,false");
    try p.run("var s = getSelection(); var y = [s === document.getSelection(), s.rangeCount, s.type]; s.setBaseAndExtent(a, 2, a, 0); y.push(String(s), s.direction, s.anchorOffset, s.type, s.containsNode(a.firstChild)); s.removeAllRanges(); y.push(s.anchorNode); y.join()", "true,0,None,Hel,backward,2,Range,true,");
    try p.run("(() => { try { r.setStart(a, 99) } catch (e) { return e.name } })() + document.createRange().createContextualFragment('<td>x</td><p>y').childNodes.length", "IndexSizeError2");
}

test "tree walkers, node iterators and documents made by scripts" {
    const p = try Page.open("<!doctype html><div id=a><p>1</p><!--c--><ul><li>2<li>3</ul></div>", false);
    defer p.close();
    try p.run("var a = document.getElementById('a'), w = document.createTreeWalker(a, NodeFilter.SHOW_TEXT), o = []; while (w.nextNode()) o.push(w.currentNode.data); while (w.previousNode()) o.push(w.currentNode.data); o.join()", "1,2,3,2,1");
    try p.run("w = document.createTreeWalker(a, 1, { acceptNode: n => n.localName === 'ul' ? NodeFilter.FILTER_SKIP : 1 }); [w.firstChild().localName, w.nextSibling().textContent, w.nextSibling().textContent, w.nextSibling(), w.parentNode().id, w.lastChild().textContent].join()", "p,2,3,,a,3");
    try p.run("var i = document.createNodeIterator(a, -1, n => n.nodeType === 8 ? 2 : 1), n = 0; while (i.nextNode()) n++; [n, i.previousNode().data, i.previousNode().localName].join()", "8,3,li");
    try p.run("var d = new DOMParser().parseFromString('<title>T</title><p id=q onclick=x>hi<script>window.bad = 1</script>', 'text/html'); [d.title, d.body.firstChild.id, d.querySelector('#q').ownerDocument === d, d.nodeType, window.bad, d.getElementById('q').textContent.length > 2].join()", "T,q,true,9,,true");
    try p.run("var e = document.implementation.createHTMLDocument('x'); e.body.innerHTML = '<b>1</b>'; document.body.append(e.body.firstChild); [e.title, document.body.lastChild.outerHTML, document.body.lastChild.ownerDocument === document].join()", "x,<b>1</b>,true");
}

test "attributes as objects" {
    const p = try Page.open("<!doctype html><p id=p class=a title=t>x</p>", true);
    defer p.close();
    try p.run("var p = document.getElementById('p'), m = p.attributes, t = m.title; [m.length, m[0].name, t === p.getAttributeNode('title'), t.value, t.ownerElement === p, m === p.attributes, [...m].map(x => x.name).join('+'), t.nodeType, t instanceof Node].join()", "3,id,true,t,true,true,id+class+title,2,true");
    try p.run("t.value = 'u'; var r = [p.title]; p.setAttribute('title', 'v'); r.push(t.value); p.removeAttribute('title'); r.push(t.value, t.ownerElement, m.length); var d = document.createElement('i'); d.setAttributeNode(t); r.push(d.outerHTML); try { p.setAttributeNode(t) } catch (e) { r.push(e.name) } r.join()", "u,v,v,,2,<i title=\"v\"></i>,InUseAttributeError");
}

test "rules put into a sheet and taken out" {
    const l = try Live.serve("<!doctype html><style id=s>.a{color:red} @media print{.a{color:blue}}</style><p id=p class=a>x</p>" ++ to_console ++
        \\<script>const p = $('p'), s = $('s'), h = s.sheet, col = () => getComputedStyle(p).color;
        \\log(h === s.sheet, h.cssRules.length, h.cssRules[0].selectorText, h.cssRules[1].type, document.styleSheets[0] === h, h.ownerNode === s, col());
        \\log(h.insertRule('.a { color: rgb(1, 2, 3) }', 2), col(), h.cssRules.length); h.deleteRule(2); h.deleteRule(0); log(col(), h.cssRules.length, s.textContent.length);
        \\log(...['x', '', '.b{}.c{}', '@media print {'].map(x => { try { h.insertRule(x) } catch (e) { return e.name } })); h.disabled = true;
        \\s.textContent = '.a{color:lime}'; log(s.sheet === h, col(), h.ownerNode); for (let i = 0; i < 300; i++) s.sheet.insertRule('.a{width:' + i + 'px}', i); s.sheet.insertRule('.a{width:7px}', 301); log(getComputedStyle(p).width)</script>
    , &.{});
    defer l.close();
    try l.expect("true 2 .a 4 true true rgb(255, 0, 0)|2 rgb(1, 2, 3) 3|rgb(0, 0, 0) 1 42|SyntaxError SyntaxError SyntaxError SyntaxError|false rgb(0, 255, 0) null|7px|");
}

test "document.write goes where the script stands, and never replaces a page" {
    const l = try Live.serve("<!doctype html><p id=a>1</p>" ++ to_console ++
        \\<script>document.write('<b id=b>2</b><script>log("inner", !!$("b"), !!$("c")); document.write("<i id=i>3</i>")<\/script>', '<u id=u>'); document.writeln('4</u>')</script><p id=c>5</p>
        \\<script>log(document.body.textContent.replace(/[^0-9]/g, '').slice(0, 1), $('b').nextSibling.localName, $('i').nextSibling.id); setTimeout(() => { document.write('gone'); log($('a').textContent) })</script>
    , &.{});
    defer l.close();
    try l.expect("inner true false|1 script u|document.write() ignored: the page has been read already|1|");
}

test "namespaces, prefixes, doctypes and documents of a script's own" {
    const p = try Page.open("<!doctype html><p id=p>x</p><svg><a></a></svg>", false);
    defer p.close();
    try p.run("var e = document.createElementNS('urn:x', 'k:Name'), h = document.createElementNS('http://www.w3.org/1999/xhtml', 'k:b'), n = document.createElementNS(null, 'q'); [e.tagName, e.localName, e.prefix, e.namespaceURI, h.tagName, n.namespaceURI, n.prefix, n instanceof HTMLElement, e.cloneNode().namespaceURI, e.cloneNode().isEqualNode(e)].join()", "k:Name,Name,k,urn:x,K:B,,,false,urn:x,true");
    try p.run("document.body.append(e, n); [document.getElementsByTagNameNS('urn:x', '*').length, document.getElementsByTagNameNS('*', 'a').length, document.getElementsByTagNameNS(null, 'q')[0] === n, document.getElementsByTagName('k:Name')[0] === e, document.getElementsByTagName('P').length].join()", "1,1,true,true,1");
    try p.run("['a:b:', ':a', 'a:'].map(x => { try { return document.createElementNS('u', x).tagName } catch (e) { return e.name } }).join() + (() => { try { document.createElementNS(null, 'a:b') } catch (e) { return e.name } })()", "a:b:,InvalidCharacterError,InvalidCharacterErrorNamespaceError");
    try p.run("var t = document.implementation.createDocumentType('x', 'p', 's'), d = document.implementation.createDocument('u', 'r', t); [document.doctype.name, d.doctype === t, t.publicId, t.systemId, d.documentElement.namespaceURI, d.firstChild === t, new Document().childNodes.length, document.createProcessingInstruction('a', 'b').target].join()", "html,true,p,s,u,true,0,a");
    try p.run("var f = document.createElement('div'); f.append('Hello, ', 'world'); var r = document.createRange(); r.selectNode(f.lastChild); f.normalize(); var s = [r + '', f.childNodes.length]; f.innerHTML = '<i></i><b></b>'; f.replaceChild(f.lastChild, f.firstChild); s.push(f.innerHTML); f.replaceChild(f.firstChild, f.firstChild); f.firstChild.outerHTML = '<u></u>x'; s.push(f.innerHTML); s.join()", "world,1,<b></b>,<u></u>x");
}

test "idle callbacks run when nothing else is due" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script>const a = requestIdleCallback(() => log('never')); cancelIdleCallback(a); requestIdleCallback(d => { log('idle', d.didTimeout, d.timeRemaining() > 0, d instanceof IdleDeadline); requestIdleCallback(() => log('again')) });
        \\setTimeout(() => log('timer')); Promise.resolve().then(() => log('job')); log('script')</script>
    , &.{});
    defer l.close();
    try l.expect("script|job|timer|idle false true true|again|");
}

/// What the 13 by 13 square at a place shows, a letter to the pixel: `.` near white, `#` a strong
/// colour or a dark one, `o` something between.
fn look(s: *const zr.Surface, x: usize, y: usize) [13 * 14]u8 {
    var out: [13 * 14]u8 = undefined;
    for (0..13) |j| {
        for (0..13) |i| {
            const p = s.pixels[(y + j) * 2 * s.stride + (x + i) * 2 + s.stride + 1];
            const least = @min(p & 0xff, p >> 8 & 0xff, p >> 16 & 0xff);
            out[j * 14 + i] = if (least > 0xe0) '.' else if (least < 0x90) '#' else 'o';
        }
        out[j * 14 + 13] = '\n';
    }
    return out;
}

fn at(s: *const zr.Surface, x: usize, y: usize) u24 {
    return @truncate(s.pixels[y * 2 * s.stride + x * 2]);
}

fn count(s: *const zr.Surface, x: usize, y: usize, w: usize, h: usize, color: u24) usize {
    var n: usize = 0;
    for (y * 2..(y + h) * 2) |j| for (x * 2..(x + w) * 2) |i| {
        n += @intFromBool(@as(u24, @truncate(s.pixels[j * s.stride + i])) == color);
    };
    return n;
}

test "checkboxes and radio buttons show their state, whatever the page's rules for fields" {
    const l = try Live.serve(
        \\<!doctype html><style>body{margin:0;background:#fff}
        \\input{position:absolute;margin:0;top:10px;padding:6px 9px;border:1px solid #888;border-radius:6px;background:#fff}</style>
        \\<input type=checkbox id=a style="left:10px"><input type=checkbox id=b checked style="left:40px"><input type=checkbox id=c style="left:70px">
        \\<input type=radio id=d style="left:100px"><input type=radio id=e checked style="left:130px">
        \\<input type=checkbox id=f checked disabled style="left:160px"><input type=checkbox id=g checked style="left:190px;accent-color:#080"><input type=checkbox id=h checked style="left:220px;accent-color:yellow">
        \\<fieldset disabled style="border:0;padding:0"><input type=radio id=i checked style="left:250px"></fieldset>
        \\<script>document.getElementById('c').indeterminate = true</script>
    , &.{});
    defer l.close();
    var s = try l.paint();
    defer s.deinit(testing.allocator);
    for ("abcdefghi") |id| {
        const r = try l.rectOf(&.{id});
        try testing.expectEqual([2]f32{ 13, 13 }, .{ r.w, r.h });
    }
    const blue = 0x0075ff;
    // Empty, but for the edge.
    try testing.expectEqual(0, count(&s, 10, 10, 13, 13, blue));
    try testing.expectEqual(9 * 9 * 4, count(&s, 12, 12, 9, 9, 0xffffff));
    // Filled, with a white tick that starts at the left and ends high at the right.
    try testing.expect(count(&s, 40, 10, 13, 13, blue) > 300);
    const tick = count(&s, 40, 10, 13, 13, 0xffffff);
    try testing.expect(tick > 30 and tick < 200);
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 45, 18));
    try testing.expectEqual(@as(u24, blue), at(&s, 43, 13));
    // Neither on nor off: a line across the middle.
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 76, 16));
    try testing.expectEqual(@as(u24, blue), at(&s, 76, 13));
    // A ring, and a dot in it when chosen; the corners stay the page's.
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 106, 16));
    try testing.expectEqual(@as(u24, blue), at(&s, 136, 16));
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 132, 16));
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 130, 10));
    // Switched off, by itself or with its fieldset: grey, its mark still there.
    try testing.expectEqual(0, count(&s, 160, 10, 13, 13, blue));
    try testing.expectEqual(@as(u24, 0xc8c8c8), at(&s, 163, 13));
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 165, 18));
    try testing.expectEqual(@as(u24, 0xc8c8c8), at(&s, 256, 16));
    // The page's colour, with a mark that can be seen on it.
    try testing.expectEqual(@as(u24, 0x008800), at(&s, 193, 13));
    try testing.expectEqual(@as(u24, 0xffff00), at(&s, 223, 13));
    try testing.expectEqual(@as(u24, 0x000000), at(&s, 225, 18));
    // A click changes the picture, and shows no ring; a key does.
    try l.click("a");
    var t = try l.paint();
    defer t.deinit(testing.allocator);
    const on = look(&s, 40, 10);
    try testing.expectEqualStrings(&on, &look(&t, 10, 10));
    try testing.expectEqual(0, count(&t, 5, 5, 23, 4, 0x005fcc));
    l.press("Tab");
    var u = try l.paint();
    defer u.deinit(testing.allocator);
    try testing.expect(count(&u, 36, 7, 21, 3, 0x005fcc) > 20);
}

test "appearance: none leaves a control to the page's rules" {
    const l = try Live.serve(
        \\<!doctype html><style>body{margin:0;background:#fff}
        \\input,select{position:absolute;margin:0;top:10px}
        \\.t{-webkit-appearance:none;appearance:none;width:20px;height:20px;border:2px solid #f00;padding:0;background:#ff0}
        \\.t:checked{background:#00f}.t::before{content:"";display:block;width:4px;height:4px;background:#0f0}
        \\select{height:30px;width:100px;border:1px solid #888;background:#fff;color:#000}.n{appearance:none}</style>
        \\<input type=checkbox class=t style="left:10px"><input type=checkbox class=t checked style="left:40px">
        \\<select style="left:100px"><option>A</select><select class=n style="left:220px"><option>A</select>
    , &.{});
    defer l.close();
    var s = try l.paint();
    defer s.deinit(testing.allocator);
    try testing.expectEqual(@as(u24, 0xff0000), at(&s, 11, 11));
    try testing.expectEqual(@as(u24, 0xffff00), at(&s, 20, 20));
    try testing.expectEqual(@as(u24, 0x0000ff), at(&s, 50, 20));
    try testing.expectEqual(@as(u24, 0x00ff00), at(&s, 13, 13));
    try testing.expectEqual(0, count(&s, 10, 10, 50, 20, 0x0075ff));
    // The arrow at the end of a list, and none where the page draws its own.
    try testing.expect(18 * 28 * 4 - count(&s, 180, 11, 18, 28, 0xffffff) > 20);
    try testing.expectEqual(12 * 28 * 4, count(&s, 300, 11, 12, 28, 0xffffff));
}

test "a list is as wide as its widest option, and padding counts beside the arrow" {
    const l = try Live.serve(
        \\<!doctype html><select id=a><option>A<option>A much longer option</select><br><select id=b><option>A<option selected>A much longer option</select><br>
        \\<select id=c style="padding-left:10px"><option>A<option>A much longer option</select><br><select id=d disabled><option>A</select>
        \\<script>const [a, c, d] = [...'acd'].map(x => document.getElementById(x)); console.log(getComputedStyle(c).paddingLeft, getComputedStyle(c).appearance, d.matches(':disabled'), a.matches(':enabled'))</script>
    , &.{});
    defer l.close();
    const a = try l.rectOf("a");
    try testing.expectEqual(a.w, (try l.rectOf("b")).w);
    try testing.expectEqual(a.w + 10, (try l.rectOf("c")).w);
    try testing.expect(a.w > 120 and (try l.rectOf("d")).w < 50);
    try l.expect("10px auto true true|");
}

// Places measured in Chromium with the page of this test (Arial there; what is compared does not go
// by the font).
test "where controls and legends stand" {
    const l = try Live.serve(
        \\<!doctype html><style>body{margin:0;font:16px/24px sans-serif}p{margin:0}span{display:inline-block}</style>
        \\<p><input type=checkbox id=a>x<span id=a1></span></p><p><input type=radio id=b>x<span id=b1></span></p>
        \\<p style="font-size:30px;line-height:40px"><input type=checkbox id=c>x<span id=c1></span></p>
        \\<p><input type=checkbox id=d style="appearance:none;width:20px;height:20px">x<span id=d1></span></p>
        \\<fieldset id=f><legend id=g>Name</legend><b id=h style="display:block">In it</b></fieldset>
        \\<fieldset id=i style="border:10px solid red;padding:0"><legend id=j>Name</legend><b id=k style="display:block">In it</b></fieldset>
        \\<select id=m style="font:16px/40px sans-serif;padding:0;border:0"><option>A</select><input id=n style="padding:0 20px;border:0"><input id=o style="padding:0;border:0">
    , &.{});
    defer l.close();
    for ([_][3][]const u8{ .{ "a", "a1", "0" }, .{ "b", "b1", "0" }, .{ "c", "c1", "0" }, .{ "d", "d1", "3" } }) |x| {
        const r = try l.rectOf(x[0]);
        const base = try l.rectOf(x[1]);
        try testing.expectApproxEqAbs(try std.fmt.parseFloat(f32, x[2]), base.y + base.h - (r.y + r.h), 0.01);
    }
    try testing.expectEqual(@as(f32, 4), (try l.rectOf("a")).x);
    try testing.expectEqual(@as(f32, 5), (try l.rectOf("b")).x);
    const f = try l.rectOf("f");
    const g = try l.rectOf("g");
    const h = try l.rectOf("h");
    try testing.expectApproxEqAbs(@as(f32, 65.6), f.h, 0.05);
    try testing.expectEqual([3]f32{ 14, 0, 24 }, .{ g.x - f.x, g.y - f.y, g.h });
    try testing.expectApproxEqAbs(@as(f32, 29.6), h.y - f.y, 0.05);
    try testing.expect(g.w < 60);
    const i = try l.rectOf("i");
    try testing.expectEqual(@as(f32, 58), i.h);
    try testing.expectEqual([2]f32{ 10, 0 }, .{ (try l.rectOf("j")).x - i.x, (try l.rectOf("j")).y - i.y });
    try testing.expectEqual(@as(f32, 24), (try l.rectOf("k")).y - i.y);
    try testing.expect((try l.rectOf("m")).h < 25);
    try testing.expectApproxEqAbs((try l.rectOf("o")).w + 40, (try l.rectOf("n")).w, 0.01);
    // The border runs beside the legend, not behind it.
    var s = try l.paint();
    defer s.deinit(testing.allocator);
    const y: usize = @intFromFloat(i.y);
    try testing.expectEqual(@as(u24, 0xff0000), at(&s, 6, y + 12));
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 12, y + 2));
    try testing.expectEqual(@as(u24, 0xffffff), at(&s, 6, y + 2));
    try testing.expectEqual(@as(u24, 0xff0000), at(&s, 200, y + 12));
    try testing.expectEqual(0, count(&s, 13, y + 7, 20, 1, 0xff0000));
}

test "the window knows elements by name, after everything of its own" {
    const p = try Page.open("<!doctype html><p id=one>1</p><i id=two></i><b id=two></b><form name=f></form><p name=no></p><p id=alert></p><p id=addEventListener></p>", false);
    defer p.close();
    try p.run("[one.textContent, two.length, two[1].localName, f.localName, typeof no, typeof alert, typeof addEventListener, 'one' in window, Object.keys(window).includes('one'), window.hasOwnProperty('one')].join()", "1,2,b,form,undefined,function,function,true,false,false");
    try p.run("one = 5; var two = 6; [one, two, delete window.one, one.textContent].join()", "5,6,true,1");
    try p.run("var r = []; name = 7; r.push(name === '7'); event = 'e'; document.addEventListener('x', () => r.push(event)); document.dispatchEvent(new Event('x')); origin = 'o'; r.push(origin, document.defaultView.parent === window); r.join()", "true,e,o,true");
}

test "events: stopped beforehand, sent again from a click, and made the old way" {
    const p = try Page.open("<!doctype html><div id=d><input type=checkbox id=c></div>", false);
    defer p.close();
    try p.run("var o = [], e = new Event('a', { bubbles: true }); for (const t of [window, d]) for (const x of [true, false]) t.addEventListener('a', () => o.push(x), x); e.stopPropagation(); d.dispatchEvent(e); o.push('-'); d.dispatchEvent(e); o.join()", "-,true,true,false,false");
    try p.run("o = []; e = new MouseEvent('click', { cancelable: true }); c.onchange = () => { o.push(e.eventPhase, e.currentTarget, e.composedPath().length); d.onclick = () => o.push('again'); d.dispatchEvent(e) }; c.dispatchEvent(e); o.join()", "0,,0,again");
    try p.run("c.onchange = null; c.checked = false; c.disabled = true; c.click(); var was = c.checked; c.dispatchEvent(new MouseEvent('click')); [was, c.checked].join()", "false,true");
    try p.run("e = document.createEvent('MouseEvents'); e.initMouseEvent('m', true, true, window, 1, 2, 3, 4, 5, true, false, true, false, 2, d); [e.type, e.bubbles, e.view === window, e.detail, e.clientY, e.ctrlKey, e.altKey, e.shiftKey, e.button, e.relatedTarget.id].join()", "m,true,true,1,5,true,false,true,2,d");
    try p.run("var k = document.createEvent('KeyboardEvent'); k.initKeyboardEvent('k', false, false, null, 'x', 1, false, true); try { new UIEvent('x', { view: 7 }) } catch (x) { o = x.name } [k.key, k.altKey, k.view, o, Object.getOwnPropertyNames(k).join(), k.isTrusted, k.timeStamp <= performance.now()].join()", "x,true,,TypeError,isTrusted,false,true");
    try p.run("d.onwebkitanimationend = () => o = 'end'; d.dispatchEvent(new Event('webkitAnimationEnd')); [o, d.onanimationend].join()", "end,");
}

test "collections: names, expandos, and the same object each time" {
    const p = try Page.open("<!doctype html><table id=t><tr id=r name=x><td>1</table><a id=l rel='a b' href=#>1</a>", true);
    defer p.close();
    try p.run("var h = document.getElementsByTagName('a'); [Object.getOwnPropertyNames(h).join('+'), Object.keys(h).join('+'), h.l === l, (() => { 'use strict'; try { h.l = 1 } catch (e) { return e.name } })(), delete h.l].join()", "0+l,0,true,TypeError,false");
    try p.run("h.later = 1; l.id = 'later'; var s = [h.later]; delete h.later; s.push(h.later === document.links[0]); s.join()", "1,true");
    try p.run("[t.rows === t.rows, r.cells === r.cells, t.tBodies === t.tBodies, document.links === document.links, Object.getOwnPropertyNames(r.attributes).join('+')].join()", "true,true,true,true,0+1+id+name");
    try p.run("var a = document.links[0]; [a.relList.contains('b'), a.relList === a.relList, document.createElement('link').relList.supports('modulepreload'), a.rel].join()", "true,true,true,a b");
    try p.run("with (document.body) { var q = typeof remove } [q, Element.prototype[Symbol.unscopables].before, Node.prototype[Symbol.unscopables]].join()", "undefined,true,");
}

test "namespaces of attributes, and what nodes look up" {
    const p = try Page.open("<!doctype html><p id=p>x</p>", true);
    defer p.close();
    try p.run("p.setAttributeNS('urn:x', 'k:a', '1'); p.setAttribute('a', '2'); p.setAttributeNS('urn:x', 'z:a', '3'); [p.getAttribute('k:a'), p.getAttribute('a'), p.getAttributeNS('urn:x', 'a'), p.attributes[1].prefix, p.attributes[1].namespaceURI, p.outerHTML, p.cloneNode().getAttribute('k:a')].join()", "3,2,3,k,urn:x,<p id=\"p\" k:a=\"3\" a=\"2\">x</p>,3");
    try p.run("['x:', ':x', 'xml:x', 'xmlns'].map(n => { try { p.setAttributeNS('u', n, '') } catch (e) { return e.name } }).join()", "InvalidCharacterError,InvalidCharacterError,NamespaceError,NamespaceError");
    try p.run("var e = document.createElementNS('urn:e', 'e:x'), f = document.createElement('i'); e.append(f); e.setAttributeNS('http://www.w3.org/2000/xmlns/', 'xmlns:q', 'urn:q'); [e.lookupNamespaceURI('e'), f.lookupNamespaceURI('q'), f.lookupPrefix('urn:q'), f.isDefaultNamespace('http://www.w3.org/1999/xhtml'), document.lookupNamespaceURI(null), e.lookupPrefix('no'), document.doctype.lookupPrefix('x')].join()", "urn:e,urn:q,q,true,http://www.w3.org/1999/xhtml,,");
}

test "every node knows its document" {
    const p = try Page.open("<!doctype html><p id=p>x</p>", true);
    defer p.close();
    try p.run("var o = document.implementation.createHTMLDocument('t'), n = o.createElement('i'), c = o.body, x = new Document(); var r = [n.ownerDocument === o, n.appendChild(document.createTextNode('')).ownerDocument === o, (c.remove(), c.ownerDocument === o), p.ownerDocument === document]; document.body.append(n); r.push(n.ownerDocument === document); n.remove(); r.push(n.ownerDocument === document, document.importNode(c).ownerDocument === document, document.adoptNode(c).ownerDocument === document); r.join()", "true,true,true,true,true,true,true,true");
    try p.run("[o.baseURI, p.baseURI === document.URL, o.location, o.implementation === document.implementation, o.implementation.createDocumentType('a', '', '').ownerDocument === o, x.contentType, x.createElement('Ab').localName, x.createCDATASection('d').nodeType, document.cloneNode(true).body.firstChild.id].join()", "about:blank,true,,false,true,application/xml,Ab,4,p");
    try p.run("var w = o.createElement('b'); o = c = n = x = null; for (let i = 0; i < 300; i++) document.implementation.createHTMLDocument('y'.repeat(9000)); [w.ownerDocument.title, w.ownerDocument.defaultView].join()", "t,");
}

test "a node iterator steps aside when its node goes" {
    const p = try Page.open("<!doctype html><div id=d><a><b></b></a><i></i></div>", true);
    defer p.close();
    try p.run("var i = document.createNodeIterator(d, 1); i.nextNode(); i.nextNode(); i.nextNode(); var s = [i.referenceNode.localName]; d.firstChild.remove(); s.push(i.referenceNode.localName, i.pointerBeforeReferenceNode, i.nextNode().localName); i.previousNode(); d.firstChild.remove(); s.push(i.referenceNode.localName, i.pointerBeforeReferenceNode); s.join()", "b,div,false,i,div,false");
}

test "a signal that aborts by itself" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script>const s = AbortSignal.timeout(0); s.onabort = () => log(s.aborted, s.reason.name); log(s.aborted); for (const x of [-1, 1 / 0, 'a']) try { AbortSignal.timeout(x) } catch (e) { log(e.name) }</script>
    , &.{});
    defer l.close();
    try l.expect("false|TypeError|TypeError|TypeError|true TimeoutError|");
}

test "style rules see what controls hold and what scripts have defined" {
    const p = try Page.open("<!doctype html><form id=f><input id=a required placeholder=x><input id=n type=number max=5 value=9><textarea id=t readonly>1</textarea></form><x-a id=x></x-a><dialog id=g></dialog>", true);
    defer p.close();
    try p.run("var q = s => [...document.querySelectorAll(s)].filter(e => e.id).map(e => e.id).join('+'); [q(':invalid'), q(':placeholder-shown'), q('#f :read-only'), q('input:read-write'), q(':not(:defined)'), q(':out-of-range'), q(':modal')].join()", "f+a+n,a,t,a+n,x,n,");
    try p.run("a.value = 'v'; n.value = 2; customElements.define('x-a', class extends HTMLElement {}); g.showModal(); [q(':invalid'), q('#f:valid'), q(':placeholder-shown'), q(':not(:defined)'), q(':in-range'), q(':modal')].join()", ",f,,,n,g");
    try p.run("a.pattern = 'b+'; RegExp.prototype.exec = RegExp.prototype.test = () => document.body.replaceChildren(); [q('input:invalid'), document.body.children.length].join()", "a,3");
    try p.run("a.value = 'bb'; const good = a.matches(':valid'); a.pattern = 'x)(y'; [good, a.matches(':valid')].join()", "true,true");
}

test "sheets of links are read, not changed, and only from the page's own origin" {
    const l = try Live.serve("<!doctype html><link id=k rel=stylesheet href=/a.css sizes='1x1 2x2'><link id=o rel=stylesheet href=http://127.0.0.1:9/b.css><p id=p class=a>x</p>" ++ to_console ++
        \\<script>addEventListener('load', () => { const s = $('k').sheet, no = f => { try { return f() } catch (e) { return e.name } };
        \\log(s === $('k').sheet, s.cssRules.length, s.cssRules[0].selectorText, s.href, s.ownerNode.id, no(() => s.insertRule('b{}')), no(() => $('o').sheet.cssRules), document.styleSheets.length, $('k').sizes.length) }); log(document.createElement('link').sheet)</script>
    , &.{ .{ "/a.css", ".a { color: red }", "text/css" }, .{ "/b.css", ".b { color: red }", "text/css" } });
    defer l.close();
    try l.expect("null|true 1 .a http://localhost:3000/a.css k NotSupportedError SecurityError 2 2|");
}

test "text put into an empty script runs it, before a script put in with it" {
    const l = try Live.serve("<!doctype html><script id=s></script>" ++ to_console ++
        \\<script>const f = document.createDocumentFragment(), i = document.createElement('script'); i.textContent = "log('in')"; f.append("log('out')", i); $('s').append(f); $('s').append("log('late')")</script>
    , &.{});
    defer l.close();
    try l.expect("out|in|");
}

test "ranges, iterators and observers while the tree changes" {
    const p = try Page.open("<!doctype html><div id=d><a>ab</a><b></b></div>", true);
    defer p.close();
    try p.run("var r = document.createRange(), a = d.firstChild; r.setStart(a, 0); r.setEnd(a, 1); a.firstChild.splitText(1); [r.endOffset, document.implementation.createHTMLDocument().createRange().startContainer === document].join()", "2,false");
    try p.run("var i = document.createNodeIterator(d, 1, n => { if (n.localName === 'a') n.remove(); return 1 }); i.nextNode(); var got = i.nextNode(); [got.localName, i.referenceNode.localName, i.nextNode().localName].join()", "a,div,b");
    try p.run("var w = document.createTreeWalker(d, 1, n => n.localName === 'i' ? 1 : 0); d.innerHTML = '<u><i></i></u>'; [w.firstChild(), w.nextNode().localName].join()", ",i");
    try p.run("var o = new MutationObserver(() => {}), u = d.firstChild; o.observe(d, { childList: true, subtree: true }); u.remove(); u.append('x'); o.observe(d, { childList: true }); u.append('y'); o.takeRecords().length", "2");
}

test "a timer's handler that is neither a function nor a string is made a string first" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script>setTimeout({ toString() { setTimeout("log('ONE')", 100); return "log('TWO')" } }, 100); setTimeout(null, 1); setTimeout({}, 200); setTimeout([], 1)</script>
    , &.{});
    defer l.close();
    while (l.engine.wait() != null) {
        if (!l.engine.turn()) l.clock += 5;
    }
    try l.expect("ONE|TWO|Uncaught SyntaxError: Unexpected identifier 'Object' (1:9)|");
}

test "boxes in the page scroll: sizes, places, hits, events, and what is kept when content shrinks" {
    const l = try Live.open("<!doctype html><style>* { margin: 0 } #s, #h { width: 100px; height: 50px; border: 2px solid; padding: 5px; position: relative } #s { overflow: auto } #h { overflow: hidden } p { height: 40px } #far { position: absolute; left: 150px; top: 0; width: 10px; height: 10px } #fix { position: fixed; top: 3px; height: 9px } #st { position: sticky; top: 0; height: 10px }</style>" ++ to_console ++
        \\<div id=s><p id=st>s</p><p id=a>a</p><p id=b>b</p><p id=c>c</p><i id=far></i></div><div id=h><p>x</p><p id=y>y</p></div><div id=fix>f</div><div style="height: 3000px"></div>
        \\<script>const s = $('s'), h = $('h'), y = id => $(id).getBoundingClientRect().y;
        \\log(s.scrollHeight, s.scrollWidth, s.clientHeight, s.scrollTop, y('b')); s.addEventListener('scroll', e => log('scroll', e.bubbles, s.scrollTop, e.target === s)); s.addEventListener('scrollend', () => log('end'));
        \\s.scrollTop = 45; log(s.scrollTop, y('b'), y('st'), document.elementFromPoint(20, 30).id); s.scrollTo(1e6, 1e6); log(s.scrollLeft, s.scrollTop); s.scrollBy({ left: -20, top: -1 }); log(s.scrollLeft, s.scrollTop, $('far').getBoundingClientRect().x);
        \\$('y').scrollIntoView({ block: 'nearest' }); log(h.scrollTop, scrollY); h.scrollTop = 0; $('c').remove(); log(s.scrollTop); scrollTo(0, 100); log(y('fix'), $('fix').offsetTop, y('s')); document.body.scrollTop = 9;
        \\const n = document.createElement('div'); n.scrollTop = 5; log(n.scrollTop); s.style.overflow = 'visible'; log(s.scrollTop, y('a')); s.style.overflow = 'scroll'</script>
    );
    defer l.close();
    try l.expect("140 160 60 0 57|45 12 2 b|50 80|30 79 122|25 0|40|3 3 -100|0|0 -83|");
    l.engine.frame();
    l.run();
    try l.expect("scroll false 40 true|end|");
}

test "ARIA attributes as properties" {
    const p = try Page.open("<!doctype html><p id=p aria-label=x>", true);
    defer p.close();
    try p.run("const a = [p.ariaLabel, p.role, p.ariaColCount]; p.role = 'list'; p.ariaValueNow = 3; p.ariaLabel = null; p.ariaChecked = undefined; a.join() + p.outerHTML", "x,,<p id=\"p\" role=\"list\" aria-valuenow=\"3\"></p>");
}

test "custom elements: copies are upgraded at once, and a change of document is told" {
    const p = try Page.open("<!doctype html><div id=d><x-a></x-a></div><template id=t><x-a></x-a></template>", true);
    defer p.close();
    try p.run("var log = [], other = document.implementation.createHTMLDocument(); class A extends HTMLElement { constructor() { super(); log.push('new') } connectedCallback() { log.push('in') } disconnectedCallback() { log.push('out') } adoptedCallback(a, b) { log.push('to ' + (b === other)) } }; customElements.define('x-a', A); log.join()", "new,in");
    try p.run("log = []; const c = d.cloneNode(true), u = t.content.cloneNode(true), i = document.importNode(t.content, true); [log, c.firstChild instanceof A, u.firstChild instanceof A, i.firstChild instanceof A].join()", "new,new,true,false,true");
    try p.run("log = []; const x = d.firstChild; other.body.append(x); document.adoptNode(x); [log, x.ownerDocument === document].join()", "out,to true,in,out,to false,true");
    try p.run("customElements.define('x-b', HTMLElement); try { new HTMLElement } catch (e) { e.name }", "TypeError");
}

test "files are read, and object URLs lead to them until they are revoked" {
    const l = try Live.serve("<!doctype html><img id=i>" ++ to_console ++
        \\<script>const b = new Blob(['a\u00e9'], { type: 'text/plain' }), r = new FileReader(); for (const k of ['loadstart', 'load', 'loadend', 'abort']) r.addEventListener(k, () => log(k, r.readyState, r.result));
        \\r.readAsDataURL(b); try { r.readAsText(b) } catch (e) { log(e.name, r.readyState) }
        \\r.onloadend = () => { r.onloadend = null; r.readAsText(b); r.abort() };
        \\const u = URL.createObjectURL(b); log(/^blob:http:\/\/localhost:3000\/[0-9a-f-]{36}$/.test(u), new URL(u).origin);
        \\(async () => { const a = await fetch(u); log(a.status, a.headers.get('content-type'), await a.text()); URL.revokeObjectURL(u); log(await fetch(u).catch(e => e.name)) })();
        \\const g = Uint8Array.from(atob('R0lGODlhAQABAIAAAP8AAAAAACwAAAAAAQABAAACAkQBADs='), c => c.charCodeAt()); $('i').onload = () => log('img', $('i').naturalWidth); $('i').src = URL.createObjectURL(new Blob([g]))</script>
    , &.{});
    defer l.close();
    l.engine.frame();
    l.run();
    try l.expect("InvalidStateError 1|true http://localhost:3000|200 text/plain aé|TypeError|loadstart 1 null|load 2 data:text/plain;base64,YcOp|loadend 2 data:text/plain;base64,YcOp|abort 2 null|loadend 2 null|img 1|");
}

test "parts of controls without the control around them" {
    const p = try Page.open("<!doctype html><p id=p>", true);
    defer p.close();
    try p.run("const o = document.createElement('option'), g = document.createElement('optgroup'), s = document.createElement('summary'), l = document.createElement('legend'); o.selected = true; const a = [o.selected, o.index, o.form, s.tabIndex, l.form, g.disabled]; o.selected = false; g.append(o); o.selected = true; s.click(); [a, o.selected, o.index].join()", "true,0,,-1,,false,true,0");
    try p.run("const all = Object.getOwnPropertyNames(window).filter(n => /^(HTML|SVG).*Element$/.test(n)); let n = 0; for (const tag of 'a area audio base body br button canvas caption col data datalist dd del details dialog div dl dt fieldset form h1 head hr html iframe img input ins label legend li link map meta meter object ol optgroup option output p param picture pre progress q script select slot source span style summary table tbody td template textarea tfoot th thead time title tr track ul video'.split(' ')) { const e = document.createElement(tag); for (let x = e; x; x = Object.getPrototypeOf(x)) for (const k of Object.getOwnPropertyNames(x)) { try { const v = e[k]; if (typeof v !== 'function') e[k] = v; else if (!/^(click|requestSubmit|submit|replaceWith|constructor)$/.test(k)) e[k]() } catch (err) {} n++ } } n > 5000", "true");
}

test "form controls: dates, steps, limits, selections and what a copy keeps" {
    const p = try Page.open("<!doctype html><form id=f><input id=i name=q value=abc><input type=radio name=r value=1><input type=radio name=r value=2 checked></form><select id=s required><option value=''>pick<option value=''>none</select>", true);
    defer p.close();
    try p.run("const make = (type, o) => { const e = document.createElement('input'); e.type = type; for (const k in o) e[k] = o[k]; return e }; const n = make('number', { min: '0.1', step: '0.1', value: '0.2' }); n.stepUp(); const a = n.value; n.stepUp(4); n.stepDown(100); [a, n.value, n.valueAsNumber].join()", "0.3,0.1,0.1");
    try p.run("const t = make('date', { min: '2024-02-28', max: '2024-03-01', value: '2024-02-28' }); t.stepUp(); const b = [t.value, t.valueAsDate.toISOString()]; t.stepUp(9); b.push(t.value); t.value = '2023-02-29'; b.push(t.value === ''); t.valueAsDate = new Date(0); b.push(t.value, t.validity.rangeUnderflow); b.join()", "2024-02-29,2024-02-29T00:00:00.000Z,2024-03-01,true,1970-01-01,true");
    try p.run("[make('month', { value: '1971-02' }).valueAsNumber, make('week', { valueAsNumber: 0 }).value, make('time', { value: '10:00', step: '7' }).validity.stepMismatch, make('datetime-local', { value: '2020-01-02 03:04' }).value, make('range', { min: '10', max: '20', step: '4', value: '99' }).value, make('color', { value: 'RED' }).value, make('text', {}).valueAsDate, make('file', {}).files.length].join()", "13,1970-W01,true,2020-01-02T03:04,18,#ff0000,,0");
    try p.run("const e = f => { try { f(); return 'no' } catch (x) { return x.name } }; [e(() => make('text', {}).stepUp()), e(() => { make('email', {}).selectionStart = 1 }), e(() => i.setRangeText('x', 3, 1)), e(() => { i.maxLength = -1 }), e(() => i.setRangeText('x', 0, 1, 'all'))].join()", "InvalidStateError,InvalidStateError,IndexSizeError,IndexSizeError,TypeError");
    try p.run("const c = [i.selectionStart]; i.setSelectionRange(1, 2, 'backward'); c.push(i.selectionStart, i.selectionEnd, i.selectionDirection); i.setRangeText('XYZ'); c.push(i.value, i.selectionStart, i.selectionEnd); i.maxLength = 2; c.push(i.validity.tooLong); c.join()", "0,1,2,backward,aXYZc,1,4,false");
    try p.run("const old = i, k = i.cloneNode(); f.append(k); old.type = 'hidden'; [i.length, k.value, k.getAttribute('value'), old.getAttribute('value')].join()", "2,aXYZc,abc,aXYZc");
    try p.run("const l = f.elements.r; const g = [f.q.length, f.r === undefined, l.constructor.name, l.length, l.value]; l.value = '1'; g.push(l[0].checked, f.r.value, 'zzz' in f, typeof f.addEventListener); f.r = 5; g.push(f.r); g.join()", "2,false,RadioNodeList,2,2,true,1,false,function,[object RadioNodeList]");
    try p.run("const m = document.createElement('meter'); m.max = 10; m.value = 20; m.low = -5; const u = [s.validity.valueMissing]; s.selectedIndex = 1; u.push(s.validity.valueMissing, m.value, m.low, m.optimum); u.join()", "true,false,10,0,5");
}

test "blobs, their addresses and their readers hold no more than they may, and give it back" {
    const start = "<!doctype html><body><script>const big = () => new Blob([new Uint8Array(1 << 20)]);";
    const cases = [_]struct { []const u8, []const u8 }{
        // 400 MiB in all, in a page that may have 256.
        .{ "for (let i = 0; i < 400; i++) URL.revokeObjectURL(URL.createObjectURL(big())); console.log('fine')", "fine|" },
        .{ "const all = []; for (let i = 0; i < 400; i++) URL.createObjectURL(big()); console.log('too many')", "Scripts stopped: they used too much memory|" },
        .{ "const b = new Blob(['x']); try { for (;;) URL.createObjectURL(b) } catch (e) { console.log(e.name) }", "RangeError|" },
        .{ "let n = 0; const next = () => { const r = new FileReader(); r.onload = () => { if (++n < 200) next(); else console.log(r.result.byteLength) }; r.readAsArrayBuffer(big()) }; next()", "1048576|" },
        .{ "const r = new FileReader(); r.onloadstart = () => { r.abort(); r.readAsText(new Blob(['b'])) }; r.onabort = () => { r.onloadstart = null }; r.onload = () => console.log(r.result); r.readAsText(new Blob(['a']))", "b|" },
        .{ "new FileReader().readAsText(new Blob(['a'])); const u = URL.createObjectURL(new Blob(['later'])); fetch(u).then(r => r.text()).then(console.log); URL.revokeObjectURL(u); URL.revokeObjectURL(u); URL.revokeObjectURL('blob:nothing')", "later|" },
    };
    for (cases) |c| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ start, c[0], "</script>" });
        defer testing.allocator.free(html);
        const l = try Live.load(std.heap.smp_allocator, .{ .url = "http://localhost/", .bytes = html, .source = .this_computer, .task_ms = 20_000 });
        defer l.close();
        l.engine.total_limit = null;
        try l.finish();
        l.expect(c[1]) catch |e| {
            std.debug.print("{s}\n", .{c[0]});
            return e;
        };
    }
}

test "where a box was scrolled to goes with the box" {
    const l = try Live.serve("<!doctype html><style>.s { width: 50px; height: 50px; overflow: auto } .s i { display: block; height: 500px }</style><div id=d></div>" ++ to_console ++
        \\<script>const box = () => { const e = document.createElement('div'); e.className = 's'; e.innerHTML = '<i></i>'; return $('d').appendChild(e) };
        \\for (let i = 0; i < 50; i++) { const e = box(); e.scrollTop = 100 + i; e.onscroll = () => e.remove(); if (i % 2) e.remove() }
        \\const kept = $('d').children.length; requestAnimationFrame(() => requestAnimationFrame(() => log(kept, $('d').children.length)));</script>
    , &.{});
    defer l.close();
    for (0..3) |_| {
        l.engine.frame();
        l.run();
    }
    try l.expect("25 0|");
    l.engine.world.rt.enter();
    l.engine.world.rt.heap.collect();
    l.engine.world.rt.leave();
    // The numbers of the old nodes are given to new ones.
    l.engine.task({}, struct {
        fn f(_: void, w: *World) bind.Error!void {
            _ = try js.evalScript(w.rt, "log([...Array(60)].map(box).every(e => e.scrollTop === 0))");
        }
    }.f);
    _ = try l.engine.view.fresh();
    try l.expect("true|");
    try testing.expectEqual(@as(usize, 0), l.engine.page.offsets.count());
}

test "CSS.escape, CSS.supports, outerText and the stream of a blob" {
    const p = try Page.open("<!doctype html><div id=d>a<b id=b>x</b>c</div>", true);
    defer p.close();
    // CSSOM, "serialize an identifier".
    try p.run("[CSS.escape('0a'), CSS.escape('-1b'), CSS.escape('-'), CSS.escape('--a_é'), CSS.escape('a.b c'), CSS.escape('\\0\\x7f'), String(CSS)].join('|')", "\\30 a|-\\31 b|\\-|--a_é|a\\.b\\ c|\u{fffd}\\7f |[object CSS]");
    try p.run("[CSS.supports('display', 'flex'), CSS.supports('display', 'nonsense'), CSS.supports('color', 'red; width: 1px'), CSS.supports('color', 'red !important'), CSS.supports('--x', 'anything'), CSS.supports('(display: grid) and (not (display: nonsense))'), CSS.supports('display: grid'), CSS.supports('selector(:hover)'), CSS.supports('')].join()", "true,false,false,false,true,true,true,true,false");
    try p.run("const n = d.firstChild; b.outerText = '1\\n2'; const a = [d.innerHTML, d.childNodes.length, d.firstChild === n]; try { document.createElement('i').outerText = 'x' } catch (e) { a.push(e.name) } a.join()", "a1<br>2c,3,true,NoModificationAllowedError");
    try p.run("const r = new Blob(['hé']).stream().getReader(); let got; r.read().then(x => { got = x }); r instanceof ReadableStreamDefaultReader", "true");
    try p.run("[got.done, [...got.value].join(' ')].join()", "false,104 195 169");
}

test "onerror is told the file and line of wrong source and of thrown values that are no errors" {
    const l = try Live.serve("<!doctype html><script>onerror = (m, file, line) => { console.log(file, line); return true }</script>\n<script>\nlet = = 1</script>\n<script>throw 'text'</script>\n<script>\n\nreportError(5)</script>\n<script>setTimeout('{')</script>\n" ++
        "<script>addEventListener('load', () => { location.hash = 'a'; history.pushState(1, '', ''); console.log(location.hash, history.state); history.replaceState(2, ''); console.log(location.hash) })</script>", &.{});
    defer l.close();
    for (0..3) |_| {
        l.engine.frame();
        l.run();
    }
    try l.expect("http://localhost:3000/ 3|http://localhost:3000/ 4|http://localhost:3000/ 7|http://localhost:3000/ 1|push http://localhost:3000/#a|push http://localhost:3000/#a|#a 1|replace http://localhost:3000/#a|#a|");
}

test "attributes of body are the window's handlers, though no script looks at the body" {
    const l = try Live.serve("<!doctype html><script>onload = () => console.log('never')</script><body onload=\"console.log('body', this === window)\" onhashchange=\"console.log('hash')\"><script>location.hash = 'x'</script>", &.{});
    defer l.close();
    for (0..3) |_| {
        l.engine.frame();
        l.run();
    }
    try l.expect("push http://localhost:3000/#x|hash|body true|");
    // A script's own handler comes after the attribute's, and collecting the body's object changes nothing.
    const k = try Live.serve("<!doctype html><body onload=\"console.log('never')\"><script>onload = () => { document.body; console.log('script') }</script>", &.{});
    defer k.close();
    try k.expect("script|");
}

test "an inline element is as wide as the picture in it and as high as its text" {
    const l = try Live.serve("<!doctype html><style>body { margin: 0; font-size: 16px }</style><p style='margin: 0'><a id=a><img width=30 height=50 style='margin: 0 4px 0 6px'></a><span id=b>x</span></p><script>const r = a.getBoundingClientRect(), s = b.getBoundingClientRect(); console.log(r.x, r.width, r.height === s.height, r.y === s.y, r.y > 30, a.offsetWidth)</script>", &.{});
    defer l.close();
    try l.expect("0 40 true true true 40|");
}

test "clicks by scripts are not trusted, form[0], datalist options and line endings of blobs" {
    const p = try Page.open("<!doctype html><form id=f><input id=i type=checkbox><input name=n></form><datalist id=l><p><option>1<option>2</datalist>", true);
    defer p.close();
    try p.run("const a = []; for (const t of ['click', 'input', 'change']) i.addEventListener(t, e => a.push(t, e.isTrusted)); i.click(); a.join()", "click,false,input,true,change,true");
    try p.run("[f[0] === i, f[1].name, f[2], 1 in f, l.options.length].join()", "true,n,,true,2");
    try p.run("const e = o => { try { return new Blob(['a\\r\\nb\\rc\\n', '\\n'], o).size } catch (x) { return x.name } }; [e(), e({ endings: 'native' }), e({ endings: 'NATIVE' }), e(5)].join()", "8,7,TypeError,TypeError");
}

test "multipart bodies are read as they were written" {
    const p = try Page.open("<!doctype html><p>", true);
    defer p.close();
    try p.run("var got; const f = new FormData(); f.append('a\"\\n', 'é\\r\\n--'); f.append('e', ''); f.append('file', new File(['x\\0y'], 'n\"m.txt', { type: 'text/css' })); new Response(f).formData().then(g => { got = [...g].map(([k, v]) => [k, typeof v == 'string' ? v : [v.name, v.type, v.size]]) }); 1", "1");
    try p.run("JSON.stringify(got)", "[[\"a\\\"\\r\\n\",\"é\\r\\n--\"],[\"e\",\"\"],[\"file\",[\"n\\\"m.txt\",\"text/css\",3]]]");
    // RFC 7578 §4 by hand: other line order, no quotes round the boundary, an epilogue.
    try p.run("const read = (b, t) => new Response(b, { headers: { 'Content-Type': t } }).formData().then(g => { got = [...g].join('|') }, e => { got = e.name }); read('--AbC\\r\\ncontent-type: text/plain\\r\\nCONTENT-disposition: form-data; name=\"x\"\\r\\n\\r\\n1\\r\\n--AbC--\\r\\nafter', 'multipart/form-data; boundary=AbC'); 1", "1");
    try p.run("got", "x,1");
    for ([_][]const u8{ "''", "'--AbC'", "'--AbC\\r\\n\\r\\n1\\r\\n--AbC--'", "'--AbC\\r\\nContent-Disposition: form-data; name=\"x\"\\r\\n\\r\\n1'" }) |bad| {
        const s = try std.mem.concat(testing.allocator, u8, &.{ "read(", bad, ", 'multipart/form-data; boundary=AbC'); 1" });
        defer testing.allocator.free(s);
        try p.run(s, "1");
        try p.run("got", "TypeError");
    }
}

test "options are added, replaced and taken away by number" {
    const p = try Page.open("<!doctype html><select id=s><option>a<option selected>b</select>", true);
    defer p.close();
    try p.run("s[0].text + s.options[1].value + s.length + Object.keys(s.options).slice(0, 2) + (s.options instanceof HTMLOptionsCollection)", "ab20,1true");
    try p.run("s.options.length = 4; s[4] = new Option('e', '5'); s.options[2] = null; [s.length, s[3].value, s.selectedIndex].join()", "4,5,1");
    try p.run("s.options.add(new Option('z'), 0); s.options.remove(1); [...s.options].map(o => o.text).join()", "z,b,,e");
    try p.run("s.options.selectedIndex = 3; s.value", "5");
    try p.run("s.options.length = 1e6; s.length", "4");
    try p.run("try { s[0] = 1 } catch (e) { e.name }", "TypeError");
    try p.run("try { s.add(document.body) } catch (e) { e.name }", "TypeError");
    try p.run("try { s.add(new Option, document.body) } catch (e) { e.name }", "NotFoundError");
    try p.run("s.selectedOptions === s.selectedOptions", "true");
}

test "one option and one radio button are chosen however they come" {
    const p = try Page.open("<!doctype html><select id=s><option>a<option selected>b</select><form id=f><input type=radio name=r checked id=r1></form>", true);
    defer p.close();
    try p.run("s.prepend(new Option('n', 'n', false, true)); s.value + s.selectedOptions.length", "n1");
    try p.run("s[2].setAttribute('selected', ''); s.value", "n");
    try p.run("s[1].setAttribute('selected', ''); s.value", "a");
    try p.run("s.selectedIndex = -1; const v = s.value; s.append(new Option('x')); v + '|' + s.value", "|n");
    try p.run("s.multiple = true; s[1].selected = s[2].selected = true; s.multiple = false; s.selectedOptions.length", "1");
    try p.run("const d = document.createElement('div'); d.innerHTML = '<input type=radio name=r checked>'; f.append(d); r1.checked", "false");
    try p.run("r1.checked = true; const o = document.createElement('input'); o.name = 'q'; o.type = 'radio'; o.checked = true; f.append(o); o.name = 'r'; r1.checked", "false");
    try p.run("const w = document.createElement('div'); s.append(w); w.append(new Option('deep', 'deep', false, true)); s.value", "deep");
}

test "a control in a table belongs to the form it was written in" {
    const l = try Live.open(
        \\<!doctype html><table><form id=f><tr><td><input name=a id=a value=1><button id=b>x</button></td></tr></form></table><script>
        \\console.log(a.form === f, f.contains(a), f.elements.length, f.a === a, String(new URLSearchParams(new FormData(f))));
        \\const g = f; g.remove(); console.log(a.form, b.form); document.body.append(g); console.log(a.form);
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("true false 2 true a=1|null null|null|", try l.plain());
}

test "output keeps the text that reset brings back" {
    const p = try Page.open("<!doctype html><form id=f><output id=o>one</output><button id=b command=show-modal>x</button></form>", true);
    defer p.close();
    try p.run("o.value = 'two'; o.defaultValue + o.value", "onetwo");
    try p.run("f.reset(); o.value", "one");
    try p.run("b.type", "button");
    try p.run("o.setCustomValidity('a\\r\\nb'); o.validationMessage.length", "0");
}

test "a pattern that the flag v refuses is ignored" {
    const p = try Page.open("<!doctype html><input id=a pattern='[(]' value=x><input id=b pattern='[a-c]+' value=x><input id=c pattern='[a-]' value=x>", true);
    defer p.close();
    try p.run("[a, b, c].map(x => x.validity.patternMismatch).join()", "false,true,false");
}

test "a buffer that grows while it is copied, with a view on the new part" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\for (const make of [b => new Uint8Array(b, 8, 4), b => new Uint8Array(b, 8), b => new DataView(b, 8, 4)]) {
        \\  const b = new ArrayBuffer(8, { maxByteLength: 64 });
        \\  const c = structuredClone({ b, get v() { b.resize(64); return make(b) } });
        \\  const n = () => { try { return c.v.byteLength } catch (e) { return e.name } };
        \\  const before = n(); try { c.v instanceof DataView ? c.v.setUint8(0, 1) : c.v[0] = 1 } catch (e) {}
        \\  const bytes = [...new Uint8Array(c.b)].join(''); c.b.resize(16); console.log(c.b.maxByteLength, bytes, before, n());
        \\}
        \\const b = new ArrayBuffer(8, { maxByteLength: 64 }), v = new Uint8Array(b, 4, 4); b.resize(4); try { structuredClone(v) } catch (e) { console.log(e.name) }</script>
    );
    defer l.close();
    try l.expect("64 00000000 0 4|64 00000000 0 8|64 00000000 0 4|DataCloneError|");
}

test "buffers and ports are handed over, and only once" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\const why = f => { try { f(); return 'ok'; } catch (e) { return e.name; } };
        \\const b = new Uint8Array([1, 2, 3]).buffer, v = new Uint8Array(b);
        \\const c = structuredClone({ b, v }, { transfer: [b] });
        \\console.log(b.byteLength, v.length, c.b.byteLength, c.v[2], c.v.buffer === c.b);
        \\console.log(why(() => structuredClone(1, { transfer: [b] })), why(() => structuredClone(1, { transfer: [{}] })), why(() => structuredClone(1, { transfer: null })));
        \\const n = new ArrayBuffer(4); console.log(why(() => structuredClone(1, { transfer: [n, n] })), why(() => structuredClone(() => 1, { transfer: [n] })), n.byteLength);
        \\const m = new MessageChannel(), k = new MessageChannel();
        \\console.log(why(() => m.port1.postMessage(1, [m.port1])));
        \\k.port1.postMessage('early');
        \\m.port2.onmessage = e => { const p = e.ports[0]; console.log(e.data, e.ports.length, p === k.port2, Object.isFrozen(e.ports)); p.onmessage = x => { console.log(x.data, x.ports.length); p.close(); }; };
        \\m.port1.postMessage('port', [k.port2]);
        \\console.log(why(() => m.port1.postMessage(1, [k.port2])));
        \\</script>
    );
    defer l.close();
    l.run();
    try testing.expectEqualStrings("0 0 3 3 true|DataCloneError DataCloneError TypeError|DataCloneError DataCloneError 4|DataCloneError|DataCloneError|port 1 false true|early 0|", try l.plain());
}

test "a broadcast reaches the others of its name until they are closed" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\const [a, b, c, d] = ['x', 'x', 'y', 'x'].map(n => new BroadcastChannel(n));
        \\for (const [n, x] of Object.entries({ a, b, c, d })) x.onmessage = e => console.log(n, e.data.v, e.origin);
        \\a.postMessage({ v: 1 }); d.close();
        \\try { d.postMessage(1); } catch (e) { console.log(e.name); }
        \\</script>
    );
    defer l.close();
    l.run();
    try testing.expectEqualStrings("InvalidStateError|b 1 http://localhost:3000|", try l.plain());
}

test "a request without CORS takes safe headers only, and a stream is sent by nobody" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\const why = f => { try { f(); return 'ok'; } catch (e) { return e.name; } };
        \\const r = new Request('/', { mode: 'no-cors', headers: { accept: 'a', 'x-a': '1', 'content-type': 'application/json' } });
        \\r.headers.append('accept', 'b'.repeat(126)); r.headers.set('range', 'bytes=0-');
        \\console.log([...r.headers].join(';'));
        \\console.log(why(() => new Request('/', { mode: 'no-cors', method: 'PUT' })), why(() => new Request('/', { window: 1 })), why(() => new Request('/', { method: 'POST', body: new ReadableStream })));
        \\const h = new Request('/').headers; h.set('x-http-method-override', 'GET, trace'); h.set('x-method-override', '",TRACE,"'); console.log([...h].join(';'));
        \\console.log(why(() => new Headers({ [Symbol.iterator]: undefined, 'é\u0100': 1 })), why(() => new Response('', { statusText: '\u0100' })), why(() => Response.error().headers.set('a', 'b')));
        \\const s = new Request('/', { method: 'POST', duplex: 'half', body: new ReadableStream({ start(c) { c.enqueue(new Uint8Array([104, 105])); c.close(); } }) });
        \\const t = s.clone(); Promise.all([s.text(), t.text()]).then(x => console.log(x.join()));
        \\fetch(new Request('/', { method: 'POST', duplex: 'half', body: new ReadableStream })).catch(e => console.log(e.name));
        \\</script>
    );
    defer l.close();
    l.run();
    const out = try l.plain();
    try testing.expect(std.mem.startsWith(u8, out, "accept,a|TypeError TypeError TypeError|x-method-override,\",TRACE,\"|TypeError TypeError TypeError|"));
    try testing.expect(std.mem.indexOf(u8, out, "hi,hi|") != null);
    try testing.expectEqual(@as(usize, 0), l.asked.items.len);
}

test "attribute handlers are compiled when first needed, and see their form and document" {
    const l = try Live.open(
        \\<!doctype html><form id=f name=ff><input id=i name=one value=v onclick="console.log(value, one === this, ff === form, typeof event)"></form><p id=bad onclick="{">
        \\<script>
        \\const $ = i => document.getElementById(i); addEventListener('error', e => { console.log('error', e.error.name); e.preventDefault(); });
        \\console.log('before'); $('i').click();
        \\console.log($('bad').onclick, $('bad').onclick);
        \\const other = document.implementation.createHTMLDocument(); other.body.innerHTML = '<p onclick="console.log(9)">'; other.querySelector('p').click();
        \\const t = document.createElement('template'); t.innerHTML = '<b>'; console.log(t.content.ownerDocument === document, t.content.ownerDocument.defaultView);
        \\</script>
    );
    defer l.close();
    l.run();
    try testing.expectEqualStrings("before|v true true object|error SyntaxError|null null|false null|", try l.plain());
}

test "a rejection dealt with late is told once" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\onunhandledrejection = e => { console.log('un', e.reason); e.preventDefault(); setTimeout(() => e.promise.catch(() => {}), 5); };
        \\onrejectionhandled = e => console.log('late', e.reason);
        \\Promise.reject(7); Promise.reject(8).catch(() => {});
        \\</script>
    );
    defer l.close();
    l.pass(40);
    try testing.expectEqualStrings("un 7|late 7|", try l.plain());
}

test "the entry list of a form: its event, files, pictures and hard lines" {
    const l = try Live.open(
        \\<!doctype html><form id=f><input name=a value=1><input type=file name=up><textarea name=t wrap=hard cols=5>one two three</textarea></form>
        \\<script>
        \\const f = document.getElementById('f'), why = g => { try { g(); return 'ok'; } catch (e) { return e.name; } };
        \\f.addEventListener('formdata', e => { console.log(e.bubbles, e.formData.has('a')); e.formData.append('more', 'x'); });
        \\const d = new FormData(f), up = d.get('up');
        \\console.log(d.get('a'), d.get('more'), up instanceof File, up.name === '', up.size, up.type, JSON.stringify(d.get('t')));
        \\console.log(why(() => new FormData(f, document.createElement('input'))), why(() => new FormData(f, document.createElement('button'))));
        \\const x = new DataTransfer(); x.items.add(new File(['hi'], 'n.txt', { type: 'text/plain' })); x.setData('text', 'T');
        \\const u = f.querySelector('[type=file]'); u.files = x.files;
        \\console.log(u.files.length, u.files[0].name, u.value, new FormData(f).get('up').name, x.getData('text/plain'), x.types.join());
        \\console.log(why(() => { u.files = [1]; }), u.files.length, why(() => { u.value = 'C:/x'; })); f.reset(); console.log(u.files.length, u.value === '');
        \\</script>
    );
    defer l.close();
    l.pass(40);
    try testing.expectEqualStrings(
        "true true|1 x true true 0 application/octet-stream \"one \\ntwo \\nthree\"|TypeError NotFoundError|true true|1 n.txt C:\\fakepath\\n.txt n.txt T text/plain,Files|TypeError 1 InvalidStateError|0 true|",
        try l.plain(),
    );
}

test "a label hands the focus on, and a disabled control loses it" {
    const l = try Live.open(
        \\<!doctype html><label id=l for=i>x</label><fieldset id=s><input id=i></fieldset><script>
        \\const $ = i => document.getElementById(i); $('l').focus(); console.log(document.activeElement.id);
        \\$('s').disabled = true; requestAnimationFrame(() => setTimeout(() => console.log(document.activeElement.tagName)));
        \\</script>
    );
    defer l.close();
    l.pass(40);
    try testing.expectEqualStrings("i|BODY|", try l.plain());
}

test "what observers hand out is frozen and stays the same" {
    const l = try Live.open(
        \\<!doctype html><p id=p style="width:9px;height:9px"><script>
        \\const o = new IntersectionObserver(() => {}, { threshold: [1, 0] }); console.log(o.thresholds === o.thresholds, Object.isFrozen(o.thresholds), o.thresholds.join());
        \\new ResizeObserver(([e], r) => { console.log(e.contentBoxSize === e.contentBoxSize, Object.isFrozen(e.contentBoxSize), e.contentBoxSize[0].inlineSize); r.disconnect(); }).observe(document.getElementById('p'));
        \\</script>
    );
    defer l.close();
    l.pass(40);
    try testing.expectEqualStrings("true true 0,1|true true 9|", try l.plain());
}

test "data: addresses answer a request without the network" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\const x = new XMLHttpRequest; x.open('GET', 'data:text/html,<p id=q>hi'); x.responseType = 'document';
        \\x.onload = () => { console.log(x.status, x.response.getElementById('q').textContent, x.response !== document); try { x.responseText; } catch (e) { console.log(e.name); } };
        \\x.send();
        \\</script>
    );
    defer l.close();
    l.pass(40);
    try testing.expectEqualStrings("200 hi true|InvalidStateError|", try l.plain());
    try testing.expectEqual(@as(usize, 0), l.asked.items.len);
}

test "bodies: types as the standard writes them, HEAD without one, and reads no page can bend" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\(async () => {
        \\  const say = (...a) => console.log(...a);
        \\  const b = await new Response('x', { headers: [['Content-Type', 'Text/Plain; A=B, x']] }).blob(); say(b.type);
        \\  const f = '--q\r\nContent-Disposition: form-data;name="n";filename="name=.txt"\r\n\r\nv\r\n--q--\r\n';
        \\  const d = await new Response(f, { headers: { 'Content-Type': 'multipart/form-data; boundary="q"' } }).formData(); say(d.get('n').name, await d.get('n').text());
        \\  const h = await fetch('data:text/html;charset=x,abc', { method: 'HEAD' }); say(h.status, h.body, h.headers.get('content-type'), (await h.text()).length);
        \\  say((await fetch('data:;base64,YQ==')).headers.get('content-type'), (await fetch('data:x,a')).headers.get('content-type'));
        \\  const v = structuredClone(new DataView(new ArrayBuffer(16), 2, 8)); say(v instanceof DataView, v.byteOffset, v.byteLength);
        \\  Object.prototype.then = function (r) { delete Object.prototype.then; r({ done: false, value: new Uint8Array([98]) }); };
        \\  const s = new ReadableStream({ start(c) { c.enqueue(new Uint8Array([97])); c.close(); } });
        \\  say(await new Response(s).text());
        \\  delete Object.prototype.then;
        \\})().catch((e) => console.log(e.name, e.message));
        \\</script>
    );
    defer l.close();
    l.pass(40);
    try testing.expectEqualStrings("text/plain;a=B|name=.txt v|200 null text/html;charset=x 0|text/plain;charset=US-ASCII text/plain;charset=US-ASCII|true 2 8|a|", try l.plain());
}

test "what a script says about credentials reaches the host" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\fetch('/a'); fetch('/b', { credentials: 'include' }); fetch('/c', { credentials: 'omit' });
        \\const x = new XMLHttpRequest; x.open('GET', '/d'); x.withCredentials = true; x.send();
        \\</script>
    );
    defer l.close();
    const T = @FieldType(host.Request, "credentials");
    for ([_]T{ .same_origin, .include, .omit, .include }, l.asked.items) |want, got| try testing.expectEqual(want, got.request.credentials);
}

test "window.stop ends what the page asked for, and listeners for an upload ask first" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\fetch('/a').catch((e) => console.log(e.name));
        \\const x = new XMLHttpRequest; x.open('POST', '/b'); x.onabort = () => console.log('abort', x.readyState); x.upload.onloadend = () => {};
        \\x.setRequestHeader('Content-Type', 'text/plain; Charset=latin1'); x.send('hi');
        \\try { x.withCredentials = true; } catch (e) { console.log(e.name); }
        \\const y = new XMLHttpRequest; y.open('POST', '/c'); y.send('hi');
        \\setTimeout(() => stop(), 50);
        \\</script>
    );
    defer l.close();
    try testing.expectEqual(@as(usize, 3), l.asked.items.len);
    for ([_]bool{ false, true, false }, l.asked.items) |want, got| try testing.expectEqual(want, got.request.ask_first);
    try testing.expectEqualStrings("text/plain;charset=UTF-8", l.asked.items[1].request.headers[0].value);
    l.pass(100);
    try testing.expectEqualStrings("InvalidStateError|cancelled|cancelled|cancelled|AbortError|abort 4|", try l.plain());
    try testing.expectEqual(@as(usize, 0), l.asked.items.len);
}

test "custom elements hear of a document a script made, but are upgraded only in the page's own" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\const seen = [];
        \\customElements.define('x-a', class extends HTMLElement { constructor() { super(); seen.push('new'); } connectedCallback() { seen.push('in'); } disconnectedCallback() { seen.push('out'); } });
        \\const d = document.implementation.createHTMLDocument(''), e = document.createElement('x-a');
        \\d.body.append(e); seen.push(e.isConnected); e.remove(); seen.push(e.isConnected);
        \\d.body.innerHTML = '<x-a></x-a>'; seen.push(d.body.firstChild instanceof HTMLUnknownElement || d.body.firstChild.constructor === HTMLElement);
        \\document.documentElement.append(d.body.firstChild); console.log(seen.join());
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("new,in,true,out,false,true,new,in|", try l.plain());
}

test "an empty link and a picture button without a file can have the focus, hidden ones cannot" {
    const l = try Live.open(
        \\<!doctype html><a id=a href="/x"></a><input id=b type=image><div style="display:none"><a id=c href="/x">c</a></div><a id=d href="/x" style="visibility:hidden">d</a><script>
        \\for (const id of ['a', 'b', 'c', 'd']) { document.activeElement.blur(); document.getElementById(id).focus(); console.log(document.activeElement.id || document.activeElement.localName); }
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("a|b|body|body|", try l.plain());
}

test "a document is sent as its text" {
    const l = try Live.open(
        \\<!doctype html><script>const d = document.implementation.createHTMLDocument('t'); d.body.textContent = 'é'; const x = new XMLHttpRequest; x.open('POST', '/'); x.send(d);</script>
    );
    defer l.close();
    const r = l.asked.items[0].request;
    try testing.expectEqualStrings("<!DOCTYPE html><html><head><title>t</title></head><body>é</body></html>", r.body.?);
    try testing.expectEqualStrings("text/html;charset=UTF-8", r.headers[0].value);
}

test "attribute nodes with another prefix, handlers written again, and other corners of the web-platform-tests" {
    const l = try Live.open(
        \\<!doctype html><p id=p>abc <br>def</p><pre id=q>x </pre><script>
        \\const e = document.createElement('div'); e.setAttributeNS('urn:x', 'p:id', '1');
        \\const a = document.createAttributeNS('urn:x', 'q:id'); a.value = '2'; e.setAttributeNodeNS(a);
        \\console.log(e.getAttribute('p:id'), e.getAttribute('q:id'), e.attributes.length, a.ownerElement === e);
        \\e.setAttribute('onclick', 'n++'); globalThis.n = 0; e.click(); e.onclick = null; e.click(); e.setAttribute('onclick', 'n++'); e.click(); console.log(n);
        \\console.log(JSON.stringify([p.innerText, q.innerText]));
        \\try { location.toString.call({}); } catch (x) { console.log(x.name); }
        \\const t = document.createElement('textarea'); t.textContent = 'foobar'; t.selectionStart = 3; t.firstChild.remove(); t.append('foobar'); console.log(t.selectionStart, t.selectionEnd);
        \\const u = new URL('foo:/a/b'); u.pathname = ''; const f = new URL('file://y/'); f.host = 'x:1'; console.log(u.href, f.href);
        \\const c = new MessageChannel; c.port1.close(); try { new MessageChannel().port1.postMessage(null, [c.port1]); } catch (x) { console.log(x.name); }
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("null 2 1 true|2|[\"abc\\ndef\",\"x \"]|TypeError|0 0|foo:/ file://y/|DataCloneError|", try l.plain());
}

test "a fetch aborted after its answer came gives no body any more, and a request has a signal of its own" {
    const l = try Live.serve("<!doctype html>" ++
        \\<script>(async () => {
        \\  const c = new AbortController(), q = new Request('/a', { signal: c.signal });
        \\  console.log(q.signal !== c.signal, q.signal === q.signal, q.clone().signal !== q.signal);
        \\  const r = await fetch(q), s = await fetch('/a', { signal: c.signal }), t = await fetch('/a', { signal: c.signal });
        \\  const b = s.body.getReader(); const whole = await t.text(); c.abort('why');
        \\  console.log(q.signal.aborted, whole, await r.text().catch((e) => 'no: ' + e), await b.read().catch((e) => 'no: ' + e));
        \\})()</script>
    , &.{.{ "/a", "abc", "text/plain" }});
    defer l.close();
    try l.expect("true true true|true abc no: why no: why|");
}

test "a file that did not come is asked for again, and what a script file imports is relative to it" {
    const l = try Live.open("<!doctype html><script>globalThis.r = []</script><script src=/js/a.js></script>");
    defer l.close();
    try testing.expectEqualStrings("http://localhost:3000/js/a.js", l.asked.items[0].request.url);
    const kind: []const host.Header = &.{.{ .name = "Content-Type", .value = "text/javascript" }};
    const go = "globalThis.go = () => import('./b.js').then((m) => console.log('came', m.default, m.at), (e) => console.log(e.name, r.push(e), r[0] === r[1])); go(); go(); setTimeout(go, 1000)";
    try l.engine.answer(l.asked.items[0].request.id, &.{ .status = 200, .url = "http://localhost:3000/lib/a.js", .redirected = true, .headers = kind, .body = go });
    l.run();
    try testing.expectEqual(2, l.asked.items.len);
    try testing.expectEqualStrings("http://localhost:3000/lib/b.js", l.asked.items[1].request.url);
    try l.engine.answer(l.asked.items[1].request.id, &.{ .status = 503, .url = "http://localhost:3000/lib/b.js" });
    l.run();
    try testing.expectEqual(2, l.asked.items.len);
    l.pass(1000);
    try testing.expectEqual(3, l.asked.items.len);
    try l.engine.answer(l.asked.items[2].request.id, &.{ .status = 200, .url = "http://localhost:3000/v2/b.js", .redirected = true, .headers = kind, .body = "export default 1; export const at = import.meta.url" });
    l.run();
    try testing.expect(std.mem.endsWith(u8, try l.plain(), "TypeError 1 false|TypeError 2 false|came 1 http://localhost:3000/v2/b.js|"));
}

test "scripts wait for what a sheet imports" {
    const l = try Live.serve("<!doctype html><link rel=stylesheet href=/a.css onload=\"console.log('loaded', getComputedStyle(p).position)\"><p id=p>" ++
        "<script src=/x.js></script><style media=print>@import '/never.css'</style><style>@import '/gone.css'</style><script>console.log('inline')</script>", &.{
        .{ "/a.css", "@import '/b.css'", "text/css" },
        .{ "/b.css", "@import '/c.css'", "text/css" },
        .{ "/c.css", "p { position: fixed }", "text/css" },
        .{ "/x.js", "console.log(getComputedStyle(p).position)", "text/javascript" },
    });
    defer l.close();
    const s = try l.plain();
    try testing.expect(std.mem.indexOf(u8, s, "loaded fixed|") != null and std.mem.indexOf(u8, s, "fixed|inline|") != null);
}

test "the window has its members itself, and only form controls see a form's names in handlers" {
    const l = try Live.open(
        \\<!doctype html><form id=f><input id=i onclick="console.log(typeof elements)"><div id=d onclick="console.log(typeof elements)"></div></form><script>
        \\console.log(['fetch', 'onclick', 'innerWidth', 'onpageswap'].every((n) => Object.hasOwn(window, n)), Object.getOwnPropertyDescriptor(window, 'top').configurable);
        \\i.click(); d.click();
        \\const o = document.implementation.createHTMLDocument(''); o.write('<p id=never>');
        \\</script><script>var innerWidth = 7, screen = 8, top = 9; var history = 1; console.log(innerWidth, screen, top === window, typeof history, document.getElementById('never'))</script>
    );
    defer l.close();
    try testing.expectEqualStrings("true false|object|undefined|document.write() ignored: only the page itself can be written to|7 8 true object null|", try l.plain());
}

test "details tell once of all that happened, and a stopped request is told of by a task" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\const d = document.createElement('details');
        \\d.ontoggle = (e) => console.log(e instanceof ToggleEvent, e.oldState, e.newState);
        \\d.open = true; d.open = false; d.open = true; d.setAttribute('open', 'again');
        \\const make = (name) => { const x = new XMLHttpRequest(); x.onabort = () => console.log('abort', name); x.open('GET', '/' + name); x.send(); return x; };
        \\const a = make('a'), b = make('b'), c = make('c');
        \\window.stop(); console.log(a.readyState);
        \\b.open('GET', '/again'); c.abort();
        \\console.log('end');
        \\</script>
    );
    defer l.close();
    l.run();
    try testing.expectEqualStrings("cancelled|cancelled|cancelled|1|abort c|end|true closed open|abort a|", try l.plain());
}

test "import() in evaluated text goes by the address of the script that evaluates it" {
    const go = "eval(`import('./m.js').then(m => log(m.default, 'e'))`); Function(`import('./m.js').then(m => log(m.default, 'f'))`)(); setTimeout(`import('./m.js').then(m => log(m.default, 't'))`); const f = eval('() => eval(\"import(`./m.js`)\")'); f().then(m => log(m.default, 'n'))";
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<base href=/inline/><script>const own = document.currentScript; document.querySelector('base').href = '/other/';
        \\eval("import('./m.js').then(m => log(m.default, 'i'))"); setTimeout("import('./m.js').then(m => log(m.default, 'u'))")</script>
        \\<script src=/classic/go.js></script><script type=module src=/module/go.js></script>
    , &.{
        .{ "/classic/go.js", "{" ++ go ++ "}", Live.js_type },
        .{ "/module/go.js", go, Live.js_type },
        .{ "/inline/m.js", "export default 'inline'", Live.js_type },
        .{ "/classic/m.js", "export default 'classic'", Live.js_type },
        .{ "/module/m.js", "export default 'module'", Live.js_type },
    });
    defer l.close();
    const s = try l.plain();
    for ([_][]const u8{ "inline i", "inline u", "classic e", "classic f", "classic t", "classic n", "module e", "module f", "module t", "module n" }) |x| if (std.mem.indexOf(u8, s, x) == null) {
        std.debug.print("'{s}' is not in {s}\n", .{ x, s });
        return error.TestUnexpectedResult;
    };
}

test "elements inside a picture have styles and can have the focus" {
    const l = try Live.open(
        \\<!doctype html><style>.k { opacity: .5 } #h { display: none }</style><svg><a id=a tabindex=0></a><g id=h><text id=t tabindex=0>x</text></g><path id=p class=k></path><text id=n>y</text></svg><script>
        \\for (const x of ['a', 't', 'n']) { document.getElementById(x).focus(); console.log(x, document.activeElement.id) } console.log(getComputedStyle(p).opacity);
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("a a|t a|n a|0.5|", try l.plain());
}

test "JSON and text modules: one object for each file, and what is refused" {
    const l = try Live.serve("<!doctype html>" ++ to_console ++
        \\<script type=module>import a from './a.json' with { type: 'json' }; import { same } from './b.js'; log(a.n, same === a, Object.isFrozen(a));
        \\const say = (n, p) => p.then((m) => log(n, m.default), (e) => log(n, e.name)); const json = { with: { type: 'json' } };
        \\await say('again', import('./a.json', json).then((m) => ({ default: m.default === a }))); await say('plain', import('./a.json')); await say('text', import('./text.json', json));
        \\await say('ld', import('./x.ld', json)); await say('bad', import('./bad.json', json)); await say('gone', import('./gone.json', json));
        \\await say('yaml', import('./a.json', { with: { type: 'yaml' } })); await say('far', import('http://localhost:3001/a.json', json)); await say('is', import('./text.json', { with: { type: 'text' } }).then((m) => ({ default: typeof m.default + m.default }))); log('end')</script>
        \\<script type=module onload="log('load')" onerror="log('error')">import './a.json' with { type: 'yaml' }</script>
        \\<script type=module onerror="log('not there')">import './gone.json' with { type: 'json' }</script>
    , &.{
        .{ "/a.json", "\xEF\xBB\xBF{\"n\": 7}", "application/json" },
        .{ "/b.js", "import a from './a.json' with { type: 'json' }; export const same = a", Live.js_type },
        .{ "/text.json", "1", "text/plain" },
        .{ "/x.ld", "[1, 2]", "application/ld+json; charset=x" },
        .{ "/bad.json", "{", "text/json" },
    });
    defer l.close();
    const s = try l.plain();
    for ([_][]const u8{ "7 true false|", "again true|", "plain TypeError|", "text TypeError|", "ld [1, 2]|", "bad SyntaxError|", "gone TypeError|", "yaml TypeError|", "far TypeError|", "is string1|", "end|", "Uncaught TypeError: \"yaml\" is not a module type", "not there|" }) |x| if (std.mem.indexOf(u8, s, x) == null) {
        std.debug.print("'{s}' is not in {s}\n", .{ x, s });
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.indexOf(u8, s, "error|") == null);
}

// ---- shadow trees -------------------------------------------------------------------------------------------

test "a shadow tree is made once, for elements that may have one, and hides when it is closed" {
    const l = try Live.open(
        \\<!doctype html><div id=a></div><section id=b></section><img id=c><x-y id=e></x-y><script>
        \\const s = a.attachShadow({ mode: 'open', delegatesFocus: true });
        \\console.log(s instanceof ShadowRoot, s instanceof DocumentFragment, String(s), a.shadowRoot === s, s.host === a, s.mode, s.slotAssignment, s.delegatesFocus, s.clonable);
        \\const t = b.attachShadow({ mode: 'closed' }); console.log(b.shadowRoot, t.mode);
        \\for (const f of [() => a.attachShadow({ mode: 'open' }), () => c.attachShadow({ mode: 'open' }), () => e.attachShadow({}), () => e.attachShadow({ mode: 'x' }), () => e.attachShadow(), () => ShadowRoot(), () => new ShadowRoot(), () => s.cloneNode()])
        \\  try { f(); console.log('no error') } catch (x) { console.log(x.name) }
        \\s.innerHTML = '<p id=in>one</p><slot></slot>';
        \\const p = s.getElementById('in');
        \\console.log(document.getElementById('in'), document.querySelector('p'), s.querySelector('p') === p, a.innerHTML, a.childNodes.length, s.innerHTML);
        \\console.log(p.isConnected, p.getRootNode() === s, p.getRootNode({ composed: true }) === document, document.contains(p), p.ownerDocument === document, s.parentNode, s.nodeType);
        \\const host = a; host.remove(); console.log(p.isConnected, p.getRootNode({ composed: true }) === host);
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("true true [object ShadowRoot] true true open named true false|null closed|" ++
        "NotSupportedError|NotSupportedError|TypeError|TypeError|TypeError|TypeError|TypeError|NotSupportedError|" ++
        "null null true  0 <p id=\"in\">one</p><slot></slot>|true true true false true null 11|false true|", try l.plain());
}

test "slots show what is assigned to them, and tell of changes once" {
    const l = try Live.open(
        \\<!doctype html><div id=h><b slot=x>B</b>text<i>I</i></div><script>
        \\const s = h.attachShadow({ mode: 'open' });
        \\s.innerHTML = '<slot name=x id=x><u>fallback</u></slot><slot id=rest></slot>';
        \\const x = s.getElementById('x'), rest = s.getElementById('rest'), b = h.querySelector('b');
        \\const names = (l) => l.map((n) => n.nodeName).join();
        \\console.log(names(x.assignedNodes()), names(rest.assignedNodes()), names(rest.assignedElements()), b.assignedSlot === x, x.name);
        \\s.addEventListener('slotchange', (e) => console.log('change', e.target.id, e.bubbles, e.composed));
        \\setTimeout(() => {
        \\  b.slot = ''; b.slot = 'none'; b.slot = '';
        \\  Promise.resolve().then(() => { console.log(names(x.assignedNodes({ flatten: true })), names(rest.assignedElements())); h.append('more'); });
        \\});
        \\</script>
    );
    defer l.close();
    l.pass(20);
    l.run();
    try testing.expectEqualStrings("B #text,I I true x|change x true false|change rest true false|change x true false|change rest true false|U B,I|change rest true false|", try l.plain());
}

test "events look the same from outside however deep they start" {
    const l = try Live.open(
        \\<!doctype html><div id=out><div id=h><span id=light>x</span></div></div><script>
        \\const s = h.attachShadow({ mode: 'open' }); s.innerHTML = '<div id=w><slot></slot><button id=b></button></div>';
        \\const c = s.getElementById('w').attachShadow; const inner = s.getElementById('b'), w = s.getElementById('w');
        \\const name = (x) => x === window ? 'window' : x === document ? 'document' : x === s ? 'root' : x.id || x.nodeName;
        \\const see = (e) => console.log(name(e.currentTarget), name(e.target), e.eventPhase, e.composedPath().map(name).join());
        \\for (const x of [inner, w, s, h, out]) x.addEventListener('t', see);
        \\inner.dispatchEvent(new Event('t', { bubbles: true }));
        \\console.log('--'); let kept; const e = new Event('t', { bubbles: true, composed: true });
        \\inner.dispatchEvent(e); console.log(name(e.target), e.currentTarget, e.composedPath().length);
        \\console.log('--'); light.dispatchEvent(new Event('t', { bubbles: true }));
        \\console.log('--'); const m = new MouseEvent('t', { bubbles: true, composed: true, relatedTarget: w }); inner.dispatchEvent(m);
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("b b 2 b,w,root|w b 3 b,w,root|root b 3 b,w,root|--|" ++
        "b b 2 b,w,root,h,out,BODY,HTML,document,window|w b 3 b,w,root,h,out,BODY,HTML,document,window|root b 3 b,w,root,h,out,BODY,HTML,document,window|" ++
        "h h 2 b,w,root,h,out,BODY,HTML,document,window|out h 3 b,w,root,h,out,BODY,HTML,document,window|h null 0|--|" ++
        "w light 3 light,SLOT,w,root,h,out,BODY,HTML,document,window|root light 3 light,SLOT,w,root,h,out,BODY,HTML,document,window|" ++
        "h light 3 light,SLOT,w,root,h,out,BODY,HTML,document,window|out light 3 light,SLOT,w,root,h,out,BODY,HTML,document,window|--|" ++
        "b b 2 b,w,root|w b 3 b,w,root|root b 3 b,w,root|", try l.plain());
}

test "closed trees are left out of the path outside of them, and clicks reach into trees" {
    const l = try Live.open(
        \\<!doctype html><style>body { margin: 0 }</style><x-b id=h></x-b><script>
        \\const s = h.attachShadow({ mode: 'closed' });
        \\s.innerHTML = '<style>button { position: absolute; left: 0; top: 0; width: 100px; height: 50px }</style><button>go</button>';
        \\const b = s.querySelector('button');
        \\b.onclick = (e) => console.log('in', e.composedPath().length, window.event === undefined);
        \\document.onclick = (e) => console.log('out', e.target.id, e.composedPath().length, window.event === e);
        \\console.log(document.elementFromPoint(10, 10).id, s.elementFromPoint(10, 10) === b);
        \\b.click(); b.focus(); console.log(document.activeElement.id, s.activeElement === b, h.matches(':focus'), h.matches(':focus-within'));
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("h true|in 7 true|out h 5 true|h true true true|", try l.plain());
}

test "rules stay in their tree, and :host, ::slotted and ::part reach out of it" {
    const l = try Live.open(
        \\<!doctype html><style>p { color: rgb(1, 1, 1) } x-a::part(p) { width: 77px } #late { height: 9px }</style>
        \\<x-a id=h class=on><p id=light>light</p></x-a><x-a id=late></x-a><script>
        \\const css = 'p { color: rgb(2, 2, 2) } :host { display: block; height: 5px } :host(.on) { width: 200px } ::slotted(p) { margin-top: 3px; color: red }';
        \\for (const x of [h, late]) x.attachShadow({ mode: 'open' }).innerHTML = `<style>${css}</style><p part=p>in</p><slot></slot>`;
        \\const of = (x, k) => getComputedStyle(x)[k], p = h.shadowRoot.querySelector('p');
        \\console.log(of(light, 'color'), of(light, 'marginTop'), of(p, 'color'), of(p, 'width'), of(h, 'width'), of(h, 'height'), of(late, 'height'));
        \\const sheet = new CSSStyleSheet(); sheet.replaceSync('p { color: rgb(3, 3, 3) }');
        \\h.shadowRoot.adoptedStyleSheets.push(sheet); console.log(of(p, 'color'), of(light, 'color'));
        \\sheet.insertRule('p { opacity: 0.5 }'); console.log(of(p, 'opacity'));
        \\h.shadowRoot.adoptedStyleSheets = []; console.log(of(p, 'color'));
        \\document.adoptedStyleSheets = [sheet]; console.log(of(light, 'color'), document.adoptedStyleSheets.length);
        \\try { document.adoptedStyleSheets = [document.styleSheets[0]] } catch (e) { console.log(e.name) }
        \\try { document.styleSheets[0].replaceSync('') } catch (e) { console.log(e.name) }
        \\sheet.replace('p { color: rgb(4, 4, 4) }').then((x) => console.log(x === sheet, of(light, 'color')));
        \\</script>
    );
    defer l.close();
    l.run();
    try testing.expectEqualStrings("rgb(1, 1, 1) 3px rgb(2, 2, 2) 77px 200px 5px 9px|rgb(3, 3, 3) rgb(1, 1, 1)|0.5|rgb(2, 2, 2)|" ++
        "rgb(3, 3, 3) 1|NotAllowedError|NotAllowedError|true rgb(4, 4, 4)|", try l.plain());
}

test "templates in the page make shadow trees, and trees are written and copied on request" {
    const l = try Live.open(
        \\<!doctype html><div id=h>light<template shadowrootmode=open shadowrootclonable shadowrootserializable><p>in</p><script>console.log('ran', document.currentScript)</script><slot></slot></template></div>
        \\<div id=second><template shadowrootmode=open></template><template shadowrootmode=open></template></div><img><template shadowrootmode=what></template><script>
        \\const s = h.shadowRoot; console.log(s !== null, s.querySelector('p').textContent, h.childNodes.length, second.children.length, second.shadowRoot !== null);
        \\s.querySelector('script').remove();
        \\console.log(h.getHTML(), h.getHTML({ serializableShadowRoots: true }));
        \\console.log(second.getHTML({ shadowRoots: [second.shadowRoot] }), h.outerHTML);
        \\const c = h.cloneNode(true); console.log(c.shadowRoot.innerHTML, second.cloneNode(true).shadowRoot);
        \\const d = document.createElement('div'); d.innerHTML = '<div><template shadowrootmode=open>x</template></div>'; console.log(d.firstChild.shadowRoot, d.firstChild.children.length);
        \\d.setHTMLUnsafe('<div><template shadowrootmode=open>x</template></div>'); console.log(d.firstChild.shadowRoot.innerHTML, d.firstChild.children.length);
        \\console.log(Document.parseHTMLUnsafe('<div><template shadowrootmode=closed></template>').querySelector('template'));
        \\const again = h.attachShadow({ mode: 'open' }); console.log(again === s, s.childNodes.length);
        \\try { h.attachShadow({ mode: 'open' }) } catch (e) { console.log(e.name) }
        \\</script>
    );
    defer l.close();
    const written = "<template shadowrootmode=\"open\" shadowrootserializable=\"\" shadowrootclonable=\"\"><p>in</p><slot></slot></template>light";
    try testing.expectEqualStrings("ran null|true in 1 1 true|light " ++ written ++ "|" ++
        "<template shadowrootmode=\"open\"></template><template shadowrootmode=\"open\"></template> <div id=\"h\">light</div>|<p>in</p><slot></slot> null|" ++
        "null 1|x 0|null|true 0|NotSupportedError|", try l.plain());
}

test "custom elements work in shadow trees, and trees are freed with their elements" {
    const l = try Live.open(
        \\<!doctype html><div id=box></div><script>
        \\customElements.define('x-in', class extends HTMLElement { connectedCallback() { console.log('in', this.isConnected) } disconnectedCallback() { console.log('out') } });
        \\customElements.define('x-out', class extends HTMLElement { constructor() { super(); this.attachShadow({ mode: 'open' }).innerHTML = '<x-in></x-in><slot></slot>' } });
        \\customElements.define('x-no', class extends HTMLElement { static disabledFeatures = ['shadow']; });
        \\try { document.createElement('x-no').attachShadow({ mode: 'open' }) } catch (e) { console.log(e.name) }
        \\box.innerHTML = '<x-out></x-out>'; box.innerHTML = '';
        \\for (let i = 0; i < 500; i++) { const d = document.createElement('div'); d.attachShadow({ mode: 'open' }).innerHTML = '<p><slot name=a></slot></p>'; d.innerHTML = '<b slot=a></b>'; }
        \\console.log('end');
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("NotSupportedError|in true|out|end|", try l.plain());
    l.engine.world.rt.heap.collect();
    try testing.expect(l.engine.page.doc.alive < 100);
    try testing.expect(l.engine.page.doc.shadows.count() == 0);
}

test "a tree that is taken apart while it is being shown costs only itself" {
    const l = try Live.open(
        \\<!doctype html><div id=h><b id=b>x</b></div><script>
        \\const s = h.attachShadow({ mode: 'open' }); s.innerHTML = '<p><slot id=q></slot></p>'; const q = s.getElementById('q'), host = h, low = b;
        \\q.addEventListener('t', () => { host.remove(); s.innerHTML = ''; low.remove(); });
        \\h.addEventListener('t', (e) => console.log('still told', e.target.id));
        \\low.dispatchEvent(new Event('t', { bubbles: true, composed: true })); low.offsetWidth; document.body.offsetWidth;
        \\const deep = document.createElement('div'); let at = deep;
        \\for (let i = 0; i < 400; i++) { const r = at.attachShadow({ mode: 'open' }); r.innerHTML = '<div><slot></slot></div><slot></slot>'; at.append(document.createElement('i')); at = r.firstChild; }
        \\document.body.append(deep); deep.offsetHeight; at.dispatchEvent(new Event('t', { bubbles: true, composed: true })); console.log(at.getRootNode({ composed: true }) === document);
        \\const loop = document.createElement('div'); const r = loop.attachShadow({ mode: 'open' });
        \\for (const f of [() => r.append(loop), () => r.append(document.createElement('p').appendChild(loop).parentNode), () => r.appendChild(r), () => loop.append(r)]) try { f(); console.log('went') } catch (e) { console.log(e.name) }
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("still told b|true|HierarchyRequestError|HierarchyRequestError|HierarchyRequestError|went|", try l.plain());
}

test "custom elements are form controls through ElementInternals" {
    const l = try Live.open(
        \\<!doctype html><form id=f><fieldset id=set><label id=lab>L <x-in id=x name=n></x-in></label></fieldset></form><form id=g></form><div id=plain></div><script>
        \\customElements.define('x-in', class extends HTMLElement {
        \\  static formAssociated = true;
        \\  constructor() { super(); this.i = this.attachInternals(); }
        \\  formAssociatedCallback(form) { console.log('form', form && form.id) } formDisabledCallback(off) { console.log('off', off) } formResetCallback() { console.log('reset') }
        \\});
        \\customElements.define('x-plain', class extends HTMLElement { constructor() { super(); this.i = this.attachInternals(); } });
        \\const el = x, i = x.i, sent = () => [...new FormData(f)].map((p) => p.join('=')).join('&');
        \\console.log(i instanceof ElementInternals, i.form === f, f.elements.length, f.elements.n === x, i.labels[0] === lab, lab.control === x, i.willValidate);
        \\i.setFormValue('one'); console.log(sent()); const d = new FormData; d.append('a', 1); d.append('b', 2); i.setFormValue(d); d.append('c', 3); console.log(sent()); i.setFormValue(null); console.log(sent() === '');
        \\i.setValidity({ valueMissing: true }, 'needed'); x.addEventListener('invalid', () => console.log('invalid'));
        \\console.log(i.validity.valueMissing, i.validity.valid, i.validationMessage, f.checkValidity(), x.matches(':invalid')); i.setValidity({}); console.log(i.checkValidity(), x.matches(':valid'), i.validationMessage === '');
        \\set.disabled = true; console.log(x.matches(':disabled'), i.willValidate); set.disabled = false; f.reset(); g.append(x); x.setAttribute('form', 'f'); x.remove();
        \\for (const t of [() => i.setValidity({ badInput: true }), () => el.attachInternals(), () => plain.attachInternals(), () => document.createElement('x-plain').i.form, () => i.setValidity({ badInput: true }, 'm', plain), () => new ElementInternals])
        \\  try { t(); console.log('no error') } catch (e) { console.log(e.name) }
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("form f|true true 2 true true true true|n=one|a=1&b=2|true|invalid|true false needed false true|true true true|" ++
        "off true|true false|off false|reset|form g|form f|form null|" ++
        "TypeError|NotSupportedError|NotSupportedError|NotSupportedError|NotFoundError|TypeError|", try l.plain());
}

test "custom states are a set that style rules see" {
    const l = try Live.open(
        \\<!doctype html><style>x-a { color: rgb(1, 1, 1) } x-a:state(on) { color: rgb(2, 2, 2) }</style><x-a id=a></x-a><script>
        \\customElements.define('x-a', class extends HTMLElement { constructor() { super(); this.attachShadow({ mode: 'closed' }); this.i = this.attachInternals(); } });
        \\const s = a.i.states, c = () => getComputedStyle(a).color;
        \\console.log(c(), s instanceof CustomStateSet, s === a.i.states, a.i.shadowRoot.mode); s.add('on'); s.add('on'); console.log(c(), s.size, [...s].join(), s.has('on'));
        \\console.log(s.delete('on'), c(), s.size); s.add('x'); s.clear(); console.log(s.size); a.i.role = 'button'; a.i.ariaLabel = 'go'; console.log(a.i.role, a.i.ariaLabel, a.i.ariaBusy, a.hasAttribute('role'));
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("rgb(1, 1, 1) true true closed|rgb(2, 2, 2) 1 on true|true rgb(1, 1, 1) 0|0|button go null false|", try l.plain());
}

test "tables are made and changed by their parts" {
    const l = try Live.open(
        \\<!doctype html><table id=t><tfoot><tr id=f></tr></tfoot><tr id=b><td></td><th id=c></th></tr><thead><tr id=h></tr></thead></table><script>
        \\const ids = (l) => [...l].map((r) => r.id || r.tagName).join(), t = document.getElementById('t'), say = (...x) => console.log(...x), name = (f) => { try { f(); return 'no error' } catch (e) { return e.name } };
        \\say(ids(t.rows), f.rowIndex, b.rowIndex, h.rowIndex, b.sectionRowIndex, c.cellIndex, document.createElement('tr').rowIndex);
        \\const k = t.createCaption(); say(k === t.caption, k === t.createCaption(), t.firstChild === k, t.createTHead() === h.parentNode);
        \\t.deleteTHead(); t.deleteTHead(); const n = t.createTHead(); say(t.tHead === n, k.nextSibling === n); const o = t.createTBody(); say(t.tBodies.length, t.tBodies[1] === o, o.nextSibling);
        \\t.caption = null; say(t.caption, name(() => { t.tHead = document.createElement('tfoot') }), name(() => { t.tHead = document.createElement('p') }), name(() => { t.caption = 1 }));
        \\const s = document.createElement('thead'); s.id = 's'; t.tHead = s; say(t.firstChild === s, n.parentNode); t.tFoot = null; say(t.tFoot);
        \\const e = document.createElement('table'); e.append(document.createElement('tbody'), document.createElement('tbody')); const r = e.insertRow(); say(e.innerHTML, e.lastChild.firstChild === r, r.insertCell().tagName, name(() => e.insertRow(2)), name(() => e.deleteRow(1)));
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("h,b,f 2 1 0 0 1 -1|true true true true|true true|2 true null|null HierarchyRequestError TypeError TypeError|true null|null|" ++
        "<tbody></tbody><tbody><tr></tr></tbody> true TD IndexSizeError IndexSizeError|", try l.plain());
}

test "all elements at a place, and forms and selects one by one" {
    const l = try Live.open(
        \\<!doctype html><style>body { margin: 0; height: 9px } div { position: absolute; left: 0; top: 0; width: 50px; height: 50px; background: red }</style><div id=a></div><div id=b><b id=c>text</b></div><div id=d style="pointer-events: none"></div><form id=f><input id=i><button id=k></button></form><select id=s><option id=o><option id=p></select><script>
        \\const ids = (l) => [...l].map((e) => e.id || e.tagName).join(); console.log(ids(document.elementsFromPoint(40, 40)), document.elementsFromPoint(-1, 0).length, ids(f), ids(s));
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("b,a,HTML 0 i,k o,p|", try l.plain());
}

test "CSS modules: one sheet for each file, with the addresses of its own place" {
    const l = try Live.serve("<!doctype html><p id=p>x</p>" ++ to_console ++
        \\<script type=module>import s from './css/a.css' with { type: 'css' }; import again from './css/a.css' with { type: 'css' }; log(s instanceof CSSStyleSheet, s === again, s.cssRules.length);
        \\import t from './css/t.css' with { type: 'css' }; document.adoptedStyleSheets = [s, t]; const c = getComputedStyle(p); log(c.color); t.replaceSync('p { color: blue }'); log(c.color);
        \\for (const x of ['./b.txt', './none.css']) await import(x, { with: { type: 'css' } }).then(() => log('came'), (e) => log(e.name)); log('end')</script>
    , &.{
        .{ "/css/a.css", "@import 'x.css'; p { color: red; background-image: url(i.png) } } b { top: 1px }", "text/css" },
        .{ "/css/t.css", "p { width: 9px }", "text/css" },
        .{ "/b.txt", "p { color: red }", "text/plain" },
    });
    defer l.close();
    const s = try l.plain();
    for ([_][]const u8{ "true true ", "rgb(255, 0, 0)|", "rgb(0, 0, 255)|", "TypeError|", "end|" }) |x| if (std.mem.indexOf(u8, s, x) == null) {
        std.debug.print("'{s}' is not in {s}\n", .{ x, s });
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.indexOf(u8, s, "came") == null);
    try testing.expect(l.engine.page.images.contains("http://localhost:3000/css/i.png"));
}

test "what follows # in the page's address says nothing about its modules" {
    for ([_][]const u8{ "http://localhost:3000/app#json", "http://localhost:3000/app#text" }) |u| {
        const l = try Live.from(testing.allocator, "<!doctype html>" ++ to_console ++ "<script type=module>log('ran')</script>", u, .this_computer);
        defer l.close();
        try l.finish();
        try testing.expect(std.mem.indexOf(u8, try l.plain(), "ran|") != null);
    }
}

test "selectors for shadow trees: hosts, parts, slots, and how each counts" {
    const l = try Live.open(
        \\<!doctype html><style>::part(p):is(:enabled) { color: rgb(1, 1, 1) } ::part(p):is(:first-child) { color: red }</style><div id=h><b class=x>1</b><i>2</i><b class=x id=third>3</b></div><script>
        \\const s = h.attachShadow({ mode: 'open' });
        \\s.innerHTML = '<style>:host::part(p) { width: 70px } ::slotted(slot) { color: red } :nth-child(2 of .n) { height: 9px } slot:has-slotted { opacity: .5 }</style><button part=p id=btn></button><slot id=a></slot><slot id=b name=q>x</slot><p class=n></p><u></u><p class=n id=n2></p>';
        \\const at = (id) => s.getElementById(id), css = (id, p) => getComputedStyle(at(id))[p];
        \\console.log(css('btn', 'color'), css('btn', 'width'), css('n2', 'height'), css('a', 'opacity'), css('b', 'opacity'));
        \\console.log(h.matches(':host'), at('btn').matches(':host > button'), s.querySelector(':host button') === at('btn'), document.querySelector(':host'));
        \\console.log(s.querySelectorAll('slot:has-slotted').length, h.querySelector(':nth-child(2 of .x)').id, h.querySelector(':nth-last-child(2 of .x)').id === '', h.querySelectorAll(':nth-child(n of b, i)').length);
        \\const bad = (x) => { try { s.styleSheets[0].insertRule(x + ' {}'); return 'ok' } catch (e) { return e.name } };
        \\console.log(['::part(p):first-child', '::part(p)::part(q)', '::slotted(*).a', '::slotted', ':host()', ':host(.a, .b)', '::nothing', ':nth-of-type(1 of a)', '::part(p):hover', '::slotted(*)::before', ':host(.a)', 'a:nth-child(1 of a, b)', '@media print'].map(bad).join());
        \\at('btn').part = 'p q'; at('btn').part.remove('p'); console.log(at('btn').getAttribute('part'), at('btn').part === at('btn').part, css('btn', 'color') !== 'rgb(1, 1, 1)');
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("rgb(1, 1, 1) 70px 9px 0.5 1|false true true null|1 third true 3|" ++
        "SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,SyntaxError,ok,ok,ok,ok,ok|q true true|", try l.plain());
}

test "the way of an event is settled before anyone hears of it" {
    const l = try Live.open(
        \\<!doctype html><div id=h></div><input id=box type=checkbox><script>
        \\const s = h.attachShadow({ mode: 'closed' }); s.innerHTML = '<p><input type=checkbox></p>';
        \\const box = document.querySelector('#box'), p = s.firstChild, box2 = p.firstChild, name = (x) => x === s ? 'root' : x === window ? 'window' : x === document ? 'document' : x.nodeName;
        \\h.addEventListener('x', (e) => { h.append(p); console.log(e.composedPath().map(name).join(), window.event === e) });
        \\p.addEventListener('x', (e) => console.log(e.composedPath().map(name).join(), window.event === undefined));
        \\const e = new Event('x', { bubbles: true, composed: true }); p.dispatchEvent(e); console.log(e.target === h, e.composedPath().length);
        \\s.append(p); h.addEventListener('input', (e) => console.log('input', name(e.target), e.composed)); h.addEventListener('change', () => console.log('never')); box2.click();
        \\const c = new MouseEvent('click', { bubbles: true }); box2.addEventListener('input', () => console.log(c.target)); box2.dispatchEvent(c);
        \\const m = new MouseEvent('y', { relatedTarget: box }); box.addEventListener('y', () => s.append(box)); box.dispatchEvent(m); console.log(m.target === box, m.relatedTarget === box);
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("P,root,DIV,BODY,HTML,document,window true|DIV,BODY,HTML,document,window true|true 0|input DIV true|null|input DIV true|true true|", try l.plain());
}

test "slots tell of what the parser gives them, and after the observers" {
    const l = try Live.open(
        \\<!doctype html><script>
        \\customElements.define('x-a', class extends HTMLElement { constructor() { super(); const s = this.attachShadow({ mode: 'open' }); s.innerHTML = '<slot></slot>'; s.firstChild.addEventListener('slotchange', (e) => console.log(this.id, e.target.assignedNodes().length)) } });
        \\</script><x-a id=one><b></b></x-a><x-a id=two></x-a><p id=o></p><script>
        \\setTimeout(() => {
        \\  const o = document.querySelector('#o'); let n = 0; two.shadowRoot.firstChild.addEventListener('slotchange', () => n++);
        \\  new MutationObserver(() => { two.append('b'); o.title = 'x' }).observe(o, { attributeFilter: ['id'] });
        \\  new MutationObserver(() => console.log('second', n)).observe(o, { attributeFilter: ['title'] });
        \\  o.id = 'o2'; two.append('a'); setTimeout(() => console.log(n));
        \\});
        \\const m = [0, 1].map(() => { const h = document.createElement('div'); h.append(document.createElement('i')); const s = h.attachShadow({ mode: 'open', slotAssignment: 'manual' }); s.append(document.createElement('slot')); return [h, s.firstChild] });
        \\m[0][1].addEventListener('slotchange', () => console.log('lost', m[0][1].assignedNodes().length)); m[0][1].assign(m[0][0].firstChild);
        \\setTimeout(() => m[1][1].assign(m[0][0].firstChild));
        \\for (const f of ['adoptNode', 'importNode']) try { document[f](m[0][0].shadowRoot) } catch (e) { console.log(e.name) }
        \\</script>
    );
    defer l.close();
    l.pass(20);
    l.run();
    try testing.expectEqualStrings("one 1|HierarchyRequestError|NotSupportedError|lost 1|two 2|second 1|two 2|lost 0|2|", try l.plain());
}

test "styles of ::before and ::after, and templates that say what tree they are" {
    const l = try Live.open(
        \\<!doctype html><style>#a::before { content: 'say "x"' counter(n) attr(id); color: rgb(1, 2, 3); width: 5px } #a::after { content: url(i.png) open-quote }</style><p id=a>t</p>
        \\<template id=t shadowrootdelegatesfocus></template><a name=here></a><embed><script>
        \\const g = (p) => getComputedStyle(a, p); console.log(g('::before').content, g(':before').color, g('::before').width, g('::after').content, g('::BEFORE').getPropertyValue('color'));
        \\console.log(getComputedStyle(document.body, '::before').content, g(null).content, g('::selection').color === '', g(':::before').color === '');
        \\t.shadowRootMode = 'CLOSED'; console.log(t.shadowRootMode, t.shadowRootDelegatesFocus, t.shadowRootSlotAssignment, t.shadowRootClonable, t.getAttribute('shadowrootmode'));
        \\console.log(document.anchors.length, document.embeds.length, document.embeds === document.plugins);
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("\"say \\\"x\\\"\" counter(n) attr(id) rgb(1, 2, 3) 5px url(\"i.png\") open-quote rgb(1, 2, 3)|none normal true true|closed true named false CLOSED|1 1 true|", try l.plain());
}

test "controls made of custom elements hear of their form last, and count once they are upgraded" {
    const l = try Live.open(
        \\<!doctype html><style>x-c { border: 1px solid red; border-style: solid dotted } x-c:enabled { color: rgb(0, 128, 0) }</style><form id=f><fieldset id=s><x-c id=c></x-c></fieldset></form><script>
        \\const list = s.elements, log = [], css = getComputedStyle(c); console.log(list.length, css.color, css.borderStyle, css.borderColor);
        \\customElements.define('x-c', class extends HTMLElement { static formAssociated = true; constructor() { super(); this.i = this.attachInternals() }
        \\  connectedCallback() { log.push('in') } disconnectedCallback() { log.push('out') } formAssociatedCallback(x) { log.push(x && x.id) } });
        \\console.log(list.length, css.color, log.join()); log.length = 0; const e = c; e.remove(); f.append(e); console.log(log.join());
        \\e.i.setValidity({ customError: true }, 'a\r\nb\rc'); console.log(JSON.stringify(e.i.validationMessage));
        \\const two = '<input type=radio name=g checked><input type=radio name=g checked>', on = (x) => [...x.children].map((r) => r.checked).join();
        \\for (const n of ['div', 'form']) { const x = document.createElement(n); x.innerHTML = two; console.log(on(x)) }
        \\for (const t of [window, new XMLHttpRequest()]) { const h = document.createElement('div'), r = h.attachShadow({ mode: 'open' }), v = new FocusEvent('x', { relatedTarget: r }); t.dispatchEvent(v); console.log(v.relatedTarget === h);
        \\  const u = new FocusEvent('x', { relatedTarget: t }); r.dispatchEvent(u); console.log(u.target, u.relatedTarget) }
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("0 rgb(0, 0, 0) solid dotted rgb(255, 0, 0)|1 rgb(0, 128, 0) in,f|out,,in,f|\"a\\nb\\nc\"|true,true|false,true|true|null null|true|null null|", try l.plain());
}

test "a host that delegates its focus gives it to what is inside" {
    const l = try Live.open(
        \\<!doctype html><body style="margin:0"><button id=other>o</button>
        \\<div id=a tabindex=0><p id=light style="height:20px">light</p></div><label id=l for=f style="display:block;height:20px">label</label><x-f id=f></x-f>
        \\<div id=empty tabindex=0></div><script>
        \\const [other, a, light, empty] = ['other', 'a', 'light', 'empty'].map((x) => document.getElementById(x));
        \\customElements.define('x-f', class extends HTMLElement { static formAssociated = true; constructor() { super(); this.attachInternals(); this.attachShadow({ mode: 'open', delegatesFocus: true }).innerHTML = '<b>x</b><input id=in>' } });
        \\const f = document.getElementById('f');
        \\const s = a.attachShadow({ mode: 'open', delegatesFocus: true });
        \\s.innerHTML = '<p id=text style="height:20px">text</p><slot></slot><div id=plain></div><div id=deep></div><i id=one tabindex=-1>1</i><i id=two tabindex=0>2</i>';
        \\s.getElementById('plain').attachShadow({ mode: 'open' }).innerHTML = '<input autofocus>';
        \\const deep = s.getElementById('deep').attachShadow({ mode: 'open', delegatesFocus: true });
        \\const at = () => [document.activeElement.id || document.activeElement.localName, s.activeElement?.id, deep.activeElement?.id].join();
        \\const out = [];
        \\light.tabIndex = 0; a.focus(); out.push(at()); light.focus(); a.blur(); out.push(at()); light.removeAttribute('tabindex');
        \\s.getElementById('two').focus(); a.focus(); out.push(at());
        \\a.blur(); out.push(at());
        \\s.getElementById('two').autofocus = true; a.focus(); out.push(at()); a.blur();
        \\deep.innerHTML = '<input id=in>'; a.focus(); out.push(at()); a.blur();
        \\s.getElementById('two').autofocus = false; a.focus(); out.push(at()); a.blur();
        \\empty.attachShadow({ mode: 'open', delegatesFocus: true }).innerHTML = '<b>nothing</b>'; other.focus(); empty.focus(); out.push(at());
        \\const thrown = (v) => { try { return new SubmitEvent('x', { submitter: v }).submitter?.id ?? null } catch (e) { return e.name } };
        \\out.push([other, null, undefined, document, 1, {}].map(thrown).join());
        \\console.log(out.join('|'));
        \\addEventListener('click', () => console.log(at() + ',' + f.shadowRoot.activeElement?.id));
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("a,one,|light,,|a,two,|body,,|a,two,|a,two,|a,deep,in|other,,|other,,,TypeError,TypeError,TypeError|", try l.plain());
    l.log.clearRetainingCapacity();
    try l.click("light");
    try testing.expectEqualStrings("a,deep,in,undefined|", try l.plain());
    l.log.clearRetainingCapacity();
    try l.click("l");
    try testing.expect(std.mem.startsWith(u8, try l.plain(), "a,deep,in,undefined|f,,,in|"));
}

test "markup for an element out of the page is upgraded too, and controls hear that their form has gone" {
    const l = try Live.open(
        \\<!doctype html><body><div id=into></div><script>
        \\const out = [], into = document.getElementById('into');
        \\customElements.define('x-c', class extends HTMLElement { static formAssociated = true; constructor() { super(); this.i = this.attachInternals(); this.log = [] } get form() { return this.i.form } formAssociatedCallback(f) { this.log.push(f ? 'in' : 'out') } formDisabledCallback(x) { this.log.push(x) } formResetCallback() { this.log.push('reset') } });
        \\const box = document.createElement('fieldset'); box.innerHTML = '<fieldset><x-c></x-c></fieldset>';
        \\const c = box.querySelector('x-c'); out.push(c.log?.length); box.disabled = true; out.push(c.log);
        \\const t = document.createElement('template'); t.innerHTML = '<x-c></x-c>'; out.push('log' in t.content.firstChild);
        \\const other = document.implementation.createHTMLDocument('').createElement('p'); other.innerHTML = '<x-c></x-c>'; out.push('log' in other.firstChild);
        \\box.insertAdjacentHTML('beforeend', '<x-c></x-c>'); out.push('log' in box.lastChild);
        \\const r = document.createRange(); r.selectNodeContents(into); out.push('log' in r.createContextualFragment('<x-c></x-c>').firstChild);
        \\into.innerHTML = '<form id=f><input type=reset></form><x-c form=f></x-c>'; const d = into.querySelector('x-c');
        \\into.querySelector('input').click(); out.push(d.log.join()); Promise.resolve().then(() => { into.innerHTML = ''; out.push(d.log); console.log(out.join('|')) });
        \\</script>
    );
    defer l.close();
    try testing.expectEqualStrings("0|true|false|false|true|true|in|in,reset,out|", try l.plain());
}

test "Tab goes through shadow trees where they stand, and to one radio button of a group" {
    const l = try Live.open(
        \\<!doctype html><body><input id=a><div id=h><i id=light tabindex=0 slot=s>l</i><i id=lost tabindex=0>n</i></div><div id=skip tabindex=-1></div><input id=z>
        \\<form><input type=radio name=r id=r1><input type=radio name=r id=r2><input type=radio name=r id=r3 disabled></form><button id=off tabindex=0>x</button><button id=end>e</button><script>
        \\h.attachShadow({ mode: 'open' }).innerHTML = '<b id=two tabindex=2>2</b><b id=one tabindex=1>1</b><slot name=s tabindex=1></slot><b id=no tabindex=-1>x</b><b id=last tabindex=0>3</b>';
        \\skip.attachShadow({ mode: 'open' }).innerHTML = '<b id=in tabindex=0>x</b><b id=in2 tabindex=0>x</b>';
        \\const at = () => { let e = document.activeElement; while (e.shadowRoot?.activeElement) e = e.shadowRoot.activeElement; return e.id || e.localName };
        \\addEventListener('keyup', (e) => { if (e.key === 'Tab') console.log(at()) });
        \\const [H, S, Z, R2, OFF] = [h, skip, z, r2, off];
        \\addEventListener('keyup', (e) => { if (e.key === 'n') H.shadowRoot.getElementById('no').focus(); if (e.key === 'i') S.shadowRoot.getElementById('in').focus(); if (e.key === 'c') R2.checked = true; if (e.key === 'd') OFF.disabled = true });
        \\</script>
    );
    defer l.close();
    const tab = struct {
        fn f(x: *Live, n: usize, back: bool) !void {
            for (0..n) |_| {
                _ = x.engine.give(.{ .key_down = .{ .key = "Tab", .mods = .{ .shift = back } } });
                _ = x.engine.give(.{ .key_up = .{ .key = "Tab" } });
                x.run();
            }
        }
        fn on(x: *Live, k: []const u8) void {
            _ = x.engine.give(.{ .key_up = .{ .key = k } });
            x.run();
        }
    };
    try tab.f(l, 10, false);
    try testing.expectEqualStrings("a|one|light|two|last|z|r1|off|end|body|", try l.plain());
    l.log.clearRetainingCapacity();
    try tab.f(l, 9, true);
    try testing.expectEqualStrings("end|off|r1|z|last|two|light|one|a|", try l.plain());
    l.log.clearRetainingCapacity();
    tab.on(l, "n");
    try tab.f(l, 1, false);
    tab.on(l, "n");
    try tab.f(l, 1, true);
    tab.on(l, "i");
    try tab.f(l, 2, false);
    tab.on(l, "i");
    try tab.f(l, 1, true);
    tab.on(l, "c");
    try tab.f(l, 3, false);
    tab.on(l, "d");
    try tab.f(l, 1, false);
    // `light` stands in a scope of its own before `no`.
    try testing.expectEqualStrings("last|light|in2|z|last|z|r2|off|end|", try l.plain());
}

test "the wheel: listeners first, then the box under it, then the page" {
    const l = try Live.open(
        \\<!doctype html><style>body { margin: 0; height: 2000px } #b { width: 100px; height: 100px; overflow: auto } #c { height: 150px }</style><div id=b><div id=c></div></div><script>
        \\const B = b; let stop = false;
        \\const say = (e) => { if (stop) e.preventDefault(); console.log(e.type, e.target.id, e.deltaY, e.deltaX, e.clientX, e.ctrlKey, e.cancelable) };
        \\B.addEventListener('wheel', say);
        \\B.addEventListener('scroll', () => console.log('box', B.scrollTop)); addEventListener('scroll', () => console.log('page', scrollY));
        \\addEventListener('keyup', () => { if (!stop) return stop = true; B.removeEventListener('wheel', say); B.addEventListener('wheel', say, { passive: true }) });
        \\</script>
    );
    defer l.close();
    const roll = struct {
        fn f(x: *Live) void {
            _ = x.engine.give(.{ .wheel = .{ .x = 10, .y = 20, .dx = 1, .dy = 40, .mods = .{ .ctrl = true } } });
            x.run();
            x.engine.frame();
            x.run();
        }
    }.f;
    for (0..3) |_| roll(l);
    _ = l.engine.give(.{ .key_up = .{ .key = "x" } });
    roll(l);
    _ = l.engine.give(.{ .key_up = .{ .key = "x" } });
    roll(l);
    const one = "wheel c 40 1 10 true true|";
    try testing.expectEqualStrings(one ++ "box 40|" ++ one ++ "box 50|" ++ one ++ "page 40|" ++ one ++ "wheel c 40 1 10 true false|page 80|", try l.plain());
}

test "autofocus: the first that came into the page and can have it, once, before the frame's callbacks" {
    const page = struct {
        fn at(comptime body: []const u8, want: []const u8) !void {
            const l = try Live.open("<!doctype html><body><script>addEventListener('focusin', (e) => console.log(e.target.id)); const show = () => console.log('at', document.activeElement.id || document.activeElement.localName);</script>" ++ body);
            defer l.close();
            if (l.engine.wantsFrame()) l.engine.frame();
            if (l.engine.wantsFrame()) l.engine.frame();
            l.run();
            try testing.expectEqualStrings(want, try l.plain());
        }
    };
    try page.at("<input id=a disabled autofocus><p id=p autofocus>x</p><input id=b autofocus><input id=c autofocus><script>show(); requestAnimationFrame(show)</script>", "at body|b|at b|");
    // Order of arrival, not of the tree; one put in again has come later.
    try page.at("<i id=i></i><script>for (const id of ['x', 'y', 'z']) { const e = document.createElement('input'); e.id = id; e.autofocus = true; i.prepend(e) } i.append(x); requestAnimationFrame(show)</script>", "y|at y|");
    try page.at("<div id=d></div><script>d.innerHTML = '<b><input id=in autofocus></b>'; requestAnimationFrame(show)</script>", "in|at in|");
    // Not when the attribute comes later, the element has gone, or something has the focus.
    try page.at("<input id=a><input id=b autofocus><script>a.autofocus = true; b.remove(); requestAnimationFrame(show)</script>", "at body|");
    try page.at("<input id=a><input id=b autofocus><script>a.focus(); requestAnimationFrame(() => { a.blur(); show(); requestAnimationFrame(show) })</script>", "a|at body|at body|");
    // What could not have it does not stand in the way of what comes later.
    try page.at("<input id=a hidden autofocus><script>requestAnimationFrame(() => { const e = document.createElement('input'); e.id = 'n'; e.autofocus = true; document.body.append(e); requestAnimationFrame(show) })</script>", "n|at n|");
}

test "keypress goes to the body when nothing has the focus" {
    const l = try Live.open("<!doctype html><body><p>x</p><script>for (const n of ['keydown', 'keypress', 'keyup']) document.addEventListener(n, (e) => console.log(n, e.target.localName, e.key))</script>");
    defer l.close();
    l.@"type"("a");
    try testing.expect(std.mem.indexOf(u8, try l.plain(), "keypress body a|") != null);
}

test "the space bar makes its button alone :active, Enter sends the form from any field" {
    const l = try Live.open(
        \\<!doctype html><body><p><button id=b>b</button><input type=checkbox id=k></p><form id=f><input type=date id=t><input type=range id=r></form><script>
        \\const says = (e) => console.log(e.type, [...document.querySelectorAll(':active')].map((x) => x.id || x.localName).join());
        \\for (const n of ['keyup', 'focusin', 'click']) addEventListener(n, says);
        \\document.addEventListener('keydown', (e) => { setTimeout(says, 0, { type: 'held' }); if (e.target.id === 'k') e.target.disabled = true });
        \\f.addEventListener('submit', (e) => { e.preventDefault(); console.log('submit') });
        \\const [B, K, T, R] = [b, k, t, r]; const go = (x) => x.focus();
        \\B.addEventListener('focus', () => {}); go(B);
        \\</script>
    );
    defer l.close();
    l.log.clearRetainingCapacity();
    _ = l.engine.give(.{ .key_down = .{ .key = " ", .text = " " } });
    l.run();
    _ = l.engine.give(.{ .key_up = .{ .key = " " } });
    l.run();
    try l.expect("held b|keyup |click |");
    _ = l.engine.give(.{ .key_down = .{ .key = " ", .text = " " } });
    _ = l.engine.give(.{ .key_down = .{ .key = "Tab" } });
    _ = l.engine.give(.{ .key_up = .{ .key = "Tab" } });
    _ = l.engine.give(.{ .key_up = .{ .key = " " } });
    l.run();
    try l.expect("focusin |keyup |keyup |held |held |");
    // The listener switches the box off: the key has nothing left to press.
    _ = l.engine.give(.{ .key_down = .{ .key = " ", .text = " " } });
    l.run();
    try l.expect("held |");
    _ = l.engine.give(.{ .key_up = .{ .key = " " } });
    l.run();
    l.log.clearRetainingCapacity();
    for ([_][]const u8{ "t", "r" }) |id| {
        try l.click(id);
        l.log.clearRetainingCapacity();
        l.press("Enter");
        try testing.expect(std.mem.indexOf(u8, try l.plain(), "submit|") != null);
    }
}

test "a number is typed sign by sign, and is a value once it is one" {
    const l = try Live.open(
        \\<!doctype html><input type=number id=n required maxlength=2><input type=email id=e><label id=l>x<input type=checkbox id=k></label><script>
        \\const [N, E, K] = [n, e, k];
        \\addEventListener('input', (x) => console.log(x.target.value, N.validity.badInput, N.validity.valueMissing));
        \\addEventListener('mousedown', () => console.log(K.matches(':active'))); addEventListener('mouseup', () => console.log(K.matches(':active')));
        \\</script>
    );
    defer l.close();
    try l.click("n");
    l.log.clearRetainingCapacity();
    l.@"type"("-1x.5e-+3");
    try testing.expectEqualStrings(" true true|-1 false false|-1 false false|-1.5 false false| true true| true true|-1.5e-3 false false|", try l.plain());
    l.log.clearRetainingCapacity();
    try l.click("e");
    l.log.clearRetainingCapacity();
    l.@"type"(" a");
    try testing.expectEqualStrings(" false false|a false false|", try l.plain());
    l.log.clearRetainingCapacity();
    try l.click("l");
    try testing.expect(std.mem.startsWith(u8, try l.plain(), "true|"));
}

test "a sheet that a script made imports nothing" {
    const l = try Live.open(
        \\<!doctype html><style id=s></style><script>
        \\const m = new CSSStyleSheet(), no = (f) => { try { return f() } catch (e) { return e.name } };
        \\for (const t of ['@import url(a.css);', '@IMPORT "a.css";', '@\\69mport "a.css";', '/**/ @import "a.css";', '@layer a;']) { m.replaceSync(t); console.log(m.cssRules.length, no(() => m.insertRule(t))) }
        \\console.log(no(() => s.sheet.insertRule('@import "a.css";')))</script>
    );
    defer l.close();
    try testing.expectEqualStrings("0 SyntaxError|0 SyntaxError|0 SyntaxError|0 SyntaxError|1 0|0|", try l.plain());
}

test "a sheet adopted twice counts at its last place, its layers at the first, and parts by all their names" {
    const l = try Live.open(
        \\<!doctype html><style>div::part(b a) { width: 11px } div::part(a c) { width: 22px } div::part(b) { height: 6px }</style><div id=h></div><p id=q>x</p><script>
        \\const made = (t) => { const s = new CSSStyleSheet(); s.replaceSync(t); return s }, n = (k) => `rgb(${k}, 0, 0)`;
        \\const [a, b, x, y] = [`p { color: ${n(1)} }`, `p { color: ${n(2)} }`, `@layer x { p { color: ${n(3)} } }`, `@layer y { p { color: ${n(4)} } }`].map(made);
        \\const r = h.attachShadow({ mode: 'open' }); r.innerHTML = '<p part="a b a" style="display: block">y</p>'; const p = r.firstChild;
        \\for (const t of [r, document]) { const e = t === r ? p : q, out = []; for (const l of [[a, b], [a, b, a], [a, b, a, b, a, b], [x, y], [x, y, x], [y, x, y]]) { t.adoptedStyleSheets = l; out.push(getComputedStyle(e).color) } console.log(...out) }
        \\r.adoptedStyleSheets = [a]; getComputedStyle(p).color; a.replaceSync(`p { color: ${n(9)} }`); console.log(getComputedStyle(p).color); a.disabled = true; console.log(getComputedStyle(p).color);
        \\console.log(getComputedStyle(p).width, getComputedStyle(p).height)</script>
    );
    defer l.close();
    const one = "rgb(2, 0, 0) rgb(1, 0, 0) rgb(2, 0, 0) rgb(4, 0, 0) rgb(4, 0, 0) rgb(3, 0, 0)|";
    try testing.expectEqualStrings(one ++ one ++ "rgb(9, 0, 0)|rgb(0, 0, 0)|11px 6px|", try l.plain());
}
