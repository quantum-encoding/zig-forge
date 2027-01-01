//! The session record (spec 10): an append-only JSON Lines log, one per
//! session, folded into memory. History for each request is rebuilt from it.

const std = @import("std");
const json = @import("json.zig");
const types = @import("types.zig");
const compaction = @import("compaction.zig");
const host = @import("host.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

pub const Status = enum {
    auto,
    pending,
    confirmed,
    rejected,
    abandoned,

    pub fn parse(s: []const u8) ?Status {
        return std.meta.stringToEnum(Status, s);
    }
};

pub const Action = struct {
    id: []const u8,
    tool: []const u8,
    input: Value,
    status: Status,
    result: ?[]const u8 = null,
    result_client: ?Value = null,
    at_ms: u64 = 0,
    order: u64 = 0,
};

pub const Row = struct {
    seq: f64,
    role: types.Role,
    content: []types.Block,
    at_ms: u64,
};

pub const UsageRec = struct {
    model: []const u8,
    input_tokens: u64,
    output_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    cost_usd: f64,
    estimated: bool,
    unpriced: bool,
    lane: ?[]const u8 = null,
    row_seq: ?f64 = null,
    duration_ms: u64 = 0,
    stop_reason: ?[]const u8 = null,
    ttft_ms: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    compaction: bool = false,
};

pub const missing_result = "{\"error\":\"No result recorded for this tool call: the host stopped before it finished. Do not assume it ran; call it again if it is still needed.\"}";

pub const Session = struct {
    arena: Allocator,
    id: []const u8,
    scope: []const u8,
    model: []const u8,
    effort: ?[]const u8 = null,
    token_budget: ?u64 = null,
    rows: std.ArrayList(Row) = .empty,
    actions: std.StringArrayHashMapUnmanaged(Action) = .empty,
    usage: std.ArrayList(UsageRec) = .empty,
    /// Usage records written before the latest operator message: the
    /// session's totals when its current turn began.
    turn_usage_start: usize = 0,
    before_seq: ?f64 = null,
    summary: ?[]const u8 = null,
    log: ?host.SessionLog = null,
    next_order: u64 = 0,
    /// The last log line had no `\n` (a write the process did not finish).
    torn_tail: bool = false,

    pub fn create(arena: Allocator, id: []const u8, scope: []const u8, model: []const u8, log: ?host.SessionLog, now_ms: u64) !*Session {
        const s = try arena.create(Session);
        s.* = .{ .arena = arena, .id = try arena.dupe(u8, id), .scope = try arena.dupe(u8, scope), .model = try arena.dupe(u8, model), .log = log };
        var o = json.Out.init(arena);
        try o.raw("{\"kind\":\"session\",\"v\":1,\"id\":");
        try o.str(s.id);
        try o.raw(",\"scope\":");
        try o.str(s.scope);
        try o.raw(",\"model\":");
        try o.str(s.model);
        try o.raw(",\"effort\":null,\"token_budget\":null,\"advisor\":false,\"advisor_model\":null,\"forked_from\":null,\"at_ms\":");
        try o.int(now_ms);
        try o.raw("}\n");
        try s.write(o.items());
        return s;
    }

    /// Fold a whole log. An unfinished last line is ignored; any other line
    /// that does not parse is a storage error.
    pub fn load(arena: Allocator, bytes: []const u8, log: ?host.SessionLog) !*Session {
        const s = try arena.create(Session);
        s.* = .{ .arena = arena, .id = "", .scope = "", .model = "", .log = log };
        var start: usize = 0;
        var header = false;
        while (start < bytes.len) {
            const nl = std.mem.indexOfScalarPos(u8, bytes, start, '\n');
            const line = bytes[start .. nl orelse bytes.len];
            const last = nl == null;
            start = if (nl) |n| n + 1 else bytes.len;
            if (std.mem.trim(u8, line, " \r\t").len == 0) continue;
            const v = json.parse(arena, line) catch {
                if (last) {
                    s.torn_tail = true;
                    break;
                }
                return error.CorruptLog;
            };
            if (last) s.torn_tail = true;
            const kind = json.getStr(v, "kind") orelse return error.CorruptLog;
            if (!header) {
                if (!std.mem.eql(u8, kind, "session")) return error.CorruptLog;
                const ver = json.getU64(v, "v") orelse 0;
                if (ver > 1) return error.NewerLogVersion;
                s.id = json.getStr(v, "id") orelse "";
                s.scope = json.getStr(v, "scope") orelse "";
                s.model = json.getStr(v, "model") orelse "";
                s.effort = json.getStr(v, "effort");
                s.token_budget = json.getU64(v, "token_budget");
                header = true;
                continue;
            }
            try s.apply(kind, v);
        }
        if (!header) return error.CorruptLog;
        return s;
    }

    fn apply(s: *Session, kind: []const u8, v: Value) !void {
        const eql = std.mem.eql;
        if (eql(u8, kind, "settings")) {
            if (v.object.get("effort")) |e| s.effort = if (e == .string) e.string else null;
            if (v.object.get("token_budget")) |e| s.token_budget = json.asU64(e);
            if (json.getStr(v, "model")) |m| s.model = m;
        } else if (eql(u8, kind, "message")) {
            const seq = json.asF64(json.get(v, "seq") orelse return error.CorruptLog) orelse return error.CorruptLog;
            const role = std.meta.stringToEnum(types.Role, json.getStr(v, "role") orelse "") orelse return error.CorruptLog;
            const arr = json.getArr(v, "content") orelse return error.CorruptLog;
            const blocks = try s.arena.alloc(types.Block, arr.len);
            for (arr, 0..) |b, i| blocks[i] = try types.readBlock(s.arena, b);
            s.insertSorted(.{ .seq = seq, .role = role, .content = blocks, .at_ms = json.getU64(v, "at_ms") orelse 0 });
            if (types.isOperatorMessage(.{ .role = role, .content = blocks })) s.turn_usage_start = s.usage.items.len;
        } else if (eql(u8, kind, "action")) {
            const id = json.getStr(v, "id") orelse return error.CorruptLog;
            if (s.actions.get(id)) |old| if (old.status != .pending and old.status != .auto) return;
            const order = if (s.actions.get(id)) |old| old.order else s.nextOrder();
            try s.actions.put(s.arena, id, .{
                .id = id,
                .tool = json.getStr(v, "tool") orelse "",
                .input = json.get(v, "input") orelse .null,
                .status = Status.parse(json.getStr(v, "status") orelse "") orelse return error.CorruptLog,
                .result = json.getStr(v, "result"),
                .result_client = if (json.get(v, "result_client")) |x| (if (x == .null) null else x) else null,
                .at_ms = json.getU64(v, "at_ms") orelse 0,
                .order = order,
            });
        } else if (eql(u8, kind, "resolve")) {
            const id = json.getStr(v, "id") orelse return error.CorruptLog;
            const a = s.actions.getPtr(id) orelse return;
            a.status = Status.parse(json.getStr(v, "status") orelse "") orelse return error.CorruptLog;
            a.result = json.getStr(v, "result");
            a.result_client = json.get(v, "result_client");
            if (json.get(v, "edited_input")) |e| if (e != .null) {
                a.input = e;
            };
        } else if (eql(u8, kind, "usage")) {
            try s.usage.append(s.arena, .{
                .model = json.getStr(v, "model") orelse "",
                .input_tokens = json.getU64(v, "input_tokens") orelse 0,
                .output_tokens = json.getU64(v, "output_tokens") orelse 0,
                .cache_read_tokens = json.getU64(v, "cache_read_tokens") orelse 0,
                .cache_write_tokens = json.getU64(v, "cache_write_tokens") orelse 0,
                .cost_usd = if (json.get(v, "cost_usd")) |c| json.asF64(c) orelse 0 else 0,
                .estimated = json.getBool(v, "estimated") orelse true,
                .unpriced = json.getBool(v, "unpriced") orelse false,
                .lane = json.getStr(v, "lane"),
                .row_seq = if (json.get(v, "row_seq")) |x| json.asF64(x) else null,
                .duration_ms = json.getU64(v, "duration_ms") orelse 0,
                .stop_reason = json.getStr(v, "stop_reason"),
                .ttft_ms = json.getU64(v, "ttft_ms"),
                .reasoning_tokens = json.getU64(v, "reasoning_tokens"),
                .compaction = json.getBool(v, "compaction") orelse false,
            });
        } else if (eql(u8, kind, "compaction")) {
            s.before_seq = if (json.get(v, "before_seq")) |x| json.asF64(x) else null;
            s.summary = json.getStr(v, "summary");
        } else return error.CorruptLog;
    }

    fn nextOrder(s: *Session) u64 {
        s.next_order += 1;
        return s.next_order;
    }

    fn insertSorted(s: *Session, row: Row) void {
        for (s.rows.items) |r| if (r.seq == row.seq) return;
        var i: usize = s.rows.items.len;
        while (i > 0 and s.rows.items[i - 1].seq > row.seq) i -= 1;
        s.rows.insert(s.arena, i, row) catch {};
    }

    fn write(s: *Session, line: []const u8) !void {
        const log = s.log orelse return;
        if (s.torn_tail) {
            try log.append(log.ctx, s.id, "\n");
            s.torn_tail = false;
        }
        try log.append(log.ctx, s.id, line);
    }

    pub fn sync(s: *Session) void {
        const log = s.log orelse return;
        log.sync(log.ctx, s.id) catch {};
    }

    fn maxSeq(s: *const Session) f64 {
        var m: f64 = 0;
        for (s.rows.items) |r| m = @max(m, r.seq);
        return m;
    }

    fn writeMessage(s: *Session, row: Row) !void {
        var o = json.Out.init(s.arena);
        try o.raw("{\"kind\":\"message\",\"seq\":");
        try writeSeq(&o, row.seq);
        try o.raw(",\"role\":");
        try o.str(row.role.name());
        try o.raw(",\"content\":");
        try types.writeBlocks(&o, row.content);
        try o.raw(",\"at_ms\":");
        try o.int(row.at_ms);
        try o.raw("}\n");
        try s.write(o.items());
    }

    /// Append a row at floor(max seq) + 1.
    pub fn appendRow(s: *Session, role: types.Role, content: []types.Block, now_ms: u64) !f64 {
        const seq = @floor(s.maxSeq()) + 1;
        const row: Row = .{ .seq = seq, .role = role, .content = content, .at_ms = now_ms };
        s.insertSorted(row);
        try s.writeMessage(row);
        if (types.isOperatorMessage(.{ .role = role, .content = content })) s.turn_usage_start = s.usage.items.len;
        return seq;
    }

    /// A repair row at `seq` (first writer wins).
    pub fn insertRow(s: *Session, seq: f64, role: types.Role, content: []types.Block, now_ms: u64) !void {
        for (s.rows.items) |r| if (r.seq == seq) return;
        const row: Row = .{ .seq = seq, .role = role, .content = content, .at_ms = now_ms };
        s.insertSorted(row);
        try s.writeMessage(row);
    }

    pub fn recordAction(s: *Session, id: []const u8, tool: []const u8, input: Value, status: Status, result: ?[]const u8, client: ?Value, now_ms: u64) !void {
        if (s.actions.get(id)) |old| if (old.status != .pending and old.status != .auto) return;
        const order = if (s.actions.get(id)) |old| old.order else s.nextOrder();
        // The caller's strings live as long as its turn; a card outlives the turn that staged it.
        const key = try s.arena.dupe(u8, id);
        try s.actions.put(s.arena, key, .{
            .id = key,
            .tool = try s.arena.dupe(u8, tool),
            .input = try json.deepCopy(s.arena, input),
            .status = status,
            .result = if (result) |r| try s.arena.dupe(u8, r) else null,
            .result_client = if (client) |c| try json.deepCopy(s.arena, c) else null,
            .at_ms = now_ms,
            .order = order,
        });
        var o = json.Out.init(s.arena);
        try o.raw("{\"kind\":\"action\",\"id\":");
        try o.str(id);
        try o.raw(",\"tool\":");
        try o.str(tool);
        try o.raw(",\"input\":");
        try o.value(input);
        try o.raw(",\"status\":");
        try o.str(@tagName(status));
        try o.raw(",\"result\":");
        try o.optStr(result);
        try o.raw(",\"result_client\":");
        if (client) |c| try o.value(c) else try o.raw("null");
        try o.raw(",\"at_ms\":");
        try o.int(now_ms);
        try o.raw("}\n");
        try s.write(o.items());
    }

    pub fn resolveAction(s: *Session, id: []const u8, status: Status, result: []const u8, client: Value, edited: ?Value, now_ms: u64) !void {
        const a = s.actions.getPtr(id) orelse return error.UnknownAction;
        a.status = status;
        a.result = result;
        a.result_client = client;
        if (edited) |e| a.input = e;
        var o = json.Out.init(s.arena);
        try o.raw("{\"kind\":\"resolve\",\"id\":");
        try o.str(id);
        try o.raw(",\"status\":");
        try o.str(@tagName(status));
        try o.raw(",\"result\":");
        try o.str(result);
        try o.raw(",\"result_client\":");
        try o.value(client);
        try o.raw(",\"edited_input\":");
        if (edited) |e| try o.value(e) else try o.raw("null");
        try o.raw(",\"at_ms\":");
        try o.int(now_ms);
        try o.raw("}\n");
        try s.write(o.items());
    }

    pub fn addUsage(s: *Session, rec: UsageRec, now_ms: u64) !void {
        try s.usage.append(s.arena, rec);
        var o = json.Out.init(s.arena);
        try o.raw("{\"kind\":\"usage\",\"model\":");
        try o.str(rec.model);
        try o.raw(",\"input_tokens\":");
        try o.int(rec.input_tokens);
        try o.raw(",\"output_tokens\":");
        try o.int(rec.output_tokens);
        try o.raw(",\"cache_read_tokens\":");
        try o.int(rec.cache_read_tokens);
        try o.raw(",\"cache_write_tokens\":");
        try o.int(rec.cache_write_tokens);
        try o.raw(",\"cost_usd\":");
        try o.float(rec.cost_usd);
        try o.raw(",\"estimated\":");
        try o.boolean(rec.estimated);
        try o.raw(",\"unpriced\":");
        try o.boolean(rec.unpriced);
        try o.raw(",\"lane\":");
        try o.optStr(rec.lane);
        try o.raw(",\"row_seq\":");
        if (rec.row_seq) |r| try writeSeq(&o, r) else try o.raw("null");
        try o.raw(",\"duration_ms\":");
        try o.int(rec.duration_ms);
        try o.raw(",\"stop_reason\":");
        try o.optStr(rec.stop_reason);
        if (rec.ttft_ms) |t| {
            try o.raw(",\"ttft_ms\":");
            try o.int(t);
        }
        if (rec.reasoning_tokens) |r| {
            try o.raw(",\"reasoning_tokens\":");
            try o.int(r);
        }
        if (rec.compaction) try o.raw(",\"compaction\":true");
        try o.raw(",\"at_ms\":");
        try o.int(now_ms);
        try o.raw("}\n");
        try s.write(o.items());
    }

    pub fn setEpoch(s: *Session, before_seq: f64, summary: []const u8, now_ms: u64) !void {
        s.before_seq = before_seq;
        s.summary = summary;
        var o = json.Out.init(s.arena);
        try o.raw("{\"kind\":\"compaction\",\"before_seq\":");
        try writeSeq(&o, before_seq);
        try o.raw(",\"summary\":");
        try o.str(summary);
        try o.raw(",\"at_ms\":");
        try o.int(now_ms);
        try o.raw("}\n");
        try s.write(o.items());
    }

    pub const Totals = struct { tokens_in: u64, tokens_out: u64, cost: f64 };

    pub fn totals(s: *const Session) Totals {
        return s.totalsOf(s.usage.items);
    }

    /// The totals when the current turn began.
    pub fn turnStartTotals(s: *const Session) Totals {
        return s.totalsOf(s.usage.items[0..s.turn_usage_start]);
    }

    fn totalsOf(_: *const Session, recs: []const UsageRec) Totals {
        var i: u64 = 0;
        var o: u64 = 0;
        var c: f64 = 0;
        for (recs) |u| {
            i += u.input_tokens + u.cache_read_tokens + u.cache_write_tokens;
            o += u.output_tokens;
            c += u.cost_usd;
        }
        return .{ .tokens_in = i, .tokens_out = o, .cost = c };
    }

    /// Pending actions in the order first recorded.
    pub fn pending(s: *const Session, arena: Allocator) ![]Action {
        var out: std.ArrayList(Action) = .empty;
        for (s.actions.values()) |a| if (a.status == .pending) try out.append(arena, a);
        std.mem.sort(Action, out.items, {}, struct {
            fn lt(_: void, x: Action, y: Action) bool {
                return x.order < y.order;
            }
        }.lt);
        return out.toOwnedSlice(arena);
    }

    /// One tool_result per id, from the ledger (spec 10 §1.5).
    pub fn resultsFor(s: *const Session, arena: Allocator, ids: []const []const u8) ![]types.Block {
        const out = try arena.alloc(types.Block, ids.len);
        for (ids, 0..) |id, i| {
            if (s.actions.get(id)) |a| if (a.result) |r| {
                out[i] = .{ .tool_result = .{ .tool_use_id = id, .content = r, .is_error = a.status == .rejected or a.status == .abandoned } };
                continue;
            };
            out[i] = .{ .tool_result = .{ .tool_use_id = id, .content = missing_result, .is_error = true } };
        }
        return out;
    }

    pub fn lastAssistant(s: *const Session) ?Row {
        var i = s.rows.items.len;
        while (i > 0) {
            i -= 1;
            if (s.rows.items[i].role == .assistant) return s.rows.items[i];
        }
        return null;
    }

    /// The rows of the current epoch rebuilt into request history (spec 10
    /// §1.8): tool pairs sanitised, the summary first.
    pub fn history(s: *const Session, arena: Allocator) ![]types.Message {
        var results = std.StringHashMap(types.Block).init(arena);
        var epoch: std.ArrayList(Row) = .empty;
        for (s.rows.items) |r| {
            if (s.before_seq) |b| if (r.seq < b) continue;
            try epoch.append(arena, r);
            for (r.content) |b| if (b == .tool_result) try results.put(b.tool_result.tool_use_id, b);
        }
        var out: std.ArrayList(types.Message) = .empty;
        for (epoch.items) |r| {
            if (r.role == .assistant) {
                try out.append(arena, .{ .role = .assistant, .content = r.content });
                if (types.hasToolUse(r.content)) {
                    var res: std.ArrayList(types.Block) = .empty;
                    for (r.content) |b| if (b == .tool_use) {
                        try res.append(arena, results.get(b.tool_use.id) orelse .{ .tool_result = .{ .tool_use_id = b.tool_use.id, .content = missing_result, .is_error = true } });
                    };
                    try out.append(arena, .{ .role = .user, .content = try res.toOwnedSlice(arena) });
                }
                continue;
            }
            var kept: std.ArrayList(types.Block) = .empty;
            for (r.content) |b| if (b != .tool_result) try kept.append(arena, b);
            if (kept.items.len == 0) continue;
            try out.append(arena, .{ .role = r.role, .content = try kept.toOwnedSlice(arena) });
        }
        if (s.before_seq != null) try capAnchor(arena, out.items);
        if (s.summary) |sum| {
            const blk = try arena.alloc(types.Block, 1);
            blk[0] = .{ .text = .{ .text = sum } };
            try out.insert(arena, 0, .{ .role = .user, .content = blk });
        }
        return out.toOwnedSlice(arena);
    }
};

pub const anchor_cap_chars = 76_000;

/// Bound the first unit of a compacted epoch (spec 08 §1.5, spec 10 §1.8):
/// when its tool results total more than 76,000 characters, each one longer
/// than max(1,024, 76,000 / count) is sliced head 40% / tail 60%. The same
/// bytes on every load, so the prefix stays cache-stable.
fn capAnchor(arena: Allocator, msgs: []types.Message) !void {
    const us = try compaction.units(arena, msgs);
    if (us.len == 0) return;
    const first = us[0];
    var total: usize = 0;
    var count: usize = 0;
    for (msgs[first.start..first.end]) |m| for (m.content) |b| if (b == .tool_result) {
        total += json.charCount(b.tool_result.content);
        count += 1;
    };
    if (total <= anchor_cap_chars or count == 0) return;
    const per = @max(1024, anchor_cap_chars / count);
    for (msgs[first.start..first.end]) |*m| {
        if (!types.hasToolResult(m.content)) continue;
        const blocks = try arena.dupe(types.Block, m.content);
        for (blocks) |*b| if (b.* == .tool_result) {
            b.tool_result.content = try compaction.sliceHeadTail(arena, b.tool_result.content, per);
        };
        m.content = blocks;
    }
}

/// A seq in plain decimal: `1`, `18.5`.
pub fn writeSeq(o: *json.Out, seq: f64) !void {
    if (@floor(seq) == seq and @abs(seq) < 1e15) {
        try o.int(@as(i64, @intFromFloat(seq)));
    } else {
        try o.print("{d}", .{seq});
    }
}

test "log folds back to the same history" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const Mem = struct {
        buf: std.ArrayList(u8) = .empty,
        fn exists(_: *anyopaque, _: []const u8) bool {
            return true;
        }
        fn readAll(ctx: *anyopaque, gpa: Allocator, _: []const u8) anyerror![]u8 {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            return gpa.dupe(u8, m.buf.items);
        }
        fn append(ctx: *anyopaque, _: []const u8, line: []const u8) anyerror!void {
            const m: *@This() = @ptrCast(@alignCast(ctx));
            try m.buf.appendSlice(std.testing.allocator, line);
        }
        fn sync(_: *anyopaque, _: []const u8) anyerror!void {}
    };
    var mem: Mem = .{};
    defer mem.buf.deinit(std.testing.allocator);
    const log: host.SessionLog = .{ .ctx = &mem, .exists = Mem.exists, .read_all = Mem.readAll, .append = Mem.append, .sync = Mem.sync };
    const s = try Session.create(a, "s1", "cli", "m", log, 1);
    var u = [_]types.Block{.{ .text = .{ .text = "hi" } }};
    _ = try s.appendRow(.user, &u, 2);
    var asst = [_]types.Block{.{ .tool_use = .{ .id = "c1", .name = "read_file", .input = json.emptyObject(a) } }};
    _ = try s.appendRow(.assistant, &asst, 3);
    try s.recordAction("c1", "read_file", json.emptyObject(a), .auto, "ok", .null, 4);
    // a crash before the results row: history pairs it from nothing
    const s2 = try Session.load(a, mem.buf.items, null);
    const h = try s2.history(a);
    try std.testing.expectEqual(@as(usize, 3), h.len);
    try std.testing.expect(h[2].content[0].tool_result.is_error);
}

