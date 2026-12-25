//! Whole files: the header and the payload after it, a piece at a time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const types = @import("types.zig");
const header = @import("header.zig");
const wrap = @import("wrap.zig");
const secret = @import("secret.zig");
const armor = @import("armor.zig");
const scrypt = @import("scrypt.zig");

pub const chunk_length = 64 << 10;
const sealed_length = chunk_length + Aead.tag_length;
const nonce_length = 16;

/// The STREAM construction's place in the file.
const Position = struct {
    /// It cannot run over: that would take 2^88 chunks.
    chunk: u88 = 0,

    fn nonce(p: Position, last: bool) [Aead.nonce_length]u8 {
        var n: [Aead.nonce_length]u8 = undefined;
        std.mem.writeInt(u88, n[0..11], p.chunk, .big);
        n[11] = @intFromBool(last);
        return n;
    }
};

fn payloadKey(out: *[32]u8, file_key: *const types.FileKey, nonce: *const [nonce_length]u8) void {
    var prk = wrap.Hkdf.extract(nonce, file_key);
    defer secret.wipe(&prk);
    wrap.Hkdf.expand(out, "payload", prk);
}

pub const Encryptor = struct {
    gpa: Allocator,
    sink: armor.Sink,
    position: Position = .{},
    secrets: *Secrets,
    len: usize = 0,
    /// Finished, or a write failed: nothing more can be written.
    closed: bool = false,

    /// Not in the struct itself, which leaves copies on the stack when it is returned.
    const Secrets = struct {
        key: [32]u8,
        /// The chunk being filled, and room for its tag.
        chunk: [sealed_length]u8,
    };

    pub const Options = struct { armor: bool = false };
    pub const InitError = types.WrapError || error{
        NoRecipients,
        /// Post-quantum recipients with classic ones, or a passphrase with anything.
        IncompatibleRecipients,
        /// The header would be over the limits that readers have.
        TooManyRecipients,
    };

    /// Writes the header. The recipients are needed only during this call.
    pub fn init(gpa: Allocator, out: *std.Io.Writer, recipients: []const types.Recipient, entropy: types.Entropy, options: Options) InitError!Encryptor {
        return secret.burning(start, .{ gpa, out, recipients, entropy, options });
    }

    fn start(gpa: Allocator, out: *std.Io.Writer, recipients: []const types.Recipient, entropy: types.Entropy, options: Options) InitError!Encryptor {
        if (recipients.len == 0) return error.NoRecipients;
        if (recipients.len > (header.Limits{}).stanzas) return error.TooManyRecipients;
        for (recipients) |r| {
            if (r.mixing != recipients[0].mixing or (r.mixing == .alone and recipients.len > 1)) return error.IncompatibleRecipients;
        }
        const secrets = try gpa.create(Secrets);
        errdefer gpa.destroy(secrets);

        var file_key: types.FileKey = undefined;
        defer secret.wipe(&file_key);
        try entropy.fill(&file_key);

        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        text.writer.writeAll(header.intro) catch return error.OutOfMemory;
        for (recipients) |r| r.wrapFn(r.context, gpa, entropy, &file_key, &text.writer) catch |e| switch (e) {
            error.WriteFailed => return error.OutOfMemory,
            else => return e,
        };
        header.writeEnd(&text, &file_key) catch return error.OutOfMemory;
        const limits: header.Limits = .{};
        if (text.written().len > limits.bytes) return error.TooManyRecipients;

        var nonce: [nonce_length]u8 = undefined;
        try entropy.fill(&nonce);
        payloadKey(&secrets.key, &file_key, &nonce);
        errdefer secret.wipe(&secrets.key);
        var e: Encryptor = .{ .gpa = gpa, .sink = .{ .writer = out, .armored = options.armor }, .secrets = secrets };
        try e.sink.write(text.written());
        try e.sink.write(&nonce);
        return e;
    }

    pub fn deinit(e: *Encryptor) void {
        secret.wipe(e.secrets);
        e.gpa.destroy(e.secrets);
        // Of writes that `finish` did not follow.
        secret.burnStack();
        e.* = undefined;
    }

    pub fn write(e: *Encryptor, bytes: []const u8) std.Io.Writer.Error!void {
        if (e.closed) return error.WriteFailed;
        var rest = bytes;
        while (rest.len > 0) {
            // A full chunk waits until it is known not to be the last.
            if (e.len == chunk_length) try e.seal(false);
            const n = @min(rest.len, chunk_length - e.len);
            @memcpy(e.secrets.chunk[e.len..][0..n], rest[0..n]);
            e.len += n;
            rest = rest[n..];
        }
    }

    /// Once, and nothing after it. A file without it is refused as cut off. The writer is not
    /// flushed.
    pub fn finish(e: *Encryptor) std.Io.Writer.Error!void {
        try secret.burning(seal, .{ e, true });
        e.closed = true;
        secret.wipe(&e.secrets.key);
        try e.sink.finish();
    }

    fn seal(e: *Encryptor, last: bool) std.Io.Writer.Error!void {
        if (e.closed) return error.WriteFailed;
        errdefer e.closed = true;
        const plain = e.secrets.chunk[0..e.len];
        Aead.encrypt(plain, e.secrets.chunk[e.len..][0..Aead.tag_length], plain, "", e.position.nonce(last), e.secrets.key);
        e.position.chunk += 1;
        const sealed = e.secrets.chunk[0 .. e.len + Aead.tag_length];
        e.len = 0;
        try e.sink.write(sealed);
    }
};

