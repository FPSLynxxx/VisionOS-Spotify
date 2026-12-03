import MediaPlayer
import UIKit
import WebKit

/// Where a Coverflow card was scraped from; decides its place in the carousel.
enum CoverflowKind: String, Codable {
    case mix        // Daily Mix N, Discover Weekly, Release Radar, other "Made For You" mixes
    case recent     // Home "Recently played" / "Jump back in" shelves and top shortcuts grid
    case library    // Your Library sidebar rows (fallback when few recents are known)
    case other      // Any other visible card
}

struct CoverflowItem: Identifiable, Equatable, Hashable, Codable {
    let id: String
    let title: String
    let subtitle: String
    let artworkURL: String
    let href: String
    let kind: CoverflowKind

    func withUpgradedArtwork() -> CoverflowItem {
        let upgraded = SpotifyMediaBridge.upgradeArtworkURL(artworkURL)
        guard upgraded != artworkURL else { return self }
        return CoverflowItem(id: id, title: title, subtitle: subtitle, artworkURL: upgraded, href: href, kind: kind)
    }
}

/// Accumulates mixes and recently played items across page visits, so Coverflow stays populated
/// even when the current page (e.g. a playlist) shows none of them. Persisted between launches.
struct CoverflowLibrary: Codable, Equatable {
    private(set) var mixes: [CoverflowItem] = []
    private(set) var recents: [CoverflowItem] = []
    private(set) var libraryRows: [CoverflowItem] = []
    private(set) var others: [CoverflowItem] = []

    static let maxRecents = 24
    static let maxItems = 48

    var needsHomeScan: Bool { mixes.isEmpty || recents.isEmpty }

    /// Ingest one page scrape. Scrape order is Spotify's display order, i.e. most recent first.
    mutating func ingest(_ scraped: [CoverflowItem]) {
        for item in scraped where item.kind == .mix {
            if let index = mixes.firstIndex(where: { $0.href == item.href }) {
                mixes[index] = item
            } else {
                mixes.append(item)
            }
        }
        mixes.sort { Self.mixRank($0) < Self.mixRank($1) }

        let scrapedRecents = scraped.filter { $0.kind == .recent }
        if !scrapedRecents.isEmpty {
            let fresh = Set(scrapedRecents.map(\.href))
            recents = Array((scrapedRecents + recents.filter { !fresh.contains($0.href) }).prefix(Self.maxRecents))
        }

        let scrapedLibrary = scraped.filter { $0.kind == .library }
        if !scrapedLibrary.isEmpty {
            libraryRows = scrapedLibrary
        }

        let scrapedOthers = scraped.filter { $0.kind == .other }
        if !scrapedOthers.isEmpty {
            others = scrapedOthers
        }
    }

    /// Carousel order: mixes (Daily Mix 1…n, Discover Weekly, Release Radar, other mixes), then
    /// recently played; library rows top up a short recents list; other cards only if nothing else.
    var items: [CoverflowItem] {
        var seen = Set<String>()
        var result: [CoverflowItem] = []
        func add(_ list: [CoverflowItem]) {
            for item in list where result.count < Self.maxItems && seen.insert(item.href).inserted {
                result.append(item)
            }
        }
        add(mixes)
        add(recents)
        if recents.count < 8 {
            add(libraryRows)
        }
        if result.isEmpty {
            add(others)
        }
        return result
    }

    mutating func upgradeStoredArtworkURLs() {
        mixes = mixes.map { $0.withUpgradedArtwork() }
        recents = recents.map { $0.withUpgradedArtwork() }
        libraryRows = libraryRows.map { $0.withUpgradedArtwork() }
        others = others.map { $0.withUpgradedArtwork() }
    }

    private static func mixRank(_ item: CoverflowItem) -> Int {
        let title = item.title.lowercased()
        if title.hasPrefix("daily mix"),
           let number = Int(title.dropFirst("daily mix".count).trimmingCharacters(in: .whitespaces)) {
            return number
        }
        if title == "discover weekly" { return 100 }
        if title == "release radar" { return 101 }
        return 200
    }
}

/// One row of a playlist / album / Liked Songs / Artist / Queue tracklist, scraped from Spotify's page.
struct SpotifyTrack: Identifiable, Equatable, Hashable {
    /// Spotify's aria-rowindex for the row (header row is 1); used to play the row.
    let rowIndex: Int
    let title: String
    let artist: String
    var album: String = ""
    let duration: String
    let artworkURL: String
    var isLiked: Bool = false
    var artistHref: String = ""

    var id: Int { rowIndex }
}

/// Live search results scraped from Spotify's `/search/<query>` route for native SwiftUI `SearchView`.
struct SpotifySearchResults: Equatable {
    var query: String = ""
    var topResult: CoverflowItem?
    var songs: [SpotifyTrack] = []
    var items: [CoverflowItem] = []
}

/// Native Artist page data scraped from Spotify's `/artist/<id>` route.
struct SpotifyArtistPage: Equatable {
    var href: String = ""
    var name: String = ""
    var subtitle: String = ""
    var artworkURL: String = ""
    var topTracks: [SpotifyTrack] = []
    var releases: [CoverflowItem] = []
}

/// One Spotify Connect device scraped from the device picker panel.
struct SpotifyConnectDevice: Identifiable, Equatable, Hashable {
    let name: String
    let isActive: Bool
    var id: String { name }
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
    var positionSeconds: Double = 0.0
    var durationSeconds: Double = 0.0
    var progress: Double = 0.0
    var volume: Double = 0.75
    /// Spotify account display name (for "Made For <name>").
    var userName: String = ""
    /// False while Spotify shows its logged-out page (Log in button present).
    var isLoggedIn: Bool = true
    /// Current in-page route, e.g. "/playlist/37i9dQ…".
    var pagePath: String = ""
    /// High-res hero cover artwork scraped from the current album/playlist page header.
    var pageArtworkURL: String = ""
    /// Route of what's playing: the "Playing from" playlist/album/collection, else the song's album.
    var contextPath: String = ""
    /// True when `contextPath` is only the song's album (Now Playing view closed), not the real context.
    var contextIsGuess: Bool = true
    /// Tracklist rows collected for `pagePath` (empty on non-tracklist pages).
    var tracks: [SpotifyTrack] = []
    /// True while `__visionCollectTracks` is actively scrolling a virtualized playlist.
    var isCollectingTracks: Bool = false
    /// Scraped results when the hidden page is on `/search/<query>`.
    var searchResults = SpotifySearchResults()
    /// Upcoming tracks scraped from Spotify's `/queue` page.
    var queueTracks: [SpotifyTrack] = []
    /// Scraped artist profile when the hidden page is on `/artist/<id>`.
    var artistPage: SpotifyArtistPage?
    /// Spotify Connect devices last discovered by `__visionScanDevices`.
    var connectDevices: [SpotifyConnectDevice] = []
    /// True once Spotify's Play/Pause button is mounted and enabled in the DOM.
    var isPlayerReady: Bool = false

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

    /// Upgrades Spotify CDN thumbnail URLs (60px / 64px / 160px / 300px) to 640px HD variants.
    nonisolated static func upgradeArtworkURL(_ url: String) -> String {
        guard !url.isEmpty else { return url }
        var out = url
            .replacingOccurrences(of: "ab67616d00004851", with: "ab67616d0000b273")
            .replacingOccurrences(of: "ab67616d00001e02", with: "ab67616d0000b273")
            .replacingOccurrences(of: "ab6761610000f178", with: "ab6761610000e5eb")
            .replacingOccurrences(of: "ab67616100005174", with: "ab6761610000e5eb")
            .replacingOccurrences(of: "mosaic.scdn.co/60/", with: "mosaic.scdn.co/640/")
            .replacingOccurrences(of: "mosaic.scdn.co/300/", with: "mosaic.scdn.co/640/")
        if (out.contains("dailymix-images.scdn.co") || out.contains("seed-mix-image.spotifycdn.com")) && out.hasSuffix("/small") {
            out = String(out.dropLast(6)) + "/large"
        }
        return out
    }

    private weak var webView: WKWebView?
    private var lastArtworkURL: String?
    private var cachedArtwork: MPMediaItemArtwork?
    private var cachedArtworkImage: UIImage?
    private var cachedLyricsLines: [String] = []
    private var cachedCoverflowItems: [CoverflowItem] = []
    private var cachedTracks: [SpotifyTrack] = []
    private var lastNowPlayingSignature: String = ""
    private var lastNowPlayingElapsed: Double = -1
    private var lastNowPlayingTimestamp: Double = 0
    private var lastKnownDurationSeconds: Double = 0
    private var artworkTask: Task<Void, Never>?
    private var commandsRegistered = false

    var onStateUpdate: ((SpotifyPlaybackState, UIImage?) -> Void)?
    var onPlayRecoveryNeeded: ((String) -> Void)?
    var onRemotePlayRequested: ((Bool?) -> Void)?

    func attach(to webView: WKWebView) {
        self.webView = webView
        registerRemoteCommandsIfNeeded()
    }

    func clear() {
        artworkTask?.cancel()
        lastArtworkURL = nil
        cachedArtwork = nil
        cachedArtworkImage = nil
        cachedLyricsLines = []
        cachedCoverflowItems = []
        cachedTracks = []
        lastNowPlayingSignature = ""
        lastNowPlayingElapsed = -1
        lastNowPlayingTimestamp = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onStateUpdate?(SpotifyPlaybackState(), nil)
    }

    // MARK: - Playback Actions

    func togglePlayPause() {
        triggerPlayPause(desiredPlaying: nil)
    }

    func play() {
        triggerPlayPause(desiredPlaying: true)
    }

    func pause() {
        triggerPlayPause(desiredPlaying: false)
    }

