/// Preemptive round-robin scheduler — SMP-aware.
///
/// Each CPU maintains its own current_process, current_idx, and slice_remaining
/// via the CpuLocal struct (accessed through GS_BASE). Context switch works by
/// overwriting the InterruptFrame in-place.
///
/// Process selection uses a global pickNext with atomic state claim to prevent
/// two CPUs from picking the same process. Per-CPU runqueues (Step 5 optimization)
/// can be added later.
///
/// Every CPU schedules. All of this runs under the kernel lock (klock.zig),
/// which a CPU gives up in exactly three places here: before the iretq that
/// starts the first process, before the iretq that enters a process from the
/// idle stack, and around each halt that waits for an interrupt. Returns to
/// ring 3 through an interrupt frame release it in interruptDispatch.

const process = @import("process.zig");
const tss_mod = @import("../arch/x86_64/tss.zig");
const syscall_entry = @import("../arch/x86_64/syscall_entry.zig");
const gdt = @import("../arch/x86_64/gdt.zig");
const vmm = @import("../mm/vmm.zig");
const pmm = @import("../mm/pmm.zig");
const hhdm = @import("../mm/hhdm.zig");
const idt = @import("../arch/x86_64/idt.zig");
const serial = @import("../arch/x86_64/serial.zig");
const types = @import("../types.zig");
const klog = @import("../klog/klog.zig");
const smp = @import("../arch/x86_64/smp.zig");
const spinlock = @import("../arch/x86_64/spinlock.zig");
const klock = @import("../arch/x86_64/klock.zig");
const lapic = @import("../arch/x86_64/lapic.zig");

const TIMESLICE_TICKS: u64 = 10; // 100ms at 100 Hz

/// Scheduler lock — protects pickNext + state transitions.
/// Held briefly during process selection to prevent two CPUs
/// from claiming the same ready process.
var sched_lock: spinlock.IrqSpinlock = .{};

// --- SCHED_DEDICATED support ---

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
    if (cpu.dedicated_pid == pid) {
        cpu.dedicated_pid = 0;
    }
}

pub fn currentProcess() ?*process.Process {
    return smp.current().current_process;
}

pub fn currentProcessIndex() ?usize {
    return smp.current().current_idx;
}

/// Start the first user process on the BSP. Does not return.
pub fn startFirst(proc: *process.Process) noreturn {
    serial.writeString("[sched] startFirst: find proc\n");
    const cpu = smp.current();

    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.pid == proc.pid) {
                cpu.current_idx = i;
                cpu.current_process = proc;
                break;
            }
        }
    }

    proc.state = .running;
    proc.cpu_id = @intCast(cpu.cpu_id);
    cpu.idle = false;

    serial.writeString("[sched] startFirst: TSS+FS\n");
    bindProcess(cpu, proc);

    const new_rsp = proc.kernel_stack_top - 64;
    const new_cr3 = proc.page_table;
    const ctx = proc.context;
    cpu.active_cr3 = new_cr3;
    // Held since early boot (main); from here the other CPUs may schedule.
    klock.release();

    asm volatile (
        \\fxrstor (%[fpu])
        \\movq %[new_rsp], %%rsp
        \\movq %[new_cr3], %%cr3
        \\pushq %[ss]
        \\pushq %[user_rsp]
        \\pushq %[rflags]
        \\pushq %[cs]
        \\pushq %[rip]
        \\iretq
        :
        : [new_rsp] "r" (new_rsp),
          [new_cr3] "r" (new_cr3),
          [ss] "r" (ctx.ss),
          [user_rsp] "r" (ctx.rsp),
          [rflags] "r" (ctx.rflags),
          [cs] "r" (ctx.cs),
          [rip] "r" (ctx.rip),
          [fpu] "r" (&proc.fpu_state),
        : .{ .memory = true }
    );
    unreachable;
}

