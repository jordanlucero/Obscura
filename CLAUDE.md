# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build Commands

Requires Xcode 27.1 or later (the iOS 27.1 SDK) — the foldable APIs don't exist in earlier SDKs and there is no compatibility path for older Xcodes. If `xcode-select -p` still points at an older Xcode, prefix the commands with `DEVELOPER_DIR="/Applications/Xcode 27.1.app/Contents/Developer"`.

```bash
# Build for macOS
xcodebuild -project Obscura.xcodeproj -scheme Obscura -destination 'platform=macOS' build

# Build for the iPhone Duo (foldable) simulator
xcodebuild -project Obscura.xcodeproj -scheme Obscura -destination 'platform=iOS Simulator,name=iPhone Duo' build

# Build for iOS device (arm64)
xcodebuild -project Obscura.xcodeproj -scheme Obscura -destination 'generic/platform=iOS' build

# Build the iPhone app and the Watch app it embeds, for the paired simulators
xcodebuild -project Obscura.xcodeproj -scheme Obscura -destination 'platform=iOS Simulator,name=iPhone Air,OS=27.2' build
```

Any iOS build also builds the Watch app (`Obscura-Watch Watch App`) and embeds it; macOS and visionOS builds leave it out. To run the pair from the command line, install each product on its own simulator (`xcrun simctl install <iPhone udid> …/Debug-iphonesimulator/Obscura.app`, `xcrun simctl install <Watch udid> "…/Debug-watchsimulator/Obscura-Watch Watch App.app"`) and launch `co.jservices.obscura` and `co.jservices.obscura.watchkitapp`. Launch the iPhone app with `--terminate-running-process`: a message from the Watch can already have started it in the background, in which case launch arguments are ignored.

No external dependencies — only Apple frameworks (ImageCaptureCore, AVFoundation, CoreImage, Photos, ImageIO, SwiftUI, Foundation). No SPM packages.

No test infrastructure exists yet.

## Architecture

Canon EOS cameras communicate over USB using PTP (Picture Transfer Protocol) with Canon vendor extensions. Apple's ImageCaptureCore framework provides device discovery and raw PTP command passthrough on iPadOS/macOS. Optionally (Mac and iPad), *system cameras* — capture cards, UVC webcams, and if allowed the built-in cameras — are shown through AVFoundation.

```
SwiftUI Views
  ContentView ─── controls layered over the camera (overlay ArrangementView on iOS 27.1+, plain .overlay elsewhere)
    │  ├── cameraLayer → liveViewLayer (play button / pulsing camera / LiveViewDisplay + stop overlay)
    │  └── controlsLayer → FloatingPanel { floatingControls } (draggable .glassEffect() panel: drag handle + CameraControlsView + status)
    │
    ├── LiveViewDisplay ─── shows CGImage or ContentUnavailableView (platform-aware USB text)
    └── CameraControlsView ─── ISO picker, shutter button, Tv picker (no own background)
       │
  CameraCommands ─── menu bar (Mac/iPad): View → Hide Controls, Cameras menu
       │
  CameraManager (@Observable — discovery, active camera, connection, settings, state) ─── WatchLink (iPhone only: answers the Watch app over WatchConnectivity)
       │                                        │
  CanonPTPService (PTP encoding, Canon ops)   SystemCameraSession (AVCaptureSession + preview layer)
       │                                        │
  ICDeviceBrowser / ICCameraDevice            AVCaptureDevice.DiscoverySession
                                              StillFrameSaver (JPEG → Photos or bookmarked folder)
```

**CameraSource** — `CameraDescriptor` (one entry in the Cameras menu: `id` unique among connected cameras, `settingsKey` stable across launches for per-camera settings, `kind` `.canon` / `.system` / `.debug`), `PlatformFeatures` (`hasMenuBar` / `supportsSystemCameras`: Mac and iPad only, decided at runtime on iOS via the idiom), and `SettingsKey` (UserDefaults keys).

**CameraManager** — Central state manager. Owns the `ICDeviceBrowser`, handles device discovery (filters for Canon USB vendor ID `0x04A9`), manages connection lifecycle, and drives the UI via `@Observable`. Exactly one camera is *active* at a time (`activeCameraID`); only the active Canon body gets a PTP session (opening one puts it in remote mode and blanks its screen), and switching closes the old session first. `sessionDevice` is the body we asked to open — ImageCaptureCore callbacks from any other device are stale and ignored, and async PTP setup checks `ptpService === service` before writing state. When the active camera disappears, `reconcileActiveCamera()` falls back to the first available one. User settings (`showsSystemCameras`, `excludesBuiltInCameras`, `savesStillsToFolder`, mirrored cameras, stills folder bookmark) are plain properties that write through to UserDefaults — no other persistence. Delegates are `nonisolated` with `Task { @MainActor in }` dispatch for Swift 6 concurrency. The shutter goes through `triggerShutter(at:focusLead:)` for every kind of camera, described under *Shutter* below. Has a `#if DEBUG` preview factory (`CameraManager.preview(state:cameraName:isLiveViewActive:)`) for SwiftUI previews.

**CanonPTPService** — Builds PTP command containers (12-byte header: length + type + opcode + transaction ID, all little-endian), sends them via `requestSendPTPCommand`, and parses responses. The completion handler returns data-in payload as the *first* parameter and PTP response container as the *second* — this is counterintuitive and was discovered empirically.

**SystemCameraSession** — One `AVCaptureSession` per active system camera, configured and started on its own queue. The feed is drawn by `AVCaptureVideoPreviewLayer` for low latency. **The session owns its single preview layer for its whole life** (created in the `@MainActor` init, before the session runs); `SystemCameraPreview` (NS/UIViewRepresentable) only re-parents that layer as a sublayer. Never create a preview layer per view: attaching a new preview layer to a *running* session forces a capture-graph reconfiguration in the camera server, which hung the Mac app for ~1 s and destabilized an M4 iPad Pro when toggling Hide Controls (traced in Instruments: `-[AVCaptureSession _addVideoPreviewLayer:]` / `AVCaptureConnection initWithInputPort:videoPreviewLayer:` on the main thread). A video data output sits alongside, but its connection is enabled only until the first frame (ends the warming-up state) and while a still is being grabbed, then switched off again on the session queue if nothing is waiting; the `CIContext` is created lazily on the first grab. On iPad it enables multitasking camera access and uses a `RotationCoordinator` (owned by the session; `applyPreviewRotation()` is re-run after start because the preview connection only exists then) to keep built-in cameras level. visionOS has no preview layer, so the preview is a stub there (system cameras are never enabled on visionOS).

