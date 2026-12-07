// Metal shaders for the melt, compiled at runtime (so building needs only the Command Line
// Tools, not Xcode's offline `metal` compiler).
// A port of the tuning page's WebGL shaders (playground/melt.html). Differences:
//   - Metal's y axis points down, so "upstream" (above) is -y here.
//   - The simulation can run at a lower resolution than the screen; spots that have never
//     moved ("pristine") are drawn from the full-resolution screenshot, so text stays sharp
//     until it melts.

let meltShaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct VOut { float4 pos [[position]]; };

// One triangle that covers the whole target
vertex VOut melt_vertex(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

static inline uint pcg(uint v) {
    uint s = v * 747796405u + 2891336453u;
    uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}
static inline float rnd(uint a, uint b) { return float(pcg(a ^ pcg(b))) * (1.0 / 4294967296.0); }
static inline float luma(float3 c) { return clamp(dot(c, float3(0.299, 0.587, 0.114)), 0.0, 1.0); }
static inline float vnoise(float x, uint seed) {
    float i = floor(x), f = x - i, s = f * f * (3.0 - 2.0 * f);
    return mix(rnd(uint(int(i)), seed), rnd(uint(int(i) + 1), seed), s);
}

struct StepU {
    float resX, resY, frame, dt, time, delay, buildUp, seed;
    float wfSpacing, wfCover, wfEdge, wfStagger, brightPow, dripVar;
    float gravity, maxSpeed, drag, wobble, smooth;
    float bhSpeed, bhSpread, bhSat, bhBright;
};

// state: rgb = paint colour, a = 1 - speed.  extra: r = paint pulled from the colour screen
// behind (always flows), g = pristine (never moved: show the full-resolution screenshot).
struct StepOut {
    float4 state [[color(0)]];
    float4 extra [[color(1)]];
};

static inline float speedAt(texture2d<float> st, int2 q, int2 R) {
    return 1.0 - st.read(uint2(clamp(q, int2(0), R - 1))).a;
}

// The colour screen behind: a smooth, fully saturated rainbow drifting across the screen and in
// time. uv has y up, as in the playground.
static float3 behind(float2 uv, float t, constant StepU& u) {
    float h = t * u.bhSpeed + (uv.x * 0.6 + (1.0 - uv.y) * 0.4) * u.bhSpread
            + 0.06 * sin(6.2831853 * (uv.y * 1.3 - uv.x * 0.7) + fmod(t * 0.3, 6.2831853));
    float3 c = clamp(abs(fract(h + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)) * 6.0 - 3.0) - 1.0, 0.0, 1.0);
    c = c * c * (3.0 - 2.0 * c);
    return mix(float3(luma(c)), c, u.bhSat) * u.bhBright;
}

// Per-column values that stay fixed for a whole run, computed once (they only depend on x and
// the seed): r = waterfall strength, g = streak variation, b = start time.
fragment float4 melt_columns(VOut in [[stage_in]], constant StepU& u [[buffer(0)]]) {
    float x = floor(in.pos.x) + 0.5;
    uint sd = uint(u.seed);
    float n = 0.7 * vnoise(x / u.wfSpacing, 51u + sd) + 0.3 * vnoise(x / (u.wfSpacing * 0.37), 52u + sd);
    float th = mix(0.85, 0.15, u.wfCover);
    float wf = smoothstep(th - u.wfEdge, th + u.wfEdge, n);
    float colVar = mix(1.0, rnd(uint(x), 37u + sd), u.dripVar);
    float start = u.delay + vnoise(x / u.wfSpacing, 53u + sd) * u.wfStagger;
    return float4(wf, colVar, start, 1.0);
}

// Copies the screenshot into the simulation (2x2 average when the simulation is half size)
struct InitU { float simW, simH; };
fragment StepOut melt_init(VOut in [[stage_in]],
                           constant InitU& u [[buffer(0)]],
                           texture2d<float> orig [[texture(0)]]) {
    constexpr sampler lin(coord::normalized, filter::linear, address::clamp_to_edge);
    float3 c = orig.sample(lin, in.pos.xy / float2(u.simW, u.simH)).rgb;
    StepOut o;
    o.state = float4(c, 1.0);
    o.extra = float4(0.0, 1.0, 0.0, 1.0);
    return o;
}

