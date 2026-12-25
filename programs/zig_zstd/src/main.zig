//! zzstd, and by their names zunzstd and zzstdcat: files in and out of Zstandard, and out
//! of .xz, with the options, messages and exit statuses of zstd 1.5.7.
//!
//! What is written to a file gets its name only when it is complete, so a failure leaves
//! neither half a file nor a file that was there before damaged.

const std = @import("std");
const Io = std.Io;
const zstd = @import("zstd");
const console = @import("cli/console.zig");
const list = @import("cli/list.zig");
const original = @import("cli/original.zig");
const Options = @import("cli/options.zig");
const Size = console.Size;
const name = console.name;
const say = console.say;
const reason = console.reason;

const dictionary_max = 32 << 20;
const patch_max = 1 << 31;

/// The file at hand cannot be processed, and that was said.
const Failed = error{Failed};

fn fail(comptime fmt: []const u8, args: anytype) Failed {
    console.clearProgress();
    say(1, fmt, args);
    return error.Failed;
}

pub fn main(init: std.process.Init) !u8 {
    console.io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const slices = try arena.alloc([]const u8, args.len);
    for (slices, args) |*s, a| s.* = a;
    var o: Options = .{};
    switch (try o.parse(arena, slices, init.environ_map.get("ZSTD_CLEVEL"))) {
        .exit => |status| return status,
        .go_on => {},
    }
    say(3, Options.welcome, .{});
    var app: App = .{ .gpa = init.gpa, .arena = arena, .io = init.io, .o = &o };
    defer app.deinit();
    return app.run() catch |e| switch (e) {
        error.Failed => 1,
        error.Fatal => app.status,
        else => {
            say(1, "zstd: {s} \n", .{reason(e)});
            return 1;
        },
    };
}

