//! Which scripts a page runs and when (HTML §4.12.1), and its modules (§8.1.5). Nothing here waits:
//! `next` names the script whose turn it is, and the engine runs it.

const std = @import("std");
const charset = @import("../charset.zig");
const dom = @import("../html/dom.zig");
const url_mod = @import("../url.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const host = @import("host.zig");
const policy = @import("policy.zig");
const reflect = @import("reflect.zig");
const request = @import("request.zig");
const js = bind.js;
const mime = @import("mime.zig");
const World = @import("world.zig").World;
const NodeId = dom.NodeId;
const Value = js.Value;
const Object = js.Object;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const Url = url_mod.Url;

const Kind = enum { classic, module, map, data };

/// By `type` and `language`.
pub fn kindOf(d: *const dom.Document, id: NodeId) Kind {
    const kind = d.attr(id, "type") orelse {
        const l = d.attr(id, "language") orelse return .classic;
        return if (l.len == 0 or isJavaScript("text/", l)) .classic else .data;
    };
    if (kind.len == 0) return .classic;
    const t = std.mem.trim(u8, kind, " \t\n\x0c\r");
    if (std.ascii.eqlIgnoreCase(t, "module")) return .module;
    if (std.ascii.eqlIgnoreCase(t, "importmap")) return .map;
    return if (isJavaScript("", t)) .classic else .data;
}

fn isJavaScript(prefix: []const u8, s: []const u8) bool {
    for ([_][]const u8{
        "application/ecmascript", "application/javascript", "application/x-ecmascript", "application/x-javascript", "text/ecmascript",
        "text/javascript",        "text/javascript1.0",     "text/javascript1.1",       "text/javascript1.2",       "text/javascript1.3",
        "text/javascript1.4",     "text/javascript1.5",     "text/jscript",             "text/livescript",          "text/x-ecmascript",
        "text/x-javascript",
    }) |n| if (std.mem.startsWith(u8, n, prefix) and std.ascii.eqlIgnoreCase(n[prefix.len..], s)) return true;
    return false;
}

const Way = enum {
    /// The parser waits for it.
    blocking,
    /// After the parser, in order.
    deferred,
    /// As soon as it is there.
    soon,
    /// As soon as it and those before it are there.
    ordered,
};

const Script = struct {
    id: u32,
    way: Way,
    kind: Kind,
    /// Of the element.
    object: *Object,
    state: enum { loading, ready, failed } = .loading,
    /// Owned.
    source: []const u8 = "",
    /// The file, or empty. Owned.
    url: []const u8 = "",
    line: u32 = 1,
    /// Of a script without a file: the document's base address as it began. Owned.
    base: []const u8 = "",
    /// Of a module.
    entry: ?*Entry = null,
};

/// What a module is made of. The key of one that is not JavaScript ends in `#` and its kind; of any
/// other it is the address without a fragment, so they never meet, and all lead to the same file.
const Made = enum { javascript, json, text, css };

/// One module of the page, by its address and kind.
const Entry = struct {
    /// Owned. Of an inline module: the address its imports are relative to.
    url: []const u8,
    /// Where it came from after redirects, which its imports are relative to. Empty: `url`. Owned.
    final: []const u8 = "",
    /// Owned.
    integrity: []const u8 = "",
    state: enum { loading, ready, failed } = .loading,
    module: ?*js.Module = null,
    /// What importing it throws, if `is_syntax`.
    failure: Value = .undefined,
    /// Set once `failed`: it came, and could not be compiled.
    is_syntax: bool = false,
    seen: u32 = 0,
    made: Made = .javascript,

    fn base(e: *const Entry) []const u8 {
        return bare(if (e.final.len > 0) e.final else e.url);
    }

};

/// Owned strings. The scope of a name that counts everywhere is "".
const Mapped = struct { scope: []const u8, name: []const u8, to: []const u8 };

const Import = struct { entry: *Entry, promise: *Object };

pub const Loader = struct {
    scripts: std.ArrayList(*Script) = .empty,
    modules: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// Modules no address leads to: inline ones, and files that did not come and were asked for again.
    inline_modules: std.ArrayList(*Entry) = .empty,
    /// Files asked for again.
    retries: u32 = 0,
    imports: std.ArrayList(Import) = .empty,
    /// The import map.
    map: std.ArrayList(Mapped) = .empty,
    /// Pairs of owned strings: the address of a module and what it must be.
    integrity: std.ArrayList([2][]const u8) = .empty,
    last: u32 = 0,
    walk: u32 = 0,

    pub fn trace(l: *Loader, h: *js.Heap) void {
        for (l.scripts.items) |s| h.visit(&s.object.cell);
        var it = l.modules.valueIterator();
        while (it.next()) |e| visit(e.*, h);
        for (l.inline_modules.items) |e| visit(e, h);
        for (l.imports.items) |x| h.visit(&x.promise.cell);
    }

    fn visit(e: *Entry, h: *js.Heap) void {
        if (e.module) |m| h.visit(&m.cell);
        h.visitValue(e.failure);
    }

    pub fn deinit(l: *Loader, w: *World) void {
        for (l.scripts.items) |s| free(w, s);
        l.scripts.deinit(w.a);
        var it = l.modules.valueIterator();
        while (it.next()) |e| freeEntry(w, e.*);
        l.modules.deinit(w.a);
        for (l.inline_modules.items) |e| freeEntry(w, e);
        l.inline_modules.deinit(w.a);
        l.imports.deinit(w.a);
        for (l.map.items) |x| for ([_][]const u8{ x.scope, x.name, x.to }) |s| w.a.free(s);
        l.map.deinit(w.a);
        for (l.integrity.items) |x| for (x) |s| w.a.free(s);
        l.integrity.deinit(w.a);
    }

    fn free(w: *World, s: *Script) void {
        w.a.free(s.source);
        w.a.free(s.url);
        w.a.free(s.base);
        w.a.destroy(s);
    }

    fn freeEntry(w: *World, e: *Entry) void {
        w.a.free(e.url);
        w.a.free(e.integrity);
        w.a.free(e.final);
        w.a.destroy(e);
    }

    fn first(l: *const Loader, way: Way) ?*Script {
        for (l.scripts.items) |s| if (s.way == way) return s;
        return null;
    }

    /// The script the parser waits for, or null.
    pub fn blocks(l: *const Loader) ?*Script {
        return l.first(.blocking);
    }

    /// Scripts the page's `load` event waits for.
    pub fn busy(l: *const Loader) bool {
        return l.scripts.items.len > 0;
    }

    /// A script that need not wait for the parser and is ready.
    pub fn soon(l: *Loader, w: *World) Error!?*Script {
        var in_line = true;
        for (l.scripts.items) |s| switch (s.way) {
            .soon => if (try l.settled(w, s)) return s,
            .ordered => {
                if (in_line and try l.settled(w, s)) return s;
                in_line = false;
            },
            else => {},
        };
        return null;
    }

    pub fn deferred(l: *const Loader) ?*Script {
        return l.first(.deferred);
    }

    /// Whether everything `s` needs has come, or cannot.
    pub fn settled(l: *Loader, w: *World, s: *Script) Error!bool {
        const e = s.entry orelse return s.state != .loading;
        return try l.status(w, e) != .loading;
    }

    /// Of a module and all it imports.
    fn status(l: *Loader, w: *World, top: *Entry) Error!@FieldType(Entry, "state") {
        if (top.state != .ready) return top.state;
        l.walk +%= 1;
        var todo: std.ArrayList(*Entry) = .empty;
        defer todo.deinit(w.a);
        try todo.append(w.a, top);
        top.seen = l.walk;
        var result: @FieldType(Entry, "state") = .ready;
        while (todo.pop()) |e| {
            try w.rt.tick(1);
            for (e.module.?.requests) |r| {
                const x = try l.find(w, e, r) orelse {
                    result = .failed;
                    continue;
                };
                if (x.state == .loading) return .loading;
                if (x.state == .failed) result = .failed;
                if (x.state != .ready or x.seen == l.walk) continue;
                x.seen = l.walk;
                try todo.append(w.a, x);
            }
        }
        return result;
    }

    /// The module `spec` names in `from`, if it was asked for.
    fn find(l: *Loader, w: *World, from: *const Entry, r: js.module.Request) Error!?*Entry {
        var arena: std.heap.ArenaAllocator = .init(w.a);
        defer arena.deinit();
        const a = arena.allocator();
        const u = try resolve(w, a, from.base(), .{ .string = r.spec }) orelse return null;
        return l.modules.get(try keyOf(w, a, u, r.kind) orelse return null);
    }
};

// ---- scripts -------------------------------------------------------------------------------------------------

/// The "child text content": what stands directly in the element.
pub fn ownText(w: *World, id: NodeId) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(w.a);
    var c = w.doc.get(id).first;
    while (c != dom.none) : (c = w.doc.get(c).next) {
        try w.rt.tick(1);
        if (w.doc.get(c).kind == .text) try out.appendSlice(w.a, w.doc.get(c).data);
    }
    return out.toOwnedSlice(w.a);
}

