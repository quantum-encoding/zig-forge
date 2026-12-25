//! `filter`: what the property and the `filter` elements it names ask for, made into a plan, and
//! the plan carried out.
//!
//! A filter works in user space scaled to pixels, but not turned. The plan is made before
//! anything is drawn. It goes backwards from the pixels that will be seen to those that each
//! step needs, so that a region may be of any size.

const std = @import("std");
const zr = @import("zraster");
const geom = @import("geom.zig");
const doc = @import("doc.zig");
const values = @import("values.zig");
const render = @import("render.zig");
const shader = @import("shader.zig");
const server = @import("server.zig");
const picture = @import("picture.zig");
const effect = @import("effect.zig");
const Clip = @import("raster.zig").Clip;
const Renderer = render.Renderer;
const State = render.State;
const Canvas = render.Canvas;
const Error = render.Error;
const Box = geom.Box;
const Matrix = geom.Matrix;
const Id = doc.Id;
const Attr = doc.Attr;
const Allocator = std.mem.Allocator;

const nowhere: Clip = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };

/// What a step does, all lengths in pixels.
const Op = union(enum) {
    flood: zr.Pixel,
    image: Id,
    offset: [2]i64,
    tile,
    merge,
    pair: effect.Pair,
    point: effect.Point,
    lines: [2]effect.Line,
    shadow: struct { by: [2]i64, lines: [2]effect.Line, tint: effect.Point },
    displace: struct { scale: [2]f64, channels: [2]u2 },
    convolve: effect.Convolution,
    light: effect.Light,
    noise: effect.Noise,
};

/// The drawing itself, its alpha, or the result of a step.
const Input = union(enum) { source, alpha, step: u32 };

const Step = struct {
    op: Op,
    inputs: []const Input,
    /// In user space, and as pixels without and with the region's edges.
    sub: Box,
    cell: Clip,
    area: Clip,
    /// Whether it works, and leaves its result, in linear light.
    linear: bool,
    leaves: bool,
    want: Want = .{},
    uses: u32 = 0,
};

/// One entry of the property.
pub const Stage = struct {
    region: Box,
    steps: []Step,
    /// The `filter` element.
    id: ?Id,
    area: Clip = nowhere,
};

pub const Plan = struct {
    stages: []Stage,
    /// From user space to the pixels that the filter works on, and from those to the canvas.
    to: Matrix,
    on: Matrix,
    /// Bytes of the plan itself, which `release` gives back.
    taken: u64,

    pub fn release(p: *const Plan, r: *Renderer) void {
        r.memory.* += p.taken;
    }

    pub fn region(p: *const Plan) Box {
        return p.stages[p.stages.len - 1].region;
    }

    /// The pixels of the drawing that are needed to show `seen` of the canvas.
    pub fn source(p: *Plan, r: *const Renderer, seen: Clip) Clip {
        const back = p.on.invert() orelse return nowhere;
        var part = Clip.around(back.box(seen.box()));
        if (!p.on.axisAligned()) part = effect.grow(part, .{ 1, 1 });
        var want: Want = .{ .need = part, .limit = effect.grow(part, .{ r.reach, r.reach }) };
        var i = p.stages.len;
        while (i > 0) {
            i -= 1;
            want = needs(&p.stages[i], p.to, want, r.reach);
        }
        return want.need;
    }
};

/// Pixels that are asked for. Whatever the radius, none are looked at outside of `limit`.
const Want = struct {
    need: Clip = nowhere,
    limit: Clip = nowhere,

    /// A part that lies too far from the others is left out: one picture has to hold them all.
    fn add(w: *Want, need: Clip, limit: Clip, area: Clip, reach: i64) void {
        const c = need.intersect(limit).intersect(area);
        if (c.isEmpty()) return;
        const all = effect.join(w.need, c);
        const most = @max(c.width(), c.height(), 3 * reach);
        if (!w.need.isEmpty() and (all.width() > most or all.height() > most)) return;
        w.need = all;
        w.limit = effect.join(w.limit, limit);
    }
};

/// Work backwards through the steps. Gives what the first of them need of the drawing.
fn needs(s: *Stage, to: Matrix, want: Want, reach: i64) Want {
    s.area = Clip.around(to.box(s.region));
    var first: Want = .{};
    if (s.steps.len == 0) return first;
    for (s.steps) |*q| q.area = q.cell.intersect(s.area);
    const last = &s.steps[s.steps.len - 1];
    last.want.add(want.need, want.limit, last.area, reach);
    last.uses = 1;
    var i = s.steps.len;
    while (i > 0) {
        i -= 1;
        const q = &s.steps[i];
        const need = q.want.need;
        if (need.isEmpty()) continue;
        for (q.inputs) |in| {
            const cell = switch (in) {
                .step => |k| s.steps[k].cell,
                else => s.area,
            };
            var limit = q.want.limit;
            const c = switch (q.op) {
                .lines => |l| effect.grow(need, .{ l[0].reach(), l[1].reach() }),
                .offset => |by| moved: {
                    limit = effect.shift(limit, .{ -by[0], -by[1] });
                    break :moved effect.shift(need, .{ -by[0], -by[1] });
                },
                .shadow => need,
                .displace => |v| effect.grow(need, .{ far(v.scale[0]), far(v.scale[1]) }),
                .light => effect.grow(need, .{ 1, 1 }),
                .convolve => |v| if (v.edge == .none or v.edge == .duplicate) effect.grow(need, .{ v.size[0], v.size[1] }) else q.area,
                .tile => tile: {
                    const part = effect.repeated(need, cell);
                    // All of a cell that is not too large, wherever it lies.
                    limit = part;
                    limit.x1 = part.x0 +| @as(i32, @intCast(@min(1 << 29, need.width() + 2 * reach)));
                    limit.y1 = part.y0 +| @as(i32, @intCast(@min(1 << 29, need.height() + 2 * reach)));
                    break :tile part;
                },
                else => need,
            };
            const of = if (in == .step) &s.steps[in.step].want else &first;
            const area = if (in == .step) s.steps[in.step].area else s.area;
            if (in == .step) s.steps[in.step].uses += 1;
            of.add(c, limit, area, reach);
            if (q.op == .shadow) {
                const w = q.op.shadow;
                const back = [2]i64{ -w.by[0], -w.by[1] };
                of.add(effect.grow(effect.shift(need, back), .{ w.lines[0].reach(), w.lines[1].reach() }), effect.shift(limit, back), area, reach);
            }
        }
    }
    return first;
}

