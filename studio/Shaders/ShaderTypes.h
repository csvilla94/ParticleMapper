// Structs shared by Swift and Metal. The only place they are defined.
#ifndef ShaderTypes_h
#define ShaderTypes_h

#include <simd/simd.h>

/// One textured quad drawn into a screen. Rects are normalised (0…1, y down):
/// dstRect = (minX, minY, maxX, maxY) in the screen, srcRect the same in the source.
typedef struct {
    simd_float4 dstRect;
    simd_float4 srcRect;
    float brightness;   // added, -1…1
    float contrast;     // multiplier around 0.5
    float gamma;        // 1 = unchanged
    float opacity;      // 0…1
    // Corner-pin. When warped != 0 the quad's corners are p01.xy (top-left), p01.zw (top-right),
    // p23.xy (bottom-left), p23.zw (bottom-right), normalised screen coordinates (y down), and
    // q holds the projective weight of each corner in that order, for perspective-correct
    // texturing. When warped == 0, dstRect places an upright rectangle and q is ignored.
    simd_float4 p01;
    simd_float4 p23;
    simd_float4 q;
    uint32_t warped;
    uint32_t pad0, pad1, pad2;
} CompositeUniforms;

/// A warped screen's vertex: clip-space position (homogeneous) and source uv in uv.xy.
typedef struct {
    simd_float4 position;
    simd_float4 uv;
} MeshVertex;

/// One mask outline: `count` points from `first`, in pixels.
typedef struct {
    uint32_t first;
    uint32_t count;
    uint32_t keep;      // 0 = hide inside, 1 = show only inside
    float featherPx;
} MaskShape;

typedef struct {
    uint32_t mode;      // 0 = test card, 1 = latency clock
    uint32_t frame;     // frame counter
    float fps;
    float pad;
} PatternUniforms;

#endif
