//! The glyph atlas: A8 pages with shelf packing, keyed by font, glyph, pixel size and
//! quarter-pixel offset. When every page is full the least recently used page is cleared and
//! reused; its glyphs are rasterized again on their next use. Glyphs without a picture take no
//! page, and are forgotten when there are `max_empty` of them.

const std = @import("std");
const Bitmap = @import("raster.zig").Bitmap;

pub const Key = struct {
    font: u16,
    glyph: u16,
    /// Pixel size in 1/64 px.
    size: u32,
    /// Quarter-pixel x offset, 0..3.
    subpx: u2,
};

pub const Entry = struct {
    page: u16,
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    /// Bitmap placement relative to the pen (see `raster.Bitmap`).
    left: i16,
    top: i16,
};

pub const Atlas = struct {
    allocator: std.mem.Allocator,
    page_size: u16,
    max_pages: u16,
    pages: std.ArrayList(Page) = .empty,
    map: std.AutoHashMapUnmanaged(Key, Entry) = .empty,
    /// Keys without a picture, some perhaps twice.
    empty: std.ArrayList(Key) = .empty,
    tick: u64 = 0,
    evictions: u64 = 0,

    pub const max_empty = 4096;

    const Page = struct {
        data: []u8,
        /// What was put on it. `map` may have some of them elsewhere by now.
        keys: std.ArrayList(Key) = .empty,
        shelves: std.ArrayList(Shelf) = .empty,
        next_y: u32 = 0,
        used: u64 = 0,
    };
    const Shelf = struct { y: u32, h: u32, x: u32 };

    pub fn init(allocator: std.mem.Allocator, page_size: u16, max_pages: u16) Atlas {
        return .{ .allocator = allocator, .page_size = page_size, .max_pages = @max(1, max_pages) };
    }

    pub fn deinit(self: *Atlas) void {
        for (self.pages.items) |*p| {
            self.allocator.free(p.data);
            p.shelves.deinit(self.allocator);
            p.keys.deinit(self.allocator);
        }
        self.pages.deinit(self.allocator);
        self.map.deinit(self.allocator);
        self.empty.deinit(self.allocator);
        self.* = undefined;
    }

    /// The entry for `key`, marking its page used.
    pub fn get(self: *Atlas, key: Key) ?Entry {
        const e = self.map.get(key) orelse return null;
        self.tick += 1;
        if (e.w != 0) self.pages.items[e.page].used = self.tick;
        return e;
    }

    /// Store `b` under `key`, evicting the least recently used page when every page is full.
    pub fn put(self: *Atlas, key: Key, b: Bitmap) !Entry {
        // One pixel of padding right and below keeps neighbours apart.
        if (b.width + 1 > self.page_size or b.height + 1 > self.page_size) return error.GlyphTooLarge;
        self.tick += 1;
        var e = Entry{ .page = 0, .x = 0, .y = 0, .w = @intCast(b.width), .h = @intCast(b.height), .left = @intCast(b.left), .top = @intCast(b.top) };
        try self.map.ensureUnusedCapacity(self.allocator, 1);
        if (b.width == 0 or b.height == 0) {
            e.w = 0;
            e.h = 0;
            if (self.empty.items.len >= max_empty) {
                for (self.empty.items) |k| {
                    if (self.map.get(k)) |old| if (old.w == 0) {
                        _ = self.map.remove(k);
                    };
                }
                self.empty.clearRetainingCapacity();
            }
            try self.empty.append(self.allocator, key);
            self.map.putAssumeCapacity(key, e); // zig-lens-ignore: ASSUME-CAPACITY room for one is made above
            return e;
        }
        const spot = for (self.pages.items, 0..) |*p, i| {
            if (try self.place(p, b.width + 1, b.height + 1)) |xy| break .{ i, xy };
        } else if (self.pages.items.len < self.max_pages) blk: {
            try self.pages.ensureUnusedCapacity(self.allocator, 1);
            const data = try self.allocator.alloc(u8, @as(usize, self.page_size) * self.page_size);
            @memset(data, 0);
            self.pages.appendAssumeCapacity(.{ .data = data }); // zig-lens-ignore: ASSUME-CAPACITY room for one is made above
            const i = self.pages.items.len - 1;
            break :blk .{ i, (try self.place(&self.pages.items[i], b.width + 1, b.height + 1)).? };
        } else blk: {
            var lru: usize = 0;
            for (self.pages.items, 0..) |p, i| {
                if (p.used < self.pages.items[lru].used) lru = i;
            }
            self.evict(@intCast(lru));
            break :blk .{ lru, (try self.place(&self.pages.items[lru], b.width + 1, b.height + 1)).? };
        };
        e.page = @intCast(spot[0]);
        e.x = @intCast(spot[1][0]);
        e.y = @intCast(spot[1][1]);
        const page = &self.pages.items[e.page];
        page.used = self.tick;
        page.keys.appendAssumeCapacity(key); // zig-lens-ignore: ASSUME-CAPACITY `place` makes room for one
        for (0..b.height) |y| {
            @memcpy(page.data[(e.y + y) * self.page_size + e.x ..][0..b.width], b.data[y * b.width ..][0..b.width]);
        }
        self.map.putAssumeCapacity(key, e); // zig-lens-ignore: ASSUME-CAPACITY room for one is made at the start
        return e;
    }

    /// A `w`×`h` spot on an existing shelf of about that height, or on a new shelf; null if the
    /// page is full. Makes room for its key too.
    fn place(self: *Atlas, p: *Page, w: u32, h: u32) !?[2]u32 {
        try p.keys.ensureUnusedCapacity(self.allocator, 1);
        for (p.shelves.items) |*s| {
            // Reuse a shelf only if it is not much taller than the glyph.
            if (s.h >= h and s.h <= h + h / 4 + 2 and self.page_size - s.x >= w) {
                const xy = [2]u32{ s.x, s.y };
                s.x += w;
                return xy;
            }
        }
        if (self.page_size - p.next_y < h) return null;
        try p.shelves.append(self.allocator, .{ .y = p.next_y, .h = h, .x = w });
        const xy = [2]u32{ 0, p.next_y };
        p.next_y += h;
        return xy;
    }

    fn evict(self: *Atlas, page: u16) void {
        const p = &self.pages.items[page];
        p.shelves.clearRetainingCapacity();
        p.next_y = 0;
        @memset(p.data, 0);
        for (p.keys.items) |k| {
            if (self.map.get(k)) |e| if (e.w != 0 and e.page == page) {
                _ = self.map.remove(k);
            };
        }
        p.keys.clearRetainingCapacity();
        self.evictions += 1;
    }

    /// A page's pixels, `page_size` bytes per row.
    pub fn pageData(self: *const Atlas, page: u16) []const u8 {
        return self.pages.items[page].data;
    }
};

