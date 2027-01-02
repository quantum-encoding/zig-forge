//! A compositor on the memory backend with in-memory clients and descriptors: what the rule
//! tests drive. The fake platform counts every descriptor and mapping, and `deinit` fails the
//! test if zcomp leaked or double-closed one.

const std = @import("std");
const zcomp = @import("zcomp");
const zwp = @import("zwp");
const zr = @import("zraster");
const zcomp_client = @import("zcomp_client");
const zui = @import("zui");
const p = zwp.protocol;
const testing = std.testing;

pub const alloc = testing.allocator;
pub const uid: u32 = 1000;
pub const ms = std.time.ns_per_ms;

pub const Platform = struct {
    files: std.ArrayList(*File) = .empty,
    /// fds.items[i] is descriptor `first_fd + i`.
    fds: std.ArrayList(Desc) = .empty,
    maps: usize = 0,
    errors: usize = 0,
    fail_map: bool = false,

    const first_fd = 100;
    const Desc = struct { file: *File, open: bool = true };

    pub const File = struct {
        bytes: []align(4096) u8,
        size: u64,
        sealed: bool = true,
        memfd: bool = true,

        pub fn pixels(f: *File) []zr.Pixel {
            return @ptrCast(f.bytes);
        }
    };

    pub fn file(f: *Platform, size: u64) !*File {
        const x = try alloc.create(File);
        const len: usize = @intCast(std.mem.alignForward(u64, @min(size, 64 << 20), 4096));
        x.* = .{ .bytes = try alloc.alignedAlloc(u8, .fromByteUnits(4096), len), .size = size };
        @memset(x.bytes, 0);
        try f.files.append(alloc, x);
        return x;
    }

    /// A new descriptor for `x`, as SCM_RIGHTS makes in the receiver.
    pub fn fdFor(f: *Platform, x: *File) !zwp.Fd {
        try f.fds.append(alloc, .{ .file = x });
        return @intCast(first_fd + f.fds.items.len - 1);
    }

    fn desc(f: *Platform, fd: zwp.Fd) ?*Desc {
        if (fd < first_fd or fd - first_fd >= f.fds.items.len) return null;
        const d = &f.fds.items[@intCast(fd - first_fd)];
        return if (d.open) d else null;
    }

    pub fn openFds(f: *const Platform) usize {
        var n: usize = 0;
        for (f.fds.items) |d| n += @intFromBool(d.open);
        return n;
    }

    pub fn deinit(f: *Platform) !void {
        const leaked = f.openFds();
        for (f.files.items) |x| {
            alloc.free(x.bytes);
            alloc.destroy(x);
        }
        f.files.deinit(alloc);
        f.fds.deinit(alloc);
        try testing.expectEqual(@as(usize, 0), leaked);
        try testing.expectEqual(@as(usize, 0), f.maps);
        try testing.expectEqual(@as(usize, 0), f.errors);
    }

    pub fn platform(f: *Platform) zcomp.Platform {
        return .{ .ptr = f, .vtable = &.{ .inspect = inspect, .map = map, .unmap = unmap, .close = close } };
    }
    fn cast(ptr: *anyopaque) *Platform {
        return @ptrCast(@alignCast(ptr));
    }
    fn inspect(ptr: *anyopaque, fd: zwp.Fd) error{NotMemfd}!zcomp.platform.MemfdInfo {
        const f = cast(ptr);
        const d = f.desc(fd) orelse {
            f.errors += 1;
            return error.NotMemfd;
        };
        if (!d.file.memfd) return error.NotMemfd;
        return .{ .size = d.file.size, .shrink_sealed = d.file.sealed };
    }
    fn map(ptr: *anyopaque, fd: zwp.Fd, offset: u64, len: usize) error{MapFailed}!zcomp.platform.Mapping {
        const f = cast(ptr);
        const d = f.desc(fd) orelse {
            f.errors += 1;
            return error.MapFailed;
        };
        // What the kernel would refuse, or fault on later.
        if (offset % 4096 != 0 or offset + len > std.mem.alignForward(u64, d.file.size, 4096)) {
            f.errors += 1;
            return error.MapFailed;
        }
        if (f.fail_map) return error.MapFailed;
        f.maps += 1;
        return @alignCast(d.file.bytes[@intCast(offset)..][0..len]);
    }
    fn unmap(ptr: *anyopaque, _: zcomp.platform.Mapping) void {
        cast(ptr).maps -= 1;
    }
    fn close(ptr: *anyopaque, fd: zwp.Fd) void {
        const f = cast(ptr);
        if (f.desc(fd)) |d| d.open = false else f.errors += 1;
    }
};