test "the anchor of a compacted epoch is capped" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const big = try a.alloc(u8, 50_000);
    @memset(big, 'x');
    var use = [_]types.Block{ .{ .tool_use = .{ .id = "c1", .name = "read_file", .input = json.emptyObject(a) } }, .{ .tool_use = .{ .id = "c2", .name = "read_file", .input = json.emptyObject(a) } } };
    var res = [_]types.Block{ .{ .tool_result = .{ .tool_use_id = "c1", .content = big, .is_error = false } }, .{ .tool_result = .{ .tool_use_id = "c2", .content = big, .is_error = false } } };
    var msgs = [_]types.Message{ .{ .role = .assistant, .content = &use }, .{ .role = .user, .content = &res } };
    try capAnchor(a, &msgs);
    for (msgs[1].content) |b| try std.testing.expect(json.charCount(b.tool_result.content) < 38_200);
    try std.testing.expect(std.mem.indexOf(u8, msgs[1].content[0].tool_result.content, "compaction cap: 12000 of 50000") != null);
}

test "a recorded action does not use its caller's memory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try Session.create(arena.allocator(), "s", "cli", "m", null, 1);
    {
        var turn = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer turn.deinit();
        const t = turn.allocator();
        const id = try t.dupe(u8, "call_1");
        const tool = try t.dupe(u8, "run_command");
        const arg = try t.dupe(u8, "status");
        var input = json.obj(t);
        try json.put(&input, t, "arg", .{ .string = arg });
        try s.recordAction(id, tool, .{ .object = input }, .pending, null, null, 2);
        for ([_][]u8{ id, tool, arg }) |b| @memset(b, 'x');
    }
    const a = s.actions.get("call_1").?;
    try std.testing.expectEqualStrings("call_1", a.id);
    try std.testing.expectEqualStrings("run_command", a.tool);
    try std.testing.expectEqualStrings("status", json.getStr(a.input, "arg").?);
}
