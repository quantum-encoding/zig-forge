//! The agent frontend's state and behaviour, with no I/O of its own: input events go in
//! through `handleEvent`, agent events through `pumpAgent`, and `draw` paints a frame into a
//! buffer. The terminal loop (`main.zig`) and the headless test harness drive the same App.
//!
//! Turn control follows the spec: an operator message starts a turn; `done
//! awaiting_confirmation` hands the staged cards to the host, which answers them in the
//! order they were staged (`07` §1.9), each through the tier matrix at the moment it is
//! answered (`07` §1.10): confirm, reject, or ask the operator; the runtime resumes after
//! the last one. Text typed while a turn runs is a steer (`03` §1.6); Ctrl+G interjects.

const std = @import("std");
const core = @import("../core/core.zig");
const input = @import("../input/input.zig");
const host_mod = @import("host.zig");
const ev = @import("event.zig");
const tr = @import("transcript.zig");
const view = @import("view.zig");
const Splash = @import("splash.zig").Splash;
const store_mod = @import("store.zig");
const Composer = @import("composer.zig").Composer;

const Buffer = core.Buffer;
const Style = core.Style;
const Position = core.Position;
const AgentHost = host_mod.AgentHost;
const Tier = host_mod.Tier;
const theme = view.theme;
const width = core.width;

pub const Phase = enum {
    /// No turn: Enter sends a message.
    idle,
    /// A turn is running: Enter steers, Esc cancels.
    running,
    /// The turn paused on cards and the host is answering them.
    deciding,
    /// A card waits for the operator.
    asking,
};

const Card = struct {
    id: []u8,
    tool: []u8,
    input_json: []u8,
    description: []u8,
    client: bool,
};

const Picker = struct {
    items: std.ArrayListUnmanaged(store_mod.SessionMeta) = .empty,
    sel: usize = 0,
    filter: std.ArrayListUnmanaged(u8) = .empty,
};

