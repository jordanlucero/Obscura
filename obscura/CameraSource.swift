import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// A camera Obscura can show: a Canon EOS body driven over PTP, or a system camera (capture card, webcam, built-in camera) shown through AVFoundation.
struct CameraDescriptor: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// A Canon EOS body over USB PTP: full control (ISO, Tv, focus, shutter).
        case canon
        /// A camera AVFoundation exposes. View-only: ISO, Tv, and focus are unavailable; the shutter grabs a still frame from the feed.
        case system
        /// The simulated camera from Settings → Debug.
        case debug
    }

    /// Unique among the cameras connected right now; used for selection.
    let id: String
    /// Stable across launches (as far as the platform allows); used to remember per-camera settings such as mirroring.
    let settingsKey: String
    let name: String
    let kind: Kind

    var supportsExposureControls: Bool { kind != .system }
    var supportsFocus: Bool { kind != .system }
}

/// Which optional features a platform gets.
enum PlatformFeatures {
    /// System cameras, the Cameras menu, and the View → Hide Controls command: Mac and iPad only. iPhone and Vision Pro use regular (Canon USB) mode, with Mirror Feed in Settings instead.
    static var hasMenuBar: Bool {
        #if os(macOS)
        true
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    static var supportsSystemCameras: Bool { hasMenuBar }
}

/// UserDefaults keys for user settings. Everything here is a plain value, a string array, or a bookmark — no other persistence.
enum SettingsKey {
    static let showsSystemCameras = "showsSystemCameras"
    static let excludesBuiltInCameras = "excludesBuiltInCameras"
    static let savesStillsToFolder = "savesStillsToFolder"
    static let stillsFolderBookmark = "stillsFolderBookmark"
    /// `[String]` of `CameraDescriptor.settingsKey`s whose feed is flipped horizontally.
    static let mirroredCameras = "mirroredCameras"
    /// Lets the camera layer ignore the safe area (status bar, home indicator). Shown to people as "Fill Entire Display".
    static let cameraViewIgnoresSafeArea = "cameraViewIgnoresSafeArea"
    /// Raw value of the `WatchShutterMode` the shutter button on Apple Watch uses (iPhone only).
    static let watchShutterMode = "watchShutterMode"
    /// Seconds before the Watch's timer ends at which the camera starts focusing (iPhone only).
    static let watchTimerFocusLead = "watchTimerFocusLead"
    /// The Watch feed's frame rate and image quality as set with the sliders in a debug build (iPhone only). A release build ignores them.
    static let watchFeedFrameRate = "watchFeedFrameRate"
    static let watchFeedQuality = "watchFeedQuality"
}
