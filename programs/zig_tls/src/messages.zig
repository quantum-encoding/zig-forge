//! TLS 1.3 handshake messages: a strict ClientHello parser, and the constants and alerts both
//! sides share. Slices point into the message; nothing is allocated.

const std = @import("std");
const Reader = @import("wire.zig").Reader;

pub const HandshakeType = enum(u8) {
    client_hello = 1,
    server_hello = 2,
    new_session_ticket = 4,
    end_of_early_data = 5,
    encrypted_extensions = 8,
    certificate = 11,
    certificate_request = 13,
    certificate_verify = 15,
    finished = 20,
    key_update = 24,
    message_hash = 254,
    _,
};

pub const ext = struct {
    pub const server_name: u16 = 0;
    pub const supported_groups: u16 = 10;
    pub const signature_algorithms: u16 = 13;
    pub const alpn: u16 = 16;
    pub const pre_shared_key: u16 = 41;
    pub const early_data: u16 = 42;
    pub const supported_versions: u16 = 43;
    pub const cookie: u16 = 44;
    pub const psk_key_exchange_modes: u16 = 45;
    pub const key_share: u16 = 51;
    pub const quic_transport_parameters: u16 = 0x39;
};

pub const NamedGroup = enum(u16) {
    secp256r1 = 0x0017,
    secp384r1 = 0x0018,
    x25519 = 0x001d,

    pub fn publicLen(g: NamedGroup) usize {
        return switch (g) {
            .secp256r1 => 65,
            .secp384r1 => 97,
            .x25519 => 32,
        };
    }
};

pub const SignatureScheme = enum(u16) {
    ecdsa_secp256r1_sha256 = 0x0403,
    ed25519 = 0x0807,
    /// Only for `PrivateKey.external`: this library holds no RSA key itself.
    rsa_pss_rsae_sha256 = 0x0804,
    _,
};

pub const AlertDescription = enum(u8) {
    close_notify = 0,
    unexpected_message = 10,
    bad_record_mac = 20,
    record_overflow = 22,
    handshake_failure = 40,
    bad_certificate = 42,
    unsupported_certificate = 43,
    certificate_expired = 45,
    certificate_unknown = 46,
    illegal_parameter = 47,
    unknown_ca = 48,
    decode_error = 50,
    decrypt_error = 51,
    protocol_version = 70,
    internal_error = 80,
    user_canceled = 90,
    missing_extension = 109,
    unsupported_extension = 110,
    unrecognized_name = 112,
    no_application_protocol = 120,
    _,
};

/// Everything a peer (or this side) can do wrong, one name per alert.
pub const Error = error{
    UnexpectedMessage,
    BadRecordMac,
    RecordOverflow,
    HandshakeFailure,
    IllegalParameter,
    DecodeError,
    DecryptError,
    ProtocolVersion,
    MissingExtension,
    UnsupportedExtension,
    UnrecognizedName,
    NoApplicationProtocol,
    /// Malformed, wrongly signed, or issued by a certificate that may not issue it.
    BadCertificate,
    /// It is not for the name that was asked for.
    CertificateNameMismatch,
    /// A key or signature algorithm this library does not do, or not a server's certificate.
    UnsupportedCertificate,
    /// Expired, or not valid yet, by the time the caller gave.
    CertificateExpired,
    /// The chain does not end at any of the caller's roots.
    UnknownCa,
    InternalError,
    OutOfMemory,
};

pub fn alertFor(e: Error) AlertDescription {
    return switch (e) {
        error.UnexpectedMessage => .unexpected_message,
        error.BadRecordMac => .bad_record_mac,
        error.RecordOverflow => .record_overflow,
        error.HandshakeFailure => .handshake_failure,
        error.IllegalParameter => .illegal_parameter,
        error.DecodeError => .decode_error,
        error.DecryptError => .decrypt_error,
        error.ProtocolVersion => .protocol_version,
        error.MissingExtension => .missing_extension,
        error.UnsupportedExtension => .unsupported_extension,
        error.UnrecognizedName => .unrecognized_name,
        error.NoApplicationProtocol => .no_application_protocol,
        error.BadCertificate, error.CertificateNameMismatch => .bad_certificate,
        error.UnsupportedCertificate => .unsupported_certificate,
        error.CertificateExpired => .certificate_expired,
        error.UnknownCa => .unknown_ca,
        error.InternalError, error.OutOfMemory => .internal_error,
    };
}

/// SHA-256("HelloRetryRequest"), the ServerHello.random that marks a retry.
pub const hello_retry_random = std.crypto.tls.hello_retry_request_sequence;

pub const max_server_name_len = 255;

