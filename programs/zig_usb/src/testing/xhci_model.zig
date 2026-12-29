//! An xHCI controller as seen from its registers and memory, enough of one to run the driver
//! against simulated devices and to go wrong in ways real hardware does and QEMU does not:
//! commands that hang, endpoints that halt, late events, internal errors.
//!
//! It is strict. Every address the driver hands over must lie in DMA memory the test platform
//! has allocated, contexts must be well formed, and a TRB is only looked at once its cycle bit
//! says so. It was written from the specification's side of the interface, but by the same
//! author as the driver; QEMU (`zig build qemu`) is the independent check.

const std = @import("std");
const usb = @import("../root.zig");
const sim = @import("sim.zig");
const fake = @import("fake.zig");

const op = 0x40;
const runtime = 0x1000;
const doorbell = 0x2000;
const legacy = 0x500; // extended capabilities, after PORTSC
pub const port_count = 8;
pub const slot_count = 16;

const Endpoint = struct {
    dequeue: u64 = 0,
    cycle: u32 = 0,
    /// 0 disabled, 1 running, 2 halted, 3 stopped, 4 error; mirrored in the output context.
    state: u3 = 0,
    active: bool = false,
};

const Slot = struct {
    enabled: bool = false,
    context: u64 = 0,
    root_port: u8 = 0,
    route: u20 = 0,
    addressed: bool = false,
    addressed_at: u64 = 0,
    endpoints: [32]Endpoint = @splat(.{}),
};

const Port = struct {
    device: ?sim.Device = null,
    sc: u32 = 1 << 9,
    reset_done_at: u64 = 0,
    /// The end of the last reset.
    reset_at: u64 = 0,
};

