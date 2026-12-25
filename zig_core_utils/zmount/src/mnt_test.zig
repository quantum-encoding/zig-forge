//! Tests of mnt.zig. The first blocks of file systems are made by the usual tools
//! (test/images.sh); what is in them is from blkid. Lists of mounts are from a Linux system,
//! with what mount(8) of util-linux 2.42.4 printed for them.

const std = @import("std");
const mnt = @import("mnt.zig");
const ms = mnt.ms;
const t = std.testing;

fn parse(a: std.mem.Allocator, s: []const u8) !mnt.Options {
    return mnt.Options.parse(a, s);
}

test "options" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const o = try parse(a, "rw,noatime,errors=remount-ro,,nosuid,data=\"a,b\",x-systemd.automount,nofail,_netdev,comment=hi");
    try t.expectEqual(ms.noatime | ms.nosuid, o.set);
    try t.expectEqualStrings("errors=remount-ro,data=\"a,b\"", o.data);
    try t.expect(o.nofail and o.netdev and !o.noauto and o.unsupported == null);
    try t.expectEqual(0, (try parse(a, "context=\"a,ro,b\"")).set);
    // The last word counts.
    try t.expectEqual(0, (try parse(a, "ro,rw")).set);
    try t.expectEqual(ms.rdonly, (try parse(a, "rw,ro")).set);
    try t.expectEqual(ms.relatime, (try parse(a, "noatime,relatime")).set);
    try t.expectEqual(ms.nosuid | ms.nodev | ms.noexec, (try parse(a, "user")).set);
    try t.expectEqual(ms.nosuid | ms.nodev, (try parse(a, "user,exec")).set);
    try t.expectEqual(ms.nosuid | ms.nodev, (try parse(a, "owner")).set);
    try t.expectEqual(0o711, (try parse(a, "X-mount.mkdir=711")).mkdir.?);
    try t.expectError(error.BadMode, parse(a, "X-mount.mkdir=9"));
    for ([_][]const u8{ "loop", "loop=/dev/loop0", "offset=512", "X-mount.idmap=b:0:1:1", "verity.roothash=1" }) |s| try t.expectEqualStrings(s, (try parse(a, s)).unsupported.?);
    const p = try parse(a, "private,rshared,bind");
    try t.expectEqualSlices(u32, &.{ ms.private, ms.shared | ms.rec }, p.propagation[0..p.changes]);
    try t.expectError(error.TooManyChanges, parse(a, "shared,shared,shared,shared,shared,shared,shared,shared,shared"));
    // Restrictions stay when something else changes.
    try t.expectEqual(ms.nosuid | ms.rdonly | ms.relatime, (try parse(a, "remount,ro")).over(ms.nosuid | ms.relatime) & ms.per_mount);
    try t.expectEqual(ms.nosuid | ms.noatime, (try parse(a, "noatime,rw")).over(ms.nosuid | ms.relatime | ms.rdonly));
}

test "fstab" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: mnt.Fstab = .init("# x\n\n/dev/a\\040b\t/m\\134n  ext4 ro,noatime 1 2\none two\nproc /proc proc\r\nx /y z o 1 q\nLABEL=\\011 none swap sw 0 0");
    const x = (try f.next(a)).?;
    try t.expectEqualStrings("/dev/a b", x.source);
    try t.expectEqualStrings("/m\\n", x.target);
    try t.expectEqual(2, x.pass);
    try t.expectError(error.BadLine, f.next(a));
    try t.expectEqual(4, f.number);
    try t.expectEqualStrings("defaults", (try f.next(a)).?.options);
    try t.expectError(error.BadLine, f.next(a));
    const s = (try f.next(a)).?;
    try t.expect(s.isSwap());
    try t.expectEqualStrings("LABEL=\t", s.source);
    try t.expectEqual(null, try f.next(a));
    // A NUL would cut the path short in a system call.
    try t.expectEqualStrings("a\\000b", try mnt.unescape(a, "a\\000b"));
    try t.expectEqualStrings("\\04", try mnt.unescape(a, "\\04"));
}

test "lists of mounts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "45 1 259:3 / / rw,noatime shared:1 - ext4 /dev/nvme1n1p2 rw", "rw,noatime" },
        .{ "46 42 0:29 / /dev/shm rw,nosuid,nodev shared:3 - tmpfs tmpfs rw,inode64,huge=advise,usrquota", "rw,nosuid,nodev,inode64,huge=advise,usrquota" },
        .{ "99 45 0:51 / /m/c ro,nosuid,relatime - tmpfs x rw,size=1024k,mode=700", "ro,nosuid,relatime,size=1024k,mode=700" },
        .{ "99 45 0:51 / /m/c rw,relatime - ext4 x ro", "ro,relatime" },
    };
    for (cases) |c| {
        const m = (try mnt.parseMountinfo(a, c[0])).?;
        var w: std.Io.Writer.Allocating = .init(a);
        try m.writeOptions(&w.writer);
        try t.expectEqualStrings(c[1], w.written());
    }
    const m = (try mnt.parseMountinfo(a, "7 6 8:1 /sub\\040dir /a\\134b ro,nosuid,noexec master:3 propagate_from:2 - ext4 /dev/sda1 rw")).?;
    try t.expectEqual(8 << 32 | 1, m.dev.?);
    try t.expectEqualStrings("/sub dir", m.root);
    try t.expectEqualStrings("/a\\b", m.target);
    try t.expectEqual(ms.rdonly | ms.nosuid | ms.noexec | ms.strictatime, m.flags());
    const p = (try mnt.parseMounts(a, "tmpfs /tmp\\040x tmpfs rw,nosuid,mode=1777 0 0")).?;
    try t.expectEqualStrings("/tmp x", p.target);
    for ([_][]const u8{ "", "1 2", "1 2 3 4 5 6 - ", "a 2 3:4 / / rw - x y z", "1 2 3 / / rw - x y z" }) |s| try t.expectEqual(null, try mnt.parseMountinfo(a, s));
    try t.expectEqual(null, try mnt.parseMounts(a, "a b c"));
}

