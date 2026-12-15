/// Zigix login — authenticates users via /etc/passwd and spawns their shell.
/// Architecture-portable: compiles for both x86_64 and aarch64.
/// Flow: print "login: " -> read username -> parse /etc/passwd -> setuid/setgid -> chdir home -> exec shell

const std = @import("std");
const sys = @import("sys");

// ---- Panic handler (required for freestanding) ----

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    _ = msg;
    sys.exit(99);
}

// ---- Entry point ----

export fn _start() callconv(.naked) noreturn {
    if (comptime @import("builtin").cpu.arch == .aarch64) {
        asm volatile (
            \\mov x29, #0
            \\bl main
            \\1: wfi
            \\b 1b
        );
    } else {
        asm volatile (
            "and $-16, %%rsp\n" ++
                "call main"
            ::: .{ .memory = true }
        );
    }
}

// ---- I/O helpers ----

fn puts(s: []const u8) void {
    _ = sys.write(1, s.ptr, s.len);
}

fn putchar(c: u8) void {
    _ = sys.write(1, @as([*]const u8, @ptrCast(&c)), 1);
}

// ---- Passwd entry ----

const PasswdEntry = struct {
    uid: u16,
    gid: u16,
    home: [64]u8,
    home_len: u8,
    shell: [64]u8,
    shell_len: u8,
    found: bool,
};

/// Parse /etc/passwd to find a matching username.
/// Format: username:x:uid:gid:gecos:home:shell
fn lookupUser(username: []const u8) PasswdEntry {
    const result = PasswdEntry{
        .uid = 0,
        .gid = 0,
        .home = @splat(0),
        .home_len = 0,
        .shell = @splat(0),
        .shell_len = 0,
        .found = false,
    };

    const fd = sys.open("/etc/passwd\x00", 0, 0); // O_RDONLY
    if (fd < 0) return result;

    var buf: [512]u8 = undefined;
    const n = sys.read(@intCast(fd), &buf, 512);
    _ = sys.close(@intCast(fd));

    if (n <= 0) return result;

    const data = buf[0..@intCast(n)];

    // Parse line by line
    var line_start: usize = 0;
    while (line_start < data.len) {
        // Find end of line
        var line_end = line_start;
        while (line_end < data.len and data[line_end] != '\n') line_end += 1;

        const line = data[line_start..line_end];
        if (line.len > 0) {
            if (parsePasswdLine(line, username)) |entry| {
                return entry;
            }
        }

        line_start = line_end + 1;
    }

    return result;
}

/// Parse a single passwd line. Returns entry if username matches.
fn parsePasswdLine(line: []const u8, username: []const u8) ?PasswdEntry {
    // Field 0: username
    // Field 1: password (x)
    // Field 2: uid
    // Field 3: gid
    // Field 4: gecos
    // Field 5: home
    // Field 6: shell

    var fields: [7]struct { start: usize, end: usize } = undefined;
    var field_count: usize = 0;
    var pos: usize = 0;

    while (field_count < 7) {
        const start = pos;
        while (pos < line.len and line[pos] != ':') pos += 1;
        fields[field_count] = .{ .start = start, .end = pos };
        field_count += 1;
        if (pos < line.len) pos += 1; // skip ':'
    }

    if (field_count < 7) return null;

    // Check username match
    const name = line[fields[0].start..fields[0].end];
    if (name.len != username.len) return null;
    for (0..name.len) |i| {
        if (name[i] != username[i]) return null;
    }

    // Parse uid
    const uid_str = line[fields[2].start..fields[2].end];
    const uid = parseU16(uid_str) orelse return null;

    // Parse gid
    const gid_str = line[fields[3].start..fields[3].end];
    const gid = parseU16(gid_str) orelse return null;

    // Copy home
    const home = line[fields[5].start..fields[5].end];
    const home_len = if (home.len > 63) 63 else home.len;

    // Copy shell
    const shell = line[fields[6].start..fields[6].end];
    const shell_len = if (shell.len > 63) 63 else shell.len;

    var result_entry = PasswdEntry{
        .uid = uid,
        .gid = gid,
        .home = @splat(0),
        .home_len = @truncate(home_len),
        .shell = @splat(0),
        .shell_len = @truncate(shell_len),
        .found = true,
    };

    for (0..home_len) |i| result_entry.home[i] = home[i];
    for (0..shell_len) |i| result_entry.shell[i] = shell[i];

    return result_entry;
}

