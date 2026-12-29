//! The xHCI host controller (eXtensible Host Controller Interface 1.2; section numbers below
//! are its). Implements `hcd.Controller`.
//!
//! Memory the controller owns: the device context array, a command ring, one event ring, and
//! per device an output context, an input context and a ring per endpoint. Rings are one page:
//! 255 TRBs and a link back to the first.
//!
//! Endpoint trouble is handled here. A stall or a bus error halts the endpoint in the
//! controller; the transfer goes back to its owner at once, and the endpoint is reset and its
//! dequeue pointer moved past the failed transfer before anything queued behind it runs. A
//! transfer whose time is up is stopped the same way. A command that never completes is
//! aborted; if even that fails, or the controller reports an internal error, it is declared
//! dead, everything is handed back, and `restart` begins again from reset.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("platform.zig");
const hcd = @import("hcd.zig");
const descriptor = @import("descriptor.zig");

const Dma = platform.Dma;
const Mmio = platform.Mmio;
const ms = platform.ns_per_ms;
const fence = platform.fence;

comptime {
    // TRBs and contexts are little-endian and written through native integers.
    if (builtin.cpu.arch.endian() != .little) @compileError("zig_usb.xhci needs a little-endian CPU");
}

const Cap = struct {
    const length_version = 0x00;
    const hcsparams1 = 0x04;
    const hcsparams2 = 0x08;
    const hccparams1 = 0x10;
    const dboff = 0x14;
    const rtsoff = 0x18;
    const hccparams2 = 0x1c;
};

const Op = struct {
    const usbcmd = 0x00;
    const usbsts = 0x04;
    const pagesize = 0x08;
    const dnctrl = 0x14;
    const crcr = 0x18;
    const dcbaap = 0x30;
    const config = 0x38;
    const portsc = 0x400;
};

const cmd_run: u32 = 1 << 0;
const cmd_reset: u32 = 1 << 1;
const cmd_interrupts: u32 = 1 << 2;

const sts_halted: u32 = 1 << 0;
const sts_system_error: u32 = 1 << 2;
const sts_event: u32 = 1 << 3;
const sts_port: u32 = 1 << 4;
const sts_not_ready: u32 = 1 << 11;
const sts_controller_error: u32 = 1 << 12;

/// Interrupter 0, from the runtime base.
const Ir = struct {
    const iman = 0x20;
    const imod = 0x24;
    const erstsz = 0x28;
    const erstba = 0x30;
    const erdp = 0x38;
};

const Portsc = struct {
    const connected: u32 = 1 << 0;
    const enabled: u32 = 1 << 1;
    const over_current: u32 = 1 << 3;
    const reset: u32 = 1 << 4;
    const power: u32 = 1 << 9;
    const cold_attach: u32 = 1 << 24;
    const c_connect: u32 = 1 << 17;
    const c_enable: u32 = 1 << 18;
    const c_warm_reset: u32 = 1 << 19;
    const c_over_current: u32 = 1 << 20;
    const c_reset: u32 = 1 << 21;
    const c_link: u32 = 1 << 22;
    const c_config: u32 = 1 << 23;
    const warm_reset: u32 = 1 << 31;
    /// Bits that may be written back as read. The rest either act when written as 1 (enabled,
    /// the change bits, reset, the link write strobe) or are read-only.
    const keep: u32 = power | 3 << 14 | 7 << 25;
};

pub const Trb = extern struct {
    parameter: u64 = 0,
    status: u32 = 0,
    control: u32 = 0,

    pub const cycle: u32 = 1;
    const toggle: u32 = 1 << 1;
    const interrupt_on_short: u32 = 1 << 2;
    const chain: u32 = 1 << 4;
    const interrupt: u32 = 1 << 5;
    const immediate: u32 = 1 << 6;
    const direction_in: u32 = 1 << 16;

    pub const Type = struct {
        pub const normal: u6 = 1;
        pub const setup: u6 = 2;
        pub const data: u6 = 3;
        pub const status: u6 = 4;
        pub const link: u6 = 6;
        pub const enable_slot: u6 = 9;
        pub const disable_slot: u6 = 10;
        pub const address_device: u6 = 11;
        pub const configure_endpoint: u6 = 12;
        pub const evaluate_context: u6 = 13;
        pub const reset_endpoint: u6 = 14;
        pub const stop_endpoint: u6 = 15;
        pub const set_dequeue: u6 = 16;
        pub const transfer_event: u6 = 32;
        pub const command_event: u6 = 33;
        pub const port_event: u6 = 34;
        pub const controller_event: u6 = 37;
    };

    pub fn kind(self: Trb) u6 {
        return @truncate(self.control >> 10);
    }
    fn typeBits(t: u6) u32 {
        return @as(u32, t) << 10;
    }
};

/// Completion codes (table 6-90).
pub const Code = struct {
    pub const success: u8 = 1;
    pub const data_buffer: u8 = 2;
    pub const babble: u8 = 3;
    pub const transaction: u8 = 4;
    pub const trb: u8 = 5;
    pub const stall: u8 = 6;
    pub const no_slots: u8 = 9;
    pub const short_packet: u8 = 13;
    pub const ring_underrun: u8 = 14;
    pub const ring_overrun: u8 = 15;
    pub const context_state: u8 = 19;
    pub const command_ring_stopped: u8 = 24;
    pub const command_aborted: u8 = 25;
    pub const stopped: u8 = 26;
    pub const stopped_length_invalid: u8 = 27;
    pub const stopped_short: u8 = 28;
    pub const split_transaction: u8 = 36;
};

const page = 4096;
const ring_trbs = page / @sizeOf(Trb);
/// Usable TRBs in a ring; the last is the link.
const ring_size = ring_trbs - 1;
/// Pieces one transfer may be cut into (each at most 64 KiB, none crossing a 64 KiB boundary).
const max_pieces = 32;
pub const max_transfer = (max_pieces - 1) * 65536;

const command_timeout_ns = 5000 * ms;
const abort_timeout_ns = 5000 * ms;
/// §5.4.1.1 gives a halt 16 ms.
const halt_limit = 100 * ms;
const quiet_time = ms;
const reset_limit = 1000 * ms;
const start_limit = 100 * ms;
/// Event TRBs handled in one poll.
const max_events_per_poll = 512;
const look_every = 1000 * ms;

const Ring = struct {
    dma: Dma,
    enqueue: u16 = 0,
    cycle: u32 = 1,
    /// TRBs queued and not yet given back.
    used: u16 = 0,

    fn init(self: *const Controller) error{OutOfDma}!Ring {
        const dma = try self.alloc(page, page);
        const r: Ring = .{ .dma = dma };
        // The link's cycle bit starts as "not yet valid".
        r.at(ring_size).* = .{ .parameter = dma.phys, .control = Trb.typeBits(Trb.Type.link) | Trb.toggle };
        return r;
    }

    pub fn at(self: *const Ring, i: u16) *volatile Trb {
        return &@as([*]volatile Trb, @ptrCast(@alignCast(self.dma.bytes.ptr)))[i];
    }

    fn phys(self: *const Ring, i: u16) u64 {
        return self.dma.phys + @as(u64, i) * @sizeOf(Trb);
    }

    fn indexOf(self: *const Ring, address: u64) ?u16 {
        if (address < self.dma.phys or address & 15 != 0) return null;
        const i = (address - self.dma.phys) / @sizeOf(Trb);
        return if (i < ring_size) @intCast(i) else null;
    }

    fn free(self: *const Ring) u16 {
        return ring_size - 1 - self.used;
    }

    /// The cycle bit with which the TRB at `i` was, or will be, written.
    fn cycleAt(self: *const Ring, i: u16) u32 {
        return if (i <= self.enqueue) self.cycle else self.cycle ^ 1;
    }

    /// Writes TRBs as one unit: the first becomes valid last, so the controller sees all or none.
    fn push(self: *Ring, trbs: []const Trb) u16 {
        const first = self.enqueue;
        const first_cycle = self.cycle;
        for (trbs, 0..) |t, n| {
            const slot = self.at(self.enqueue);
            const c = if (n == 0) self.cycle ^ 1 else self.cycle;
            slot.parameter = t.parameter;
            slot.status = t.status;
            slot.control = t.control | c;
            self.enqueue += 1;
            if (self.enqueue == ring_size) {
                // The link is part of the unit it interrupts, so it carries the chain bit.
                const link = self.at(ring_size);
                link.control = Trb.typeBits(Trb.Type.link) | Trb.toggle | (t.control & Trb.chain) | self.cycle;
                self.enqueue = 0;
                self.cycle ^= 1;
            }
        }
        fence();
        self.at(first).control = trbs[0].control | first_cycle;
        fence();
        self.used += @intCast(trbs.len);
        return first;
    }
};

