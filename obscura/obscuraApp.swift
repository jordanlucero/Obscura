//
//  obscuraApp.swift
//  obscura
//
//  Created by Jordan Lucero on 3/20/26.
//

import SwiftUI

@main
struct obscuraApp: App {
    @State private var cameraManager: CameraManager
    #if os(iOS)
    /// The link to Obscura on Apple Watch. It starts with the app rather than the window, because the Watch can wake the app in the background before there's a window.
    @State private var watchLink: WatchLink
    #endif
    /// View → Hide Controls. Deliberately not persisted: the controls always come back on launch, since on iPad they hold the way into Settings.
    @State private var areControlsHidden = false

    init() {
        let cameraManager = CameraManager()
        _cameraManager = State(initialValue: cameraManager)
        #if os(iOS)
        _watchLink = State(initialValue: WatchLink(manager: cameraManager))
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView(cameraManager: cameraManager, areControlsHidden: areControlsHidden)
                .preferredColorScheme(.dark)
                #if os(iOS)
                .environment(watchLink)
                #endif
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
