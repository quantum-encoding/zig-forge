//! Addresses and their parts: `URL`, `URLSearchParams`, and the same parts on links and `location`.
//! WHATWG URL §6, HTML §4.6.3.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const url_mod = @import("../url.zig");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const element = @import("element.zig");
const forms = @import("forms.zig");
const pairs = @import("pairs.zig");
const reflect = @import("reflect.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Url = url_mod.Url;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

pub const Part = enum { href, origin, protocol, username, password, host, hostname, port, pathname, search, hash };

/// One part of an address, as text from `a`.
pub fn partOf(a: Allocator, u: *const Url, p: Part) error{OutOfMemory}![]const u8 {
    return switch (p) {
        .href => u.toString(a),
        .origin => {
            // An object URL has the origin of the page that made it.
            if (std.mem.eql(u8, u.scheme, "blob")) if (url_mod.parse(a, u.path, null) catch |e| switch (e) {
                error.InvalidUrl => null,
                error.OutOfMemory => return error.OutOfMemory,
            }) |inner| return inner.originString(a);
            if (!special(u.scheme) or std.mem.eql(u8, u.scheme, "file")) return "null";
            const o: Url = .{ .scheme = u.scheme, .host = u.host, .port = u.port };
            return o.toString(a);
        },
        .protocol => std.mem.concat(a, u8, &.{ u.scheme, ":" }),
        .username => u.username,
        .password => u.password,
        .hostname => u.host orelse "",
        .port => if (u.port) |n| std.fmt.allocPrint(a, "{d}", .{n}) else "",
        .host => if (u.port) |n| std.fmt.allocPrint(a, "{s}:{d}", .{ u.host orelse "", n }) else u.host orelse "",
        .pathname => u.path,
        .search => if (u.query) |q| (if (q.len == 0) "" else std.mem.concat(a, u8, &.{ "?", q })) else "",
        .hash => if (u.fragment) |f| (if (f.len == 0) "" else std.mem.concat(a, u8, &.{ "#", f })) else "",
    };
}

fn special(s: []const u8) bool {
    return url_mod.defaultPort(s) != null or std.mem.eql(u8, s, "file");
}

/// The address with one part replaced, or null where the standard leaves it as it is.
pub fn with(a: Allocator, u: *const Url, p: Part, v_in: []const u8) error{OutOfMemory}!?Url {
    // The parser drops these wherever they stand.
    var clean: std.ArrayList(u8) = .empty;
    for (v_in) |c| if (c != '\t' and c != '\n' and c != '\r') try clean.append(a, c);
    const v = clean.items;
    var n = u.*;
    switch (p) {
        .origin => return null,
        .href => return parsed(a, v_in, null),
        .hash => {
            if (v_in.len == 0) {
                n.fragment = null;
                return n;
            }
            const s = try escape(a, if (v.len > 0 and v[0] == '#') v[1..] else v, "");
            const x = try parsed(a, try std.mem.concat(a, u8, &.{ "http://x/#", s }), null) orelse return null;
            n.fragment = x.fragment;
            return n;
        },
        .search => {
            if (v_in.len == 0) {
                n.query = null;
                return n;
            }
            const s = if (v.len > 0 and v[0] == '?') v[1..] else v;
            const full = try std.mem.concat(a, u8, &.{ if (special(u.scheme)) "http://x/?" else "x://x/?", try escape(a, s, "#") });
            n.query = (try parsed(a, full, null) orelse return null).query;
            return n;
        },
        .pathname => {
            if (u.is_opaque) return null;
            const s = try escape(a, v, "?#");
            const slash = s.len > 0 and (s[0] == '/' or special(u.scheme) and s[0] == '\\');
            const x = try parsed(a, try std.mem.concat(a, u8, &.{ if (special(u.scheme)) "http://x" else "x://x", if (slash or s.len == 0 and (u.host != null or special(u.scheme))) "" else "/", s }), null) orelse return null;
            n.path = x.path;
            return n;
        },
        .username, .password => {
            if (u.host == null or u.host.?.len == 0 or std.mem.eql(u8, u.scheme, "file")) return null;
            var s: std.ArrayList(u8) = .empty;
            for (v_in) |c| if (c <= 0x20 or c > 0x7e or std.mem.indexOfScalar(u8, "\"#<>?^`{}/:;=@[\\]|", c) != null) try s.print(a, "%{X:0>2}", .{c}) else try s.append(a, c);
            if (p == .username) n.username = s.items else n.password = s.items;
            return n;
        },
        .port => {
            if (u.host == null or u.host.?.len == 0 or std.mem.eql(u8, u.scheme, "file")) return null;
            if (v_in.len == 0) {
                n.port = null;
                return n;
            }
            var i: usize = 0;
            while (i < v.len and std.ascii.isDigit(v[i])) i += 1;
            if (i == 0) return null;
            const x = std.fmt.parseInt(u16, std.mem.trimStart(u8, v[0 .. i - 1], "0"), 10) catch if (i == 1 or std.mem.trimStart(u8, v[0 .. i - 1], "0").len == 0) 0 else return null;
            const full = @as(u32, x) * 10 + (v[i - 1] - '0');
            if (full > 65535) return null;
            const port: u16 = @intCast(full);
            n.port = if (url_mod.defaultPort(u.scheme) == port) null else port;
            return n;
        },
        .host, .hostname => {
            if (u.is_opaque) return null;
            var end = v.len;
            for (v, 0..) |c, i| if (c == '/' or c == '?' or c == '#' or c == '\\' and special(u.scheme)) {
                end = i;
                break;
            };
            var s = v[0..end];
            if (std.mem.indexOfScalar(u8, s, '@') != null) return null;
            var port: ?[]const u8 = null;
            var depth: u32 = 0;
            for (s, 0..) |c, i| {
                if (c == '[') depth += 1;
                if (c == ']') depth -|= 1;
                if (c == ':' and depth == 0) {
                    if (p == .hostname) return null;
                    port = s[i + 1 ..];
                    s = s[0..i];
                    break;
                }
            }
            if (port != null and std.mem.eql(u8, u.scheme, "file")) return null;
            if (s.len == 0 and (special(u.scheme) and !std.mem.eql(u8, u.scheme, "file") or port != null or u.username.len + u.password.len > 0 or u.port != null)) return null;
            const x = try parsed(a, try std.mem.concat(a, u8, &.{ u.scheme, "://", s, "/" }), null) orelse return null;
            n.host = x.host;
            if (port) |t| if (try with(a, &n, .port, t)) |y| if (t.len > 0) return y;
            return n;
        },
        .protocol => {
            const s = v[0 .. std.mem.indexOfScalar(u8, v, ':') orelse v.len];
            if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return null;
            for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
            const low = try std.ascii.allocLowerString(a, s);
            if (special(low) != special(u.scheme)) return null;
            const file = std.mem.eql(u8, low, "file");
            if (file and (u.username.len + u.password.len > 0 or u.port != null)) return null;
            if (std.mem.eql(u8, u.scheme, "file") and (u.host == null or u.host.?.len == 0)) return null;
            n.scheme = low;
            if (n.port != null and n.port == url_mod.defaultPort(low)) n.port = null;
            return n;
        },
    }
}

fn parsed(a: Allocator, s: []const u8, base: ?*const Url) error{OutOfMemory}!?Url {
    return url_mod.parse(a, s, base) catch |e| switch (e) {
        error.InvalidUrl => null,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// `these` and what the parser would take off the ends.
fn escape(a: Allocator, s: []const u8, these: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| if (c <= 0x20 or std.mem.indexOfScalar(u8, these, c) != null) try out.print(a, "%{X:0>2}", .{c}) else try out.append(a, c);
    return out.items;
}

/// All of `u` from `a`.
pub fn copy(a: Allocator, u: *const Url) error{OutOfMemory}!Url {
    var n = u.*;
    inline for (.{ "scheme", "username", "password", "path" }) |f| @field(n, f) = try a.dupe(u8, @field(u, f));
    inline for (.{ "host", "query", "fragment" }) |f| @field(n, f) = if (@field(u, f)) |s| try a.dupe(u8, s) else null;
    return n;
}

// ---- links -------------------------------------------------------------------------------------------------

fn linkPart(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const p: Part = @enumFromInt(c.native().magic);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const href = w.doc.attr(id, "href");
    const u = if (href) |h| try reflect.resolve(w, a, h) else null;
    return bind.string(rt, if (u) |x| try partOf(a, &x, p) else if (p == .protocol) ":" else "");
}

fn setLinkPart(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try reflect.resolve(w, a, w.doc.attr(id, "href") orelse return .undefined) orelse return .undefined;
    const n = try with(a, &u, @enumFromInt(c.native().magic), t.s) orelse return .undefined;
    try element.setAttr(w, id, .none, "href", try n.toString(a));
    return .undefined;
}

fn parts(comptime get: js.NativeFn, comptime set: js.NativeFn, comptime without: []const Part) [std.enums.values(Part).len - without.len]bind.Attribute {
    const all = std.enums.values(Part);
    var out: [all.len - without.len]bind.Attribute = undefined;
    var n: usize = 0;
    for (all) |p| {
        if (std.mem.indexOfScalar(Part, without, p) != null) continue;
        out[n] = .{ .name = @tagName(p), .get = get, .set = if (p == .origin) null else set, .magic = @intFromEnum(p) };
        n += 1;
    }
    return out;
}

/// `href` stands with the reflected attributes.
pub const link_attributes = parts(linkPart, setLinkPart, &.{.href});

fn linkText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const h = w.doc.attr(try element.this(rt, c), "href") orelse return bind.string(rt, "");
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const u = try reflect.resolve(w, arena.allocator(), h) orelse return bind.string(rt, h);
    return bind.string(rt, try u.toString(arena.allocator()));
}

pub const link_methods = [_]bind.Method{.{ .name = "toString", .f = linkText }};

// ---- URL ------------------------------------------------------------------------------------------------------

pub const UrlObject = struct {
    world: *World,
    object: *js.Object = undefined,
    arena: std.heap.ArenaAllocator,
    url: Url,
    params: ?*Params = null,

    pub fn trace(u: *UrlObject, h: *js.Heap) void {
        if (u.params) |p| h.visit(&p.object.cell);
    }

    pub fn deinit(u: *UrlObject) void {
        u.arena.deinit();
    }

    fn put(u: *UrlObject, new: *const Url) Error!void {
        var arena: std.heap.ArenaAllocator = .init(u.world.a);
        errdefer arena.deinit();
        const own = try copy(arena.allocator(), new);
        u.arena.deinit();
        u.arena = arena;
        u.url = own;
    }
};

/// `new URL(text, base)`, or null when it is no address.
fn read(w: *World, a: Allocator, c: *const Call) Error!?Url {
    const rt = w.rt;
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    var base: ?Url = null;
    if (c.arg(1) != .undefined) {
        const b = try bind.text(rt, c.args[1]);
        defer b.deinit();
        base = try parsed(a, try a.dupe(u8, b.s), null) orelse return null;
    }
    return parsed(a, try a.dupe(u8, t.s), if (base) |*b| b else null);
}

fn constructUrl(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .URL);
    try rt.heap.root(&proto.cell);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    var taken = false;
    defer if (!taken) arena.deinit();
    const u = try read(w, arena.allocator(), c) orelse return rt.throwType("Failed to construct 'URL': Invalid URL", .{});
    taken = true;
    return .{ .object = (try bind.make(UrlObject, w, proto, .{ .world = w, .arena = arena, .url = u })).object };
}

fn parseUrl(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    var taken = false;
    defer if (!taken) arena.deinit();
    const u = try read(w, arena.allocator(), c);
    if (c.native().magic == 1) return bind.boolean(u != null);
    if (u == null) return .null;
    taken = true;
    return .{ .object = (try bind.makeAs(UrlObject, w, .URL, .{ .world = w, .arena = arena, .url = u.? })).object };
}

fn urlPart(rt: *Runtime, c: *const Call) Error!Value {
    const u = try bind.self(UrlObject, rt, c);
    var arena: std.heap.ArenaAllocator = .init(u.world.a);
    defer arena.deinit();
    return bind.string(rt, try partOf(arena.allocator(), &u.url, @enumFromInt(c.native().magic)));
}

fn setUrlPart(rt: *Runtime, c: *const Call) Error!Value {
    const u = try bind.self(UrlObject, rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    const p: Part = @enumFromInt(c.native().magic);
    var arena: std.heap.ArenaAllocator = .init(u.world.a);
    defer arena.deinit();
    const n = try with(arena.allocator(), &u.url, p, t.s) orelse {
        if (p == .href) return rt.throwType("Failed to set the 'href' property on 'URL': Invalid URL", .{});
        return .undefined;
    };
    try u.put(&n);
    if (p == .href or p == .search) if (u.params) |x| try x.fill(u.url.query orelse "");
    return .undefined;
}

fn searchParams(rt: *Runtime, c: *const Call) Error!Value {
    const u = try bind.self(UrlObject, rt, c);
    if (u.params == null) {
        const p = try bind.makeAs(Params, u.world, .URLSearchParams, .{ .world = u.world, .arena = .init(u.world.a), .of = u });
        try p.fill(u.url.query orelse "");
        u.params = p;
    }
    return .{ .object = u.params.?.object };
}

// ---- URLSearchParams ---------------------------------------------------------------------------------------------

pub const Params = struct {
    world: *World,
    object: *js.Object = undefined,
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(pairs.Pair) = .empty,
    of: ?*UrlObject = null,

    pub fn trace(p: *Params, h: *js.Heap) void {
        if (p.of) |u| h.visit(&u.object.cell);
    }

    pub fn deinit(p: *Params) void {
        p.arena.deinit();
    }

    pub fn pair(p: *Params, i: usize) Error!?[2]Value {
        if (i >= p.list.items.len) return null;
        const rt = p.world.rt;
        const x = p.list.items[i];
        const name = try bind.string(rt, x.name);
        try rt.rootValue(name);
        return .{ name, try bind.string(rt, x.value) };
    }

    /// Replace everything by what `s` says, `a=1&b=2`.
    pub fn fill(p: *Params, s: []const u8) Error!void {
        _ = p.arena.reset(.free_all);
        p.list = .empty;
        const a = p.arena.allocator();
        var it = std.mem.splitScalar(u8, s, '&');
        while (it.next()) |x| {
            if (x.len == 0) continue;
            try p.world.rt.tick(1 + x.len / 8);
            const eq = std.mem.indexOfScalar(u8, x, '=') orelse x.len;
            try p.list.append(a, .{ .name = try decode(a, x[0..eq]), .value = try decode(a, x[@min(eq + 1, x.len)..]) });
        }
    }

    fn write(p: *Params, a: Allocator) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (p.list.items, 0..) |x, i| {
            if (i > 0) try out.append(a, '&');
            try forms.encode(&out, a, x.name);
            try out.append(a, '=');
            try forms.encode(&out, a, x.value);
        }
        return out.items;
    }

    /// Tell the address these are the query of.
    fn changed(p: *Params) Error!void {
        const u = p.of orelse return;
        var arena: std.heap.ArenaAllocator = .init(p.world.a);
        defer arena.deinit();
        var n = u.url;
        const s = try p.write(arena.allocator());
        n.query = if (s.len == 0) null else s;
        try u.put(&n);
    }
};

/// `application/x-www-form-urlencoded` back to text; what is no UTF-8 becomes U+FFFD.
fn decode(a: Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    const plus = try a.dupe(u8, s);
    std.mem.replaceScalar(u8, plus, '+', ' ');
    const raw = try url_mod.percentDecode(a, plus);
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    return std.fmt.allocPrint(a, "{f}", .{std.unicode.fmtUtf8(raw)});
}

fn constructParams(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .URLSearchParams);
    try rt.heap.root(&proto.cell);
    const p = try bind.make(Params, w, proto, .{ .world = w, .arena = .init(w.a) });
    const v = c.arg(0);
    if (v == .object) {
        try pairs.read(w, p.arena.allocator(), v, false, &p.list);
    } else if (v != .undefined) {
        const t = try bind.text(rt, v);
        defer t.deinit();
        try p.fill(if (t.s.len > 0 and t.s[0] == '?') t.s[1..] else t.s);
    }
    return .{ .object = p.object };
}

