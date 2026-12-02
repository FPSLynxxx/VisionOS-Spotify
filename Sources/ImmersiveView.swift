import ARKit
import RealityKit
import SwiftUI
import UIKit

/// Progressive immersive space: a ring of the current playlist/album's songs around you, a Now Playing
/// stage with giant artwork, and concentric spectrum rings of particles, each toggleable from the panel.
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
            updateSubscription = content.subscribe(to: SceneEvents.Update.self) { event in
                MainActor.assumeIsolated {
                    scene.tick(deltaTime: Float(event.deltaTime), isPlaying: model.isPlaying)
                }
            }
        } update: { _, _ in
            scene.setVisible(ring: model.immersiveShowsRing, stage: model.immersiveShowsStage, visualizer: model.immersiveShowsVisualizer)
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
            PerfMonitor.shared.startMainThreadWatchdog()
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

/// Floating panel under the stage: now playing, transport, feature toggles, exit.
private struct ImmersiveControls: View {
    @ObservedObject var model: SpotifyWebViewModel
    let onClose: () -> Void

    private let spotifyGreen = Color(red: 0.114, green: 0.725, blue: 0.329)

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 4) {
                Text(model.playback.title.isEmpty ? "Not Playing" : model.playback.title)
                    .font(.title2.weight(.bold))
                    .lineLimit(1)
                Text(model.playback.artist)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 18) {
                transportButton("backward.fill") { model.previousTrack() }
                transportButton(model.isPlaying ? "pause.fill" : "play.fill", prominent: true) { model.togglePlayPause() }
                transportButton("forward.fill") { model.nextTrack() }
            }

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

            HStack(spacing: 10) {
                Toggle(isOn: $model.immersiveShowsRing) { Label("Ring", systemImage: "circle.dashed") }
                Toggle(isOn: $model.immersiveShowsStage) { Label("Stage", systemImage: "photo") }
                Toggle(isOn: $model.immersiveShowsVisualizer) { Label("Particles", systemImage: "sparkles") }
                Toggle(isOn: $model.immersiveShowsProfiler) { Label("Profiler", systemImage: "gauge.with.dots.needle.33percent") }
            }
            .toggleStyle(.button)
            .tint(spotifyGreen)

            Button(role: .cancel, action: onClose) {
                Label("Exit Immersive", systemImage: "xmark")
            }
        }
        .padding(28)
        .frame(width: 560)
        .glassBackgroundEffect()
    }

    private func transportButton(_ systemImage: String, prominent: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: prominent ? 26 : 20, weight: .bold))
                .foregroundStyle(prominent ? Color.black : Color.white)
                .frame(width: prominent ? 64 : 52, height: prominent ? 64 : 52)
                .background(Circle().fill(prominent ? Color.white : Color.white.opacity(0.14)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.lift)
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
    private let visualizerAnchor = Entity()
    /// Environment: one inverted sphere whose small gradient texture is regenerated a few times while
    /// blending from one song's palette to the next. `skyRoot` carries the Digital Crown opacity.
    private let skyRoot = Entity()
    private let sky: ModelEntity
    private var skyPalette: [SIMD3<Float>] = ImmersiveScene.defaultPalette
    private var skyFade: (from: [SIMD3<Float>], to: [SIMD3<Float>], progress: Float, sinceRedraw: Float)?
    private var skyRedrawGeneration = 0
    private static let skyFadeDuration: Float = 1.8
    /// Seconds between texture redraws while fading (cheap 64×32 texture, so ~12 steps per fade).
    private static let skyRedrawInterval: Float = 0.15
    private static let defaultPalette: [SIMD3<Float>] = [SIMD3(0.35, 0.45, 0.9), SIMD3(0.7, 0.35, 0.8), SIMD3(0.3, 0.7, 0.8)]
    /// Glowing frame behind the playing song's card.
    private let ringIndicator: ModelEntity
    private var ringEntries: [RingEntry] = []
    private var focusedKey: String?
    private var focusedTitle = ""
    private var time: Float = 0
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
    private static let holdToArm: Float = 1.0
    private static let slideDuration: TimeInterval = 0.3
    private var visualizer: SpectrumRingsVisualizer?
    private var cardsByKey: [String: ModelEntity] = [:]
    private var textureCache: [String: TextureResource] = [:]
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
    private static let panelHeight: Float = 0.4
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
        // Inverted sphere: the artwork-coloured environment the Digital Crown fades in.
        var skyMaterial = UnlitMaterial(color: UIColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1))
        skyMaterial.faceCulling = .front
        sky = ModelEntity(mesh: .generateSphere(radius: 40), materials: [skyMaterial])
        artworkPlane = ModelEntity(
            mesh: .generatePlane(width: 1.3, height: 1.3, cornerRadius: 0.06),
            materials: [UnlitMaterial(color: UIColor(white: 0.15, alpha: 1))]
        )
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
        // Generous hit area so the thin bar is easy to pinch.
        panelGrabber.components.set(CollisionComponent(shapes: [.generateBox(width: 0.24, height: 0.06, depth: 0.06)]))
        panelGrabber.components.set(HoverEffectComponent())
        panelRoot.addChild(panelGrabber)
        root.addChild(panelRoot)

        skyRoot.addChild(sky)
        root.addChild(skyRoot)

        root.addChild(ringRoot)

        stage.addChild(artworkPlane)
        root.addChild(stage)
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
    }

    func attachPanel(_ entity: Entity) {
        panelRoot.addChild(entity)
        layout(eyeHeight: eyeHeight)
    }

    /// Extra attachment (profiler) to the right of the player panel; moves with it.
    func attachBesidePanel(_ entity: Entity) {
        entity.position = [0.58, 0, 0]
        panelRoot.addChild(entity)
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
    }

    // MARK: Movable player panel

    /// Window-bar style handle under the panel; dragging it moves the panel.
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
        // Keep it facing the user.
        panelRoot.orientation = simd_quatf(angle: atan2(-position.x, -position.z), axis: [0, 1, 0])
    }

    func setImmersionAmount(_ amount: Double) {
        // Fully immersed: drop the component so the sky renders opaque (no full-sphere blending cost).
        if amount >= 0.999 {
            skyRoot.components.remove(OpacityComponent.self)
        } else {
            skyRoot.components.set(OpacityComponent(opacity: Float(max(amount, 0))))
        }
    }

    func setVisible(ring: Bool, stage showStage: Bool, visualizer showVisualizer: Bool) {
        ringRoot.isEnabled = ring
        stage.isEnabled = showStage
        visualizerAnchor.isEnabled = showVisualizer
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
        // Ease the ring toward its target angle so it glides instead of snapping.
        displayedRingAngle += (ringAngle - displayedRingAngle) * min(1, deltaTime * 6)
        ringRoot.orientation = simd_quatf(angle: displayedRingAngle, axis: [0, 1, 0])
        ringIndicator.components.set(OpacityComponent(opacity: 0.55 + 0.35 * sin(time * 3)))
        armHeldCardIfReady()

        if var fade = skyFade {
            fade.progress = min(1, fade.progress + deltaTime / Self.skyFadeDuration)
            fade.sinceRedraw += deltaTime
            if fade.sinceRedraw >= Self.skyRedrawInterval || fade.progress >= 1 {
                fade.sinceRedraw = 0
                let t = fade.progress * fade.progress * (3 - 2 * fade.progress)
                skyPalette = zip(fade.from, fade.to).map { $0 * (1 - t) + $1 * t }
                perf.measure("sky redraw") { drawSky(skyPalette) }
            }
            skyFade = fade.progress >= 1 ? nil : fade
        }
    }

    // MARK: Ring

    func isRingEntity(_ entity: Entity) -> Bool {
        entity.parent === ringRoot
    }

    func ringKey(for entity: Entity) -> String? {
        isRingEntity(entity) ? entity.name : nil
    }

    func updateRing(entries: [RingEntry]) {
        let keys = entries.map(\.key)
        guard keys != builtKeys, Set(keys) != Set(builtKeys) else { return }
        PerfMonitor.shared.mark("ring rebuilt (\(entries.count) songs)")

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
        // Ring angle folded into (−π, π] so an arc's cards left of the front count as negative.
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

        // Rotating the ring by θ brings the card at angle a to a − θ, so θ = a (nearest turn).
        let target = cardAngle(index: index)
        let turns = ((ringAngle - target) / (2 * .pi)).rounded()
        ringAngle = target + turns * 2 * .pi
    }

    // MARK: Grab, hold, toss

    /// Lift a card out of the ring to follow the hand, leaving an outline in its slot.
    func beginGrab(_ entity: Entity, hand: SIMD3<Float>) {
        guard grabbedKey == nil, let key = ringKey(for: entity), let card = cardsByKey[key] else { return }
        grabbedKey = key
        slotOutline.transform = Transform(rotation: card.orientation, translation: card.position)
        ringRoot.addChild(slotOutline)
        card.setParent(root, preservingWorldTransform: true)
        card.scale = SIMD3(repeating: 1.15)
        grabOffset = card.position - hand
        holdAnchor = hand
        holdStart = time
        isArmed = false
    }

    func moveGrab(hand: SIMD3<Float>) {
        guard let key = grabbedKey, let card = cardsByKey[key] else { return }
        let position = hand + grabOffset
        card.position = position
        // Keep the held card facing the user.
        card.orientation = simd_quatf(angle: atan2(-position.x, -position.z), axis: [0, 1, 0])
        if !isArmed && simd_distance(hand, holdAnchor) > 0.06 {
            holdAnchor = hand
            holdStart = time
        }
    }

    /// Pulled at least 35 cm out of the ring and held still for a second: ready to throw.
    private func armHeldCardIfReady() {
        guard let key = grabbedKey, !isArmed, let card = cardsByKey[key],
              time - holdStart >= Self.holdToArm,
              simd_length(SIMD2(card.position.x, card.position.z)) < ringRadius - 0.35 else { return }
        isArmed = true
        card.scale = SIMD3(repeating: 1.3)
        card.addChild(armedGlow)
    }

    /// Release the held card. Thrown toward the marker while armed, it takes the front slot (the ring
    /// slides over by one to make room) and its key is returned to play; otherwise it returns home.
    func endGrab(hand: SIMD3<Float>, predictedEnd: SIMD3<Float>) -> String? {
        guard let key = grabbedKey, let card = cardsByKey[key] else { return nil }
        grabbedKey = nil
        slotOutline.removeFromParent()
        armedGlow.removeFromParent()

        let marker = ringRoot.position + SIMD3<Float>(0, 0, -ringRadius)
        let throwVector = predictedEnd - hand
        let toMarker = marker - card.position
        let tossed = isArmed
            && simd_length(throwVector) > 0.15
            && simd_dot(simd_normalize(throwVector), simd_normalize(toMarker)) > 0.6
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
                extrusionDepth: 0.0005,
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
            let number = ModelEntity(
                mesh: .generateText(
                    badge,
                    extrusionDepth: 0.0005,
                    font: .systemFont(ofSize: 0.05, weight: .bold),
                    containerFrame: CGRect(x: -Double(badgeSize) / 2, y: -0.032, width: Double(badgeSize), height: 0.065),
                    alignment: .center,
                    lineBreakMode: .byClipping
                ),
                materials: [UnlitMaterial(color: .white)]
            )
            number.position = [0, 0, 0.001]
            plate.addChild(number)
            card.addChild(plate)
        }

        Task { await applyTexture(urlString: entry.artworkURL, to: card) }
        return card
    }

    private func applyTexture(urlString: String, to entity: ModelEntity) async {
        if let cached = textureCache[urlString] {
            entity.model?.materials = [Self.texturedMaterial(cached)]
            return
        }
        let started = CACurrentMediaTime()
        // Download and decode off the main thread; only the texture upload happens here.
        let decoded: CGImage? = await Task.detached(priority: .utility) {
            guard let url = URL(string: urlString),
                  let data = try? await URLSession.shared.data(from: url).0 else { return nil }
            return UIImage(data: data)?.preparingForDisplay()?.cgImage
        }.value
        guard let cgImage = decoded,
              let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color)) else { return }
        PerfMonitor.shared.recordAsync("card art load", seconds: CACurrentMediaTime() - started)
        textureCache[urlString] = texture
        entity.model?.materials = [Self.texturedMaterial(texture)]
    }

    // MARK: Now Playing artwork and sky

    func updateArtwork(_ image: UIImage?) {
        guard let image, let cgImage = image.cgImage else { return }

        // Blend the environment from the current palette to this song's.
        let target = PerfMonitor.shared.measure("artwork palette") { Self.vividPalette(of: cgImage, count: 3) }
        skyFade = (from: skyPalette, to: target, progress: 0, sinceRedraw: Self.skyRedrawInterval)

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

    /// Replace the sky texture with one drawn from `palette`; older in-flight redraws are discarded.
    private func drawSky(_ palette: [SIMD3<Float>]) {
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
            sky.model?.materials = [material]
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
        // Only the bright parts of the cover: drop dark pixels whenever enough bright ones exist.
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
