// trace.zig for the GPU, line for line: the same scene structs, random numbers and choices.
#include <metal_stdlib>
using namespace metal;

struct Sphere { packed_float3 center; float radius; packed_float3 color; float rough; uint kind; uint pad[3]; };
struct Group { packed_float3 center; float radius; uint first, count, pad[2]; };
struct View {
    float4 origin, right, up, forward, floor_color, horizon, zenith;
    float4 key_dir, key_u, key_v, key, rim_dir, rim;
    float lens, focus;
    uint width, height, sample, samples, n_groups, seed;
};
constant uint GLOSSY = 0, METAL = 1, GLASS = 2, GLOW = 3;
constant int MAX_BOUNCES = 7;
constant float EPS = 1e-3, FAR = 1e9, MAX_SAMPLE = 12;
constant float2 KEY_HALF = float2(0.62, 0.38);

struct Rng {
    uint s;
    float next() {
        s = s * 747796405u + 2891336453u;
        uint w = ((s >> ((s >> 28) + 4)) ^ s) * 277803737u;
        w = (w >> 22) ^ w;
        return float(w >> 8) * (1.0 / 16777216.0);
    }
    float3 unit_vector() {
        float z = 1 - 2 * next();
        float a = next() * 2 * M_PI_F;
        float q = sqrt(max(0.0, 1 - z * z));
        return float3(q * cos(a), q * sin(a), z);
    }
};

static uint seed_of(uint2 p, uint sample, uint seed) {
    uint h = p.x + p.y * 65537u + sample * 26699u + seed * 7919u;
    h = (h ^ (h >> 16)) * 0x45d9f3bu;
    h = (h ^ (h >> 16)) * 0x45d9f3bu;
    return h ^ (h >> 16);
}

static float ramp(float lo, float hi, float x) {
    float t = saturate((x - lo) / (hi - lo));
    return t * t * (3 - 2 * t);
}

static float3 sky(constant View &v, float3 d) {
    float3 c = mix(v.horizon.xyz, v.zenith.xyz, ramp(-0.05, 0.9, d.y));
    float k = dot(d, v.key_dir.xyz);
    if (k > 0) {
        float inv = 1 / max(k, 1e-3);
        float a = abs(dot(d, v.key_u.xyz)) * inv, b = abs(dot(d, v.key_v.xyz)) * inv;
        c += v.key.xyz * ramp(KEY_HALF.x, KEY_HALF.x - 0.06, a) * ramp(KEY_HALF.y, KEY_HALF.y - 0.06, b);
    }
    return c + v.rim.xyz * ramp(0.93, 0.96, dot(d, v.rim_dir.xyz));
}

