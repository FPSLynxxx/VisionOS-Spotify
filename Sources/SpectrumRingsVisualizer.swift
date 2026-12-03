// 3D 360° spatial visualizer engine for VisionSpotify ImmersiveSpace.
// Three album-palette-synced 360° modes rendered via lightweight RealityKit LowLevelMesh buffers
// tuned for locked 90 fps on Apple Vision Pro:
//   1. dome   — Full 360° Listening Dome (Floor Beat Ripples + 360° Vortex Galaxy + Overhead Aurora)
//   2. aurora — Aurora Cathedral (4 undulating 360° overhead silk ribbon curtains)
//   3. galaxy — Vortex Galaxy (360 glowing micro-shards orbiting in a full 360° spherical vortex)
//
// Uses fast analytical trigonometric wave harmonics (no per-particle 3D Perlin noise on the main
// thread) and 45 Hz vertex buffer pacing so RealityKit maintains silky locked 90 fps stereo output.

import Metal
import RealityKit
import UIKit

@MainActor
final class SpectrumRingsVisualizer {
    enum Mode: String, CaseIterable {
        case dome
        case aurora
        case galaxy

        var label: String {
            switch self {
            case .dome: return "Dome"
            case .aurora: return "Aurora"
            case .galaxy: return "Galaxy"
            }
        }

        var icon: String {
            switch self {
            case .dome: return "globe.americas.fill"
            case .aurora: return "wind"
            case .galaxy: return "sparkles"
            }
        }

        var next: Mode {
            let all = Self.allCases
            guard let idx = all.firstIndex(of: self) else { return .dome }
            return all[(idx + 1) % all.count]
        }
    }

