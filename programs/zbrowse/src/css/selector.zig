//! Selectors: parsing, specificity and matching against the document.
//!
//! Matching counts its steps against a budget, so a page cannot make styling take forever with
//! long chains of combinators; past the budget selectors stop matching.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tk = @import("tokenizer.zig");
const values = @import("values.zig");
const dom = @import("../html/dom.zig");
const Flat = @import("../html/flat.zig").Flat;
const Token = tk.Token;
const Reader = values.Reader;
const NodeId = dom.NodeId;

pub const Combinator = enum { descendant, child, next, later };

pub const AttrOp = enum { exists, equals, includes, dash, prefix, suffix, substring };

pub const Pseudo = union(enum) {
    root,
    /// The element a script searches from; the root in style sheets.
    scope,
    hover,
    active,
    focus,
    focus_visible,
    focus_within,
    indeterminate,
    link,
    empty,
    first_child,
    last_child,
    only_child,
    first_of_type,
    last_of_type,
    only_of_type,
    checked,
    disabled,
    enabled,
    required,
    optional,
    open,
    /// Only who runs the page's scripts can tell; never true without them.
    asked: dom.State,
    /// `:state(name)`.
    named: []const u8,
    /// A slot that something is assigned to.
    has_slotted,
    /// Known states that are never true here: `:visited`, `:autofill`, …
    never,
};

pub const Nth = struct { a: i32, b: i32, last: bool, of_type: bool, of: []const Complex = &.{} };

pub const Simple = union(enum) {
    universal,
    tag: struct { name: []const u8, tag: dom.Tag },
    id: []const u8,
    class: []const u8,
    attr: struct { name: []const u8, op: AttrOp, value: []const u8, ignore_case: bool },
    pseudo: Pseudo,
    nth: Nth,
    is: []const Complex,
    not: []const Complex,
    lang: []const u8,
    /// Selectors that start from the element itself, which `anchor` stands for.
    has: []const Complex,
    anchor,
    /// The element whose shadow tree the sheet is in, when one of these fits it; any if empty.
    host: []const Complex,
    /// The same when one of these fits it or something around it.
    host_context: []const Complex,
};

/// A selector whose last step leaves the tree it is written for (CSS Scoping 1, CSS Shadow Parts).
pub const Across = struct {
    kind: enum {
        /// The compounds fit a slot; meant is what is assigned to it.
        slotted,
        /// The compounds fit an element; meant are named parts of its shadow tree.
        part,
    },
    /// Names a part must have.
    names: []const []const u8 = &.{},
    /// What the element that is meant must be.
    simples: []const Simple = &.{},
    pseudo: PseudoElement = .none,
};

pub const Compound = struct {
    simples: []const Simple,
    /// How this compound relates to the one before it.
    comb: Combinator = .descendant,
};

pub const PseudoElement = enum { none, before, after, marker, other };

pub const Complex = struct {
    compounds: []const Compound,
    /// ids << 20 | classes << 10 | types
    specificity: u32 = 0,
    /// `other` when `across` is set, so that who does not know of it finds nothing.
    pseudo: PseudoElement = .none,
    across: ?*const Across = null,
};

