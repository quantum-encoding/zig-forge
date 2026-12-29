//! Network cards: CDC-ECM (CDC 1.2, ECM 1.2), one Ethernet frame a transfer, and RNDIS, frames with a
//! header each and questions over the control pipe. The enumerator has chosen the setting with the
//! endpoints already. Nothing here waits: a frame that finds no room is refused,
//! and one that is lost is lost, as on any wire.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const enumeration = @import("enumeration.zig");
const hcd = @import("hcd.zig");
const frames = @import("net_frames.zig");
const platform = @import("platform.zig");
const request = @import("request.zig");
const Host = @import("host.zig").Host;

const ms = platform.ns_per_ms;
const control_timeout_ms = 1000;
/// A frame that is not taken for so long is given up.
const send_timeout_ms = 5000;
/// Errors in a row on one pipe before the device is reset.
const max_errors = 6;
const max_attempts = 3;

/// RNDIS: what a device may send at once. Less than a buffer, so none is ever filled.
const rndis_transfer = 2040;
/// An answer that is not there yet is asked for again after this, and not longer than that.
const answer_pause_ms = 20;
const answer_timeout_ms = 3000;

const rx_count = 4;
pub const tx_count = 8;
/// A multiple of every bulk packet size, and more than a frame: whoever fills it has sent too much.
const buffer = 2048;
const tx_at = rx_count * buffer;
const control_at = tx_at + tx_count * buffer;
const control_len = 1024;
const notify_at = control_at + control_len;
const notify_len = 1024;
const dma_len = notify_at + notify_len;

pub const Info = struct { card: u8, device: u8, address: frames.Address };
pub const Link = struct {
    card: u8,
    up: bool,
    /// Bits per second, as the card says; 0 when it has not.
    down: u32,
    upwards: u32,
};
pub const SendError = error{
    NoCard,
    /// Shorter than its header or longer than Ethernet's.
    BadLength,
    /// `network_ready` tells when there is room again.
    Busy,
};

const Pipe = struct {
    endpoint: u8 = 0,
    errors: u8 = 0,
    /// Nothing is submitted until `retry_at`.
    broken: bool = false,
    /// The device's side has to be cleared before, and then both count their packets from the start.
    halted: bool = false,
    retry_at: u64 = 0,
};

