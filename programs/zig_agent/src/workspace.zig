//! The workdir fence and protected locations the builtin tools share
//! (spec 11 §1.3, spec 07 §1.13). Path resolution goes through `os` only.

const std = @import("std");
const os = @import("agent_os");
const permissions = @import("permissions.zig");
const guard = @import("guard.zig");
const Allocator = std.mem.Allocator;

pub const Workspace = struct {
    /// The canonical working directory.
    root: []const u8,
    home: ?[]const u8 = null,
    /// Values of AGENT_CONFIG_HOME, BATON_HOME, XDG_DATA_HOME/rust-agent when set.
    pinned_homes: []const []const u8 = &.{},
    /// The child environment snapshot (name, value), host-built.
    env: []const [2][]const u8 = &.{},
    extra_allow: []const []const u8 = &.{},
    /// Operator read-deny rules hide files from glob and grep.
    rules: permissions.Rules = .{},
    guard_rules: guard.RuleSet = guard.defaults,
    /// An argv prefix put before every program (a sandbox wrapper).
    launcher: []const []const u8 = &.{},

    pub fn envGet(w: *const Workspace, name: []const u8) ?[]const u8 {
        for (w.env) |kv| if (std.mem.eql(u8, kv[0], name)) return kv[1];
        return null;
    }
};

pub fn osErr(ar: Allocator, err: anyerror) []const u8 {
    var buf: [128]u8 = undefined;
    return ar.dupe(u8, os.describe(&buf, err)) catch "error";
}

/// `canonical`, where a relative path starts at this process's folder.
pub fn absolute(ar: Allocator, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '/') return canonical(ar, path);
    var buf: [4096]u8 = undefined;
    return canonical(ar, try std.fmt.allocPrint(ar, "{s}/{s}", .{ try os.getcwd(&buf), path }));
}

/// Canonicalise an existing path: every symlink and `..` resolved
/// (at most 40 link hops).
pub fn canonical(ar: Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '/') return error.INVAL;
    var hops: u32 = 0;
    var todo: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path, '/');
    var comps: std.ArrayList([]const u8) = .empty;
    while (it.next()) |c| try comps.append(ar, c);
    // reversed stack of remaining components
    var i = comps.items.len;
    while (i > 0) {
        i -= 1;
        try todo.append(ar, comps.items[i]);
    }
    var cur: std.ArrayList(u8) = .empty;
    while (todo.items.len > 0) {
        const c = todo.pop().?;
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (std.mem.lastIndexOfScalar(u8, cur.items, '/')) |k| cur.shrinkRetainingCapacity(k);
            continue;
        }
        const before = cur.items.len;
        try cur.append(ar, '/');
        try cur.appendSlice(ar, c);
        const z = try ar.dupeSentinel(u8, cur.items, 0);
        const st = try os.fstatat(os.AT_FDCWD, z, false);
        if (st.kind != .symlink) continue;
        hops += 1;
        if (hops > 40) return error.LOOP;
        var lbuf: [4096]u8 = undefined;
        const target = try os.readlinkat(os.AT_FDCWD, z, &lbuf);
        cur.shrinkRetainingCapacity(before);
        if (target.len > 0 and target[0] == '/') cur.clearRetainingCapacity();
        var tc: std.ArrayList([]const u8) = .empty;
        var ti = std.mem.splitScalar(u8, try ar.dupe(u8, target), '/');
        while (ti.next()) |x| try tc.append(ar, x);
        var k = tc.items.len;
        while (k > 0) {
            k -= 1;
            try todo.append(ar, tc.items[k]);
        }
    }
    if (cur.items.len == 0) return "/";
    return cur.toOwnedSlice(ar);
}

/// Canonical form of a path that may not exist yet: the nearest existing
/// ancestor canonicalised, the rest appended as names.
pub fn resolveLoose(ar: Allocator, path: []const u8) ![]const u8 {
    if (canonical(ar, path)) |c| return c else |_| {}
    var p = path;
    var tail: std.ArrayList([]const u8) = .empty;
    while (p.len > 1) {
        const k = std.mem.lastIndexOfScalar(u8, p, '/') orelse break;
        try tail.insert(ar, 0, p[k + 1 ..]);
        p = if (k == 0) "/" else p[0..k];
        if (canonical(ar, p)) |c| {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(ar, if (std.mem.eql(u8, c, "/")) "" else c);
            for (tail.items) |t| {
                if (t.len == 0 or std.mem.eql(u8, t, ".")) continue;
                try out.append(ar, '/');
                try out.appendSlice(ar, t);
            }
            return out.toOwnedSlice(ar);
        } else |_| {}
    }
    return path;
}

