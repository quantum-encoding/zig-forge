// The GPU's half of the renderer. `surface` and what it calls is soft.zig line for line; the
// ambient occlusion, bloom and vignette after it exist only here.
#include <metal_stdlib>
using namespace metal;

struct Vertex { packed_float3 at; packed_float3 normal; uint color; };
struct Instance { float4 rows[3]; float4 tint; packed_float3 glow; uint flags; };
struct Cell { uint fill; uchar zone, pattern, line, pad; float seen, show; };
struct Lamp { packed_float3 at; float reach; packed_float3 color; float cone; packed_float3 aim; float soft; };
struct View {
    float4 right, up, forward, eye;
    float4 lens;                 // x and y scale, near, focal in pixels
    float4 sun_right, sun_up, sun_forward, sun_eye;
    float4 sun_lens;             // scale to the shadow map, depth scale, texel, unused
    float4 sun, sun_color, sky, ground, zenith, horizon;
    float4 haze;                 // from, density, clouds, exposure
    float4 grid;                 // x, z, cell, present
    uint4 size;                  // picture, grid
    float4 effects;              // occlusion, bloom, vignette, time
    Lamp lamps[16];
};
constant uint UNLIT = 1, BOARD = 2, FOGGED = 4, OUTLINE = 8, JOINTED = 16;
// Meshes from files: a second array of vertex data, moving joints, and materials with pictures.
struct Extra { packed_float2 uv; packed_ushort4 joints, weights; };
struct Rows { float4 r[3]; };
struct Material { float4 base; packed_float3 emissive; float metal, rough, bend, occlude; uint has; };

static float3 decode(float3 c) { return c * (c * (c * 0.305306011 + 0.682171111) + 0.012522878); }
static float3 unpack(uint c) { return float3((c >> 16) & 255, (c >> 8) & 255, c & 255) / 255.0; }
static float ramp(float a, float b, float x) { float t = saturate((x - a) / (b - a)); return t * t * (3 - 2 * t); }

// ---- vertices

struct Shaded {
    float4 at [[position]];
    float3 world, normal;
    float4 color;
    float4 tint [[flat]];
    float3 glow [[flat]];
    uint flags [[flat]];
};

static float3 place(constant Instance &i, float3 p) {
    float4 q = float4(p, 1);
    return float3(dot(i.rows[0], q), dot(i.rows[1], q), dot(i.rows[2], q));
}
static float4 clip(constant View &v, float3 p) {
    float3 q = p - v.eye.xyz;
    // Depth runs backwards, from 1 at the near plane to 0 far away, which keeps it precise.
    return float4(dot(q, v.right.xyz) * v.lens.x, dot(q, v.up.xyz) * v.lens.y, v.lens.z, dot(q, v.forward.xyz));
}

vertex Shaded scene_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const Vertex *verts [[buffer(0)]],
                           constant Instance *insts [[buffer(1)]], constant View &v [[buffer(2)]]) {
    device const Vertex &a = verts[vid];
    constant Instance &i = insts[iid];
    Shaded o;
    o.world = place(i, float3(a.at));
    o.at = clip(v, o.world);
    float3 x = float3(i.rows[0].x, i.rows[1].x, i.rows[2].x), y = float3(i.rows[0].y, i.rows[1].y, i.rows[2].y), z = float3(i.rows[0].z, i.rows[1].z, i.rows[2].z);
    float3 n = float3(a.normal);
    o.normal = cross(y, z) * n.x + cross(z, x) * n.y + cross(x, y) * n.z;
    o.color = float4(decode(unpack(a.color)), float(a.color >> 24) / 255.0);
    o.tint = i.tint;
    o.glow = float3(i.glow);
    o.flags = i.flags;
    return o;
}
vertex float4 depth_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const Vertex *verts [[buffer(0)]],
                           constant Instance *insts [[buffer(1)]], constant View &v [[buffer(2)]]) {
    return clip(v, place(insts[iid], float3(verts[vid].at)));
}
vertex float4 shadow_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const Vertex *verts [[buffer(0)]],
                            constant Instance *insts [[buffer(1)]], constant View &v [[buffer(2)]]) {
    float3 q = place(insts[iid], float3(verts[vid].at)) - v.sun_eye.xyz;
    return float4(dot(q, v.sun_right.xyz) * v.sun_lens.x, dot(q, v.sun_up.xyz) * v.sun_lens.x, dot(q, v.sun_forward.xyz) * v.sun_lens.y, 1);
}