fn far(scale: f64) i64 {
    return @intFromFloat(@min(@abs(scale), 1e9) / 2 + 1);
}

// ---- reading ------------------------------------------------------------------------------------

/// What `filter` asks for: nothing, something that cannot be done, which hides the element, or
/// a plan, which lives in `arena`. `box` is the object bounding box.
pub const Asked = union(enum) { nothing, hidden, plan: Plan };

pub noinline fn read(r: *Renderer, arena: Allocator, id: Id, st: State, box: Box) Error!Asked {
    const text = r.d.get(id, .filter) orelse return .nothing;
    try r.work.spend(@as(u64, text.len) * 8);
    const s = st.m.scales();
    if (!(s[0] > 0 and s[1] > 0)) return .hidden;
    // As the reference does it: what is left of the matrix once lengths are taken out, with the
    // origin where it is. Then the pixels of the two agree unless there is a rotation.
    const on: Matrix = .{ .a = st.m.a / s[0], .b = st.m.b / s[0], .c = st.m.c / s[1], .d = st.m.d / s[1] };
    const back = on.invert() orelse return .hidden;
    var to = back.mul(st.m);
    to = .{ .a = s[0], .d = s[1], .e = to.e, .f = to.f };
    var reader: Reader = .{ .r = r, .a = arena, .st = st, .box = box, .to = to };
    var kept = false;
    defer if (!kept) {
        r.memory.* += reader.taken;
    };
    var stages: std.ArrayList(Stage) = .empty;
    var bad = false;
    var n: values.Scanner = .{ .s = text };
    while (!n.done()) {
        try r.work.spend(500);
        try reader.take(@sizeOf(Stage) + @sizeOf(Step));
        const from = n.i;
        const name = n.word();
        if (from == 0 and std.mem.eql(u8, name, "none") and n.done()) return .nothing;
        if (!n.take('(')) return .nothing;
        n.space();
        if (std.mem.eql(u8, name, "url")) {
            const end = std.mem.indexOfScalarPos(u8, text, n.i, ')') orelse return .nothing;
            n.i = end + 1;
            const at = r.d.byId(values.url(text[from..n.i]) orelse return .nothing);
            // What is drawn for a filter does not go through it again.
            if (at) |k| if (std.mem.indexOfScalar(Id, r.active.items, k) != null) return .nothing;
            if (if (at) |k| try reader.element(k) else null) |stage| {
                for (stage.steps) |q| if (q.op == .image and r.d.target(q.op.image) == id) return .nothing;
                try stages.append(arena, stage);
            } else bad = true;
            continue;
        }
        const f = std.meta.stringToEnum(Function, name) orelse return .nothing;
        const op = (try reader.function(f, &n)) orelse return .nothing;
        n.space();
        if (!n.take(')')) return .nothing;
        if (!box.solid()) continue;
        const by: f64 = if (f == .blur or f == .@"drop-shadow") 0.5 else 0.1;
        const region = Matrix.onto(box).box(.xywh(-by, -by, 1 + 2 * by, 1 + 2 * by));
        const steps = try arena.alloc(Step, 1);
        steps[0] = .{ .op = op, .inputs = &.{.source}, .sub = region, .cell = .around(to.box(region)), .area = nowhere, .linear = false, .leaves = false };
        try stages.append(arena, .{ .region = region, .steps = steps, .id = null });
    }
    if (stages.items.len == 0) return if (bad) .hidden else .nothing;
    kept = true;
    return .{ .plan = .{ .stages = stages.items, .to = to, .on = on, .taken = reader.taken } };
}

const Function = enum { blur, @"drop-shadow", brightness, contrast, grayscale, @"hue-rotate", invert, opacity, saturate, sepia };

