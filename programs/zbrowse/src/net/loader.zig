//! Loading in the background: a queue of requests, a few threads that fetch, one more that
//! decodes pictures, and a list of finished ones for the window's thread to collect. The two
//! kinds of thread exchange only bytes, so each could become a process of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fetch = @import("fetch.zig");
const image = @import("../image/image.zig");
const decode = @import("../image/decode.zig");

pub const Job = struct {
    /// The page the job is for; results for a page since left are thrown away.
    page: u64,
    kind: fetch.Kind,
    /// Sheet slot, for sheets.
    slot: usize = 0,
    url: []const u8,
    trusted: bool = false,
    secure_parent: bool = false,
    reload: bool = false,
};

pub const Done = struct {
    arena: std.heap.ArenaAllocator,
    job: Job,
    result: fetch.Result,
    /// The decoded picture, for images; the receiver owns it.
    picture: ?image.Image = null,

    pub fn deinit(d: *Done, gpa: Allocator) void {
        if (d.picture) |*p| p.deinit(gpa);
        const a = d.arena;
        a.deinit();
    }
};

pub const Wake = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque) void,
};

/// Responses kept in memory for the session, never on disk.
const Cache = struct {
    const Entry = struct {
        arena: std.heap.ArenaAllocator,
        response: fetch.Success,
        /// Seconds since the loader started, after which the server is asked again.
        fresh_until: i64,
        used: u64,
        bytes: usize,
        /// The connection it came over was allowed to be local.
        trusted: bool,
    };
    map: std.StringArrayHashMapUnmanaged(*Entry) = .empty,
    bytes: usize = 0,
    tick: u64 = 0,
    const max_bytes = 64 << 20;
    const max_entry = 8 << 20;

    fn deinit(c: *Cache, gpa: Allocator) void {
        while (c.map.count() > 0) c.removeAt(gpa, c.map.count() - 1);
        c.map.deinit(gpa);
    }

    fn removeAt(c: *Cache, gpa: Allocator, i: usize) void {
        const e = c.map.values()[i];
        c.map.swapRemoveAt(i);
        c.bytes -= e.bytes;
        const a = e.arena;
        gpa.destroy(e);
        a.deinit();
    }

    fn get(c: *Cache, url: []const u8) ?*Entry {
        const e = c.map.get(url) orelse return null;
        c.tick += 1;
        e.used = c.tick;
        return e;
    }

    fn put(c: *Cache, gpa: Allocator, url: []const u8, r: fetch.Success, kind: fetch.Kind, trusted: bool, now: i64) void {
        const size = r.body.len + 1024;
        if (r.no_store or r.status != 200 or size > max_entry) return;
        if (c.map.getIndex(url)) |i| c.removeAt(gpa, i);
        while (c.bytes + size > max_bytes and c.map.count() > 0) {
            var oldest: usize = 0;
            for (c.map.values(), 0..) |e, i| if (e.used < c.map.values()[oldest].used) {
                oldest = i;
            };
            c.removeAt(gpa, oldest);
        }
        const e = gpa.create(Entry) catch return;
        c.tick += 1;
        // Without word from the server, sheets and pictures are kept for ten minutes; pages
        // are asked for again.
        const age: i64 = r.max_age orelse if (kind == .document) 0 else 600;
        e.* = .{ .arena = .init(gpa), .response = undefined, .fresh_until = now + age, .used = c.tick, .bytes = size, .trusted = trusted };
        const a = e.arena.allocator();
        const stored = copy(a, r) catch null;
        const key = a.dupe(u8, url) catch null;
        if (stored == null or key == null) {
            e.arena.deinit();
            gpa.destroy(e);
            return;
        }
        e.response = stored.?;
        c.map.put(gpa, key.?, e) catch {
            e.arena.deinit();
            gpa.destroy(e);
            return;
        };
        c.bytes += size;
    }

    fn copy(a: Allocator, r: fetch.Success) !fetch.Success {
        var out = r;
        inline for (.{ "url", "body", "content_type", "disposition", "etag", "last_modified" }) |f| @field(out, f) = try a.dupe(u8, @field(r, f));
        return out;
    }
};

