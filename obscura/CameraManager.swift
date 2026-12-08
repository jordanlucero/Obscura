@preconcurrency import ImageCaptureCore
@preconcurrency import AVFoundation
import ImageIO
import Foundation
#if DEBUG
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
#endif

@Observable
class CameraManager: NSObject {

    // MARK: - Published State

    var connectionState: ConnectionState = .disconnected
    var cameraName: String = ""
    var currentISO: String = "---"
    var currentShutterSpeed: String = "---"
    var liveViewImage: CGImage?
    var isLiveViewActive: Bool = false
    var errorMessage: String?
    /// The simulated feed standing in for real hardware, if any (DEBUG builds only).
    private(set) var debugFeed: DebugFeed?
    /// True while the simulated "Debug" camera is standing in for real hardware.
    var isDebugCameraActive: Bool { debugFeed != nil }

    /// Available ISO values reported by the connected camera.
    var availableISOs: [ISOValue] = ISOValue.all
    /// Available shutter speed values reported by the connected camera.
    var availableShutterSpeeds: [ShutterSpeedValue] = ShutterSpeedValue.all

    // MARK: - Cameras

    /// Canon bodies found over USB. Only the active one has a PTP session open (opening one puts the body in remote mode and blanks its screen).
    private(set) var canonCameras: [CameraDescriptor] = []
    /// System cameras (capture cards, webcams), listed only while `showsSystemCameras` is on (Mac and iPad).
    private(set) var systemCameras: [CameraDescriptor] = []
    /// The camera whose feed is shown and that the controls drive. One at a time.
    private(set) var activeCameraID: String?
    /// The running AVFoundation session while a system camera is active.
    private(set) var activeSystemSession: SystemCameraSession?
    /// Whether the active system camera has delivered a frame since live view started.
    private(set) var hasSystemFrame = false
    /// Bumped each time a still frame is saved, so the UI can flash.
    private(set) var savedStillCount = 0

    /// What the shutter is doing: holding for a timer, firing, or nothing.
    private(set) var shutterActivity = ShutterActivity.idle
    /// How many pictures have been taken, and how many attempts failed, since launch. Counted so that each one can be noticed as it happens.
    private(set) var picturesTaken = 0
    private(set) var picturesFailed = 0

    /// Every camera that can be chosen in the Cameras menu, Canon bodies first.
    var availableCameras: [CameraDescriptor] {
        if isDebugCameraActive { return [Self.debugCameraDescriptor] }
        return canonCameras + systemCameras
    }

    var activeCamera: CameraDescriptor? {
        guard let activeCameraID else { return nil }
        return availableCameras.first { $0.id == activeCameraID }
    }

    var supportsExposureControls: Bool { activeCamera?.supportsExposureControls ?? true }
    var supportsFocus: Bool { activeCamera?.supportsFocus ?? true }

    /// A frame is on screen (Canon/debug JPEG, or the system camera's preview layer has started drawing).
    var isShowingLiveFeed: Bool { liveViewImage != nil || hasSystemFrame }

    /// Canon: fire the shutter once connected. System camera: grab a still once frames are arriving.
    var canTriggerShutter: Bool {
        if activeSystemSession != nil { return hasSystemFrame }
        return connectionState == .connected
    }

    // MARK: - Settings

    /// Lists system cameras alongside Canon bodies. Mac and iPad only.
    var showsSystemCameras: Bool = UserDefaults.standard.bool(forKey: SettingsKey.showsSystemCameras) {
        didSet {
            UserDefaults.standard.set(showsSystemCameras, forKey: SettingsKey.showsSystemCameras)
            updateSystemCameraDiscovery()
        }
    }

