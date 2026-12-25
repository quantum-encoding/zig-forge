//! Reads makefiles: lines, directives, conditionals, definitions and rules.
const std = @import("std");
const text = @import("text.zig");
const make = @import("make.zig");
const vars = @import("vars.zig");
const files = @import("files.zig");
const dirs = @import("dirs.zig");
const expand = @import("expand.zig");
const sysm = @import("sys.zig");
const functions = @import("functions.zig");
const Make = make.Make;
const Error = make.Error;
const Loc = make.Loc;
const List = text.List;
const Allocator = std.mem.Allocator;
const eql = text.eql;

const Level = struct {
    state: enum { active, waiting, over },
    seen_else: bool = false,
};

/// A rule whose recipe may go on with the next line.
const Pending = struct {
    /// Everything of the rule but its recipe is in here.
    arena: std.heap.ArenaAllocator,
    targets: []const []const u8,
    grouped: bool,
    double: bool,
    pattern: ?text.Pattern,
    deps: []const u8,
    loc: Loc,
    recipe: List = .empty,
    recipe_loc: ?Loc = null,
    prefix: u8,
};

pub const Reader = struct {
    m: *Make,
    text: []u8,
    pos: usize = 0,
    /// The line being read, and the number of the next.
    loc: Loc,
    next_line: usize,
    pending: ?Pending = null,
    levels: std.ArrayList(Level) = .empty,
    in_ignored_define: bool = false,
    /// The last rule had no targets, so its recipe is passed over.
    no_targets: bool = false,
    set_default: bool = true,

    fn deinit(r: *Reader) void {
        r.dropPending();
        r.levels.deinit(r.m.gpa);
    }
    fn dropPending(r: *Reader) void {
        if (r.pending) |*p| {
            p.recipe.deinit(r.m.gpa);
            p.arena.deinit();
        }
        r.pending = null;
    }

    /// A line with those that a backslash continues, without the last newline.
    fn line(r: *Reader) ?[]u8 {
        if (r.pos >= r.text.len) {
            r.loc.line = r.next_line;
            return null;
        }
        r.loc.line = r.next_line;
        const from = r.pos;
        var i = from;
        while (true) {
            const nl = std.mem.indexOfScalarPos(u8, r.text, i, '\n') orelse {
                r.pos = r.text.len;
                r.next_line += 1;
                return r.text[from..];
            };
            r.next_line += 1;
            var end = nl;
            if (end > from and r.text[end - 1] == '\r') {
                // The line end of other systems.
                end -= 1;
                r.text[end] = '\n';
                std.mem.copyForwards(u8, r.text[end + 1 ..], r.text[nl + 1 ..]);
                r.text = r.text[0 .. r.text.len - 1];
            }
            var b = end;
            while (b > from and r.text[b - 1] == '\\') b -= 1;
            i = end + 1;
            if ((end - b) % 2 == 0) {
                r.pos = i;
                return r.text[from..end];
            }
            if (i >= r.text.len) {
                // A backslash at the end of the file continues nothing.
                r.pos = r.text.len;
                return r.text[from .. end - 1];
            }
        }
    }

    fn ignoring(r: *const Reader) bool {
        for (r.levels.items) |l| if (l.state != .active) return true;
        return false;
    }

    fn run(r: *Reader) Error!void {
        const m = r.m;
        var tmp: std.heap.ArenaAllocator = .init(m.gpa);
        defer tmp.deinit();
        while (r.line()) |whole| {
            _ = tmp.reset(.{ .retain_with_limit = 1 << 16 });
            m.loc = r.loc;
            var raw = whole;
            if (std.mem.indexOfScalar(u8, raw, 0)) |z| {
                m.warn(r.loc, "warning: NUL character seen; rest of line ignored", .{});
                raw = raw[0..z];
            }
            if (raw.len == 0) continue;
            if (raw[0] == m.recipe_prefix) {
                if (r.no_targets) continue;
                if (r.pending) |*p| {
                    if (r.ignoring()) continue;
                    if (p.recipe_loc == null) p.recipe_loc = r.loc;
                    try p.recipe.appendSlice(m.gpa, raw[1..]);
                    try p.recipe.append(m.gpa, '\n');
                    continue;
                }
            }
            try r.statement(tmp.allocator(), raw);
        }
        if (r.levels.items.len > 0) return m.fatal(r.loc, "missing 'endif'", .{});
        try r.finishRule();
    }

    fn statement(r: *Reader, a: Allocator, raw: []const u8) Error!void {
        const m = r.m;
        var s = text.collapse(try a.dupe(u8, raw), m.posix);
        if (commentAt(&s)) |i| s = s[0..i];
        const p = text.trimLeft(s);
        if (p.len == 0) return;

        if (assignmentOf(p, false)) |x| {
            if (r.ignoring()) {
                if (x.kind == .define) r.in_ignored_define = true;
                return;
            }
            try r.finishRule();
            r.no_targets = false;
            return r.assignment(a, x);
        }
        var it: text.Words = .init(p);
        const word = it.next().?;
        const rest = it.rest();
        if (r.in_ignored_define) {
            if (eql(word, "endef")) r.in_ignored_define = false;
            return;
        }
        if (try r.conditional(word, rest)) return;
        if (r.ignoring()) return;

        if (eql(word, "export") or eql(word, "unexport")) {
            try r.finishRule();
            const on = word[0] == 'e';
            if (rest.len == 0) {
                m.export_all = on;
                return;
            }
            const names = try expand.alloc(m, rest);
            defer m.gpa.free(names);
            var ni: text.Words = .init(names);
            while (ni.next()) |n| {
                const v = try vars.lookup(m, n) orelse try vars.define(m, &m.global.set, n, "", .file, false, r.loc);
                v.exported = if (on) .yes else .no;
            }
            return;
        }
        if (eql(word, "vpath")) {
            try r.finishRule();
            const x = try expand.alloc(m, rest);
            defer m.gpa.free(x);
            var vi: text.Words = .init(x);
            const pattern = vi.next();
            return dirs.addVpath(m, pattern, vi.rest());
        }
        if (eql(word, "include") or eql(word, "-include") or eql(word, "sinclude")) {
            try r.finishRule();
            return r.include(rest, word[0] != 'i');
        }
        if ((eql(word, "load") or eql(word, "-load")) and rest.len > 0 and rest[0] != ':') {
            try r.finishRule();
            if (word[0] == '-') return;
            return m.fatal(r.loc, "the 'load' directive is not supported", .{});
        }
        if (raw[0] == m.recipe_prefix) return m.fatal(r.loc, "recipe commences before first target", .{});
        try r.rule(a, raw);
    }

    // ---- Assignments ----

    fn assignment(r: *Reader, a: Allocator, x: Modified) Error!void {
        const m = r.m;
        const origin: vars.Origin = if (x.override) .override else .file;
        if (x.kind == .undefine) {
            const n = try r.nameOf(x.text);
            defer m.gpa.free(n);
            return vars.undefine(m, &m.global.set, n, origin);
        }
        const at = r.loc;
        const v = if (x.kind == .define) try r.define(a, x.text, origin) else v: {
            const as = vars.parseAssignment(x.text).?;
            const n = try r.nameOf(as.name);
            defer m.gpa.free(n);
            break :v try vars.assign(m, &m.global.set, n, as.value, as.op, origin, .global, at);
        };
        if (x.exported != .unset) v.exported = x.exported;
        if (x.private) v.private = true;
    }

    fn nameOf(r: *Reader, s: []const u8) Error![]u8 {
        const m = r.m;
        const n = try expand.alloc(m, text.trim(s));
        errdefer m.gpa.free(n);
        const t = text.trim(n);
        if (t.len == 0) return m.fatal(m.loc, "empty variable name", .{});
        if (t.len == n.len) return n;
        const own = try m.gpa.dupe(u8, t);
        m.gpa.free(n);
        return own;
    }

    fn define(r: *Reader, a: Allocator, head: []const u8, origin: vars.Origin) Error!*vars.Var {
        const m = r.m;
        const at = r.loc;
        var name = head;
        var op: vars.Op = .recursive;
        if (vars.parseAssignment(head)) |as| {
            name = as.name;
            op = as.op;
            if (as.value.len > 0) m.warn(at, "extraneous text after 'define' directive", .{});
        }
        const n = try r.nameOf(name);
        defer m.gpa.free(n);
        var body: List = .empty;
        defer body.deinit(m.gpa);
        var depth: usize = 1;
        while (true) {
            const l = r.line() orelse return m.fatal(at, "missing 'endef', unterminated 'define'", .{});
            if (l.len > 0 and l[0] != m.recipe_prefix) {
                var c = text.collapse(try a.dupe(u8, l), m.posix);
                var it: text.Words = .init(c);
                const w = it.next() orelse "";
                if (eql(w, "define")) depth += 1 else if (std.mem.startsWith(u8, w, "endef") and (w.len == 5 or w[5] == '#')) {
                    if (commentAt(&c)) |i| c = c[0..i];
                    if (text.trim(c).len > 5) m.warn(r.loc, "extraneous text after 'endef' directive", .{});
                    depth -= 1;
                    if (depth == 0) break;
                }
            }
            try body.appendSlice(m.gpa, text.collapse(try a.dupe(u8, l), m.posix));
            try body.append(m.gpa, '\n');
        }
        const value = body.items[0..body.items.len -| 1];
        m.loc = r.loc;
        return vars.assign(m, &m.global.set, n, value, op, origin, .global, at);
    }

    // ---- Conditionals ----

    /// False when the line is none.
    fn conditional(r: *Reader, word: []const u8, rest: []const u8) Error!bool {
        const m = r.m;
        const list = &r.levels;
        const kinds = std.StaticStringMap(u3).initComptime(.{ .{ "ifdef", 0 }, .{ "ifndef", 1 }, .{ "ifeq", 2 }, .{ "ifneq", 3 }, .{ "else", 4 }, .{ "endif", 5 } });
        const kind = kinds.get(word) orelse return false;
        switch (kind) {
            5 => {
                if (rest.len > 0) m.warn(r.loc, "extraneous text after 'endif' directive", .{});
                if (list.pop() == null) return m.fatal(r.loc, "extraneous 'endif'", .{});
            },
            4 => {
                if (list.items.len == 0) return m.fatal(r.loc, "extraneous 'else'", .{});
                const top = &list.items[list.items.len - 1];
                if (top.seen_else) return m.fatal(r.loc, "only one 'else' per conditional", .{});
                var it: text.Words = .init(rest);
                const w = it.next() orelse {
                    top.seen_else = true;
                    top.state = if (top.state == .waiting) .active else .over;
                    return true;
                };
                const sub = kinds.get(w) orelse 6;
                if (sub > 3) {
                    m.warn(r.loc, "extraneous text after 'else' directive", .{});
                    top.seen_else = true;
                    top.state = if (top.state == .waiting) .active else .over;
                    return true;
                }
                if (top.state != .waiting) {
                    top.state = .over;
                    return true;
                }
                const hit = try r.condition(@intCast(sub), w, it.rest());
                list.items[list.items.len - 1].state = if (hit) .active else .waiting;
            },
            else => {
                if (r.ignoring()) {
                    try list.append(m.gpa, .{ .state = .over });
                    return true;
                }
                const hit = try r.condition(@intCast(kind), word, rest);
                try list.append(m.gpa, .{ .state = if (hit) .active else .waiting });
            },
        }
        return true;
    }

    fn condition(r: *Reader, kind: u2, word: []const u8, rest: []const u8) Error!bool {
        const m = r.m;
        if (kind < 2) {
            const x = try expand.alloc(m, rest);
            defer m.gpa.free(x);
            var it: text.Words = .init(x);
            const name = it.next() orelse return kind == 1;
            if (it.next() != null) return r.badCondition();
            const v = try vars.lookup(m, name);
            return (v != null and v.?.value.items.len > 0) == (kind == 0);
        }
        if (rest.len < 2) return r.badCondition();
        var one: []const u8 = undefined;
        var two: []const u8 = undefined;
        var after: []const u8 = undefined;
        if (rest[0] == '(') {
            var depth: usize = 0;
            const comma = for (rest[1..], 1..) |b, i| {
                if (b == '(') depth += 1 else if (b == ')') depth -|= 1 else if (b == ',' and depth == 0) break i;
            } else return r.badCondition();
            one = text.trimRight(rest[1..comma]);
            const end = expand.closer(rest, comma + 1, '(', ')') orelse return r.badCondition();
            two = text.trimLeft(rest[comma + 1 .. end]);
            after = rest[end + 1 ..];
        } else if (rest[0] == '"' or rest[0] == '\'') {
            const e = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return r.badCondition();
            one = rest[1..e];
            const s = text.trimLeft(rest[e + 1 ..]);
            if (s.len == 0 or (s[0] != '"' and s[0] != '\'')) return r.badCondition();
            const f = std.mem.indexOfScalarPos(u8, s, 1, s[0]) orelse return r.badCondition();
            two = s[1..f];
            after = s[f + 1 ..];
        } else return r.badCondition();
        if (text.trim(after).len > 0) m.warn(r.loc, "extraneous text after '{s}' directive", .{word});
        const x = try expand.alloc(m, one);
        defer m.gpa.free(x);
        const y = try expand.alloc(m, two);
        defer m.gpa.free(y);
        return eql(x, y) == (kind == 2);
    }
    fn badCondition(r: *Reader) Error {
        return r.m.fatal(r.loc, "invalid syntax in conditional", .{});
    }

    fn include(r: *Reader, rest: []const u8, optional: bool) Error!void {
        const m = r.m;
        const x = try expand.alloc(m, rest);
        defer m.gpa.free(x);
        var tmp: std.heap.ArenaAllocator = .init(m.gpa);
        defer tmp.deinit();
        const names = try parseNames(m, tmp.allocator(), x, true);
        const at = r.loc;
        for (names) |n| {
            try readMakefile(m, n.name, .{ .included = true, .optional = optional, .set_default = r.set_default, .loc = at });
            m.loc = at;
        }
    }

    // ---- Rules ----

    fn rule(r: *Reader, a: Allocator, raw: []const u8) Error!void {
        const m = r.m;
        try r.finishRule();
        r.no_targets = false;
        var recipe: ?[]const u8 = null;
        var head = try a.dupe(u8, raw);
        if (stopAt(&head, ";#")) |i| {
            if (head[i] == ';') recipe = try a.dupe(u8, head[i + 1 ..]);
            head = head[0..i];
        }
        const s = text.collapse(head, m.posix);

        // Targets are expanded word by word, for the colon may come out of a variable.
        var out: List = .empty;
        var pos: usize = 0;
        var tail: []const u8 = "";
        var any = false;
        const found = while (true) {
            while (pos < s.len and text.isSpace(s[pos])) pos += 1;
            if (pos == s.len) break false;
            any = true;
            const start = out.items.len;
            if (s[pos] == ':') {
                tail = "";
                break true;
            }
            const end = wordEnd(s, pos);
            const x = try expand.alloc(m, s[pos..end]);
            defer m.gpa.free(x);
            try out.appendSlice(a, x);
            pos = end;
            if (recipe == null) {
                var o = out.items;
                if (unquotedAt(&o, start, ';')) |i| {
                    // From here on it is the recipe, and what follows in the line too.
                    recipe = try std.mem.concat(a, u8, &.{ o[i + 1 ..], s[pos..] });
                    out.items.len = i;
                    pos = s.len;
                } else out.items.len = o.len;
            }
            var o = out.items;
            const colon = unquotedAt(&o, start, ':');
            out.items.len = o.len;
            if (colon) |i| {
                tail = try a.dupe(u8, out.items[i..]);
                out.items.len = i;
                break true;
            }
            try out.append(a, ' ');
        };
        if (!found) {
            if (!any and recipe != null) return m.fatal(r.loc, "missing rule before recipe", .{});
            if (text.trim(out.items).len == 0) return;
            if (m.recipe_prefix == '\t' and std.mem.startsWith(u8, raw, "        "))
                return m.fatal(r.loc, "missing separator (did you mean TAB instead of 8 spaces?)", .{});
            const t = text.trimLeft(raw);
            for ([_][]const u8{ "ifeq", "ifneq" }) |w| if (std.mem.startsWith(u8, t, w) and t.len > w.len and std.mem.indexOfScalar(u8, "('\"", t[w.len]) != null)
                return m.fatal(r.loc, "missing separator (ifeq/ifneq must be followed by whitespace)", .{});
            return m.fatal(r.loc, "missing separator", .{});
        }

        var names = text.trimRight(out.items);
        const grouped = names.len > 0 and names[names.len - 1] == '&' and (names.len < 2 or names[names.len - 2] != '\\');
        if (grouped) names = names[0 .. names.len - 1];
        const targets = try parseList(m, a, names, true, false);
        if (targets.len == 0) {
            r.no_targets = true;
            return;
        }
        // Behind the colon: what is expanded already, and what is not.
        var ready: []const u8 = if (tail.len > 0) tail[1..] else "";
        var rest: []const u8 = if (tail.len > 0) s[pos..] else s[pos + 1 ..];
        var double = false;
        if (ready.len > 0 and ready[0] == ':') {
            double = true;
            ready = ready[1..];
        } else if (ready.len == 0 and rest.len > 0 and rest[0] == ':' and !std.mem.startsWith(u8, rest, ":=")) {
            double = true;
            rest = rest[1..];
        }
        const joined = try std.mem.concat(a, u8, &.{ ready, rest });
        if (assignmentOf(text.trimLeft(joined), true)) |x| {
            var full = x;
            if (recipe) |c| {
                // The semicolon was part of the value.
                var more = text.collapse(try a.dupe(u8, c), m.posix);
                if (commentAt(&more)) |i| more = more[0..i];
                full.text = try std.mem.concat(a, u8, &.{ x.text, ";", more });
            }
            return r.targetVariable(targets, full);
        }

        for (targets) |t| {
            if (eql(t.name, ".POSIX")) try @import("rules.zig").posix(m);
            const p: text.Pattern = try .parse(a, t.name);
            if (r.set_default and !p.wild) try @import("rules.zig").defaultGoal(m, p.prefix);
        }
        var pending: Pending = .{
            .arena = .init(m.gpa),
            .targets = &.{},
            .grouped = grouped,
            .double = double,
            .pattern = null,
            .deps = "",
            .loc = r.loc,
            .prefix = m.recipe_prefix,
        };
        errdefer pending.arena.deinit();
        const pa = pending.arena.allocator();
        const own = try pa.alloc([]const u8, targets.len);
        for (targets, own) |t, *o| o.* = try pa.dupe(u8, t.name);
        pending.targets = own;

        var restm = try a.dupe(u8, rest);
        unquoteEquals(&restm);
        const more = try expand.alloc(m, restm);
        defer m.gpa.free(more);
        var deps = try std.mem.concat(a, u8, &.{ ready, more });
        if (recipe == null) if (unquotedAt(&deps, 0, ';')) |i| {
            recipe = deps[i + 1 ..];
            deps = deps[0..i];
        };
        if (patternColon(deps)) |i| {
            const p = try parseNames(m, a, deps[0..i], false);
            if (p.len == 0) return m.fatal(r.loc, "missing target pattern", .{});
            if (p.len > 1) return m.fatal(r.loc, "multiple target patterns", .{});
            const pattern: text.Pattern = try .parse(pa, try pa.dupe(u8, files.plain(p[0].name)));
            if (!pattern.wild) return m.fatal(r.loc, "target pattern contains no '%'", .{});
            pending.pattern = pattern;
            deps = deps[i + 1 ..];
        }
        if (m.second_expansion and std.mem.indexOfScalar(u8, deps, '$') != null) {
            // Quoted once, not once for every expansion.
            var from: usize = 0;
            while (text.unquoteUntil(&deps, from, ":")) |i| from = i + 1;
        }
        pending.deps = try pa.dupe(u8, text.trim(deps));
        if (recipe) |c| {
            pending.recipe_loc = r.loc;
            try pending.recipe.appendSlice(m.gpa, c);
            try pending.recipe.append(m.gpa, '\n');
        }
        r.pending = pending;
    }

    fn targetVariable(r: *Reader, targets: []const Name, x: Modified) Error!void {
        const m = r.m;
        const as = vars.parseAssignment(x.text).?;
        const origin: vars.Origin = if (x.override) .override else .file;
        for (targets) |t| {
            const p: text.Pattern = try .parse(m.arena(), t.name);
            if (p.wild) {
                const name = try r.nameOf(as.name);
                defer m.gpa.free(name);
                const a = m.arena();
                var value = as.value;
                var made: ?*vars.Var = null;
                var scratch: vars.Scope = .{};
                if (as.op == .simple or as.op == .posix_simple or as.op == .shell) {
                    vars.push(m, &scratch);
                    made = try vars.assign(m, &scratch.set, name, as.value, as.op, .file, .target, r.loc);
                    value = made.?.value.items;
                }
                defer if (made != null) vars.pop(m, &scratch);
                try m.pattern_vars.append(m.gpa, .{
                    .pattern = .{ .prefix = try a.dupe(u8, p.prefix), .suffix = try a.dupe(u8, p.suffix), .wild = true },
                    .name = try a.dupe(u8, name),
                    .value = try a.dupe(u8, value),
                    .op = as.op,
                    .origin = origin,
                    .loc = r.loc,
                    .exported = x.exported,
                    .private = x.private,
                });
                continue;
            }
            const f = try files.enter(m, t.name);
            const s = try files.scopeOf(m, f);
            // A `$(eval)` in `$(foreach)` or `$(call)` still sees the variables of these.
            const old = m.scope;
            const next = s.next;
            const inner = for_scope: {
                var o: ?*vars.Scope = old;
                while (o) |q| : (o = q.next) if (q == s) break :for_scope true;
                break :for_scope false;
            };
            if (!inner) s.next = old;
            m.scope = s;
            defer {
                m.scope = old;
                s.next = next;
            }
            const name = try r.nameOf(as.name);
            defer m.gpa.free(name);
            const v = try vars.assign(m, &s.set, name, as.value, as.op, origin, .target, r.loc);
            if (x.exported != .unset) v.exported = x.exported;
            if (x.private) v.private = true;
            try fromCommandLine(m, v);
        }
    }

    fn finishRule(r: *Reader) Error!void {
        if (r.pending == null) return;
        defer r.dropPending();
        const loc = r.m.loc;
        defer r.m.loc = loc;
        try @import("rules.zig").record(r.m, &.{
            .targets = r.pending.?.targets,
            .grouped = r.pending.?.grouped,
            .double = r.pending.?.double,
            .pattern = r.pending.?.pattern,
            .deps = r.pending.?.deps,
            .recipe = if (r.pending.?.recipe_loc != null) r.pending.?.recipe.items else null,
            .recipe_loc = r.pending.?.recipe_loc orelse .{},
            .loc = r.pending.?.loc,
            .prefix = r.pending.?.prefix,
        });
    }
};