static float3 trace(constant View &v, device const Sphere *spheres, device const Group *groups, uint2 pixel, uint sample) {
    Rng rng = { seed_of(pixel, sample, v.seed) };
    float sx = (float(pixel.x) + rng.next()) / float(v.width) * 2 - 1;
    float sy = 1 - (float(pixel.y) + rng.next()) / float(v.height) * 2;
    float la = rng.next() * 2 * M_PI_F;
    float lr = sqrt(rng.next()) * v.lens;
    float3 to_focus = (v.forward.xyz + v.right.xyz * sx + v.up.xyz * sy) * v.focus;
    float3 lens = normalize(v.right.xyz) * (lr * cos(la)) + normalize(v.up.xyz) * (lr * sin(la));
    float3 o = v.origin.xyz + lens;
    float3 d = normalize(to_focus - lens);
    float3 light = 0, through = 1;

    for (int bounce = 0; bounce < MAX_BOUNCES; bounce++) {
        float t = FAR;
        uint id = 0;
        for (uint k = 0; k < v.n_groups; k++) {
            float3 go = o - float3(groups[k].center);
            float reach = groups[k].radius;
            float gb = dot(go, d);
            float3 gq = go - d * gb;
            if (dot(gq, gq) >= reach * reach || gb >= reach || -gb - reach >= t) continue;
            for (uint i = groups[k].first; i < groups[k].first + groups[k].count; i++) {
                float3 oc = o - float3(spheres[i].center);
                float r = spheres[i].radius;
                float b = dot(oc, d);
                float3 q = oc - d * b;
                float disc = r * r - dot(q, q);
                if (disc <= 0) continue;
                float root = sqrt(disc);
                float hit = -b - root;
                if (hit <= EPS) hit = root - b;
                if (hit > EPS && hit < t) { t = hit; id = i; }
            }
        }
        bool on_sphere = t < FAR;
        float floor_t = -o.y / (abs(d.y) < 1e-6 ? 1e-6 : d.y);
        bool on_floor = floor_t > EPS && floor_t < t;
        if (on_floor) t = floor_t;
        if (!on_sphere && !on_floor) { light += through * sky(v, d); break; }

        float3 p = o + d * t;
        device const Sphere &s = spheres[id];
        float3 normal = on_floor ? float3(0, 1, 0) : (p - float3(s.center)) / s.radius;
        float3 base = on_floor ? v.floor_color.xyz : float3(s.color);
        float rough = on_floor ? 0.12 : s.rough;
        uint kind = on_floor ? GLOSSY : s.kind;

        if (on_floor) {
            float fade = ramp(7, 20, length(p.xz));
            light += through * v.horizon.xyz * fade;
            through *= 1 - fade;
        }
        float cos_in = dot(d, normal);
        bool inside = cos_in > 0;
        float3 nn = inside ? -normal : normal;
        float ci = abs(cos_in);
        float3 mirror = d + nn * (2 * ci);
        float3 fuzz = rng.unit_vector();
        float pick = rng.next();

        float eta = inside ? 1.5 : 1 / 1.5;
        float k2 = 1 - eta * eta * (1 - ci * ci);
        float ct = sqrt(max(k2, 0.0));
        float m1 = 1 - saturate(inside ? ct : ci);
        float m5 = m1 * m1 * m1 * m1 * m1;
        float fresnel = 0.04 + 0.96 * m5;

        float p_coat = 0.22 + 0.7 * fresnel;
        bool total = k2 < 0;
        bool reflects = total || pick < p_coat;
        float coat_weight = total ? 1 : fresnel / p_coat;
        float body_weight = (1 - fresnel) / (1 - p_coat);
        if (kind == GLOW && !reflects) {
            light += through * base * (body_weight * (0.12 + 0.88 * ci * ci));
            break;
        }

        float lu = 2 * rng.next() - 1, lv = 2 * rng.next() - 1, side = rng.next();
        float3 out;
        if (kind == GLASS) {
            if (reflects) { out = mirror; through *= coat_weight; }
            else { out = normalize(d * eta + nn * (eta * ci - ct)); through *= base * body_weight; }
        } else if (kind == METAL) {
            out = normalize(mirror + fuzz * rough);
            through *= mix(base, float3(1), m5);
        } else if (reflects) {
            out = normalize(mirror + fuzz * rough);
            through *= coat_weight;
        } else {
            out = side < 0.5
                ? normalize(v.key_dir.xyz + v.key_u.xyz * (lu * KEY_HALF.x) + v.key_v.xyz * (lv * KEY_HALF.y))
                : normalize(nn + fuzz);
            float kd = dot(out, v.key_dir.xyz);
            float inv = 1 / max(kd, 1e-3);
            bool in_key = kd > 1e-3 && abs(dot(out, v.key_u.xyz)) * inv <= KEY_HALF.x && abs(dot(out, v.key_v.xyz)) * inv <= KEY_HALF.y;
            float pdf_key = in_key ? inv * inv * inv / (4 * KEY_HALF.x * KEY_HALF.y) : 0;
            float lobe = max(dot(out, nn), 0.0) * M_1_PI_F;
            through *= base * (body_weight * lobe / max(0.5 * (lobe + pdf_key), 1e-6));
        }
        if (kind != GLASS && dot(out, nn) <= 0) break;
        d = out;
        o = p;
        if (bounce >= 2) {
            float keep = clamp(max(through.x, max(through.y, through.z)), 0.05, 1.0);
            if (rng.next() >= keep) break;
            through /= keep;
        }
    }
    float top = max(light.x, max(light.y, light.z));
    return light * min(1.0, MAX_SAMPLE / max(top, 1e-6));
}

kernel void trace_pixels(device float4 *sums [[buffer(0)]], device const Sphere *spheres [[buffer(1)]],
                         device const Group *groups [[buffer(2)]], constant View &v [[buffer(3)]], uint2 at [[thread_position_in_grid]]) {
    float3 sum = 0;
    for (uint i = 0; i < v.samples; i++) sum += trace(v, spheres, groups, at, v.sample + i);
    uint k = at.y * v.width + at.x;
    float4 add = float4(sum, float(v.samples));
    sums[k] = v.sample == 0 ? add : sums[k] + add;
}

kernel void develop(texture2d<float, access::write> out [[texture(0)]], device const float4 *sums [[buffer(0)]],
                    constant View &v [[buffer(1)]], uint2 at [[thread_position_in_grid]]) {
    float4 s = sums[at.y * v.width + at.x];
    float3 c = s.xyz * (0.74 / max(s.w, 1.0));
    float3 x = saturate((c * (c * 2.51 + 0.03)) / (c * (c * 2.43 + 0.59) + 0.14));
    float3 s1 = sqrt(x), s2 = sqrt(s1), s3 = sqrt(s2);
    float3 e = select(0.585122381 * s1 + 0.783140355 * s2 - 0.368262736 * s3, x * 12.92, x < 0.0031308);
    out.write(float4(saturate(e), 1), at);
}
