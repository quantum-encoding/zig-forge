//! Connection IDs: the ones we issue and the ones the peer issues (RFC 9000 section 5.1).
const std = @import("std");
const packet = @import("packet.zig");
const frame = @import("frame.zig");
const ConnId = packet.ConnId;

/// What we advertise as active_connection_id_limit, and the most we ever issue at once.
pub const limit = 4;
/// RETIRE_CONNECTION_ID frames owed before the peer is refused (section 5.1.2).
const max_retiring = 32;

pub const Token = [16]u8;

pub const Local = struct {
    const Entry = struct {
        seq: u64,
        cid: ConnId,
        token: Token,
        /// NEW_CONNECTION_ID must (still, or again) be sent.
        announce: bool,
        /// The peer was told of it at least once.
        sent: bool,
    };

    list: [limit]Entry = undefined,
    len: usize = 0,
    next_seq: u64 = 0,

    pub fn entries(l: *Local) []Entry {
        return l.list[0..l.len];
    }

    pub fn add(l: *Local, cid: ConnId, token: Token, announce: bool) void {
        l.list[l.len] = .{ .seq = l.next_seq, .cid = cid, .token = token, .announce = announce, .sent = !announce };
        l.len += 1;
        l.next_seq += 1;
    }

    pub fn find(l: *Local, seq: u64) ?*Entry {
        for (l.entries()) |*e| if (e.seq == seq) return e;
        return null;
    }

    /// Handle RETIRE_CONNECTION_ID. Returns the ID that stopped being ours, null when it was
    /// retired before.
    pub fn retire(l: *Local, seq: u64) error{ProtocolViolation}!?ConnId {
        if (seq >= l.next_seq) return error.ProtocolViolation;
        for (l.entries(), 0..) |e, i| {
            if (e.seq != seq) continue;
            // Section 19.16: greater than any sent to the peer.
            if (!e.sent) return error.ProtocolViolation;
            const cid = e.cid;
            l.len -= 1;
            l.list[i] = l.list[l.len];
            return cid;
        }
        return null;
    }
};

pub const Remote = struct {
    const Entry = struct {
        seq: u64,
        cid: ConnId,
        token: ?Token,
        /// Packets were sent to it.
        used: bool = false,
    };

    list: [limit]Entry = undefined,
    len: usize = 0,
    /// Index of the one in use; always valid once `len > 0`.
    active: usize = 0,
    /// Everything below is retired, by the peer's request or because we moved on.
    floor: u64 = 0,
    retiring: [max_retiring]u64 = undefined,
    retiring_len: usize = 0,

    pub fn init(cid: ConnId) Remote {
        var r: Remote = .{};
        r.list[0] = .{ .seq = 0, .cid = cid, .token = null, .used = true };
        r.len = 1;
        return r;
    }

    pub fn current(r: *const Remote) ConnId {
        return r.list[r.active].cid;
    }

    pub fn entries(r: *Remote) []Entry {
        return r.list[0..r.len];
    }

    pub const AddError = error{ ProtocolViolation, ConnectionIdLimitError };

    /// Handle NEW_CONNECTION_ID (section 19.15).
    pub fn add(r: *Remote, f: frame.NewConnectionId) AddError!void {
        if (r.current().len == 0) return error.ProtocolViolation;
        for (r.entries()) |*e| {
            const same_cid = e.cid.eql(&f.cid);
            if (e.seq == f.seq) {
                // Seq 0 has no token here unless the server's parameters gave one.
                const same_token = if (e.token) |t| std.crypto.timing_safe.eql(Token, t, f.reset_token) else true;
                if (!same_cid or !same_token) return error.ProtocolViolation;
                return;
            }
            if (same_cid) return error.ProtocolViolation;
        }
        if (f.seq < r.floor) return r.queueRetire(f.seq);

        if (f.retire_prior_to > r.floor) {
            r.floor = f.retire_prior_to;
            var i: usize = 0;
            while (i < r.len) {
                if (r.list[i].seq < r.floor) {
                    try r.queueRetire(r.list[i].seq);
                    r.len -= 1;
                    r.list[i] = r.list[r.len];
                } else i += 1;
            }
        }
        if (r.len == limit) return error.ConnectionIdLimitError;
        r.list[r.len] = .{ .seq = f.seq, .cid = f.cid, .token = f.reset_token };
        r.len += 1;
        r.useLowest();
    }

    /// Always the lowest, so that `floor` covers every one used and given up.
    fn useLowest(r: *Remote) void {
        r.active = r.lowest();
        r.list[r.active].used = true;
    }

    fn lowest(r: *const Remote) usize {
        var best: usize = 0;
        for (r.list[0..r.len], 0..) |e, i| if (e.seq < r.list[best].seq) {
            best = i;
        };
        return best;
    }

    /// Use another ID, if the peer gave us one, and retire the one in use (section 9.5).
    pub fn rotate(r: *Remote) AddError!void {
        if (r.len < 2) return;
        const old = r.list[r.active].seq;
        r.len -= 1;
        r.list[r.active] = r.list[r.len];
        r.useLowest();
        try r.queueRetire(old);
        // Retire what sorts below the new one, so a late NEW_CONNECTION_ID cannot revive it.
        r.floor = @max(r.floor, r.list[r.active].seq);
    }

    pub fn queueRetire(r: *Remote, seq: u64) error{ConnectionIdLimitError}!void {
        for (r.retiring[0..r.retiring_len]) |s| if (s == seq) return;
        if (r.retiring_len == max_retiring) return error.ConnectionIdLimitError;
        r.retiring[r.retiring_len] = seq;
        r.retiring_len += 1;
    }

    pub fn popRetire(r: *Remote) void {
        r.retiring_len -= 1;
        r.retiring[0] = r.retiring[r.retiring_len];
    }

    /// Whether `tail`, the last 16 bytes of an unreadable datagram, is a stateless reset token
    /// of an ID we have sent to (section 10.3.1). Looks at every token whatever matches.
    pub fn isReset(r: *Remote, tail: Token) bool {
        var hit = false;
        for (r.entries()) |e| {
            const t = e.token orelse continue;
            if (std.crypto.timing_safe.eql(Token, t, tail) and e.used) hit = true;
        }
        return hit;
    }
};
