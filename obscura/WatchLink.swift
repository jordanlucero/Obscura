#if os(iOS)
import WatchConnectivity
import ImageIO
import UniformTypeIdentifiers

/// The iPhone's side of the Apple Watch companion (see `WatchRemote.swift` for what the two apps say to each other).
///
/// The Watch pulls live view frames, asking for the next only as one arrives, so there's never a backlog: a slow link lowers the frame rate, not the responsiveness. Each frame is scaled down to the size the Watch is showing it at before it's sent. Nothing is encoded unless the Watch asks, which it only does while its app is on screen.
///
/// How much can be sent is limited by the system, not by the link: see `Allowance`.
@Observable
final class WatchLink: NSObject {
    /// Whether an Apple Watch is paired with this iPhone. Settings only offers the Apple Watch section when one is.
    private(set) var isWatchPaired = false

    /// When the shutter button on the Watch fires. Set in Settings here, or by holding the button there.
    var shutterMode = UserDefaults.standard.string(forKey: SettingsKey.watchShutterMode).flatMap(WatchShutterMode.init) ?? .immediate {
        didSet { UserDefaults.standard.set(shutterMode.rawValue, forKey: SettingsKey.watchShutterMode) }
    }

    /// How long before the Watch's timer ends the camera starts focusing, in seconds. With none, it focuses and fires when the timer ends, so the picture is late by however long focusing takes.
    var timerFocusLead = UserDefaults.standard.double(forKey: SettingsKey.watchTimerFocusLead) {
        didSet { UserDefaults.standard.set(timerFocusLead, forKey: SettingsKey.watchTimerFocusLead) }
    }

    @ObservationIgnored private let manager: CameraManager
    /// The state as it was last worked out, to tell when it has changed. Not observed: it's written while the state is being read.
    @ObservationIgnored private var lastState = RemoteState()
    /// The frame the Watch was last sent and the size it was sent at, so it isn't sent the same thing twice.
    @ObservationIgnored private var lastSentFrame: (image: CGImage, maxPixelSize: Int)?

    // MARK: Feed settings

    /// What a release build sends the Watch. Lower than the feed can look, so that it lasts: see `Allowance`.
    static let defaultFeedFrameRate = 10.0
    static let defaultFeedQuality = 0.4

    /// The most frames a second the Watch is sent. A debug build has a slider for it in Settings.
    var feedFrameRate = WatchLink.debugValue(for: SettingsKey.watchFeedFrameRate) ?? WatchLink.defaultFeedFrameRate {
        didSet { UserDefaults.standard.set(feedFrameRate, forKey: SettingsKey.watchFeedFrameRate) }
    }

    /// How good the Watch's frames are, from 0 to 1: at 1 they're the size the Watch asks for at 45% JPEG quality (about 9 KB each on Apple Watch Ultra), at 0 they're 40% of that size at 20%. A debug build has a slider for it in Settings.
    var feedQuality = WatchLink.debugValue(for: SettingsKey.watchFeedQuality) ?? WatchLink.defaultFeedQuality {
        didSet { UserDefaults.standard.set(feedQuality, forKey: SettingsKey.watchFeedQuality) }
    }

    /// Whether the feed is slowed to stay within the `Allowance`. Only a debug build can turn it off, to see what the system does on its own; it's back on at the next launch.
    var staysWithinAllowance = true

    /// A value set with the sliders in a debug build. A release build ignores what's stored, so it always runs on the defaults.
    private static func debugValue(for key: String) -> Double? {
        #if DEBUG
        UserDefaults.standard.object(forKey: key) == nil ? nil : UserDefaults.standard.double(forKey: key)
        #else
        nil
        #endif
    }

    // MARK: Allowance

    /// How much can go to the Watch.
    ///
    /// iOS lets an app send the Watch about 10 MB through WatchConnectivity in ten minutes. Past that, every send fails until the ten minutes are up (the reply, a message, the application context, all of them), and nothing tells the app: the Watch simply stops hearing back while its own messages still arrive. Quitting either app changes nothing, because the count is the system's. Measured on an iPhone Duo and Apple Watch Ultra 4 on iOS 27.3: 8.96 MB of answers in 988 messages over 85 seconds, then failures (`com.apple.ids.idssenderrordomain` code 47) until ten minutes after the first of those messages. The system's messaging daemon has a rate limiter with a window and a size for urgent messages, which is what this looks like; nothing public describes it.
    ///
    /// So what's sent is counted here and kept under that: a reserve to spend freely, which is what a look at the Watch draws on, that fills back up slowly. A feed left running uses up the reserve and then gets a frame only as often as the refill pays for one. In any ten minutes that comes to no more than the reserve plus ten minutes of refill, 7.9 MB.
    private struct Allowance {
        /// Bytes that can be spent at once.
        static let reserve = 2_500_000.0
        /// Bytes a second the reserve fills back up by.
        static let refill = 9_000.0
        /// What each message is taken to cost on top of its contents. A guess: the measured total falls about this far short of 10 MB per message.
        static let messageOverhead = 800

