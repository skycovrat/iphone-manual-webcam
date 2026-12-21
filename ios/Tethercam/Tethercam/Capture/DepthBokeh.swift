import AVFoundation
import CoreImage

/// Prototype: background blur driven by the LiDAR depth map (iPhone Pro, back wide camera).
///
/// The blur grows with the distance from the focus plane, in front of it and behind it, the way a
/// lens does (circle of confusion is linear in 1/distance). The focus distance follows the subject
/// smoothly, so a change of subject looks like a rack focus. The depth map arrives with the video
/// frame, so the mask has no segmentation delay and leaves no trails.
///
/// Known limits: the depth map is small, so edges are soft; the blur is a three-level blend
/// (sharp, medium, strong); only the back wide camera has LiDAR.
final class DepthBokeh {
    /// true: send the blur map (white = blurred) instead of the picture. Use it to check that the
    /// map lines up with the video.
    static let debugShowMap = false

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var depth: [Float] = []  // meters, in the sensor's orientation
    private var depthWidth = 0
    private var depthHeight = 0
    private var depthTime: TimeInterval = 0

    // Video queue only.
    private var focusDistance: Float = 0
    private var lastTime: TimeInterval = 0
    private var maps: [CVPixelBuffer] = []
    private var mapIndex = 0
    private var mapWidth = 0
    private var mapHeight = 0
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0

    /// Called on the depth queue for every depth frame.
    func update(_ data: AVDepthData) {
        let converted = data.depthDataType == kCVPixelFormatType_DepthFloat32
            ? data : data.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        let buffer = converted.depthDataMap
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard w > 0, h > 0 else { return }
        let rowSize = w * MemoryLayout<Float>.size
        var values = [Float](repeating: 0, count: w * h)
        values.withUnsafeMutableBytes { destination in
            guard let first = destination.baseAddress else { return }
            for y in 0..<h { memcpy(first + y * rowSize, base + y * rowBytes, rowSize) }
        }
        lock.lock()
        depth = values
        depthWidth = w
        depthHeight = h
        depthTime = ProcessInfo.processInfo.systemUptime
        lock.unlock()
    }

    /// Video queue. Forget the smoothed focus distance (mode or lens change).
    func reset() {
        focusDistance = 0
        lastTime = 0
        invalidateDepth()
    }

    func invalidateDepth() {
        lock.lock()
        depthTime = 0
        depthWidth = 0
        depthHeight = 0
        depth = []
        lock.unlock()
    }

    private static func isValid(_ d: Float) -> Bool { d.isFinite && d > 0.15 && d < 7 }

