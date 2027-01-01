// .git/config reader + writer.
//
// git's config format is INI-shaped:
//
//   [section]
//       key = value
//   [section "subsection"]
//       key = value
//
// We model each setting as an `Entry { section, subsection, key, value }`
// in an ordered list. Lookups walk the list from the end, so the
// last-write-wins (the rule git uses for duplicates).
//
// Lookups accept dotted keys:
//
//   "user.name"          → section="user", subsection=null, key="name"
//   "remote.origin.url"  → section="remote", subsection="origin", key="url"
//
// Writes go through `set(section, subsection, key, value)` (which
// replaces the last matching entry or appends). `save(io, git_dir)`
// serialises the entries grouped by `(section, subsection)` and
// writes back to `.git/config`. Comments and exact whitespace are
// not preserved — this matches what `git config` does when it
// rewrites a file without complaint, and is good enough for our
// scope (clone setting `remote.origin.url`, `remote add`, etc.).
//
// `loadWithGlobal` reads `~/.gitconfig` first, then overlays
// `.git/config`, so project settings override global ones — the
// rule git uses. Only the project-local file is ever written back.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;

pub const Entry = struct {
    /// Lowercased section name (`user`, `remote`, ...).
    section: []const u8,
    /// Subsection — case-sensitive, owned by arena, or null for plain
    /// `[name]` sections.
    subsection: ?[]const u8,
    /// Lowercased key name.
    key: []const u8,
    /// Value, owned by arena.
    value: []const u8,
    /// Written without an equals sign, which means true.
    bare: bool = false,
};

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    pub fn deinit(self: *Config) void {
        self.entries.deinit(self.arena.allocator());
        self.arena.deinit();
    }

    /// Look up a value by dotted key. Returns null if missing.
    /// Walks from the end so last-write-wins on duplicates.
    pub fn get(self: *const Config, dotted_key: []const u8) ?[]const u8 {
        var i: usize = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.entries.items[i];
            if (entryMatchesDotted(e, dotted_key)) return e.value;
        }
        return null;
    }

    /// The setting that counts for `key`: the last one.
    pub fn find(self: *const Config, key: Key) ?Entry {
        var i: usize = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (entryMatches(self.entries.items[i], key.section, key.subsection, key.name)) return self.entries.items[i];
        }
        return null;
    }

    /// Set or replace a value. Walks from the end and replaces the
    /// last matching entry; if none exists, appends.
    pub fn set(
        self: *Config,
        section: []const u8,
        subsection: ?[]const u8,
        key: []const u8,
        value: []const u8,
    ) !void {
        const allocator = self.arena.allocator();
        var i: usize = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const e = self.entries.items[i];
            if (entryMatches(e, section, subsection, key)) {
                self.entries.items[i].value = try allocator.dupe(u8, value);
                self.entries.items[i].bare = false;
                return;
            }
        }
        try self.entries.append(allocator, .{
            .section = try allocator.dupe(u8, section),
            .subsection = if (subsection) |s| try allocator.dupe(u8, s) else null,
            .key = try allocator.dupe(u8, key),
            .value = try allocator.dupe(u8, value),
        });
    }

    /// Set by dotted key. The dotted form is parsed as
    /// `section.key` (two parts) or `section.subsection.key`
    /// (three+ parts; everything between the first and last dot is
    /// treated as the subsection name).
    pub fn setDotted(self: *Config, dotted_key: []const u8, value: []const u8) !void {
        const parsed = parseDotted(dotted_key) orelse return error.InvalidConfigKey;
        try self.set(parsed.section, parsed.subsection, parsed.key, value);
    }

    /// Remove every entry matching the dotted key. Returns true if
    /// at least one entry was removed.
    pub fn unset(self: *Config, dotted_key: []const u8) bool {
        var removed = false;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            if (entryMatchesDotted(self.entries.items[i], dotted_key)) {
                _ = self.entries.orderedRemove(i);
                removed = true;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Enumerate the distinct subsections under a top-level section.
    /// The returned slice is owned by the caller and lifetimes are
    /// borrowed from `self`'s arena (so don't outlive the Config).
    pub fn subsections(
        self: *const Config,
        allocator: std.mem.Allocator,
        section: []const u8,
    ) ![]const []const u8 {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(allocator);
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer out.deinit(allocator);

        for (self.entries.items) |e| {
            if (!std.mem.eql(u8, e.section, section)) continue;
            const sub = e.subsection orelse continue;
            if ((try seen.getOrPut(allocator, sub)).found_existing) continue;
            try out.append(allocator, sub);
        }
        return try out.toOwnedSlice(allocator);
    }

    /// Serialise to an Allocating writer in `[section]` / `[section "sub"]`
    /// blocks. Loses comments, normalises whitespace.
    pub fn serialize(self: *const Config, allocator: std.mem.Allocator) ![]u8 {
        // Group by (section, subsection). Order of first appearance
        // is preserved so a round-trip on a hand-written config
        // doesn't reshuffle every time.
        const Group = struct {
            section: []const u8,
            subsection: ?[]const u8,
            indices: std.ArrayListUnmanaged(usize),
        };
        var groups: std.ArrayListUnmanaged(Group) = .empty;
        defer {
            for (groups.items) |*g| g.indices.deinit(allocator);
            groups.deinit(allocator);
        }

        for (self.entries.items, 0..) |e, idx| {
            var found: ?usize = null;
            for (groups.items, 0..) |g, gi| {
                if (!std.mem.eql(u8, g.section, e.section)) continue;
                const same_sub = (g.subsection == null and e.subsection == null) or
                    (g.subsection != null and e.subsection != null and
                        std.mem.eql(u8, g.subsection.?, e.subsection.?));
                if (same_sub) {
                    found = gi;
                    break;
                }
            }
            if (found) |gi| {
                try groups.items[gi].indices.append(allocator, idx);
            } else {
                var indices: std.ArrayListUnmanaged(usize) = .empty;
                try indices.append(allocator, idx);
                try groups.append(allocator, .{
                    .section = e.section,
                    .subsection = e.subsection,
                    .indices = indices,
                });
            }
        }

        var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
        defer allocating.deinit();
        const w = &allocating.writer;

        for (groups.items) |g| {
            try writeHeader(w, g.section, g.subsection);
            for (g.indices.items) |idx| {
                const e = self.entries.items[idx];
                if (e.bare) try w.print("\t{s}\n", .{e.key}) else try writeSetting(w, e.key, e.value);
            }
        }

        return try allocating.toOwnedSlice();
    }

    /// Save back to `.git/config`. Atomic via a `config.lock`
    /// rename so a crash mid-write can't truncate the file.
    pub fn save(self: *const Config, allocator: std.mem.Allocator, io: Io, git_dir: Dir) !void {
        const bytes = try self.serialize(allocator);
        defer allocator.free(bytes);
        try git_dir.writeFile(io, .{ .sub_path = "config.lock", .data = bytes });
        try git_dir.rename("config.lock", git_dir, "config", io);
    }
};

const ParsedKey = struct {
    section: []const u8,
    subsection: ?[]const u8,
    key: []const u8,
};

fn parseDotted(dotted: []const u8) ?ParsedKey {
    const first = std.mem.indexOfScalar(u8, dotted, '.') orelse return null;
    const last = std.mem.lastIndexOfScalar(u8, dotted, '.') orelse return null;
    if (first == 0 or last == dotted.len - 1) return null;
    if (first == last) {
        return .{
            .section = dotted[0..first],
            .subsection = null,
            .key = dotted[first + 1 ..],
        };
    }
    return .{
        .section = dotted[0..first],
        .subsection = dotted[first + 1 .. last],
        .key = dotted[last + 1 ..],
    };
}

fn entryMatches(
    e: Entry,
    section: []const u8,
    subsection: ?[]const u8,
    key: []const u8,
) bool {
    if (!std.mem.eql(u8, e.section, section)) return false;
    if (!std.mem.eql(u8, e.key, key)) return false;
    if (e.subsection == null and subsection == null) return true;
    if (e.subsection == null or subsection == null) return false;
    return std.mem.eql(u8, e.subsection.?, subsection.?);
}

fn entryMatchesDotted(e: Entry, dotted: []const u8) bool {
    const parsed = parseDotted(dotted) orelse return false;
    return entryMatches(e, parsed.section, parsed.subsection, parsed.key);
}

/// Load `.git/config`. Returns an empty Config if the file is missing.
pub fn load(allocator: std.mem.Allocator, io: Io, git_dir: Dir) !Config {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();

    var cfg: Config = .{ .arena = arena };
    const bytes = git_dir.readFileAlloc(io, "config", cfg.arena.allocator(), .unlimited) catch |err| switch (err) {
        error.FileNotFound => return cfg,
        else => return err,
    };
    try parseInto(&cfg, bytes);
    return cfg;
}

/// Load `~/.gitconfig` first (if HOME is set + the file exists),
/// then overlay `.git/config`. Last write wins, so project settings
/// override global ones.
pub fn loadWithGlobal(
    allocator: std.mem.Allocator,
    io: Io,
    environ: std.process.Environ,
    git_dir: Dir,
) !Config {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();

    var cfg: Config = .{ .arena = arena };

    if (environ.getPosix("HOME")) |home| {
        const path = try std.fs.path.join(cfg.arena.allocator(), &.{ home, ".gitconfig" });
        if (Dir.cwd().readFileAlloc(io, path, cfg.arena.allocator(), .unlimited)) |bytes| {
            try parseInto(&cfg, bytes);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    if (git_dir.readFileAlloc(io, "config", cfg.arena.allocator(), .unlimited)) |bytes| {
        try parseInto(&cfg, bytes);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    return cfg;
}

/// Add the settings of one file to `cfg`. No file, no settings.
pub fn readFile(cfg: *Config, io: Io, dir: Dir, path: []const u8) !void {
    const bytes = dir.readFileAlloc(io, path, cfg.arena.allocator(), .unlimited) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try parseInto(cfg, bytes);
}

/// Parse a config payload into `cfg.entries`. Strings are dup'd into
/// the config's arena.
pub fn parseInto(cfg: *Config, bytes: []const u8) !void {
    const arena = cfg.arena.allocator();
    var it: Scanner = .{ .arena = arena, .text = bytes };
    while (try it.next()) |piece| switch (piece.is) {
        .setting => |s| try cfg.entries.append(arena, .{
            .section = it.section,
            .subsection = it.subsection,
            .key = s.key,
            .value = s.value orelse "true",
            .bare = s.value == null,
        }),
        .header, .comment => {},
    };
}

/// A key as the user writes it: `section.name`, or `section.subsection.name`, where the
/// subsection may have dots and its case counts.
pub const Key = struct {
    section: []const u8,
    subsection: ?[]const u8,
    /// Lowercase, as it is compared.
    name: []const u8,
    /// As it was written, and is written to the file.
    written: []const u8,

    pub fn parse(arena: std.mem.Allocator, dotted: []const u8) error{ NoSection, NoName, InvalidConfigKey, OutOfMemory }!Key {
        const first = std.mem.indexOfScalar(u8, dotted, '.') orelse return error.NoSection;
        if (first == 0) return error.NoSection;
        const last = std.mem.lastIndexOfScalar(u8, dotted, '.').?;
        const name = dotted[last + 1 ..];
        if (name.len == 0) return error.NoName;
        if (!std.ascii.isAlphabetic(name[0])) return error.InvalidConfigKey;
        for (name) |ch| if (!isNameChar(ch)) return error.InvalidConfigKey;
        for (dotted[0..first]) |ch| if (!isNameChar(ch)) return error.InvalidConfigKey;
        const sub: ?[]const u8 = if (first == last) null else dotted[first + 1 .. last];
        if (sub) |s| if (std.mem.indexOfAny(u8, s, "\n\x00") != null) return error.InvalidConfigKey;
        return .{ .section = try lowerDup(arena, dotted[0..first]), .subsection = sub, .name = try lowerDup(arena, name), .written = name };
    }
};

fn isNameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '-';
}

/// Reads a config file piece by piece, by git's rules for quotes, escapes, comments and
/// values that go on in the next line.
const Scanner = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    at: usize = 0,
    section: []const u8 = "",
    subsection: ?[]const u8 = null,

    const Piece = struct {
        /// Where it is in the text, with the white space before it and the end of its line.
        start: usize,
        end: usize,
        is: union(enum) {
            header,
            comment,
            /// No value at all, not even an equals sign, means true.
            setting: struct { key: []const u8, value: ?[]const u8 },
        },
    };

    fn peek(s: *const Scanner) ?u8 {
        if (s.at >= s.text.len) return null;
        // The end of a line can have a carriage return, which is no part of it.
        if (s.text[s.at] == '\r' and s.at + 1 < s.text.len and s.text[s.at + 1] == '\n') return '\n';
        return s.text[s.at];
    }

    fn take(s: *Scanner) ?u8 {
        const ch = s.peek() orelse return null;
        s.at += if (s.text[s.at] == '\r' and ch == '\n') 2 else 1;
        return ch;
    }

    fn skipBlanks(s: *Scanner) void {
        while (s.peek()) |ch| if (ch == ' ' or ch == '\t') {
            s.at += 1;
        } else break;
    }

    fn next(s: *Scanner) !?Piece {
        if (s.at == 0 and std.mem.startsWith(u8, s.text, "\xef\xbb\xbf")) s.at = 3;
        // Empty lines belong to nothing.
        var start = s.at;
        while (s.peek()) |ch| {
            if (!std.ascii.isWhitespace(ch)) break;
            _ = s.take();
            if (ch == '\n') start = s.at;
        }
        const ch = s.take() orelse return null;
        if (ch == '#' or ch == ';') {
            while (s.take()) |x| if (x == '\n') break;
            return .{ .start = start, .end = s.at, .is = .comment };
        }
        if (ch == '[') {
            try s.header();
            // The rest of the line, unless a setting is on it.
            const after = s.at;
            s.skipBlanks();
            if (s.peek() == '\n') _ = s.take() else if (s.peek() != null) s.at = after;
            return .{ .start = start, .end = s.at, .is = .header };
        }
        if (!std.ascii.isAlphabetic(ch) or s.section.len == 0) return error.BadConfigLine;
        const from = s.at - 1;
        while (s.peek()) |x| if (isNameChar(x)) {
            s.at += 1;
        } else break;
        const key = try lowerDup(s.arena, s.text[from..s.at]);
        s.skipBlanks();
        const given: ?[]const u8 = switch (s.take() orelse '\n') {
            '\n' => null,
            '=' => try s.readValue(),
            else => return error.BadConfigLine,
        };
        return .{ .start = start, .end = s.at, .is = .{ .setting = .{ .key = key, .value = given } } };
    }

    fn header(s: *Scanner) !void {
        const from = s.at;
        while (s.peek()) |x| if (isNameChar(x) or x == '.') {
            s.at += 1;
        } else break;
        const name = try lowerDup(s.arena, s.text[from..s.at]);
        if (name.len == 0) return error.BadConfigLine;
        s.section = name;
        s.subsection = null;
        // The old way to write a subsection, which has no case.
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            s.section = name[0..dot];
            s.subsection = name[dot + 1 ..];
        }
        if (s.peek() == ']') {
            s.at += 1;
            return;
        }
        s.skipBlanks();
        if (s.take() != '"') return error.BadConfigLine;
        var sub: std.ArrayListUnmanaged(u8) = .empty;
        while (true) {
            var ch = s.take() orelse return error.BadConfigLine;
            if (ch == '\n') return error.BadConfigLine;
            if (ch == '"') break;
            if (ch == '\\') {
                ch = s.take() orelse return error.BadConfigLine;
                if (ch == '\n') return error.BadConfigLine;
            }
            try sub.append(s.arena, ch);
        }
        if (s.take() != ']') return error.BadConfigLine;
        s.subsection = sub.items;
    }

    fn readValue(s: *Scanner) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var quoted = false;
        // How much of it stays when white space at the end goes.
        var solid: usize = 0;
        s.skipBlanks();
        while (true) {
            const ch = s.take() orelse '\n';
            if (ch == '\n') {
                if (quoted) return error.BadConfigLine;
                return out.items[0..solid];
            }
            if (!quoted and (ch == '#' or ch == ';')) {
                while (s.take()) |x| if (x == '\n') break;
                return out.items[0..solid];
            }
            if (ch == '"') {
                quoted = !quoted;
                solid = out.items.len;
                continue;
            }
            if (ch == '\\') {
                try out.append(s.arena, switch (s.take() orelse return error.BadConfigLine) {
                    '\n' => continue,
                    't' => '\t',
                    'b' => 8,
                    'n' => '\n',
                    '\\' => '\\',
                    '"' => '"',
                    else => return error.BadConfigLine,
                });
                solid = out.items.len;
                continue;
            }
            try out.append(s.arena, ch);
            if (quoted or !std.ascii.isWhitespace(ch)) solid = out.items.len;
        }
    }
};