/// A target's variable gives way to one of the command line.
pub fn fromCommandLine(m: *Make, v: *vars.Var) Error!void {
    if (v.origin == .override) return;
    const g = m.global.set.get(v.name) orelse return;
    if (g == v or (g.origin != .command and g.origin != .env_override and !(g.origin == .env and m.opt.env_overrides))) return;
    try vars.setValue(m, v, g.value.items);
    v.origin = g.origin;
    v.recursive = g.recursive;
    v.append = false;
}

const Modified = struct {
    kind: enum { assign, define, undefine } = .assign,
    /// The assignment without its modifiers.
    text: []const u8,
    override: bool = false,
    private: bool = false,
    exported: vars.Export = .unset,
};

/// An assignment with its modifiers; null when the line is none.
fn assignmentOf(line: []const u8, target: bool) ?Modified {
    var x: Modified = .{ .text = line };
    while (true) {
        if (vars.parseAssignment(x.text) != null) return x;
        var it: text.Words = .init(x.text);
        const w = it.next() orelse return null;
        if (eql(w, "export")) x.exported = .yes else if (eql(w, "unexport")) x.exported = .no else if (eql(w, "override")) x.override = true else if (eql(w, "private")) x.private = true else if (!target and (eql(w, "define") or eql(w, "undefine"))) {
            x.kind = if (w[0] == 'd') .define else .undefine;
            x.text = it.rest();
            return x;
        } else return null;
        x.text = it.rest();
        if (x.text.len == 0) return null;
    }
}

