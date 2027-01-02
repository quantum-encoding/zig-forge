//! Operator permission rules (spec 07 §1.11), the tier matrix (§1.8) and the
//! approval-card text (§1.4). Pure: the tier, park flag and rules are inputs
//! to each decision, read at the moment of the decision.

const std = @import("std");
const json = @import("json.zig");
const guard = @import("guard.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const Tier = enum {
    none,
    ro,
    rw,
    yolo,

    pub fn parse(s: []const u8) ?Tier {
        var b: [16]u8 = undefined;
        if (s.len > b.len) return null;
        const l = std.ascii.lowerString(&b, s);
        const eql = std.mem.eql;
        if (eql(u8, l, "none")) return .none;
        if (eql(u8, l, "ro") or eql(u8, l, "read") or eql(u8, l, "readonly")) return .ro;
        if (eql(u8, l, "rw") or eql(u8, l, "write")) return .rw;
        if (eql(u8, l, "yolo") or eql(u8, l, "all")) return .yolo;
        return null;
    }
};

pub const Rule = struct {
    raw: []const u8,
    tool_glob: []const u8,
    arg_glob: ?[]const u8,
    source: []const u8,

    /// Whether the tool part can name a tool: a rule in another form would match nothing, silently.
    pub fn namesTool(r: Rule) bool {
        for (r.tool_glob) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c == '*' or c == '?')) return false;
        return r.tool_glob.len > 0;
    }

    pub const form_text = "a rule is TOOL or TOOL: ARGUMENT, such as `web_page: https://example.com/*`";

    pub fn parse(raw: []const u8, source: []const u8) ?Rule {
        if (std.mem.trim(u8, raw, " \t").len == 0) return null;
        if (std.mem.indexOfScalar(u8, raw, ':')) |c| {
            return .{ .raw = raw, .tool_glob = std.mem.trim(u8, raw[0..c], " \t"), .arg_glob = std.mem.trim(u8, raw[c + 1 ..], " \t"), .source = source };
        }
        return .{ .raw = raw, .tool_glob = std.mem.trim(u8, raw, " \t"), .arg_glob = null, .source = source };
    }
};

pub const Rules = struct {
    allow: []const Rule = &.{},
    deny: []const Rule = &.{},
};

/// `*` any run (including `/`), `?` one character, else literal; whole string.
pub fn glob(p: []const u8, s: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (si < s.len) {
        if (pi < p.len and (p[pi] == '?' or p[pi] == s[si])) {
            pi += 1;
            si += 1;
        } else if (pi < p.len and p[pi] == '*') {
            star = pi;
            pi += 1;
            mark = si;
        } else if (star) |st| {
            pi = st + 1;
            mark += 1;
            si = mark;
        } else return false;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

/// `url`: an address the tool itself made canonical, so an allow rule can go by it. What a host's own
/// tool declares is not checked by anybody here, so there only deny rules do.
pub const PrimaryKind = enum { shell, path, url, declared, none };

pub const Primary = struct {
    kind: PrimaryKind,
    /// shell: the display line; path/declared: the value ("" when missing).
    value: []const u8 = "",
    /// shell: the stages that will run.
    stages: []const []const []const u8 = &.{},
    workdir: ?[]const u8 = null,
};

pub const Decision = union(enum) { none, allow: []const u8, deny: []const u8 };

fn needsQuote(w: []const u8) bool {
    if (w.len == 0) return true;
    for (w) |ch| if (std.ascii.isWhitespace(ch) or ch == '\'' or ch == '"') return true;
    return false;
}

fn stageSpellings(arena: Allocator, stage: []const []const u8, for_deny: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, try std.mem.join(arena, " ", stage));
    var q: std.ArrayList(u8) = .empty;
    for (stage, 0..) |w, i| {
        if (i > 0) try q.append(arena, ' ');
        if (needsQuote(w)) {
            try q.append(arena, '\'');
            try q.appendSlice(arena, w);
            try q.append(arena, '\'');
        } else try q.appendSlice(arena, w);
    }
    try out.append(arena, q.items);
    if (for_deny and stage.len > 0) {
        const b = if (std.mem.lastIndexOfScalar(u8, stage[0], '/')) |k| stage[0][k + 1 ..] else stage[0];
        var bs: std.ArrayList([]const u8) = .empty;
        try bs.append(arena, b);
        try bs.appendSlice(arena, stage[1..]);
        try out.append(arena, try std.mem.join(arena, " ", bs.items));
        // A program of Zigix has two names, and a rule against one is against both.
        const plain = guard.plainName(b);
        bs.items[0] = plain;
        try out.append(arena, try std.mem.join(arena, " ", bs.items));
        bs.items[0] = for (guard.zigix_names) |n| {
            if (std.mem.eql(u8, n[0], plain)) break n[1];
        } else try std.fmt.allocPrint(arena, "z{s}", .{plain});
        try out.append(arena, try std.mem.join(arena, " ", bs.items));
    }
    return out.toOwnedSlice(arena);
}

/// Lexical normalisation (spec 07 §1.11.4).
pub fn lexical(arena: Allocator, p: []const u8) ![]const u8 {
    const abs = p.len > 0 and p[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
            } else if (!abs) try parts.append(arena, "..");
            continue;
        }
        try parts.append(arena, c);
    }
    const joined = try std.mem.join(arena, "/", parts.items);
    if (abs) return std.fmt.allocPrint(arena, "/{s}", .{joined});
    if (joined.len == 0) return ".";
    return joined;
}

