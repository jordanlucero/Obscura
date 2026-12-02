//
//  obscuraApp.swift
//  obscura
//
//  Created by Jordan Lucero on 3/20/26.
//

import SwiftUI

@main
struct obscuraApp: App {
    @State private var cameraManager = CameraManager()
    /// View → Hide Controls. Deliberately not persisted: the controls always come back on launch, since on iPad they hold the way into Settings.
    @State private var areControlsHidden = false

    var body: some Scene {
        WindowGroup {
            ContentView(cameraManager: cameraManager, areControlsHidden: areControlsHidden)
                .preferredColorScheme(.dark)
        }
        .commands {
            if PlatformFeatures.hasMenuBar {
                CameraCommands(manager: cameraManager, areControlsHidden: $areControlsHidden)
            }
        }
        #if os(macOS)
        Settings {
            SettingsView(manager: cameraManager)
                .preferredColorScheme(.dark)
        }
        #endif
    }
}
