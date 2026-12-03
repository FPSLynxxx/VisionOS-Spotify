import Foundation
import os
import QuartzCore

/// Lightweight in-app profiler for the immersive space: frame pacing from RealityKit's update loop,
/// main-thread cost of named sections, async load times, Metal GPU compute timing (`gpuStartTime`/`gpuEndTime`),
/// and a log of hitches with the events that preceded them. Publishes a snapshot once a second.
@MainActor
final class PerfMonitor: ObservableObject {
    static let shared = PerfMonitor()

    struct MetalStats: Equatable {
        var deviceName: String = ""
        var modeName: String = ""
        var activeParticles: Int = 0
        var activeTriangles: Int = 0
        var dispatchesPerSec: Int = 0
        var skippedFrames: Int = 0
        var encodeAvgMs: Double = 0
        var encodeMaxMs: Double = 0
        var gpuAvgMs: Double = 0
        var gpuMaxMs: Double = 0
        var isActive: Bool = false
    }

    private struct MetalAccumulator: Sendable {
        var deviceName: String = ""
        var modeName: String = ""
        var activeParticles: Int = 0
        var activeTriangles: Int = 0
        var dispatches: Int = 0
        var skipped: Int = 0
        var encodeTotalSec: Double = 0
        var encodeMaxSec: Double = 0
        var gpuCount: Int = 0
        var gpuTotalSec: Double = 0
        var gpuMaxSec: Double = 0
    }

    struct Section: Equatable, Identifiable {
        let name: String
        let calls: Int
        let averageMs: Double
        let maxMs: Double
        var id: String { name }
    }

    struct Snapshot: Equatable {
        var fps: Double = 0
        var averageFrameMs: Double = 0
        var p95FrameMs: Double = 0
        var worstFrameMs: Double = 0
        var hitchesLastMinute = 0
        /// Main-thread sections measured during the last second.
        var sections: [Section] = []
        /// Async work (downloads, texture creation) finished during the last second.
        var asyncWork: [Section] = []
        /// Most recent first.
        var events: [String] = []
        /// Live Metal GPU compute & particle throughput telemetry.
        var metal = MetalStats()
    }

    @Published private(set) var snapshot = Snapshot()
    /// Receives the snapshot as JSON each second when `isExportEnabled` is true.
    var exportJSON: ((String) -> Void)?
    var isExportEnabled = false

    /// Frames longer than this count as hitches (≈ two missed 90 Hz frames).
    private static let hitchThreshold: Double = 0.025
    private static let frameWindow = 360
    private static let eventLimit = 14

    private var frameTimes: [Double] = []
    private var frameCursor = 0
    private var hitchTimes: [Double] = []
    private var sectionTotals: [String: (calls: Int, total: Double, max: Double)] = [:]
    private var asyncTotals: [String: (calls: Int, total: Double, max: Double)] = [:]
    private var events: [String] = []
    /// Last few marks, used to explain a hitch ("after: song changed …").
    private var recentMarks: [(time: Double, text: String)] = []
    private var lastPublish = CACurrentMediaTime()
    private let start = CACurrentMediaTime()

    private init() {}
    private var watchdog: Timer?
    private var lastStall: (time: Double, ms: Double)?
    private nonisolated static let metalLock = OSAllocatedUnfairLock(initialState: MetalAccumulator())

    /// Record a Metal GPU command-buffer encode on the main thread (CPU dispatch cost + geometry counts).
    nonisolated static func recordMetalEncode(
        deviceName: String,
        modeName: String,
        particles: Int,
        triangles: Int,
        encodeSeconds: Double
    ) {
        guard encodeSeconds.isFinite, encodeSeconds >= 0 else { return }
        metalLock.withLock { acc in
            acc.deviceName = deviceName
            acc.modeName = modeName
            acc.activeParticles = particles
            acc.activeTriangles = triangles
            acc.dispatches += 1
            acc.encodeTotalSec += encodeSeconds
            acc.encodeMaxSec = max(acc.encodeMaxSec, encodeSeconds)
        }
    }

    /// Record hardware GPU shader execution duration from `MTLCommandBuffer.addCompletedHandler` (any thread).
    nonisolated static func recordMetalGPU(seconds: Double) {
        guard seconds.isFinite, seconds > 0, seconds < 1.0 else { return }
        metalLock.withLock { acc in
            acc.gpuCount += 1
            acc.gpuTotalSec += seconds
            acc.gpuMaxSec = max(acc.gpuMaxSec, seconds)
        }
    }