fn parseU16(s: []const u8) ?u16 {
    if (s.len == 0) return null;
    var val: u16 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        val = val * 10 + @as(u16, c - '0');
    }
    return val;
}

// ---- Terminal ----

const TCGETS: u64 = 0x5401;
const TCSETS: u64 = 0x5402;
const TCSETSF: u64 = 0x5404;
const TIOCGWINSZ: u64 = 0x5413;
const TIOCSWINSZ: u64 = 0x5414;

/// Put the console in the state a login expects, whatever the last program
/// left (as getty does): canonical, echo, signals, CR read as NL, NL written
/// as CR NL, the usual control characters. Pending input is dropped.
fn saneTerminal() void {
    var t: [36]u8 align(4) = undefined;
    if (sys.ioctl(0, TCGETS, @intFromPtr(&t)) != 0) return;
    setWord(&t, 0, 0o400 | 0o40000); // c_iflag: ICRNL IUTF8
    setWord(&t, 4, 0o1 | 0o4); // c_oflag: OPOST ONLCR
    setWord(&t, 8, (word(&t, 8) & ~@as(u32, 0o60 | 0o400)) | 0o60 | 0o200); // c_cflag: CS8 CREAD, no parity
    setWord(&t, 12, 0o1 | 0o2 | 0o10 | 0o20 | 0o40 | 0o1000 | 0o4000 | 0o100000); // c_lflag: ISIG ICANON ECHO ECHOE ECHOK ECHOCTL ECHOKE IEXTEN
    // c_cc: INTR QUIT ERASE KILL EOF TIME MIN SWTC START STOP SUSP EOL REPRINT DISCARD WERASE LNEXT EOL2
    const cc = [17]u8{ 0x03, 0x1C, 0x7F, 0x15, 0x04, 0, 1, 0, 0x11, 0x13, 0x1A, 0, 0x12, 0x0F, 0x17, 0x16, 0 };
    @memcpy(t[17..34], &cc);
    _ = sys.ioctl(0, TCSETSF, @intFromPtr(&t));
}

fn word(t: *const [36]u8, off: usize) u32 {
    return @as(u32, t[off]) | (@as(u32, t[off + 1]) << 8) | (@as(u32, t[off + 2]) << 16) | (@as(u32, t[off + 3]) << 24);
}

fn setWord(t: *[36]u8, off: usize, v: u32) void {
    t[off] = @truncate(v);
    t[off + 1] = @truncate(v >> 8);
    t[off + 2] = @truncate(v >> 16);
    t[off + 3] = @truncate(v >> 24);
}

