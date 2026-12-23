//! The macOS window: AppKit through the Objective-C runtime. Frames are drawn when the
//! display's link fires and only if one was asked for; while the user drags an edge, each new
//! size is drawn before AppKit shows it. A CPU frame is copied, only where it changed, into one
//! of three IOSurfaces the window server reads directly.

const std = @import("std");
const zr = @import("zraster");
const objc = @import("objc.zig");
const cg = @import("cg.zig");
const metal = @import("metal.zig");
const win = @import("../window.zig");
const ev = @import("../event.zig");
const Event = ev.Event;
const sym = ev.sym;
const Id = objc.Id;
const Sel = objc.Sel;
const Bool = objc.Bool;
const msg = objc.msg;
const class = objc.class;

extern "c" const NSRunLoopCommonModes: Id;
extern "c" const NSPasteboardTypeString: Id;

const yes: Bool = 1;
const no: Bool = 0;
const none: ?Id = null;

const Buffer = struct {
    io: cg.IOSurface,
    /// Where it differs from the program's surface.
    stale: zr.Region,
};

const Cocoa = struct {
    gpa: std.mem.Allocator,
    app: win.App,
    options: win.Options,
    nsapp: Id,
    window: Id,
    view: Id,
    layer: Id,
    link: Id,
    device: ?metal.Device = null,

    width: f32,
    height: f32,
    backing: f32,
    render_scale: f32,

    surface: zr.Surface,
    buffers: [3]?Buffer = @splat(null),
    damaged: zr.Region = .{},

    wanted: bool = true,
    resized: bool = true,
    drawing: bool = false,
    done: bool = false,
    failure: ?anyerror = null,
    index: u64 = 0,
    start_ns: u64,
    woken: std.atomic.Value(bool) = .init(false),
    cursor: win.Cursor = .arrow,

    /// Set while AppKit's text system looks at a key press; what it inserts collects in `text`.
    in_key: bool = false,
    text: std.ArrayList(u8) = .empty,
    marked: bool = false,

    fn handle(c: *Cocoa) win.Window {
        return .{ .ptr = c, .vtable = &vtable };
    }

    fn send(c: *Cocoa, e: Event) void {
        if (c.done) return;
        c.app.event(c.handle(), e) catch |err| c.fail(err);
    }

    fn fail(c: *Cocoa, err: anyerror) void {
        if (c.failure == null) c.failure = err;
        c.finish();
    }

    fn finish(c: *Cocoa) void {
        if (c.done) return;
        c.done = true;
        msg(void, c.link, "setPaused:", .{yes});
        msg(void, c.nsapp, "stop:", .{none});
        // `stop:` takes effect after an event, so there has to be one.
        const app_defined: usize = 15;
        const e = msg(?Id, class("NSEvent"), "otherEventWithType:location:modifierFlags:timestamp:windowNumber:context:subtype:data1:data2:", .{
            app_defined, cg.Point{ .x = 0, .y = 0 }, @as(usize, 0), @as(f64, 0), @as(isize, 0), none, @as(c_short, 0), @as(isize, 0), @as(isize, 0),
        });
        if (e) |x| msg(void, c.nsapp, "postEvent:atStart:", .{ x, no });
    }

    fn want(c: *Cocoa) void {
        c.wanted = true;
        if (!c.done) msg(void, c.link, "setPaused:", .{no});
    }

    /// Take the view's size and scale; say so if either changed.
    fn measure(c: *Cocoa) void {
        const b = msg(cg.Rect, c.view, "bounds", .{});
        const s: f32 = @floatCast(msg(f64, c.window, "backingScaleFactor", .{}));
        const w: f32 = @floatCast(b.size.width);
        const h: f32 = @floatCast(b.size.height);
        if (w == c.width and h == c.height and s == c.backing) return;
        c.width = w;
        c.height = h;
        c.backing = s;
        msg(void, c.layer, "setContentsScale:", .{@as(f64, s)});
        c.resized = true;
        c.want();
        c.send(.{ .resize = .{ .width = w, .height = h, .scale = s * c.render_scale } });
    }

    fn drawNow(c: *Cocoa) void {
        if (c.done or c.drawing) return;
        c.drawing = true;
        defer c.drawing = false;
        c.wanted = false;
        const pool = objc.Pool.begin();
        defer pool.end();
        c.drawFrame() catch |err| c.fail(err);
    }

    fn drawFrame(c: *Cocoa) !void {
        const scale = c.backing * c.render_scale;
        const px = win.pixelSize(c.width, c.height, scale);
        const fresh = c.resized;
        var frame = win.Frame{
            .surface = c.surface,
            .scale = scale,
            .time_ns = now() - c.start_ns,
            .index = c.index,
            .fresh = fresh,
        };
        if (c.device) |d| {
            if (fresh) msg(void, c.layer, "setDrawableSize:", .{cg.Size{ .width = @floatFromInt(px.w), .height = @floatFromInt(px.h) }});
            const drawable = msg(?Id, c.layer, "nextDrawable", .{}) orelse {
                // Every drawable is still on its way to the screen.
                c.want();
                return;
            };
            c.resized = false;
            c.index += 1;
            const commands = d.commands();
            frame.surface = .{ .pixels = &.{}, .width = px.w, .height = px.h, .stride = px.w };
            frame.metal = .{ .device = d, .commands = commands, .texture = msg(Id, drawable, "texture", .{}), .width = px.w, .height = px.h };
            try c.app.draw(c.handle(), frame);
            msg(void, commands.buffer, "presentDrawable:", .{drawable});
            commands.commit();
            return;
        }
        if (fresh) {
            const s = try zr.Surface.init(c.gpa, px.w, px.h);
            c.surface.deinit(c.gpa);
            c.surface = s;
            c.dropBuffers();
        }
        c.resized = false;
        c.index += 1;
        frame.surface = c.surface;
        c.damaged.clear();
        try c.app.draw(c.handle(), frame);
        if (fresh or c.damaged.isEmpty()) c.damaged = .fromRect(c.surface.bounds());
        try c.present();
    }

    fn dropBuffers(c: *Cocoa) void {
        for (&c.buffers) |*slot| if (slot.*) |b| {
            cg.CFRelease(b.io);
            slot.* = null;
        };
    }

    fn present(c: *Cocoa) !void {
        for (&c.buffers) |*slot| if (slot.*) |*b| b.stale.addRegion(&c.damaged);
        const slot = pick: {
            for (&c.buffers) |*s| {
                if (s.*) |b| if (cg.IOSurfaceIsInUse(b.io)) continue;
                break :pick s;
            }
            // All three are being read; the third refresh from now shows the newest anyway.
            break :pick &c.buffers[c.index % 3];
        };
        if (slot.* == null) slot.* = .{
            .io = try newIoSurface(c.surface.width, c.surface.height),
            .stale = .fromRect(c.surface.bounds()),
        };
        const b = &slot.*.?;
        if (cg.IOSurfaceLock(b.io, 0, null) != 0) return error.IOSurfaceLock;
        const base = cg.IOSurfaceGetBaseAddress(b.io);
        const stride = cg.IOSurfaceGetBytesPerRow(b.io);
        b.stale.clip(c.surface.bounds());
        for (b.stale.slice()) |r| {
            const x: usize = @intCast(r.x);
            const w: usize = @intCast(r.w);
            for (@intCast(r.y)..@intCast(r.y + r.h)) |y| {
                const src = c.surface.row(@intCast(y))[x..][0..w];
                @memcpy(base[y * stride + x * 4 ..][0 .. w * 4], std.mem.sliceAsBytes(src));
            }
        }
        b.stale.clear();
        _ = cg.IOSurfaceUnlock(b.io, 0, null);
        msg(void, c.layer, "setContents:", .{b.io});
    }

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

    fn cast(p: *anyopaque) *Cocoa {
        return @ptrCast(@alignCast(p));
    }
    fn requestFrame(p: *anyopaque) void {
        cast(p).want();
    }
    fn damage(p: *anyopaque, r: zr.Rect) void {
        cast(p).damaged.add(r);
    }
    fn close(p: *anyopaque) void {
        cast(p).finish();
    }
    fn wake(p: *anyopaque) void {
        const c = cast(p);
        if (c.woken.swap(true, .acq_rel)) return;
        msg(void, c.view, "performSelectorOnMainThread:withObject:waitUntilDone:", .{ objc.sel("zwinWake:"), none, no });
    }
    fn setTitle(p: *anyopaque, title: []const u8) void {
        const pool = objc.Pool.begin();
        defer pool.end();
        msg(void, cast(p).window, "setTitle:", .{objc.string(title)});
    }
    fn isDark(p: *anyopaque) bool {
        const pool = objc.Pool.begin();
        defer pool.end();
        const dark = objc.string("NSAppearanceNameDarkAqua");
        const names = msg(Id, msg(Id, class("NSArray"), "arrayWithObject:", .{objc.string("NSAppearanceNameAqua")}), "arrayByAddingObject:", .{dark});
        const shown = msg(?Id, cast(p).view, "effectiveAppearance", .{}) orelse return false;
        const best = msg(?Id, shown, "bestMatchFromAppearancesWithNames:", .{names}) orelse return false;
        return msg(Bool, best, "isEqualToString:", .{dark}) != no;
    }
    fn setCursor(p: *anyopaque, k: win.Cursor) void {
        const c = cast(p);
        if (c.cursor == k) return;
        c.cursor = k;
        msg(void, c.window, "invalidateCursorRectsForView:", .{c.view});
    }
    fn setRenderScale(p: *anyopaque, s: f32) void {
        const c = cast(p);
        if (c.render_scale == s) return;
        c.render_scale = s;
        c.resized = true;
        c.want();
    }
    fn readClipboard(_: *anyopaque, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const pool = objc.Pool.begin();
        defer pool.end();
        const pb = msg(Id, class("NSPasteboard"), "generalPasteboard", .{});
        const s = msg(?Id, pb, "stringForType:", .{NSPasteboardTypeString}) orelse return null;
        return try gpa.dupe(u8, objc.utf8Of(s));
    }
    fn writeClipboard(_: *anyopaque, text: []const u8) void {
        const pool = objc.Pool.begin();
        defer pool.end();
        const pb = msg(Id, class("NSPasteboard"), "generalPasteboard", .{});
        _ = msg(isize, pb, "clearContents", .{});
        _ = msg(Bool, pb, "setString:forType:", .{ objc.string(text), NSPasteboardTypeString });
    }
};

