//! --gitignore and --gitfile: leave out what git would ignore.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const Ignore = @This();

const Rule = struct {
    /// Without the marks around it.
    text: []const u8,
    keep: bool,
    dir: bool,
    /// Tied to the directory of its file, for it holds a slash.
    tied: bool,
    /// The directory of its file, as a path.
    base: []const u8,
    /// How deep that is; rules above the operand have 0.
    level: usize,
};

rules: std.ArrayListUnmanaged(Rule) = .empty,
/// Read .gitignore files on the way.
files: bool,
/// A file given by name, for the operands.
extra: ?[]const u8 = null,

pub fn init(files: bool, path: ?[]const u8) Ignore {
    const g: Ignore = .{
        .files = files,
        .extra = if (path) |p| core.input.readFile(p) catch core.die(1, "Could not load gitignore file", .{}) else null,
    };
    return g;
}

/// The names in `path`, `level` below the operand, are about to be judged.
pub fn enter(g: *Ignore, level: usize, dir: sys.fd_t, path: []const u8) void {
    if (level == 0) {
        g.rules.clearRetainingCapacity();
        if (g.extra) |t| g.add(t, path, 0);
        if (g.files) g.above(path);
    } else while (g.rules.items.len > 0 and g.rules.items[g.rules.items.len - 1].level >= level) {
        g.rules.items.len -= 1;
    }
    if (!g.files) return;
    const fd = sys.openAt(dir, ".gitignore", .{ .nonblock = true }) catch return;
    defer sys.close(fd);
    g.add(core.input.readAll(fd) catch return, core.dupe(path), level);
}

/// Files in the directories above the operand hold for it too.
fn above(g: *Ignore, path: []const u8) void {
    const full = core.fs.canonical(path, .all, false) catch return;
    var it = std.mem.splitScalar(u8, full, '/');
    var at: usize = 0;
    while (it.next()) |c| {
        const up = if (at == 0) "/" else full[0..at];
        // Written as seen from the operand: what follows is the way down to it.
        const down = std.mem.trimStart(u8, full[at..], "/");
        if (down.len == 0) break;
        if (core.input.readFile(core.join(up, ".gitignore"))) |t| {
            const from = g.rules.items.len;
            g.add(t, core.dupe(path), 0);
            var n = from;
            for (from..g.rules.items.len) |i| {
                var r = g.rules.items[i];
                if (r.tied) {
                    // Such a rule holds only if it leads through the operand.
                    if (!std.mem.startsWith(u8, r.text, down) or r.text.len <= down.len or r.text[down.len] != '/') continue;
                    r.text = r.text[down.len + 1 ..];
                }
                g.rules.items[n] = r;
                n += 1;
            }
            g.rules.items.len = n;
        } else |_| {}
        at += c.len + @intFromBool(at > 0);
        if (at == 0) at = 1;
        if (at == 1 and c.len > 0) at = 1 + c.len;
    }
}

fn add(g: *Ignore, text: []const u8, base: []const u8, level: usize) void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l0| {
        var l = std.mem.trimEnd(u8, l0, "\r");
        while (l.len > 0 and l[l.len - 1] == ' ' and !(l.len > 1 and l[l.len - 2] == '\\')) l = l[0 .. l.len - 1];
        if (l.len == 0 or l[0] == '#') continue;
        const keep = l[0] == '!';
        if (keep) l = l[1..];
        const dir = l.len > 0 and l[l.len - 1] == '/';
        if (dir) l = l[0 .. l.len - 1];
        const tied = std.mem.indexOfScalar(u8, l, '/') != null;
        if (l.len > 0 and l[0] == '/') l = l[1..];
        if (l.len == 0) continue;
        g.rules.append(core.arena, .{ .text = core.dupe(l), .keep = keep, .dir = dir, .tied = tied, .base = base, .level = level }) catch core.oom();
    }
}

/// Whether the entry `name` of the directory `path` is to be left out.
pub fn hides(g: *const Ignore, path: []const u8, name: []const u8, dir: bool) bool {
    var i = g.rules.items.len;
    while (i > 0) {
        i -= 1;
        const r = g.rules.items[i];
        if (r.dir and !dir) continue;
        const hit = if (!r.tied) wild(r.text, name) else hit: {
            // The path from the directory of the rule's file.
            const rest = std.mem.trimStart(u8, path[@min(path.len, r.base.len)..], "/");
            break :hit wild(r.text, if (rest.len == 0) name else core.join(rest, name));
        };
        if (hit) return !r.keep;
    }
    return false;
}

/// git's wildcards: "*" stops at a slash, "**/", "/**/" and "/**" do not.
fn wild(p: []const u8, s: []const u8) bool {
    if (std.mem.startsWith(u8, p, "**/")) {
        if (wild(p[3..], s)) return true;
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, s, i, '/')) |k| : (i = k + 1) if (wild(p[3..], s[k + 1 ..])) return true;
        return false;
    }
    if (std.mem.indexOf(u8, p, "/**")) |k| if (k + 3 == p.len or p[k + 3] == '/') {
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, s, i, '/')) |n| : (i = n + 1) {
            if (!core.glob.match(p[0..k], s[0..n], .{ .path = true })) continue;
            if (k + 3 == p.len) return n + 1 < s.len;
            return wild(std.mem.concat(core.arena, u8, &.{ "**/", p[k + 4 ..] }) catch core.oom(), s[n + 1 ..]);
        }
        return false;
    };
    return core.glob.match(p, s, .{ .path = true });
}
