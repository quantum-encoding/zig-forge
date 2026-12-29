//! Taking one device from "the port is enabled" to "its drivers run". Only one device is
//! enumerated at a time (USB 2.0 §9.1.1.4: one device at the default address), so there is one
//! of these per host, with one transfer and one buffer.
//!
//!     open → first 8 bytes → packet size → device descriptor → configuration n (header, all)
//!          → strings → endpoints in the controller → SET_CONFIGURATION → SET_INTERFACE → drivers

const std = @import("std");
const descriptor = @import("descriptor.zig");
const hcd = @import("hcd.zig");
const request = @import("request.zig");
const platform = @import("platform.zig");
const net_frames = @import("net_frames.zig");
const host_mod = @import("host.zig");
const Host = host_mod.Host;

const control_timeout_ms = 1000;
/// For all requests together: the others wait for the bus meanwhile.
const enumeration_timeout_ns = 10_000 * platform.ns_per_ms;
/// Tries of one request before the device is given up on (the port then resets and starts over).
const max_attempts = 3;
/// USB 2.0 §9.2.6.3 gives a device 2 ms after SET_ADDRESS; slow devices need more. An xHCI
/// controller leaves the wait to software (§4.6.5).
pub const address_recovery_ns = 10 * platform.ns_per_ms;
/// Before a request that failed is sent again: a device may not be ready for it yet.
const again_ns = 50 * platform.ns_per_ms;
/// Configurations looked at for one with an interface we drive.
const max_configurations = 8;
/// Interfaces bound on one device.
pub const max_binds = 8;

pub const Failure = enum {
    controller_refused,
    no_response,
    bad_device_descriptor,

    configure_refused,
};

pub const Bind = struct {
    kind: enum { hub, hid, storage, network },
    /// Of a network card: the one that controls it.
    interface: descriptor.Interface,
    in: descriptor.Endpoint,
    out: ?descriptor.Endpoint = null,
    /// Where a network card tells of its link; not every one does.
    notify: ?descriptor.Endpoint = null,
    /// The interface of `in` and `out`, when it is another, and the setting that has them.
    data: ?struct { interface: u8, alternate: u8 } = null,
    report_length: u16 = 0,
    /// The string that holds a network card's address.
    address_string: u8 = 0,
    /// The network card speaks RNDIS, not ECM.
    rndis: bool = false,
};

/// Whether an endpoint's packet size is one its speed allows (USB 2.0 §5.5-5.8, USB 3.2 §9.6.6).
/// A controller given anything else misbehaves, so such an interface is not bound.
pub fn packetSizeAllowed(e: descriptor.Endpoint, speed: hcd.Speed) bool {
    const n = e.maxPacket();
    return switch (e.transferType()) {
        .bulk => switch (speed) {
            .low => false,
            .full => n == 8 or n == 16 or n == 32 or n == 64,
            .high => n == 512,
            .super, .super_plus => n == 1024,
        },
        .interrupt => n != 0 and n <= @as(u16, switch (speed) {
            .low => 8,
            .full => 64,
            else => 1024,
        }),
        else => false,
    };
}

