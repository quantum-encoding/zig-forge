//! Writing a flattened device tree (Devicetree Specification 0.4, chapter 5) and the tree
//! of the arm64 machine.

const std = @import("std");
const layout = @import("layout_arm64.zig");

pub const Error = error{TreeTooLarge};

/// The structure block grows in `buf`; `finish` puts the strings behind it.
pub const Writer = struct {
    buf: []u8,
    at: usize = header_size + reserve_size,
    strings: [512]u8 = undefined,
    strings_len: usize = 0,

    const header_size = 40;
    const reserve_size = 16; // the empty list of reserved memory

    fn raw(w: *Writer, data: []const u8) Error!void {
        const padded = std.mem.alignForward(usize, data.len, 4);
        if (padded > w.buf.len -| w.at) return error.TreeTooLarge;
        @memset(w.buf[w.at..][0..padded], 0);
        @memcpy(w.buf[w.at..][0..data.len], data);
        w.at += padded;
    }

    fn word(w: *Writer, v: u32) Error!void {
        try w.raw(&std.mem.toBytes(std.mem.nativeToBig(u32, v)));
    }

    pub fn begin(w: *Writer, comptime fmt: []const u8, args: anytype) Error!void {
        var name: [64]u8 = undefined;
        const s = std.fmt.bufPrint(name[0..63], fmt, args) catch return error.TreeTooLarge;
        name[s.len] = 0;
        try w.word(1);
        try w.raw(name[0 .. s.len + 1]);
    }

    pub fn end(w: *Writer) Error!void {
        try w.word(2);
    }

    pub fn bytes(w: *Writer, name: []const u8, value: []const u8) Error!void {
        try w.word(3);
        try w.word(std.math.cast(u32, value.len) orelse return error.TreeTooLarge);
        try w.word(try w.offsetOf(name));
        try w.raw(value);
    }

    /// Each of `values` with a NUL after it.
    pub fn text(w: *Writer, name: []const u8, comptime values: []const u8) Error!void {
        try w.bytes(name, values ++ "\x00");
    }

    /// `value` with a NUL after it.
    pub fn string(w: *Writer, name: []const u8, value: []const u8) Error!void {
        try w.word(3);
        try w.word(std.math.cast(u32, value.len + 1) orelse return error.TreeTooLarge);
        try w.word(try w.offsetOf(name));
        const padded = std.mem.alignForward(usize, value.len + 1, 4);
        if (padded > w.buf.len -| w.at) return error.TreeTooLarge;
        @memset(w.buf[w.at..][0..padded], 0);
        @memcpy(w.buf[w.at..][0..value.len], value);
        w.at += padded;
    }

    pub fn cells(w: *Writer, name: []const u8, values: []const u32) Error!void {
        var b: [16 * 4]u8 = undefined;
        if (values.len > 16) return error.TreeTooLarge;
        for (values, 0..) |v, i| std.mem.writeInt(u32, b[4 * i ..][0..4], v, .big);
        try w.bytes(name, b[0 .. 4 * values.len]);
    }

    fn offsetOf(w: *Writer, name: []const u8) Error!u32 {
        var from: usize = 0;
        while (from < w.strings_len) {
            const s = std.mem.sliceTo(w.strings[from..w.strings_len], 0);
            if (std.mem.eql(u8, s, name)) return @intCast(from);
            from += s.len + 1;
        }
        if (name.len + 1 > w.strings.len - w.strings_len) return error.TreeTooLarge;
        @memcpy(w.strings[from..][0..name.len], name);
        w.strings[from + name.len] = 0;
        w.strings_len = from + name.len + 1;
        return @intCast(from);
    }

    pub fn finish(w: *Writer, boot_cpu: u32) Error![]u8 {
        try w.word(9);
        const strings_at = w.at;
        try w.raw(w.strings[0..w.strings_len]);
        @memset(w.buf[header_size..][0..reserve_size], 0);
        const structure = header_size + reserve_size;
        const header = [10]u32{
            0xd00d_feed,                       @intCast(w.at), structure, @intCast(strings_at), header_size, 17, 16, boot_cpu,
            @intCast(w.strings_len), @intCast(strings_at - structure),
        };
        for (header, 0..) |v, i| std.mem.writeInt(u32, w.buf[4 * i ..][0..4], v, .big);
        return w.buf[0..w.at];
    }
};

pub const Machine = struct {
    memory: u64,
    cpus: u32,
    cmdline: []const u8,
    /// First address and the one after the last; none if equal.
    initrd: [2]u64 = .{ 0, 0 },
    seed: *const [64]u8,
};

fn high(v: u64) u32 {
    return @truncate(v >> 32);
}
fn low(v: u64) u32 {
    return @truncate(v);
}

const gic_phandle = 1;
const clock_phandle = 2;
const spi = 0;
const ppi = 1;
const level = 4;

