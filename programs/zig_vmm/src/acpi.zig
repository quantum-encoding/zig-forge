//! The ACPI tables of the x86_64 machine (ACPI 6.5): which processors and interrupt
//! controllers there are, where the PCI bus is and how it interrupts, and how to switch off.

const std = @import("std");
const memory = @import("memory.zig");
const layout = @import("layout.zig");
const pc = @import("pc.zig");

const Writer = struct {
    buf: []u8,
    len: usize = 0,

    fn bytes(w: *Writer, b: []const u8) void {
        @memcpy(w.buf[w.len..][0..b.len], b);
        w.len += b.len;
    }
    fn int(w: *Writer, comptime T: type, v: T) void {
        std.mem.writeInt(T, w.buf[w.len..][0..@sizeOf(T)], v, .little);
        w.len += @sizeOf(T);
    }

    // AML (chapter 20)

    /// Start something with a PkgLength; `close` fills it in. Always the three byte form.
    fn open(w: *Writer, op: []const u8) usize {
        w.bytes(op);
        const at = w.len;
        w.bytes(&.{ 0, 0, 0 });
        return at;
    }
    fn close(w: *Writer, at: usize) void {
        const n = w.len - at;
        w.buf[at] = @intCast(0x80 | (n & 0x0f));
        w.buf[at + 1] = @intCast(n >> 4 & 0xff);
        w.buf[at + 2] = @intCast(n >> 12);
    }
    fn number(w: *Writer, v: u32) void {
        if (v <= 1) return w.int(u8, @intCast(v));
        if (v <= 0xff) {
            w.int(u8, 0x0a);
            return w.int(u8, @intCast(v));
        }
        w.int(u8, 0x0c);
        w.int(u32, v);
    }
    fn name(w: *Writer, n: *const [4]u8) void {
        w.int(u8, 0x08);
        w.bytes(n);
    }
    fn hid(w: *Writer, id: [2]u8) void {
        w.name("_HID");
        w.bytes(&.{ 0x0c, 0x41, 0xd0, id[0], id[1] }); // EISAID("PNPxxxx")
    }
    fn resources(w: *Writer, templates: []const u8) void {
        w.name("_CRS");
        const at = w.open(&.{0x11});
        w.number(@intCast(templates.len + 2));
        w.bytes(templates);
        w.bytes(&.{ 0x79, 0 });
        w.close(at);
    }
};

fn le(comptime T: type, v: T) [@sizeOf(T)]u8 {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    return b;
}

fn word(comptime T: type, tag: u8, kind: u8, flags: u8, first: T, last: T) [6 + 5 * @sizeOf(T)]u8 {
    return [_]u8{ tag, 3 + 5 * @sizeOf(T), 0, kind, 0x0c, flags } ++
        le(T, 0) ++ le(T, first) ++ le(T, last) ++ le(T, 0) ++ le(T, last - first +% 1);
}

/// The devices of the machine, as bytecode.
pub fn dsdtBody(buf: []u8) []u8 {
    var w: Writer = .{ .buf = buf };
    const sb = w.open(&.{0x10});
    w.bytes("\\_SB_");
    {
        const bus = w.open(&.{ 0x5b, 0x82 });
        w.bytes("PCI0");
        w.hid(.{ 0x0a, 0x03 });
        w.name("_BBN");
        w.number(0);
        w.name("_UID");
        w.number(0);
        w.resources(&(word(u16, 0x88, 2, 0, 0, 0) ++
            [_]u8{ 0x47, 1, 0xf8, 0x0c, 0xf8, 0x0c, 1, 8 } ++
            word(u16, 0x88, 1, 3, 0, 0x0cf7) ++
            word(u16, 0x88, 1, 3, 0x0d00, 0xffff) ++
            word(u32, 0x87, 0, 1, layout.pci_window, layout.pci_window_end - 1)));
        w.name("_PRT");
        const table = w.open(&.{0x12});
        w.int(u8, layout.max_slots - 1);
        for (1..layout.max_slots) |slot| {
            const row = w.open(&.{0x12});
            w.int(u8, 4);
            w.number(@as(u32, @intCast(slot)) << 16 | 0xffff);
            w.number(0); // INTA#
            w.number(0); // not through a link device
            w.number(layout.irqOf(@intCast(slot)));
            w.close(row);
        }
        w.close(table);
        w.close(bus);

        const com = w.open(&.{ 0x5b, 0x82 });
        w.bytes("COM1");
        w.hid(.{ 0x05, 0x01 });
        w.name("_UID");
        w.number(1);
        w.resources(&.{ 0x47, 1, 0xf8, 3, 0xf8, 3, 1, 8, 0x22, 0x10, 0 });
        w.close(com);

        const rtc = w.open(&.{ 0x5b, 0x82 });
        w.bytes("RTC_");
        w.hid(.{ 0x0b, 0x00 });
        w.resources(&.{ 0x47, 1, 0x70, 0, 0x70, 0, 1, 2 });
        w.close(rtc);
    }
    w.close(sb);
    w.name("_S5_");
    const s5 = w.open(&.{0x12});
    w.int(u8, 2);
    w.number(pc.s5);
    w.number(pc.s5);
    w.close(s5);
    return buf[0..w.len];
}

fn checksum(b: []const u8) u8 {
    var sum: u8 = 0;
    for (b) |x| sum +%= x;
    return 0 -% sum;
}

