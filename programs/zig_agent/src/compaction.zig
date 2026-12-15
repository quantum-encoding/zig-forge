//! Compaction and context (spec 08), the pure parts: the prompt meter, the
//! knobs bounded for a window, units, the cliff plan, tier-1 blanking, the
//! summary text and the provider-error recognisers. HEAD defaults (decided
//! 15 Dec 2026): 44,000 / 32,000 / keep 20,000 / summary 24,000, the 84%
//! soft trigger at a phase boundary, wide-window damping.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const Allocator = std.mem.Allocator;

pub const Knobs = struct {
    reply_reserve: u64 = 44_000,
    summary_headroom: u64 = 32_000,
    keep_tokens: u64 = 20_000,
    keep_turns: u64 = 1,
    summary_max_tokens: u64 = 24_000,
};

pub const Bounded = struct {
    rr: u64,
    sh: u64,
    hard: u64,
    soft: u64,
    keep_tokens: u64,
    keep_turns: u64,
    summary_max: u64,
    window: u64,
};

pub fn bound(k: Knobs, w: u64) Bounded {
    const half = w / 2;
    const rr = @max(1_000, @min(k.reply_reserve, half / 2));
    const sh = @max(1_000, @min(k.summary_headroom, half / 4));
    var hard = w -| (rr + sh);
    if (w > 264_000) hard = @min(hard, 188_000 + (w - 264_000) * 52 / 100);
    return .{
        .rr = rr,
        .sh = sh,
        .hard = hard,
        .soft = hard * 84 / 100,
        .keep_tokens = @min(k.keep_tokens, hard / 3),
        .keep_turns = @max(1, k.keep_turns),
        .summary_max = @max(500, @min(k.summary_max_tokens, sh)),
        .window = w,
    };
}

/// Real tokens per estimated token, anchored on the server's prompt count.
pub const Meter = struct {
    anchor: ?struct { exact: u64, est: u64 } = null,
    ratio: f64 = 1.0,
    measured: bool = false,

    pub fn projected(m: Meter, est: u64) u64 {
        const a = m.anchor orelse return est;
        const delta = @as(f64, @floatFromInt(est)) - @as(f64, @floatFromInt(a.est));
        const p = @as(f64, @floatFromInt(a.exact)) + m.ratio * delta;
        return if (p <= 0) 0 else @intFromFloat(@trunc(p));
    }

    pub fn observe(m: *Meter, exact: u64, est: u64) void {
        if (exact == 0) return;
        if (m.anchor) |a| {
            const de = @as(f64, @floatFromInt(est)) - @as(f64, @floatFromInt(a.est));
            const dp = @as(f64, @floatFromInt(exact)) - @as(f64, @floatFromInt(a.exact));
            if (@abs(de) >= 2000 and ((dp > 0) == (de > 0)) and dp != 0) {
                const r = std.math.clamp(dp / de, 0.2, 3.0);
                m.ratio = if (m.measured) 0.7 * m.ratio + 0.3 * r else r;
                m.measured = true;
            }
        }
        m.anchor = .{ .exact = exact, .est = est };
    }

    /// Estimate units for a real target.
    pub fn unitsFor(m: Meter, est_now: u64, real_target: u64) u64 {
        const p = @as(f64, @floatFromInt(m.projected(est_now)));
        const v = @as(f64, @floatFromInt(est_now)) - (p - @as(f64, @floatFromInt(real_target))) / m.ratio;
        return if (v <= 0) 0 else @intFromFloat(@trunc(v));
    }
};

pub fn estChars(chars: usize) u64 {
    return @intFromFloat(@ceil(@as(f64, @floatFromInt(chars)) / 3.8));
}

/// ceil(chars/3.8) of one message's content-block JSON.
pub fn estMessage(arena: Allocator, m: types.Message) !u64 {
    const s = try types.blocksJson(arena, m.content);
    return estChars(json.charCount(s));
}

pub fn estHistory(arena: Allocator, msgs: []const types.Message) !u64 {
    var t: u64 = 0;
    for (msgs) |m| t += try estMessage(arena, m);
    return t;
}

pub const placeholder = "[Old tool result content cleared to save context.]";