const App = struct {
    /// Of `error.Fatal`, after which there is nothing more to do.
    status: u8 = 1,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: Io,
    o: *Options,
    encoder: ?zstd.Encoder = null,
    decoder: ?zstd.Decoder = null,
    xz: ?zstd.Xz = null,
    dictionary: ?zstd.Dictionary = null,
    dictionaries: [1]*const zstd.Dictionary = undefined,
    dictionary_file: ?Io.File.Stat = null,
    in: []u8 = &.{},
    out: []u8 = &.{},
    files: []const []const u8 = &.{},
    memory: u64 = 0,
    stdin_is_input: bool = false,
    total_in: u64 = 0,
    total_out: u64 = 0,
    done: usize = 0,

    fn fatal(app: *App, status: u8, comptime fmt: []const u8, args: anytype) error{Fatal} {
        console.clearProgress();
        say(1, "zstd: error {d} : " ++ fmt ++ " \n", .{status} ++ args);
        app.status = status;
        return error.Fatal;
    }

    fn deinit(app: *App) void {
        if (app.encoder) |*e| e.deinit();
        if (app.decoder) |*d| d.deinit();
        if (app.xz) |*x| x.deinit();
        if (app.dictionary) |*d| if (app.o.patch_from == null) d.deinit(app.gpa);
        app.gpa.free(app.in);
        app.gpa.free(app.out);
    }

    fn run(app: *App) !u8 {
        const o = app.o;
        const stdin: Io.File = .stdin();
        const stdout: Io.File = .stdout();
        const named = o.files.items.len > 0 or o.lists.items.len > 0;
        for (o.lists.items) |l| try app.readList(l);
        if (!o.follow_links) try app.dropLinks();
        if (named and o.files.items.len == 0) return 1;
        if (o.recursive) {
            try app.expand();
            if (named and o.files.items.len == 0) {
                say(1, "please provide correct input file(s) or non-empty directories -- ignored \n", .{});
                return 0;
            }
        }
        if (o.operation == .list) return list.run(app.io, o.files.items);

        if (o.files.items.len == 0) try o.files.append(app.arena, "-");
        app.files = o.files.items;
        for (app.files) |f| {
            if (std.mem.eql(u8, f, "-")) app.stdin_is_input = true;
        }
        if (o.operation == .check) {
            o.output = null;
            o.directory = null;
            o.mirror = null;
            o.remove = false;
        } else if (app.files.len == 1 and app.stdin_is_input and o.output == null) o.output = "-";
        if (app.stdin_is_input and !o.force and try stdin.isTty(app.io)) {
            return fail("stdin is a console, aborting\n", .{});
        }
        const to_stdout = isDash(o.output);
        if (to_stdout and app.stdin_is_input and !o.force_stdout and o.operation == .compress and try stdout.isTty(app.io)) {
            return fail("stdout is a console, aborting\n", .{});
        }
        const top: i32 = if (o.ultra) 22 else 19;
        if (o.level > top) {
            say(2, "Warning : compression level higher than max, reduced to {d} \n", .{top});
            o.level = top;
        }
        if (o.dictionary != null and o.patch_from != null) {
            return fail("error : can't use -D and --patch-from=# at the same time \n", .{});
        }
        if (o.patch_from != null and app.files.len > 1) {
            return fail("error : can't use --patch-from=# on multiple files \n", .{});
        }
        if (to_stdout and console.level == 2) console.level = 1;
        if (to_stdout) o.remove = false;
        console.progress = o.progress orelse try Io.File.stderr().isTty(app.io);

        app.memory = if (o.memory > 0) o.memory else @as(u64, 1) << @intCast(@min(o.window_log orelse 27, 31));
        if (o.window_log) |w| if (o.operation == .compress and w != 0 and (w < 10 or w > 31)) {
            return fail("zstd: window log {d} is not between 10 and 31 \n", .{w});
        };
        if (o.patch_from orelse o.dictionary) |path| try app.readDictionary(path);
        catchSignals();
        app.in = try app.gpa.alloc(u8, 1 << 17);
        app.out = try app.gpa.alloc(u8, 1 << 18);
        return app.each();
    }

    fn each(app: *App) !u8 {
        const o = app.o;
        const packing = o.operation == .compress;
        var status: u8 = 0;
        if (o.output) |path| {
            if (app.files.len > 1) {
                const stdout = isDash(path);
                if (stdout) {
                    say(2, "zstd: WARNING: all input files will be processed and concatenated into stdout. \n", .{});
                } else say(2, "zstd: WARNING: all input files will be processed and concatenated into a single output file: {f} \n", .{name(path)});
                say(2, "The concatenated output CANNOT regenerate original file names nor directory structure. \n", .{});
                if (o.remove) {
                    say(2, "Since it's a destructive operation, input files will not be removed. \n", .{});
                    o.remove = false;
                }
                if (!stdout and !o.force) {
                    if (console.level <= 1) {
                        say(1, "Concatenating multiple processed inputs into a single output loses file metadata. \n", .{});
                        say(1, "Aborting. \n", .{});
                        return 1;
                    }
                    if (!console.confirm("Proceed? (y/n): ", "Aborting...", app.stdin_is_input)) return 1;
                }
            }
            if (app.files.len == 1) {
                app.one(app.files[0], path) catch |e| {
                    status = try failure(e);
                };
            } else {
                var t: Target = undefined;
                try app.open(&t, path, null);
                defer t.deinit(app.io);
                for (app.files) |f| {
                    const before = if (t == .file) t.file.at else 0;
                    app.into(f, path, &t) catch |e| {
                        status = try failure(e);
                        // No part of what failed stays.
                        if (t == .file) try t.file.cut(app.io, before);
                    };
                }
                try t.commit(app, null, null);
            }
        } else for (app.files) |f| {
            const to = if (o.operation == .check) f else app.nameFor(f) catch |e| {
                status = try failure(e);
                continue;
            };
            app.one(f, to) catch |e| {
                status = try failure(e);
            };
        }
        if (app.done >= 1 and app.files.len > 1) {
            console.clearProgress();
            const in = Size.of(app.total_in).in(6, 4);
            const out = Size.of(app.total_out).in(6, 4);
            if (!packing) {
                say(2, "{d} files decompressed : {d:>6} bytes total \n", .{ app.done, app.total_out });
            } else if (app.total_in == 0) {
                say(2, "{d:>3} files compressed : ({f} => {f})\n", .{ app.done, in, out });
            } else {
                say(2, "{d:>3} files compressed : {d:.2}% ({f} => {f})\n", .{ app.done, percent(app.total_out, app.total_in), in, out });
            }
        }
        return status;
    }

    /// Errors of one file leave the others alone; without memory nothing goes on.
    fn failure(e: anyerror) !u8 {
        return if (e == error.Failed) 1 else e;
    }

    fn one(app: *App, from: []const u8, to: []const u8) !void {
        return app.into(from, to, null);
    }

    /// Process one file into `shared`, or else into a file of its own.
    fn into(app: *App, from: []const u8, to: []const u8, shared: ?*Target) !void {
        const o = app.o;
        const packing = o.operation == .compress;
        var stat: ?Io.File.Stat = null;
        if (!isDash(from)) {
            const s = Io.Dir.cwd().statFile(app.io, from, .{}) catch |e|
                return fail("zstd: can't stat {f} : {s} -- ignored \n", .{ name(from), reason(e) });
            switch (s.kind) {
                .file, .named_pipe => {},
                .directory => return fail("zstd: {f} is a directory -- ignored \n", .{name(from)}),
                else => if (s.kind != .block_device or !o.force)
                    return fail("zstd: {f} is not a regular file -- ignored \n", .{name(from)}),
            }
            if (packing) if (app.dictionary_file) |d| if (same(s, d)) {
                return fail("zstd: cannot use {f} as an input file and dictionary \n", .{name(from)});
            };
            stat = s;
        }
        if (packing and o.exclude_compressed and isCompressed(from)) {
            app.done += 1;
            return;
        }

        const file: Io.File = if (stat == null) .stdin() else Io.Dir.cwd().openFile(app.io, from, .{}) catch |e|
            return fail("zstd: {f}: {s} \n", .{ name(from), reason(e) });
        defer if (stat != null) file.close(app.io);

        var own: Target = .none;
        defer own.deinit(app.io);
        if (shared == null and o.operation != .check) try app.open(&own, to, stat);
        const t = shared orelse &own;
        var source: Source = .{ .app = app, .file = file, .path = from, .size = if (stat) |s| if (s.kind == .file) s.size else null else null };
        if (packing) try app.compress(&source, t, to) else try app.decompress(&source, t);
        if (shared == null) try own.commit(app, stat, file);
        app.done += 1;
        if (o.remove) if (stat) |s| {
            if (s.kind != .file) {
                say(2, "zstd: Refusing to remove non-regular file {f}\n", .{name(from)});
            } else try app.remove(from, file, s, &own);
        };
    }

    /// The new file has its name. Unless the original was all kept in it, it stays.
    fn remove(app: *App, from: []const u8, file: Io.File, first: Io.File.Stat, t: *const Target) !void {
        if (t.* == .file) {
            const to = t.file.path;
            if (t.file.lost) |why| return fail("zstd: {f}: attributes cannot be kept in {f} ({s}); not removed \n", .{ name(from), name(to), why });
            original.flushFolder(app.io, to) catch |e|
                return fail("zstd: {f}: not removed, as {f} may not be on the disk yet: {s} \n", .{ name(from), name(to), reason(e) });
        }
        switch (original.remove(app.io, from, file, first)) {
            .removed => {},
            .changed => return fail("zstd: {f}: changed or replaced meanwhile; not removed \n", .{name(from)}),
            .failed => |e| return fail("zstd: {f}: {s}; not removed \n", .{ name(from), reason(e) }),
            .aside => |other| return fail("zstd: {f}: not removed, its name is {f} now \n", .{ name(from), name(other) }),
        }
    }

    fn compress(app: *App, source: *Source, t: *Target, to: []const u8) !void {
        const o = app.o;
        const first = try source.more();
        // Files of the system may claim to be empty.
        var size = if (isDash(source.path)) o.stream_size else source.size;
        if (size == 0 and first.len > 0) size = null;
        if (!o.content_size) size = null;
        if (app.encoder) |*e| e.reset(size) else {
            var window: ?u5 = if (o.window_log) |w| (if (w == 0) null else @intCast(w)) else null;
            if (o.patch_from != null) {
                // All of the old file has to be within reach.
                const n = @max(app.dictionary.?.content.len, source.size orelse
                    return fail("Using --patch-from with stdin requires --stream-size \n", .{}));
                if (n >= patch_max) return fail("Can't handle files larger than 2 GB \n", .{});
                window = @max(window orelse 10, @as(u5, @intCast(@min(31, std.math.log2_int(u64, @max(n, 1)) + 1))));
            }
            app.encoder = zstd.Encoder.init(app.gpa, .{
                .level = o.level,
                .window_log = window,
                .long = o.long or o.patch_from != null,
                .checksum = o.checksum,
                .content_size = size,
                .dictionary = if (app.dictionary) |*d| d else null,
                .dictionary_id = o.dictionary_id,
            }) catch |e| return e;
        }
        const e = &app.encoder.?;
        var written: u64 = 0;
        var chunk = first;
        while (true) {
            const s = e.encode(chunk, app.out, if (chunk.len == 0) .end else .run) catch |x| switch (x) {
                error.SizeMismatch => return if (isDash(source.path))
                    app.fatal(11, "Src size is incorrect", .{})
                else
                    app.fatal(27, "Read error : Incomplete read : {d} / {d} B", .{ source.total, size.? }),
                else => return x,
            };
            try t.write(app, app.out[0..s.out]);
            written += s.out;
            if (chunk.len == 0) {
                if (s.done) break;
                continue;
            }
            chunk = chunk[s.in..];
            if (chunk.len == 0) chunk = try source.more();
            source.show(written);
        }
        app.total_in += source.total;
        app.total_out += written;
        console.clearProgress();
        if (app.files.len > 1 and console.level < 3) return;
        const in = Size.of(source.total);
        const out = Size.of(written);
        if (source.total == 0) {
            say(2, "{f} :  ({f} => {f}, {f}) \n", .{ console.wide(shown(source.path)), in, out, name(shownOut(to)) });
        } else {
            say(2, "{f} :{d:>6.2}%   ({f} => {f}, {f}) \n", .{ console.wide(shown(source.path)), percent(written, source.total), in, out, name(shownOut(to)) });
        }
    }

    fn decompress(app: *App, source: *Source, t: *Target) !void {
        const o = app.o;
        const path = shown(source.path);
        const pass = o.pass_through orelse (o.force and isDash(o.output));
        var written: u64 = 0;
        var any = false;
        while (true) {
            const start = try source.atLeast(4);
            if (start.len == 0) {
                if (!any) return fail("zstd: {f}: unexpected end of file \n", .{name(path)});
                break;
            }
            any = true;
            const kind = formatOf(start);
            switch (kind) {
                .zstd => {
                    if (app.decoder == null) app.decoder = try .init(app.gpa, .{
                        .window_max = app.memory,
                        .dictionaries = if (app.dictionary != null) &app.dictionaries else &.{},
                        .checksum = if (o.checksum) .verify else .ignore,
                    });
                    app.decoder.?.reset();
                    app.frame(&app.decoder.?, source, t, &written) catch |e| {
                        return app.decodeError(e, path);
                    };
                },
                .xz => {
                    if (app.xz == null) app.xz = try .init(app.gpa, .{
                        .memory_max = app.memory + zstd.Xz.memory_fixed,
                        .checksum = if (o.checksum) .verify else .ignore,
                    });
                    app.xz.?.reset();
                    app.frame(&app.xz.?, source, t, &written) catch |e| {
                        return app.decodeError(e, path);
                    };
                    // Streams may be padded with zeros, four at a time.
                    while (true) {
                        const b = try source.atLeast(4);
                        if (b.len < 4 or !std.mem.eql(u8, b[0..4], &.{ 0, 0, 0, 0 })) break;
                        source.at += 4;
                    }
                },
                .gzip, .lzma, .lz4 => if (!pass) return fail("zstd: {f}: {s} file cannot be uncompressed -- ignored \n", .{ name(path), @tagName(kind) }),
                .none => if (!pass) return fail("zstd: {f}: {s} \n", .{ name(path), if (start.len < 4) "unknown header" else "unsupported format" }),
            }
            if (kind != .zstd and kind != .xz) {
                while (true) {
                    const b = try source.atLeast(1);
                    if (b.len == 0) break;
                    try t.write(app, b);
                    written += b.len;
                    source.at = source.end;
                }
                return;
            }
        }
        app.total_in += source.total;
        app.total_out += written;
        console.clearProgress();
        if (app.files.len == 1 or console.level >= 3) say(2, "{f}: {d} bytes \n", .{ console.wide(path), written });
    }

    fn frame(app: *App, d: anytype, source: *Source, t: *Target, written: *u64) !void {
        while (true) {
            const b = try source.atLeast(1);
            const s = try d.decode(b, app.out);
            source.at += s.in;
            if (s.out > 0) try t.write(app, app.out[0..s.out]);
            written.* += s.out;
            if (s.frame_end) return;
            if (b.len == 0 and s.out == 0) return error.Truncated;
            source.show(written.*);
        }
    }

    fn decodeError(app: *App, e: anyerror, path: []const u8) anyerror {
        const file = name(path);
        switch (e) {
            error.Truncated => return fail("{f} : Read error (39) : premature end \n", .{file}),
            error.Corrupt, error.NotZstd, error.NotXz => return fail("{f} : Decoding error (36) : Data corruption detected \n", .{file}),
            error.ChecksumMismatch => return fail("{f} : Decoding error (36) : Restored data doesn't match checksum \n", .{file}),
            error.DictionaryMissing => return fail("{f} : Decoding error (36) : Dictionary mismatch \n", .{file}),
            error.Unsupported => return fail("{f} : Decoding error (36) : Unsupported .xz options \n", .{file}),
            error.WindowTooLarge => {
                const w = app.decoder.?.head.window;
                fail("{f} : Decoding error (36) : Frame requires too much memory for decoding \n", .{file}) catch {};
                say(1, "{f} : Window size larger than maximum : {d} > {d} \n", .{ file, w, app.memory });
                const log = std.math.log2_int_ceil(u64, w);
                if (log <= 31) {
                    say(1, "{f} : Use --long={d} or --memory={d}MB \n", .{ file, log, mebibytes(w) });
                } else say(1, "{f} : Window log larger than ZSTD_WINDOWLOG_MAX=31; not supported \n", .{file});
                return error.Failed;
            },
            error.MemoryLimit => {
                const w = app.xz.?.needed - zstd.Xz.memory_fixed;
                return fail("{f} : Decoding error (36) : Frame requires too much memory for decoding \n{f} : Use --memory={d}MB \n", .{ file, file, mebibytes(w) });
            },
            else => return e,
        }
    }

    fn open(app: *App, t: *Target, path: []const u8, from: ?Io.File.Stat) !void {
        const o = app.o;
        t.* = .none;
        if (isDash(path)) {
            t.* = .{ .stream = .{ .file = .stdout(), .own = false, .path = path } };
            return;
        }
        const cwd = Io.Dir.cwd();
        var exists = false;
        if (cwd.statFile(app.io, path, .{})) |s| {
            if (from) |f| if (same(s, f)) {
                return fail("zstd: Refusing to open an output file which will overwrite the input file \n", .{});
            };
            if (s.kind != .file) {
                // A device or a pipe is written to as it is.
                const file = cwd.openFile(app.io, path, .{ .mode = .write_only }) catch |e|
                    return fail("zstd: {f}: {s}\n", .{ name(path), reason(e) });
                t.* = .{ .stream = .{ .file = file, .own = true, .path = path } };
                return;
            }
            exists = true;
            if (!o.force) {
                if (console.level <= 1) return fail("zstd: {f} already exists; not overwritten  \n", .{name(path)});
                console.clearProgress();
                say(0, "zstd: {f} already exists; ", .{name(path)});
                if (!console.confirm("overwrite (y/n) ? ", "Not overwritten ", app.stdin_is_input)) return error.Failed;
            }
        } else |_| {}
        // Nobody else may read it before it has the permissions of its source.
        const permissions: Io.File.Permissions = if (from) |f| (if (f.kind == .file) .fromMode(0o600) else .default_file) else .default_file;
        const a = cwd.createFileAtomic(app.io, path, .{ .permissions = permissions, .replace = exists }) catch |e|
            return fail("zstd: {f}: {s}\n", .{ name(path), reason(e) });
        t.* = .{ .file = .{ .a = a, .replace = exists, .path = path, .sparse = o.sparse orelse (o.operation == .decompress) } };
        setUnfinished(t);
    }

    /// Where the result for `path` goes if nobody said it.
    fn nameFor(app: *App, path: []const u8) ![]const u8 {
        const o = app.o;
        if (isDash(path)) return path;
        var out = path;
        if (o.operation == .compress) {
            out = try std.mem.concat(app.arena, u8, &.{ path, ".zst" });
        } else {
            const base = std.fs.path.basename(path);
            const suffix = std.fs.path.extension(base);
            const strip = std.mem.eql(u8, suffix, ".zst") or std.mem.eql(u8, suffix, ".xz");
            const tar = std.mem.eql(u8, suffix, ".tzst") or std.mem.eql(u8, suffix, ".txz");
            if ((!strip and !tar) or base.len == suffix.len) {
                return fail("zstd: {f}: unknown suffix (.zst/.tzst/.xz/.txz expected). Can't derive the output file name. Specify it with -o dstFileName. Ignoring.\n", .{name(path)});
            }
            out = path[0 .. path.len - suffix.len];
            if (tar) out = try std.mem.concat(app.arena, u8, &.{ out, ".tar" });
        }
        if (o.mirror) |dir| {
            var inside = out;
            while (true) {
                if (std.mem.startsWith(u8, inside, "./")) inside = inside[2..] else if (std.mem.startsWith(u8, inside, "/")) inside = inside[1..] else break;
            }
            var parts = std.mem.splitScalar(u8, inside, '/');
            while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) {
                return fail("zstd: --output-dir-mirror cannot {s} '{f}' into '{f}' \n", .{ if (o.operation == .compress) "compress" else "decompress", name(path), name(dir) });
            };
            out = try std.fs.path.join(app.arena, &.{ dir, inside });
            if (std.fs.path.dirname(out)) |d| Io.Dir.cwd().createDirPath(app.io, d) catch |e|
                return fail("zstd: {f}: {s} \n", .{ name(d), reason(e) });
        } else if (o.directory) |dir| {
            out = try std.fs.path.join(app.arena, &.{ dir, std.fs.path.basename(out) });
        }
        return out;
    }

    fn readList(app: *App, path: []const u8) !void {
        const b = Io.Dir.cwd().readFileAlloc(app.io, path, app.arena, .limited(50 << 20)) catch |e|
            return fail("zstd: error reading {f} : {s} \n", .{ name(path), reason(e) });
        var lines = std.mem.splitScalar(u8, b, '\n');
        while (lines.next()) |l| if (l.len > 0) try app.o.files.append(app.arena, l);
    }

    fn dropLinks(app: *App) !void {
        const files = &app.o.files;
        var n: usize = 0;
        for (files.items) |f| {
            if (!isDash(f)) if (Io.Dir.cwd().statFile(app.io, f, .{ .follow_symlinks = false })) |s| {
                if (s.kind == .sym_link) {
                    // As zstd: the link of a shell to a pipe is no reason to refuse it.
                    const to = Io.Dir.cwd().statFile(app.io, f, .{}) catch null;
                    if (to == null or to.?.kind != .named_pipe) {
                        say(2, "Warning : {f} is a symbolic link, ignoring\n", .{name(f)});
                        continue;
                    }
                }
            } else |_| {};
            files.items[n] = f;
            n += 1;
        }
        files.items.len = n;
    }

    /// Directories become the files in them, in the order of their names.
    fn expand(app: *App) !void {
        const given = try app.arena.dupe([]const u8, app.o.files.items);
        app.o.files.clearRetainingCapacity();
        for (given) |f| {
            const s = if (isDash(f)) null else Io.Dir.cwd().statFile(app.io, f, .{}) catch null;
            if (s != null and s.?.kind == .directory) try app.walk(f, 0) else try app.o.files.append(app.arena, f);
        }
    }

    fn walk(app: *App, path: []const u8, depth: usize) !void {
        // Links can lead in circles.
        if (depth == 200) return fail("zstd: {f}: directories are too deep \n", .{name(path)});
        var dir = Io.Dir.cwd().openDir(app.io, path, .{ .iterate = true }) catch |e| {
            say(1, "Cannot open directory '{f}': {s}\n", .{ name(path), reason(e) });
            return;
        };
        defer dir.close(app.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(app.io)) |x| try names.append(app.arena, try app.arena.dupe(u8, x.name));
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        for (names.items) |n| {
            const full = try std.fs.path.join(app.arena, &.{ path, n });
            const s = Io.Dir.cwd().statFile(app.io, full, .{ .follow_symlinks = app.o.follow_links }) catch continue;
            switch (s.kind) {
                .directory => try app.walk(full, depth + 1),
                .sym_link => say(2, "Warning : {f} is a symbolic link, ignoring\n", .{name(full)}),
                else => try app.o.files.append(app.arena, full),
            }
        }
    }

    fn readDictionary(app: *App, path: []const u8) !void {
        const patch = app.o.patch_from != null;
        const cwd = Io.Dir.cwd();
        const s = cwd.statFile(app.io, path, .{}) catch |e|
            return app.fatal(31, "Stat failed on dictionary file {f}: {s}", .{ name(path), reason(e) });
        if (s.kind != .file) return app.fatal(32, "Dictionary {f} must be a regular file.", .{name(path)});
        const max: usize = if (patch) patch_max else dictionary_max;
        if (s.size > max) return app.fatal(34, "Dictionary file {f} is too large (> {d} bytes)", .{ name(path), max });
        const b = cwd.readFileAlloc(app.io, path, app.arena, .limited(max + 1)) catch |e|
            return app.fatal(33, "Couldn't open dictionary {f}: {s}", .{ name(path), reason(e) });
        app.dictionary_file = s;
        app.dictionary = if (patch) .raw(b) else zstd.Dictionary.init(app.gpa, b) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return fail("zstd: Dictionary {f} is corrupted \n", .{name(path)}),
        };
        app.dictionaries = .{&app.dictionary.?};
        // A patch may reach back to the start of its reference.
        if (patch) app.memory = @max(app.memory, std.math.ceilPowerOfTwo(u64, @max(b.len, 1)) catch std.math.maxInt(u64)) *| 2;
    }
};