pub const Model = struct {
    platform: *fake.Platform,
    cmd: u32 = 0,
    halted: bool = true,
    system_error: bool = false,
    internal_error: bool = false,
    event_pending: bool = false,
    gone: bool = false,
    crcr: u64 = 0,
    command_at: u64 = 0,
    command_cycle: u32 = 1,
    command_running: bool = false,
    dcbaap: u64 = 0,
    config: u32 = 0,
    iman: u32 = 0,
    erstba: u64 = 0,
    erdp: u64 = 0,
    event_at: u32 = 0,
    event_cycle: u32 = 1,
    ports: [port_count + 1]Port = @splat(.{}),
    slots: [slot_count + 1]Slot = @splat(.{}),
    /// Context size 64, to prove the driver reads HCCPARAMS1.
    big_contexts: bool = false,
    /// Its addresses have 32 bits.
    narrow: bool = false,
    scratchpads: u32 = 3,
    bios_owned: bool = true,
    /// USB 3 ports, from this number up.
    first_super_port: u8 = 5,

    /// This many commands are taken and never finished.
    hang_commands: usize = 0,
    /// Command Abort is ignored too.
    hang_abort: bool = false,
    /// Send the second event of §4.10.1.1 after a short packet.
    double_short_event: bool = true,
    /// Fail Address Device this often.
    failing_address: usize = 0,
    /// The next commands complete with this code instead.
    refuse_kind: u6 = 0,
    refuse_code: u8 = 0,
    never_ready: bool = false,
    /// The next doorbells of endpoints other than 0 are not heard.
    lose_rings: usize = 0,
    /// Compliance is entered only when software asks for it (CTC).
    guarded: bool = false,

    commands_seen: [64]usize = @splat(0),
    resets: usize = 0,
    interrupts: usize = 0,
    command_hung: bool = false,

    pub fn mmio(self: *Model) usb.Mmio {
        return .{ .ctx = self, .len = 0x4000, .read32Fn = read, .write32Fn = write };
    }

    pub fn plug(self: *Model, n: u8, device: ?sim.Device) void {
        const p = &self.ports[n];
        p.device = device;
        p.sc &= ~@as(u32, 0x3c03 | 15 << 5);
        if (device) |d| {
            p.sc |= 1 | @as(u32, switch (d.speed) {
                .full => 1,
                .low => 2,
                .high => 3,
                .super => 4,
                .super_plus => 5,
            }) << 10;
            if (d.speed.isSuper()) p.sc |= 2;
        }
        self.portChange(n, 1 << 17);
    }

    pub const Link = enum(u4) { inactive = 6, compliance = 10 };

    /// The SuperSpeed link of what is plugged in at `n` fails, or never comes up (§4.19.1.2,
    /// figure 4-27): nothing is connected by the port's word. Compliance is not even told.
    pub fn breakLink(self: *Model, n: u8, device: sim.Device, link: Link) void {
        const p = &self.ports[n];
        p.device = device;
        const was = p.sc & 1;
        p.sc = p.sc & 0x00fe0000 | 1 << 9 | @as(u32, @intFromEnum(link)) << 5 | was << 17;
        if (link == .inactive) self.portChange(n, 1 << 22);
    }

    fn portChange(self: *Model, n: u8, bits: u32) void {
        self.ports[n].sc |= bits;
        if (!self.halted) self.event(.{ .parameter = @as(u64, n) << 24, .status = 1 << 24, .control = 34 << 10 });
    }

    // ---- registers ----

    fn read(ctx: *anyopaque, offset: usize) u32 {
        const self: *Model = @ptrCast(@alignCast(ctx));
        std.debug.assert(offset % 4 == 0 and offset < 0x4000);
        if (self.gone) return 0xffffffff;
        return switch (offset) {
            0x00 => 0x0110_0000 | op,
            0x04 => slot_count | 1 << 8 | port_count << 24,
            0x08 => 0xf0 | (self.scratchpads & 31) << 27 | (self.scratchpads >> 5) << 21,
            0x10 => @intFromBool(!self.narrow) | (if (self.big_contexts) @as(u32, 4) else 0) | legacy / 4 << 16,
            0x14 => doorbell,
            0x18 => runtime,
            0x1c => @as(u32, @intFromBool(self.guarded)) << 3,
            op + 0x00 => self.cmd,
            op + 0x04 => @as(u32, @intFromBool(self.halted)) | @as(u32, @intFromBool(self.system_error)) << 2 |
                @as(u32, @intFromBool(self.event_pending)) << 3 | @as(u32, @intFromBool(self.never_ready)) << 11 |
                @as(u32, @intFromBool(self.internal_error)) << 12,
            op + 0x08 => 1,
            op + 0x18 => @as(u32, @intFromBool(self.command_running)) << 3,
            op + 0x38 => self.config,
            runtime + 0x20 => self.iman,
            legacy => 1 | 2 << 8 | (if (self.bios_owned) @as(u32, 1 << 16) else 0),
            legacy + 4 => 0xe000_e000,
            legacy + 8 => 2 | 4 << 8 | 2 << 24, // USB 2
            legacy + 12 => 0x20425355,
            legacy + 16 => 1 | @as(u32, self.first_super_port - 1) << 8,
            legacy + 24 => 2 | 3 << 24, // USB 3
            legacy + 28 => 0x20425355,
            legacy + 32 => self.first_super_port | @as(u32, port_count + 1 - self.first_super_port) << 8,
            else => if (offset >= op + 0x400 and offset < op + 0x400 + port_count * 16 and offset % 16 == 0)
                self.ports[(offset - op - 0x400) / 16 + 1].sc
            else
                0,
        };
    }

    fn low(v: *u64, x: u32) void {
        v.* = v.* & 0xffffffff_00000000 | x;
    }
    fn high(v: *u64, x: u32) void {
        v.* = v.* & 0xffffffff | @as(u64, x) << 32;
    }

    fn write(ctx: *anyopaque, offset: usize, v: u32) void {
        const self: *Model = @ptrCast(@alignCast(ctx));
        std.debug.assert(offset % 4 == 0 and offset < 0x4000);
        if (self.gone) return;
        switch (offset) {
            op + 0x00 => {
                if (v & 2 != 0) return self.reset();
                self.cmd = v;
                self.halted = v & 1 == 0;
                if (!self.halted) {
                    std.debug.assert(self.dcbaap != 0 and self.erstba != 0 and self.config != 0);
                }
            },
            op + 0x04 => if (v & 8 != 0) {
                self.event_pending = false;
            },
            op + 0x18 => low(&self.crcr, v),
            op + 0x1c => {
                high(&self.crcr, v);
                if (self.command_running) {
                    if (self.crcr & 6 != 0 and !self.hang_abort) self.stopCommands();
                } else {
                    self.command_at = self.crcr & ~@as(u64, 63);
                    self.command_cycle = @truncate(self.crcr & 1);
                }
            },
            op + 0x30 => low(&self.dcbaap, v),
            op + 0x34 => {
                high(&self.dcbaap, v);
                _ = self.platform.at(self.dcbaap, 2048);
            },
            op + 0x38 => self.config = v,
            runtime + 0x20 => self.iman = (v & 2) | (self.iman & ~v & 1),
            runtime + 0x30 => low(&self.erstba, v),
            runtime + 0x34 => {
                high(&self.erstba, v);
                self.event_at = 0;
                self.event_cycle = 1;
            },
            runtime + 0x38 => low(&self.erdp, v & ~@as(u32, 15)),
            runtime + 0x3c => high(&self.erdp, v),
            legacy => if (v & 1 << 24 != 0) {
                self.bios_owned = false;
            },
            else => {
                if (offset >= doorbell and offset < doorbell + 1024) return self.ring((offset - doorbell) / 4, v);
                if (offset >= op + 0x400 and offset < op + 0x400 + port_count * 16 and offset % 16 == 0)
                    return self.writePort(@intCast((offset - op - 0x400) / 16 + 1), v);
            },
        }
    }

    fn reset(self: *Model) void {
        self.resets += 1;
        self.cmd = 0;
        self.halted = true;
        self.system_error = false;
        self.internal_error = false;
        self.event_pending = false;
        self.command_running = false;
        self.dcbaap = 0;
        self.erstba = 0;
        self.config = 0;
        self.slots = @splat(.{});
        for (self.ports[1..], 1..) |*p, n| {
            p.sc = 1 << 9;
            if (p.device) |d| self.plug(@intCast(n), d);
        }
    }

    fn writePort(self: *Model, n: u8, v: u32) void {
        const p = &self.ports[n];
        p.sc &= ~(v & 0x00fe0000); // change bits are write 1 to clear
        if (v & 2 != 0) p.sc &= ~@as(u32, 2); // writing 1 disables the port
        const broken = p.sc >> 5 & 15 != 0;
        if (broken and v & 1 << 31 == 0) return;
        if (v & (1 << 4 | 1 << 31) != 0 and p.device != null) {
            p.sc = p.sc & ~@as(u32, 2) | 1 << 4;
            p.reset_done_at = self.platform.now + 12_000_000;
        }
    }

    // ---- events ----

    fn event(self: *Model, trb: usb.xhci.Trb) void {
        const table = self.platform.at(self.erstba, 16);
        const base = std.mem.readInt(u64, table[0..8], .little);
        const size = std.mem.readInt(u32, table[8..12], .little);
        const at = base + @as(u64, self.event_at) * 16;
        const next = (self.event_at + 1) % size;
        if (base + @as(u64, next) * 16 == self.erdp) @panic("the driver let the event ring fill up");
        self.writeTrb(at, trb, self.event_cycle);
        self.event_at = next;
        if (next == 0) self.event_cycle ^= 1;
        self.event_pending = true;
        if (self.iman & 2 != 0 and self.cmd & 4 != 0) {
            self.iman |= 1;
            self.interrupts += 1;
        }
    }

    fn writeTrb(self: *Model, at: u64, t: usb.xhci.Trb, cycle: u32) void {
        const b = self.platform.at(at, 16);
        std.mem.writeInt(u64, b[0..8], t.parameter, .little);
        std.mem.writeInt(u32, b[8..12], t.status, .little);
        std.mem.writeInt(u32, b[12..16], t.control | cycle, .little);
    }

    fn readTrb(self: *Model, at: u64) usb.xhci.Trb {
        const b = self.platform.at(at, 16);
        return .{
            .parameter = std.mem.readInt(u64, b[0..8], .little),
            .status = std.mem.readInt(u32, b[8..12], .little),
            .control = std.mem.readInt(u32, b[12..16], .little),
        };
    }

    // ---- commands ----

    fn commandEvent(self: *Model, at: u64, code: u8, slot: u8) void {
        self.event(.{ .parameter = at, .status = @as(u32, code) << 24, .control = 33 << 10 | @as(u32, slot) << 24 });
    }

    /// Command Abort (§4.6.1.2): the command in progress ends as aborted, then the ring stops.
    fn stopCommands(self: *Model) void {
        const t = self.readTrb(self.command_at);
        if (t.control & 1 == self.command_cycle) {
            self.commandEvent(self.command_at, 25, 0);
            self.command_at += 16;
        }
        self.command_running = false;
        self.commandEvent(self.command_at, 24, 0);
    }

    fn runCommands(self: *Model) void {
        while (self.command_running) {
            const t = self.readTrb(self.command_at);
            if (t.control & 1 != self.command_cycle) return;
            if (t.kind() == 6) {
                self.command_at = t.parameter;
                if (t.control & 2 != 0) self.command_cycle ^= 1;
                continue;
            }
            if (self.hang_commands > 0) {
                self.hang_commands -= 1;
                self.command_hung = true;
            }
            if (self.command_hung) return;
            self.commands_seen[t.kind()] += 1;
            var slot: u8 = @truncate(t.control >> 24);
            var code = self.command(t, &slot);
            if (self.refuse_kind == t.kind() and self.refuse_code != 0) {
                code = self.refuse_code;
                self.refuse_code = 0;
            }
            self.commandEvent(self.command_at, code, slot);
            self.command_at += 16;
        }
    }

    fn context(self: *Model, base: u64, index: usize) *align(1) [8]u32 {
        const size: usize = if (self.big_contexts) 64 else 32;
        return @ptrCast(self.platform.at(base + index * size, 32).ptr);
    }

    pub fn setState(self: *Model, slot: u8, dci: usize, state: u3) void {
        self.slots[slot].endpoints[dci].state = state;
        const c = self.context(self.slots[slot].context, dci);
        c[0] = c[0] & ~@as(u32, 7) | state;
    }

    fn loadEndpoint(self: *Model, slot: u8, input: u64, dci: usize) void {
        const in = self.context(input, dci + 1);
        self.context(self.slots[slot].context, dci).* = in.*;
        const dequeue = @as(u64, in[3]) << 32 | in[2];
        const kind = in[1] >> 3 & 7;
        std.debug.assert(in[1] >> 16 != 0); // a packet size
        std.debug.assert(in[4] & 0xffff != 0); // an average TRB length (§4.14.1.1)
        std.debug.assert(if (dci == 1) kind == 4 else (kind == 2 or kind == 3) == (dci % 2 == 0));
        self.slots[slot].endpoints[dci] = .{ .dequeue = dequeue & ~@as(u64, 15), .cycle = @truncate(dequeue & 1) };
        self.setState(slot, dci, 1);
    }

    fn command(self: *Model, t: usb.xhci.Trb, slot: *u8) u8 {
        if (t.kind() == 9) {
            for (self.slots[1..], 1..) |*s, i| if (!s.enabled) {
                s.* = .{ .enabled = true };
                slot.* = @intCast(i);
                return 1;
            };
            return 9;
        }
        if (slot.* == 0 or slot.* > slot_count or !self.slots[slot.*].enabled) return 11;
        const s = &self.slots[slot.*];
        const dci = t.control >> 16 & 31;
        switch (t.kind()) {
            10 => {
                if (s.context != 0) self.context(s.context, 0)[3] = 0; // slot state: disabled (§4.6.4)
                s.* = .{};
                return 1;
            },
            11 => {
                const in = t.parameter;
                std.debug.assert(self.context(in, 0)[0] == 0 and self.context(in, 0)[1] == 3);
                const c = self.context(in, 1);
                s.context = std.mem.readInt(u64, self.platform.at(self.dcbaap + @as(u64, slot.*) * 8, 8)[0..8], .little);
                s.route = @truncate(c[0]);
                s.root_port = @truncate(c[1] >> 16);
                std.debug.assert(c[0] >> 27 == 1);
                self.context(s.context, 0).* = c.*;
                self.loadEndpoint(slot.*, in, 1);
                if (self.failing_address > 0) {
                    self.failing_address -= 1;
                    return 4;
                }
                const d = self.deviceAt(slot.*) orelse return 4;
                std.debug.assert(c[0] >> 20 & 15 == @as(u32, switch (d.speed) {
                    .full => 1,
                    .low => 2,
                    .high => 3,
                    .super => 4,
                    .super_plus => 5,
                }));
                // USB 2.0 §7.1.7.5: a device need not hear anything in the 10 ms after a reset.
                if (self.platform.now < self.ports[s.root_port].reset_at + 10_000_000) return 4;
                s.addressed = true;
                s.addressed_at = self.platform.now;
                return 1;
            },
            12 => {
                if (!s.addressed) return 19;
                const add = self.context(t.parameter, 0)[1];
                // An endpoint is dropped only to be added anew in the same command.
                const drop = self.context(t.parameter, 0)[0];
                std.debug.assert(add & 1 == 1 and drop & 3 == 0 and drop & ~add == 0);
                const c = self.context(t.parameter, 1);
                const old = self.context(s.context, 0);
                old[0] = c[0];
                old[1] = c[1];
                old[2] = c[2];
                for (2..32) |n| if (add >> @intCast(n) & 1 != 0) {
                    std.debug.assert(n <= c[0] >> 27);
                    self.loadEndpoint(slot.*, t.parameter, n);
                };
                return 1;
            },
            13 => {
                std.debug.assert(self.context(t.parameter, 0)[1] == 2);
                const c = self.context(s.context, 1);
                c[1] = (c[1] & 0xffff) | (self.context(t.parameter, 2)[1] & 0xffff0000);
                return 1;
            },
            14 => {
                if (s.endpoints[dci].state != 2) return 19;
                self.setState(slot.*, dci, 3);
                return 1;
            },
            15 => {
                if (s.endpoints[dci].state != 1) return 19;
                self.setState(slot.*, dci, 3);
                s.endpoints[dci].active = false;
                self.event(.{ .parameter = s.endpoints[dci].dequeue, .status = 27 << 24, .control = 32 << 10 | @as(u32, slot.*) << 24 | @as(u32, @intCast(dci)) << 16 });
                return 1;
            },
            16 => {
                if (s.endpoints[dci].state != 3 and s.endpoints[dci].state != 4) return 19;
                s.endpoints[dci].dequeue = t.parameter & ~@as(u64, 15);
                s.endpoints[dci].cycle = @truncate(t.parameter & 1);
                self.setState(slot.*, dci, 3);
                return 1;
            },
            else => return 5,
        }
    }

    // ---- transfers ----

    fn deviceAt(self: *Model, slot: u8) ?sim.Device {
        const s = &self.slots[slot];
        const p = &self.ports[s.root_port];
        if (p.sc & 2 == 0) return null;
        return (p.device orelse return null).follow(s.route);
    }

    fn ring(self: *Model, slot: usize, target: u32) void {
        if (self.halted) return;
        if (slot == 0) {
            // Taken up as time passes (`tick`), so that memory given back too early is caught.
            self.command_running = true;
            return;
        }
        std.debug.assert(slot <= slot_count and target >= 1 and target < 32);
        if (target > 1 and self.lose_rings > 0) {
            self.lose_rings -= 1;
            return;
        }
        const e = &self.slots[slot].endpoints[target];
        // Ringing for a halted endpoint does nothing (§4.10.2.1).
        if (e.state == 1 or e.state == 3) {
            self.setState(@intCast(slot), target, 1);
            e.active = true;
        }
    }

    /// One pass over everything that can move. Called as time passes.
    pub fn tick(self: *Model) void {
        if (self.halted or self.gone) return;
        if (self.command_hung and !self.command_running) self.command_hung = false;
        if (!self.command_hung) self.runCommands();
        for (self.ports[1..], 1..) |*p, n| if (p.sc & 1 << 4 != 0 and self.platform.now >= p.reset_done_at) {
            const broken = p.sc >> 5 & 15 != 0;
            p.reset_at = self.platform.now;
            if (broken) {
                p.sc &= ~@as(u32, 1 << 4);
                self.plug(@intCast(n), p.device);
                self.portChange(@intCast(n), 1 << 21 | 1 << 19);
                continue;
            }
            p.sc = p.sc & ~@as(u32, 1 << 4) | 2;
            self.portChange(@intCast(n), 1 << 21);
        };
        for (1..slot_count + 1) |slot| for (1..32) |dci| {
            var budget: usize = 8;
            while (self.slots[slot].endpoints[dci].active and budget > 0) : (budget -= 1) {
                if (!self.runEndpoint(@intCast(slot), @intCast(dci))) break;
            }
        };
    }

    const Cursor = struct { at: u64, cycle: u32 };

    fn nextTrb(self: *Model, c: *Cursor) ?usb.xhci.Trb {
        while (true) {
            const t = self.readTrb(c.at);
            if (t.control & 1 != c.cycle) return null;
            if (t.kind() != 6) return t;
            c.at = t.parameter;
            if (t.control & 2 != 0) c.cycle ^= 1;
        }
    }

    fn transferEvent(self: *Model, slot: u8, dci: u8, at: u64, code: u8, residue: u32) void {
        self.event(.{ .parameter = at, .status = @as(u32, code) << 24 | residue, .control = 32 << 10 | @as(u32, slot) << 24 | @as(u32, dci) << 16 });
    }

    /// Runs one TD (or one whole control transfer). False when there is nothing to do yet.
    fn runEndpoint(self: *Model, slot: u8, dci: u8) bool {
        const e = &self.slots[slot].endpoints[dci];
        var c: Cursor = .{ .at = e.dequeue, .cycle = e.cycle };
        var at: [64]u64 = undefined;
        var trbs: [64]usb.xhci.Trb = undefined;
        var n: usize = 0;
        while (true) {
            const t = self.nextTrb(&c) orelse {
                if (n == 0) e.active = false;
                return false;
            };
            at[n] = c.at;
            trbs[n] = t;
            n += 1;
            c.at += 16;
            if (dci == 1) {
                if (t.kind() == 4) break;
            } else if (t.control & 1 << 4 == 0) break;
        }
        // Step over a link so the stored dequeue pointer is what the driver would compute.
        const after = c;
        var total: usize = 0;
        const first: usize = @intFromBool(dci == 1);
        const last = if (dci == 1) n - 1 else n;
        for (trbs[first..last]) |t| total += t.status & 0x1ffff;
        const data = self.platform.gpa.alloc(u8, total) catch @panic("oom");
        defer self.platform.gpa.free(data);

        const dev = self.deviceAt(slot);
        var reply: sim.Reply = .err;
        const is_in = if (dci == 1) trbs[0].parameter & 0x80 != 0 else dci % 2 == 1;
        if (!is_in) self.copy(trbs[first..last], data, false);
        if (dev) |d| {
            if (dci == 1) {
                std.debug.assert(trbs[0].kind() == 2 and trbs[0].status == 8 and trbs[0].control & 1 << 6 != 0);
                const s: usb.hcd.Setup = .decode(@bitCast(trbs[0].parameter));
                std.debug.assert(s.length == total);
                std.debug.assert(trbs[0].control >> 16 & 3 == @as(u32, if (total == 0) 0 else if (is_in) 3 else 2));
                std.debug.assert((trbs[n - 1].control >> 16 & 1 == 1) == !(is_in and total > 0));
                // USB 2.0 §9.2.6.3: nor in the 2 ms after SET_ADDRESS, which are software's to wait.
                if (self.platform.now >= self.slots[slot].addressed_at + 2_000_000) reply = d.control(s, data);
            } else reply = if (is_in) d.in(dci / 2 | 0x80, data) else d.out(dci / 2, data);
        }
        switch (reply) {
            .nak => return false,
            .ok => |moved| {
                std.debug.assert(moved <= total);
                if (is_in) self.copy(trbs[first..last], data[0..moved], true);
                e.dequeue = after.at;
                e.cycle = after.cycle;
                if (moved < total) {
                    var left = moved;
                    for (trbs[first..last], first..) |t, i| {
                        const len = t.status & 0x1ffff;
                        if (left < len) {
                            self.transferEvent(slot, dci, at[i], 13, @intCast(len - left));
                            break;
                        }
                        left -= len;
                    }
                    if (dci != 1) {
                        if (self.double_short_event and n > 1) self.transferEvent(slot, dci, at[n - 1], 13, 0);
                        return true;
                    }
                }
                self.transferEvent(slot, dci, at[n - 1], 1, 0);
                return true;
            },
            .stall, .err, .babble => {
                e.active = false;
                self.setState(slot, dci, 2);
                const code: u8 = switch (reply) {
                    .stall => 6,
                    .babble => 3,
                    else => 4,
                };
                self.transferEvent(slot, dci, at[if (total > 0) first else n - 1], code, @intCast(@min(total, 65536)));
                return false;
            },
        }
    }

    fn copy(self: *Model, trbs: []const usb.xhci.Trb, data: []u8, to_memory: bool) void {
        var done: usize = 0;
        for (trbs) |t| {
            const len = @min(t.status & 0x1ffff, data.len - done);
            if (len == 0) continue;
            std.debug.assert((t.parameter ^ (t.parameter + len - 1)) & ~@as(u64, 0xffff) == 0); // §6.4.1: no 64 KiB crossing
            const mem = self.platform.at(t.parameter, len);
            if (to_memory) @memcpy(mem, data[done..][0..len]) else @memcpy(data[done..][0..len], mem);
            done += len;
        }
    }
};
