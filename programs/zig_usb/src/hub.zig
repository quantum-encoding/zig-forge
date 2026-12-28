//! The hub driver (USB 2.0 §11, USB 3.2 §10): powers the ports, listens to the status-change
//! endpoint, and walks each port's `Port` machine with one control request at a time.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const hcd = @import("hcd.zig");
const request = @import("request.zig");
const platform = @import("platform.zig");
const Host = @import("host.zig").Host;
const Port = @import("port.zig").Port;

const ms = platform.ns_per_ms;
const F = request.PortFeature;

/// xHCI route strings hold four bits a tier, so ports past 15 cannot be addressed.
pub const max_ports = 15;
/// While a port resets, its status is read this often even if the hub says nothing.
const reset_poll_ns = 20 * ms;
const control_timeout_ms = 2000;
/// Failed control requests in a row before the hub itself is reset.
const max_errors = 5;
/// Status-change endpoint failures before the driver falls back to asking for a reset.
const max_status_errors = 5;

/// GET_STATUS(port) (USB 2.0 tables 11-21 and 11-22; USB 3.2 tables 10-13 and 10-14).
pub fn decodePortStatus(b: *const [4]u8, superspeed: bool) hcd.PortStatus {
    const status = std.mem.readInt(u16, b[0..2], .little);
    const change = std.mem.readInt(u16, b[2..4], .little);
    var s: hcd.PortStatus = .{
        .connected = status & 1 != 0,
        .enabled = status & 2 != 0,
        .over_current = status & 8 != 0,
        .resetting = status & 0x10 != 0,
        .superspeed_port = superspeed,
        .changed = .{
            .connect = change & 1 != 0,
            .enable = change & 2 != 0,
            .over_current = change & 8 != 0,
            .reset = change & 0x10 != 0,
            .other = change & (if (superspeed) @as(u16, 0xe0) else 0x04) != 0,
        },
    };
    if (superspeed) {
        s.powered = status & 0x200 != 0;
        const link = status >> 5 & 15;
        s.stuck = s.powered and !s.resetting and (link == 6 or link == 10);
        s.connected = s.connected or s.stuck;
        s.changed.reset = change & 0x30 != 0;
        s.speed = .super;
    } else {
        s.powered = status & 0x100 != 0;
        s.speed = if (status & 0x200 != 0) .low else if (status & 0x400 != 0) .high else .full;
    }
    return s;
}

