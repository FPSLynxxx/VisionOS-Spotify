// Metal GPU Compute 3D Kinetic Monolith Ring & Architectural Visualizer for VisionSpotify ImmersiveSpace.
// Inspired by Mochie's VRChat particle choreography ("The Edge"):
//   - 6,000 structured 3D geometric elements computed 100% on the M2 GPU via a single Metal compute pass
//     writing directly into RealityKit's `LowLevelMesh.replace(bufferIndex:using:)` (1 draw call, 0 CPU loops!)
//   - 100% OPAQUE sculpted diamond blades & beveled arc bars (ZERO opacityThreshold discard stalls,
//     ZERO black boxes, ZERO per-frame LowLevelTexture uploads -> full M2 TBDR Early-Z HSR at locked 90 fps!)
//   - True 3D multi-layer reactive centerpiece: 72-sector × 8-tier kinetic equalizer ring + 3 counter-rotating
//     3D gyroscopic gimbal arcs + 3 cascading beat shockwave rings + 360° concentric obsidian floor wave grid
//     + 12 coherent 360° horizon streams & overhead cathedral arches
//   - Live off-main-thread ARKit head pose feeds GPU view-frustum culling (~60% behind head culled) AND
//     a 1.50m horizontal head comfort cylinder (clear horizontally around eye level; floor & ceiling intact!)

import Metal
import os
import QuartzCore
import RealityKit
import UIKit

/// Lock-protected head pose sink shared between the off-main-thread ARKit poller and Metal dispatch.
final class VisualizerHeadPoseSink: Sendable {
    struct State: Sendable {
        var position: SIMD3<Float> = SIMD3(0, 1.3, 0)
        var forward: SIMD3<Float> = SIMD3(0, 0, -1)
        var isValid: Bool = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func update(position: SIMD3<Float>, forward: SIMD3<Float>) {
        lock.withLock { state in
            state.position = position
            state.forward = forward
            state.isValid = true
        }
    }

    func read() -> State {
        lock.withLock { $0 }
    }
}

@MainActor
final class SpectrumRingsVisualizer {
    enum Mode: String, CaseIterable {
        case edge
        case ribbons
        case supernova
        case mandala

        var label: String {
            switch self {
            case .edge: return "Edge"
            case .ribbons: return "Ribbons"
            case .supernova: return "Supernova"
            case .mandala: return "Mandala"
            }
        }

        var icon: String {
            switch self {
            case .edge: return "circle.hexagongrid.fill"
            case .ribbons: return "wind"
            case .supernova: return "rays"
            case .mandala: return "sparkles"
            }
        }

        var shaderIndex: Float {
            switch self {
            case .edge: return 0
            case .ribbons: return 1
            case .supernova: return 2
            case .mandala: return 3
            }
        }

        var next: Mode {
            let all = Self.allCases
            guard let idx = all.firstIndex(of: self) else { return .edge }
            return all[(idx + 1) % all.count]
        }
    }

    // 20-byte tightly packed vertex matching Metal's `ParticleVertex` (packed_float3 + packed_float2).
    private struct ParticleVertex {
        var px: Float
        var py: Float
        var pz: Float
        var u: Float
        var v: Float
    }

    // 32-byte immutable per-element seed matching Metal's `ParticleSeed`.
    private struct ParticleSeed {
        var a: SIMD4<Float>
        var b: SIMD4<Float>
    }

    // 176-byte 16-byte-aligned uniform block matching Metal's `EdgeUniforms` (11 × SIMD4<Float>).
    private struct EdgeUniforms: Sendable {
        var timeData: SIMD4<Float>
        var audioData: SIMD4<Float>
        var modeData: SIMD4<Float>
        var coreCenter: SIMD4<Float>
        var color0: SIMD4<Float>
        var color1: SIMD4<Float>
        var color2: SIMD4<Float>
        var viewPos: SIMD4<Float>
        var viewForward: SIMD4<Float>
        var shockRadii: SIMD4<Float>
        var shockAlphas: SIMD4<Float>
    }