fn writeHeader(w: *Io.Writer, section: []const u8, subsection: ?[]const u8) !void {
    const sub = subsection orelse return w.print("[{s}]\n", .{section});
    try w.print("[{s} \"", .{section});
    for (sub) |ch| {
        if (ch == '"' or ch == '\\') try w.writeByte('\\');
        try w.writeByte(ch);
    }
    try w.writeAll("\"]\n");
}

fn writeSetting(w: *Io.Writer, key: []const u8, value: []const u8) !void {
    const quote = value.len > 0 and (value[0] == ' ' or value[value.len - 1] == ' ' or std.mem.indexOfAny(u8, value, ";#\r") != null);
    try w.print("\t{s} = ", .{key});
    if (quote) try w.writeByte('"');
    for (value) |ch| switch (ch) {
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '"', '\\' => try w.writeAll(&.{ '\\', ch }),
        else => try w.writeByte(ch),
    };
    if (quote) try w.writeByte('"');
    try w.writeByte('\n');
}

/// `text` with `key` set to `value`, or without it for null. All the rest stays as it is,
/// comments included.
pub fn edited(arena: std.mem.Allocator, text: []const u8, key: Key, value: ?[]const u8) ![]const u8 {
    var it: Scanner = .{ .arena = arena, .text = text };
    var found: ?Scanner.Piece = null;
    // Where a new setting goes: after the last one of the section.
    var place: ?usize = null;
    // The header over the setting, and what is under it.
    var header: Scanner.Piece = undefined;
    var found_header: Scanner.Piece = undefined;
    var found_end: usize = text.len;
    var alone = true;
    while (try it.next()) |piece| {
        const here = std.mem.eql(u8, it.section, key.section) and sameSub(it.subsection, key.subsection);
        switch (piece.is) {
            .header => {
                if (found != null and found_end == text.len) found_end = piece.start;
                if (here) place = piece.end;
                header = piece;
            },
            .comment => if (found != null and found_end == text.len) {
                alone = false;
            },
            .setting => |s| {
                if (found != null and found_end == text.len) alone = false;
                if (!here) continue;
                place = piece.end;
                if (!std.mem.eql(u8, s.key, key.name)) continue;
                if (found != null) return error.SeveralValues;
                found = piece;
                found_header = header;
            },
        }
    }

    var out: Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (value) |v| {
        const from = if (found) |f| f.start else place orelse text.len;
        const to = if (found) |f| f.end else from;
        try w.writeAll(text[0..from]);
        if (from > 0 and text[from - 1] != '\n') try w.writeByte('\n');
        if (place == null) try writeHeader(w, key.section, key.subsection);
        try writeSetting(w, key.written, v);
        try w.writeAll(text[to..]);
        return out.written();
    }
    const f = found orelse return error.NotSet;
    // A section that is left with nothing in it goes too.
    const empty = alone and f.start == found_header.end;
    var keep = if (empty) found_header.start else f.start;
    // The empty lines over it too.
    while (empty and keep > 1 and text[keep - 1] == '\n' and text[keep - 2] == '\n') keep -= 1;
    try w.writeAll(text[0..keep]);
    try w.writeAll(text[if (empty) found_end else f.end..]);
    return out.written();
}

