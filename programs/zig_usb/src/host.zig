//! The USB core: devices, ports, hubs and class drivers over one host controller.
//!
//! `poll` is the only place anything happens. Call it from the interrupt's bottom half and
//! whenever the time it returned comes; it takes in what the controller reports, moves every
//! state machine that can move, and calls the sink. It never blocks and never allocates
//! without bound: devices, hubs, input interfaces and disks each come from a fixed table.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const hcd = @import("hcd.zig");
const platform = @import("platform.zig");
const enumeration = @import("enumeration.zig");
const hub_mod = @import("hub.zig");
const hid_mod = @import("hid.zig");
const input = @import("input.zig");
const storage_mod = @import("storage.zig");
const net_mod = @import("net.zig");
const Port = @import("port.zig").Port;

const ms = platform.ns_per_ms;

/// Hubs in a row below the root port that USB allows.
pub const max_hub_tiers = 5;
/// How long the bus is kept for the port whose turn it is.
const turn_ns = 100 * ms;
/// `diskId` counts them in a byte.
const max_storages = 256 / @as(usize, storage_mod.max_luns);
/// Controller restarts without an hour between them before the host gives up.
const max_restarts = 5;
/// Events taken from the controller in one `poll`; the rest wait for the next.
const max_events_per_poll = 1024;
/// How soon `poll` wants to run again while something is timed.
const tick_ns = 5 * ms;

pub const Options = struct {
    /// `poll` takes no further event after this long, and asks to be called again at once: the
    /// embedder holds a lock around it, and a device can keep it busy.
    max_poll_ns: u64 = 500_000,
    max_devices: u8 = 32,
    max_hubs: u8 = 8,
    max_hids: u8 = 16,
    max_storage: u8 = 8,
    /// 0: network cards are left alone.
    max_networks: u8 = 0,
    /// Of a network card that offers both, RNDIS is taken when it comes first. For testing it: ECM is the simpler.
    rndis_first: bool = false,
    /// The longest configuration descriptor accepted, in bytes.
    configuration_buffer: u16 = 8192,
};

pub const DeviceInfo = struct {
    device: u8,
    vendor: u16,
    product: u16,
    class: u8,
    speed: hcd.Speed,
    root_port: u8,
    route: u20,
    /// False when no interface has a driver here.
    driven: bool,
    /// UTF-8, printable; empty when the device names nothing. Valid until the device goes.
    name: []const u8,
};

pub const Event = union(enum) {
    attached: DeviceInfo,
    detached: struct { device: u8 },
    /// A device was there but could not be brought up. It is tried `port.max_tries` times.
    refused: struct { root_port: u8, route: u20, why: enumeration.Failure },
    /// An input interface is listening. It goes with its device; `detached` says so.
    input_added: input.Info,
    key: input.Key,
    pointer: input.Pointer,
    disk_added: storage_mod.DiskInfo,
    /// No new requests for this disk are accepted; queued ones finish as `.gone`.
    disk_removed: struct { disk: u8 },
    network_added: net_mod.Info,
    /// `bytes` is the card's buffer, and valid only during the call.
    network_frame: struct { card: u8, bytes: []const u8 },
    network_link: net_mod.Link,
    /// There is room again, after `sendFrame` had none.
    network_ready: struct { card: u8 },
    network_removed: struct { card: u8 },
    /// The controller died and was reset; every device will be found again.
    controller_restarted,
    /// It could not be brought back. Nothing will work until a new `Host` is made.
    controller_failed,
};

/// Where events go. Called from inside `poll`; it may submit disk requests, send
/// frames and set LEDs, but
/// must not call `poll`.
pub const Sink = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, event: Event) void,
};

pub const Device = struct {
    state: State = .free,
    opened: bool = false,
    announced: bool = false,
    speed: hcd.Speed = .full,
    parent: ?PortRef = null,
    root_port: u8 = 0,
    route: u20 = 0,
    /// 1 on a root port, one more per hub in between.
    tier: u8 = 0,
    tt: ?struct { hub: u8, port: u8 } = null,
    max_packet0: u16 = 8,
    descriptor: descriptor.Device = undefined,
    configuration: u8 = 0,
    name_buf: [96]u8 = undefined,
    name_len: u8 = 0,
    /// When a port of this hub last had the bus.
    bus_used_at: u64 = 0,

    pub const State = enum { free, enumerating, active, closing };
};

