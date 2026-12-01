import AVFoundation
import SwiftUI

@main
struct VisionSpotifyApp: App {
    /// Shared by the window and the immersive space so both drive the same Spotify page.
    @StateObject private var model = SpotifyWebViewModel()
    @State private var immersionStyle: any ImmersionStyle = .progressive

    init() {
        configureAudioSession()
        NSLog("[VisionSpotify] App launched")
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
        }
        .windowStyle(.plain)
        .defaultSize(width: 1280, height: 800)

        ImmersiveSpace(id: SpotifyWebViewModel.immersiveSpaceID) {
            ImmersiveView(model: model)
        }
        .immersionStyle(selection: $immersionStyle, in: .progressive)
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
