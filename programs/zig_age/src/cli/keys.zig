//! Recipients and identities as the command line and files have them.

const std = @import("std");
const age = @import("zig_age");
const console = @import("console.zig");
const Console = console.Console;
const quoted = console.quoted;
const Allocator = std.mem.Allocator;

const max_file = 16 << 20;
/// sshd's limit too.
const max_recipient_line = 8 << 10;
/// As in age.
const max_ssh_key = 16 << 10;

pub const Recipient = union(enum) {
    x25519: age.x25519.Recipient,
    hybrid: age.hybrid.Recipient,
    ssh_ed25519: age.ssh_ed25519.Recipient,

    pub fn recipient(r: *const Recipient) age.Recipient {
        return switch (r.*) {
            inline else => |*k| k.recipient(),
        };
    }
};

pub const Error = error{ OutOfMemory, Reported };

/// The keys of a run and where they are kept. The allocator has to erase what it frees.
pub const Keys = struct {
    arena: Allocator,
    io: std.Io,
    console: *const Console,
    /// Only one thing can be read from it.
    stdin_in_use: bool = false,

    fn read(k: *Keys, path: []const u8, what: []const u8) Error![]const u8 {
        const std_in = std.mem.eql(u8, path, "-");
        if (std_in) {
            if (k.stdin_in_use) return k.console.fail("{s} {f}: standard input is used for multiple purposes", .{ what, quoted(path) });
            k.stdin_in_use = true;
        }
        const file = if (std_in) std.Io.File.stdin() else std.Io.Dir.cwd().openFile(k.io, path, .{}) catch |e|
            return k.console.fail("failed to open {s} {f}: {s}", .{ what, quoted(path), console.reason(e) });
        defer if (!std_in) file.close(k.io);
        var r = file.readerStreaming(k.io, try k.arena.alloc(u8, 4096));
        return r.interface.allocRemaining(k.arena, .limited(max_file)) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => k.console.fail("{s} {f} is too long", .{ what, quoted(path) }),
            error.ReadFailed => k.console.fail("failed to read {s} {f}: {s}", .{ what, quoted(path), console.reason(r.err orelse error.InputOutput) }),
        };
    }

    pub fn recipientArgument(k: *Keys, text: []const u8) Error!Recipient {
        return parseRecipient(text) catch |e| switch (e) {
            error.MalformedKey => k.console.fail("malformed recipient {f}", .{quoted(text)}),
            error.UnknownType => {
                if (std.mem.startsWith(u8, text, "github:")) return k.console.failHint("\"github:\" recipients are not supported", .{}, &.{"use a recipients file with -R/--recipients-file"});
                if (std.mem.startsWith(u8, text, "AGE-SECRET-KEY-")) return k.console.fail("-r/--recipient was given an identity, not a recipient", .{});
                return k.console.fail("unknown recipient type: {f}", .{quoted(text)});
            },
            error.Unsupported => k.console.fail("recipients of this type are not supported: {f}", .{quoted(text)}),
        };
    }

    pub fn recipientsFile(k: *Keys, path: []const u8, out: *std.ArrayList(Recipient)) Error!void {
        const text = try k.read(path, "recipients file");
        if (!std.unicode.utf8ValidateSlice(text)) return k.console.fail("recipients file {f} is not valid UTF-8", .{quoted(path)});
        const before = out.items.len;
        var lines: Lines = .init(text);
        while (lines.next()) |line| {
            if (line.len > max_recipient_line) return k.console.fail("{f}: line {d} is too long", .{ quoted(path), lines.number });
            // No part of the line in the message: the file may be another one than was meant.
            const r = parseRecipient(line) catch |e| {
                if (otherSshKey(line)) |kind| {
                    k.console.warning("recipients file {f}: ignoring unsupported SSH key of type {f} at line {d}", .{ quoted(path), quoted(kind), lines.number });
                    continue;
                }
                if (std.mem.startsWith(u8, line, "AGE-")) return k.console.fail("{f}: error at line {d}: apparent identity found in recipients file", .{ quoted(path), lines.number });
                return switch (e) {
                    error.Unsupported => k.console.fail("{f}: the type of the recipient at line {d} is not supported", .{ quoted(path), lines.number }),
                    else => k.console.fail("{f}: malformed recipient at line {d}", .{ quoted(path), lines.number }),
                };
            };
            try out.append(k.arena, r);
        }
        if (out.items.len == before) return k.console.fail("{f}: no recipients found", .{quoted(path)});
    }

    pub fn identityFile(k: *Keys, path: []const u8, out: *std.ArrayList(Identity)) Error!void {
        const text = try k.read(path, "identity file");
        const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
        if (std.mem.startsWith(u8, text, "age-encryption.org/") or std.mem.startsWith(u8, trimmed, age.armor.begin)) {
            const f = try k.arena.create(EncryptedFile);
            f.* = .{ .keys = k, .path = path, .contents = text };
            return out.append(k.arena, .{ .encrypted = f });
        }
        if (std.mem.startsWith(u8, trimmed, "-----BEGIN")) return out.append(k.arena, try k.sshIdentity(path, text));
        const before = out.items.len;
        try k.identities(path, text, out);
        if (out.items.len == before) return k.console.fail("identity file {f}: no identities found", .{quoted(path)});
    }

    fn sshIdentity(k: *Keys, path: []const u8, text: []const u8) Error!Identity {
        const q = quoted(path);
        if (text.len > max_ssh_key) return k.console.fail("identity file {f} is too long", .{q});
        const id = try k.arena.create(age.ssh_ed25519.Identity);
        id.* = age.ssh_ed25519.Identity.fromFile(k.arena, text, null) catch |e| switch (e) {
            error.PassphraseNeeded => {
                const f = try k.arena.create(EncryptedSshKey);
                f.* = .{ .keys = k, .path = path, .text = text, .public = age.ssh_ed25519.Identity.recipientOfFile(k.arena, text) catch |err| return k.badSshKey(path, err) };
                return .{ .encrypted_ssh = f };
            },
            else => return k.badSshKey(path, e),
        };
        return .{ .ssh_ed25519 = id };
    }

    fn badSshKey(k: *Keys, path: []const u8, e: age.ssh_ed25519.Identity.FileError) Error {
        return k.console.fail("identity file {f}: {s}", .{ quoted(path), switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotAKey => "malformed SSH key",
            error.UnsupportedKey => "only Ed25519 keys of SSH are supported",
            error.UnsupportedCipher => "the SSH key is encrypted in a way that is not supported",
            error.PassphraseNeeded => "the passphrase is empty",
            error.WrongPassphrase => "incorrect passphrase",
            error.TooManyRounds => "the SSH key's passphrase needs more work than is allowed",
        } });
    }

    fn noTerminal(k: *Keys) error{Reported} {
        return k.console.fail("could not read passphrase: standard input is not a terminal, and /dev/tty is not available", .{});
    }

    fn badPassphrase(k: *Keys, e: console.Terminal.ReadError) error{Reported} {
        return k.console.fail("could not read passphrase: {s}", .{switch (e) {
            error.NoTerminal => "no terminal",
            error.Canceled => "canceled",
            error.PassphraseTooLong => "it is too long",
            error.InputOutput => "input/output error",
        }});
    }

    /// Lines of keys.
    pub fn identities(k: *Keys, path: []const u8, text: []const u8, out: *std.ArrayList(Identity)) Error!void {
        defer age.secret.burnStack();
        var lines: Lines = .init(text);
        while (lines.next()) |line| {
            const what = if (std.mem.startsWith(u8, line, "AGE-SECRET-KEY-1")) blk: {
                const id = try k.arena.create(age.x25519.Identity);
                id.* = age.x25519.Identity.parse(line) catch break :blk "malformed secret key";
                try out.append(k.arena, .{ .x25519 = id });
                continue;
            } else if (std.mem.startsWith(u8, line, "AGE-SECRET-KEY-PQ-1")) blk: {
                const id = try k.arena.create(age.hybrid.Identity);
                id.* = age.hybrid.Identity.parse(line) catch break :blk "malformed secret key";
                try out.append(k.arena, .{ .hybrid = id });
                continue;
            } else if (std.mem.startsWith(u8, line, "age1"))
                "apparent recipient found in identities file"
            else if (std.mem.startsWith(u8, line, "AGE-PLUGIN-"))
                "plugins are not supported"
            else
                "unknown identity type";
            return k.console.fail("identity file {f}: error at line {d}: {s}", .{ quoted(path), lines.number, what });
        }
    }
};