const Reader = struct {
    r: *Renderer,
    a: Allocator,
    st: State,
    box: Box,
    to: Matrix,
    /// What one stands for in the attributes of primitives.
    unit: [2]f64 = .{ 1, 1 },
    taken: u64 = 0,

    /// Pay for `bytes` in the arena, and as many again for lists that had to move.
    fn take(q: *Reader, bytes: usize) error{TooComplex}!void {
        const n = @as(u64, bytes) * 3;
        if (n > q.r.memory.*) return error.TooComplex;
        q.r.memory.* -= n;
        q.taken += n;
    }

    // ---- functions ------------------------------------------------------------------------------

    fn function(q: *Reader, f: Function, n: *values.Scanner) Error!?Op {
        const none = n.peek() == ')';
        switch (f) {
            .blur => {
                const s = if (none) 0 else q.lengthIn(n) orelse return null;
                return if (s < 0) null else .{ .lines = q.blur(.{ s, s }) };
            },
            .@"drop-shadow" => {
                var color = q.colorIn(n);
                const x = q.lengthIn(n) orelse return null;
                const y = q.lengthIn(n) orelse return null;
                const s = q.lengthIn(n) orelse 0;
                if (s < 0) return null;
                if (color == null) color = q.colorIn(n);
                return .{ .shadow = .{ .by = q.shift(.{ x, y }), .lines = q.blur(.{ s, s }), .tint = tint(color orelse q.st.style.color, 1, false) } };
            },
            .@"hue-rotate" => {
                if (none) return .{ .point = .{ .matrix = hue(0) } };
                const v = n.number() orelse return null;
                const units = std.StaticStringMap(f64).initComptime(.{ .{ "deg", 1 }, .{ "grad", 0.9 }, .{ "rad", 180.0 / std.math.pi }, .{ "turn", 360 } });
                const k = units.get(n.word()) orelse (if (v == 0) 1 else return null);
                return .{ .point = .{ .matrix = hue(v * k) } };
            },
            else => {},
        }
        const from = n.i;
        const v: f32 = if (none) 1 else @floatCast((n.number() orelse return null) / @as(f64, if (n.take('%')) 100 else 1));
        if (v < 0 or (!none and n.s[from] == '-')) return null;
        const part = 1 - @min(1, v);
        return switch (f) {
            .brightness => try q.linear(v, 0),
            .contrast => try q.linear(v, 0.5 - 0.5 * v),
            .invert => try q.linear(1 - 2 * @min(1, v), @min(1, v)),
            .opacity => .{ .point = .{ .matrix = .{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, @min(1, v), 0 } } },
            .saturate => .{ .point = .{ .matrix = saturate(v) } },
            .grayscale => .{ .point = .{ .matrix = mix(.{ 0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722, 0.2126, 0.7152, 0.0722 }, part) } },
            .sepia => .{ .point = .{ .matrix = mix(.{ 0.393, 0.769, 0.189, 0.349, 0.686, 0.168, 0.272, 0.534, 0.131 }, part) } },
            else => unreachable,
        };
    }

    /// The same straight line for red, green and blue.
    fn linear(_: *Reader, slope: f32, start: f32) Error!Op {
        return .{ .point = .{ .matrix = .{ slope, 0, 0, 0, start, 0, slope, 0, 0, start, 0, 0, slope, 0, start, 0, 0, 0, 1, 0 } } };
    }

    fn lengthIn(q: *Reader, n: *values.Scanner) ?f64 {
        n.space();
        const at = n.i;
        const l = n.length() orelse return null;
        if (l.unit == .percent) {
            n.i = at;
            return null;
        }
        n.space();
        return if (l.unit == .rem) l.v * q.r.d.rem else l.resolve(0, q.st.style.font_size);
    }

    fn colorIn(q: *Reader, n: *values.Scanner) ?values.Color {
        n.space();
        const at = n.i;
        if (std.ascii.eqlIgnoreCase(n.word(), "currentColor")) return q.st.style.color;
        n.i = at;
        return values.scanColor(n) orelse {
            n.i = at;
            return null;
        };
    }

    // ---- elements -------------------------------------------------------------------------------

    /// Null if it cannot be used.
    fn element(q: *Reader, id: Id) Error!?Stage {
        const r = q.r;
        const d = r.d;
        try r.visit(id);
        if (d.tags[id] != .filter) return null;
        const style = try r.styleAt(id, q.st.viewport);
        var st = q.st;
        st.style = style;
        const by_box = try server.byBox(r, id, .filterUnits, true);
        const start: values.Length = .{ .v = -10, .unit = .percent };
        const size: values.Length = .{ .v = 120, .unit = .percent };
        var region: Box = .xywh(
            (try server.coordinate(r, id, .x, by_box, st, start)).?,
            (try server.coordinate(r, id, .y, by_box, st, start)).?,
            (try server.coordinate(r, id, .width, by_box, st, size)).?,
            (try server.coordinate(r, id, .height, by_box, st, size)).?,
        );
        if (!region.solid()) return null;
        if (by_box) {
            if (!q.box.solid()) return null;
            region = Matrix.onto(q.box).box(region);
            if (!region.solid()) return null;
        }
        const inner = try server.byBox(r, id, .primitiveUnits, false);
        if (inner and !q.box.solid()) return null;
        q.unit = if (inner) .{ q.box.width(), q.box.height() } else .{ 1, 1 };
        // The primitives come from the first in the chain that has any.
        var chain: server.Chain = .{ .r = r, .at = id };
        const holder = while (try chain.next()) |at| {
            if (d.tags[at] != .filter) return null;
            if (d.first[at] != doc.none) break at;
        } else return null;
        var steps: std.ArrayList(Step) = .empty;
        var names: std.StringHashMapUnmanaged(u32) = .empty;
        var it = d.children(holder);
        while (it.next()) |k| {
            try r.visit(k);
            try r.work.spend(500);
            const t = d.tags[k];
            if (!primitive(t)) continue;
            try q.take(@sizeOf(Step) + @sizeOf(?Canvas) + 64);
            const s = try r.styleAt(k, st.viewport);
            var step: Step = .{ .op = undefined, .inputs = &.{}, .sub = undefined, .cell = undefined, .area = nowhere, .linear = s.linear_filters, .leaves = s.linear_filters };
            var inputs: std.ArrayList(Input) = .empty;
            const last = steps.items.len;
            switch (t) {
                .feFlood, .feImage, .feTurbulence => {},
                .feMerge => {
                    var m = d.children(k);
                    while (m.next()) |c| {
                        try r.visit(c);
                        try q.take(@sizeOf(Input));
                        if (d.tags[c] == .feMergeNode) try inputs.append(q.a, input(d.get(c, .in), &names, last));
                    }
                },
                else => {
                    try inputs.append(q.a, input(d.get(k, .in), &names, last));
                    if (t == .feBlend or t == .feComposite or t == .feDisplacementMap) try inputs.append(q.a, input(d.get(k, .in2), &names, last));
                },
            }
            step.inputs = inputs.items;
            step.sub = q.subregion(k, t, step.inputs, steps.items, region, inner, st);
            step.cell = .around(if (step.sub.solid()) q.to.box(step.sub) else .{});
            step.op = try q.operation(k, t, s, &step, st);
            switch (step.op) {
                .flood, .image => {
                    step.linear = false;
                    step.leaves = false;
                },
                // Pixels are moved, and keep their colours.
                .offset, .tile => {
                    step.linear = left(step.inputs[0], steps.items);
                    step.leaves = step.linear;
                },
                .displace => step.leaves = left(step.inputs[0], steps.items),
                else => {},
            }
            try steps.append(q.a, step);
            if (d.get(k, .result)) |name| if (name.len > 0) try names.put(q.a, name, @intCast(last));
        }
        if (steps.items.len == 0) return null;
        return .{ .region = region, .steps = steps.items, .id = id };
    }

    fn subregion(q: *Reader, k: Id, t: doc.Tag, inputs: []const Input, steps: []const Step, region: Box, inner: bool, st: State) Box {
        var from: Box = .{};
        for (inputs) |i| switch (i) {
            .step => |n| from = from.join(steps[n].sub),
            else => from = from.join(region),
        };
        if (t == .feTile or inputs.len == 0) from = region;
        const without = [4]f64{ from.x0, from.y0, from.width(), from.height() };
        var v: [4]f64 = undefined;
        for (&v, [_]Attr{ .x, .y, .width, .height }, without, 0..) |*o, name, w, i| {
            const l = q.r.d.length(k, name) orelse {
                o.* = w;
                continue;
            };
            o.* = if (inner) l.resolve(1, st.style.font_size) * q.unit[i % 2] + if (i == 0) q.box.x0 else if (i == 1) q.box.y0 else 0 else l.resolve(st.viewport[i % 2], st.style.font_size);
        }
        // Without an area it is not used at all.
        return if (v[2] > 0 and v[3] > 0) .xywh(v[0], v[1], v[2], v[3]) else .{};
    }

    fn operation(q: *Reader, k: Id, t: doc.Tag, s: *const @import("style.zig").Style, step: *const Step, st: State) Error!Op {
        const d = q.r.d;
        _ = st;
        switch (t) {
            .feFlood => {
                const c = q.flood(k, s);
                return .{ .flood = shader.solid(c[0], c[1]) };
            },
            .feImage => return .{ .image = k },
            .feOffset => return .{ .offset = q.shift(.{ q.number(k, .dx, 0) * q.unit[0], q.number(k, .dy, 0) * q.unit[1] }) },
            .feTile => return .tile,
            .feMerge => return .merge,
            .feBlend => return .{ .pair = .{ .blend = blk: {
                const mode = std.meta.stringToEnum(shader.Blend, d.get(k, .mode) orelse "normal") orelse .normal;
                break :blk if (mode == .@"plus-lighter") .normal else mode;
            } } },
            .feComposite => {
                const name = d.get(k, .operator) orelse "over";
                if (std.mem.eql(u8, name, "arithmetic")) {
                    var v: [4]f32 = undefined;
                    for (&v, [_]Attr{ .k1, .k2, .k3, .k4 }) |*o, a| o.* = @floatCast(q.number(k, a, 0));
                    return .{ .pair = .{ .composite = .{ .arithmetic = v } } };
                }
                inline for (.{ "in", "out", "atop", "xor", "lighter" }) |w| {
                    if (std.mem.eql(u8, name, w)) return .{ .pair = .{ .composite = @field(effect.Composite, w) } };
                }
                return .{ .pair = .{ .composite = .over } };
            },
            .feColorMatrix => return .{ .point = .{ .matrix = try q.colorMatrix(k) } },
            .feComponentTransfer => return .{ .point = .{ .transfer = try q.transfer(k) } },
            .feGaussianBlur => return .{ .lines = q.blur(q.two(k, .stdDeviation, 0)) },
            .feDropShadow => {
                const c = q.flood(k, s);
                return .{ .shadow = .{
                    .by = q.shift(.{ q.number(k, .dx, 2) * q.unit[0], q.number(k, .dy, 2) * q.unit[1] }),
                    .lines = q.blur(q.two(k, .stdDeviation, 2)),
                    .tint = tint(c[0], c[1], step.linear),
                } };
            },
            .feMorphology => {
                const v = q.two(k, .radius, 0);
                if (!(v[0] > 0 and v[1] > 0)) return .{ .offset = .{ 0, 0 } };
                const most = std.mem.eql(u8, d.get(k, .operator) orelse "", "dilate");
                var l: [2]effect.Line = undefined;
                for (&l, v, [2]f64{ q.to.a, q.to.d }) |*o, w, scale| {
                    const n: i64 = @intFromFloat(@round(@min(1e9, w * scale)));
                    o.* = if (n == 0) .keep else if (most) .{ .most = n } else .{ .least = n };
                }
                return .{ .lines = l };
            },
            .feDisplacementMap => {
                const scale = q.number(k, .scale, 0) * (q.unit[0] + q.unit[1]) / 2;
                var c: [2]u2 = undefined;
                for (&c, [_]Attr{ .xChannelSelector, .yChannelSelector }) |*o, a| o.* = @intFromEnum(std.meta.stringToEnum(enum(u2) { R, G, B, A }, d.get(k, a) orelse "A") orelse .A);
                return .{ .displace = .{ .scale = .{ scale * q.to.a, scale * q.to.d }, .channels = c } };
            },
            .feConvolveMatrix => return if (try q.convolution(k)) |c| .{ .convolve = c } else .{ .offset = .{ 0, 0 } },
            .feDiffuseLighting, .feSpecularLighting => return if (try q.light(k, t, s, step.linear)) |l| .{ .light = l } else .{ .flood = 0 },
            .feTurbulence => {
                var v = pairOf(d.get(k, .baseFrequency) orelse "") orelse [2]f64{ 0, 0 };
                if (!(v[0] >= 0 and v[1] >= 0)) v = .{ 0, 0 };
                const octaves = @round(q.number(k, .numOctaves, 1));
                return .{ .noise = .{
                    .frequency = .{ v[0] / q.to.a, v[1] / q.to.d },
                    .octaves = if (octaves < 0) 1 else @intFromFloat(@min(octaves, effect.Noise.max_octaves)),
                    .seed = @trunc(q.number(k, .seed, 0)),
                    .stitch = if (std.mem.eql(u8, d.get(k, .stitchTiles) orelse "", "stitch") and !step.cell.isEmpty()) step.cell else null,
                    .fractal = std.mem.eql(u8, d.get(k, .type) orelse "", "fractalNoise"),
                    .origin = .{ q.to.e, q.to.f },
                } };
            },
            else => unreachable,
        }
    }

    fn number(q: *Reader, k: Id, name: Attr, without: f64) f64 {
        return q.r.d.number(k, name) orelse without;
    }

    /// One or two numbers, in units.
    fn two(q: *Reader, k: Id, name: Attr, without: f64) [2]f64 {
        const v = pairOf(q.r.d.get(k, name) orelse "") orelse [2]f64{ without, without };
        return .{ v[0] * q.unit[0], v[1] * q.unit[1] };
    }

    fn shift(q: *Reader, v: [2]f64) [2]i64 {
        return .{ @intFromFloat(@round(std.math.clamp(v[0] * q.to.a, -1e9, 1e9))), @intFromFloat(@round(std.math.clamp(v[1] * q.to.d, -1e9, 1e9))) };
    }

    fn blur(q: *Reader, v: [2]f64) [2]effect.Line {
        return .{ .blur(v[0] * q.to.a), .blur(v[1] * q.to.d) };
    }

    fn colorOf(q: *Reader, k: Id, name: Attr, s: *const @import("style.zig").Style, without: values.Color) values.Color {
        const text = q.r.d.get(k, name) orelse return without;
        if (std.ascii.eqlIgnoreCase(text, "currentColor")) return s.color;
        return values.color(text) orelse without;
    }

    fn flood(q: *Reader, k: Id, s: *const @import("style.zig").Style) struct { values.Color, f64 } {
        return .{ q.colorOf(k, .@"flood-color", s, .black), values.opacity(q.r.d.get(k, .@"flood-opacity") orelse "1") orelse 1 };
    }

    /// At most `most` numbers, or null if there is anything else in the text or more of them.
    fn list(q: *Reader, text: []const u8, most: usize) Error!?[]f32 {
        try q.r.work.spend(@as(u64, text.len) * 8);
        // A number and what parts it from the next are two letters.
        try q.take(@min(text.len / 2 + 1, most) * @sizeOf(f32));
        var out: std.ArrayList(f32) = .empty;
        var n: values.Scanner = .{ .s = text };
        while (!n.done()) {
            if (out.items.len == most) return null;
            try out.append(q.a, @floatCast(n.number() orelse return null));
            _ = n.separator();
        }
        return out.items;
    }

    fn colorMatrix(q: *Reader, k: Id) Error![20]f32 {
        const same = [20]f32{ 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0 };
        const text = q.r.d.get(k, .values);
        const kind = q.r.d.get(k, .type) orelse "matrix";
        if (std.mem.eql(u8, kind, "luminanceToAlpha")) {
            var m: [20]f32 = @splat(0);
            m[15..18].* = .{ 0.2126, 0.7152, 0.0722 };
            return m;
        }
        const v = try q.list(text orelse return same, 20) orelse return same;
        if (std.mem.eql(u8, kind, "saturate")) return if (v.len > 0) saturate(v[0]) else same;
        if (std.mem.eql(u8, kind, "hueRotate")) return if (v.len > 0) hue(v[0]) else same;
        return if (v.len == 20) v[0..20].* else same;
    }

    fn transfer(q: *Reader, k: Id) Error!*const [4][256]f32 {
        const d = q.r.d;
        try q.take(@sizeOf([4][256]f32));
        const t = try q.a.create([4][256]f32);
        for (t) |*c| for (c, 0..) |*o, i| {
            o.* = @as(f32, @floatFromInt(i)) / 255;
        };
        var it = d.children(k);
        while (it.next()) |c| {
            try q.r.visit(c);
            const channel = &t[
                switch (d.tags[c]) {
                    .feFuncR => 0,
                    .feFuncG => 1,
                    .feFuncB => 2,
                    .feFuncA => 3,
                    else => continue,
                }
            ];
            const kind = std.meta.stringToEnum(enum { identity, table, discrete, linear, gamma }, d.get(c, .type) orelse continue) orelse continue;
            // The last of a kind counts, whatever came before.
            const v: []const f32 = if (kind == .table or kind == .discrete) (try q.list(d.get(c, .tableValues) orelse "", std.math.maxInt(usize)) orelse &.{}) else &.{};
            const g = [5]f32{ @floatCast(q.number(c, .slope, 1)), @floatCast(q.number(c, .intercept, 0)), @floatCast(q.number(c, .amplitude, 1)), @floatCast(q.number(c, .exponent, 1)), @floatCast(q.number(c, .offset, 0)) };
            try q.r.work.spend(256 * 40);
            for (channel, 0..) |*o, i| {
                const x = @as(f32, @floatFromInt(i)) / 255;
                o.* = switch (kind) {
                    .identity => x,
                    .table => if (v.len == 0) x else blk: {
                        // Whole numbers, so that a value on a border is not taken for one before it.
                        const j = @min(i * (v.len - 1) / 255, v.len -| 2);
                        const from = v[j];
                        const next = v[@min(j + 1, v.len - 1)];
                        const rest = @as(f32, @floatFromInt(i * (v.len - 1) - j * 255)) / 255;
                        break :blk from + (next - from) * rest;
                    },
                    .discrete => if (v.len == 0) x else v[@min(i * v.len / 255, v.len - 1)],
                    .linear => x * g[0] + g[1],
                    .gamma => g[2] * std.math.pow(f32, x, g[3]) + g[4],
                };
            }
        }
        return t;
    }

    /// Null if it leaves the picture as it is.
    fn convolution(q: *Reader, k: Id) Error!?effect.Convolution {
        const d = q.r.d;
        var size = [2]u32{ 3, 3 };
        if (pairOf(d.get(k, .order) orelse "")) |v| if (v[0] >= 1 and v[1] >= 1) {
            size = .{ @intFromFloat(@min(v[0], 65535)), @intFromFloat(@min(v[1], 65535)) };
        };
        const count = @as(usize, size[0]) * size[1];
        const v = try q.list(d.get(k, .kernelMatrix) orelse "", count) orelse return null;
        if (v.len != count) return null;
        var sum: f64 = 0;
        for (v) |w| sum += w;
        const given = q.number(k, .divisor, 0);
        const by = if (given != 0) given else if (sum != 0) sum else 1;
        std.mem.reverse(f32, v);
        for (v) |*w| w.* = @floatCast(w.* / by);
        var target: [2]u32 = undefined;
        for (&target, [_]Attr{ .targetX, .targetY }, size) |*o, name, n| {
            const t = @trunc(q.number(k, name, -1));
            o.* = if (t >= 0 and t < @as(f64, @floatFromInt(n))) @intFromFloat(t) else n / 2;
        }
        return .{
            .size = size,
            .weights = v,
            .target = target,
            .bias = @floatCast(q.number(k, .bias, 0)),
            .edge = std.meta.stringToEnum(effect.Edge, d.get(k, .edgeMode) orelse "duplicate") orelse .duplicate,
            .keep_alpha = std.mem.eql(u8, d.get(k, .preserveAlpha) orelse "", "true"),
        };
    }

    fn light(q: *Reader, k: Id, t: doc.Tag, s: *const @import("style.zig").Style, linear_: bool) Error!?effect.Light {
        const d = q.r.d;
        var it = d.children(k);
        const at = while (it.next()) |c| {
            try q.r.visit(c);
            switch (d.tags[c]) {
                .feDistantLight, .fePointLight, .feSpotLight => break c,
                else => {},
            }
        } else return null;
        const c = q.colorOf(k, .@"lighting-color", s, .white);
        var l: effect.Light = .{
            .kind = if (t == .feDiffuseLighting) .{ .diffuse = q.small(k, .diffuseConstant, 1) } else .{ .specular = .{ q.small(k, .specularConstant, 1), q.small(k, .specularExponent, 1) } },
            .surface = q.small(k, .surfaceScale, 1),
            .color = .{ channelOf(c.r, linear_), channelOf(c.g, linear_), channelOf(c.b, linear_) },
            .from = undefined,
            .scale = .{ @floatCast(q.to.a), @floatCast(q.to.d) },
            .origin = .{ @floatCast(q.to.e), @floatCast(q.to.f) },
        };
        const place = @Vector(3, f32){ q.small(at, .x, 0), q.small(at, .y, 0), q.small(at, .z, 0) };
        switch (d.tags[at]) {
            .feDistantLight => {
                const turn = q.small(at, .azimuth, 0) * std.math.rad_per_deg;
                const up = q.small(at, .elevation, 0) * std.math.rad_per_deg;
                l.from = .{ .distant = .{ @cos(turn) * @cos(up), @sin(turn) * @cos(up), @sin(up) } };
            },
            .fePointLight => l.from = .{ .point = place },
            else => {
                const v = @Vector(3, f32){ q.small(at, .pointsAtX, 0), q.small(at, .pointsAtY, 0), q.small(at, .pointsAtZ, 0) } - place;
                const n = @sqrt(@reduce(.Add, v * v));
                l.from = .{ .spot = .{
                    .at = place,
                    .to = if (n > 0) v / @as(@Vector(3, f32), @splat(n)) else @splat(0),
                    .exponent = q.small(at, .specularExponent, 1),
                    .limit = if (d.number(at, .limitingConeAngle)) |a| @floatCast(@cos(a * std.math.rad_per_deg)) else null,
                } };
            },
        }
        return l;
    }

    fn small(q: *Reader, k: Id, name: Attr, without: f32) f32 {
        return @floatCast(std.math.clamp(q.number(k, name, without), -1e9, 1e9));
    }
};

