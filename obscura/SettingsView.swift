import SwiftUI

#if DEBUG
/// UserDefaults keys for debug-only settings.
enum DebugSettingsKey {
    static let cameraViewIgnoresSafeArea = "debugCameraViewIgnoresSafeArea"
}
#endif

struct SettingsView: View {
    var manager: CameraManager
    #if DEBUG
    @AppStorage(DebugSettingsKey.cameraViewIgnoresSafeArea) private var cameraViewIgnoresSafeArea = false
    #endif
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
            Section("About") {
                LabeledContent("Test", value: "Test")
            }
            #if DEBUG
            Section("Debug") {
                Toggle("Debug Camera", isOn: Binding(
                    get: { manager.isDebugCameraActive },
                    set: { manager.setDebugCameraActive($0) }
                ))
                Toggle("Camera View Ignores Safe Area", isOn: $cameraViewIgnoresSafeArea)
            }
            #endif
        }
    }
}

#Preview {
    SettingsView(manager: CameraManager())
}
