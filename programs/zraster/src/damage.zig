//! Buffer age (GUI_SPEC §3.3). A scanout buffer's age is how many frames old its contents
//! are: 0 when fresh or resized (unknown), 1 for the buffer just shown, 2 for the other buffer
//! of a two-buffer flip. Frame t into a buffer of age n repaints D(t) ∪ … ∪ D(t−n+1); at
//! age 0, or older than the history kept, it repaints everything. Repainting only D(t) into a
//! two-frame-old buffer leaves D(t−1) stale, and the screen flickers on alternate frames.

const std = @import("std");
const Rect = @import("geom.zig").Rect;
const Region = @import("region.zig").Region;

pub const History = struct {
    /// Damage of the most recent frames, newest at `frames[(head + depth - 1) % depth]`.
    frames: [depth]Region = undefined,
    head: usize = 0,
    count: usize = 0,

    /// Frames remembered: enough for ages up to `depth + 1`.
    pub const depth = 3;

    /// What to repaint (and present) for the frame whose own damage is `current`, rendering
    /// into a buffer of `age`, clipped to `screen`.
    pub fn repaint(self: *const History, current: *const Region, age: u8, screen: Rect) Region {
        if (age == 0 or age - 1 > self.count) return Region.fromRect(screen);
        var g = current.*;
        var k: usize = 0;
        while (k < age - 1) : (k += 1) {
            g.addRegion(&self.frames[(self.head + depth - 1 - k) % depth]);
        }
        g.clip(screen);
        return g;
    }

    /// Record a rendered frame's own damage.
    pub fn push(self: *History, frame: *const Region) void {
        self.frames[self.head] = frame.*;
        self.head = (self.head + 1) % depth;
        if (self.count < depth) self.count += 1;
    }

    /// Forget everything (after a resize, old coordinates mean nothing).
    pub fn reset(self: *History) void {
        self.* = .{};
    }
};

const testing = std.testing;
const full = Rect.init(0, 0, 100, 100);

test "age 0 repaints everything" {
    var h: History = .{};
    const d = Region.fromRect(Rect.init(1, 1, 2, 2));
    h.push(&d);
    const r = h.repaint(&d, 0, full);
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expect(r.rects[0].eql(full));
}

test "age 1 repaints only this frame's damage" {
    var h: History = .{};
    h.push(&Region.fromRect(Rect.init(50, 50, 5, 5)));
    const d = Region.fromRect(Rect.init(1, 1, 2, 2));
    const r = h.repaint(&d, 1, full);
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expect(r.rects[0].eql(Rect.init(1, 1, 2, 2)));
}

test "age n repaints the union of the last n frames' damage" {
    var h: History = .{};
    h.push(&Region.fromRect(Rect.init(90, 90, 5, 5))); // t-3
    h.push(&Region.fromRect(Rect.init(60, 60, 5, 5))); // t-2
    h.push(&Region.fromRect(Rect.init(30, 30, 5, 5))); // t-1
    const d = Region.fromRect(Rect.init(1, 1, 2, 2)); // t
    const r2 = h.repaint(&d, 2, full);
    try testing.expect(r2.contains(1, 1) and r2.contains(30, 30));
    try testing.expect(!r2.contains(60, 60) and !r2.contains(90, 90));
    const r3 = h.repaint(&d, 3, full);
    try testing.expect(r3.contains(60, 60) and !r3.contains(90, 90));
    const r4 = h.repaint(&d, 4, full);
    try testing.expect(r4.contains(90, 90) and !r4.contains(10, 80));
}

test "an age older than the history kept repaints everything" {
    var h: History = .{};
    const d = Region.fromRect(Rect.init(1, 1, 2, 2));
    h.push(&d);
    // Age 3 needs two remembered frames; only one is known.
    try testing.expect(h.repaint(&d, 3, full).rects[0].eql(full));
    h.push(&d);
    h.push(&d);
    h.push(&d);
    try testing.expect(h.repaint(&d, History.depth + 2, full).rects[0].eql(full));
}

test "the repaint region is clipped to the screen" {
    var h: History = .{};
    h.push(&Region.fromRect(Rect.init(-50, -50, 60, 60)));
    const d = Region.fromRect(Rect.init(95, 95, 20, 20));
    const r = h.repaint(&d, 2, full);
    for (r.slice()) |rect| try testing.expect(full.containsRect(rect));
    try testing.expect(r.contains(0, 0) and r.contains(99, 99));
}

test "reset forgets the history" {
    var h: History = .{};
    const d = Region.fromRect(Rect.init(1, 1, 2, 2));
    h.push(&d);
    h.reset();
    try testing.expect(h.repaint(&d, 2, full).rects[0].eql(full));
}