/// The window `run` is serving. AppKit's callbacks find it here.
var current: ?*Cocoa = null;

fn now() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn newIoSurface(w: u32, h: u32) !cg.IOSurface {
    const d = objc.new("NSMutableDictionary");
    defer objc.release(d);
    const entries = [_]struct { Id, u32 }{
        .{ cg.kIOSurfaceWidth, w },
        .{ cg.kIOSurfaceHeight, h },
        .{ cg.kIOSurfaceBytesPerElement, 4 },
        .{ cg.kIOSurfacePixelFormat, 'B' << 24 | 'G' << 16 | 'R' << 8 | 'A' },
    };
    for (entries) |e| {
        const n = msg(Id, class("NSNumber"), "numberWithUnsignedInt:", .{e[1]});
        msg(void, d, "setObject:forKey:", .{ n, e[0] });
    }
    const io = cg.IOSurfaceCreate(d) orelse return error.OutOfMemory;
    if (cg.CGColorSpaceCreateWithName(cg.kCGColorSpaceSRGB)) |space| {
        defer cg.CFRelease(space);
        if (cg.CGColorSpaceCopyPropertyList(space)) |list| {
            defer cg.CFRelease(list);
            cg.IOSurfaceSetValue(io, cg.kIOSurfaceColorSpace, list);
        }
    }
    return io;
}

