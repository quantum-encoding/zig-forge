/// ARM64 Preemptive scheduler with per-CPU runqueues.
///
/// Each CPU has its own runqueue (singly-linked list of ready processes).
/// Local scheduling decisions only touch the local runqueue — no global
/// lock contention. Cross-CPU operations (wake, load balance) acquire
/// the target CPU's runqueue lock.
///
/// Context switch works by modifying the TrapFrame on the stack:
/// the exception return (eret) will restore the new process's state.

const process = @import("process.zig");
const vmm = @import("vmm.zig");
const pmm = @import("pmm.zig");
const uart = @import("uart.zig");
const exception = @import("exception.zig");
const timer = @import("timer.zig");
const spinlock = @import("spinlock.zig");
const smp = @import("smp.zig");
const gic = @import("gic.zig");
const rq = @import("runqueue.zig");

pub const TIMESLICE_TICKS: u64 = 10; // 100ms at 100 Hz timer

// Deadlock detector
var all_idle_ticks: u32 = 0;
var deadlock_dumped: bool = false;

/// Global lock — only for diagnostics and cross-CPU process table scans.
/// NOT on the hot scheduling path (timerTick, blockAndSchedule use per-CPU rq locks).
pub var sched_lock: spinlock.IrqSpinlock = .{};

// --- SCHED_DEDICATED ---
pub fn isDedicated() bool {
    return smp.current().dedicated_pid != 0;
}
pub fn setDedicated(pid: u64) void {
    smp.current().dedicated_pid = pid;
}
pub fn clearDedicated() void {
    smp.current().dedicated_pid = 0;
}
pub fn clearDedicatedIfOwner(pid: u64) void {
    const cpu = smp.current();
    if (cpu.dedicated_pid == pid) cpu.dedicated_pid = 0;
}

pub fn currentProcess() ?*process.Process {
    return smp.current().current_process;
}
pub fn currentProcessIndex() ?usize {
    return smp.current().current_idx;
}

/// Start the first user process. Does not return.
pub fn startFirst(proc: *process.Process) noreturn {
    const cpu = smp.current();

    // Find this process in the table
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.pid == proc.pid) {
                cpu.current_idx = i;
                break;
            }
        }
    }

    proc.state = .running;
    proc.cpu_id = @intCast(cpu.cpu_id);
    proc.home_cpu = cpu.cpu_id;
    cpu.current_process = proc;
    cpu.kernel_stack_top = proc.kernel_stack_top;
    cpu.slice_remaining = TIMESLICE_TICKS;
    cpu.idle = false;

    restoreTlsBase(proc);
    vmm.switchAddressSpace(vmm.PhysAddr.from(proc.page_table));

    uart.print("[sched] CPU {} starting PID {} at {x}\n", .{ cpu.cpu_id, proc.pid, proc.context.elr });
    jumpToUserMode(&proc.context);
}

