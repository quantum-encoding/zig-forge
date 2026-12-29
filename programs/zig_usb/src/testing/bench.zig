//! A host over the scripted controller, with every event it emits written down.

const std = @import("std");
const usb = @import("../root.zig");
const fake = @import("fake.zig");
const sim = @import("sim.zig");
const gpa = std.testing.allocator;

pub const keyboard_report = usb.hid_report.boot_keyboard;
pub const mouse_report = usb.hid_report.boot_mouse;

pub const keyboard_device = sim.deviceDescriptor(0x110, 0, 8, 0x413c, 0x2107, 2);
pub const keyboard_config = hidConfig(1, 1, keyboard_report.len, 8);
pub const mouse_device = sim.deviceDescriptor(0x110, 0, 8, 0x093a, 0x2510, 0);
pub const mouse_config = hidConfig(1, 2, mouse_report.len, 8);
pub const hub_device = sim.deviceDescriptor(0x200, 9, 64, 0x05e3, 0x0608, 0);
pub const hub_config = [_]u8{ 9, 2, 25, 0, 1, 1, 0, 0xe0, 50, 9, 4, 0, 0, 1, 9, 0, 0, 0, 7, 5, 0x81, 3, 1, 0, 12 };
pub const hub_ss_device = sim.deviceDescriptor(0x300, 9, 9, 0x174c, 0x3074, 0);
pub const hub_ss_config = [_]u8{ 9, 2, 31, 0, 1, 1, 0, 0xe0, 0, 9, 4, 0, 0, 1, 9, 0, 0, 0, 7, 5, 0x81, 0x13, 2, 0, 8, 6, 0x30, 0, 0, 2, 0 };
pub const disk_device = sim.deviceDescriptor(0x200, 0, 64, 0x0951, 0x1666, 1);
pub const disk_config = [_]u8{ 9, 2, 32, 0, 1, 1, 0, 0x80, 100, 9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0 };
pub const disk_ss_device = sim.deviceDescriptor(0x300, 0, 9, 0x0951, 0x1666, 0);
pub const disk_ss_config = [_]u8{ 9, 2, 44, 0, 1, 1, 0, 0x80, 100, 9, 4, 0, 0, 2, 8, 6, 0x50, 0, 7, 5, 0x81, 2, 0, 4, 0, 6, 0x30, 15, 0, 0, 0, 7, 5, 0x02, 2, 0, 4, 0, 6, 0x30, 15, 0, 0, 0 };
pub const languages = [_]u8{ 4, 3, 9, 4 };

pub fn hidConfig(subclass: u8, protocol: u8, report_length: u16, max_packet: u8) [34]u8 {
    return .{
        9, 2,    34,   0, 1,          1, 0,        0xa0,                     50,
        9, 4,    0,    0, 1,          3, subclass, protocol,                 0,
        9, 0x21, 0x10, 1, 0,          1, 0x22,     @truncate(report_length), @intCast(report_length >> 8),
        7, 5,    0x81, 3, max_packet, 0, 10,
    };
}

pub fn keyboard() sim.Hid {
    return .{ .std_ = .{ .device = &keyboard_device, .configurations = &.{&keyboard_config}, .strings = &.{ &languages, "Dell", "Quiet Key" }, .report = &keyboard_report } };
}

pub fn mouse() sim.Hid {
    return .{ .std_ = .{ .device = &mouse_device, .configurations = &.{&mouse_config}, .report = &mouse_report } };
}

pub fn hub() sim.Hub {
    return .{ .std_ = .{ .device = &hub_device, .configurations = &.{&hub_config} } };
}

pub fn superHub() sim.Hub {
    return .{ .std_ = .{ .device = &hub_ss_device, .configurations = &.{&hub_ss_config} }, .speed = .super };
}

pub fn disk(bytes: []u8) sim.Disk {
    return .{ .std_ = .{ .device = &disk_device, .configurations = &.{&disk_config}, .strings = &.{ &languages, "DataTraveler" } }, .bytes = bytes };
}

