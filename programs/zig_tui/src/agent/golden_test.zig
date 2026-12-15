//! Headless golden suite: the agent frontend driven by the ScriptedAgent replaying the
//! zig_agent conformance recordings, every frame rendered by the differential renderer and
//! applied to the test VT, and chosen screens compared with checked-in goldens
//! (`goldens/*.txt`: text rows, one style letter per cell, the legend). No TTY.
//!
//! Every frame is also checked on its own: the VT screen must equal the buffer the app
//! drew, cell for cell, with no autowrap, no scroll and no sequence the VT does not know.
//! Time is virtual: `advance` steps 10 ms at a time, releasing what the script has due
//! and resolving a lone ESC after the 50 ms escape timeout, exactly as the terminal loop
//! does.
//!
//! `zig build test -Dgolden-dump=true` prints every screen instead of comparing
//! (tools/update_goldens.py writes them).

const std = @import("std");
const build_options = @import("build_options");
const core = @import("../core/core.zig");
const Renderer = @import("../render/renderer.zig").Renderer;
const Vt = @import("../testing/vt.zig").Vt;
const input = @import("../input/input.zig");
const App = @import("app.zig").App;
const scripted = @import("scripted.zig");
const fixtures = @import("fixtures.zig");
const store_mod = @import("store.zig");
const ev = @import("event.zig");
const scenarios = @import("scenarios");

const escape_timeout_ms = input.parser.default_escape_timeout_ms;
const step_ms = 10;

const Harness = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    agent: *scripted.ScriptedAgent,
    store: *store_mod.MemoryStore,
    app: *App,
    renderer: Renderer,
    vt: Vt,
    buf: core.Buffer,
    parser: input.Parser = .{},
    held_since: ?u64 = null,
    now: u64 = 0,
    frames: u32 = 0,
    /// The first frame that went wrong; reported after the golden comparison, so a
    /// mutation that changes the screen names the golden it breaks.
    problem: ?anyerror = null,

    fn init(allocator: std.mem.Allocator, w: u16, h: u16, turns: []const scripted.Turn, opts: scripted.Options) !*Harness {
        const self = try allocator.create(Harness);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .agent = try allocator.create(scripted.ScriptedAgent),
            .store = try allocator.create(store_mod.MemoryStore),
            .app = try allocator.create(App),
            .renderer = Renderer.init(allocator),
            .vt = try Vt.init(allocator, w, h),
            .buf = try core.Buffer.init(allocator, w, h),
        };
        self.agent.* = scripted.ScriptedAgent.init(allocator, turns, opts);
        self.store.* = store_mod.MemoryStore.init(allocator);
        self.app.* = App.init(allocator, self.agent.agentHost(), self.store.store());
        try self.frame();
        return self;
    }

    fn deinit(self: *Harness) void {
        self.app.deinit();
        self.agent.deinit();
        self.store.deinit();
        self.renderer.deinit();
        self.vt.deinit();
        self.buf.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.app);
        self.allocator.destroy(self.agent);
        self.allocator.destroy(self.store);
        self.allocator.destroy(self);
    }

    /// Bytes from the keyboard, as one read.
    fn keys(self: *Harness, bytes: []const u8) !void {
        for (bytes) |b| {
            if (self.parser.feed(b)) |e| self.app.handleEvent(e);
        }
        self.held_since = if (self.parser.pending()) self.now else null;
        self.app.pumpAgent();
        try self.frame();
    }

    /// Let `ms` of virtual time pass, a frame every step.
    fn advance(self: *Harness, ms: u64) !void {
        var left = ms;
        while (left > 0) {
            const d = @min(left, step_ms);
            left -= d;
            self.now += d;
            if (self.held_since) |since| {
                if (self.now >= since + escape_timeout_ms) {
                    self.held_since = null;
                    if (self.parser.timeout()) |e| self.app.handleEvent(e);
                }
            }
            _ = self.agent.agentHost().pump(self.now);
            self.app.pumpAgent();
            try self.frame();
        }
    }

    /// Advance until the agent has released `n` more events (by count of lines handed out).
    fn advanceEvents(self: *Harness, n: usize) !void {
        var seen: usize = 0;
        var guard: usize = 0;
        while (seen < n) : (guard += 1) {
            if (guard > 10_000) return error.ScriptStalled;
            self.now += step_ms;
            _ = self.agent.agentHost().pump(self.now);
            seen += self.agent.queued();
            self.app.pumpAgent();
            try self.frame();
        }
    }

    /// Advance until the script has nothing due (the turn ended, held, or paused).
    fn settle(self: *Harness) !void {
        var guard: usize = 0;
        while (guard < 10_000) : (guard += 1) {
            _ = self.agent.agentHost().pump(self.now);
            self.app.pumpAgent();
            try self.frame();
            // Asked again after the app reacted: answering a card resumes the script.
            const next = self.agent.agentHost().pump(self.now);
            if (next == null and self.agent.queued() == 0) return;
            self.now += step_ms;
        }
        return error.ScriptStalled;
    }

    fn resize(self: *Harness, w: u16, h: u16) !void {
        try self.buf.resize(w, h);
        try self.vt.resize(w, h);
        try self.renderer.handleResize(w, h);
        try self.frame();
    }

    fn frame(self: *Harness) !void {
        self.app.draw(&self.buf);
        self.renderer.setCursor(self.app.cursor);
        const bytes = try self.renderer.frame(&self.buf);
        self.vt.feed(bytes);
        self.frames += 1;
        if (self.problem != null) return;
        if (self.vt.errors.items.len != 0) {
            std.debug.print("frame {d}: terminal errors:\n{s}", .{ self.frames, self.vt.errors.items });
            self.problem = error.TerminalErrors;
        } else if (self.vt.wraps != 0 or self.vt.scrolls != 0) {
            std.debug.print("frame {d}: {d} wraps, {d} scrolls\n", .{ self.frames, self.vt.wraps, self.vt.scrolls });
            self.problem = error.TerminalMoved;
        } else if (self.vt.diff(&self.buf)) |at| {
            std.debug.print("frame {d}: terminal differs from the frame at {d},{d}\n", .{ self.frames, at.x, at.y });
            self.problem = error.TornFrame;
        }
    }

    /// Every frame so far reached the terminal whole.
    fn check(self: *Harness) !void {
        if (self.problem) |e| return e;
    }

    fn screenText(self: *Harness) ![]u8 {
        return self.vt.text(self.arena.allocator());
    }

    fn expectGolden(self: *Harness, comptime name: []const u8) !void {
        const got = try self.vt.dump(self.allocator);
        defer self.allocator.free(got);
        if (build_options.golden_dump) {
            std.debug.print("=== GOLDEN {s} ===\n{s}=== END ===\n", .{ name, got });
            return;
        }
        const want = @embedFile("goldens/" ++ name ++ ".txt");
        if (std.mem.eql(u8, want, got)) return self.check();
        var wl = std.mem.splitScalar(u8, want, '\n');
        var gl = std.mem.splitScalar(u8, got, '\n');
        var line: usize = 1;
        while (true) : (line += 1) {
            const a = wl.next();
            const b = gl.next();
            if (a == null and b == null) break;
            if (a == null or b == null or !std.mem.eql(u8, a.?, b.?)) {
                std.debug.print("golden {s} differs at line {d}:\n  want: {s}\n  got:  {s}\n", .{ name, line, a orelse "(end)", b orelse "(end)" });
                break;
            }
        }
        return error.GoldenMismatch;
    }
};

