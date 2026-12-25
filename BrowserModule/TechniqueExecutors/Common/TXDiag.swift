import Foundation
import Darwin

// Measurements for the app's diagnostic log: numbers, fixed words and request addresses (never a header, local path,
// file name or tool output). Addresses go only through the private pipe to the app, which masks them before storing.
// Observing only: nothing here changes a request, a retry, a wait or a result. One `diagnostic` event is
// sent when the run ends; an app that does not know the event ignores it.

enum TXDiag {
    private struct Timing {
        var n = 0, sum = 0, max = 0
        mutating func add(_ from: Date?, _ to: Date?) {
            guard let from, let to else { return }
            let ms = Int((to.timeIntervalSince(from) * 1000).rounded())
            guard ms >= 0, ms < 86_400_000 else { return }
            n += 1; sum += ms; max = Swift.max(max, ms)
        }
        var json: [String: Int]? { n > 0 ? ["n": n, "avg": sum / n, "max": max] : nil }
    }
    private struct Piece { var tries = 0; var code = ""; var atSec: Int?; var final = false }
    private struct Track {
        var unit = "fragment"
        var total = 0, done = 0, retries = 0, waitMs = 0
        var minParallel: Int?
        var failed: [Int: Piece] = [:]
        var untracked = 0
    }

    private static let lock = NSLock()
    private static let started = Date()
    private static var requests = 0, failed = 0, reused = 0, redirects = 0
    private static var dns = Timing(), connect = Timing(), tls = Timing(), first = Timing()
    private static var protocols: [String: Int] = [:]
    private static var statuses: [String: Int] = [:]
    private static var urlErrors: [String: Int] = [:]
    private static var trackOrder: [String] = []
    private static var tracks: [String: Track] = [:]
    private static var merges: [[String: Any]] = []
    private static var tools: [[String: Any]] = []
    private static var io: [String: Any]?
    private static var inspection: [String: Any]?
    private struct Address { var url: String; var status = 0; var error = 0; var count = 1 }
    private static var failedAddresses: [Address] = []
    private static var seenAddresses: [Address] = []

    private static func remember(_ url: URL?, status: Int, error: Int) {
        guard let url, let s = url.scheme?.lowercased(), s == "http" || s == "https", url.absoluteString.count <= 2048 else { return }
        let a = Address(url: url.absoluteString, status: status, error: error)
        let bad = error != 0 || status >= 400
        // One entry per place and answer: a numbered or re-signed address of the same folder is counted, not repeated.
        func same(_ b: Address) -> Bool {
            guard let u = URL(string: b.url) else { return false }
            return b.status == status && b.error == error && u.host == url.host && u.deletingLastPathComponent().path == url.deletingLastPathComponent().path
                && u.pathExtension == url.pathExtension
        }
        if bad {
            if let i = failedAddresses.firstIndex(where: same) { failedAddresses[i].count += 1; failedAddresses[i].url = a.url }
            else if failedAddresses.count < 3 { failedAddresses.append(a) } else { failedAddresses[2] = a }
        } else if let i = seenAddresses.firstIndex(where: same) { seenAddresses[i].count += 1 }
        else if seenAddresses.count < 3 { seenAddresses.append(a) } else { seenAddresses[2] = a }
    }

    /// Fixes the start time (a `static let` is only set when first read).
    static func begin() { _ = started }

    private static func locked(_ body: () -> Void) { lock.lock(); body(); lock.unlock() }

    /// Called from the URLSession delegate once per request.
    static func network(_ m: URLSessionTaskMetrics) {
        locked {
            requests += 1
            redirects += m.redirectCount
            for t in m.transactionMetrics where t.resourceFetchType == .networkLoad {
                if t.isReusedConnection { reused += 1 }
                dns.add(t.domainLookupStartDate, t.domainLookupEndDate)
                // connectEnd includes TLS: the plain connection ends where TLS starts.
                connect.add(t.connectStartDate, t.secureConnectionStartDate ?? t.connectEndDate)
                tls.add(t.secureConnectionStartDate, t.secureConnectionEndDate)
                first.add(t.requestStartDate, t.responseStartDate)
                if let name = t.networkProtocolName {
                    let key = name == "h2" ? "h2" : name == "h3" ? "h3" : name.hasPrefix("http/1") ? "h1" : "other"
                    protocols[key, default: 0] += 1
                }
                if let status = (t.response as? HTTPURLResponse)?.statusCode, (100...599).contains(status) {
                    statuses["\(status)", default: 0] += 1
                    remember(t.request.url, status: status, error: 0)
                }
            }
        }
    }

    static func requestFailed(_ error: Error) {
        let ns = error as NSError
        locked {
            failed += 1
            if ns.domain == NSURLErrorDomain { urlErrors["\(ns.code)", default: 0] += 1 }
            if ns.domain == NSURLErrorDomain, ns.code != NSURLErrorCancelled {
                remember(ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL, status: 0, error: abs(ns.code))
            }
        }
    }

    static func startTrack(_ track: String, unit: String, total: Int) {
        locked {
            if tracks[track] == nil { trackOrder.append(track) }
            var t = Track()
            // The same track started over in this run: what failed before stays recorded, but is asked for again.
            if let old = tracks[track] {
                t.retries = old.retries; t.waitMs = old.waitMs; t.untracked = old.untracked; t.minParallel = old.minParallel
                t.failed = old.failed.mapValues { p in var p = p; p.final = false; return p }
            }
            t.unit = unit
            t.total = total
            tracks[track] = t
        }
    }

    /// The number of pieces became known only after the transfer started.
    static func setTotal(_ track: String, _ total: Int, unit: String) { locked { tracks[track]?.total = total; tracks[track]?.unit = unit } }

