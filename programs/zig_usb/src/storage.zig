//! Mass storage over Bulk-Only Transport: disks as arrays of blocks.
//!
//! One command is on the wire at a time per device, which is all the transport allows. Each
//! logical unit is brought up by itself (INQUIRY, TEST UNIT READY until it is, READ CAPACITY,
//! MODE SENSE for write protection) and then serves its queue of requests in order.

const std = @import("std");
const descriptor = @import("descriptor.zig");
const hcd = @import("hcd.zig");
const platform = @import("platform.zig");
const request = @import("request.zig");
const scsi = @import("scsi.zig");
const Host = @import("host.zig").Host;
const Bind = @import("enumeration.zig").Bind;

const ms = platform.ns_per_ms;

/// Logical units served per device (a card reader has one per slot).
pub const max_luns = 8;
/// Bytes per SCSI command. Larger requests are split; many devices fail above this.
pub const max_command_bytes = 65536;

const control_timeout_ms = 5000;
const cbw_timeout_ms = 5000;
const data_timeout_ms = 30_000;
const csw_timeout_ms = 30_000;
/// A flush may have a whole cache to write.
const flush_timeout_ms = 120_000;
/// From the first TEST UNIT READY until a unit that keeps saying "not yet" is given up on.
const ready_deadline_ns = 30_000 * ms;
const no_medium_poll_ns = 2000 * ms;
/// Reset recoveries in a row before the device is reset through its port.
const max_recoveries = 3;
const max_retries = 5;

pub const Result = enum {
    pending,
    ok,
    no_medium,
    medium_error,
    write_protected,
    out_of_range,
    unsupported,
    device_error,
    /// The device was unplugged or stopped working.
    gone,
};

/// A flush that is `ok` says that every write that was `ok` before it is on the medium. One that
/// is not leaves open which of them are. A disk that may have lost writes refuses all others until
/// a flush has said so.
pub const Operation = enum { read, write, flush };

/// One disk request. The submitter keeps it, and the memory behind `buffer`, in place until
/// `done` runs (or `result` is no longer pending).
pub const Request = struct {
    op: Operation,
    lba: u64 = 0,
    blocks: u32 = 0,
    /// Bus address of `blocks * block_size` physically contiguous bytes.
    buffer: u64 = 0,
    done: ?*const fn (*Request) void = null,
    context: ?*anyopaque = null,

    result: Result = .pending,
    /// Blocks known to be transferred, also when the request failed part way.
    completed: u32 = 0,
    next: ?*Request = null,
};

pub const SubmitError = error{ NoDisk, OutOfRange, WriteProtected };

pub const DiskInfo = struct {
    disk: u8,
    device: u8,
    lun: u8,
    blocks: u64,
    block_size: u32,
    write_protected: bool,
    removable: bool,
    vendor: [8]u8,
    vendor_len: u8,
    product: [16]u8,
    product_len: u8,
};

const Lun = struct {
    state: State = .unused,
    wait_until: u64 = 0,
    give_up_at: u64 = 0,
    retries: u8 = 0,
    started: bool = false,
    inquiry: scsi.Inquiry = undefined,
    capacity: scsi.Capacity = .{ .blocks = 0, .block_size = 0 },
    write_protected: bool = false,
    /// Blocks were written since the last flush.
    unflushed: bool = false,
    /// Some of those may be gone, and no flush has said so yet.
    lost: bool = false,
    head: ?*Request = null,
    tail: ?*Request = null,

    const State = enum { unused, inquiry, spinning, start_unit, capacity, capacity_long, mode, ready, no_medium };

    fn hasWork(self: *const Lun, now: u64) bool {
        return switch (self.state) {
            .unused => false,
            .ready => self.head != null and now >= self.wait_until,
            else => now >= self.wait_until,
        };
    }
};