/// "Prepare the script element". `line` is that of its first line when the parser met it, else null.
pub fn prepare(w: *World, id: NodeId, line: ?u32) Error!void {
    const d = w.doc;
    const l = &w.loader;
    if (d.get(id).script.started or w.view == null) return;
    const by_parser = line != null;
    // Without text or a type it waits for one, like a script made by a script.
    if (by_parser and d.attr(id, "async") == null) d.get(id).script.in_order = false;
    const src = d.attr(id, "src");
    const source = try ownText(w, id);
    defer w.a.free(source);
    if (src == null and source.len == 0 or !d.isConnected(id)) return;
    const kind = kindOf(d, id);
    if (kind == .data) return;
    if (by_parser) d.get(id).script.in_order = true;
    d.get(id).script.started = true;
    if (kind == .map) return readMap(w, source);
    if (kind == .classic and (d.attr(id, "nomodule") != null or !isForLoad(d, id))) return;
    const wraps = try w.wrap(id);
    const is_async = d.attr(id, "async") != null or !by_parser and !d.get(id).script.in_order;

    l.last += 1;
    const s = try w.a.create(Script);
    s.* = .{ .id = l.last, .kind = kind, .object = wraps.base.object, .line = if (src == null) line orelse 1 else 1, .way = if (is_async) .soon else if (!by_parser) .ordered else if (kind == .module or d.attr(id, "defer") != null and src != null) .deferred else .blocking };
    l.scripts.append(w.a, s) catch |e| {
        w.a.destroy(s);
        return e;
    };
    if (src == null) {
        if (kind == .classic) {
            s.source = try w.a.dupe(u8, source);
            s.base = try (try w.base()).toString(w.a);
            s.state = .ready;
            // One a script puts in runs on the spot, inside the script that did it.
            if (!by_parser) try execute(w, s);
            return;
        }
        const base = try (try w.base()).toString(w.a);
        const e = w.a.create(Entry) catch |x| {
            w.a.free(base);
            return x;
        };
        e.* = .{ .url = base };
        l.inline_modules.append(w.a, e) catch |x| {
            Loader.freeEntry(w, e);
            return x;
        };
        s.entry = e;
        try compile(w, e, source, s.line);
        return;
    }
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = (if (src.?.len > 0) try reflect.resolve(w, arena.allocator(), src.?) else null) orelse {
        _ = l.scripts.pop();
        Loader.free(w, s);
        try request.told(w, "Script not loaded", src.?, "The address is malformed");
        return w.loop.post(w, .{ .run = tellFailed, .a = .{ .object = wraps.base.object } });
    };
    s.url = try w.a.dupe(u8, try u.toString(arena.allocator()));
    if (kind == .module) {
        s.entry = try wanted(w, bare(s.url), d.attr(id, "integrity") orelse "");
        return;
    }
    if (!policy.mayLoadCode(policy.rules, w.page_url, &u)) {
        s.state = .failed;
        return request.told(w, "Script not loaded", s.url, elsewhere);
    }
    _ = try request.ask(w, .{ .id = 0, .kind = .script, .url = s.url }, bind.number(s.id), null, came);
}

