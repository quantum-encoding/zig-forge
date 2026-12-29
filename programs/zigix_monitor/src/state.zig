//! What is shown: the sample of now, the one before, the last two minutes, and the page.

const std = @import("std");
const data = @import("zmonitor_data");
const tui = @import("zig_tui");
const Sample = data.sample.Sample;
const rank = data.rank;

pub const Page = enum { overview, cpus, memory, disks, network, programs, services, log };
pub const pages = std.enums.values(Page);

pub const State = struct {
    a: std.mem.Allocator,
    now: Sample,
    past: data.history.Past = .{},
    page: Page = .overview,
    by: rank.Column = .cpu,
    up: bool = true,
    /// The first program that is shown, and how many the page had room for.
    top: usize = 0,
    room: usize = 1,
    /// This program's own number.
    pid: ?u32 = null,

    pub fn init(a: std.mem.Allocator) State {
        return .{ .a = a, .now = .{ .arena = .init(a) } };
    }
    pub fn deinit(s: *State) void {
        s.now.arena.deinit();
        s.past.deinit(s.a);
    }

    /// Takes `next`, whatever comes of it.
    pub fn add(s: *State, next: Sample) error{OutOfMemory}!void {
        var x = next;
        errdefer x.arena.deinit();
        x.since(&s.now);
        try s.past.add(s.a, &x, &s.now);
        s.now.arena.deinit();
        s.now = x;
        s.sort();
    }

    pub fn hasResident(s: *const State) bool {
        return !rank.reservedOnly(s.now.list.items);
    }

    fn sort(s: *State) void {
        std.mem.sort(data.sample.Process, s.now.list.items, rank.Order{ .by = s.by, .up = s.up, .has_resident = s.hasResident() }, rank.Order.less);
    }

    fn sortBy(s: *State, c: rank.Column) void {
        s.up = if (s.by == c) !s.up else rank.mostFirst(c);
        s.by = c;
        s.sort();
    }

    fn column(s: *State, step: i32) void {
        const c = @as(i32, @backingInt(s.by)) + step;
        if (c >= 0 and c < std.enums.values(rank.Column).len) s.sortBy(@fromBackingInt(@intCast(c)));
    }

    fn turn(s: *State, step: i32) void {
        const c = @as(i32, @backingInt(s.page)) + step;
        if (c >= 0 and c < pages.len) s.page = pages[@intCast(c)];
    }

    fn scroll(s: *State, to: usize) void {
        s.top = @min(to, s.now.list.items.len -| s.room);
    }

    /// False: it was asked to end.
    pub fn key(s: *State, k: tui.KeyEvent) bool {
        const list = s.page == .programs;
        switch (k.key) {
            .char => |c| switch (c) {
                'q', 'Q' => return false,
                '1'...'8' => s.page = pages[c - '1'],
                ' ' => if (list) s.sortBy(s.by),
                else => {},
            },
            .special => |x| switch (x) {
                .escape => return false,
                .tab => s.page = pages[(@as(usize, @backingInt(s.page)) + 1) % pages.len],
                .backtab => s.page = pages[(@as(usize, @backingInt(s.page)) + pages.len - 1) % pages.len],
                .left => if (list) s.column(-1) else s.turn(-1),
                .right => if (list) s.column(1) else s.turn(1),
                .up => s.scroll(s.top -| 1),
                .down => s.scroll(s.top + 1),
                .page_up => s.scroll(s.top -| s.room),
                .page_down => s.scroll(s.top + s.room),
                .home => s.scroll(0),
                .end => s.scroll(s.now.list.items.len),
                else => {},
            },
        }
        return true;
    }

    /// What this program itself takes, in tenths of a percent of one CPU.
    pub fn own(s: *const State) ?u32 {
        for (s.now.list.items) |p| if (p.pid == s.pid) return p.share;
        return null;
    }
};
