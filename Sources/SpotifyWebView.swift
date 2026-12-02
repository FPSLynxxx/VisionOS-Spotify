import AVFoundation
import Combine
import Network
import SwiftUI
import UIKit
import WebKit

enum SpotifyTab: Equatable {
    case home
    case search
    case library
    case liked
    case other
}

@MainActor
final class SpotifyWebViewModel: ObservableObject {
    static let homeURL = URL(string: "https://open.spotify.com/")!
    static let searchURL = URL(string: "https://open.spotify.com/search")!
    static let likedURL = URL(string: "https://open.spotify.com/collection/tracks")!
    static let lyricsURL = URL(string: "https://open.spotify.com/lyrics")!
    static let fullWindowSize = CGSize(width: 1280, height: 800)
    static let fullWindowMinSize = CGSize(width: 720, height: 540)
    static let miniPlayerWindowSize = CGSize(width: 540, height: 640)
    static let karaokeWindowSize = CGSize(width: 920, height: 640)

    private enum DefaultsKey {
        static let pageZoom = "VisionSpotify.pageZoom"
        static let glassMode = "VisionSpotify.glassMode"
        static let frameless = "VisionSpotify.frameless"
        static let coverflowLibrary = "VisionSpotify.coverflowLibrary"
        static let immersiveRing = "VisionSpotify.immersive.ring"
        static let immersiveStage = "VisionSpotify.immersive.stage"
        static let immersiveVisualizer = "VisionSpotify.immersive.visualizer"
        static let immersiveLyrics = "VisionSpotify.immersive.lyrics"
        static let immersiveVizMode = "VisionSpotify.immersive.vizMode"
        static let audioSpatialMode = "VisionSpotify.audioSpatialMode"
    }

    static let floatingMiniWindowID = "floating-mini"
    static let floatingLyricsWindowID = "floating-lyrics"

    enum AudioSpatialMode: String, CaseIterable {
        case spatial
        case stereo
        case window

        var label: String {
            switch self {
            case .spatial: return "Spatial"
            case .stereo: return "Stereo"
            case .window: return "Window"
            }
        }

        var icon: String {
            switch self {
            case .spatial: return "waveform.and.person.filled"
            case .stereo: return "headphones"
            case .window: return "macwindow"
            }
        }
    }

    // Desktop macOS Safari User-Agent so Spotify serves the full web player instead of mobile prompts.
    static let desktopUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var isMiniPlayer = false
    @Published var isCoverflowMode = false
    @Published var isKaraokeMode = false
    @Published var isLyricsMode = false
    @Published var activeTab: SpotifyTab = .home
    @Published var playback = SpotifyPlaybackState()
    @Published var cachedCoverflowItems: [CoverflowItem] = []

    // MARK: Native Apple Music library (default surface; the Spotify page runs hidden underneath)

    static let likedSongsItem = CoverflowItem(
        id: "/collection/tracks", title: "Liked Songs", subtitle: "Your saved songs",
        artworkURL: "", href: "/collection/tracks", kind: .library
    )

