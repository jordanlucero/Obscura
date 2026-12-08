import SwiftUI

/// The whole Watch app: the camera's feed from the iPhone, with three controls over it that a tap shows and hides.
struct ContentView: View {
    @State private var phone = PhoneLink()
    @State private var showsControls = false
    @State private var sheet: ControlSheet?
    /// When a picture asked for from here is due, until the iPhone has answered. It lets the countdown or the spinner start with the press, not with the answer.
    @State private var pendingFireDate: Date?
    /// Whether a picture asked for from here is still to be confirmed. Only then is its outcome felt on the wrist.
    @State private var isAwaitingPicture = false
    /// Whether the timer has been called off here and the iPhone hasn't answered yet. The countdown goes at the tap, not at the answer.
    @State private var isCancelling = false
    @State private var picturesConfirmed = 0
    @State private var picturesMissed = 0
    /// Whether the last picture asked for from here didn't come: it failed, or the iPhone never answered. For a few seconds the shutter button says so.
    @State private var isUnconfirmed = false
    /// Whether the iPhone has gone unanswering for long enough to say so. A single message going unanswered isn't that: for the first few seconds the last frame stays up as it was while the iPhone is asked again.
    @State private var isOutOfTouch = false
    @Environment(\.scenePhase) private var scenePhase

    private enum ControlSheet: Identifiable {
        case iso, shutterSpeed, shutterMode
        var id: Self { self }
    }

    /// What stands in the shutter button's place.
    private enum ShutterFace {
        case shutter, spinner, questionMark
    }

    /// How far the controls sit from the edges of the display: the inset watchOS gives its own corner buttons, which grows with the display's rounded corners (about 10 points on Apple Watch SE, 17 on Apple Watch Ultra).
    @State private var controlsInset = 0.0