/// The index of the first unquoted byte of `set` outside of references. Takes away the
/// backslashes that quote others.
fn stopAt(s: *[]u8, set: []const u8) ?usize {
    var i: usize = 0;
    while (i < s.len) {
        const b = s.*[i];
        if (b == '$') {
            i = skipReference(s.*, i);
            continue;
        }
        if (std.mem.indexOfScalar(u8, set, b) == null) {
            i += 1;
            continue;
        }
        var k = i;
        while (k > 0 and s.*[k - 1] == '\\') k -= 1;
        const n = i - k;
        if (n == 0) return i;
        const drop = n / 2 + n % 2;
        std.mem.copyForwards(u8, s.*[k..], s.*[k + drop ..]);
        s.* = s.*[0 .. s.len - drop];
        i -= drop;
        if (n % 2 == 0) return i;
        i += 1;
    }
    return null;
}
fn commentAt(s: *[]u8) ?usize {
    if (std.mem.indexOfScalar(u8, s.*, '#') == null) return null;
    return stopAt(s, "#");
}
fn unquotedAt(s: *[]u8, from: usize, b: u8) ?usize {
    return text.unquoteUntil(s, from, &.{b});
}
/// `\=` in prerequisites is a plain `=`.
fn unquoteEquals(s: *[]u8) void {
    var from: usize = 0;
    while (text.unquoteUntil(s, from, "=")) |i| from = i + 1;
}
/// `s[i]` is a dollar sign. The index behind the reference.
fn skipReference(s: []const u8, i: usize) usize {
    if (i + 1 >= s.len) return s.len;
    const close: u8 = switch (s[i + 1]) {
        '(' => ')',
        '{' => '}',
        else => return i + 2,
    };
    return (expand.closer(s, i + 2, s[i + 1], close) orelse return s.len) + 1;
}
pub fn wordEnd(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) {
        switch (s[i]) {
            '$' => i = skipReference(s, i),
            '\\' => i = if (i + 1 < s.len and (s[i + 1] == ':' or s[i + 1] == '\\' or text.isSpace(s[i + 1]))) i + 2 else i + 1,
            ':' => return i,
            else => {
                if (text.isSpace(s[i])) return i;
                i += 1;
            },
        }
    }
    return s.len;
}
fn patternColon(s: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, from, ':')) |i| : (from = i + 1) {
        var b = i;
        while (b > 0 and s[b - 1] == '\\') b -= 1;
        if ((i - b) % 2 == 0) return i;
    }
    return null;
}