fn pathSpellings(arena: Allocator, value: []const u8, workdir: ?[]const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const lex = try lexical(arena, if (value.len == 0) "." else value);
    if (workdir) |wd| {
        const abs = if (lex[0] == '/') lex else try lexical(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ wd, lex }));
        if (std.mem.eql(u8, abs, wd)) {
            try out.append(arena, ".");
        } else if (std.mem.startsWith(u8, abs, wd) and abs.len > wd.len and abs[wd.len] == '/') {
            try out.append(arena, abs[wd.len + 1 ..]);
        } else try out.append(arena, abs);
    } else try out.append(arena, lex);
    return out.toOwnedSlice(arena);
}

fn toolMatches(r: Rule, tool: []const u8) bool {
    return glob(r.tool_glob, tool);
}

/// Deny rules first (first match wins), then allow rules (spec 07 §1.11.2).
pub fn decide(arena: Allocator, rules: Rules, tool: []const u8, prim: Primary) !Decision {
    for (rules.deny) |r| {
        if (!toolMatches(r, tool)) continue;
        const ag = r.arg_glob orelse return .{ .deny = r.raw };
        switch (prim.kind) {
            .none => if (glob(ag, "") or std.mem.eql(u8, r.tool_glob, tool)) return .{ .deny = r.raw },
            .shell => {
                if (glob(ag, prim.value)) return .{ .deny = r.raw };
                for (prim.stages) |st| for (try stageSpellings(arena, st, true)) |sp| if (glob(ag, sp)) return .{ .deny = r.raw };
            },
            .declared, .url => {
                if (glob(ag, prim.value)) return .{ .deny = r.raw };
            },
            .path => {
                if (glob(ag, prim.value)) return .{ .deny = r.raw };
                for (try pathSpellings(arena, prim.value, prim.workdir)) |sp| if (glob(ag, sp)) return .{ .deny = r.raw };
            },
        }
    }
    switch (prim.kind) {
        .shell => {
            if (prim.stages.len == 0) return .none;
            var first: ?[]const u8 = null;
            for (prim.stages) |st| {
                var hit: ?[]const u8 = null;
                outer: for (rules.allow) |r| {
                    if (!toolMatches(r, tool)) continue;
                    const ag = r.arg_glob orelse {
                        hit = r.raw;
                        break;
                    };
                    for (try stageSpellings(arena, st, false)) |sp| if (glob(ag, sp)) {
                        hit = r.raw;
                        break :outer;
                    };
                }
                const h = hit orelse return .none;
                if (first == null) first = h;
            }
            return .{ .allow = first.? };
        },
        else => for (rules.allow) |r| {
            if (!toolMatches(r, tool)) continue;
            const ag = r.arg_glob orelse return .{ .allow = r.raw };
            switch (prim.kind) {
                .none, .declared => if (glob(ag, "")) return .{ .allow = r.raw },
                .url => if (glob(ag, prim.value)) return .{ .allow = r.raw },
                .path => for (try pathSpellings(arena, prim.value, prim.workdir)) |sp| if (glob(ag, sp)) return .{ .allow = r.raw },
                .shell => unreachable,
            }
        },
    }
    return .none;
}