/// Point this CPU's ring-3 state at `proc`: the kernel stack for its next
/// entry from ring 3, its TLS base, and the area the interrupt stub saves
/// and restores its SSE state through.
fn bindProcess(cpu: *smp.CpuLocal, proc: *process.Process) void {
    tss_mod.setRsp0(proc.kernel_stack_top);
    restoreFsBase(proc);
    cpu.fpu_ptr = @intFromPtr(&proc.fpu_state);
}

/// Called from timer IRQ handler on every tick.
pub fn timerTick(frame: *idt.InterruptFrame) void {
    const cpu = smp.current();

    // Wake sleeping processes whose wake_tick has expired (all CPUs check)
    const current_tick = idt.getTickCount();
    for (0..process.MAX_PROCESSES) |wi| {
        if (process.getProcess(wi)) |p| {
            if (p.itimer_next != 0 and current_tick >= p.itimer_next and p.state != .zombie) {
                p.itimer_next = if (p.itimer_interval != 0) current_tick + p.itimer_interval else 0;
                const signal = @import("signal.zig");
                signal.postSignal(p, signal.SIGALRM);
            }
            if (p.wake_tick > 0 and current_tick >= p.wake_tick) {
                p.wake_tick = 0;
                if (p.state == .blocked) {
                    p.state = .ready;
                    kick(p);
                }
            }
            // A waiting poll/select/epoll_wait re-runs its readiness check
            // every tick: its timeout is checked there, and an event whose
            // wake-up it missed costs one tick instead of a hang.
            if (p.event_wait and p.state == .blocked) {
                p.state = .ready;
                kick(p);
            }
        }
    }

    // RIP sampling: every 1000 ticks (~10s), print current process RIP
    {
        const tick = idt.getTickCount();
        if (cpu.cpu_id == 0 and tick % 100 == 0 and tick > 0) {
            if (cpu.current_process) |p| {
                {
                    serial.writeString("[rip] pid=");
                    // Simple decimal PID
                    if (p.pid >= 100) serial.writeByte(@as(u8, @truncate((p.pid / 100) % 10)) + '0');
                    if (p.pid >= 10) serial.writeByte(@as(u8, @truncate((p.pid / 10) % 10)) + '0');
                    serial.writeByte(@as(u8, @truncate(p.pid % 10)) + '0');
                    serial.writeString(" 0x");
                    // Hex RIP (16 chars)
                    var hb: [16]u8 = undefined;
                    var hv = frame.rip;
                    var hi: usize = 16;
                    while (hi > 0) { hi -= 1; hb[hi] = "0123456789abcdef"[@as(usize, @truncate(hv & 0xf))]; hv >>= 4; }
                    serial.writeString(&hb);
                    serial.writeString("\n");
                }
            }
        }
    }

    cpu.slice_remaining -|= 1;
    if (cpu.slice_remaining > 0) return;
    cpu.slice_remaining = TIMESLICE_TICKS;

    // SCHED_DEDICATED: never preempt
    if (cpu.dedicated_pid != 0) {
        if (cpu.current_process) |proc| {
            if (proc.pid == cpu.dedicated_pid) return;
        }
    }

    // CPU has no current process — pick one up. The IRQ frame lives on the
    // per-CPU idle stack (idleLoop) or on a parked process's kernel stack
    // (blockAndSchedule's hlt loop); resolveParkClaim hands a parking claim
    // over to pending-release so it is dropped once the coming iretq has
    // provably completed.
    if (cpu.current_idx == null) {
        pickUpWork(cpu, frame);
        return;
    }

    // Non-idle CPU interrupted in kernel mode: never preempt kernel code
    // (matches aarch64). This is also load-bearing for the vacate protocol:
    // because every switch-away then targets a USER context, the very next
    // kernel entry is from ring 3 — the proof drainPendingRelease uses that
    // abandoned kernel-stack frames are dead — so one pending_kstack_release
    // slot per CPU suffices (a second claim can never form before the first
    // is drained).
    if ((frame.cs & 3) == 0) return;

    // Normal preemption: timeslice expired
    const cur_idx = cpu.current_idx.?;
    const old_proc = process.getProcess(cur_idx) orelse return;

    // Current process is dead: never resume it, never idle on its kernel
    // stack, and never publish it reapable while this CPU still executes on
    // that stack. schedule() vacates onto the per-CPU idle stack first.
    if (old_proc.state == .zombie) {
        schedule(frame);
    }

    const flags = sched_lock.acquire();
    const next_idx = pickNextUnlocked() orelse {
        sched_lock.release(flags);
        return;
    };

    if (next_idx == cur_idx) {
        sched_lock.release(flags);
        return;
    }

    const new_proc = process.getProcess(next_idx) orelse {
        sched_lock.release(flags);
        return;
    };
    new_proc.state = .running;
    sched_lock.release(flags);

    checkStackCanary(old_proc);
    saveContext(frame, &old_proc.context);
    saveFsBase(old_proc);
    // The commonStub register pop and iretq still execute on old_proc's
    // kernel stack. Claim it until the next ring-3 entry (which proves the
    // iretq completed) so a concurrent kill+reap can't free the stack under
    // our return path, and so no other CPU resumes old_proc onto it
    // meanwhile.
    old_proc.kstack_parked_cpu = @intCast(cpu.cpu_id);
    cpu.pending_kstack_release = old_proc;
    if (old_proc.state == .running) {
        old_proc.state = .ready;
    }
    @atomicStore(i32, &old_proc.cpu_id, -1, .release);

    resolveParkClaim(cpu, new_proc);
    claimStack(new_proc, cpu.cpu_id);
    restoreContext(frame, &new_proc.context);
    new_proc.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = next_idx;
    cpu.current_process = new_proc;
    cpu.idle = false;
    bindProcess(cpu, new_proc);

    if (new_proc.page_table != old_proc.page_table) {
        vmm.switchAddressSpace(new_proc.page_table);
    }
}

