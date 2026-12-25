//! One log entry as data: a fixed head and a list of length-prefixed fields.
//!
//! A field is `id, name length, value length, name, value`. Nothing is delimited by a byte that
//! can occur inside a value, so a message holding newlines, NULs or something that looks like
//! another entry is still one field of one entry. The id says who vouches for the field: ids the
//! daemon sets from the kernel's or init's word are `attested`, everything copied from a sender's
//! message is not, and no message content can choose its own id.
const std = @import("std");

pub const Severity = enum(u3) { emerg, alert, crit, err, warning, notice, info, debug };

pub const Facility = enum(u5) {
    kern,
    user,
    mail,
    daemon,
    auth,
    syslog,
    lpr,
    news,
    uucp,
    cron,
    authpriv,
    ftp,
    ntp,
    audit,
    alert,
    clock,
    local0,
    local1,
    local2,
    local3,
    local4,
    local5,
    local6,
    local7,

    pub const count = 24;
};

/// Which door the entry came through. Set by the daemon, never by the sender.
pub const Source = enum(u8) {
    /// A datagram on /dev/log.
    syslog = 1,
    /// The kernel's own message (facility 0 on /dev/kmsg, which userspace cannot write).
    kernel = 2,
    /// Written to /dev/kmsg by a process.
    kmsg = 3,
    /// A line a service wrote to its standard output or error.
    output = 4,
    /// zlogd itself.
    internal = 5,
};

pub const Flags = packed struct(u8) {
    /// The message was longer than the limit and its end is missing.
    truncated: bool = false,
    /// The datagram did not parse; the message is the datagram as it arrived.
    unparsed: bool = false,
    /// An output line was cut at the line limit; the next entry continues it.
    partial: bool = false,
    /// Some fields did not fit and were left out.
    fields_dropped: bool = false,
    _reserved: u4 = 0,
};

/// Which log an entry is in: `user` holds what ordinary users send, `system` everything else, so
/// that no user can push out what the system logged.
pub const Stream = enum { system, user };

pub const FieldId = enum(u8) {
    message = 1,

    // Attested: from the kernel (credentials, record numbers) or from init (the unit's name).
    unit = 16,
    pid = 17,
    uid = 18,
    gid = 19,
    kernel_seq = 20,

    // Claimed: whatever the sender wrote.
    tag = 32,
    claimed_pid = 33,
    hostname = 34,
    msgid = 35,
    claimed_time = 36,

    // Claimed and named; these may repeat.
    /// RFC 5424 structured data. The name is `SD-ID` or `SD-ID SP PARAM-NAME`; neither part can
    /// contain a space, so the pair is unambiguous.
    structured = 64,
    /// A key of a kernel record's dictionary (SUBSYSTEM, DEVICE).
    kernel_dict = 65,

    _,

    pub fn attested(id: FieldId) bool {
        const n = @backingInt(id);
        return n >= 16 and n < 32;
    }
    pub fn named(id: FieldId) bool {
        return @backingInt(id) >= 64;
    }
    /// The value is a little-endian u64.
    pub fn isInt(id: FieldId) bool {
        return switch (id) {
            .pid, .uid, .gid, .kernel_seq => true,
            else => false,
        };
    }
    pub fn known(id: FieldId) bool {
        return switch (id) {
            .message, .unit, .pid, .uid, .gid, .kernel_seq, .tag, .claimed_pid, .hostname, .msgid, .claimed_time, .structured, .kernel_dict => true,
            _ => false,
        };
    }
};

pub const head_len = 40;
const field_head_len = 6;
/// The largest encoded entry. A frame never crosses a 64 KiB block (format.zig).
pub const max_len = 48 * 1024;
pub const max_message = 32 * 1024;
pub const max_fields = 96;
/// An SD-ID and a PARAM-NAME are at most 32 bytes each (RFC 5424 §6), plus the space.
pub const max_name = 65;
pub const max_unit = 64;

