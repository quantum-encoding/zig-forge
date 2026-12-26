//! Input on its way into a terminal. A program reads what is typed when it
//! gets to it; until then the kernel takes little, and whoever types more
//! would have to wait. Here the input waits instead.
//!
//! The owner gives it bytes with `push` and calls `tend` from its loop. It
//! never waits itself.

const std = @import("std");
const sys = @import("sys.zig");

/// Bracketed paste (DEC 2004).
pub const PASTE_START = "\x1b[200~";
pub const PASTE_END = "\x1b[201~";

/// Input that may wait for one terminal: two messages of the largest size.
const CAP: usize = 16 << 20;
/// Input a program does not begin to read by then is given up, as `Pty.write`
/// does: typed at last much later, it could go to another program.
pub const PATIENCE_NS: u64 = 250 * std.time.ns_per_ms;
const FLAP_NS: u64 = 5 * std.time.ns_per_ms;

var last_id: std.atomic.Value(u64) = .init(0);

pub const InputQueue = struct {
    /// What the terminal has not taken yet, from `off`.
    bytes: std.ArrayList(u8) = .empty,
    off: usize = 0,
    /// Bytes ever given to `push`, and how many of them wait no more.
    given: u64 = 0,
    taken: u64 = 0,
    /// When the terminal last took some.
    moved_ns: u64 = 0,
    /// poll says there is room, a write says there is none (macOS): then poll
    /// is no help, and the queue is tried every `FLAP_NS`.
    flaps: bool = false,
    /// See `ident`.
    id: u64 = 0,

    pub fn deinit(self: *InputQueue, alloc: std.mem.Allocator) void {
        self.bytes.deinit(alloc);
        self.* = undefined;
    }

    /// A number no other queue of this process has or had.
    pub fn ident(self: *InputQueue) u64 {
        if (self.id == 0) self.id = last_id.fetchAdd(1, .monotonic) + 1;
        return self.id;
    }

    pub fn owed(self: *const InputQueue) usize {
        return self.bytes.items.len - self.off;
    }

    /// Whether poll can tell when to come back.
    pub fn wantsPoll(self: *const InputQueue) bool {
        return self.owed() > 0 and !self.flaps;
    }

    /// Give the terminal behind `fd` these bytes, behind what still waits.
    /// False if they cannot be typed at all.
    pub fn push(self: *InputQueue, alloc: std.mem.Allocator, fd: sys.fd_t, bytes: []const u8) bool {
        var rest = bytes;
        if (self.owed() == 0) {
            const n = writeNow(fd, rest) orelse return false;
            self.given += n;
            self.taken += n;
            self.moved_ns = sys.monotonicNs();
            rest = rest[n..];
        }
        if (rest.len == 0) return true;
        if (self.owed() + rest.len > CAP) return false;
        self.bytes.appendSlice(alloc, rest) catch return false;
        self.given += rest.len;
        return true;
    }

    /// Whether something small can be written past the queue.
    pub fn canPass(self: *const InputQueue, fd: sys.fd_t) bool {
        if (self.owed() > 0) return false;
        var pfd = [1]sys.pollfd{.{ .fd = fd, .events = sys.POLL.OUT, .revents = 0 }};
        return (sys.poll(&pfd, 0) catch 0) > 0 and pfd[0].revents & sys.POLL.OUT != 0;
    }

    pub const State = union(enum) {
        /// Nothing waits.
        empty,
        /// Come back in so many ns, or when poll says so.
        waiting: u64,
        /// The program does not read. `drop` what waits.
        lost,
    };

    /// Hand over what there is room for now.
    pub fn tend(self: *InputQueue, fd: sys.fd_t, now: u64) State {
        if (self.owed() == 0) return .empty;
        const n = writeNow(fd, self.bytes.items[self.off..]) orelse return .lost;
        self.off += n;
        self.taken += n;
        if (n > 0) self.moved_ns = now;
        self.flaps = n == 0;
        if (self.owed() == 0) {
            self.bytes.clearRetainingCapacity();
            self.off = 0;
            return .empty;
        }
        const still = now -| self.moved_ns;
        if (still < PATIENCE_NS) return .{ .waiting = if (self.flaps) FLAP_NS else PATIENCE_NS - still };
        // The end of a paste alone waits for as long as it takes.
        if (self.owed() > PASTE_END.len) return .lost;
        return .{ .waiting = 100 * std.time.ns_per_ms };
    }

    /// Give up what waits. A bracketed paste that has begun is still ended, or
    /// the application would take all that is typed later for pasted text.
    pub fn drop(self: *InputQueue, alloc: std.mem.Allocator) void {
        const rest = self.bytes.items[self.off..];
        const end = std.mem.indexOf(u8, rest, PASTE_END);
        const begun = if (end) |e|
            std.mem.indexOf(u8, rest[0..e], PASTE_START) == null
        else
            rest.len < PASTE_END.len and std.mem.endsWith(u8, PASTE_END, rest);
        const tail = if (!begun) "" else if (end == null) PASTE_END[PASTE_END.len - rest.len ..] else PASTE_END;
        self.clear();
        if (tail.len > 0) {
            self.bytes.appendSlice(alloc, tail) catch return;
            self.given += tail.len;
        }
    }

    /// Take out one byte, the one that was given as number `at` (from 0),
    /// unless the terminal has it already.
    pub fn takeOut(self: *InputQueue, at: u64) void {
        if (at < self.taken) return;
        _ = self.bytes.orderedRemove(self.off + @as(usize, @intCast(at - self.taken)));
        self.taken += 1;
    }

    /// Give up all of it.
    pub fn clear(self: *InputQueue) void {
        self.taken = self.given;
        self.bytes.clearRetainingCapacity();
        self.off = 0;
    }
};

/// Write what a terminal takes at once. Null when it takes nothing ever.
fn writeNow(fd: sys.fd_t, bytes: []const u8) ?usize {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = sys.write(fd, bytes.ptr + off, bytes.len - off);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n < 0 and sys.errno(n) == .INTR) continue;
        if (n == 0 or sys.errno(n) == .AGAIN) break;
        return null;
    }
    return off;
}

test "input that is given up still ends a paste that has begun, and only that" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { waiting: []const u8, off: usize, left: []const u8 }{
        .{ .waiting = "plain keys", .off = 3, .left = "" },
        .{ .waiting = PASTE_START ++ "text" ++ PASTE_END, .off = 0, .left = "" },
        .{ .waiting = PASTE_START ++ "text" ++ PASTE_END, .off = 8, .left = PASTE_END },
        .{ .waiting = "xt" ++ PASTE_END ++ "keys" ++ PASTE_START ++ "more" ++ PASTE_END, .off = 0, .left = PASTE_END },
        // The end itself is half written.
        .{ .waiting = "t" ++ PASTE_END, .off = 4, .left = PASTE_END[3..] },
    };
    for (cases) |x| {
        var q: InputQueue = .{ .off = x.off, .given = 100, .taken = 100 };
        defer q.deinit(alloc);
        try q.bytes.appendSlice(alloc, x.waiting);
        q.taken -= q.owed();
        q.drop(alloc);
        try std.testing.expectEqualStrings(x.left, q.bytes.items[q.off..]);
        try std.testing.expectEqual(q.given - x.left.len, q.taken);
    }
}
