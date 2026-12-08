//
//  ContentView.swift
//  BarBot
//
//  The app's main screen: tabs along the bottom for each tool.
//

import SwiftUI

struct ContentView: View {
    /// Saved heads, shared by every tab (made in Scan, used by tracking).
    @State private var heads = HeadStore()
    /// The Bluetooth link to the cutter. Kept here so it stays connected when switching tabs.
    @State private var cutter = CutterLink()

    var body: some View {
        TabView {
            Tab("Scan", systemImage: "cube.transparent") {
                ScanView()
            }
            Tab("Track", systemImage: "face.dashed") {
                TrackView()
            }
            Tab("Cutter", systemImage: "antenna.radiowaves.left.and.right") {
                CutterTestView()
            }
            Tab("Guard", systemImage: "arrow.up.and.down.square") {
                GuardView()
            }
            Tab("Cutter Track", systemImage: "scope") {
                CutterTrackView()
            }
            // Sixth tab: on iPhone it sits under "More".
            Tab("Depth Check", systemImage: "ruler") {
                DepthCheckView()
            }
        }
        .environment(heads)
        .environment(cutter)
    }
}

#Preview {
    ContentView()
}
