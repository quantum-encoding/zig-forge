//! /etc/zsudo.conf: who may run what as whom.
//!
//!     allow alice as root run any
//!     allow :ops as root run /usr/bin/systemctl restart nginx
//!
//! A command is allowed with exactly the arguments that are written. There is no way to allow
//! "any others": which of them are harmless differs from program to program.
//!
//! One line that is not a rule can be there once: "shared-terminal warn".
//!
//! A line only ever allows, so their order means nothing. One line that is not exactly of this
//! form makes the whole file unusable, and then nobody may run anything.

const std = @import("std");

pub const max_file = 64 * 1024;
pub const max_line = 1024;
pub const max_name = 32;

pub const Who = union(enum) { user: []const u8, group: []const u8 };

pub const What = union(enum) {
    any,
    /// A program and all of its arguments.
    command: struct { path: []const u8, args: []const u8 },
};

pub const Rule = struct {
    who: Who,
    target: []const u8,
    what: What,
    /// The line itself, and where it is.
    text: []const u8,
    line: usize,

    /// Whether the rule covers running `path` with `args`.
    pub fn covers(r: Rule, path: []const u8, args: []const []const u8) bool {
        const c = switch (r.what) {
            .any => return true,
            .command => |c| c,
        };
        if (!std.mem.eql(u8, c.path, path)) return false;
        var it = words(c.args);
        var n: usize = 0;
        while (it.next()) |w| : (n += 1) {
            if (n == args.len or !std.mem.eql(u8, w, args[n])) return false;
        }
        return n == args.len;
    }
};

pub const Problem = struct { line: usize, text: []const u8 };

pub const Parser = struct {
    text: []const u8,
    at: usize = 0,
    line: usize = 0,
    problem: ?Problem = null,
    /// Ask for passwords also on a terminal where another user has a program, after a warning.
    shared_terminal_warns: bool = false,

    /// The next rule; null at the end, or at a line that is not one: then `problem` is set.
    pub fn next(p: *Parser) ?Rule {
        while (p.at < p.text.len and p.problem == null) {
            p.line += 1;
            const end = std.mem.indexOfScalarPos(u8, p.text, p.at, '\n') orelse return p.bad("the last line has no line break");
            const l = p.text[p.at..end];
            p.at = end + 1;
            if (l.len > max_line) return p.bad("the line is too long");
            const t = std.mem.trim(u8, l, " \t");
            if (t.len == 0) continue;
            if (t[0] == '#') {
                for (t) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return p.bad("control character in a comment");
                continue;
            }
            if (std.mem.startsWith(u8, t, "shared-terminal")) {
                var it = words(t);
                if (!word(&it, "shared-terminal") or !word(&it, "warn") or it.next() != null) return p.bad("the only setting is 'shared-terminal warn'");
                if (p.shared_terminal_warns) return p.bad("'shared-terminal warn' is there twice");
                p.shared_terminal_warns = true;
                continue;
            }
            return p.rule(t);
        }
        return null;
    }

    fn bad(p: *Parser, text: []const u8) ?Rule {
        p.problem = .{ .line = p.line, .text = text };
        return null;
    }

    fn rule(p: *Parser, t: []const u8) ?Rule {
        for (t) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', ' ', '\t', '_', '.', '/', ':', '=', ',', '+', '@', '%', '-' => {},
            else => return p.bad("only letters, digits and _ . / : = , + @ % - may be used"),
        };
        var it = words(t);
        if (!word(&it, "allow")) return p.bad("a rule starts with 'allow'");
        const w = it.next() orelse return p.bad("who is allowed?");
        const who: Who = if (w[0] == ':') .{ .group = w[1..] } else .{ .user = w };
        switch (who) {
            inline else => |n| if (!isName(n)) return p.bad("that is not a user name, or a group name after ':'"),
        }
        if (!word(&it, "as")) return p.bad("'as' and a user name must follow who is allowed");
        const target = it.next() orelse return p.bad("as whom?");
        if (!isName(target)) return p.bad("'as' needs a user name");
        if (!word(&it, "run")) return p.bad("'run' must follow the user name");
        const path = it.next() orelse return p.bad("run what?");
        var r: Rule = .{ .who = who, .target = target, .what = .any, .text = t, .line = p.line };
        if (std.mem.eql(u8, path, "any")) {
            if (it.next() != null) return p.bad("nothing may follow 'any'");
            return r;
        }
        if (!isPlainPath(path)) return p.bad("a program is given by its full path, without . or .. or //");
        const from = it.index;
        var to = from;
        while (it.next()) |a| {
            // Somebody who writes it expects it to stand for others.
            if (std.mem.eql(u8, a, "...")) return p.bad("'...' is not supported: write a line for each command, with all its arguments");
            to = it.index;
        }
        r.what = .{ .command = .{ .path = path, .args = t[from..to] } };
        return r;
    }
};

