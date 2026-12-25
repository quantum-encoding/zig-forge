//! zluks: work with LUKS2 volumes in image files.
const std = @import("std");
const Io = std.Io;
const luks = @import("zig_luks");
const os = @import("os.zig");

const usage =
    \\zluks: LUKS2 volumes in image files (regular files only, never a disk or partition)
    \\
    \\  zluks format IMAGE [--size BYTES] [options]   create a volume; --size creates the file
    \\  zluks dump IMAGE                              show the header
    \\  zluks test IMAGE                              check a passphrase
    \\  zluks read IMAGE [--output FILE]              decrypt (--offset, --length in bytes)
    \\  zluks write IMAGE --input FILE                encrypt FILE into the volume at --offset
    \\  zluks add-key IMAGE                           add a passphrase
    \\  zluks change-key IMAGE                        replace a passphrase
    \\  zluks remove-key IMAGE --slot N               destroy a key slot
    \\  zluks repair IMAGE                            rewrite a damaged header copy, scrub free slots
    \\  zluks backup IMAGE FILE                       save header and key slots to a new FILE
    \\  zluks restore IMAGE FILE                      put them back
    \\
    \\  --key-file FILE       passphrase from FILE, every byte of it ("-": standard input)
    \\  --new-key-file FILE   the new passphrase, for format, add-key and change-key
    \\  --slot N              use only this key slot, or put the new key there
    \\  --header FILE         the header is detached, in FILE; IMAGE holds only data
    \\  --force               format over existing content; remove the last slot; restore a header
    \\                        that cannot be compared with the present one; repair an image that
    \\                        starts with something other than a LUKS2 header
    \\ new key slots:
    \\  --pbkdf argon2id|argon2i|pbkdf2   (argon2id)
    \\  --memory KIB (1048576)  --time N (4)  --threads N (4)  --iterations N (pbkdf2: 1000000)
    \\  --hash sha256|sha512|...          (sha256)
    \\ format:
    \\  --key-size 256|512 (512)  --sector-size 512..4096 (4096)  --data-offset BYTES (16777216)
    \\  --metadata-size BYTES  --keyslots-size BYTES  --label TEXT  --subsystem TEXT  --uuid UUID
    \\
    \\XTS hides content. It does not detect changes: whoever can write the image can alter it.
    \\
;

const Command = enum { format, dump, @"test", read, write, @"add-key", @"change-key", @"remove-key", repair, backup, restore };

const Options = struct {
    size: ?u64 = null,
    output: ?[]const u8 = null,
    input: ?[]const u8 = null,
    offset: u64 = 0,
    length: ?u64 = null,
    @"key-file": ?[]const u8 = null,
    @"new-key-file": ?[]const u8 = null,
    slot: ?u5 = null,
    header: ?[]const u8 = null,
    force: bool = false,
    pbkdf: enum { argon2id, argon2i, pbkdf2 } = .argon2id,
    memory: u32 = 1024 * 1024,
    time: u32 = 4,
    threads: u32 = 4,
    iterations: u32 = 1_000_000,
    hash: luks.Hash = .sha256,
    @"key-size": u32 = 512,
    @"sector-size": u32 = 4096,
    @"data-offset": ?u64 = null,
    @"metadata-size": u64 = 0x4000,
    @"keyslots-size": ?u64 = null,
    label: []const u8 = "",
    subsystem: []const u8 = "",
    uuid: ?[]const u8 = null,

    fn slotOptions(o: *const Options) luks.SlotOptions {
        return .{ .af_hash = o.hash, .kdf = switch (o.pbkdf) {
            .pbkdf2 => .{ .pbkdf2 = .{ .hash = o.hash, .iterations = o.iterations } },
            inline else => |v| .{ .argon2 = .{
                .variant = @field(luks.Kdf.Variant, @tagName(v)),
                .time = o.time,
                .memory_kib = o.memory,
                .lanes = o.threads,
            } },
        } };
    }
};

const max_stdin_key = 64 * 1024;

