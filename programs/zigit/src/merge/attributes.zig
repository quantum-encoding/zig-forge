//! What `.gitattributes` says about merging: `merge`, `-merge`, `merge=NAME`, the macro
//! `binary`, and `conflict-marker-size`. The files are those of our side.

const std = @import("std");
const three_way = @import("three_way.zig");
const LooseStore = @import("../object/loose_store.zig").LooseStore;
const pattern = @import("../ignore/pattern.zig");

pub const Rule = struct {
    merge: enum {
        lines,
        /// Leave it to the user whenever both sides changed it. Also for drivers that the
        /// user has made: they are not run here.
        never,
        /// Take the lines of both sides instead of a conflict.
        both,
    } = .lines,
    marker_size: u16 = 7,
};

const Line = struct { pattern: pattern.Pattern, words: []const u8 };

pub const Rules = struct {
    arena: std.mem.Allocator,
    store: *LooseStore,
    tree: three_way.Map,
    files: std.StringHashMapUnmanaged([]const Line) = .empty,

    /// Files nearer to `path` count more, and later lines count more than earlier ones.
    pub fn of(r: *Rules, path: []const u8) !Rule {
        var rule: Rule = .{};
        try r.apply("", path, &rule);
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, from, '/')) |slash| : (from = slash + 1)
            try r.apply(path[0 .. slash + 1], path[slash + 1 ..], &rule);
        return rule;
    }

    fn apply(r: *Rules, dir: []const u8, rest: []const u8, rule: *Rule) !void {
        for (try r.linesOf(dir)) |l| {
            if (!l.pattern.matches(rest, false)) continue;
            var words = std.mem.tokenizeAny(u8, l.words, " \t\r");
            while (words.next()) |w| {
                if (is(w, "merge") or is(w, "!merge") or is(w, "merge=text")) {
                    rule.merge = .lines;
                } else if (is(w, "merge=union")) {
                    rule.merge = .both;
                } else if (is(w, "-merge") or is(w, "binary") or std.mem.startsWith(u8, w, "merge=")) {
                    rule.merge = .never;
                } else if (std.mem.cutPrefix(u8, w, "conflict-marker-size=")) |n| {
                    rule.marker_size = std.fmt.parseInt(u16, n, 10) catch 7;
                    if (rule.marker_size == 0) rule.marker_size = 7;
                }
            }
        }
    }

    fn linesOf(r: *Rules, dir: []const u8) ![]const Line {
        if (r.files.get(dir)) |l| return l;
        var out: std.ArrayList(Line) = .empty;
        const name = try std.mem.concat(r.arena, u8, &.{ dir, ".gitattributes" });
        if (r.tree.get(name)) |slot| {
            const text = try r.store.read(r.arena, slot.oid);
            var it = std.mem.splitScalar(u8, text.payload, '\n');
            while (it.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (line.len == 0 or line[0] == '#' or std.mem.startsWith(u8, line, "[attr]")) continue;
                const end = std.mem.indexOfAny(u8, line, " \t") orelse continue;
                const p = pattern.compile(r.arena, line[0..end]) catch |e| switch (e) {
                    // A pattern that is not understood may be meant for any file.
                    error.UnsupportedPatternCharClass => (try pattern.compile(r.arena, "*")).?,
                    else => return e,
                } orelse continue;
                try out.append(r.arena, .{ .pattern = p, .words = line[end..] });
            }
        }
        try r.files.put(r.arena, try r.arena.dupe(u8, dir), out.items);
        return out.items;
    }
};

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
