//! The command guard (spec 07 §1.12) and the read-only "auto-safe"
//! classifier (§1.14). Pure string computation over the argv that will run;
//! identical on every OS. The rule set is a value, never a global.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Verdict = union(enum) {
    allow,
    deny: []const u8,
    needs_approval: []const u8,

    pub fn why(v: Verdict) ?[]const u8 {
        return switch (v) {
            .allow => null,
            .deny => |w| w,
            .needs_approval => |w| w,
        };
    }
};

pub const RuleSet = struct {
    binaries: []const []const u8,
    builtins: []const []const u8,
    prefixes: []const []const []const u8 = &.{},

    fn has(list: []const []const u8, name: []const u8) bool {
        for (list) |x| if (std.mem.eql(u8, plainName(x), plainName(name))) return true;
        return false;
    }
    pub fn builtin(r: RuleSet, name: []const u8) bool {
        return has(r.builtins, name) or has(floor_builtins, name);
    }
    pub fn binary(r: RuleSet, name: []const u8) bool {
        return has(r.binaries, name) or has(floor_binaries, name);
    }
};

pub const default_binaries = [_][]const u8{ "rm", "rmdir", "shred", "srm", "unlink", "dd", "mkfs", "newfs", "hdiutil", "diskutil", "fdisk", "gpt", "parted", "wipefs", "mkswap", "gparted", "format" };
pub const default_builtins = [_][]const u8{ "format-families", "raw-disk-write", "find-destructive", "recursive-perm-structural", "system-power", "fork-bomb", "download-to-shell", "inline-destructive", "git-history" };
const floor_binaries = &[_][]const u8{ "rm", "rmdir", "shred", "srm", "dd", "mkfs", "newfs", "fdisk", "gpt", "parted", "wipefs", "mkswap" };
const floor_builtins = &[_][]const u8{ "format-families", "raw-disk-write", "fork-bomb", "find-destructive", "download-to-shell" };

pub const defaults: RuleSet = .{ .binaries = &default_binaries, .builtins = &default_builtins };

/// Zigix's own git and make, whose names are not the usual one with a z.
pub const zigix_names = [_][2][]const u8{ .{ "git", "zigit" }, .{ "make", "zmake" } };

/// Programs that the guard has rules for, which Zigix also has with a z in front.
const z_named = [_][]const u8{ "rm", "rmdir", "shred", "unlink", "dd", "mkfs", "fdisk", "find", "awk", "curl", "tee", "cp", "mv", "chmod", "chown", "reboot", "poweroff", "halt", "shutdown", "nohup", "time", "nice", "xargs", "stdbuf", "env", "timeout", "sudo" };

/// The usual name of a program of Zigix: `git` for `zigit`, `rm` for `zrm`. Every rule about a program goes by this
/// name, or its other one would be a way around the rule.
pub fn plainName(name: []const u8) []const u8 {
    for (zigix_names) |n| if (std.mem.eql(u8, name, n[1])) return n[0];
    if (name.len > 1 and name[0] == 'z') for (z_named) |n| if (std.mem.eql(u8, name[1..], n)) return n;
    return name;
}

fn baseLower(arena: Allocator, w: []const u8) []const u8 {
    const b = if (std.mem.lastIndexOfScalar(u8, w, '/')) |i| w[i + 1 ..] else w;
    return plainName(std.ascii.allocLowerString(arena, b) catch b);
}

fn isAssignment(w: []const u8) bool {
    return std.mem.indexOfScalar(u8, w, '=') != null and !std.mem.startsWith(u8, w, "-");
}

const Wrapper = struct { name: []const u8, valued: []const []const u8 };
const wrappers = [_]Wrapper{
    .{ .name = "sudo", .valued = &.{ "-u", "-g", "-h", "-p", "-C", "-D", "-r", "-t", "-T", "-U", "--user", "--group", "--host", "--prompt", "--close-from", "--chdir", "--role", "--type", "--command-timeout", "--other-user" } },
    .{ .name = "doas", .valued = &.{ "-u", "-C" } },
    .{ .name = "nohup", .valued = &.{} },
    .{ .name = "command", .valued = &.{} },
    .{ .name = "setsid", .valued = &.{} },
    .{ .name = "time", .valued = &.{ "-f", "-o", "--format", "--output" } },
    .{ .name = "nice", .valued = &.{ "-n", "--adjustment" } },
    .{ .name = "exec", .valued = &.{"-a"} },
    .{ .name = "xargs", .valued = &.{ "-I", "-L", "-n", "-P", "-s", "-d", "-E", "-a", "--arg-file", "--delimiter", "--max-lines", "--max-args", "--max-procs", "--max-chars", "--process-slot-var" } },
    .{ .name = "caffeinate", .valued = &.{ "-t", "-w" } },
    .{ .name = "stdbuf", .valued = &.{ "-i", "-o", "-e", "--input", "--output", "--error" } },
    .{ .name = "ionice", .valued = &.{ "-c", "-n", "-p", "-P", "-u", "--class", "--classdata", "--pid", "--pgid", "--uid" } },
    .{ .name = "env", .valued = &.{ "-u", "-C", "-P", "--unset", "--chdir" } },
    .{ .name = "timeout", .valued = &.{ "-s", "-k", "--signal", "--kill-after" } },
    .{ .name = "gtimeout", .valued = &.{ "-s", "-k", "--signal", "--kill-after" } },
};

fn wrapperFor(name: []const u8) ?Wrapper {
    for (wrappers) |w| if (std.mem.eql(u8, w.name, name)) return w;
    return null;
}

