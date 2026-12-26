//! NATS Protocol Parser and Encoder
//!
//! Implements the NATS text-based wire protocol (RFC-style).
//! All messages are \r\n delimited. Parser is streaming and zero-allocation
//! for command parsing — only payload bytes are copied.

const std = @import("std");

pub const Opcode = enum {
    info,
    connect,
    pub_msg,
    hpub,
    sub,
    unsub,
    msg,
    hmsg,
    ping,
    pong,
    ok,
    err,
};

pub const Command = union(Opcode) {
    info: InfoPayload,
    connect: ConnectPayload,
    pub_msg: PubPayload,
    hpub: HpubPayload,
    sub: SubPayload,
    unsub: UnsubPayload,
    msg: MsgPayload,
    hmsg: HmsgPayload,
    ping: void,
    pong: void,
    ok: void,
    err: []const u8,
};

pub const InfoPayload = struct {
    json: []const u8, // raw JSON string (not parsed further)
};

pub const ConnectPayload = struct {
    json: []const u8,
};

pub const PubPayload = struct {
    subject: []const u8,
    reply_to: ?[]const u8,
    payload_len: usize,
    payload: []const u8,
};

pub const SubPayload = struct {
    subject: []const u8,
    queue_group: ?[]const u8,
    sid: []const u8,
};

pub const UnsubPayload = struct {
    sid: []const u8,
    max_msgs: ?u64,
};

pub const MsgPayload = struct {
    subject: []const u8,
    sid: []const u8,
    reply_to: ?[]const u8,
    payload_len: usize,
    payload: []const u8,
};

pub const HpubPayload = struct {
    subject: []const u8,
    reply_to: ?[]const u8,
    header_len: usize,
    total_len: usize,
    headers: []const u8,
    payload: []const u8,
};

pub const HmsgPayload = struct {
    subject: []const u8,
    sid: []const u8,
    reply_to: ?[]const u8,
    header_len: usize,
    total_len: usize,
    headers: []const u8,
    payload: []const u8,
};

pub const ParseError = error{
    InvalidCommand,
    IncompleteLine,
    IncompletePayload,
    InvalidPayloadLength,
    MissingField,
    ControlLineTooLong,
    PayloadTooLarge,
};

/// What a peer may send. Checked at the command line, before its payload has arrived.
pub const Limits = struct {
    max_control_line: usize = 1 << 20,
    max_payload: usize = 1 << 30,
};

pub const ParseResult = struct {
    command: Command,
    bytes_consumed: usize,
};

/// Parse a single NATS command from a byte buffer.
/// Returns the parsed command and how many bytes were consumed.
/// Returns IncompleteLine if no full \r\n-terminated line is available.
/// Returns IncompletePayload if the payload for PUB/MSG isn't fully received.
pub fn parse(buf: []const u8) ParseError!ParseResult {
    return parseLimited(buf, .{});
}

/// The slices of the result point into `buf`.
pub fn parseLimited(buf: []const u8, limits: Limits) ParseError!ParseResult {
    const head = buf[0..@min(buf.len, limits.max_control_line +| 2)];
    const line_end = findCrlf(head) orelse
        return if (head.len < buf.len or head.len == limits.max_control_line +| 2) ParseError.ControlLineTooLong else ParseError.IncompleteLine;
    const line = buf[0..line_end];

    if (line.len == 0) return ParseError.InvalidCommand;

    // Match command prefix
    if (startsVerb(line, "INFO ") or startsVerb(line, "INFO\t")) {
        return .{
            .command = .{ .info = .{ .json = line[5..] } },
            .bytes_consumed = line_end + 2,
        };
    }

    if (startsVerb(line, "CONNECT ") or startsVerb(line, "CONNECT\t")) {
        return .{
            .command = .{ .connect = .{ .json = line[8..] } },
            .bytes_consumed = line_end + 2,
        };
    }

    if (startsVerb(line, "HPUB ") or startsVerb(line, "HPUB\t")) {
        return parseHpub(buf, line[5..], line_end, limits.max_payload);
    }

    if (startsVerb(line, "PUB ") or startsVerb(line, "PUB\t")) {
        return parsePub(buf, line[4..], line_end, limits.max_payload);
    }

    if (startsVerb(line, "SUB ") or startsVerb(line, "SUB\t")) {
        return parseSub(line[4..], line_end);
    }

    if (startsVerb(line, "UNSUB ") or startsVerb(line, "UNSUB\t")) {
        return parseUnsub(line[6..], line_end);
    }

    if (startsVerb(line, "HMSG ") or startsVerb(line, "HMSG\t")) {
        return parseHmsg(buf, line[5..], line_end, limits.max_payload);
    }

    if (startsVerb(line, "MSG ") or startsVerb(line, "MSG\t")) {
        return parseMsg(buf, line[4..], line_end, limits.max_payload);
    }

    if (std.ascii.eqlIgnoreCase(line, "PING")) {
        return .{
            .command = .{ .ping = {} },
            .bytes_consumed = line_end + 2,
        };
    }

    if (std.ascii.eqlIgnoreCase(line, "PONG")) {
        return .{
            .command = .{ .pong = {} },
            .bytes_consumed = line_end + 2,
        };
    }

    if (std.mem.eql(u8, line, "+OK")) {
        return .{
            .command = .{ .ok = {} },
            .bytes_consumed = line_end + 2,
        };
    }

    if (startsWith(line, "-ERR ")) {
        // -ERR 'message' — extract the message (strip quotes if present)
        var msg = line[5..];
        if (msg.len >= 2 and msg[0] == '\'' and msg[msg.len - 1] == '\'') {
            msg = msg[1 .. msg.len - 1];
        }
        return .{
            .command = .{ .err = msg },
            .bytes_consumed = line_end + 2,
        };
    }

    return ParseError.InvalidCommand;
}

