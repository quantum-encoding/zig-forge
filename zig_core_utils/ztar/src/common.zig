//! What the operations of ztar share: options, messages, and the handling of names.

const std = @import("std");
const core = @import("core");
const format = @import("format.zig");
const sys = core.sys;
const regex = core.regex;

pub const Operation = enum { create, list, extract, append, update, concatenate, compare, delete };

/// What to do about a file that is in the way when extracting.
pub const Old = enum { replace, keep, skip, overwrite, newer, unlink_first };

pub const Compression = enum { none, gzip, bzip2, xz, lzma, zstd, other };

/// A file name operand and the directory it is relative to.
pub const Name = struct {
    text: []const u8,
    /// Index into `dirs`.
    dir: usize,
    seen: bool = false,
    /// Members of a directory with this name are matched too.
    pattern: bool = false,
};

pub const Pattern = struct { text: []const u8, wild: bool, anchored: bool, slash: bool, fold: bool };

pub var op: ?Operation = null;
pub var archive: ?[]const u8 = null;
pub var compression: Compression = .none;
pub var program: []const u8 = "";
pub var verbose: u8 = 0;
pub var kind: format.Kind = .gnu;
pub var blocking: usize = 20;
pub var names: std.ArrayListUnmanaged(Name) = .empty;
/// Directories from -C, each relative to the one before; the first is where the
/// program was started.
pub var dirs: std.ArrayListUnmanaged([]const u8) = .empty;
pub var excludes: std.ArrayListUnmanaged(Pattern) = .empty;
/// What a tag file in a directory leaves out: everything in it but the tag, all
/// that is in it, or the directory as well.
pub const Tagged = enum { contents, under, all };
pub var exclude_caches: ?Tagged = null;
pub var exclude_tags: std.ArrayListUnmanaged(struct { file: []const u8, how: Tagged }) = .empty;
pub var to_stdout = false;
pub var same_owner: ?bool = null;
pub var same_permissions: ?bool = null;
pub var numeric = false;
pub var absolute = false;
pub var touch = false;
pub var old: Old = .replace;
pub var recursive_unlink = false;
pub var keep_dir_links = false;
pub var no_overwrite_dir = false;
pub var strip: u64 = 0;
pub var show_transformed = false;
pub var dereference = false;
pub var hard_dereference = false;
pub var recursion = true;
pub var one_file_system = false;
pub var by_name = false;
pub var sparse = false;
pub var ignore_zeros = false;
pub var ignore_failed_read = false;
pub var totals = false;
pub var confirm = false;
pub var remove_files = false;
pub var full_time = false;
pub var utc = false;
pub var block_numbers = false;
pub var occurrence: u64 = 0;
pub var starting: ?[]const u8 = null;
pub var newer: ?sys.Time = null;
pub var newer_mtime: ?sys.Time = null;
pub var owner: ?struct { name: []const u8, id: u32 } = null;
pub var group: ?struct { name: []const u8, id: u32 } = null;
pub var mode: ?core.mode.Mode = null;
pub var mtime: ?sys.Time = null;
pub var clamp_mtime = false;

pub var status: u8 = 0;

// ── Messages ────────────────────────────────────────────────────────────────

/// A name with C escapes, as archives may hold any bytes and terminals obey some.
pub const Shown = struct {
    s: []const u8,

    pub fn format(x: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var i: usize = 0;
        while (i < x.s.len) {
            const c = x.s[i];
            const ch = regex.decode(x.s, i, core.utf8);
            i += ch.len;
            if (ch.len > 1 and ch.c >= 0xa0) {
                try w.writeAll(x.s[i - ch.len .. i]);
                continue;
            }
            const e: u8 = switch (c) {
                7 => 'a',
                8 => 'b',
                9 => 't',
                10 => 'n',
                11 => 'v',
                12 => 'f',
                13 => 'r',
                '\\' => '\\',
                else => 0,
            };
            if (e != 0) {
                try w.writeAll(&.{ '\\', e });
            } else if (c < 32 or c >= 127) {
                for (x.s[i - ch.len .. i]) |b| try w.print("\\{o:0>3}", .{b});
            } else try w.writeByte(c);
        }
    }
};

