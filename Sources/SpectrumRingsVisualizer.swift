// Concentric rings of particle "spectrum bars" around the user. Each column of a ring is a frequency
// band (bass at the front, highs behind, mirrored so the ring is seamless); columns pop particles
// upward in proportion to their level, and outer rings reach higher. Colours drift between random hues.
//
// Spotify's audio is DRM-protected inside the web page and cannot be analysed, so the "spectrum" is
// synthesised: Perlin noise per band plus a 120 BPM beat envelope while music plays.

import Metal
import RealityKit
import UIKit

/// Ken Perlin's improved noise.
private struct PerlinNoise {
    private var perm = [Int](repeating: 0, count: 512)

    init() {
        var p = Array(0..<256)
        p.shuffle()
        for i in 0..<512 { perm[i] = p[i & 255] }
    }

    private static func fade(_ t: Float) -> Float { t * t * t * (t * (t * 6 - 15) + 10) }
    private static func lerp(_ t: Float, _ a: Float, _ b: Float) -> Float { a + t * (b - a) }

    private static func grad(_ hash: Int, _ x: Float, _ y: Float, _ z: Float) -> Float {
        let h = hash & 15
        let u = h < 8 ? x : y
        let v = h < 4 ? y : (h == 12 || h == 14 ? x : z)
        return ((h & 1) == 0 ? u : -u) + ((h & 2) == 0 ? v : -v)
    }

    func noise3D(_ xIn: Float, _ yIn: Float, _ zIn: Float) -> Float {
        let fx = xIn.rounded(.down), fy = yIn.rounded(.down), fz = zIn.rounded(.down)
        let X = Int(fx) & 255, Y = Int(fy) & 255, Z = Int(fz) & 255
        let x = xIn - fx, y = yIn - fy, z = zIn - fz
        let u = Self.fade(x), v = Self.fade(y), w = Self.fade(z)

        let A = perm[X] + Y, AA = perm[A] + Z, AB = perm[A + 1] + Z
        let B = perm[X + 1] + Y, BA = perm[B] + Z, BB = perm[B + 1] + Z

        return Self.lerp(w,
            Self.lerp(v,
                Self.lerp(u, Self.grad(perm[AA], x, y, z), Self.grad(perm[BA], x - 1, y, z)),
                Self.lerp(u, Self.grad(perm[AB], x, y - 1, z), Self.grad(perm[BB], x - 1, y - 1, z))),
            Self.lerp(v,
                Self.lerp(u, Self.grad(perm[AA + 1], x, y, z - 1), Self.grad(perm[BA + 1], x - 1, y, z - 1)),
                Self.lerp(u, Self.grad(perm[AB + 1], x, y - 1, z - 1), Self.grad(perm[BB + 1], x - 1, y - 1, z - 1))))
    }
}

@MainActor
final class SpectrumRingsVisualizer {
    enum Mode: String, CaseIterable {
        case spectrum
        case drift
    }