/// Parse PUB <subject> [reply-to] <#bytes>\r\n<payload>\r\n
fn parsePub(buf: []const u8, args: []const u8, line_end: usize, max_payload: usize) ParseError!ParseResult {
    if (!cleanFields(args)) return ParseError.InvalidCommand;
    var it = splitSpaces(args);

    const subject = it.next() orelse return ParseError.MissingField;
    const second = it.next() orelse return ParseError.MissingField;
    const third = it.next();
    if (it.next() != null) return ParseError.InvalidCommand;

    var reply_to: ?[]const u8 = null;
    var len_str: []const u8 = undefined;

    if (third) |t| {
        reply_to = second;
        len_str = t;
    } else {
        len_str = second;
    }

    const payload_len = try parseLen(len_str);
    if (payload_len > max_payload) return ParseError.PayloadTooLarge;

    // Check if full payload + \r\n is available
    const payload_start = line_end + 2;
    const payload_end = payload_start + payload_len;
    const total_end = payload_end + 2; // trailing \r\n

    if (buf.len < total_end) return ParseError.IncompletePayload;

    // Verify trailing \r\n
    if (buf[payload_end] != '\r' or buf[payload_end + 1] != '\n')
        return ParseError.InvalidCommand;

    return .{
        .command = .{ .pub_msg = .{
            .subject = subject,
            .reply_to = reply_to,
            .payload_len = payload_len,
            .payload = buf[payload_start..payload_end],
        } },
        .bytes_consumed = total_end,
    };
}

/// Parse SUB <subject> [queue group] <sid>\r\n
fn parseSub(args: []const u8, line_end: usize) ParseError!ParseResult {
    if (!cleanFields(args)) return ParseError.InvalidCommand;
    var it = splitSpaces(args);

    const subject = it.next() orelse return ParseError.MissingField;
    const second = it.next() orelse return ParseError.MissingField;
    const third = it.next();
    if (it.next() != null) return ParseError.InvalidCommand;

    var queue_group: ?[]const u8 = null;
    var sid: []const u8 = undefined;

    if (third) |t| {
        queue_group = second;
        sid = t;
    } else {
        sid = second;
    }

    return .{
        .command = .{ .sub = .{
            .subject = subject,
            .queue_group = queue_group,
            .sid = sid,
        } },
        .bytes_consumed = line_end + 2,
    };
}

/// Parse UNSUB <sid> [max_msgs]\r\n
fn parseUnsub(args: []const u8, line_end: usize) ParseError!ParseResult {
    if (!cleanFields(args)) return ParseError.InvalidCommand;
    var it = splitSpaces(args);

    const sid = it.next() orelse return ParseError.MissingField;
    const max_str = it.next();
    if (it.next() != null) return ParseError.InvalidCommand;

    var max_msgs: ?u64 = null;
    if (max_str) |s| {
        max_msgs = try parseLen(s);
    }

    return .{
        .command = .{ .unsub = .{
            .sid = sid,
            .max_msgs = max_msgs,
        } },
        .bytes_consumed = line_end + 2,
    };
}

/// Parse MSG <subject> <sid> [reply-to] <#bytes>\r\n<payload>\r\n
fn parseMsg(buf: []const u8, args: []const u8, line_end: usize, max_payload: usize) ParseError!ParseResult {
    if (!cleanFields(args)) return ParseError.InvalidCommand;
    var it = splitSpaces(args);

    const subject = it.next() orelse return ParseError.MissingField;
    const sid = it.next() orelse return ParseError.MissingField;
    const third = it.next() orelse return ParseError.MissingField;
    const fourth = it.next();
    if (it.next() != null) return ParseError.InvalidCommand;

    var reply_to: ?[]const u8 = null;
    var len_str: []const u8 = undefined;

    if (fourth) |f| {
        reply_to = third;
        len_str = f;
    } else {
        len_str = third;
    }

    const payload_len = try parseLen(len_str);
    if (payload_len > max_payload) return ParseError.PayloadTooLarge;

    const payload_start = line_end + 2;
    const payload_end = payload_start + payload_len;
    const total_end = payload_end + 2;

    if (buf.len < total_end) return ParseError.IncompletePayload;

    if (buf[payload_end] != '\r' or buf[payload_end + 1] != '\n')
        return ParseError.InvalidCommand;

    return .{
        .command = .{ .msg = .{
            .subject = subject,
            .sid = sid,
            .reply_to = reply_to,
            .payload_len = payload_len,
            .payload = buf[payload_start..payload_end],
        } },
        .bytes_consumed = total_end,
    };
}

/// Parse HPUB <subject> [reply-to] <header_len> <total_len>\r\n<headers+payload>\r\n
fn parseHpub(buf: []const u8, args: []const u8, line_end: usize, max_payload: usize) ParseError!ParseResult {
    if (!cleanFields(args)) return ParseError.InvalidCommand;
    var it = splitSpaces(args);

    const subject = it.next() orelse return ParseError.MissingField;
    const second = it.next() orelse return ParseError.MissingField;
    const third = it.next() orelse return ParseError.MissingField;
    const fourth = it.next();
    if (it.next() != null) return ParseError.InvalidCommand;

    var reply_to: ?[]const u8 = null;
    var hdr_len_str: []const u8 = undefined;
    var total_len_str: []const u8 = undefined;

    if (fourth) |f| {
        reply_to = second;
        hdr_len_str = third;
        total_len_str = f;
    } else {
        hdr_len_str = second;
        total_len_str = third;
    }

    const header_len = try parseLen(hdr_len_str);
    const total_len = try parseLen(total_len_str);

    if (total_len < header_len) return ParseError.InvalidPayloadLength;
    if (total_len > max_payload) return ParseError.PayloadTooLarge;

    const data_start = line_end + 2;
    const data_end = data_start + total_len;
    const total_end = data_end + 2;

    if (buf.len < total_end) return ParseError.IncompletePayload;
    if (buf[data_end] != '\r' or buf[data_end + 1] != '\n')
        return ParseError.InvalidCommand;

    return .{
        .command = .{ .hpub = .{
            .subject = subject,
            .reply_to = reply_to,
            .header_len = header_len,
            .total_len = total_len,
            .headers = buf[data_start .. data_start + header_len],
            .payload = buf[data_start + header_len .. data_end],
        } },
        .bytes_consumed = total_end,
    };
}

