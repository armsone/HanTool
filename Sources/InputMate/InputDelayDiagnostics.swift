import Darwin
import Foundation

final class InputDelayDiagnostics {
    static let shared = InputDelayDiagnostics()

    enum Activity: String {
        case keyboard
        case pointer
        case correction
        case activation
        case webFocus
        case webKeyboard
    }

    private struct ResourceSample {
        let cpuPercent: Double
        let residentBytes: UInt64
        let uptimeSeconds: Double
        let wallTimestamp: Double
    }

    private let queue = DispatchQueue(label: "com.hantool.InputDelayDiagnostics", qos: .utility)
    private let stackLock = NSLock()
    private var activityStack: [Activity] = []

    private var timer: DispatchSourceTimer?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var started = false
    private let processStartNs = DispatchTime.now().uptimeNanoseconds

    private var pendingHeartbeatStartNs: UInt64?
    private var pendingHeartbeatWall: Double = 0
    private var stallReportedForCurrentPing = false

    private var previousCPUTime: TimeInterval?
    private var previousSampleNs: UInt64?
    private var tickCount: Int = 0
    private var lastHealthySample: ResourceSample?
    private var lastTrendSnapshotNs: UInt64 = 0
    private var lastSampleAttemptNs: UInt64 = 0
    private var memoryPressureState: String = "unknown"

    private let logFileURL: URL
    private let backupFileURL: URL
    private let maxLogBytes: UInt64 = 256 * 1024
    private let stallThresholdNs: UInt64 = 250_000_000
    private let activityThresholdNs: UInt64 = 150_000_000
    private let trendIntervalNs: UInt64 = 300_000_000_000
    private let sampleRateLimitNs: UInt64 = 60_000_000_000

