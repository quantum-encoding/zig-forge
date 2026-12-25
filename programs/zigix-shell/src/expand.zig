//! Word expansion (POSIX.1-2024 2.6): tilde, parameters, command substitution, arithmetic,
//! then field splitting, pathname expansion and quote removal.
//!
//! A word becomes segments that remember what may still happen to their text; fields are cut
//! from those.
const std = @import("std");
const ast = @import("ast.zig");
const pattern = @import("pattern.zig");
const arith = @import("arith.zig");
const Shell = @import("shell.zig").Shell;
const Error = @import("shell.zig").Error;
const Allocator = std.mem.Allocator;

const Seg = struct {
    text: []const u8,
    kind: enum {
        /// Unquoted text of the source: globbed, not split.
        lit,
        /// Unquoted result of an expansion: split and globbed.
        split,
        quoted,
        /// A field ends here: between the parameters of $@.
        brk,
    },
};

const Exp = struct {
    sh: *Shell,
    a: Allocator,
    segs: std.ArrayList(Seg) = .empty,
    /// Whether fields come of this; else $@ is joined.
    fields: bool,

    fn add(x: *Exp, kind: @FieldType(Seg, "kind"), text: []const u8) Error!void {
        try x.segs.append(x.a, .{ .kind = kind, .text = text });
    }

    fn parts(x: *Exp, w: ast.Word, within: bool) Error!void {
        try x.sh.guard.check();
        for (w, 1..) |p, i| switch (p) {
            .lit => |s| try x.add(if (within) .split else .lit, s),
            .quoted => |s| try x.add(.quoted, s),
            .tilde => |user| if (x.sh.home(x.a, user)) |h|
                // ~/x does not double the slash.
                try x.add(.quoted, if (std.mem.endsWith(u8, h, "/") and i < w.len and w[i] == .lit and std.mem.startsWith(u8, w[i].lit, "/")) h[0 .. h.len - 1] else h)
            else {
                try x.add(.lit, "~");
                try x.add(.lit, user);
            },
            .param => |q| try x.param(q),
            .cmdsub => |c| try x.add(if (c.quoted) .quoted else .split, try x.sh.commandOutput(x.a, c)),
            .arith => |e| {
                const text = try single(x.sh, x.a, e.word);
                try x.add(if (e.quoted) .quoted else .split, try std.fmt.allocPrint(x.a, "{d}", .{try evaluate(x.sh, text)}));
            },
        };
    }

    fn param(x: *Exp, p: *const ast.Param) Error!void {
        const sh = x.sh;
        if (p.op == .bad) return sh.fatal("bad substitution", .{});
        if (p.name[0] == '@' or p.name[0] == '*') return x.list(p);
        // A copy: the command may change the variable before it is done with the text.
        const value = if (try sh.param(x.a, p.name)) |v| try x.a.dupe(u8, v) else null;
        const missing = value == null or (p.colon and value.?.len == 0);
        switch (p.op) {
            .minus => if (missing) return x.embedded(p),
            .plus => return if (missing) x.putValue(p, "") else x.embedded(p),
            .assign => if (missing) {
                if (!ast.isName(p.name)) return sh.fatal("{s}: cannot be assigned to", .{p.name});
                const v = try single(sh, x.a, p.word);
                try sh.assign(p.name, v);
                return x.putValue(p, v);
            },
            .question => if (missing) return x.complain(p),
            else => {},
        }
        const v = value orelse blk: {
            if (sh.opts.nounset and p.op != .assign) return sh.fatal("{s}: parameter not set", .{p.name});
            break :blk "";
        };
        switch (p.op) {
            .length => try x.putValue(p, try std.fmt.allocPrint(x.a, "{d}", .{length(v, sh.utf8)})),
            .prefix_min, .prefix_max, .suffix_min, .suffix_max => try x.putValue(p, try x.trim(p, try x.trimmer(p), v)),
            else => try x.putValue(p, v),
        }
    }

    fn putValue(x: *Exp, p: *const ast.Param, v: []const u8) Error!void {
        try x.add(if (p.quoted) .quoted else .split, v);
    }

    fn embedded(x: *Exp, p: *const ast.Param) Error!void {
        if (p.quoted and p.word.len == 0) return x.add(.quoted, "");
        try x.parts(p.word, true);
    }

    fn complain(x: *Exp, p: *const ast.Param) Error {
        const m = try single(x.sh, x.a, p.word);
        if (m.len > 0) return x.sh.fatal("{s}: {s}", .{ p.name, m });
        return x.sh.fatal("{s}: parameter {s}not set", .{ p.name, if (p.colon) "null or " else "" });
    }

    fn trimmer(x: *Exp, p: *const ast.Param) Error!pattern.Pattern {
        return pattern.Pattern.compile(x.a, try patternOf(x.sh, x.a, p.word), x.sh.utf8);
    }

    fn trim(x: *Exp, p: *const ast.Param, pat: pattern.Pattern, v: []const u8) Error![]const u8 {
        const back = p.op == .suffix_min or p.op == .suffix_max;
        const m = x.sh.stk.mark();
        const n = try pat.trim(x.a, v, back, p.op == .prefix_max or p.op == .suffix_max);
        x.sh.stk.release(m);
        const k = n orelse return v;
        return if (back) v[0 .. v.len - k] else v[k..];
    }

    /// $@ and $*.
    fn list(x: *Exp, p: *const ast.Param) Error!void {
        const sh = x.sh;
        const args = try x.a.dupe([]const u8, sh.args);
        for (args) |*s| s.* = try x.a.dupe(u8, s.*);
        const empty = args.len == 0 or (args.len == 1 and args[0].len == 0);
        const missing = args.len == 0 or (p.colon and empty);
        switch (p.op) {
            .length => return x.putValue(p, try std.fmt.allocPrint(x.a, "{d}", .{args.len})),
            .minus => if (missing) return x.embedded(p),
            .plus => return if (missing) x.putValue(p, "") else x.embedded(p),
            .question => if (missing) return x.complain(p),
            .assign => if (missing) return sh.fatal("{s}: cannot be assigned to", .{p.name}),
            else => {},
        }
        const pat: ?pattern.Pattern = switch (p.op) {
            .prefix_min, .prefix_max, .suffix_min, .suffix_max => try x.trimmer(p),
            else => null,
        };
        const star = p.name[0] == '*';
        if (star and (p.quoted or !x.fields)) {
            const ifs = sh.ifs();
            const sep = if (ifs.len == 0) "" else ifs[0..pattern.decode(ifs, sh.utf8).len];
            for (args, 0..) |arg, i| {
                if (i > 0) try x.add(.quoted, sep);
                try x.putValue(p, if (pat) |t| try x.trim(p, t, arg) else arg);
            }
            if (args.len == 0) try x.putValue(p, "");
            return;
        }
        for (args, 0..) |arg, i| {
            if (i > 0) try if (x.fields) x.add(.brk, "") else x.add(.quoted, " ");
            try x.putValue(p, if (pat) |t| try x.trim(p, t, arg) else arg);
        }
    }
};

