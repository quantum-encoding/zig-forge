//! Three-way merge of texts, line by line: what two sides made of the same base becomes
//! one text, and where both changed the same place differently, a conflict.
//!
//! The rules and the look of conflicts are those of `git merge-file`. Lines are compared
//! by the module zdiff, whose work is bounded whatever the texts are.

const std = @import("std");
const lines = @import("zdiff");
const Allocator = std.mem.Allocator;
const Text = lines.Text;

pub const Style = enum {
    /// Both sides, without what they have in common.
    merge,
    /// Both sides whole, with the base between them.
    diff3,
    /// As `diff3`, but lines that both sides begin or end with stand outside.
    zdiff3,
};

pub const Favor = enum {
    none,
    /// Instead of a conflict, take one side, the other, or both.
    ours,
    theirs,
    both,
};

pub const Options = struct {
    style: Style = .merge,
    favor: Favor = .none,
    marker_size: u16 = 7,
    /// They stand behind the markers. Null for nothing.
    ours: ?[]const u8 = null,
    base: ?[]const u8 = null,
    theirs: ?[]const u8 = null,
    /// Keeps chosen input from making the comparison slow; no effect on the result.
    seed: u64 = 0,
};

pub const Result = struct {
    text: []u8,
    /// None were left if a side was favored.
    conflicts: usize,

    pub fn deinit(r: *Result, gpa: Allocator) void {
        gpa.free(r.text);
        r.* = undefined;
    }
};

pub const Error = lines.Error || error{Binary};

/// Git looks for a NUL in as much of a file.
const binary_look = 8000;

pub fn isBinary(b: []const u8) bool {
    return std.mem.indexOfScalar(u8, b[0..@min(b.len, binary_look)], 0) != null;
}

/// Without a horizon the comparison leaves out the common end of the two texts, and a change
/// stops there on its way down. The same change in both sides would then stand in two places,
/// and be taken twice.
fn asWhole(seed: u64) lines.Options {
    return .{ .seed = seed, .horizon = std.math.maxInt(usize) };
}

const Range = struct {
    from: usize,
    to: usize,

    fn len(r: Range) usize {
        return r.to - r.from;
    }
};

/// A place where at least one side is not like the base. The lines between two of them are
/// the same in both sides.
const Hunk = struct {
    from: enum { ours, theirs, conflict },
    base: Range,
    ours: Range,
    theirs: Range,
};

pub fn merge(gpa: Allocator, base: []const u8, ours: []const u8, theirs: []const u8, o: Options) Error!Result {
    for ([_][]const u8{ base, ours, theirs }) |b| if (isBinary(b)) return error.Binary;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t: Texts = .{ .base = try .init(arena, base), .ours = try .init(arena, ours), .theirs = try .init(arena, theirs) };

    const a = try lines.compare(arena, t.base, t.ours, asWhole(o.seed));
    const b = try lines.compare(arena, t.base, t.theirs, asWhole(o.seed));
    var hunks = try t.pair(arena, a, b);
    switch (o.style) {
        .merge => hunks = try t.join(arena, try t.refine(arena, hunks, o.seed)),
        .diff3 => {},
        .zdiff3 => for (hunks.items) |*h| if (h.from == .conflict) t.trim(h),
    }
    return t.write(gpa, hunks.items, o);
}

const Hunks = std.ArrayList(Hunk);

