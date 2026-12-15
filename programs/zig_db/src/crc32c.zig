//! CRC32C (Castagnoli, reflected polynomial 0x82F63B78), the page checksum.
//!
//! Hardware where the target has it: the ARMv8 CRC extension (`crc32cx`) and SSE4.2
//! (`crc32q`), chosen at compile time from the target's CPU features. On x86_64 a
//! baseline build also checks CPUID once at run time. Everywhere else: slicing-by-8
//! tables built at compile time.

const std = @import("std");
const builtin = @import("builtin");

const poly: u32 = 0x82F63B78;

const tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(20_000);
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ poly else c >> 1;
        t[0][i] = c;
    }
    for (0..256) |i| {
        for (1..8) |k| t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 0xff];
    }
    break :blk t;
};

const arm_hw = builtin.cpu.arch == .aarch64 and std.Target.aarch64.featureSetHas(builtin.cpu.features, .crc);
const x86_hw_static = builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .sse4_2);

/// Zig's own x86_64 backend (the default for a Debug build there) has no
/// encoding for `crc32q` and fails the whole compile on it, so only an LLVM
/// build takes the hardware path; the other gets the tables.
const x86_asm = builtin.cpu.arch == .x86_64 and builtin.zig_backend != .stage2_x86_64;

/// x86_64 without SSE4.2 in the target: 0 unknown, 1 table, 2 hardware.
var x86_probe: std.atomic.Value(u8) = .init(0);

fn x86HasSse42() bool {
    if (x86_hw_static) return true;
    if (builtin.cpu.arch != .x86_64) return false;
    switch (x86_probe.load(.monotonic)) {
        1 => return false,
        2 => return true,
        else => {},
    }
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={ecx}" (ecx),
        : [_] "{eax}" (@as(u32, 1)),
          [_] "{ecx}" (@as(u32, 0)),
        : .{ .eax = true, .ebx = true, .edx = true });
    const has = (ecx >> 20) & 1 == 1;
    x86_probe.store(if (has) 2 else 1, .monotonic);
    return has;
}

fn updateTable(crc_in: u32, data: []const u8) u32 {
    var crc = crc_in;
    var p = data;
    while (p.len >= 8) {
        const lo = std.mem.readInt(u32, p[0..4], .little) ^ crc;
        const hi = std.mem.readInt(u32, p[4..8], .little);
        crc = tables[7][lo & 0xff] ^ tables[6][(lo >> 8) & 0xff] ^
            tables[5][(lo >> 16) & 0xff] ^ tables[4][lo >> 24] ^
            tables[3][hi & 0xff] ^ tables[2][(hi >> 8) & 0xff] ^
            tables[1][(hi >> 16) & 0xff] ^ tables[0][hi >> 24];
        p = p[8..];
    }
    for (p) |b| crc = (crc >> 8) ^ tables[0][(crc ^ b) & 0xff];
    return crc;
}

fn updateArm(crc_in: u32, data: []const u8) u32 {
    var crc = crc_in;
    var p = data;
    while (p.len >= 8) {
        crc = asm (
            \\crc32cx %[out:w], %[c:w], %[v:x]
            : [out] "=r" (-> u32),
            : [c] "r" (crc),
              [v] "r" (std.mem.readInt(u64, p[0..8], .little)),
        );
        p = p[8..];
    }
    for (p) |b| {
        crc = asm (
            \\crc32cb %[out:w], %[c:w], %[v:w]
            : [out] "=r" (-> u32),
            : [c] "r" (crc),
              [v] "r" (@as(u32, b)),
        );
    }
    return crc;
}

fn updateX86(crc_in: u32, data: []const u8) u32 {
    var crc: u64 = crc_in;
    var p = data;
    while (p.len >= 8) {
        crc = asm ("crc32q %[v], %[c]"
            : [c] "=r" (-> u64),
            : [_] "0" (crc),
              [v] "r" (std.mem.readInt(u64, p[0..8], .little)),
        );
        p = p[8..];
    }
    var c32: u32 = @truncate(crc);
    for (p) |b| {
        c32 = asm ("crc32b %[v], %[c]"
            : [c] "=r" (-> u32),
            : [_] "0" (c32),
              [v] "r" (b),
        );
    }
    return c32;
}

