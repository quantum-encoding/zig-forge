//! Saving and recovery on a file system that crashes: at every operation, with every
//! combination of what the disk may have kept, the last recorded text can be had again.

const std = @import("std");
const core = @import("core.zig");
const memfs = @import("memfs.zig");
const fs_mod = core.fs;
const save = core.save;
const journal = core.journal;
const Document = core.Document;
const Journal = journal.Journal;
const MemFs = memfs.MemFs;

const testing = std.testing;

const file = "/home/u/notes.txt";
const real = "/srv/real.txt";
const state = "/state";
const old_text = "first line\nsecond line\nthird\n";

const Scenario = struct {
    name: []const u8,
    /// Bytes added to the end, or, negative, taken off.
    grow: bool = true,
    link: bool = false,
    hard_links: u32 = 1,
    readonly_dir: bool = false,
    chown_denied: bool = false,
    foreign_owner: bool = false,
    busy: bool = false,
    new_file: bool = false,
    /// Texts too large to keep whole in the journal.
    large: bool = false,

    fn inPlace(s: Scenario) bool {
        return s.hard_links > 1 or s.readonly_dir or (s.foreign_owner and s.chown_denied) or s.busy;
    }

    fn target(s: Scenario) []const u8 {
        return if (s.link) real else file;
    }
};

const scenarios = [_]Scenario{
    .{ .name = "plain" },
    .{ .name = "shorter", .grow = false },
    .{ .name = "large", .large = true },
    .{ .name = "through a link", .link = true },
    .{ .name = "somebody else's file, as root", .foreign_owner = true },
    .{ .name = "new file", .new_file = true },
    .{ .name = "hard links", .hard_links = 2 },
    .{ .name = "hard links, shorter", .hard_links = 2, .grow = false },
    .{ .name = "hard links, large", .hard_links = 2, .large = true },
    .{ .name = "directory not writable", .readonly_dir = true },
    .{ .name = "owner cannot be kept", .foreign_owner = true, .chown_denied = true, .large = true },
    .{ .name = "mount point", .busy = true },
};

/// The texts the session goes through; the last is what is saved.
const Session = struct {
    /// Index of the newest text a finished flush recorded.
    recorded: usize = 0,
    saved: bool = false,
    texts: [4][]const u8 = undefined,
    result: ?save.Error = null,
    how: ?@FieldType(save.Result, "how") = null,
};

fn setUp(a: std.mem.Allocator, s: Scenario) !MemFs {
    var m: MemFs = .{ .a = a };
    if (!s.new_file) {
        _ = try m.put(s.target(), .{
            .data = old_text,
            .mode = 0o4751,
            .nlink = s.hard_links,
            .uid = if (s.foreign_owner) 33 else 1000,
            .attrs = "acl",
        });
        if (s.link) {
            _ = try m.put(file, .{ .kind = .link, .link = "../../home/u/second" });
            _ = try m.put("/home/u/../../home/u/second", .{ .kind = .link, .link = real });
        }
    }
    if (s.readonly_dir) m.readonly_dir = fs_mod.dirName(s.target());
    m.chown_denied = s.chown_denied;
    if (s.busy) m.busy = s.target();
    return m;
}

fn load(a: std.mem.Allocator, m: *MemFs, path: []const u8) !?struct { Document, fs_mod.Identity } {
    const f = m.fs();
    const h = f.open(path, .read, 0) catch return null;
    defer f.close(h) catch {};
    const bytes = try f.readAll(a, h, 1 << 20);
    var d = try Document.init(a, 1);
    try d.appendCopy(bytes);
    return .{ d, (try f.statHandle(h)).identity() };
}

fn newJournal(a: std.mem.Allocator, m: *MemFs, s: Scenario) !Journal {
    var j = try Journal.init(a, m.fs(), state, file, Journal.keyFor(file));
    if (s.large) j.embed_limit = 0;
    return j;
}

