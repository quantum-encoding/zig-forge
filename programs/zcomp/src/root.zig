//! zcomp: the zigix compositor's core. No system calls: see `platform`, `backend` and `gpu` for
//! what the process supplies (zigix-os `userspace/zcomp`).
pub const compositor = @import("compositor.zig");
pub const platform = @import("platform.zig");
pub const backend = @import("backend.zig");
pub const gpu = @import("gpu.zig");
pub const input = @import("input.zig");
pub const keymap = @import("keymap.zig");
pub const access = @import("access.zig");
pub const chrome = @import("chrome.zig");
pub const arrange = @import("arrange.zig");
pub const background = @import("background.zig");
pub const mark = @import("mark/root.zig");

pub const Compositor = compositor.Compositor;
pub const Client = compositor.Client;
pub const Limits = compositor.Limits;
pub const Platform = platform.Platform;
pub const Backend = backend.Backend;
pub const Theme = chrome.Theme;

test {
    _ = compositor;
    _ = platform;
    _ = backend;
    _ = gpu;
    _ = input;
    _ = keymap;
    _ = access;
    _ = chrome;
    _ = arrange;
    _ = background;
    _ = mark;
}
