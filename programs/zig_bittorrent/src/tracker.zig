//! Announcing to trackers over HTTP (BEP 3, 7, 12, 23): what to ask whom and when, and what the
//! answer means. The caller fetches the URLs.

const std = @import("std");
const bencode = @import("bencode.zig");
const address = @import("address.zig");
const limits = @import("limits.zig");
const Address = address.Address;
const Allocator = std.mem.Allocator;

/// Milliseconds on a clock that nobody sets.
pub const Time = u64;

pub const Event = enum { none, started, completed, stopped };

pub const max_response = 1 << 20;
/// Peers taken from one answer.
pub const max_peers = 500;
const max_id = 256;

pub const Request = struct {
    hash: [20]u8,
    peer_id: [20]u8,
    /// Zero when nobody can connect to us; the tracker is told port 1, as it wants one.
    port: u16,
    uploaded: u64,
    downloaded: u64,
    left: u64,
    event: Event,
    /// Random, and the same as long as the program runs (BEP 7).
    key: u32,
    /// What this tracker called us in an earlier answer.
    tracker_id: []const u8 = "",
};

/// Whether `url` is one this can announce to. Where it leads is for the caller to check, on the
/// address it connects to: a torrent from a stranger can name the machine's own services.
pub fn usable(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (uri.fragment != null or uri.user != null or uri.password != null) return false;
    const host = switch (uri.host orelse return false) {
        inline else => |h| h,
    };
    return host.len != 0;
}

pub fn writeUrl(w: *std.Io.Writer, url: []const u8, r: *const Request) std.Io.Writer.Error!void {
    try w.writeAll(url);
    try w.writeByte(if (std.mem.indexOfScalar(u8, url, '?') == null) '?' else '&');
    try w.writeAll("info_hash=");
    try escape(w, &r.hash);
    try w.writeAll("&peer_id=");
    try escape(w, &r.peer_id);
    try w.print("&port={d}&uploaded={d}&downloaded={d}&left={d}&compact=1&numwant=100&key={X:0>8}", .{
        @max(r.port, 1), r.uploaded, r.downloaded, r.left, r.key,
    });
    if (r.event != .none) try w.print("&event={t}", .{r.event});
    if (r.tracker_id.len != 0) {
        try w.writeAll("&trackerid=");
        try escape(w, r.tracker_id);
    }
}

fn escape(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    for (bytes) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try w.writeByte(c),
        else => try w.print("%{X:0>2}", .{c}),
    };
}

pub const Response = struct {
    /// Seconds.
    interval: u32,
    /// Not to be asked again before this many.
    min_interval: u32 = 0,
    peers: []const Address,
    tracker_id: []const u8 = "",
};

pub const ParseError = Allocator.Error || error{
    InvalidResponse,
    /// The tracker gave a reason; see `reason`.
    Refused,
};

/// The result is in `arena` and `bytes`.
pub fn parse(arena: Allocator, bytes: []const u8) ParseError!Response {
    const v = bencode.parse(arena, bytes, .{ .max_depth = 8, .max_values = 1 << 16 }) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidResponse,
    };
    if (v != .dict) return error.InvalidResponse;
    const d = v.dict;
    if (d.get("failure reason") != null) return error.Refused;
    const interval = d.getInt("interval") orelse return error.InvalidResponse;
    if (interval < 0) return error.InvalidResponse;
    var peers: std.ArrayList(Address) = .empty;
    if (d.get("peers")) |p| switch (p) {
        .string => |s| try compact(arena, &peers, s, address.v4_length),
        .list => |l| for (l) |one| {
            if (one != .dict) return error.InvalidResponse;
            const ip = one.dict.getString("ip") orelse return error.InvalidResponse;
            const port = std.math.cast(u16, one.dict.getInt("port") orelse return error.InvalidResponse) orelse return error.InvalidResponse;
            // Names are allowed here and not looked up.
            const a = Address.parseIp6(ip, port) catch Address.parseIp4(ip, port) catch continue;
            try take(arena, &peers, address.unmap(a));
        },
        else => return error.InvalidResponse,
    };
    if (d.getString("peers6")) |s| try compact(arena, &peers, s, address.v6_length);
    const id = d.getString("tracker id") orelse "";
    return .{
        .interval = @intCast(@min(interval, std.math.maxInt(u32))),
        .min_interval = std.math.lossyCast(u32, d.getInt("min interval") orelse 0),
        .peers = peers.items,
        .tracker_id = if (id.len <= max_id) id else "",
    };
}

fn compact(arena: Allocator, peers: *std.ArrayList(Address), s: []const u8, comptime size: usize) ParseError!void {
    if (s.len % size != 0) return error.InvalidResponse;
    for (0..s.len / size) |i| {
        const b = s[i * size ..][0..size];
        try take(arena, peers, if (size == address.v4_length) address.fromV4(b) else address.fromV6(b));
    }
}

