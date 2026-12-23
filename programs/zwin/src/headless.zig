//! The backend without a screen: plays a script of events against a program, on a clock that
//! advances exactly 1/60 s a frame, and keeps or writes the frames. The same script gives the
//! same frames every time.

const std = @import("std");
const zr = @import("zraster");
const win = @import("window.zig");
const metal = @import("macos/metal.zig");
const objc = @import("macos/objc.zig");
const png = @import("png.zig");
const Event = @import("event.zig").Event;

pub const frame_ns: u64 = 1_000_000_000 / 60;

/// `event` is delivered just before frame `frame`.
pub const Step = struct { frame: u64, event: Event };

pub const Script = struct {
    frames: u64 = 1,
    /// In frame order.
    steps: []const Step = &.{},
    /// Screen pixels for each logical pixel: 2 is a Retina screen.
    scale: f32 = 1,
    /// What the clipboard holds at the start.
    clipboard: ?[]const u8 = null,
    /// What `Window.isDark` says.
    dark: bool = false,
    /// Where the last frame goes; with `every`, each `every`th frame goes to `NAME-0042.png`.
    png: ?[]const u8 = null,
    every: u64 = 0,
};

const State = struct {
    gpa: std.mem.Allocator,
    options: win.Options,
    scale: f32,
    render_scale: f32,
    wanted: bool = true,
    closed: bool = false,
    resized: bool = true,
    woken: std.atomic.Value(bool) = .init(false),
    clipboard: ?[]u8 = null,
    dark: bool = false,

    const vtable = win.Window.VTable{
        .requestFrame = requestFrame,
        .damage = damage,
        .close = close,
        .wake = wake,
        .setTitle = setTitle,
        .setCursor = setCursor,
        .setRenderScale = setRenderScale,
        .readClipboard = readClipboard,
        .writeClipboard = writeClipboard,
        .isDark = isDark,
    };

    fn cast(p: *anyopaque) *State {
        return @ptrCast(@alignCast(p));
    }
    fn requestFrame(p: *anyopaque) void {
        cast(p).wanted = true;
    }
    fn damage(_: *anyopaque, _: zr.Rect) void {}
    fn close(p: *anyopaque) void {
        cast(p).closed = true;
    }
    fn wake(p: *anyopaque) void {
        cast(p).woken.store(true, .release);
    }
    fn setTitle(_: *anyopaque, _: []const u8) void {}
    fn isDark(p: *anyopaque) bool {
        return cast(p).dark;
    }
    fn setCursor(_: *anyopaque, _: win.Cursor) void {}
    fn setRenderScale(p: *anyopaque, v: f32) void {
        const s = cast(p);
        if (s.render_scale == v) return;
        s.render_scale = v;
        s.resized = true;
        s.wanted = true;
    }
    fn readClipboard(p: *anyopaque, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        return if (cast(p).clipboard) |c| try gpa.dupe(u8, c) else null;
    }
    fn writeClipboard(p: *anyopaque, text: []const u8) void {
        const s = cast(p);
        const copy = s.gpa.dupe(u8, text) catch return;
        if (s.clipboard) |c| s.gpa.free(c);
        s.clipboard = copy;
    }
};