pub const Net = struct {
    state: State = .free,
    index: u8 = 0,
    device: u8 = 0,
    control_interface: u8 = 0,
    address_string: u8 = 0,
    language: u16 = 0,
    address: frames.Address = @splat(0),
    max_packet_out: u16 = 0,
    attempts: u8 = 0,
    rndis: bool = false,
    talk: Talk = .idle,
    /// The number of the last question.
    question: u32 = 0,
    /// When the next look for an answer is, while one waits; and when there will be none.
    look_at: ?u64 = null,
    give_up_at: u64 = 0,
    /// The most the device takes at once.
    device_takes: u32 = 0,
    /// It has said that there is something to fetch.
    has_news: bool = false,
    announced: bool = false,
    in: Pipe = .{},
    out: Pipe = .{},
    /// Which of the two is being mended.
    mending: ?enum { in, out } = null,
    mend: enum { clearing, restart, restarting } = .clearing,
    /// In the middle of something longer than a frame: until its end nothing is one.
    skipping: bool = false,
    /// Somebody was told `Busy`.
    wanted: bool = false,
    listens: bool = false,
    notify_errors: u8 = 0,
    /// Up until the card says otherwise: some never say anything.
    link: Link = .{ .card = 0, .up = true, .down = 0, .upwards = 0 },

    /// For who looks after a card that seems to do nothing.
    received: u64 = 0,
    sent: u64 = 0,
    /// Came, and were no frames.
    refused: u32 = 0,
    failed: u32 = 0,

    control: hcd.Transfer = .{},
    notify: hcd.Transfer = .{},
    rx: [rx_count]hcd.Transfer = @splat(.{}),
    tx: [tx_count]hcd.Transfer = @splat(.{}),
    /// The empty packet after a frame that fills its last one.
    tx_end: [tx_count]hcd.Transfer = @splat(.{}),
    dma: ?platform.Dma = null,

    /// What the control pipe is used for, in RNDIS.
    const Talk = enum { idle, asking, fetching, answering };
    pub const State = enum { free, initialize, address, filter, running, unused, stopped };

    pub fn start(self: *Net, host: *Host, index: u8, device: u8, b: enumeration.Bind) error{OutOfDma}!void {
        const dma = try host.platform.dmaAlloc(dma_len, 4096);
        self.* = .{
            .state = if (b.rndis) .initialize else .address,
            .rndis = b.rndis,
            .index = index,
            .device = device,
            .control_interface = b.interface.number,
            .address_string = b.address_string,
            .language = host.enumerator.language,
            .max_packet_out = b.out.?.maxPacket(),
            .in = .{ .endpoint = b.in.address },
            .out = .{ .endpoint = b.out.?.address },
            .listens = b.notify != null,
            .link = .{ .card = index, .up = true, .down = 0, .upwards = 0 },
            .dma = dma,
        };
        for (&self.rx, 0..) |*t, i| t.* = .{
            .device = device,
            .endpoint = b.in.address,
            .buffer = dma.phys + i * buffer,
            .length = buffer,
            .owner = .{ .net_in = .{ .card = index, .n = @intCast(i) } },
        };
        for (&self.tx, &self.tx_end, 0..) |*t, *e, i| {
            t.* = .{
                .device = device,
                .endpoint = b.out.?.address,
                .buffer = dma.phys + tx_at + i * buffer,
                .timeout_ms = send_timeout_ms,
                .owner = .{ .net_out = .{ .card = index, .n = @intCast(i) } },
            };
            e.* = t.*;
            e.owner = .{ .net_out_end = .{ .card = index, .n = @intCast(i) } };
        }
        if (b.notify) |e| self.notify = .{
            .device = device,
            .endpoint = e.address,
            .buffer = dma.phys + notify_at,
            // The longest news is 16 bytes; whole packets, or a full one would count as babble.
            .length = std.mem.alignForwardAnyAlign(u32, 16, e.maxPacket()),
            .owner = .{ .net_notify = index },
        };
        if (b.rndis) self.ask(host) else self.askAddress(host);
    }

    fn askAddress(self: *Net, host: *Host) void {
        self.send(host, request.getDescriptor(descriptor.Type.string, self.address_string, self.language, 255));
    }

    fn send(self: *Net, host: *Host, setup: hcd.Setup) void {
        self.control = .{
            .device = self.device,
            .setup = setup,
            .buffer = self.dma.?.phys + control_at,
            .length = setup.length,
            .timeout_ms = control_timeout_ms,
            .owner = .{ .net_control = self.index },
        };
        host.submit(&self.control) catch host.deviceFailed(self.device);
    }

    pub fn onControl(self: *Net, host: *Host) void {
        const ok = self.control.status == .ok;
        if (self.control.status == .gone) return;
        if (self.talk != .idle) return self.onTalk(host, ok);
        switch (self.state) {
            .initialize => {},
            .address => {
                if (!ok) {
                    self.attempts += 1;
                    if (self.attempts < max_attempts) return self.askAddress(host);
                    self.state = .unused;
                    return;
                }
                // Without an address of its own it is no card anybody could talk to.
                self.state = .unused;
                var text: [64]u8 = undefined;
                const bytes = self.dma.?.bytes[control_at..][0..@min(self.control.actual, control_len)];
                const said = descriptor.stringToUtf8(bytes, &text) catch return;
                const address = frames.addressFromText(said) orelse return;
                self.state = .filter;
                self.address = address;
                self.send(host, request.setPacketFilter(self.control_interface, frames.ecm.Filter.directed | frames.ecm.Filter.broadcast | frames.ecm.Filter.all_multicast));
            },
            // Not every card knows the request; those pass everything on.
            .filter => self.run(host),
            .running => {
                const pipe = if ((self.mending orelse return) == .in) &self.in else &self.out;
                if (!ok) {
                    self.mending = null;
                    pipe.broken = false;
                    return self.pipeFailed(host, pipe, true);
                }
                self.restartPipe(host);
            },
            .free, .unused, .stopped => {},
        }
    }

    /// The question of this state, with a number of its own.
    fn ask(self: *Net, host: *Host) void {
        self.question +%= 1;
        self.give_up_at = host.now + answer_timeout_ms * ms;
        const b = self.dma.?.bytes[control_at..][0..frames.rndis.max_question];
        const bytes = switch (self.state) {
            .initialize => frames.rndis.initialize(b, self.question, rndis_transfer),
            .address => frames.rndis.query(b, self.question, frames.rndis.Oid.permanent_address),
            .filter => frames.rndis.set(b, self.question, frames.rndis.Oid.packet_filter, frames.rndis.Filter.directed | frames.rndis.Filter.broadcast | frames.rndis.Filter.all_multicast),
            else => return,
        };
        self.talk = .asking;
        self.send(host, request.sendEncapsulated(self.control_interface, @intCast(bytes.len)));
    }

    fn fetch(self: *Net, host: *Host) void {
        self.look_at = null;
        self.has_news = false;
        self.talk = .fetching;
        self.send(host, request.getEncapsulated(self.control_interface, control_len));
    }

    fn onTalk(self: *Net, host: *Host, ok: bool) void {
        const was = self.talk;
        self.talk = .idle;
        const running = self.state == .running;
        switch (was) {
            .idle => {},
            .asking => if (ok) self.fetch(host) else self.askAgain(host),
            .answering => if (!running) self.lookLater(host),
            .fetching => {
                const bytes = self.dma.?.bytes[control_at..][0..@min(self.control.actual, control_len)];
                // A device without an answer sends a byte, or refuses.
                const said = (if (ok) frames.rndis.answer(bytes) else null) orelse return if (!running) self.lookLater(host);
                switch (said) {
                    .asks_alive => |a| {
                        const m = frames.rndis.keepaliveAnswer(self.dma.?.bytes[control_at..][0..frames.rndis.max_question], a.id);
                        self.talk = .answering;
                        return self.send(host, request.sendEncapsulated(self.control_interface, @intCast(m.len)));
                    },
                    .link => |up| self.setLink(host, up),
                    else => if (!running and self.answered(host, said)) return,
                }
                if (!running) self.lookLater(host);
            },
        }
    }

    /// Whether it was the answer to the question.
    fn answered(self: *Net, host: *Host, said: frames.rndis.Answer) bool {
        switch (said) {
            .refused => |r| {
                if (r.id != self.question) return false;
                self.state = .unused;
                return true;
            },
            .initialized => |i| {
                if (self.state != .initialize or i.id != self.question) return false;
                self.device_takes = i.max_transfer;
                self.state = .address;
            },
            .value => |v| {
                if (self.state != .address or v.id != self.question) return false;
                self.address = frames.cardAddress(v.value) orelse {
                    self.state = .unused;
                    return true;
                };
                self.state = .filter;
            },
            .set => |s| {
                if (self.state != .filter or s.id != self.question) return false;
                self.run(host);
                return true;
            },
            else => return false,
        }
        self.attempts = 0;
        self.ask(host);
        return true;
    }

    fn lookLater(self: *Net, host: *Host) void {
        if (host.now >= self.give_up_at) return self.askAgain(host);
        self.look_at = host.now + answer_pause_ms * ms;
    }

    fn askAgain(self: *Net, host: *Host) void {
        self.attempts += 1;
        if (self.attempts < max_attempts) return self.ask(host);
        self.state = .unused;
    }

    fn setLink(self: *Net, host: *Host, up: bool) void {
        if (self.link.up == up) return;
        self.link.up = up;
        if (self.announced) host.emit(.{ .network_link = self.link });
    }

    fn run(self: *Net, host: *Host) void {
        self.state = .running;
        self.announced = true;
        host.emit(.{ .network_added = .{ .card = self.index, .device = self.device, .address = self.address } });
        if (self.rndis and !self.link.up) host.emit(.{ .network_link = self.link });
        if (self.listens) host.submit(&self.notify) catch return host.deviceFailed(self.device);
        self.fill(host);
    }

    fn fill(self: *Net, host: *Host) void {
        for (&self.rx) |*t| {
            if (!t.busy) host.submit(t) catch return host.deviceFailed(self.device);
        }
    }

    fn restartPipe(self: *Net, host: *Host) void {
        self.mend = .restarting;
        const endpoint = if (self.mending.? == .in) self.in.endpoint else self.out.endpoint;
        host.hc.restartEndpoints(self.device, &.{endpoint}) catch |e| switch (e) {
            // Another interface of the device has the controller's ear; `tick` tries again.
            error.Busy => self.mend = .restart,
            else => host.deviceFailed(self.device),
        };
    }

    pub fn onRestarted(self: *Net, host: *Host, ok: bool) void {
        if (self.state != .running or self.mend != .restarting) return;
        const which = self.mending orelse return;
        if (!ok) return host.deviceFailed(self.device);
        self.mending = null;
        self.goOn(host, if (which == .in) &self.in else &self.out);
    }

    fn goOn(self: *Net, host: *Host, pipe: *Pipe) void {
        pipe.broken = false;
        pipe.halted = false;
        if (pipe == &self.in) self.fill(host) else self.tellRoom(host);
    }

    fn pipeFailed(self: *Net, host: *Host, pipe: *Pipe, halted: bool) void {
        if (halted) pipe.halted = true;
        // Those queued behind the first may fail as well.
        if (pipe.broken) return;
        pipe.errors += 1;
        if (pipe.errors >= max_errors) return host.deviceFailed(self.device);
        pipe.broken = true;
        pipe.retry_at = host.now + (@as(u64, 10) << @intCast(pipe.errors)) * ms;
    }

    pub fn onIn(self: *Net, host: *Host, n: u8) void {
        const t = &self.rx[n];
        if (self.state != .running or t.status == .gone) return;
        if (t.status != .ok) {
            self.failed +%= 1;
            self.skipping = false;
            // The buffers behind this one wait for ever, so only a halt, which ends them, is cleared.
            return self.pipeFailed(host, &self.in, t.status == .stalled);
        }
        self.in.errors = 0;
        const bytes = self.dma.?.bytes[@as(usize, n) * buffer ..][0..@min(t.actual, buffer)];
        const full = bytes.len == buffer;
        if (full or self.skipping) {
            if (!self.skipping) self.refused +%= 1;
            self.skipping = full;
        } else if (self.rndis) {
            var it: frames.rndis.Frames = .{ .rest = bytes };
            while (it.next()) |frame| {
                self.received +%= 1;
                host.emit(.{ .network_frame = .{ .card = self.index, .bytes = frame } });
            }
            self.refused +%= it.refused;
        } else if (frames.ecm.frame(bytes)) |frame| {
            self.received +%= 1;
            host.emit(.{ .network_frame = .{ .card = self.index, .bytes = frame } });
        } else if (bytes.len != 0) self.refused +%= 1;
        if (!self.in.broken) host.submit(t) catch host.deviceFailed(self.device);
    }

    /// Copies `frame`; it is on its way, and nobody hears whether it arrived.
    pub fn sendFrame(self: *Net, host: *Host, frame: []const u8) SendError!void {
        if (self.state != .running) return error.NoCard;
        if (frame.len < frames.min_frame or frame.len > frames.max_frame) return error.BadLength;
        if (self.rndis and frames.rndis.packetLen(frame.len, self.max_packet_out) > self.device_takes) return error.BadLength;
        const i = for (0..tx_count) |i| {
            if (!self.out.broken and !self.tx[i].busy and !self.tx_end[i].busy) break i;
        } else {
            self.wanted = true;
            return error.Busy;
        };
        const to = self.dma.?.bytes[tx_at + i * buffer ..][0..buffer];
        if (self.rndis) {
            self.tx[i].length = @intCast(frames.rndis.packet(to, frame, self.max_packet_out));
        } else {
            @memcpy(to[0..frame.len], frame);
            self.tx[i].length = @intCast(frame.len);
        }
        host.submit(&self.tx[i]) catch return error.NoCard;
        if (!self.rndis and frames.needsEmptyPacket(frame.len, self.max_packet_out)) host.submit(&self.tx_end[i]) catch {
            // The next frame would be taken for the rest of this one.
            self.out.broken = true;
            self.out.halted = true;
            self.out.retry_at = host.now;
        };
    }

    pub fn onOut(self: *Net, host: *Host, n: u8, end: bool) void {
        const t = if (end) &self.tx_end[n] else &self.tx[n];
        if (self.state != .running or t.status == .gone) return;
        if (t.status != .ok) {
            self.failed +%= 1;
            // Part of a frame may have gone.
            return self.pipeFailed(host, &self.out, true);
        }
        self.out.errors = 0;
        if (!end) self.sent +%= 1;
        self.tellRoom(host);
    }

    fn tellRoom(self: *Net, host: *Host) void {
        if (!self.wanted or self.out.broken) return;
        for (&self.tx, &self.tx_end) |*t, *e| {
            if (t.busy or e.busy) continue;
            self.wanted = false;
            return host.emit(.{ .network_ready = .{ .card = self.index } });
        }
    }

    pub fn onNotify(self: *Net, host: *Host) void {
        const t = &self.notify;
        if (self.state != .running or t.status == .gone) return;
        if (t.status == .ok) {
            self.notify_errors = 0;
            // In RNDIS it says one thing only, whatever the bytes are.
            if (self.rndis) self.has_news = true else self.hear(host, self.dma.?.bytes[notify_at..][0..@min(t.actual, notify_len)]);
        } else {
            // A card that cannot tell of its link can still carry frames.
            self.notify_errors += 1;
            if (self.notify_errors >= max_errors) return;
        }
        host.submit(t) catch host.deviceFailed(self.device);
    }

    /// Where a packet holds 8 bytes, two short ones may come in one transfer.
    fn hear(self: *Net, host: *Host, all: []const u8) void {
        var link = self.link;
        var rest = all;
        while (rest.len >= 8) {
            if (frames.ecm.news(rest, self.control_interface)) |news| switch (news) {
                .link => |up| link.up = up,
                .speed => |s| {
                    link.down = s.down;
                    link.upwards = s.up;
                },
            };
            const len = 8 + @as(usize, std.mem.readInt(u16, rest[6..8], .little));
            rest = rest[@min(len, rest.len)..];
        }
        if (std.meta.eql(link, self.link)) return;
        self.link = link;
        host.emit(.{ .network_link = link });
    }

    pub fn tick(self: *Net, host: *Host) void {
        if (self.control.busy) return;
        if (self.look_at) |at| {
            if (host.now >= at) self.fetch(host);
            return;
        }
        if (self.state != .running) return;
        if (self.has_news and self.mending == null) return self.fetch(host);
        if (self.mending != null) {
            if (self.mend == .restart) self.restartPipe(host);
            return;
        }
        for ([_]*Pipe{ &self.in, &self.out }) |pipe| {
            if (!pipe.broken or host.now < pipe.retry_at) continue;
            if (!pipe.halted) {
                self.goOn(host, pipe);
                continue;
            }
            if (self.queued(pipe)) continue;
            self.mending = if (pipe == &self.in) .in else .out;
            self.mend = .clearing;
            return self.send(host, request.clearEndpointHalt(pipe.endpoint));
        }
    }

    /// Both sides can count from the start only while nothing is on the way.
    fn queued(self: *const Net, pipe: *const Pipe) bool {
        if (pipe == &self.in) {
            for (&self.rx) |*t| if (t.busy) return true;
        } else for (&self.tx, &self.tx_end) |*t, *e| if (t.busy or e.busy) return true;
        return false;
    }

    pub fn timed(self: *const Net) bool {
        return self.look_at != null or (self.state == .running and (self.in.broken or self.out.broken));
    }

    pub fn stop(self: *Net, host: *Host) void {
        self.state = .stopped;
        self.talk = .idle;
        self.look_at = null;
        if (self.announced) host.emit(.{ .network_removed = .{ .card = self.index } });
        self.announced = false;
    }

    pub fn release(self: *Net, host: *Host) void {
        if (self.dma) |d| host.platform.dmaFree(d);
        self.* = .{};
    }
};
