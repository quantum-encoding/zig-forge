//! One HarfBuzz shaping test: parse its line (tools/hb_vectors.py), shape, print like hb-shape.
const std = @import("std");
const shape = @import("zig_shape");

pub const Vector = struct {
    where: []const u8,
    font: []const u8,
    index: []const u8,
    script: []const u8,
    direction: []const u8,
    language: []const u8,
    scale: []const u8,
    ppem: []const u8,
    variations: []const u8,
    features: []const u8,
    switches: []const u8,
    before: []const u8,
    text: []const u8,
    after: []const u8,
    expected: []const u8,
    unsupported: []const u8,

    pub fn parse(line: []const u8) ?Vector {
        if (line.len == 0 or line[0] == '#') return null;
        var v: Vector = undefined;
        var it = std.mem.splitScalar(u8, line, '\t');
        inline for (@typeInfo(Vector).@"struct".field_names) |f| @field(v, f) = it.next() orelse return null;
        return v;
    }

    fn has(v: Vector, name: []const u8) bool {
        var it = std.mem.splitScalar(u8, v.switches, ',');
        while (it.next()) |s| if (std.mem.eql(u8, s, name)) return true;
        return false;
    }

    fn number(v: Vector, name: []const u8) !?u32 {
        var it = std.mem.splitScalar(u8, v.switches, ',');
        while (it.next()) |s| {
            if (!std.mem.startsWith(u8, s, name) or s.len <= name.len or s[name.len] != '=') continue;
            return try std.fmt.parseInt(u32, s[name.len + 1 ..], 10);
        }
        return null;
    }
};

/// An expectation of `*` asks only that shaping comes back.
pub fn agrees(v: Vector, got: []const u8) bool {
    return v.unsupported.len == 0 and (std.mem.eql(u8, v.expected, "*") or std.mem.eql(u8, v.expected, got));
}

