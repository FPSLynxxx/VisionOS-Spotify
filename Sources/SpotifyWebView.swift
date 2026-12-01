import Combine
import SwiftUI
import UIKit
import WebKit

@MainActor
final class SpotifyWebViewModel: ObservableObject {
    static let homeURL = URL(string: "https://open.spotify.com")!
    static let lyricsURL = URL(string: "https://open.spotify.com/lyrics")!
    static let fullWindowSize = CGSize(width: 1280, height: 800)
    static let miniPlayerWindowSize = CGSize(width: 560, height: 620)

    private enum DefaultsKey {
        static let lastURL = "VisionSpotify.lastURL"
        static let pageZoom = "VisionSpotify.pageZoom"
        static let glassMode = "VisionSpotify.glassMode"
    }

    // Desktop macOS Safari User-Agent so Spotify serves the full web player instead of mobile prompts.
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var isMiniPlayer = false
    @Published var isLyricsMode = false
    @Published var playback = SpotifyPlaybackState()
    @Published var artworkImage: UIImage?
    @Published var nowPlaying: String?

    @Published var pageZoom: Double {
        didSet {
            UserDefaults.standard.set(pageZoom, forKey: DefaultsKey.pageZoom)
            webView?.pageZoom = CGFloat(pageZoom)
        }
    }

    @Published var isGlassMode: Bool {
        didSet {
            UserDefaults.standard.set(isGlassMode, forKey: DefaultsKey.glassMode)
            applyVisualModes()
        }
    }

    weak var webView: WKWebView?
    let mediaBridge = SpotifyMediaBridge()

    init() {
        let savedZoom = UserDefaults.standard.double(forKey: DefaultsKey.pageZoom)
        self.pageZoom = savedZoom > 0 ? savedZoom : 1.1

        if UserDefaults.standard.object(forKey: DefaultsKey.glassMode) == nil {
            self.isGlassMode = true
        } else {
            self.isGlassMode = UserDefaults.standard.bool(forKey: DefaultsKey.glassMode)
        }

        mediaBridge.onStateUpdate = { [weak self] state, image in
            guard let self else { return }
            self.playback = state
            if let image {
                self.artworkImage = image
            } else if state.artworkURL.isEmpty {
                self.artworkImage = nil
            }
            if let label = state.formattedLabel {
                self.nowPlaying = label
            }
        }
    }

    var isPlaying: Bool {
        playback.isPlaying
    }

    var initialURL: URL {
        if let saved = UserDefaults.standard.string(forKey: DefaultsKey.lastURL),
           let url = URL(string: saved),
           url.host == "open.spotify.com" {
            return url
        }
        return Self.homeURL
    }

    func rememberURL(_ url: URL?) {
        guard let url, url.host == "open.spotify.com" else { return }
        if url.path == "/lyrics" { return }
        UserDefaults.standard.set(url.absoluteString, forKey: DefaultsKey.lastURL)
    }

    // MARK: - Navigation

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reload() {
        guard let webView else { return }
        if isLoading {
            webView.stopLoading()
        } else {
            webView.reload()
        }
    }

    func goHome() {
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        webView?.load(URLRequest(url: Self.homeURL))
    }

    // MARK: - Playback Controls

    func previousTrack() {
        mediaBridge.previousTrack()
    }

    func togglePlayPause() {
        mediaBridge.togglePlayPause()
    }

    func nextTrack() {
        mediaBridge.nextTrack()
    }

    func toggleShuffle() {
        mediaBridge.toggleShuffle()
    }

    func toggleRepeat() {
        mediaBridge.toggleRepeat()
    }

    func toggleLike() {
        mediaBridge.toggleLike()
    }

    func seek(to fraction: Double) {
        playback.progress = max(0.0, min(1.0, fraction))
        mediaBridge.seek(to: fraction)
    }

    func setVolume(to fraction: Double) {
        playback.volume = max(0.0, min(1.0, fraction))
        mediaBridge.setVolume(to: fraction)
    }

    func toggleMute() {
        mediaBridge.toggleMute()
    }

    // MARK: - Zoom Controls

    func zoomIn() {
        pageZoom = min(1.6, ((pageZoom + 0.1) * 10).rounded() / 10)
    }

    func zoomOut() {
        pageZoom = max(0.8, ((pageZoom - 0.1) * 10).rounded() / 10)
    }