    /// Record a backpressure-skipped Metal dispatch (prevents GPU command queue buildup).
    nonisolated static func recordMetalBackpressureSkip() {
        metalLock.withLock { acc in
            acc.skipped += 1
        }
    }

    /// Reset accumulated counts when opening ImmersiveSpace so idle history doesn't skew the first snapshot.
    func reset() {
        frameTimes.removeAll(keepingCapacity: true)
        frameCursor = 0
        hitchTimes.removeAll(keepingCapacity: true)
        sectionTotals.removeAll(keepingCapacity: true)
        asyncTotals.removeAll(keepingCapacity: true)
        Self.metalLock.withLock { acc in
            acc.dispatches = 0
            acc.skipped = 0
            acc.encodeTotalSec = 0
            acc.encodeMaxSec = 0
            acc.gpuCount = 0
            acc.gpuTotalSec = 0
            acc.gpuMaxSec = 0
        }
        lastPublish = CACurrentMediaTime()
    }

    /// Call once per rendered update with RealityKit's frame delta.
    func recordFrame(deltaTime: Double) {
        guard deltaTime.isFinite, deltaTime > 0, deltaTime < 1.0 else { return }
        if frameTimes.count < Self.frameWindow {
            frameTimes.append(deltaTime)
        } else {
            frameTimes[frameCursor] = deltaTime
            frameCursor = (frameCursor + 1) % Self.frameWindow
        }
        let now = CACurrentMediaTime()
        if deltaTime > Self.hitchThreshold {
            hitchTimes.append(now)
            let cause = recentMarks.last(where: { now - $0.time < 0.75 })?.text
            // A main-thread stall overlapping this frame means our process (UI/JS bridge) caused it;
            // otherwise the frame was dropped by rendering (GPU/compositor, other processes).
            let stall = lastStall.flatMap { now - $0.time < 0.2 ? $0.ms : nil }
            let origin = stall.map { String(format: " · main thread blocked %.0f ms", $0) } ?? " · main thread free"
            logEvent(String(format: "hitch %.0f ms", deltaTime * 1000) + origin + (cause.map { " after \($0)" } ?? ""))
        }
        if now - lastPublish >= 1 { publish(now: now) }
    }