pub const limits = struct {
    pub const max_compounds = 32;
    pub const max_simples = 32;
    pub const max_list = 2048;
    pub const max_depth = 8;
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

pub const Parser = struct {
    arena: Allocator,
    /// The enclosing rule's selectors, which `&` stands for.
    parent: ?[]const Complex = null,
    /// Inside `:has()`, where each selector starts from the element being tested.
    relative: bool = false,

    /// Parse a comma-separated list. Null when any selector in it is invalid.
    pub fn list(p: Parser, toks: []const Token, nested: bool, depth: usize) Allocator.Error!?[]const Complex {
        var out: std.ArrayList(Complex) = .empty;
        var r: Reader = .{ .toks = toks };
        if (r.done()) return null;
        while (r.untilComma()) |part| {
            if (out.items.len >= limits.max_list) return null;
            const c = try p.complex(part, nested, depth) orelse return null;
            try out.append(p.arena, c);
        }
        if (toks[lastIndex(toks)].kind == .comma) return null;
        return out.items;
    }

    fn lastIndex(toks: []const Token) usize {
        var i = toks.len - 1;
        while (i > 0 and toks[i].kind == .whitespace) i -= 1;
        return i;
    }

    /// The forgiving list of `:is()` and `:where()`: invalid members are dropped.
    fn forgiving(p: Parser, toks: []const Token, depth: usize) Allocator.Error![]const Complex {
        var out: std.ArrayList(Complex) = .empty;
        var r: Reader = .{ .toks = toks };
        while (r.untilComma()) |part| {
            if (out.items.len >= limits.max_list) break;
            if (try p.complex(part, false, depth)) |c| if (c.pseudo == .none) try out.append(p.arena, c);
        }
        return out.items;
    }

    fn maxSpecificity(l: []const Complex) u32 {
        var m: u32 = 0;
        for (l) |c| m = @max(m, c.specificity);
        return m;
    }

    fn complex(p: Parser, toks_in: []const Token, nested: bool, depth: usize) Allocator.Error!?Complex {
        if (depth > limits.max_depth) return null;
        var toks = toks_in;
        while (toks.len > 0 and toks[toks.len - 1].kind == .whitespace) toks = toks[0 .. toks.len - 1];
        var i: usize = 0;
        while (i < toks.len and toks[i].kind == .whitespace) i += 1;
        if (i == toks.len) return null;

        var out: std.ArrayList(Compound) = .empty;
        var result: Complex = .{ .compounds = &.{} };
        var comb: Combinator = .descendant;
        if (nested) {
            const has_amp = for (toks) |t| {
                if (t.isDelim('&')) break true;
            } else false;
            if (!has_amp) {
                try out.append(p.arena, .{ .simples = try p.parentSimple(&result) });
                if (combinatorOf(toks[i])) |c| {
                    comb = c;
                    i += 1;
                    while (i < toks.len and toks[i].kind == .whitespace) i += 1;
                }
            }
        }
        while (true) {
            if (out.items.len >= limits.max_compounds) return null;
            const simples = try p.compound(toks, &i, &result, depth) orelse return null;
            try out.append(p.arena, .{ .simples = simples, .comb = comb });
            if (i == toks.len) break;
            if (result.pseudo != .none) return null;
            comb = .descendant;
            var spaced = false;
            while (i < toks.len and toks[i].kind == .whitespace) : (i += 1) spaced = true;
            if (combinatorOf(toks[i])) |c| {
                comb = c;
                i += 1;
                while (i < toks.len and toks[i].kind == .whitespace) i += 1;
                if (i == toks.len) return null;
            } else if (!spaced) return null;
        }
        result.compounds = out.items;
        return result;
    }

    fn combinatorOf(t: Token) ?Combinator {
        if (t.isDelim('>')) return .child;
        if (t.isDelim('+')) return .next;
        if (t.isDelim('~')) return .later;
        return null;
    }

    /// The simple selector for `&`. At the top level it is `:scope`, the root element.
    fn parentSimple(p: Parser, result: *Complex) Allocator.Error![]const Simple {
        const s = try p.arena.alloc(Simple, 1);
        if (p.relative) {
            s[0] = .anchor;
            return s;
        }
        if (p.parent) |l| {
            s[0] = .{ .is = l };
            result.specificity +|= maxSpecificity(l);
        } else s[0] = .{ .pseudo = .scope };
        return s;
    }

    fn compound(p: Parser, toks: []const Token, at: *usize, result: *Complex, depth: usize) Allocator.Error!?[]const Simple {
        var out: std.ArrayList(Simple) = .empty;
        const first = at.*;
        while (at.* < toks.len) {
            if (out.items.len >= limits.max_simples) return null;
            const t = toks[at.*];
            switch (t.kind) {
                .ident, .delim => {
                    if (t.isDelim('&')) {
                        at.* += 1;
                        try out.append(p.arena, (try p.parentSimple(result))[0]);
                        continue;
                    }
                    if (t.isDelim('.')) {
                        if (at.* + 1 >= toks.len or toks[at.* + 1].kind != .ident) return null;
                        try out.append(p.arena, .{ .class = toks[at.* + 1].text });
                        at.* += 2;
                        result.specificity +|= 1 << 10;
                        continue;
                    }
                    if (t.kind == .delim and !t.isDelim('*') and !t.isDelim('|')) break;
                    if (at.* != first) return null;
                    at.* += 1;
                    var name = t;
                    // A namespace prefix is read and ignored.
                    if (t.isDelim('|') or (at.* < toks.len and toks[at.*].isDelim('|'))) {
                        if (!t.isDelim('|')) at.* += 1;
                        if (at.* >= toks.len) return null;
                        name = toks[at.*];
                        at.* += 1;
                    }
                    if (name.isDelim('*')) {
                        try out.append(p.arena, .universal);
                    } else if (name.kind == .ident) {
                        const lower = try std.ascii.allocLowerString(p.arena, name.text);
                        try out.append(p.arena, .{ .tag = .{ .name = lower, .tag = dom.Tag.of(lower) } });
                        result.specificity +|= 1;
                    } else return null;
                },
                .hash => {
                    if (!t.is_id) return null;
                    try out.append(p.arena, .{ .id = t.text });
                    at.* += 1;
                    result.specificity +|= 1 << 20;
                },
                .open_square => {
                    var r: Reader = .{ .toks = toks, .i = at.* + 1 };
                    const args = r.args();
                    at.* = r.i;
                    try out.append(p.arena, try p.attribute(args) orelse return null);
                    result.specificity +|= 1 << 10;
                },
                .colon => {
                    at.* += 1;
                    if (at.* >= toks.len) return null;
                    var element = false;
                    if (toks[at.*].kind == .colon) {
                        element = true;
                        at.* += 1;
                        if (at.* >= toks.len) return null;
                    }
                    const n = toks[at.*];
                    var args: ?[]const Token = null;
                    if (n.kind == .function) {
                        var r: Reader = .{ .toks = toks, .i = at.* + 1 };
                        args = r.args();
                        at.* = r.i;
                    } else if (n.kind == .ident) {
                        at.* += 1;
                    } else return null;
                    const legacy = eq(n.text, "before") or eq(n.text, "after") or eq(n.text, "first-line") or eq(n.text, "first-letter");
                    if (element and args != null and (eq(n.text, "slotted") or eq(n.text, "part"))) {
                        result.across = try p.across(eq(n.text, "part"), args.?, toks[at.*..], result, depth) orelse return null;
                        result.pseudo = .other;
                        result.specificity +|= 1;
                        at.* = toks.len;
                        if (out.items.len == 0) try out.append(p.arena, .universal);
                        return out.items;
                    }
                    if (element or legacy) {
                        result.pseudo = pseudoElement(n.text) orelse return null;
                        result.specificity +|= 1;
                        if (at.* < toks.len and result.pseudo == .other) at.* = toks.len;
                        if (out.items.len == 0) try out.append(p.arena, .universal);
                        return if (at.* == toks.len) out.items else null;
                    }
                    if (args) |x| {
                        try out.append(p.arena, try p.functional(n.text, x, result, depth) orelse return null);
                    } else {
                        try out.append(p.arena, if (eq(n.text, "host")) .{ .host = &.{} } else .{ .pseudo = pseudoClass(n.text) orelse return null });
                        result.specificity +|= 1 << 10;
                    }
                },
                else => break,
            }
        }
        return if (out.items.len > 0) out.items else null;
    }

    /// `after` is what follows the closing bracket.
    fn across(p: Parser, part: bool, args: []const Token, after: []const Token, result: *Complex, depth: usize) Allocator.Error!?*const Across {
        const bare: Parser = .{ .arena = p.arena };
        const x = try p.arena.create(Across);
        x.* = .{ .kind = if (part) .part else .slotted };
        if (part) {
            var names: std.ArrayList([]const u8) = .empty;
            for (args) |t| switch (t.kind) {
                .whitespace => {},
                .ident => try names.append(p.arena, t.text),
                else => return null,
            };
            if (names.items.len == 0) return null;
            x.names = names.items;
        } else {
            const l = try bare.list(args, false, depth + 1) orelse return null;
            if (l.len != 1 or l[0].compounds.len != 1 or l[0].pseudo != .none) return null;
            x.simples = l[0].compounds[0].simples;
            result.specificity +|= l[0].specificity;
        }
        if (after.len == 0) return x;
        if (after[0].kind != .colon) return null;
        const c = try bare.complex(after, false, depth + 1) orelse return null;
        if (c.compounds.len != 1 or c.across != null) return null;
        const more = try p.following(c.compounds[0].simples, part) orelse return null;
        x.simples = if (part) more else try std.mem.concat(p.arena, Simple, &.{ x.simples, more });
        x.pseudo = c.pseudo;
        result.specificity +|= c.specificity;
        return x;
    }

    /// What may be asked of an element that is assigned to a slot or a part, after it is named:
    /// nothing, or how it is used, but never where it stands. Null when it asks for more, except in
    /// a forgiving list, which only loses that member.
    fn following(p: Parser, simples: []const Simple, part: bool) Allocator.Error!?[]const Simple {
        const out = try p.arena.dupe(Simple, simples);
        for (out) |*s| switch (s.*) {
            .universal => {},
            .is => |l| {
                var kept: std.ArrayList(Complex) = .empty;
                for (l) |c| if (part and try p.areFollowing(&.{c})) try kept.append(p.arena, c);
                s.* = .{ .is = kept.items };
            },
            .not => |l| if (!part or !try p.areFollowing(l)) return null,
            .lang => if (!part) return null,
            .pseudo => |k| if (!part) return null else switch (k) {
                .root, .scope, .empty, .first_child, .last_child, .only_child, .first_of_type, .last_of_type, .only_of_type => return null,
                else => {},
            },
            else => return null,
        };
        return out;
    }

    fn areFollowing(p: Parser, l: []const Complex) Allocator.Error!bool {
        for (l) |c| if (c.compounds.len != 1 or try p.following(c.compounds[0].simples, true) == null) return false;
        return true;
    }

    fn attribute(p: Parser, toks: []const Token) Allocator.Error!?Simple {
        var r: Reader = .{ .toks = toks };
        var n = r.next() orelse return null;
        if (n.isDelim('*') or n.isDelim('|')) {
            if (n.isDelim('*') and !r.eatDelim('|')) return null;
            n = r.next() orelse return null;
        }
        if (n.kind != .ident) return null;
        const name = try std.ascii.allocLowerString(p.arena, n.text);
        const op_tok = r.next() orelse return .{ .attr = .{ .name = name, .op = .exists, .value = "", .ignore_case = false } };
        if (op_tok.kind != .delim) return null;
        const op: AttrOp = switch (op_tok.text[0]) {
            '=' => .equals,
            '~' => .includes,
            '|' => .dash,
            '^' => .prefix,
            '$' => .suffix,
            '*' => .substring,
            else => return null,
        };
        if (op != .equals and !r.eatDelim('=')) return null;
        const v = r.next() orelse return null;
        if (v.kind != .ident and v.kind != .string) return null;
        // `type` and a few other HTML attributes compare without regard to case.
        var ci = eq(name, "type") or eq(name, "align") or eq(name, "dir") or eq(name, "method") or eq(name, "rel");
        if (r.next()) |f| {
            if (f.isIdent("i")) ci = true else if (f.isIdent("s")) ci = false else return null;
        }
        if (!r.done()) return null;
        return .{ .attr = .{ .name = name, .op = op, .value = v.text, .ignore_case = ci } };
    }

    fn functional(p: Parser, name: []const u8, args: []const Token, result: *Complex, depth: usize) Allocator.Error!?Simple {
        if (eq(name, "is") or eq(name, "matches") or eq(name, "-webkit-any") or eq(name, "-moz-any") or eq(name, "where")) {
            const l = try p.forgiving(args, depth + 1);
            if (!eq(name, "where")) result.specificity +|= maxSpecificity(l);
            return .{ .is = l };
        }
        if (eq(name, "not")) {
            const l = try p.list(args, false, depth + 1) orelse return null;
            for (l) |c| if (c.pseudo != .none) return null;
            result.specificity +|= maxSpecificity(l);
            return .{ .not = l };
        }
        if (eq(name, "has")) {
            if (p.relative) return null;
            const inner: Parser = .{ .arena = p.arena, .relative = true };
            const l = try inner.list(args, true, depth + 1) orelse return null;
            for (l) |c| if (c.pseudo != .none) return null;
            result.specificity +|= maxSpecificity(l);
            return .{ .has = l };
        }
        result.specificity +|= 1 << 10;
        if (eq(name, "host") or eq(name, "host-context")) {
            const l = try p.list(args, false, depth + 1) orelse return null;
            if (l.len != 1 or l[0].compounds.len != 1 or l[0].pseudo != .none) return null;
            result.specificity +|= l[0].specificity;
            return if (eq(name, "host")) .{ .host = l } else .{ .host_context = l };
        }
        if (eq(name, "state")) {
            var r: Reader = .{ .toks = args };
            const t = r.next() orelse return null;
            return if (t.kind == .ident and r.next() == null) .{ .pseudo = .{ .named = t.text } } else null;
        }
        if (eq(name, "lang")) {
            var r: Reader = .{ .toks = args };
            const t = r.next() orelse return null;
            return if (t.kind == .ident or t.kind == .string) .{ .lang = t.text } else null;
        }
        const nth = std.meta.stringToEnum(enum { @"nth-child", @"nth-last-child", @"nth-of-type", @"nth-last-of-type" }, name);
        if (nth) |k| {
            const of_type = k == .@"nth-of-type" or k == .@"nth-last-of-type";
            const at = for (args, 0..) |t, i| {
                if (t.isIdent("of")) break i;
            } else args.len;
            var of: []const Complex = &.{};
            if (at < args.len) {
                if (of_type) return null;
                of = try p.list(args[at + 1 ..], false, depth + 1) orelse return null;
                for (of) |c| if (c.pseudo != .none) return null;
                result.specificity +|= maxSpecificity(of);
            }
            const ab = parseAnB(args[0..at]) orelse return null;
            return .{ .nth = .{ .of = of, .a = ab[0], .b = ab[1], .last = k == .@"nth-last-child" or k == .@"nth-last-of-type", .of_type = of_type } };
        }
        // Valid, and never true in this browser.
        if (eq(name, "dir") or eq(name, "active-view-transition-type")) return .{ .pseudo = .never };
        return null;
    }
};

fn pseudoClass(name: []const u8) ?Pseudo {
    const map = .{
        .{ "root", .root },               .{ "scope", .scope },                .{ "link", .link },
        .{ "any-link", .link },           .{ "empty", .empty },                .{ "first-child", .first_child },
        .{ "last-child", .last_child },   .{ "only-child", .only_child },      .{ "first-of-type", .first_of_type },
        .{ "last-of-type", .last_of_type }, .{ "only-of-type", .only_of_type }, .{ "checked", .checked },
        .{ "disabled", .disabled },       .{ "enabled", .enabled },            .{ "required", .required },
        .{ "optional", .optional },       .{ "open", .open },                  .{ "hover", .hover },
        .{ "active", .active },           .{ "focus", .focus },                .{ "focus-visible", .focus_visible },
        .{ "focus-within", .focus_within }, .{ "indeterminate", .indeterminate },    .{ "has-slotted", .has_slotted },
    };
    inline for (map) |m| if (eq(name, m[0])) return m[1];
    for (std.enums.values(dom.State)) |s| if (eq(name, @tagName(s))) return .{ .asked = s };
    inline for (.{
        "visited",           "target-within", "default", "user-valid", "user-invalid", "autofill", "fullscreen", "popover-open",
        "playing",  "paused",   "-webkit-autofill", "blank",        "current",       "past",    "future",
        "active-view-transition", "picture-in-picture", "xr-overlay", "seeking", "stalled", "buffering", "muted", "volume-locked", "local-link",
    }) |n| if (eq(name, n)) return .never;
    return null;
}

fn pseudoElement(name: []const u8) ?PseudoElement {
    if (eq(name, "before")) return .before;
    if (eq(name, "after")) return .after;
    if (eq(name, "marker")) return .marker;
    inline for (.{ "first-line", "first-letter", "selection", "placeholder", "backdrop", "file-selector-button", "cue", "details-content", "view-transition", "view-transition-group", "view-transition-image-pair", "view-transition-old", "view-transition-new", "view-transition-group-children", "search-text", "column", "scroll-marker", "scroll-marker-group", "scroll-button", "highlight", "spelling-error", "grammar-error", "target-text", "picker", "picker-icon", "checkmark" }) |n| if (eq(name, n)) return .other;
    // Vendor pseudo-elements are valid and match nothing.
    return if (std.ascii.startsWithIgnoreCase(name, "-webkit-") or std.ascii.startsWithIgnoreCase(name, "-moz-")) .other else null;
}

/// The An+B notation: `odd`, `3`, `2n+1`, `-n + 3`.
pub fn parseAnB(toks: []const Token) ?[2]i32 {
    // Joined without comments; a space only where one stood, since `+ 2n` and `2n` differ.
    var b: [48]u8 = undefined;
    var n: usize = 0;
    for (toks) |t| {
        var num: [24]u8 = undefined;
        const s = switch (t.kind) {
            .whitespace => " ",
            .ident => t.text,
            .number, .dimension => blk: {
                if (!t.is_int or @abs(t.num) > 1e6) return null;
                break :blk std.fmt.bufPrint(&num, "{s}{d}", .{ if (t.plus) "+" else "", @as(i32, @intFromFloat(t.num)) }) catch return null;
            },
            .delim => t.text,
            else => return null,
        };
        if (n + s.len + t.text.len > b.len) return null;
        @memcpy(b[n..][0..s.len], s);
        n += s.len;
        if (t.kind == .dimension) {
            @memcpy(b[n..][0..t.text.len], t.text);
            n += t.text.len;
        }
    }
    const s = std.mem.trim(u8, std.ascii.lowerString(b[0..n], b[0..n]), " ");
    if (std.mem.eql(u8, s, "odd")) return .{ 2, 1 };
    if (std.mem.eql(u8, s, "even")) return .{ 2, 0 };
    const at_n = std.mem.indexOfScalar(u8, s, 'n') orelse {
        return .{ 0, std.fmt.parseInt(i32, s, 10) catch return null };
    };
    const head = s[0..at_n];
    const a: i32 = if (head.len == 0 or std.mem.eql(u8, head, "+")) 1 else if (std.mem.eql(u8, head, "-")) -1 else std.fmt.parseInt(i32, head, 10) catch return null;
    const tail = std.mem.trim(u8, s[at_n + 1 ..], " ");
    if (tail.len == 0) return .{ a, 0 };
    if (tail[0] != '+' and tail[0] != '-') return null;
    const digits = std.mem.trim(u8, tail[1..], " ");
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    const v = std.fmt.parseInt(i32, digits, 10) catch return null;
    return .{ a, if (tail[0] == '-') -v else v };
}

// ---- matching --------------------------------------------------------------------------------------

/// What matching needs to know about an element, gathered once for the whole document.
pub const Info = struct {
    id: []const u8 = "",
    classes: []const []const u8 = &.{},
    /// Position among element siblings, from 1.
    index: u32 = 0,
};

pub const Matcher = struct {
    doc: *const dom.Document,
    /// Null: ids, classes and positions are looked up as they are needed, which suits a few tests
    /// on a document that changes.
    info: ?[]const Info,
    /// What `:scope` stands for; `none` for the root.
    scope: NodeId = dom.none,
    /// The element whose shadow tree the selectors are written in; `none` for the page's own. To
    /// them it is above the tree, and has no features but those `:host` asks for.
    host: NodeId = dom.none,
    /// What is assigned to slots; without it no slot is taken to have anything.
    flat: ?*const Flat = null,
    /// In quirks mode ids and classes compare without regard to case.
    quirks: bool = false,
    steps: u64 = 0,
    /// The element whose `:has()` is being tested.
    anchor: NodeId = dom.none,
    max_steps: u64 = 300_000_000,

    pub fn init(arena: Allocator, doc: *const dom.Document) Allocator.Error!Matcher {
        const info = try arena.alloc(Info, doc.nodes.items.len);
        @memset(info, .{});
        for (doc.nodes.items, 0..) |*n, i| {
            if (n.kind != .element) continue;
            var out: Info = .{};
            for (n.attrs) |a| {
                if (a.ns != .none) continue;
                if (std.mem.eql(u8, a.name, "id")) out.id = a.value;
                if (std.mem.eql(u8, a.name, "class")) {
                    var list: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.tokenizeAny(u8, a.value, " \t\n\x0c\r");
                    while (it.next()) |c| if (list.items.len < 256) try list.append(arena, c);
                    out.classes = list.items;
                }
            }
            out.index = info[i].index;
            info[i] = out;
        }
        for (doc.nodes.items) |*n| {
            var k: u32 = 0;
            var c = n.first;
            while (c != dom.none) : (c = doc.get(c).next) if (doc.get(c).kind == .element) {
                k += 1;
                info[c].index = k;
            };
        }
        return .{ .doc = doc, .info = info, .quirks = doc.quirks == .quirks };
    }

    pub fn direct(doc: *const dom.Document) Matcher {
        return .{ .doc = doc, .info = null, .quirks = doc.quirks == .quirks };
    }

    fn plainAttr(m: *const Matcher, id: NodeId, name: []const u8) []const u8 {
        for (m.doc.get(id).attrs) |a| if (a.ns == .none and std.mem.eql(u8, a.name, name)) return a.value;
        return "";
    }

    fn hasClass(m: *Matcher, id: NodeId, want: []const u8) bool {
        if (m.info) |t| {
            for (t[id].classes) |c| if (m.sameText(c, want)) return true;
            return false;
        }
        const all = m.plainAttr(id, "class");
        m.steps += all.len / 8;
        var it = std.mem.tokenizeAny(u8, all, " \t\n\x0c\r");
        while (it.next()) |c| if (m.sameText(c, want)) return true;
        return false;
    }

    /// Position among element siblings, from 1.
    fn index(m: *Matcher, id: NodeId) u32 {
        if (m.info) |t| return t[id].index;
        var n: u32 = 1;
        var p = m.previous(id);
        while (p != dom.none) : (p = m.previous(p)) {
            m.steps += 1;
            n += 1;
        }
        return n;
    }

    /// Whether `id` matches `c`, its pseudo-element left aside.
    pub fn matches(m: *Matcher, c: *const Complex, id: NodeId) bool {
        return m.from(c.compounds, id) == .yes;
    }

    /// `dead` means no element further up can help either, so the search stops at once.
    const Result = enum { yes, no, dead };

    fn from(m: *Matcher, compounds: []const Compound, id: NodeId) Result {
        const last = &compounds[compounds.len - 1];
        if (id == m.host and compounds.len > 1) return .dead;
        for (last.simples) |*s| if (!m.simple(s, id)) return .no;
        if (compounds.len == 1) return .yes;
        const rest = compounds[0 .. compounds.len - 1];
        switch (last.comb) {
            .child => {
                const p = m.parent(id);
                return if (p == dom.none) .dead else m.from(rest, p);
            },
            .descendant => {
                var p = m.parent(id);
                while (p != dom.none) : (p = m.parent(p)) {
                    const r = m.from(rest, p);
                    if (r != .no) return r;
                    if (m.steps > m.max_steps) return .dead;
                }
                return .dead;
            },
            .next => {
                const p = m.previous(id);
                return if (p == dom.none) .no else notDead(m.from(rest, p));
            },
            .later => {
                var p = m.previous(id);
                while (p != dom.none) : (p = m.previous(p)) {
                    if (m.from(rest, p) == .yes) return .yes;
                    if (m.steps > m.max_steps) return .dead;
                }
                return .no;
            },
        }
    }

    fn notDead(r: Result) Result {
        return if (r == .dead) .no else r;
    }

    fn parent(m: *const Matcher, id: NodeId) NodeId {
        if (id == m.host) return dom.none;
        const p = m.doc.get(id).parent;
        if (p == dom.none) return p;
        const n = m.doc.get(p);
        if (n.kind == .element) return p;
        return if (m.host != dom.none and n.kind == .fragment and n.host == m.host) m.host else dom.none;
    }

    fn previous(m: *Matcher, id: NodeId) NodeId {
        var p = m.doc.get(id).prev;
        while (p != dom.none and m.doc.get(p).kind != .element) : (m.steps += 1) p = m.doc.get(p).prev;
        return p;
    }

    fn following(m: *Matcher, id: NodeId) NodeId {
        var p = m.doc.get(id).next;
        while (p != dom.none and m.doc.get(p).kind != .element) : (m.steps += 1) p = m.doc.get(p).next;
        return p;
    }

    /// Look for an element that `c`, which starts from `id`, ends on.
    fn hasOne(m: *Matcher, c: *const Complex, id: NodeId) bool {
        if (c.compounds.len < 2) return false;
        const first = c.compounds[1].comb;
        const one = c.compounds.len == 2;
        const d = m.doc;
        if (first == .child or first == .descendant) {
            if (one and first == .child) {
                var k = d.get(id).first;
                while (k != dom.none) : (k = d.get(k).next) {
                    m.steps += 1;
                    if (d.get(k).kind == .element and m.matches(c, k)) return true;
                }
                return false;
            }
            return m.within(c, id);
        }
        var k = m.following(id);
        while (k != dom.none) : (k = m.following(k)) {
            if (m.matches(c, k) or !one and m.within(c, k)) return true;
            if (one and first == .next or m.steps > m.max_steps) return false;
        }
        return false;
    }

    fn within(m: *Matcher, c: *const Complex, top: NodeId) bool {
        var k = m.doc.nextInTree(top, top);
        while (k != dom.none) : (k = m.doc.nextInTree(k, top)) {
            m.steps += 1;
            if (m.steps > m.max_steps) return false;
            if (m.doc.get(k).kind == .element and m.matches(c, k)) return true;
        }
        return false;
    }

    fn sameText(m: *const Matcher, a: []const u8, b: []const u8) bool {
        return if (m.quirks) eq(a, b) else std.mem.eql(u8, a, b);
    }

    fn simple(m: *Matcher, s: *const Simple, id: NodeId) bool {
        m.steps += 1;
        if (m.steps > m.max_steps) return false;
        const n = m.doc.get(id);
        if (id == m.host) switch (s.*) {
            .is, .host, .host_context => {},
            .not => |l| {
                // What asks for features is as untrue of it as its opposite.
                for (l) |*c| for (c.compounds) |k| for (k.simples) |x| if (x != .host and x != .host_context) return false;
            },
            else => return false,
        };
        switch (s.*) {
            .universal => return true,
            .tag => |t| return if (n.tag != .other or t.tag != .other) n.tag == t.tag else eq(n.data, t.name),
            .id => |x| {
                const own = if (m.info) |t| t[id].id else m.plainAttr(id, "id");
                return own.len > 0 and m.sameText(own, x);
            },
            .class => |x| return m.hasClass(id, x),
            .attr => |a| {
                for (n.attrs) |x| if (eq(x.name, a.name)) return attrMatches(x.value, a.op, a.value, a.ignore_case);
                return false;
            },
            .pseudo => |p| return m.pseudo(p, id, n),
            .nth => |x| {
                const at: i64 = if (x.of.len > 0) m.positionAmong(id, x.last, x.of) orelse return false else m.position(id, x.last, x.of_type);
                const d = at - x.b;
                if (x.a == 0) return d == 0;
                return @rem(d, x.a) == 0 and @divTrunc(d, x.a) >= 0;
            },
            .is => |l| {
                for (l) |*c| if (m.matches(c, id)) return true;
                return false;
            },
            .not => |l| {
                for (l) |*c| if (m.matches(c, id)) return false;
                return true;
            },
            .anchor => return id == m.anchor,
            .host => |l| return id == m.host and (l.len == 0 or m.outside(l, id)),
            .host_context => |l| {
                if (id != m.host) return false;
                var x = id;
                while (x != dom.none) : (x = m.doc.parentOrHost(x)) {
                    if (m.steps > m.max_steps) return false;
                    if (m.doc.get(x).kind == .element and m.outside(l, x)) return true;
                }
                return false;
            },
            .has => |l| {
                const outer = m.anchor;
                defer m.anchor = outer;
                m.anchor = id;
                for (l) |*c| if (m.hasOne(c, id)) return true;
                return false;
            },
            .lang => |want| {
                var e = id;
                while (e != dom.none) : (e = m.doc.parentOrHost(e)) {
                    m.steps += 1;
                    const x = m.doc.get(e);
                    if (x.kind != .element) continue;
                    const v = for (x.attrs) |*a| {
                        if (a.ns == .xml and std.mem.eql(u8, a.name, "lang")) break a.value;
                    } else if (x.ns == .html) m.doc.attr(e, "lang") orelse continue else continue;
                    return attrMatches(v, .dash, want, true);
                }
                return attrMatches(m.doc.pageLanguage() orelse return false, .dash, want, true);
            },
        }
    }

    /// Match as the tree of `id` itself sees it.
    fn outside(m: *Matcher, l: []const Complex, id: NodeId) bool {
        const inside = m.host;
        defer m.host = inside;
        m.host = dom.none;
        for (l) |*c| if (m.matches(c, id)) return true;
        return false;
    }

    /// Whether `id`, which is assigned to `via` or is a part of its shadow tree, is what `c` means.
    pub fn reaches(m: *Matcher, c: *const Complex, id: NodeId, via: NodeId) bool {
        const x = c.across orelse return false;
        if (!m.matches(c, via)) return false;
        const inside = m.host;
        defer m.host = inside;
        m.host = dom.none;
        for (x.simples) |*s| if (!m.simple(s, id)) return false;
        return true;
    }

    fn position(m: *Matcher, id: NodeId, last: bool, of_type: bool) i64 {
        if (!last and !of_type) return m.index(id);
        const n = m.doc.get(id);
        var k: i64 = 1;
        var p = if (last) m.following(id) else m.previous(id);
        while (p != dom.none) : (p = if (last) m.following(p) else m.previous(p)) {
            m.steps += 1;
            if (!of_type or sameType(m.doc.get(p), n)) k += 1;
        }
        return k;
    }

    /// The same among those that fit one of `of`; null when `id` itself does not.
    fn positionAmong(m: *Matcher, id: NodeId, last: bool, of: []const Complex) ?i64 {
        var k: i64 = 0;
        var p = id;
        while (p != dom.none) : (p = if (last) m.following(p) else m.previous(p)) {
            m.steps += 1;
            const fits = for (of) |*c| {
                if (m.matches(c, p)) break true;
            } else false;
            if (fits) k += 1 else if (p == id) return null;
            if (m.steps > m.max_steps) return null;
        }
        return k;
    }

    fn sameType(a: *const dom.Node, b: *const dom.Node) bool {
        return a.ns == b.ns and a.tag == b.tag and (a.tag != .other or std.mem.eql(u8, a.data, b.data));
    }

    fn pseudo(m: *Matcher, p: Pseudo, id: NodeId, n: *const dom.Node) bool {
        switch (p) {
            .root => return n.parent == dom.Document.root,
            .scope => return if (m.scope == dom.none) n.parent == dom.Document.root else id == m.scope,
            .hover => return m.around(m.doc.hover, id),
            .active => return m.around(m.doc.active, id) or m.doc.active_too.id != dom.none and m.doc.deref(m.doc.active_too) == id,
            .focus => {
                if (m.doc.focus.id == id) return m.doc.deref(m.doc.focus) == id;
                // The elements whose shadow trees it is in have it too.
                if (m.doc.shadowOf(id) == dom.none) return false;
                var x = m.doc.deref(m.doc.focus);
                while (x != dom.none and m.steps <= m.max_steps) : (m.steps += 1) {
                    const up = m.doc.get(x).parent;
                    x = if (up != dom.none) up else m.doc.hostOf(x);
                    if (up == dom.none and x == id) return true;
                }
                return false;
            },
            .focus_visible => return m.doc.focus_visible and m.doc.focus.id == id and m.doc.deref(m.doc.focus) == id,
            .focus_within => return m.around(m.doc.focus, id),
            .indeterminate => return if (m.doc.controls.get(id)) |c| c.indeterminate else false,
            .link => return (n.tag == .a or n.tag == .area) and m.doc.attr(id, "href") != null,
            .empty => {
                var c = n.first;
                while (c != dom.none) : (c = m.doc.get(c).next) {
                    m.steps += 1;
                    const k = m.doc.get(c);
                    if (k.kind == .element or (k.kind == .text and k.data.len > 0)) return false;
                }
                return true;
            },
            .first_child => return m.previous(id) == dom.none,
            .last_child => return m.following(id) == dom.none,
            .only_child => return m.previous(id) == dom.none and m.following(id) == dom.none,
            .first_of_type => return m.position(id, false, true) == 1,
            .last_of_type => return m.position(id, true, true) == 1,
            .only_of_type => return m.position(id, false, true) == 1 and m.position(id, true, true) == 1,
            .checked => return m.doc.isChecked(id),
            .disabled => return m.doc.isDisabled(id),
            .enabled => return (isControl(n.tag) or m.doc.isAssociated(id)) and !m.doc.isDisabled(id),
            .required => return isControl(n.tag) and m.doc.attr(id, "required") != null,
            .optional => return isControl(n.tag) and m.doc.attr(id, "required") == null,
            .open => return m.doc.attr(id, "open") != null,
            .asked => |s| {
                const a = m.doc.asks orelse return false;
                const before = if (m.doc.steps) |c| c.* else 0;
                const yes = a.f(a.ctx, id, s);
                if (m.doc.steps) |c| m.steps += c.* -% before;
                return yes;
            },
            .named => |s| return if (m.doc.asks) |a| a.named(a.ctx, id, s) else false,
            .has_slotted => return if (m.flat) |f| m.doc.isHtml(id, .slot) and m.shows(f, id, false, 0) else false,
            .never => return false,
        }
    }

    /// Whether anything is assigned to a slot, slots among it replaced by what they show. `held`
    /// says whether what the slot holds itself counts.
    fn shows(m: *Matcher, f: *const Flat, slot: NodeId, held: bool, depth: usize) bool {
        if (depth > 64) return false;
        const d = m.doc;
        const given = f.first_in.get(slot);
        if (given == null and !held) return false;
        var x = given orelse d.get(slot).first;
        while (x != dom.none) : (x = if (given != null) f.next_in.get(x) orelse dom.none else d.get(x).next) {
            m.steps += 1;
            const n = d.get(x);
            if (n.kind != .element and n.kind != .text) continue;
            if (!d.isHtml(x, .slot) or d.hostOf(d.topOf(x)) == dom.none or m.shows(f, x, true, depth + 1)) return true;
        }
        return false;
    }

    /// Whether `inner` is `id` or somewhere in it.
    fn around(m: *Matcher, inner: dom.Ref, id: NodeId) bool {
        if (inner.id == dom.none) return false;
        var x = m.doc.deref(inner);
        while (x != dom.none and x != id) : (x = m.doc.parentOrHost(x)) m.steps += 1;
        return x == id;
    }

    fn isControl(t: dom.Tag) bool {
        return switch (t) {
            .button, .input, .select, .textarea, .option, .optgroup, .fieldset => true,
            else => false,
        };
    }
};

fn attrMatches(v: []const u8, op: AttrOp, want: []const u8, ci: bool) bool {
    const same = struct {
        fn f(a: []const u8, b: []const u8, ignore: bool) bool {
            return if (ignore) eq(a, b) else std.mem.eql(u8, a, b);
        }
    }.f;
    switch (op) {
        .exists => return true,
        .equals => return same(v, want, ci),
        .includes => {
            var it = std.mem.tokenizeAny(u8, v, " \t\n\x0c\r");
            while (it.next()) |w| if (same(w, want, ci)) return true;
            return false;
        },
        .dash => return v.len >= want.len and same(v[0..want.len], want, ci) and (v.len == want.len or v[want.len] == '-'),
        .prefix => return want.len > 0 and v.len >= want.len and same(v[0..want.len], want, ci),
        .suffix => return want.len > 0 and v.len >= want.len and same(v[v.len - want.len ..], want, ci),
        .substring => return want.len > 0 and (if (ci) std.ascii.findIgnoreCase(v, want) != null else std.mem.indexOf(u8, v, want) != null),
    }
}

// ---- tests ------------------------------------------------------------------------------------------

const testing = std.testing;

test "css-parsing-tests An+B.json" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const json = try std.Io.Dir.cwd().readFileAlloc(testing.io, "testdata/css-parsing-tests/An+B.json", a, .limited(1 << 20));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const items = root.array.items;
    var failed: usize = 0;
    var i: usize = 0;
    while (i < items.len) : (i += 2) {
        const toks = try tk.tokenize(a, items[i].string);
        const got = parseAnB(toks);
        const want: ?[2]i32 = if (items[i + 1] == .null) null else .{ @intCast(items[i + 1].array.items[0].integer), @intCast(items[i + 1].array.items[1].integer) };
        if (!std.meta.eql(got, want)) {
            failed += 1;
            std.debug.print("An+B '{s}' want {any} got {any}\n", .{ items[i].string, want, got });
        }
    }
    std.debug.print("css-parsing-tests An+B: {d} run, {d} failed\n", .{ items.len / 2, failed });
    try testing.expectEqual(@as(usize, 0), failed);
}

