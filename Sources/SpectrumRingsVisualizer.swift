// Metal GPU Compute Dynamic Particle & Ribbon Visualizer for VisionSpotify ImmersiveSpace.
// Inspired by Mochie's monochrome VRChat particle choreography (Dots, Rising Lines, Fireworks, Vortex):
//   - 6,400 pure `.opaque` elements in 1 single `LowLevelMesh` draw call (0 alpha-discard, 100% M2 Early-Z HSR!):
//       * Pool A (3,520 quads): 220 continuous 16-segment curved 3D ribbon trails with glowing white head tips
//       * Pool B (2,880 quads): razor-crisp camera-facing micro-dots (rippling floor ocean, stardust ring, sparks)
//   - Auto-Choreography smoothly evolves through Dots -> Lines -> Fireworks -> Vortex with 2.2s GPU morphs
//     (and advances on song changes), or lock any single chapter directly from the Immersive controls.
//   - Monochromatic album-hue ramp on pure 0,0,0 OLED black + live 1.50m horizontal head comfort cylinder
//     + off-main-thread 30 Hz ARKit GPU view-frustum culling.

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
        case auto
        case lines
        case dots
        case fireworks
        case vortex

        var label: String {
            switch self {
            case .auto: return "Auto"
            case .lines: return "Lines"
            case .dots: return "Dots"
            case .fireworks: return "Fireworks"
            case .vortex: return "Vortex"
            }
        }

        var icon: String {
            switch self {
            case .auto: return "wand.and.stars"
            case .lines: return "wind"
            case .dots: return "circle.dotted"
            case .fireworks: return "sparkles"
            case .vortex: return "hurricane"
            }
        }

        /// Fixed chapter index for manual modes (`nil` for `.auto`).
        var fixedChapter: Int? {
            switch self {
            case .auto: return nil
            case .lines: return 0
            case .dots: return 1
            case .fireworks: return 2
            case .vortex: return 3
            }
        }

        var next: Mode {
            let all = Self.allCases
            guard let idx = all.firstIndex(of: self) else { return .auto }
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
    private struct EdgeUniforms {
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

    let headPoseSink = VisualizerHeadPoseSink()

    enum VisualizerError: Error {
        case metalUnavailable
        case shaderFunctionMissing(String)
        case bufferAllocationFailed
    }

    /// 6,400 pure `.opaque` elements (220 × 16-segment curved ribbons + 2,880 crisp camera-facing micro-dots).
    private static let elementCount = 6_400
    private static let maxInFlightCommandBuffers = 1
    private static let beatInterval: Float = 0.5
    private static let manualMorphDuration: Float = 1.4
    private static let autoMorphDuration: Float = 2.4
    private static let autoChapterDuration: Float = 20.0
    private static let autoOrder: [Int] = [1, 0, 2, 3] // Dots -> Lines -> Fireworks -> Vortex
    private static let chapterNames: [String] = ["Lines", "Dots", "Fireworks", "Vortex"]
    /// cos(77°) ≈ 0.22 -> generous ~154° cone so fast head turns never see peripheral pop-in.
    private static let frustumCullCosThreshold: Float = 0.22

    // MARK: - Scene Roots & Public State

    let root = Entity()
    let statusSummary: String

    var mode: Mode = .auto {
        didSet {
            guard oldValue != mode else { return }
            if let fixed = mode.fixedChapter {
                transitionChapter(to: fixed, duration: Self.manualMorphDuration)
            } else {
                autoTimer = 0
                let target = Self.autoOrder[autoOrderIndex]
                if target != activeChapter {
                    transitionChapter(to: target, duration: Self.manualMorphDuration)
                }
            }
        }
    }

    // MARK: - Metal Resources (MainActor-synchronized with RealityKit SceneEvents.Update!)

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let particlePipeline: MTLComputePipelineState
    private let palettePipeline: MTLComputePipelineState
    private let seedBuffer: MTLBuffer
    private let particleMesh: LowLevelMesh
    private let paletteLowLevelTexture: LowLevelTexture
    private let particleEntity: ModelEntity
    private let inFlightLock = OSAllocatedUnfairLock(initialState: 0)

    // MARK: - Animation, Auto-Choreography & Monochrome Palette State

    private var time: Float = 0
    private var ringSpinAccum: Float = 0
    private var smoothEnergy: Float = 0.35
    private var beatClock: Float = 0
    private var beatEnvelope: Float = 0
    private var shockRadii = SIMD3<Float>(1.6, 1.6, 1.6)
    private var shockAlphas = SIMD3<Float>(0, 0, 0)
    private var nextShockSlot = 0

    private var previousChapter: Int = 1
    private var activeChapter: Int = 1 // Start in Dots (Stardust Ring & Ocean Ripples)
    private var morphProgress: Float = 1.0
    private var activeMorphDuration: Float = 2.0
    private var autoOrderIndex: Int = 0
    private var autoTimer: Float = 0

    // Default signature Mochie cool periwinkle-lavender monochrome ramp
    private var targetColors: [SIMD3<Float>] = [
        SIMD3(0.28, 0.26, 0.56),
        SIMD3(0.62, 0.58, 0.96),
        SIMD3(0.95, 0.95, 1.00)
    ]
    private var currentColors: [SIMD3<Float>] = [
        SIMD3(0.28, 0.26, 0.56),
        SIMD3(0.62, 0.58, 0.96),
        SIMD3(0.95, 0.95, 1.00)
    ]
    private var paletteDirty = true
    private var paletteColorAccumulator: Float = 0
    private var hasReceivedFirstPalette = false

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
        self.device = device
        self.commandQueue = commandQueue

        guard let particleFn = library.makeFunction(name: "updateEdgeParticles") else {
            throw VisualizerError.shaderFunctionMissing("updateEdgeParticles")
        }
        guard let paletteFn = library.makeFunction(name: "renderPaletteStrip") else {
            throw VisualizerError.shaderFunctionMissing("renderPaletteStrip")
        }

        self.particlePipeline = try device.makeComputePipelineState(function: particleFn)
        self.palettePipeline = try device.makeComputePipelineState(function: paletteFn)

        // 1. Pre-generate deterministic seeds for all 6,400 elements once.
        var seeds = [ParticleSeed]()
        seeds.reserveCapacity(Self.elementCount)
        for i in 0..<Self.elementCount {
            let u1 = Float.random(in: 0...1)
            let u2 = Float.random(in: 0...1)
            let u3 = Float.random(in: 0...1)
            let u4 = Float(i) / Float(Self.elementCount)
            let speed = Float.random(in: 0.65...1.35) * ((i & 1) == 0 ? 1 : -1)
            let size = Float.random(in: 0.80...1.20)
            let phase = Float.random(in: 0..<(2 * .pi))
            let variant = Float.random(in: 0...1)
            seeds.append(ParticleSeed(
                a: SIMD4(u1, u2, u3, u4),
                b: SIMD4(speed, size, phase, variant)
            ))
        }
        guard let seedBuffer = device.makeBuffer(
            bytes: &seeds,
            length: seeds.count * MemoryLayout<ParticleSeed>.stride,
            options: .storageModeShared
        ) else {
            throw VisualizerError.bufferAllocationFailed
        }
        self.seedBuffer = seedBuffer

        // 2. Crisp 256×64 HDR rgba16Float 4-lane monochrome luminance strip (updated ONLY on album change!).
        var palDesc = LowLevelTexture.Descriptor()
        palDesc.textureType = .type2D
        palDesc.pixelFormat = .rgba16Float
        palDesc.width = 256
        palDesc.height = 64
        palDesc.mipmapLevelCount = 1
        palDesc.textureUsage = [.shaderRead, .shaderWrite]
        let palLLT = try LowLevelTexture(descriptor: palDesc)
        self.paletteLowLevelTexture = palLLT
        let palTexRes = try TextureResource(from: palLLT)

        // 3. Single-draw-call 6,400-element LowLevelMesh with 100% OPAQUE UnlitMaterial (full M2 Early-Z HSR!).
        let mesh = try Self.makeParticleQuadMesh(elementCount: Self.elementCount)
        self.particleMesh = mesh
        var mat = UnlitMaterial()
        mat.color = .init(tint: .white, texture: .init(palTexRes))
        mat.faceCulling = .none
        self.particleEntity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [mat])
        root.addChild(particleEntity)

        self.statusSummary = "Metal GPU ready (\(device.name), \(Self.elementCount) opaque ribbons+dots)"

        // Prime initial monochrome strip and geometry safely on @MainActor.
        dispatchMetalFrame(isPlaying: true, bass: 0.30, mid: 0.28, high: 0.24)
    }

    // MARK: - Layout, Choreography & Monochrome Palette

    func updateLayout(eyeHeight: Float, ringRadius: Float, stageCenter: SIMD3<Float>) {
        self.eyeHeight = eyeHeight
        self.ringRadius = ringRadius
        let distanceScale = ringRadius / 2.6
        self.coreCenter = SIMD3(stageCenter.x, stageCenter.y, stageCenter.z - 0.90 * distanceScale)
    }

    /// Derive a cohesive single-hue monochrome ramp from the current album cover
    /// (deep twilight mono -> luminous Mochie filament -> pure blazing white tips).
    /// Also gently advances the Auto-Choreography chapter when a new song starts!
    func setPalette(_ palette: [SIMD3<Float>]) {
        guard !palette.isEmpty else { return }

        // Pick the single cleanest hue from the album art; fall back to iconic cool periwinkle-lavender if gray.
        var bestHue: CGFloat = 0.68
        var bestSat: CGFloat = 0.0
        for rgb in palette {
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
                .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            if s > bestSat && b > 0.18 {
                bestSat = s
                bestHue = h
            }
        }
        let effectiveHue: CGFloat = bestSat > 0.12 ? bestHue : 0.68
        let deepSat: CGFloat = bestSat > 0.12 ? min(max(bestSat * 0.72, 0.34), 0.58) : 0.48
        let midSat: CGFloat = bestSat > 0.12 ? min(max(bestSat * 0.56, 0.26), 0.46) : 0.38

        targetColors = [
            Self.hsbColor(hue: effectiveHue, sat: deepSat, bri: 0.48),
            Self.hsbColor(hue: effectiveHue, sat: midSat, bri: 0.92),
            Self.hsbColor(hue: effectiveHue, sat: 0.08, bri: 1.00)
        ]
        paletteDirty = true

        // On subsequent song changes while in Auto mode, smoothly morph to a fresh visual chapter!
        if hasReceivedFirstPalette && mode == .auto && autoTimer > 5.0 {
            advanceAutoChapter()
        }
        hasReceivedFirstPalette = true
    }

    private static func hsbColor(hue: CGFloat, sat: CGFloat, bri: CGFloat) -> SIMD3<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(hue: hue, saturation: sat, brightness: bri, alpha: 1)
            .getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(b))
    }

    private func transitionChapter(to nextChapter: Int, duration: Float) {
        guard nextChapter != activeChapter else { return }
        previousChapter = activeChapter
        activeChapter = nextChapter
        activeMorphDuration = max(duration, 0.2)
        morphProgress = 0
    }

    private func advanceAutoChapter() {
        autoTimer = 0
        autoOrderIndex = (autoOrderIndex + 1) % Self.autoOrder.count
        transitionChapter(to: Self.autoOrder[autoOrderIndex], duration: Self.autoMorphDuration)
    }

    // MARK: - 90 Hz Frame Update

    func update(deltaTime: Float, isPlaying: Bool, audio: AudioLevels? = nil) {
        let dt = min(deltaTime, 1.0 / 20.0)
        time += dt

        if morphProgress < 1.0 {
            morphProgress = min(1.0, morphProgress + dt / activeMorphDuration)
        }

        // Dynamic Auto-Choreography: organically evolve between Dots, Lines, Fireworks, and Vortex!
        if mode == .auto && isPlaying {
            autoTimer += dt
            if autoTimer >= Self.autoChapterDuration {
                advanceAutoChapter()
            }
        }

        let liveAudio = (audio?.isActive == true) ? audio : nil
        var triggeredBeat = false

        if let liveAudio {
            if liveAudio.beatTriggered {
                beatEnvelope = 1.0
                triggeredBeat = true
            } else {
                beatEnvelope = max(liveAudio.bass, beatEnvelope * exp(-7.2 * dt))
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
            beatEnvelope *= exp(-6.0 * dt)
        }

        let bass = liveAudio?.bass ?? (isPlaying ? beatEnvelope * 0.80 : 0.08)
        let mid = liveAudio?.mid ?? (isPlaying ? 0.36 + 0.34 * beatEnvelope : 0.08)
        let high = liveAudio?.high ?? (isPlaying ? 0.28 + 0.32 * beatEnvelope : 0.06)

        let targetEnergy = isPlaying ? (0.32 + 0.45 * bass + 0.28 * mid) : 0.10
        smoothEnergy += (targetEnergy - smoothEnergy) * min(1.0, dt * 4.0)
        ringSpinAccum += dt * (isPlaying ? (0.42 + 1.05 * bass + 0.55 * beatEnvelope) : 0.10)

        // Cascading 3-slot beat shockwave pool (drives floor ocean ripples)
        if triggeredBeat {
            switch nextShockSlot {
            case 0: shockRadii.x = 0.0; shockAlphas.x = 1.0
            case 1: shockRadii.y = 0.0; shockAlphas.y = 1.0
            default: shockRadii.z = 0.0; shockAlphas.z = 1.0
            }
            nextShockSlot = (nextShockSlot + 1) % 3
        }
        for slot in 0..<3 {
            if shockAlphas[slot] > 0.005 {
                shockRadii[slot] += dt * 0.62
                shockAlphas[slot] = max(0, shockAlphas[slot] - dt * 0.78)
            } else {
                shockAlphas[slot] = 0
                shockRadii[slot] = 1.6
            }
        }

        // Smoothly ease monochrome album hue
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
        let allowed = inFlightLock.withLock { count -> Bool in
            if count >= Self.maxInFlightCommandBuffers { return false }
            count += 1
            return true
        }
        guard allowed else {
            PerfMonitor.recordMetalBackpressureSkip()
            return
        }

        let encodeStart = CACurrentMediaTime()
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            inFlightLock.withLock { $0 = max(0, $0 - 1) }
            return
        }

        let pose = headPoseSink.read()
        var uniforms = EdgeUniforms(
            timeData: SIMD4(time, 1.0 / 90.0, beatEnvelope, morphProgress),
            audioData: SIMD4(bass, mid, high, isPlaying ? 1.0 : 0.0),
            modeData: SIMD4(Float(previousChapter), Float(activeChapter), eyeHeight, ringRadius),
            coreCenter: SIMD4(coreCenter.x, coreCenter.y, coreCenter.z, Float(Self.elementCount)),
            color0: SIMD4(currentColors[0].x, currentColors[0].y, currentColors[0].z, smoothEnergy),
            color1: SIMD4(currentColors[1].x, currentColors[1].y, currentColors[1].z, ringSpinAccum),
            color2: SIMD4(currentColors[2].x, currentColors[2].y, currentColors[2].z, ringRadius / 2.6),
            viewPos: SIMD4(pose.position.x, pose.position.y, pose.position.z, pose.isValid ? 1.0 : 0.0),
            viewForward: SIMD4(pose.forward.x, pose.forward.y, pose.forward.z, Self.frustumCullCosThreshold),
            shockRadii: SIMD4(shockRadii.x, shockRadii.y, shockRadii.z, 0),
            shockAlphas: SIMD4(shockAlphas.x, shockAlphas.y, shockAlphas.z, 0)
        )

        if paletteDirty {
            paletteDirty = false
            let palTex = paletteLowLevelTexture.replace(using: commandBuffer)
            encoder.setComputePipelineState(palettePipeline)
            encoder.setTexture(palTex, index: 0)
            encoder.setBytes(&uniforms, length: MemoryLayout<EdgeUniforms>.stride, index: 0)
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
        encoder.setBytes(&uniforms, length: MemoryLayout<EdgeUniforms>.stride, index: 2)
        let tgWidth = min(particlePipeline.maxTotalThreadsPerThreadgroup, 256)
        encoder.dispatchThreads(
            MTLSize(width: Self.elementCount, height: 1, depth: 1),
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
        let chapterName = Self.chapterNames[min(max(activeChapter, 0), Self.chapterNames.count - 1)]
        let perfLabel = (mode == .auto) ? "Auto·\(chapterName)" : mode.label
        PerfMonitor.recordMetalEncode(
            deviceName: device.name,
            modeName: perfLabel,
            particles: Self.elementCount,
            triangles: Self.elementCount * 2,
            replaceSeconds: replaceElapsed,
            encodeSeconds: encodeElapsed
        )
    }

    // MARK: - LowLevelMesh Builder (1 Single Opaque Draw Call for 6,400 Elements)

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
        let bounds = BoundingBox(min: SIMD3(-16, -2, -16), max: SIMD3(16, 16, 16))
        mesh.parts.replaceAll([
            LowLevelMesh.Part(indexCount: elementCount * 6, topology: .triangle, bounds: bounds)
        ])
        return mesh
    }
}