fn sameSub(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    return std.mem.eql(u8, x, b orelse return false);
}

/// Set `key` in the file at `path`, or remove it for null. The file is replaced in one step,
/// keeps its permissions, and is not touched while another process has its lock.
pub fn change(arena: std.mem.Allocator, io: Io, dir: Dir, path: []const u8, key: Key, value: ?[]const u8) !void {
    const lock = try std.fmt.allocPrint(arena, "{s}.lock", .{path});
    const permissions: Io.File.Permissions = if (dir.statFile(io, path, .{})) |st| st.permissions else |e| switch (e) {
        error.FileNotFound => .default_file,
        else => return e,
    };
    var f = try dir.createFile(io, lock, .{ .exclusive = true, .permissions = permissions });
    errdefer dir.deleteFile(io, lock) catch {};
    {
        defer f.close(io);
        const text = dir.readFileAlloc(io, path, arena, .unlimited) catch |e| switch (e) {
            error.FileNotFound => "",
            else => return e,
        };
        try f.writeStreamingAll(io, try edited(arena, text, key, value));
    }
    try dir.rename(lock, dir, path, io);
}

fn lowerDup(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

const testing = std.testing;

test "parses a minimal user section" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();

    try parseInto(&cfg,
        \\[core]
        \\    repositoryformatversion = 0
        \\[user]
        \\    name = Alice
        \\    email = alice@example.com
        \\
    );

    try testing.expectEqualStrings("Alice", cfg.get("user.name").?);
    try testing.expectEqualStrings("alice@example.com", cfg.get("user.email").?);
    try testing.expectEqualStrings("0", cfg.get("core.repositoryformatversion").?);
}

