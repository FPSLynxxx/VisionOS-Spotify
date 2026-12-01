import MediaPlayer
import UIKit
import WebKit

@MainActor
final class SpotifyMediaBridge {
    static let messageHandlerName = "spotifyNowPlaying"

    private weak var webView: WKWebView?
    private var lastArtworkURL: String?
    private var cachedArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var commandsRegistered = false

    var onPlaybackStateChange: ((Bool, String?) -> Void)?

    func attach(to webView: WKWebView) {
        self.webView = webView
        registerRemoteCommandsIfNeeded()
    }

    func clear() {
        artworkTask?.cancel()
        lastArtworkURL = nil
        cachedArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onPlaybackStateChange?(false, nil)
    }

    func togglePlayPause() {
        triggerPlayPause(desiredPlaying: nil)
    }

    func nextTrack() {
        clickSpotifyButton(testId: "control-button-skip-forward")
    }

    func previousTrack() {
        clickSpotifyButton(testId: "control-button-skip-back")
    }

    func clickLyricsButton() {
        clickSpotifyButton(testId: "lyrics-button")
    }

    func handleScriptMessage(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = (dict["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = (dict["album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artworkURL = (dict["artworkURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isPlaying = (dict["isPlaying"] as? Bool) ?? false

        let formattedLabel: String? = if !title.isEmpty && !artist.isEmpty {
            "\(title) • \(artist)"
        } else if !title.isEmpty {
            title
        } else {
            nil
        }
        onPlaybackStateChange?(isPlaying, formattedLabel)

        guard !title.isEmpty else { return }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]

        if let artworkURL, artworkURL == lastArtworkURL, let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            return
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        guard let artworkURL, !artworkURL.isEmpty, let url = URL(string: artworkURL) else { return }
        lastArtworkURL = artworkURL
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, let image = UIImage(data: data) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                await MainActor.run {
                    guard let self, self.lastArtworkURL == artworkURL else { return }
                    self.cachedArtwork = artwork
                    var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? info
                    updated[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
                }
            } catch {
                // Non-fatal: keep text metadata if artwork fetch fails.
            }
        }
    }

    private func registerRemoteCommandsIfNeeded() {
        guard !commandsRegistered else { return }
        commandsRegistered = true

        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.triggerPlayPause(desiredPlaying: true)
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.triggerPlayPause(desiredPlaying: false)
            }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.triggerPlayPause(desiredPlaying: nil)
            }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.clickSpotifyButton(testId: "control-button-skip-forward")
            }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.clickSpotifyButton(testId: "control-button-skip-back")
            }
            return .success
        }
    }

    private func triggerPlayPause(desiredPlaying: Bool?) {
        let js: String
        switch desiredPlaying {
        case true?:
            js = """
            (function() {
                const btn = document.querySelector('button[data-testid="control-button-playpause"]');
                if (!btn) return;
                const label = (btn.getAttribute('aria-label') || '').toLowerCase();
                if (label.includes('play')) btn.click();
            })();
            """
        case false?:
            js = """
            (function() {
                const btn = document.querySelector('button[data-testid="control-button-playpause"]');
                if (!btn) return;
                const label = (btn.getAttribute('aria-label') || '').toLowerCase();
                if (label.includes('pause')) btn.click();
            })();
            """
        case nil:
            js = """
            (function() {
                const btn = document.querySelector('button[data-testid="control-button-playpause"]');
                if (btn) btn.click();
            })();
            """
        }
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func clickSpotifyButton(testId: String) {
        let js = """
        (function() {
            const btn = document.querySelector('button[data-testid="\(testId)"]');
            if (btn) btn.click();
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // JS script injected into open.spotify.com to report Now Playing metadata & play state to Swift.
    static let metadataObserverScriptSource = """
    (function() {
        if (window.__visionSpotifyMediaBridgeInstalled) return;
        window.__visionSpotifyMediaBridgeInstalled = true;

        let lastPayload = '';

        function readMetadata() {
            const ms = navigator.mediaSession && navigator.mediaSession.metadata;
            const playPauseBtn = document.querySelector('button[data-testid="control-button-playpause"]');
            const playLabel = (playPauseBtn && playPauseBtn.getAttribute('aria-label') || '').toLowerCase();
            const isPlaying = playLabel.includes('pause');

            let title = (ms && ms.title) || '';
            let artist = (ms && ms.artist) || '';
            let album = (ms && ms.album) || '';
            let artworkURL = '';

            if (ms && ms.artwork && ms.artwork.length > 0) {
                artworkURL = ms.artwork[ms.artwork.length - 1].src || '';
            }

            if (!title) {
                const trackEl = document.querySelector('[data-testid="context-item-info-title"]');
                const artistEl = document.querySelector('[data-testid="context-item-info-subtitles"]');
                const imgEl = document.querySelector('[data-testid="cover-art-image"]');
                if (trackEl) title = trackEl.textContent || '';
                if (artistEl) artist = artistEl.textContent || '';
                if (imgEl) artworkURL = imgEl.getAttribute('src') || '';
            }

            if (!title) return;

            const payload = { title, artist, album, artworkURL, isPlaying };
            const serialized = JSON.stringify(payload);
            if (serialized === lastPayload) return;
            lastPayload = serialized;

            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageHandlerName)) {
                window.webkit.messageHandlers.\(messageHandlerName).postMessage(payload);
            }
        }

        const observer = new MutationObserver(readMetadata);
        if (document.body) {
            observer.observe(document.body, { subtree: true, childList: true, attributes: true, attributeFilter: ['aria-label', 'src'] });
        }
        setInterval(readMetadata, 2000);
        readMetadata();
    })();
    """
}