fn parseRecipient(text: []const u8) error{ MalformedKey, UnknownType, Unsupported }!Recipient {
    const starts = std.mem.startsWith;
    if (starts(u8, text, "age1pq1")) return .{ .hybrid = try .parse(text) };
    if (starts(u8, text, "ssh-ed25519 ")) return .{ .ssh_ed25519 = try .parse(text) };
    if (starts(u8, text, "ssh-")) return error.Unsupported;
    if (!starts(u8, text, "age1")) return error.UnknownType;
    // Plugins, and keys in hardware (age1tag1, age1tagpq1).
    if (std.mem.count(u8, text, "1") > 1) return error.Unsupported;
    return .{ .x25519 = try .parse(text) };
}

/// The type of an SSH public key that is well formed as far as anybody can tell who does not know
/// the type. RSA keys are not among them: age would encrypt to them, and whoever has only such a
/// key should not be left out without an error.
fn otherSshKey(line: []const u8) ?[]const u8 {
    var words = std.mem.splitScalar(u8, line, ' ');
    const kind = words.next().?;
    const encoded = words.next() orelse return null;
    if (std.mem.eql(u8, kind, "ssh-ed25519") or std.mem.eql(u8, kind, "ssh-rsa")) return null;
    const decoder = std.base64.standard.Decoder;
    var bytes: [max_recipient_line]u8 = undefined;
    const n = decoder.calcSizeForSlice(encoded) catch return null;
    if (n < 4 or n > bytes.len) return null;
    decoder.decode(bytes[0..n], encoded) catch return null;
    const length = std.mem.readInt(u32, bytes[0..4], .big);
    if (length > n - 4 or !std.mem.eql(u8, bytes[4..][0..length], kind)) return null;
    return kind;
}