pub fn sh(s: []const u8) Shown {
    return .{ .s = s };
}

/// Report a problem with one file; the exit status will be 2.
pub fn problem(comptime fmt: []const u8, args: anytype) void {
    core.warn(fmt, args);
    status = 2;
}

pub fn failure(name: []const u8, comptime what: []const u8, e: anyerror) void {
    problem("{f}: " ++ what ++ ": {s}", .{ sh(name), core.errno.message(e) });
}

pub fn differs(code: u8) void {
    if (status == 0) status = code;
}

/// What has to be cleared away when the program gives up.
pub var on_fatal: ?*const fn () void = null;

pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    core.warn(fmt, args);
    if (on_fatal) |f| f();
    core.warn("Error is not recoverable: exiting now", .{});
    core.exit(2);
}

pub fn confirmed(what: []const u8, name: []const u8) bool {
    if (!confirm) return true;
    core.out.print("{s} {f}?", .{ what, core.q(name) });
    core.out.flush();
    var yes = false;
    var first = true;
    while (true) {
        var c: [1]u8 = undefined;
        const n = sys.read(0, &c) catch 0;
        if (n == 0) {
            core.out.byte('\n');
            return yes;
        }
        if (c[0] == '\n') return yes;
        if (first) yes = c[0] == 'y' or c[0] == 'Y';
        first = false;
    }
}

// ── Safe names ──────────────────────────────────────────────────────────────

pub fn hasDotDot(s: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return true;
    return false;
}

var removed: std.ArrayListUnmanaged([]const u8) = .empty;

/// The name without what would lead out of the current directory: everything up to
/// the last "..", and slashes in front. Says so once for each such beginning.
pub fn safe(s: []const u8, link: bool) []const u8 {
    if (absolute) return s;
    var cut: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const e = std.mem.indexOfScalarPos(u8, s, i, '/') orelse s.len;
        if (std.mem.eql(u8, s[i..e], "..")) cut = e;
        i = e + 1;
    }
    while (cut < s.len and s[cut] == '/') cut += 1;
    if (cut > 0) {
        const key = std.mem.concat(core.arena, u8, &.{ if (link) "l" else "m", s[0..cut] }) catch core.oom();
        const known = for (removed.items) |r| {
            if (std.mem.eql(u8, r, key)) break true;
        } else false;
        if (!known) {
            removed.append(core.arena, key) catch core.oom();
            core.warn("Removing leading `{f}' from {s}", .{ sh(s[0..cut]), if (link) "hard link targets" else "member names" });
        }
    }
    return if (cut == s.len) "." else s[cut..];
}

/// The name without its first `strip` components, or null if nothing is left.
pub fn stripped(s: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < s.len and s[i] == '/') i += 1;
    var n = strip;
    while (n > 0) : (n -= 1) {
        const e = std.mem.indexOfScalarPos(u8, s, i, '/') orelse return null;
        i = e;
        while (i < s.len and s[i] == '/') i += 1;
    }
    if (strip > 0 and i == s.len) return null;
    return if (strip == 0) s else s[i..];
}

// ── --transform ─────────────────────────────────────────────────────────────

const Part = union(enum) { text: []const u8, group: u8, mode: u8, once: u8 };
const Rule = struct {
    re: regex.Regex,
    parts: []const Part,
    global: bool = false,
    nth: usize = 1,
    regular: bool = true,
    symlinks: bool = true,
    hardlinks: bool = true,
};
var rules: std.ArrayListUnmanaged(Rule) = .empty;
var scope: struct { r: bool = true, s: bool = true, h: bool = true } = .{};