// One melt step
fragment StepOut melt_step(VOut in [[stage_in]],
                           constant StepU& u [[buffer(0)]],
                           texture2d<float> st [[texture(0)]],
                           texture2d<float> ex [[texture(1)]],
                           texture2d<float> cols [[texture(2)]]) {
    constexpr sampler lin(coord::pixel, filter::linear, address::clamp_to_edge);
    int2 R = int2(int(u.resX), int(u.resY));
    int2 p = int2(in.pos.xy);
    uint frame = uint(u.frame), sd = uint(u.seed);
    float x = float(p.x) + 0.5;

    // Waterfalls: bands of neighbouring columns; placement changes with the seed (see melt_columns)
    float4 column = cols.read(uint2(uint(p.x), 0u));
    float wf = column.r, colVar = column.g, start = column.b;
    float lr = clamp((u.time - start) / u.buildUp, 0.0, 1.0);
    lr = lr * lr * (3.0 - 2.0 * lr);

    // Speed of the paint arriving here: the fastest of this pixel and the ones just above
    float own = speedAt(st, p, R);
    float s = own;
    for (int k = 1; k <= 8; k++) {
        if (float(k) > u.maxSpeed * u.dt + 1.0) break;
        s = max(s, speedAt(st, p - int2(0, k), R));
    }
    float vy = s * u.maxSpeed;
    float vx = 0.0;
    if (u.wobble > 0.0) {
        // The wobble's 60 px wavelength is in playground pixels (2240 tall), like every length
        float k = u.resY / 2240.0;
        vx = u.wobble * vy * 2.0 * (vnoise((float(R.y - 1 - p.y) + x * 0.37) / (60.0 * k) + u.time * 0.4, 61u + sd) - 0.5);
    }

    // Fetch from upstream: smooth (blended) or crisp (whole-pixel jumps)
    float2 src = in.pos.xy + float2(-vx, -vy) * u.dt;
    float4 smoothC = st.sample(lin, src);
    float3 c = smoothC.rgb;
    if (u.smooth < 1.0) {
        float2 jitter = float2(rnd(uint(p.y) + 977u, frame * 2u + 1u), rnd(uint(p.x), frame * 2u + sd));
        float4 crisp = st.read(uint2(clamp(int2(floor(src - 0.5 + jitter)), int2(0), R - 1)));
        c = mix(crisp.rgb, smoothC.rgb, u.smooth);
    }
    float sp = 1.0 - smoothC.a;
    float hole = ex.sample(lin, src).r;
    float pristine = s > 0.0 ? 0.0 : ex.read(uint2(p)).g;

    // Tearing: this spot's paint is moving, but the paint it would pull down is much slower (or
    // past the top edge). Instead of stretching the slow paint, the colour screen behind shows
    // through and the flow picks it up.
    if (own > 0.05) {
        int2 sq = clamp(int2(floor(src)), int2(0), R - 1);
        bool gap = src.y <= 0.0 || p.y <= 0
                || speedAt(st, sq, R) < 0.3 * own || speedAt(st, p - int2(0, 1), R) < 0.3 * own;
        if (gap) {
            float2 uv = in.pos.xy / float2(R);
            c = behind(float2(uv.x, 1.0 - uv.y), u.time, u);
            hole = 1.0;
            sp = max(sp, own);
        } else if (sq.y <= 0 || speedAt(st, sq - int2(0, 1), R) < 0.3 * own) {
            // just below a gap: take the source pixel whole, so no slow paint blends in
            c = st.read(uint2(sq)).rgb;
            hole = ex.read(uint2(sq)).r;
            sp = speedAt(st, sq, R);
        }
    }

    // Gravity pulls bright paint, and everything pulled from behind, inside waterfalls;
    // dim paint thickens and stops.
    float gate = wf * colVar * max(powr(luma(c), u.brightPow), hole) * lr;
    sp += u.gravity / u.maxSpeed * gate * u.dt;
    sp -= u.drag * u.dt * sp * (1.0 - gate);
    sp = clamp(sp, 0.0, 1.0);

    // Store the speed dithered, so slow accelerations still add up in 8 bits
    uint id = uint(p.x) + uint(p.y) * 65521u;
    float q = floor(sp * 255.0 + rnd(id, frame * 5u + 3u)) / 255.0;
    StepOut o;
    o.state = float4(c, 1.0 - clamp(q, 0.0, 1.0));
    o.extra = float4(hole, pristine, 0.0, 1.0);
    return o;
}

