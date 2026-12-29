//! The HID class driver (HID 1.11 §7): one instance per interface. Reads the report descriptor,
//! then keeps one interrupt transfer waiting and feeds what arrives to `input.Decoder`.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const hcd = @import("hcd.zig");
const platform = @import("platform.zig");
const request = @import("request.zig");
const report = @import("hid_report.zig");
const input = @import("input.zig");
const Host = @import("host.zig").Host;
const Bind = @import("enumeration.zig").Bind;

const ms = platform.ns_per_ms;
/// HID descriptors run to a few hundred bytes; the kernel's limit is 4096 too.
const max_descriptor = 4096;
/// The longest input report read. Longer ones belong to devices this driver has no use for.
const max_input = 1024;
const control_timeout_ms = 1000;
/// Input errors in a row before the device is reset.
const max_errors = 6;

pub const Hid = struct {
    state: State = .free,
    device: u8 = 0,
    interface: descriptor.Interface = undefined,
    endpoint: u8 = 0,
    report_length: u16 = 0,
    index: u8 = 0,
    parsed: ?report.Descriptor = null,
    boot: bool = false,
    announced: bool = false,
    decoder: input.Decoder = .{},
    attempts: u8 = 0,
    errors: u8 = 0,
    max_packet: u16 = 8,
    /// For who looks after a device that seems to do nothing: input reports that came,
    /// transfers that failed, and how the last of those did.
    received: u32 = 0,
    failed: u32 = 0,
    last_failure: hcd.Status = .ok,
    retry_at: u64 = 0,
    /// LEDs asked for and not yet sent.
    leds: ?input.Leds = null,

    control: hcd.Transfer = .{},
    in: hcd.Transfer = .{},
    /// 0..4096 control data (the report descriptor, later LED reports), then the input report.
    dma: ?platform.Dma = null,

    pub const State = enum {
        free,
        report_descriptor,
        protocol,
        idle_rate,
        running,
        leds,
        /// An input transfer failed; waiting a moment before clearing the endpoint.
        backing_off,
        clear_halt,
        /// Nothing here worth listening to.
        unused,
        stopped,
    };

    pub fn start(self: *Hid, host: *Host, index: u8, device: u8, b: Bind) error{OutOfDma}!void {
        const dma = try host.platform.dmaAlloc(max_descriptor + max_input, 4096);
        self.* = .{
            .state = .report_descriptor,
            .device = device,
            .interface = b.interface,
            .endpoint = b.in.address,
            .report_length = b.report_length,
            .max_packet = @max(b.in.maxPacket(), 1),
            .index = index,
            .dma = dma,
            .decoder = .{ .source = index },
        };
        self.control = .{ .device = device, .owner = .{ .hid_control = index } };
        self.in = .{ .device = device, .endpoint = b.in.address, .owner = .{ .hid_input = index } };
        if (b.report_length == 0 or b.report_length > max_descriptor) return self.useBoot(host);
        self.getReportDescriptor(host);
    }

    fn getReportDescriptor(self: *Hid, host: *Host) void {
        self.send(host, request.getInterfaceDescriptor(descriptor.Type.hid_report, self.interface.number, self.report_length));
    }

    pub fn stop(self: *Hid, host: *Host) void {
        self.state = .stopped;
        self.decoder.releaseAll(self.sink(host));
    }

    pub fn release(self: *Hid, host: *Host) void {
        if (self.parsed) |*p| p.deinit(host.gpa);
        if (self.dma) |d| host.platform.dmaFree(d);
        self.* = .{};
    }

    fn sink(_: *Hid, host: *Host) input.Sink {
        const S = struct {
            fn call(ctx: *anyopaque, event: input.Event) void {
                const h: *Host = @ptrCast(@alignCast(ctx));
                switch (event) {
                    .key => |k| h.emit(.{ .key = k }),
                    .pointer => |p| h.emit(.{ .pointer = p }),
                }
            }
        };
        return .{ .ctx = host, .call = S.call };
    }

    fn send(self: *Hid, host: *Host, setup: hcd.Setup) void {
        self.control.setup = setup;
        self.control.length = setup.length;
        self.control.buffer = self.dma.?.phys;
        self.control.timeout_ms = control_timeout_ms;
        host.submit(&self.control) catch self.fail(host);
    }

    fn fail(self: *Hid, host: *Host) void {
        host.deviceFailed(self.device);
    }

    /// The device's own descriptor is no use. A boot device can still be told to speak the
    /// fixed boot format; anything else is left alone.
    fn useBoot(self: *Hid, host: *Host) void {
        const fixed: []const u8 = if (self.interface.subclass != 1) return self.giveUp() else switch (self.interface.protocol) {
            1 => &report.boot_keyboard,
            2 => &report.boot_mouse,
            else => return self.giveUp(),
        };
        if (self.parsed) |*p| p.deinit(host.gpa);
        self.parsed = report.parse(host.gpa, fixed) catch null;
        if (self.parsed == null) return self.giveUp();
        self.boot = true;
        self.setProtocol(host);
    }

    fn giveUp(self: *Hid) void {
        self.state = .unused;
    }

    fn setProtocol(self: *Hid, host: *Host) void {
        if (self.interface.subclass == 1) {
            self.state = .protocol;
            self.send(host, request.setProtocol(self.interface.number, if (self.boot) 0 else 1));
        } else self.setIdle(host);
    }

    fn setIdle(self: *Hid, host: *Host) void {
        self.state = .idle_rate;
        self.send(host, request.setIdle(self.interface.number));
    }

    fn listen(self: *Hid, host: *Host) void {
        self.state = .running;
        const longest = self.parsed.?.longest(.input);
        if (longest == 0 or longest > max_input) return self.giveUp();
        self.in.buffer = self.dma.?.phys + max_descriptor;
        // Whole packets: a device that fills up its last one would be cut off as babbling.
        self.in.length = @min(std.mem.alignForwardAnyAlign(u32, longest, self.max_packet), max_input);
        host.submit(&self.in) catch return self.fail(host);
        if (self.announced) return;
        self.announced = true;
        const is = input.describe(&self.parsed.?);
        host.emit(.{ .input_added = .{ .source = self.index, .device = self.device, .keyboard = is.keyboard, .pointer = is.pointer } });
    }

    pub fn onControl(self: *Hid, host: *Host) void {
        const status = self.control.status;
        if (status == .gone) return;
        switch (self.state) {
            .report_descriptor => {
                if (status != .ok) {
                    self.attempts += 1;
                    if (self.attempts < 3) return self.getReportDescriptor(host);
                    return self.useBoot(host);
                }
                const bytes = self.dma.?.bytes[0..self.control.actual];
                self.parsed = report.parse(host.gpa, bytes) catch return self.useBoot(host);
                if (self.parsed.?.longest(.input) == 0) return self.useBoot(host);
                self.setProtocol(host);
            },
            // Many devices stall one or both; they then do what was asked for anyway.
            .protocol => self.setIdle(host),
            .idle_rate => self.listen(host),
            .leds => self.state = .running,
            .clear_halt => {
                if (status != .ok) return self.inputFailed(host);
                self.listen(host);
            },
            .free, .running, .backing_off, .unused, .stopped => {},
        }
    }

    pub fn onInput(self: *Hid, host: *Host) void {
        switch (self.in.status) {
            .gone, .pending => return,
            .ok => {},
            else => return self.inputFailed(host),
        }
        switch (self.state) {
            .running, .leds => {},
            else => return,
        }
        self.errors = 0;
        self.received +%= 1;
        const bytes = self.dma.?.bytes[max_descriptor..][0..@min(self.in.actual, max_input)];
        // The device cannot overwrite the report while it is read: the next transfer is
        // queued only after.
        self.decoder.feed(&self.parsed.?, bytes, self.sink(host));
        if (self.state == .stopped) return;
        host.submit(&self.in) catch self.fail(host);
    }

    fn inputFailed(self: *Hid, host: *Host) void {
        if (self.state == .stopped or self.state == .free) return;
        self.errors += 1;
        self.failed +%= 1;
        self.last_failure = if (self.state == .clear_halt) self.control.status else self.in.status;
        if (self.errors >= max_errors) return self.fail(host);
        self.retry_at = host.now + (@as(u64, 10) << @intCast(self.errors)) * ms;
        // A LED request may still be out; `tick` waits for it.
        self.state = .backing_off;
    }

    pub fn setLeds(self: *Hid, leds: input.Leds) void {
        if (self.state != .free and self.state != .stopped) self.leds = leds;
    }

    pub fn tick(self: *Hid, host: *Host) void {
        if (self.control.busy) return;
        if (self.state == .backing_off and host.now >= self.retry_at) {
            self.state = .clear_halt;
            return self.send(host, request.clearEndpointHalt(self.endpoint));
        }
        if (self.state != .running) return;
        const leds = self.leds orelse return;
        self.leds = null;
        const out = input.ledReport(&self.parsed.?, leds, self.dma.?.bytes[0..64]) orelse return;
        self.state = .leds;
        self.send(host, request.setOutputReport(self.interface.number, out.id, @intCast(out.bytes.len)));
    }

    pub fn timed(self: *const Hid) bool {
        return self.state == .backing_off or (self.leds != null and self.state == .running);
    }
};