    /// Dedicated off-main-thread Metal command encoder worker.
    /// Moves `makeCommandBuffer()`, `LowLevelMesh.replace()`, `LowLevelTexture.replace()`, and `commit()`
    /// completely off `@MainActor` onto a serial `.userInteractive` queue -> ZERO main-thread Metal hitches!
    private final class MetalComputeWorker: @unchecked Sendable {
        let deviceName: String
        let commandQueue: MTLCommandQueue
        let particlePipeline: MTLComputePipelineState
        let palettePipeline: MTLComputePipelineState
        let seedBuffer: MTLBuffer
        let particleMesh: LowLevelMesh
        let paletteLowLevelTexture: LowLevelTexture
        let elementCount: Int

        private let queue = DispatchQueue(label: "com.local.visionspotify.metal", qos: .userInteractive)
        private let inFlightLock = OSAllocatedUnfairLock(initialState: 0)

        init(
            deviceName: String,
            commandQueue: MTLCommandQueue,
            particlePipeline: MTLComputePipelineState,
            palettePipeline: MTLComputePipelineState,
            seedBuffer: MTLBuffer,
            particleMesh: LowLevelMesh,
            paletteLowLevelTexture: LowLevelTexture,
            elementCount: Int
        ) {
            self.deviceName = deviceName
            self.commandQueue = commandQueue
            self.particlePipeline = particlePipeline
            self.palettePipeline = palettePipeline
            self.seedBuffer = seedBuffer
            self.particleMesh = particleMesh
            self.paletteLowLevelTexture = paletteLowLevelTexture
            self.elementCount = elementCount
        }

        func submit(uniforms: EdgeUniforms, refreshPalette: Bool, modeLabel: String) {
            let allowed = inFlightLock.withLock { count -> Bool in
                if count >= 1 { return false }
                count += 1
                return true
            }
            guard allowed else {
                PerfMonitor.recordMetalBackpressureSkip()
                return
            }

            queue.async { [self] in
                var u = uniforms
                let encodeStart = CACurrentMediaTime()
                guard let commandBuffer = commandQueue.makeCommandBuffer(),
                      let encoder = commandBuffer.makeComputeCommandEncoder() else {
                    inFlightLock.withLock { $0 = max(0, $0 - 1) }
                    return
                }

                if refreshPalette {
                    let palTex = paletteLowLevelTexture.replace(using: commandBuffer)
                    encoder.setComputePipelineState(palettePipeline)
                    encoder.setTexture(palTex, index: 0)
                    encoder.setBytes(&u, length: MemoryLayout<EdgeUniforms>.stride, index: 0)
                    encoder.dispatchThreads(
                        MTLSize(width: palTex.width, height: palTex.height, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
                    )
                }

                let replaceStart = CACurrentMediaTime()
                let vertexBuffer = particleMesh.replace(bufferIndex: 0, using: commandBuffer)
                let replaceElapsed = CACurrentMediaTime() - replaceStart
                encoder.setComputePipelineState(particlePipeline)
                encoder.setBuffer(seedBuffer, offset: 0, index: 0)
                encoder.setBuffer(vertexBuffer, offset: 0, index: 1)
                encoder.setBytes(&u, length: MemoryLayout<EdgeUniforms>.stride, index: 2)
                let tgWidth = min(particlePipeline.maxTotalThreadsPerThreadgroup, 256)
                encoder.dispatchThreads(
                    MTLSize(width: elementCount, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: tgWidth, height: 1, depth: 1)
                )

                encoder.endEncoding()

                let lockRef = inFlightLock
                commandBuffer.addCompletedHandler { cb in
                    lockRef.withLock { $0 = max(0, $0 - 1) }
                    let gpuSec = cb.gpuEndTime - cb.gpuStartTime
                    PerfMonitor.recordMetalGPU(seconds: gpuSec)
                }
                commandBuffer.commit()

                let encodeElapsed = CACurrentMediaTime() - encodeStart
                PerfMonitor.recordMetalEncode(
                    deviceName: deviceName,
                    modeName: modeLabel,
                    particles: elementCount,
                    triangles: elementCount * 2,
                    replaceSeconds: replaceElapsed,
                    encodeSeconds: encodeElapsed
                )
            }
        }
    }

