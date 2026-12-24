//! Event tickets: signed by the organizer, each hidden in a layer of one picture under
//! its own password.
//!
//! A ticket is text, one field a line, in this order and nothing else:
//!
//!   ZSSS_TICKET_V2
//!   event_id=...
//!   ticket_id=...          32 random hex digits
//!   issued_at=...          Unix time, decimal
//!   seat=...               optional
//!   tier=...               optional
//!   expires_at=...         optional; the ticket is valid before this Unix time
//!   signature=...          Ed25519 (RFC 8032), 128 hex digits, of every byte before this line
//!
//! The signature says who issued a ticket and that no field was changed. Whoever checks one
//! needs the organizer's public key from somewhere they trust; nothing in a picture vouches
//! for a key. It does not say that a ticket is used once: a password can be passed on, so
//! the door must keep a list of the ticket IDs it has let in.

const std = @import("std");
const crypto = std.crypto;
const mem = std.mem;
const Allocator = mem.Allocator;
const Ed25519 = crypto.sign.Ed25519;
const stego = @import("stego.zig");

/// One for each layer.
pub const MAX_TICKETS_PER_IMAGE = 256;

pub const Seed = [Ed25519.KeyPair.seed_length]u8;
pub const PublicKey = [Ed25519.PublicKey.encoded_length]u8;

const header = "ZSSS_TICKET_V2";
const signature_digits = Ed25519.Signature.encoded_length * 2;

pub const Ticket = struct {
    event_id: []const u8,
    ticket_id: []const u8,
    issued_at: i64,
    seat: ?[]const u8 = null,
    tier: ?[]const u8 = null,
    expires_at: ?i64 = null,

    /// The signed text.
    pub fn sign(self: Ticket, allocator: Allocator, seed: Seed) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const w = &out.writer;
        try w.writeAll(header ++ "\n");
        try field(w, "event_id", self.event_id);
        try field(w, "ticket_id", self.ticket_id);
        try w.print("issued_at={d}\n", .{self.issued_at});
        if (self.seat) |seat| try field(w, "seat", seat);
        if (self.tier) |tier| try field(w, "tier", tier);
        if (self.expires_at) |time| try w.print("expires_at={d}\n", .{time});

        var pair = try Ed25519.KeyPair.generateDeterministic(seed);
        defer crypto.secureZero(u8, &pair.secret_key.bytes);
        const signature = try pair.sign(out.written(), null);
        try w.print("signature={x}\n", .{&signature.toBytes()});
        return out.toOwnedSlice();
    }

    fn field(w: *std.Io.Writer, name: []const u8, value: []const u8) !void {
        if (!isFieldText(value)) return error.InvalidTicketField;
        try w.print("{s}={s}\n", .{ name, value });
    }
};

/// Text with no control characters, which could start another field, and none that change
/// the direction of writing, which could make a ticket look like another one.
fn isFieldText(value: []const u8) bool {
    if (value.len == 0) return false;
    var letters = (std.unicode.Utf8View.init(value) catch return false).iterator();
    while (letters.nextCodepoint()) |c| switch (c) {
        0...0x1F, 0x7F...0x9F, 0x61C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069 => return false,
        else => {},
    };
    return true;
}

/// A ticket's text taken apart. The fields point into it and mean nothing until
/// `signedBy` says yes.
pub const Parsed = struct {
    ticket: Ticket,
    message: []const u8,
    signature: Ed25519.Signature,

    pub fn signedBy(self: *const Parsed, organizer: PublicKey) bool {
        const key = Ed25519.PublicKey.fromBytes(organizer) catch return false;
        self.signature.verify(self.message, key) catch return false;
        return true;
    }
};

pub fn parse(text: []const u8) error{NotATicket}!Parsed {
    var lines: Lines = .{ .text = text };
    if (!mem.eql(u8, try lines.next(), header)) return error.NotATicket;
    const event_id = try lines.value("event_id") orelse return error.NotATicket;
    const ticket_id = try lines.value("ticket_id") orelse return error.NotATicket;
    const issued_at = try lines.time("issued_at") orelse return error.NotATicket;
    const seat = try lines.value("seat");
    const tier = try lines.value("tier");
    const expires_at = try lines.time("expires_at");
    const message = text[0..lines.at];
    const digits = try lines.value("signature") orelse return error.NotATicket;
    if (lines.at != text.len or digits.len != signature_digits) return error.NotATicket;
    var signature: [Ed25519.Signature.encoded_length]u8 = undefined;
    _ = std.fmt.hexToBytes(&signature, digits) catch return error.NotATicket;
    return .{
        .ticket = .{ .event_id = event_id, .ticket_id = ticket_id, .issued_at = issued_at, .seat = seat, .tier = tier, .expires_at = expires_at },
        .message = message,
        .signature = .fromBytes(signature),
    };
}