// ---- keys -------------------------------------------------------------------------------

/// Virtual key codes that name a key rather than a character.
fn namedKey(code: u16) ?u32 {
    return switch (code) {
        36 => sym.@"return",
        48 => sym.tab,
        49 => sym.space,
        51 => sym.backspace,
        53 => sym.escape,
        55 => sym.super_l,
        54 => sym.super_r,
        56 => sym.shift_l,
        60 => sym.shift_r,
        57 => sym.caps_lock,
        58 => sym.alt_l,
        61 => sym.alt_r,
        59 => sym.control_l,
        62 => sym.control_r,
        76 => sym.kp_enter,
        115 => sym.home,
        116 => sym.page_up,
        117 => sym.delete,
        119 => sym.end,
        121 => sym.page_down,
        123 => sym.left,
        124 => sym.right,
        125 => sym.down,
        126 => sym.up,
        122 => sym.f1,
        120 => sym.f1 + 1,
        99 => sym.f1 + 2,
        118 => sym.f1 + 3,
        96 => sym.f1 + 4,
        97 => sym.f1 + 5,
        98 => sym.f1 + 6,
        100 => sym.f1 + 7,
        101 => sym.f1 + 8,
        109 => sym.f1 + 9,
        103 => sym.f1 + 10,
        111 => sym.f1 + 11,
        else => null,
    };
}

fn keySym(event: Id) u32 {
    if (namedKey(msg(c_ushort, event, "keyCode", .{}))) |s| return s;
    const s = msg(?Id, event, "charactersByApplyingModifiers:", .{@as(usize, 0)}) orelse return sym.none;
    const bytes = objc.utf8Of(s);
    if (bytes.len == 0) return sym.none;
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return sym.none;
    if (n > bytes.len) return sym.none;
    return sym.fromChar(std.unicode.utf8Decode(bytes[0..n]) catch return sym.none);
}

fn modsOf(event: Id) ev.Mods {
    const f = msg(usize, event, "modifierFlags", .{});
    return .{
        .shift = f & (1 << 17) != 0,
        .ctrl = f & (1 << 18) != 0,
        .alt = f & (1 << 19) != 0,
        .super = f & (1 << 20) != 0,
    };
}

fn onKeyDown(view: Id, _: Sel, event: Id) callconv(.c) void {
    const c = current orelse return;
    const was_marked = c.marked;
    c.text.clearRetainingCapacity();
    c.in_key = true;
    msg(void, view, "interpretKeyEvents:", .{msg(Id, class("NSArray"), "arrayWithObject:", .{event})});
    c.in_key = false;
    const mods = modsOf(event);
    const repeat = msg(Bool, event, "isARepeat", .{}) != 0;
    if (was_marked or c.marked) {
        // The input method had the key; only what it finished is for the program.
        if (c.text.items.len != 0) c.send(.{ .key = .{ .sym = sym.none, .text = c.text.items } });
        return;
    }
    c.send(.{ .key = .{ .sym = keySym(event), .mods = mods, .text = c.text.items, .repeat = repeat } });
}

fn onKeyUp(_: Id, _: Sel, event: Id) callconv(.c) void {
    const c = current orelse return;
    c.send(.{ .key = .{ .sym = keySym(event), .mods = modsOf(event), .pressed = false } });
}