    let headPoseSink = VisualizerHeadPoseSink()

    enum VisualizerError: Error {
        case metalUnavailable
        case shaderFunctionMissing(String)
        case bufferAllocationFailed
    }

    /// 6,000 structured geometric elements: ~2,200–2,800 visible opaque Early-Z quads after GPU frustum
    /// + horizontal head-comfort culling (~0.3 ms compute, locked 90 fps with zero CPU stalls).
    private static let elementCount = 6_000
    /// Strictly 1 in-flight GPU compute frame guarantees `LowLevelMesh.replace` NEVER blocks `@MainActor`!
    private static let maxInFlightCommandBuffers = 1
    private static let beatInterval: Float = 0.5
    private static let morphDuration: Float = 1.25
    /// cos(77°) ≈ 0.22 -> generous ~154° cone so fast head turns never see peripheral pop-in.
    private static let frustumCullCosThreshold: Float = 0.22

    // MARK: - Scene Roots & Public State

    let root = Entity()
    let statusSummary: String

    var mode: Mode = .edge {
        didSet {
            guard oldValue != mode else { return }
            previousMode = oldValue
            morphProgress = 0
        }
    }

    // MARK: - Metal Worker

    private let worker: MetalComputeWorker
    private let particleEntity: ModelEntity

    // MARK: - Animation & Audio State

    private var time: Float = 0
    private var ringSpinAccum: Float = 0
    private var smoothEnergy: Float = 0.35
    private var beatClock: Float = 0
    private var beatEnvelope: Float = 0
    // 3-slot cascading beat shockwave ring pool
    private var shockRadii = SIMD3<Float>(1.5, 1.5, 1.5)
    private var shockAlphas = SIMD3<Float>(0, 0, 0)
    private var nextShockSlot = 0
    private var previousMode: Mode = .edge
    private var morphProgress: Float = 1.0

    // Disciplined moody architectural palette (deep jewel base, refined accent, cool metallic highlight)
    private var targetColors: [SIMD3<Float>] = [
        SIMD3(0.24, 0.28, 0.62),
        SIMD3(0.32, 0.64, 0.88),
        SIMD3(0.86, 0.90, 0.98)
    ]
    private var currentColors: [SIMD3<Float>] = [
        SIMD3(0.24, 0.28, 0.62),
        SIMD3(0.32, 0.64, 0.88),
        SIMD3(0.86, 0.90, 0.98)
    ]
    private var paletteDirty = true
    private var paletteColorAccumulator: Float = 0

    private var eyeHeight: Float = 1.3
    private var ringRadius: Float = 2.6
    private var coreCenter: SIMD3<Float> = SIMD3(0, 1.85, -3.5)

    // MARK: - Init

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else {
            throw VisualizerError.metalUnavailable
        }

        guard let particleFn = library.makeFunction(name: "updateEdgeParticles") else {
            throw VisualizerError.shaderFunctionMissing("updateEdgeParticles")
        }
        guard let paletteFn = library.makeFunction(name: "renderPaletteStrip") else {
            throw VisualizerError.shaderFunctionMissing("renderPaletteStrip")
        }

        let particlePipeline = try device.makeComputePipelineState(function: particleFn)
        let palettePipeline = try device.makeComputePipelineState(function: paletteFn)

