//! zdelta: make, apply and describe patches between two versions of a file, and merge
//! what became of one text in two places.
//!
//! A result gets its name only when it is complete and its hash is right.

const std = @import("std");
const Io = std.Io;
const delta = @import("delta");

const usage =
    \\usage: zdelta diff [-LEVEL] OLD NEW PATCH
    \\       zdelta apply [--sha256 HASH] [--max-size BYTES] OLD PATCH NEW
    \\       zdelta info PATCH
    \\       zdelta merge [OPTION]... OURS BASE THEIRS
    \\
    \\apply takes the patches of bsdiff 4 as well. PATCH may be - for apply, unless it
    \\is one of those. LEVEL is 1 to 22, and 19 without it. BYTES is 64 GiB without it.
    \\
    \\merge writes to OURS, as git merge-file does, and exits with the number of conflicts:
    \\  -p                     write to standard output instead
    \\  -q                     say nothing about conflicts
    \\  --diff3, --zdiff3      show the base in conflicts as well
    \\  --ours, --theirs, --union
    \\                         take one side or both instead of a conflict
    \\  --marker-size=N        7 without it
    \\  -L LABEL               up to three times: for OURS, BASE and THEIRS
    \\
;

const Failed = error{Failed};

fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("zdelta: " ++ fmt ++ "\n", args);
}

fn fail(comptime fmt: []const u8, args: anytype) Failed {
    say(fmt, args);
    return error.Failed;
}

fn reason(e: anyerror) []const u8 {
    return switch (e) {
        error.NotPatch => "not a patch of zdelta or bsdiff 4",
        error.Corrupt => "the patch is damaged",
        error.Truncated => "the patch ends too early",
        error.Trailing => "there is something behind the end of the patch",
        error.WrongSource => "the patch is not for this old file",
        error.Unexpected => "the patch does not make the file with this hash",
        error.TooLarge => "too large",
        error.WindowTooLarge => "the patch needs too much memory",
        error.WrongResult => "the result does not have the right hash",
        error.ReadFailed => "a file could not be read",
        error.Unsupported => "the patch has a block of bzip2 before 0.9.5",
        error.OutOfMemory => "out of memory",
        error.FileNotFound => "no such file or directory",
        error.AccessDenied => "permission denied",
        error.IsDir => "is a directory",
        error.TooManyLines => "too many lines",
        else => @errorName(e),
    };
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const rest = try init.arena.allocator().alloc([]const u8, args.len);
    for (rest, args) |*r, a| r.* = a;
    const app: App = .{ .gpa = init.gpa, .io = init.io };
    return app.run(rest[@min(1, rest.len)..]) catch |e| switch (e) {
        error.Failed => 1,
        error.Usage => {
            std.debug.print("{s}", .{usage});
            return 2;
        },
        else => {
            say("{s}", .{reason(e)});
            return 1;
        },
    };
}

const File = struct {
    io: Io,
    file: Io.File,
    size: u64,

    fn read(ctx: *anyopaque, at: u64, out: []u8) delta.Source.Error!void {
        const f: *File = @ptrCast(@alignCast(ctx));
        const n = f.file.readPositionalAll(f.io, out, at) catch return error.ReadFailed;
        if (n != out.len) return error.ReadFailed;
    }

    fn source(f: *File) delta.Source {
        return .{ .ctx = f, .size = f.size, .readFn = read };
    }

    fn close(f: *File) void {
        f.file.close(f.io);
    }
};

