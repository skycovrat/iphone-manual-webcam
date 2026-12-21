import AVFoundation
import CoreImage
import Vision
import UIKit

// Software person segmentation for iOS 18.
// Segmentation runs on background queues (objectQueue / personQueue). process() itself runs
// exclusively on the capture video queue.
//
// Patch notes (mask lag / trails):
//  1. Segmentation restarts as soon as the previous one finishes (no 3-frame pause).
//  2. "People" mode no longer blocks the capture queue.
//  3. A late mask is shifted along the object's measured velocity (see `predictMotion`).
//  4. A lost mask disappears faster (shorter timeout, faster fade-out).
//  5. In manual mode, a tracking point that lands on the background picks the nearest object.
final class BackgroundBlur {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let objectQueue = DispatchQueue(label: "tethercam.objects", qos: .userInitiated)
    private let personQueue = DispatchQueue(label: "tethercam.person", qos: .userInitiated)
    private let objectLock = NSLock()
    private let personLock = NSLock()

    /// Shift the mask along the object's velocity to hide segmentation latency.
    /// If it ever looks wrong, set to false.
    private let predictMotion = true

    // Object (tracked) mode state, guarded by objectLock.
    private var lastObjectPoint: CGPoint?
    private var trackedPoint: CGPoint?
    private var objectMask: CIImage?
    private var objectCenter: CGPoint?
    private var objectFrameTime: TimeInterval = 0
    private var objectRevision = 0
    private var objectBusy = false
    private var objectGeneration = 0

    // People mode state, guarded by personLock.
    private var personMask: CIImage?
    private var personCenter: CGPoint?
    private var personFrameTime: TimeInterval = 0
    private var personRevision = 0
    private var personBusy = false
    private var personGeneration = 0

