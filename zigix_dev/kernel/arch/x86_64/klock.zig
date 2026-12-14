/// The kernel lock.
///
/// Outside the scheduler, the page allocator and a few drivers, kernel code
/// on x86_64 carries no locks: it was written for one CPU in the kernel at a
/// time. This lock keeps that true while every CPU runs user code. A CPU
/// holds it from kernel entry to kernel exit, and gives it up only where it
/// stops running kernel code: on the way back to ring 3, and around a halt
/// that waits for an interrupt.
///
/// A CPU spinning for the lock has interrupts off, so it serves TLB flush
/// requests from the spin loop: the holder may be waiting for exactly that
/// acknowledgement.

const smp = @import("smp.zig");
const vmm = @import("../../mm/vmm.zig");

const NOBODY: u32 = 0xFFFF_FFFF;

/// cpu_id of the holder, or NOBODY.
var owner: u32 = NOBODY;

pub fn heldByMe() bool {
    return @atomicLoad(u32, &owner, .monotonic) == smp.cpuId();
}

/// Take the lock. Not recursive: the caller must not already hold it.
pub fn acquire() void {
    const me = smp.cpuId();
    while (@cmpxchgWeak(u32, &owner, NOBODY, me, .acquire, .monotonic) != null) {
        vmm.serviceTlbFlush();
        asm volatile ("pause");
    }
}

pub fn release() void {
    @atomicStore(u32, &owner, NOBODY, .release);
}

/// Take the lock unless this CPU already holds it (an interrupt taken in
/// kernel mode). True if it was taken here: the caller then owes a release.
pub fn enter() bool {
    if (heldByMe()) return false;
    acquire();
    return true;
}
