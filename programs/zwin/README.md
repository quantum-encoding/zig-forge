# zwin

`zwin` opens a window for a Zig program, hands it an ARGB frame to draw into and tells it about
the mouse, scrolling, keys, text, the clipboard and resizing. The same program runs headless
against a script of events and writes PNG frames. The macOS window is AppKit through the
Objective-C runtime: no C or Objective-C source, no `@cImport`. Only macOS has a real window;
headless runs need only libc.

```zig
const zwin = @import("zwin");

const Hello = struct {
    x: f32 = 0,

    pub fn event(h: *Hello, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .motion => |m| h.x = m.x,
            .close => w.close(),
            else => {},
        }
        w.requestFrame();
    }

    pub fn draw(h: *Hello, _: zwin.Window, f: zwin.Frame) !void {
        @memset(f.surface.pixels, 0xff101418);
        const x: u32 = @intFromFloat(@max(0, h.x * f.scale));
        for (0..f.surface.height) |y| if (x < f.surface.width) f.surface.set(x, @intCast(y), 0xffffffff);
    }
};

pub fn main() !void {
    var hello = Hello{};
    try zwin.run(std.heap.c_allocator, .{ .title = "Hello" }, .from(&hello));
}
```

```sh
zig build run      # example/paint.zig: draw with the mouse, events printed
zig build test     # units, headless runs, AppKit event conversion in an unshown window, Metal
```

## The rules

- `draw` runs only after `Window.requestFrame` (and once at the start and after a resize), at the
  display's refresh. An animation asks again in every `draw`; an idle program uses no time.
- `Frame.surface` is a `zraster.Surface` of premultiplied ARGB in device pixels. It keeps the last
  frame's pixels unless `Frame.fresh`. Call `Window.damage` for each rectangle that changed and
  only those are copied to the screen.
- Positions are logical pixels from the top left; multiply by `Frame.scale` for frame pixels.
- `Options.render_scale` below 1 draws fewer pixels and lets the system stretch them.
- Events follow `zui` and `zwp`: XKB keysyms, evdev buttons, resolved UTF-8. Text from dictation,
  the emoji panel or an input method arrives as a `key` with `sym.none`.
- `Window.wake` is the one call other threads may make; it delivers `.wake` on the window's thread.
- `Window.isDark` says whether the system asks for dark windows. A change brings a `draw`.
- `.close` is a request. The program calls `Window.close` when it is ready.
- `Options.graphics = .metal` gives `Frame.metal` instead: a command buffer and the texture that
  will be shown. `metal.zig` compiles Metal shaders and runs compute kernels; headless runs read the
  texture back.
- `pad.read` gives the game controller in use, once a frame if the program asks; `pad.Presses` turns
  that into presses and held steps. Buttons are named by their place, as on an Xbox controller.
- `Options.background` shows the window without taking the keyboard, for screenshots.

## Another backend

`Window.VTable` has ten functions, of which `isDark` may be left out, and `App` two. `src/headless.zig` is the smallest backend.
Zigix's would be a `zwp` client: `requestFrame` is the `frame` request, `Frame.surface` the shared
buffer, and its events map one to one.

## Limits

One window at a time. The input method's panel opens at the window's corner, not at the caret.
No drag and drop, no fullscreen control, no pointer lock. AppKit does not report the release of a
key pressed with Command held, so its release is sent at once. Live mouse and keyboard input was
checked with synthesized AppKit events, not by hand. Controllers were checked against Apple's class
and property names and with made-up input; no controller has been connected.
