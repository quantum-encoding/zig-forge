//! From response bytes to one finished assistant message (spec 04): the SSE
//! framer, the quantum line reader, and the accumulator every dialect feeds
//! with canonical stream events. Live host events (`text`, `thinking`,
//! `tool_start`, `tool_input_progress`) are emitted as the deltas arrive.

const std = @import("std");
const hs = @import("http_sentinel");
const json = @import("json.zig");
const types = @import("types.zig");
const events = @import("events.zig");
const xml = @import("xml.zig");
const Allocator = std.mem.Allocator;
const Value = json.Value;

/// SSE frames per WHATWG (CRLF, LF or lone CR end a line; a blank line ends
/// a frame), field handling by http_sentinel's promoted parser. Frames do not
/// depend on how the bytes were split.
pub const Framer = struct {
    line: std.ArrayList(u8) = .empty,
    after_cr: bool = false,
    parser: hs.sse.Parser = .{},

    pub fn deinit(f: *Framer, gpa: Allocator) void {
        f.line.deinit(gpa);
        f.parser.deinit(gpa);
    }

    /// Feed bytes; `onFrame(ctx, data)` for each complete frame's data.
    pub fn feed(f: *Framer, gpa: Allocator, bytes: []const u8, ctx: anytype, comptime onFrame: fn (@TypeOf(ctx), []const u8) anyerror!void) !void {
        for (bytes) |b| {
            if (f.after_cr) {
                f.after_cr = false;
                if (b == '\n') continue;
            }
            if (b == '\r' or b == '\n') {
                f.after_cr = b == '\r';
                const ev = try f.parser.feedLine(gpa, f.line.items);
                f.line.clearRetainingCapacity();
                if (ev) |e| try onFrame(ctx, e.data);
                continue;
            }
            try f.line.append(gpa, b);
        }
    }
};

/// The quantum gateway reads lines, not frames: each line beginning exactly
/// `data: ` is one event, and a final unterminated line still counts.
pub const LineReader = struct {
    line: std.ArrayList(u8) = .empty,

    pub fn deinit(l: *LineReader, gpa: Allocator) void {
        l.line.deinit(gpa);
    }

    pub fn feed(l: *LineReader, gpa: Allocator, bytes: []const u8, ctx: anytype, comptime onData: fn (@TypeOf(ctx), []const u8) anyerror!void) !void {
        for (bytes) |b| {
            if (b == '\n') {
                try l.flushLine(ctx, onData);
                continue;
            }
            try l.line.append(gpa, b);
        }
    }

    pub fn finish(l: *LineReader, ctx: anytype, comptime onData: fn (@TypeOf(ctx), []const u8) anyerror!void) !void {
        if (l.line.items.len > 0) try l.flushLine(ctx, onData);
    }

    fn flushLine(l: *LineReader, ctx: anytype, comptime onData: fn (@TypeOf(ctx), []const u8) anyerror!void) !void {
        var s = l.line.items;
        if (s.len > 0 and s[s.len - 1] == '\r') s = s[0 .. s.len - 1];
        defer l.line.clearRetainingCapacity();
        if (std.mem.startsWith(u8, s, "data: ")) try onData(ctx, s["data: ".len..]);
    }
};

/// What the accumulator needs from the turn around it.
pub const Live = struct {
    ctx: *anyopaque,
    emit: *const fn (ctx: *anyopaque, ev: events.Event) void,
    now_ns: *const fn (ctx: *anyopaque) u64,
    random: *const fn (ctx: *anyopaque, buf: []u8) void,
};

pub const Kind = enum { text, thinking, tool_use };

const Slot = struct {
    kind: Kind,
    text: std.ArrayList(u8) = .empty,
    signature: ?[]const u8 = null,
    item: ?Value = null,
    phase: ?[]const u8 = null,
    id: []const u8 = "",
    name: []const u8 = "",
    args: std.ArrayList(u8) = .empty,
    start_input: ?Value = null,
    input: ?Value = null,
    local_id: bool = false,
    open: bool = true,
    broken: ?[]const u8 = null,
    // tool_input_progress
    chars: u64 = 0,
    sent_chars: u64 = 0,
    sent_any: bool = false,
    last_sent_ns: u64 = 0,
    restarted: bool = false,
};

