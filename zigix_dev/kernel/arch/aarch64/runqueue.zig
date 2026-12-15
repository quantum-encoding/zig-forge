/// Per-CPU runqueues — O(1) enqueue/dequeue with per-CPU locking.
///
/// Each CPU has its own runqueue (singly-linked list of ready processes).
/// Local operations (pick next, preempt) only acquire the local lock.
/// Cross-CPU operations (wake, load balance) acquire the target CPU's lock.
///
/// Eliminates the global scheduler lock bottleneck: CPUs no longer contend
/// on every timer tick. The global sched_lock is kept only for diagnostics
/// and process table iteration (not on the hot path).

const process = @import("process.zig");
const signal = @import("signal.zig");
const spinlock = @import("spinlock.zig");
const smp = @import("smp.zig");
const uart = @import("uart.zig");
const timer = @import("timer.zig");

/// Per-CPU runqueue data. Separate from PerCpu to avoid touching the
/// extern struct layout (exception vector uses hardcoded offsets).
pub const RunQueue = struct {
    head: ?*process.Process = null, // First ready process (dequeue here)
    tail: ?*process.Process = null, // Last ready process (enqueue here)
    len: u32 = 0,
    lock: spinlock.IrqSpinlock = .{},
};

/// One runqueue per CPU.
var rqs: [smp.MAX_CPUS]RunQueue = @splat(.{});

/// Enqueue a process on a specific CPU's runqueue.
/// Acquires the target CPU's rq_lock.
pub fn enqueue(cpu_id: u32, proc: *process.Process) void {
    if (cpu_id >= smp.MAX_CPUS) return;
    const rq = &rqs[cpu_id];
    rq.lock.acquire();
    defer rq.lock.release();
    enqueueUnlocked(rq, proc);
}

/// Enqueue without acquiring lock (caller must hold rq.lock).
fn enqueueUnlocked(rq: *RunQueue, proc: *process.Process) void {
    // A process is on at most one run queue: the queue links through the
    // process itself, so a second insert would corrupt both lists.
    if (@cmpxchgStrong(bool, &proc.on_rq, false, true, .seq_cst, .seq_cst) != null) return;
    proc.rq_next = null;
    if (rq.tail) |t| {
        t.rq_next = proc;
    } else {
        rq.head = proc;
    }
    rq.tail = proc;
    rq.len += 1;
}

/// Dequeue the first ready process from a CPU's runqueue.
/// Acquires the target CPU's rq_lock. Returns null if empty.
pub fn dequeue(cpu_id: u32) ?*process.Process {
    if (cpu_id >= smp.MAX_CPUS) return null;
    const rq = &rqs[cpu_id];
    rq.lock.acquire();
    defer rq.lock.release();
    return takeRunnable(rq, smp.current().cpu_id, false);
}

/// Unlink and return the first entry of `rq` the CPU `me` may run (caller
/// must hold rq.lock).
///
/// An entry is a hint, checked here against the process itself. A process
/// that is no longer ready (it carried on running after a wake, blocked
/// again, or died) makes its entry stale: unlinked and forgotten. One that
/// is ready but still executing on another CPU, or whose kernel stack
/// another CPU is parked on, is left in place: running it now would put two
/// CPUs on one process. Only the CPU it is on (or parked on) takes it from
/// its own queue; a steal takes only what is on no CPU at all.
fn takeRunnable(rq: *RunQueue, me: u32, stealing: bool) ?*process.Process {
    const mine: i32 = @intCast(me);
    var prev: ?*process.Process = null;
    var cur = rq.head;
    while (cur) |c| {
        const next = c.rq_next;
        const stale = @atomicLoad(process.ProcessState, &c.state, .acquire) != .ready;
        const on_cpu = @atomicLoad(i32, &c.cpu_id, .acquire);
        const claim = @atomicLoad(i32, &c.kstack_parked_cpu, .acquire);
        const free = if (stealing)
            on_cpu == -1 and claim == -1
        else
            (on_cpu == -1 or on_cpu == mine) and (claim == -1 or claim == mine);
        if (stale or free) {
            if (prev) |p| {
                p.rq_next = next;
            } else {
                rq.head = next;
            }
            if (rq.tail == c) rq.tail = prev;
            c.rq_next = null;
            rq.len -= 1;
            @atomicStore(bool, &c.on_rq, false, .seq_cst);
            if (!stale) return c;
            // A waker may have made it ready between the look above and the
            // flag being cleared, and skipped its own insert because the
            // flag was still set: look again, so that wake is not lost.
            if (@atomicLoad(process.ProcessState, &c.state, .seq_cst) == .ready) enqueueUnlocked(rq, c);
        } else {
            prev = c;
        }
        cur = next;
    }
    return null;
}

/// Dequeue the first ready process from the local CPU's runqueue.
/// Acquires local rq_lock.
pub fn dequeueLocal() ?*process.Process {
    return dequeue(smp.current().cpu_id);
}

/// Enqueue a process on the local CPU's runqueue.
pub fn enqueueLocal(proc: *process.Process) void {
    enqueue(smp.current().cpu_id, proc);
}