test otherSshKey {
    // OpenSSH's regress/unittests/sshkey/testdata/ecdsa_1.pub has this form.
    const t = std.testing;
    try t.expectEqualStrings("ssh-x", otherSshKey("ssh-x AAAABXNzaC14AAAA comment").?);
    for ([_][]const u8{ "ssh-y AAAABXNzaC14", "ssh-x", "ssh-x AAAA", "ssh-x AAAA/3NzaC14", "ssh-x !", "ssh-rsa AAAAB3NzaC1yc2E=" }) |bad| try t.expectEqual(null, otherSshKey(bad));
}

/// Without comments and empty lines.
const Lines = struct {
    split: std.mem.SplitIterator(u8, .scalar),
    number: usize = 0,

    fn init(text: []const u8) Lines {
        return .{ .split = std.mem.splitScalar(u8, text, '\n') };
    }

    fn next(l: *Lines) ?[]const u8 {
        while (l.split.next()) |whole| {
            l.number += 1;
            const line = if (std.mem.endsWith(u8, whole, "\r")) whole[0 .. whole.len - 1] else whole;
            if (line.len > 0 and line[0] != '#') return line;
        }
        return null;
    }
};

pub const Identity = union(enum) {
    x25519: *age.x25519.Identity,
    hybrid: *age.hybrid.Identity,
    encrypted: *EncryptedFile,
    ssh_ed25519: *age.ssh_ed25519.Identity,
    encrypted_ssh: *EncryptedSshKey,

    pub fn identity(id: Identity) age.Identity {
        return switch (id) {
            inline else => |k| k.identity(),
        };
    }

    pub fn recipients(id: Identity, arena: Allocator, out: *std.ArrayList(Recipient)) Error!void {
        switch (id) {
            .x25519 => |k| try out.append(arena, .{ .x25519 = k.toRecipient() }),
            .hybrid => |k| try out.append(arena, .{ .hybrid = k.toRecipient() }),
            .ssh_ed25519 => |k| try out.append(arena, .{ .ssh_ed25519 = k.toRecipient() }),
            .encrypted_ssh => |f| try out.append(arena, .{ .ssh_ed25519 = f.public }),
            .encrypted => |f| for (try f.open()) |inner| try inner.recipients(arena, out),
        }
    }
};

