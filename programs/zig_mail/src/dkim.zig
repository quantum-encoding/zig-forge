//! DKIM signatures, RFC 6376 with RFC 8301 (no SHA-1, no RSA under 1024 bits) and RFC 8463
//! (Ed25519). Header and body hashing is shared with ARC.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Ed25519 = std.crypto.sign.Ed25519;
const text = @import("text.zig");
const header = @import("header.zig");
const tags = @import("tags.zig");
const dns = @import("dns.zig");
const rsa = @import("rsa.zig");
const Field = header.Field;

pub const Canon = enum { simple, relaxed };
pub const Algorithm = enum { rsa, ed25519 };

/// A message cut into its header fields and its body, as every signature sees it.
pub const Source = struct {
    fields: []const Field,
    body: []const u8,
    /// Hashes of the whole body: a message can carry fifty signatures that need one.
    whole: *[2]?[32]u8,

    pub const max_fields = 2000;
    /// Bytes. Every signature hashes what it covers again.
    pub const max_header = 1 << 20;

    pub const Error = error{ OutOfMemory, TooManyFields, HeaderTooLarge };

    /// Bare LF line ends count as CRLF.
    pub fn init(a: Allocator, message: []const u8) Error!Source {
        var out: std.ArrayList(Field) = .empty;
        var it: header.Iterator = .{ .bytes = message };
        while (it.next()) |f| {
            if (it.pos > max_header) return error.HeaderTooLarge;
            if (out.items.len == max_fields) return error.TooManyFields;
            try out.append(a, f);
        }
        const whole = try a.create([2]?[32]u8);
        whole.* = .{ null, null };
        return .{ .fields = out.items, .body = message[it.body orelse message.len ..], .whole = whole };
    }

    pub fn bodyHash(s: Source, canon: Canon, limit: ?u64) ?[32]u8 {
        if (limit != null) return hashBody(s.body, canon, limit);
        const kept = &s.whole[if (canon == .simple) 0 else 1];
        if (kept.* == null) kept.* = hashBody(s.body, canon, null);
        return kept.*;
    }

    pub fn count(s: Source, name: []const u8) usize {
        var n: usize = 0;
        for (s.fields) |f| n += @intFromBool(f.is(name));
        return n;
    }
};

/// Hashes at most `limit` bytes and counts all of them.
const Body = struct {
    hash: Sha256 = .init(.{}),
    limit: u64,
    total: u64 = 0,

    fn add(b: *Body, s: []const u8) void {
        const left = b.limit -| b.total;
        b.hash.update(s[0..@intCast(@min(left, s.len))]);
        b.total += s.len;
    }
};

/// RFC 6376 sections 3.4.3 and 3.4.4. Null if the body is shorter than `limit`.
pub fn hashBody(body: []const u8, canon: Canon, limit: ?u64) ?[32]u8 {
    var b: Body = .{ .limit = limit orelse std.math.maxInt(u64) };
    var empty: usize = 0; // lines held back: those at the end do not count
    var at: usize = 0;
    while (at < body.len) {
        const line = text.lineAt(body, at);
        at = line.next;
        const l = if (canon == .relaxed) std.mem.trimEnd(u8, line.text, " \t") else line.text;
        if (l.len == 0) {
            empty += 1;
            continue;
        }
        while (empty != 0) : (empty -= 1) b.add("\r\n");
        if (canon == .simple) b.add(l) else {
            var i: usize = 0;
            while (i < l.len) {
                const word = i;
                while (i < l.len and !text.isWsp(l[i])) i += 1;
                b.add(l[word..i]);
                if (i == l.len) break;
                while (text.isWsp(l[i])) i += 1; // `l` does not end with white space
                b.add(" ");
            }
        }
        b.add("\r\n");
    }
    if (canon == .simple and b.total == 0) b.add("\r\n");
    if (limit) |n| if (n > b.total) return null;
    return b.hash.finalResult();
}