/// This CPU runs no process and took `frame` while halted: enter a ready
/// process, if there is one, by rewriting the frame.
fn pickUpWork(cpu: *smp.CpuLocal, frame: *idt.InterruptFrame) void {
    const flags = sched_lock.acquire();
    const next_idx = pickNextUnlocked() orelse {
        sched_lock.release(flags);
        return;
    };
    const new_proc = process.getProcess(next_idx) orelse {
        sched_lock.release(flags);
        return;
    };
    new_proc.state = .running;
    sched_lock.release(flags);

    resolveParkClaim(cpu, new_proc);
    claimStack(new_proc, cpu.cpu_id);
    restoreContext(frame, &new_proc.context);
    new_proc.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = next_idx;
    cpu.current_process = new_proc;
    cpu.slice_remaining = TIMESLICE_TICKS;
    cpu.idle = false;
    bindProcess(cpu, new_proc);
    vmm.switchAddressSpace(new_proc.page_table);
}

/// Reschedule IPI: another CPU made a process ready that this one can run.
/// A CPU that has found work since the IPI was sent ignores it.
pub fn rescheduleIpi(frame: *idt.InterruptFrame) void {
    const cpu = smp.current();
    if (cpu.current_idx == null) pickUpWork(cpu, frame);
}

/// `p` just became ready. If a halted CPU can run it, wake that CPU now
/// instead of leaving the process to its next timer tick.
pub fn kick(p: *process.Process) void {
    if (smp.online_cpus <= 1) return;
    const me = smp.cpuId();
    const claim = p.kstack_parked_cpu;
    if (claim >= 0) {
        // Only the CPU with frames on its kernel stack may resume it.
        const c: u32 = @intCast(claim);
        if (c != me) lapic.sendIpi(@truncate(smp.cpu_locals[c].apic_id), lapic.RESCHED_VECTOR);
        return;
    }
    for (0..smp.MAX_CPUS) |i| {
        const c = &smp.cpu_locals[i];
        if (i == me or !c.online or !c.idle) continue;
        lapic.sendIpi(@truncate(c.apic_id), lapic.RESCHED_VECTOR);
        return;
    }
}

