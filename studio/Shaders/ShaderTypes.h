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
} CompositeUniforms;

typedef struct {
    uint32_t mode;      // 0 = test card, 1 = latency clock
    uint32_t frame;     // frame counter
    float fps;
    float pad;
} PatternUniforms;

#endif