    /// Playlist / album / Liked Songs open in the native detail view; nil shows the grid.
    @Published var libraryDetail: CoverflowItem?
    @Published var librarySearch = ""
    /// Native SwiftUI Search view state.
    @Published var isSearchMode = false
    @Published var searchQuery = ""
    /// Native SwiftUI Artist profile route (`/artist/<id>`).
    @Published var activeArtistHref: String?
    /// Live network reachability from `NWPathMonitor`.
    @Published private(set) var isOffline = false
    /// visionOS spatialization mode: Spatial (head-tracked large), Stereo (bypassed), or Window-anchored.
    @Published var audioSpatialMode: AudioSpatialMode = {
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.audioSpatialMode) ?? ""
        return AudioSpatialMode(rawValue: raw) ?? .spatial
    }()
    private let pathMonitor = NWPathMonitor()
    /// Show Spotify's own web page instead of native SwiftUI (OAuth sign-in or explicit globe toggle).
    @Published var showSpotifyWeb = false
    @Published private(set) var isOnSpotifyApp = true
    @Published private(set) var coverflowLibrary = CoverflowLibrary()

    var showsWebSurface: Bool {
        showSpotifyWeb || !isOnSpotifyApp || !playback.isLoggedIn
    }

    private var cachedDetailTracks: [String: [SpotifyTrack]] = [:]

    var detailTracks: [SpotifyTrack] {
        guard let detail = libraryDetail else { return [] }
        if playback.pagePath == detail.href, !playback.tracks.isEmpty {
            return playback.tracks
        }
        return cachedDetailTracks[detail.href] ?? []
    }

    /// Songs of the current playlist/album, shown on the immersive ring.
    struct RingContext: Equatable {
        let path: String
        let tracks: [SpotifyTrack]
        /// Album/playlist cover for rows without their own art (album tracklists).
        let fallbackArtworkURL: String
    }

    @Published private(set) var ringContext: RingContext?
    /// Spotify Connect playback has been pulled to this browser once this launch.
    private var didClaimPlayback = false
    @Published var immersiveShowsProfiler = false
    private var publishCounter: AnyCancellable?

    // MARK: Immersive space

    static let immersiveSpaceID = "spotify-immersive"

    /// Set by ImmersiveView on appear/disappear, so it is right however the space was closed.
    @Published var isImmersiveOpen = false {
        didSet {
            guard isImmersiveOpen != oldValue else { return }
            ringCollectRequested = nil
            if isImmersiveOpen { updateRingContext(from: playback) }
        }
    }
    /// Context whose tracklist the hidden page was last sent to collect (avoids repeat navigation).
    private var ringCollectRequested: String?
    @Published var immersiveShowsRing = UserDefaults.standard.object(forKey: DefaultsKey.immersiveRing) as? Bool ?? true {
        didSet { UserDefaults.standard.set(immersiveShowsRing, forKey: DefaultsKey.immersiveRing) }
    }
    @Published var immersiveShowsStage = UserDefaults.standard.object(forKey: DefaultsKey.immersiveStage) as? Bool ?? true {
        didSet { UserDefaults.standard.set(immersiveShowsStage, forKey: DefaultsKey.immersiveStage) }
    }
    @Published var immersiveShowsVisualizer = UserDefaults.standard.object(forKey: DefaultsKey.immersiveVisualizer) as? Bool ?? true {
        didSet { UserDefaults.standard.set(immersiveShowsVisualizer, forKey: DefaultsKey.immersiveVisualizer) }
    }
    @Published var immersiveShowsLyrics = UserDefaults.standard.object(forKey: DefaultsKey.immersiveLyrics) as? Bool ?? false {
        didSet {
            UserDefaults.standard.set(immersiveShowsLyrics, forKey: DefaultsKey.immersiveLyrics)
            if immersiveShowsLyrics {
                ensureImmersiveLyricsLoaded(force: true)
            }
        }
    }

    enum ImmersiveRingMode: String {
        case tracks
        case playlists
    }

    @Published var immersiveRingMode: ImmersiveRingMode = .tracks
    @Published var immersiveLiveAudio = false
    @Published var sleepTimerRemainingMinutes: Int?

    func toggleImmersiveLiveAudio() {
        if immersiveLiveAudio {
            AudioReactor.shared.stop()
            immersiveLiveAudio = false
        } else {
            Task { @MainActor in
                let started = await AudioReactor.shared.start()
                self.immersiveLiveAudio = started
            }
        }
    }
    private var sleepTimerTask: Task<Void, Never>?

    /// Auto-pauses playback after `minutes` (pass `nil` to cancel).
    func setSleepTimer(minutes: Int?) {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerRemainingMinutes = minutes
        guard let minutes, minutes > 0 else { return }
        sleepTimerTask = Task { @MainActor [weak self] in
            var remaining = minutes
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                remaining -= 1
                self.sleepTimerRemainingMinutes = remaining > 0 ? remaining : nil
            }
            guard !Task.isCancelled, let self else { return }
            if self.isPlaying {
                self.mediaBridge.togglePlayPause()
            }
            self.sleepTimerTask = nil
        }
    }

    private var lastLyricsOpenAttempt: Date = .distantPast

    /// Ensures the hidden Spotify page opens `/lyrics` so synced lines populate in Immersive mode
    /// without interrupting an active tracklist scroll collection or accidentally toggling lyrics off.
    func ensureImmersiveLyricsLoaded(force: Bool = false) {
        guard isImmersiveOpen, immersiveShowsLyrics, !playback.isCollectingTracks else { return }
        if !force, Date().timeIntervalSince(lastLyricsOpenAttempt) < 2.0 { return }
        if playback.pagePath != "/lyrics" || playback.lyricsLines.isEmpty {
            lastLyricsOpenAttempt = Date()
            mediaBridge.openLyricsIfNeeded()
        }
    }
    @Published var immersiveVisualizerMode: SpectrumRingsVisualizer.Mode = {
        let raw = UserDefaults.standard.string(forKey: DefaultsKey.immersiveVizMode) ?? ""
        return SpectrumRingsVisualizer.Mode(rawValue: raw) ?? .dome
    }() {
        didSet { UserDefaults.standard.set(immersiveVisualizerMode.rawValue, forKey: DefaultsKey.immersiveVizMode) }
    }

    private var lastResumeCheck: Date = .distantPast

    /// Called when the app returns to `.active` after visionOS sleep/backgrounding.
    /// Ensures the hidden WKWebView process is alive and Spotify Connect is re-claimed so Play/Pause always works.
    func handleAppBecameActive() {
        guard Date().timeIntervalSince(lastResumeCheck) > 2.0 else { return }
        lastResumeCheck = Date()
        guard let webView else { return }

        webView.evaluateJavaScript("Boolean(window.__visionSpotifyMediaBridgeInstalled && document.querySelector('button[data-testid=\"control-button-playpause\"]'))") { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if error != nil || (result as? Bool) != true {
                    self.debugLog("Resume check: WebView unresponsive — reloading Spotify")
                    self.didClaimPlayback = false
                    webView.reload()
                } else if !self.isPlaying {
                    // Re-claim Connect device silently on resume in case Spotify transferred or dropped this browser.
                    self.mediaBridge.claimPlayback()
                }
            }
        }
    }

    func toggleImmersive(open: OpenImmersiveSpaceAction, dismiss: DismissImmersiveSpaceAction) {
        Task {
            if isImmersiveOpen {
                debugLog("Dismissing immersive space")
                await dismiss()
            } else {
                let result = await open(id: Self.immersiveSpaceID)
                debugLog("openImmersiveSpace result: \(String(describing: result))")
            }
        }
    }

    /// Diagnostics readable over Web Inspector as `window.__visionLog` (device syslog drops NSLog).
    func debugLog(_ message: String) {
        NSLog("[VisionSpotify] %@", message)
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(message)"
        guard let data = try? JSONEncoder().encode(line), let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("(window.__visionLog = window.__visionLog || []).push(\(json));", completionHandler: nil)
    }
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

    @Published var isFrameless: Bool {
        didSet {
            UserDefaults.standard.set(isFrameless, forKey: DefaultsKey.frameless)
            applyVisualModes()
        }
    }

    weak var webView: WKWebView?
    let mediaBridge = SpotifyMediaBridge()

    init() {
        let savedZoom = UserDefaults.standard.double(forKey: DefaultsKey.pageZoom)
        self.pageZoom = savedZoom > 0 ? savedZoom : 1.0

        if UserDefaults.standard.object(forKey: DefaultsKey.glassMode) == nil {
            self.isGlassMode = true
        } else {
            self.isGlassMode = UserDefaults.standard.bool(forKey: DefaultsKey.glassMode)
        }

        self.isFrameless = UserDefaults.standard.bool(forKey: DefaultsKey.frameless)

        if let data = UserDefaults.standard.data(forKey: DefaultsKey.coverflowLibrary),
           let stored = try? JSONDecoder().decode(CoverflowLibrary.self, from: data) {
            coverflowLibrary = stored
            cachedCoverflowItems = stored.items
        }

        mediaBridge.onStateUpdate = { [weak self] state, image in
            guard let self else { return }
            PerfMonitor.shared.measure("page state update") {
                if self.playback != state {
                    self.playback = state
                }
                if !state.pagePath.isEmpty, !state.tracks.isEmpty {
                    self.cachedDetailTracks[state.pagePath] = state.tracks
                }
                self.ingestCoverflow(state.coverflowItems)
                self.updateRingContext(from: state)
                if let image {
                    if self.artworkImage !== image {
                        self.artworkImage = image
                    }
                } else if state.artworkURL.isEmpty, self.artworkImage != nil {
                    self.artworkImage = nil
                }
                if let label = state.formattedLabel, self.nowPlaying != label {
                    self.nowPlaying = label
                }
            }
            // Once per launch, as soon as the signed-in page is up: play here, not on another device.
            if !self.didClaimPlayback, state.isLoggedIn, !state.pagePath.isEmpty {
                self.didClaimPlayback = true
                self.mediaBridge.claimPlayback()
            }
        }

        // Profiler snapshots (published while the immersive space runs) readable as window.__visionPerf.
        PerfMonitor.shared.exportJSON = { [weak self] json in
            self?.webView?.evaluateJavaScript("window.__visionPerf = \(json);", completionHandler: nil)
        }
        // How often SwiftUI is told the model changed (each one re-evaluates every observing view).
        publishCounter = objectWillChange.sink { _ in
            MainActor.assumeIsolated { PerfMonitor.shared.count("model publishes") }
        }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            let offline = (path.status != .satisfied)
            Task { @MainActor in
                guard let self, self.isOffline != offline else { return }
                self.isOffline = offline
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.local.visionspotify.network"))
        applyAudioSpatialMode()
    }

    deinit {
        pathMonitor.cancel()
    }

    func setAudioSpatialMode(_ mode: AudioSpatialMode) {
        audioSpatialMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.audioSpatialMode)
        applyAudioSpatialMode()
    }

    func applyAudioSpatialMode() {
        let session = AVAudioSession.sharedInstance()
        do {
            switch audioSpatialMode {
            case .spatial:
                try session.setIntendedSpatialExperience(
                    .headTracked(soundStageSize: .large, anchoringStrategy: .automatic)
                )
            case .stereo:
                try session.setIntendedSpatialExperience(.bypassed)
            case .window:
                let sceneId = webView?.window?.windowScene?.session.persistentIdentifier
                if let sceneId {
                    try session.setIntendedSpatialExperience(
                        .headTracked(soundStageSize: .small, anchoringStrategy: .scene(identifier: sceneId))
                    )
                } else {
                    try session.setIntendedSpatialExperience(
                        .headTracked(soundStageSize: .small, anchoringStrategy: .automatic)
                    )
                }
            }
        } catch {
            debugLog("Audio spatial mode error: \(error.localizedDescription)")
        }
    }

    var isPlaying: Bool {
        playback.isPlaying
    }

    /// The native library scrapes Home (mixes, recently played), so the hidden page always starts there.
    var initialURL: URL {
        Self.homeURL
    }

    func rememberURL(_ url: URL?) {
        guard let url else { return }
        isOnSpotifyApp = url.host == "open.spotify.com"
        guard isOnSpotifyApp else { return }
        let path = url.path
        if path == "/lyrics" {
            if !isMiniPlayer && !isImmersiveOpen && !isLyricsMode {
                isLyricsMode = true
                applyVisualModes()
            }
            return
        }
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        if path == "/" || path.isEmpty {
            activeTab = .home
        } else if path.hasPrefix("/search") {
            activeTab = .search
        } else if path.hasPrefix("/collection/tracks") {
            activeTab = .liked
        } else if path.hasPrefix("/collection") {
            activeTab = .library
        } else {
            activeTab = .other
        }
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

    func navigate(to url: URL, tab: SpotifyTab) {
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        if isCoverflowMode {
            withAnimation(.easeOut(duration: 0.18)) {
                isCoverflowMode = false
            }
        }
        activeTab = tab
        // Use in-page SPA routing when already on open.spotify.com so music never pauses.
        if webView?.url?.host == "open.spotify.com" {
            let path = url.path.isEmpty ? "/" : url.path
            mediaBridge.navigateSPA(path: path)
        } else {
            webView?.load(URLRequest(url: url))
        }
    }

    func toggleCoverflow() {
        if isMiniPlayer {
            isMiniPlayer = false
            isKaraokeMode = false
            applyWindowGeometry(miniPlayer: false, karaoke: false)
        }
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        isSearchMode = false
        activeArtistHref = nil
        withAnimation(.easeOut(duration: 0.2)) {
            isCoverflowMode.toggle()
        }
        // Mixes and recently played live on Home; if either is still unknown, load Home behind the
        // carousel (in-page routing, playback continues) so the scraper can pick them up.
        if isCoverflowMode, coverflowLibrary.needsHomeScan, webView?.url?.host == "open.spotify.com" {
            activeTab = .home
            mediaBridge.navigateSPA(path: "/")
        }
    }

    private func ingestCoverflow(_ scraped: [CoverflowItem]) {
        guard !scraped.isEmpty else { return }
        var updated = coverflowLibrary
        updated.ingest(scraped)
        guard updated != coverflowLibrary else { return }
        coverflowLibrary = updated
        cachedCoverflowItems = updated.items
        if let data = try? JSONEncoder().encode(updated) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.coverflowLibrary)
        }
    }

    func openCoverflowItem(_ item: CoverflowItem) {
        withAnimation(.easeOut(duration: 0.18)) {
            isCoverflowMode = false
        }
        openDetail(item)
    }

    func goHome() {
        withAnimation(.easeOut(duration: 0.16)) {
            showSpotifyWeb = false
            isSearchMode = false
            activeArtistHref = nil
            libraryDetail = nil
        }
        navigate(to: Self.homeURL, tab: .home)
    }

    func refreshLibrary() {
        mediaBridge.navigateSPA(path: "/")
    }

    func openArtist(href: String) {
        guard href.hasPrefix("/artist/") else { return }
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        withAnimation(.easeOut(duration: 0.16)) {
            showSpotifyWeb = false
            isCoverflowMode = false
            isSearchMode = false
            activeArtistHref = href
        }
        mediaBridge.openArtist(path: href)
    }

    func closeArtist() {
        withAnimation(.easeOut(duration: 0.16)) {
            activeArtistHref = nil
        }
    }

    func playContext(path: String, shuffle: Bool) {
        mediaBridge.playContext(path: path, shuffle: shuffle)
    }

    func playArtistTrack(_ track: SpotifyTrack) {
        guard let href = activeArtistHref else { return }
        mediaBridge.playTrack(path: href, rowIndex: track.rowIndex)
    }

    func toggleRowLike(_ track: SpotifyTrack) {
        mediaBridge.toggleRowLike(rowIndex: track.rowIndex)
    }

    func refreshQueue() {
        mediaBridge.openQueue()
    }

    func playQueueTrack(_ track: SpotifyTrack) {
        mediaBridge.playQueueTrack(rowIndex: track.rowIndex)
    }

    func scanConnectDevices() {
        mediaBridge.scanConnectDevices()
    }

    func selectConnectDevice(_ name: String) {
        mediaBridge.selectConnectDevice(name: name)
    }

    func skipBy(seconds: Double) {
        guard playback.durationSeconds > 0 else { return }
        let target = max(0, min(playback.durationSeconds, playback.positionSeconds + seconds))
        seek(to: target / playback.durationSeconds)
    }

    func openSearch() {
        if isMiniPlayer {
            isMiniPlayer = false
            isKaraokeMode = false
            applyWindowGeometry(miniPlayer: false, karaoke: false)
        }
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        withAnimation(.easeOut(duration: 0.16)) {
            showSpotifyWeb = false
            isCoverflowMode = false
            activeArtistHref = nil
            isSearchMode = true
        }
        activeTab = .search
        if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            mediaBridge.searchSpotify(query: searchQuery)
        }
    }

    func submitSearch() {
        mediaBridge.searchSpotify(query: searchQuery)
    }

    func clearSearch() {
        searchQuery = ""
        mediaBridge.searchSpotify(query: "")
    }

    func playSearchTrack(_ track: SpotifyTrack) {
        mediaBridge.playSearchTrack(rowIndex: track.rowIndex)
    }

    func openLikedSongs() {
        openDetail(Self.likedSongsItem)
    }

    func toggleSpotifyWeb() {
        withAnimation(.easeOut(duration: 0.16)) {
            showSpotifyWeb.toggle()
            if showSpotifyWeb {
                isSearchMode = false
                isLyricsMode = false
                isCoverflowMode = false
                activeArtistHref = nil
            }
        }
    }

    // MARK: - Native Library Actions

    func openDetail(_ item: CoverflowItem) {
        if isLyricsMode {
            isLyricsMode = false
            applyVisualModes()
        }
        withAnimation(.easeOut(duration: 0.16)) {
            showSpotifyWeb = false
            isSearchMode = false
            activeArtistHref = nil
            libraryDetail = item
        }
        librarySearch = ""
        activeTab = item.href == Self.likedSongsItem.href ? .liked : .other
        mediaBridge.openAndCollectTracks(path: item.href)
    }

    func closeDetail() {
        withAnimation(.easeOut(duration: 0.16)) {
            libraryDetail = nil
        }
        librarySearch = ""
    }

    func play(_ item: CoverflowItem, shuffle: Bool = false) {
        mediaBridge.playContext(path: item.href, shuffle: shuffle)
    }

    func playTrack(_ track: SpotifyTrack) {
        guard let detail = libraryDetail else { return }
        mediaBridge.playTrack(path: detail.href, rowIndex: track.rowIndex)
    }

    /// Plays a song from the immersive ring's playlist/album.
    func playRingTrack(_ track: SpotifyTrack) {
        guard let context = ringContext else { return }
        mediaBridge.playTrack(path: context.path, rowIndex: track.rowIndex)
    }

    /// The ring shows the playlist/album the current song plays from. Its tracklist is read when the
    /// hidden page shows that route; while immersive (page hidden) the page is sent there to collect it.
    private func updateRingContext(from state: SpotifyPlaybackState) {
        let path = state.contextPath
        guard !path.isEmpty else { return }
        if state.pagePath == path, !state.tracks.isEmpty {
            let contextArtwork = cachedCoverflowItems.first { $0.href == path }?.artworkURL ?? ""
            let context = RingContext(
                path: path,
                tracks: state.tracks,
                fallbackArtworkURL: contextArtwork.isEmpty ? state.artworkURL : contextArtwork
            )
            if context != ringContext { ringContext = context }
            // Once ring track collection finishes, open /lyrics if immersive lyrics are toggled on.
            if isImmersiveOpen, immersiveShowsLyrics, !state.isCollectingTracks,
               state.lyricsLines.isEmpty, state.pagePath != "/lyrics" {
                ensureImmersiveLyricsLoaded()
            }
        } else if isImmersiveOpen, ringContext?.path != path, ringCollectRequested != path,
                  !state.contextIsGuess || ringContext == nil {
            // A guessed album changes with every song; only use it when the ring has nothing yet,
            // so song changes don't send the page off to scroll through a new tracklist each time.
            ringCollectRequested = path
            debugLog("Collecting ring tracks for \(path)")
            mediaBridge.openAndCollectTracks(path: path)
        }
        // Also re-open /lyrics when immersive lyrics are active and collection just finished.
        if isImmersiveOpen, immersiveShowsLyrics, !state.isCollectingTracks,
           state.lyricsLines.isEmpty, state.pagePath != "/lyrics" {
            ensureImmersiveLyricsLoaded()
        }
    }

    func quickShuffle() {
        guard let item = cachedCoverflowItems.randomElement() else { return }
        play(item, shuffle: true)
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
        pageZoom = 1.0
    }

    var zoomPercentageText: String {
        "\(Int((pageZoom * 100).rounded()))%"
    }

    // MARK: - Spatial Modes (Liquid Glass Mini Player, Ambient Lyrics, Liquid Glass CSS)

    func toggleGlassMode() {
        isGlassMode.toggle()
    }

    func toggleFrameless() {
        withAnimation(.easeOut(duration: 0.18)) {
            isFrameless.toggle()
        }
    }

    func toggleMiniPlayer() {
        let nextMini = !isMiniPlayer
        if nextMini {
            isLyricsMode = false
            isCoverflowMode = false
            isSearchMode = false
            activeArtistHref = nil
        }
        if !nextMini {
            isKaraokeMode = false
        }

        // Request visionOS window geometry update immediately before SwiftUI transition.
        applyWindowGeometry(miniPlayer: nextMini, karaoke: nextMini && isKaraokeMode)

        withAnimation(.easeOut(duration: 0.16)) {
            isMiniPlayer = nextMini
        }

        applyVisualModes()
        if !nextMini {
            webView?.setNeedsLayout()
            webView?.layoutIfNeeded()
        }
    }

    func toggleKaraokeMode() {
        guard isMiniPlayer else { return }
        if !isKaraokeMode && !playback.hasLyrics { return }
        let nextKaraoke = !isKaraokeMode

        applyWindowGeometry(miniPlayer: true, karaoke: nextKaraoke)

        withAnimation(.easeOut(duration: 0.2)) {
            isKaraokeMode = nextKaraoke
        }

        // Open /lyrics idempotently when entering Karaoke, toggle closed when exiting.
        let onLyricsPage = playback.pagePath == "/lyrics" || webView?.url?.path == "/lyrics"
        if nextKaraoke && !onLyricsPage {
            mediaBridge.openLyricsIfNeeded()
        } else if !nextKaraoke && onLyricsPage {
            mediaBridge.clickLyricsButton()
        }
    }

    func seekToLyric(index: Int) {
        mediaBridge.seekToLyric(index: index)
    }

    func openKaraokeFromLyrics() {
        guard playback.hasLyrics else { return }
        isLyricsMode = false
        isSearchMode = false
        isCoverflowMode = false
        applyWindowGeometry(miniPlayer: true, karaoke: true)
        withAnimation(.easeOut(duration: 0.18)) {
            isMiniPlayer = true
            isKaraokeMode = true
        }
        applyVisualModes()
        if playback.pagePath != "/lyrics" {
            mediaBridge.openLyricsIfNeeded()
        }
    }

    func toggleLyricsMode() {
        guard playback.hasLyrics || isLyricsMode else { return }
        if !isLyricsMode && isMiniPlayer {
            isMiniPlayer = false
            isKaraokeMode = false
            applyWindowGeometry(miniPlayer: false, karaoke: false)
        }
        if !isLyricsMode {
            isCoverflowMode = false
            isSearchMode = false
        }
        isLyricsMode.toggle()
        applyVisualModes()

        // Pure SPA navigation — never calls webView.load() so playback never pauses or freezes!
        let onLyricsPage = playback.pagePath == "/lyrics" || webView?.url?.path == "/lyrics"
        if isLyricsMode && !onLyricsPage {
            mediaBridge.openLyricsIfNeeded()
        } else if !isLyricsMode && onLyricsPage {
            mediaBridge.clickLyricsButton()
        }
    }

    func applyWindowGeometry(miniPlayer: Bool, karaoke: Bool = false) {
        let targetSize: CGSize
        let minSize: CGSize
        if miniPlayer {
            targetSize = karaoke ? Self.karaokeWindowSize : Self.miniPlayerWindowSize
            minSize = targetSize
        } else {
            targetSize = Self.fullWindowSize
            minSize = Self.fullWindowMinSize
        }

        let scene = webView?.window?.windowScene
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        if let windowScene = scene {
            let preferences = UIWindowScene.GeometryPreferences.Vision(size: targetSize)
            preferences.minimumSize = minSize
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
        \(setAttr("data-vision-frameless", isFrameless))
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - Session & Metadata

    func clearSession() {
        UserDefaults.standard.removeObject(forKey: DefaultsKey.coverflowLibrary)
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.nowPlaying = nil
                self.artworkImage = nil
                self.playback = SpotifyPlaybackState()
                self.coverflowLibrary = CoverflowLibrary()
                self.cachedCoverflowItems = []
                self.libraryDetail = nil
                self.ringContext = nil
                self.ringCollectRequested = nil
                self.didClaimPlayback = false
                self.isLyricsMode = false
                self.isKaraokeMode = false
                self.isSearchMode = false
                self.activeArtistHref = nil
                self.cachedDetailTracks.removeAll()
                self.setSleepTimer(minutes: nil)
                self.searchQuery = ""
                self.showSpotifyWeb = true
                if self.isMiniPlayer {
                    self.isMiniPlayer = false
                    self.applyWindowGeometry(miniPlayer: false)
                }
                self.mediaBridge.clear()
                self.navigate(to: Self.homeURL, tab: .home)
            }
        }
    }

    func updateNowPlaying(from title: String?) {
        guard let raw = title?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return
        }
        if raw.contains("•") || raw.contains("·") {
            if nowPlaying != raw { nowPlaying = raw }
        } else if raw.lowercased().hasPrefix("spotify") {
            if !isPlaying, nowPlaying != nil {
                nowPlaying = nil
            }
        }
    }
}