fn tellFailed(w: *World, script: Value, _: Value) Error!void {
    _ = try events.dispatch(w, try events.create(w, .Event, "error", .{}), script.object);
}

/// `for` and `event`, from the time before `onload`: only those two values let a script run.
fn isForLoad(d: *const dom.Document, id: NodeId) bool {
    const what = d.attr(id, "for") orelse return true;
    const event = std.mem.trim(u8, d.attr(id, "event") orelse return true, " \t\n\x0c\r");
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, what, " \t\n\x0c\r"), "window") and
        (std.ascii.eqlIgnoreCase(event, "onload") or std.ascii.eqlIgnoreCase(event, "onload()"));
}

const elsewhere = "Scripts are loaded only from the page's own origin";

fn came(w: *World, a: Value, answer: *const host.Answer) Error!void {
    const s = for (w.loader.scripts.items) |x| {
        if (@as(f64, @floatFromInt(x.id)) == a.number) break x;
    } else return;
    const id = bind.cast(@import("world.zig").Wrap, .{ .object = s.object }).?.id;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const media = try typeOf(arena.allocator(), answer);
    const kind = if (media) |m| m.essence else "";
    // What is plainly something else does not run (Fetch §3.5).
    const why = failureOf(answer, w.doc.attr(id, "integrity")) orelse @as(?[]const u8, if (std.mem.startsWith(u8, kind, "image/") or std.mem.startsWith(u8, kind, "audio/") or std.mem.startsWith(u8, kind, "video/") or
        std.mem.eql(u8, kind, "text/csv") or noSniff(answer) and !isJavaScript("", kind)) "The answer is not a script" else null);
    if (why) |x| {
        s.state = .failed;
        return request.told(w, "Script not loaded", s.url, x);
    }
    if (answer.redirected) {
        const to = try w.a.dupe(u8, bare(answer.url));
        w.a.free(s.url);
        s.url = to;
    }
    const t = try charset.decodeText(w.a, answer.body, if (media) |m| try m.write(arena.allocator()) else "", w.doc.attr(id, "charset") orelse "utf-8");
    s.source = t.text;
    s.state = .ready;
}

