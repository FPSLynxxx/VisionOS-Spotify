import SwiftUI

@main
struct VisionSpotifyApp: App {
    /// Shared by all windows and the immersive space so every surface drives the same Spotify page.
    @StateObject private var model = SpotifyWebViewModel()
    @Environment(\.scenePhase) private var scenePhase
    /// Up to 1.0 so the Digital Crown can take the environment all the way to 360°
    /// (the default progressive range stops short of full surround).
    @State private var immersionStyle: any ImmersionStyle = Self.progressiveStyle
    private static let progressiveStyle = ProgressiveImmersionStyle.progressive(0.0...1.0, initialAmount: 1.0)

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhase(newPhase)
                }
        }
        .windowStyle(.plain)
        .defaultSize(width: 1280, height: 800)

        // Detached Multi-Window Floating Mini Player (pin anywhere in your room)
        WindowGroup(id: SpotifyWebViewModel.floatingMiniWindowID) {
            MiniPlayerView(model: model, isDetachedWindow: true)
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhase(newPhase)
                }
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultSize(width: 540, height: 640)

        // Detached Multi-Window Floating Transparent Lyrics (pin anywhere while multitasking)
        WindowGroup(id: SpotifyWebViewModel.floatingLyricsWindowID) {
            FloatingLyricsWindowView(model: model)
                .onChange(of: scenePhase) { _, newPhase in
                    handleScenePhase(newPhase)
                }
        }
        .windowStyle(.plain)
        .defaultSize(width: 820, height: 320)

        ImmersiveSpace(id: SpotifyWebViewModel.immersiveSpaceID) {
            ImmersiveView(model: model)
        }
        .immersionStyle(selection: $immersionStyle, in: Self.progressiveStyle)
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            model.handleAppBecameActive()
        case .background:
            model.handleAppDidEnterBackground()
        case .inactive:
            break
        @unknown default:
            break
        }
    }
}
