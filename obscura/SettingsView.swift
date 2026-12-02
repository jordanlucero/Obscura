import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var manager: CameraManager
    @State private var isChoosingStillsFolder = false
    @AppStorage(SettingsKey.cameraViewIgnoresSafeArea) private var cameraViewIgnoresSafeArea = false
    #if !os(macOS)
    @Environment(\.dismiss) private var dismiss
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
            #if DEBUG
            Section("Debug") {
                Toggle("Debug Camera", isOn: Binding(
                    get: { manager.isDebugCameraActive },
                    set: { manager.setDebugCameraActive($0) }
                ))
            }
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
