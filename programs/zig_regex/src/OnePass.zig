//! For anchored patterns where each byte leaves one way to go on: one thread, so groups cost
//! no more than the match itself. Most patterns with groups that parse a line are like this.

const OnePass = @This();
const std = @import("std");
const Prog = @import("Prog.zig");
const parse = @import("parse.zig");
const Allocator = std.mem.Allocator;
const none = @import("Pike.zig").none;

/// What to do on the way to a state. Next is 0 where there is no way.
const Way = packed struct(u64) {
    next: u20 = 0,
    /// A match that ends here is preferred to going on.
    match_first: bool = false,
    looks: u11 = 0,
    /// Bit i: group place i + 2.
    slots: u32 = 0,
};
/// Places that a program may set, those of the whole match included.
pub const max_slots = 34;
const max_bytes = 1 << 18;

/// One row for each state, one way for each class of bytes and, last, what a match does.
ways: []const Way,
/// Whether a state is one where the pattern may end.
ends: []const bool,
stride: usize,

pub fn deinit(o: *OnePass, gpa: Allocator) void {
    gpa.free(o.ways);
    gpa.free(o.ends);
}

/// Null when the program is not of this kind.
pub fn init(gpa: Allocator, prog: *const Prog) error{OutOfMemory}!?OnePass {
    if (prog.starts.len != 1) return null;
    const n = prog.insts.len;
    if (n > 1 << 14) return null;
    const stride = @as(usize, prog.class_count) + 1;
    var ways: std.ArrayList(Way) = .empty;
    defer ways.deinit(gpa);
    var ends: std.ArrayList(bool) = .empty;
    defer ends.deinit(gpa);
    var todo: std.ArrayList(u32) = .empty;
    defer todo.deinit(gpa);
    const state_of = try gpa.alloc(u20, n);
    defer gpa.free(state_of);
    @memset(state_of, 0);
    const seen = try gpa.alloc(u32, n);
    defer gpa.free(seen);
    @memset(seen, 0);
    const Step = struct { id: u32, looks: u11, slots: u32 };
    var stack: std.ArrayList(Step) = .empty;
    defer stack.deinit(gpa);

    const B = struct {
        fn state(g: Allocator, w: *std.ArrayList(Way), e: *std.ArrayList(bool), s: usize) !void {
            try w.appendNTimes(g, .{}, s);
            try e.append(g, false);
        }
    };
    try B.state(gpa, &ways, &ends, stride);
    try B.state(gpa, &ways, &ends, stride);
    state_of[prog.start] = 1;
    try todo.append(gpa, prog.start);
    var turn: u32 = 0;
    while (todo.pop()) |first| {
        const row = @as(usize, state_of[first]) * stride;
        turn += 1;
        var matched = false;
        stack.clearRetainingCapacity();
        try stack.append(gpa, .{ .id = first, .looks = 0, .slots = 0 });
        while (stack.pop()) |s| {
            // Two ways to one place: which of them it was could not be told.
            if (seen[s.id] == turn) return null;
            seen[s.id] = turn;
            var one: [1]Prog.Trans = undefined;
            const list: []const Prog.Trans = switch (prog.insts[s.id]) {
                .fail => continue,
                .range => |r| blk: {
                    one[0] = r;
                    break :blk &one;
                },
                .sparse => |x| prog.trans[x.from..x.to],
                .split => |x| {
                    try stack.append(gpa, .{ .id = x[1], .looks = s.looks, .slots = s.slots });
                    try stack.append(gpa, .{ .id = x[0], .looks = s.looks, .slots = s.slots });
                    continue;
                },
                .look => |l| {
                    try stack.append(gpa, .{ .id = l.next, .looks = s.looks | @as(u11, 1) << @intFromEnum(l.look), .slots = s.slots });
                    continue;
                },
                .save => |x| {
                    if (x.slot >= max_slots) return null;
                    try stack.append(gpa, .{ .id = x.next, .looks = s.looks, .slots = s.slots | @as(u32, 1) << @intCast(x.slot - 2) });
                    continue;
                },
                .match => {
                    matched = true;
                    ends.items[row / stride] = true;
                    ways.items[row + stride - 1] = .{ .looks = s.looks, .slots = s.slots };
                    continue;
                },
            };
            for (list) |t| {
                if (t.lo > t.hi) continue;
                if (state_of[t.next] == 0) {
                    const id = ends.items.len;
                    if ((id + 1) * stride * @sizeOf(Way) > max_bytes) return null;
                    state_of[t.next] = @intCast(id);
                    try B.state(gpa, &ways, &ends, stride);
                    try todo.append(gpa, t.next);
                }
                const way: Way = .{ .next = state_of[t.next], .match_first = matched, .looks = s.looks, .slots = s.slots };
                for (prog.classes[t.lo]..@as(usize, prog.classes[t.hi]) + 1) |k| {
                    const w = &ways.items[row + k];
                    if (w.next != 0 and w.* != way) return null;
                    w.* = way;
                }
            }
        }
    }
    const w = try ways.toOwnedSlice(gpa);
    errdefer gpa.free(w);
    return .{ .ways = w, .ends = try ends.toOwnedSlice(gpa), .stride = stride };
}

/// Matches at `from`, no further than `to`, and fills in `out`.
pub fn run(o: *const OnePass, prog: *const Prog, text: Prog.Text, from: usize, to: usize, longest: bool, out: []usize) bool {
    var places: [max_slots]usize = @splat(none);
    places[0] = from;
    const wanted = @min(out.len, places.len);
    const mask: u32 = @intCast((@as(u64, 1) << @intCast(wanted -| 2)) - 1);
    var state: usize = 1;
    var at = from;
    var matched = false;
    while (true) : (at += 1) {
        const row = state * o.stride;
        var here = false;
        if (o.ends[state]) {
            const end = o.ways[row + o.stride - 1];
            if (end.looks == 0 or holds(text, end.looks, at)) {
                here = true;
                matched = true;
                @memcpy(out[0..wanted], places[0..wanted]);
                set(out, end.slots & mask, at);
                out[1] = at;
            }
        }
        if (at == to) break;
        const way = o.ways[row + prog.classes[text.b[at]]];
        if (way.next == 0) break;
        if (here and way.match_first and !longest) break;
        if (way.looks != 0 and !holds(text, way.looks, at)) break;
        set(&places, way.slots & mask, at);
        state = way.next;
    }
    if (matched and out.len > wanted) @memset(out[wanted..], none);
    return matched;
}

fn set(places: []usize, slots: u32, at: usize) void {
    var s = slots;
    while (s != 0) : (s &= s - 1) places[@as(usize, @ctz(s)) + 2] = at;
}

fn holds(text: Prog.Text, looks: u11, at: usize) bool {
    var l = looks;
    while (l != 0) : (l &= l - 1) if (!text.holds(@enumFromInt(@as(u4, @intCast(@ctz(l)))), at)) return false;
    return true;
}
