//! File modes: reading chmod's octal and symbolic forms, and "rwxr-xr-x" text.

const std = @import("std");
const S = @import("sys.zig").S;

/// One "[ugoa]*[-+=][perms]" step.
const Step = struct {
    /// Bits named by u, g, o, a; 0 when none was given, so the umask applies.
    who: u32,
    op: u8,
    bits: u32 = 0,
    /// 'u', 'g' or 'o' when permissions are copied from that class.
    copy: u8 = 0,
    cond_x: bool = false,
};

pub const Mode = struct {
    steps: [32]Step = undefined,
    n: usize = 0,
    octal: ?u32 = null,
    /// Set-id bits an octal mode names explicitly, so directories lose them too.
    explicit: bool = false,

    /// Null when the text is not a valid mode.
    pub fn parse(s: []const u8) ?Mode {
        var m: Mode = .{};
        if (s.len == 0) return null;
        if (std.ascii.isDigit(s[0])) {
            var v: u32 = 0;
            for (s) |c| {
                if (c < '0' or c > '7') return null;
                v = v * 8 + (c - '0');
                if (v > 0o7777) return null;
            }
            m.octal = v;
            m.explicit = s.len > 4;
            return m;
        }
        var i: usize = 0;
        while (true) {
            var who: u32 = 0;
            while (i < s.len) : (i += 1) switch (s[i]) {
                'u' => who |= 0o4700,
                'g' => who |= 0o2070,
                'o' => who |= 0o1007,
                'a' => who |= 0o7777,
                else => break,
            };
            var any = false;
            while (i < s.len and (s[i] == '+' or s[i] == '-' or s[i] == '=')) {
                any = true;
                if (m.n == m.steps.len) return null;
                var st: Step = .{ .who = who, .op = s[i] };
                i += 1;
                if (i < s.len and s[i] >= '0' and s[i] <= '7') {
                    // GNU's "=755" and "+111": octal digits after an operator.
                    if (who != 0) return null;
                    var v: u32 = 0;
                    while (i < s.len and s[i] >= '0' and s[i] <= '7') : (i += 1) {
                        v = v * 8 + (s[i] - '0');
                        if (v > 0o7777) return null;
                    }
                    if (i < s.len and s[i] != ',') return null;
                    st.who = 0o7777;
                    st.bits = v;
                    m.explicit = true;
                } else if (i < s.len and (s[i] == 'u' or s[i] == 'g' or s[i] == 'o')) {
                    st.copy = s[i];
                    i += 1;
                } else while (i < s.len) : (i += 1) switch (s[i]) {
                    'r' => st.bits |= 0o444,
                    'w' => st.bits |= 0o222,
                    'x' => st.bits |= 0o111,
                    'X' => st.cond_x = true,
                    's' => st.bits |= 0o6000,
                    't' => st.bits |= 0o1000,
                    else => break,
                };
                m.steps[m.n] = st;
                m.n += 1;
            }
            if (!any) return null;
            if (i == s.len) return m;
            if (s[i] != ',') return null;
            i += 1;
        }
    }

    /// The new permission bits for a file whose mode is `old`.
    pub fn apply(m: *const Mode, old: u32, is_dir: bool, umask: u32) u32 {
        const cur = old & 0o7777;
        if (m.octal) |v| {
            // A directory keeps set-id bits that the mode neither names nor clears.
            return if (is_dir and !m.explicit) v | (cur & 0o6000) else v;
        }
        var r = cur;
        for (m.steps[0..m.n]) |st| {
            var bits = st.bits;
            if (st.copy != 0) {
                const sh: u5 = switch (st.copy) {
                    'u' => 6,
                    'g' => 3,
                    else => 0,
                };
                bits = ((r >> sh) & 7) * 0o111;
            }
            if (st.cond_x and (is_dir or r & 0o111 != 0)) bits |= 0o111;
            var mask: u32 = if (st.who == 0) 0o7777 & ~umask else st.who;
            bits &= mask;
            switch (st.op) {
                '+' => r |= bits,
                '-' => r &= ~bits,
                else => {
                    if (st.who == 0) mask = 0o7777;
                    // Only a mode that names them clears a directory's set-id bits.
                    if (is_dir and !m.explicit) mask &= ~(0o6000 & ~st.bits);
                    r = (r & ~mask) | bits;
                },
            }
        }
        return r;
    }
};

/// The type letter `ls -l` shows.
pub fn letter(mode: u32) u8 {
    return switch (mode & S.IFMT) {
        S.IFREG => '-',
        S.IFDIR => 'd',
        S.IFLNK => 'l',
        S.IFCHR => 'c',
        S.IFBLK => 'b',
        S.IFIFO => 'p',
        S.IFSOCK => 's',
        else => '?',
    };
}

/// "rwxr-sr-t" for the low twelve bits.
pub fn text(m: u32) [9]u8 {
    var r: [9]u8 = "rwxrwxrwx".*;
    for (0..9) |i| if (m >> @intCast(8 - i) & 1 == 0) {
        r[i] = '-';
    };
    if (m & S.ISUID != 0) r[2] = if (r[2] == 'x') 's' else 'S';
    if (m & S.ISGID != 0) r[5] = if (r[5] == 'x') 's' else 'S';
    if (m & S.ISVTX != 0) r[8] = if (r[8] == 'x') 't' else 'T';
    return r;
}

test "modes follow POSIX chmod and GNU extensions" {
    const Case = struct { []const u8, u32, bool, u32, u32 };
    // mode, old bits, directory, umask, wanted; wanted values are GNU chmod 9.7's.
    for ([_]Case{
        .{ "755", 0o644, false, 0o22, 0o755 },
        .{ "+x", 0o644, false, 0o22, 0o755 },
        .{ "+x", 0o644, false, 0o77, 0o744 },
        .{ "a-r", 0o644, false, 0o22, 0o200 },
        .{ "u=g", 0o644, false, 0o22, 0o444 },
        .{ "g=u,o-r", 0o644, false, 0o22, 0o660 },
        .{ "u+s", 0o644, false, 0o22, 0o4644 },
        .{ "+t", 0o755, true, 0o22, 0o1755 },
        .{ "755", 0o2755, true, 0o22, 0o2755 },
        .{ "00755", 0o2755, true, 0o22, 0o755 },
        .{ "=755", 0o2755, true, 0o22, 0o755 },
        .{ "a+X", 0o644, false, 0o22, 0o644 },
        .{ "a+X", 0o744, false, 0o22, 0o755 },
        .{ "=rwx", 0o644, false, 0o22, 0o755 },
        .{ "u+x-w", 0o644, false, 0o22, 0o544 },
        .{ "=", 0o644, false, 0o22, 0 },
        .{ "go-rwx", 0o755, true, 0o22, 0o700 },
    }) |c| {
        const m = Mode.parse(c[0]).?;
        try std.testing.expectEqual(c[4], m.apply(c[1], c[2], c[3]));
    }
    for ([_][]const u8{ "", "999", "77777", "bogus", "u+q", "u+x,", "u", "888" }) |s|
        try std.testing.expect(Mode.parse(s) == null);
    try std.testing.expectEqualStrings("rwsr-xr-T", &text(0o5754));
}