**StillFrameSaver** — Encodes grabbed frames as JPEG and saves them to the Photos library (add-only access) or to a user-chosen folder stored as a security-scoped bookmark (`.withSecurityScope` on macOS, `.minimalBookmark` on iOS), with `NSFileCoordinator` writes and `Obscura <date> at <time>.jpg` names.

**CanonPTPConstants** — Single source of truth for Canon PTP operation codes, property codes, ISO/shutter speed value mappings (APEX-based hex codes), and `Data` extension helpers for little-endian serialization. (`ConnectionState` lives in `Shared/WatchRemote.swift`, because the Watch app needs it too.)

**WatchLink** (iPhone only, `#if os(iOS)`; `WCSession.isSupported()` is false on iPad) — The iPhone's side of the Watch companion, described under *Apple Watch Companion* below. Created in `obscuraApp.init`, not with the window, because a message from the Watch can launch the app in the background before there is a scene. Reaches `SettingsView` through the environment as an optional.

## UI / Interaction Design

**Layout**: Live view with a floating controls panel layered over it (`ContentView.cameraAndControls`). No top bar — status info lives inside the floating panel.

**Live view states** (in `ContentView.liveViewLayer`):
1. **No camera** → `LiveViewDisplay` shows `ContentUnavailableView` with platform-specific USB text (Mac/iPhone/iPad/Vision Pro, via `#if os()` + `UIDevice.current.userInterfaceIdiom`)
2. **Connected, live view off** → large `play.fill` button in `.glassEffect()`
3. **Live view warming up** (active but no frames yet) → pulsing `camera.fill` symbol (`.symbolEffect(.pulse)`). For a system camera the symbol sits over the preview layer until `hasSystemFrame`
4. **Live view streaming** → `LiveViewDisplay` (Canon/debug JPEG frames) or `SystemCameraPreview` (system camera), with a `stop.fill` glass button overlaid on iOS

**Mirroring** — "Mirror Feed" flips the displayed feed horizontally (`.scaleEffect(x: -1)`); display only, captures and grabbed stills are saved unflipped. Remembered per camera by `CameraDescriptor.settingsKey` in a UserDefaults string array: Canon = serial number on macOS (`ICDevice.serialNumberString` is macOS-only), else model name + USB product ID; system = `AVCaptureDevice.uniqueID`. Mac/iPad toggle it in the Cameras menu; iPhone and Vision Pro have a Mirror Feed toggle in Settings instead (deliberately not shown on iPad).

**Shutter** — one path for the panel's button, the File menu, and Apple Watch: `CameraManager.triggerShutter(at:focusLead:)`, which takes a picture now or at a date.
- `shutterActivity` (`ShutterActivity`, in `Shared/WatchRemote.swift`) is `.idle`, `.waiting(until:)` while a timer runs, or `.firing` from the moment the camera is told to fire until it has the picture. Only one picture is under way at a time; a second request is dropped
- Each one ends in `picturesTaken` or `picturesFailed` going up by one (a failure also sets `errorMessage`). They are counters, not a last result, so views and the Watch can notice each outcome with `onChange`
- While it isn't idle a bare `ProgressView` stands in the shutter button's place: no ring around it. The two swap with `AnyTransition.symbolReplace` (`Shared/SymbolReplaceTransition.swift`) under a `.bouncy` animation, which looks like an SF Symbol's down-up replace: the old one shrinks and blurs away, the new one grows out of the same spot and overshoots a little. It is the system's `.blurReplace(.downUp)` with a further scale to 0.5; on its own the system transition scales too little for the bounce to show. The button isn't disabled meanwhile (that would dim the spinner); `triggerShutter` ignores the press. On a Canon body that covers focusing, the exposure, and writing the picture (about 1 s on an EOS RP at fast shutter speeds; longer with a slow lens or a long exposure)
- The end of a Canon picture comes from the camera's events (see *Shutter Trigger*). A system camera's is the still being saved; the debug camera pretends to take one second
- `cancelShutter()` calls off a picture that's still `.waiting`. It sets the activity to idle at once, not when the task unwinds, so whoever asks next (the Watch's answer) sees it. A cancelled task reports nothing
- Only the Watch asks for timed pictures. The main app has no timer of its own

**Menu bar (Mac and iPad, `CameraCommands`)**:
- *File → Fire Shutter* — calls `triggerShutter()`, same as the panel's shutter button (Canon capture, or a still frame from a system camera); disabled per `canTriggerShutter`
- *View → Hide Controls / Show Controls* (⌥⌘T) — removes only the controls layer (an `if` inside the `ArrangementView` primary / `.overlay`) so only the camera feed shows. The camera layer must keep its place in the hierarchy — don't switch between different containers, or it gets rebuilt. App-level `@State`, intentionally **not** persisted: on iPad the panel's ••• menu is the way into Settings
- *Cameras* — inline picker of available cameras (Canon first, then system cameras), Mirror Feed toggle for the active camera, Start/Stop Live View (⌘L, the only way to stop the feed on Mac with controls hidden)
- iPhone has no Cameras menu and uses regular mode only; with several Canon bodies it takes the first one

