import SwiftUI

/// Menu bar commands for Mac and iPad: File → Fire Shutter, View → Hide Controls, and the Cameras menu.
struct CameraCommands: Commands {
    var manager: CameraManager
    @Binding var areControlsHidden: Bool

    var body: some Commands {
        CommandGroup(after: .newItem) {
            // Same as the panel's shutter button: fires a Canon body, or saves a still from a system camera.
            Button("Fire Shutter") {
                manager.triggerShutter()
            }
            .disabled(!manager.canTriggerShutter)
        }

        CommandGroup(after: .toolbar) {
            Button(areControlsHidden ? "Show Controls" : "Hide Controls") {
                withAnimation { areControlsHidden.toggle() }
            }
            .keyboardShortcut("t", modifiers: [.command, .option])
        }

        CommandMenu("Cameras") {
            if manager.availableCameras.isEmpty {
                Button("No Cameras Connected") {}
                    .disabled(true)
            } else {
                Picker("Camera", selection: Binding(
                    get: { manager.activeCameraID },
                    set: { id in if let id { manager.selectCamera(id) } }
                )) {
                    ForEach(manager.availableCameras) { camera in
                        Text(camera.name).tag(Optional(camera.id))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Divider()

            Toggle("Mirror Horizontally", isOn: Binding(
                get: { manager.isActiveFeedMirrored },
                set: { manager.isActiveFeedMirrored = $0 }
            ))
            .disabled(manager.activeCamera == nil)

            Divider()

            // With the controls hidden, this is the only way to start or stop the feed on Mac.
            Button(manager.isLiveViewActive ? "Stop Live View" : "Start Live View") {
                if manager.isLiveViewActive {
                    manager.stopLiveView()
                } else {
                    manager.startLiveView()
                }
            }
            .keyboardShortcut("l", modifiers: [.command])
            .disabled(manager.connectionState != .connected)
        }
    }
}