/// Open the file, edit, undo, save, edit again; the file system may stop at any point.
fn session(a: std.mem.Allocator, m: *MemFs, s: Scenario) !Session {
    var out: Session = .{};
    var identity: ?fs_mod.Identity = null;
    var d = try Document.init(a, 1);
    if (try load(a, m, file)) |l| {
        d = l[0];
        identity = l[1];
    }
    var j = try newJournal(a, m, s);
    j.setBase(.{ .size = d.len(), .hash = save.hashText(&d.text) });
    d.observer = j.observer();

    out.texts[0] = try d.text.dupeRange(a, 0, d.len());
    _ = try d.replace(0, 0, "typed ", .typing, .at(0), .at(6));
    out.texts[1] = try d.text.dupeRange(a, 0, d.len());
    if (s.grow) {
        _ = try d.replace(d.len(), 0, "a new last line\n", .other, .at(0), .at(0));
    } else {
        _ = try d.replace(6, d.len() - 10, "", .other, .at(0), .at(0));
    }
    out.texts[2] = try d.text.dupeRange(a, 0, d.len());
    // Back to the first edit, record, and forward again, record.
    _ = try d.undo();
    j.flush(&d);
    if (j.failure == null) out.recorded = 1;
    _ = try d.redo();
    j.flush(&d);
    if (j.failure == null) out.recorded = 2;

    const r = save.save(m.fs(), .{
        .path = file,
        .text = &d.text,
        .expect = identity,
        .nonce = 0x1234,
        .backup = j.backup(),
        .ctx = &j,
        .beforeCommit = struct {
            fn f(ctx: *anyopaque, hash: u64, size: u64) void {
                const jj: *Journal = @ptrCast(@alignCast(ctx));
                jj.noteSaving(hash, size);
            }
        }.f,
    }) catch |e| {
        out.result = e;
        out.texts[3] = out.texts[2];
        return out;
    };
    out.saved = true;
    out.how = r.how;
    d.markSaved();
    j.clear();
    j.setBase(.{ .size = d.len(), .hash = r.hash });

    // Undoing past the save: the journal has to hold what that changes.
    _ = try d.undo();
    out.texts[3] = try d.text.dupeRange(a, 0, d.len());
    j.flush(&d);
    if (j.failure == null) out.recorded = 3;
    return out;
}

fn indexOfText(s: *const Session, t: []const u8) ?usize {
    // The newest that is equal: text 3 repeats text 1.
    var i: usize = s.texts.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, s.texts[i], t)) return i;
    }
    return null;
}

test "a crash at every operation, whatever the disk kept: the recorded text is there" {
    var states: usize = 0;
    var points: usize = 0;
    var from_backup: usize = 0;
    for (scenarios) |s| {
        errdefer std.debug.print("scenario: {s}\n", .{s.name});
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var clean = try setUp(arena.allocator(), s);
        const whole = try session(arena.allocator(), &clean, s);
        try testing.expectEqual(@as(?save.Error, null), whole.result);
        try testing.expectEqual(3, whole.recorded);
        try testing.expectEqual(s.inPlace(), whole.how.? == .in_place);

        for (0..clean.ops + 1) |at| {
            points += 1;
            var arena2 = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena2.deinit();
            const a = arena2.allocator();
            var m = try setUp(a, s);
            m.crash_at = at;
            var ses = try session(a, &m, s);
            if (ses.result != null) ses.texts[3] = ses.texts[2];
            try testing.expect(m.undecided() <= 10);
            for (0..@as(usize, 1) << @intCast(m.undecided())) |kept| for (std.enums.values(memfs.Torn)) |torn| {
                errdefer std.debug.print("crash before operation {}, names kept {b}, data {t}\n", .{ at, kept, torn });
                states += 1;
                var after = try m.afterCrash(kept, torn);
                const loaded = try load(a, &after, file);
                const on_disk: []const u8 = if (loaded) |l| try l[0].text.dupeRange(a, 0, l[0].len()) else "";
                // Written in place, the file may be damaged; otherwise it is all old or all new.
                if (!s.inPlace()) {
                    try testing.expect(std.mem.eql(u8, on_disk, whole.texts[0]) or std.mem.eql(u8, on_disk, whole.texts[2]));
                    if (loaded != null and !s.new_file) {
                        const st = try after.fs().stat(file);
                        try testing.expectEqual(@as(u16, 0o4751), st.mode);
                        try testing.expectEqual(@as(u32, if (s.foreign_owner) 33 else 1000), st.uid);
                    }
                }
                // The next start.
                var j = try newJournal(a, &after, s);
                const found = try j.recover(if (loaded) |*l| &l[0] else null, if (loaded) |*l| save.hashText(&l[0].text) else 0, 1);
                var have = on_disk;
                if (found) |fd| {
                    try testing.expect(fd.how != .lost_base);
                    if (fd.how == .backup) from_backup += 1;
                    have = try fd.doc.?.text.dupeRange(a, 0, fd.doc.?.len());
                }
                const i = indexOfText(&whole, have) orelse {
                    std.debug.print("neither saved nor recovered: \"{s}\"\n", .{have});
                    return error.TextLost;
                };
                // Text 3 is text 1 again, after the save.
                const newest = if (i == 3 and ses.recorded < 3 and !ses.saved) 1 else i;
                if (newest < ses.recorded) {
                    std.debug.print("have text {}, recorded {}\n", .{ newest, ses.recorded });
                    return error.TextLost;
                }
            };
        }
    }
    // Exact, so that a scenario that stops being exercised is noticed.
    try testing.expectEqual(@as(usize, 343), points);
    try testing.expectEqual(@as(usize, 4752), states);
    try testing.expectEqual(@as(usize, 368), from_backup);
}

