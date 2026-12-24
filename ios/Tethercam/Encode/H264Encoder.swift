import CoreMedia
import Foundation
import VideoToolbox

/// Hardware H.264 or HEVC encoder (VideoToolbox) configured for low latency (TECH_SPEC §5).
/// Output is Annex-B; parameter sets are reported separately for VideoConfig.
final class H264Encoder: @unchecked Sendable {
    struct Output {
        var annexB: Data
        var keyframe: Bool
        var ptsUs: UInt64
        var width: UInt16
        var height: UInt16
        var parameterSets: Data?  // set on keyframes
        var hevc: Bool
        var encodeUs: UInt64  // time from handing the frame to the encoder until it came out
    }

    private var session: VTCompressionSession?
    private(set) var width: Int32 = 0
    private(set) var height: Int32 = 0
    private var pixelFormat: OSType = 0
    private var frameDelay = 0  // MaxFrameDelayCount of the current session (above 1440p)
    private var fps: Int32 = 30
    private var wantsHevc = false
    private var sessionHevc = false
    private var bitrateKbps: Int = 12000
    private var forceKeyframe = true
    private let lock = NSLock()
    var onOutput: ((Output) -> Void)?
    var onError: ((OSStatus) -> Void)?

    deinit { invalidate() }

    func configure(fps: Int, bitrateKbps: Int, hevc: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.fps = Int32(fps)
        self.bitrateKbps = bitrateKbps
        wantsHevc = hevc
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
        lock.lock()
        let pixelType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let delayChanged = w * h > Self.lowLatencyMaxPixels && frameDelay != Self.wantedFrameDelay(fps: fps)
        if session == nil || w != width || h != height || pixelType != pixelFormat || delayChanged || sessionHevc != wantsHevc {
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
        let started = DispatchTime.now().uptimeNanoseconds
        let status = VTCompressionSessionEncodeFrame(
            s, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: props, infoFlagsOut: nil
        ) { [weak self] status, _, buffer in
            guard let self else { return }
            guard status == noErr, let buffer else {
                self.onError?(status)
                return
            }
            self.handle(buffer, encodeUs: (DispatchTime.now().uptimeNanoseconds - started) / 1000)
        }
        if status != noErr { onError?(status) }
    }

    /// Low-latency rate control removes the encoder's pipelining. Up to 1440p that costs nothing, but at
    /// 4K it caps the frame rate below real time (~42 fps on an iPhone 15 Pro Max, ~22 fps on a 13 Pro,
    /// docs/perf.md), so above 1440p use the normal real-time encoder (no B-frames) at any frame rate.
    static let lowLatencyMaxPixels = Int32(2560 * 1440)

    /// Frames the 4K encoder may hold. With 0 an encode call returns only once its own frame is out, so the
    /// frame rate cannot exceed one frame per encode time. Above 30 fps let one frame overlap the next.
    static func wantedFrameDelay(fps: Int32) -> Int { fps > 30 ? 1 : 0 }

    private func createSession(width w: Int32, height h: Int32) -> Bool {
        let hevc = wantsHevc
        let codec = hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        let lowLatency = !hevc && w * h <= Self.lowLatencyMaxPixels
        let spec: [CFString: Any] = lowLatency ? [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] : [:]
        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil, width: w, height: h, codecType: codec,
            encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if status != noErr && lowLatency {
            s = nil
            status = VTCompressionSessionCreate(
                allocator: nil, width: w, height: h, codecType: codec,
                encoderSpecification: nil, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else { return false }
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        let h264Profile = lowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : h264Profile)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        if !lowLatency {
            frameDelay = Self.wantedFrameDelay(fps: fps)
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: frameDelay))
            // H.264 at 4K bitrates has picture headroom; encode time does not. HEVC keeps full quality.
            if !hevc {
                VTSessionSetProperty(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
            }
        }
        sessionHevc = hevc
        width = w
        height = h
        applyRate(s)
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        forceKeyframe = true
        return true
    }

    private func applyRate(_ s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateKbps * 1000))
        let interval = width > 2560 ? fps : fps * 2
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: interval))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
    }

    private func handle(_ buffer: CMSampleBuffer, encodeUs: UInt64) {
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
        let hevc = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
        var parameterSets: Data?
        if keyframe, let fd = CMSampleBufferGetFormatDescription(buffer) {
            parameterSets = Self.parameterSets(fd, hevc: hevc)
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
        let ptsUs = pts.isValid ? UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000)) : 0
        onOutput?(Output(annexB: AnnexB.fromAVCC(avcc), keyframe: keyframe, ptsUs: ptsUs,
                         width: UInt16(dimensions.width), height: UInt16(dimensions.height), parameterSets: parameterSets,
                         hevc: hevc, encodeUs: encodeUs))
    }

    /// Parameter sets as Annex-B: SPS and PPS, plus the VPS for HEVC.
    static func parameterSets(_ fd: CMFormatDescription, hevc: Bool) -> Data {
        func get(_ i: Int, _ ptr: inout UnsafePointer<UInt8>?, _ size: inout Int, _ count: inout Int) -> OSStatus {
            hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fd, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        var out = Data()
        var ptr: UnsafePointer<UInt8>?
        var size = 0
        var count = 0
        var index = 0
        repeat {
            guard get(index, &ptr, &size, &count) == noErr, let bytes = ptr else { break }
            out.append(contentsOf: AnnexB.startCode)
            out.append(bytes, count: size)
            index += 1
        } while index < count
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
