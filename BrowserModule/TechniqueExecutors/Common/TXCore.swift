import Foundation
import Darwin

// Shared core of the five independent technique executors (htd-tech-*).
// Each executable is its own process with its own `@main`; this file only holds what they share:
// the line protocol the app already speaks (same event envelope as the engine), exit codes, argument parsing,
// cancellation and the failure vocabulary. Nothing here knows about any single technique.

// MARK: Exit codes (standalone contract; the app decides from the terminal event, not from the code alone)

enum TXExit: Int32 {
    case ok = 0
    case failed = 1
    case usage = 2
    case unsupported = 10      // this technique cannot handle the address/page -> the next one may
    case transient = 11        // network/timeout/incomplete -> the next one may
    case protected = 12        // protected stream or known protected target -> stop everywhere
    case auth = 13             // login/permission/forbidden -> stop everywhere
    case verification = 14     // produced file failed the checks -> stop
    case filesystem = 15       // disk/permission problem -> stop
    case cancelled = 130
}

/// Failure with the vocabulary the app's existing strategy classifier already understands
/// (`DownloadStrategyRegistry.isAutoSwitchAllowed` / `hasBlockedFailureSignals`).
struct TXFailure: Error {
    var code: String          // error code of the terminal event
    var category: String      // diag.category
    var message: String
    var detail: String = ""
    var httpStatus: Int? = nil
    var exit: TXExit

    // Switchable (next technique may try)
    static func unsupported(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "unsupported", category: "unsupported", message: m, detail: detail, exit: .unsupported)
    }
    static func noFormats(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "no_formats", category: "no_formats", message: m, detail: detail, exit: .unsupported)
    }
    static func network(_ m: String, detail: String = "", status: Int? = nil) -> TXFailure {
        TXFailure(code: "network_error", category: "network", message: m, detail: detail, httpStatus: status, exit: .transient)
    }
    static func timeout(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "timeout", category: "timeout", message: m, detail: detail, exit: .transient)
    }
    static func incomplete(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "incomplete", category: "incomplete", message: m, detail: detail, exit: .transient)
    }
    // Terminal (every later technique stops too)
    static func protected(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "drm_protected", category: "drm", message: m, detail: detail, exit: .protected)
    }
    static func auth(_ m: String, status: Int? = nil, detail: String = "") -> TXFailure {
        TXFailure(code: "auth_required", category: "auth", message: m, detail: detail, httpStatus: status, exit: .auth)
    }
    static func tls(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "tls_error", category: "tls", message: m, detail: detail, exit: .auth)
    }
    static func verification(_ m: String, incomplete: Bool = false) -> TXFailure {
        TXFailure(code: incomplete ? "verificationIncomplete" : "verificationFailed", category: "verification",
                  message: m, exit: .verification)
    }
    static func filesystem(_ m: String, detail: String = "") -> TXFailure {
        TXFailure(code: "disk_full", category: "filesystem", message: m, detail: detail, exit: .filesystem)
    }
    static func cancelled() -> TXFailure {
        TXFailure(code: "cancelled", category: "cancelled", message: "cancelled", exit: .cancelled)
    }
    static func blocked(_ m: String, status: Int? = nil) -> TXFailure {
        TXFailure(code: "blocked", category: "auth", message: m, httpStatus: status, exit: .auth)
    }
}

// MARK: Events (same envelope as the engine: {"jobID","generation","event","payload"})

enum TXEmit {
    private static let lock = NSLock()
    static var jobID = "tx"
    static var generation = 0
    static var debug = ProcessInfo.processInfo.environment["HTD_TX_DEBUG"] == "1"

    static func event(_ name: String, _ payload: [String: Any] = [:]) {
        let msg: [String: Any] = ["jobID": jobID, "generation": generation, "event": name, "payload": payload]
        guard let data = try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        lock.lock(); defer { lock.unlock() }
        FileHandle.standardOutput.write(Data(line.utf8))
    }

    static func ready() {
        event("ready", ["pid": Int(getpid()), "pgid": Int(getpgrp())])
    }

    static func progress(phase: String, percent: Double? = nil, downloaded: Int64? = nil, total: Int64? = nil,
                         speed: Double? = nil, eta: Double? = nil, message: String? = nil) {
        var p: [String: Any] = ["phase": phase]
        if let percent { p["percent"] = (percent * 10).rounded() / 10 }
        if let downloaded { p["downloadedBytes"] = downloaded }
        if let total, total > 0 { p["totalBytes"] = total }
        if let speed { p["speed"] = speed }
        if let eta { p["eta"] = eta }
        if let message { p["message"] = message }
        event("progress", p)
    }