/// Rounded up.
fn mebibytes(n: u64) u64 {
    return n / (1 << 20) + @intFromBool(n % (1 << 20) != 0);
}

const Source = struct {
    app: *App,
    file: Io.File,
    path: []const u8,
    size: ?u64,
    total: u64 = 0,
    /// What `atLeast` has read and nobody has taken: `app.in[at..end]`.
    at: usize = 0,
    end: usize = 0,
    ended: bool = false,
    shown_at: u64 = 0,

    /// The next piece, empty at the end.
    fn more(s: *Source) ![]const u8 {
        s.at = 0;
        s.end = 0;
        _ = try s.fill();
        return s.app.in[0..s.end];
    }

    fn fill(s: *Source) !bool {
        if (s.ended) return false;
        while (true) {
            const n = s.file.readStreaming(s.app.io, &.{s.app.in[s.end..]}) catch |e| switch (e) {
                error.EndOfStream => {
                    s.ended = true;
                    return false;
                },
                else => return fail("zstd: {f}: Read error : {s} \n", .{ name(shown(s.path)), reason(e) }),
            };
            if (n == 0) continue;
            s.end += n;
            s.total += n;
            return true;
        }
    }

    /// What there is, `n` bytes if the file has them.
    fn atLeast(s: *Source, n: usize) ![]const u8 {
        if (s.end - s.at < n) {
            std.mem.copyForwards(u8, s.app.in[0 .. s.end - s.at], s.app.in[s.at..s.end]);
            s.end -= s.at;
            s.at = 0;
            while (s.end < n) if (!try s.fill()) break;
        }
        return s.app.in[s.at..s.end];
    }

    fn show(s: *Source, written: u64) void {
        if (!console.progress or console.level < 2 or s.total - s.shown_at < 8 << 20) return;
        s.shown_at = s.total;
        std.debug.print("\r{f} : {f} => {f} ", .{ console.wide(shown(s.path)), Size.of(s.total), Size.of(written) });
    }
};

