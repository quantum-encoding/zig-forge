//! Damages files at random and decrypts them, with every buffer against a page that cannot be
//! read: fuzz SECONDS [SEED]. It stops at a crash, or when something is handed out that is not
//! the start of what was encrypted.

const std = @import("std");
const age = @import("zig_age");
const guard = @import("guard");
const vectors = @import("vectors").all;

const Sample = struct {
    bytes: []const u8,
    /// Of files made here. The vectors share keys, so their chunks fit into one another.
    plain: ?[]const u8,
};

const file_key: age.FileKey = "YELLOW SUBMARINE".*;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const seconds = try std.fmt.parseInt(i64, if (args.len > 1) args[1] else "10", 10);
    const seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 1;
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var fixed = Fixed{ .random = r };
    const entropy: age.Entropy = .{ .context = &fixed, .fillFn = Fixed.fill };

    const x: age.x25519.Identity = try .generate(entropy);
    const h: age.hybrid.Identity = try .generate(entropy);
    const ssh: age.ssh_ed25519.Identity = try .fromFile(arena, @embedFile("ssh-key"), null);
    const sr = ssh.toRecipient();
    const xr = x.toRecipient();
    const hr = h.toRecipient();
    const s: age.scrypt.Recipient = .{ .passphrase = "password", .work_factor = 1 };
    // The vectors' own work factor is 10; more only costs time.
    const si: age.scrypt.Identity = .{ .passphrase = "password", .max_work_factor = 10 };
    const identities = [_]age.Identity{ x.identity(), h.identity(), ssh.identity(), si.identity() };

    var samples: std.ArrayList(Sample) = .empty;
    for (vectors) |v| {
        const at = std.mem.indexOf(u8, v[1], "\n\n") orelse continue;
        if (v[1].len < 20_000) try samples.append(arena, .{ .bytes = v[1][at + 2 ..], .plain = null });
    }
    for ([_]usize{ 0, 1, 100, 65535, 65536, 65537, 140_000 }) |n| {
        const plain = try arena.alloc(u8, n);
        r.bytes(plain);
        for ([_]age.Recipient{ xr.recipient(), hr.recipient(), sr.recipient(), s.recipient() }) |to| {
            for ([_]bool{ false, true }) |armored| try samples.append(arena, .{
                .bytes = try age.encryptAlloc(arena, plain, &.{to}, entropy, .{ .armor = armored }),
                .plain = plain,
            });
        }
    }

    const start = std.Io.Timestamp.now(init.io, .awake);
    var runs: u64 = 0;
    var whole: u64 = 0;
    var past_header: u64 = 0;
    while (start.durationTo(.now(init.io, .awake)).toSeconds() < seconds) : (runs += 1) {
        const gpa = if (r.boolean()) guard.Place.allocator(.end) else guard.Place.allocator(.start);
        try damagedKey(gpa, r, &.{ &xr.toText(), &x.toText(), &hr.toText(), &h.toText(), &sr.toText() });
        try damagedKeyFile(gpa, r, &sr);
        const sample = samples.items[r.uintLessThan(usize, samples.items.len)];
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(init.gpa);
        try bytes.appendSlice(init.gpa, sample.bytes);
        for (0..r.uintLessThan(usize, 5)) |_| try damage(init.gpa, r, &bytes, samples.items);
        // Otherwise most damage to a header would end at its MAC.
        var remade = false;
        if (r.uintLessThan(u8, 3) == 0) remade = try remakeMac(init.gpa, &bytes);

        const input = try gpa.dupe(u8, bytes.items);
        defer gpa.free(input);
        var in: std.Io.Reader = .fixed(input);
        const known: Known = .{};
        const all = identities ++ [_]age.Identity{.{ .context = &known, .unwrapFn = Known.unwrap }};
        var d = age.Decryptor.init(gpa, &in, if (remade) &all else &identities, .{}) catch continue;
        defer d.deinit();
        past_header += 1;
        var at: usize = 0;
        const complete = while (true) {
            const piece = (d.next() catch break false) orelse break true;
            if (remade) continue;
            const plain = sample.plain orelse continue;
            if (at + piece.len > plain.len or !std.mem.eql(u8, plain[at..][0..piece.len], piece)) @panic("not what was encrypted");
            at += piece.len;
        };
        whole += @intFromBool(complete);
        if (complete and !remade) if (sample.plain) |plain| if (at != plain.len) @panic("cut off and not noticed");
    }
    std.debug.print("seed {d}: {d} runs in {d} s, {d} past the header, {d} complete\n", .{ seed, runs, seconds, past_header, whole });
}