struct Textured {
    float4 at [[position]];
    float3 world, normal;
    float4 color;
    float2 uv;
    float4 tint [[flat]];
    float3 glow [[flat]];
    uint flags [[flat]];
};

// Where a vertex of a mesh from a file goes: by its instance, after the joints it follows.
static Rows joined(constant Instance &i, device const Extra &e, device const Rows *joints) {
    Rows o = { { i.rows[0], i.rows[1], i.rows[2] } };
    if (!(i.flags & JOINTED)) return o;
    float4 w = float4(ushort4(e.weights)) / 65535.0;
    ushort4 j = ushort4(e.joints);
    Rows s = { { float4(0), float4(0), float4(0) } };
    for (int k = 0; k < 4; k++) if (w[k] > 0) {
        device const Rows &q = joints[(i.flags >> 8) + j[k]];
        for (int r = 0; r < 3; r++) s.r[r] += q.r[r] * w[k];
    }
    for (int r = 0; r < 3; r++) o.r[r] = s.r[0] * i.rows[r].x + s.r[1] * i.rows[r].y + s.r[2] * i.rows[r].z + float4(0, 0, 0, i.rows[r].w);
    return o;
}
static float3 place(Rows m, float3 p) {
    float4 q = float4(p, 1);
    return float3(dot(m.r[0], q), dot(m.r[1], q), dot(m.r[2], q));
}
vertex Textured model_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const Vertex *verts [[buffer(0)]],
                             constant Instance *insts [[buffer(1)]], constant View &v [[buffer(2)]],
                             device const Extra *extras [[buffer(3)]], device const Rows *joints [[buffer(4)]]) {
    device const Vertex &a = verts[vid];
    constant Instance &i = insts[iid];
    Rows m = joined(i, extras[vid], joints);
    Textured o;
    o.world = place(m, float3(a.at));
    o.at = clip(v, o.world);
    float3 x = float3(m.r[0].x, m.r[1].x, m.r[2].x), y = float3(m.r[0].y, m.r[1].y, m.r[2].y), z = float3(m.r[0].z, m.r[1].z, m.r[2].z);
    float3 n = float3(a.normal);
    o.normal = cross(y, z) * n.x + cross(z, x) * n.y + cross(x, y) * n.z;
    o.color = float4(decode(unpack(a.color)), float(a.color >> 24) / 255.0);
    o.uv = float2(extras[vid].uv);
    o.tint = i.tint;
    o.glow = float3(i.glow);
    o.flags = i.flags;
    return o;
}
vertex float4 model_depth_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const Vertex *verts [[buffer(0)]],
                                 constant Instance *insts [[buffer(1)]], constant View &v [[buffer(2)]],
                                 device const Extra *extras [[buffer(3)]], device const Rows *joints [[buffer(4)]]) {
    return clip(v, place(joined(insts[iid], extras[vid], joints), float3(verts[vid].at)));
}
vertex float4 model_shadow_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], device const Vertex *verts [[buffer(0)]],
                                  constant Instance *insts [[buffer(1)]], constant View &v [[buffer(2)]],
                                  device const Extra *extras [[buffer(3)]], device const Rows *joints [[buffer(4)]]) {
    float3 q = place(joined(insts[iid], extras[vid], joints), float3(verts[vid].at)) - v.sun_eye.xyz;
    return float4(dot(q, v.sun_right.xyz) * v.sun_lens.x, dot(q, v.sun_up.xyz) * v.sun_lens.x, dot(q, v.sun_forward.xyz) * v.sun_lens.y, 1);
}

// ---- shading

// What a surface is besides colour, normal and gloss. Metal is 0 for meshes made in code.
struct Matter { float metal, alpha; float3 glow; };

