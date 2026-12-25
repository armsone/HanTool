import Foundation
import Darwin

// HanTool Engine: transfer recovery core.
//  * HTFetch      one verified HTTP request. A ranged answer is only accepted when status, Content-Range, length, the
//                 pinned source validator (ETag / Last-Modified) and the content type all match what was asked. Bytes are
//                 written only after the answer was validated, at their own file offset, so a validated prefix of an
//                 interrupted answer stays valid and is never fetched again.
//  * HTLedgerPool a ledger of pieces (byte chunks or playlist fragments). Pieces that fail are re-queued with a growing,
//                 jittered delay while the other pieces go on; only the missing part of a piece is requested again; the
//                 number of parallel requests shrinks when the server struggles and grows back when it recovers; every
//                 piece has a hard retry limit; cancel stops everything.
// Scope: public, unprotected media only. Nothing here looks at cookies, keys or protection data; 401/403/407/429 and TLS
// problems are never retried (they end the run exactly as in the other executors).

extension TXFailure {
    /// The server's file is not the same one any more (validator, size or range semantics changed): pieces already
    /// received can no longer be mixed with new ones.
    static func sourceChanged(_ m: String = "받는 도중 서버의 원본 파일이 바뀌어 이어 붙이지 않았습니다.") -> TXFailure {
        TXFailure(code: "source_changed", category: "incomplete", message: m, exit: .transient)
    }
}

struct HTValidator: Equatable {
    var etag: String?
    var lastModified: String?
    var isPinned: Bool { etag != nil || lastModified != nil }

    init(headers: [String: String]) {
        let e = headers["etag"]?.trimmingCharacters(in: .whitespaces)
        etag = (e?.isEmpty == false) ? e : nil
        let l = headers["last-modified"]?.trimmingCharacters(in: .whitespaces)
        lastModified = (l?.isEmpty == false) ? l : nil
    }

    private static func strip(_ s: String) -> String { s.hasPrefix("W/") ? String(s.dropFirst(2)) : s }

    /// Does an answer's headers describe the same source? A header that is absent from the answer cannot disagree.
    func matches(_ headers: [String: String]) -> Bool {
        if let e = etag, let got = headers["etag"]?.trimmingCharacters(in: .whitespaces), !got.isEmpty {
            return Self.strip(e) == Self.strip(got)
        }
        if etag == nil, let l = lastModified, let got = headers["last-modified"]?.trimmingCharacters(in: .whitespaces), !got.isEmpty {
            return l == got
        }
        return true
    }

    /// Value for `If-Range` (a strong ETag or the date). A weak ETag cannot be used there.
    var ifRange: String? {
        if let e = etag, !e.hasPrefix("W/") { return e }
        return lastModified
    }
}

/// What one request must look like.
enum HTExpect {
    /// Exactly bytes start...end of a source of `total` bytes (nil = not checked), answered with 206.
    case range(start: Int64, end: Int64, total: Int64?, validator: HTValidator, rangeKnownToWork: Bool)
    /// A whole body answered with 200.
    case whole
}

final class HTFetch: NSObject, URLSessionDataDelegate {
    static let shared = HTFetch()

    final class Attempt {
        let sem = DispatchSemaphore(value: 0)
        let expect: HTExpect
        let fd: Int32
        let offset: Int64           // file offset of the first body byte
        let expectedBytes: Int64?   // nil = unknown (whole body of unknown length)
        var written: Int64 = 0
        var response: HTTPURLResponse?
        var failure: TXFailure?     // set by the delegate (validation, write error)
        var error: Error?
        var onBytes: ((Int64) -> Void)?
        var redirects = 0
        var originHost: String
        var headers: [String: String] = [:]
        init(expect: HTExpect, fd: Int32, offset: Int64, expectedBytes: Int64?, origin: String) {
            self.expect = expect; self.fd = fd; self.offset = offset
            self.expectedBytes = expectedBytes; self.originHost = origin
        }
    }

    private var session: URLSession!
    private let lock = NSLock()
    private var attempts: [Int: Attempt] = [:]
    private var tasks: [Int: URLSessionTask] = [:]

    private override init() {
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.urlCredentialStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3600
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 16
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
        TXCancel.onCancel { [weak self] in self?.cancelAll() }
    }