fn inList(list: []const []const u8, w: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

const Reading = struct { name: []const u8, index: usize };

const Parsed = struct {
    readings: []Reading,
    /// Index of the effective command word, or null.
    effective: ?usize,
    words: []const []const u8,
};

/// Walk wrappers to the effective command (spec 07 §1.12.2).
fn readSegment(arena: Allocator, words_in: []const []const u8) !Parsed {
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(arena, words_in);
    var readings: std.ArrayList(Reading) = .empty;
    var i: usize = 0;
    var effective: ?usize = null;
    while (i < words.items.len) {
        const w = words.items[i];
        if (isAssignment(w)) {
            i += 1;
            continue;
        }
        const name = baseLower(arena, w);
        try readings.append(arena, .{ .name = name, .index = i });
        const wr = wrapperFor(name) orelse {
            effective = i;
            break;
        };
        i += 1;
        // skip the wrapper's own options
        while (i < words.items.len) {
            const o = words.items[i];
            if (std.mem.eql(u8, name, "env")) {
                if (isAssignment(o) or std.mem.eql(u8, o, "-")) {
                    i += 1;
                    continue;
                }
                const split: ?[]const u8 = if (std.mem.eql(u8, o, "-S") or std.mem.eql(u8, o, "--split-string"))
                    (if (i + 1 < words.items.len) words.items[i + 1] else null)
                else if (std.mem.startsWith(u8, o, "--split-string="))
                    o["--split-string=".len..]
                else if (std.mem.startsWith(u8, o, "-S") and o.len > 2)
                    o[2..]
                else
                    null;
                if (split) |line| {
                    const consumed: usize = if (std.mem.eql(u8, o, "-S") or std.mem.eql(u8, o, "--split-string")) 2 else 1;
                    var repl: std.ArrayList([]const u8) = .empty;
                    var it = std.mem.tokenizeAny(u8, line, " \t\n");
                    while (it.next()) |x| try repl.append(arena, x);
                    try words.replaceRange(arena, i, consumed, repl.items);
                    break;
                }
            }
            if (std.mem.eql(u8, o, "--")) {
                i += 1;
                break;
            }
            if (!std.mem.startsWith(u8, o, "-") or std.mem.eql(u8, o, "-")) break;
            if (std.mem.startsWith(u8, o, "--")) {
                i += if (std.mem.indexOfScalar(u8, o, '=') == null and inList(wr.valued, o)) 2 else 1;
                continue;
            }
            // short cluster: takes the next word when its first listed value letter is last
            var takes = false;
            for (o[1..], 1..) |ch, k| {
                var flag = [2]u8{ '-', ch };
                if (inList(wr.valued, &flag)) {
                    takes = k == o.len - 1;
                    break;
                }
            }
            i += if (takes) 2 else 1;
        }
        if (std.mem.eql(u8, name, "timeout") or std.mem.eql(u8, name, "gtimeout")) i += 1;
    }
    return .{ .readings = try readings.toOwnedSlice(arena), .effective = effective, .words = try words.toOwnedSlice(arena) };
}

const Ctx = struct {
    arena: Allocator,
    home: ?[]const u8,
    rules: RuleSet,
};

fn deny(c: Ctx, comptime fmt: []const u8, args: anytype) Verdict {
    return .{ .deny = std.fmt.allocPrint(c.arena, fmt, args) catch "refused" };
}
fn needs(c: Ctx, comptime fmt: []const u8, args: anytype) Verdict {
    return .{ .needs_approval = std.fmt.allocPrint(c.arena, fmt, args) catch "needs approval" };
}

fn prefixMatch(entry: []const []const u8, readings: []const Reading, words: []const []const u8, arena: Allocator) bool {
    if (entry.len == 0) return false;
    for (readings) |r| {
        if (!std.mem.eql(u8, r.name, baseLower(arena, entry[0]))) continue;
        var k: usize = 1;
        for (words[r.index + 1 ..]) |w| {
            if (k < entry.len and std.mem.eql(u8, w, entry[k])) k += 1;
        }
        if (k == entry.len) return true;
    }
    return false;
}

fn entryText(arena: Allocator, entry: []const []const u8) []const u8 {
    return std.mem.join(arena, " ", entry) catch "";
}

const Interp = struct { names: []const []const u8, flags: []const []const u8, values: []const u8 };
const interps = [_]Interp{
    .{ .names = &.{ "python", "python3" }, .flags = &.{"-c"}, .values = "WXm" },
    .{ .names = &.{"python2"}, .flags = &.{"-c"}, .values = "QWXm" },
    .{ .names = &.{"node"}, .flags = &.{ "-e", "--eval", "-p", "--print", "-pe" }, .values = "Cr" },
    .{ .names = &.{"bun"}, .flags = &.{ "-e", "--eval" }, .values = "r" },
    .{ .names = &.{"ruby"}, .flags = &.{"-e"}, .values = "CEFIKr" },
    .{ .names = &.{"perl"}, .flags = &.{ "-e", "-E" }, .values = "FIMm" },
    .{ .names = &.{"php"}, .flags = &.{ "-r", "-B", "-R", "-E" }, .values = "FScdftz" },
    // zig-lens-ignore: SHELL-CHILD the guard's table of shells whose -c line it screens; nothing is spawned
    .{ .names = &.{ "bash", "sh", "zsh", "dash", "ksh" }, .flags = &.{"-c"}, .values = "Oo" },
    .{ .names = &.{"fish"}, .flags = &.{"-c"}, .values = "" },
    .{ .names = &.{"osascript"}, .flags = &.{"-e"}, .values = "ls" },
    .{ .names = &.{"deno"}, .flags = &.{}, .values = "" },
};

fn interpFor(name: []const u8) ?Interp {
    for (interps) |it| if (inList(it.names, name)) return it;
    return null;
}

fn isShell(name: []const u8) bool {
    return inList(&.{ "bash", "sh", "zsh", "dash", "ksh", "fish" }, name);
}

fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and ((s[0] == '"' and s[s.len - 1] == '"') or (s[0] == '\'' and s[s.len - 1] == '\''))) return s[1 .. s.len - 1];
    return s;
}

const Program = struct { flag: []const u8, text: []const u8 };

/// Inline programs an interpreter is given on its line (spec 07 §1.12.4).
fn inlinePrograms(arena: Allocator, name: []const u8, args: []const []const u8) ![]Program {
    var out: std.ArrayList(Program) = .empty;
    const it = interpFor(name) orelse return out.toOwnedSlice(arena);
    if (std.mem.eql(u8, name, "deno")) {
        if (args.len >= 2 and std.mem.eql(u8, args[0], "eval")) try out.append(arena, .{ .flag = "eval", .text = stripQuotes(args[1]) });
        return out.toOwnedSlice(arena);
    }
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (inList(it.flags, a)) {
            if (i + 1 < args.len) {
                try out.append(arena, .{ .flag = a, .text = stripQuotes(args[i + 1]) });
                i += 1;
            }
            continue;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            if (std.mem.indexOfScalar(u8, a, '=')) |eq| if (inList(it.flags, a[0..eq])) {
                try out.append(arena, .{ .flag = a[0..eq], .text = stripQuotes(a[eq + 1 ..]) });
            };
            continue;
        }
        if (a.len < 2 or a[0] != '-') continue;
        // attached (-cprog) or closing a cluster (-Ic prog); stops at a value letter
        var k: usize = 1;
        while (k < a.len) : (k += 1) {
            var flag = [2]u8{ '-', a[k] };
            if (inList(it.flags, &flag)) {
                const f = try arena.dupe(u8, &flag);
                if (k + 1 < a.len) {
                    try out.append(arena, .{ .flag = f, .text = stripQuotes(a[k + 1 ..]) });
                } else if (i + 1 < args.len) {
                    try out.append(arena, .{ .flag = f, .text = stripQuotes(args[i + 1]) });
                    i += 1;
                }
                break;
            }
            if (std.mem.indexOfScalar(u8, it.values, a[k]) != null) break;
        }
    }
    return out.toOwnedSlice(arena);
}