**System cameras (Mac and iPad, Settings → Cameras → Show System Cameras, off by default)**:
- *Exclude Built-In Cameras* (on by default) limits discovery to `.external` devices; off adds the FaceTime camera, Continuity Camera and Desk View (Mac) or the iPad's wide/ultra-wide cameras
- ISO, Tv and focus stay in the panel but are disabled; the shutter button grabs a still frame from the feed (saved to Photos, or to a folder when *Save to Folder* is on), with a white flash on success (peak 0.3 opacity; with Dim Flashing Lights on — read via MediaAccessibility's `MADimFlashingLightsEnabled()`, since SwiftUI has no environment value for it and the system only dims video — a 0.1 fade in and out instead)
- The stills folder row is always shown in Settings and grayed out while *Save to Folder* is off
- The list follows `AVCaptureDevice.wasConnected/wasDisconnectedNotification`

**Floating controls panel** (`ContentView.floatingControls`):
- Wrapped in `.glassEffect()` (liquid glass). `CameraControlsView` has no background of its own.
- Drag handle capsule at top as visual affordance
- Hosted by the generic `FloatingPanel` container (`FloatingPanel.swift`), which owns dragging, snapping, and layout
- Draggable from anywhere on the panel that isn't a control (`.contentShape(.capsule)`) via `DragGesture(minimumDistance: 10)` — `minimumDistance` prevents stealing taps from buttons/menus inside the panel
- Placement is never an absolute point: it's `.docked(FloatingPanelDock)` (six docks: top/bottom × left/center/right, default bottom-center) or `.free(UnitPoint, extendsOutsideSafeArea:)` (a 0...1 fraction of the panel's available travel). Both are re-resolved against the container on every layout, so the panel always stays fully visible through window resizes
- On release: a flick throws it to the dock it's heading toward; a drop past the safe area is kept there (clamped to the container); a drop within 64pt of a dock snaps to it; anything else stays where it was dropped
- Geometry comes from two nested `GeometryReader`s, not the screen or window scene: the outer one stays inside the safe area and supplies `safeAreaInsets`; the inner one has `.ignoresSafeArea()` and supplies the full container size and coordinate space. Both are needed — a reader that ignores the safe area reports zero insets (verified on iOS 27.1). If the safe area is narrower than the panel, the panel is scaled down to fit (min 0.5×)
- The container is forced left-to-right (content gets its real layout direction back) so drags, positions, and fold frames are all in physical coordinates