/// An address without its fragment.
fn bare(u: []const u8) []const u8 {
    return u[0 .. std.mem.indexOfScalar(u8, u, '#') orelse u.len];
}

fn typeOf(a: std.mem.Allocator, answer: *const host.Answer) error{OutOfMemory}!?mime.Type {
    var all: std.ArrayList(u8) = .empty;
    for (answer.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "content-type")) try all.print(a, ",{s}", .{h.value});
    return mime.extract(a, all.items);
}

fn noSniff(answer: *const host.Answer) bool {
    for (answer.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "x-content-type-options")) return std.ascii.eqlIgnoreCase(std.mem.trim(u8, h.value, " \t"), "nosniff");
    return false;
}

fn failureOf(answer: *const host.Answer, integrity: ?[]const u8) ?[]const u8 {
    if (answer.failure.len > 0) return answer.failure;
    if (answer.status < 200 or answer.status > 299) return if (answer.status == 404) "There is no such file" else "The server answered with an error";
    if (integrity) |x| if (!request.matches(x, answer.body)) return "The file is not the one its integrity value names";
    return null;
}

/// "Execute the script element". Takes `s` off the list.
pub fn execute(w: *World, s: *Script) Error!void {
    const l = &w.loader;
    const rt = w.rt;
    try rt.heap.root(&s.object.cell);
    const may_write = w.may_write;
    w.may_write = s.way == .blocking and w.parser != null;
    defer w.may_write = may_write;
    _ = l.scripts.orderedRemove(std.mem.indexOfScalar(*Script, l.scripts.items, s).?);
    defer Loader.free(w, s);
    const wrap = bind.cast(@import("world.zig").Wrap, .{ .object = s.object }).?;
    var missing = s.state == .failed;
    if (s.entry) |e| {
        // A file that did not come has been reported. One with an error in it did come.
        if (try failureIn(w, e)) |f| {
            if (f == .source) try w.report(f.source) else missing = true;
        } else try run(w, e.module.?);
    } else if (!missing) {
        const outer = w.current_script;
        w.current_script = if (@import("shadow.zig").isInShadow(w.doc, wrap.id)) .{} else w.doc.ref(wrap.id);
        defer w.current_script = outer;
        w.depth += 1;
        _ = w.runSource(s.source, s.url, s.line, if (s.url.len > 0) bare(s.url) else s.base) catch |e| {
            errdefer w.depth -= 1;
            if (e != error.Throw) return e;
            try w.report(try rt.catchValue());
        };
        w.depth -= 1;
    }
    try w.checkpoint();
    if (w.may_write) if (w.parser) |p| if (w.written.items.len > 0) {
        try p.tok.splice(w.written.items);
        w.written.clearRetainingCapacity();
    };
    if (s.url.len == 0 and !missing) return;
    const ev = try events.create(w, .Event, if (missing) "error" else "load", .{});
    _ = try events.dispatch(w, ev, s.object);
}

const Failure = union(enum) {
    /// The file that did not come.
    missing: *Entry,
    source: Value,
};

/// Why `top` cannot run: a file of its graph that did not come, else the first error in the source
/// of one, in the order they are imported.
fn failureIn(w: *World, top: *Entry) Error!?Failure {
    const l = &w.loader;
    l.walk +%= 1;
    var todo: std.ArrayList(*Entry) = .empty;
    defer todo.deinit(w.a);
    try todo.append(w.a, top);
    var first: ?Failure = null;
    while (todo.pop()) |e| {
        if (e.seen == l.walk) continue;
        e.seen = l.walk;
        if (e.state == .loading) continue;
        if (e.state == .failed) {
            if (!e.is_syntax) return .{ .missing = e };
            if (first == null) first = .{ .source = e.failure };
            continue;
        }
        const list = e.module.?.requests;
        for (0..list.len) |i| {
            const r = list[list.len - 1 - i];
            if (try l.find(w, e, r)) |x| {
                try todo.append(w.a, x);
            } else if (first == null) first = .{ .source = try unresolved(w, .{ .string = r.spec }) };
        }
    }
    return first;
}

