import Foundation

// What Obscura on iPhone and Obscura on Apple Watch say to each other over WatchConnectivity. Compiled into both apps.
//
// The Watch drives the conversation. Everything it sends is a `RemoteMessage`: a request, if it wants something done, and
// the revision of the `RemoteState` it holds. The iPhone answers each with a `RemoteAnswer`: a frame, if one was asked for,
// and its state whenever the Watch's copy isn't current. So whatever has happened to the Watch's picture of the camera, the
// next answer puts it right.
//
// The iPhone also keeps its latest state in the application context. The Watch shows that when its app launches, until the
// first answer arrives. After that a new context is only its cue to ask: a context can arrive late, behind an answer that
// is newer than it, so showing it as it comes would put old values back.

// MARK: - Connection State

enum ConnectionState: String, Codable, Sendable {
    case disconnected
    case connecting
    case connected
    case error
}

// MARK: - Shutter Mode

/// When the shutter button on Apple Watch fires the camera. Chosen by holding the button on the Watch, or in Settings on iPhone.
enum WatchShutterMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case immediate
    case timer

    var id: Self { self }

    /// Seconds the Watch counts down before it tells the iPhone to fire.
    var countdown: Int {
        switch self {
        case .immediate: 0
        case .timer: 5
        }
    }

    var title: String {
        switch self {
        case .immediate: "Fire Immediately"
        case .timer: "5-Second Timer"
        }
    }
}

// MARK: - Shutter Activity

/// What the shutter is up to, on the iPhone and, through `RemoteState`, on the Watch.
enum ShutterActivity: Codable, Equatable, Sendable {
    case idle
    /// A timer is running, and the camera fires at this time.
    case waiting(until: Date)
    /// The camera has been told to fire and hasn't finished: it's focusing, exposing, or writing the picture.
    case firing
}

// MARK: - State

/// The active camera as the iPhone sees it, plus the one setting the two apps share.
struct RemoteState: Codable, Equatable, Sendable {
    /// A number the iPhone picks whenever anything else here changes. Every message from the Watch says which one it has, and that is how the iPhone knows when to send the state again. It's picked at random rather than counted up, so an iPhone app that has been relaunched can't reuse a number the Watch still holds for something else.
    var revision: UInt32 = 0
    var connection = ConnectionState.disconnected
    var isLiveViewActive = false
    /// The feed is shown flipped horizontally on iPhone, so the Watch flips it too.
    var isFeedMirrored = false
    var canTriggerShutter = false
    var iso = "---"
    var shutterSpeed = "---"
    /// The values the camera accepts right now, by name, in the order the iPhone lists them.
    var availableISOs: [String] = []
    var availableShutterSpeeds: [String] = []
    var shutterMode = WatchShutterMode.immediate
    var shutter = ShutterActivity.idle
    /// How many pictures the camera has taken, and how many attempts have failed, since the iPhone app launched. Counted so that each one can be noticed as it happens.
    var picturesTaken = 0
    var picturesFailed = 0
}

extension RemoteState {
    private static let contextKey = "state"

    var applicationContext: [String: Any] {
        [Self.contextKey: RemoteCoding.encode(self)]
    }

    init?(applicationContext: [String: Any]) {
        guard let data = applicationContext[Self.contextKey] as? Data,
              let state = RemoteCoding.decode(RemoteState.self, from: data) else { return nil }
        self = state
    }
}

// MARK: - Requests

/// What the Watch asks of the iPhone.
enum RemoteRequest: Codable, Sendable {
    /// The newest live view frame as a JPEG, scaled down so its longer side is at most `maxPixelSize`.
    ///
    /// The answer has no frame when there's nothing to send: no frame yet, or the Watch already has this one at this size. `hasFrame` is false while the Watch has nothing on screen, so it's sent the current frame regardless.
    case frame(maxPixelSize: Int, hasFrame: Bool)
    case startLiveView
    /// ISO and shutter speed are picked by the names in `RemoteState`.
    case setISO(String)
    case setShutterSpeed(String)
    /// Take a picture at this time. With the timer the Watch sends this as the countdown starts, not as it ends, and the iPhone holds it: that way the picture is on time however long the message takes.
    case fireShutter(at: Date)
    /// Call off a picture the iPhone is holding for the timer.
    case cancelShutter
    case setShutterMode(WatchShutterMode)
}

// MARK: - Messages

/// What the Watch sends the iPhone.
struct RemoteMessage: Codable, Sendable {
    /// Counts up from 1. The answer carries it back, so the Watch can tell which message it answers whichever way it arrives.
    var number: Int
    /// What the Watch wants done. Without one, the message only checks that the Watch's state is current.
    var request: RemoteRequest?
    /// The revision of the state the Watch has.
    var stateRevision: UInt32
    /// When the Watch sent it. A message can sit undelivered while the iPhone app launches or the link is down, and the iPhone won't act on a request that turns up long after it was made.
    var sent = Date.now
    /// How many messages in a row before this one the Watch got no answer to. Only there to be printed on the iPhone, which can't otherwise tell that its answers aren't arriving.
    var unanswered = 0
}

/// What the iPhone answers with.
struct RemoteAnswer: Codable, Sendable {
    /// The number of the message this answers.
    var number: Int
    /// The iPhone's state, if the Watch's isn't current.
    var state: RemoteState?
    /// A JPEG of the newest live view frame, when one was asked for, it's time for one, and the Watch doesn't have it yet.
    var frame: Data?
    /// For a frame request: how many seconds after sending that request the Watch should send the next. The iPhone sets the feed's pace this way.
    var wait: Double?
}

/// Messages, answers, and the state in the application context all travel as binary property lists, which carry a frame's bytes as they are.
enum RemoteCoding {
    static func encode(_ value: some Encodable) -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return (try? encoder.encode(value)) ?? Data()
    }

    static func decode<Value: Decodable>(_ type: Value.Type, from data: Data) -> Value? {
        try? PropertyListDecoder().decode(type, from: data)
    }
}