const testing = std.testing;

fn bitmap(w: u32, h: u32, fill: u8) !Bitmap {
    const d = try testing.allocator.alloc(u8, w * h);
    for (d, 0..) |*v, i| v.* = fill +% @as(u8, @truncate(i));
    return .{ .data = d, .width = w, .height = h, .left = -1, .top = -7 };
}

fn expectPixels(a: *const Atlas, e: Entry, b: Bitmap) !void {
    const data = a.pageData(e.page);
    for (0..b.height) |y| for (0..b.width) |x| {
        try testing.expectEqual(b.at(@intCast(x), @intCast(y)), data[(e.y + y) * a.page_size + e.x + x]);
    };
}

test "put copies the bitmap; get finds it; keys differ by size and quarter offset" {
    var a = Atlas.init(testing.allocator, 64, 2);
    defer a.deinit();
    var b = try bitmap(5, 9, 10);
    defer b.deinit(testing.allocator);
    const k = Key{ .font = 0, .glyph = 36, .size = 13 * 64, .subpx = 0 };
    const e = try a.put(k, b);
    try testing.expectEqual(@as(u16, 5), e.w);
    try testing.expectEqual(@as(i16, -7), e.top);
    try expectPixels(&a, e, b);
    try testing.expectEqual(e, a.get(k).?);
    try testing.expect(a.get(.{ .font = 0, .glyph = 36, .size = 13 * 64, .subpx = 1 }) == null);
    try testing.expect(a.get(.{ .font = 0, .glyph = 36, .size = 14 * 64, .subpx = 0 }) == null);
    const z = try a.put(.{ .font = 0, .glyph = 3, .size = 64, .subpx = 0 }, .{});
    try testing.expectEqual(@as(u16, 0), z.w);
}