const Fixed = struct {
    random: std.Random,

    fn fill(context: ?*const anyopaque, out: []u8) age.Entropy.Error!void {
        const f: *const Fixed = @ptrCast(@alignCast(context.?));
        f.random.bytes(out);
    }
};

/// Gives the key that remakeMac used.
const Known = struct {
    x: u8 = 0,

    fn unwrap(_: *const anyopaque, _: std.mem.Allocator, _: []const age.Stanza, out: *age.FileKey) age.UnwrapError!bool {
        out.* = file_key;
        return true;
    }
};

/// Keys that are changed a little: what is still a key has to come out as it went in.
fn damagedKey(gpa: std.mem.Allocator, r: std.Random, texts: []const []const u8) !void {
    const whole = texts[r.uintLessThan(usize, texts.len)];
    const at = r.uintAtMost(usize, whole.len);
    const text = switch (r.uintLessThan(u8, 3)) {
        0 => try gpa.dupe(u8, whole[0..at]),
        1 => try gpa.dupe(u8, whole[at..]),
        else => try gpa.dupe(u8, whole),
    };
    defer gpa.free(text);
    for (0..r.uintLessThan(usize, 3)) |_| {
        if (text.len > 0) text[r.uintLessThan(usize, text.len)] = r.int(u8);
    }
    if (age.x25519.Recipient.parse(text)) |k| try same(&k.toText(), text) else |_| {}
    if (age.x25519.Identity.parse(text)) |k| try same(&k.toText(), text) else |_| {}
    if (age.hybrid.Recipient.parse(text)) |k| try same(&k.toText(), text) else |_| {}
    if (age.hybrid.Identity.parse(text)) |k| try same(&k.toText(), text) else |_| {}
    if (age.ssh_ed25519.Recipient.parse(text)) |k| {
        // A tab may stand for the space.
        var words = std.mem.tokenizeAny(u8, text, " \t");
        _ = words.next();
        if (!std.mem.eql(u8, words.next().?, k.toText()["ssh-ed25519 ".len..])) @panic("another key");
    } else |_| {}
}

/// Damages the characters, or the bytes that they stand for.
fn damagedKeyFile(gpa: std.mem.Allocator, r: std.Random, whole: *const age.ssh_ed25519.Recipient) !void {
    const files = [_][]const u8{ @embedFile("ssh-key"), @embedFile("ssh-key-pw") };
    const file = std.mem.trimEnd(u8, files[r.uintLessThan(usize, files.len)], "\n");
    const first = std.mem.indexOfScalar(u8, file, '\n').? + 1;
    const last = std.mem.lastIndexOfScalar(u8, file, '\n').?;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    if (r.boolean()) {
        try out.appendSlice(gpa, file[0..r.uintAtMost(usize, file.len)]);
        for (0..r.uintLessThan(usize, 3)) |_| {
            if (out.items.len > 0) out.items[r.uintLessThan(usize, out.items.len)] = r.int(u8);
        }
    } else {
        var blob: [1024]u8 = undefined;
        var n: usize = 0;
        const decoder = std.base64.standard.decoderWithIgnore("\n");
        n = try decoder.decode(&blob, file[first..last]);
        for (0..1 + r.uintLessThan(usize, 3)) |_| blob[r.uintLessThan(usize, n)] = r.int(u8);
        if (r.uintLessThan(u8, 4) == 0) n = r.uintAtMost(usize, n);
        var text: [1400]u8 = undefined;
        try out.appendSlice(gpa, file[0..first]);
        const encoded = std.base64.standard.Encoder.encode(&text, blob[0..n]);
        var i: usize = 0;
        while (i < encoded.len) : (i += 70) {
            try out.appendSlice(gpa, encoded[i..@min(i + 70, encoded.len)]);
            try out.append(gpa, '\n');
        }
        try out.appendSlice(gpa, file[last + 1 ..]);
    }
    if (age.ssh_ed25519.Identity.recipientOfFile(gpa, out.items)) |_| {} else |_| {}
    // Without a passphrase, so that no damaged number of rounds is worked through.
    if (age.ssh_ed25519.Identity.fromFile(gpa, out.items, null)) |id| {
        if (!std.mem.eql(u8, &id.toRecipient().montgomery, &whole.montgomery)) @panic("another key");
    } else |_| {}
}