const EndpointState = enum {
    disabled,
    /// The controller may run it; new work rings the doorbell.
    running,
    /// Stop Endpoint is on its way, for a transfer whose time is up.
    stopping,
    /// Reset Endpoint is on its way, after a halt.
    resetting,
    /// Set TR Dequeue Pointer is on its way.
    moving,
};

const Endpoint = struct {
    state: EndpointState = .disabled,
    ring: Ring = undefined,
    max_packet: u16 = 0,
    /// The controller halted it while a Stop Endpoint was in flight.
    halted: bool = false,
    periodic: bool = false,
    /// Looks in a row at which the controller said that it does not run.
    down: u8 = 0,
    head: ?*hcd.Transfer = null,
    tail: ?*hcd.Transfer = null,
};

const Device = struct {
    state: State = .free,
    slot: u8 = 0,
    params: hcd.DeviceParams = undefined,
    output: ?Dma = null,
    input: ?Dma = null,
    endpoints: [32]Endpoint = @splat(.{}), // by DCI; [0] unused
    /// The operation whose end the core is waiting for.
    operation: ?hcd.Operation = null,
    finished: ?struct { op: hcd.Operation, status: hcd.Status } = null,
    closed: bool = false,
    /// Endpoints the running Configure Endpoint command adds.
    adding: u32 = 0,
    /// Endpoints it drops and adds again.
    restarting: u32 = 0,

    const State = enum { free, enabling, open, closing };
};

const Command = struct {
    kind: Kind = .none,
    device: u8 = 0,
    dci: u8 = 0,
    deadline: u64 = 0,

    const Kind = enum { none, enable_slot, address, evaluate, configure, hub_info, restart, reset_endpoint, stop_endpoint, set_dequeue, disable_slot };
};

pub const Options = struct {
    /// Must be at least the core's `max_devices`.
    max_devices: u8 = 32,
    /// Turn on the interrupter. Without it the embedder polls on a timer.
    interrupts: bool = true,
    /// Bus addresses from here on do not reach memory, for a controller known to say that they do.
    reach: u64 = std.math.maxInt(u64),
};

pub const InitError = error{
    OutOfMemory,
    OutOfDma,
    /// The registers point outside the window, or make no sense (all ones: nothing there).
    BadRegisters,
    /// Page size other than 4 KiB.
    Unsupported,
    /// It did not halt, reset or start in the time the specification allows.
    Timeout,
};