    /// Returns nil when there is no usable depth yet; the caller then falls back to another mode.
    /// `focusPoint` is in delivered-image coordinates (0...1, top-left origin), nil = automatic.
    /// `angle` and `mirrored` are the rotation and mirroring applied to the delivered video.
    func process(_ sample: CMSampleBuffer, radius: Float, focusPoint: CGPoint?, angle: Int, mirrored: Bool) -> CMSampleBuffer? {
        guard let source = CMSampleBufferGetImageBuffer(sample) else { return nil }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard width >= 64, height >= 64, width * height <= 1920 * 1080 else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let z = depth, dw = depthWidth, dh = depthHeight, depthAge = now - depthTime
        lock.unlock()
        guard dw > 0, dh > 0, depthAge < 0.5 else { return nil }
        let dt = lastTime == 0 ? 1.0 / 30 : min(0.1, max(0.001, now - lastTime))
        lastTime = now

        // Depth sampled on a coarse grid laid over the delivered image. The depth map is in the
        // sensor's orientation, so each cell is mapped back through the video's rotation/mirroring
        // (the inverse of the focus-point conversion in CameraController).
        let gw = max(16, width / 8), gh = max(16, height / 8)
        var grid = [Float](repeating: 0, count: gw * gh)
        for gy in 0..<gh {
            let v = (CGFloat(gy) + 0.5) / CGFloat(gh)
            for gx in 0..<gw {
                let u = (CGFloat(gx) + 0.5) / CGFloat(gw)
                var p = CGPoint(x: mirrored ? 1 - u : u, y: v)
                switch angle {
                case 90: p = CGPoint(x: p.y, y: 1 - p.x)
                case 180: p = CGPoint(x: 1 - p.x, y: 1 - p.y)
                case 270: p = CGPoint(x: 1 - p.y, y: p.x)
                default: break
                }
                let ix = min(dw - 1, max(0, Int(p.x * CGFloat(dw))))
                let iy = min(dh - 1, max(0, Int(p.y * CGFloat(dh))))
                grid[gy * gw + gx] = z[iy * dw + ix]
            }
        }

        // Focus distance: the tapped point, otherwise the near part of the central area
        // (the subject is usually in front of whatever is behind it).
        var target: Float?
        var values: [Float] = []
        if let focusPoint {
            let cx = min(gw - 1, max(0, Int(focusPoint.x * CGFloat(gw))))
            let cy = min(gh - 1, max(0, Int(focusPoint.y * CGFloat(gh))))
            for y in max(0, cy - 3)...min(gh - 1, cy + 3) {
                for x in max(0, cx - 3)...min(gw - 1, cx + 3) where Self.isValid(grid[y * gw + x]) {
                    values.append(grid[y * gw + x])
                }
            }
            if !values.isEmpty { values.sort(); target = values[values.count / 2] }
        } else {
            for y in (gh * 3 / 10)..<(gh * 7 / 10) {
                for x in (gw * 3 / 10)..<(gw * 7 / 10) where Self.isValid(grid[y * gw + x]) {
                    values.append(grid[y * gw + x])
                }
            }
            if values.count > 20 { values.sort(); target = values[values.count * 3 / 10] }
        }
        if let target {
            if focusDistance == 0 {
                focusDistance = target
            } else {
                focusDistance += (target - focusDistance) * Float(1 - exp(-dt / 0.18))
            }
        }
        guard focusDistance > 0 else { return nil }

        // Blur amount per cell, 0 = sharp ... 1 = fully blurred, written as a gray BGRA image.
        if maps.isEmpty || mapWidth != gw || mapHeight != gh {
            maps = []
            for _ in 0..<3 {
                var buffer: CVPixelBuffer?
                let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
                if CVPixelBufferCreate(nil, gw, gh, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer) == kCVReturnSuccess,
                   let buffer {
                    maps.append(buffer)
                }
            }
            mapWidth = gw
            mapHeight = gh
            mapIndex = 0
        }
        guard maps.count == 3 else { maps = []; return nil }
        mapIndex = (mapIndex + 1) % 3
        let mapBuffer = maps[mapIndex]
        guard CVPixelBufferLockBaseAddress(mapBuffer, []) == kCVReturnSuccess else { return nil }
        guard let mapBase = CVPixelBufferGetBaseAddress(mapBuffer) else {
            CVPixelBufferUnlockBaseAddress(mapBuffer, [])
            return nil
        }
        let mapRowBytes = CVPixelBufferGetBytesPerRow(mapBuffer)
        let focusInverse = 1 / focusDistance
        // Tolerance around the focus plane (depth of field) is wider when the focus is close,
        // so a face does not blur itself; span is how fast the blur reaches its maximum. Both in 1/m.
        let dead: Float = 0.08 + 0.2 * focusInverse
        let span: Float = 0.40
        for gy in 0..<gh {
            let row = mapBase.advanced(by: gy * mapRowBytes).assumingMemoryBound(to: UInt8.self)
            for gx in 0..<gw {
                let d = grid[gy * gw + gx]
                // Missing measurements stay sharp to avoid blur patches on edges.
                let inverse: Float = Self.isValid(d) ? 1 / d : focusInverse
                let m = min(1, max(0, (abs(inverse - focusInverse) - dead) / span))
                let byte = UInt8(m * 255)
                let o = gx * 4
                row[o] = byte
                row[o + 1] = byte
                row[o + 2] = byte
                row[o + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(mapBuffer, [])

        let image = CIImage(cvPixelBuffer: source)
        let extent = image.extent
        // Soften the coarse map before enlarging it, then stretch it over the picture.
        let small = CIImage(cvPixelBuffer: mapBuffer, options: [.colorSpace: NSNull()])
        let smooth = small.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 1.2])
            .cropped(to: small.extent)
        let map = smooth.transformed(by: CGAffineTransform(scaleX: extent.width / CGFloat(gw),
                                                          y: extent.height / CGFloat(gh))).cropped(to: extent)

        let output: CIImage
        if Self.debugShowMap {
            output = map
        } else {
            let medium = blurred(image, radius: radius * 0.6)
            let strong = blurred(image, radius: radius * 1.5)
            // Below 0.5 the picture fades into the medium blur, above 0.5 into the strong one.
            let first = medium.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: ramp(map, scale: 2, bias: 0)
            ])
            output = strong.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: first, kCIInputMaskImageKey: ramp(map, scale: 2, bias: -1)
            ]).cropped(to: extent)
        }

        if pool == nil || width != poolWidth || height != poolHeight {
            var newPool: CVPixelBufferPool?
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool)
            pool = newPool
            poolWidth = width
            poolHeight = height
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        context.render(output, to: buffer)
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: buffer, formatDescriptionOut: &description) == noErr, let description else { return nil }
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sample))
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }

    /// Gaussian blur computed at half size (a strong blur does not need the detail), enlarged back.
    private func blurred(_ image: CIImage, radius: Float) -> CIImage {
        let half = image.transformed(by: CGAffineTransform(scaleX: 0.5, y: 0.5))
        let blurredHalf = half.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(0.1, radius * 0.5)])
            .cropped(to: half.extent)
        return blurredHalf.transformed(by: CGAffineTransform(scaleX: 2, y: 2)).cropped(to: image.extent)
    }

    /// value * scale + bias on the gray channels, clamped to 0...1.
    private func ramp(_ mask: CIImage, scale: CGFloat, bias: CGFloat) -> CIImage {
        mask.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: scale, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: scale, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: scale, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0)
        ]).applyingFilter("CIColorClamp", parameters: [
            "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
        ])
    }
}
