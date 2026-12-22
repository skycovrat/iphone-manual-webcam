import CoreMedia
import Foundation
import VideoToolbox

/// Hardware H.264 encoder (VideoToolbox) configured for low latency (TECH_SPEC §5).
/// Output is Annex-B; parameter sets are reported separately for VideoConfig.
final class H264Encoder: @unchecked Sendable {
    struct Output {
        var annexB: Data
        var keyframe: Bool
        var ptsUs: UInt64
        var width: UInt16
        var height: UInt16
        var parameterSets: Data?  // set on keyframes
    }

    private var session: VTCompressionSession?
    private(set) var width: Int32 = 0
    private(set) var height: Int32 = 0
    private var pixelFormat: OSType = 0
    private var fps: Int32 = 30
    private var bitrateKbps: Int = 12000
    private var forceKeyframe = true
    private let lock = NSLock()

    // Frames handed to the encoder and not yet returned. If the encoder is slower than the camera,
    // frames pile up inside it and every one of them adds a frame of delay, so a new frame is simply
    // skipped while too many are still inside. Guarded by `flightLock` (never held while calling into
    // VideoToolbox: the output callback takes it, and `invalidate()` waits for the callbacks).
    private let flightLock = NSLock()
    private var inFlight = 0
    private var maxInFlight = 2
    private var flightGeneration = 0
    private var skipWindowStart: TimeInterval = 0
    private var skippedInWindow = 0
    private var lowLatencyAtLargeSize = false
    private var pipelinedAtLargeSize = false
    private var rebuildRequested = false
    var onOutput: ((Output) -> Void)?
    var onError: ((OSStatus) -> Void)?

    deinit { invalidate() }

    func configure(fps: Int, bitrateKbps: Int) {
        lock.lock()
        defer { lock.unlock() }
        self.fps = Int32(fps)
        self.bitrateKbps = bitrateKbps
        if let s = session { applyRate(s) }
        forceKeyframe = true
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframe = true
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        if let s = session {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
        session = nil
        width = 0
        height = 0
    }

    func encode(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        // Skip the frame before anything else is consumed (a pending keyframe request stays pending).
        flightLock.lock()
        if inFlight >= maxInFlight {
            noteSkippedFrame()
            flightLock.unlock()
            return
        }
        let rebuild = rebuildRequested
        rebuildRequested = false
        flightLock.unlock()
        lock.lock()
        let pixelType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if session == nil || rebuild || w != width || h != height || pixelType != pixelFormat {
            lock.unlock()
            invalidate()
            lock.lock()
            guard createSession(width: w, height: h) else {
                lock.unlock()
                onError?(-1)
                return
            }
            pixelFormat = pixelType
        }
        let s = session!
        let key = forceKeyframe
        forceKeyframe = false
        lock.unlock()

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let props: CFDictionary? = key ? ([kVTEncodeFrameOptionKey_ForceKeyFrame: true] as [CFString: Any]) as CFDictionary : nil
        flightLock.lock()
        inFlight += 1
        let generation = flightGeneration
        flightLock.unlock()
        let status = VTCompressionSessionEncodeFrame(
            s, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, buffer in
            guard let self else { return }
            self.finishFlight(generation)
            guard status == noErr, let buffer else {
                self.onError?(status)
                return
            }
            self.handle(buffer)
        }
        if status != noErr {
            finishFlight(generation)
            onError?(status)
        }
    }

    private func finishFlight(_ generation: Int) {
        flightLock.lock()
        if generation == flightGeneration { inFlight = max(0, inFlight - 1) }
        flightLock.unlock()
    }

    /// Call with `flightLock` held. If a low-latency session at 4K keeps skipping frames (10 within
    /// 2 s), it cannot keep up on this phone: rebuild it with the pipelined encoder instead.
    private func noteSkippedFrame() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - skipWindowStart > 2 { skipWindowStart = now; skippedInWindow = 0 }
        skippedInWindow += 1
        if skippedInWindow >= 10, lowLatencyAtLargeSize {
            pipelinedAtLargeSize = true
            lowLatencyAtLargeSize = false
            rebuildRequested = true
        }
    }

    /// Low-latency rate control removes the encoder's pipelining. Up to 1440p that costs nothing, but at
    /// 4K60 it capped real devices at ~42 fps (iPhone 15 Pro Max, docs/perf.md), so above 1440p use the
    /// normal real-time encoder (still no B-frames, at most one frame of delay). 4K30 starts in low-latency
    /// mode and switches to the pipelined encoder by itself if the phone cannot keep up (see noteSkippedFrame).
    static let lowLatencyMaxPixels = Int32(2560 * 1440)

    private func createSession(width w: Int32, height h: Int32) -> Bool {
        flightLock.lock()
        let pipelined = pipelinedAtLargeSize
        flightLock.unlock()
        let lowLatency = w * h <= Self.lowLatencyMaxPixels || (fps <= 30 && !pipelined)
        let spec: [CFString: Any] = lowLatency ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] : [:]
        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil, width: w, height: h, codecType: kCMVideoCodecType_H264,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if status != noErr && lowLatency {
            s = nil
            status = VTCompressionSessionCreate(
                allocator: nil, width: w, height: h, codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: lowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        if !lowLatency {
            // One frame of delay lets the hardware encoder overlap consecutive frames (0 makes it work one
            // frame at a time, which can cap 4K60 below real time on older chips).
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1))
        }
        width = w
        height = h
        applyRate(s)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        forceKeyframe = true
        flightLock.lock()
        flightGeneration += 1
        inFlight = 0
        maxInFlight = lowLatency ? 2 : 3
        lowLatencyAtLargeSize = lowLatency && w * h > Self.lowLatencyMaxPixels
        skippedInWindow = 0
        flightLock.unlock()
        return true
    }

    private func applyRate(_ s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateKbps * 1000))
        let interval = width > 2560 ? fps : fps * 2
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: interval))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
    }

    private func handle(_ buffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(buffer),
              let format = CMSampleBufferGetFormatDescription(buffer) else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0,
              dimensions.width <= Int32(UInt16.max), dimensions.height <= Int32(UInt16.max) else { return }
        let length = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: length)
        let copied = avcc.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr else { return }

        var keyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            keyframe = !notSync
        }
        var parameterSets: Data?
        if keyframe, let fd = CMSampleBufferGetFormatDescription(buffer) {
            parameterSets = Self.parameterSets(fd)
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let ptsUs = pts.isValid ? UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000)) : 0
        onOutput?(Output(annexB: AnnexB.fromAVCC(avcc), keyframe: keyframe, ptsUs: ptsUs,
                         width: UInt16(dimensions.width), height: UInt16(dimensions.height), parameterSets: parameterSets))
    }

    static func parameterSets(_ fd: CMFormatDescription) -> Data {
        var out = Data()
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                out.append(contentsOf: AnnexB.startCode)
                out.append(ptr, count: size)
            }
        }
        return out
    }
}

enum AnnexB {
    static let startCode: [UInt8] = [0, 0, 0, 1]

    /// Converts 4-byte big-endian length-prefixed NAL units (AVCC) to Annex-B.
    static func fromAVCC(_ avcc: Data) -> Data {
        var out = Data()
        out.reserveCapacity(avcc.count + 16)
        let bytes = [UInt8](avcc)
        var i = 0
        while i + 4 <= bytes.count {
            let len = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            i += 4
            guard len <= bytes.count - i else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: bytes[i..<(i + len)])
            i += len
        }
        return out
    }
}