fn pieces(arena: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n;|&()`\"',[]{}=");
    while (it.next()) |p| try out.append(arena, p);
    return out.toOwnedSlice(arena);
}

/// The two inline-program peeks: a blocked binary or an operator prefix.
fn peek(c: Ctx, cmd: []const u8, text: []const u8, comptime invoke_fmt: []const u8, comptime names_fmt: []const u8) !?Verdict {
    if (!c.rules.builtin("inline-destructive")) return null;
    const ps = try pieces(c.arena, text);
    for (ps) |p| {
        const b = baseLower(c.arena, p);
        if (c.rules.binary(b) or (c.rules.builtin("format-families") and (std.mem.startsWith(u8, b, "mkfs.") or std.mem.startsWith(u8, b, "newfs_")))) {
            return deny(c, invoke_fmt, .{ cmd, b });
        }
    }
    for (c.rules.prefixes) |entry| {
        if (entry.len == 0) continue;
        for (ps, 0..) |p, i| {
            if (!std.mem.eql(u8, baseLower(c.arena, p), baseLower(c.arena, entry[0]))) continue;
            var k: usize = 1;
            for (ps[i + 1 ..]) |w| if (k < entry.len and std.mem.eql(u8, w, entry[k])) {
                k += 1;
            };
            if (k == entry.len) return deny(c, names_fmt, .{ cmd, entryText(c.arena, entry) });
        }
    }
    return null;
}

fn isStructural(c: Ctx, w_in: []const u8) bool {
    var w = w_in;
    if (w.len > 1 and w[w.len - 1] == '/') w = w[0 .. w.len - 1];
    const eql = std.mem.eql;
    for ([_][]const u8{ "/", "~", "/*", "~/*", "/Users", "/home", "/etc", "/var", "/usr", "/bin", "/sbin", "/System", "/Library", "/Applications" }) |s| if (eql(u8, w, s)) return true;
    if (eql(u8, w, ".git") or std.mem.endsWith(u8, w, "/.git")) return true;
    if (c.home) |h| {
        var x = w;
        var buf: [4096]u8 = undefined;
        if (std.mem.startsWith(u8, w, "~/")) x = std.fmt.bufPrint(&buf, "{s}{s}", .{ h, w[1..] }) catch w;
        if (eql(u8, x, h)) return true;
        if (std.mem.startsWith(u8, x, h) and x.len > h.len + 1 and x[h.len] == '/' and std.mem.indexOfScalar(u8, x[h.len + 1 ..], '/') == null) return true;
    }
    return false;
}

const git_inert = [_][]const u8{ "user.name", "user.email", "core.quotepath", "core.autocrlf", "core.safecrlf", "core.filemode", "core.ignorecase", "core.abbrev", "init.defaultbranch", "pull.rebase", "pull.ff", "merge.ff", "push.default", "fetch.prune", "column.ui" };

fn cluster(w: []const u8, letter: u8) bool {
    if (w.len < 2 or w[0] != '-' or w[1] == '-') return false;
    for (w[1..]) |ch| if (!std.ascii.isAlphabetic(ch)) return false;
    return std.mem.indexOfScalar(u8, w[1..], letter) != null;
}

/// What writes to a repository's history or sends it somewhere: nothing is lost by it, but it is a person's to decide.
const git_history = [_][2][]const u8{
    .{ "commit", "git commit records changes in the history" },
    .{ "merge", "git merge adds to the history" },
    .{ "pull", "git pull merges what others published" },
    .{ "rebase", "git rebase rewrites commits" },
    .{ "cherry-pick", "git cherry-pick adds to the history" },
    .{ "revert", "git revert adds to the history" },
    .{ "am", "git am adds to the history" },
    .{ "push", "git push publishes commits" },
};

/// Whether a reason for approval is about the history, and not about something that could be destroyed.
pub fn isHistory(why: []const u8) bool {
    for (git_history) |h| if (std.mem.eql(u8, h[1], why)) return true;
    return false;
}

/// The setting that `git config` with these arguments writes, or null if it only reads or removes.
fn configWritten(args: []const []const u8) ?[]const u8 {
    var words: [2][]const u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (n == 0 and inList(&.{ "--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l", "--unset", "--unset-all", "--remove-section", "get", "list", "unset" }, a)) return null;
        if (n == 0 and inList(&.{ "--edit", "-e", "edit" }, a)) return "--edit";
        if (n == 0 and inList(&.{ "-f", "--file", "--blob", "--type", "--default", "--comment" }, a)) {
            i += 1;
            continue;
        }
        if (n == 0 and (std.mem.startsWith(u8, a, "-") or std.mem.eql(u8, a, "set"))) continue;
        words[n] = a;
        n += 1;
        if (n == 2) return words[0];
    }
    return null;
}

fn inertSetting(c: Ctx, name: []const u8) bool {
    const key = std.ascii.allocLowerString(c.arena, name) catch return false;
    return inList(&git_inert, key) or std.mem.startsWith(u8, key, "color.") or std.mem.startsWith(u8, key, "advice.") or std.mem.startsWith(u8, key, "i18n.");
}

fn evalGit(c: Ctx, args: []const []const u8) Verdict {
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.startsWith(u8, a, "--config-env")) return needs(c, "`git {s}` sets config from the environment — run it only behind a fresh approval", .{a});
        if (std.mem.eql(u8, a, "-c") or std.mem.startsWith(u8, a, "-c")) {
            var kv: []const u8 = "";
            if (std.mem.eql(u8, a, "-c")) {
                if (i + 1 < args.len) kv = args[i + 1];
                i += 1;
            } else if (std.mem.startsWith(u8, a, "-c=")) kv = a[3..] else kv = a[2..];
            if (!inertSetting(c, if (std.mem.indexOfScalar(u8, kv, '=')) |e| kv[0..e] else kv)) return needs(c, "`git -c {s}` sets config that can make git launch a program — run it only behind a fresh approval", .{kv});
            continue;
        }
        if (inList(&.{ "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix" }, a)) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "-")) continue;
        break;
    }
    if (i >= args.len) return .allow;
    const sub = args[i];
    const rest = args[i + 1 ..];
    const eql = std.mem.eql;
    const hasW = struct {
        fn f(r: []const []const u8, words: []const []const u8) bool {
            for (r) |x| if (inList(words, x)) return true;
            return false;
        }
    }.f;
    if (eql(u8, sub, "push")) {
        for (rest) |w| {
            if (inList(&.{ "--force", "--force-with-lease", "--force-if-includes", "--mirror", "-f", "--delete", "-d" }, w) or cluster(w, 'f') or
                std.mem.startsWith(u8, w, "--force") or (w.len > 1 and (w[0] == '+' or w[0] == ':')))
                return needs(c, "git push force/delete rewrites published history", .{});
        }
    } else if (eql(u8, sub, "reset")) {
        if (hasW(rest, &.{ "--hard", "--merge", "--keep" })) return needs(c, "git reset --hard/--merge/--keep discards working-tree changes", .{});
    } else if (eql(u8, sub, "checkout")) {
        if (!hasW(rest, &.{"-b"}) or hasW(rest, &.{ "-f", "--force" })) return needs(c, "git checkout moves/overwrites working-tree state (branch creation via -b is the allowed form)", .{});
    } else if (eql(u8, sub, "switch")) {
        if (!hasW(rest, &.{ "-c", "--create" }) or hasW(rest, &.{ "-f", "--force", "--discard-changes" })) return needs(c, "git switch changes working-tree state (branch creation via -c is the allowed form)", .{});
    } else if (eql(u8, sub, "restore")) {
        if (!hasW(rest, &.{"--staged"}) or hasW(rest, &.{"--worktree"})) return needs(c, "git restore discards working-tree changes", .{});
    } else if (eql(u8, sub, "clean")) {
        for (rest) |w| if (eql(u8, w, "--force") or cluster(w, 'f')) return needs(c, "git clean deletes untracked files", .{});
    } else if (eql(u8, sub, "branch")) {
        if (hasW(rest, &.{"-D"}) or (hasW(rest, &.{"-d"}) and hasW(rest, &.{"--force"}))) return needs(c, "git branch -D force-deletes a branch (may drop unmerged commits)", .{});
    } else if (eql(u8, sub, "stash")) {
        if (rest.len == 0 or !(eql(u8, rest[0], "list") or eql(u8, rest[0], "show"))) return needs(c, "git stash rewrites the working tree (and sweeps up other writers' edits in a shared checkout) — commit, or use a worktree", .{});
    } else if (eql(u8, sub, "filter-branch")) {
        return needs(c, "git filter-branch rewrites history", .{});
    } else if (eql(u8, sub, "config")) {
        if (configWritten(rest)) |key| if (!inertSetting(c, key)) return needs(c, "`git config {s}` keeps a setting that can make git launch a program", .{key});
    }
    if (c.rules.builtin("git-history")) for (git_history) |h| if (eql(u8, sub, h[0])) return needs(c, "{s}", .{h[1]});
    return .allow;
}

/// Commands `find -exec` / `fd -x` / `rg --pre` launch, each with its flag.
const Launched = struct { flag: []const u8, argv: []const []const u8 };

fn launched(arena: Allocator, cmd: []const u8, args: []const []const u8) ![]Launched {
    var out: std.ArrayList(Launched) = .empty;
    const eql = std.mem.eql;
    if (eql(u8, cmd, "find")) {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (!inList(&.{ "-exec", "-execdir", "-ok", "-okdir" }, args[i])) continue;
            const start = i + 1;
            var j = start;
            while (j < args.len) : (j += 1) {
                if (eql(u8, args[j], ";") or eql(u8, args[j], "\\;")) break;
                if (eql(u8, args[j], "+") and j > start and eql(u8, args[j - 1], "{}")) break;
            }
            if (j > start) try out.append(arena, .{ .flag = args[i], .argv = args[start..j] });
            i = j;
        }
    } else if (eql(u8, cmd, "fd")) {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            var flag: ?[]const u8 = null;
            var first: ?[]const u8 = null;
            if (inList(&.{ "-x", "-X", "--exec", "--exec-batch" }, a)) {
                flag = a;
            } else if (std.mem.startsWith(u8, a, "--exec=") or std.mem.startsWith(u8, a, "--exec-batch=")) {
                const e = std.mem.indexOfScalar(u8, a, '=').?;
                flag = a[0..e];
                first = a[e + 1 ..];
            } else if (a.len > 1 and a[0] == '-' and a[1] != '-') {
                var k: usize = 1;
                while (k < a.len) : (k += 1) {
                    if (a[k] == 'x' or a[k] == 'X') {
                        flag = if (a[k] == 'x') "-x" else "-X";
                        if (k + 1 < a.len) first = a[k + 1 ..];
                        break;
                    }
                    if (std.mem.indexOfScalar(u8, "CEScdejot", a[k]) != null) break;
                }
            }
            const f = flag orelse continue;
            var argv: std.ArrayList([]const u8) = .empty;
            if (first) |x| try argv.append(arena, x);
            var j = i + 1;
            while (j < args.len and !eql(u8, args[j], ";")) : (j += 1) try argv.append(arena, args[j]);
            if (argv.items.len > 0) try out.append(arena, .{ .flag = f, .argv = try argv.toOwnedSlice(arena) });
            i = j;
        }
    } else if (eql(u8, cmd, "rg")) {
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (eql(u8, args[i], "--pre") and i + 1 < args.len) {
                try out.append(arena, .{ .flag = "--pre", .argv = args[i + 1 .. i + 2] });
                i += 1;
            } else if (std.mem.startsWith(u8, args[i], "--pre=")) {
                const one = try arena.alloc([]const u8, 1);
                one[0] = args[i]["--pre=".len..];
                try out.append(arena, .{ .flag = "--pre", .argv = one });
            }
        }
    }
    return out.toOwnedSlice(arena);
}

fn evalSegment(c: Ctx, words: []const []const u8, depth: u32) anyerror!Verdict {
    if (depth > 8) return deny(c, "commands nested more than 8 deep (a shell or launcher running another) cannot be screened", .{});
    const p = try readSegment(c.arena, words);
    for (p.readings) |r| {
        if (c.rules.binary(r.name) or (c.rules.builtin("format-families") and (std.mem.startsWith(u8, r.name, "mkfs.") or std.mem.startsWith(u8, r.name, "newfs_"))))
            return deny(c, "`{s}` is a destructive/irreversible command (use `trash` for recoverable deletion)", .{r.name});
    }
    for (c.rules.prefixes) |entry| if (prefixMatch(entry, p.readings, p.words, c.arena))
        return deny(c, "`{s}` is on the operator's list of refused commands", .{entryText(c.arena, entry)});
    const ei = p.effective orelse return .allow;
    const cmd = baseLower(c.arena, p.words[ei]);
    const args = p.words[ei + 1 ..];
    const eql = std.mem.eql;
    if (c.rules.builtin("raw-disk-write") and inList(&.{ "tee", "cp", "mv" }, cmd)) {
        for (args) |a| for ([_][]const u8{ "/dev/disk", "/dev/rdisk", "/dev/sd", "/dev/nvme" }) |d| if (std.mem.startsWith(u8, a, d))
            return deny(c, "`{s}` writing to a raw disk device destroys the volume", .{cmd});
    }
    if (c.rules.builtin("find-destructive") and eql(u8, cmd, "find") and inList(args, "-delete"))
        return deny(c, "`find … -delete` bulk-deletes every matched path", .{});
    const ls = try launched(c.arena, cmd, args);
    if (ls.len > 0) {
        var first_needs: ?[]const u8 = null;
        for (ls) |l| {
            const v = try evalSegment(c, l.argv, depth + 1);
            const x = l.argv[0];
            const xb = if (std.mem.lastIndexOfScalar(u8, x, '/')) |k| x[k + 1 ..] else x;
            switch (v) {
                .deny => |why| return deny(c, "`{s} … {s} {s}` runs a refused command over every match: {s}", .{ cmd, l.flag, xb, why }),
                .needs_approval => |why| if (first_needs == null) {
                    first_needs = why;
                },
                .allow => if (first_needs == null) {
                    first_needs = try std.fmt.allocPrint(c.arena, "`{s} … {s} {s}` runs `{s}` over every match, on paths produced while it runs — they are not on this line to screen", .{ cmd, l.flag, xb, xb });
                },
            }
        }
        return .{ .needs_approval = first_needs.? };
    }
    if (c.rules.builtin("recursive-perm-structural") and (eql(u8, cmd, "chmod") or eql(u8, cmd, "chown"))) {
        var rec = false;
        for (args) |a| if (eql(u8, a, "-R") or eql(u8, a, "--recursive") or cluster(a, 'R')) {
            rec = true;
        };
        if (rec) for (args) |a| if (isStructural(c, a))
            return deny(c, "recursive {s} targeting a structural path (home / a home child / root / .git)", .{cmd});
    }
    if (c.rules.builtin("system-power") and inList(&.{ "shutdown", "reboot", "halt", "poweroff" }, cmd))
        return deny(c, "system shutdown/reboot", .{});
    const progs = try inlinePrograms(c.arena, cmd, args);
    if (isShell(cmd)) for (progs) |pr| {
        const v = try evalLine(c, pr.text, depth + 1);
        if (v == .deny) return deny(c, "`{s} {s}` runs a refused command: {s}", .{ cmd, pr.flag, v.deny });
    };
    if (progs.len > 0) {
        var joined: std.ArrayList(u8) = .empty;
        for (progs, 0..) |pr, i| {
            if (i > 0) try joined.append(c.arena, ' ');
            try joined.appendSlice(c.arena, pr.text);
        }
        if (try peek(c, cmd, joined.items, "`{s}` runs an inline program that invokes `{s}` — a destructive command", "`{s}` runs an inline program that names `{s}` — on the operator's list of refused commands")) |v| return v;
        return needs(c, "inline code via `{s}` can't be statically screened — run it only behind a fresh approval", .{cmd});
    }
    if (eql(u8, cmd, "awk") or eql(u8, cmd, "gawk")) {
        var texts: std.ArrayList(u8) = .empty;
        var has_f = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if ((eql(u8, args[i], "-e") or eql(u8, args[i], "--source")) and i + 1 < args.len) {
                try texts.appendSlice(c.arena, args[i + 1]);
                try texts.append(c.arena, ' ');
                i += 1;
            } else if (eql(u8, args[i], "-f")) has_f = true;
        }
        if (texts.items.len == 0 and !has_f) for (args) |a| if (!std.mem.startsWith(u8, a, "-")) {
            try texts.appendSlice(c.arena, a);
            break;
        };
        const t = texts.items;
        if (std.mem.indexOf(u8, t, "system(") != null or singlePipe(t)) {
            if (try peek(c, cmd, t, "`{s}` runs a program that invokes `{s}` — a destructive command", "`{s}` runs a program that names `{s}` — on the operator's list of refused commands")) |v| return v;
            return needs(c, "`{s}` program invokes a shell command (`system` or `|`) — run it only behind a fresh approval", .{cmd});
        }
    }
    if (eql(u8, cmd, "git")) return evalGit(c, args);
    return .allow;
}

fn singlePipe(t: []const u8) bool {
    var q: u8 = 0;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        const ch = t[i];
        if (q != 0) {
            if (ch == q) q = 0;
            continue;
        }
        if (ch == '"' or ch == '\'') {
            q = ch;
            continue;
        }
        if (ch == '|') {
            if (i + 1 < t.len and t[i + 1] == '|') {
                i += 1;
                continue;
            }
            return true;
        }
    }
    return false;
}

/// Split a command line into segments of words with the guard's tokenizer.
pub fn tokenize(arena: Allocator, line: []const u8) ![]const []const []const u8 {
    var segs: std.ArrayList([]const []const u8) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    const flushWord = struct {
        fn f(a: Allocator, w: *std.ArrayList([]const u8), c: *std.ArrayList(u8), iw: *bool) !void {
            if (iw.*) try w.append(a, try c.toOwnedSlice(a));
            c.* = .empty;
            iw.* = false;
        }
    }.f;
    const flushSeg = struct {
        fn f(a: Allocator, s: *std.ArrayList([]const []const u8), w: *std.ArrayList([]const u8)) !void {
            if (w.items.len > 0) try s.append(a, try w.toOwnedSlice(a));
            w.* = .empty;
        }
    }.f;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        switch (ch) {
            '\'', '`' => {
                in_word = true;
                const end = std.mem.indexOfScalarPos(u8, line, i + 1, ch) orelse line.len;
                try cur.appendSlice(arena, line[i + 1 .. end]);
                i = end;
            },
            '"' => {
                in_word = true;
                i += 1;
                while (i < line.len and line[i] != '"') : (i += 1) {
                    if (line[i] == '\\' and i + 1 < line.len) i += 1;
                    try cur.append(arena, line[i]);
                }
            },
            '\\' => {
                in_word = true;
                if (i + 1 < line.len) {
                    i += 1;
                    try cur.append(arena, line[i]);
                }
            },
            ';', '\n', '|', '&' => {
                try flushWord(arena, &words, &cur, &in_word);
                try flushSeg(arena, &segs, &words);
                if ((ch == '&' or ch == '|') and i + 1 < line.len and line[i + 1] == ch) i += 1;
            },
            ' ', '\t', '\r' => try flushWord(arena, &words, &cur, &in_word),
            '$' => {
                if (i + 1 < line.len and line[i + 1] == '(') {
                    try flushWord(arena, &words, &cur, &in_word);
                    try flushSeg(arena, &segs, &words);
                    i += 1;
                } else {
                    in_word = true;
                    try cur.append(arena, ch);
                }
            },
            else => {
                in_word = true;
                try cur.append(arena, ch);
            },
        }
    }
    try flushWord(arena, &words, &cur, &in_word);
    try flushSeg(arena, &segs, &words);
    return segs.toOwnedSlice(arena);
}

