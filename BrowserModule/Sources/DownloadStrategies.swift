import Foundation
import CryptoKit

/// Analysis (metadata/format extraction) strategies.
public enum AnalysisStrategy: String, CaseIterable, Codable {
    case ytdlpDefault = "ytdlp_default"
    case ytdlpStable = "ytdlp_stable"
    case browserDiscovery = "browser_discovery"
    /// Second MAX-style browser path: the single explicit, standard-playing main video of the same page.
    case browserPrimaryVideo = "browser_primary_video"

    public var displayName: String {
        switch self {
        case .ytdlpDefault: return "기본 분석 엔진"
        case .ytdlpStable: return "안정본(1.71.10) 분석 엔진"
        case .browserDiscovery: return "내장 브라우저 탐색"
        case .browserPrimaryVideo: return "내장 브라우저 주 영상 탐색"
        }
    }

    /// Reference technique this strategy executes. Default + stable runtime are versions of the same technique
    /// (merged: enhanced first, stable as its own fallback); the two browser paths are different algorithms.
    var technique: TechniqueID {
        switch self {
        case .ytdlpDefault, .ytdlpStable: return .downie
        case .browserDiscovery, .browserPrimaryVideo: return .maxBrowser
        }
    }

    public var usesStableRuntime: Bool {
        self == .ytdlpStable
    }
}

/// Transfer (media download) strategies.
public enum TransferStrategy: String, CaseIterable, Codable {
    case adaptive = "adaptive"
    case sequential = "sequential"
    case stableAdaptive = "stable_adaptive"

    public var displayName: String {
        switch self {
        case .adaptive: return "적응형 고속 전송"
        case .sequential: return "단일 순차 전송"
        case .stableAdaptive: return "안정본(1.71.10) 전송"
        }
    }

    /// All three are the same FetchV-style fragment technique: enhanced adaptive, single sequential, stable build.
    var technique: TechniqueID { .fetchv }

    public var engineTransferMode: String {
        switch self {
        case .adaptive, .stableAdaptive: return "adaptive"
        case .sequential: return "sequential"
        }
    }

    public var usesStableRuntime: Bool {
        self == .stableAdaptive
    }
}

/// Per-job in-memory strategy attempt tracker (cleared on new user attempt or terminal completion).
public struct JobStrategyState {
    public var triedAnalysis: [AnalysisStrategy] = []
    public var currentAnalysis: AnalysisStrategy = .ytdlpDefault
    public var triedTransfer: [TransferStrategy] = []
    public var currentTransfer: TransferStrategy = .adaptive

    public init(initialAnalysis: AnalysisStrategy = .ytdlpDefault,
                initialTransfer: TransferStrategy = .adaptive) {
        self.currentAnalysis = initialAnalysis
        self.currentTransfer = initialTransfer
        self.triedAnalysis = [initialAnalysis]
        self.triedTransfer = [initialTransfer]
    }
}

/// Central registry for multi-engine strategy selection, site-level last-success memory (hashed host only),
/// and strict fail-fast vs. auto-switch classification.
public final class DownloadStrategyRegistry {
    public static let shared = DownloadStrategyRegistry()

    private static let analysisDefaultsKey = "htd.strategy.lastAnalysisByHostHash.v1"
    private static let transferDefaultsKey = "htd.strategy.lastTransferByHostHash.v1"
    private static let executorDefaultsKey = "htd.strategy.lastExecutorByHostHash.v1"
    private static let maxStoredHosts = 128

    private let lock = NSLock()

    /// Ordered default chains. New strategies can be registered/reordered here without touching callers.
    public var defaultAnalysisChain: [AnalysisStrategy] = [.ytdlpDefault, .ytdlpStable, .browserDiscovery, .browserPrimaryVideo]
    public var defaultTransferChain: [TransferStrategy] = [.adaptive, .sequential, .stableAdaptive]

    private init() {}

