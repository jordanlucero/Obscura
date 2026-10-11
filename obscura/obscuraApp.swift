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

    var body: some Scene {
        WindowGroup {
            ContentView(cameraManager: cameraManager)
                .preferredColorScheme(.dark)
        }
        #if os(macOS)
        Settings {
            SettingsView(manager: cameraManager)
                .preferredColorScheme(.dark)
        }
        #endif
    }
}
