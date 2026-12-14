/// Interrupt Descriptor Table — 256 entries with comptime-generated stubs.
/// Exceptions 0-31, IRQs 32-47, remaining reserved.

const std = @import("std");
const serial = @import("serial.zig");
const gdt = @import("gdt.zig");
const pic = @import("pic.zig");
const vmm = @import("../../mm/vmm.zig");
const klog = @import("../../klog/klog.zig");
const tsc = @import("tsc.zig");
const klock = @import("klock.zig");

// --- IDT gate descriptor (16 bytes on x86_64) ---

const IdtEntry = packed struct {
    offset_low: u16,
    selector: u16,
    ist: u8, // bits [2:0] = IST index, rest zero
    type_attr: u8, // P | DPL(2) | 0 | GateType(4)
    offset_mid: u16,
    offset_high: u32,
    reserved: u32 = 0,
};

const IdtPtr = packed struct {
    limit: u16,
    base: u64,
};

var idt_entries: [256]IdtEntry = undefined;
var idt_ptr: IdtPtr = undefined;

fn makeGate(handler: u64, ist: u3) IdtEntry {
    return .{
        .offset_low = @truncate(handler),
        .selector = gdt.KERNEL_CS & 0xF8, // strip RPL bits
        .ist = ist,
        .type_attr = 0x8E, // P=1, DPL=0, interrupt gate (0xE)
        .offset_mid = @truncate(handler >> 16),
        .offset_high = @truncate(handler >> 32),
    };
}

// --- Interrupt frame passed to Zig handlers ---