pub const Head = struct {
    /// Nanoseconds since 1970, UTC.
    realtime: i64,
    /// Nanoseconds on the monotonic clock of `boot`.
    monotonic: u64,
    boot: [16]u8,
    severity: Severity,
    facility: Facility,
    source: Source,
    flags: Flags = .{},
};

pub const Field = struct {
    id: FieldId,
    name: []const u8,
    value: []const u8,

    pub fn int(f: Field) ?u64 {
        if (!f.id.isInt() or f.value.len != 8) return null;
        return std.mem.readInt(u64, f.value[0..8], .little);
    }
};

/// A unit name: 1 to 64 bytes of `[A-Za-z0-9._@:-]`, not starting with '-' or '.'.
pub fn validUnit(name: []const u8) bool {
    if (name.len == 0 or name.len > max_unit) return false;
    if (name[0] == '-' or name[0] == '.') return false;
    for (name) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '@', ':', '-' => {},
        else => return false,
    };
    return true;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    for (name) |c| if (c < 0x20 or c > 0x7e) return false;
    return true;
}

/// Encodes one entry into a caller's buffer. A field that does not fit is left out and the entry
/// is flagged; adding never fails.
pub const Builder = struct {
    buf: []u8,
    len: usize,
    fields: u16 = 0,
    flags: Flags,

    pub fn init(buf: *[max_len]u8, head: Head) Builder {
        std.mem.writeInt(i64, buf[0..8], head.realtime, .little);
        std.mem.writeInt(u64, buf[8..16], head.monotonic, .little);
        buf[16..32].* = head.boot;
        buf[32] = @backingInt(head.severity);
        buf[33] = @backingInt(head.facility);
        buf[34] = @backingInt(head.source);
        return .{ .buf = buf, .len = head_len, .flags = head.flags };
    }

    /// Start a field whose value the caller writes a piece at a time with `push`.
    pub fn open(b: *Builder, id: FieldId, name: []const u8) ?Open {
        std.debug.assert(id.named() == (name.len != 0));
        if (b.fields == max_fields or (id.named() and !validName(name)) or
            b.buf.len - b.len < field_head_len + name.len)
        {
            b.flags.fields_dropped = true;
            return null;
        }
        b.buf[b.len] = @backingInt(id);
        b.buf[b.len + 1] = @intCast(name.len);
        @memcpy(b.buf[b.len + field_head_len ..][0..name.len], name);
        return .{ .b = b, .start = b.len, .end = b.len + field_head_len + name.len };
    }

    pub const Open = struct {
        b: *Builder,
        start: usize,
        end: usize,

        /// False when the value does not fit; the field must then be abandoned.
        pub fn push(o: *Open, bytes: []const u8) bool {
            if (o.b.buf.len - o.end < bytes.len) {
                o.b.flags.fields_dropped = true;
                return false;
            }
            @memcpy(o.b.buf[o.end..][0..bytes.len], bytes);
            o.end += bytes.len;
            return true;
        }
        pub fn close(o: *Open) void {
            const name_len: usize = o.b.buf[o.start + 1];
            const value_len = o.end - o.start - field_head_len - name_len;
            std.mem.writeInt(u32, o.b.buf[o.start + 2 ..][0..4], @intCast(value_len), .little);
            o.b.len = o.end;
            o.b.fields += 1;
        }
    };

    pub fn add(b: *Builder, id: FieldId, name: []const u8, value: []const u8) void {
        var o = b.open(id, name) orelse return;
        if (o.push(value)) o.close();
    }

    pub fn addInt(b: *Builder, id: FieldId, value: u64) void {
        std.debug.assert(id.isInt());
        var v: [8]u8 = undefined;
        std.mem.writeInt(u64, &v, value, .little);
        b.add(id, "", &v);
    }

    /// The message, cut at `max_message` and flagged if longer. Add it before anything of
    /// unbounded size, so it always fits.
    pub fn addMessage(b: *Builder, text: []const u8) void {
        if (text.len > max_message) b.flags.truncated = true;
        b.add(.message, "", text[0..@min(text.len, max_message)]);
    }

    pub fn finish(b: *Builder) []const u8 {
        b.buf[35] = @bitCast(b.flags);
        std.mem.writeInt(u16, b.buf[36..38], b.fields, .little);
        std.mem.writeInt(u16, b.buf[38..40], 0, .little);
        return b.buf[0..b.len];
    }
};