/// The interfaces of a configuration this stack drives: in setting 0, but for the data interface of a
/// network card, which has its endpoints in a later one.
pub fn plan(c: descriptor.Configuration, speed: hcd.Speed, networks: bool, out: *[max_binds]Bind) []Bind {
    var n: usize = 0;
    var used: u32 = 0;
    var numbers: std.StaticBitSet(256) = .empty;
    var it = c.settings();
    while (it.next() catch null) |s| {
        if (n == out.len) break;
        const i = s.interface;
        if (i.alternate != 0 or numbers.isSet(i.number)) continue;
        var b: Bind = switch (i.class) {
            descriptor.Class.hub => .{
                .kind = .hub,
                .interface = i,
                .in = s.find(.in, .interrupt) orelse continue,
            },
            descriptor.Class.hid => blk: {
                const raw = s.classDescriptor(descriptor.Type.hid) orelse continue;
                const h = descriptor.Hid.parse(raw) catch continue;
                break :blk .{
                    .kind = .hid,
                    .interface = i,
                    .in = s.find(.in, .interrupt) orelse continue,
                    .report_length = h.report_length,
                };
            },
            descriptor.Class.mass_storage => blk: {
                // SCSI transparent command set over Bulk-Only Transport.
                if (i.subclass != 6 or i.protocol != 0x50) continue;
                break :blk .{
                    .kind = .storage,
                    .interface = i,
                    .in = s.find(.in, .bulk) orelse continue,
                    .out = s.find(.out, .bulk) orelse continue,
                };
            },
            descriptor.Class.communications => blk: {
                if (!networks) continue;
                if (net_frames.rndis.is(i.class, i.subclass, i.protocol)) break :blk rndis(c, &s) orelse continue;
                if (i.subclass != ethernet_control) continue;
                break :blk network(c, &s) orelse continue;
            },
            0xe0, 0xef => blk: {
                if (!networks or !net_frames.rndis.is(i.class, i.subclass, i.protocol)) continue;
                break :blk rndis(c, &s) orelse continue;
            },
            else => continue,
        };
        if (!packetSizeAllowed(b.in, speed)) continue;
        if (b.out) |o| if (!packetSizeAllowed(o, speed)) continue;
        if (b.notify) |e| if (!packetSizeAllowed(e, speed)) {
            b.notify = null;
        };
        if (b.data) |d| if (numbers.isSet(d.interface)) continue;
        // Two interfaces naming one endpoint cannot both have it.
        var mask = endpointBit(b.in);
        if (b.out) |o| mask |= endpointBit(o);
        if (b.notify) |e| {
            if (mask & endpointBit(e) != 0) continue;
            mask |= endpointBit(e);
        }
        if (used & mask != 0) continue;
        used |= mask;
        numbers.set(i.number);
        if (b.data) |d| numbers.set(d.interface);
        out[n] = b;
        n += 1;
    }
    return out[0..n];
}

/// CDC 1.2, table 4: the Ethernet networking control model.
const ethernet_control = 6;

fn network(c: descriptor.Configuration, control: *const descriptor.Setting) ?Bind {
    const f = net_frames.ecm.Function.parse(control) orelse return null;
    var b = card(c, control, f.data_interface) orelse return null;
    b.address_string = f.address_string;
    return b;
}

fn rndis(c: descriptor.Configuration, control: *const descriptor.Setting) ?Bind {
    var b = card(c, control, net_frames.rndis.dataInterface(control) orelse return null) orelse return null;
    b.rndis = true;
    return b;
}

fn card(c: descriptor.Configuration, control: *const descriptor.Setting, data_interface: u8) ?Bind {
    var it = c.settings();
    while (it.next() catch null) |s| {
        if (s.interface.number != data_interface or s.interface.class != descriptor.Class.cdc_data) continue;
        return .{
            .kind = .network,
            .interface = control.interface,
            .in = s.find(.in, .bulk) orelse continue,
            .out = s.find(.out, .bulk) orelse continue,
            .notify = control.find(.in, .interrupt),
            .data = .{ .interface = data_interface, .alternate = s.interface.alternate },
        };
    }
    return null;
}

fn speaks(binds: []const Bind, rndis_: bool) bool {
    for (binds) |b| if (b.kind == .network and b.rndis == rndis_) return true;
    return false;
}

fn endpointBit(e: descriptor.Endpoint) u32 {
    return @as(u32, 1) << (@as(u5, e.number()) | if (e.direction() == .in) @as(u5, 16) else 0);
}

fn endpointConfig(e: descriptor.Endpoint, speed: hcd.Speed) hcd.EndpointConfig {
    const c = e.companion orelse descriptor.Endpoint.Companion{ .max_burst = 0, .attributes = 0, .bytes_per_interval = 0 };
    const periodic = e.transferType() == .interrupt;
    return .{
        .address = e.address,
        .kind = e.transferType(),
        .max_packet = e.maxPacket(),
        .interval = e.interval,
        .max_burst = switch (speed) {
            // USB 3.2 §9.6.7: at most three packets for an interrupt endpoint.
            .super, .super_plus => if (periodic) @min(c.max_burst, 2) else c.max_burst,
            .high => if (periodic) @min(e.transactions(), 3) - 1 else 0,
            else => 0,
        },
        .bytes_per_interval = c.bytes_per_interval,
    };
}

