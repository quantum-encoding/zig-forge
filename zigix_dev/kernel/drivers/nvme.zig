/// NVMe block device driver — batched I/O, single I/O queue pair.
///
/// Provides readSectors() / writeSectors() matching the virtio_blk API so ext2
/// can use either driver transparently through the block_io abstraction.
///
/// Init sequence: disable controller → allocate admin queues → enable →
/// Identify Controller → Identify Namespace → create I/O queue pair.
///
/// I/O is batched (design ported from the aarch64 driver): submit up to
/// BATCH_DEPTH commands to the 256-deep SQ, ring the doorbell once, then reap
/// all completions. Each in-flight command gets its own DMA page from a
/// pre-allocated pool, exploiting NVMe's native command parallelism.
/// Admin commands remain synchronous on a 16-deep admin queue.

const serial = @import("../arch/x86_64/serial.zig");
const idt = @import("../arch/x86_64/idt.zig");
const pmm = @import("../mm/pmm.zig");
const spinlock = @import("../arch/x86_64/spinlock.zig");
const hhdm = @import("../mm/hhdm.zig");
const vmm = @import("../mm/vmm.zig");
const pci = @import("pci.zig");
const klog = @import("../klog/klog.zig");
const log = klog.scoped(.nvme);

// ---- NVMe controller register offsets (BAR0) ----

const REG_CAP: usize = 0x00; // Controller Capabilities (64-bit)
const REG_VS: usize = 0x08; // Version
const REG_INTMS: usize = 0x0C; // Interrupt Mask Set
const REG_CC: usize = 0x14; // Controller Configuration
const REG_CSTS: usize = 0x1C; // Controller Status
const REG_AQA: usize = 0x24; // Admin Queue Attributes
const REG_ASQ: usize = 0x28; // Admin SQ Base (64-bit)
const REG_ACQ: usize = 0x30; // Admin CQ Base (64-bit)

// ---- CC (Controller Configuration) bits ----

const CC_EN: u32 = 1 << 0;
const CC_CSS_NVM: u32 = 0 << 4;
const CC_MPS_4K: u32 = 0 << 7;
const CC_AMS_RR: u32 = 0 << 11;
const CC_IOSQES: u32 = 6 << 16; // I/O SQ Entry Size = 2^6 = 64B
const CC_IOCQES: u32 = 4 << 20; // I/O CQ Entry Size = 2^4 = 16B

// ---- CSTS (Controller Status) bits ----

const CSTS_RDY: u32 = 1 << 0;
const CSTS_CFS: u32 = 1 << 1;

// ---- NVMe admin opcodes ----

const ADMIN_CREATE_IO_SQ: u8 = 0x01;
const ADMIN_CREATE_IO_CQ: u8 = 0x05;
const ADMIN_IDENTIFY: u8 = 0x06;

// ---- NVM I/O opcodes ----

const NVM_READ: u8 = 0x02;
const NVM_WRITE: u8 = 0x01;

// ---- NVMe command structures ----

/// 64-byte Submission Queue Entry
const SqEntry = extern struct {
    cdw0: u32,
    nsid: u32,
    cdw2: u32,
    cdw3: u32,
    mptr: u64,
    prp1: u64,
    prp2: u64,
    cdw10: u32,
    cdw11: u32,
    cdw12: u32,
    cdw13: u32,
    cdw14: u32,
    cdw15: u32,
};

/// 16-byte Completion Queue Entry
const CqEntry = extern struct {
    dw0: u32,
    dw1: u32,
    sq_head: u16,
    sq_id: u16,
    cid: u16,
    status: u16,
};

// ---- Queue parameters ----

const ADMIN_QUEUE_DEPTH: u16 = 16;
const IO_QUEUE_DEPTH: u16 = 256;

/// Max commands submitted per doorbell ring (must be < IO_QUEUE_DEPTH).
/// One DMA page per in-flight command.
const BATCH_DEPTH: usize = 32;

// ---- Static state ----

var bar0_virt: usize = 0; // MMIO-mapped (strong-UC) virtual address of BAR0
var initialized: bool = false;
var doorbell_stride: u32 = 4;
var io_lock: spinlock.IrqSpinlock = .{};
var timeout_ms: u32 = 5000;