struct ShowU { float outW, outH, t, ramp, hue, hueSpeed, hueScale, chroma, mark; };

// The picture at uv: the melt, or the full-resolution screenshot where nothing has moved yet
// (pr = how pristine this spot is, sampled once per pixel)
static inline float3 colorAt(texture2d<float> st, texture2d<float> orig, sampler s, float2 uv, float pr) {
    if (pr >= 0.998) return orig.sample(s, uv).rgb;
    float3 m = st.sample(s, uv).rgb;
    if (pr > 0.002) m = mix(m, orig.sample(s, uv).rgb, pr);
    return m;
}

static float3 hueRotate(float3 c, float a) {
    const float3x3 toYIQ = float3x3(float3(0.299, 0.596, 0.211), float3(0.587, -0.274, -0.523),
                                    float3(0.114, -0.322, 0.312));
    const float3x3 toRGB = float3x3(float3(1.0, 1.0, 1.0), float3(0.956, -0.272, -1.106),
                                    float3(0.621, -0.647, 1.703));
    float3 y = toYIQ * c;
    float cs = cos(a), sn = sin(a);
    y.yz = float2x2(float2(cs, sn), float2(-sn, cs)) * y.yz;
    return toRGB * y;
}

// Shows the melt: colour fringe and hue waves over the whole picture
fragment float4 melt_show(VOut in [[stage_in]],
                          constant ShowU& u [[buffer(0)]],
                          texture2d<float> st [[texture(0)]],
                          texture2d<float> ex [[texture(1)]],
                          texture2d<float> orig [[texture(2)]]) {
    constexpr sampler lin(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uv = in.pos.xy / float2(u.outW, u.outH);
    float dx = u.chroma * u.ramp / u.outW;
    float pr = ex.sample(lin, uv).g;
    float3 c;
    if (dx > 0.0) {
        c = float3(colorAt(st, orig, lin, uv + float2(dx, 0.0), pr).r,
                   colorAt(st, orig, lin, uv, pr).g,
                   colorAt(st, orig, lin, uv - float2(dx, 0.0), pr).b);
    } else {
        c = colorAt(st, orig, lin, uv, pr);
    }
    float2 g = float2(uv.x, 1.0 - uv.y);
    float w = 0.5 + 0.5 * sin((g.y + g.x * 0.4) * u.hueScale * 6.2831853 + fmod(u.t * u.hueSpeed, 6.2831853));
    c = hueRotate(c, u.hue * u.ramp * w * w * 3.14159);

    // Which view is this? For the first seconds of a run, each view stamps a 3-bit code into two
    // 4 x 4 px patches near the bottom-left corner: the code's colour, then its opposite. A tiny
    // screenshot of the corner then tells which view macOS shows (see MeltShow).
    if (u.mark >= 0.0) {
        float2 q = in.pos.xy;
        if (q.y >= u.outH - 8.0 && q.y < u.outH - 4.0 && q.x >= 4.0 && q.x < 12.0) {
            uint code = uint(u.mark);
            float3 bits = float3(float(code & 1u), float((code >> 1) & 1u), float((code >> 2) & 1u));
            c = q.x < 8.0 ? bits : 1.0 - bits;
        }
    }
    return float4(clamp(c, 0.0, 1.0), 1.0);
}
"""#
