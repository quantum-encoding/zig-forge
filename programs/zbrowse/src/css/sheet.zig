//! Style sheets: rules, nesting, and the at-rules that decide whether rules apply
//! (`@media`, `@supports`, `@layer`, `@import`). Conditions are settled while parsing, for the
//! viewport and colour scheme in `Env`; a change of either means parsing again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tk = @import("tokenizer.zig");
const values = @import("values.zig");
const props = @import("props.zig");
const selector = @import("selector.zig");
const Token = tk.Token;
const Reader = values.Reader;

pub const Env = struct {
    /// Viewport in CSS pixels.
    width: f32 = 1000,
    height: f32 = 800,
    dark: bool = false,
    /// Device pixels per CSS pixel.
    density: f32 = 1,
    /// Font size that `em` in a condition refers to.
    em: f32 = 16,
};

pub const Rule = struct {
    selector: selector.Complex,
    decls: []const props.Decl,
    /// Later rules win ties.
    order: u32,
    /// Cascade layer; `unlayered` is above every named one.
    layer: u16,
    /// The `@container` blocks it stands in, innermost first.
    container: ?*const Query = null,
};

/// One `@container` condition, tested against the containers around each element.
pub const Query = struct {
    outer: ?*const Query,
    /// The container's name; empty for the nearest that will do.
    name: []const u8 = "",
    toks: []const Token,
    /// It asks about height, which only containers with `container-type: size` answer.
    tall: bool = false,

    /// `env` holds the container's content box for the window's size.
    pub fn holds(q: *const Query, env: Env) bool {
        var r: Reader = .{ .toks = q.toks };
        return r.done() or (mediaCondition(&r, env, 0) orelse false);
    }
};

pub const unlayered: u16 = std.math.maxInt(u16);

pub const Import = struct {
    url: []const u8,
    layer: u16,
    /// Rules of the import take these order numbers, ahead of the sheet's own.
    sheet: u32 = 0,
};

pub const limits = struct {
    pub const max_bytes = 8 << 20;
    pub const max_rules = 200_000;
    pub const max_nesting = 32;
    pub const max_imports = 32;
    pub const max_faces = 512;
    pub const max_registered = 4096;
};

/// Rules of all of a page's sheets, in cascade order.
pub const Rules = struct {
    arena: Allocator,
    gpa: Allocator,
    env: Env,
    list: std.ArrayList(Rule) = .empty,
    imports: std.ArrayList(Import) = .empty,
    layers: std.ArrayList([]const u8) = .empty,
    order: u32 = 0,
    /// A rule set `color-scheme` to something with `dark` in it.
    dark_scheme: bool = false,
    font_faces: std.ArrayList(FontFace) = .empty,
    /// `@property` registrations by name.
    registered: std.StringHashMapUnmanaged(Registered) = .empty,
    /// Names of `@keyframes`.
    keyframes: std.StringHashMapUnmanaged(void) = .empty,
    /// Some rule waits for a container's size.
    uses_container: bool = false,
    /// Some rule asks a container for something other than its size.
    odd_query: bool = false,
    /// Lengths are given in shares of a container, as `50cqw` is.
    uses_container_units: bool = false,

    pub const Registered = struct { initial: ?[]const u8 = null, inherits: bool = true };

    pub const FontFace = struct {
        /// In lower case.
        family: []const u8 = "",
        /// The first file of a kind that can be read; null for a face of installed fonts only.
        url: ?[]const u8 = null,
        /// It names files, but none that can be read.
        unreadable: bool = false,
        weight: [2]f32 = .{ 400, 400 },
        italic: bool = false,
        ranges: []const [2]u21 = &.{},
    };

    pub fn init(arena: Allocator, gpa: Allocator, env: Env) Rules {
        return .{ .arena = arena, .gpa = gpa, .env = env };
    }

    pub fn deinit(s: *Rules) void {
        s.list.deinit(s.gpa);
        s.* = undefined;
    }

    /// Parse `text`, which must outlive the rules, and add what applies. Imports found are
    /// appended to `imports` for the caller to fetch.
    pub fn add(s: *Rules, text_in: []const u8, layer: u16, quirks: bool) Allocator.Error!void {
        const text = text_in[0..@min(text_in.len, limits.max_bytes)];
        var toks: std.ArrayList(Token) = .empty;
        defer toks.deinit(s.gpa);
        var t = tk.Tokenizer.init(s.arena, text);
        while (true) {
            const tok = try t.next();
            if (tok.kind == .eof) break;
            try toks.append(s.gpa, tok);
        }
        var p: Parser = .{ .rules = s, .text = text, .quirks = quirks };
        if (!s.uses_container_units) for ([_][]const u8{ "cqw", "cqh", "cqi", "cqb", "cqmin", "cqmax" }) |unit| {
            for (toks.items) |*k| if (k.kind == .dimension and eq(k.text, unit)) {
                s.uses_container_units = true;
            };
        };
        try p.rules_(toks.items, .{ .layer = layer, .layer_name = if (layer != unlayered and layer < s.layers.items.len) s.layers.items[layer] else "" }, 0);
    }

    /// Each layer's place in the cascade, weakest first. Layers rank in the order they were
    /// first named, except that a layer's own rules outrank those of the layers within it.
    pub fn layerRanks(s: *const Rules, a: Allocator) Allocator.Error![]const u16 {
        const names = s.layers.items;
        const ranks = try a.alloc(u16, names.len);
        @memset(ranks, 0);
        var next: u16 = 0;
        s.rankWithin("", ranks, &next, 0);
        return ranks;
    }

    fn rankWithin(s: *const Rules, outer: []const u8, ranks: []u16, next: *u16, depth: usize) void {
        for (s.layers.items, 0..) |n, i| {
            const dot = std.mem.lastIndexOfScalar(u8, n, '.');
            if (!std.mem.eql(u8, if (dot) |d| n[0..d] else "", outer)) continue;
            if (depth < limits.max_nesting) s.rankWithin(n, ranks, next, depth + 1);
            ranks[i] = next.*;
            next.* += 1;
        }
    }

    fn layerIndex(s: *Rules, name: []const u8) Allocator.Error!u16 {
        for (s.layers.items, 0..) |l, i| if (std.mem.eql(u8, l, name)) return @intCast(i);
        if (s.layers.items.len >= 1000) return 999;
        // `a.b` lies in `a`, which exists from then on too.
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| _ = try s.layerIndex(name[0..dot]);
        if (s.layers.items.len >= 1000) return 999;
        try s.layers.append(s.arena, try s.arena.dupe(u8, name));
        return @intCast(s.layers.items.len - 1);
    }
};