/// Tier 1 (spec 08 §1.6): blank old tool results in the request history in
/// place. Returns the ids blanked.
pub fn blank(arena: Allocator, msgs: []types.Message, est_in: u64, target: u64) ![]const []const u8 {
    var est = est_in;
    var total: usize = 0;
    for (msgs) |m| for (m.content) |b| if (b == .tool_result) {
        total += 1;
    };
    const keep_from = if (total > 6) total - 6 else 0;
    var cleared: std.ArrayList([]const u8) = .empty;
    var idx: usize = 0;
    outer: for (msgs) |*m| {
        for (m.content) |*b| {
            if (b.* != .tool_result) continue;
            defer idx += 1;
            if (idx >= keep_from) break :outer;
            if (est <= target) break :outer;
            const c = b.tool_result.content;
            if (std.mem.eql(u8, c, placeholder)) continue;
            var o = json.Out.init(arena);
            try o.str(c);
            if (o.items().len <= 50) continue;
            const old_est = estChars(json.charCount(o.items()));
            b.tool_result.content = placeholder;
            est -|= old_est -| estChars(50);
            try cleared.append(arena, b.tool_result.tool_use_id);
        }
    }
    return cleared.toOwnedSlice(arena);
}

/// Head 40% / tail 60% of `n` characters with the compaction-cap marker.
pub fn sliceHeadTail(arena: Allocator, s: []const u8, n: usize) ![]const u8 {
    const total = json.charCount(s);
    if (total <= n) return s;
    const head = 2 * n / 5;
    const tail = n - head;
    const h = json.prefixChars(s, head);
    const tail_off = json.charOffset(s, total - tail);
    return std.fmt.allocPrint(arena, "{s}\n…[compaction cap: {d} of {d} characters omitted from middle; re-read or narrow the command if needed]…\n{s}", .{ h, total - n, total, s[tail_off..] });
}

// ------------------------------------------------------------------ units and plans

pub const Unit = struct { start: usize, end: usize }; // row indexes [start, end)

/// Units over the epoch rows (spec 08 §1.2).
pub fn units(arena: Allocator, rows: []const types.Message) ![]Unit {
    var out: std.ArrayList(Unit) = .empty;
    var i: usize = 0;
    while (i < rows.len) {
        var j = i + 1;
        if (rows[i].role == .assistant and types.hasToolUse(rows[i].content)) {
            while (j < rows.len and rows[j].role == .user and types.hasToolResult(rows[j].content)) j += 1;
        }
        try out.append(arena, .{ .start = i, .end = j });
        i = j;
    }
    return out.toOwnedSlice(arena);
}

pub fn unitEst(arena: Allocator, rows: []const types.Message, u: Unit) !u64 {
    var t: u64 = 0;
    for (rows[u.start..u.end]) |m| t += try estMessage(arena, m);
    return t;
}

/// The first kept unit: the newest always, older ones while they fit.
pub fn planKeep(arena: Allocator, rows: []const types.Message, us: []const Unit, keep_turns: u64, keep_est: u64) !usize {
    var kept: usize = 1;
    var est = try unitEst(arena, rows, us[us.len - 1]);
    var first = us.len - 1;
    while (first > 0 and kept < keep_turns) {
        const e = try unitEst(arena, rows, us[first - 1]);
        if (est + e > keep_est) break;
        est += e;
        first -= 1;
        kept += 1;
    }
    return first;
}

pub const cliff_instruction =
    \\[Context compaction] This conversation is being compacted into a fresh epoch. Everything above — except the original task (pinned automatically) and the final turn right above this message (kept verbatim) — will be replaced by the handoff you write now.
    \\
    \\Do NOT call any tools. Keep internal thinking brief (< 800 words): extract facts directly from the context above without re-solving the task. Write ONLY the structured handoff below — dense operational state, exact literals, no narrative preamble:
    \\
    \\## Completed & Verified
    \\- Files created, edited, or deleted (exact paths and what changed).
    \\- Commands, builds, and tests run with exact outcomes (exit codes, what passed, what remains unverified).
    \\
    \\## Codebase Facts & Invariants
    \\- Exact file paths, symbols, line numbers, config keys, ports, schemas, and values discovered. Quote critical literals verbatim — anything paraphrased is lost. For large files needed later, write `re-read <path>:<start>-<end>`.
    \\
    \\## Dead Ends (Do Not Repeat)
    \\- Carry forward ALL earlier dead ends verbatim, plus every hypothesis, patch, command, or flag tried in this epoch that failed and the exact error/reason why.
    \\
    \\## In Flight & Immediate Next Step
    \\- What the final turn above just did, any active error/blocker, and the exact next tool call to make. (Do not paste raw output from the final turn above — it stays visible verbatim right after this handoff.)