pub const App = struct {
    allocator: std.mem.Allocator,
    host: AgentHost,
    store: store_mod.Store,
    transcript: tr.Transcript,
    composer: Composer,
    tier: Tier = .rw,
    phase: Phase = .idle,
    session_id: ?[]u8 = null,
    model: ?[]u8 = null,
    /// The first message of a session not yet named by its `session` event.
    pending_title: ?[]u8 = null,
    usage: ?ev.Usage = null,
    context_window: ?u64 = null,
    cards: std.ArrayListUnmanaged(Card) = .empty,
    /// Why the front card is asked about, and the button in focus.
    ask_reason: ?[]u8 = null,
    ask_allow: bool = false,
    picker: ?Picker = null,
    scroll: usize = 0,
    thinking_collapsed: bool = false,
    cancel_requested: bool = false,
    /// Transient status from `generating` beats.
    status: ?[]u8 = null,
    quit: bool = false,
    redraw: bool = false,
    cursor: ?Position = null,
    frame_arena: std.heap.ArenaAllocator,
    event_arena: std.heap.ArenaAllocator,
    pending_ctrl_c: bool = false,
    /// Shown until the transcript has an entry.
    splash: Splash = .{},

    pub fn init(allocator: std.mem.Allocator, agent: AgentHost, store: store_mod.Store) App {
        var self = App{
            .allocator = allocator,
            .host = agent,
            .store = store,
            .transcript = tr.Transcript.init(allocator),
            .composer = Composer.init(allocator),
            .frame_arena = std.heap.ArenaAllocator.init(allocator),
            .event_arena = std.heap.ArenaAllocator.init(allocator),
        };
        self.context_window = agent.contextWindow();
        agent.setTier(self.tier);
        return self;
    }

    pub fn deinit(self: *App) void {
        self.transcript.deinit();
        self.composer.deinit();
        for (self.cards.items) |c| self.freeCard(c);
        self.cards.deinit(self.allocator);
        inline for (.{ "session_id", "model", "pending_title", "ask_reason", "status" }) |f| {
            if (@field(self, f)) |s| self.allocator.free(s);
        }
        self.closePicker();
        self.frame_arena.deinit();
        self.event_arena.deinit();
    }

    fn freeCard(self: *App, c: Card) void {
        self.allocator.free(c.id);
        self.allocator.free(c.tool);
        self.allocator.free(c.input_json);
        self.allocator.free(c.description);
    }

    fn setOwned(self: *App, slot: *?[]u8, value: ?[]const u8) void {
        if (slot.*) |old| self.allocator.free(old);
        slot.* = if (value) |v| (self.allocator.dupe(u8, v) catch null) else null;
    }

    fn notice(self: *App, kind: tr.Kind, comptime fmt: []const u8, args: anytype) void {
        self.transcript.addFmt(kind, fmt, args) catch {};
    }

    pub fn setTier(self: *App, tier: Tier) void {
        self.tier = tier;
        self.host.setTier(tier);
        // A card already waiting is answered under the tier in force now (07 §1.10).
        if (self.phase == .asking) self.decideFront();
    }

    // ---- operator input -------------------------------------------------------------

    pub fn handleEvent(self: *App, e: input.Event) void {
        switch (e) {
            .key => |k| self.onKey(k),
            .paste => |text| {
                if (self.picker) |*p| {
                    p.filter.appendSlice(self.allocator, text) catch {};
                    p.sel = 0;
                } else if (self.phase != .asking) {
                    self.composer.paste(text) catch {};
                }
            },
            .mouse => |m| switch (m.kind) {
                .scroll_up => self.scroll += 3,
                .scroll_down => self.scroll -|= 3,
                else => {},
            },
            else => {},
        }
    }

    fn onKey(self: *App, k: input.KeyEvent) void {
        const ctrl = k.modifiers.ctrl;
        const was_ctrl_c = self.pending_ctrl_c;
        self.pending_ctrl_c = false;
        if (self.picker != null) return self.pickerKey(k);
        if (self.phase == .asking) return self.askKey(k);

        switch (k.key) {
            .special => |s| switch (s) {
                .enter => {
                    if (k.modifiers.alt or k.modifiers.shift) {
                        self.composer.insert("\n") catch {};
                    } else {
                        self.submit();
                    }
                },
                .escape => if (self.phase == .running) self.cancelTurn(),
                .backtab => self.setTier(self.tier.next()),
                .tab => self.composer.insert("\t") catch {},
                .backspace => if (k.modifiers.alt) self.composer.deleteWord() else self.composer.backspace(),
                .delete => self.composer.delete(),
                .left => self.composer.left(),
                .right => self.composer.right(),
                .home => self.composer.home(),
                .end => if (ctrl) {
                    self.scroll = 0;
                } else self.composer.end(),
                .up => if (self.composer.onFirstLine()) self.composer.historyPrev(self.store.history()) catch {} else self.composer.up(),
                .down => if (self.composer.onLastLine()) self.composer.historyNext(self.store.history()) catch {} else self.composer.down(),
                .page_up => self.scroll += 10,
                .page_down => self.scroll -|= 10,
                else => {},
            },
            .char => |c| {
                if (ctrl) {
                    switch (c) {
                        'c' => {
                            if (self.phase == .running) {
                                self.cancelTurn();
                            } else if (!self.composer.isEmpty()) {
                                self.composer.clear();
                            } else if (was_ctrl_c) {
                                self.quit = true;
                            } else {
                                self.pending_ctrl_c = true;
                                self.notice(.info, "press Ctrl+C again to quit", .{});
                            }
                        },
                        'd' => if (self.composer.isEmpty() and self.phase == .idle) {
                            self.quit = true;
                        } else self.composer.delete(),
                        'a' => self.composer.home(),
                        'e' => self.composer.end(),
                        'b' => self.composer.left(),
                        'f' => self.composer.right(),
                        'w' => self.composer.deleteWord(),
                        'u' => self.composer.killToStart(),
                        'k' => self.composer.killToEnd(),
                        'p' => self.composer.historyPrev(self.store.history()) catch {},
                        'n' => self.composer.historyNext(self.store.history()) catch {},
                        'g' => self.interjectNow(),
                        'o' => self.openPicker(),
                        't' => {
                            self.thinking_collapsed = !self.thinking_collapsed;
                            self.transcript.version += 1;
                        },
                        'l' => self.redraw = true,
                        else => {},
                    }
                    return;
                }
                if (k.modifiers.alt) return;
                self.composer.insertCodepoint(c) catch {};
            },
        }
    }

    /// Enter: a line ending in a backslash continues on a new line; otherwise send it
    /// (idle) or steer with it (a turn is running or paused).
    fn submit(self: *App) void {
        const t = self.composer.text.items;
        if (self.composer.caret == t.len and t.len > 0 and t[t.len - 1] == '\\') {
            self.composer.backspace();
            self.composer.insert("\n") catch {};
            return;
        }
        if (std.mem.trim(u8, t, " \t\n").len == 0) return;
        const text = self.composer.take() catch return;
        defer self.allocator.free(text);
        self.store.appendHistory(text) catch {};
        self.scroll = 0;
        switch (self.phase) {
            .idle => self.startTurn(text),
            .running, .deciding => {
                self.host.steer(text) catch |err| return self.notice(.err, "steer failed: {s}", .{@errorName(err)});
                self.transcript.add(.queued_steer, text) catch {};
            },
            .asking => {},
        }
    }

    fn startTurn(self: *App, text: []const u8) void {
        self.transcript.add(.user, text) catch {};
        self.host.startTurn(self.session_id, text) catch |err| {
            self.notice(.err, "could not start the turn: {s}", .{@errorName(err)});
            return;
        };
        if (self.session_id == null) self.setOwned(&self.pending_title, text);
        self.phase = .running;
        self.cancel_requested = false;
    }

    fn cancelTurn(self: *App) void {
        if (self.cancel_requested) return;
        self.cancel_requested = true;
        self.host.cancel();
    }

    fn interjectNow(self: *App) void {
        if (self.phase != .running) return self.submit();
        const t = std.mem.trim(u8, self.composer.text.items, " \t\n");
        if (t.len == 0) return;
        const text = self.composer.take() catch return;
        defer self.allocator.free(text);
        self.store.appendHistory(text) catch {};
        self.host.interject(text) catch |err| switch (err) {
            error.Unsupported => {
                self.notice(.info, "this runtime cannot interject; sent as a steer", .{});
                self.host.steer(text) catch |e2| return self.notice(.err, "steer failed: {s}", .{@errorName(e2)});
            },
            else => return self.notice(.err, "interject failed: {s}", .{@errorName(err)}),
        };
        self.transcript.add(.queued_steer, text) catch {};
    }

    // ---- cards ----------------------------------------------------------------------

    fn askKey(self: *App, k: input.KeyEvent) void {
        switch (k.key) {
            .char => |c| {
                if (k.modifiers.ctrl) {
                    if (c == 'c') self.answer(false);
                    return;
                }
                switch (c) {
                    'a', 'y', 'A', 'Y' => self.answer(true),
                    'd', 'n', 'D', 'N' => self.answer(false),
                    else => {},
                }
            },
            .special => |s| switch (s) {
                .left, .right, .tab => {
                    self.ask_allow = !self.ask_allow;
                    self.transcript.version += 1;
                },
                .enter => self.answer(self.ask_allow),
                .escape => self.answer(false),
                .backtab => self.setTier(self.tier.next()),
                .page_up => self.scroll += 10,
                .page_down => self.scroll -|= 10,
                else => {},
            },
        }
    }

    fn answer(self: *App, allow: bool) void {
        if (self.cards.items.len == 0) return;
        const card = self.cards.items[0];
        const sid = self.session_id orelse "";
        const decision: host_mod.Decision = if (allow) .allow else .{ .deny = null };
        self.setOwned(&self.ask_reason, null);
        self.phase = .deciding;
        self.host.confirm(sid, card.id, decision) catch |err| {
            self.notice(.err, "could not answer the card: {s}", .{@errorName(err)});
            return;
        };
        if (self.transcript.findTool(card.id)) |t| self.transcript.setNote(t, if (allow) "allowed by you" else "denied by you") catch {};
    }

    /// Answer the front card through the matrix, or ask.
    fn decideFront(self: *App) void {
        if (self.cards.items.len == 0) {
            self.phase = .running;
            return;
        }
        const card = self.cards.items[0];
        const sid = self.session_id orelse "";
        const tool = self.transcript.findTool(card.id);
        if (card.client) {
            // zigix_agent registers no client tools; a runtime that hands one out gets it back
            // without a result (`{"error":"no client result"}`, 07 §1.6).
            self.phase = .deciding;
            self.host.confirm(sid, card.id, .allow) catch |err| return self.notice(.err, "could not answer the host tool: {s}", .{@errorName(err)});
            if (tool) |t| self.transcript.setNote(t, "host tool, answered by the agent host") catch {};
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const verdict = self.host.decide(.{ .id = card.id, .tool = card.tool, .input_json = card.input_json, .description = card.description }, self.tier);
        switch (verdict) {
            .confirm => {
                self.phase = .deciding;
                self.setOwned(&self.ask_reason, null);
                self.host.confirm(sid, card.id, .allow) catch |err| return self.notice(.err, "could not answer the card: {s}", .{@errorName(err)});
                if (tool) |t| {
                    const note = std.fmt.allocPrint(arena.allocator(), "allowed by tier {s}", .{self.tier.label()}) catch "allowed";
                    self.transcript.setNote(t, note) catch {};
                }
            },
            .reject => |reason| {
                self.phase = .deciding;
                self.setOwned(&self.ask_reason, null);
                self.host.confirm(sid, card.id, .{ .deny = reason }) catch |err| return self.notice(.err, "could not answer the card: {s}", .{@errorName(err)});
                if (tool) |t| self.transcript.setNote(t, reason) catch {};
            },
            .ask => |why| {
                self.phase = .asking;
                self.setOwned(&self.ask_reason, why);
                self.ask_allow = false;
                self.scroll = 0;
                if (tool) |t| {
                    const note = std.fmt.allocPrint(arena.allocator(), "waiting for you (tier {s})", .{self.tier.label()}) catch "waiting for you";
                    self.transcript.setNote(t, note) catch {};
                }
            },
        }
    }

    // ---- agent events ---------------------------------------------------------------

    /// Apply every event the agent has ready.
    pub fn pumpAgent(self: *App) void {
        while (self.host.nextEvent()) |line| {
            _ = self.event_arena.reset(.retain_capacity);
            const e = ev.parse(self.event_arena.allocator(), line) catch {
                self.notice(.warn, "undecodable event from the agent", .{});
                continue;
            };
            self.onAgentEvent(e);
        }
    }

    fn onAgentEvent(self: *App, e: ev.Event) void {
        switch (e) {
            .generating => |g| {
                const s = std.fmt.allocPrint(self.allocator, "generating, about {d} tokens", .{g.est_tokens}) catch null;
                if (self.status) |old| self.allocator.free(old);
                self.status = s;
                self.transcript.version += 1;
                return;
            },
            .text, .thinking, .tool_start => {
                if (self.status) |old| self.allocator.free(old);
                self.status = null;
            },
            else => {},
        }
        self.transcript.apply(e) catch self.notice(.warn, "out of memory showing an event", .{});
        switch (e) {
            .session => |s| {
                self.setOwned(&self.session_id, s.id);
                self.setOwned(&self.model, s.model);
                if (self.phase == .deciding) self.phase = .running;
                self.store.upsertSession(.{
                    .id = s.id,
                    .model = s.model,
                    .title = self.pending_title orelse "",
                }) catch {};
                self.setOwned(&self.pending_title, null);
            },
            .usage => |u| {
                var copy = u;
                if (copy.call) |*c| {
                    c.model = "";
                    c.stop_reason = null;
                }
                self.usage = copy;
                if (self.session_id) |sid| self.store.upsertSession(.{ .id = sid, .cost_usd = u.cost_usd }) catch {};
            },
            .context_window => |c| self.context_window = c.tokens,
            .compaction => |c| if (c.context_window) |w| {
                self.context_window = w;
            },
            .tool_results_cleared => |c| if (c.context_window) |w| {
                self.context_window = w;
            },
            .action_staged => |s| self.queueCard(s.id, s.tool, s.input, s.description, false),
            .client_tool => |c| self.queueCard(c.id, c.tool, c.input, "", true),
            .action_resolved => |r| {
                var i: usize = 0;
                while (i < self.cards.items.len) : (i += 1) {
                    if (std.mem.eql(u8, self.cards.items[i].id, r.id)) {
                        self.freeCard(self.cards.orderedRemove(i));
                        break;
                    }
                }
                if (self.phase == .deciding or self.phase == .asking) self.decideFront();
            },
            .done => |reason| self.onDone(reason),
            else => {},
        }
    }

    fn queueCard(self: *App, id: []const u8, tool: []const u8, inp: std.json.Value, description: []const u8, client: bool) void {
        const a = self.allocator;
        const json = ev.compactJson(a, inp) catch return;
        const card = Card{
            .id = a.dupe(u8, id) catch return,
            .tool = a.dupe(u8, tool) catch return,
            .input_json = json,
            .description = a.dupe(u8, description) catch return,
            .client = client,
        };
        self.cards.append(a, card) catch self.freeCard(card);
    }

    fn onDone(self: *App, reason: []const u8) void {
        if (self.status) |old| self.allocator.free(old);
        self.status = null;
        self.cancel_requested = false;
        if (std.mem.eql(u8, reason, "awaiting_confirmation")) {
            self.decideFront();
            return;
        }
        self.phase = .idle;
        for (self.cards.items) |c| self.freeCard(c);
        self.cards.clearRetainingCapacity();
        if (!std.mem.eql(u8, reason, "end_turn") and !std.mem.eql(u8, reason, "error")) {
            self.notice(.warn, "turn ended: {s}", .{reason});
        }
        // Steer text that never reached the model comes back to the composer.
        const back = self.host.takePendingSteer(self.allocator) catch return;
        defer {
            for (back) |b| self.allocator.free(b);
            self.allocator.free(back);
        }
        if (back.len == 0) return;
        for (back) |b| {
            if (!self.composer.isEmpty()) self.composer.insert("\n") catch {};
            self.composer.insert(b) catch {};
            // Its queued line goes: it was not delivered.
            var i = self.transcript.entries.items.len;
            while (i > 0) : (i -= 1) {
                const q = &self.transcript.entries.items[i - 1];
                if (q.kind == .queued_steer and std.mem.eql(u8, q.text.items, b)) {
                    var gone = self.transcript.entries.orderedRemove(i - 1);
                    gone.text.deinit(self.allocator);
                    break;
                }
            }
        }
        self.notice(.info, "the turn ended before your steer was read; it is back in the composer", .{});
    }

    // ---- session picker -------------------------------------------------------------

    fn openPicker(self: *App) void {
        if (self.phase != .idle) return;
        var p = Picker{};
        const a = self.allocator;
        p.items.append(a, .{ .id = "", .title = "new session" }) catch return;
        for (self.store.sessions()) |m| p.items.append(a, m) catch {};
        if (self.host.listSessions(a)) |listed| {
            defer a.free(listed);
            outer: for (listed) |s| {
                for (p.items.items) |m| if (std.mem.eql(u8, m.id, s.id)) continue :outer;
                p.items.append(a, .{ .id = s.id, .model = s.model, .title = s.title }) catch {};
            }
        } else |_| {}
        self.picker = p;
    }

    fn closePicker(self: *App) void {
        if (self.picker) |*p| {
            p.items.deinit(self.allocator);
            p.filter.deinit(self.allocator);
        }
        self.picker = null;
    }

    fn pickerMatches(p: *const Picker, m: store_mod.SessionMeta) bool {
        if (p.filter.items.len == 0) return true;
        if (m.id.len == 0) return false;
        return containsIgnoreCase(m.title, p.filter.items) or std.mem.indexOf(u8, m.id, p.filter.items) != null;
    }

    fn containsIgnoreCase(hay: []const u8, needle: []const u8) bool {
        if (needle.len > hay.len) return false;
        var i: usize = 0;
        while (i + needle.len <= hay.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(hay[i .. i + needle.len], needle)) return true;
        }
        return false;
    }

    fn pickerVisible(self: *App, arena: std.mem.Allocator) []store_mod.SessionMeta {
        const p = &self.picker.?;
        var list: std.ArrayListUnmanaged(store_mod.SessionMeta) = .empty;
        for (p.items.items) |m| if (pickerMatches(p, m)) list.append(arena, m) catch {};
        return list.items;
    }

    fn pickerKey(self: *App, k: input.KeyEvent) void {
        const p = &self.picker.?;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const vis = self.pickerVisible(arena.allocator());
        switch (k.key) {
            .special => |s| switch (s) {
                .escape => self.closePicker(),
                .up => p.sel -|= 1,
                .down => if (p.sel + 1 < vis.len) {
                    p.sel += 1;
                },
                .backspace => {
                    if (p.filter.items.len > 0) {
                        var i = p.filter.items.len - 1;
                        while (i > 0 and p.filter.items[i] & 0xC0 == 0x80) i -= 1;
                        p.filter.shrinkRetainingCapacity(i);
                    }
                    p.sel = 0;
                },
                .enter => {
                    if (p.sel < vis.len) self.choose(vis[p.sel]);
                    self.closePicker();
                },
                else => {},
            },
            .char => |c| {
                if (k.modifiers.ctrl) {
                    if (c == 'c' or c == 'o') self.closePicker();
                    return;
                }
                var b: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &b) catch return;
                p.filter.appendSlice(self.allocator, b[0..n]) catch {};
                p.sel = 0;
            },
        }
        self.transcript.version += 1;
    }

    fn choose(self: *App, m: store_mod.SessionMeta) void {
        if (m.id.len == 0) {
            self.setOwned(&self.session_id, null);
            self.usage = null;
            self.notice(.info, "new session", .{});
            return;
        }
        self.setOwned(&self.session_id, m.id);
        if (m.model.len > 0) self.setOwned(&self.model, m.model);
        self.notice(.info, "resuming {s}: {s}", .{ shortId(m.id), m.title });
    }

    fn shortId(id: []const u8) []const u8 {
        return id[0..@min(id.len, 8)];
    }

    // ---- drawing --------------------------------------------------------------------

    /// Paint the whole frame into `buf` and set `cursor`.
    pub fn draw(self: *App, buf: *Buffer) void {
        _ = self.frame_arena.reset(.retain_capacity);
        const a = self.frame_arena.allocator();
        buf.clear();
        self.cursor = null;
        const W = buf.width;
        const H = buf.height;
        if (W < 8 or H < 3) {
            _ = buf.writeStr(0, 0, "too small", theme.dim);
            return;
        }

        const footer_y = H - 1;
        // Composer.
        const comp_cols = W - 2;
        const lay = self.composer.layout(a, comp_cols) catch return;
        const max_rows: usize = @max(1, (H - 2) / 3);
        const comp_rows: u16 = @intCast(@min(lay.rows.len, max_rows));
        const first_row = if (lay.caret_row >= comp_rows) lay.caret_row + 1 - comp_rows else 0;
        const comp_top = footer_y - comp_rows;
        const sep_y = comp_top - 1;

        // Approval box.
        var box_top = sep_y;
        var box_lines: []view.Line = &.{};
        if (self.phase == .asking and self.cards.items.len > 0) {
            box_lines = self.promptLines(a, W - 4) catch &.{};
            const h: u16 = @intCast(@min(box_lines.len + 3, @as(usize, sep_y)));
            box_top = sep_y - h;
        }

        // Transcript.
        const area_h = box_top;
        if (self.onStartScreen()) self.splash.draw(buf, area_h);
        const lines = view.layoutTranscript(a, &self.transcript, W, .{ .thinking_collapsed = self.thinking_collapsed }) catch &.{};
        const max_scroll = if (lines.len > area_h) lines.len - area_h else 0;
        if (self.scroll > max_scroll) self.scroll = max_scroll;
        const end_line = lines.len - self.scroll;
        const start_line = if (end_line > area_h) end_line - area_h else 0;
        for (lines[start_line..end_line], 0..) |line, i| view.drawLine(buf, 0, @intCast(i), line, W);

        if (box_top < sep_y) self.drawPrompt(buf, box_lines, box_top, sep_y - box_top, W);

        // Separator and composer.
        var x: u16 = 0;
        while (x < W) : (x += 1) buf.set(x, sep_y, core.Cell.styled(0x2500, theme.dim));
        if (self.scroll > 0) _ = buf.writeStr(W -| 14, sep_y, " \u{2193} more ", theme.dim);
        const busy = self.phase != .idle;
        for (0..comp_rows) |r| {
            const row = first_row + r;
            const y: u16 = comp_top + @as(u16, @intCast(r));
            const mark: []const u8 = if (row == 0) (if (busy) "\u{21B3} " else "\u{203A} ") else "  ";
            _ = buf.writeStr(0, y, mark, if (busy) theme.steer else theme.user_mark);
            if (row < lay.rows.len) {
                const range = lay.rows[row];
                _ = view.writeClipped(buf, 2, y, tabsAsSpaces(a, self.composer.text.items[range[0]..range[1]]), theme.plain, W);
            }
        }
        if (self.phase != .asking and self.picker == null) {
            self.cursor = .{ .x = @intCast(@min(2 + lay.caret_col, W - 1)), .y = comp_top + @as(u16, @intCast(lay.caret_row - first_row)) };
        }

        self.drawFooter(buf, footer_y, W);
        if (self.picker != null) self.drawPicker(buf, W, sep_y);
    }

    pub fn onStartScreen(self: *const App) bool {
        return self.transcript.entries.items.len == 0;
    }

    fn tabsAsSpaces(a: std.mem.Allocator, s: []const u8) []const u8 {
        if (std.mem.indexOfScalar(u8, s, '\t') == null) return s;
        return std.mem.replaceOwned(u8, a, s, "\t", " ") catch s;
    }

    /// The approval box's text: what would run, and why it is asked when the card's own
    /// description does not already say so.
    fn promptLines(self: *App, a: std.mem.Allocator, cols: u16) ![]view.Line {
        const card = self.cards.items[0];
        var out: std.ArrayListUnmanaged(view.Line) = .empty;
        const tool = self.transcript.findTool(card.id);
        const what = if (tool) |tl|
            (if (tl.command) |cmd| try std.fmt.allocPrint(a, "$ {s}", .{cmd}) else if (tl.path) |p| try std.fmt.allocPrint(a, "{s} {s}", .{ card.tool, p }) else try std.fmt.allocPrint(a, "{s} {s}", .{ card.tool, card.input_json }))
        else
            card.input_json;
        try view.layoutText(a, &out, cols, what, theme.plain, " ");
        if (self.ask_reason) |r| {
            if (std.mem.indexOf(u8, card.description, r) == null) try view.layoutText(a, &out, cols, r, theme.warn, " ");
        }
        return out.items;
    }

    fn drawPrompt(self: *App, buf: *Buffer, lines: []view.Line, top: u16, h: u16, W: u16) void {
        const card = self.cards.items[0];
        const title = std.fmt.allocPrint(self.frame_arena.allocator(), "allow {s}?", .{card.tool}) catch "allow?";
        view.drawBox(buf, .{ .x = 0, .y = top, .width = W, .height = h }, title, theme.frame);
        const inner = h -| 3;
        for (lines[0..@min(lines.len, inner)], 0..) |line, i| view.drawLine(buf, 1, top + 1 + @as(u16, @intCast(i)), line, W - 1);
        const by = top + h - 2;
        var x: u16 = 3;
        x += buf.writeStr(x, by, " Allow (a) ", if (self.ask_allow) theme.button_on else theme.button);
        x += 2;
        x += buf.writeStr(x, by, " Deny (d) ", if (!self.ask_allow) theme.button_on else theme.button);
        const tier_text = std.fmt.allocPrint(self.frame_arena.allocator(), "tier {s}, Shift+Tab", .{self.tier.label()}) catch "";
        const tw: u16 = @intCast(width.stringWidth(tier_text));
        if (x + 2 + tw < W - 2) _ = buf.writeStr(W - 2 - tw, by, tier_text, theme.dim);
    }

    fn drawFooter(self: *App, buf: *Buffer, y: u16, W: u16) void {
        const a = self.frame_arena.allocator();
        const badge = switch (self.tier) {
            .ro => theme.tier_ro,
            .rw => theme.tier_rw,
            .auto => theme.tier_auto,
        };
        var x: u16 = 0;
        x += buf.writeStr(x, y, switch (self.tier) {
            .ro => " ro ",
            .rw => " rw ",
            .auto => " auto ",
        }, badge);
        const state: []const u8 = switch (self.phase) {
            .idle => "ready",
            .running => if (self.cancel_requested) "cancelling" else if (self.status) |s| s else "working",
            .deciding => "answering cards",
            .asking => "approval needed",
        };
        x += 1;
        x += view.writeClipped(buf, x, y, state, if (self.phase == .asking) theme.warn else theme.dim, W);

        const segs = view.footerSegments(a, .{ .usage = self.usage, .context_window = self.context_window }) catch return;
        var n = segs.len;
        while (n > 0) : (n -= 1) {
            const joined = std.mem.join(a, " \u{00B7} ", segs[0..n]) catch return;
            const w: u16 = @intCast(width.stringWidth(joined));
            if (x + 2 + w <= W) {
                _ = buf.writeStr(W - w, y, joined, theme.plain);
                return;
            }
        }
    }

    fn drawPicker(self: *App, buf: *Buffer, W: u16, bottom: u16) void {
        const a = self.frame_arena.allocator();
        const vis = self.pickerVisible(a);
        const p = &self.picker.?;
        if (p.sel >= vis.len and vis.len > 0) p.sel = vis.len - 1;
        const bw: u16 = @min(W -| 4, 72);
        const rows: u16 = @intCast(@min(vis.len, @as(usize, bottom -| 5)));
        const bh: u16 = rows + 4;
        if (bw < 12 or bh > bottom) return;
        const bx = (W - bw) / 2;
        const by = (bottom - bh) / 2;
        view.drawBox(buf, .{ .x = bx, .y = by, .width = bw, .height = bh }, "sessions", theme.picker_frame);
        _ = buf.writeStr(bx + 2, by + 1, "filter: ", theme.dim);
        _ = view.writeClipped(buf, bx + 10, by + 1, p.filter.items, theme.plain, bx + bw - 2);
        const first = if (p.sel >= rows) p.sel + 1 - rows else 0;
        for (0..rows) |i| {
            const idx = first + i;
            if (idx >= vis.len) break;
            const m = vis[idx];
            const y = by + 2 + @as(u16, @intCast(i));
            const st = if (idx == p.sel) theme.selected else theme.plain;
            buf.fill(.{ .x = bx + 1, .y = y, .width = bw - 2, .height = 1 }, core.Cell.styled(' ', st));
            const right = if (m.id.len == 0) "" else std.fmt.allocPrint(a, "{s} {s}", .{ m.model, shortId(m.id) }) catch "";
            const rw: u16 = @intCast(width.stringWidth(right));
            const title_end = bx + bw - 3 - rw;
            _ = view.writeClipped(buf, bx + 2, y, if (m.title.len > 0) m.title else "(untitled)", st, title_end);
            _ = buf.writeStr(bx + bw - 2 - rw, y, right, if (idx == p.sel) st else theme.dim);
        }
    }
};
