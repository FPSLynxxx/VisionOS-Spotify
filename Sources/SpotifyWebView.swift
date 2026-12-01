import Combine
import SwiftUI
import UIKit
import WebKit

@MainActor
final class SpotifyWebViewModel: ObservableObject {
    static let homeURL = URL(string: "https://open.spotify.com")!
    static let fullWindowSize = CGSize(width: 1280, height: 800)
    static let compactWindowSize = CGSize(width: 560, height: 260)

    // Desktop macOS Safari User-Agent so Spotify serves the full web player instead of mobile prompts.
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var isCompact = false
    @Published var nowPlaying: String?

    weak var webView: WKWebView?
    let mediaBridge = SpotifyMediaBridge()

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
        webView?.load(URLRequest(url: Self.homeURL))
    }

    func toggleCompactMode() {
        isCompact.toggle()
        applyCompactMode(isCompact)
    }

    func applyCompactMode(_ compact: Bool) {
        let targetSize = compact ? Self.compactWindowSize : Self.fullWindowSize

        if let windowScene = webView?.window?.windowScene {
            let preferences = UIWindowScene.GeometryPreferences.Vision(size: targetSize)
            windowScene.requestGeometryUpdate(preferences) { error in
                print("[VisionSpotify] Geometry update error: \(error.localizedDescription)")
            }
        }

        let js = compact
            ? "document.documentElement.setAttribute('data-vision-compact', 'true');"
            : "document.documentElement.removeAttribute('data-vision-compact');"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func clearSession() {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in
                self?.nowPlaying = nil
                self?.mediaBridge.clear()
                self?.goHome()
            }
        }
    }

    func updateNowPlaying(from title: String?) {
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            nowPlaying = nil
            return
        }
        // Spotify sets document.title to "Track • Artist" while playing, and "Spotify – ..." when idle.
        if raw.contains("•") || raw.contains("·") {
            nowPlaying = raw
        } else if raw.lowercased().hasPrefix("spotify") {
            nowPlaying = nil
        } else {
            nowPlaying = raw
        }
    }
}

struct SpotifyWebView: UIViewRepresentable {
    @ObservedObject var model: SpotifyWebViewModel

    // Hides "Install App" / "Explore Premium" banners and adds clean compact-mode layout CSS.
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

            /* Compact mini-player layout when toggled from the visionOS ornament */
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
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear

        context.coordinator.observeTitle(of: webView)
        model.webView = webView
        model.mediaBridge.attach(to: webView)
        webView.load(URLRequest(url: SpotifyWebViewModel.homeURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Navigation and compact mode are driven via SpotifyWebViewModel actions.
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

        private func syncState(_ webView: WKWebView) {
            let currentTitle = webView.title
            Task { @MainActor in
                model.canGoBack = webView.canGoBack
                model.canGoForward = webView.canGoForward
                model.isLoading = webView.isLoading
                model.updateNowPlaying(from: currentTitle)
                if model.isCompact {
                    model.applyCompactMode(true)
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            syncState(webView)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            syncState(webView)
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