static float lattice(int x, int z) {
    uint h = uint(x) * 0x27d4eb2du ^ uint(z) * 0x165667b1u;
    h = (h ^ (h >> 15)) * 0x2c1b3c6du;
    h = (h ^ (h >> 12)) * 0x297a2d39u;
    return float((h ^ (h >> 15)) >> 8) / 16777216.0;
}
static float noise(float2 p) {
    float2 i = floor(p), f = p - i;
    f = f * f * (3 - 2 * f);
    int x = int(i.x), z = int(i.y);
    return mix(mix(lattice(x, z), lattice(x + 1, z), f.x), mix(lattice(x, z + 1), lattice(x + 1, z + 1), f.x), f.y);
}

static float sunlight(constant View &v, depth2d<float> shadow, float3 p, float3 n) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge, compare_func::less_equal);
    float3 q = p + n * 0.045 - v.sun_eye.xyz;
    float2 at = float2(dot(q, v.sun_right.xyz), -dot(q, v.sun_up.xyz)) * v.sun_lens.x * 0.5 + 0.5;
    if (any(at < 0.004) || any(at > 0.996)) return 1;
    float d = dot(q, v.sun_forward.xyz) * v.sun_lens.y - 0.0004;
    float sum = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) sum += shadow.sample_compare(s, at + float2(x, y) * v.sun_lens.z * 1.5, d);
    return sum / 9;
}

// The board's marks over an already lit colour. `light` is how bright the ground is there, so
// that shadows still show through.
static float3 marks(constant View &v, device const Cell *cells, float3 c, float3 p, float light) {
    float2 g = (p.xz - v.grid.xy) / v.grid.z;
    int2 n = int2(v.size.zw);
    if (g.x < 0 || g.y < 0 || g.x >= n.x || g.y >= n.y) return c;
    int2 i = int2(g);
    float2 f = g - float2(i);
    device const Cell &k = cells[i.y * n.x + i.x];
    float a = float(k.fill >> 24) / 255.0 * k.show;
    if (a <= 0) return c;
    float3 mc = decode(unpack(k.fill)) * mix(1.0, light, 0.55);
    float pat = 1;
    if (k.pattern == 1) {
        float s = fract((g.x + g.y) * 3 - v.effects.w * 0.12);
        pat = 0.3 + 1.15 * ramp(0.2, 0.3, min(s, 1 - s));
    } else if (k.pattern == 2) {
        float2 q = fract(g * 4) - 0.5;
        pat = 0.5 + 0.9 * (1 - ramp(0.22, 0.32, length(q)));
    }
    c = mix(c, mc, clamp(a * 0.95 * pat, 0.0, 0.92));
    // The nearest side whose neighbour is in another zone: a line on it, and a glow inside.
    float edge = 1;
    #define SIDE(DX, DY, D) { int2 q = i + int2(DX, DY); bool out = q.x < 0 || q.y < 0 || q.x >= n.x || q.y >= n.y; \
        if (out || cells[q.y * n.x + q.x].zone != k.zone) edge = min(edge, D); }
    SIDE(-1, 0, f.x) SIDE(1, 0, 1 - f.x) SIDE(0, -1, f.y) SIDE(0, 1, 1 - f.y)
    float strength = float(k.line) / 255.0 * k.show;
    c = mix(c, mc * 1.25, (1 - ramp(0.0, 0.32, edge)) * 0.5 * strength);
    return mix(c, mix(mc, float3(1), 0.55) * 1.2, (1 - ramp(0.05, 0.075, edge)) * strength);
}

static float seen_at(constant View &v, device const Cell *cells, float3 p) {
    int2 n = int2(v.size.zw);
    float2 g = (p.xz - v.grid.xy) / v.grid.z;
    float2 q = clamp(g - 0.5, float2(0), float2(n) - 1.001);
    int2 i = int2(q);
    float2 f = q - float2(i);
    float a = cells[i.y * n.x + i.x].seen, b = cells[i.y * n.x + i.x + 1].seen;
    float c = cells[(i.y + 1) * n.x + i.x].seen, d = cells[(i.y + 1) * n.x + i.x + 1].seen;
    float s = mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
    float2 o = max(-g, g - float2(n)) * v.grid.z;
    return mix(s, 0.8, ramp(0.0, 0.6, max(o.x, o.y)));
}

