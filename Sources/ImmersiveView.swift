import ARKit
import RealityKit
import SwiftUI
import UIKit

/// Progressive immersive listening room: a 3D ring of the current playlist/album's songs around you,
/// a levitating 3D vinyl Now Playing stage with floating spatial lyrics, a palette-synced floor glow,
/// a 2-sphere zero-hitch sky crossfade, and a palette-synced particle visualizer.
struct ImmersiveView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var scene = ImmersiveScene()
    @State private var updateSubscription: EventSubscription?
    @State private var headTrackingSession: ARKitSession?
    @State private var headPoseTask: Task<Void, Never>?
    @State private var ringDragStart: Float?
    /// What the current drag on a ring card is doing; decided by its first few centimetres of travel.
    @State private var dragMode: DragMode = .undecided
    @State private var dragStartHand: SIMD3<Float>?

    private enum DragMode { case undecided, spin, grab, movePanel }

    private static let ringItemLimit = 60

    var body: some View {
        RealityView { content, attachments in
            content.add(scene.root)
            if let panel = attachments.entity(for: "controls") {
                scene.attachPanel(panel)
            }
            if let profiler = attachments.entity(for: "profiler") {
                scene.attachBesidePanel(profiler)
            }
            if let lyrics = attachments.entity(for: "lyrics") {
                scene.attachStageLyrics(lyrics)
            }
            if let stageTitle = attachments.entity(for: "stageTitle") {
                scene.attachStageTitle(stageTitle)
            }
            updateSubscription = content.subscribe(to: SceneEvents.Update.self) { event in
                MainActor.assumeIsolated {
                    scene.tick(deltaTime: Float(event.deltaTime), isPlaying: model.isPlaying)
                }
            }
        } update: { _, attachments in
            if let profiler = attachments.entity(for: "profiler"), profiler.parent == nil {
                scene.attachBesidePanel(profiler)
            }
            if let lyrics = attachments.entity(for: "lyrics"), lyrics.parent == nil {
                scene.attachStageLyrics(lyrics)
            }
            if let stageTitle = attachments.entity(for: "stageTitle"), stageTitle.parent == nil {
                scene.attachStageTitle(stageTitle)
            }
            scene.setVisible(
                ring: model.immersiveShowsRing,
                stage: model.immersiveShowsStage,
                visualizer: model.immersiveShowsVisualizer,
                lyrics: model.immersiveShowsLyrics,
                visualizerMode: model.immersiveVisualizerMode
            )
        } attachments: {
            Attachment(id: "controls") {
                ImmersiveControls(model: model) {
                    let wasPlaying = model.isPlaying
                    Task { @MainActor in
                        // Restore main window content & Liquid Glass BEFORE dismissing ImmersiveSpace
                        // so Mini Player is already rendered and visible the moment the space closes,
                        // and preserve uninterrupted playback across the visionOS scene transition.
                        model.preservePlaybackAcrossTransition(wasPlaying: wasPlaying)
                        model.isImmersiveOpen = false
                        model.bringMainWindowToFront()
                        await dismissImmersiveSpace()
                        model.bringMainWindowToFront()
                    }
                }
            }
            Attachment(id: "profiler") {
                if model.immersiveShowsProfiler {
                    PerfOverlay()
                }
            }
            Attachment(id: "lyrics") {
                ImmersiveLyricsView(
                    hasLyrics: model.playback.hasLyrics,
                    lines: model.playback.lyricsLines,
                    activeIndex: model.playback.activeLyricIndex,
                    onSeek: { model.seekToLyric(index: $0) }
                )
                .equatable()
            }
            Attachment(id: "stageTitle") {
                ImmersiveStageTitleView(
                    title: model.playback.title,
                    album: model.playback.album,
                    artist: model.playback.artist
                )
                .equatable()
            }
        }
        .gesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    guard let key = scene.ringKey(for: value.entity) else { return }
                    if scene.isFocused(key: key) {
                        model.togglePlayPause()
                    } else {
                        // Optimistic focus on frame 1: immediately glide ring & animate card/stage before Spotify responds.
                        scene.selectCard(key: key)
                        playRingKey(key)
                    }
                }
        )
        .gesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    let hand = value.convert(value.location3D, from: .local, to: .scene)
                    if dragMode == .undecided && scene.isPanelGrabber(value.entity) {
                        dragMode = .movePanel
                        scene.beginPanelMove(hand: hand)
                    }
                    if dragMode == .undecided {
                        guard scene.isRingEntity(value.entity) else { return }
                        let start = dragStartHand ?? hand
                        dragStartHand = start
                        let delta = hand - start
                        guard simd_length(delta) > 0.03 else { return }
                        // Lifting upward toward the stage grabs the song to play; sideways spins the ring.
                        let upward = delta.y
                        let horizontal = simd_length(SIMD2(delta.x, delta.z))
                        if upward > 0.025 && upward > horizontal * 1.1 {
                            dragMode = .grab
                            scene.beginLift(value.entity, hand: start)
                        } else {
                            dragMode = .spin
                        }
                    }
                    switch dragMode {
                    case .grab:
                        scene.moveLift(hand: hand)
                    case .movePanel:
                        scene.movePanel(hand: hand)
                    case .spin:
                        let start = ringDragStart ?? scene.ringAngle
                        ringDragStart = start
                        // Gentle, and the ring turns opposite to the hand: ~1 card per 50 cm of hand travel.
                        scene.ringAngle = start - Float(value.translation3D.x) * 0.0009
                    case .undecided:
                        break
                    }
                }
                .onEnded { value in
                    if dragMode == .grab {
                        if let key = scene.endLift() {
                            playRingKey(key)
                        }
                    } else if dragMode == .spin, let start = ringDragStart {
                        // Add smooth flick inertia from predicted end translation, then snap cleanly to a card.
                        let predictedX = Float(value.predictedEndTranslation3D.x)
                        let currentX = Float(value.translation3D.x)
                        let flickDelta = (predictedX - currentX) * 0.35
                        let targetAngle = start - (currentX + flickDelta) * 0.0009
                        scene.snapRing(near: targetAngle)
                    }
                    dragMode = .undecided
                    dragStartHand = nil
                    ringDragStart = nil
                }
        )
        .onAppear {
            scene.log = { [weak model] message in model?.debugLog(message) }
            model.debugLog("Immersive space appeared; \(scene.visualizerStatus)")
            model.isImmersiveOpen = true
            PerfMonitor.shared.reset()
            PerfMonitor.shared.isExportEnabled = model.immersiveShowsProfiler
            if model.immersiveShowsProfiler {
                PerfMonitor.shared.startMainThreadWatchdog()
            }
            scene.updateRing(entries: currentRingEntries())
            scene.focusSong(title: model.playback.title)
            scene.updateArtwork(model.artworkImage)
            model.ensureImmersiveLyricsLoaded()
        }
        .onDisappear {
            let wasPlaying = model.isPlaying
            model.isImmersiveOpen = false
            if model.immersiveLiveAudio {
                model.stopImmersiveLiveAudioPreservingPlayback()
            } else {
                model.preservePlaybackAcrossTransition(wasPlaying: wasPlaying)
            }
            model.bringMainWindowToFront()
            headPoseTask?.cancel()
            headPoseTask = nil
            headTrackingSession?.stop()
            headTrackingSession = nil
            PerfMonitor.shared.isExportEnabled = false
            PerfMonitor.shared.stopMainThreadWatchdog()
            updateSubscription?.cancel()
            updateSubscription = nil
        }
        .onChange(of: model.immersiveShowsProfiler) { _, enabled in
            PerfMonitor.shared.isExportEnabled = enabled
            if enabled {
                PerfMonitor.shared.startMainThreadWatchdog()
            } else {
                PerfMonitor.shared.stopMainThreadWatchdog()
            }
        }
        .onChange(of: model.ringContext) { _, _ in
            if model.immersiveRingMode == .tracks {
                scene.updateRing(entries: currentRingEntries())
            }
        }
        .onChange(of: model.immersiveRingMode) { _, _ in
            scene.updateRing(entries: currentRingEntries())
        }
        .onChange(of: model.cachedCoverflowItems) { _, _ in
            if model.immersiveRingMode == .playlists {
                scene.updateRing(entries: currentRingEntries())
            }
        }
        .onChange(of: model.playback.title) { _, title in
            if model.immersiveRingMode == .tracks {
                scene.focusSong(title: title)
            }
            model.ensureImmersiveLyricsLoaded()
        }
        .onChange(of: model.artworkImage) { _, image in
            scene.updateArtwork(image)
        }
        .onImmersionChange { _, context in
            // The Digital Crown amount (0…1) fades the artwork environment in linearly.
            scene.setImmersionAmount(context.amount ?? 1)
        }
        .task {
            await startHeadTracking()
        }
    }

    /// Runs world tracking off the main thread (30 Hz detached poller -> zero main-thread ARKit IPC!)
    /// to anchor layout at eye level and feed live gaze pose into the Metal GPU frustum & comfort culler.
    private func startHeadTracking() async {
        let session = ARKitSession()
        let provider = WorldTrackingProvider()
        headTrackingSession = session
        do {
            try await session.run([provider])
        } catch {
            model.debugLog("World tracking unavailable: \(error)")
            return
        }
        guard !Task.isCancelled else {
            session.stop()
            return
        }
        let poseSink = scene.headPoseSink
        let sceneRef = scene
        headPoseTask?.cancel()
        headPoseTask = Task.detached(priority: .userInitiated) { [weak model] in
            var anchoredEye = false
            while !Task.isCancelled {
                if provider.state == .running,
                   let device = provider.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                    let t = device.originFromAnchorTransform
                    let pos = SIMD3<Float>(t.columns.3.x, t.columns.3.y, t.columns.3.z)
                    let rawFwd = SIMD3<Float>(-t.columns.2.x, -t.columns.2.y, -t.columns.2.z)
                    if simd_length(rawFwd) > 0.001 {
                        poseSink?.update(position: pos, forward: simd_normalize(rawFwd))
                    }
                    if !anchoredEye {
                        anchoredEye = true
                        let eyeY = pos.y
                        await MainActor.run {
                            model?.debugLog("Eye height: \(String(format: "%.2f", eyeY)) m (off-main-thread GPU culling active)")
                            sceneRef.layout(eyeHeight: eyeY)
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }

    private static func cleanAlbumSubtitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["Album • ", "Single • ", "EP • ", "Album · ", "Single · ", "EP · "] {
            if trimmed.hasPrefix(prefix) {
                return String(trimmed.dropFirst(prefix.count))
            }
        }
        return trimmed
    }

    private func currentRingEntries() -> [ImmersiveScene.RingEntry] {
        if model.immersiveRingMode == .playlists {
            return model.cachedCoverflowItems.prefix(Self.ringItemLimit).map { item in
                ImmersiveScene.RingEntry(
                    key: "playlist::\(item.href)",
                    title: item.title,
                    subtitle: Self.cleanAlbumSubtitle(item.subtitle),
                    tertiary: "",
                    artworkURL: item.artworkURL,
                    badge: nil
                )
            }
        }
        return Self.ringEntries(model.ringContext)
    }

    private func playRingKey(_ key: String) {
        if key.hasPrefix("playlist::") {
            let href = String(key.dropFirst("playlist::".count))
            guard let item = model.cachedCoverflowItems.first(where: { $0.href == href }) else { return }
            model.play(item)
            model.immersiveRingMode = .tracks
            return
        }
        guard let context = model.ringContext,
              let track = context.tracks.first(where: { Self.ringKey(context, $0) == key }) else { return }
        model.playRingTrack(track)
    }

    private static func ringKey(_ context: SpotifyWebViewModel.RingContext, _ track: SpotifyTrack) -> String {
        "\(context.path)#\(track.rowIndex)"
    }

    private static func ringEntries(_ context: SpotifyWebViewModel.RingContext?) -> [ImmersiveScene.RingEntry] {
        guard let context else { return [] }
        return context.tracks.prefix(ringItemLimit).map { track in
            ImmersiveScene.RingEntry(
                key: ringKey(context, track),
                title: track.title,
                subtitle: track.album,
                tertiary: track.artist,
                artworkURL: track.artworkURL.isEmpty ? context.fallbackArtworkURL : track.artworkURL,
                // Album rows share the album cover, so number them (aria-rowindex 1 is the header row).
                badge: track.artworkURL.isEmpty ? String(max(track.rowIndex - 1, 1)) : nil
            )
        }
    }
}

/// Clean transparent centered Song Title / Album / Artist floating just beneath the giant 3D vinyl stage.
/// Value-driven (`Equatable`) so 1-Hz playback position ticks never re-rasterize the attachment texture.
private struct ImmersiveStageTitleView: View, Equatable {
    let title: String
    let album: String
    let artist: String

    var body: some View {
        VStack(spacing: 5) {
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 44, weight: .bold))
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                    .shadow(color: .black.opacity(0.60), radius: 10, y: 2)
                if !album.isEmpty {
                    Text(album)
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.84))
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
                }
                if !artist.isEmpty {
                    Text(artist)
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.72))
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
                }
            }
        }
        .multilineTextAlignment(.center)
        .frame(width: 1180, height: 185)
        .background(Color.clear)
    }
}

