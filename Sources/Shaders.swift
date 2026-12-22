// Metal source for the Light task: field step, light, present. Compiled at run time (device.makeLibrary(source:)).
// Structs shared with Renderer.swift hold only float4 members.

let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; };

vertex VOut vs(uint vid [[vertex_id]]) {
    float2 xy = float2(float((vid << 1) & 2u), float(vid & 2u));
    VOut o; o.pos = float4(xy * 2.0 - 1.0, 0.0, 1.0); return o;
}

// ---- integer hash (PCG) ----
inline uint pcg(uint v) {
    uint s = v * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
inline uint hash3(uint x, uint y, uint z) { return pcg(x + pcg(y + pcg(z))); }
inline float u01(uint h) { return float(h >> 8u) * (1.0 / 16777216.0); }

inline float3 srgb2lin(float3 c) {
    return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);
}
inline float3 lin2srgb(float3 c) {
    c = max(c, 0.0);
    return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308);
}
inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
inline float peak(float3 c) { return max(max(c.r, c.g), c.b); }

// The curated loop: amber, rose, violet, blue, cyan, mint, back to amber.
// Linear RGB values, interpolated in linear light.
constant float3 PAL[7] = {
    float3(1.00, 0.45, 0.05), float3(1.00, 0.18, 0.30), float3(0.55, 0.15, 1.00),
    float3(0.10, 0.25, 1.00), float3(0.05, 0.75, 1.00), float3(0.30, 1.00, 0.55),
    float3(1.00, 0.45, 0.05) };
float3 palette(float h) {
    h = h - floor(h);
    float x = h * 6.0;
    int i = min(int(x), 5);
    float f = x - float(i);
    f = f * f * (3.0 - 2.0 * f);
    return mix(PAL[i], PAL[i + 1], f);
}

// The film look (--dance film). Calibration knobs: all in seconds, screen widths or 1080p pixels.
constant float FILM_ROW = 6.0;                         // scan line pitch, pixels at 1080p
constant float2 FILM_DRIFT = float2(0.02, 0.30);      // streak speed: widths/s at the centre, plus this per width out
constant float2 FILM_TAU = float2(0.15, 2.5);         // a streak drops fast to its line's level (.x s), then lingers (.y s)
constant float2 FILM_FEED = float2(0.3, 0.5);         // light above .x seeds a streak, at .y of the excess
constant float FILM_LEVEL = 0.25;                      // the level a streak settles at, before each line's own sensitivity

// ---------------------------------------------------------------- field step
struct FieldParams {
    float4 a;    // h, c3, noise amplitude, heart (already scaled by kickHit)
    float4 b;    // R (reach), 0, seed bits, 0
    float4 wob;  // wobble phases for harmonics 2..5
};

fragment float4 fs_field(VOut in [[stage_in]],
                         texture2d<float, access::read> src [[texture(0)]],
                         constant FieldParams& P [[buffer(0)]]) {
    const float c1 = 0.8, D = 5.0;
    int2 sz = int2(src.get_width(), src.get_height());
    int2 c = int2(in.pos.xy);
    float2 A = src.read(uint2(c)).xy;
    float2 L = -A;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            if (dx == 0 && dy == 0) continue;
            float w = (dx == 0 || dy == 0) ? 0.2 : 0.05;
            L += w * src.read(uint2(clamp(c + int2(dx, dy), int2(0), sz - 1))).xy;
        }
    }
    float h = P.a.x, c3 = P.a.y, namp = P.a.z, heart = P.a.w, R = P.b.x;
    uint seed = as_type<uint>(P.b.z);
    float2 uv = (float2(c) + 0.5) / float2(sz);
    float2 p = (uv - 0.5) * float2(float(sz.x) / float(sz.y), 1.0);
    float r = length(p);

    // Where light can live: an irregular body plus the ember.
    float th = atan2(p.y, p.x);
    float wobble = dot(float4(0.5, 0.4, 0.3, 0.2), cos(float4(2.0, 3.0, 4.0, 5.0) * th + P.wob));
    float body = 1.0 - smoothstep(R - 0.16, R + 0.16, r * (1.0 + 0.30 * wobble));
    body = max(body, 1.0 - smoothstep(0.045, 0.075, r));
    float mu = mix(-0.6, 1.0, body);

    float2 DL = D * L;
    float2 diff = float2(DL.x - c1 * DL.y, DL.y + c1 * DL.x);
    float a2 = dot(A, A);
    float2 nl = a2 * float2(A.x + c3 * A.y, A.y - c3 * A.x);
    A += h * (mu * A + diff - nl);

    // Entropy and the heart.
    uint ux = uint(c.x), uy = uint(c.y);
    float2 n = float2(u01(hash3(ux, uy, seed)), u01(hash3(ux ^ 0x9E3779B9u, uy + 0x85EBCA6Bu, seed + 1u))) * 2.0 - 1.0;
    A += namp * n;
    A.x += heart * exp(-r * r / (0.09 * 0.09));

    float m = length(A);
    if (!(m <= 1.5)) A = isfinite(m) ? A * (1.5 / m) : float2(0.0);
    return float4(A, 0.0, 0.0);
}