;

pub const handoff_system =
    \\You are writing a technical HANDOFF SUMMARY so a fresh model instance can continue this work seamlessly. Keep internal thinking brief (< 800 words): extract facts directly without re-solving the problem. Write ONLY the structured handoff — no preamble, no markdown fences, no questions:
    \\
    \\## Completed & Verified
    \\- Files created, edited, or deleted (exact paths and what changed).
    \\- Commands, builds, and tests run with exact outcomes (exit codes, what passed, what is unverified).
    \\
    \\## Codebase Facts & Invariants
    \\- Exact file paths, identifiers, line numbers, config flags, and values discovered (quote critical literals verbatim). Note `re-read <path>:<start>-<end>` for anything that must be inspected again.
    \\
    \\## Dead Ends (Do Not Repeat)
    \\- Carry forward ALL earlier dead ends verbatim, plus every approach, patch, command, or flag tried that failed and the exact error/reason why.
    \\
    \\## In Flight & Immediate Next Step
    \\- Most recent step and exact outcome, active blockers, and the exact next actions in order.
;

const h_context = "[Session context — from the SessionStart hook, not the user:]";
const h_task = "[Original task — still to be completed in full:]";
const h_todo = "[Todo state — carried across compaction:]";
const h_harness = "[Harness state — live at compaction:]";
const h_dead = "[Dead ends — cumulative across compactions; do not repeat:]";

fn capChars(arena: Allocator, s: []const u8, n: usize) ![]const u8 {
    if (json.charCount(s) <= n) return s;
    return std.fmt.allocPrint(arena, "{s}…", .{json.prefixChars(s, n)});
}

/// The pinned task: text of the first unit holding user text.
pub fn taskText(arena: Allocator, rows: []const types.Message) !?[]const u8 {
    for (rows) |m| {
        if (m.role != .user or types.hasToolResult(m.content)) continue;
        const t = try types.joinText(arena, m.content);
        if (t.len == 0) continue;
        return try capChars(arena, t, 16_000);
    }
    return null;
}

/// Pins carried from a previous summary (task, todo, ledger).
pub const Pins = struct {
    task: ?[]const u8 = null,
    context: ?[]const u8 = null,
    todo: ?[]const u8 = null,
    dead_ends: ?[]const u8 = null,
};

fn section(s: []const u8, header: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, s, header) orelse return null;
    const start = at + header.len + 1;
    if (start > s.len) return null;
    var end = s.len;
    for ([_][]const u8{ h_context, h_task, h_todo, h_harness, h_dead, "[Handoff — written by", "[Earlier context was compacted." }) |h| {
        if (std.mem.indexOfPos(u8, s, start, h)) |p| end = @min(end, p);
    }
    return std.mem.trimEnd(u8, s[start..end], "\n");
}

pub fn pinsFrom(prev: ?[]const u8) Pins {
    const s = prev orelse return .{};
    return .{ .task = section(s, h_task), .context = section(s, h_context), .todo = section(s, h_todo), .dead_ends = section(s, h_dead) };
}

