//! The x86_64 machine on Linux's KVM: RAM, processors, the bus, and the threads.
//!
//! One thread runs each virtual processor, and the caller's thread (`serve`) waits for
//! input. All devices are behind one lock. The interrupt controllers and the 8254 timer
//! are KVM's.

const std = @import("std");
const linux = std.os.linux;
const kvm = @import("kvm.zig");
const layout = @import("layout.zig");
const memory = @import("memory.zig");
const boot = @import("boot.zig");
const acpi = @import("acpi.zig");
const pci = @import("pci.zig");
const pc = @import("pc.zig");
const virtio = @import("virtio.zig");
const virtio_pci = @import("virtio_pci.zig");
const sandbox = @import("sandbox.zig");
const Serial = @import("serial.zig").Serial;
const Block = @import("blk.zig").Block;
const Store = @import("blk.zig").Store;
const Net = @import("net.zig").Net;
const net = @import("net.zig");
const Console = @import("console.zig").Console;
const console = @import("console.zig");
const Rng = @import("rng.zig").Rng;
const lock = @import("lock.zig");

pub const max_disks = 4;

pub const Disk = struct {
    fd: linux.fd_t,
    bytes: u64,
    read_only: bool,
    name: []const u8,
};

pub const Options = struct {
    /// Bytes of RAM, a multiple of 2 MiB.
    memory: u64,
    cpus: u8 = 1,
    disks: []const Disk = &.{},
    /// A TAP device's queue, and the guest's address on it.
    tap: ?linux.fd_t = null,
    mac: [6]u8 = @splat(0),
    /// Input goes to the virtio console and not to the serial port.
    virtio_input: bool = false,
    input: ?linux.fd_t = 0,
    output: linux.fd_t = 1,
};

pub const Stop = union(enum) {
    off,
    reset,
    /// A fault while handling a fault while handling a fault.
    triple_fault,
    /// KVM could not go on; its reason and first detail.
    failed: struct { reason: u32, detail: u64 },
    /// Ctrl-A x.
    quit,
};

pub const Error = error{
    NoKvm,
    TooMuchMemory,
    TooManyCpus,
    TooManyDisks,
    OutOfMemory,
    KvmRefused,
    NoThread,
} || boot.Error || sandbox.Error;

fn failed(rc: usize) bool {
    return linux.errno(rc) != .SUCCESS;
}

/// Write everything, or give up on a descriptor that does not take it.
fn writeAll(fd: linux.fd_t, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            .AGAIN => {
                var p = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT }};
                _ = linux.poll(&p, 1, -1);
            },
            else => return,
        }
    }
}

const DiskFile = struct {
    fd: linux.fd_t,
    block: Block,

    fn of(ctx: *anyopaque) *DiskFile {
        return @ptrCast(@alignCast(ctx));
    }
    fn read(ctx: *anyopaque, offset: u64, buffer: []u8) error{Failed}!void {
        var done: usize = 0;
        while (done < buffer.len) {
            const rc = linux.pread(of(ctx).fd, buffer.ptr + done, buffer.len - done, @intCast(offset + done));
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0) return error.Failed,
                .INTR => continue,
                else => return error.Failed,
            }
            done += rc;
        }
    }
    fn write(ctx: *anyopaque, offset: u64, buffer: []const u8) error{Failed}!void {
        var done: usize = 0;
        while (done < buffer.len) {
            const rc = linux.pwrite(of(ctx).fd, buffer.ptr + done, buffer.len - done, @intCast(offset + done));
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0) return error.Failed,
                .INTR => continue,
                else => return error.Failed,
            }
            done += rc;
        }
    }
    fn sync(ctx: *anyopaque) error{Failed}!void {
        if (failed(linux.fdatasync(of(ctx).fd))) return error.Failed;
    }
};

const Vcpu = struct { fd: linux.fd_t, run: *kvm.Run, page: []align(4096) u8, id: u8 };