/// A client that says exactly what it is told to, right or wrong.
pub const Peer = struct {
    world: *World,
    pair: zwp.FakePair,
    /// Gone from the compositor.
    closed: bool = false,
    client: ?*zcomp.Client = null,
    serial: u32 = 0,
    log: std.ArrayList(Entry) = .empty,
    scratch: zwp.Scratch = .{},
    /// The last buffer id `ackCommit` used.
    spare: u32 = 1000,
    /// Buffers it drew into, by id.
    files: std.AutoHashMapUnmanaged(u32, *Platform.File) = .empty,

    pub const Entry = struct { op: zwp.EventOp, object: u32, bytes: []u8, fd: ?zwp.Fd };

    pub fn send(c: *Peer, object: u32, req: zwp.Request) !void {
        try c.sendFd(object, req, &.{});
    }

    pub fn sendFd(c: *Peer, object: u32, req: zwp.Request, fds: []const zwp.Fd) !void {
        var buf: [zwp.wire.max_message_size]u8 = undefined;
        c.serial += 1;
        const bytes = try zwp.encodeRequest(&buf, object, c.serial, req);
        try c.raw(bytes, fds);
    }

    pub fn raw(c: *Peer, bytes: []const u8, fds: []const zwp.Fd) !void {
        try c.pair.transport(0).send(bytes, fds);
        if (c.client) |cl| if (!c.closed) c.world.comp.clientReadable(cl, c.world.now);
        try c.world.settle();
    }

    pub fn hello(c: *Peer) !void {
        try c.send(0, .{ .hello = .{ .protocol_version = p.version_max, .client_name = "peer" } });
    }

    pub fn count(c: *const Peer, op: zwp.EventOp) usize {
        var n: usize = 0;
        for (c.log.items) |e| n += @intFromBool(e.op == op);
        return n;
    }

    pub fn last(c: *Peer, comptime op: zwp.EventOp) !@FieldType(zwp.Event, @tagName(op)) {
        var i = c.log.items.len;
        while (i > 0) {
            i -= 1;
            const e = c.log.items[i];
            if (e.op != op) continue;
            const d = try zwp.decodeEvent(e.bytes, p.eventFds(op), &c.scratch);
            return @field(d.body, @tagName(op));
        }
        return error.NoSuchEvent;
    }

    pub fn clear(c: *Peer) void {
        for (c.log.items) |e| alloc.free(e.bytes);
        c.log.clearRetainingCapacity();
    }

    /// The code zcomp gave before it hung up.
    pub fn refusal(c: *Peer) !zwp.errors.ErrorCode {
        try testing.expect(c.closed);
        return @enumFromInt((try c.last(.protocol_error)).code);
    }

    pub fn createBuffer(c: *Peer, id: u32, w: u32, h: u32, format: zwp.Format) !*Platform.File {
        const f = try c.world.plat.file(@as(u64, w) * h * 4);
        try c.files.put(alloc, id, f);
        try c.sendBuffer(.{ .new_id = id, .format = format, .offset = 0, .width = w, .height = h, .stride = w * 4 }, f);
        return f;
    }

    pub fn sendBuffer(c: *Peer, m: p.BufferCreate, f: *Platform.File) !void {
        try c.sendFd(0, .{ .buffer_create = m }, &.{try c.world.plat.fdFor(f)});
    }

    pub fn ack(c: *Peer, id: u32) !void {
        var i = c.log.items.len;
        while (i > 0) {
            i -= 1;
            const e = c.log.items[i];
            if (e.op != .configure or e.object != id) continue;
            const d = try zwp.decodeEvent(e.bytes, 0, &c.scratch);
            return c.send(id, .{ .ack_configure = .{ .serial = d.body.configure.serial } });
        }
        return error.NoSuchEvent;
    }

    pub fn show(c: *Peer, id: u32, buffer: u32, r: p.Rect) !void {
        try c.send(id, .{ .attach = .{ .buffer = buffer } });
        try c.send(id, .{ .damage = .{ .rects = &.{r} } });
        try c.send(id, .commit);
    }

    /// Window `id` with one solid opaque buffer (`id + 100`), on screen.
    pub fn window(c: *Peer, id: u32, w: u32, h: u32, color: zr.Pixel) !*zcomp.compositor.Window {
        try c.send(0, .{ .window_create = .{ .new_id = id } });
        const f = try c.createBuffer(id + 100, w, h, .xrgb8888);
        @memset(f.pixels(), color);
        try c.ack(id);
        try c.show(id, id + 100, .{ .x = 0, .y = 0, .width = @intCast(w), .height = @intCast(h) });
        return c.win(id);
    }

    /// Acknowledge the window's last configure and commit a new red buffer of this size.
    pub fn ackCommit(c: *Peer, id: u32, w: u32, h: u32) !void {
        c.spare += 1;
        const f = try c.createBuffer(c.spare, w, h, .xrgb8888);
        @memset(f.pixels(), zr.color.rgb(0xff0000));
        try c.ack(id);
        try c.show(id, c.spare, .{ .x = 0, .y = 0, .width = @intCast(w), .height = @intCast(h) });
    }

    /// Answer the configure that ends a resize drag, if one is waiting, as it stands.
    pub fn finishResize(c: *Peer, id: u32) !void {
        if (c.win(id).sent == null) return;
        try c.ack(id);
        try c.send(id, .commit);
    }

    pub fn win(c: *Peer, id: u32) *zcomp.compositor.Window {
        return c.client.?.windows.get(id).?;
    }
};