/// Move `## Dead End…` sections out of the handoff into the ledger.
fn splitDeadEnds(arena: Allocator, handoff: []const u8, prev: ?[]const u8) !struct { handoff: []const u8, ledger: ?[]const u8 } {
    var kept: std.ArrayList(u8) = .empty;
    var entries: std.ArrayList([]const u8) = .empty;
    if (prev) |p| {
        var it = std.mem.splitScalar(u8, p, '\n');
        while (it.next()) |l| if (l.len > 0) try entries.append(arena, l);
    }
    var in_dead = false;
    var lines = std.mem.splitScalar(u8, handoff, '\n');
    var dead_found = false;
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t");
        if (std.mem.startsWith(u8, t, "#")) {
            const low = try std.ascii.allocLowerString(arena, t);
            in_dead = (std.mem.startsWith(u8, low, "## dead end") or std.mem.startsWith(u8, low, "### dead end"));
            if (in_dead) {
                dead_found = true;
                continue;
            }
        }
        if (in_dead) {
            var body = std.mem.trim(u8, t, " \t");
            if (std.mem.startsWith(u8, body, "- ") or std.mem.startsWith(u8, body, "* ")) body = body[2..];
            if (body.len == 0) continue;
            const low = try std.ascii.allocLowerString(arena, std.mem.trimEnd(u8, body, "."));
            const empties = [_][]const u8{ "none", "none yet", "n/a", "nil", "nothing", "no dead ends", "no dead ends yet" };
            var empty = false;
            for (empties) |e| if (std.mem.eql(u8, low, e)) {
                empty = true;
            };
            if (empty) continue;
            const entry = try std.fmt.allocPrint(arena, "- {s}", .{try capChars(arena, body, 600)});
            var dup = false;
            for (entries.items) |x| if (std.ascii.eqlIgnoreCase(x, entry)) {
                dup = true;
            };
            if (!dup) try entries.append(arena, entry);
            continue;
        }
        if (kept.items.len > 0) try kept.append(arena, '\n');
        try kept.appendSlice(arena, line);
    }
    var ledger: ?[]const u8 = null;
    if (entries.items.len > 0) {
        // newest entries within 8,000 characters
        var start: usize = entries.items.len;
        var size: usize = 0;
        while (start > 0) {
            const n = json.charCount(entries.items[start - 1]) + 1;
            if (size + n > 8000) break;
            size += n;
            start -= 1;
        }
        ledger = try std.mem.join(arena, "\n", entries.items[start..]);
    }
    const h = std.mem.trim(u8, kept.items, " \t\r\n");
    return .{ .handoff = if (h.len == 0 and dead_found) handoff else h, .ledger = ledger };
}

/// The epoch summary with a handoff (spec 08 §1.5 "Summary text").
pub fn composeHandoff(arena: Allocator, pins: Pins, harness: ?[]const u8, model: []const u8, handoff_raw: []const u8) ![]const u8 {
    const split = try splitDeadEnds(arena, std.mem.trim(u8, handoff_raw, " \t\r\n"), pins.dead_ends);
    var o: std.ArrayList(u8) = .empty;
    if (pins.context) |c| try o.print(arena, "{s}\n{s}\n", .{ h_context, c });
    if (pins.task) |t| try o.print(arena, "{s}\n{s}\n", .{ h_task, t });
    if (pins.todo) |t| try o.print(arena, "{s}\n{s}\n", .{ h_todo, t });
    if (harness) |h| try o.print(arena, "{s}\n{s}\n", .{ h_harness, h });
    if (split.ledger) |l| try o.print(arena, "{s}\n{s}\n", .{ h_dead, l });
    try o.print(arena, "[Handoff — written by {s} at compaction (turns below are the most recent step(s) executed just before compaction; continue from where they end without re-running them):]\n{s}", .{ model, std.mem.trim(u8, split.handoff, " \t\r\n") });
    return o.toOwnedSlice(arena);
}

fn preview(arena: Allocator, s: []const u8, n: usize) ![]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    const one = try std.mem.replaceOwned(u8, arena, t, "\n", " ");
    return capChars(arena, one, n);
}

