//! Whether a request is allowed: everything that is read from files, in one place, so that it
//! can be done again after the password was typed and compared with the first time.

const std = @import("std");
const os = @import("os.zig");
const files = @import("files.zig");
const rules = @import("rules.zig");
const accounts = @import("accounts.zig");
const secret = @import("secret.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const config_path = "/etc/zsudo.conf";
pub const path_folders = [_][]const u8{ "/usr/local/sbin", "/usr/local/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" };
pub const path_variable = path: {
    var p: []const u8 = path_folders[0];
    for (path_folders[1..]) |f| p = p ++ ":" ++ f;
    break :path p;
};
const max_accounts = 8 << 20;

pub const Request = struct { uid: u32, target: []const u8, command: []const []const u8 };

pub const Decision = struct {
    caller: accounts.User,
    target: accounts.User,
    /// Of the target.
    groups: []const u32,
    /// The program, as it is started.
    path: []const u8,
    /// The administrator lets passwords be asked for where another user could read them.
    warns: bool = false,
    /// Over all of it, the rule, the program's identity and the password's hash.
    print: [Sha256.digest_length]u8,
};

/// Why not, after `error.Refused`.
pub var reason: []const u8 = "";
var reason_buf: [400]u8 = undefined;
/// Who is calling, as soon as that is known.
pub var caller_name: ?[]const u8 = null;

pub const Error = error{Refused};

fn no(comptime fmt: []const u8, args: anytype) Error {
    reason = std.fmt.bufPrint(&reason_buf, fmt, args) catch "the reason is too long to say";
    return error.Refused;
}

fn why(e: files.Error) []const u8 {
    return switch (e) {
        error.Missing => "it does not exist",
        error.NotRoots => "somebody other than root could change it",
        error.Unusable => "it is not a usable file",
        error.TooLong => "it is too long",
        error.Failed => @tagName(os.last),
    };
}

fn load(gpa: std.mem.Allocator, path: []const u8, max: usize) Error![]const u8 {
    const buf = gpa.alloc(u8, max) catch return no("out of memory", .{});
    return files.readRoots(path, buf) catch |e| no("cannot use {s}: {s}", .{ path, why(e) });
}

const Hasher = struct {
    h: Sha256 = .init(.{}),
    fn add(x: *Hasher, s: []const u8) void {
        x.h.update(std.mem.asBytes(&s.len));
        x.h.update(s);
    }
    fn user(x: *Hasher, u: accounts.User) void {
        for ([_][]const u8{ u.name, u.home, u.shell }) |s| x.add(s);
        x.h.update(std.mem.asBytes(&[2]u32{ u.uid, u.gid }));
    }
    fn id(x: *Hasher, i: files.Id) void {
        x.h.update(std.mem.asBytes(&[_]u64{ i.dev, i.ino, i.size, @bitCast(i.changed[0]), @bitCast(i.changed[1]) }));
    }
};

pub fn decide(gpa: std.mem.Allocator, r: Request) Error!Decision {
    const passwd = try load(gpa, "/etc/passwd", max_accounts);
    const group = try load(gpa, "/etc/group", max_accounts);
    const caller = accounts.byUid(passwd, r.uid) catch |e| return no("your user id {d} has {s} in /etc/passwd", .{ r.uid, if (e == error.Ambiguous) "more than one account" else "no account" });
    caller_name = caller.name;
    const target = accounts.byName(passwd, r.target) catch |e| return no("there is {s} called '{s}'", .{ if (e == error.Ambiguous) "more than one user" else "no user", if (rules.isName(r.target)) r.target else "?" });
    const ids = gpa.alloc(u32, 4096) catch return no("out of memory", .{});
    const groups = accounts.groupsOf(group, target, ids) catch return no("'{s}' is in too many groups", .{target.name});

    var h: Hasher = .{};
    h.user(caller);
    h.user(target);
    h.add(std.mem.sliceAsBytes(groups));

    var names: [path_folders.len][]const u8 = undefined;
    const paths = try find(gpa, r.command[0], &names);
    var d: Decision = .{ .caller = caller, .target = target, .groups = groups, .path = paths[0], .print = undefined };

    if (r.uid != 0) {
        const m = try ruleFor(try load(gpa, config_path, rules.max_file + 1), group, caller, r, paths);
        d.path = m.path;
        h.add(m.rule.text);
        d.warns = m.warns;
        h.add(if (m.warns) "warns" else "refuses");
        if (m.rule.what == .command) {
            const p = files.program(m.path) catch |e| return no("cannot use {s} under a rule that names it: {s}", .{ m.path, switch (e) {
                error.Unusable => "it is neither a binary nor a script whose interpreter is one",
                else => why(e),
            } });
            h.id(p.file);
            if (p.interpreter) |i| h.id(i);
        }
        try account(caller.name, &h);
    }
    h.add(d.path);
    for (r.command[1..]) |a| h.add(a);
    h.h.final(&d.print);
    return d;
}

/// The program's path, in every spelling that finds the same file. A name without a slash is
/// looked for in the system's folders, whatever the caller's PATH is.
fn find(gpa: std.mem.Allocator, name: []const u8, out: *[path_folders.len][]const u8) Error![]const []const u8 {
    if (name.len == 0) return no("the command is empty", .{});
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        out[0] = name;
        return out[0..1];
    }
    var n: usize = 0;
    var first: files.Path = .{};
    for (path_folders) |f| {
        const p = std.mem.concat(gpa, u8, &.{ f, "/", name }) catch return no("out of memory", .{});
        var real: files.Path = .{};
        const s = files.walk(p, &real) catch |e| {
            if (e == error.Missing) continue;
            if (n > 0) break;
            return no("cannot use the program found first: {s}", .{why(e)});
        };
        if (!s.isFile() or s.mode & 0o111 == 0) continue;
        if (n == 0) first = real else if (!std.mem.eql(u8, first.slice(), real.slice())) continue;
        out[n] = p;
        n += 1;
    }
    return if (n == 0) no("command not found", .{}) else out[0..n];
}