/// Text log of events, one a line.
pub const Log = struct {
    text: std.ArrayList(u8) = .empty,
    disks: [64]?usb.storage.DiskInfo = @splat(null),
    last_key_source: u8 = 0,
    inputs: [16]?usb.input.Info = @splat(null),
    /// Every frame that came, with its length before it.
    frames: std.ArrayList(u8) = .empty,
    frame_count: usize = 0,

    pub fn sink(self: *Log) usb.Sink {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, e: usb.Event) void {
        const self: *Log = @ptrCast(@alignCast(ctx));
        self.write(e) catch @panic("oom");
    }

    fn write(self: *Log, e: usb.Event) !void {
        switch (e) {
            .attached => |d| try self.text.print(gpa, "+ {x:0>4}:{x:0>4} port {d} route {x} {t}{s}{s}{s}\n", .{ d.vendor, d.product, d.root_port, d.route, d.speed, if (d.name.len > 0) " " else "", d.name, if (d.driven) "" else " (no driver)" }),
            .detached => try self.text.print(gpa, "-\n", .{}),
            .refused => |r| try self.text.print(gpa, "refused port {d} route {x}: {t}\n", .{ r.root_port, r.route, r.why }),
            .input_added => |i| {
                self.inputs[i.source] = i;
            },
            .key => |k| {
                self.last_key_source = k.source;
                try self.text.print(gpa, "key {x} {s}\n", .{ k.usage, if (k.down) "down" else "up" });
            },
            .pointer => |p| if (p.absolute) |a| {
                try self.text.print(gpa, "at {d},{d} of {d},{d} buttons {x} wheel {d}\n", .{ a.x, a.y, a.max_x, a.max_y, p.buttons, p.wheel });
            } else try self.text.print(gpa, "move {d},{d} buttons {x} wheel {d}\n", .{ p.dx, p.dy, p.buttons, p.wheel }),
            .disk_added => |d| {
                self.disks[d.disk] = d;
                try self.text.print(gpa, "disk {d}: {d} x {d}{s} {s}\n", .{ d.disk, d.blocks, d.block_size, if (d.write_protected) " ro" else "", d.product[0..d.product_len] });
            },
            .disk_removed => |d| {
                self.disks[d.disk] = null;
                try self.text.print(gpa, "disk {d} gone\n", .{d.disk});
            },
            .network_added => |n| try self.text.print(gpa, "card {d} {x}\n", .{ n.card, n.address }),
            .network_frame => |f| {
                try self.frames.appendSlice(gpa, &std.mem.toBytes(@as(u32, @intCast(f.bytes.len))));
                try self.frames.appendSlice(gpa, f.bytes);
                self.frame_count += 1;
            },
            .network_link => |l| try self.text.print(gpa, "link {s} {d} {d}\n", .{ if (l.up) "up" else "down", l.down, l.upwards }),
            .network_ready => try self.text.print(gpa, "room\n", .{}),
            .network_removed => |n| try self.text.print(gpa, "card {d} gone\n", .{n.card}),
            .controller_restarted => try self.text.print(gpa, "restarted\n", .{}),
            .controller_failed => try self.text.print(gpa, "failed\n", .{}),
        }
    }

    /// What was logged since the last call.
    pub fn expect(self: *Log, expected: []const u8) !void {
        try std.testing.expectEqualStrings(expected, self.text.items);
        self.text.clearRetainingCapacity();
    }

    pub fn deinit(self: *Log) void {
        self.text.deinit(gpa);
        self.frames.deinit(gpa);
    }
};

pub const Bench = struct {
    platform: fake.Platform = .{ .gpa = gpa },
    hc: fake.Controller = undefined,
    log: Log = .{},
    host: usb.Host = undefined,

    pub fn init(self: *Bench, options: usb.Options) !void {
        self.* = .{};
        self.hc = .{ .gpa = gpa, .platform = &self.platform };
        self.host = try .init(gpa, self.platform.platform(), self.hc.controller(), self.log.sink(), options);
    }

    pub fn deinit(self: *Bench) void {
        self.host.deinit();
        self.hc.deinit();
        self.log.deinit();
        std.debug.assert(self.platform.blocks.items.len == 0);
        self.platform.deinit();
    }

    pub fn run(self: *Bench, ms: u64) void {
        for (0..ms) |_| {
            _ = self.host.poll();
            self.platform.now += 1_000_000;
        }
    }

    pub fn dma(self: *Bench, len: usize) !usb.Dma {
        return self.platform.platform().dmaAlloc(len, 4096);
    }

    pub fn wait(self: *Bench, r: *const usb.DiskRequest) !usb.storage.Result {
        for (0..200_000) |_| {
            if (r.result != .pending) return r.result;
            self.run(1);
        }
        return error.TestTimeout;
    }
};