pub const Name = struct {
    name: []const u8,
    /// Behind a `|`.
    order_only: bool = false,
};

/// The file names in `s`: blanks and colons may be quoted, wildcards are expanded, and
/// `lib(a b)` is two members.
pub fn parseNames(m: *Make, a: Allocator, s: []const u8, wild: bool) Error![]const Name {
    return parseList(m, a, s, wild, true);
}
/// `colons`: colons may still be quoted.
fn parseList(m: *Make, a: Allocator, s: []const u8, wild: bool, colons: bool) Error![]const Name {
    var out: std.ArrayList(Name) = .empty;
    var i: usize = 0;
    var order_only = false;
    while (true) {
        while (i < s.len and text.isSpace(s[i])) i += 1;
        if (i == s.len) break;
        if (s[i] == '|') {
            order_only = true;
            i += 1;
            continue;
        }
        var w: List = .empty;
        while (i < s.len and !text.isSpace(s[i]) and s[i] != '|') : (i += 1) {
            if (s[i] == '\\') {
                var n: usize = 1;
                while (i + n < s.len and s[i + n] == '\\') n += 1;
                const next = if (i + n < s.len) s[i + n] else 0;
                if (text.isSpace(next) or (colons and next == ':') or next == '|') {
                    try w.appendNTimes(a, '\\', n / 2);
                    i += n - 1;
                    if (n % 2 == 1) {
                        i += 1;
                        try w.append(a, next);
                    }
                    continue;
                }
                try w.appendNTimes(a, '\\', n);
                i += n - 1;
                continue;
            }
            try w.append(a, s[i]);
        }
        if (w.items.len == 0) continue;
        // Members of an archive: up to the word that ends with the parenthesis.
        const paren = std.mem.indexOfScalar(u8, w.items, '(');
        if (paren != null and paren.? > 0 and w.items[w.items.len - 1] != ')') {
            if (memberEnd(s, i)) |end| {
                const lib = w.items[0..paren.?];
                const inside = try std.mem.concat(a, u8, &.{ w.items[paren.? + 1 ..], s[i..end] });
                var it: text.Words = .init(inside);
                while (it.next()) |x| try addName(m, a, &out, try std.mem.concat(a, u8, &.{ lib, "(", x, ")" }), order_only, wild);
                i = end + 1;
                continue;
            }
        }
        try addName(m, a, &out, w.items, order_only, wild);
    }
    return out.items;
}
/// The `)` at the end of a word, before any other parenthesis opens.
fn memberEnd(s: []const u8, from: usize) ?usize {
    var i = from;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '(', '|' => return null,
        ')' => return if (i + 1 == s.len or text.isSpace(s[i + 1])) i else null,
        else => {},
    };
    return null;
}
fn addName(m: *Make, a: Allocator, out: *std.ArrayList(Name), name: []const u8, order_only: bool, wild: bool) Error!void {
    if (!wild) return out.append(a, .{ .name = name, .order_only = order_only });
    if (@import("archive.zig").split(name)) |x| if (std.mem.indexOfAny(u8, x.member, "*?[") != null) {
        var found: std.ArrayList([]const u8) = .empty;
        try @import("archive.zig").globMembers(m, a, x.archive, x.member, &found);
        if (found.items.len == 0) try found.append(a, name);
        for (found.items) |n| try out.append(a, .{ .name = n, .order_only = order_only });
        return;
    };
    if (name[0] != '~' and std.mem.indexOfAny(u8, name, "*?[") == null)
        return out.append(a, .{ .name = name, .order_only = order_only });
    var found: std.ArrayList([]const u8) = .empty;
    try dirs.glob(m, a, name, &found, false);
    for (found.items) |n| try out.append(a, .{ .name = n, .order_only = order_only });
}

