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
        static let isMiniPlayer = "VisionSpotify.isMiniPlayer"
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
    @Published var isMiniPlayer: Bool = UserDefaults.standard.bool(forKey: DefaultsKey.isMiniPlayer) {
        didSet {
            UserDefaults.standard.set(isMiniPlayer, forKey: DefaultsKey.isMiniPlayer)
        }
    }
    @Published var isCoverflowMode = false
    @Published var isKaraokeMode = false
    @Published var isLyricsMode = false
    @Published var activeTab: SpotifyTab = .home
    @Published var playback = SpotifyPlaybackState()
    @Published var cachedCoverflowItems: [CoverflowItem] = []
    /// True while waking/reconnecting Spotify to fulfill a Play tap (shows spinner on Play button).
    @Published private(set) var isStartingPlayback = false
    /// Tracks whether the main `ContentView` window is mounted so detached windows can adopt `WKWebView` if closed.
    @Published var isMainWindowMounted = false
    /// Tracks whether the detached Floating Lyrics window is open.
    @Published var isFloatingLyricsOpen = false
    /// Incremented on wake and on exiting ImmersiveSpace to force visionOS to rebuild `.glassBackgroundEffect`
    /// surfaces cleanly on `.windowStyle(.plain)` Mini Player windows (never touches WKWebView).
    @Published private(set) var glassRefreshGeneration: Int = 0
    /// Weak reference to the main `ContentView` scene so `applyWindowGeometry` never resizes detached windows.
    weak var mainWindowScene: UIWindowScene?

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
    /// Contexts that have completed a full scroll-and-collect pass this session.
    private var ringCollectedPaths: Set<String> = []
    /// Target path explicitly chosen by the user while Immersive mode is open.
    private var activeImmersiveTargetPath: String?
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
        let shouldResume = isPlaying
        if immersiveLiveAudio {
            stopImmersiveLiveAudioPreservingPlayback()
        } else {
            Task { @MainActor in
                let started = await AudioReactor.shared.start()
                self.immersiveLiveAudio = started
                self.appliedAudioCategory = started ? .playAndRecord : .playback
                self.isAudioSessionActive = true
                if !started {
                    self.applyAudioSpatialMode(force: true)
                }
                // Changing AVAudioSession category (.playback -> .playAndRecord) causes WebKit to pause
                // HTML5 audio; automatically resume playback if music was playing before the toggle.
                if shouldResume {
                    self.resumeAfterAudioSessionChange()
                }
            }
        }
    }

    func stopImmersiveLiveAudioPreservingPlayback() {
        let shouldResume = isPlaying
        AudioReactor.shared.stop()
        immersiveLiveAudio = false
        appliedAudioCategory = .playback
        isAudioSessionActive = true
        applyAudioSpatialMode(force: true)
        if shouldResume {
            resumeAfterAudioSessionChange()
        }
    }

    private func resumeAfterAudioSessionChange() {
        Task { @MainActor [weak self] in
            for delayMs in [250, 750] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard let self else { return }
                if !self.isPlaying {
                    self.mediaBridge.play()
                }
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
                self.userRequestedPauseAt = Date()
                self.mediaBridge.pause()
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
        return SpectrumRingsVisualizer.Mode(rawValue: raw) ?? .auto
    }() {
        didSet { UserDefaults.standard.set(immersiveVisualizerMode.rawValue, forKey: DefaultsKey.immersiveVizMode) }
    }

    private var lastResumeCheck: Date = .distantPast
    private var backgroundedAt: Date?
    private var wasPlayingBeforeInterruption = false
    private var needsWakeRecoveryWhenOnline = false
    private var pendingAutoPlayDeadline: Date?
    private var lastAutoReloadForPlay: Date = .distantPast
    private var startingPlaybackTimeoutTask: Task<Void, Never>?
    private var wakeVerifyTask: Task<Void, Never>?
    private var transitionResumeTask: Task<Void, Never>?
    private var lastImmersiveTransitionAt: Date = .distantPast
    private var userRequestedPauseAt: Date = .distantPast
    private var isAudioSessionActive = false
    private var appliedAudioCategory: AVAudioSession.Category?
    private var appliedSpatialMode: AudioSpatialMode?
    private var notificationTokens: [NSObjectProtocol] = []

    /// Configures and activates the shared playback `AVAudioSession` idempotently.
    /// Avoids redundant `setCategory`/`setActive(true)` calls while Spotify audio is already playing
    /// (which on visionOS can cause WebKit's HTML5 audio element to momentarily pause), while preserving
    /// `.playAndRecord` whenever `AudioReactor` Live Mic FFT is active.
    func configureAudioSession(force: Bool = false) {
        let desiredCategory: AVAudioSession.Category = AudioReactor.shared.isActiveSession ? .playAndRecord : .playback
        if !force && isAudioSessionActive && appliedAudioCategory == desiredCategory {
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            if !AudioReactor.shared.isActiveSession {
                try session.setCategory(.playback, mode: .default, options: [])
            }
            try session.setActive(true)
            appliedAudioCategory = desiredCategory
            isAudioSessionActive = true
        } catch {
            debugLog("Failed to configure AVAudioSession: \(error.localizedDescription)")
        }
    }

    /// Preserves uninterrupted playback across `WindowGroup <-> ImmersiveSpace` transitions on visionOS.
    /// Captures whether Spotify was playing before the transition and gently resumes WebKit audio if
    /// the OS scene transition paused it (without re-poking `AVAudioSession` or overriding a user Pause tap).
    func preservePlaybackAcrossTransition(wasPlaying: Bool) {
        lastImmersiveTransitionAt = Date()
        transitionResumeTask?.cancel()
        transitionResumeTask = nil
        guard wasPlaying else { return }
        transitionResumeTask = Task { @MainActor [weak self] in
            for delayMs in [180, 520, 1100] {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self else { return }
                // Respect explicit user pause taps during the transition window.
                if Date().timeIntervalSince(self.userRequestedPauseAt) < 3.0 {
                    return
                }
                if !self.isPlaying {
                    self.mediaBridge.play()
                }
            }
        }
    }

    func handleAppDidEnterBackground() {
        backgroundedAt = Date()
    }

    /// Called when the app or any window returns to `.active` after visionOS sleep/backgrounding.
    /// Repairs audio session, rescues stuck immersive/mini-player geometry, and verifies Spotify WebView liveness.
    func handleAppBecameActive() {
        guard Date().timeIntervalSince(lastResumeCheck) > 1.5 else { return }
        lastResumeCheck = Date()

        let sleepDuration = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil

        // Switching between Mini Player and ImmersiveSpace triggers scene activation notifications;
        // skip poking AVAudioSession or running full wake probes during a fresh Immersive transition
        // so WebKit HTML5 playback never stutters or pauses.
        if Date().timeIntervalSince(lastImmersiveTransitionAt) < 3.0 && sleepDuration < 5.0 {
            return
        }

        // 1. Restore window visibility, immersive flag, and geometry IMMEDIATELY on frame 0 (0 ms delay!)
        //    so returning from OS sleep snaps the window back instantaneously.
        reconcileImmersiveStateOnWake()
        reconcileMainWindowVisibilityAndGeometry(force: false, refreshGlass: sleepDuration > 3.0)

        // 2. Defer AVAudioSession XPC negotiation & WebView health probe slightly so the first visible
        //    wake frame renders immediately without blocking on mediaserverd.
        wakeVerifyTask?.cancel()
        wakeVerifyTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, let self else { return }

            if sleepDuration > 5.0 {
                self.configureAudioSession(force: true)
                self.applyAudioSpatialMode(force: true)
            }

            if self.isOffline {
                self.needsWakeRecoveryWhenOnline = true
                self.debugLog("Wake check: offline, deferring Spotify recovery until Wi-Fi reconnects")
                return
            }

            self.probeWebViewHealthOnWake(sleepDuration: sleepDuration)
        }
    }

    private func reconcileImmersiveStateOnWake() {
        guard isImmersiveOpen else { return }
        let hasActiveImmersiveScene = UIApplication.shared.connectedScenes.contains { scene in
            scene.session.role.rawValue.localizedCaseInsensitiveContains("immersive")
                && (scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive)
        }
        if !hasActiveImmersiveScene {
            debugLog("Wake check: ImmersiveSpace was dismissed during sleep — restoring main window")
            isImmersiveOpen = false
            bringMainWindowToFront()
        }
    }

    /// Ensures the main window is visible and matches `isMiniPlayer` geometry if visionOS reset/corrupted it on wake,
    /// without nudging windows whose size is already close to expected.
    func reconcileMainWindowVisibilityAndGeometry(force: Bool = false, refreshGlass: Bool = false) {
        if refreshGlass {
            glassRefreshGeneration &+= 1
        }
        guard let scene = mainWindowScene ?? webView?.window?.windowScene else { return }
        for window in scene.windows {
            if window.isHidden { window.isHidden = false }
            if window.alpha < 0.99 { window.alpha = 1.0 }
            window.rootViewController?.view.setNeedsLayout()
        }
        let current = scene.coordinateSpace.bounds.size
        let drifted: Bool
        if isMiniPlayer {
            let target = isKaraokeMode ? Self.karaokeWindowSize : Self.miniPlayerWindowSize
            drifted = abs(current.width - target.width) > 48 || abs(current.height - target.height) > 48
        } else {
            // Only rescue Full Player if visionOS collapsed it below its minimum usable size (e.g. stuck at Mini Player size);
            // preserve any custom size the user deliberately chose.
            drifted = current.width < Self.fullWindowMinSize.width - 20 || current.height < Self.fullWindowMinSize.height - 20
        }
        if force || drifted {
            applyWindowGeometry(miniPlayer: isMiniPlayer, karaoke: isMiniPlayer && isKaraokeMode)
        }
    }

    private func probeWebViewHealthOnWake(sleepDuration: TimeInterval) {
        guard let webView else { return }
        let js = """
        (function() {
            const btn = document.querySelector('button[data-testid="control-button-playpause"]');
            const bodyText = (document.body && document.body.textContent) ? document.body.textContent.trim() : '';
            const hasError = /something went wrong|couldn't load|reload page|no internet connection/i.test(bodyText)
                && !btn;
            return {
                bridge: Boolean(window.__visionSpotifyMediaBridgeInstalled),
                ready: document.readyState || '',
                hasBtn: Boolean(btn),
                btnEnabled: Boolean(btn && !btn.disabled && btn.getAttribute('aria-disabled') !== 'true'),
                hasError: Boolean(hasError),
                textLen: bodyText.length
            };
        })();
        """
        webView.evaluateJavaScript(js) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                let info = result as? [String: Any]
                let bridge = (info?["bridge"] as? Bool) ?? false
                let hasBtn = (info?["hasBtn"] as? Bool) ?? false
                let btnEnabled = (info?["btnEnabled"] as? Bool) ?? false
                let hasError = (info?["hasError"] as? Bool) ?? false
                let textLen = (info?["textLen"] as? Int) ?? 0

                let longSleepStale = sleepDuration > 900 && !self.isPlaying && !btnEnabled
                if error != nil || !bridge || !hasBtn || hasError || textLen < 40 || longSleepStale {
                    self.debugLog("Wake check: WebView stale/unresponsive (err=\(error != nil), bridge=\(bridge), hasBtn=\(hasBtn), errScreen=\(hasError), sleep=\(Int(sleepDuration))s) — reloading Spotify")
                    self.didClaimPlayback = false
                    webView.reload()
                } else if !self.isPlaying {
                    // Re-claim Connect device silently on resume in case Spotify transferred or dropped this browser.
                    self.mediaBridge.claimPlayback()
                }
            }
        }
    }

    private func beginStartingPlaybackFeedback() {
        isStartingPlayback = true
        startingPlaybackTimeoutTask?.cancel()
        startingPlaybackTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self else { return }
            self.isStartingPlayback = false
        }
    }

    private func clearPendingAutoPlay() {
        pendingAutoPlayDeadline = nil
        isStartingPlayback = false
        startingPlaybackTimeoutTask?.cancel()
        startingPlaybackTimeoutTask = nil
    }

    private func triggerPlayRecoveryReload(reason: String) {
        guard !isOffline, playback.isLoggedIn, let webView else {
            clearPendingAutoPlay()
            return
        }
        guard Date().timeIntervalSince(lastAutoReloadForPlay) > 20 else {
            debugLog("Play recovery skipped (cooldown active, reason=\(reason))")
            clearPendingAutoPlay()
            return
        }
        lastAutoReloadForPlay = Date()
        pendingAutoPlayDeadline = Date().addingTimeInterval(20)
        didClaimPlayback = false
        beginStartingPlaybackFeedback()
        debugLog("Play recovery (\(reason)): reloading Spotify and queuing auto-play")
        webView.reload()
    }

    func fulfillPendingAutoPlayIfReady(state: SpotifyPlaybackState) {
        guard let deadline = pendingAutoPlayDeadline else { return }
        if Date() > deadline {
            clearPendingAutoPlay()
            return
        }
        guard state.isLoggedIn, state.isPlayerReady, !state.isPlaying else { return }
        // Consume once so we don't fire duplicate play attempts.
        pendingAutoPlayDeadline = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !self.isPlaying else { return }
            self.configureAudioSession()
            self.mediaBridge.play()
        }
    }

    /// Forces the main window (and any open detached windows) back to visible & freshly composited
    /// after exiting `ImmersiveSpace` or waking from visionOS sleep.
    func bringMainWindowToFront() {
        glassRefreshGeneration &+= 1
        let windowScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in windowScenes {
            for window in scene.windows {
                window.isHidden = false
                window.alpha = 1.0
                window.rootViewController?.view.setNeedsLayout()
                window.rootViewController?.view.layoutIfNeeded()
                window.rootViewController?.view.setNeedsDisplay()
            }
        }
        if let scene = mainWindowScene ?? webView?.window?.windowScene {
            UIApplication.shared.requestSceneSessionActivation(scene.session, userActivity: nil, options: nil, errorHandler: nil)
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self else { return }
            self.reconcileMainWindowVisibilityAndGeometry(force: false, refreshGlass: false)
        }
    }

    func toggleImmersive(open: OpenImmersiveSpaceAction, dismiss: DismissImmersiveSpaceAction) {
        let wasPlaying = isPlaying
        lastImmersiveTransitionAt = Date()
        Task { @MainActor in
            if isImmersiveOpen {
                debugLog("Dismissing immersive space")
                isImmersiveOpen = false
                bringMainWindowToFront()
                await dismiss()
                bringMainWindowToFront()
                preservePlaybackAcrossTransition(wasPlaying: wasPlaying)
            } else {
                let result = await open(id: Self.immersiveSpaceID)
                debugLog("openImmersiveSpace result: \(String(describing: result))")
                preservePlaybackAcrossTransition(wasPlaying: wasPlaying)
            }
        }
    }

    /// Diagnostics readable over Web Inspector as `window.__visionLog` (device syslog drops NSLog).
    func debugLog(_ message: String) {
        NSLog("[VisionSpotify] %@", message)
        let line = "\(Date().formatted(date: .omitted, time: .standard)) \(message)"
        guard let data = try? JSONEncoder().encode(line), let json = String(data: data, encoding: .utf8) else { return }
        webView?.evaluateJavaScript("(function(){const l=(window.__visionLog=window.__visionLog||[]);l.push(\(json));if(l.length>200)l.splice(0,l.length-200);})();", completionHandler: nil)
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

    private var ownedWebView: WKWebView?
    private var webCoordinator: SpotifyWebViewCoordinator?
    var webView: WKWebView? { ownedWebView }
    let mediaBridge = SpotifyMediaBridge()

    /// Creates and retains the single shared `WKWebView` for the entire app lifetime so SwiftUI
    /// window/scene rebuilds on wake or closing the main window while detached Mini Player is open
    /// never tear down Spotify or interrupt playback.
    func ensureWebView() -> WKWebView {
        if let existing = ownedWebView {
            return existing
        }
        let coordinator = SpotifyWebViewCoordinator(model: self)
        self.webCoordinator = coordinator

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let userScript = WKUserScript(
            source: SpotifyWebView.makeLiquidGlassInjectorScript(
                glassEnabled: isGlassMode,
                lyricsEnabled: isLyricsMode,
                framelessEnabled: isFrameless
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
        config.userContentController.add(coordinator, name: SpotifyMediaBridge.messageHandlerName)

        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        prefs.preferredContentMode = .desktop
        config.defaultWebpagePreferences = prefs

        let webView = WKWebView(frame: CGRect(origin: .zero, size: Self.fullWindowSize), configuration: config)
        webView.customUserAgent = SpotifyWebViewModel.desktopUserAgent
        webView.isInspectable = true
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.pageZoom = CGFloat(pageZoom)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.bounces = false
        webView.scrollView.alwaysBounceVertical = false
        webView.scrollView.alwaysBounceHorizontal = false
        webView.scrollView.showsHorizontalScrollIndicator = false

        coordinator.observeTitle(of: webView)
        self.ownedWebView = webView
        self.mediaBridge.attach(to: webView)
        webView.load(URLRequest(url: initialURL))
        return webView
    }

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
           var stored = try? JSONDecoder().decode(CoverflowLibrary.self, from: data) {
            stored.upgradeStoredArtworkURLs()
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
            // Clear playback-starting spinner as soon as Spotify confirms playback began.
            if state.isPlaying && (self.isStartingPlayback || self.pendingAutoPlayDeadline != nil) {
                self.clearPendingAutoPlay()
            }
            // Once per launch, as soon as the signed-in page is up: play here, not on another device.
            if !self.didClaimPlayback, state.isLoggedIn, !state.pagePath.isEmpty {
                self.didClaimPlayback = true
                self.mediaBridge.claimPlayback()
            }
            // Fulfill queued auto-play if the user tapped Play during startup or post-sleep reload.
            self.fulfillPendingAutoPlayIfReady(state: state)
        }

        mediaBridge.onPlayRecoveryNeeded = { [weak self] reason in
            self?.triggerPlayRecoveryReload(reason: reason)
        }

        mediaBridge.onRemotePlayRequested = { [weak self] desired in
            guard let self else { return }
            switch desired {
            case true?:
                self.requestPlay()
            case false?:
                self.userRequestedPauseAt = Date()
                self.clearPendingAutoPlay()
                self.mediaBridge.pause()
            case nil:
                self.togglePlayPause()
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
                let cameBackOnline = self.isOffline && !offline
                self.isOffline = offline
                if cameBackOnline && (self.needsWakeRecoveryWhenOnline || self.pendingAutoPlayDeadline != nil) {
                    self.needsWakeRecoveryWhenOnline = false
                    self.debugLog("Network reconnected — running deferred wake recovery")
                    self.probeWebViewHealthOnWake(sleepDuration: 0)
                }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.local.visionspotify.network"))

        configureAudioSession()
        applyAudioSpatialMode()
        registerLifecycleObservers()
    }

    private func registerLifecycleObservers() {
        let nc = NotificationCenter.default

        notificationTokens.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppBecameActive()
            }
        })

        notificationTokens.append(nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppDidEnterBackground()
            }
        })

        notificationTokens.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor in
                guard let self, let rawType,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                switch type {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.isAudioSessionActive = false
                case .ended:
                    self.configureAudioSession(force: true)
                    self.applyAudioSpatialMode(force: true)
                    let options = rawOptions.map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
                    let duringImmersiveTransition = Date().timeIntervalSince(self.lastImmersiveTransitionAt) < 4.0
                    if (options.contains(.shouldResume) || duringImmersiveTransition)
                        && self.wasPlayingBeforeInterruption
                        && Date().timeIntervalSince(self.userRequestedPauseAt) > 3.0 {
                        self.wasPlayingBeforeInterruption = false
                        self.requestPlay()
                    }
                @unknown default:
                    break
                }
            }
        })

        notificationTokens.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.debugLog("AVAudioSession media services reset — reconfiguring audio")
                self.isAudioSessionActive = false
                self.appliedAudioCategory = nil
                self.appliedSpatialMode = nil
                self.configureAudioSession(force: true)
                self.applyAudioSpatialMode(force: true)
            }
        })
    }

    deinit {
        pathMonitor.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func setAudioSpatialMode(_ mode: AudioSpatialMode) {
        audioSpatialMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.audioSpatialMode)
        applyAudioSpatialMode(force: true)
    }

    func applyAudioSpatialMode(force: Bool = false) {
        if !force && appliedSpatialMode == audioSpatialMode {
            return
        }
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
                let sceneId = mainWindowScene?.session.persistentIdentifier
                    ?? webView?.window?.windowScene?.session.persistentIdentifier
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
            appliedSpatialMode = audioSpatialMode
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
            // Only auto-enter full-window Lyrics if the user clicked Lyrics inside the visible Spotify Web page;
            // never hijack the main window when Immersive, Karaoke, or Floating Lyrics navigates the hidden page.
            if showSpotifyWeb && !isMiniPlayer && !isImmersiveOpen && !isFloatingLyricsOpen && !isLyricsMode {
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

    private var lastScrapedCoverflow: [CoverflowItem] = []

    private func ingestCoverflow(_ scraped: [CoverflowItem]) {
        guard !scraped.isEmpty, scraped != lastScrapedCoverflow else { return }
        lastScrapedCoverflow = scraped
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
        if isMiniPlayer {
            isMiniPlayer = false
            isKaraokeMode = false
            applyWindowGeometry(miniPlayer: false, karaoke: false)
        }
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
        configureAudioSession()
        if isImmersiveOpen {
            activeImmersiveTargetPath = path
            ringCollectRequested = path
            ringCollectedPaths.remove(path)
            playback.isCollectingTracks = true
        }
        mediaBridge.playContext(path: path, shuffle: shuffle, collectTracks: isImmersiveOpen)
    }

    func playArtistTrack(_ track: SpotifyTrack) {
        guard let href = activeArtistHref else { return }
        configureAudioSession()
        mediaBridge.playTrack(path: href, rowIndex: track.rowIndex, title: track.title)
    }

    func toggleRowLike(_ track: SpotifyTrack) {
        mediaBridge.toggleRowLike(rowIndex: track.rowIndex)
    }

    func refreshQueue() {
        mediaBridge.openQueue()
    }

    func playQueueTrack(_ track: SpotifyTrack) {
        configureAudioSession()
        mediaBridge.playQueueTrack(rowIndex: track.rowIndex, title: track.title)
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
        configureAudioSession()
        mediaBridge.playSearchTrack(rowIndex: track.rowIndex, title: track.title)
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
        configureAudioSession()
        if isImmersiveOpen {
            activeImmersiveTargetPath = item.href
            ringCollectRequested = item.href
            ringCollectedPaths.remove(item.href)
            playback.isCollectingTracks = true
        }
        mediaBridge.playContext(path: item.href, shuffle: shuffle, collectTracks: isImmersiveOpen)
    }

    func playTrack(_ track: SpotifyTrack) {
        guard let detail = libraryDetail else { return }
        configureAudioSession()
        mediaBridge.playTrack(path: detail.href, rowIndex: track.rowIndex, title: track.title)
    }

    /// Plays a song from the immersive ring's playlist/album.
    func playRingTrack(_ track: SpotifyTrack) {
        guard let context = ringContext else { return }
        configureAudioSession()
        mediaBridge.playTrack(path: context.path, rowIndex: track.rowIndex, title: track.title)
    }

    /// The ring shows the playlist/album the current song plays from. Its tracklist is read when the
    /// hidden page shows that route; while immersive (page hidden) the page is sent there to collect
    /// ALL virtualized tracks (not just the initial 5–8 visible rows).
    private func updateRingContext(from state: SpotifyPlaybackState) {
        let path = state.contextPath
        guard !path.isEmpty else { return }

        let availableTracks: [SpotifyTrack]
        if state.pagePath == path, !state.tracks.isEmpty {
            availableTracks = state.tracks
        } else if let cached = cachedDetailTracks[path], !cached.isEmpty {
            availableTracks = cached
        } else {
            availableTracks = []
        }

        if !availableTracks.isEmpty {
            let pageHeroArt = (state.pagePath == path && !state.pageArtworkURL.isEmpty) ? state.pageArtworkURL : ""
            let contextArtwork = cachedCoverflowItems.first { $0.href == path }?.artworkURL ?? ""
            let bestFallback = !pageHeroArt.isEmpty ? pageHeroArt : (!contextArtwork.isEmpty ? contextArtwork : state.artworkURL)
            let context = RingContext(
                path: path,
                tracks: availableTracks,
                fallbackArtworkURL: SpotifyMediaBridge.upgradeArtworkURL(bestFallback)
            )
            if context != ringContext { ringContext = context }

            if ringCollectRequested == path && state.pagePath == path && !state.isCollectingTracks {
                ringCollectedPaths.insert(path)
                if activeImmersiveTargetPath == path { activeImmersiveTargetPath = nil }
            }
        }

        // Always trigger one full scroll-and-collect pass for any new album/playlist in Immersive mode,
        // even when `state.pagePath == path` already shows the first 5–8 rows!
        if isImmersiveOpen,
           !ringCollectedPaths.contains(path),
           ringCollectRequested != path,
           !state.isCollectingTracks {
            let shouldCollect = !state.contextIsGuess
                || ringContext == nil
                || state.pagePath == path
                || activeImmersiveTargetPath == path
                || (ringContext?.path.hasPrefix("/album/") == true && path.hasPrefix("/album/"))
            if shouldCollect {
                ringCollectRequested = path
                playback.isCollectingTracks = true
                debugLog("Collecting full ring tracks for \(path)")
                mediaBridge.openAndCollectTracks(path: path)
                return
            }
        }

        // Re-open /lyrics only after full tracklist collection has completed for the active ring context.
        if isImmersiveOpen, immersiveShowsLyrics, !state.isCollectingTracks,
           (ringCollectedPaths.contains(path) || ringContext?.path == path),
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
        configureAudioSession()
        if isPlaying {
            userRequestedPauseAt = Date()
            transitionResumeTask?.cancel()
            transitionResumeTask = nil
            clearPendingAutoPlay()
            mediaBridge.pause()
            return
        }
        requestPlay()
    }

    func requestPlay() {
        configureAudioSession()
        if isOffline {
            clearPendingAutoPlay()
            return
        }
        beginStartingPlaybackFeedback()
        _ = ensureWebView()
        if isLoading || !playback.isPlayerReady {
            pendingAutoPlayDeadline = Date().addingTimeInterval(20)
            if !isLoading && !playback.isPlayerReady && playback.isLoggedIn {
                triggerPlayRecoveryReload(reason: "not-ready-on-play")
            }
            return
        }
        mediaBridge.play()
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

        // Only resize the main ContentView scene — never accidentally resize a detached floating window.
        let scene = mainWindowScene
            ?? (isMainWindowMounted ? webView?.window?.windowScene : nil)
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
                self.ringCollectedPaths.removeAll()
                self.activeImmersiveTargetPath = nil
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

    func handleWebContentProcessTerminated(_ webView: WKWebView) {
        debugLog("WKWebView WebContent process terminated — reloading Spotify")
        didClaimPlayback = false
        playback.isPlaying = false
        playback.isPlayerReady = false
        webView.reload()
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

final class WebViewHostContainer: UIView {
    weak var model: SpotifyWebViewModel?
    var isPrimaryHost: Bool = true

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let model else { return }
        if isPrimaryHost, let scene = window?.windowScene {
            model.mainWindowScene = scene
            if model.isMiniPlayer {
                Task { @MainActor in
                    model.reconcileMainWindowVisibilityAndGeometry(force: false)
                }
            }
        }
        attachSharedWebViewIfOwner()
    }

    func attachSharedWebViewIfOwner() {
        guard let model else { return }
        guard isPrimaryHost || !model.isMainWindowMounted else { return }
        let webView = model.ensureWebView()
        if webView.superview !== self {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(webView)
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                webView.topAnchor.constraint(equalTo: topAnchor),
                webView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
    }
}

struct SpotifyWebView: UIViewRepresentable {
    @ObservedObject var model: SpotifyWebViewModel
    var isPrimaryHost: Bool = true

    static func makeLiquidGlassInjectorScript(glassEnabled: Bool, lyricsEnabled: Bool, framelessEnabled: Bool) -> String {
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

    func makeUIView(context: Context) -> WebViewHostContainer {
        let container = WebViewHostContainer(frame: .zero)
        container.backgroundColor = .clear
        container.isOpaque = false
        container.model = model
        container.isPrimaryHost = isPrimaryHost
        container.attachSharedWebViewIfOwner()
        return container
    }

    func updateUIView(_ uiView: WebViewHostContainer, context: Context) {
        uiView.model = model
        uiView.isPrimaryHost = isPrimaryHost
        uiView.attachSharedWebViewIfOwner()
    }
}

final class SpotifyWebViewCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    private weak var model: SpotifyWebViewModel?
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?

    init(model: SpotifyWebViewModel) {
        self.model = model
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == SpotifyMediaBridge.messageHandlerName else { return }
        let body = message.body
        Task { @MainActor in
            model?.mediaBridge.handleScriptMessage(body)
        }
    }

    func observeTitle(of webView: WKWebView) {
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] view, _ in
            let newTitle = view.title
            Task { @MainActor in
                self?.model?.updateNowPlaying(from: newTitle)
            }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            let newURL = view.url
            let canBack = view.canGoBack
            let canForward = view.canGoForward
            Task { @MainActor in
                self?.model?.canGoBack = canBack
                self?.model?.canGoForward = canForward
                self?.model?.rememberURL(newURL)
            }
        }
    }

    private func syncState(_ webView: WKWebView, saveURL: Bool = false) {
        let currentTitle = webView.title
        let currentURL = webView.url
        let canBack = webView.canGoBack
        let canForward = webView.canGoForward
        let loading = webView.isLoading
        Task { @MainActor in
            guard let model else { return }
            model.canGoBack = canBack
            model.canGoForward = canForward
            model.isLoading = loading
            model.updateNowPlaying(from: currentTitle)
            model.applyVisualModes()
            if saveURL {
                model.rememberURL(currentURL)
            }
            if !loading {
                model.fulfillPendingAutoPlayIfReady(state: model.playback)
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
            model?.handleWebContentProcessTerminated(webView)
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
