//! The query language, parsed into a tree of analysed terms.
//!
//!   any    := all ("OR" all)*
//!   all    := chain+                    side by side: `Default` says what that means
//!   chain  := item ("AND" item)*
//!   item   := ("+" | "-" | "NOT")? atom ("^" number)?
//!   atom   := "(" any ")" | (field ":")? (word "*"? | '"' text '"' "*"?) | "*"
//!
//! A word or a quoted text that holds several terms ("wi-fi") is a phrase. Text that holds no
//! term at all is left out of the query.
const std = @import("std");
const analyzer = @import("analyzer.zig");

pub const max_query = 1 << 16;
pub const max_depth = 32;
pub const max_clauses = 1024;

pub const Error = error{ OutOfMemory, QueryTooLong, QueryTooDeep, TooManyClauses, UnbalancedParenthesis, UnbalancedQuote, MissingOperand, InvalidBoost };

/// What words side by side mean.
pub const Default = enum {
    /// Any of them; the more, the better.
    any,
    /// All of them.
    all,
};

pub const Node = union(enum) {
    /// Nothing to look for.
    none,
    /// Every document.
    all,
    text: Text,
    group: Group,

    pub const Text = struct {
        /// Null: any field.
        field: ?u8,
        /// One for a term, more for a phrase.
        terms: []const []const u8,
        /// Whether the last one stands for every term it begins.
        prefix: bool,
        boost: f64,
    };

    pub const Group = struct {
        must: []const Node,
        should: []const Node,
        not: []const Node,
    };
};

pub const Fields = struct {
    ctx: *const anyopaque,
    find: *const fn (ctx: *const anyopaque, name: []const u8) ?u8,
};