pub const DecodeError = error{InvalidEntry};

/// A validated view of an encoded entry; slices point into the payload.
pub const View = struct {
    head: Head,
    payload: []const u8,

    /// Checks everything once, so iteration afterwards cannot fail.
    pub fn decode(payload: []const u8) DecodeError!View {
        if (payload.len < head_len or payload.len > max_len) return error.InvalidEntry;
        if (payload[32] > 7 or payload[33] >= Facility.count) return error.InvalidEntry;
        const source: Source = switch (payload[34]) {
            1...5 => @fromBackingInt(@intCast(payload[34])),
            else => return error.InvalidEntry,
        };
        const flags: Flags = @bitCast(payload[35]);
        if (flags._reserved != 0) return error.InvalidEntry;
        if (std.mem.readInt(u16, payload[38..40], .little) != 0) return error.InvalidEntry;
        const n = std.mem.readInt(u16, payload[36..38], .little);
        if (n > max_fields) return error.InvalidEntry;
        var pos: usize = head_len;
        var seen: u64 = 0;
        for (0..n) |_| {
            if (payload.len - pos < field_head_len) return error.InvalidEntry;
            const id: FieldId = @fromBackingInt(@intCast(payload[pos]));
            const name_len: usize = payload[pos + 1];
            const value_len: usize = std.mem.readInt(u32, payload[pos + 2 ..][0..4], .little);
            pos += field_head_len;
            if (payload.len - pos < name_len or payload.len - pos - name_len < value_len) return error.InvalidEntry;
            if (id.named()) {
                if (!validName(payload[pos..][0..name_len])) return error.InvalidEntry;
            } else {
                if (name_len != 0) return error.InvalidEntry;
                const bit = @as(u64, 1) << @intCast(@backingInt(id));
                if (seen & bit != 0) return error.InvalidEntry;
                seen |= bit;
            }
            if (id.isInt() and value_len != 8) return error.InvalidEntry;
            pos += name_len + value_len;
        }
        if (pos != payload.len) return error.InvalidEntry;
        return .{
            .head = .{
                .realtime = std.mem.readInt(i64, payload[0..8], .little),
                .monotonic = std.mem.readInt(u64, payload[8..16], .little),
                .boot = payload[16..32].*,
                .severity = @fromBackingInt(@intCast(payload[32])),
                .facility = @fromBackingInt(@intCast(payload[33])),
                .source = source,
                .flags = flags,
            },
            .payload = payload,
        };
    }

    pub fn iterate(v: *const View) Iterator {
        return .{ .rest = v.payload[head_len..] };
    }

    pub fn get(v: *const View, id: FieldId) ?[]const u8 {
        var it = v.iterate();
        while (it.next()) |f| if (f.id == id) return f.value;
        return null;
    }

    pub fn getInt(v: *const View, id: FieldId) ?u64 {
        var it = v.iterate();
        while (it.next()) |f| if (f.id == id) return f.int();
        return null;
    }
};

pub const Iterator = struct {
    rest: []const u8,

    pub fn next(it: *Iterator) ?Field {
        if (it.rest.len == 0) return null;
        const name_len: usize = it.rest[1];
        const value_len: usize = std.mem.readInt(u32, it.rest[2..6], .little);
        const name = it.rest[field_head_len..][0..name_len];
        const value = it.rest[field_head_len + name_len ..][0..value_len];
        const f: Field = .{ .id = @fromBackingInt(@intCast(it.rest[0])), .name = name, .value = value };
        it.rest = it.rest[field_head_len + name_len + value_len ..];
        return f;
    }
};
