//! A platform with a clock the test turns by hand and DMA memory that is checked, and a host
//! controller that carries transfers straight to simulated devices. The controller can be told
//! to misbehave.

const std = @import("std");
const usb = @import("../root.zig");
const sim = @import("sim.zig");
const hcd = usb.hcd;

/// DMA memory whose bus addresses are nothing like its virtual ones, so mixing them up fails.
pub const Platform = struct {
    gpa: std.mem.Allocator,
    now: u64 = 1_000_000_000,
    blocks: std.ArrayList(Block) = .empty,
    next_phys: u64 = 0x1_2340_0000,
    /// Fail allocations once this many are live.
    limit: usize = std.math.maxInt(usize),
    /// Time spent in busy-waits.
    waited: u64 = 0,
    /// Time that looking at the clock takes.
    reading_takes: u64 = 0,
    cut_off: usize = 0,

    const Block = struct { bytes: []align(4096) u8, phys: u64 };

    pub fn platform(self: *Platform) usb.Platform {
        return .{ .ctx = self, .vtable = &.{ .dmaAlloc = alloc, .dmaFree = free, .nowNs = nowNs, .relax = relax, .cutOff = cutOff } };
    }

    pub fn deinit(self: *Platform) void {
        self.blocks.deinit(self.gpa);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: usize) ?usb.Dma {
        const self: *Platform = @ptrCast(@alignCast(ctx));
        std.debug.assert(alignment <= 4096 and std.math.isPowerOfTwo(alignment));
        if (self.blocks.items.len >= self.limit) return null;
        const bytes = self.gpa.alignedAlloc(u8, .fromByteUnits(4096), len) catch return null;
        @memset(bytes, 0);
        // Aligned to 64 KiB so nothing up to that size crosses a boundary; a gap after each so
        // an overrun hits nothing.
        const phys = self.next_phys;
        self.next_phys += std.mem.alignForward(u64, len + 1, 65536);
        self.blocks.append(self.gpa, .{ .bytes = bytes, .phys = phys }) catch {
            self.gpa.free(bytes);
            return null;
        };
        return .{ .bytes = bytes, .phys = phys };
    }

    fn free(ctx: *anyopaque, mem: usb.Dma) void {
        const self: *Platform = @ptrCast(@alignCast(ctx));
        for (self.blocks.items, 0..) |b, i| if (b.phys == mem.phys) {
            std.debug.assert(b.bytes.ptr == mem.bytes.ptr);
            self.gpa.free(b.bytes);
            _ = self.blocks.swapRemove(i);
            return;
        };
        @panic("dmaFree of memory that is not allocated");
    }

    /// What a bus master sees at an address. Panics on an address nobody allocated, which is
    /// how a use after free or an overrun shows itself.
    pub fn at(self: *Platform, phys: u64, len: usize) []u8 {
        for (self.blocks.items) |b| {
            if (phys >= b.phys and phys + len <= b.phys + b.bytes.len) return b.bytes[@intCast(phys - b.phys)..][0..len];
        }
        std.debug.panic("DMA outside allocated memory: 0x{x}, {d} bytes", .{ phys, len });
    }

    fn nowNs(ctx: *anyopaque) u64 {
        const self: *Platform = @ptrCast(@alignCast(ctx));
        self.now += self.reading_takes;
        return self.now;
    }

    fn relax(ctx: *anyopaque) void {
        const self: *Platform = @ptrCast(@alignCast(ctx));
        self.now += 100_000;
        self.waited += 100_000;
    }

    fn cutOff(ctx: *anyopaque) void {
        const self: *Platform = @ptrCast(@alignCast(ctx));
        self.cut_off += 1;
    }
};

pub const max_ports = 8;

pub const RootPort = struct {
    device: ?sim.Device = null,
    enabled: bool = false,
    changed: hcd.Change = .{},
    /// Resets here never end.
    stuck: bool = false,
    resets: usize = 0,
};