// ============================================================================
// Schedule — called when the CURRENT PROCESS IS DEAD (sysExit, kill paths).
// The caller has already marked it zombie; its context is never saved.
//
// INVARIANT (reap safety): a zombie may only be reaped — kernel stack freed,
// address space destroyed, slot recycled — once no CPU is executing on its
// kernel stack or in its address space. wait4 enforces this by requiring
// cpu_id == -1 AND kstack_parked_cpu == -1 (acquire loads). This function
// therefore VACATES the dying process's kernel stack onto the per-CPU idle
// stack and leaves its CR3 BEFORE publishing cpu_id = -1. It never returns
// to the caller (the caller's frames live on the dying stack); the next
// process is entered via a direct iretq from its saved context.
// ============================================================================

pub fn schedule(frame: *idt.InterruptFrame) noreturn {
    _ = frame; // Lives on the dying stack — never touched again.
    // All callers arrive with IF=0 (interrupt gate / syscall SFMASK). Keep it
    // that way explicitly: an IRQ taken mid-vacate would see current_idx ==
    // null and switch this CPU away before cpu_id = -1 was ever published —
    // leaving the zombie unreapable forever.
    asm volatile ("cli");
    const cpu = smp.current();
    const old = cpu.current_process;
    cpu.current_process = null;
    cpu.current_idx = null;
    cpu.idle = true;
    switchStackAndCall(
        smp.idleStackTop(cpu.cpu_id),
        if (old) |p| @intFromPtr(p) else 0,
        &exitVacated,
    );
}

/// Switch RSP to `sp_top` and tail-jump to `func(arg)`. The single asm block
/// guarantees no stack access between the RSP switch and the jump; all inputs
/// are in registers before the switch. A zero "return address" is pushed so
/// the callee sees the standard SysV entry alignment (rsp % 16 == 8).
fn switchStackAndCall(
    sp_top: u64,
    arg: u64,
    func: *const fn (u64) callconv(.c) noreturn,
) noreturn {
    asm volatile (
        \\movq %[stk], %%rsp
        \\pushq $0
        \\jmpq *%[f]
        :
        : [stk] "r" (sp_top),
          [f] "r" (func),
          [arg] "{rdi}" (arg),
        : .{ .memory = true }
    );
    unreachable;
}

