import AVFoundation
import Foundation
import UIKit

struct ManualCameraSettings: Equatable, Sendable {
    var manualExposure = false
    var iso: Float = 100
    var shutterDenominator: Float = 60
    var ev: Float = 0
    var manualWhiteBalance = false
    var kelvin: Float = 5500
    var tint: Float = 0
    var flickerHz: Int = 0
}

struct CameraControls: Equatable, Sendable {
    var manual = ManualCameraSettings()
    var blurMode: UInt8 = 0  // 0 off, 1 people, 2 tracked object
    var radius: Float = 12
    var feather: Float = 3
    /// Blur by LiDAR distance instead of segmentation (needs blurMode != 0). Phone only: not sent to the PC.
    var lidarDepth = false
}

/// Owns the AVCaptureSession: lens discovery, capabilities, format selection, and frame delivery
/// (TECH_SPEC §5). All configuration happens on `sessionQueue`; frames arrive on `videoQueue`.
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "tethercam.camera")
    private let videoQueue = DispatchQueue(label: "tethercam.video", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var devices: [UInt8: AVCaptureDevice] = [:]
    private(set) var cameras: [CameraInfo] = []
    private var manualSettings = ManualCameraSettings()
    private var pendingManualSettings: DispatchWorkItem?
    private var frameRate: UInt16 = 30
    private let blurLock = NSLock()
    private let blurProcessor = BackgroundBlur()
    private var blurEnabled = false
    private var blurRadius: Float = 12
    private var blurFeather: Float = 3
    private var blurMode: UInt8 = 0
    private var focusPoint = CGPoint(x: 0.5, y: 0.5)
    private var automaticObjectFocus = true
    private var lastAppliedObjectFocus: CGPoint?
    private var outputAngle: CGFloat = 0
    private var outputMirrored = false
    var onProcessedPreview: ((UIImage) -> Void)?

    // LiDAR depth bokeh (prototype). depthWanted / depthActive are guarded by blurLock.
    private let depthOutput = AVCaptureDepthDataOutput()
    private var depthSynchronizer: AVCaptureDataOutputSynchronizer?
    private let depthBokeh = DepthBokeh()
    private var depthWanted = false
    private var depthActive = false
    private var lastConfig: (cameraId: UInt8, width: UInt16, height: UInt16, fps: UInt16)?

    static var lidarDevice: AVCaptureDevice? {
        AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back)
    }
    static var hasLiDAR: Bool { lidarDevice != nil }

    func setBackgroundBlur(enabled: Bool, radius: Float, feather: Float, mode: UInt8 = 1, depth: Bool = false) {
        blurLock.lock()
        let reset = !enabled || blurMode != mode
        let startAutomatic = enabled && mode == 2 && blurMode != 2
        let wantsDepth = enabled && depth && Self.hasLiDAR
        let depthChanged = wantsDepth != depthWanted
        blurEnabled = enabled
        blurRadius = radius
        blurFeather = feather
        blurMode = mode
        depthWanted = wantsDepth
        blurLock.unlock()
        if reset || depthChanged { videoQueue.async { [self] in blurProcessor.reset(); depthBokeh.reset() } }
        if startAutomatic && !wantsDepth { continuousFocus() }
        // The LiDAR camera is a different capture device: switch to it (or back) when the mode changes.
        if depthChanged {
            sessionQueue.async { [self] in
                guard let last = lastConfig, input != nil else { return }
                _ = configure(cameraId: last.cameraId, width: last.width, height: last.height, fps: last.fps)
            }
        }
    }

    func continuousFocus() {
        blurLock.lock()
        focusPoint = CGPoint(x: 0.5, y: 0.5)
        automaticObjectFocus = true
        blurLock.unlock()
        videoQueue.async { [self] in blurProcessor.reset() }
        sessionQueue.async { [self] in
            lastAppliedObjectFocus = nil
            guard let device = input?.device, device.isFocusModeSupported(.continuousAutoFocus) else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                device.focusMode = .continuousAutoFocus
                device.unlockForConfiguration()
            } catch { }
        }
    }

    func focus(at point: CGPoint) {
        blurLock.lock()
        focusPoint = point
        automaticObjectFocus = false
        blurLock.unlock()
        videoQueue.async { [self] in blurProcessor.reset() }
        sessionQueue.async { [self] in
            lastAppliedObjectFocus = nil
            guard let device = input?.device, device.isFocusPointOfInterestSupported,
                  device.isFocusModeSupported(.autoFocus) else { return }
            do {
                try device.lockForConfiguration()
                device.focusPointOfInterest = point
                device.focusMode = .autoFocus
                device.unlockForConfiguration()
            } catch { }
        }
    }

    // Vision coordinates are in the delivered image. Convert them to device coordinates
    // before steering continuous autofocus toward the tracked foreground subject.
    private func followObject(_ center: CGPoint, automatic: Bool, seed: CGPoint) {
        sessionQueue.async { [self] in
            blurLock.lock()
            let valid = blurEnabled && blurMode == 2 && automaticObjectFocus == automatic && focusPoint == seed
            let angle = outputAngle, mirrored = outputMirrored
            blurLock.unlock()
            guard valid, let device = input?.device, device.isFocusPointOfInterestSupported,
                  device.isFocusModeSupported(.continuousAutoFocus) else { return }
            var p = center
            if mirrored { p.x = 1 - p.x }
            switch Int(angle.rounded()) % 360 {
            case 90: p = CGPoint(x: p.y, y: 1 - p.x)
            case 180: p = CGPoint(x: 1 - p.x, y: 1 - p.y)
            case 270: p = CGPoint(x: 1 - p.y, y: p.x)
            default: break
            }
            if let last = lastAppliedObjectFocus, hypot(p.x - last.x, p.y - last.y) < 0.04 { return }
            do {
                try device.lockForConfiguration()
                device.focusPointOfInterest = p
                device.focusMode = .continuousAutoFocus
                device.unlockForConfiguration()
                lastAppliedObjectFocus = p
            } catch { }
        }
    }

    // The PC taps the displayed video, whose coordinates include the output rotation.
    func focusAtOutput(_ point: CGPoint) {
        sessionQueue.async { [self] in
            let angle = outputAngle
            var p = point
            if mirror { p.x = 1 - p.x }
            switch Int(angle.rounded()) % 360 {
            case 90: p = CGPoint(x: p.y, y: 1 - p.x)
            case 180: p = CGPoint(x: 1 - p.x, y: 1 - p.y)
            case 270: p = CGPoint(x: 1 - p.y, y: p.x)
            default: break
            }
            focus(at: p)
        }
    }

    func setManualSettings(_ settings: ManualCameraSettings) {
        sessionQueue.async { [self] in
            manualSettings = settings
            pendingManualSettings?.cancel()
            let change = DispatchWorkItem { [weak self] in
                guard let self, let device = self.input?.device else { return }
                self.applyManualSettings(to: device)
            }
            pendingManualSettings = change
            sessionQueue.asyncAfter(deadline: .now() + 0.04, execute: change)
        }
    }

    private func applyManualSettings(to device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            let settings = manualSettings
            if settings.manualExposure && device.isExposureModeSupported(.custom) {
                let format = device.activeFormat
                let seconds = min(1.0 / Double(max(1, frameRate)), 1.0 / Double(max(1, settings.shutterDenominator)))
                let frequency = settings.flickerHz
                let quantum = frequency == 50 || frequency == 60 ? 1.0 / Double(2 * frequency) : 0
                // Short exposures remain selectable even with flicker reduction enabled.
                let aligned = quantum > 0 && seconds >= quantum
                    ? max(quantum, (seconds / quantum).rounded() * quantum) : seconds
                let requested = CMTime(seconds: min(aligned, 1.0 / Double(max(1, frameRate))), preferredTimescale: 1_000_000_000)
                let duration = CMTimeMinimum(CMTimeMaximum(requested, format.minExposureDuration), format.maxExposureDuration)
                let iso = min(max(settings.iso, format.minISO), format.maxISO)
                device.setExposureModeCustom(duration: duration, iso: iso, completionHandler: nil)
            } else if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
                let ev = min(max(settings.ev, device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(ev, completionHandler: nil)
            }
            if settings.manualWhiteBalance && device.isWhiteBalanceModeSupported(.locked) {
                var gains = device.deviceWhiteBalanceGains(for: .init(temperature: settings.kelvin, tint: settings.tint))
                let maximum = device.maxWhiteBalanceGain
                gains.redGain = min(max(gains.redGain, 1), maximum)
                gains.greenGain = min(max(gains.greenGain, 1), maximum)
                gains.blueGain = min(max(gains.blueGain, 1), maximum)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        } catch { }
    }

    private var mirror = false
    /// Extra rotation requested by the PC (tray menu), added to the automatic angle.
    private var rotation: UInt16 = 0
    /// Angle that keeps the picture level for the way the phone is held (0 = landscape, home side right).
    private var autoAngle: CGFloat = 0
    private var rotationCoordinator: AnyObject?
    private var rotationObservation: NSKeyValueObservation?
    private var pendingRotation: DispatchWorkItem?
    private var orientationObserver: NSObjectProtocol?

    /// Called on `videoQueue` for every captured frame.
    var onFrame: ((CMSampleBuffer) -> Void)?

    static let maxWidth: UInt16 = 3840
    static let maxHeight: UInt16 = 2160

    override init() {
        super.init()
        discover()
        if #unavailable(iOS 17.0) { observeDeviceOrientation() }
    }

    deinit {
        if let o = orientationObserver { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: Orientation

    /// iOS 17+: follow the horizon-level angle for the active camera.
    private func trackRotation(of device: AVCaptureDevice) {
        guard #available(iOS 17.0, *) else { return }
        pendingRotation?.cancel()
        rotationObservation?.invalidate()
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) {
            [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async {
                guard let self else { return }
                self.pendingRotation?.cancel()
                let change = DispatchWorkItem { [weak self] in
                    guard let self, self.autoAngle != angle else { return }
                    self.autoAngle = angle
                    self.applyConnectionOptions()
                }
                self.pendingRotation = change
                self.sessionQueue.asyncAfter(deadline: .now() + 0.25, execute: change)
            }
        }
    }

    /// iOS 16: map device orientation changes to a capture angle.
    private func observeDeviceOrientation() {
        DispatchQueue.main.async { [weak self] in
            UIDevice.current.beginGeneratingDeviceOrientationNotifications()
            self?.orientationObserver = NotificationCenter.default.addObserver(
                forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                let angle: CGFloat
                switch UIDevice.current.orientation {
                case .landscapeLeft: angle = 0
                case .portrait: angle = 90
                case .landscapeRight: angle = 180
                case .portraitUpsideDown: angle = 270
                default: return  // face up/down or unknown: keep the last angle
                }
                self?.sessionQueue.async {
                    guard let self else { return }
                    self.autoAngle = angle
                    self.applyConnectionOptions()
                }
            }
        }
    }

    // MARK: Discovery

    private func discover() {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
        var id: UInt8 = 0
        // Back cameras first (wide, ultra wide, tele), then front.
        let order: [(AVCaptureDevice.Position, AVCaptureDevice.DeviceType, Lens, String)] = [
            (.back, .builtInWideAngleCamera, .wide, "Back Wide"),
            (.back, .builtInUltraWideCamera, .ultraWide, "Back Ultra Wide"),
            (.back, .builtInTelephotoCamera, .telephoto, "Back Telephoto"),
            (.front, .builtInWideAngleCamera, .front, "Front"),
        ]
        let zoom = Self.backZoomFactors()
        for (position, type, lens, label) in order {
            guard let device = found.first(where: { $0.position == position && $0.deviceType == type }) else { continue }
            let formats = Self.videoFormats(of: device)
            guard !formats.isEmpty else { continue }
            devices[id] = device
            // Back lenses carry their Camera-app zoom factor ("Back Telephoto 5×"); the PC shows it too.
            var name = label
            if position == .back, let factor = zoom[lens] { name += " " + Self.zoomText(factor) }
            cameras.append(CameraInfo(id: id, position: position == .front ? .front : .back, lens: lens,
                                      label: name, formats: formats))
            id += 1
        }
    }

    /// Zoom factors as the Camera app shows them (wide = 1×), from the multi-camera switch-over points.
    static func backZoomFactors() -> [Lens: Double] {
        var factors: [Lens: Double] = [.wide: 1]
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera], mediaType: .video, position: .back)
        guard let virtual = session.devices.first else { return factors }
        let points = virtual.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
        switch virtual.deviceType {
        case .builtInTripleCamera where points.count >= 2:  // ultra wide, wide, tele
            factors[.ultraWide] = 1 / points[0]
            factors[.telephoto] = points[1] / points[0]
        case .builtInDualWideCamera where points.count >= 1:  // ultra wide, wide
            factors[.ultraWide] = 1 / points[0]
        case .builtInDualCamera where points.count >= 1:  // wide, tele
            factors[.telephoto] = points[0]
        default:
            break
        }
        return factors
    }

    static func zoomText(_ factor: Double) -> String {
        let rounded = (factor * 10).rounded() / 10
        let text = rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
        return text + "\u{00D7}"
    }

    /// Unique 8-bit 4:2:0 video sizes with their highest frame rate (capped at 60), largest first.
    static func videoFormats(of device: AVCaptureDevice) -> [VideoFormat] {
        var best: [String: VideoFormat] = [:]
        for format in device.formats {
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            guard subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { continue }
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width > 0, dims.height > 0, dims.width <= Int32(maxWidth), dims.height <= Int32(maxHeight) else { continue }
            let maxRate = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let fps = UInt16(min(60, maxRate.rounded(.down)))
            guard fps >= 15 else { continue }
            let key = "\(dims.width)x\(dims.height)"
            let candidate = VideoFormat(width: UInt16(dims.width), height: UInt16(dims.height), maxFps: fps)
            if let existing = best[key], existing.maxFps >= fps { continue }
            best[key] = candidate
        }
        return best.values.sorted { Int($0.width) * Int($0.height) > Int($1.width) * Int($1.height) }
    }

    // MARK: Configuration

    /// Selects lens and format and starts capturing. Completion runs on the session queue.
    func start(cameraId: UInt8, width: UInt16, height: UInt16, fps: UInt16, completion: @escaping (Bool) -> Void) {
        sessionQueue.async { [self] in
            completion(configure(cameraId: cameraId, width: width, height: height, fps: fps))
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    /// Restarts capture after an interruption (e.g. the app returned to the foreground).
    func resume() {
        sessionQueue.async { [self] in
            if input != nil, !session.isRunning { session.startRunning() }
        }
    }

    func setOptions(mirror: Bool, rotation: UInt16) {
        sessionQueue.async { [self] in
            self.mirror = mirror
            self.rotation = rotation
            applyConnectionOptions()
        }
    }

    private func configure(cameraId: UInt8, width: UInt16, height: UInt16, fps: UInt16) -> Bool {
        guard let base = devices[cameraId] ?? devices.values.first else { return false }
        lastConfig = (cameraId, width, height, fps)
        blurLock.lock()
        let wantsDepth = depthWanted
        blurLock.unlock()
        // With LiDAR depth the capture device is the LiDAR camera (back wide only).
        var device = base
        var chosen = Self.bestFormat(device: base, width: width, height: height, fps: fps)
        var depthFormat: AVCaptureDevice.Format?
        if wantsDepth, base.position == .back, base.deviceType == .builtInWideAngleCamera,
           let lidar = Self.lidarDevice,
           let lidarFormat = Self.bestFormat(device: lidar, width: width, height: height, fps: fps, needsDepth: true),
           let found = Self.depthFormat(for: lidarFormat) {
            device = lidar
            chosen = lidarFormat
            depthFormat = found
        }
        guard let format = chosen else { return false }

        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .inputPriority
        if input?.device != device {
            if let old = input { session.removeInput(old) }
            guard let newInput = try? AVCaptureDeviceInput(device: device), session.canAddInput(newInput) else { return false }
            session.addInput(newInput)
            input = newInput
            trackRotation(of: device)
        }
        if !session.outputs.contains(output) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: videoQueue)
            guard session.canAddOutput(output) else { return false }
            session.addOutput(output)
        }
        // Release the old synchronizer before changing its outputs.
        depthSynchronizer?.setDelegate(nil, queue: nil)
        depthSynchronizer = nil
        // The depth output exists only while the LiDAR camera is in use.
        var depthOn = false
        if depthFormat != nil {
            if !session.outputs.contains(depthOutput) {
                depthOutput.isFilteringEnabled = true
                depthOutput.alwaysDiscardsLateDepthData = true
                if session.canAddOutput(depthOutput) { session.addOutput(depthOutput) }
            }
            depthOn = session.outputs.contains(depthOutput)
        } else if session.outputs.contains(depthOutput) {
            session.removeOutput(depthOutput)
        }
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            if depthOn, let depthFormat { device.activeDepthDataFormat = depthFormat }
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            device.unlockForConfiguration()
        } catch {
            return false
        }
        blurLock.lock()
        depthActive = depthOn
        blurLock.unlock()
        if depthOn {
            // Keep depth in sensor coordinates. DepthBokeh maps it into the
            // rotated and mirrored video coordinates.
            if let connection = depthOutput.connection(with: .depthData) {
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(0) {
                    connection.videoRotationAngle = 0
                }
            }
            let synchronizer = AVCaptureDataOutputSynchronizer(dataOutputs: [output, depthOutput])
            synchronizer.setDelegate(self, queue: videoQueue)
            depthSynchronizer = synchronizer
        } else {
            output.setSampleBufferDelegate(self, queue: videoQueue)
        }
        frameRate = fps
        applyManualSettings(to: device)
        applyConnectionOptions()
        if !session.isRunning {
            // startRunning must not be called inside begin/commitConfiguration.
            sessionQueue.async { [self] in session.startRunning() }
        }
        return true
    }

    private func applyConnectionOptions() {
        guard let connection = output.connection(with: .video) else { return }
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = mirror
        }
        let total = (Int(autoAngle.rounded()) + Int(rotation)) % 360
        blurLock.lock()
        outputAngle = CGFloat(total)
        outputMirrored = mirror
        blurLock.unlock()
        if #available(iOS 17.0, *) {
            let angle = CGFloat(total)
            if connection.videoRotationAngle != angle && connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        } else if connection.isVideoOrientationSupported {
            switch total {
            case 90: connection.videoOrientation = .portrait
            case 180: connection.videoOrientation = .landscapeLeft
            case 270: connection.videoOrientation = .portraitUpsideDown
            default: connection.videoOrientation = .landscapeRight
            }
        }
    }

    /// Depth format for the LiDAR camera: a float depth (or disparity) map, the largest one.
    static func depthFormat(for format: AVCaptureDevice.Format) -> AVCaptureDevice.Format? {
        let usable = format.supportedDepthDataFormats.filter { depth in
            let type = CMFormatDescriptionGetMediaSubType(depth.formatDescription)
            return type == kCVPixelFormatType_DepthFloat32 || type == kCVPixelFormatType_DepthFloat16
                || type == kCVPixelFormatType_DisparityFloat32 || type == kCVPixelFormatType_DisparityFloat16
        }
        func pixels(_ f: AVCaptureDevice.Format) -> Int {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return Int(d.width) * Int(d.height)
        }
        return usable.max { pixels($0) < pixels($1) }
    }

    static func bestFormat(device: AVCaptureDevice, width: UInt16, height: UInt16, fps: UInt16,
                           needsDepth: Bool = false) -> AVCaptureDevice.Format? {
        let matches = device.formats.filter { format in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return dims.width == Int32(width) && dims.height == Int32(height)
                && (subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || subtype == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }
                && (!needsDepth || !format.supportedDepthDataFormats.isEmpty)
        }
        // Prefer video range and formats without binning or HDR extras.
        return matches.sorted { a, b in
            let av = CMFormatDescriptionGetMediaSubType(a.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let bv = CMFormatDescriptionGetMediaSubType(b.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            if av != bv { return av }
            return !a.isVideoBinned && b.isVideoBinned
        }.first
    }

    // MARK: AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        blurLock.lock()
        let enabled = blurEnabled, radius = blurRadius, feather = blurFeather
        let mode = blurMode, point = focusPoint, angle = outputAngle, mirrored = outputMirrored
        let automatic = automaticObjectFocus
        let depthOn = depthActive
        blurLock.unlock()
        var imagePoint = point
        switch Int(angle.rounded()) % 360 {
        case 90: imagePoint = CGPoint(x: 1 - point.y, y: point.x)
        case 180: imagePoint = CGPoint(x: 1 - point.x, y: 1 - point.y)
        case 270: imagePoint = CGPoint(x: point.y, y: 1 - point.x)
        default: break
        }
        if mirrored { imagePoint.x = 1 - imagePoint.x }
        let adjusting = (connection.inputPorts.first?.input as? AVCaptureDeviceInput)?.device.isAdjustingFocus ?? false
        var frame = sampleBuffer
        if enabled {
            if depthOn, let deep = depthBokeh.process(sampleBuffer, radius: radius,
                focusPoint: automatic ? nil : imagePoint, angle: Int(angle.rounded()) % 360, mirrored: mirrored) {
                frame = deep
            } else {
                // No LiDAR (or no depth yet): segmentation blur as before.
                frame = blurProcessor.process(sampleBuffer, radius: radius, feather: feather,
                    objectPoint: mode == 2 ? imagePoint : nil, automatic: automatic,
                    focusAdjusting: adjusting,
                    onObject: { [weak self] center in self?.followObject(center, automatic: automatic, seed: point) },
                    preview: nil)
            }
        }
        onFrame?(frame)
    }
}

extension CameraController: AVCaptureDataOutputSynchronizerDelegate {
    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        guard let video = collection.synchronizedData(for: output) as? AVCaptureSynchronizedSampleBufferData,
              !video.sampleBufferWasDropped,
              let connection = output.connection(with: .video) else { return }
        if let depth = collection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
           !depth.depthDataWasDropped {
            depthBokeh.update(depth.depthData)
        } else {
            depthBokeh.invalidateDepth()
        }
        captureOutput(output, didOutput: video.sampleBuffer, from: connection)
    }
}