test "ignores comments and blank lines" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();

    try parseInto(&cfg,
        \\# top comment
        \\
        \\[user]
        \\; oops
        \\    name = Bob
        \\
    );

    try testing.expectEqualStrings("Bob", cfg.get("user.name").?);
}

test "missing key returns null" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();
    try parseInto(&cfg, "[user]\n    name = X\n");
    try testing.expect(cfg.get("user.email") == null);
    try testing.expect(cfg.get("never.heard.of.it") == null);
}

test "parses subsection (remote.origin.url)" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();

    try parseInto(&cfg,
        \\[remote "origin"]
        \\    url = https://example.com/repo.git
        \\    fetch = +refs/heads/*:refs/remotes/origin/*
        \\[remote "fork"]
        \\    url = https://example.com/fork.git
        \\
    );

    try testing.expectEqualStrings("https://example.com/repo.git", cfg.get("remote.origin.url").?);
    try testing.expectEqualStrings("https://example.com/fork.git", cfg.get("remote.fork.url").?);
}

test "subsections enumerates remote names" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();

    try parseInto(&cfg,
        \\[remote "origin"]
        \\    url = https://a/r.git
        \\[remote "fork"]
        \\    url = https://b/r.git
        \\[branch "main"]
        \\    remote = origin
        \\
    );

    const subs = try cfg.subsections(testing.allocator, "remote");
    defer testing.allocator.free(subs);
    try testing.expectEqual(@as(usize, 2), subs.len);
    try testing.expectEqualStrings("origin", subs[0]);
    try testing.expectEqualStrings("fork", subs[1]);
}

test "set + get + serialize round-trip" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();

    try cfg.set("user", null, "name", "Alice");
    try cfg.set("user", null, "email", "alice@example.com");
    try cfg.set("remote", "origin", "url", "https://example.com/r.git");

    try testing.expectEqualStrings("Alice", cfg.get("user.name").?);
    try testing.expectEqualStrings("https://example.com/r.git", cfg.get("remote.origin.url").?);

    const text = try cfg.serialize(testing.allocator);
    defer testing.allocator.free(text);

    var roundtrip: Config = .{ .arena = .init(testing.allocator) };
    defer roundtrip.deinit();
    try parseInto(&roundtrip, text);
    try testing.expectEqualStrings("Alice", roundtrip.get("user.name").?);
    try testing.expectEqualStrings("alice@example.com", roundtrip.get("user.email").?);
    try testing.expectEqualStrings("https://example.com/r.git", roundtrip.get("remote.origin.url").?);
}

test "set replaces existing value" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();
    try cfg.set("user", null, "name", "Alice");
    try cfg.set("user", null, "name", "Bob");
    try testing.expectEqualStrings("Bob", cfg.get("user.name").?);

    var count: usize = 0;
    for (cfg.entries.items) |e| {
        if (entryMatches(e, "user", null, "name")) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "unset removes entries" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();
    try cfg.set("remote", "origin", "url", "https://x/y.git");
    try testing.expect(cfg.get("remote.origin.url") != null);
    try testing.expect(cfg.unset("remote.origin.url"));
    try testing.expect(cfg.get("remote.origin.url") == null);
    try testing.expect(!cfg.unset("remote.origin.url"));
}

test "setDotted handles two-part and three-part keys" {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();
    try cfg.setDotted("user.email", "x@y");
    try cfg.setDotted("remote.origin.url", "https://z");
    try testing.expectEqualStrings("x@y", cfg.get("user.email").?);
    try testing.expectEqualStrings("https://z", cfg.get("remote.origin.url").?);
}

fn expectValue(text: []const u8, want: []const u8) !void {
    var cfg: Config = .{ .arena = .init(testing.allocator) };
    defer cfg.deinit();
    try parseInto(&cfg, text);
    try testing.expectEqualStrings(want, cfg.get("a.b").?);
}

// The rules are in git-config(1) under "Syntax".
test "values by git's syntax" {
    try expectValue("[a]\n\tb = one two  # not this\n", "one two");
    try expectValue("[a]\n\tb = \" # this \" ; not this\n", " # this ");
    try expectValue("[a]\n\tb = x\\ty\\\\z\\\"\n", "x\ty\\z\"");
    try expectValue("[a]\n\tb = one \\\n  two\n", "one   two");
    try expectValue("[a] b = same line", "same line");
    try expectValue("[A]\r\n\tB = windows\r\n", "windows");
    try expectValue("[a]\n\tb\n", "true");
    try expectValue("[a]\n\tb =\n", "");
    for ([_][]const u8{ "[a\n", "[a]\nb = \"x\n", "[a]\nb = \\q\n", "b = no section\n", "[a]\n1b = x\n" }) |bad| {
        var cfg: Config = .{ .arena = .init(testing.allocator) };
        defer cfg.deinit();
        try testing.expectError(error.BadConfigLine, parseInto(&cfg, bad));
    }
}

test "a change leaves the rest of the file alone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "# mine\n[user]\n\tname = A ; old\n\n[x \"Y.z\"]\n\tk = 1\n# end\n";
    const Case = struct { []const u8, ?[]const u8, []const u8 };
    for ([_]Case{
        .{ "user.name", "B # C", "# mine\n[user]\n\tname = \"B # C\"\n\n[x \"Y.z\"]\n\tk = 1\n# end\n" },
        .{ "user.Email", "e@x", "# mine\n[user]\n\tname = A ; old\n\tEmail = e@x\n\n[x \"Y.z\"]\n\tk = 1\n# end\n" },
        .{ "x.Y.z.k", null, "# mine\n[user]\n\tname = A ; old\n\n[x \"Y.z\"]\n# end\n" },
        .{ "x.y.z.k", "2", text ++ "[x \"y.z\"]\n\tk = 2\n" },
    }) |c| try testing.expectEqualStrings(c[2], try edited(a, text, try .parse(a, c[0]), c[1]));
    try testing.expectError(error.NotSet, edited(a, text, try .parse(a, "x.y.z.k"), null));
    try testing.expectError(error.SeveralValues, edited(a, "[a]\nb=1\nb=2\n", try .parse(a, "a.b"), "3"));
    for ([_][]const u8{ "a.b_c", "a.1b", "a b.c" }) |bad| try testing.expectError(error.InvalidConfigKey, Key.parse(a, bad));
}