pub const PortRef = struct {
    /// The hub's device index; null is a root port.
    hub: ?u8,
    port: u8,
};

pub const Host = struct {
    hc: hcd.Controller,
    platform: platform.Platform,
    gpa: std.mem.Allocator,
    sink: Sink,
    now: u64 = 0,
    devices: []Device,
    hubs: []hub_mod.Hub,
    hids: []hid_mod.Hid,
    storages: []storage_mod.Storage,
    networks: []net_mod.Net,
    root: []Port,
    /// Root ports to look at; only bits of ports that exist are ever set.
    root_dirty: std.StaticBitSet(256) = .empty,
    enumerator: enumeration.Enumerator,
    bus_owner: ?PortRef = null,
    /// When the bus was last seen in use.
    bus_used_at: u64 = 0,
    root_used_at: [256]u64 = @splat(0),
    restarts: u8 = 0,
    last_restart: u64 = 0,
    failed: bool = false,
    max_poll_ns: u64,
    rndis_first: bool,

    pub fn init(gpa: std.mem.Allocator, plat: platform.Platform, hc: hcd.Controller, sink: Sink, options: Options) error{ OutOfMemory, OutOfDma }!Host {
        const devices = try gpa.alloc(Device, options.max_devices);
        errdefer gpa.free(devices);
        const hubs = try gpa.alloc(hub_mod.Hub, options.max_hubs);
        errdefer gpa.free(hubs);
        const hids = try gpa.alloc(hid_mod.Hid, options.max_hids);
        errdefer gpa.free(hids);
        const storages = try gpa.alloc(storage_mod.Storage, @min(options.max_storage, max_storages));
        errdefer gpa.free(storages);
        const networks = try gpa.alloc(net_mod.Net, options.max_networks);
        errdefer gpa.free(networks);
        const root = try gpa.alloc(Port, @as(usize, hc.portCount()) + 1);
        errdefer gpa.free(root);
        const dma = try plat.dmaAlloc(@max(options.configuration_buffer, 256), 64);
        @memset(devices, .{});
        @memset(hubs, .{});
        @memset(hids, .{});
        @memset(storages, .{});
        @memset(networks, .{});
        @memset(root, .{});
        var dirty: std.StaticBitSet(256) = .empty;
        dirty.setRangeValue(.{ .start = 1, .end = root.len }, true);
        return .{
            .hc = hc,
            .max_poll_ns = options.max_poll_ns,
            .rndis_first = options.rndis_first,
            .root_dirty = dirty,
            .platform = plat,
            .gpa = gpa,
            .sink = sink,
            .now = plat.nowNs(),
            .devices = devices,
            .hubs = hubs,
            .hids = hids,
            .storages = storages,
            .networks = networks,
            .root = root,
            .enumerator = .{ .dma = dma },
        };
    }

    /// The controller must already be stopped (`xhci.Controller.deinit`), since transfers in
    /// flight point into memory freed here.
    pub fn deinit(self: *Host) void {
        for (self.hubs) |*h| if (h.state != .free) h.release(self);
        for (self.hids) |*h| if (h.state != .free) h.release(self);
        for (self.storages) |*s| if (s.state != .free) s.release(self);
        for (self.networks) |*n| if (n.state != .free) n.release(self);
        self.platform.dmaFree(self.enumerator.dma);
        self.gpa.free(self.devices);
        self.gpa.free(self.hubs);
        self.gpa.free(self.hids);
        self.gpa.free(self.storages);
        self.gpa.free(self.networks);
        self.gpa.free(self.root);
        self.* = undefined;
    }

    /// Does everything that can be done now. Returns the time (on the platform's clock) by
    /// which it wants to run again even if no interrupt arrives, or null when only an interrupt
    /// can bring news.
    pub fn poll(self: *Host) ?u64 {
        self.now = self.platform.nowNs();
        if (self.failed) return null;
        self.noteBusUse();
        self.hc.poll();
        var budget: usize = max_events_per_poll;
        self.takeEvents(&budget);
        if (self.failed) return null;
        self.tickRoot();
        self.enumerator.tick(self);
        for (self.hubs) |*h| h.tick(self);
        for (self.hids) |*h| h.tick(self);
        for (self.storages) |*s| s.tick(self);
        for (self.networks) |*n| n.tick(self);
        // What the ticks started may have ended at once, and no interrupt will say so.
        self.takeEvents(&budget);
        if (self.failed) return null;
        if (budget == 0 or self.root_dirty.findFirstSet() != null) return self.now;
        const waiting = self.hc.deadline();
        if (!self.timed()) return waiting;
        return @min(self.now + tick_ns, waiting orelse std.math.maxInt(u64));
    }

    fn takeEvents(self: *Host, budget: *usize) void {
        while (budget.* > 0 and !self.failed) : (budget.* -= 1) {
            self.handle(self.hc.nextEvent() orelse return);
            if (self.platform.nowNs() -| self.now >= self.max_poll_ns) budget.* = 1;
        }
    }

    /// Whether a driver or a port waits for time to pass. Requests in flight are the
    /// controller's to time.
    fn timed(self: *const Host) bool {
        if (self.enumerator.send_at != null) return true;
        for (self.root[1..]) |*p| if (p.timed()) return true;
        for (self.hubs) |*h| if (h.timed()) return true;
        for (self.hids) |*h| if (h.timed()) return true;
        for (self.storages) |*s| if (s.timed()) return true;
        for (self.networks) |*n| if (n.timed()) return true;
        return false;
    }

    // ---- what the drivers call ----

    pub fn emit(self: *Host, event: Event) void {
        self.sink.call(self.sink.ctx, event);
    }

    pub fn submit(self: *Host, t: *hcd.Transfer) hcd.SubmitError!void {
        std.debug.assert(!t.busy);
        t.status = .pending;
        t.actual = 0;
        try self.hc.submit(t);
        t.busy = true;
    }

    pub fn busFree(self: *const Host) bool {
        return self.bus_owner == null and self.enumerator.step == .idle;
    }

    /// Whether the bus is free and it is this port's turn. Turns go round the root ports, then
    /// round the hubs behind one, then by age: a hub with something new on every port, or a tree
    /// of them, takes one turn and not all. Whoever does not use its turn at once is passed over,
    /// so that a hub that has stopped answering does not hold up the rest.
    pub fn busFor(self: *const Host, p: *const Port, ref: PortRef) bool {
        if (!self.busFree()) return false;
        const mine = self.turnOf(p, ref);
        var ahead: u64 = 0;
        for (self.root[1..], 1..) |*o, n| {
            if (o.state == .waiting and before(self.turnOf(o, .{ .hub = null, .port = @intCast(n) }), mine)) ahead += 1;
        }
        for (self.hubs) |*h| {
            if (h.state == .free or h.state == .stopped) continue;
            for (h.ports[1..], 1..) |*o, n| {
                if (o.state != .waiting or !before(self.turnOf(o, .{ .hub = h.device, .port = @intCast(n) }), mine)) continue;
                ahead += 1; // its ports count as one: it is the hub that acts or does not
                break;
            }
        }
        return self.now -| self.bus_used_at >= ahead * turn_ns;
    }

    /// When its root port and its hub last had the bus, and since when it waits.
    fn turnOf(self: *const Host, p: *const Port, ref: PortRef) [3]u64 {
        const hub = ref.hub orelse return .{ self.root_used_at[ref.port], 0, p.deadline };
        const d = &self.devices[hub];
        return .{ self.root_used_at[d.root_port], d.bus_used_at, p.deadline };
    }

    fn before(a: [3]u64, b: [3]u64) bool {
        return std.mem.order(u64, &a, &b) == .lt;
    }

    fn noteBusUse(self: *Host) void {
        if (self.busFree()) return;
        self.bus_used_at = self.now;
        const ref = self.bus_owner orelse return;
        const hub = ref.hub orelse {
            self.root_used_at[ref.port] = self.now;
            return;
        };
        self.devices[hub].bus_used_at = self.now;
        self.root_used_at[self.devices[hub].root_port] = self.now;
    }

    /// Runs one port's machine and does what it asks, except sending the reset, which only the
    /// caller knows how to do.
    pub fn stepPort(self: *Host, p: *Port, ref: PortRef, status: hcd.PortStatus) Port.Action {
        const free = self.busFor(p, ref) or (if (self.bus_owner) |o| std.meta.eql(o, ref) else false);
        const action = p.step(status, self.now, free);
        if (p.holdsBus()) {
            self.bus_owner = ref;
        } else self.releaseBus(ref);
        switch (action) {
            .none, .reset, .disable => {},
            .detach => {
                const device = p.device.?;
                p.device = null;
                self.detach(device);
            },
            .enumerate => self.createDevice(p, ref, status.speed),
        }
        return action;
    }

    fn releaseBus(self: *Host, ref: PortRef) void {
        if (self.bus_owner) |o| {
            if (std.meta.eql(o, ref)) self.bus_owner = null;
        }
    }

    /// A driver's device has stopped working: take it down and let its port start over.
    pub fn deviceFailed(self: *Host, device: u8) void {
        const d = &self.devices[device];
        if (d.state == .closing or d.state == .free) return;
        if (self.portOf(d)) |p| {
            p.device = null;
            p.lost(self.now);
        }
        self.markDirty(d);
        self.detach(device);
    }

    fn portOf(self: *Host, d: *const Device) ?*Port {
        const ref = d.parent orelse return null;
        const hub = ref.hub orelse return &self.root[ref.port];
        const h = self.hubOn(hub) orelse return null;
        return &h.ports[ref.port];
    }

    fn hubOn(self: *Host, device: u8) ?*hub_mod.Hub {
        for (self.hubs) |*h| if (h.state != .free and h.device == device) return h;
        return null;
    }

    fn markDirty(self: *Host, d: *const Device) void {
        const ref = d.parent orelse return;
        if (ref.hub) |hub| {
            if (self.hubOn(hub)) |h| h.dirty |= @as(u16, 1) << @intCast(ref.port);
        } else self.root_dirty.set(ref.port);
    }

    // ---- root ports ----

    fn tickRoot(self: *Host) void {
        for (self.root[1..], 1..) |*p, n| {
            if (!self.root_dirty.isSet(n) and !p.wants(self.now, self.busFor(p, .{ .hub = null, .port = @intCast(n) }))) continue;
            self.root_dirty.unset(n);
            const port: u8 = @intCast(n);
            const status = self.hc.portStatus(port);
            if (status.changed.any()) self.hc.portAck(port, status.changed);
            var action = self.stepPort(p, .{ .hub = null, .port = port }, status);
            if (action == .detach) {
                // Whatever is there now starts afresh.
                var again = status;
                again.changed = .{};
                action = self.stepPort(p, .{ .hub = null, .port = port }, again);
            }
            if (action == .reset) self.hc.portReset(port);
            if (action == .disable) self.hc.portDisable(port);
        }
    }

    // ---- devices ----

    fn createDevice(self: *Host, p: *Port, ref: PortRef, speed_in: hcd.Speed) void {
        const index = for (self.devices, 0..) |*d, i| {
            if (d.state == .free) break i;
        } else {
            p.enumerated(false, self.now);
            if (ref.hub == null) self.root_dirty.set(ref.port);
            return;
        };
        const d = &self.devices[index];
        d.* = .{ .state = .enumerating, .parent = ref, .speed = speed_in };
        if (ref.hub) |hub| {
            const up = &self.devices[hub];
            // A SuperSpeed hub's downstream port runs at the hub's own speed.
            if (up.speed.isSuper()) d.speed = up.speed;
            // Nothing below a full-speed hub is faster, whatever the hub says.
            if (up.speed == .full and d.speed == .high) d.speed = .full;
            d.tier = up.tier + 1;
            d.root_port = up.root_port;
            d.route = up.route | @as(u20, @as(u4, @intCast(ref.port))) << @intCast(4 * (up.tier - 1));
            if (d.speed == .low or d.speed == .full) {
                // The nearest high-speed hub upstream translates.
                d.tt = if (up.speed == .high) .{ .hub = hub, .port = ref.port } else up.tt;
            }
        } else {
            d.tier = 1;
            d.root_port = ref.port;
        }
        d.max_packet0 = switch (d.speed) {
            .low, .full => 8,
            .high => 64,
            .super, .super_plus => 512,
        };
        p.device = @intCast(index);
        self.enumerator.begin(self, @intCast(index));
    }

    pub fn enumerationFailed(self: *Host, why: enumeration.Failure) void {
        const device = self.enumerator.device;
        const d = &self.devices[device];
        self.emit(.{ .refused = .{ .root_port = d.root_port, .route = d.route, .why = why } });
        if (self.portOf(d)) |p| {
            p.device = null;
            p.enumerated(false, self.now);
        }
        self.markDirty(d);
        self.detach(device);
    }

    pub fn enumerationDone(self: *Host, binds: []const enumeration.Bind) void {
        const device = self.enumerator.device;
        const d = &self.devices[device];
        self.enumerator.step = .idle;
        d.state = .active;
        if (self.portOf(d)) |p| p.enumerated(true, self.now);
        if (d.parent) |ref| self.releaseBus(ref);
        d.announced = true;
        self.emit(.{ .attached = self.info(device, binds.len > 0) });
        for (binds) |b| {
            if (d.state != .active) break;
            self.bind(device, b);
        }
    }

    /// Table full or memory short: the interface simply has no driver.
    fn bind(self: *Host, device: u8, b: enumeration.Bind) void {
        switch (b.kind) {
            .hub => {
                if (self.devices[device].tier > max_hub_tiers) return;
                if (self.hubOn(device) != null) return;
                for (self.hubs, 0..) |*h, i| if (h.state == .free)
                    return h.start(self, @intCast(i), device, b.interface.number, b.in) catch {};
            },
            .hid => for (self.hids, 0..) |*h, i| if (h.state == .free)
                return h.start(self, @intCast(i), device, b) catch {},
            .storage => for (self.storages, 0..) |*s, i| if (s.state == .free)
                return s.start(self, @intCast(i), device, b) catch {},
            .network => for (self.networks, 0..) |*n, i| if (n.state == .free)
                return n.start(self, @intCast(i), device, b) catch {},
        }
    }

    pub fn info(self: *const Host, device: u8, driven: bool) DeviceInfo {
        const d = &self.devices[device];
        return .{
            .device = device,
            .vendor = d.descriptor.vendor,
            .product = d.descriptor.product,
            .class = d.descriptor.class,
            .speed = d.speed,
            .root_port = d.root_port,
            .route = d.route,
            .driven = driven,
            .name = d.name_buf[0..d.name_len],
        };
    }

    /// Takes a device and everything below it down. Each is closed in the controller; its
    /// memory is released only when the controller says it is done with it.
    fn detach(self: *Host, first: u8) void {
        var stack: [256]u8 = undefined;
        stack[0] = first;
        var len: usize = 1;
        while (len > 0) {
            len -= 1;
            const index = stack[len];
            const d = &self.devices[index];
            if (d.state == .closing or d.state == .free) continue;
            d.state = .closing;
            if (self.enumerator.step != .idle and self.enumerator.device == index) self.enumerator.step = .aborted;
            // A port that is being switched off keeps the bus until it is.
            const held = if (self.portOf(d)) |p| p.state == .disabling else false;
            if (d.parent) |ref| if (!held) self.releaseBus(ref);
            for (self.hubs) |*h| if (h.state != .free and h.device == index) {
                h.stop();
                // Each device is pushed once: it leaves its port as it goes on the stack, and
                // the table has at most 255.
                for (h.ports[1..], 1..) |*p, n| {
                    self.releaseBus(.{ .hub = index, .port = @intCast(n) });
                    if (p.device) |child| {
                        p.device = null;
                        stack[len] = child;
                        len += 1;
                    }
                    p.* = .{};
                }
            };
            for (self.hids) |*h| if (h.state != .free and h.device == index) h.stop(self);
            for (self.storages) |*s| if (s.state != .free and s.device == index) s.stop(self);
            for (self.networks) |*n| if (n.state != .free and n.device == index) n.stop(self);
            if (d.opened) self.hc.close(index) else self.closed(index);
        }
    }

    fn closed(self: *Host, index: u8) void {
        const d = &self.devices[index];
        if (d.state != .closing) return;
        for (self.hubs) |*h| if (h.state != .free and h.device == index) h.release(self);
        for (self.hids) |*h| if (h.state != .free and h.device == index) h.release(self);
        for (self.storages) |*s| if (s.state != .free and s.device == index) s.release(self);
        for (self.networks) |*n| if (n.state != .free and n.device == index) n.release(self);
        if (self.enumerator.step == .aborted and self.enumerator.device == index) self.enumerator.step = .idle;
        const announced = d.announced;
        d.* = .{};
        if (announced) self.emit(.{ .detached = .{ .device = index } });
    }

    // ---- events ----

    fn handle(self: *Host, ev: hcd.Event) void {
        switch (ev) {
            .port => |n| if (n != 0 and n < self.root.len) self.root_dirty.set(n),
            .operation => |o| {
                if (o.device >= self.devices.len) return;
                if (o.op == .close) return self.closed(o.device);
                if (self.devices[o.device].state == .closing) return;
                const ok = o.status == .ok;
                if (o.op == .hub_info) {
                    if (self.hubOn(o.device)) |h| h.onHubInfo(self, ok);
                } else if (o.op == .restart_endpoints) {
                    for (self.storages) |*s| if (s.state != .free and s.device == o.device) s.onRestarted(self, ok);
                    for (self.networks) |*n| if (n.state != .free and n.device == o.device) n.onRestarted(self, ok);
                } else if (self.enumerator.step != .idle and self.enumerator.device == o.device) {
                    self.enumerator.onOperation(self, o.op, ok);
                }
            },
            .transfer => |t| {
                t.busy = false;
                switch (t.owner) {
                    .none => {},
                    .enumeration => self.enumerator.onTransfer(self),
                    .hub_control => |i| self.hubs[i].onControl(self),
                    .hub_status => |i| self.hubs[i].onStatus(self),
                    .hid_control => |i| self.hids[i].onControl(self),
                    .hid_input => |i| self.hids[i].onInput(self),
                    .storage => |i| self.storages[i].onTransfer(self),
                    .net_control => |i| self.networks[i].onControl(self),
                    .net_notify => |i| self.networks[i].onNotify(self),
                    .net_in => |p| self.networks[p.card].onIn(self, p.n),
                    .net_out => |p| self.networks[p.card].onOut(self, p.n, false),
                    .net_out_end => |p| self.networks[p.card].onOut(self, p.n, true),
                }
            },
            .dead => self.controllerDied(),
        }
    }

    fn controllerDied(self: *Host) void {
        if (self.now -% self.last_restart > 3600 * 1000 * ms) self.restarts = 0;
        self.last_restart = self.now;
        self.restarts += 1;
        // The controller gave every transfer back before saying it was dead, so nothing points
        // at the drivers' memory any more.
        for (self.root[1..]) |*p| {
            const device = p.device;
            p.* = .{};
            if (device) |i| self.detachDead(i);
        }
        for (self.devices, 0..) |*d, i| if (d.state != .free) self.detachDead(@intCast(i));
        self.bus_owner = null;
        self.enumerator.step = .idle;
        self.root_dirty.setRangeValue(.{ .start = 1, .end = self.root.len }, true);
        if (self.restarts <= max_restarts) {
            if (self.hc.restart()) |_| return self.emit(.controller_restarted) else |_| {}
        }
        self.failed = true;
        self.emit(.controller_failed);
    }

    fn detachDead(self: *Host, index: u8) void {
        self.devices[index].opened = false;
        self.detach(index);
        // Already closing when the controller died: its close will never be answered.
        self.closed(index);
    }

    // ---- for the embedder ----

    /// Sets the lock LEDs of one keyboard interface (`Key.source`).
    pub fn setLeds(self: *Host, source: u8, leds: input.Leds) void {
        if (source < self.hids.len) self.hids[source].setLeds(leds);
    }

    /// Queues a disk request; `request.done` runs from a later `poll`.
    pub fn submitDisk(self: *Host, disk: u8, request: *storage_mod.Request) storage_mod.SubmitError!void {
        const s = disk / storage_mod.max_luns;
        if (s >= self.storages.len) return error.NoDisk;
        return self.storages[s].submitRequest(self, disk % storage_mod.max_luns, request);
    }

    /// Copies the frame and never waits. What was taken may still be lost, as on any wire.
    pub fn sendFrame(self: *Host, card: u8, frame: []const u8) net_mod.SendError!void {
        if (card >= self.networks.len) return error.NoCard;
        return self.networks[card].sendFrame(self, frame);
    }
};