const Words = std.mem.TokenIterator(u8, .any);

fn words(t: []const u8) Words {
    return std.mem.tokenizeAny(u8, t, " \t");
}

fn word(it: *Words, want: []const u8) bool {
    return std.mem.eql(u8, it.next() orelse return false, want);
}

/// Programs that start others or write files as they are told, some only at a key press. The
/// list helps to find the plainest mistakes and cannot be complete.
const powerful =
    \\sh bash dash zsh ksh fish csh tcsh ash busybox su sudo doas zsudo
    \\vi vim vimdiff view nvim nano pico emacs ed ex joe mcedit sudoedit visudo
    \\python perl ruby lua php node tclsh expect gdb awk gawk mawk sed java
    \\less more most man git mc ranger tmux screen ssh scp rsync ftp sftp
    \\apt apt-get aptitude dpkg pacman dnf yum rpm zypper apk snap flatpak pip npm
    \\env xargs find nice nohup setsid timeout time watch strace ltrace unshare nsenter chroot
    \\cp mv dd tee install ln tar cpio zip unzip chmod chown setfacl mount
    \\systemctl journalctl systemd-run docker podman crontab at make cargo curl wget passwd usermod useradd
;

/// Whether the program is known to be able to give away the account it runs as.
pub fn isPowerful(path: []const u8) bool {
    const base = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| k + 1 else 0..];
    // python3.11 and perl5.36 are what python and perl are.
    const name = std.mem.trimEnd(u8, base, "0123456789.-");
    var it = std.mem.tokenizeAny(u8, powerful, " \n");
    while (it.next()) |p| if (std.mem.eql(u8, p, base) or std.mem.eql(u8, p, name)) return true;
    return false;
}

test isPowerful {
    for ([_][]const u8{ "/bin/sh", "/usr/bin/python3.11", "/usr/bin/vim", "/usr/local/bin/less", "/usr/bin/perl5.36.0", "/usr/bin/apt-get", "/usr/bin/lua5.4" }) |p| try testing.expect(isPowerful(p));
    for ([_][]const u8{ "/usr/bin/id", "/usr/bin/uptime", "/opt/sh/x", "/usr/bin/shred1x" }) |p| try testing.expect(!isPowerful(p));
}

/// A name as account tools make them. One that is only digits could be taken for an id.
pub fn isName(n: []const u8) bool {
    if (n.len == 0 or n.len > max_name) return false;
    var digits = true;
    for (n, 0..) |c, i| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
            '-', '.' => if (i == 0) return false,
            else => return false,
        }
        if (!std.ascii.isDigit(c)) digits = false;
    }
    return !digits;
}

/// An absolute path that is written in the only way it can be.
pub fn isPlainPath(p: []const u8) bool {
    if (p.len < 2 or p[0] != '/') return false;
    var it = std.mem.splitScalar(u8, p[1..], '/');
    while (it.next()) |c| if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    return true;
}

const testing = std.testing;

fn expectBad(text: []const u8, line: usize) !void {
    var p: Parser = .{ .text = text };
    while (p.next()) |_| {}
    errdefer std.debug.print("accepted: {s}\n", .{text});
    try testing.expect(p.problem != null);
    try testing.expectEqual(line, p.problem.?.line);
    // It stays refused.
    try testing.expect(p.next() == null);
}