    static func log(_ s: String) {
        guard debug else { return }
        FileHandle.standardError.write(Data(("[tx] " + s + "\n").utf8))
    }
}

// MARK: Options

struct TXOptions {
    var url = ""
    var outDir = ""
    var name: String? = nil
    var jobID = "tx"
    var generation = 0
    var maxHeight: Int? = nil
    var audioOnly = false
    var referer: String? = nil
    var toolsDir: String? = nil
    var engineDir: String? = nil
    var workers: Int? = nil
    var describe = false
    var observeSeconds: Double = 12
    var runtime = "auto"      // downie: auto | current | stable
    /// htd-tech-hantool only: inspect a finished file (no network, no download) and report a verdict.
    var inspectFile: String? = nil
    var expectDuration: Double? = nil
    /// htd-tech-hantool --inspect-file only: a public finished HLS playlist whose total length is the expected length.
    var expectPlaylist: String? = nil
    /// htd-tech-hantool --inspect-file only: also run the engine-equivalent full check (document sniff, protection marks,
    /// complete decode of every track) with `--out-dir` as the folder the file must live in. Used for files WebKit saved.
    var fullCheck = false
    /// htd-tech-hantool --inspect-file only: also check that picture and sound do not stay frozen/silent from some point to the end.
    var tailCheck = false

    static func parse(_ args: [String]) -> TXOptions? {
        var o = TXOptions()
        var i = 0
        func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            switch args[i] {
            case "--url": guard let v = next() else { return nil }; o.url = v
            case "--out-dir": guard let v = next() else { return nil }; o.outDir = v
            case "--name": guard let v = next() else { return nil }; o.name = v
            case "--job-id": guard let v = next() else { return nil }; o.jobID = v
            case "--generation": guard let v = next(), let n = Int(v) else { return nil }; o.generation = n
            case "--max-height": guard let v = next(), let n = Int(v), n > 0 else { return nil }; o.maxHeight = n
            case "--audio-only": o.audioOnly = true
            case "--referer": guard let v = next() else { return nil }; o.referer = v
            case "--tools-dir": guard let v = next() else { return nil }; o.toolsDir = v
            case "--engine-dir": guard let v = next() else { return nil }; o.engineDir = v
            case "--workers": guard let v = next(), let n = Int(v), n > 0, n <= 32 else { return nil }; o.workers = n
            case "--observe-seconds": guard let v = next(), let n = Double(v), n > 0, n <= 120 else { return nil }; o.observeSeconds = n
            case "--runtime": guard let v = next(), ["auto", "current", "stable"].contains(v) else { return nil }; o.runtime = v
            case "--inspect-file": guard let v = next(), v.hasPrefix("/") else { return nil }; o.inspectFile = v
            case "--expect-duration": guard let v = next(), let n = Double(v), n > 0, n < 1_000_000 else { return nil }; o.expectDuration = n
            case "--expect-playlist": guard let v = next(), v.utf8.count <= 4096 else { return nil }; o.expectPlaylist = v
            case "--full-check": o.fullCheck = true
            case "--tail-check": o.tailCheck = true
            case "--describe": o.describe = true
            default: return nil
            }
            i += 1
        }
        if o.describe { return o }
        if o.inspectFile != nil { return o }
        guard !o.url.isEmpty, !o.outDir.isEmpty else { return nil }
        o.outDir = URL(fileURLWithPath: o.outDir).standardizedFileURL.path
        return o
    }
}

// MARK: Cancellation / parent watchdog

enum TXCancel {
    private static let lock = NSLock()
    private static var flag = false
    private static var hooks: [() -> Void] = []
    private static var sources: [DispatchSourceSignal] = []

    static var requested: Bool { lock.lock(); defer { lock.unlock() }; return flag }

    static func check() throws {
        if requested { throw TXFailure.cancelled() }
    }

    /// Registered closures run once on cancel (terminate child processes, cancel network tasks).
    static func onCancel(_ f: @escaping () -> Void) {
        lock.lock()
        let already = flag
        if !already { hooks.append(f) }
        lock.unlock()
        if already { f() }
    }

    static func trigger() {
        lock.lock()
        if flag { lock.unlock(); return }
        flag = true
        let h = hooks
        hooks = []
        lock.unlock()
        h.forEach { $0() }
    }

