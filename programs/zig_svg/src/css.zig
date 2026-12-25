//! The part of CSS that SVG files use: style sheets of plain rules, and `style` attributes.
//!
//! Selectors: type, `*`, `.class`, `#id`, attributes, `:first-child`, and the combinators for
//! descendants, children and siblings. A rule with anything else in its selector is dropped, and
//! so is every at-rule, `@media` and `@import` included, and a selector of more than 64 parts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const Work = @import("work.zig").Work;
const trim = @import("values.zig").trim;

/// Compounds in one selector. Matching calls itself once for each.
const max_compounds = 64;

pub const Declaration = struct { name: []const u8, value: []const u8, important: bool };

const Test = union(enum) {
    type: []const u8,
    class: []const u8,
    id: []const u8,
    attribute: struct { name: []const u8, op: enum { exists, equal, word, dash, prefix, suffix, substring }, value: []const u8 },
    first_child,
    /// A pseudo-class that a still picture never matches, such as `:hover`.
    never,
};

const Compound = struct {
    tests: []const Test,
    /// What stands between this compound and the one to its left.
    left: enum { none, descendant, child, next, later } = .none,
};

pub const Rule = struct {
    /// From right to left.
    selector: []const Compound,
    declarations: []const Declaration,
    specificity: u32,
};

pub const Sheet = struct {
    /// Weakest first.
    rules: []const Rule = &.{},

    /// Everything is allocated from `arena` or points into `texts`.
    pub fn parse(arena: Allocator, work: *Work, texts: []const []const u8) !Sheet {
        var rules: std.ArrayList(Rule) = .empty;
        for (texts) |t| {
            try work.spend(t.len * 20);
            var p: Parser = .{ .arena = arena, .s = t };
            try p.sheet(&rules);
        }
        std.mem.sort(Rule, rules.items, {}, struct {
            fn less(_: void, a: Rule, b: Rule) bool {
                return a.specificity < b.specificity;
            }
        }.less);
        return .{ .rules = rules.items };
    }
};

