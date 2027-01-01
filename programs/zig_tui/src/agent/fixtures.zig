//! Scripts for the ScriptedAgent, built from the zig_agent conformance recordings
//! (`programs/zig_agent/conformance/scenarios/*/events*.jsonl`, embedded by build.zig).
//! Two short turns are written here instead (prose with a code block, and wide
//! characters): their `usage` lines are copied from the `plain_text` recording, so every
//! number the footer shows still comes from a recorded event.

const std = @import("std");
const scenarios = @import("scenarios");
const scripted = @import("scripted.zig");

const Step = scripted.Step;
const Turn = scripted.Turn;

pub fn recording(arena: std.mem.Allocator, name: []const u8) ![]Step {
    return scripted.fromRecording(arena, scenarios.get(name));
}

/// A recording that pauses on `done awaiting_confirmation`: everything after the pause
/// becomes what an allow plays (a client tool's recorded continuation).
pub fn splitAtPause(arena: std.mem.Allocator, steps: []const Step) ![]Step {
    for (steps, 0..) |s, i| {
        if (s == .emit and std.mem.indexOf(u8, s.emit, "\"reason\":\"awaiting_confirmation\"") != null) {
            return scripted.withDecision(arena, steps[0 .. i + 1], steps[i + 1 ..], &.{});
        }
    }
    return arena.dupe(Step, steps);
}

/// `approval_allow/events.1` with the operator's decision choosing between the two
/// recorded continuations.
pub fn approval(arena: std.mem.Allocator) ![]Step {
    return scripted.withDecision(
        arena,
        try recording(arena, "approval_allow/events.1.jsonl"),
        try recording(arena, "approval_allow/events.2.jsonl"),
        try recording(arena, "approval_deny/events.2.jsonl"),
    );
}

/// `tier_change_mid_turn`: the card from run 1, then run 2 (recorded under yolo). A deny
/// plays the `approval_deny` continuation with this scenario's call id.
pub fn tierChange(arena: std.mem.Allocator) ![]Step {
    const deny_src = try std.mem.replaceOwned(u8, arena, scenarios.get("approval_deny/events.2.jsonl"), "call_r", "call_a");
    return scripted.withDecision(
        arena,
        try recording(arena, "tier_change_mid_turn/events.1.jsonl"),
        try recording(arena, "tier_change_mid_turn/events.2.jsonl"),
        try scripted.fromRecording(arena, deny_src),
    );
}

const plain_usage = "{\"type\":\"usage\",\"tokens_in\":120,\"tokens_out\":3,\"context_tokens\":120,\"cache_read\":0,\"cost_usd\":0.0,\"cost_is_estimate\":true,\"cost_unpriced\":true,\"ttft_ms\":\"<MS>\",\"call\":{\"model\":\"conf-model\",\"input_tokens\":120,\"cache_read\":0,\"cache_write\":0,\"output_tokens\":3,\"cost_usd\":0.0,\"duration_ms\":\"<MS>\",\"stop_reason\":\"end_turn\"}}";

pub const prose_and_code =
    "{\"type\":\"session\",\"id\":\"<UUID_1>\",\"model\":\"conf-model\"}\n" ++
    "{\"type\":\"text\",\"content\":\"The loop adds up every length:\\n\\n```zig\\nfor (items) |it| {\\n\"}\n" ++
    "{\"type\":\"text\",\"content\":\"    total += it.len;\\n}\\n```\\n\"}\n" ++
    "{\"type\":\"text\",\"content\":\"It runs once per item, so it is **linear** in `items.len`.\"}\n" ++
    plain_usage ++ "\n" ++
    "{\"type\":\"done\",\"reason\":\"end_turn\"}\n";

/// Lines that end exactly at, and one column past, the right edge of a 40-column screen
/// (two columns of indent): CJK, emoji (EAW W) and a narrow emoji (U+1F321, EAW N).
pub const wide_text =
    "{\"type\":\"session\",\"id\":\"<UUID_1>\",\"model\":\"conf-model\"}\n" ++
    "{\"type\":\"text\",\"content\":\"yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy\\u4e2d\\n\"}\n" ++
    "{\"type\":\"text\",\"content\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\u4e2d\\n\"}\n" ++
    "{\"type\":\"text\",\"content\":\"\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\ud83d\\ude00\\n\"}\n" ++
    "{\"type\":\"text\",\"content\":\"\\u6e2c\\u8a66 caf\\u00e9 cafe\\u0301 \\ud83c\\udf21 \\u26a0\\ufe0f ok\"}\n" ++
    plain_usage ++ "\n" ++
    "{\"type\":\"done\",\"reason\":\"end_turn\"}\n";

/// The turns `zigix_agent --demo` plays, one per message, then from the start again.
pub fn demo(arena: std.mem.Allocator) ![]Turn {
    var turns: std.ArrayListUnmanaged(Turn) = .empty;
    try turns.append(arena, .{ .steps = try recording(arena, "thinking/events.jsonl") });
    try turns.append(arena, .{ .steps = try scripted.fromRecording(arena, prose_and_code) });
    try turns.append(arena, .{ .steps = try recording(arena, "tool_call_one/events.jsonl") });
    try turns.append(arena, .{ .steps = try approval(arena) });
    try turns.append(arena, .{ .steps = try tierChange(arena) });
    try turns.append(arena, .{ .steps = try recording(arena, "builtins_tour/events.jsonl") });
    try turns.append(arena, .{ .steps = try splitAtPause(arena, try recording(arena, "ffi_steer_mid_turn/events.jsonl")) });
    try turns.append(arena, .{ .steps = try recording(arena, "ffi_cancel/events.jsonl") });
    try turns.append(arena, .{ .steps = try recording(arena, "usage_cache/events.jsonl") });
    try turns.append(arena, .{ .steps = try scripted.fromRecording(arena, wide_text) });
    try turns.append(arena, .{ .steps = try recording(arena, "tool_error/events.jsonl") });
    try turns.append(arena, .{ .steps = try recording(arena, "provider_retry/events.jsonl") });
    return turns.items;
}

test "every embedded recording becomes a script" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (scenarios.files) |f| _ = try scripted.fromRecording(arena.allocator(), f.bytes);
    const turns = try demo(arena.allocator());
    try std.testing.expect(turns.len > 8);
}