const Placer = struct {
    mem: *const memory.Memory,
    at: u64,

    /// Put a table in guest memory and return its address.
    fn table(p: *Placer, signature: *const [4]u8, revision: u8, body: []const u8) memory.Error!u64 {
        var h: [36]u8 = @splat(0);
        h[0..4].* = signature.*;
        std.mem.writeInt(u32, h[4..8], @intCast(h.len + body.len), .little);
        h[8] = revision;
        h[10..16].* = "ZIGVMM".*;
        h[16..24].* = "ZIGVMM  ".*;
        h[24] = 1;
        h[28..32].* = "ZIG ".*;
        h[32] = 1;
        h[9] = checksum(&h) +% checksum(body);
        const at = p.at;
        try p.mem.copyIn(at, &h);
        try p.mem.copyIn(at + h.len, body);
        p.at = std.mem.alignForward(u64, at + h.len + body.len, 64);
        return at;
    }
};

/// Write the tables from layout.acpi on; the root pointer is there.
pub fn install(mem: *const memory.Memory, cpus: u8) memory.Error!void {
    var p: Placer = .{ .mem = mem, .at = layout.acpi + 64 };
    var buf: [2048]u8 = undefined;

    const facs = p.at;
    var f: [64]u8 = @splat(0);
    f[0..4].* = "FACS".*;
    f[4] = 64;
    f[32] = 2;
    try mem.copyIn(facs, &f);
    p.at += 64;

    const dsdt = try p.table("DSDT", 2, dsdtBody(&buf));

    // Offsets as in table 5.9, less the 36 bytes of the header.
    var fadt: [276 - 36]u8 = @splat(0);
    const F = struct {
        fn set(b: []u8, comptime T: type, at: usize, v: T) void {
            std.mem.writeInt(T, b[at - 36 ..][0..@sizeOf(T)], v, .little);
        }
        /// A Generic Address Structure for a port.
        fn port(b: []u8, at: usize, bits: u8, address: u64) void {
            b[at - 36] = 1;
            b[at - 36 + 1] = bits;
            b[at - 36 + 3] = if (bits == 32) 3 else bits / 8;
            set(b, u64, at + 4, address);
        }
    };
    F.set(&fadt, u32, 36, @intCast(facs));
    F.set(&fadt, u32, 40, @intCast(dsdt));
    F.set(&fadt, u16, 46, layout.sci_irq);
    F.set(&fadt, u32, 56, pc.pm_base);
    F.set(&fadt, u32, 64, pc.pm_control);
    F.set(&fadt, u32, 76, pc.pm_timer);
    fadt[88 - 36] = 4;
    fadt[89 - 36] = 2;
    fadt[91 - 36] = 4;
    F.set(&fadt, u16, 96, 0xffff); // no C2
    F.set(&fadt, u16, 98, 0xffff); // no C3
    fadt[108 - 36] = 0x32;
    // Legacy devices; no VGA. The keyboard controller is not announced: only its reset works.
    F.set(&fadt, u16, 109, 1 << 0 | 1 << 2);
    // WBINVD, C1, no fixed power or sleep button, 32-bit timer, reset register.
    F.set(&fadt, u32, 112, 1 << 0 | 1 << 2 | 1 << 4 | 1 << 5 | 1 << 8 | 1 << 10);
    F.port(&fadt, 116, 8, pc.reset_port);
    fadt[128 - 36] = pc.reset_value;
    fadt[131 - 36] = 5;
    F.set(&fadt, u64, 140, dsdt);
    F.port(&fadt, 148, 32, pc.pm_base);
    F.port(&fadt, 172, 16, pc.pm_control);
    F.port(&fadt, 208, 32, pc.pm_timer);
    const facp = try p.table("FACP", 6, &fadt);

    var w: Writer = .{ .buf = &buf };
    w.int(u32, layout.lapic);
    w.int(u32, 1); // there are 8259s too
    for (0..cpus) |i| {
        w.bytes(&.{ 0, 8, @intCast(i), @intCast(i) });
        w.int(u32, 1);
    }
    w.bytes(&.{ 1, 12, 0, 0 });
    w.int(u32, layout.ioapic);
    w.int(u32, 0);
    const apic = try p.table("APIC", 5, buf[0..w.len]);

    const xsdt = try p.table("XSDT", 1, &(le(u64, facp) ++ le(u64, apic)));

    var r: [36]u8 = @splat(0);
    r[0..8].* = "RSD PTR ".*;
    r[9..15].* = "ZIGVMM".*;
    r[15] = 2;
    r[20] = 36;
    std.mem.writeInt(u64, r[24..32], xsdt, .little);
    r[8] = checksum(r[0..20]);
    r[32] = checksum(&r);
    try mem.copyIn(layout.acpi, &r);
}

test "every table adds up to zero" {
    const testing = std.testing;
    const ram = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(ram);
    var mem: memory.Memory = .{};
    try mem.add(.{ .base = 0, .bytes = ram });
    try install(&mem, layout.max_cpus);
    try testing.expectEqual(@as(u8, 0), checksum(ram[layout.acpi..][0..20]));
    try testing.expectEqual(@as(u8, 0), checksum(ram[layout.acpi..][0..36]));
    const xsdt = try mem.read(u64, layout.acpi + 24);
    for ([_]u64{ xsdt, try mem.read(u64, xsdt + 36), try mem.read(u64, xsdt + 44) }) |t| {
        const n = try mem.read(u32, t + 4);
        try testing.expectEqual(@as(u8, 0), checksum(try mem.slice(t, n)));
        try testing.expect(t + n <= layout.high_start);
    }
}