test "every operation failing in every way: the file is whole, or damaged with a good copy" {
    var runs: usize = 0;
    var damaged: usize = 0;
    for (scenarios) |s| for ([_]fs_mod.Error{ error.NoSpace, error.Io, error.AccessDenied, error.Busy }) |err| for ([_]bool{ false, true }) |on| {
        var at: usize = 0;
        while (true) : (at += 1) {
            errdefer std.debug.print("{s}: operation {} fails with {t}, later ones too: {}\n", .{ s.name, at, err, on });
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var m = try setUp(a, s);
            m.fail_at = at;
            m.fail_with = err;
            m.fail_on = on;
            const ses = try session(a, &m, s);
            if (m.ops <= at) break;
            runs += 1;
            m.fail_at = null;
            const now = m.content(s.target()) orelse "";
            const is_old = std.mem.eql(u8, now, ses.texts[0]);
            const is_new = std.mem.eql(u8, now, ses.texts[2]);
            if (ses.saved) {
                try testing.expect(is_new);
            } else if (ses.result.? == error.Damaged) {
                damaged += 1;
                var j = try newJournal(a, &m, s);
                // The editor that failed is gone, and its locks with it.
                for (m.inodes.items) |*n| n.lock = null;
                const found = (try j.recover(null, 0, 1)).?;
                try testing.expectEqual(.backup, found.how);
                try testing.expectEqualStrings(ses.texts[2], try found.doc.?.text.dupeRange(a, 0, found.doc.?.len()));
            } else {
                // A failure after the rename is not reported as one, so this is the old text.
                try testing.expect(is_old);
            }
            // Nothing of ours is left beside the file, unless removing it is what failed.
            if (!on) for (m.names.keys()) |k| {
                if (std.mem.indexOf(u8, k, ".zedit-") != null) {
                    var again = try setUp(a, s);
                    again.fail_at = at;
                    again.fail_with = err;
                    try testing.expect(s.inPlace());
                }
            };
        }
    };
    try testing.expectEqual(@as(usize, 2648), runs);
    try testing.expectEqual(@as(usize, 192), damaged);
}

test "refusals: directories, changed files, files that should not exist, no copy possible" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d = try Document.init(a, 1);
    try d.appendCopy("mine\n");
    var m: MemFs = .{ .a = a };
    _ = try m.put("/d", .{ .kind = .dir });
    _ = try m.put("/dev", .{ .kind = .other });
    _ = try m.put("/f", .{ .data = "theirs\n", .mtime = 5 });
    _ = try m.put("/linked", .{ .data = "theirs\n", .nlink = 2 });
    _ = try m.put("/loop", .{ .kind = .link, .link = "/loop" });
    const f = m.fs();
    try testing.expectError(error.NotRegular, save.save(f, .{ .path = "/d", .text = &d.text, .expect = null, .nonce = 1, .overwrite = true }));
    try testing.expectError(error.NotRegular, save.save(f, .{ .path = "/dev", .text = &d.text, .expect = null, .nonce = 1, .overwrite = true }));
    try testing.expectError(error.Loop, save.save(f, .{ .path = "/loop", .text = &d.text, .expect = null, .nonce = 1 }));
    try testing.expectError(error.ChangedOnDisk, save.save(f, .{ .path = "/f", .text = &d.text, .expect = null, .nonce = 1 }));
    var id = (try f.stat("/f")).identity();
    id.mtime_ns -= 1;
    try testing.expectError(error.ChangedOnDisk, save.save(f, .{ .path = "/f", .text = &d.text, .expect = id, .nonce = 1 }));
    try testing.expectError(error.NoSafeWay, save.save(f, .{ .path = "/linked", .text = &d.text, .expect = null, .nonce = 1, .overwrite = true }));
    try testing.expectEqualStrings("theirs\n", m.content("/linked").?);
    const r = try save.save(f, .{ .path = "/linked", .text = &d.text, .expect = null, .nonce = 1, .overwrite = true, .without_backup = true });
    try testing.expectEqual(.in_place, r.how);
    try testing.expectEqualStrings("mine\n", m.content("/linked").?);
    // Links are followed and stay links.
    _ = try m.put("/l", .{ .kind = .link, .link = "f" });
    _ = try save.save(f, .{ .path = "/l", .text = &d.text, .expect = (try f.stat("/f")).identity(), .nonce = 1 });
    try testing.expectEqualStrings("mine\n", m.content("/f").?);
    try testing.expectEqual(fs_mod.Kind.link, m.inodes.items[m.names.get("/l").?].kind);
}