static float3 sky_color(constant View &v, float3 d) {
    float up = saturate(d.y);
    float3 c = mix(v.horizon.xyz, v.zenith.xyz, 1 - (1 - up) * (1 - up) * (1 - up));
    float k = saturate(dot(d, v.sun.xyz));
    float k8 = k * k; k8 *= k8; k8 *= k8;
    return c + v.sun_color.xyz * (k8 * 0.12);
}

static float4 surface(Shaded in, Matter matter, constant View &v, device const Cell *cells, depth2d<float> shadow, float open) {
    float3 base = in.color.xyz * in.tint.xyz;
    float3 n = normalize(in.normal);
    float3 to_eye = normalize(v.eye.xyz - in.world);
    if (in.flags & UNLIT) return float4(base + in.glow + matter.glow, in.tint.w * matter.alpha);
    if (in.flags & BOARD) base *= 0.9 + 0.2 * noise(in.world.xz * 2.3) * (0.6 + 0.4 * noise(in.world.xz * 11));

    float facing = dot(n, v.sun.xyz);
    float sun = saturate((facing + 0.12) / 1.12);
    if (sun > 0) sun *= sunlight(v, shadow, in.world, n);
    if (v.haze.z > 0) sun *= 1 - v.haze.z * ramp(0.42, 0.68, noise(in.world.xz * 0.16 + v.effects.w * float2(0.09, 0.05)));
    float3 light = v.sun_color.xyz * sun + mix(v.ground.xyz, v.sky.xyz, 0.5 + 0.5 * n.y) * open;
    for (int i = 0; i < 16; i++) {
        float3 to = float3(v.lamps[i].at) - in.world;
        float r2 = dot(to, to), reach = v.lamps[i].reach;
        if (r2 >= reach * reach) continue;
        float fall = 1 - r2 / (reach * reach);
        float r1 = sqrt(r2), wrap = saturate((dot(n, to) / r1 + 0.3) / 1.3);
        if (v.lamps[i].cone > -1) wrap *= ramp(v.lamps[i].cone, v.lamps[i].cone + v.lamps[i].soft, -dot(to, float3(v.lamps[i].aim)) / r1);
        light += float3(v.lamps[i].color) * (fall * fall * wrap * mix(1.0, open, 0.5));
    }
    float metal = matter.metal;
    float3 c = base * light * (1 - 0.6 * metal);
    // A sheen, and a soft edge of sky light that lifts shapes off the ground.
    float gloss = in.color.w;
    float3 h = normalize(v.sun.xyz + to_eye);
    float s = saturate(dot(n, h));
    float power = 12 + 120 * gloss * gloss;
    c += v.sun_color.xyz * (pow(s, power) * gloss * 0.7 * sun) * mix(float3(1), base * 1.5, metal);
    if (metal > 0) c += base * mix(v.ground.xyz, v.sky.xyz, 0.5 + 0.5 * reflect(-to_eye, n).y) * (metal * (0.4 + 0.6 * gloss) * open);
    float away = 1 - saturate(dot(n, to_eye)), rim = away * away * away;
    c += v.sky.xyz * (rim * (0.25 + 0.5 * gloss) * (0.4 + 0.6 * saturate(n.y + 0.5)) * open) * (0.35 + 0.65 * base);
    c += in.flags & OUTLINE ? in.glow * (away * away) : in.glow;
    c += matter.glow;

    if ((in.flags & BOARD) && n.y > 0.5 && v.grid.w > 0) c = marks(v, cells, c, in.world, saturate(dot(light, float3(0.33)) * 0.8));
    if ((in.flags & FOGGED) && v.grid.w > 0) {
        float seen = ramp(0.05, 0.95, seen_at(v, cells, in.world));
        float lum = dot(c, float3(0.3, 0.59, 0.11));
        c = mix(mix(float3(lum), c, 0.35) * float3(0.20, 0.29, 0.44), c, seen);
    }
    float far = 1 - exp(-max(length(v.eye.xyz - in.world) - v.haze.x, 0.0) * v.haze.y);
    return float4(mix(c, v.horizon.xyz, far), in.tint.w * (in.flags & UNLIT ? 1.0 : matter.alpha));
}
static Matter plain(Shaded in) { return { 0, in.flags & UNLIT ? in.color.w : 1.0, float3(0) }; }

