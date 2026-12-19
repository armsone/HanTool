import Foundation
import Network
import WebKit
import Security
import LocalAuthentication
import HTTThemeCore

/// The app's own login session ("전용 로그인").
///
/// * One app-owned persistent WKWebsiteDataStore (fixed identifier, not Safari's shared cookies): a login stays after
///   the app quits and ends only when the user clears the session ('세션 지우기'). No Safari/Chrome/other browser
///   cookies or keychain items are ever read.
/// * The user signs in by themselves in the app's window; the only fill is the optional Google password the user
///   saved in this app's own Keychain item (GoogleCredentialStore), and nothing is ever submitted for them.
/// * For a job, only cookies of the site the user bound to that job (its address, or the login page it came from)
///   are exported, in memory, into the engine's stdin request. Host-only/Domain/Path/Secure/expiry travel with each
///   cookie; partitioned cookies and anything that cannot be represented faithfully are left out (counted, not shown).
@MainActor
public final class SessionManager: ObservableObject {
    /// Stable desktop Safari-style UA, used by the login WebView and by engine requests that carry this session.
    public static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) \(SystemSafariVersion.applicationName)"

    @Published public private(set) var isAlive = false
    /// Sites (eTLD+1) the user navigated to in this session; shown as choices, never used to dump everything.
    @Published public private(set) var visitedSites: [String] = []
    /// Connection-assist generation this session's store was configured with (nil = system connection).
    @Published public private(set) var proxyGeneration: Int?

    private(set) var dataStore: WKWebsiteDataStore?
    /// Connection-assist generation of the alternate store (nil = system connection).
    @Published public private(set) var alternateProxyGeneration: Int?
    /// The store of the route the global switch does NOT select. A WKWebsiteDataStore carries one proxy configuration
    /// for all of its views and cannot be changed per tab, so a tab whose site uses the other route gets its own
    /// separately identified store. Cookies and site data of the two stores are never copied into each other.
    private(set) var alternateStore: WKWebsiteDataStore?

    /// True while the primary store exists (the one `proxyGeneration` describes).
    var hasPrimaryStore: Bool { dataStore != nil }

    /// Stable identifier of the app's own persistent store (public WKWebsiteDataStore(forIdentifier:) API).
    /// Unchanged from earlier versions: existing logins stay in this store.
    private static let storeIdentifier = UUID(uuidString: "6F1D2B7A-3C54-4E8B-9A10-48D7C5E21B93")!
    /// Identifier of the alternate-route store (new; only created once a site actually needs the other route).
    private static let alternateStoreIdentifier = UUID(uuidString: "B3A8E0C4-5D17-4F62-8E39-0C6A71D94F25")!
    private static let alternateStoreUsedKey = "SessionManager.alternateStoreUsed"

    /// false = isolated/verification run: a throwaway non-persistent store, the fixed-identifier store is never touched.
    private let persistent: Bool

    // MARK: - Opt-out Login Continuity Across Restart

    private static let snapshotCutoffKey = "SessionManager.loginContinuitySnapshotCutoffs"
    private static let globalSnapshotCutoffKey = "SessionManager.loginContinuityGlobalSnapshotCutoff"
    private static let optInDefaultsKey = "SessionManager.loginContinuityOptInHosts"
    private static let optOutDefaultsKey = "SessionManager.loginContinuityOptOutHosts"
    private static let keychainService = "com.htd.session.continuity"
    private static let snapshotValidityDuration: TimeInterval = 7 * 86400 // short-lived bounded (7 days)
    private static let maxSnapshotsPerHost = 50 // bounded backup
    private static let maxSnapshotBytes = 64 * 1024 // 64 KB bounded size

    @Published public private(set) var optOutHosts: Set<String>
    @Published public private(set) var loginContinuityAccessIssue: String?
    var onLoginContinuityAccessIssue: ((String) -> Void)?

    private static func loadOptOutHosts() -> Set<String> {
        let defaults = HTDBrowserDefaults.standard
        if let savedOptOut = defaults.stringArray(forKey: optOutDefaultsKey) {
            return Set(savedOptOut.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        }
        // Migration: migrate explicit old off from snapshot cutoff keys minus old opt-in hosts,
        // only if old opt-in preference exists; distinguish new installation.
        if defaults.object(forKey: optInDefaultsKey) != nil {
            let oldOptInList = defaults.stringArray(forKey: optInDefaultsKey) ?? []
            let oldOptIn = Set(oldOptInList.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
            let cutoffs = defaults.dictionary(forKey: snapshotCutoffKey) ?? [:]
            var migratedOptOut = Set<String>()
            for key in cutoffs.keys {
                let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmed.isEmpty && !oldOptIn.contains(trimmed) {
                    migratedOptOut.insert(trimmed)
                }
            }
            defaults.set(Array(migratedOptOut).sorted(), forKey: optOutDefaultsKey)
            return migratedOptOut
        }
        // New installation: default empty optOutHosts (HTTPS login continuity default ON)
        defaults.set([String](), forKey: optOutDefaultsKey)
        return []
    }

    private struct SharedCookieScope: Hashable {
        let storageKey: String
        let parentDomain: String
        let hosts: Set<String>
    }

    private static let sharedCookieScopes: [SharedCookieScope] = [
        SharedCookieScope(
            storageKey: "shared:.aliexpress.com",
            parentDomain: ".aliexpress.com",
            hosts: ["aliexpress.com", "ko.aliexpress.com", "www.aliexpress.com"]
        ),
        SharedCookieScope(
            storageKey: "shared:.donga.com",
            parentDomain: ".donga.com",
            hosts: ["donga.com", "mlbpark.donga.com", "secure.donga.com"]
        )
    ]

    private static func sharedCookieScope(forHost host: String) -> SharedCookieScope? {
        sharedCookieScopes.first { $0.hosts.contains(host) }
    }

    private enum RestoreTarget {
        case host(String)
        case shared(SharedCookieScope)

        var key: String {
            switch self {
            case .host(let host): return host
            case .shared(let scope): return scope.storageKey
            }
        }
    }

    private var restoredHosts = Set<String>()
    private var restoredSharedKeys = Set<String>()
    private var inFlightRestoreGenerations: [String: UInt64] = [:]
    private var restoreWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var deferredSnapshotTargets = Set<String>()
    private var hasUnrestoredCookieChange = false
    private var needsSnapshotOnAttach = false
    private var cookieObserver: CookieObserverBridge?
    private var activeObserverStore: WKWebsiteDataStore?
    private var observerGeneration: UInt64 = 0
    /// Cookie notifications arrive many times a second on busy pages: at most one snapshot pass per interval.
    private lazy var snapshotPasses = CookiePassCoalescer(interval: .seconds(2)) { [weak self] in
        await self?.snapshotChangedCookies()
    }
    /// Hosts whose backup this launch already deleted or invalidated; repeating it would only rewrite the same state.
    private var hostsWithoutSnapshot = Set<String>()
    private var isKeychainAccessBlocked = false

    public init(persistent: Bool = true) {
        self.persistent = persistent
        self.optOutHosts = persistent ? Self.loadOptOutHosts() : []
    }

    private func isSharedContinuityEnabled(for scope: SharedCookieScope) -> Bool {
        guard persistent else { return false }
        return !scope.hosts.contains(where: { optOutHosts.contains($0) })
    }

    public func isLoginContinuityEnabled(forHost host: String?) -> Bool {
        guard persistent else { return false }
        guard let h = sanitizeHost(host) else { return false }
        return !optOutHosts.contains(h)
    }

    public func setLoginContinuityEnabled(_ enabled: Bool, forHost host: String?) {
        guard persistent else { return }
        guard let h = sanitizeHost(host) else { return }
        hostsWithoutSnapshot.remove(h)
        deferredSnapshotTargets.remove(h)
        let sharedScope = Self.sharedCookieScope(forHost: h)
        if enabled {
            invalidateSnapshot(forHost: h)
            optOutHosts.remove(h)
            // Enabling must snapshot existing cookies immediately and set host restored to avoid old copy
            restoredHosts.insert(h)
            if let sharedScope, isSharedContinuityEnabled(for: sharedScope) {
                hostsWithoutSnapshot.remove(sharedScope.storageKey)
                deferredSnapshotTargets.remove(sharedScope.storageKey)
                invalidateSnapshot(forHost: sharedScope.storageKey)
                restoredSharedKeys.insert(sharedScope.storageKey)
            }
            handleCookiesChanged()
        } else {
            invalidateSnapshot(forHost: h)
            optOutHosts.insert(h)
            restoredHosts.remove(h)
            deleteKeychainSnapshot(forHost: h)
            if let sharedScope {
                hostsWithoutSnapshot.remove(sharedScope.storageKey)
                deferredSnapshotTargets.remove(sharedScope.storageKey)
                restoredSharedKeys.remove(sharedScope.storageKey)
                deleteKeychainSnapshot(forHost: sharedScope.storageKey)
            }
            observerGeneration &+= 1
        }
        HTDBrowserDefaults.standard.set(Array(optOutHosts).sorted(), forKey: Self.optOutDefaultsKey)
    }

    public func sanitizeHost(_ host: String?) -> String? {
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty, !host.contains("/"), !host.contains(":") else { return nil }
        return host
    }

    private func setupCookieObserver(for store: WKWebsiteDataStore) {
        guard persistent else { return }
        if let oldStore = activeObserverStore, let bridge = cookieObserver {
            oldStore.httpCookieStore.remove(bridge)
        }
        let bridge = CookieObserverBridge { [weak self] in
            self?.handleCookiesChanged()
        }
        cookieObserver = bridge
        activeObserverStore = store
        store.httpCookieStore.add(bridge)
        if needsSnapshotOnAttach {
            needsSnapshotOnAttach = false
            handleCookiesChanged()
        }
    }

    private func isRepresentableSessionCookie(_ cookie: HTTPCookie, now: Date) -> Bool {
        guard cookie.isSessionOnly else { return false }
        if Self.isPartitioned(cookie) || cookie.name.isEmpty || cookie.portList?.isEmpty == false {
            return false
        }
        if let exp = cookie.expiresDate, exp <= now {
            return false
        }
        return true
    }

    private func filterSessionOnlyCookies(from all: [HTTPCookie], forHost host: String) -> [HTTPCookie] {
        let now = Date()
        return all.filter { cookie in
            guard isRepresentableSessionCookie(cookie, now: now) else { return false }
            // Trimmed exact domain == host (exclude shared parent-domain cookies handled by shared scopes)
            let cDomain = cookie.domain.lowercased()
            if Self.sharedCookieScopes.contains(where: { $0.parentDomain == cDomain }) {
                return false
            }
            let trimmedDomain = cDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return trimmedDomain == host
        }
    }

    private func filterSharedSessionOnlyCookies(from all: [HTTPCookie], for scope: SharedCookieScope) -> [HTTPCookie] {
        let now = Date()
        return all.filter { cookie in
            guard isRepresentableSessionCookie(cookie, now: now) else { return false }
            let cDomain = cookie.domain.lowercased()
            return cDomain == scope.parentDomain && cDomain.hasPrefix(".")
        }
    }

    private func handleCookiesChanged() {
        guard persistent, !isClearing, dataStore != nil else { return }
        if !inFlightRestoreGenerations.isEmpty {
            deferredSnapshotTargets.formUnion(inFlightRestoreGenerations.keys)
        }
        snapshotPasses.signal()
    }

    private func snapshotChangedCookies() async {
        guard persistent, !isClearing, let store = dataStore else { return }
        let activeHosts = restoredHosts.subtracting(optOutHosts)
        let activeSharedScopes = Self.sharedCookieScopes.filter {
            restoredSharedKeys.contains($0.storageKey) && isSharedContinuityEnabled(for: $0)
        }
        guard !activeHosts.isEmpty || !activeSharedScopes.isEmpty else {
            hasUnrestoredCookieChange = true
            return
        }
        let currentGeneration = observerGeneration
        hasUnrestoredCookieChange = false

        let all = await store.httpCookieStore.allCookies()

        // Revalidate dataStore identity, optOutHosts and generation after the await; never write during restoration
        // or before a host has finished its first restore.
        guard !isClearing, observerGeneration == currentGeneration, dataStore === store else { return }

        let now = Date()
        for cookie in all {
            guard isRepresentableSessionCookie(cookie, now: now) else { continue }
            let cDomain = cookie.domain.lowercased()
            if cDomain.hasPrefix("."),
               let scope = Self.sharedCookieScopes.first(where: { $0.parentDomain == cDomain }),
               isSharedContinuityEnabled(for: scope),
               !restoredSharedKeys.contains(scope.storageKey) {
                deferredSnapshotTargets.insert(scope.storageKey)
            }
            let trimmed = cDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if !trimmed.isEmpty,
               !optOutHosts.contains(trimmed),
               !restoredHosts.contains(trimmed),
               deferredSnapshotTargets.count < 256 {
                deferredSnapshotTargets.insert(trimmed)
            }
        }

        for host in activeHosts.intersection(restoredHosts).subtracting(optOutHosts) {
            if inFlightRestoreGenerations[host] != nil {
                deferredSnapshotTargets.insert(host)
                continue
            }
            let validRepresentable = filterSessionOnlyCookies(from: all, forHost: host)
            if !validRepresentable.isEmpty {
                // Replace snapshot with fresh state (no write when unchanged)
                saveKeychainSnapshot(cookies: validRepresentable, forHost: host)
            } else if hostsWithoutSnapshot.insert(host).inserted {
                // Stale snapshot / logout: delete backup once
                deleteKeychainSnapshot(forHost: host)
            }
        }

        for scope in activeSharedScopes where restoredSharedKeys.contains(scope.storageKey) && isSharedContinuityEnabled(for: scope) {
            if inFlightRestoreGenerations[scope.storageKey] != nil {
                deferredSnapshotTargets.insert(scope.storageKey)
                continue
            }
            let validRepresentable = filterSharedSessionOnlyCookies(from: all, for: scope)
            if !validRepresentable.isEmpty {
                saveKeychainSnapshot(cookies: validRepresentable, forHost: scope.storageKey, sharedScope: scope)
            } else if hostsWithoutSnapshot.insert(scope.storageKey).inserted {
                deleteKeychainSnapshot(forHost: scope.storageKey)
            }
        }
    }

    public func restoreSessionCookiesIfNeeded(forHost rawHost: String, store: WKWebsiteDataStore) async {
        guard persistent, !isClearing, dataStore === store else { return }
        guard let host = sanitizeHost(rawHost) else { return }
        if let scope = Self.sharedCookieScope(forHost: host) {
            await restoreTargetIfNeeded(.shared(scope), store: store)
            guard persistent, !isClearing, dataStore === store else { return }
        }
        await restoreTargetIfNeeded(.host(host), store: store)
    }

    private func isTargetRestored(_ target: RestoreTarget) -> Bool {
        switch target {
        case .host(let host): return restoredHosts.contains(host)
        case .shared(let scope): return restoredSharedKeys.contains(scope.storageKey)
        }
    }

    private func markTargetRestored(_ target: RestoreTarget) {
        switch target {
        case .host(let host): restoredHosts.insert(host)
        case .shared(let scope): restoredSharedKeys.insert(scope.storageKey)
        }
    }

    private func isTargetContinuityEnabled(_ target: RestoreTarget) -> Bool {
        switch target {
        case .host(let host): return !optOutHosts.contains(host)
        case .shared(let scope): return isSharedContinuityEnabled(for: scope)
        }
    }

    private func matchesTargetScope(record: CookieRecord, target: RestoreTarget) -> Bool {
        let domain = record.domain.lowercased()
        switch target {
        case .host(let host):
            if Self.sharedCookieScopes.contains(where: { $0.parentDomain == domain }) {
                return false
            }
            let recordTrimmed = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard recordTrimmed == host else { return false }
            if let hostOnly = record.hostOnly {
                return !domain.hasPrefix(".") == hostOnly
            }
            return true
        case .shared(let scope):
            return domain == scope.parentDomain && domain.hasPrefix(".") && record.hostOnly == false
        }
    }

    private func matchesTargetCookie(_ cookie: HTTPCookie, record: CookieRecord, target: RestoreTarget) -> Bool {
        let domain = cookie.domain.lowercased()
        guard domain == record.domain.lowercased(), cookie.path == record.path else { return false }
        switch target {
        case .host(let host):
            if Self.sharedCookieScopes.contains(where: { $0.parentDomain == domain }) {
                return false
            }
            let cookieTrimmed = domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard cookieTrimmed == host else { return false }
            if let hostOnly = record.hostOnly {
                return !domain.hasPrefix(".") == hostOnly
            }
            return true
        case .shared(let scope):
            return domain == scope.parentDomain && domain.hasPrefix(".")
        }
    }

    private func restoreTargetIfNeeded(_ target: RestoreTarget, store: WKWebsiteDataStore) async {
        let targetKey = target.key
        guard persistent, !isClearing, dataStore === store else { return }
        guard isTargetContinuityEnabled(target) else { return }
        guard !isTargetRestored(target) else { return }

        // Concurrent same-target navigation waits for in-flight restore; re-enters only if the awaited attempt belonged to a superseded generation.
        while let activeGen = inFlightRestoreGenerations[targetKey] {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                restoreWaiters[targetKey, default: []].append(continuation)
            }
            guard persistent, !isClearing, dataStore === store,
                  isTargetContinuityEnabled(target), !isTargetRestored(target),
                  !isKeychainAccessBlocked,
                  observerGeneration != activeGen else {
                return
            }
        }

        let restoreGen = observerGeneration
        inFlightRestoreGenerations[targetKey] = restoreGen
        var shouldSignalDeferredSnapshot = false
        defer {
            inFlightRestoreGenerations.removeValue(forKey: targetKey)
            let waiters = restoreWaiters.removeValue(forKey: targetKey) ?? []
            for waiter in waiters {
                waiter.resume()
            }
            if shouldSignalDeferredSnapshot {
                handleCookiesChanged()
            }
        }

        guard !isClearing, isTargetContinuityEnabled(target), observerGeneration == restoreGen else { return }

        let snapshot: SnapshotData
        switch loadKeychainSnapshotResult(forHost: targetKey) {
        case .found(let loaded):
            snapshot = loaded
        case .notFoundOrStale:
            if !isKeychainAccessBlocked && isTargetContinuityEnabled(target) && observerGeneration == restoreGen {
                markTargetRestored(target)
                let hadDeferred = deferredSnapshotTargets.remove(targetKey) != nil
                if hasUnrestoredCookieChange || hadDeferred {
                    shouldSignalDeferredSnapshot = true
                }
            }
            return
        case .accessError:
            return
        }

        // Check if snapshot is expired (Keep snapshot max 7 days)
        if Date().timeIntervalSince(snapshot.createdAt) > Self.snapshotValidityDuration {
            deleteKeychainSnapshot(forHost: targetKey)
            if !isKeychainAccessBlocked && isTargetContinuityEnabled(target) && observerGeneration == restoreGen {
                markTargetRestored(target)
                let hadDeferred = deferredSnapshotTargets.remove(targetKey) != nil
                if hasUnrestoredCookieChange || hadDeferred {
                    shouldSignalDeferredSnapshot = true
                }
            }
            return
        }

        let existingCookies = await store.httpCookieStore.allCookies()
        // Clear/detach/opt-out invalidate in-flight restores; do not restore after opt-out
        guard !isClearing,
              isTargetContinuityEnabled(target),
              observerGeneration == restoreGen,
              dataStore === store else { return }

        var existingKeys = Set<String>()
        for c in existingCookies {
            let key = "\(c.name)#\(c.domain.lowercased())#\(c.path)"
            existingKeys.insert(key)
        }

        for record in snapshot.cookies {
            guard matchesTargetScope(record: record, target: target) else { continue }

            let key = "\(record.name)#\(record.domain.lowercased())#\(record.path)"
            // Never overwrite existing cookie
            if existingKeys.contains(key) {
                continue
            }

            var props: [HTTPCookiePropertyKey: Any] = [
                .name: record.name,
                .value: record.value,
                .domain: record.domain,
                .path: record.path
            ]
            if record.secure {
                props[.secure] = "TRUE"
            }
            if record.httpOnly {
                props[.init("HttpOnly")] = "TRUE"
            }
            if let exp = record.expiresDate {
                if exp <= Date() {
                    continue // expired, do not restore
                }
                props[.expires] = exp
            }
            if let sameSite = record.sameSitePolicy {
                props[.sameSitePolicy] = sameSite
            }

            guard let cookie = HTTPCookie(properties: props) else { continue }
            if Self.isPartitioned(cookie) || cookie.name.isEmpty || cookie.portList?.isEmpty == false {
                continue
            }

            // Validate reconstructed secure/httpOnly/sameSite/isSessionOnly and record domain before set
            guard cookie.isSecure == record.secure,
                  cookie.isHTTPOnly == record.httpOnly,
                  cookie.isSessionOnly == true else {
                continue
            }

            guard matchesTargetCookie(cookie, record: record, target: target) else {
                continue
            }

            // Check sameSite
            if let ss = cookie.sameSitePolicy {
                guard ss.rawValue == record.sameSitePolicy else { continue }
            } else {
                guard record.sameSitePolicy == nil else { continue }
            }

            existingKeys.insert(key)
            await store.httpCookieStore.setCookie(cookie)

            // Recheck state after await
            guard !isClearing,
                  isTargetContinuityEnabled(target),
                  observerGeneration == restoreGen,
                  dataStore === store else { return }
        }

        if isTargetContinuityEnabled(target) && observerGeneration == restoreGen {
            markTargetRestored(target)
            let hadDeferred = deferredSnapshotTargets.remove(targetKey) != nil
            if hasUnrestoredCookieChange || hadDeferred {
                shouldSignalDeferredSnapshot = true
            }
        }
    }

    // MARK: - Keychain Backup (Device-only, bounded, short-lived, never log values)

    private struct CookieRecord: Codable, Equatable {
        let name: String
        let value: String
        let domain: String
        let path: String
        let secure: Bool
        let httpOnly: Bool
        let expiresDate: Date?
        let sameSitePolicy: String?
        let hostOnly: Bool?
    }

    private struct SnapshotData: Codable {
        let host: String
        let createdAt: Date
        let cookies: [CookieRecord]
    }

    private static func makeNoUIAuthenticationContext() -> LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }

    private static func isInteractionOrAccessDenied(_ status: OSStatus) -> Bool {
        status == errSecInteractionNotAllowed ||
        status == errSecAuthFailed ||
        status == errSecInteractionRequired ||
        status == errSecNotAvailable ||
        status == errSecUserCanceled
    }

    private func publishAccessIssueOnce(isRestoreFailure: Bool = false) {
        let message = isRestoreFailure
            ? "로그인 유지 보조 저장소 상태 복구에 실패하여 이번 실행에서는 다시 요청하지 않습니다. 기존 브라우저 로그인은 유지됩니다."
            : "로그인 유지 보조 저장소에 접근하지 못해 이번 실행에서는 다시 요청하지 않습니다. 기존 브라우저 로그인은 유지됩니다."
        if loginContinuityAccessIssue == nil {
            loginContinuityAccessIssue = message
            onLoginContinuityAccessIssue?(message)
        }
    }

    private func withInteractionDisabled(_ operation: () -> OSStatus) -> OSStatus {
        var previousState = DarwinBoolean(false)
        let getStatus = SecKeychainGetUserInteractionAllowed(&previousState)
        guard getStatus == errSecSuccess else {
            isKeychainAccessBlocked = true
            publishAccessIssueOnce()
            return getStatus
        }

        let disableStatus = SecKeychainSetUserInteractionAllowed(false)
        guard disableStatus == errSecSuccess else {
            isKeychainAccessBlocked = true
            publishAccessIssueOnce()
            return disableStatus
        }

        var opStatus: OSStatus = errSecSuccess
        var restoreStatus: OSStatus = errSecSuccess
        do {
            defer {
                restoreStatus = SecKeychainSetUserInteractionAllowed(previousState.boolValue)
                if restoreStatus != errSecSuccess {
                    isKeychainAccessBlocked = true
                    publishAccessIssueOnce(isRestoreFailure: true)
                }
            }
            opStatus = operation()
        }

        if restoreStatus != errSecSuccess {
            return restoreStatus
        }
        return opStatus
    }

    private func saveKeychainSnapshot(cookies: [HTTPCookie], forHost host: String, sharedScope: SharedCookieScope? = nil) {
        guard persistent, !isClearing, !isKeychainAccessBlocked else { return }
        if let sharedScope {
            guard isSharedContinuityEnabled(for: sharedScope), host == sharedScope.storageKey else { return }
        } else {
            guard !optOutHosts.contains(host) else { return }
        }
        var records: [CookieRecord] = []
        // WebKit does not promise an order; a stable one keeps an unchanged cookie set from looking changed.
        let ordered = cookies.sorted { ($0.name, $0.domain.lowercased(), $0.path) < ($1.name, $1.domain.lowercased(), $1.path) }
        for c in ordered.prefix(Self.maxSnapshotsPerHost) {
            let sameSiteStr: String? = c.sameSitePolicy?.rawValue

            let rawDomain = c.domain.lowercased()
            let hasLeadingDot = rawDomain.hasPrefix(".")
            if let sharedScope {
                guard hasLeadingDot, rawDomain == sharedScope.parentDomain else { continue }
            }
            // Exact host-only preferred: host-only cookies do not have a leading dot.
            // Preserve leading dot bit with equality
            let isHostOnly = !hasLeadingDot
            let storedDomain: String
            if !isHostOnly && !hasLeadingDot {
                storedDomain = "." + rawDomain
            } else if isHostOnly && hasLeadingDot {
                storedDomain = String(rawDomain.drop(while: { $0 == "." }))
            } else {
                storedDomain = rawDomain
            }

            let r = CookieRecord(
                name: c.name,
                value: c.value,
                domain: storedDomain,
                path: c.path,
                secure: c.isSecure,
                httpOnly: c.isHTTPOnly,
                expiresDate: c.expiresDate,
                sameSitePolicy: sameSiteStr,
                hostOnly: isHostOnly
            )
            records.append(r)
        }
        guard !records.isEmpty else { return }

        // A valid backup with the same contents needs no write (and keeps its age).
        switch loadKeychainSnapshotResult(forHost: host) {
        case .found(let existing):
            let stored = existing.cookies.sorted { ($0.name, $0.domain, $0.path) < ($1.name, $1.domain, $1.path) }
            if stored == records {
                hostsWithoutSnapshot.remove(host)
                return
            }
        case .notFoundOrStale:
            break
        case .accessError:
            return
        }

        let snapshot = SnapshotData(host: host, createdAt: Date(), cookies: records)
        guard let encoded = try? JSONEncoder().encode(snapshot),
              encoded.count <= Self.maxSnapshotBytes else {
            // Metadata cutoff preserves encrypted backup but prevents automatic stale restore.
            if hostsWithoutSnapshot.insert(host).inserted { invalidateSnapshot(forHost: host) }
            return
        }
        hostsWithoutSnapshot.remove(host)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: host,
            kSecUseAuthenticationContext as String: Self.makeNoUIAuthenticationContext()
        ]

        let updateAttributes: [String: Any] = [
            kSecValueData as String: encoded
        ]

        // atomic SecItemUpdate then Add; don't delete old before add
        let updateStatus = withInteractionDisabled {
            SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecUseAuthenticationContext as String] = Self.makeNoUIAuthenticationContext()
            addQuery[kSecValueData as String] = encoded
            let addStatus = withInteractionDisabled {
                SecItemAdd(addQuery as CFDictionary, nil)
            }
            if addStatus != errSecSuccess {
                if isKeychainAccessBlocked || Self.isInteractionOrAccessDenied(addStatus) {
                    isKeychainAccessBlocked = true
                    publishAccessIssueOnce()
                }
                return
            }
        } else if updateStatus != errSecSuccess {
            if isKeychainAccessBlocked || Self.isInteractionOrAccessDenied(updateStatus) {
                isKeychainAccessBlocked = true
                publishAccessIssueOnce()
            }
            return
        }
    }

    private func invalidateSnapshot(forHost host: String) {
        guard persistent else { return }
        var cutoffs = HTDBrowserDefaults.standard.dictionary(forKey: Self.snapshotCutoffKey) ?? [:]
        cutoffs[host] = Date().timeIntervalSince1970
        HTDBrowserDefaults.standard.set(cutoffs, forKey: Self.snapshotCutoffKey)
    }

    private enum SnapshotLoadResult {
        case found(SnapshotData)
        case notFoundOrStale
        case accessError(OSStatus)
    }

    private func loadKeychainSnapshotResult(forHost host: String) -> SnapshotLoadResult {
        guard persistent else { return .notFoundOrStale }
        guard !isKeychainAccessBlocked else { return .accessError(errSecInteractionNotAllowed) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: host,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: Self.makeNoUIAuthenticationContext()
        ]
        var item: CFTypeRef?
        let status = withInteractionDisabled {
            SecItemCopyMatching(query as CFDictionary, &item)
        }
        if isKeychainAccessBlocked || Self.isInteractionOrAccessDenied(status) {
            isKeychainAccessBlocked = true
            publishAccessIssueOnce()
            return .accessError(status)
        }
        if status == errSecItemNotFound {
            return .notFoundOrStale
        }
        guard status == errSecSuccess else {
            return .accessError(status)
        }
        guard let data = item as? Data,
              let snapshot = try? JSONDecoder().decode(SnapshotData.self, from: data),
              snapshot.host == host else { return .notFoundOrStale }
        let globalCutoff = HTDBrowserDefaults.standard.double(forKey: Self.globalSnapshotCutoffKey)
        let hostCutoff = HTDBrowserDefaults.standard.dictionary(forKey: Self.snapshotCutoffKey)?[host] as? Double ?? 0
        let cutoff = max(globalCutoff, hostCutoff)
        return snapshot.createdAt.timeIntervalSince1970 >= cutoff ? .found(snapshot) : .notFoundOrStale
    }

    private func deleteKeychainSnapshot(forHost host: String) {
        guard persistent else { return }
        invalidateSnapshot(forHost: host)
        guard !isKeychainAccessBlocked else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: host,
            kSecUseAuthenticationContext as String: Self.makeNoUIAuthenticationContext()
        ]
        let status = withInteractionDisabled {
            SecItemDelete(query as CFDictionary)
        }
        if isKeychainAccessBlocked || Self.isInteractionOrAccessDenied(status) {
            isKeychainAccessBlocked = true
            publishAccessIssueOnce()
        }
    }

    private func deleteAllKeychainSnapshots() {
        guard persistent, !isKeychainAccessBlocked else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecUseAuthenticationContext as String: Self.makeNoUIAuthenticationContext()
        ]
        let status = withInteractionDisabled {
            SecItemDelete(query as CFDictionary)
        }
        if isKeychainAccessBlocked || Self.isInteractionOrAccessDenied(status) {
            isKeychainAccessBlocked = true
            publishAccessIssueOnce()
        }
    }

    /// The extension's default store remains the primary profile even when the first tab uses another route.
    var extensionDefaultStore: WKWebsiteDataStore { dataStore ?? makeStore() }

    private static let primaryCandidateStore = WKWebsiteDataStore(forIdentifier: storeIdentifier)
    private static let alternateCandidateStore = WKWebsiteDataStore(forIdentifier: alternateStoreIdentifier)

    /// Existing persistent stores owned by SessionManager (primary, plus alternate only if already used).
    /// Never creates new profiles or mutates opt-out state.
    public static var existingCandidateStores: [WKWebsiteDataStore] {
        var stores = [primaryCandidateStore]
        if HTDBrowserDefaults.standard.bool(forKey: alternateStoreUsedKey) {
            stores.append(alternateCandidateStore)
        }
        return stores
    }

    private func makeStore() -> WKWebsiteDataStore {
        persistent ? WKWebsiteDataStore(forIdentifier: Self.storeIdentifier) : WKWebsiteDataStore.nonPersistent()
    }

    private func makeAlternateStore() -> WKWebsiteDataStore {
        persistent ? WKWebsiteDataStore(forIdentifier: Self.alternateStoreIdentifier) : WKWebsiteDataStore.nonPersistent()
    }

    /// The alternate store holds data on disk only after a site used it; a wipe or cache clear must reach it then,
    /// but must not create it for someone who never used per-site routing.
    private var alternateStoreMayHoldData: Bool {
        alternateStore != nil || (persistent && HTDBrowserDefaults.standard.bool(forKey: Self.alternateStoreUsedKey))
    }

    /// Returns the session store, creating it (with the current connection policy applied before any WebView or
    /// navigation exists) when needed.
    func ensureStore(proxy: ProxyConfiguration?, generation: Int?) -> WKWebsiteDataStore {
        if let store = dataStore { return store }
        let store = makeStore()
        // Always explicit: a persistent store must never carry an earlier route when the connection mode is off.
        store.proxyConfigurations = proxy.map { [$0] } ?? []
        dataStore = store
        proxyGeneration = proxy == nil ? nil : generation
        isAlive = true
        setupCookieObserver(for: store)
        return store
    }

    /// Alternate-route store, created on demand with its own proxy configuration applied before any WebView exists.
    /// Always explicit (proxy or none): a persistent store must never keep an earlier route. No login-continuity
    /// snapshot is read or written for this store, so no cookie crosses between the two routes' stores.
    func ensureAlternateStore(proxy: ProxyConfiguration?, generation: Int?) -> WKWebsiteDataStore {
        if let store = alternateStore { return store }
        let store = makeAlternateStore()
        store.proxyConfigurations = proxy.map { [$0] } ?? []
        alternateStore = store
        alternateProxyGeneration = proxy == nil ? nil : generation
        if persistent { HTDBrowserDefaults.standard.set(true, forKey: Self.alternateStoreUsedKey) }
        isAlive = true
        return store
    }

    /// Drops the alternate store reference only (its data stays on disk); the caller reset the tabs that used it.
    func detachAlternateStore() {
        alternateStore = nil
        alternateProxyGeneration = nil
    }

    func detachConnectionStore() {
        if let store = activeObserverStore, let bridge = cookieObserver {
            store.httpCookieStore.remove(bridge)
        }
        cookieObserver = nil
        activeObserverStore = nil
        observerGeneration &+= 1
        if !isClearing && snapshotPasses.hasPendingWork {
            needsSnapshotOnAttach = true
        }
        snapshotPasses.cancel()
        dataStore = nil
        proxyGeneration = nil
    }

    func noteVisited(_ url: URL?) {
        guard let url = url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, let site = siteDomain(forHost: host), !visitedSites.contains(site) else { return }
        visitedSites.append(site)
    }

    /// Clears every cookie/storage item of the session and drops the store.
    func clear(completion: (() -> Void)? = nil) {
        clearPersisted(completion: completion)
    }

    /// True while the asynchronous wipe runs. The store is persistent with a fixed identifier, so no view may be
    /// created on it until the wipe finished (otherwise it could erase a login made right after).
    @Published public private(set) var isClearing = false
    private var clearWaiters: [() -> Void] = []

    /// Runs `body` once no wipe is in progress (immediately when none is).
    func whenClearFinished(_ body: @escaping () -> Void) {
        if isClearing { clearWaiters.append(body) } else { body() }
    }

    /// Removes the saved browser cookies/storage even when no browser was opened in this launch (the store is
    /// persistent). Saved Google passwords are a separate item and are not touched here.
    func clearPersisted(completion: (() -> Void)? = nil) {
        if let completion { clearWaiters.append(completion) }
        guard !isClearing else { return }
        isClearing = true
        let store = dataStore ?? makeStore()
        let otherStore: WKWebsiteDataStore? = alternateStoreMayHoldData ? (alternateStore ?? makeAlternateStore()) : nil
        needsSnapshotOnAttach = false
        detachConnectionStore()
        detachAlternateStore()
        isAlive = false
        visitedSites = []
        restoredHosts.removeAll()
        restoredSharedKeys.removeAll()
        hostsWithoutSnapshot.removeAll()
        deferredSnapshotTargets.removeAll()
        hasUnrestoredCookieChange = false
        if persistent {
            HTDBrowserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.globalSnapshotCutoffKey)
            HTDBrowserDefaults.standard.removeObject(forKey: LoginBrowserModel.mlbparkNaverChoiceKey)
        }
        deleteAllKeychainSnapshots()

        Task { @MainActor in
            // Let WebKit finish any already-issued writes before deleting its site data.
            for host in Array(inFlightRestoreGenerations.keys) where inFlightRestoreGenerations[host] != nil {
                await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
                    restoreWaiters[host, default: []].append(waiter)
                }
            }
            await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            if let otherStore {
                await otherStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
            }
            isClearing = false
            let waiters = clearWaiters
            clearWaiters = []
            waiters.forEach { $0() }
        }
    }

    /// Only WebKit's HTTP memory/disk cache types: cookies, login, localStorage/IndexedDB/service workers/Cache API
    /// and every other website data type stay untouched.
    private static let httpCacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]

    /// True while an HTTP-cache wipe runs (a second request is refused instead of queued).
    @Published public private(set) var isClearingHTTPCache = false

    enum HTTPCacheClearOutcome: Equatable {
        case cleared
        case busy               // a session wipe or another cache wipe is running
        case nothingToClear     // isolated (non-persistent) run without a store: no browser page was ever loaded
    }

    /// Removes the HTTP cache of the app's actual store (the same fixed-identifier store the browser tabs use) without
    /// detaching it, so open pages, cookies and logins are unaffected.
    func clearHTTPCache() async -> HTTPCacheClearOutcome {
        guard !isClearing, !isClearingHTTPCache else { return .busy }
        var stores: [WKWebsiteDataStore] = []
        if let live = dataStore {
            stores.append(live)
        } else if persistent {
            stores.append(makeStore())   // same identifier = same on-disk store, even when no tab has been opened this launch
        }
        if let live = alternateStore {
            stores.append(live)
        } else if persistent && alternateStoreMayHoldData {
            stores.append(makeAlternateStore())
        }
        guard !stores.isEmpty else { return .nothingToClear }
        isClearingHTTPCache = true
        defer { isClearingHTTPCache = false }
        for store in stores {
            await store.removeData(ofTypes: Self.httpCacheTypes, modifiedSince: .distantPast)
        }
        return .cleared
    }

    /// Engine payload for one job: `{"site", "userAgent", "cookies": [...]}` with only cookies inside `site`.
    /// Returns nil when the session is gone (the job must then fail clearly instead of running logged-out).
    /// `fromAlternate` picks the store of the route the site is browsed on; the other store is never consulted.
    func cookiePayload(site: String, fromAlternate: Bool = false) async -> (payload: [String: Any], accepted: Int, rejected: Int)? {
        guard let store = fromAlternate ? alternateStore : dataStore else { return nil }
        let all = await store.httpCookieStore.allCookies()
        let now = Date()
        var out: [[String: Any]] = []
        var rejected = 0
        for cookie in all {
            let rawDomain = cookie.domain.lowercased()
            let hostOnly = !rawDomain.hasPrefix(".")
            let bare = rawDomain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard bare == site || bare.hasSuffix("." + site) else { continue }   // other sites: never exported
            if let expires = cookie.expiresDate, expires <= now { continue }
            if Self.isPartitioned(cookie) || cookie.name.isEmpty || cookie.portList != nil {
                rejected += 1
                continue
            }
            var item: [String: Any] = [
                "name": cookie.name, "value": cookie.value, "domain": rawDomain, "hostOnly": hostOnly,
                "path": cookie.path.isEmpty ? "/" : cookie.path, "secure": cookie.isSecure, "httpOnly": cookie.isHTTPOnly
            ]
            if let expires = cookie.expiresDate { item["expires"] = Int(expires.timeIntervalSince1970) }
            out.append(item)
        }
        return (["site": site, "userAgent": Self.userAgent, "cookies": out], out.count, rejected)
    }

    /// Partitioned (CHIPS) cookies are keyed to a top-level site that a downloader request cannot reproduce.
    private static func isPartitioned(_ cookie: HTTPCookie) -> Bool {
        for (key, value) in cookie.properties ?? [:] where key.rawValue.lowercased().contains("partition") {
            if let s = value as? String, !s.isEmpty { return true }
            if let b = value as? Bool, b { return true }
            if let n = value as? NSNumber, n.boolValue { return true }
        }
        return false
    }
}

