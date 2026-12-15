//! A terminal line discipline: what sits between a serial line and the
//! processes that read and write it, after Linux's n_tty.
//!
//! Bytes typed on the line arrive one at a time through `receive`. With
//! ICANON they are edited into lines (erase, word erase, kill, literal next,
//! reprint, end of file) and a read hands out one complete line; without it,
//! a read follows VMIN and VTIME. Typed bytes are echoed (ECHO, ECHOCTL,
//! ECHOE, ECHOK, ECHOKE, ECHONL), the interrupt, quit and suspend characters
//! become signals (ISIG), and input is translated (ISTRIP, INLCR, IGNCR,
//! ICRNL). What processes write goes through `output` (OPOST: ONLCR, OCRNL,
//! ONOCR, ONLRET, OLCUC).
//!
//! Not provided: flow control (IXON, IXOFF: the characters pass as data),
//! ECHOPRT, parity and break handling, TOSTOP, and tab, delay and fill
//! output processing. The flags are stored and read back as set.
//!
//! No locks, hardware or processes here: the console driver of each
//! architecture serializes calls, moves bytes to and from its UART, and
//! turns the returned signal into a signal to the foreground process group.

const std = @import("std");

pub const NCCS: usize = 19;

/// struct termios as TCGETS and TCSETS copy it on x86_64 and aarch64.
pub const Termios = extern struct {
    iflag: u32,
    oflag: u32,
    cflag: u32,
    lflag: u32,
    line: u8,
    cc: [NCCS]u8,
};