/// Command shortcuts that no menu item takes. AppKit does not report their release, so it is
/// sent at once.
fn onKeyEquivalent(_: Id, _: Sel, event: Id) callconv(.c) Bool {
    const c = current orelse return no;
    const mods = modsOf(event);
    if (!mods.super) return no;
    if (msg(?Id, c.nsapp, "mainMenu", .{})) |menu| {
        if (msg(Bool, menu, "performKeyEquivalent:", .{event}) != 0) return yes;
    }
    const s = keySym(event);
    c.send(.{ .key = .{ .sym = s, .mods = mods, .repeat = msg(Bool, event, "isARepeat", .{}) != 0 } });
    c.send(.{ .key = .{ .sym = s, .mods = mods, .pressed = false } });
    return yes;
}

fn onFlagsChanged(_: Id, _: Sel, event: Id) callconv(.c) void {
    const c = current orelse return;
    const s = namedKey(msg(c_ushort, event, "keyCode", .{})) orelse return;
    const f = msg(usize, event, "modifierFlags", .{});
    const bit: usize = switch (s) {
        sym.caps_lock => 1 << 16,
        sym.shift_l => 0x2,
        sym.shift_r => 0x4,
        sym.control_l => 0x1,
        sym.control_r => 0x2000,
        sym.alt_l => 0x20,
        sym.alt_r => 0x40,
        sym.super_l => 0x8,
        sym.super_r => 0x10,
        else => return,
    };
    c.send(.{ .key = .{ .sym = s, .mods = modsOf(event), .pressed = f & bit != 0 } });
}

// ---- NSTextInputClient ------------------------------------------------------------------

const Range = extern struct { location: usize, length: usize };
const not_found: usize = std.math.maxInt(isize);

fn plainText(o: Id) []const u8 {
    const attributed = msg(Bool, o, "isKindOfClass:", .{class("NSAttributedString")}) != 0;
    return objc.utf8Of(if (attributed) msg(Id, o, "string", .{}) else o);
}

fn insertText(_: Id, _: Sel, o: Id, _: Range) callconv(.c) void {
    const c = current orelse return;
    const text = plainText(o);
    endPreedit(c);
    if (text.len == 0) return;
    // AppKit's function keys come as private use characters and control keys as control codes.
    if (text.len == 1 and (text[0] < 0x20 or text[0] == 0x7f)) return;
    if (text.len == 3 and text[0] == 0xef and text[1] >= 0x9c and text[1] <= 0x9f) return;
    if (c.in_key) {
        c.text.appendSlice(c.gpa, text) catch |e| c.fail(e);
    } else c.send(.{ .key = .{ .sym = sym.none, .text = text } });
}

fn setMarkedText(_: Id, _: Sel, o: Id, _: Range, _: Range) callconv(.c) void {
    const c = current orelse return;
    const text = plainText(o);
    if (text.len == 0) return endPreedit(c);
    c.marked = true;
    c.send(.{ .preedit = text });
}

fn endPreedit(c: *Cocoa) void {
    if (!c.marked) return;
    c.marked = false;
    c.send(.{ .preedit = "" });
}

fn unmarkText(_: Id, _: Sel) callconv(.c) void {
    if (current) |c| endPreedit(c);
}
fn hasMarkedText(_: Id, _: Sel) callconv(.c) Bool {
    return if (current) |c| @intFromBool(c.marked) else no;
}
fn markedRange(_: Id, _: Sel) callconv(.c) Range {
    const marked = if (current) |c| c.marked else false;
    return if (marked) .{ .location = 0, .length = 1 } else .{ .location = not_found, .length = 0 };
}
fn selectedRange(_: Id, _: Sel) callconv(.c) Range {
    return .{ .location = 0, .length = 0 };
}
fn validAttributes(_: Id, _: Sel) callconv(.c) Id {
    return msg(Id, class("NSArray"), "array", .{});
}
fn attributedSubstring(_: Id, _: Sel, _: Range, _: ?*Range) callconv(.c) ?Id {
    return null;
}
fn characterIndex(_: Id, _: Sel, _: cg.Point) callconv(.c) usize {
    return not_found;
}
/// Where the input method's panel goes: the window's lower left corner.
fn firstRect(_: Id, _: Sel, _: Range, _: ?*Range) callconv(.c) cg.Rect {
    const c = current orelse return cg.rect(0, 0, 0, 0);
    const f = msg(cg.Rect, c.window, "frame", .{});
    return cg.rect(f.origin.x, f.origin.y, 0, 0);
}
/// Editing commands (arrows, delete, return) reach the program as keys.
fn doCommand(_: Id, _: Sel, _: Sel) callconv(.c) void {}

// ---- pointer ----------------------------------------------------------------------------

fn position(c: *Cocoa, event: Id) cg.Point {
    const p = msg(cg.Point, event, "locationInWindow", .{});
    return msg(cg.Point, c.view, "convertPoint:fromView:", .{ p, none });
}

fn buttonCode(event: Id) u16 {
    return switch (msg(isize, event, "buttonNumber", .{})) {
        0 => ev.button_left,
        1 => ev.button_right,
        else => |n| ev.button_left + @as(u16, @intCast(std.math.clamp(n, 0, 7))),
    };
}