    static func pieceDone(_ track: String) { locked { tracks[track]?.done += 1 } }

    /// `number`: 0 = the init piece, 1… = playback order. `wait` = pause before this piece is asked for again (nil = given up).
    static func pieceFailed(_ track: String, number: Int, code: String, atSec: Double? = nil, wait: Double?) {
        locked {
            guard var t = tracks[track] else { return }
            if let wait { t.retries += 1; t.waitMs += Int(wait * 1000) }
            if t.failed[number] == nil, t.failed.count >= 2000 { t.untracked += 1 } else {
                var p = t.failed[number] ?? Piece()
                p.tries += 1
                p.code = code
                p.final = wait == nil
                if let s = atSec, s.isFinite, s >= 0, s < 10_000_000 { p.atSec = Int(s) }
                t.failed[number] = p
            }
            tracks[track] = t
        }
    }

    static func parallel(_ track: String, min: Int) { locked { tracks[track]?.minParallel = min } }

    static func merge(inputs: Int, op: String, status: Int32, signaled: Bool, timedOut: Bool, since: Date) {
        locked {
            guard merges.count < 4 else { return }
            var m: [String: Any] = ["inputs": inputs, "op": op, "ok": status == 0 && !timedOut, "timedOut": timedOut,
                                    "ms": max(0, Int(Date().timeIntervalSince(since) * 1000))]
            m[signaled ? "signal" : "exit"] = Int(status)
            merges.append(m)
        }
    }

    /// A helper tool that did not end normally with 0.
    static func toolEnded(_ exe: String, status: Int32, signaled: Bool, timedOut: Bool) {
        guard status != 0 || signaled || timedOut else { return }
        let base = (exe as NSString).lastPathComponent
        let tool = base == "ffmpeg" || base == "ffprobe" ? base : base == "htd-engine" ? "engine" : "other"
        locked {
            let key = signaled ? "signal" : "exit"
            if let i = tools.firstIndex(where: { $0["tool"] as? String == tool && $0[key] as? Int == Int(status) && $0["timedOut"] as? Bool == timedOut }) {
                tools[i]["n"] = (tools[i]["n"] as? Int ?? 1) + 1
            } else if tools.count < 8 {
                tools.append(["tool": tool, key: Int(status), "timedOut": timedOut, "n": 1])
            }
        }
    }

    /// First storage error of the run. `op`: create | write | reserve | sync | join | space.
    static func storage(_ op: String, errno code: Int32? = nil, needBytes: Int64? = nil) {
        locked {
            guard io == nil else { return }
            var v: [String: Any] = ["op": op]
            if let code, code > 0 { v["errno"] = Int(code) }
            if let needBytes { v["needMB"] = Int(needBytes / 1_048_576) }
            io = v
        }
    }

    /// POSIX number behind a Foundation file error, if it carries one.
    static func posix(_ error: Error) -> Int32? {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return Int32(ns.code) }
        if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain { return Int32(u.code) }
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError { return ENOSPC }
        return nil
    }

    static func inspected(verdict: String, findings: [[String: Any]], checks: [String], tracks: [String]) {
        locked { inspection = ["verdict": verdict, "findings": findings, "checks": checks, "tracks": tracks] }
    }

    static func emit(outDir: String) {
        lock.lock()
        var out: [String: Any] = ["ms": max(0, Int(Date().timeIntervalSince(started) * 1000))]
        var net: [String: Any] = ["requests": requests, "failed": failed, "reused": reused, "redirects": redirects]
        for (k, t) in [("dns", dns), ("connect", connect), ("tls", tls), ("first", first)] { if let j = t.json { net[k] = j } }
        if !protocols.isEmpty { net["protocols"] = protocols }
        if !statuses.isEmpty { net["statuses"] = statuses }
        if !urlErrors.isEmpty { net["urlErrors"] = urlErrors }
        out["net"] = net
        let pieces = trackOrder.compactMap { name -> [String: Any]? in
            guard let t = tracks[name] else { return nil }
            // Pieces that were given up first, then the ones that failed most often.
            let worst = t.failed.sorted { a, b in
                a.value.final != b.value.final ? a.value.final : a.value.tries != b.value.tries ? a.value.tries > b.value.tries : a.key < b.key
            }
            var p: [String: Any] = ["track": name, "unit": t.unit, "total": t.total, "done": t.done, "retries": t.retries, "waitMs": t.waitMs,
                                    "failedPieces": t.failed.count + t.untracked, "omitted": max(0, t.failed.count - 12) + t.untracked]
            if let m = t.minParallel { p["minParallel"] = m }
            p["list"] = worst.prefix(12).map { n, v -> [String: Any] in
                var r: [String: Any] = ["n": n, "tries": v.tries, "code": v.code, "final": v.final]
                if let s = v.atSec { r["atSec"] = s }
                return r
            }
            return p
        }
        if !pieces.isEmpty { out["pieces"] = pieces }
        if !merges.isEmpty { out["merge"] = merges }
        if !tools.isEmpty { out["tools"] = tools }
        if var v = io {
            if !outDir.isEmpty, let free = TXFiles.freeBytes(at: outDir) { v["freeMB"] = Int(free / 1_048_576) }
            out["io"] = v
        }
        if let inspection { out["inspect"] = inspection }
        let addresses = (failedAddresses.map { ($0, "failed") } + seenAddresses.map { ($0, "found") }).map { a, role -> [String: Any] in
            var v: [String: Any] = ["url": a.url, "role": role, "count": a.count]
            if a.status > 0 { v["status"] = a.status }
            if a.error > 0 { v["urlError"] = a.error }
            return v
        }
        if !addresses.isEmpty { out["requests"] = addresses }
        lock.unlock()
        TXEmit.event("diagnostic", out)
    }
}