test "rules" {
    var p: Parser = .{ .text = "# who may do what\n" ++
        "allow alice as root run any\n\n" ++
        "  allow\t:ops as www-data run /usr/bin/systemctl restart nginx  \n" ++
        "allow bob as root run /usr/bin/id\n" ++
        "allow bob as root run /usr/bin/journalctl -u nginx\n" };
    const a = p.next().?;
    try testing.expectEqualStrings("alice", a.who.user);
    try testing.expectEqualStrings("root", a.target);
    try testing.expect(a.covers("/anything", &.{ "at", "all" }));
    const b = p.next().?;
    try testing.expectEqualStrings("ops", b.who.group);
    try testing.expectEqualStrings("www-data", b.target);
    try testing.expectEqual(4, b.line);
    try testing.expect(b.covers("/usr/bin/systemctl", &.{ "restart", "nginx" }));
    for ([_][]const []const u8{ &.{}, &.{"restart"}, &.{ "restart", "nginx", "x" }, &.{ "restart", "ssh" }, &.{"restart nginx"}, &.{ "nginx", "restart" } }) |args|
        try testing.expect(!b.covers("/usr/bin/systemctl", args));
    for ([_][]const u8{ "/usr/bin/systemct", "/usr/bin/systemctl2", "/usr/bin/systemctl/x" }) |x| try testing.expect(!b.covers(x, &.{ "restart", "nginx" }));
    try testing.expect(!b.covers("systemctl", &.{ "restart", "nginx" }));
    const c = p.next().?;
    try testing.expect(c.covers("/usr/bin/id", &.{}));
    try testing.expect(!c.covers("/usr/bin/id", &.{""}));
    try testing.expect(!c.covers("/usr/bin/id", &.{"-u"}));
    const d = p.next().?;
    try testing.expect(d.covers("/usr/bin/journalctl", &.{ "-u", "nginx" }));
    for ([_][]const []const u8{ &.{}, &.{"-u"}, &.{ "-u", "nginx", "" }, &.{ "-u", "nginx", "--root=/tmp" }, &.{ "-u", "nginx", "-u", "nginx" }, &.{ "-u", "ssh" }, &.{"-u nginx"} }) |args|
        try testing.expect(!d.covers("/usr/bin/journalctl", args));
    try testing.expect(p.next() == null);
    try testing.expect(p.problem == null);
}

test "the setting" {
    var p: Parser = .{ .text = "allow alice as root run any\n shared-terminal\twarn \nallow bob as root run any\n" };
    try testing.expect(p.next() != null and !p.shared_terminal_warns);
    try testing.expect(p.next() != null and p.shared_terminal_warns);
    try testing.expect(p.next() == null and p.problem == null);
    for ([_][]const u8{ "shared-terminal\n", "shared-terminal refuse\n", "shared-terminal warn x\n", "shared-terminals warn\n", "Shared-terminal warn\n", "shared-terminal warn" }) |l| try expectBad(l, 1);
    try expectBad("shared-terminal warn\nshared-terminal warn\n", 2);
}

fn many(comptime c: u8) []const u8 {
    const line: [max_line + 1]u8 = @splat(c);
    return &line ++ "\n";
}

test "anything else is refused, with its line" {
    const ok = "allow alice as root run any\n";
    for ([_][]const u8{
        "allow alice as root run any",                "allow alice as root run any\r\n",                           "Allow alice as root run any\n",
        "permit alice as root run any\n",             "allow alice as root run\n",                                 "allow alice as root\n",
        "allow alice run any\n",                      "allow alice as root run any any\n",                         "allow alice as root run ALL\n",
        "allow alice as root run id\n",               "allow alice as root run ./id\n",                            "allow alice as root run /usr/bin/../bin/id\n",
        "allow alice as root run //usr/bin/id\n",     "allow alice as root run /usr/bin/\n",                       "allow alice as root run /\n",
        "allow alice as root run /bin/* \n",          "allow alice as root run /bin/id \"a\"\n",                   "allow alice as root run /bin/id # x\n",
        "allow alice as root run /bin/id \\\n",       "allow alice as root run /bin/id ... x\n",                   "allow alice as root run /bin/id !x\n",
        "allow : as root run any\n",                  "allow :: as root run any\n",                                "allow %wheel as root run any\n",
        "allow 1000 as root run any\n",               "allow alice as 0 run any\n",                                "allow alice as :root run any\n",
        "allow alice, as root run any\n",             "allow -alice as root run any\n",                            "allow alice as root run ...\n",
        "allow alice as root run /bin/id ...\n",      "allow alice as root run /bin/id -a ...\n",                  "allow al\x00ice as root run any\n",
        "deny alice as root run any\n",               "allow\n",                                                   "\xef\xbb\xbfallow alice as root run any\n",
        "allow alice as root run /bin/caf\xc3\xa9\n", "#x\x1b[2J\n",                                               "allow alice as root\nrun any\n",
        "allow alice as root as root run any\n",      "allow aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa as root run any\n", many('x'),
        many('#'),
    }) |l| {
        try expectBad(l, 1);
        var b: [2048]u8 = undefined;
        try expectBad(try std.fmt.bufPrint(&b, ok ++ "\n{s}", .{l}), 3);
        // Nothing after it counts either, if somebody asks again.
        if (l[l.len - 1] == '\n') try expectBad(try std.fmt.bufPrint(&b, "{s}" ++ ok, .{l}), 1);
    }
}
