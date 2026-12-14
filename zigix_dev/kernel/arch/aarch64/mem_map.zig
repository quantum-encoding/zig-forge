/// Boot-time physical memory region list — single source of truth for the
/// RAM layout on aarch64.
///
/// Populated once during boot from (in order of preference):
///   - the UEFI memory map saved by the bootloader (GCE / real hardware),
///   - FDT /memory nodes (QEMU -kernel, U-Boot),
///   - a synthesized default region (QEMU virt with no DTB).
///
/// Consumed by:
///   - mmu.mapRegions() — builds the kernel identity map from the regions
///     (RAM as Normal memory, firmware MMIO ranges as Device memory),
///   - pmm.init() — frees ONLY usable pages, so reserved/MMIO holes inside
///     the RAM span are never handed out as allocatable memory.
///
/// The list is bounded and adjacent regions of the same kind are merged on
/// insert (UEFI maps are sorted and heavily fragmented — a few hundred raw
/// descriptors typically collapse into a handful of regions).

pub const Kind = enum(u8) {
    /// RAM the PMM may hand out (UEFI Conventional/Loader/BootServices memory,
    /// FDT /memory ranges).
    usable,
    /// RAM-like ranges that must stay identity-mapped but never allocated
    /// (ACPI tables, UEFI runtime services, firmware-reserved holes).
    reserved,
    /// MMIO ranges described by firmware — mapped as Device memory.
    device,
};

pub const Source = enum(u8) { none, fdt, uefi, fallback };

pub const Region = struct {
    base: u64,
    size: u64,
    kind: Kind,

    pub fn end(self: Region) u64 {
        return self.base + self.size;
    }
};

pub const MAX_REGIONS: usize = 128;

pub var regions: [MAX_REGIONS]Region = undefined;
pub var count: usize = 0;
pub var source: Source = .none;

/// Regions that did not fit in the bounded list (logged by consumers).
/// Dropped usable regions only shrink available RAM — never a safety issue,
/// because the PMM starts with everything reserved.
pub var dropped: u32 = 0;

const PAGE_SIZE: u64 = 4096;

/// True if [start, end) touches RAM (usable or firmware-reserved): the
/// memory the kernel itself lives in and reaches through its identity map.
pub fn overlapsRam(start: u64, end: u64) bool {
    for (regions[0..count]) |r| {
        if (r.kind == .device) continue;
        if (start < r.end() and end > r.base) return true;
    }
    return false;
}

/// Clear the list and record where the next population comes from.
pub fn reset(src: Source) void {
    count = 0;
    dropped = 0;
    source = src;
}

/// Append a region, page-aligning it inward and merging with the previous
/// entry when contiguous and of the same kind.
pub fn add(base: u64, size: u64, kind: Kind) void {
    // Align inward: base up, end down — never claim partial pages.
    const lo = (base + PAGE_SIZE - 1) & ~(PAGE_SIZE - 1);
    const hi = (base + size) & ~(PAGE_SIZE - 1);
    if (hi <= lo) return;

    if (count > 0) {
        const last = &regions[count - 1];
        if (last.kind == kind and last.end() == lo) {
            last.size += hi - lo;
            return;
        }
    }

    if (count >= MAX_REGIONS) {
        dropped += 1;
        return;
    }

    regions[count] = .{ .base = lo, .size = hi - lo, .kind = kind };
    count += 1;
}

/// Sum of all usable bytes in the list.
pub fn usableTotal() u64 {
    var total: u64 = 0;
    for (regions[0..count]) |r| {
        if (r.kind == .usable) total += r.size;
    }
    return total;
}

/// Highest end address across usable regions (0 when none).
pub fn highestUsableEnd() u64 {
    var top: u64 = 0;
    for (regions[0..count]) |r| {
        if (r.kind == .usable and r.end() > top) top = r.end();
    }
    return top;
}