test "a glyph that moved to another page stays when its old page is evicted" {
    var a = Atlas.init(testing.allocator, 32, 2);
    defer a.deinit();
    var b = try bitmap(30, 30, 1);
    defer b.deinit(testing.allocator);
    const k = Key{ .font = 0, .glyph = 0, .size = 64, .subpx = 0 };
    try testing.expectEqual(@as(u16, 0), (try a.put(k, b)).page);
    try testing.expectEqual(@as(u16, 1), (try a.put(k, b)).page);
    for (1..20) |i| {
        _ = a.get(k);
        try testing.expectEqual(@as(u16, 0), (try a.put(.{ .font = 0, .glyph = @intCast(i), .size = 64, .subpx = 0 }, b)).page);
        try testing.expectEqual(@as(u16, 1), a.get(k).?.page);
        try testing.expectEqual(@as(usize, 1), a.pages.items[0].keys.items.len);
    }
}

test "glyphs larger than a page are refused" {
    var a = Atlas.init(testing.allocator, 32, 1);
    defer a.deinit();
    var b = try bitmap(40, 4, 0);
    defer b.deinit(testing.allocator);
    try testing.expectError(error.GlyphTooLarge, a.put(.{ .font = 0, .glyph = 1, .size = 64, .subpx = 0 }, b));
}

test "the least recently used page is the one evicted" {
    var a = Atlas.init(testing.allocator, 32, 2);
    defer a.deinit();
    var b = try bitmap(30, 30, 1);
    defer b.deinit(testing.allocator);
    const k0 = Key{ .font = 0, .glyph = 0, .size = 64, .subpx = 0 };
    const k1 = Key{ .font = 0, .glyph = 1, .size = 64, .subpx = 0 };
    const k2 = Key{ .font = 0, .glyph = 2, .size = 64, .subpx = 0 };
    const e0 = try a.put(k0, b);
    const e1 = try a.put(k1, b);
    try testing.expect(e0.page != e1.page);
    _ = a.get(k0); // page of k0 is now the more recent
    const e2 = try a.put(k2, b);
    try testing.expectEqual(e1.page, e2.page);
    try testing.expect(a.get(k1) == null);
    try testing.expect(a.get(k0) != null);
    try testing.expectEqual(@as(u64, 1), a.evictions);
}

test "property: live entries stay a pixel apart and keep their pixels, through evictions" {
    var prng = std.Random.DefaultPrng.init(0xa71a5);
    const r = prng.random();
    var a = Atlas.init(testing.allocator, 96, 3);
    defer a.deinit();
    var model: std.AutoHashMapUnmanaged(Key, Bitmap) = .empty;
    defer {
        var it = model.valueIterator();
        while (it.next()) |b| b.deinit(testing.allocator);
        model.deinit(testing.allocator);
    }
    for (0..600) |i| {
        const k = Key{ .font = r.uintLessThan(u16, 2), .glyph = @intCast(i), .size = 64 * r.intRangeAtMost(u16, 8, 40), .subpx = r.int(u2) };
        const b = try bitmap(r.intRangeAtMost(u32, 1, 30), r.intRangeAtMost(u32, 1, 40), r.int(u8));
        _ = try a.put(k, b);
        try model.put(testing.allocator, k, b);
        // Every entry still in the atlas holds its glyph, inside its page, disjoint from the rest.
        var live: std.ArrayList(Entry) = .empty;
        defer live.deinit(testing.allocator);
        var it = model.iterator();
        while (it.next()) |kv| {
            const e = a.get(kv.key_ptr.*) orelse continue;
            try testing.expect(@as(u32, e.x) + e.w <= a.page_size and @as(u32, e.y) + e.h <= a.page_size);
            try expectPixels(&a, e, kv.value_ptr.*);
            for (live.items) |o| {
                if (o.page != e.page) continue;
                // At least one pixel apart: the padding a filtered sample needs.
                const apart = e.x + e.w < o.x or o.x + o.w < e.x or e.y + e.h < o.y or o.y + o.h < e.y;
                try testing.expect(apart);
            }
            try live.append(testing.allocator, e);
        }
    }
    try testing.expect(a.evictions > 0);
    try testing.expect(a.pages.items.len <= 3);
}