/// Iterates a validated list of big-endian u16.
pub const U16List = struct {
    bytes: []const u8 = &.{},

    pub fn contains(l: U16List, v: u16) bool {
        var i: usize = 0;
        while (i + 2 <= l.bytes.len) : (i += 2) {
            if (std.mem.readInt(u16, l.bytes[i..][0..2], .big) == v) return true;
        }
        return false;
    }
};

/// Extensions of a message a client receives: few, each at most once (RFC 8446 section 4.2).
pub const ExtensionIterator = struct {
    r: Reader,
    seen: [16]u16 = undefined,
    seen_len: usize = 0,

    pub const Extension = struct { type: u16, data: []const u8 };

    pub fn next(it: *ExtensionIterator) error{ DecodeError, IllegalParameter }!?Extension {
        if (it.r.remaining() == 0) return null;
        const t = try it.r.int(u16);
        const data = try it.r.vector(u16);
        if (std.mem.indexOfScalar(u16, it.seen[0..it.seen_len], t) != null) return error.IllegalParameter;
        if (it.seen_len == it.seen.len) return error.DecodeError;
        it.seen[it.seen_len] = t;
        it.seen_len += 1;
        return .{ .type = t, .data = data };
    }
};

pub const ClientHello = struct {
    /// The whole message, header included.
    raw: []const u8,
    random: *const [32]u8,
    session_id: []const u8,
    cipher_suites: U16List,
    compression_methods: []const u8,
    /// The whole extension block, for `extension`.
    extensions: []const u8 = &.{},

    /// From the server_name extension: null when absent.
    server_name: ?[]const u8 = null,
    supported_versions: ?U16List = null,
    supported_groups: ?U16List = null,
    signature_algorithms: ?U16List = null,
    /// KeyShareEntry list, each entry already bounds-checked.
    key_shares: ?[]const u8 = null,
    /// ProtocolName list, each name already bounds-checked and non-empty.
    alpn: ?[]const u8 = null,
    psk_modes: ?[]const u8 = null,
    cookie: ?[]const u8 = null,
    early_data: bool = false,
    psk: ?PreSharedKey = null,

    pub const PreSharedKey = struct {
        identities: []const u8,
        binders: []const u8,
        /// Length of `raw` up to but excluding the binder list: what the binders cover.
        truncated_len: usize,
    };

    const Extension = struct { type: u16, data: []const u8 };

    fn nextExtension(r: *Reader) Reader.Error!?Extension {
        if (r.remaining() == 0) return null;
        const t = try r.int(u16);
        return .{ .type = t, .data = try r.vector(u16) };
    }

    /// `msg` is one whole handshake message of type client_hello.
    pub fn parse(msg: []const u8) error{ DecodeError, IllegalParameter }!ClientHello {
        var r = Reader.init(msg);
        _ = try r.take(4);
        _ = try r.int(u16); // legacy_version: ignored, supported_versions decides
        var ch: ClientHello = .{
            .raw = msg,
            .random = (try r.take(32))[0..32],
            .session_id = try r.vector(u8),
            .cipher_suites = .{ .bytes = try r.vector(u16) },
            .compression_methods = try r.vector(u8),
        };
        if (ch.session_id.len > 32) return error.DecodeError;
        const suites = ch.cipher_suites.bytes;
        if (suites.len == 0 or suites.len % 2 != 0) return error.DecodeError;
        if (ch.compression_methods.len == 0) return error.DecodeError;
        if (r.remaining() == 0) return ch; // pre-TLS-1.2 clients may send no extensions

        ch.extensions = try r.vector(u16);
        try r.finish();

        var seen: std.StaticBitSet(1 << 16) = .empty;
        var er = Reader.init(ch.extensions);
        while (try nextExtension(&er)) |e| {
            if (seen.isSet(e.type)) return error.DecodeError;
            seen.set(e.type);
            // RFC 8446 section 4.2.11: pre_shared_key must be the last extension.
            if (ch.psk != null) return error.IllegalParameter;
            var d = Reader.init(e.data);
            switch (e.type) {
                ext.server_name => ch.server_name = try parseServerName(e.data),
                ext.supported_versions => ch.supported_versions = try u16List(&d, u8),
                ext.supported_groups => ch.supported_groups = try u16List(&d, u16),
                ext.signature_algorithms => ch.signature_algorithms = try u16List(&d, u16),
                ext.key_share => {
                    const list = try d.vector(u16);
                    try d.finish();
                    var ks = Reader.init(list);
                    while (ks.remaining() != 0) {
                        _ = try ks.int(u16);
                        if ((try ks.vector(u16)).len == 0) return error.DecodeError;
                    }
                    ch.key_shares = list;
                },
                ext.alpn => {
                    const list = try d.vector(u16);
                    try d.finish();
                    if (list.len == 0) return error.DecodeError;
                    var names = Reader.init(list);
                    while (names.remaining() != 0) {
                        if ((try names.vector(u8)).len == 0) return error.DecodeError;
                    }
                    ch.alpn = list;
                },
                ext.psk_key_exchange_modes => {
                    ch.psk_modes = try d.vector(u8);
                    try d.finish();
                    if (ch.psk_modes.?.len == 0) return error.DecodeError;
                },
                ext.cookie => {
                    ch.cookie = try d.vector(u16);
                    try d.finish();
                    if (ch.cookie.?.len == 0) return error.DecodeError;
                },
                ext.early_data => {
                    try d.finish();
                    ch.early_data = true;
                },
                ext.pre_shared_key => ch.psk = try parsePsk(msg.len, &d),
                else => {},
            }
        }
        return ch;
    }

    fn u16List(d: *Reader, comptime Len: type) Reader.Error!U16List {
        const l = try d.vector(Len);
        try d.finish();
        if (l.len == 0 or l.len % 2 != 0) return error.DecodeError;
        return .{ .bytes = l };
    }

    /// RFC 6066 section 3. Only host_name exists; a list with anything else, or with more
    /// than one name, is malformed.
    fn parseServerName(data: []const u8) error{ DecodeError, IllegalParameter }![]const u8 {
        var d = Reader.init(data);
        const list = try d.vector(u16);
        try d.finish();
        var l = Reader.init(list);
        if (try l.int(u8) != 0) return error.DecodeError;
        const name = try l.vector(u16);
        try l.finish();
        if (name.len == 0 or name.len > max_server_name_len) return error.DecodeError;
        // A NUL, control byte or non-ASCII byte is never part of an A-label host name.
        for (name) |c| if (c <= ' ' or c >= 0x7f) return error.IllegalParameter;
        return name;
    }

    fn parsePsk(msg_len: usize, d: *Reader) error{ DecodeError, IllegalParameter }!PreSharedKey {
        const ids = try d.vector(u16);
        const binder_bytes = d.remaining();
        const binders = try d.vector(u16);
        try d.finish();
        var n_ids: usize = 0;
        var ir = Reader.init(ids);
        while (ir.remaining() != 0) : (n_ids += 1) {
            if ((try ir.vector(u16)).len == 0) return error.DecodeError;
            _ = try ir.int(u32);
        }
        var n_binders: usize = 0;
        var br = Reader.init(binders);
        while (br.remaining() != 0) : (n_binders += 1) {
            if ((try br.vector(u8)).len < 32) return error.DecodeError;
        }
        if (n_ids == 0 or n_binders == 0) return error.DecodeError;
        if (n_ids != n_binders) return error.IllegalParameter;
        // Only valid because pre_shared_key is last, which `parse` enforces.
        return .{ .identities = ids, .binders = binders, .truncated_len = msg_len - binder_bytes };
    }

    /// The body of any extension the client sent, by type.
    pub fn extension(ch: *const ClientHello, t: u16) ?[]const u8 {
        var r = Reader.init(ch.extensions);
        while (nextExtension(&r) catch return null) |e| {
            if (e.type == t) return e.data;
        }
        return null;
    }

    /// The share for `group`: null when absent, IllegalParameter when offered twice.
    pub fn keyShare(ch: *const ClientHello, group: NamedGroup) error{IllegalParameter}!?[]const u8 {
        var found: ?[]const u8 = null;
        var r = Reader.init(ch.key_shares orelse return null);
        while (r.remaining() != 0) {
            const g = r.int(u16) catch return null;
            const share = r.vector(u16) catch return null;
            if (g != @backingInt(group)) continue;
            if (found != null) return error.IllegalParameter;
            found = share;
        }
        return found;
    }

    pub fn keyShareCount(ch: *const ClientHello) usize {
        var n: usize = 0;
        var r = Reader.init(ch.key_shares orelse return 0);
        while (r.remaining() != 0) : (n += 1) {
            _ = r.int(u16) catch return n;
            _ = r.vector(u16) catch return n;
        }
        return n;
    }

    pub fn offersAlpn(ch: *const ClientHello, name: []const u8) bool {
        var r = Reader.init(ch.alpn orelse return false);
        while (r.remaining() != 0) {
            const n = r.vector(u8) catch return false;
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }

    /// The protocol, if the client offers exactly one.
    pub fn onlyAlpn(ch: *const ClientHello) ?[]const u8 {
        var r = Reader.init(ch.alpn orelse return null);
        const name = r.vector(u8) catch return null;
        return if (r.remaining() == 0) name else null;
    }

    /// psk_dhe_ke, the only PSK mode this library speaks.
    pub fn offersPskDhe(ch: *const ClientHello) bool {
        return std.mem.indexOfScalar(u8, ch.psk_modes orelse return false, 1) != null;
    }
};