fn oneTurn(arena: std.mem.Allocator, steps: []scripted.Step) ![]scripted.Turn {
    const turns = try arena.alloc(scripted.Turn, 1);
    turns[0] = .{ .steps = steps };
    return turns;
}

const timed: scripted.Options = .{ .text_delay_ms = 40, .event_delay_ms = 40 };

fn footer(text: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, text, "\n");
    const nl = std.mem.lastIndexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    return trimmed[nl + 1 ..];
}

test "golden: thinking streams, then the answer; the footer shows the recorded usage" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "thinking/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 80, 24, turns, timed);
    defer h.deinit();
    try h.keys("What is 2+2?\r");
    try h.advanceEvents(2); // session, first thinking delta
    try h.expectGolden("thinking_streaming");
    try h.settle();
    try h.expectGolden("thinking_done");
    // The recorded usage: output 25 with 20 reasoning, unpriced, prompt 130 of 200,000.
    const f = footer(try h.screenText());
    try std.testing.expect(std.mem.indexOf(u8, f, "prompt 130 \u{00B7} cached 0 \u{00B7} out 25 (20 reasoning) \u{00B7} unpriced \u{00B7} ctx <0.1%") != null);
}

test "golden: prose and a fenced code block stream in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try scripted.fromRecording(arena.allocator(), fixtures.prose_and_code));
    var h = try Harness.init(std.testing.allocator, 60, 16, turns, timed);
    defer h.deinit();
    try h.keys("How does the loop work?\r");
    try h.advanceEvents(2); // session, first text delta: the code block is still open
    try h.expectGolden("prose_code_streaming");
    try h.settle();
    try h.expectGolden("prose_code_done");
}