/// Large transparent synced lyrics floating directly above the giant 3D vinyl stage.
/// Value-driven (`Equatable`) so 1-Hz playback timer updates never trigger 3000×760 texture re-uploads.
private struct ImmersiveLyricsView: View, Equatable {
    let hasLyrics: Bool
    let lines: [String]
    let activeIndex: Int
    let onSeek: (Int) -> Void

    static func == (lhs: ImmersiveLyricsView, rhs: ImmersiveLyricsView) -> Bool {
        lhs.hasLyrics == rhs.hasLyrics && lhs.activeIndex == rhs.activeIndex && lhs.lines == rhs.lines
    }

    private func lyric(at index: Int) -> String? {
        guard index >= 0, index < lines.count else { return nil }
        let text = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "♪" : text
    }

    var body: some View {
        VStack(spacing: 18) {
            if !hasLyrics {
                EmptyView()
            } else if lines.isEmpty {
                Text("Loading lyrics…")
                    .font(.system(size: 46, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .shadow(color: .black.opacity(0.65), radius: 14, y: 3)
            } else {
                let currentIdx = activeIndex >= 0 ? activeIndex : 0
                if let prev = lyric(at: currentIdx - 1) {
                    Text(prev)
                        .font(.system(size: 38, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.45))
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .shadow(color: .black.opacity(0.58), radius: 10, y: 2)
                        .transition(.opacity)
                }

                if let current = lyric(at: currentIdx) {
                    Text(current)
                        .font(.system(size: 76, weight: .bold))
                        .foregroundStyle(Color.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                        .shadow(color: .black.opacity(0.68), radius: 14, y: 4)
                        .id("active-\(currentIdx)")
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }

                if let next = lyric(at: currentIdx + 1) {
                    Button {
                        onSeek(currentIdx + 1)
                    } label: {
                        Text(next)
                            .font(.system(size: 44, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.66))
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.58), radius: 10, y: 2)
                    }
                    .buttonStyle(.plain)
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, 28)
        .frame(width: 1500, height: 380, alignment: .bottom)
        .background(Color.clear)
        .animation(.easeInOut(duration: 0.35), value: activeIndex)
    }
}

/// Floating movable panel under the stage: now playing, scrub bar, transport, volume, feature toggles,
/// and a quick Mixes/Playlists switcher so you can stay in Immersive indefinitely.
private struct ImmersiveControls: View {
    @ObservedObject var model: SpotifyWebViewModel
    let onClose: () -> Void

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 3) {
                Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                if !model.playback.album.isEmpty {
                    Text(model.playback.album)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .lineLimit(1)
                }
                Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .multilineTextAlignment(.center)

            // Interactive Scrub Bar + Timestamps
            HStack(spacing: 12) {
                Text(model.playback.positionText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(minWidth: 38, alignment: .trailing)

                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let fillWidth = width * CGFloat(model.playback.progress)
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.22)).frame(height: 6)
                        Capsule().fill(.white).frame(width: max(fillWidth, 6), height: 6)
                    }
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                model.seek(to: Double(value.location.x / width))
                            }
                    )
                }
                .frame(height: 24)

                Text(model.playback.durationText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(minWidth: 38, alignment: .leading)
            }
            .padding(.horizontal, 6)

            // Transport: Shuffle · Prev · Play/Pause · Next · Repeat · Like
            HStack(spacing: 14) {
                secondaryButton("shuffle", active: model.playback.isShuffled) { model.toggleShuffle() }
                transportButton("backward.fill") { model.previousTrack() }
                if model.isStartingPlayback && !model.isPlaying {
                    ProgressView()
                        .tint(.black)
                        .controlSize(.small)
                        .frame(width: 54, height: 54)
                        .background(Circle().fill(.white))
                } else {
                    transportButton(model.isPlaying ? "pause.fill" : "play.fill", prominent: true) { model.togglePlayPause() }
                }
                transportButton("forward.fill") { model.nextTrack() }
                secondaryButton(model.playback.repeatMode == "track" ? "repeat.1" : "repeat", active: model.playback.repeatMode != "off") {
                    model.toggleRepeat()
                }
                secondaryButton(model.playback.isLiked ? "checkmark.circle.fill" : "plus.circle", active: model.playback.isLiked) {
                    model.toggleLike()
                }
            }

            // Volume Slider + Mute
            HStack(spacing: 12) {
                Button {
                    model.toggleMute()
                } label: {
                    Image(systemName: model.playback.volume <= 0.01 ? "speaker.slash.fill" : "speaker.fill")
                        .frame(width: 40, height: 40)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)

                Slider(
                    value: Binding(
                        get: { model.playback.volume },
                        set: { model.setVolume(to: $0) }
                    ),
                    in: 0...1
                )
                .tint(spotifyGreen)

                Image(systemName: "speaker.wave.3.fill")
                    .font(.caption)
            }
            .padding(.horizontal, 8)

            // Two clean toggle rows so pills never wrap or clip on the 600pt floating panel
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Toggle(isOn: $model.immersiveShowsRing) { Label("Ring", systemImage: "circle.dashed") }
                    if model.immersiveShowsRing {
                        Button {
                            model.immersiveRingMode = model.immersiveRingMode == .tracks ? .playlists : .tracks
                        } label: {
                            Label(
                                model.immersiveRingMode == .tracks ? "Tracks" : "Mixes",
                                systemImage: model.immersiveRingMode == .tracks ? "music.note.list" : "square.stack.fill"
                            )
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .hoverEffect(.highlight)
                        .help("Switch 3D Ring between Current Tracks and Your Mixes/Playlists")
                    }
                    Toggle(isOn: $model.immersiveShowsStage) { Label("Stage", systemImage: "opticaldisc") }
                    Toggle(isOn: $model.immersiveShowsLyrics) { Label("Lyrics", systemImage: "quote.bubble") }
                    Button {
                        if !model.immersiveShowsVisualizer {
                            model.immersiveShowsVisualizer = true
                            model.immersiveVisualizerMode = .edge
                        } else if model.immersiveVisualizerMode == .mandala {
                            model.immersiveShowsVisualizer = false
                        } else {
                            model.immersiveVisualizerMode = model.immersiveVisualizerMode.next
                        }
                    } label: {
                        Label(
                            model.immersiveShowsVisualizer ? model.immersiveVisualizerMode.label : "Viz Off",
                            systemImage: model.immersiveShowsVisualizer ? model.immersiveVisualizerMode.icon : "sparkles"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(model.immersiveShowsVisualizer ? Color.black : Color.white.opacity(0.75))
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .background(Capsule().fill(model.immersiveShowsVisualizer ? spotifyGreen : Color.white.opacity(0.12)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Cycle Metal GPU Visualizer: Edge → Ribbons → Supernova → Mandala → Off")
                }

                HStack(spacing: 8) {
                    Button {
                        let all = SpotifyWebViewModel.AudioSpatialMode.allCases
                        let idx = all.firstIndex(of: model.audioSpatialMode) ?? 0
                        model.setAudioSpatialMode(all[(idx + 1) % all.count])
                    } label: {
                        Label(model.audioSpatialMode.label, systemImage: model.audioSpatialMode.icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 36)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Audio Mode: Spatial → Stereo → Window")

                    Button {
                        model.toggleImmersiveLiveAudio()
                    } label: {
                        Label(
                            model.immersiveLiveAudio ? "Live Mic" : "Mic Off",
                            systemImage: model.immersiveLiveAudio ? "mic.fill" : "mic.slash"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(model.immersiveLiveAudio ? Color.black : Color.white.opacity(0.78))
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Capsule().fill(model.immersiveLiveAudio ? spotifyGreen : Color.white.opacity(0.12)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Live Acoustic FFT Audio Reactivity (best with Vision Pro built-in speakers)")

                    Button {
                        let next: Int?
                        if let mins = model.sleepTimerRemainingMinutes {
                            if mins <= 15 { next = 30 }
                            else if mins <= 30 { next = 60 }
                            else { next = nil }
                        } else {
                            next = 15
                        }
                        model.setSleepTimer(minutes: next)
                    } label: {
                        Label(
                            model.sleepTimerRemainingMinutes.map { "\($0)m" } ?? "Sleep",
                            systemImage: "moon.zzz.fill"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(model.sleepTimerRemainingMinutes != nil ? Color.black : Color.white.opacity(0.78))
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Capsule().fill(model.sleepTimerRemainingMinutes != nil ? spotifyGreen : Color.white.opacity(0.12)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Sleep Timer: Off → 15m → 30m → 60m")

                    Toggle(isOn: $model.immersiveShowsProfiler) {
                        Image(systemName: "gauge.with.dots.needle.33percent")
                    }
                    .help("Performance Profiler")
                }
            }
            .toggleStyle(.button)
            .tint(spotifyGreen)

            // Quick Mixes / Playlists Switcher
            if !model.cachedCoverflowItems.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.cachedCoverflowItems.prefix(12)) { item in
                            let isCurrent = model.ringContext?.path == item.href
                            Button {
                                model.play(item)
                            } label: {
                                Text(item.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isCurrent ? Color.black : Color.white.opacity(0.88))
                                    .lineLimit(1)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Capsule().fill(isCurrent ? spotifyGreen : Color.white.opacity(0.12)))
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }

            Button(role: .cancel, action: onClose) {
                Label("Exit Immersive", systemImage: "xmark")
            }
        }
        .padding(26)
        .frame(width: 600)
        .glassBackgroundEffect()
    }

    private func transportButton(_ systemImage: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: prominent ? 26 : 20, weight: .bold))
                .foregroundStyle(prominent ? Color.black : Color.white)
                .frame(width: prominent ? 62 : 50, height: prominent ? 62 : 50)
                .background(Circle().fill(prominent ? Color.white : Color.white.opacity(0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.lift)
    }

    private func secondaryButton(_ systemImage: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(active ? spotifyGreen : Color.white.opacity(0.78))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
    }
}

/// Live profiler readout shown beside the player panel.
private struct PerfOverlay: View {
    @ObservedObject private var perf = PerfMonitor.shared

    var body: some View {
        let snapshot = perf.snapshot
        VStack(alignment: .leading, spacing: 10) {
            Text("Profiler").font(.headline)
            Text(String(format: "%.0f fps · avg %.1f ms · p95 %.1f ms · worst %.0f ms",
                        snapshot.fps, snapshot.averageFrameMs, snapshot.p95FrameMs, snapshot.worstFrameMs))
            Text("\(snapshot.hitchesLastMinute) hitches (>25 ms) in the last minute")
                .foregroundStyle(snapshot.hitchesLastMinute > 0 ? Color.orange : Color.secondary)

            if snapshot.metal.isActive {
                let m = snapshot.metal
                Text("Metal GPU (\(m.deviceName)) · \(m.modeName)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color(red: 0.45, green: 0.85, blue: 1.0))
                    .padding(.top, 4)
                Text(String(format: "%d pts · %dk tris · %d disp/s · %d skips",
                            m.activeParticles, m.activeTriangles / 1000, m.dispatchesPerSec, m.skippedFrames))
                Text(String(format: "CPU encode  avg %.2f ms  max %.2f ms", m.encodeAvgMs, m.encodeMaxMs))
                Text(String(format: "GPU shader  avg %.2f ms  max %.2f ms", m.gpuAvgMs, m.gpuMaxMs))
            }

            if !snapshot.sections.isEmpty {
                Text("Main thread, last second").font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(snapshot.sections) { section in
                    Text(String(format: "%@  ×%d  avg %.2f ms  max %.2f ms", section.name, section.calls, section.averageMs, section.maxMs))
                }
            }
            if !snapshot.asyncWork.isEmpty {
                Text("Async loads, last second").font(.subheadline.weight(.semibold)).padding(.top, 4)
                ForEach(snapshot.asyncWork) { work in
                    Text(String(format: "%@  ×%d  avg %.0f ms  max %.0f ms", work.name, work.calls, work.averageMs, work.maxMs))
                }
            }
            Text("Events").font(.subheadline.weight(.semibold)).padding(.top, 4)
            ForEach(Array(snapshot.events.prefix(10).enumerated()), id: \.offset) { _, event in
                Text(event).lineLimit(1)
            }
        }
        .font(.system(size: 13, design: .monospaced))
        .padding(20)
        .frame(width: 520, alignment: .leading)
        .glassBackgroundEffect()
    }
}

/// RealityKit content of the immersive space. Coordinates are in the space's origin (floor,
/// at the user's feet when the space opens): -Z is forward, +Y is up.
@MainActor
final class ImmersiveScene {
    let root = Entity()

    private let ringRoot = Entity()
    private let stage = Entity()
    private let stageContent = Entity()
    private let vinylRoot = Entity()
    private let vinylLabel: ModelEntity
    private let lyricsAnchor = Entity()
    private let stageTitleAnchor = Entity()
    private let starDome = Entity()
    private let floorGlow: ModelEntity
    private let visualizerAnchor = Entity()

    // Zero-hitch 2-sphere sky crossfade: upload new song's 64×32 texture ONCE to the standby sphere,
    // fade its OpacityComponent 0 → 1 over 1.8s, then promote it to opaque and hide the old sphere.
    private let skyRoot = Entity()
    private var skyCurrent: ModelEntity
    private var skyNext: ModelEntity
    private var skyFadeProgress: Float?
    private var skyRedrawGeneration = 0
    private var floorGlowGeneration = 0
    private var lastSkyPalette: [SIMD3<Float>] = defaultPalette
    private var skyUsesDarkVoid = true
    private static let skyFadeDuration: Float = 1.8
    private static let defaultPalette: [SIMD3<Float>] = [SIMD3(0.35, 0.45, 0.9), SIMD3(0.7, 0.35, 0.8), SIMD3(0.3, 0.7, 0.8)]

    /// Glowing frame behind the playing song's card.
    private let ringIndicator: ModelEntity
    private var ringEntries: [RingEntry] = []
    private var focusedKey: String?
    private var focusedTitle = ""
    private var time: Float = 0
    private var vinylSpinAngle: Float = 0
    private var vinylSlide: Float = 0 // 0 = tucked behind sleeve, 1 = slid out while playing

    /// Card keys in their current ring order (tossing a song reorders it); built cards match these.
    private var builtKeys: [String] = []
    private var ringRadius: Float = 2.6
    /// Angle between neighbouring cards. Short lists form an arc of touching cards; long lists a full circle.
    private var ringStep: Float = 0.2
    private var ringIsFullCircle = false

    // Lift-up-to-stage
    private var grabbedKey: String?
    private var grabOffset: SIMD3<Float> = .zero
    private var liftOriginY: Float = 0
    private var isArmed = false
    /// Outline left in the ring where the lifted card belongs.
    private let slotOutline = Entity()
    /// Glow behind a lifted card once raised past the play threshold (+12 cm).
    private let armedGlow: ModelEntity
    private static let liftPlayThreshold: Float = 0.12
    private static let slideDuration: TimeInterval = 0.28

    private var visualizer: SpectrumRingsVisualizer?
    private var cardsByKey: [String: ModelEntity] = [:]
    private var cardArtworkURLByKey: [String: String] = [:]
    private var textureCache: [String: TextureResource] = [:]
    private var inFlightTextures: [String: Task<TextureResource?, Never>] = [:]
    private var badgeMeshCache: [String: MeshResource] = [:]
    private static let textureCacheLimit = 80
    private var artworkPlane: ModelEntity
    private var artworkNext: ModelEntity
    private var artworkFadeProgress: Float?
    private var artworkGeneration = 0
    private var stageScaleSettle: Float = 1.0
    private static let artworkFadeDuration: Float = 0.45

    /// Holds the SwiftUI control panel and its grab bar so they move together.
    private let panelRoot = Entity()
    private let panelGrabber: ModelEntity
    private var panelGrabOffset: SIMD3<Float> = .zero
    /// Once the user has placed the panel, re-layout (eye height, ring size) leaves it alone.
    private var panelMoved = false
    /// Head height the layout was built for; replaced by the measured value once world tracking reports it.
    private var eyeHeight: Float = 1.3
    private var displayedRingAngle: Float = 0
    private var loggedFirstTick = false
    private(set) var visualizerStatus = "visualizer not created"
    var log: (String) -> Void = { _ in }

    /// Target rotation of the ring (radians); the displayed rotation eases toward it.
    var ringAngle: Float = 0

    private static let minRingRadius: Float = 2.6
    private static let cardSize: Float = 0.5
    /// Approximate size of the SwiftUI control panel attachment (metres).
    private static let panelHeight: Float = 0.46
    /// Arc length per card (card plus gap).
    private static let cardPitch: Float = 0.6

    private static let cardMesh = MeshResource.generatePlane(width: cardSize, height: cardSize, cornerRadius: 0.025)
    private static let cardLabelMesh = MeshResource.generatePlane(width: 0.62, height: 0.19)
    private static let badgePlateMesh = MeshResource.generatePlane(width: 0.1, height: 0.1, cornerRadius: 0.05)

    struct RingEntry: Equatable {
        let key: String
        let title: String
        let subtitle: String
        let tertiary: String
        let artworkURL: String
        /// Track number shown on the card when it has no art of its own (album tracklists share one cover).
        let badge: String?
    }

    init() {
        // Two identical inverted spheres for single-upload, zero-hitch sky crossfades (skyNext scales to 0.98 inside skyCurrent).
        var skyMaterial = UnlitMaterial(color: UIColor(red: 0.02, green: 0.025, blue: 0.05, alpha: 1))
        skyMaterial.faceCulling = .front
        let skyMesh = MeshResource.generateSphere(radius: 40)
        skyCurrent = ModelEntity(mesh: skyMesh, materials: [skyMaterial])
        skyNext = ModelEntity(mesh: skyMesh, materials: [skyMaterial])
        skyNext.isEnabled = false

        // Grounded radial-faded floor glow disc beneath the particle rings.
        var floorMat = UnlitMaterial(color: UIColor(red: 0.12, green: 0.14, blue: 0.24, alpha: 1))
        floorMat.blending = .transparent(opacity: 0.55)
        floorGlow = ModelEntity(mesh: .generatePlane(width: 10.4, depth: 10.4), materials: [floorMat])
        floorGlow.position = [0, 0.002, 0]

        // 3D Bevelled Album Sleeve + Spinning Vinyl Record Stage
        // Generous Z-separation prevents depth-buffer Z-fighting at 2.6m viewing distance.
        let sleeveBack = ModelEntity(
            mesh: .generateBox(width: 1.32, height: 1.32, depth: 0.026, cornerRadius: 0.04),
            materials: [UnlitMaterial(color: UIColor(white: 0.08, alpha: 1))]
        )
        sleeveBack.position = [0, 0, -0.032]
        let coverMesh = MeshResource.generatePlane(width: 1.3, height: 1.3, cornerRadius: 0.06)
        artworkPlane = ModelEntity(
            mesh: coverMesh,
            materials: [UnlitMaterial(color: UIColor(white: 0.15, alpha: 1))]
        )
        artworkPlane.position = [0, 0, 0]
        artworkNext = ModelEntity(
            mesh: coverMesh,
            materials: [UnlitMaterial(color: UIColor(white: 0.15, alpha: 1))]
        )
        artworkNext.position = [0, 0, 0.016]
        artworkNext.isEnabled = false

        // Spinning Vinyl Disc (black grooves + album-tinted center label + silver spindle)
        let disc = ModelEntity(
            mesh: .generateCylinder(height: 0.008, radius: 0.61),
            materials: [UnlitMaterial(color: UIColor(white: 0.04, alpha: 1))]
        )
        disc.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        let grooveRing = ModelEntity(
            mesh: .generateCylinder(height: 0.009, radius: 0.44),
            materials: [UnlitMaterial(color: UIColor(white: 0.08, alpha: 1))]
        )
        grooveRing.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        vinylLabel = ModelEntity(
            mesh: .generateCylinder(height: 0.011, radius: 0.21),
            materials: [UnlitMaterial(color: UIColor(red: 0.114, green: 0.725, blue: 0.329, alpha: 1))]
        )
        vinylLabel.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        let spindle = ModelEntity(
            mesh: .generateCylinder(height: 0.014, radius: 0.025),
            materials: [UnlitMaterial(color: UIColor(white: 0.85, alpha: 1))]
        )
        spindle.orientation = simd_quatf(angle: .pi / 2, axis: [1, 0, 0])
        vinylRoot.addChild(disc)
        vinylRoot.addChild(grooveRing)
        vinylRoot.addChild(vinylLabel)
        vinylRoot.addChild(spindle)
        vinylRoot.position = [0, 0, -0.065]

        stageContent.addChild(vinylRoot)
        stageContent.addChild(sleeveBack)
        stageContent.addChild(artworkPlane)
        stageContent.addChild(artworkNext)
        stage.addChild(stageContent)

        var indicatorMaterial = UnlitMaterial(color: UIColor(red: 0.114, green: 0.725, blue: 0.329, alpha: 1))
        indicatorMaterial.blending = .transparent(opacity: 1.0)
        ringIndicator = ModelEntity(
            mesh: .generatePlane(width: Self.cardSize + 0.05, height: Self.cardSize + 0.05, cornerRadius: 0.04),
            materials: [indicatorMaterial]
        )
        // Generous Z-separation behind the playing card prevents depth-buffer bleed-through at 2.6–5.7m.
        ringIndicator.position = [0, 0, -0.018]

        var glowMaterial = UnlitMaterial(color: UIColor(white: 1, alpha: 1))
        glowMaterial.blending = .transparent(opacity: 0.75)
        armedGlow = ModelEntity(
            mesh: .generatePlane(width: Self.cardSize + 0.08, height: Self.cardSize + 0.08, cornerRadius: 0.05),
            materials: [glowMaterial]
        )
        armedGlow.position = [0, 0, -0.024]

        var outlineMaterial = UnlitMaterial(color: .white)
        outlineMaterial.blending = .transparent(opacity: 0.7)
        let span = Self.cardSize + 0.03, bar: Float = 0.008
        for (size, offset) in [
            (SIMD3<Float>(span, bar, 0.002), SIMD3<Float>(0, span / 2, 0)),
            (SIMD3<Float>(span, bar, 0.002), SIMD3<Float>(0, -span / 2, 0)),
            (SIMD3<Float>(bar, span, 0.002), SIMD3<Float>(span / 2, 0, 0)),
            (SIMD3<Float>(bar, span, 0.002), SIMD3<Float>(-span / 2, 0, 0))
        ] {
            let edge = ModelEntity(mesh: .generateBox(size: size), materials: [outlineMaterial])
            edge.position = offset
            slotOutline.addChild(edge)
        }

        var grabberMaterial = UnlitMaterial(color: .white)
        grabberMaterial.blending = .transparent(opacity: 0.65)
        panelGrabber = ModelEntity(
            mesh: .generateBox(width: 0.14, height: 0.012, depth: 0.012, cornerRadius: 0.006),
            materials: [grabberMaterial]
        )
        panelGrabber.position = [0, -Self.panelHeight / 2 - 0.035, 0]
        panelGrabber.components.set(InputTargetComponent())
        panelGrabber.components.set(CollisionComponent(shapes: [.generateBox(width: 0.24, height: 0.06, depth: 0.06)]))
        panelGrabber.components.set(HoverEffectComponent())
        panelRoot.addChild(panelGrabber)
        root.addChild(panelRoot)

        skyRoot.addChild(skyCurrent)
        skyRoot.addChild(skyNext)
        if let stars = Self.makeStarDomeEntity() {
            starDome.addChild(stars)
            skyRoot.addChild(starDome)
        }
        root.addChild(skyRoot)

        root.addChild(floorGlow)
        root.addChild(ringRoot)
        root.addChild(stage)
        root.addChild(lyricsAnchor)
        root.addChild(stageTitleAnchor)
        layout(eyeHeight: eyeHeight)

        // Rings are centred on the user at floor level.
        root.addChild(visualizerAnchor)
        do {
            let viz = try SpectrumRingsVisualizer()
            visualizer = viz
            visualizerAnchor.addChild(viz.root)
            visualizerStatus = viz.statusSummary
            layout(eyeHeight: eyeHeight)
        } catch {
            visualizerStatus = "visualizer failed: \(error)"
        }

        // Seed initial floor glow from default palette.
        updateFloorGlow(palette: Self.defaultPalette)
    }

    func attachPanel(_ entity: Entity) {
        panelRoot.addChild(entity)
        layout(eyeHeight: eyeHeight)
    }

    /// Extra attachment (profiler) to the right of the player panel; moves with it.
    func attachBesidePanel(_ entity: Entity) {
        entity.position = [0.60, 0, 0]
        panelRoot.addChild(entity)
    }

    /// Floating spatial lyrics attachment positioned directly above the stage cover.
    func attachStageLyrics(_ entity: Entity) {
        lyricsAnchor.addChild(entity)
        layout(eyeHeight: eyeHeight)
    }

    /// Transparent Track Title + Artist floating just beneath the giant 3D vinyl cover.
    func attachStageTitle(_ entity: Entity) {
        stageTitleAnchor.addChild(entity)
        layout(eyeHeight: eyeHeight)
    }

    /// Ring card tops and the control panel's top line up with the eyes; the big cover sits just above.
    func layout(eyeHeight: Float) {
        self.eyeHeight = eyeHeight
        ringRoot.position = [0, eyeHeight - Self.cardSize / 2, 0]
        if !panelMoved {
            panelRoot.position = [0, eyeHeight - Self.cardSize - 0.1 - Self.panelHeight / 2, -1.35]
        }
        // Stack vertically from ring top with guaranteed positive air gaps at every ring radius (2.6m -> 5.7m)
        // so the focused ring card, Stage Title, Now Playing vinyl sleeve, and Lyrics NEVER clip into each other.
        let distanceScale = ringRadius / Self.minRingRadius
        let ringTopY = eyeHeight + 0.06

        // 1. Centered Song Title / Album / Artist cleanly above the focused ring card (+9 cm gap)
        let titleScale: Float = 1.35 * distanceScale
        let titleHalfHeight: Float = (185.0 / 1360.0) * 0.5 * titleScale
        let titleCenterY = ringTopY + 0.09 + titleHalfHeight
        stageTitleAnchor.scale = SIMD3(repeating: titleScale)
        stageTitleAnchor.position = [0, titleCenterY, -ringRadius + 0.08]
        stageTitleAnchor.orientation = simd_quatf(angle: 0, axis: [0, 1, 0])

        // 2. Giant 3D Vinyl Stage cleanly above Stage Title (+11 cm gap)
        let stageSize: Float = 0.9
        let stageBottomY = titleCenterY + titleHalfHeight + 0.11
        stage.scale = SIMD3(repeating: stageSize / 1.3)
        stage.position = [0, stageBottomY + stageSize / 2, -ringRadius]

        // 3. Large concert-sized Lyrics cleanly above Now Playing cover (+16 cm gap)
        let lyricsScale: Float = 2.25 * distanceScale
        let lyricsHalfHeight: Float = (380.0 / 1360.0) * 0.5 * lyricsScale
        lyricsAnchor.scale = SIMD3(repeating: lyricsScale)
        lyricsAnchor.position = [0, stageBottomY + stageSize + 0.16 + lyricsHalfHeight, -ringRadius + 0.12]
        lyricsAnchor.orientation = simd_quatf(angle: 0, axis: [0, 1, 0])

        // 4. Keep Metal Fresnel Energy Core centered right behind the levitating 3D vinyl stage.
        visualizer?.updateLayout(eyeHeight: eyeHeight, ringRadius: ringRadius, stageCenter: stage.position)
    }

    // MARK: Movable player panel

    func isPanelGrabber(_ entity: Entity) -> Bool {
        entity === panelGrabber
    }

    func beginPanelMove(hand: SIMD3<Float>) {
        panelGrabOffset = panelRoot.position - hand
        panelMoved = true
    }

    func movePanel(hand: SIMD3<Float>) {
        let position = hand + panelGrabOffset
        panelRoot.position = position
        panelRoot.orientation = simd_quatf(angle: atan2(-position.x, -position.z), axis: [0, 1, 0])
    }

    private var lastVisibilityState: (Bool, Bool, Bool, Bool, SpectrumRingsVisualizer.Mode)?
    private var lastImmersionAmount: Float = 1.0

    var headPoseSink: VisualizerHeadPoseSink? {
        visualizer?.headPoseSink
    }

    func setImmersionAmount(_ amount: Double) {
        let clamped = Float(max(amount, 0))
        lastImmersionAmount = clamped
        if amount >= 0.999 {
            skyRoot.components.remove(OpacityComponent.self)
            floorGlow.isEnabled = !visualizerAnchor.isEnabled
        } else {
            skyRoot.components.set(OpacityComponent(opacity: clamped))
            floorGlow.isEnabled = !visualizerAnchor.isEnabled && clamped > 0.05
        }
    }

    func setVisible(ring: Bool, stage showStage: Bool, visualizer showVisualizer: Bool, lyrics showLyrics: Bool, visualizerMode: SpectrumRingsVisualizer.Mode) {
        if let prev = lastVisibilityState,
           prev.0 == ring && prev.1 == showStage && prev.2 == showVisualizer && prev.3 == showLyrics && prev.4 == visualizerMode {
            return
        }
        lastVisibilityState = (ring, showStage, showVisualizer, showLyrics, visualizerMode)
        ringRoot.isEnabled = ring
        stage.isEnabled = showStage
        stageTitleAnchor.isEnabled = showStage
        visualizerAnchor.isEnabled = showVisualizer
        // Disable giant transparent floor plane while opaque Metal 360° floor grid is active (saves stereo GPU fill-rate!)
        floorGlow.isEnabled = !showVisualizer && lastImmersionAmount > 0.05
        lyricsAnchor.isEnabled = showLyrics
        visualizer?.mode = visualizerMode
        if skyUsesDarkVoid != showVisualizer {
            skyUsesDarkVoid = showVisualizer
            crossfadeSky(to: lastSkyPalette)
        }
    }

    func tick(deltaTime: Float, isPlaying: Bool) {
        let perf = PerfMonitor.shared
        perf.recordFrame(deltaTime: Double(deltaTime))
        if !loggedFirstTick {
            loggedFirstTick = true
            log("Immersive frame loop running (visualizer enabled: \(visualizerAnchor.isEnabled))")
        }
        if visualizerAnchor.isEnabled, let visualizer {
            let levels = AudioReactor.shared.consumeLevels()
            perf.measure("particles") { visualizer.update(deltaTime: deltaTime, isPlaying: isPlaying, audio: levels) }
        }
        time += deltaTime
        starDome.orientation = simd_quatf(angle: time * 0.008, axis: [0, 1, 0])

        // Levitating 3D vinyl stage animation + silky artwork crossfade
        if stage.isEnabled {
            stageContent.position.y = sin(time * 1.1) * 0.018
            stageScaleSettle += (1.0 - stageScaleSettle) * min(1, deltaTime * 5.0)
            stageContent.scale = SIMD3(repeating: stageScaleSettle)
            let targetSlide: Float = isPlaying ? 1.0 : 0.0
            vinylSlide += (targetSlide - vinylSlide) * min(1, deltaTime * 4.0)
            vinylRoot.position.x = vinylSlide * 0.44
            if isPlaying {
                vinylSpinAngle -= deltaTime * 1.15 // ~33⅓ RPM visual feel
                vinylRoot.orientation = simd_quatf(angle: vinylSpinAngle, axis: [0, 0, 1])
            }
            if var progress = artworkFadeProgress {
                progress = min(1, progress + deltaTime / Self.artworkFadeDuration)
                let eased = progress * progress * (3 - 2 * progress)
                if progress >= 1 {
                    artworkFadeProgress = nil
                    if let mats = artworkNext.model?.materials {
                        artworkPlane.model?.materials = mats
                    }
                    artworkNext.isEnabled = false
                } else {
                    artworkFadeProgress = progress
                    artworkNext.components.set(OpacityComponent(opacity: eased))
                }
            }
        }

        if ringRoot.isEnabled {
            displayedRingAngle += (ringAngle - displayedRingAngle) * min(1, deltaTime * 4.8)
            ringRoot.orientation = simd_quatf(angle: displayedRingAngle, axis: [0, 1, 0])
            if ringIndicator.parent != nil {
                // Smooth transform pulse instead of 90 Hz OpacityComponent allocations.
                let pulse = 1.0 + 0.015 * sin(time * 3.0)
                ringIndicator.scale = SIMD3(repeating: pulse)
            }
        }

        // Smooth 2-sphere GPU opacity crossfade (zero per-frame texture uploads!).
        if var progress = skyFadeProgress {
            progress = min(1, progress + deltaTime / Self.skyFadeDuration)
            let eased = progress * progress * (3 - 2 * progress)
            if progress >= 1 {
                skyFadeProgress = nil
                // Swap spheres: newly faded-in sphere becomes the opaque current sky.
                let finished = skyNext
                skyNext = skyCurrent
                skyCurrent = finished
                skyCurrent.components.remove(OpacityComponent.self)
                skyCurrent.scale = .one
                skyNext.isEnabled = false
            } else {
                skyFadeProgress = progress
                skyNext.components.set(OpacityComponent(opacity: eased))
            }
        }
    }

    // MARK: Ring

    func isRingEntity(_ entity: Entity) -> Bool {
        entity.parent === ringRoot
    }

    func ringKey(for entity: Entity) -> String? {
        isRingEntity(entity) ? entity.name : nil
    }

    /// Snap `ringAngle` cleanly to the nearest card slot after a flick spin.
    func snapRing(near targetAngle: Float) {
        guard !ringEntries.isEmpty, ringStep > 0 else {
            ringAngle = targetAngle
            return
        }
        if ringIsFullCircle {
            ringAngle = (targetAngle / ringStep).rounded() * ringStep
        } else {
            let maxIndex = Float(ringEntries.count - 1)
            let clampedIndex = min(max((targetAngle / ringStep).rounded(), 0), maxIndex)
            ringAngle = clampedIndex * ringStep
        }
    }

    func updateRing(entries: [RingEntry]) {
        let keys = entries.map(\.key)
        if keys == builtKeys {
            // Even when ring keys haven't changed, refresh any card whose artwork URL newly arrived or updated.
            ringEntries = entries
            for entry in entries where !entry.artworkURL.isEmpty {
                if let card = cardsByKey[entry.key], cardArtworkURLByKey[entry.key] != entry.artworkURL {
                    Task { [weak self, weak card] in
                        guard let self, let card else { return }
                        await self.applyTexture(urlString: entry.artworkURL, to: card, cardKey: entry.key)
                    }
                }
            }
            return
        }
        PerfMonitor.shared.mark("ring rebuilt (\(entries.count) songs)")

        PerfMonitor.shared.measure("ring rebuild") {
            for child in Array(ringRoot.children) { child.removeFromParent() }
            if let key = grabbedKey { cardsByKey[key]?.removeFromParent() }
            grabbedKey = nil
            isArmed = false
            cardsByKey = cardsByKey.filter { keys.contains($0.key) }
            cardArtworkURLByKey = cardArtworkURLByKey.filter { keys.contains($0.key) }
            ringEntries = entries
            builtKeys = keys
            focusedKey = nil
            let count = Float(max(entries.count, 1))
            ringRadius = max(Self.minRingRadius, count * Self.cardPitch / (2 * .pi))
            ringIsFullCircle = count * Self.cardPitch >= 2 * .pi * ringRadius - 0.001
            ringStep = ringIsFullCircle ? 2 * .pi / count : Self.cardPitch / ringRadius
            for entry in entries {
                let card: ModelEntity
                if let existing = cardsByKey[entry.key] {
                    card = existing
                    if !entry.artworkURL.isEmpty && cardArtworkURLByKey[entry.key] != entry.artworkURL {
                        Task { [weak self, weak card] in
                            guard let self, let card else { return }
                            await self.applyTexture(urlString: entry.artworkURL, to: card, cardKey: entry.key)
                        }
                    }
                } else {
                    card = makeCard(for: entry)
                }
                cardsByKey[entry.key] = card
                ringRoot.addChild(card)
            }
            layoutCards(animated: false)
            layout(eyeHeight: eyeHeight)
            focusSong(title: focusedTitle)
        }
    }

    private func cardAngle(index: Int) -> Float {
        Float(index) * ringStep
    }

    func isFocused(key: String) -> Bool {
        focusedKey == key
    }

    /// Slot of card `index`, in ring coordinates: facing the centre, tilted back slightly.
    /// The focused card steps slightly forward toward the user and scales up smoothly.
    private func slotTransform(index: Int, focused: Bool) -> Transform {
        let angle = cardAngle(index: index)
        let r = focused ? ringRadius - 0.10 : ringRadius
        return Transform(
            scale: SIMD3(repeating: focused ? 1.14 : 1.0),
            rotation: simd_quatf(angle: -angle, axis: [0, 1, 0]) * simd_quatf(angle: -0.08, axis: [1, 0, 0]),
            translation: [sin(angle) * r, focused ? 0.025 : 0, -cos(angle) * r]
        )
    }

    private func layoutCards(animated: Bool) {
        for (index, entry) in ringEntries.enumerated() {
            guard let card = cardsByKey[entry.key], card.parent === ringRoot else { continue }
            let slot = slotTransform(index: index, focused: entry.key == focusedKey)
            if animated {
                card.move(to: slot, relativeTo: ringRoot, duration: Self.slideDuration, timingFunction: .easeInOut)
            } else {
                card.transform = slot
            }
        }
    }

    /// Ring slot currently straight ahead (where the playing-song marker sits).
    private var frontIndex: Int {
        let count = max(ringEntries.count, 1)
        var angle = ringAngle.truncatingRemainder(dividingBy: 2 * .pi)
        if angle > .pi { angle -= 2 * .pi } else if angle <= -.pi { angle += 2 * .pi }
        let index = Int((angle / ringStep).rounded())
        if ringIsFullCircle { return ((index % count) + count) % count }
        return min(max(index, 0), count - 1)
    }

    /// Optimistic immediate selection when a card is tapped: glides ring to center and smoothly
    /// animates card elevation/scale on frame 1 (zero wait for Spotify bridge latency).
    func selectCard(key: String) {
        guard let index = ringEntries.firstIndex(where: { $0.key == key }) else { return }
        applyFocus(at: index, animated: true)
        stageScaleSettle = 0.965
    }

    /// Turn the ring so the playing song's card is straight ahead, enlarge it and frame it.
    func focusSong(title: String) {
        focusedTitle = title
        guard let index = ringEntries.firstIndex(where: { $0.title == title }) else {
            ringIndicator.removeFromParent()
            return
        }
        applyFocus(at: index, animated: true)
    }

    private func applyFocus(at index: Int, animated: Bool) {
        let entry = ringEntries[index]
        guard entry.key != focusedKey, let card = cardsByKey[entry.key] else { return }

        let previousKey = focusedKey
        focusedKey = entry.key
        PerfMonitor.shared.mark("song → \(entry.title)")

        // Smoothly settle previously focused card back into the ring.
        if let prevKey = previousKey,
           let prevIndex = ringEntries.firstIndex(where: { $0.key == prevKey }),
           let prevCard = cardsByKey[prevKey],
           prevCard.parent === ringRoot {
            let homeSlot = slotTransform(index: prevIndex, focused: false)
            if animated {
                prevCard.move(to: homeSlot, relativeTo: ringRoot, duration: 0.35, timingFunction: .easeInOut)
            } else {
                prevCard.transform = homeSlot
            }
        }

        // Smoothly elevate and enlarge the newly selected card.
        if card.parent === ringRoot {
            let focusSlot = slotTransform(index: index, focused: true)
            if animated {
                card.move(to: focusSlot, relativeTo: ringRoot, duration: 0.35, timingFunction: .easeInOut)
            } else {
                card.transform = focusSlot
            }
        }
        card.addChild(ringIndicator)

        let target = cardAngle(index: index)
        let turns = ((ringAngle - target) / (2 * .pi)).rounded()
        ringAngle = target + turns * 2 * .pi
    }

    // MARK: Lift-up-to-stage

    /// Lift a card upward out of the ring; raising it +12 cm lights up the glow and releasing flies it into the stage.
    func beginLift(_ entity: Entity, hand: SIMD3<Float>) {
        guard grabbedKey == nil, let key = ringKey(for: entity), let card = cardsByKey[key] else { return }
        grabbedKey = key
        slotOutline.transform = Transform(rotation: card.orientation, translation: card.position)
        ringRoot.addChild(slotOutline)
        card.setParent(root, preservingWorldTransform: true)
        liftOriginY = card.position.y
        grabOffset = card.position - hand
        isArmed = false
        card.scale = SIMD3(repeating: 1.08)
    }

    func moveLift(hand: SIMD3<Float>) {
        guard let key = grabbedKey, let card = cardsByKey[key] else { return }
        var position = hand + grabOffset
        position.y = max(liftOriginY - 0.04, position.y)
        card.position = position
        card.orientation = simd_quatf(angle: atan2(-position.x, -position.z), axis: [0, 1, 0])

        let lift = max(0, position.y - liftOriginY)
        let progress = min(1, lift / Self.liftPlayThreshold)
        card.scale = SIMD3(repeating: 1.08 + 0.18 * progress)

        let nowArmed = lift >= Self.liftPlayThreshold
        if nowArmed != isArmed {
            isArmed = nowArmed
            if nowArmed {
                card.addChild(armedGlow)
            } else {
                armedGlow.removeFromParent()
            }
        }
    }

    /// Release the lifted card. If raised >= 12 cm, fly it smoothly into the giant vinyl stage & play it;
    /// otherwise glide it cleanly back into its ring slot.
    func endLift() -> String? {
        guard let key = grabbedKey, let card = cardsByKey[key] else { return nil }
        let shouldPlay = isArmed
        grabbedKey = nil
        isArmed = false
        slotOutline.removeFromParent()
        armedGlow.removeFromParent()

        guard shouldPlay else {
            card.setParent(ringRoot, preservingWorldTransform: true)
            layoutCards(animated: true)
            return nil
        }

        // Fly the card straight up into the giant 3D stage cover, then settle it cleanly into the front ring slot.
        let stageTarget = Transform(
            scale: SIMD3(repeating: 1.45),
            rotation: simd_quatf(angle: 0, axis: [0, 1, 0]),
            translation: stage.position + SIMD3<Float>(0, 0, 0.04)
        )
        card.move(to: stageTarget, relativeTo: root, duration: 0.28, timingFunction: .easeIn)
        selectCard(key: key)

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(290))
            guard let self, let activeCard = self.cardsByKey[key], activeCard.parent === self.root else { return }
            activeCard.setParent(self.ringRoot, preservingWorldTransform: true)
            self.layoutCards(animated: true)
        }
        return key
    }

    private func makeCard(for entry: RingEntry) -> ModelEntity {
        let card = ModelEntity(
            mesh: Self.cardMesh,
            materials: [UnlitMaterial(color: UIColor(white: 0.2, alpha: 1))]
        )
        card.name = entry.key
        card.components.set(InputTargetComponent())
        card.components.set(CollisionComponent(shapes: [.generateBox(width: Self.cardSize, height: Self.cardSize, depth: 0.01)]))
        card.components.set(HoverEffectComponent())

        // Lightweight 2-triangle textured label quad (rendered off-thread) instead of heavy 3D font meshes:
        // Songs show centered Title / Album / Artist; Albums show centered Album / Artist.
        let labelPlane = ModelEntity(mesh: Self.cardLabelMesh, materials: [])
        labelPlane.position = [0, -Self.cardSize / 2 - 0.11, 0.002]
        labelPlane.isEnabled = false
        card.addChild(labelPlane)

        let line1 = entry.title
        let line2 = entry.subtitle
        let line3 = entry.tertiary
        Task { [weak labelPlane] in
            let cgImage: CGImage? = await Task.detached(priority: .utility) {
                Self.renderCardLabelImage(line1: line1, line2: line2, line3: line3)
            }.value
            guard let cgImage, let labelPlane,
                  let tex = try? await TextureResource(image: cgImage, options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)) else { return }
            var mat = UnlitMaterial()
            mat.color = .init(tint: .white, texture: .init(tex))
            // Clean hardware alpha-cutout on high-res white text (zero outline, zero shadow halo, zero box!).
            mat.opacityThreshold = 0.28
            labelPlane.model?.materials = [mat]
            labelPlane.isEnabled = true
        }

        if let badge = entry.badge {
            let badgeSize: Float = 0.1
            let plate = ModelEntity(
                mesh: Self.badgePlateMesh,
                materials: [UnlitMaterial(color: UIColor(white: 0.05, alpha: 1))]
            )
            plate.position = [-Self.cardSize / 2 + badgeSize * 0.75, -Self.cardSize / 2 + badgeSize * 0.75, 0.003]
            let badgeMesh = badgeMeshCache[badge] ?? {
                let mesh = MeshResource.generateText(
                    badge,
                    extrusionDepth: 0,
                    font: .systemFont(ofSize: 0.05, weight: .bold),
                    containerFrame: CGRect(x: -Double(badgeSize) / 2, y: -0.032, width: Double(badgeSize), height: 0.065),
                    alignment: .center,
                    lineBreakMode: .byClipping
                )
                badgeMeshCache[badge] = mesh
                return mesh
            }()
            let number = ModelEntity(mesh: badgeMesh, materials: [UnlitMaterial(color: .white)])
            number.position = [0, 0, 0.001]
            plate.addChild(number)
            card.addChild(plate)
        }

        Task { [weak self, weak card] in
            guard let self, let card else { return }
            await self.applyTexture(urlString: entry.artworkURL, to: card, cardKey: entry.key)
        }
        return card
    }

    private nonisolated static func renderCardLabelImage(line1: String, line2: String, line3: String) -> CGImage? {
        let width: CGFloat = 768
        let height: CGFloat = 224
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { _ in
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            style.lineBreakMode = .byTruncatingTail

            var lines: [(text: String, font: UIFont, color: UIColor)] = []
            if !line1.isEmpty {
                lines.append((line1, .systemFont(ofSize: 48, weight: .bold), .white))
            }
            if !line2.isEmpty {
                lines.append((line2, .systemFont(ofSize: 36, weight: .semibold), UIColor(white: 0.86, alpha: 1.0)))
            }
            if !line3.isEmpty {
                lines.append((line3, .systemFont(ofSize: 33, weight: .medium), UIColor(white: 0.72, alpha: 1.0)))
            }

            let lineHeights: [CGFloat] = lines.map { $0.font.lineHeight + 5 }
            let totalH = lineHeights.reduce(0, +)
            var y = max(6, (height - totalH) * 0.5)
            for (idx, item) in lines.enumerated() {
                // Clean pure SF Pro typography (no stroke outline or hard-clipped drop shadow).
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: item.font,
                    .foregroundColor: item.color,
                    .paragraphStyle: style
                ]
                let rect = CGRect(x: 16, y: y, width: width - 32, height: lineHeights[idx])
                (item.text as NSString).draw(in: rect, withAttributes: attrs)
                y += lineHeights[idx]
            }
        }
        return image.cgImage
    }

    private func applyTexture(urlString: String, to entity: ModelEntity, cardKey: String) async {
        guard !urlString.isEmpty else { return }
        if let cached = textureCache[urlString] {
            entity.model?.materials = [Self.texturedMaterial(cached)]
            cardArtworkURLByKey[cardKey] = urlString
            return
        }
        let loadTask: Task<TextureResource?, Never>
        if let existing = inFlightTextures[urlString] {
            loadTask = existing
        } else {
            let started = CACurrentMediaTime()
            let task = Task<TextureResource?, Never> {
                let decoded: CGImage? = await Task.detached(priority: .utility) {
                    guard let url = URL(string: urlString),
                          let data = try? await URLSession.shared.data(from: url).0 else { return nil }
                    return UIImage(data: data)?.preparingForDisplay()?.cgImage
                }.value
                guard let cgImage = decoded,
                      let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)) else { return nil }
                PerfMonitor.shared.recordAsync("card art load", seconds: CACurrentMediaTime() - started)
                return texture
            }
            inFlightTextures[urlString] = task
            loadTask = task
        }

        let texture = await loadTask.value
        if inFlightTextures[urlString] == loadTask {
            inFlightTextures[urlString] = nil
        }
        guard let texture else { return }
        if textureCache.count >= Self.textureCacheLimit {
            // Preserve currently visible ring textures so switching playlists doesn't trigger a full re-upload wave.
            let activeURLs = Set(ringEntries.map(\.artworkURL))
            textureCache = textureCache.filter { activeURLs.contains($0.key) }
            if textureCache.count >= Self.textureCacheLimit {
                textureCache.removeAll(keepingCapacity: true)
            }
        }
        textureCache[urlString] = texture
        entity.model?.materials = [Self.texturedMaterial(texture)]
        cardArtworkURLByKey[cardKey] = urlString
    }

    // MARK: Now Playing artwork, vinyl tint, floor glow, and 2-sphere sky

    func updateArtwork(_ image: UIImage?) {
        guard let image, let cgImage = image.cgImage else { return }

        let target = PerfMonitor.shared.measure("artwork palette") { Self.vividPalette(of: cgImage, count: 3) }

        // 1. Sync particle visualizer hues to the album's vivid palette.
        visualizer?.setPalette(target)

        // 2. Tint the 3D vinyl center label to the album's primary vivid color.
        if let primary = target.first {
            vinylLabel.model?.materials = [
                UnlitMaterial(color: UIColor(red: CGFloat(primary.x), green: CGFloat(primary.y), blue: CGFloat(primary.z), alpha: 1))
            ]
        }

        // 3. Crossfade sky with a SINGLE texture upload on the standby sphere.
        crossfadeSky(to: target)

        // 4. Refresh the radial floor glow to match.
        updateFloorGlow(palette: target)

        // 5. Crossfade crisp cover art smoothly onto the 3D stage sleeve.
        artworkGeneration += 1
        let generation = artworkGeneration
        let started = CACurrentMediaTime()
        Task { [weak self] in
            guard let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color, mipmapsMode: .allocateAndGenerateAll)),
                  let self, generation == self.artworkGeneration else { return }
            PerfMonitor.shared.recordAsync("cover texture", seconds: CACurrentMediaTime() - started)
            // If a previous fade was mid-flight, commit it to artworkPlane first so it never flashes back.
            if self.artworkFadeProgress != nil, let prevMats = self.artworkNext.model?.materials {
                self.artworkPlane.model?.materials = prevMats
            }
            self.artworkNext.model?.materials = [Self.texturedMaterial(texture)]
            self.artworkNext.components.set(OpacityComponent(opacity: 0))
            self.artworkNext.isEnabled = true
            self.artworkFadeProgress = 0
            self.stageScaleSettle = 0.965
        }
    }

    private static func texturedMaterial(_ texture: TextureResource) -> UnlitMaterial {
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        return material
    }

    /// Upload the new song's sky texture ONCE to `skyNext` and crossfade it over `skyCurrent`.
    private func crossfadeSky(to palette: [SIMD3<Float>]) {
        lastSkyPalette = palette
        skyRedrawGeneration += 1
        let generation = skyRedrawGeneration
        guard let image = Self.environmentImage(palette: palette, darkVoid: skyUsesDarkVoid) else { return }
        let started = CACurrentMediaTime()
        Task { [weak self] in
            guard let texture = try? await TextureResource(image: image, options: .init(semantic: .color)),
                  let self, generation == self.skyRedrawGeneration else { return }
            PerfMonitor.shared.recordAsync("sky texture", seconds: CACurrentMediaTime() - started)
            // Commit any mid-flight sky fade so rapid track skips never flash back to an older sky.
            if self.skyFadeProgress != nil, let prevMats = self.skyNext.model?.materials {
                self.skyCurrent.model?.materials = prevMats
            }
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.faceCulling = .front
            self.skyNext.model?.materials = [material]
            self.skyNext.scale = SIMD3(repeating: 0.98)
            self.skyNext.components.set(OpacityComponent(opacity: 0))
            self.skyNext.isEnabled = true
            self.skyFadeProgress = 0
        }
    }

    private func updateFloorGlow(palette: [SIMD3<Float>]) {
        floorGlowGeneration += 1
        let generation = floorGlowGeneration
        guard let image = Self.floorGlowImage(palette: palette) else { return }
        Task { [weak self] in
            guard let texture = try? await TextureResource(image: image, options: .init(semantic: .color)),
                  let self, generation == self.floorGlowGeneration else { return }
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.blending = .transparent(opacity: 0.65)
            self.floorGlow.model?.materials = [material]
        }
    }

    /// Radial-faded 64×64 floor disc texture tinted by the song's palette (transparent at edges).
    private static func floorGlowImage(palette: [SIMD3<Float>]) -> CGImage? {
        let size = 64
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let c0 = palette.first ?? SIMD3(0.35, 0.45, 0.9)
        let c1 = palette.count > 1 ? palette[1] : c0
        let half = Float(size - 1) * 0.5
        for y in 0..<size {
            for x in 0..<size {
                let dx = (Float(x) - half) / half
                let dy = (Float(y) - half) / half
                let r = sqrt(dx * dx + dy * dy)
                let falloff = max(0, 1 - r)
                let ringAccent = exp(-pow((r - 0.52) / 0.16, 2)) * 0.35
                let alpha = min(max(falloff * falloff * 0.72 + ringAccent * 0.4, 0), 1)
                let color = (c0 * (1 - r * 0.5) + c1 * (r * 0.5)) * (0.42 + ringAccent)
                // Premultiply RGB by alpha for CGImageAlphaInfo.premultipliedLast.
                let i = (y * size + x) * 4
                pixels[i] = UInt8(min(max(color.x * alpha, 0), 1) * 255)
                pixels[i + 1] = UInt8(min(max(color.y * alpha, 0), 1) * 255)
                pixels[i + 2] = UInt8(min(max(color.z * alpha, 0), 1) * 255)
                pixels[i + 3] = UInt8(alpha * 255)
            }
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8,
                bytesPerRow: size * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )?.makeImage()
        }
    }

    /// Lightweight 360-star overhead zenith dome (single static LowLevelMesh, near-zero GPU cost).
    private static func makeStarDomeEntity() -> ModelEntity? {
        struct StarVertex { var position: SIMD3<Float>; var normal: SIMD3<Float> }
        let starCount = 360
        let tetra: [SIMD3<Float>] = [
            SIMD3(1, 1, 1), SIMD3(-1, -1, 1), SIMD3(-1, 1, -1), SIMD3(1, -1, -1)
        ].map { simd_normalize($0) }
        let tetraIdx: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2]

        var desc = LowLevelMesh.Descriptor()
        desc.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: MemoryLayout<StarVertex>.offset(of: \.position)!),
            .init(semantic: .normal, format: .float3, offset: MemoryLayout<StarVertex>.offset(of: \.normal)!)
        ]
        desc.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<StarVertex>.stride)]
        desc.vertexCapacity = starCount * tetra.count
        desc.indexCapacity = starCount * tetraIdx.count
        desc.indexType = .uint32

        guard let mesh = try? LowLevelMesh(descriptor: desc) else { return nil }
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let verts = raw.bindMemory(to: StarVertex.self)
            for s in 0..<starCount {
                let theta = Float.random(in: 0..<(2 * .pi))
                let elev = Float.random(in: 0.24...1.52)
                let r = Float.random(in: 19...26)
                let center = SIMD3<Float>(cos(elev) * sin(theta) * r, sin(elev) * r, -cos(elev) * cos(theta) * r)
                let size = Float.random(in: 0.035...0.085)
                let base = s * tetra.count
                for (k, c) in tetra.enumerated() {
                    verts[base + k] = StarVertex(position: center + c * size, normal: c)
                }
            }
        }
        mesh.withUnsafeMutableIndices { raw in
            let indices = raw.bindMemory(to: UInt32.self)
            for s in 0..<starCount {
                let vBase = UInt32(s * tetra.count)
                let iBase = s * tetraIdx.count
                for (k, idx) in tetraIdx.enumerated() {
                    indices[iBase + k] = vBase + idx
                }
            }
        }
        let bounds = BoundingBox(min: SIMD3(-28, 0, -28), max: SIMD3(28, 28, 28))
        mesh.parts.replaceAll([LowLevelMesh.Part(indexCount: starCount * tetraIdx.count, topology: .triangle, bounds: bounds)])
        guard let resource = try? MeshResource(from: mesh) else { return nil }
        var mat = UnlitMaterial(color: .white)
        mat.blending = .transparent(opacity: 0.55)
        return ModelEntity(mesh: resource, materials: [mat])
    }

    /// Equirectangular sky texture from a palette: deep micro-OLED nebula void when the Metal
    /// visualizer is active (so additive Fresnel glow, particles, and white text pop with high contrast),
    /// or full vivid album gradient when the visualizer is off.
    private static func environmentImage(palette: [SIMD3<Float>], darkVoid: Bool) -> CGImage? {
        let p0 = palette.first ?? defaultPalette[0]
        let p1 = palette.count > 1 ? palette[1] : p0
        let p2 = palette.count > 2 ? palette[2] : p1
        let dim: Float = darkVoid ? 0.09 : 0.72
        let width = 64, height = 32
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let v = Float(y) / Float(height - 1) // 0 = zenith, 1 = nadir
            for x in 0..<width {
                let angle = Float(x) / Float(width) * 2 * .pi
                let around = 0.5 + 0.5 * cos(angle) // seamless at the wrap
                let horizon = (p0 * around + p1 * (1 - around)) * dim
                let color: SIMD3<Float>
                if v < 0.5 {
                    let t = v / 0.5
                    color = (p2 * dim * 0.45) * (1 - t) + horizon * t
                } else {
                    let t = (v - 0.5) / 0.5
                    color = horizon * (1 - t * (darkVoid ? 0.65 : 0.25))
                }
                let i = (y * width + x) * 4
                pixels[i] = UInt8(min(max(color.x, 0), 1) * 255)
                pixels[i + 1] = UInt8(min(max(color.y, 0), 1) * 255)
                pixels[i + 2] = UInt8(min(max(color.z, 0), 1) * 255)
            }
        }
        return pixels.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )?.makeImage()
        }
    }

    /// The `count` most vivid colours of a 12×12 downsample (distinct hues preferred), each lifted to a
    /// minimum brightness.
    private static func vividPalette(of cgImage: CGImage, count: Int) -> [SIMD3<Float>] {
        let side = 12
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        let fallback: [SIMD3<Float>] = [SIMD3(0.35, 0.45, 0.9), SIMD3(0.7, 0.35, 0.8), SIMD3(0.3, 0.7, 0.8)]
        guard drawn else { return Array(fallback.prefix(count)) }

        struct Candidate { let rgb: SIMD3<Float>; let hue: CGFloat; let brightness: Float; let score: Float }
        var candidates: [Candidate] = []
        for i in 0..<(side * side) {
            let rgb = SIMD3<Float>(Float(pixels[i * 4]), Float(pixels[i * 4 + 1]), Float(pixels[i * 4 + 2])) / 255
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
                .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            candidates.append(Candidate(
                rgb: rgb, hue: hue, brightness: Float(brightness),
                score: Float(brightness) * (0.4 + 0.6 * Float(saturation))
            ))
        }
        let bright = candidates.filter { $0.brightness >= 0.5 }
        if bright.count >= count { candidates = bright }
        candidates.sort { $0.score > $1.score }

        var picked: [Candidate] = []
        for candidate in candidates where picked.count < count {
            let distinct = picked.allSatisfy { other in
                let d = abs(candidate.hue - other.hue)
                return min(d, 1 - d) > 0.08
            }
            if distinct { picked.append(candidate) }
        }
        for candidate in candidates where picked.count < count { picked.append(candidate) }

        return picked.map { candidate in
            let peak = max(candidate.rgb.x, candidate.rgb.y, candidate.rgb.z)
            let minimumPeak: Float = 0.55
            return peak < minimumPeak ? candidate.rgb * (minimumPeak / max(peak, 0.05)) + SIMD3(repeating: peak < 0.05 ? 0.2 : 0) : candidate.rgb
        }
    }
}
