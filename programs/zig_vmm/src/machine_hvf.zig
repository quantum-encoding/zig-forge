//! The arm64 machine on macOS's Hypervisor.framework: RAM, processors, the bus, and the
//! threads.
//!
//! One thread makes and runs each virtual processor, as the framework demands, and the
//! caller's thread (`serve`) waits for input. All devices are behind one lock. The GICv3
//! and the timers are the framework's. The bus is laid out as QEMU's `virt` machine.

const std = @import("std");
const c = std.c;
const hvf = @import("hvf.zig");
const layout = @import("layout_arm64.zig");
const memory = @import("memory.zig");
const boot = @import("boot_arm64.zig");
const virtio = @import("virtio.zig");
const Slot = @import("virtio_mmio.zig").Slot;
const slot_size = @import("virtio_mmio.zig").size;
const pl011 = @import("pl011.zig");
const Psci = @import("psci.zig").Psci;
const Access = @import("abort.zig").Access;
const Block = @import("blk.zig").Block;
const Store = @import("blk.zig").Store;
const Net = @import("net.zig").Net;
const console = @import("console.zig");
const Console = console.Console;
const Rng = @import("rng.zig").Rng;
const Input = @import("input.zig").Input;
const lock = @import("lock.zig");

pub const max_disks = 4;

pub const Disk = struct {
    fd: c.fd_t,
    bytes: u64,
    read_only: bool,
    name: []const u8,
};

pub const Options = struct {
    /// Bytes of RAM, a multiple of 2 MiB.
    memory: u64,
    cpus: u8 = 1,
    disks: []const Disk = &.{},
    /// A network card whose link is down.
    unplugged_card: bool = false,
    mac: [6]u8 = @splat(0),
    /// virtio-mmio in the version from before 1.0.
    legacy: bool = false,
    /// Input goes to the virtio console and not to the serial port.
    virtio_input: bool = false,
    input: ?c.fd_t = 0,
    output: c.fd_t = 1,
};

pub const Stop = union(enum) {
    off,
    reset,
    /// The guest did something the machine cannot answer: the syndrome and the address.
    failed: struct { reason: u64, detail: u64 },
    /// Ctrl-A x.
    quit,
};

pub const Error = error{
    /// Not on Apple silicon with macOS 15 or later.
    NoHypervisor,
    /// The program is not signed with the entitlement com.apple.security.hypervisor.
    NotEntitled,
    HypervisorRefused,
    TooMuchMemory,
    TooManyCpus,
    TooManyDisks,
    OutOfMemory,
    NoThread,
    SandboxFailed,
} || boot.Error;

/// Write everything, or give up on a descriptor that does not take it.
fn writeAll(fd: c.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n > 0) {
            rest = rest[@intCast(n)..];
        } else switch (c.errno(n)) {
            .INTR => {},
            .AGAIN => {
                var p = [1]c.pollfd{.{ .fd = fd, .events = c.POLL.OUT, .revents = 0 }};
                _ = c.poll(&p, 1, -1);
            },
            else => return,
        }
    }
}

const DiskFile = struct {
    fd: c.fd_t,
    block: Block,

    fn of(ctx: *anyopaque) *DiskFile {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, offset: u64, buffer: []u8) error{Failed}!void {
        var done: usize = 0;
        while (done < buffer.len) {
            const n = c.pread(of(ctx).fd, buffer.ptr + done, buffer.len - done, @intCast(offset + done));
            if (n > 0) {
                done += @intCast(n);
            } else if (n == 0 or c.errno(n) != .INTR) return error.Failed;
        }
    }
    fn write(ctx: *anyopaque, offset: u64, buffer: []const u8) error{Failed}!void {
        var done: usize = 0;
        while (done < buffer.len) {
            const n = c.pwrite(of(ctx).fd, buffer.ptr + done, buffer.len - done, @intCast(offset + done));
            if (n > 0) {
                done += @intCast(n);
            } else if (n == 0 or c.errno(n) != .INTR) return error.Failed;
        }
    }
    fn sync(ctx: *anyopaque) error{Failed}!void {
        // fsync(2) leaves the data in the drive's cache; this does not. Not every file
        // system has it.
        if (c.fcntl(of(ctx).fd, c.F.FULLFSYNC) != -1) return;
        if (c.fsync(of(ctx).fd) != 0) return error.Failed;
    }
};