/// A serial line does not know the size of the terminal on its other end.
/// If no size is set, ask the terminal: move the cursor as far as it goes,
/// request its position (ESC [ 6 n), and set what comes back as the size.
/// A terminal that does not answer within a second leaves it unset.
fn measureTerminal() void {
    var ws: [4]u16 align(4) = .{ 0, 0, 0, 0 };
    if (sys.ioctl(1, TIOCGWINSZ, @intFromPtr(&ws)) != 0) return; // not a terminal
    if (ws[0] != 0 and ws[1] != 0) return;

    var saved: [36]u8 align(4) = undefined;
    if (sys.ioctl(0, TCGETS, @intFromPtr(&saved)) != 0) return;
    var quiet = saved;
    quiet[12] &= ~@as(u8, 0o2 | 0o10); // no ICANON, no ECHO
    quiet[17 + 6] = 0; // VMIN
    quiet[17 + 5] = 0; // VTIME
    if (sys.ioctl(0, TCSETSF, @intFromPtr(&quiet)) != 0) return;
    puts("\x1b7\x1b[999;999H\x1b[6n\x1b8");

    // The reply: ESC [ rows ; cols R
    var reply: [32]u8 = undefined;
    var n: usize = 0;
    const deadline = sys.monotonicMs() + 1000;
    while (n < reply.len and sys.monotonicMs() < deadline) {
        var pfd = [1]sys.PollFd{.{ .fd = 0, .events = sys.POLLIN, .revents = 0 }};
        if (sys.ppoll(&pfd, 1, 100) != 1) continue;
        const got = sys.read(0, reply[n..].ptr, reply.len - n);
        if (got <= 0) continue;
        n += @intCast(got);
        if (std.mem.indexOfScalar(u8, reply[0..n], 'R') != null) break;
    }
    _ = sys.ioctl(0, TCSETSF, @intFromPtr(&saved));

    const esc = std.mem.indexOf(u8, reply[0..n], "\x1b[") orelse return;
    var rows: u32 = 0;
    var cols: u32 = 0;
    var i = esc + 2;
    while (i < n and reply[i] >= '0' and reply[i] <= '9' and rows < 10000) : (i += 1) rows = rows * 10 + (reply[i] - '0');
    if (i >= n or reply[i] != ';') return;
    i += 1;
    while (i < n and reply[i] >= '0' and reply[i] <= '9' and cols < 10000) : (i += 1) cols = cols * 10 + (reply[i] - '0');
    if (i >= n or reply[i] != 'R') return;
    if (rows == 0 or cols == 0 or rows >= 10000 or cols >= 10000) return;
    ws = .{ @intCast(rows), @intCast(cols), 0, 0 };
    _ = sys.ioctl(0, TIOCSWINSZ, @intFromPtr(&ws));
}

/// Read a line from the terminal, which echoes and edits it (canonical
/// mode). Returns its length without the newline; the buffer is
/// NUL-terminated. A line too long for the buffer is cut to fit.
fn readLine(buf: []u8) usize {
    while (true) {
        const got = sys.read(0, buf.ptr, buf.len - 1);
        if (got <= 0) continue;
        var len: usize = @intCast(got);
        if (buf[len - 1] == '\n') {
            len -= 1;
        } else {
            // Drop the rest of the line.
            var rest: [64]u8 = undefined;
            while (true) {
                const r = sys.read(0, &rest, rest.len);
                if (r <= 0 or rest[@as(usize, @intCast(r)) - 1] == '\n') break;
            }
        }
        if (len > 0 and buf[len - 1] == '\r') len -= 1;
        buf[len] = 0;
        return len;
    }
}

// ---- Main login loop ----

export fn main() noreturn {
    while (true) {
        saneTerminal();
        puts("\nlogin: ");

        var username_buf: [64]u8 = undefined;
        const ulen = readLine(&username_buf);
        if (ulen == 0) continue;

        const username = username_buf[0..ulen];

        const entry = lookupUser(username);
        if (!entry.found) {
            puts("Login incorrect\n");
            continue;
        }

        // Set gid first (setgid may fail after dropping root via setuid)
        _ = sys.setgid(entry.gid);
        _ = sys.setuid(entry.uid);

        // Change to home directory
        var home_nul: [65]u8 = undefined;
        for (0..entry.home_len) |i| home_nul[i] = entry.home[i];
        home_nul[entry.home_len] = 0;
        _ = sys.chdir(&home_nul);

        // Welcome message
        puts("Welcome, ");
        puts(username);
        putchar('\n');
        measureTerminal();

        // exec the user's shell
        var shell_nul: [65]u8 = undefined;
        for (0..entry.shell_len) |i| shell_nul[i] = entry.shell[i];
        shell_nul[entry.shell_len] = 0;

        var argv_ptrs: [2]u64 = .{ @intFromPtr(&shell_nul), 0 };
        var envp_null: [1]u64 = .{0};
        _ = sys.execve(&shell_nul, @intFromPtr(&argv_ptrs), @intFromPtr(&envp_null));

        // If exec failed, print error and loop back
        puts("login: exec failed for ");
        puts(entry.shell[0..entry.shell_len]);
        putchar('\n');
    }
}
