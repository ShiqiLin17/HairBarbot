//
//  HairBarbotApp.swift
//  HairBarbot
//
//  The user-facing HairBarbot app. (BarBot, in ../BarBot, is the developer test app.)
//  Look and feel: design/README.md and design/style-guide.md.
//

import SwiftUI

@main
struct HairBarbotApp: App {
    /// Saved heads (one per person), shared by every screen.
    @State private var heads = HeadStore()
    /// The cutter over Bluetooth (reconnects to the last one by itself).
    @State private var link = CutterLink()
    /// Head and cutter tracking (front camera + the cutter's sensors), started by the screens that need it.
    @State private var tracker = CutterTracker()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(heads)
                .environment(link)
                .environment(tracker)
        }
    }
}