/// An SSH key with a passphrase, which is asked for only if the file names this key.
pub const EncryptedSshKey = struct {
    keys: *Keys,
    path: []const u8,
    text: []const u8,
    public: age.ssh_ed25519.Recipient,
    id: ?*age.ssh_ed25519.Identity = null,

    pub fn identity(f: *EncryptedSshKey) age.Identity {
        return .{ .context = f, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, gpa: Allocator, stanzas: []const age.Stanza, out: *age.FileKey) age.UnwrapError!bool {
        const f: *EncryptedSshKey = @ptrCast(@alignCast(@constCast(context)));
        if (!try f.public.named(stanzas)) return false;
        const id = f.open() catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Reported => error.IdentityFailed,
        };
        return id.identity().unwrap(gpa, stanzas, out);
    }

    fn open(f: *EncryptedSshKey) Error!*age.ssh_ed25519.Identity {
        if (f.id) |id| return id;
        var buf: [console.max_passphrase]u8 = undefined;
        defer age.secret.wipe(&buf);
        const passphrase = try Passphrase.ask(f.keys, &buf, f.path);
        const id = try f.keys.arena.create(age.ssh_ed25519.Identity);
        id.* = age.ssh_ed25519.Identity.fromFile(f.keys.arena, f.text, passphrase) catch |e| return f.keys.badSshKey(f.path, e);
        f.id = id;
        return id;
    }
};

/// An identity file that is itself encrypted with a passphrase, which is asked for only when
/// the keys before it did not do.
pub const EncryptedFile = struct {
    keys: *Keys,
    path: []const u8,
    contents: []const u8,
    ids: ?[]const Identity = null,

    pub fn identity(f: *EncryptedFile) age.Identity {
        return .{ .context = f, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, gpa: Allocator, stanzas: []const age.Stanza, out: *age.FileKey) age.UnwrapError!bool {
        const f: *EncryptedFile = @ptrCast(@alignCast(@constCast(context)));
        const ids = f.open() catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Reported => error.IdentityFailed,
        };
        for (ids) |id| if (try id.identity().unwrap(gpa, stanzas, out)) return true;
        f.keys.console.warning("encrypted identity file {f} didn't match file's recipients", .{quoted(f.path)});
        return false;
    }

    fn open(f: *EncryptedFile) Error![]const Identity {
        if (f.ids) |ids| return ids;
        const k = f.keys;
        const q = quoted(f.path);
        const ask: Passphrase = .{ .keys = k, .path = f.path };
        const text = age.decryptAlloc(k.arena, f.contents, &.{ask.identity()}, .{}) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.IdentityFailed => error.Reported,
            error.NoMatch => k.console.fail("identity file {f} is encrypted with age but not with a passphrase", .{q}),
            else => k.console.fail("failed to decrypt identity file {f}: {s}", .{ q, describe(e) }),
        };
        var out: std.ArrayList(Identity) = .empty;
        try k.identities(f.path, text, &out);
        if (out.items.len == 0) return k.console.fail("identity file {f}: no identities found", .{q});
        f.ids = out.items;
        return out.items;
    }
};