// ---------------------------------------------------------------- light
struct LightParams {
    float4 a;  // width, height, aspect, s (= height / 1080)
    float4 b;  // time, dt, level, kick
    float4 c;  // snap, treble, centroid, clarity
    float4 d;  // hue, presence, age, frame bits
    float4 r0, r1, r2, r3;  // rings: (age s, strength, 0, 0)
    float4 e;    // reach R, loudness smoothed over 1.5 s, film look (0 or 1), 0
    float4 wob;  // wobble phases
};

float2 sampleA(texture2d<float> t, float2 uv) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 sz = float2(t.get_width(), t.get_height());
    float2 c = uv * sz - 0.5;
    float2 i = floor(c), f = c - i;
    float2 f2 = f * f, f3 = f2 * f;
    float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0;
    float2 w1 = (3.0 * f3 - 6.0 * f2 + 4.0) / 6.0;
    float2 w2 = (-3.0 * f3 + 3.0 * f2 + 3.0 * f + 1.0) / 6.0;
    float2 w3 = f3 / 6.0;
    float2 g0 = w0 + w1, g1 = w2 + w3;
    float2 h0 = (i - 1.0 + w1 / g0 + 0.5) / sz;
    float2 h1 = (i + 1.0 + w3 / g1 + 0.5) / sz;
    float2 s00 = t.sample(smp, float2(h0.x, h0.y)).xy;
    float2 s10 = t.sample(smp, float2(h1.x, h0.y)).xy;
    float2 s01 = t.sample(smp, float2(h0.x, h1.y)).xy;
    float2 s11 = t.sample(smp, float2(h1.x, h1.y)).xy;
    return g0.y * (g0.x * s00 + g1.x * s10) + g1.y * (g0.x * s01 + g1.x * s11);
}

