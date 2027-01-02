//! The account files passwd, shadow, group and gshadow as text that can be changed line by
//! line, and the rules for names, numbers and dates. Needs no operating system.
//!
//! Lines that are not touched stay as they are, byte for byte: comments, "+" lines of NIS,
//! and lines that make no sense. Nothing that would end a field or a line gets into one.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    OutOfMemory,
    /// Two lines for one name: which one counts would depend on the program.
    Duplicate,
    /// A line for this name exists and does not have the fields it must have.
    Malformed,
    /// Text with ":", a line break or another control character.
    BadText,
};

/// Fields by their place, from passwd(5), shadow(5), group(5) and gshadow(5).
pub const passwd = struct {
    pub const password = 1;
    pub const uid = 2;
    pub const gid = 3;
    pub const comment = 4;
    pub const home = 5;
    pub const shell = 6;
    pub const count = 7;
};
pub const shadow = struct {
    pub const password = 1;
    pub const changed = 2;
    pub const min = 3;
    pub const max = 4;
    pub const warn = 5;
    pub const inactive = 6;
    pub const expires = 7;
    pub const count = 9;
};
pub const group = struct {
    pub const password = 1;
    pub const gid = 2;
    pub const members = 3;
    pub const count = 4;
};
pub const gshadow = struct {
    pub const password = 1;
    pub const admins = 2;
    pub const members = 3;
    pub const count = 4;
};

/// The largest id that can be given: the one after it means "leave as it is" to chown(2).
pub const max_id: u32 = 0xfffffffe;

/// Field `n` of a line, "" if it has fewer.
pub fn field(line: []const u8, n: usize) []const u8 {
    var it = std.mem.splitScalar(u8, line, ':');
    for (0..n) |_| _ = it.next() orelse return "";
    return it.next() orelse "";
}

/// Decimal digits only.
pub fn number(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 10) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (v > max_id) null else v;
}

/// Whether a line is an entry rather than a comment, a "+" or "-" line of NIS, or empty.
pub fn isEntry(line: []const u8) bool {
    return line.len > 0 and line[0] != '#' and line[0] != '+' and line[0] != '-' and line[0] != ':' and
        std.mem.indexOfScalar(u8, line, ':') != null;
}