/// Asks for the passphrase of a file, once it is known to have one.
pub const Passphrase = struct {
    keys: *Keys,
    /// Of an identity file.
    path: ?[]const u8 = null,

    pub fn identity(p: *const Passphrase) age.Identity {
        return .{ .context = p, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, gpa: Allocator, stanzas: []const age.Stanza, out: *age.FileKey) age.UnwrapError!bool {
        const p: *const Passphrase = @ptrCast(@alignCast(context));
        if (stanzas.len != 1 or !std.mem.eql(u8, stanzas[0].type, age.scrypt.stanza_type)) return false;
        var buf: [console.max_passphrase]u8 = undefined;
        defer age.secret.wipe(&buf);
        const text = ask(p.keys, &buf, p.path) catch return error.IdentityFailed;
        const id: age.scrypt.Identity = .{ .passphrase = text };
        if (try id.identity().unwrap(gpa, stanzas, out)) return true;
        p.keys.console.say("{s}: error: incorrect passphrase", .{p.keys.console.name});
        return error.IdentityFailed;
    }

    fn ask(k: *Keys, buf: *[console.max_passphrase]u8, path: ?[]const u8) Error![]const u8 {
        var t = console.Terminal.open(k.io) catch return k.noTerminal();
        defer t.close();
        (if (path) |p| t.print("Enter passphrase for identity file {f}: ", .{quoted(p)}) else t.print("Enter passphrase: ", .{})) catch return k.noTerminal();
        return t.readSecret(buf) catch |e| k.badPassphrase(e);
    }
};

/// For encryption: twice, or made up if it is left empty.
pub fn newPassphrase(k: *Keys, buf: *[console.max_passphrase]u8) Error![]const u8 {
    var t = console.Terminal.open(k.io) catch return k.noTerminal();
    defer t.close();
    t.print("Enter passphrase (leave empty to autogenerate a secure one): ", .{}) catch return k.noTerminal();
    const text = t.readSecret(buf) catch |e| return k.badPassphrase(e);
    if (text.len == 0) {
        const made = generated(k.io, buf) catch |e| return k.console.fail("{s}", .{console.reason(e)});
        t.print("{s}: using autogenerated passphrase \"{s}\"\n", .{ k.console.name, made }) catch return k.noTerminal();
        return made;
    }
    t.print("Confirm passphrase: ", .{}) catch return k.noTerminal();
    var again: [console.max_passphrase]u8 = undefined;
    defer age.secret.wipe(&again);
    const second = t.readSecret(&again) catch |e| return k.badPassphrase(e);
    // Both were typed here: there is nobody to learn anything from the time this takes.
    // zig-lens-ignore: EQL-FOR-SECRETS both sides come from the same person
    if (!std.mem.eql(u8, text, second)) return k.console.fail("passphrases didn't match", .{});
    return text;
}

const word_list = @embedFile("words.txt");
const word_count = 2048;

/// Ten words of 2048: 110 bits.
fn generated(io: std.Io, buf: *[console.max_passphrase]u8) ![]const u8 {
    var random: [10]u16 = undefined;
    defer age.secret.wipe(&random);
    try age.Entropy.fromIo(&io).fill(std.mem.asBytes(&random));
    var n: usize = 0;
    for (random, 0..) |r, i| {
        if (i > 0) {
            buf[n] = '-';
            n += 1;
        }
        const w = word(r % word_count);
        @memcpy(buf[n..][0..w.len], w);
        n += w.len;
    }
    return buf[0..n];
}

fn word(index: usize) []const u8 {
    var words = std.mem.splitScalar(u8, word_list, '\n');
    for (0..index) |_| _ = words.next();
    return words.next().?;
}

test "the word list is BIP 39's" {
    // https://github.com/bitcoin/bips/blob/master/bip-0039/english.txt
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(word_list, &hash, .{});
    try std.testing.expectEqualStrings("2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda", &std.fmt.bytesToHex(hash, .lower));
    try std.testing.expectEqualStrings("abandon", word(0));
    try std.testing.expectEqualStrings("zoo", word(word_count - 1));
}

/// What is wrong with a file.
pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.NotAnAgeFile => "not an age file",
        error.UnsupportedVersion => "unsupported version of the age format",
        error.TruncatedHeader => "the file ends in its header",
        error.MalformedHeader => "malformed header",
        error.HeaderTooLarge => "the header is too large",
        error.MalformedArmor => "malformed armor",
        error.InvalidStanza => "malformed recipient in the header",
        error.HeaderNotAuthentic => "the header has been changed (bad MAC)",
        error.WorkFactorTooHigh => "the passphrase needs more work than is allowed (scrypt work factor over 22)",
        error.NoMatch => "no identity matched any of the recipients",
        error.TruncatedPayload => "the file is cut off",
        error.PayloadNotAuthentic => "failed to decrypt and authenticate payload chunk",
        error.EmptyLastChunk => "the last chunk is empty",
        error.TooManyRecipients => "too many recipients for one file",
        error.InvalidRecipient => "a recipient's key cannot be encrypted to",
        error.IncompatibleRecipients => "these recipients can't be combined in one file",
        error.TrailingData => "data after the end of the file",
        error.ReadFailed => "failed to read the input",
        else => console.reason(e),
    };
}