/// Declarations of a `style` attribute.
pub fn parseInline(arena: Allocator, text: []const u8, env: Env, quirks: bool) Allocator.Error![]const props.Decl {
    const toks = try tk.tokenize(arena, text);
    var rules = Rules.init(arena, arena, env);
    var p: Parser = .{ .rules = &rules, .text = text, .quirks = quirks };
    var out: std.ArrayList(props.Decl) = .empty;
    try p.block(toks, &out, null, limits.max_nesting);
    return out.items;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

const Scope = struct {
    layer: u16 = unlayered,
    layer_name: []const u8 = "",
    parent: ?[]const selector.Complex = null,
    container: ?*const Query = null,
    /// Whether this block's rules can still be preceded by an `@import`.
    top: bool = true,
};

const Parser = struct {
    rules: *Rules,
    text: []const u8,
    quirks: bool,

    fn ctx(p: *Parser) props.Context {
        return .{ .arena = p.rules.arena, .dark = p.rules.env.dark, .lengths = .{ .vw = p.rules.env.width, .vh = p.rules.env.height } };
    }

    /// Index just past the block that opens at `toks[open]`.
    fn blockEnd(toks: []const Token, open: usize) usize {
        var depth: usize = 0;
        var i = open;
        while (i < toks.len) : (i += 1) switch (toks[i].kind) {
            .open_curly, .open_paren, .open_square, .function => depth += 1,
            .close_curly, .close_paren, .close_square => {
                depth -|= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        };
        return toks.len;
    }

    fn inside(toks: []const Token, open: usize, end: usize) []const Token {
        const closed = end > open + 1 and toks[end - 1].kind == .close_curly;
        return toks[open + 1 .. if (closed) end - 1 else end];
    }

    /// Where a prelude or value that starts at `i` stops: a top-level `{`, `;` or the end.
    fn preludeEnd(toks: []const Token, start: usize) usize {
        var i = start;
        while (i < toks.len) switch (toks[i].kind) {
            .open_curly, .semicolon => return i,
            .open_paren, .open_square, .function => i = blockEnd(toks, i),
            else => i += 1,
        };
        return i;
    }

    fn rules_(p: *Parser, toks: []const Token, scope: Scope, depth: usize) Allocator.Error!void {
        if (depth > limits.max_nesting) return;
        var i: usize = 0;
        while (i < toks.len) {
            const t = toks[i];
            switch (t.kind) {
                .whitespace, .cdo, .cdc, .semicolon => {
                    i += 1;
                    continue;
                },
                .at_keyword => {
                    i = try p.atRule(toks, i, scope, depth, null);
                    continue;
                },
                else => {},
            }
            // A qualified rule; a stray `;` in its prelude is part of it.
            var end = i;
            while (end < toks.len and toks[end].kind != .open_curly) end = switch (toks[end].kind) {
                .open_paren, .open_square, .function => blockEnd(toks, end),
                else => end + 1,
            };
            if (end >= toks.len) return;
            const close = blockEnd(toks, end);
            try p.styleRule(toks[i..end], inside(toks, end, close), scope, depth);
            i = close;
        }
    }

    fn styleRule(p: *Parser, prelude: []const Token, body: []const Token, scope: Scope, depth: usize) Allocator.Error!void {
        if (depth > limits.max_nesting) return;
        const sp: selector.Parser = .{ .arena = p.rules.arena, .parent = scope.parent };
        const sels = try sp.list(prelude, scope.parent != null, 0) orelse return;
        var inner = scope;
        inner.parent = sels;
        // Nested rules come after the rule's own declarations in the cascade, so the
        // declarations take their order numbers first.
        const order = p.rules.order;
        p.rules.order += 1;
        var decls: std.ArrayList(props.Decl) = .empty;
        try p.block(body, &decls, inner, depth);
        if (decls.items.len > 0) try p.emit(sels, decls.items, order, scope);
    }

    fn emit(p: *Parser, sels: []const selector.Complex, decls: []const props.Decl, order: u32, scope: Scope) Allocator.Error!void {
        for (sels) |s| {
            if (s.pseudo == .other and s.across == null) continue;
            if (p.rules.list.items.len >= limits.max_rules) return;
            try p.rules.list.append(p.rules.gpa, .{ .selector = s, .decls = decls, .order = order, .layer = scope.layer, .container = scope.container });
        }
    }

    /// The contents of a style rule: declarations, and nested rules when `scope` is given.
    fn block(p: *Parser, toks: []const Token, out: *std.ArrayList(props.Decl), scope: ?Scope, depth: usize) Allocator.Error!void {
        var i: usize = 0;
        while (i < toks.len) {
            const t = toks[i];
            if (t.kind == .whitespace or t.kind == .semicolon) {
                i += 1;
                continue;
            }
            if (t.kind == .at_keyword) {
                i = try p.atRule(toks, i, scope orelse .{ .top = false }, depth, if (scope != null) out else null);
                continue;
            }
            var end = preludeEnd(toks, i);
            const custom = t.kind == .ident and std.mem.startsWith(u8, t.text, "--");
            if (end < toks.len and toks[end].kind == .open_curly) {
                const colon = afterSpace(toks, i + 1);
                if (!(custom and colon < toks.len and toks[colon].kind == .colon)) {
                    const close = blockEnd(toks, end);
                    if (scope) |s| try p.styleRule(toks[i..end], inside(toks, end, close), s, depth + 1);
                    i = close;
                    continue;
                }
                // A custom property may hold a block.
                while (end < toks.len and toks[end].kind != .semicolon) end = if (toks[end].kind == .open_curly) blockEnd(toks, end) else end + 1;
            }
            try p.declaration(toks[i..end], out);
            i = end + 1;
        }
    }

    fn afterSpace(toks: []const Token, start: usize) usize {
        var i = start;
        while (i < toks.len and toks[i].kind == .whitespace) i += 1;
        return i;
    }

    fn declaration(p: *Parser, toks: []const Token, out: *std.ArrayList(props.Decl)) Allocator.Error!void {
        if (toks[0].kind != .ident) return;
        const colon = afterSpace(toks, 1);
        if (colon >= toks.len or toks[colon].kind != .colon) return;
        var v = toks[colon + 1 ..];
        while (v.len > 0 and v[0].kind == .whitespace) v = v[1..];
        while (v.len > 0 and v[v.len - 1].kind == .whitespace) v = v[0 .. v.len - 1];
        var important = false;
        if (v.len >= 2 and v[v.len - 1].isIdent("important")) {
            var k = v.len - 2;
            while (k > 0 and v[k].kind == .whitespace) k -= 1;
            if (v[k].isDelim('!')) {
                important = true;
                v = v[0..k];
                while (v.len > 0 and v[v.len - 1].kind == .whitespace) v = v[0 .. v.len - 1];
            }
        }
        const name = toks[0].text;
        const raw = if (v.len > 0) p.text[v[0].start..v[v.len - 1].end] else "";
        const a = p.rules.arena;
        if (std.mem.startsWith(u8, name, "--")) {
            return out.append(a, .{ .kind = .custom, .name = name, .raw = raw, .important = important });
        }
        for (v) |t| switch (t.kind) {
            .function => if (eq(t.text, "var") or eq(t.text, "env")) {
                return out.append(a, .{ .kind = .unresolved, .name = name, .raw = raw, .important = important });
            },
            .bad_string, .bad_url => return,
            else => {},
        };
        if (eq(name, "color-scheme")) {
            for (v) |t| if (t.isIdent("dark")) {
                p.rules.dark_scheme = true;
            };
            return;
        }
        var c = p.ctx();
        c.unitless = p.quirks and quirkyLength(name);
        if (!try props.parse(c, name, v, important, out))
            try out.append(a, .{ .kind = .gap, .name = try std.ascii.allocLowerString(a, name), .raw = raw, .important = important });
    }

    fn atRule(p: *Parser, toks: []const Token, start: usize, scope: Scope, depth: usize, decls: ?*std.ArrayList(props.Decl)) Allocator.Error!usize {
        const name = toks[start].text;
        const end = preludeEnd(toks, start + 1);
        const prelude = toks[start + 1 .. end];
        const has_block = end < toks.len and toks[end].kind == .open_curly;
        const next = if (has_block) blockEnd(toks, end) else @min(end + 1, toks.len);
        const body = if (has_block) inside(toks, end, next) else &.{};

        if (eq(name, "import")) {
            if (!has_block and depth == 0) try p.import(prelude);
            return next;
        }
        var inner = scope;
        inner.top = false;
        if (eq(name, "media")) {
            if (!has_block or !mediaList(prelude, p.rules.env)) return next;
        } else if (eq(name, "supports")) {
            if (!has_block or !try p.supports(prelude, 0)) return next;
        } else if (eq(name, "font-face")) {
            if (has_block) try p.fontFace(body);
            return next;
        } else if (eq(name, "keyframes") or eq(name, "-webkit-keyframes")) {
            for (prelude) |t| if (t.kind == .ident or t.kind == .string) try p.rules.keyframes.put(p.rules.arena, try p.rules.arena.dupe(u8, t.text), {});
            return next;
        } else if (eq(name, "property")) {
            if (has_block) try p.property(prelude, body);
            return next;
        } else if (eq(name, "container")) {
            p.rules.uses_container = true;
            if (!has_block) return next;
            inner.container = try p.query(prelude, scope.container);
        } else if (eq(name, "layer")) {
            var r: Reader = .{ .toks = prelude };
            var last: ?[]const u8 = null;
            while (r.untilComma()) |part| {
                var full: std.ArrayList(u8) = .empty;
                if (scope.layer_name.len > 0) {
                    try full.appendSlice(p.rules.arena, scope.layer_name);
                    try full.append(p.rules.arena, '.');
                }
                for (part) |t| if (t.kind != .whitespace) try full.appendSlice(p.rules.arena, t.text);
                last = full.items;
                _ = try p.rules.layerIndex(full.items);
            }
            if (!has_block) return next;
            if (last == null) last = try std.fmt.allocPrint(p.rules.arena, "(anonymous {d})", .{p.rules.layers.items.len});
            inner.layer = try p.rules.layerIndex(last.?);
            inner.layer_name = last.?;
        } else return next;

        if (decls) |out| {
            // Inside a style rule, bare declarations belong to the enclosing selectors.
            if (depth >= limits.max_nesting) return next;
            if (inner.layer != scope.layer or inner.container != scope.container) {
                var own: std.ArrayList(props.Decl) = .empty;
                const order = p.rules.order;
                p.rules.order += 1;
                try p.block(body, &own, inner, depth + 1);
                if (own.items.len > 0) try p.emit(scope.parent.?, own.items, order, inner);
            } else try p.block(body, out, inner, depth + 1);
        } else if (scope.parent == null) try p.rules_(body, inner, depth + 1);
        return next;
    }

    fn query(p: *Parser, prelude: []const Token, outer: ?*const Query) Allocator.Error!*const Query {
        const q = try p.rules.arena.create(Query);
        q.* = .{ .outer = outer, .toks = prelude };
        var r: Reader = .{ .toks = prelude };
        if (r.peek()) |t| if (t.kind == .ident and !t.isIdent("not")) {
            q.name = t.text;
            r.i += 1;
            q.toks = prelude[r.i..];
        };
        // The tokens of a sheet go once it is read.
        q.toks = if (r.done()) &.{} else try p.rules.arena.dupe(Token, q.toks);
        for (q.toks) |t| {
            if (t.kind == .function and (eq(t.text, "style") or eq(t.text, "scroll-state"))) p.rules.odd_query = true;
            if (t.kind != .ident) continue;
            inline for (.{ "height", "min-height", "max-height", "block-size", "min-block-size", "max-block-size", "aspect-ratio", "min-aspect-ratio", "max-aspect-ratio", "orientation" }) |n| if (eq(t.text, n)) {
                q.tall = true;
            };
        }
        return q;
    }

    fn property(p: *Parser, prelude: []const Token, body: []const Token) Allocator.Error!void {
        var r: Reader = .{ .toks = prelude };
        const name = r.next() orelse return;
        if (name.kind != .ident or !std.mem.startsWith(u8, name.text, "--") or !r.done()) return;
        if (p.rules.registered.count() >= limits.max_registered) return;
        var out: Rules.Registered = .{};
        var i: usize = 0;
        while (i < body.len) {
            const end = preludeEnd(body, i);
            const colon = afterSpace(body, i + 1);
            if (body[i].kind == .ident and colon < end and body[colon].kind == .colon) {
                const b = afterSpace(body, colon + 1);
                var e = end;
                while (e > b and body[e - 1].kind == .whitespace) e -= 1;
                if (body[i].isIdent("inherits")) out.inherits = b < e and body[b].isIdent("true");
                if (body[i].isIdent("initial-value")) out.initial = if (b < e) p.text[body[b].start..body[e - 1].end] else "";
                i = end;
            } else i += 1;
        }
        try p.rules.registered.put(p.rules.arena, name.text, out);
    }

    fn fontFace(p: *Parser, body: []const Token) Allocator.Error!void {
        if (p.rules.font_faces.items.len >= limits.max_faces) return;
        const a = p.rules.arena;
        var face: Rules.FontFace = .{};
        var i: usize = 0;
        while (i < body.len) {
            const end = preludeEnd(body, i);
            const colon = afterSpace(body, i + 1);
            if (body[i].kind != .ident or colon >= end or body[colon].kind != .colon) {
                i += 1;
                continue;
            }
            const name = body[i].text;
            const v = body[colon + 1 .. end];
            i = end;
            var r: Reader = .{ .toks = v };
            if (eq(name, "font-family")) {
                var words: std.ArrayList(u8) = .empty;
                while (r.next()) |t| {
                    if (t.kind != .string and t.kind != .ident) break;
                    if (words.items.len > 0) try words.append(a, ' ');
                    try words.appendSlice(a, t.text);
                }
                for (words.items) |*c| c.* = std.ascii.toLower(c.*);
                face.family = words.items;
            } else if (eq(name, "font-weight")) {
                var n: usize = 0;
                while (r.next()) |t| : (n += 1) {
                    if (n == 2) break;
                    const w: f32 = if (t.kind == .number) @floatCast(std.math.clamp(t.num, 1, 1000)) else if (t.isIdent("bold")) 700 else 400;
                    if (n == 0) face.weight[0] = w;
                    face.weight[1] = w;
                }
                if (face.weight[0] > face.weight[1]) std.mem.swap(f32, &face.weight[0], &face.weight[1]);
            } else if (eq(name, "font-style")) {
                if (r.next()) |t| face.italic = t.isIdent("italic") or t.isIdent("oblique");
            } else if (eq(name, "unicode-range")) {
                if (v.len > 0) face.ranges = try unicodeRanges(a, p.text[v[0].start..v[v.len - 1].end]);
            } else if (eq(name, "src")) {
                face.url = null;
                face.unreadable = false;
                while (r.untilComma()) |piece| if (face.url == null) {
                    var one: Reader = .{ .toks = piece };
                    const t = one.next() orelse continue;
                    var url: []const u8 = t.text;
                    if (t.isFunction("url")) {
                        var in: Reader = .{ .toks = one.args() };
                        const u = in.next() orelse continue;
                        if (u.kind != .string) continue;
                        url = u.text;
                    } else if (t.kind != .url) continue;
                    var good = true;
                    while (one.next()) |k| if (k.isFunction("format")) {
                        var in: Reader = .{ .toks = one.args() };
                        const kind = in.next() orelse continue;
                        good = false;
                        inline for (.{ "woff2", "woff", "truetype", "opentype", "woff2-variations", "woff-variations", "truetype-variations" }) |g| good = good or eq(kind.text, g);
                    };
                    if (good) face.url = url else face.unreadable = true;
                };
            }
        }
        if (face.family.len > 0) try p.rules.font_faces.append(a, face);
    }

    /// `U+0-FF, U+131, U+4??`.
    fn unicodeRanges(a: Allocator, s: []const u8) Allocator.Error![]const [2]u21 {
        var out: std.ArrayList([2]u21) = .empty;
        var it = std.mem.tokenizeAny(u8, s, ", \t\r\n");
        while (it.next()) |x| {
            if (x.len < 3 or std.ascii.toLower(x[0]) != 'u' or x[1] != '+' or out.items.len >= 512) continue;
            const body = x[2..];
            if (body.len > 13) continue;
            var lo: [13]u8 = undefined;
            var hi: [13]u8 = undefined;
            const dash = std.mem.indexOfScalar(u8, body, '-');
            const first = body[0 .. dash orelse body.len];
            const second = if (dash) |d| body[d + 1 ..] else first;
            for (first, 0..) |c, i| lo[i] = if (c == '?') '0' else c;
            for (second, 0..) |c, i| hi[i] = if (c == '?') 'f' else c;
            const from = std.fmt.parseInt(u32, lo[0..first.len], 16) catch continue;
            const to = std.fmt.parseInt(u32, hi[0..second.len], 16) catch continue;
            if (from > to or from > 0x10ffff) continue;
            try out.append(a, .{ @intCast(from), @intCast(@min(to, 0x10ffff)) });
        }
        return out.items;
    }

    fn import(p: *Parser, prelude: []const Token) Allocator.Error!void {
        if (p.rules.imports.items.len >= limits.max_imports) return;
        var r: Reader = .{ .toks = prelude };
        const t = r.next() orelse return;
        var url: []const u8 = t.text;
        if (t.kind == .function and eq(t.text, "url")) {
            var in: Reader = .{ .toks = r.args() };
            const s = in.next() orelse return;
            if (s.kind != .string) return;
            url = s.text;
        } else if (t.kind != .string and t.kind != .url) return;
        var layer = unlayered;
        if (r.peek()) |n| {
            if (n.isIdent("layer")) {
                r.i += 1;
                layer = try p.rules.layerIndex(try std.fmt.allocPrint(p.rules.arena, "(anonymous {d})", .{p.rules.layers.items.len}));
            } else if (n.kind == .function and eq(n.text, "layer")) {
                r.i += 1;
                const args = r.args();
                if (args.len > 0) layer = try p.rules.layerIndex(args[0].text);
            }
        }
        if (r.peek()) |n| if (n.kind == .function and eq(n.text, "supports")) {
            r.i += 1;
            if (!try p.supports(r.args(), 0)) return;
        };
        r.skipSpace();
        if (!mediaList(r.toks[r.i..], p.rules.env)) return;
        try p.rules.imports.append(p.rules.arena, .{ .url = url, .layer = layer });
    }

    fn supports(p: *Parser, toks: []const Token, depth: usize) Allocator.Error!bool {
        if (depth > 16) return false;
        var r: Reader = .{ .toks = toks };
        if (r.peek()) |t| if (t.isIdent("not")) {
            r.i += 1;
            return !try p.supportsOne(&r, depth);
        };
        var result = try p.supportsOne(&r, depth);
        while (r.next()) |t| {
            const other = try p.supportsOne(&r, depth);
            if (t.isIdent("and")) result = result and other else if (t.isIdent("or")) result = result or other else return false;
        }
        return result;
    }

    fn supportsOne(p: *Parser, r: *Reader, depth: usize) Allocator.Error!bool {
        const t = r.next() orelse return false;
        if (t.kind == .function) {
            const args = r.args();
            if (!eq(t.text, "selector")) return false;
            const sp: selector.Parser = .{ .arena = p.rules.arena };
            return try sp.list(args, false, 0) != null;
        }
        if (t.kind != .open_paren) return false;
        const args = r.args();
        const first = afterSpace(args, 0);
        if (first < args.len and args[first].kind == .ident) {
            const colon = afterSpace(args, first + 1);
            if (colon < args.len and args[colon].kind == .colon) {
                if (std.mem.startsWith(u8, args[first].text, "--")) return true;
                var out: std.ArrayList(props.Decl) = .empty;
                return props.parse(p.ctx(), args[first].text, args[colon + 1 ..], false, &out);
            }
        }
        return p.supports(args, depth + 1);
    }
};

/// Whether the condition of an `@supports` rule holds.
pub fn supportsText(arena: Allocator, text: []const u8) Allocator.Error!bool {
    var rules = Rules.init(arena, arena, .{});
    var p: Parser = .{ .rules = &rules, .text = text, .quirks = false };
    return p.supports(try tk.tokenize(arena, text), 0);
}

/// Properties whose plain numbers are pixels in quirks mode.
fn quirkyLength(name: []const u8) bool {
    inline for (.{ "width", "height", "font-size", "margin", "margin-top", "margin-right", "margin-bottom", "margin-left", "padding", "padding-top", "padding-right", "padding-bottom", "padding-left", "top", "left", "right", "bottom", "text-indent", "letter-spacing", "word-spacing", "min-width", "max-width", "min-height", "max-height", "border-width" }) |n| if (eq(name, n)) return true;
    return false;
}

// ---- media queries -----------------------------------------------------------------------------------

/// Whether any query of a comma-separated list matches; an empty list always does.
pub fn mediaList(toks: []const Token, env: Env) bool {
    var r: Reader = .{ .toks = toks };
    if (r.done()) return true;
    while (r.untilComma()) |q| if (mediaQuery(q, env)) return true;
    return false;
}

/// The same for a `media` attribute.
pub fn mediaText(arena: Allocator, text: []const u8, env: Env) Allocator.Error!bool {
    return mediaList(try tk.tokenize(arena, text), env);
}

fn mediaQuery(toks: []const Token, env: Env) bool {
    var r: Reader = .{ .toks = toks };
    var negate = false;
    const first = r.peek() orelse return false;
    if (first.kind == .ident) {
        if (first.isIdent("not") or first.isIdent("only")) {
            const at = r.i;
            r.i += 1;
            const n = r.peek() orelse return false;
            if (n.kind == .ident) negate = first.isIdent("not") else r.i = at;
        }
        const t = r.peek().?;
        if (t.kind == .ident and !t.isIdent("not")) {
            r.i += 1;
            var ok = t.isIdent("all") or t.isIdent("screen");
            while (r.next()) |a| {
                if (!a.isIdent("and")) return false;
                ok = (mediaOne(&r, env, 0) orelse return false) and ok;
            }
            return ok != negate;
        }
    }
    return mediaCondition(&r, env, 0) orelse false;
}

/// Null when the condition is not understood, which makes the whole query false.
fn mediaCondition(r: *Reader, env: Env, depth: usize) ?bool {
    if (depth > 16) return null;
    if (r.peek()) |t| if (t.isIdent("not")) {
        r.i += 1;
        return !(mediaOne(r, env, depth) orelse return null);
    };
    var result = mediaOne(r, env, depth) orelse return null;
    while (r.next()) |t| {
        const other = mediaOne(r, env, depth) orelse return null;
        if (t.isIdent("and")) result = result and other else if (t.isIdent("or")) result = result or other else return null;
    }
    return result;
}

fn mediaOne(r: *Reader, env: Env, depth: usize) ?bool {
    const t = r.next() orelse return null;
    if (t.kind != .open_paren) {
        if (t.kind == .function) _ = r.args();
        return null;
    }
    const args = r.args();
    var in: Reader = .{ .toks = args };
    const first = in.peek() orelse return null;
    if (first.kind == .open_paren or first.isIdent("not")) return mediaCondition(&in, env, depth + 1);
    return mediaFeature(args, env);
}

fn mediaFeature(toks: []const Token, env: Env) ?bool {
    var r: Reader = .{ .toks = toks };
    const first = r.next() orelse return null;
    if (first.kind == .ident) {
        const name = first.text;
        if (r.done()) {
            const v = feature(name, env) orelse return discrete(name, null, env);
            return v != 0;
        }
        if (r.eat(.colon)) {
            const v = r.peek() orelse return null;
            if (v.kind == .ident) return discrete(name, v.text, env);
            const min = std.ascii.startsWithIgnoreCase(name, "min-");
            const max = std.ascii.startsWithIgnoreCase(name, "max-");
            var base = if (min or max) name[4..] else name;
            if (eq(name, "-webkit-min-device-pixel-ratio")) return env.density >= (mediaValue(&r, env) orelse return null);
            if (eq(name, "-webkit-max-device-pixel-ratio")) return env.density <= (mediaValue(&r, env) orelse return null);
            if (eq(base, "device-width")) base = "width";
            if (eq(base, "device-height")) base = "height";
            const have = feature(base, env) orelse return discrete(name, null, env);
            const want = mediaValue(&r, env) orelse return null;
            if (min) return have >= want;
            if (max) return have <= want;
            return have == want;
        }
        // width >= 600px
        const have = feature(name, env) orelse return null;
        const op = comparison(&r) orelse return null;
        return op.holds(have, mediaValue(&r, env) orelse return null);
    }
    // 400px <= width [<= 700px]
    r.i = 0;
    const lo = mediaValue(&r, env) orelse return null;
    const op = comparison(&r) orelse return null;
    const n = r.next() orelse return null;
    if (n.kind != .ident) return null;
    const have = feature(n.text, env) orelse return null;
    if (!op.holds(lo, have)) return false;
    if (r.done()) return true;
    const op2 = comparison(&r) orelse return null;
    return op2.holds(have, mediaValue(&r, env) orelse return null);
}

const Comparison = enum {
    lt,
    le,
    gt,
    ge,
    eq,

    fn holds(c: Comparison, a: f32, b: f32) bool {
        return switch (c) {
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
            .eq => a == b,
        };
    }
};

fn comparison(r: *Reader) ?Comparison {
    if (r.eatDelim('<')) return if (r.eatDelim('=')) .le else .lt;
    if (r.eatDelim('>')) return if (r.eatDelim('=')) .ge else .gt;
    return if (r.eatDelim('=')) .eq else null;
}

fn feature(name: []const u8, env: Env) ?f32 {
    if (eq(name, "width") or eq(name, "inline-size")) return env.width;
    if (eq(name, "height") or eq(name, "block-size")) return env.height;
    if (eq(name, "aspect-ratio")) return env.width / @max(1, env.height);
    if (eq(name, "resolution")) return env.density;
    if (eq(name, "color")) return 8;
    if (eq(name, "monochrome") or eq(name, "grid") or eq(name, "color-index")) return 0;
    return null;
}

fn mediaValue(r: *Reader, env: Env) ?f32 {
    const t = r.next() orelse return null;
    switch (t.kind) {
        .number => {
            const v: f32 = @floatCast(t.num);
            if (r.eatDelim('/')) {
                const d = r.next() orelse return null;
                return if (d.kind == .number and d.num > 0) v / @as(f32, @floatCast(d.num)) else null;
            }
            return v;
        },
        .dimension => {
            const v: f32 = @floatCast(t.num);
            if (eq(t.text, "dppx") or eq(t.text, "x")) return v;
            if (eq(t.text, "dpi")) return v / 96;
            if (eq(t.text, "dpcm")) return v * 2.54 / 96;
            const u = values.unitOf(t.text) orelse return null;
            return values.dimToPx(.{ .v = v * u[1], .unit = u[0] }, .{ .vw = env.width, .vh = env.height, .em = env.em });
        },
        .function => {
            if (!values.isMathFunction(t.text)) return null;
            var buf: [2048]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            const e = (values.parseMath(fba.allocator(), t.text, r.args(), 0) catch return null) orelse return null;
            return values.evalLength(e, .{ .vw = env.width, .vh = env.height }).resolve(0);
        },
        else => return null,
    }
}

fn discrete(name: []const u8, value: ?[]const u8, env: Env) ?bool {
    const have: []const u8 = if (eq(name, "orientation"))
        (if (env.height >= env.width) "portrait" else "landscape")
    else if (eq(name, "prefers-color-scheme"))
        (if (env.dark) "dark" else "light")
    else if (eq(name, "prefers-reduced-motion"))
        "reduce"
    else if (eq(name, "prefers-reduced-data") or eq(name, "prefers-contrast") or eq(name, "prefers-reduced-transparency"))
        "no-preference"
    else if (eq(name, "hover") or eq(name, "any-hover"))
        "hover"
    else if (eq(name, "pointer") or eq(name, "any-pointer"))
        "fine"
    else if (eq(name, "scripting") or eq(name, "forced-colors") or eq(name, "inverted-colors"))
        "none"
    else if (eq(name, "display-mode"))
        "browser"
    else if (eq(name, "update"))
        "fast"
    else if (eq(name, "color-gamut"))
        "srgb"
    else
        return null;
    const v = value orelse return !eq(have, "none") and !eq(have, "no-preference");
    return eq(v, have);
}

// ---- tests ----------------------------------------------------------------------------------------------

const testing = std.testing;

test "media queries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const env: Env = .{ .width = 800, .height = 600, .dark = true, .density = 2 };
    const cases = .{
        .{ "", true },                              .{ "screen", true },                       .{ "print", false },
        .{ "print, screen", true },                 .{ "(min-width: 600px)", true },           .{ "(max-width: 600px)", false },
        .{ "screen and (min-width: 40em) and (max-width: 60em)", true },                       .{ "not print", true },
        .{ "not screen", false },                   .{ "only screen and (width > 799px)", true }, .{ "(400px <= width < 800px)", false },
        .{ "(400px <= width <= 800px)", true },     .{ "(prefers-color-scheme: dark)", true }, .{ "(prefers-color-scheme: light)", false },
        .{ "(orientation: landscape)", true },      .{ "not (hover: none)", true },            .{ "(min-width: 900px) or (min-resolution: 2dppx)", true },
        .{ "(nonsense: 3)", false },                .{ "not (nonsense: 3)", false },           .{ "screen and (nonsense)", false },
        .{ "(scripting: none)", true },             .{ "(scripting)", false },                 .{ "((min-width: 1px) and (not (max-width: 2px)))", true },
        .{ "(min-aspect-ratio: 4/3)", true },       .{ "all and (monochrome)", false },
    };
    inline for (cases) |c| {
        const got = try mediaText(arena_state.allocator(), c[0], env);
        if (got != c[1]) {
            std.debug.print("@media {s}: want {}, got {}\n", .{ c[0], c[1], got });
            return error.WrongAnswer;
        }
    }
}

fn parseSheet(a: Allocator, text: []const u8) !Rules {
    var r = Rules.init(a, a, .{});
    try r.add(text, unlayered, false);
    return r;
}

test "rules survive broken neighbours" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try parseSheet(a,
        \\@charset "utf-8"; @import url(more.css) screen; @import "print.css" print;
        \\p { color: red; colour: blue; width: 1px 2px; ; margin: 0 }
        \\!!! { color: red } a:frob { color: red }
        \\@media print { p { color: blue } } @media screen { b, i { color: green !important } }
        \\@font-face { font-family: x; src: url(x) } @keyframes k { from { left: 0 } }
        \\@supports (display: block) and (not (display: sideways)) { u { top: 0 } }
        \\@supports (display: sideways) { u { top: 0 } }
        \\em { color: rgb(1, 2, 3
    );
    try testing.expectEqual(@as(usize, 1), r.imports.items.len);
    try testing.expectEqualStrings("more.css", r.imports.items[0].url);
    // p, b, i, u, em
    try testing.expectEqual(@as(usize, 5), r.list.items.len);
    // Color and four margins, and the two that are kept only to be reported.
    try testing.expectEqual(@as(usize, 7), r.list.items[0].decls.len);
    try testing.expectEqual(props.Decl.Kind.gap, r.list.items[0].decls[1].kind);
    try testing.expect(r.list.items[1].decls[0].important);
    try testing.expectEqual(@as(u8, 3), r.list.items[4].decls[0].value.color.rgba.b);
}

test "nesting, layers and custom properties" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const r = try parseSheet(a,
        \\@layer base, theme;
        \\.a { color: red; & .b { color: blue } > p { top: 0 } @media screen { left: 0 } --x: { a: b }; width: var(--w, 3px) }
        \\@layer theme { i { top: 0 } @layer deep { u { top: 0 } } }
        \\@layer { s { top: 0 } }
    );
    try testing.expectEqual(@as(usize, 6), r.list.items.len);
    // Nested rules are emitted before the parent, whose order number is still the lower one.
    try testing.expectEqual(@as(usize, 2), r.list.items[0].selector.compounds.len);
    try testing.expectEqual(selector.Combinator.child, r.list.items[1].selector.compounds[1].comb);
    const own = r.list.items[2];
    try testing.expect(own.order < r.list.items[0].order);
    try testing.expectEqual(@as(usize, 4), own.decls.len);
    try testing.expectEqualStrings("{ a: b }", own.decls[2].raw);
    try testing.expectEqual(props.Decl.Kind.unresolved, own.decls[3].kind);
    try testing.expectEqual(@as(u16, 1), r.list.items[3].layer);
    try testing.expectEqual(@as(u16, 2), r.list.items[4].layer);
    try testing.expectEqual(@as(u16, 3), r.list.items[5].layer);
}