/// A function that pipes itself into a backgrounded copy of itself and is
/// then called: `N(){N|N&};N` for any name N (whitespace already removed).
fn selfPipingFunction(s: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, s, from, "(){")) |at| : (from = at + 1) {
        var b = at;
        while (b > 0 and std.mem.indexOfScalar(u8, ";&|(){}", s[b - 1]) == null) b -= 1;
        const name = s[b..at];
        if (name.len == 0) continue;
        var i = at + 3;
        for ([_][]const u8{ name, "|", name, "&" }) |want| {
            if (!std.mem.startsWith(u8, s[i..], want)) break;
            i += want.len;
        } else {
            if (i < s.len and s[i] == ';') i += 1;
            if (i >= s.len or s[i] != '}') continue;
            i += 1;
            if (i < s.len and s[i] == ';') i += 1;
            if (std.mem.startsWith(u8, s[i..], name)) return true;
        }
    }
    return false;
}

fn wholeLine(c: Ctx, line: []const u8) ?Verdict {
    var buf: std.ArrayList(u8) = .empty;
    for (line) |ch| if (!std.ascii.isWhitespace(ch)) buf.append(c.arena, ch) catch {};
    const s = buf.items;
    if (c.rules.builtin("fork-bomb") and selfPipingFunction(s)) return deny(c, "fork bomb", .{});
    if (c.rules.builtin("raw-disk-write")) for ([_][]const u8{ ">/dev/disk", ">/dev/rdisk", ">/dev/sd", ">/dev/nvme" }) |d| if (std.mem.indexOf(u8, s, d) != null)
        return deny(c, "redirect onto a raw disk device", .{});
    return null;
}