/// Sections 3.4.1 and 3.4.2, without the line end behind the field. Hashed and not stored:
/// fifty signatures can cover one large header.
pub fn hashField(hash: *Sha256, f: Field, canon: Canon) void {
    if (canon == .relaxed) {
        for (f.name) |c| hash.update(&.{std.ascii.toLower(c)});
        hash.update(":");
        var some = false;
        var space = false;
        var at: usize = 0;
        while (at < f.value.len) {
            // A CR without LF is no white space but an ordinary character.
            const line = text.lineAt(f.value, at);
            at = line.next;
            var i: usize = 0;
            while (i < line.text.len) {
                if (text.isWsp(line.text[i])) {
                    space = true;
                    i += 1;
                    continue;
                }
                const word = i;
                while (i < line.text.len and !text.isWsp(line.text[i])) i += 1;
                if (some and space) hash.update(" ");
                some = true;
                space = false;
                hash.update(line.text[word..i]);
            }
        }
        return;
    }
    var at: usize = 0;
    while (at < f.raw.len) {
        const line = text.lineAt(f.raw, at);
        if (at != 0) hash.update("\r\n");
        hash.update(line.text);
        at = line.next;
    }
}

/// The value of a signature field with what `b=` holds taken out (section 3.7).
pub fn withoutSignature(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var at: usize = 0;
    while (at < s.len) {
        const end = std.mem.indexOfScalarPos(u8, s, at, ';') orelse s.len;
        const tag = s[at..end];
        if (std.mem.indexOfScalar(u8, tag, '=')) |eq| {
            if (std.mem.eql(u8, text.trim(tag[0..eq]), "b")) return std.mem.concat(a, u8, &.{ s[0 .. at + eq + 1], s[end..] });
        }
        at = end + 1;
    }
    return s;
}

/// The hash of what is signed: the fields `names` (separated by colons) picks, each name taking
/// the lowest one not taken yet, and `own` with its signature left out and no line end.
pub fn headerHash(a: Allocator, fields: []const Field, names: []const u8, own: Field, canon: Canon) Allocator.Error![32]u8 {
    std.debug.assert(fields.len <= Source.max_fields);
    var hash: Sha256 = .init(.{});
    var taken: [Source.max_fields]bool = @splat(false);
    var it = std.mem.splitScalar(u8, names, ':');
    while (it.next()) |n| {
        const name = text.trim(n);
        var i = fields.len;
        while (i > 0) {
            i -= 1;
            if (taken[i] or !fields[i].is(name)) continue;
            taken[i] = true;
            hashField(&hash, fields[i], canon);
            hash.update("\r\n");
            break;
        }
    }
    hashField(&hash, try unsigned(a, own), canon);
    return hash.finalResult();
}

pub fn unsigned(a: Allocator, f: Field) Allocator.Error!Field {
    const value = try withoutSignature(a, f.value);
    // The name as it was written, with the white space before the colon.
    const head = f.raw[0 .. std.mem.indexOfScalar(u8, f.raw, ':').? + 1];
    return .{ .name = f.name, .value = value, .raw = try std.mem.concat(a, u8, &.{ head, value }) };
}

/// More names would only cost time.
pub const max_signed_names = 500;

pub const Status = enum {
    pass,
    /// The signature is good in form and does not fit the message.
    fail,
    /// It fits, but this verifier does not accept it: expired, a weak key, a partial body.
    policy,
    /// The key could not be fetched now.
    temperror,
    /// The signature or its key cannot be used.
    permerror,
};

pub const Reason = enum {
    none,
    syntax,
    version,
    algorithm,
    domain_mismatch,
    from_not_signed,
    expired,
    partial_body,
    dns,
    no_key,
    bad_key,
    key_revoked,
    key_restricted,
    weak_key,
    body_changed,
    signature,
};

pub const Result = struct {
    status: Status,
    reason: Reason = .none,
    /// d= and s=, as far as they could be read.
    domain: []const u8 = "",
    selector: []const u8 = "",
    /// i=, or "@" and the domain.
    identity: []const u8 = "",
    algorithm: ?Algorithm = null,
    /// The key's owner says that this is a test (t=y); treat the message as if unsigned.
    testing: bool = false,
    /// The first characters of b=, for header.b in Authentication-Results.
    signature: []const u8 = "",
};

