import AVFoundation
import SwiftUI

@main
struct VisionSpotifyApp: App {
    init() {
        configureAudioSession()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .windowStyle(.plain)
        .defaultSize(width: 1280, height: 800)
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
