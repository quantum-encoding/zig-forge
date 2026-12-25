//! What Tab completes: commands, variables, home directories and pathnames.
const std = @import("std");
const ast = @import("ast.zig");
const builtins = @import("builtins.zig");
const shell = @import("shell.zig");
const edit = @import("edit.zig");
const Shell = shell.Shell;
const Allocator = std.mem.Allocator;

const max_found = 5000;

/// The word before the cursor.
const Word = struct {
    from: usize,
    /// Its text without quotes.
    text: []const u8,
    quote: u8,
    /// It stands where a command does.
    command: bool,
    /// Where in the line an unquoted variable name under way begins, if one does.
    variable: ?usize,
};

fn wordAt(a: Allocator, line: []const u8) !Word {
    var w: Word = .{ .from = 0, .text = "", .quote = 0, .command = true, .variable = null };
    var text: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var within = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (w.quote == '\'') {
            if (c == '\'') w.quote = 0 else try text.append(a, c);
            continue;
        }
        if (c == '$' and i + 1 < line.len) {
            const brace = line[i + 1] == '{';
            const n = i + 1 + @intFromBool(brace);
            w.variable = if (n < line.len and ast.nameStart(line[n])) n else null;
        } else if (w.variable) |v| if (i >= v and !ast.nameChar(c)) {
            w.variable = null;
        };
        if (c == '\\' and i + 1 < line.len) {
            i += 1;
            if (!within) w.from = i - 1;
            within = true;
            try text.append(a, line[i]);
            continue;
        }
        if (w.quote == '"') {
            if (c == '"') w.quote = 0 else try text.append(a, c);
            continue;
        }
        switch (c) {
            ' ', '\t', '\n', ';', '|', '&', '(', ')', '<', '>', '`' => {
                if (within) {
                    const s = text.items;
                    const eq = std.mem.indexOfScalar(u8, s, '=') orelse 0;
                    const keyword = for ([_][]const u8{ "if", "then", "else", "elif", "do", "while", "until", "!", "{" }) |k| {
                        if (std.mem.eql(u8, s, k)) break true;
                    } else false;
                    // What follows an assignment or a keyword is still a command.
                    if (w.command and !keyword and !ast.isName(s[0..eq])) w.command = false;
                }
                within = false;
                text.clearRetainingCapacity();
                w.from = i + 1;
                switch (c) {
                    ' ', '\t' => {},
                    '<', '>' => w.command = false,
                    else => w.command = true,
                }
            },
            '\'', '"' => {
                if (!within) w.from = i;
                within = true;
                w.quote = c;
            },
            else => {
                if (!within) w.from = i;
                within = true;
                try text.append(a, c);
            },
        }
    }
    w.text = text.items;
    return w;
}

/// A name as it must be written in the line.
fn written(a: Allocator, s: []const u8, quote: u8, more: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (quote != 0) {
        try out.append(a, quote);
        for (s) |c| {
            if (quote == '"' and (c == '"' or c == '$' or c == '`' or c == '\\')) try out.append(a, '\\');
            if (quote == '\'' and c == '\'') try out.appendSlice(a, "'\\'");
            try out.append(a, c);
        }
        if (!more) try out.append(a, quote);
    } else for (s, 0..) |c, i| {
        const plain = std.ascii.isAlphanumeric(c) or c >= 0x80 or std.mem.indexOfScalar(u8, "_-./,:+@%^=", c) != null or (c == '~' and i == 0);
        if (c == '\n') {
            try out.appendSlice(a, "'\n'");
            continue;
        }
        if (!plain) try out.append(a, '\\');
        try out.append(a, c);
    }
    if (!more) try out.append(a, ' ');
    return out.items;
}

