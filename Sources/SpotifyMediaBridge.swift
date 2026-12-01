import MediaPlayer
import UIKit
import WebKit

struct CoverflowItem: Identifiable, Equatable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let artworkURL: String
    let href: String
}

struct SpotifyPlaybackState: Equatable {
    var title: String = ""
    var artist: String = ""
    var album: String = ""
    var contextName: String = ""
    var artworkURL: String = ""
    var isPlaying: Bool = false
    var isShuffled: Bool = false
    var repeatMode: String = "off" // "off" | "context" | "track"
    var isLiked: Bool = false
    var hasLyrics: Bool = false
    var lyricsLines: [String] = []
    var activeLyricIndex: Int = -1
    var coverflowItems: [CoverflowItem] = []
    var positionText: String = "0:00"
    var durationText: String = "0:00"
    var progress: Double = 0.0
    var volume: Double = 0.75

    var formattedLabel: String? {
        if !title.isEmpty && !artist.isEmpty {
            return "\(title) • \(artist)"
        }
        return title.isEmpty ? nil : title
    }
}

@MainActor
final class SpotifyMediaBridge {
    static let messageHandlerName = "spotifyNowPlaying"

    private weak var webView: WKWebView?
    private var lastArtworkURL: String?
    private var cachedArtwork: MPMediaItemArtwork?
    private var cachedArtworkImage: UIImage?
    private var artworkTask: Task<Void, Never>?
    private var commandsRegistered = false

    var onStateUpdate: ((SpotifyPlaybackState, UIImage?) -> Void)?

    func attach(to webView: WKWebView) {
        self.webView = webView
        registerRemoteCommandsIfNeeded()
    }

    func clear() {
        artworkTask?.cancel()
        lastArtworkURL = nil
        cachedArtwork = nil
        cachedArtworkImage = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onStateUpdate?(SpotifyPlaybackState(), nil)
    }

    // MARK: - Playback Actions

    func togglePlayPause() {
        triggerPlayPause(desiredPlaying: nil)
    }

    func nextTrack() {
        clickSpotifyButton(testId: "control-button-skip-forward")
    }

    func previousTrack() {
        clickSpotifyButton(testId: "control-button-skip-back")
    }

    private static let clickHelperJS = """
    function __visionClick(el) {
        if (!el) return;
        const rect = el.getBoundingClientRect();
        const opts = {
            bubbles: true,
            cancelable: true,
            view: window,
            clientX: rect.left + rect.width / 2,
            clientY: rect.top + rect.height / 2,
            button: 0
        };
        el.dispatchEvent(new PointerEvent('pointerdown', opts));
        el.dispatchEvent(new MouseEvent('mousedown', opts));
        el.dispatchEvent(new PointerEvent('pointerup', opts));
        el.dispatchEvent(new MouseEvent('mouseup', opts));
        el.click();
    }
    """