    // Video-queue only state.
    private var consumedObjectRevision = -1
    private var consumedPersonRevision = -1
    private var mask: CIImage?
    private var maskCenter: CGPoint?
    private var maskVelocity = CGPoint.zero
    private var maskTime: TimeInterval = 0
    private var effectStrength: Float = 0
    private var lastFrameTime: TimeInterval = 0
    private var lastDetectionTime: TimeInterval = 0
    private var maskWidth = 0
    private var maskHeight = 0
    private var focusAdjustmentStart: TimeInterval = 0
    private var count = 0
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    func process(_ sample: CMSampleBuffer, radius: Float, feather: Float, objectPoint: CGPoint?,
                 automatic: Bool = false, focusAdjusting: Bool = false, onObject: ((CGPoint) -> Void)? = nil,
                 preview: ((UIImage) -> Void)?) -> CMSampleBuffer {
        guard let source = CMSampleBufferGetImageBuffer(sample) else { return sample }
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard w * h <= 1920 * 1080 else { mask = nil; return sample }
        if w != maskWidth || h != maskHeight {
            mask = nil; effectStrength = 0; lastDetectionTime = 0; lastFrameTime = 0
            consumedObjectRevision = -1; consumedPersonRevision = -1
            maskCenter = nil; maskVelocity = .zero
            maskWidth = w; maskHeight = h
        }
        count += 1
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastFrameTime == 0 ? 1.0 / 30 : min(0.1, max(0, now - lastFrameTime))
        lastFrameTime = now
        let image = CIImage(cvPixelBuffer: source)
        if let objectPoint, #available(iOS 17.0, *) {
            if let result = objectSegmentation(source, point: objectPoint, automatic: automatic, onObject: onObject),
               result.revision != consumedObjectRevision {
                consumedObjectRevision = result.revision
                if let raw = result.image, now - result.frameTime < 0.30 {
                    adopt(raw, center: result.center, frameTime: result.frameTime, now: now,
                          image: image, feather: feather)
                }
            }
        } else if let result = personSegmentation(source), result.revision != consumedPersonRevision {
            consumedPersonRevision = result.revision
            if let raw = result.image, now - result.frameTime < 0.30 {
                adopt(raw, center: result.center, frameTime: result.frameTime, now: now,
                      image: image, feather: feather)
            }
        }
        // Briefly retain the last mask, then dissolve the effect when tracking is lost.
        if focusAdjusting {
            if focusAdjustmentStart == 0 { focusAdjustmentStart = now }
        } else { focusAdjustmentStart = 0 }
        let hunting = focusAdjustmentStart != 0 && now - focusAdjustmentStart > 1.0
        let detectionTimeout: TimeInterval = objectPoint == nil ? 0.25 : 0.30
        let target: Float = now - lastDetectionTime < detectionTimeout && !hunting ? 1 : 0
        let tau = target > effectStrength ? 0.22 : 0.20
        effectStrength += (target - effectStrength) * Float(1 - exp(-dt / tau))
        if target == 0 && effectStrength < 0.005 {
            effectStrength = 0; mask = nil; maskCenter = nil; maskVelocity = .zero
        }
        guard let mask else { return sample }
        let activeMask = predicted(mask, image: image, now: now)
        let blurred = image.clampedToExtent().applyingFilter("CIGaussianBlur",
            parameters: [kCIInputRadiusKey: radius]).cropped(to: image.extent)
        let blurredResult = image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: blurred, kCIInputMaskImageKey: activeMask
        ]).cropped(to: image.extent)
        let result = image.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: blurredResult, kCIInputTimeKey: effectStrength
        ]).cropped(to: image.extent)
        if pool == nil || w != poolWidth || h != poolHeight {
            var newPool: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool)
            pool = newPool; poolWidth = w; poolHeight = h
        }
        guard let pool else { return sample }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return sample }
        context.render(result, to: buffer)
        if count % 6 == 0, let preview {
            let small = result.transformed(by: CGAffineTransform(scaleX: 0.3, y: 0.3))
            if let cg = context.createCGImage(small, from: small.extent) { preview(UIImage(cgImage: cg)) }
        }
        var desc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescriptionOut: &desc) == noErr, let desc else { return sample }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sample))
        var output: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &output) == noErr else { return sample }
        return output ?? sample
    }

    // MARK: Mask handling

    /// Takes a fresh raw mask, feathers it and updates the object's velocity estimate.
    private func adopt(_ raw: CIImage, center: CGPoint?, frameTime: TimeInterval, now: TimeInterval,
                       image: CIImage, feather: Float) {
        // Feather at segmentation resolution before upscaling. This gives the
        // foreground a gradual transition into the blurred background.
        mask = feathered(raw, image: image, radius: feather)
        lastDetectionTime = now
        var velocity = CGPoint.zero
        if let center, let previous = maskCenter {
            let span = frameTime - maskTime
            let jump = hypot(center.x - previous.x, center.y - previous.y)
            // Ignore implausible steps (different object picked, long gap).
            if span > 0.01, span < 0.5, jump < 0.2 {
                let s = CGFloat(span)
                let measured = CGPoint(x: (center.x - previous.x) / s, y: (center.y - previous.y) / s)
                velocity = CGPoint(x: maskVelocity.x * 0.4 + measured.x * 0.6,
                                   y: maskVelocity.y * 0.4 + measured.y * 0.6)
            }
        }
        maskVelocity = velocity
        maskCenter = center
        maskTime = frameTime
    }

    /// Moves the mask to where the object most likely is now. The mask belongs to the frame
    /// captured at `maskTime`, so it is always a bit late.
    private func predicted(_ mask: CIImage, image: CIImage, now: TimeInterval) -> CIImage {
        guard predictMotion, maskCenter != nil else { return mask }
        let age = CGFloat(min(0.25, max(0, now - maskTime)))
        let limit: CGFloat = 0.10
        let dx = max(-limit, min(limit, maskVelocity.x * age))
        let dy = max(-limit, min(limit, maskVelocity.y * age))
        guard abs(dx) > 0.001 || abs(dy) > 0.001 else { return mask }
        // Centers are normalized with the origin at the top-left; Core Image's origin is bottom-left.
        let e = image.extent
        return mask.transformed(by: CGAffineTransform(translationX: dx * e.width, y: -dy * e.height))
    }

    /// Center of the foreground in a one-component mask (normalized, top-left origin), or nil if empty.
    private static func centroid(_ buffer: CVPixelBuffer) -> CGPoint? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0 else { return nil }
        var sx = 0, sy = 0, n = 0
        for y in Swift.stride(from: 0, to: h, by: 4) {
            for x in Swift.stride(from: 0, to: w, by: 4) where bytes[y * rowBytes + x] > 64 {
                sx += x; sy += y; n += 1
            }
        }
        guard n > 0 else { return nil }
        return CGPoint(x: CGFloat(sx) / CGFloat(n * w), y: CGFloat(sy) / CGFloat(n * h))
    }

    // MARK: People mode

    /// Returns the latest finished person mask and, if no run is active, starts the next one
    /// right away on `personQueue`, so the capture queue is never blocked.
    private func personSegmentation(_ source: CVPixelBuffer)
        -> (image: CIImage?, frameTime: TimeInterval, revision: Int, center: CGPoint?)? {
        personLock.lock()
        defer { personLock.unlock() }
        let current = (image: personMask, frameTime: personFrameTime, revision: personRevision, center: personCenter)
        if !personBusy {
            personBusy = true
            let generation = personGeneration
            let frameTime = ProcessInfo.processInfo.systemUptime
            personQueue.async { [self] in
                // A fresh request per run: the result buffer is then never overwritten while in use.
                let request = VNGeneratePersonSegmentationRequest()
                request.qualityLevel = .fast
                request.outputPixelFormat = kCVPixelFormatType_OneComponent8
                let handler = VNImageRequestHandler(cvPixelBuffer: source, orientation: .up)
                var found: CIImage?
                var center: CGPoint?
                if (try? handler.perform([request])) != nil, let observation = request.results?.first,
                   let c = Self.centroid(observation.pixelBuffer) {
                    found = CIImage(cvPixelBuffer: observation.pixelBuffer)
                    center = c
                }
                personLock.lock()
                if generation == personGeneration {
                    personRevision += 1
                    personFrameTime = frameTime
                    personMask = found
                    personCenter = center
                }
                personBusy = false
                personLock.unlock()
            }
        }
        return current
    }

    // MARK: Object mode

    @available(iOS 17.0, *)
    private func objectSegmentation(_ source: CVPixelBuffer, point: CGPoint, automatic: Bool,
                                    onObject: ((CGPoint) -> Void)?)
        -> (image: CIImage?, frameTime: TimeInterval, revision: Int, center: CGPoint?)? {
        objectLock.lock()
        if point != lastObjectPoint {
            lastObjectPoint = point
            trackedPoint = point
            objectMask = nil
            objectCenter = nil
            objectRevision += 1
            objectGeneration += 1
        }
        let current = (image: objectMask, frameTime: objectFrameTime, revision: objectRevision, center: objectCenter)
        if !objectBusy {
            objectBusy = true
            let generation = objectGeneration
            let seed = trackedPoint ?? point
            let frameTime = ProcessInfo.processInfo.systemUptime
            objectQueue.async { [self] in
                let result = Self.segmentObject(source, point: seed, automatic: automatic)
                objectLock.lock()
                var center: CGPoint?
                if generation == objectGeneration {
                    objectRevision += 1
                    objectFrameTime = frameTime
                    objectMask = result?.0
                    if let result {
                        objectCenter = result.1
                    }
                    if let found = result?.1 { trackedPoint = found; center = found }
                }
                objectBusy = false
                objectLock.unlock()
                if let center { onObject?(center) }
            }
        }
        objectLock.unlock()
        return current
    }

    @available(iOS 17.0, *)
    private static func segmentObject(_ source: CVPixelBuffer, point: CGPoint, automatic: Bool) -> (CIImage, CGPoint)? {
        let handler = VNImageRequestHandler(cvPixelBuffer: source, orientation: .up)
        let request = VNGenerateForegroundInstanceMaskRequest()
        guard (try? handler.perform([request])) != nil, let observation = request.results?.first else { return nil }
        let labels = observation.instanceMask
        guard CVPixelBufferLockBaseAddress(labels, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(labels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(labels) else { return nil }
        let width = CVPixelBufferGetWidth(labels), height = CVPixelBufferGetHeight(labels)
        guard width > 0, height > 0 else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(labels)
        let x = min(width - 1, max(0, Int(point.x * CGFloat(width))))
        let y = min(height - 1, max(0, Int(point.y * CGFloat(height))))
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var index = Int(bytes[y * stride + x])
        // Also fall back to the scored pick when the point lands on the background
        // (the center of a non-convex object, e.g. a person with arms out, can).
        if automatic || index == 0 {
            // Prefer a large foreground instance near the current tracking point.
            var areas = [Int](repeating: 0, count: 256)
            var xs = [Int](repeating: 0, count: 256), ys = xs
            for row in Swift.stride(from: 0, to: height, by: 4) {
                for col in Swift.stride(from: 0, to: width, by: 4) {
                    let label = Int(bytes[row * stride + col])
                    if label > 0 { areas[label] += 1; xs[label] += col; ys[label] += row }
                }
            }
            var best = 0.0
            index = 0
            for label in observation.allInstances where label < 256 && areas[label] > 0 {
                let cx = Double(xs[label]) / Double(areas[label] * width)
                let cy = Double(ys[label]) / Double(areas[label] * height)
                let distance = hypot(cx - Double(point.x), cy - Double(point.y))
                let score = Double(areas[label]) / (1 + 8 * distance)
                if score > best { best = score; index = label }
            }
        }
        guard index > 0, observation.allInstances.contains(index),
              let selected = try? observation.generateMask(forInstances: IndexSet(integer: index)) else { return nil }
        var sx = 0, sy = 0, n = 0
        for row in Swift.stride(from: 0, to: height, by: 4) {
            for col in Swift.stride(from: 0, to: width, by: 4) where Int(bytes[row * stride + col]) == index {
                sx += col; sy += row; n += 1
            }
        }
        let center = n > 0 ? CGPoint(x: CGFloat(sx) / CGFloat(n * width), y: CGFloat(sy) / CGFloat(n * height)) : point
        return (CIImage(cvPixelBuffer: selected), center)
    }

    private func feathered(_ segmentation: CIImage, image: CIImage, radius: Float) -> CIImage {
        let raw = segmentation.clampedToExtent().applyingFilter("CIGaussianBlur",
            parameters: [kCIInputRadiusKey: max(0.01, radius)]).cropped(to: segmentation.extent)
        return raw.transformed(by: CGAffineTransform(scaleX: image.extent.width / raw.extent.width,
                                                      y: image.extent.height / raw.extent.height))
    }

    func reset() {
        mask = nil; count = 0
        consumedObjectRevision = -1; consumedPersonRevision = -1
        effectStrength = 0; lastFrameTime = 0; lastDetectionTime = 0
        focusAdjustmentStart = 0
        maskCenter = nil; maskVelocity = .zero
        objectLock.lock()
        objectGeneration += 1
        lastObjectPoint = nil; trackedPoint = nil; objectMask = nil; objectCenter = nil
        objectRevision += 1
        objectLock.unlock()
        personLock.lock()
        personGeneration += 1
        personMask = nil; personCenter = nil
        personRevision += 1
        personLock.unlock()
    }
}