    func nextTrack() {
        clickSpotifyButton(testId: "control-button-skip-forward")
    }

    func previousTrack() {
        clickSpotifyButton(testId: "control-button-skip-back")
    }

    // MARK: - Native Library Actions

    /// Open a playlist/album/collection route in the page and gather its whole (virtualized) tracklist.
    func openAndCollectTracks(path: String) {
        callPageHelper("__visionCollectTracks", arguments: [path])
    }

    /// Open a route and start playing it (optionally shuffled) with the page's own Play button.
    /// When `collectTracks` is true (e.g. swapping albums/playlists in Immersive mode), immediately
    /// scrolls and collects the full virtualized tracklist right after starting playback.
    func playContext(path: String, shuffle: Bool, collectTracks: Bool = false) {
        callPageHelper("__visionPlayContext", arguments: [path, shuffle, collectTracks])
    }

    /// Play one tracklist row of a route (matches by rowIndex with title fallback).
    func playTrack(path: String, rowIndex: Int, title: String = "") {
        callPageHelper("__visionPlayRow", arguments: [path, rowIndex, title])
    }

    /// Navigate the hidden page to `/search/<query>` and wait for results to render.
    func searchSpotify(query: String) {
        callPageHelper("__visionSearch", arguments: [query])
    }

    /// Play a song row directly from the current `/search/<query>` page.
    func playSearchTrack(rowIndex: Int, title: String = "") {
        callPageHelper("__visionPlaySearchRow", arguments: [rowIndex, title])
    }

    /// Toggle the Like/Save heart on a specific tracklist row.
    func toggleRowLike(rowIndex: Int) {
        callPageHelper("__visionToggleRowLike", arguments: [rowIndex])
    }

    /// Open Spotify's `/queue` page on the hidden WebView to populate `queueTracks`.
    func openQueue() {
        callPageHelper("__visionOpenQueue", arguments: [])
    }

    /// Play a queued track row on `/queue`.
    func playQueueTrack(rowIndex: Int, title: String = "") {
        callPageHelper("__visionPlayQueueRow", arguments: [rowIndex, title])
    }

    /// Open a Spotify `/artist/<id>` route on the hidden WebView to populate `artistPage`.
    func openArtist(path: String) {
        callPageHelper("__visionOpenArtist", arguments: [path])
    }

    /// Scan Spotify Connect devices from the hidden Connect side panel.
    func scanConnectDevices() {
        callPageHelper("__visionScanDevices", arguments: [])
    }

    /// Transfer Spotify Connect playback to a specific named device.
    func selectConnectDevice(name: String) {
        callPageHelper("__visionSelectDevice", arguments: [name])
    }

    /// Make this web player Spotify's active Connect device (transfers playback from phone/desktop).
    func claimPlayback() {
        callPageHelper("__visionClaimPlayback", arguments: [])
    }

