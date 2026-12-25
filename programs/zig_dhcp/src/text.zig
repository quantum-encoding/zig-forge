//! Names from the network, checked before anything else sees them.
//!
//! A name that passes here holds only letters, digits, '-', '_' and '.', so it can go into
//! resolv.conf, an environment variable or a log as it is. Everything else is refused, not
//! repaired: a repaired name is a name nobody configured.

const std = @import("std");

pub const max_name = 253;

/// A domain name in text form, without the final dot.
pub const Name = struct {
    buf: [max_name]u8 = undefined,
    len: u8 = 0,

    pub fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
    /// Null unless `text` is a well-formed name. One trailing dot and trailing NULs (which some
    /// servers send) are dropped.
    pub fn from(text: []const u8) ?Name {
        var t = std.mem.trimEnd(u8, text, "\x00");
        if (std.mem.endsWith(u8, t, ".")) t = t[0 .. t.len - 1];
        if (!valid(t)) return null;
        var n: Name = .{ .len = @intCast(t.len) };
        @memcpy(n.buf[0..t.len], t);
        return n;
    }
    pub fn format(n: Name, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(n.slice());
    }
};

/// Labels of 1 to 63 letters, digits, '-' and '_', not starting or ending with '-'.
pub fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |l| if (!validLabel(l)) return false;
    return true;
}

pub fn validLabel(l: []const u8) bool {
    if (l.len == 0 or l.len > 63 or l[0] == '-' or l[l.len - 1] == '-') return false;
    for (l) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub const NamesError = error{Malformed};

/// Read names in the wire form of RFC 1035 section 3.1 into `out`. With `compressed`, pointers
/// (RFC 3397) may go back within `data`; without, they are refused (RFC 8415 section 10). Names
/// that are not acceptable as text, or do not fit in `out`, are left out. Any wrong structure
/// voids the whole list.
pub fn readNames(data: []const u8, compressed: bool, out: []Name) NamesError![]Name {
    var count: usize = 0;
    var at: usize = 0;
    while (at < data.len) {
        var name: Name = .{};
        var good = true;
        const next = try readName(data, at, compressed, &name, &good);
        if (good and name.len != 0 and count < out.len) {
            out[count] = name;
            count += 1;
        }
        at = next;
    }
    return out[0..count];
}

/// Returns where the next name starts. `good` turns false for a name that is well-formed on the
/// wire but not acceptable as text.
fn readName(data: []const u8, start: usize, compressed: bool, name: *Name, good: *bool) NamesError!usize {
    var at = start;
    var after: ?usize = null;
    // Each pointer must go before the lowest place read so far, so the walk ends.
    var lowest = start;
    var wire: usize = 1;
    while (true) {
        if (at >= data.len) return error.Malformed;
        const n = data[at];
        switch (n >> 6) {
            0 => {
                if (n == 0) return after orelse at + 1;
                if (at + 1 + n > data.len) return error.Malformed;
                wire += @as(usize, n) + 1;
                if (wire > 255) return error.Malformed;
                const label = data[at + 1 ..][0..n];
                if (!validLabel(label)) good.* = false;
                const dot: usize = @intFromBool(name.len != 0);
                if (dot == 1) name.buf[name.len] = '.';
                @memcpy(name.buf[name.len + dot ..][0..n], label);
                name.len += @intCast(dot + n);
                at += 1 + @as(usize, n);
            },
            3 => {
                if (!compressed or at + 2 > data.len) return error.Malformed;
                const to = @as(usize, n & 0x3f) << 8 | data[at + 1];
                if (to >= lowest) return error.Malformed;
                if (after == null) after = at + 2;
                lowest = to;
                at = to;
            },
            else => return error.Malformed,
        }
    }
}

/// Write `name` (text) in wire form, uncompressed. Null when `out` is too small.
pub fn writeName(name: []const u8, out: []u8) ?usize {
    std.debug.assert(valid(name));
    if (out.len < name.len + 2) return null;
    var at: usize = 0;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |l| {
        out[at] = @intCast(l.len);
        @memcpy(out[at + 1 ..][0..l.len], l);
        at += 1 + l.len;
    }
    out[at] = 0;
    return at + 1;
}