fn jumpToUserMode(ctx: *const process.Context) noreturn {
    asm volatile ("msr SP_EL0, %[sp]" :: [sp] "r" (ctx.sp));
    asm volatile ("msr ELR_EL1, %[elr]" :: [elr] "r" (ctx.elr));
    asm volatile ("msr SPSR_EL1, %[spsr]" :: [spsr] "r" (ctx.spsr));
    // Restore FP/SIMD state. Required for the idle-stack entry path
    // (enterProcess), which erets into an arbitrary preempted context without
    // going through the exc_return TrapFrame pop that normally restores q0-q31.
    asm volatile ("msr FPCR, %[v]" :: [v] "r" (ctx.fpcr));
    asm volatile ("msr FPSR, %[v]" :: [v] "r" (ctx.fpsr));
    asm volatile (
        \\ldp q0, q1, [%[simd], #0]
        \\ldp q2, q3, [%[simd], #32]
        \\ldp q4, q5, [%[simd], #64]
        \\ldp q6, q7, [%[simd], #96]
        \\ldp q8, q9, [%[simd], #128]
        \\ldp q10, q11, [%[simd], #160]
        \\ldp q12, q13, [%[simd], #192]
        \\ldp q14, q15, [%[simd], #224]
        \\ldp q16, q17, [%[simd], #256]
        \\ldp q18, q19, [%[simd], #288]
        \\ldp q20, q21, [%[simd], #320]
        \\ldp q22, q23, [%[simd], #352]
        \\ldp q24, q25, [%[simd], #384]
        \\ldp q26, q27, [%[simd], #416]
        \\ldp q28, q29, [%[simd], #448]
        \\ldp q30, q31, [%[simd], #480]
        :
        : [simd] "r" (&ctx.simd),
    );
    // GPR restore. CRITICAL: the template restores EVERY general register, so
    // the allocator-chosen %[ctx] base is always one of the destinations —
    // loading it mid-sequence would redirect the remaining loads to garbage
    // (observed: base assigned x8, clobbered by `ldp x8, x9`, then x10-x30
    // loaded from flash — corrupted every resumed context). Copy the base to
    // x1, restore x2-x30 first, and load x0/x1 LAST in a single ldp (legal:
    // Rn == Rt2 without writeback), mirroring exc_return.
    asm volatile (
        \\mov x1, %[ctx]
        \\ldp x2, x3, [x1, #16]
        \\ldp x4, x5, [x1, #32]
        \\ldp x6, x7, [x1, #48]
        \\ldp x8, x9, [x1, #64]
        \\ldp x10, x11, [x1, #80]
        \\ldp x12, x13, [x1, #96]
        \\ldp x14, x15, [x1, #112]
        \\ldp x16, x17, [x1, #128]
        \\ldp x18, x19, [x1, #144]
        \\ldp x20, x21, [x1, #160]
        \\ldp x22, x23, [x1, #176]
        \\ldp x24, x25, [x1, #192]
        \\ldp x26, x27, [x1, #208]
        \\ldp x28, x29, [x1, #224]
        \\ldr x30, [x1, #240]
        \\ldp x0, x1, [x1, #0]
        \\eret
        :
        : [ctx] "r" (&ctx.x),
    );
    unreachable;
}

// ============================================================================
// Timer tick — per-CPU, no global lock on hot path
// ============================================================================

pub fn timerTick(frame: *exception.TrapFrame) void {
    const cpu = smp.current();
    cpu.slice_remaining -|= 1;
    if (cpu.slice_remaining > 0) return;

    cpu.slice_remaining = TIMESLICE_TICKS;

    const in_kernel = (frame.spsr & 0xF) != 0;

    // Check wake ticks for processes assigned to this CPU
    rq.checkWakeTicks(cpu.cpu_id);

    // Fix orphaned processes (running state but no CPU)
    for (0..process.MAX_PROCESSES) |fix_i| {
        if (process.getProcess(fix_i)) |fix_p| {
            if (fix_p.state == .running and fix_p.cpu_id < 0) {
                fix_p.state = .ready;
                rq.enqueue(fix_p.home_cpu, fix_p);
            }
        }
    }

    // Idle CPU in EL1: try local runqueue, then steal from others
    if (in_kernel and cpu.idle) {
        deadlockCheck();

        if (rq.dequeueLocal()) |new_proc| {
            switchTo(frame, cpu, new_proc);
        } else if (rq.trySteal(cpu.cpu_id)) |stolen| {
            switchTo(frame, cpu, stolen);
        }
        return;
    }

    // Non-idle CPU in EL1: cannot preempt kernel code
    if (in_kernel) {
        stuckKernelCheck(cpu, frame);
        return;
    }

    // SCHED_DEDICATED: never preempt the dedicated process
    if (cpu.dedicated_pid != 0) {
        if (cpu.current_process) |proc| {
            if (proc.pid == cpu.dedicated_pid) return;
        }
    }

    // CPU has no process — try to pick one up
    if (cpu.current_idx == smp.PerCpu.NO_PROCESS) {
        if (rq.dequeueLocal()) |new_proc| {
            switchTo(frame, cpu, new_proc);
        } else if (rq.trySteal(cpu.cpu_id)) |stolen| {
            switchTo(frame, cpu, stolen);
        }
        return;
    }

    // Normal preemption: current process's timeslice expired
    const cur_idx = cpu.current_idx;
    const old_proc = process.getProcess(cur_idx) orelse return;

    // Current process is dead (exited, or killed from another CPU): never
    // resume it, never idle on its kernel stack, and never publish it
    // reapable (cpu_id = -1) while this CPU still executes on that stack.
    // schedule() vacates onto the per-CPU idle stack first.
    if (old_proc.state == .zombie) {
        schedule(frame);
        return;
    }

    // Try to get next process from local runqueue
    const new_proc = rq.dequeueLocal() orelse {
        return; // Keep running current process
    };

    checkStackCanary(old_proc);

    // Save old context
    old_proc.tls_base = asm volatile ("mrs %[tls], TPIDR_EL0"
        : [tls] "=r" (-> u64),
    );
    saveContext(frame, &old_proc.context);
    // The TrapFrame pop and eret still execute on old_proc's kernel stack.
    // Claim it until the next EL0-entry exception (which proves the eret
    // completed) so a concurrent kill+reap can't free the stack under our
    // return path, and so no other CPU resumes old_proc onto it meanwhile.
    old_proc.kstack_parked_cpu = @intCast(cpu.cpu_id);
    cpu.pending_kstack_release = old_proc;
    if (old_proc.state == .running) {
        old_proc.state = .ready;
        // Re-enqueue the preempted process on this CPU's runqueue
        rq.enqueueLocal(old_proc);
    }
    @atomicStore(i32, &old_proc.cpu_id, -1, .release);

    // Switch to new process
    const new_idx = findIdx(new_proc);
    restoreContext(frame, &new_proc.context);
    new_proc.state = .running;
    new_proc.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = new_idx;
    cpu.current_process = new_proc;
    cpu.kernel_stack_top = new_proc.kernel_stack_top;

    restoreTlsBase(new_proc);
    vmm.switchAddressSpace(vmm.PhysAddr.from(new_proc.page_table));
}

// ============================================================================
// Schedule — called when the CURRENT PROCESS IS DEAD (sysExit, kill paths).
// The caller has already marked it zombie; its context is never saved.
//
// INVARIANT (reap safety): a zombie may only be reaped — kernel stack freed,
// slot recycled — once no CPU is executing on its kernel stack. wait4/waitid
// enforce this by requiring cpu_id == -1 AND kstack_parked_cpu == -1. This
// function therefore VACATES the dying process's kernel stack onto the
// per-CPU idle stack BEFORE publishing cpu_id = -1. It never returns to the
// caller (the caller's frames live on the dying stack); the next process is
// entered via a direct eret from its saved context.
// ============================================================================

pub fn schedule(frame: *exception.TrapFrame) void {
    _ = frame; // Lives on the dying stack — never touched again.
    const cpu = smp.current();
    const old = cpu.current_process;
    cpu.current_process = null;
    cpu.current_idx = smp.PerCpu.NO_PROCESS;
    cpu.idle = true;
    switchStackAndCall(
        smp.idleStackTop(cpu.cpu_id),
        if (old) |p| @intFromPtr(p) else 0,
        &exitVacated,
    );
}

/// Switch SP to `sp_top` and tail-jump to `func(arg)`. The single asm block
/// guarantees no stack access between the SP switch and the branch; all
/// inputs are in registers before the switch.
fn switchStackAndCall(
    sp_top: u64,
    arg: u64,
    func: *const fn (u64) callconv(.c) noreturn,
) noreturn {
    // Whatever this CPU was in the middle of on the old stack is over.
    exception.kernelStackAbandoned(smp.current().cpu_id);
    asm volatile (
        \\mov sp, %[stk]
        \\br %[f]
        :
        : [stk] "r" (sp_top),
          [f] "r" (func),
          [arg] "{x0}" (arg),
        : .{ .memory = true }
    );
    unreachable;
}

/// Running on the idle stack after abandoning a dead process's kernel stack.
/// Only NOW is it safe to publish the process as off-CPU (reapable) and wake
/// its reaper — this CPU holds no frames on the dead stack anymore.
fn exitVacated(old_ptr: u64) callconv(.c) noreturn {
    // Leave the dying process's ADDRESS SPACE before publishing it reapable:
    // wait4's destroyAddressSpace frees the page tables, and this CPU's TTBR0
    // must never reference them while idling (observed under load: level-0
    // instruction abort on kernel text — even the exception vector became
    // unfetchable — when a CPU idled in a reaped zombie's address space).
    vmm.leaveUserSpace();
    if (old_ptr != 0) {
        const old: *process.Process = @ptrFromInt(old_ptr);
        // Read before the release store: the slot may be reaped and recycled
        // the instant cpu_id == -1 becomes visible.
        const parent_pid = old.parent_pid;
        const is_zombie = old.state == .zombie;
        @atomicStore(i32, &old.cpu_id, -1, .release);
        if (is_zombie) wakeReaper(parent_pid);
    }
    idleLoop();
}

/// Running on the idle stack after abandoning a PARKED process that died
/// under us (killed while this CPU was parked on its kernel stack in
/// blockAndSchedule). cpu_id is already -1; release the parking claim and
/// wake the reaper, which was skipping the zombie while the claim was held.
fn parkedZombieVacated(old_ptr: u64) callconv(.c) noreturn {
    // See exitVacated: leave the zombie's address space before releasing the
    // claim that is holding off the reaper's destroyAddressSpace.
    vmm.leaveUserSpace();
    const old: *process.Process = @ptrFromInt(old_ptr);
    const parent_pid = old.parent_pid;
    @atomicStore(i32, &old.kstack_parked_cpu, -1, .release);
    wakeReaper(parent_pid);
    idleLoop();
}

/// Wake a parent blocked in wait4 so it can reap a newly reapable zombie.
/// Mirrors sysExit's wake condition: only blocked_on_wait parents.
fn wakeReaper(parent_pid: u64) void {
    if (parent_pid == 0) return;
    if (process.findByPid(parent_pid)) |parent| {
        if (parent.state == .blocked_on_wait) {
            wakeProcess(parent.pid);
        }
    }
}

/// Idle on the per-CPU idle stack (never freed — always safe for IRQ frames).
/// Picks up work directly, or via timerTick's idle path from the IRQ that
/// wakes the wfi.
fn idleLoop() noreturn {
    const cpu = smp.current();
    cpu.idle = true;
    if (!smp.idleStackCanaryOk(cpu.cpu_id)) {
        uart.print("[sched] CPU {} IDLE STACK OVERFLOW\n", .{cpu.cpu_id});
        @panic("idle stack overflow");
    }
    // On the idle stack this CPU holds no frames on any process stack, so any
    // abandoned parking claim can be released immediately.
    drainPendingRelease();
    while (true) {
        asm volatile ("msr DAIFSet, #2");
        if (rq.dequeueLocal()) |p| enterProcess(cpu, p);
        if (rq.trySteal(cpu.cpu_id)) |p| enterProcess(cpu, p);
        asm volatile ("msr DAIFClr, #2");
        asm volatile ("wfi");
    }
}

/// Enter a ready process directly from the idle stack. There is no TrapFrame
/// to pop, so this erets straight from the saved context (jumpToUserMode
/// restores GP + FP/SIMD state).
fn enterProcess(cpu: *smp.PerCpu, p: *process.Process) noreturn {
    claimStack(p, cpu.cpu_id);
    const idx = findIdx(p);
    p.state = .running;
    p.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = idx;
    cpu.current_process = p;
    cpu.kernel_stack_top = p.kernel_stack_top;
    cpu.slice_remaining = TIMESLICE_TICKS;
    cpu.idle = false;
    restoreTlsBase(p);
    vmm.switchAddressSpace(vmm.PhysAddr.from(p.page_table));
    jumpToUserMode(&p.context);
}

/// Called at exception entry when the interrupted context was EL0. Being in
/// EL0 proves the previous eret completed, so any kernel stack this CPU
/// abandoned (parking claim or preemption claim) holds no live frames —
/// release the claim so the process can be stolen or, if it died, reaped.
pub fn drainPendingRelease() void {
    const cpu = smp.current();
    if (cpu.pending_kstack_release) |pp| {
        cpu.pending_kstack_release = null;
        // Read before the release store — the slot may recycle right after.
        const parent_pid = pp.parent_pid;
        const was_zombie = pp.state == .zombie;
        @atomicStore(i32, &pp.kstack_parked_cpu, -1, .release);
        if (was_zombie) wakeReaper(parent_pid);
    }
}

/// This CPU is abandoning the park-claimed process `parked` by switching to
/// `target`. If target IS the parked process we are resuming it on its own
/// stack (claimStack clears the claim); otherwise our frames on its stack die
/// at the coming eret — schedule the claim release for the next EL0-entry
/// exception.
fn resolveParkClaim(cpu: *smp.PerCpu, target: *process.Process) void {
    if (cpu.parked_on) |pp| {
        cpu.parked_on = null;
        if (pp != target) {
            cpu.pending_kstack_release = pp;
        }
    }
}

// ============================================================================
// Block and schedule — process is blocking (pipe, futex, wait, etc.)
// ============================================================================

pub fn blockAndSchedule(frame: *exception.TrapFrame) void {
    const cpu = smp.current();
    if (cpu.current_idx == smp.PerCpu.NO_PROCESS) return;
    const cur_idx = cpu.current_idx;
    const old_proc = process.getProcess(cur_idx) orelse return;

    // Interruptible block: with a deliverable signal pending, don't park —
    // return so the syscall path reaches signal.checkAndDeliver (delivery,
    // or termination for default-fatal signals like SIGINT). The caller
    // already set frame.elr back to the svc, so a handled-and-ignored
    // signal simply replays the syscall and blocks normally next time.
    if (!old_proc.killed and old_proc.state != .zombie and
        (old_proc.sig_pending & ~old_proc.sig_mask) != 0)
    {
        // Decline to sleep, unless a waker on another CPU has already made
        // the process ready and queued it: then the park goes ahead, and
        // that queue entry finds the process parked as it expects.
        switch (@atomicLoad(process.ProcessState, &old_proc.state, .acquire)) {
            .ready => {},
            .blocked, .blocked_on_pipe, .blocked_on_wait, .blocked_on_futex, .blocked_on_net => {
                if (process.leaveBlocked(old_proc, .running)) {
                    old_proc.park_refused = true;
                    return;
                }
            },
            else => {
                old_proc.state = .running;
                old_proc.park_refused = true;
                return;
            },
        }
    }
    old_proc.syscall_restart_pc = frame.elr;

    // Claim old_proc's kernel stack: this CPU keeps executing on it (the
    // park loop below, and the frame pop on every exit path) until it erets.
    // Another CPU resuming old_proc before then would put two CPUs on one
    // kernel stack, and a reaper freeing it would free a live stack. Cleared
    // when this CPU next runs old_proc (claimStack), or at the first
    // EL0-entry exception after this CPU switched away from it
    // (drainPendingRelease); trySteal skips claimed processes and
    // wait4/waitid skip claimed zombies.
    old_proc.kstack_parked_cpu = @intCast(cpu.cpu_id);
    cpu.parked_on = old_proc;

    old_proc.tls_base = asm volatile ("mrs %[tls], TPIDR_EL0"
        : [tls] "=r" (-> u64),
    );
    saveContext(frame, &old_proc.context);
    // Publish off-CPU only after the stack claim above: wait4's reap guard
    // reads cpu_id with acquire, then the claim, and must never observe
    // (cpu_id == -1, claim == -1) while this CPU is still on the stack.
    @atomicStore(i32, &old_proc.cpu_id, -1, .release);

    if (old_proc.killed and old_proc.state != .zombie) {
        old_proc.state = .zombie;
    }

    // Try local runqueue
    if (rq.dequeueLocal()) |new_proc| {
        resolveParkClaim(cpu, new_proc);
        claimStack(new_proc, cpu.cpu_id);
        const new_idx = findIdx(new_proc);
        restoreContext(frame, &new_proc.context);
        new_proc.state = .running;
        new_proc.cpu_id = @intCast(cpu.cpu_id);
        cpu.current_idx = new_idx;
        cpu.current_process = new_proc;
        cpu.slice_remaining = TIMESLICE_TICKS;
        cpu.kernel_stack_top = new_proc.kernel_stack_top;

        restoreTlsBase(new_proc);
        vmm.switchAddressSpace(vmm.PhysAddr.from(new_proc.page_table));
        return;
    }

    // Try stealing
    if (rq.trySteal(cpu.cpu_id)) |stolen| {
        resolveParkClaim(cpu, stolen);
        claimStack(stolen, cpu.cpu_id);
        const new_idx = findIdx(stolen);
        restoreContext(frame, &stolen.context);
        stolen.state = .running;
        stolen.cpu_id = @intCast(cpu.cpu_id);
        cpu.current_idx = new_idx;
        cpu.current_process = stolen;
        cpu.slice_remaining = TIMESLICE_TICKS;
        cpu.kernel_stack_top = stolen.kernel_stack_top;

        restoreTlsBase(stolen);
        vmm.switchAddressSpace(vmm.PhysAddr.from(stolen.page_table));
        return;
    }

    // Nothing to run — idle and wait
    cpu.current_idx = smp.PerCpu.NO_PROCESS;
    cpu.current_process = null;
    cpu.idle = true;

    while (true) {
        // Parked process died under us (killed while blocked): it will never
        // become .ready again, so vacate its kernel stack onto the idle stack
        // and release the parking claim there — the reaper is skipping this
        // zombie while the claim is held. (IRQs are masked at this point.)
        if (old_proc.state == .zombie) {
            cpu.parked_on = null;
            switchStackAndCall(
                smp.idleStackTop(cpu.cpu_id),
                @intFromPtr(old_proc),
                &parkedZombieVacated,
            );
        }

        asm volatile ("msr DAIFClr, #2");
        asm volatile ("wfi");
        asm volatile ("msr DAIFSet, #2");

        // Check if our process was woken
        if (old_proc.state == .ready and old_proc.cpu_id < 0) {
            rq.removeFromQueue(old_proc.home_cpu, old_proc);

            cpu.parked_on = null;
            claimStack(old_proc, cpu.cpu_id);
            restoreContext(frame, &old_proc.context);
            old_proc.state = .running;
            old_proc.cpu_id = @intCast(cpu.cpu_id);
            cpu.current_idx = cur_idx;
            cpu.current_process = old_proc;
            cpu.kernel_stack_top = old_proc.kernel_stack_top;
            cpu.slice_remaining = TIMESLICE_TICKS;
            cpu.idle = false;

            restoreTlsBase(old_proc);
            return;
        }

        if (rq.dequeueLocal()) |new_proc| {
            resolveParkClaim(cpu, new_proc);
            claimStack(new_proc, cpu.cpu_id);
            const new_idx = findIdx(new_proc);
            restoreContext(frame, &new_proc.context);
            new_proc.state = .running;
            new_proc.cpu_id = @intCast(cpu.cpu_id);
            cpu.current_idx = new_idx;
            cpu.current_process = new_proc;
            cpu.slice_remaining = TIMESLICE_TICKS;
            cpu.idle = false;
            cpu.kernel_stack_top = new_proc.kernel_stack_top;

            restoreTlsBase(new_proc);
            vmm.switchAddressSpace(vmm.PhysAddr.from(new_proc.page_table));
            return;
        }

        if (rq.trySteal(cpu.cpu_id)) |stolen| {
            resolveParkClaim(cpu, stolen);
            claimStack(stolen, cpu.cpu_id);
            const new_idx = findIdx(stolen);
            restoreContext(frame, &stolen.context);
            stolen.state = .running;
            stolen.cpu_id = @intCast(cpu.cpu_id);
            cpu.current_idx = new_idx;
            cpu.current_process = stolen;
            cpu.slice_remaining = TIMESLICE_TICKS;
            cpu.idle = false;
            cpu.kernel_stack_top = stolen.kernel_stack_top;

            restoreTlsBase(stolen);
            vmm.switchAddressSpace(vmm.PhysAddr.from(stolen.page_table));
            return;
        }
    }
}

// ============================================================================
// Wake a blocked process — enqueue on its home CPU's runqueue
// ============================================================================

pub fn wakeProcess(pid: u64) void {
    if (process.findByPid(pid)) |p| {
        // Only the caller that takes it out of its blocked state queues it:
        // a second entry on a run queue would let two CPUs run the process.
        if (process.leaveBlocked(p, .ready)) {
            rq.enqueue(p.home_cpu, p);

            // IPI to wake idle CPU
            const my_cpu = smp.current().cpu_id;
            const target = p.home_cpu;
            if (target < smp.online_cpus and target != my_cpu) {
                if (smp.per_cpu_data[target].idle) {
                    gic.sendSGI(target, gic.SGI_RESCHEDULE);
                }
            }
        }
    }
}

/// Enqueue a newly created/forked process on the least-loaded CPU.
pub fn makeRunnable(proc: *process.Process) void {
    const target = rq.leastLoadedCpu();
    proc.home_cpu = target;
    proc.state = .ready;
    rq.enqueue(target, proc);

    const my_cpu = smp.current().cpu_id;
    if (target != my_cpu and target < smp.online_cpus) {
        if (smp.per_cpu_data[target].idle) {
            gic.sendSGI(target, gic.SGI_RESCHEDULE);
        }
    }
}

// ============================================================================
// Internal helpers
// ============================================================================

fn switchTo(frame: *exception.TrapFrame, cpu: *smp.PerCpu, new_proc: *process.Process) void {
    // If this IRQ interrupted a park loop (wfi in blockAndSchedule), the park
    // is being abandoned here — arrange for its stack claim to be released
    // once we have provably ereted off that stack.
    resolveParkClaim(cpu, new_proc);
    claimStack(new_proc, cpu.cpu_id);
    const idx = findIdx(new_proc);
    restoreContext(frame, &new_proc.context);
    new_proc.state = .running;
    new_proc.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = idx;
    cpu.current_process = new_proc;
    cpu.kernel_stack_top = new_proc.kernel_stack_top;
    cpu.slice_remaining = TIMESLICE_TICKS;
    cpu.idle = false;

    restoreTlsBase(new_proc);
    vmm.switchAddressSpace(vmm.PhysAddr.from(new_proc.page_table));
}

fn findIdx(proc: *process.Process) usize {
    return process.findIndexByPid(proc.pid) orelse smp.PerCpu.NO_PROCESS;
}

/// Release a kernel-stack parking claim held by THIS CPU. Called whenever a
/// CPU is about to run a process: if the claim is ours, we have necessarily
/// finished the parked loop on that stack (a CPU is sequential), so it is
/// safe to run the process on it again. A foreign claim is never cleared
/// here — trySteal's skip keeps foreign-claimed processes off other CPUs.
fn claimStack(proc: *process.Process, cpu_id: u32) void {
    if (proc.kstack_parked_cpu == @as(i32, @intCast(cpu_id))) {
        proc.kstack_parked_cpu = -1;
    }
}

fn restoreTlsBase(proc: *process.Process) void {
    if (proc.tls_base != 0) {
        asm volatile ("msr TPIDR_EL0, %[tls]" :: [tls] "r" (proc.tls_base));
    }
}

fn saveContext(frame: *const exception.TrapFrame, ctx: *process.Context) void {
    for (0..31) |i| ctx.x[i] = frame.x[i];
    ctx.sp = frame.sp;
    ctx.elr = frame.elr;
    ctx.spsr = frame.spsr & ~@as(u64, 0xF | (1 << 20));
    for (0..32) |i| ctx.simd[i] = frame.simd[i];
    ctx.fpcr = frame.fpcr;
    ctx.fpsr = frame.fpsr;
}

fn restoreContext(frame: *exception.TrapFrame, ctx: *const process.Context) void {
    for (0..31) |i| frame.x[i] = ctx.x[i];
    frame.sp = ctx.sp;
    frame.elr = ctx.elr;
    frame.spsr = ctx.spsr & ~@as(u64, 0xF | (1 << 20));
    for (0..32) |i| frame.simd[i] = ctx.simd[i];
    frame.fpcr = ctx.fpcr;
    frame.fpsr = ctx.fpsr;
}

fn checkStackCanary(proc: *process.Process) void {
    if (proc.kernel_stack_phys == 0) return;
    const canary_ptr: *const u64 = @ptrFromInt(proc.kernel_stack_phys);
    if (canary_ptr.* != pmm.STACK_CANARY) {
        uart.writeString("\n!!! KERNEL STACK OVERFLOW DETECTED !!!\n");
        uart.print("[canary] PID={} kstack_phys=0x{x}\n", .{ proc.pid, proc.kernel_stack_phys });
        uart.print("[canary] Expected 0x{x} found 0x{x}\n", .{ pmm.STACK_CANARY, canary_ptr.* });
        @panic("kernel stack overflow");
    }
}

fn stuckKernelCheck(cpu: *smp.PerCpu, frame: *exception.TrapFrame) void {
    const stuck_detect = struct {
        var kernel_ticks: [smp.MAX_CPUS]u32 = @as([smp.MAX_CPUS]u32, @splat(0));
    };
    const ci = cpu.cpu_id;
    if (ci < smp.MAX_CPUS) {
        stuck_detect.kernel_ticks[ci] += 1;
        if (stuck_detect.kernel_ticks[ci] == 30) {
            if (cpu.current_process) |proc| {
                uart.print("[sched] CPU {} stuck in kernel for P{} ELR={x} LR={x} X8={} SP={x}\n", .{
                    ci, proc.pid, frame.elr, frame.x[30], frame.x[8], frame.sp,
                });
            }
        }
    }
}

fn deadlockCheck() void {
    var any_running = false;
    for (0..smp.MAX_CPUS) |ci| {
        if (ci < smp.online_cpus and !smp.per_cpu_data[ci].idle) {
            any_running = true;
            break;
        }
    }
    // All CPUs idle is only a real problem if a runnable (.ready) process
    // exists that isn't being scheduled. Otherwise every process is legitimately
    // blocked on I/O (console read, net accept, wait4) and will be woken by an
    // interrupt — an idle login prompt is not a deadlock.
    if (!any_running and anyReadyProcess()) {
        all_idle_ticks += 1;
        if (all_idle_ticks >= 100 and !deadlock_dumped) {
            deadlock_dumped = true;
            uart.writeString("[sched] DEADLOCK: runnable process not scheduled. Process states:\n");
            dumpProcessStates();
            rq.printStats();
        }
    } else {
        all_idle_ticks = 0;
        deadlock_dumped = false;
    }
}

/// True if any live (non-idle) process is in the runnable `.ready` state.
fn anyReadyProcess() bool {
    for (0..process.MAX_PROCESSES) |pi| {
        if (process.getProcess(pi)) |p| {
            if (p.pid != 0 and p.state == .ready) return true;
        }
    }
    return false;
}

fn dumpProcessStates() void {
    for (0..process.MAX_PROCESSES) |pi| {
        if (process.getProcess(pi)) |p| {
            if (p.pid != 0) {
                const state_str: []const u8 = switch (p.state) {
                    .ready => "ready",
                    .running => "running",
                    .zombie => "zombie",
                    .blocked => "blocked",
                    .blocked_on_wait => "wait4",
                    .blocked_on_pipe => "pipe",
                    .blocked_on_futex => "futex",
                    .blocked_on_net => "net",
                    .stopped => "stopped",
                };
                uart.print("  P{} tgid={} state=", .{ p.pid, p.tgid });
                uart.writeString(state_str);
                uart.print(" parent={} cpu={} home={} killed={}\n", .{
                    p.parent_pid, p.cpu_id, p.home_cpu, @intFromBool(p.killed),
                });
            }
        }
    }
}
