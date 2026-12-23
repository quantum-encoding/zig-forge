// The GPU's half of mold.zig: the same steps, for a million agents and more.
#include <metal_stdlib>
using namespace metal;

struct Agent { float2 at; float heading; uint kind; };
struct Rules {
    float4 look[3];      // for each kind: sensor angle, sensor reach, turn, stride
    float4 light[3];     // for each kind: its colour
    float4 ground;
    float2 pointer;
    float pull, reach, keep, spread;
    uint width, height, agents, frame;
};

static uint scramble(uint h) {
    h = (h ^ (h >> 16)) * 0x45d9f3bu;
    h = (h ^ (h >> 16)) * 0x45d9f3bu;
    return h ^ (h >> 16);
}

static float2 wrap(float2 p, float2 size) { return p - floor(p / size) * size; }

// What an agent of a kind smells at a point: its own trail, less the others'.
static float smell(device const float4 *trail, constant Rules &r, float2 p, uint kind) {
    float2 size = float2(r.width, r.height);
    uint2 q = min(uint2(wrap(p, size)), uint2(r.width - 1, r.height - 1));
    float3 t = trail[q.y * r.width + q.x].xyz;
    return t[kind] * 1.7 - (t.x + t.y + t.z) * 0.7;
}

kernel void crawl(device Agent *agents [[buffer(0)]], device const float4 *trail [[buffer(1)]],
                  device atomic_uint *drops [[buffer(2)]], constant Rules &r [[buffer(3)]],
                  uint i [[thread_position_in_grid]]) {
    Agent a = agents[i];
    float4 l = r.look[a.kind];
    float2 size = float2(r.width, r.height);
    float ahead = smell(trail, r, a.at + l.y * float2(cos(a.heading), sin(a.heading)), a.kind);
    float left = smell(trail, r, a.at + l.y * float2(cos(a.heading - l.x), sin(a.heading - l.x)), a.kind);
    float right = smell(trail, r, a.at + l.y * float2(cos(a.heading + l.x), sin(a.heading + l.x)), a.kind);
    float chance = float(scramble(i + r.frame * 0x9e3779b1u) >> 8) / 16777216.0;
    if (ahead < left && ahead < right) a.heading += chance < 0.5 ? -l.z : l.z;
    else if (left > right) a.heading -= l.z * (0.4 + 0.6 * chance);
    else if (right > left) a.heading += l.z * (0.4 + 0.6 * chance);
    float2 to = r.pointer - a.at;
    float d = length(to);
    if (r.pull != 0 && d < r.reach && d > 1) {
        float turn = atan2(to.y, to.x) - a.heading;
        turn -= 2 * M_PI_F * round(turn / (2 * M_PI_F));
        a.heading += turn * r.pull * (1 - d / r.reach);
    }
    a.at = min(wrap(a.at + l.w * float2(cos(a.heading), sin(a.heading)), size), size - 0.001);
    agents[i] = a;
    uint2 q = uint2(a.at);
    atomic_fetch_add_explicit(&drops[(q.y * r.width + q.x) * 3 + a.kind], 1, memory_order_relaxed);
}

kernel void settle(device const float4 *trail [[buffer(0)]], device float4 *next [[buffer(1)]],
                   device uint *drops [[buffer(2)]], constant Rules &r [[buffer(3)]],
                   uint2 at [[thread_position_in_grid]]) {
    float4 sum = 0;
    for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
        uint x = (at.x + r.width + dx) % r.width, y = (at.y + r.height + dy) % r.height;
        sum += trail[y * r.width + x];
    }
    uint i = at.y * r.width + at.x;
    float4 mine = trail[i];
    float4 fresh = float4(drops[i * 3], drops[i * 3 + 1], drops[i * 3 + 2], 0);
    drops[i * 3] = drops[i * 3 + 1] = drops[i * 3 + 2] = 0;
    next[i] = min((mix(mine, sum / 9, r.spread) + fresh * 0.22) * r.keep, 24.0);
}

kernel void develop(texture2d<float, access::write> out [[texture(0)]], device const float4 *trail [[buffer(0)]],
                    constant Rules &r [[buffer(1)]], uint2 at [[thread_position_in_grid]]) {
    uint i = at.y * r.width + at.x;
    float3 t = trail[i].xyz;
    float3 e = trail[at.y * r.width + (at.x + 1) % r.width].xyz - trail[at.y * r.width + (at.x + r.width - 1) % r.width].xyz;
    float3 s = trail[((at.y + 1) % r.height) * r.width + at.x].xyz - trail[((at.y + r.height - 1) % r.height) * r.width + at.x].xyz;
    float3 a = 1 - 1 / (1 + t * 0.32 + t * t * 0.05);
    // The threads stand up from the ground and are lit from the upper left.
    float2 slope = float2(e.x + e.y + e.z, s.x + s.y + s.z);
    float lit = clamp(1 - 0.16 * (slope.x + slope.y), 0.45, 1.9);
    float3 c = r.ground.xyz * (1 - 0.5 * max(a.x, max(a.y, a.z)));
    for (int k = 0; k < 3; k++) {
        float3 l = r.light[k].xyz;
        c += l * a[k] * lit + float3(1, 0.95, 0.9) * pow(a[k], 7) * 0.45;
    }
    float2 v = (float2(at) + 0.5) / float2(r.width, r.height) - 0.5;
    c *= 1 - dot(v, v) * 0.7;
    out.write(float4(sqrt(saturate(c)), 1), at);
}