struct Maps {
    texture2d<float> base [[texture(2)]], normal [[texture(3)]], rough [[texture(4)]], occlude [[texture(5)]], emissive [[texture(6)]];
    sampler s0 [[sampler(0)]], s1 [[sampler(1)]], s2 [[sampler(2)]], s3 [[sampler(3)]], s4 [[sampler(4)]];
};
// A textured surface as a plain one. `open` is darkened by the occlusion map.
static Shaded dressed(Textured in, constant Material &m, Maps t, thread Matter &matter, thread float &open) {
    float4 base = m.base * in.color;
    if (m.has & 1) base *= t.base.sample(t.s0, in.uv);
    float rough = m.rough, metal = m.metal;
    if (m.has & 4) { float4 q = t.rough.sample(t.s2, in.uv); rough *= q.y; metal *= q.z; }
    if (m.has & 8) open *= mix(1.0, t.occlude.sample(t.s3, in.uv).x, m.occlude);
    float3 glow = float3(m.emissive);
    if (m.has & 16) glow *= t.emissive.sample(t.s4, in.uv).xyz;
    float3 n = normalize(in.normal);
    if (m.has & 2) {
        // The way the picture lies on the surface, from how both change across the screen.
        float3 q = t.normal.sample(t.s1, in.uv).xyz * 2 - 1;
        float3 e1 = dfdx(in.world), e2 = -dfdy(in.world);
        float2 u1 = dfdx(in.uv), u2 = -dfdy(in.uv);
        float3 a = cross(e2, n), b = cross(n, e1);
        float3 x = a * u1.x + b * u2.x, y = a * u1.y + b * u2.y;
        float big = max(dot(x, x), dot(y, y));
        if (big > 0) { float k = m.bend / sqrt(big); n = normalize(x * (q.x * k) - y * (q.y * k) + n * q.z); }
    }
    matter = { metal, base.w, glow };
    return { in.at, in.world, n, float4(base.xyz, 1 - rough), in.tint, in.glow, in.flags };
}

fragment float4 solid_fragment(Shaded in [[stage_in]], constant View &v [[buffer(0)]], device const Cell *cells [[buffer(1)]],
                               depth2d<float> shadow [[texture(0)]], texture2d<float> occlusion [[texture(1)]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float open = v.effects.x > 0 ? mix(1.0, occlusion.sample(s, in.at.xy / float2(v.size.xy)).x, v.effects.x) : 1;
    return float4(surface(in, plain(in), v, cells, shadow, open).xyz, 1);
}
fragment float4 model_solid_fragment(Textured in [[stage_in]], constant View &v [[buffer(0)]], device const Cell *cells [[buffer(1)]],
                                     constant Material &m [[buffer(2)]], depth2d<float> shadow [[texture(0)]], texture2d<float> occlusion [[texture(1)]], Maps t) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float open = v.effects.x > 0 ? mix(1.0, occlusion.sample(s, in.at.xy / float2(v.size.xy)).x, v.effects.x) : 1;
    Matter matter;
    Shaded q = dressed(in, m, t, matter, open);
    return float4(surface(q, matter, v, cells, shadow, open).xyz, 1);
}
fragment float4 model_glass_fragment(Textured in [[stage_in]], constant View &v [[buffer(0)]], device const Cell *cells [[buffer(1)]],
                                     constant Material &m [[buffer(2)]], depth2d<float> shadow [[texture(0)]], Maps t) {
    float open = 1;
    Matter matter;
    Shaded q = dressed(in, m, t, matter, open);
    float4 c = surface(q, matter, v, cells, shadow, open);
    return float4(c.xyz * c.w, c.w);
}
fragment float4 model_light_fragment(Textured in [[stage_in]], constant View &v [[buffer(0)]], constant Material &m [[buffer(2)]], Maps t) {
    float open = 1;
    Matter matter;
    Shaded q = dressed(in, m, t, matter, open);
    float k = saturate(dot(q.normal, normalize(v.eye.xyz - in.world)));
    return float4((q.color.xyz * in.tint.xyz + in.glow + matter.glow) * (in.tint.w * matter.alpha * k * sqrt(k)), 0);
}
fragment float4 glass_fragment(Shaded in [[stage_in]], constant View &v [[buffer(0)]], device const Cell *cells [[buffer(1)]],
                               depth2d<float> shadow [[texture(0)]]) {
    float4 c = surface(in, plain(in), v, cells, shadow, 1);
    return float4(c.xyz * c.w, c.w);
}
// Added light fades where its shape turns away, so a cone reads as a shaft and not a lampshade.
fragment float4 light_fragment(Shaded in [[stage_in]], constant View &v [[buffer(0)]]) {
    float k = saturate(dot(normalize(in.normal), normalize(v.eye.xyz - in.world)));
    return float4((in.color.xyz * in.tint.xyz + in.glow) * (in.tint.w * in.color.w * k * sqrt(k)), 0);
}