/// Parse HMSG <subject> <sid> [reply-to] <header_len> <total_len>\r\n<headers+payload>\r\n
fn parseHmsg(buf: []const u8, args: []const u8, line_end: usize, max_payload: usize) ParseError!ParseResult {
    if (!cleanFields(args)) return ParseError.InvalidCommand;
    var it = splitSpaces(args);

    const subject = it.next() orelse return ParseError.MissingField;
    const sid = it.next() orelse return ParseError.MissingField;
    const third = it.next() orelse return ParseError.MissingField;
    const fourth = it.next() orelse return ParseError.MissingField;
    const fifth = it.next();
    if (it.next() != null) return ParseError.InvalidCommand;

    var reply_to: ?[]const u8 = null;
    var hdr_len_str: []const u8 = undefined;
    var total_len_str: []const u8 = undefined;

    if (fifth) |f| {
        reply_to = third;
        hdr_len_str = fourth;
        total_len_str = f;
    } else {
        hdr_len_str = third;
        total_len_str = fourth;
    }

    const header_len = try parseLen(hdr_len_str);
    const total_len = try parseLen(total_len_str);

    if (total_len < header_len) return ParseError.InvalidPayloadLength;
    if (total_len > max_payload) return ParseError.PayloadTooLarge;

    const data_start = line_end + 2;
    const data_end = data_start + total_len;
    const total_end = data_end + 2;

    if (buf.len < total_end) return ParseError.IncompletePayload;
    if (buf[data_end] != '\r' or buf[data_end + 1] != '\n')
        return ParseError.InvalidCommand;

    return .{
        .command = .{ .hmsg = .{
            .subject = subject,
            .sid = sid,
            .reply_to = reply_to,
            .header_len = header_len,
            .total_len = total_len,
            .headers = buf[data_start .. data_start + header_len],
            .payload = buf[data_start + header_len .. data_end],
        } },
        .bytes_consumed = total_end,
    };
}

// --- Encoder ---
// All encode functions write into a provided buffer and return the written slice.
//
// Every encoder computes the exact wire length up front and returns an empty
// slice (`buf[0..0]`) when the destination buffer is too small, rather than
// blindly `@memcpy`-ing past the end. `buf[0..0]` is the pre-existing
// insufficient-space sentinel (the old `bufPrint(...) catch return buf[0..0]`
// paths already used it), so callers that already treat an empty return as
// "encode failed" keep working; the difference is that an undersized subject /
// reply / payload can no longer overflow a caller-supplied buffer. These
// functions are `pub` and re-exported in `lib.zig`, so an external Zig consumer
// can pass an arbitrary buffer — the guard makes that memory-safe.

/// Decimal-digit count of an unsigned integer (for length pre-computation).
fn decDigits(n: u64) usize {
    if (n == 0) return 1;
    var count: usize = 0;
    var v = n;
    while (v > 0) : (v /= 10) count += 1;
    return count;
}

/// Encode INFO message: "INFO {json}\r\n"
pub fn encodeInfo(buf: []u8, json: []const u8) []const u8 {
    if (buf.len < 5 + json.len + 2) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..5], "INFO ");
    pos += 5;
    @memcpy(buf[pos..][0..json.len], json);
    pos += json.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode CONNECT message: "CONNECT {json}\r\n"
pub fn encodeConnect(buf: []u8, json: []const u8) []const u8 {
    if (buf.len < 8 + json.len + 2) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..8], "CONNECT ");
    pos += 8;
    @memcpy(buf[pos..][0..json.len], json);
    pos += json.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode PUB message: "PUB <subject> [reply] <#bytes>\r\n<payload>\r\n"
pub fn encodePub(buf: []u8, subject: []const u8, reply_to: ?[]const u8, payload: []const u8) []const u8 {
    if (!validField(subject) or !validOptional(reply_to)) return buf[0..0];
    const reply_len: usize = if (reply_to) |r| 1 + r.len else 0;
    const required = 4 + subject.len + reply_len + 1 + decDigits(payload.len) + 2 + payload.len + 2;
    if (buf.len < required) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..4], "PUB ");
    pos += 4;
    @memcpy(buf[pos..][0..subject.len], subject);
    pos += subject.len;
    if (reply_to) |reply| {
        buf[pos] = ' ';
        pos += 1;
        @memcpy(buf[pos..][0..reply.len], reply);
        pos += reply.len;
    }
    buf[pos] = ' ';
    pos += 1;
    const len_str = std.fmt.bufPrint(buf[pos..], "{d}", .{payload.len}) catch return buf[0..0];
    pos += len_str.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    @memcpy(buf[pos..][0..payload.len], payload);
    pos += payload.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode SUB message: "SUB <subject> [queue] <sid>\r\n"
pub fn encodeSub(buf: []u8, subject: []const u8, queue_group: ?[]const u8, sid: []const u8) []const u8 {
    if (!validField(subject) or !validOptional(queue_group) or !validField(sid)) return buf[0..0];
    const queue_len: usize = if (queue_group) |q| 1 + q.len else 0;
    const required = 4 + subject.len + queue_len + 1 + sid.len + 2;
    if (buf.len < required) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..4], "SUB ");
    pos += 4;
    @memcpy(buf[pos..][0..subject.len], subject);
    pos += subject.len;
    if (queue_group) |queue| {
        buf[pos] = ' ';
        pos += 1;
        @memcpy(buf[pos..][0..queue.len], queue);
        pos += queue.len;
    }
    buf[pos] = ' ';
    pos += 1;
    @memcpy(buf[pos..][0..sid.len], sid);
    pos += sid.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode UNSUB message: "UNSUB <sid> [max_msgs]\r\n"