/// A deny rule covers every call of the tool: it is not offered (§1.11.8).
pub fn deniesEveryCall(rules: Rules, tool: []const u8, has_primary: bool) bool {
    for (rules.deny) |r| {
        if (!toolMatches(r, tool)) continue;
        const ag = r.arg_glob orelse return true;
        if (std.mem.eql(u8, ag, "*")) return true;
        if (!has_primary) return true;
    }
    return false;
}

pub const Choice = union(enum) { confirm, reject: []const u8, park: []const u8 };

pub const Staged = struct {
    tool: []const u8,
    is_shell: bool,
    output_file: ?[]const u8 = null,
    verdict: guard.Verdict = .allow,
    auto_safe: bool = false,
};

/// The tier matrix for one staged card (spec 07 §1.8). `rule` is the rule
/// decision already taken for the call.
pub fn matrix(arena: Allocator, tier: Tier, park: bool, rule: Decision, s: Staged) !Choice {
    switch (rule) {
        .deny => return .{ .reject = "User rejected this action." },
        .allow => if (!(s.is_shell and s.output_file != null)) return .confirm,
        .none => {},
    }
    const base: Choice = blk: {
        if (!s.is_shell) break :blk switch (tier) {
            .none => .{ .reject = try std.fmt.allocPrint(arena, "auto-rejected: '{s}' is a write-class tool and this is a --tools none run", .{s.tool}) },
            .ro => .{ .reject = try std.fmt.allocPrint(arena, "auto-rejected: '{s}' is a write-class tool and this is a --tools ro run", .{s.tool}) },
            .rw, .yolo => .confirm,
        };
        if (tier == .none) break :blk .{ .reject = "auto-rejected: no tool grants on this run" };
        if (tier == .yolo) break :blk .confirm;
        if (s.output_file != null and tier == .ro) break :blk .{ .reject = "auto-rejected: read-only run — output_file writes a file (rerun with --tools rw for writes)" };
        if (s.auto_safe and s.verdict == .allow) break :blk .confirm;
        if (tier == .ro) break :blk .{ .reject = "auto-rejected: read-only run — command is not classified read-only (rerun with --tools rw or yolo for writes)" };
        break :blk switch (s.verdict) {
            .allow => .confirm,
            .needs_approval => |w| if (guard.isHistory(w)) .{ .reject = try std.fmt.allocPrint(arena, "auto-rejected: {s}, which needs a person's approval — leave it to them", .{w}) } else .{ .reject = try std.fmt.allocPrint(arena, "auto-rejected: destructive tier needs a fresh human approval ({s}) — run it interactively", .{w}) },
            .deny => |w| .{ .reject = try std.fmt.allocPrint(arena, "auto-rejected: catastrophic tier ({s})", .{w}) },
        };
    };
    if (!park or base != .reject) return base;
    switch (tier) {
        .rw => if (s.is_shell and s.verdict == .needs_approval) return .{ .park = s.verdict.needs_approval },
        .ro => {
            if (s.output_file) |f| return .{ .park = try std.fmt.allocPrint(arena, "writes its output to {s} — a file write; approve or deny it", .{f}) };
            if (s.is_shell) return switch (s.verdict) {
                .deny => base,
                .needs_approval => |w| .{ .park = w },
                .allow => .{ .park = "not on the read-only auto-safe list — operator approval" },
            };
            return .{ .park = try std.fmt.allocPrint(arena, "'{s}' is write-class — approve or deny it", .{s.tool}) };
        },
        else => {},
    }
    return base;
}