pub const Machine = struct {
    options: Options,
    system: linux.fd_t,
    vm: linux.fd_t,
    wake: linux.fd_t,
    mem: memory.Memory = .{},
    lock: lock.Lock = .{},
    gate: lock.Gate = .{},
    /// Never opens: where a processor that has stopped waits for the process to end.
    never: lock.Gate = .{},
    arrived: std.atomic.Value(u32) = .init(0),
    all_arrived: lock.Gate = .{},
    stop: ?Stop = null,

    vcpus: [layout.max_cpus]Vcpu = undefined,
    serial: Serial,
    clock: pc.Clock = .{},
    pm: pc.Pm = .{},
    ports: pci.Ports = .{},
    bridge: pci.Config,
    /// Slot n + 1 of the bus.
    functions: [layout.max_slots - 1]virtio_pci.Function = undefined,
    function_count: u5 = 0,
    /// By interrupt number: the slots that hold it.
    held: [16]u32 = @splat(0),

    disks: [max_disks]DiskFile = undefined,
    network: Net = undefined,
    network_function: ?*virtio_pci.Function = null,
    console: Console = undefined,
    console_function: *virtio_pci.Function = undefined,
    rng: Rng = undefined,

    /// Input the guest had no room for yet.
    pending: [256]u8 = undefined,
    pending_len: usize = 0,
    escape: bool = false,

    /// Make the machine in place, with `in` loaded and nothing running. The process is not
    /// expected to go on after the machine: descriptors and RAM are left to its end.
    pub fn init(m: *Machine, options: Options, protocol: boot.Protocol, in: boot.Input) Error!void {
        if (options.memory < layout.min_memory) return error.NotEnoughMemory;
        if (options.memory > layout.max_memory) return error.TooMuchMemory;
        if (options.cpus == 0 or options.cpus > layout.max_cpus) return error.TooManyCpus;
        if (options.disks.len > max_disks) return error.TooManyDisks;

        const system = linux.openat(linux.AT.FDCWD, "/dev/kvm", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (failed(system)) return error.NoKvm;
        const system_fd: linux.fd_t = @intCast(system);
        if ((kvm.ioctl(system_fd, kvm.GET_API_VERSION, 0) catch 0) != 12) return error.NoKvm;
        const wake = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (failed(wake)) return error.KvmRefused;
        const vm = while (true) {
            break kvm.ioctl(system_fd, kvm.CREATE_VM, 0) catch |e| switch (e) {
                error.Interrupted => continue,
                error.Refused => return error.KvmRefused,
            };
        };
        m.* = .{
            .options = options,
            .system = system_fd,
            .vm = @intCast(vm),
            .wake = @intCast(wake),
            .serial = .{ .ctx = m, .write = output, .level = serialLevel },
            .bridge = .init(.{ .vendor = 0x8086, .device = 0x1237, .class = .{ 6, 0, 0 } }),
        };

        try m.vmIoctl(kvm.SET_TSS_ADDR, layout.kvm_tss);
        const identity: u64 = layout.kvm_identity_map;
        try m.vmIoctl(kvm.SET_IDENTITY_MAP_ADDR, @intFromPtr(&identity));
        try m.vmIoctl(kvm.CREATE_IRQCHIP, 0);
        const pit: kvm.PitConfig = .{ .flags = 1 }; // and port 0x61
        try m.vmIoctl(kvm.CREATE_PIT2, @intFromPtr(&pit));
        for (0..2) |i| {
            var chip: kvm.IrqChip = .{ .chip = @intCast(i) };
            try m.vmIoctl(kvm.GET_IRQCHIP, @intFromPtr(&chip));
            chip.state[kvm.IrqChip.elcr] = @truncate(layout.level_irqs >> @intCast(8 * i));
            try m.vmIoctl(kvm.SET_IRQCHIP, @intFromPtr(&chip));
        }

        const low = @min(options.memory, layout.pci_window);
        try m.addMemory(0, 0, low);
        if (options.memory > low) try m.addMemory(1, layout.above_4g, options.memory - low);

        acpi.install(&m.mem, options.cpus) catch return error.NotEnoughMemory;
        const entry = try boot.load(&m.mem, protocol, in);
        try m.addDevices();
        const cpuid = try m.supportedCpuid();
        for (0..options.cpus) |i| try m.addCpu(@intCast(i), cpuid, if (i == 0) entry else null);
    }

    fn vmIoctl(m: *const Machine, number: u32, arg: usize) Error!void {
        _ = kvm.ioctl(m.vm, number, arg) catch return error.KvmRefused;
    }

    fn addMemory(m: *Machine, slot: u32, base: u64, len: u64) Error!void {
        // Pages that cannot be touched on both sides: running over the end faults here.
        const guard = 2 << 20;
        const all = linux.mmap(null, len + 2 * guard, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (failed(all)) return error.OutOfMemory;
        // Starting where a huge page can start.
        const at = std.mem.alignForward(usize, all + 1, guard);
        const rc = linux.mmap(@ptrFromInt(at), len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true, .FIXED = true }, -1, 0);
        if (failed(rc)) return error.OutOfMemory;
        const bytes = @as([*]u8, @ptrFromInt(at))[0..len];
        _ = linux.madvise(bytes.ptr, len, linux.MADV.HUGEPAGE);
        const region: kvm.MemoryRegion = .{ .slot = slot, .guest = base, .size = len, .host = at };
        try m.vmIoctl(kvm.SET_USER_MEMORY_REGION, @intFromPtr(&region));
        m.mem.add(.{ .base = base, .bytes = bytes }) catch return error.OutOfMemory;
    }

    fn addFunction(m: *Machine, device: virtio.Device) *virtio_pci.Function {
        const f = &m.functions[m.function_count];
        m.function_count += 1;
        const slot = m.function_count;
        f.init(device, &m.mem, .{ .ctx = m, .level = pciLevel, .message = message }, .{
            .slot = slot,
            .irq = layout.irqOf(slot),
            .io = layout.ioPorts(slot),
            .table = layout.tableAt(slot),
            .modern = layout.modernAt(slot),
        });
        return f;
    }

    fn addDevices(m: *Machine) Error!void {
        for (m.options.disks, 0..) |d, i| {
            const file = &m.disks[i];
            const store: Store = .{ .ctx = file, .read = DiskFile.read, .write = DiskFile.write, .sync = DiskFile.sync };
            file.* = .{ .fd = d.fd, .block = .init(store, d.bytes / 512, d.read_only, d.name) };
            _ = m.addFunction(file.block.device());
        }
        if (m.options.tap != null) {
            m.network = .init(m, sendFrame, refilled, m.options.mac);
            m.network_function = m.addFunction(m.network.device());
        }
        m.console = .{ .ctx = m, .write = output, .refilled = refilled };
        m.console_function = m.addFunction(m.console.device());
        m.rng = .{ .ctx = m, .fill = random };
        _ = m.addFunction(m.rng.device());
    }

    // Processors

    fn supportedCpuid(m: *const Machine) Error!kvm.Cpuid {
        var c: kvm.Cpuid = .{};
        _ = kvm.ioctl(m.system, kvm.GET_SUPPORTED_CPUID, @intFromPtr(&c)) catch return error.KvmRefused;
        const deadline = (kvm.ioctl(m.system, kvm.CHECK_EXTENSION, kvm.CAP_TSC_DEADLINE_TIMER) catch 0) != 0;
        for (c.entries[0..c.count]) |*e| switch (e.function) {
            1 => {
                e.ecx &= ~@as(u32, 1 << 5); // no VMX: guests do not run guests
                e.ecx |= 1 << 31; // under a hypervisor
                if (deadline) e.ecx |= 1 << 24;
            },
            0x0a => { // no performance counters
                e.eax = 0;
                e.ebx = 0;
                e.ecx = 0;
                e.edx = 0;
            },
            0x8000_0001 => e.ecx &= ~@as(u32, 1 << 2), // no SVM
            else => {},
        };
        return c;
    }

    fn addCpu(m: *Machine, id: u8, supported: kvm.Cpuid, entry: ?boot.Entry) Error!void {
        const fd: linux.fd_t = @intCast(kvm.ioctl(m.vm, kvm.CREATE_VCPU, id) catch return error.KvmRefused);
        const size = kvm.ioctl(m.system, kvm.GET_VCPU_MMAP_SIZE, 0) catch return error.KvmRefused;
        if (size < 8192) return error.KvmRefused;
        const map = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (failed(map)) return error.OutOfMemory;
        const page: []align(4096) u8 = @as([*]align(4096) u8, @ptrFromInt(map))[0..size];
        m.vcpus[id] = .{ .fd = fd, .run = @ptrCast(page.ptr), .page = page, .id = id };

        var c = supported;
        const width = std.math.log2_int_ceil(u32, @max(m.options.cpus, 1));
        for (c.entries[0..c.count]) |*e| switch (e.function) {
            1 => {
                e.ebx = (e.ebx & 0xffff) | @as(u32, m.options.cpus) << 16 | @as(u32, id) << 24;
                if (m.options.cpus > 1) e.edx |= 1 << 28;
            },
            // One thread to a core, all cores in one package.
            0x0b, 0x1f => {
                e.eax = 0;
                e.ebx = 0;
                e.ecx = e.index;
                e.edx = id;
                if (e.index == 0) {
                    e.ebx = 1;
                    e.ecx |= 1 << 8;
                } else if (e.index == 1) {
                    e.eax = width;
                    e.ebx = m.options.cpus;
                    e.ecx |= 2 << 8;
                }
            },
            else => {},
        };
        const set = struct {
            fn call(to: linux.fd_t, number: u32, arg: usize) Error!void {
                _ = kvm.ioctl(to, number, arg) catch return error.KvmRefused;
            }
        }.call;
        try set(fd, kvm.SET_CPUID2, @intFromPtr(&c));
        const msrs: kvm.Msrs(2) = .{ .entries = .{
            .{ .index = 0x1a0, .data = 1 }, // MISC_ENABLE: fast strings
            .{ .index = 0x2ff, .data = 1 << 11 | 6 }, // MTRRs on; memory is write-back
        } };
        _ = kvm.ioctl(fd, kvm.SET_MSRS, @intFromPtr(&msrs)) catch return error.KvmRefused;
        const e = entry orelse return; // it waits for INIT and SIPI

        try set(fd, kvm.SET_FPU, @intFromPtr(&kvm.Fpu{}));
        var s: kvm.Sregs = undefined;
        try set(fd, kvm.GET_SREGS, @intFromPtr(&s));
        const long = e.mode == .long;
        const code: kvm.Segment = .{ .selector = 0x10, .type = 11, .l = @intFromBool(long), .db = @intFromBool(!long) };
        const data: kvm.Segment = .{ .selector = 0x18, .type = 3, .db = 1 };
        s.cs = code;
        s.ds = data;
        s.es = data;
        s.fs = data;
        s.gs = data;
        s.ss = data;
        s.tr = .{ .selector = 0x20, .type = 11, .s = 0, .limit = 0x67, .g = 0 };
        // The same segments as descriptors: null, null, code, data, task state.
        const descriptors = [_]u64{
            0,
            0,
            if (long) 0x00af_9b00_0000_ffff else 0x00cf_9b00_0000_ffff,
            0x00cf_9300_0000_ffff,
            0x0000_8b00_0000_0067,
            0,
        };
        for (descriptors, 0..) |d, i| m.mem.write(u64, layout.gdt + 8 * @as(u64, i), d) catch return error.NotEnoughMemory;
        s.gdt = .{ .base = layout.gdt, .limit = @sizeOf(@TypeOf(descriptors)) - 1 };
        s.idt = .{ .base = 0, .limit = 0 };
        s.cr0 = 0x11; // PE, ET
        if (long) {
            s.cr3 = e.cr3;
            s.cr4 = 0x20; // PAE
            s.cr0 = 0x8000_0011;
            s.efer = 0x500; // LME, LMA
            if (e.no_execute) s.efer |= 0x800;
        }
        try set(fd, kvm.SET_SREGS, @intFromPtr(&s));
        const regs: kvm.Regs = .{ .rip = e.rip, .rsp = e.rsp, .rbx = e.rbx, .rsi = e.rsi, .rdi = e.rdi };
        try set(fd, kvm.SET_REGS, @intFromPtr(&regs));
    }

    // Running

    /// Give up what is not needed any more, run the guest, and return when it stops.
    pub fn run(m: *Machine) Error!Stop {
        for (0..m.options.cpus) |i| {
            const t = std.Thread.spawn(.{ .stack_size = 256 << 10 }, cpuThread, .{ m, &m.vcpus[i] }) catch return error.NoThread;
            t.detach();
        }
        var keep: [16 + layout.max_cpus]linux.fd_t = undefined;
        var n: usize = 0;
        const list = struct {
            fn add(b: []linux.fd_t, at: *usize, fd: linux.fd_t) void {
                b[at.*] = fd;
                at.* += 1;
            }
        }.add;
        for ([_]linux.fd_t{ 2, m.options.output, m.vm, m.wake }) |fd| list(&keep, &n, fd);
        if (m.options.input) |fd| list(&keep, &n, fd);
        if (m.options.tap) |fd| list(&keep, &n, fd);
        for (m.options.disks) |d| list(&keep, &n, d.fd);
        for (m.vcpus[0..m.options.cpus]) |v| list(&keep, &n, v.fd);
        // A thread that is still starting makes system calls of its own.
        m.all_arrived.pass();
        try sandbox.closeOthers(keep[0..n]);
        const program = m.filter();
        try sandbox.enter(&program);
        m.gate.open();
        return m.serve();
    }

    fn filter(m: *const Machine) sandbox.Program {
        const Rule = sandbox.Rule;
        const Rules = struct {
            list: [sandbox.max_rules]Rule = undefined,
            n: usize = 0,
            fn add(r: *@This(), rule: Rule) void {
                r.list[r.n] = rule;
                r.n += 1;
            }
            fn on(r: *@This(), call: linux.SYS, fd: linux.fd_t) void {
                r.add(.{ .call = call, .wants = .{ .{ .arg = 0, .value = @intCast(fd) }, null } });
            }
            fn control(r: *@This(), fd: linux.fd_t, number: u32) void {
                r.add(.{ .call = .ioctl, .wants = .{ .{ .arg = 0, .value = @intCast(fd) }, .{ .arg = 1, .value = number } } });
            }
        };
        var r: Rules = .{};
        // The most frequent first: the filter is read from the top.
        for (m.vcpus[0..m.options.cpus]) |v| r.control(v.fd, kvm.RUN);
        r.control(m.vm, kvm.SIGNAL_MSI);
        r.control(m.vm, kvm.IRQ_LINE);
        for (m.options.disks) |d| {
            r.on(.pread64, d.fd);
            if (!d.read_only) r.on(.pwrite64, d.fd);
            r.on(.fdatasync, d.fd);
        }
        for ([_]linux.SYS{ .futex, .poll, .sched_yield, .getrandom, .clock_gettime, .exit_group, .exit, .rt_sigreturn, .restart_syscall }) |c| r.add(.{ .call = c });
        if (m.options.tap) |fd| {
            r.on(.read, fd);
            r.on(.write, fd);
        }
        r.on(.read, m.wake);
        r.on(.write, m.wake);
        r.on(.write, m.options.output);
        r.on(.write, 2);
        if (m.options.input) |fd| {
            r.on(.read, fd);
            r.control(fd, linux.T.CSETSW); // put the terminal back
        }
        return sandbox.compile(r.list[0..r.n]);
    }

    fn cpuThread(m: *Machine, v: *Vcpu) void {
        if (m.arrived.fetchAdd(1, .acq_rel) + 1 == m.options.cpus) m.all_arrived.open();
        m.gate.pass();
        m.runCpu(v);
        // Returning would unmap the thread's stack, which the sandbox does not allow.
        while (true) m.never.pass();
    }

    fn runCpu(m: *Machine, v: *Vcpu) void {
        while (true) {
            _ = kvm.ioctl(v.fd, kvm.RUN, 0) catch |e| switch (e) {
                error.Interrupted => continue,
                // After a failed entry the page says why, after other errors nothing does.
                error.Refused => return m.halt(.{ .failed = .{ .reason = 0, .detail = v.id } }),
            };
            const r = v.run;
            switch (@as(kvm.Exit, @enumFromInt(r.exit_reason))) {
                .io => {
                    const io = r.exit.io;
                    const all = v.page[@intCast(io.data_offset)..][0 .. @as(usize, io.size) * io.count];
                    for (0..io.count) |i| m.port(io.port, all[i * io.size ..][0..io.size], io.direction == 1);
                },
                .mmio => {
                    const len = @min(r.exit.mmio.len, 8);
                    m.access(false, r.exit.mmio.address, r.exit.mmio.data[0..len], r.exit.mmio.is_write != 0);
                },
                .intr, .hlt => {},
                .shutdown => return m.halt(.triple_fault),
                .system_event => return m.halt(.reset),
                else => return m.halt(.{ .failed = .{ .reason = r.exit_reason, .detail = r.exit.detail[0] } }),
            }
        }
    }

    /// End the run. The processor that calls this stops here; `serve` ends the others.
    fn halt(m: *Machine, why: Stop) void {
        m.lock.acquire();
        if (m.stop == null) m.stop = why;
        m.lock.release();
        m.wakeUp();
    }

    fn wakeUp(m: *Machine) void {
        const one: u64 = 1;
        _ = linux.write(m.wake, std.mem.asBytes(&one), 8);
    }

    /// The caller's thread: input, frames from the network, and the end.
    fn serve(m: *Machine) Stop {
        var input = m.options.input;
        while (true) {
            m.lock.acquire();
            m.typePending();
            const stop = m.stop;
            const room = m.pending_len == 0;
            const frames = if (m.network_function) |f| f.core.awaiting(net.receive) else false;
            m.lock.release();
            if (stop) |s| return s;

            // A negative descriptor is not waited for.
            var p = [3]linux.pollfd{
                .{ .fd = m.wake, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (input != null and room) input.? else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (frames) m.options.tap.? else -1, .events = linux.POLL.IN, .revents = 0 },
            };
            if (failed(linux.poll(&p, p.len, -1))) continue;
            if (p[0].revents != 0) {
                var n: u64 = undefined;
                _ = linux.read(m.wake, std.mem.asBytes(&n), 8);
            }
            if (p[1].revents != 0) {
                var b: [m_pending]u8 = undefined;
                const n = linux.read(input.?, &b, b.len);
                if (failed(n)) {
                    if (linux.errno(n) != .INTR and linux.errno(n) != .AGAIN) input = null;
                } else if (n == 0) {
                    input = null; // the end of a file or pipe; the guest goes on
                } else if (m.typed(b[0..n])) return .quit;
            }
            if (p[2].revents != 0) m.receive();
        }
    }

    const m_pending = 256;

    /// Take input, less the escapes: Ctrl-A x ends the machine, Ctrl-A Ctrl-A is one Ctrl-A.
    fn typed(m: *Machine, bytes: []const u8) bool {
        m.lock.acquire();
        defer m.lock.release();
        for (bytes) |b| {
            if (m.escape) {
                m.escape = false;
                if (b == 'x' or b == 'X') return true;
                if (b != 1) continue;
            } else if (b == 1) {
                m.escape = true;
                continue;
            }
            m.pending[m.pending_len] = b;
            m.pending_len += 1;
        }
        return false;
    }

    fn typePending(m: *Machine) void {
        if (m.pending_len == 0) return;
        const bytes = m.pending[0..m.pending_len];
        const n = if (m.options.virtio_input) n: {
            const core = &m.console_function.core;
            const taken = m.console.input(core, bytes);
            if (taken < bytes.len and core.awaiting(console.receive)) m.wakeUp();
            break :n taken;
        } else m.serial.receive(bytes);
        std.mem.copyForwards(u8, &m.pending, bytes[n..]);
        m.pending_len -= n;
    }

    fn receive(m: *Machine) void {
        const f = m.network_function.?;
        for (0..virtio.batch) |_| {
            // One more than fits, to tell a frame that is too long from one that is not.
            var frame: [net.max_frame + 1]u8 = undefined;
            const n = linux.read(m.options.tap.?, &frame, frame.len);
            if (failed(n) or n == 0) return;
            if (n > net.max_frame) continue;
            m.lock.acquire();
            defer m.lock.release();
            m.network.deliver(&f.core, frame[0..n]);
            if (!f.core.awaiting(net.receive)) return;
        }
    }

    // What the devices ask for; the lock is held.

    fn of(ctx: *anyopaque) *Machine {
        return @ptrCast(@alignCast(ctx));
    }
    fn output(ctx: *anyopaque, bytes: []const u8) void {
        writeAll(of(ctx).options.output, bytes);
    }
    fn sendFrame(ctx: *anyopaque, frame: []const u8) void {
        _ = linux.write(of(ctx).options.tap.?, frame.ptr, frame.len);
    }
    fn refilled(ctx: *anyopaque) void {
        of(ctx).wakeUp();
    }
    fn random(_: *anyopaque, out: []u8) error{Failed}!void {
        var done: usize = 0;
        while (done < out.len) {
            const rc = linux.getrandom(out.ptr + done, out.len - done, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => done += rc,
                .INTR => {},
                else => return error.Failed,
            }
        }
    }
    fn setLine(m: *Machine, irq: u8, asserted: bool) void {
        const l: kvm.IrqLevel = .{ .irq = irq, .level = @intFromBool(asserted) };
        _ = kvm.ioctl(m.vm, kvm.IRQ_LINE, @intFromPtr(&l)) catch {};
    }
    fn serialLevel(ctx: *anyopaque, asserted: bool) void {
        of(ctx).setLine(layout.serial_irq, asserted);
    }
    fn pciLevel(ctx: *anyopaque, slot: u5, asserted: bool) void {
        const m = of(ctx);
        const irq = layout.irqOf(slot);
        const bit = @as(u32, 1) << slot;
        const before = m.held[irq];
        m.held[irq] = if (asserted) before | bit else before & ~bit;
        if ((before == 0) != (m.held[irq] == 0)) m.setLine(irq, asserted);
    }
    fn message(ctx: *anyopaque, address: u64, data: u32) void {
        const msi: kvm.Msi = .{ .address_lo = @truncate(address), .address_hi = @truncate(address >> 32), .data = data };
        _ = kvm.ioctl(of(ctx).vm, kvm.SIGNAL_MSI, @intFromPtr(&msi)) catch {};
    }

    // The bus. `bytes` are 1, 2, 4 or 8 that the guest writes or is to read.

    const More = struct { function: *virtio_pci.Function, queue: ?u16 };

    /// Serve the rest of a queue, letting others at the devices in between.
    fn finish(first: ?More, m: *Machine) void {
        var more = first orelse return;
        while (more.queue) |q| {
            m.lock.release();
            _ = linux.sched_yield();
            m.lock.acquire();
            if (m.stop != null) return;
            more.queue = more.function.notify(q);
        }
    }

    fn port(m: *Machine, at: u16, bytes: []u8, write: bool) void {
        if (at >= layout.ioPorts(0)) return m.access(true, at, bytes, write);
        m.lock.acquire();
        defer m.lock.release();
        if (at >= pci.Ports.first and at <= pci.Ports.last) return m.configPorts(at, bytes, write);
        if (at >= layout.serial_port and at < layout.serial_port + 8 and bytes.len == 1) {
            const reg: u3 = @intCast(at - layout.serial_port);
            if (write) m.serial.out(reg, bytes[0]) else bytes[0] = m.serial.in(reg);
            // There may be room for input now.
            if (!write and reg == 0 and m.pending_len > 0 and m.serial.held == 0) m.wakeUp();
            return;
        }
        if (at >= pc.pm_base and at < pc.pm_base + 12) return m.power(at, bytes, write);
        if (write) switch (at) {
            0x70 => m.clock.index = bytes[0] & 0x7f,
            // The keyboard controller pulses the reset line.
            0x64 => if (bytes[0] == 0xfe) m.request(.reset),
            pc.reset_port => if (bytes[0] & 4 != 0) m.request(.reset),
            else => {},
        } else {
            @memset(bytes, 0xff);
            switch (at) {
                0x71 => bytes[0] = m.clock.read(now(.REALTIME) / std.time.ns_per_s),
                // A keyboard controller with nothing to say.
                0x60, 0x64 => bytes[0] = 0,
                pc.reset_port => bytes[0] = 0,
                else => {},
            }
        }
    }

    fn power(m: *Machine, at: u16, bytes: []u8, write: bool) void {
        if (write) {
            if (bytes.len == 2) {
                if (m.pm.write(at, std.mem.readInt(u16, bytes[0..2], .little))) |p| m.request(p);
            }
            return;
        }
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, m.pm.read(at, now(.MONOTONIC)), .little);
        @memset(bytes, 0);
        const n = @min(bytes.len, b.len);
        @memcpy(bytes[0..n], b[0..n]);
    }

    fn request(m: *Machine, p: pc.Power) void {
        if (m.stop == null) m.stop = switch (p) {
            .off => .off,
            .reset => .reset,
        };
        m.wakeUp();
    }

    fn now(clock: linux.CLOCK) u64 {
        var t: linux.timespec = undefined;
        if (failed(linux.clock_gettime(clock, &t))) return 0;
        return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
    }

    fn configPorts(m: *Machine, at: u16, bytes: []u8, write: bool) void {
        if (at == pci.Ports.first and bytes.len == 4) {
            if (write) {
                m.ports.address = std.mem.readInt(u32, bytes[0..4], .little);
            } else {
                std.mem.writeInt(u32, bytes[0..4], m.ports.address, .little);
            }
            return;
        }
        if (!write) @memset(bytes, 0xff);
        const t = m.ports.target(at, bytes.len) orelse return;
        if (t.slot == 0) return if (write) m.bridge.write(t.at, bytes) else m.bridge.read(t.at, bytes);
        if (t.slot > m.function_count) return;
        const f = &m.functions[t.slot - 1];
        if (!write) return f.readConfig(t.at, bytes);
        finish(.{ .function = f, .queue = f.writeConfig(t.at, bytes) }, m);
    }

    /// An access to a BAR, by memory or by port.
    fn access(m: *Machine, io: bool, at: u64, bytes: []u8, write: bool) void {
        m.lock.acquire();
        defer m.lock.release();
        if (!write) @memset(bytes, 0xff);
        for (m.functions[0..m.function_count]) |*f| {
            const hit = f.config.hit(io, at, bytes.len) orelse continue;
            if (!write) {
                _ = f.readBar(hit.bar, hit.offset, bytes);
                return;
            }
            return finish(.{ .function = f, .queue = f.writeBar(hit.bar, hit.offset, bytes) }, m);
        }
    }
};