pub const Options = struct {
    /// Unix time, for x=.
    now: i64,
    /// Signatures over a part of the body (l=) leave the rest to anyone who wants to add to it.
    allow_partial_body: bool = false,
    /// Further ones are not looked at.
    max_signatures: usize = 8,
};

/// One result for each DKIM-Signature field, top to bottom. Use an arena.
pub fn verify(a: Allocator, message: []const u8, resolver: dns.Resolver, options: Options) Source.Error![]const Result {
    const src = try Source.init(a, message);
    return verifySource(a, src, resolver, options);
}

pub fn verifySource(a: Allocator, src: Source, resolver: dns.Resolver, options: Options) Allocator.Error![]const Result {
    var out: std.ArrayList(Result) = .empty;
    for (src.fields) |f| {
        if (!f.is("DKIM-Signature")) continue;
        if (out.items.len == options.max_signatures) break;
        try out.append(a, try verifyOne(a, src, f, resolver, options));
    }
    return out.items;
}

/// What DKIM-Signature and ARC-Message-Signature have in common.
pub const Signature = struct {
    algorithm: Algorithm,
    header_canon: Canon,
    body_canon: Canon,
    domain: []const u8,
    selector: []const u8,
    names: []const u8,
    length: ?u64,
    body_hash: []const u8,
    signature: []const u8,
    timestamp: ?u64,
    expires: ?u64,

    pub const Error = error{ OutOfMemory, Syntax, Algorithm };

    pub fn parse(a: Allocator, l: *const tags.List) Error!Signature {
        const algorithm = try algorithmOf(l.get("a") orelse return error.Syntax);
        const c = l.get("c") orelse "simple/simple";
        const slash = std.mem.indexOfScalar(u8, c, '/');
        const sig = l.get("b") orelse return error.Syntax;
        const bh = l.get("bh") orelse return error.Syntax;
        const s: Signature = .{
            .algorithm = algorithm,
            .header_canon = std.meta.stringToEnum(Canon, c[0 .. slash orelse c.len]) orelse return error.Syntax,
            .body_canon = if (slash) |i| std.meta.stringToEnum(Canon, c[i + 1 ..]) orelse return error.Syntax else .simple,
            .domain = l.get("d") orelse return error.Syntax,
            .selector = l.get("s") orelse return error.Syntax,
            .names = l.get("h") orelse return error.Syntax,
            .length = if (l.get("l")) |v| tags.number(v) catch return error.Syntax else null,
            .body_hash = tags.base64(a, bh) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Syntax,
            .signature = tags.base64(a, sig) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Syntax,
            .timestamp = if (l.get("t")) |v| tags.number(v) catch return error.Syntax else null,
            .expires = if (l.get("x")) |v| tags.number(v) catch return error.Syntax else null,
        };
        if (!dns.isName(s.domain) or !dns.isName(s.selector) or s.signature.len == 0 or s.body_hash.len != 32) return error.Syntax;
        if (s.expires != null and s.timestamp != null and s.expires.? <= s.timestamp.?) return error.Syntax;
        if (std.mem.count(u8, s.names, ":") >= max_signed_names) return error.Syntax;
        if (l.get("q")) |q| if (!tags.listHas(q, "dns/txt")) return error.Syntax;
        return s;
    }

    pub fn algorithmOf(s: []const u8) error{ Syntax, Algorithm }!Algorithm {
        if (std.ascii.eqlIgnoreCase(s, "rsa-sha256")) return .rsa;
        if (std.ascii.eqlIgnoreCase(s, "ed25519-sha256")) return .ed25519;
        return error.Algorithm;
    }
};