pub const Hub = struct {
    state: State = .free,
    device: u8 = 0,
    interface: u8 = 0,
    superspeed: bool = false,
    port_count: u8 = 0,
    ports: [max_ports + 1]Port = @splat(.{}), // 1-based; [0] unused
    /// Ports whose status must be read. Bit n is port n.
    dirty: u16 = 0,
    port: u8 = 0,
    /// Change features still to clear on `port`, then `after`.
    clears: [8]u16 = undefined,
    clears_len: u8 = 0,
    power_after: bool = false,
    reset_after: bool = false,
    /// It has to be a warm one.
    warm: bool = false,
    settle_until: u64 = 0,
    next_reset_poll: u64 = 0,
    errors: u8 = 0,
    status_errors: u8 = 0,
    status_halted: bool = false,
    power_good_ms: u16 = 0,

    control: hcd.Transfer = .{},
    status: hcd.Transfer = .{},
    /// 0..64 for control data, 64..128 for the status-change bitmap.
    dma: ?platform.Dma = null,

    pub const State = enum { free, descriptor, depth, controller, power, settle, idle, read_status, clear, reset, clear_halt, stopped };

    const status_offset = 64;

    pub fn start(self: *Hub, host: *Host, index: u8, device: u8, interface: u8, endpoint: descriptor.Endpoint) error{OutOfDma}!void {
        const dma = try host.platform.dmaAlloc(128, 64);
        self.* = .{
            .state = .descriptor,
            .device = device,
            .interface = interface,
            .superspeed = host.devices[device].speed.isSuper(),
            .dma = dma,
        };
        self.control = .{ .device = device, .owner = .{ .hub_control = index } };
        self.status = .{
            .device = device,
            .endpoint = endpoint.address,
            .owner = .{ .hub_status = index },
            .buffer = dma.phys + status_offset,
            .length = @min(endpoint.maxPacket(), 64),
        };
        const kind = if (self.superspeed) descriptor.Type.hub_superspeed else descriptor.Type.hub;
        self.send(host, request.getHubDescriptor(kind, 64));
    }

    /// The device is closing: nothing more is sent. Memory goes back in `release`.
    pub fn stop(self: *Hub) void {
        self.state = .stopped;
    }

    /// Every transfer has come back.
    pub fn release(self: *Hub, host: *Host) void {
        if (self.dma) |d| host.platform.dmaFree(d);
        self.* = .{};
    }

    fn send(self: *Hub, host: *Host, setup: hcd.Setup) void {
        self.control.setup = setup;
        self.control.length = setup.length;
        self.control.buffer = self.dma.?.phys;
        self.control.timeout_ms = control_timeout_ms;
        host.submit(&self.control) catch self.fail(host);
    }

    fn listen(self: *Hub, host: *Host) void {
        host.submit(&self.status) catch self.fail(host);
    }

    fn fail(self: *Hub, host: *Host) void {
        self.state = .stopped;
        host.deviceFailed(self.device);
    }

    pub fn onControl(self: *Hub, host: *Host) void {
        const ok = self.control.status == .ok;
        const data = self.dma.?.bytes[0..@min(self.control.actual, 64)];
        switch (self.state) {
            .free, .stopped => {},
            .descriptor => {
                if (!ok) return self.fail(host);
                const d = descriptor.Hub.parse(data, self.superspeed) catch return self.fail(host);
                self.port_count = @min(d.ports, max_ports);
                self.power_good_ms = d.power_good_ms;
                host.hc.setHubInfo(self.device, .{ .ports = d.ports, .think_time = d.thinkTime() }) catch return self.fail(host);
                self.state = .controller;
            },
            .controller => {},
            .depth => {
                if (!ok) return self.fail(host);
                self.powerNext(host);
            },
            .power => {
                // A hub without power switching may refuse; the port is powered anyway.
                if (self.control.status != .ok and self.control.status != .stalled) return self.fail(host);
                self.powerNext(host);
            },
            .read_status => {
                if (!ok or data.len < 4) return self.controlError(host);
                self.errors = 0;
                self.portStatus(host, decodePortStatus(data[0..4], self.superspeed));
            },
            .clear => {
                if (!ok and self.control.status != .stalled) return self.controlError(host);
                self.nextClear(host);
            },
            .reset => {
                if (!ok) return self.controlError(host);
                self.next_reset_poll = host.now + reset_poll_ns;
                self.state = .idle;
            },
            .clear_halt => {
                if (!ok) return self.controlError(host);
                self.status_halted = false;
                self.state = .idle;
                self.listen(host);
            },
            .settle, .idle => {},
        }
    }

    fn controlError(self: *Hub, host: *Host) void {
        self.errors += 1;
        if (self.errors >= max_errors) return self.fail(host);
        if (self.state != .clear_halt) self.dirty |= bit(self.port);
        self.state = .idle;
    }

    /// The controller has been told this device is a hub.
    pub fn onHubInfo(self: *Hub, host: *Host, ok: bool) void {
        if (self.state != .controller) return;
        if (!ok) return self.fail(host);
        self.port = 0;
        if (self.superspeed) {
            self.state = .depth;
            self.send(host, request.setHubDepth(host.devices[self.device].tier - 1));
        } else self.powerNext(host);
    }

    fn powerNext(self: *Hub, host: *Host) void {
        self.state = .power;
        if (self.port < self.port_count) {
            self.port += 1;
            self.send(host, request.setPortFeature(self.port, F.power));
        } else {
            self.state = .settle;
            self.settle_until = host.now + @max(self.power_good_ms, 100) * ms;
        }
    }

    pub fn onStatus(self: *Hub, host: *Host) void {
        if (self.state == .stopped or self.state == .free) return;
        switch (self.status.status) {
            .ok => {
                self.status_errors = 0;
                // Bit 0 is the hub itself (local power, over-current): nothing to act on.
                const b = self.dma.?.bytes[status_offset..][0..64];
                var map: u16 = 0;
                if (self.status.actual > 0) map |= b[0];
                if (self.status.actual > 1) map |= @as(u16, b[1]) << 8;
                self.dirty |= map & self.portMask();
                self.listen(host);
            },
            .gone => {},
            else => {
                self.status_errors += 1;
                if (self.status_errors >= max_status_errors) return self.fail(host);
                self.status_halted = true;
            },
        }
    }

    fn portMask(self: *const Hub) u16 {
        return @truncate((@as(u32, 2) << @intCast(self.port_count)) - 2);
    }

    fn bit(port: u8) u16 {
        return @as(u16, 1) << @intCast(port);
    }

    fn portStatus(self: *Hub, host: *Host, s: hcd.PortStatus) void {
        const p = &self.ports[self.port];
        const action = host.stepPort(p, .{ .hub = self.device, .port = self.port }, s);
        self.clears_len = 0;
        self.reset_after = action == .reset;
        self.warm = s.stuck;
        if (s.changed.connect) self.addClear(F.c_connection);
        if (s.changed.enable and !self.superspeed) self.addClear(F.c_enable);
        if (s.changed.reset) self.addClear(F.c_reset);
        if (s.changed.over_current) self.addClear(F.c_over_current);
        if (s.changed.other) {
            if (self.superspeed) {
                self.addClear(F.c_bh_reset);
                self.addClear(F.c_link_state);
                self.addClear(F.c_config_error);
            } else self.addClear(F.c_suspend);
        }
        // Over-current switches the port off (§11.12.5); once it is over the port is powered
        // again.
        self.power_after = s.changed.over_current and !s.over_current and !s.powered;
        if (action == .disable and !self.superspeed) self.addClear(F.enable);
        if (action == .detach) self.dirty |= bit(self.port);
        self.state = .clear;
        self.nextClear(host);
    }

    fn addClear(self: *Hub, feature: u16) void {
        self.clears[self.clears_len] = feature;
        self.clears_len += 1;
    }

    fn nextClear(self: *Hub, host: *Host) void {
        if (self.clears_len > 0) {
            self.clears_len -= 1;
            return self.send(host, request.clearPortFeature(self.port, self.clears[self.clears_len]));
        }
        if (self.power_after) {
            self.power_after = false;
            self.dirty |= bit(self.port);
            return self.send(host, request.setPortFeature(self.port, F.power));
        }
        if (self.reset_after) {
            self.reset_after = false;
            self.state = .reset;
            return self.send(host, request.setPortFeature(self.port, if (self.warm) F.bh_reset else F.reset));
        }
        self.state = .idle;
    }

    pub fn tick(self: *Hub, host: *Host) void {
        if (self.state == .settle and host.now >= self.settle_until) {
            self.dirty = self.portMask();
            self.state = .idle;
            self.listen(host);
        }
        if (self.state != .idle) return;
        if (self.status_halted) {
            self.state = .clear_halt;
            return self.send(host, request.clearEndpointHalt(self.status.endpoint));
        }
        for (self.ports[1 .. self.port_count + 1], 1..) |*p, n| {
            if (!p.wants(host.now, host.busFor(p, .{ .hub = self.device, .port = @intCast(n) }))) continue;
            if ((p.state == .resetting or p.state == .disabling) and host.now < self.next_reset_poll and host.now < p.deadline) continue;
            self.dirty |= bit(@intCast(n));
        }
        if (self.dirty == 0) return;
        self.port = @ctz(self.dirty);
        self.dirty &= self.dirty - 1;
        self.next_reset_poll = host.now + reset_poll_ns;
        self.state = .read_status;
        self.send(host, request.getPortStatus(self.port));
    }

    pub fn timed(self: *const Hub) bool {
        switch (self.state) {
            .free, .stopped => return false,
            .settle => return true,
            else => {},
        }
        if (self.dirty != 0 or self.status_halted) return true;
        for (self.ports[1 .. self.port_count + 1]) |*p| if (p.timed()) return true;
        return false;
    }
};
