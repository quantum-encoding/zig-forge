//! uTP (BEP 29): a byte stream over UDP that gives way to other traffic. No sockets and no
//! clock: the caller hands in packets and the time, and sends what comes out.

const std = @import("std");
const address = @import("address.zig");
const Address = address.Address;
const Allocator = std.mem.Allocator;

/// Microseconds on a clock that nobody sets.
pub const Micros = u64;

pub const header_length = 20;
/// Fits every path that IPv6 fits, tunnels included, without being cut up.
pub const max_packet = 1200;
const max_payload = max_packet - header_length;
/// Packets on their way in one direction, and those kept until a gap is filled.
const ring = 1024;
/// Data taken from the caller before it is sent.
const max_pending = 256 << 10;
const max_sack = 64;
/// Data that a caller has not taken, or that waits for a gap: of one connection, and of all.
const max_held = (ring - 1) * max_payload;
pub const max_held_in_all = 32 << 20;

const target_delay = 100_000;
/// Most the window grows in a round trip, once it has found its size.
const gain = 3000;
const min_window = max_packet;
const max_window = ring * max_payload;
const first_timeout = 1_000_000;
const min_timeout = 500_000;
const max_timeout = 30_000_000;
const max_timeouts = 6;
const max_syn_timeouts = 3;
const linger = 5_000_000;
const base_interval = 60_000_000;

const Type = enum(u4) { data = 0, fin = 1, state = 2, reset = 3, syn = 4, _ };

const Header = struct {
    type: Type,
    id: u16,
    timestamp: u32,
    delay: u32,
    window: u32,
    seq: u16,
    ack: u16,

    fn write(h: Header, out: *[header_length]u8, extension: u8) void {
        out[0] = @as(u8, @backingInt(h.type)) << 4 | 1;
        out[1] = extension;
        std.mem.writeInt(u16, out[2..4], h.id, .big);
        std.mem.writeInt(u32, out[4..8], h.timestamp, .big);
        std.mem.writeInt(u32, out[8..12], h.delay, .big);
        std.mem.writeInt(u32, out[12..16], h.window, .big);
        std.mem.writeInt(u16, out[16..18], h.seq, .big);
        std.mem.writeInt(u16, out[18..20], h.ack, .big);
    }
};

const Packet = struct {
    header: Header,
    sack: []const u8,
    payload: []const u8,

    fn parse(b: []const u8) ?Packet {
        if (b.len < header_length or b[0] & 0xf != 1) return null;
        const kind: Type = @fromBackingInt(@intCast(b[0] >> 4));
        if (@backingInt(kind) > @backingInt(Type.syn)) return null;
        var p: Packet = .{ .header = .{
            .type = kind,
            .id = std.mem.readInt(u16, b[2..4], .big),
            .timestamp = std.mem.readInt(u32, b[4..8], .big),
            .delay = std.mem.readInt(u32, b[8..12], .big),
            .window = std.mem.readInt(u32, b[12..16], .big),
            .seq = std.mem.readInt(u16, b[16..18], .big),
            .ack = std.mem.readInt(u16, b[18..20], .big),
        }, .sack = "", .payload = "" };
        var rest = b[header_length..];
        var next = b[1];
        while (next != 0) {
            if (rest.len < 2 or rest.len - 2 < rest[1]) return null;
            const body = rest[2..][0..rest[1]];
            // BEP 29 wants multiples of four bytes; libtorrent sends single ones.
            if (next == 1) p.sack = body;
            next = rest[0];
            rest = rest[2 + body.len ..];
        }
        p.payload = rest;
        return p;
    }
};

/// Whether a datagram can be uTP; other protocols may share the port.
pub fn looksRight(b: []const u8) bool {
    return Packet.parse(b) != null;
}

const Sent = struct {
    /// Header room and payload. Null: acknowledged.
    bytes: ?[]u8 = null,
    fin: bool = false,
    times: u8 = 0,
    lost: bool = false,
    at: Micros = 0,

    fn size(p: *const Sent) usize {
        return p.bytes.?.len;
    }
};