/// The declarations of a `style` attribute.
pub fn inlineStyle(arena: Allocator, s: []const u8) ![]const Declaration {
    var p: Parser = .{ .arena = arena, .s = s };
    return p.declarations();
}

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,

    fn skip(p: *Parser) void {
        while (p.i < p.s.len) {
            const rest = p.s[p.i..];
            if (std.ascii.isWhitespace(rest[0])) {
                p.i += 1;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                p.i = if (std.mem.indexOfPos(u8, p.s, p.i + 2, "*/")) |e| e + 2 else p.s.len;
            } else return;
        }
    }

    /// Move past everything up to one of `stops` outside quotes, brackets and comments.
    /// The stop itself stays.
    fn seek(p: *Parser, stops: []const u8) void {
        var depth: usize = 0;
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (depth == 0 and std.mem.indexOfScalar(u8, stops, c) != null) return;
            switch (c) {
                '"', '\'' => {
                    p.i += 1;
                    while (p.i < p.s.len and p.s[p.i] != c) p.i += if (p.s[p.i] == '\\') 2 else 1;
                    p.i += 1;
                },
                '/' => if (std.mem.startsWith(u8, p.s[p.i..], "/*")) p.skip() else {
                    p.i += 1;
                },
                '\\' => p.i += 2,
                '(', '[', '{' => {
                    depth += 1;
                    p.i += 1;
                },
                ')', ']', '}' => {
                    depth -|= 1;
                    p.i += 1;
                },
                else => p.i += 1,
            }
        }
        p.i = p.s.len;
    }

    fn sheet(p: *Parser, out: *std.ArrayList(Rule)) !void {
        while (true) {
            p.skip();
            if (p.i >= p.s.len) return;
            if (p.s[p.i] == '}') {
                p.i += 1;
                continue;
            }
            if (std.mem.startsWith(u8, p.s[p.i..], "<!--")) {
                p.i += 4;
                continue;
            }
            if (std.mem.startsWith(u8, p.s[p.i..], "-->")) {
                p.i += 3;
                continue;
            }
            if (p.s[p.i] == '@') {
                p.seek(";{");
                if (p.i < p.s.len and p.s[p.i] == '{') {
                    p.i += 1;
                    p.seek("}");
                }
                p.i += 1;
                continue;
            }
            const first = out.items.len;
            const good = try p.selectors(out);
            if (!good) p.seek("{");
            if (p.i >= p.s.len) return out.shrinkRetainingCapacity(first);
            p.i += 1;
            const from = p.i;
            p.seek("}");
            const body = p.s[from..@min(p.i, p.s.len)];
            p.i += 1;
            if (!good) {
                out.shrinkRetainingCapacity(first);
                continue;
            }
            var inner: Parser = .{ .arena = p.arena, .s = body };
            const list = try inner.declarations();
            for (out.items[first..]) |*r| r.declarations = list;
        }
    }

    fn declarations(p: *Parser) ![]const Declaration {
        var list: std.ArrayList(Declaration) = .empty;
        while (true) {
            p.skip();
            if (p.i >= p.s.len) return list.items;
            if (p.s[p.i] == ';') {
                p.i += 1;
                continue;
            }
            const name = p.ident();
            p.skip();
            if (name.len == 0 or p.i >= p.s.len or p.s[p.i] != ':') {
                p.seek(";");
                continue;
            }
            p.i += 1;
            p.skip();
            const from = p.i;
            p.seek(";");
            var value = try p.withoutComments(p.s[from..@min(p.i, p.s.len)]);
            var important = false;
            if (std.mem.lastIndexOfScalar(u8, value, '!')) |bang| {
                if (std.ascii.eqlIgnoreCase(trim(value[bang + 1 ..]), "important")) {
                    important = true;
                    value = trim(value[0..bang]);
                }
            }
            if (value.len > 0) try list.append(p.arena, .{ .name = name, .value = value, .important = important });
        }
    }

    fn withoutComments(p: *Parser, s: []const u8) ![]const u8 {
        if (std.mem.indexOf(u8, s, "/*") == null) return trim(s);
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, s, i, "/*")) |at| {
            try out.appendSlice(p.arena, s[i..at]);
            i = if (std.mem.indexOfPos(u8, s, at + 2, "*/")) |e| e + 2 else s.len;
        }
        try out.appendSlice(p.arena, s[i..]);
        return trim(out.items);
    }

    fn ident(p: *Parser) []const u8 {
        const from = p.i;
        while (p.i < p.s.len) switch (p.s[p.i]) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', 0x80...0xFF => p.i += 1,
            else => break,
        };
        return p.s[from..p.i];
    }

    /// A list of selectors up to `{`. False if one of them is not understood.
    fn selectors(p: *Parser, out: *std.ArrayList(Rule)) !bool {
        while (true) {
            var list: std.ArrayList(Compound) = .empty;
            var specificity: u32 = 0;
            var left: @FieldType(Compound, "left") = .none;
            while (true) {
                p.skip();
                const c = (try p.compound(&specificity)) orelse return false;
                if (list.items.len == max_compounds) return false;
                try list.append(p.arena, .{ .tests = c, .left = left });
                const before = p.i;
                p.skip();
                if (p.i >= p.s.len) return false;
                switch (p.s[p.i]) {
                    '{', ',' => break,
                    '>' => left = .child,
                    '+' => left = .next,
                    '~' => left = .later,
                    else => {
                        if (p.i == before) return false;
                        left = .descendant;
                        continue;
                    },
                }
                p.i += 1;
            }
            std.mem.reverse(Compound, list.items);
            try out.append(p.arena, .{ .selector = list.items, .declarations = &.{}, .specificity = specificity });
            if (p.s[p.i] == '{') return true;
            p.i += 1;
        }
    }

    fn compound(p: *Parser, specificity: *u32) !?[]const Test {
        var list: std.ArrayList(Test) = .empty;
        const from = p.i;
        if (p.i < p.s.len and p.s[p.i] == '*') {
            p.i += 1;
        } else {
            const t = p.ident();
            if (t.len > 0) {
                if (std.ascii.isDigit(t[0])) return null;
                try list.append(p.arena, .{ .type = t });
                specificity.* +|= 1;
            }
        }
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            switch (c) {
                '.', '#' => {
                    p.i += 1;
                    const n = p.ident();
                    if (n.len == 0) return null;
                    try list.append(p.arena, if (c == '.') .{ .class = n } else .{ .id = n });
                    specificity.* +|= if (c == '.') 1 << 10 else 1 << 20;
                },
                ':' => {
                    p.i += 1;
                    if (p.i < p.s.len and p.s[p.i] == ':') return null;
                    const n = p.ident();
                    if (n.len == 0 or (p.i < p.s.len and p.s[p.i] == '(')) return null;
                    try list.append(p.arena, if (std.ascii.eqlIgnoreCase(n, "first-child")) .first_child else .never);
                    specificity.* +|= 1 << 10;
                },
                '[' => {
                    p.i += 1;
                    p.skip();
                    const n = p.ident();
                    if (n.len == 0) return null;
                    p.skip();
                    if (p.i >= p.s.len) return null;
                    var a: @FieldType(Test, "attribute") = .{ .name = n, .op = .exists, .value = "" };
                    if (p.s[p.i] != ']') {
                        a.op = switch (p.s[p.i]) {
                            '=' => .equal,
                            '~' => .word,
                            '|' => .dash,
                            '^' => .prefix,
                            '$' => .suffix,
                            '*' => .substring,
                            else => return null,
                        };
                        p.i += 1;
                        if (a.op != .equal) {
                            if (p.i >= p.s.len or p.s[p.i] != '=') return null;
                            p.i += 1;
                        }
                        p.skip();
                        if (p.i >= p.s.len) return null;
                        const q = p.s[p.i];
                        if (q == '"' or q == '\'') {
                            const end = std.mem.indexOfScalarPos(u8, p.s, p.i + 1, q) orelse return null;
                            a.value = p.s[p.i + 1 .. end];
                            p.i = end + 1;
                        } else {
                            a.value = p.ident();
                            if (a.value.len == 0) return null;
                        }
                        p.skip();
                    }
                    if (p.i >= p.s.len or p.s[p.i] != ']') return null;
                    p.i += 1;
                    try list.append(p.arena, .{ .attribute = a });
                    specificity.* +|= 1 << 10;
                },
                else => break,
            }
        }
        return if (p.i == from) null else list.items;
    }
};