fn unresolved(w: *World, spec: Value) Error!Value {
    if (w.rt.throwType("Failed to resolve module specifier \"{f}\"", .{w.rt.fmtStr(spec.string)}) != error.Throw) return error.OutOfMemory;
    const v = try w.rt.catchValue();
    try w.rt.rootValue(v);
    return v;
}

fn run(w: *World, m: *js.Module) Error!void {
    const rt = w.rt;
    js.module.link(rt, m) catch |e| {
        if (e != error.Throw) return e;
        return w.report(try rt.catchValue());
    };
    w.depth += 1;
    const p = js.module.evaluate(rt, m) catch |e| {
        w.depth -= 1;
        return e;
    };
    w.depth -= 1;
    try rt.heap.root(&p.cell);
    const f = try js.function.newNative(rt, rejected, "", 1, 0, &.{});
    try rt.heap.root(&f.cell);
    try js.promise.thenNative(rt, p, .undefined, .{ .object = f });
}

fn rejected(rt: *Runtime, c: *const Call) Error!Value {
    try bind.ofRuntime(rt).report(c.arg(0));
    return .undefined;
}

// ---- modules ----------------------------------------------------------------------------------------------------

/// What the module of this kind at `u` goes by. Null for a kind that is not known.
fn keyOf(w: *World, a: std.mem.Allocator, u: []const u8, kind: ?*js.string.String) Error!?[]const u8 {
    const k = kind orelse return bare(u);
    for ([_]Made{ .json, .text, .css }) |m| if ((try k.view(w.rt)).eqlAscii(@tagName(m))) return try std.mem.concat(a, u8, &.{ bare(u), "#", @tagName(m) });
    return null;
}

fn unknownKind(w: *World, kind: *js.string.String) Error!Value {
    if (w.rt.throwType("\"{f}\" is not a module type that is supported", .{w.rt.fmtStr(kind)}) != error.Throw) return error.OutOfMemory;
    const v = try w.rt.catchValue();
    try w.rt.rootValue(v);
    return v;
}

/// The module with the key `key`, asked for if it is new. Then `integrity` says what it must be; if that is
/// empty, the import map does.
fn module(w: *World, key: []const u8, integrity: []const u8) Error!*Entry {
    const l = &w.loader;
    if (l.modules.get(key)) |e| return e;
    if (l.modules.count() >= policy.limits.modules) return w.rt.throwRange("The page has too many modules", .{});
    const e = try added(w, key);
    e.integrity = try w.a.dupe(u8, if (integrity.len > 0) integrity else for (l.integrity.items) |x| {
        if (std.mem.eql(u8, x[0], bare(key))) break x[1];
    } else "");
    ask(w, e) catch |x| {
        if (x != error.Throw) return x;
        _ = try w.rt.catchValue();
        try notLoaded(w, e, "The page has too many requests waiting");
    };
    return e;
}

fn added(w: *World, key: []const u8) Error!*Entry {
    const e = try w.a.create(Entry);
    errdefer w.a.destroy(e);
    const at = std.mem.indexOfScalar(u8, key, '#');
    e.* = .{ .url = try w.a.dupe(u8, key), .made = if (at) |i| std.meta.stringToEnum(Made, key[i + 1 ..]).? else .javascript };
    errdefer w.a.free(e.url);
    try w.loader.modules.put(w.a, e.url, e);
    return e;
}

fn ask(w: *World, e: *Entry) Error!void {
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = url_mod.parse(arena.allocator(), e.url, null) catch |x| return if (x == error.OutOfMemory) error.OutOfMemory else notLoaded(w, e, "The address is malformed");
    // It would hand the page a file's text or data.
    if (w.reads_nothing and e.made != .javascript) return notLoaded(w, e, "A page from a single file may not read other files");
    if (!policy.mayLoadCode(policy.rules, w.page_url, &u)) return notLoaded(w, e, elsewhere);
    _ = try request.ask(w, .{ .id = 0, .kind = .script, .url = bare(e.url) }, try bind.string(w.rt, e.url), null, moduleCame);
}

