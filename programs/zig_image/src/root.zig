//! Pictures from untrusted bytes: PNG and APNG, JPEG, GIF, WebP and AVIF to 8-bit RGBA, turned
//! upright and converted to sRGB; and encoders for PNG, JPEG and lossless WebP. No I/O, no
//! threads, no libc: memory comes from the caller's allocator and is bounded by `Limits`, which
//! are checked before anything is allocated for a size a file claims.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const png = @import("png.zig");
pub const jpeg = @import("jpeg.zig");
pub const gif = @import("gif.zig");
pub const webp = @import("webp.zig");
pub const avif = @import("avif.zig");
pub const encode = struct {
    pub const png = @import("encode_png.zig").encode;
    pub const PngOptions = @import("encode_png.zig").Options;
    pub const jpeg = @import("encode_jpeg.zig").encode;
    pub const JpegOptions = @import("encode_jpeg.zig").Options;
    pub const Subsampling = @import("encode_jpeg.zig").Subsampling;
    /// Lossless.
    pub const webp = @import("encode_webp.zig").encode;
    pub const WebpOptions = @import("encode_webp.zig").Options;
};
pub const icc = @import("icc.zig");

pub const Error = types.Error;
pub const Limits = types.Limits;
pub const Damage = types.Damage;
pub const Image = types.Image;
pub const Color = types.Color;
pub const Orientation = types.Orientation;
pub const Format = types.Format;
pub const Info = types.Info;
pub const Frame = types.Frame;
/// What a file's samples are, for `icc.Transform`.
pub const Space = types.Raw.Space;

pub const Options = struct {
    limits: Limits = .{},
    /// What to do with a file that is damaged or cut short.
    damage: Damage = .refuse,
    /// Turn the picture as its EXIF block says, or crop and turn it as an AVIF file does.
    /// Animations are left alone.
    orient: bool = true,
    /// Convert to sRGB from the file's colour profile.
    to_srgb: bool = true,
};

/// The format, by a file's first bytes.
pub fn detect(d: []const u8) ?Format {
    if (std.mem.startsWith(u8, d, png.signature)) return .png;
    if (jpeg.is(d)) return .jpeg;
    if (gif.is(d)) return .gif;
    if (webp.is(d)) return .webp;
    if (avif.is(d)) return .avif;
    return null;
}

/// What the headers say, without decoding pixels.
pub fn info(gpa: Allocator, d: []const u8, options: Options) Error!Info {
    var budget: types.Budget = .{ .child = gpa, .left = options.limits.max_memory };
    const c = context(&budget, options);
    return switch (detect(d) orelse return error.Unsupported) {
        .png => png.info(c, d),
        .jpeg => jpeg.info(c, d),
        .gif => gif.info(c, d),
        .webp => webp.info(c, d),
        .avif => avif.info(c, d),
    } catch |e| budget.explain(e);
}

fn context(budget: *types.Budget, options: Options) types.Context {
    return .{ .gpa = budget.allocator(), .limits = options.limits, .damage = options.damage };
}

/// Decode a picture; of an animation, the still picture it stands for or its first frame.
/// `gpa` owns the pixels.
pub fn decode(gpa: Allocator, d: []const u8, options: Options) Error!Image {
    var budget: types.Budget = .{ .child = gpa, .left = options.limits.max_memory };
    return finish(context(&budget, options), d, options) catch |e| budget.explain(e);
}

fn finish(c: types.Context, d: []const u8, options: Options) Error!Image {
    var raw = switch (detect(d) orelse return error.Unsupported) {
        .png => try png.decode(c, d),
        .jpeg => try jpeg.decode(c, d),
        .gif => try gif.decode(c, d),
        .webp => try webp.decode(c, d),
        .avif => try avif.decode(c, d),
    };
    errdefer raw.image.deinit(c.gpa);
    defer if (raw.icc) |p| c.gpa.free(p);
    var converted = false;
    if (options.to_srgb) {
        if (transform(c.gpa, raw.icc, raw.described, raw.space)) |found| {
            if (found) |t| {
                defer t.deinit(c.gpa);
                t.run(raw.image.pixels, raw.image.pixels);
                raw.image.color = .converted;
                converted = true;
            }
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unusable => raw.image.color = .ignored,
        }
    }
    if (raw.space == .cmyk and !converted) inks(raw.image.pixels);
    if (options.orient) {
        if (raw.crop) |r| try raw.image.crop(c.gpa, r);
        try raw.image.turn(c.gpa, raw.orientation);
    }
    return raw.image;
}

/// What takes a file's colours to sRGB; null when they are there already.
fn transform(gpa: Allocator, profile: ?[]const u8, described: ?types.Raw.Described, space: types.Raw.Space) icc.Error!?*icc.Transform {
    if (profile) |p| return icc.Transform.init(gpa, p, space);
    if (described) |k| return icc.Transform.described(gpa, k);
    return null;
}