/// Running on the idle stack after abandoning a dead process's kernel stack.
/// Only NOW is it safe to publish the process as off-CPU (reapable) and wake
/// its reaper — this CPU holds no frames on the dead stack anymore.
fn exitVacated(old_ptr: u64) callconv(.c) noreturn {
    // Leave the dying process's ADDRESS SPACE before publishing it reapable:
    // wait4's destroyAddressSpace frees the page tables, and this CPU's CR3
    // must never reference them while idling (aarch64 hit exactly this:
    // level-0 instruction aborts on kernel text when a CPU idled in a reaped
    // zombie's address space).
    vmm.switchAddressSpace(vmm.getKernelPML4());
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
/// wake the reaper, which was replaying wait4 while the claim was held.
fn parkedZombieVacated(old_ptr: u64) callconv(.c) noreturn {
    // See exitVacated: leave the zombie's address space before releasing the
    // claim that is holding off the reaper's destroyAddressSpace.
    vmm.switchAddressSpace(vmm.getKernelPML4());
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
    if (process.findByPid(@truncate(parent_pid))) |parent| {
        if (parent.state == .blocked_on_wait) {
            wakeProcess(parent.pid);
        }
    }
}

/// Idle on the per-CPU idle stack (never freed — always safe for IRQ
/// frames). Picks up work directly, or via timerTick's idle path from the
/// IRQ that wakes the hlt.
fn idleLoop() noreturn {
    const cpu = smp.current();
    cpu.idle = true;
    if (!smp.idleStackCanaryOk(cpu.cpu_id)) {
        serial.writeString("[sched] IDLE STACK OVERFLOW\n");
        const main = @import("../main.zig");
        main.halt();
    }
    // On the idle stack this CPU holds no frames on any process stack, so
    // any abandoned parking claim can be released immediately.
    drainPendingRelease();
    while (true) {
        asm volatile ("cli");
        // First pass: still held from the path that vacated to this stack.
        // Later passes: the waking IRQ took and released it.
        if (!klock.heldByMe()) klock.acquire();
        const flags = sched_lock.acquire();
        if (pickNextUnlocked()) |ni| {
            if (process.getProcess(ni)) |p| {
                p.state = .running;
                sched_lock.release(flags);
                enterProcess(cpu, p);
            }
        }
        sched_lock.release(flags);
        klock.release();
        // sti;hlt is atomic (sti interrupt shadow): the waking IRQ either
        // returns here, or timerTick's idle path enters a process directly
        // from the IRQ frame on this (never-freed) idle stack.
        asm volatile ("sti\nhlt" ::: .{ .memory = true });
    }
}

/// Enter a ready process directly from the idle stack. There is no
/// InterruptFrame to pop, so this builds a full register frame at the top of
/// the process's (claimed) kernel stack and iretqs from it.
fn enterProcess(cpu: *smp.CpuLocal, p: *process.Process) noreturn {
    claimStack(p, cpu.cpu_id);
    const idx = findIdx(p) orelse {
        serial.writeString("[sched] enterProcess: process not in table\n");
        const main = @import("../main.zig");
        main.halt();
    };
    p.state = .running;
    p.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = idx;
    cpu.current_process = p;
    cpu.slice_remaining = TIMESLICE_TICKS;
    cpu.idle = false;
    bindProcess(cpu, p);
    vmm.switchAddressSpace(p.page_table);
    jumpToContext(&p.context, p.kernel_stack_top, &p.fpu_state);
}

/// iretq into a saved context. Builds a pop frame at the top of the target
/// kernel stack (this CPU owns it — claimStack in enterProcess) in the same
/// order commonStub restores, loads the process's SSE state, switches RSP
/// there, pops every GPR, and iretqs. Runs with IF=0 throughout; the iretq
/// reloads RFLAGS (IF) from the saved context.
fn jumpToContext(ctx: *const process.Context, kstack_top: u64, fpu: *const [512]u8) noreturn {
    const base = kstack_top - 20 * 8;
    const f: [*]u64 = @ptrFromInt(base);
    f[0] = ctx.r15;
    f[1] = ctx.r14;
    f[2] = ctx.r13;
    f[3] = ctx.r12;
    f[4] = ctx.r11;
    f[5] = ctx.r10;
    f[6] = ctx.r9;
    f[7] = ctx.r8;
    f[8] = ctx.rbp;
    f[9] = ctx.rdi;
    f[10] = ctx.rsi;
    f[11] = ctx.rdx;
    f[12] = ctx.rcx;
    f[13] = ctx.rbx;
    f[14] = ctx.rax;
    f[15] = ctx.rip;
    f[16] = ctx.cs;
    f[17] = ctx.rflags;
    f[18] = ctx.rsp;
    f[19] = ctx.ss;
    // Nothing below touches shared state: the frame, the stack and the FPU
    // area all belong to the process this CPU has claimed.
    klock.release();
    asm volatile (
        \\fxrstor (%[fpu])
        \\movq %[frame], %%rsp
        \\popq %%r15
        \\popq %%r14
        \\popq %%r13
        \\popq %%r12
        \\popq %%r11
        \\popq %%r10
        \\popq %%r9
        \\popq %%r8
        \\popq %%rbp
        \\popq %%rdi
        \\popq %%rsi
        \\popq %%rdx
        \\popq %%rcx
        \\popq %%rbx
        \\popq %%rax
        \\iretq
        :
        : [frame] "r" (base),
          [fpu] "r" (fpu),
        : .{ .memory = true }
    );
    unreachable;
}

/// Called at kernel entry when the interrupted context was ring 3. Being in
/// ring 3 proves the previous iretq completed, so any kernel stack this CPU
/// abandoned (parking claim or preemption claim) holds no live frames —
/// release the claim so the process can be resumed by other CPUs or, if it
/// died, reaped.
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
/// stack (claimStack clears the claim); otherwise our frames on its stack
/// die at the coming iretq — schedule the claim release for the next ring-3
/// entry.
fn resolveParkClaim(cpu: *smp.CpuLocal, target: *process.Process) void {
    if (cpu.parked_on) |pp| {
        cpu.parked_on = null;
        if (pp != target) {
            cpu.pending_kstack_release = pp;
        }
    }
}

/// Release a kernel-stack claim held by THIS CPU. Called whenever a CPU is
/// about to run a process: if the claim is ours, we have necessarily
/// finished executing on that stack's abandoned frames (a CPU is
/// sequential), so it is safe to run the process on it again. A foreign
/// claim is never cleared here — pickNextUnlocked's skip keeps
/// foreign-claimed processes off other CPUs.
fn claimStack(proc: *process.Process, cpu_id: u32) void {
    if (proc.kstack_parked_cpu == @as(i32, @intCast(cpu_id))) {
        proc.kstack_parked_cpu = -1;
    }
}

fn findIdx(proc: *process.Process) ?usize {
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p == proc) return i;
        }
    }
    return null;
}