pub const Table = struct {
    a: Allocator,
    lines: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Fields an entry must have.
    count: usize,
    changed: bool = false,

    pub fn parse(a: Allocator, all: []const u8, count: usize) Error!Table {
        var t: Table = .{ .a = a, .count = count };
        var rest = all;
        while (rest.len > 0) {
            const line = std.mem.sliceTo(rest, '\n');
            try t.lines.append(a, line);
            rest = rest[@min(line.len + 1, rest.len)..];
        }
        return t;
    }

    /// The whole file. A last line without an end gets one, or it would run into the next.
    pub fn text(t: *const Table) Error![]const u8 {
        var r: std.ArrayListUnmanaged(u8) = .empty;
        for (t.lines.items) |l| {
            try r.appendSlice(t.a, l);
            try r.append(t.a, '\n');
        }
        return r.items;
    }

    /// The place of a name's line.
    pub fn find(t: *const Table, name: []const u8) Error!?usize {
        var r: ?usize = null;
        for (t.lines.items, 0..) |l, i| {
            if (!isEntry(l) or !std.mem.eql(u8, field(l, 0), name)) continue;
            if (r != null) return error.Duplicate;
            r = i;
        }
        const i = r orelse return null;
        const have = std.mem.count(u8, t.lines.items[i], ":") + 1;
        if (have != t.count) return error.Malformed;
        return i;
    }

    pub fn get(t: *const Table, i: usize, n: usize) []const u8 {
        return field(t.lines.items[i], n);
    }

    pub fn set(t: *Table, i: usize, n: usize, value: []const u8) Error!void {
        if (!isText(value)) return error.BadText;
        if (std.mem.eql(u8, t.get(i, n), value)) return;
        var r: std.ArrayListUnmanaged(u8) = .empty;
        var it = std.mem.splitScalar(u8, t.lines.items[i], ':');
        var k: usize = 0;
        while (it.next()) |f| : (k += 1) {
            if (k > 0) try r.append(t.a, ':');
            try r.appendSlice(t.a, if (k == n) value else f);
        }
        t.lines.items[i] = r.items;
        t.changed = true;
    }

    pub fn add(t: *Table, fields: []const []const u8) Error!void {
        std.debug.assert(fields.len == t.count);
        for (fields) |f| if (!isText(f)) return error.BadText;
        try t.lines.append(t.a, try std.mem.join(t.a, ":", fields));
        t.changed = true;
    }

    pub fn remove(t: *Table, i: usize) void {
        _ = t.lines.orderedRemove(i);
        t.changed = true;
    }

    /// Whether some entry has `id` in field `n`.
    pub fn hasId(t: *const Table, n: usize, id: u32) bool {
        return t.byId(n, id) != null;
    }

    pub fn byId(t: *const Table, n: usize, id: u32) ?usize {
        for (t.lines.items, 0..) |l, i| if (isEntry(l)) if (number(field(l, n))) |x| if (x == id) return i;
        return null;
    }

    // Lists of members, with commas between.

    pub fn hasMember(t: *const Table, i: usize, n: usize, name: []const u8) bool {
        var it = std.mem.splitScalar(u8, t.get(i, n), ',');
        while (it.next()) |m| if (std.mem.eql(u8, m, name)) return true;
        return false;
    }

    pub fn addMember(t: *Table, i: usize, n: usize, name: []const u8) Error!void {
        if (t.hasMember(i, n, name)) return;
        const old = t.get(i, n);
        try t.set(i, n, if (old.len == 0) name else try std.mem.concat(t.a, u8, &.{ old, ",", name }));
    }

    /// Put `new` in the place of a member, or take it out if null.
    pub fn changeMember(t: *Table, i: usize, n: usize, name: []const u8, new: ?[]const u8) Error!void {
        if (!t.hasMember(i, n, name)) return;
        var r: std.ArrayListUnmanaged(u8) = .empty;
        var it = std.mem.splitScalar(u8, t.get(i, n), ',');
        while (it.next()) |m| {
            const x = if (std.mem.eql(u8, m, name)) new orelse continue else m;
            if (r.items.len > 0) try r.append(t.a, ',');
            try r.appendSlice(t.a, x);
        }
        try t.set(i, n, r.items);
    }

    /// The same in every entry.
    pub fn changeMemberAll(t: *Table, n: usize, name: []const u8, new: ?[]const u8) Error!void {
        for (0..t.lines.items.len) |i| {
            if (isEntry(t.lines.items[i]) and std.mem.count(u8, t.lines.items[i], ":") + 1 == t.count) try t.changeMember(i, n, name, new);
        }
    }

    /// A number that no entry has, as shadow-utils chooses: one above the highest in use, for
    /// system accounts one below the lowest, else the first that is free. Files with gaps
    /// thus do not give a new user the number, and the files, of a former one.
    pub fn freeId(t: *const Table, n: usize, low: u32, high: u32, down: bool) ?u32 {
        if (low > high) return null;
        var edge: ?u32 = null;
        for (t.lines.items) |l| {
            if (!isEntry(l)) continue;
            const id = number(field(l, n)) orelse continue;
            if (id < low or id > high) continue;
            edge = if (edge) |e| (if (down) @min(e, id) else @max(e, id)) else id;
        }
        const e = edge orelse return if (down) high else low;
        if (down) {
            if (e > low) return e - 1;
        } else if (e < high) return e + 1;
        // Both ends are in use, so look through all; at most one step for each entry.
        var x = if (down) high else low;
        for (0..t.lines.items.len + 1) |_| {
            if (!t.hasId(n, x)) return x;
            if (x == if (down) low else high) return null;
            x = if (down) x - 1 else x + 1;
        }
        return null;
    }
};

// ── What may be put in ──────────────────────────────────────────────────────

/// Text for a field: no ":" and no control characters.
pub fn isText(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c == 0x7f or c == ':') return false;
    return true;
}

/// Names as shadow-utils takes them: letters, digits, "_", "." and "-", but "-" not first,
/// a "$" at the end for Samba, not digits alone, at most 32 bytes.
pub fn isName(s: []const u8) bool {
    if (s.len == 0 or s.len > 32 or s[0] == '-') return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    var other = false;
    for (s, 0..) |c, i| {
        if (std.ascii.isDigit(c)) continue;
        other = true;
        if (std.ascii.isAlphabetic(c) or c == '_' or c == '.' or c == '-') continue;
        if (c == '$' and i > 0 and i == s.len - 1) continue;
        return false;
    }
    return other;
}

/// A name for a new user or group: a letter a-z or "_" first, then those, digits and "-", at most 32 (POSIX's portable
/// names, in small letters). Others that `isName` has may be there already, and stay.
pub fn isNewName(s: []const u8) bool {
    if (s.len == 0 or s.len > 32) return false;
    for (s, 0..) |c, i| switch (c) {
        'a'...'z', '_' => {},
        '0'...'9', '-' => if (i == 0) return false,
        else => return false,
    };
    return true;
}

/// The first line of a file of rules, as zsudo reads it, that names the user: as who may, as whom, as a group of that name,
/// or among a command's arguments. A line that is no rule counts by the same places. From 1 on.
pub fn ruleFor(text: []const u8, name: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 1;
    while (lines.next()) |l| : (n += 1) {
        var it = std.mem.tokenizeAny(u8, l, " \t\r");
        const first = it.next() orelse continue;
        if (first[0] == '#') continue;
        // allow WHO as WHOM [with input] run PROGRAM ARGUMENT...
        var i: usize = 1;
        var arguments = false;
        while (it.next()) |w| : (i += 1) {
            if (!arguments and i > 3) {
                if (std.mem.eql(u8, w, "run")) {
                    arguments = true;
                    _ = it.next();
                }
                continue;
            }
            if (i == 2) continue;
            const who = if (i == 1 and w[0] == ':') w[1..] else w;
            if (std.mem.eql(u8, who, name)) return n;
        }
    }
    return null;
}

