//! Two pieces of the zig_agent spec a host needs when its runtime does not hand them over:
//!
//! - `displayCommand`: how a `run_command` call is shown (`11-builtins.md` §1.11 "Display
//!   string"): stages joined by ` | `, items by one space, an item single-quoted when it is
//!   empty or holds a character outside `A-Z a-z 0-9 _ @ % + = : , . / -`.
//! - `matrix`: the tier matrix of `07-permissions.md` §1.8 with park on (a person is at the
//!   keyboard, so every Park becomes a question). The command guard's verdict is read back
//!   from the card's description label (`07` §1.4: `⛔ BLOCKED —`, `⚠️ DESTRUCTIVE —`,
//!   `Run:`), since the description is what the runtime computed it from. The read-only
//!   auto-safe classifier (`07` §1.14) is not visible here, so under `ro` an allowed command
//!   is asked about rather than confirmed: more questions, never fewer.

const std = @import("std");
const host = @import("host.zig");

const Tier = host.Tier;
const Verdict = host.Verdict;
const Staged = host.Staged;

pub const GuardTier = enum { deny, needs_approval, allow, unknown };

pub const Guard = struct {
    tier: GuardTier,
    /// The guard's reason (`<why>`), empty for Allow.
    why: []const u8,
};

const deny_label = "\u{26D4} BLOCKED \u{2014} ";
const destructive_label = "\u{26A0}\u{FE0F} DESTRUCTIVE \u{2014} ";
const asks_first_label = "\u{270B} ASKS FIRST \u{2014} ";
const network_prefix = "\u{1F310} NETWORK ACCESS \u{2014} ";
const keeps_running_prefix = "\u{23F3} KEEPS RUNNING AFTER THIS RUN \u{2014} ";

/// Read the guard verdict from a shell card's description. `consent` is the command's
/// display string when known, which ends the description after `: `.
pub fn guardOf(description: []const u8, consent: ?[]const u8) Guard {
    var d = description;
    if (std.mem.startsWith(u8, d, keeps_running_prefix)) d = d[keeps_running_prefix.len..];
    if (std.mem.startsWith(u8, d, network_prefix)) d = d[network_prefix.len..];
    if (std.mem.indexOf(u8, d, "\n\u{2192} writes its output")) |i| d = d[0..i];
    const tier: GuardTier = if (std.mem.startsWith(u8, d, deny_label))
        .deny
    else if (std.mem.startsWith(u8, d, destructive_label) or std.mem.startsWith(u8, d, asks_first_label))
        .needs_approval
    else if (std.mem.startsWith(u8, d, "Run:") or std.mem.startsWith(u8, d, "Run (") or std.mem.startsWith(u8, d, "background:"))
        .allow
    else
        .unknown;
    if (tier != .deny and tier != .needs_approval) return .{ .tier = tier, .why = "" };
    const label_len = if (tier == .deny) deny_label.len else if (std.mem.startsWith(u8, d, asks_first_label)) asks_first_label.len else destructive_label.len;
    var rest = d[label_len..];
    if (consent) |c| {
        if (rest.len >= c.len + 2 and std.mem.endsWith(u8, rest, c) and std.mem.eql(u8, rest[rest.len - c.len - 2 .. rest.len - c.len], ": ")) {
            return .{ .tier = tier, .why = rest[0 .. rest.len - c.len - 2] };
        }
    }
    if (std.mem.lastIndexOf(u8, rest, ": ")) |i| rest = rest[0..i];
    return .{ .tier = tier, .why = rest };
}

pub fn isShell(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "run_command") or std.mem.eql(u8, tool, "run_in_background");
}

/// The matrix with park on. Reasons are the spec's exact texts; allocated in `arena`.
pub fn matrix(arena: std.mem.Allocator, staged: Staged, tier: Tier) Verdict {
    if (tier == .auto) return .confirm;
    if (!isShell(staged.tool)) {
        return switch (tier) {
            .ro => .{ .ask = std.fmt.allocPrint(arena, "'{s}' is write-class \u{2014} approve or deny it", .{staged.tool}) catch "write-class" },
            else => .confirm,
        };
    }
    const consent = displayCommandJson(arena, staged.input_json) catch null;
    const g = guardOf(staged.description, consent);
    if (outputFile(arena, staged.input_json)) |file| {
        if (tier == .ro) return .{ .ask = std.fmt.allocPrint(arena, "writes its output to {s} \u{2014} a file write; approve or deny it", .{file}) catch "writes a file" };
    }
    return switch (tier) {
        .ro => switch (g.tier) {
            .deny => .{ .reject = "auto-rejected: read-only run \u{2014} command is not classified read-only (rerun with --tools rw or yolo for writes)" },
            .needs_approval => .{ .ask = g.why },
            .allow, .unknown => .{ .ask = "not on the read-only auto-safe list \u{2014} operator approval" },
        },
        .rw => switch (g.tier) {
            .deny => .{ .reject = std.fmt.allocPrint(arena, "auto-rejected: catastrophic tier ({s})", .{g.why}) catch "auto-rejected: catastrophic tier" },
            .needs_approval => .{ .ask = g.why },
            .allow => .confirm,
            .unknown => .{ .ask = "operator approval" },
        },
        .auto => .confirm,
    };
}

fn outputFile(arena: std.mem.Allocator, input_json: []const u8) ?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{}) catch return null;
    const obj = switch (v) {
        .object => |o| o,
        else => return null,
    };
    const f = obj.get("output_file") orelse return null;
    return switch (f) {
        .string => |s| if (std.mem.trim(u8, s, " \t").len > 0) s else null,
        else => null,
    };
}

