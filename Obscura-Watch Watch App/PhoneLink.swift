import WatchConnectivity
import WatchKit
import ImageIO

/// The Watch's side of the link to Obscura on iPhone (see `WatchRemote.swift` for what the two apps say to each other).
@Observable
final class PhoneLink: NSObject {
    /// The camera as the iPhone last described it. Every message sent says which revision this is, and the answer brings a newer one if there is one.
    private(set) var state = RemoteState() {
        didSet {
            if !state.isLiveViewActive { frame = nil }
        }
    }
    /// The newest live view frame.
    private(set) var frame: CGImage?
    /// Whether the session with the iPhone is up. Until it is, a moment after launch, there's nothing to go on.
    private(set) var isActivated = false
    /// Whether the iPhone can be reached right now.
    private(set) var isReachable = false
    /// Whether the iPhone is answering. It can be in reach and still not be: a message that gets no answer in time is given up on, and this stays false until an answer arrives.
    private(set) var isResponding = true

    /// The longer side, in pixels, the feed is drawn at. The iPhone scales frames down to it before sending them, so zooming in is what asks for more detail. Starts at the width of the display.
    var frameMaxPixelSize = Int(WKInterfaceDevice.current().screenBounds.width * WKInterfaceDevice.current().screenScale)

    /// How long to wait before asking for the next frame when the iPhone hasn't said. The camera makes about 15 a second.
    private static let frameInterval = 0.067

    /// How long the iPhone has to answer. It normally takes a small fraction of a second.
    #if targetEnvironment(simulator)
    private static let answerDeadline = Duration.seconds(10) // the simulator's WatchConnectivity can take several
    #else
    private static let answerDeadline = Duration.seconds(3)
    #endif

    /// Messages still waiting for their answer, by number.
    @ObservationIgnored private var waiting: [Int: CheckedContinuation<RemoteAnswer, any Error>] = [:]
    @ObservationIgnored private var messageCount = 0
    /// The highest-numbered message answered so far.
    @ObservationIgnored private var newestAnswered = 0
    /// How many messages in a row have gone unanswered.
    @ObservationIgnored private var unanswered = 0

    override init() {
        super.init()
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    // MARK: - Requests

    /// Asks the iPhone to do something. What came of it shows in the state it answers with.
    func send(_ request: RemoteRequest) {
        Task {
            await deliver(request)
        }
    }

    /// Checks that the state on show is still the iPhone's. Called whenever there's reason to doubt it: the app has come to the front, the iPhone has come into reach, or it has published a different state.
    func refreshState() {
        Task {
            await deliver(nil)
        }
    }

    /// Sends a request, or none to only check the state, and waits for the iPhone's answer. False if there wasn't one.
    @discardableResult
    func deliver(_ request: RemoteRequest?) async -> Bool {
        guard isReachable else { return false }
        do {
            try await ask(request)
            return true
        } catch {
            print("[iPhone] \(request.map { "\($0)" } ?? "A state check") wasn't answered: \(error.localizedDescription)")
            return false
        }
    }

    /// Sends a request, or none, along with the revision of the state held here, and waits for the answer, which brings the newer state if there is one. Throws if the message can't be sent or isn't answered in time.
    @discardableResult
    private func ask(_ request: RemoteRequest?) async throws -> RemoteAnswer {
        messageCount += 1
        let number = messageCount
        let message = RemoteCoding.encode(RemoteMessage(number: number, request: request, stateRevision: state.revision, unanswered: unanswered))
        return try await withCheckedThrowingContinuation { continuation in
            waiting[number] = continuation
            // WatchConnectivity calls these on a queue of its own. `@Sendable` keeps them off the main actor; without it they'd trap when called.
            WCSession.default.sendMessageData(message) { @Sendable answer in
                Task { @MainActor in self.receive(answer) }
            } errorHandler: { @Sendable error in
                Task { @MainActor in self.giveUp(on: number, error) }
            }
            // WatchConnectivity itself waits far longer than this for a reply, and a reply the iPhone couldn't send never comes.
            Task {
                try? await Task.sleep(for: Self.answerDeadline)
                self.giveUp(on: number, WCError(.messageReplyTimedOut))
            }
        }
    }

    /// Takes in an answer.
    private func receive(_ data: Data) {
        guard let answer = RemoteCoding.decode(RemoteAnswer.self, from: data) else {
            print("[iPhone] Couldn't read an answer (\(data.count) bytes)") // most likely the iPhone is running a different build of the app
            return
        }
        if let state = answer.state {
            self.state = state
        }
        unanswered = 0
        isResponding = true
        newestAnswered = max(newestAnswered, answer.number)
        waiting.removeValue(forKey: answer.number)?.resume(returning: answer)
    }

    /// Stops waiting for an answer that hasn't come, or can't.
    private func giveUp(on number: Int, _ error: any Error) {
        guard let continuation = waiting.removeValue(forKey: number) else { return } // it was answered
        // If a later message has been answered since, the iPhone is in touch and only this answer was lost.
        if number > newestAnswered {
            unanswered += 1
            isResponding = false
        }
        continuation.resume(throwing: error)
    }

    // MARK: - Frames

    /// Shows live view until cancelled.
    ///
    /// Frames are pulled: the iPhone sends one only when asked, and the next is asked for only once one has arrived. A slow link then lowers the frame rate instead of building up a delay, and nothing is sent while nobody is looking. Each answer says when to ask again, which is how the iPhone keeps the feed to a pace it can keep up (see `WatchLink`).
    func streamFrames() async {
        while !Task.isCancelled {
            do {
                let asked = ContinuousClock.now
                let answer = try await ask(.frame(maxPixelSize: frameMaxPixelSize, hasFrame: frame != nil))
                // No frame in the answer means the one on screen is still the newest, or that it isn't time for another.
                if let jpeg = answer.frame, let image = await Self.decode(jpeg), state.isLiveViewActive {
                    frame = image
                }
                try await Task.sleep(until: asked + .seconds(answer.wait ?? Self.frameInterval))
            } catch {
                // Not answered. `ContentView` keeps asking until the iPhone is back; the feed waits for that.
                try? await Task.sleep(for: .seconds(1))
                while !isResponding, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
    }

    /// Decodes the frame off the main actor, so drawing it later is only a matter of putting it on screen.
    @concurrent
    private nonisolated static func decode(_ jpeg: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }
}

// MARK: - WCSessionDelegate

extension PhoneLink: WCSessionDelegate {
    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: (any Error)?) {
        Task { @MainActor in
            self.isReachable = WCSession.default.isReachable
            // Start from what the iPhone last published, so there's something to show while its answer is on the way. It may be old: whatever it says of a picture under way is, and its revision is cleared so that the first answer always replaces it.
            if var publishedState = self.publishedState {
                publishedState.shutter = .idle
                publishedState.revision = 0
                self.state = publishedState
            }
            self.isActivated = true
            self.refreshState()
        }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in
            self.isReachable = WCSession.default.isReachable
            self.refreshState()
        }
    }

    /// A newly published state isn't shown as it comes. It can arrive late, behind an answer that's newer than it, and would put old values back. It's only the cue to ask.
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            if self.publishedState?.revision != self.state.revision {
                self.refreshState()
            }
        }
    }

    /// The state in the application context: the last one the iPhone published, including while this app wasn't running.
    private var publishedState: RemoteState? {
        RemoteState(applicationContext: WCSession.default.receivedApplicationContext)
    }
}