// Admin queue (QID 0) — physical addresses for device, virtual for CPU
var admin_sq_phys: u64 = 0;
var admin_sq_virt: usize = 0;
var admin_cq_phys: u64 = 0;
var admin_cq_virt: usize = 0;
var admin_sq_tail: u16 = 0;
var admin_cq_head: u16 = 0;
var admin_cq_phase: u1 = 1;
var admin_cid: u16 = 1;

// I/O queue (QID 1)
var io_sq_phys: u64 = 0;
var io_sq_virt: usize = 0;
var io_cq_phys: u64 = 0;
var io_cq_virt: usize = 0;
var io_sq_tail: u16 = 0;
var io_cq_head: u16 = 0;
var io_cq_phase: u1 = 1;
var io_cid: u16 = 1;

// DMA staging buffer (1 page) — used by admin-phase commands.
var dma_buf_phys: u64 = 0;
var dma_buf_virt: usize = 0;

// DMA page pool for batched I/O — one page per in-flight command.
var dma_pool_phys: [BATCH_DEPTH]u64 = @as([BATCH_DEPTH]u64, @splat(0));
var dma_pool_virt: [BATCH_DEPTH]usize = @as([BATCH_DEPTH]usize, @splat(0));

// Diagnostic counters
var total_commands: u64 = 0;
var total_timeouts: u32 = 0;

// Identify data page
var identify_phys: u64 = 0;
var identify_virt: usize = 0;

// Namespace info
var namespace_id: u32 = 1;
var total_sectors: u64 = 0;
var sector_size: u32 = 512;

// ---- Register access (MMIO via HHDM) ----

fn readReg32(offset: usize) u32 {
    const ptr: *volatile u32 = @ptrFromInt(bar0_virt + offset);
    asm volatile ("mfence" ::: .{ .memory = true });
    const val = ptr.*;
    asm volatile ("mfence" ::: .{ .memory = true });
    return val;
}

fn writeReg32(offset: usize, val: u32) void {
    const ptr: *volatile u32 = @ptrFromInt(bar0_virt + offset);
    asm volatile ("mfence" ::: .{ .memory = true });
    ptr.* = val;
    asm volatile ("mfence" ::: .{ .memory = true });
}

fn readReg64(offset: usize) u64 {
    const lo = readReg32(offset);
    const hi = readReg32(offset + 4);
    return (@as(u64, hi) << 32) | lo;
}

fn writeReg64(offset: usize, val: u64) void {
    writeReg32(offset, @truncate(val));
    writeReg32(offset + 4, @truncate(val >> 32));
}

// ---- Doorbell access ----

fn sqDoorbell(qid: u16) usize {
    return 0x1000 + @as(usize, 2 * qid) * doorbell_stride;
}

fn cqDoorbell(qid: u16) usize {
    return 0x1000 + @as(usize, 2 * qid + 1) * doorbell_stride;
}

// ---- Completion queue polling ----

fn pollCompletion(
    cq_virt_addr: usize,
    cq_head: *u16,
    cq_phase: *u1,
    queue_depth: u16,
    expected_cid: u16,
) ?CqEntry {
    const cq: [*]volatile CqEntry = @ptrFromInt(cq_virt_addr);
    var spins: u32 = 0;
    const max_spins: u32 = 50_000_000;

    while (spins < max_spins) : (spins += 1) {
        asm volatile ("mfence" ::: .{ .memory = true });
        const entry = cq[cq_head.*];
        const phase_bit: u1 = @truncate(entry.status & 1);

        if (phase_bit == cq_phase.*) {
            cq_head.* += 1;
            if (cq_head.* >= queue_depth) {
                cq_head.* = 0;
                cq_phase.* ^= 1;
            }

            if (entry.cid != expected_cid) {
                log.warn("cid_mismatch", .{ .got = @as(u64, entry.cid), .expected = @as(u64, expected_cid) });
            }

            return entry;
        }

        asm volatile ("pause" ::: .{ .memory = true });
    }

    log.err("poll_timeout", .{ .cq_head = @as(u64, cq_head.*), .phase = @as(u64, cq_phase.*) });
    return null;
}

fn statusOk(status: u16) bool {
    const sc = (status >> 1) & 0xFF;
    const sct = (status >> 9) & 0x7;
    return sc == 0 and sct == 0;
}