/// An absolute path without what has a meaning in the files, and without "..".
pub fn isPath(s: []const u8) bool {
    if (s.len == 0 or s[0] != '/' or s.len > 4095 or !isText(s)) return false;
    var it = std.mem.tokenizeScalar(u8, s, '/');
    while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return false;
    return true;
}

/// "YYYY-MM-DD" or a number of days as days since 1970, as text for shadow; "" and "-1"
/// are never. Null if it is neither.
pub fn expiry(a: Allocator, s: []const u8) Allocator.Error!?[]const u8 {
    if (s.len == 0 or std.mem.eql(u8, s, "-1")) return "";
    if (number(s)) |n| return try std.fmt.allocPrint(a, "{d}", .{n});
    if (s.len != 10 or s[4] != '-' or s[7] != '-') return null;
    const y = number(s[0..4]) orelse return null;
    const m = number(s[5..7]) orelse return null;
    const d = number(s[8..10]) orelse return null;
    if (y < 1970 or m < 1 or m > 12 or d < 1) return null;
    const leap = y % 4 == 0 and (y % 100 != 0 or y % 400 == 0);
    const lengths = [12]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (d > lengths[m - 1]) return null;
    var days: u32 = d - 1;
    for (lengths[0 .. m - 1]) |x| days += x;
    const p = y - 1;
    days += (y - 1970) * 365 + (p / 4 - p / 100 + p / 400) - (1969 / 4 - 1969 / 100 + 1969 / 400);
    return try std.fmt.allocPrint(a, "{d}", .{days});
}

/// The value of a word in login.defs or default/useradd: "NAME value" or "NAME=value".
pub fn setting(all: []const u8, name: []const u8) ?[]const u8 {
    var r: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, all, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, l, name) or l.len == name.len) continue;
        const c = l[name.len];
        if (c != ' ' and c != '\t' and c != '=') continue;
        r = std.mem.trim(u8, l[name.len + 1 ..], " \t\"");
    }
    return r;
}

/// A number in such a file: decimal, 0x for hexadecimal, or octal after a 0.
pub fn settingNumber(all: []const u8, name: []const u8) ?u32 {
    const s = setting(all, name) orelse return null;
    if (s.len > 1 and s[0] == '0') {
        if (s[1] == 'x' or s[1] == 'X') return std.fmt.parseInt(u32, s[2..], 16) catch null;
        return std.fmt.parseInt(u32, s, 8) catch null;
    }
    return number(s);
}

// ── Changing several files as one ───────────────────────────────────────────

/// What is written down before the first of the prepared files takes its place, so that
/// after a crash the rest can follow. A line is "name old new", with the SHA-256 of what is
/// replaced and of what replaces it. The last line is "end".
pub const Journal = struct {
    pub const Hash = [32]u8;
    pub const Step = struct { name: []const u8, old: Hash, new: Hash };
    pub const max_len = 4096;

    pub fn write(a: Allocator, steps: []const Step) Allocator.Error![]const u8 {
        var r: std.ArrayListUnmanaged(u8) = .empty;
        for (steps) |s| try r.appendSlice(a, try std.fmt.allocPrint(a, "{s} {x} {x}\n", .{ s.name, &s.old, &s.new }));
        try r.appendSlice(a, "end\n");
        return r.items;
    }

    /// Null if it is not whole, which means that no file was replaced yet. Only names in
    /// `allowed` are taken.
    pub fn read(a: Allocator, s: []const u8, allowed: []const []const u8) Allocator.Error!?[]const Step {
        if (s.len > max_len or !std.mem.endsWith(u8, s, "\nend\n")) return null;
        var r: std.ArrayListUnmanaged(Step) = .empty;
        var it = std.mem.splitScalar(u8, s[0 .. s.len - 5], '\n');
        while (it.next()) |l| {
            var w = std.mem.splitScalar(u8, l, ' ');
            var x: Step = .{ .name = w.next().?, .old = undefined, .new = undefined };
            const known = for (allowed) |n| {
                if (std.mem.eql(u8, n, x.name)) break true;
            } else false;
            if (!known) return null;
            inline for (.{ &x.old, &x.new }) |h| {
                const hex = w.next() orelse return null;
                if (hex.len != 64) return null;
                _ = std.fmt.hexToBytes(h, hex) catch return null;
            }
            if (w.next() != null) return null;
            try r.append(a, x);
        }
        return r.items;
    }
};

test {
    _ = @import("accounts_test.zig");
}
