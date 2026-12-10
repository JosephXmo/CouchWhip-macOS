//
//  RemoCon_macOSApp.swift
//  RemoCon-macOS
//
//  Created by Joseph Phantom on 27/11/2026.
//

import SwiftUI

@main
struct RemoCon_macOSApp: App {
    @StateObject private var setup = ServiceSetup()

    var body: some Scene {
        Window("CouchWhip", id: "control-panel") {
            ContentView(setup: setup)
        }
    }
}