const Lines = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Lines) error{NotATicket}![]const u8 {
        const end = mem.findScalarPos(u8, self.text, self.at, '\n') orelse return error.NotATicket;
        defer self.at = end + 1;
        return self.text[self.at..end];
    }

    /// The value when the next line is this field; otherwise null, and the line stays.
    fn value(self: *Lines, comptime name: []const u8) error{NotATicket}!?[]const u8 {
        if (!mem.startsWith(u8, self.text[self.at..], name ++ "=")) return null;
        const text = (try self.next())[name.len + 1 ..];
        return if (isFieldText(text)) text else error.NotATicket;
    }

    /// Only the digits `sign` writes: parseInt alone also takes "+1" and "1_0".
    fn time(self: *Lines, comptime name: []const u8) error{NotATicket}!?i64 {
        const digits = try self.value(name) orelse return null;
        const number = std.fmt.parseInt(i64, digits, 10) catch return error.NotATicket;
        var buf: [20]u8 = undefined;
        const again = std.fmt.bufPrint(&buf, "{d}", .{number}) catch unreachable;
        return if (mem.eql(u8, again, digits)) number else error.NotATicket;
    }
};

pub const Verdict = enum {
    valid,
    /// Signed by the organizer, but its time is over.
    expired,
    /// Signed by the organizer, for another event.
    other_event,
    /// Not signed by this organizer, or changed since.
    not_signed,
};

/// What to check a ticket against.
pub const Check = struct {
    organizer: PublicKey,
    /// Unix time.
    now: i64,
    /// Null takes any event of the organizer.
    event_id: ?[]const u8,

    pub fn of(self: Check, parsed: *const Parsed) Verdict {
        if (!parsed.signedBy(self.organizer)) return .not_signed;
        if (self.event_id) |event| if (!mem.eql(u8, event, parsed.ticket.event_id)) return .other_event;
        if (parsed.ticket.expires_at) |time| if (self.now >= time) return .expired;
        return .valid;
    }
};

pub const Found = struct {
    /// The ticket's text, which `parsed` points into.
    text: []u8,
    parsed: Parsed,
    layer: u8,
    /// Null without a `Check`.
    verdict: ?Verdict,

    pub fn deinit(self: *Found, allocator: Allocator) void {
        allocator.free(self.text);
    }
};

/// The ticket a password opens, whichever layer it is in; null when there is none. If one
/// password opens several, the first valid one, or else the first.
pub fn find(allocator: Allocator, png_data: []const u8, password: []const u8, check: ?Check) !?Found {
    var image = try stego.decodePng(allocator, png_data);
    defer image.deinit();
    if (stego.capacityOf(image.pixels.len, 0) < stego.HEADER_SIZE) return null;
    var root = try stego.rootOf(allocator, password, image.pixels);
    defer crypto.secureZero(u8, &root);

    var best: ?Found = null;
    errdefer if (best) |*found| found.deinit(allocator);
    for (0..MAX_TICKETS_PER_IMAGE) |i| {
        const layer: u8 = @intCast(i);
        const text = stego.find(allocator, image.pixels, &root, layer) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Another password's layer, no layer, or a damaged one.
            else => continue,
        };
        const parsed = parse(text) catch {
            allocator.free(text);
            continue;
        };
        const verdict = if (check) |c| c.of(&parsed) else null;
        if (best == null or verdict == .valid) {
            if (best) |*found| found.deinit(allocator);
            best = .{ .text = text, .parsed = parsed, .layer = layer, .verdict = verdict };
        } else allocator.free(text);
        if (verdict == null or verdict == .valid) break;
    }
    return best;
}

pub const Issue = struct {
    ticket: Ticket,
    password: []const u8,
    layer: u8,
};