fn length(s: []const u8, utf8: bool) usize {
    if (!utf8) return s.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i += pattern.decode(s[i..], true).len;
    return n;
}

pub fn evaluate(sh: *Shell, text: []const u8) Error!i64 {
    const E = struct {
        fn get(ctx: *anyopaque, name: []const u8) arith.Error!?[]const u8 {
            const s: *Shell = @ptrCast(@alignCast(ctx));
            const v = s.param(s.stk.allocator(), name) catch return error.Fatal;
            if (v == null and s.opts.nounset) {
                s.fatal("{s}: parameter not set", .{name}) catch {};
                return error.Fatal;
            }
            // Evaluating the text may assign to the variable it came from.
            return if (v) |t| try s.stk.allocator().dupe(u8, t) else null;
        }
        fn set(ctx: *anyopaque, name: []const u8, v: i64) arith.Error!void {
            const s: *Shell = @ptrCast(@alignCast(ctx));
            var buf: [24]u8 = undefined;
            const digits = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return error.Fatal;
            s.assign(name, digits) catch return error.Fatal;
        }
    };
    var e: arith.Eval = .{ .s = text, .env = .{ .ctx = sh, .get = E.get, .set = E.set }, .guard = sh.guard };
    return e.run() catch |err| switch (err) {
        error.Arith => return sh.fatal("{s}: \"{s}\"", .{ e.err, text[0..@min(text.len, 100)] }),
        else => |o| return o,
    };
}