/// Raw update on the inverted register (callers start from 0xFFFFFFFF and invert at the end).
fn updateAny(crc: u32, data: []const u8) u32 {
    if (arm_hw) return updateArm(crc, data);
    if (x86_asm and x86HasSse42()) return updateX86(crc, data);
    return updateTable(crc, data);
}

pub const Crc32c = struct {
    state: u32 = 0xFFFFFFFF,

    pub fn init() Crc32c {
        return .{};
    }

    pub fn update(self: *Crc32c, data: []const u8) void {
        self.state = updateAny(self.state, data);
    }

    pub fn final(self: Crc32c) u32 {
        return ~self.state;
    }
};

pub fn checksum(data: []const u8) u32 {
    return ~updateAny(0xFFFFFFFF, data);
}

/// Name of the path `checksum` takes on this machine (reported by the benchmark).
pub fn implName() []const u8 {
    if (arm_hw) return "armv8-crc";
    if (x86_asm and x86HasSse42()) return "sse4.2";
    return "table";
}

// ---------------------------------------------------------------------------
// External anchors: RFC 3720 (iSCSI) appendix B.4 "CRC Examples". The RFC prints the
// CRC as the four bytes sent on the wire, least significant first, so "aa 36 91 8a"
// is 0x8A9136AA. Plus the CRC catalogue check value for "123456789" (CRC-32C/ISCSI).
// ---------------------------------------------------------------------------

fn wire(b: [4]u8) u32 {
    return std.mem.readInt(u32, &b, .little);
}

const rfc3720_read10_pdu = [48]u8{
    0x01, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00,
    0x00, 0x00, 0x00, 0x14, 0x00, 0x00, 0x00, 0x18, 0x28, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};

fn anchorCases() [6]struct { data: []const u8, crc: u32 } {
    const S = struct {
        const zeros: [32]u8 = @splat(0);
        const ones: [32]u8 = @splat(0xff);
        const inc: [32]u8 = blk: {
            var a: [32]u8 = undefined;
            for (&a, 0..) |*x, i| x.* = @intCast(i);
            break :blk a;
        };
        const dec: [32]u8 = blk: {
            var a: [32]u8 = undefined;
            for (&a, 0..) |*x, i| x.* = @intCast(31 - i);
            break :blk a;
        };
    };
    return .{
        .{ .data = &S.zeros, .crc = wire(.{ 0xaa, 0x36, 0x91, 0x8a }) },
        .{ .data = &S.ones, .crc = wire(.{ 0x43, 0xab, 0xa8, 0x62 }) },
        .{ .data = &S.inc, .crc = wire(.{ 0x4e, 0x79, 0xdd, 0x46 }) },
        .{ .data = &S.dec, .crc = wire(.{ 0x5c, 0xdb, 0x3f, 0x11 }) },
        .{ .data = &rfc3720_read10_pdu, .crc = wire(.{ 0x56, 0x3a, 0x96, 0xd9 }) },
        .{ .data = "123456789", .crc = 0xE3069283 },
    };
}

test "crc32c: RFC 3720 B.4 vectors on the selected path" {
    for (anchorCases()) |c| try std.testing.expectEqual(c.crc, checksum(c.data));
}

test "crc32c: RFC 3720 B.4 vectors on the table path" {
    for (anchorCases()) |c| try std.testing.expectEqual(c.crc, ~updateTable(0xFFFFFFFF, c.data));
}

test "crc32c: hardware and table paths agree on every length and alignment" {
    var buf: [4096 + 16]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    prng.random().bytes(&buf);
    var len: usize = 0;
    while (len < 300) : (len += 1) {
        for (0..8) |off| {
            const d = buf[off..][0..len];
            try std.testing.expectEqual(~updateTable(0xFFFFFFFF, d), checksum(d));
        }
    }
    try std.testing.expectEqual(~updateTable(0xFFFFFFFF, buf[0..4096]), checksum(buf[0..4096]));
}

test "crc32c: incremental equals one shot" {
    const msg = "The quick brown fox jumps over the lazy dog, then the page checksum runs.";
    var c = Crc32c.init();
    c.update(msg[0..5]);
    c.update(msg[5..33]);
    c.update(msg[33..]);
    try std.testing.expectEqual(checksum(msg), c.final());
}
