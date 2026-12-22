import AVFoundation
import SwiftUI

/// One screen, laid out like the Camera app: status on top, the preview, zoom pills over the
/// preview, the mode label, and a bottom bar with mirror · shutter · flip. The interface adapts to portrait and landscape.
struct ContentView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showWireless = false
    @State private var controlsExpanded = true

    // A user-facing simulated aperture mapped to the existing blur radius.
    // This is an artistic scale, independent of the lens's physical aperture.
    private var simulatedAperture: Binding<Float> {
        let inverseMin: Float = 1 / 16
        let inverseMax: Float = 1 / 1.4
        return Binding(
            get: {
                let fraction = (min(30, max(1, model.controls.radius)) - 1) / 29
                return 1 / (inverseMin + fraction * (inverseMax - inverseMin))
            },
            set: { aperture in
                let fraction = (1 / aperture - inverseMin) / (inverseMax - inverseMin)
                model.controls.radius = min(30, max(1, 1 + 29 * fraction))
            }
        )
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.permission {
            case .authorized: camera
            case .notDetermined: permissionPrompt
            default: permissionDenied
            }
        }
        .sheet(isPresented: $showWireless) { WirelessSheet(model: model) }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .task { await model.activate() }
        .onChange(of: model.controls) { model.session.setControls($0) }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await model.activate() } }
        }
    }

    // MARK: Camera screen

    private var previewArea: some View {
        ZStack(alignment: .bottom) {
            CameraPreview(session: model.session.camera.session, onFocus: { model.session.camera.focus(at: $0) })
                .overlay(Color.black.opacity(model.dimmed ? 1 : 0))
                .animation(.easeOut(duration: 0.25), value: model.dimmed)
                .clipped()
            if !model.lensChoices.isEmpty && !model.dimmed {
                zoomPills.padding(.bottom, 14)
            }
            if model.dimmed {
                Text("Preview hidden to save battery · still streaming")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            }
        }
    }

    private var controls: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Размытие", selection: $model.controls.blurMode) {
                    Text("Выкл").tag(UInt8(0))
                    Text("Люди").tag(UInt8(1))
                    Text("Объект").tag(UInt8(2))
                }
                .pickerStyle(.segmented)
                    .disabled(model.stats.height > 1080)
                if model.controls.blurMode != 0 {
                    Text(String(format: "Диафрагма боке f/%.1f", simulatedAperture.wrappedValue))
                    Slider(value: simulatedAperture, in: 1.4...16)
                    Text(String(format: "Мягкость перехода: %.1f", model.controls.feather + 1))
                    Slider(value: $model.controls.feather, in: 0...8)
                    if CameraController.hasLiDAR {
                        Toggle("Глубина LiDAR (боке по расстоянию)", isOn: $model.controls.lidarDepth)
                        if model.controls.lidarDepth {
                            Text(String(format: "Заход блюра на объект: %.1f%%", model.controls.edgeInset))
                            Slider(value: $model.controls.edgeInset, in: 0...4)
                            Text("Только Back Wide, до 1080p. Фокус по центру, касание выбирает расстояние.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if model.controls.blurMode == 2 {
                        Text("Автовыбор объекта. Касание выбирает другой, кнопка AF возвращает автовыбор. До 1080p / 30 fps.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Software effect · up to 1080p")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ManualCameraPanel(settings: $model.controls.manual) { }
            }
            .padding(.horizontal, 18)
        }
        .background {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black.opacity(0.30)], startPoint: .top, endPoint: .bottom)
                        .frame(height: min(20, geometry.size.height))
                    Color.black.opacity(0.30)
                }
            }
        }
        .environment(\.controlSize, .mini)
        .font(.caption)
        .onChange(of: model.stats.height) { height in
            if height > 1080 { model.controls.blurMode = 0 }
        }
    }

    // Keep one preview view alive across size changes. Recreating the capture layer on rotation
    // can interrupt the camera session while SwiftUI switches branches.
    private var camera: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height
            let panelWidth = landscape ? min(300, geometry.size.width * 0.36) : geometry.size.width
            let panelHeight = controlsExpanded ? (landscape ? max(42, geometry.size.height - 224) : min(220, geometry.size.height * 0.29)) : 42
            ZStack(alignment: .bottomTrailing) {
                VStack(spacing: 0) {
                    topBar
                    qualityMenu
                    previewArea
                        .padding(.trailing, landscape ? panelWidth : 0)
                    bottomBar
                }
                VStack(spacing: 0) {
                    Button {
                        controlsExpanded.toggle()
                    } label: {
                        HStack {
                            Image(systemName: controlsExpanded ? "chevron.down" : "slider.horizontal.3")
                            Text(controlsExpanded ? "Свернуть настройки" : "Настройки")
                            Spacer()
                        }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 42)
                        .contentShape(Rectangle())
                    }
                    if controlsExpanded { controls }
                }
                .frame(width: panelWidth, height: panelHeight, alignment: .top)
                .background {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.30), location: min(1, 16 / max(42, panelHeight))),
                        .init(color: .black.opacity(0.30), location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                }
                .padding(.bottom, 132)
            }
        }
    }

    private var topBar: some View {
        ZStack {
            StatusPill(text: model.liveText, live: model.stats.streaming, connected: model.stats.connected)
                .rotationEffect(model.iconAngle)
            HStack {
                Button("AF") { model.session.camera.continuousFocus() }
                    .accessibilityLabel("Continuous autofocus")
                    .padding(.leading, 12)
                Spacer()
                Button { showWireless = true } label: {
                    Image(systemName: model.wireless ? "wifi" : "wifi.slash")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(model.wireless ? Color.yellow : .white)
                        .frame(width: 44, height: 44)
                        .rotationEffect(model.iconAngle)
                }
                .accessibilityLabel("Wireless")
                .accessibilityValue(model.wireless ? "On" : "Off")
                .padding(.trailing, 8)
            }
        }
        .frame(height: 52)
    }

    private var qualityMenu: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(CaptureQuality.allCases, id: \.self) { quality in
                    Button { model.selectQuality(quality) } label: {
                        Text(quality == .auto ? "Auto" : quality.label)
                            .font(.caption.weight(.semibold))
                            .padding(8)
                            .background(model.quality == quality ? Color.yellow : Color.white.opacity(0.15))
                            .foregroundStyle(model.quality == quality ? Color.black : Color.white)
                            .clipShape(Capsule())
                    }
                    .disabled(!quality.isSupported(by: model.current?.formats ?? []))
                }
            }.padding(.horizontal, 12)
        }.frame(height: 40)
    }

    private var zoomPills: some View {
        HStack(spacing: 6) {
            ForEach(model.lensChoices, id: \.id) { lens in
                let selected = lens.id == model.selectedCamera
                Button { model.select(lens.id) } label: {
                    Text(model.zoomLabel(lens, selected: selected))
                        .font(.system(size: selected ? 13 : 11, weight: .semibold))
                        .foregroundStyle(selected ? Color.yellow : .white)
                        .frame(width: selected ? 38 : 30, height: selected ? 38 : 30)
                        .background(Circle().fill(.black.opacity(0.45)))
                        .rotationEffect(model.iconAngle)
                }
                .buttonStyle(PressScale())
            }
        }
        .padding(4)
        .background(Capsule().fill(.black.opacity(0.25)))
        .animation(.easeOut(duration: 0.2), value: model.selectedCamera)
    }

    private var bottomBar: some View {
        VStack(spacing: 18) {
            Text("WEBCAM")
                .font(.system(size: 13, weight: .semibold))
                .tracking(1.5)
                .foregroundStyle(.yellow)
                .padding(.top, 14)
            HStack {
                RoundIcon(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                          active: model.mirrored, angle: model.iconAngle) { model.toggleMirror() }
                    .accessibilityLabel("Mirror")
                Spacer()
                Shutter(live: model.stats.streaming, dimmed: model.dimmed) { model.dimmed.toggle() }
                    .accessibilityLabel(model.dimmed ? "Show preview" : "Hide preview")
                Spacer()
                RoundIcon(systemName: "arrow.triangle.2.circlepath.camera", active: false, angle: model.iconAngle) {
                    model.flip()
                }
                .disabled(!model.cameras.contains { $0.position == .front })
                .accessibilityLabel("Switch camera")
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity)
        .background(Color.black)
    }

    // MARK: Permission states

    private var permissionPrompt: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.fill").font(.system(size: 40))
            Text("Tethercam needs your camera").font(.title3.weight(.semibold))
            Text("Your iPhone becomes a webcam for your PC over the USB cable.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Allow camera") { Task { await model.activate() } }
                .buttonStyle(.borderedProminent).tint(.yellow).foregroundStyle(.black)
        }
        .padding(32)
    }

    private var permissionDenied: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.slash.fill").font(.system(size: 40))
            Text("Camera access is off").font(.title3.weight(.semibold))
            Text("Allow camera access for Tethercam in Settings to use your iPhone as a webcam.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            .buttonStyle(.borderedProminent).tint(.yellow).foregroundStyle(.black)
        }
        .padding(32)
    }
}