fn take(arena: Allocator, peers: *std.ArrayList(Address), a: Address) Allocator.Error!void {
    if (address.plausible(a) and peers.items.len < max_peers) try peers.append(arena, a);
}

/// Why a tracker refused, if it says so in words that can be shown.
pub fn reason(arena: Allocator, bytes: []const u8) []const u8 {
    const v = bencode.parse(arena, bytes, .{ .max_depth = 8, .max_values = 1 << 16 }) catch return "";
    const text = if (v == .dict) v.dict.getString("failure reason") orelse "" else "";
    for (text) |c| if (c < 0x20 or c >= 0x7f) return "(no readable reason)";
    return text[0..@min(text.len, 200)];
}

const least_interval = 30;
const most_interval = 2 * 60 * 60;
const first_retry = 15_000;
const last_retry = 30 * 60_000;

/// The trackers of one torrent, and whose turn it is.
pub const Trackers = struct {
    /// Own copies of the lists; the URLs are the caller's.
    tiers: [][][]const u8,
    tier: usize = 0,
    index: usize = 0,
    next_at: Time = 0,
    retry: Time = first_retry,
    pending: Event = .started,
    /// When it may be asked out of turn, and how long after that again.
    early_at: Time = 0,
    patience: Time = least_interval * 1000,
    /// The one that answered last.
    current: ?[]const u8 = null,
    tracker_id: [max_id]u8 = undefined,
    tracker_id_len: usize = 0,

    /// Null when there is none that can be used.
    pub fn init(arena: Allocator, tiers: []const []const []const u8, random: std.Random) Allocator.Error!?Trackers {
        var all: std.ArrayList([][]const u8) = .empty;
        for (tiers) |given| {
            var tier: std.ArrayList([]const u8) = .empty;
            for (given) |url| if (usable(url)) try tier.append(arena, url);
            if (tier.items.len == 0) continue;
            random.shuffle([]const u8, tier.items);
            try all.append(arena, tier.items);
        }
        return if (all.items.len == 0) null else .{ .tiers = all.items };
    }

    /// The tracker to ask now, if it is time.
    pub fn due(t: *const Trackers, now: Time) ?[]const u8 {
        return if (now >= t.next_at) t.tiers[t.tier][t.index] else null;
    }

    /// For the next request to `url`.
    pub fn idFor(t: *const Trackers, url: []const u8) []const u8 {
        const c = t.current orelse return "";
        return if (std.mem.eql(u8, c, url)) t.tracker_id[0..t.tracker_id_len] else "";
    }

    /// Something to tell the trackers without waiting for the next turn.
    pub fn tell(t: *Trackers, event: Event, now: Time) void {
        // Who has not heard of the start is told of that first.
        if (t.pending == .started and event == .completed) return;
        t.pending = event;
        t.next_at = @min(t.next_at, now);
    }

    /// Nobody to download from: ask again before the interval is over, less and less often.
    pub fn lonely(t: *Trackers, now: Time) void {
        if (t.current == null or now < t.early_at or now >= t.next_at) return;
        t.next_at = now;
        t.patience = @min(t.patience * 2, most_interval * 1000);
    }

    /// `sent` is the event of the request that was answered. Tells whether another tracker
    /// than before is in charge.
    pub fn answered(t: *Trackers, r: *const Response, sent: Event, now: Time) bool {
        const tier = t.tiers[t.tier];
        const url = tier[t.index];
        const other = if (t.current) |c| !std.mem.eql(u8, c, url) else false;
        std.mem.copyBackwards([]const u8, tier[1 .. t.index + 1], tier[0..t.index]);
        tier[0] = url;
        if (other) t.tracker_id_len = 0;
        t.current = url;
        if (r.tracker_id.len != 0) {
            @memcpy(t.tracker_id[0..r.tracker_id.len], r.tracker_id);
            t.tracker_id_len = r.tracker_id.len;
        }
        t.tier = 0;
        t.index = 0;
        t.retry = first_retry;
        if (t.pending == sent) t.pending = .none;
        t.early_at = now + @max(t.patience, @as(Time, @min(r.min_interval, most_interval)) * 1000);
        t.next_at = if (t.pending != .none) now else now + @as(Time, std.math.clamp(r.interval, least_interval, most_interval)) * 1000;
        return other;
    }

    /// On to the next one at once; after the last one there is a pause.
    pub fn failed(t: *Trackers, now: Time) void {
        t.index += 1;
        if (t.index < t.tiers[t.tier].len) return;
        t.index = 0;
        t.tier += 1;
        if (t.tier < t.tiers.len) return;
        t.tier = 0;
        t.next_at = now + t.retry;
        t.retry = @min(t.retry * 2, last_retry);
    }
};