/// The nodes keep QEMU's names. /cpus is the last one: Zigix reads every later node with
/// the cell sizes it saw last.
pub fn machine(buf: []u8, m: Machine) Error![]u8 {
    var w: Writer = .{ .buf = buf };
    try w.begin("", .{});
    try w.cells("#address-cells", &.{2});
    try w.cells("#size-cells", &.{2});
    try w.cells("interrupt-parent", &.{gic_phandle});
    try w.text("compatible", "linux,dummy-virt");
    try w.text("model", "zvmm");

    try w.begin("memory@{x}", .{layout.ram});
    try w.text("device_type", "memory");
    try w.cells("reg", &.{ high(layout.ram), low(layout.ram), high(m.memory), low(m.memory) });
    try w.end();

    try w.begin("chosen", .{});
    try w.string("bootargs", m.cmdline);
    try w.text("stdout-path", std.fmt.comptimePrint("/pl011@{x}", .{layout.uart}));
    if (m.initrd[0] != m.initrd[1]) {
        try w.cells("linux,initrd-start", &.{ high(m.initrd[0]), low(m.initrd[0]) });
        try w.cells("linux,initrd-end", &.{ high(m.initrd[1]), low(m.initrd[1]) });
    }
    try w.bytes("kaslr-seed", m.seed[0..8]);
    try w.bytes("rng-seed", m.seed[8..64]);
    try w.end();

    try w.begin("psci", .{});
    try w.text("compatible", "arm,psci-1.0\x00arm,psci-0.2");
    try w.text("method", "hvc");
    try w.end();

    try w.begin("timer", .{});
    try w.text("compatible", "arm,armv8-timer");
    // Secure, non-secure, virtual, hypervisor.
    try w.cells("interrupts", &.{ ppi, 13, level, ppi, 14, level, ppi, 11, level, ppi, 10, level });
    try w.cells("always-on", &.{});
    try w.end();

    try w.begin("intc@{x}", .{layout.gic_distributor});
    try w.text("compatible", "arm,gic-v3");
    try w.cells("#interrupt-cells", &.{3});
    try w.cells("#address-cells", &.{2});
    try w.cells("#size-cells", &.{2});
    try w.cells("ranges", &.{});
    try w.cells("interrupt-controller", &.{});
    try w.cells("reg", &.{
        0, layout.gic_distributor,    0, layout.gic_distributor_size,
        0, layout.gic_redistributors, 0, m.cpus * layout.gic_redistributor_size,
    });
    try w.cells("phandle", &.{gic_phandle});
    try w.end();

    try w.begin("apb-pclk", .{});
    try w.text("compatible", "fixed-clock");
    try w.cells("#clock-cells", &.{0});
    try w.cells("clock-frequency", &.{24_000_000});
    try w.text("clock-output-names", "clk24mhz");
    try w.cells("phandle", &.{clock_phandle});
    try w.end();

    try w.begin("pl011@{x}", .{layout.uart});
    try w.text("compatible", "arm,pl011\x00arm,primecell");
    try w.cells("reg", &.{ 0, layout.uart, 0, 0x1000 });
    try w.cells("interrupts", &.{ spi, layout.uart_spi, level });
    try w.cells("clocks", &.{ clock_phandle, clock_phandle });
    try w.text("clock-names", "uartclk\x00apb_pclk");
    try w.end();

    try w.begin("pl031@{x}", .{layout.clock});
    try w.text("compatible", "arm,pl031\x00arm,primecell");
    try w.cells("reg", &.{ 0, layout.clock, 0, 0x1000 });
    try w.cells("interrupts", &.{ spi, layout.clock_spi, level });
    try w.cells("clocks", &.{clock_phandle});
    try w.text("clock-names", "apb_pclk");
    try w.end();

    for (0..layout.virtio_slots) |i| {
        const n: u32 = @intCast(i);
        const at = layout.virtio + 0x200 * n;
        try w.begin("virtio_mmio@{x}", .{at});
        try w.text("compatible", "virtio,mmio");
        try w.cells("reg", &.{ 0, at, 0, 0x200 });
        try w.cells("interrupts", &.{ spi, layout.virtio_spi + n, level });
        try w.cells("dma-coherent", &.{});
        try w.end();
    }

    try w.begin("cpus", .{});
    try w.cells("#address-cells", &.{1});
    try w.cells("#size-cells", &.{0});
    for (0..m.cpus) |i| {
        try w.begin("cpu@{x}", .{i});
        try w.text("device_type", "cpu");
        try w.text("compatible", "arm,armv8");
        try w.cells("reg", &.{@intCast(i)});
        try w.text("enable-method", "psci");
        try w.end();
    }
    try w.end();
    try w.end();
    return w.finish(0);
}