// ---- Admin command submission ----

fn submitAdmin(cmd: *const SqEntry) bool {
    const sq: [*]volatile SqEntry = @ptrFromInt(admin_sq_virt);
    sq[admin_sq_tail] = cmd.*;

    admin_sq_tail += 1;
    if (admin_sq_tail >= ADMIN_QUEUE_DEPTH) admin_sq_tail = 0;

    writeReg32(sqDoorbell(0), admin_sq_tail);

    const completion = pollCompletion(
        admin_cq_virt,
        &admin_cq_head,
        &admin_cq_phase,
        ADMIN_QUEUE_DEPTH,
        @truncate(cmd.cdw0 >> 16),
    ) orelse return false;

    writeReg32(cqDoorbell(0), admin_cq_head);

    if (!statusOk(completion.status)) {
        log.err("admin_cmd_failed", .{ .status = @as(u64, completion.status) });
        return false;
    }

    return true;
}

// ---- Batched I/O completion reaping ----

/// Reap `count` completions from the I/O CQ. Returns number reaped.
/// Caller must hold io_lock. Rings the CQ doorbell once after all reaps.
fn reapCompletions(count: usize) usize {
    const cq: [*]volatile CqEntry = @ptrFromInt(io_cq_virt);
    var reaped: usize = 0;
    var spins: u32 = 0;
    const max_spins: u32 = 100_000_000;

    while (reaped < count and spins < max_spins) : (spins += 1) {
        asm volatile ("mfence" ::: .{ .memory = true });
        const entry = cq[io_cq_head];
        const phase_bit: u1 = @truncate(entry.status & 1);

        if (phase_bit == io_cq_phase) {
            io_cq_head += 1;
            if (io_cq_head >= IO_QUEUE_DEPTH) {
                io_cq_head = 0;
                io_cq_phase ^= 1;
            }
            reaped += 1;

            if (!statusOk(entry.status)) {
                log.err("io_cmd_failed", .{ .cid = @as(u64, entry.cid), .status = @as(u64, entry.status) });
            }
        } else {
            asm volatile ("pause" ::: .{ .memory = true });
        }
    }

    if (reaped > 0) {
        writeReg32(cqDoorbell(1), io_cq_head);
    }

    if (reaped < count) {
        total_timeouts += 1;
        log.err("poll_timeout", .{ .expected = @as(u64, count), .reaped = @as(u64, reaped), .cq_head = @as(u64, io_cq_head), .phase = @as(u64, io_cq_phase), .timeouts = @as(u64, total_timeouts) });
    }

    return reaped;
}

// ---- Helper: allocate a page, return phys + virt ----

fn allocDmaPage() ?struct { phys: u64, virt: usize } {
    const phys = pmm.allocPage() orelse return null;
    const virt = hhdm.physToVirt(phys);
    // Zero the page
    const ptr: [*]u8 = @ptrFromInt(virt);
    for (0..4096) |i| ptr[i] = 0;
    return .{ .phys = phys, .virt = virt };
}

fn makeSqEntry() SqEntry {
    return SqEntry{
        .cdw0 = 0, .nsid = 0, .cdw2 = 0, .cdw3 = 0,
        .mptr = 0, .prp1 = 0, .prp2 = 0,
        .cdw10 = 0, .cdw11 = 0, .cdw12 = 0,
        .cdw13 = 0, .cdw14 = 0, .cdw15 = 0,
    };
}

// ---- Wait for CSTS condition ----

fn spinDelay(ms: u32) void {
    // PIT ticks at 100 Hz = 10ms per tick
    const ticks_to_wait = (ms + 9) / 10; // Round up
    const start = idt.getTickCount();
    while (idt.getTickCount() - start < ticks_to_wait) {
        asm volatile ("pause");
    }
}

fn waitReady(expected: bool) bool {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 10) {
        const csts = readReg32(REG_CSTS);
        if (csts & CSTS_CFS != 0) {
            log.fatal("ctrl_fatal_status", .{ .csts = @as(u64, csts) });
            return false;
        }
        const rdy = (csts & CSTS_RDY) != 0;
        if (rdy == expected) return true;
        spinDelay(10);
    }
    log.err("wait_rdy_timeout", .{ .expected = @as(u64, @intFromBool(expected)) });
    return false;
}

