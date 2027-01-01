#include <metal_stdlib>
#include "ShaderTypes.h"
using namespace metal;

// MARK: - Compositor: one textured quad per draw (Phase 1: a full-frame slice)

struct QuadOut {
    float4 position [[position]];
    float3 uvq;   // uv * q, q: divided per fragment (perspective-correct corner-pin)
};

vertex QuadOut compositeVertex(uint vid [[vertex_id]], constant CompositeUniforms& u [[buffer(0)]]) {
    // Triangle strip corners: (0,0) (1,0) (0,1) (1,1), y down.
    float2 corner = float2(vid & 1, vid >> 1);
    float2 p = mix(u.dstRect.xy, u.dstRect.zw, corner);
    float q = 1.0;
    if (u.warped != 0) {
        const float2 pts[4] = { u.p01.xy, u.p01.zw, u.p23.xy, u.p23.zw };
        p = pts[vid];
        q = u.q[vid];
    }
    QuadOut o;
    o.position = float4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
    o.uvq = float3(mix(u.srcRect.xy, u.srcRect.zw, corner) * q, q);
    return o;
}

vertex QuadOut meshVertex(uint vid [[vertex_id]], const device MeshVertex* v [[buffer(0)]]) {
    QuadOut o;
    o.position = v[vid].position;
    o.uvq = float3(v[vid].uv.xy, 1.0);
    return o;
}

