//! Script itemisation: cut text into runs a shaper can take, one script each (UAX #24 §5).
//!
//! Common and Inherited characters join the run around them; a character with
//! Script_Extensions joins a run any of its scripts could be in and narrows the choice; a
//! closing bracket goes back to the script its opening bracket was in. A combining mark never
//! starts a run, so a cluster is never cut.
const std = @import("std");
const ucd = @import("ucd/script.zig");
const segment_ucd = @import("ucd/segment.zig");
const bidi_ucd = @import("ucd/bidi.zig");

pub const Script = ucd.Script;

/// Any u32; unassigned and out of range values are `zzzz`.
pub fn of(cp: u32) Script {
    return ucd.script.get(cp);
}

/// Script_Extensions, or empty when it is just `{ of(cp) }`.
pub fn extensions(cp: u32) []const Script {
    return ucd.extension_sets[ucd.script_extensions.get(cp)];
}

/// The script with an ISO 15924 code (`Arab`), any case; null if Unicode has no such value.
pub fn fromTag(tag: [4]u8) ?Script {
    for (ucd.tags, 0..) |t, i| {
        if (std.ascii.eqlIgnoreCase(&t, &tag)) return @fromBackingInt(@intCast(i));
    }
    return null;
}

pub const Run = struct { start: usize, end: usize, script: Script };

const Set = std.StaticBitSet(256);

pub const Runs = struct {
    text: []const u32,
    pos: usize = 0,
    /// Opening brackets still waiting, innermost last; when full the oldest is forgotten.
    open: [64]Open = undefined,
    depth: usize = 0,

    const Open = struct { closer: u32, script: ?Script };

    pub fn next(self: *Runs) ?Run {
        const start = self.pos;
        if (start >= self.text.len) return null;
        var candidates = Set.full;
        // The first explicit Script seen; it wins over a choice made from extensions alone.
        var explicit: ?Script = null;
        var narrowed = false;
        var i = start;
        while (i < self.text.len) : (i += 1) {
            const cp = self.text[i];
            const sc = of(cp);
            const ext = extensions(cp);
            var closing: ?usize = null;
            if (sc == .zyyy) {
                if (self.findCloser(cp)) |d| {
                    closing = d;
                    if (self.open[d].script) |s| {
                        if (!candidates.isSet(@backingInt(s))) break;
                        candidates = single(s);
                        explicit = explicit orelse s;
                        narrowed = true;
                    }
                }
            }
            if (closing) |d| {
                self.depth = d;
                continue;
            }
            var set = Set.empty;
            if (ext.len > 0) {
                for (ext) |s| set.set(@backingInt(s));
            } else if (sc == .zyyy or sc == .zinh) {
                set = Set.full;
            } else set.set(@backingInt(sc));
            const both = candidates.intersectWith(set);
            if (both.findFirstSet() == null) {
                if (i > start and extends(cp)) continue;
                break;
            }
            if (ext.len > 0 or (sc != .zyyy and sc != .zinh)) narrowed = true;
            candidates = both;
            if (explicit == null and sc != .zyyy and sc != .zinh) explicit = sc;
            if (closerOf(cp)) |c| self.push(c);
        }
        const script: Script = explicit orelse if (narrowed) @fromBackingInt(@intCast(candidates.findFirstSet().?)) else .zyyy;
        // Brackets opened in this run (only they still lack a script) belong to it.
        if (narrowed) for (self.open[0..self.depth]) |*o| {
            o.script = o.script orelse script;
        };
        self.pos = i;
        return .{ .start = start, .end = i, .script = script };
    }

    fn single(s: Script) Set {
        var set = Set.empty;
        set.set(@backingInt(s));
        return set;
    }

    fn push(self: *Runs, closer: u32) void {
        if (self.depth == self.open.len) {
            std.mem.copyForwards(Open, self.open[0 .. self.open.len - 1], self.open[1..]);
            self.depth -= 1;
        }
        self.open[self.depth] = .{ .closer = closer, .script = null };
        self.depth += 1;
    }

    fn findCloser(self: *const Runs, cp: u32) ?usize {
        if (bracketOf(cp) == null) return null;
        var d = self.depth;
        while (d > 0) {
            d -= 1;
            if (self.open[d].closer == cp) return d;
        }
        return null;
    }
};

/// Grapheme_Cluster_Break=Extend: part of the character before it, whatever its script.
fn extends(cp: u32) bool {
    return segment_ucd.grapheme.get(cp).gcb == @backingInt(segment_ucd.GraphemeBreak.extend);
}

fn bracketOf(cp: u32) ?bidi_ucd.Bracket {
    const i = std.sort.binarySearch(bidi_ucd.Bracket, &bidi_ucd.brackets, cp, struct {
        fn order(k: u32, e: bidi_ucd.Bracket) std.math.Order {
            return std.math.order(k, e.cp);
        }
    }.order) orelse return null;
    return bidi_ucd.brackets[i];
}

fn closerOf(cp: u32) ?u32 {
    const b = bracketOf(cp) orelse return null;
    return if (b.open) b.pair else null;
}