pub const Clipped = struct { id: []const u8, name: []const u8 };

pub const Final = struct {
    blocks: []types.Block,
    stop_reason: ?[]const u8,
    usage: types.Usage,
    usage_seen: bool,
    clipped: []Clipped,
    recovered_xml: bool,
};

pub const Accumulator = struct {
    arena: Allocator,
    live: Live,
    slots: std.ArrayList(Slot) = .empty,
    started: bool = false,
    stop_reason: ?[]const u8 = null,
    usage: types.Usage = .{},
    usage_seen: bool = false,
    complete: bool = false,
    /// Canonical events delivered, message_start included.
    count: u32 = 0,
    first_content_ns: ?u64 = null,
    last_content_ns: ?u64 = null,
    streamed_chars: u64 = 0,
    last_kind: []const u8 = "start",
    err: ?[]const u8 = null,
    /// `endpoint.origin` of the provider, kept on what it signed.
    origin: ?[]const u8 = null,

    pub fn init(arena: Allocator, live: Live) Accumulator {
        return .{ .arena = arena, .live = live };
    }

    fn content(a: *Accumulator, kind: []const u8, chars: u64) void {
        const now = a.live.now_ns(a.live.ctx);
        if (a.first_content_ns == null) a.first_content_ns = now;
        a.last_content_ns = now;
        a.streamed_chars += chars;
        a.last_kind = kind;
    }

    pub fn messageStart(a: *Accumulator) void {
        if (a.started) return;
        a.started = true;
        a.count += 1;
    }

    /// Open a block; returns its index.
    pub fn blockStart(a: *Accumulator, kind: Kind, id: []const u8, name: []const u8, input: ?Value, local_id: bool) !usize {
        a.count += 1;
        try a.slots.append(a.arena, .{ .kind = kind, .id = id, .name = name, .start_input = input, .local_id = local_id });
        if (kind == .tool_use) {
            a.content("tool", 0);
            a.live.emit(a.live.ctx, .{ .tool_start = .{ .id = id, .name = name } });
        }
        return a.slots.items.len - 1;
    }

    pub fn textDelta(a: *Accumulator, index: usize, s: []const u8) !void {
        if (index >= a.slots.items.len) return a.protocol(index);
        a.count += 1;
        const slot = &a.slots.items[index];
        try slot.text.appendSlice(a.arena, s);
        if (slot.kind == .thinking) {
            a.content("thinking", json.charCount(s));
            a.live.emit(a.live.ctx, .{ .thinking = .{ .content = s } });
        } else {
            a.content("text", json.charCount(s));
            a.live.emit(a.live.ctx, .{ .text = .{ .content = s } });
        }
    }

    pub fn inputDelta(a: *Accumulator, index: usize, frag: []const u8) !void {
        if (index >= a.slots.items.len) return a.protocol(index);
        if (frag.len == 0) return;
        a.count += 1;
        const slot = &a.slots.items[index];
        try slot.args.appendSlice(a.arena, frag);
        const n = json.charCount(frag);
        slot.chars += n;
        a.content("tool", n);
        const now = a.live.now_ns(a.live.ctx);
        if (!slot.sent_any or now -| slot.last_sent_ns >= 250 * std.time.ns_per_ms) a.progress(slot, now);
    }

    fn progress(a: *Accumulator, slot: *Slot, now: u64) void {
        slot.sent_any = true;
        slot.sent_chars = slot.chars;
        slot.last_sent_ns = now;
        a.live.emit(a.live.ctx, .{ .tool_input_progress = .{
            .id = slot.id,
            .name = slot.name,
            .chars = slot.chars,
            .est_tokens = slot.chars / 4,
            .path = pathArgument(a.arena, slot.args.items),
        } });
    }

    pub fn signatureDelta(a: *Accumulator, index: usize, sig: []const u8) !void {
        if (index >= a.slots.items.len) return a.protocol(index);
        a.count += 1;
        a.slots.items[index].signature = sig;
    }

    /// Replace a tool block's input with an authoritative one (quantum's
    /// restated call). No second `tool_start` is emitted.
    pub fn restart(a: *Accumulator, index: usize, input: Value, sig: ?[]const u8) void {
        const slot = &a.slots.items[index];
        slot.args.clearRetainingCapacity();
        slot.start_input = input;
        slot.input = null;
        slot.restarted = true;
        if (sig) |s| slot.signature = s;
    }

    pub fn blockStop(a: *Accumulator, index: usize) !void {
        if (index >= a.slots.items.len) return a.protocol(index);
        const slot = &a.slots.items[index];
        if (!slot.open) return;
        a.count += 1;
        slot.open = false;
        if (slot.kind != .tool_use) return;
        if (!slot.restarted and slot.chars > slot.sent_chars) a.progress(slot, a.live.now_ns(a.live.ctx));
        const buf = std.mem.trim(u8, slot.args.items, " \t\r\n");
        if (buf.len == 0) {
            slot.input = slot.start_input orelse json.emptyObject(a.arena);
        } else if (json.parseSequenceLast(a.arena, buf)) |v| {
            slot.input = v;
        } else {
            slot.broken = parseErrorText(a.arena, buf);
        }
    }

    pub fn messageDelta(a: *Accumulator, stop: ?[]const u8, usage: ?types.Usage) void {
        a.count += 1;
        if (stop) |s| a.stop_reason = s;
        if (usage) |u| {
            a.usage = u;
            a.usage_seen = true;
        }
    }

    pub fn messageStop(a: *Accumulator) !void {
        for (a.slots.items, 0..) |s, i| if (s.open) try a.blockStop(i);
        a.count += 1;
        a.complete = true;
    }

    pub fn fail(a: *Accumulator, text: []const u8) void {
        if (a.err == null) a.err = text;
    }

    fn protocol(a: *Accumulator, index: usize) error{Protocol} {
        a.fail(std.fmt.allocPrint(a.arena, "content_block_delta for unstarted index {d}", .{index}) catch "content_block_delta for unstarted index");
        return error.Protocol;
    }

    /// Tool calls that surfaced (for the stream-replay results).
    pub fn surfacedTools(a: *Accumulator) []const Slot {
        return a.slots.items;
    }

    /// The finished message. Broken arguments are settled; XML calls are
    /// recovered when the reply has no native ones.
    pub fn finish(a: *Accumulator) !Final {
        var blocks: std.ArrayList(types.Block) = .empty;
        var clipped: std.ArrayList(Clipped) = .empty;
        var native = false;
        const max_tokens = if (a.stop_reason) |s| std.mem.eql(u8, s, "max_tokens") else false;
        for (a.slots.items) |*s| switch (s.kind) {
            .text => try blocks.append(a.arena, .{ .text = .{ .text = s.text.items, .signature = s.signature, .origin = if (s.signature != null) a.origin else null, .phase = s.phase } }),
            .thinking => try blocks.append(a.arena, .{ .thinking = .{ .thinking = s.text.items, .signature = s.signature, .origin = if (s.signature != null or s.item != null) a.origin else null, .item = s.item } }),
            .tool_use => {
                if (s.broken) |perr| {
                    if (max_tokens) {
                        try clipped.append(a.arena, .{ .id = s.id, .name = s.name });
                        continue;
                    }
                    var marker = json.obj(a.arena);
                    var inner = json.obj(a.arena);
                    try json.put(&inner, a.arena, "error", .{ .string = perr });
                    const cut = json.charCount(s.args.items) > 1500;
                    try json.put(&inner, a.arena, "received", .{ .string = json.prefixChars(s.args.items, 1500) });
                    try json.put(&inner, a.arena, "received_cut", .{ .bool = cut });
                    try json.put(&marker, a.arena, "__unparsed_arguments__", .{ .object = inner });
                    s.input = .{ .object = marker };
                }
                native = true;
                try blocks.append(a.arena, .{ .tool_use = .{
                    .id = s.id,
                    .name = s.name,
                    .input = s.input orelse s.start_input orelse json.emptyObject(a.arena),
                    .signature = s.signature,
                    .local_id = s.local_id,
                    .origin = if (s.signature != null) a.origin else null,
                } });
            },
        };
        var recovered = false;
        if (!native) {
            const text = try types.joinText(a.arena, blocks.items);
            const calls = try xml.recover(a.arena, text);
            if (calls.len > 0) {
                var raw: [16]u8 = undefined;
                a.live.random(a.live.ctx, &raw);
                raw[6] = (raw[6] & 0x0f) | 0x40;
                raw[8] = (raw[8] & 0x3f) | 0x80;
                const hex = std.fmt.bytesToHex(raw, .lower);
                for (calls, 0..) |c, i| {
                    const id = try std.fmt.allocPrint(a.arena, "xmltool_{s}_{d}", .{ hex[0..20], i });
                    try blocks.append(a.arena, .{ .tool_use = .{ .id = id, .name = c.name, .input = c.input } });
                }
                a.stop_reason = "tool_use";
                recovered = true;
            }
        }
        return .{
            .blocks = try blocks.toOwnedSlice(a.arena),
            .stop_reason = a.stop_reason,
            .usage = a.usage,
            .usage_seen = a.usage_seen,
            .clipped = try clipped.toOwnedSlice(a.arena),
            .recovered_xml = recovered,
        };
    }
};

