# ADR-004: Studio converts to NV12 on the GPU, into the encoder's own IOSurface buffers

Date: 2026-12-10. Status: accepted.

**Decision.** After compositing a screen in BGRA, a compute kernel writes BT.709 video-range Y and
CbCr planes into a `CVPixelBuffer` taken from the `VTCompressionSession`'s pixel-buffer pool
(`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`, IOSurface/Metal compatible), through
`CVMetalTextureCache` views of each plane.

**Why.** The hardware encoder consumes 4:2:0 natively; no CPU conversion, no hidden copy, and the
same command buffer that composites also produces the encoder input.
**Watch.** The receiver must interpret the stream as BT.709 limited range (signalled in the SPS
VUI via VideoToolbox colour properties).
