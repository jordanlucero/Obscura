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
```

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
  CameraManager (@Observable — discovery, active camera, connection, settings, state)
       │                                        │
  CanonPTPService (PTP encoding, Canon ops)   SystemCameraSession (AVCaptureSession + preview layer)
       │                                        │
  ICDeviceBrowser / ICCameraDevice            AVCaptureDevice.DiscoverySession
                                              StillFrameSaver (JPEG → Photos or bookmarked folder)
```

**CameraSource** — `CameraDescriptor` (one entry in the Cameras menu: `id` unique among connected cameras, `settingsKey` stable across launches for per-camera settings, `kind` `.canon` / `.system` / `.debug`), `PlatformFeatures` (`hasMenuBar` / `supportsSystemCameras`: Mac and iPad only, decided at runtime on iOS via the idiom), and `SettingsKey` (UserDefaults keys).

**CameraManager** — Central state manager. Owns the `ICDeviceBrowser`, handles device discovery (filters for Canon USB vendor ID `0x04A9`), manages connection lifecycle, and drives the UI via `@Observable`. Exactly one camera is *active* at a time (`activeCameraID`); only the active Canon body gets a PTP session (opening one puts it in remote mode and blanks its screen), and switching closes the old session first. `sessionDevice` is the body we asked to open — ImageCaptureCore callbacks from any other device are stale and ignored, and async PTP setup checks `ptpService === service` before writing state. When the active camera disappears, `reconcileActiveCamera()` falls back to the first available one. User settings (`showsSystemCameras`, `excludesBuiltInCameras`, `savesStillsToFolder`, mirrored cameras, stills folder bookmark) are plain properties that write through to UserDefaults — no other persistence. Delegates are `nonisolated` with `Task { @MainActor in }` dispatch for Swift 6 concurrency. Has a `#if DEBUG` preview factory (`CameraManager.preview(state:cameraName:isLiveViewActive:)`) for SwiftUI previews.

**CanonPTPService** — Builds PTP command containers (12-byte header: length + type + opcode + transaction ID, all little-endian), sends them via `requestSendPTPCommand`, and parses responses. The completion handler returns data-in payload as the *first* parameter and PTP response container as the *second* — this is counterintuitive and was discovered empirically.

**SystemCameraSession** — One `AVCaptureSession` per active system camera, configured and started on its own queue. The feed is drawn by `AVCaptureVideoPreviewLayer` for low latency. **The session owns its single preview layer for its whole life** (created in the `@MainActor` init, before the session runs); `SystemCameraPreview` (NS/UIViewRepresentable) only re-parents that layer as a sublayer. Never create a preview layer per view: attaching a new preview layer to a *running* session forces a capture-graph reconfiguration in the camera server, which hung the Mac app for ~1 s and destabilized an M4 iPad Pro when toggling Hide Controls (traced in Instruments: `-[AVCaptureSession _addVideoPreviewLayer:]` / `AVCaptureConnection initWithInputPort:videoPreviewLayer:` on the main thread). A video data output sits alongside, but its connection is enabled only until the first frame (ends the warming-up state) and while a still is being grabbed, then switched off again on the session queue if nothing is waiting; the `CIContext` is created lazily on the first grab. On iPad it enables multitasking camera access and uses a `RotationCoordinator` (owned by the session; `applyPreviewRotation()` is re-run after start because the preview connection only exists then) to keep built-in cameras level. visionOS has no preview layer, so the preview is a stub there (system cameras are never enabled on visionOS).

**StillFrameSaver** — Encodes grabbed frames as JPEG and saves them to the Photos library (add-only access) or to a user-chosen folder stored as a security-scoped bookmark (`.withSecurityScope` on macOS, `.minimalBookmark` on iOS), with `NSFileCoordinator` writes and `Obscura <date> at <time>.jpg` names.

**CanonPTPConstants** — Single source of truth for Canon PTP operation codes, property codes, ISO/shutter speed value mappings (APEX-based hex codes), `Data` extension helpers for little-endian serialization, and the `ConnectionState` enum.

## UI / Interaction Design

**Layout**: Live view with a floating controls panel layered over it (`ContentView.cameraAndControls`). No top bar — status info lives inside the floating panel.

