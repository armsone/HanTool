import Foundation
import Darwin

// Minimal synchronous HTTP client shared by the executors.
//  * ephemeral session: no cookie storage, no credential storage, no cache (nothing of the user's login ever attaches)
//  * default TLS validation (never relaxed); a certificate/TLS problem is a terminal failure, not a retry
//  * redirects stay on http/https and may not lead from a public host into a private/loopback address

struct TXResponse {
    var status: Int
    var headers: [String: String]      // lower-cased names
    var finalURL: URL
    var data: Data
    var bytes: Int64
}

enum TXHTTPDefaults {
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
}

final class TXHTTP: NSObject, URLSessionDataDelegate {
    static let shared = TXHTTP()

    private final class Job {
        let sem = DispatchSemaphore(value: 0)
        var data = Data()
        var maxMemory: Int
        var handle: FileHandle?
        var received: Int64 = 0
        var response: HTTPURLResponse?
        var error: Error?
        var onChunk: ((Int64) -> Void)?
        var limitExceeded = false
        var allowTruncate = false
        var bodyAccepted = true
        var truncated = false
        var writeError: Error?
        var redirects = 0
        var originHost: String
        init(maxMemory: Int, origin: String) { self.maxMemory = maxMemory; self.originHost = origin }
    }

    private var session: URLSession!
    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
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

    // MARK: Public API

    /// Whole body in memory (manifests, pages). Fails with `.unsupported` when larger than `maxBytes`.
    func get(_ url: URL, headers: [String: String] = [:], maxBytes: Int = 4 * 1024 * 1024,
             timeout: TimeInterval = 30, method: String = "GET", allowTruncate: Bool = false) throws -> TXResponse {
        let job = Job(maxMemory: maxBytes, origin: url.host?.lowercased() ?? "")
        job.allowTruncate = allowTruncate
        try run(url: url, headers: headers, timeout: timeout, method: method, job: job)
        return try finish(job, url: url, accept: Set(200...299), acceptBodyless: method == "HEAD")
    }