        private var bytes = reserve
        private var updated = Date.now

        /// What's left, as of now.
        var remaining: Double {
            min(Self.reserve, bytes + Self.refill * Date.now.timeIntervalSince(updated))
        }

        /// Takes the cost of a message of this many bytes.
        mutating func spend(_ count: Int) {
            bytes = remaining - Double(count + Self.messageOverhead)
            updated = .now
        }

        /// How long until a message of this many bytes will have been paid for, if it's sent now.
        func delay(afterSpending count: Int) -> TimeInterval {
            max(0, Double(count + Self.messageOverhead) - remaining) / Self.refill
        }
    }

    @ObservationIgnored private var allowance = Allowance()
    /// When the Watch is next due a frame.
    @ObservationIgnored private var nextFrameDate = Date.distantPast
    /// What has gone to the Watch, minute by minute, for the last ten. Only printed, when the Watch says answers aren't reaching it.
    @ObservationIgnored private var sentByMinute: [Int: (messages: Int, bytes: Int)] = [:]

    /// How late a request can arrive and still be carried out. One can sit undelivered while this app launches or the link is down, and a camera that fires or changes a setting long after the tap is worse than one that doesn't. Shorter than the time the Watch waits for an answer (`PhoneLink.answerDeadline`), so a request the Watch has given up on is never carried out.
    private static let requestLifetime: TimeInterval = 2

    init(manager: CameraManager) {
        self.manager = manager
        super.init()
        guard WCSession.isSupported() else { return } // an iPad
        WCSession.default.delegate = self
        WCSession.default.activate()
        Task {
            for await state in Observations({ self.currentState() }) {
                self.publish(state)
            }
        }
    }

    // MARK: - State

    /// The camera's state as it is now. Its revision changes only when something else in it has.
    private func currentState() -> RemoteState {
        var state = RemoteState(
            revision: lastState.revision,
            connection: manager.connectionState,
            isLiveViewActive: manager.isLiveViewActive,
            isFeedMirrored: manager.isActiveFeedMirrored,
            canTriggerShutter: manager.canTriggerShutter,
            iso: manager.currentISO,
            shutterSpeed: manager.currentShutterSpeed,
            availableISOs: manager.availableISOs.map(\.name),
            availableShutterSpeeds: manager.availableShutterSpeeds.map(\.name),
            shutterMode: shutterMode,
            shutter: manager.shutterActivity,
            picturesTaken: manager.picturesTaken,
            picturesFailed: manager.picturesFailed
        )
        if state != lastState {
            state.revision = .random(in: 1...UInt32.max)
            lastState = state
        }
        return state
    }