const Op = enum { get, getAll, has, append, set, delete, sort, toString, size };

fn params(rt: *Runtime, c: *const Call) Error!Value {
    const p = try bind.self(Params, rt, c);
    const a = p.arena.allocator();
    const op: Op = @enumFromInt(c.native().magic);
    switch (op) {
        .size => return bind.number(p.list.items.len),
        .toString => {
            var arena: std.heap.ArenaAllocator = .init(p.world.a);
            defer arena.deinit();
            return bind.string(rt, try p.write(arena.allocator()));
        },
        .sort => {
            std.mem.sort(pairs.Pair, p.list.items, {}, struct {
                fn less(_: void, x: pairs.Pair, y: pairs.Pair) bool {
                    return before16(x.name, y.name);
                }
            }.less);
            try p.changed();
            return .undefined;
        },
        else => {},
    }
    try bind.need(rt, c, if (op == .append or op == .set) 2 else 1);
    const name = try bind.text(rt, c.args[0]);
    defer name.deinit();
    const value: ?bind.Text = if (c.arg(1) == .undefined and op != .append and op != .set) null else try bind.text(rt, c.arg(1));
    defer if (value) |v| v.deinit();
    try rt.tick(p.list.items.len);
    switch (op) {
        .get => {
            for (p.list.items) |x| if (std.mem.eql(u8, x.name, name.s)) return bind.string(rt, x.value);
            return .null;
        },
        .getAll => {
            const out = try rt.newArray(&.{});
            try rt.heap.root(&out.cell);
            var n: u32 = 0;
            for (p.list.items) |x| if (std.mem.eql(u8, x.name, name.s)) {
                try out.put(rt, .{ .index = n }, try bind.string(rt, x.value), .all);
                n += 1;
            };
            return .{ .object = out };
        },
        .has => {
            for (p.list.items) |x| if (std.mem.eql(u8, x.name, name.s) and (value == null or std.mem.eql(u8, x.value, value.?.s))) return .{ .bool = true };
            return .{ .bool = false };
        },
        .append => try p.list.append(a, .{ .name = try a.dupe(u8, name.s), .value = try a.dupe(u8, value.?.s) }),
        .set, .delete => {
            var done = false;
            var i: usize = 0;
            while (i < p.list.items.len) {
                const x = &p.list.items[i];
                if (!std.mem.eql(u8, x.name, name.s) or op == .delete and value != null and !std.mem.eql(u8, x.value, value.?.s)) {
                    i += 1;
                } else if (op == .set and !done) {
                    x.value = try a.dupe(u8, value.?.s);
                    done = true;
                    i += 1;
                } else _ = p.list.orderedRemove(i);
            }
            if (op == .set and !done) try p.list.append(a, .{ .name = try a.dupe(u8, name.s), .value = try a.dupe(u8, value.?.s) });
        },
        else => unreachable,
    }
    try p.changed();
    return .undefined;
}