pub const Setup = struct {
    w: u32 = 640,
    h: u32 = 480,
    scale: u16 = 1,
    limits: zcomp.Limits = .{},
    /// In place of the memory backend, which then only gives `point` the output's size.
    backend: ?zcomp.Backend = null,
    kiosk: bool = false,
    /// By its name. Without one the grey theme, whose sizes the rules' tests count with.
    theme: []const u8 = "",
    /// One colour in place of the theme's light, for pictures that are small to keep.
    plain: bool = false,
    mark: zcomp.compositor.Options.Show = .none,
};

/// `theme` with the ground that there is without memory for the light.
pub fn plain(theme: zcomp.Theme) zcomp.Theme {
    var t = theme;
    for ([_]*zcomp.Theme.Background{ &t.background, &t.login }) |b| {
        b.colors[0] = b.colors[b.n / 2];
        b.n = 1;
    }
    return t;
}

/// A program using the client library, over the same in-memory socket.
pub const Program = struct {
    plat: *Platform,
    pair: zwp.FakePair,
    app: zcomp_client.App,
    client: *zcomp.Client,
    /// The program's own wish to end; then it exits, and the kernel closes its connection.
    quit: *const bool,
    exited: bool = false,
    gone: bool = false,
    /// What the program does after each `App.turn`; true: there is more to do.
    after: ?After = null,

    pub const After = struct { ctx: *anyopaque, f: *const fn (*anyopaque, *zcomp_client.App) zcomp_client.Error!bool };

    /// Sending a descriptor gives the receiver one of its own, as SCM_RIGHTS does.
    fn transport(g: *Program) zwp.Transport {
        return .{ .ptr = g, .vtable = &.{ .send = send, .recv = recv } };
    }
    fn send(ptr: *anyopaque, bytes: []const u8, fds: []const zwp.Fd) zwp.transport.SendError!void {
        const g: *Program = @ptrCast(@alignCast(ptr));
        var dup: [4]zwp.Fd = undefined;
        for (fds, 0..) |fd, i| dup[i] = g.plat.fdFor(g.plat.desc(fd).?.file) catch return error.OutOfMemory;
        return g.pair.transport(0).send(bytes, dup[0..fds.len]);
    }
    fn recv(ptr: *anyopaque, buf: []u8, fds: []zwp.Fd) zwp.transport.RecvError!zwp.transport.Received {
        const g: *Program = @ptrCast(@alignCast(ptr));
        const r = try g.pair.transport(0).recv(buf, fds);
        // The number is still zcomp's own copy, which it may have closed since.
        for (fds[0..r.fd_count]) |*fd| if (fd.* >= Platform.first_fd and fd.* - Platform.first_fd < g.plat.fds.items.len) {
            fd.* = g.plat.fdFor(g.plat.fds.items[@intCast(fd.* - Platform.first_fd)].file) catch @panic("out of memory");
        };
        return r;
    }

    fn shm(plat: *Platform) zcomp_client.Shm {
        return .{ .ptr = plat, .vtable = &.{ .create = create, .closeFd = Platform.close, .unmap = unmap, .open = open } };
    }
    fn create(ptr: *anyopaque, len: usize) error{OutOfMemory}!zcomp_client.Memory {
        const f: *Platform = @ptrCast(@alignCast(ptr));
        const x = f.file(len) catch return error.OutOfMemory;
        return .{ .fd = f.fdFor(x) catch return error.OutOfMemory, .bytes = x.bytes };
    }
    fn open(ptr: *anyopaque, fd: zwp.Fd, len: usize) ?[]align(4096) u8 {
        const f: *Platform = @ptrCast(@alignCast(ptr));
        const x = (f.desc(fd) orelse return null).file;
        return if (x.sealed and x.size == len) x.bytes else null;
    }
    fn unmap(_: *anyopaque, _: []align(4096) u8) void {}
};