    static func install() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInitiated))
            src.setEventHandler { trigger() }
            src.resume()
            sources.append(src)
        }
        signal(SIGPIPE, SIG_IGN)
        // Parent watchdog: when the app (or test driver) disappears, stop instead of running orphaned.
        let parent = getppid()
        Thread.detachNewThread {
            while true {
                usleep(500_000)
                if getppid() != parent { trigger(); return }
            }
        }
    }
}

// MARK: Names and files

enum TXFiles {
    /// File name base without extension: safe characters only, bounded length.
    static func safeBase(_ raw: String?, fallback: String) -> String {
        var s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        s = String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { s = fallback }
        if s.count > 120 { s = String(s.prefix(120)) }
        return s
    }

    static func baseName(options: TXOptions, url: URL, fallback: String = "video") -> String {
        if let n = options.name, !n.isEmpty { return safeBase(n, fallback: fallback) }
        let last = url.deletingPathExtension().lastPathComponent
        let decoded = last.removingPercentEncoding ?? last
        return safeBase(decoded, fallback: fallback)
    }

    static func ensureDirectory(_ path: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            TXDiag.storage("create", errno: TXDiag.posix(error))
            throw TXFailure.filesystem("저장 폴더를 만들 수 없습니다.", detail: (error as NSError).localizedDescription)
        }
    }

    /// A unique path inside `dir` (the work folder is private to the job, but never overwrite).
    static func uniquePath(dir: String, base: String, ext: String) -> String {
        let fm = FileManager.default
        var candidate = (dir as NSString).appendingPathComponent(base + "." + ext)
        var n = 2
        while fm.fileExists(atPath: candidate) {
            candidate = (dir as NSString).appendingPathComponent("\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    static func freeBytes(at path: String) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: path),
              let n = attrs[.systemFreeSize] as? NSNumber else { return nil }
        return n.int64Value
    }
}

// MARK: Technique runner (every executable's @main goes through this)

protocol TXTechnique {
    static var id: String { get }
    static var summary: String { get }
    /// What the technique needs from an address, for the standalone `--describe` output.
    static var accepts: [String] { get }
    static func run(_ options: TXOptions) throws
}

enum TXMain {
    static func start<T: TXTechnique>(_ type: T.Type) -> Never {
        guard let options = TXOptions.parse(Array(CommandLine.arguments.dropFirst())) else {
            FileHandle.standardError.write(Data(("usage: htd-tech-\(T.id) --url URL --out-dir DIR [--name BASE] [--max-height N] [--audio-only] [--job-id ID] [--generation N] [--referer URL] [--tools-dir DIR] [--workers N] [--describe]\n").utf8))
            exit(TXExit.usage.rawValue)
        }
        if options.describe {
            let d: [String: Any] = ["technique": T.id, "summary": T.summary, "accepts": T.accepts, "protocol": 1]
            if let data = try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys]) {
                FileHandle.standardOutput.write(data + Data("\n".utf8))
            }
            exit(0)
        }
        TXDiag.begin()
        TXEmit.jobID = options.jobID
        TXEmit.generation = options.generation
        TXCancel.install()
        // Own process group leader for the handshake. When spawned by the app it already is one (pgid == pid);
        // run standalone from a shell, become one so the app-side ownership rules also hold.
        if getpgrp() != getpid() { _ = setpgid(0, 0) }
        TXEmit.ready()
        do {
            try T.run(options)
            // A technique that returns normally has emitted `verified`.
            TXDiag.emit(outDir: options.outDir)
            exit(TXExit.ok.rawValue)
        } catch let f as TXFailure {
            TXDiag.emit(outDir: options.outDir)
            if f.exit != .cancelled {
                var payload: [String: Any] = ["code": f.code, "message": f.message, "detail": String(f.detail.prefix(200))]
                var diag: [String: Any] = ["category": f.category]
                if let s = f.httpStatus { diag["httpStatus"] = s }
                payload["diag"] = diag
                TXEmit.event("error", payload)
            } else {
                TXEmit.event("error", ["code": "cancelled", "message": "cancelled", "detail": "", "diag": ["category": "cancelled"]])
            }
            exit(f.exit.rawValue)
        } catch {
            TXDiag.emit(outDir: options.outDir)
            TXEmit.event("error", ["code": "unexpected", "message": "unexpected failure", "detail": String("\(error)".prefix(200)),
                                   "diag": ["category": "other"]])
            exit(TXExit.failed.rawValue)
        }
    }
}
