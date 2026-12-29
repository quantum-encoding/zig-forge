//! The host controller interface: what the USB core asks of a controller, and what a controller
//! reports back. `xhci.Controller` implements it for hardware; the tests implement it with a
//! scripted controller.
//!
//! Everything is asynchronous. A call either refuses at once with an error, or starts work whose
//! end arrives through `nextEvent`. No call delivers an event from inside itself, so the core
//! never re-enters.

const std = @import("std");

pub const Speed = enum {
    low,
    full,
    high,
    super,
    super_plus,

    pub fn isSuper(self: Speed) bool {
        return self == .super or self == .super_plus;
    }
};

/// The eight bytes that start a control transfer (USB 2.0 §9.3).
pub const Setup = struct {
    request_type: u8,
    request: u8,
    value: u16 = 0,
    index: u16 = 0,
    length: u16 = 0,

    pub fn encode(self: Setup) [8]u8 {
        var b: [8]u8 = undefined;
        b[0] = self.request_type;
        b[1] = self.request;
        std.mem.writeInt(u16, b[2..4], self.value, .little);
        std.mem.writeInt(u16, b[4..6], self.index, .little);
        std.mem.writeInt(u16, b[6..8], self.length, .little);
        return b;
    }

    pub fn decode(b: [8]u8) Setup {
        return .{
            .request_type = b[0],
            .request = b[1],
            .value = std.mem.readInt(u16, b[2..4], .little),
            .index = std.mem.readInt(u16, b[4..6], .little),
            .length = std.mem.readInt(u16, b[6..8], .little),
        };
    }

    pub fn isIn(self: Setup) bool {
        return self.request_type & 0x80 != 0;
    }
};

pub const Status = enum {
    /// Not submitted, or not finished.
    pending,
    /// Done; `actual` may be less than asked (a short packet ends a transfer).
    ok,
    /// The endpoint returned STALL. On a bulk or interrupt endpoint the device side stays
    /// halted until CLEAR_FEATURE(ENDPOINT_HALT).
    stalled,
    /// CRC, bit stuffing, no response, or another bus error after the controller's retries.
    bus_error,
    /// The device sent more than was asked for.
    babble,
    timed_out,
    /// The device or the controller went away.
    gone,
    /// The controller reported something this driver has no better name for.
    controller_error,
};

/// One transfer. The memory belongs to the submitter and must stay put, with `buf` valid, until
/// the transfer comes back through an event.
pub const Transfer = struct {
    /// The core's device index, as given to `open`.
    device: u8 = 0,
    /// Endpoint address; 0 for the control endpoint.
    endpoint: u8 = 0,
    /// Set for a control transfer. `setup.length` must equal `length`.
    setup: ?Setup = null,
    /// Bus address of the data. Ignored when `length` is 0.
    buffer: u64 = 0,
    length: u32 = 0,
    /// Counted from `submit`, and acted on once it is this transfer's turn on its endpoint.
    /// 0 waits for ever (an interrupt endpoint has nothing to say until it does).
    timeout_ms: u32 = 0,

    status: Status = .pending,
    actual: u32 = 0,
    /// True from an accepted `submit` until its event has been taken.
    busy: bool = false,

    /// The core's routing: which driver instance this belongs to.
    owner: Owner = .none,

    // An error ends the one transfer. Those queued behind it on its endpoint are still tried.

    /// Private to the controller.
    hc: Private = .{},

    pub const Owner = union(enum) {
        none,
        enumeration,
        hub_control: u8,
        hub_status: u8,
        hid_control: u8,
        hid_input: u8,
        storage: u8,
        net_control: u8,
        net_notify: u8,
        net_in: Part,
        net_out: Part,
        net_out_end: Part,

        /// One of several transfers of a card.
        pub const Part = struct { card: u8, n: u8 };
    };

    pub const Private = struct {
        next: ?*Transfer = null,
        deadline_ns: u64 = 0,
        first: u16 = 0,
        count: u16 = 0,
        /// Bytes known to have moved when a short packet ended the data stage early.
        short: ?u32 = null,
    };

    pub fn isIn(self: *const Transfer) bool {
        if (self.setup) |s| return s.isIn();
        return self.endpoint & 0x80 != 0;
    }
};

pub const DeviceParams = struct {
    speed: Speed,
    /// 1-based root port this device hangs from, through hubs or not.
    root_port: u8,
    /// Hub ports below the root port, four bits a tier, nearest the root lowest (xHCI §8.9).
    route: u20 = 0,
    /// The high-speed hub that translates for a low- or full-speed device: its device index and
    /// the port on it.
    tt: ?struct { hub: u8, port: u8 } = null,
    /// Assumed until the device descriptor says otherwise.
    max_packet0: u16,
};

pub const EndpointConfig = struct {
    address: u8,
    kind: @import("descriptor.zig").TransferType,
    max_packet: u16,
    /// bInterval as the device sent it.
    interval: u8,
    /// Packets per burst, less one (SuperSpeed companion), or extra transactions per
    /// microframe (high-speed periodic).
    max_burst: u8 = 0,
    bytes_per_interval: u16 = 0,
};

pub const HubInfo = struct {
    ports: u8,
    think_time: u2,
    multi_tt: bool = false,
};

pub const PortStatus = struct {
    connected: bool = false,
    enabled: bool = false,
    resetting: bool = false,
    over_current: bool = false,
    powered: bool = false,
    speed: Speed = .full,
    /// A SuperSpeed link trains by itself and is enabled without a reset.
    superspeed_port: bool = false,
    /// A SuperSpeed link that failed, or never came up. The port itself says that nothing is
    /// connected (xHCI §4.19.1.2, USB 3.2 §10.3.1), and only a warm reset brings the device back:
    /// it is given as `connected`.
    stuck: bool = false,
    changed: Change = .{},
};