/// The word as one string: assignments, case words, redirection targets.
pub fn single(sh: *Shell, a: Allocator, w: ast.Word) Error![]const u8 {
    if (w.len == 0) return "";
    if (w.len == 1) switch (w[0]) {
        .lit, .quoted => |s| return s,
        else => {},
    };
    var x: Exp = .{ .sh = sh, .a = a, .fields = false };
    try x.parts(w, false);
    if (x.segs.items.len == 1) return x.segs.items[0].text;
    var n: usize = 0;
    for (x.segs.items) |s| n += s.text.len;
    const out = try a.alloc(u8, n);
    n = 0;
    for (x.segs.items) |s| {
        @memcpy(out[n..][0..s.text.len], s.text);
        n += s.text.len;
    }
    return out;
}

/// The word as a pattern: what was quoted matches itself.
pub fn patternOf(sh: *Shell, a: Allocator, w: ast.Word) Error![]const u8 {
    var x: Exp = .{ .sh = sh, .a = a, .fields = false };
    try x.parts(w, false);
    var out: std.ArrayList(u8) = .empty;
    for (x.segs.items) |s| try appendPattern(a, &out, s.text, s.kind == .quoted);
    return out.items;
}

fn appendPattern(a: Allocator, out: *std.ArrayList(u8), text: []const u8, quoted: bool) Error!void {
    if (!quoted) return out.appendSlice(a, text);
    // A backslash an expansion ended in must not swallow the quoting that follows.
    var slashes: usize = 0;
    while (slashes < out.items.len and out.items[out.items.len - 1 - slashes] == '\\') slashes += 1;
    if (text.len > 0 and slashes % 2 == 1) try out.append(a, '\\');
    try pattern.quote(a, out, text);
}

const Piece = struct { text: []const u8, quoted: bool };

const Splitter = struct {
    sh: *Shell,
    a: Allocator,
    out: *std.ArrayList([]const u8),
    ifs: []const u8,
    pieces: std.ArrayList(Piece) = .empty,
    present: bool = false,
    /// The last field was ended by white space, so a separator that follows is its too.
    after_space: bool = false,

    fn end(s: *Splitter) Error!void {
        defer {
            s.pieces.clearRetainingCapacity();
            s.present = false;
        }
        var magic = false;
        var n: usize = 0;
        for (s.pieces.items) |p| {
            n += p.text.len;
            if (!p.quoted and std.mem.indexOfAny(u8, p.text, "*?[") != null) magic = true;
        }
        if (magic and !s.sh.opts.noglob) {
            var pat: std.ArrayList(u8) = .empty;
            for (s.pieces.items) |p| try appendPattern(s.a, &pat, p.text, p.quoted);
            if (pattern.hasMagic(pat.items) and try glob(s.sh, s.a, pat.items, s.out)) return;
        }
        if (s.pieces.items.len == 1) return s.out.append(s.a, s.pieces.items[0].text);
        const text = try s.a.alloc(u8, n);
        n = 0;
        for (s.pieces.items) |p| {
            @memcpy(text[n..][0..p.text.len], p.text);
            n += p.text.len;
        }
        try s.out.append(s.a, text);
    }

    fn put(s: *Splitter, text: []const u8, quoted: bool) Error!void {
        try s.pieces.append(s.a, .{ .text = text, .quoted = quoted });
        s.present = true;
        s.after_space = false;
    }

    fn split(s: *Splitter, text: []const u8) Error!void {
        var from: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const n = pattern.decode(text[i..], s.sh.utf8).len;
            const c = text[i..][0..n];
            if (std.mem.indexOf(u8, s.ifs, c) == null) {
                i += n;
                continue;
            }
            if (i > from) try s.put(text[from..i], false);
            i += n;
            from = i;
            if (n == 1 and (c[0] == ' ' or c[0] == '\t' or c[0] == '\n')) {
                if (s.present) {
                    try s.end();
                    s.after_space = true;
                }
            } else {
                if (!s.after_space) try s.end();
                s.after_space = false;
            }
        }
        if (text.len > from) try s.put(text[from..], false);
    }
};