fn same(a: []const u8, b: []const u8) !void {
    if (!std.ascii.eqlIgnoreCase(a, b)) @panic("another key");
}

fn remakeMac(gpa: std.mem.Allocator, bytes: *std.ArrayList(u8)) !bool {
    const at = std.mem.indexOf(u8, bytes.items, "\n---") orelse return false;
    const text = bytes.items[0 .. at + 4];
    if (std.mem.startsWith(u8, text, age.armor.begin[0..4])) return false;
    const mac = age.header.computeMac(&file_key, text);
    var line: [45]u8 = undefined;
    line[0] = ' ';
    _ = std.base64.standard_no_pad.Encoder.encode(line[1..44], &mac);
    line[44] = '\n';
    const end = std.mem.indexOfScalarPos(u8, bytes.items, at + 1, '\n') orelse bytes.items.len - 1;
    try bytes.replaceRange(gpa, at + 4, end + 1 - (at + 4), &line);
    return true;
}

fn damage(gpa: std.mem.Allocator, r: std.Random, bytes: *std.ArrayList(u8), samples: []const Sample) !void {
    if (bytes.items.len == 0) return;
    // Mostly near the start, where the header is.
    const reach = if (r.boolean()) @min(bytes.items.len, 300) else bytes.items.len;
    const at = r.uintLessThan(usize, reach);
    const n = @min(bytes.items.len - at, 1 + r.uintLessThan(usize, if (r.boolean()) 4 else 70_000));
    switch (r.uintLessThan(u8, 8)) {
        0 => bytes.items[at] ^= @as(u8, 1) << r.int(u3),
        1 => bytes.items[at] = "\n\r -> \x00\xff=1A"[r.uintLessThan(usize, 10)],
        2 => try bytes.replaceRange(gpa, at, n, ""),
        3 => {
            const piece = try gpa.dupe(u8, bytes.items[at..][0..n]);
            defer gpa.free(piece);
            try bytes.insertSlice(gpa, r.uintAtMost(usize, bytes.items.len), piece);
        },
        4 => bytes.shrinkRetainingCapacity(at),
        5 => {
            const other = samples[r.uintLessThan(usize, samples.len)].bytes;
            if (other.len == 0) return;
            const from = r.uintLessThan(usize, other.len);
            try bytes.insertSlice(gpa, at, other[from..][0..@min(n, other.len - from)]);
        },
        6 => {
            // Two chunks change places.
            const sealed = 65552;
            if (bytes.items.len < 2 * sealed) return;
            const base = bytes.items.len % sealed;
            for (bytes.items[base..][0..sealed], bytes.items[base + sealed ..][0..sealed]) |*a, *b| std.mem.swap(u8, a, b);
        },
        else => try bytes.appendSlice(gpa, "\n \x00A"[0 .. 1 + r.uintLessThan(usize, 4)]),
    }
}