pub fn encodeUnsub(buf: []u8, sid: []const u8, max_msgs: ?u64) []const u8 {
    if (!validField(sid)) return buf[0..0];
    const max_len: usize = if (max_msgs) |m| 1 + decDigits(m) else 0;
    const required = 6 + sid.len + max_len + 2;
    if (buf.len < required) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..6], "UNSUB ");
    pos += 6;
    @memcpy(buf[pos..][0..sid.len], sid);
    pos += sid.len;
    if (max_msgs) |max| {
        buf[pos] = ' ';
        pos += 1;
        const len_str = std.fmt.bufPrint(buf[pos..], "{d}", .{max}) catch return buf[0..0];
        pos += len_str.len;
    }
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode MSG message: "MSG <subject> <sid> [reply] <#bytes>\r\n<payload>\r\n"
pub fn encodeMsg(buf: []u8, subject: []const u8, sid: []const u8, reply_to: ?[]const u8, payload: []const u8) []const u8 {
    if (!validField(subject) or !validField(sid) or !validOptional(reply_to)) return buf[0..0];
    const reply_len: usize = if (reply_to) |r| 1 + r.len else 0;
    const required = 4 + subject.len + 1 + sid.len + reply_len + 1 + decDigits(payload.len) + 2 + payload.len + 2;
    if (buf.len < required) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..4], "MSG ");
    pos += 4;
    @memcpy(buf[pos..][0..subject.len], subject);
    pos += subject.len;
    buf[pos] = ' ';
    pos += 1;
    @memcpy(buf[pos..][0..sid.len], sid);
    pos += sid.len;
    if (reply_to) |reply| {
        buf[pos] = ' ';
        pos += 1;
        @memcpy(buf[pos..][0..reply.len], reply);
        pos += reply.len;
    }
    buf[pos] = ' ';
    pos += 1;
    const len_str = std.fmt.bufPrint(buf[pos..], "{d}", .{payload.len}) catch return buf[0..0];
    pos += len_str.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    @memcpy(buf[pos..][0..payload.len], payload);
    pos += payload.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode HPUB message: "HPUB <subject> [reply] <hdr_len> <total_len>\r\n<headers><payload>\r\n"
pub fn encodeHpub(buf: []u8, subject: []const u8, reply_to: ?[]const u8, headers: []const u8, payload: []const u8) []const u8 {
    if (!validField(subject) or !validOptional(reply_to)) return buf[0..0];
    const reply_len: usize = if (reply_to) |r| 1 + r.len else 0;
    const required = 5 + subject.len + reply_len + 1 + decDigits(headers.len) +
        1 + decDigits(headers.len + payload.len) + 2 + headers.len + payload.len + 2;
    if (buf.len < required) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..5], "HPUB ");
    pos += 5;
    @memcpy(buf[pos..][0..subject.len], subject);
    pos += subject.len;
    if (reply_to) |reply| {
        buf[pos] = ' ';
        pos += 1;
        @memcpy(buf[pos..][0..reply.len], reply);
        pos += reply.len;
    }
    buf[pos] = ' ';
    pos += 1;
    const hdr_str = std.fmt.bufPrint(buf[pos..], "{d}", .{headers.len}) catch return buf[0..0];
    pos += hdr_str.len;
    buf[pos] = ' ';
    pos += 1;
    const total_str = std.fmt.bufPrint(buf[pos..], "{d}", .{headers.len + payload.len}) catch return buf[0..0];
    pos += total_str.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    @memcpy(buf[pos..][0..headers.len], headers);
    pos += headers.len;
    @memcpy(buf[pos..][0..payload.len], payload);
    pos += payload.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode HMSG message: "HMSG <subject> <sid> [reply] <hdr_len> <total_len>\r\n<headers><payload>\r\n"
pub fn encodeHmsg(buf: []u8, subject: []const u8, sid: []const u8, reply_to: ?[]const u8, headers: []const u8, payload: []const u8) []const u8 {
    if (!validField(subject) or !validField(sid) or !validOptional(reply_to)) return buf[0..0];
    const reply_len: usize = if (reply_to) |r| 1 + r.len else 0;
    const required = 5 + subject.len + 1 + sid.len + reply_len + 1 + decDigits(headers.len) +
        1 + decDigits(headers.len + payload.len) + 2 + headers.len + payload.len + 2;
    if (buf.len < required) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..5], "HMSG ");
    pos += 5;
    @memcpy(buf[pos..][0..subject.len], subject);
    pos += subject.len;
    buf[pos] = ' ';
    pos += 1;
    @memcpy(buf[pos..][0..sid.len], sid);
    pos += sid.len;
    if (reply_to) |reply| {
        buf[pos] = ' ';
        pos += 1;
        @memcpy(buf[pos..][0..reply.len], reply);
        pos += reply.len;
    }
    buf[pos] = ' ';
    pos += 1;
    const hdr_str = std.fmt.bufPrint(buf[pos..], "{d}", .{headers.len}) catch return buf[0..0];
    pos += hdr_str.len;
    buf[pos] = ' ';
    pos += 1;
    const total_str = std.fmt.bufPrint(buf[pos..], "{d}", .{headers.len + payload.len}) catch return buf[0..0];
    pos += total_str.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    @memcpy(buf[pos..][0..headers.len], headers);
    pos += headers.len;
    @memcpy(buf[pos..][0..payload.len], payload);
    pos += payload.len;
    @memcpy(buf[pos..][0..2], "\r\n");
    pos += 2;
    return buf[0..pos];
}

/// Encode PING: "PING\r\n"
pub fn encodePing(buf: []u8) []const u8 {
    if (buf.len < 6) return buf[0..0];
    @memcpy(buf[0..6], "PING\r\n");
    return buf[0..6];
}

/// Encode PONG: "PONG\r\n"
pub fn encodePong(buf: []u8) []const u8 {
    if (buf.len < 6) return buf[0..0];
    @memcpy(buf[0..6], "PONG\r\n");
    return buf[0..6];
}