/// Order by UTF-16 units, where characters beyond the first plane come before U+E000.
fn before16(x: []const u8, y: []const u8) bool {
    const n = std.mem.indexOfDiff(u8, x, y) orelse return false;
    if (n >= x.len or n >= y.len) return x.len < y.len;
    const p = x[n];
    const q = y[n];
    if ((p >= 0xF0) != (q >= 0xF0) and p >= 0xEE and q >= 0xEE) return p >= 0xF0;
    return p < q;
}

fn op_(comptime o: Op, comptime len: u32) bind.Method {
    return .{ .name = @tagName(o), .f = params, .len = len, .magic = @intFromEnum(o) };
}

pub const interfaces = [_]bind.Interface{
    .{
        .id = .URL,
        .construct = constructUrl,
        .len = 1,
        .attributes = &(parts(urlPart, setUrlPart, &.{}) ++ [_]bind.Attribute{.{ .name = "searchParams", .get = searchParams }}),
        .methods = &.{ .{ .name = "toString", .f = urlPart, .magic = @intFromEnum(Part.href) }, .{ .name = "toJSON", .f = urlPart, .magic = @intFromEnum(Part.href) } },
        .statics = &.{ .{ .name = "canParse", .f = parseUrl, .len = 1, .magic = 1 }, .{ .name = "parse", .f = parseUrl, .len = 1 }, .{ .name = "createObjectURL", .f = blob.objectUrl, .len = 1 }, .{ .name = "revokeObjectURL", .f = blob.objectUrl, .len = 1, .magic = 1 } },
    },
    .{
        .id = .URLSearchParams,
        .construct = constructParams,
        .attributes = &.{.{ .name = "size", .get = params, .magic = @intFromEnum(Op.size) }},
        .methods = &([_]bind.Method{ op_(.get, 1), op_(.getAll, 1), op_(.has, 1), op_(.append, 2), op_(.set, 2), op_(.delete, 1), op_(.sort, 0), op_(.toString, 0) } ++ pairs.methods(Params)),
    },
};