pub const Change = packed struct(u8) {
    connect: bool = false,
    enable: bool = false,
    reset: bool = false,
    over_current: bool = false,
    /// Link state, configuration error, suspend: acknowledged, otherwise ignored.
    other: bool = false,
    _: u3 = 0,

    pub fn any(self: Change) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

pub const Operation = enum { open, set_max_packet0, configure, hub_info, restart_endpoints, close };

pub const Event = union(enum) {
    /// Something about this 1-based root port changed.
    port: u8,
    operation: struct { device: u8, op: Operation, status: Status },
    transfer: *Transfer,
    /// The controller stopped and has let go of all memory. Every transfer has been returned as
    /// `.gone`; `restart` is the way back.
    dead,
};

pub const SubmitError = error{
    /// No such open device or endpoint, or a length that does not fit the endpoint.
    Invalid,
    /// The endpoint's queue is full.
    Busy,
    /// The controller is dead.
    Gone,
};

pub const OpenError = error{ OutOfDma, Busy, Gone, Invalid };

pub const Controller = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        portCount: *const fn (*anyopaque) u8,
        portStatus: *const fn (*anyopaque, port: u8) PortStatus,
        /// Clears the given change bits.
        portAck: *const fn (*anyopaque, port: u8, Change) void,
        /// Starts a reset; its end shows in `portStatus` (and as a `.port` event).
        portReset: *const fn (*anyopaque, port: u8) void,
        /// Switches a USB 2 port off until its next reset.
        portDisable: *const fn (*anyopaque, port: u8) void,
        /// Gives the device a slot and an address. Ends with `.open`.
        open: *const fn (*anyopaque, device: u8, DeviceParams) OpenError!void,
        setMaxPacket0: *const fn (*anyopaque, device: u8, u16) OpenError!void,
        /// Makes these endpoints usable, replacing none (called once per device).
        configure: *const fn (*anyopaque, device: u8, []const EndpointConfig) OpenError!void,
        setHubInfo: *const fn (*anyopaque, device: u8, HubInfo) OpenError!void,
        /// Starts the data toggles (USB 3: sequence numbers) of these endpoints over, to match a
        /// device whose halts were just cleared (USB 2.0 §9.4.5). Refused as `Busy` while one
        /// of them has a transfer.
        restartEndpoints: *const fn (*anyopaque, device: u8, addresses: []const u8) OpenError!void,
        /// Ends every transfer of the device as `.gone` and frees its slot. Always accepted;
        /// ends with `.close`, after which the index may be used again.
        close: *const fn (*anyopaque, device: u8) void,
        submit: *const fn (*anyopaque, *Transfer) SubmitError!void,
        /// Takes in what the hardware reports and runs timeouts.
        poll: *const fn (*anyopaque) void,
        nextEvent: *const fn (*anyopaque) ?Event,
        /// When `poll` must next run even if nothing is heard, to time something out. Null
        /// when nothing outstanding has a deadline.
        deadline: *const fn (*anyopaque) ?u64,
        /// Resets a dead controller. All devices are forgotten; every transfer must have been
        /// taken back first.
        restart: *const fn (*anyopaque) error{Failed}!void,
    };

    pub fn portCount(self: Controller) u8 {
        return self.vtable.portCount(self.ctx);
    }
    pub fn portStatus(self: Controller, port: u8) PortStatus {
        return self.vtable.portStatus(self.ctx, port);
    }
    pub fn portAck(self: Controller, port: u8, c: Change) void {
        self.vtable.portAck(self.ctx, port, c);
    }
    pub fn portDisable(self: Controller, port: u8) void {
        self.vtable.portDisable(self.ctx, port);
    }
    pub fn portReset(self: Controller, port: u8) void {
        self.vtable.portReset(self.ctx, port);
    }
    pub fn open(self: Controller, device: u8, p: DeviceParams) OpenError!void {
        return self.vtable.open(self.ctx, device, p);
    }
    pub fn setMaxPacket0(self: Controller, device: u8, mps: u16) OpenError!void {
        return self.vtable.setMaxPacket0(self.ctx, device, mps);
    }
    pub fn configure(self: Controller, device: u8, eps: []const EndpointConfig) OpenError!void {
        return self.vtable.configure(self.ctx, device, eps);
    }
    pub fn setHubInfo(self: Controller, device: u8, info: HubInfo) OpenError!void {
        return self.vtable.setHubInfo(self.ctx, device, info);
    }
    pub fn restartEndpoints(self: Controller, device: u8, addresses: []const u8) OpenError!void {
        return self.vtable.restartEndpoints(self.ctx, device, addresses);
    }
    pub fn close(self: Controller, device: u8) void {
        self.vtable.close(self.ctx, device);
    }
    pub fn submit(self: Controller, t: *Transfer) SubmitError!void {
        return self.vtable.submit(self.ctx, t);
    }
    pub fn poll(self: Controller) void {
        self.vtable.poll(self.ctx);
    }
    pub fn nextEvent(self: Controller) ?Event {
        return self.vtable.nextEvent(self.ctx);
    }
    pub fn deadline(self: Controller) ?u64 {
        return self.vtable.deadline(self.ctx);
    }
    pub fn restart(self: Controller) error{Failed}!void {
        return self.vtable.restart(self.ctx);
    }
};