struct Screen { float4 at [[position]]; float2 uv; };
vertex Screen screen_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    return { float4(p * 2 - 1, 0, 1), float2(p.x, 1 - p.y) };
}
fragment float4 sky_fragment(Screen in [[stage_in]], constant View &v [[buffer(0)]]) {
    float2 p = float2(in.uv.x * 2 - 1, 1 - in.uv.y * 2);
    return float4(sky_color(v, normalize(v.forward.xyz + v.right.xyz * (p.x / v.lens.x) + v.up.xyz * (p.y / v.lens.y))), 1);
}

// ---- ambient occlusion: how much of the sky each point has over it, from a half size depth

static float3 view_point(constant View &v, texture2d<float> depth, uint2 at, uint2 size) {
    float z = v.lens.z / max(depth.read(min(at, size - 1)).x, 1e-6);
    float2 p = (float2(at) + 0.5) / float2(size) * 2 - 1;
    return float3(p.x / v.lens.x * z, -p.y / v.lens.y * z, z);
}
kernel void occlude(texture2d<float> depth [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                    constant View &v [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
    uint2 size = uint2(depth.get_width(), depth.get_height());
    if (depth.read(at).x <= 0) { out.write(1, at); return; }
    float3 p = view_point(v, depth, at, size);
    // The nearer of the two neighbours on each side is the one on the same surface.
    float3 l = p - view_point(v, depth, uint2(max(int(at.x) - 1, 0), at.y), size), r = view_point(v, depth, at + uint2(1, 0), size) - p;
    float3 u = p - view_point(v, depth, uint2(at.x, max(int(at.y) - 1, 0)), size), d = view_point(v, depth, at + uint2(0, 1), size) - p;
    float3 n = normalize(cross(abs(l.z) < abs(r.z) ? l : r, abs(u.z) < abs(d.z) ? u : d));
    if (dot(n, p) > 0) n = -n;
    const float reach = 0.75;
    float radius = min(reach * v.lens.y * float(size.y) * 0.5 / p.z, 90.0);
    float turn = 6.2832 * fract(52.9829189 * fract(dot(float2(at), float2(0.06711056, 0.00583715))));
    float sum = 0;
    const int count = 12;
    for (int i = 0; i < count; i++) {
        float k = (float(i) + 0.5) / float(count);
        float a = turn + float(i) * 2.4;
        int2 q = int2(at) + int2(float2(cos(a), sin(a)) * radius * k);
        if (any(q < 0) || q.x >= int(size.x) || q.y >= int(size.y)) continue;
        float3 w = view_point(v, depth, uint2(q), size) - p;
        float w2 = dot(w, w);
        float f = max(reach * reach - w2, 0.0) / (reach * reach);
        sum += f * f * max(dot(w, n) - 0.012 * p.z * 0.1, 0.0) / sqrt(w2 + 1e-4);
    }
    out.write(saturate(1 - 2.6 * sum / float(count)), at);
}
kernel void soften(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], texture2d<float> depth [[texture(2)]],
                   uint2 at [[thread_position_in_grid]]) {
    int2 size = int2(in.get_width(), in.get_height());
    float z = depth.read(at).x, sum = 0, weight = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        uint2 q = uint2(clamp(int2(at) + int2(x, y), int2(0), size - 1));
        float w = exp(-abs(depth.read(q).x - z) / max(z, 1e-5) * 60) * (3 - 0.5 * (abs(float(x)) + abs(float(y))));
        sum += in.read(q).x * w;
        weight += w;
    }
    out.write(sum / weight, at);
}

// ---- bloom: bright parts, spread by halving the picture and adding it back