pub const Decryptor = struct {
    gpa: Allocator,
    source: armor.Source,
    header: header.Header,
    position: Position = .{},
    buffers: *Buffers,
    state: union(enum) { reading, last, finished, failed: PayloadError } = .reading,

    /// The key is here for the same reason as in the encryptor.
    const Buffers = struct { key: [32]u8, plain: [chunk_length]u8, sealed: [sealed_length]u8 };

    pub const Options = struct {
        format: armor.Source.Format = .detect,
        limits: header.Limits = .{},
    };
    pub const InitError = header.Error || types.UnwrapError || error{
        /// None of the identities can read this file.
        NoMatch,
        /// The file key is right, but the header is not what was written with it.
        HeaderNotAuthentic,
    };
    pub const PayloadError = armor.Source.Error || error{
        /// The end is missing.
        TruncatedPayload,
        PayloadNotAuthentic,
        /// The last chunk has nothing in it, though it is not the only one.
        EmptyLastChunk,
        TrailingData,
    };

    /// Reads the header, and nothing of the payload. The reader needs a buffer and stays with
    /// the caller; the identities are tried in order and needed only during this call.
    pub fn init(gpa: Allocator, in: *std.Io.Reader, identities: []const types.Identity, options: Options) InitError!Decryptor {
        return secret.burning(start, .{ gpa, in, identities, options });
    }

    fn start(gpa: Allocator, in: *std.Io.Reader, identities: []const types.Identity, options: Options) InitError!Decryptor {
        var source: armor.Source = try .init(in, options.format);
        var h: header.Header = try .read(gpa, &source, options.limits);
        errdefer h.deinit(gpa);
        for (h.stanzas) |s| {
            if (h.stanzas.len > 1 and std.mem.eql(u8, s.type, scrypt.stanza_type)) return error.InvalidStanza;
        }

        var file_key: types.FileKey = undefined;
        defer secret.wipe(&file_key);
        for (identities) |id| {
            if (try id.unwrap(gpa, h.stanzas, &file_key)) break;
        } else return error.NoMatch;
        if (!h.authentic(&file_key)) return error.HeaderNotAuthentic;

        var nonce: [nonce_length]u8 = undefined;
        if (try source.read(&nonce) != nonce.len) return error.TruncatedHeader;
        const buffers = try gpa.create(Buffers);
        payloadKey(&buffers.key, &file_key, &nonce);
        return .{ .gpa = gpa, .source = source, .header = h, .buffers = buffers };
    }

    pub fn deinit(d: *Decryptor) void {
        secret.wipe(&d.buffers.plain);
        secret.wipe(&d.buffers.key);
        d.gpa.destroy(d.buffers);
        // Of a file that was not read to its end.
        secret.burnStack();
        d.header.deinit(d.gpa);
        d.* = undefined;
    }

    /// The next piece of the content, good until the next call. It is authentic: it is what was
    /// encrypted at this place in the file. Only null says that the file is complete.
    pub fn next(d: *Decryptor) PayloadError!?[]const u8 {
        switch (d.state) {
            .reading => {},
            .last => return d.end(),
            .finished => return null,
            .failed => |e| return e,
        }
        const plain = d.open() catch |e| return d.fail(e);
        return if (plain.len == 0) d.end() else plain;
    }

    fn open(d: *Decryptor) PayloadError![]const u8 {
        const n = try d.source.read(&d.buffers.sealed);
        if (n < Aead.tag_length) return error.TruncatedPayload;
        if (n == Aead.tag_length and d.position.chunk > 0) return error.EmptyLastChunk;
        const sealed = d.buffers.sealed[0..n];
        // A full chunk may be the last one or not.
        if (n < sealed_length or !d.openAs(sealed, false)) {
            if (!d.openAs(sealed, true)) return error.PayloadNotAuthentic;
            d.state = .last;
        }
        d.position.chunk += 1;
        return d.buffers.plain[0 .. n - Aead.tag_length];
    }

    fn openAs(d: *Decryptor, sealed: []const u8, last: bool) bool {
        const n = sealed.len - Aead.tag_length;
        Aead.decrypt(d.buffers.plain[0..n], sealed[0..n], sealed[n..][0..Aead.tag_length].*, "", d.position.nonce(last), d.buffers.key) catch return false;
        return true;
    }

    fn end(d: *Decryptor) PayloadError!?[]const u8 {
        var more: [1]u8 = undefined;
        const n = d.source.read(&more) catch |e| return d.fail(e);
        if (n != 0) return d.fail(error.TrailingData);
        d.state = .finished;
        secret.wipe(&d.buffers.key);
        secret.burnStack();
        return null;
    }

    fn fail(d: *Decryptor, e: PayloadError) PayloadError {
        d.state = .{ .failed = e };
        secret.wipe(&d.buffers.key);
        secret.burnStack();
        return e;
    }
};