pub const InterruptFrame = extern struct {
    // Pushed by common stub (reverse order of push)
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,

    // Pushed by stub
    vector: u64,
    error_code: u64,

    // Pushed by CPU
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

// --- Exception names ---

const exception_names = [32][]const u8{
    "Division Error",
    "Debug",
    "NMI",
    "Breakpoint",
    "Overflow",
    "Bound Range Exceeded",
    "Invalid Opcode",
    "Device Not Available",
    "Double Fault",
    "Coprocessor Segment Overrun",
    "Invalid TSS",
    "Segment Not Present",
    "Stack-Segment Fault",
    "General Protection Fault",
    "Page Fault",
    "Reserved",
    "x87 FP Exception",
    "Alignment Check",
    "Machine Check",
    "SIMD FP Exception",
    "Virtualization Exception",
    "Control Protection",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Reserved",
    "Hypervisor Injection",
    "VMM Communication",
    "Security Exception",
    "Reserved",
};

// Vectors that push an error code
fn hasErrorCode(vector: u8) bool {
    return switch (vector) {
        8, 10, 11, 12, 13, 14, 17, 21, 29, 30 => true,
        else => false,
    };
}

// --- Comptime stub generation ---
// Each vector gets a tiny naked function that pushes a dummy error code
// (if CPU doesn't push one), pushes the vector number, then jumps to commonStub.
// CRITICAL: naked functions must have exactly ONE asm block — multiple blocks
// are not guaranteed contiguous.

fn makeStub(comptime vector: u8) *const fn () callconv(.naked) void {
    return &struct {
        fn stub() callconv(.naked) void {
            asm volatile (
                (if (!hasErrorCode(vector)) "pushq $0\n" else "") ++
                    "pushq $" ++ std.fmt.comptimePrint("{d}", .{vector}) ++ "\n" ++
                    "jmp commonStub\n"
            );
        }
    }.stub;
}

// Generate all 256 stubs at comptime
const stubs = blk: {
    var s: [256]*const fn () callconv(.naked) void = undefined;
    for (0..256) |i| {
        s[i] = makeStub(i);
    }
    break :blk s;
};

// --- Common stub: save registers, call Zig handler, restore, iretq ---
//
// The handler is compiled with SSE, so the interrupted context's x87/SSE state
// is saved around it. From ring 3 that state belongs to the current process
// and lives in its Process.fpu_state, reached through CpuLocal.fpu_ptr: when
// the handler switches this CPU to another process, the return restores that
// process's state. From ring 0 it is kernel state and is saved on the
// interrupted stack, so nested entries each keep their own copy.

export fn commonStub() callconv(.naked) void {
    const smp_mod = @import("smp.zig");
    const fpu_ptr = comptime std.fmt.comptimePrint("{d}", .{smp_mod.FPU_PTR_OFFSET});
    const frame_cs = comptime std.fmt.comptimePrint("{d}", .{@offsetOf(InterruptFrame, "cs")});
    asm volatile (
        // Save all general-purpose registers
        "pushq %%rax\n" ++
        "pushq %%rbx\n" ++
        "pushq %%rcx\n" ++
        "pushq %%rdx\n" ++
        "pushq %%rsi\n" ++
        "pushq %%rdi\n" ++
        "pushq %%rbp\n" ++
        "pushq %%r8\n" ++
        "pushq %%r9\n" ++
        "pushq %%r10\n" ++
        "pushq %%r11\n" ++
        "pushq %%r12\n" ++
        "pushq %%r13\n" ++
        "pushq %%r14\n" ++
        "pushq %%r15\n" ++
        // rdi = InterruptFrame for the handler; rbp keeps it across the call
        "movq %%rsp, %%rdi\n" ++
        "movq %%rsp, %%rbp\n" ++
        // r12 = SSE save area: the process's (ring 3) or 512 bytes of this
        // stack (ring 0). r12 is callee-saved, so it survives the handler.
        "testb $3, " ++ frame_cs ++ "(%%rbp)\n" ++
        "jz 1f\n" ++
        "movq %%gs:" ++ fpu_ptr ++ ", %%r12\n" ++
        "jmp 2f\n" ++
        "1:\n" ++
        "subq $512, %%rsp\n" ++
        "andq $-16, %%rsp\n" ++
        "movq %%rsp, %%r12\n" ++
        "2:\n" ++
        "fxsave (%%r12)\n" ++
        // Align stack to 16 bytes (ABI requirement for call)
        "andq $-16, %%rsp\n" ++
        "callq interruptDispatch\n" ++
        // The handler may have rewritten the frame to enter another process:
        // a return to ring 3 restores whatever area this CPU points at now.
        "testb $3, " ++ frame_cs ++ "(%%rbp)\n" ++
        "jz 3f\n" ++
        "movq %%gs:" ++ fpu_ptr ++ ", %%r12\n" ++
        "3:\n" ++
        "fxrstor (%%r12)\n" ++
        // Restore stack
        "movq %%rbp, %%rsp\n" ++
        // Restore all registers
        "popq %%r15\n" ++
        "popq %%r14\n" ++
        "popq %%r13\n" ++
        "popq %%r12\n" ++
        "popq %%r11\n" ++
        "popq %%r10\n" ++
        "popq %%r9\n" ++
        "popq %%r8\n" ++
        "popq %%rbp\n" ++
        "popq %%rdi\n" ++
        "popq %%rsi\n" ++
        "popq %%rdx\n" ++
        "popq %%rcx\n" ++
        "popq %%rbx\n" ++
        "popq %%rax\n" ++
        // Remove vector and error_code from stack
        "addq $16, %%rsp\n" ++
        "iretq\n"
    );
}

/// Convert a comptime integer to a decimal string for inline assembly embedding.
fn comptimeDecimal(comptime val: usize) *const [decLen(val)]u8 {
    comptime {
        var buf: [decLen(val)]u8 = undefined;
        var v = val;
        var i: usize = buf.len;
        while (i > 0) {
            i -= 1;
            buf[i] = @truncate((v % 10) + '0');
            v /= 10;
        }
        const result = buf;
        return &result;
    }
}

fn decLen(comptime val: usize) usize {
    if (val == 0) return 1;
    var v = val;
    var len: usize = 0;
    while (v > 0) {
        v /= 10;
        len += 1;
    }
    return len;
}

// --- Zig-level interrupt dispatcher ---

export fn interruptDispatch(frame: *InterruptFrame) void {
    const vector: u8 = @truncate(frame.vector);

    // A TLB flush request is served without the kernel lock: the requester
    // holds that lock while it waits for this CPU.
    if (vector == 249) {
        const lapic = @import("lapic.zig");
        lapic.eoi();
        vmm.serviceTlbFlush();
        return;
    }

    // Everything else runs under the kernel lock. An interrupt taken in
    // kernel mode finds it already held by this CPU. Paths that leave through
    // the scheduler instead of returning here release it themselves.
    const took_klock = klock.enter();
    defer if (took_klock) klock.release();

    // Entry from ring 3 proves this CPU's previous iretq completed: any
    // kernel stack it abandoned (parking or preemption claim) holds no live
    // frames anymore — release the claim so the process can be resumed by
    // other CPUs or, if it died, reaped. Every kernel entry funnels through
    // here (int 0x80, `syscall` via syscallEntry's fake frame, IRQs,
    // exceptions), so this is the single drain point.
    if (frame.cs & 3 != 0) {
        const sched_drain = @import("../../proc/scheduler.zig");
        sched_drain.drainPendingRelease();
    }

    if (vector < 32) {
        // Double fault (#DF) — now runs on IST1 dedicated stack, always reachable.
        // Dump everything to serial for post-mortem analysis.
        if (vector == 8) {
            // Acquire serial lock to prevent garbled output from APs
            const sflags = serial.serial_lock.acquire();
            const w = serial.writeStringUnlocked;
            w("\n\n=== DOUBLE FAULT (#DF) on IST1 ===\n");
            w("RIP="); writeHexL(frame.rip); w(" CS="); writeHexL(frame.cs); w("\n");
            w("RSP="); writeHexL(frame.rsp); w(" SS="); writeHexL(frame.ss); w("\n");
            w("RFLAGS="); writeHexL(frame.rflags); w(" ERR="); writeHexL(frame.error_code); w("\n");
            w("RAX="); writeHexL(frame.rax); w(" RBX="); writeHexL(frame.rbx); w("\n");
            w("RCX="); writeHexL(frame.rcx); w(" RDX="); writeHexL(frame.rdx); w("\n");
            w("RSI="); writeHexL(frame.rsi); w(" RDI="); writeHexL(frame.rdi); w("\n");
            w("RBP="); writeHexL(frame.rbp); w(" R8="); writeHexL(frame.r8); w("\n");
            w("R9="); writeHexL(frame.r9); w(" R10="); writeHexL(frame.r10); w("\n");
            w("R11="); writeHexL(frame.r11); w(" R12="); writeHexL(frame.r12); w("\n");
            const cr2_df = asm volatile ("movq %%cr2, %[cr2]" : [cr2] "=r" (-> u64));
            const cr3_df = asm volatile ("movq %%cr3, %[cr3]" : [cr3] "=r" (-> u64));
            w("CR2="); writeHexL(cr2_df); w(" CR3="); writeHexL(cr3_df); w("\n");
            const tss_mod = @import("tss.zig");
            w("TSS.RSP0="); writeHexL(tss_mod.getRsp0()); w("\n");
            w("=== END #DF ===\n");
            serial.serial_lock.release(sflags);
            const main = @import("../../main.zig");
            main.halt();
        }

        // Page fault — try to resolve via demand paging or CoW before treating as fatal
        if (vector == 14) {
            const cr2 = asm volatile ("movq %%cr2, %[cr2]"
                : [cr2] "=r" (-> u64),
            );

            const fault = @import("../../mm/fault.zig");
            if (fault.resolve(cr2, frame.error_code)) {
                return; // Resolved — resume faulting instruction
            }

            // User-mode page fault → SIGSEGV (don't halt the kernel)
            if (frame.cs & 3 != 0) {
                // Print one-time SIGSEGV diagnostic (not klog — avoids serial flood)
                const sched = @import("../../proc/scheduler.zig");
                const pid: u64 = if (sched.currentProcess()) |p| p.pid else 0;
                serial.writeString("[segv] pid=");
                writeDecimal(pid);
                serial.writeString(" rip=0x");
                writeHex(frame.rip);
                serial.writeString(" cr2=0x");
                writeHex(cr2);
                serial.writeString(" rsp=0x");
                writeHex(frame.rsp);
                serial.writeString(" err=0x");
                writeHex(frame.error_code);
                serial.writeString("\n");
                const sig = @import("../../proc/signal.zig");
                if (sched.currentProcess()) |proc| {
                    sig.postSignal(proc, sig.SIGSEGV);
                    sig.checkAndDeliver(frame);
                }
                return;
            }
        }

        // User-mode exception (non-PF) → deliver appropriate signal
        if (frame.cs & 3 != 0) {
            const sig = @import("../../proc/signal.zig");
            const sched = @import("../../proc/scheduler.zig");
            const sig_num: u6 = switch (vector) {
                0, 16, 19 => sig.SIGFPE, // Division Error, x87 FP, SIMD FP
                6 => sig.SIGILL, // Invalid Opcode
                17 => sig.SIGBUS, // Alignment Check
                else => sig.SIGSEGV, // General Protection, etc.
            };
            // Detailed dump for #GP to find the non-canonical address
            if (vector == 13) {
                const pid2: u64 = if (sched.currentProcess()) |p| p.pid else 0;
                serial.writeString("[#GP] pid=");
                writeDecimal(pid2);
                serial.writeString(" rip=0x");
                writeHex(frame.rip);
                serial.writeString(" rax=0x");
                writeHex(frame.rax);
                serial.writeString(" rbx=0x");
                writeHex(frame.rbx);
                serial.writeString(" rcx=0x");
                writeHex(frame.rcx);
                serial.writeString(" rsi=0x");
                writeHex(frame.rsi);
                serial.writeString(" rdi=0x");
                writeHex(frame.rdi);
                serial.writeString(" rsp=0x");
                writeHex(frame.rsp);
                serial.writeString(" err=0x");
                writeHex(frame.error_code);
                serial.writeString("\n");
            }
            const exc_log = klog.scoped(.exc);
            const pid: u64 = if (sched.currentProcess()) |p| p.pid else 0;
            exc_log.warn("user_exception", .{ .vector = @as(u64, vector), .rip = frame.rip, .pid = pid, .sig = @as(u64, sig_num) });
            if (sched.currentProcess()) |proc| {
                sig.postSignal(proc, sig_num);
                sig.checkAndDeliver(frame);
            }
            return;
        }

        // Kernel exception — fatal, dump info and halt.
        // Flush klog ring buffer first for post-mortem analysis.
        klog.panicDump(64);

        // Print CR2 and key info FIRST (before exception_names access)
        // to avoid cascading faults hiding the real info.
        serial.writeString("\n!!! EXCEPTION #");
        writeDecimal(vector);
        serial.writeString(" RIP=0x");
        writeHex(frame.rip);
        serial.writeString(" ERR=0x");
        writeHex(frame.error_code);
        serial.writeString(" CS=0x");
        writeHex(frame.cs);
        serial.writeString(" RSP=0x");
        writeHex(frame.rsp);
        if (vector == 14) {
            const cr2_dump = asm volatile ("movq %%cr2, %[cr2]"
                : [cr2] "=r" (-> u64),
            );
            serial.writeString(" CR2=0x");
            writeHex(cr2_dump);
        }
        serial.writeString("\n");

        const main = @import("../../main.zig");
        main.halt();
    } else if (vector == 0x80) {
        // Syscall from userspace (int 0x80)
        const syscall = @import("../../proc/syscall.zig");
        syscall.dispatch(frame);
    } else if (vector >= 32 and vector < 48) {
        // Hardware IRQ (PIC)
        const irq = vector - 32;
        if (irq == 0) {
            // Timer: EOI BEFORE dispatch — timerTick may vacate a dead
            // process's kernel stack onto the idle stack and never return
            // through this frame. PIT is edge-triggered and IF stays 0 for
            // the whole handler, so the early EOI cannot nest ticks.
            pic.sendEoi(irq);
            irqHandler(irq, frame);
        } else {
            irqHandler(irq, frame);
            pic.sendEoi(irq);
        }
    } else if (vector >= 48 and vector < 64) {
        // PCI MSI-X window (gvnic notification blocks start at vector 48).
        // RX/TX work is done from the timer-tick net.poll; the interrupt only
        // needs an EOI. Without it the LAPIC ISR bit for this vector stays
        // in service forever, blocking every vector of equal or lower
        // priority class (includes all PIC IRQs 32–47).
        const lapic = @import("lapic.zig");
        lapic.eoi();
    } else if (vector == 250) {
        // Reschedule IPI. Its work is done by waking this CPU from its halt;
        // an AP still idling on its boot stack has no loop to re-check from,
        // so the handler enters the ready process itself.
        const lapic = @import("lapic.zig");
        lapic.eoi();
        const scheduler = @import("../../proc/scheduler.zig");
        scheduler.rescheduleIpi(frame);
    } else if (vector == 240) {
        // LAPIC timer — per-CPU scheduling tick (vector 240)
        const lapic = @import("lapic.zig");
        lapic.eoi();
        // Every CPU takes this tick; only the boot CPU's counts as time.
        if (@import("smp.zig").cpuId() == 0) {
            _ = @atomicRmw(u64, &tick_count, .Add, 1, .monotonic);
        }
        // Debug: check for CpuLocal.kernel_stack_top corruption
        const tss_mod2 = @import("tss.zig");
        tss_mod2.checkKstackIntegrity();
        // AP boot-stack overflow check (no-op on the BSP): the AP idles and
        // runs all IRQ housekeeping on that stack — catch an overflow loudly
        // before it silently shreds adjacent PMM pages.
        const smp_mod = @import("smp.zig");
        smp_mod.checkBootStackCanary();
        // klog.drain stays per-CPU: it is internally serialized and
        // draining from any ticking CPU keeps logs flowing even when the
        // elected housekeeping CPU stalls (the case the election handles).
        klog.drain();
        // net.poll is gated by the claim-by-CAS housekeeping election:
        // exactly one CPU polls per tick period in steady state, with
        // automatic CAS takeover if the claimant's heartbeat stalls. The
        // poll_busy guard inside poll() remains as the inner layer.
        const net = @import("../../net/net.zig");
        if (net.tickElect()) net.poll();
        const scheduler = @import("../../proc/scheduler.zig");
        scheduler.timerTick(frame);
    }
    // Other vectors: silently ignore

    // Check for pending signals before returning to userspace
    if (frame.cs & 3 != 0) {
        const sig = @import("../../proc/signal.zig");
        sig.checkAndDeliver(frame);
    }
}

// --- Hex printing without std.fmt (safe in exception context) ---

/// Write a byte directly to COM1 via port I/O — zero stack usage.
fn serialRawByte(ch: u8) void {
    asm volatile ("outb %[data], %[port]"
        :
        : [data] "{al}" (ch),
          [port] "N{dx}" (@as(u16, 0x3F8)),
    );
}

/// Write a string directly to COM1 — minimal stack.
fn serialRawStr(s: []const u8) void {
    for (s) |ch| {
        serialRawByte(ch);
    }
}

/// Write a 64-bit hex value directly to COM1 — no buffer, no function calls.
fn serialRawHex(value: u64) void {
    var shift: u6 = 60;
    while (true) {
        const nibble: u8 = @truncate((value >> shift) & 0xf);
        const ch: u8 = if (nibble < 10) '0' + nibble else 'a' + nibble - 10;
        serialRawByte(ch);
        if (shift == 0) break;
        shift -= 4;
    }
}

fn writeHex(value: u64) void {
    const hex = "0123456789abcdef";
    var buf: [16]u8 = undefined;
    var v = value;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        buf[i] = hex[@as(usize, @truncate(v & 0xf))];
        v >>= 4;
    }
    serial.writeString(&buf);
}

