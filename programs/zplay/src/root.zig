//! zplay: a small game engine. A program describes each frame as a `Scene` and a `Ui`, and a
//! `Stage` draws it, on the GPU or without one.

const std = @import("std");
pub const zwin = @import("zwin");
pub const cpu = @import("cpu.zig");
pub const Pool = cpu.Pool;
pub const math = @import("math.zig");
pub const color = @import("color.zig");
pub const mesh = @import("mesh.zig");
pub const scene = @import("scene.zig");
pub const grid = @import("grid.zig");
pub const ui = @import("ui.zig");
pub const glb = @import("glb.zig");
pub const texture = @import("texture.zig");
pub const model = @import("model.zig");
pub const rig = @import("rig.zig");
pub const motion = @import("motion.zig");
pub const synth = @import("synth.zig");
pub const audio = @import("audio.zig");
pub const Soft = @import("soft.zig").Soft;
pub const Renderer = @import("metal.zig").Renderer;

/// A picture in memory, as `Soft` draws one.
pub const Surface = @import("zraster").Surface;
pub const V = math.V;
pub const Placement = math.Placement;
pub const Scene = scene.Scene;
pub const Camera = scene.Camera;
pub const Meshes = scene.Meshes;
pub const MeshId = scene.MeshId;
pub const Look = scene.Look;
pub const Model = model.Model;
pub const Pose = model.Pose;
pub const Grid = grid.Grid;
pub const Ui = ui.Ui;
pub const Fonts = ui.Fonts;
pub const Sheet = ui.Sheet;

/// Whichever renderer this run has: Metal if the frame offers it, else the software one.
pub const Stage = struct {
    gpa: std.mem.Allocator,
    pool: *Pool,
    limits: Renderer.Limits,
    metal: ?Renderer = null,
    soft: ?Soft = null,

    pub fn deinit(s: *Stage) void {
        if (s.metal) |*r| r.deinit();
        if (s.soft) |*r| r.deinit();
    }
    pub fn draw(s: *Stage, what: *const Scene, flat: ?*const Ui, frame: zwin.Frame) !void {
        if (frame.metal) |t| {
            if (s.metal == null) s.metal = try .init(t.device, s.limits);
            return s.metal.?.draw(what, flat, t);
        }
        if (s.soft == null) s.soft = .init(s.gpa, s.pool);
        return s.soft.?.draw(what, flat, frame.surface);
    }
};

test {
    _ = cpu;
    _ = math;
    _ = mesh;
    _ = scene;
    _ = texture;
    _ = model;
    _ = rig;
    _ = motion;
    _ = synth;
    _ = audio;
    _ = @import("tests.zig");
    _ = @import("glb_tests.zig");
}