/// For the caller to free.
pub fn encryptAlloc(gpa: Allocator, plain: []const u8, recipients: []const types.Recipient, entropy: types.Entropy, options: Encryptor.Options) Encryptor.InitError![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var e: Encryptor = Encryptor.init(gpa, &out.writer, recipients, entropy, options) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => err,
    };
    defer e.deinit();
    e.write(plain) catch return error.OutOfMemory;
    e.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// All of it or an error. For the caller to wipe and free.
pub fn decryptAlloc(gpa: Allocator, file: []const u8, identities: []const types.Identity, options: Decryptor.Options) (Decryptor.InitError || Decryptor.PayloadError)![]u8 {
    var in: std.Io.Reader = .fixed(file);
    var d: Decryptor = try .init(gpa, &in, identities, options);
    defer d.deinit();
    // The content is shorter than the file, so this does not grow and leave copies.
    var out: std.ArrayList(u8) = try .initCapacity(gpa, file.len);
    errdefer {
        std.crypto.secureZero(u8, out.allocatedSlice());
        out.deinit(gpa);
    }
    while (try d.next()) |piece| try out.appendSlice(gpa, piece);
    const exact = try gpa.dupe(u8, out.items);
    std.crypto.secureZero(u8, out.allocatedSlice());
    out.deinit(gpa);
    return exact;
}