pub fn addRules(expr: []const u8) void {
    var it: usize = 0;
    while (it < expr.len) {
        if (expr[it] == ';' or expr[it] == ' ') {
            it += 1;
            continue;
        }
        if (std.mem.startsWith(u8, expr[it..], "flags=")) {
            it += 6;
            while (it < expr.len and expr[it] != ';') : (it += 1) scopeFlag(expr[it], &scope) catch
                core.usageErr(2, "Unknown transform flag: {c}", .{expr[it]});
            continue;
        }
        if (expr[it] != 's' or it + 1 >= expr.len) core.usageErr(2, "Invalid transform expression", .{});
        const d = expr[it + 1];
        it += 2;
        const pat = field(expr, &it, d);
        const rep = field(expr, &it, d);
        var rule: Rule = .{ .re = undefined, .parts = replacement(rep) };
        var in = scope;
        var icase = false;
        var ext = false;
        while (it < expr.len and expr[it] != ';') : (it += 1) switch (expr[it]) {
            'g' => rule.global = true,
            'i' => icase = true,
            'x' => ext = true,
            '0'...'9' => {
                const b = it;
                while (it < expr.len and std.ascii.isDigit(expr[it])) it += 1;
                rule.nth = @max(std.fmt.parseInt(usize, expr[b..it], 10) catch std.math.maxInt(usize), 1);
                it -= 1;
            },
            else => |c| scopeFlag(c, &in) catch core.usageErr(2, "Unknown flag in transform expression: {c}", .{c}),
        };
        rule.regular = in.r;
        rule.symlinks = in.s;
        rule.hardlinks = in.h;
        rule.re = regex.Regex.compile(core.arena, pat, .{ .syntax = if (ext) .extended else .basic, .icase = icase, .utf8 = core.utf8 }) catch |e|
            core.usageErr(2, "Invalid transform expression: {s}", .{regex.message(e)});
        for (rule.parts) |x| if (x == .group and x.group > rule.re.groups)
            core.usageErr(2, "Invalid transform replacement: back reference out of range", .{});
        rules.append(core.arena, rule) catch core.oom();
    }
}

fn scopeFlag(c: u8, x: anytype) error{Unknown}!void {
    switch (c) {
        'r' => x.r = true,
        'R' => x.r = false,
        's' => x.s = true,
        'S' => x.s = false,
        'h' => x.h = true,
        'H' => x.h = false,
        else => return error.Unknown,
    }
}

fn field(s: []const u8, i: *usize, d: u8) []const u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    while (i.* < s.len) {
        const c = s[i.*];
        i.* += 1;
        if (c == d) return b.items;
        if (c == '\\' and i.* < s.len) {
            if (s[i.*] != d) b.append(core.arena, c) catch core.oom();
            b.append(core.arena, s[i.*]) catch core.oom();
            i.* += 1;
        } else b.append(core.arena, c) catch core.oom();
    }
    core.usageErr(2, "Invalid transform expression", .{});
}

fn replacement(s: []const u8) []const Part {
    var parts: std.ArrayListUnmanaged(Part) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const part: Part = if (s[i] == '&') .{ .group = 0 } else if (s[i] == '\\' and i + 1 < s.len) blk: {
            i += 1;
            break :blk switch (s[i]) {
                '0'...'9' => |c| .{ .group = c - '0' },
                'U', 'L', 'E' => |c| .{ .mode = c },
                'u', 'l' => |c| .{ .once = std.ascii.toUpper(c) },
                'n' => .{ .text = "\n" },
                't' => .{ .text = "\t" },
                else => .{ .text = s[i..][0..1] },
            };
        } else .{ .text = s[i..][0..1] };
        parts.append(core.arena, part) catch core.oom();
    }
    return parts.items;
}

pub const Use = enum { regular, symlink, hardlink };