fn verifyOne(a: Allocator, src: Source, f: Field, resolver: dns.Resolver, options: Options) Allocator.Error!Result {
    var r: Result = .{ .status = .permerror, .reason = .syntax };
    const l = tags.List.parse(f.value) catch return r;
    if (l.get("d")) |d| if (dns.isName(d)) {
        r.domain = d;
        r.identity = try std.mem.concat(a, u8, &.{ "@", d });
    };
    if (l.get("s")) |s| if (dns.isName(s)) {
        r.selector = s;
    };
    if (l.get("b")) |b| {
        const clean = try tags.strip(a, b);
        r.signature = clean[0..@min(8, clean.len)];
    }
    if (!std.mem.eql(u8, l.get("v") orelse "", "1")) return with(r, .permerror, .version);
    const s = Signature.parse(a, &l) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Syntax => r,
        error.Algorithm => with(r, .permerror, .algorithm),
    };
    r.algorithm = s.algorithm;
    if (l.get("i")) |i| {
        const at = std.mem.lastIndexOfScalar(u8, i, '@') orelse return r;
        if (!dns.isName(i[at + 1 ..]) or !dns.isWithin(i[at + 1 ..], s.domain)) return with(r, .permerror, .domain_mismatch);
        r.identity = i;
    }
    if (!tags.listHas(s.names, "from")) return with(r, .permerror, .from_not_signed);
    if (s.expires) |x| if (options.now > 0 and @as(u64, @intCast(options.now)) > x) return with(r, .policy, .expired);

    const key = Key.fetch(a, resolver, s.selector, s.domain, s.algorithm) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.DnsFailed => with(r, .temperror, .dns),
        error.NoKey => with(r, .permerror, .no_key),
        error.BadKey => with(r, .permerror, .bad_key),
        error.KeyRevoked => with(r, .permerror, .key_revoked),
        error.KeyRestricted => with(r, .permerror, .key_restricted),
        error.WeakKey => with(r, .policy, .weak_key),
    };
    r.testing = key.testing;
    if (key.strict) {
        const i = r.identity[std.mem.lastIndexOfScalar(u8, r.identity, '@').? + 1 ..];
        if (!std.ascii.eqlIgnoreCase(i, s.domain)) return with(r, .permerror, .key_restricted);
    }
    const bh = src.bodyHash(s.body_canon, s.length) orelse return with(r, .permerror, .body_changed);
    if (!std.mem.eql(u8, &bh, s.body_hash)) return with(r, .fail, .body_changed);
    const digest = try headerHash(a, src.fields, s.names, f, s.header_canon);
    if (!key.verify(&digest, s.signature)) return with(r, .fail, .signature);
    if (s.length != null and !options.allow_partial_body) return with(r, .policy, .partial_body);
    return with(r, .pass, .none);
}

fn with(r: Result, status: Status, reason: Reason) Result {
    var x = r;
    x.status = status;
    x.reason = reason;
    return x;
}