fn evalLine(c: Ctx, line: []const u8, depth: u32) anyerror!Verdict {
    if (wholeLine(c, line)) |v| return v;
    return evalSegments(c, try tokenize(c.arena, line), depth);
}

fn evalSegments(c: Ctx, segs: []const []const []const u8, depth: u32) anyerror!Verdict {
    var first_needs: ?Verdict = null;
    for (segs, 0..) |seg, i| {
        const v = try evalSegment(c, seg, depth);
        switch (v) {
            .deny => return v,
            .needs_approval => if (first_needs == null) {
                first_needs = v;
            },
            .allow => {},
        }
        if (i + 1 < segs.len) {
            const a = try readSegment(c.arena, seg);
            const b = try readSegment(c.arena, segs[i + 1]);
            const ea = if (a.effective) |x| baseLower(c.arena, a.words[x]) else null;
            const eb = if (b.effective) |x| baseLower(c.arena, b.words[x]) else null;
            if (ea != null and eb != null and c.rules.builtin("download-to-shell") and
                (std.mem.eql(u8, ea.?, "curl") or std.mem.eql(u8, ea.?, "wget")) and inList(&.{ "sh", "bash", "zsh", "dash" }, eb.?))
                return deny(c, "piping a download straight into a shell", .{});
            if (eb) |next| if (interpFor(next) != null) {
                const rest = b.words[b.effective.? + 1 ..];
                var names_program = (try inlinePrograms(c.arena, next, rest)).len > 0;
                if (!names_program) for (rest) |w| if (!std.mem.startsWith(u8, w, "-")) {
                    names_program = true;
                };
                if (!names_program and first_needs == null) {
                    first_needs = needs(c, "`{s}` runs a program piped in from `{s}` — it is built while the command runs, is nowhere on this line, and cannot be screened at all", .{ next, ea orelse "the previous command" });
                }
            };
        }
    }
    return first_needs orelse .allow;
}