/// Display of an argv: items joined by one space, an item in single quotes
/// when empty or holding anything outside `A-Za-z0-9_@%+=:,./-`; control and
/// invisible characters escaped.
pub fn displayArgv(arena: Allocator, out: *std.ArrayList(u8), argv: []const []const u8) !void {
    for (argv, 0..) |w, i| {
        if (i > 0) try out.append(arena, ' ');
        var plain = w.len > 0;
        for (w) |ch| if (!(std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "_@%+=:,./-", ch) != null)) {
            plain = false;
        };
        if (plain) {
            try out.appendSlice(arena, w);
            continue;
        }
        try out.append(arena, '\'');
        var k: usize = 0;
        while (k < w.len) {
            const ch = w[k];
            if (ch == '\'') {
                try out.appendSlice(arena, "'\\''");
                k += 1;
                continue;
            }
            if (ch == '\n') {
                try out.appendSlice(arena, "\\n");
                k += 1;
                continue;
            }
            if (ch == '\t') {
                try out.appendSlice(arena, "\\t");
                k += 1;
                continue;
            }
            if (ch == '\r') {
                try out.appendSlice(arena, "\\r");
                k += 1;
                continue;
            }
            const l = std.unicode.utf8ByteSequenceLength(ch) catch 1;
            if (k + l <= w.len) {
                const cp = std.unicode.utf8Decode(w[k .. k + l]) catch ch;
                if (cp < 0x20 or cp == 0x7f or (cp >= 0x200B and cp <= 0x200F) or (cp >= 0x202A and cp <= 0x202E) or (cp >= 0x2060 and cp <= 0x2069) or cp == 0xFEFF or cp == 0xAD) {
                    try out.print(arena, "\\u{{{x:0>4}}}", .{cp});
                    k += l;
                    continue;
                }
            }
            try out.appendSlice(arena, w[k..@min(w.len, k + l)]);
            k += l;
        }
        try out.append(arena, '\'');
    }
}

pub fn display(arena: Allocator, stages: []const []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (stages, 0..) |st, i| {
        if (i > 0) try out.appendSlice(arena, " | ");
        try displayArgv(arena, &out, st);
    }
    return out.toOwnedSlice(arena);
}

/// The card line for a shell call (spec 07 §1.4).
pub fn shellCard(arena: Allocator, consent: []const u8, verdict: guard.Verdict, scripts: []const []const u8, output_file: ?[]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (verdict) {
        .deny => |w| try out.print(arena, "⛔ BLOCKED — {s}: {s}", .{ w, consent }),
        .needs_approval => |w| try out.print(arena, "{s} — {s}: {s}", .{ if (guard.isHistory(w)) "✋ ASKS FIRST" else "⚠️ DESTRUCTIVE", w, consent }),
        .allow => if (scripts.len > 0) {
            try out.appendSlice(arena, "Run (executes the code in ");
            for (scripts, 0..) |s, i| {
                if (i > 0) try out.appendSlice(arena, ", ");
                try out.print(arena, "`{s}`", .{s});
            }
            try out.print(arena, " — not shown on this line): {s}", .{consent});
        } else try out.print(arena, "Run: {s}", .{consent}),
    }
    if (output_file) |f| try out.print(arena, "\n→ writes its output to {s} (created or overwritten)", .{f});
    return out.toOwnedSlice(arena);
}