    /// Puts the state in the application context, which the Watch shows when its app launches and takes as its cue to ask for the state after that.
    ///
    /// The Watch doesn't depend on this arriving: it gets the state with the answer to anything it sends. A failure here is tried again whenever the session or the Watch changes.
    private func publish(_ state: RemoteState) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isWatchAppInstalled else { return }
        do {
            let context = state.applicationContext
            try session.updateApplicationContext(context)
            noteSent(RemoteCoding.encode(state).count)
        } catch {
            print("[Watch] Couldn't publish the camera's state: \(error.localizedDescription)")
        }
    }

    private func watchDidChange() {
        isWatchPaired = WCSession.default.isPaired
        publish(currentState())
    }

    // MARK: - Requests

    /// Reads a message from the Watch, does what it asks, and returns the answer ready to send.
    private func answerData(to messageData: Data) async -> Data {
        guard let message = RemoteCoding.decode(RemoteMessage.self, from: messageData) else {
            // Most likely the Watch is running a different build of the app.
            print("[Watch] Couldn't read a message from the Watch (\(messageData.count) bytes)")
            return RemoteCoding.encode(RemoteAnswer(number: 0)) // answers nothing the Watch is waiting for
        }
        // Said at the 1st, 2nd, 4th, 8th… message in a row, so a long silence doesn't fill the console.
        if message.unanswered > 0, message.unanswered.nonzeroBitCount == 1 {
            let sent = sentByMinute.values.reduce(into: (messages: 0, bytes: 0)) { total, minute in
                total.messages += minute.messages
                total.bytes += minute.bytes
            }
            print("[Watch] The Watch got no answer to its last \(message.unanswered) message(s). Sent in the last 10 minutes: \(sent.messages) messages, \(sent.bytes / 1000) KB. Allowance left: \(Int(allowance.remaining / 1000)) KB")
        }
        let data = RemoteCoding.encode(await answer(message))
        noteSent(data.count)
        return data
    }

    /// Counts something sent to the Watch against the allowance.
    private func noteSent(_ count: Int) {
        allowance.spend(count)
        let minute = Int(Date.now.timeIntervalSinceReferenceDate / 60)
        sentByMinute = sentByMinute.filter { $0.key > minute - 10 }
        sentByMinute[minute, default: (0, 0)].messages += 1
        sentByMinute[minute, default: (0, 0)].bytes += count
    }

    private func answer(_ message: RemoteMessage) async -> RemoteAnswer {
        var answer = RemoteAnswer(number: message.number)
        switch isOutOfDate(message) ? nil : message.request {
        case .frame(let maxPixelSize, let hasFrame):
            // A Watch that says its last message went unanswered isn't hearing back, so a frame would be wasted on it.
            if message.unanswered == 0 {
                (answer.frame, answer.wait) = await frame(maxPixelSize: maxPixelSize, isNeeded: !hasFrame)
            }
        case .startLiveView:
            manager.startLiveView()
        case .setISO(let name):
            if let iso = manager.availableISOs.first(where: { $0.name == name }) {
                manager.setISO(iso)
            }
        case .setShutterSpeed(let name):
            if let speed = manager.availableShutterSpeeds.first(where: { $0.name == name }) {
                manager.setShutterSpeed(speed)
            }
        case .fireShutter(let fireDate):
            manager.triggerShutter(at: fireDate, focusLead: timerFocusLead)
        case .cancelShutter:
            manager.cancelShutter()
        case .setShutterMode(let mode):
            shutterMode = mode
        case nil:
            break
        }
        // Whatever the Watch asked for, it gets the state back if the one it has isn't current: because of what it just asked, or because of anything that changed here since.
        let state = currentState()
        if state.revision != message.stateRevision {
            answer.state = state
        }
        return answer
    }

    /// Whether a message's request has arrived too late to act on. A frame is worth sending whenever it's asked for.
    private func isOutOfDate(_ message: RemoteMessage) -> Bool {
        guard let request = message.request else { return false }
        if case .frame = request { return false }
        let delay = Date.now.timeIntervalSince(message.sent)
        guard delay > Self.requestLifetime else { return false }
        print("[Watch] Ignored \(request): it arrived \(delay.formatted(.number.precision(.fractionLength(1)))) s after it was sent")
        return true
    }

    // MARK: - Frames

    /// The newest live view frame as a JPEG if the Watch is due one, and how long after asking it should ask again.
    ///
    /// There's no frame when it's too soon for another, or when the Watch already has this one at this size (unless it `isNeeded` regardless, because the Watch has nothing on screen).
    private func frame(maxPixelSize: Int, isNeeded: Bool) async -> (jpeg: Data?, wait: TimeInterval) {
        let asked = Date.now
        let interval = 1 / feedFrameRate
        guard let image = manager.liveViewImage else { return (nil, interval) }
        if !isNeeded {
            // A little early is close enough: the Watch times its requests from when it sent the last one.
            if asked < nextFrameDate - 0.02 {
                return (nil, nextFrameDate.timeIntervalSince(asked))
            }
            if let lastSentFrame, lastSentFrame.image === image, lastSentFrame.maxPixelSize == maxPixelSize {
                return (nil, interval)
            }
        }
        lastSentFrame = (image, maxPixelSize)
        let size = Int(Double(maxPixelSize) * (0.4 + 0.6 * feedQuality))
        let jpeg = await Self.jpegData(for: image, maxPixelSize: size, quality: 0.2 + 0.25 * feedQuality)

        // The next frame is due one frame interval on, or later if the reserve has run out: then once this one has been paid for.
        var wait = interval
        if staysWithinAllowance {
            wait = max(wait, allowance.delay(afterSpending: jpeg?.count ?? 0))
        }
        nextFrameDate = asked + wait
        return (jpeg, wait)
    }

    /// Draws the frame at the size the Watch asked for and compresses it, off the main actor.
    ///
    /// The frame is redrawn rather than handed to ImageIO to scale: ImageIO leaves some pixel formats (16-bit ones, like the frame rate test's) at full size.
    @concurrent
    private nonisolated static func jpegData(for image: CGImage, maxPixelSize: Int, quality: Double) async -> Data? {
        let scale = min(1, Double(maxPixelSize) / Double(max(image.width, image.height)))
        guard let context = CGContext(
            data: nil,
            width: Int(Double(image.width) * scale),
            height: Int(Double(image.height) * scale),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))

        let data = NSMutableData()
        guard let scaledImage = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, scaledImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

// MARK: - WCSessionDelegate

extension WatchLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        Task { @MainActor in
            self.watchDidChange()
        }
    }

    /// A Watch was paired or unpaired, or the Watch app was installed or removed.
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.watchDidChange()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.watchDidChange()
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The iPhone switched to another Watch; the session has to be activated again for the new one.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession, didReceiveMessageData messageData: Data, replyHandler: @escaping (Data) -> Void) {
        // WatchConnectivity lets the reply be made from any thread; its header just doesn't say so.
        nonisolated(unsafe) let replyHandler = replyHandler
        Task { @MainActor in
            replyHandler(await self.answerData(to: messageData))
        }
    }
}
#endif