**Foldable support (iPhone Duo, iOS 27.1+)**:
- Apple's terms: the fold is a *division* that splits the display into *regions*
- `ContentView.cameraAndControls` is an `ArrangementView { controlsLayer } secondary: { cameraLayer }` with `.arrangementViewStyle(.overlay.axes([.horizontal, .vertical]))`. Flat, the controls stay layered over the camera; partly folded, the system gives each layer its own region on either side of the fold
- **Both layers must set `.overlayArrangementEdge(_:)`** — camera `.top` / `.leading`, controls `.bottom` / `.trailing` (constants on `ContentView`). Measured on the iOS 27.1 beta: with no edges set the defaults happen to be controls-bottom / camera-top, but setting an edge on only one layer puts *both* in the same region
- Measured in tabletop posture (horizontal fold) on the Duo's 669×951pt inner display: the regions exclude the division's frame (40pt tall: a zero-height fold with 20pt margins each side); the top region has an 82pt top safe-area inset for the status bar and the bottom one 34pt for the home indicator; `.ignoresSafeArea()` stays within a layer's own region. `overlayArrangementZIndex` is 1 (controls) / 0 (camera) when layered and 0 for both when split. The vertical-fold (book) posture has not been observed yet
- `FloatingPanel` additionally reads `proxy.reservedRegions(kind: .division)` and, if an active fold crosses its own container, confines the panel to the controls' side. Under the arrangement view the fold only ever borders the panel's region, so this is a safety net. The fold itself is a hard limit; the clearance around it is treated like safe area
- `ReservedRegion.frame` *includes* its `margins` (per UIKit's `UIViewReservedRegion.h`); the fold proper is the frame inset by the margins. A flat device still has the fold as an inactive region — filter on `isActive`
- The APIs are iOS-only for now (Xcode 27.1's macOS and visionOS SDKs are still 27.0 and lack them) and the deployment target is iOS 26, so each use sits behind `#if os(iOS)` plus `if #available(iOS 27.1, *)`, with the plain overlay as the fallback. Signatures and doc comments can be read from the SDK's `SwiftUICore.swiftinterface` / `.swiftdoc`
- Simulator: `xcrun simctl io <udid> screenshot --display=1` captures the Duo's outer display and `--display=3` the inner one. There is no CLI way to open, fold, or rotate the simulated device — ask the user to set the posture

**Camera view ignores safe area** — `@AppStorage(SettingsKey.cameraViewIgnoresSafeArea)`, read by `ContentView.cameraLayer`; lets the camera layer extend under the status bar / home indicator. People see it as *Fill Entire Display* in Settings → Feed on every platform (keep "safe area" naming in code, the friendly name in UI). Can be set for one launch with `-cameraViewIgnoresSafeArea YES`.

**Settings layout** — Mac/iPad: *Cameras* section (Show System Cameras; when on: Exclude Built-In Cameras, Save Captures to Folder, Folder row; footer only while system cameras are shown), then *Feed* (Fill Entire Display). iPhone/Vision Pro: *Feed* only (Mirror Horizontally + Fill Entire Display). Mirroring is never in Settings on Mac/iPad — it's in the Cameras menu. An iPhone with a paired Apple Watch (`WCSession.isPaired`) also gets an *Apple Watch* section: a Shutter picker between Fire Immediately and 5-Second Timer, and, while the timer is chosen, a *Start Focusing Early* stepper (`WatchLink.timerFocusLead`: off to 5 s in 0.25 s steps, off by default) with a footer saying what it does.

**Live view keeps the device awake** (iOS) — `ContentView` sets `UIApplication.shared.isIdleTimerDisabled` to `isLiveViewActive`. Once an iPhone locks, the app is suspended and the feed stops, on the iPhone and on Apple Watch.

**Debug settings** (Settings → Debug, `#if DEBUG` only, every platform): two toggles for the one simulated camera named "Debug", which differ only in its feed (`DebugFeed`, set with `CameraManager.setDebugFeed(_:)`). Turning one on turns the other off. Not persisted across launches, but `-debugFeed still` / `-debugFeed frameRateTest` as a launch argument starts in one.
- *Debug Camera* (`.still`) — a static asset-catalog image
- Either one "takes" a picture in one second, so the shutter spinner and the Watch's confirmation can be seen without a camera
- On iPhone there is also *Debug: Apple Watch Feed*: sliders for the feed's frame rate (1 to 15) and image quality, a switch for staying within the sending allowance (back on at every launch), and a button that puts all three back to what a release build uses. See *Apple Watch Companion*
- *Frame Rate Test* (`.frameRateTest`) — that image redrawn 15 times a second with the frame's number, a clock, and a bar that crosses the picture every two seconds (`FrameRateTestFrame`, drawn with `ImageRenderer`). Made for judging the feed on Apple Watch: skipped numbers are frames that never arrived, and the Watch's clock read next to the iPhone's is the delay. `ImageRenderer` produces 16-bit extended sRGB images, unlike a camera's 8-bit frames

**SwiftUI previews**: `ContentView` has an injectable `init(cameraManager:)` and three named previews: "No Camera", "Connected — Live View Off", "Live View Warming Up". Uses `CameraManager.preview(state:cameraName:isLiveViewActive:)` factory (DEBUG only) — previews that call it must sit inside `#if DEBUG`, or Release builds fail.

## Apple Watch Companion

A remote for the iPhone app: the camera's feed, ISO, shutter speed, and the shutter. One screen, no navigation. It only works while Obscura is open on the iPhone with a camera connected; the Watch never talks to the camera.

**Files** — `Shared/WatchRemote.swift` is compiled into both apps and defines everything they say to each other. `Shared/SymbolReplaceTransition.swift`, the shutter button's swap, is in both too. iPhone: `obscura/WatchLink.swift`. Watch (`Obscura-Watch Watch App/`): `PhoneLink` (the link), `ContentView` (states, controls, shutter timer), `FeedView` (zoom and pan), `ValuePicker` (the three sheets).

**Protocol** (WatchConnectivity; the Watch drives it):
- Everything the Watch sends (`sendMessageData`) is a `RemoteMessage`: an optional `RemoteRequest` (`frame`, `startLiveView`, `setISO`, `setShutterSpeed`, `fireShutter(at:)`, `cancelShutter`, `setShutterMode`), the `revision` of the `RemoteState` it holds, the time it was `sent`, and a `number` that the answer carries back. The iPhone answers with a `RemoteAnswer`: a JPEG for a frame request (none when the Watch already has that frame at that size), and its state whenever the Watch's revision isn't the current one. Both travel as binary property lists (`RemoteCoding`), which carry the JPEG's bytes as they are
- **iOS limits how much can be sent to the Watch, and this is what the whole design now works around.** About 10 MB through WatchConnectivity in ten minutes; past that every send from the iPhone fails until the ten minutes are up: replies, plain messages, and the application context alike. Nothing tells the app. The Watch's own messages keep arriving and being carried out (they're tiny), so the camera still fires and takes settings while the Watch hears nothing back. Quitting either app changes nothing, since the count is the system's
- Measured on an iPhone Duo and Apple Watch Ultra 4 (iOS 27.3), from the iPhone's console: live view on at 17:17:05; 988 answers, 8.96 MB (about 9 KB each at the old settings), in 85 seconds; first failure at 17:18:30; still failing at 17:23:26; working again at about 17:26:40, ten minutes after the first message of the run. The failure is only a line WatchConnectivity prints, `… failed due to WCErrorCodeGenericError -> IDSErrorTypeUnknownError -> com.apple.ids.idssenderrordomain:47`; an `errorHandler` gets `WCErrorDomain` 7001 over `com.apple.identityservices.error` 200 over `com.apple.ids.idssenderrordomain` 47. An earlier failure came at an estimated 9.5 MB
- What it is, as far as can be told: `identityservicesd` has an `IDSMessagingRateLimiter` with server-set values named `ids-messaging-ratelimiter-window-sec`, `-counts-per-window`, and `-urgent/default/sync-window-size-mb` (strings in the macOS copy of the daemon; the values themselves couldn't be read out). Code 47 isn't documented anywhere findable, and there is no public entitlement for it. Whether it's bytes or messages that run out isn't proven: both were near a round number (about 1,000 messages). Bytes is the working assumption, because the Watch sent as many messages and was never stopped. If a block ever comes with few bytes sent, it's the count
- `WatchLink.Allowance` keeps what's sent under that: a reserve of 2.5 MB to spend freely, refilled at 9 KB a second, with each message taken to cost 800 bytes on top of its contents (a guess that makes the measured total come to 10 MB). In any ten minutes that's at most 7.9 MB. Every answer and every published context is counted (`noteSent`). When the reserve runs out, frames go only as often as the refill pays for them. A release build always does this; a debug build can turn it off to see the system's limit for itself
- The Watch gives up on a message that isn't answered within `PhoneLink.answerDeadline` (3 s on a device, 10 in the simulator; WatchConnectivity itself waits far longer, and a reply the iPhone couldn't send never comes at all). Messages and answers are numbered so each answer finds its message. A give-up doesn't count if a later message has been answered since: then only that one answer was lost
- `PhoneLink.isResponding` goes false when a message goes unanswered and true on the next answer. While it's false `ContentView` asks again after 1, 2, 4, then every 8 seconds, with a bare state check, and the frame loop waits. What the Watch shows meanwhile is under *Watch UI*
- For a while the Watch could also ask to be answered with a message instead of a reply, on the theory that only replies were failing. They fail together, so that's gone
- **The iPhone doesn't act on a request that arrives more than 2 seconds after it was sent** (`WatchLink.requestLifetime`, `isOutOfDate`). Messages can sit undelivered while the iPhone app launches or the link is down, and then all arrive at once; a camera that fires or changes a setting long after the tap is worse than one that doesn't. The limit is shorter than the Watch's `answerDeadline`, so a request the Watch has given up on is never carried out. A timed picture counts from when it was sent too, not from when it's due. Frame requests and state checks are always answered. The two clocks are taken to agree
- **The shutter is confirmed, not assumed.** `RemoteState` carries the iPhone's `shutter` activity and its `picturesTaken` / `picturesFailed` counters. The Watch's button spins from the press until the activity is idle again, and the wrist is tapped (`.success` or `.error`) only when one of the counters goes up for a picture that was asked for from the Watch. A request the iPhone didn't answer, or answered without taking up (too late, or the camera can't fire), counts as a miss straight away
- **The timer runs on the iPhone.** The Watch sends `fireShutter(at:)` at the press, with the date the picture is due, and the iPhone holds it (`shutter == .waiting(until:)`). The picture is on time however long the message took, and the Watch's countdown is only a display of that date. `cancelShutter` calls it off. With *Start Focusing Early* the iPhone starts the camera focusing that long before the date
- **The Watch's state only ever comes from an answer.** While live view runs that means it's corrected within one frame request; otherwise `PhoneLink.refreshState()` asks with an empty message when the session activates, the iPhone comes into reach, the app comes to the front, or a new application context arrives
- The iPhone also publishes its state as the application context (`WatchLink.publish`, from an `Observations` loop and again on every session, Watch-state and reachability change). The Watch shows it once, at launch, until the first answer arrives, with its shutter set to idle and its revision cleared: it can be old (a Watch relaunched during a block used to come up with the spinner of a picture long since taken). After that a new context is only the cue to ask. A context must not be applied as it comes: it can arrive behind an answer that's newer than it. The first version did apply them, and also relied on them alone for changes made on the iPhone, with three results seen on real hardware: switching the shutter mode back and forth flipped the Watch to the older value; a publish that failed (`updateApplicationContext` throws while the session isn't active or the Watch app isn't registered as installed) was never retried, so the Watch kept an old state until something else changed; and a Watch holding a stale "live view on" state polled for frames forever
- `revision` is a random `UInt32` the iPhone picks whenever anything else in the state changes (`WatchLink.currentState()`). Random, not counted, so a relaunched iPhone app can't reuse a number the Watch still holds for a different state. Fixed-width because `Int` is 32 bits on older Watches
- Failures are printed, tagged `[Watch]` on the iPhone and `[iPhone]` on the Watch. A message or answer that can't be decoded most likely means the two apps are different builds. Each message says how many before it went `unanswered`, so the iPhone's console shows when its answers aren't arriving, which it has no other way to know. It prints at the 1st, 2nd, 4th, 8th… in a row, with the messages and kilobytes sent in the last ten minutes and what's left of the allowance: the numbers needed to tell whether the limit has moved
- ISO and shutter speed travel as their display names, so the Watch needs none of the Canon tables
- `WatchShutterMode` (immediate, or a 5-second timer) is the one shared setting. It is stored on the iPhone (`SettingsKey.watchShutterMode`, owned by `WatchLink`) and changed from either side. `timerFocusLead` (`SettingsKey.watchTimerFocusLead`) is the iPhone's alone; the Watch never needs it

