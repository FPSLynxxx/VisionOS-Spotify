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
    @State private var ringDragStart: Float?
    /// What the current drag on a ring card is doing; decided by its first few centimetres of travel.
    @State private var dragMode: DragMode = .undecided
    @State private var dragStartHand: SIMD3<Float>?

    private enum DragMode { case undecided, spin, grab, movePanel }

    private static let ringItemLimit = 40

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
            updateSubscription = content.subscribe(to: SceneEvents.Update.self) { event in
                MainActor.assumeIsolated {
                    scene.tick(deltaTime: Float(event.deltaTime), isPlaying: model.isPlaying)
                }
            }
        } update: { _, _ in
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
                    Task { await dismissImmersiveSpace() }
                }
            }
            Attachment(id: "profiler") {
                if model.immersiveShowsProfiler {
                    PerfOverlay()
                }
            }
            Attachment(id: "lyrics") {
                if model.immersiveShowsLyrics {
                    ImmersiveLyricsView(model: model)
                }
            }
        }
        .gesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    if let key = scene.ringKey(for: value.entity) { playRingKey(key) }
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
                        // Pulling toward you (the ring centre) grabs the song; sideways spins the ring.
                        let inward = simd_length(SIMD2(start.x, start.z)) - simd_length(SIMD2(hand.x, hand.z))
                        let sideways = simd_length(SIMD2(delta.x, delta.z)) - abs(inward)
                        if inward > 0.02 && inward > sideways {
                            dragMode = .grab
                            scene.beginGrab(value.entity, hand: start)
                        } else {
                            dragMode = .spin
                        }
                    }
                    switch dragMode {
                    case .grab:
                        scene.moveGrab(hand: hand)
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
                        let hand = value.convert(value.location3D, from: .local, to: .scene)
                        let predicted = value.convert(value.predictedEndLocation3D, from: .local, to: .scene)
                        if let key = scene.endGrab(hand: hand, predictedEnd: predicted) {
                            Task {
                                // Let the card land on the marker before the song changes.
                                try? await Task.sleep(for: .milliseconds(350))
                                playRingKey(key)
                            }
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
            if model.immersiveShowsProfiler {
                PerfMonitor.shared.startMainThreadWatchdog()
            }
            scene.updateRing(entries: Self.ringEntries(model.ringContext))
            scene.focusSong(title: model.playback.title)
            scene.updateArtwork(model.artworkImage)
        }
        .onDisappear {
            model.isImmersiveOpen = false
            PerfMonitor.shared.stopMainThreadWatchdog()
            updateSubscription?.cancel()
            updateSubscription = nil
        }
        .onChange(of: model.immersiveShowsProfiler) { _, enabled in
            if enabled {
                PerfMonitor.shared.startMainThreadWatchdog()
            } else {
                PerfMonitor.shared.stopMainThreadWatchdog()
            }
        }
        .onChange(of: model.ringContext) { _, context in
            scene.updateRing(entries: Self.ringEntries(context))
        }
        .onChange(of: model.playback.title) { _, title in
            scene.focusSong(title: title)
        }
        .onChange(of: model.artworkImage) { _, image in
            scene.updateArtwork(image)
        }
        .onImmersionChange { _, context in
            // The Digital Crown amount (0…1) fades the artwork environment in linearly.
            scene.setImmersionAmount(context.amount ?? 1)
        }
        .task {
            await placeAtEyeLevel()
        }
    }

    /// Read the head height once from world tracking (no permission needed in an immersive space)
    /// so the ring top and the player sit at eye level whether sitting or standing.
    private func placeAtEyeLevel() async {
        let session = ARKitSession()
        let worldTracking = WorldTrackingProvider()
        do {
            try await session.run([worldTracking])
        } catch {
            model.debugLog("World tracking unavailable: \(error)")
            return
        }
        defer { session.stop() }
        for _ in 0..<50 {
            guard !Task.isCancelled else { return }
            if let device = worldTracking.queryDeviceAnchor(atTimestamp: CACurrentMediaTime()) {
                let eyeHeight = device.originFromAnchorTransform.columns.3.y
                model.debugLog("Eye height: \(String(format: "%.2f", eyeHeight)) m")
                scene.layout(eyeHeight: eyeHeight)
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func playRingKey(_ key: String) {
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
                artworkURL: track.artworkURL.isEmpty ? context.fallbackArtworkURL : track.artworkURL,
                // Album rows share the album cover, so number them (aria-rowindex 1 is the header row).
                badge: track.artworkURL.isEmpty ? String(max(track.rowIndex - 1, 1)) : nil
            )
        }
    }
}

