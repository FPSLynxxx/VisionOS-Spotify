// Metal GPU Compute 3D Particle & Fresnel Energy Core Visualizer for VisionSpotify ImmersiveSpace.
// Inspired by Mochie's VRChat particle animations ("The Edge"):
//   - 24,000 HDR additive billboard particles computed 100% on the M2 GPU via Metal compute shaders
//     writing directly into RealityKit's `LowLevelMesh.replace(bufferIndex:using:)` (1 draw call, 0 CPU loops!)
//   - Live 512×512 `rgba16Float` HDR Fresnel Plasma Energy Core rendered on GPU via `LowLevelTexture.replace(using:)`
//   - 4 smoothly morphing 3D choreography formations: Edge, Ribbons, Supernova, Mandala
//   - Built-in CPU encode & hardware GPU execution time profiling (`MTLCommandBuffer.gpuStartTime/gpuEndTime`)

import Metal
import os
import QuartzCore
import RealityKit
import UIKit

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

    // 32-byte immutable per-particle seed matching Metal's `ParticleSeed`.
    private struct ParticleSeed {
        var a: SIMD4<Float>
        var b: SIMD4<Float>
    }

    // 112-byte 16-byte-aligned uniform block matching Metal's `EdgeUniforms`.
    private struct EdgeUniforms {
        var timeData: SIMD4<Float>
        var audioData: SIMD4<Float>
        var modeData: SIMD4<Float>
        var coreCenter: SIMD4<Float>
        var color0: SIMD4<Float>
        var color1: SIMD4<Float>
        var color2: SIMD4<Float>
    }

    enum VisualizerError: Error {
        case metalUnavailable
        case shaderFunctionMissing(String)
        case bufferAllocationFailed
    }

    private static let particleCount = 24_000
    private static let maxInFlightCommandBuffers = 2
    private static let beatInterval: Float = 0.5
    private static let morphDuration: Float = 1.35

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

    // MARK: - Metal Resources

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let particlePipeline: MTLComputePipelineState
    private let atlasPipeline: MTLComputePipelineState
    private let corePipeline: MTLComputePipelineState
    private let seedBuffer: MTLBuffer

    private let particleMesh: LowLevelMesh
    private let particleEntity: ModelEntity
    private let atlasLowLevelTexture: LowLevelTexture
    private let coreLowLevelTexture: LowLevelTexture
    private let coreEntity: ModelEntity

    private let inFlightLock = OSAllocatedUnfairLock(initialState: 0)

    // MARK: - Animation & Audio State

    private var time: Float = 0
    private var beatClock: Float = 0
    private var beatEnvelope: Float = 0
    private var shockwaveRadius: Float = 0.48
    private var shockwaveAlpha: Float = 0
    private var previousMode: Mode = .edge
    private var morphProgress: Float = 1.0

    private var targetColors: [SIMD3<Float>] = [
        SIMD3(0.48, 0.38, 1.0),
        SIMD3(0.25, 0.80, 1.0),
        SIMD3(0.90, 0.35, 0.95)
    ]
    private var currentColors: [SIMD3<Float>] = [
        SIMD3(0.48, 0.38, 1.0),
        SIMD3(0.25, 0.80, 1.0),
        SIMD3(0.90, 0.35, 0.95)
    ]
    private var atlasDirty = true
    private var atlasColorAccumulator: Float = 0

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
        guard let atlasFn = library.makeFunction(name: "renderParticleAtlas") else {
            throw VisualizerError.shaderFunctionMissing("renderParticleAtlas")
        }
        guard let coreFn = library.makeFunction(name: "renderFresnelCore") else {
            throw VisualizerError.shaderFunctionMissing("renderFresnelCore")
        }

        self.particlePipeline = try device.makeComputePipelineState(function: particleFn)
        self.atlasPipeline = try device.makeComputePipelineState(function: atlasFn)
        self.corePipeline = try device.makeComputePipelineState(function: coreFn)

        // 1. Pre-generate 24,000 deterministic-distribution GPU particle seeds once.
        var seeds = [ParticleSeed]()
        seeds.reserveCapacity(Self.particleCount)
        for i in 0..<Self.particleCount {
            let u1 = Float.random(in: 0...1)
            let u2 = Float.random(in: 0...1)
            let u3 = Float.random(in: 0...1)
            let u4 = Float.random(in: 0...1)
            let speed = Float.random(in: 0.45...1.65) * (Bool.random() ? 1 : -1)
            // Mix of crisp tiny stardust pinpoints and slightly larger glowing bokeh sparks
            let size: Float = (i % 9 == 0) ? Float.random(in: 0.022...0.036) : Float.random(in: 0.008...0.019)
            let phase = Float.random(in: 0..<(2 * .pi))
            let colorRoll = Float.random(in: 0...1)
            let tile: Float = colorRoll < 0.36 ? 0 : (colorRoll < 0.68 ? 1 : (colorRoll < 0.86 ? 2 : 3))
            seeds.append(ParticleSeed(
                a: SIMD4(u1, u2, u3, u4),
                b: SIMD4(speed, size, phase, tile)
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

        // 2. Create 256×64 HDR rgba16Float 4-sprite additive particle atlas texture.
        var atlasDesc = LowLevelTexture.Descriptor()
        atlasDesc.textureType = .type2D
        atlasDesc.pixelFormat = .rgba16Float
        atlasDesc.width = 256
        atlasDesc.height = 64
        atlasDesc.mipmapLevelCount = 1
        atlasDesc.textureUsage = [.shaderRead, .shaderWrite]
        let atlasLLT = try LowLevelTexture(descriptor: atlasDesc)
        self.atlasLowLevelTexture = atlasLLT
        let atlasTexRes = try TextureResource(from: atlasLLT)

        // 3. Create 512×512 HDR rgba16Float Fresnel Plasma Energy Core texture.
        var coreDesc = LowLevelTexture.Descriptor()
        coreDesc.textureType = .type2D
        coreDesc.pixelFormat = .rgba16Float
        coreDesc.width = 512
        coreDesc.height = 512
        coreDesc.mipmapLevelCount = 1
        coreDesc.textureUsage = [.shaderRead, .shaderWrite]
        let coreLLT = try LowLevelTexture(descriptor: coreDesc)
        self.coreLowLevelTexture = coreLLT
        let coreTexRes = try TextureResource(from: coreLLT)

        // 4. Create single-draw-call 24,000-quad LowLevelMesh (96,000 verts, 144,000 indices).
        let mesh = try Self.makeParticleQuadMesh(particleCount: Self.particleCount)
        self.particleMesh = mesh
        var particleMat = UnlitMaterial()
        particleMat.color = .init(tint: .white, texture: .init(atlasTexRes))
        particleMat.blending = .transparent(opacity: 1.0)
        particleMat.faceCulling = .none
        self.particleEntity = ModelEntity(mesh: try MeshResource(from: mesh), materials: [particleMat])
        root.addChild(particleEntity)

        // 5. Create Fresnel Plasma Core entity floating behind/around the center stage.
        var coreMat = UnlitMaterial()
        coreMat.color = .init(tint: .white, texture: .init(coreTexRes))
        coreMat.blending = .transparent(opacity: 1.0)
        coreMat.faceCulling = .none
        self.coreEntity = ModelEntity(mesh: .generatePlane(width: 4.8, height: 4.8), materials: [coreMat])
        coreEntity.position = coreCenter
        root.addChild(coreEntity)

        self.statusSummary = "Metal GPU ready (\(device.name), \(Self.particleCount) particles)"

        // Prime initial GPU atlas, core, and particle vertex buffers synchronously once.
        dispatchMetalFrame(isPlaying: true, bass: 0.35, mid: 0.35, high: 0.35)
    }

    // MARK: - Layout & Palette

    func updateLayout(eyeHeight: Float, ringRadius: Float, stageCenter: SIMD3<Float>) {
        self.eyeHeight = eyeHeight
        self.ringRadius = ringRadius
        let distanceScale = ringRadius / 2.6
        // Position the Fresnel Plasma Energy Core directly behind the levitating 3D vinyl stage.
        self.coreCenter = SIMD3(stageCenter.x, stageCenter.y, stageCenter.z - 0.85 * distanceScale)
        coreEntity.position = coreCenter
        coreEntity.scale = SIMD3(repeating: distanceScale)
    }

    /// Sync all Metal shader colors & HDR particle sprites to the current album's vivid RGB palette.
    func setPalette(_ palette: [SIMD3<Float>]) {
        guard !palette.isEmpty else { return }
        let c0 = palette[0]
        let c1 = palette.count > 1 ? palette[1] : c0
        let c2 = palette.count > 2 ? palette[2] : c1
        targetColors = [Self.boostVibrance(c0), Self.boostVibrance(c1), Self.boostVibrance(c2)]
        atlasDirty = true
    }

    private static func boostVibrance(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
            .getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let vivid = UIColor(hue: h, saturation: max(s, 0.72), brightness: max(b, 0.88), alpha: 1)
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0
        vivid.getRed(&r, green: &g, blue: &bl, alpha: &a)
        return SIMD3(Float(r), Float(g), Float(bl))
    }

    // MARK: - 90 Hz Frame Update (Zero CPU Particle Loops — 100% Metal GPU!)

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
                beatEnvelope = max(liveAudio.bass, beatEnvelope * exp(-7.0 * dt))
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

        // Update radial shockwave ring on beat onset
        if triggeredBeat {
            shockwaveRadius = 0.48
            shockwaveAlpha = 1.0
        }
        if shockwaveAlpha > 0.005 {
            shockwaveRadius += dt * 0.78
            shockwaveAlpha = max(0, shockwaveAlpha - dt * 1.45)
        } else {
            shockwaveAlpha = 0
        }

        // Smoothly ease palette colors toward the current album cover
        let colorRate = min(1.0, dt * 1.6)
        var maxDelta: Float = 0
        for i in 0..<3 {
            let diff = targetColors[i] - currentColors[i]
            maxDelta = max(maxDelta, simd_length(diff))
            currentColors[i] += diff * colorRate
        }
        if maxDelta > 0.006 {
            atlasColorAccumulator += dt
            if atlasColorAccumulator >= 0.05 {
                atlasColorAccumulator = 0
                atlasDirty = true
            }
        }

        let bass = liveAudio?.bass ?? (isPlaying ? beatEnvelope * 0.85 : 0.12)
        let mid = liveAudio?.mid ?? (isPlaying ? 0.42 + 0.35 * beatEnvelope : 0.14)
        let high = liveAudio?.high ?? (isPlaying ? 0.36 + 0.34 * beatEnvelope : 0.10)

        // Show Fresnel Core prominently in Edge, Supernova, and Mandala; hide gently in Ribbons
        coreEntity.isEnabled = (mode != .ribbons || morphProgress < 0.85)

        dispatchMetalFrame(isPlaying: isPlaying, bass: bass, mid: mid, high: high)
    }

    private func dispatchMetalFrame(isPlaying: Bool, bass: Float, mid: Float, high: Float) {
        // Backpressure protection: never pile up > 2 in-flight GPU command buffers.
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

        var uniforms = EdgeUniforms(
            timeData: SIMD4(time, 1.0 / 90.0, beatEnvelope, morphProgress),
            audioData: SIMD4(bass, mid, high, isPlaying ? 1.0 : 0.0),
            modeData: SIMD4(previousMode.shaderIndex, mode.shaderIndex, eyeHeight, ringRadius),
            coreCenter: SIMD4(coreCenter.x, coreCenter.y, coreCenter.z, Float(Self.particleCount)),
            color0: SIMD4(currentColors[0].x, currentColors[0].y, currentColors[0].z, shockwaveRadius),
            color1: SIMD4(currentColors[1].x, currentColors[1].y, currentColors[1].z, shockwaveAlpha),
            color2: SIMD4(currentColors[2].x, currentColors[2].y, currentColors[2].z, ringRadius / 2.6)
        )

        // Pass A: Refresh 4×1 HDR particle sprite atlas on GPU whenever album colors shift.
        if atlasDirty {
            atlasDirty = false
            let atlasTex = atlasLowLevelTexture.replace(using: commandBuffer)
            encoder.setComputePipelineState(atlasPipeline)
            encoder.setTexture(atlasTex, index: 0)
            encoder.setBytes(&uniforms, length: MemoryLayout<EdgeUniforms>.stride, index: 0)
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            let grid = MTLSize(width: atlasTex.width, height: atlasTex.height, depth: 1)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)
        }

        // Pass B: Render 512×512 HDR Fresnel Plasma Energy Core live on GPU.
        if coreEntity.isEnabled {
            let coreTex = coreLowLevelTexture.replace(using: commandBuffer)
            encoder.setComputePipelineState(corePipeline)
            encoder.setTexture(coreTex, index: 0)
            encoder.setBytes(&uniforms, length: MemoryLayout<EdgeUniforms>.stride, index: 0)
            let tg = MTLSize(width: 16, height: 16, depth: 1)
            let grid = MTLSize(width: coreTex.width, height: coreTex.height, depth: 1)
            encoder.dispatchThreads(grid, threadsPerThreadgroup: tg)
        }

        // Pass C: Update all 24,000 billboarded HDR particles straight into RealityKit's LowLevelMesh!
        let vertexBuffer = particleMesh.replace(bufferIndex: 0, using: commandBuffer)
        encoder.setComputePipelineState(particlePipeline)
        encoder.setBuffer(seedBuffer, offset: 0, index: 0)
        encoder.setBuffer(vertexBuffer, offset: 0, index: 1)
        encoder.setBytes(&uniforms, length: MemoryLayout<EdgeUniforms>.stride, index: 2)
        let tgWidth = min(particlePipeline.maxTotalThreadsPerThreadgroup, 256)
        encoder.dispatchThreads(
            MTLSize(width: Self.particleCount, height: 1, depth: 1),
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
            deviceName: device.name,
            modeName: mode.label,
            particles: Self.particleCount,
            triangles: Self.particleCount * 2 + (coreEntity.isEnabled ? 2 : 0),
            encodeSeconds: encodeElapsed
        )
    }

    // MARK: - LowLevelMesh Builder (1 Single Draw Call for 24,000 Particle Quads)

    private static func makeParticleQuadMesh(particleCount: Int) throws -> LowLevelMesh {
        var descriptor = LowLevelMesh.Descriptor()
        descriptor.vertexAttributes = [
            .init(semantic: .position, format: .float3, offset: 0),
            .init(semantic: .uv0, format: .float2, offset: 12)
        ]
        descriptor.vertexLayouts = [.init(bufferIndex: 0, bufferStride: MemoryLayout<ParticleVertex>.stride)]
        descriptor.vertexCapacity = particleCount * 4
        descriptor.indexCapacity = particleCount * 6
        descriptor.indexType = .uint32

        let mesh = try LowLevelMesh(descriptor: descriptor)
        mesh.withUnsafeMutableIndices { raw in
            let indices = raw.bindMemory(to: UInt32.self)
            for p in 0..<particleCount {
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
        let bounds = BoundingBox(min: SIMD3(-14, -4, -18), max: SIMD3(14, 14, 14))
        mesh.parts.replaceAll([
            LowLevelMesh.Part(indexCount: particleCount * 6, topology: .triangle, bounds: bounds)
        ])
        return mesh
    }
}