/// The verdict for the argv stages v1 runs (a pipeline is several stages).
pub fn evaluate(arena: Allocator, stages: []const []const []const u8, display: []const u8, home: ?[]const u8, rules: RuleSet) !Verdict {
    const c: Ctx = .{ .arena = arena, .home = home, .rules = rules };
    if (wholeLine(c, display)) |v| return v;
    return evalSegments(c, stages, 0);
}

/// Scripts an interpreter runs by name (for the card label only).
pub fn namedScripts(arena: Allocator, stages: []const []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (stages) |seg| {
        const p = try readSegment(arena, seg);
        const ei = p.effective orelse continue;
        const cmd = baseLower(arena, p.words[ei]);
        if (interpFor(cmd) == null) continue;
        const args = p.words[ei + 1 ..];
        if ((try inlinePrograms(arena, cmd, args)).len > 0) continue;
        for (args) |a| if (!std.mem.eql(u8, a, "-") and !std.mem.startsWith(u8, a, "-")) {
            try out.append(arena, stripQuotes(a));
            break;
        };
    }
    return out.toOwnedSlice(arena);
}

// ------------------------------------------------------------------ auto-safe

const plain_safe = [_][]const u8{ "cat", "head", "tail", "wc", "stat", "md5", "shasum", "sha256sum", "strings", "cksum", "ls", "du", "df", "pwd", "basename", "dirname", "realpath", "readlink", "grep", "egrep", "fgrep", "whoami", "uname", "uptime", "which", "type", "id", "groups", "last", "w", "who", "vm_stat", "sw_vers", "system_profiler", "lsof", "printenv", "netstat", "echo", "printf", "cut", "tr", "comm", "paste", "column", "diff", "cmp", "jq", "zipinfo", "true", "false" };
const version_probe = [_][]const u8{ "node", "python", "python3", "ruby", "swift", "go", "cargo", "zig", "rustc", "gcc", "clang", "npm", "yarn", "pnpm", "pip", "pip3", "brew", "docker", "kubectl", "java", "xcodebuild", "git" };

/// Whether a path operand lies inside the read fence.
pub const Fence = struct {
    ctx: ?*anyopaque = null,
    inside: ?*const fn (ctx: ?*anyopaque, operand: []const u8) bool = null,

    fn ok(f: Fence, w: []const u8) bool {
        if (std.mem.eql(u8, w, "/dev/null")) return true;
        if (f.inside) |g| return g(f.ctx, w);
        if (w.len > 0 and (w[0] == '/' or w[0] == '~')) return false;
        var it = std.mem.splitScalar(u8, w, '/');
        while (it.next()) |comp| if (std.mem.eql(u8, comp, "..")) return false;
        return true;
    }
};

fn allClusterNo(args: []const []const u8, letter: u8) bool {
    for (args) |a| if (cluster(a, letter)) return false;
    return true;
}

fn safeCommand(cmd: []const u8, args: []const []const u8) bool {
    const eql = std.mem.eql;
    if (inList(&plain_safe, cmd)) return true;
    if (inList(&version_probe, cmd) and args.len == 1 and inList(&.{ "--version", "-V", "version" }, args[0])) return true;
    if (inList(&.{ "npm", "yarn", "pnpm", "pip", "pip3", "cargo", "brew" }, cmd) and args.len > 0 and inList(&.{ "list", "ls", "info", "show", "outdated", "doctor" }, args[0])) {
        const flags = [_][]const u8{ "--json", "--long", "-l", "--all", "-a", "--global", "-g", "--parseable", "--prod", "--dev", "-v", "--verbose", "--outdated", "--versions", "--installed", "--depth" };
        for (args[1..]) |a| {
            if (std.mem.startsWith(u8, a, "-")) {
                const name = if (std.mem.indexOfScalar(u8, a, '=')) |e| a[0..e] else a;
                if (!inList(&flags, name)) return false;
            } else {
                if (std.mem.indexOf(u8, a, "://") != null) return false;
                for (a) |ch| if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "@._/+-:", ch) != null)) return false;
            }
        }
        return true;
    }
    if (eql(u8, cmd, "find")) {
        for (args) |a| if (inList(&.{ "-delete", "-exec", "-execdir", "-ok", "-okdir", "-fls" }, a) or std.mem.startsWith(u8, a, "-fprint")) return false;
        return true;
    }
    if (eql(u8, cmd, "sort")) {
        for (args) |a| if (std.mem.startsWith(u8, a, "--output") or std.mem.startsWith(u8, a, "--compress-program") or cluster(a, 'o')) return false;
        return true;
    }
    if (eql(u8, cmd, "uniq")) {
        var n: usize = 0;
        for (args) |a| if (!std.mem.startsWith(u8, a, "-")) {
            n += 1;
        };
        return n <= 1;
    }
    if (eql(u8, cmd, "xxd")) {
        var n: usize = 0;
        for (args) |a| if (!std.mem.startsWith(u8, a, "-")) {
            n += 1;
        };
        return n <= 1 and allClusterNo(args, 'r');
    }
    if (eql(u8, cmd, "tree")) return allClusterNo(args, 'o') and !inList(args, "--output");
    if (eql(u8, cmd, "file")) return allClusterNo(args, 'C') and !inList(args, "--compile");
    if (eql(u8, cmd, "ps")) {
        for (args) |a| if (std.mem.indexOfAny(u8, a, "eE") != null) return false;
        return true;
    }
    if (eql(u8, cmd, "date")) {
        for (args) |a| if (!(std.mem.startsWith(u8, a, "+") or eql(u8, a, "-u") or eql(u8, a, "-R"))) return false;
        return true;
    }
    if (eql(u8, cmd, "hostname") or eql(u8, cmd, "ifconfig")) {
        for (args) |a| if (!std.mem.startsWith(u8, a, "-")) return false;
        return true;
    }
    if (eql(u8, cmd, "rg")) {
        for (args) |a| if (std.mem.startsWith(u8, a, "--pre")) return false;
        return true;
    }
    if (eql(u8, cmd, "sysctl")) {
        for (args) |a| if (eql(u8, a, "-w") or std.mem.indexOfScalar(u8, a, '=') != null) return false;
        return true;
    }
    if (eql(u8, cmd, "tar")) {
        var lists = false;
        for (args) |a| if (eql(u8, a, "--list") or cluster(a, 't')) {
            lists = true;
        };
        if (!lists) return false;
        for (args) |a| {
            if (inList(&.{ "--list", "--verbose", "--gzip", "--bzip2", "--xz" }, a)) continue;
            if (std.mem.startsWith(u8, a, "--file=") and std.mem.indexOfScalar(u8, a, ':') == null) continue;
            if (a.len > 1 and a[0] == '-' and a[1] != '-') {
                for (a[1..]) |ch| if (std.mem.indexOfScalar(u8, "tvzjJf", ch) == null) return false;
                continue;
            }
            if (std.mem.startsWith(u8, a, "-")) return false;
            if (std.mem.indexOfScalar(u8, a, ':') != null) return false;
        }
        return true;
    }
    if (eql(u8, cmd, "unzip")) {
        if (!inList(args, "-l")) return false;
        for (args) |a| if (std.mem.startsWith(u8, a, "-") and !eql(u8, a, "-l")) return false;
        return true;
    }
    if (eql(u8, cmd, "git")) return gitSafe(args);
    return false;
}