    func toggleShuffle() {
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const bar = document.querySelector('footer[data-testid="now-playing-bar"], .Root__now-playing-bar') || document;
            const btn = bar.querySelector('button[data-testid="control-button-shuffle"]')
                || bar.querySelector('button[aria-label*="shuffle" i]')
                || document.querySelector('button[data-testid="control-button-shuffle"]')
                || document.querySelector('button[aria-label*="shuffle" i]');
            __visionClick(btn);
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func toggleRepeat() {
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const bar = document.querySelector('footer[data-testid="now-playing-bar"], .Root__now-playing-bar') || document;
            const btn = bar.querySelector('button[data-testid="control-button-repeat"]')
                || bar.querySelector('button[aria-label*="repeat" i]')
                || document.querySelector('button[data-testid="control-button-repeat"]')
                || document.querySelector('button[aria-label*="repeat" i]');
            __visionClick(btn);
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func toggleLike() {
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const bar = document.querySelector('footer[data-testid="now-playing-bar"], .Root__now-playing-bar');
            const btn = (bar && bar.querySelector('button[data-testid="add-button"]'))
                || document.querySelector('button[data-testid="add-button"]');
            __visionClick(btn);
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func clickLyricsButton() {
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const btn = document.querySelector('button[data-testid="lyrics-button"]')
                || document.querySelector('button[aria-label*="lyrics" i]');
            if (btn && !btn.disabled && btn.getAttribute('aria-disabled') !== 'true') {
                __visionClick(btn);
            }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func seekToLyric(index: Int) {
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const lines = document.querySelectorAll('[data-testid="fullscreen-lyric"]');
            if (lines && lines[\(index)]) {
                __visionClick(lines[\(index)]);
            }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // Navigate inside Spotify's React Router without reloading the page (keeps music playing!).
    func navigateSPA(path: String) {
        let encodedPath: String
        if let data = try? JSONEncoder().encode(path),
           let json = String(data: data, encoding: .utf8) {
            encodedPath = json
        } else {
            return
        }
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const targetPath = \(encodedPath);
            const links = document.querySelectorAll('a[href]');
            for (const link of links) {
                if (link.getAttribute('href') === targetPath) {
                    __visionClick(link);
                    return;
                }
            }
            if (window.location.pathname !== targetPath) {
                window.history.pushState({}, '', targetPath);
                window.dispatchEvent(new PopStateEvent('popstate'));
            }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func seek(to fraction: Double) {
        let clamped = max(0.0, min(1.0, fraction))
        let js = """
        (function() {
            const bar = document.querySelector('[data-testid="playback-progressbar"] [data-testid="progress-bar"]')
                || document.querySelector('[data-testid="playback-progressbar"]');
            if (!bar) return;
            const rect = bar.getBoundingClientRect();
            const x = rect.left + rect.width * \(clamped);
            const y = rect.top + rect.height / 2;
            const opts = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0 };
            bar.dispatchEvent(new PointerEvent('pointerdown', opts));
            bar.dispatchEvent(new MouseEvent('mousedown', opts));
            bar.dispatchEvent(new PointerEvent('pointerup', opts));
            bar.dispatchEvent(new MouseEvent('mouseup', opts));
            bar.dispatchEvent(new MouseEvent('click', opts));
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func setVolume(to fraction: Double) {
        let clamped = max(0.0, min(1.0, fraction))
        let js = """
        (function() {
            const bar = document.querySelector('[data-testid="volume-bar"] [data-testid="progress-bar"]')
                || document.querySelector('[data-testid="volume-bar"]');
            if (!bar) return;
            const rect = bar.getBoundingClientRect();
            const x = rect.left + rect.width * \(clamped);
            const y = rect.top + rect.height / 2;
            const opts = { bubbles: true, cancelable: true, clientX: x, clientY: y, button: 0 };
            bar.dispatchEvent(new PointerEvent('pointerdown', opts));
            bar.dispatchEvent(new MouseEvent('mousedown', opts));
            bar.dispatchEvent(new PointerEvent('pointerup', opts));
            bar.dispatchEvent(new MouseEvent('mouseup', opts));
            bar.dispatchEvent(new MouseEvent('click', opts));
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func toggleMute() {
        clickSpotifyButton(testId: "volume-bar-toggle-mute-button")
    }

    // MARK: - Script Message Handling

    func handleScriptMessage(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }

        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = (dict["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = (dict["album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let contextName = (dict["contextName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artworkURL = (dict["artworkURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isPlaying = (dict["isPlaying"] as? Bool) ?? false
        let isShuffled = (dict["isShuffled"] as? Bool) ?? false
        let repeatMode = (dict["repeatMode"] as? String) ?? "off"
        let isLiked = (dict["isLiked"] as? Bool) ?? false
        let hasLyrics = (dict["hasLyrics"] as? Bool) ?? false
        let lyricsLines = (dict["lyricsLines"] as? [String]) ?? []
        let activeLyricIndex = (dict["activeLyricIndex"] as? Int) ?? -1
        let rawCoverflow = (dict["coverflowItems"] as? [[String: Any]]) ?? []
        let coverflowItems: [CoverflowItem] = rawCoverflow.compactMap { item in
            guard let title = item["title"] as? String, !title.isEmpty,
                  let artworkURL = item["artworkURL"] as? String, !artworkURL.isEmpty,
                  let href = item["href"] as? String, !href.isEmpty else {
                return nil
            }
            let subtitle = (item["subtitle"] as? String) ?? ""
            return CoverflowItem(id: href, title: title, subtitle: subtitle, artworkURL: artworkURL, href: href)
        }
        let positionText = (dict["positionText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0:00"
        let durationText = (dict["durationText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0:00"
        let progress = (dict["progress"] as? Double) ?? 0.0
        let volume = (dict["volume"] as? Double) ?? 0.75

        let state = SpotifyPlaybackState(
            title: title,
            artist: artist,
            album: album,
            contextName: contextName.isEmpty ? album : contextName,
            artworkURL: artworkURL,
            isPlaying: isPlaying,
            isShuffled: isShuffled,
            repeatMode: repeatMode,
            isLiked: isLiked,
            hasLyrics: hasLyrics,
            lyricsLines: lyricsLines,
            activeLyricIndex: activeLyricIndex,
            coverflowItems: coverflowItems,
            positionText: positionText.isEmpty ? "0:00" : positionText,
            durationText: durationText.isEmpty ? "0:00" : durationText,
            progress: max(0.0, min(1.0, progress)),
            volume: max(0.0, min(1.0, volume))
        )

        onStateUpdate?(state, artworkURL == lastArtworkURL ? cachedArtworkImage : nil)

        guard !title.isEmpty else { return }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]

        if !artworkURL.isEmpty, artworkURL == lastArtworkURL, let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            return
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        guard !artworkURL.isEmpty, let url = URL(string: artworkURL) else { return }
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
                    self.cachedArtworkImage = image
                    var updated = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? info
                    updated[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = updated
                    self.onStateUpdate?(state, image)
                }
            } catch {
                // Non-fatal: keep text metadata if artwork fetch fails.
            }
        }
    }

    // MARK: - System Remote Commands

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
                \(Self.clickHelperJS)
                const btn = document.querySelector('button[data-testid="control-button-playpause"]');
                if (!btn) return;
                const label = (btn.getAttribute('aria-label') || '').toLowerCase();
                if (label.includes('play')) __visionClick(btn);
            })();
            """
        case false?:
            js = """
            (function() {
                \(Self.clickHelperJS)
                const btn = document.querySelector('button[data-testid="control-button-playpause"]');
                if (!btn) return;
                const label = (btn.getAttribute('aria-label') || '').toLowerCase();
                if (label.includes('pause')) __visionClick(btn);
            })();
            """
        case nil:
            js = """
            (function() {
                \(Self.clickHelperJS)
                const btn = document.querySelector('button[data-testid="control-button-playpause"]');
                __visionClick(btn);
            })();
            """
        }
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    private func clickSpotifyButton(testId: String) {
        let js = """
        (function() {
            \(Self.clickHelperJS)
            const btn = document.querySelector('button[data-testid="\(testId)"]');
            __visionClick(btn);
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // JS script injected into open.spotify.com to report Now Playing metadata, controls state, and progress to Swift.
    static let metadataObserverScriptSource = """
    (function() {
        if (window.__visionSpotifyMediaBridgeInstalled) return;
        window.__visionSpotifyMediaBridgeInstalled = true;

        let lastPayload = '';

        function parseTimeToSeconds(text) {
            if (!text) return 0;
            const parts = text.trim().split(':').map(Number);
            if (parts.some(isNaN)) return 0;
            if (parts.length === 2) return parts[0] * 60 + parts[1];
            if (parts.length === 3) return parts[0] * 3600 + parts[1] * 60 + parts[2];
            return 0;
        }

        function readMetadata() {
            const ms = navigator.mediaSession && navigator.mediaSession.metadata;
            const playPauseBtn = document.querySelector('button[data-testid="control-button-playpause"]');
            const playLabel = (playPauseBtn && playPauseBtn.getAttribute('aria-label') || '').toLowerCase();
            const isPlaying = playLabel.includes('pause');

            const bar = document.querySelector('footer[data-testid="now-playing-bar"], .Root__now-playing-bar') || document;

            const shuffleBtn = bar.querySelector('button[data-testid="control-button-shuffle"]')
                || bar.querySelector('button[aria-label*="shuffle" i]');
            const shuffleLabel = (shuffleBtn && shuffleBtn.getAttribute('aria-label') || '').toLowerCase();
            const isShuffled = !!(shuffleBtn && (
                shuffleBtn.getAttribute('aria-checked') === 'true'
                || shuffleBtn.getAttribute('aria-checked') === 'mixed'
                || shuffleLabel.includes('disable')
            ));

            const repeatBtn = bar.querySelector('button[data-testid="control-button-repeat"]')
                || bar.querySelector('button[aria-label*="repeat" i]');
            let repeatMode = 'off';
            if (repeatBtn) {
                const checked = repeatBtn.getAttribute('aria-checked');
                const repeatLabel = (repeatBtn.getAttribute('aria-label') || '').toLowerCase();
                if (checked === 'mixed' || repeatLabel.includes('disable repeat one')) repeatMode = 'track';
                else if (checked === 'true' || repeatLabel.includes('disable')) repeatMode = 'context';
            }

            const likeBtn = bar.querySelector('button[data-testid="add-button"]')
                || document.querySelector('button[data-testid="add-button"]');
            const isLiked = !!(likeBtn && likeBtn.getAttribute('aria-checked') === 'true');

            const posEl = document.querySelector('[data-testid="playback-position"]');
            const durEl = document.querySelector('[data-testid="playback-duration"]');
            const positionText = (posEl && posEl.textContent) ? posEl.textContent.trim() : '0:00';
            const durationText = (durEl && durEl.textContent) ? durEl.textContent.trim() : '0:00';
            const posSec = parseTimeToSeconds(positionText);
            const durSec = parseTimeToSeconds(durationText);
            const progress = durSec > 0 ? Math.min(1, Math.max(0, posSec / durSec)) : 0;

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

            const contextEl = document.querySelector('[data-testid="context-link"]')
                || document.querySelector('[data-testid="now-playing-view"] a[href*="/playlist/"]')
                || document.querySelector('[data-testid="now-playing-view"] a[href*="/album/"]');
            const contextName = (contextEl && contextEl.textContent) ? contextEl.textContent.trim() : album;

            const lyricsBtn = bar.querySelector('button[data-testid="lyrics-button"]')
                || document.querySelector('button[data-testid="lyrics-button"]');
            const hasLyrics = !!(lyricsBtn && !lyricsBtn.disabled && lyricsBtn.getAttribute('aria-disabled') !== 'true');

            const lyricEls = Array.from(document.querySelectorAll('[data-testid="fullscreen-lyric"]'));
            const lyricsLines = [];
            let activeLyricIndex = -1;
            lyricEls.forEach((el, idx) => {
                const text = (el.textContent || '').trim();
                lyricsLines.push(text);
                const cls = el.className || '';
                const styleColor = window.getComputedStyle(el).color || '';
                if (cls.includes('active') || el.getAttribute('aria-current') === 'true' || styleColor === 'rgb(255, 255, 255)') {
                    activeLyricIndex = idx;
                }
            });

            const volInput = document.querySelector('[data-testid="volume-bar"] input[type="range"]');
            let volume = 0.75;
            if (volInput) {
                const rawVol = parseFloat(volInput.value);
                const maxVol = parseFloat(volInput.max) || 1;
                if (!isNaN(rawVol) && maxVol > 0) {
                    volume = Math.min(1, Math.max(0, rawVol / maxVol));
                }
            }

            // Scrape visible playlists/albums/mixes for 3D Spatial Coverflow
            const coverflowItems = [];
            const seenHrefs = new Set();
            const cardNodes = document.querySelectorAll('[data-testid="card-click-handler"], [data-testid="shortcut"], [data-testid="herocard-click-handler"]');
            for (const card of cardNodes) {
                if (coverflowItems.length >= 24) break;
                const container = card.closest('[role="group"], [data-testid="grid-container"] > div, li') || card.parentElement || card;
                const link = container.querySelector('a[href*="/playlist/"], a[href*="/album/"], a[href*="/artist/"], a[href*="/collection/"]')
                    || card.querySelector('a[href]');
                const img = container.querySelector('img[src^="https://"]');
                if (!link || !img) continue;
                const href = link.getAttribute('href') || '';
                if (!href || seenHrefs.has(href)) continue;
                seenHrefs.add(href);
                const titleEl = container.querySelector('a[title], p[data-encore-id="text"], [data-testid="card-title"]') || link;
                const titleText = (titleEl.getAttribute('title') || titleEl.textContent || '').trim();
                if (!titleText) continue;
                const subEl = container.querySelector('div[data-encore-id="text"]:not(:first-child), span[data-encore-id="text"]');
                const subtitleText = (subEl && subEl.textContent && subEl.textContent.trim() !== titleText) ? subEl.textContent.trim() : '';
                coverflowItems.push({
                    title: titleText,
                    subtitle: subtitleText,
                    artworkURL: img.getAttribute('src') || '',
                    href: href
                });
            }

            const payload = {
                title, artist, album, contextName, artworkURL,
                isPlaying, isShuffled, repeatMode, isLiked,
                hasLyrics, lyricsLines, activeLyricIndex, coverflowItems,
                positionText, durationText, progress, volume
            };
            const serialized = JSON.stringify(payload);
            if (serialized === lastPayload) return;
            lastPayload = serialized;

            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageHandlerName)) {
                window.webkit.messageHandlers.\(messageHandlerName).postMessage(payload);
            }
        }

        let pendingReadTimer = null;
        function scheduleRead() {
            if (pendingReadTimer !== null) return;
            pendingReadTimer = setTimeout(() => {
                pendingReadTimer = null;
                readMetadata();
            }, 150);
        }

        const observer = new MutationObserver(scheduleRead);
        if (document.body) {
            observer.observe(document.body, {
                subtree: true,
                childList: true,
                attributes: true,
                attributeFilter: ['aria-label', 'aria-checked', 'src']
            });
        }
        setInterval(readMetadata, 1000);
        readMetadata();
    })();
    """
}
