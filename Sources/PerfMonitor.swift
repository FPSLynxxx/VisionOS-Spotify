import Darwin.Mach
import Foundation
import os
import QuartzCore

/// Deep low-overhead profiler for VisionSpotify:
///   - RealityKit frame pacing (`fps`, `avg`, `p95`, `worst`, hitches > 25 ms)
///   - Off-main-thread stall watchdog with live breadcrumb attribution (captures WHICH section blocked `@MainActor`)
///   - Metal GPU compute telemetry (`LowLevelMesh.replace` wait time, encode time, hardware `gpuStartTime/gpuEndTime`)
///   - Process CPU %, Mach physical memory footprint (`phys_footprint`), and thermal state
///   - Always-on background JSONL logger in `Documents/PerfLogs/` for instant PC sync via `scripts/sync-perf.ps1`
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
        var replaceAvgMs: Double = 0
        var replaceMaxMs: Double = 0
        var encodeAvgMs: Double = 0
        var encodeMaxMs: Double = 0
        var gpuAvgMs: Double = 0
        var gpuMaxMs: Double = 0
        var isActive: Bool = false
    }

    struct SystemStats: Equatable {
        var memoryMB: Double = 0
        var cpuUsagePct: Double = 0
        var thermalState: String = "nominal"
    }

    private struct MetalAccumulator: Sendable {
        var deviceName: String = ""
        var modeName: String = ""
        var activeParticles: Int = 0
        var activeTriangles: Int = 0
        var dispatches: Int = 0
        var skipped: Int = 0
        var replaceTotalSec: Double = 0
        var replaceMaxSec: Double = 0
        var encodeTotalSec: Double = 0
        var encodeMaxSec: Double = 0
        var gpuCount: Int = 0
        var gpuTotalSec: Double = 0
        var gpuMaxSec: Double = 0
    }

    private struct BreadcrumbState: Sendable {
        var activeName: String = "idle"
        var activeStart: Double = 0
        var lastFinishedName: String = "none"
        var lastFinishedMs: Double = 0
        var lastHeartbeat: Double = 0
        var stallReportedForHeartbeat: Bool = false
        var lastStallTime: Double = 0
        var lastStallMs: Double = 0
        var lastStallSection: String = "idle"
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
        /// Process memory, CPU %, and thermal state.
        var system = SystemStats()
    }

    @Published private(set) var snapshot = Snapshot()
    /// Receives the snapshot as JSON each second when `isExportEnabled` is true.
    var exportJSON: ((String) -> Void)?
    var isExportEnabled = false
    /// When true, streams 1-Hz JSONL + hitch forensics to `Documents/PerfLogs/` on a background I/O queue.
    var isFileLoggingEnabled = false

    /// Frames longer than this count as hitches (≈ two missed 90 Hz frames).
    private static let hitchThreshold: Double = 0.025
    private static let frameWindow = 360
    private static let eventLimit = 14
    private static let maxLogBytes: UInt64 = 2 * 1024 * 1024 // 2 MB cap per JSONL file

    private var frameTimes: [Double] = []
    private var frameCursor = 0
    private var hitchTimes: [Double] = []
    private var sectionTotals: [String: (calls: Int, total: Double, max: Double)] = [:]
    private var asyncTotals: [String: (calls: Int, total: Double, max: Double)] = [:]
    private var events: [String] = []
    private var recentMarks: [(time: Double, text: String)] = []
    private var lastPublish = CACurrentMediaTime()
    private let start = CACurrentMediaTime()
    private var sessionId = UUID().uuidString.prefix(8)

    private let ioQueue = DispatchQueue(label: "com.local.visionspotify.perf-io", qos: .utility)
    private let watchdogQueue = DispatchQueue(label: "com.local.visionspotify.perf-watchdog", qos: .userInitiated)
    private var watchdogSource: DispatchSourceTimer?

    private nonisolated static let metalLock = OSAllocatedUnfairLock(initialState: MetalAccumulator())
    private nonisolated static let breadcrumbLock = OSAllocatedUnfairLock(initialState: BreadcrumbState())

    private init() {}

    // MARK: - Metal Compute Telemetry (Thread-Safe, Any Thread)

    nonisolated static func recordMetalEncode(
        deviceName: String,
        modeName: String,
        particles: Int,
        triangles: Int,
        replaceSeconds: Double = 0,
        encodeSeconds: Double
    ) {
        guard encodeSeconds.isFinite, encodeSeconds >= 0 else { return }
        let safeReplace = (replaceSeconds.isFinite && replaceSeconds >= 0) ? replaceSeconds : 0
        metalLock.withLock { acc in
            acc.deviceName = deviceName
            acc.modeName = modeName
            acc.activeParticles = particles
            acc.activeTriangles = triangles
            acc.dispatches += 1
            acc.replaceTotalSec += safeReplace
            acc.replaceMaxSec = max(acc.replaceMaxSec, safeReplace)
            acc.encodeTotalSec += encodeSeconds
            acc.encodeMaxSec = max(acc.encodeMaxSec, encodeSeconds)
        }
    }

    nonisolated static func recordMetalGPU(seconds: Double) {
        guard seconds.isFinite, seconds > 0, seconds < 1.0 else { return }
        metalLock.withLock { acc in
            acc.gpuCount += 1
            acc.gpuTotalSec += seconds
            acc.gpuMaxSec = max(acc.gpuMaxSec, seconds)
        }
    }

    nonisolated static func recordMetalBackpressureSkip() {
        metalLock.withLock { acc in
            acc.skipped += 1
        }
    }

    // MARK: - Lifecycle

    func reset() {
        frameTimes.removeAll(keepingCapacity: true)
        frameCursor = 0
        hitchTimes.removeAll(keepingCapacity: true)
        sectionTotals.removeAll(keepingCapacity: true)
        asyncTotals.removeAll(keepingCapacity: true)
        sessionId = UUID().uuidString.prefix(8)
        let now = CACurrentMediaTime()
        Self.metalLock.withLock { acc in
            acc.dispatches = 0
            acc.skipped = 0
            acc.replaceTotalSec = 0
            acc.replaceMaxSec = 0
            acc.encodeTotalSec = 0
            acc.encodeMaxSec = 0
            acc.gpuCount = 0
            acc.gpuTotalSec = 0
            acc.gpuMaxSec = 0
        }
        Self.breadcrumbLock.withLock { b in
            b.activeName = "idle"
            b.activeStart = 0
            b.lastHeartbeat = now
            b.stallReportedForHeartbeat = false
            b.lastStallTime = 0
            b.lastStallMs = 0
            b.lastStallSection = "idle"
        }
        lastPublish = now
    }

    func startSessionLogging(tag: String = "immersive") {
        isFileLoggingEnabled = true
        startMainThreadWatchdog()
        let sid = String(sessionId)
        let iso = ISO8601DateFormatter().string(from: Date())
        let header: [String: Any] = [
            "type": "session_start",
            "session": sid,
            "tag": tag,
            "isoTime": iso
        ]
        if let line = Self.encodeJSONLine(header) {
            writeLineAsync(line, filename: "perf-session.jsonl")
            writeLineAsync(line, filename: "perf-hitches.jsonl")
            let initialSnap = Self.json(snapshot, session: sid, tSec: 0)
            ioQueue.async {
                Self.writeLatestSync(initialSnap)
            }
        }
    }

    func stopSessionLogging() {
        isFileLoggingEnabled = false
        stopMainThreadWatchdog()
    }

    // MARK: - Frame & Section Measurement

    func recordFrame(deltaTime: Double) {
        let now = CACurrentMediaTime()
        Self.breadcrumbLock.withLock { b in
            b.lastHeartbeat = now
            b.stallReportedForHeartbeat = false
        }

        guard deltaTime.isFinite, deltaTime > 0, deltaTime < 1.0 else { return }
        if frameTimes.count < Self.frameWindow {
            frameTimes.append(deltaTime)
        } else {
            frameTimes[frameCursor] = deltaTime
            frameCursor = (frameCursor + 1) % Self.frameWindow
        }
        if deltaTime > Self.hitchThreshold {
            hitchTimes.append(now)
            let cause = recentMarks.last(where: { now - $0.time < 0.75 })?.text
            let bSnap = Self.breadcrumbLock.withLock { $0 }
            let recentStall: (ms: Double, section: String)? = (now - bSnap.lastStallTime < 0.25 && bSnap.lastStallMs > 0)
                ? (bSnap.lastStallMs, bSnap.lastStallSection)
                : nil
            let origin: String
            if let recentStall {
                origin = String(format: " · main blocked %.0f ms [%@]", recentStall.ms, recentStall.section)
            } else {
                origin = " · main free (last: \(bSnap.lastFinishedName) \(String(format: "%.1f", bSnap.lastFinishedMs))ms)"
            }
            let summary = String(format: "hitch %.0f ms", deltaTime * 1000) + origin + (cause.map { " after \($0)" } ?? "")
            logEvent(summary)

            if isFileLoggingEnabled {
                let record: [String: Any] = [
                    "type": "hitch",
                    "session": String(sessionId),
                    "tSec": round((now - start) * 100) / 100,
                    "isoTime": ISO8601DateFormatter().string(from: Date()),
                    "frameMs": round(deltaTime * 10000) / 10,
                    "mainBlockedMs": round((recentStall?.ms ?? 0) * 10) / 10,
                    "blockedIn": recentStall?.section ?? "none",
                    "lastSection": bSnap.lastFinishedName,
                    "lastSectionMs": round(bSnap.lastFinishedMs * 100) / 100,
                    "recentMark": cause ?? ""
                ]
                if let line = Self.encodeJSONLine(record) {
                    writeLineAsync(line, filename: "perf-hitches.jsonl")
                }
            }
        }
        if now - lastPublish >= 1.0 { publish(now: now) }
    }

    /// Time a main-thread section AND expose it to the background stall watchdog while running.
    func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let begin = CACurrentMediaTime()
        let prev = Self.breadcrumbLock.withLock { b -> (String, Double) in
            let old = (b.activeName, b.activeStart)
            b.activeName = name
            b.activeStart = begin
            return old
        }
        defer {
            let elapsed = CACurrentMediaTime() - begin
            Self.breadcrumbLock.withLock { b in
                b.activeName = prev.0
                b.activeStart = prev.1
                b.lastFinishedName = name
                b.lastFinishedMs = elapsed * 1000.0
            }
            add(name, seconds: elapsed, to: &sectionTotals)
        }
        return try body()
    }

    func count(_ name: String) {
        add(name, seconds: 0, to: &sectionTotals)
    }

    // MARK: - Off-Main-Thread Stall Watchdog (Zero RunLoop.main Timer Overhead!)

    func startMainThreadWatchdog() {
        guard watchdogSource == nil else { return }
        let now = CACurrentMediaTime()
        Self.breadcrumbLock.withLock { b in
            b.lastHeartbeat = now
            b.stallReportedForHeartbeat = false
        }

        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let checkNow = CACurrentMediaTime()
            let stallInfo: (ms: Double, section: String, lastDone: String, lastDoneMs: Double)? = Self.breadcrumbLock.withLock { b in
                let gap = checkNow - b.lastHeartbeat
                if gap > 0.080 && !b.stallReportedForHeartbeat {
                    b.stallReportedForHeartbeat = true
                    let section = (b.activeName == "idle")
                        ? "system/SwiftUI/RealityKit (after \(b.lastFinishedName))"
                        : b.activeName
                    b.lastStallTime = checkNow
                    b.lastStallMs = gap * 1000.0
                    b.lastStallSection = section
                    return (gap * 1000.0, section, b.lastFinishedName, b.lastFinishedMs)
                }
                return nil
            }

            // Ping @MainActor asynchronously to refresh heartbeat even if RealityKit pauses frames.
            DispatchQueue.main.async {
                let pingNow = CACurrentMediaTime()
                Self.breadcrumbLock.withLock { b in
                    b.lastHeartbeat = pingNow
                    b.stallReportedForHeartbeat = false
                }
            }

            if let stallInfo {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.add("main stall [\(stallInfo.section)]", seconds: stallInfo.ms / 1000.0, to: &self.sectionTotals)
                }
            }
        }
        timer.resume()
        watchdogSource = timer
    }

    func stopMainThreadWatchdog() {
        watchdogSource?.cancel()
        watchdogSource = nil
    }

    func recordAsync(_ name: String, seconds: Double) {
        add(name, seconds: seconds, to: &asyncTotals)
    }

    func mark(_ text: String) {
        let now = CACurrentMediaTime()
        recentMarks.append((now, text))
        if recentMarks.count > 8 { recentMarks.removeFirst(recentMarks.count - 8) }
        logEvent(text)
    }

    // MARK: - Snapshot & Background Disk Sync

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
        next.system = SystemStats(
            memoryMB: Self.currentMemoryMB(),
            cpuUsagePct: Self.currentCPUUsagePct(),
            thermalState: Self.thermalStateLabel()
        )
        sectionTotals.removeAll(keepingCapacity: true)
        asyncTotals.removeAll(keepingCapacity: true)

        if next != snapshot { snapshot = next }

        let shouldSerialize = isFileLoggingEnabled || (isExportEnabled && exportJSON != nil)
        if shouldSerialize {
            let snapCopy = next
            let sid = String(sessionId)
            let tSec = round((now - start) * 100) / 100
            let exportClosure = isExportEnabled ? exportJSON : nil
            let writeFiles = isFileLoggingEnabled
            ioQueue.async {
                let json = Self.json(snapCopy, session: sid, tSec: tSec)
                if writeFiles {
                    Self.writeLatestSync(json)
                    Self.appendLineSync(json, filename: "perf-session.jsonl")
                }
                if let exportClosure {
                    DispatchQueue.main.async {
                        exportClosure(json)
                    }
                }
            }
        }
    }

    private func writeLineAsync(_ line: String, filename: String) {
        ioQueue.async {
            Self.appendLineSync(line, filename: filename)
        }
    }

    private nonisolated static func perfDirectoryURL() -> URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = docs.appendingPathComponent("PerfLogs", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private nonisolated static func writeLatestSync(_ json: String) {
        guard let dir = perfDirectoryURL(), let data = (json + "\n").data(using: .utf8) else { return }
        let url = dir.appendingPathComponent("perf-latest.json")
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func appendLineSync(_ line: String, filename: String) {
        guard let dir = perfDirectoryURL(), let data = (line + "\n").data(using: .utf8) else { return }
        let url = dir.appendingPathComponent(filename)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? UInt64,
               size > maxLogBytes {
                // Keep file bounded: rotate previous file and start fresh.
                let backup = dir.appendingPathComponent(filename + ".prev")
                try? fm.removeItem(at: backup)
                try? fm.moveItem(at: url, to: backup)
            }
        }
        if !fm.fileExists(atPath: url.path) {
            try? data.write(to: url, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    private func drainMetalStats() -> MetalStats {
        let acc = Self.metalLock.withLock { state -> MetalAccumulator in
            let copy = state
            state.dispatches = 0
            state.skipped = 0
            state.replaceTotalSec = 0
            state.replaceMaxSec = 0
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
            replaceAvgMs: Self.finite(acc.replaceTotalSec / encDiv * 1000),
            replaceMaxMs: Self.finite(acc.replaceMaxSec * 1000),
            encodeAvgMs: Self.finite(acc.encodeTotalSec / encDiv * 1000),
            encodeMaxMs: Self.finite(acc.encodeMaxSec * 1000),
            gpuAvgMs: Self.finite(acc.gpuTotalSec / gpuDiv * 1000),
            gpuMaxMs: Self.finite(acc.gpuMaxSec * 1000),
            isActive: true
        )
    }

    // MARK: - Process Memory, CPU & Thermal (Mach APIs)

    private nonisolated static func currentMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private nonisolated static func currentCPUUsagePct() -> Double {
        var threads: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &threadCount) == KERN_SUCCESS,
              let threadList = threads else { return 0 }
        defer {
            for i in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, threadList[i])
            }
            vm_deallocate(
                mach_task_self_,
                vm_address_t(bitPattern: threadList),
                vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.stride)
            )
        }
        var totalPct: Double = 0
        for i in 0..<Int(threadCount) {
            var tInfo = thread_basic_info()
            var tInfoCount = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &tInfo) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(tInfoCount)) {
                    thread_info(threadList[i], thread_flavor_t(THREAD_BASIC_INFO), $0, &tInfoCount)
                }
            }
            if kr == KERN_SUCCESS, (tInfo.flags & TH_FLAGS_IDLE) == 0 {
                totalPct += Double(tInfo.cpu_usage) / Double(TH_USAGE_SCALE) * 100.0
            }
        }
        return totalPct
    }

    private nonisolated static func thermalStateLabel() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private nonisolated static func finite(_ value: Double) -> Double {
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

    private nonisolated static func encodeJSONLine(_ object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    private nonisolated static func json(_ snapshot: Snapshot, session: String, tSec: Double) -> String {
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
            "type": "sample",
            "session": session,
            "tSec": tSec,
            "isoTime": ISO8601DateFormatter().string(from: Date()),
            "fps": round(finite(snapshot.fps) * 10) / 10,
            "avgFrameMs": round(finite(snapshot.averageFrameMs) * 100) / 100,
            "p95FrameMs": round(finite(snapshot.p95FrameMs) * 100) / 100,
            "worstFrameMs": round(finite(snapshot.worstFrameMs) * 100) / 100,
            "hitchesLastMinute": snapshot.hitchesLastMinute,
            "sections": sectionList(snapshot.sections),
            "async": sectionList(snapshot.asyncWork),
            "events": snapshot.events,
            "system": [
                "memoryMB": round(finite(snapshot.system.memoryMB) * 10) / 10,
                "cpuUsagePct": round(finite(snapshot.system.cpuUsagePct) * 10) / 10,
                "thermal": snapshot.system.thermalState
            ],
            "metal": [
                "active": snapshot.metal.isActive,
                "device": snapshot.metal.deviceName,
                "mode": snapshot.metal.modeName,
                "particles": snapshot.metal.activeParticles,
                "triangles": snapshot.metal.activeTriangles,
                "dispatchesPerSec": snapshot.metal.dispatchesPerSec,
                "skippedFrames": snapshot.metal.skippedFrames,
                "replaceAvgMs": round(finite(snapshot.metal.replaceAvgMs) * 100) / 100,
                "replaceMaxMs": round(finite(snapshot.metal.replaceMaxMs) * 100) / 100,
                "encodeAvgMs": round(finite(snapshot.metal.encodeAvgMs) * 100) / 100,
                "encodeMaxMs": round(finite(snapshot.metal.encodeMaxMs) * 100) / 100,
                "gpuAvgMs": round(finite(snapshot.metal.gpuAvgMs) * 100) / 100,
                "gpuMaxMs": round(finite(snapshot.metal.gpuMaxMs) * 100) / 100
            ]
        ]
        return encodeJSONLine(object) ?? "{}"
    }
}
