//! The build output report: a clean scan's findings as plain text, for a
//! person to read, paste or save. It states what the apps' Build Output
//! screen states, in its order and words, for every folder rather than one
//! page of them; folders moved or deleted since the scan are left out.
//!
//! Sizes are written as the host writes them (space_report.Units).

const std = @import("std");
const clean = @import("clean.zig");
const space_report = @import("space_report.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const writeCount = space_report.writeCount;
const writeCounted = space_report.writeCounted;

pub const Query = struct {
    units: space_report.Units = .binary,
    /// Seconds east of UTC, for the scan time in the reader's time zone.
    utc_offset: i32 = 0,
};

const label_width = 10;

fn writeLabel(w: *Writer, label: []const u8) Writer.Error!void {
    try w.writeAll(label);
    try w.splatByteAll(' ', label_width -| label.len);
}

fn writeSize(w: *Writer, bytes: u64, units: space_report.Units) Writer.Error!void {
    var buf: [space_report.size_buf_len]u8 = undefined;
    try w.writeAll(space_report.formatSize(bytes, units, &buf));
}

/// "7,927 folders (525.17 GB)".
fn writeFolders(w: *Writer, count: u64, bytes: u64, units: space_report.Units) Writer.Error!void {
    try writeCounted(w, count, "folder", "folders");
    try w.writeAll(" (");
    try writeSize(w, bytes, units);
    try w.writeByte(')');
}

const Unit = struct { seconds: i64, name: []const u8 };

fn writeUnits(w: *Writer, n: i64, name: []const u8) Writer.Error!void {
    try w.print("{d} {s}{s}", .{ n, name, if (n == 1) "" else "s" });
}

/// "changed 3 days ago", as the screens say it: the largest whole unit.
fn writeChangedAgo(w: *Writer, seconds: i64) Writer.Error!void {
    const day = std.time.s_per_day;
    const steps = [_]Unit{
        .{ .seconds = 365 * day, .name = "year" }, .{ .seconds = 30 * day, .name = "month" },
        .{ .seconds = 7 * day, .name = "week" },   .{ .seconds = day, .name = "day" },
        .{ .seconds = 3600, .name = "hour" },      .{ .seconds = 60, .name = "minute" },
    };
    for (steps) |s| {
        if (seconds < s.seconds) continue;
        try w.writeAll("changed ");
        try writeUnits(w, @divFloor(seconds, s.seconds), s.name);
        return w.writeAll(" ago");
    }
    try w.writeAll("changed just now");
}

/// "1 day", "30 days": the scan's age limit in the largest unit it is a
/// whole number of.
fn writeAge(w: *Writer, seconds: i64) Writer.Error!void {
    const steps = [_]Unit{
        .{ .seconds = std.time.s_per_week, .name = "week" }, .{ .seconds = std.time.s_per_day, .name = "day" },
        .{ .seconds = 3600, .name = "hour" },                .{ .seconds = 60, .name = "minute" },
    };
    for (steps) |s| {
        if (seconds >= s.seconds and @mod(seconds, s.seconds) == 0) return writeUnits(w, @divExact(seconds, s.seconds), s.name);
    }
    try writeUnits(w, seconds, "second");
}

/// A refusal without the wire field the JSON's readers are pointed to.
fn reasonText(reason: []const u8) []const u8 {
    const pointer = " (see newest_change)";
    return if (std.mem.endsWith(u8, reason, pointer)) reason[0 .. reason.len - pointer.len] else reason;
}

/// `path` as seen from `folder`, or whole when it is not inside it.
fn within(path: []const u8, folder: ?[]const u8) []const u8 {
    const outer = std.mem.trimEnd(u8, folder orelse return path, "/\\");
    if (path.len <= outer.len + 1 or !std.mem.startsWith(u8, path, outer)) return path;
    return if (std.fs.path.isSep(path[outer.len])) path[outer.len + 1 ..] else path;
}

const Tally = struct {
    count: u64 = 0,
    bytes: u64 = 0,

    fn add(self: *Tally, bytes: u64) void {
        self.count += 1;
        self.bytes +|= bytes;
    }
};

const Refusal = struct { reason: []const u8, folders: Tally };

fn refusalLess(_: void, x: Refusal, y: Refusal) bool {
    if (x.folders.bytes != y.folders.bytes) return x.folders.bytes > y.folders.bytes;
    return std.mem.lessThan(u8, x.reason, y.reason);
}

/// Folders listed under one heading: a project's, those in no project, or
/// the caches.
const Group = struct {
    project: ?usize = null,
    members: std.ArrayListUnmanaged(usize) = .empty,
    bytes: u64 = 0,

    fn add(self: *Group, arena: Allocator, i: usize, bytes: u64) !void {
        try self.members.append(arena, i);
        self.bytes +|= bytes;
    }
};

fn groupLess(projects: []const clean.Project, x: Group, y: Group) bool {
    if (x.bytes != y.bytes) return x.bytes > y.bytes;
    return std.mem.lessThan(u8, projects[x.project.?].path, projects[y.project.?].path);
}

/// A folder's place among the identical copies still there.
const Copy = struct { rank: u64, of: u64 };

/// The report, as UTF-8 text ending in a newline.
pub fn render(arena: Allocator, w: *Writer, report: *const clean.Report, query: Query) !void {
    const units = query.units;
    const dirs = report.build_dirs;

    var listed: Tally = .{};
    var can_go: Tally = .{};
    var removed: Tally = .{};
    var refusals: std.StringArrayHashMapUnmanaged(Tally) = .empty;
    const of_project = try arena.alloc(Group, report.projects.len);
    for (of_project, 0..) |*g, i| g.* = .{ .project = i };
    var loose: Group = .{};
    var caches: Group = .{};
    for (dirs, 0..) |b, i| {
        if (b.removed) {
            removed.add(b.bytes);
            continue;
        }
        listed.add(b.bytes);
        if (b.trash.eligible) {
            can_go.add(b.bytes);
        } else {
            const slot = try refusals.getOrPut(arena, reasonText(b.trash.refusal orelse "not eligible"));
            if (!slot.found_existing) slot.value_ptr.* = .{};
            slot.value_ptr.add(b.bytes);
        }
        const group = if (b.cache) &caches else if (b.project) |p| &of_project[p] else &loose;
        try group.add(arena, i, b.bytes);
    }

    const copies = try arena.alloc(?Copy, dirs.len);
    @memset(copies, null);
    var sets: u64 = 0;
    var extra: u64 = 0;
    for (report.duplicate_sets) |set| {
        var here: u64 = 0;
        var bytes: u64 = 0;
        var most: u64 = 0;
        for (set.members) |i| {
            if (dirs[i].removed) continue;
            here += 1;
            bytes +|= dirs[i].bytes;
            most = @max(most, dirs[i].bytes);
        }
        if (here < 2) continue;
        sets += 1;
        extra +|= bytes - most;
        var rank: u64 = 0;
        for (set.members) |i| {
            if (dirs[i].removed) continue;
            rank += 1;
            copies[i] = .{ .rank = rank, .of = here };
        }
    }

    try w.writeAll("Build Output Report\n\n");
    const at = space_report.clockOf(report.generated_at *| 1000, query.utc_offset);
    try writeLabel(w, "Scanned:");
    var looked_in: usize = 0;
    for (report.roots) |r| {
        if (r.err != null) continue;
        if (looked_in > 0) try w.writeAll(", ");
        try w.writeAll(r.path);
        looked_in += 1;
    }
    if (looked_in == 0) try w.writeAll("nothing");
    try w.print(" on {d:0>4}-{d:0>2}-{d:0>2} at {d:0>2}:{d:0>2}\n", .{ at.year, at.month, at.day, at.hour, at.minute });
    for (report.roots) |r| if (r.err) |why| {
        try writeLabel(w, "");
        try w.print("could not look in {s}: {s}\n", .{ r.given, why });
    };
    try writeLabel(w, "Found:");
    try writeFolders(w, listed.count, listed.bytes, units);
    try w.writeByte('\n');
    try writeLabel(w, "Can go:");
    try writeFolders(w, can_go.count, can_go.bytes, units);
    try w.writeAll(", unchanged for ");
    try writeAge(w, report.older_s);
    try w.writeByte('\n');
    if (refusals.count() > 0) {
        const reasons = try arena.alloc(Refusal, refusals.count());
        for (reasons, refusals.keys(), refusals.values()) |*r, reason, folders| r.* = .{ .reason = reason, .folders = folders };
        std.mem.sort(Refusal, reasons, {}, refusalLess);
        for (reasons, 0..) |r, i| {
            try writeLabel(w, if (i == 0) "Stays:" else "");
            try writeFolders(w, r.folders.count, r.folders.bytes, units);
            try w.print(": {s}\n", .{r.reason});
        }
    }
    if (sets > 0) {
        try writeLabel(w, "Copies:");
        try writeCounted(w, sets, "set", "sets");
        try w.writeAll(" of identical folders, ");
        try writeSize(w, extra, units);
        try w.writeAll(" in the extra copies\n");
    }
    if (removed.count > 0) {
        try writeLabel(w, "Removed:");
        try writeFolders(w, removed.count, removed.bytes, units);
        try w.writeAll(" since the scan\n");
    }
    if (report.git_version == null) try w.writeAll("\nGit is not available, so projects are not checked against their main checkouts.\n");

    try w.writeAll("\nBuild Folders\n");
    if (listed.count == 0) return w.writeAll("None.\n");
    try w.writeAll("By project, the most build output first.\n");

    var groups: std.ArrayListUnmanaged(Group) = .empty;
    for (of_project) |g| if (g.members.items.len > 0) try groups.append(arena, g);
    std.mem.sort(Group, groups.items, report.projects, groupLess);
    for (groups.items) |g| {
        const p = &report.projects[g.project.?];
        try w.print("\n{s} · ", .{p.path});
        try writeSize(w, g.bytes, units);
        try writeStanding(w, report, p);
        try writeMembers(arena, w, report, g, p.path, copies, units);
    }
    if (loose.members.items.len > 0) {
        try w.writeAll("\nNot in a project · ");
        try writeSize(w, loose.bytes, units);
        try w.writeByte('\n');
        try writeMembers(arena, w, report, loose, null, copies, units);
    }
    if (caches.members.items.len > 0) {
        try w.writeAll("\nCaches · ");
        try writeSize(w, caches.bytes, units);
        try w.writeAll("\nMore likely downloads than build output.\n");
        try writeMembers(arena, w, report, caches, null, copies, units);
    }
}

/// What the screen's badge says of a project, ending its heading's line, and
/// under it the work found nowhere else.
fn writeStanding(w: *Writer, report: *const clean.Report, p: *const clean.Project) Writer.Error!void {
    if (report.git_version == null) return w.writeByte('\n');
    const facts = p.facts orelse return w.writeAll(" · Not checked\n");
    if (facts.checkout) |c| if (c.is_main_checkout) return w.writeAll(" · Main checkout\n");
    switch (facts.verdict) {
        .main_has_everything => try w.writeAll(" · Main checkout has this work\n"),
        .has_unique_work => {
            try w.writeAll(" · Has work of its own\n");
            for (facts.reasons) |reason| try w.print("  {s}\n", .{reason});
        },
    }
}

fn writeMembers(arena: Allocator, w: *Writer, report: *const clean.Report, group: Group, folder: ?[]const u8, copies: []const ?Copy, units: space_report.Units) !void {
    const members = group.members.items;
    var width: usize = 0;
    var buf: [space_report.size_buf_len]u8 = undefined;
    for (members) |i| width = @max(width, space_report.formatSize(report.build_dirs[i].bytes, units, &buf).len);
    const pad = try arena.alloc(u8, width);
    @memset(pad, ' ');
    for (members) |i| {
        const b = &report.build_dirs[i];
        const size = space_report.formatSize(b.bytes, units, &buf);
        try w.print("  {s}{s}  {s}", .{ pad[size.len..], size, within(b.path, folder) });
        if (b.trash.newest_change) |t| {
            try w.writeAll(" · ");
            try writeChangedAgo(w, @max(0, report.generated_at -| t));
        }
        if (copies[i]) |c| {
            try w.writeAll(" · ");
            try writeCount(w, c.rank);
            try w.writeAll(" of ");
            try writeCount(w, c.of);
            try w.writeAll(" identical");
        }
        if (!b.trash.eligible) try w.print(" · stays: {s}", .{reasonText(b.trash.refusal orelse "not eligible")});
        try w.writeByte('\n');
    }
}

/// "build-output-<root's name>-<scan date>.txt", or "build-output-<date>.txt"
/// for "/", "C:\\" and several roots.
pub fn fileName(arena: Allocator, report: *const clean.Report, query: Query) ![]u8 {
    const root: ?[]const u8 = if (report.roots.len == 1) report.roots[0].path else null;
    return space_report.namedFile(arena, "build-output", root, report.generated_at *| 1000, query.utc_offset);
}

// --- tests -------------------------------------------------------------------

const testing = std.testing;

fn testDir(path: []const u8, bytes: u64, project: ?usize, age: i64, refusal: ?[]const u8) clean.BuildDir {
    return .{
        .path = path,
        .kind = std.fs.path.basenamePosix(path),
        .rule = .name,
        .root = 0,
        .project = project,
        .dev = 1,
        .ino = 1,
        .bytes = bytes,
        .trash = .{ .eligible = refusal == null, .refusal = refusal, .newest_change = test_now - age },
    };
}

/// 2026-12-31 14:05:00 UTC.
const test_now: i64 = 1_798_725_900;

test "the report says what the screen says, for every folder, in its order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const day = std.time.s_per_day;

    var dirs = [_]clean.BuildDir{
        testDir("/w/big/target", 28_940_000_000, 0, day, null),
        testDir("/w/models", 9_000_000_000, null, 40 * day, null),
        testDir("/w/copy/apple/node_modules", 500_000_000, 1, 14 * day, null),
        testDir("/w/big/node_modules", 500_000_000, 0, 30, "changed too recently (see newest_change)"),
        testDir("/w/gone/node_modules", 500_000_000, 1, 14 * day, null),
        testDir("/w/loose/zig-out", 12_000, null, 3 * 3600, "changed too recently (see newest_change)"),
        testDir("/w/linked", 1000, null, 400 * day, "is a link, or is reached through one"),
    };
    dirs[1].cache = true;
    dirs[4].removed = true;
    var sets = [_]clean.DuplicateSet{.{ .kind = "node_modules", .members = &.{ 3, 2, 4 }, .bytes_each = 500_000_000, .files_each = 3, .reclaimable = 1_000_000_000 }};
    var roots = [_]clean.Root{ .{ .given = "/w", .path = "/w" }, .{ .given = "/none", .path = "/none", .err = "not found" } };
    var projects = [_]clean.Project{
        .{ .path = "/w/big", .root = 0, .markers = &.{}, .facts = .{ .checkout = .{ .toplevel = "/w/big", .is_main_checkout = true } } },
        .{ .path = "/w/copy", .root = 0, .markers = &.{}, .facts = .{ .checkout = .{ .toplevel = "/w/copy" }, .reasons = &.{"2 uncommitted changes"} } },
        .{ .path = "/w/empty", .root = 0, .markers = &.{} },
    };
    var report: clean.Report = .{
        .arena = .init(testing.allocator),
        .generated_at = test_now,
        .older_s = day,
        .roots = &roots,
        .build_dirs = &dirs,
        .duplicate_sets = &sets,
        .projects = &projects,
        .git_version = "git version 2.55.0",
    };
    defer report.deinit();

    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try render(a, &text.writer, &report, .{ .units = .decimal, .utc_offset = 3600 });
    try testing.expectEqualStrings(
        \\Build Output Report
        \\
        \\Scanned:  /w on 2026-12-31 at 15:05
        \\          could not look in /none: not found
        \\Found:    6 folders (38.94 GB)
        \\Can go:   3 folders (38.44 GB), unchanged for 1 day
        \\Stays:    2 folders (500 MB): changed too recently
        \\          1 folder (1 KB): is a link, or is reached through one
        \\Copies:   1 set of identical folders, 500 MB in the extra copies
        \\Removed:  1 folder (500 MB) since the scan
        \\
        \\Build Folders
        \\By project, the most build output first.
        \\
        \\/w/big · 29.44 GB · Main checkout
        \\  28.94 GB  target · changed 1 day ago
        \\    500 MB  node_modules · changed just now · 1 of 2 identical · stays: changed too recently
        \\
        \\/w/copy · 500 MB · Has work of its own
        \\  2 uncommitted changes
        \\  500 MB  apple/node_modules · changed 2 weeks ago · 2 of 2 identical
        \\
        \\Not in a project · 13 KB
        \\  12 KB  /w/loose/zig-out · changed 3 hours ago · stays: changed too recently
        \\   1 KB  /w/linked · changed 1 year ago · stays: is a link, or is reached through one
        \\
        \\Caches · 9 GB
        \\More likely downloads than build output.
        \\  9 GB  /w/models · changed 1 month ago
        \\
    , text.writer.buffered());

    // Two roots: no one folder's name. One: its own; "/" has none.
    try testing.expectEqualStrings("build-output-2026-12-31.txt", try fileName(a, &report, .{}));
    report.roots = roots[0..1];
    try testing.expectEqualStrings("build-output-w-2026-12-31.txt", try fileName(a, &report, .{}));
    roots[0].path = "/";
    try testing.expectEqualStrings("build-output-2026-12-31.txt", try fileName(a, &report, .{}));
}

test "a scan that found nothing, without git" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var roots = [_]clean.Root{.{ .given = "/w", .path = "/w" }};
    var report: clean.Report = .{ .arena = .init(testing.allocator), .generated_at = test_now, .older_s = 30 * std.time.s_per_day, .roots = &roots };
    defer report.deinit();
    var text: Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try render(arena_state.allocator(), &text.writer, &report, .{});
    try testing.expectEqualStrings(
        \\Build Output Report
        \\
        \\Scanned:  /w on 2026-12-31 at 14:05
        \\Found:    0 folders (0 B)
        \\Can go:   0 folders (0 B), unchanged for 30 days
        \\
        \\Git is not available, so projects are not checked against their main checkouts.
        \\
        \\Build Folders
        \\None.
        \\
    , text.writer.buffered());
}

test "a folder is named from its project only when it is inside it" {
    try testing.expectEqualStrings("target", within("/w/a/target", "/w/a"));
    try testing.expectEqualStrings("w/target", within("/w/target", "/"));
    try testing.expectEqualStrings("/w/ab/target", within("/w/ab/target", "/w/a"));
    try testing.expectEqualStrings("/w/a", within("/w/a", "/w/a"));
}
