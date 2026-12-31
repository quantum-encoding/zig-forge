//! What the system says of itself, read from the texts in /proc.

const std = @import("std");

pub const Version = struct { number: []const u8, machine: []const u8 };

/// "Zigix version 0.10.0 (x86_64) #1 SMP"
pub fn version(text: []const u8) ?Version {
    var it = std.mem.tokenizeAny(u8, text, " \n");
    _ = it.next();
    if (!std.mem.eql(u8, it.next() orelse return null, "version")) return null;
    const number = it.next() orelse return null;
    const machine = it.next() orelse return null;
    if (machine.len < 3 or machine[0] != '(' or machine[machine.len - 1] != ')') return null;
    return .{ .number = number, .machine = machine[1 .. machine.len - 1] };
}

pub const Processors = struct { model: ?[]const u8 = null, count: u32 = 0 };

/// From /proc/cpuinfo: how many there are, and what the first is called.
pub fn processors(text: []const u8) Processors {
    var p: Processors = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const key = std.mem.trim(u8, l[0..colon], " \t");
        const value = std.mem.trim(u8, l[colon + 1 ..], " \t");
        if (std.mem.eql(u8, key, "processor")) p.count += 1;
        if (p.model == null and value.len > 0 and std.mem.eql(u8, key, "model name")) p.model = value;
    }
    return p;
}

pub const Mount = struct { device: []const u8, folder: []const u8, kind: []const u8 };

/// The disks in /proc/mounts, each once: where it was mounted first.
pub const Mounts = struct {
    text: []const u8,
    at: usize = 0,

    /// `buf` gets the folder's name, which is spelled with "\040" for a blank there.
    pub fn next(m: *Mounts, buf: []u8) ?Mount {
        while (m.at < m.text.len) {
            const start = m.at;
            const end = std.mem.indexOfScalarPos(u8, m.text, start, '\n') orelse m.text.len;
            m.at = end + 1;
            const x = parse(m.text[start..end]) orelse continue;
            if (!std.mem.startsWith(u8, x.device, "/dev/") or seen(m.text[0..start], x.device)) continue;
            return .{ .device = x.device, .folder = unescape(buf, x.folder) orelse continue, .kind = x.kind };
        }
        return null;
    }

    fn parse(line: []const u8) ?Mount {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        return .{ .device = it.next() orelse return null, .folder = it.next() orelse return null, .kind = it.next() orelse return null };
    }
    fn seen(before: []const u8, device: []const u8) bool {
        var lines = std.mem.splitScalar(u8, before, '\n');
        while (lines.next()) |l| if (parse(l)) |x| if (std.mem.eql(u8, x.device, device)) return true;
        return false;
    }
};

fn unescape(buf: []u8, s: []const u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (n == buf.len) return null;
        if (s[i] == '\\' and i + 4 <= s.len) if (std.fmt.parseInt(u8, s[i + 1 ..][0..3], 8) catch null) |c| {
            buf[n] = c;
            i += 4;
            continue;
        };
        buf[n] = s[i];
        i += 1;
    }
    return buf[0..n];
}

pub const Address = [4]u8;

/// Where what is for no network of its own goes, by the text of /proc/net/route. Its numbers are those of the
/// addresses' bytes read as this machine's own, which is little-endian.
pub fn gateway(routes: []const u8) ?Address {
    var lines = std.mem.tokenizeScalar(u8, routes, '\n');
    while (lines.next()) |l| {
        var it = std.mem.tokenizeAny(u8, l, " \t");
        _ = it.next() orelse continue;
        const to = hex(it.next()) orelse continue;
        const by = hex(it.next()) orelse continue;
        const flags = std.fmt.parseInt(u16, it.next() orelse continue, 16) catch continue;
        // RTF_UP and RTF_GATEWAY.
        if (to != 0 or flags & 3 != 3) continue;
        var a: Address = undefined;
        std.mem.writeInt(u32, &a, by, .little);
        return a;
    }
    return null;
}

fn hex(text: ?[]const u8) ?u32 {
    const t = text orelse return null;
    return if (t.len == 8) std.fmt.parseInt(u32, t, 16) catch null else null;
}

/// The first name server in a text as resolv.conf(5) has it.
pub fn nameServer(text: []const u8) ?[]const u8 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var it = std.mem.tokenizeAny(u8, l, " \t\r");
        if (std.mem.eql(u8, it.next() orelse continue, "nameserver")) return it.next() orelse continue;
    }
    return null;
}

/// How many bits of the mask are the network's; null if they are not the first ones.
pub fn prefix(mask: Address) ?u6 {
    const m = std.mem.readInt(u32, &mask, .big);
    const n = @clz(~m);
    return if (@popCount(m) == n) n else null;
}

pub const Size = struct { width: u32, height: u32 };

/// The display's, from /proc/screen. Null when the desktop is not on the console's display: that one's size
/// says nothing of it.
pub fn screen(text: []const u8) ?Size {
    var it = std.mem.tokenizeAny(u8, text, " \n");
    for ([_][]const u8{ "gpu0", "firmware", "console" }) |want| if (!std.mem.eql(u8, it.next() orelse return null, want)) return null;
    var size = std.mem.splitScalar(u8, it.next() orelse return null, 'x');
    const w = std.fmt.parseInt(u32, size.first(), 10) catch return null;
    const h = std.fmt.parseInt(u32, size.rest(), 10) catch return null;
    return if (w == 0 or h == 0) null else .{ .width = w, .height = h };
}