test "golden: a read_file tool card with its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "tool_call_one/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 72, 18, turns, timed);
    defer h.deinit();
    try h.keys("What is in notes.txt?\r");
    try h.advanceEvents(3); // session, tool_start, input progress
    try h.expectGolden("tool_streaming_input");
    try h.settle();
    try h.expectGolden("tool_done");
}

test "golden: approval card, allowed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.approval(arena.allocator()));
    var h = try Harness.init(std.testing.allocator, 80, 24, turns, timed);
    defer h.deinit();
    try h.keys("Run the command.\r");
    try h.settle();
    try std.testing.expectEqual(@import("app.zig").Phase.asking, h.app.phase);
    try h.expectGolden("approval_prompt");
    try h.keys("a");
    try h.settle();
    try std.testing.expectEqual(@import("app.zig").Phase.idle, h.app.phase);
    try h.expectGolden("approval_allowed");
}

test "golden: approval card, denied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.approval(arena.allocator()));
    var h = try Harness.init(std.testing.allocator, 80, 24, turns, timed);
    defer h.deinit();
    try h.keys("Run the command.\r");
    try h.settle();
    try h.keys("d");
    try h.settle();
    try h.expectGolden("approval_denied");
}

test "golden: switching the tier to auto mid-turn answers the waiting card" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.tierChange(arena.allocator()));
    var h = try Harness.init(std.testing.allocator, 80, 24, turns, timed);
    defer h.deinit();
    try h.keys("Run both.\r");
    try h.settle();
    try h.expectGolden("tier_prompt_rw");
    try h.keys("\x1b[Z"); // Shift+Tab: rw -> auto
    try std.testing.expectEqual(@import("host.zig").Tier.auto, h.app.tier);
    try std.testing.expectEqual(@import("host.zig").Tier.auto, h.agent.tier);
    try h.settle();
    try h.expectGolden("tier_switched_auto");
}

test "golden: Esc cancels the running turn after the escape timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "ffi_cancel/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 60, 12, turns, timed);
    defer h.deinit();
    try h.keys("Write a long story.\r");
    try h.settle(); // the stream holds after "Once upon"
    // An arrow key whose bytes arrive in two reads 20 ms apart is not an Esc.
    try h.keys("\x1b");
    try h.advance(20);
    try h.keys("[A");
    try h.advance(100);
    try h.expectGolden("cancel_holding");
    try std.testing.expectEqual(@import("app.zig").Phase.running, h.app.phase);
    try h.keys("\x1b");
    try h.advance(40); // still inside the escape timeout: nothing yet
    try std.testing.expectEqual(@import("app.zig").Phase.running, h.app.phase);
    try h.advance(20);
    try h.settle();
    try h.expectGolden("cancel_done");
    try std.testing.expectEqual(@import("app.zig").Phase.idle, h.app.phase);
}

test "golden: typing while the agent works steers the next iteration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const steps = try fixtures.splitAtPause(arena.allocator(), try fixtures.recording(arena.allocator(), "ffi_steer_mid_turn/events.jsonl"));
    const turns = try oneTurn(arena.allocator(), steps);
    var h = try Harness.init(std.testing.allocator, 72, 20, turns, timed);
    defer h.deinit();
    try h.keys("What time is it in Paris?\r");
    try h.advanceEvents(2); // session, tool_start: the first call is streaming
    try h.keys("Also tell me the date.\r");
    try h.expectGolden("steer_queued");
    try h.settle();
    try h.expectGolden("steer_folded");
    // The steer reached the model as the operator typed it.
    try std.testing.expect(std.mem.indexOf(u8, try h.screenText(), "\u{21B3} Also tell me the date.\n") != null);
}

test "golden: resizing in the middle of a stream leaves no torn or stale cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try scripted.fromRecording(arena.allocator(), fixtures.prose_and_code));
    var h = try Harness.init(std.testing.allocator, 80, 24, turns, timed);
    defer h.deinit();
    try h.keys("How does the loop work?\r");
    try h.advanceEvents(2);
    try h.resize(44, 14);
    try h.expectGolden("resize_narrow");
    try h.advanceEvents(1);
    try h.resize(100, 30);
    try h.settle();
    try h.expectGolden("resize_wide");
    try std.testing.expectEqual(@as(u32, 3), h.renderer.full_repaints);
}

test "golden: wide characters and emoji at the right edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try scripted.fromRecording(arena.allocator(), fixtures.wide_text));
    var h = try Harness.init(std.testing.allocator, 40, 16, turns, timed);
    defer h.deinit();
    try h.keys("Show wide text.\r");
    try h.settle();
    // The composer too: a CJK line that reaches the right edge wraps whole characters.
    try h.keys("\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{4E2D}\u{6587}\u{1F600}x");
    try h.expectGolden("wide_edge");
}