    func resetZoom() {
        pageZoom = 1.1
    }

    var zoomPercentageText: String {
        "\(Int((pageZoom * 100).rounded()))%"
    }

    // MARK: - Spatial Modes (Liquid Glass Mini Player, Ambient Lyrics, Liquid Glass CSS)

    func toggleGlassMode() {
        isGlassMode.toggle()
    }

    func toggleMiniPlayer() {
        if !isMiniPlayer && isLyricsMode {
            isLyricsMode = false
        }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            isMiniPlayer.toggle()
        }
        applyWindowGeometry(miniPlayer: isMiniPlayer)
        applyVisualModes()
    }

    func toggleLyricsMode() {
        if !isLyricsMode && isMiniPlayer {
            isMiniPlayer = false
            applyWindowGeometry(miniPlayer: false)
        }
        isLyricsMode.toggle()
        applyVisualModes()

        if isLyricsMode {
            if webView?.url?.path != "/lyrics" {
                mediaBridge.clickLyricsButton()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.isLyricsMode, self.webView?.url?.path != "/lyrics" else { return }
                    self.webView?.load(URLRequest(url: Self.lyricsURL))
                }
            }
        } else if webView?.url?.path == "/lyrics" {
            if webView?.canGoBack == true {
                webView?.goBack()
            } else {
                webView?.load(URLRequest(url: Self.homeURL))
            }
        }
    }

    func applyWindowGeometry(miniPlayer: Bool) {
        let targetSize = miniPlayer ? Self.miniPlayerWindowSize : Self.fullWindowSize
        if let windowScene = webView?.window?.windowScene {
            let preferences = UIWindowScene.GeometryPreferences.Vision(size: targetSize)
            windowScene.requestGeometryUpdate(preferences) { error in
                print("[VisionSpotify] Geometry update error: \(error.localizedDescription)")
            }
        }
    }

    func applyVisualModes() {
        let setAttr: (String, Bool) -> String = { attr, enabled in
            enabled
                ? "document.documentElement.setAttribute('\(attr)', 'true');"
                : "document.documentElement.removeAttribute('\(attr)');"
        }
        let js = """
        \(setAttr("data-vision-lyrics", isLyricsMode))
        \(setAttr("data-vision-glass", isGlassMode))
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - Session & Metadata

    func clearSession() {
        UserDefaults.standard.removeObject(forKey: DefaultsKey.lastURL)
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in
                self?.nowPlaying = nil
                self?.artworkImage = nil
                self?.playback = SpotifyPlaybackState()
                self?.isLyricsMode = false
                if self?.isMiniPlayer == true {
                    self?.isMiniPlayer = false
                    self?.applyWindowGeometry(miniPlayer: false)
                }
                self?.mediaBridge.clear()
                self?.goHome()
            }
        }
    }

    func updateNowPlaying(from title: String?) {
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return
        }
        if raw.contains("•") || raw.contains("·") {
            nowPlaying = raw
        } else if raw.lowercased().hasPrefix("spotify") {
            if !isPlaying {
                nowPlaying = nil
            }
        }
    }
}

struct SpotifyWebView: UIViewRepresentable {
    @ObservedObject var model: SpotifyWebViewModel

    // Liquid Glass CSS + banner hiding + Ambient Lyrics layout.
    private static let injectedCSSScriptSource = """
    (function() {
        if (document.getElementById('vision-spotify-style')) return;
        const style = document.createElement('style');
        style.id = 'vision-spotify-style';
        style.textContent = `
            /* Hide Install App & Premium upsell prompts */
            a[href*="/download"],
            a[href*="/premium"],
            button[data-testid="upgrade-button"],
            [data-testid="install-app-button"],
            [data-testid="upsell-banner"],
            [data-testid="download-app-banner"],
            .Root__top-container [aria-label="Install App"],
            .Root__top-container [aria-label="Explore Premium"] {
                display: none !important;
            }

            /* Liquid Glass CSS Theme for visionOS */
            html[data-vision-glass="true"],
            html[data-vision-glass="true"] body,
            html[data-vision-glass="true"] #main,
            html[data-vision-glass="true"] .Root__top-container {
                background: transparent !important;
                background-color: transparent !important;
            }

            html[data-vision-glass="true"] .Root__main-view,
            html[data-vision-glass="true"] .Root__nav-bar,
            html[data-vision-glass="true"] [data-testid="left-sidebar"],
            html[data-vision-glass="true"] [data-testid="right-sidebar"] {
                background: linear-gradient(135deg, rgba(255, 255, 255, 0.11), rgba(14, 18, 22, 0.48)) !important;
                -webkit-backdrop-filter: blur(28px) saturate(180%) !important;
                backdrop-filter: blur(28px) saturate(180%) !important;
                border: 1px solid rgba(255, 255, 255, 0.14) !important;
                box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.16), 0 8px 32px rgba(0, 0, 0, 0.25) !important;
                border-radius: 18px !important;
            }

            html[data-vision-glass="true"] .Root__now-playing-bar,
            html[data-vision-glass="true"] footer[data-testid="now-playing-bar"] {
                background: linear-gradient(180deg, rgba(255, 255, 255, 0.12), rgba(10, 12, 16, 0.62)) !important;
                -webkit-backdrop-filter: blur(34px) saturate(190%) !important;
                backdrop-filter: blur(34px) saturate(190%) !important;
                border: 1px solid rgba(255, 255, 255, 0.16) !important;
                box-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.18), 0 12px 36px rgba(0, 0, 0, 0.32) !important;
                border-radius: 20px !important;
            }

            /* Ambient Lyrics mode: hide sidebars & top bar so lyrics fill the spatial window */
            html[data-vision-lyrics="true"] [data-testid="left-sidebar"],
            html[data-vision-lyrics="true"] [data-testid="right-sidebar"],
            html[data-vision-lyrics="true"] [data-testid="global-nav-bar"],
            html[data-vision-lyrics="true"] .Root__nav-bar,
            html[data-vision-lyrics="true"] .Root__top-bar {
                display: none !important;
            }

            html[data-vision-lyrics="true"] .Root__top-container {
                grid-template-columns: 1fr !important;
                padding: 0 !important;
            }
        `;
        (document.head || document.documentElement).appendChild(style);
    })();
    """

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let userScript = WKUserScript(
            source: Self.injectedCSSScriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(userScript)

        let mediaObserverScript = WKUserScript(
            source: SpotifyMediaBridge.metadataObserverScriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        config.userContentController.addUserScript(mediaObserverScript)
        config.userContentController.add(context.coordinator, name: SpotifyMediaBridge.messageHandlerName)

        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        prefs.preferredContentMode = .desktop
        config.defaultWebpagePreferences = prefs

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = SpotifyWebViewModel.desktopUserAgent
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.pageZoom = CGFloat(model.pageZoom)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear

        context.coordinator.observeTitle(of: webView)
        model.webView = webView
        model.mediaBridge.attach(to: webView)
        webView.load(URLRequest(url: model.initialURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Navigation, zoom, and modes are driven via SpotifyWebViewModel actions.
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        private let model: SpotifyWebViewModel
        private var titleObservation: NSKeyValueObservation?

        init(model: SpotifyWebViewModel) {
            self.model = model
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == SpotifyMediaBridge.messageHandlerName else { return }
            let body = message.body
            Task { @MainActor in
                model.mediaBridge.handleScriptMessage(body)
            }
        }

        func observeTitle(of webView: WKWebView) {
            titleObservation = webView.observe(\.title, options: [.new]) { [weak self] view, _ in
                let newTitle = view.title
                Task { @MainActor in
                    self?.model.updateNowPlaying(from: newTitle)
                }
            }
        }

        private func syncState(_ webView: WKWebView, saveURL: Bool = false) {
            let currentTitle = webView.title
            let currentURL = webView.url
            Task { @MainActor in
                model.canGoBack = webView.canGoBack
                model.canGoForward = webView.canGoForward
                model.isLoading = webView.isLoading
                model.updateNowPlaying(from: currentTitle)
                model.applyVisualModes()
                if saveURL {
                    model.rememberURL(currentURL)
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            syncState(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            syncState(webView, saveURL: true)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            syncState(webView)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            syncState(webView)
        }

        // Handle target="_blank" / OAuth login popups (Google, Apple, Facebook) in the same WebView.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            preferences.preferredContentMode = .desktop
            decisionHandler(.allow, preferences)
        }
    }
}