/// Block the current process and switch to the next ready process.
///
/// While this CPU parks in the hlt loop below, its frames live on the
/// BLOCKED process's kernel stack. The parking claim (kstack_parked_cpu)
/// keeps every other CPU off that stack — pickNextUnlocked skips
/// foreign-claimed processes, and wait4 replays instead of reaping a
/// still-claimed zombie — until this CPU either resumes the process on its
/// own stack, provably irets off it (drainPendingRelease), or vacates to
/// the idle stack because the parked process died.
pub fn blockAndSchedule(frame: *idt.InterruptFrame) void {
    const cpu = smp.current();
    const cur_idx = cpu.current_idx orelse return;
    const old_proc = process.getProcess(cur_idx) orelse return;

    // A call that will run again when woken (its frame is back on the
    // instruction) does not sleep on a signal it has not masked: it returns,
    // and the dispatcher answers EINTR or lets it run again after delivery.
    if (old_proc.syscall_rip != 0 and frame.rip +% 2 == old_proc.syscall_rip) {
        if (old_proc.sig_pending & ~old_proc.sig_mask != 0 and old_proc.state != .zombie) {
            old_proc.state = .running;
            old_proc.park_refused = true;
            return;
        }
        old_proc.syscall_restart_pc = frame.rip;
    }

    // Claim old_proc's kernel stack: this CPU keeps executing on it (the
    // park loop below, and the frame pop on every exit path) until iretq.
    old_proc.kstack_parked_cpu = @intCast(cpu.cpu_id);
    cpu.parked_on = old_proc;

    saveContext(frame, &old_proc.context);
    saveFsBase(old_proc);
    // State already set by caller (blocked_on_pipe, blocked_on_wait, etc.)
    // Publish off-CPU only after the stack claim above: wait4's reap guard
    // reads cpu_id, then the claim (acquire loads), and must never observe
    // (cpu_id == -1, claim == -1) while this CPU is still on the stack.
    @atomicStore(i32, &old_proc.cpu_id, -1, .release);

    {
        const flags = sched_lock.acquire();
        if (pickNextUnlocked()) |next_idx| {
            const new_proc = process.getProcess(next_idx) orelse {
                sched_lock.release(flags);
                // Unreachable in practice (picked under this lock). Undo the
                // claim bookkeeping before returning to old_proc's frames.
                cpu.parked_on = null;
                claimStack(old_proc, cpu.cpu_id);
                old_proc.cpu_id = @intCast(cpu.cpu_id);
                return;
            };
            new_proc.state = .running;
            sched_lock.release(flags);
            switchFromPark(frame, cpu, old_proc, new_proc, next_idx);
            return;
        }
        sched_lock.release(flags);
    }

    // No ready process — park on old_proc's kernel stack until an IRQ wakes
    // something. IRQs are off on entry (interrupt gate / SFMASK); all checks
    // below run with IRQs off.
    cpu.current_idx = null;
    cpu.current_process = null;
    cpu.idle = true;

    while (true) {
        // Parked process died under us (killed while blocked): it will never
        // run again, so vacate its kernel stack onto the idle stack and
        // release the parking claim there — the reaper is replaying wait4
        // while the claim is held.
        if (old_proc.state == .zombie) {
            cpu.parked_on = null;
            switchStackAndCall(
                smp.idleStackTop(cpu.cpu_id),
                @intFromPtr(old_proc),
                &parkedZombieVacated,
            );
        }

        // Our process was woken — resume it on its own stack.
        if ((old_proc.state == .ready or old_proc.state == .running) and
            old_proc.cpu_id < 0)
        {
            cpu.parked_on = null;
            claimStack(old_proc, cpu.cpu_id);
            restoreContext(frame, &old_proc.context);
            old_proc.state = .running;
            old_proc.cpu_id = @intCast(cpu.cpu_id);
            cpu.current_idx = cur_idx;
            cpu.current_process = old_proc;
            cpu.slice_remaining = TIMESLICE_TICKS;
            cpu.idle = false;
            bindProcess(cpu, old_proc);
            return;
        }

        {
            const flags = sched_lock.acquire();
            if (pickNextUnlocked()) |next_idx| {
                if (process.getProcess(next_idx)) |new_proc| {
                    new_proc.state = .running;
                    sched_lock.release(flags);
                    switchFromPark(frame, cpu, old_proc, new_proc, next_idx);
                    return;
                }
            }
            sched_lock.release(flags);
        }

        // sti;hlt is atomic (sti interrupt shadow). timerTick's idle path
        // may enter another process directly from the IRQ frame, abandoning
        // this loop — resolveParkClaim hands our claim to pending release.
        // The kernel lock is dropped for the halt (the waking IRQ takes its
        // own) and retaken before the loop looks at shared state again.
        klock.release();
        asm volatile ("sti\nhlt\ncli" ::: .{ .memory = true });
        klock.acquire();
    }
}

