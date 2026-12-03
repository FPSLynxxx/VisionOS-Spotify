import Accelerate
import AVFoundation
import Foundation
import os

/// Real-time 3-band FFT + beat-onset snapshot read by the 90 Hz RealityKit loop.
struct AudioLevels: Sendable {
    var bass: Float = 0
    var mid: Float = 0
    var high: Float = 0
    var beatTriggered: Bool = false
    /// True when the mic tap is running AND hearing actual sound (auto-falls back when silent / on AirPods).
    var isActive: Bool = false
}

/// Zero-allocation AVAudioEngine + Accelerate vDSP 1024-point FFT audio analyzer.
/// Taps Vision Pro's microphone array in `.measurement` mode (disables echo-cancellation/AGC)
/// so the 3D 360° visualizer reacts in real time (<15 ms) to bass, mids, highs, and kick-drum beats.
final class AudioReactor: @unchecked Sendable {
    static let shared = AudioReactor()

    private let lock = OSAllocatedUnfairLock(initialState: AudioLevels())
    private var engine: AVAudioEngine?
    private var isRunning = false
    private var isStarting = false

    @MainActor
    var isActiveSession: Bool { isRunning || isStarting }

    // Pre-allocated FFT buffers (used exclusively on the audio tap thread)
    private let fftSize = 1024
    private let log2n: vDSP_Length = 10
    private var fftSetup: FFTSetup?
    private var window: [Float]
    private var windowed: [Float]
    private var realBuf: [Float]
    private var imagBuf: [Float]
    private var magnitudes: [Float]

    // Adaptive rolling AGC & beat onset state (audio tap thread only)
    private var smoothBass: Float = 0
    private var smoothMid: Float = 0
    private var smoothHigh: Float = 0
    private var rollingBassAvg: Float = 0.05
    private var rollingPeak: Float = 0.15
    private var lastBeatTime: Double = 0
    private var lastAudibleTime: Double = 0