pub const Loader = struct {
    gpa: Allocator,
    io: std.Io,
    wake: Wake,
    mutex: std.Io.Mutex = .init,
    more: std.Io.Condition = .init,
    more_pictures: std.Io.Condition = .init,
    queue: std.ArrayList(*Done) = .empty,
    pictures: std.ArrayList(*Done) = .empty,
    finished: std.ArrayList(*Done) = .empty,
    /// Jobs queued or running, by page, for the progress mark.
    active: usize = 0,
    stopping: bool = false,
    /// Jobs for pages older than this are dropped unstarted.
    current_page: u64 = 0,
    strict: fetch.Strict = .{},
    cache: Cache = .{},
    started: std.Io.Timestamp,
    threads: [fetchers + 1]?std.Thread = @splat(null),

    const fetchers = 4;

    pub fn init(gpa: Allocator, io: std.Io, wake: Wake) !*Loader {
        const l = try gpa.create(Loader);
        l.* = .{ .gpa = gpa, .io = io, .wake = wake, .started = std.Io.Timestamp.now(io, .awake) };
        errdefer l.deinit();
        for (l.threads[0..fetchers]) |*t| t.* = try std.Thread.spawn(.{}, fetchLoop, .{l});
        l.threads[fetchers] = try std.Thread.spawn(.{}, pictureLoop, .{l});
        return l;
    }

    /// Stop the threads. A fetch under way is given up at its deadline at the latest, so a
    /// program that is exiting may leave this out.
    pub fn deinit(l: *Loader) void {
        l.mutex.lockUncancelable(l.io);
        l.stopping = true;
        l.mutex.unlock(l.io);
        l.more.broadcast(l.io);
        l.more_pictures.broadcast(l.io);
        for (l.threads) |t| if (t) |x| x.join();
        for ([_]*std.ArrayList(*Done){ &l.queue, &l.pictures, &l.finished }) |q| {
            for (q.items) |d| {
                d.deinit(l.gpa);
                l.gpa.destroy(d);
            }
            q.deinit(l.gpa);
        }
        l.cache.deinit(l.gpa);
        l.strict.deinit(l.gpa);
        const gpa = l.gpa;
        gpa.destroy(l);
    }

    pub fn submit(l: *Loader, job: Job) !void {
        const d = try l.gpa.create(Done);
        d.* = .{ .arena = .init(l.gpa), .job = job, .result = .{ .failed = .canceled } };
        errdefer {
            d.deinit(l.gpa);
            l.gpa.destroy(d);
        }
        d.job.url = try d.arena.allocator().dupe(u8, job.url);
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.current_page = @max(l.current_page, job.page);
        // Style before pictures: the page can be read once it has its sheets.
        const at = if (job.kind == .image) l.queue.items.len else for (l.queue.items, 0..) |q, i| {
            if (q.job.kind == .image) break i;
        } else l.queue.items.len;
        try l.queue.insert(l.gpa, at, d);
        l.active += 1;
        l.more.signal(l.io);
    }

    /// The next finished job, which the caller must `release`.
    pub fn next(l: *Loader) ?*Done {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return if (l.finished.items.len > 0) l.finished.orderedRemove(0) else null;
    }

    pub fn release(l: *Loader, d: *Done) void {
        d.deinit(l.gpa);
        l.gpa.destroy(d);
    }

    pub fn busy(l: *Loader) usize {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return l.active + l.finished.items.len;
    }

    /// Forget jobs not yet started for pages before `page`.
    pub fn leave(l: *Loader, page: u64) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.current_page = @max(l.current_page, page);
    }

    fn seconds(l: *Loader) i64 {
        return @intCast(@divFloor(l.started.durationTo(std.Io.Timestamp.now(l.io, .awake)).nanoseconds, std.time.ns_per_s));
    }

    fn finish(l: *Loader, d: *Done) void {
        l.mutex.lockUncancelable(l.io);
        l.active -= 1;
        const kept = if (l.finished.append(l.gpa, d)) |_| true else |_| false;
        l.mutex.unlock(l.io);
        if (!kept) l.release(d);
        l.wake.call(l.wake.ctx);
    }

    fn take(l: *Loader, q: *std.ArrayList(*Done), c: *std.Io.Condition) ?*Done {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        while (q.items.len == 0 and !l.stopping) c.waitUncancelable(l.io, &l.mutex);
        return if (l.stopping) null else q.orderedRemove(0);
    }

    fn fetchLoop(l: *Loader) void {
        var f = fetch.Fetcher.init(l.gpa, l.io, &l.strict);
        defer f.deinit();
        while (l.take(&l.queue, &l.more)) |d| {
            l.serve(&f, d);
            if (d.job.kind == .image and d.result == .ok) {
                l.mutex.lockUncancelable(l.io);
                const queued = if (l.pictures.append(l.gpa, d)) |_| true else |_| false;
                l.mutex.unlock(l.io);
                if (queued) {
                    l.more_pictures.signal(l.io);
                    continue;
                }
            }
            l.finish(d);
        }
    }

    fn serve(l: *Loader, f: *fetch.Fetcher, d: *Done) void {
        const a = d.arena.allocator();
        const j = d.job;
        var r: fetch.Request = .{ .url = j.url, .kind = j.kind, .trusted = j.trusted, .secure_parent = j.secure_parent, .reload = j.reload };
        var kept: ?fetch.Success = null;
        {
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);
            if (j.page < l.current_page and j.kind != .document) return;
            if (l.cache.get(j.url)) |e| if (!e.trusted or j.trusted) {
                kept = Cache.copy(a, e.response) catch null;
                if (kept) |k| {
                    if (!j.reload and l.seconds() < e.fresh_until) {
                        d.result = .{ .ok = k };
                        return;
                    }
                    if (k.etag.len > 0) r.etag = k.etag;
                    if (k.last_modified.len > 0) r.last_modified = k.last_modified;
                }
            };
        }
        d.result = f.fetch(a, r);
        if (d.result != .ok) return;
        const got = d.result.ok;
        if (got.status == 304) if (kept) |k| {
            d.result = .{ .ok = k };
            var again = k;
            again.max_age = got.max_age orelse k.max_age;
            l.mutex.lockUncancelable(l.io);
            defer l.mutex.unlock(l.io);
            l.cache.put(l.gpa, j.url, again, j.kind, j.trusted, l.seconds());
            return;
        };
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.cache.put(l.gpa, j.url, got, j.kind, got.local, l.seconds());
    }

    fn pictureLoop(l: *Loader) void {
        while (l.take(&l.pictures, &l.more_pictures)) |d| {
            const ok = d.result.ok;
            if (ok.status == 200) d.picture = decode.decode(l.gpa, ok.body) catch null;
            l.finish(d);
        }
    }
};