test "golden: the session picker lists sessions and resumes the chosen one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const turns = try a.alloc(scripted.Turn, 2);
    turns[0] = .{ .steps = try fixtures.recording(a, "plain_text/events.jsonl") };
    turns[1] = .{ .steps = try fixtures.recording(a, "session_resume/events.2.jsonl") };
    var h = try Harness.init(std.testing.allocator, 72, 20, turns, timed);
    defer h.deinit();
    try h.agent.addSession(.{ .id = "0b6f2c1e-1d2a-4c8e-9a51-6f4d2b7c9e10", .model = "conf-model", .title = "Remember the word kiwi." });
    try h.agent.addSession(.{ .id = "7c1e9d44-52b0-4f3a-8e2d-1a9b3c5d7e6f", .model = "deepseek-chat", .title = "Summarise the release notes" });
    try h.keys("Hello.\r");
    try h.settle();
    try h.keys("\x0f"); // Ctrl+O
    try h.expectGolden("picker_open");
    try h.keys("kiwi");
    try h.keys("\r");
    try std.testing.expectEqualStrings("0b6f2c1e-1d2a-4c8e-9a51-6f4d2b7c9e10", h.app.session_id.?);
    try h.keys("Which word?\r");
    try h.settle();
    try h.expectGolden("picker_resumed");
}

test "golden: footer numbers come from the usage_cache recording" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "usage_cache/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 100, 10, turns, timed);
    defer h.deinit();
    try h.keys("Hi.\r");
    try h.settle();
    try h.expectGolden("footer_usage_cache");
    // From the recorded line: context_tokens 5600, cache_read 4000, call.output_tokens 7,
    // call.cost_usd 0.0005574 (estimate), 5600 / 200,000 = 2.8%, session cost 0.0005574.
    var line_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer line_arena.deinit();
    var it = std.mem.splitScalar(u8, scenarios.get("usage_cache/events.jsonl"), '\n');
    var usage: ?ev.Usage = null;
    while (it.next()) |l| {
        if (l.len == 0) continue;
        const e = try ev.parse(line_arena.allocator(), l);
        if (e == .usage) usage = e.usage;
    }
    const u = usage.?;
    const want = try std.fmt.allocPrint(arena.allocator(), "prompt {s} \u{00B7} cached {s} \u{00B7} out {d} \u{00B7} ${d} est \u{00B7} ctx 2.8% \u{00B7} \u{03A3} ${d}", .{
        "5,600", "4,000", u.call.?.output_tokens, u.call.?.cost_usd, u.cost_usd,
    });
    try std.testing.expectEqual(@as(u64, 5600), u.context_tokens);
    try std.testing.expect(std.mem.endsWith(u8, footer(try h.screenText()), want));
}

test "golden: builtins tour, run_command cards in argv and pipeline form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "builtins_tour/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 100, 44, turns, .{ .text_delay_ms = 5, .event_delay_ms = 5 });
    defer h.deinit();
    try h.keys("Tour the builtins.\r");
    try h.settle();
    try h.expectGolden("builtins_tour");
}

test "golden: tool errors and an unknown tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "tool_error/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 80, 20, turns, timed);
    defer h.deinit();
    try h.keys("Read missing.txt.\r");
    try h.settle();
    try h.expectGolden("tool_error");
}

test "steer typed into a turn that then ends comes back to the composer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "plain_text/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 60, 12, turns, timed);
    defer h.deinit();
    try h.keys("Say hello.\r");
    try h.advanceEvents(2); // session, first text: past the only steer point
    try h.keys("and wave\r");
    try h.settle();
    try std.testing.expectEqual(@import("app.zig").Phase.idle, h.app.phase);
    try std.testing.expectEqualStrings("and wave", h.app.composer.text.items);
    try h.check();
}

test "interject cuts the stream and folds the text in now" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const turns = try oneTurn(arena.allocator(), try fixtures.recording(arena.allocator(), "ffi_cancel/events.jsonl"));
    var h = try Harness.init(std.testing.allocator, 60, 12, turns, timed);
    defer h.deinit();
    try h.keys("Write a long story.\r");
    try h.settle();
    try h.keys("Make it short.\x07"); // Ctrl+G
    try h.settle();
    try std.testing.expectEqual(@import("app.zig").Phase.idle, h.app.phase);
    const text = try h.screenText();
    try std.testing.expect(std.mem.indexOf(u8, text, "\u{21B3} Make it short.\n") != null);
    try h.check();
}