/// The name after --transform. The result lives until the next but one call.
pub fn transform(s0: []const u8, use: Use) []const u8 {
    if (rules.items.len == 0) return s0;
    const S = struct {
        var bufs: [4]std.ArrayListUnmanaged(u8) = @splat(.empty);
        var turn: usize = 0;
    };
    var s = s0;
    for (rules.items) |*r| {
        if (!switch (use) {
            .regular => r.regular,
            .symlink => r.symlinks,
            .hardlink => r.hardlinks,
        }) continue;
        S.turn = (S.turn + 1) % S.bufs.len;
        const b = &S.bufs[S.turn];
        b.clearRetainingCapacity();
        var caps: [10]?regex.Span = undefined;
        var pos: usize = 0;
        var done: usize = 0;
        var n: usize = 0;
        while (pos <= s.len and r.re.search(s, pos, &caps)) {
            const m = caps[0].?;
            n += 1;
            if (n >= r.nth) {
                b.appendSlice(core.arena, s[done..m.start]) catch core.oom();
                var how: u8 = 'E';
                var once: u8 = 0;
                for (r.parts) |p| switch (p) {
                    .mode => |c| how = c,
                    .once => |c| once = c,
                    .text => |t| cased(b, t, how, &once),
                    .group => |g| if (caps[g]) |x| cased(b, s[x.start..x.end], how, &once),
                };
                done = m.end;
                if (!r.global) break;
            }
            pos = if (m.end == m.start) m.end + 1 else m.end;
        }
        if (n < r.nth) continue;
        b.appendSlice(core.arena, s[done..]) catch core.oom();
        s = b.items;
    }
    return s;
}

fn cased(b: *std.ArrayListUnmanaged(u8), t: []const u8, how: u8, once: *u8) void {
    for (t) |c| {
        const h = if (once.* != 0) once.* else how;
        once.* = 0;
        b.append(core.arena, switch (h) {
            'U' => std.ascii.toUpper(c),
            'L' => std.ascii.toLower(c),
            else => c,
        }) catch core.oom();
    }
}

// ── Selecting members ───────────────────────────────────────────────────────

/// Whether the pattern matches the name or one of the directories it is in.
fn matchesHead(p: Pattern, s: []const u8) bool {
    const o: core.glob.Options = .{ .path = !p.slash, .fold = p.fold, .utf8 = core.utf8 };
    var e: usize = s.len;
    while (true) {
        const head = s[0..e];
        if (if (p.wild) core.glob.match(p.text, head, o) else if (p.fold) std.ascii.eqlIgnoreCase(p.text, head) else std.mem.eql(u8, p.text, head)) return true;
        e = std.mem.lastIndexOfScalar(u8, head, '/') orelse return false;
        if (e == 0) return false;
    }
}

pub fn excluded(name: []const u8) bool {
    if (excludes.items.len == 0) return false;
    const s = if (name.len > 1) std.mem.trimEnd(u8, name, "/") else name;
    for (excludes.items) |p| {
        if (matchesHead(p, s)) return true;
        if (p.anchored) continue;
        for (s, 0..) |c, i| if (c == '/' and i + 1 < s.len and s[i + 1] != '/' and matchesHead(p, s[i + 1 ..])) return true;
    }
    return false;
}

/// The operand that selects a member, for operations on an archive.
pub fn wanted(name: []const u8) ?*Name {
    const s = if (name.len > 1) std.mem.trimEnd(u8, name, "/") else name;
    for (names.items) |*n| {
        if (n.seen and occurrence > 0) continue;
        const t = if (n.text.len > 1) std.mem.trimEnd(u8, n.text, "/") else n.text;
        const hit = if (n.pattern)
            matchesHead(.{ .text = t, .wild = true, .anchored = true, .slash = true, .fold = false }, s)
        else
            std.mem.eql(u8, s, t) or (recursion and s.len > t.len and std.mem.startsWith(u8, s, t) and (s[t.len] == '/' or std.mem.endsWith(u8, t, "/")));
        if (hit) return n;
    }
    return null;
}