    private init() {
        activityStack.reserveCapacity(8)
        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/HanTool", isDirectory: true)
        logFileURL = logsDir.appendingPathComponent("input-delay.jsonl")
        backupFileURL = logsDir.appendingPathComponent("input-delay.jsonl.1")
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self, !self.started else { return }
            self.started = true

            self.ensureLogDirectory()
            self.setupMemoryPressureMonitor()
            self.previousCPUTime = Self.processCPUTime()
            self.previousSampleNs = DispatchTime.now().uptimeNanoseconds
            self.recordStartupBaseline()

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                self?.onTimerTick()
            }
            self.timer = timer
            timer.resume()
        }
    }

    func begin(_ activity: Activity) -> UInt64 {
        let now = DispatchTime.now().uptimeNanoseconds
        stackLock.lock()
        activityStack.append(activity)
        stackLock.unlock()
        return now
    }

    func end(_ activity: Activity, _ start: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        stackLock.lock()
        if let idx = activityStack.lastIndex(of: activity) {
            activityStack.remove(at: idx)
        }
        stackLock.unlock()

        let durationNs = now >= start ? now - start : 0
        if durationNs >= activityThresholdNs {
            let label = activity.rawValue
            queue.async { [weak self] in
                self?.recordTimedActivity(label: label, durationNs: durationNs, endNs: now)
            }
        }
    }

    // MARK: - Sampler (queue only)

    private func onTimerTick() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nowWall = Date().timeIntervalSince1970
        tickCount += 1

        if let pendingStart = pendingHeartbeatStartNs {
            let uptimeDeltaSec = Double(nowNs >= pendingStart ? nowNs - pendingStart : 0) / 1_000_000_000.0
            let wallDeltaSec = nowWall - pendingHeartbeatWall

            // Filter system sleep false positives where wall clock jumps far ahead of monotonic uptime.
            if wallDeltaSec - uptimeDeltaSec > 2.0 {
                pendingHeartbeatStartNs = nil
                stallReportedForCurrentPing = false
                return
            }

            let stuckNs = nowNs >= pendingStart ? nowNs - pendingStart : 0
            if stuckNs >= stallThresholdNs && !stallReportedForCurrentPing {
                stallReportedForCurrentPing = true
                let labels = currentActivityLabels()
                let current = captureResourceSample(nowNs: nowNs, nowWall: nowWall)
                let durationMs = Double(stuckNs) / 1_000_000.0
                writeEvent(
                    type: "main_stall",
                    durationMs: durationMs,
                    labels: labels,
                    before: lastHealthySample,
                    during: current,
                    nowNs: nowNs,
                    nowWall: nowWall
                )
                if labels == ["unlabelled"],
                   lastSampleAttemptNs == 0 || (nowNs >= lastSampleAttemptNs && nowNs - lastSampleAttemptNs >= sampleRateLimitNs) {
                    lastSampleAttemptNs = nowNs
                    captureUnlabelledStallCategory(
                        durationMs: durationMs,
                        during: current,
                        stallNs: nowNs,
                        stallWall: nowWall
                    )
                }
            }
        } else {
            pendingHeartbeatStartNs = nowNs
            pendingHeartbeatWall = nowWall
            stallReportedForCurrentPing = false

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.queue.async {
                    self.ackHeartbeat()
                }
            }

            // Rolling 1s healthy sample when not stuck.
            if tickCount % 10 == 0 {
                let sample = captureResourceSample(nowNs: nowNs, nowWall: nowWall)
                lastHealthySample = sample

                if lastTrendSnapshotNs == 0 || (nowNs >= lastTrendSnapshotNs && nowNs - lastTrendSnapshotNs >= trendIntervalNs) {
                    lastTrendSnapshotNs = nowNs
                    writeEvent(
                        type: "resource_snapshot",
                        durationMs: nil,
                        labels: [],
                        before: nil,
                        during: sample,
                        nowNs: nowNs,
                        nowWall: nowWall
                    )
                }
            }
        }
    }

    private func ackHeartbeat() {
        guard let startNs = pendingHeartbeatStartNs else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nowWall = Date().timeIntervalSince1970
        let recoveryNs = nowNs >= startNs ? nowNs - startNs : 0
        let wasStall = stallReportedForCurrentPing

        pendingHeartbeatStartNs = nil
        stallReportedForCurrentPing = false

        if wasStall || recoveryNs >= stallThresholdNs {
            let current = captureResourceSample(nowNs: nowNs, nowWall: nowWall)
            writeEvent(
                type: "main_recovery",
                durationMs: Double(recoveryNs) / 1_000_000.0,
                labels: currentActivityLabels(),
                before: lastHealthySample,
                during: current,
                nowNs: nowNs,
                nowWall: nowWall
            )
        }
    }

    private func recordStartupBaseline() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let nowWall = Date().timeIntervalSince1970
        let sample = captureResourceSample(nowNs: nowNs, nowWall: nowWall)
        lastHealthySample = sample
        lastTrendSnapshotNs = nowNs
        writeEvent(
            type: "startup_baseline",
            durationMs: nil,
            labels: [],
            before: nil,
            during: sample,
            nowNs: nowNs,
            nowWall: nowWall
        )
    }

    private func recordTimedActivity(label: String, durationNs: UInt64, endNs: UInt64) {
        let nowWall = Date().timeIntervalSince1970
        let sample = captureResourceSample(nowNs: endNs, nowWall: nowWall)
        writeEvent(
            type: "timed_activity",
            durationMs: Double(durationNs) / 1_000_000.0,
            labels: [label],
            before: lastHealthySample,
            during: sample,
            nowNs: endNs,
            nowWall: nowWall
        )
    }

    private func currentActivityLabels() -> [String] {
        stackLock.lock()
        defer { stackLock.unlock() }
        if activityStack.isEmpty {
            return ["unlabelled"]
        }
        return activityStack.map { $0.rawValue }
    }

    // MARK: - Unlabelled Stall Sampling

    private func captureUnlabelledStallCategory(
        durationMs: Double,
        during: ResourceSample,
        stallNs: UInt64,
        stallWall: Double
    ) {
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var category = "unknown"
            let process = Process()
            let stdoutPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            process.arguments = [pid, "1", "10", "-file", "/dev/stdout"]
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
                let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                if process.terminationStatus == 0,
                   let output = String(data: data, encoding: .utf8),
                   !output.isEmpty {
                    category = Self.classifyMainThreadSample(output)
                }
            } catch {
                category = "unknown"
            }

            self?.queue.async {
                self?.writeEvent(
                    type: "main_stall_sample",
                    durationMs: durationMs,
                    labels: [category],
                    before: nil,
                    during: during,
                    nowNs: stallNs,
                    nowWall: stallWall
                )
            }
        }
    }

    private static func classifyMainThreadSample(_ sampleOutput: String) -> String {
        var inMainThread = false
        var mainThreadLines: [String] = []

        for rawLine in sampleOutput.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if !inMainThread {
                if line.contains("com.apple.main-thread") || line.contains("Main Thread") {
                    inMainThread = true
                    mainThreadLines.append(line)
                }
            } else {
                let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
                if trimmed.hasPrefix("Thread_") ||
                    trimmed.hasPrefix("Total number in stack") ||
                    trimmed.hasPrefix("Sort by top of stack") ||
                    trimmed.hasPrefix("Binary Images:") {
                    break
                }
                mainThreadLines.append(line)
            }
        }

        guard !mainThreadLines.isEmpty else { return "unknown" }
        let section = mainThreadLines.joined(separator: "\n")

        let allowlist: [(label: String, keywords: [String])] = [
            ("accessibility", ["NSAccessibility", "AXUIElement", "Accessibility", "AX"]),
            ("WebKit", ["WebKit", "WebCore", "JavaScriptCore", "WKWebView"]),
            ("SwiftUI", ["SwiftUI", "AttributeGraph"]),
            ("AppKit", ["AppKit", "NSWindow", "NSView", "NSApplication", "NSCursor", "NSMenu"]),
            ("fileIO", ["FileManager", "NSFileManager", "NSFileCoordinator", "getattrlist", "fopen", "open$", "read$", "write$", "stat$"]),
            ("database", ["SQLite", "sqlite3", "CoreData", "NSManagedObjectContext", "FMDB", "Realm"]),
            ("input", ["HIToolbox", "CGEvent", "TSM", "IMK", "NSEvent", "TextInput"])
        ]

        for entry in allowlist {
            for keyword in entry.keywords {
                if section.contains(keyword) {
                    return entry.label
                }
            }
        }
        return "unknown"
    }

    // MARK: - Process Metrics & Memory Pressure

    private func captureResourceSample(nowNs: UInt64, nowWall: Double) -> ResourceSample {
        let cpuTime = Self.processCPUTime()
        let residentBytes = Self.residentMemoryBytes() ?? 0
        var cpuPercent = 0.0

        if let cpuTime = cpuTime, let prevCPU = previousCPUTime, let prevNs = previousSampleNs, nowNs > prevNs {
            let elapsedSec = Double(nowNs - prevNs) / 1_000_000_000.0
            if elapsedSec > 0 {
                cpuPercent = max(0, (cpuTime - prevCPU) / elapsedSec * 100.0)
            }
        }
        if let cpuTime = cpuTime {
            previousCPUTime = cpuTime
            previousSampleNs = nowNs
        }

        let uptimeSec = Double(nowNs >= processStartNs ? nowNs - processStartNs : 0) / 1_000_000_000.0
        return ResourceSample(
            cpuPercent: cpuPercent,
            residentBytes: residentBytes,
            uptimeSeconds: uptimeSec,
            wallTimestamp: nowWall
        )
    }

    private func setupMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self = self, let source = source else { return }
            let event = source.data
            if event.contains(.critical) {
                self.memoryPressureState = "critical"
            } else if event.contains(.warning) {
                self.memoryPressureState = "warning"
            } else {
                self.memoryPressureState = "normal"
            }
        }
        memoryPressureSource = source
        source.resume()
    }

    private static func processCPUTime() -> TimeInterval? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let user = TimeInterval(usage.ru_utime.tv_sec) + TimeInterval(usage.ru_utime.tv_usec) / 1_000_000
        let system = TimeInterval(usage.ru_stime.tv_sec) + TimeInterval(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    private static func residentMemoryBytes() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.resident_size)
    }

    // MARK: - JSONL Logging (queue only)

    private func ensureLogDirectory() {
        let dir = logFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func writeEvent(
        type: String,
        durationMs: Double?,
        labels: [String],
        before: ResourceSample?,
        during: ResourceSample,
        nowNs: UInt64,
        nowWall: Double
    ) {
        var payload: [String: Any] = [
            "event": type,
            "wall_ts": nowWall,
            "uptime_s": Double(nowNs >= processStartNs ? nowNs - processStartNs : 0) / 1_000_000_000.0,
            "memory_pressure": memoryPressureState,
            "cpu_pct": round(during.cpuPercent * 100) / 100,
            "resident_bytes": during.residentBytes
        ]
        if let durationMs = durationMs {
            payload["duration_ms"] = round(durationMs * 100) / 100
        }
        if !labels.isEmpty {
            payload["labels"] = labels
        }
        if let before = before {
            payload["before"] = [
                "cpu_pct": round(before.cpuPercent * 100) / 100,
                "resident_bytes": before.residentBytes,
                "wall_ts": before.wallTimestamp
            ]
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              var lineData = String(data: data, encoding: .utf8)?.data(using: .utf8) else {
            return
        }
        lineData.append(0x0A) // '\n'

        rotateLogIfNeeded()

        if !FileManager.default.fileExists(atPath: logFileURL.path) {
            FileManager.default.createFile(
                atPath: logFileURL.path,
                contents: lineData,
                attributes: [.posixPermissions: 0o600]
            )
            return
        }

        if let handle = try? FileHandle(forWritingTo: logFileURL) {
            defer { try? handle.close() }
            if #available(macOS 10.15.4, *) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
            } else {
                handle.seekToEndOfFile()
                handle.write(lineData)
            }
        }
    }

    private func rotateLogIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attrs[.size] as? UInt64,
              size >= maxLogBytes else {
            return
        }
        try? FileManager.default.removeItem(at: backupFileURL)
        try? FileManager.default.moveItem(at: logFileURL, to: backupFileURL)
    }
}