/// A public key from `<selector>._domainkey.<domain>`, section 3.6.1.
pub const Key = struct {
    public: union(Algorithm) { rsa: rsa.PublicKey, ed25519: Ed25519.PublicKey },
    testing: bool,
    /// i= must be at d= itself.
    strict: bool,

    pub const Error = error{ OutOfMemory, DnsFailed, NoKey, BadKey, KeyRevoked, KeyRestricted, WeakKey };

    pub fn fetch(a: Allocator, resolver: dns.Resolver, selector: []const u8, domain: []const u8, algorithm: Algorithm) Error!Key {
        const name = try std.mem.concat(a, u8, &.{ selector, "._domainkey.", domain });
        const records = switch (try resolver.query(a, name, .txt)) {
            .no_name => return error.NoKey,
            .records => |x| x,
        };
        var found: ?[]const u8 = null;
        for (records) |x| if (x == .txt) {
            // Section 3.6.2.2 leaves the choice among several undefined.
            if (found != null) return error.BadKey;
            found = x.txt;
        };
        return parse(a, found orelse return error.NoKey, algorithm);
    }

    pub fn parse(a: Allocator, record: []const u8, algorithm: Algorithm) Error!Key {
        const l = tags.List.parse(record) catch return error.BadKey;
        if (l.get("v")) |v| if (!std.mem.eql(u8, v, "DKIM1") or !std.mem.eql(u8, l.items[0].name, "v")) return error.BadKey;
        const p = l.get("p") orelse return error.BadKey;
        if (p.len == 0) return error.KeyRevoked;
        if (l.get("h")) |h| if (!tags.listHas(h, "sha256")) return error.KeyRestricted;
        if (l.get("s")) |s| if (!tags.listHas(s, "email") and !tags.listHas(s, "*")) return error.KeyRestricted;
        const kind = l.get("k") orelse "rsa";
        if (!std.ascii.eqlIgnoreCase(kind, @tagName(algorithm))) return error.BadKey;
        const bytes = tags.base64(a, p) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadKey;
        const flags = l.get("t") orelse "";
        var key: Key = .{ .public = undefined, .testing = tags.listHas(flags, "y"), .strict = tags.listHas(flags, "s") };
        switch (algorithm) {
            .rsa => {
                const k = rsa.PublicKey.fromDer(bytes) catch return error.BadKey;
                if (k.bits < 1024) return error.WeakKey; // RFC 8301 section 3.2
                key.public = .{ .rsa = k };
            },
            .ed25519 => {
                if (bytes.len != 32) return error.BadKey;
                key.public = .{ .ed25519 = Ed25519.PublicKey.fromBytes(bytes[0..32].*) catch return error.BadKey };
            },
        }
        return key;
    }

    /// `digest` is the SHA-256 of what is signed; RFC 8463 signs the digest itself.
    pub fn verify(k: *const Key, digest: *const [32]u8, signature: []const u8) bool {
        switch (k.public) {
            .rsa => |*r| return r.verify(digest, signature),
            .ed25519 => |e| {
                if (signature.len != 64) return false;
                Ed25519.Signature.fromBytes(signature[0..64].*).verify(digest, e) catch return false;
                return true;
            },
        }
    }
};

pub const PrivateKey = union(Algorithm) {
    rsa: rsa.PrivateKey,
    ed25519: Ed25519.KeyPair,

    /// PEM: PKCS#8 for both kinds, PKCS#1 for RSA too.
    pub fn fromPem(pem: []const u8) rsa.KeyError!PrivateKey {
        var buf: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        if (rsa.pemBody(pem, "PRIVATE KEY", &buf)) |der| {
            // RFC 8410 section 7: these bytes and then the seed.
            const head = "\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x22\x04\x20";
            if (der.len == 48 and std.mem.startsWith(u8, der, head)) return fromSeed(der[16..48].*);
        } else |_| {}
        return .{ .rsa = try .fromPem(pem) };
    }

    pub fn fromSeed(seed: [32]u8) rsa.KeyError!PrivateKey {
        return .{ .ed25519 = Ed25519.KeyPair.generateDeterministic(seed) catch return error.BadKey };
    }

    pub fn sign(k: *const PrivateKey, digest: *const [32]u8, out: *[512]u8) rsa.KeyError![]const u8 {
        switch (k.*) {
            .rsa => |*r| return r.sign(digest, out),
            .ed25519 => |e| {
                const s = e.sign(digest, null) catch return error.BadKey;
                out[0..64].* = s.toBytes();
                return out[0..64];
            },
        }
    }

    pub fn wipe(k: *PrivateKey) void {
        std.crypto.secureZero(u8, std.mem.asBytes(k));
    }

    pub fn name(k: PrivateKey) []const u8 {
        return switch (k) {
            .rsa => "rsa-sha256",
            .ed25519 => "ed25519-sha256",
        };
    }
};

pub const SignOptions = struct {
    domain: []const u8,
    selector: []const u8,
    key: *const PrivateKey,
    /// Unix time.
    now: i64,
    /// How long the signature is good.
    lifetime_s: ?u32 = null,
    header_canon: Canon = .relaxed,
    body_canon: Canon = .relaxed,
};

pub const SignError = error{ OutOfMemory, TooManyFields, HeaderTooLarge, BadDomain, BadKey, NoFrom, BadTime };

