//! What both renderers work out from a scene before drawing: the camera and the sun as the
//! shaders' `View`.

const std = @import("std");
const m = @import("math.zig");
const sc = @import("scene.zig");
const V = m.V;
const all = m.all;

pub const shadow_size = 2048;
const sun_far: f32 = 80;

pub const View = extern struct {
    right: [4]f32,
    up: [4]f32,
    forward: [4]f32,
    eye: [4]f32,
    lens: [4]f32,
    sun_right: [4]f32,
    sun_up: [4]f32,
    sun_forward: [4]f32,
    sun_eye: [4]f32,
    sun_lens: [4]f32,
    sun: [4]f32,
    sun_color: [4]f32,
    sky: [4]f32,
    ground: [4]f32,
    zenith: [4]f32,
    horizon: [4]f32,
    haze: [4]f32,
    grid: [4]f32,
    size: [4]u32,
    effects: [4]f32,
    lamps: [sc.max_lamps]sc.Lamp,

    pub fn of(s: *const sc.Scene, width: u32, height: u32) View {
        const a = s.camera.axes();
        const l = &s.light;
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const focal = s.camera.focal(h);
        const sun = m.normalize(l.sun);
        const back = -sun;
        const right = m.normalize(m.cross(back, m.v3(0, 1, 0.001)));
        const up = m.cross(right, back);
        // The shadow map moves by whole texels, or shadows crawl when the camera moves.
        const texel = 2 * l.shadow_reach / shadow_size;
        const u = @round(m.dot(l.shadow_at, right) / texel) * texel;
        const v = @round(m.dot(l.shadow_at, up) / texel) * texel;
        const eye = right * all(u) + up * all(v) + back * all(m.dot(l.shadow_at, back) - sun_far / 2);
        const g = s.grid;
        return .{
            .right = a.right,
            .up = a.up,
            .forward = a.forward,
            .eye = s.camera.eye,
            .lens = .{ 2 * focal / w, 2 * focal / h, s.camera.near, focal },
            .sun_right = right,
            .sun_up = up,
            .sun_forward = back,
            .sun_eye = eye,
            .sun_lens = .{ 1 / l.shadow_reach, 1 / sun_far, 1.0 / @as(f32, shadow_size), 0 },
            .sun = sun,
            .sun_color = l.sun_color,
            .sky = l.sky,
            .ground = l.ground,
            .zenith = l.zenith,
            .horizon = l.horizon,
            .haze = .{ l.haze_from, l.haze, l.clouds, l.exposure },
            .grid = if (g) |q| .{ q.x, q.z, q.size, 1 } else .{ 0, 0, 1, 0 },
            .size = .{ width, height, if (g) |q| q.w else 1, if (g) |q| q.h else 1 },
            .effects = .{ s.effects.occlusion, s.effects.bloom, s.effects.vignette, s.time },
            .lamps = s.lamps,
        };
    }
};