pub const Parser = struct {
    /// An arena: the tree lives in it.
    a: std.mem.Allocator,
    words: *analyzer.Analyzer,
    fields: Fields,
    default: Default,
    s: []const u8,
    at: usize = 0,
    clauses: usize = 0,

    pub fn parse(p: *Parser) Error!Node {
        if (p.s.len > max_query) return error.QueryTooLong;
        const n = try p.any(0, 1);
        p.space();
        if (p.at < p.s.len) return error.UnbalancedParenthesis;
        return n;
    }

    fn space(p: *Parser) void {
        while (p.at < p.s.len and isSpace(p.s[p.at])) p.at += 1;
    }

    fn isSpace(c: u8) bool {
        return c == ' ' or (c >= '\t' and c <= '\r');
    }

    /// Take `word` if it stands here by itself.
    fn keyword(p: *Parser, word: []const u8) bool {
        p.space();
        const rest = p.s[p.at..];
        if (!std.mem.startsWith(u8, rest, word)) return false;
        if (rest.len > word.len and !isSpace(rest[word.len]) and rest[word.len] != '(' and rest[word.len] != ')' and rest[word.len] != '"') return false;
        p.at += word.len;
        return true;
    }

    fn atEnd(p: *Parser) bool {
        p.space();
        return p.at >= p.s.len or p.s[p.at] == ')';
    }

    const Role = enum { plain, must, not };
    const Item = struct { role: Role, node: Node };

    fn any(p: *Parser, depth: usize, boost: f64) Error!Node {
        if (depth > max_depth) return error.QueryTooDeep;
        var alternatives: std.ArrayList(Node) = .empty;
        if (!p.atEnd()) while (true) {
            const n = try p.all(depth, boost);
            if (n != .none) try alternatives.append(p.a, n);
            if (p.atEnd()) break;
            if (!p.keyword("OR")) unreachable; // `all` stops at the end or here
        };
        return switch (alternatives.items.len) {
            0 => .none,
            1 => alternatives.items[0],
            else => .{ .group = .{ .must = &.{}, .should = alternatives.items, .not = &.{} } },
        };
    }

    fn all(p: *Parser, depth: usize, boost: f64) Error!Node {
        var items: std.ArrayList(Item) = .empty;
        var first = true;
        while (first or !(p.atEnd() or p.peekOr())) : (first = false) {
            const x = try p.chain(depth, boost);
            if (x.node != .none) try items.append(p.a, x);
        }
        return p.group(items.items, if (p.default == .all) .must else .plain);
    }

    fn peekOr(p: *Parser) bool {
        const at = p.at;
        defer p.at = at;
        return p.keyword("OR");
    }

    fn chain(p: *Parser, depth: usize, boost: f64) Error!Item {
        const one = try p.item(depth, boost);
        if (!p.keyword("AND")) return one;
        var items: std.ArrayList(Item) = .empty;
        if (one.node != .none) try items.append(p.a, one);
        while (true) {
            const x = try p.item(depth, boost);
            if (x.node != .none) try items.append(p.a, x);
            if (!p.keyword("AND")) break;
        }
        return .{ .role = .plain, .node = try p.group(items.items, .must) };
    }

    fn group(p: *Parser, items: []const Item, unmarked: Role) Error!Node {
        if (items.len == 0) return .none;
        if (items.len == 1 and items[0].role != .not) return items[0].node;
        var lists: [3]std.ArrayList(Node) = @splat(.empty);
        for (items) |x| {
            const role = if (x.role == .plain) unmarked else x.role;
            try lists[@intFromEnum(role)].append(p.a, x.node);
        }
        // Only exclusions: from everything.
        if (lists[0].items.len == 0 and lists[1].items.len == 0) try lists[1].append(p.a, .all);
        return .{ .group = .{ .should = lists[0].items, .must = lists[1].items, .not = lists[2].items } };
    }

    fn item(p: *Parser, depth: usize, boost: f64) Error!Item {
        p.space();
        var role: Role = .plain;
        if (p.keyword("NOT")) {
            role = .not;
            p.space();
        } else if (p.at < p.s.len and (p.s[p.at] == '+' or p.s[p.at] == '-')) {
            role = if (p.s[p.at] == '+') .must else .not;
            p.at += 1;
            // A sign by itself is punctuation.
            if (p.at >= p.s.len or isSpace(p.s[p.at])) return .{ .role = .plain, .node = .none };
        }
        if (p.at >= p.s.len or p.s[p.at] == ')') return error.MissingOperand;
        if (p.peekOperator()) return error.MissingOperand;
        return .{ .role = role, .node = try p.atom(depth, boost) };
    }

    fn peekOperator(p: *Parser) bool {
        const at = p.at;
        defer p.at = at;
        return p.keyword("OR") or p.keyword("AND") or p.keyword("NOT");
    }

    fn atom(p: *Parser, depth: usize, outer: f64) Error!Node {
        p.clauses += 1;
        if (p.clauses > max_clauses) return error.TooManyClauses;
        if (p.s[p.at] == '(') {
            // The boost stands behind the group and applies to all that is in it.
            p.at += 1;
            var n = try p.any(depth + 1, outer);
            if (p.at >= p.s.len) return error.UnbalancedParenthesis;
            p.at += 1;
            const b = try p.readBoost();
            if (b != 1) scale(&n, b);
            return n;
        }
        var field: ?u8 = null;
        if (std.mem.indexOfAny(u8, p.s[p.at..], ": \t\r\n()\"")) |n| if (p.s[p.at + n] == ':') {
            if (p.fields.find(p.fields.ctx, p.s[p.at..][0..n])) |f| {
                field = f;
                p.at += n + 1;
                if (p.at >= p.s.len or isSpace(p.s[p.at]) or p.s[p.at] == ')') return error.MissingOperand;
            }
        };
        if (p.s[p.at] == '"') {
            const end = std.mem.indexOfScalarPos(u8, p.s, p.at + 1, '"') orelse return error.UnbalancedQuote;
            const text = p.s[p.at + 1 .. end];
            p.at = end + 1;
            const prefix = p.at < p.s.len and p.s[p.at] == '*';
            if (prefix) p.at += 1;
            return p.leaf(field, text, prefix, outer * try p.readBoost());
        }
        const from = p.at;
        while (p.at < p.s.len and !isSpace(p.s[p.at]) and std.mem.indexOfScalar(u8, "()\"^", p.s[p.at]) == null) p.at += 1;
        var text = p.s[from..p.at];
        // A caret that begins no boost, or a parenthesis behind `field:`.
        if (text.len == 0 and p.s[p.at] != '^') return error.MissingOperand;
        const b = try p.readBoost();
        if (std.mem.eql(u8, text, "*") and field == null) return .all;
        const prefix = std.mem.endsWith(u8, text, "*");
        if (prefix) text = text[0 .. text.len - 1];
        return p.leaf(field, text, prefix, outer * b);
    }

    fn scale(n: *Node, by: f64) void {
        switch (n.*) {
            .none, .all => {},
            .text => |*t| t.boost *= by,
            .group => |g| inline for (.{ g.must, g.should }) |list| {
                // Made by this parser, in its arena.
                for (@constCast(list)) |*x| scale(x, by);
            },
        }
    }

    fn readBoost(p: *Parser) Error!f64 {
        if (p.at >= p.s.len or p.s[p.at] != '^') return 1;
        const from = p.at + 1;
        p.at = from;
        while (p.at < p.s.len and (std.ascii.isDigit(p.s[p.at]) or p.s[p.at] == '.')) p.at += 1;
        if (p.at - from > 16) return error.InvalidBoost;
        const v = std.fmt.parseFloat(f64, p.s[from..p.at]) catch return error.InvalidBoost;
        if (!(v >= 0 and v <= 1000)) return error.InvalidBoost;
        return v;
    }

    fn leaf(p: *Parser, field: ?u8, text: []const u8, prefix: bool, b: f64) Error!Node {
        var terms: std.ArrayList([]const u8) = .empty;
        p.words.start(text);
        while (try p.words.next()) |t| try terms.append(p.a, try p.a.dupe(u8, t.term));
        p.clauses += terms.items.len -| 1;
        if (p.clauses > max_clauses) return error.TooManyClauses;
        if (terms.items.len == 0) return .none;
        return .{ .text = .{ .field = field, .terms = terms.items, .prefix = prefix, .boost = b } };
    }
};

/// A query of any text, none of it special: every word is optional.
pub fn plain(a: std.mem.Allocator, words: *analyzer.Analyzer, text: []const u8, default: Default) Error!Node {
    if (text.len > max_query) return error.QueryTooLong;
    var nodes: std.ArrayList(Node) = .empty;
    words.start(text);
    while (try words.next()) |t| {
        const term = for (nodes.items) |n| {
            if (std.mem.eql(u8, n.text.terms[0], t.term)) break null;
        } else try a.dupe(u8, t.term);
        const terms = try a.alloc([]const u8, 1);
        terms[0] = term orelse continue;
        if (nodes.items.len == max_clauses) return error.TooManyClauses;
        try nodes.append(a, .{ .text = .{ .field = null, .terms = terms, .prefix = false, .boost = 1 } });
    }
    return switch (nodes.items.len) {
        0 => .none,
        1 => nodes.items[0],
        else => .{ .group = .{ .must = if (default == .all) nodes.items else &.{}, .should = if (default == .any) nodes.items else &.{}, .not = &.{} } },
    };
}