/// Encode +OK: "+OK\r\n"
pub fn encodeOk(buf: []u8) []const u8 {
    if (buf.len < 5) return buf[0..0];
    @memcpy(buf[0..5], "+OK\r\n");
    return buf[0..5];
}

/// Encode -ERR: "-ERR '<message>'\r\n"
pub fn encodeErr(buf: []u8, message: []const u8) []const u8 {
    if (buf.len < 6 + message.len + 3) return buf[0..0];
    var pos: usize = 0;
    @memcpy(buf[pos..][0..6], "-ERR '");
    pos += 6;
    @memcpy(buf[pos..][0..message.len], message);
    pos += message.len;
    @memcpy(buf[pos..][0..3], "'\r\n");
    pos += 3;
    return buf[0..pos];
}

// --- JSON helpers ---

/// True if `json[pos]` opens an object *key* rather than appearing inside a
/// value: a key's opening quote is preceded (ignoring whitespace) by `{` or `,`.
/// Anchoring on structure stops a key-shaped token that occurs inside a string
/// *value* from being mistaken for the real key (the substring-match gap).
fn isKeyPosition(json: []const u8, pos: usize) bool {
    if (pos == 0) return false; // valid objects start with '{', not a bare key
    var i = pos;
    while (i > 0) {
        i -= 1;
        switch (json[i]) {
            ' ', '\t', '\n', '\r' => continue,
            '{', ',' => return true,
            else => return false,
        }
    }
    return false;
}

/// Extract a string value from a JSON object by key.
/// Simple scanner — no nested object support needed for CONNECT payloads.
/// Returns null if key not found.
///
/// Robustness notes (see zats.md finding S2 / upgrade U3):
///   - key matches are anchored to object structure via `isKeyPosition`, so a
///     key that is a substring of a *value* is not mis-matched;
///   - value scanning is escape-aware: a `\"` inside the value no longer
///     terminates the scan early, so the *full* value slice is returned rather
///     than a truncated prefix.
/// It intentionally does NOT unescape the returned slice — that would require
/// allocation and break this function's zero-allocation, borrow-from-input
/// contract. Callers that need the decoded bytes of an escaped value must
/// unescape themselves; NATS CONNECT auth fields are not escaped in practice.
pub fn jsonGetString(json: []const u8, key: []const u8) ?[]const u8 {
    // Search for "key":"value"
    var pos: usize = 0;
    while (pos + key.len + 4 < json.len) : (pos += 1) {
        if (json[pos] != '"') continue;
        if (!isKeyPosition(json, pos)) continue;
        const key_start = pos + 1;
        if (key_start + key.len >= json.len) break;
        if (!std.mem.eql(u8, json[key_start..][0..key.len], key)) continue;
        if (json[key_start + key.len] != '"') continue;
        // Found key — look for : then "value"
        var scan = key_start + key.len + 1;
        // Skip whitespace and colon
        while (scan < json.len and (json[scan] == ' ' or json[scan] == ':')) : (scan += 1) {}
        if (scan >= json.len or json[scan] != '"') continue;
        const val_start = scan + 1;
        var val_end = val_start;
        while (val_end < json.len and json[val_end] != '"') {
            // Skip an escape pair so an embedded \" does not end the value early.
            if (json[val_end] == '\\' and val_end + 1 < json.len) {
                val_end += 2;
            } else {
                val_end += 1;
            }
        }
        if (val_end >= json.len) continue;
        return json[val_start..val_end];
    }
    return null;
}

/// Extract a boolean value from a JSON object by key.
pub fn jsonGetBool(json: []const u8, key: []const u8) ?bool {
    var pos: usize = 0;
    while (pos + key.len + 4 < json.len) : (pos += 1) {
        if (json[pos] != '"') continue;
        const key_start = pos + 1;
        if (key_start + key.len >= json.len) break;
        if (!std.mem.eql(u8, json[key_start..][0..key.len], key)) continue;
        if (json[key_start + key.len] != '"') continue;
        var scan = key_start + key.len + 1;
        while (scan < json.len and (json[scan] == ' ' or json[scan] == ':')) : (scan += 1) {}
        if (scan + 4 <= json.len and std.mem.eql(u8, json[scan..][0..4], "true")) return true;
        if (scan + 5 <= json.len and std.mem.eql(u8, json[scan..][0..5], "false")) return false;
        return null;
    }
    return null;
}

// --- Helpers ---