/// The word as the fields it makes, added to `out`.
pub fn fields(sh: *Shell, a: Allocator, w: ast.Word, out: *std.ArrayList([]const u8)) Error!void {
    if (w.len == 1) switch (w[0]) {
        .quoted => |s| return out.append(a, s),
        .lit => |s| if (std.mem.indexOfAny(u8, s, "*?[") == null) return out.append(a, s),
        else => {},
    };
    var x: Exp = .{ .sh = sh, .a = a, .fields = true };
    try x.parts(w, false);
    var s: Splitter = .{ .sh = sh, .a = a, .out = out, .ifs = sh.ifs() };
    for (x.segs.items) |g| switch (g.kind) {
        .quoted => try s.put(g.text, true),
        .lit => if (g.text.len > 0) try s.put(g.text, false),
        .split => try s.split(g.text),
        .brk => {
            if (s.present) try s.end();
            s.after_space = false;
        },
    };
    if (s.present) try s.end();
}

// ---- Pathnames ----

const Glob = struct {
    sh: *Shell,
    a: Allocator,
    out: *std.ArrayList([]const u8),

    fn walk(g: *Glob, prefix: []const u8, pat: []const u8) Error!void {
        try g.sh.guard.check();
        var end: usize = 0;
        while (end < pat.len and pat[end] != '/') end += 1;
        var rest = end;
        while (rest < pat.len and pat[rest] == '/') rest += 1;
        const comp = pat[0..end];
        const last = rest == pat.len;
        if (!pattern.hasMagic(comp)) {
            const name = try pattern.unquote(g.a, comp);
            const path = try std.mem.concatWithSentinel(g.a, u8, &.{ prefix, name, pat[end..rest] }, 0);
            if (!last) return g.walk(path, pat[rest..]);
            _ = g.sh.sys.stat(path, false) catch return;
            return g.out.append(g.a, path);
        }
        const p = try pattern.Pattern.compile(g.a, comp, g.sh.utf8);
        const L = struct {
            g: *Glob,
            p: pattern.Pattern,
            dots: bool,
            names: std.ArrayList([]const u8) = .empty,
            oom: bool = false,
            fn each(ctx: *anyopaque, name: []const u8) bool {
                const l: *@This() = @ptrCast(@alignCast(ctx));
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return true;
                if (name.len == 0 or (name[0] == '.' and !l.dots)) return true;
                if (!l.p.matches(name)) return true;
                const n = l.g.a.dupe(u8, name) catch {
                    l.oom = true;
                    return false;
                };
                l.names.append(l.g.a, n) catch {
                    l.oom = true;
                    return false;
                };
                return true;
            }
        };
        var l: L = .{ .g = g, .p = p, .dots = std.mem.startsWith(u8, comp, ".") or std.mem.startsWith(u8, comp, "\\.") };
        const dir = try g.a.dupeSentinel(u8, if (prefix.len == 0) "." else prefix, 0);
        g.sh.sys.listDir(dir, &l, L.each) catch return;
        if (l.oom) return error.OutOfMemory;
        for (l.names.items) |name| {
            const path = try std.mem.concatWithSentinel(g.a, u8, &.{ prefix, name, pat[end..rest] }, 0);
            if (!last) {
                try g.walk(path, pat[rest..]);
            } else if (rest > end) {
                // `*/` names directories only; with the slash nothing else is found.
                _ = g.sh.sys.stat(path, true) catch continue;
                try g.out.append(g.a, path);
            } else try g.out.append(g.a, path);
        }
    }
};

fn glob(sh: *Shell, a: Allocator, pat: []const u8, out: *std.ArrayList([]const u8)) Error!bool {
    const from = out.items.len;
    var g: Glob = .{ .sh = sh, .a = a, .out = out };
    var root: usize = 0;
    while (root < pat.len and pat[root] == '/') root += 1;
    try g.walk(pat[0..root], pat[root..]);
    if (out.items.len == from) return false;
    std.mem.sort([]const u8, out.items[from..], {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return true;
}