    /// Streams the body to `path` (append mode for resumption). Status must be 200/206.
    func download(_ url: URL, to path: String, append: Bool = false, headers: [String: String] = [:],
                  timeout: TimeInterval = 30, onChunk: ((Int64) -> Void)? = nil) throws -> TXResponse {
        let fm = FileManager.default
        if !append || !fm.fileExists(atPath: path) {
            guard fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                TXDiag.storage("create")
                throw TXFailure.filesystem("파일을 만들 수 없습니다.")
            }
        }
        guard let h = FileHandle(forWritingAtPath: path) else { throw TXFailure.filesystem("파일을 열 수 없습니다.") }
        defer { try? h.close() }
        if append { try? h.seekToEnd() }
        let job = Job(maxMemory: 0, origin: url.host?.lowercased() ?? "")
        job.handle = h
        job.onChunk = onChunk
        try run(url: url, headers: headers, timeout: timeout, method: "GET", job: job)
        return try finish(job, url: url, accept: [200, 206], acceptBodyless: false)
    }

    // MARK: Internals

    private func run(url: URL, headers: [String: String], timeout: TimeInterval, method: String, job: Job) throws {
        try TXCancel.check()
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpShouldHandleCookies = false
        req.setValue(TXHTTPDefaults.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let task = session.dataTask(with: req)
        lock.lock(); jobs[task.taskIdentifier] = job; tasks[task.taskIdentifier] = task; lock.unlock()
        task.resume()
        job.sem.wait()
        lock.lock(); jobs[task.taskIdentifier] = nil; tasks[task.taskIdentifier] = nil; lock.unlock()
    }

    private func finish(_ job: Job, url: URL, accept: Set<Int>, acceptBodyless: Bool) throws -> TXResponse {
        if TXCancel.requested { throw TXFailure.cancelled() }
        if let w = job.writeError {
            let ns = w as NSError
            TXDiag.storage("write", errno: TXDiag.posix(w))
            if ns.domain == NSPOSIXErrorDomain && ns.code == ENOSPC {
                throw TXFailure.filesystem("저장 공간이 부족합니다.")
            }
            throw TXFailure.filesystem("파일에 쓰지 못했습니다.", detail: ns.localizedDescription)
        }
        if job.limitExceeded && !job.truncated { throw TXFailure.unsupported("응답이 너무 커서 해석하지 않았습니다.") }
        if let e = job.error { throw Self.map(e) }
        guard let resp = job.response else { throw TXFailure.network("서버 응답을 받지 못했습니다.") }
        var headers: [String: String] = [:]
        for (k, v) in resp.allHeaderFields { headers[("\(k)").lowercased()] = "\(v)" }
        let status = resp.statusCode
        if !accept.contains(status) {
            throw Self.mapStatus(status)
        }
        return TXResponse(status: status, headers: headers, finalURL: resp.url ?? url, data: job.data, bytes: job.received)
    }

    static func mapStatus(_ status: Int) -> TXFailure {
        switch status {
        case 401, 403, 407:
            return .auth("서버가 접근을 허용하지 않아 중단합니다. (HTTP \(status))", status: status)
        case 429:
            return .blocked("요청이 너무 많아 서버가 거절했습니다. (HTTP 429)", status: 429)
        case 404, 410, 400, 405, 406, 451:
            return TXFailure(code: "unsupported", category: "unsupported",
                             message: "이 주소에서 받을 수 있는 파일을 찾지 못했습니다. (HTTP \(status))", httpStatus: nil, exit: .unsupported)
        case 500...599:
            return .network("서버가 일시적으로 응답하지 못했습니다. (HTTP \(status))", status: status)
        default:
            return .unsupported("예상하지 못한 서버 응답입니다. (HTTP \(status))")
        }
    }

    static func map(_ error: Error) -> TXFailure {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCancelled: return .cancelled()
            case NSURLErrorTimedOut: return .timeout("서버 응답 시간이 초과되었습니다.")
            case NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRequired, NSURLErrorSecureConnectionFailed,
                 NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return .tls("보안 연결을 확인하지 못해 중단합니다.")
            case NSURLErrorUserAuthenticationRequired: return .auth("로그인이 필요한 주소입니다.")
            case NSURLErrorFileDoesNotExist, NSURLErrorBadURL, NSURLErrorUnsupportedURL:
                return .unsupported("지원하지 않는 주소입니다.")
            case NSURLErrorDataLengthExceedsMaximum, NSURLErrorHTTPTooManyRedirects:
                return .unsupported("응답을 해석할 수 없습니다.")
            default: return .network("네트워크 연결이 끊어졌거나 서버에 닿지 못했습니다.", detail: "\(ns.domain) \(ns.code)")
            }
        }
        return .network("네트워크 오류가 발생했습니다.", detail: "\(ns.domain) \(ns.code)")
    }

    // MARK: URLSessionDataDelegate

    private func job(_ task: URLSessionTask) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let j = job(dataTask)
        j?.response = response as? HTTPURLResponse
        // Only a successful answer is a file body; an error page is never written into the output file.
        if let code = (response as? HTTPURLResponse)?.statusCode { j?.bodyAccepted = (200...299).contains(code) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let j = job(dataTask) else { return }
        if !j.bodyAccepted && j.handle != nil { return }
        j.received += Int64(data.count)
        if let h = j.handle {
            do { try h.write(contentsOf: data) } catch {
                j.writeError = error
                dataTask.cancel()
                return
            }
        } else {
            if j.data.count + data.count > j.maxMemory {
                j.limitExceeded = true
                if j.allowTruncate {
                    j.data.append(data.prefix(max(0, j.maxMemory - j.data.count)))
                    j.truncated = true
                }
                dataTask.cancel()
                return
            }
            j.data.append(data)
        }
        j.onChunk?(j.received)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let j = job(task) else { return }
        // A cancel we caused (size limit / write error) is reported through its own flag.
        if let e = error, !(j.limitExceeded || j.writeError != nil) { j.error = e; TXDiag.requestFailed(e) }
        if j.truncated { j.error = nil }
        j.sem.signal()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let j = job(task), let url = request.url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.user == nil, url.password == nil else {
            completionHandler(nil); return
        }
        j.redirects += 1
        if j.redirects > 8 { completionHandler(nil); return }
        let host = url.host?.lowercased() ?? ""
        if TXSafety.isPrivateHost(host), !TXSafety.isPrivateHost(j.originHost) {
            completionHandler(nil); return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        TXDiag.network(metrics)
    }

    // TLS is never relaxed: no didReceive challenge override.
}
