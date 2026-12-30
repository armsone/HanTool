import Foundation

struct MaxRelayBucket: Equatable, Sendable {
    let ts: Int
    let count: Int
}

struct MaxRelayStatsSnapshot: Equatable, Sendable {
    let running: Int
    let today: Int
    let succeeded: Int
    let buckets: [MaxRelayBucket]
    let since: Int

    var successRatePercent: Int? {
        guard today > 0 else { return nil }
        let clamped = min(max(succeeded, 0), today)
        return Int((Double(clamped) / Double(today) * 100.0).rounded())
    }
}

enum MaxRelayDisplayState: Equatable, Sendable {
    case idle
    case loading
    case unconfigured
    case connected(MaxRelayStatsSnapshot, fetchedAt: Date)
    case disconnected(reason: String)

    var statusTitle: String {
        switch self {
        case .idle, .loading:
            return "확인 중…"
        case .unconfigured:
            return "설정 없음"
        case .connected:
            return "정상 연결"
        case .disconnected:
            return "연결 끊김"
        }
    }

    var snapshot: MaxRelayStatsSnapshot? {
        if case .connected(let snapshot, _) = self {
            return snapshot
        }
        return nil
    }
}

internal enum MaxRelayHistory {
    static let bucketIntervalSeconds = 600 // 10 minutes
    static let windowSeconds = 24 * 60 * 60

    /// Builds 10-minute samples for the trailing 24 hours.
    /// - Intervals before `since` are omitted (left blank on the chart).
    /// - Missing intervals at or after `since` are filled with 0.
    static func samples(from snapshot: MaxRelayStatsSnapshot?, now: Date = Date()) -> [UsageConsumptionSample] {
        guard let snapshot else { return [] }
        let nowSec = Int(now.timeIntervalSince1970)
        let windowStartSec = nowSec - windowSeconds
        let effectiveStartSec = max(windowStartSec, snapshot.since)
        guard effectiveStartSec <= nowSec else { return [] }

        let firstBucket = (effectiveStartSec / bucketIntervalSeconds) * bucketIntervalSeconds
        let lastBucket = (nowSec / bucketIntervalSeconds) * bucketIntervalSeconds

        var countsByTs: [Int: Int] = [:]
        for bucket in snapshot.buckets {
            let aligned = (bucket.ts / bucketIntervalSeconds) * bucketIntervalSeconds
            guard aligned >= firstBucket, aligned <= lastBucket else { continue }
            countsByTs[aligned, default: 0] += max(0, bucket.count)
        }

        var result: [UsageConsumptionSample] = []
        if firstBucket <= lastBucket {
            var ts = firstBucket
            while ts <= lastBucket {
                let count = countsByTs[ts] ?? 0
                let displayTs = max(ts, effectiveStartSec)
                result.append(UsageConsumptionSample(
                    at: Date(timeIntervalSince1970: TimeInterval(displayTs)),
                    amount: Double(count)
                ))
                ts += bucketIntervalSeconds
            }
        }
        return result.sorted { $0.at > $1.at }
    }
}

private final class MaxRelayNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct MaxRelayClientConfig: Decodable {
    let url: String?
    let token: String?
}

private struct MaxRelayStatsResponse: Decodable {
    struct RawBucket: Decodable {
        let ts: Int
        let count: Int
    }
    let running: Int
    let today: Int
    let succeeded: Int
    let buckets: [RawBucket]
    let since: Int
}

@MainActor
final class MaxRelayStore: ObservableObject {
    static let shared = MaxRelayStore()
    static let didUpdateNotification = Notification.Name("MaxRelayStoreDidUpdateNotification")

    @Published private(set) var state: MaxRelayDisplayState = .idle

    private var isFetching = false
    private var lastFetchDate: Date?
    private let minimumAutoRefreshInterval: TimeInterval = 15
    private let activeRefreshInterval: TimeInterval = 30
    private var activeObserverCount = 0
    private var refreshTimer: Timer?

    private static let configURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config")
        .appendingPathComponent("max-relay")
        .appendingPathComponent("client.json")

    private init() {}

    func beginObserving() {
        activeObserverCount += 1
        ensureTimerRunning()
        refreshIfNeeded(force: false)
    }

    func endObserving() {
        activeObserverCount = max(0, activeObserverCount - 1)
        if activeObserverCount == 0 {
            refreshTimer?.invalidate()
            refreshTimer = nil
        }
    }

    private func ensureTimerRunning() {
        guard refreshTimer == nil, activeObserverCount > 0 else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: activeRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshIfNeeded(force: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func refreshIfNeeded(force: Bool) {
        guard !isFetching else { return }
        let now = Date()
        if !force, let lastFetchDate, now.timeIntervalSince(lastFetchDate) < minimumAutoRefreshInterval {
            return
        }
        isFetching = true
        if case .idle = state {
            updateState(.loading)
        }
        let configURL = Self.configURL
        Task.detached(priority: .utility) {
            let outcome = await Self.performFetch(configURL: configURL)
            await MainActor.run {
                self.isFetching = false
                self.lastFetchDate = Date()
                self.updateState(outcome)
            }
        }
    }

    private func updateState(_ newState: MaxRelayDisplayState) {
        state = newState
        NotificationCenter.default.post(name: Self.didUpdateNotification, object: nil)
    }

    private static func buildStatsURL(from baseString: String) -> URL? {
        let trimmed = baseString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else { return nil }
        guard components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty else {
            return nil
        }
        let currentPath = components.path
        if currentPath.isEmpty || currentPath == "/" {
            components.path = "/stats"
        } else if currentPath.hasSuffix("/") {
            components.path = currentPath + "stats"
        } else {
            components.path = currentPath + "/stats"
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func performFetch(configURL: URL) async -> MaxRelayDisplayState {
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return .unconfigured
        }
        guard let configData = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(MaxRelayClientConfig.self, from: configData),
              let urlString = config.url,
              let token = config.token?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty,
              let statsURL = buildStatsURL(from: urlString) else {
            return .unconfigured
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.urlCache = nil
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.httpCookieStorage = nil
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.timeoutIntervalForRequest = 4.0
        sessionConfig.timeoutIntervalForResource = 5.0

        let delegate = MaxRelayNoRedirectDelegate()
        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: statsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        request.httpBody = Data("{}".utf8)

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .disconnected(reason: "응답을 확인할 수 없습니다")
            }
            guard http.statusCode == 200 else {
                if http.statusCode == 401 || http.statusCode == 403 {
                    return .disconnected(reason: "인증 오류")
                }
                return .disconnected(reason: "서버 응답 오류 (\(http.statusCode))")
            }
            guard let decoded = try? JSONDecoder().decode(MaxRelayStatsResponse.self, from: data) else {
                return .disconnected(reason: "응답 형식 오류")
            }
            let snapshot = MaxRelayStatsSnapshot(
                running: max(0, decoded.running),
                today: max(0, decoded.today),
                succeeded: max(0, decoded.succeeded),
                buckets: decoded.buckets.map { MaxRelayBucket(ts: $0.ts, count: max(0, $0.count)) },
                since: decoded.since
            )
            return .connected(snapshot, fetchedAt: Date())
        } catch {
            return .disconnected(reason: "서버에 연결할 수 없습니다")
        }
    }
}
