//! Version order for names, as `ls -v` and `sort -V` use: gnulib's filevercmp.

const std = @import("std");
const Order = std.math.Order;

/// Compare two names: "" < "." < ".." < other dot names < the rest; digits compare
/// as numbers; file suffixes only count when the rest is equal.
pub fn order(a: []const u8, b: []const u8) Order {
    if (a.len == 0 or b.len == 0) return std.math.order(@intFromBool(a.len > 0), @intFromBool(b.len > 0));
    if (a[0] == '.' or b[0] == '.') {
        if (a[0] != '.') return .gt;
        if (b[0] != '.') return .lt;
        const ra = dotRank(a);
        const rb = dotRank(b);
        if (ra != rb) return std.math.order(ra, rb);
        if (ra < 2) return .eq;
    }
    const pa = prefixLen(a);
    const pb = prefixLen(b);
    const r = compare(a[0..pa], b[0..pb]);
    if (r != .eq or (pa == a.len and pb == b.len)) return r;
    return compare(a, b);
}

fn dotRank(s: []const u8) u2 {
    if (s.len == 1) return 0;
    return if (std.mem.eql(u8, s, "..")) 1 else 2;
}

/// Length without a trailing (\.[A-Za-z~][A-Za-z0-9~]*)*
fn prefixLen(s: []const u8) usize {
    var end: usize = 0;
    var i: usize = 0;
    while (true) {
        if (i == s.len) return end;
        i += 1;
        end = i;
        while (i + 1 < s.len and s[i] == '.' and (std.ascii.isAlphabetic(s[i + 1]) or s[i + 1] == '~')) {
            i += 2;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '~')) i += 1;
        }
    }
}

/// The weight of the character at `i`; "~" sorts before the end of the string.
fn weight(s: []const u8, i: usize) i32 {
    if (i >= s.len) return -1;
    const c = s[i];
    if (std.ascii.isDigit(c)) return 0;
    if (std.ascii.isAlphabetic(c)) return c;
    return if (c == '~') -2 else @as(i32, c) + 256;
}

fn digit(s: []const u8, i: usize) bool {
    return i < s.len and std.ascii.isDigit(s[i]);
}

fn compare(a: []const u8, b: []const u8) Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        while ((i < a.len and !digit(a, i)) or (j < b.len and !digit(b, j))) {
            const x = weight(a, i);
            const y = weight(b, j);
            if (x != y) return std.math.order(x, y);
            i += 1;
            j += 1;
        }
        while (i < a.len and a[i] == '0') i += 1;
        while (j < b.len and b[j] == '0') j += 1;
        var first: Order = .eq;
        while (digit(a, i) and digit(b, j)) {
            if (first == .eq) first = std.math.order(a[i], b[j]);
            i += 1;
            j += 1;
        }
        if (digit(a, i)) return .gt;
        if (digit(b, j)) return .lt;
        if (first != .eq) return first;
    }
    return .eq;
}

test "version order" {
    // An ordered list from gnulib's test-filevercmp.
    const list = [_][]const u8{
        "",         ".",         "..",       ".0",       ".9",       ".A",       ".Z",
        ".a~",      ".a",        ".b~",      ".b",       ".z",       ".zz~",     ".zz",
        ".zz.~1~",  ".zz.0",     "0",        "9",        "A",        "Z",        "a~",
        "a",        "a.b~",      "a.b",      "a.bc~",    "a.bc",     "b~",       "b",
        "gcc-c++-10.fc9.tar.gz", "gcc-c++-10.8.12-0.7rc2.fc9.tar.bz2",
        "glibc-2-0.1.beta1.fc10.rpm",        "glibc-common-5-0.2.beta2.fc9.ebuild",
        "glibc-common-5-0.2b.deb",           "glibc-common-11b.ebuild",
        "glibc-common-11-0.6rc2.ebuild",     "libstdc++-0.5.8.11-0.7rc2.fc10.tar.gz",
        "libstdc++-4a.fc8.tar.gz",           "libstdc++-4.10.4.20040204svn.rpm",
        "libstdc++-devel-3.fc8.ebuild",      "libstdc++-devel-3a.fc9.tar.gz",
        "libstdc++-devel-8.fc8.deb",         "libstdc++-devel-8.6.2-0.4b.fc8",
        "nss_ldap-1-0.2b.fc9.tar.bz2",       "nss_ldap-1-0.6rc2.fc8.tar.gz",
        "nss_ldap-1.0-0.1a.tar.gz",          "nss_ldap-10beta1.fc8.tar.gz",
        "nss_ldap-10.11.8.6.20040204cvs.fc10.ebuild", "z", "zz~", "zz", "zz.~1~", "zz.0",
        "#.b#",
    };
    for (list, 0..) |x, i| for (list, 0..) |y, j| {
        errdefer std.debug.print("{s} {s}\n", .{ x, y });
        try std.testing.expectEqual(std.math.order(i, j), order(x, y));
    };
}