const sample =
    \\<!doctype html><html lang=en-GB><body id=top class="Page dark"><ul><li>1<li class=on>2<li>3<li>4<li>5</ul>
    \\<div><p title="Hello World">a<a href=x>l</a></p><p>b</p><span></span></div><input type=TEXT disabled>
;

fn count(sel: []const u8) !?usize {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const doc = try @import("../html/parser.zig").parse(a, testing.allocator, sample, .{});
    var m = try Matcher.init(a, &doc);
    var bare = Matcher.direct(&doc);
    const l = try (Parser{ .arena = a }).list(try tk.tokenize(a, sel), false, 0) orelse return null;
    var n: usize = 0;
    for (doc.nodes.items, 0..) |x, id| {
        if (x.kind != .element) continue;
        const hit = for (l) |*c| {
            if (m.matches(c, @intCast(id))) break true;
        } else false;
        // With the table of the document or without, the answer is the same.
        for (l) |*c| {
            if (bare.matches(c, @intCast(id))) break try testing.expect(hit);
        } else try testing.expect(!hit);
        n += @intFromBool(hit);
    }
    return n;
}

test "nodes between elements count as steps" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const many = 5000;
    const gap: [many][7]u8 = @splat("<!---->".*);
    const page = try std.mem.concat(a, u8, &.{ "<body><x-a></x-a>", @as(*const [many * 7]u8, @ptrCast(&gap)), "<p>", @as(*const [many * 7]u8, @ptrCast(&gap)), "</p>", @as(*const [many * 7]u8, @ptrCast(&gap)), "<x-b></x-b>" });
    const doc = try @import("../html/parser.zig").parse(a, testing.allocator, page, .{});
    const p = doc.find(.p);
    for ([_]struct { []const u8, bool }{ .{ "x-a ~ p", true }, .{ "x-a + p", true }, .{ "p:first-child", false }, .{ "p:last-child", false }, .{ "p:has(+ x-b)", true }, .{ "p:has(> b)", false }, .{ "p:empty", true } }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var m = Matcher.direct(&doc);
        const l = (try (Parser{ .arena = a }).list(try tk.tokenize(a, c[0]), false, 0)).?;
        try testing.expectEqual(c[1], m.matches(&l[0], p));
        try testing.expect(m.steps >= many);
    }
}