// MARK: Components

private struct ManualCameraPanel: View {
    @Binding var settings: ManualCameraSettings
    let apply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Camera settings").font(.headline)
                Spacer()
                Button("Reset") {
                    settings = ManualCameraSettings()
                    apply()
                }
            }
            Picker("Flicker reduction", selection: Binding(get: { settings.flickerHz }, set: { value in
                settings.flickerHz = value
                if value != 0 {
                    settings.manualExposure = true
                    settings.shutterDenominator = value == 50 ? 100 : 120
                }
                apply()
            })) {
                Text("Off").tag(0)
                Text("50 Hz").tag(50)
                Text("60 Hz").tag(60)
            }
            .pickerStyle(.segmented)
            Toggle("Manual exposure", isOn: $settings.manualExposure)
            if settings.manualExposure {
                Text("ISO: \(Int(settings.iso))")
                Slider(value: $settings.iso, in: 25...3200, step: 25)
                Text("Shutter: 1/\(Int(settings.shutterDenominator)) s")
                Slider(value: Binding(get: { settings.shutterDenominator }, set: {
                    settings.shutterDenominator = $0
                }), in: 15...1000, step: 1)
                Text("Shutter limited by frame rate and lens. Short exposures may show flicker.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(String(format: "EV: %+.1f", settings.ev))
                Slider(value: $settings.ev, in: -2...2, step: 0.1)
            }
            Toggle("Manual white balance", isOn: $settings.manualWhiteBalance)
            if settings.manualWhiteBalance {
                Text("Temperature: \(Int(settings.kelvin)) K")
                Slider(value: $settings.kelvin, in: 2500...10000, step: 100)
                Text("Tint: \(Int(settings.tint))")
                Slider(value: $settings.tint, in: -100...100, step: 1)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .onChange(of: settings.manualExposure) { _ in apply() }
        .onChange(of: settings.iso) { _ in apply() }
        .onChange(of: settings.shutterDenominator) { _ in apply() }
        .onChange(of: settings.ev) { _ in apply() }
        .onChange(of: settings.manualWhiteBalance) { _ in apply() }
        .onChange(of: settings.kelvin) { _ in apply() }
        .onChange(of: settings.tint) { _ in apply() }
    }
}