const Texts = struct {
    base: Text,
    ours: Text,
    theirs: Text,

    /// Bring the changes of both sides together. Those that overlap or touch are one hunk.
    fn pair(t: *const Texts, arena: Allocator, a: []const lines.Change, b: []const lines.Change) Error!Hunks {
        var out: Hunks = .empty;
        var i: usize = 0;
        var j: usize = 0;
        // Where the lines behind the last hunk stand in each side.
        var base: usize = 0;
        var ours: usize = 0;
        var theirs: usize = 0;
        while (i < a.len or j < b.len) {
            const start = @min(if (i < a.len) a[i].a else std.math.maxInt(usize), if (j < b.len) b[j].a else std.math.maxInt(usize));
            var end = start;
            const first_a = i;
            const first_b = j;
            var grow_ours: isize = 0;
            var grow_theirs: isize = 0;
            while (true) {
                if (i < a.len and a[i].a <= end) {
                    end = @max(end, a[i].a + a[i].deleted);
                    grow_ours += grown(a[i]);
                    i += 1;
                } else if (j < b.len and b[j].a <= end) {
                    end = @max(end, b[j].a + b[j].deleted);
                    grow_theirs += grown(b[j]);
                    j += 1;
                } else break;
            }
            const before = start - base;
            var h: Hunk = .{
                .from = .conflict,
                .base = .{ .from = start, .to = end },
                .ours = .{ .from = ours + before, .to = add(ours + before + (end - start), grow_ours) },
                .theirs = .{ .from = theirs + before, .to = add(theirs + before + (end - start), grow_theirs) },
            };
            if (j == first_b) {
                h.from = .ours;
            } else if (i == first_a) {
                h.from = .theirs;
            }
            // The same change on both sides is nothing special.
            if (!t.same(h.ours, h.theirs)) try out.append(arena, h);
            base = end;
            ours = h.ours.to;
            theirs = h.theirs.to;
        }
        return out;
    }

    fn grown(c: lines.Change) isize {
        return @as(isize, @intCast(c.inserted)) - @as(isize, @intCast(c.deleted));
    }

    fn add(n: usize, d: isize) usize {
        return @intCast(@as(isize, @intCast(n)) + d);
    }

    fn same(t: *const Texts, a: Range, b: Range) bool {
        return a.len() == b.len() and std.mem.eql(u8, slice(t.ours, a), slice(t.theirs, b));
    }

    /// Of each conflict leave only where the two sides differ from each other.
    fn refine(t: *const Texts, arena: Allocator, hunks: Hunks, seed: u64) Error!Hunks {
        var out: Hunks = .empty;
        for (hunks.items) |h| {
            if (h.from != .conflict or h.ours.len() == 0 or h.theirs.len() == 0) {
                try out.append(arena, h);
                continue;
            }
            const changes = try lines.compare(arena, try .init(arena, slice(t.ours, h.ours)), try .init(arena, slice(t.theirs, h.theirs)), asWhole(seed));
            // Without any, both sides did the same, and what is not in a hunk is taken from ours.
            for (changes) |c| try out.append(arena, .{
                .from = .conflict,
                .base = h.base,
                .ours = .{ .from = h.ours.from + c.a, .to = h.ours.from + c.a + c.deleted },
                .theirs = .{ .from = h.theirs.from + c.b, .to = h.theirs.from + c.b + c.inserted },
            });
        }
        return out;
    }

    /// Make one of two conflicts with little between them: three lines, or any number that
    /// have no letters or digits.
    fn join(t: *const Texts, arena: Allocator, hunks: Hunks) Error!Hunks {
        var out: Hunks = .empty;
        for (hunks.items) |h| {
            if (h.from == .conflict and out.items.len > 0) {
                const last = &out.items[out.items.len - 1];
                const between: Range = .{ .from = last.ours.to, .to = h.ours.from };
                // A change of one side only keeps the conflicts around it apart.
                if (last.from == .conflict and (between.len() <= 3 or !hasWord(slice(t.ours, between)))) {
                    last.ours.to = h.ours.to;
                    last.theirs.to = h.theirs.to;
                    continue;
                }
            }
            try out.append(arena, h);
        }
        return out;
    }

    fn hasWord(b: []const u8) bool {
        for (b) |c| if (std.ascii.isAlphanumeric(c)) return true;
        return false;
    }

    fn trim(t: *const Texts, h: *Hunk) void {
        while (h.ours.len() > 0 and h.theirs.len() > 0 and std.mem.eql(u8, t.ours.line(h.ours.from), t.theirs.line(h.theirs.from))) {
            h.ours.from += 1;
            h.theirs.from += 1;
        }
        while (h.ours.len() > 0 and h.theirs.len() > 0 and std.mem.eql(u8, t.ours.line(h.ours.to - 1), t.theirs.line(h.theirs.to - 1))) {
            h.ours.to -= 1;
            h.theirs.to -= 1;
        }
    }

    fn write(t: *const Texts, gpa: Allocator, hunks: []const Hunk, o: Options) Error!Result {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var conflicts: usize = 0;
        // Everything between two hunks is taken from our side.
        var at: usize = 0;
        for (hunks) |h| {
            try out.appendSlice(gpa, slice(t.ours, .{ .from = at, .to = h.ours.from }));
            at = h.ours.to;
            switch (h.from) {
                .ours => try out.appendSlice(gpa, slice(t.ours, h.ours)),
                .theirs => try out.appendSlice(gpa, slice(t.theirs, h.theirs)),
                .conflict => switch (o.favor) {
                    .ours => try out.appendSlice(gpa, slice(t.ours, h.ours)),
                    .theirs => try out.appendSlice(gpa, slice(t.theirs, h.theirs)),
                    .both => {
                        const cr = t.carriage(h);
                        try whole(gpa, &out, slice(t.ours, h.ours), cr);
                        try out.appendSlice(gpa, slice(t.theirs, h.theirs));
                    },
                    .none => {
                        conflicts += 1;
                        const cr = t.carriage(h);
                        try marker(gpa, &out, '<', o.marker_size, o.ours, cr);
                        try whole(gpa, &out, slice(t.ours, h.ours), cr);
                        if (o.style != .merge) {
                            try marker(gpa, &out, '|', o.marker_size, o.base, cr);
                            try whole(gpa, &out, slice(t.base, h.base), cr);
                        }
                        try marker(gpa, &out, '=', o.marker_size, null, cr);
                        try whole(gpa, &out, slice(t.theirs, h.theirs), cr);
                        try marker(gpa, &out, '>', o.marker_size, o.theirs, cr);
                    },
                },
            }
        }
        try out.appendSlice(gpa, slice(t.ours, .{ .from = at, .to = t.ours.count() }));
        return .{ .text = try out.toOwnedSlice(gpa), .conflicts = conflicts };
    }

    /// Whether the markers of a conflict end in CR LF: if the base begins with such a line and
    /// no line in front of the conflict ends otherwise.
    fn carriage(t: *const Texts, h: Hunk) bool {
        return (endsInCrLf(t.base, 0) orelse false) and
            (endsInCrLf(t.ours, h.ours.from -| 1) orelse true) and
            (endsInCrLf(t.theirs, h.theirs.from -| 1) orelse true);
    }

    /// Null where there is no line whose end is known.
    fn endsInCrLf(x: Text, i: usize) ?bool {
        if (x.count() == 0) return null;
        var l = x.line(i);
        if (i + 1 == x.count() and x.unfinished()) {
            if (i == 0) return null;
            l = x.line(i - 1);
        }
        return std.mem.endsWith(u8, l, "\r\n");
    }
};

fn slice(t: Text, r: Range) []const u8 {
    return t.bytes[t.starts[r.from]..t.starts[r.to]];
}

fn whole(gpa: Allocator, out: *std.ArrayList(u8), b: []const u8, cr: bool) Allocator.Error!void {
    try out.appendSlice(gpa, b);
    if (b.len > 0 and b[b.len - 1] != '\n') try out.appendSlice(gpa, if (cr) "\r\n" else "\n");
}

fn marker(gpa: Allocator, out: *std.ArrayList(u8), c: u8, size: u16, label: ?[]const u8, cr: bool) Allocator.Error!void {
    try out.appendNTimes(gpa, c, size);
    if (label) |l| {
        try out.append(gpa, ' ');
        try out.appendSlice(gpa, l);
    }
    try out.appendSlice(gpa, if (cr) "\r\n" else "\n");
}