/// Play `script` and return the last frame drawn, which the caller frees with `deinit(gpa)`.
/// A frame the program did not ask for is not drawn, though its time passes.
pub fn run(gpa: std.mem.Allocator, options: win.Options, app: win.App, script: Script) !zr.Surface {
    var s = State{ .gpa = gpa, .options = options, .scale = script.scale, .render_scale = options.render_scale };
    s.dark = script.dark;
    if (script.clipboard) |c| s.clipboard = try gpa.dupe(u8, c);
    defer if (s.clipboard) |c| gpa.free(c);
    const w = win.Window{ .ptr = &s, .vtable = &State.vtable };

    var width: f32 = @floatFromInt(options.width);
    var height: f32 = @floatFromInt(options.height);
    var surface = try zr.Surface.init(gpa, 1, 1);
    errdefer surface.deinit(gpa);
    var device: ?metal.Device = null;
    if (options.graphics == .metal) device = try .init();
    defer if (device) |d| d.deinit();
    var texture: ?objc.Id = null;
    defer if (texture) |t| objc.release(t);

    try app.event(w, .{ .resize = .{ .width = width, .height = height, .scale = s.scale * s.render_scale } });
    var next: usize = 0;
    var i: u64 = 0;
    while (i < script.frames and !s.closed) : (i += 1) {
        while (next < script.steps.len and script.steps[next].frame <= i) : (next += 1) {
            var e = script.steps[next].event;
            switch (e) {
                .resize => |*r| {
                    width = r.width;
                    height = r.height;
                    s.scale = r.scale;
                    r.scale *= s.render_scale;
                    s.resized = true;
                    s.wanted = true;
                },
                else => {},
            }
            try app.event(w, e);
        }
        if (s.woken.swap(false, .acquire)) try app.event(w, .wake);
        if (s.closed) break;
        if (!s.wanted) continue;
        s.wanted = false;
        const fresh = s.resized;
        s.resized = false;
        const scale = s.scale * s.render_scale;
        const px = win.pixelSize(width, height, scale);
        if (fresh) {
            const sized = try zr.Surface.init(gpa, px.w, px.h);
            surface.deinit(gpa);
            surface = sized;
            if (device) |d| {
                const t = try d.texture(metal.pixel_format, px.w, px.h, true);
                if (texture) |old| objc.release(old);
                texture = t;
            }
        }
        var frame = win.Frame{ .surface = surface, .scale = scale, .time_ns = i * frame_ns, .index = i, .fresh = fresh };
        if (device) |d| {
            const pool = objc.Pool.begin();
            defer pool.end();
            const c = d.commands();
            frame.surface = .{ .pixels = &.{}, .width = px.w, .height = px.h, .stride = px.w };
            frame.metal = .{ .device = d, .commands = c, .texture = texture.?, .width = px.w, .height = px.h };
            try app.draw(w, frame);
            c.commit();
            try c.wait();
            metal.readPixels(texture.?, surface.pixels, px.w, px.h);
        } else try app.draw(w, frame);
        if (script.png) |path| if (script.every != 0 and i % script.every == 0) {
            const stem = if (std.mem.endsWith(u8, path, ".png")) path[0 .. path.len - 4] else path;
            const name = try std.fmt.allocPrint(gpa, "{s}-{d:0>4}.png", .{ stem, i });
            defer gpa.free(name);
            try png.write(gpa, name, surface);
        };
    }
    if (script.png) |path| if (script.every == 0) try png.write(gpa, path, surface);
    return surface;
}

const Probe = struct {
    log: std.ArrayList(u8) = .empty,
    draws: u32 = 0,
    last_ns: u64 = 0,
    keep: bool = false,

    pub fn event(p: *Probe, w: win.Window, e: Event) !void {
        const a = std.testing.allocator;
        try p.log.appendSlice(a, @tagName(e));
        try p.log.append(a, ' ');
        switch (e) {
            .key => |k| if (k.text.len != 0) {
                w.writeClipboard(k.text);
                w.requestFrame();
            } else w.wake(),
            .close => w.close(),
            else => {},
        }
    }
    pub fn draw(p: *Probe, w: win.Window, f: win.Frame) !void {
        p.draws += 1;
        p.last_ns = f.time_ns;
        if (f.fresh) for (f.surface.pixels) |v| try std.testing.expectEqual(@as(u32, 0), v);
        f.surface.set(0, 0, 0xff00_0000 | p.draws);
        if (p.keep) w.requestFrame();
    }
};

test "frames are drawn when asked for, events come first, and close ends it" {
    const t = std.testing;
    var p = Probe{};
    defer p.log.deinit(t.allocator);
    var s = try run(t.allocator, .{ .width = 8, .height = 6 }, .from(&p), .{ .frames = 100, .scale = 2, .steps = &.{
        .{ .frame = 3, .event = .typed("a") },
        .{ .frame = 5, .event = .press(0xff1b) },
        .{ .frame = 7, .event = .{ .resize = .{ .width = 5, .height = 4, .scale = 2 } } },
        .{ .frame = 9, .event = .close },
        .{ .frame = 9, .event = .leave },
    } });
    defer s.deinit(t.allocator);
    try t.expectEqualStrings("resize key key wake resize close leave ", p.log.items);
    // Frame 0, the one the text asked for, and the one after the resize.
    try t.expectEqual(@as(u32, 3), p.draws);
    try t.expectEqual(7 * frame_ns, p.last_ns);
    try t.expect(s.width == 10 and s.height == 8);
}

test "an animation draws every frame and the surface keeps its pixels" {
    const t = std.testing;
    var p = Probe{ .keep = true };
    defer p.log.deinit(t.allocator);
    var s = try run(t.allocator, .{ .width = 4, .height = 4, .render_scale = 0.5 }, .from(&p), .{ .frames = 12 });
    defer s.deinit(t.allocator);
    try t.expectEqual(@as(u32, 12), p.draws);
    try t.expect(s.width == 2 and s.height == 2);
    try t.expectEqual(@as(u32, 0xff00_000c), s.get(0, 0));
}
