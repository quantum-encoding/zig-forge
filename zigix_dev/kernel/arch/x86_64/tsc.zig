/// Tick clock derived from the TSC.
///
/// Time must not depend on any one CPU taking timer interrupts: a CPU that
/// waits on the clock with interrupts off, or while the other CPUs are held
/// up, still has to see it advance. The LAPIC timer tick on each CPU only
/// drives that CPU's scheduling.

/// TSC increments per 10 ms tick; 0 until calibrated.
var per_tick: u64 = 0;
/// TSC value at tick 0.
var epoch: u64 = 0;
/// Highest tick handed out so far.
var latest: u64 = 0;

pub inline fn rdtsc() u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdtsc"
        : [_] "={eax}" (low),
          [_] "={edx}" (high),
    );
    return (@as(u64, high) << 32) | low;
}

/// Start the clock. `tsc_per_10ms` is the TSC delta measured across a 10 ms
/// reference interval. A delta too small to be a real measurement leaves the
/// clock uncalibrated and callers on their fallback.
pub fn calibrate(tsc_per_10ms: u64) void {
    if (tsc_per_10ms < 10_000) return;
    epoch = rdtsc();
    @atomicStore(u64, &per_tick, tsc_per_10ms, .release);
}

/// TSC frequency in MHz, 0 if uncalibrated.
pub fn mhz() u64 {
    return @atomicLoad(u64, &per_tick, .acquire) / 10_000;
}

/// 100 Hz ticks since calibration, or null if uncalibrated.
pub fn ticks() ?u64 {
    const pt = @atomicLoad(u64, &per_tick, .acquire);
    if (pt == 0) return null;
    const now = (rdtsc() -% epoch) / pt;
    // CPUs can disagree by a few TSC counts; the clock never steps back.
    const prev = @atomicRmw(u64, &latest, .Max, now, .monotonic);
    return @max(prev, now);
}