pub const Controller = struct {
    gpa: std.mem.Allocator,
    platform: *Platform,
    ports: [max_ports + 1]RootPort = @splat(.{}),
    slots: [256]Slot = @splat(.{}),
    queue: std.ArrayList(*hcd.Transfer) = .empty,
    events: std.ArrayList(hcd.Event) = .empty,
    /// Opens that fail before one works.
    failing_opens: usize = 0,
    /// Resets that end with the port disabled.
    failing_resets: usize = 0,
    /// Times `restartEndpoints` is refused as busy.
    busy_restarts: usize = 0,
    restarts: usize = 0,
    is_dead: bool = false,
    restart_fails: bool = false,
    /// Order of requests on the wire, for the tests that check it.
    log: std.ArrayList(hcd.Setup) = .empty,

    const Slot = struct {
        open: bool = false,
        params: hcd.DeviceParams = undefined,
        max_packet0: u16 = 0,
        endpoints: u32 = 0,
        hub: ?hcd.HubInfo = null,
    };

    pub fn deinit(self: *Controller) void {
        self.queue.deinit(self.gpa);
        self.events.deinit(self.gpa);
        self.log.deinit(self.gpa);
    }

    pub fn plug(self: *Controller, port: u8, device: ?sim.Device) void {
        const p = &self.ports[port];
        p.device = device;
        p.enabled = if (device) |d| d.speed.isSuper() else false;
        p.changed.connect = true;
        self.push(.{ .port = port });
    }

    pub fn die(self: *Controller) void {
        self.is_dead = true;
        while (self.queue.pop()) |t| self.end(t, .gone);
        self.push(.dead);
    }

    fn push(self: *Controller, e: hcd.Event) void {
        self.events.append(self.gpa, e) catch @panic("oom");
    }

    fn end(self: *Controller, t: *hcd.Transfer, status: hcd.Status) void {
        t.status = status;
        self.push(.{ .transfer = t });
    }

    pub fn controller(self: *Controller) hcd.Controller {
        return .{ .ctx = self, .vtable = &.{
            .portCount = portCount,
            .portStatus = portStatus,
            .portAck = portAck,
            .portReset = portReset,
            .portDisable = portDisable,
            .open = open,
            .setMaxPacket0 = setMaxPacket0,
            .configure = configure,
            .setHubInfo = setHubInfo,
            .restartEndpoints = restartEndpoints,
            .close = close,
            .submit = submit,
            .poll = poll,
            .nextEvent = nextEvent,
            .deadline = deadline,
            .restart = restart,
        } };
    }

    fn me(ctx: *anyopaque) *Controller {
        return @ptrCast(@alignCast(ctx));
    }

    fn portCount(_: *anyopaque) u8 {
        return max_ports;
    }

    fn portStatus(ctx: *anyopaque, n: u8) hcd.PortStatus {
        const p = &me(ctx).ports[n];
        return .{
            .connected = p.device != null,
            .enabled = p.enabled,
            .powered = true,
            .speed = if (p.device) |d| d.speed else .full,
            .superspeed_port = if (p.device) |d| d.speed.isSuper() else false,
            .changed = p.changed,
        };
    }

    fn portAck(ctx: *anyopaque, n: u8, c: hcd.Change) void {
        const p = &me(ctx).ports[n];
        p.changed = @bitCast(@as(u8, @bitCast(p.changed)) & ~@as(u8, @bitCast(c)));
    }

    fn portDisable(ctx: *anyopaque, n: u8) void {
        me(ctx).ports[n].enabled = false;
    }

    fn portReset(ctx: *anyopaque, n: u8) void {
        const self = me(ctx);
        const p = &self.ports[n];
        p.resets += 1;
        if (p.stuck) return;
        p.changed.reset = true;
        if (self.failing_resets > 0) {
            self.failing_resets -= 1;
            p.enabled = false;
        } else p.enabled = p.device != null;
        self.push(.{ .port = n });
    }

    fn find(self: *Controller, p: hcd.DeviceParams) ?sim.Device {
        const root = &self.ports[p.root_port];
        if (!root.enabled) return null;
        return (root.device orelse return null).follow(p.route);
    }

    fn open(ctx: *anyopaque, device: u8, p: hcd.DeviceParams) hcd.OpenError!void {
        const self = me(ctx);
        if (self.is_dead) return error.Gone;
        if (self.slots[device].open) return error.Invalid;
        var ok = self.find(p) != null;
        if (self.failing_opens > 0) {
            self.failing_opens -= 1;
            ok = false;
        }
        self.slots[device] = .{ .open = true, .params = p, .max_packet0 = p.max_packet0 };
        self.push(.{ .operation = .{ .device = device, .op = .open, .status = if (ok) .ok else .bus_error } });
    }

    fn setMaxPacket0(ctx: *anyopaque, device: u8, n: u16) hcd.OpenError!void {
        const self = me(ctx);
        self.slots[device].max_packet0 = n;
        self.push(.{ .operation = .{ .device = device, .op = .set_max_packet0, .status = .ok } });
    }

    fn configure(ctx: *anyopaque, device: u8, eps: []const hcd.EndpointConfig) hcd.OpenError!void {
        const self = me(ctx);
        for (eps) |e| {
            const bit = sim.Standard.halt(e.address);
            if (self.slots[device].endpoints & bit != 0) return error.Invalid;
            self.slots[device].endpoints |= bit;
        }
        self.push(.{ .operation = .{ .device = device, .op = .configure, .status = .ok } });
    }

    fn setHubInfo(ctx: *anyopaque, device: u8, info: hcd.HubInfo) hcd.OpenError!void {
        const self = me(ctx);
        self.slots[device].hub = info;
        self.push(.{ .operation = .{ .device = device, .op = .hub_info, .status = .ok } });
    }

    fn restartEndpoints(ctx: *anyopaque, device: u8, addresses: []const u8) hcd.OpenError!void {
        const self = me(ctx);
        for (self.queue.items) |t| if (t.device == device and t.setup == null) for (addresses) |a| if (a == t.endpoint) return error.Busy;
        if (self.busy_restarts > 0) {
            self.busy_restarts -= 1;
            return error.Busy;
        }
        self.restarts += 1;
        self.push(.{ .operation = .{ .device = device, .op = .restart_endpoints, .status = .ok } });
    }

    fn close(ctx: *anyopaque, device: u8) void {
        const self = me(ctx);
        std.debug.assert(self.slots[device].open);
        var i: usize = 0;
        while (i < self.queue.items.len) {
            if (self.queue.items[i].device == device) self.end(self.queue.orderedRemove(i), .gone) else i += 1;
        }
        self.slots[device] = .{};
        self.push(.{ .operation = .{ .device = device, .op = .close, .status = .ok } });
    }

    fn submit(ctx: *anyopaque, t: *hcd.Transfer) hcd.SubmitError!void {
        const self = me(ctx);
        if (self.is_dead) return error.Gone;
        const s = &self.slots[t.device];
        if (!s.open) return error.Invalid;
        if (t.setup) |setup| {
            if (setup.length != t.length) return error.Invalid;
            self.log.append(self.gpa, setup) catch @panic("oom");
        } else if (s.endpoints & sim.Standard.halt(t.endpoint) == 0) return error.Invalid;
        t.hc.deadline_ns = if (t.timeout_ms == 0) std.math.maxInt(u64) else self.platform.now + @as(u64, t.timeout_ms) * 1_000_000;
        self.queue.append(self.gpa, t) catch @panic("oom");
    }

    fn poll(ctx: *anyopaque) void {
        const self = me(ctx);
        var i: usize = 0;
        while (i < self.queue.items.len) {
            const t = self.queue.items[i];
            // One after the other on an endpoint, as on the wire.
            const waits = for (self.queue.items[0..i]) |before| {
                if (before.device == t.device and before.endpoint == t.endpoint and (before.setup == null) == (t.setup == null)) break true;
            } else false;
            if (waits) {
                i += 1;
                continue;
            }
            const status = self.run(t) orelse {
                i += 1;
                continue;
            };
            _ = self.queue.orderedRemove(i);
            self.end(t, status);
        }
    }

    fn run(self: *Controller, t: *hcd.Transfer) ?hcd.Status {
        const device = self.find(self.slots[t.device].params) orelse return .bus_error;
        const data = if (t.length > 0) self.platform.at(t.buffer, t.length) else @as([]u8, &.{});
        const reply = if (t.setup) |s| device.control(s, data) else if (t.isIn()) device.in(t.endpoint, data) else device.out(t.endpoint, data);
        switch (reply) {
            .ok => |n| {
                std.debug.assert(n <= t.length);
                t.actual = @intCast(n);
                return .ok;
            },
            .nak => return if (self.platform.now >= t.hc.deadline_ns) .timed_out else null,
            .stall => return .stalled,
            .err => return .bus_error,
            .babble => return .babble,
        }
    }

    fn nextEvent(ctx: *anyopaque) ?hcd.Event {
        const self = me(ctx);
        if (self.events.items.len == 0) return null;
        return self.events.orderedRemove(0);
    }

    fn deadline(ctx: *anyopaque) ?u64 {
        var first: ?u64 = null;
        for (me(ctx).queue.items) |t| if (t.timeout_ms != 0) {
            first = @min(first orelse t.hc.deadline_ns, t.hc.deadline_ns);
        };
        return first;
    }

    fn restart(ctx: *anyopaque) error{Failed}!void {
        const self = me(ctx);
        if (self.restart_fails) return error.Failed;
        self.is_dead = false;
        self.slots = @splat(.{});
        for (&self.ports) |*p| p.enabled = false;
    }
};