struct SpotifyWebView: UIViewRepresentable {
    @ObservedObject var model: SpotifyWebViewModel

    private static func makeLiquidGlassInjectorScript(glassEnabled: Bool, lyricsEnabled: Bool, framelessEnabled: Bool) -> String {
        let css: String
        if let url = Bundle.main.url(forResource: "liquid-glass", withExtension: "css"),
           let loaded = try? String(contentsOf: url, encoding: .utf8) {
            css = loaded
        } else {
            css = ""
        }

        let encodedCSS: String
        if let data = try? JSONEncoder().encode(css),
           let json = String(data: data, encoding: .utf8) {
            encodedCSS = json
        } else {
            encodedCSS = "\"\""
        }

        return """
        (function() {
            const cssText = \(encodedCSS);
            if (\(glassEnabled ? "true" : "false")) {
                document.documentElement.setAttribute('data-vision-glass', 'true');
            }
            if (\(lyricsEnabled ? "true" : "false")) {
                document.documentElement.setAttribute('data-vision-lyrics', 'true');
            }
            if (\(framelessEnabled ? "true" : "false")) {
                document.documentElement.setAttribute('data-vision-frameless', 'true');
            }

            function ensureStyle() {
                if (!cssText) return;
                let style = document.getElementById('vision-spotify-style');
                if (!style) {
                    style = document.createElement('style');
                    style.id = 'vision-spotify-style';
                    style.textContent = cssText;
                    (document.head || document.documentElement).appendChild(style);
                }
            }

            ensureStyle();
            document.addEventListener('DOMContentLoaded', ensureStyle);
            const observer = new MutationObserver(ensureStyle);
            observer.observe(document.documentElement, { childList: true });
        })();
        """
    }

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
            source: Self.makeLiquidGlassInjectorScript(
                glassEnabled: model.isGlassMode,
                lyricsEnabled: model.isLyricsMode,
                framelessEnabled: model.isFrameless
            ),
            injectionTime: .atDocumentStart,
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
        webView.isInspectable = true
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.pageZoom = CGFloat(model.pageZoom)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.showsHorizontalScrollIndicator = false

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
        private var urlObservation: NSKeyValueObservation?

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
            urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
                let newURL = view.url
                let canBack = view.canGoBack
                let canForward = view.canGoForward
                Task { @MainActor in
                    self?.model.canGoBack = canBack
                    self?.model.canGoForward = canForward
                    self?.model.rememberURL(newURL)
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

        // Recover automatically if visionOS terminated the hidden WebContent process while suspended.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            Task { @MainActor in
                model.debugLog("WKWebView WebContent process terminated — reloading Spotify")
                webView.reload()
            }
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