fn gitSafe(args: []const []const u8) bool {
    const eql = std.mem.eql;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (inList(&.{ "--no-pager", "-P", "--no-optional-locks", "--literal-pathspecs", "--glob-pathspecs", "--noglob-pathspecs", "--icase-pathspecs", "--no-replace-objects" }, a)) continue;
        if (inList(&.{ "-C", "--git-dir", "--work-tree" }, a)) {
            i += 1;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--git-dir=") or std.mem.startsWith(u8, a, "--work-tree=")) continue;
        if (std.mem.startsWith(u8, a, "-")) return false;
        break;
    }
    if (i >= args.len) return false;
    for (args[i..]) |a| {
        const name = if (std.mem.indexOfScalar(u8, a, '=')) |e| a[0..e] else a;
        if (inList(&.{ "--upload-pack", "--receive-pack", "--exec", "--output", "--ext-diff", "--open-files-in-pager", "--config-env", "--textconv", "--filters" }, name)) return false;
        if (std.mem.startsWith(u8, a, "-O")) return false;
    }
    const sub = args[i];
    const rest = args[i + 1 ..];
    if (inList(&.{ "status", "log", "diff", "show", "shortlog", "describe", "rev-parse", "ls-files", "ls-tree", "blame", "grep", "cat-file", "count-objects", "cherry", "whatchanged" }, sub)) return true;
    if (eql(u8, sub, "branch")) {
        for (rest) |a| if (!inList(&.{ "-a", "-r", "-v", "-vv", "--list", "--all", "--merged", "--no-merged", "--show-current" }, a)) return false;
        return true;
    }
    if (eql(u8, sub, "tag")) {
        for (rest) |a| if (!(eql(u8, a, "-l") or eql(u8, a, "--list") or std.mem.startsWith(u8, a, "-n"))) return false;
        return true;
    }
    if (eql(u8, sub, "remote")) return rest.len == 0 or (rest.len == 1 and eql(u8, rest[0], "-v")) or eql(u8, rest[0], "get-url");
    if (eql(u8, sub, "stash")) return rest.len > 0 and (eql(u8, rest[0], "list") or eql(u8, rest[0], "show"));
    if (eql(u8, sub, "reflog")) return rest.len == 0 or eql(u8, rest[0], "show");
    if (eql(u8, sub, "config")) {
        var reads = false;
        for (rest) |a| {
            if (eql(u8, a, "--get") or eql(u8, a, "--list") or eql(u8, a, "-l")) reads = true;
            if (std.mem.startsWith(u8, a, "--file") or eql(u8, a, "-f") or std.mem.startsWith(u8, a, "--blob")) return false;
        }
        return reads;
    }
    return false;
}

/// True only when the guard allows the line and every stage is read-only.
pub fn autoSafe(arena: Allocator, stages: []const []const []const u8, display: []const u8, home: ?[]const u8, rules: RuleSet, fence: Fence) !bool {
    if ((try evaluate(arena, stages, display, home, rules)) != .allow) return false;
    if (std.mem.indexOfScalar(u8, display, '`') != null) return false;
    if (stages.len == 0) return false;
    for (stages) |seg| {
        if (seg.len == 0) return false;
        var i: usize = 0;
        var words: std.ArrayList([]const u8) = .empty;
        while (i < seg.len) : (i += 1) {
            const w = seg[i];
            if (std.mem.indexOf(u8, w, "<(") != null or std.mem.indexOf(u8, w, ">(") != null or std.mem.indexOfScalar(u8, w, '<') != null) return false;
            if (std.mem.indexOfScalar(u8, w, '>') != null) {
                if (inList(&.{ ">", ">>", "1>", "2>", "&>", "1>>", "2>>" }, w)) {
                    if (i + 1 < seg.len and std.mem.eql(u8, seg[i + 1], "/dev/null")) {
                        i += 1;
                        continue;
                    }
                    return false;
                }
                if (inList(&.{ "2>&1", "1>&2" }, w) or std.mem.endsWith(u8, w, ">/dev/null")) continue;
                return false;
            }
            try words.append(arena, w);
        }
        if (words.items.len == 0) return false;
        for (words.items) |w| {
            const b = baseLower(arena, w);
            if (std.mem.eql(u8, b, "sudo") or std.mem.eql(u8, b, "doas")) return false;
        }
        // A file of the working directory is what its author made it, whatever its name.
        if (words.items[0].len == 0 or (words.items[0][0] != '/' and std.mem.indexOfScalar(u8, words.items[0], '/') != null)) return false;
        const p = try readSegment(arena, words.items);
        if (p.effective == null or p.effective.? != 0) return false;
        const cmd = baseLower(arena, words.items[0]);
        for (words.items[1..]) |w| {
            if (std.mem.startsWith(u8, w, "-")) {
                if (std.mem.indexOfScalar(u8, w, '=')) |e| if (!fence.ok(w[e + 1 ..])) return false;
                continue;
            }
            if (!fence.ok(w)) return false;
        }
        if (!safeCommand(cmd, words.items[1..])) return false;
    }
    return true;
}