pub const State = enum { connecting, accepted, connected, closed };

pub const Socket = struct {
    to: Address,
    state: State,
    receive_id: u16,
    send_id: u16,

    // Sending. `out[seq % ring]` for the packets from `oldest` up to `next_seq`.
    out: [ring]Sent = @splat(.{}),
    oldest: u16,
    next_seq: u16,
    pending: std.ArrayList(u8) = .empty,
    pending_start: usize = 0,
    in_flight: usize = 0,
    window: usize = 2 * max_packet,
    slow_start: bool = true,
    their_window: u32 = max_packet,
    /// Losses up to here have been answered with a smaller window.
    recovered: u16,
    duplicate_acks: u8 = 0,
    rtt: i64 = 0,
    rtt_var: i64 = 0,
    timeout: Micros = first_timeout,
    timeouts: u8 = 0,
    timer: Micros,
    begun_at: Micros = 0,
    /// Something came since the last timeout.
    heard: bool = false,
    closing: bool = false,
    fin_sent: bool = false,
    closing_at: Micros = 0,

    // Receiving.
    ack: u16 = 0,
    ahead: [ring]?[]u8 = @splat(null),
    ahead_bytes: usize = 0,
    fin_at: ?u16 = null,
    ended: bool = false,
    /// In order, for the caller to take and clear.
    in: std.ArrayList(u8) = .empty,
    ack_due: bool = false,

    // Delay, both ways, on clocks that have nothing to do with each other.
    reply_delay: u32 = 0,
    base: [3]?u32 = @splat(null),
    base_at: Micros,
    /// How much longer than the shortest the last few packets took.
    queueing: [4]u32 = @splat(0),
    /// Nobody holds it any more; it goes when what was handed over has arrived.
    released: bool = false,
    /// From someone else, and not taken by the caller yet.
    inbound: bool = false,

    fn deinit(s: *Socket, gpa: Allocator) void {
        for (&s.out) |*p| if (p.bytes) |b| gpa.free(b);
        for (s.ahead) |x| if (x) |b| gpa.free(b);
        s.pending.deinit(gpa);
        s.in.deinit(gpa);
        s.* = undefined;
    }

    fn waiting(s: *const Socket) usize {
        return s.pending.items.len - s.pending_start;
    }

    /// How much `send` takes.
    pub fn room(s: *const Socket) usize {
        return max_pending -| s.waiting();
    }

    /// Take as much of `bytes` as there is room for.
    pub fn send(s: *Socket, gpa: Allocator, bytes: []const u8) Allocator.Error!usize {
        if (s.closing or s.state == .closed) return bytes.len;
        const n = @min(bytes.len, s.room());
        try s.pending.appendSlice(gpa, bytes[0..n]);
        return n;
    }

    /// Everything handed over has arrived.
    pub fn idle(s: *const Socket) bool {
        return s.waiting() == 0 and s.oldest == s.next_seq;
    }

    /// No more to send. What was handed over still goes out.
    pub fn close(s: *Socket, now: Micros) void {
        if (s.closing) return;
        s.closing = true;
        s.closing_at = now;
        if (s.state == .connecting or s.state == .accepted) s.state = .closed;
    }

    fn held(s: *const Socket) usize {
        return s.ahead_bytes + s.in.items.len;
    }

    fn receiveWindow(s: *const Socket) u32 {
        return @intCast(max_held -| s.held());
    }

    // ---- receiving ----

    /// `spare` is what all connections together may still hold.
    fn accept(s: *Socket, gpa: Allocator, p: *const Packet, spare: usize, now: Micros) Allocator.Error!void {
        const h = &p.header;
        if (h.type == .syn) {
            // Our answer was lost.
            if (s.state == .accepted) s.ack_due = true;
            return;
        }
        // An acknowledgement of what was never sent, or long ago, is not from the peer.
        const sent = h.ack -% s.oldest +% 1; // packets it acknowledges
        const outstanding = s.next_seq -% s.oldest;
        const fresh = sent <= outstanding;
        if (!fresh and s.oldest -% 1 -% h.ack > ring) return;
        if (h.type == .reset) {
            if (fresh) s.state = .closed;
            return;
        }
        if (s.state == .connecting) {
            if (h.type != .state or sent != 1) return;
            s.state = .connected;
            // The next packet has the number that this one shows.
            s.ack = h.seq -% 1;
        } else if (s.state == .accepted) {
            // The number that was sent to its address, and no other near it.
            if (!fresh) return;
            s.state = .connected;
        }

        s.heard = true;
        s.their_window = h.window;
        s.reply_delay = @as(u32, @truncate(now)) -% h.timestamp;
        if (h.delay != 0) s.learnDelay(h.delay, now);
        try s.acknowledged(gpa, p, if (fresh) sent else 0, now);
        switch (h.type) {
            .data, .fin => try s.arrived(gpa, p, spare),
            else => {},
        }
    }

    fn arrived(s: *Socket, gpa: Allocator, p: *const Packet, spare: usize) Allocator.Error!void {
        const seq = p.header.seq;
        s.ack_due = true;
        const distance = seq -% s.ack; // 1: the one that is wanted
        if (distance == 0 or distance >= ring or s.ended) return;
        if (s.fin_at) |f| if (f -% s.ack < distance) return;
        if (p.header.type == .fin) {
            // Nothing may have come from behind the end.
            for (distance + 1..ring) |k| if (s.ahead[(s.ack +% @as(u16, @intCast(k))) % ring] != null) return;
        }
        const slot = &s.ahead[seq % ring];
        if (slot.* != null) return;
        if (s.receiveWindow() < p.payload.len or (distance != 1 and spare < p.payload.len)) return;
        if (p.header.type == .fin) s.fin_at = seq;
        if (distance == 1) {
            try s.in.appendSlice(gpa, p.payload);
            s.ack = seq;
        } else {
            slot.* = try gpa.dupe(u8, p.payload);
            s.ahead_bytes += p.payload.len;
        }
        while (s.ahead[(s.ack +% 1) % ring]) |b| {
            try s.in.appendSlice(gpa, b);
            s.ack +%= 1;
            s.ahead[s.ack % ring] = null;
            s.ahead_bytes -= b.len;
            gpa.free(b);
        }
        if (s.fin_at) |f| if (f == s.ack) {
            s.ended = true;
        };
    }

    // ---- acknowledgements ----

    fn acknowledged(s: *Socket, gpa: Allocator, p: *const Packet, count: u16, now: Micros) Allocator.Error!void {
        var bytes: usize = 0;
        const flight = s.in_flight;
        if (count == 0 and s.oldest != s.next_seq and p.header.type == .state) s.duplicate_acks +|= 1;
        for (0..count) |k| bytes += s.gotThrough(gpa, s.oldest +% @as(u16, @intCast(k)), now);
        if (count != 0) {
            s.oldest +%= count;
            s.duplicate_acks = 0;
        }
        // Bit 0 is the packet after the next one that is missing.
        var highest: u16 = 0;
        const outstanding = s.next_seq -% s.oldest;
        if (p.header.ack +% 1 == s.oldest) for (p.sack, 0..) |byte, i| for (0..8) |bit| {
            if (byte >> @intCast(bit) & 1 == 0) continue;
            const k: u16 = @intCast(i * 8 + bit + 1);
            if (k >= outstanding) break;
            bytes += s.gotThrough(gpa, s.oldest +% k, now);
            highest = k;
        };
        if (bytes != 0) {
            s.timer = now;
            s.timeouts = 0;
            s.grow(bytes, flight);
        }
        // Three that came later mean that it will not come.
        if (highest != 0) {
            var later: u32 = 0;
            var k = highest + 1;
            while (k > 0) {
                k -= 1;
                const seq = s.oldest +% k;
                if (s.out[seq % ring].bytes == null) later += 1 else if (later >= 3) s.lose(seq, now);
            }
        } else if (s.duplicate_acks == 3 and outstanding != 0) s.lose(s.oldest, now);
        // What a selective acknowledgement took out at the front.
        while (s.oldest != s.next_seq and s.out[s.oldest % ring].bytes == null) s.oldest +%= 1;
    }

    fn gotThrough(s: *Socket, gpa: Allocator, seq: u16, now: Micros) usize {
        const p = &s.out[seq % ring];
        const b = p.bytes orelse return 0;
        // Of one sent twice nobody knows which one was meant.
        if (p.times == 1) s.measured(@intCast(now -| p.at));
        if (!p.lost) s.in_flight -= b.len;
        gpa.free(b);
        p.* = .{};
        return b.len;
    }

    fn measured(s: *Socket, sample: i64) void {
        if (s.rtt == 0) {
            s.rtt = @max(sample, 1);
            s.rtt_var = @divTrunc(sample, 2);
        } else {
            const delta = s.rtt - sample;
            s.rtt_var += @divTrunc(@as(i64, @intCast(@abs(delta))) - s.rtt_var, 4);
            s.rtt += @divTrunc(sample - s.rtt, 8);
        }
        s.timeout = @intCast(std.math.clamp(s.rtt + 4 * s.rtt_var, min_timeout, max_timeout));
    }

    fn lose(s: *Socket, seq: u16, now: Micros) void {
        const p = &s.out[seq % ring];
        // Sent again already, and that cannot have been acknowledged yet.
        if (p.lost or (p.times > 1 and now -| p.at < @as(Micros, @intCast(s.rtt + s.rtt_var)))) return;
        p.lost = true;
        s.in_flight -= p.size();
        // Once for all that were on their way together.
        if (@as(i16, @bitCast(seq -% s.recovered)) >= 0) {
            s.recovered = s.next_seq;
            s.window = @max(s.window / 2, min_window);
            s.slow_start = false;
        }
    }

    // ---- the window ----

    fn learnDelay(s: *Socket, sample: u32, now: Micros) void {
        if (now -| s.base_at >= base_interval) {
            s.base_at = now;
            s.base = .{ null, s.base[0], s.base[1] };
        }
        const b = s.base[0] orelse sample;
        s.base[0] = if (before(sample, b)) sample else b;
        s.queueing = .{ sample -% s.lowest(), s.queueing[0], s.queueing[1], s.queueing[2] };
    }

    fn lowest(s: *const Socket) u32 {
        var low = s.base[0].?;
        for (s.base[1..]) |x| if (x) |v| {
            if (before(v, low)) low = v;
        };
        return low;
    }

    fn before(a: u32, b: u32) bool {
        return @as(i32, @bitCast(a -% b)) < 0;
    }

    fn grow(s: *Socket, bytes: usize, flight: usize) void {
        const off: i64 = target_delay - @as(i64, @min(std.mem.min(u32, &s.queueing), 10 * target_delay));
        // A window that is not used says nothing about the path.
        const limited = flight + 2 * max_packet >= s.window;
        if (s.slow_start) {
            if (off <= target_delay / 2) s.slow_start = false else {
                if (limited) s.window = @min(s.window + bytes, max_window);
                return;
            }
        }
        const window: i64 = @intCast(s.window);
        const change = @divTrunc(@divTrunc(gain * @as(i64, @intCast(@min(bytes, s.window))), window) * off, target_delay);
        if (change > 0 and !limited) return;
        s.window = @intCast(std.math.clamp(window + change, min_window, max_window));
    }

    // ---- sending ----

    fn header(s: *const Socket, kind: Type, seq: u16, now: Micros) Header {
        return .{
            .type = kind,
            .id = if (kind == .syn) s.receive_id else s.send_id,
            .timestamp = @truncate(now),
            .delay = s.reply_delay,
            .window = s.receiveWindow(),
            .seq = seq,
            .ack = s.ack,
        };
    }

    /// False when the caller's socket is full.
    fn flush(s: *Socket, gpa: Allocator, sink: Sink, now: Micros) Allocator.Error!bool {
        if (s.state == .closed) return true;
        s.expire(now);
        if (s.state == .closed) return true;
        var seq = s.oldest;
        while (seq != s.next_seq) : (seq +%= 1) {
            const p = &s.out[seq % ring];
            if (p.bytes == null or !p.lost) continue;
            if (s.in_flight != 0 and s.in_flight + p.size() > s.window) break;
            if (!s.transmit(seq, sink, now)) return false;
        }
        if (s.state != .connecting) while (s.next_seq -% s.oldest < ring - 1) {
            const n = @min(s.waiting(), max_payload);
            const fin = n == 0 and s.closing and !s.fin_sent;
            if (n == 0 and !fin) break;
            const size = header_length + n;
            // One packet may always be on its way, to find out when there is room again.
            const limit = @min(s.window, s.their_window);
            if (s.in_flight != 0 and s.in_flight + size > limit) break;
            const b = try gpa.alloc(u8, size);
            @memcpy(b[header_length..], s.pending.items[s.pending_start..][0..n]);
            s.pending_start += n;
            if (s.pending_start == s.pending.items.len) {
                s.pending.clearRetainingCapacity();
                s.pending_start = 0;
            } else if (s.pending_start >= max_pending / 2) {
                const rest = s.pending.items[s.pending_start..];
                std.mem.copyForwards(u8, s.pending.items, rest);
                s.pending.shrinkRetainingCapacity(rest.len);
                s.pending_start = 0;
            }
            if (fin) s.fin_sent = true;
            if (s.oldest == s.next_seq) s.timer = now;
            s.out[s.next_seq % ring] = .{ .bytes = b, .fin = fin, .lost = true };
            s.next_seq +%= 1;
            if (!s.transmit(s.next_seq -% 1, sink, now)) return false;
        };
        if (!s.ack_due) return true;
        var b: [header_length + 2 + max_sack]u8 = undefined;
        const n = s.writeState(&b, now);
        if (!sink.send(s.to, b[0..n])) return false;
        s.ack_due = false;
        return true;
    }

    fn writeState(s: *const Socket, b: *[header_length + 2 + max_sack]u8, now: Micros) usize {
        var mask: [max_sack]u8 = @splat(0);
        var length: usize = 0;
        if (s.ahead_bytes != 0 or s.fin_at != null) for (0..max_sack * 8) |k| {
            if (s.ahead[(s.ack +% 2 +% @as(u16, @intCast(k))) % ring] == null) continue;
            mask[k / 8] |= @as(u8, 1) << @intCast(k % 8);
            length = k / 32 * 4 + 4;
        };
        s.header(.state, s.next_seq, now).write(b[0..header_length], @intFromBool(length != 0));
        if (length == 0) return header_length;
        b[header_length] = 0;
        b[header_length + 1] = @intCast(length);
        @memcpy(b[header_length + 2 ..][0..length], mask[0..length]);
        return header_length + 2 + length;
    }

    fn transmit(s: *Socket, seq: u16, sink: Sink, now: Micros) bool {
        const p = &s.out[seq % ring];
        const kind: Type = if (s.state == .connecting) .syn else if (p.fin) .fin else .data;
        s.header(kind, seq, now).write(p.bytes.?[0..header_length], 0);
        if (!sink.send(s.to, p.bytes.?)) return false;
        p.lost = false;
        p.times +|= 1;
        p.at = now;
        s.in_flight += p.size();
        // It carries the acknowledgement, but not what came out of order.
        if (s.ahead_bytes == 0) s.ack_due = false;
        return true;
    }

    fn deadline(s: *const Socket) ?Micros {
        if (s.state == .closed) return null;
        var at: ?Micros = if (s.oldest != s.next_seq) s.timer + s.timeout else if (s.state == .accepted) s.timer + 10 * first_timeout else null;
        if (s.closing) at = @min(at orelse std.math.maxInt(Micros), s.closing_at + linger);
        return at;
    }

    fn expire(s: *Socket, now: Micros) void {
        if (now < (s.deadline() orelse return)) return;
        if (s.closing and now >= s.closing_at + linger or s.state == .accepted) {
            s.state = .closed;
            return;
        }
        // Alive, and only without room for more.
        const waits = s.heard and s.their_window < max_packet and s.state == .connected;
        s.heard = false;
        if (!waits) s.timeouts += 1;
        if (s.timeouts > @as(u8, if (s.state == .connecting) max_syn_timeouts else max_timeouts)) {
            s.state = .closed;
            return;
        }
        s.timer = now;
        if (!waits) s.timeout = @min(s.timeout * 2, max_timeout);
        s.window = min_window;
        s.slow_start = true;
        s.recovered = s.next_seq;
        s.duplicate_acks = 0;
        var seq = s.oldest;
        while (seq != s.next_seq) : (seq +%= 1) {
            const p = &s.out[seq % ring];
            if (p.bytes != null) p.lost = true;
        }
        s.in_flight = 0;
    }
};