fragment float4 fs_light(VOut in [[stage_in]],
                         texture2d<float> fld [[texture(0)]],
                         texture2d<float> prev [[texture(1)]],
                         constant LightParams& P [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 res = P.a.xy; float aspect = P.a.z, s = P.a.w;
    float time = P.b.x, dt = P.b.y, lvl = P.b.z, kick = P.b.w;
    float snap = P.c.x, treble = P.c.y, centroid = P.c.z, clarity = P.c.w;
    float hue = P.d.x, presence = P.d.y, age = P.d.z;
    float2 pos = in.pos.xy, asp = float2(aspect, 1.0);
    float2 uv = pos / res;
    float2 p = (uv - 0.5) * asp;
    float r = length(p);

    // Film look: the picture is a 2.39:1 strip, the body is squeezed to fit it, and light streams sideways.
    bool film = P.e.z > 0.5;
    float pic = film ? min(1.0, aspect / 2.39) : 1.0;   // picture height / screen height
    float2 pb = float2(p.x, p.y / pic);                  // body coordinates
    float rb = length(pb);
    float rr = film ? abs(p.x) : r;                      // a kick leaves as a ring, or on film as two upright bars

    // Rings: the pulse escaping into the void.
    float ring = 0.0;
    float4 rk[4] = { P.r0, P.r1, P.r2, P.r3 };
    for (int i = 0; i < 4; i++) {
        float tt = rk[i].x, hit = rk[i].y;
        float rad = 0.04 + 0.75 * pow(tt, 0.8);
        float w = 0.02 + 0.05 * tt;
        float x = (rr - rad) / w;
        ring += hit * exp(-2.2 * tt) * exp(-x * x);
    }
    float2 dir = film ? float2(sign(p.x), 0.0) : p / max(r, 1e-4);
    float2 uvS = uv + dir * (0.008 * ring) / asp;
    if (film) uvS.y = 0.5 + (uvS.y - 0.5) / pic;

    // The field and its phase gradient, from derivatives of the complex value (never of the angle).
    float2 A = sampleA(fld, uvS);
    float2 dx = dfdx(A), dy = dfdy(A);
    float a2 = dot(A, A), a = sqrt(a2);
    float inv = 1.0 / (a2 + 1e-3);
    float2 grad = float2((A.x * dx.y - A.y * dx.x) * inv, (A.x * dy.y - A.y * dy.x) * inv);
    float g = length(grad);                       // radians per pixel
    float phi = atan2(A.y, A.x);

    float d1 = abs(sin(0.5 * phi)) / (0.5 * g + 1e-5);
    float d2 = abs(sin(phi)) / (g + 1e-5);
    float w2 = smoothstep(0.3, 0.7, age);
    float core = max(1.0 - smoothstep(0.55 * s, 1.65 * s, d1), w2 * (1.0 - smoothstep(0.55 * s, 1.65 * s, d2)));
    float halo = max(exp(-d1 / (5.0 * s)), w2 * exp(-d2 / (5.0 * s)));
    float fade = smoothstep(0.012, 0.05, g * s) * smoothstep(0.1, 0.45, a);   // no threads where phase is flat or amplitude dies
    core *= fade; halo *= fade;

    float gain = 2.6 + 1.2 * P.e.y + 0.3 * kick;   // P.e.y: loudness smoothed over 1.5 s

    // Sparks: 5 px cells re-rolled 30 times a second.
    uint2 cell = uint2(pos / (5.0 * s));
    float spark = u01(hash3(cell.x, cell.y, uint(time * 30.0))) > 0.985 - 0.10 * snap ? 1.0 : 0.0;

    float thr = 1.5 * core + 0.05 * halo + 0.008 + spark * core * (0.75 * treble + 1.5 * snap);
    float e = a2 * thr * gain;
    e *= 1.0 + 0.3 * ring;
    // Fade toward the irregular edge: no outline, the outermost threads are faint.
    float R = P.e.x;
    float wobble = dot(float4(0.5, 0.4, 0.3, 0.2), cos(float4(2.0, 3.0, 4.0, 5.0) * atan2(pb.y, pb.x) + P.wob));
    float rw = rb * (1.0 + 0.30 * wobble);
    e *= 0.1 + 0.9 * (1.0 - smoothstep(0.2, 1.0, rw / max(R, 1e-3)));
    if (film) {
        float tri = abs(fract(pos.y / (FILM_ROW * s)) - 0.5) * 2.0;   // 0 on a scan line, 1 between two
        e *= mix(1.0, 0.3, smoothstep(0.35, 0.75, tri));
        e *= 1.0 - smoothstep(0.40, 0.5, abs(uvS.y - 0.5));          // a large body fades into the picture's edge
    }

    // Colour
    float q = g * res.y / 540.0;                  // wavenumber in field units (radians per cell)
    float hp = hue + 0.68 + 0.03 * sin(time / 47.0) + 0.09 * clamp(q / 0.2 - 1.0, -1.0, 1.0) + 0.05 * r;
    float3 col = mix(palette(0.0), palette(hp), smoothstep(0.0, 0.6, presence));   // amber at rest
    float sat = mix(0.65, 1.0, clarity) * mix(1.0, 0.85, centroid);
    col = mix(float3(luma(col)), col, sat);
    float centreLine = core * core * core * core;   // only the very centre of a thread goes white
    float3 hot = mix(col, float3(1.0), 0.4 * centreLine * smoothstep(0.55, 0.95, lvl));
    float ember = (1.0 - presence) * (0.75 + 0.25 * sin(6.2831853 * 0.1 * time)) * (0.16 * exp(-r * r / 0.0012) + 0.015 * exp(-r * r / 0.02));
    if (film) {
        hot = mix(col, float3(1.0), 0.35 * centreLine);               // threads run white-hot at the core
        // At rest the ember sits on a hairline: the empty gate.
        ember += (1.0 - presence) * 0.05 * exp(-p.y * p.y / (0.0025 * 0.0025)) * exp(-p.x * p.x / 0.08);
    }
    float3 E = hot * e + col * ember;

    // Afterglow: the previous light, drawn slightly toward the centre so it streams outward.
    float tau = mix(0.12, 0.05, lvl);
    float2 uvP = 0.5 + (uv - 0.5) * (1.0 - (0.04 + 0.10 * lvl) * dt);
    float3 Lp = prev.sample(smp, uvP, level(0)).rgb * exp(-dt / tau);
    if (film) {
        // The previous light slides outward along its own row (screen widths per second) and outlives the
        // music by seconds, so each row keeps a record of what crossed the body's edge, in the opposite colour.
        // Every scan line is its own track: some run faster, a few are far more sensitive.
        float qx = uv.x - 0.5;
        uint row = uint(pos.y / (FILM_ROW * s));
        float fast = u01(pcg(row)), keen = u01(pcg(row + 977u));
        float sx = pos.x - 0.5 - sign(qx) * (FILM_DRIFT.x + FILM_DRIFT.y * abs(qx)) * (0.6 + 0.8 * fast) * dt * res.x;
        int x0 = int(floor(sx)), xm = int(res.x) - 1;
        float4 t0 = prev.read(uint2(uint(clamp(x0, 0, xm)), uint(pos.y)));
        float4 t1 = prev.read(uint2(uint(clamp(x0 + 1, 0, xm)), uint(pos.y)));
        // Alpha marks light that was emitted last frame, not carried: only its bright cores become streak.
        // Each texel is converted before the two are blended, so a thread's own colour never leaks into its streak.
        float3 cool = palette(hp + 0.5);
        float3 c0 = t0.a > 0.5 ? max(peak(t0.rgb) - FILM_FEED.x, 0.0) * FILM_FEED.y * cool : t0.rgb;
        float3 c1 = t1.a > 0.5 ? max(peak(t1.rgb) - FILM_FEED.x, 0.0) * FILM_FEED.y * cool : t1.rgb;
        Lp = mix(c0, c1, sx - floor(sx));
        // Beside a thread the streak is a bright fringe; it falls quickly to its line's level and lingers there.
        float m = peak(Lp), settle = FILM_LEVEL * (0.1 + 2.0 * keen * keen * keen);
        Lp *= max(m * exp(-dt / FILM_TAU.x), min(m, settle) * exp(-dt / FILM_TAU.y)) / max(m, 1e-6);
    }
    float3 L = max(E, Lp);
    if (!all(isfinite(L))) L = float3(0.0);
    return float4(min(L, 64.0), film && luma(Lp) > luma(E) ? 0.0 : 1.0);
}

// ---------------------------------------------------------------- present
struct PresentParams {
    float4 a;   // width, height, time, debug
    float4 b;   // hue, presence, film look (0 or 1), frame bits
    float4 f0, f1, f2;   // twelve features for the meters
    float4 r0, r1, r2, r3;   // rings (age s, strength)
};

float vnoise(float2 x) {
    int2 i = int2(floor(x));
    float2 f = x - floor(x);
    f = f * f * (3.0 - 2.0 * f);
    uint ux = as_type<uint>(i.x), uy = as_type<uint>(i.y);
    float v00 = u01(hash3(ux, uy, 11u)), v10 = u01(hash3(ux + 1u, uy, 11u));
    float v01 = u01(hash3(ux, uy + 1u, 11u)), v11 = u01(hash3(ux + 1u, uy + 1u, 11u));
    return mix(mix(v00, v10, f.x), mix(v01, v11, f.x), f.y);
}
float fbm(float2 x) {
    float v = 0.0, amp = 0.5;
    for (int i = 0; i < 4; i++) { v += amp * vnoise(x); x = x * 2.03 + 17.0; amp *= 0.5; }
    return v;
}

fragment float4 fs_present(VOut in [[stage_in]],
                           texture2d<float> Ltex [[texture(0)]],
                           constant PresentParams& P [[buffer(0)]]) {
    constexpr sampler smp(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float2 res = P.a.xy; float time = P.a.z;
    float hue = P.b.x;
    uint frame = as_type<uint>(P.b.w);
    float2 pos = in.pos.xy, uv = pos / res;
    float2 p = (uv - 0.5) * float2(res.x / res.y, 1.0);
    float r = length(p);

    bool film = P.b.z > 0.5;
    float3 c = Ltex.sample(smp, uv, level(0)).rgb;
    float3 l1 = Ltex.sample(smp, uv, level(1)).rgb, l2 = Ltex.sample(smp, uv, level(2)).rgb;
    float3 l3 = Ltex.sample(smp, uv, level(3)).rgb, l4 = Ltex.sample(smp, uv, level(4)).rgb;
    float3 l5 = Ltex.sample(smp, uv, level(5)).rgb;
    float3 bloom = 0.45 * l1 + 0.30 * l2 + 0.15 * l3 + 0.07 * l4 + 0.03 * l5;
    if (film) {
        // An old lens on film stock: colours fringe sideways, focus is a little soft, and highlights
        // wear the red glow film gives them (halation).
        float2 d = uv - 0.5;
        c.r = Ltex.sample(smp, 0.5 + d * float2(1.004, 1.0), level(0)).r;
        c.b = Ltex.sample(smp, 0.5 + d * float2(0.996, 1.0), level(0)).b;
        c = mix(c, l1, 0.3);
        c += 0.2 * float3(0.9, 0.22, 0.05) * (0.5 * l3 + 0.3 * l4 + 0.2 * l5);
    }
    c += 0.4 * bloom;

    // Ghost of each kick escaping into the void: a thin faint ring, added after the afterglow so it leaves no trail.
    float ghost = 0.0;
    float4 rk[4] = { P.r0, P.r1, P.r2, P.r3 };
    for (int i = 0; i < 4; i++) {
        float tt = rk[i].x, hit = rk[i].y;
        float gx = ((film ? abs(p.x) : r) - (0.04 + 0.75 * pow(tt, 0.8))) / (0.008 + 0.02 * tt);
        ghost += 0.02 * hit * exp(-2.5 * tt) * exp(-gx * gx);
    }
    if (film) ghost *= 2.0 * exp(-p.y * p.y / 0.05);   // a bar of light, not a ruled line
    c += ghost * palette(hue + 0.68 + 0.05 * r);

    // The void is never empty: fog in the complementary hue.
    float3 fogCol = palette(hue + 0.68 + 0.5);
    fogCol = mix(float3(luma(fogCol)), fogCol, 0.6);
    float2 fq = p * 1.6 + float2(time * 0.013, -time * 0.009);
    float fog = 0.5 + 0.25 * sin(fq.x * 1.3 + 1.7 * sin(fq.y * 0.9 + time * 0.021)) + 0.25 * sin(fq.y * 1.7 - 1.3 * sin(fq.x * 0.8 - time * 0.017) + 2.0);
    c += 0.003 * fog * fogCol;

    float mx = max(max(c.r, c.g), c.b);       // hue-preserving soft shoulder on the max channel
    c *= (1.0 - exp(-1.3 * mx)) / max(mx, 1e-6);
    c *= 1.0 - 0.25 * r * r;                  // vignette

    bool bar = film && abs(uv.y - 0.5) > 0.5 * min(1.0, res.x / res.y / 2.39);   // letterbox
    if (bar) c = float3(0.0);

    // Meters (debug): the twelve features, lower left.
    if (P.a.w > 0.5) {
        float s = res.y / 1080.0;
        float bw = 10.0 * s, gap = 4.0 * s, bh = 90.0 * s, m = 24.0 * s;
        float y1 = res.y - m;
        float idx = floor((pos.x - m) / (bw + gap));
        float fx = pos.x - m - idx * (bw + gap);
        if (idx >= 0.0 && idx < 12.0 && fx <= bw && pos.y <= y1 && pos.y >= y1 - bh) {
            float fv[12] = { P.f0.x, P.f0.y, P.f0.z, P.f0.w, P.f1.x, P.f1.y, P.f1.z, P.f1.w, P.f2.x, P.f2.y, P.f2.z, P.f2.w };
            float v = fv[int(idx)];
            c = ((y1 - pos.y) / bh <= v) ? float3(0.9, 0.9, 0.9) : float3(0.05, 0.05, 0.06);
        }
    }

    // Grain (24 Hz) and dither, in display space so it is the size it claims to be.
    uint tf = uint(time * 24.0);
    uint2 px = uint2(pos);
    float grain = (u01(hash3(px.x, px.y, tf + 7919u)) - 0.5) * 2.0 * (film ? (bar ? 0.0 : 4.0) : 1.5) / 255.0;
    float dith = (u01(hash3(px.x, px.y, frame)) + u01(hash3(px.y, px.x, frame + 1u)) - 1.0) * 0.5 / 255.0;
    float3 cs = clamp(lin2srgb(c) + grain + dith, 0.0, 1.0);
    return float4(srgb2lin(cs), 1.0);
}
"""#