fn button(event: Id, pressed: bool) void {
    const c = current orelse return;
    const p = position(c, event);
    c.send(.{ .button = .{
        .x = @floatCast(p.x),
        .y = @floatCast(p.y),
        .button = buttonCode(event),
        .pressed = pressed,
        .clicks = @intCast(std.math.clamp(msg(isize, event, "clickCount", .{}), 0, 255)),
        .mods = modsOf(event),
    } });
}
fn onDown(_: Id, _: Sel, event: Id) callconv(.c) void {
    button(event, true);
}
fn onUp(_: Id, _: Sel, event: Id) callconv(.c) void {
    button(event, false);
}
fn onMove(_: Id, _: Sel, event: Id) callconv(.c) void {
    const c = current orelse return;
    const p = position(c, event);
    c.send(.{ .motion = .{ .x = @floatCast(p.x), .y = @floatCast(p.y), .mods = modsOf(event) } });
}
fn onLeave(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (current) |c| c.send(.leave);
}
fn onScroll(_: Id, _: Sel, event: Id) callconv(.c) void {
    const c = current orelse return;
    const p = position(c, event);
    // A wheel counts lines, a trackpad logical pixels.
    const unit: f64 = if (msg(Bool, event, "hasPreciseScrollingDeltas", .{}) != 0) 1 else 16;
    const dx = -msg(f64, event, "scrollingDeltaX", .{}) * unit;
    const dy = -msg(f64, event, "scrollingDeltaY", .{}) * unit;
    if (dx == 0 and dy == 0) return;
    c.send(.{ .scroll = .{ .x = @floatCast(p.x), .y = @floatCast(p.y), .dx = @floatCast(dx), .dy = @floatCast(dy), .mods = modsOf(event) } });
}

fn resetCursorRects(view: Id, _: Sel) callconv(.c) void {
    const c = current orelse return;
    const N = class("NSCursor");
    const cursor = switch (c.cursor) {
        .arrow => msg(Id, N, "arrowCursor", .{}),
        .text => msg(Id, N, "IBeamCursor", .{}),
        .hand => msg(Id, N, "pointingHandCursor", .{}),
        .crosshair => msg(Id, N, "crosshairCursor", .{}),
        .grab => msg(Id, N, "openHandCursor", .{}),
        .grabbing => msg(Id, N, "closedHandCursor", .{}),
        .resize_h => msg(Id, N, "resizeLeftRightCursor", .{}),
        .resize_v => msg(Id, N, "resizeUpDownCursor", .{}),
        .hidden => hidden: {
            const image = msg(Id, objc.alloc("NSImage"), "initWithSize:", .{cg.Size{ .width = 1, .height = 1 }});
            _ = msg(Id, image, "autorelease", .{});
            const k = msg(Id, objc.alloc("NSCursor"), "initWithImage:hotSpot:", .{ image, cg.Point{ .x = 0, .y = 0 } });
            break :hidden msg(Id, k, "autorelease", .{});
        },
    };
    msg(void, view, "addCursorRect:cursor:", .{ msg(cg.Rect, view, "bounds", .{}), cursor });
}

// ---- window and application -------------------------------------------------------------

fn returnYes(_: Id, _: Sel) callconv(.c) Bool {
    return yes;
}
fn onTick(_: Id, _: Sel, link: Id) callconv(.c) void {
    const c = current orelse return;
    if (c.wanted) c.drawNow() else msg(void, link, "setPaused:", .{yes});
}
fn onWake(_: Id, _: Sel, _: ?Id) callconv(.c) void {
    const c = current orelse return;
    c.woken.store(false, .release);
    c.send(.wake);
}
fn onResize(_: Id, _: Sel, _: Id) callconv(.c) void {
    const c = current orelse return;
    c.measure();
    if (c.resized) c.drawNow();
}
fn onAppearance(_: Id, _: Sel) callconv(.c) void {
    if (current) |c| c.want();
}
fn shouldClose(_: Id, _: Sel, _: Id) callconv(.c) Bool {
    if (current) |c| c.send(.close);
    return no;
}
fn shouldTerminate(_: Id, _: Sel, _: Id) callconv(.c) usize {
    const terminate_cancel = 0;
    if (current) |c| c.send(.close);
    return terminate_cancel;
}
fn onFocus(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (current) |c| c.send(.{ .focus = true });
}
fn onBlur(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (current) |c| c.send(.{ .focus = false });
}

const range = "{_NSRange=QQ}";
const rect_t = "{CGRect={CGPoint=dd}{CGSize=dd}}";