fragment float4 compositeFragment(QuadOut in [[stage_in]],
                                  texture2d<float> source [[texture(0)]],
                                  constant CompositeUniforms& u [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 c = source.sample(s, in.uvq.xy / in.uvq.z).rgb;
    c = (c - 0.5) * u.contrast + 0.5 + u.brightness;
    c = pow(saturate(c), float3(1.0 / max(u.gamma, 0.01)));
    return float4(c * u.opacity, 1.0);
}

// MARK: - NV12: BGRA screen texture → BT.709 video-range Y and CbCr planes

kernel void bgraToNV12(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> yPlane [[texture(1)]],
                       texture2d<float, access::write> cbcrPlane [[texture(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
    // One thread per 2x2 block: 4 luma samples, 1 averaged chroma sample.
    if (gid.x >= cbcrPlane.get_width() || gid.y >= cbcrPlane.get_height()) return;
    const float3 kY = float3(0.2126, 0.7152, 0.0722);
    float3 sum = 0.0;
    for (uint dy = 0; dy < 2; dy++) {
        for (uint dx = 0; dx < 2; dx++) {
            uint2 p = uint2(gid.x * 2 + dx, gid.y * 2 + dy);
            uint2 q = min(p, uint2(src.get_width() - 1, src.get_height() - 1));
            float3 rgb = saturate(src.read(q).rgb);
            sum += rgb;
            if (p.x < yPlane.get_width() && p.y < yPlane.get_height()) {
                float y = dot(rgb, kY);
                yPlane.write(float4((16.0 + 219.0 * y) / 255.0, 0, 0, 0), p);
            }
        }
    }
    float3 rgb = sum * 0.25;
    float y = dot(rgb, kY);
    float cb = (rgb.b - y) / 1.8556;
    float cr = (rgb.r - y) / 1.5748;
    cbcrPlane.write(float4((128.0 + 224.0 * cb) / 255.0, (128.0 + 224.0 * cr) / 255.0, 0, 0), gid);
}

// MARK: - Built-in test patterns

static float box(float2 p, float2 lo, float2 hi) {
    return (p.x >= lo.x && p.x < hi.x && p.y >= lo.y && p.y < hi.y) ? 1.0 : 0.0;
}

kernel void testPattern(texture2d<float, access::write> out [[texture(0)]],
                        constant PatternUniforms& u [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
    float2 size = float2(out.get_width(), out.get_height());
    float2 px = float2(gid) + 0.5;
    float2 p = px / size;
    float3 c = float3(0.06);
    float t = float(u.frame) / max(u.fps, 1.0);

    if (u.mode == 0) {
        // Test card: 16x9 grid, border, corner markers, crosshair, colour bars, grey ramp, moving bar.
        float2 cell = size / float2(16.0, 9.0);
        float2 g = fmod(px, cell);
        float2 d = min(g, cell - g);
        if (min(d.x, d.y) < 1.5) c = float3(0.45);
        float2 e = min(px, size - px);
        if (min(e.x, e.y) < 4.0) c = float3(1.0);
        float m = min(size.x, size.y) * 0.08;
        if ((e.x < m && e.y < 12.0) || (e.y < m && e.x < 12.0)) c = float3(1.0, 0.82, 0.25);
        float2 centre = abs(px - size * 0.5);
        if ((centre.x < 2.0 && centre.y < m) || (centre.y < 2.0 && centre.x < m)) c = float3(1.0);
        if (p.y > 0.62 && p.y < 0.72 && p.x > 0.125 && p.x < 0.875) {
            int bar = int((p.x - 0.125) / 0.75 * 8.0);
            const float3 bars[8] = { float3(1), float3(1,1,0), float3(0,1,1), float3(0,1,0),
                                     float3(1,0,1), float3(1,0,0), float3(0,0,1), float3(0) };
            c = bars[clamp(bar, 0, 7)];
        }
        if (p.y > 0.72 && p.y < 0.78 && p.x > 0.125 && p.x < 0.875) c = float3((p.x - 0.125) / 0.75);
        float barX = fract(t / 4.0);
        if (abs(p.x - barX) * size.x < 3.0 && p.y > 0.3 && p.y < 0.6) c = float3(1.0);
    } else {
        // Latency clock: 16-bit binary frame counter, a 60-step track and a sweeping bar.
        c = float3(0.0);
        uint frame = u.frame;
        for (uint i = 0; i < 16; i++) {
            float x0 = 0.05 + float(i) * 0.05625;
            float inside = box(p, float2(x0 + 0.004, 0.12), float2(x0 + 0.05225, 0.32));
            if (inside > 0.0) c = ((frame >> (15 - i)) & 1u) ? float3(1.0) : float3(0.18);
        }
        uint step = frame % 60u;
        for (uint i = 0; i < 60; i++) {
            float x0 = 0.05 + float(i) * 0.015;
            if (box(p, float2(x0 + 0.001, 0.42), float2(x0 + 0.014, 0.52)) > 0.0) {
                c = (i == step) ? float3(1.0, 0.82, 0.25) : ((i % 10u == 0u) ? float3(0.35) : float3(0.15));
            }
        }
        float barX = float(frame % 120u) / 120.0;
        if (p.y > 0.6 && p.y < 0.9 && abs(p.x - barX) * size.x < 4.0) c = float3(1.0);
        if (p.y > 0.6 && p.y < 0.9 && fmod(px.x, size.x / 12.0) < 1.5) c = max(c, float3(0.3));
    }
    out.write(float4(c, 1.0), gid);
}

// MARK: - Masks

/// Visibility of every pixel (1 = shown). "Hide" shapes remove what they cover; when there are
/// "keep" shapes, only what at least one of them covers is shown. Edges are anti-aliased.
kernel void maskRaster(texture2d<float, access::write> out [[texture(0)]],
                       const device MaskShape* shapes [[buffer(0)]],
                       const device float2* points [[buffer(1)]],
                       constant uint& count [[buffer(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
    const float2 p = float2(gid) + 0.5;
    float shown = 1.0, kept = 0.0;
    bool anyKeep = false;
    for (uint m = 0; m < count; m++) {
        const MaskShape s = shapes[m];
        float d2 = INFINITY;
        bool inside = false;
        for (uint i = 0; i < s.count; i++) {
            const float2 a = points[s.first + i], b = points[s.first + (i + 1) % s.count];
            const float2 e = b - a, v = p - a;
            const float2 near = v - e * saturate(dot(v, e) / max(dot(e, e), 1e-6));
            d2 = min(d2, dot(near, near));
            if ((a.y > p.y) != (b.y > p.y) && p.x < a.x + e.x * (p.y - a.y) / e.y) inside = !inside;
        }
        const float dist = inside ? sqrt(d2) : -sqrt(d2);
        const float cover = saturate(dist / max(s.featherPx, 1.0) + 0.5);
        if (s.keep != 0) { anyKeep = true; kept = max(kept, cover); } else { shown *= 1.0 - cover; }
    }
    out.write(float4(anyKeep ? shown * kept : shown), gid);
}

struct MaskOut { float4 position [[position]]; };

vertex MaskOut maskVertex(uint vid [[vertex_id]]) {
    MaskOut o;   // one triangle covering the screen
    o.position = float4(vid == 1 ? 3.0 : -1.0, vid == 2 ? 3.0 : -1.0, 0.0, 1.0);
    return o;
}

/// Alpha = visibility; blending multiplies the picture by it.
fragment float4 maskFragment(MaskOut in [[stage_in]], texture2d<float, access::read> mask [[texture(0)]]) {
    return float4(0.0, 0.0, 0.0, mask.read(uint2(in.position.xy)).r);
}