/// Up to nine digits and nothing else, as nats-server reads them.
fn parseLen(s: []const u8) ParseError!usize {
    if (s.len == 0 or s.len > 9) return ParseError.InvalidPayloadLength;
    var n: usize = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return ParseError.InvalidPayloadLength;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// A line feed inside a subject would end the line for those it is delivered to.
fn cleanFields(args: []const u8) bool {
    for (args) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
    return true;
}

/// Whether this can be written as one field of a command.
pub fn validField(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (c <= ' ' or c == 0x7f) return false;
    return true;
}

fn validOptional(s: ?[]const u8) bool {
    return validField(s orelse return true);
}

fn startsVerb(line: []const u8, verb: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(line, verb);
}

fn findCrlf(buf: []const u8) ?usize {
    if (buf.len < 2) return null;
    for (0..buf.len - 1) |i| {
        if (buf[i] == '\r' and buf[i + 1] == '\n') return i;
    }
    return null;
}

fn startsWith(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    return std.mem.eql(u8, haystack[0..prefix.len], prefix);
}

fn isGap(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Split on spaces and tabs, skipping consecutive ones
fn splitSpaces(s: []const u8) SpaceIterator {
    return .{ .buf = s, .pos = 0 };
}

const SpaceIterator = struct {
    buf: []const u8,
    pos: usize,

    pub fn next(self: *SpaceIterator) ?[]const u8 {
        // Skip leading spaces
        while (self.pos < self.buf.len and isGap(self.buf[self.pos])) {
            self.pos += 1;
        }
        if (self.pos >= self.buf.len) return null;

        const start = self.pos;
        while (self.pos < self.buf.len and !isGap(self.buf[self.pos])) {
            self.pos += 1;
        }
        return self.buf[start..self.pos];
    }
};

// --- Tests ---

test "parse PING" {
    const result = try parse("PING\r\n");
    try std.testing.expect(result.command == .ping);
    try std.testing.expectEqual(@as(usize, 6), result.bytes_consumed);
}

test "parse PONG" {
    const result = try parse("PONG\r\n");
    try std.testing.expect(result.command == .pong);
    try std.testing.expectEqual(@as(usize, 6), result.bytes_consumed);
}

test "parse +OK" {
    const result = try parse("+OK\r\n");
    try std.testing.expect(result.command == .ok);
    try std.testing.expectEqual(@as(usize, 5), result.bytes_consumed);
}

test "parse -ERR" {
    const result = try parse("-ERR 'Unknown Protocol Operation'\r\n");
    try std.testing.expect(result.command == .err);
    try std.testing.expectEqualStrings("Unknown Protocol Operation", result.command.err);
}

test "parse INFO" {
    const result = try parse("INFO {\"server_id\":\"test\"}\r\n");
    try std.testing.expect(result.command == .info);
    try std.testing.expectEqualStrings("{\"server_id\":\"test\"}", result.command.info.json);
}

test "parse CONNECT" {
    const result = try parse("CONNECT {\"verbose\":false}\r\n");
    try std.testing.expect(result.command == .connect);
    try std.testing.expectEqualStrings("{\"verbose\":false}", result.command.connect.json);
}

test "parse SUB without queue group" {
    const result = try parse("SUB foo.bar 1\r\n");
    try std.testing.expect(result.command == .sub);
    try std.testing.expectEqualStrings("foo.bar", result.command.sub.subject);
    try std.testing.expect(result.command.sub.queue_group == null);
    try std.testing.expectEqualStrings("1", result.command.sub.sid);
}

test "parse SUB with queue group" {
    const result = try parse("SUB foo.bar workers 5\r\n");
    try std.testing.expect(result.command == .sub);
    try std.testing.expectEqualStrings("foo.bar", result.command.sub.subject);
    try std.testing.expectEqualStrings("workers", result.command.sub.queue_group.?);
    try std.testing.expectEqualStrings("5", result.command.sub.sid);
}

test "parse UNSUB without max" {
    const result = try parse("UNSUB 1\r\n");
    try std.testing.expect(result.command == .unsub);
    try std.testing.expectEqualStrings("1", result.command.unsub.sid);
    try std.testing.expect(result.command.unsub.max_msgs == null);
}

test "parse UNSUB with max" {
    const result = try parse("UNSUB 1 10\r\n");
    try std.testing.expect(result.command == .unsub);
    try std.testing.expectEqualStrings("1", result.command.unsub.sid);
    try std.testing.expectEqual(@as(u64, 10), result.command.unsub.max_msgs.?);
}

test "parse PUB without reply" {
    const result = try parse("PUB foo 5\r\nHello\r\n");
    try std.testing.expect(result.command == .pub_msg);
    try std.testing.expectEqualStrings("foo", result.command.pub_msg.subject);
    try std.testing.expect(result.command.pub_msg.reply_to == null);
    try std.testing.expectEqual(@as(usize, 5), result.command.pub_msg.payload_len);
    try std.testing.expectEqualStrings("Hello", result.command.pub_msg.payload);
}

test "parse PUB with reply" {
    const result = try parse("PUB foo reply.to 5\r\nHello\r\n");
    try std.testing.expect(result.command == .pub_msg);
    try std.testing.expectEqualStrings("foo", result.command.pub_msg.subject);
    try std.testing.expectEqualStrings("reply.to", result.command.pub_msg.reply_to.?);
    try std.testing.expectEqualStrings("Hello", result.command.pub_msg.payload);
}

test "parse PUB incomplete payload" {
    const err = parse("PUB foo 10\r\nHello\r\n");
    try std.testing.expectError(ParseError.IncompletePayload, err);
}

test "parse MSG without reply" {
    const result = try parse("MSG foo 1 5\r\nHello\r\n");
    try std.testing.expect(result.command == .msg);
    try std.testing.expectEqualStrings("foo", result.command.msg.subject);
    try std.testing.expectEqualStrings("1", result.command.msg.sid);
    try std.testing.expect(result.command.msg.reply_to == null);
    try std.testing.expectEqualStrings("Hello", result.command.msg.payload);
}

test "parse MSG with reply" {
    const result = try parse("MSG foo 1 reply.to 5\r\nHello\r\n");
    try std.testing.expect(result.command == .msg);
    try std.testing.expectEqualStrings("reply.to", result.command.msg.reply_to.?);
}

test "parse incomplete line" {
    const err = parse("PING");
    try std.testing.expectError(ParseError.IncompleteLine, err);
}

test "parse invalid command" {
    const err = parse("INVALID\r\n");
    try std.testing.expectError(ParseError.InvalidCommand, err);
}

test "parse PUB zero-length payload" {
    const result = try parse("PUB foo 0\r\n\r\n");
    try std.testing.expect(result.command == .pub_msg);
    try std.testing.expectEqual(@as(usize, 0), result.command.pub_msg.payload_len);
    try std.testing.expectEqualStrings("", result.command.pub_msg.payload);
}

test "encode PUB" {
    var buf: [256]u8 = undefined;
    const encoded = encodePub(&buf, "foo.bar", null, "Hello");
    try std.testing.expectEqualStrings("PUB foo.bar 5\r\nHello\r\n", encoded);
}

test "encode PUB with reply" {
    var buf: [256]u8 = undefined;
    const encoded = encodePub(&buf, "foo", "inbox.123", "Hi");
    try std.testing.expectEqualStrings("PUB foo inbox.123 2\r\nHi\r\n", encoded);
}

test "encode MSG" {
    var buf: [256]u8 = undefined;
    const encoded = encodeMsg(&buf, "foo", "1", null, "Hello");
    try std.testing.expectEqualStrings("MSG foo 1 5\r\nHello\r\n", encoded);
}

test "encode SUB" {
    var buf: [256]u8 = undefined;
    const encoded = encodeSub(&buf, "foo.>", null, "1");
    try std.testing.expectEqualStrings("SUB foo.> 1\r\n", encoded);
}

test "encode SUB with queue" {
    var buf: [256]u8 = undefined;
    const encoded = encodeSub(&buf, "foo.bar", "workers", "5");
    try std.testing.expectEqualStrings("SUB foo.bar workers 5\r\n", encoded);
}

test "encode ERR" {
    var buf: [256]u8 = undefined;
    const encoded = encodeErr(&buf, "Authorization Violation");
    try std.testing.expectEqualStrings("-ERR 'Authorization Violation'\r\n", encoded);
}

test "roundtrip PUB parse-encode" {
    const input = "PUB test.subject reply.inbox 11\r\nHello World\r\n";
    const result = try parse(input);
    const pub_msg = result.command.pub_msg;

    var buf: [256]u8 = undefined;
    const encoded = encodePub(&buf, pub_msg.subject, pub_msg.reply_to, pub_msg.payload);
    try std.testing.expectEqualStrings(input, encoded);
}

test "jsonGetString" {
    const json = "{\"verbose\":false,\"auth_token\":\"secret123\",\"name\":\"test\"}";
    try std.testing.expectEqualStrings("secret123", jsonGetString(json, "auth_token").?);
    try std.testing.expectEqualStrings("test", jsonGetString(json, "name").?);
    try std.testing.expect(jsonGetString(json, "missing") == null);
}

test "jsonGetBool" {
    const json = "{\"verbose\":true,\"pedantic\":false}";
    try std.testing.expectEqual(true, jsonGetBool(json, "verbose").?);
    try std.testing.expectEqual(false, jsonGetBool(json, "pedantic").?);
    try std.testing.expect(jsonGetBool(json, "missing") == null);
}

test "jsonGetString ignores a key that only appears inside a value" {
    // The real object has no "pass" key; "pass" appears only inside the "name"
    // value. Structure anchoring must not report it as a field.
    const json = "{\"name\":\"the \\\"pass\\\" phrase\",\"auth_token\":\"real\"}";
    try std.testing.expect(jsonGetString(json, "pass") == null);
    try std.testing.expectEqualStrings("real", jsonGetString(json, "auth_token").?);
}

test "jsonGetString returns the full value when it contains an escaped quote" {
    // Token is `ab"cd` on the wire as ab\"cd. The scan must reach the true
    // closing quote and return the whole (still-escaped) slice, not `ab`.
    const json = "{\"auth_token\":\"ab\\\"cd\"}";
    try std.testing.expectEqualStrings("ab\\\"cd", jsonGetString(json, "auth_token").?);
}

test "parse HPUB without reply" {
    const input = "HPUB foo 18 23\r\nNATS/1.0\r\nA: B\r\n\r\nHello\r\n";
    const result = try parse(input);
    try std.testing.expect(result.command == .hpub);
    const hpub = result.command.hpub;
    try std.testing.expectEqualStrings("foo", hpub.subject);
    try std.testing.expect(hpub.reply_to == null);
    try std.testing.expectEqual(@as(usize, 18), hpub.header_len);
    try std.testing.expectEqual(@as(usize, 23), hpub.total_len);
    try std.testing.expectEqualStrings("NATS/1.0\r\nA: B\r\n\r\n", hpub.headers);
    try std.testing.expectEqualStrings("Hello", hpub.payload);
}

test "parse HPUB with reply" {
    const input = "HPUB foo reply.to 18 23\r\nNATS/1.0\r\nA: B\r\n\r\nHello\r\n";
    const result = try parse(input);
    try std.testing.expect(result.command == .hpub);
    try std.testing.expectEqualStrings("reply.to", result.command.hpub.reply_to.?);
    try std.testing.expectEqualStrings("Hello", result.command.hpub.payload);
}

test "parse HPUB headers only no payload" {
    const input = "HPUB foo 18 18\r\nNATS/1.0\r\nA: B\r\n\r\n\r\n";
    const result = try parse(input);
    try std.testing.expect(result.command == .hpub);
    try std.testing.expectEqual(@as(usize, 18), result.command.hpub.header_len);
    try std.testing.expectEqual(@as(usize, 18), result.command.hpub.total_len);
    try std.testing.expectEqualStrings("", result.command.hpub.payload);
}

test "parse HPUB incomplete" {
    const err = parse("HPUB foo 18 23\r\nNATS/1.0\r\n");
    try std.testing.expectError(ParseError.IncompletePayload, err);
}

test "parse HMSG without reply" {
    const input = "HMSG foo 1 18 23\r\nNATS/1.0\r\nA: B\r\n\r\nHello\r\n";
    const result = try parse(input);
    try std.testing.expect(result.command == .hmsg);
    const hmsg = result.command.hmsg;
    try std.testing.expectEqualStrings("foo", hmsg.subject);
    try std.testing.expectEqualStrings("1", hmsg.sid);
    try std.testing.expect(hmsg.reply_to == null);
    try std.testing.expectEqual(@as(usize, 18), hmsg.header_len);
    try std.testing.expectEqualStrings("NATS/1.0\r\nA: B\r\n\r\n", hmsg.headers);
    try std.testing.expectEqualStrings("Hello", hmsg.payload);
}

test "parse HMSG with reply" {
    const input = "HMSG foo 1 reply.to 18 23\r\nNATS/1.0\r\nA: B\r\n\r\nHello\r\n";
    const result = try parse(input);
    try std.testing.expect(result.command == .hmsg);
    try std.testing.expectEqualStrings("reply.to", result.command.hmsg.reply_to.?);
}

test "encode HPUB" {
    var buf: [512]u8 = undefined;
    const hdrs = "NATS/1.0\r\nA: B\r\n\r\n";
    const encoded = encodeHpub(&buf, "foo", null, hdrs, "Hello");
    try std.testing.expectEqualStrings("HPUB foo 18 23\r\nNATS/1.0\r\nA: B\r\n\r\nHello\r\n", encoded);
}

test "encode HMSG" {
    var buf: [512]u8 = undefined;
    const hdrs = "NATS/1.0\r\nA: B\r\n\r\n";
    const encoded = encodeHmsg(&buf, "foo", "1", null, hdrs, "Hello");
    try std.testing.expectEqualStrings("HMSG foo 1 18 23\r\nNATS/1.0\r\nA: B\r\n\r\nHello\r\n", encoded);
}

test "encoders reject undersized buffers instead of overflowing" {
    // "PUB foo.bar 5\r\nHello\r\n" is 22 bytes; a 21-byte buffer must not be written past.
    var small: [21]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), encodePub(&small, "foo.bar", null, "Hello").len);

    // Exactly-sized buffer must still succeed.
    var exact: [22]u8 = undefined;
    try std.testing.expectEqualStrings("PUB foo.bar 5\r\nHello\r\n", encodePub(&exact, "foo.bar", null, "Hello"));

    // Every encoder returns an empty slice on a zero-length buffer rather than
    // dereferencing out of bounds.
    var empty: [0]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), encodeInfo(&empty, "{}").len);
    try std.testing.expectEqual(@as(usize, 0), encodeConnect(&empty, "{}").len);
    try std.testing.expectEqual(@as(usize, 0), encodeSub(&empty, "foo", null, "1").len);
    try std.testing.expectEqual(@as(usize, 0), encodeUnsub(&empty, "1", 5).len);
    try std.testing.expectEqual(@as(usize, 0), encodeMsg(&empty, "foo", "1", null, "hi").len);
    try std.testing.expectEqual(@as(usize, 0), encodeHpub(&empty, "foo", null, "NATS/1.0\r\n\r\n", "hi").len);
    try std.testing.expectEqual(@as(usize, 0), encodeHmsg(&empty, "foo", "1", null, "NATS/1.0\r\n\r\n", "hi").len);
    try std.testing.expectEqual(@as(usize, 0), encodePing(&empty).len);
    try std.testing.expectEqual(@as(usize, 0), encodePong(&empty).len);
    try std.testing.expectEqual(@as(usize, 0), encodeOk(&empty).len);
    try std.testing.expectEqual(@as(usize, 0), encodeErr(&empty, "boom").len);
}