fn primitive(t: doc.Tag) bool {
    return switch (t) {
        .feBlend, .feColorMatrix, .feComponentTransfer, .feComposite, .feConvolveMatrix, .feDiffuseLighting, .feDisplacementMap, .feDropShadow, .feFlood, .feGaussianBlur, .feImage, .feMerge, .feMorphology, .feOffset, .feSpecularLighting, .feTile, .feTurbulence => true,
        else => false,
    };
}

/// A name that is not known stands for the step before, as does none at all.
fn input(name: ?[]const u8, names: *const std.StringHashMapUnmanaged(u32), last: usize) Input {
    const before: Input = if (last == 0) .source else .{ .step = @intCast(last - 1) };
    const v = name orelse return before;
    if (std.mem.eql(u8, v, "SourceAlpha")) return .alpha;
    for ([_][]const u8{ "SourceGraphic", "BackgroundImage", "BackgroundAlpha", "FillPaint", "StrokePaint" }) |w| if (std.mem.eql(u8, v, w)) return .source;
    return if (names.get(v)) |i| .{ .step = i } else before;
}

fn left(i: Input, steps: []const Step) bool {
    return switch (i) {
        .step => |n| steps[n].leaves,
        else => false,
    };
}

fn pairOf(text: []const u8) ?[2]f64 {
    var n: values.Scanner = .{ .s = text };
    n.space();
    const a = n.number() orelse return null;
    if (n.done()) return .{ a, a };
    _ = n.separator();
    const b = n.number() orelse return null;
    return if (n.done()) .{ a, b } else null;
}

