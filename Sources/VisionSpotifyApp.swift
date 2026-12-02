import AVFoundation
import SwiftUI

@main
struct VisionSpotifyApp: App {
    /// Shared by the window and the immersive space so both drive the same Spotify page.
    @StateObject private var model = SpotifyWebViewModel()
    @Environment(\.scenePhase) private var scenePhase
    /// Up to 1.0 so the Digital Crown can take the environment all the way to 360°
    /// (the default progressive range stops short of full surround).
    @State private var immersionStyle: any ImmersionStyle = Self.progressiveStyle
    private static let progressiveStyle = ProgressiveImmersionStyle.progressive(0.0...1.0, initialAmount: 1.0)

    init() {
        configureAudioSession()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        configureAudioSession()
                        model.handleAppBecameActive()
                    }
                }
        }
        .windowStyle(.plain)
        .defaultSize(width: 1280, height: 800)

        ImmersiveSpace(id: SpotifyWebViewModel.immersiveSpaceID) {
            ImmersiveView(model: model)
        }
        .immersionStyle(selection: $immersionStyle, in: Self.progressiveStyle)
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            print("[VisionSpotify] Failed to configure AVAudioSession: \(error.localizedDescription)")
        }
    }
}