**Streaming** — the Watch pulls frames, so nothing queues up: a slow link lowers the frame rate, not the responsiveness.
- `PhoneLink.streamFrames()` keeps one request going at a time. Each answer carries `wait`: how long after sending that request the Watch should send the next. That is how the iPhone sets the pace: one frame interval normally, longer once the allowance's reserve is spent. (There used to be two requests in flight for a higher frame rate. With every answer costing allowance, an extra request that comes back empty is waste.)
- It only runs while the Watch app is active, the iPhone is reachable, live view is on, and no sheet covers the feed (`ContentView.isStreaming`). Nothing is encoded on the iPhone unless asked
- Each request carries the size the feed is drawn at, and `WatchLink` redraws the frame at that size into an 8-bit sRGB bitmap and compresses it as JPEG, off the main actor. It redraws rather than using `kCGImageDestinationImageMaxPixelSize` because ImageIO ignores that for 16-bit images (measured: the frame rate test's frames went out at full size, 65 KB instead of 10)
- What the feed is sent at is `WatchLink.feedFrameRate` (frames a second, at most) and `feedQuality` (0 to 1: at 1 a frame is the size the Watch asks for at 45% JPEG quality, about 9 KB on Apple Watch Ultra; at 0 it's 40% of that size at 20%). A release build uses `defaultFeedFrameRate` (10) and `defaultFeedQuality` (0.4, about 3.4 KB a frame on the 42 mm simulator). At those, a full reserve lasts roughly a minute of continuous watching on an Ultra, after which the feed settles near 2 frames a second; a look of ten seconds is paid back in about a minute. A debug build has sliders for both in Settings, stored in UserDefaults (`SettingsKey.watchFeedFrameRate` / `watchFeedQuality`, also usable as launch arguments); a release build ignores what's stored. The Watch's side of it: `FeedView.frameDetail` (0.75 of the display's pixels) and `FeedView.sharpestZoom` (1.5; zooming in asks for sharper frames only up to there)
- Closures passed to `sendMessageData` must be `@Sendable`. Otherwise they inherit the main actor and trap when WatchConnectivity calls them on its own queue

**Watch UI**:
- States, in `ContentView.cameraLayer`: nothing until the session is up, *iPhone Not Reachable*, *Obscura Is Ready* (no camera, or the iPhone app isn't open), the large play button (connected, live view off), a pulsing camera (live view on, no frame yet), then the feed
- `FeedView`: the Digital Crown zooms from the whole frame (1) to 4×, keeping the middle of the display in place. A drag pans; past the edge it stretches, and on release it settles with a spring that carries the finger's velocity (`Transaction.tracksVelocity`). A double tap zooms in on the tapped spot until the feed covers the display, or back out. A single tap shows and hides the controls
- Controls sit in the corners of the display, outside the vertical safe area: ISO top left, shutter speed bottom left, shutter bottom right. Their inset is the one watchOS gives its own corner toolbar buttons, the horizontal safe area plus `scenePadding(.horizontal)`: 9.5 pt on SE 40mm, 13 on Series 12 42mm, 16.5 on Ultra 49mm (measured in the simulators). Scene padding has no top edge on watchOS, so `ContentView.controls` reads the side inset back with `onGeometryChange` (`controlsInset`) and pads the top and bottom by the same amount. That leaves 8 to 9 pt between a control and the display's rounded edge on every model, the same clearance the system's buttons have; the interactive glass effect swells into that room when a control is pressed. A fixed 10 pt put the controls right on the corner curve on Apple Watch Ultra (corner radius about 58 pt, against 44 on Series 12 42mm and 28 on SE 40mm), and a press spilled past it
- Hiding the controls only makes them transparent. The shutter `Button` has `.handGestureShortcut(.primaryAction)` and must stay in the hierarchy for the double-tap gesture to fire it while hidden
- Holding the shutter (`.highPriorityGesture(LongPressGesture())`, which leaves an ordinary tap to the button) opens the mode sheet. In timer mode the button shows a timer glyph
- Pressing the shutter (`ContentView.pressShutter`) asks for the picture at once, due now or in 5 seconds. `pendingFireDate` holds the date until the iPhone answers, so the spinner or the countdown starts with the press; after that both follow `phone.state.shutter`. `Countdown` shows the seconds left to the date in large numbers (a `TimelineView`), with a tick on the wrist each second
- Tapping the countdown cancels: it goes at once (`isCancelling`) and comes back if the iPhone didn't hear of it
- The button has three faces (`ContentView.shutterFace`), swapped with the same `symbolReplace` transition as the iPhone's: the shutter; a bare spinner from the press until the shutter is idle again; and a question mark (`questionmark`) for 5 seconds after a picture that went unconfirmed (`isUnconfirmed`, set whenever `picturesMissed` goes up). Unconfirmed means the iPhone said it failed, the shutter came to rest without a picture, or the request wasn't answered within `PhoneLink.answerDeadline` (3 s on a device). The camera may still have fired: an unanswered request usually did arrive
- **When the iPhone stops answering** (`isOutOfTouch`): for the first 5 seconds nothing changes but the shutter button, which shows its question mark if a picture was waiting; the last frame stays up and the iPhone is asked again in the background. If it answers in that time, everything carries on. If it hasn't, the question mark stays (whatever the last state said of the shutter is out of date) and *iPhone Not Responding* is laid over the dimmed last frame, or shown on its own if there's no frame, until an answer comes. The controls stay where they are throughout
- Only the shutter face can be pressed. The other two pass `isEnabled: false` to `.handGestureShortcut(.primaryAction, isEnabled:)`, so a double tap of the fingers gets the system's own nothing-to-do response. That includes the countdown, during which the spinner is showing: the double tap doesn't cancel a timer
- The faces sit in a fixed 44 pt frame. A bare `ProgressView` on watchOS takes all the room it's offered, which once put the whole button in the middle of the display
- **Always On is turned off for the whole app** (`WKSupportsAlwaysOnDisplay` false in `Obscura-Watch-Watch-App-Info.plist`). With the wrist down the system blurs the app and shows the time, as it does for Apple's Camera Remote, and the feed picks up again when the display wakes (`scenePhase` going active restarts the stream). watchOS has no way to opt out for some states and not others: the key is the only switch, and it's read from the Info.plist. A report on Apple's forums (thread 734019, unanswered) says setting it made SwiftUI animations lag; not seen here in the simulator, not yet looked for on a Watch
- While the feed runs, every frame's answer brings the state, so the end of a picture arrives with the next frame. Without a feed (`isAskingAfterPicture`) the Watch asks every 250 ms from the time the picture is due until the shutter is idle
- `ValuePicker` is the sheet for ISO, shutter speed, and shutter mode: the current value pinned on top with a checkmark (`safeAreaBar`), an inline `Picker` opened at the current value, and a tap chooses and closes

**Testing in the simulator** (Apple Watch Series 12 42mm paired with iPhone Air):
- Simulators live in Xcode's Device Hub, not Simulator.app. The Digital Crown turns when you scroll over the crown in its picture of the Watch
- The simulator's WatchConnectivity carries about one message a second, however small. The feed updates once a second there, and that says nothing about a real Watch
- Now and then the simulator loses a reply altogether (seen twice: once as a 16-second freeze before there was a deadline, once as a give-up after it). The Watch gives up on it and asks again
- The allowance can't be reached in the simulator at one message a second. Its arithmetic was checked there with the reserve and refill cut to 30 KB and 1.5 KB/s in a scratch copy, and the not-responding flow by having the iPhone withhold replies for 40 seconds
- `xcrun simctl io <Watch udid> screenshot` can return a stale image while the feed is updating
- There is no way to send the double-tap hand gesture in the simulator
- `xcrun simctl io <udid> recordVideo` works for the Watch and is how the shutter button's animation was checked (frames pulled out with AVFoundation). Once in six swaps the first one snapped with no animation, in step with a feed frame arriving; it didn't happen again
- `simctl launch --console-pty` shows the Watch app's `NSLog` output but not its `print` output
- For a while after a cold boot or a reinstall (up to a minute), the iPhone's session isn't active and reports the Watch app as not installed. Until then, messages from the Watch neither arrive nor fail; they are all delivered at once afterwards
- Clicking a switch in the iOS simulator doesn't always toggle it; dragging it does

**On real hardware** (Apple Watch Ultra 4 with iPhone Duo): at the original settings (15 frames a second, about 9 KB each) the feed drops very few frames, and runs into the system's sending limit after about 85 seconds; see *Protocol*. A pressed control stays inside the display with the system inset. With the wrist down the system's Always On blur and clock take over and the feed picks up again at once (a reply caught mid-way prints one `WCErrorCodeNotReachable` line on the iPhone, which is harmless). Not yet confirmed there: that the allowance keeps the feed clear of the limit, what the release settings look like, the not-responding flow, the iPhone-held timer, whether the double-tap gesture fires the shutter while the controls are hidden and shows as unavailable while the spinner is up, and whether the feed survives the iPhone app going to the background.

## Canon PTP Protocol Details

These details are non-obvious and were discovered through testing with a Canon EOS Rebel T5 (1200D); the shutter sequence and the capture events were worked out on an EOS RP. They should apply broadly to Canon EOS DSLRs from 2012+ and EOS R mirrorless cameras.

### PTP Command Container Format

Every command sent via `requestSendPTPCommand` must be a properly formed PTP container:

```
Offset  Size   Field
0x00    4      ContainerLength (total bytes, LE)
0x04    2      ContainerType = 0x0001 (Command Block)
0x06    2      OperationCode (LE)
0x08    4      TransactionID (LE, monotonically increasing from 1)
0x0C    4*N    Parameters (up to 5, each UInt32 LE)
```

Minimum command size is 12 bytes (no parameters). The PTP response container has the same layout but with ContainerType = 0x0003 and a ResponseCode at offset 0x06 (0x2001 = OK).

### `requestSendPTPCommand` Completion Handler

**Critical**: Apple's completion handler `(Data, Data, Error?)` returns:
- **First Data** = data-in phase payload (file/event/frame data from camera). Empty (0 bytes) for commands without a data-in phase.
- **Second Data** = PTP response container (always 12+ bytes). Contains response code at offset 6.

This was determined empirically — the naming in Apple's headers is ambiguous. Every command tested on macOS returns 0 bytes in the first param and the PTP response in the second, except for commands with data-in phases (GetEvent, GetViewFinderData) which return payload in the first.

### Canon EOS Operation Codes

Commands that take **PTP command parameters** (value goes at offset 0x0C in the command container):
- `SetRemoteMode (0x9114)` — param: 0x01 = enable, 0x00 = disable
- `SetEventMode (0x9115)` — param: 0x01 = enable event queuing
- `RemoteReleaseOn (0x9128)` — params: which press (0x01 = half press, which focuses; 0x02 = full press, which fires; 0x03 = both at once), then 0x00 (libgphoto2's source says 1 there turns autofocus off; never tried here). Answers with one response parameter, 0 on success
- `RemoteReleaseOff (0x9129)` — param: the press to let go, 0x02 then 0x01
- `GetViewFinderData (0x9153)` — param: 0x00100000 = buffer size hint

Commands that use the **data-out phase** instead of command parameters:
- `SetDevicePropValueEx (0x9110)` — NO command params. Data-out = `[totalSize:4][propCode:4][value:4]` (12 bytes total, all LE). This is a common mistake — 0x910F is NOT GetDevicePropValueEx (it's GetPartialObjectEx).

Commands that return **data-in phase** content:
- `GetEvent (0x9116)` — no params. Returns bulk event records in first completion param.
- `GetViewFinderData (0x9153)` — returns live view frame with Canon header + JPEG in first completion param.

### Connection Sequence

The exact order matters — deviating causes hangs or silent failures:

1. `ICDeviceBrowser.start()` → discovers USB devices
2. Filter for `device.usbVendorID == 0x04A9` (Canon) and `device is ICCameraDevice`
3. Set `camera.delegate`, call `camera.requestOpenSession()`
4. Wait for `device(_:didOpenSessionWithError:)` — session is open but camera NOT ready yet
5. **Wait for `deviceDidBecomeReady(withCompleteContentCatalog:)`** — this is critical. Sending PTP commands before this callback causes them to hang indefinitely with no error.
6. On iPadOS only: `browser.requestControlAuthorization()` and verify `.authorized`
7. `SetRemoteMode(0x01)` → puts camera in remote control mode (screen may go blank)
8. `SetEventMode(0x01)` → camera begins queuing property change events
9. `GetEvent` → returns all current property values + available value lists
10. Camera is now fully controllable

### Reading Properties via Events

Canon EOS has NO per-property get command. Instead:
- Call `SetEventMode(1)` once during init — camera queues all current values
- Call `GetEvent (0x9116)` to retrieve queued events
- After property changes (from app or camera body), new events are queued
- Poll `GetEvent` after each `SetDevicePropValueEx` to confirm the change and get updated available values

### Event Record Binary Format

GetEvent returns concatenated variable-length records in the data-in payload:

**Property Value Changed (0xC189)** — 16 bytes fixed:
```
Offset  Size   Field
0x00    4      RecordSize = 0x10 (16)
0x04    4      EventType = 0xC189
0x08    4      PropertyCode (e.g., 0xD103 = ISO)
0x0C    4      CurrentValue
```

**Available Values List Changed (0xC18A)** — variable length:
```
Offset  Size   Field
0x00    4      RecordSize = 0x14 + (count * 4)
0x04    4      EventType = 0xC18A
0x08    4      PropertyCode
0x0C    4      DataType (PTP type code, but Canon always uses 4-byte slots regardless)
0x10    4      Count of available values
0x14    4*N    Array of valid values (each 4 bytes even if actual type is smaller)
```

**End Marker** — 8 bytes:
```
08 00 00 00  00 00 00 00   (size=8, type=0)
```

Records are back-to-back, 4-byte aligned. When a property becomes unavailable (e.g., switching modes), the camera sends 0xC18A with count=0.

**Camera Status Changed (0xC18B)** — 12 bytes: `[size][type][status]`, status 1 when an exposure starts and 0 when the camera is done with it.

**Object Added (0xC181, 0xC1A7, 0xC1B6)** — a picture was written to the card. Which one a body sends depends on its age (an EOS RP sends 0xC1A7); only the fact of it is used. 0xC186, 0xC1A9 and 0xC1B8 are the same news when the camera is set to hand pictures to the computer instead.

`CanonPTPService.parseEventRecords` reports both in `EventPollResult` (`becameBusy`, `isBusy`, `picturesAdded`). `CameraManager.applyEventResults` keeps running totals, because whoever polls next collects the events: the live view loop as often as the shot that's waiting for them. Other events an EOS RP sends around a shot, unused: 0xC185, 0xC1F6, and property changes for 0xD1A0, 0xD1B7, 0xD1C3, 0xD1DC, 0xD167, 0xD11B.

### Canon Property Codes

- `0xD101` — Aperture (Av)
- `0xD102` — Shutter speed (Tv)
- `0xD103` — ISO
- `0xD104` — Exposure compensation
- `0xD107` — Metering mode
- `0xD10A` — White balance
- `0xD1B0` — EVF output device (bit 1 = PC/0x02 routes live view to computer)
- `0xD1B4` — EVF mode (1 = enable, 0 = disable)

ISO and shutter speed values use Canon's APEX-based hex encoding. Each full stop = +8 in hex (e.g., ISO 100=0x48, 200=0x50, 400=0x58). Third-stop increments are +3 and +5 between full stops. The complete mappings are in `CanonPTPConstants.swift`.

### Live View

Enable: `SetDevicePropValueEx(evfMode, 1)` then `SetDevicePropValueEx(evfOutputDevice, 0x02)`
Poll frames: `GetViewFinderData(0x00100000)` at ~15fps (67ms interval)
Disable: reverse order — `SetDevicePropValueEx(evfOutputDevice, 0x00)` then `SetDevicePropValueEx(evfMode, 0)`

Frame data has a Canon proprietary header before the JPEG. Extract by scanning for JPEG SOI marker (0xFF 0xD8) and reading to EOI (0xFF 0xD9). Do NOT rely on fixed offsets — scan for SOI.

### Shutter Trigger

The button is pressed in two steps, as a finger would (`CameraManager.takePicture`, `CanonPTPService.pressShutterHalfway` / `pressShutterFully` / `releaseShutter`):

```
RemoteReleaseOn(0x01, 0)   → half press: the camera focuses and answers once it has
(wait for the fire date)   → focus is held meanwhile
GetEvent                   → collect anything left over from earlier pictures
RemoteReleaseOn(0x02, 0)   → full press: the shutter fires
sleep(200ms)               → releasing too quickly can cut the capture short on some bodies
RemoteReleaseOff(0x02)
RemoteReleaseOff(0x01)
GetEvent, every 100 ms     → until the camera says it's done
```

Measured on an EOS RP (RF lens, autofocus on):
- The half press answers in 15 ms to 0.6 s. It varied from shot to shot and didn't follow whether live view was on, so presumably it's how far the lens has to go; libgphoto2 notes up to 8 s for a slow lens on a 5D Mark II. It answers 0x2001 either way, so it doesn't say whether focus was found
- The full press answers in 30 to 110 ms once focus is held. Sent on its own as 0x03, focusing included, it took 1.2 s
- 0xC18B status 1 arrives right after the full press, the object-added event about 1 s later, and 0xC18B status 0 with it or just after
- A picture asked for 5 s ahead with focusing started 1 s early had its full press sent 1 to 3 ms after the due time. Asked for immediately, the full press went out 50 ms later in one run and 440 ms later in another: the time the half press took. That wait is what *Start Focusing Early* moves ahead of the due time
- Calling a picture off during the held half press sends only `RemoteReleaseOff(0x01)`, which the camera answers normally. No full press goes out, so there's no picture (the card wasn't checked afterwards)
- With live view running, `GetViewFinderData` answers 0xA102 (not ready) for about a second around the exposure. The live view loop just tries again

How a shot ends (`CameraManager.waitForPicture`): once the camera has said it's busy, the shot is over when it says it's done; a body that never mentions being busy is done when it reports the picture. If neither happens within the exposure time plus 5 s, the camera didn't fire (most likely it couldn't focus) and the shot fails with `CameraError.shutterNotFired`. The overall limit is twice the exposure time plus a minute, to leave room for long exposure noise reduction. Not yet seen on a real body: a focus failure, a long exposure, and a camera with no card.

Photo saves to camera's SD card, not the iPad/Mac.

### Timeout Handling

PTP commands can hang indefinitely if the camera is in a bad state or the command is malformed. The `OnceFlag` pattern in `CanonPTPService` ensures `withCheckedThrowingContinuation` is resumed exactly once — either by the PTP callback or by a 10-second `DispatchQueue` timeout, whichever comes first.

## Platform Differences (iPadOS vs macOS)

iPadOS requires two additional steps that macOS does not:
1. `NSCameraUsageDescription` in Info.plist (added via `INFOPLIST_KEY_` build setting)
2. `browser.requestControlAuthorization()` before sending PTP commands — wrapped in `#if os(iOS)` since the API doesn't exist on macOS

## Project Configuration

- Swift 6 strict concurrency: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY = YES`
- The project uses Xcode's `project.xcproj` format with `obscura/` as a synchronized folder — new `.swift` files in `obscura/` are picked up automatically. Build settings live in that file's `build-settings` objects. `Obscura-Watch Watch App/` is the Watch target's folder, and `Shared/` belongs to both targets
- The Watch target's Info.plist is generated, with one key added from `Obscura-Watch-Watch-App-Info.plist` at the top of the repository (`INFOPLIST_FILE`). It sits outside the target's synchronized folder so it isn't also copied in as a resource. `INFOPLIST_KEY_WKSupportsAlwaysOnDisplay` as a build setting is ignored: Xcode only generates the keys it knows
- The Watch app is a dependency of the `Obscura` target and is copied into it by the *Embed Watch Content* phase. Both the dependency and the embedded product carry `"platforms": [ "ios" ]`; without that filter the macOS build fails with "contains embedded content built for watchOS". `xcprojformatter --update Obscura.xcodeproj` checks and normalizes the file after a hand edit
- Deployment targets: iOS 26.0, macOS 26.0, visionOS 26.0, watchOS 26.0
- App Sandbox enabled with USB access (`ENABLE_RESOURCE_ACCESS_USB = YES`), camera (`ENABLE_RESOURCE_ACCESS_CAMERA`, for system cameras on macOS), Photos (`ENABLE_RESOURCE_ACCESS_PHOTO_LIBRARY` + `NSPhotoLibraryAddUsageDescription`) and read/write user-selected files (`ENABLE_USER_SELECTED_FILES = readwrite`, for the stills folder)
- Settings can be overridden for one launch through the UserDefaults argument domain, e.g. `open Obscura.app --args -showsSystemCameras YES -excludesBuiltInCameras NO`