test "somebody writing the file while we write ours is noticed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: MemFs = .{ .a = a };
    const ino = try m.put("/f", .{ .data = "one\n" });
    var d = try Document.init(a, 1);
    try d.appendCopy("two\n");
    const id = (try m.fs().stat("/f")).identity();
    // The write happens during ours: when attributes are copied.
    const Sneaky = struct {
        var mem: *MemFs = undefined;
        var node: u32 = 0;
        fn copyAttributes(_: *anyopaque, _: []const u8, _: fs_mod.Handle) fs_mod.Error!void {
            mem.inodes.items[node].data = "three\n";
            mem.inodes.items[node].mtime += 1;
        }
    };
    Sneaky.mem = &m;
    Sneaky.node = ino;
    var vt = m.fs().vtable.*;
    vt.copyAttributes = Sneaky.copyAttributes;
    try testing.expectError(error.ChangedOnDisk, save.save(.{ .ctx = &m, .vtable = &vt }, .{ .path = "/f", .text = &d.text, .expect = id, .nonce = 1 }));
    try testing.expectEqualStrings("three\n", m.content("/f").?);
    try testing.expectEqual(@as(usize, 1), m.names.count());
}

test "a second editor on the same file neither recovers nor disturbs the first one's journal" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: MemFs = .{ .a = a };
    _ = try m.put(file, .{ .data = "x" });
    var texts: [2]Document = undefined;
    var js: [2]Journal = undefined;
    for (&texts, &js, 0..) |*d, *j, i| {
        d.* = (try load(a, &m, file)).?[0];
        j.* = try newJournal(a, &m, .{ .name = "" });
        try testing.expect(try j.recover(d, save.hashText(&d.text), 1) == null);
        try testing.expectEqual(i == 1, j.in_use);
        d.observer = j.observer();
        _ = try d.replace(0, 0, if (i == 0) "first " else "second ", .other, .at(0), .at(0));
        j.flush(d);
        try testing.expectEqual(@as(?fs_mod.Error, null), j.failure);
    }
    try testing.expect(js[0].slot != js[1].slot);
    // Both die; both texts are found, one after the other.
    for (m.inodes.items) |*n| n.lock = null;
    var j = try newJournal(a, &m, .{ .name = "" });
    var f1 = (try j.recover(null, 0, 1)).?;
    try testing.expectEqualStrings("first x", try f1.doc.?.text.dupeRange(a, 0, f1.doc.?.len()));
    // Left for later: the next text goes elsewhere and this one is offered again.
    j.leaveFound();
    var d = try Document.init(a, 1);
    d.observer = j.observer();
    _ = try d.replace(0, 0, "third", .other, .at(0), .at(0));
    j.flush(&d);
    j.deinit();
    for (m.inodes.items) |*n| n.lock = null;
    j = try newJournal(a, &m, .{ .name = "" });
    f1 = (try j.recover(null, 0, 1)).?;
    try testing.expectEqualStrings("first x", try f1.doc.?.text.dupeRange(a, 0, f1.doc.?.len()));
    j.discardFound();
    j.deinit();
    j = try newJournal(a, &m, .{ .name = "" });
    f1 = (try j.recover(null, 0, 1)).?;
    try testing.expect(!std.mem.eql(u8, "first x", try f1.doc.?.text.dupeRange(a, 0, f1.doc.?.len())));
}

test "edits to a large file that has changed since are kept aside, not applied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: MemFs = .{ .a = a };
    _ = try m.put(file, .{ .data = "a large file" });
    const large: Scenario = .{ .name = "", .large = true };
    for (0..2) |round| {
        var d = (try load(a, &m, file)).?[0];
        var j = try newJournal(a, &m, large);
        j.setBase(.{ .size = d.len(), .hash = save.hashText(&d.text) });
        d.observer = j.observer();
        _ = try d.replace(0, 0, "edit", .other, .at(0), .at(0));
        j.flush(&d);
        for (m.inodes.items) |*n| n.lock = null;
        m.inodes.items[0].data = try std.fmt.allocPrint(a, "something else {}", .{round});
        var now = (try load(a, &m, file)).?[0];
        var again = try newJournal(a, &m, large);
        const found = (try again.recover(&now, save.hashText(&now.text), 1)).?;
        try testing.expectEqual(.lost_base, found.how);
        var buf: [fs_mod.max_path]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, m.content(again.lostPath(&buf)).?, "edit") != null);
        try testing.expectEqual(round, again.lost);
        try testing.expect(try again.recover(&now, save.hashText(&now.text), 1) == null);
    }
}