const darwin = struct {
    // sandbox.h. Deprecated in favour of the App Sandbox, which needs a signed bundle.
    extern "c" fn sandbox_init(profile: [*:0]const u8, flags: u64, message: *?[*:0]u8) c_int;
    /// No files, no network, no other processes. Descriptors that are open stay usable. (Of
    /// the profiles with a name, macOS 27 kills a process that asks for pure-computation.)
    const nothing = "(version 1)(deny default)";

    // libproc.h
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;
    const PROC_PIDLISTFDS = 1;
    const FdInfo = extern struct { fd: i32, type: u32 };
};

pub const Machine = struct {
    options: Options,
    hv: hvf.Api,
    wake: [2]c.fd_t,
    mem: memory.Memory = .{},
    lock: lock.Lock = .{},
    gate: lock.Gate = .{},
    /// Never opens: where a processor that has stopped waits for the process to end.
    never: lock.Gate = .{},
    arrived: std.atomic.Value(u32) = .init(0),
    all_arrived: lock.Gate = .{},
    /// A processor could not be made.
    missing: std.atomic.Value(bool) = .init(false),
    stop: ?Stop = null,

    psci: Psci,
    entry: boot.Entry = undefined,
    /// For each processor: opens when it is told to start.
    starts: [layout.max_cpus]lock.Gate = @splat(.{}),
    uart: pl011.Pl011,
    slots: [max_disks + 3]Slot = undefined,
    slot_count: u5 = 0,

    disks: [max_disks]DiskFile = undefined,
    network: Net = undefined,
    console: Console = undefined,
    console_slot: *Slot = undefined,
    rng: Rng = undefined,
    typed: Input = .{},

    /// Make the machine in place, with `in` loaded and nothing running. A process can have
    /// one machine, and is expected to end with it.
    pub fn init(m: *Machine, options: Options, in: boot.Input) Error!void {
        if (options.memory < layout.min_memory) return error.NotEnoughMemory;
        if (options.memory > layout.max_memory) return error.TooMuchMemory;
        if (options.cpus == 0 or options.cpus > layout.max_cpus) return error.TooManyCpus;
        if (options.disks.len > max_disks) return error.TooManyDisks;

        const hv = hvf.Api.load() orelse return error.NoHypervisor;
        var wake: [2]c.fd_t = undefined;
        if (c.pipe(&wake) != 0) return error.OutOfMemory;
        for (wake) |fd| _ = c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        m.* = .{
            .options = options,
            .hv = hv,
            .wake = wake,
            .psci = .{ .cpus = options.cpus, .ram_end = layout.ram + options.memory },
            .uart = .{ .ctx = m, .write = output, .level = uartLevel },
        };
        switch (hv.hv_vm_create(null)) {
            hvf.success => {},
            hvf.denied => return error.NotEntitled,
            else => return error.HypervisorRefused,
        }
        const gic = hv.hv_gic_config_create();
        try must(hv.hv_gic_config_set_distributor_base(gic, layout.gic_distributor));
        try must(hv.hv_gic_config_set_redistributor_base(gic, layout.gic_redistributors));
        try must(hv.hv_gic_create(gic));

        try m.addMemory(options.memory);
        m.entry = try boot.load(&m.mem, in);
        m.psci.states[0] = .{ .pending = .{ .pc = m.entry.pc, .context = m.entry.tree } };
        m.starts[0].open();
        m.addDevices();
    }

    fn must(r: hvf.Return) Error!void {
        if (r != hvf.success) return error.HypervisorRefused;
    }

    fn addMemory(m: *Machine, len: u64) Error!void {
        // Pages that cannot be touched on both sides: running over the end faults here.
        const guard = 2 << 20;
        const all = c.mmap(null, len + 2 * guard, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (all == c.MAP_FAILED) return error.OutOfMemory;
        const at: [*]u8 = @as([*]u8, @ptrCast(all)) + guard;
        if (c.mprotect(@ptrCast(@alignCast(at)), len, .{ .READ = true, .WRITE = true }) != 0) return error.OutOfMemory;
        try must(m.hv.hv_vm_map(at, layout.ram, len, hvf.MEMORY_READ | hvf.MEMORY_WRITE | hvf.MEMORY_EXEC));
        m.mem.add(.{ .base = layout.ram, .bytes = at[0..len] }) catch return error.OutOfMemory;
    }

    fn addSlot(m: *Machine, device: virtio.Device) *Slot {
        const s = &m.slots[m.slot_count];
        s.init(device, &m.mem, .{ .ctx = m, .level = slotLevel }, m.slot_count, m.options.legacy);
        m.slot_count += 1;
        return s;
    }

    fn addDevices(m: *Machine) void {
        for (m.options.disks, 0..) |d, i| {
            const file = &m.disks[i];
            const store: Store = .{ .ctx = file, .read = DiskFile.read, .write = DiskFile.write, .sync = DiskFile.sync };
            file.* = .{ .fd = d.fd, .block = .init(store, d.bytes / 512, d.read_only, d.name) };
            _ = m.addSlot(file.block.device());
        }
        if (m.options.unplugged_card) {
            m.network = .init(m, dropFrame, refilled, m.options.mac);
            m.network.config[6] = 0; // the link is down
            _ = m.addSlot(m.network.device());
        }
        m.console = .{ .ctx = m, .write = output, .refilled = refilled };
        m.console_slot = m.addSlot(m.console.device());
        m.rng = .{ .ctx = m, .fill = random };
        _ = m.addSlot(m.rng.device());
    }

    // Running

    /// Give up what is not needed any more, run the guest, and return when it stops.
    pub fn run(m: *Machine) Error!Stop {
        for (0..m.options.cpus) |i| {
            const t = std.Thread.spawn(.{ .stack_size = 512 << 10 }, cpuThread, .{ m, @as(u8, @intCast(i)) }) catch return error.NoThread;
            t.detach();
        }
        m.all_arrived.pass();
        if (m.missing.load(.acquire)) return error.HypervisorRefused;
        try m.closeOthers();
        var message: ?[*:0]u8 = null;
        if (darwin.sandbox_init(darwin.nothing, 0, &message) != 0) return error.SandboxFailed;
        m.gate.open();
        return m.serve();
    }

    /// Close every descriptor that the machine does not use, whoever opened it.
    fn closeOthers(m: *Machine) Error!void {
        var list: [256]darwin.FdInfo = undefined;
        while (true) {
            const n = darwin.proc_pidinfo(c.getpid(), darwin.PROC_PIDLISTFDS, 0, &list, @sizeOf(@TypeOf(list)));
            if (n <= 0) return error.SandboxFailed;
            const open = list[0..@as(usize, @intCast(n)) / @sizeOf(darwin.FdInfo)];
            var closed: usize = 0;
            for (open) |f| if (!m.uses(f.fd)) {
                if (c.close(f.fd) != 0) return error.SandboxFailed;
                closed += 1;
            };
            if (open.len < list.len) return;
            // With all of a full list in use, what lies beyond it is not known.
            if (closed == 0) return error.SandboxFailed;
        }
    }

    fn uses(m: *const Machine, fd: c.fd_t) bool {
        if (fd == 2 or fd == m.options.output or fd == m.wake[0] or fd == m.wake[1]) return true;
        if (m.options.input) |i| if (fd == i) return true;
        for (m.options.disks) |d| if (fd == d.fd) return true;
        return false;
    }

    const Cpu = struct { id: u8, vcpu: hvf.Vcpu = 0, exit: *hvf.Exit = undefined, sctlr: u64 = 0 };

    fn cpuThread(m: *Machine, id: u8) void {
        var cpu: Cpu = .{ .id = id };
        m.makeCpu(&cpu) catch m.missing.store(true, .release);
        if (m.arrived.fetchAdd(1, .acq_rel) + 1 == m.options.cpus) m.all_arrived.open();
        m.gate.pass();
        while (true) {
            m.starts[id].pass();
            m.lock.acquire();
            m.starts[id] = .{};
            const start = m.psci.take(id);
            m.lock.release();
            const s = start orelse continue;
            m.startCpu(&cpu, s.pc, s.context) catch {
                m.halt(.{ .failed = .{ .reason = 0, .detail = id } });
                break;
            };
            if (!m.runCpu(&cpu)) break;
        }
        while (true) m.never.pass();
    }

    fn makeCpu(m: *Machine, cpu: *Cpu) Error!void {
        try must(m.hv.hv_vcpu_create(&cpu.vcpu, &cpu.exit, null));
        // The affinity also says which redistributor is this one's.
        try must(m.hv.hv_vcpu_set_sys_reg(cpu.vcpu, hvf.SYS_REG_MPIDR_EL1, 1 << 31 | @as(u64, cpu.id)));
        try must(m.hv.hv_vcpu_get_sys_reg(cpu.vcpu, hvf.SYS_REG_SCTLR_EL1, &cpu.sctlr));
    }

    fn startCpu(m: *Machine, cpu: *Cpu, pc: u64, context: u64) Error!void {
        // As after a reset: the MMU and the caches off.
        try must(m.hv.hv_vcpu_set_sys_reg(cpu.vcpu, hvf.SYS_REG_SCTLR_EL1, cpu.sctlr & ~@as(u64, 1 | 1 << 2 | 1 << 12)));
        // Floating point does not trap: a reset leaves this open, and Zigix's first function
        // saves such a register before it could allow them.
        try must(m.hv.hv_vcpu_set_sys_reg(cpu.vcpu, hvf.SYS_REG_CPACR_EL1, 3 << 20));
        try must(m.hv.hv_vcpu_set_reg(cpu.vcpu, hvf.REG_CPSR, 0x3c5)); // EL1 with its own stack, interrupts masked
        for (1..31) |i| try must(m.hv.hv_vcpu_set_reg(cpu.vcpu, @intCast(i), 0));
        try must(m.hv.hv_vcpu_set_reg(cpu.vcpu, hvf.REG_X0, context));
        try must(m.hv.hv_vcpu_set_reg(cpu.vcpu, hvf.REG_PC, pc));
    }

    /// False: the machine stops. True: only this processor does, until it is started again.
    fn runCpu(m: *Machine, cpu: *Cpu) bool {
        while (true) {
            if (m.hv.hv_vcpu_run(cpu.vcpu) != hvf.success) return m.fail(0, cpu.id);
            const e = cpu.exit.exception;
            switch (cpu.exit.reason) {
                hvf.EXIT_REASON_EXCEPTION => {},
                hvf.EXIT_REASON_CANCELED => continue,
                else => return m.fail(cpu.exit.reason, 0),
            }
            switch (@as(u6, @truncate(e.syndrome >> 26))) {
                // Waiting for an interrupt or event: it may end early.
                0x01 => m.skip(cpu),
                0x16 => { // HVC; the program counter is already past it
                    var x: [4]u64 = undefined;
                    for (&x, 0..) |*v, i| v.* = m.get(cpu, @intCast(i));
                    m.lock.acquire();
                    const action = m.psci.call(cpu.id, x);
                    m.lock.release();
                    switch (action) {
                        .answer => |v| m.set(cpu, 0, @bitCast(v)),
                        .start => |other| {
                            m.set(cpu, 0, 0);
                            m.starts[other].open();
                        },
                        .stop => return true,
                        .off => {
                            m.halt(.off);
                            return false;
                        },
                        .reset => {
                            m.halt(.reset);
                            return false;
                        },
                    }
                },
                0x17 => { // SMC: there is no secure world
                    m.set(cpu, 0, @bitCast(@as(i64, -1)));
                    m.skip(cpu);
                },
                0x18 => { // a system register the processor does not have: reads 0
                    const register: u5 = @truncate(e.syndrome >> 5);
                    if (e.syndrome & 1 != 0) m.set(cpu, register, 0);
                    m.skip(cpu);
                },
                0x24 => {
                    if (e.syndrome & 1 << 8 != 0) { // cache maintenance
                        m.skip(cpu);
                        continue;
                    }
                    const a = Access.decode(e.syndrome) orelse return m.fail(e.syndrome, e.physical_address);
                    var bytes: [8]u8 = @splat(0);
                    if (a.write) std.mem.writeInt(u64, &bytes, m.get(cpu, a.register), .little);
                    m.access(e.physical_address, bytes[0..a.len], a.write);
                    if (!a.write) m.set(cpu, a.register, a.loaded(bytes));
                    m.skip(cpu);
                },
                else => return m.fail(e.syndrome, e.physical_address),
            }
        }
    }

    fn get(m: *Machine, cpu: *const Cpu, register: u5) u64 {
        var v: u64 = 0;
        if (register != 31) _ = m.hv.hv_vcpu_get_reg(cpu.vcpu, register, &v);
        return v;
    }

    fn set(m: *Machine, cpu: *const Cpu, register: u5, value: u64) void {
        if (register != 31) _ = m.hv.hv_vcpu_set_reg(cpu.vcpu, register, value);
    }

    fn skip(m: *Machine, cpu: *const Cpu) void {
        var pc: u64 = 0;
        _ = m.hv.hv_vcpu_get_reg(cpu.vcpu, hvf.REG_PC, &pc);
        _ = m.hv.hv_vcpu_set_reg(cpu.vcpu, hvf.REG_PC, pc +% 4);
    }

    fn fail(m: *Machine, reason: u64, detail: u64) bool {
        m.halt(.{ .failed = .{ .reason = reason, .detail = detail } });
        return false;
    }

    /// End the run. The processor that calls this stops here; the process's end stops the others.
    fn halt(m: *Machine, why: Stop) void {
        m.lock.acquire();
        if (m.stop == null) m.stop = why;
        m.lock.release();
        m.wakeUp();
    }

    fn wakeUp(m: *Machine) void {
        // If the pipe is full, it will be read anyway.
        _ = c.write(m.wake[1], "!", 1);
    }

    /// The caller's thread: input, and the end.
    fn serve(m: *Machine) Stop {
        var input = m.options.input;
        while (true) {
            m.lock.acquire();
            m.typePending();
            const stop = m.stop;
            const room = m.typed.len == 0;
            m.lock.release();
            if (stop) |s| return s;

            // A negative descriptor is not waited for.
            var p = [2]c.pollfd{
                .{ .fd = m.wake[0], .events = c.POLL.IN, .revents = 0 },
                .{ .fd = if (input != null and room) input.? else -1, .events = c.POLL.IN, .revents = 0 },
            };
            if (c.poll(&p, p.len, -1) < 0) continue;
            if (p[0].revents != 0) {
                var b: [64]u8 = undefined;
                _ = c.read(m.wake[0], &b, b.len);
            }
            if (p[1].revents != 0) {
                var b: [Input.size]u8 = undefined;
                const n = c.read(input.?, &b, b.len);
                if (n < 0) {
                    if (c.errno(n) != .INTR and c.errno(n) != .AGAIN) input = null;
                } else if (n == 0) {
                    input = null; // the end of a file or pipe; the guest goes on
                } else {
                    m.lock.acquire();
                    defer m.lock.release();
                    if (m.typed.typed(b[0..@intCast(n)])) return .quit;
                }
            }
        }
    }

    fn typePending(m: *Machine) void {
        const bytes = m.typed.waiting();
        if (bytes.len == 0) return;
        const n = if (m.options.virtio_input) n: {
            const core = &m.console_slot.core;
            const taken = m.console.input(core, bytes);
            if (taken < bytes.len and core.awaiting(console.receive)) m.wakeUp();
            break :n taken;
        } else m.uart.receive(bytes);
        m.typed.taken(n);
    }

    // What the devices ask for; the lock is held.

    fn of(ctx: *anyopaque) *Machine {
        return @ptrCast(@alignCast(ctx));
    }
    fn output(ctx: *anyopaque, bytes: []const u8) void {
        writeAll(of(ctx).options.output, bytes);
    }
    fn dropFrame(_: *anyopaque, _: []const u8) void {}
    fn refilled(ctx: *anyopaque) void {
        of(ctx).wakeUp();
    }
    fn random(_: *anyopaque, out: []u8) error{Failed}!void {
        c.arc4random_buf(out.ptr, out.len);
    }
    fn uartLevel(ctx: *anyopaque, asserted: bool) void {
        _ = of(ctx).hv.hv_gic_set_spi(layout.spi_base + layout.uart_spi, asserted);
    }
    fn slotLevel(ctx: *anyopaque, slot: u5, asserted: bool) void {
        _ = of(ctx).hv.hv_gic_set_spi(layout.spi_base + layout.virtio_spi + @as(u32, slot), asserted);
    }

    // The bus. `bytes` are 1, 2, 4 or 8 that the guest writes or is to read. Where there is
    // nothing they read as ones, by which a search for PCI devices knows that it found none.

    fn access(m: *Machine, at: u64, bytes: []u8, write: bool) void {
        m.lock.acquire();
        defer m.lock.release();
        if (!write) @memset(bytes, 0xff);
        if (within(at, bytes.len, layout.uart, 0x1000)) |offset| {
            if (offset % 4 != 0) return;
            if (write) return m.uart.out(offset, narrow(bytes));
            widen(bytes, m.uart.in(offset));
            if (offset == 0 and m.typed.len > 0 and m.uart.held == 0) m.wakeUp();
        } else if (within(at, bytes.len, layout.clock, 0x1000)) |offset| {
            if (!write) widen(bytes, pl011.Pl031.in(offset, unixSeconds()));
        } else if (within(at, bytes.len, layout.virtio, layout.virtio_slots * slot_size)) |offset| {
            const number = offset / slot_size;
            const inside = offset % slot_size;
            if (inside + bytes.len > slot_size) return;
            if (number >= m.slot_count) return if (!write) Slot.readEmpty(inside, bytes);
            const s = &m.slots[number];
            if (!write) return s.read(inside, bytes);
            // Serve the rest of a queue, letting others at the devices in between.
            var more = s.write(inside, bytes);
            while (more) |q| {
                m.lock.release();
                m.lock.acquire();
                if (m.stop != null) return;
                more = s.notify(q);
            }
        }
    }

    fn within(at: u64, len: usize, base: u64, size: u64) ?u32 {
        if (at < base or at - base >= size or len > size - (at - base)) return null;
        return @intCast(at - base);
    }

    fn narrow(bytes: []const u8) u32 {
        var b: [8]u8 = @splat(0);
        @memcpy(b[0..bytes.len], bytes);
        return std.mem.readInt(u32, b[0..4], .little);
    }

    fn widen(bytes: []u8, v: u32) void {
        var b: [8]u8 = @splat(0);
        std.mem.writeInt(u32, b[0..4], v, .little);
        @memcpy(bytes, b[0..bytes.len]);
    }

    fn unixSeconds() u64 {
        var t: c.timespec = undefined;
        if (c.clock_gettime(.REALTIME, &t) != 0) return 0;
        return @intCast(t.sec);
    }
};
