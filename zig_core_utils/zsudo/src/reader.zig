//! One line from the terminal that nobody else gets a part of.
//!
//! Whoever has a terminal open can read from it, and that cannot always be seen: the file may be
//! in a socket, in an io_uring, or in a program in another container. But the kernel lets one
//! read at a time wait for a line, and that read has the terminal to itself until it returns
//! (n_tty's atomic_read_lock). So a process waits in one single read. That it is this one that
//! has the terminal shows in what the kernel is waiting in for it. Others that were first are
//! sent away by setting the line discipline to what it is, which ends every read that waits.
//!
//! The read ends early if somebody does the same to it, or changes the terminal's settings or
//! line discipline. It is not repeated, so that is noticed.

const std = @import("std");
const os = @import("os.zig");

/// The longest line the kernel keeps is one less.
const line_size = 4096;

const Shared = extern struct {
    /// From here on a read that ends is the last.
    armed: u32,
    done: u32,
    /// What the read returned; below 0 an error.
    result: i32,
    text: [line_size]u8,
};

pub const Reader = struct {
    shared: *align(std.heap.page_size_min) Shared,
    pid: i32 = 0,
    /// Readable once the process is gone.
    ended: os.fd_t = -1,
    /// Time slept through by the whole system, at most, when the read began.
    asleep: u64 = 0,

    pub fn init() os.Failed!Reader {
        // PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS
        const at = try os.call(.mmap, .{ 0, @as(usize, @sizeOf(Shared)), 3, 0x21, -1, 0 });
        const s: *align(std.heap.page_size_min) Shared = @ptrFromInt(at);
        _ = os.call(.mlock, .{ at, @as(usize, @sizeOf(Shared)) }) catch {};
        return .{ .shared = s };
    }

    /// End the process and wipe the line.
    pub fn stop(r: *Reader) void {
        if (r.pid != 0) {
            os.kill(r.pid, 9);
            var status: i32 = 0;
            _ = os.call(.wait4, .{ r.pid, &status, 0, 0 }) catch {};
            os.close(r.ended);
        }
        r.pid = 0;
        r.ended = -1;
        std.crypto.secureZero(u8, std.mem.asBytes(r.shared));
    }

    /// Begin the read. False: others kept getting ahead of it. `fd`: the terminal.
    pub fn start(r: *Reader, fd: os.fd_t) os.Failed!bool {
        var discipline: i32 = undefined;
        // TIOCGETD
        _ = try os.ioctl(fd, 0x5424, &discipline);
        if (discipline != 0) return error.Failed;
        const before = try os.clock(1);
        r.asleep = try os.sinceBoot() -| before;
        const end = try os.sinceBoot() + patience;
        while (try os.sinceBoot() < end) {
            if (r.pid == 0) try r.begin();
            for (0..4) |_| {
                switch (r.place()) {
                    .has_it => {
                        @atomicStore(u32, &r.shared.armed, 1, .seq_cst);
                        // It has it still, and now it will not read a second time.
                        if (r.place() == .has_it) return true;
                    },
                    .waits => break,
                    .unknown => {},
                }
                os.sleep(500 * std.time.ns_per_us);
            }
            if (@atomicLoad(u32, &r.shared.armed, .seq_cst) != 0 or @atomicLoad(u32, &r.shared.done, .seq_cst) != 0) {
                const e = r.result();
                if (e != null and e.? != -@as(i32, @intFromEnum(os.E.AGAIN))) return false;
                r.stop();
                continue;
            }
            // TIOCSETD
            _ = os.ioctl(fd, 0x5423, &discipline) catch {};
        }
        return false;
    }

    const patience: u64 = 2 * std.time.ns_per_s;

    fn begin(r: *Reader) os.Failed!void {
        var pair: [2]os.fd_t = undefined;
        _ = try os.call(.pipe2, .{ &pair, os.O.CLOEXEC });
        const parent = std.os.linux.getpid();
        r.pid = os.fork() catch |e| {
            os.close(pair[0]);
            os.close(pair[1]);
            return e;
        };
        if (r.pid == 0) {
            os.close(pair[0]);
            run(r.shared, parent);
        }
        os.close(pair[1]);
        r.ended = pair[0];
    }

    /// The process that reads. Every signal is blocked, so only an end can interrupt it.
    fn run(s: *Shared, parent: i32) noreturn {
        // PR_SET_PDEATHSIG
        _ = os.call(.prctl, .{ 1, 9, 0, 0, 0 }) catch os.exit(1);
        if ((os.call(.getppid, .{}) catch 0) != parent) os.exit(1);
        // Opened here: one that is shared can be made not to wait by whoever shares it.
        const fd = os.openAt(os.cwd, "/dev/tty", os.O.RDWR | os.O.NOCTTY, 0) catch os.exit(1);
        // SCHED_FIFO: ahead of others that want the terminal too.
        const first: i32 = 1;
        _ = os.call(.sched_setscheduler, .{ 0, 1, &first }) catch {};
        while (true) {
            const n: i32 = if (os.read(fd, &s.text)) |got| @intCast(got) else |_| -@as(i32, @intFromEnum(os.last));
            if (@atomicLoad(u32, &s.armed, .seq_cst) == 0) {
                if (n == -@as(i32, @intFromEnum(os.E.AGAIN))) continue;
                // Typed before it was asked for.
                if (n > 0) {
                    std.crypto.secureZero(u8, &s.text);
                    continue;
                }
            }
            s.result = n;
            @atomicStore(u32, &s.done, 1, .seq_cst);
            os.exit(0);
        }
    }

    const Place = enum { has_it, waits, unknown };

    fn place(r: *const Reader) Place {
        var p: [40]u8 = undefined;
        var b: [64]u8 = undefined;
        const fd = os.openAt(os.cwd, std.fmt.bufPrintSentinel(&p, "/proc/{d}/wchan", .{r.pid}, 0) catch unreachable, os.O.RDONLY, 0) catch return .unknown; // zig-lens-ignore: CATCH-UNREACHABLE the buffer holds the longest value
        defer os.close(fd);
        const name = b[0 .. os.read(fd, &b) catch return .unknown];
        if (std.mem.eql(u8, name, "wait_woken")) return .has_it;
        // It runs, or the kernel does not tell.
        return if (name.len == 0 or std.mem.eql(u8, name, "0")) .unknown else .waits;
    }

    /// Whether the read has lost the terminal without having ended.
    pub fn lost(r: *const Reader) bool {
        return r.result() == null and r.place() == .waits and r.result() == null;
    }

    /// Whether the system slept meanwhile. The kernel begins the read anew then, unseen.
    pub fn slept(r: *const Reader) bool {
        const boot = os.sinceBoot() catch return true;
        const running = os.clock(1) catch return true;
        return boot -| running > r.asleep + std.time.ns_per_ms;
    }

    /// What the read returned, once it has ended.
    pub fn result(r: *const Reader) ?i32 {
        return if (@atomicLoad(u32, &r.shared.done, .seq_cst) != 0) r.shared.result else null;
    }

    pub fn text(r: *const Reader) []const u8 {
        return r.shared.text[0..@intCast(@max(0, r.result() orelse 0))];
    }
};