/// Sign tickets and hide each in its layer. All of them are in the picture that comes back,
/// and have been read back from it, or there is an error and no picture.
pub fn issue(allocator: Allocator, png_data: []const u8, seed: Seed, issues: []const Issue) ![]u8 {
    var taken: std.StaticBitSet(MAX_TICKETS_PER_IMAGE) = .empty;
    for (issues) |one| {
        if (taken.isSet(one.layer)) return error.DuplicateLayer;
        taken.set(one.layer);
        if (one.password.len == 0) return stego.StegoError.InvalidPassword;
    }
    var image = try stego.decodePng(allocator, png_data);
    defer image.deinit();
    // encodePng cannot keep an indexed image's palette.
    if (image.color_type == 3) return stego.StegoError.UnsupportedPng;

    const roots = try allocator.alloc(stego.Root, issues.len);
    defer {
        crypto.secureZero(u8, mem.sliceAsBytes(roots));
        allocator.free(roots);
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const texts = try arena.allocator().alloc([]const u8, issues.len);
    for (issues, texts) |one, *text| {
        text.* = try one.ticket.sign(arena.allocator(), seed);
        // Before any stretching, which takes a while for many tickets.
        if (text.len + stego.HEADER_SIZE > stego.capacityOf(image.pixels.len, one.layer)) return stego.StegoError.ImageTooSmall;
    }
    for (issues, texts, roots) |one, text, *root| {
        root.* = try stego.rootOf(allocator, one.password, image.pixels);
        try stego.hide(allocator, image.pixels, text, root, one.layer);
    }
    const png = try stego.encodePng(allocator, &image);
    errdefer allocator.free(png);

    var again = try stego.decodePng(allocator, png);
    defer again.deinit();
    for (issues, texts, roots) |one, text, *root| {
        const back = try stego.find(allocator, again.pixels, root, one.layer);
        defer allocator.free(back);
        if (!mem.eql(u8, back, text)) return error.ReadBackFailed;
    }
    return png;
}

/// 32 hex digits from 16 random bytes.
pub fn generateTicketId() ![32]u8 {
    var bytes: [16]u8 = undefined;
    try stego.fillRandomBytes(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

/// Letters and digits that are not mistaken for each other.
const password_letters = "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789";

/// Each letter adds 5.8 bits.
pub fn generatePassword(out: []u8) !void {
    const limit = 256 / password_letters.len * password_letters.len;
    var filled: usize = 0;
    while (filled < out.len) {
        var bytes: [64]u8 = undefined;
        defer crypto.secureZero(u8, &bytes);
        try stego.fillRandomBytes(&bytes);
        for (bytes) |b| {
            if (b >= limit or filled == out.len) continue;
            out[filled] = password_letters[b % password_letters.len];
            filled += 1;
        }
    }
}

pub fn publicKey(seed: Seed) !PublicKey {
    var pair = try Ed25519.KeyPair.generateDeterministic(seed);
    defer crypto.secureZero(u8, &pair.secret_key.bytes);
    return pair.public_key.toBytes();
}

pub fn generateSeed() !Seed {
    var seed: Seed = undefined;
    try stego.fillRandomBytes(&seed);
    return seed;
}

/// The organizer's private key as a file, sealed with a password:
///
///   ZSSS_ORGANIZER_KEY_V1
///   public=...    the public key, 64 hex digits
///   salt=...      16 random bytes, 32 hex digits
///   nonce=...     12 random bytes, 24 hex digits
///   sealed=...    AES-256-GCM of the 32-byte seed and the tag, 96 hex digits
///
/// The AES key is Argon2id of the password and salt, as for pictures. Everything before the
/// "sealed" line is associated data.
pub const KeyFile = struct {
    const Aes = crypto.aead.aes_gcm.Aes256Gcm;
    const first_line = "ZSSS_ORGANIZER_KEY_V1\n";
    const head_len = first_line.len + "public=\n".len + 64 + "salt=\n".len + 32 + "nonce=\n".len + 24;
    pub const len = head_len + "sealed=\n".len + 96;

    pub fn seal(allocator: Allocator, seed: Seed, password: []const u8) ![len]u8 {
        var salt: [16]u8 = undefined;
        var nonce: [Aes.nonce_length]u8 = undefined;
        try stego.fillRandomBytes(&salt);
        try stego.fillRandomBytes(&nonce);
        var key = try stego.stretch(allocator, password, &salt);
        defer crypto.secureZero(u8, &key);
        var out: [len]u8 = undefined;
        _ = std.fmt.bufPrint(&out, first_line ++ "public={x}\nsalt={x}\nnonce={x}\n", .{ &try publicKey(seed), &salt, &nonce }) catch unreachable;
        var sealed: [seed.len + Aes.tag_length]u8 = undefined;
        Aes.encrypt(sealed[0..seed.len], sealed[seed.len..], &seed, out[0..head_len], nonce, key);
        _ = std.fmt.bufPrint(out[head_len..], "sealed={x}\n", .{&sealed}) catch unreachable;
        return out;
    }

    pub fn open(allocator: Allocator, file: []const u8, password: []const u8) !Seed {
        if (file.len != len) return error.NotAKeyFile;
        var at: usize = 0;
        if (!mem.eql(u8, try take(file, &at, first_line.len), first_line)) return error.NotAKeyFile;
        const public = try hexLine(32, "public=", file, &at);
        const salt = try hexLine(16, "salt=", file, &at);
        const nonce = try hexLine(Aes.nonce_length, "nonce=", file, &at);
        const sealed = try hexLine(32 + Aes.tag_length, "sealed=", file, &at);
        var key = try stego.stretch(allocator, password, &salt);
        defer crypto.secureZero(u8, &key);
        var seed: Seed = undefined;
        Aes.decrypt(&seed, sealed[0..32], sealed[32..].*, file[0..head_len], nonce, key) catch return error.WrongPassword;
        if (!mem.eql(u8, &try publicKey(seed), &public)) return error.NotAKeyFile;
        return seed;
    }

    fn take(file: []const u8, at: *usize, n: usize) error{NotAKeyFile}![]const u8 {
        if (n > file.len - at.*) return error.NotAKeyFile;
        defer at.* += n;
        return file[at.*..][0..n];
    }

    fn hexLine(comptime n: usize, name: []const u8, file: []const u8, at: *usize) error{NotAKeyFile}![n]u8 {
        if (!mem.eql(u8, try take(file, at, name.len), name)) return error.NotAKeyFile;
        var out: [n]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, try take(file, at, n * 2)) catch return error.NotAKeyFile;
        if (!mem.eql(u8, try take(file, at, 1), "\n")) return error.NotAKeyFile;
        return out;
    }
};

// =============================================================================
// Tests
// =============================================================================

const testing = std.testing;
const test_seed: Seed = @splat(7);
const test_ticket: Ticket = .{ .event_id = "EVENT-1", .ticket_id = "00112233445566778899aabbccddeeff", .issued_at = 1000, .seat = "A-1", .tier = "Gäste", .expires_at = 2000 };

test "a signed ticket reads back, and the verdict follows signer, event and time" {
    const a = testing.allocator;
    const text = try test_ticket.sign(a, test_seed);
    defer a.free(text);
    const parsed = try parse(text);
    try testing.expectEqualDeep(test_ticket, parsed.ticket);

    const organizer = try publicKey(test_seed);
    const Case = struct { Check, Verdict };
    for ([_]Case{
        .{ .{ .organizer = organizer, .now = 1999, .event_id = "EVENT-1" }, .valid },
        .{ .{ .organizer = organizer, .now = 1999, .event_id = null }, .valid },
        .{ .{ .organizer = organizer, .now = 2000, .event_id = "EVENT-1" }, .expired },
        .{ .{ .organizer = organizer, .now = 1999, .event_id = "EVENT-10" }, .other_event },
        .{ .{ .organizer = try publicKey(@splat(8)), .now = 1999, .event_id = "EVENT-1" }, .not_signed },
        .{ .{ .organizer = @splat(0), .now = 1999, .event_id = "EVENT-1" }, .not_signed },
        // The identity point, under which other libraries have accepted signatures.
        .{ .{ .organizer = [_]u8{1} ++ @as([31]u8, @splat(0)), .now = 1999, .event_id = "EVENT-1" }, .not_signed },
    }) |case| try testing.expectEqual(case[1], case[0].of(&parsed));
}

test "no change to a ticket keeps it signed" {
    const a = testing.allocator;
    const text = try test_ticket.sign(a, test_seed);
    defer a.free(text);
    const organizer = try publicKey(test_seed);
    for (0..text.len) |i| for (0..8) |bit| {
        text[i] ^= @as(u8, 1) << @intCast(bit);
        defer text[i] ^= @as(u8, 1) << @intCast(bit);
        const parsed = parse(text) catch continue;
        // Upper and lower case hex digits are the same signature.
        if (i >= text.len - 1 - signature_digits and bit == 5 and std.ascii.isAlphabetic(text[i])) continue;
        try testing.expect(!parsed.signedBy(organizer));
    };
}

test "text that is not exactly a ticket is refused" {
    const zeros: [signature_digits]u8 = @splat('0');
    const sig = "signature=" ++ zeros ++ "\n";
    const good = "ZSSS_TICKET_V2\nevent_id=E\nticket_id=T\nissued_at=1\n";
    _ = try parse(good ++ sig);
    for ([_][]const u8{
        "",
        good,
        good ++ sig ++ "\n",
        good ++ sig ++ "seat=1\n",
        good ++ "signature=00\n",
        good ++ "extra=1\n" ++ sig,
        good ++ "tier=1\nseat=1\n" ++ sig,
        good ++ "seat=1\nseat=2\n" ++ sig,
        good ++ "seat=\n" ++ sig,
        good ++ "seat=\xff\n" ++ sig,
        good ++ "expires_at=never\n" ++ sig,
        good ++ "expires_at=1_0\n" ++ sig,
        good ++ "expires_at=+1\n" ++ sig,
        good ++ "expires_at=01\n" ++ sig,
        good ++ "expires_at=99999999999999999999\n" ++ sig,
        "ZSSS_TICKET_V2\nticket_id=T\nissued_at=1\n" ++ sig,
        "ZSSS_TICKET_V1\nevent_id=E\nticket_id=T\nissued_at=1\nsignature=x\n",
    }) |text| try testing.expectError(error.NotATicket, parse(text));
}

test "a field cannot carry another field" {
    for ([_][]const u8{ "A\nexpires_at=9", "A\r", "", "\xff", "A\x7f", "A\u{9b}2J", "A\u{202e}1" }) |bad| {
        var ticket = test_ticket;
        ticket.seat = bad;
        try testing.expectError(error.InvalidTicketField, ticket.sign(testing.allocator, test_seed));
    }
}

fn testPicture(allocator: Allocator, size: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, size * size * 3);
    defer allocator.free(pixels);
    for (pixels, 0..) |*p, i| p.* = @truncate(i *% 7);
    var image: stego.PngImage = .{ .width = size, .height = size, .bit_depth = 8, .color_type = 2, .pixels = pixels, .allocator = allocator };
    return stego.encodePng(allocator, &image);
}

test "tickets in one picture are found by their own password only" {
    const a = testing.allocator;
    const png = try testPicture(a, 1024);
    defer a.free(png);
    var second = test_ticket;
    second.ticket_id = "second";
    const out = try issue(a, png, test_seed, &.{ .{ .ticket = test_ticket, .password = "one", .layer = 0 }, .{ .ticket = second, .password = "two", .layer = 255 } });
    defer a.free(out);
    const check: Check = .{ .organizer = try publicKey(test_seed), .now = 0, .event_id = "EVENT-1" };
    var found = (try find(a, out, "two", check)).?;
    defer found.deinit(a);
    try testing.expectEqual(255, found.layer);
    try testing.expectEqual(.valid, found.verdict);
    try testing.expectEqualStrings("second", found.parsed.ticket.ticket_id);
    try testing.expectEqual(null, try find(a, out, "three", check));

    // Someone who knows a password but not the key cannot put a ticket of their own there.
    const forged = try issue(a, out, @splat(8), &.{.{ .ticket = test_ticket, .password = "mine", .layer = 9 }});
    defer a.free(forged);
    var bad = (try find(a, forged, "mine", check)).?;
    defer bad.deinit(a);
    try testing.expectEqual(.not_signed, bad.verdict);
}

test "tickets that do not all fit are refused, and so is a layer given twice" {
    const a = testing.allocator;
    const png = try testPicture(a, 300);
    defer a.free(png);
    try testing.expectError(error.ImageTooSmall, issue(a, png, test_seed, &.{.{ .ticket = test_ticket, .password = "p", .layer = 0 }}));
    try testing.expectError(error.DuplicateLayer, issue(a, png, test_seed, &.{ .{ .ticket = test_ticket, .password = "p", .layer = 1 }, .{ .ticket = test_ticket, .password = "q", .layer = 1 } }));
}

test "the organizer's key file opens with its password and nothing else" {
    const a = testing.allocator;
    var file = try KeyFile.seal(a, test_seed, "organizer password");
    try testing.expectEqual(test_seed, try KeyFile.open(a, &file, "organizer password"));
    try testing.expectError(error.WrongPassword, KeyFile.open(a, &file, "Organizer password"));
    try testing.expectError(error.NotAKeyFile, KeyFile.open(a, file[1..], "organizer password"));
    // The public line is bound to the sealed key.
    const digit = &file[KeyFile.first_line.len + "public=".len];
    digit.* = if (digit.* == '0') '1' else '0';
    try testing.expectError(error.WrongPassword, KeyFile.open(a, &file, "organizer password"));
}

test "generated passwords and ticket IDs" {
    var password: [200]u8 = undefined;
    try generatePassword(&password);
    for (password) |c| try testing.expect(mem.findScalar(u8, password_letters, c) != null);
    try testing.expect(!mem.eql(u8, &try generateTicketId(), &try generateTicketId()));
}