/// Signed when they are there. From and those that should come once are signed one time more
/// than they occur, so that none can be added (section 8.15).
const once = [_][]const u8{ "From", "Sender", "Reply-To", "To", "Cc", "Subject", "Date", "Message-ID", "In-Reply-To", "References", "MIME-Version", "Content-Type", "Content-Transfer-Encoding", "Content-Disposition" };
const every = [_][]const u8{ "Resent-From", "Resent-To", "Resent-Cc", "Resent-Date", "Resent-Message-ID", "List-Id", "List-Unsubscribe", "List-Unsubscribe-Post", "List-Post", "List-Archive" };

/// A DKIM-Signature field with its line end, to put in front of the message. Sign what goes over
/// the wire: seven-bit content, with CRLF line ends.
pub fn sign(a: Allocator, message: []const u8, o: SignOptions) SignError![]const u8 {
    const src = try Source.init(a, message);
    if (src.count("From") == 0) return error.NoFrom;
    var names: text.List = .empty;
    for (once) |n| for (0..src.count(n) + 1) |_| try appendName(a, &names, n);
    for (every) |n| for (0..src.count(n)) |_| try appendName(a, &names, n);
    if (std.mem.count(u8, names.items, ":") >= max_signed_names) return error.TooManyFields;
    return signFields(a, src, names.items, "DKIM-Signature", "v=1", o);
}

pub fn appendName(a: Allocator, names: *text.List, n: []const u8) Allocator.Error!void {
    if (names.items.len != 0) try names.append(a, ':');
    for (n) |c| try names.append(a, std.ascii.toLower(c));
}

/// Also makes ARC-Message-Signature, whose first tag is the instance.
pub fn signFields(a: Allocator, src: Source, names: []const u8, field_name: []const u8, first: []const u8, o: SignOptions) SignError![]const u8 {
    if (!isHost(o.domain) or !isHost(o.selector)) return error.BadDomain;
    if (o.now < 0) return error.BadTime;
    const bh = src.bodyHash(o.body_canon, null) orelse return error.OutOfMemory;
    var out: text.List = .empty;
    try out.print(a, "{s}: {s}; a={s}; c={s}/{s};\r\n d={s}; s={s};\r\n t={d};", .{ field_name, first, o.key.name(), @tagName(o.header_canon), @tagName(o.body_canon), o.domain, o.selector, o.now });
    if (o.lifetime_s) |s| try out.print(a, " x={d};", .{o.now +| s});
    try out.appendSlice(a, "\r\n h=");
    var col: usize = 3;
    var it = std.mem.splitScalar(u8, names, ':');
    var first_name = true;
    while (it.next()) |n| {
        if (!first_name) {
            try out.append(a, ':');
            col += 1;
        }
        first_name = false;
        if (col + n.len > 75) {
            try out.appendSlice(a, "\r\n ");
            col = 1;
        }
        try out.appendSlice(a, n);
        col += n.len;
    }
    try out.print(a, ";\r\n bh={b64};\r\n b=", .{&bh});
    return finish(a, &out, o.key, try headerHash(a, src.fields, names, fieldOf(field_name, out.items), o.header_canon));
}

pub fn fieldOf(name: []const u8, raw: []const u8) Field {
    return .{ .name = name, .value = raw[name.len + 1 ..], .raw = raw };
}

/// Signs `digest` and writes the result, folded, behind the "b=" that `out` ends with.
pub fn finish(a: Allocator, out: *text.List, key: *const PrivateKey, digest: [32]u8) SignError![]const u8 {
    var buf: [512]u8 = undefined;
    const s = try key.sign(&digest, &buf);
    var b64: [std.base64.standard.Encoder.calcSize(512)]u8 = undefined;
    const encoded = std.base64.standard.Encoder.encode(&b64, s);
    var i: usize = 0;
    while (i < encoded.len) : (i += 72) {
        if (i != 0) try out.appendSlice(a, "\r\n ");
        try out.appendSlice(a, encoded[i..@min(i + 72, encoded.len)]);
    }
    try out.appendSlice(a, "\r\n");
    return out.items;
}

pub fn isHost(s: []const u8) bool {
    if (!dns.isName(s)) return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.')) return false;
    return true;
}
