//! The textual header: version, stanzas, MAC.

const std = @import("std");
const Allocator = std.mem.Allocator;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const types = @import("types.zig");
const wrap = @import("wrap.zig");
const secret = @import("secret.zig");
const Source = @import("armor.zig").Source;
const Stanza = types.Stanza;

pub const intro = "age-encryption.org/v1\n";
const intro_any = "age-encryption.org/";
const columns = 64;
const base64 = std.base64.standard_no_pad;
const mac_length = HmacSha256.mac_length;
const mac_line_length = "--- ".len + base64.Encoder.calcSize(mac_length) + 1;

/// age 1.4.0 has the same.
pub const Limits = struct {
    bytes: usize = 2 << 20,
    stanzas: usize = 1024,
    /// With the type.
    arguments: usize = 129,
};

pub const Error = Source.Error || error{
    OutOfMemory,
    /// Does not start like an age file.
    NotAnAgeFile,
    /// An age file of another version than v1.
    UnsupportedVersion,
    /// It ends in the header, or in the nonce after it.
    TruncatedHeader,
    MalformedHeader,
    /// Over one of the limits.
    HeaderTooLarge,
};

pub const Header = struct {
    arena: std.heap.ArenaAllocator.State,
    /// What the MAC is of: everything up to and including "---".
    text: []const u8,
    stanzas: []const Stanza,
    mac: [mac_length]u8,

    /// Takes nothing after the header from the source.
    pub fn read(gpa: Allocator, source: *Source, limits: Limits) Error!Header {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        var text: std.ArrayList(u8) = .empty;
        while (true) {
            const start = text.items.len;
            while (true) {
                const c = try source.byte() orelse {
                    if (start == 0 and !std.mem.startsWith(u8, intro, text.items)) return error.NotAnAgeFile;
                    return if (text.items.len == 0) error.NotAnAgeFile else error.TruncatedHeader;
                };
                if (text.items.len >= limits.bytes) return error.HeaderTooLarge;
                try text.append(arena, c);
                if (c == '\n') break;
                // Something else than an age file need not have lines.
                if (start == 0 and text.items.len >= intro.len) break;
            }
            const line = text.items[start..];
            if (start == 0) {
                if (std.mem.eql(u8, line, intro)) continue;
                return if (std.mem.startsWith(u8, line, intro_any)) error.UnsupportedVersion else error.NotAnAgeFile;
            }
            if (std.mem.startsWith(u8, line, "---")) {
                if (line.len != mac_line_length or line[3] != ' ') return error.MalformedHeader;
                var mac: [mac_length]u8 = undefined;
                base64.Decoder.decode(&mac, line[4 .. line.len - 1]) catch return error.MalformedHeader;
                const covered = text.items[0 .. start + 3];
                const stanzas = try parse(arena, covered[intro.len .. covered.len - 3], limits);
                return .{ .arena = arena_state.state, .text = covered, .stanzas = stanzas, .mac = mac };
            }
        }
    }

    pub fn deinit(h: *Header, gpa: Allocator) void {
        h.arena.promote(gpa).deinit();
        h.* = undefined;
    }

    pub fn authentic(h: *const Header, file_key: *const types.FileKey) bool {
        const want = computeMac(file_key, h.text);
        return std.crypto.timing_safe.eql([mac_length]u8, want, h.mac);
    }
};

/// `text` is whole lines.
fn parse(arena: Allocator, text: []const u8, limits: Limits) Error![]const Stanza {
    var stanzas: std.ArrayList(Stanza) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // After the last line feed.
        if (lines.index == null) break;
        if (!std.mem.startsWith(u8, line, "-> ")) return error.MalformedHeader;
        if (stanzas.items.len == limits.stanzas) return error.HeaderTooLarge;
        var args: std.ArrayList([]const u8) = .empty;
        var words = std.mem.splitScalar(u8, line[3..], ' ');
        while (words.next()) |word| {
            if (!validArgument(word)) return error.MalformedHeader;
            if (args.items.len == limits.arguments) return error.HeaderTooLarge;
            try args.append(arena, word);
        }
        try stanzas.append(arena, .{ .type = args.items[0], .args = args.items[1..], .body = try parseBody(arena, &lines) });
    }
    if (stanzas.items.len == 0) return error.MalformedHeader;
    return stanzas.items;
}

fn parseBody(arena: Allocator, lines: *std.mem.SplitIterator(u8, .scalar)) Error![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    while (true) {
        const line = lines.next() orelse return error.MalformedHeader;
        if (lines.index == null or line.len > columns) return error.MalformedHeader;
        var bytes: [columns / 4 * 3]u8 = undefined;
        const n = base64.Decoder.calcSizeForSlice(line) catch return error.MalformedHeader;
        base64.Decoder.decode(bytes[0..n], line) catch return error.MalformedHeader;
        try body.appendSlice(arena, bytes[0..n]);
        if (line.len < columns) return body.items;
    }
}

fn validArgument(word: []const u8) bool {
    for (word) |c| if (c < 33 or c > 126) return false;
    return word.len != 0;
}

pub fn computeMac(file_key: *const types.FileKey, text: []const u8) [mac_length]u8 {
    var prk = wrap.Hkdf.extract("", file_key);
    defer secret.wipe(&prk);
    var key: [32]u8 = undefined;
    defer secret.wipe(&key);
    wrap.Hkdf.expand(&key, "header", prk);
    var mac: [mac_length]u8 = undefined;
    HmacSha256.create(&mac, text, &key);
    return mac;
}

/// For recipients. Arguments are characters from '!' to '~', at least one of them.
pub fn writeStanza(w: *std.Io.Writer, args: []const []const u8, body: []const u8) std.Io.Writer.Error!void {
    std.debug.assert(args.len > 0);
    try w.writeAll("->");
    for (args) |arg| {
        std.debug.assert(validArgument(arg));
        try w.writeByte(' ');
        try w.writeAll(arg);
    }
    try w.writeByte('\n');
    var rest = body;
    while (true) {
        const n = @min(rest.len, columns / 4 * 3);
        var line: [columns]u8 = undefined;
        try w.writeAll(base64.Encoder.encode(&line, rest[0..n]));
        try w.writeByte('\n');
        rest = rest[n..];
        if (n < columns / 4 * 3) return;
    }
}

/// `text` is the version line and the stanzas.
pub fn writeEnd(text: *std.Io.Writer.Allocating, file_key: *const types.FileKey) std.Io.Writer.Error!void {
    try text.writer.writeAll("---");
    const mac = computeMac(file_key, text.written());
    try text.writer.print(" {s}\n", .{&wrap.encodeArgument(mac_length, &mac)});
}
