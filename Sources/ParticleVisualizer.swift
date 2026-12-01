// Particle sphere visualizer for the immersive space.
//
// Ported from Particula / Audio-Reactive-Sphere (main.js: noise, generateParticlePosition,
// generateNewNoiseScale, animate), https://github.com/SiriusW823/Audio-Reactive-Sphere
// MIT License, Copyright (c) 2025 Humprt.
//
// Differences from the original: Spotify's audio is DRM-protected inside the web page and cannot be
// analysed, so "beats" come from a steady tempo while music plays instead of an FFT; particles are
// tiny tetrahedra in RealityKit LowLevelMeshes (three colour bands) instead of THREE.Points.

import Metal
import RealityKit
import UIKit

/// Classic Perlin noise (Ken Perlin's improved noise), as in the original `noise` object.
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
final class ParticleVisualizer {
    // Parameters of the original "Classic Sphere" defaults.
    private struct Params {
        var sphereRadius: Float = 1.0
        var innerSphereRadius: Float = 0.25
        var particleLifetime: Float = 3.0
        var noiseScale: Float = 4.0
        var minNoiseScale: Float = 0.5
        var maxNoiseScale: Float = 5.0
        var noiseStep: Float = 0.2
        var noiseSpeed: Float = 0.1
        var turbulenceStrength: Float = 0.005
        var beatStrength: Float = 0.01
        var rotationSpeed: Float = 0.12   // radians per second while playing
    }

    private struct Vertex {
        var position: SIMD3<Float>
        var normal: SIMD3<Float>
    }

    private static let bandCount = 3
    private static let particlesPerBand = 1500
    private static let particleSize: Float = 0.012
    /// Seconds between synthetic beats (120 BPM) while music plays.
    private static let beatInterval: Float = 0.5

    private static let tetra: [SIMD3<Float>] = [
        SIMD3(1, 1, 1), SIMD3(-1, -1, 1), SIMD3(-1, 1, -1), SIMD3(1, -1, -1)
    ].map { simd_normalize($0) }
    private static let tetraIndices: [UInt32] = [0, 1, 2, 0, 3, 1, 0, 2, 3, 1, 3, 2]

    let root = Entity()

    private var params = Params()
    private let noise = PerlinNoise()
    private var positions: [SIMD3<Float>]
    private var velocities: [SIMD3<Float>]
    private var lifetimes: [Float]
    private var beatEffects: [Float]
    private var meshes: [LowLevelMesh] = []
    private var bandEntities: [ModelEntity] = []
    private var time: Float = 0
    private var beatClock: Float = 0
    private var beatCount = 0
    private var rotation: Float = 0