fn notLoaded(w: *World, e: *Entry, why: []const u8) Error!void {
    try request.told(w, "Module not loaded", bare(e.url), why);
    e.state = .failed;
}

fn moduleCame(w: *World, a: Value, answer: *const host.Answer) Error!void {
    const key = try bind.text(w.rt, a);
    defer key.deinit();
    const e = w.loader.modules.get(key.s).?;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const kind = try typeOf(arena.allocator(), answer);
    const why = failureOf(answer, e.integrity) orelse @as(?[]const u8, switch (e.made) {
        .javascript => if (!isJavaScript("", if (kind) |k| k.essence else "")) "The answer is not JavaScript by its Content-Type" else null,
        .json => if (!mime.isJson(kind)) "The answer is not JSON by its Content-Type" else null,
        .css => if (!mime.isEssence(kind, "text/css")) "The answer is not CSS by its Content-Type" else null,
        .text => null,
    });
    if (why) |x| {
        try notLoaded(w, e, x);
    } else {
        if (answer.redirected) e.final = try w.a.dupe(u8, bare(answer.url));
        // A module is UTF-8 whatever its server says.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(w.a);
        _ = try charset.decodeRaw(w.a, &text, if (std.mem.startsWith(u8, answer.body, "\xEF\xBB\xBF")) answer.body[3..] else answer.body, "utf-8");
        try compile(w, e, text.items, 1);
    }
    try settle(w);
}

fn parse(w: *World, e: *const Entry, s: *js.string.String, source: []const u8) Error!*js.Module {
    const rt = w.rt;
    const m = try switch (e.made) {
        .javascript => js.module.compile(rt, s),
        .json => js.module.json(rt, s),
        .text => js.module.fixed(rt, .str(s)),
        .css => js.module.fixed(rt, try @import("cssom.zig").ofText(w, source, e.base())),
    };
    try js.module.checkAttributes(rt, m);
    return m;
}

fn compile(w: *World, e: *Entry, source: []const u8, line: u32) Error!void {
    const rt = w.rt;
    const s = try js.string.fromUtf8(rt, source);
    try rt.heap.root(&s.cell);
    try w.addScript(s, if (w.loader.modules.get(e.url) == e) e.base() else "", line, e.base());
    const m = parse(w, e, s, source) catch |x| {
        if (x != error.Throw) return x;
        e.failure = try rt.catchValue();
        e.is_syntax = true;
        e.state = .failed;
        return;
    };
    const name = try bind.string(rt, e.base());
    m.host_data = name;
    e.module = m;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try a.alloc([]const u8, m.requests.len);
    // A name that leads nowhere, or a kind there is none of, is an error in the file that has it.
    const bad: ?Value = for (m.requests, list) |r, *k| {
        const u = try resolve(w, a, e.base(), .{ .string = r.spec }) orelse break try unresolved(w, .{ .string = r.spec });
        k.* = try keyOf(w, a, u, r.kind) orelse break try unknownKind(w, r.kind.?);
    } else null;
    if (bad) |v| {
        e.failure = v;
        e.is_syntax = true;
        e.state = .failed;
        return;
    }
    e.state = .ready;
    // Ask for all it imports at once.
    for (list) |u| _ = try module(w, u, "");
}

/// Finish the `import()`s whose modules are all there.
fn settle(w: *World) Error!void {
    const l = &w.loader;
    const rt = w.rt;
    var i: usize = 0;
    while (i < l.imports.items.len) {
        const x = l.imports.items[i];
        const st = try l.status(w, x.entry);
        if (st == .loading) {
            i += 1;
            continue;
        }
        _ = l.imports.orderedRemove(i);
        try finish(rt, x, st == .failed);
        // Running it may have added to the list.
        i = 0;
    }
}

fn finish(rt: *Runtime, x: Import, failed: bool) Error!void {
    const w = bind.ofRuntime(rt);
    try rt.heap.root(&x.promise.cell);
    if (!failed) return js.module.finishImport(rt, x.entry.module.?, x.promise);
    return js.promise.rejectPromise(rt, x.promise, switch ((try failureIn(w, x.entry)).?) {
        .source => |v| v,
        .missing => |e| try lost(w, e),
    });
}

/// What importing a file that did not come throws: an error of its own each time.
fn lost(w: *World, e: *const Entry) Error!Value {
    if (w.rt.throwType("Failed to fetch dynamically imported module: {s}", .{bare(e.url)}) != error.Throw) return error.OutOfMemory;
    return w.rt.catchValue();
}