// ---- Public init ----

pub fn init(dev: *const pci.PciDevice) bool {
    if (dev.bar0 == 0) {
        log.err("bar0_unassigned", .{});
        return false;
    }

    // Map BAR0 strong-uncacheable — device MMIO must not go through the
    // write-back HHDM (which is not guaranteed to cover it at all).
    // 16 KiB covers the 4 KiB register file plus the doorbells for the
    // admin + single I/O queue pair this driver creates, at any stride.
    bar0_virt = vmm.mapMmio(dev.bar0, 0x4000) catch {
        log.err("bar0_map_failed", .{});
        return false;
    };
    log.info("bar0_mapped", .{ .phys = dev.bar0, .virt = @as(u64, bar0_virt) });

    // Read CAP register
    const cap = readReg64(REG_CAP);
    const mqes: u16 = @truncate(cap & 0xFFFF);
    const dstrd: u32 = @truncate((cap >> 32) & 0xF);
    const to: u32 = @truncate((cap >> 24) & 0xFF);

    doorbell_stride = @as(u32, 4) << @truncate(dstrd);
    timeout_ms = if (to == 0) 5000 else to * 500;

    log.info("cap", .{ .mqes = @as(u64, mqes), .dstrd = @as(u64, dstrd), .timeout = @as(u64, timeout_ms) });

    // Read version
    const vs = readReg32(REG_VS);
    log.info("version", .{ .major = @as(u64, (vs >> 16) & 0xFF), .minor = @as(u64, (vs >> 8) & 0xFF) });

    // Step 1: Disable controller
    var cc = readReg32(REG_CC);
    if (cc & CC_EN != 0) {
        cc &= ~CC_EN;
        writeReg32(REG_CC, cc);
        if (!waitReady(false)) return false;
    }
    log.info("ctrl_disabled", .{});

    // Step 2: Allocate admin queues
    const admin_sq = allocDmaPage() orelse {
        log.err("alloc_admin_sq", .{});
        return false;
    };
    admin_sq_phys = admin_sq.phys;
    admin_sq_virt = admin_sq.virt;

    const admin_cq = allocDmaPage() orelse {
        log.err("alloc_admin_cq", .{});
        return false;
    };
    admin_cq_phys = admin_cq.phys;
    admin_cq_virt = admin_cq.virt;

    admin_sq_tail = 0;
    admin_cq_head = 0;
    admin_cq_phase = 1;
    admin_cid = 1;

    log.debug("admin_queues", .{ .sq = admin_sq_phys, .cq = admin_cq_phys });

    // Step 3: Configure admin queue attributes
    const aqa: u32 = (@as(u32, ADMIN_QUEUE_DEPTH - 1) << 16) | (ADMIN_QUEUE_DEPTH - 1);
    writeReg32(REG_AQA, aqa);
    writeReg64(REG_ASQ, admin_sq_phys);
    writeReg64(REG_ACQ, admin_cq_phys);

    // Step 4: Enable controller
    cc = CC_EN | CC_CSS_NVM | CC_MPS_4K | CC_AMS_RR | CC_IOSQES | CC_IOCQES;
    writeReg32(REG_CC, cc);
    if (!waitReady(true)) return false;
    log.info("ctrl_enabled", .{});

    // Step 5: Mask all interrupts (polling mode)
    writeReg32(REG_INTMS, 0xFFFFFFFF);

    // Step 6: Allocate identify page
    const id_page = allocDmaPage() orelse {
        log.err("alloc_identify", .{});
        return false;
    };
    identify_phys = id_page.phys;
    identify_virt = id_page.virt;

    // Step 7: Identify Controller (CNS=1)
    if (!identifyController()) return false;

    // Step 8: Identify Namespace 1 (CNS=0)
    if (!identifyNamespace()) return false;

    // Step 9: Create I/O Completion Queue (QID=1)
    if (!createIoCq()) return false;

    // Step 10: Create I/O Submission Queue (QID=1)
    if (!createIoSq()) return false;

    // Step 11: Allocate DMA staging buffer
    const dma_page = allocDmaPage() orelse {
        log.err("alloc_dma_buf", .{});
        return false;
    };
    dma_buf_phys = dma_page.phys;
    dma_buf_virt = dma_page.virt;

    // Step 12: Allocate DMA page pool for batched I/O
    for (0..BATCH_DEPTH) |i| {
        const pool_page = allocDmaPage() orelse {
            log.err("alloc_dma_pool", .{ .idx = @as(u64, i) });
            return false;
        };
        dma_pool_phys[i] = pool_page.phys;
        dma_pool_virt[i] = pool_page.virt;
    }

    initialized = true;
    log.info("init_complete", .{ .sectors = total_sectors, .secsize = @as(u64, sector_size), .qdepth = @as(u64, IO_QUEUE_DEPTH), .batch = @as(u64, BATCH_DEPTH) });
    return true;
}