    private init() {
        window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        windowed = [Float](repeating: 0, count: fftSize)
        realBuf = [Float](repeating: 0, count: fftSize / 2)
        imagBuf = [Float](repeating: 0, count: fftSize / 2)
        magnitudes = [Float](repeating: 0, count: fftSize / 2)
        fftSetup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))
    }

    deinit {
        if let setup = fftSetup {
            vDSP_destroy_fftsetup(setup)
        }
    }

    /// Consumes and returns the latest FFT snapshot (clears the one-shot `beatTriggered` flag).
    func consumeLevels() -> AudioLevels {
        lock.withLock { state in
            let copy = state
            state.beatTriggered = false
            return copy
        }
    }

    @MainActor
    func start() async -> Bool {
        if isRunning { return true }
        if isStarting { return false }
        isStarting = true
        defer { isStarting = false }

        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            print("[VisionSpotify] Microphone permission denied for Live Audio visualizer.")
            return false
        }

        let session = AVAudioSession.sharedInstance()
        let engine = AVAudioEngine()
        var tapInstalled = false
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP]
            )
            try session.setActive(true)

            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.channelCount > 0, format.sampleRate > 0 else {
                print("[VisionSpotify] AudioReactor: invalid input format.")
                try? session.setCategory(.playback, mode: .default, options: [])
                return false
            }

            let sampleRate = Float(format.sampleRate)
            input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(fftSize), format: format) { [weak self] buffer, _ in
                self?.process(buffer: buffer, sampleRate: sampleRate)
            }
            tapInstalled = true

            self.lastAudibleTime = CFAbsoluteTimeGetCurrent()
            try engine.start()
            self.engine = engine
            self.isRunning = true
            print("[VisionSpotify] AudioReactor live FFT started (\(Int(sampleRate)) Hz).")
            return true
        } catch {
            if tapInstalled {
                engine.inputNode.removeTap(onBus: 0)
            }
            engine.stop()
            try? session.setCategory(.playback, mode: .default, options: [])
            try? session.setActive(true)
            print("[VisionSpotify] AudioReactor failed to start: \(error.localizedDescription)")
            return false
        }
    }

    @MainActor
    func stop() {
        guard isRunning else { return }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        isRunning = false

        lock.withLock { state in
            state = AudioLevels()
        }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
        } catch {
            // Non-fatal
        }
    }

    // MARK: - Real-Time FFT (Audio Tap Thread)

    private func process(buffer: AVAudioPCMBuffer, sampleRate: Float) {
        guard let channelData = buffer.floatChannelData?[0], let fftSetup else { return }
        let frameCount = Int(buffer.frameLength)
        guard frameCount >= fftSize else { return }

        // 1. RMS check for silence / AirPods auto-fallback
        var rms: Float = 0
        vDSP_rmsqv(channelData, 1, &rms, vDSP_Length(fftSize))
        let now = CFAbsoluteTimeGetCurrent()
        if rms > 0.0018 {
            lastAudibleTime = now
        }
        let audible = (now - lastAudibleTime) < 1.8

        guard audible else {
            lock.withLock { state in
                state.bass *= 0.85
                state.mid *= 0.85
                state.high *= 0.85
                state.isActive = false
            }
            return
        }

        // 2. Apply Hann window & run 1024-pt real FFT
        vDSP_vmul(channelData, 1, window, 1, &windowed, 1, vDSP_Length(fftSize))

        let half = fftSize / 2
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                windowed.withUnsafeBytes { raw in
                    let complexPtr = raw.bindMemory(to: DSPComplex.self).baseAddress!
                    vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                }
                vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1, vDSP_Length(half))
            }
        }

        // 3. Aggregate 3 musical frequency bands: Bass (20-180 Hz), Mid (180-2000 Hz), High (2-12 kHz)
        let binHz = sampleRate / Float(fftSize)
        guard binHz > 0 else { return }
        func bandEnergy(lowHz: Float, highHz: Float) -> Float {
            let start = max(1, Int(lowHz / binHz))
            let end = min(half - 1, Int(highHz / binHz))
            guard end > start else { return 0 }
            var sum: Float = 0
            for i in start...end {
                let m = magnitudes[i]
                if m.isFinite && m > 0 { sum += sqrtf(m) }
            }
            return sum / Float(end - start + 1)
        }

        let rawBass = bandEnergy(lowHz: 25, highHz: 180)
        let rawMid = bandEnergy(lowHz: 180, highHz: 2000) * 1.4
        let rawHigh = bandEnergy(lowHz: 2000, highHz: 12000) * 2.2

        // Adaptive gain normalization so quiet & loud songs both feel vibrant
        let frameMax = max(rawBass, rawMid, rawHigh)
        rollingPeak = max(0.08, rollingPeak * 0.992 + frameMax * 0.008)
        let normBass = min(1.0, rawBass / (rollingPeak * 1.35))
        let normMid = min(1.0, rawMid / (rollingPeak * 1.35))
        let normHigh = min(1.0, rawHigh / (rollingPeak * 1.35))

        // Fast attack, smooth decay
        smoothBass = normBass > smoothBass ? (smoothBass * 0.35 + normBass * 0.65) : (smoothBass * 0.82 + normBass * 0.18)
        smoothMid = normMid > smoothMid ? (smoothMid * 0.4 + normMid * 0.6) : (smoothMid * 0.84 + normMid * 0.16)
        smoothHigh = normHigh > smoothHigh ? (smoothHigh * 0.35 + normHigh * 0.65) : (smoothHigh * 0.80 + normHigh * 0.20)

        // Kick-drum beat onset detector (1.42x rolling bass average, 220ms cooldown)
        var beatHit = false
        if normBass > max(0.22, rollingBassAvg * 1.42), (now - lastBeatTime) > 0.22 {
            beatHit = true
            lastBeatTime = now
        }
        rollingBassAvg = rollingBassAvg * 0.94 + normBass * 0.06

        lock.withLock { state in
            state.bass = smoothBass
            state.mid = smoothMid
            state.high = smoothHigh
            if beatHit { state.beatTriggered = true }
            state.isActive = true
        }
    }
}