/// The module a script element or an `import()` names, by its key. What did not come before is asked
/// for again.
fn wanted(w: *World, key: []const u8, integrity: []const u8) Error!*Entry {
    const l = &w.loader;
    const top = l.modules.get(key) orelse return module(w, key, integrity);
    while (l.retries < policy.limits.modules) {
        const e = switch (try failureIn(w, l.modules.get(top.url).?) orelse break) {
            .source => break,
            .missing => |x| x,
        };
        l.retries += 1;
        try l.inline_modules.append(w.a, e);
        _ = l.modules.remove(e.url);
        const next = try module(w, e.url, if (e == top) integrity else "");
        // Refused at once: asking for the rest is no use.
        if (next.state == .failed) break;
    }
    return l.modules.get(top.url).?;
}

/// The address `spec` names in a file at `from`. Null when it names none. From `a`.
fn resolve(w: *World, a: std.mem.Allocator, from: []const u8, spec: Value) Error!?[]const u8 {
    const t = try bind.text(w.rt, spec);
    defer t.deinit();
    try w.rt.tick(10 + (t.s.len + from.len) / 4 + w.loader.map.items.len);
    const s = try a.dupe(u8, t.s);
    const relative = std.mem.startsWith(u8, s, "/") or std.mem.startsWith(u8, s, "./") or std.mem.startsWith(u8, s, "../");
    const base = url_mod.parse(a, from, null) catch return if (relative) null else error.OutOfMemory;
    const u: ?Url = url_mod.parse(a, s, if (relative) &base else null) catch |e| switch (e) {
        error.InvalidUrl => null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const whole = if (u) |x| try x.toString(a) else s;
    var best: ?Mapped = null;
    for (w.loader.map.items) |m| {
        if (m.scope.len > 0 and !std.mem.eql(u8, m.scope, from) and !(std.mem.endsWith(u8, m.scope, "/") and std.mem.startsWith(u8, from, m.scope))) continue;
        const hit = std.mem.eql(u8, m.name, whole) or std.mem.endsWith(u8, m.name, "/") and std.mem.startsWith(u8, whole, m.name);
        // The narrowest scope that knows the name counts, and in it the longest name.
        if (hit and (best == null or m.scope.len > best.?.scope.len or m.scope.len == best.?.scope.len and m.name.len > best.?.name.len)) best = m;
    }
    const found = if (best) |m| try std.mem.concat(a, u8, &.{ m.to, whole[m.name.len..] }) else if (u == null) return null else whole;
    return bare(found);
}

/// An import map.
fn readMap(w: *World, source: []const u8) Error!void {
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    try w.rt.tick(source.len);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, source, .{}) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return request.told(w, "Import map not used", "", "It is not valid JSON");
    };
    if (v != .object) return;
    if (v.object.get("imports")) |x| try readNames(w, a, "", x);
    if (v.object.get("scopes")) |x| if (x == .object) {
        var it = x.object.iterator();
        while (it.next()) |s| {
            const u = try reflect.resolve(w, a, s.key_ptr.*) orelse continue;
            try readNames(w, a, try u.toString(a), s.value_ptr.*);
        }
    };
    if (v.object.get("integrity")) |x| if (x == .object) {
        var it = x.object.iterator();
        while (it.next()) |s| {
            if (s.value_ptr.* != .string or w.loader.integrity.items.len >= policy.limits.modules) continue;
            const u = try reflect.resolve(w, a, s.key_ptr.*) orelse continue;
            const key = try u.toString(w.a);
            errdefer w.a.free(key);
            const value = try w.a.dupe(u8, s.value_ptr.string);
            errdefer w.a.free(value);
            try w.loader.integrity.append(w.a, .{ key, value });
        }
    };
}

fn readNames(w: *World, a: std.mem.Allocator, scope: []const u8, list: std.json.Value) Error!void {
    if (list != .object) return;
    var it = list.object.iterator();
    while (it.next()) |x| {
        if (x.value_ptr.* != .string or x.key_ptr.len == 0 or w.loader.map.items.len >= policy.limits.modules) continue;
        const to = try reflect.resolve(w, a, x.value_ptr.string) orelse continue;
        const key = x.key_ptr.*;
        const local = std.mem.startsWith(u8, key, "/") or std.mem.startsWith(u8, key, "./") or std.mem.startsWith(u8, key, "../");
        const from = if (local) try (try reflect.resolve(w, a, key) orelse continue).toString(a) else key;
        const k = try w.a.dupe(u8, from);
        errdefer w.a.free(k);
        const u = try to.toString(w.a);
        errdefer w.a.free(u);
        const s = try w.a.dupe(u8, scope);
        errdefer w.a.free(s);
        try w.loader.map.append(w.a, .{ .scope = s, .name = k, .to = u });
    }
}

