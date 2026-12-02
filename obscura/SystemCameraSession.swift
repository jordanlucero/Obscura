@preconcurrency import AVFoundation
import CoreImage
import Synchronization
import SwiftUI

// MARK: - Discovery

enum SystemCameraDiscovery {
    /// Every system camera currently connected. External devices (capture cards, UVC webcams) always; built-in cameras only when asked for.
    static func devices(includingBuiltIn: Bool) -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.external]
        if includingBuiltIn {
            #if os(macOS)
            types += [.builtInWideAngleCamera, .continuityCamera, .deskViewCamera]
            #elseif os(iOS)
            types += [.builtInWideAngleCamera, .builtInUltraWideCamera]
            #endif
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
    }

    static func descriptor(for device: AVCaptureDevice) -> CameraDescriptor {
        let key = "system:\(device.uniqueID)"
        return CameraDescriptor(id: key, settingsKey: key, name: device.localizedName, kind: .system)
    }

    /// Asks for camera access if it hasn't been decided yet.
    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }
}

enum SystemCameraError: LocalizedError {
    case cannotAddInput
    case cannotAddOutput

    var errorDescription: String? {
        switch self {
        case .cannotAddInput: "The camera couldn't be opened. It may be in use by another app."
        case .cannotAddOutput: "The camera's video couldn't be read."
        }
    }
}

// MARK: - Session

/// Runs an `AVCaptureSession` for one system camera.
///
/// The session owns its one `AVCaptureVideoPreviewLayer` for its whole life. SwiftUI views come and go (hiding the controls rebuilds the hierarchy), and attaching a *new* preview layer to a running session forces a full capture-graph reconfiguration in the camera server — that hung the app and stalled the feed. Views only re-parent this layer.
///
/// A video data output sits alongside the preview, but its connection is only enabled until the first frame arrives (to end the warming-up state) and while a still frame is being grabbed, so frames aren't shipped into the app the rest of the time.
nonisolated final class SystemCameraSession: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    let device: AVCaptureDevice
    let captureSession = AVCaptureSession()
    #if !os(visionOS)
    /// Created with the session (before it runs, so attaching it is free) and never replaced. Main actor only.
    @MainActor let previewLayer: AVCaptureVideoPreviewLayer
    #endif

    private let sessionQueue = DispatchQueue(label: "Obscura.SystemCameraSession")
    private let outputQueue = DispatchQueue(label: "Obscura.SystemCameraSession.output")
    private let videoOutput = AVCaptureVideoDataOutput()
    private var isConfigured = false // sessionQueue only
    private var ciContext: CIContext? // outputQueue only; created on the first grab (it's expensive)

    #if os(iOS)
    @MainActor private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    @MainActor private var rotationObservations: [NSKeyValueObservation] = []
    #endif

    private struct State {
        var firstFrameHandler: (@Sendable () -> Void)?
        var pendingGrabs: [UUID: CheckedContinuation<CGImage?, Never>] = [:]
        var needsFrames: Bool { firstFrameHandler != nil || !pendingGrabs.isEmpty }
    }
    private let state = Mutex(State())

    @MainActor
    init(device: AVCaptureDevice) {
        self.device = device
        #if !os(visionOS)
        previewLayer = AVCaptureVideoPreviewLayer(session: captureSession)
        previewLayer.videoGravity = .resizeAspect
        #endif
        super.init()
        #if os(iOS)
        observeRotation()
        #endif
    }

    /// Configures the session on first use and starts it. `onFirstFrame` is called (off the main actor) when the first frame arrives.
    func start(onFirstFrame: @escaping @Sendable () -> Void) async throws {
        state.withLock { $0.firstFrameHandler = onFirstFrame }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [self] in
                do {
                    try configureIfNeeded()
                    setFrameDeliveryEnabled(true)
                    captureSession.startRunning()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        state.withLock { $0.firstFrameHandler = nil }
        sessionQueue.async { [self] in
            captureSession.stopRunning()
        }
        failPendingGrabs()
    }

    /// The next frame from the feed, unflipped, or nil if none arrives within `timeout`.
    func grabFrame(timeout: TimeInterval = 2) async -> CGImage? {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            state.withLock { $0.pendingGrabs[id] = continuation }
            sessionQueue.async { [self] in setFrameDeliveryEnabled(true) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
                let pending = state.withLock { $0.pendingGrabs.removeValue(forKey: id) }
                pending?.resume(returning: nil)
                stopFrameDeliveryIfIdle()
            }
        }
    }

    private func configureIfNeeded() throws {
        guard !isConfigured else { return }
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        let input = try AVCaptureDeviceInput(device: device)
        guard captureSession.canAddInput(input) else { throw SystemCameraError.cannotAddInput }
        captureSession.addInput(input)

        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: outputQueue)
        guard captureSession.canAddOutput(videoOutput) else { throw SystemCameraError.cannotAddOutput }
        captureSession.addOutput(videoOutput)

        #if os(iOS)
        // iPadOS windows share the screen; without this the feed stops whenever another app is visible.
        if captureSession.isMultitaskingCameraAccessSupported {
            captureSession.isMultitaskingCameraAccessEnabled = true
        }
        #endif
        isConfigured = true
    }

    /// sessionQueue only.
    private func setFrameDeliveryEnabled(_ enabled: Bool) {
        guard let connection = videoOutput.connection(with: .video), connection.isEnabled != enabled else { return }
        connection.isEnabled = enabled
    }

    /// Turns the data output back off once nothing is waiting for a frame. Checked on the session queue, so a grab that arrives in between keeps it on.
    private func stopFrameDeliveryIfIdle() {
        sessionQueue.async { [self] in
            guard !state.withLock({ $0.needsFrames }) else { return }
            setFrameDeliveryEnabled(false)
        }
    }

    private func failPendingGrabs() {
        let pending = state.withLock { s in
            let p = Array(s.pendingGrabs.values)
            s.pendingGrabs = [:]
            return p
        }
        for continuation in pending { continuation.resume(returning: nil) }
    }

    // MARK: AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let (firstFrame, grabs) = state.withLock { s in
            let handler = s.firstFrameHandler
            s.firstFrameHandler = nil
            let grabs = Array(s.pendingGrabs.values)
            s.pendingGrabs = [:]
            return (handler, grabs)
        }
        firstFrame?()

        if !grabs.isEmpty {
            var image: CGImage?
            if let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                let context = ciContext ?? CIContext()
                ciContext = context
                let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
                image = context.createCGImage(ciImage, from: ciImage.extent)
            }
            for continuation in grabs { continuation.resume(returning: image) }
        }
        stopFrameDeliveryIfIdle()
    }

    // MARK: Rotation (iPad)

    #if os(iOS)
    /// Built-in iPad cameras turn with the device; keep the preview and grabbed stills level. External cameras report 0° and stay put.
    @MainActor
    private func observeRotation() {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        rotationObservations = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { @Sendable [weak self] _, _ in
                Task { @MainActor in self?.applyPreviewRotation() }
            },
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { @Sendable [weak self] coordinator, _ in
                self?.setCaptureRotationAngle(coordinator.videoRotationAngleForHorizonLevelCapture)
            },
        ]
    }

    /// The preview connection only exists once the session is configured, so this is also called after starting.
    @MainActor
    func applyPreviewRotation() {
        guard let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview,
              let connection = previewLayer.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    private func setCaptureRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [self] in
            guard let connection = videoOutput.connection(with: .video),
                  connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
    }
    #else
    @MainActor
    func applyPreviewRotation() {}
    #endif
}