pub fn main(init: std.process.Init) u8 {
    os.hardenProcess();
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return complain("out of memory", .{});
    return run(init, args[@min(1, args.len)..]) catch |err| {
        const text: []const u8 = switch (err) {
            error.Reported => return 1,
            error.WrongPassphrase => {
                _ = complain("no key slot opens with this passphrase", .{});
                return 2;
            },
            error.NotAnImageFile => "not a regular file: zluks only touches image files",
            error.Busy => "another process has the image locked",
            error.NotLuks => "no LUKS header found",
            error.UnsupportedVersion => "a LUKS header, but not version 2",
            error.LastKeyslot => "this is the last usable key slot; --force destroys it and the data with it",
            error.WeakKdf => "the key derivation costs are below the minimum, or use SHA-1",
            error.KdfLimitExceeded => "the header asks for more key derivation work than the safety limit",
            error.UnsupportedRequirements => "the header has requirements zluks does not support (interrupted reencryption, OPAL, ...)",
            error.HeaderDamaged => "one header copy is damaged or stale; run repair first",
            error.BackupMismatch => "the backup belongs to another volume or layout",
            error.NothingToCompare => "the image has no readable header to compare with; --force restores anyway",
            error.ForeignContent => "the image starts with something other than a LUKS2 header; repair --force overwrites it",
            error.StorageTooSmall => "the image is too small for the header and one sector of data",
            else => @errorName(err),
        };
        return complain("{s}", .{text});
    };
}

fn complain(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print("zluks: " ++ fmt ++ "\n", args);
    return 1;
}

fn fail(comptime fmt: []const u8, args: anytype) error{Reported} {
    _ = complain(fmt, args);
    return error.Reported;
}

fn parseOptions(o: *Options, args: []const [:0]const u8, positional: *[2][]const u8) !usize {
    var count: usize = 0;
    var i: usize = 0;
    next: while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!std.mem.startsWith(u8, arg, "--")) {
            if (count == positional.len) return fail("unexpected argument {s}", .{arg});
            positional[count] = arg;
            count += 1;
            continue;
        }
        if (std.mem.eql(u8, arg, "--force")) {
            o.force = true;
            continue;
        }
        inline for (@typeInfo(Options).@"struct".field_names, @typeInfo(Options).@"struct".field_types) |name, T| {
            if (T != bool and std.mem.eql(u8, arg[2..], name)) {
                i += 1;
                if (i == args.len) return fail("{s} needs a value", .{arg});
                const Base = if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
                @field(o, name) = switch (@typeInfo(Base)) {
                    .int => std.fmt.parseInt(Base, args[i], 10) catch return fail("{s}: not a number in range: {s}", .{ arg, args[i] }),
                    .@"enum" => std.meta.stringToEnum(Base, args[i]) orelse return fail("{s}: unknown value {s}", .{ arg, args[i] }),
                    else => args[i],
                };
                continue :next;
            }
        }
        return fail("unknown option {s}", .{arg});
    }
    return count;
}

