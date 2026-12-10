import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One encoded access unit, Annex-B, parameter sets in-band on keyframes.
struct EncodedFrame {
    let data: Data
    let isKeyframe: Bool
    let hasParameterSets: Bool
    let frameNumber: UInt32
    let captureUs: UInt64
    let encodedUs: UInt64
}

/// Hardware H.264 encoding with VideoToolbox, tuned for latency: real-time, no frame
/// reordering (no B-frames), low-latency rate control, keyframes on demand.
final class H264Encoder: @unchecked Sendable {
    struct Settings: Equatable {
        var width: Int
        var height: Int
        var fps: Int
        var bitrateKbps: Int
        var lowLatency: Bool
    }

    let settings: Settings
    /// Called on VideoToolbox's thread for each encoded frame.
    var onFrame: ((EncodedFrame) -> Void)?
    /// Called on VideoToolbox's thread when a submitted frame produced no output (the rate
    /// controller skipped it, or encoding failed). The bitstream stays valid; nothing was lost.
    var onSkipped: ((UInt32) -> Void)?
    private var session: VTCompressionSession?
    private let forceKeyframe = LockBox(true)
    let lowLatencyRateControl: Bool

    init(settings: Settings) throws {
        self.settings = settings
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: settings.width,
            kCVPixelBufferHeightKey: settings.height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var created: VTCompressionSession?
        var usedLowLatency = settings.lowLatency
        func make(_ lowLatency: Bool) -> OSStatus {
            var spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            if lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            return VTCompressionSessionCreate(allocator: nil, width: Int32(settings.width), height: Int32(settings.height),
                                              codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
                                              imageBufferAttributes: pixelAttributes as CFDictionary,
                                              compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                              compressionSessionOut: &created)
        }
        var status = make(usedLowLatency)
        if status != noErr && usedLowLatency {
            usedLowLatency = false
            status = make(false)
        }
        guard status == noErr, let session = created else { throw StudioError.encoder("VTCompressionSessionCreate failed (\(status))") }
        self.session = session
        lowLatencyRateControl = usedLowLatency

        func set(_ key: CFString, _ value: Any) {
            let s = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if s != noErr { Log.video.notice("encoder property \(key as String, privacy: .public) not accepted (\(s))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_AverageBitRate, settings.bitrateKbps * 1000)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, settings.fps)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, 0)
        if !usedLowLatency {
            // Standard rate control: no skipped frames; cap any one second at 1.5× the average.
            let bytesPerSecond = settings.bitrateKbps * 1000 / 8 * 3 / 2
            set(kVTCompressionPropertyKey_DataRateLimits, [bytesPerSecond, 1.0] as CFArray)
        }
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, settings.fps * 2)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 2)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)
        Log.video.info("H.264 encoder \(settings.width)x\(settings.height)@\(settings.fps) \(settings.bitrateKbps) kbit/s, low-latency RC \(usedLowLatency)")
    }

    deinit { invalidate() }

    func invalidate() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
    }

    /// The encoder's own IOSurface-backed NV12 buffers; the GPU writes straight into these.
    var pixelBufferPool: CVPixelBufferPool? { session.flatMap { VTCompressionSessionGetPixelBufferPool($0) } }

    func requestKeyframe() { forceKeyframe.set(true) }

    func encode(_ pixelBuffer: CVPixelBuffer, frameNumber: UInt32, captureUs: UInt64) {
        guard let session else { return }
        let key = forceKeyframe.mutate { k -> Bool in let v = k; k = false; return v }
        let props: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let pts = CMTime(value: CMTimeValue(captureUs), timescale: 1_000_000)
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                                     duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard let self else { return }
            if status == noErr, let sample, let frame = Self.annexB(sample, frameNumber: frameNumber, captureUs: captureUs) {
                self.onFrame?(frame)
            } else {
                self.onSkipped?(frameNumber)
            }
        }
        if status != noErr {
            onSkipped?(frameNumber)
            Log.video.error("encode failed \(status)")
            if key { forceKeyframe.set(true) }
        }
    }

    /// AVCC (length-prefixed) sample → Annex-B, with SPS/PPS prepended on keyframes.
    static func annexB(_ sample: CMSampleBuffer, frameNumber: UInt32, captureUs: UInt64) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var notSync = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        }
        let isKey = !notSync
        let start: [UInt8] = [0, 0, 0, 1]
        var out = Data()
        var nalLength: Int32 = 4
        var hasParams = false
        if isKey, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: &nalLength)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: start)
                    out.append(ptr, count: size)
                    hasParams = true
                }
            }
        }
        let total = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: total)
        let copied = avcc.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: raw.baseAddress!)
        }
        guard copied == noErr else { return nil }
        let lengthSize = Int(nalLength)
        var offset = 0
        out.reserveCapacity(out.count + total + 16)
        while offset + lengthSize <= total {
            var len = 0
            for k in 0..<lengthSize { len = len << 8 | Int(avcc[offset + k]) }
            offset += lengthSize
            guard len > 0, offset + len <= total else { break }
            out.append(contentsOf: start)
            out.append(avcc[offset..<(offset + len)])
            offset += len
        }
        return EncodedFrame(data: out, isKeyframe: isKey, hasParameterSets: hasParams, frameNumber: frameNumber,
                            captureUs: captureUs, encodedUs: StudioClock.nowUs())
    }
}