test "a length is up to nine digits, and what is over the limits is refused at the line" {
    const E = ParseError;
    for ([_][]const u8{ "18446744073709551615", "18446744073709551613", "1000000000", "-1", "+5", "1_0", "0x5", "5a" }) |len| {
        var buf: [128]u8 = undefined;
        for ([_][]const u8{ "PUB x {s}\r\nhello\r\n", "MSG x 1 {s}\r\nhello\r\n", "HPUB x 0 {s}\r\nhello\r\n", "HPUB x {s} 5\r\nhello\r\n", "HMSG x 1 0 {s}\r\nhello\r\n" }) |form| {
            const at = std.mem.indexOf(u8, form, "{s}").?;
            const line = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ form[0..at], len, form[at + 3 ..] });
            try std.testing.expectError(E.InvalidPayloadLength, parse(line));
        }
    }
    const limits: Limits = .{ .max_control_line = 16, .max_payload = 5 };
    _ = try parseLimited("PUB x 5\r\nhello\r\n", limits);
    try std.testing.expectError(E.PayloadTooLarge, parseLimited("PUB x 6\r\n", limits));
    try std.testing.expectError(E.PayloadTooLarge, parseLimited("HPUB x 0 6\r\n", limits));
    try std.testing.expectError(E.PayloadTooLarge, parseLimited("MSG x 1 6\r\n", limits));
    try std.testing.expectError(E.PayloadTooLarge, parseLimited("HMSG x 1 0 6\r\n", limits));
    _ = try parseLimited("SUB 789012345 16\r\n", limits);
    try std.testing.expectError(E.ControlLineTooLong, parseLimited("SUB 7890123456 17\r\n", limits));
    try std.testing.expectError(E.IncompleteLine, parseLimited("SUB 789012345 16\r", limits));
    try std.testing.expectError(E.ControlLineTooLong, parseLimited("SUB 789012345 16xx", limits));
}