pub const Enumerator = struct {
    step: Step = .idle,
    device: u8 = 0,
    attempts: u8 = 0,
    give_up_at: u64 = 0,
    configuration: u8 = 0,
    /// One with RNDIS, while a later one is looked for that has ECM.
    second_best: ?u8 = null,
    went_back: bool = false,
    language: u16 = 0x0409,
    transfer: hcd.Transfer = .{ .owner = .enumeration },
    /// When `transfer.setup` is to be sent, while it waits.
    send_at: ?u64 = null,
    dma: platform.Dma,
    binds_buf: [max_binds]Bind = undefined,
    binds: u8 = 0,
    /// The bind whose setting is being chosen.
    choosing: u8 = 0,

    pub const Step = enum {
        idle,
        open,
        first_eight,
        packet_size,
        device_descriptor,
        configuration_header,
        configuration,
        language,
        product,
        endpoints,
        set_configuration,
        set_interface,
        /// The device is being torn down; idle again once it has closed.
        aborted,
    };

    pub fn begin(self: *Enumerator, host: *Host, device: u8) void {
        const d = &host.devices[device];
        self.* = .{ .dma = self.dma, .device = device, .step = .open, .give_up_at = host.now + enumeration_timeout_ns };
        host.hc.open(device, .{
            .speed = d.speed,
            .root_port = d.root_port,
            .route = d.route,
            .tt = if (d.tt) |t| .{ .hub = t.hub, .port = t.port } else null,
            .max_packet0 = d.max_packet0,
        }) catch return host.enumerationFailed(.controller_refused);
        d.opened = true;
    }

    fn get(self: *Enumerator, host: *Host, step: Step, setup: hcd.Setup) void {
        if (host.now >= self.give_up_at) return host.enumerationFailed(.no_response);
        if (self.step != step) self.attempts = 0;
        self.step = step;
        self.transfer = .{
            .device = self.device,
            .setup = setup,
            .buffer = self.dma.phys,
            .length = setup.length,
            .timeout_ms = control_timeout_ms,
            .owner = .enumeration,
        };
        host.submit(&self.transfer) catch host.enumerationFailed(.controller_refused);
    }

    pub fn onOperation(self: *Enumerator, host: *Host, op: hcd.Operation, ok: bool) void {
        const d = &host.devices[self.device];
        switch (self.step) {
            .open => if (op == .open) {
                if (!ok) return host.enumerationFailed(.no_response);
                self.step = .first_eight;
                self.transfer.setup = request.getDescriptor(descriptor.Type.device, 0, 0, 8);
                self.send_at = host.now + address_recovery_ns;
            },
            .packet_size => if (op == .set_max_packet0) {
                if (!ok) return host.enumerationFailed(.controller_refused);
                self.getDevice(host);
            },
            .endpoints => if (op == .configure) {
                if (!ok) return host.enumerationFailed(.configure_refused);
                self.get(host, .set_configuration, request.setConfiguration(d.configuration));
            },
            else => {},
        }
    }

    fn getDevice(self: *Enumerator, host: *Host) void {
        self.get(host, .device_descriptor, request.getDescriptor(descriptor.Type.device, 0, 0, descriptor.Device.size));
    }

    fn getConfigurationHeader(self: *Enumerator, host: *Host) void {
        self.get(host, .configuration_header, request.getDescriptor(descriptor.Type.configuration, self.configuration, 0, descriptor.Configuration.size));
    }

    pub fn onTransfer(self: *Enumerator, host: *Host) void {
        // Its device is on its way out, and what still comes back is of no interest.
        if (self.step == .idle or self.step == .aborted) return;
        const t = &self.transfer;
        const d = &host.devices[self.device];
        const data = self.dma.bytes[0..t.actual];
        const optional = self.step == .language or self.step == .product;
        switch (t.status) {
            .ok => {},
            .stalled => if (!optional) return self.again(host),
            .bus_error, .babble, .timed_out, .controller_error => if (!optional) return self.again(host),
            .gone => return, // closing; the core finishes that
            .pending => unreachable,
        }
        const ok = t.status == .ok;
        switch (self.step) {
            .idle, .aborted, .open, .packet_size, .endpoints => {},
            .first_eight => {
                if (data.len < 8 or data[1] != descriptor.Type.device) return self.again(host);
                const mps = descriptor.maxPacket0(data[7], d.speed) catch
                    return host.enumerationFailed(.bad_device_descriptor);
                if (mps == d.max_packet0) return self.getDevice(host);
                d.max_packet0 = mps;
                self.step = .packet_size;
                host.hc.setMaxPacket0(self.device, mps) catch return host.enumerationFailed(.controller_refused);
            },
            .device_descriptor => {
                d.descriptor = descriptor.Device.parse(data) catch |e| switch (e) {
                    error.Truncated => return self.again(host),
                    else => return host.enumerationFailed(.bad_device_descriptor),
                };
                self.getConfigurationHeader(host);
            },
            .configuration_header => {
                const c = descriptor.Configuration.parseHeader(data) catch return self.nextConfiguration(host);
                if (c.total_length > self.dma.bytes.len) return self.nextConfiguration(host);
                self.get(host, .configuration, request.getDescriptor(descriptor.Type.configuration, self.configuration, 0, c.total_length));
            },
            .configuration => {
                const c = descriptor.Configuration.parse(data) catch return self.nextConfiguration(host);
                const binds = plan(c, d.speed, host.networks.len != 0, &self.binds_buf);
                if (binds.len == 0 or c.value == 0) return self.nextConfiguration(host);
                if (!self.went_back and !host.rndis_first) {
                    if (self.second_best != null) {
                        if (!speaks(binds, false)) return self.nextConfiguration(host);
                    } else if (speaks(binds, true) and !speaks(binds, false)) {
                        self.second_best = self.configuration;
                        return self.nextConfiguration(host);
                    }
                }
                self.binds = @intCast(binds.len);
                d.configuration = c.value;
                self.strings(host);
            },
            .language => {
                if (!ok) return self.endpoints(host);
                self.language = descriptor.firstLanguage(data) catch return self.endpoints(host);
                self.get(host, .product, request.getDescriptor(descriptor.Type.string, d.descriptor.product_string, self.language, 255));
            },
            .product => {
                if (ok) {
                    const text = descriptor.stringToUtf8(data, &d.name_buf) catch d.name_buf[0..0];
                    d.name_len = @intCast(text.len);
                }
                self.endpoints(host);
            },
            .set_configuration => {
                self.choosing = 0;
                self.chooseSettings(host);
            },
            .set_interface => {
                self.choosing += 1;
                self.attempts = 0;
                self.chooseSettings(host);
            },
        }
    }

    /// SET_CONFIGURATION has put every interface into setting 0. The controller has the endpoints of
    /// the settings chosen here already (xHCI 1.2 §4.6.6 wants it in this order).
    fn chooseSettings(self: *Enumerator, host: *Host) void {
        while (self.choosing < self.binds) : (self.choosing += 1) {
            const data = self.binds_buf[self.choosing].data orelse continue;
            if (data.alternate == 0) continue;
            return self.get(host, .set_interface, request.setInterface(data.interface, data.alternate));
        }
        host.enumerationDone(self.binds_buf[0..self.binds]);
    }

    fn again(self: *Enumerator, host: *Host) void {
        self.attempts += 1;
        if (self.attempts >= max_attempts) return host.enumerationFailed(.no_response);
        self.send_at = host.now + again_ns;
    }

    pub fn tick(self: *Enumerator, host: *Host) void {
        const at = self.send_at orelse return;
        if (self.step == .idle or self.step == .aborted) {
            self.send_at = null;
        } else if (host.now >= at) {
            self.send_at = null;
            self.get(host, self.step, self.transfer.setup.?);
        }
    }

    fn nextConfiguration(self: *Enumerator, host: *Host) void {
        const d = &host.devices[self.device];
        self.configuration += 1;
        if (self.configuration < @min(d.descriptor.configurations, max_configurations))
            return self.getConfigurationHeader(host);
        if (self.second_best) |n| if (!self.went_back) {
            self.went_back = true;
            self.configuration = n;
            return self.getConfigurationHeader(host);
        };
        // Nothing here for us. The device stays addressed and unconfigured, which draws at most
        // 100 mA and holds the port quiet.
        d.configuration = 0;
        self.binds = 0;
        self.strings(host);
    }

    fn strings(self: *Enumerator, host: *Host) void {
        const d = &host.devices[self.device];
        if (d.descriptor.product_string == 0) return self.endpoints(host);
        self.get(host, .language, request.getDescriptor(descriptor.Type.string, 0, 0, 255));
    }

    fn endpoints(self: *Enumerator, host: *Host) void {
        const d = &host.devices[self.device];
        if (self.binds == 0) return host.enumerationDone(&.{});
        var list: [max_binds * 3]hcd.EndpointConfig = undefined;
        var n: usize = 0;
        for (self.binds_buf[0..self.binds]) |b| {
            list[n] = endpointConfig(b.in, d.speed);
            n += 1;
            if (b.out) |o| {
                list[n] = endpointConfig(o, d.speed);
                n += 1;
            }
            if (b.notify) |e| {
                list[n] = endpointConfig(e, d.speed);
                n += 1;
            }
        }
        self.step = .endpoints;
        host.hc.configure(self.device, list[0..n]) catch return host.enumerationFailed(.configure_refused);
    }
};