**Live view states** (in `ContentView.liveViewLayer`):
1. **No camera** → `LiveViewDisplay` shows `ContentUnavailableView` with platform-specific USB text (Mac/iPhone/iPad/Vision Pro, via `#if os()` + `UIDevice.current.userInterfaceIdiom`)
2. **Connected, live view off** → large `play.fill` button in `.glassEffect()`
3. **Live view warming up** (active but no frames yet) → pulsing `camera.fill` symbol (`.symbolEffect(.pulse)`). For a system camera the symbol sits over the preview layer until `hasSystemFrame`
4. **Live view streaming** → `LiveViewDisplay` (Canon/debug JPEG frames) or `SystemCameraPreview` (system camera), with a `stop.fill` glass button overlaid on iOS

**Mirroring** — "Mirror Feed" flips the displayed feed horizontally (`.scaleEffect(x: -1)`); display only, captures and grabbed stills are saved unflipped. Remembered per camera by `CameraDescriptor.settingsKey` in a UserDefaults string array: Canon = serial number on macOS (`ICDevice.serialNumberString` is macOS-only), else model name + USB product ID; system = `AVCaptureDevice.uniqueID`. Mac/iPad toggle it in the Cameras menu; iPhone and Vision Pro have a Mirror Feed toggle in Settings instead (deliberately not shown on iPad).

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

**Settings layout** — Mac/iPad: *Cameras* section (Show System Cameras; when on: Exclude Built-In Cameras, Save Captures to Folder, Folder row; footer only while system cameras are shown), then *Feed* (Fill Entire Display). iPhone/Vision Pro: *Feed* only (Mirror Horizontally + Fill Entire Display). Mirroring is never in Settings on Mac/iPad — it's in the Cameras menu.

**Debug settings** (Settings → Debug, `#if DEBUG` only):
- *Debug Camera* — simulated camera named "Debug" with a static asset-catalog feed (`CameraManager.setDebugCameraActive`); not persisted across launches

**SwiftUI previews**: `ContentView` has an injectable `init(cameraManager:)` and three named previews: "No Camera", "Connected — Live View Off", "Live View Warming Up". Uses `CameraManager.preview(state:cameraName:isLiveViewActive:)` factory (DEBUG only) — previews that call it must sit inside `#if DEBUG`, or Release builds fail.

## Canon PTP Protocol Details

These details are non-obvious and were discovered through testing with a Canon EOS Rebel T5 (1200D). They should apply broadly to Canon EOS DSLRs from 2012+ and EOS R mirrorless cameras.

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
- `RemoteReleaseOn (0x9128)` — param: 0x03 = AF + full press (bit 0 = half-press/AF, bit 1 = full press)
- `RemoteReleaseOff (0x9129)` — param: 0x03 = release both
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

```
RemoteReleaseOn(0x03)   → AF + shutter actuates
sleep(200ms)            → allow mechanical shutter to complete
RemoteReleaseOff(0x03)  → release
```

Photo saves to camera's SD card, not the iPad/Mac. The 200ms delay is important — releasing too quickly can cause incomplete captures on some camera bodies.

### Timeout Handling

PTP commands can hang indefinitely if the camera is in a bad state or the command is malformed. The `OnceFlag` pattern in `CanonPTPService` ensures `withCheckedThrowingContinuation` is resumed exactly once — either by the PTP callback or by a 10-second `DispatchQueue` timeout, whichever comes first.

## Platform Differences (iPadOS vs macOS)

iPadOS requires two additional steps that macOS does not:
1. `NSCameraUsageDescription` in Info.plist (added via `INFOPLIST_KEY_` build setting)
2. `browser.requestControlAuthorization()` before sending PTP commands — wrapped in `#if os(iOS)` since the API doesn't exist on macOS

## Project Configuration

- Swift 6 strict concurrency: `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY = YES`
- The project uses Xcode's `project.xcproj` format with `obscura/` as a synchronized folder — new `.swift` files in `obscura/` are picked up automatically. Build settings live in that file's `build-settings` objects
- Deployment targets: iOS 26.0, macOS 26.0, visionOS 26.0
- App Sandbox enabled with USB access (`ENABLE_RESOURCE_ACCESS_USB = YES`), camera (`ENABLE_RESOURCE_ACCESS_CAMERA`, for system cameras on macOS), Photos (`ENABLE_RESOURCE_ACCESS_PHOTO_LIBRARY` + `NSPhotoLibraryAddUsageDescription`) and read/write user-selected files (`ENABLE_USER_SELECTED_FILES = readwrite`, for the stills folder)
- Settings can be overridden for one launch through the UserDefaults argument domain, e.g. `open Obscura.app --args -showsSystemCameras YES -excludesBuiltInCameras NO`