/// The path of an unfinished file, for the signal handler. Empty if there is none, or if
/// the system removes it by itself.
var unfinished: [std.fs.max_path_bytes:0]u8 = @splat(0);

fn setUnfinished(t: *const Target) void {
    if (t.* != .file or !t.file.a.file_exists) {
        unfinished[0] = 0;
        return;
    }
    const temporary = std.fmt.hex(t.file.a.file_basename_hex);
    const dir = std.fs.path.dirname(t.file.path) orelse ".";
    _ = std.fmt.bufPrintSentinel(&unfinished, "{s}/{s}", .{ dir, &temporary }, 0) catch {
        unfinished[0] = 0;
    };
}

fn onSignal(signal: std.posix.SIG) callconv(.c) void {
    if (unfinished[0] != 0) _ = std.posix.system.unlink(&unfinished);
    std.process.exit(@truncate(128 +% @as(u32, @intCast(@intFromEnum(signal)))));
}

fn catchSignals() void {
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |s| {
        // What was ignored, as under nohup, stays so.
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(s, null, &old);
        if (old.handler.handler != std.posix.SIG.IGN) std.posix.sigaction(s, &act, null);
    }
}

/// Where the data goes.
const Target = union(enum) {
    none,
    stream: struct { file: Io.File, own: bool, path: []const u8 },
    file: Written,

    const Written = struct {
        a: Io.File.Atomic,
        replace: bool,
        path: []const u8,
        sparse: bool,
        at: u64 = 0,
        /// The file ends with a hole.
        hole: bool = false,
        /// Why the attributes of the original are not all here.
        lost: ?[]const u8 = null,

        fn cut(f: *Written, io: Io, at: u64) !void {
            try f.a.file.setLength(io, at);
            f.at = at;
            f.hole = false;
        }
    };

    fn write(t: *Target, app: *App, b: []const u8) !void {
        switch (t.*) {
            .none => {},
            .stream => |s| s.file.writeStreamingAll(app.io, b) catch |e| {
                // Whoever read this has gone, and needs no message.
                if (e == error.BrokenPipe) std.process.exit(1);
                return app.fatal(70, "Write error : cannot write block : {s}", .{reason(e)});
            },
            .file => |*f| {
                const piece = 1 << 15;
                var from: usize = 0;
                while (from < b.len) {
                    var to = b.len;
                    if (f.sparse) {
                        // Whole pieces of zeros are left out.
                        to = @min(b.len, from + piece - @as(usize, @intCast(f.at % piece)));
                        if (to - from == piece and std.mem.allEqual(u8, b[from..to], 0)) {
                            f.at += piece;
                            f.hole = true;
                            from = to;
                            continue;
                        }
                    }
                    f.a.file.writePositionalAll(app.io, b[from..to], f.at) catch |e|
                        return app.fatal(70, "Write error : cannot write block : {s}", .{reason(e)});
                    f.at += to - from;
                    f.hole = false;
                    from = to;
                }
            },
        }
    }

    /// Give the file its name, and what its source had besides the content.
    fn commit(t: *Target, app: *App, from: ?Io.File.Stat, source: ?Io.File) !void {
        const f = switch (t.*) {
            .file => |*f| f,
            else => return,
        };
        const file = f.a.file;
        finishFile(f, app, file, from, source) catch |e| return fail("zstd: {f}: {s} \n", .{ name(f.path), reason(e) });
    }

    fn deinit(t: *Target, io: Io) void {
        switch (t.*) {
            .none => {},
            .stream => |s| if (s.own) s.file.close(io),
            .file => |*f| f.a.deinit(io),
        }
        t.* = .none;
        setUnfinished(t);
    }
};