    /// Leaves out the Mac's FaceTime camera, Continuity Camera, Desk View, and the iPad's own cameras. On by default.
    var excludesBuiltInCameras: Bool = UserDefaults.standard.object(forKey: SettingsKey.excludesBuiltInCameras) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(excludesBuiltInCameras, forKey: SettingsKey.excludesBuiltInCameras)
            updateSystemCameraDiscovery()
        }
    }

    /// Stills from system cameras go to the Photos library unless this is on and a folder is chosen.
    var savesStillsToFolder: Bool = UserDefaults.standard.bool(forKey: SettingsKey.savesStillsToFolder) {
        didSet { UserDefaults.standard.set(savesStillsToFolder, forKey: SettingsKey.savesStillsToFolder) }
    }

    /// Display name of the chosen stills folder, if one is set and still resolves.
    private(set) var stillsFolderName: String?

    @ObservationIgnored private var stillsFolderBookmark: Data? = UserDefaults.standard.data(forKey: SettingsKey.stillsFolderBookmark) {
        didSet { UserDefaults.standard.set(stillsFolderBookmark, forKey: SettingsKey.stillsFolderBookmark) }
    }

    /// `settingsKey`s of cameras whose feed is flipped horizontally.
    private var mirroredCameraKeys: Set<String> = Set(UserDefaults.standard.stringArray(forKey: SettingsKey.mirroredCameras) ?? []) {
        didSet { UserDefaults.standard.set(mirroredCameraKeys.sorted(), forKey: SettingsKey.mirroredCameras) }
    }

    // MARK: - Internal

    @ObservationIgnored private var browser: ICDeviceBrowser?
    /// Discovered Canon bodies by descriptor id.
    @ObservationIgnored private var canonDevices: [String: ICCameraDevice] = [:]
    /// The Canon body we've asked to open (or have open). Callbacks from any other device are stale and ignored.
    @ObservationIgnored private var sessionDevice: ICCameraDevice?
    @ObservationIgnored private var ptpService: CanonPTPService?
    @ObservationIgnored private var liveViewTask: Task<Void, Never>?
    @ObservationIgnored private var shutterTask: Task<Void, Never>?
    /// What the Canon body has reported through its events: pictures written, exposures started, and whether it's in the middle of one. Kept here because whoever polls the events next collects them, not necessarily the shot that's waiting.
    @ObservationIgnored private var canonPicturesAdded = 0
    @ObservationIgnored private var canonExposuresStarted = 0
    @ObservationIgnored private var isCanonBusy = false
    @ObservationIgnored private var systemDevices: [String: AVCaptureDevice] = [:]
    @ObservationIgnored private var systemDeviceObservers: [any NSObjectProtocol] = []

    private static let canonVendorID = 0x04A9
    /// Live view is polled about 15 times a second.
    private static let liveViewFrameInterval = Duration.milliseconds(67)

    override init() {
        super.init()
        stillsFolderName = stillsFolderBookmark.flatMap(StillFrameSaver.resolveBookmark)?.url.lastPathComponent
        #if DEBUG
        // `-debugFeed still` or `-debugFeed frameRateTest` launches straight into the simulated camera.
        if let feed = UserDefaults.standard.string(forKey: "debugFeed").flatMap(DebugFeed.init) {
            setDebugFeed(feed)
        }
        #endif
    }

    // MARK: - Browsing

    func startBrowsing() {
        updateSystemCameraDiscovery()
        guard browser == nil, !isDebugCameraActive else { return }
        print("[Camera] Starting browser...")
        let b = ICDeviceBrowser()
        b.delegate = self
        b.start()
        browser = b
    }

    func stopBrowsing() {
        deactivateCamera()
        browser?.stop()
        browser = nil
        canonDevices = [:]
        canonCameras = []
        updateSystemCameraDiscovery()
    }

    // MARK: - Camera Selection

    func selectCamera(_ id: String) {
        guard id != activeCameraID, let camera = availableCameras.first(where: { $0.id == id }) else { return }
        deactivateCamera()
        activate(camera)
    }

    /// Keeps the active camera valid: if it went away (or nothing is active yet), falls back to the first available camera.
    private func reconcileActiveCamera() {
        if let activeCameraID, availableCameras.contains(where: { $0.id == activeCameraID }) { return }
        deactivateCamera()
        if let first = availableCameras.first {
            activate(first)
        }
    }

    private func activate(_ camera: CameraDescriptor) {
        activeCameraID = camera.id
        cameraName = camera.name
        switch camera.kind {
        case .canon:
            guard let device = canonDevices[camera.id] else { return }
            openSession(on: device)
        case .system:
            guard let device = systemDevices[camera.id] else { return }
            activeSystemSession = SystemCameraSession(device: device)
            connectionState = .connected
            print("[Camera] System camera selected: \(camera.name)")
        case .debug:
            connectionState = .connected
        }
    }

    /// Stops live view and lets go of whichever camera is active, leaving it listed.
    private func deactivateCamera() {
        callOffShutter()
        stopLiveView()
        if let device = sessionDevice {
            sessionDevice = nil // before closing, so the close callback is treated as stale
            device.requestCloseSession()
        }
        ptpService = nil
        activeSystemSession = nil
        activeCameraID = nil
        resetCameraState()
    }

    private func resetCameraState() {
        connectionState = .disconnected
        cameraName = ""
        currentISO = "---"
        currentShutterSpeed = "---"
        availableISOs = ISOValue.all
        availableShutterSpeeds = ShutterSpeedValue.all
    }

    // MARK: - Mirroring

    func isMirrored(_ camera: CameraDescriptor) -> Bool {
        mirroredCameraKeys.contains(camera.settingsKey)
    }

    func setMirrored(_ mirrored: Bool, for camera: CameraDescriptor) {
        if mirrored {
            mirroredCameraKeys.insert(camera.settingsKey)
        } else {
            mirroredCameraKeys.remove(camera.settingsKey)
        }
    }

    /// Whether the active camera's feed is shown flipped horizontally. Display only: Canon captures and grabbed stills are saved unflipped.
    var isActiveFeedMirrored: Bool {
        get { activeCamera.map(isMirrored) ?? false }
        set {
            guard let activeCamera else { return }
            setMirrored(newValue, for: activeCamera)
        }
    }

    // MARK: - Still Frames Folder

    func setStillsFolder(_ folder: URL) {
        do {
            stillsFolderBookmark = try StillFrameSaver.makeBookmark(for: folder)
            stillsFolderName = folder.lastPathComponent
        } catch {
            errorMessage = "Couldn't use that folder: \(error.localizedDescription)"
        }
    }

    /// The chosen folder, refreshing its bookmark if the system says it's stale.
    private func resolveStillsFolder() -> URL? {
        guard let bookmark = stillsFolderBookmark,
              let resolved = StillFrameSaver.resolveBookmark(bookmark) else { return nil }
        if resolved.isStale, let refreshed = try? StillFrameSaver.makeBookmark(for: resolved.url) {
            stillsFolderBookmark = refreshed
        }
        return resolved.url
    }

    // MARK: - Shutter

    /// Takes a picture now, or at `fireDate`. With a `focusLead` the camera starts focusing that long before, so it's ready to fire when the time comes.
    ///
    /// How it's going shows in `shutterActivity`, and how it ended in `picturesTaken` or `picturesFailed`.
    func triggerShutter(at fireDate: Date = .now, focusLead: TimeInterval = 0) {
        guard canTriggerShutter, shutterActivity == .idle else { return }
        shutterActivity = fireDate > .now ? .waiting(until: fireDate) : .firing
        shutterTask = Task {
            do {
                let focusDate = fireDate.addingTimeInterval(-focusLead)
                try await Task.sleep(for: .seconds(max(0, focusDate.timeIntervalSinceNow)))
                try await takePicture(at: fireDate)
                picturesTaken += 1
            } catch {
                // A picture that was called off has nothing to report, and `callOffShutter()` has already set the activity.
                guard !Task.isCancelled else { return }
                picturesFailed += 1
                errorMessage = activeSystemSession == nil
                    ? "Shutter failed: \(error.localizedDescription)"
                    : "Saving the still frame failed: \(error.localizedDescription)"
            }
            shutterActivity = .idle
        }
    }

    /// Calls off a picture that's still waiting for its timer.
    func cancelShutter() {
        guard case .waiting = shutterActivity else { return }
        callOffShutter()
    }

    /// Stops the picture under way, if there is one. The activity is idle from this moment, not from whenever the task gets round to stopping, so the next thing to ask sees it.
    private func callOffShutter() {
        shutterTask?.cancel()
        shutterActivity = .idle
    }

    /// Focuses, fires at `fireDate`, and returns once the camera has the picture.
    private func takePicture(at fireDate: Date) async throws {
        #if DEBUG
        if isDebugCameraActive {
            print("[Debug Camera] Focusing")
            try await holdShutter(until: fireDate)
            print("[Debug Camera] Shutter triggered")
            try await Task.sleep(for: .seconds(1)) // about what a real body takes to write the picture
            return
        }
        #endif
        if let session = activeSystemSession {
            try await holdShutter(until: fireDate)
            try await saveStill(from: session)
            return
        }
        guard let ptpService else { throw CameraError.notConnected }

        // Half press, so the camera has focused by the time it's asked to fire. It answers when it has.
        try await ptpService.pressShutterHalfway()
        let picturesBefore: Int, exposuresBefore: Int
        do {
            try await holdShutter(until: fireDate)
            // Anything the camera still has to say about earlier pictures is collected first, so it isn't taken for this one.
            applyEventResults(try await ptpService.pollEvents())
            (picturesBefore, exposuresBefore) = (canonPicturesAdded, canonExposuresStarted)
            try await ptpService.pressShutterFully()
        } catch {
            try? await ptpService.releaseShutter()
            throw error
        }
        try await ptpService.releaseShutter()
        try await waitForPicture(from: ptpService, picturesBefore: picturesBefore, exposuresBefore: exposuresBefore)
    }

    /// Waits out what's left of a timer. From here on the shutter is firing, not waiting.
    private func holdShutter(until fireDate: Date) async throws {
        try await Task.sleep(for: .seconds(max(0, fireDate.timeIntervalSinceNow)))
        try Task.checkCancellation() // called off in the instant the timer ran out
        shutterActivity = .firing
    }

    /// Follows a Canon body's events to the end of a shot.
    ///
    /// An EOS RP says it's busy as the exposure starts, reports the new picture once it's written (about a second later), then says it's done. That last word is the end, card or no card. A body that doesn't talk about being busy is done when it reports the picture. One that does neither didn't fire, most likely because it couldn't focus.
    private func waitForPicture(from ptpService: CanonPTPService, picturesBefore: Int, exposuresBefore: Int) async throws {
        let exposure = ShutterSpeedValue.all.first { $0.name == currentShutterSpeed }?.seconds ?? 30
        let start = ContinuousClock.now
        while true {
            applyEventResults(try await ptpService.pollEvents())
            let hasStarted = canonExposuresStarted > exposuresBefore
            if hasStarted ? !isCanonBusy : canonPicturesAdded > picturesBefore { return }

            let waited = ContinuousClock.now - start
            if !hasStarted && waited > .seconds(exposure + 5) { throw CameraError.shutterNotFired }
            if waited > .seconds(exposure * 2 + 60) { throw CameraError.timeout } // twice the exposure, for long exposure noise reduction
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Grabs a frame from a system camera's feed and saves it to Photos or the chosen folder.
    private func saveStill(from session: SystemCameraSession) async throws {
        let toFolder = savesStillsToFolder
        let folder = toFolder ? resolveStillsFolder() : nil
        guard let image = await session.grabFrame() else { throw StillFrameSaver.SaveError.noFrame }
        if toFolder {
            guard let folder else { throw StillFrameSaver.SaveError.noFolder }
            try await StillFrameSaver.save(image, toFolder: folder)
        } else {
            try await StillFrameSaver.saveToPhotos(image)
        }
        savedStillCount += 1
    }

    // MARK: - Exposure

    func setISO(_ iso: ISOValue) {
        guard supportsExposureControls else { return }
        currentISO = iso.name           // optimistic — camera confirmation follows
        #if DEBUG
        if isDebugCameraActive {
            print("[Debug Camera] ISO set to \(iso.name) (0x\(String(iso.code, radix: 16)))")
            return
        }
        #endif
        guard let ptpService else { return }
        Task {
            do {
                try await ptpService.setISO(iso.code)
                let events = try await ptpService.pollEvents()
                applyEventResults(events)
            } catch {
                self.errorMessage = "Set ISO failed: \(error.localizedDescription)"
            }
        }
    }

    func setShutterSpeed(_ speed: ShutterSpeedValue) {
        guard supportsExposureControls else { return }
        currentShutterSpeed = speed.name // optimistic — camera confirmation follows
        #if DEBUG
        if isDebugCameraActive {
            print("[Debug Camera] Shutter speed set to \(speed.name) (0x\(String(speed.code, radix: 16)))")
            return
        }
        #endif
        guard let ptpService else { return }
        Task {
            do {
                try await ptpService.setShutterSpeed(speed.code)
                let events = try await ptpService.pollEvents()
                applyEventResults(events)
            } catch {
                self.errorMessage = "Set shutter speed failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Focus

    func driveLens(step: FocusStep) {
        guard supportsFocus else { return }
        #if DEBUG
        if isDebugCameraActive {
            guard isLiveViewActive else { return }
            print("[Debug Camera] Focus driven: \(step.label) (0x\(String(step.parameterValue, radix: 16)))")
            return
        }
        #endif
        guard let ptpService, isLiveViewActive else { return }
        Task {
            do {
                try await ptpService.driveLens(step: step)
            } catch {
                self.errorMessage = "Focus failed: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Live View

    func startLiveView() {
        #if DEBUG
        if let debugFeed {
            guard !isLiveViewActive else { return }
            print("[Debug Camera] Live view started")
            isLiveViewActive = true
            switch debugFeed {
            case .still:
                liveViewImage = Self.debugPreviewFeedImage()
            case .frameRateTest:
                liveViewTask = Task { await runFrameRateTest() }
            }
            return
        }
        #endif
        if let session = activeSystemSession {
            startSystemLiveView(session)
            return
        }
        guard let ptpService, !isLiveViewActive else { return }
        isLiveViewActive = true

        liveViewTask = Task {
            do {
                try await ptpService.enableLiveView()
            } catch {
                self.isLiveViewActive = false
                self.errorMessage = "Live view failed: \(error.localizedDescription)"
                return
            }

            while !Task.isCancelled && isLiveViewActive {
                do {
                    let frameData = try await ptpService.getLiveViewFrame()
                    if let image = extractJPEG(from: frameData) {
                        self.liveViewImage = image
                    }
                } catch {
                    // Frame fetch can fail transiently; continue polling
                }
                try? await Task.sleep(for: Self.liveViewFrameInterval)
            }

            try? await ptpService.disableLiveView()
        }
    }

    private func startSystemLiveView(_ session: SystemCameraSession) {
        guard !isLiveViewActive else { return }
        isLiveViewActive = true
        liveViewTask = Task {
            guard await SystemCameraDiscovery.requestAccess() else {
                self.isLiveViewActive = false
                self.errorMessage = "Obscura needs camera access to show \(self.cameraName). You can allow it in Settings > Privacy & Security > Camera."
                return
            }
            guard !Task.isCancelled else { return }
            do {
                // The session drops this handler after the first frame or on stop, so the strong capture doesn't outlive live view.
                try await session.start {
                    Task { @MainActor in
                        guard self.activeSystemSession === session, self.isLiveViewActive else { return }
                        self.hasSystemFrame = true
                    }
                }
                // stopLiveView may have run while the session was starting.
                if Task.isCancelled {
                    session.stop()
                } else {
                    session.applyPreviewRotation() // the preview connection exists now
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isLiveViewActive = false
                self.errorMessage = "Live view failed: \(error.localizedDescription)"
            }
        }
    }

    func stopLiveView() {
        #if DEBUG
        if isDebugCameraActive && isLiveViewActive {
            print("[Debug Camera] Live view stopped")
        }
        #endif
        isLiveViewActive = false
        liveViewTask?.cancel()
        liveViewTask = nil
        liveViewImage = nil
        activeSystemSession?.stop()
        hasSystemFrame = false
    }

    // MARK: - System Cameras

    /// Watches for system cameras while the setting is on (Mac and iPad, not while the debug camera stands in).
    private func updateSystemCameraDiscovery() {
        let enabled = showsSystemCameras && PlatformFeatures.supportsSystemCameras && !isDebugCameraActive
        if enabled {
            if systemDeviceObservers.isEmpty {
                let center = NotificationCenter.default
                for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
                    systemDeviceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.refreshSystemCameras() }
                    })
                }
            }
            refreshSystemCameras()
        } else {
            for observer in systemDeviceObservers { NotificationCenter.default.removeObserver(observer) }
            systemDeviceObservers = []
            systemDevices = [:]
            systemCameras = []
            if !isDebugCameraActive { reconcileActiveCamera() }
        }
    }

    private func refreshSystemCameras() {
        let devices = SystemCameraDiscovery.devices(includingBuiltIn: !excludesBuiltInCameras)
        var byID: [String: AVCaptureDevice] = [:]
        var descriptors: [CameraDescriptor] = []
        for device in devices {
            let descriptor = SystemCameraDiscovery.descriptor(for: device)
            guard byID[descriptor.id] == nil else { continue }
            byID[descriptor.id] = device
            descriptors.append(descriptor)
        }
        systemDevices = byID
        systemCameras = descriptors
        print("[Camera] System cameras: \(descriptors.map(\.name).joined(separator: ", "))")
        reconcileActiveCamera()
    }

    // MARK: - Canon Session

    private func openSession(on camera: ICCameraDevice) {
        print("[Camera] Opening session on \(camera.name ?? "Canon camera")...")
        connectionState = .connecting
        sessionDevice = camera
        camera.delegate = self
        camera.requestOpenSession()
    }

    /// Stable key for per-camera settings. The serial number survives reconnects and different ports (macOS only); elsewhere the model name and product ID have to do.
    private static func canonSettingsKey(for device: ICDevice) -> String {
        #if os(macOS)
        if let serial = device.serialNumberString, !serial.isEmpty {
            return "canon:\(serial)"
        }
        #endif
        return "canon:\(device.name ?? "Canon"):\(device.usbProductID)"
    }

    // MARK: - Authorization & Session Setup

    /// Requests control authorization (required on iPadOS for PTP commands).
    /// On macOS this is not needed — returns true immediately.
    private func requestControlAuthorizationIfNeeded() async -> Bool {
        #if os(iOS) || os(visionOS)
        guard let browser else { return false }

        let status = browser.controlAuthorizationStatus
        print("[Camera] Current control authorization: \(status.rawValue)")

        if status == .authorized { return true }

        let newStatus = await withCheckedContinuation { continuation in
            browser.requestControlAuthorization { s in
                continuation.resume(returning: s)
            }
        }
        print("[Camera] Control authorization result: \(newStatus.rawValue)")
        return newStatus == .authorized
        #else
        return true
        #endif
    }

    private func initializeRemoteControl(device: ICCameraDevice) {
        let service = CanonPTPService(device: device)
        ptpService = service

        Task {
            // Request control authorization (critical on iPadOS, no-op on macOS if already authorized)
            let authorized = await requestControlAuthorizationIfNeeded()
            guard self.ptpService === service else { return } // switched cameras meanwhile
            if !authorized {
                self.connectionState = .error
                self.errorMessage = "Obscura needs permission to connect to your camera. Please make sure Obscura has Files & Folders and Camera permissions in Settings > Privacy & Security."
                print("[Camera] Control authorization denied.")
                return
            }

            do {
                try await service.enableRemoteMode()

                // Canon EOS reports current values and available values as events
                let events = try await service.pollEvents()
                guard self.ptpService === service else { return }
                applyEventResults(events)

                self.connectionState = .connected
                print("[Camera] Fully connected — ISO=\(self.currentISO) Tv=\(self.currentShutterSpeed)")
            } catch {
                guard self.ptpService === service else { return }
                self.connectionState = .error
                self.errorMessage = "Setup failed: \(error.localizedDescription)"
                print("[Camera] Setup failed: \(error)")
            }
        }
    }

    // MARK: - Event Handling

    private func applyEventResults(_ events: EventPollResult) {
        canonPicturesAdded += events.picturesAdded
        if events.becameBusy {
            canonExposuresStarted += 1
        }
        if let isBusy = events.isBusy {
            isCanonBusy = isBusy
        }

        // Update current values
        if let iso = events.currentValues[CanonProperty.iso.rawValue] {
            currentISO = ISOValue.name(for: iso)
        }
        if let tv = events.currentValues[CanonProperty.shutterSpeed.rawValue] {
            currentShutterSpeed = ShutterSpeedValue.name(for: tv)
        }

        // Update available value lists (filter our static table to only camera-supported values)
        if let isoList = events.availableValues[CanonProperty.iso.rawValue], !isoList.isEmpty {
            let matched = isoList.compactMap { code in ISOValue.all.first { $0.code == code } }
            print("[Camera] ISO codes from camera: \(isoList.map { "0x\(String($0, radix: 16))" }.joined(separator: ",")) → matched \(matched.count)/\(isoList.count)")
            if !matched.isEmpty {
                availableISOs = matched
                print("[Camera] Available ISOs: \(availableISOs.map(\.name).joined(separator: ", "))")
            }
        }
        if let tvList = events.availableValues[CanonProperty.shutterSpeed.rawValue], !tvList.isEmpty {
            let matched = tvList.compactMap { code in ShutterSpeedValue.all.first { $0.code == code } }
            print("[Camera] Tv codes from camera: \(tvList.map { "0x\(String($0, radix: 16))" }.joined(separator: ",")) → matched \(matched.count)/\(tvList.count)")
            if !matched.isEmpty {
                availableShutterSpeeds = matched
                print("[Camera] Available Tv: \(availableShutterSpeeds.map(\.name).joined(separator: ", "))")
            }
        }
    }

    // MARK: - JPEG Extraction

    private func extractJPEG(from data: Data) -> CGImage? {
        guard data.count > 2 else { return nil }

        var soiOffset: Int?
        for i in 0..<(data.count - 1) {
            if data[data.startIndex + i] == 0xFF && data[data.startIndex + i + 1] == 0xD8 {
                soiOffset = i
                break
            }
        }
        guard let soi = soiOffset else { return nil }

        var eoiOffset: Int?
        for i in (soi + 2)..<(data.count - 1) {
            if data[data.startIndex + i] == 0xFF && data[data.startIndex + i + 1] == 0xD9 {
                eoiOffset = i + 2
                break
            }
        }
        guard let eoi = eoiOffset else { return nil }

        let jpegData = data[data.startIndex + soi ..< data.startIndex + eoi]
        guard let source = CGImageSourceCreateWithData(Data(jpegData) as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return image
    }
}

// MARK: - Preview Support

#if DEBUG
extension CameraManager {
    static func preview(
        state: ConnectionState,
        cameraName: String = "Canon EOS R5",
        isLiveViewActive: Bool = false
    ) -> CameraManager {
        let m = CameraManager()
        m.connectionState = state
        m.cameraName = cameraName
        m.isLiveViewActive = isLiveViewActive
        m.currentISO = "400"
        m.currentShutterSpeed = "1/125"
        return m
    }
}
#endif

// MARK: - Debug Camera

/// What the simulated camera from Settings → Debug shows as its live view.
enum DebugFeed: String, Sendable {
    /// One still image from the asset catalog.
    case still
    /// That image redrawn at the live view frame rate with a frame counter, a clock, and a moving bar, for judging how the feed reaches Apple Watch.
    case frameRateTest
}

extension CameraManager {
    static let debugCameraDescriptor = CameraDescriptor(id: "debug", settingsKey: "debug", name: "Debug", kind: .debug)
}

#if DEBUG
extension CameraManager {
    /// Asset catalog image shown as the live view feed while the debug camera is active.
    static let debugPreviewFeedImageName = "DebugPreviewFeed"

    /// Swaps real hardware for a simulated camera named "Debug" showing `feed`, or back again with `nil`. User-set changes are printed to the console instead of sent over PTP.
    func setDebugFeed(_ feed: DebugFeed?) {
        guard feed != debugFeed else { return }
        if isDebugCameraActive {
            deactivateCamera()
            debugFeed = nil
            print("[Debug Camera] Disabled")
        }
        if let feed {
            debugFeed = feed
            stopBrowsing() // also stops watching system cameras while the debug camera stands in
            activate(Self.debugCameraDescriptor)
            currentISO = "400"
            currentShutterSpeed = "1/125"
            print("[Debug Camera] Enabled (\(feed.rawValue))")
        } else {
            startBrowsing()
        }
    }

    /// Draws a new frame rate test frame at the pace real live view is polled, until live view stops.
    private func runFrameRateTest() async {
        let start = ContinuousClock.now
        var number = 0
        while !Task.isCancelled {
            liveViewImage = FrameRateTestFrame(number: number, elapsed: .now - start).image
            number += 1
            try? await Task.sleep(until: start + Self.liveViewFrameInterval * number)
        }
    }

    private static func debugPreviewFeedImage() -> CGImage? {
        #if canImport(UIKit)
        let image = UIImage(named: debugPreviewFeedImageName)?.cgImage
        #else
        let image = NSImage(named: debugPreviewFeedImageName)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
        if image == nil {
            print("[Debug Camera] Missing \"\(debugPreviewFeedImageName)\" image in the asset catalog")
        }
        return image
    }
}
#endif

// MARK: - ICDeviceBrowserDelegate

extension CameraManager: ICDeviceBrowserDelegate {
    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        let name = device.name ?? "unknown"
        let vendorID = device.usbVendorID
        print("[Camera] Browser found device: \(name) (vendorID=0x\(String(vendorID, radix: 16)), moreComing=\(moreComing))")
        Task { @MainActor in
            self.handleDeviceAdded(device)
        }
    }

    nonisolated func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        print("[Camera] Browser removed device: \(device.name ?? "unknown")")
        Task { @MainActor in
            self.handleDeviceRemoved(device)
        }
    }

    private func handleDeviceAdded(_ device: ICDevice) {
        guard let camera = device as? ICCameraDevice,
              camera.usbVendorID == Self.canonVendorID else {
            print("[Camera] Ignoring non-Canon device: \(device.name ?? "unknown")")
            return
        }
        guard !isDebugCameraActive, !canonDevices.values.contains(where: { $0 === camera }) else { return }

        // Two bodies of the same model share a settings key on iOS, so the USB location keeps their ids apart.
        let settingsKey = Self.canonSettingsKey(for: camera)
        var id = "\(settingsKey)@\(camera.usbLocationID)"
        while canonDevices[id] != nil { id += "'" }

        print("[Camera] Canon camera found: \(camera.name ?? "Canon Camera") [\(id)]")
        canonDevices[id] = camera
        canonCameras.append(CameraDescriptor(id: id, settingsKey: settingsKey, name: camera.name ?? "Canon Camera", kind: .canon))
        reconcileActiveCamera()
    }

    private func handleDeviceRemoved(_ device: ICDevice) {
        guard let id = canonDevices.first(where: { $0.value === device })?.key else { return }
        print("[Camera] Canon camera removed: \(device.name ?? "unknown")")
        if device === sessionDevice {
            sessionDevice = nil // it's gone; nothing to close
        }
        canonDevices[id] = nil
        canonCameras.removeAll { $0.id == id }
        reconcileActiveCamera()
    }

    /// The open session ended without us asking (e.g. the camera was switched off). Keep it listed; it can be selected again.
    private func handleSessionClosed(_ device: ICDevice) {
        guard device === sessionDevice else { return }
        print("[Camera] Session closed by the camera.")
        stopLiveView()
        sessionDevice = nil
        ptpService = nil
        let name = cameraName
        resetCameraState()
        cameraName = name
    }
}

// MARK: - ICCameraDeviceDelegate

extension CameraManager: ICCameraDeviceDelegate {
    nonisolated func device(_ device: ICDevice, didOpenSessionWithError error: (any Error)?) {
        print("[Camera] didOpenSession — error=\(error?.localizedDescription ?? "none")")
        Task { @MainActor in
            guard device === self.sessionDevice else { return }
            if let error {
                self.connectionState = .error
                self.errorMessage = "Session failed: \(error.localizedDescription)"
                return
            }
            print("[Camera] Session opened. Waiting for device to become ready...")
        }
    }

    nonisolated func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        print("[Camera] deviceDidBecomeReady — starting PTP initialization")
        Task { @MainActor in
            guard device === self.sessionDevice, self.ptpService == nil else { return }
            self.initializeRemoteControl(device: device)
        }
    }

    nonisolated func device(_ device: ICDevice, didCloseSessionWithError error: (any Error)?) {
        print("[Camera] didCloseSession — error=\(error?.localizedDescription ?? "none")")
        Task { @MainActor in
            self.handleSessionClosed(device)
        }
    }

    nonisolated func didRemove(_ device: ICDevice) {
        print("[Camera] didRemove")
        Task { @MainActor in
            self.handleDeviceRemoved(device)
        }
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        print("[Camera] didAdd \(items.count) items")
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: (any Error)?) {}

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: (any Error)?) {}

    nonisolated func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {
        print("[Camera] cameraDeviceDidChangeCapability")
    }

    nonisolated func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        print("[Camera] cameraDeviceDidRemoveAccessRestriction")
    }

    nonisolated func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        print("[Camera] cameraDeviceDidEnableAccessRestriction")
    }

    nonisolated func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        print("[Camera] didReceivePTPEvent — \(eventData.count) bytes")
    }
}