/// Runs `action` at once for the first signal, then at most once per `interval` while signals keep arriving.
/// The last signal is never dropped (unlike a restarting debounce, constant signals cannot starve it), and no task
/// stays alive once there is nothing left to do.
@MainActor
final class CookiePassCoalescer {
    private let interval: Duration
    private let action: @MainActor () async -> Void
    private var task: Task<Void, Never>?
    private var pending = false
    private var isExecuting = false
    private var token: UInt64 = 0

    var isIdle: Bool { task == nil }
    var hasPendingWork: Bool { pending || isExecuting }

    init(interval: Duration, action: @escaping @MainActor () async -> Void) {
        self.interval = interval
        self.action = action
    }

    func signal() {
        pending = true
        guard task == nil else { return }
        let mine = token
        task = Task { @MainActor [weak self] in
            while let self, self.token == mine, self.pending {
                self.pending = false
                self.isExecuting = true
                await self.action()
                if self.token == mine { self.isExecuting = false }
                try? await Task.sleep(for: self.interval)
            }
            if let self, self.token == mine {
                self.isExecuting = false
                self.task = nil
            }
        }
    }

    func cancel() {
        token &+= 1
        task?.cancel()
        task = nil
        pending = false
        isExecuting = false
    }
}

private final class CookieObserverBridge: NSObject, WKHTTPCookieStoreObserver {
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        super.init()
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        DispatchQueue.main.async { [weak self] in
            self?.onChange()
        }
    }
}