// ---- Identify Controller ----

fn identifyController() bool {
    // Zero identify page
    const z: [*]u8 = @ptrFromInt(identify_virt);
    for (0..4096) |i| z[i] = 0;

    var cmd = makeSqEntry();
    cmd.cdw0 = @as(u32, ADMIN_IDENTIFY) | (@as(u32, admin_cid) << 16);
    admin_cid +%= 1;
    cmd.prp1 = identify_phys;
    cmd.cdw10 = 1; // CNS = 1

    if (!submitAdmin(&cmd)) {
        log.err("identify_ctrl_fail", .{});
        return false;
    }

    // Log model/SN/FW to serial directly (variable-length strings)
    const data: [*]const u8 = @ptrFromInt(identify_virt);
    serial.writeString("[nvme] SN: ");
    printTrimmed(data[4..24]);
    serial.writeString("\n[nvme] Model: ");
    printTrimmed(data[24..64]);
    serial.writeString("\n[nvme] FW: ");
    printTrimmed(data[64..72]);
    serial.writeString("\n");

    log.info("identify_ctrl_ok", .{});
    return true;
}

fn printTrimmed(s: []const u8) void {
    var end: usize = s.len;
    while (end > 0 and (s[end - 1] == ' ' or s[end - 1] == 0)) {
        end -= 1;
    }
    if (end > 0) {
        serial.writeString(s[0..end]);
    }
}

// ---- Identify Namespace ----

fn identifyNamespace() bool {
    const z: [*]u8 = @ptrFromInt(identify_virt);
    for (0..4096) |i| z[i] = 0;

    var cmd = makeSqEntry();
    cmd.cdw0 = @as(u32, ADMIN_IDENTIFY) | (@as(u32, admin_cid) << 16);
    admin_cid +%= 1;
    cmd.nsid = namespace_id;
    cmd.prp1 = identify_phys;
    cmd.cdw10 = 0; // CNS = 0

    if (!submitAdmin(&cmd)) {
        log.err("identify_ns_fail", .{});
        return false;
    }

    const data: [*]const u8 = @ptrFromInt(identify_virt);

    // NSZE: bytes 0-7 (u64 LE)
    total_sectors = @as(u64, data[0]) |
        (@as(u64, data[1]) << 8) |
        (@as(u64, data[2]) << 16) |
        (@as(u64, data[3]) << 24) |
        (@as(u64, data[4]) << 32) |
        (@as(u64, data[5]) << 40) |
        (@as(u64, data[6]) << 48) |
        (@as(u64, data[7]) << 56);

    // FLBAS: byte 26
    const flbas = data[26];
    const lba_fmt_idx: usize = flbas & 0x0F;

    // LBA Format: offset 128, 4 bytes each. Byte 2 = LBADS
    const lbaf_offset = 128 + lba_fmt_idx * 4;
    const lbads = data[lbaf_offset + 2];
    if (lbads >= 9 and lbads <= 12) {
        sector_size = @as(u32, 1) << @truncate(lbads);
    }

    const total_mib = (total_sectors * sector_size) / (1024 * 1024);

    log.info("namespace", .{ .nsid = @as(u64, namespace_id), .sectors = total_sectors, .secsize = @as(u64, sector_size), .mib = total_mib });

    return total_sectors > 0;
}

// ---- Create I/O Completion Queue ----