// ---- matching -----------------------------------------------------------------------------------

pub fn matches(d: *const xml.Document, work: *Work, id: xml.Id, selector: []const Compound) error{TooComplex}!bool {
    try work.spend(8);
    for (selector[0].tests) |t| if (!try passes(d, work, id, t)) return false;
    if (selector.len == 1) return true;
    const rest = selector[1..];
    switch (selector[0].left) {
        .none => return true,
        .descendant => {
            var up = d.nodes[id].parent;
            while (up != xml.none) : (up = d.nodes[up].parent) if (try matches(d, work, up, rest)) return true;
            return false;
        },
        .child => {
            const up = d.nodes[id].parent;
            return up != xml.none and try matches(d, work, up, rest);
        },
        .next => {
            const before = try previous(d, work, id) orelse return false;
            return matches(d, work, before, rest);
        },
        .later => {
            var at = id;
            while (try previous(d, work, at)) |b| : (at = b) if (try matches(d, work, b, rest)) return true;
            return false;
        },
    }
}

fn previous(d: *const xml.Document, work: *Work, id: xml.Id) error{TooComplex}!?xml.Id {
    var at = d.nodes[id].prev;
    while (at != xml.none) : (at = d.nodes[at].prev) {
        try work.spend(1);
        if (d.nodes[at].kind == .element) return at;
    }
    return null;
}

/// The value of an attribute, paid for with a search through all of them and a look at each byte.
fn attributeOf(d: *const xml.Document, work: *Work, id: xml.Id, name: []const u8) error{TooComplex}!?[]const u8 {
    try work.spend(d.nodes[id].attribute_count * @as(u64, 1 + name.len / 16));
    const v = d.attribute(id, "", name) orelse return null;
    try work.spend(v.len * 2);
    return v;
}

fn passes(d: *const xml.Document, work: *Work, id: xml.Id, t: Test) error{TooComplex}!bool {
    switch (t) {
        .type => |n| {
            try work.spend(1 + n.len / 16);
            return std.mem.eql(u8, d.nodes[id].name, n);
        },
        .class => |n| return hasWord(try attributeOf(d, work, id, "class") orelse return false, n),
        .id => |n| return std.mem.eql(u8, try attributeOf(d, work, id, "id") orelse return false, n),
        .first_child => return try previous(d, work, id) == null,
        .never => return false,
        .attribute => |a| {
            const v = try attributeOf(d, work, id, a.name) orelse return false;
            return switch (a.op) {
                .exists => true,
                .equal => std.mem.eql(u8, v, a.value),
                .word => hasWord(v, a.value),
                .dash => std.mem.startsWith(u8, v, a.value) and (v.len == a.value.len or v[a.value.len] == '-'),
                .prefix => a.value.len > 0 and std.mem.startsWith(u8, v, a.value),
                .suffix => a.value.len > 0 and std.mem.endsWith(u8, v, a.value),
                .substring => {
                    if (a.value.len == 0 or a.value.len > v.len) return false;
                    // The search may look at each byte once for each byte of what it looks for.
                    try work.spend(@as(u64, v.len) * a.value.len);
                    return std.mem.indexOf(u8, v, a.value) != null;
                },
            };
        },
    }
}

fn hasWord(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \t\n\r\x0c");
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}
