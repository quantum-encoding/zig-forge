/// COM1 UART serial driver — 115200 baud, 8N1.
/// Provides the earliest possible debug output channel.
/// RX: IRQ 4-driven ring buffer for interactive input.

const io = @import("io.zig");
const spinlock_mod = @import("spinlock.zig");

/// SMP lock for serial output — prevents interleaved messages from different CPUs.
pub var serial_lock: spinlock_mod.IrqSpinlock = .{};

const COM1: u16 = 0x3F8;

// Register offsets from base
const DATA: u16 = 0; // Data / Divisor Latch Low (DLAB=1)
const IER: u16 = 1; // Interrupt Enable / Divisor Latch High (DLAB=1)
const FCR: u16 = 2; // FIFO Control
const LCR: u16 = 3; // Line Control (bit 7 = DLAB)
const MCR: u16 = 4; // Modem Control
const LSR: u16 = 5; // Line Status

var initialized = false;

// Console output hook — set by framebuffer console after init
pub var console_hook: ?*const fn ([*]const u8, usize) void = null;


pub fn init() void {
    // Skip loopback self-test — GCE virtual COM1 may not support it,
    // and we already confirmed the port works via earlySerialStr.
    // Just configure the port and mark it initialized.

    // Disable all interrupts
    io.outb(COM1 + IER, 0x00);

    // Enable DLAB to set baud rate divisor
    io.outb(COM1 + LCR, 0x80);

    // Set divisor to 1 → 115200 baud
    io.outb(COM1 + DATA, 0x01); // Low byte
    io.outb(COM1 + IER, 0x00); // High byte

    // 8 bits, no parity, one stop bit (8N1), clear DLAB
    io.outb(COM1 + LCR, 0x03);

    // Enable FIFO, clear TX/RX queues, 14-byte threshold
    io.outb(COM1 + FCR, 0xC7);

    // Normal operation mode: OUT1+OUT2+RTS+DTR
    io.outb(COM1 + MCR, 0x0F);
    initialized = true;

    // Enable receive data available interrupt (bit 0 of IER)
    // This fires IRQ 4 when a byte arrives on COM1
    io.outb(COM1 + IER, 0x01);
}

fn isTransmitEmpty() bool {
    return (io.inb(COM1 + LSR) & 0x20) != 0;
}

pub fn writeByte(byte: u8) void {
    if (!initialized) return;

    // Wait for transmit holding register to be empty
    while (!isTransmitEmpty()) {
        asm volatile ("pause");
    }
    io.outb(COM1 + DATA, byte);
}

pub fn writeString(s: []const u8) void {
    const flags = serial_lock.acquire();
    defer serial_lock.release(flags);
    writeStringUnlocked(s);
}

/// Write string without acquiring serial_lock — caller must hold it.
pub fn writeStringUnlocked(s: []const u8) void {
    for (s) |byte| {
        if (byte == '\n') {
            writeByte('\r');
        }
        writeByte(byte);
    }
    // Mirror to framebuffer console if available
    if (console_hook) |hook| {
        hook(s.ptr, s.len);
    }
}

/// Write a formatted string (uses a fixed stack buffer)
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const s = @import("std").fmt.bufPrint(&buf, fmt, args) catch {
        writeString("(fmt overflow)");
        return;
    };
    writeString(s);
}

// --- RX input ---

/// IRQ 4: every byte COM1 has received goes to the console terminal
/// (drivers/tty.zig), which edits, echoes and signals.
pub fn rxInterrupt() void {
    const tty = @import("../../drivers/tty.zig");
    while ((io.inb(COM1 + LSR) & 0x01) != 0) {
        tty.receiveFromLine(io.inb(COM1 + DATA));
    }
}