const App = struct {
    gpa: std.mem.Allocator,
    io: Io,

    fn run(app: App, args: []const []const u8) !u8 {
        if (args.len == 0) return error.Usage;
        const rest = args[1..];
        if (std.mem.eql(u8, args[0], "diff")) return app.diff(rest);
        if (std.mem.eql(u8, args[0], "apply")) return app.apply(rest);
        if (std.mem.eql(u8, args[0], "info")) return app.info(rest);
        if (std.mem.eql(u8, args[0], "merge")) return app.merge(rest);
        if (std.mem.eql(u8, args[0], "--help")) {
            try Io.File.stdout().writeStreamingAll(app.io, usage);
            return 0;
        }
        return error.Usage;
    }

    fn open(app: App, path: []const u8) !File {
        const f = Io.Dir.cwd().openFile(app.io, path, .{}) catch |e| return fail("{s}: {s}", .{ path, reason(e) });
        errdefer f.close(app.io);
        const s = f.stat(app.io) catch |e| return fail("{s}: {s}", .{ path, reason(e) });
        if (s.kind != .file) return fail("{s}: not a regular file", .{path});
        return .{ .io = app.io, .file = f, .size = s.size };
    }

    fn load(app: App, path: []const u8) ![]u8 {
        var f = try app.open(path);
        defer f.close();
        const b = try app.gpa.alloc(u8, std.math.cast(usize, f.size) orelse return error.OutOfMemory);
        errdefer app.gpa.free(b);
        f.source().read(0, b) catch |e| return fail("{s}: {s}", .{ path, reason(e) });
        return b;
    }

    fn create(app: App, path: []const u8) !Io.File.Atomic {
        return Io.Dir.cwd().createFileAtomic(app.io, path, .{ .replace = true }) catch |e| return fail("{s}: {s}", .{ path, reason(e) });
    }

    fn keep(app: App, a: *Io.File.Atomic, path: []const u8) !void {
        a.file.sync(app.io) catch |e| return fail("{s}: {s}", .{ path, reason(e) });
        a.replace(app.io) catch |e| return fail("{s}: {s}", .{ path, reason(e) });
    }

    fn diff(app: App, args: []const []const u8) !u8 {
        var o: delta.DiffOptions = .{};
        var files = args;
        if (files.len > 0 and files[0].len > 1 and files[0][0] == '-') {
            o.level = std.fmt.parseInt(u5, files[0][1..], 10) catch return error.Usage;
            if (o.level < 1 or o.level > 22) return error.Usage;
            files = files[1..];
        }
        if (files.len != 3) return error.Usage;
        const old = try app.load(files[0]);
        defer app.gpa.free(old);
        const new = try app.load(files[1]);
        defer app.gpa.free(new);
        const patch = try delta.diff(app.gpa, old, new, o);
        defer app.gpa.free(patch);

        // A patch that does not work must not get out.
        const source: []const u8 = old;
        var a: delta.Applier = try .init(app.gpa, .of(&source), .{});
        defer a.deinit();
        const buf = try app.gpa.alloc(u8, 1 << 16);
        defer app.gpa.free(buf);
        var from: usize = 0;
        while (true) {
            const s = try a.apply(patch[from..], buf);
            from += s.in;
            if (s.done) break;
            if (s.in == 0 and s.out == 0) try a.finish();
        }

        var f = try app.create(files[2]);
        defer f.deinit(app.io);
        f.file.writeStreamingAll(app.io, patch) catch |e| return fail("{s}: {s}", .{ files[2], reason(e) });
        try app.keep(&f, files[2]);
        return 0;
    }

    fn apply(app: App, args: []const []const u8) !u8 {
        var files = args;
        var hash: ?delta.format.Hash = null;
        var max: u64 = 64 << 30;
        while (files.len > 1) : (files = files[2..]) {
            if (std.mem.eql(u8, files[0], "--sha256")) {
                var h: delta.format.Hash = undefined;
                if (files[1].len != 64) return error.Usage;
                _ = std.fmt.hexToBytes(&h, files[1]) catch return error.Usage;
                hash = h;
            } else if (std.mem.eql(u8, files[0], "--max-size")) {
                max = std.fmt.parseInt(u64, files[1], 10) catch return error.Usage;
            } else break;
        }
        if (files.len != 3) return error.Usage;
        var old = try app.open(files[0]);
        defer old.close();
        const dash = std.mem.eql(u8, files[1], "-");
        var patch: File = if (dash) .{ .io = app.io, .file = .stdin(), .size = 0 } else try app.open(files[1]);
        defer if (!dash) patch.close();

        var first: [8]u8 = undefined;
        if (!dash and patch.size >= 8) {
            try patch.source().read(0, &first);
            if (std.mem.eql(u8, &first, delta.Bsdiff.magic)) return app.bspatch(&old, &patch, hash, max, files[2]);
        }

        const buf = try app.gpa.alloc(u8, 2 << 16);
        defer app.gpa.free(buf);
        const in = buf[0 .. 1 << 16];
        const out = buf[1 << 16 ..];
        // The size is not known here, so the hash is compared with the header's.
        var have: usize = 0;
        while (have < delta.format.header_len) {
            const n = app.more(&patch, in[have..]) catch |e| return fail("{s}: {s}", .{ files[1], reason(e) });
            if (n == 0) break;
            have += n;
        }
        const need = delta.format.header_len;
        if (have < need) return if (std.mem.startsWith(u8, in[0..have], delta.format.magic)) error.Truncated else error.NotPatch;
        const h = try delta.format.Header.read(in[0..need]);
        if (h.result_size > max) return tooLarge(h.result_size, max);
        var a: delta.Applier = try .init(app.gpa, old.source(), .{ .result_max = max, .expected = .{ .size = h.result_size, .hash = hash orelse h.result_hash } });
        defer a.deinit();

        var f: ?Io.File.Atomic = null;
        defer if (f) |*x| x.deinit(app.io);
        var from: usize = 0;
        while (true) {
            const s = try a.apply(in[from..have], out);
            from += s.in;
            // The source was found right by now.
            if (f == null) f = try app.create(files[2]);
            f.?.file.writeStreamingAll(app.io, out[0..s.out]) catch |e| return fail("{s}: {s}", .{ files[2], reason(e) });
            if (from < have or s.out == out.len) continue;
            have = app.more(&patch, in) catch |e| return fail("{s}: {s}", .{ files[1], reason(e) });
            from = 0;
            if (have > 0) continue;
            if (s.done) break;
            try a.finish();
            break;
        }
        try app.keep(&f.?, files[2]);
        return 0;
    }

    fn tooLarge(size: u64, max: u64) Failed {
        return fail("the patch makes a file of {d} bytes, and --max-size is {d}", .{ size, max });
    }

    fn more(app: App, f: *File, b: []u8) !usize {
        return f.file.readStreaming(app.io, &.{b}) catch |e| switch (e) {
            error.EndOfStream => 0,
            else => e,
        };
    }

    fn bspatch(app: App, old: *File, patch: *File, hash: ?delta.format.Hash, max: u64, to: []const u8) !u8 {
        var head: [32]u8 = undefined;
        if (patch.size < head.len) return error.Truncated;
        try patch.source().read(0, &head);
        const size = std.mem.readInt(u64, head[24..32], .little);
        if (size > max) return tooLarge(size, max);
        var b: delta.Bsdiff = try .init(app.gpa, old.source(), patch.source(), .{ .result_max = max, .expected = if (hash) |h| .{ .size = size, .hash = h } else null });
        defer b.deinit();
        const out = try app.gpa.alloc(u8, 1 << 16);
        defer app.gpa.free(out);
        var f = try app.create(to);
        defer f.deinit(app.io);
        while (true) {
            const s = try b.read(out);
            f.file.writeStreamingAll(app.io, out[0..s.out]) catch |e| return fail("{s}: {s}", .{ to, reason(e) });
            if (s.done) break;
        }
        try app.keep(&f, to);
        if (hash == null) say("nothing says whether this result is right: bsdiff's patches have no hashes. Use --sha256", .{});
        return 0;
    }

    fn info(app: App, args: []const []const u8) !u8 {
        if (args.len != 1) return error.Usage;
        var f = try app.open(args[0]);
        defer f.close();
        var b: [delta.format.header_len]u8 = undefined;
        const n: usize = @intCast(@min(f.size, b.len));
        try f.source().read(0, b[0..n]);
        var text: [600]u8 = undefined;
        const line = if (std.mem.startsWith(u8, b[0..n], delta.Bsdiff.magic)) blk: {
            if (n < 32) return error.Truncated;
            break :blk try std.fmt.bufPrint(&text, "format  bsdiff 4\npatch   {d} bytes\nnew     {d} bytes\n", .{ f.size, std.mem.readInt(u64, b[24..32], .little) });
        } else blk: {
            if (n < b.len) return if (std.mem.startsWith(u8, b[0..n], delta.format.magic)) error.Truncated else error.NotPatch;
            const h = try delta.format.Header.read(&b);
            break :blk try std.fmt.bufPrint(&text, "format  zdelta 1\npatch   {d} bytes\nold     {d} bytes, sha256 {x}\nnew     {d} bytes, sha256 {x}\n", .{ f.size, h.source_size, &h.source_hash, h.result_size, &h.result_hash });
        };
        try Io.File.stdout().writeStreamingAll(app.io, line);
        return 0;
    }

    fn merge(app: App, args: []const []const u8) !u8 {
        var o: delta.text.Options = .{};
        var labels: [3]?[]const u8 = @splat(null);
        var given: usize = 0;
        var files: [3][]const u8 = undefined;
        var count: usize = 0;
        var print = false;
        var quiet = false;
        var only_files = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            if (only_files or a.len < 2 or a[0] != '-') {
                if (count == 3) return error.Usage;
                files[count] = a;
                count += 1;
            } else if (std.mem.eql(u8, a, "--")) {
                only_files = true;
            } else if (std.mem.eql(u8, a, "-p")) {
                print = true;
            } else if (std.mem.eql(u8, a, "-q")) {
                quiet = true;
            } else if (std.mem.eql(u8, a, "--diff3")) {
                o.style = .diff3;
            } else if (std.mem.eql(u8, a, "--zdiff3")) {
                o.style = .zdiff3;
            } else if (std.mem.eql(u8, a, "--ours")) {
                o.favor = .ours;
            } else if (std.mem.eql(u8, a, "--theirs")) {
                o.favor = .theirs;
            } else if (std.mem.eql(u8, a, "--union")) {
                o.favor = .both;
            } else if (std.mem.startsWith(u8, a, "--marker-size=")) {
                o.marker_size = std.fmt.parseInt(u16, a["--marker-size=".len..], 10) catch return error.Usage;
                if (o.marker_size == 0) return error.Usage;
            } else if (std.mem.eql(u8, a, "-L")) {
                i += 1;
                if (i == args.len or given == 3) return error.Usage;
                labels[given] = args[i];
                given += 1;
            } else return error.Usage;
        }
        if (count != 3) return error.Usage;
        o.ours = labels[0] orelse files[0];
        o.base = labels[1] orelse files[1];
        o.theirs = labels[2] orelse files[2];
        app.io.random(std.mem.asBytes(&o.seed));

        var texts: [3][]u8 = undefined;
        var loaded: usize = 0;
        defer for (texts[0..loaded]) |t| app.gpa.free(t);
        for (files, &texts) |f, *t| {
            t.* = app.load(f) catch |e| {
                if (e != error.Failed) say("{s}", .{reason(e)});
                return 255;
            };
            loaded += 1;
            if (delta.text.isBinary(t.*)) {
                say("{s}: a binary file cannot be merged", .{f});
                return 255;
            }
        }
        var r = delta.text.merge(app.gpa, texts[1], texts[0], texts[2], o) catch |e| {
            say("{s}", .{reason(e)});
            return 255;
        };
        defer r.deinit(app.gpa);
        app.put(if (print) null else files[0], r.text) catch return 255;
        if (r.conflicts > 0 and !quiet) say("{s}: {d} conflicts", .{ files[0], r.conflicts });
        return @intCast(@min(r.conflicts, 127));
    }

    /// Replace a file, which keeps its permissions, or write to standard output.
    fn put(app: App, path: ?[]const u8, b: []const u8) !void {
        const p = path orelse return Io.File.stdout().writeStreamingAll(app.io, b) catch |e| return fail("standard output: {s}", .{reason(e)});
        const s = Io.Dir.cwd().statFile(app.io, p, .{}) catch |e| return fail("{s}: {s}", .{ p, reason(e) });
        var f = Io.Dir.cwd().createFileAtomic(app.io, p, .{ .replace = true, .permissions = s.permissions }) catch |e| return fail("{s}: {s}", .{ p, reason(e) });
        defer f.deinit(app.io);
        f.file.writeStreamingAll(app.io, b) catch |e| return fail("{s}: {s}", .{ p, reason(e) });
        try app.keep(&f, p);
    }
};