// MARK: - Preview

/// Shows a system camera's feed by hosting the session's own preview layer, fitted like `LiveViewDisplay`. Re-creating this view only moves that layer; it never touches the capture session.
struct SystemCameraPreview {
    let session: SystemCameraSession
}

#if os(macOS)
extension SystemCameraPreview: NSViewRepresentable {
    func makeNSView(context: Context) -> SystemCameraPreviewView {
        let view = SystemCameraPreviewView()
        view.host(session.previewLayer)
        return view
    }

    func updateNSView(_ view: SystemCameraPreviewView, context: Context) {
        view.host(session.previewLayer)
    }
}

final class SystemCameraPreviewView: NSView {
    private weak var hostedLayer: CALayer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func host(_ previewLayer: CALayer) {
        guard hostedLayer !== previewLayer || previewLayer.superlayer !== layer else { return }
        hostedLayer = previewLayer
        layer?.addSublayer(previewLayer) // moves it out of any previous view
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostedLayer?.frame = bounds
        CATransaction.commit()
    }
}
#elseif os(visionOS)
// System cameras are Mac and iPad only, and visionOS has no AVCaptureVideoPreviewLayer.
extension SystemCameraPreview: View {
    var body: some View { Color.black }
}
#else
extension SystemCameraPreview: UIViewRepresentable {
    func makeUIView(context: Context) -> SystemCameraPreviewView {
        let view = SystemCameraPreviewView()
        view.host(session.previewLayer)
        return view
    }

    func updateUIView(_ view: SystemCameraPreviewView, context: Context) {
        view.host(session.previewLayer)
    }
}

final class SystemCameraPreviewView: UIView {
    private weak var hostedLayer: CALayer?

    func host(_ previewLayer: CALayer) {
        guard hostedLayer !== previewLayer || previewLayer.superlayer !== layer else { return }
        hostedLayer = previewLayer
        layer.addSublayer(previewLayer) // moves it out of any previous view
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hostedLayer?.frame = bounds
        CATransaction.commit()
    }
}
#endif