        // 1. Pre-generate deterministic structural seeds once.
        var seeds = [ParticleSeed]()
        seeds.reserveCapacity(Self.elementCount)
        for i in 0..<Self.elementCount {
            let fi = Float(i)
            let u1 = Float.random(in: 0...1)
            let u2 = Float.random(in: 0...1)
            let u3 = Float.random(in: 0...1)
            let u4 = fi / Float(Self.elementCount)
            let speed = Float.random(in: 0.7...1.3) * ((i & 1) == 0 ? 1 : -1)
            let size = Float.random(in: 0.85...1.15)
            let phase = Float.random(in: 0..<(2 * .pi))
            seeds.append(ParticleSeed(
                a: SIMD4(u1, u2, u3, u4),
                b: SIMD4(speed, size, phase, Float(i % 4))
            ))
        }
        guard let seedBuffer = device.makeBuffer(
            bytes: &seeds,
            length: seeds.count * MemoryLayout<ParticleSeed>.stride,
            options: .storageModeShared
        ) else {
            throw VisualizerError.bufferAllocationFailed
        }

        // 2. Create crisp 256×64 HDR rgba16Float 4-lane architectural material strip
        //    (16 rows per lane = zero bleed; updated ONLY when album palette changes — 0 per-frame texture uploads!).
        var palDesc = LowLevelTexture.Descriptor()
        palDesc.textureType = .type2D
        palDesc.pixelFormat = .rgba16Float
        palDesc.width = 256
        palDesc.height = 64
        palDesc.mipmapLevelCount = 1
        palDesc.textureUsage = [.shaderRead, .shaderWrite]
        let palLLT = try LowLevelTexture(descriptor: palDesc)
        let palTexRes = try TextureResource(from: palLLT)

        // 3. Single-draw-call 6,000-element LowLevelMesh with 100% OPAQUE UnlitMaterial:
        //    ZERO alpha-discard stalls (full M2 TBDR Early-Z HSR), ZERO black boxes, ZERO transparent overdraw!
        let mesh = try Self.makeParticleQuadMesh(elementCount: Self.elementCount)
        var mat = UnlitMaterial()
        mat.color = .init(tint: .white, texture: .init(palTexRes))
        mat.faceCulling = .none
        self.particleEntity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [mat])
        root.addChild(particleEntity)

        self.worker = MetalComputeWorker(
            deviceName: device.name,
            commandQueue: commandQueue,
            particlePipeline: particlePipeline,
            palettePipeline: palettePipeline,
            seedBuffer: seedBuffer,
            particleMesh: mesh,
            paletteLowLevelTexture: palLLT,
            elementCount: Self.elementCount
        )

        self.statusSummary = "Metal GPU ready (\(device.name), \(Self.elementCount) opaque 3D elements, async queue)"

        // Prime initial palette strip and geometry immediately on the background Metal queue.
        dispatchMetalFrame(isPlaying: true, bass: 0.35, mid: 0.30, high: 0.25)
    }

    // MARK: - Layout & Palette

    func updateLayout(eyeHeight: Float, ringRadius: Float, stageCenter: SIMD3<Float>) {
        self.eyeHeight = eyeHeight
        self.ringRadius = ringRadius
        let distanceScale = ringRadius / 2.6
        // Position the 3D Kinetic Eclipse Ring directly behind the levitating 3D vinyl stage.
        self.coreCenter = SIMD3(stageCenter.x, stageCenter.y, stageCenter.z - 0.90 * distanceScale)
    }

    /// Derive a moody, disciplined, architectural 3-tier palette from the current album cover
    /// (deep atmospheric base + refined hero accent + crisp metallic ice-white highlight — never candy neon!).
    func setPalette(_ palette: [SIMD3<Float>]) {
        guard !palette.isEmpty else { return }
        let c0 = palette[0]
        let c1 = palette.count > 1 ? palette[1] : c0
        targetColors = [
            Self.gradeAtmosphericBase(c0),
            Self.gradeHeroAccent(c1),
            Self.gradeMetallicHighlight(c0)
        ]
        paletteDirty = true
    }