/// Report operands that selected nothing.
pub fn unmatched() void {
    var hinted = false;
    for (names.items) |n| {
        if (n.seen) continue;
        if (!hinted and !n.pattern and std.mem.indexOfAny(u8, n.text, "*?[") != null) {
            core.warn("Pattern matching characters used in file names", .{});
            core.warn("Use --wildcards to enable pattern matching, or --no-wildcards to suppress this warning", .{});
            hinted = true;
        }
        problem("{f}: Not found in archive", .{sh(n.text)});
    }
}

// ── Listing ─────────────────────────────────────────────────────────────────

var owners: core.users.Names = .{};
var width: usize = 19;
var zone: ?core.time.Zone = null;

pub fn userName(uid: u32) []const u8 {
    return owners.user(uid) orelse "";
}
pub fn groupName(gid: u32) []const u8 {
    return owners.groupName(gid) orelse "";
}

fn device(b: *[20]u8, n: u64) []const u8 {
    return if (n == format.unreadable) "?" else std.fmt.bufPrint(b, "{d}", .{n}) catch unreachable;
}

/// Print a member as -t does, or as -v does during another operation.
pub fn show(w: *core.Out, m: *const format.Member, level: u8) void {
    if (block_numbers) w.print("block {d}: ", .{m.at});
    if (level < 2) {
        w.print("{f}\n", .{sh(m.name)});
        w.flush();
        return;
    }
    const letter: u8 = switch (m.kind) {
        '1' => 'h',
        '2' => 'l',
        '3' => 'c',
        '4' => 'b',
        '5', 'D' => 'd',
        '6' => 'p',
        '7' => 'C',
        'V' => 'V',
        'M' => 'M',
        else => '-',
    };
    var ub: [24]u8 = undefined;
    var gb: [24]u8 = undefined;
    const u = if (m.uname.len > 0 and !numeric) m.uname else std.fmt.bufPrint(&ub, "{d}", .{m.uid}) catch unreachable;
    const g = if (m.gname.len > 0 and !numeric) m.gname else std.fmt.bufPrint(&gb, "{d}", .{m.gid}) catch unreachable;
    var sb: [48]u8 = undefined;
    var mb: [2][20]u8 = undefined;
    const size = if (m.kind == '3' or m.kind == '4')
        std.fmt.bufPrint(&sb, "{s},{s}", .{ device(&mb[0], m.major), device(&mb[1], m.minor) }) catch unreachable
    else
        std.fmt.bufPrint(&sb, "{d}", .{m.size}) catch unreachable;
    const used = u.len + 1 + g.len + 1 + size.len;
    width = @max(width, used);
    if (zone == null) zone = if (utc) .utc else .local();
    w.print("{c}{s} {f}/{f} ", .{ letter, core.mode.text(m.mode), sh(u), sh(g) });
    w.splat(' ', width - used);
    w.print("{s} ", .{size});
    const tm = zone.?.tm(m.mtime);
    core.time.strftime(w, if (full_time) "%Y-%m-%d %H:%M:%S" else "%Y-%m-%d %H:%M", tm);
    if (full_time and m.mtime.nsec != 0) {
        var fb: [9]u8 = undefined;
        const f = std.fmt.bufPrint(&fb, "{d:0>9}", .{m.mtime.nsec}) catch unreachable;
        w.print(".{s}", .{std.mem.trimEnd(u8, f, "0")});
    }
    w.print(" {f}", .{sh(m.name)});
    switch (m.kind) {
        '1' => w.print(" link to {f}", .{sh(m.link)}),
        '2' => w.print(" -> {f}", .{sh(m.link)}),
        'V' => w.write("--Volume Header--"),
        'M' => w.write("--Continued--"),
        '0', '3'...'7', 'D', 'S' => {},
        else => w.print(" unknown file type {f}", .{core.q(&.{m.kind})}),
    }
    w.byte('\n');
    w.flush();
}