pub const Storage = struct {
    state: State = .free,
    index: u8 = 0,
    device: u8 = 0,
    interface: u8 = 0,
    in: u8 = 0,
    out: u8 = 0,
    phase: Phase = .idle,
    luns: [max_luns]Lun = @splat(.{}),
    lun: u8 = 0,
    /// The command on the wire is REQUEST SENSE for the one before it.
    sensing: bool = false,
    /// The command that it is about was failed by the disk, not lost on the bus.
    refused: bool = false,
    command: scsi.Command = undefined,
    data: u64 = 0,
    data_actual: u32 = 0,
    csw_retried: bool = false,
    /// All the data of the command REQUEST SENSE asks about went over.
    whole: bool = false,
    /// What it says of bytes that did not move is of no use.
    misstates: bool = false,
    recoveries: u8 = 0,
    tag: u32 = 0,
    blocks: u16 = 0,

    transfer: hcd.Transfer = .{},
    /// Command wrapper, status wrapper, and small data (inquiry, sense, capacity, mode).
    dma: ?platform.Dma = null,

    pub const State = enum { free, running, stopped };
    const Phase = enum { idle, max_lun, command, data, clear_data, status, clear_status, reset, reset_in, reset_out, restart, restarting };
    const Outcome = enum { passed, failed, broken };

    const cbw_at = 0;
    const csw_at = 64;
    const small_at = 256;
    const small_len = 256;

    pub fn start(self: *Storage, host: *Host, index: u8, device: u8, b: Bind) error{OutOfDma}!void {
        const dma = try host.platform.dmaAlloc(small_at + small_len, 64);
        self.* = .{
            .state = .running,
            .index = index,
            .device = device,
            .interface = b.interface.number,
            .in = b.in.address,
            .out = b.out.?.address,
            .dma = dma,
            .phase = .max_lun,
        };
        self.control(host, request.getMaxLun(self.interface));
    }

    pub fn stop(self: *Storage, host: *Host) void {
        self.state = .stopped;
        for (&self.luns, 0..) |*l, i| if (l.state == .ready) {
            host.emit(.{ .disk_removed = .{ .disk = self.diskId(@intCast(i)) } });
        };
    }

    /// Every transfer has come back, so the memory behind the requests is theirs again.
    pub fn release(self: *Storage, host: *Host) void {
        var luns = self.luns;
        if (self.dma) |d| host.platform.dmaFree(d);
        self.* = .{};
        for (&luns) |*l| while (l.head) |r| finish(l, r, .gone);
    }

    fn diskId(self: *const Storage, lun: u8) u8 {
        return self.index * max_luns + lun;
    }

    pub fn submitRequest(self: *Storage, host: *Host, lun: u8, r: *Request) SubmitError!void {
        _ = host;
        const l = &self.luns[lun];
        if (self.state != .running or l.state != .ready) return error.NoDisk;
        if (r.op != .flush) {
            if (r.blocks == 0 or r.lba >= l.capacity.blocks or r.blocks > l.capacity.blocks - r.lba) return error.OutOfRange;
            if (r.op == .write and l.write_protected) return error.WriteProtected;
        }
        r.result = .pending;
        r.completed = 0;
        r.next = null;
        if (l.tail) |t| t.next = r else l.head = r;
        l.tail = r;
    }

    fn finish(l: *Lun, r: *Request, result: Result) void {
        l.head = r.next;
        if (l.head == null) l.tail = null;
        l.retries = 0;
        r.next = null;
        r.result = result;
        if (r.done) |f| f(r);
    }

    // ---- choosing the next command ----

    pub fn tick(self: *Storage, host: *Host) void {
        if (self.state != .running) return;
        if (self.phase == .restart) return self.restartPipes(host);
        if (self.phase != .idle) return;
        // Round robin, so one busy unit does not starve its neighbours.
        for (1..max_luns + 1) |n| {
            const i: u8 = @intCast((self.lun + n) % max_luns);
            if (!self.luns[i].hasWork(host.now)) continue;
            self.lun = i;
            self.next(host);
            if (self.phase != .idle) return;
        }
    }

    pub fn timed(self: *const Storage) bool {
        if (self.state != .running) return false;
        if (self.phase == .restart) return true;
        if (self.phase != .idle) return false; // the controller times the transfer
        for (&self.luns) |*l| switch (l.state) {
            .unused => {},
            .ready => if (l.head != null) return true,
            else => return true,
        };
        return false;
    }

    fn next(self: *Storage, host: *Host) void {
        const l = &self.luns[self.lun];
        const small = self.dma.?.phys + small_at;
        switch (l.state) {
            .unused => {},
            .inquiry => self.issue(host, scsi.inquiry(), small),
            .spinning, .no_medium => self.issue(host, scsi.testUnitReady(), 0),
            .start_unit => self.issue(host, scsi.startUnit(), 0),
            .capacity => self.issue(host, scsi.readCapacity10(), small),
            .capacity_long => self.issue(host, scsi.readCapacity16(), small),
            .mode => self.issue(host, scsi.modeSense(), small),
            .ready => {
                const r = l.head orelse return;
                if (l.lost and r.op != .read) return refuse(l, r);
                if (r.op == .flush) return self.issue(host, scsi.synchronizeCache(), 0);
                const size = l.capacity.block_size;
                self.blocks = @intCast(@min(r.blocks - r.completed, max_command_bytes / size));
                self.issue(host, scsi.transfer(r.op == .write, r.lba + r.completed, self.blocks, size), r.buffer + @as(u64, r.completed) * size);
            },
        }
    }

    fn refuse(l: *Lun, r: *Request) void {
        if (r.op == .flush) {
            // One that waits behind it answers for the same writes.
            var q = r.next;
            while (q) |other| : (q = other.next) if (other.op == .flush) break;
            if (q == null) {
                l.lost = false;
                l.unflushed = false;
            }
        }
        finish(l, r, .device_error);
    }

    // ---- the transport ----

    fn issue(self: *Storage, host: *Host, c: scsi.Command, data: u64) void {
        self.command = c;
        self.data = data;
        self.data_actual = 0;
        self.csw_retried = false;
        self.tag +%= 1;
        const cbw = scsi.encodeCbw(self.tag, @intCast(self.lun), &c);
        @memcpy(self.dma.?.bytes[cbw_at..][0..cbw.len], &cbw);
        self.phase = .command;
        self.bulk(host, self.out, self.dma.?.phys + cbw_at, cbw.len, cbw_timeout_ms);
    }

    fn bulk(self: *Storage, host: *Host, endpoint: u8, buffer: u64, length: u32, timeout_ms: u32) void {
        self.transfer = .{
            .device = self.device,
            .endpoint = endpoint,
            .buffer = buffer,
            .length = length,
            .timeout_ms = timeout_ms,
            .owner = .{ .storage = self.index },
        };
        host.submit(&self.transfer) catch host.deviceFailed(self.device);
    }

    fn control(self: *Storage, host: *Host, setup: hcd.Setup) void {
        self.transfer = .{
            .device = self.device,
            .setup = setup,
            .buffer = self.dma.?.phys + small_at,
            .length = setup.length,
            .timeout_ms = control_timeout_ms,
            .owner = .{ .storage = self.index },
        };
        host.submit(&self.transfer) catch host.deviceFailed(self.device);
    }

    fn readStatus(self: *Storage, host: *Host) void {
        self.phase = .status;
        const timeout: u32 = if (self.command.cdb[0] == scsi.Op.synchronize_cache10) flush_timeout_ms else csw_timeout_ms;
        self.bulk(host, self.in, self.dma.?.phys + csw_at, scsi.csw_len, timeout);
    }

    /// Reset recovery (Bulk-Only Transport §5.3.4): class reset, then both halts cleared. That
    /// starts the device's data toggles over, so the controller's have to follow.
    fn recover(self: *Storage, host: *Host) void {
        self.recoveries += 1;
        if (self.recoveries > max_recoveries) return host.deviceFailed(self.device);
        self.phase = .reset;
        self.control(host, request.massStorageReset(self.interface));
    }

    pub fn onTransfer(self: *Storage, host: *Host) void {
        const t = &self.transfer;
        if (self.state != .running or t.status == .gone) return;
        const ok = t.status == .ok;
        switch (self.phase) {
            .idle, .restart, .restarting => {},
            .max_lun => {
                // Devices with one unit may stall this (§3.2).
                var last: u8 = 0;
                if (ok and t.actual == 1) last = self.dma.?.bytes[small_at];
                if (last > 15) last = 0;
                for (self.luns[0..@min(last + 1, max_luns)]) |*l| l.state = .inquiry;
                self.lun = max_luns - 1;
                self.phase = .idle;
            },
            .command => {
                if (!ok or t.actual != scsi.cbw_len) return self.recover(host);
                if (self.command.length == 0) return self.readStatus(host);
                self.phase = .data;
                self.bulk(host, if (self.command.direction == .in) self.in else self.out, self.data, self.command.length, data_timeout_ms);
            },
            .data => {
                self.data_actual = t.actual;
                if (ok) return self.readStatus(host);
                if (t.status != .stalled) return self.recover(host);
                self.phase = .clear_data;
                self.control(host, request.clearEndpointHalt(t.endpoint));
            },
            .clear_data => if (ok) self.readStatus(host) else self.recover(host),
            .status => {
                if (t.status == .stalled and !self.csw_retried) {
                    self.csw_retried = true;
                    self.phase = .clear_status;
                    return self.control(host, request.clearEndpointHalt(self.in));
                }
                if (!ok) return self.recover(host);
                const csw = scsi.decodeCsw(self.dma.?.bytes[csw_at..][0..t.actual], self.tag, self.command.length) catch
                    return self.recover(host);
                self.recoveries = 0;
                self.data_actual = @min(self.data_actual, self.command.length - self.takenBack(csw.status == .passed, csw.residue));
                self.phase = .idle;
                self.commandDone(host, if (csw.status == .passed) .passed else .failed);
            },
            .clear_status => if (ok) self.readStatus(host) else self.recover(host),
            .reset => {
                if (!ok) return host.deviceFailed(self.device);
                self.phase = .reset_in;
                self.control(host, request.clearEndpointHalt(self.in));
            },
            .reset_in => {
                if (!ok) return host.deviceFailed(self.device);
                self.phase = .reset_out;
                self.control(host, request.clearEndpointHalt(self.out));
            },
            .reset_out => {
                if (!ok) return host.deviceFailed(self.device);
                self.restartPipes(host);
            },
        }
    }

    /// How many of the bytes that came were not meant. Many sticks say so of all, with every
    /// command. One that says it of its own size, which is whole and makes sense, does not know.
    fn takenBack(self: *Storage, passed: bool, residue: u32) u32 {
        if (self.misstates) return 0;
        if (residue == 0 or !passed or self.data_actual != self.command.length) return residue;
        switch (self.command.cdb[0]) {
            // Its own length is in it. Of other commands this says nothing.
            scsi.Op.inquiry => {
                const said = @as(u32, self.dma.?.bytes[small_at + 4]) + 5;
                if (said > self.command.length - residue) return self.command.length -| said;
            },
            scsi.Op.read_capacity10 => if (scsi.parseCapacity10(self.dma.?.bytes[small_at..][0..self.data_actual])) |_| {
                self.misstates = true;
                return 0;
            } else |_| {},
            else => {},
        }
        return residue;
    }

    fn restartPipes(self: *Storage, host: *Host) void {
        self.phase = .restarting;
        host.hc.restartEndpoints(self.device, &.{ self.in, self.out }) catch |e| switch (e) {
            // Another interface of the device has the controller's ear; `tick` tries again.
            error.Busy => self.phase = .restart,
            else => host.deviceFailed(self.device),
        };
    }

    pub fn onRestarted(self: *Storage, host: *Host, ok: bool) void {
        if (self.state != .running or self.phase != .restarting) return;
        if (!ok) return host.deviceFailed(self.device);
        self.phase = .idle;
        self.commandDone(host, .broken);
    }

    // ---- what a command's end means ----

    fn commandDone(self: *Storage, host: *Host, outcome: Outcome) void {
        const l = &self.luns[self.lun];
        const small = self.dma.?.bytes[small_at..][0..@min(self.data_actual, small_len)];
        if (self.sensing) {
            self.sensing = false;
            const sense = if (outcome == .passed) scsi.Sense.parse(small) orelse scsi.Sense.none else scsi.Sense.none;
            // The disk says it once. When the answer went astray, it may have been that.
            const flushing = l.state == .ready and l.head != null and l.head.?.op == .flush;
            if (l.unflushed and (outcome != .passed or sense.losesWrites() or flushing and sense.endsFlush(self.refused))) l.lost = true;
            return self.onSense(host, l, sense.meaning());
        }
        switch (outcome) {
            .passed => {},
            .broken => {
                if (l.state != .ready or !l.unflushed) return self.onSense(host, l, .retry);
                // What the disk had to say of its cache may have gone with the command.
                self.whole = false;
                self.refused = false;
                self.sensing = true;
                return self.issue(host, scsi.requestSense(), self.dma.?.phys + small_at);
            },
            .failed => {
                // Write protection is asked for, not required; the sense is of no interest.
                if (l.state == .mode) return self.ready(host, l, false);
                self.whole = self.data_actual == self.command.length;
                self.refused = true;
                self.sensing = true;
                return self.issue(host, scsi.requestSense(), self.dma.?.phys + small_at);
            },
        }
        switch (l.state) {
            .unused => {},
            .inquiry => {
                l.inquiry = scsi.Inquiry.parse(small) orelse return drop(l);
                switch (l.inquiry.device_type) {
                    0x00, 0x05, 0x07, 0x0e => {},
                    else => return drop(l),
                }
                self.probe(host, l);
            },
            .spinning, .no_medium => advance(l, .capacity),
            .start_unit => {
                advance(l, .spinning);
                l.wait_until = host.now + 100 * ms;
            },
            .capacity => l.capacity = scsi.parseCapacity10(small) catch |e| return self.capacityError(host, l, e),
            .capacity_long => l.capacity = scsi.parseCapacity16(small) catch |e| return self.capacityError(host, l, e),
            .mode => return self.ready(host, l, scsi.writeProtected(small) orelse false),
            .ready => return self.requestDone(host, l),
        }
        if (l.capacity.blocks != 0) advance(l, .mode);
    }

    fn capacityError(self: *Storage, host: *Host, l: *Lun, e: scsi.CapacityError) void {
        switch (e) {
            error.NeedLong => advance(l, .capacity_long),
            error.Short => self.onSense(host, l, .retry),
            error.Unsupported => drop(l),
        }
    }

    fn advance(l: *Lun, state: Lun.State) void {
        l.state = state;
        l.retries = 0;
        l.wait_until = 0;
    }

    fn drop(l: *Lun) void {
        l.state = .unused;
    }

    fn probe(_: *Storage, host: *Host, l: *Lun) void {
        advance(l, .spinning);
        l.started = false;
        l.capacity = .{ .blocks = 0, .block_size = 0 };
        l.unflushed = false;
        l.lost = false;
        l.give_up_at = host.now + ready_deadline_ns;
    }

    fn ready(self: *Storage, host: *Host, l: *Lun, protected: bool) void {
        advance(l, .ready);
        l.write_protected = protected or l.inquiry.device_type == 0x05;
        host.emit(.{ .disk_added = .{
            .disk = self.diskId(self.lun),
            .device = self.device,
            .lun = self.lun,
            .blocks = l.capacity.blocks,
            .block_size = l.capacity.block_size,
            .write_protected = l.write_protected,
            .removable = l.inquiry.removable,
            .vendor = l.inquiry.vendor,
            .vendor_len = l.inquiry.vendor_len,
            .product = l.inquiry.product,
            .product_len = l.inquiry.product_len,
        } });
    }

    fn requestDone(self: *Storage, host: *Host, l: *Lun) void {
        const r = l.head orelse return;
        if (r.op == .flush) {
            l.unflushed = false;
            return finish(l, r, .ok);
        }
        // "Passed" with bytes missing is not a finished read or write.
        if (self.data_actual != self.command.length) return self.onSense(host, l, .retry);
        r.completed += self.blocks;
        if (r.op == .write) l.unflushed = true;
        l.retries = 0;
        if (r.completed == r.blocks) finish(l, r, .ok);
    }

    fn onSense(self: *Storage, host: *Host, l: *Lun, meaning: scsi.Sense.Meaning) void {
        if (l.state == .ready) return self.requestFailed(host, l, meaning);
        switch (meaning) {
            .no_medium => {
                advance(l, .no_medium);
                l.capacity = .{ .blocks = 0, .block_size = 0 };
                l.wait_until = host.now + no_medium_poll_ns;
                return;
            },
            .stopped => if (!l.started and l.state == .spinning) {
                l.started = true;
                advance(l, .start_unit);
                return;
            },
            else => {},
        }
        switch (l.state) {
            .no_medium => if (meaning == .medium_changed or meaning == .becoming_ready) {
                self.probe(host, l);
            } else {
                l.wait_until = host.now + no_medium_poll_ns;
            },
            .spinning, .start_unit => {
                l.state = .spinning;
                if (host.now >= l.give_up_at) return drop(l);
                l.wait_until = host.now + 100 * ms;
            },
            else => {
                l.retries += 1;
                if (l.retries > max_retries) {
                    if (l.state == .mode) return self.ready(host, l, false);
                    return drop(l);
                }
                l.wait_until = host.now + 50 * ms;
            },
        }
    }

    fn requestFailed(self: *Storage, host: *Host, l: *Lun, meaning: scsi.Sense.Meaning) void {
        const r = l.head orelse return;
        const result: Result = switch (meaning) {
            .good => {
                self.data_actual = if (self.whole) self.command.length else 0;
                return self.requestDone(host, l);
            },
            .retry, .becoming_ready, .stopped => {
                l.retries += 1;
                if (l.retries <= max_retries) {
                    l.wait_until = host.now + (if (meaning == .retry) @as(u64, 10) else 200) * ms;
                    return;
                }
                return finish(l, r, .device_error);
            },
            .no_medium, .medium_changed => {
                // The blocks asked for belong to a medium that is no longer there.
                const disk = self.diskId(self.lun);
                self.probe(host, l);
                host.emit(.{ .disk_removed = .{ .disk = disk } });
                while (l.head) |q| finish(l, q, .no_medium);
                return;
            },
            .medium_error => .medium_error,
            .write_protected => .write_protected,
            .out_of_range => .out_of_range,
            .unsupported => if (r.op == .flush) .ok else .unsupported,
            .failed => .device_error,
        };
        finish(l, r, result);
    }
};