pub const World = struct {
    mem: zcomp.backend.Memory,
    plat: Platform = .{},
    comp: zcomp.Compositor,
    now: u64 = std.time.ns_per_s,
    peers: std.ArrayList(*Peer) = .empty,
    programs: std.ArrayList(*Program) = .empty,

    /// `w` stays where it is.
    pub fn init(w: *World, s: Setup) !void {
        w.* = .{ .mem = try zcomp.backend.Memory.init(alloc, s.w, s.h), .comp = undefined };
        var theme = if (zui.theme.named(s.theme)) |t| try zcomp.Theme.of(alloc, t) else try zcomp.Theme.zinc(alloc);
        if (s.plain) theme = plain(theme);
        theme.scale = s.scale;
        w.comp = try zcomp.Compositor.init(alloc, w.plat.platform(), s.backend orelse w.mem.backend(), .{ .session_uid = uid, .theme = theme, .theme_name = s.theme, .limits = s.limits, .kiosk = s.kiosk, .mark = s.mark });
    }

    pub fn deinit(w: *World) void {
        w.comp.deinit();
        for (w.peers.items) |c| {
            c.clear();
            // What zcomp never received is the socket's to close. What zcomp sent was duplicated
            // by the kernel: the number here is still zcomp's own copy, which it must close.
            for (c.pair.ends[1].inbox.items) |d| for (d.fds[0..d.fd_count]) |fd| Platform.close(&w.plat, fd);
            c.log.deinit(alloc);
            c.files.deinit(alloc);
            c.pair.deinit();
            alloc.destroy(c);
        }
        w.peers.deinit(alloc);
        for (w.programs.items) |g| {
            g.app.deinit();
            g.pair.deinit();
            alloc.destroy(g);
        }
        w.programs.deinit(alloc);
        w.mem.deinit();
        w.plat.deinit() catch @panic("zcomp leaked or misused a descriptor or a mapping");
    }

    /// A connection that has said nothing.
    pub fn connect(w: *World) !*Peer {
        const c = try alloc.create(Peer);
        c.* = .{ .world = w, .pair = undefined };
        c.pair.init(alloc);
        try w.peers.append(alloc, c);
        c.client = try w.comp.addClient(c.pair.transport(1), w.peers.items.len - 1, uid, w.now);
        return c;
    }

    /// A connection that is the panel's and has said nothing.
    pub fn panelPeer(w: *World) !*Peer {
        const c = try alloc.create(Peer);
        c.* = .{ .world = w, .pair = undefined };
        errdefer alloc.destroy(c);
        c.pair.init(alloc);
        c.client = try w.comp.addPanel(c.pair.transport(1), w.peers.items.len, w.now);
        try w.peers.append(alloc, c);
        return c;
    }

    pub fn peer(w: *World) !*Peer {
        const c = try w.connect();
        try c.hello();
        return c;
    }

    /// Start a program with a window; it runs until it has nothing to do.
    pub fn launch(w: *World, ui: *@import("zui").Ui, opts: zcomp_client.Options, quit: *const bool) !*Program {
        return w.launchWith(ui, opts, quit, null);
    }

    const first_pid = 5000;

    /// The process the next program will be.
    pub fn nextPid(w: *const World) u32 {
        return @intCast(first_pid + w.programs.items.len);
    }

    pub fn launchWith(w: *World, ui: *@import("zui").Ui, opts: zcomp_client.Options, quit: *const bool, after: ?Program.After) !*Program {
        const g = try alloc.create(Program);
        g.* = .{ .plat = &w.plat, .pair = undefined, .app = undefined, .client = undefined, .quit = quit };
        g.pair.init(alloc);
        g.app = try zcomp_client.App.init(alloc, g.transport(), Program.shm(&w.plat), ui, opts);
        const cookie = 1000 + w.programs.items.len;
        g.client = if (opts.panel) try w.comp.addPanel(g.pair.transport(1), cookie, w.now) else try w.comp.addClient(g.pair.transport(1), cookie, uid, w.now);
        g.client.pid = @intCast(first_pid + w.programs.items.len);
        g.after = after;
        try w.programs.append(alloc, g);
        try w.run();
        return g;
    }

    /// Let programs and compositor talk until neither has more to say.
    pub fn run(w: *World) !void {
        var quiet: usize = 0;
        for (0..1000) |_| {
            const before = .{ w.comp.frames, w.comp.serial };
            var messages: usize = 0;
            for (w.programs.items) |g| {
                if (g.gone) continue;
                if (!g.exited) {
                    try g.app.turn();
                    if (g.after) |a| messages += @intFromBool(try a.f(a.ctx, &g.app));
                }
                if (!g.exited and g.quit.*) {
                    g.exited = true;
                    g.pair.close(0);
                    messages += 1;
                }
                messages += g.pair.ends[1].inbox.items.len;
                w.comp.clientReadable(g.client, w.now);
            }
            try w.step();
            const same = messages == 0 and before[0] == w.comp.frames and before[1] == w.comp.serial;
            quiet = if (same) quiet + 1 else 0;
            if (quiet == 3) return;
        }
        return error.NeverIdle;
    }

    /// Close what zcomp closed and collect what it sent.
    pub fn settle(w: *World) !void {
        while (w.comp.popClosed()) |cookie| {
            if (cookie >= 1000) {
                const g = w.programs.items[cookie - 1000];
                if (!g.exited) return error.ProgramRefused;
                g.gone = true;
                continue;
            }
            w.peers.items[cookie].closed = true;
            w.peers.items[cookie].pair.close(1);
        }
        for (w.peers.items) |c| {
            while (true) {
                var buf: [zwp.wire.max_message_size]u8 = undefined;
                var fds: [4]zwp.Fd = undefined;
                const r = c.pair.transport(0).recv(&buf, &fds) catch break;
                // Everything zcomp sends must decode.
                const d = try zwp.decodeEvent(buf[0..r.len], r.fd_count, &c.scratch);
                try c.log.append(alloc, .{ .op = d.body, .object = d.header.object_id, .bytes = try alloc.dupe(u8, buf[0..r.len]), .fd = if (r.fd_count > 0) fds[0] else null });
            }
        }
    }

    /// One wake-up, a frame's time later, its flip completed.
    pub fn step(w: *World) !void {
        w.now += 20 * ms;
        w.comp.tick(w.now);
        w.comp.flipDone(w.now);
        try w.settle();
    }

    pub fn clearLogs(w: *World) void {
        for (w.peers.items) |c| c.clear();
    }

    pub fn input(w: *World, e: zcomp.input.Event) !void {
        w.comp.input(e, w.now);
        try w.settle();
    }

    /// The pointer to the middle of output pixel (x, y).
    pub fn point(w: *World, x: i32, y: i32) !void {
        const s = w.mem.scanout.buffers[0];
        const fx = ((@as(u64, @intCast(x)) * 2 + 1) << 15) / s.width;
        const fy = ((@as(u64, @intCast(y)) * 2 + 1) << 15) / s.height;
        try w.input(.{ .motion_abs = .{ .x = @intCast(fx), .y = @intCast(fy) } });
    }

    pub fn key(w: *World, code: u16, pressed: bool) !void {
        try w.input(.{ .key = .{ .code = code, .pressed = pressed } });
    }

    pub fn tap(w: *World, code: u16) !void {
        try w.key(code, true);
        try w.key(code, false);
    }

    pub fn click(w: *World, x: i32, y: i32) !void {
        try w.point(x, y);
        try w.tap(zcomp.input.btn_left);
    }

    /// The shown frame is every pixel composed from scratch.
    pub fn expectWhole(w: *World) !void {
        const f = w.mem.scanout.front();
        var full = try zr.Surface.init(alloc, f.width, f.height);
        defer full.deinit(alloc);
        w.comp.paintReference(full);
        if (f.eql(full)) return;
        for (0..f.height) |y| for (0..f.width) |x| if (f.get(@intCast(x), @intCast(y)) != full.get(@intCast(x), @intCast(y))) {
            std.debug.print("first stale pixel ({d},{d}): shown {x}, should be {x}\n", .{ x, y, f.get(@intCast(x), @intCast(y)), full.get(@intCast(x), @intCast(y)) });
            return error.StalePixels;
        };
    }
};