/// Switch away from the park-claimed `old_proc` to `new_proc` (which may be
/// old_proc itself, woken while we held the sched_lock). The caller has
/// already set new_proc to .running under sched_lock. Returns to the caller,
/// whose unwind path pops `frame` and iretqs into new_proc's context.
fn switchFromPark(
    frame: *idt.InterruptFrame,
    cpu: *smp.CpuLocal,
    old_proc: *process.Process,
    new_proc: *process.Process,
    next_idx: usize,
) void {
    resolveParkClaim(cpu, new_proc);
    claimStack(new_proc, cpu.cpu_id);
    restoreContext(frame, &new_proc.context);
    new_proc.cpu_id = @intCast(cpu.cpu_id);
    cpu.current_idx = next_idx;
    cpu.current_process = new_proc;
    cpu.slice_remaining = TIMESLICE_TICKS;
    cpu.idle = false;
    bindProcess(cpu, new_proc);
    if (new_proc.page_table != old_proc.page_table) {
        vmm.switchAddressSpace(new_proc.page_table);
    }
}

/// Wake a blocked process by PID.
pub fn wakeProcess(pid: u64) void {
    if (process.findByPid(@truncate(pid))) |p| {
        if (p.state == .blocked_on_pipe or p.state == .blocked_on_wait or p.state == .blocked or p.state == .blocked_on_futex or p.state == .blocked_on_net) {
            p.state = .ready;
            kick(p);
        }
    }
}

/// Make a newly created process runnable (called from fork/exec).
pub fn makeRunnable(proc: *process.Process) void {
    proc.state = .ready;
    kick(proc);
}

// --- Round-robin process selection (caller must hold sched_lock) ---

fn pickNextUnlocked() ?usize {
    const cpu = smp.current();
    const my_id: i32 = @intCast(cpu.cpu_id);
    const start = cpu.current_idx orelse 0;
    var i: usize = 1;
    while (i <= process.MAX_PROCESSES) : (i += 1) {
        const idx = (start + i) % process.MAX_PROCESSES;
        if (process.getProcess(idx)) |p| {
            if (p.state != .ready) continue;
            // Skip processes whose kernel stack is claimed by ANOTHER CPU:
            // that CPU is parked on it or has un-iretq'd frames there —
            // resuming the process here would put two CPUs on one stack.
            const claim = p.kstack_parked_cpu;
            if (claim >= 0 and claim != my_id) continue;
            // Nor one that is still executing on another CPU: a waker can
            // make a process ready between its marking itself blocked and
            // its CPU letting go of it.
            const on_cpu = @atomicLoad(i32, &p.cpu_id, .acquire);
            if (on_cpu >= 0 and on_cpu != my_id) continue;
            return idx;
        }
    }
    return null;
}

