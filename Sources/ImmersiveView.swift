import CoreImage
import RealityKit
import SwiftUI
import UIKit

/// Progressive immersive space: a 3D Coverflow ring of mixes/recents around you, a Now Playing
/// stage with giant artwork, and the Particula particle sphere, each toggleable from the panel.
struct ImmersiveView: View {
    @ObservedObject var model: SpotifyWebViewModel
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    @State private var scene = ImmersiveScene()
    @State private var updateSubscription: EventSubscription?
    @State private var ringDragStart: Float?

    private static let ringItemLimit = 24

    var body: some View {
        RealityView { content, attachments in
            content.add(scene.root)
            if let panel = attachments.entity(for: "controls") {
                panel.position = [0, 1.0, -1.35]
                scene.root.addChild(panel)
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
                    // ~1 card per 15 cm of hand travel.
                    scene.ringAngle = start + Float(value.translation3D.x) * 0.0035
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
            model.debugLog("Immersion amount: \(context.amount.map { String(format: "%.2f", $0) } ?? "nil")")
            scene.setImmersionAmount(context.amount ?? 1)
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
    private var visualizer: ParticleVisualizer?
    private var cardsByKey: [String: ModelEntity] = [:]
    private var textureCache: [String: TextureResource] = [:]
    private var artworkPlane: ModelEntity
    private var displayedRingAngle: Float = 0
    private var loggedFirstTick = false
    private(set) var visualizerStatus = "visualizer not created"
    var log: (String) -> Void = { _ in }

    /// Target rotation of the ring (radians); the displayed rotation eases toward it.
    var ringAngle: Float = 0

    private static let minRingRadius: Float = 1.9
    private static let ringHeight: Float = 0.85
    private static let cardSize: Float = 0.42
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

        ringRoot.position = [0, Self.ringHeight, 0]
        root.addChild(ringRoot)

        stage.position = [0, 1.75, -2.8]
        stage.addChild(artworkPlane)
        root.addChild(stage)

        visualizerAnchor.position = [0, 1.45, -1.9]
        visualizerAnchor.scale = SIMD3(repeating: 0.42)
        root.addChild(visualizerAnchor)
        do {
            let viz = try ParticleVisualizer()
            visualizer = viz
            visualizerAnchor.addChild(viz.root)
            visualizerStatus = "visualizer ready"
        } catch {
            visualizerStatus = "visualizer failed: \(error)"
        }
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
            // Face the centre, tilted back (top away from the user) since the ring sits below eye level.
            card.orientation = simd_quatf(angle: -angle, axis: [0, 1, 0]) * simd_quatf(angle: -0.25, axis: [1, 0, 0])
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

    // MARK: Now Playing artwork, sky tint, particle colours

    func updateArtwork(_ image: UIImage?) {
        guard let image, let cgImage = image.cgImage else { return }
        let (average, vivid) = Self.dominantColors(of: cgImage)
        visualizer?.setColors(inner: average, outer: vivid)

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

    private static let ciContext = CIContext()

    /// Heavily blurred, slightly darkened and saturated artwork, wrapped around the sky sphere.
    private static func environmentImage(from cgImage: CGImage) -> CGImage? {
        let input = CIImage(cgImage: cgImage)
        let scale = 128 / max(input.extent.width, 1)
        let small = input.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = small.extent
        let blurred = small.clampedToExtent()
            .applyingGaussianBlur(sigma: 14)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.35,
                kCIInputBrightnessKey: -0.12
            ])
            .cropped(to: extent)
        return ciContext.createCGImage(blurred, from: extent)
    }

    /// Average colour and the most saturated colour of a 6×6 downsample of the artwork.
    private static func dominantColors(of cgImage: CGImage) -> (UIColor, UIColor) {
        let side = 6
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        let fallback = UIColor(red: 0.3, green: 0.5, blue: 1, alpha: 1)
        guard drawn else { return (fallback, fallback) }

        var sum = SIMD3<Double>(repeating: 0)
        var best = SIMD3<Double>(0.3, 0.5, 1)
        var bestSaturation = -1.0
        for i in 0..<(side * side) {
            let rgb = SIMD3<Double>(Double(pixels[i * 4]), Double(pixels[i * 4 + 1]), Double(pixels[i * 4 + 2])) / 255
            sum += rgb
            let maxC = max(rgb.x, rgb.y, rgb.z), minC = min(rgb.x, rgb.y, rgb.z)
            let saturation = maxC == 0 ? 0 : (maxC - minC) / maxC
            let score = saturation * maxC
            if score > bestSaturation {
                bestSaturation = score
                best = rgb
            }
        }
        let average = sum / Double(side * side)
        return (
            UIColor(red: average.x, green: average.y, blue: average.z, alpha: 1),
            UIColor(red: best.x, green: best.y, blue: best.z, alpha: 1)
        )
    }
}