    /// Time a main-thread section.
    func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let begin = CACurrentMediaTime()
        defer { add(name, seconds: CACurrentMediaTime() - begin, to: &sectionTotals) }
        return try body()
    }

    /// Count an occurrence (shown as calls in the main-thread table).
    func count(_ name: String) {
        add(name, seconds: 0, to: &sectionTotals)
    }

    /// A 100 Hz main-run-loop timer; gaps much longer than its period mean the main thread was busy.
    func startMainThreadWatchdog() {
        guard watchdog == nil else { return }
        var last = CACurrentMediaTime()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CACurrentMediaTime()
                let gap = now - last
                last = now
                if gap > 0.03 {
                    PerfMonitor.shared.lastStall = (now, gap * 1000)
                    PerfMonitor.shared.add("main thread stall", seconds: gap, to: &PerfMonitor.shared.sectionTotals)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    func stopMainThreadWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    /// Record the wall time of finished async work (not main-thread cost).
    func recordAsync(_ name: String, seconds: Double) {
        add(name, seconds: seconds, to: &asyncTotals)
    }

    /// Note something that happened (song change, ring rebuild…) so hitches can be attributed.
    func mark(_ text: String) {
        let now = CACurrentMediaTime()
        recentMarks.append((now, text))
        if recentMarks.count > 8 { recentMarks.removeFirst(recentMarks.count - 8) }
        logEvent(text)
    }

    private func add(_ name: String, seconds: Double, to totals: inout [String: (calls: Int, total: Double, max: Double)]) {
        var entry = totals[name] ?? (0, 0, 0)
        entry.calls += 1
        entry.total += seconds
        entry.max = max(entry.max, seconds)
        totals[name] = entry
    }

    private func logEvent(_ text: String) {
        let stamp = String(format: "%6.1fs", CACurrentMediaTime() - start)
        events.insert("\(stamp)  \(text)", at: 0)
        if events.count > Self.eventLimit { events.removeLast(events.count - Self.eventLimit) }
    }

    private func publish(now: Double) {
        lastPublish = now
        hitchTimes.removeAll { now - $0 > 60 }

        var next = Snapshot()
        if !frameTimes.isEmpty {
            let sorted = frameTimes.sorted()
            let total = frameTimes.reduce(0, +)
            next.averageFrameMs = total / Double(frameTimes.count) * 1000
            next.fps = total > 0 ? Double(frameTimes.count) / total : 0
            next.p95FrameMs = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))] * 1000
            next.worstFrameMs = (sorted.last ?? 0) * 1000
        }
        next.hitchesLastMinute = hitchTimes.count
        next.sections = Self.sections(sectionTotals)
        next.asyncWork = Self.sections(asyncTotals)
        next.events = events
        next.metal = drainMetalStats()
        sectionTotals.removeAll(keepingCapacity: true)
        asyncTotals.removeAll(keepingCapacity: true)

        if next != snapshot { snapshot = next }
        if isExportEnabled, let exportJSON { exportJSON(Self.json(next)) }
    }

    private func drainMetalStats() -> MetalStats {
        let acc = Self.metalLock.withLock { state -> MetalAccumulator in
            let copy = state
            state.dispatches = 0
            state.skipped = 0
            state.encodeTotalSec = 0
            state.encodeMaxSec = 0
            state.gpuCount = 0
            state.gpuTotalSec = 0
            state.gpuMaxSec = 0
            return copy
        }
        guard acc.dispatches > 0 || acc.gpuCount > 0 else { return MetalStats() }
        let encDiv = Double(max(acc.dispatches, 1))
        let gpuDiv = Double(max(acc.gpuCount, 1))
        return MetalStats(
            deviceName: acc.deviceName,
            modeName: acc.modeName,
            activeParticles: acc.activeParticles,
            activeTriangles: acc.activeTriangles,
            dispatchesPerSec: acc.dispatches,
            skippedFrames: acc.skipped,
            encodeAvgMs: Self.finite(acc.encodeTotalSec / encDiv * 1000),
            encodeMaxMs: Self.finite(acc.encodeMaxSec * 1000),
            gpuAvgMs: Self.finite(acc.gpuTotalSec / gpuDiv * 1000),
            gpuMaxMs: Self.finite(acc.gpuMaxSec * 1000),
            isActive: true
        )
    }

    private static func finite(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }

    private static func sections(_ totals: [String: (calls: Int, total: Double, max: Double)]) -> [Section] {
        totals.map { name, value in
            let calls = max(value.calls, 1)
            return Section(
                name: name,
                calls: value.calls,
                averageMs: finite(value.total / Double(calls) * 1000),
                maxMs: finite(value.max * 1000)
            )
        }
        .sorted { $0.maxMs > $1.maxMs }
    }

    private static func json(_ snapshot: Snapshot) -> String {
        func sectionList(_ sections: [Section]) -> [[String: Any]] {
            sections.map {
                [
                    "name": $0.name,
                    "calls": $0.calls,
                    "avgMs": round(finite($0.averageMs) * 100) / 100,
                    "maxMs": round(finite($0.maxMs) * 100) / 100
                ]
            }
        }
        let object: [String: Any] = [
            "fps": round(finite(snapshot.fps) * 10) / 10,
            "avgFrameMs": round(finite(snapshot.averageFrameMs) * 100) / 100,
            "p95FrameMs": round(finite(snapshot.p95FrameMs) * 100) / 100,
            "worstFrameMs": round(finite(snapshot.worstFrameMs) * 100) / 100,
            "hitchesLastMinute": snapshot.hitchesLastMinute,
            "sections": sectionList(snapshot.sections),
            "async": sectionList(snapshot.asyncWork),
            "events": snapshot.events,
            "metal": [
                "active": snapshot.metal.isActive,
                "device": snapshot.metal.deviceName,
                "mode": snapshot.metal.modeName,
                "particles": snapshot.metal.activeParticles,
                "triangles": snapshot.metal.activeTriangles,
                "dispatchesPerSec": snapshot.metal.dispatchesPerSec,
                "skippedFrames": snapshot.metal.skippedFrames,
                "encodeAvgMs": round(finite(snapshot.metal.encodeAvgMs) * 100) / 100,
                "encodeMaxMs": round(finite(snapshot.metal.encodeMaxMs) * 100) / 100,
                "gpuAvgMs": round(finite(snapshot.metal.gpuAvgMs) * 100) / 100,
                "gpuMaxMs": round(finite(snapshot.metal.gpuMaxMs) * 100) / 100
            ]
        ]
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