fn viewClass() objc.Class {
    return objc.defineClass("ZwinView", class("NSView"), &.{ "NSTextInputClient", "NSWindowDelegate", "NSApplicationDelegate" }, &.{
        .{ "isFlipped", @ptrCast(&returnYes), "c@:" },
        .{ "acceptsFirstResponder", @ptrCast(&returnYes), "c@:" },
        .{ "keyDown:", @ptrCast(&onKeyDown), "v@:@" },
        .{ "keyUp:", @ptrCast(&onKeyUp), "v@:@" },
        .{ "flagsChanged:", @ptrCast(&onFlagsChanged), "v@:@" },
        .{ "performKeyEquivalent:", @ptrCast(&onKeyEquivalent), "c@:@" },
        .{ "insertText:replacementRange:", @ptrCast(&insertText), "v@:@" ++ range },
        .{ "setMarkedText:selectedRange:replacementRange:", @ptrCast(&setMarkedText), "v@:@" ++ range ++ range },
        .{ "unmarkText", @ptrCast(&unmarkText), "v@:" },
        .{ "hasMarkedText", @ptrCast(&hasMarkedText), "c@:" },
        .{ "markedRange", @ptrCast(&markedRange), range ++ "@:" },
        .{ "selectedRange", @ptrCast(&selectedRange), range ++ "@:" },
        .{ "validAttributesForMarkedText", @ptrCast(&validAttributes), "@@:" },
        .{ "attributedSubstringForProposedRange:actualRange:", @ptrCast(&attributedSubstring), "@@:" ++ range ++ "^" ++ range },
        .{ "characterIndexForPoint:", @ptrCast(&characterIndex), "Q@:{CGPoint=dd}" },
        .{ "firstRectForCharacterRange:actualRange:", @ptrCast(&firstRect), rect_t ++ "@:" ++ range ++ "^" ++ range },
        .{ "doCommandBySelector:", @ptrCast(&doCommand), "v@::" },
        .{ "mouseDown:", @ptrCast(&onDown), "v@:@" },
        .{ "mouseUp:", @ptrCast(&onUp), "v@:@" },
        .{ "rightMouseDown:", @ptrCast(&onDown), "v@:@" },
        .{ "rightMouseUp:", @ptrCast(&onUp), "v@:@" },
        .{ "otherMouseDown:", @ptrCast(&onDown), "v@:@" },
        .{ "otherMouseUp:", @ptrCast(&onUp), "v@:@" },
        .{ "mouseMoved:", @ptrCast(&onMove), "v@:@" },
        .{ "mouseDragged:", @ptrCast(&onMove), "v@:@" },
        .{ "rightMouseDragged:", @ptrCast(&onMove), "v@:@" },
        .{ "otherMouseDragged:", @ptrCast(&onMove), "v@:@" },
        .{ "mouseExited:", @ptrCast(&onLeave), "v@:@" },
        .{ "scrollWheel:", @ptrCast(&onScroll), "v@:@" },
        .{ "resetCursorRects", @ptrCast(&resetCursorRects), "v@:" },
        .{ "zwinTick:", @ptrCast(&onTick), "v@:@" },
        .{ "zwinWake:", @ptrCast(&onWake), "v@:@" },
        .{ "windowDidResize:", @ptrCast(&onResize), "v@:@" },
        .{ "windowDidChangeBackingProperties:", @ptrCast(&onResize), "v@:@" },
        .{ "viewDidChangeEffectiveAppearance", @ptrCast(&onAppearance), "v@:" },
        .{ "windowShouldClose:", @ptrCast(&shouldClose), "c@:@" },
        .{ "windowDidBecomeKey:", @ptrCast(&onFocus), "v@:@" },
        .{ "windowDidResignKey:", @ptrCast(&onBlur), "v@:@" },
        .{ "applicationShouldTerminate:", @ptrCast(&shouldTerminate), "Q@:@" },
    });
}

/// The application menu: Hide, Minimize and Quit with their usual shortcuts.
fn addMenu(nsapp: Id) void {
    const bar = msg(Id, objc.new("NSMenu"), "autorelease", .{});
    const item = msg(Id, objc.new("NSMenuItem"), "autorelease", .{});
    const menu = msg(Id, objc.new("NSMenu"), "autorelease", .{});
    msg(void, bar, "addItem:", .{item});
    msg(void, item, "setSubmenu:", .{menu});
    _ = msg(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ objc.string("Hide"), objc.sel("hide:"), objc.string("h") });
    _ = msg(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ objc.string("Minimize"), objc.sel("performMiniaturize:"), objc.string("m") });
    _ = msg(Id, menu, "addItemWithTitle:action:keyEquivalent:", .{ objc.string("Quit"), objc.sel("terminate:"), objc.string("q") });
    msg(void, nsapp, "setMainMenu:", .{bar});
}