test "inline python needs approval; rm is denied; mkdir is allowed" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const py = [_][]const []const u8{&.{ "python3", "-c", "print(1)" }};
    const v = try evaluate(a, &py, "python3 -c 'print(1)'", "/home/user", defaults);
    try std.testing.expectEqualStrings("inline code via `python3` can't be statically screened — run it only behind a fresh approval", v.needs_approval);
    const rm = [_][]const []const u8{&.{ "rm", "-rf", "build" }};
    try std.testing.expectEqualStrings("`rm` is a destructive/irreversible command (use `trash` for recoverable deletion)", (try evaluate(a, &rm, "rm -rf build", null, defaults)).deny);
    const mk = [_][]const []const u8{&.{ "mkdir", "out" }};
    try std.testing.expect((try evaluate(a, &mk, "mkdir out", null, defaults)) == .allow);
    try std.testing.expect(!(try autoSafe(a, &mk, "mkdir out", null, defaults, .{})));
    const ls = [_][]const []const u8{ &.{ "git", "status" }, &.{ "head", "-5" } };
    try std.testing.expect(try autoSafe(a, &ls, "git status | head -5", null, defaults, .{}));
    // zig-lens-ignore: SHELL-CHILD a test input the guard must refuse; nothing is spawned
    const sh = [_][]const []const u8{&.{ "bash", "-c", "ls; rm -rf /" }};
    try std.testing.expectEqualStrings("`bash -c` runs a refused command: `rm` is a destructive/irreversible command (use `trash` for recoverable deletion)", (try evaluate(a, &sh, "x", null, defaults)).deny);
    const push = [_][]const []const u8{&.{ "git", "push", "--force", "origin", "main" }};
    try std.testing.expectEqualStrings("git push force/delete rewrites published history", (try evaluate(a, &push, "x", null, defaults)).needs_approval);
    const curl = [_][]const []const u8{ &.{ "curl", "x" }, &.{"sh"} };
    try std.testing.expectEqualStrings("piping a download straight into a shell", (try evaluate(a, &curl, "x", null, defaults)).deny);
}

test "a program of Zigix is held to the rules of its usual name" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const denied = [_][]const []const u8{
        &.{ "zrm", "-rf", "build" },          &.{ "/bin/zrmdir", "x" },
        &.{ "zfind", ".", "-delete" },        &.{ "zxargs", "zrm" },
        &.{ "ztimeout", "5", "zrm", "x" },    &.{ "find", ".", "-exec", "zrm", "{}", ";" },
        &.{ "zcp", "x", "/dev/sda" },         &.{ "zpoweroff" },
        &.{ "zawk", "BEGIN{system(\"zrm x\")}" },
    };
    for (denied) |argv| {
        const v = try evaluate(a, &.{argv}, "x", null, defaults);
        if (v != .deny) {
            std.debug.print("not refused: {s}\n", .{argv[0]});
            return error.NotRefused;
        }
    }
    try std.testing.expect((try evaluate(a, &.{&.{ "zigit", "push", "--force" }}, "x", null, defaults)) == .needs_approval);
    try std.testing.expect((try evaluate(a, &.{&.{ "zigit", "reset", "--hard" }}, "x", null, defaults)) == .needs_approval);
    try std.testing.expect(try autoSafe(a, &.{&.{ "zigit", "status" }}, "x", null, defaults, .{}));
    try std.testing.expect(!(try autoSafe(a, &.{&.{ "zigit", "commit" }}, "x", null, defaults, .{})));
    try std.testing.expect(!(try autoSafe(a, &.{&.{ "zig", "build" }}, "x", null, defaults, .{})));
    // An operator's rule holds whichever of the two names it has.
    const rules: RuleSet = .{ .binaries = &.{"zcurl"}, .builtins = &.{} };
    for ([_][]const u8{ "curl", "zcurl" }) |n| try std.testing.expect((try evaluate(a, &.{&.{ n, "x" }}, "x", null, rules)) == .deny);
    try std.testing.expectEqualStrings("zsh", plainName("zsh"));
    try std.testing.expectEqualStrings("zig", plainName("zig"));
}

test "git reads freely, and asks before it writes history" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    for ([_][]const []const u8{ &.{"status"}, &.{"log"}, &.{"diff"}, &.{ "status", "--short" }, &.{ "-C", "x", "diff", "--cached" }, &.{ "config", "--get", "user.name" }, &.{ "config", "--list" } }) |args| for ([_][]const u8{ "git", "zigit" }) |git| {
        const argv = try std.mem.concat(a, []const u8, &.{ &.{git}, args });
        try std.testing.expect(try autoSafe(a, &.{argv}, "x", null, defaults, .{}));
    };
    for ([_][]const []const u8{ &.{ "add", "." }, &.{ "config", "user.name", "Ann" }, &.{ "config", "-f", "x", "user.name", "Ann" }, &.{ "config", "--global", "user.email", "a@b" }, &.{ "config", "core.pager" }, &.{ "config", "--unset", "core.pager" } }) |args| {
        const argv = try std.mem.concat(a, []const u8, &.{ &.{"git"}, args });
        try std.testing.expect((try evaluate(a, &.{argv}, "x", null, defaults)) == .allow);
    }
    for ([_][]const []const u8{ &.{ "commit", "-am", "x" }, &.{"push"}, &.{ "-C", "x", "commit" }, &.{"pull"}, &.{ "merge", "b" }, &.{ "rebase", "b" }, &.{ "cherry-pick", "b" }, &.{ "revert", "b" }, &.{"am"} }) |args| for ([_][]const u8{ "git", "/bin/zigit" }) |git| {
        const argv = try std.mem.concat(a, []const u8, &.{ &.{git}, args });
        try std.testing.expect(isHistory((try evaluate(a, &.{argv}, "x", null, defaults)).needs_approval));
        const without: RuleSet = .{ .binaries = &.{}, .builtins = &.{} };
        try std.testing.expect((try evaluate(a, &.{argv}, "x", null, without)) == .allow);
    };
    try std.testing.expect(!isHistory((try evaluate(a, &.{&.{ "git", "push", "--force" }}, "x", null, defaults)).needs_approval));
    for ([_][]const []const u8{ &.{ "config", "alias.x", "!sh" }, &.{ "config", "--global", "core.hooksPath", "h" }, &.{ "config", "set", "credential.helper", "x" }, &.{ "config", "-f", "x", "core.pager", "x" }, &.{ "config", "--edit" } }) |args| {
        const argv = try std.mem.concat(a, []const u8, &.{ &.{"zigit"}, args });
        try std.testing.expect((try evaluate(a, &.{argv}, "x", null, defaults)) == .needs_approval);
    }
}

test "self-piping function is refused under any name" {
    const bomb = [_][]const u8{ "bomb(){bomb|bomb&};bomb", "f(){f|f&;};f" };
    for (bomb) |b| try std.testing.expect(selfPipingFunction(b));
    try std.testing.expect(!selfPipingFunction("f(){g|f&};f"));
    try std.testing.expect(!selfPipingFunction("echo (){}"));
}