// ---- what the engine asks -------------------------------------------------------------------------------------------

fn worldOf(ctx: ?*anyopaque) *World {
    return @ptrCast(@alignCast(ctx.?));
}

fn addressOf(w: *World, m: ?*js.Module) Error![]const u8 {
    if (m) |x| {
        const t = try bind.text(w.rt, x.host_data);
        defer t.deinit();
        return w.a.dupe(u8, t.s);
    }
    return activeBase(w);
}

/// What the imports of the script that runs are relative to. The caller's to free.
pub fn activeBase(w: *World) Error![]const u8 {
    if (w.rt.active()) |c| {
        if (c.importer orelse c.module) |m| return addressOf(w, m);
        if (w.scriptOf(c.origin orelse c.source)) |x| if (x.base.len > 0) return w.a.dupe(u8, x.base);
    }
    return (try w.base()).toString(w.a);
}

/// `load_module`: everything a module imports is there before it is linked.
pub fn get(ctx: ?*anyopaque, rt: *Runtime, referrer: ?*js.Module, r: js.module.Request) Error!*js.Module {
    const w = worldOf(ctx);
    const from = try addressOf(w, referrer);
    defer w.a.free(from);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = try resolve(w, arena.allocator(), from, .{ .string = r.spec }) orelse return rt.throwValue(try unresolved(w, .{ .string = r.spec }));
    const key = try keyOf(w, arena.allocator(), u, r.kind) orelse return rt.throwValue(try unknownKind(w, r.kind.?));
    const e = w.loader.modules.get(key) orelse return rt.throwType("Module not loaded: {s}", .{u});
    return e.module orelse rt.throwValue(if (e.state == .failed and !e.is_syntax) try lost(w, e) else e.failure);
}

/// `import_module`.
pub fn import(ctx: ?*anyopaque, rt: *Runtime, referrer: ?*js.Module, r: js.module.Request, p: *Object) Error!void {
    const w = worldOf(ctx);
    const from = try addressOf(w, referrer);
    defer w.a.free(from);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = try resolve(w, arena.allocator(), from, .{ .string = r.spec }) orelse return js.promise.rejectPromise(rt, p, try unresolved(w, .{ .string = r.spec }));
    const key = try keyOf(w, arena.allocator(), u, r.kind) orelse return js.promise.rejectPromise(rt, p, try unknownKind(w, r.kind.?));
    const e = try wanted(w, key, "");
    const st = try w.loader.status(w, e);
    if (st != .loading) return finish(rt, .{ .entry = e, .promise = p }, st == .failed);
    try w.loader.imports.append(w.a, .{ .entry = e, .promise = p });
}

/// `import_meta`.
pub fn meta(_: ?*anyopaque, rt: *Runtime, m: *js.Module, o: *Object) Error!void {
    try o.put(rt, try bind.keyOf(rt, "url"), m.host_data, .all);
    const f = try js.function.newNative(rt, metaResolve, "resolve", 1, 0, &.{m.host_data});
    try rt.heap.root(&f.cell);
    try o.put(rt, try bind.keyOf(rt, "resolve"), .{ .object = f }, .all);
}

fn metaResolve(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    const from = try bind.text(rt, c.native().slots[0]);
    defer from.deinit();
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = try resolve(w, arena.allocator(), from.s, .{ .string = s }) orelse return rt.throwValue(try unresolved(w, .{ .string = s }));
    return bind.string(rt, u);
}

// ---- of script elements ------------------------------------------------------------------------------------------------

/// `async` says how the script will be loaded: a script made by a script does not wait its turn
/// until it is told to.
fn isAsync(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    if (c.native().magic == 0) return bind.boolean(w.doc.attr(id, "async") != null or !w.doc.get(id).script.in_order);
    w.doc.get(id).script.in_order = true;
    try element.setFlag(w, id, "async", rt.toBoolean(c.arg(0)));
    return .undefined;
}

fn supports(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    for ([_][]const u8{ "classic", "module", "importmap" }) |x| if (std.mem.eql(u8, x, t.s)) return bind.boolean(true);
    return bind.boolean(false);
}

pub const script_attributes = [_]bind.Attribute{.{ .name = "async", .get = isAsync, .set = isAsync, .set_magic = 1 }};
pub const script_statics = [_]bind.Method{.{ .name = "supports", .f = supports, .len = 1 }};