fn channelOf(v: u8, linear: bool) f32 {
    const x = @as(f32, @floatFromInt(v)) / 255;
    return if (linear) server.toLinear(x) else x;
}

/// Alpha in one colour.
fn tint(c: values.Color, opacity: f64, linear: bool) effect.Point {
    var m: [20]f32 = @splat(0);
    m[4] = channelOf(c.r, linear);
    m[9] = channelOf(c.g, linear);
    m[14] = channelOf(c.b, linear);
    m[18] = @floatCast(c.a * opacity);
    return .{ .matrix = m };
}

fn saturate(s: f32) [20]f32 {
    return mix(.{ 0.213, 0.715, 0.072, 0.213, 0.715, 0.072, 0.213, 0.715, 0.072 }, s);
}

/// Between a matrix for red, green and blue, at 0, and none, at 1.
fn mix(m: [9]f32, k: f32) [20]f32 {
    var out: [20]f32 = @splat(0);
    out[18] = 1;
    for (0..3) |i| for (0..3) |j| {
        out[i * 5 + j] = m[i * 3 + j] * (1 - k) + if (i == j) k else 0;
    };
    return out;
}

fn hue(degrees: f64) [20]f32 {
    const c: f32 = @floatCast(@cos(degrees * std.math.rad_per_deg));
    const s: f32 = @floatCast(@sin(degrees * std.math.rad_per_deg));
    const a = [9]f32{ 0.213, 0.715, 0.072, 0.213, 0.715, 0.072, 0.213, 0.715, 0.072 };
    const b = [9]f32{ 0.787, -0.715, -0.072, -0.213, 0.285, -0.072, -0.213, -0.715, 0.928 };
    const e = [9]f32{ -0.213, -0.715, 0.928, 0.143, 0.140, -0.283, -0.787, 0.715, 0.072 };
    var out: [20]f32 = @splat(0);
    out[18] = 1;
    for (0..9) |i| out[i / 3 * 5 + i % 3] = a[i] + c * b[i] + s * e[i];
    return out;
}