    private func callPageHelper(_ name: String, arguments: [Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: arguments),
              let args = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("window.\(name) && window.\(name)(...\(args));", completionHandler: nil)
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

    /// Idempotently open Spotify's `/lyrics` view without ever toggling it closed.
    func openLyricsIfNeeded() {
        callPageHelper("__visionOpenLyrics", arguments: [])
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
            let lines = document.querySelectorAll('[data-testid="fullscreen-lyric"]');
            if (!lines || !lines.length) {
                lines = document.querySelectorAll('[data-testid="lyrics-line"], [class*="lyricsContent-lyric"]');
            }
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
        PerfMonitor.shared.measure("bridge msg") {
            handleScriptMessageImpl(body)
        }
    }

    private func handleScriptMessageImpl(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }

        if let event = dict["event"] as? String {
            if event == "playRecoveryNeeded" {
                let reason = (dict["reason"] as? String) ?? "unknown"
                onPlayRecoveryNeeded?(reason)
            }
            return
        }

        let title = (dict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artist = (dict["artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = (dict["album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let contextName = (dict["contextName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let artworkURL = Self.upgradeArtworkURL((dict["artworkURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        let isPlaying = (dict["isPlaying"] as? Bool) ?? false
        let isShuffled = (dict["isShuffled"] as? Bool) ?? false
        let repeatMode = (dict["repeatMode"] as? String) ?? "off"
        let isLiked = (dict["isLiked"] as? Bool) ?? false
        let hasLyrics = (dict["hasLyrics"] as? Bool) ?? false
        let lyricsLines: [String]
        if let rawLyrics = dict["lyricsLines"] as? [String] {
            cachedLyricsLines = rawLyrics
            lyricsLines = rawLyrics
        } else {
            lyricsLines = cachedLyricsLines
        }
        let activeLyricIndex = (dict["activeLyricIndex"] as? Int) ?? -1
        let coverflowItems: [CoverflowItem]
        if let rawCoverflow = dict["coverflowItems"] as? [[String: Any]] {
            let parsed: [CoverflowItem] = rawCoverflow.compactMap { item in
                guard let title = item["title"] as? String, !title.isEmpty,
                      let artworkURL = item["artworkURL"] as? String, !artworkURL.isEmpty,
                      let href = item["href"] as? String, !href.isEmpty else {
                    return nil
                }
                let subtitle = (item["subtitle"] as? String) ?? ""
                let kind = CoverflowKind(rawValue: (item["kind"] as? String) ?? "") ?? .other
                return CoverflowItem(
                    id: href,
                    title: title,
                    subtitle: subtitle,
                    artworkURL: Self.upgradeArtworkURL(artworkURL),
                    href: href,
                    kind: kind
                )
            }
            cachedCoverflowItems = parsed
            coverflowItems = parsed
        } else {
            coverflowItems = cachedCoverflowItems
        }
        let positionText = (dict["positionText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0:00"
        let durationText = (dict["durationText"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0:00"
        let progress = (dict["progress"] as? Double) ?? 0.0
        let volume = (dict["volume"] as? Double) ?? 0.75
        let userName = (dict["userName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isLoggedIn = (dict["isLoggedIn"] as? Bool) ?? true
        let pagePath = (dict["pagePath"] as? String) ?? ""
        let pageArtworkURL = Self.upgradeArtworkURL((dict["pageArtworkURL"] as? String) ?? "")
        let contextPath = (dict["contextPath"] as? String) ?? ""
        let contextIsGuess = (dict["contextIsGuess"] as? Bool) ?? true
        let tracks: [SpotifyTrack]
        if let rawTracks = dict["tracks"] as? [[String: Any]] {
            let parsed: [SpotifyTrack] = rawTracks.compactMap { row in
                guard let rowIndex = row["rowIndex"] as? Int,
                      let title = row["title"] as? String, !title.isEmpty else { return nil }
                return SpotifyTrack(
                    rowIndex: rowIndex,
                    title: title,
                    artist: (row["artist"] as? String) ?? "",
                    album: (row["album"] as? String) ?? "",
                    duration: (row["duration"] as? String) ?? "",
                    artworkURL: Self.upgradeArtworkURL((row["artworkURL"] as? String) ?? ""),
                    isLiked: (row["isLiked"] as? Bool) ?? false,
                    artistHref: (row["artistHref"] as? String) ?? ""
                )
            }
            cachedTracks = parsed
            tracks = parsed
        } else {
            tracks = cachedTracks
        }

        let queueTracks: [SpotifyTrack] = ((dict["queueTracks"] as? [[String: Any]]) ?? []).compactMap { row in
            guard let rowIndex = row["rowIndex"] as? Int,
                  let title = row["title"] as? String, !title.isEmpty else { return nil }
            return SpotifyTrack(
                rowIndex: rowIndex,
                title: title,
                artist: (row["artist"] as? String) ?? "",
                duration: (row["duration"] as? String) ?? "",
                artworkURL: (row["artworkURL"] as? String) ?? "",
                isLiked: (row["isLiked"] as? Bool) ?? false,
                artistHref: (row["artistHref"] as? String) ?? ""
            )
        }

        var artistPage: SpotifyArtistPage?
        if let rawArtist = dict["artistPage"] as? [String: Any],
           let artistHref = rawArtist["href"] as? String, !artistHref.isEmpty,
           let artistName = rawArtist["name"] as? String, !artistName.isEmpty {
            let topTracks: [SpotifyTrack] = ((rawArtist["topTracks"] as? [[String: Any]]) ?? []).compactMap { row in
                guard let rowIndex = row["rowIndex"] as? Int,
                      let title = row["title"] as? String, !title.isEmpty else { return nil }
                return SpotifyTrack(
                    rowIndex: rowIndex,
                    title: title,
                    artist: (row["artist"] as? String) ?? artistName,
                    duration: (row["duration"] as? String) ?? "",
                    artworkURL: (row["artworkURL"] as? String) ?? "",
                    isLiked: (row["isLiked"] as? Bool) ?? false,
                    artistHref: artistHref
                )
            }
            let releases: [CoverflowItem] = ((rawArtist["releases"] as? [[String: Any]]) ?? []).compactMap { item in
                guard let title = item["title"] as? String, !title.isEmpty,
                      let href = item["href"] as? String, !href.isEmpty else { return nil }
                return CoverflowItem(
                    id: href,
                    title: title,
                    subtitle: (item["subtitle"] as? String) ?? "",
                    artworkURL: (item["artworkURL"] as? String) ?? "",
                    href: href,
                    kind: .other
                )
            }
            artistPage = SpotifyArtistPage(
                href: artistHref,
                name: artistName,
                subtitle: (rawArtist["subtitle"] as? String) ?? "",
                artworkURL: (rawArtist["artworkURL"] as? String) ?? "",
                topTracks: topTracks,
                releases: releases
            )
        }

        let connectDevices: [SpotifyConnectDevice] = ((dict["connectDevices"] as? [[String: Any]]) ?? []).compactMap { d in
            guard let name = d["name"] as? String, !name.isEmpty else { return nil }
            return SpotifyConnectDevice(name: name, isActive: (d["isActive"] as? Bool) ?? false)
        }

        let positionSeconds = (dict["positionSeconds"] as? Double) ?? 0.0
        let durationSeconds = (dict["durationSeconds"] as? Double) ?? 0.0
        lastKnownDurationSeconds = durationSeconds

        var searchResults = SpotifySearchResults()
        if let rawSearch = dict["searchResults"] as? [String: Any] {
            searchResults.query = (rawSearch["query"] as? String) ?? ""
            if let top = rawSearch["topResult"] as? [String: Any],
               let topTitle = top["title"] as? String, !topTitle.isEmpty,
               let topHref = top["href"] as? String, !topHref.isEmpty {
                searchResults.topResult = CoverflowItem(
                    id: topHref,
                    title: topTitle,
                    subtitle: (top["subtitle"] as? String) ?? "",
                    artworkURL: (top["artworkURL"] as? String) ?? "",
                    href: topHref,
                    kind: .other
                )
            }
            searchResults.songs = ((rawSearch["songs"] as? [[String: Any]]) ?? []).compactMap { row in
                guard let rowIndex = row["rowIndex"] as? Int,
                      let rowTitle = row["title"] as? String, !rowTitle.isEmpty else { return nil }
                return SpotifyTrack(
                    rowIndex: rowIndex,
                    title: rowTitle,
                    artist: (row["artist"] as? String) ?? "",
                    duration: (row["duration"] as? String) ?? "",
                    artworkURL: (row["artworkURL"] as? String) ?? "",
                    isLiked: (row["isLiked"] as? Bool) ?? false,
                    artistHref: (row["artistHref"] as? String) ?? ""
                )
            }
            searchResults.items = ((rawSearch["items"] as? [[String: Any]]) ?? []).compactMap { item in
                guard let itemTitle = item["title"] as? String, !itemTitle.isEmpty,
                      let itemHref = item["href"] as? String, !itemHref.isEmpty else { return nil }
                return CoverflowItem(
                    id: itemHref,
                    title: itemTitle,
                    subtitle: (item["subtitle"] as? String) ?? "",
                    artworkURL: (item["artworkURL"] as? String) ?? "",
                    href: itemHref,
                    kind: .other
                )
            }
        }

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
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            progress: max(0.0, min(1.0, progress)),
            volume: max(0.0, min(1.0, volume)),
            userName: userName,
            isLoggedIn: isLoggedIn,
            pagePath: pagePath,
            pageArtworkURL: pageArtworkURL,
            contextPath: contextPath,
            contextIsGuess: contextIsGuess,
            tracks: tracks,
            isCollectingTracks: (dict["isCollectingTracks"] as? Bool) ?? false,
            searchResults: searchResults,
            queueTracks: queueTracks,
            artistPage: artistPage,
            connectDevices: connectDevices,
            isPlayerReady: (dict["isPlayerReady"] as? Bool) ?? false
        )

        onStateUpdate?(state, artworkURL == lastArtworkURL ? cachedArtworkImage : nil)

        guard !title.isEmpty else { return }

        // Avoid synchronous 1-Hz XPC calls to mediaremoted (which stall @MainActor while re-serializing
        // 640px artwork!). Only push MPNowPlayingInfoCenter when metadata/playState/artwork changes or user seeks.
        let now = CFAbsoluteTimeGetCurrent()
        let signature = "\(title)|\(artist)|\(album)|\(isPlaying)|\(Int(durationSeconds))|\(artworkURL)"
        let predictedElapsed = lastNowPlayingElapsed + (isPlaying ? (now - lastNowPlayingTimestamp) : 0)
        let seekJumped = lastNowPlayingElapsed < 0 || abs(positionSeconds - predictedElapsed) > 2.5
        let needsNowPlayingPush = (signature != lastNowPlayingSignature) || seekJumped
        let needsArtworkFetch = !artworkURL.isEmpty && artworkURL != lastArtworkURL

        guard needsNowPlayingPush || needsArtworkFetch else { return }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPMediaItemPropertyAlbumTitle: album,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: positionSeconds
        ]
        if durationSeconds > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = durationSeconds
        }

        if needsNowPlayingPush {
            lastNowPlayingSignature = signature
            lastNowPlayingElapsed = positionSeconds
            lastNowPlayingTimestamp = now
        }

        if !artworkURL.isEmpty, artworkURL == lastArtworkURL, let cachedArtwork {
            if needsNowPlayingPush {
                info[MPMediaItemPropertyArtwork] = cachedArtwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
            return
        }

        if needsNowPlayingPush {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        }

        guard needsArtworkFetch, let url = URL(string: artworkURL) else { return }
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
                if let handler = self?.onRemotePlayRequested {
                    handler(true)
                } else {
                    self?.triggerPlayPause(desiredPlaying: true)
                }
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let handler = self?.onRemotePlayRequested {
                    handler(false)
                } else {
                    self?.triggerPlayPause(desiredPlaying: false)
                }
            }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let handler = self?.onRemotePlayRequested {
                    handler(nil)
                } else {
                    self?.triggerPlayPause(desiredPlaying: nil)
                }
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

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let targetSeconds = positionEvent.positionTime
            Task { @MainActor in
                guard let self, self.lastKnownDurationSeconds > 0 else { return }
                self.seek(to: targetSeconds / self.lastKnownDurationSeconds)
            }
            return .success
        }
    }

    private func triggerPlayPause(desiredPlaying: Bool?) {
        let mode: String
        switch desiredPlaying {
        case true?: mode = "play"
        case false?: mode = "pause"
        case nil: mode = "toggle"
        }
        let js = """
        (function() {
            if (window.__visionPlayPause) {
                window.__visionPlayPause('\(mode)');
                return;
            }
            \(Self.clickHelperJS)
            const btn = document.querySelector('button[data-testid="control-button-playpause"]');
            if (!btn || btn.disabled || btn.getAttribute('aria-disabled') === 'true') return;
            const label = (btn.getAttribute('aria-label') || '').toLowerCase();
            if ('\(mode)' === 'play' && !label.includes('play')) return;
            if ('\(mode)' === 'pause' && !label.includes('pause')) return;
            __visionClick(btn);
        })();
        """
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

        // ---- Native Library helpers: tracklist scraping, navigation and playback ----
        const TRACKLIST_PATH = /^\\/(playlist|album)\\/|^\\/collection\\/tracks/;
        window.__visionTrackCache = window.__visionTrackCache || {};

        function upgradeArtworkURL(url) {
            if (!url) return '';
            // Upgrade Spotify CDN thumbnails (60/64/160/300px) to crisp 640px HD covers.
            let out = url
                .replace('ab67616d00004851', 'ab67616d0000b273')
                .replace('ab67616d00001e02', 'ab67616d0000b273')
                .replace('ab6761610000f178', 'ab6761610000e5eb')
                .replace('ab67616100005174', 'ab6761610000e5eb')
                .replace('mosaic.scdn.co/60/', 'mosaic.scdn.co/640/')
                .replace('mosaic.scdn.co/300/', 'mosaic.scdn.co/640/');
            if (/dailymix-images\\.scdn\\.co|seed-mix-image\\.spotifycdn\\.com/i.test(out)) {
                out = out.replace(/\\/small$/i, '/large');
            }
            return out;
        }

        function isValidArtworkURL(url) {
            if (!url || !url.startsWith('https://')) return false;
            // Skip Spotify's animated playing equalizer GIF & UI icons injected into column 1 of playing rows.
            if (/equalis|equaliz|\\.gif(?:\\?|$)|\\.svg(?:\\?|$)|spotifycdn\\.com\\/cdn\\/images\\//i.test(url)) return false;
            return true;
        }

        function findCoverImg(container) {
            if (!container) return null;
            const imgs = container.querySelectorAll('img[src^="https://"]');
            for (const img of imgs) {
                if (isValidArtworkURL(img.getAttribute('src') || '')) return img;
            }
            return null;
        }

        function bestImgSrc(img) {
            if (!img) return '';
            const srcset = img.getAttribute('srcset');
            if (srcset) {
                let bestUrl = '';
                let bestW = -1;
                for (const entry of srcset.split(',')) {
                    const parts = entry.trim().split(/\\s+/);
                    const u = parts[0] || '';
                    if (!isValidArtworkURL(u)) continue;
                    const wMatch = (parts[1] || '').match(/^(\\d+)/);
                    const w = wMatch ? parseInt(wMatch[1], 10) : 0;
                    if (w >= bestW) {
                        bestW = w;
                        bestUrl = u;
                    }
                }
                if (bestUrl) return upgradeArtworkURL(bestUrl);
            }
            const src = img.getAttribute('src') || '';
            return isValidArtworkURL(src) ? upgradeArtworkURL(src) : '';
        }

        function readTrackRows(path) {
            if (!TRACKLIST_PATH.test(path)) return [];
            const cache = (window.__visionTrackCache[path] = window.__visionTrackCache[path] || {});
            const pageH1 = path.startsWith('/album/') ? document.querySelector('main h1, [data-testid="entityTitle"] h1, h1') : null;
            const pageAlbumTitle = pageH1 ? pageH1.textContent.trim() : '';
            document.querySelectorAll('[data-testid="tracklist-row"]').forEach(row => {
                const holder = row.closest('[aria-rowindex]');
                const rowIndex = holder ? parseInt(holder.getAttribute('aria-rowindex'), 10) : NaN;
                if (isNaN(rowIndex)) return;
                const titleEl = row.querySelector('[data-testid="internal-track-link"] div')
                    || row.querySelector('[data-testid="internal-track-link"]')
                    || row.querySelector('a[href^="/track/"] div')
                    || row.querySelector('a[href^="/track/"]');
                const title = titleEl ? titleEl.textContent.trim() : '';
                if (!title) return;
                const artistLinks = Array.from(row.querySelectorAll('a[href^="/artist/"]'));
                const artists = artistLinks.map(a => a.textContent.trim()).filter(Boolean);
                const artistHref = artistLinks.length ? (artistLinks[0].getAttribute('href') || '') : '';
                const albumLink = row.querySelector('a[href^="/album/"]');
                const prev = cache[rowIndex];
                const album = (albumLink && albumLink.textContent ? albumLink.textContent.trim() : '')
                    || pageAlbumTitle
                    || (prev && prev.album)
                    || '';
                let duration = '';
                row.querySelectorAll('div, span').forEach(el => {
                    const t = (el.textContent || '').trim();
                    if (el.children.length === 0 && /^\\d{1,2}:\\d{2}$/.test(t)) duration = t;
                });
                const img = findCoverImg(row);
                const artworkURL = bestImgSrc(img) || (prev && prev.artworkURL) || '';
                const rowLikeBtn = row.querySelector('button[data-testid="add-button"]');
                const isLiked = !!(rowLikeBtn && rowLikeBtn.getAttribute('aria-checked') === 'true');
                cache[rowIndex] = {
                    rowIndex, title,
                    artist: Array.from(new Set(artists)).join(', '),
                    album,
                    duration,
                    artworkURL,
                    isLiked,
                    artistHref
                };
            });
            return Object.values(cache).sort((a, b) => a.rowIndex - b.rowIndex);
        }

        function scrollerFor(el) {
            const viewports = Array.from(document.querySelectorAll('.Root__main-view [data-overlayscrollbars-viewport], .main-view-container__scroll-node > [data-overlayscrollbars-viewport]'));
            let best = null;
            let bestRange = 0;
            for (const vp of viewports) {
                const range = vp.scrollHeight - vp.clientHeight;
                if (range > 4 && (!el || vp.contains(el)) && range > bestRange) {
                    best = vp;
                    bestRange = range;
                }
            }
            if (best) return best;
            for (let node = el; node && node !== document.body; node = node.parentElement) {
                const oy = getComputedStyle(node).overflowY;
                if ((oy === 'auto' || oy === 'scroll' || oy === 'overlay') && node.scrollHeight > node.clientHeight + 4) return node;
            }
            for (const vp of viewports) {
                const range = vp.scrollHeight - vp.clientHeight;
                if (range > bestRange) {
                    best = vp;
                    bestRange = range;
                }
            }
            return best || viewports[0] || null;
        }

        function visionNavigate(path) {
            if (!path) return;
            const cleanPath = path.replace(/\\/+$/, '') || '/';
            const curPath = (window.location.pathname || '/').replace(/\\/+$/, '') || '/';
            if (curPath === cleanPath) return;

            // 1. Direct <a href="..."> match (exact or full origin URL)
            const links = Array.from(document.querySelectorAll('a[href]'));
            const exactLink = links.find(a => {
                const href = (a.getAttribute('href') || '').replace(/\\/+$/, '') || '/';
                return href === cleanPath || href === (window.location.origin + cleanPath);
            });
            if (exactLink) {
                pageClick(exactLink);
                return;
            }

            // 2. Match Spotify URI in Your Library sidebar rows or Encore cards (always triggers React Router!)
            const uriMatch = /^\\/(playlist|album|artist|show|collection)\\/([^/?#]+)$/.exec(cleanPath);
            if (uriMatch) {
                const spotifyUri = 'spotify:' + uriMatch[1] + ':' + uriMatch[2];
                const sidebarRow = document.querySelector('[aria-labelledby*="' + spotifyUri + '"]');
                if (sidebarRow) {
                    const target = sidebarRow.querySelector('a[href], [role="button"], [data-encore-id="listRowTitle"]') || sidebarRow;
                    pageClick(target);
                    return;
                }
                const card = document.querySelector('[data-encore-id="card"][aria-labelledby*="' + spotifyUri + '"]');
                if (card) {
                    const target = card.querySelector('a[href]') || card;
                    pageClick(target);
                    return;
                }
            }

            // 3. Partial link match (e.g. /collection/tracks, /search, /queue)
            const partialLink = links.find(a => {
                const href = a.getAttribute('href') || '';
                return href.endsWith(cleanPath) || (cleanPath === '/collection/tracks' && href.includes('/collection/tracks'));
            });
            if (partialLink) {
                pageClick(partialLink);
                return;
            }

            // 4. Fallback: History pushState + popstate (for routes without mounted anchors)
            window.history.pushState({}, '', cleanPath);
            window.dispatchEvent(new PopStateEvent('popstate'));
        }

        function setReactInputValue(input, value) {
            if (!input) return;
            input.focus();
            const proto = window.HTMLInputElement && window.HTMLInputElement.prototype;
            const desc = proto && Object.getOwnPropertyDescriptor(proto, 'value');
            if (desc && desc.set) {
                desc.set.call(input, value);
            } else {
                input.value = value;
            }
            input.dispatchEvent(new Event('input', { bubbles: true }));
            input.dispatchEvent(new Event('change', { bubbles: true }));
        }

        function hoverElement(el) {
            if (!el) return;
            const r = el.getBoundingClientRect();
            const opts = { bubbles: true, cancelable: true, view: window, clientX: r.left + Math.min(28, r.width * 0.2), clientY: r.top + r.height / 2 };
            el.dispatchEvent(new PointerEvent('pointerover', opts));
            el.dispatchEvent(new PointerEvent('pointerenter', Object.assign({}, opts, { bubbles: false })));
            el.dispatchEvent(new MouseEvent('mouseover', opts));
            el.dispatchEvent(new MouseEvent('mouseenter', Object.assign({}, opts, { bubbles: false })));
            el.dispatchEvent(new MouseEvent('mousemove', opts));
        }

        function findRowPlayButton(row) {
            if (!row) return null;
            return row.querySelector('button[aria-label^="Play"]')
                || row.querySelector('button[data-testid="play-button"]')
                || row.querySelector('button[aria-label*="Play" i]')
                || row.querySelector('[role="gridcell"]:first-child button')
                || row.querySelector('button[class*="play" i]');
        }

        async function playTrackRowElement(row) {
            if (!row) return false;
            try { row.scrollIntoView({ block: 'center', behavior: 'instant' }); } catch (_) {}
            hoverElement(row);
            await new Promise(r => setTimeout(r, 55));

            let play = findRowPlayButton(row);
            if (!play) {
                // Click row once to focus/reveal play button on Spotify's virtualized row
                pageClick(row);
                hoverElement(row);
                await new Promise(r => setTimeout(r, 75));
                play = findRowPlayButton(row);
            }
            if (play) {
                pageClick(play);
                scheduleRead();
                return true;
            }

            // Full synthetic double-click sequence for React onDoubleClick
            const r = row.getBoundingClientRect();
            const cx = r.left + r.width / 2;
            const cy = r.top + r.height / 2;
            for (let detail = 1; detail <= 2; detail++) {
                const opts = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0, detail };
                row.dispatchEvent(new PointerEvent('pointerdown', opts));
                row.dispatchEvent(new MouseEvent('mousedown', opts));
                row.dispatchEvent(new PointerEvent('pointerup', opts));
                row.dispatchEvent(new MouseEvent('mouseup', opts));
                row.dispatchEvent(new MouseEvent('click', opts));
            }
            row.dispatchEvent(new MouseEvent('dblclick', { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0, detail: 2 }));
            scheduleRead();
            return true;
        }

        function findRowByIndexOrTitle(rowIndex, expectedTitle) {
            const normTarget = (expectedTitle || '').trim().toLowerCase();
            if (rowIndex > 0) {
                const exact = document.querySelector('[aria-rowindex="' + rowIndex + '"] [data-testid="tracklist-row"]');
                if (exact) {
                    if (!normTarget) return exact;
                    const tEl = exact.querySelector('[data-testid="internal-track-link"] div, [data-testid="internal-track-link"], a[href^="/track/"]');
                    const txt = (tEl ? tEl.textContent : exact.textContent || '').trim().toLowerCase();
                    if (txt.includes(normTarget)) return exact;
                }
            }
            if (normTarget) {
                const rows = Array.from(document.querySelectorAll('[data-testid="tracklist-row"]'));
                const byTitle = rows.find(row => {
                    const tEl = row.querySelector('[data-testid="internal-track-link"] div, [data-testid="internal-track-link"], a[href^="/track/"]');
                    const txt = (tEl ? tEl.textContent : '').trim().toLowerCase();
                    return txt === normTarget || txt.includes(normTarget);
                });
                if (byTitle) return byTitle;
            }
            if (rowIndex > 0) {
                return document.querySelector('[aria-rowindex="' + rowIndex + '"] [data-testid="tracklist-row"]')
                    || document.querySelectorAll('[data-testid="tracklist-row"]')[Math.max(0, rowIndex - 1)]
                    || null;
            }
            return null;
        }

        function waitFor(check, timeoutMs) {
            return new Promise(resolve => {
                const start = Date.now();
                (function poll() {
                    const value = check();
                    if (value) return resolve(value);
                    if (Date.now() - start > timeoutMs) return resolve(null);
                    setTimeout(poll, 150);
                })();
            });
        }

        function pageClick(el) {
            if (!el) return;
            const r = el.getBoundingClientRect();
            const opts = { bubbles: true, cancelable: true, view: window, clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, button: 0 };
            el.dispatchEvent(new PointerEvent('pointerdown', opts));
            el.dispatchEvent(new MouseEvent('mousedown', opts));
            el.dispatchEvent(new PointerEvent('pointerup', opts));
            el.dispatchEvent(new MouseEvent('mouseup', opts));
            el.click();
        }

        function findConnectButton() {
            return document.querySelector('button[data-testid="control-button-connect"]')
                || document.querySelector('button[aria-label="Connect to a device"]')
                || document.querySelector('button[aria-label*="Connect" i]')
                || document.querySelector('footer[data-testid="now-playing-bar"] button[aria-label*="device" i]');
        }

        function postBridgeEvent(eventName, detail) {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.\(messageHandlerName)) {
                window.webkit.messageHandlers.\(messageHandlerName).postMessage(Object.assign({ event: eventName }, detail || {}));
            }
        }

        function pushVisionLog(message) {
            const log = (window.__visionLog = window.__visionLog || []);
            log.push(message);
            if (log.length > 200) log.splice(0, log.length - 200);
        }

        // Spotify Connect: open the device picker (verified: Connect button toggles a side panel of
        // [data-testid="device-picker-row-sidepanel"] rows; the first row is the current device,
        // titled by #listrow-title-device-picker-header). Serialized so concurrent wake + play calls
        // never double-click and close the panel on each other.
        let claimInFlight = null;
        window.__visionClaimPlayback = function() {
            if (claimInFlight) return claimInFlight;
            claimInFlight = (async function() {
                const log = (message) => pushVisionLog('claim playback: ' + message);
                const connect = await waitFor(() => findConnectButton(), 12000);
                if (!connect) return log('no Connect button');
                const alreadyOpen = !!document.querySelector('[data-testid="device-picker-row-sidepanel"]');
                if (!alreadyOpen) pageClick(connect);
                const rows = await waitFor(() => {
                    const found = document.querySelectorAll('[data-testid="device-picker-row-sidepanel"]');
                    return found.length ? found : null;
                }, 5000);
                let result = 'device picker did not open';
                if (rows) {
                    const current = document.getElementById('listrow-title-device-picker-header');
                    if (current && /this web browser|web player/i.test(current.textContent.trim())) {
                        result = 'already playing here';
                    } else {
                        const mine = Array.from(rows).find(row => !row.querySelector('#listrow-title-device-picker-header')
                            && /this web browser|web player/i.test(row.textContent || ''));
                        if (mine) {
                            pageClick(mine.querySelector('[data-encore-id="listRowTitle"]') || mine);
                            await new Promise(r => setTimeout(r, 1200));
                            result = 'switched from ' + (current ? current.textContent.trim() : 'another device');
                        } else {
                            result = 'this browser not listed';
                        }
                    }
                }
                if (document.querySelector('[data-testid="device-picker-row-sidepanel"]')) pageClick(connect);
                log(result);
            })().finally(() => {
                claimInFlight = null;
            });
            return claimInFlight;
        };

        // Resilient Play/Pause controller: handles post-sleep Connect drop, snap-back stalls, and dead WebSockets.
        let playAttemptSeq = 0;
        window.__visionPlayPause = async function(mode) {
            const seq = ++playAttemptSeq;
            const getBtn = () => document.querySelector('button[data-testid="control-button-playpause"]');
            const isBtnEnabled = (b) => !!(b && !b.disabled && b.getAttribute('aria-disabled') !== 'true');
            const isNowPlaying = () => {
                const b = getBtn();
                return !!(b && (b.getAttribute('aria-label') || '').toLowerCase().includes('pause'));
            };

            let btn = getBtn();
            if (!isBtnEnabled(btn)) {
                if (mode === 'pause') return;
                btn = await waitFor(() => {
                    const candidate = getBtn();
                    return isBtnEnabled(candidate) ? candidate : null;
                }, 2500);
                if (seq !== playAttemptSeq) return;
                if (!isBtnEnabled(btn)) {
                    if (navigator.onLine) postBridgeEvent('playRecoveryNeeded', { reason: 'button-unavailable' });
                    return;
                }
            }

            const beforeLabel = (btn.getAttribute('aria-label') || '').toLowerCase();
            const currentlyPlaying = beforeLabel.includes('pause');
            if (mode === 'play' && currentlyPlaying) return;
            if (mode === 'pause' && !currentlyPlaying) return;

            pageClick(btn);
            scheduleRead();

            // Pausing needs no retry/recovery loop.
            if (currentlyPlaying) return;

            // Stage 1: Verify playback actually started and didn't immediately snap back (dead DRM/WS after sleep).
            await new Promise(r => setTimeout(r, 750));
            if (seq !== playAttemptSeq) return;

            if (isNowPlaying()) {
                await new Promise(r => setTimeout(r, 1250));
                if (seq !== playAttemptSeq) return;
                if (isNowPlaying()) return;
            }

            // Stage 2: Re-claim Spotify Connect for this browser and retry Play once.
            if (window.__visionClaimPlayback) {
                await window.__visionClaimPlayback();
                if (seq !== playAttemptSeq) return;
            }
            if (!isNowPlaying()) {
                const retryBtn = getBtn();
                if (isBtnEnabled(retryBtn) && !(retryBtn.getAttribute('aria-label') || '').toLowerCase().includes('pause')) {
                    pageClick(retryBtn);
                    scheduleRead();
                }
            }

            await new Promise(r => setTimeout(r, 1200));
            if (seq !== playAttemptSeq) return;
            if (isNowPlaying()) {
                await new Promise(r => setTimeout(r, 900));
                if (seq !== playAttemptSeq) return;
                if (isNowPlaying()) return;
            }

            // Stage 3: Still stalled after Connect claim — ask Swift to self-heal (reload + auto-play).
            if (navigator.onLine && seq === playAttemptSeq) {
                postBridgeEvent('playRecoveryNeeded', { reason: 'stalled-after-claim' });
            }
        };

        // Scroll the (virtualized) tracklist top to bottom so every row is rendered once and cached.
        let collectToken = 0;
        let isCollectingTracks = false;
        window.__visionCollectTracks = async function(path) {
            const token = ++collectToken;
            isCollectingTracks = true;
            scheduleRead();
            try {
                visionNavigate(path);
                const firstRow = await waitFor(() => window.location.pathname === path && document.querySelector('[data-testid="tracklist-row"]'), 10000);
                if (!firstRow || token !== collectToken) return;
                // Wait briefly for Spotify's virtualized list height & rows to settle after SPA navigation.
                await new Promise(r => setTimeout(r, 260));
                if (token !== collectToken || window.location.pathname !== path) return;
                let scroller = scrollerFor(firstRow);
                if (scroller) scroller.scrollTop = 0;
                await new Promise(r => setTimeout(r, 120));
                readTrackRows(path);
                scheduleRead();
                if (!scroller) return;
                let idle = 0;
                let lastCount = 0;
                for (let step = 0; step < 240 && idle < 8; step++) {
                    if (token !== collectToken || window.location.pathname !== path) return;
                    if (scroller.scrollHeight <= scroller.clientHeight + 4) {
                        const refreshed = scrollerFor(document.querySelector('[data-testid="tracklist-row"]') || firstRow);
                        if (refreshed) scroller = refreshed;
                    }
                    // Step by 55% of viewport height (min 240px) so virtualized overscan never skips rows.
                    const delta = Math.max(240, Math.round((scroller.clientHeight || 600) * 0.55));
                    scroller.scrollTop += delta;
                    await new Promise(r => setTimeout(r, 200));
                    const count = readTrackRows(path).length;
                    if (count > lastCount && step % 2 === 0) scheduleRead();
                    idle = count === lastCount ? idle + 1 : 0;
                    lastCount = count;
                    if (count >= 1000) break;
                    if (scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 2 && idle > 2) break;
                }
                scroller.scrollTop = 0;
                readTrackRows(path);
            } finally {
                if (token === collectToken) {
                    isCollectingTracks = false;
                    scheduleRead();
                }
            }
        };

        window.__visionPlayContext = async function(path, shuffle, collectTracks) {
            // Cancel any active background tracklist scroll so it never fights navigation or Play clicks!
            ++collectToken;
            isCollectingTracks = !!collectTracks;
            if (collectTracks) scheduleRead();

            const findContextPlay = () => {
                const main = document.querySelector('main, [data-testid="playlist-page"], [data-testid="album-page"], [data-testid="artist-page"], .Root__main-view') || document;
                return main.querySelector('[data-testid="action-bar-row"] button[data-testid="play-button"]')
                    || main.querySelector('[data-testid="action-bar-row"] [data-testid="play-button"]')
                    || main.querySelector('section button[data-testid="play-button"]')
                    || main.querySelector('button[data-testid="play-button"]')
                    || main.querySelector('[data-testid="play-button"]');
            };

            visionNavigate(path);
            const cleanTarget = (path || '').replace(/\\/+$/, '');
            const playButton = await waitFor(() => {
                const cur = (window.location.pathname || '').replace(/\\/+$/, '');
                if (cur !== cleanTarget) return null;
                return findContextPlay();
            }, 8000);

            const shuffleButton = document.querySelector('footer[data-testid="now-playing-bar"] button[data-testid="control-button-shuffle"], button[data-testid="control-button-shuffle"]');
            if (shuffleButton && (shuffleButton.getAttribute('aria-checked') === 'true') !== shuffle) {
                pageClick(shuffleButton);
            }

            if (playButton) {
                const label = (playButton.getAttribute('aria-label') || '').toLowerCase();
                if (!label.includes('pause')) {
                    pageClick(playButton);
                    scheduleRead();
                }
            } else {
                // Fallback: play the first visible track row on the destination page
                const firstRow = document.querySelector('[data-testid="tracklist-row"]');
                if (firstRow) {
                    await playTrackRowElement(firstRow);
                }
            }

            if (collectTracks && window.__visionCollectTracks) {
                await window.__visionCollectTracks(path);
            } else if (collectTracks) {
                isCollectingTracks = false;
                scheduleRead();
            }
        };

        window.__visionPlayRow = async function(path, rowIndex, expectedTitle) {
            // Cancel any in-flight tracklist scroll collection immediately so it doesn't scroll the target row away!
            ++collectToken;
            isCollectingTracks = false;

            visionNavigate(path);
            const cleanTarget = (path || '').replace(/\\/+$/, '');
            const anyRow = await waitFor(() => {
                const cur = (window.location.pathname || '').replace(/\\/+$/, '');
                return cur === cleanTarget && document.querySelector('[data-testid="tracklist-row"]');
            }, 8000);
            if (!anyRow) return;

            let row = findRowByIndexOrTitle(rowIndex, expectedTitle);
            const scroller = scrollerFor(anyRow);
            for (let i = 0; !row && scroller && i < 16; i++) {
                const rendered = Array.from(document.querySelectorAll('[aria-rowindex]')).map(n => parseInt(n.getAttribute('aria-rowindex'), 10)).filter(n => !isNaN(n));
                const maxRendered = rendered.length ? Math.max(...rendered) : 0;
                const minRendered = rendered.length ? Math.min(...rendered) : 0;
                if (rowIndex > maxRendered) {
                    scroller.scrollTop += Math.max(scroller.clientHeight * 0.75, (rowIndex - maxRendered) * 52);
                } else if (rowIndex < minRendered) {
                    scroller.scrollTop -= Math.max(scroller.clientHeight * 0.75, (minRendered - rowIndex) * 52);
                } else {
                    scroller.scrollTop += scroller.clientHeight * 0.6;
                }
                await new Promise(r => setTimeout(r, 180));
                row = findRowByIndexOrTitle(rowIndex, expectedTitle);
            }
            if (!row) return;
            await playTrackRowElement(row);
        };
        window.__visionToggleRowLike = function(rowIndex) {
            const row = document.querySelector('[aria-rowindex="' + rowIndex + '"] [data-testid="tracklist-row"]');
            if (!row) return;
            const btn = row.querySelector('button[data-testid="add-button"]');
            if (btn) {
                pageClick(btn);
                setTimeout(scheduleRead, 250);
            }
        };

        window.__visionOpenQueue = async function() {
            visionNavigate('/queue');
            await waitFor(() => window.location.pathname === '/queue' && document.querySelector('[data-testid="tracklist-row"]'), 5000);
            scheduleRead();
        };

        window.__visionOpenArtist = async function(path) {
            if (!path || !path.startsWith('/artist/')) return;
            visionNavigate(path);
            await waitFor(() => window.location.pathname === path && (document.querySelector('[data-testid="tracklist-row"]') || document.querySelector('h1')), 6000);
            scheduleRead();
        };

        let cachedConnectDevices = [];
        window.__visionScanDevices = async function() {
            const connect = findConnectButton();
            if (!connect) return;
            const wasOpen = !!document.querySelector('[data-testid="device-picker-row-sidepanel"]');
            if (!wasOpen) pageClick(connect);
            const rows = await waitFor(() => {
                const found = document.querySelectorAll('[data-testid="device-picker-row-sidepanel"]');
                return found.length ? found : null;
            }, 4000);
            if (rows) {
                const devices = [];
                const seen = new Set();
                rows.forEach(row => {
                    const headerTitle = row.querySelector('#listrow-title-device-picker-header');
                    const titleEl = headerTitle || row.querySelector('[data-encore-id="listRowTitle"]');
                    const name = (titleEl ? titleEl.textContent : row.textContent || '').trim().split('\\n')[0].trim();
                    if (!name || seen.has(name)) return;
                    seen.add(name);
                    devices.push({ name, isActive: !!headerTitle });
                });
                cachedConnectDevices = devices;
            }
            if (!wasOpen && document.querySelector('[data-testid="device-picker-row-sidepanel"]')) {
                pageClick(connect);
            }
            scheduleRead();
        };

        window.__visionSelectDevice = async function(targetName) {
            if (!targetName) return;
            const connect = findConnectButton();
            if (!connect) return;
            const wasOpen = !!document.querySelector('[data-testid="device-picker-row-sidepanel"]');
            if (!wasOpen) pageClick(connect);
            const rows = await waitFor(() => {
                const found = document.querySelectorAll('[data-testid="device-picker-row-sidepanel"]');
                return found.length ? found : null;
            }, 4000);
            if (rows) {
                const match = Array.from(rows).find(row => {
                    const titleEl = row.querySelector('#listrow-title-device-picker-header, [data-encore-id="listRowTitle"]');
                    const name = (titleEl ? titleEl.textContent : row.textContent || '').trim().split('\\n')[0].trim();
                    return name.toLowerCase() === targetName.toLowerCase();
                });
                if (match && !match.querySelector('#listrow-title-device-picker-header')) {
                    pageClick(match.querySelector('[data-encore-id="listRowTitle"]') || match);
                    await new Promise(r => setTimeout(r, 900));
                }
            }
            if (document.querySelector('[data-testid="device-picker-row-sidepanel"]')) pageClick(connect);
            cachedConnectDevices = cachedConnectDevices.map(d => ({ name: d.name, isActive: d.name.toLowerCase() === targetName.toLowerCase() }));
            scheduleRead();
        };

        function readQueueTracks(pagePath) {
            if (pagePath !== '/queue') return [];
            const out = [];
            const seen = new Set();
            document.querySelectorAll('[data-testid="tracklist-row"]').forEach((row, idx) => {
                if (out.length >= 40) return;
                const holder = row.closest('[aria-rowindex]');
                const rowIndex = holder ? parseInt(holder.getAttribute('aria-rowindex'), 10) : (idx + 1);
                if (isNaN(rowIndex) || seen.has(rowIndex)) return;
                seen.add(rowIndex);
                const titleEl = row.querySelector('[data-testid="internal-track-link"] div')
                    || row.querySelector('[data-testid="internal-track-link"]')
                    || row.querySelector('a[href^="/track/"] div')
                    || row.querySelector('a[href^="/track/"]');
                const title = titleEl ? titleEl.textContent.trim() : '';
                if (!title) return;
                const artistLinks = Array.from(row.querySelectorAll('a[href^="/artist/"]'));
                const artists = artistLinks.map(a => a.textContent.trim()).filter(Boolean);
                const artistHref = artistLinks.length ? (artistLinks[0].getAttribute('href') || '') : '';
                let duration = '';
                row.querySelectorAll('div, span').forEach(el => {
                    const t = (el.textContent || '').trim();
                    if (el.children.length === 0 && /^\\d{1,2}:\\d{2}$/.test(t)) duration = t;
                });
                const img = findCoverImg(row);
                const rowLikeBtn = row.querySelector('button[data-testid="add-button"]');
                out.push({
                    rowIndex, title,
                    artist: Array.from(new Set(artists)).join(', '),
                    duration,
                    artworkURL: bestImgSrc(img),
                    isLiked: !!(rowLikeBtn && rowLikeBtn.getAttribute('aria-checked') === 'true'),
                    artistHref
                });
            });
            return out;
        }

        function readArtistPage(pagePath) {
            if (!pagePath || !pagePath.startsWith('/artist/')) return null;
            const h1 = document.querySelector('main h1, [data-testid="artist-page"] h1, h1');
            const name = h1 ? h1.textContent.trim() : '';
            if (!name) return null;
            const listenersEl = Array.from(document.querySelectorAll('main span, main div')).find(el =>
                el.children.length === 0 && /monthly listeners/i.test(el.textContent || '')
            );
            const subtitle = listenersEl ? listenersEl.textContent.trim() : 'Artist';
            const heroImg = findCoverImg(document.querySelector('[data-testid="artist-page"]')) || findCoverImg(document.querySelector('main'));
            const artworkURL = bestImgSrc(heroImg);

            const topTracks = [];
            const seenRows = new Set();
            document.querySelectorAll('[data-testid="tracklist-row"]').forEach((row, idx) => {
                if (topTracks.length >= 10) return;
                const holder = row.closest('[aria-rowindex]');
                const rowIndex = holder ? parseInt(holder.getAttribute('aria-rowindex'), 10) : (idx + 1);
                if (isNaN(rowIndex) || seenRows.has(rowIndex)) return;
                seenRows.add(rowIndex);
                const titleEl = row.querySelector('[data-testid="internal-track-link"] div')
                    || row.querySelector('[data-testid="internal-track-link"]')
                    || row.querySelector('a[href^="/track/"] div')
                    || row.querySelector('a[href^="/track/"]');
                const title = titleEl ? titleEl.textContent.trim() : '';
                if (!title) return;
                let duration = '';
                row.querySelectorAll('div, span').forEach(el => {
                    const t = (el.textContent || '').trim();
                    if (el.children.length === 0 && /^\\d{1,2}:\\d{2}$/.test(t)) duration = t;
                });
                const img = findCoverImg(row);
                const rowLikeBtn = row.querySelector('button[data-testid="add-button"]');
                topTracks.push({
                    rowIndex, title, artist: name, duration,
                    artworkURL: bestImgSrc(img),
                    isLiked: !!(rowLikeBtn && rowLikeBtn.getAttribute('aria-checked') === 'true'),
                    artistHref: pagePath
                });
            });

            const releases = [];
            const seenHrefs = new Set();
            for (const card of document.querySelectorAll('[data-encore-id="card"][aria-labelledby^="card-title-spotify:"]')) {
                if (releases.length >= 16) break;
                const titleId = card.getAttribute('aria-labelledby');
                const m = /^card-title-(spotify:(album|playlist|single):[^-\\s]+)(-\\d+)?$/.exec(titleId || '');
                if (!m) continue;
                const parts = m[1].split(':');
                const href = '/' + parts[1] + '/' + parts[2];
                if (seenHrefs.has(href)) continue;
                seenHrefs.add(href);
                const titleEl = document.getElementById(titleId);
                const subEl = document.getElementById(titleId.replace('card-title-', 'card-subtitle-'));
                const img = card.querySelector('img[src^="https://"]');
                const itemTitle = titleEl ? titleEl.textContent.trim() : '';
                if (!itemTitle) continue;
                releases.push({
                    title: itemTitle,
                    subtitle: subEl ? subEl.textContent.trim() : '',
                    artworkURL: bestImgSrc(img),
                    href
                });
            }
            return { href: pagePath, name, subtitle, artworkURL, topTracks, releases };
        }

        window.__visionOpenLyrics = async function() {
            if (isCollectingTracks) return;
            if (window.location.pathname === '/lyrics') { scheduleRead(); return; }
            const btn = document.querySelector('button[data-testid="lyrics-button"]')
                || document.querySelector('button[aria-label*="lyrics" i]');
            if (btn && !btn.disabled && btn.getAttribute('aria-disabled') !== 'true') {
                const pressed = btn.getAttribute('aria-pressed') === 'true' || btn.getAttribute('data-active') === 'true';
                if (!pressed) pageClick(btn);
                await new Promise(r => setTimeout(r, 350));
            }
            if (window.location.pathname !== '/lyrics') {
                visionNavigate('/lyrics');
            }
            await waitFor(() => document.querySelector('[data-testid="fullscreen-lyric"], [data-testid="lyrics-line"], [class*="lyricsContent-lyric"]'), 4000);
            scheduleRead();
        };

        let searchSeq = 0;
        window.__visionSearch = async function(query) {
            const seq = ++searchSeq;
            const trimmed = (query || '').trim();
            const findSearchInput = () => document.querySelector('input[data-testid="search-input"]')
                || document.querySelector('form[role="search"] input')
                || document.querySelector('input[type="search"]')
                || document.querySelector('input[placeholder*="What do you want to play" i]');

            let input = findSearchInput();
            if (!input) {
                const searchNav = document.querySelector('a[href="/search"], button[aria-label="Search"], [data-testid="search-icon"]');
                if (searchNav) {
                    pageClick(searchNav);
                    input = await waitFor(() => findSearchInput(), 3000);
                }
            }
            if (seq !== searchSeq) return;

            if (input) {
                // Drive Spotify's REAL controlled React search input so results load natively without Browser View!
                setReactInputValue(input, trimmed);
                if (trimmed) {
                    input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', bubbles: true }));
                    input.dispatchEvent(new KeyboardEvent('keyup', { key: 'Enter', code: 'Enter', bubbles: true }));
                }
            } else {
                const targetPath = trimmed ? '/search/' + encodeURIComponent(trimmed) : '/search';
                visionNavigate(targetPath);
            }

            if (!trimmed) { scheduleRead(); return; }
            await waitFor(() => seq === searchSeq
                && (window.location.pathname.startsWith('/search')
                    && (document.querySelector('[data-testid="tracklist-row"]') || document.querySelector('[data-encore-id="card"]'))), 8000);
            if (seq === searchSeq) scheduleRead();
        };

        window.__visionPlaySearchRow = async function(rowIndex, expectedTitle) {
            const row = findRowByIndexOrTitle(rowIndex, expectedTitle);
            if (!row) return;
            await playTrackRowElement(row);
        };

        window.__visionPlayQueueRow = async function(rowIndex, expectedTitle) {
            if (window.location.pathname !== '/queue') {
                visionNavigate('/queue');
                await waitFor(() => window.location.pathname === '/queue' && document.querySelector('[data-testid="tracklist-row"]'), 5000);
            }
            const row = findRowByIndexOrTitle(rowIndex, expectedTitle);
            if (!row) return;
            await playTrackRowElement(row);
        };

        function readSearchResults(pagePath) {
            if (!pagePath || !pagePath.startsWith('/search')) return { query: '', topResult: null, songs: [], items: [] };
            let query = '';
            if (pagePath.startsWith('/search/')) {
                try { query = decodeURIComponent(pagePath.slice('/search/'.length).split('/')[0] || ''); } catch (_) {}
            }
            if (!query) {
                const inp = document.querySelector('input[data-testid="search-input"], form[role="search"] input, input[type="search"]');
                if (inp && inp.value) query = inp.value.trim();
            }
            if (!query) return { query: '', topResult: null, songs: [], items: [] };

            let topResult = null;
            const hero = document.querySelector('[data-testid="herocard-click-handler"]');
            if (hero) {
                const container = hero.closest('section, [data-testid="top-result-card"]') || hero.parentElement || hero;
                const link = container.querySelector('a[href^="/track/"], a[href^="/artist/"], a[href^="/album/"], a[href^="/playlist/"]');
                const img = container.querySelector('img[src^="https://"]');
                const titleNode = (link && link.textContent && link.textContent.trim()) ? link : container.querySelector('div[data-encore-id="text"], p[data-encore-id="text"]');
                const topTitle = titleNode ? titleNode.textContent.trim() : '';
                if (topTitle && link) {
                    topResult = {
                        title: topTitle,
                        subtitle: 'Top Result',
                        artworkURL: bestImgSrc(img),
                        href: link.getAttribute('href') || ''
                    };
                }
            }

            const songs = [];
            const seenRows = new Set();
            document.querySelectorAll('[data-testid="tracklist-row"]').forEach((row, idx) => {
                if (songs.length >= 20) return;
                const holder = row.closest('[aria-rowindex]');
                const rowIndex = holder ? parseInt(holder.getAttribute('aria-rowindex'), 10) : (idx + 1);
                if (isNaN(rowIndex) || seenRows.has(rowIndex)) return;
                seenRows.add(rowIndex);
                const titleEl = row.querySelector('[data-testid="internal-track-link"] div')
                    || row.querySelector('[data-testid="internal-track-link"]')
                    || row.querySelector('a[href^="/track/"] div')
                    || row.querySelector('a[href^="/track/"]');
                const title = titleEl ? titleEl.textContent.trim() : '';
                if (!title) return;
                const artistLinks = Array.from(row.querySelectorAll('a[href^="/artist/"]'));
                const artists = artistLinks.map(a => a.textContent.trim()).filter(Boolean);
                const artistHref = artistLinks.length ? (artistLinks[0].getAttribute('href') || '') : '';
                let duration = '';
                row.querySelectorAll('div, span').forEach(el => {
                    const t = (el.textContent || '').trim();
                    if (el.children.length === 0 && /^\\d{1,2}:\\d{2}$/.test(t)) duration = t;
                });
                const img = findCoverImg(row);
                const rowLikeBtn = row.querySelector('button[data-testid="add-button"]');
                songs.push({
                    rowIndex, title,
                    artist: Array.from(new Set(artists)).join(', '),
                    duration,
                    artworkURL: bestImgSrc(img),
                    isLiked: !!(rowLikeBtn && rowLikeBtn.getAttribute('aria-checked') === 'true'),
                    artistHref
                });
            });

            const items = [];
            const seenHrefs = new Set();
            for (const card of document.querySelectorAll('[data-encore-id="card"][aria-labelledby^="card-title-spotify:"]')) {
                if (items.length >= 24) break;
                const titleId = card.getAttribute('aria-labelledby');
                const m = /^card-title-(spotify:(playlist|album|artist|show):[^-\\s]+)(-\\d+)?$/.exec(titleId || '');
                if (!m) continue;
                const parts = m[1].split(':');
                const href = '/' + parts[1] + '/' + parts[2];
                if (seenHrefs.has(href)) continue;
                seenHrefs.add(href);
                const titleEl = document.getElementById(titleId);
                const subEl = document.getElementById(titleId.replace('card-title-', 'card-subtitle-'));
                const img = card.querySelector('img[src^="https://"]');
                const itemTitle = titleEl ? titleEl.textContent.trim() : '';
                if (!itemTitle) continue;
                items.push({
                    title: itemTitle,
                    subtitle: subEl ? subEl.textContent.trim() : '',
                    artworkURL: bestImgSrc(img),
                    href
                });
            }

            return { query, topResult, songs, items };
        }

        function readMetadata() {
            const ms = navigator.mediaSession && navigator.mediaSession.metadata;
            const playPauseBtn = document.querySelector('button[data-testid="control-button-playpause"]');
            const playLabel = (playPauseBtn && playPauseBtn.getAttribute('aria-label') || '').toLowerCase();
            const isPlaying = playLabel.includes('pause');
            const isPlayerReady = !!(playPauseBtn && !playPauseBtn.disabled && playPauseBtn.getAttribute('aria-disabled') !== 'true');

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
                let bestSrc = '';
                let bestSize = -1;
                for (const entry of ms.artwork) {
                    if (!entry || !isValidArtworkURL(entry.src || '')) continue;
                    const m = (entry.sizes || '').match(/(\\d+)x(\\d+)/i);
                    const sz = m ? parseInt(m[1], 10) : 0;
                    if (sz >= bestSize) {
                        bestSize = sz;
                        bestSrc = entry.src;
                    }
                }
                artworkURL = upgradeArtworkURL(bestSrc || ms.artwork[ms.artwork.length - 1].src || '');
            }

            if (!title) {
                const trackEl = document.querySelector('[data-testid="context-item-info-title"]');
                const artistEl = document.querySelector('[data-testid="context-item-info-subtitles"]');
                const imgEl = document.querySelector('[data-testid="cover-art-image"]');
                if (trackEl) title = trackEl.textContent || '';
                if (artistEl) artist = artistEl.textContent || '';
                if (imgEl) artworkURL = bestImgSrc(imgEl);
            }

            // "Playing from" header of the Now Playing view (verified: first playlist/album/collection
            // link in the aside); when that view is closed, fall back to the playing song's album.
            const nowPlayingView = document.querySelector('aside[aria-label="Now playing view"]');
            const contextEl = document.querySelector('[data-testid="context-link"]')
                || (nowPlayingView && Array.from(nowPlayingView.querySelectorAll('a[href]'))
                    .find(a => /^\\/(playlist|album|collection)\\//.test(a.getAttribute('href'))));
            const contextName = (contextEl && contextEl.textContent) ? contextEl.textContent.trim() : album;
            const contextLink = contextEl || document.querySelector('a[data-testid="context-item-link"][href^="/album/"]');
            const contextHref = contextLink && contextLink.getAttribute('href');
            const contextPath = contextHref ? new URL(contextHref, location.origin).pathname : '';
            const contextIsGuess = !contextEl;

            const lyricsBtn = bar.querySelector('button[data-testid="lyrics-button"]')
                || document.querySelector('button[data-testid="lyrics-button"]');

            let lyricEls = Array.from(document.querySelectorAll('[data-testid="fullscreen-lyric"]'));
            if (!lyricEls.length) {
                lyricEls = Array.from(document.querySelectorAll('[data-testid="lyrics-line"], [class*="lyricsContent-lyric"]'));
            }
            const lyricsLines = [];
            let activeLyricIndex = -1;
            lyricEls.forEach((el, idx) => {
                const text = (el.textContent || '').trim();
                lyricsLines.push(text);
                const cls = (typeof el.className === 'string' ? el.className : '') || '';
                const styleColor = window.getComputedStyle(el).color || '';
                const isBrightWhite = styleColor === 'rgb(255, 255, 255)'
                    || /^rgba\\(\\s*255,\\s*255,\\s*255,\\s*(0\\.9|1(\\.0*)?)\\)/.test(styleColor);
                if (cls.includes('active') || el.getAttribute('aria-current') === 'true' || el.getAttribute('data-active') === 'true' || isBrightWhite) {
                    activeLyricIndex = idx;
                }
            });
            const hasLyrics = lyricsLines.length > 0
                || !!(lyricsBtn && !lyricsBtn.disabled && lyricsBtn.getAttribute('aria-disabled') !== 'true');

            const volInput = document.querySelector('[data-testid="volume-bar"] input[type="range"]');
            let volume = 0.75;
            if (volInput) {
                const rawVol = parseFloat(volInput.value);
                const maxVol = parseFloat(volInput.max) || 1;
                if (!isNaN(rawVol) && maxVol > 0) {
                    volume = Math.min(1, Math.max(0, rawVol / maxVol));
                }
            }

            // Scrape mixes and recently played for 3D Spatial Coverflow. Each card is classified by
            // its title and the home shelf it sits in; the app merges scrapes across pages.
            const coverflowItems = [];
            const seenHrefs = new Set();
            const MIX_TITLE = /^(daily mix\\b|discover weekly$|release radar$|on repeat$|repeat rewind$|daylist\\b|daily drive$)|\\bmix$/i;
            const shelfTitle = (el) => {
                const shelf = el.closest('section');
                if (!shelf) return '';
                const heading = shelf.querySelector('h2');
                return ((shelf.getAttribute('aria-label') || '') + ' ' + (heading ? heading.textContent : '')).trim();
            };
            const classify = (title, shelf, isShortcut) => {
                if (MIX_TITLE.test(title) || /made for|mixes/i.test(shelf)) return 'mix';
                if (/recently played|jump back in|recents/i.test(shelf) || isShortcut) return 'recent';
                return 'other';
            };
            const hrefFromUri = (uri) => {
                const m = /^spotify:(playlist|album|artist|show|collection):(.+)$/.exec(uri);
                return m ? '/' + m[1] + '/' + m[2] : '';
            };
            const textById = (id) => {
                const el = document.getElementById(id);
                return el ? el.textContent.trim() : '';
            };
            const pushItem = (item) => {
                if (!item.href || !item.title || !item.artworkURL || seenHrefs.has(item.href)) return;
                seenHrefs.add(item.href);
                coverflowItems.push(item);
            };

            // Home shelf cards: <div data-encore-id="card" aria-labelledby="card-title-spotify:playlist:ID-N">,
            // title/subtitle in #card-title-… / #card-subtitle-… (verified on device, Dec 2026).
            for (const card of document.querySelectorAll('[data-encore-id="card"][aria-labelledby^="card-title-spotify:"]')) {
                if (coverflowItems.length >= 120) break;
                const titleId = card.getAttribute('aria-labelledby');
                const m = /^card-title-(spotify:[a-z]+:[^-\\s]+)(-\\d+)?$/.exec(titleId);
                if (!m) continue;
                const img = card.querySelector('img[src^="https://"]');
                const cardTitle = textById(titleId);
                pushItem({
                    title: cardTitle,
                    subtitle: textById(titleId.replace('card-title-', 'card-subtitle-')),
                    artworkURL: bestImgSrc(img),
                    href: hrefFromUri(m[1]),
                    kind: classify(cardTitle, shelfTitle(card), false)
                });
            }

            // Greeting shortcut grid ("Good afternoon"): Spotify's quick recents, linked artwork + title tiles.
            const greeting = Array.from(document.querySelectorAll('section')).find(s => !s.getAttribute('data-testid')
                && !s.querySelector('[data-encore-id="card"]')
                && s.querySelector('a[href^="/playlist/"], a[href^="/album/"]'));
            if (greeting) {
                for (const tile of greeting.querySelectorAll('[draggable="true"]')) {
                    const links = Array.from(tile.querySelectorAll('a[href^="/playlist/"], a[href^="/album/"], a[href^="/artist/"], a[href^="/collection/"]'));
                    if (!links.length) continue;
                    const tileTitle = links.map(a => a.textContent.trim()).find(Boolean) || '';
                    const img = tile.querySelector('img[src^="https://"]');
                    pushItem({
                        title: tileTitle,
                        subtitle: '',
                        artworkURL: bestImgSrc(img),
                        href: links[0].getAttribute('href'),
                        kind: classify(tileTitle, '', true)
                    });
                }
            }

            // Your Library sidebar rows (always rendered): saved mixes plus a recents fallback.
            const libraryRows = document.querySelectorAll('[aria-labelledby*="listrow-title-spotify:"]');
            for (const row of libraryRows) {
                if (coverflowItems.length >= 120) break;
                const match = (row.getAttribute('aria-labelledby') || '').match(/listrow-title-(spotify:(playlist|album|artist|show):([A-Za-z0-9]+))/);
                if (!match) continue;
                const href = '/' + match[2] + '/' + match[3];
                if (seenHrefs.has(href)) continue;
                const titleEl = document.getElementById('listrow-title-' + match[1]);
                const img = row.querySelector('img[src^="https://"]');
                const titleText = titleEl ? titleEl.textContent.trim() : '';
                if (!titleText || !img) continue;
                seenHrefs.add(href);
                const subEl = document.getElementById('listrow-subtitle-' + match[1]);
                coverflowItems.push({
                    title: titleText,
                    subtitle: subEl ? subEl.textContent.trim() : '',
                    artworkURL: bestImgSrc(img),
                    href: href,
                    kind: MIX_TITLE.test(titleText) ? 'mix' : 'library'
                });
            }

            const userWidget = document.querySelector('[data-testid="user-widget-link"]');
            const madeForShelf = Array.from(document.querySelectorAll('section[aria-label]'))
                .map(s => /^made for\\s+(.+)$/i.exec(s.getAttribute('aria-label').trim()))
                .find(Boolean);
            const userName = ((userWidget && userWidget.getAttribute('aria-label')) || (madeForShelf ? madeForShelf[1] : '')).trim();
            const isLoggedIn = !document.querySelector('[data-testid="login-button"]');
            const pagePath = window.location.pathname;
            let pageArtworkURL = '';
            if (TRACKLIST_PATH.test(pagePath)) {
                const heroContainer = document.querySelector('[data-testid="album-page"], [data-testid="playlist-page"], main');
                pageArtworkURL = bestImgSrc(findCoverImg(heroContainer));
            }
            const tracks = readTrackRows(pagePath);
            const searchResults = readSearchResults(pagePath);
            const queueTracks = readQueueTracks(pagePath);
            const artistPage = readArtistPage(pagePath);

            // Delta-encode heavy arrays so 1-Hz playback progress ticks don't re-bridge 100+ objects over IPC!
            const lyricsJSON = JSON.stringify(lyricsLines);
            const coverflowJSON = JSON.stringify(coverflowItems);
            const tracksJSON = JSON.stringify(tracks);
            const sendLyrics = (lyricsJSON !== window.__visionLastLyricsJSON);
            const sendCoverflow = (coverflowJSON !== window.__visionLastCoverflowJSON);
            const sendTracks = (tracksJSON !== window.__visionLastTracksJSON);

            const payload = {
                title, artist, album, contextName, contextPath, contextIsGuess, artworkURL,
                isPlaying, isShuffled, repeatMode, isLiked,
                hasLyrics,
                lyricsLines: sendLyrics ? lyricsLines : null,
                activeLyricIndex,
                coverflowItems: sendCoverflow ? coverflowItems : null,
                positionText, durationText, positionSeconds: posSec, durationSeconds: durSec, progress, volume,
                userName, isLoggedIn, pagePath, pageArtworkURL,
                tracks: sendTracks ? tracks : null,
                isCollectingTracks, searchResults,
                queueTracks, artistPage, connectDevices: cachedConnectDevices, isPlayerReady
            };
            const serialized = JSON.stringify(payload);
            if (serialized === lastPayload) return;
            lastPayload = serialized;
            if (sendLyrics) window.__visionLastLyricsJSON = lyricsJSON;
            if (sendCoverflow) window.__visionLastCoverflowJSON = coverflowJSON;
            if (sendTracks) window.__visionLastTracksJSON = tracksJSON;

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