pub const How = struct {
    included: bool = false,
    optional: bool = false,
    set_default: bool = true,
    /// One of the names make looks for by itself.
    default: bool = false,
    loc: Loc = .{},
};

/// Reads a makefile, or notes that it is to be made first.
pub fn readMakefile(m: *Make, name: []const u8, how: How) Error!void {
    if (m.debugOn(.verbose)) {
        if (how.included) m.trace(.verbose, 0, "Reading makefile '{s}' (search path){s}...", .{ name, if (how.optional) " (don't care)" else "" }) else m.trace(.verbose, 0, "Reading makefile '{s}'...", .{name});
    }
    try m.guard.check();
    var tmp: std.heap.ArenaAllocator = .init(m.gpa);
    defer tmp.deinit();
    const a = tmp.allocator();
    var path = name;
    var fd = openFile(m, path);
    if (how.included and name[0] != '/') if (fd) |_| {} else |e| if (e == error.NoEnt or e == error.NotDir or e == error.IsDir) {
        for (m.include_dirs.items) |d| {
            const p = try std.mem.concat(a, u8, &.{ d, "/", name });
            if (openFile(m, p)) |x| {
                fd = x;
                path = p;
                break;
            } else |_| {}
        }
    };
    const f = try files.enter(m, path);
    // A file read twice is remade once.
    const goal: *files.Goal = for (m.makefiles.items) |*g| {
        if (g.file == f) break g;
    } else g: {
        try m.makefiles.append(m.gpa, .{ .file = f, .optional = how.optional, .loc = how.loc });
        break :g &m.makefiles.items[m.makefiles.items.len - 1];
    };
    if (!how.optional) goal.optional = false;
    const file = fd catch |e| {
        goal.failure = e;
        if (!how.included) {
            m.warn(.{}, "{s}: {s}", .{ name, sysm.message(e) });
            goal.failure = null;
        }
        if (e != error.NoEnt) {
            // One that cannot be read is made anew.
            f.mtime = files.Time.missing;
            f.mtime_before = files.Time.missing;
        }
        switch (e) {
            error.MFile, error.NoMem => return m.fatal(how.loc, "{s}: {s}", .{ name, sysm.message(e) }),
            else => {},
        }
        return;
    };
    goal.failure = null;
    var body: List = .empty;
    defer body.deinit(m.gpa);
    {
        defer m.sys.close(file);
        if (m.sys.fstat(file)) |st| {
            if (st.kind == .file and st.size < 1 << 40) try body.ensureTotalCapacity(m.gpa, @intCast(st.size + 1));
        } else |_| {}
        try functions.readAll(m, &body, file, path);
    }
    goal.before = try dirs.mtimeOf(m, f.name);
    if (m.global.set.get("MAKEFILE_LIST")) |v| {
        const x = try std.mem.concat(a, u8, &.{ v.value.items, if (v.value.items.len > 0) " " else "", path });
        try vars.setValue(m, v, x);
        v.recursive = false;
    }
    try evalBuffer(m, body.items, .{ .file = try m.arena().dupe(u8, name), .line = 1 }, how.set_default);
}