const App = struct {
    io: Io,
    ctx: luks.Context,
    o: Options,
    entropy: luks.Entropy,
    pages: *Secrets,

    fn oldPassphrase(a: *App) ![]const u8 {
        return a.passphrase(a.o.@"key-file", "Passphrase: ", &a.pages.old, false);
    }
    fn newPassphrase(a: *App) ![]const u8 {
        return a.passphrase(a.o.@"new-key-file", "New passphrase: ", &a.pages.new, true);
    }

    fn passphrase(a: *App, path: ?[]const u8, text: []const u8, pages: *?os.SecretPages, confirm: bool) ![]const u8 {
        if (path) |p| {
            const from_stdin = std.mem.eql(u8, p, "-");
            const file = if (from_stdin) Io.File.stdin() else try Io.Dir.cwd().openFile(a.io, p, .{});
            defer if (!from_stdin) file.close(a.io);
            const stat = try file.stat(a.io);
            const limit: usize = if (stat.kind == .file and stat.size <= luks.volume.max_passphrase) @intCast(stat.size) else max_stdin_key;
            pages.* = try .init(limit + 1);
            pages.*.?.warn();
            const buf = pages.*.?.memory[0 .. limit + 1];
            var n: usize = 0;
            while (n < buf.len) {
                const got = file.readStreaming(a.io, &.{buf[n..]}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (got == 0) break;
                n += got;
            }
            if (n > limit) return fail("{s}: key file too large", .{p});
            return buf[0..n];
        }
        pages.* = try .init(1024);
        pages.*.?.warn();
        const first = try os.prompt(a.io, text, pages.*.?.memory[0..512]);
        if (confirm) {
            const again = try os.prompt(a.io, "Again: ", pages.*.?.memory[512..1024]);
            if (first.len != again.len or !luks.eqlSecret(first, again)) return fail("the passphrases differ", .{});
        }
        return first;
    }

    fn headerPath(a: *const App, image: []const u8) []const u8 {
        return a.o.header orelse image;
    }
};

/// Everything secret this process keeps for longer than one call, wiped on every way out.
const Secrets = struct {
    old: ?os.SecretPages = null,
    new: ?os.SecretPages = null,
    key: os.SecretPages,

    fn deinit(s: *Secrets) void {
        if (s.old) |*p| p.deinit();
        if (s.new) |*p| p.deinit();
        s.key.deinit();
    }
};

fn run(init: std.process.Init, args: []const [:0]const u8) !u8 {
    const io = init.io;
    if (args.len == 0 or std.mem.eql(u8, args[0], "--help") or std.mem.eql(u8, args[0], "help")) {
        try Io.File.stdout().writeStreamingAll(io, usage);
        return if (args.len == 0) 1 else 0;
    }
    const command = std.meta.stringToEnum(Command, args[0]) orelse return fail("unknown command {s}; see zluks --help", .{args[0]});
    var o: Options = .{};
    var positional: [2][]const u8 = undefined;
    const count = try parseOptions(&o, args[1..], &positional);
    const wanted: usize = if (command == .backup or command == .restore) 2 else 1;
    if (count != wanted) return fail("{s} takes {d} file name(s); see zluks --help", .{ args[0], wanted });
    const image = positional[0];

    var entropy: os.SystemEntropy = .{ .io = io };
    var secrets: Secrets = .{ .key = try .init(@sizeOf(luks.SecretKey)) };
    defer secrets.deinit();
    secrets.key.warn();
    const key: *luks.SecretKey = @ptrCast(secrets.key.memory.ptr);
    key.* = .{};
    var app: App = .{
        .io = io,
        .ctx = .{ .gpa = init.gpa, .io = io },
        .o = o,
        .entropy = entropy.entropy(),
        .pages = &secrets,
    };

    if (command == .format) return format(&app, image);
    if (command == .restore) {
        var target: os.FileStorage = try .open(io, app.headerPath(image), .write);
        defer target.close();
        var source: os.FileStorage = try .open(io, positional[1], .read);
        defer source.close();
        try luks.restore(app.ctx, target.storage(), source.storage(), app.entropy, .{ .force = o.force });
        return 0;
    }

    const modifies = switch (command) {
        .@"add-key", .@"change-key", .@"remove-key", .repair => true,
        .write => o.header == null, // with a detached header only the data file is written
        else => false,
    };
    var header_file: os.FileStorage = try .open(io, app.headerPath(image), if (modifies) .write else .read);
    defer header_file.close();
    var v: luks.Volume = try .open(app.ctx, header_file.storage());
    defer v.deinit();
    if (v.redundancy != .both and command != .repair)
        std.debug.print("zluks: warning: the {s} header copy is damaged or stale; run repair\n", .{if (v.redundancy == .primary_only) "secondary" else "primary"});

    // Every change to key slots rewrites both header copies, so it repairs as well.
    if (modifies and command != .write and !(command == .repair and o.force) and v.redundancy == .secondary_only)
        try refuseForeign(header_file.storage());

    switch (command) {
        .format, .restore => unreachable, // handled above
        .dump => try dump(io, &v),
        .@"test" => {
            const slot = try v.unlock(try app.oldPassphrase(), o.slot, key);
            std.debug.print("key slot {d} opens\n", .{slot});
        },
        .@"add-key" => {
            _ = try v.unlock(try app.oldPassphrase(), null, key);
            const slot = try v.addKey(app.entropy, key, try app.newPassphrase(), o.slot, o.slotOptions());
            std.debug.print("key slot {d} added\n", .{slot});
        },
        .@"change-key" => {
            const old = try app.oldPassphrase();
            const slot = try v.changeKey(app.entropy, old, o.slot, try app.newPassphrase(), o.slotOptions());
            std.debug.print("key slot {d} changed\n", .{slot});
        },
        .@"remove-key" => {
            const slot = o.slot orelse return fail("remove-key needs --slot", .{});
            try v.removeKey(app.entropy, slot, .{ .allow_last = o.force });
            std.debug.print("key slot {d} destroyed\n", .{slot});
        },
        .repair => try v.repair(app.entropy),
        .backup => {
            var out: os.FileStorage = try .create(io, positional[1], v.doc.headerEnd());
            defer out.close();
            try v.backup(out.storage());
        },
        .read, .write => {
            var data_file: ?os.FileStorage = null;
            defer if (data_file) |*f| f.close();
            if (v.isDetached()) {
                if (o.header == null) return fail("this is a detached header; name it with --header and give the data image", .{});
                data_file = try .open(io, image, if (command == .write) .write else .read);
            } else if (o.header != null) {
                // An attached volume's header may still be given separately (a backup, say).
                data_file = try .open(io, image, if (command == .write) .write else .read);
            }
            _ = try v.unlock(try app.oldPassphrase(), o.slot, key);
            var lower: luks.StorageDevice = .{ .storage = if (data_file) |*f| f.storage() else header_file.storage() };
            var chunk: os.SecretPages = try .init(2 * chunk_size);
            defer chunk.deinit();
            chunk.warn();
            const device = try lower.device(512);
            // The key schedule in it is as good as the key.
            var crypt_pages: os.SecretPages = try .init(@sizeOf(luks.CryptDevice));
            defer crypt_pages.deinit();
            crypt_pages.warn();
            const crypt: *luks.CryptDevice = @ptrCast(crypt_pages.memory.ptr);
            crypt.* = try .init(device, try v.layout(), key.slice(), chunk.memory[0..chunk_size]);
            defer crypt.deinit();
            const buf = chunk.memory[chunk_size..][0..chunk_size];
            if (command == .read) try readData(&app, crypt.device(), buf) else try writeData(&app, crypt.device(), buf);
        },
    }
    return 0;
}

const chunk_size = 256 * 1024;

fn format(a: *App, image: []const u8) !u8 {
    const o = &a.o;
    if (o.@"key-size" != 256 and o.@"key-size" != 512) return fail("--key-size is 256 or 512", .{});
    if (o.@"new-key-file" != null and o.@"key-file" != null) return fail("give format one of --key-file and --new-key-file", .{});
    var uuid: ?[36]u8 = null;
    if (o.uuid) |u| {
        if (u.len != 36) return fail("--uuid is 36 characters", .{});
        for (u, 0..) |c, i| {
            const dash = i == 8 or i == 13 or i == 18 or i == 23;
            if (dash != (c == '-') or (!dash and !std.ascii.isHex(c))) return fail("--uuid is not a UUID", .{});
        }
        uuid = u[0..36].*;
    }
    const detached = o.header != null;
    if (detached and o.@"data-offset" != null and o.@"data-offset" != 0) return fail("a detached header has no --data-offset", .{});
    const options: luks.FormatOptions = .{
        .slot = o.slotOptions(),
        .key_size = o.@"key-size" / 8,
        .sector_size = o.@"sector-size",
        .metadata_size = o.@"metadata-size",
        .keyslots_size = o.@"keyslots-size",
        .data_offset = if (detached) 0 else o.@"data-offset" orelse 16 * 1024 * 1024,
        .label = o.label,
        .subsystem = o.subsystem,
        .uuid = uuid,
    };
    if (!detached and options.data_offset == 0) return fail("--data-offset 0 needs --header", .{});

    const path = a.headerPath(image);
    // The passphrase first: a mistyped one should not cost the old content.
    if (o.@"new-key-file" == null) o.@"new-key-file" = o.@"key-file";
    const passphrase = try a.newPassphrase();
    var file: os.FileStorage = if (o.size) |n| try .create(a.io, path, n) else try .open(a.io, path, .write);
    defer file.close();
    if (o.size == null and !o.force and !try isBlank(file.storage(), options))
        return fail("{s} is not empty; --force destroys what it holds", .{path});
    var v = try luks.format(a.ctx, file.storage(), a.entropy, passphrase, options);
    defer v.deinit();
    std.debug.print("{s}\n", .{v.uuid()});
    return 0;
}

/// The primary copy is unusable. A damaged LUKS2 header or zeros may be written over; anything
/// else may be a filesystem made on top of an old volume whose second copy is still there.
fn refuseForeign(s: luks.Storage) !void {
    var first: [luks.header.bin_size]u8 = undefined;
    try s.read(0, &first);
    if (std.mem.startsWith(u8, &first, "LUKS\xba\xbe\x00\x02") or std.mem.allEqual(u8, &first, 0)) return;
    return error.ForeignContent;
}

/// Whether the part a format overwrites, and the first MiB of data after it, is all zeros.
fn isBlank(s: luks.Storage, o: luks.FormatOptions) !bool {
    // Out of range sizes saturate here and are refused by `format`.
    const header_end = 2 *| o.metadata_size +| (o.keyslots_size orelse 16 << 20);
    const written = if (o.data_offset == 0) header_end else o.data_offset;
    const end = @min(try s.size(), written +| (1 << 20));
    var buf: [64 * 1024]u8 = undefined;
    var at: u64 = 0;
    while (at < end) {
        const n: usize = @intCast(@min(buf.len, end - at));
        try s.read(at, buf[0..n]);
        if (!std.mem.allEqual(u8, buf[0..n], 0)) return false;
        at += n;
    }
    return true;
}

fn readData(a: *App, dev: luks.BlockDevice, buf: []u8) !void {
    const total = dev.sector_count * dev.sector_size;
    if (a.o.offset > total) return fail("--offset is past the end of the data ({d} bytes)", .{total});
    const length = a.o.length orelse total - a.o.offset;
    if (length > total - a.o.offset) return fail("--length reaches past the end of the data ({d} bytes)", .{total});
    const out = if (a.o.output) |p|
        try Io.Dir.cwd().createFile(a.io, p, .{ .exclusive = true, .permissions = .fromMode(0o600) })
    else
        Io.File.stdout();
    defer if (a.o.output != null) out.close(a.io);
    if (a.o.output == null and try out.isTty(a.io)) return fail("not writing decrypted data to a terminal; use --output or a pipe", .{});
    var at = a.o.offset;
    const end = at + length;
    while (at < end) {
        const sector = at / dev.sector_size;
        const skip: usize = @intCast(at % dev.sector_size);
        const want: usize = @intCast(@min(buf.len - skip, end - at));
        const span = std.mem.alignForward(usize, skip + want, dev.sector_size);
        try dev.read(sector, buf[0..span]);
        try out.writeStreamingAll(a.io, buf[skip..][0..want]);
        at += want;
    }
}

fn writeData(a: *App, dev: luks.BlockDevice, buf: []u8) !void {
    const path = a.o.input orelse return fail("write needs --input", .{});
    const in = try Io.Dir.cwd().openFile(a.io, path, .{});
    defer in.close(a.io);
    if ((try in.stat(a.io)).kind != .file) return fail("{s} is not a regular file", .{path});
    const length = try in.length(a.io);
    const total = dev.sector_count * dev.sector_size;
    // Checked before the first write, so that nothing is half replaced for want of room.
    if (a.o.offset > total or length > total - a.o.offset) return fail("{s} does not fit: the volume holds {d} bytes", .{ path, total });
    var done: u64 = 0;
    while (done < length) {
        const at = a.o.offset + done;
        const sector = at / dev.sector_size;
        const skip: usize = @intCast(at % dev.sector_size);
        const want: usize = @intCast(@min(buf.len - skip, length - done));
        const span = std.mem.alignForward(usize, skip + want, dev.sector_size);
        // Partial sectors at either end keep the bytes around the new ones.
        if (skip != 0 or skip + want != span) try dev.read(sector, buf[0..span]);
        if (try in.readPositionalAll(a.io, buf[skip..][0..want], done) != want) return fail("{s} shrank while reading", .{path});
        try dev.write(sector, buf[0..span]);
        done += want;
    }
    try dev.flush();
}

/// Header text comes from the image, so it is printed without control characters.
const Untrusted = struct {
    text: []const u8,
    pub fn format(u: Untrusted, w: *Io.Writer) Io.Writer.Error!void {
        for (u.text) |c| if (std.ascii.isPrint(c) and c != '\\') try w.writeByte(c) else try w.print("\\x{x:0>2}", .{c});
    }
};
fn clean(text: []const u8) Untrusted {
    return .{ .text = text };
}

fn dump(io: Io, v: *const luks.Volume) !void {
    var buf: [4096]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &buf);
    const w = &fw.interface;
    try w.print("LUKS2 header, sequence {d}, {s}\n", .{ v.binary.seqid, switch (v.redundancy) {
        .both => "both copies good",
        .primary_only => "SECONDARY COPY DAMAGED OR STALE",
        .secondary_only => "PRIMARY COPY DAMAGED OR STALE",
    } });
    try w.print("uuid       {f}\nlabel      {f}\nsubsystem  {f}\n", .{ clean(v.uuid()), clean(v.label()), clean(v.subsystem()) });
    try w.print("metadata   2 x {d} bytes\nkey slots  {d} bytes\n", .{ v.doc.hdr_size, v.doc.keyslots_size });
    for (v.doc.requirements) |r| try w.print("requires   {f} (not supported)\n", .{clean(r.string)});
    for (v.doc.segments.slice()) |s| {
        try w.print("segment {d}: {f}, offset {d}, ", .{ s.id, clean(s.type), s.offset });
        if (s.size) |n| try w.print("size {d}", .{n}) else try w.writeAll("to the end");
        if (s.sector_size != 0) try w.print(", {f}, sector {d}, iv {d}", .{ clean(s.encryption), s.sector_size, s.iv_tweak });
        if (s.integrity) try w.writeAll(", integrity (not supported)");
        if (s.backup) try w.writeAll(", backup");
        try w.writeByte('\n');
    }
    for (v.doc.keyslots.slice()) |k| {
        try w.print("key slot {d}: {f}, {d}-bit key, priority {s}, area {d}+{d}", .{ k.id, clean(k.type), @as(u64, k.key_size) * 8, @tagName(k.priority), k.area.offset, k.area.size });
        if (k.unlock) |u| {
            switch (u.kdf) {
                .pbkdf2 => |p| try w.print(", pbkdf2-{s} {d} iterations", .{ p.hash.name(), p.iterations }),
                .argon2 => |p| try w.print(", {s} time {d} memory {d} KiB lanes {d}", .{ @tagName(p.variant), p.time, p.memory_kib, p.lanes }),
            }
            try w.print(", af {s}\n", .{u.af_hash.name()});
        } else try w.writeAll(" (not supported)\n");
    }
    for (v.doc.digests.slice()) |g| if (g.check) |c| try w.print("digest {d}: pbkdf2-{s} {d} iterations\n", .{ g.id, c.hash.name(), c.iterations });
    try w.print("tokens     {d}\n", .{v.doc.token_count});
    try w.flush();
}