pub fn under(path: []const u8, root: []const u8) bool {
    if (std.mem.eql(u8, root, "/")) return path.len > 0 and path[0] == '/';
    if (!std.mem.startsWith(u8, path, root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

fn underCi(path: []const u8, root: []const u8) bool {
    if (path.len < root.len) return false;
    if (!std.ascii.eqlIgnoreCase(path[0..root.len], root)) return false;
    return path.len == root.len or path[root.len] == '/';
}

const home_relative = [_][]const u8{ ".ssh", ".aws", ".baton", ".gnupg", ".netrc", ".git-credentials", ".docker/config.json", ".kube", ".azure", ".config/gcloud", ".config/gh", ".config/secrets", ".config/rust-agent", ".local/share/rust-agent", "Library/Keychains", "Library/Cookies", "Library/Messages", "Library/Mail", "Library/Safari", "Library/Application Support/Google/Chrome", "Library/Application Support/BraveSoftware", "Library/Application Support/Firefox", "Library/Application Support/Microsoft Edge", "Library/Application Support/Arc", "Library/Application Support/Chromium", ".config/google-chrome", ".config/chromium", ".config/BraveSoftware", ".config/microsoft-edge", ".mozilla" };
const absolute_roots = [_][]const u8{ "/Library/Keychains", "/private/var/db/dslocal" };

/// The protected root `abs` lies under, if any (component-wise,
/// ASCII-case-insensitive), unless the workdir is inside it and the path is
/// inside the workdir.
pub fn protectedRoot(ar: Allocator, w: *const Workspace, abs: []const u8) ?[]const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    if (w.home) |h| for (home_relative) |rel| roots.append(ar, std.fmt.allocPrint(ar, "{s}/{s}", .{ h, rel }) catch continue) catch {};
    for (absolute_roots) |r| roots.append(ar, r) catch {};
    for (w.pinned_homes) |p| roots.append(ar, p) catch {};
    for (roots.items) |r| {
        const forms = [_][]const u8{ r, canonical(ar, r) catch r };
        for (forms) |f| if (underCi(abs, f)) {
            if (underCi(w.root, f) and under(abs, w.root)) continue;
            return f;
        };
    }
    return null;
}

pub const protected_text = "refused — a protected location (credentials, messages, mail, keychains, browser profiles, the fleet's own state). No agent tool reads or writes it, in any mode; if the task genuinely needs something from it, ask the operator to copy it into the working directory";
pub const posture_text = "not available to the agent — it is the operator's configuration, managed from outside this session";

const posture_names = [_][]const u8{ "config.toml", "config.toml.lock", "settings.toml", "hooks.toml", "mcp.toml", "providers.toml", "qai-auth.json", "registry.json", "settings.json", "settings.local.json", "trusted-projects", "route-trust.json" };

/// A posture file: the operator's configuration inside `.baton/` or `.claude/`.
pub fn isPosture(abs: []const u8) bool {
    const base = if (std.mem.lastIndexOfScalar(u8, abs, '/')) |k| abs[k + 1 ..] else abs;
    var name_buf: [256]u8 = undefined;
    if (base.len > name_buf.len) return false;
    var name: []const u8 = std.ascii.lowerString(&name_buf, base);
    // backup and swap copies
    for ([_][]const u8{ ".bak", ".orig", ".swp", "~" }) |suf| if (std.mem.endsWith(u8, name, suf)) {
        name = name[0 .. name.len - suf.len];
    };
    if (name.len > 0 and name[0] == '.' and std.mem.endsWith(u8, name, ".swp")) name = name[1 .. name.len - 4];
    var known = false;
    for (posture_names) |p| if (std.mem.eql(u8, name, p)) {
        known = true;
    };
    if (!known) return false;
    const dir = if (std.mem.lastIndexOfScalar(u8, abs, '/')) |k| abs[0..k] else "";
    const parent = if (std.mem.lastIndexOfScalar(u8, dir, '/')) |k| dir[k + 1 ..] else dir;
    return std.ascii.eqlIgnoreCase(parent, ".baton") or std.ascii.eqlIgnoreCase(parent, ".claude");
}

pub const ReadErr = struct { msg: []const u8 };

/// Resolve a read path (spec 11 §1.3). Returns the canonical path, or a
/// refusal text.
pub fn resolveRead(ar: Allocator, w: *const Workspace, path: []const u8) !union(enum) { ok: []const u8, err: []const u8 } {
    const joined = if (path.len > 0 and path[0] == '/') path else try std.fmt.allocPrint(ar, "{s}/{s}", .{ w.root, path });
    const real = canonical(ar, joined) catch |e| return .{ .err = try std.fmt.allocPrint(ar, "{s}: {s}", .{ path, osErr(ar, e) }) };
    if (!under(real, w.root)) return .{ .err = try std.fmt.allocPrint(ar, "{s}: outside the working directory — every path resolves under {s} (the operator has granted no other folder)", .{ path, w.root }) };
    if (protectedRoot(ar, w, real) != null) return .{ .err = try std.fmt.allocPrint(ar, "{s}: {s}", .{ path, protected_text }) };
    if (isPosture(real)) return .{ .err = try std.fmt.allocPrint(ar, "{s}: {s}", .{ path, posture_text }) };
    return .{ .ok = real };
}

/// Resolve a write path (spec 11 §1.3 "Writes").
pub fn resolveWrite(ar: Allocator, w: *const Workspace, path: []const u8) !union(enum) { ok: []const u8, err: []const u8 } {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return .{ .err = try std.fmt.allocPrint(ar, "{s}: parent traversal ('..') is not a path", .{path}) };
    const joined = if (path.len > 0 and path[0] == '/') path else try std.fmt.allocPrint(ar, "{s}/{s}", .{ w.root, path });
    const real = try resolveLoose(ar, joined);
    if (!under(real, w.root)) return .{ .err = try std.fmt.allocPrint(ar, "{s}: outside the working directory — every path resolves under {s} (the operator has granted no other folder)", .{ path, w.root }) };
    if (protectedRoot(ar, w, real) != null) return .{ .err = try std.fmt.allocPrint(ar, "{s}: {s}", .{ path, protected_text }) };
    // governance: a `.baton` component below the root
    var ci = std.mem.splitScalar(u8, real[w.root.len..], '/');
    while (ci.next()) |c| if (std.ascii.eqlIgnoreCase(c, ".baton")) return .{ .err = try std.fmt.allocPrint(ar, "{s}: refused — .baton/ and the agent's config home hold the rules that decide what this agent may do (they are the operator's, managed from outside this session)", .{path}) };
    if (isPosture(real)) return .{ .err = try std.fmt.allocPrint(ar, "{s}: {s}", .{ path, posture_text }) };
    return .{ .ok = real };
}

/// `mkdir -p` for the parents of `abs`.
pub fn makeParents(ar: Allocator, abs: []const u8) !void {
    const dir = abs[0 .. std.mem.lastIndexOfScalar(u8, abs, '/') orelse return];
    if (dir.len == 0) return;
    var i: usize = 1;
    while (i <= dir.len) : (i += 1) {
        if (i == dir.len or dir[i] == '/') {
            const z = try ar.dupeSentinel(u8, dir[0..i], 0);
            os.mkdirat(os.AT_FDCWD, z, 0o777) catch |e| if (e != error.EXIST) return e;
        }
    }
}

/// Write `data` to `abs` atomically: a random sibling temp, fsync, rename.
/// The temp name is 32 random hex digits (no O_EXCL: Zigix has none).
pub fn atomicWrite(ar: Allocator, abs: []const u8, data: []const u8, random: [16]u8) !void {
    const hex = std.fmt.bytesToHex(random, .lower);
    const tmp = try std.fmt.allocPrintSentinel(ar, "{s}.agent-tmp-{s}", .{ abs, hex }, 0);
    const target = try ar.dupeSentinel(u8, abs, 0);
    var mode: u32 = 0o666;
    if (os.fstatat(os.AT_FDCWD, target, false)) |st| {
        if (st.kind == .file) mode = st.mode & 0o7777;
    } else |_| {}
    const fd = try os.openat(os.AT_FDCWD, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o666);
    var ok = false;
    defer if (!ok) os.unlinkat(os.AT_FDCWD, tmp, false) catch {};
    {
        defer os.close(fd);
        try os.writeAll(fd, data);
        if (mode != 0o666) os.fchmod(fd, mode) catch {};
        try os.fsync(fd);
    }
    try os.renameat(os.AT_FDCWD, tmp, os.AT_FDCWD, target);
    ok = true;
}
