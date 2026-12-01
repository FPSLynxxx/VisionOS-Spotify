import Combine
import SwiftUI
import UIKit
import WebKit

@MainActor
final class SpotifyWebViewModel: ObservableObject {
    static let homeURL = URL(string: "https://open.spotify.com")!
    static let lyricsURL = URL(string: "https://open.spotify.com/lyrics")!
    static let fullWindowSize = CGSize(width: 1280, height: 800)
    static let compactWindowSize = CGSize(width: 560, height: 260)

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
    @Published var isCompact = false
    @Published var isLyricsMode = false
    @Published var isPlaying = false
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

        mediaBridge.onPlaybackStateChange = { [weak self] playing, label in
            self?.isPlaying = playing
            if let label, !label.isEmpty {
                self?.nowPlaying = label
            }
        }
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
        // Do not persist transient lyrics route as the cold-launch landing page.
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

    // MARK: - Spatial Modes (Compact, Ambient Lyrics, Vision Glass)

    func toggleGlassMode() {
        isGlassMode.toggle()
    }

    func toggleCompactMode() {
        if !isCompact && isLyricsMode {
            isLyricsMode = false
        }
        isCompact.toggle()
        applyWindowGeometry(compact: isCompact)
        applyVisualModes()
    }

    func toggleLyricsMode() {
        if !isLyricsMode && isCompact {
            isCompact = false
            applyWindowGeometry(compact: false)
        }
        isLyricsMode.toggle()
        applyVisualModes()

        if isLyricsMode {
            if webView?.url?.path != "/lyrics" {
                mediaBridge.clickLyricsButton()
                // Fallback if Spotify's lyrics button isn't mounted yet.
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

    func applyWindowGeometry(compact: Bool) {
        let targetSize = compact ? Self.compactWindowSize : Self.fullWindowSize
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
        \(setAttr("data-vision-compact", isCompact))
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
                self?.isPlaying = false
                self?.isLyricsMode = false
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

    // Hides "Install App" / upsell banners and styles Vision Glass, Compact, and Ambient Lyrics modes.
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

            /* Translucent Vision Glass mode */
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
                background-color: rgba(14, 16, 18, 0.52) !important;
            }

            html[data-vision-glass="true"] .Root__now-playing-bar,
            html[data-vision-glass="true"] footer[data-testid="now-playing-bar"] {
                background-color: rgba(10, 12, 14, 0.68) !important;
            }

            /* Compact mini-player layout */
            html[data-vision-compact="true"] [data-testid="left-sidebar"],
            html[data-vision-compact="true"] [data-testid="global-nav-bar"],
            html[data-vision-compact="true"] [data-testid="right-sidebar"],
            html[data-vision-compact="true"] .Root__nav-bar,
            html[data-vision-compact="true"] .Root__top-bar,
            html[data-vision-compact="true"] .Root__main-view {
                display: none !important;
            }

            html[data-vision-compact="true"] .Root__now-playing-bar,
            html[data-vision-compact="true"] footer[data-testid="now-playing-bar"] {
                position: fixed !important;
                inset: 0 !important;
                width: 100vw !important;
                height: 100vh !important;
                display: flex !important;
                align-items: center !important;
                justify-content: center !important;
                padding: 16px !important;
                box-sizing: border-box !important;
                z-index: 9999 !important;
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