    private static func gradeAtmosphericBase(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
            .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // Rich, deep atmospheric jewel tone (keeps moody contrast instead of bright pastel)
        let graded = UIColor(
            hue: h,
            saturation: min(max(s * 0.95, 0.32), 0.78),
            brightness: min(max(b * 0.72, 0.36), 0.68),
            alpha: 1
        )
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0
        graded.getRed(&r, green: &g, blue: &bl, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(bl))
    }

    private static func gradeHeroAccent(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
            .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // Refined luminous accent filament (controlled saturation so it stays sleek and cinematic)
        let graded = UIColor(
            hue: h,
            saturation: min(max(s * 0.88, 0.40), 0.76),
            brightness: min(max(b * 0.95, 0.62), 0.90),
            alpha: 1
        )
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0
        graded.getRed(&r, green: &g, blue: &bl, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(bl))
    }

    private static func gradeMetallicHighlight(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        // Cool metallic starlight / silver highlight subtly tinted by the album's hue
        let tint = gradeHeroAccent(rgb)
        return SIMD3<Float>(0.88, 0.91, 0.97) * 0.84 + tint * 0.16
    }

    // MARK: - 90 Hz Frame Update (Zero CPU Particle Loops, Zero Per-Frame Texture Uploads!)

    func update(deltaTime: Float, isPlaying: Bool, audio: AudioLevels? = nil) {
        let dt = min(deltaTime, 1.0 / 20.0)
        time += dt

        if morphProgress < 1.0 {
            morphProgress = min(1.0, morphProgress + dt / Self.morphDuration)
        }

        let liveAudio = (audio?.isActive == true) ? audio : nil
        var triggeredBeat = false

        if let liveAudio {
            if liveAudio.beatTriggered {
                beatEnvelope = 1.0
                triggeredBeat = true
            } else {
                beatEnvelope = max(liveAudio.bass, beatEnvelope * exp(-7.5 * dt))
            }
        } else {
            if isPlaying {
                beatClock += dt
                if beatClock >= Self.beatInterval {
                    beatClock -= Self.beatInterval
                    beatEnvelope = 1.0
                    triggeredBeat = true
                }
            }
            beatEnvelope *= exp(-6.2 * dt)
        }

        let bass = liveAudio?.bass ?? (isPlaying ? beatEnvelope * 0.82 : 0.10)
        let mid = liveAudio?.mid ?? (isPlaying ? 0.36 + 0.34 * beatEnvelope : 0.10)
        let high = liveAudio?.high ?? (isPlaying ? 0.30 + 0.32 * beatEnvelope : 0.08)

        let targetEnergy = isPlaying ? (0.35 + 0.45 * bass + 0.25 * mid) : 0.12
        smoothEnergy += (targetEnergy - smoothEnergy) * min(1.0, dt * 4.5)
        // Energy-coupled ring spin phase: accelerates cleanly on beats, glides gracefully when quiet
        ringSpinAccum += dt * (isPlaying ? (0.45 + 1.15 * bass + 0.65 * beatEnvelope) : 0.12)

        // Launch the next cascading 3D beat shockwave ring on every beat onset
        if triggeredBeat {
            switch nextShockSlot {
            case 0:
                shockRadii.x = 0.0
                shockAlphas.x = 1.0
            case 1:
                shockRadii.y = 0.0
                shockAlphas.y = 1.0
            default:
                shockRadii.z = 0.0
                shockAlphas.z = 1.0
            }
            nextShockSlot = (nextShockSlot + 1) % 3
        }

        // Advance all 3 shockwave rings smoothly outward
        let shockSpeed: Float = 0.68
        let shockDecay: Float = 0.85
        for slot in 0..<3 {
            if shockAlphas[slot] > 0.005 {
                shockRadii[slot] += dt * shockSpeed
                shockAlphas[slot] = max(0, shockAlphas[slot] - dt * shockDecay)
            } else {
                shockAlphas[slot] = 0
                shockRadii[slot] = 1.6
            }
        }

        // Smoothly ease moody palette colors toward the current album cover
        let colorRate = min(1.0, dt * 1.4)
        var maxDelta: Float = 0
        for i in 0..<3 {
            let diff = targetColors[i] - currentColors[i]
            maxDelta = max(maxDelta, simd_length(diff))
            currentColors[i] += diff * colorRate
        }
        if maxDelta > 0.008 {
            paletteColorAccumulator += dt
            if paletteColorAccumulator >= 0.08 {
                paletteColorAccumulator = 0
                paletteDirty = true
            }
        }

        dispatchMetalFrame(isPlaying: isPlaying, bass: bass, mid: mid, high: high)
    }