pub fn run(gpa: std.mem.Allocator, options: win.Options, app: win.App) !void {
    if (current != null) return error.WindowAlreadyOpen;
    const pool = objc.Pool.begin();
    defer pool.end();

    const nsapp = msg(Id, class("NSApplication"), "sharedApplication", .{});
    const regular: isize = 0;
    const prohibited: isize = 2;
    _ = msg(Bool, nsapp, "setActivationPolicy:", .{if (options.background) prohibited else regular});
    addMenu(nsapp);

    // Holding a letter repeats it, as on every other platform, for this process only.
    const defaults = msg(Id, class("NSUserDefaults"), "standardUserDefaults", .{});
    const off = msg(Id, class("NSDictionary"), "dictionaryWithObject:forKey:", .{ msg(Id, class("NSNumber"), "numberWithBool:", .{no}), objc.string("ApplePressAndHoldEnabled") });
    msg(void, defaults, "registerDefaults:", .{off});

    const frame = cg.rect(0, 0, @floatFromInt(options.width), @floatFromInt(options.height));
    const titled_closable_miniaturizable_resizable: usize = 1 | 2 | 4 | 8;
    const buffered: usize = 2;
    const window = msg(Id, objc.alloc("NSWindow"), "initWithContentRect:styleMask:backing:defer:", .{ frame, titled_closable_miniaturizable_resizable, buffered, no });
    defer objc.release(window);
    msg(void, window, "setReleasedWhenClosed:", .{no});
    msg(void, window, "setTitle:", .{objc.string(options.title)});
    msg(void, window, "setContentMinSize:", .{cg.Size{ .width = @floatFromInt(options.min_width), .height = @floatFromInt(options.min_height) }});

    const view = msg(Id, msg(Id, viewClass(), "alloc", .{}), "initWithFrame:", .{frame});
    defer objc.release(view);

    var device: ?metal.Device = null;
    if (options.graphics == .metal) device = try .init();
    defer if (device) |d| d.deinit();
    const layer = if (device) |d| gpu: {
        const l = objc.new("CAMetalLayer");
        msg(void, l, "setDevice:", .{d.device});
        msg(void, l, "setPixelFormat:", .{metal.pixel_format});
        // Compute kernels write the drawable.
        msg(void, l, "setFramebufferOnly:", .{no});
        if (cg.CGColorSpaceCreateWithName(cg.kCGColorSpaceSRGB)) |space| {
            defer cg.CFRelease(space);
            msg(void, l, "setColorspace:", .{space});
        }
        break :gpu l;
    } else objc.new("CALayer");
    defer objc.release(layer);
    msg(void, layer, "setOpaque:", .{yes});
    // A new frame or size appears at once, without Core Animation's quarter-second fade.
    const actions = msg(Id, class("NSMutableDictionary"), "dictionary", .{});
    const null_action = msg(Id, class("NSNull"), "null", .{});
    for ([_][]const u8{ "contents", "bounds", "position", "contentsScale" }) |key| {
        msg(void, actions, "setObject:forKey:", .{ null_action, objc.string(key) });
    }
    msg(void, layer, "setActions:", .{actions});
    msg(void, view, "setLayer:", .{layer});
    msg(void, view, "setWantsLayer:", .{yes});
    msg(void, window, "setContentView:", .{view});

    // Moves and exits, only in the key window, following the view's visible area.
    const tracking: usize = 0x01 | 0x02 | 0x20 | 0x200;
    const area = msg(Id, objc.alloc("NSTrackingArea"), "initWithRect:options:owner:userInfo:", .{ frame, tracking, view, none });
    defer objc.release(area);
    msg(void, view, "addTrackingArea:", .{area});

    const link = msg(Id, view, "displayLinkWithTarget:selector:", .{ view, objc.sel("zwinTick:") });
    var c = Cocoa{
        .gpa = gpa,
        .app = app,
        .options = options,
        .nsapp = nsapp,
        .window = window,
        .view = view,
        .layer = layer,
        .link = link,
        .device = device,
        .width = 0,
        .height = 0,
        .backing = 0,
        .render_scale = options.render_scale,
        .surface = try zr.Surface.init(gpa, 1, 1),
        .start_ns = now(),
    };
    defer {
        c.surface.deinit(gpa);
        c.dropBuffers();
        c.text.deinit(gpa);
    }
    current = &c;
    defer current = null;
    defer msg(void, link, "invalidate", .{});

    c.measure();
    msg(void, window, "setDelegate:", .{view});
    msg(void, nsapp, "setDelegate:", .{view});
    _ = msg(Bool, window, "makeFirstResponder:", .{view});
    msg(void, window, "center", .{});
    c.drawNow();
    msg(void, link, "addToRunLoop:forMode:", .{ msg(Id, class("NSRunLoop"), "mainRunLoop", .{}), NSRunLoopCommonModes });
    if (options.background) {
        msg(void, window, "orderFrontRegardless", .{});
        std.debug.print("window {d}\n", .{msg(isize, window, "windowNumber", .{})});
    } else {
        msg(void, window, "makeKeyAndOrderFront:", .{none});
        msg(void, nsapp, "activateIgnoringOtherApps:", .{yes});
    }
    if (!c.done) msg(void, nsapp, "run", .{});
    msg(void, window, "setDelegate:", .{none});
    msg(void, nsapp, "setDelegate:", .{none});
    msg(void, window, "orderOut:", .{none});
    if (c.failure) |e| return e;
}

test "the view class answers AppKit's questions about text" {
    const t = std.testing;
    const pool = objc.Pool.begin();
    defer pool.end();
    const v = msg(Id, msg(Id, viewClass(), "alloc", .{}), "initWithFrame:", .{cg.rect(0, 0, 10, 10)});
    defer objc.release(v);
    try t.expect(msg(Bool, v, "isFlipped", .{}) != 0);
    try t.expectEqual(not_found, msg(Range, v, "markedRange", .{}).location);
    const b = msg(cg.Rect, v, "bounds", .{});
    try t.expect(b.size.width == 10 and b.size.height == 10);
}