/// The display string of a `run_command` input given as compact JSON; null when the input
/// has neither `argv` nor `pipeline` nor a `command` string.
pub fn displayCommandJson(allocator: std.mem.Allocator, input_json: []const u8) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), input_json, .{}) catch return null;
    return displayCommand(allocator, v);
}

pub fn displayCommand(allocator: std.mem.Allocator, input: std.json.Value) !?[]u8 {
    const obj = switch (input) {
        .object => |o| o,
        else => return null,
    };
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    if (obj.get("argv")) |argv| {
        if (!try appendStage(allocator, &out, argv)) return null;
        return try out.toOwnedSlice(allocator);
    }
    if (obj.get("pipeline")) |p| {
        const stages = switch (p) {
            .array => |a| a.items,
            else => return null,
        };
        for (stages, 0..) |stage, i| {
            if (i > 0) try out.appendSlice(allocator, " | ");
            if (!try appendStage(allocator, &out, stage)) return null;
        }
        return try out.toOwnedSlice(allocator);
    }
    if (obj.get("command")) |c| switch (c) {
        .string => |s| return try allocator.dupe(u8, s),
        else => {},
    };
    return null;
}

fn appendStage(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), stage: std.json.Value) !bool {
    const items = switch (stage) {
        .array => |a| a.items,
        else => return false,
    };
    for (items, 0..) |item, i| {
        const s = switch (item) {
            .string => |s| s,
            else => return false,
        };
        if (i > 0) try out.append(allocator, ' ');
        try appendItem(allocator, out, s);
    }
    return true;
}

fn bare(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "_@%+=:,./-", ch) != null;
}

fn appendItem(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    var plain = s.len > 0;
    for (s) |ch| {
        if (!bare(ch)) {
            plain = false;
            break;
        }
    }
    if (plain) return out.appendSlice(allocator, s);
    try out.append(allocator, '\'');
    for (s) |ch| {
        if (ch == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, ch);
    }
    try out.append(allocator, '\'');
}

// The spec's own examples (11-builtins.md §1.11 "Display string").
test "display string of argv and pipeline" {
    const a = std.testing.allocator;
    const one = (try displayCommandJson(a, "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}")).?;
    defer a.free(one);
    try std.testing.expectEqualStrings("python3 -c 'print(1)'", one);
    const pipe = (try displayCommandJson(a, "{\"pipeline\":[[\"echo\",\"hello\"],[\"tr\",\"a-z\",\"A-Z\"]]}")).?;
    defer a.free(pipe);
    try std.testing.expectEqualStrings("echo hello | tr a-z A-Z", pipe);
    const q = (try displayCommandJson(a, "{\"argv\":[\"echo\",\"\",\"it's\"]}")).?;
    defer a.free(q);
    try std.testing.expectEqualStrings("echo '' 'it'\\''s'", q);
    try std.testing.expect((try displayCommandJson(a, "{\"path\":\"x\"}")) == null);
}

// The description recorded in approval_allow/events.1.jsonl.
test "guard verdict and reason from a recorded card" {
    const d = "\u{26A0}\u{FE0F} DESTRUCTIVE \u{2014} inline code via `python3` can't be statically screened \u{2014} run it only behind a fresh approval: python3 -c 'print(1)'";
    const g = guardOf(d, "python3 -c 'print(1)'");
    try std.testing.expectEqual(GuardTier.needs_approval, g.tier);
    try std.testing.expectEqualStrings("inline code via `python3` can't be statically screened \u{2014} run it only behind a fresh approval", g.why);
    try std.testing.expectEqual(GuardTier.allow, guardOf("Run: ls", "ls").tier);
}

test "matrix rows (07 §1.8, park on)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const risky = Staged{
        .id = "call_r",
        .tool = "run_command",
        .input_json = "{\"argv\":[\"python3\",\"-c\",\"print(1)\"]}",
        .description = "\u{26A0}\u{FE0F} DESTRUCTIVE \u{2014} inline code: python3 -c 'print(1)'",
    };
    try std.testing.expectEqualStrings("inline code", matrix(a, risky, .rw).ask);
    try std.testing.expectEqualStrings("inline code", matrix(a, risky, .ro).ask);
    try std.testing.expect(matrix(a, risky, .auto) == .confirm);
    const write = Staged{ .id = "w", .tool = "write_file", .input_json = "{}", .description = "write a.md (3 bytes)" };
    try std.testing.expect(matrix(a, write, .rw) == .confirm);
    try std.testing.expectEqualStrings("'write_file' is write-class \u{2014} approve or deny it", matrix(a, write, .ro).ask);
    const blocked = Staged{ .id = "b", .tool = "run_command", .input_json = "{\"argv\":[\"x\"]}", .description = "\u{26D4} BLOCKED \u{2014} wipes the disk: x" };
    try std.testing.expectEqualStrings("auto-rejected: catastrophic tier (wipes the disk)", matrix(a, blocked, .rw).reject);
    const commit = Staged{ .id = "c", .tool = "run_command", .input_json = "{\"argv\":[\"git\",\"commit\",\"-m\",\"a: b\"]}", .description = "\u{270B} ASKS FIRST \u{2014} git commit records changes in the history: git commit -m 'a: b'" };
    try std.testing.expectEqualStrings("git commit records changes in the history", matrix(a, commit, .rw).ask);
    try std.testing.expect(matrix(a, commit, .auto) == .confirm);
    const ok = Staged{ .id = "o", .tool = "run_command", .input_json = "{\"argv\":[\"ls\"]}", .description = "Run: ls" };
    try std.testing.expect(matrix(a, ok, .rw) == .confirm);
}