// ---- carrying out -------------------------------------------------------------------------------

/// Put the filtered drawing on `out`. Takes `source` over.
pub noinline fn run(r: *Renderer, p: *Plan, source: ?Canvas, st: State, out: *const Canvas) Error!void {
    var now = source;
    defer if (now) |*c| r.drop(c);
    for (p.stages) |*s| {
        if (s.id) |id| if (!try r.enter(id)) return;
        defer if (s.id != null) r.leave();
        const next = try carryOut(r, s, p.to, if (now) |*c| c else null, st);
        if (now) |*c| r.drop(c);
        now = next;
    }
    const c = if (now) |*c| c else return;
    if (p.on.a == 1 and p.on.d == 1 and p.on.axisAligned()) return r.composite(c, out, 1, .normal);
    const back = p.on.mul(.translate(@floatFromInt(c.clip.x0), @floatFromInt(c.clip.y0))).invert() orelse return;
    try r.bitmap(c, back, p.on, out);
}

/// The result of the last step, or null if nothing of it is seen.
noinline fn carryOut(r: *Renderer, s: *Stage, to: Matrix, source: ?*const Canvas, st: State) Error!?Canvas {
    const made = try r.gpa.alloc(?Canvas, s.steps.len);
    defer r.gpa.free(made);
    @memset(made, null);
    defer for (made) |*m| if (m.*) |*c| r.drop(c);
    for (s.steps, made) |*q, *m| {
        if (q.want.need.isEmpty()) continue;
        m.* = try r.layer(q.want.need);
        try one(r, s, q, to, source, made, st, &m.*.?);
        for (q.inputs) |i| if (i == .step) {
            const k = i.step;
            s.steps[k].uses -= 1;
            if (s.steps[k].uses == 0) if (made[k]) |*c| {
                r.drop(c);
                made[k] = null;
            };
        };
    }
    const last = &made[made.len - 1];
    if (last.*) |*c| if (s.steps[made.len - 1].leaves) {
        try r.work.spend(c.surface.pixels.len * 8);
        effect.convert(c.surface.pixels, false);
    };
    defer last.* = null;
    return last.*;
}