/// writeHex using writeStringUnlocked — caller must hold serial_lock
fn writeHexL(value: u64) void {
    const hex = "0123456789abcdef";
    var buf: [16]u8 = undefined;
    var v = value;
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        buf[i] = hex[@as(usize, @truncate(v & 0xf))];
        v >>= 4;
    }
    serial.writeStringUnlocked(&buf);
}

// --- IRQ handlers ---

var tick_count: u64 = 0;

fn writeDecimal(value: u64) void {
    if (value == 0) {
        serial.writeByte('0');
        return;
    }
    var buf: [20]u8 = undefined;
    var v = value;
    var i: usize = 20;
    while (v > 0) {
        i -= 1;
        buf[i] = @truncate((v % 10) + '0');
        v /= 10;
    }
    serial.writeString(buf[i..]);
}

fn irqHandler(irq: u8, frame: *InterruptFrame) void {
    switch (irq) {
        0 => {
            // PIT timer
            _ = @atomicRmw(u64, &tick_count, .Add, 1, .monotonic);

            // Drain structured log ring buffer to serial
            klog.drain();
            // Poll network stack — gated by the housekeeping election
            // (same claim as the LAPIC tick site; the PIT tick on the BSP
            // participates as one more elector, keeping both vectors
            // correct whether or not the LAPIC timer is active).
            const net = @import("../../net/net.zig");
            if (net.tickElect()) net.poll();
            // Preemptive scheduling
            const scheduler = @import("../../proc/scheduler.zig");
            scheduler.timerTick(frame);
        },
        1 => {
            // PS/2 keyboard
            const ps2 = @import("../../drivers/ps2_keyboard.zig");
            ps2.irqHandler();
        },
        4 => {
            // COM1 serial receive
            serial.rxInterrupt();
        },
        else => {
            const virtio_blk = @import("../../drivers/virtio_blk.zig");
            const virtio_net = @import("../../drivers/virtio_net.zig");
            var handled = false;
            if (irq == virtio_blk.irq) {
                virtio_blk.handleIrq();
                handled = true;
            }
            if (irq == virtio_net.irq) {
                virtio_net.handleIrq();
                handled = true;
            }
            if (!handled and irq != 15) {
                // IRQ 15 = spurious IDE interrupt, silently ignored
                const log = klog.scoped(.irq);
                log.warn("unhandled", .{ .irq = @as(u64, irq) });
            }
        },
    }
}