test "a field can neither end a line nor begin another command" {
    for ([_][]const u8{ "PUB a\nb 1\r\nx\r\n", "PUB a b\rc 1\r\nx\r\n", "SUB a\x00b 1\r\n", "SUB a b 1 2\r\n", "UNSUB 1 2 3\r\n", "PUB a b 1 1\r\nx\r\n", "HPUB a b 0 1 1\r\nx\r\n" }) |line|
        try std.testing.expectError(ParseError.InvalidCommand, parse(line));
    var buf: [256]u8 = undefined;
    for ([_][]const u8{ "", "a b", "a\r\nPUB c 0\r\n", "a\tb" }) |bad| {
        try std.testing.expectEqual(0, encodePub(&buf, bad, null, "x").len);
        try std.testing.expectEqual(0, encodePub(&buf, "a", bad, "x").len);
        try std.testing.expectEqual(0, encodeSub(&buf, bad, null, "1").len);
        try std.testing.expectEqual(0, encodeSub(&buf, "a", bad, "1").len);
        try std.testing.expectEqual(0, encodeUnsub(&buf, bad, null).len);
        try std.testing.expectEqual(0, encodeMsg(&buf, bad, "1", null, "x").len);
        try std.testing.expectEqual(0, encodeMsg(&buf, "a", "1", bad, "x").len);
        try std.testing.expectEqual(0, encodeHpub(&buf, bad, null, "", "x").len);
        try std.testing.expectEqual(0, encodeHmsg(&buf, "a", "1", bad, "", "x").len);
    }
    // nats-server takes tabs between fields, and commands in any case.
    try std.testing.expectEqualStrings("q", (try parse("sub\ta\t q 1\r\n")).command.sub.queue_group.?);
}