/// Where packets go.
pub const Sink = struct {
    ctx: *anyopaque,
    /// False when there is no room now.
    sendFn: *const fn (*anyopaque, to: Address, packet: []const u8) bool,

    fn send(s: Sink, to: Address, packet: []const u8) bool {
        return s.sendFn(s.ctx, to, packet);
    }
};

/// All uTP connections of one UDP port.
pub const Mux = struct {
    gpa: Allocator,
    random: std.Random,
    sockets: std.ArrayList(*Socket) = .empty,
    /// Connections from others that the caller has not taken yet.
    fresh: std.ArrayList(*Socket) = .empty,
    max_sockets: usize,
    /// Whether others may connect.
    listening: bool = true,

    pub fn deinit(m: *Mux) void {
        for (m.sockets.items) |s| {
            s.deinit(m.gpa);
            m.gpa.destroy(s);
        }
        m.sockets.deinit(m.gpa);
        m.fresh.deinit(m.gpa);
        m.* = undefined;
    }

    fn find(m: *const Mux, from: Address, id: u16) ?*Socket {
        for (m.sockets.items) |s| if (s.receive_id == id and address.eql(s.to, from)) return s;
        return null;
    }

    fn add(m: *Mux, s: Socket) Allocator.Error!*Socket {
        const p = try m.gpa.create(Socket);
        errdefer m.gpa.destroy(p);
        p.* = s;
        try m.sockets.append(m.gpa, p);
        return p;
    }

    pub fn connect(m: *Mux, to: Address, now: Micros) (Allocator.Error || error{TooManyConnections})!*Socket {
        if (m.sockets.items.len >= m.max_sockets) return error.TooManyConnections;
        const id = for (0..100) |_| {
            const id = m.random.int(u16);
            if (m.find(to, id) == null) break id;
        } else return error.TooManyConnections;
        const syn = try m.gpa.alloc(u8, header_length);
        errdefer m.gpa.free(syn);
        const s = try m.add(.{ .to = to, .state = .connecting, .receive_id = id, .send_id = id +% 1, .oldest = 1, .next_seq = 2, .recovered = 1, .timer = now, .base_at = now });
        s.out[1] = .{ .bytes = syn, .lost = true };
        return s;
    }

    /// A datagram. What it means shows in the sockets. False if it is not for any of them.
    pub fn receive(m: *Mux, from: Address, bytes: []const u8, now: Micros) Allocator.Error!bool {
        const p = Packet.parse(bytes) orelse return false;
        const id = p.header.id;
        if (p.header.type == .syn) {
            // Whoever connects receives with the number shown, and sends with the next.
            if (m.find(from, id +% 1)) |s| {
                try s.accept(m.gpa, &p, 0, now);
                return true;
            }
            if (!m.listening or m.sockets.items.len >= m.max_sockets) return false;
            // The sender's address may be a lie: little is kept, and little is sent there.
            const places = @max(m.max_sockets / 4, 1);
            var half: usize = 0;
            var own: usize = 0;
            var oldest: usize = 0;
            for (m.sockets.items, 0..) |s, i| if (s.state == .accepted) {
                if (half == 0 or s.begun_at < m.sockets.items[oldest].begun_at) oldest = i;
                half += 1;
                own += @intFromBool(address.sameParty(s.to, from));
            };
            if (own >= @max(places / 8, 1)) return false;
            // Who means it answers in one round trip, so that the oldest is the least likely to.
            if (half >= places) m.remove(oldest);
            const seq = m.random.int(u16);
            const s = try m.add(.{ .to = from, .state = .accepted, .receive_id = id +% 1, .send_id = id, .oldest = seq, .next_seq = seq, .recovered = seq, .ack = p.header.seq, .timer = now, .base_at = now, .begun_at = now, .ack_due = true, .inbound = true });
            s.reply_delay = @as(u32, @truncate(now)) -% p.header.timestamp;
            return true;
        }
        const s = m.find(from, id) orelse blk: {
            // A reset may show the number that the other side sends with.
            if (p.header.type == .reset) for (m.sockets.items) |s| {
                if (s.send_id == id and address.eql(s.to, from)) break :blk s;
            };
            return false;
        };
        const was = s.state;
        var held: usize = 0;
        for (m.sockets.items) |x| held += x.held();
        // First, so that nothing is lost when there is no memory.
        try m.fresh.ensureUnusedCapacity(m.gpa, 1);
        try s.accept(m.gpa, &p, max_held_in_all -| held, now);
        if (s.released) s.in.clearRetainingCapacity();
        // Only now is it known that the other side is where it says.
        if (was == .accepted and s.state == .connected) {
            const slot = m.fresh.addOneBounded() catch return error.OutOfMemory;
            slot.* = s;
        }
        return true;
    }

    /// Send what is due. False when the caller's socket is full.
    pub fn flush(m: *Mux, sink: Sink, now: Micros) Allocator.Error!bool {
        if (m.sockets.items.len == 0) return true;
        // Not always the same one first.
        const first = m.random.uintLessThan(usize, m.sockets.items.len);
        for (0..m.sockets.items.len) |k| {
            if (!try m.sockets.items[(first + k) % m.sockets.items.len].flush(m.gpa, sink, now)) return false;
        }
        return true;
    }

    /// When `flush` has to be called again if nothing else happens.
    pub fn deadline(m: *const Mux) ?Micros {
        var at: ?Micros = null;
        for (m.sockets.items) |s| if (s.deadline()) |d| {
            at = @min(at orelse d, d);
        };
        return at;
    }

    /// A connection from someone else. It stays until it is released.
    pub fn accepted(m: *Mux) ?*Socket {
        const s = m.fresh.pop() orelse return null;
        s.inbound = false;
        return s;
    }

    /// The caller has no more use for it. What it handed over still goes out, for a while.
    pub fn release(m: *Mux, s: *Socket, now: Micros) void {
        _ = m;
        s.close(now);
        s.released = true;
        s.in.clearRetainingCapacity();
    }

    fn remove(m: *Mux, i: usize) void {
        const s = m.sockets.swapRemove(i);
        if (std.mem.indexOfScalar(*Socket, m.fresh.items, s)) |k| _ = m.fresh.swapRemove(k);
        s.deinit(m.gpa);
        m.gpa.destroy(s);
    }

    /// Forget those that are over. Call it after `flush`.
    pub fn sweep(m: *Mux) void {
        var i: usize = 0;
        while (i < m.sockets.items.len) {
            const s = m.sockets.items[i];
            const over = s.state == .closed or (s.fin_sent and s.idle());
            const known = !s.released and !s.inbound;
            if (over and !known) m.remove(i) else i += 1;
        }
    }
};
