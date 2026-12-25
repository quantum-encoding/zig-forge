//! The whole stack over the xHCI register model.

const std = @import("std");
const usb = @import("../root.zig");
const fake = @import("fake.zig");
const bench = @import("bench.zig");
const Model = @import("xhci_model.zig").Model;
const gpa = std.testing.allocator;

pub const Bench = struct {
    platform: fake.Platform = .{ .gpa = gpa },
    model: Model = undefined,
    xhci: usb.xhci.Controller = undefined,
    log: bench.Log = .{},
    host: usb.Host = undefined,

    pub fn init(self: *Bench, setup: *const fn (*Model) void) !void {
        self.* = .{};
        self.model = .{ .platform = &self.platform };
        setup(&self.model);
        errdefer self.platform.deinit();
        self.xhci = try .init(gpa, self.platform.platform(), self.model.mmio(), .{});
        errdefer self.xhci.deinit();
        self.host = try .init(gpa, self.platform.platform(), self.xhci.controller(), self.log.sink(), .{});
    }

    pub fn deinit(self: *Bench) void {
        self.xhci.deinit();
        self.host.deinit();
        self.log.deinit();
        std.debug.assert(self.platform.blocks.items.len == 0);
        self.platform.deinit();
    }

    pub fn run(self: *Bench, ms: u64) void {
        for (0..ms) |_| {
            _ = self.host.poll();
            self.model.tick();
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

    /// DMA blocks with nothing plugged in.
    pub fn idleBlocks(self: *Bench) usize {
        return 6 + self.model.scratchpads;
    }
};

pub fn plain(_: *Model) void {}