/// 100 Hz ticks since boot. Read from the TSC once it is calibrated; before
/// that (and if calibration failed) from the boot CPU's timer interrupts.
pub fn getTickCount() u64 {
    return tsc.ticks() orelse @atomicLoad(u64, &tick_count, .monotonic);
}

// --- Init ---

pub fn init() void {
    // Fill all 256 IDT entries with our stubs
    for (0..256) |i| {
        const addr = @intFromPtr(stubs[i]);
        idt_entries[i] = makeGate(addr, 0);
    }

    idt_ptr = .{
        .limit = @sizeOf(@TypeOf(idt_entries)) - 1,
        .base = @intFromPtr(&idt_entries),
    };

    // Vector 8 (#DF) uses IST=1 — dedicated stack so it runs even with corrupt main stack
    idt_entries[8].ist = 1;

    // Allow ring 3 to use int 0x80 for syscalls (DPL=3)
    // 0xEE = P=1, DPL=3, 0, interrupt gate (0xE)
    idt_entries[0x80].type_attr = 0xEE;

    idt_ptr = .{
        .limit = @sizeOf(@TypeOf(idt_entries)) - 1,
        .base = @intFromPtr(&idt_entries),
    };

    asm volatile ("lidt (%[idt_ptr])"
        :
        : [idt_ptr] "r" (&idt_ptr),
    );

    const log = klog.scoped(.cpu);
    log.info("idt_loaded", .{});
}

/// Load the shared IDT on an AP (secondary CPU).
/// IDT entries are the same for all CPUs — just need to run lidt.
pub fn loadForAp() void {
    asm volatile ("lidt (%[idt_ptr])"
        :
        : [idt_ptr] "r" (&idt_ptr),
    );
}