// --- FS_BASE save/restore for TLS ---

fn saveFsBase(proc: *process.Process) void {
    // Read current FS_BASE MSR and save to process struct.
    // Required because: (1) wrfsbase can set FS without a syscall if CR4.FSGSBASE,
    // (2) fork'd children inherit FS_BASE from the CPU MSR but proc.fs_base is 0.
    const IA32_FS_BASE: u32 = 0xC0000100;
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdmsr"
        : [_] "={eax}" (low),
          [_] "={edx}" (high),
        : [_] "{ecx}" (IA32_FS_BASE),
    );
    proc.fs_base = @as(u64, high) << 32 | low;
}

fn restoreFsBase(proc: *process.Process) void {
    const IA32_FS_BASE: u32 = 0xC0000100;
    syscall_entry.wrmsrPub(IA32_FS_BASE, proc.fs_base);
}

// --- Context save/restore ---

fn saveContext(frame: *const idt.InterruptFrame, ctx: *process.Context) void {
    ctx.r15 = frame.r15;
    ctx.r14 = frame.r14;
    ctx.r13 = frame.r13;
    ctx.r12 = frame.r12;
    ctx.r11 = frame.r11;
    ctx.r10 = frame.r10;
    ctx.r9 = frame.r9;
    ctx.r8 = frame.r8;
    ctx.rbp = frame.rbp;
    ctx.rdi = frame.rdi;
    ctx.rsi = frame.rsi;
    ctx.rdx = frame.rdx;
    ctx.rcx = frame.rcx;
    ctx.rbx = frame.rbx;
    ctx.rax = frame.rax;
    ctx.rip = frame.rip;
    ctx.cs = frame.cs;
    ctx.rflags = frame.rflags;
    ctx.rsp = frame.rsp;
    ctx.ss = frame.ss;
}

fn restoreContext(frame: *idt.InterruptFrame, ctx: *const process.Context) void {
    frame.r15 = ctx.r15;
    frame.r14 = ctx.r14;
    frame.r13 = ctx.r13;
    frame.r12 = ctx.r12;
    frame.r11 = ctx.r11;
    frame.r10 = ctx.r10;
    frame.r9 = ctx.r9;
    frame.r8 = ctx.r8;
    frame.rbp = ctx.rbp;
    frame.rdi = ctx.rdi;
    frame.rsi = ctx.rsi;
    frame.rdx = ctx.rdx;
    frame.rcx = ctx.rcx;
    frame.rbx = ctx.rbx;
    frame.rax = ctx.rax;
    frame.rip = ctx.rip;
    frame.cs = ctx.cs;
    frame.rflags = ctx.rflags;
    frame.rsp = ctx.rsp;
    frame.ss = ctx.ss;
}

// --- Kernel stack canary check ---

fn checkStackCanary(proc: *process.Process) void {
    if (proc.kernel_stack_phys == 0) return;
    const canary_virt = hhdm.physToVirt(proc.kernel_stack_phys);
    const canary_ptr: *const u64 = @ptrFromInt(canary_virt);
    if (canary_ptr.* != pmm.STACK_CANARY) {
        // Log but don't panic — may be false positive from PMM page reuse
        const sched_log = klog.scoped(.sched);
        sched_log.warn("canary_corrupt", .{ .pid = proc.pid, .kstack = proc.kernel_stack_phys, .found = canary_ptr.* });
        // Re-write canary to prevent repeated warnings
        const canary_mut: *u64 = @ptrFromInt(canary_virt);
        canary_mut.* = pmm.STACK_CANARY;
    }
}