/// The stub summary when no handoff text was obtained.
pub fn composeStub(arena: Allocator, pins: Pins, prev: ?[]const u8, dropped: []const types.Message, us: []const Unit) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    if (pins.context) |c| try o.print(arena, "{s}\n{s}\n", .{ h_context, c });
    if (pins.task) |t| try o.print(arena, "{s}\n{s}\n", .{ h_task, t });
    if (prev) |p| if (std.mem.indexOf(u8, p, "[Earlier context was compacted.")) |at| {
        try o.appendSlice(arena, p[at..]);
        try o.append(arena, '\n');
    };
    try o.appendSlice(arena, "[Earlier context was compacted. Dropped turns:]\n");
    var first = true;
    for (us, 1..) |u, k| {
        const rows = dropped[u.start..u.end];
        var body: std.ArrayList(u8) = .empty;
        var speaker: []const u8 = "assistant";
        if (types.hasToolUse(rows[0].content)) {
            speaker = "tool call";
            var calls: std.ArrayList([]const u8) = .empty;
            var rest: std.ArrayList([]const u8) = .empty;
            for (rows) |m| for (m.content) |b| switch (b) {
                .tool_use => |t| try calls.append(arena, try std.fmt.allocPrint(arena, "{s}({s})", .{ t.name, try preview(arena, try json.stringify(arena, t.input), 40) })),
                .tool_result => |t| try rest.append(arena, try preview(arena, t.content, 80)),
                .text => |t| try rest.append(arena, try preview(arena, t.text, 80)),
                else => {},
            };
            try body.appendSlice(arena, try std.mem.join(arena, ", ", calls.items));
            try body.appendSlice(arena, ": ");
            try body.appendSlice(arena, try std.mem.join(arena, " | ", rest.items));
        } else {
            speaker = switch (rows[0].role) {
                .user => "user",
                .assistant => "assistant",
                .system => blk: {
                    const t = try types.joinText(arena, rows[0].content);
                    break :blk if (std.mem.startsWith(u8, t, "<") and std.mem.indexOf(u8, t[0..@min(t.len, 64)], "-hook>") != null) "hook" else "system";
                },
            };
            var texts: std.ArrayList([]const u8) = .empty;
            for (rows) |m| for (m.content) |b| if (b == .text) try texts.append(arena, try preview(arena, b.text.text, 80));
            try body.appendSlice(arena, try std.mem.join(arena, " | ", texts.items));
        }
        if (!first) try o.append(arena, '\n');
        first = false;
        try o.print(arena, "[compacted turn {d} · {s}] {s}", .{ k, speaker, body.items });
    }
    return o.toOwnedSlice(arena);
}

/// The reply text of a summary call: text blocks joined, XML tool-call
/// spans removed, trimmed, capped at 80,000 characters.
pub fn handoffText(arena: Allocator, blocks: []const types.Block) !?[]const u8 {
    var t = try types.joinText(arena, blocks);
    for ([_][2][]const u8{ .{ "<invoke", "</invoke>" }, .{ "<function=", "</function>" }, .{ "<tool_call>", "</tool_call>" } }) |pair| {
        while (std.mem.indexOf(u8, t, pair[0])) |a| {
            const b = std.mem.indexOfPos(u8, t, a, pair[1]) orelse break;
            t = try std.mem.concat(arena, u8, &.{ t[0..a], t[b + pair[1].len ..] });
        }
    }
    const trimmed = std.mem.trim(u8, t, " \t\r\n");
    if (trimmed.len == 0) return null;
    return json.prefixChars(trimmed, 80_000);
}

// ------------------------------------------------------------------ provider errors about size

fn lowerAlloc(arena: Allocator, s: []const u8) ![]u8 {
    return std.ascii.allocLowerString(arena, s);
}

fn numberAfter(s: []const u8, needle: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, s, needle) orelse return null;
    var i = at + needle.len;
    while (i < s.len and s[i] == ' ') i += 1;
    const st = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == st) return null;
    return std.fmt.parseInt(u64, s[st..i], 10) catch null;
}

fn numberBefore(s: []const u8, needle: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, s, needle) orelse return null;
    var e = at;
    while (e > 0 and s[e - 1] == ' ') e -= 1;
    var b = e;
    while (b > 0 and std.ascii.isDigit(s[b - 1])) b -= 1;
    if (b == e) return null;
    return std.fmt.parseInt(u64, s[b..e], 10) catch null;
}

/// `input + max_tokens` overrun: (window, input) when recognisable.
pub fn headroomOverrun(arena: Allocator, body: []const u8) !?struct { window: u64, input: u64 } {
    const low = try lowerAlloc(arena, json.prefixChars(body, 2000));
    const w = numberAfter(low, "maximum context length is") orelse return null;
    const input = numberBefore(low, " in the messages") orelse numberBefore(low, " in your messages") orelse numberBefore(low, " input tokens") orelse numberBefore(low, " prompt tokens") orelse return null;
    if (w < input or w - input < 4096) return null;
    return .{ .window = w, .input = input };
}