    private struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
    }

    private struct AuroraRibbon {
        let radius: Float
        let baseY: Float
        let height: Float
        let speed: Float
        let phase: Float
        let colorGroup: Int
        let mesh: LowLevelMesh
        let entity: ModelEntity
    }

    private struct BeatRipple {
        var radius: Float
        var active: Bool
        let mesh: LowLevelMesh
        let entity: ModelEntity
    }

    private struct GalaxyShard {
        var theta: Float
        var elev: Float
        var radius: Float
        var speed: Float
        var bobPhase: Float
        var size: Float
    }

    private static let colorGroups = 3
    private static let beatInterval: Float = 0.5
    private static let auroraSegments = 32
    private static let galaxyShardsPerGroup = 120
    private static let rippleSegments = 36
    /// Pace LowLevelMesh vertex buffer writes to 45 Hz (every 2nd 90 Hz frame) to eliminate GPU stalls.
    private static let meshUpdateInterval: Float = 1.0 / 45.0

    private static let tetra: [SIMD3<Float>] = [
        SIMD3(1, 1, 1), SIMD3(-1, -1, 1), SIMD3(-1, 1, -1), SIMD3(1, -1, -1)
    ].map { simd_normalize($0) }
    private static let tetraIndices: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2]

    // MARK: - Scene Roots & State

    let root = Entity()
    var mode: Mode = .dome {
        didSet {
            if oldValue != mode { applyModeVisibility() }
        }
    }

    private let auroraRoot = Entity()
    private let galaxyRoot = Entity()
    private let rippleRoot = Entity()

    private var auroraRibbons: [AuroraRibbon] = []
    private var galaxyShards: [GalaxyShard] = []
    private var galaxyMeshes: [LowLevelMesh] = []
    private var galaxyEntities: [ModelEntity] = []
    private var ripples: [BeatRipple] = []
    private var nextRippleIndex = 0

    private var time: Float = 0
    private var meshAccumulator: Float = 0
    private var beatClock: Float = 0
    private var beatEnvelope: Float = 0
    private var pendingBeatRipple = false
    private var paletteHues: [Float] = [0.62, 0.82, 0.52]
    private var sharedHues: [Float] = [0.62, 0.82, 0.52]
    private var appliedSharedHues: [Float] = [0.62, 0.82, 0.52]

    // MARK: - Init

    init() throws {
        root.addChild(auroraRoot)
        root.addChild(galaxyRoot)
        root.addChild(rippleRoot)

        // 1. Aurora Cathedral: 4 overhead 360° silk ribbon curtains (264 total verts)
        let ribbonConfigs: [(r: Float, y: Float, h: Float, speed: Float, phase: Float, group: Int)] = [
            (5.0, 2.3, 1.65, 0.30, 0.0, 0),
            (6.0, 3.1, 1.95, -0.24, 1.6, 1),
            (7.1, 3.9, 2.15, 0.20, 3.2, 2),
            (8.3, 4.8, 2.25, -0.16, 4.7, 0)
        ]
        for cfg in ribbonConfigs {
            let bounds = BoundingBox(
                min: SIMD3(-cfg.r - 1.5, cfg.y - 1.5, -cfg.r - 1.5),
                max: SIMD3(cfg.r + 1.5, cfg.y + cfg.h + 2.0, cfg.r + 1.5)
            )
            let mesh = try Self.makeStripMesh(segments: Self.auroraSegments, bounds: bounds)
            let entity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [Self.auroraMaterial(hue: sharedHues[cfg.group])])
            auroraRoot.addChild(entity)
            auroraRibbons.append(AuroraRibbon(
                radius: cfg.r, baseY: cfg.y, height: cfg.h,
                speed: cfg.speed, phase: cfg.phase, colorGroup: cfg.group,
                mesh: mesh, entity: entity
            ))
        }
        writeAuroraVertices(isPlaying: true)

        // 2. Vortex Galaxy: 360 glowing micro-shards orbiting in a full 360° spherical shell
        let totalShards = Self.galaxyShardsPerGroup * Self.colorGroups
        galaxyShards.reserveCapacity(totalShards)
        for _ in 0..<totalShards {
            galaxyShards.append(GalaxyShard(
                theta: Float.random(in: 0..<(2 * .pi)),
                elev: Float.random(in: -0.08...1.30),
                radius: Float.random(in: 3.0...7.4),
                speed: Float.random(in: 0.08...0.24) * (Bool.random() ? 1 : -1),
                bobPhase: Float.random(in: 0..<(2 * .pi)),
                size: Float.random(in: 0.024...0.052)
            ))
        }
        let galaxyBounds = BoundingBox(min: SIMD3(-8.5, 0, -8.5), max: SIMD3(8.5, 9.5, 8.5))
        for group in 0..<Self.colorGroups {
            let mesh = try Self.makeTetraMesh(particleCount: Self.galaxyShardsPerGroup, bounds: galaxyBounds)
            galaxyMeshes.append(mesh)
            let entity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [Self.shardMaterial(hue: sharedHues[group])])
            galaxyEntities.append(entity)
            galaxyRoot.addChild(entity)
        }
        writeGalaxyVertices(pulse: 1.0)

        // 3. Floor Beat Ripples: 3 expanding luminous rings for Full 360° Listening Dome
        let rippleBounds = BoundingBox(min: SIMD3(-6, -0.1, -6), max: SIMD3(6, 0.2, 6))
        for i in 0..<3 {
            let mesh = try Self.makeStripMesh(segments: Self.rippleSegments, bounds: rippleBounds)
            let entity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [Self.auroraMaterial(hue: sharedHues[i % Self.colorGroups], opacity: 0.55)])
            entity.isEnabled = false
            rippleRoot.addChild(entity)
            ripples.append(BeatRipple(radius: 0.65, active: false, mesh: mesh, entity: entity))
        }

        applyModeVisibility()
    }

    private func applyModeVisibility() {
        auroraRoot.isEnabled = (mode == .aurora || mode == .dome)
        galaxyRoot.isEnabled = (mode == .galaxy || mode == .dome)
        rippleRoot.isEnabled = (mode == .dome)
    }

    /// Sync all visualizer layers to the current album's vivid RGB palette.
    func setPalette(_ palette: [SIMD3<Float>]) {
        guard !palette.isEmpty else { return }
        paletteHues = palette.map { rgb in
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
                .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            return Float(h)
        }
    }

    // MARK: - Frame Update

    func update(deltaTime: Float, isPlaying: Bool, audio: AudioLevels? = nil) {
        let dt = min(deltaTime, 1.0 / 20.0)
        time += dt

        let liveAudio = (audio?.isActive == true) ? audio : nil

        if let liveAudio {
            if liveAudio.beatTriggered {
                beatEnvelope = 1.0
                pendingBeatRipple = true
            } else {
                beatEnvelope = max(liveAudio.bass, beatEnvelope * exp(-7 * dt))
            }
        } else {
            if isPlaying {
                beatClock += dt
                if beatClock >= Self.beatInterval {
                    beatClock -= Self.beatInterval
                    beatEnvelope = 1
                    pendingBeatRipple = true
                }
            }
            beatEnvelope *= exp(-6 * dt)
        }

        updateSharedPaletteHues(dt: dt)

        // Pace dynamic vertex buffer updates to 45 Hz for rock-solid 90 fps RealityKit pacing.
        meshAccumulator += dt
        guard meshAccumulator >= Self.meshUpdateInterval else { return }
        let stepDt = meshAccumulator
        meshAccumulator = 0

        let bass = liveAudio?.bass ?? beatEnvelope
        let mid = liveAudio?.mid ?? (isPlaying ? 0.5 + 0.3 * beatEnvelope : 0.15)
        let high = liveAudio?.high ?? (isPlaying ? 0.4 + 0.3 * beatEnvelope : 0.1)

        if auroraRoot.isEnabled {
            writeAuroraVertices(isPlaying: isPlaying, mid: mid, high: high)
        }
        if galaxyRoot.isEnabled {
            updateGalaxy(dt: stepDt, isPlaying: isPlaying, bass: bass, high: high)
        }
        if rippleRoot.isEnabled {
            let triggered = pendingBeatRipple
            pendingBeatRipple = false
            updateRipples(dt: stepDt, triggeredBeat: triggered)
        } else {
            pendingBeatRipple = false
        }
    }

    private func updateSharedPaletteHues(dt: Float) {
        guard !paletteHues.isEmpty else { return }
        for group in 0..<Self.colorGroups {
            let target = paletteHues[group % paletteHues.count]
            var delta = target - sharedHues[group]
            if delta > 0.5 { delta -= 1 } else if delta < -0.5 { delta += 1 }
            guard abs(delta) > 0.002 else { continue }
            var hue = sharedHues[group] + delta * min(1, dt * 1.4)
            hue -= hue.rounded(.down)
            sharedHues[group] = hue

            var appliedDelta = abs(hue - appliedSharedHues[group])
            if appliedDelta > 0.5 { appliedDelta = 1 - appliedDelta }
            if appliedDelta >= 0.012 {
                appliedSharedHues[group] = hue
                let aMat = Self.auroraMaterial(hue: hue)
                for ribbon in auroraRibbons where ribbon.colorGroup == group {
                    ribbon.entity.model?.materials = [aMat]
                }
                if group < galaxyEntities.count {
                    galaxyEntities[group].model?.materials = [Self.shardMaterial(hue: hue)]
                }
                if group < ripples.count {
                    ripples[group].entity.model?.materials = [Self.auroraMaterial(hue: hue, opacity: 0.55)]
                }
            }
        }
    }

    // MARK: - Aurora Cathedral (Fast Analytical Harmonics)

    private func writeAuroraVertices(isPlaying: Bool, mid: Float = 0.5, high: Float = 0.4) {
        let energy: Float = isPlaying ? (0.72 + 0.85 * mid + 0.35 * high) : 0.35
        let segs = Self.auroraSegments
        let invSegs = (2.0 * Float.pi) / Float(segs)
        let driftScale: Float = isPlaying ? (0.18 + 0.22 * high) : 0.08
        for ribbon in auroraRibbons {
            let phase = ribbon.phase
            let angleShift = time * ribbon.speed * driftScale
            let t1 = time * 0.48 + phase
            let t2 = time * 0.76 - phase * 1.3
            ribbon.mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let vertices = raw.bindMemory(to: Vertex.self)
                for s in 0...segs {
                    let baseAngle = Float(s) * invSegs
                    let angle = baseAngle + angleShift
                    let ca = cos(angle), sa = sin(angle)
                    let wave1 = sin(baseAngle * 3.0 + t1) * 0.65 + cos(baseAngle * 5.0 - t2) * 0.35
                    let wave2 = sin(baseAngle * 4.0 - t2) * 0.6 + cos(baseAngle * 7.0 + t1) * 0.4

                    let r = ribbon.radius + wave1 * 0.72
                    let bottomY = ribbon.baseY + wave1 * 0.40 * energy
                    let topY = bottomY + ribbon.height * (0.72 + 0.55 * abs(wave2)) * energy
                    let x = sa * r
                    let z = -ca * r
                    let inward = SIMD3<Float>(-sa, -0.25, ca)

                    vertices[s * 2] = Vertex(position: SIMD3(x, bottomY, z), normal: inward)
                    vertices[s * 2 + 1] = Vertex(position: SIMD3(x * 0.94, topY, z * 0.94), normal: inward)
                }
            }
        }
    }

    // MARK: - Vortex Galaxy (Fast Orbital Harmonics)

    private func updateGalaxy(dt: Float, isPlaying: Bool, bass: Float = 0.5, high: Float = 0.4) {
        let rate: Float = isPlaying ? (0.55 + 1.55 * bass) : 0.20
        let bloom: Float = isPlaying ? (0.90 + 0.55 * bass + 0.25 * high) : 0.85
        for i in 0..<galaxyShards.count {
            galaxyShards[i].theta += galaxyShards[i].speed * rate * dt
        }
        writeGalaxyVertices(pulse: bloom)
    }

    private func writeGalaxyVertices(pulse: Float) {
        let tBob = time * 0.75
        for (group, mesh) in galaxyMeshes.enumerated() {
            mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let vertices = raw.bindMemory(to: Vertex.self)
                var local = 0
                var i = group
                while i < galaxyShards.count {
                    let shard = galaxyShards[i]
                    let elev = shard.elev + sin(tBob + shard.bobPhase) * 0.08
                    let r = shard.radius + cos(tBob * 0.6 + shard.bobPhase) * 0.25
                    let ce = cos(elev)
                    let center = SIMD3<Float>(
                        ce * sin(shard.theta) * r,
                        max(0.30, 1.45 + sin(elev) * r),
                        -ce * cos(shard.theta) * r
                    )
                    let size = shard.size * pulse
                    let base = local * Self.tetra.count
                    for (k, corner) in Self.tetra.enumerated() {
                        vertices[base + k] = Vertex(position: center + corner * size, normal: corner)
                    }
                    local += 1
                    i += Self.colorGroups
                }
            }
        }
    }

    // MARK: - Floor Beat Ripples

    private func updateRipples(dt: Float, triggeredBeat: Bool) {
        if triggeredBeat, !ripples.isEmpty {
            ripples[nextRippleIndex].radius = 0.65
            ripples[nextRippleIndex].active = true
            ripples[nextRippleIndex].entity.isEnabled = true
            nextRippleIndex = (nextRippleIndex + 1) % ripples.count
        }
        let segs = Self.rippleSegments
        let invSegs = (2.0 * Float.pi) / Float(segs)
        for idx in 0..<ripples.count where ripples[idx].active {
            ripples[idx].radius += dt * 3.2
            let r = ripples[idx].radius
            if r >= 5.5 {
                ripples[idx].active = false
                ripples[idx].entity.isEnabled = false
                continue
            }
            let fade = max(0, 1 - (r - 0.65) / 4.85)
            ripples[idx].entity.components.set(OpacityComponent(opacity: fade * fade * 0.65))
            let innerR = max(0.1, r - 0.14)
            ripples[idx].mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let vertices = raw.bindMemory(to: Vertex.self)
                let up = SIMD3<Float>(0, 1, 0)
                for s in 0...segs {
                    let angle = Float(s) * invSegs
                    let sa = sin(angle), ca = cos(angle)
                    vertices[s * 2] = Vertex(position: SIMD3(sa * innerR, 0.015, -ca * innerR), normal: up)
                    vertices[s * 2 + 1] = Vertex(position: SIMD3(sa * r, 0.015, -ca * r), normal: up)
                }
            }
        }
    }

    // MARK: - Materials & LowLevelMesh Builders

    private static func shardMaterial(hue: Float) -> UnlitMaterial {
        var material = UnlitMaterial(color: UIColor(hue: CGFloat(hue), saturation: 0.85, brightness: 1, alpha: 1))
        material.blending = .transparent(opacity: 0.92)
        return material
    }

    private static func auroraMaterial(hue: Float, opacity: Float = 0.36) -> UnlitMaterial {
        var material = UnlitMaterial(color: UIColor(hue: CGFloat(hue), saturation: 0.80, brightness: 1, alpha: 1))
        material.blending = .transparent(opacity: .init(scale: opacity))
        material.faceCulling = .none
        return material
    }

    private static func makeTetraMesh(particleCount: Int, bounds: BoundingBox) throws -> LowLevelMesh {
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.position)!),
            .init(semantic: .normal, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.normal)!)
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<Vertex>.stride)]
        descriptor.vertexCapacity = particleCount * tetra.count
        descriptor.indexCapacity = particleCount * tetraIndices.count
        descriptor.indexType = .uint32

        let mesh = try LowLevelMesh(descriptor: descriptor)
        mesh.withUnsafeMutableIndices { raw in
            let indices = raw.bindMemory(to: UInt32.self)
            for particle in 0..<particleCount {
                let vertexBase = UInt32(particle * tetra.count)
                let indexBase = particle * tetraIndices.count
                for (k, index) in tetraIndices.enumerated() {
                    indices[indexBase + k] = vertexBase + index
                }
            }
        }
        mesh.parts.replaceAll([
            LowLevelMesh.Part(indexCount: particleCount * tetraIndices.count, topology: .triangle, bounds: bounds)
        ])
        return mesh
    }

    private static func makeStripMesh(segments: Int, bounds: BoundingBox) throws -> LowLevelMesh {
        let vertexCount = (segments + 1) * 2
        let indexCount = segments * 6
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.position)!),
            .init(semantic: .normal, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.normal)!)
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<Vertex>.stride)]
        descriptor.vertexCapacity = vertexCount
        descriptor.indexCapacity = indexCount
        descriptor.indexType = .uint32

        let mesh = try LowLevelMesh(descriptor: descriptor)
        mesh.withUnsafeMutableIndices { raw in
            let indices = raw.bindMemory(to: UInt32.self)
            for s in 0..<segments {
                let v = UInt32(s * 2)
                let i = s * 6
                indices[i] = v
                indices[i + 1] = v + 1
                indices[i + 2] = v + 2
                indices[i + 3] = v + 1
                indices[i + 4] = v + 3
                indices[i + 5] = v + 2
            }
        }
        mesh.parts.replaceAll([
            LowLevelMesh.Part(indexCount: indexCount, topology: .triangle, bounds: bounds)
        ])
        return mesh
    }
}