/// Floating synced lyrics panel beside the giant 3D vinyl stage.
private struct ImmersiveLyricsView: View {
    @ObservedObject var model: SpotifyWebViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Lyrics", systemImage: "quote.bubble.fill")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white.opacity(0.92))
                Spacer()
                Button {
                    model.immersiveShowsLyrics = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
            }

            if !model.playback.hasLyrics {
                Text("No synced lyrics for this track")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.playback.lyricsLines.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    Text("Loading lyrics…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(model.playback.lyricsLines.enumerated()), id: \.offset) { idx, line in
                                let isActive = idx == model.playback.activeLyricIndex
                                let isPast = model.playback.activeLyricIndex >= 0 && idx < model.playback.activeLyricIndex
                                Button {
                                    model.seekToLyric(index: idx)
                                } label: {
                                    Text(line.isEmpty ? "♪" : line)
                                        .font(isActive ? .title2.weight(.bold) : .headline.weight(.semibold))
                                        .foregroundStyle(
                                            isActive
                                                ? Color.white
                                                : (isPast ? Color.white.opacity(0.36) : Color.white.opacity(0.68))
                                        )
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.vertical, 3)
                                }
                                .buttonStyle(.plain)
                                .hoverEffect(.highlight)
                                .id(idx)
                            }
                        }
                        .padding(.vertical, 16)
                    }
                    .onChange(of: model.playback.activeLyricIndex) { _, newIndex in
                        guard newIndex >= 0 else { return }
                        withAnimation(.easeInOut(duration: 0.35)) {
                            proxy.scrollTo(newIndex, anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(24)
        .frame(width: 440, height: 500)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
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
                Text(model.playback.artist.isEmpty ? "Spotify" : model.playback.artist)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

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
                transportButton(model.isPlaying ? "pause.fill" : "play.fill", prominent: true) { model.togglePlayPause() }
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

            // Feature Toggles + Visualizer Style
            HStack(spacing: 8) {
                Toggle(isOn: $model.immersiveShowsRing) { Label("Ring", systemImage: "circle.dashed") }
                Toggle(isOn: $model.immersiveShowsStage) { Label("Stage", systemImage: "opticaldisc") }
                Toggle(isOn: $model.immersiveShowsLyrics) { Label("Lyrics", systemImage: "quote.bubble") }
                Toggle(isOn: $model.immersiveShowsVisualizer) {
                    Label(model.immersiveVisualizerMode == .drift ? "Drift" : "Rings", systemImage: "sparkles")
                }
                if model.immersiveShowsVisualizer {
                    Button {
                        model.immersiveVisualizerMode = model.immersiveVisualizerMode == .spectrum ? .drift : .spectrum
                    } label: {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .frame(width: 36, height: 36)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .help("Switch Visualizer Style (Spectrum Rings / Ambient Drift)")
                }
                Toggle(isOn: $model.immersiveShowsProfiler) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                }
                .help("Performance Profiler")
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
                .foregroundStyle(snapshot.hitchesLastMinute > 0 ? .orange : .secondary)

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
    private let floorGlow: ModelEntity
    private let visualizerAnchor = Entity()

    // Zero-hitch 2-sphere sky crossfade: upload new song's 64×32 texture ONCE to the standby sphere,
    // fade its OpacityComponent 0 → 1 over 1.8s, then promote it to opaque and hide the old sphere.
    private let skyRoot = Entity()
    private var skyCurrent: ModelEntity
    private var skyNext: ModelEntity
    private var skyFadeProgress: Float?
    private var skyRedrawGeneration = 0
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

    // Grab and toss
    private var grabbedKey: String?
    private var grabOffset: SIMD3<Float> = .zero
    private var holdAnchor: SIMD3<Float> = .zero
    private var holdStart: Float = 0
    private var isArmed = false
    /// Outline left in the ring where the held card belongs.
    private let slotOutline = Entity()
    /// Glow behind a held card once it has been held still long enough to throw.
    private let armedGlow: ModelEntity
    private static let holdToArm: Float = 0.42
    private static let slideDuration: TimeInterval = 0.28

    private var visualizer: SpectrumRingsVisualizer?
    private var cardsByKey: [String: ModelEntity] = [:]
    private var textureCache: [String: TextureResource] = [:]
    private var inFlightTextures: [String: Task<TextureResource?, Never>] = [:]
    private var badgeMeshCache: [String: MeshResource] = [:]
    private static let textureCacheLimit = 80
    private var artworkPlane: ModelEntity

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

    struct RingEntry: Equatable {
        let key: String
        let title: String
        let artworkURL: String
        /// Track number shown on the card when it has no art of its own (album tracklists share one cover).
        let badge: String?
    }

    init() {
        // Two identical inverted spheres for single-upload, zero-hitch sky crossfades (skyNext scales to 0.98 inside skyCurrent).
        var skyMaterial = UnlitMaterial(color: UIColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1))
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
        let sleeveBack = ModelEntity(
            mesh: .generateBox(width: 1.32, height: 1.32, depth: 0.026, cornerRadius: 0.04),
            materials: [UnlitMaterial(color: UIColor(white: 0.08, alpha: 1))]
        )
        sleeveBack.position = [0, 0, -0.015]
        artworkPlane = ModelEntity(
            mesh: .generatePlane(width: 1.3, height: 1.3, cornerRadius: 0.06),
            materials: [UnlitMaterial(color: UIColor(white: 0.15, alpha: 1))]
        )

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
        vinylRoot.position = [0, 0, -0.028]

        stageContent.addChild(vinylRoot)
        stageContent.addChild(sleeveBack)
        stageContent.addChild(artworkPlane)
        stage.addChild(stageContent)

        var indicatorMaterial = UnlitMaterial(color: UIColor(red: 0.114, green: 0.725, blue: 0.329, alpha: 1))
        indicatorMaterial.blending = .transparent(opacity: 1.0)
        ringIndicator = ModelEntity(
            mesh: .generatePlane(width: Self.cardSize + 0.05, height: Self.cardSize + 0.05, cornerRadius: 0.04),
            materials: [indicatorMaterial]
        )
        ringIndicator.position = [0, 0, -0.004]

        var glowMaterial = UnlitMaterial(color: UIColor(white: 1, alpha: 1))
        glowMaterial.blending = .transparent(opacity: 0.75)
        armedGlow = ModelEntity(
            mesh: .generatePlane(width: Self.cardSize + 0.08, height: Self.cardSize + 0.08, cornerRadius: 0.05),
            materials: [glowMaterial]
        )
        armedGlow.position = [0, 0, -0.006]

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
        root.addChild(skyRoot)

        root.addChild(floorGlow)
        root.addChild(ringRoot)
        root.addChild(stage)
        root.addChild(lyricsAnchor)
        layout(eyeHeight: eyeHeight)

        // Rings are centred on the user at floor level.
        root.addChild(visualizerAnchor)
        do {
            let viz = try SpectrumRingsVisualizer()
            visualizer = viz
            visualizerAnchor.addChild(viz.root)
            visualizerStatus = "visualizer ready"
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

    /// Floating spatial lyrics attachment positioned cleanly to the left of the stage cover.
    func attachStageLyrics(_ entity: Entity) {
        lyricsAnchor.addChild(entity)
        layout(eyeHeight: eyeHeight)
    }

    /// Ring card tops and the control panel's top line up with the eyes; the big cover sits just above.
    func layout(eyeHeight: Float) {
        self.eyeHeight = eyeHeight
        ringRoot.position = [0, eyeHeight - Self.cardSize / 2, 0]
        if !panelMoved {
            panelRoot.position = [0, eyeHeight - Self.cardSize - 0.1 - Self.panelHeight / 2, -1.35]
        }
        // Big cover sits on top of the ring, just above the front (playing) card.
        let stageSize: Float = 0.9
        stage.scale = SIMD3(repeating: stageSize / 1.3)
        stage.position = [0, eyeHeight + 0.12 + stageSize / 2, -ringRadius]

        // Floating lyrics angle gently toward the user on the left side of the stage.
        lyricsAnchor.position = [-1.18, eyeHeight + 0.12 + stageSize / 2, -ringRadius + 0.35]
        lyricsAnchor.orientation = simd_quatf(angle: 0.32, axis: [0, 1, 0])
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

    func setImmersionAmount(_ amount: Double) {
        if amount >= 0.999 {
            skyRoot.components.remove(OpacityComponent.self)
            floorGlow.isEnabled = true
        } else {
            let clamped = Float(max(amount, 0))
            skyRoot.components.set(OpacityComponent(opacity: clamped))
            floorGlow.isEnabled = clamped > 0.05
        }
    }

    func setVisible(ring: Bool, stage showStage: Bool, visualizer showVisualizer: Bool, lyrics showLyrics: Bool, visualizerMode: SpectrumRingsVisualizer.Mode) {
        ringRoot.isEnabled = ring
        stage.isEnabled = showStage
        visualizerAnchor.isEnabled = showVisualizer
        lyricsAnchor.isEnabled = showLyrics
        visualizer?.mode = visualizerMode
    }

    func tick(deltaTime: Float, isPlaying: Bool) {
        let perf = PerfMonitor.shared
        perf.recordFrame(deltaTime: Double(deltaTime))
        if !loggedFirstTick {
            loggedFirstTick = true
            log("Immersive frame loop running (visualizer enabled: \(visualizerAnchor.isEnabled))")
        }
        if visualizerAnchor.isEnabled, let visualizer {
            perf.measure("particles") { visualizer.update(deltaTime: deltaTime, isPlaying: isPlaying) }
        }
        time += deltaTime

        // Levitating 3D vinyl stage animation
        if stage.isEnabled {
            stageContent.position.y = sin(time * 1.1) * 0.018
            let targetSlide: Float = isPlaying ? 1.0 : 0.0
            vinylSlide += (targetSlide - vinylSlide) * min(1, deltaTime * 4.0)
            vinylRoot.position.x = vinylSlide * 0.44
            if isPlaying {
                vinylSpinAngle -= deltaTime * 1.15 // ~33⅓ RPM visual feel
                vinylRoot.orientation = simd_quatf(angle: vinylSpinAngle, axis: [0, 0, 1])
            }
        }

        if ringRoot.isEnabled {
            displayedRingAngle += (ringAngle - displayedRingAngle) * min(1, deltaTime * 6)
            ringRoot.orientation = simd_quatf(angle: displayedRingAngle, axis: [0, 1, 0])
            if ringIndicator.parent != nil {
                ringIndicator.components.set(OpacityComponent(opacity: 0.55 + 0.35 * sin(time * 3)))
            }
            armHeldCardIfReady()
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
        guard keys != builtKeys, Set(keys) != Set(builtKeys) else { return }
        PerfMonitor.shared.mark("ring rebuilt (\(entries.count) songs)")

        PerfMonitor.shared.measure("ring rebuild") {
            for child in Array(ringRoot.children) { child.removeFromParent() }
            if let key = grabbedKey { cardsByKey[key]?.removeFromParent() }
            grabbedKey = nil
            isArmed = false
            cardsByKey = cardsByKey.filter { keys.contains($0.key) }
            ringEntries = entries
            builtKeys = keys
            focusedKey = nil
            let count = Float(max(entries.count, 1))
            ringRadius = max(Self.minRingRadius, count * Self.cardPitch / (2 * .pi))
            ringIsFullCircle = count * Self.cardPitch >= 2 * .pi * ringRadius - 0.001
            ringStep = ringIsFullCircle ? 2 * .pi / count : Self.cardPitch / ringRadius
            for entry in entries {
                let card = cardsByKey[entry.key] ?? makeCard(for: entry)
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

    /// Slot of card `index`, in ring coordinates: facing the centre, tilted back slightly.
    private func slotTransform(index: Int, scale: Float) -> Transform {
        let angle = cardAngle(index: index)
        return Transform(
            scale: SIMD3(repeating: scale),
            rotation: simd_quatf(angle: -angle, axis: [0, 1, 0]) * simd_quatf(angle: -0.08, axis: [1, 0, 0]),
            translation: [sin(angle) * ringRadius, 0, -cos(angle) * ringRadius]
        )
    }

    private func layoutCards(animated: Bool) {
        for (index, entry) in ringEntries.enumerated() {
            guard let card = cardsByKey[entry.key], card.parent === ringRoot else { continue }
            let slot = slotTransform(index: index, scale: entry.key == focusedKey ? 1.1 : 1)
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

    /// Turn the ring so the playing song's card is straight ahead, enlarge it and frame it.
    func focusSong(title: String) {
        focusedTitle = title
        guard let index = ringEntries.firstIndex(where: { $0.title == title }) else {
            ringIndicator.removeFromParent()
            return
        }
        let entry = ringEntries[index]
        guard entry.key != focusedKey, let card = cardsByKey[entry.key] else { return }
        if let previous = focusedKey.flatMap({ cardsByKey[$0] }), previous.parent === ringRoot { previous.scale = .one }
        focusedKey = entry.key
        PerfMonitor.shared.mark("song → \(title)")
        if card.parent === ringRoot { card.scale = SIMD3(repeating: 1.1) }
        card.addChild(ringIndicator)

        let target = cardAngle(index: index)
        let turns = ((ringAngle - target) / (2 * .pi)).rounded()
        ringAngle = target + turns * 2 * .pi
    }

    // MARK: Grab, hold, toss

    func beginGrab(_ entity: Entity, hand: SIMD3<Float>) {
        guard grabbedKey == nil, let key = ringKey(for: entity), let card = cardsByKey[key] else { return }
        grabbedKey = key
        slotOutline.transform = Transform(rotation: card.orientation, translation: card.position)
        ringRoot.addChild(slotOutline)
        card.setParent(root, preservingWorldTransform: true)
        card.scale = SIMD3(repeating: 1.14)
        grabOffset = card.position - hand
        holdAnchor = hand
        holdStart = time
        isArmed = false
    }

    func moveGrab(hand: SIMD3<Float>) {
        guard let key = grabbedKey, let card = cardsByKey[key] else { return }
        let position = hand + grabOffset
        card.position = position
        card.orientation = simd_quatf(angle: atan2(-position.x, -position.z), axis: [0, 1, 0])
        if !isArmed && simd_distance(hand, holdAnchor) > 0.06 {
            holdAnchor = hand
            holdStart = time
        }
    }

    /// Pulled at least 30 cm out of the ring and held steady for 0.42s: smoothly ramps up, then arms to throw.
    private func armHeldCardIfReady() {
        guard let key = grabbedKey, !isArmed, let card = cardsByKey[key],
              simd_length(SIMD2(card.position.x, card.position.z)) < ringRadius - 0.30 else { return }
        let charge = min(1, max(0, (time - holdStart) / Self.holdToArm))
        card.scale = SIMD3(repeating: 1.14 + 0.14 * charge)
        guard charge >= 1 else { return }
        isArmed = true
        card.scale = SIMD3(repeating: 1.32)
        card.addChild(armedGlow)
    }

    func endGrab(hand: SIMD3<Float>, predictedEnd: SIMD3<Float>) -> String? {
        guard let key = grabbedKey, let card = cardsByKey[key] else { return nil }
        grabbedKey = nil
        slotOutline.removeFromParent()
        armedGlow.removeFromParent()

        let marker = ringRoot.position + SIMD3<Float>(0, 0, -ringRadius)
        let throwVector = predictedEnd - hand
        let toMarker = marker - card.position
        let tossed = isArmed
            && simd_length(throwVector) > 0.14
            && simd_length(toMarker) > 0.001
            && simd_dot(simd_normalize(throwVector), simd_normalize(toMarker)) > 0.55
        isArmed = false

        card.setParent(ringRoot, preservingWorldTransform: true)
        if tossed, let from = ringEntries.firstIndex(where: { $0.key == key }) {
            let front = frontIndex
            let entry = ringEntries.remove(at: from)
            ringEntries.insert(entry, at: min(front, ringEntries.count))
            let target = cardAngle(index: front)
            let turns = ((ringAngle - target) / (2 * .pi)).rounded()
            ringAngle = target + turns * 2 * .pi
        }
        layoutCards(animated: true)
        return tossed ? key : nil
    }

    private func makeCard(for entry: RingEntry) -> ModelEntity {
        let card = ModelEntity(
            mesh: .generatePlane(width: Self.cardSize, height: Self.cardSize, cornerRadius: 0.025),
            materials: [UnlitMaterial(color: UIColor(white: 0.2, alpha: 1))]
        )
        card.name = entry.key
        card.components.set(InputTargetComponent())
        card.components.set(CollisionComponent(shapes: [.generateBox(width: Self.cardSize, height: Self.cardSize, depth: 0.01)]))
        card.components.set(HoverEffectComponent())

        let labelHeight: Float = 0.05
        let label = ModelEntity(
            mesh: .generateText(
                entry.title,
                extrusionDepth: 0,
                font: .systemFont(ofSize: 0.026, weight: .semibold),
                containerFrame: CGRect(x: -Double(Self.cardSize) / 2, y: 0, width: Double(Self.cardSize), height: Double(labelHeight)),
                alignment: .center,
                lineBreakMode: .byTruncatingTail
            ),
            materials: [UnlitMaterial(color: .white)]
        )
        label.position = [0, -Self.cardSize / 2 - labelHeight - 0.01, 0.002]
        card.addChild(label)

        if let badge = entry.badge {
            let badgeSize: Float = 0.1
            let plate = ModelEntity(
                mesh: .generatePlane(width: badgeSize, height: badgeSize, cornerRadius: badgeSize / 2),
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

        Task { await applyTexture(urlString: entry.artworkURL, to: card) }
        return card
    }

    private func applyTexture(urlString: String, to entity: ModelEntity) async {
        guard !urlString.isEmpty else { return }
        if let cached = textureCache[urlString] {
            entity.model?.materials = [Self.texturedMaterial(cached)]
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
                      let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color)) else { return nil }
                PerfMonitor.shared.recordAsync("card art load", seconds: CACurrentMediaTime() - started)
                return texture
            }
            inFlightTextures[urlString] = task
            loadTask = task
        }

        let texture = await loadTask.value
        inFlightTextures[urlString] = nil
        guard let texture else { return }
        if textureCache.count >= Self.textureCacheLimit {
            textureCache.removeAll(keepingCapacity: true)
        }
        textureCache[urlString] = texture
        entity.model?.materials = [Self.texturedMaterial(texture)]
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

        // 5. Upload crisp cover art texture to the 3D stage sleeve.
        let started = CACurrentMediaTime()
        Task {
            guard let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color)) else { return }
            PerfMonitor.shared.recordAsync("cover texture", seconds: CACurrentMediaTime() - started)
            artworkPlane.model?.materials = [Self.texturedMaterial(texture)]
        }
    }

    private static func texturedMaterial(_ texture: TextureResource) -> UnlitMaterial {
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        return material
    }

    /// Upload the new song's sky texture ONCE to `skyNext` and crossfade it over `skyCurrent`.
    private func crossfadeSky(to palette: [SIMD3<Float>]) {
        skyRedrawGeneration += 1
        let generation = skyRedrawGeneration
        guard let image = Self.environmentImage(palette: palette) else { return }
        let started = CACurrentMediaTime()
        Task {
            guard let texture = try? await TextureResource(image: image, options: .init(semantic: .color)),
                  generation == skyRedrawGeneration else { return }
            PerfMonitor.shared.recordAsync("sky texture", seconds: CACurrentMediaTime() - started)
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.faceCulling = .front
            skyNext.model?.materials = [material]
            skyNext.scale = SIMD3(repeating: 0.98)
            skyNext.components.set(OpacityComponent(opacity: 0))
            skyNext.isEnabled = true
            skyFadeProgress = 0
        }
    }

    private func updateFloorGlow(palette: [SIMD3<Float>]) {
        guard let image = Self.floorGlowImage(palette: palette) else { return }
        Task {
            guard let texture = try? await TextureResource(image: image, options: .init(semantic: .color)) else { return }
            var material = UnlitMaterial()
            material.color = .init(tint: .white, texture: .init(texture))
            material.blending = .transparent(opacity: 0.65)
            floorGlow.model?.materials = [material]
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

    /// Equirectangular sky texture from a palette: three vivid colours blended around and
    /// top-to-bottom (the palette's brightness floor keeps dark artwork from leaving black patches).
    private static func environmentImage(palette: [SIMD3<Float>]) -> CGImage? {
        let width = 64, height = 32
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let v = Float(y) / Float(height - 1) // 0 = zenith, 1 = nadir
            for x in 0..<width {
                let angle = Float(x) / Float(width) * 2 * .pi
                let around = 0.5 + 0.5 * cos(angle) // seamless at the wrap
                let horizon = palette[0] * around + palette[1] * (1 - around)
                let color: SIMD3<Float>
                if v < 0.5 {
                    let t = v / 0.5
                    color = palette[2] * (1 - t) + horizon * t
                } else {
                    let t = (v - 0.5) / 0.5
                    color = horizon * (1 - t * 0.15)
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
