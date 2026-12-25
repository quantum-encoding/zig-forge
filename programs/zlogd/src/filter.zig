//! Which entries to show.
const std = @import("std");
const entry = @import("entry.zig");

pub const Filter = struct {
    /// The attested unit name. A message whose sender merely calls itself this does not match.
    unit: ?[]const u8 = null,
    /// The name the sender gave itself.
    tag: ?[]const u8 = null,
    uid: ?u32 = null,
    /// Least severe to show.
    severity: entry.Severity = .debug,
    kernel_only: bool = false,
    /// Inclusive, by the daemon's clock and never the sender's timestamp.
    since: ?i64 = null,
    until: ?i64 = null,
    boot: ?[16]u8 = null,

    pub fn matches(f: *const Filter, v: *const entry.View) bool {
        const h = v.head;
        if (@backingInt(h.severity) > @backingInt(f.severity)) return false;
        if (f.kernel_only and h.source != .kernel) return false;
        if (f.since) |t| if (h.realtime < t) return false;
        if (f.until) |t| if (h.realtime > t) return false;
        if (f.boot) |b| if (!std.mem.eql(u8, &b, &h.boot)) return false;
        if (f.uid) |u| if (v.getInt(.uid) != u) return false;
        if (f.unit) |u| if (!std.mem.eql(u8, u, v.get(.unit) orelse return false)) return false;
        if (f.tag) |t| if (!std.mem.eql(u8, t, v.get(.tag) orelse return false)) return false;
        return true;
    }
};

/// A severity by RFC 5424 number or by the names syslog.conf uses.
pub fn parseSeverity(s: []const u8) ?entry.Severity {
    if (s.len == 1 and s[0] >= '0' and s[0] <= '7') return @fromBackingInt(@intCast(s[0] - '0'));
    if (std.meta.stringToEnum(entry.Severity, s)) |v| return v;
    const aliases = [_]struct { []const u8, entry.Severity }{ .{ "panic", .emerg }, .{ "error", .err }, .{ "warn", .warning } };
    for (aliases) |a| if (std.mem.eql(u8, s, a[0])) return a[1];
    return null;
}