/// Wireless settings: the opt-in toggle and the PCs paired over USB.
private struct WirelessSheet: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Wireless", isOn: Binding(get: { model.wireless }, set: { model.setWireless($0) }))
                } footer: {
                    Text("To pair a PC, turn this on and connect your iPhone to it with a USB cable once. After that, "
                         + "Tethercam connects to that PC over Wi-Fi whenever the cable is unplugged. Both need to be on "
                         + "the same network. Video is encrypted and only goes to PCs paired this way. A cable is faster "
                         + "and more reliable.")
                }
                if model.wireless && !model.stats.wifiState.isEmpty {
                    Section {
                        Text(model.stats.wifiState).foregroundStyle(.orange)
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                }
                Section("Paired PCs") {
                    if model.pairedHosts.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(model.pairedHosts) { host in
                        HStack {
                            Text(host.name.isEmpty ? "PC" : host.name)
                            Spacer()
                            Button("Forget", role: .destructive) { model.forget(host) }
                        }
                    }
                }
            }
            .navigationTitle("Wireless")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// Buttons shrink slightly while pressed and spring back quickly.
private struct PressScale: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

/// The recording-timer-style pill: red when live, grey otherwise.
private struct StatusPill: View {
    let text: String
    let live: Bool
    let connected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(live ? Color.white : (connected ? Color.green : Color.gray)).frame(width: 6, height: 6)
            if live { Text("LIVE").font(.system(size: 13, weight: .bold)) }
            Text(text).font(.system(size: 13, weight: .medium)).monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(live ? Color.red : Color.white.opacity(0.12)))
        .foregroundStyle(.white)
        .animation(.easeOut(duration: 0.2), value: live)
    }
}