/// A context overflow: whether it is one, and the limit it names.
pub fn contextOverflow(arena: Allocator, body: []const u8) !?struct { limit: ?u64 } {
    const low = try lowerAlloc(arena, json.prefixChars(body, 2000));
    const words = [_][]const u8{ "context length", "context_length_exceeded", "range of input length", "too many tokens", "input is too long", "reduce the length", "reduce your prompt" };
    var hit = false;
    for (words) |w| if (std.mem.indexOf(u8, low, w) != null) {
        hit = true;
    };
    var limit: ?u64 = numberAfter(low, "maximum context length is");
    if (limit == null) if (std.mem.indexOf(u8, low, "[1, ")) |at| {
        limit = numberAfter(low[at..], "[1, ");
    };
    if (!hit and limit == null) return null;
    return .{ .limit = limit };
}

// ------------------------------------------------------------------ phase boundary

/// Whether a command line is a build or a test (spec 08 §1.5 verify classifier).
pub fn buildOrTest(line: []const u8) bool {
    var stages = std.mem.tokenizeAny(u8, line, "\n;|&");
    while (stages.next()) |stage| {
        var words = std.mem.tokenizeAny(u8, stage, " \t");
        const first = words.next() orelse continue;
        const bin = if (std.mem.lastIndexOfScalar(u8, first, '/')) |i| first[i + 1 ..] else first;
        const sub = words.next() orelse "";
        const third = words.next() orelse "";
        const eql = std.mem.eql;
        if (eql(u8, bin, "cargo") and (eql(u8, sub, "test") or eql(u8, sub, "build") or eql(u8, sub, "check"))) return true;
        if (eql(u8, bin, "make")) return true;
        if (eql(u8, bin, "npm") or eql(u8, bin, "yarn") or eql(u8, bin, "pnpm") or eql(u8, bin, "bun")) {
            if (eql(u8, sub, "test")) return true;
            if (eql(u8, sub, "run") and (eql(u8, third, "test") or eql(u8, third, "check") or eql(u8, third, "build"))) return true;
        }
        if (eql(u8, bin, "pytest") or eql(u8, bin, "ctest")) return true;
        if (eql(u8, bin, "go") and (eql(u8, sub, "test") or eql(u8, sub, "build") or eql(u8, sub, "vet"))) return true;
        if (eql(u8, bin, "swift") and (eql(u8, sub, "test") or eql(u8, sub, "build"))) return true;
        if (eql(u8, bin, "zig") and eql(u8, sub, "build")) return true;
        for ([_][]const u8{ "tsc", "cmake", "rustc", "gcc", "clang" }) |b| if (eql(u8, bin, b)) return true;
        if ((eql(u8, bin, "python") or eql(u8, bin, "python3")) and eql(u8, sub, "-m") and (eql(u8, third, "pytest") or eql(u8, third, "unittest"))) return true;
    }
    return false;
}

test "trigger table at HEAD defaults" {
    const k: Knobs = .{};
    const cases = [_][3]u64{
        .{ 100_000, 62_500, 52_500 }, .{ 262_144, 186_144, 156_360 }, .{ 1_048_576, 595_979, 500_622 },
        .{ 32_768, 20_480, 17_203 },  .{ 512_000, 316_960, 266_246 },
    };
    for (cases) |c| {
        const b = bound(k, c[0]);
        try std.testing.expectEqual(c[1], b.hard);
        try std.testing.expectEqual(c[2], b.soft);
    }
    const b = bound(k, 100_000);
    try std.testing.expectEqual(@as(u64, 20_000), b.keep_tokens);
    try std.testing.expectEqual(@as(u64, 12_500), b.summary_max);
    try std.testing.expectEqual(@as(u64, 13_653), bound(k, 65_536).keep_tokens);
}

test "overflow recognisers" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const body = "{\"error\":{\"message\":\"This model's maximum context length is 65536 tokens. However, your messages resulted in 70000 tokens.\",\"type\":\"invalid_request_error\",\"code\":\"context_length_exceeded\"}}";
    try std.testing.expect((try headroomOverrun(ar.allocator(), body)) == null);
    try std.testing.expectEqual(@as(?u64, 65536), (try contextOverflow(ar.allocator(), body)).?.limit);
}