fn createIoCq() bool {
    // CQ entry = 16 bytes. depth=256 → 4096 bytes = 1 page.
    const cq_pages = (@as(u64, IO_QUEUE_DEPTH) * @sizeOf(CqEntry) + 4095) / 4096;
    io_cq_phys = pmm.allocPages(cq_pages) orelse {
        log.err("alloc_io_cq", .{});
        return false;
    };
    io_cq_virt = hhdm.physToVirt(io_cq_phys);
    const zp: [*]u8 = @ptrFromInt(io_cq_virt);
    for (0..cq_pages * 4096) |i| zp[i] = 0;
    io_cq_head = 0;
    io_cq_phase = 1;

    var cmd = makeSqEntry();
    cmd.cdw0 = @as(u32, ADMIN_CREATE_IO_CQ) | (@as(u32, admin_cid) << 16);
    admin_cid +%= 1;
    cmd.prp1 = io_cq_phys;
    cmd.cdw10 = (@as(u32, IO_QUEUE_DEPTH - 1) << 16) | 1;
    cmd.cdw11 = 1; // PC=1

    if (!submitAdmin(&cmd)) {
        log.err("create_io_cq_fail", .{});
        return false;
    }

    log.info("io_cq_created", .{ .depth = @as(u64, IO_QUEUE_DEPTH) });
    return true;
}

// ---- Create I/O Submission Queue ----

fn createIoSq() bool {
    // SQ entry = 64 bytes. depth=256 → 16384 bytes = 4 contiguous pages.
    const sq_pages = (@as(u64, IO_QUEUE_DEPTH) * @sizeOf(SqEntry) + 4095) / 4096;
    io_sq_phys = pmm.allocPages(sq_pages) orelse {
        log.err("alloc_io_sq", .{});
        return false;
    };
    io_sq_virt = hhdm.physToVirt(io_sq_phys);
    const zp: [*]u8 = @ptrFromInt(io_sq_virt);
    for (0..sq_pages * 4096) |i| zp[i] = 0;
    io_sq_tail = 0;
    io_cid = 1;

    var cmd = makeSqEntry();
    cmd.cdw0 = @as(u32, ADMIN_CREATE_IO_SQ) | (@as(u32, admin_cid) << 16);
    admin_cid +%= 1;
    cmd.prp1 = io_sq_phys;
    cmd.cdw10 = (@as(u32, IO_QUEUE_DEPTH - 1) << 16) | 1;
    cmd.cdw11 = (1 << 16) | 1; // CQID=1, PC=1

    if (!submitAdmin(&cmd)) {
        log.err("create_io_sq_fail", .{});
        return false;
    }

    log.info("io_sq_created", .{ .depth = @as(u64, IO_QUEUE_DEPTH) });
    return true;
}

// ---- Public read/write API ----

/// Read sectors from NVMe using batched I/O. API matches
/// virtio_blk.readSectors(). Submits up to BATCH_DEPTH commands, rings the
/// SQ doorbell once, reaps all completions, then scatters DMA data out.
pub fn readSectors(sector: u64, count: u32, buf: [*]u8) bool {
    if (!initialized) return false;

    // Serialize all I/O queue access — prevents two concurrent callers from
    // consuming each other's CQ completions. IrqSpinlock also masks IRQs.
    const flags = io_lock.acquire();
    defer io_lock.release(flags);

    const sectors_per_page: u32 = 4096 / sector_size;
    const ext_sectors_per_cmd: u32 = @min(sectors_per_page * (sector_size / 512), 8);

    var remaining = count;
    var cur_sector = sector;
    var buf_off: usize = 0;

    while (remaining > 0) {
        var batch_count: usize = 0;
        var batch_chunks: [BATCH_DEPTH]u32 = undefined;

        // Fill the SQ with commands (no doorbell ring yet)
        const sq: [*]volatile SqEntry = @ptrFromInt(io_sq_virt);

        while (batch_count < BATCH_DEPTH and remaining > 0) {
            const chunk = @min(remaining, ext_sectors_per_cmd);
            const lba = (cur_sector * 512) / sector_size;
            const nlb: u32 = ((chunk * 512) + sector_size - 1) / sector_size;

            const cid = io_cid;
            io_cid +%= 1;
            if (io_cid == 0) io_cid = 1;

            var cmd = makeSqEntry();
            cmd.cdw0 = @as(u32, NVM_READ) | (@as(u32, cid) << 16);
            cmd.nsid = namespace_id;
            cmd.prp1 = dma_pool_phys[batch_count]; // Each command gets its own DMA page
            cmd.cdw10 = @truncate(lba);
            cmd.cdw11 = @truncate(lba >> 32);
            cmd.cdw12 = nlb - 1;

            sq[io_sq_tail] = cmd;
            io_sq_tail += 1;
            if (io_sq_tail >= IO_QUEUE_DEPTH) io_sq_tail = 0;

            batch_chunks[batch_count] = chunk;
            batch_count += 1;

            remaining -= chunk;
            cur_sector += chunk;
        }

        if (batch_count == 0) break;

        total_commands += batch_count;

        // Ring SQ doorbell ONCE for the entire batch
        writeReg32(sqDoorbell(1), io_sq_tail);

        // Reap all completions
        const reaped = reapCompletions(batch_count);
        if (reaped < batch_count) {
            log.err("read_batch_incomplete", .{ .reaped = @as(u64, reaped), .expected = @as(u64, batch_count) });
            return false;
        }

        // Scatter DMA data to caller buffer
        for (0..batch_count) |i| {
            const src: [*]const u8 = @ptrFromInt(dma_pool_virt[i]);
            const byte_count: usize = @as(usize, batch_chunks[i]) * 512;
            for (0..byte_count) |j| {
                buf[buf_off + j] = src[j];
            }
            buf_off += byte_count;
        }
    }

    return true;
}