fn parseErrorText(arena: Allocator, buf: []const u8) []const u8 {
    _ = json.parse(arena, buf) catch |e| return switch (e) {
        error.UnexpectedEndOfInput => "EOF while parsing a value",
        error.SyntaxError => "syntax error while parsing a value",
        else => @errorName(e),
    };
    return "trailing characters";
}

/// The `path` / `file_path` string of a partial argument object, once its
/// value is complete (looked for after `{` or `,`, in the first 4096 bytes).
pub fn pathArgument(arena: Allocator, partial: []const u8) ?[]const u8 {
    const scan = partial[0..@min(partial.len, 4096)];
    var i: usize = 0;
    while (i < scan.len) : (i += 1) {
        if (scan[i] != '{' and scan[i] != ',') continue;
        var j = i + 1;
        while (j < scan.len and std.ascii.isWhitespace(scan[j])) j += 1;
        inline for (.{ "\"path\"", "\"file_path\"" }) |k| {
            if (std.mem.startsWith(u8, scan[j..], k)) {
                var p = j + k.len;
                while (p < scan.len and std.ascii.isWhitespace(scan[p])) p += 1;
                if (p < scan.len and scan[p] == ':') {
                    p += 1;
                    while (p < scan.len and std.ascii.isWhitespace(scan[p])) p += 1;
                    if (p < scan.len and scan[p] == '"') {
                        var q = p + 1;
                        while (q < scan.len) : (q += 1) {
                            if (scan[q] == '\\') {
                                q += 1;
                                continue;
                            }
                            if (scan[q] == '"') break;
                        }
                        if (q < scan.len) {
                            const v = json.parse(arena, scan[p .. q + 1]) catch return null;
                            return if (v == .string) v.string else null;
                        }
                        return null;
                    }
                }
            }
        }
    }
    return null;
}