pub fn run(gpa: std.mem.Allocator, v: Vector, font_bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const face = shape.Face.init(font_bytes, try std.fmt.parseInt(u32, v.index, 10)) catch {
        try out.appendSlice(gpa, "not a font");
        return out.toOwnedSlice(gpa);
    };
    var font: shape.Font = .init(&face);
    if (v.scale.len > 0) {
        var it = std.mem.tokenizeScalar(u8, v.scale, ',');
        font.x_scale = try std.fmt.parseInt(i32, it.next().?, 10);
        font.y_scale = if (it.next()) |y| try std.fmt.parseInt(i32, y, 10) else font.x_scale;
    }
    if (v.ppem.len > 0) {
        var it = std.mem.tokenizeAny(u8, v.ppem, " ,");
        font.x_ppem = try std.fmt.parseInt(u16, it.next().?, 10);
        font.y_ppem = if (it.next()) |y| try std.fmt.parseInt(u16, y, 10) else font.x_ppem;
    }
    var coord_store: [64]i32 = undefined;
    if (v.variations.len > 0) {
        var settings: [16]shape.variations.Setting = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, v.variations, ',');
        while (it.next()) |s| : (n += 1) {
            const eq = std.mem.indexOfScalar(u8, s, '=').?;
            var t: [4]u8 = @splat(' ');
            @memcpy(t[0..eq], s[0..eq]);
            settings[n] = .{ .tag = std.mem.readInt(u32, &t, .big), .value = try std.fmt.parseFloat(f32, s[eq + 1 ..]) };
        }
        font.coords = shape.variations.normalize(face.table(shape.tag("fvar")), face.table(shape.tag("avar")), settings[0..n], &coord_store);
    }

    var features: [32]shape.Feature = undefined;
    var feature_count: usize = 0;
    {
        var it = std.mem.tokenizeScalar(u8, v.features, ',');
        while (it.next()) |s| : (feature_count += 1) {
            var f = std.mem.splitScalar(u8, s, ':');
            features[feature_count] = .{
                .tag = try std.fmt.parseInt(u32, f.next().?, 16),
                .value = try std.fmt.parseInt(u32, f.next().?, 10),
                .start = try std.fmt.parseInt(u32, f.next().?, 10),
                .end = try std.fmt.parseInt(u32, f.next().?, 10),
            };
        }
    }
    var tag: [4]u8 = undefined;
    @memcpy(&tag, v.script[0..4]);
    var plan: shape.Plan = try .init(gpa, &face, .{
        .script = shape.script.fromTag(tag) orelse .zzzz,
        .direction = switch (v.direction[0]) {
            'r' => .rtl,
            't' => .ttb,
            'b' => .btt,
            else => .ltr,
        },
        .language = v.language,
    }, features[0..feature_count], font.coords);
    defer plan.deinit();

    var b: shape.Buffer = .init(gpa);
    defer b.deinit();
    var it = std.mem.tokenizeScalar(u8, v.text, ' ');
    var cluster: u32 = 0;
    while (it.next()) |s| : (cluster += 1) try b.add(try std.fmt.parseInt(u32, s, 16), cluster);
    var before: std.ArrayList(u32) = .empty;
    defer before.deinit(gpa);
    it = std.mem.tokenizeScalar(u8, v.before, ' ');
    while (it.next()) |s| try before.append(gpa, try std.fmt.parseInt(u32, s, 16));
    while (b.pre_context_len < 5 and before.items.len > 0) : (b.pre_context_len += 1) b.pre_context[b.pre_context_len] = before.pop().?;
    it = std.mem.tokenizeScalar(u8, v.after, ' ');
    while (it.next()) |s| {
        if (b.post_context_len == 5) break;
        b.post_context[b.post_context_len] = try std.fmt.parseInt(u32, s, 16);
        b.post_context_len += 1;
    }
    b.options = .{
        .bot = v.has("bot"),
        .eot = v.has("eot"),
        .remove_default_ignorables = v.has("remove-default-ignorables"),
        .preserve_default_ignorables = v.has("preserve-default-ignorables"),
        // HarfBuzz's own runner turns both on for every test.
        .produce_unsafe_to_concat = true,
        .produce_safe_to_insert_tatweel = true,
    };
    if (try v.number("cluster-level")) |l| b.cluster_level = switch (l) {
        0 => .graphemes,
        1 => .characters,
        2 => .characters_unmerged,
        else => .graphemes_unmerged,
    };
    b.not_found_variation_selector = try v.number("not-found-variation-selector-glyph");
    shape.shape(&plan, &font, &b) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooComplex => {},
    };

    const ned = v.has("ned");
    const clusters = !ned and !v.has("no-clusters");
    const positions = !v.has("no-positions");
    const advances = !ned and !v.has("no-advances");
    var x: i32 = 0;
    var y: i32 = 0;
    for (b.text(), b.positions(), 0..) |g, p, i| {
        if (i > 0) try out.append(gpa, '|');
        try out.print(gpa, "{d}", .{g.glyph});
        if (clusters) try out.print(gpa, "={d}", .{g.cluster});
        if (positions) {
            const dx = x +| p.x_offset;
            const dy = y +| p.y_offset;
            if (dx != 0 or dy != 0) try out.print(gpa, "@{d},{d}", .{ dx, dy });
            if (advances) {
                try out.print(gpa, "+{d}", .{p.x_advance});
                if (p.y_advance != 0) try out.print(gpa, ",{d}", .{p.y_advance});
            } else {
                x +|= p.x_advance;
                y +|= p.y_advance;
            }
        }
        if (v.has("show-flags") and g.mask & 7 != 0) try out.print(gpa, "#{X}", .{g.mask & 7});
        if (v.has("show-extents")) if (font.extents(g.glyph)) |e| {
            try out.print(gpa, "<{d},{d},{d},{d}>", .{ e.x_bearing, e.y_bearing, e.width, e.height });
        };
    }
    return out.toOwnedSlice(gpa);
}