/// Write sectors to NVMe using batched I/O. API matches
/// virtio_blk.writeSectors().
pub fn writeSectors(sector: u64, count: u32, buf: [*]const u8) bool {
    if (!initialized) return false;

    const flags = io_lock.acquire();
    defer io_lock.release(flags);

    const sectors_per_page: u32 = 4096 / sector_size;
    const ext_sectors_per_cmd: u32 = @min(sectors_per_page * (sector_size / 512), 8);

    var remaining = count;
    var cur_sector = sector;
    var buf_off: usize = 0;

    while (remaining > 0) {
        var batch_count: usize = 0;

        const sq: [*]volatile SqEntry = @ptrFromInt(io_sq_virt);

        // Gather data into DMA pages and fill the SQ
        while (batch_count < BATCH_DEPTH and remaining > 0) {
            const chunk = @min(remaining, ext_sectors_per_cmd);
            const byte_count: usize = @as(usize, chunk) * 512;

            // Copy caller data to this batch slot's DMA page
            const dst: [*]u8 = @ptrFromInt(dma_pool_virt[batch_count]);
            for (0..byte_count) |i| {
                dst[i] = buf[buf_off + i];
            }

            const lba = (cur_sector * 512) / sector_size;
            const nlb: u32 = ((chunk * 512) + sector_size - 1) / sector_size;

            const cid = io_cid;
            io_cid +%= 1;
            if (io_cid == 0) io_cid = 1;

            var cmd = makeSqEntry();
            cmd.cdw0 = @as(u32, NVM_WRITE) | (@as(u32, cid) << 16);
            cmd.nsid = namespace_id;
            cmd.prp1 = dma_pool_phys[batch_count];
            cmd.cdw10 = @truncate(lba);
            cmd.cdw11 = @truncate(lba >> 32);
            cmd.cdw12 = nlb - 1;

            sq[io_sq_tail] = cmd;
            io_sq_tail += 1;
            if (io_sq_tail >= IO_QUEUE_DEPTH) io_sq_tail = 0;

            batch_count += 1;

            remaining -= chunk;
            cur_sector += chunk;
            buf_off += byte_count;
        }

        if (batch_count == 0) break;

        total_commands += batch_count;

        // Ring SQ doorbell ONCE
        writeReg32(sqDoorbell(1), io_sq_tail);

        // Reap all completions
        const reaped = reapCompletions(batch_count);
        if (reaped < batch_count) {
            log.err("write_batch_incomplete", .{ .reaped = @as(u64, reaped), .expected = @as(u64, batch_count) });
            return false;
        }
    }

    return true;
}

pub fn getCapacity() u64 {
    return (total_sectors * sector_size) / 512;
}

pub fn isInitialized() bool {
    return initialized;
}