fn finishFile(f: *Target.Written, app: *App, file: Io.File, from: ?Io.File.Stat, source: ?Io.File) !void {
    if (f.hole) try file.setLength(app.io, f.at);
    if (from) |s| if (s.kind == .file) {
        if (app.o.remove) f.lost = original.carry(source.?, file, .contents);
        original.setOwner(app.io, source.?, file, s.permissions.toMode());
        if (app.o.remove and f.lost == null) f.lost = original.carry(source.?, file, .rules);
        file.setTimestamps(app.io, .{ .access_timestamp = .init(s.atime), .modify_timestamp = .init(s.mtime) }) catch {};
    };
    // The source is about to go.
    if (app.o.remove) try file.sync(app.io);
    if (f.replace) return f.a.replace(app.io);
    return f.a.link(app.io);
}

fn isDash(path: ?[]const u8) bool {
    return path != null and std.mem.eql(u8, path.?, "-");
}

fn shown(path: []const u8) []const u8 {
    return if (isDash(path)) "/*stdin*\\" else path;
}

fn shownOut(path: []const u8) []const u8 {
    return if (isDash(path)) "/*stdout*\\" else path;
}

fn percent(a: u64, b: u64) f64 {
    return @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b)) * 100;
}

/// Without the number of the device there can be a mistake, on the side of refusing: two
/// files with the same inode number, size and times.
fn same(a: Io.File.Stat, b: Io.File.Stat) bool {
    return a.inode == b.inode and a.size == b.size and a.mtime.nanoseconds == b.mtime.nanoseconds and
        a.ctime.nanoseconds == b.ctime.nanoseconds and a.kind == b.kind;
}