    func cancelAll() {
        lock.lock(); let t = Array(tasks.values); lock.unlock()
        t.forEach { $0.cancel() }
    }

    /// Performs one request and writes the validated body at `offset` of `fd`. Returns the bytes written by this call.
    /// On a failure the bytes written so far (all of them validated) are in `attempt.written`.
    @discardableResult
    func fetch(_ url: URL, expect: HTExpect, fd: Int32, offset: Int64, extraHeaders: [String: String] = [:],
               timeout: TimeInterval = 30, progress: ((Int64) -> Void)? = nil,
               attemptOut: ((Attempt) -> Void)? = nil) throws -> Int64 {
        try TXCancel.check()
        var expectedBytes: Int64?
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue(TXHTTPDefaults.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        if case .range(let s, let e, _, let validator, _) = expect {
            req.setValue("bytes=\(s)-\(e)", forHTTPHeaderField: "Range")
            if let ir = validator.ifRange { req.setValue(ir, forHTTPHeaderField: "If-Range") }
            expectedBytes = e - s + 1
        }
        let a = Attempt(expect: expect, fd: fd, offset: offset, expectedBytes: expectedBytes, origin: url.host?.lowercased() ?? "")
        a.onBytes = progress
        attemptOut?(a)
        let task = session.dataTask(with: req)
        lock.lock(); attempts[task.taskIdentifier] = a; tasks[task.taskIdentifier] = task; lock.unlock()
        task.resume()
        a.sem.wait()
        lock.lock(); attempts[task.taskIdentifier] = nil; tasks[task.taskIdentifier] = nil; lock.unlock()

        if TXCancel.requested { throw TXFailure.cancelled() }
        if let f = a.failure { throw f }
        if let e = a.error { throw TXHTTP.map(e) }
        guard a.response != nil else { throw TXFailure.network("서버 응답을 받지 못했습니다.") }
        if let want = a.expectedBytes, a.written != want {
            throw TXFailure.incomplete("받은 길이(\(a.written))가 요청한 길이(\(want))와 달라 이 구간을 다시 받습니다.")
        }
        if let cl = a.headers["content-length"], let n = Int64(cl), a.expectedBytes == nil, a.written != n {
            throw TXFailure.incomplete("받은 길이가 서버가 알린 길이와 달라 다시 받습니다.")
        }
        return a.written
    }

    // MARK: Delegate

    private func attempt(_ task: URLSessionTask) -> Attempt? {
        lock.lock(); defer { lock.unlock() }
        return attempts[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let a = attempt(dataTask), let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        a.response = http
        var h: [String: String] = [:]
        for (k, v) in http.allHeaderFields { h[("\(k)").lowercased()] = "\(v)" }
        a.headers = h
        func reject(_ f: TXFailure) { a.failure = f; completionHandler(.cancel) }
        let status = http.statusCode
        switch a.expect {
        case .range(let start, let end, let total, let validator, let known):
            if status == 416 { return reject(.sourceChanged()) }
            if status == 200 {
                // The server did not answer the range. After it answered ranges before, the source has changed
                // (If-Range no longer matches); otherwise this server just does not do ranges.
                return reject(known ? .sourceChanged() : TXFailure(code: "range_unsupported", category: "unsupported",
                                                                   message: "서버가 구간 받기를 지원하지 않습니다.", exit: .unsupported))
            }
            guard status == 206 else { return reject(TXHTTP.mapStatus(status)) }
            guard let cr = h["content-range"], let parsed = Self.parseContentRange(cr),
                  parsed.start == start, parsed.end == end else {
                return reject(.incomplete("서버가 요청한 구간과 다른 구간을 보내 다시 받습니다."))
            }
            if let t = total, let got = parsed.total, got != t { return reject(.sourceChanged()) }
            if !validator.matches(h) { return reject(.sourceChanged()) }
            if let cl = h["content-length"], let n = Int64(cl), n != end - start + 1 {
                return reject(.incomplete("서버가 알린 구간 길이가 맞지 않아 다시 받습니다."))
            }
        case .whole:
            guard status == 200 else { return reject(TXHTTP.mapStatus(status)) }
        }
        let enc = (h["content-encoding"] ?? "identity").lowercased()
        if enc != "identity" && !enc.isEmpty { return reject(.unsupported("압축 전송이라 구간 검증을 할 수 없습니다.")) }
        let ctype = (h["content-type"] ?? "").lowercased()
        if ctype.contains("text/html") || ctype.contains("application/json") {
            return reject(.unsupported("파일 대신 문서가 내려왔습니다."))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let a = attempt(dataTask), a.failure == nil else { return }
        if let want = a.expectedBytes, a.written + Int64(data.count) > want {
            // More bytes than the validated answer announced: nothing beyond the announced length is kept.
            a.failure = .incomplete("서버가 요청한 것보다 많은 데이터를 보내 이 구간을 다시 받습니다.")
            dataTask.cancel()
            return
        }
        var done = 0
        let ok: Bool = data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            while done < data.count {
                let n = pwrite(a.fd, base.advanced(by: done), data.count - done, off_t(a.offset + a.written + Int64(done)))
                if n < 0 {
                    if errno == EINTR { continue }
                    let code = errno
                    TXDiag.storage("write", errno: code)
                    if code == ENOSPC { a.failure = .filesystem("저장 공간이 부족합니다.") }
                    else { a.failure = .filesystem("파일에 쓰지 못했습니다.", detail: "errno \(code)") }
                    return false
                }
                done += n
            }
            return true
        }
        if !ok { dataTask.cancel(); return }
        a.written += Int64(data.count)
        a.onBytes?(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let a = attempt(task) else { return }
        if let e = error, a.failure == nil { a.error = e; TXDiag.requestFailed(e) }
        a.sem.signal()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let a = attempt(task), let url = request.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.user == nil, url.password == nil else {
            completionHandler(nil); return
        }
        a.redirects += 1
        if a.redirects > 8 { completionHandler(nil); return }
        let host = url.host?.lowercased() ?? ""
        if TXSafety.isPrivateHost(host), !TXSafety.isPrivateHost(a.originHost) { completionHandler(nil); return }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        TXDiag.network(metrics)
    }

    static func parseContentRange(_ v: String) -> (start: Int64, end: Int64, total: Int64?)? {
        // "bytes 0-1023/4096" or "bytes 0-1023/*"
        let s = v.trimmingCharacters(in: .whitespaces)
        guard s.lowercased().hasPrefix("bytes ") else { return nil }
        let rest = s.dropFirst(6)
        let halves = rest.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        let se = halves[0].split(separator: "-", omittingEmptySubsequences: false)
        guard se.count == 2, let a = Int64(se[0]), let b = Int64(se[1]), a >= 0, b >= a else { return nil }
        let t = halves[1] == "*" ? nil : Int64(halves[1])
        return (a, b, t)
    }
}

// MARK: Ledger pool

final class HTLedgerPool {
    struct Limits {
        var maxWorkers: Int
        var noProgressAttempts = 8     // consecutive attempts of one piece that bring no new byte
        var totalAttempts = 64         // all attempts of one piece (a piece that keeps moving may need many short ones)
    }

    private struct Item {
        var done = false
        var running = false
        var noProgress = 0
        var total = 0
        var notBefore = Date.distantPast
        var progressed = false
    }

    private let lock = NSLock()
    private var items: [Item]
    private var order: [Int]           // pending piece indexes (front first)
    private var allowed: Int
    private let limits: Limits
    private var failure: TXFailure?
    private var successStreak = 0
    private var failureStreak = 0
    private var doneCount = 0
    private(set) var repaired = 0      // pieces that needed more than one attempt
    private(set) var retries = 0       // attempts beyond the first, all pieces
    private(set) var minWorkersSeen: Int
    private var pendingWork: Int { order.count }
    /// Diagnostics only: which track the pieces belong to, the number shown for index 0, and where a piece starts.
    private let track: String
    private let firstNumber: Int
    private let second: ((Int) -> Double?)?

    init(count: Int, limits: Limits, alreadyDone: Set<Int> = [], track: String = "file", unit: String = "range", firstNumber: Int = 1,
         second: ((Int) -> Double?)? = nil) {
        self.track = track
        self.firstNumber = firstNumber
        self.second = second
        TXDiag.startTrack(track, unit: unit, total: count)
        self.limits = limits
        items = Array(repeating: Item(), count: count)
        order = []
        for i in 0..<count {
            if alreadyDone.contains(i) { items[i].done = true; doneCount += 1 } else { order.append(i) }
        }
        allowed = max(1, limits.maxWorkers)
        minWorkersSeen = allowed
    }

    var doneTotal: Int { lock.lock(); defer { lock.unlock() }; return doneCount }
    var currentWorkers: Int { lock.lock(); defer { lock.unlock() }; return allowed }

    /// The work closure marks real progress of a piece (new validated bytes) so that a long piece is not given up on
    /// while it keeps moving.
    func noteProgress(_ index: Int) {
        lock.lock(); items[index].progressed = true; lock.unlock()
    }

    /// Runs `work(index)` for every piece until all are done. `work` performs ONE attempt and returns when the piece is complete.
    func run(_ work: @escaping (Int) throws -> Void) throws {
        let group = DispatchGroup()
        let workers = max(1, min(limits.maxWorkers, items.count))
        for w in 0..<workers {
            group.enter()
            Thread.detachNewThread { [self] in
                defer { group.leave() }
                while true {
                    guard let index = nextPiece(worker: w) else {
                        lock.lock()
                        let finished = failure != nil || TXCancel.requested || doneCount >= items.count
                        lock.unlock()
                        if finished { return }
                        usleep(40_000)
                        continue
                    }
                    do {
                        try work(index)
                        complete(index)
                    } catch let f as TXFailure {
                        fail(index, f)
                    } catch {
                        fail(index, .network("구간을 받지 못했습니다."))
                    }
                }
            }
        }
        group.wait()
        if TXCancel.requested { throw TXFailure.cancelled() }
        lock.lock(); let f = failure; let all = doneCount >= items.count; lock.unlock()
        if let f { throw f }
        guard all else { throw TXFailure.incomplete("일부 구간을 받지 못해 완성하지 못했습니다.") }
    }

    private func nextPiece(worker: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if failure != nil || TXCancel.requested { return nil }
        if worker >= allowed { return nil }          // surplus workers wait (they may be released again when the server recovers)
        let now = Date()
        guard let pos = order.firstIndex(where: { items[$0].notBefore <= now }) else { return nil }
        let index = order.remove(at: pos)
        items[index].running = true
        items[index].progressed = false
        items[index].total += 1
        if items[index].total > 1 { retries += 1 }
        return index
    }

    private func complete(_ index: Int) {
        lock.lock()
        items[index].running = false
        items[index].done = true
        if items[index].total > 1 { repaired += 1 }
        doneCount += 1
        TXDiag.pieceDone(track)
        failureStreak = 0
        successStreak += 1
        if successStreak >= 8 && allowed < limits.maxWorkers { allowed += 1; successStreak = 0 }
        lock.unlock()
    }

    private func fail(_ index: Int, _ f: TXFailure) {
        lock.lock(); defer { lock.unlock() }
        items[index].running = false
        let retryable = ["network_error", "timeout", "incomplete"].contains(f.code)
        func observe(_ wait: Double?) {
            TXDiag.pieceFailed(track, number: index + firstNumber, code: f.code, atSec: second?(index), wait: wait)
        }
        guard retryable else {
            if f.exit != .cancelled { observe(nil) }
            if failure == nil { failure = f }
            return
        }
        failureStreak += 1
        successStreak = 0
        if failureStreak >= 2 && allowed > 1 {
            allowed = max(1, allowed / 2)
            minWorkersSeen = min(minWorkersSeen, allowed)
            TXDiag.parallel(track, min: minWorkersSeen)
            failureStreak = 0
        }
        if items[index].progressed { items[index].noProgress = 0 } else { items[index].noProgress += 1 }
        if items[index].noProgress >= limits.noProgressAttempts || items[index].total >= limits.totalAttempts {
            observe(nil)
            if failure == nil { failure = f }
            return
        }
        let n = max(0, items[index].noProgress)
        let base = min(4.0, 0.25 * pow(2.0, Double(n)))
        let wait = base + Double.random(in: 0...0.2)
        observe(wait)
        items[index].notBefore = Date().addingTimeInterval(wait)
        order.append(index)       // behind the pieces that have not been tried yet
    }
}