/// Remove a specific process from its CPU's runqueue.
/// Used when a running process blocks or exits (it's not on any rq,
/// but might be if state was set to .ready before we could dequeue).
pub fn removeFromQueue(cpu_id: u32, proc: *process.Process) void {
    if (cpu_id >= smp.MAX_CPUS) return;
    const rq = &rqs[cpu_id];
    rq.lock.acquire();
    defer rq.lock.release();

    // Walk the list to find and remove
    var prev: ?*process.Process = null;
    var cur = rq.head;
    while (cur) |c| {
        if (c == proc) {
            // Found it — unlink
            if (prev) |p| {
                p.rq_next = c.rq_next;
            } else {
                rq.head = c.rq_next;
            }
            if (rq.tail == c) {
                rq.tail = prev;
            }
            c.rq_next = null;
            @atomicStore(bool, &c.on_rq, false, .release);
            rq.len -= 1;
            return;
        }
        prev = c;
        cur = c.rq_next;
    }
    // Not found — process wasn't on this queue (already dequeued or never enqueued)
}

/// Take a process off whichever run queue still links it. Called before its
/// slot is freed: a queue entry must not outlive the process it points at.
pub fn purge(proc: *process.Process) void {
    if (!@atomicLoad(bool, &proc.on_rq, .acquire)) return;
    var cpu: u32 = 0;
    while (cpu < smp.MAX_CPUS) : (cpu += 1) removeFromQueue(cpu, proc);
}

/// Get the runqueue length for a CPU (lock-free read, approximate).
pub fn getLen(cpu_id: u32) u32 {
    if (cpu_id >= smp.MAX_CPUS) return 0;
    return @atomicLoad(u32, &rqs[cpu_id].len, .acquire);
}

/// Find the least-loaded CPU. Used for fork/exec placement.
pub fn leastLoadedCpu() u32 {
    var best_cpu: u32 = 0;
    var best_len: u32 = getLen(0);
    var i: u32 = 1;
    while (i < smp.online_cpus) : (i += 1) {
        const len = getLen(i);
        if (len < best_len) {
            best_len = len;
            best_cpu = i;
        }
    }
    return best_cpu;
}

/// Try to steal a process from the busiest other CPU's runqueue.
/// Called by an idle CPU. Returns the stolen process or null.
///
/// Queue length does NOT include the victim's currently running process, so
/// any queued entry means the victim is oversubscribed relative to an idle
/// thief. Requiring len >= 2 here starves a lone ready process whenever its
/// home CPU is busy (or wedged) — steal at len >= 1.
pub fn trySteal(my_cpu: u32) ?*process.Process {
    var busiest: u32 = my_cpu;
    var busiest_len: u32 = 0;

    // Find the busiest other CPU
    var i: u32 = 0;
    while (i < smp.online_cpus) : (i += 1) {
        if (i == my_cpu) continue;
        const len = getLen(i);
        if (len > busiest_len) {
            busiest_len = len;
            busiest = i;
        }
    }

    if (busiest == my_cpu or busiest_len < 1) return null;

    // Steal from busiest — acquire their lock
    const rq = &rqs[busiest];
    const stolen = blk: {
        rq.lock.acquire();
        defer rq.lock.release();

        // Double-check under lock
        if (rq.len < 1) break :blk null;

        const p = takeRunnable(rq, my_cpu, true) orelse break :blk null;
        p.home_cpu = my_cpu;
        break :blk p;
    };
    // Log outside the rq lock (uart takes its own lock)
    if (stolen) |p| {
        uart.print("[rq] CPU{} stole P{} from CPU{}\n", .{ my_cpu, p.pid, busiest });
    }
    return stolen;
}

/// Check wake_ticks for processes on a specific CPU's runqueue.
/// Also checks blocked processes in the process table that are assigned to this CPU.
/// Called from timerTick — only scans this CPU's processes, not all 256.
pub fn checkWakeTicks(cpu_id: u32) void {
    const now = timer.getTicks();
    // Scan the process table for blocked processes assigned to this CPU
    // with expired wake ticks. This is still O(MAX_PROCESSES) but only
    // one CPU does this work at a time (its own processes).
    for (0..process.MAX_PROCESSES) |i| {
        if (process.getProcess(i)) |p| {
            if (p.home_cpu == cpu_id and p.itimer_next != 0 and now >= p.itimer_next and p.state != .zombie) {
                p.itimer_next = if (p.itimer_interval != 0) now + p.itimer_interval else 0;
                signal.postSignal(p, signal.SIGALRM);
            }
            if (p.home_cpu == cpu_id and p.wake_tick != 0) {
                if (p.state == .blocked or p.state == .blocked_on_net) {
                    if (now >= p.wake_tick) {
                        p.wake_tick = 0;
                        if (process.leaveBlocked(p, .ready)) enqueue(cpu_id, p);
                    }
                }
            }
        }
    }
}

/// Print runqueue stats for all CPUs.
pub fn printStats() void {
    uart.writeString("[rq] Per-CPU runqueue lengths:");
    var i: u32 = 0;
    while (i < smp.online_cpus) : (i += 1) {
        uart.print(" CPU{}={}", .{ i, getLen(i) });
    }
    uart.writeString("\n");
}