test "fuzz: damaged journals never crash the editor and never invent text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var m: MemFs = .{ .a = a };
    _ = try m.put(file, .{ .data = old_text });
    var d = (try load(a, &m, file)).?[0];
    var j = try newJournal(a, &m, .{ .name = "", .large = true });
    j.setBase(.{ .size = d.len(), .hash = save.hashText(&d.text) });
    d.observer = j.observer();
    var texts: std.ArrayListUnmanaged([]const u8) = .empty;
    try texts.append(a, old_text);
    for (0..30) |i| {
        _ = try d.replace(i, i % 3, "abc", .other, .at(0), .at(0));
        try texts.append(a, try d.text.dupeRange(a, 0, d.len()));
    }
    j.flush(&d);
    var it = m.names.iterator();
    const good = while (it.next()) |e| {
        if (std.mem.endsWith(u8, e.key_ptr.*, ".journal")) break m.inodes.items[e.value_ptr.*].data;
    } else unreachable;
    const base = (try load(a, &m, file)).?[0];
    const hash = save.hashText(&base.text);

    var prng = std.Random.DefaultPrng.init(31337);
    const rand = prng.random();
    var short: usize = 0;
    var loop = std.heap.ArenaAllocator.init(testing.allocator);
    defer loop.deinit();
    for (0..20_000) |i| {
        // Checked for leaks some of the time; the rest is quicker.
        const la = if (i < 300) testing.allocator else loop.allocator();
        defer _ = loop.reset(.retain_capacity);
        const bad = try la.dupe(u8, good);
        defer la.free(bad);
        var len = bad.len;
        if (i % 2 == 0) {
            len = rand.uintAtMost(usize, bad.len);
        } else for (0..1 + rand.uintLessThan(usize, 4)) |_| {
            bad[rand.uintLessThan(usize, bad.len)] = rand.int(u8);
        }
        var r = try journal.replay(la, bad[0..len], &base, hash, 1);
        switch (r) {
            .text => |*t| {
                defer t.deinit();
                const got = try t.text.dupeRange(la, 0, t.len());
                defer la.free(got);
                const known = for (texts.items) |x| {
                    if (std.mem.eql(u8, x, got)) break true;
                } else false;
                try testing.expect(known);
                if (!std.mem.eql(u8, got, texts.items[30])) short += 1;
            },
            // A record or header was hit before the first edit.
            .nothing, .lost_base => {},
        }
    }
    try testing.expect(short > 5000);
    // Records that are well formed but say impossible things.
    const Forge = struct {
        fn record(out: *std.ArrayListUnmanaged(u8), al: std.mem.Allocator, body: []const u8) !void {
            var h: [8]u8 = undefined;
            std.mem.writeInt(u32, h[0..4], @intCast(body.len), .little);
            std.mem.writeInt(u32, h[4..8], @truncate(save.Hash.hash(0, body)), .little);
            try out.appendSlice(al, &h);
            try out.appendSlice(al, body);
        }
    };
    for (0..20_000) |i| {
        const la = if (i < 300) testing.allocator else loop.allocator();
        defer _ = loop.reset(.retain_capacity);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(la);
        try out.appendSlice(la, good[0..16]);
        var body: [48]u8 = undefined;
        rand.bytes(&body);
        body[0] = 1;
        body[1] = 1;
        std.mem.writeInt(u32, body[19..23], rand.uintLessThan(u32, 40), .little);
        try Forge.record(&out, la, body[0 .. 23 + rand.uintLessThan(usize, 25)]);
        for (0..rand.uintLessThan(usize, 5)) |_| {
            rand.bytes(&body);
            body[0] = rand.uintLessThan(u8, 5);
            if (rand.boolean()) @memset(body[2..9], 0);
            if (rand.boolean()) @memset(body[10..17], 0);
            try Forge.record(&out, la, body[0 .. 1 + rand.uintLessThan(usize, 47)]);
        }
        var r = try journal.replay(la, out.items, &base, hash, 1);
        if (r == .text) r.text.deinit();
    }
}