    var body: some View {
        cameraLayer
            .frame(maxWidth: .infinity, maxHeight: .infinity) // so what's layered over it is laid out against the display, whatever is showing
            .overlay {
                if isCameraConnected {
                    controls
                }
            }
            .overlay {
                if let fireDate {
                    Countdown(fireDate: fireDate, cancel: cancelShutter)
                }
            }
            .sheet(item: $sheet, content: sheetContent)
            .task(id: isStreaming) {
                if isStreaming {
                    await phone.streamFrames()
                }
            }
            .task(id: isAskingAfterPicture) {
                guard isAskingAfterPicture else { return }
                if case .waiting(let fireDate) = phone.state.shutter {
                    try? await Task.sleep(for: .seconds(fireDate.timeIntervalSinceNow)) // there's no news before it's due
                }
                while !Task.isCancelled {
                    await phone.deliver(nil)
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            .task(id: phone.isResponding) {
                // Something has to keep asking for the iPhone to be found answering again: often at first, then less so.
                guard !phone.isResponding else { return }
                var pause = Duration.seconds(1)
                while !Task.isCancelled {
                    if await phone.deliver(nil) { return }
                    try? await Task.sleep(for: pause)
                    pause = min(pause * 2, .seconds(8))
                }
            }
            .task(id: phone.isResponding) {
                // As long as the question mark stays up after a picture that went unanswered. If the iPhone still hasn't answered by then, the question mark stays and the display says why.
                isOutOfTouch = false
                guard !phone.isResponding, (try? await Task.sleep(for: .seconds(5))) != nil else { return }
                isOutOfTouch = true
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    phone.refreshState() // what's on show may have gone out of date while the app was away
                }
            }
            .onChange(of: phone.state) { old, new in
                // How a picture asked for from here turned out.
                guard isAwaitingPicture else { return }
                if new.picturesTaken > old.picturesTaken {
                    isAwaitingPicture = false
                    picturesConfirmed += 1
                } else if new.picturesFailed > old.picturesFailed || (old.shutter != .idle && new.shutter == .idle) {
                    // It failed, or the shutter came to rest some other way without a picture.
                    isAwaitingPicture = false
                    picturesMissed += 1
                }
            }
            .task(id: picturesMissed) {
                guard picturesMissed > 0 else { return }
                isUnconfirmed = true
                guard (try? await Task.sleep(for: .seconds(5))) != nil else { return } // another one has taken its place
                isUnconfirmed = false
            }
            // The wrist is only tapped once the iPhone says the camera took the picture, or that it didn't.
            .sensoryFeedback(.success, trigger: picturesConfirmed)
            .sensoryFeedback(.error, trigger: picturesMissed)
    }

    /// The controls stay up while the iPhone isn't answering, so the shutter button can say that a picture went unconfirmed.
    private var isCameraConnected: Bool {
        phone.isReachable && phone.state.connection == .connected
    }

    /// Frames are only asked for while there's a feed and someone can see it.
    private var isStreaming: Bool {
        scenePhase == .active && sheet == nil && phone.isReachable && phone.state.isLiveViewActive
    }

    /// When the camera will fire, while the timer is counting down to it.
    private var fireDate: Date? {
        if isCancelling {
            return nil
        }
        if case .waiting(let fireDate) = phone.state.shutter {
            return fireDate
        }
        return pendingFireDate
    }

    /// The shutter has been pressed and the picture isn't in yet.
    private var isShutterBusy: Bool {
        pendingFireDate != nil || phone.state.shutter != .idle
    }

    private var shutterFace: ShutterFace {
        if isOutOfTouch {
            .questionMark // whatever the last state said of the shutter, it's out of date
        } else if isShutterBusy {
            .spinner
        } else if isUnconfirmed {
            .questionMark
        } else {
            .shutter
        }
    }

    /// While the feed runs, every frame's answer brings news of the picture. Without one it has to be asked after.
    private var isAskingAfterPicture: Bool {
        phone.state.shutter != .idle && !isStreaming
    }

    // MARK: - Camera Layer

    @ViewBuilder
    private var cameraLayer: some View {
        if !phone.isActivated {
            Color.clear
        } else if !phone.isReachable {
            ContentUnavailableView(
                "iPhone Not Reachable",
                systemImage: "iphone.slash",
            )
        } else if isOutOfTouch, phone.frame == nil {
            // In reach, but not answering, and there's no frame to leave up.
            ContentUnavailableView(
                "iPhone Not Responding",
                systemImage: "iphone.slash",
            )
        } else if !isCameraConnected {
            notConnectedView
        } else if let frame = phone.frame {
            FeedView(
                image: frame,
                isMirrored: phone.state.isFeedMirrored,
                maxPixelSize: $phone.frameMaxPixelSize,
                onTap: toggleControls
            )
            .overlay {
                if isOutOfTouch {
                    notRespondingNotice
                }
            }
            .animation(.default, value: isOutOfTouch)
        } else {
            Group {
                if phone.state.isLiveViewActive {
                    // Live view is on but no frame has arrived yet.
                    Image(systemName: "camera.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                        .symbolEffect(.pulse)
                } else {
                    playButton
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .onTapGesture(perform: toggleControls)
        }
    }

    /// Laid over the last frame there was while the iPhone isn't answering, so it's plain that the picture is old.
    private var notRespondingNotice: some View {
        VStack(spacing: 6) {
            Image(systemName: "iphone.slash")
                .font(.title2)
            Text("iPhone Not Responding")
                .font(.headline)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.6))
        .ignoresSafeArea()
        .allowsHitTesting(false) // a tap still shows and hides the controls
    }

    @ViewBuilder
    private var notConnectedView: some View {
        switch phone.state.connection {
        case .connecting:
            ProgressView()
        case .error:
            ContentUnavailableView(
                "Camera Error",
                systemImage: "exclamationmark.triangle.fill",
                description: Text("Check Obscura on your iPhone.")
            )
        default:
            ContentUnavailableView(
                "Open Obscura on your iPhone and connect your camera.",
                systemImage: "camera.badge.ellipsis.fill",
            )
        }
    }

    private var playButton: some View {
        Button {
            phone.send(.startLiveView)
        } label: {
            Image(systemName: "play.fill")
                .font(.system(size: 36))
                .padding(18)
        }
        .buttonStyle(.plain)
        .glassEffect()
        .accessibilityLabel("Start Live View")
    }

    // MARK: - Controls

    /// ISO top left, shutter speed bottom left, shutter bottom right, in the corners of the display, where watchOS puts its own toolbar buttons.
    ///
    /// Hiding the controls only makes them invisible. The shutter button has to stay in the hierarchy for the double-tap gesture to keep firing it.
    private var controls: some View {
        ZStack {
            ExposureButton(title: "ISO", value: phone.state.iso) {
                sheet = .iso
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            ExposureButton(title: "Tv", value: phone.state.shutterSpeed) {
                sheet = .shutterSpeed
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

            shutterButton
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        // Scene padding, on top of the safe area, is how far watchOS keeps its own corner buttons from the sides of the display, which is what holds them clear of its rounded corners. It only reaches the sides, so the distance it leaves there is read back and used above and below too.
        .onGeometryChange(for: Double.self) { proxy in
            proxy.frame(in: .global).minX
        } action: { inset in
            controlsInset = inset
        }
        .padding(.vertical, controlsInset)
        .scenePadding(.horizontal)
        .ignoresSafeArea(edges: .vertical)
        .opacity(showsControls ? 1 : 0)
        .allowsHitTesting(showsControls)
        .animation(.easeInOut(duration: 0.2), value: showsControls)
    }

    /// The shutter button from the iPhone app at Watch size. Holding it offers the timer.
    ///
    /// From the press until the iPhone says the picture is in, a spinner stands in its place, and after a picture that didn't come, a question mark for a few seconds. They swap the way SF Symbols replace one another: one shrinks away and the next springs up. Neither can be pressed, and the double-tap gesture is switched off along with them, so the system shows that it has nothing to do.
    private var shutterButton: some View {
        Button(action: pressShutter) {
            ZStack {
                switch shutterFace {
                case .shutter:
                    shutterIcon
                        .transition(.symbolReplace)
                case .spinner:
                    ProgressView()
                        .scaleEffect(1.8)
                        .transition(.symbolReplace)
                case .questionMark:
                    Image(systemName: "questionmark")
                        .font(.title2.weight(.semibold))
                        .transition(.symbolReplace)
                }
            }
            .frame(width: 44, height: 44) // also keeps the spinner from taking all the room there is, and the button with it
            .animation(.bouncy, value: shutterFace)
        }
        .buttonStyle(.plain)
        .handGestureShortcut(.primaryAction, isEnabled: shutterFace == .shutter)
        .highPriorityGesture(LongPressGesture().onEnded { _ in
            sheet = .shutterMode
        })
        .disabled(!phone.state.canTriggerShutter)
        .accessibilityLabel("Take Picture")
    }

    private var shutterIcon: some View {
        ZStack {
            Circle()
                .strokeBorder(.white, lineWidth: 2.5)
            Circle()
                .fill(.white)
                .padding(4.5)
            if phone.state.shutterMode == .timer {
                Image(systemName: "timer")
                    .font(.headline)
                    .foregroundStyle(.black)
            }
        }
    }

    private func toggleControls() {
        showsControls.toggle()
    }

    @ViewBuilder
    private func sheetContent(_ sheet: ControlSheet) -> some View {
        switch sheet {
        case .iso:
            ValuePicker(title: "ISO", values: phone.state.availableISOs, current: phone.state.iso) { iso in
                phone.send(.setISO(iso))
            }
        case .shutterSpeed:
            ValuePicker(title: "Shutter Speed", values: phone.state.availableShutterSpeeds, current: phone.state.shutterSpeed) { speed in
                phone.send(.setShutterSpeed(speed))
            }
        case .shutterMode:
            ValuePicker(title: "Shutter", values: WatchShutterMode.allCases, current: phone.state.shutterMode, name: \.title) { mode in
                phone.send(.setShutterMode(mode))
            }
        }
    }

    // MARK: - Shutter

    /// Where both the shutter button and the double-tap gesture end up.
    ///
    /// The picture is asked for straight away, due now or when the timer ends. The iPhone holds a timed one, so it's taken on time however long the message takes to arrive.
    private func pressShutter() {
        guard shutterFace == .shutter else { return }

        let fireDate = Date.now.addingTimeInterval(Double(phone.state.shutterMode.countdown))
        pendingFireDate = fireDate
        isAwaitingPicture = true
        Task {
            let wasAnswered = await phone.deliver(.fireShutter(at: fireDate))
            pendingFireDate = nil
            // An iPhone that didn't answer in time, or answered without taking it up, isn't known to be taking the picture.
            if isAwaitingPicture, !wasAnswered || phone.state.shutter == .idle {
                isAwaitingPicture = false
                picturesMissed += 1
            }
        }
    }

    /// Calls off the timer, from a tap on the countdown.
    private func cancelShutter() {
        isCancelling = true
        isAwaitingPicture = false // the shutter coming to rest is expected now
        Task {
            // If the iPhone doesn't hear of it, the picture is still coming, and the countdown comes back.
            if await !phone.deliver(.cancelShutter) {
                isAwaitingPicture = true
            }
            isCancelling = false
        }
    }
}

// MARK: - Countdown

/// The seconds left until the camera fires, large, over everything. A tap calls the picture off.
private struct Countdown: View {
    let fireDate: Date
    let cancel: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { timeline in
            let seconds = Int(fireDate.timeIntervalSince(timeline.date).rounded(.up))
            if seconds > 0 {
                Text(seconds, format: .number)
                    .font(.system(size: 120, weight: .bold, design: .rounded))
                    .contentTransition(.numericText(countsDown: true))
                    .animation(.default, value: seconds)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black.opacity(0.5))
                    .ignoresSafeArea()
                    .onTapGesture(perform: cancel)
                    .sensoryFeedback(.impact, trigger: seconds)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Cancels the timer")
            }
        }
    }
}

// MARK: - Exposure Button

/// ISO or shutter speed the way the iPhone app shows it: a small name over the current value.
private struct ExposureButton: View {
    let title: String
    let value: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: -2) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.headline.monospacedDigit())
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive())
    }
}

#Preview {
    ContentView()
}