    /// Local-only SHA256 hash of the normalized host. Never stores raw hostnames, URLs, or credentials.
    public static func hostHash(for urlOrHost: String) -> String? {
        let trimmed = urlOrHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let host: String
        if let parsedHost = URL(string: trimmed)?.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !parsedHost.isEmpty {
            host = parsedHost
        } else if !trimmed.contains("://") && !trimmed.contains("/") {
            host = trimmed
        } else {
            return nil
        }
        let digest = SHA256.hash(data: Data(host.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func availableAnalysisChain(supportsBrowserDiscovery: Bool, stableAvailable: Bool,
                                       supportsPrimaryVideo: Bool = false) -> [AnalysisStrategy] {
        defaultAnalysisChain.filter { strategy in
            if strategy == .browserDiscovery && !supportsBrowserDiscovery { return false }
            if strategy == .browserPrimaryVideo && !supportsPrimaryVideo { return false }
            if strategy == .ytdlpStable && !stableAvailable { return false }
            return true
        }
    }

    public func availableTransferChain(stableAvailable: Bool) -> [TransferStrategy] {
        defaultTransferChain.filter { strategy in
            if strategy == .stableAdaptive && !stableAvailable { return false }
            return true
        }
    }

    public func preferredAnalysisStrategy(for urlOrHost: String, usesUserDefaults: Bool,
                                          supportsBrowserDiscovery: Bool = false,
                                          stableAvailable: Bool = true,
                                          supportsPrimaryVideo: Bool = false) -> AnalysisStrategy {
        let chain = availableAnalysisChain(supportsBrowserDiscovery: supportsBrowserDiscovery,
                                           stableAvailable: stableAvailable,
                                           supportsPrimaryVideo: supportsPrimaryVideo)
        let fallback = supportsBrowserDiscovery && chain.contains(.browserDiscovery)
            ? .browserDiscovery
            : (chain.first ?? .ytdlpDefault)
        guard usesUserDefaults, let hash = Self.hostHash(for: urlOrHost) else {
            return fallback
        }
        lock.lock()
        defer { lock.unlock() }
        let map = UserDefaults.standard.dictionary(forKey: Self.analysisDefaultsKey) as? [String: String]
        if let raw = map?[hash], let strategy = AnalysisStrategy(rawValue: raw), chain.contains(strategy) {
            return strategy
        }
        return fallback
    }

    public func preferredTransferStrategy(for urlOrHost: String, usesUserDefaults: Bool,
                                          stableAvailable: Bool = true) -> TransferStrategy {
        let chain = availableTransferChain(stableAvailable: stableAvailable)
        let fallback = chain.first ?? .adaptive
        guard usesUserDefaults, let hash = Self.hostHash(for: urlOrHost) else {
            return fallback
        }
        lock.lock()
        defer { lock.unlock() }
        let map = UserDefaults.standard.dictionary(forKey: Self.transferDefaultsKey) as? [String: String]
        if let raw = map?[hash], let strategy = TransferStrategy(rawValue: raw), chain.contains(strategy) {
            return strategy
        }
        return fallback
    }

    public func recordAnalysisSuccess(_ strategy: AnalysisStrategy, for urlString: String, usesUserDefaults: Bool) {
        guard usesUserDefaults, let hash = Self.hostHash(for: urlString) else { return }
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: Self.analysisDefaultsKey) as? [String: String]) ?? [:]
        if map.count >= Self.maxStoredHosts, map[hash] == nil, let firstKey = map.keys.first {
            map.removeValue(forKey: firstKey)
        }
        map[hash] = strategy.rawValue
        UserDefaults.standard.set(map, forKey: Self.analysisDefaultsKey)
    }

    public func recordTransferSuccess(_ strategy: TransferStrategy, for urlString: String, usesUserDefaults: Bool) {
        guard usesUserDefaults, let hash = Self.hostHash(for: urlString) else { return }
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: Self.transferDefaultsKey) as? [String: String]) ?? [:]
        if map.count >= Self.maxStoredHosts, map[hash] == nil, let firstKey = map.keys.first {
            map.removeValue(forKey: firstKey)
        }
        map[hash] = strategy.rawValue
        UserDefaults.standard.set(map, forKey: Self.transferDefaultsKey)
    }

    /// Last independent executor that finished a download for this host (hashed host only, same store rules as above).
    func preferredExecutor(for urlOrHost: String, usesUserDefaults: Bool) -> TechniqueExecutorID? {
        guard usesUserDefaults, let hash = Self.hostHash(for: urlOrHost) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        let map = UserDefaults.standard.dictionary(forKey: Self.executorDefaultsKey) as? [String: String]
        return map?[hash].flatMap(TechniqueExecutorID.init(rawValue:))
    }

    func recordExecutorSuccess(_ executor: TechniqueExecutorID, for urlString: String, usesUserDefaults: Bool) {
        guard usesUserDefaults, let hash = Self.hostHash(for: urlString) else { return }
        lock.lock()
        defer { lock.unlock() }
        var map = (UserDefaults.standard.dictionary(forKey: Self.executorDefaultsKey) as? [String: String]) ?? [:]
        if map.count >= Self.maxStoredHosts, map[hash] == nil, let firstKey = map.keys.first {
            map.removeValue(forKey: firstKey)
        }
        map[hash] = executor.rawValue
        UserDefaults.standard.set(map, forKey: Self.executorDefaultsKey)
    }

    public func nextAnalysisStrategy(after tried: [AnalysisStrategy],
                                     supportsBrowserDiscovery: Bool = false,
                                     stableAvailable: Bool = true,
                                     supportsPrimaryVideo: Bool = false) -> AnalysisStrategy? {
        availableAnalysisChain(supportsBrowserDiscovery: supportsBrowserDiscovery,
                               stableAvailable: stableAvailable,
                               supportsPrimaryVideo: supportsPrimaryVideo)
            .first { !tried.contains($0) }
    }

    public func nextTransferStrategy(after tried: [TransferStrategy],
                                     stableAvailable: Bool = true) -> TransferStrategy? {
        availableTransferChain(stableAvailable: stableAvailable)
            .first { !tried.contains($0) }
    }

    public static func hasBlockedFailureSignals(errorCode: String?,
                                                message: String?,
                                                detail: String? = nil,
                                                httpStatus: Int? = nil) -> Bool {
        if let status = httpStatus, [401, 403, 429].contains(status) {
            return true
        }
        let code = (errorCode ?? "").lowercased()
        let blockedCodes: Set<String> = [
            "auth_required", "login_required", "session_mismatch", "permission_denied",
            "drm", "drm_protected", "key_error", "tls_error", "certificate_error", "proxy_error",
            "disk_full", "no_space", "cancelled", "user_cancelled",
            "verificationfailed", "verificationincomplete", "selectionchanged",
            "assist_http_unsupported", "bad_request", "security_blocked", "blocked"
        ]
        if blockedCodes.contains(code) {
            return true
        }
        let combined = ((message ?? "") + " " + (detail ?? "")).lowercased()
        if ["401", "403", "429"].contains(where: { containsStandaloneStatusToken($0, in: combined) }) {
            return true
        }
        let blockedKeywords = [
            "로그인", "인증", "권한", "보호", "drm", "암호화",
            "키 오류", "key error", "인증서", "certificate", "tls", "ssl", "프록시", "proxy",
            "저장 공간", "용량 부족", "취소", "검증", "변조", "선택 변경", "차단", "보안",
            "login", "sign in", "sign-in", "auth", "forbidden", "unauthorized",
            "too many requests", "permission"
        ]
        return blockedKeywords.contains(where: { combined.contains($0) })
    }

    private static func containsStandaloneStatusToken(_ token: String, in text: String) -> Bool {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: token, range: searchStart..<text.endIndex) {
            let hasLeadingDigit = range.lowerBound > text.startIndex &&
                isASCIIDigit(text[text.index(before: range.lowerBound)])
            let hasTrailingDigit = range.upperBound < text.endIndex &&
                isASCIIDigit(text[range.upperBound])
            if !hasLeadingDigit && !hasTrailingDigit {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isASCIIDigit(_ character: Character) -> Bool {
        character.isASCII && character.isNumber
    }

    /// Strict fail-fast check: only explicit transient/analysis errors are allowed; unknown errors return false.
    public static func isAutoSwitchAllowed(errorCode: String?,
                                           category: String? = nil,
                                           message: String?,
                                           detail: String? = nil,
                                           httpStatus: Int? = nil) -> Bool {
        if hasBlockedFailureSignals(errorCode: errorCode, message: message, detail: detail, httpStatus: httpStatus) {
            return false
        }
        let cat = (category ?? "").lowercased()
        let blockedCategories: Set<String> = [
            "tls", "proxy", "filesystem", "resource", "auth", "permission", "drm", "cancelled", "verification", "other"
        ]
        if blockedCategories.contains(cat) {
            return false
        }
        if let status = httpStatus {
            return (500...599).contains(status)
        }
        if ["network", "timeout", "incomplete", "unsupported", "no_formats"].contains(cat) {
            return true
        }
        let code = (errorCode ?? "").lowercased()
        let allowedCodes: Set<String> = [
            "unsupported", "no_formats", "network_error", "timeout", "incomplete"
        ]
        if allowedCodes.contains(code) {
            return true
        }
        return false
    }
}