const Match = struct { rule: rules.Rule, path: []const u8, warns: bool = false };

fn ruleFor(text: []const u8, group: []const u8, caller: accounts.User, r: Request, paths: []const []const u8) Error!Match {
    if (text.len > rules.max_file) return no("{s} is too long", .{config_path});
    var found: ?Match = null;
    var p: rules.Parser = .{ .text = text };
    // All of it, whatever was found before: a file with a mistake allows nothing.
    while (p.next()) |x| {
        if (found != null) continue;
        const who = switch (x.who) {
            .user => |n| std.mem.eql(u8, n, caller.name),
            .group => |n| accounts.inGroup(group, caller, n),
        };
        if (!who or !std.mem.eql(u8, x.target, r.target)) continue;
        for (paths) |path| if (x.covers(path, r.command[1..])) {
            found = .{ .rule = x, .path = path };
            break;
        };
    }
    if (p.problem) |x| return no("{s} has a mistake in line {d}, so nobody may use it: {s}", .{ config_path, x.line, x.text });
    if (found) |*f| f.warns = p.shared_terminal_warns;
    return found orelse no("no rule allows you to run this as {s}", .{r.target});
}

/// The name of a user, for a message. Never one that could disturb it.
pub fn nameOf(gpa: std.mem.Allocator, uid: u32) []const u8 {
    if (load(gpa, "/etc/passwd", max_accounts)) |passwd| {
        if (accounts.byUid(passwd, uid)) |u| {
            if (rules.isName(u.name)) return u.name;
        } else |_| {}
    } else |_| {}
    return std.fmt.allocPrint(gpa, "user id {d}", .{uid}) catch "another user";
}

/// Whether the caller's account is in order. Its password hash goes to `secret`.
fn account(name: []const u8, h: *Hasher) Error!void {
    defer secret.wipeShadow();
    const text = files.readRoots("/etc/shadow", &secret.all.shadow) catch |e| return no("cannot use /etc/shadow: {s}", .{why(e)});
    const s = accounts.shadowOf(text, name) catch return no("your account has no usable line in /etc/shadow", .{});
    const now = os.realTime() catch return no("the clock cannot be read", .{});
    switch (accounts.standing(s, @intCast(@min(now / 86400, std.math.maxInt(u32))))) {
        .good => {},
        .locked => return no("your account is locked", .{}),
        .no_password => return no("your account has no password", .{}),
        .unknown_hash => return no("your password is stored in a form that zsudo cannot check", .{}),
        .expired => return no("your account has expired", .{}),
        .must_change => return no("your password must be changed first: use passwd", .{}),
        .password_expired => return no("your password has expired: change it with passwd first", .{}),
        .no_clock => return no("the clock is not set, so it is not known whether your account has expired", .{}),
    }
    if (s.hash.len > secret.all.hash.len) return no("your password's hash is too long", .{});
    @memcpy(secret.all.hash[0..s.hash.len], s.hash);
    secret.all.hash_len = s.hash.len;
    h.add(s.hash);
}