private struct RoundIcon: View {
    let systemName: String
    let active: Bool
    let angle: Angle
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(active ? Color.yellow : .white)
                .frame(width: 48, height: 48)
                .background(Circle().fill(Color.white.opacity(0.14)))
                .rotationEffect(angle)
        }
        .buttonStyle(PressScale())
        .animation(.easeOut(duration: 0.2), value: active)
    }
}

/// Shutter-style centre button: white ring; the inside is a red rounded square when live
/// (like a recording) and a white disc when idle. Tapping hides/shows the preview.
private struct Shutter: View {
    let live: Bool
    let dimmed: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.white, lineWidth: 4).frame(width: 74, height: 74)
                RoundedRectangle(cornerRadius: live ? 8 : 30)
                    .fill(live ? Color.red : Color.white)
                    .frame(width: live ? 30 : 60, height: live ? 30 : 60)
                    .opacity(dimmed ? 0.5 : 1)
            }
            .animation(.easeOut(duration: 0.25), value: live)
            .animation(.easeOut(duration: 0.2), value: dimmed)
        }
        .buttonStyle(PressScale())
    }
}

/// Live camera preview backed by AVCaptureVideoPreviewLayer (fills its area, like the Camera app).
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var onFocus: (CGPoint) -> Void

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var lastAngle: CGFloat = -1
        override func layoutSubviews() {
            super.layoutSubviews()
            updatePreviewRotation()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: UIDevice.orientationDidChangeNotification, object: nil)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(orientationChanged),
                    name: UIDevice.orientationDidChangeNotification, object: nil)
                orientationChanged()
            }
        }
        @objc private func orientationChanged() {
            DispatchQueue.main.async { [weak self] in
                self?.updatePreviewRotation()
            }
        }
        private func updatePreviewRotation() {
                guard #available(iOS 17.0, *),
                      let orientation = window?.windowScene?.interfaceOrientation,
                      let connection = previewLayer.connection else { return }
                let angle: CGFloat
                switch orientation {
                case .portrait: angle = 90
                case .landscapeLeft: angle = 180
                case .landscapeRight: angle = 0
                default: return
                }
                if lastAngle != angle && connection.isVideoRotationAngleSupported(angle) {
                    lastAngle = angle
                    connection.videoRotationAngle = angle
                }
        }
        var focusHandler: ((CGPoint) -> Void)?
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            let point = gesture.location(in: self)
            focusHandler?(previewLayer.captureDevicePointConverted(fromLayerPoint: point))
        }

    }

    func makeUIView(context: Context) -> PreviewView {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        let view = PreviewView()
        view.backgroundColor = .black
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        view.focusHandler = onFocus
        view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(PreviewView.tapped(_:))))
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.focusHandler = onFocus
    }

    static func dismantleUIView(_ uiView: PreviewView, coordinator: ()) {
        NotificationCenter.default.removeObserver(uiView)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }
}