test "choice by type and options" {
    // From mount(8): "-t nomsdos,smbfs", "-O no_netdev".
    try t.expect(!mnt.typeMatches("smbfs", "nomsdos,smbfs"));
    try t.expect(mnt.typeMatches("ext4", "nomsdos,smbfs"));
    try t.expect(mnt.typeMatches("ext4", "ext3,ext4"));
    try t.expect(!mnt.typeMatches("ext2", "ext3,ext4"));
    try t.expect(!mnt.typeMatches("none", "nonone"));
    try t.expect(mnt.typeMatches("fuse.sshfs", "fuse"));
    try t.expect(!mnt.typeMatches("fuseblk", "fuse"));
    try t.expect(mnt.optionsMatch("rw,noatime", "no_netdev"));
    try t.expect(!mnt.optionsMatch("rw,_netdev", "no_netdev"));
    try t.expect(mnt.optionsMatch("rw,_netdev,uid=5", "uid,_netdev"));
    try t.expect(mnt.optionsMatch("rw,noatime", "+noatime"));
}

test "file systems by their first blocks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "ext2", "ext3", "ext4", "exfat", "squashfs", "iso9660", "fat16", "journal" };
    const files = [_][]const u8{ @embedFile("testdata/ext2.gz"), @embedFile("testdata/ext3.gz"), @embedFile("testdata/ext4.gz"), @embedFile("testdata/exfat.gz"), @embedFile("testdata/squashfs.gz"), @embedFile("testdata/iso9660.gz"), @embedFile("testdata/fat16.gz"), @embedFile("testdata/journal.gz") };
    var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/blkid.txt"), '\n');
    for (names, files) |name, file| {
        errdefer std.debug.print("in {s}\n", .{name});
        var in: std.Io.Reader = .fixed(file);
        var d: std.compress.flate.Decompress = .init(&in, .gzip, try a.alloc(u8, std.compress.flate.max_window_len));
        const b = try d.reader.allocRemaining(a, .limited(1 << 20));
        var want = std.mem.splitScalar(u8, lines.next().?, '\t');
        try t.expectEqualStrings(name, want.next().?);
        const kind = want.next().?;
        const f = mnt.probe(b);
        if (std.mem.eql(u8, name, "journal")) {
            try t.expect(f == null);
        } else {
            try t.expectEqualStrings(kind, f.?.kind);
            const uuid = want.next().?;
            const label = want.next().?;
            // Of these only the kind is told.
            if (std.mem.eql(u8, name, "iso9660")) continue;
            try t.expectEqualStrings(uuid, f.?.uuidText());
            if (!std.mem.eql(u8, name, "exfat")) try t.expectEqualStrings(label, f.?.labelText());
        }
        for (0..b.len / 7) |n| _ = mnt.probe(b[0 .. n * 7]);
    }
    try t.expect(mnt.probe("") == null);
    // FAT32 keeps these elsewhere: offsets 67, 71 and 82 of Microsoft's fatgen103.
    var b: [512]u8 = @splat(0);
    b[510..512].* = "\x55\xaa".*;
    b[67..90].* = "\xef\xbe\xad\xdeNO NAME    FAT32   ".*;
    const f = mnt.probe(&b).?;
    try t.expectEqualStrings("DEAD-BEEF", f.uuidText());
    try t.expectEqualStrings("", f.labelText());
}

test "fuzz" {
    const F = struct {
        fn one(_: void, s: *t.Smith) !void {
            var b: [400]u8 = undefined;
            try all(b[0..s.slice(&b)]);
        }
        fn all(x: []const u8) !void {
            var room: [16384]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&room);
            const a = fixed.allocator();
            _ = mnt.Options.parse(a, x) catch {};
            fixed.reset();
            var f: mnt.Fstab = .init(x);
            for (0..x.len + 2) |_| _ = (f.next(a) catch continue) orelse break;
            fixed.reset();
            if (mnt.parseMountinfo(a, x) catch null) |m| {
                var none: std.Io.Writer.Discarding = .init(&.{});
                try m.writeOptions(&none.writer);
                _ = m.flags();
            }
            _ = mnt.optionsMatch(x, x);
            _ = mnt.typeMatches(x, x);
        }
    };
    try t.fuzz({}, F.one, .{ .corpus = &.{ "a /b c d 0 0", "1 2 3:4 / / rw - x y z", "ro,no,+,x-mount.mkdir=1" } });
    var prng: std.Random.DefaultPrng = .init(2);
    const alphabet = "abno/ \t\n\\0134-:,=\"#+x";
    for (0..20000) |_| {
        var b: [40]u8 = undefined;
        for (&b) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        try F.all(&b);
    }
}