const Format = enum { zstd, xz, gzip, lzma, lz4, none };

fn formatOf(b: []const u8) Format {
    if (b.len < 4) return .none;
    const m = std.mem.readInt(u32, b[0..4], .little);
    if (m == zstd.tables.magic or m & 0xfffffff0 == zstd.tables.skippable_magic) return .zstd;
    if (b[0] == 0xfd and b[1] == 0x37) return .xz;
    if (b[0] == 31 and b[1] == 139) return .gzip;
    if (b[0] == 0x5d and b[1] == 0) return .lzma;
    if (m == 0x184d2204) return .lz4;
    return .none;
}

fn isCompressed(path: []const u8) bool {
    const suffixes = " .zst .tzst .gz .tgz .lzma .xz .txz .lz4 .tlz4 .7z .aa3 .aac .aar .ace .alac .ape .apk .apng .arc .archive .arj .ark .asf .avi .avif .ba .br .bz2 .cab .cdx .chm .cr2 .divx .dmg .dng .docm .docx .dotm .dotx .dsft .ear .eftx .emz .eot .epub .f4v .flac .flv .gho .gif .gifv .gnp .iso .jar .jpeg .jpg .jxl .lz .lzh .m4a .m4v ";
    const suffix = std.fs.path.extension(path);
    if (suffix.len == 0) return false;
    var it = std.mem.tokenizeScalar(u8, suffixes ++ more_suffixes, ' ');
    while (it.next()) |s| if (std.mem.eql(u8, s, suffix)) return true;
    return false;
}

const more_suffixes = ".mkv .mov .mp2 .mp3 .mp4 .mpa .mpc .mpe .mpeg .mpg .mpl .mpv .msi .odp .ods .odt .ogg .ogv .otp .ots .ott .pea .png .pptx .qt .rar .s7z .sfx .sit .sitx .sqx .svgz .swf .tbz2 .tib .tlz .vob .war .webm .webp .wma .wmv .woff .woff2 .wvl .xlsx .xpi .xps .zip .zipx .zoo .zpaq";