test "glob and rule precedence" {
    try std.testing.expect(glob("git push*", "git push origin main"));
    try std.testing.expect(!glob("git push*", "git status"));
    try std.testing.expect(glob("secret*", "secret.txt"));
    try std.testing.expect(glob("a?c", "abc"));
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const deny = [_]Rule{Rule.parse("read_file: secret*", "argv").?};
    const d = try decide(a, .{ .deny = &deny }, "read_file", .{ .kind = .path, .value = "secret.txt", .workdir = "/w" });
    try std.testing.expectEqualStrings("read_file: secret*", d.deny);
    try std.testing.expect(deniesEveryCall(.{ .deny = &[_]Rule{Rule.parse("write_file", "argv").?} }, "write_file", true));
    try std.testing.expect(!deniesEveryCall(.{ .deny = &[_]Rule{Rule.parse("run_command: git push*", "argv").?} }, "run_command", true));
    const st = [_][]const []const u8{ &.{ "echo", "hello" }, &.{ "tr", "a-z", "A-Z" } };
    try std.testing.expectEqualStrings("echo hello | tr a-z A-Z", try display(a, &st));
    const py = [_][]const []const u8{&.{ "python3", "-c", "print(1)" }};
    try std.testing.expectEqualStrings("python3 -c 'print(1)'", try display(a, &py));
}

test "a deny rule is against both names of a program of Zigix, an allow rule for the one it has" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const ask = struct {
        fn f(al: Allocator, rules: Rules, argv: []const []const u8) !Decision {
            return decide(al, rules, "run_command", .{ .kind = .shell, .value = try std.mem.join(al, " ", argv), .stages = &.{argv} });
        }
    }.f;
    for ([_][3][]const u8{ .{ "git push*", "zigit", "push" }, .{ "zigit push*", "git", "push" }, .{ "zmake *", "make", "all" }, .{ "curl *", "/bin/zcurl", "x" }, .{ "zcurl *", "curl", "x" } }) |c| {
        const rule = Rule{ .raw = "r", .tool_glob = "run_command", .arg_glob = c[0], .source = "test" };
        try std.testing.expect((try ask(a, .{ .deny = &.{rule} }, c[1..])) == .deny);
        try std.testing.expect((try ask(a, .{ .allow = &.{rule} }, c[1..])) == .none);
    }
}

test "a commit waits for a person, and a rule can let it through" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const argv: []const []const u8 = &.{ "zigit", "commit", "-m", "x" };
    const verdict = try guard.evaluate(a, &.{argv}, "x", null, guard.defaults);
    const card: Staged = .{ .tool = "run_command", .is_shell = true, .verdict = verdict };
    try std.testing.expect((try matrix(a, .rw, true, .none, card)) == .park);
    try std.testing.expect((try matrix(a, .ro, true, .none, card)) == .park);
    try std.testing.expectEqualStrings("auto-rejected: git commit records changes in the history, which needs a person's approval — leave it to them", (try matrix(a, .rw, false, .none, card)).reject);
    const rule = Rule.parse("run_command: zigit commit *", "test").?;
    const ruled = try decide(a, .{ .allow = &.{rule} }, "run_command", .{ .kind = .shell, .value = "zigit commit -m x", .stages = &.{argv} });
    try std.testing.expect((try matrix(a, .rw, true, ruled, card)) == .confirm);
    try std.testing.expectEqualStrings("✋ ASKS FIRST — git commit records changes in the history: zigit commit -m x", try shellCard(a, "zigit commit -m x", verdict, &.{}, null));
}

test "a rule for an address allows that one and no other, and a rule in another form names no tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const allow = [_]Rule{Rule.parse("web_page: https://ziglang.org/*", "t").?};
    const rules: Rules = .{ .allow = &allow };
    try std.testing.expect(try decide(a, rules, "web_page", .{ .kind = .url, .value = "https://ziglang.org/news/" }) == .allow);
    try std.testing.expect(try decide(a, rules, "web_page", .{ .kind = .url, .value = "https://ziglang.org.evil.test/" }) == .none);
    try std.testing.expect(try decide(a, rules, "web_page", .{ .kind = .declared, .value = "https://ziglang.org/news/" }) == .none);
    try std.testing.expect(allow[0].namesTool());
    try std.testing.expect(!Rule.parse("web_page(https://example.com/*)", "t").?.namesTool());
    try std.testing.expect(!Rule.parse(": x", "t").?.namesTool());
}