const Names = struct {
    a: Allocator,
    prefix: []const u8,
    list: std.ArrayList([]const u8) = .empty,

    fn add(n: *Names, s: []const u8) !void {
        if (!std.mem.startsWith(u8, s, n.prefix) or n.list.items.len >= max_found) return;
        try n.list.append(n.a, try n.a.dupe(u8, s));
    }
    fn each(ctx: *anyopaque, name: []const u8) bool {
        const n: *Names = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return true;
        // Hidden files are shown to who asks for them.
        if (name.len > 0 and name[0] == '.' and n.prefix.len == 0) return true;
        n.add(name) catch return false;
        return n.list.items.len < max_found;
    }
    fn unique(n: *Names) []const []const u8 {
        const l = n.list.items;
        std.mem.sort([]const u8, l, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        var k: usize = 0;
        for (l) |s| {
            if (k > 0 and std.mem.eql(u8, l[k - 1], s)) continue;
            l[k] = s;
            k += 1;
        }
        return l[0..k];
    }
};

pub fn find(sh: *Shell, a: Allocator, whole: []const u8, at: usize) !edit.Completions {
    const line = whole[0..at];
    const w = try wordAt(a, line);
    if (w.variable) |v| {
        var n: Names = .{ .a = a, .prefix = line[v..] };
        var it = sh.vars.keyIterator();
        while (it.next()) |k| try n.add(k.*);
        return .{ .from = v, .list = n.unique() };
    }
    if (w.command and std.mem.indexOfScalar(u8, w.text, '/') == null and w.text.len > 0 and w.text[0] != '~') {
        var n: Names = .{ .a = a, .prefix = w.text };
        for (builtins.table) |b| try n.add(b.name);
        for ([_][]const u8{ "if", "then", "else", "elif", "fi", "do", "done", "case", "esac", "while", "until", "for" }) |k| try n.add(k);
        var fs = sh.funcs.keyIterator();
        while (fs.next()) |k| try n.add(k.*);
        var as = sh.aliases.keyIterator();
        while (as.next()) |k| try n.add(k.*);
        var dirs = std.mem.splitScalar(u8, sh.get("PATH") orelse "", ':');
        while (dirs.next()) |d| {
            const dir = try a.dupeSentinel(u8, if (d.len == 0) "." else d, 0);
            var here: Names = .{ .a = a, .prefix = w.text };
            sh.sys.listDir(dir, &here, Names.each) catch continue;
            for (here.list.items) |s| {
                const p = try std.mem.concatWithSentinel(a, u8, &.{ dir, "/", s }, 0);
                if (sh.sys.access(p, 1)) try n.add(s);
            }
        }
        const names = n.unique();
        const out = try a.alloc([]const u8, names.len);
        for (names, out) |s, *o| o.* = try written(a, s, w.quote, false);
        return .{ .from = w.from, .list = out };
    }
    // ~/x and $-free pathnames.
    const cut = if (std.mem.lastIndexOfScalar(u8, w.text, '/')) |n| n + 1 else 0;
    const typed_dir = w.text[0..cut];
    var dir: []const u8 = if (cut == 0) "." else typed_dir;
    if (w.quote == 0 and dir[0] == '~') {
        const slash = std.mem.indexOfScalar(u8, dir, '/').?;
        const h = sh.home(a, dir[1..slash]) orelse return .{ .from = w.from, .list = &.{} };
        dir = try std.mem.concat(a, u8, &.{ h, dir[slash..] });
    }
    var n: Names = .{ .a = a, .prefix = w.text[cut..] };
    sh.sys.listDir(try a.dupeSentinel(u8, dir, 0), &n, Names.each) catch {};
    const names = n.unique();
    const out = try a.alloc([]const u8, names.len);
    for (names, out) |s, *o| {
        const p = try std.mem.concatWithSentinel(a, u8, &.{ dir, "/", s }, 0);
        const is_dir = if (sh.sys.stat(p, true)) |st| st.kind == .dir else |_| false;
        o.* = try written(a, try std.mem.concat(a, u8, &.{ typed_dir, s, if (is_dir) "/" else "" }), w.quote, is_dir);
    }
    return .{ .from = w.from, .list = out };
}