test "selectors match what the Selectors standard says" {
    const cases = .{
        .{ "li", 5 },                    .{ "ul > li", 5 },               .{ "html li", 5 },          .{ "body > li", 0 },
        .{ "li + li", 4 },               .{ ".on ~ li", 3 },              .{ "li:nth-child(odd)", 3 }, .{ "li:nth-child(-n+2)", 2 },
        .{ "li:nth-last-child(2)", 1 },  .{ "li:first-child, li:last-child", 2 }, .{ "li:not(.on)", 4 }, .{ "li:is(.on, :last-child)", 2 },
        .{ "#top.Page", 1 },             .{ "#top.page", 0 },             .{ "p[title~=World]", 1 },  .{ "p[title^='hello']", 0 },
        .{ "p[title^='hello' i]", 1 },   .{ "[title$=ld]", 1 },           .{ "[title*='lo W']", 1 },  .{ "[lang|=en]", 1 },
        .{ "a:link", 1 },                .{ "a:hover", 0 },               .{ "span:empty", 1 },       .{ "p:nth-of-type(2)", 1 },
        .{ "input[type=text]", 1 },      .{ "input:disabled", 1 },        .{ ":root", 1 },            .{ "p:lang(en)", 2 },
        .{ "html body ul .on", 1 },      .{ "div > p > a", 1 },           .{ "body p + p", 1 },       .{ "*|p", 2 },
        .{ ":where(ul, div) > :first-child", 2 },
        .{ "p:has(a)", 1 },              .{ "div:has(> a)", 0 },          .{ "div:has(> p > a, li)", 1 }, .{ "li:has(+ .on)", 1 },
        .{ "li:has(~ .on)", 1 },         .{ "ul:has(+ div a)", 1 },       .{ "p:has(body a)", 0 },    .{ "li:not(:has(~ li))", 1 }, .{ "li:nth-child(2n + 1)", 3 },
    };
    inline for (cases) |c| {
        const got = try count(c[0]);
        if (got == null or got.? != c[1]) {
            std.debug.print("{s}: want {d}, got {?d}\n", .{ c[0], c[1], got });
            return error.WrongMatch;
        }
    }
    for ([_][]const u8{ "", "p >", "> p", "p,,a", "p,", "..a", "#1a", "p:nonsense", "[a=]", "p::before a", "a b!", ":not()", ":has()", "p:has(:has(a))" }) |bad| try testing.expectEqual(@as(?usize, null), try count(bad));
}

test "specificity" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The examples of Selectors 4 §17, as (ids, classes, types).
    const cases = .{
        .{ "*", 0, 0, 0 },          .{ "li", 0, 0, 1 },         .{ "ul ol+li", 0, 0, 3 },     .{ "h1 + *[rel=up]", 0, 1, 1 },
        .{ "ul ol li.red", 0, 1, 3 }, .{ "li.red.level", 0, 2, 1 }, .{ "#x34y", 1, 0, 0 },    .{ "#s12:not(foo)", 1, 0, 1 },
        .{ ".foo :is(.bar, #baz)", 1, 1, 0 }, .{ ":where(#a) b", 0, 0, 1 },
    };
    inline for (cases) |c| {
        const l = (try (Parser{ .arena = a }).list(try tk.tokenize(a, c[0]), false, 0)).?;
        try testing.expectEqual(@as(u32, (c[1] << 20) | (c[2] << 10) | c[3]), l[0].specificity);
    }
}