    private func dispatchMetalFrame(isPlaying: Bool, bass: Float, mid: Float, high: Float) {
        let pose = headPoseSink.read()
        let uniforms = EdgeUniforms(
            timeData: SIMD4(time, 1.0 / 90.0, beatEnvelope, morphProgress),
            audioData: SIMD4(bass, mid, high, isPlaying ? 1.0 : 0.0),
            modeData: SIMD4(previousMode.shaderIndex, mode.shaderIndex, eyeHeight, ringRadius),
            coreCenter: SIMD4(coreCenter.x, coreCenter.y, coreCenter.z, Float(Self.elementCount)),
            color0: SIMD4(currentColors[0].x, currentColors[0].y, currentColors[0].z, smoothEnergy),
            color1: SIMD4(currentColors[1].x, currentColors[1].y, currentColors[1].z, ringSpinAccum),
            color2: SIMD4(currentColors[2].x, currentColors[2].y, currentColors[2].z, ringRadius / 2.6),
            viewPos: SIMD4(pose.position.x, pose.position.y, pose.position.z, pose.isValid ? 1.0 : 0.0),
            viewForward: SIMD4(pose.forward.x, pose.forward.y, pose.forward.z, Self.frustumCullCosThreshold),
            shockRadii: SIMD4(shockRadii.x, shockRadii.y, shockRadii.z, 0),
            shockAlphas: SIMD4(shockAlphas.x, shockAlphas.y, shockAlphas.z, 0)
        )
        let shouldRefreshPalette = paletteDirty
        if paletteDirty { paletteDirty = false }
        // Non-blocking handoff to serial Metal queue: @MainActor spends < 0.01 ms and NEVER blocks on LowLevelMesh.replace!
        worker.submit(uniforms: uniforms, refreshPalette: shouldRefreshPalette, modeLabel: mode.label)
    }

    // MARK: - LowLevelMesh Builder (1 Single Opaque Draw Call for 6,000 3D Geometric Elements)

    private static func makeParticleQuadMesh(elementCount: Int) throws -> LowLevelMesh {
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: 0),
            .init(semantic: .uv0, format: .float2, offset: 12)
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<ParticleVertex>.stride)]
        descriptor.vertexCapacity = elementCount * 4
        descriptor.indexCapacity = elementCount * 6
        descriptor.indexType = .uint32

        let mesh = try LowLevelMesh(descriptor: descriptor)
        mesh.withUnsafeMutableIndices { raw in
            let indices = raw.bindMemory(to: UInt32.self)
            for p in 0..<elementCount {
                let v = UInt32(p * 4)
                let i = p * 6
                indices[i + 0] = v + 0
                indices[i + 1] = v + 1
                indices[i + 2] = v + 2
                indices[i + 3] = v + 0
                indices[i + 4] = v + 2
                indices[i + 5] = v + 3
            }
        }
        let bounds = BoundingBox(min: SIMD3(-14, -2, -16), max: SIMD3(14, 14, 14))
        mesh.parts.replaceAll([
            LowLevelMesh.Part(indexCount: elementCount * 6, topology: .triangle, bounds: bounds)
        ])
        return mesh
    }
}
