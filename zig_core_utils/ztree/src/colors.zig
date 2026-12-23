//! Colours for names, from $TREE_COLORS or $LS_COLORS, as dircolors writes them.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const S = sys.S;
const Colors = @This();

/// What stands around a code: "\e[", "m", and what ends a coloured name.
left: []const u8 = "\x1b[",
right: []const u8 = "m",
end: []const u8 = "\x1b[0m",
codes: [std.enums.values(Kind).len]?[]const u8 = undefined,
/// "*suffix" entries; the last that fits counts.
suffixes: std.ArrayListUnmanaged([2][]const u8) = .empty,
/// ln=target: a link looks like what it leads to.
as_target: bool = false,

const Kind = enum { fi, di, ln, pi, so, bd, cd, @"or", mi, ex, su, sg, tw, ow, st };

const programs = "bat BAT btm cmd com COM dll exe EXE";
const archives = "arj bz2 deb gz lzh rpm tar taz tb2 tbz tbz2 tgz tz tz2 z Z zip ZIP zoo";
const media = "asf ASF avi AVI bmp BMP flac FLAC gif GIF jpg JPG jpeg JPEG m2a M2a m2v M2V mov MOV mp3 MP3 mpeg MPEG mpg MPG ogg OGG ppm PPM rm RM tga TGA tif TIF wav WAV wmv WMV xbm XBM xpm XPM";

/// Null stands for tree's own colours.
pub fn parse(text: ?[]const u8) Colors {
    var c: Colors = .{};
    c.codes = @splat(null);
    const t = text orelse {
        c.codes[@intFromEnum(Kind.fi)] = "00";
        c.codes[@intFromEnum(Kind.di)] = "01;34";
        c.codes[@intFromEnum(Kind.ln)] = "01;36";
        c.codes[@intFromEnum(Kind.pi)] = "40;33";
        c.codes[@intFromEnum(Kind.so)] = "01;35";
        c.codes[@intFromEnum(Kind.bd)] = "40;33;01";
        c.codes[@intFromEnum(Kind.cd)] = "40;33;01";
        c.codes[@intFromEnum(Kind.@"or")] = "40;31;01";
        c.codes[@intFromEnum(Kind.ex)] = "01;32";
        for ([_][2][]const u8{ .{ programs, "01;32" }, .{ archives, "01;31" }, .{ media, "01;35" } }) |g| {
            var it = std.mem.splitScalar(u8, g[0], ' ');
            while (it.next()) |x| c.suffix(std.mem.concat(core.arena, u8, &.{ ".", x }) catch core.oom(), g[1]);
        }
        return c;
    };
    var rs: ?[]const u8 = null;
    var ec: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, t, ':');
    while (it.next()) |x| {
        const eq = std.mem.indexOfScalar(u8, x, '=') orelse continue;
        const k = x[0..eq];
        const v = x[eq + 1 ..];
        // An escape sequence is all a code may add to.
        if (!harmless(v)) continue;
        if (k.len > 0 and k[0] == '*') {
            c.suffix(k[1..], v);
        } else if (std.mem.eql(u8, k, "lc")) {
            c.left = v;
        } else if (std.mem.eql(u8, k, "rc")) {
            c.right = v;
        } else if (std.mem.eql(u8, k, "ec")) {
            ec = v;
        } else if (std.mem.eql(u8, k, "rs")) {
            rs = v;
        } else if (std.mem.eql(u8, k, "ln") and std.mem.eql(u8, v, "target")) {
            c.as_target = true;
        } else if (std.meta.stringToEnum(Kind, k)) |n| c.codes[@intFromEnum(n)] = if (v.len > 0) v else null;
    }
    c.end = ec orelse std.mem.concat(core.arena, u8, &.{ c.left, rs orelse "0", c.right }) catch core.oom();
    return c;
}

fn harmless(v: []const u8) bool {
    for (v) |b| if (b < 0x20 or b == 0x7f) return false;
    return true;
}

fn suffix(c: *Colors, s: []const u8, code: []const u8) void {
    c.suffixes.append(core.arena, .{ s, code }) catch core.oom();
}

fn get(c: *const Colors, k: Kind) ?[]const u8 {
    return c.codes[@intFromEnum(k)];
}

/// The code for a file, `st` being its own data and `aim` what it leads to when it is
/// a link; `is_link` says that a link may be one.
pub fn of(c: *const Colors, name: []const u8, st: sys.Stat, aim: ?sys.Stat, is_link: bool) ?[]const u8 {
    if (st.isLink() and is_link) {
        if (aim == null) if (c.get(.@"or")) |x| return x;
        if (!c.as_target) return c.get(.ln);
        return if (aim) |a| c.of(name, a, null, false) else null;
    }
    return switch (st.kind()) {
        S.IFIFO => c.get(.pi),
        S.IFSOCK => c.get(.so),
        S.IFCHR => c.get(.cd),
        S.IFBLK => c.get(.bd),
        S.IFDIR => d: {
            const sticky = st.mode & S.ISVTX != 0;
            const open = st.mode & 0o002 != 0;
            if (sticky and open) if (c.get(.tw)) |x| break :d x;
            if (!sticky and open) if (c.get(.ow)) |x| break :d x;
            if (sticky and !open) if (c.get(.st)) |x| break :d x;
            break :d c.get(.di);
        },
        else => f: {
            if (st.mode & S.ISUID != 0) if (c.get(.su)) |x| break :f x;
            if (st.mode & S.ISGID != 0) if (c.get(.sg)) |x| break :f x;
            if (st.mode & 0o111 != 0) if (c.get(.ex)) |x| break :f x;
            break :f c.byName(name);
        },
    };
}

/// The code for the name of something that is not there.
pub fn missing(c: *const Colors, name: []const u8) ?[]const u8 {
    return c.get(.mi) orelse c.byName(name);
}

fn byName(c: *const Colors, name: []const u8) ?[]const u8 {
    var i = c.suffixes.items.len;
    while (i > 0) {
        i -= 1;
        const s = c.suffixes.items[i];
        if (std.mem.endsWith(u8, name, s[0])) return s[1];
    }
    return c.get(.fi);
}