fn openFile(m: *Make, path: []const u8) sysm.Error!sysm.Fd {
    const p = m.path(path) catch return error.NoMem;
    defer m.gpa.free(p);
    const fd = try m.sys.open(p, .{}, 0);
    if (m.sys.fstat(fd)) |st| {
        if (st.kind == .dir) {
            m.sys.close(fd);
            return error.IsDir;
        }
    } else |_| {}
    return fd;
}

fn evalBuffer(m: *Make, body: []u8, loc: Loc, set_default: bool) Error!void {
    try m.guard.check();
    var s = body;
    if (std.mem.startsWith(u8, s, "\xEF\xBB\xBF")) s = s[3..];
    var r: Reader = .{ .m = m, .text = s, .loc = loc, .next_line = loc.line, .set_default = set_default };
    defer r.deinit();
    const outer = m.reader;
    const at = m.loc;
    m.reader = &r;
    defer {
        m.reader = outer;
        m.loc = at;
    }
    const var_loc = m.var_loc;
    m.var_loc = .{};
    defer m.var_loc = var_loc;
    try r.run();
}

/// `$(eval)` and --eval.
pub fn evalText(m: *Make, s: []const u8, loc: Loc) Error!void {
    const own = try m.gpa.dupe(u8, s);
    defer m.gpa.free(own);
    const set = if (m.reader) |r| r.set_default else true;
    try evalBuffer(m, own, loc, set);
}

test assignmentOf {
    const t = std.testing;
    try t.expectEqual(null, assignmentOf("export foo", false));
    const x = assignmentOf("override export foo := bar", false).?;
    try t.expect(x.override);
    try t.expectEqual(vars.Export.yes, x.exported);
    try t.expectEqualStrings("foo := bar", x.text);
    try t.expectEqualStrings("export = x", assignmentOf("export = x", false).?.text);
}
