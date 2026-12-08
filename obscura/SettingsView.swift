import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var manager: CameraManager
    @State private var isChoosingStillsFolder = false
    @AppStorage(SettingsKey.cameraViewIgnoresSafeArea) private var cameraViewIgnoresSafeArea = false
    #if !os(macOS)
    @Environment(\.dismiss) private var dismiss
    #endif
    #if os(iOS)
    @Environment(WatchLink.self) private var watchLink: WatchLink?
    #endif

    var body: some View {
        #if os(macOS)
        settingsForm
            .formStyle(.grouped)
            .frame(width: 420)
            .fixedSize(horizontal: false, vertical: true)
        #else
        NavigationStack {
            settingsForm
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "checkmark")
                        }
                        .buttonStyle(.glassProminent)
                    }
                }
        }
        #endif
    }

    private var settingsForm: some View {
        Form {
            if PlatformFeatures.supportsSystemCameras {
                camerasSection
            }
            feedSection
            #if os(iOS)
            if let watchLink, watchLink.isWatchPaired {
                watchSection(watchLink)
            }
            #endif
            #if DEBUG
            Section {
                Toggle("Debug Camera", isOn: isDebugFeed(.still))
                Toggle("Frame Rate Test (Apple Watch)", isOn: isDebugFeed(.frameRateTest))
            } header: {
                Text("Debug")
            }
            #if os(iOS)
            if let watchLink {
                watchFeedDebugSection(watchLink)
            }
            #endif
            #endif
        }
        .fileImporter(
            isPresented: $isChoosingStillsFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let folders) = result, let folder = folders.first {
                manager.setStillsFolder(folder)
            }
            revertSaveToFolderIfNoFolder()
        } onCancellation: {
            revertSaveToFolderIfNoFolder()
        }
    }

    /// Turning on Save to Folder opens the picker; backing out of it without a folder turns the toggle off again.
    private func revertSaveToFolderIfNoFolder() {
        if manager.stillsFolderName == nil {
            manager.savesStillsToFolder = false
        }
    }

    // MARK: - Feed (all platforms)

    private var feedSection: some View {
        Section("Feed") {
            // On Mac and iPad, mirroring lives in the Cameras menu instead.
            if !PlatformFeatures.hasMenuBar {
                Toggle("Mirror Horizontally", isOn: $manager.isActiveFeedMirrored)
            }
            // "Fill Entire Display" for people; in code it's ignoring the safe area.
            Toggle("Fill Entire Display", isOn: $cameraViewIgnoresSafeArea)
        }
    }

    // MARK: - Apple Watch (iPhone with a paired Watch)

    #if os(iOS)
    private func watchSection(_ watchLink: WatchLink) -> some View {
        Section {
            Picker("Shutter", selection: Bindable(watchLink).shutterMode) {
                ForEach(WatchShutterMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            // How long before the timer ends the camera starts focusing, so that it's ready to fire the moment it does.
            if watchLink.shutterMode == .timer {
                Stepper(value: Bindable(watchLink).timerFocusLead, in: 0...Double(WatchShutterMode.timer.countdown), step: 0.25) {
                    LabeledContent("Start Focusing Early") {
                        Text(watchLink.timerFocusLead > 0 ? "\(watchLink.timerFocusLead, format: .number.precision(.fractionLength(0...2))) s" : "Off")
                    }
                }
            }
        } header: {
            Text("Apple Watch")
        } footer: {
            if watchLink.shutterMode == .timer {
                Text("The camera can start focusing before the countdown ends, so the picture is taken right as it does.")
            }
        }
    }
    #endif

    // MARK: - Debug

    #if DEBUG && os(iOS)
    /// What the Watch's feed is sent at. A release build has no say in these: it uses `WatchLink`'s defaults.
    private func watchFeedDebugSection(_ watchLink: WatchLink) -> some View {
        Section {
            VStack(alignment: .leading) {
                LabeledContent("Frame Rate", value: "\(Int(watchLink.feedFrameRate)) fps")
                Slider(value: Bindable(watchLink).feedFrameRate, in: 1...15, step: 1)
            }
            VStack(alignment: .leading) {
                LabeledContent("Image Quality", value: watchLink.feedQuality.formatted(.percent.precision(.fractionLength(0))))
                Slider(value: Bindable(watchLink).feedQuality, in: 0...1, step: 0.05)
            }
            Toggle("Stay Within Sending Allowance", isOn: Bindable(watchLink).staysWithinAllowance)
            Button("Use Release Settings") {
                watchLink.feedFrameRate = WatchLink.defaultFeedFrameRate
                watchLink.feedQuality = WatchLink.defaultFeedQuality
                watchLink.staysWithinAllowance = true
            }
        } header: {
            Text("Debug: Apple Watch Feed")
        } footer: {
            Text("iOS lets about 10 MB go to Apple Watch every ten minutes, and then nothing until they're up. With the allowance on, the feed slows down before that can happen. With it off, the feed runs as set here until the system stops it.")
        }
    }
    #endif

    #if DEBUG
    /// Both toggles are the one simulated camera with a different feed, so turning one on turns the other off.
    private func isDebugFeed(_ feed: DebugFeed) -> Binding<Bool> {
        Binding(
            get: { manager.debugFeed == feed },
            set: { manager.setDebugFeed($0 ? feed : nil) }
        )
    }
    #endif

    // MARK: - Cameras (Mac & iPad)

    private var camerasSection: some View {
        Section {
            Toggle("Show System Cameras", isOn: $manager.showsSystemCameras)
            if manager.showsSystemCameras {
                Toggle("Exclude Built-In Cameras", isOn: $manager.excludesBuiltInCameras)
                Toggle("Save Captures to Files Instead", isOn: Binding(
                    get: { manager.savesStillsToFolder },
                    set: { saves in
                        manager.savesStillsToFolder = saves
                        if saves && manager.stillsFolderName == nil {
                            isChoosingStillsFolder = true
                        }
                    }
                ))
                // Always shown so the folder stays visible; grayed out while stills go to Photos.
                LabeledContent("Folder") {
                    HStack {
                        Text(manager.stillsFolderName ?? "None")
                            .foregroundStyle(.secondary)
                        Button("Choose Folder…") {
                            isChoosingStillsFolder = true
                        }
                    }
                }
                .disabled(!manager.savesStillsToFolder)
            }
        } header: {
            Text("Cameras")
        } footer: {
            if manager.showsSystemCameras {
                Text("ISO, shutter speed, and focus controls aren't available for system cameras. Captures are saved to Photos unless you choose a folder.")
            }
        }
    }
}

#Preview {
    SettingsView(manager: CameraManager())
}