pub const Controller = struct {
    gpa: std.mem.Allocator,
    platform: platform.Platform,
    mmio: Mmio,
    options: Options,

    op: usize = 0,
    runtime: usize = 0,
    doorbells: usize = 0,
    slots: u8 = 0,
    ports: u8 = 0,
    context_size: usize = 32,
    /// The first bus address that it cannot use. Memory for it, and that behind its transfers, lies
    /// below: `submit` refuses any other.
    reach: u64 = std.math.maxInt(u64),
    port_power: bool = false,
    /// Root ports the Supported Protocol capability gives to USB 3.
    superspeed: std.StaticBitSet(256) = .empty,
    /// Their links go into Compliance when a device does not answer at once.
    may_comply: bool = false,
    next_look: u64 = 0,
    next_ring: u64 = 0,

    devices: []Device,
    slot_device: [256]u8 = @splat(no_device),

    dcbaa: Dma = undefined,
    scratch_array: ?Dma = null,
    scratch: []Dma = &.{},
    commands: Ring = undefined,
    pending: [ring_size]Command = @splat(.{}),
    /// Index of the oldest command not completed.
    oldest: u16 = 0,
    abort_deadline: ?u64 = null,
    events: Dma = undefined,
    event_index: u16 = 0,
    event_cycle: u32 = 1,
    segment_table: Dma = undefined,
    have_memory: bool = false,

    changed_ports: std.StaticBitSet(256) = .empty,
    done_head: ?*hcd.Transfer = null,
    done_tail: ?*hcd.Transfer = null,
    dead: bool = false,
    dead_told: bool = false,
    phase: Phase = .running,
    phase_end: u64 = 0,
    /// The last reset came to its end.
    was_reset: bool = false,

    const no_device = 255;

    /// A controller that has died is halted, reset and started again in steps, one a `poll`:
    /// each may take a second, and an interrupt handler must not wait for that.
    const Phase = enum {
        running,
        halting,
        /// The first moment of a reset, in which some cannot be read at all.
        resetting_quietly,
        resetting,
        getting_ready,
        /// Halted, and everything handed back: `restart` may follow.
        stopped,
        starting,
    };

    /// Takes the controller from the firmware, resets it, and starts it with no devices.
    /// `mmio` covers all of BAR 0. Bus mastering must be on. Blocks for the reset, bounded by
    /// about two seconds on a controller that does not answer.
    pub fn init(gpa: std.mem.Allocator, plat: platform.Platform, mmio: Mmio, options: Options) InitError!Controller {
        const devices = try gpa.alloc(Device, options.max_devices);
        errdefer gpa.free(devices);
        @memset(devices, .{});
        var self: Controller = .{ .gpa = gpa, .platform = plat, .mmio = mmio, .options = options, .devices = devices };
        try self.readCapabilities();
        errdefer self.freeMemory();
        errdefer self.halt() catch self.reset() catch self.platform.cutOff();
        try self.reset();
        try self.program();
        try self.waitFor(self.op + Op.usbsts, sts_halted, 0, start_limit);
        self.started();
        return self;
    }

    /// Stops the controller and frees everything. Transfers still queued are forgotten, not
    /// returned; `Host.deinit` follows.
    pub fn deinit(self: *Controller) void {
        // Memory a controller still writes to must not go back.
        self.halt() catch self.reset() catch self.platform.cutOff();
        for (self.devices) |*d| self.freeDevice(d);
        self.freeMemory();
        self.gpa.free(self.devices);
        self.* = undefined;
    }

    pub fn controller(self: *Controller) hcd.Controller {
        return .{ .ctx = self, .vtable = &.{
            .portCount = vPortCount,
            .portStatus = vPortStatus,
            .portAck = vPortAck,
            .portReset = vPortReset,
            .portDisable = vPortDisable,
            .open = vOpen,
            .setMaxPacket0 = vSetMaxPacket0,
            .configure = vConfigure,
            .setHubInfo = vSetHubInfo,
            .restartEndpoints = vRestartEndpoints,
            .close = vClose,
            .submit = vSubmit,
            .poll = vPoll,
            .nextEvent = vNextEvent,
            .deadline = vDeadline,
            .restart = vRestart,
        } };
    }

    fn alloc(self: *const Controller, len: usize, alignment: usize) error{OutOfDma}!Dma {
        const d = try self.platform.dmaAlloc(len, alignment);
        if (!self.reaches(d.phys, len)) {
            self.platform.dmaFree(d);
            return error.OutOfDma;
        }
        return d;
    }

    fn reaches(self: *const Controller, at: u64, len: u64) bool {
        return at < self.reach and len <= self.reach - at;
    }

    // ---- registers ----

    fn opRead(self: *const Controller, offset: usize) u32 {
        return self.mmio.read32(self.op + offset);
    }
    fn opWrite(self: *const Controller, offset: usize, v: u32) void {
        self.mmio.write32(self.op + offset, v);
    }
    /// Low half first: the high half's write is what makes some controllers act.
    fn write64(self: *const Controller, offset: usize, v: u64) void {
        self.mmio.write32(offset, @truncate(v));
        self.mmio.write32(offset + 4, @intCast(v >> 32));
    }
    fn doorbell(self: *const Controller, slot: u8, target: u8) void {
        fence();
        self.mmio.write32(self.doorbells + @as(usize, slot) * 4, target);
    }

    fn waitFor(self: *const Controller, offset: usize, mask: u32, want: u32, limit_ns: u64) error{Timeout}!void {
        const end = self.platform.nowNs() + limit_ns;
        while (true) {
            const v = self.mmio.read32(offset);
            if (v != 0xffffffff and v & mask == want) return;
            if (self.platform.nowNs() >= end) return error.Timeout;
            self.platform.relax();
        }
    }

    fn readCapabilities(self: *Controller) InitError!void {
        const m = self.mmio;
        if (m.len < 0x1000) return error.BadRegisters;
        const first = m.read32(Cap.length_version);
        if (first == 0xffffffff) return error.BadRegisters;
        self.op = first & 0xff;
        const p1 = m.read32(Cap.hcsparams1);
        self.slots = @min(@as(u8, @truncate(p1)), self.options.max_devices);
        self.ports = @truncate(p1 >> 24);
        const hcc = m.read32(Cap.hccparams1);
        self.reach = if (hcc & 1 != 0) self.options.reach else @min(self.options.reach, 1 << 32);
        self.context_size = if (hcc & 4 != 0) 64 else 32;
        self.port_power = hcc & 8 != 0;
        self.doorbells = m.read32(Cap.dboff) & ~@as(u32, 3);
        self.runtime = m.read32(Cap.rtsoff) & ~@as(u32, 31);
        if (self.op < 0x20 or self.op & 3 != 0 or self.slots == 0 or self.ports == 0) return error.BadRegisters;
        if (self.op + Op.portsc + @as(usize, self.ports) * 16 > m.len) return error.BadRegisters;
        if (self.doorbells < 0x20 or self.doorbells + 256 * 4 > m.len) return error.BadRegisters;
        if (self.runtime < 0x20 or self.runtime + 0x40 > m.len) return error.BadRegisters;

        // Extended capabilities (§7): a linked list of dword offsets, bounded by the window.
        var at: usize = (hcc >> 16) * 4;
        var steps: usize = 0;
        while (at != 0 and at + 16 <= m.len and steps < 256) : (steps += 1) {
            const v = m.read32(at);
            switch (v & 0xff) {
                1 => self.takeFromFirmware(at, v),
                2 => if (v >> 24 >= 3) {
                    const range = m.read32(at + 8);
                    const low = range & 0xff;
                    const count = range >> 8 & 0xff;
                    for (low..low + count) |n| if (n >= 1 and n <= self.ports) self.superspeed.set(n);
                },
                else => {},
            }
            const next = v >> 8 & 0xff;
            if (next == 0) break;
            at += next * 4;
        }
        // Where Compliance has to be asked for (CTC, §5.3.9), no port gets there by itself.
        self.may_comply = self.superspeed.count() != 0 and m.read32(Cap.hccparams2) & 1 << 3 == 0;
    }

    /// USB Legacy Support (§7.1): the BIOS runs USB keyboards through SMM until asked to stop.
    fn takeFromFirmware(self: *const Controller, at: usize, v: u32) void {
        const bios: u32 = 1 << 16;
        const os: u32 = 1 << 24;
        if (v & bios != 0) {
            self.mmio.write32(at, v | os);
            // A BIOS that never lets go is overridden, as every other host does.
            self.waitFor(at, bios, 0, 1000 * ms) catch self.mmio.write32(at, (v | os) & ~bios);
        }
        // No SMI for anything, and clear the ones pending (write 1 to clear, bits 31..29).
        const keep: u32 = 7 << 1 | 0xff << 5 | 7 << 17;
        self.mmio.write32(at + 4, self.mmio.read32(at + 4) & keep | 7 << 29);
    }

    fn halt(self: *Controller) error{Timeout}!void {
        self.opWrite(Op.usbcmd, self.opRead(Op.usbcmd) & ~(cmd_run | cmd_interrupts));
        try self.waitFor(self.op + Op.usbsts, sts_halted, sts_halted, halt_limit);
    }

    fn reset(self: *Controller) error{Timeout}!void {
        self.halt() catch {}; // a wedged controller may still accept a reset
        self.opWrite(Op.usbcmd, cmd_reset);
        // Some need a moment before their registers can be read at all.
        const settle = self.platform.nowNs() + quiet_time;
        while (self.platform.nowNs() < settle) self.platform.relax();
        try self.waitFor(self.op + Op.usbcmd, cmd_reset, 0, reset_limit);
        try self.waitFor(self.op + Op.usbsts, sts_not_ready, 0, reset_limit);
    }

    /// Tells a controller that was just reset where everything is, and lets it run.
    fn program(self: *Controller) InitError!void {
        if (self.opRead(Op.pagesize) & 1 == 0) return error.Unsupported;
        if (!self.have_memory) try self.allocateMemory();

        self.opWrite(Op.config, self.slots);
        self.opWrite(Op.dnctrl, 0);
        self.write64(self.op + Op.dcbaap, self.dcbaa.phys);
        self.write64(self.op + Op.crcr, self.commands.dma.phys | 1);

        const table: *volatile [2]u64 = @ptrCast(@alignCast(self.segment_table.bytes.ptr));
        table[0] = self.events.phys;
        table[1] = ring_trbs;
        self.event_index = 0;
        self.event_cycle = 1;
        fence();
        self.mmio.write32(self.runtime + Ir.erstsz, 1);
        self.write64(self.runtime + Ir.erdp, self.events.phys | 8);
        self.write64(self.runtime + Ir.erstba, self.segment_table.phys);
        // At most one interrupt per millisecond (units of 250 ns).
        self.mmio.write32(self.runtime + Ir.imod, 4000);
        self.mmio.write32(self.runtime + Ir.iman, if (self.options.interrupts) 3 else 1);
        fence();
        self.opWrite(Op.usbcmd, cmd_run | (if (self.options.interrupts) cmd_interrupts else 0));
    }

    /// It runs: its ports get power, and are to be looked at.
    fn started(self: *Controller) void {
        for (1..@as(usize, self.ports) + 1) |n| {
            const v = self.readPort(@intCast(n));
            if (self.port_power and v & Portsc.power == 0) self.writePort(@intCast(n), v & Portsc.keep | Portsc.power);
            self.changed_ports.set(n);
        }
    }

    fn allocateMemory(self: *Controller) error{ OutOfDma, OutOfMemory }!void {
        const p2 = self.mmio.read32(Cap.hcsparams2);
        const wanted = (p2 >> 21 & 31) << 5 | p2 >> 27;

        const dcbaa = try self.alloc(256 * 8, 64);
        errdefer self.platform.dmaFree(dcbaa);
        const commands: Ring = try .init(self);
        errdefer self.platform.dmaFree(commands.dma);
        const events = try self.alloc(page, page);
        errdefer self.platform.dmaFree(events);
        const table = try self.alloc(64, 64);
        errdefer self.platform.dmaFree(table);

        const scratch = try self.gpa.alloc(Dma, wanted);
        errdefer self.gpa.free(scratch);
        var have: usize = 0;
        errdefer for (scratch[0..have]) |d| self.platform.dmaFree(d);
        var array: ?Dma = null;
        errdefer if (array) |a| self.platform.dmaFree(a);
        if (wanted > 0) {
            array = try self.alloc(wanted * 8, 64);
            for (scratch, 0..) |*d, i| {
                d.* = try self.alloc(page, page);
                have += 1;
                std.mem.writeInt(u64, array.?.bytes[i * 8 ..][0..8], d.phys, .little);
            }
            std.mem.writeInt(u64, dcbaa.bytes[0..8], array.?.phys, .little);
        }
        self.dcbaa = dcbaa;
        self.commands = commands;
        self.events = events;
        self.segment_table = table;
        self.scratch = scratch;
        self.scratch_array = array;
        self.have_memory = true;
    }

    fn freeMemory(self: *Controller) void {
        if (!self.have_memory) return;
        self.have_memory = false;
        self.platform.dmaFree(self.dcbaa);
        self.platform.dmaFree(self.commands.dma);
        self.platform.dmaFree(self.events);
        self.platform.dmaFree(self.segment_table);
        for (self.scratch) |d| self.platform.dmaFree(d);
        self.gpa.free(self.scratch);
        if (self.scratch_array) |a| self.platform.dmaFree(a);
        self.scratch_array = null;
    }

    // ---- ports ----

    fn readPort(self: *const Controller, port: u8) u32 {
        return self.opRead(Op.portsc + (@as(usize, port) - 1) * 16);
    }
    fn writePort(self: *const Controller, port: u8, v: u32) void {
        self.opWrite(Op.portsc + (@as(usize, port) - 1) * 16, v);
    }

    fn portStatus(self: *const Controller, port: u8) hcd.PortStatus {
        // What they say while it is stopped is nothing to act on; all are looked at once it runs.
        if (self.phase != .running) return .{};
        const v = self.readPort(port);
        if (v == 0xffffffff) return .{}; // the controller is gone; `poll` will notice
        const id = v >> 10 & 15;
        const stuck = self.isStuck(port, v);
        return .{
            .connected = v & Portsc.connected != 0 or stuck,
            .stuck = stuck,
            .enabled = v & Portsc.enabled != 0,
            .resetting = v & (Portsc.reset | Portsc.warm_reset) != 0,
            .over_current = v & Portsc.over_current != 0,
            .powered = v & Portsc.power != 0,
            // Default speed ids (§7.2.2.1.1).
            .speed = switch (id) {
                2 => .low,
                3 => .high,
                4 => .super,
                5...15 => .super_plus,
                else => .full,
            },
            .superspeed_port = self.superspeed.isSet(port) or id >= 4,
            .changed = .{
                .connect = v & Portsc.c_connect != 0,
                .enable = v & Portsc.c_enable != 0,
                .reset = v & (Portsc.c_reset | Portsc.c_warm_reset) != 0,
                .over_current = v & Portsc.c_over_current != 0,
                .other = v & (Portsc.c_link | Portsc.c_config) != 0,
            },
        };
    }

    fn portAck(self: *const Controller, port: u8, c: hcd.Change) void {
        var bits: u32 = 0;
        if (c.connect) bits |= Portsc.c_connect;
        if (c.enable) bits |= Portsc.c_enable;
        if (c.reset) bits |= Portsc.c_reset | Portsc.c_warm_reset;
        if (c.over_current) bits |= Portsc.c_over_current;
        if (c.other) bits |= Portsc.c_link | Portsc.c_config;
        const v = self.readPort(port);
        // Over-current switches the port off (§4.19.1.1); once it is over the port is powered again.
        if (c.over_current and self.port_power and v & (Portsc.over_current | Portsc.power) == 0) bits |= Portsc.power;
        self.writePort(port, v & Portsc.keep | bits);
    }

    fn portReset(self: *const Controller, port: u8) void {
        const v = self.readPort(port);
        self.writePort(port, v & Portsc.keep | (if (self.isStuck(port, v)) Portsc.warm_reset else Portsc.reset));
    }

    /// Link state Inactive or Compliance, or a device that was attached while the controller slept.
    fn isStuck(self: *const Controller, port: u8, v: u32) bool {
        if (!self.superspeed.isSet(port) or v & Portsc.power == 0 or v & Portsc.reset != 0) return false;
        const link = v >> 5 & 15;
        return link == 6 or link == 10 or v & Portsc.cold_attach != 0;
    }

    /// A port that goes into Compliance sets no change flag and sends no event (§4.19.4).
    fn lookForStuck(self: *Controller, now: u64) void {
        if (!self.may_comply or now < self.next_look) return;
        self.next_look = now + look_every;
        for (1..@as(usize, self.ports) + 1) |n| {
            const v = self.readPort(@intCast(n));
            if (v != 0xffffffff and self.isStuck(@intCast(n), v)) self.changed_ports.set(n);
        }
    }

    /// A keyboard's transfer waits without a limit on time, so nothing would end it if a doorbell
    /// or the word that the endpoint stopped was lost.
    /// `deadline` does not ask for this: it is done when the embedder polls now and then.
    fn lookForSilent(self: *Controller, now: u64) void {
        if (now < self.next_ring) return;
        self.next_ring = now + look_every;
        for (self.devices, 0..) |*d, index| {
            if (d.state != .open) continue;
            for (d.endpoints[2..], 2..) |*e, dci| {
                if (!e.periodic or e.state != .running) continue;
                const t = e.head orelse continue;
                switch (self.word(d.output.?, dci, 0).* & 7) {
                    // Halted, or in error. Its event may still be on the way at the first look.
                    2, 4 => {
                        e.down += 1;
                        if (e.down < 2) continue;
                        e.down = 0;
                        self.giveBack(e, t, .controller_error, 0);
                        self.endpointFailed(@intCast(index), @intCast(dci), 0);
                        if (self.dead) return;
                    },
                    // One that runs already takes no notice (§4.7).
                    else => {
                        e.down = 0;
                        self.doorbell(d.slot, @intCast(dci));
                    },
                }
            }
        }
    }

    /// What the controller says of an endpoint (§6.2.3, table 6-8).
    pub fn endpointSays(self: *const Controller, index: u8, address: u8) []const u8 {
        const d = &self.devices[index];
        if (d.state != .open or d.output == null) return "closed";
        const names = [_][]const u8{ "disabled", "running", "halted", "stopped", "error", "?", "?", "?" };
        return names[self.word(d.output.?, dciOf(address), 0).* & 7];
    }

    // ---- commands ----

    fn command(self: *Controller, trb: Trb, what: Command) hcd.OpenError!void {
        if (self.dead) return error.Gone;
        if (self.commands.free() == 0) return error.Busy;
        const i = self.commands.push(&.{trb});
        self.pending[i] = what;
        self.pending[i].deadline = self.platform.nowNs() + command_timeout_ns;
        if (self.abort_deadline == null) self.doorbell(0, 0);
    }

    fn slotCommand(self: *Controller, kind: u6, extra: u32, parameter: u64, status: u32, what: Command) hcd.OpenError!void {
        const slot = self.devices[what.device].slot;
        return self.command(.{
            .parameter = parameter,
            .status = status,
            .control = Trb.typeBits(kind) | extra | @as(u32, slot) << 24,
        }, what);
    }

    /// Endpoint housekeeping has nobody to report a full command ring to. The ring holds more
    /// commands than there are endpoints that could need one, so full means stuck.
    fn endpointCommand(self: *Controller, kind: u6, parameter: u64, what: Command) void {
        self.slotCommand(kind, @as(u32, what.dci) << 16, parameter, 0, what) catch |e| {
            if (e != error.Gone) self.die();
        };
    }

    fn commandDone(self: *Controller, address: u64, code: u8, slot: u8) void {
        if (code == Code.command_ring_stopped) {
            // The abort took hold; carry on with whatever is behind the aborted command.
            self.abort_deadline = null;
            if (self.commands.used > 0) {
                // Those behind it have waited through no fault of their own.
                const renewed = self.platform.nowNs() + command_timeout_ns;
                for (&self.pending) |*c| c.deadline = renewed;
                self.doorbell(0, 0);
            }
            return;
        }
        const i = self.commands.indexOf(address) orelse return;
        const c = self.pending[i];
        if (c.kind == .none) return;
        self.pending[i] = .{};
        self.commands.used -= 1;
        while (self.commands.used > 0 and self.pending[self.oldest].kind == .none) {
            self.oldest = (self.oldest + 1) % ring_size;
        }
        if (self.commands.used == 0) self.oldest = self.commands.enqueue;

        const d = &self.devices[c.device];
        const ok = code == Code.success;
        switch (c.kind) {
            .none => {},
            .enable_slot => self.slotEnabled(d, c.device, ok, slot),
            .address, .evaluate, .hub_info => self.finish(d, ok, code),
            .configure => {
                if (ok) {
                    for (d.endpoints[2..], 2..) |*e, n| if (d.adding >> @intCast(n) & 1 != 0) {
                        e.state = .running;
                    };
                } else self.dropAdded(d);
                d.adding = 0;
                self.finish(d, ok, code);
            },
            .restart => {
                // Refused or aborted, the endpoints are as they were (§4.6.6, §4.6.1.2).
                for (d.endpoints[2..], 2..) |*e, n| if (d.restarting >> @intCast(n) & 1 != 0 and e.state == .moving) {
                    e.state = .running;
                    if (e.head != null and d.state == .open) self.doorbell(d.slot, @intCast(n));
                };
                d.restarting = 0;
                self.finish(d, ok, code);
            },
            .reset_endpoint => if (d.state == .open) self.moveDequeue(c.device, c.dci),
            // Aborted, it has stopped nothing: the controller may still be using the buffer.
            .stop_endpoint => if (code == Code.command_aborted) self.die() else if (d.state == .open) self.endpointStopped(c.device, c.dci),
            .set_dequeue => if (d.state == .open) {
                const e = &d.endpoints[c.dci];
                if (e.state != .moving) return;
                // Refused: nothing on this endpoint will ever run again. Let it time out into
                // another attempt rather than pretend.
                e.state = .running;
                if (e.head != null) self.doorbell(d.slot, c.dci);
            },
            // An aborted Disable Slot leaves it unknown whether the controller still uses the
            // slot's memory. Any other refusal means there was no such slot.
            .disable_slot => if (code == Code.command_aborted) self.die() else self.slotDisabled(d),
        }
    }

    fn finish(_: *Controller, d: *Device, ok: bool, code: u8) void {
        const op = d.operation orelse return;
        d.operation = null;
        d.finished = .{ .op = op, .status = if (ok) .ok else switch (code) {
            Code.transaction => .bus_error,
            Code.stall => .stalled,
            else => .controller_error,
        } };
    }

    fn slotEnabled(self: *Controller, d: *Device, index: u8, ok: bool, slot: u8) void {
        const good = ok and slot != 0 and slot <= self.slots and self.slot_device[slot] == no_device;
        if (!good) {
            if (d.state == .closing) return self.slotDisabled(d);
            d.state = .open;
            return self.finish(d, false, Code.no_slots);
        }
        d.slot = slot;
        self.slot_device[slot] = index;
        if (d.state == .closing) return self.disableSlot(d, index);
        d.state = .open;
        self.setDcbaa(slot, d.output.?.phys);
        const p = d.params;
        const in = d.input.?;
        self.word(in, 0, 1).* = 0b11; // slot and endpoint 0
        self.word(in, 1, 0).* = p.route | @as(u32, switch (p.speed) {
            .full => 1,
            .low => 2,
            .high => 3,
            .super => 4,
            .super_plus => 5,
        }) << 20 | 1 << 27;
        self.word(in, 1, 1).* = @as(u32, p.root_port) << 16;
        self.word(in, 1, 2).* = if (p.tt) |t| self.devices[t.hub].slot | @as(u32, t.port) << 8 else 0;
        self.endpointContext(d, 1, 4, p.max_packet0, 0, 0, 8, 0);
        self.slotCommand(Trb.Type.address_device, 0, in.phys, 0, .{ .kind = .address, .device = index }) catch
            self.finish(d, false, Code.no_slots);
    }

    fn setDcbaa(self: *Controller, slot: u8, address: u64) void {
        const p: *volatile u64 = @ptrCast(@alignCast(self.dcbaa.bytes[@as(usize, slot) * 8 ..].ptr));
        p.* = address;
        fence();
    }

    /// Dword `n` of context `context` in an input context (0 is the control context, 1 the
    /// slot, then the endpoints by DCI plus one).
    fn word(self: *const Controller, mem: Dma, context: usize, n: usize) *volatile u32 {
        return @ptrCast(@alignCast(mem.bytes[context * self.context_size + n * 4 ..][0..4].ptr));
    }

    /// Fills the endpoint context of `dci` in an input context (§6.2.3).
    fn endpointContext(self: *const Controller, d: *const Device, dci: u8, kind: u32, max_packet: u16, burst: u8, exponent: u8, average: u16, esit: u32) void {
        const in = d.input.?;
        const ring = &d.endpoints[dci].ring;
        const c = @as(usize, dci) + 1;
        self.word(in, c, 0).* = @as(u32, exponent) << 16 | (esit >> 16) << 24;
        self.word(in, c, 1).* = 3 << 1 | kind << 3 | @as(u32, burst) << 8 | @as(u32, max_packet) << 16;
        const dequeue = ring.phys(ring.enqueue) | ring.cycle;
        self.word(in, c, 2).* = @truncate(dequeue);
        self.word(in, c, 3).* = @intCast(dequeue >> 32);
        self.word(in, c, 4).* = average | (esit & 0xffff) << 16;
    }

    // ---- devices ----

    fn open(self: *Controller, index: u8, p: hcd.DeviceParams) hcd.OpenError!void {
        if (self.dead) return error.Gone;
        if (index >= self.devices.len) return error.Invalid;
        const d = &self.devices[index];
        if (d.state != .free or p.root_port == 0 or p.root_port > self.ports) return error.Invalid;
        if (p.tt) |t| if (t.hub >= self.devices.len or self.devices[t.hub].state != .open) return error.Invalid;
        d.* = .{ .state = .enabling, .params = p, .operation = .open };
        errdefer self.freeDevice(d);
        d.output = try self.alloc(page, page);
        d.input = try self.alloc(page, page);
        // Allocated before anything is stored: a half-written endpoint would be freed again.
        const ring: Ring = try .init(self);
        d.endpoints[1] = .{ .state = .running, .ring = ring, .max_packet = p.max_packet0 };
        try self.command(.{ .control = Trb.typeBits(Trb.Type.enable_slot) }, .{ .kind = .enable_slot, .device = index });
    }

    fn freeDevice(self: *Controller, d: *Device) void {
        for (&d.endpoints) |*e| if (e.state != .disabled) self.platform.dmaFree(e.ring.dma);
        if (d.output) |m| self.platform.dmaFree(m);
        if (d.input) |m| self.platform.dmaFree(m);
        d.* = .{};
    }

    fn beginInput(self: *Controller, index: u8, op: hcd.Operation, add: u32) hcd.OpenError!*Device {
        if (self.dead) return error.Gone;
        if (index >= self.devices.len) return error.Invalid;
        const d = &self.devices[index];
        if (d.state != .open or d.slot == 0) return error.Invalid;
        if (d.operation != null) return error.Busy;
        const in = d.input.?;
        @memset(in.bytes, 0);
        self.word(in, 0, 1).* = add;
        // The slot context as the controller has it, less what only it may write (§6.2.2).
        const out = d.output.?;
        for (0..3) |n| {
            const from: *const volatile u32 = @ptrCast(@alignCast(out.bytes[n * 4 ..][0..4].ptr));
            self.word(in, 1, n).* = from.*;
        }
        d.operation = op;
        return d;
    }

    fn setMaxPacket0(self: *Controller, index: u8, n: u16) hcd.OpenError!void {
        const d = try self.beginInput(index, .set_max_packet0, 0b10);
        errdefer d.operation = null;
        d.endpoints[1].max_packet = n;
        self.endpointContext(d, 1, 4, n, 0, 0, 8, 0);
        try self.slotCommand(Trb.Type.evaluate_context, 0, d.input.?.phys, 0, .{ .kind = .evaluate, .device = index });
    }

    fn configure(self: *Controller, index: u8, list: []const hcd.EndpointConfig) hcd.OpenError!void {
        const d = try self.beginInput(index, .configure, 0b1);
        errdefer {
            self.dropAdded(d);
            d.operation = null;
        }
        const in = d.input.?;
        var last: u8 = 1;
        for (list) |c| {
            const dci = dciOf(c.address);
            const e = &d.endpoints[dci];
            if (dci < 2 or e.state != .disabled or c.max_packet == 0) return error.Invalid;
            const is_in = c.address & 0x80 != 0;
            const kind: u32 = switch (c.kind) {
                .bulk => 2,
                .interrupt => 3,
                .control, .isochronous => return error.Invalid,
            };
            // Kept out of `running` until the controller has accepted it, but no longer
            // `disabled`, so that `freeDevice` finds the ring.
            const ring: Ring = try .init(self);
            e.* = .{ .state = .moving, .ring = ring, .max_packet = c.max_packet, .periodic = c.kind == .interrupt };
            d.adding |= @as(u32, 1) << @intCast(dci);
            last = @max(last, dci);
            const burst = @as(u32, c.max_burst) + 1;
            const esit: u32 = if (c.kind == .bulk) 0 else if (d.params.speed.isSuper() and c.bytes_per_interval != 0)
                @min(c.bytes_per_interval, c.max_packet * burst)
            else
                c.max_packet * burst;
            const average: u16 = if (c.kind == .bulk) 3072 else @min(c.max_packet, 1024);
            self.endpointContext(d, dci, kind + if (is_in) @as(u32, 4) else 0, c.max_packet, c.max_burst, interval(c, d.params.speed), average, esit);
        }
        self.word(in, 0, 1).* = d.adding | 1;
        self.word(in, 1, 0).* = self.word(in, 1, 0).* & ~(@as(u32, 31) << 27) | @as(u32, last) << 27;
        try self.slotCommand(Trb.Type.configure_endpoint, 0, in.phys, 0, .{ .kind = .configure, .device = index });
    }

    fn dropAdded(self: *Controller, d: *Device) void {
        for (d.endpoints[2..], 2..) |*e, n| if (d.adding >> @intCast(n) & 1 != 0) {
            self.platform.dmaFree(e.ring.dma);
            e.* = .{};
        };
        d.adding = 0;
    }

    /// Hub fields are taken from the slot context by Configure Endpoint (§6.2.2.2).
    fn setHubInfo(self: *Controller, index: u8, info: hcd.HubInfo) hcd.OpenError!void {
        const d = try self.beginInput(index, .hub_info, 0b1);
        errdefer d.operation = null;
        const in = d.input.?;
        self.word(in, 1, 0).* |= 1 << 26 | (if (info.multi_tt) @as(u32, 1) << 25 else 0);
        self.word(in, 1, 1).* = self.word(in, 1, 1).* & 0x00ffffff | @as(u32, info.ports) << 24;
        // Think time is only for the translator of a high-speed hub.
        if (d.params.speed == .high) self.word(in, 1, 2).* |= @as(u32, info.think_time) << 16;
        try self.slotCommand(Trb.Type.configure_endpoint, 0, in.phys, 0, .{ .kind = .hub_info, .device = index });
    }

    /// Reset Endpoint does this only for a halted endpoint; for others it is Configure Endpoint
    /// with both the drop and the add flag (§4.6.8).
    fn restartEndpoints(self: *Controller, index: u8, addresses: []const u8) hcd.OpenError!void {
        if (index >= self.devices.len) return error.Invalid;
        var mask: u32 = 0;
        for (addresses) |a| {
            const dci = dciOf(a);
            const e = &self.devices[index].endpoints[dci];
            if (dci < 2 or e.state == .disabled) return error.Invalid;
            if (e.state != .running or e.head != null) return error.Busy;
            mask |= @as(u32, 1) << @intCast(dci);
        }
        const d = try self.beginInput(index, .restart_endpoints, mask | 1);
        errdefer d.operation = null;
        const in = d.input.?;
        self.word(in, 0, 0).* = mask;
        for (2..32) |n| if (mask >> @intCast(n) & 1 != 0) {
            const e = &d.endpoints[n];
            for (0..5) |i| self.word(in, n + 1, i).* = self.word(d.output.?, n, i).*;
            self.word(in, n + 1, 0).* &= ~@as(u32, 7); // the state is the controller's
            const dequeue = e.ring.phys(e.ring.enqueue) | e.ring.cycle;
            self.word(in, n + 1, 2).* = @truncate(dequeue);
            self.word(in, n + 1, 3).* = @intCast(dequeue >> 32);
        };
        try self.slotCommand(Trb.Type.configure_endpoint, 0, in.phys, 0, .{ .kind = .restart, .device = index });
        d.restarting = mask;
        for (2..32) |n| if (mask >> @intCast(n) & 1 != 0) {
            d.endpoints[n].state = .moving;
        };
    }

    fn close(self: *Controller, index: u8) void {
        if (index >= self.devices.len) return;
        const d = &self.devices[index];
        if (d.state == .free or d.state == .closing or self.dead) return;
        const enabling = d.state == .enabling;
        d.state = .closing;
        d.operation = null;
        d.finished = null;
        if (enabling) return; // `slotEnabled` goes on from here
        if (d.slot == 0) return self.slotDisabled(d);
        self.disableSlot(d, index);
    }

    /// Ends all of the slot's transfers (§4.6.4); the rings are ours again when it completes.
    fn disableSlot(self: *Controller, d: *Device, index: u8) void {
        _ = d;
        self.slotCommand(Trb.Type.disable_slot, 0, 0, 0, .{ .kind = .disable_slot, .device = index }) catch |e| {
            if (e != error.Gone) self.die();
        };
    }

    fn slotDisabled(self: *Controller, d: *Device) void {
        if (d.slot != 0) {
            self.setDcbaa(d.slot, 0);
            self.slot_device[d.slot] = no_device;
        }
        for (&d.endpoints) |*e| while (e.head) |t| self.giveBack(e, t, .gone, 0);
        self.freeDevice(d);
        d.state = .closing;
        d.closed = true;
    }

    // ---- transfers ----

    fn submit(self: *Controller, t: *hcd.Transfer) hcd.SubmitError!void {
        if (self.dead) return error.Gone;
        if (t.device >= self.devices.len) return error.Invalid;
        const d = &self.devices[t.device];
        if (d.state != .open or d.slot == 0) return error.Invalid;
        const dci = if (t.setup != null) 1 else dciOf(t.endpoint);
        if (dci == 0 or (dci == 1) != (t.setup != null)) return error.Invalid;
        const e = &d.endpoints[dci];
        if (e.state == .disabled or d.adding >> @intCast(dci) & 1 != 0) return error.Invalid;

        if (t.length != 0 and !self.reaches(t.buffer, t.length)) return error.Invalid;

        var trbs: [max_pieces]Trb = undefined;
        const n = if (t.setup) |s| try controlTrbs(t, s, &trbs) else try dataTrbs(t, e.max_packet, &trbs);
        if (e.ring.free() < n) return error.Busy;
        t.hc = .{
            .deadline_ns = if (t.timeout_ms == 0) std.math.maxInt(u64) else self.platform.nowNs() + @as(u64, t.timeout_ms) * ms,
            .count = @intCast(n),
        };
        t.hc.first = e.ring.push(trbs[0..n]);
        if (e.tail) |last| last.hc.next = t else e.head = t;
        e.tail = t;
        if (e.state == .running) self.doorbell(d.slot, dci);
    }

    /// Setup, data, status (§4.11.2.2). The data of a control transfer is one piece.
    fn controlTrbs(t: *const hcd.Transfer, s: hcd.Setup, out: *[max_pieces]Trb) hcd.SubmitError!usize {
        if (s.length != t.length) return error.Invalid;
        const has_data = t.length != 0;
        if (has_data and t.buffer & 0xffff_ffff_ffff_0000 != (t.buffer + t.length - 1) & 0xffff_ffff_ffff_0000) return error.Invalid;
        const in = s.isIn();
        out[0] = .{
            .parameter = @bitCast(s.encode()),
            .status = 8,
            .control = Trb.typeBits(Trb.Type.setup) | Trb.immediate | (if (!has_data) @as(u32, 0) else if (in) @as(u32, 3 << 16) else 2 << 16),
        };
        var n: usize = 1;
        if (has_data) {
            out[1] = .{
                .parameter = t.buffer,
                .status = t.length,
                .control = Trb.typeBits(Trb.Type.data) | Trb.interrupt_on_short | (if (in) Trb.direction_in else 0),
            };
            n = 2;
        }
        out[n] = .{ .control = Trb.typeBits(Trb.Type.status) | Trb.interrupt | (if (has_data and in) 0 else Trb.direction_in) };
        return n + 1;
    }

    /// One TD of Normal TRBs, cut at 64 KiB boundaries (§6.4.1).
    fn dataTrbs(t: *const hcd.Transfer, max_packet: u16, out: *[max_pieces]Trb) hcd.SubmitError!usize {
        if (t.length > max_transfer) return error.Invalid;
        if (std.math.maxInt(u64) - t.buffer < t.length) return error.Invalid;
        var n: usize = 0;
        var left = t.length;
        var at = t.buffer;
        while (true) {
            const piece: u32 = @min(left, 0x10000 - @as(u32, @intCast(at & 0xffff)));
            left -= piece;
            // Packets still to come after this TRB, at most 31 (§4.11.2.4).
            const td_size: u32 = @min(31, (left + max_packet - 1) / max_packet);
            out[n] = .{
                .parameter = at,
                .status = piece | td_size << 17,
                .control = Trb.typeBits(Trb.Type.normal) | Trb.interrupt_on_short | (if (left > 0) Trb.chain else Trb.interrupt),
            };
            n += 1;
            at += piece;
            if (left == 0) return n;
            if (n == max_pieces) return error.Invalid;
        }
    }

    /// Takes a transfer off its endpoint and queues it for `nextEvent`.
    fn giveBack(self: *Controller, e: *Endpoint, t: *hcd.Transfer, status: hcd.Status, actual: u32) void {
        std.debug.assert(e.head == t);
        e.head = t.hc.next;
        if (e.head == null) e.tail = null;
        e.ring.used -= t.hc.count;
        t.hc.next = null;
        t.status = status;
        t.actual = @min(actual, t.length);
        if (self.done_tail) |last| last.hc.next = t else self.done_head = t;
        self.done_tail = t;
    }

    fn transferEvent(self: *Controller, trb: Trb) void {
        const slot: u8 = @truncate(trb.control >> 24);
        const dci: u8 = @intCast(trb.control >> 16 & 31);
        const code: u8 = @truncate(trb.status >> 24);
        const residue = trb.status & 0xffffff;
        const index = self.slot_device[slot];
        if (index == no_device or dci == 0) return;
        const d = &self.devices[index];
        const e = &d.endpoints[dci];
        if (e.state == .disabled) return;
        switch (code) {
            // Said again by the command that stopped it, or about an empty ring.
            Code.stopped, Code.stopped_length_invalid, Code.stopped_short, Code.ring_underrun, Code.ring_overrun => return,
            else => {},
        }
        const i = e.ring.indexOf(trb.parameter);
        // An event for a TRB of no transfer in the queue is late news of one already given
        // back: the last TRB of a transfer that ended early with a short packet.
        const t = e.head orelse return;
        const offset = ((i orelse return) + ring_size - t.hc.first) % ring_size;
        if (offset >= t.hc.count) return;

        if (code != Code.success and code != Code.short_packet) {
            self.giveBack(e, t, switch (code) {
                Code.stall => .stalled,
                Code.babble => .babble,
                Code.transaction, Code.split_transaction => .bus_error,
                else => .controller_error,
            }, t.hc.short orelse 0);
            return self.endpointFailed(index, dci, code);
        }

        // Bytes moved up to and including this TRB.
        const moved = self.bytesThrough(e, t, offset) -| residue;
        const last = offset == t.hc.count - 1;
        if (t.setup != null) {
            if (last) return self.giveBack(e, t, .ok, t.hc.short orelse t.length);
            if (code == Code.short_packet) t.hc.short = moved;
            return;
        }
        if (last or code == Code.short_packet) self.giveBack(e, t, .ok, moved);
    }

    fn bytesThrough(_: *const Controller, e: *const Endpoint, t: *const hcd.Transfer, offset: usize) u32 {
        var sum: u32 = 0;
        for (@intFromBool(t.setup != null)..offset + 1) |n| {
            sum += e.ring.at(@intCast((t.hc.first + n) % ring_size)).status & 0x1ffff;
        }
        return sum;
    }

    /// The controller stopped running this endpoint because of an error (§4.6.8, §4.10.2).
    fn endpointFailed(self: *Controller, index: u8, dci: u8, code: u8) void {
        const e = &self.devices[index].endpoints[dci];
        if (self.devices[index].state != .open) return;
        if (e.state == .stopping) {
            e.halted = true; // `endpointStopped` sees to it
            return;
        }
        switch (code) {
            Code.stall, Code.transaction, Code.split_transaction, Code.babble => self.resetEndpoint(index, dci),
            // TRB and data buffer errors leave it in the Error state, which only a new dequeue
            // pointer ends.
            else => if (self.isHalted(index, dci)) self.resetEndpoint(index, dci) else self.moveDequeue(index, dci),
        }
    }

    /// What the controller last wrote as the endpoint's state (§6.2.3).
    fn isHalted(self: *const Controller, index: u8, dci: u8) bool {
        return self.word(self.devices[index].output.?, dci, 0).* & 7 == 2;
    }

    fn resetEndpoint(self: *Controller, index: u8, dci: u8) void {
        const e = &self.devices[index].endpoints[dci];
        e.state = .resetting;
        e.halted = false;
        self.endpointCommand(Trb.Type.reset_endpoint, 0, .{ .kind = .reset_endpoint, .device = index, .dci = dci });
    }

    /// Points the controller at the first transfer still queued, or at where the next will go.
    fn moveDequeue(self: *Controller, index: u8, dci: u8) void {
        const e = &self.devices[index].endpoints[dci];
        e.state = .moving;
        const at = if (e.head) |t| t.hc.first else e.ring.enqueue;
        self.endpointCommand(Trb.Type.set_dequeue, e.ring.phys(at) | e.ring.cycleAt(at), .{ .kind = .set_dequeue, .device = index, .dci = dci });
    }

    fn endpointStopped(self: *Controller, index: u8, dci: u8) void {
        const e = &self.devices[index].endpoints[dci];
        if (e.state != .stopping) return;
        const late = if (e.head) |t| self.platform.nowNs() >= t.hc.deadline_ns else false;
        if (late) self.giveBack(e, e.head.?, .timed_out, 0);
        // It may have halted by itself just before (§4.6.9).
        if (e.halted or self.isHalted(index, dci)) return self.resetEndpoint(index, dci);
        if (late) return self.moveDequeue(index, dci);
        // The late one ended after all. The next may be half done, and goes on from there.
        e.state = .running;
        if (e.head != null) self.doorbell(self.devices[index].slot, dci);
    }

    // ---- poll ----

    fn poll(self: *Controller) void {
        if (self.phase != .running) return self.step();
        const status = self.opRead(Op.usbsts);
        if (status == 0xffffffff or status & (sts_system_error | sts_controller_error | sts_halted) != 0) return self.die();
        if (status & (sts_event | sts_port) != 0) self.opWrite(Op.usbsts, sts_event | sts_port);
        if (self.options.interrupts) self.mmio.write32(self.runtime + Ir.iman, 3); // pending is write 1 to clear

        var taken: usize = 0;
        while (taken < max_events_per_poll) : (taken += 1) {
            const slot = &@as([*]volatile Trb, @ptrCast(@alignCast(self.events.bytes.ptr)))[self.event_index];
            const control = slot.control;
            if (control & Trb.cycle != self.event_cycle) break;
            fence(); // the rest of the TRB was written before its cycle bit
            const trb: Trb = .{ .parameter = slot.parameter, .status = slot.status, .control = control };
            self.event_index += 1;
            if (self.event_index == ring_trbs) {
                self.event_index = 0;
                self.event_cycle ^= 1;
            }
            // Room is given back as we go, or a burst could fill the ring behind us.
            if (taken % 64 == 63) self.updateEventDequeue(0);
            self.event(trb);
            if (self.dead) return;
        }
        // Always written: bit 3 (event handler busy) must be cleared for the next interrupt.
        self.updateEventDequeue(8);

        const now = self.platform.nowNs();
        self.lookForStuck(now);
        self.lookForSilent(now);
        if (self.dead) return;
        if (self.abort_deadline) |end| {
            if (now >= end) return self.die();
        } else if (self.commands.used > 0 and now >= self.pending[self.oldest].deadline) {
            self.abort_deadline = now + abort_timeout_ns;
            // The low half may stop the ring at once, and then the high half is no longer
            // ignored but taken as the ring's address (§5.4.5): it must be the right one.
            self.write64(self.op + Op.crcr, self.commands.dma.phys | 1 << 2);
        }
        for (self.devices, 0..) |*d, index| {
            if (d.state != .open) continue;
            for (d.endpoints[1..], 1..) |*e, dci| {
                const t = e.head orelse continue;
                if (e.state != .running or now < t.hc.deadline_ns) continue;
                e.state = .stopping;
                self.endpointCommand(Trb.Type.stop_endpoint, 0, .{ .kind = .stop_endpoint, .device = @intCast(index), .dci = @intCast(dci) });
                if (self.dead) return;
            }
        }
    }

    fn updateEventDequeue(self: *Controller, busy: u64) void {
        self.write64(self.runtime + Ir.erdp, self.events.phys + @as(u64, self.event_index) * @sizeOf(Trb) | busy);
    }

    fn event(self: *Controller, trb: Trb) void {
        switch (trb.kind()) {
            Trb.Type.transfer_event => self.transferEvent(trb),
            Trb.Type.command_event => self.commandDone(trb.parameter, @truncate(trb.status >> 24), @truncate(trb.control >> 24)),
            Trb.Type.port_event => {
                const n: u8 = @truncate(trb.parameter >> 24);
                if (n >= 1 and n <= self.ports) self.changed_ports.set(n);
            },
            // Code 21: the event ring filled up and events were lost. What the queues say can
            // no longer be trusted.
            Trb.Type.controller_event => if (trb.status >> 24 == 21) self.die(),
            else => {},
        }
    }

    /// Stops the controller for good (until `restart`). It is halted and reset first, so that
    /// nothing writes to memory its owners are about to reuse; `step` goes on from here.
    fn die(self: *Controller) void {
        if (self.dead) return;
        self.dead = true;
        self.was_reset = false;
        self.opWrite(Op.usbcmd, self.opRead(Op.usbcmd) & ~(cmd_run | cmd_interrupts));
        self.enter(.halting, halt_limit);
    }

    fn enter(self: *Controller, phase: Phase, limit_ns: u64) void {
        self.phase = phase;
        self.phase_end = self.platform.nowNs() + limit_ns;
    }

    fn step(self: *Controller) void {
        const late = self.platform.nowNs() >= self.phase_end;
        switch (self.phase) {
            .running, .stopped => {},
            .halting => {
                // Off the bus: it can neither be reset nor reach memory.
                if (self.opRead(Op.usbsts) == 0xffffffff) return self.stopped();
                // A wedged controller may still accept a reset.
                if (!self.reads(Op.usbsts, sts_halted, sts_halted) and !late) return;
                self.opWrite(Op.usbcmd, cmd_reset);
                self.enter(.resetting_quietly, quiet_time);
            },
            .resetting_quietly => if (late) self.enter(.resetting, reset_limit),
            .resetting => {
                if (self.reads(Op.usbcmd, cmd_reset, 0)) self.enter(.getting_ready, reset_limit) else if (late) self.stopped();
            },
            .getting_ready => {
                self.was_reset = self.reads(Op.usbsts, sts_not_ready, 0);
                if (self.was_reset or late) self.stopped();
            },
            .starting => {
                if (self.reads(Op.usbsts, sts_halted, 0)) {
                    self.phase = .running;
                    self.dead = false;
                    self.dead_told = false;
                    self.started();
                } else if (late) {
                    self.dead = false;
                    self.dead_told = false;
                    self.die();
                }
            },
        }
    }

    fn reads(self: *const Controller, offset: usize, mask: u32, want: u32) bool {
        const v = self.opRead(offset);
        return v != 0xffffffff and v & mask == want;
    }

    /// Hands everything back.
    fn stopped(self: *Controller) void {
        self.phase = .stopped;
        if (!self.was_reset) self.platform.cutOff();
        for (self.devices) |*d| {
            for (&d.endpoints) |*e| while (e.head) |t| self.giveBack(e, t, .gone, 0);
            d.finished = null;
            d.closed = false;
        }
    }

    fn restart(self: *Controller) error{Failed}!void {
        if (self.phase != .stopped or !self.was_reset) return error.Failed;
        for (self.devices) |*d| self.freeDevice(d);
        self.slot_device = @splat(no_device);
        @memset(self.dcbaa.bytes[8..], 0);
        @memset(self.events.bytes, 0);
        @memset(self.commands.dma.bytes, 0);
        self.commands = .{ .dma = self.commands.dma };
        self.commands.at(ring_size).* = .{ .parameter = self.commands.dma.phys, .control = Trb.typeBits(Trb.Type.link) | Trb.toggle };
        self.pending = @splat(.{});
        self.oldest = 0;
        self.abort_deadline = null;
        self.changed_ports = .empty;
        self.program() catch return error.Failed;
        self.enter(.starting, start_limit);
    }

    fn nextEvent(self: *Controller) ?hcd.Event {
        // Transfers first: a device's come before the word that it has closed.
        if (self.done_head) |t| {
            self.done_head = t.hc.next;
            if (self.done_head == null) self.done_tail = null;
            t.hc.next = null;
            return .{ .transfer = t };
        }
        if (self.dead) {
            if (self.dead_told or self.phase != .stopped) return null;
            self.dead_told = true;
            return .dead;
        }
        for (self.devices, 0..) |*d, i| {
            const index: u8 = @intCast(i);
            if (d.finished) |f| {
                d.finished = null;
                return .{ .operation = .{ .device = index, .op = f.op, .status = f.status } };
            }
            if (d.closed) {
                d.* = .{};
                return .{ .operation = .{ .device = index, .op = .close, .status = .ok } };
            }
        }
        if (self.changed_ports.toggleFirstSet()) |n| return .{ .port = @intCast(n) };
        return null;
    }

    fn deadline(self: *const Controller) ?u64 {
        if (self.phase == .stopped) return null;
        if (self.phase != .running) return self.platform.nowNs() + ms;
        var first: u64 = self.abort_deadline orelse if (self.commands.used > 0) self.pending[self.oldest].deadline else std.math.maxInt(u64);
        for (self.devices) |*d| if (d.state == .open) for (d.endpoints[1..]) |*e| {
            // An endpoint in any other state waits for a command, which has its own deadline.
            if (e.state == .running) if (e.head) |t| {
                first = @min(first, t.hc.deadline_ns);
            };
        };
        if (self.may_comply) first = @min(first, self.next_look);
        return if (first == std.math.maxInt(u64)) null else first;
    }

    // ---- the vtable ----

    fn me(ctx: *anyopaque) *Controller {
        return @ptrCast(@alignCast(ctx));
    }
    fn vPortCount(ctx: *anyopaque) u8 {
        return me(ctx).ports;
    }
    fn vPortStatus(ctx: *anyopaque, port: u8) hcd.PortStatus {
        return me(ctx).portStatus(port);
    }
    fn vPortAck(ctx: *anyopaque, port: u8, c: hcd.Change) void {
        me(ctx).portAck(port, c);
    }
    fn vPortDisable(ctx: *anyopaque, port: u8) void {
        const self = me(ctx);
        self.writePort(port, self.readPort(port) & Portsc.keep | Portsc.enabled); // 1 clears it
    }
    fn vPortReset(ctx: *anyopaque, port: u8) void {
        me(ctx).portReset(port);
    }
    fn vOpen(ctx: *anyopaque, device: u8, p: hcd.DeviceParams) hcd.OpenError!void {
        return me(ctx).open(device, p);
    }
    fn vSetMaxPacket0(ctx: *anyopaque, device: u8, n: u16) hcd.OpenError!void {
        return me(ctx).setMaxPacket0(device, n);
    }
    fn vConfigure(ctx: *anyopaque, device: u8, list: []const hcd.EndpointConfig) hcd.OpenError!void {
        return me(ctx).configure(device, list);
    }
    fn vSetHubInfo(ctx: *anyopaque, device: u8, info: hcd.HubInfo) hcd.OpenError!void {
        return me(ctx).setHubInfo(device, info);
    }
    fn vRestartEndpoints(ctx: *anyopaque, device: u8, addresses: []const u8) hcd.OpenError!void {
        return me(ctx).restartEndpoints(device, addresses);
    }
    fn vClose(ctx: *anyopaque, device: u8) void {
        me(ctx).close(device);
    }
    fn vSubmit(ctx: *anyopaque, t: *hcd.Transfer) hcd.SubmitError!void {
        return me(ctx).submit(t);
    }
    fn vPoll(ctx: *anyopaque) void {
        me(ctx).poll();
    }
    fn vNextEvent(ctx: *anyopaque) ?hcd.Event {
        return me(ctx).nextEvent();
    }
    fn vDeadline(ctx: *anyopaque) ?u64 {
        return me(ctx).deadline();
    }
    fn vRestart(ctx: *anyopaque) error{Failed}!void {
        return me(ctx).restart();
    }
};

/// Device context index of an endpoint address (§4.5.1).
fn dciOf(address: u8) u8 {
    return (address & 15) * 2 + @intFromBool(address & 0x80 != 0);
}

/// The endpoint context's Interval, an exponent of 125 µs (§6.2.3.6, table 6-12).
pub fn interval(c: hcd.EndpointConfig, speed: hcd.Speed) u8 {
    if (c.kind != .interrupt) return 0;
    return switch (speed) {
        // bInterval counts frames of 1 ms: the largest power of two not above it.
        .low, .full => 3 + @as(u8, std.math.log2_int(u8, @max(c.interval, 1))),
        // bInterval is already an exponent, from 1 to 16.
        .high, .super, .super_plus => std.math.clamp(c.interval, 1, 16) - 1,
    };
}