/// A program that writes down what it is told, for the tests.
const Log = struct {
    out: std.ArrayList(u8) = .empty,
    const gpa = std.testing.allocator;

    pub fn event(l: *Log, _: win.Window, e: Event) !void {
        switch (e) {
            .key => |k| try l.out.print(gpa, "key {x} '{s}' {s}{s}{s}\n", .{ k.sym, k.text, if (k.mods.shift) "S" else "", if (k.mods.super) "C" else "", if (k.pressed) "" else "up" }),
            .preedit => |p| try l.out.print(gpa, "preedit '{s}'\n", .{p}),
            .button => |b| try l.out.print(gpa, "button {x} {d},{d} x{d} {s}\n", .{ b.button, b.x, b.y, b.clicks, if (b.pressed) "down" else "up" }),
            .motion => |m| try l.out.print(gpa, "motion {d},{d}\n", .{ m.x, m.y }),
            .resize => |r| try l.out.print(gpa, "resize {d}x{d}\n", .{ r.width, r.height }),
            else => try l.out.print(gpa, "{s}\n", .{@tagName(e)}),
        }
    }
    pub fn draw(_: *Log, _: win.Window, _: win.Frame) !void {}
};

test "AppKit's events become zwin events, in a window that is never shown" {
    const t = std.testing;
    const pool = objc.Pool.begin();
    defer pool.end();
    const nsapp = msg(Id, class("NSApplication"), "sharedApplication", .{});
    var log = Log{};
    defer log.out.deinit(t.allocator);
    const frame = cg.rect(0, 0, 200, 100);
    const window = msg(Id, objc.alloc("NSWindow"), "initWithContentRect:styleMask:backing:defer:", .{ frame, @as(usize, 0), @as(usize, 2), yes });
    defer objc.release(window);
    msg(void, window, "setReleasedWhenClosed:", .{no});
    const v = msg(Id, msg(Id, viewClass(), "alloc", .{}), "initWithFrame:", .{frame});
    defer objc.release(v);
    msg(void, window, "setContentView:", .{v});
    const layer = objc.new("CALayer");
    defer objc.release(layer);
    var c = Cocoa{
        .gpa = t.allocator,
        .app = .from(&log),
        .options = .{},
        .nsapp = nsapp,
        .window = window,
        .view = v,
        .layer = layer,
        .link = msg(Id, v, "displayLinkWithTarget:selector:", .{ v, objc.sel("zwinTick:") }),
        .width = 0,
        .height = 0,
        .backing = 0,
        .render_scale = 1,
        .surface = .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0 },
        .start_ns = 0,
    };
    defer c.text.deinit(t.allocator);
    current = &c;
    defer current = null;
    c.measure();

    // AppKit counts from the bottom left; zwin from the top left.
    const at = cg.Point{ .x = 30, .y = 20 };
    const zero: isize = 0;
    inline for (.{ .{ 1, "mouseDown:" }, .{ 6, "mouseDragged:" }, .{ 2, "mouseUp:" } }) |m| {
        const e = msg(Id, class("NSEvent"), "mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:eventNumber:clickCount:pressure:", .{
            @as(usize, m[0]), at, @as(usize, 0), @as(f64, 0), msg(isize, window, "windowNumber", .{}), none, zero, @as(isize, 2), @as(f32, 1),
        });
        msg(void, v, m[1], .{e});
    }
    try t.expectEqualStrings("resize 200x100\nbutton 110 30,80 x2 down\nmotion 30,80\nbutton 110 30,80 x2 up\n", log.out.items);
    log.out.clearRetainingCapacity();

    const any = Range{ .location = not_found, .length = 0 };
    msg(void, v, "insertText:replacementRange:", .{ objc.string("é"), any });
    msg(void, v, "setMarkedText:selectedRange:replacementRange:", .{ objc.string("に"), any, any });
    try t.expect(msg(Bool, v, "hasMarkedText", .{}) != 0);
    msg(void, v, "insertText:replacementRange:", .{ objc.string("日"), any });
    msg(void, v, "insertText:replacementRange:", .{ objc.string("\r"), any });
    msg(void, v, "zwinWake:", .{none});
    try t.expectEqualStrings("key 0 'é' \npreedit 'に'\npreedit ''\nkey 0 '日' \nwake\n", log.out.items);
    log.out.clearRetainingCapacity();

    // The left arrow, and Command-C with nothing in a menu to take it.
    const command: usize = 1 << 20;
    inline for (.{ .{ 123, "\u{f702}", 0, "keyUp:" }, .{ 8, "c", command, "performKeyEquivalent:" } }) |k| {
        const chars = objc.string(k[1]);
        const e = keyEvent(k[0], chars, k[2]);
        _ = msg(Bool, v, k[3], .{e});
    }
    try t.expectEqualStrings("key ff51 '' up\nkey 63 '' C\nkey 63 '' Cup\n", log.out.items);
}

fn keyEvent(code: c_ushort, chars: Id, flags: usize) Id {
    const key_down: usize = 10;
    return msg(Id, class("NSEvent"), "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:", .{
        key_down, cg.Point{ .x = 0, .y = 0 }, flags, @as(f64, 0), @as(isize, 0), none, chars, chars, no, code,
    });
}