/// struct winsize (TIOCGWINSZ, TIOCSWINSZ).
pub const WinSize = extern struct {
    row: u16 = 0,
    col: u16 = 0,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

comptime {
    std.debug.assert(@sizeOf(Termios) == 36);
    std.debug.assert(@sizeOf(WinSize) == 8);
}

// c_iflag
pub const IGNBRK: u32 = 0o1;
pub const BRKINT: u32 = 0o2;
pub const IGNPAR: u32 = 0o4;
pub const PARMRK: u32 = 0o10;
pub const INPCK: u32 = 0o20;
pub const ISTRIP: u32 = 0o40;
pub const INLCR: u32 = 0o100;
pub const IGNCR: u32 = 0o200;
pub const ICRNL: u32 = 0o400;
pub const IUCLC: u32 = 0o1000;
pub const IXON: u32 = 0o2000;
pub const IXANY: u32 = 0o4000;
pub const IXOFF: u32 = 0o10000;
pub const IMAXBEL: u32 = 0o20000;
pub const IUTF8: u32 = 0o40000;

// c_oflag
pub const OPOST: u32 = 0o1;
pub const OLCUC: u32 = 0o2;
pub const ONLCR: u32 = 0o4;
pub const OCRNL: u32 = 0o10;
pub const ONOCR: u32 = 0o20;
pub const ONLRET: u32 = 0o40;

// c_cflag
pub const B38400: u32 = 0o17;
pub const B115200: u32 = 0o10002;
pub const CSIZE: u32 = 0o60;
pub const CS8: u32 = 0o60;
pub const CREAD: u32 = 0o200;
pub const PARENB: u32 = 0o400;
pub const HUPCL: u32 = 0o2000;
pub const CLOCAL: u32 = 0o4000;

// c_lflag
pub const ISIG: u32 = 0o1;
pub const ICANON: u32 = 0o2;
pub const ECHO: u32 = 0o10;
pub const ECHOE: u32 = 0o20;
pub const ECHOK: u32 = 0o40;
pub const ECHONL: u32 = 0o100;
pub const NOFLSH: u32 = 0o200;
pub const TOSTOP: u32 = 0o400;
pub const ECHOCTL: u32 = 0o1000;
pub const ECHOPRT: u32 = 0o2000;
pub const ECHOKE: u32 = 0o4000;
pub const IEXTEN: u32 = 0o100000;

// c_cc indices
pub const VINTR: usize = 0;
pub const VQUIT: usize = 1;
pub const VERASE: usize = 2;
pub const VKILL: usize = 3;
pub const VEOF: usize = 4;
pub const VTIME: usize = 5;
pub const VMIN: usize = 6;
pub const VSWTC: usize = 7;
pub const VSTART: usize = 8;
pub const VSTOP: usize = 9;
pub const VSUSP: usize = 10;
pub const VEOL: usize = 11;
pub const VREPRINT: usize = 12;
pub const VDISCARD: usize = 13;
pub const VWERASE: usize = 14;
pub const VLNEXT: usize = 15;
pub const VEOL2: usize = 16;

/// A c_cc entry with this value is switched off (_POSIX_VDISABLE).
pub const DISABLED: u8 = 0;

/// What a serial console starts with: Linux's tty_std_termios at 115200
/// baud on a line without modem control, with IUTF8 and without IXON (no
/// flow control here).
pub const default_termios = Termios{
    .iflag = ICRNL | IUTF8,
    .oflag = OPOST | ONLCR,
    .cflag = B115200 | CS8 | CREAD | CLOCAL,
    .lflag = ISIG | ICANON | ECHO | ECHOE | ECHOK | ECHOCTL | ECHOKE | IEXTEN,
    .line = 0,
    //       INTR  QUIT  ERASE KILL  EOF   TIME MIN SWTC START STOP  SUSP  EOL REPRINT DISCARD WERASE LNEXT EOL2
    .cc = .{ 0x03, 0x1C, 0x7F, 0x15, 0x04, 0, 1, 0, 0x11, 0x13, 0x1A, 0, 0x12, 0x0F, 0x17, 0x16, 0, 0, 0 },
};

/// A signal for the foreground process group.
pub const Signal = enum { none, interrupt, quit, suspend_ };

/// Timer ticks per VTIME unit (a tenth of a second) at 100 Hz.
pub const TICKS_PER_DECISECOND: u64 = 10;

/// Size of the input queue; a power of two.
pub const BUF_SIZE: u32 = 4096;
const MASK: u32 = BUF_SIZE - 1;

pub const ReadResult = union(enum) {
    /// Bytes copied. 0 is end of file, or a read whose VMIN/VTIME allow 0.
    bytes: usize,
    /// Nothing to hand out yet: wait for input, and if `until` is given, no
    /// later than that tick.
    wait: ?u64,
};

pub const Ldisc = struct {
    termios: Termios = default_termios,
    winsize: WinSize = .{},

    /// The input queue. Positions are free-running counters (wrapping);
    /// the slot of position p is p & MASK.
    ///   [tail, canon_head)  complete lines (all of [tail, head) when not
    ///                       canonical)
    ///   [canon_head, head)  the line being typed
    buf: [BUF_SIZE]u8 = undefined,
    /// Slots that end a line (newline, EOL, EOL2, end of file).
    line_end: [BUF_SIZE / 8]u8 = @splat(0),
    /// Slots holding an end-of-file mark: ends a line, never handed out.
    eof_mark: [BUF_SIZE / 8]u8 = @splat(0),
    tail: u32 = 0,
    canon_head: u32 = 0,
    head: u32 = 0,

    /// The next byte is taken literally (VLNEXT).
    lnext: bool = false,
    /// Output column, for erasing a tab.
    column: u32 = 0,
    /// Column where the line being typed began.
    canon_column: u32 = 0,
    /// Tick of the last byte received, for the VTIME inter-byte timer.
    last_rx_tick: u64 = 0,
    /// Bytes sent on the line (TIOCGICOUNT tx), echo included.
    tx: u32 = 0,

    fn lflag(self: *const Ldisc, f: u32) bool {
        return self.termios.lflag & f != 0;
    }

    fn iflag(self: *const Ldisc, f: u32) bool {
        return self.termios.iflag & f != 0;
    }

    fn oflag(self: *const Ldisc, f: u32) bool {
        return self.termios.oflag & f != 0;
    }

    /// `c` is the enabled control character at `idx`.
    fn isChar(self: *const Ldisc, c: u8, idx: usize) bool {
        const v = self.termios.cc[idx];
        return v != DISABLED and c == v;
    }

    fn count(self: *const Ldisc) u32 {
        return self.head -% self.tail;
    }

    fn at(self: *const Ldisc, pos: u32) u8 {
        return self.buf[pos & MASK];
    }

    fn bit(bits: *const [BUF_SIZE / 8]u8, pos: u32) bool {
        const i = pos & MASK;
        return bits[i >> 3] & (@as(u8, 1) << @intCast(i & 7)) != 0;
    }

    fn setBit(bits: *[BUF_SIZE / 8]u8, pos: u32, on: bool) void {
        const i = pos & MASK;
        const m = @as(u8, 1) << @intCast(i & 7);
        if (on) bits[i >> 3] |= m else bits[i >> 3] &= ~m;
    }

    fn isContinuation(self: *const Ldisc, c: u8) bool {
        return self.iflag(IUTF8) and c & 0xC0 == 0x80;
    }

    fn isControl(c: u8) bool {
        return c < 0x20 or c == 0x7F;
    }

    // ---- Output ------------------------------------------------------------

    /// Write what a process wrote, through OPOST. `sink.write([]const u8)`
    /// puts bytes on the line.
    pub fn output(self: *Ldisc, bytes: []const u8, sink: anytype) void {
        if (!self.oflag(OPOST)) {
            self.tx +%= @truncate(bytes.len);
            sink.write(bytes);
            return;
        }
        var chunk: [256]u8 = undefined;
        var n: usize = 0;
        for (bytes) |c| {
            if (n + 2 > chunk.len) {
                sink.write(chunk[0..n]);
                n = 0;
            }
            n += self.outputChar(c, chunk[n..][0..2]);
        }
        if (n > 0) sink.write(chunk[0..n]);
    }

    /// One byte through OPOST into `out`; how many bytes it became (0-2).
    fn outputChar(self: *Ldisc, c_in: u8, out: *[2]u8) usize {
        var c = c_in;
        var n: usize = 1;
        switch (c) {
            '\n' => {
                if (self.oflag(ONLRET)) self.column = 0;
                if (self.oflag(ONLCR)) {
                    self.column = 0;
                    out[0] = '\r';
                    out[1] = '\n';
                    n = 2;
                }
                self.canon_column = self.column;
            },
            '\r' => {
                if (self.oflag(ONOCR) and self.column == 0) return 0;
                if (self.oflag(OCRNL)) {
                    c = '\n';
                    if (self.oflag(ONLRET)) self.column = 0;
                } else {
                    self.column = 0;
                }
                self.canon_column = self.column;
            },
            '\t' => self.column = (self.column | 7) +% 1,
            0x08 => {
                if (self.column > 0) self.column -= 1;
            },
            else => {
                if (!isControl(c)) {
                    if (self.oflag(OLCUC) and c >= 'a' and c <= 'z') c -= 'a' - 'A';
                    if (!self.isContinuation(c)) self.column +%= 1;
                }
            },
        }
        if (n == 1) out[0] = c;
        self.tx +%= @truncate(n);
        return n;
    }

    fn echoRaw(self: *Ldisc, c: u8, sink: anytype) void {
        const one = [1]u8{c};
        self.output(&one, sink);
    }

    /// Echo a typed byte: a control character as ^X under ECHOCTL.
    fn echoChar(self: *Ldisc, c: u8, sink: anytype) void {
        if (self.lflag(ECHOCTL) and isControl(c) and c != '\t') {
            const two = [2]u8{ '^', c ^ 0x40 };
            self.output(&two, sink);
        } else {
            self.echoRaw(c, sink);
        }
    }

    fn echoErase(self: *Ldisc, columns: u32, sink: anytype) void {
        var i: u32 = 0;
        while (i < columns) : (i += 1) self.output("\x08 \x08", sink);
    }

    // ---- Input ---------------------------------------------------------------

    /// One byte typed on the line at tick `now`. Echo goes to `sink`; the
    /// result names a signal the caller sends to the foreground group.
    pub fn receive(self: *Ldisc, c_in: u8, now: u64, sink: anytype) Signal {
        self.last_rx_tick = now;
        var c = c_in;
        if (self.iflag(ISTRIP)) c &= 0x7F;

        if (self.lnext) {
            self.lnext = false;
            self.queueChar(c, sink);
            return .none;
        }

        if (c == '\r') {
            if (self.iflag(IGNCR)) return .none;
            if (self.iflag(ICRNL)) c = '\n';
        } else if (c == '\n' and self.iflag(INLCR)) {
            c = '\r';
        }

        if (self.lflag(ISIG)) {
            const sig: Signal = if (self.isChar(c, VINTR))
                .interrupt
            else if (self.isChar(c, VQUIT))
                .quit
            else if (self.isChar(c, VSUSP))
                .suspend_
            else
                .none;
            if (sig != .none) {
                if (!self.lflag(NOFLSH)) self.flushInput();
                if (self.lflag(ECHO)) self.echoChar(c, sink);
                return sig;
            }
        }

        if (self.lflag(ICANON)) {
            if (self.isChar(c, VERASE) or self.isChar(c, VKILL) or
                (self.isChar(c, VWERASE) and self.lflag(IEXTEN)))
            {
                self.eraser(c, sink);
                return .none;
            }
            if (self.isChar(c, VLNEXT) and self.lflag(IEXTEN)) {
                self.lnext = true;
                if (self.lflag(ECHO) and self.lflag(ECHOCTL)) self.output("^\x08", sink);
                return .none;
            }
            if (self.isChar(c, VREPRINT) and self.lflag(ECHO) and self.lflag(IEXTEN)) {
                self.reprint(c, sink);
                return .none;
            }
            if (c == '\n') {
                if (self.count() >= BUF_SIZE) return .none;
                if (self.lflag(ECHO) or self.lflag(ECHONL)) self.echoRaw('\n', sink);
                self.endLine(c, false);
                return .none;
            }
            if (self.isChar(c, VEOF)) {
                if (self.count() >= BUF_SIZE) return .none;
                self.endLine(0, true);
                return .none;
            }
            if (self.isChar(c, VEOL) or (self.isChar(c, VEOL2) and self.lflag(IEXTEN))) {
                if (self.count() >= BUF_SIZE) return .none;
                if (self.lflag(ECHO)) {
                    if (self.canon_head == self.head) self.canon_column = self.column;
                    self.echoChar(c, sink);
                }
                self.endLine(c, false);
                return .none;
            }
        }

        self.queueChar(c, sink);
        return .none;
    }

    /// An ordinary byte: queue and echo it.
    fn queueChar(self: *Ldisc, c: u8, sink: anytype) void {
        // In canonical mode one slot stays free for the byte that ends the line.
        const room: u32 = if (self.lflag(ICANON)) BUF_SIZE - 1 else BUF_SIZE;
        if (self.count() >= room) return;
        if (self.lflag(ECHO)) {
            if (c == '\n') {
                self.echoRaw('\n', sink);
            } else {
                if (self.canon_head == self.head) self.canon_column = self.column;
                self.echoChar(c, sink);
            }
        } else if (c == '\n' and self.lflag(ECHONL) and self.lflag(ICANON)) {
            self.echoRaw('\n', sink);
        }
        self.put(c, false, false);
        if (!self.lflag(ICANON)) self.canon_head = self.head;
    }

    fn put(self: *Ldisc, c: u8, ends_line: bool, eof: bool) void {
        const pos = self.head;
        self.buf[pos & MASK] = c;
        setBit(&self.line_end, pos, ends_line);
        setBit(&self.eof_mark, pos, eof);
        self.head = pos +% 1;
    }

    fn endLine(self: *Ldisc, c: u8, eof: bool) void {
        self.put(c, true, eof);
        self.canon_head = self.head;
    }

    /// ERASE, WERASE and KILL on the line being typed.
    fn eraser(self: *Ldisc, c: u8, sink: anytype) void {
        if (self.head == self.canon_head) return;
        const Kind = enum { erase, werase, kill };
        var kind: Kind = undefined;
        if (self.isChar(c, VERASE)) {
            kind = .erase;
        } else if (self.isChar(c, VWERASE)) {
            kind = .werase;
        } else {
            if (!self.lflag(ECHO)) {
                self.head = self.canon_head;
                return;
            }
            if (!self.lflag(ECHOK) or !self.lflag(ECHOKE) or !self.lflag(ECHOE)) {
                self.head = self.canon_head;
                self.echoChar(c, sink);
                if (self.lflag(ECHOK)) self.echoRaw('\n', sink);
                return;
            }
            kind = .kill;
        }

        var seen_alnums: u32 = 0;
        while (self.head != self.canon_head) {
            // One character, all its bytes.
            var pos = self.head;
            var ch: u8 = undefined;
            while (true) {
                pos -%= 1;
                ch = self.at(pos);
                if (!self.isContinuation(ch) or pos == self.canon_head) break;
            }
            if (self.isContinuation(ch)) break; // never erase part of one
            if (kind == .werase) {
                const word = std.ascii.isAlphanumeric(ch) or ch == '_';
                if (word) {
                    seen_alnums += 1;
                } else if (seen_alnums > 0) {
                    break;
                }
            }
            self.head = pos;
            if (self.lflag(ECHO)) {
                if (kind == .erase and !self.lflag(ECHOE)) {
                    self.echoChar(self.termios.cc[VERASE], sink);
                } else if (ch == '\t') {
                    self.echoErase(self.tabWidthBefore(pos), sink);
                } else if (isControl(ch)) {
                    if (self.lflag(ECHOCTL)) self.echoErase(2, sink);
                } else {
                    self.echoErase(1, sink);
                }
            }
            if (kind == .erase) break;
        }
    }

    /// Columns a tab at `pos` took on screen, from what precedes it on the line.
    fn tabWidthBefore(self: *const Ldisc, pos: u32) u32 {
        var cols: u32 = 0;
        var after_tab = false;
        var p = pos;
        while (p != self.canon_head) {
            p -%= 1;
            const ch = self.at(p);
            if (ch == '\t') {
                after_tab = true;
                break;
            } else if (isControl(ch)) {
                if (self.lflag(ECHOCTL)) cols +%= 2;
            } else if (!self.isContinuation(ch)) {
                cols +%= 1;
            }
        }
        if (!after_tab) cols +%= self.canon_column;
        return 8 - (cols & 7);
    }

    /// VREPRINT: the reprint character, a new line, and the line so far.
    fn reprint(self: *Ldisc, c: u8, sink: anytype) void {
        self.echoChar(c, sink);
        self.echoRaw('\n', sink);
        self.canon_column = self.column;
        var p = self.canon_head;
        while (p != self.head) : (p +%= 1) self.echoChar(self.at(p), sink);
    }

    /// Drop everything typed and not yet read.
    pub fn flushInput(self: *Ldisc) void {
        self.tail = self.head;
        self.canon_head = self.head;
        self.lnext = false;
    }

    // ---- Reading -------------------------------------------------------------

    fn vmin(self: *const Ldisc) u32 {
        return self.termios.cc[VMIN];
    }

    fn vtimeTicks(self: *const Ldisc) u64 {
        return @as(u64, self.termios.cc[VTIME]) * TICKS_PER_DECISECOND;
    }

    /// A read of `dst`, at tick `now`, by a call that started waiting at tick
    /// `started` (the same as `now` on its first attempt).
    pub fn read(self: *Ldisc, dst: []u8, now: u64, started: u64) ReadResult {
        if (dst.len == 0) return .{ .bytes = 0 };
        if (self.lflag(ICANON)) {
            if (self.canon_head == self.tail) return .{ .wait = null };
            return .{ .bytes = self.copyLine(dst) };
        }

        const avail = self.count();
        const min = self.vmin();
        const time = self.vtimeTicks();
        if (min == 0) {
            if (avail > 0) return .{ .bytes = self.copyRaw(dst) };
            if (time == 0) return .{ .bytes = 0 };
            const deadline = started +| time;
            if (now >= deadline) return .{ .bytes = 0 };
            return .{ .wait = deadline };
        }
        const need: u32 = @intCast(@min(@as(usize, min), dst.len));
        if (avail >= need) return .{ .bytes = self.copyRaw(dst) };
        if (time == 0 or avail == 0) return .{ .wait = null };
        // VMIN > 0, VTIME > 0: the timer runs from the last byte received.
        const deadline = self.last_rx_tick +| time;
        if (now >= deadline) return .{ .bytes = self.copyRaw(dst) };
        return .{ .wait = deadline };
    }

    fn copyRaw(self: *Ldisc, dst: []u8) usize {
        const n: u32 = @intCast(@min(@as(usize, self.count()), dst.len));
        var i: u32 = 0;
        while (i < n) : (i += 1) dst[i] = self.at(self.tail +% i);
        self.tail +%= n;
        self.canon_head = self.head;
        return n;
    }

    /// Up to one line; an end-of-file mark ends it and is not handed out.
    fn copyLine(self: *Ldisc, dst: []u8) usize {
        var n: usize = 0;
        while (self.tail != self.canon_head and n < dst.len) {
            const pos = self.tail;
            const ends = bit(&self.line_end, pos);
            self.tail = pos +% 1;
            if (ends and bit(&self.eof_mark, pos)) break;
            dst[n] = self.at(pos);
            n += 1;
            if (ends) break;
        }
        return n;
    }

    /// A read would not wait (poll's POLLIN).
    pub fn readable(self: *const Ldisc) bool {
        if (self.lflag(ICANON)) return self.canon_head != self.tail;
        const min = self.vmin();
        const amt: u32 = if (self.termios.cc[VTIME] == 0 and min > 0) min else 1;
        return self.count() >= amt;
    }

    /// Bytes a read could return now (FIONREAD).
    pub fn available(self: *const Ldisc) u32 {
        if (!self.lflag(ICANON)) return self.count();
        var n: u32 = 0;
        var p = self.tail;
        while (p != self.canon_head) : (p +%= 1) {
            if (!(bit(&self.line_end, p) and bit(&self.eof_mark, p))) n += 1;
        }
        return n;
    }

    // ---- Settings ------------------------------------------------------------

    /// New settings (TCSETS*). `flush` drops pending input first (TCSETSF).
    pub fn setTermios(self: *Ldisc, t: Termios, flush: bool) void {
        if (flush) self.flushInput();
        const was_canon = self.lflag(ICANON);
        self.termios = t;
        const canon = self.lflag(ICANON);
        if (was_canon == canon) return;
        @memset(&self.line_end, 0);
        @memset(&self.eof_mark, 0);
        self.lnext = false;
        if (!canon or self.count() == 0) {
            // Raw: everything typed is readable. Canonical with nothing
            // typed: the next line starts here.
            self.canon_head = if (canon) self.tail else self.head;
        } else {
            // Canonical with bytes typed while raw: they form one line.
            setBit(&self.line_end, self.head -% 1, true);
            self.canon_head = self.head;
        }
    }

    /// TIOCSWINSZ: true if the size changed (the caller sends SIGWINCH).
    pub fn setWinSize(self: *Ldisc, ws: WinSize) bool {
        const old = self.winsize;
        const changed = old.row != ws.row or old.col != ws.col or old.xpixel != ws.xpixel or old.ypixel != ws.ypixel;
        self.winsize = ws;
        return changed;
    }
};

// ---- Tests (zig test kernel/tty/ldisc.zig) -----------------------------------

const testing = std.testing;

/// Four columns erased.
const bs4 = "\x08 \x08\x08 \x08\x08 \x08\x08 \x08";

const Capture = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,

    fn write(self: *Capture, b: []const u8) void {
        @memcpy(self.bytes[self.len..][0..b.len], b);
        self.len += b.len;
    }

    fn got(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

fn typeAll(l: *Ldisc, s: []const u8, cap: *Capture) Signal {
    var sig: Signal = .none;
    for (s) |c| {
        const r = l.receive(c, 0, cap);
        if (r != .none) sig = r;
    }
    return sig;
}

fn rawMode(l: *Ldisc, min: u8, time: u8) void {
    var t = l.termios;
    t.iflag &= ~(IGNBRK | BRKINT | PARMRK | ISTRIP | INLCR | IGNCR | ICRNL | IXON);
    t.oflag &= ~OPOST;
    t.lflag &= ~(ECHO | ECHONL | ICANON | ISIG | IEXTEN);
    t.cflag = (t.cflag & ~(CSIZE | PARENB)) | CS8;
    t.cc[VMIN] = min;
    t.cc[VTIME] = time;
    l.setTermios(t, false);
}

test "canonical: a line is readable only once Enter ends it, echoed with CR LF" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "seen", &cap);
    try testing.expect(!l.readable());
    var buf: [64]u8 = undefined;
    try testing.expectEqual(ReadResult{ .wait = null }, l.read(&buf, 0, 0));
    _ = typeAll(&l, "\r", &cap);
    try testing.expect(l.readable());
    try testing.expectEqual(@as(u32, 5), l.available());
    try testing.expectEqual(ReadResult{ .bytes = 5 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("seen\n", buf[0..5]);
    try testing.expectEqualStrings("seen\r\n", cap.got());
    try testing.expectEqual(@as(u32, 6), l.tx);
}

test "canonical: one line per read, and a short buffer takes the rest later" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "one\ntwo\n", &cap);
    var buf: [2]u8 = undefined;
    try testing.expectEqual(ReadResult{ .bytes = 2 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("on", &buf);
    var big: [64]u8 = undefined;
    try testing.expectEqual(ReadResult{ .bytes = 2 }, l.read(&big, 0, 0));
    try testing.expectEqualStrings("e\n", big[0..2]);
    try testing.expectEqual(ReadResult{ .bytes = 4 }, l.read(&big, 0, 0));
    try testing.expectEqualStrings("two\n", big[0..4]);
    try testing.expect(!l.readable());
}

test "canonical: erase, word erase and kill, with their echo" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "abX\x7f\n", &cap);
    var buf: [64]u8 = undefined;
    try testing.expectEqual(ReadResult{ .bytes = 3 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("ab\n", buf[0..3]);
    try testing.expectEqualStrings("abX\x08 \x08\r\n", cap.got());

    cap.len = 0;
    _ = typeAll(&l, "junk\x15ok\n", &cap);
    try testing.expectEqual(ReadResult{ .bytes = 3 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("ok\n", buf[0..3]);
    try testing.expectEqualStrings("junk" ++ bs4 ++ "ok\r\n", cap.got());

    cap.len = 0;
    _ = typeAll(&l, "cd foo_bar  \x17x\n", &cap);
    try testing.expectEqual(ReadResult{ .bytes = 5 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("cd x\n", buf[0..5]);
}

test "canonical: erase takes a whole UTF-8 character and a control character's two columns" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "a\u{e9}\x7f\x01\x7f\n", &cap);
    var buf: [64]u8 = undefined;
    try testing.expectEqual(ReadResult{ .bytes = 2 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("a\n", buf[0..2]);
    try testing.expectEqualStrings("a\u{e9}\x08 \x08^A\x08 \x08\x08 \x08\r\n", cap.got());
}

test "canonical: erasing a tab goes back to where it started" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = l.output("$ ", &cap); // a prompt: the line starts at column 2
    cap.len = 0;
    _ = typeAll(&l, "ab\t\x7f", &cap);
    // The tab ran from column 4 to 8: four backspaces.
    try testing.expectEqualStrings("ab\t" ++ bs4, cap.got());
}

test "canonical: end of file on an empty line reads 0; after text it ends the read" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "\x04", &cap);
    var buf: [64]u8 = undefined;
    try testing.expect(l.readable());
    try testing.expectEqual(@as(u32, 0), l.available());
    try testing.expectEqual(ReadResult{ .bytes = 0 }, l.read(&buf, 0, 0));
    try testing.expect(!l.readable());
    _ = typeAll(&l, "hi\x04", &cap);
    try testing.expectEqual(ReadResult{ .bytes = 2 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("hi", buf[0..2]);
    try testing.expectEqualStrings("hi", cap.got());
}

test "canonical: literal next, reprint, and a disabled EOL never matches NUL" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "a\x16\x7f\x00b\n", &cap);
    var buf: [64]u8 = undefined;
    try testing.expectEqual(ReadResult{ .bytes = 5 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("a\x7f\x00b\n", buf[0..5]);
    cap.len = 0;
    _ = typeAll(&l, "xy\x12", &cap);
    try testing.expectEqualStrings("xy^R\r\nxy", cap.got());
}

test "ISIG: ^C flushes the line, echoes ^C, and asks for SIGINT" {
    var l = Ldisc{};
    var cap = Capture{};
    try testing.expectEqual(Signal.interrupt, typeAll(&l, "half\x03", &cap));
    try testing.expectEqualStrings("half^C", cap.got());
    try testing.expectEqual(@as(u32, 0), l.count());
    try testing.expectEqual(Signal.quit, typeAll(&l, "\x1c", &cap));
    try testing.expectEqual(Signal.suspend_, typeAll(&l, "\x1a", &cap));
}

test "raw: bytes arrive unechoed and untranslated, VMIN 1 returns what is there" {
    var l = Ldisc{};
    rawMode(&l, 1, 0);
    var cap = Capture{};
    var buf: [64]u8 = undefined;
    try testing.expect(!l.readable());
    try testing.expectEqual(ReadResult{ .wait = null }, l.read(&buf, 0, 0));
    try testing.expectEqual(Signal.none, typeAll(&l, "k", &cap));
    try testing.expect(l.readable());
    try testing.expectEqual(ReadResult{ .bytes = 1 }, l.read(&buf, 0, 0));
    try testing.expectEqual(@as(u8, 'k'), buf[0]);
    try testing.expectEqual(Signal.none, typeAll(&l, "\r\x03\x04\x1b[A", &cap));
    try testing.expectEqual(@as(u32, 6), l.available());
    try testing.expectEqual(ReadResult{ .bytes = 6 }, l.read(&buf, 0, 0));
    try testing.expectEqualStrings("\r\x03\x04\x1b[A", buf[0..6]);
    try testing.expectEqual(@as(usize, 0), cap.len);
    try testing.expectEqual(@as(u32, 0), l.tx);
}

test "raw: VMIN and VTIME" {
    var l = Ldisc{};
    var cap = Capture{};
    var buf: [64]u8 = undefined;
    rawMode(&l, 0, 0);
    try testing.expectEqual(ReadResult{ .bytes = 0 }, l.read(&buf, 5, 5));
    rawMode(&l, 0, 2);
    try testing.expectEqual(ReadResult{ .wait = 25 }, l.read(&buf, 5, 5));
    try testing.expectEqual(ReadResult{ .wait = 25 }, l.read(&buf, 20, 5));
    try testing.expectEqual(ReadResult{ .bytes = 0 }, l.read(&buf, 25, 5));
    rawMode(&l, 3, 0);
    _ = l.receive('a', 100, &cap);
    try testing.expect(!l.readable());
    try testing.expectEqual(ReadResult{ .wait = null }, l.read(&buf, 100, 100));
    try testing.expectEqual(ReadResult{ .bytes = 1 }, l.read(buf[0..1], 100, 100)); // asks for less than VMIN
    _ = l.receive('b', 101, &cap);
    rawMode(&l, 3, 1);
    try testing.expectEqual(ReadResult{ .wait = 111 }, l.read(&buf, 105, 105));
    try testing.expectEqual(ReadResult{ .bytes = 1 }, l.read(&buf, 111, 105));
}

test "raw output goes out as written; canonical output turns NL into CR LF" {
    var l = Ldisc{};
    var cap = Capture{};
    l.output("a\nb", &cap);
    try testing.expectEqualStrings("a\r\nb", cap.got());
    try testing.expectEqual(@as(u32, 4), l.tx);
    rawMode(&l, 1, 0);
    cap.len = 0;
    l.output("a\nb", &cap);
    try testing.expectEqualStrings("a\nb", cap.got());
    try testing.expectEqual(@as(u32, 7), l.tx);
}

test "switching modes: a raw byte becomes a line; a typed line becomes readable" {
    var l = Ldisc{};
    var cap = Capture{};
    _ = typeAll(&l, "par", &cap);
    rawMode(&l, 1, 0);
    try testing.expectEqual(@as(u32, 3), l.available());
    var buf: [64]u8 = undefined;
    try testing.expectEqual(ReadResult{ .bytes = 3 }, l.read(&buf, 0, 0));
    _ = typeAll(&l, "zz", &cap);
    l.setTermios(default_termios, false);
    try testing.expect(l.readable());
    try testing.expectEqual(ReadResult{ .bytes = 2 }, l.read(&buf, 0, 0));
    _ = typeAll(&l, "q", &cap);
    l.setTermios(default_termios, true);
    try testing.expectEqual(@as(u32, 0), l.count());
}

test "a full queue drops ordinary bytes but still takes Enter" {
    var l = Ldisc{};
    var cap = Capture{};
    var i: u32 = 0;
    while (i < BUF_SIZE + 10) : (i += 1) _ = l.receive('x', 0, struct {
        fn write(_: @This(), _: []const u8) void {}
    }{});
    try testing.expectEqual(BUF_SIZE - 1, l.count());
    _ = l.receive('\n', 0, &cap);
    try testing.expectEqual(BUF_SIZE, l.count());
    try testing.expect(l.readable());
}

test "the window size records changes" {
    var l = Ldisc{};
    try testing.expect(l.setWinSize(.{ .row = 24, .col = 80 }));
    try testing.expect(!l.setWinSize(.{ .row = 24, .col = 80 }));
    try testing.expectEqual(@as(u16, 80), l.winsize.col);
}
