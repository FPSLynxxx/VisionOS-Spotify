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

    private static let ringItemLimit = 40

    var body: some View {
        RealityView { content, attachments in
            content.add(scene.root)
            if let panel = attachments.entity(for: "controls") {
                scene.attachPanel(panel)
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
        }
        .gesture(
            SpatialTapGesture()
                .targetedToAnyEntity()
                .onEnded { value in
                    guard let key = scene.ringKey(for: value.entity),
                          let context = model.ringContext,
                          let track = context.tracks.first(where: { Self.ringKey(context, $0) == key }) else { return }
                    model.playRingTrack(track)
                }
        )
        .gesture(
            DragGesture()
                .targetedToAnyEntity()
                .onChanged { value in
                    guard scene.isRingEntity(value.entity) else { return }
                    let start = ringDragStart ?? scene.ringAngle
                    ringDragStart = start
                    // Gentle, and the ring turns opposite to the hand: ~1 card per 50 cm of hand travel.
                    scene.ringAngle = start - Float(value.translation3D.x) * 0.0009
                }
                .onEnded { _ in
                    ringDragStart = nil
                }
        )
        .onAppear {
            scene.log = { [weak model] message in model?.debugLog(message) }
            model.debugLog("Immersive space appeared; \(scene.visualizerStatus)")
            model.isImmersiveOpen = true
            scene.updateRing(entries: Self.ringEntries(model.ringContext))
            scene.updateArtwork(model.artworkImage)
        }
        .onDisappear {
            model.isImmersiveOpen = false
            updateSubscription?.cancel()
            updateSubscription = nil
        }
        .onChange(of: model.ringContext) { _, context in
            scene.updateRing(entries: Self.ringEntries(context))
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

    private static func ringKey(_ context: SpotifyWebViewModel.RingContext, _ track: SpotifyTrack) -> String {
        "\(context.path)#\(track.rowIndex)"
    }

    private static func ringEntries(_ context: SpotifyWebViewModel.RingContext?) -> [ImmersiveScene.RingEntry] {
        guard let context else { return [] }
        return context.tracks.prefix(ringItemLimit).map { track in
            ImmersiveScene.RingEntry(
                key: ringKey(context, track),
                title: track.title,
                artworkURL: track.artworkURL.isEmpty ? context.fallbackArtworkURL : track.artworkURL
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
            }
            .toggleStyle(.button)
            .tint(spotifyGreen)

            Button(role: .cancel, action: onClose) {
                Label("Exit Immersive", systemImage: "xmark")
            }
        }
        .padding(28)
        .frame(width: 520)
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

/// RealityKit content of the immersive space. Coordinates are in the space's origin (floor,
/// at the user's feet when the space opens): -Z is forward, +Y is up.
@MainActor
final class ImmersiveScene {
    let root = Entity()

    private let ringRoot = Entity()
    private let stage = Entity()
    private let visualizerAnchor = Entity()
    private let sky: ModelEntity
    private var visualizer: SpectrumRingsVisualizer?
    private var cardsByKey: [String: ModelEntity] = [:]
    private var textureCache: [String: TextureResource] = [:]
    private var artworkPlane: ModelEntity
    private var panel: Entity?
    /// Head height the layout was built for; replaced by the measured value once world tracking reports it.
    private var eyeHeight: Float = 1.3
    private var displayedRingAngle: Float = 0
    private var loggedFirstTick = false
    private(set) var visualizerStatus = "visualizer not created"
    var log: (String) -> Void = { _ in }

    /// Target rotation of the ring (radians); the displayed rotation eases toward it.
    var ringAngle: Float = 0

    private static let minRingRadius: Float = 1.9
    private static let cardSize: Float = 0.42
    /// Approximate size of the SwiftUI control panel attachment (metres).
    private static let panelHeight: Float = 0.4
    /// Arc length per card (card plus gap), used to grow the ring for long tracklists.
    private static let cardPitch: Float = 0.52

    struct RingEntry: Equatable {
        let key: String
        let title: String
        let artworkURL: String
    }

    init() {
        // Inverted sphere: the artwork-coloured environment the Digital Crown fades in.
        var skyMaterial = UnlitMaterial(color: UIColor(red: 0.10, green: 0.12, blue: 0.22, alpha: 1))
        skyMaterial.faceCulling = .front
        sky = ModelEntity(mesh: .generateSphere(radius: 40), materials: [skyMaterial])
        sky.components.set(OpacityComponent(opacity: 1))
        artworkPlane = ModelEntity(
            mesh: .generatePlane(width: 1.3, height: 1.3, cornerRadius: 0.06),
            materials: [UnlitMaterial(color: UIColor(white: 0.15, alpha: 1))]
        )
        root.addChild(sky)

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
        panel = entity
        root.addChild(entity)
        layout(eyeHeight: eyeHeight)
    }

    /// Ring card tops and the control panel's top line up with the eyes; the big cover sits just above.
    func layout(eyeHeight: Float) {
        self.eyeHeight = eyeHeight
        ringRoot.position = [0, eyeHeight - Self.cardSize / 2, 0]
        panel?.position = [0, eyeHeight - Self.panelHeight / 2, -1.35]
        stage.position = [0, eyeHeight + 0.35, -2.8]
    }

    func setImmersionAmount(_ amount: Double) {
        sky.components.set(OpacityComponent(opacity: Float(min(max(amount, 0), 1))))
    }

    func setVisible(ring: Bool, stage showStage: Bool, visualizer showVisualizer: Bool) {
        ringRoot.isEnabled = ring
        stage.isEnabled = showStage
        visualizerAnchor.isEnabled = showVisualizer
    }

    func tick(deltaTime: Float, isPlaying: Bool) {
        if !loggedFirstTick {
            loggedFirstTick = true
            log("Immersive frame loop running (visualizer enabled: \(visualizerAnchor.isEnabled))")
        }
        if visualizerAnchor.isEnabled {
            visualizer?.update(deltaTime: deltaTime, isPlaying: isPlaying)
        }
        // Ease the ring toward the dragged angle so it glides instead of snapping.
        displayedRingAngle += (ringAngle - displayedRingAngle) * min(1, deltaTime * 10)
        ringRoot.orientation = simd_quatf(angle: displayedRingAngle, axis: [0, 1, 0])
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
        guard keys != ringRoot.children.map(\.name) else { return }

        for child in Array(ringRoot.children) { child.removeFromParent() }
        cardsByKey = cardsByKey.filter { keys.contains($0.key) }
        let count = max(entries.count, 1)
        let radius = max(Self.minRingRadius, Float(count) * Self.cardPitch / (2 * .pi))
        for (index, entry) in entries.enumerated() {
            let card = cardsByKey[entry.key] ?? makeCard(for: entry)
            cardsByKey[entry.key] = card
            let angle = Float(index) / Float(count) * 2 * .pi
            card.position = [sin(angle) * radius, 0, -cos(angle) * radius]
            // Face the centre, tilted back slightly since the card centres sit just below the eyes.
            card.orientation = simd_quatf(angle: -angle, axis: [0, 1, 0]) * simd_quatf(angle: -0.08, axis: [1, 0, 0])
            ringRoot.addChild(card)
        }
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

        Task { await applyTexture(urlString: entry.artworkURL, to: card) }
        return card
    }

    private func applyTexture(urlString: String, to entity: ModelEntity) async {
        if let cached = textureCache[urlString] {
            entity.model?.materials = [Self.texturedMaterial(cached)]
            return
        }
        guard let url = URL(string: urlString),
              let data = try? await URLSession.shared.data(from: url).0,
              let cgImage = UIImage(data: data)?.cgImage,
              let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color)) else { return }
        textureCache[urlString] = texture
        entity.model?.materials = [Self.texturedMaterial(texture)]
    }

    // MARK: Now Playing artwork and sky

    func updateArtwork(_ image: UIImage?) {
        guard let image, let cgImage = image.cgImage else { return }

        Task {
            guard let skyImage = Self.environmentImage(from: cgImage),
                  let texture = try? await TextureResource(image: skyImage, options: .init(semantic: .color)) else { return }
            var skyMaterial = UnlitMaterial()
            skyMaterial.color = .init(tint: .white, texture: .init(texture))
            skyMaterial.faceCulling = .front
            sky.model?.materials = [skyMaterial]
        }

        Task {
            guard let texture = try? await TextureResource(image: cgImage, options: .init(semantic: .color)) else { return }
            artworkPlane.model?.materials = [Self.texturedMaterial(texture)]
        }
    }

    private static func texturedMaterial(_ texture: TextureResource) -> UnlitMaterial {
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        return material
    }

    /// Equirectangular sky texture from the artwork's palette: three vivid colours blended around and
    /// top-to-bottom, with a brightness floor so dark artwork never leaves black patches.
    private static func environmentImage(from cgImage: CGImage) -> CGImage? {
        let palette = vividPalette(of: cgImage, count: 3)
        let width = 128, height = 64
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
