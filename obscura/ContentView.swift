import SwiftUI

struct ContentView: View {
    @State private var cameraManager: CameraManager
    @State private var onAirPulse = false
    #if DEBUG
    @AppStorage(DebugSettingsKey.cameraViewIgnoresSafeArea) private var cameraViewIgnoresSafeArea = false
    #endif
    #if os(macOS)
    @State private var isHoveringLive = false
    #else
    @State private var showingStopOverlay = false
    #endif

    /// Which region each layer takes when a fold divides the display in two. A horizontal fold puts the camera on the upright top region and the controls below it; a vertical fold puts the camera on the leading region and the controls on the trailing one.
    private static let cameraVerticalEdge: VerticalEdge = .top
    private static let cameraHorizontalEdge: HorizontalEdge = .leading
    private static let controlsVerticalEdge: VerticalEdge = .bottom
    private static let controlsHorizontalEdge: HorizontalEdge = .trailing

    init(cameraManager: CameraManager = CameraManager()) {
        _cameraManager = State(initialValue: cameraManager)
    }

    var body: some View {
        cameraAndControls
            #if !os(macOS)
            .onChange(of: cameraManager.isLiveViewActive) { _, active in
                if !active { showingStopOverlay = false }
            }
            #endif
            .task {
                cameraManager.startBrowsing()
            }
            .alert(
                "Camera Error",
                isPresented: .init(
                    get: { cameraManager.errorMessage != nil },
                    set: { if !$0 { cameraManager.errorMessage = nil } }
                )
            ) {
                Button("OK") { cameraManager.errorMessage = nil }
            } message: {
                Text(cameraManager.errorMessage ?? "")
            }
    }

    // MARK: - Arrangement

    /// The floating controls layered over the camera.
    ///
    /// Layered on a flat display + on macOS and visionOS, or given its own region on either side of the fold.
    @ViewBuilder
    private var cameraAndControls: some View {
        #if os(iOS)
        if #available(iOS 27.1, *) {
            // Both layers need an explicit edge. If only one has it, the other lands in the same region instead of taking the free one.
            ArrangementView {
                controlsLayer
                    .overlayArrangementEdge(Self.controlsVerticalEdge)
                    .overlayArrangementEdge(Self.controlsHorizontalEdge)
            } secondary: {
                cameraLayer
                    .overlayArrangementEdge(Self.cameraVerticalEdge)
                    .overlayArrangementEdge(Self.cameraHorizontalEdge)
            }
            .arrangementViewStyle(.overlay.axes([.horizontal, .vertical]))
        } else {
            cameraLayer.overlay { controlsLayer }
        }
        #else
        cameraLayer.overlay { controlsLayer }
        #endif
    }

    private var cameraLayer: some View {
        ZStack {
            liveViewLayer
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            #if !os(macOS)
            if cameraManager.isLiveViewActive && cameraManager.liveViewImage != nil {
                stopOverlay
            }
            #endif
        }
        #if DEBUG
        .ignoresSafeArea(edges: cameraViewIgnoresSafeArea ? .all : [])
        #endif
    }

    /// The panel takes the same side of a fold whether the arrangement view moves it there or it has to get out of the fold's way itself (see `FloatingPanel`).
    private var controlsLayer: some View {
        FloatingPanel(
            verticalEdge: Self.controlsVerticalEdge,
            horizontalEdge: Self.controlsHorizontalEdge
        ) {
            floatingControls
        }
    }

    // MARK: - Live View Layer

    @ViewBuilder
    private var liveViewLayer: some View {
        if cameraManager.connectionState == .connected && !cameraManager.isLiveViewActive {
            Button {
                cameraManager.startLiveView()
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 44))
                    .padding(20)
            }
            .buttonStyle(.plain)
            .glassEffect()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if cameraManager.isLiveViewActive && cameraManager.liveViewImage == nil {
            Image(systemName: "camera.fill")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
                .symbolEffect(.pulse)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            LiveViewDisplay(image: cameraManager.liveViewImage)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - iOS/iPadOS Stop Overlay

    #if !os(macOS)
    private var stopOverlay: some View {
        ZStack {
            // Invisible tap target — always present over the live view
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.1)) {
                        showingStopOverlay.toggle()
                    }
                }

            if showingStopOverlay {
                // Dim
                Color.black.opacity(0.3)
                    .allowsHitTesting(false)
                    .transition(.opacity)

                // Stop button
                Button {
                    cameraManager.stopLiveView()
                    withAnimation(.easeInOut(duration: 0.8)) {
                        showingStopOverlay = false
                    }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 44))
                        .foregroundStyle(.white)
                        .padding(20)
                }
                .buttonStyle(.plain)
                .glassEffect()
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .task(id: showingStopOverlay) {
            guard showingStopOverlay else { return }
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeInOut(duration: 0.3)) {
                showingStopOverlay = false
            }
        }
    }
    #endif

    // MARK: - Floating Controls

    private var floatingControls: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(.secondary.opacity(0.5))
                .frame(width: 36, height: 5)
                .padding(.top, 6)
                .padding(.bottom, 6)

            CameraControlsView(manager: cameraManager)

            statusOrStopView
                .padding(.vertical, 8)
        }
        .contentShape(.capsule) // whole panel (not just its opaque bits) can be grabbed to drag
        .glassEffect()
    }

    @ViewBuilder
    private var statusOrStopView: some View {
        #if os(macOS)
        if cameraManager.isLiveViewActive {
            Button {
                cameraManager.stopLiveView()
            } label: {
                HStack(spacing: 7) {
                    ZStack {
                        Circle()
                            .fill(.red)
                            .frame(width: 12, height: 12)
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.white)
                            .opacity(isHoveringLive ? 1 : 0)
                    }
                    Text("LIVE VIEW")
                        .font(.footnote.monospaced())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .background(.red.opacity(onAirPulse ? 0.1 : 0.0), in: Capsule())
            .glassEffect()
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.2)) {
                    isHoveringLive = hovering
                }
            }
            .onAppear {
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                    onAirPulse = true
                }
            }
            .onDisappear {
                onAirPulse = false
                isHoveringLive = false
            }
        } else {
            statusLine
        }
        #else
        if cameraManager.isLiveViewActive {
            HStack(spacing: 7) {
                Circle()
                    .fill(.red)
                    .frame(width: 12, height: 12)
                Text("LIVE VIEW")
                    .font(.footnote.monospaced())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(.red.opacity(onAirPulse ? 0.1 : 0.0), in: Capsule())
            .glassEffect()
            .onAppear {
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                    onAirPulse = true
                }
            }
            .onDisappear {
                onAirPulse = false
            }
        } else {
            statusLine
        }
        #endif
    }

    private var statusLine: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Status

    private var statusColor: Color {
        switch cameraManager.connectionState {
        case .disconnected: .gray
        case .connecting: .yellow
        case .connected: .green
        case .error: .red
        }
    }

    private var statusText: String {
        switch cameraManager.connectionState {
        case .disconnected: "Not Connected"
        case .connecting: "Connecting..."
        case .connected: cameraManager.cameraName
        case .error: "Error"
        }
    }
}

#Preview("No Camera") {
    ContentView()
}

#Preview("Live View Warming Up") {
    ContentView(cameraManager: .preview(state: .connected, isLiveViewActive: true))
}
