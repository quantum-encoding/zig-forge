//! One announce to one tracker, on a thread of its own so that the peers do not wait for it.

const std = @import("std");
const bt = @import("zig_bittorrent");
const http = @import("http-sentinel");
const Io = std.Io;
const tracker = bt.tracker;

pub const Announce = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Used by the thread until `done`.
    arena: std.heap.ArenaAllocator,
    /// Sent one after another.
    urls: []const []const u8,
    event: tracker.Event,
    /// Whether trackers may be on addresses that are not public. Otherwise a torrent, or a
    /// tracker that sends elsewhere, could reach the services of this machine and its network.
    local: bool,
    group: Io.Group = .init,
    done: std.atomic.Value(bool) = .init(false),
    result: ?tracker.Response = null,
    /// Without a result.
    why: []const u8 = "",

    const timeout = 20 * std.time.ns_per_s;

    /// An announce for each hash and event. The last event is the one it is known by.
    pub fn start(gpa: std.mem.Allocator, io: Io, url: []const u8, r: tracker.Request, hashes: []const [20]u8, events: []const tracker.Event, local: bool) (std.mem.Allocator.Error || Io.ConcurrentError)!*Announce {
        const a = try gpa.create(Announce);
        errdefer gpa.destroy(a);
        a.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .urls = &.{}, .event = events[events.len - 1], .local = local };
        errdefer a.arena.deinit();
        var urls: std.ArrayList([]const u8) = .empty;
        for (events) |event| for (hashes) |hash| {
            var one = r;
            one.hash = hash;
            one.event = event;
            var w: Io.Writer.Allocating = .init(a.arena.allocator());
            tracker.writeUrl(&w.writer, url, &one) catch return error.OutOfMemory;
            try urls.append(a.arena.allocator(), w.written());
        };
        a.urls = urls.items;
        try a.group.concurrent(io, run, .{a});
        return a;
    }

    /// Stops it if it still runs.
    pub fn deinit(a: *Announce) void {
        a.group.cancel(a.io);
        a.arena.deinit();
        a.gpa.destroy(a);
    }

    fn run(a: *Announce) Io.Cancelable!void {
        defer a.done.store(true, .release);
        a.ask() catch |e| {
            a.result = null;
            if (a.why.len == 0) a.why = if (e == error.SsrfBlocked) "not a public address" else @errorName(e);
        };
    }

    fn ask(a: *Announce) !void {
        const arena = a.arena.allocator();
        var client = http.HttpClient.initWithIo(a.gpa, a.io);
        defer client.deinit();
        // Decided on the address that is connected to, after each redirect too.
        client.address_policy = if (a.local) .default else .public_only;
        var peers: std.ArrayList(bt.address.Address) = .empty;
        var all: tracker.Response = .{ .interval = 0, .peers = &.{} };
        for (a.urls) |url| {
            var response = try client.getWithOptions(url, &.{.{ .name = "User-Agent", .value = "zig_bittorrent" }}, .{
                .timeout_ns = timeout,
                .max_body_size = tracker.max_response,
            });
            defer response.deinit();
            // Kept: the answer points into it.
            const body = try arena.dupe(u8, response.body);
            const got = tracker.parse(arena, body) catch |e| {
                a.why = if (e == error.Refused) tracker.reason(arena, body) else if (response.status != .ok) @tagName(response.status) else "";
                return e;
            };
            if (response.status != .ok) return error.HttpStatus;
            all.interval = @max(all.interval, got.interval);
            if (got.tracker_id.len != 0) all.tracker_id = got.tracker_id;
            try peers.appendSlice(arena, got.peers);
        }
        all.peers = peers.items;
        a.result = all;
    }
};