kernel void shrink(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], constant float &cut [[buffer(0)]],
                   uint2 at [[thread_position_in_grid]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 t = 1 / float2(in.get_width(), in.get_height()), uv = (float2(at) + 0.5) / float2(out.get_width(), out.get_height());
    float3 c = in.sample(s, uv).xyz * 4;
    for (int k = 0; k < 4; k++) c += in.sample(s, uv + t * float2(k & 1 ? 1.5 : -1.5, k & 2 ? 1.5 : -1.5)).xyz;
    c /= 8;
    float top = max(c.x, max(c.y, c.z));
    out.write(float4(min(c * (cut > 0 ? max(top - cut, 0.0) / max(top, 1e-4) : 1.0), 8.0), 1), at);
}
kernel void grow(texture2d<float> small [[texture(0)]], texture2d<float> same [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                 uint2 at [[thread_position_in_grid]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uv = (float2(at) + 0.5) / float2(out.get_width(), out.get_height()), t = 1 / float2(small.get_width(), small.get_height());
    float3 c = 0;
    for (int k = 0; k < 4; k++) c += small.sample(s, uv + t * float2(k & 1 ? 0.75 : -0.75, k & 2 ? 0.75 : -0.75)).xyz;
    out.write(float4(c * 0.25 * 0.8 + same.read(at).xyz, 1), at);
}

fragment float4 finish_fragment(Screen in [[stage_in]], constant View &v [[buffer(0)]], texture2d<float> picture [[texture(0)]], texture2d<float> glow [[texture(1)]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float3 c = picture.read(uint2(in.at.xy)).xyz;
    if (v.effects.y > 0) c += glow.sample(s, in.uv).xyz * v.effects.y;
    float2 d = in.uv - 0.5;
    c *= 1 - v.effects.z * dot(d, d) * 1.6;
    c = max(c * v.haze.w, 0.0);
    c = saturate((c * (c * 2.51 + 0.03)) / (c * (c * 2.43 + 0.59) + 0.14));
    return float4(pow(c, 1 / 2.2), 1);
}

// ---- the flat layer

struct Quad { float4 box, uv; uint top, bottom; float radius, ring, soft; uint kind; uint2 pad; };
struct Flat { float4 at [[position]]; float2 p; uint id [[flat]]; };
vertex Flat flat_vertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Quad *quads [[buffer(0)]], constant View &v [[buffer(1)]]) {
    constant Quad &q = quads[iid];
    float2 c = float2(vid & 1, vid >> 1), p = mix(q.box.xy, q.box.zw, c);
    return { float4(p.x / float(v.size.x) * 2 - 1, 1 - p.y / float(v.size.y) * 2, 0, 1), p, iid };
}
fragment float4 flat_fragment(Flat in [[stage_in]], constant Quad *quads [[buffer(0)]], texture2d_array<float> glyphs [[texture(0)]],
                              texture2d<float> sheet [[texture(1)]]) {
    constant Quad &q = quads[in.id];
    float2 size = q.box.zw - q.box.xy, p = in.p - q.box.xy;
    float4 a = float4(unpack(q.top), float(q.top >> 24) / 255.0), b = float4(unpack(q.bottom), float(q.bottom >> 24) / 255.0);
    float4 c = mix(a, b, saturate(p.y / size.y));
    float cover;
    if (q.kind == 1) {
        uint2 t = uint2(q.uv.xy + p);
        cover = glyphs.read(uint2(t.x, t.y % 1024), t.y / 1024).x;
    } else {
        float2 half_size = size * 0.5 - q.soft;
        float2 d = abs(p - size * 0.5) - half_size + q.radius;
        float dist = length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - q.radius;
        if (q.soft > 0) { cover = 1 - ramp(-q.soft, q.soft, dist); }
        else {
            cover = saturate(0.5 - dist);
            if (q.ring > 0) cover -= saturate(0.5 - (dist + q.ring));
        }
        if (q.kind == 2) {
            constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
            // Half a pixel inside, so that neighbours on the sheet stay out.
            c *= sheet.sample(s, clamp(mix(q.uv.xy, q.uv.zw, p / size), q.uv.xy + 0.5, q.uv.zw - 0.5));
        }
    }
    return float4(c.xyz, c.w * cover);
}