    private struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
    }

    private struct RingSpec {
        let radius: Float
        let maxHeight: Float
    }

    /// Inner to outer: each ring further out reaches higher.
    private static let ringSpecs: [RingSpec] = [
        RingSpec(radius: 2.2, maxHeight: 0.6),
        RingSpec(radius: 3.0, maxHeight: 1.0),
        RingSpec(radius: 3.9, maxHeight: 1.6),
        RingSpec(radius: 4.9, maxHeight: 2.4)
    ]
    /// Arc length between columns (metres).
    private static let columnSpacing: Float = 0.3
    /// Live particles per column (older ones are recycled).
    private static let particlesPerColumn = 9
    /// Independent colour groups per ring; particles alternate between them.
    private static let colorGroups = 3
    private static let gravity: Float = 5
    private static let beatInterval: Float = 0.5

    private static let tetra: [SIMD3<Float>] = [
        SIMD3(1, 1, 1), SIMD3(-1, -1, 1), SIMD3(-1, 1, -1), SIMD3(1, -1, -1)
    ].map { simd_normalize($0) }
    private static let tetraIndices: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2]

    private final class Ring {
        let spec: RingSpec
        let columnAngles: [Float]
        var emitTimers: [Float]
        var positions: [SIMD3<Float>]
        var velocities: [SIMD3<Float>]
        var alive: [Bool]
        var nextSlot = 0
        let particleSize: Float
        var meshes: [LowLevelMesh] = []
        var entities: [ModelEntity] = []
        var hues: [Float]
        var appliedHues: [Float]
        var targetHues: [Float]
        var hueTimers: [Float]

        init(spec: RingSpec) {
            self.spec = spec
            let columns = max(12, Int((2 * .pi * spec.radius / SpectrumRingsVisualizer.columnSpacing).rounded()))
            columnAngles = (0..<columns).map { Float($0) / Float(columns) * 2 * .pi }
            emitTimers = (0..<columns).map { _ in Float.random(in: 0...0.2) }
            let capacity = columns * SpectrumRingsVisualizer.particlesPerColumn
            positions = Array(repeating: .zero, count: capacity)
            velocities = Array(repeating: .zero, count: capacity)
            alive = Array(repeating: false, count: capacity)
            particleSize = 0.022 * spec.radius / 2.2
            let groups = SpectrumRingsVisualizer.colorGroups
            hues = (0..<groups).map { _ in Float.random(in: 0..<1) }
            appliedHues = hues
            targetHues = (0..<groups).map { _ in Float.random(in: 0..<1) }
            hueTimers = (0..<groups).map { _ in Float.random(in: 1...3) }
        }
    }

    let root = Entity()
    var mode: Mode = .spectrum

    private let noise = PerlinNoise()
    private var rings: [Ring] = []
    private var time: Float = 0
    private var beatClock: Float = 0
    private var beatEnvelope: Float = 0
    /// Hue anchors extracted from the current album cover; when non-empty, colour groups orbit these hues.
    private var paletteHues: [Float] = []

    /// Sync particle ring colours to the current album's vivid RGB palette.
    func setPalette(_ palette: [SIMD3<Float>]) {
        guard !palette.isEmpty else { return }
        let extracted: [Float] = palette.map { rgb in
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
                .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            return Float(h)
        }
        paletteHues = extracted
        for (ringIndex, ring) in rings.enumerated() {
            for group in 0..<Self.colorGroups {
                let base = extracted[(group + ringIndex) % extracted.count]
                let jitter = Float.random(in: -0.04...0.04)
                var target = base + jitter
                target -= target.rounded(.down)
                ring.targetHues[group] = target
                ring.hueTimers[group] = Float.random(in: 2.0...4.5)
            }
        }
    }

    init() throws {
        for spec in Self.ringSpecs {
            let ring = Ring(spec: spec)
            let perGroup = ring.positions.count / Self.colorGroups
            let bounds = BoundingBox(
                min: SIMD3(-spec.radius - 0.5, -0.1, -spec.radius - 0.5),
                max: SIMD3(spec.radius + 0.5, spec.maxHeight * 1.3 + 0.2, spec.radius + 0.5)
            )
            for group in 0..<Self.colorGroups {
                let mesh = try Self.makeMesh(particleCount: perGroup, bounds: bounds)
                ring.meshes.append(mesh)
                let entity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [Self.material(hue: ring.hues[group])])
                ring.entities.append(entity)
                root.addChild(entity)
            }
            rings.append(ring)
        }
        writeVertices()
    }

    func update(deltaTime: Float, isPlaying: Bool) {
        let dt = min(deltaTime, 1.0 / 20.0)
        time += dt

        if isPlaying {
            beatClock += dt
            if beatClock >= Self.beatInterval {
                beatClock -= Self.beatInterval
                beatEnvelope = 1
            }
        }
        beatEnvelope *= exp(-6 * dt)

        for (ringIndex, ring) in rings.enumerated() {
            emit(ring: ring, ringIndex: ringIndex, dt: dt, isPlaying: isPlaying)
            integrate(ring: ring, dt: dt)
            cycleColors(ring: ring, dt: dt)
        }
        writeVertices()
    }

    // MARK: Simulation

    /// Synthetic level (0…1) of one column: bass-heavy at the front, noise-modulated, beat-pumped.
    private func level(angle: Float, ringIndex: Int, isPlaying: Bool) -> Float {
        let band = abs(sin(angle / 2)) // 0 = bass (front), 1 = highs (behind), mirrored left/right
        let wobble = noise.noise3D(cos(angle) * 1.6 + Float(ringIndex) * 7.3, sin(angle) * 1.6, time * 0.9)
        var value = 0.45 * (1 - 0.5 * band) + 0.75 * wobble + 0.5 * beatEnvelope * (1 - band)
        if !isPlaying { value *= 0.12 }
        return min(max(value, 0.03), 1)
    }

    private func emit(ring: Ring, ringIndex: Int, dt: Float, isPlaying: Bool) {
        for column in 0..<ring.columnAngles.count {
            let angle = ring.columnAngles[column]
            let amount = level(angle: angle, ringIndex: ringIndex, isPlaying: isPlaying)
            ring.emitTimers[column] -= dt
            guard ring.emitTimers[column] <= 0 else { continue }
            ring.emitTimers[column] = 0.1 / (0.25 + amount) * Float.random(in: 0.8...1.2)

            let height = amount * ring.spec.maxHeight * Float.random(in: 0.85...1.05)
            let radius = ring.spec.radius + Float.random(in: -0.05...0.05)
            let slot = ring.nextSlot
            ring.nextSlot = (slot + 1) % ring.positions.count
            ring.positions[slot] = SIMD3(sin(angle) * radius, 0, -cos(angle) * radius)
            if mode == .drift {
                // Slow weightless embers drifting gently upward around the room.
                let rise = (0.35 + amount * 0.65) * Float.random(in: 0.75...1.25)
                ring.velocities[slot] = SIMD3(Float.random(in: -0.08...0.08), rise, Float.random(in: -0.08...0.08))
            } else {
                let launch = sqrt(2 * Self.gravity * height)
                ring.velocities[slot] = SIMD3(Float.random(in: -0.04...0.04), launch, Float.random(in: -0.04...0.04))
            }
            ring.alive[slot] = true
        }
    }

    private func integrate(ring: Ring, dt: Float) {
        if mode == .drift {
            let ceiling = ring.spec.maxHeight * 1.25
            for i in 0..<ring.positions.count where ring.alive[i] {
                ring.positions[i] += ring.velocities[i] * dt
                if ring.positions[i].y > ceiling {
                    ring.alive[i] = false
                }
            }
            return
        }
        for i in 0..<ring.positions.count where ring.alive[i] {
            ring.velocities[i].y -= Self.gravity * dt
            ring.positions[i] += ring.velocities[i] * dt
            if ring.positions[i].y < 0 && ring.velocities[i].y < 0 {
                ring.alive[i] = false
            }
        }
    }

    /// Each colour group eases toward the current album's vivid hues (or random hues before artwork loads).
    private func cycleColors(ring: Ring, dt: Float) {
        for group in 0..<Self.colorGroups {
            ring.hueTimers[group] -= dt
            if ring.hueTimers[group] <= 0 {
                ring.hueTimers[group] = Float.random(in: 2.0...4.5)
                if !paletteHues.isEmpty {
                    let base = paletteHues[Int.random(in: 0..<paletteHues.count)]
                    var next = base + Float.random(in: -0.05...0.05)
                    next -= next.rounded(.down)
                    ring.targetHues[group] = next
                } else {
                    ring.targetHues[group] = Float.random(in: 0..<1)
                }
            }
            // Shortest way around the hue circle.
            var delta = ring.targetHues[group] - ring.hues[group]
            if delta > 0.5 { delta -= 1 } else if delta < -0.5 { delta += 1 }
            guard abs(delta) > 0.002 else { continue }
            var hue = ring.hues[group] + delta * min(1, dt * 1.5)
            hue -= hue.rounded(.down)
            ring.hues[group] = hue
            // Only replace the RealityKit material once the hue has shifted perceptibly (~15 Hz instead of 90 Hz).
            var appliedDelta = abs(hue - ring.appliedHues[group])
            if appliedDelta > 0.5 { appliedDelta = 1 - appliedDelta }
            if appliedDelta >= 0.008 {
                ring.appliedHues[group] = hue
                ring.entities[group].model?.materials = [Self.material(hue: hue)]
            }
        }
    }

    // MARK: Mesh

    private static func material(hue: Float) -> UnlitMaterial {
        var material = UnlitMaterial(color: UIColor(hue: CGFloat(hue), saturation: 0.85, brightness: 1, alpha: 1))
        material.blending = .transparent(opacity: 0.9)
        return material
    }

    private static func makeMesh(particleCount: Int, bounds: BoundingBox) throws -> LowLevelMesh {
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

    /// Particle i of a ring belongs to colour group i % colorGroups; dead particles collapse to a point.
    private func writeVertices() {
        for ring in rings {
            for (group, mesh) in ring.meshes.enumerated() {
                mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                    let vertices = raw.bindMemory(to: Vertex.self)
                    var local = 0
                    var i = group
                    while i < ring.positions.count {
                        let size = ring.alive[i] ? ring.particleSize : 0
                        let center = ring.positions[i]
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
    }
}