test "path argument appears once the string is complete" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expect(pathArgument(a.allocator(), "{\"path\":\"n") == null);
    try std.testing.expectEqualStrings("notes.txt", pathArgument(a.allocator(), "{\"path\":\"notes.txt\"}").?);
    try std.testing.expectEqualStrings("a b", pathArgument(a.allocator(), "{\"x\":1, \"file_path\" : \"a b\"").?);
}

test "framer gives the same frames for any split" {
    const gpa = std.testing.allocator;
    const body = "data: {\"a\":1}\r\n\r\ndata: x\n: c\ndata: y\n\n";
    const Collect = struct {
        list: std.ArrayList([]u8) = .empty,
        fn on(self: *@This(), d: []const u8) !void {
            try self.list.append(std.testing.allocator, try std.testing.allocator.dupe(u8, d));
        }
    };
    var split: usize = 1;
    while (split < body.len) : (split += 1) {
        var f: Framer = .{};
        defer f.deinit(gpa);
        var c: Collect = .{};
        defer {
            for (c.list.items) |x| gpa.free(x);
            c.list.deinit(gpa);
        }
        try f.feed(gpa, body[0..split], &c, Collect.on);
        try f.feed(gpa, body[split..], &c, Collect.on);
        try std.testing.expectEqual(@as(usize, 2), c.list.items.len);
        try std.testing.expectEqualStrings("{\"a\":1}", c.list.items[0]);
        try std.testing.expectEqualStrings("x\ny", c.list.items[1]);
    }
}