/// Ink to light without a profile.
fn inks(p: []u8) void {
    var i: usize = 0;
    while (i < p.len) : (i += 4) {
        const k: u32 = p[i + 3];
        for (p[i..][0..3]) |*v| v.* = @intCast(types.div255(v.* * k));
        p[i + 3] = 255;
    }
}

/// The frames of an animation, or the one of a still picture.
pub const Animation = struct {
    gpa: Allocator,
    budget: types.Budget,
    options: Options,
    width: u32,
    height: u32,
    /// Times to play, 0 for ever.
    loops: u32,
    color: Color = .untagged,
    player: Player,
    drawn: u64 = 0,
    /// The way to sRGB, and room for a converted frame: the canvas itself stays as stored.
    transform: ?*icc.Transform = null,
    shown: []u8 = &.{},

    const Player = union(enum) {
        png: png.Player,
        gif: gif.Player,
        webp: webp.Player,
        avif: avif.Player,
        still: ?Image,
    };

    /// `d` must stay in place until `close`.
    pub fn open(gpa: Allocator, d: []const u8, options: Options) Error!*Animation {
        const a = try gpa.create(Animation);
        errdefer gpa.destroy(a);
        a.* = .{ .gpa = gpa, .budget = .{ .child = gpa, .left = options.limits.max_memory }, .options = options, .width = 0, .height = 0, .loops = 1, .player = .{ .still = null } };
        a.start(d) catch |e| {
            const why = a.budget.explain(e);
            a.release();
            return why;
        };
        return a;
    }

    /// Colours for the frames of an animated file.
    fn colors(a: *Animation, profile: ?[]u8, described: ?types.Raw.Described, space: types.Raw.Space) Error!void {
        const gpa = a.budget.allocator();
        defer if (profile) |p| gpa.free(p);
        if (!a.options.to_srgb) return;
        a.transform = transform(gpa, profile, described, space) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unusable => {
                a.color = .ignored;
                return;
            },
        };
        if (a.transform == null) return;
        a.color = .converted;
        a.shown = try gpa.alloc(u8, @as(usize, a.width) * a.height * 4);
    }

    fn start(a: *Animation, d: []const u8) Error!void {
        const c = context(&a.budget, a.options);
        switch (detect(d) orelse return error.Unsupported) {
            .png => if (try png.Player.init(c, d)) |p| {
                a.player = .{ .png = p };
                a.width = p.head.h.w;
                a.height = p.head.h.h;
                a.loops = p.head.animation.?[1];
                var raw: types.Raw = .{ .image = undefined };
                try p.head.describe(c, &raw);
                return a.colors(raw.icc, raw.described, p.head.space());
            },
            .gif => {
                const p = try gif.Player.init(c, d);
                a.player = .{ .gif = p };
                a.width = p.w;
                a.height = p.h;
                a.loops = p.loops;
                return;
            },
            .webp => if (try webp.Player.init(c, d)) |p| {
                a.player = .{ .webp = p };
                a.width = p.s.w;
                a.height = p.s.h;
                a.loops = p.s.loops;
                return a.colors(try p.profile(), null, .rgb);
            },
            .avif => if (try avif.Player.init(c, d)) |p| {
                a.player = .{ .avif = p };
                a.width = p.w;
                a.height = p.h;
                a.loops = p.loops;
                // The stream's own description, for a file that has no other, comes with the
                // first frame; it is not looked at.
                var raw: types.Raw = .{ .image = undefined };
                try p.describeTo(&raw);
                return a.colors(raw.icc, raw.described, .rgb);
            },
            .jpeg => {},
        }
        const image = try finish(c, d, a.options);
        a.player = .{ .still = image };
        a.color = image.color;
        a.width = image.width;
        a.height = image.height;
    }

    pub fn close(a: *Animation) void {
        a.release();
        a.gpa.destroy(a);
    }

    fn release(a: *Animation) void {
        const gpa = a.budget.allocator();
        if (a.transform) |t| t.deinit(gpa);
        gpa.free(a.shown);
        switch (a.player) {
            .png => |*p| p.deinit(),
            .gif => |*p| p.deinit(),
            .webp => |*p| p.deinit(),
            .avif => |*p| p.deinit(),
            .still => |*p| if (p.*) |*i| i.deinit(gpa),
        }
    }

    /// The next frame, or null after the last. After an error there are no more.
    pub fn next(a: *Animation) Error!?Frame {
        return a.step() catch |e| a.budget.explain(e);
    }

    fn step(a: *Animation) Error!?Frame {
        const size = @as(u64, a.width) * a.height;
        if (a.drawn > 0 and a.drawn + size > a.options.limits.max_animation_pixels) return error.TooLarge;
        var f = switch (a.player) {
            .still => |i| if (a.drawn == 0) Frame{ .pixels = i.?.pixels, .delay_ms = 0 } else null,
            inline .png, .gif, .webp, .avif => |*p| try p.next(),
        } orelse return null;
        a.drawn += size;
        if (a.transform) |t| {
            t.run(f.pixels, a.shown);
            f.pixels = a.shown;
        }
        return f;
    }
};

test {
    _ = @import("tests.zig");
}