    init() throws {
        let total = Self.bandCount * Self.particlesPerBand
        let initial = Params()
        var spawned: [SIMD3<Float>] = []
        var ages: [Float] = []
        spawned.reserveCapacity(total)
        ages.reserveCapacity(total)
        for _ in 0..<total {
            spawned.append(Self.spawnPosition(initial))
            ages.append(Float.random(in: 0...initial.particleLifetime))
        }
        positions = spawned
        lifetimes = ages
        velocities = Array(repeating: .zero, count: total)
        beatEffects = Array(repeating: 0, count: total)

        let defaultColors: [UIColor] = [
            UIColor(red: 0.20, green: 0.40, blue: 1.00, alpha: 1),
            UIColor(red: 0.30, green: 0.55, blue: 1.00, alpha: 1),
            UIColor(red: 0.40, green: 0.70, blue: 1.00, alpha: 1)
        ]
        for band in 0..<Self.bandCount {
            let mesh = try Self.makeMesh(particleCount: Self.particlesPerBand, bounds: params.sphereRadius * 1.6)
            meshes.append(mesh)
            var material = UnlitMaterial(color: defaultColors[band])
            material.blending = .transparent(opacity: 0.85)
            let entity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [material])
            bandEntities.append(entity)
            root.addChild(entity)
        }
        writeVertices()
    }

    /// Recolour from the album artwork: band 0 = inner colour … band 2 = outer colour.
    func setColors(inner: UIColor, outer: UIColor) {
        for (band, entity) in bandEntities.enumerated() {
            let t = CGFloat(band) / CGFloat(Self.bandCount - 1)
            var material = UnlitMaterial(color: Self.mix(inner, outer, t))
            material.blending = .transparent(opacity: 0.85)
            entity.model?.materials = [material]
        }
    }

    /// Advance the simulation (the original `animate`, normalised from per-frame to per-second).
    func update(deltaTime: Float, isPlaying: Bool) {
        let dt = min(deltaTime, 1.0 / 20.0)
        let frames = dt * 60 // the original integrates once per 60 Hz frame
        time += dt

        var beat = false
        if isPlaying {
            beatClock += dt
            if beatClock >= Self.beatInterval {
                beatClock -= Self.beatInterval
                beat = true
                beatCount += 1
                // Every bar, re-roll the noise scale like a detected peak in the original.
                if beatCount % 4 == 0 {
                    params.noiseScale = Self.newNoiseScale(params)
                }
            }
            rotation += params.rotationSpeed * dt
        }
        root.orientation = simd_quatf(angle: rotation, axis: [0, 1, 0])

        let ns = params.noiseScale
        let phase = time * params.noiseSpeed
        let damping = pow(Float(0.98), frames)
        for i in 0..<positions.count {
            var p = positions[i]
            var v = velocities[i]
            var lt = lifetimes[i] - dt
            var be = beatEffects[i]

            let n = SIMD3<Float>(
                noise.noise3D(p.x * ns + phase, p.y * ns, p.z * ns),
                noise.noise3D(p.x * ns, p.y * ns + phase, p.z * ns),
                noise.noise3D(p.x * ns, p.y * ns, p.z * ns + phase)
            )
            v += n * params.turbulenceStrength * frames

            if beat { be = 1 }
            be *= pow(Float(0.95), frames)
            if be > 0.01 {
                let dist = simd_length(p)
                if dist > 0 { v += (p / dist) * (be * params.beatStrength * frames) }
            }

            p += v * frames
            v *= damping

            let dist = simd_length(p)
            if dist > params.sphereRadius {
                p -= (p / dist) * ((dist - params.sphereRadius) * 0.1)
                v *= 0.9
            }

            if lt <= 0 {
                p = Self.spawnPosition(params)
                v = .zero
                lt = Float.random(in: 0...params.particleLifetime)
                be = 0
            }

            positions[i] = p
            velocities[i] = v
            lifetimes[i] = lt
            beatEffects[i] = be
        }
        writeVertices()
    }

    // MARK: - Mesh

    private static func makeMesh(particleCount: Int, bounds: Float) throws -> LowLevelMesh {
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
            LowLevelMesh.Part(
                indexCount: particleCount * tetraIndices.count,
                topology: .triangle,
                bounds: BoundingBox(min: SIMD3(repeating: -bounds), max: SIMD3(repeating: bounds))
            )
        ])
        return mesh
    }

    private func writeVertices() {
        let size = Self.particleSize
        for (band, mesh) in meshes.enumerated() {
            let start = band * Self.particlesPerBand
            mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
                let vertices = raw.bindMemory(to: Vertex.self)
                for local in 0..<Self.particlesPerBand {
                    let center = positions[start + local]
                    let base = local * Self.tetra.count
                    for (k, corner) in Self.tetra.enumerated() {
                        vertices[base + k] = Vertex(position: center + corner * size, normal: corner)
                    }
                }
            }
        }
    }

    // MARK: - Original helpers

    /// `generateParticlePosition(shape: 'sphere')`: uniform in a ball of the inner radius.
    private static func spawnPosition(_ params: Params) -> SIMD3<Float> {
        let radius = params.sphereRadius * params.innerSphereRadius
        let theta = Float.random(in: 0..<(2 * .pi))
        let phi = acos(Float.random(in: -1...1))
        let r = cbrt(Float.random(in: 0...1)) * radius
        return SIMD3(r * sin(phi) * cos(theta), r * sin(phi) * sin(theta), r * cos(phi))
    }

    /// `generateNewNoiseScale`: move the noise scale a random number of whole steps up or down, within range.
    private static func newNoiseScale(_ params: Params) -> Float {
        let range = params.maxNoiseScale - params.minNoiseScale
        let step = params.noiseStep > range ? range / 2 : params.noiseStep
        let last = min(max(params.noiseScale, params.minNoiseScale), params.maxNoiseScale)
        let stepsUp = Int(((params.maxNoiseScale - last) / step).rounded(.down))
        let stepsDown = Int(((last - params.minNoiseScale) / step).rounded(.down))
        if stepsUp == 0 && stepsDown == 0 { return last }
        let direction: Float = Bool.random() && stepsDown > 0 ? -1 : 1
        let steps = Int.random(in: 0...(direction == 1 ? stepsUp : stepsDown))
        return min(max(last + direction * Float(steps) * step, params.minNoiseScale), params.maxNoiseScale)
    }

    private static func mix(_ a: UIColor, _ b: UIColor, _ t: CGFloat) -> UIColor {
        var (ar, ag, ab, aa): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var (br, bg, bb, ba): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return UIColor(red: ar + (br - ar) * t, green: ag + (bg - ag) * t, blue: ab + (bb - ab) * t, alpha: 1)
    }
}