fn one(r: *Renderer, s: *const Stage, q: *const Step, to: Matrix, source: ?*const Canvas, made: []const ?Canvas, st: State, out: *const Canvas) Error!void {
    const Get = struct {
        s: *const Stage,
        source: ?*const Canvas,
        made: []const ?Canvas,
        fn get(g: @This(), i: Input, linear: bool) effect.Source {
            return switch (i) {
                .source => .{ .canvas = g.source, .want = linear },
                .alpha => .{ .canvas = g.source, .alpha = true },
                .step => |k| .{ .canvas = if (g.made[k]) |*c| c else null, .linear = g.s.steps[k].leaves, .want = linear },
            };
        }
    };
    const g: Get = .{ .s = s, .source = source, .made = made };
    switch (q.op) {
        .flood => |p| for (0..out.clip.height()) |i| @memset(out.row(out.clip.y0 + @as(i32, @intCast(i)), out.clip.x0, out.clip.x1), p),
        .image => |id| try image(r, id, q, to, st, out),
        .offset => |by| try effect.offset(r, by, g.get(q.inputs[0], q.linear), out),
        .tile => try effect.tile(r, switch (q.inputs[0]) {
            .step => |k| s.steps[k].cell,
            else => s.area,
        }, g.get(q.inputs[0], q.linear), out),
        .merge => for (q.inputs) |i| try effect.over(r, g.get(i, q.linear), out),
        .pair => |op| try effect.pair(r, op, g.get(q.inputs[0], q.linear), g.get(q.inputs[1], q.linear), out),
        .point => |op| try effect.point(r, op, g.get(q.inputs[0], q.linear), out),
        .lines => |l| try effect.lines(r, l[0], l[1], g.get(q.inputs[0], q.linear), out),
        .shadow => |w| {
            const in = g.get(q.inputs[0], q.linear);
            var soft = try r.layer(effect.shift(out.clip, .{ -w.by[0], -w.by[1] }));
            defer r.drop(&soft);
            try effect.lines(r, w.lines[0], w.lines[1], in, &soft);
            try effect.point(r, w.tint, .{ .canvas = &soft }, &soft);
            try effect.offset(r, w.by, .{ .canvas = &soft }, out);
            try effect.over(r, in, out);
        },
        .displace => |v| try effect.displace(r, v.scale, v.channels, g.get(q.inputs[0], q.leaves), g.get(q.inputs[1], q.linear), out),
        .convolve => |*c| try effect.convolve(r, c, q.area, g.get(q.inputs[0], q.linear), out),
        .light => |*l| try effect.light(r, l, q.area, g.get(q.inputs[0], q.linear), out),
        .noise => |n| try effect.noise(r, n, out),
    }
}

/// `feImage`: a picture fitted into the subregion, or an element of the document moved there.
noinline fn image(r: *Renderer, id: Id, q: *const Step, to: Matrix, up: State, out: *const Canvas) Error!void {
    var st = try r.below(up);
    st.context = null;
    st.size = .{ null, null };
    st.m = to.mul(.translate(q.sub.x0, q.sub.y0));
    if (r.d.target(id)) |k| {
        if (!try r.enter(k)) return;
        defer r.leave();
        const parent = r.d.parent(k);
        st.style = try r.styleAt(if (parent == doc.none) k else parent, st.viewport);
        return r.element(k, st, .{ .draw = out });
    }
    st.style = try r.styleAt(id, st.viewport);
    const pic = (try picture.get(r, id, st)) orelse return;
    const size = pic.size();
    const fit = values.aspect(r.d.get(id, .preserveAspectRatio) orelse "") orelse values.Aspect{};
    const all: Box = .xywh(0, 0, size[0], size[1]);
    const placed = fit.fit(all, q.sub.width(), q.sub.height());
    try pic.draw(r, st, placed, if (fit.slice) .xywh(0, 0, q.sub.width(), q.sub.height()) else placed.box(all), out);
}
