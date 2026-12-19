import SwiftUI
import Combine
import WebKit
import Security
import Darwin
import AppKit
import CryptoKit
import CommonCrypto
import LocalAuthentication

/// Site-specific credential storage reusing GoogleAutofill patterns.
///
/// Security constraints:
/// - Exact committed HTTP or HTTPS origin including port (e.g. "https://example.com:443", "https://example.com", "http://example.com:8080", or "http://example.com").
/// - User credentials are saved ONLY through explicit native UI actions (never scraped or auto-saved from DOM).
/// - Secrets stored in macOS Keychain with kSecAttrAccessibleWhenUnlockedThisDeviceOnly.
/// - Keychain service: "com.hanstree.HttpsDown.site-autofill".
/// - Account key: canonical exact HTTP or HTTPS origin + "\0" + username.
/// - One narrow exception, fill-only: accounts saved for "https://example.com" are also offered on exactly
///   "https://www.example.com" (same https scheme, default port, host == "www." + saved host) and ONLY when the saved
///   host is a registrable domain in the Public Suffix List (PublicSuffixList: ICANN and PRIVATE sections), so
///   co.kr, github.io, surge.sh and every other public or shared suffix, an unknown TLD, a missing or altered list all
///   fail closed. No other subdomain, port or scheme, and not the reverse direction. Nothing is copied, merged or
///   re-keyed: the Keychain item stays under its own origin, and anything saved on the www page is stored under the
///   www origin.
/// - Non-secret account list mirrored in UserDefaults for UI and pre-fill probe, avoiding premature Keychain prompts.
/// - Deliberate user action ("지금 채우기") fills visible empty username and password fields in the main frame.
/// - Passwords stored solely in Keychain (never in UserDefaults or logs).
/// - Never logs secrets or passwords.
public enum SiteCredentialStore {
    public static let service = "com.hanstree.HttpsDown.site-autofill"
    public static let didChangeNotification = Notification.Name("SiteCredentialStoreDidChangeNotification")
    public static let didSyncNotification = Notification.Name("SiteCredentialStoreDidSyncNotification")
    private static let accountsIndexKey = "siteAutofillAccountsIndex" // [Origin: [Username]]
    private static let autoLoginIndexKey = "siteAutofillAutoLoginAccounts" // [Origin: [Username]]
    private static let syncMetadataKey = "siteAutofillSyncMetadata" // [AccountKey: LocalMutationMeta]
    private static let syncStateLock = NSRecursiveLock()
    private static var lastMutationTimestampMs: Int64 = 0
    private static var didFinishLegacyGoogleMigration = false
    private static var isMigratingLegacyGoogle = false

    private struct LegacyGoogleRecord: Codable {
        var account: String
        var password: String
    }

    /// Migrates the legacy Google-only Keychain item ("com.hanstree.HttpsDown.google-autofill" / "accounts.google.com")
    /// into the unified "https://accounts.google.com" site credential store. Preserves the original item on any
    /// conflict or failure, and removes the legacy item only after re-verifying both the index and Keychain read.
    public static func migrateLegacyGoogleCredentialIfNeeded() {
        syncStateLock.lock()
        defer { syncStateLock.unlock() }
        if didFinishLegacyGoogleMigration || isMigratingLegacyGoogle {
            return
        }
        isMigratingLegacyGoogle = true
        defer { isMigratingLegacyGoogle = false }

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.hanstree.HttpsDown.google-autofill",
            kSecAttrAccount as String: "accounts.google.com"
        ]
        var readQuery = legacyQuery
        readQuery[kSecReturnData as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne

        var out: CFTypeRef?
        let status = SecItemCopyMatching(readQuery as CFDictionary, &out)
        if status == errSecItemNotFound {
            didFinishLegacyGoogleMigration = true
            return
        }
        guard status == errSecSuccess,
              let data = out as? Data,
              let legacy = try? JSONDecoder().decode(LegacyGoogleRecord.self, from: data) else {
            return
        }

        let username = legacy.account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let password = legacy.password
        guard !username.isEmpty, !password.isEmpty else { return }

        let targetOrigin = "https://accounts.google.com"
        if let existing = read(origin: targetOrigin, username: username) {
            // Conflict: preserve both existing site credential and legacy Google credential.
            guard existing.password.utf8.elementsEqual(password.utf8) else { return }
            if !(index[targetOrigin]?.contains(username) == true) {
                var idx = index
                var userList = idx[targetOrigin] ?? []
                if !userList.contains(username) {
                    userList.append(username)
                    idx[targetOrigin] = userList
                    index = idx
                }
                recordLocalMutationLocked(origin: targetOrigin, username: username, deleted: false)
                postNotificationOnMain(didChangeNotification)
            }
        } else {
            guard save(origin: targetOrigin, username: username, password: password, replacing: false) else { return }
        }

        // Re-verify both index and Keychain read before deleting the legacy item.
        guard index[targetOrigin]?.contains(username) == true,
              let verified = read(origin: targetOrigin, username: username),
              verified.password.utf8.elementsEqual(password.utf8) else {
            return
        }

        let deleteStatus = SecItemDelete(legacyQuery as CFDictionary)
        if deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound {
            HTDBrowserDefaults.standard.removeObject(forKey: "googleAutofillAccount")
            didFinishLegacyGoogleMigration = true
        }
    }

    public struct Record: Codable {
        public var origin: String
        public var username: String
        public var password: String

        public init(origin: String, username: String, password: String) {
            self.origin = origin
            self.username = username
            self.password = password
        }
    }

    /// Exact HTTP or HTTPS origin including port normalization: scheme://host[:port]. Rejects userinfo, paths, non-HTTP(S).
    public static func canonicalOrigin(for url: URL?) -> String? {
        guard let url = url, let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard let rawScheme = comps.scheme?.lowercased(),
              (rawScheme == "https" || rawScheme == "http"),
              let host = comps.host?.lowercased(), !host.isEmpty,
              comps.user == nil, comps.password == nil else { return nil }
        let port = comps.port
        if rawScheme == "https" {
            if let p = port, p != 443 {
                return "https://\(host):\(p)"
            } else {
                return "https://\(host)"
            }
        } else {
            if let p = port, p != 80 {
                return "http://\(host):\(p)"
            } else {
                return "http://\(host)"
            }
        }
    }

    /// The same origin as page JavaScript reports it (`location.origin`, `URL.origin`): internationalized hosts in ASCII
    /// punycode (https://www.xn--bcher-kva.xn--3e0b707e), IPv6 in brackets, default port omitted. Only for comparing with
    /// values that come from the page. `canonicalOrigin` (Unicode host, as `URLComponents.host` shows it) stays the
    /// Keychain account key and index key, so items saved before this existed are still found, and none is renamed or moved.
    public static func asciiOrigin(for url: URL?) -> String? {
        guard let url, canonicalOrigin(for: url) != nil,
              let scheme = URLComponents(url: url, resolvingAgainstBaseURL: false)?.scheme?.lowercased(),
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        if host.contains(":") && !host.hasPrefix("[") { host = "[\(host)]" }
        guard host.unicodeScalars.allSatisfy({ $0.value < 0x80 }) else { return nil }
        let defaultPort = scheme == "https" ? 443 : 80
        let port = URLComponents(url: url, resolvingAgainstBaseURL: false)?.port
        if let port, port != defaultPort { return "\(scheme)://\(host):\(port)" }
        return "\(scheme)://\(host)"
    }

    /// `asciiOrigin(for:)` of a stored/canonical origin string such as "https://www.bücher.한국".
    public static func asciiOrigin(forCanonicalOrigin origin: String?) -> String? {
        guard let origin, let url = URL(string: origin), canonicalOrigin(for: url) == origin else { return nil }
        return asciiOrigin(for: url)
    }

    private static var index: [String: [String]] {
        get { HTDBrowserDefaults.standard.dictionary(forKey: accountsIndexKey) as? [String: [String]] ?? [:] }
        set { HTDBrowserDefaults.standard.set(newValue, forKey: accountsIndexKey) }
    }

    private static var autoLoginIndex: [String: [String]] {
        get { HTDBrowserDefaults.standard.dictionary(forKey: autoLoginIndexKey) as? [String: [String]] ?? [:] }
        set { HTDBrowserDefaults.standard.set(newValue, forKey: autoLoginIndexKey) }
    }

    public static func accounts(forOrigin origin: String) -> [String] {
        migrateLegacyGoogleCredentialIfNeeded()
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        return index[trimmed] ?? []
    }

    public static func savedOrigins() -> [String] {
        migrateLegacyGoogleCredentialIfNeeded()
        return Array(index.keys).sorted()
    }

    public static func accountsIndexSnapshot() -> [String: [String]] {
        migrateLegacyGoogleCredentialIfNeeded()
        return index
    }

    public static func hasSavedCredential(forOrigin origin: String) -> Bool {
        !accounts(forOrigin: origin).isEmpty
    }

    /// A saved account that may be offered on a page, with the origin its Keychain item is stored under.
    public struct OfferedAccount: Equatable {
        public let storageOrigin: String
        public let username: String
    }

    /// True only when `host` (already-lowercased host, Unicode or punycode, no trailing dot, no port) is exactly a registrable domain of
    /// the Public Suffix List: one operator's name directly under a public or shared suffix. False for suffixes themselves
    /// (co.kr, github.io, surge.sh), unknown TLDs, IP literals, and whenever the list is unavailable or fails its check.
    public static func isRegistrableApex(_ host: String, using list: PublicSuffixList? = PublicSuffixList.bundled) -> Bool {
        // `URLComponents.host` (hence canonicalOrigin) shows internationalized hosts decoded (www.bücher.한국); the list
        // is matched on the ASCII (punycode) form the browser actually connects to.
        guard let list, let ascii = PublicSuffixList.asciiHost(host),
              let registrable = list.registrableDomain(ofHost: ascii) else { return false }
        return registrable == ascii
    }

    /// Storage origin whose accounts are also offered on `pageOrigin`: only "https://www.<host>" -> "https://<host>"
    /// (https, default port on both, `<host>` a registrable domain per `isRegistrableApex`). Nil for everything else.
    public static func trustedStorageOrigin(forPageOrigin pageOrigin: String,
                                            using list: PublicSuffixList? = PublicSuffixList.bundled) -> String? {
        guard let url = URL(string: pageOrigin), canonicalOrigin(for: url) == pageOrigin,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme == "https", comps.port == nil,
              let host = comps.host, host.hasPrefix("www.") else { return nil }
        let apex = String(host.dropFirst(4))
        guard isRegistrableApex(apex, using: list) else { return nil }
        return "https://\(apex)"
    }

    /// Page origin on which accounts stored under `storageOrigin` are additionally offered (inverse of the above).
    public static func trustedPageOrigin(forStorageOrigin storageOrigin: String,
                                         using list: PublicSuffixList? = PublicSuffixList.bundled) -> String? {
        guard let url = URL(string: storageOrigin), canonicalOrigin(for: url) == storageOrigin,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.scheme == "https", comps.port == nil, let host = comps.host,
              isRegistrableApex(host, using: list) else { return nil }
        return "https://www.\(host)"
    }

    /// Accounts to offer on a page: its own first, then the trusted sibling's (an own account wins on equal username).
    public static func offeredAccounts(forPageOrigin pageOrigin: String) -> [OfferedAccount] {
        var result = accounts(forOrigin: pageOrigin).map { OfferedAccount(storageOrigin: pageOrigin, username: $0) }
        if let sibling = trustedStorageOrigin(forPageOrigin: pageOrigin) {
            for username in accounts(forOrigin: sibling) where !result.contains(where: { $0.username == username }) {
                result.append(OfferedAccount(storageOrigin: sibling, username: username))
            }
        }
        return result
    }

    public static func hasOfferedCredential(forPageOrigin pageOrigin: String) -> Bool {
        !offeredAccounts(forPageOrigin: pageOrigin).isEmpty
    }

    // MARK: - Optional Per-Site / Per-Account Auto-Login Setting (Default OFF, Non-Secret)

    public enum AutoLoginCandidate: Equatable {
        case none
        case selected(OfferedAccount)
        case ambiguous
    }

    public static func isAutoLoginEnabled(origin: String, username: String) -> Bool {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !cleanUser.isEmpty else { return false }
        guard accounts(forOrigin: trimmedOrigin).contains(cleanUser) else { return false }
        return autoLoginIndex[trimmedOrigin]?.contains(cleanUser) == true
    }

    public static func setAutoLoginEnabled(_ enabled: Bool, origin: String, username: String) {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !cleanUser.isEmpty else { return }
        var map = autoLoginIndex
        var list = map[trimmedOrigin] ?? []
        if enabled {
            guard accounts(forOrigin: trimmedOrigin).contains(cleanUser) else { return }
            if !list.contains(cleanUser) {
                list.append(cleanUser)
                map[trimmedOrigin] = list
                autoLoginIndex = map
            }
        } else {
            list.removeAll { $0 == cleanUser }
            if list.isEmpty {
                map.removeValue(forKey: trimmedOrigin)
            } else {
                map[trimmedOrigin] = list
            }
            autoLoginIndex = map
        }
    }

    /// Resolves automatic login eligibility for a page origin. Declines if zero enabled or more than one enabled.
    public static func autoLoginCandidate(forPageOrigin pageOrigin: String) -> AutoLoginCandidate {
        let offered = offeredAccounts(forPageOrigin: pageOrigin)
        let enabled = offered.filter { isAutoLoginEnabled(origin: $0.storageOrigin, username: $0.username) }
        if enabled.isEmpty { return .none }
        if enabled.count > 1 { return .ambiguous }
        return .selected(enabled[0])
    }

    public static let unipostAutoLoginOrigins = [
        "https://unipost.co.kr",
        "https://www.unipost.co.kr",
        "https://sso.unipost.co.kr",
        "https://workflow.unipost.co.kr"
    ]

    /// Inspects saved accounts across Unipost origins so Lounge cards can offer enabling auto-login only when
    /// there is a single unambiguous saved account.
    public static func unipostAutoLoginCandidate() -> (accounts: [OfferedAccount], enabled: [OfferedAccount]) {
        var all: [OfferedAccount] = []
        for origin in unipostAutoLoginOrigins {
            for user in accounts(forOrigin: origin) {
                let item = OfferedAccount(storageOrigin: origin, username: user)
                if !all.contains(item) {
                    all.append(item)
                }
            }
        }
        let enabled = all.filter { isAutoLoginEnabled(origin: $0.storageOrigin, username: $0.username) }
        return (all, enabled)
    }

    private static func keychainAccountKey(origin: String, username: String) -> String {
        "\(Data(origin.utf8).base64EncodedString()):\(Data(username.utf8).base64EncodedString())"
    }

    private static func query(origin: String, username: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: keychainAccountKey(origin: origin, username: username)
        ]
    }

    public static func read(origin: String, username: String) -> Record? {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedUser.isEmpty else { return nil }

        var q = query(origin: trimmedOrigin, username: trimmedUser)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let password = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Record(origin: trimmedOrigin, username: trimmedUser, password: password)
    }

    @discardableResult
    public static func save(origin: String, username: String, password: String, replacing: Bool) -> Bool {
        guard let url = URL(string: origin), let canonical = canonicalOrigin(for: url) else { return false }
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUsername.isEmpty, !password.isEmpty else { return false }
        guard let passwordData = password.data(using: .utf8) else { return false }

        var q = query(origin: canonical, username: cleanUsername)
        let status: OSStatus
        if replacing {
            status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: passwordData] as CFDictionary)
        } else {
            q[kSecValueData as String] = passwordData
            q[kSecAttrLabel as String] = "한툴 사이트 계정"
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { return false }

        syncStateLock.lock()
        var idx = index
        var userList = idx[canonical] ?? []
        if !userList.contains(cleanUsername) {
            userList.append(cleanUsername)
            idx[canonical] = userList
            index = idx
        }
        recordLocalMutationLocked(origin: canonical, username: cleanUsername, deleted: false)
        syncStateLock.unlock()
        postNotificationOnMain(didChangeNotification)
        return true
    }

    @discardableResult
    public static func replace(origin: String, oldUsername: String, username: String, password: String) -> Bool {
        guard let url = URL(string: origin), let canonical = canonicalOrigin(for: url) else { return false }
        let cleanOld = oldUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty, !password.isEmpty else { return false }
        guard cleanOld != cleanNew else { return false }
        guard let passwordData = password.data(using: .utf8) else { return false }

        let currentAccounts = accounts(forOrigin: canonical)
        guard currentAccounts.contains(cleanOld), !currentAccounts.contains(cleanNew) else { return false }

        let q = query(origin: canonical, username: cleanOld)
        let newKey = keychainAccountKey(origin: canonical, username: cleanNew)
        let attributesToUpdate: [String: Any] = [
            kSecAttrAccount as String: newKey,
            kSecValueData as String: passwordData
        ]

        let status = SecItemUpdate(q as CFDictionary, attributesToUpdate as CFDictionary)
        guard status == errSecSuccess else { return false }

        syncStateLock.lock()
        let wasAutoLogin = isAutoLoginEnabled(origin: canonical, username: cleanOld)
        var idx = index
        if var userList = idx[canonical] {
            if let i = userList.firstIndex(of: cleanOld) {
                userList[i] = cleanNew
            } else {
                userList.append(cleanNew)
            }
            idx[canonical] = userList
            index = idx
        }
        if wasAutoLogin {
            setAutoLoginEnabled(false, origin: canonical, username: cleanOld)
            setAutoLoginEnabled(true, origin: canonical, username: cleanNew)
        }
        recordLocalMutationLocked(origin: canonical, username: cleanOld, deleted: true)
        recordLocalMutationLocked(origin: canonical, username: cleanNew, deleted: false)
        syncStateLock.unlock()
        postNotificationOnMain(didChangeNotification)
        return true
    }

    /// Returns errSecSuccess once the item is gone (or was already absent); otherwise the SecItemDelete status, index untouched.
    @discardableResult
    public static func delete(origin: String, username: String) -> OSStatus {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedUser.isEmpty else { return errSecParam }

        let q = query(origin: trimmedOrigin, username: trimmedUser)
        var status = SecItemDelete(q as CFDictionary)

        // Items created under a different code identity are not owned by this app, so SecItemDelete
        // refuses them with errSecInvalidOwnerEdit. The legacy keychain still lets the item ref for the exact
        // service/account be deleted (no password data requested, ACL untouched).
        if status == errSecInvalidOwnerEdit {
            let account = keychainAccountKey(origin: trimmedOrigin, username: trimmedUser)
            var itemRef: SecKeychainItem?
            let findStatus = SecKeychainFindGenericPassword(
                nil,
                UInt32(service.utf8.count), service,
                UInt32(account.utf8.count), account,
                nil, nil, &itemRef
            )
            if findStatus == errSecSuccess, let itemRef {
                status = SecKeychainItemDelete(itemRef)
            }
        }

        guard status == errSecSuccess || status == errSecItemNotFound else { return status }

        syncStateLock.lock()
        let existedInIndex = (index[trimmedOrigin]?.contains(trimmedUser) == true)
        setAutoLoginEnabled(false, origin: trimmedOrigin, username: trimmedUser)

        var idx = index
        if var userList = idx[trimmedOrigin] {
            userList.removeAll { $0 == trimmedUser }
            if userList.isEmpty {
                idx.removeValue(forKey: trimmedOrigin)
            } else {
                idx[trimmedOrigin] = userList
            }
            index = idx
        }
        if status == errSecSuccess || existedInIndex {
            recordLocalMutationLocked(origin: trimmedOrigin, username: trimmedUser, deleted: true)
        }
        syncStateLock.unlock()
        if status == errSecSuccess || existedInIndex {
            postNotificationOnMain(didChangeNotification)
        }
        return errSecSuccess
    }

    // MARK: - Sync Support (Indexed Entries Only; No Secrets Stored in UserDefaults)

    struct LocalMutationMeta: Codable, Equatable, Sendable {
        var origin: String
        var username: String
        var updatedAtMs: Int64
        var deleted: Bool
        var revisionId: String
    }

    struct IndexedEntry: Sendable {
        let accountKey: String
        let origin: String
        let username: String
    }

    private static var syncMetadata: [String: Data] {
        get { HTDBrowserDefaults.standard.dictionary(forKey: syncMetadataKey) as? [String: Data] ?? [:] }
        set { HTDBrowserDefaults.standard.set(newValue, forKey: syncMetadataKey) }
    }

    static func accountKey(origin: String, username: String) -> String {
        keychainAccountKey(origin: origin, username: username)
    }

    private static func nextTimestampMsLocked() -> Int64 {
        let wall = Int64(Date().timeIntervalSince1970 * 1000)
        let next = max(wall, lastMutationTimestampMs + 1)
        lastMutationTimestampMs = next
        return next
    }

    private static func recordLocalMutationLocked(
        origin: String,
        username: String,
        deleted: Bool,
        updatedAtMs: Int64? = nil,
        revisionId: String? = nil
    ) {
        let ts = updatedAtMs ?? nextTimestampMsLocked()
        if ts > lastMutationTimestampMs {
            lastMutationTimestampMs = ts
        }
        let meta = LocalMutationMeta(
            origin: origin,
            username: username,
            updatedAtMs: ts,
            deleted: deleted,
            revisionId: revisionId ?? UUID().uuidString
        )
        guard let encoded = try? JSONEncoder().encode(meta) else { return }
        var map = syncMetadata
        map[keychainAccountKey(origin: origin, username: username)] = encoded
        syncMetadata = map
    }

    private static func postNotificationOnMain(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
    }

    static func postDidSyncNotification() {
        postNotificationOnMain(didSyncNotification)
    }

    static func localMutationSnapshot() -> [String: LocalMutationMeta] {
        syncStateLock.lock()
        let raw = syncMetadata
        syncStateLock.unlock()

        let decoder = JSONDecoder()
        var decoded: [String: LocalMutationMeta] = [:]
        for (key, data) in raw {
            if let meta = try? decoder.decode(LocalMutationMeta.self, from: data) {
                decoded[key] = meta
            }
        }
        return decoded
    }

    static func indexedEntriesSnapshot() -> [IndexedEntry] {
        migrateLegacyGoogleCredentialIfNeeded()
        syncStateLock.lock()
        let currentIndex = index
        syncStateLock.unlock()

        var entries: [IndexedEntry] = []
        for origin in currentIndex.keys.sorted() {
            for username in currentIndex[origin] ?? [] {
                entries.append(IndexedEntry(
                    accountKey: keychainAccountKey(origin: origin, username: username),
                    origin: origin,
                    username: username
                ))
            }
        }
        return entries
    }

    /// Reads only non-secret Keychain attributes (`kSecReturnAttributes`) for an indexed entry.
    static func localItemModificationTimestampMs(origin: String, username: String) -> Int64? {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedUser.isEmpty else { return nil }

        var q = query(origin: trimmedOrigin, username: trimmedUser)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let attrs = out as? [String: Any] else { return nil }
        if let mod = attrs[kSecAttrModificationDate as String] as? Date {
            return Int64(mod.timeIntervalSince1970 * 1000)
        }
        if let created = attrs[kSecAttrCreationDate as String] as? Date {
            return Int64(created.timeIntervalSince1970 * 1000)
        }
        return 0
    }

    /// Applies a credential pulled from encrypted shared-folder sync into local Keychain without enabling auto-login or re-triggering local change notifications.
    static func upsertLocalFromSync(
        origin: String,
        username: String,
        password: String,
        updatedAtMs: Int64,
        revisionId: String
    ) -> Bool {
        guard origin.utf8.count <= 2048,
              let url = URL(string: origin),
              let canonical = canonicalOrigin(for: url),
              canonical == origin else { return false }
        let cleanUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUsername.isEmpty, cleanUsername.utf8.count <= 512,
              !password.isEmpty,
              let passwordData = password.data(using: .utf8),
              passwordData.count <= 4096 else { return false }

        var q = query(origin: canonical, username: cleanUsername)
        var status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: passwordData] as CFDictionary)
        if status == errSecItemNotFound {
            q[kSecValueData as String] = passwordData
            q[kSecAttrLabel as String] = "한툴 사이트 계정"
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { return false }

        syncStateLock.lock()
        var idx = index
        var userList = idx[canonical] ?? []
        let existedInIndex = userList.contains(cleanUsername)
        if !existedInIndex {
            userList.append(cleanUsername)
            idx[canonical] = userList
            index = idx
            // Imported entries must never inherit stale or unsafe auto-login flags.
            setAutoLoginEnabled(false, origin: canonical, username: cleanUsername)
        }
        recordLocalMutationLocked(
            origin: canonical,
            username: cleanUsername,
            deleted: false,
            updatedAtMs: updatedAtMs,
            revisionId: revisionId
        )
        syncStateLock.unlock()
        return true
    }

    /// Applies a deletion synced from encrypted shared-folder sync into local Keychain without re-triggering local change notifications.
    static func deleteLocalFromSync(
        origin: String,
        username: String,
        updatedAtMs: Int64,
        revisionId: String
    ) -> OSStatus {
        let trimmedOrigin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOrigin.isEmpty, !trimmedUser.isEmpty else { return errSecParam }

        let q = query(origin: trimmedOrigin, username: trimmedUser)
        var status = SecItemDelete(q as CFDictionary)
        if status == errSecInvalidOwnerEdit {
            let account = keychainAccountKey(origin: trimmedOrigin, username: trimmedUser)
            var itemRef: SecKeychainItem?
            let findStatus = SecKeychainFindGenericPassword(
                nil,
                UInt32(service.utf8.count), service,
                UInt32(account.utf8.count), account,
                nil, nil, &itemRef
            )
            if findStatus == errSecSuccess, let itemRef {
                status = SecKeychainItemDelete(itemRef)
            }
        }
        guard status == errSecSuccess || status == errSecItemNotFound else { return status }

        syncStateLock.lock()
        setAutoLoginEnabled(false, origin: trimmedOrigin, username: trimmedUser)
        var idx = index
        if var userList = idx[trimmedOrigin] {
            userList.removeAll { $0 == trimmedUser }
            if userList.isEmpty {
                idx.removeValue(forKey: trimmedOrigin)
            } else {
                idx[trimmedOrigin] = userList
            }
            index = idx
        }
        recordLocalMutationLocked(
            origin: trimmedOrigin,
            username: trimmedUser,
            deleted: true,
            updatedAtMs: updatedAtMs,
            revisionId: revisionId
        )
        syncStateLock.unlock()
        return errSecSuccess
    }

    // MARK: - Whale browser CSV import

    /// Returns whether an existing Keychain item is present without reading its secret value.
    private static func keychainItemExists(origin: String, username: String) -> Bool {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty else { return false }
        var q = query(origin: origin, username: cleanUser)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    private static func currentAccountsSnapshot() -> [String: [String]] {
        syncStateLock.lock()
        defer { syncStateLock.unlock() }
        return index
    }

    /// Splits CSV text into rows of fields. Handles quoted commas, escaped quotes (`""`), and
    /// newlines inside quoted fields; a leading UTF-8 BOM is removed before parsing.
    private static func parseWhaleCSVRows(_ text: String) -> [[String]] {
        var source = text
        if source.hasPrefix("\u{FEFF}") {
            source.removeFirst()
        }
        let characters = Array(source)
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var fieldHasContent = false
        var fieldWasQuoted = false
        var inQuotes = false
        var index = 0

        while index < characters.count {
            let character = characters[index]
            if inQuotes {
                if character == "\"" {
                    if index + 1 < characters.count, characters[index + 1] == "\"" {
                        field.append("\"")
                        fieldHasContent = true
                        index += 2
                    } else {
                        inQuotes = false
                        fieldWasQuoted = true
                        index += 1
                    }
                } else {
                    field.append(character)
                    fieldHasContent = true
                    index += 1
                }
                continue
            }

            if character == "\"" {
                // A quote starts a quoted field only at the beginning of a field. A stray quote
                // elsewhere is kept literally rather than discarding the rest of the field.
                if fieldHasContent {
                    field.append(character)
                    index += 1
                } else {
                    inQuotes = true
                    fieldWasQuoted = true
                    index += 1
                }
            } else if character == "," {
                row.append(field)
                field = ""
                fieldHasContent = false
                fieldWasQuoted = false
                index += 1
            } else if character.isNewline {
                row.append(field)
                field = ""
                fieldHasContent = false
                fieldWasQuoted = false
                rows.append(row)
                row = []
                index += 1
            } else {
                field.append(character)
                fieldHasContent = true
                index += 1
            }
        }

        if fieldHasContent || fieldWasQuoted || !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    private static func canonicalWhaleHeader(_ raw: String) -> String? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            .lowercased()
        switch normalized {
        case "name", "site", "site name", "sitename", "title", "이름", "사이트", "사이트 이름", "제목":
            return "name"
        case "url", "site url", "siteurl", "website", "origin", "login url", "address", "주소", "사이트 주소", "웹 주소", "웹사이트", "홈페이지":
            return "url"
        case "username", "user name", "user", "login", "account", "id", "email", "아이디", "사용자 이름", "사용자이름", "사용자명", "계정", "이메일":
            return "username"
        case "password", "passwd", "pass", "pw", "비밀번호", "암호":
            return "password"
        case "note", "notes", "memo", "comment", "comments", "비고", "메모":
            return "note"
        default:
            return nil
        }
    }

    /// Parses a browser export CSV without reading or writing local Keychain items.
    public static func parseWhaleCSV(_ text: String) -> WhaleCSVParseResult {
        let detailed = parseWhaleCSVDetailed(text)
        guard detailed.headerFound else {
            return WhaleCSVParseResult(accounts: [], invalidRowCount: 0, dataRowCount: 0)
        }
        return WhaleCSVParseResult(
            accounts: detailed.accounts,
            invalidRowCount: detailed.failures.count,
            dataRowCount: detailed.dataRowCount
        )
    }

    public static func parseWhaleCSV(_ data: Data) -> WhaleCSVParseResult {
        guard let text = String(data: data, encoding: .utf8) else {
            return WhaleCSVParseResult(accounts: [], invalidRowCount: 0, dataRowCount: 0)
        }
        return parseWhaleCSV(text)
    }

    /// Read-only preview used to explain what an import will add, exclude, or reject before it
    /// touches the Keychain. Existing accounts are never overwritten by a CSV import.
    public static func previewWhaleCSV(_ text: String) -> WhaleCSVImportPreview {
        let parsed = parseWhaleCSV(text)
        let currentAccounts = currentAccountsSnapshot()
        var seen = Set<String>()
        var newAccounts: [WhaleCSVAccount] = []
        var duplicateExistingCount = 0
        var duplicateInFileCount = 0

        for account in parsed.accounts {
            let key = accountKey(origin: account.origin, username: account.username)
            guard seen.insert(key).inserted else {
                duplicateInFileCount += 1
                continue
            }
            if (currentAccounts[account.origin] ?? []).contains(account.username) {
                duplicateExistingCount += 1
                continue
            }
            newAccounts.append(account)
        }
        return WhaleCSVImportPreview(
            totalRowCount: parsed.dataRowCount,
            uniqueAccountCount: seen.count,
            duplicateExistingCount: duplicateExistingCount,
            duplicateInFileCount: duplicateInFileCount,
            invalidRowCount: parsed.invalidRowCount,
            newAccounts: newAccounts
        )
    }

    public static func previewWhaleCSV(_ data: Data) -> WhaleCSVImportPreview {
        guard let text = String(data: data, encoding: .utf8) else {
            return WhaleCSVImportPreview(
                totalRowCount: 0,
                uniqueAccountCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                invalidRowCount: 0,
                newAccounts: []
            )
        }
        return previewWhaleCSV(text)
    }

    /// Imports unique CSV accounts through the existing secure save path. Existing accounts are
    /// skipped (never overwritten); duplicate rows inside the CSV are skipped after the first.
    @discardableResult
    public static func importWhaleCSV(_ text: String) -> WhaleCSVImportSummary {
        let parsed = parseWhaleCSV(text)
        var currentAccounts = currentAccountsSnapshot()
        var seen = Set<String>()
        var successCount = 0
        var duplicateExistingCount = 0
        var duplicateInFileCount = 0
        var storageFailureCount = 0

        for account in parsed.accounts {
            let key = accountKey(origin: account.origin, username: account.username)
            guard seen.insert(key).inserted else {
                duplicateInFileCount += 1
                continue
            }
            if (currentAccounts[account.origin] ?? []).contains(account.username) {
                duplicateExistingCount += 1
                continue
            }
            if save(origin: account.origin, username: account.username, password: account.password, replacing: false) {
                successCount += 1
                currentAccounts[account.origin, default: []].append(account.username)
            } else if keychainItemExists(origin: account.origin, username: account.username) {
                // The index was stale but the Keychain item already existed; do not overwrite it.
                duplicateExistingCount += 1
            } else {
                storageFailureCount += 1
            }
        }

        return WhaleCSVImportSummary(
            totalRowCount: parsed.dataRowCount,
            successCount: successCount,
            duplicateExistingCount: duplicateExistingCount,
            duplicateInFileCount: duplicateInFileCount,
            invalidRowCount: parsed.invalidRowCount,
            storageFailureCount: storageFailureCount
        )
    }

    @discardableResult
    public static func importWhaleCSV(_ data: Data) -> WhaleCSVImportSummary {
        guard let text = String(data: data, encoding: .utf8) else {
            return WhaleCSVImportSummary(
                totalRowCount: 0,
                successCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                invalidRowCount: 0,
                storageFailureCount: 0
            )
        }
        return importWhaleCSV(text)
    }

    /// Read-only CSV inspection without touching Keychain or UserDefaults.
    public static func inspectWhaleCSV(_ data: Data) -> WhaleCSVReport {
        guard let text = String(data: data, encoding: .utf8) else {
            return WhaleCSVReport(
                isReadOnlyInspection: true,
                totalRowCount: 0,
                successOrNewCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                failures: [WhaleCSVFailureItem(rowNumber: 0, category: .invalidEncoding)]
            )
        }
        return inspectWhaleCSV(text)
    }

    /// Read-only CSV inspection without touching Keychain or UserDefaults.
    public static func inspectWhaleCSV(_ text: String) -> WhaleCSVReport {
        let detailed = parseWhaleCSVDetailed(text)
        guard detailed.headerFound else {
            var failures = detailed.failures
            if failures.isEmpty {
                failures.append(WhaleCSVFailureItem(rowNumber: 0, category: .missingHeader))
            }
            return WhaleCSVReport(
                isReadOnlyInspection: true,
                totalRowCount: 0,
                successOrNewCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                failures: failures
            )
        }

        let currentAccounts = currentAccountsSnapshot()
        var seen = Set<String>()
        var newCount = 0
        var duplicateExistingCount = 0
        var duplicateInFileCount = 0

        for account in detailed.accounts {
            let key = accountKey(origin: account.origin, username: account.username)
            guard seen.insert(key).inserted else {
                duplicateInFileCount += 1
                continue
            }
            if (currentAccounts[account.origin] ?? []).contains(account.username) {
                duplicateExistingCount += 1
                continue
            }
            newCount += 1
        }

        return WhaleCSVReport(
            isReadOnlyInspection: true,
            totalRowCount: detailed.dataRowCount,
            successOrNewCount: newCount,
            duplicateExistingCount: duplicateExistingCount,
            duplicateInFileCount: duplicateInFileCount,
            failures: detailed.failures
        )
    }

    /// Imports unique CSV accounts and returns both the summary and a non-sensitive failure report.
    @discardableResult
    public static func importWhaleCSVWithReport(_ data: Data) -> (summary: WhaleCSVImportSummary, report: WhaleCSVReport) {
        guard let text = String(data: data, encoding: .utf8) else {
            let summary = WhaleCSVImportSummary(
                totalRowCount: 0,
                successCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                invalidRowCount: 0,
                storageFailureCount: 0
            )
            let report = WhaleCSVReport(
                isReadOnlyInspection: false,
                totalRowCount: 0,
                successOrNewCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                failures: [WhaleCSVFailureItem(rowNumber: 0, category: .invalidEncoding)]
            )
            return (summary, report)
        }

        let detailed = parseWhaleCSVDetailed(text)
        guard detailed.headerFound else {
            var failures = detailed.failures
            if failures.isEmpty {
                failures.append(WhaleCSVFailureItem(rowNumber: 0, category: .missingHeader))
            }
            let summary = WhaleCSVImportSummary(
                totalRowCount: 0,
                successCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                invalidRowCount: failures.count,
                storageFailureCount: 0
            )
            let report = WhaleCSVReport(
                isReadOnlyInspection: false,
                totalRowCount: 0,
                successOrNewCount: 0,
                duplicateExistingCount: 0,
                duplicateInFileCount: 0,
                failures: failures
            )
            return (summary, report)
        }

        var currentAccounts = currentAccountsSnapshot()
        var seen = Set<String>()
        var successCount = 0
        var duplicateExistingCount = 0
        var duplicateInFileCount = 0
        var storageFailureCount = 0
        var failures = detailed.failures

        for entry in detailed.numberedAccounts {
            let account = entry.account
            let key = accountKey(origin: account.origin, username: account.username)
            guard seen.insert(key).inserted else {
                duplicateInFileCount += 1
                continue
            }
            if (currentAccounts[account.origin] ?? []).contains(account.username) {
                duplicateExistingCount += 1
                continue
            }
            if save(origin: account.origin, username: account.username, password: account.password, replacing: false) {
                successCount += 1
                currentAccounts[account.origin, default: []].append(account.username)
            } else if keychainItemExists(origin: account.origin, username: account.username) {
                duplicateExistingCount += 1
            } else {
                storageFailureCount += 1
                failures.append(WhaleCSVFailureItem(rowNumber: entry.rowNumber, category: .keychainSaveFailed))
            }
        }

        let summary = WhaleCSVImportSummary(
            totalRowCount: detailed.dataRowCount,
            successCount: successCount,
            duplicateExistingCount: duplicateExistingCount,
            duplicateInFileCount: duplicateInFileCount,
            invalidRowCount: detailed.failures.count,
            storageFailureCount: storageFailureCount
        )
        let report = WhaleCSVReport(
            isReadOnlyInspection: false,
            totalRowCount: detailed.dataRowCount,
            successOrNewCount: successCount,
            duplicateExistingCount: duplicateExistingCount,
            duplicateInFileCount: duplicateInFileCount,
            failures: failures.sorted { $0.rowNumber < $1.rowNumber }
        )
        return (summary, report)
    }

    private struct DetailedCSVParseResult {
        var headerFound: Bool
        var dataRowCount: Int
        var accounts: [WhaleCSVAccount]
        var numberedAccounts: [(rowNumber: Int, account: WhaleCSVAccount)]
        var failures: [WhaleCSVFailureItem]
    }

    private static func parseWhaleCSVDetailed(_ text: String) -> DetailedCSVParseResult {
        var rows = parseWhaleCSVRows(text)
        if let firstCell = rows.first?.first, firstCell.hasPrefix("\u{FEFF}") {
            rows[0][0] = String(firstCell.dropFirst())
        }

        // Check for unclosed quotes in raw text as a CSV syntax indicator.
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i] == "\"" {
                if inQuotes, i + 1 < chars.count, chars[i + 1] == "\"" {
                    i += 2
                    continue
                }
                inQuotes.toggle()
            }
            i += 1
        }
        var syntaxFailures: [WhaleCSVFailureItem] = []
        if inQuotes {
            syntaxFailures.append(WhaleCSVFailureItem(rowNumber: rows.count, category: .malformedCSV))
        }

        var columns: [String: Int] = [:]
        var headerRowIndex = -1
        for rowIndex in 0..<min(rows.count, 16) {
            var candidate: [String: Int] = [:]
            var hasDuplicateRequiredHeader = false
            for (fieldIndex, cell) in rows[rowIndex].enumerated() {
                guard let header = canonicalWhaleHeader(cell) else { continue }
                if candidate[header] != nil {
                    if header == "url" || header == "username" || header == "password" {
                        hasDuplicateRequiredHeader = true
                        break
                    }
                    continue
                }
                candidate[header] = fieldIndex
            }
            if !hasDuplicateRequiredHeader,
               candidate["url"] != nil,
               candidate["username"] != nil,
               candidate["password"] != nil {
                columns = candidate
                headerRowIndex = rowIndex
                break
            }
        }
        guard headerRowIndex >= 0 else {
            return DetailedCSVParseResult(
                headerFound: false,
                dataRowCount: 0,
                accounts: [],
                numberedAccounts: [],
                failures: syntaxFailures + [WhaleCSVFailureItem(rowNumber: 0, category: .missingHeader)]
            )
        }

        let firstDataRow = max(0, headerRowIndex + 1)
        let requiredMaxCol = max(columns["url"] ?? 0, max(columns["username"] ?? 0, columns["password"] ?? 0))
        var accounts: [WhaleCSVAccount] = []
        var numberedAccounts: [(rowNumber: Int, account: WhaleCSVAccount)] = []
        var failures: [WhaleCSVFailureItem] = syntaxFailures
        var dataRowCount = 0

        for rowIndex in firstDataRow..<rows.count {
            let row = rows[rowIndex]
            guard row.contains(where: { !$0.isEmpty }) else { continue }
            dataRowCount += 1
            let csvRowNumber = rowIndex + 1

            if row.count <= requiredMaxCol {
                failures.append(WhaleCSVFailureItem(rowNumber: csvRowNumber, category: .insufficientColumns))
                continue
            }

            func field(_ key: String) -> String {
                guard let column = columns[key], column < row.count else { return "" }
                return row[column]
            }

            let rawURL = field("url").trimmingCharacters(in: .whitespacesAndNewlines)
            let username = field("username").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = field("password")

            if rawURL.isEmpty {
                failures.append(WhaleCSVFailureItem(rowNumber: csvRowNumber, category: .missingURL))
                continue
            }
            guard let url = URL(string: rawURL), let origin = canonicalOrigin(for: url) else {
                failures.append(WhaleCSVFailureItem(rowNumber: csvRowNumber, category: .unsupportedURL))
                continue
            }
            if username.isEmpty {
                failures.append(WhaleCSVFailureItem(rowNumber: csvRowNumber, category: .missingUsername))
                continue
            }
            if password.isEmpty {
                failures.append(WhaleCSVFailureItem(rowNumber: csvRowNumber, category: .missingPassword))
                continue
            }

            let acct = WhaleCSVAccount(
                name: field("name"),
                origin: origin,
                username: username,
                password: password,
                note: field("note")
            )
            accounts.append(acct)
            numberedAccounts.append((rowNumber: csvRowNumber, account: acct))
        }

        return DetailedCSVParseResult(
            headerFound: true,
            dataRowCount: dataRowCount,
            accounts: accounts,
            numberedAccounts: numberedAccounts,
            failures: failures
        )
    }
}

/// A single account parsed from a Whale browser export CSV.
public struct WhaleCSVAccount: Codable, Equatable, Sendable {
    public var name: String
    public var origin: String
    public var username: String
    /// Plaintext secret. It stays in memory only for the import flow and must never be logged.
    public var password: String
    public var note: String

    public init(name: String, origin: String, username: String, password: String, note: String) {
        self.name = name
        self.origin = origin
        self.username = username
        self.password = password
        self.note = note
    }
}

/// Non-destructive parse result for a Whale browser export CSV.
public struct WhaleCSVParseResult: Equatable, Sendable {
    public var accounts: [WhaleCSVAccount]
    public var invalidRowCount: Int
    public var dataRowCount: Int

    public init(accounts: [WhaleCSVAccount], invalidRowCount: Int, dataRowCount: Int) {
        self.accounts = accounts
        self.invalidRowCount = invalidRowCount
        self.dataRowCount = dataRowCount
    }
}

/// Read-only description of what a CSV import would do.
public struct WhaleCSVImportPreview: Equatable, Sendable {
    public var totalRowCount: Int
    public var uniqueAccountCount: Int
    public var duplicateExistingCount: Int
    public var duplicateInFileCount: Int
    public var invalidRowCount: Int
    /// Accounts that are not already stored locally; these are the rows an import would add.
    public var newAccounts: [WhaleCSVAccount]

    public init(
        totalRowCount: Int,
        uniqueAccountCount: Int,
        duplicateExistingCount: Int,
        duplicateInFileCount: Int,
        invalidRowCount: Int,
        newAccounts: [WhaleCSVAccount]
    ) {
        self.totalRowCount = totalRowCount
        self.uniqueAccountCount = uniqueAccountCount
        self.duplicateExistingCount = duplicateExistingCount
        self.duplicateInFileCount = duplicateInFileCount
        self.invalidRowCount = invalidRowCount
        self.newAccounts = newAccounts
    }

    public var newAccountCount: Int { newAccounts.count }
    public var excludedCount: Int { duplicateExistingCount + duplicateInFileCount }
    public var skippedCount: Int { excludedCount }
    public var failedCount: Int { invalidRowCount }
}

/// Counts produced by a completed CSV import.
public struct WhaleCSVImportSummary: Equatable, Sendable {
    public var totalRowCount: Int
    public var successCount: Int
    public var duplicateExistingCount: Int
    public var duplicateInFileCount: Int
    public var invalidRowCount: Int
    public var storageFailureCount: Int

    public init(
        totalRowCount: Int,
        successCount: Int,
        duplicateExistingCount: Int,
        duplicateInFileCount: Int,
        invalidRowCount: Int,
        storageFailureCount: Int
    ) {
        self.totalRowCount = totalRowCount
        self.successCount = successCount
        self.duplicateExistingCount = duplicateExistingCount
        self.duplicateInFileCount = duplicateInFileCount
        self.invalidRowCount = invalidRowCount
        self.storageFailureCount = storageFailureCount
    }

    public var excludedCount: Int { duplicateExistingCount + duplicateInFileCount }
    public var skippedCount: Int { excludedCount }
    public var failedCount: Int { invalidRowCount + storageFailureCount }
}

/// Non-sensitive CSV failure categories (never stores URLs, usernames, passwords, or raw rows).
public enum WhaleCSVFailureCategory: String, CaseIterable, Identifiable, Sendable {
    case missingURL
    case unsupportedURL
    case missingUsername
    case missingPassword
    case insufficientColumns
    case malformedCSV
    case missingHeader
    case invalidEncoding
    case keychainSaveFailed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .missingURL: return "주소 누락"
        case .unsupportedURL: return "지원하지 않는 주소 형식"
        case .missingUsername: return "아이디 없음"
        case .missingPassword: return "비밀번호 없음"
        case .insufficientColumns: return "열 개수 부족"
        case .malformedCSV: return "CSV 구문 오류"
        case .missingHeader: return "필수 헤더 없음"
        case .invalidEncoding: return "파일 인코딩 오류"
        case .keychainSaveFailed: return "키체인 저장 실패"
        }
    }

    public var resolution: String {
        switch self {
        case .missingURL:
            return "해당 행의 url 열에 https:// 또는 http://로 시작하는 사이트 주소를 입력하세요."
        case .unsupportedURL:
            return "http:// 또는 https:// 웹 주소만 지원됩니다. 앱 전용 주소(android:// 등)나 잘못된 주소를 확인하세요."
        case .missingUsername:
            return "해당 행의 username(아이디) 열이 비어 있습니다. 아이디를 입력하거나 불필요한 행이면 제외하세요."
        case .missingPassword:
            return "해당 행의 password(비밀번호) 열이 비어 있습니다. 비밀번호가 없는 행은 저장되지 않습니다."
        case .insufficientColumns:
            return "해당 행의 쉼표(,)로 구분된 열 개수가 헤더보다 적습니다. CSV 형식을 확인하세요."
        case .malformedCSV:
            return "닫히지 않은 따옴표(\") 등 CSV 구문 오류가 있습니다. 텍스트 편집기나 스프레드시트에서 다시 저장하세요."
        case .missingHeader:
            return "상단 16행 안에서 사이트 주소(url/URL), 아이디(username/Username), 비밀번호(password/Password) 필수 헤더를 찾지 못했습니다. 브라우저에서 내보낸 CSV인지 확인하세요."
        case .invalidEncoding:
            return "UTF-8로 읽을 수 없는 파일입니다. CSV 파일을 UTF-8 인코딩으로 다시 저장해 주세요."
        case .keychainSaveFailed:
            return "macOS 키체인에 저장하지 못했습니다. 키체인 잠금 상태를 확인한 뒤 다시 시도하세요."
        }
    }
}

public struct WhaleCSVFailureItem: Equatable, Identifiable, Sendable {
    public var rowNumber: Int
    public var category: WhaleCSVFailureCategory

    public var id: String { "\(rowNumber)-\(category.rawValue)" }

    public init(rowNumber: Int, category: WhaleCSVFailureCategory) {
        self.rowNumber = rowNumber
        self.category = category
    }
}

public struct WhaleCSVReport: Equatable, Sendable {
    public var isReadOnlyInspection: Bool
    public var totalRowCount: Int
    public var successOrNewCount: Int
    public var duplicateExistingCount: Int
    public var duplicateInFileCount: Int
    public var failures: [WhaleCSVFailureItem]

    public init(
        isReadOnlyInspection: Bool,
        totalRowCount: Int,
        successOrNewCount: Int,
        duplicateExistingCount: Int,
        duplicateInFileCount: Int,
        failures: [WhaleCSVFailureItem]
    ) {
        self.isReadOnlyInspection = isReadOnlyInspection
        self.totalRowCount = totalRowCount
        self.successOrNewCount = successOrNewCount
        self.duplicateExistingCount = duplicateExistingCount
        self.duplicateInFileCount = duplicateInFileCount
        self.failures = failures
    }

    public var failuresByCategory: [(category: WhaleCSVFailureCategory, rowNumbers: [Int])] {
        var grouped: [WhaleCSVFailureCategory: [Int]] = [:]
        for item in failures {
            grouped[item.category, default: []].append(item.rowNumber)
        }
        return WhaleCSVFailureCategory.allCases.compactMap { cat in
            guard let rows = grouped[cat], !rows.isEmpty else { return nil }
            return (category: cat, rowNumbers: rows.sorted())
        }
    }
}

/// Helper that handles filling site credentials safely into visible main-frame inputs.
@MainActor
public final class SiteAutofill {
    private static let world = WKContentWorld.world(name: "HttpsDownSiteFill")

    public enum AutoLoginOutcome: Equatable {
        case filled
        case submitted
        case noForm
        case challengeOrMFA
        case ambiguous
        case notRetained
        case validationFailed
        case staleOrBlocked(String)
        case keychainMissing
        case failed
    }

    public enum FormProbeOutcome: Equatable {
        case ready
        case noForm
        case challengeOrMFA
        case ambiguous
        case failed
    }

    public struct PageState: Equatable {
        public let hasPasswordForm: Bool
        public let hasChallengeOrMFA: Bool
    }

    private static let sharedHelpersJS = """
    function nextFrame() {
        return new Promise(function(resolve) {
            setTimeout(resolve, 200);
            requestAnimationFrame(function() { setTimeout(resolve, 0); });
        });
    }
    function setNativeValue(el, v) {
        var desc = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
        if (desc && desc.set) {
            desc.set.call(el, v);
        } else {
            el.value = v;
        }
    }
    function queryAllDeep(selector) {
        var results = [];
        function search(root) {
            if (!root) return;
            var found = root.querySelectorAll(selector);
            for (var i = 0; i < found.length; i++) {
                if (results.indexOf(found[i]) === -1) {
                    results.push(found[i]);
                }
            }
            var allEls = root.querySelectorAll('*');
            for (var j = 0; j < allEls.length; j++) {
                var el = allEls[j];
                if (el.shadowRoot) {
                    search(el.shadowRoot);
                }
            }
        }
        search(document);
        return results;
    }
    function isCandidateInput(el) {
        if (!el || el.disabled || el.readOnly) return false;
        var st = getComputedStyle(el);
        if (st.visibility === 'hidden' || st.display === 'none') return false;
        var r = el.getBoundingClientRect();
        if (r.width < 2 || r.height < 2) return false;
        return true;
    }
    function isVisibleElement(el) {
        if (!el) return false;
        var st = getComputedStyle(el);
        if (st.visibility === 'hidden' || st.display === 'none' || st.opacity === '0') return false;
        var r = el.getBoundingClientRect();
        return r.width >= 2 && r.height >= 2;
    }
    function hasChallengeOrMFA() {
        var pathAndQuery = (location.pathname || '') + ' ' + (location.search || '') + ' ' + (location.hash || '');
        if (/(?:^|[\\/_\\-?&=#])(mfa|2fa|two[-_]?factor|otp|totp|captcha|turnstile|recaptcha|hcaptcha|challenge|verify[-_]?device)(?:$|[\\/_\\-?&=])/i.test(pathAndQuery)) {
            return true;
        }
        var inputs = queryAllDeep('input');
        for (var i = 0; i < inputs.length; i++) {
            var inp = inputs[i];
            if (!isCandidateInput(inp)) continue;
            var t = (inp.getAttribute('type') || inp.type || 'text').toLowerCase();
            if (t === 'hidden' || t === 'submit' || t === 'button' || t === 'reset' || t === 'checkbox' || t === 'radio') continue;
            var ac = (inp.getAttribute('autocomplete') || '').toLowerCase();
            if (ac.split(/\\s+/).indexOf('one-time-code') !== -1) return true;
            var meta = [inp.name || '', inp.id || '', inp.getAttribute('placeholder') || '', inp.getAttribute('aria-label') || ''].join(' ').toLowerCase();
            if (/(?:^|[^a-z])(otp|totp|mfa|2fa|captcha)(?:$|[^a-z])|auth.?code|verif.*code|보안문자|자동입력|인증번호|인증코드|확인코드/i.test(meta)) {
                return true;
            }
        }
        var iframes = queryAllDeep('iframe');
        for (var f = 0; f < iframes.length; f++) {
            var fr = iframes[f];
            if (!isVisibleElement(fr)) continue;
            var src = (fr.getAttribute('src') || '').toLowerCase();
            if (/recaptcha|hcaptcha|turnstile|challenges\\.cloudflare|arkoselabs|captcha/.test(src)) {
                var r = fr.getBoundingClientRect();
                if (r.width >= 20 && r.height >= 20) return true;
            }
        }
        var widgets = queryAllDeep('.g-recaptcha, .h-captcha, .cf-turnstile, altcha-widget, [data-sitekey], img[src*="captcha" i], img[id*="captcha" i], img[class*="captcha" i], canvas[id*="captcha" i]');
        for (var w = 0; w < widgets.length; w++) {
            var wg = widgets[w];
            if (!isVisibleElement(wg)) continue;
            var wr = wg.getBoundingClientRect();
            if (wr.width >= 20 && wr.height >= 20) return true;
        }
        return false;
    }
    function isNonLoginAuthForm(form) {
        var meta = ((form.className || '') + ' ' + (form.id || '') + ' ' + (form.getAttribute('action') || '')).toLowerCase();
        if (/signup|sign-up|register|create.?account|forgot|reset.?pass|change.?pass/.test(meta)) return true;
        var text = (form.innerText || '').toLowerCase();
        if (/회원가입|비밀번호\\s*변경|비밀번호\\s*찾기|create\\s+account/.test(text)) return true;
        return false;
    }
    function checkEligibleForm(form, allowedActionOrigins) {
        if (!form || !(form instanceof HTMLFormElement)) return null;

        var rawMethodAttr = form.getAttribute('method');
        var rawActionAttr = form.getAttribute('action');

        // Generalized fallback for single eligible HTTPS same-origin same-document login form that omitted method and action
        var isHttps = (location.protocol === 'https:');
        var isImplicitFallback = false;
        if (isHttps && rawMethodAttr === null && (rawActionAttr === null || rawActionAttr.trim() === '')) {
            isImplicitFallback = true;
        }

        // Validate form method: must be POST (effective method defaults to GET if empty, reject non-POST unless approved fallback)
        var formMethod = (rawMethodAttr || form.method || 'get').trim().toLowerCase();
        if (formMethod !== 'post' && !isImplicitFallback) return null;

        function isAllowedTopTarget(actionOrigin) {
            return window === window.top &&
                location.origin === 'https://nid.naver.com' &&
                actionOrigin === location.origin;
        }

        // Validate form target: must not target non-self (e.g. _blank, _parent, external frame),
        // except _top on the top-level https://nid.naver.com document submitting to the same origin.
        // Also check document <base target="..."> if form does not specify target
        var formTargetAttr = form.getAttribute('target');
        var effectiveTarget = '';
        if (formTargetAttr !== null && formTargetAttr.trim() !== '') {
            effectiveTarget = formTargetAttr.trim().toLowerCase();
        } else {
            var baseEl = document.querySelector('base[target]');
            if (baseEl) {
                var baseTarget = baseEl.getAttribute('target');
                if (baseTarget !== null && baseTarget.trim() !== '') {
                    effectiveTarget = baseTarget.trim().toLowerCase();
                }
            }
        }
        if (effectiveTarget !== '' && effectiveTarget !== '_self' && effectiveTarget !== '_top') return null;

        // Validate form action: must resolve to valid HTTP or HTTPS on an allowed origin (the page's own, or its
        // one trusted apex counterpart: see allowedActionOrigins)
        // Account for document.baseURI and form.action
        var rawAction = form.getAttribute('action');
        var baseForAction = document.baseURI || window.location.href;
        var resolvedActionUrl;
        try {
            resolvedActionUrl = new URL(rawAction !== null ? rawAction : (form.action || ''), baseForAction);
        } catch(e) {
            return null;
        }
        if ((resolvedActionUrl.protocol !== 'https:' && resolvedActionUrl.protocol !== 'http:') || allowedActionOrigins.indexOf(resolvedActionUrl.origin) === -1) {
            return null;
        }
        if (isImplicitFallback) {
            if (resolvedActionUrl.origin !== location.origin || resolvedActionUrl.protocol !== 'https:') {
                return null;
            }
        }
        if (effectiveTarget === '_top' && !isAllowedTopTarget(resolvedActionUrl.origin)) {
            return null;
        }

        // Refuse forms with unsafe submit button formAction/formTarget/formMethod overrides
        var submitButtons = queryAllDeep('button, input[type=submit], input[type=image]');
        var eligibleSubmitters = [];
        for (var sb = 0; sb < submitButtons.length; sb++) {
            var btn = submitButtons[sb];
            if (btn.form !== form || (btn.type !== 'submit' && btn.type !== 'image')) continue;
            if (btn.hasAttribute('formmethod')) {
                var bMethod = (btn.getAttribute('formmethod') || '').trim().toLowerCase();
                if (bMethod !== 'post') return null;
            }
            var btnActionOrigin = resolvedActionUrl.origin;
            if (btn.hasAttribute('formaction')) {
                var bAction = btn.getAttribute('formaction');
                try {
                    var resolvedBtnAction = new URL(bAction !== null ? bAction : '', baseForAction);
                    if ((resolvedBtnAction.protocol !== 'https:' && resolvedBtnAction.protocol !== 'http:') || allowedActionOrigins.indexOf(resolvedBtnAction.origin) === -1) {
                        return null;
                    }
                    if (isImplicitFallback && (resolvedBtnAction.origin !== location.origin || resolvedBtnAction.protocol !== 'https:')) {
                        return null;
                    }
                    btnActionOrigin = resolvedBtnAction.origin;
                } catch(e) {
                    return null;
                }
            }
            if (btn.hasAttribute('formtarget')) {
                var bTarget = (btn.getAttribute('formtarget') || '').trim().toLowerCase();
                if (bTarget === '_top') {
                    if (!isAllowedTopTarget(btnActionOrigin)) return null;
                } else if (bTarget !== '' && bTarget !== '_self') {
                    return null;
                }
            }
            if (!btn.disabled && isVisibleElement(btn)) {
                eligibleSubmitters.push(btn);
            }
        }

        // Must have exactly one visible eligible password field
        var formPwInputs = form.querySelectorAll('input[type=password]');
        var visibleFormPws = [];
        for (var p = 0; p < formPwInputs.length; p++) {
            if (formPwInputs[p].form === form && isCandidateInput(formPwInputs[p])) {
                visibleFormPws.push(formPwInputs[p]);
            }
        }
        if (visibleFormPws.length !== 1) return null;
        var pwInput = visibleFormPws[0];

        // Reject new-password explicitly
        var pwAC = (pwInput.getAttribute('autocomplete') || '').toLowerCase().trim();
        if (pwAC.split(/\\s+/).includes('new-password')) return null;

        // Must have recognizable username candidate
        var formInputs = form.querySelectorAll('input');
        var strongCandidates = [];
        var fallbackCandidates = [];
        var strongNames = ['username', 'user', 'user_id', 'userid', 'login', 'login_id', 'loginid', 'member_id', 'memberid', 'mb_id', 'account', 'account_id', 'user_email', 'login_email', 'j_username', 'usr_id', 'id', 'email'];

        for (var u = 0; u < formInputs.length; u++) {
            var inp = formInputs[u];
            if (inp === pwInput || inp.form !== form) continue;
            var t = (inp.getAttribute('type') || inp.type || 'text').toLowerCase();
            if (t === 'hidden' || t === 'password' || t === 'submit' || t === 'button' || t === 'reset' || t === 'checkbox' || t === 'radio' || t === 'file' || t === 'image' || t === 'search') {
                continue;
            }
            if (inp.disabled || inp.readOnly) continue;
            if (!isCandidateInput(inp)) continue;

            var ac = (inp.getAttribute('autocomplete') || '').toLowerCase().trim();
            var name = (inp.name || '').toLowerCase();
            var id = (inp.id || '').toLowerCase();

            var isStrong = false;
            if (ac === 'username' || ac.split(/\\s+/).indexOf('username') !== -1) {
                isStrong = true;
            } else if (ac === 'email' || ac.split(/\\s+/).indexOf('email') !== -1) {
                isStrong = true;
            } else if (strongNames.indexOf(name) !== -1 || strongNames.indexOf(id) !== -1) {
                isStrong = true;
            }

            if (isStrong) {
                strongCandidates.push(inp);
            } else if (t === 'text' || t === 'email' || t === 'tel') {
                fallbackCandidates.push(inp);
            }
        }

        var candidateUsername = null;
        if (strongCandidates.length === 1) {
            candidateUsername = strongCandidates[0];
        } else if (strongCandidates.length === 0 && fallbackCandidates.length === 1) {
            candidateUsername = fallbackCandidates[0];
        } else {
            return null;
        }

        return {
            form: form,
            pwInput: pwInput,
            candidateUsername: candidateUsername,
            isImplicitFallback: isImplicitFallback,
            eligibleSubmitters: eligibleSubmitters
        };
    }
    function selectTargetFormInfo(allowedActionOrigins, rejectNonLoginForms) {
        var targetFormInfo = null;
        var activeEl = document.activeElement;
        if (activeEl && activeEl.form) {
            var focusedInfo = checkEligibleForm(activeEl.form, allowedActionOrigins);
            if (focusedInfo && (!rejectNonLoginForms || !isNonLoginAuthForm(focusedInfo.form))) {
                targetFormInfo = focusedInfo;
            }
        }
        if (!targetFormInfo) {
            var docForms = queryAllDeep('form');
            var eligibleForms = [];
            for (var f = 0; f < docForms.length; f++) {
                var info = checkEligibleForm(docForms[f], allowedActionOrigins);
                if (info && (!rejectNonLoginForms || !isNonLoginAuthForm(info.form))) {
                    eligibleForms.push(info);
                }
            }
            if (eligibleForms.length > 1) {
                function isExposed(input) {
                    var rect = input.getBoundingClientRect();
                    var x = rect.left + rect.width / 2;
                    var y = rect.top + rect.height / 2;
                    var root = input.getRootNode ? input.getRootNode() : document;
                    var el = (root && root.elementFromPoint) ? root.elementFromPoint(x, y) : document.elementFromPoint(x, y);
                    return el === input;
                }
                eligibleForms = eligibleForms.filter(function(info) {
                    return isExposed(info.candidateUsername) && isExposed(info.pwInput);
                });
                if (eligibleForms.length !== 1) return { status: 4, info: null };
            }
            if (eligibleForms.length === 1) {
                targetFormInfo = eligibleForms[0];
            } else {
                var allPwInputs = queryAllDeep('input[type=password]');
                var anyVisiblePw = false;
                for (var i = 0; i < allPwInputs.length; i++) {
                    if (isCandidateInput(allPwInputs[i])) {
                        anyVisiblePw = true;
                        break;
                    }
                }
                return { status: anyVisiblePw ? 4 : 1, info: null };
            }
        }
        return { status: 2, info: targetFormInfo };
    }
    function attachSubmitGuard(targetForm, allowedActionOrigins, requireExactOrigin) {
        if (targetForm.__hantoolSubmitGuardAttached) return;
        targetForm.__hantoolSubmitGuardAttached = true;
        targetForm.addEventListener('submit', function(ev) {
            var submitter = ev.submitter || null;
            var sOverride = function(attr, fb) {
                return (submitter && submitter.hasAttribute(attr)) ? submitter.getAttribute(attr) : fb;
            };
            var curMethod = (sOverride('formmethod', targetForm.getAttribute('method')) || targetForm.method || 'get').trim().toLowerCase();
            if (curMethod !== 'post') {
                ev.preventDefault();
                return;
            }
            var curTarget = (sOverride('formtarget', targetForm.getAttribute('target')) || '').trim().toLowerCase();
            var allowTop = window === window.top && location.origin === 'https://nid.naver.com';
            if (curTarget !== '' && curTarget !== '_self' && !(curTarget === '_top' && allowTop)) {
                ev.preventDefault();
                return;
            }
            var curAction = sOverride('formaction', targetForm.getAttribute('action'));
            try {
                var resUrl = new URL(curAction !== null ? curAction : (targetForm.action || ''), document.baseURI || window.location.href);
                if (requireExactOrigin) {
                    if (resUrl.origin !== location.origin || resUrl.protocol !== 'https:') {
                        ev.preventDefault();
                        return;
                    }
                } else {
                    if ((resUrl.protocol !== 'https:' && resUrl.protocol !== 'http:') || allowedActionOrigins.indexOf(resUrl.origin) === -1) {
                        ev.preventDefault();
                        return;
                    }
                }
            } catch (_) {
                ev.preventDefault();
                return;
            }
        }, false);
    }
    """

    public static func inspectPageState(in webView: WKWebView) async -> PageState {
        let script = sharedHelpersJS + """
        if (window !== window.top) return { hasPasswordForm: false, hasChallengeOrMFA: false };
        var allPws = queryAllDeep('input[type=password]');
        var hasPw = false;
        for (var i = 0; i < allPws.length; i++) {
            if (isCandidateInput(allPws[i])) {
                hasPw = true;
                break;
            }
        }
        return { hasPasswordForm: hasPw, hasChallengeOrMFA: hasChallengeOrMFA() };
        """
        return await withCheckedContinuation { continuation in
            webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: world) { result in
                if case .success(let value) = result, let dict = value as? [String: Any] {
                    let hasPw = (dict["hasPasswordForm"] as? Bool) == true
                    let hasChallenge = (dict["hasChallengeOrMFA"] as? Bool) == true
                    continuation.resume(returning: PageState(hasPasswordForm: hasPw, hasChallengeOrMFA: hasChallenge))
                } else {
                    continuation.resume(returning: PageState(hasPasswordForm: false, hasChallengeOrMFA: false))
                }
            }
        }
    }

    public static func probeEligibleLoginForm(
        in webView: WKWebView,
        storageOrigin: String,
        username: String
    ) async -> FormProbeOutcome {
        guard let currentURL = webView.url,
              let canonical = SiteCredentialStore.canonicalOrigin(for: currentURL),
              canonical == storageOrigin || canonical == SiteCredentialStore.trustedPageOrigin(forStorageOrigin: storageOrigin),
              let asciiExpected = SiteCredentialStore.asciiOrigin(for: currentURL) else {
            return .failed
        }
        let asciiTrusted = SiteCredentialStore.trustedStorageOrigin(forPageOrigin: canonical)
            .flatMap { SiteCredentialStore.asciiOrigin(forCanonicalOrigin: $0) }
        let allowed = [asciiExpected] + (asciiTrusted.map { [$0] } ?? [])

        let script = sharedHelpersJS + """
        try {
            if (window !== window.top) return 0;
            if (location.origin !== expectedOrigin) return 0;
            if (hasChallengeOrMFA()) return 6;
            var sel = selectTargetFormInfo(allowedActionOrigins, true);
            if (!sel.info) return sel.status;
            var info = sel.info;
            var currentVal = (info.candidateUsername.value || '').trim();
            if (currentVal !== '' && currentVal !== userVal) return 4;
            var currentPwVal = info.pwInput.value || '';
            if (currentPwVal !== '') return 4;
            if (info.eligibleSubmitters.length > 1) return 7;
            return 2;
        } catch (e) {
            return -1;
        }
        """
        return await withCheckedContinuation { continuation in
            webView.callAsyncJavaScript(
                script,
                arguments: [
                    "expectedOrigin": asciiExpected,
                    "allowedActionOrigins": allowed,
                    "userVal": username
                ],
                in: nil,
                in: world
            ) { result in
                switch result {
                case .success(let value):
                    switch value as? Int {
                    case 2: continuation.resume(returning: .ready)
                    case 1: continuation.resume(returning: .noForm)
                    case 6: continuation.resume(returning: .challengeOrMFA)
                    case 4, 7: continuation.resume(returning: .ambiguous)
                    default: continuation.resume(returning: .failed)
                    }
                case .failure:
                    continuation.resume(returning: .failed)
                }
            }
        }
    }

    public static func fill(
        in webView: WKWebView,
        origin: String,
        username: String,
        isCurrent: @escaping () -> Bool,
        onNotice: @escaping (String) -> Void
    ) {
        performFill(
            in: webView,
            origin: origin,
            username: username,
            autoSubmit: false,
            waitForFocus: true,
            isCurrent: isCurrent
        ) { outcome in
            switch outcome {
            case .filled, .submitted:
                onNotice("저장된 아이디와 비밀번호를 입력했습니다.")
            case .noForm:
                onNotice("페이지에서 비밀번호 입력 칸을 찾지 못했습니다.")
            case .notRetained:
                onNotice("페이지가 입력한 값을 유지하지 않아 채우지 못했습니다.")
            case .staleOrBlocked(let message):
                onNotice(message)
            case .keychainMissing:
                onNotice("저장된 로그인 정보를 키체인에서 읽지 못했습니다.")
            case .challengeOrMFA, .ambiguous, .validationFailed:
                onNotice("안전을 위해 입력을 건너뛰었습니다.")
            case .failed:
                onNotice("페이지에 자동 입력하지 못했습니다.")
            }
        }
    }

    public static func autoLogin(
        in webView: WKWebView,
        origin: String,
        username: String,
        isCurrent: @escaping () -> Bool,
        completion: @escaping (AutoLoginOutcome) -> Void
    ) {
        performFill(
            in: webView,
            origin: origin,
            username: username,
            autoSubmit: true,
            waitForFocus: false,
            isCurrent: isCurrent,
            completion: completion
        )
    }

    private static func performFill(
        in webView: WKWebView,
        origin: String,
        username: String,
        autoSubmit: Bool,
        waitForFocus: Bool,
        isCurrent: @escaping () -> Bool,
        completion: @escaping (AutoLoginOutcome) -> Void
    ) {
        guard isCurrent() else {
            completion(.staleOrBlocked("페이지 또는 탭 상태가 바뀌어 입력을 취소했습니다."))
            return
        }

        // `origin` is where the account is stored; the page may be that origin or its one trusted www counterpart.
        guard let currentURL = webView.url,
              let canonical = SiteCredentialStore.canonicalOrigin(for: currentURL),
              canonical == origin || canonical == SiteCredentialStore.trustedPageOrigin(forStorageOrigin: origin) else {
            completion(.staleOrBlocked("현재 페이지 주소와 저장된 사이트 주소가 달라 채우지 못했습니다."))
            return
        }

        // Revalidate isCurrent before Keychain access
        guard isCurrent() else {
            completion(.staleOrBlocked("페이지 또는 탭 상태가 바뀌어 입력을 취소했습니다."))
            return
        }

        guard let rec = SiteCredentialStore.read(origin: origin, username: username) else {
            completion(.keychainMissing)
            return
        }

        // Revalidate isCurrent after Keychain access
        guard isCurrent() else {
            completion(.staleOrBlocked("키체인 확인 중 페이지 또는 탭이 바뀌어 입력을 취소했습니다."))
            return
        }

        // Check again after Keychain access to guard against tab/navigation switch during prompt
        guard let recheckedURL = webView.url,
              let recheckedOrigin = SiteCredentialStore.canonicalOrigin(for: recheckedURL),
              recheckedOrigin == canonical else {
            completion(.staleOrBlocked("키체인 확인 중 페이지가 바뀌어 입력을 취소했습니다."))
            return
        }

        // The page reports origins in ASCII (location.origin, URL.origin); storage keys stay in canonicalOrigin form.
        guard let asciiExpected = SiteCredentialStore.asciiOrigin(for: currentURL) else {
            completion(.staleOrBlocked("현재 페이지 주소를 확인하지 못해 채우지 못했습니다."))
            return
        }
        let asciiTrusted = SiteCredentialStore.trustedStorageOrigin(forPageOrigin: canonical)
            .flatMap { SiteCredentialStore.asciiOrigin(forCanonicalOrigin: $0) }

        var secretPassword: String? = rec.password
        let fillUsername = rec.username
        defer { secretPassword = nil }

        // Pages like Flutter web drop their text-editing connection while the window is unfocused (e.g. while a sheet
        // is attached) and rebuild the inputs from their own state on refocus, discarding values written meanwhile.
        // So wait (bounded) for the document to regain focus before filling, and report success only if the values
        // are still in the same inputs one frame later.
        let script = sharedHelpersJS + """
        if (waitForFocus && !document.hasFocus()) {
            await new Promise(function(resolve) {
                var done = false;
                function finish() {
                    if (done) return;
                    done = true;
                    window.removeEventListener('focus', finish, true);
                    resolve();
                }
                window.addEventListener('focus', finish, true);
                setTimeout(finish, 1200);
            });
            await nextFrame();
            await nextFrame();
        }

        var filledInputs = null;
        var expectedValues = [userVal, passVal];
        var selectedSubmitter = null;
        var selectedForm = null;
        var code = await (async function() {
            try {
                if (window !== window.top) return 0;
                if (location.origin !== expectedOrigin) return 0;
                var startDoc = document;
                var startHref = window.location.href;

                if (autoSubmit && hasChallengeOrMFA()) {
                    return 6;
                }

                var sel = selectTargetFormInfo(allowedActionOrigins, autoSubmit);
                if (!sel.info) {
                    if (autoSubmit || location.origin !== 'https://accounts.google.com') return sel.status;

                    function isSafeGoogleForm(form) {
                        if (!form) return true;
                        if (isNonLoginAuthForm(form)) return false;
                        var baseEl = document.querySelector('base[target]');
                        var formTarget = (form.getAttribute('target') || (baseEl ? baseEl.getAttribute('target') : '') || '').trim().toLowerCase();
                        if (formTarget !== '' && formTarget !== '_self') return false;
                        var rawMethod = form.getAttribute('method');
                        var formMethod = (rawMethod || form.method || 'get').trim().toLowerCase();
                        if (formMethod !== 'post' && rawMethod !== null) return false;
                        var baseForAction = document.baseURI || window.location.href;
                        var rawAction = form.getAttribute('action');
                        try {
                            var resolvedAction = new URL(rawAction !== null ? rawAction : (form.action || ''), baseForAction);
                            if (allowedActionOrigins.indexOf(resolvedAction.origin) === -1) return false;
                        } catch (_) {
                            return false;
                        }
                        var formInputs = form.querySelectorAll('input');
                        for (var fi = 0; fi < formInputs.length; fi++) {
                            var fac = (formInputs[fi].getAttribute('autocomplete') || '').toLowerCase();
                            if (fac.split(/\\s+/).indexOf('new-password') !== -1) return false;
                        }
                        var submitBtns = queryAllDeep('button, input[type=submit], input[type=image]');
                        for (var sb = 0; sb < submitBtns.length; sb++) {
                            var btn = submitBtns[sb];
                            if (btn.form !== form || (btn.type !== 'submit' && btn.type !== 'image')) continue;
                            if (btn.hasAttribute('formmethod') && (btn.getAttribute('formmethod') || '').trim().toLowerCase() !== 'post') return false;
                            if (btn.hasAttribute('formtarget')) {
                                var bt = (btn.getAttribute('formtarget') || '').trim().toLowerCase();
                                if (bt !== '' && bt !== '_self') return false;
                            }
                            if (btn.hasAttribute('formaction')) {
                                try {
                                    var ba = new URL(btn.getAttribute('formaction') || '', baseForAction);
                                    if (allowedActionOrigins.indexOf(ba.origin) === -1) return false;
                                } catch (_) {
                                    return false;
                                }
                            }
                        }
                        return true;
                    }

                    // Two-step login fallback (manual fill on https://accounts.google.com only):
                    var candidatePws = queryAllDeep('input[type=password]').filter(isCandidateInput);
                    for (var pi = 0; pi < candidatePws.length; pi++) {
                        var pwAc = (candidatePws[pi].getAttribute('autocomplete') || '').toLowerCase();
                        if (pwAc.split(/\\s+/).indexOf('new-password') !== -1) return 4;
                    }

                    // 1) Password-only screen (Google password step)
                    if (candidatePws.length === 1) {
                        var soloPw = candidatePws[0];
                        if (!isSafeGoogleForm(soloPw.form)) return 4;
                        if ((soloPw.value || '') !== '') return 4;
                        var shown = '';
                        var chip = document.querySelector('[data-email], [data-identifier], #profileIdentifier');
                        if (chip) {
                            shown = chip.getAttribute('data-email') || chip.getAttribute('data-identifier') || chip.textContent || '';
                        }
                        if (!shown) {
                            var idf = document.querySelector('#identifierId');
                            if (idf) shown = idf.value || '';
                        }
                        shown = shown.trim().toLowerCase();
                        if (!shown || shown !== userVal.trim().toLowerCase()) return 4;
                        setNativeValue(soloPw, passVal);
                        soloPw.dispatchEvent(new Event('input', { bubbles: true }));
                        soloPw.dispatchEvent(new Event('change', { bubbles: true }));
                        if (soloPw.value !== passVal) return 4;
                        filledInputs = [soloPw, soloPw];
                        expectedValues = [passVal, passVal];
                        return 2;
                    }
                    // 2) Username-only screen (Google email step)
                    if (candidatePws.length === 0) {
                        var visibleTextInputs = queryAllDeep('input[type=email], input[type=text], input:not([type])').filter(function(inp) {
                            if (!isCandidateInput(inp)) return false;
                            var t = (inp.getAttribute('type') || inp.type || 'text').toLowerCase();
                            return t !== 'hidden' && t !== 'password' && t !== 'submit' && t !== 'button' && t !== 'reset' && t !== 'checkbox' && t !== 'radio' && t !== 'file' && t !== 'image' && t !== 'search';
                        });
                        if (visibleTextInputs.length !== 1) return sel.status;
                        var soloUser = visibleTextInputs[0];
                        var ac = (soloUser.getAttribute('autocomplete') || '').toLowerCase();
                        var meta = ((soloUser.name || '') + ' ' + (soloUser.id || '')).toLowerCase();
                        var isUserField = ac.indexOf('username') !== -1 || ac.indexOf('email') !== -1 ||
                            meta.indexOf('identifier') !== -1 || meta.indexOf('user') !== -1 ||
                            meta.indexOf('login') !== -1 || meta.indexOf('email') !== -1 ||
                            meta.indexOf('account') !== -1 || meta.indexOf('mb_id') !== -1;
                        if (!isUserField || !isSafeGoogleForm(soloUser.form)) return 4;
                        var curU = (soloUser.value || '').trim();
                        if (curU !== '' && curU !== userVal) return 4;
                        setNativeValue(soloUser, userVal);
                        soloUser.dispatchEvent(new Event('input', { bubbles: true }));
                        soloUser.dispatchEvent(new Event('change', { bubbles: true }));
                        if (soloUser.value !== userVal) return 4;
                        filledInputs = [soloUser, soloUser];
                        expectedValues = [userVal, userVal];
                        return 2;
                    }
                    return sel.status;
                }
                var targetFormInfo = sel.info;

                if (autoSubmit && targetFormInfo.eligibleSubmitters.length > 1) {
                    return 7;
                }

                var pwInput = targetFormInfo.pwInput;
                var candidateUsername = targetFormInfo.candidateUsername;

                // Unambiguous matching username field must be blank or match selected user
                var currentVal = (candidateUsername.value || '').trim();
                if (currentVal !== '' && currentVal !== userVal) {
                    return 4;
                }
                if (autoSubmit && (pwInput.value || '') !== '') {
                    return 4;
                }

                // If fallback active for implicit method/action login form, turn native fallback into same-origin POST and verify method immediately before assigning credentials
                var targetForm = targetFormInfo.form;
                if (targetFormInfo.isImplicitFallback) {
                    targetForm.setAttribute('method', 'post');
                    targetForm.method = 'post';
                    var effectiveMethod = (targetForm.getAttribute('method') || targetForm.method || '').trim().toLowerCase();
                    if (effectiveMethod !== 'post') return 4;
                    attachSubmitGuard(targetForm, allowedActionOrigins, true);
                } else if (autoSubmit) {
                    attachSubmitGuard(targetForm, allowedActionOrigins, false);
                }

                // Sequential fill for controlled forms: set username, dispatch input/change, await a frame
                // then revalidate target context and form connection before setting password and dispatching its events.
                setNativeValue(candidateUsername, userVal);
                candidateUsername.dispatchEvent(new Event('input', { bubbles: true }));
                candidateUsername.dispatchEvent(new Event('change', { bubbles: true }));

                await nextFrame();

                // Revalidate unchanged document/location/account target, connectivity to the same form, origin/URL, and no user overwrite
                if (document !== startDoc || window.location.href !== startHref || location.origin !== expectedOrigin) {
                    return 4;
                }
                if (!candidateUsername.isConnected || !pwInput.isConnected ||
                    candidateUsername.form !== targetForm || pwInput.form !== targetForm) {
                    return 4;
                }

                if (autoSubmit && hasChallengeOrMFA()) {
                    return 6;
                }

                // Rerun checkEligibleForm(targetForm); require its pwInput and candidateUsername to be identical
                // and that the effective method is still POST (for new implicit original forms require their preassigned POST didn't disappear)
                var recheckedFormInfo = checkEligibleForm(targetForm, allowedActionOrigins);
                if (!recheckedFormInfo ||
                    recheckedFormInfo.pwInput !== pwInput ||
                    recheckedFormInfo.candidateUsername !== candidateUsername) {
                    return 4;
                }
                if (autoSubmit && recheckedFormInfo.eligibleSubmitters.length > 1) {
                    return 7;
                }
                var effectiveMethodAfterYield = (targetForm.getAttribute('method') || targetForm.method || '').trim().toLowerCase();
                if (effectiveMethodAfterYield !== 'post') {
                    return 4;
                }

                if (candidateUsername.value !== userVal) {
                    return 4;
                }
                var currentPwVal = pwInput.value || '';
                if (currentPwVal !== '' && currentPwVal !== passVal) {
                    return 4;
                }

                setNativeValue(pwInput, passVal);
                pwInput.dispatchEvent(new Event('input', { bubbles: true }));
                pwInput.dispatchEvent(new Event('change', { bubbles: true }));

                // Verify actual populated values after events
                if (candidateUsername.value !== userVal || pwInput.value !== passVal) {
                    return 4;
                }

                filledInputs = [candidateUsername, pwInput];
                selectedForm = targetForm;
                selectedSubmitter = recheckedFormInfo.eligibleSubmitters.length === 1 ? recheckedFormInfo.eligibleSubmitters[0] : null;
                return 2;
            } catch(e) {
                return -1;
            }
        })();
        if (code === 2) {
            await nextFrame();
            if (!filledInputs[0].isConnected || !filledInputs[1].isConnected ||
                filledInputs[0].value !== expectedValues[0] || filledInputs[1].value !== expectedValues[1]) {
                return 5;
            }
            if (autoSubmit) {
                if (location.origin !== expectedOrigin || hasChallengeOrMFA()) {
                    return 6;
                }
                var finalInfo = checkEligibleForm(selectedForm, allowedActionOrigins);
                if (!finalInfo || finalInfo.pwInput !== filledInputs[1] || finalInfo.candidateUsername !== filledInputs[0]) {
                    return 4;
                }
                if (finalInfo.eligibleSubmitters.length > 1) {
                    return 7;
                }
                if (!selectedForm.checkValidity()) {
                    return 9;
                }
                try {
                    var submitter = (selectedSubmitter && selectedSubmitter.isConnected && selectedSubmitter.form === selectedForm && !selectedSubmitter.disabled)
                        ? selectedSubmitter
                        : (finalInfo.eligibleSubmitters.length === 1 ? finalInfo.eligibleSubmitters[0] : null);
                    if (submitter) {
                        selectedForm.requestSubmit(submitter);
                    } else {
                        selectedForm.requestSubmit();
                    }
                    return 8;
                } catch (e) {
                    return 9;
                }
            }
        }
        return code;
        """

        webView.callAsyncJavaScript(
            script,
            arguments: [
                "expectedOrigin": asciiExpected,
                "allowedActionOrigins": [asciiExpected] + (asciiTrusted.map { [$0] } ?? []),
                "userVal": fillUsername,
                "passVal": secretPassword ?? "",
                "autoSubmit": autoSubmit,
                "waitForFocus": waitForFocus
            ],
            in: nil,
            in: world
        ) { result in
            MainActor.assumeIsolated {
                // Revalidate isCurrent after probe
                guard isCurrent() else {
                    completion(.staleOrBlocked("입력 실행 중 탭 또는 페이지가 바뀌었습니다."))
                    return
                }

                switch result {
                case .success(let code):
                    if let c = code as? Int {
                        if c == 8 {
                            completion(.submitted)
                        } else if c == 2 {
                            completion(.filled)
                        } else if c == 1 {
                            completion(.noForm)
                        } else if c == 3 {
                            completion(.staleOrBlocked("전송 주소(Action)가 사이트 주소와 달라 안전을 위해 입력을 취소했습니다."))
                        } else if c == 5 {
                            completion(.notRetained)
                        } else if c == 6 {
                            completion(.challengeOrMFA)
                        } else if c == 7 || c == 4 {
                            completion(.ambiguous)
                        } else if c == 9 {
                            completion(.validationFailed)
                        } else {
                            completion(.failed)
                        }
                    } else {
                        completion(.failed)
                    }
                case .failure:
                    completion(.failed)
                }
            }
        }
    }
}

@MainActor
private final class WindowAuthRegistry {
    static let shared = WindowAuthRegistry()

    final class Entry {
        var isAuthenticated: Bool = false
        var generation: Int = 0
        weak var activeContext: LAContext?
        var willCloseObserver: NSObjectProtocol?
    }

    private let entries = NSMapTable<NSWindow, Entry>.weakToStrongObjects()
    private var willTerminateObserver: NSObjectProtocol?

    private init() {
        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateAll()
            }
        }
    }

    func entry(for window: NSWindow) -> Entry {
        if let existing = entries.object(forKey: window) {
            return existing
        }
        let created = Entry()
        created.willCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.invalidate(window: window)
            }
        }
        entries.setObject(created, forKey: window)
        return created
    }

    func isAuthenticated(window: NSWindow?) -> Bool {
        guard let window, window.isVisible else { return false }
        return entries.object(forKey: window)?.isAuthenticated == true
    }

    func currentGeneration(for window: NSWindow) -> Int {
        entry(for: window).generation
    }

    func markAuthenticated(window: NSWindow, expectedGeneration: Int) -> Bool {
        guard window.isVisible,
              let entry = entries.object(forKey: window),
              entry.generation == expectedGeneration else {
            return false
        }
        entry.isAuthenticated = true
        return true
    }

    func invalidate(window: NSWindow) {
        guard let entry = entries.object(forKey: window) else { return }
        entry.isAuthenticated = false
        entry.generation &+= 1
        entry.activeContext?.invalidate()
        entry.activeContext = nil
        if let observer = entry.willCloseObserver {
            NotificationCenter.default.removeObserver(observer)
            entry.willCloseObserver = nil
        }
        entries.removeObject(forKey: window)
    }

    func invalidateAll() {
        let windows = entries.keyEnumerator().allObjects.compactMap { $0 as? NSWindow }
        for window in windows {
            invalidate(window: window)
        }
    }
}

@MainActor
private final class WindowCredentialAuthSession: ObservableObject {
    @Published private(set) var isUnlocked: Bool = false
    private(set) weak var attachedWindow: NSWindow?

    func attach(window: NSWindow?) {
        let targetWindow = window ?? attachedWindow
        if let window, attachedWindow !== window {
            attachedWindow = window
        } else if window == nil, let current = attachedWindow, !current.isVisible {
            attachedWindow = nil
        }
        let nextUnlocked = WindowAuthRegistry.shared.isAuthenticated(window: targetWindow)
        if isUnlocked != nextUnlocked {
            isUnlocked = nextUnlocked
        }
    }

    func refreshStatus() {
        let nextUnlocked = WindowAuthRegistry.shared.isAuthenticated(window: attachedWindow)
        if isUnlocked != nextUnlocked {
            isUnlocked = nextUnlocked
        }
    }

    func lock() {
        if let window = attachedWindow {
            WindowAuthRegistry.shared.invalidate(window: window)
        }
        if isUnlocked {
            isUnlocked = false
        }
    }
}

private struct WindowAuthAnchorView: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    final class AnchorNSView: NSView {
        var onWindowChange: (NSWindow?) -> Void
        weak var lastReportedWindow: NSWindow?

        init(onWindowChange: @escaping (NSWindow?) -> Void) {
            self.onWindowChange = onWindowChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let currentWindow = window
            guard currentWindow !== lastReportedWindow else { return }
            lastReportedWindow = currentWindow
            DispatchQueue.main.async { [weak self, weak currentWindow] in
                self?.onWindowChange(currentWindow)
            }
        }
    }

    func makeNSView(context: Context) -> AnchorNSView {
        AnchorNSView(onWindowChange: onWindowChange)
    }

    func updateNSView(_ nsView: AnchorNSView, context: Context) {
        nsView.onWindowChange = onWindowChange
        let currentWindow = nsView.window
        guard currentWindow !== nsView.lastReportedWindow else { return }
        nsView.lastReportedWindow = currentWindow
        DispatchQueue.main.async { [weak nsView, weak currentWindow] in
            nsView?.onWindowChange(currentWindow)
        }
    }
}

/// Dedicated management view for site-specific credentials.
struct SiteCredentialManagementView: View {
    private enum ManagementTab: String, CaseIterable {
        case passwords = "비밀번호"
        case settings = "설정"
    }

    private struct SiteDeleteTarget: Equatable {
        let origin: String
        let usernames: [String]
    }

    @ObservedObject var model: LoginBrowserModel
    @Environment(\.bkPalette) private var palette
    @StateObject private var authSession = WindowCredentialAuthSession()

    @State private var selectedTab: ManagementTab = .passwords
    @State private var selectedSiteOrigin: String? = nil
    @State private var isAddingAccount: Bool = false
    @State private var newOriginInput: String = ""
    @State private var newUsernameInput: String = ""
    @State private var newPasswordInput: String = ""
    @State private var isAuthenticating: Bool = false

    @State private var currentOrigin: String = ""
    @State private var selectedUsername: String = ""
    @State private var usernameInput: String = ""
    @State private var passwordInput: String = ""
    @State private var noticeMessage: String = ""
    @State private var savedOrigins: [String] = []
    @State private var accountsByOrigin: [String: [String]] = [:]

    // Whale CSV import state. The pending data is kept only until the confirmation alert is
    // answered; it contains plaintext secrets and must not be logged or persisted.
    @State private var accountSearchText: String = ""
    @State private var pendingImportData: Data? = nil
    @State private var pendingImportPreview: WhaleCSVImportPreview? = nil
    @State private var isImportingCSV: Bool = false
    @State private var showImportConfirmation: Bool = false
    @State private var csvReport: WhaleCSVReport? = nil
    @State private var isCSVReportExpanded: Bool = false
    @State private var showCSVHelpPopover: Bool = false

    @State private var showOverwriteAlert: Bool = false
    @State private var showDeleteAlert: Bool = false
    @State private var showRenameAlert: Bool = false
    @State private var targetOriginToDelete: String = ""
    @State private var targetUserToDelete: String = ""
    @State private var selectedOriginsForBulkDelete: Set<String> = []
    @State private var pendingSiteDeleteTargets: [SiteDeleteTarget] = []
    @State private var showSiteDeleteAlert: Bool = false
    @State private var siteDeleteAlertTitle: String = ""
    @State private var siteDeleteAlertMessage: String = ""
    @State private var pendingOriginsToOpen: [URL] = []
    @State private var showBulkOpenAlert: Bool = false

    // Dedicated account edit state
    @State private var editSessionID: UUID? = nil
    @State private var editingOrigin: String? = nil
    @State private var editingOriginalUser: String = ""
    @State private var authGeneration: Int = 0
    @State private var activeAuthContext: LAContext? = nil

    // Password reveal state (per-item transient reveal with auto-hide and cancellation guards)
    @State private var revealedAccountKey: String? = nil
    @State private var revealedPasswordText: String? = nil
    @State private var autoHideWorkItem: DispatchWorkItem? = nil
    @State private var autoLoginRevision: Int = 0

    init(model: LoginBrowserModel) {
        self.model = model
    }

    private func autoLoginBinding(origin: String, username: String) -> Binding<Bool> {
        Binding(
            get: {
                _ = autoLoginRevision
                return SiteCredentialStore.isAutoLoginEnabled(origin: origin, username: username)
            },
            set: { enabled in
                if let app = model.appModel {
                    app.setAutoLoginEnabled(enabled, origin: origin, username: username)
                } else {
                    SiteCredentialStore.setAutoLoginEnabled(enabled, origin: origin, username: username)
                }
                autoLoginRevision &+= 1
            }
        )
    }

    private func refreshData() {
        let snapshot = SiteCredentialStore.accountsIndexSnapshot()
        accountsByOrigin = snapshot
        savedOrigins = Array(snapshot.keys).sorted()
        let validOrigins = Set(savedOrigins)
        selectedOriginsForBulkDelete = selectedOriginsForBulkDelete.intersection(validOrigins)
        if !currentOrigin.isEmpty {
            let accts = snapshot[currentOrigin] ?? []
            if !accts.contains(selectedUsername) {
                selectedUsername = accts.first ?? ""
            }
        }
    }

    private func validatedWebURL(for origin: String) -> URL? {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let canonical = SiteCredentialStore.canonicalOrigin(for: url) else {
            return nil
        }
        return URL(string: canonical)
    }

    private func requestOpenSites(origins: [String]) {
        var seen = Set<String>()
        var urls: [URL] = []
        for origin in origins {
            guard let url = validatedWebURL(for: origin),
                  seen.insert(url.absoluteString).inserted else { continue }
            urls.append(url)
        }
        guard !urls.isEmpty else {
            noticeMessage = "열 수 있는 올바른 HTTP 또는 HTTPS 사이트 주소가 없습니다."
            return
        }
        if urls.count > 1 {
            pendingOriginsToOpen = urls
            showBulkOpenAlert = true
        } else {
            openSitesInternally(urls)
        }
    }

    private func openSitesInternally(_ urls: [URL]) {
        guard !urls.isEmpty, let appModel = model.appModel else { return }
        appModel.openSitesInNewTabs(urls)
    }

    /// Site and username filtering stays read-only; it never mutates the saved list or the
    /// deletion target captured when the user taps an account's trash button.
    private var filteredSavedOrigins: [String] {
        let query = accountSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return savedOrigins }
        return savedOrigins.filter { origin in
            if origin.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return true
            }
            return (accountsByOrigin[origin] ?? []).contains {
                $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    private func chooseWhaleCSVFile() {
        guard !isImportingCSV else { return }
        let panel = NSOpenPanel()
        panel.title = "브라우저 비밀번호 CSV 선택"
        panel.message = "Chrome, 웨일, Edge, Firefox, Safari(암호 앱) 등에서 내보낸 비밀번호 CSV 파일을 선택하세요."
        panel.prompt = "선택"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await importWhaleCSVFile(from: url)
            }
        }
    }

    private func importWhaleCSVFile(from url: URL) async {
        guard !isImportingCSV else { return }
        isImportingCSV = true
        defer { isImportingCSV = false }
        do {
            let data = try Data(contentsOf: url)
            let preview = SiteCredentialStore.previewWhaleCSV(data)
            guard preview.totalRowCount > 0 else {
                noticeMessage = "CSV에 가져올 데이터 행이 없습니다."
                return
            }
            pendingImportData = data
            pendingImportPreview = preview
            showImportConfirmation = true
        } catch {
            noticeMessage = "CSV 파일을 읽지 못했습니다. 파일이 이동되었거나 접근할 수 없는지 확인해 주세요."
        }
    }

    private func confirmWhaleCSVImport() {
        showImportConfirmation = false
        guard let preview = pendingImportPreview,
              let data = pendingImportData,
              preview.newAccountCount > 0 else {
            pendingImportData = nil
            pendingImportPreview = nil
            return
        }
        let result = SiteCredentialStore.importWhaleCSVWithReport(data)
        noticeMessage = whaleCSVImportSummaryMessage(result.summary)
        csvReport = result.report
        isCSVReportExpanded = false
        pendingImportData = nil
        pendingImportPreview = nil
        refreshData()
    }

    private func chooseWhaleCSVForInspection() {
        guard !isImportingCSV else { return }
        let panel = NSOpenPanel()
        panel.title = "CSV 실패 원인 확인 (저장 안 함)"
        panel.message = "원인만 확인할 브라우저 비밀번호 CSV 파일을 선택하세요. 계정은 저장되거나 변경되지 않습니다."
        panel.prompt = "검사"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                await inspectWhaleCSVFile(from: url)
            }
        }
    }

    private func inspectWhaleCSVFile(from url: URL) async {
        guard !isImportingCSV else { return }
        isImportingCSV = true
        defer { isImportingCSV = false }
        do {
            let data = try Data(contentsOf: url)
            let report = SiteCredentialStore.inspectWhaleCSV(data)
            csvReport = report
            isCSVReportExpanded = !report.failures.isEmpty
            noticeMessage = ""
        } catch {
            noticeMessage = "CSV 파일을 읽지 못했습니다. 파일이 이동되었거나 접근할 수 없는지 확인해 주세요."
        }
    }

    private func whaleCSVConfirmationMessage(_ preview: WhaleCSVImportPreview) -> String {
        var lines = [
            "CSV 데이터 행 \(preview.totalRowCount)개 중 새 계정 \(preview.newAccountCount)개를 macOS 키체인에 추가합니다."
        ]
        if preview.duplicateExistingCount > 0 {
            lines.append("이미 저장된 계정과 겹치는 \(preview.duplicateExistingCount)개 행은 비밀번호를 덮어쓰지 않고 제외합니다.")
        }
        if preview.duplicateInFileCount > 0 {
            lines.append("CSV 안에서 중복되는 \(preview.duplicateInFileCount)개 행도 첫 항목만 남기고 제외합니다.")
        }
        if preview.invalidRowCount > 0 {
            lines.append("웹 URL이 아니거나 아이디·비밀번호가 비어 있는 \(preview.invalidRowCount)개 행은 실패로 집계합니다.")
        }
        lines.append("사이트 주소·아이디·비밀번호만 키체인에 가져오며, 메모(Notes)·인증코드(OTPAuth) 등 부가 정보는 제외됩니다.")
        lines.append("기존 계정, 자동 로그인 설정, 비밀번호는 기존 값 그대로 유지됩니다. 하나 계정 사이트 계정 동기화가 켜져 있다면 새로 가져온 계정은 다음 동기화에 포함될 수 있습니다.")
        lines.append("가져온 뒤에도 원본 CSV 파일은 그대로 유지됩니다. 보안상 확인 후 직접 안전하게 삭제하시길 권고합니다.")
        return lines.joined(separator: "\n")
    }

    private func whaleCSVImportSummaryMessage(_ summary: WhaleCSVImportSummary) -> String {
        var parts = ["전체 \(summary.totalRowCount)개 행"]
        parts.append("성공 \(summary.successCount)개")
        if summary.duplicateExistingCount > 0 {
            parts.append("기존 계정 중복 제외 \(summary.duplicateExistingCount)개")
        }
        if summary.duplicateInFileCount > 0 {
            parts.append("CSV 내 중복 제외 \(summary.duplicateInFileCount)개")
        }
        if summary.failedCount > 0 {
            parts.append("실패 \(summary.failedCount)개")
        }
        let counts = parts.joined(separator: " · ")
        if summary.successCount == 0 {
            return "가져오기 결과: \(counts). 새로 추가된 계정이 없습니다. 원본 CSV 파일은 그대로 유지됩니다."
        }
        return "가져오기 결과: \(counts). 원본 CSV 파일은 그대로 유지됩니다. 보안상 확인 후 직접 안전하게 삭제하시길 권고합니다."
    }

    private func loadSelectedCredential() {
        clearRevealedPassword()
        guard !currentOrigin.isEmpty, !selectedUsername.isEmpty else {
            usernameInput = ""
            passwordInput = ""
            return
        }
        usernameInput = selectedUsername
        // Do not read Keychain on picker selection. Blank replacement field; retain prior password on explicit save if blank.
        passwordInput = ""
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Picker("", selection: $selectedTab) {
                    ForEach(ManagementTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 180)

                Spacer(minLength: 8)

                if authSession.isUnlocked {
                    Button {
                        lockCurrentWindowSession()
                    } label: {
                        Label("다시 잠금", systemImage: "lock.fill")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("현재 창 비밀번호 인증 다시 잠금")
                }
            }

            searchFieldView
                .onSubmit {
                    if selectedTab == .settings,
                       !accountSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        selectedTab = .passwords
                    }
                }
                .onChange(of: accountSearchText) { _ in
                    let visibleSet = Set(filteredSavedOrigins)
                    selectedOriginsForBulkDelete = selectedOriginsForBulkDelete.intersection(visibleSet)
                }

            if selectedTab == .passwords {
                passwordsTabContent
            } else {
                settingsTabContent
            }
        }
        .padding(18)
        .frame(maxWidth: 1080, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            WindowAuthAnchorView { window in
                authSession.attach(window: window)
            }
            .frame(width: 0, height: 0)
        )
        .onChange(of: selectedTab) { _ in
            invalidatePendingAuthentication()
            clearRevealedPassword()
            cancelEditing()
            isAddingAccount = false
        }
        .onChange(of: selectedSiteOrigin) { _ in
            invalidatePendingAuthentication()
            clearRevealedPassword()
            cancelEditing()
            isAddingAccount = false
        }
        .onAppear {
            let initialURL = model.popupCommittedURL ?? model.currentURL
            if let canon = SiteCredentialStore.canonicalOrigin(for: initialURL) {
                currentOrigin = canon
                let accts = SiteCredentialStore.accounts(forOrigin: canon)
                selectedUsername = accts.first ?? ""
                loadSelectedCredential()
            }
            refreshData()
        }
        .onDisappear {
            invalidatePendingAuthentication()
            clearRevealedPassword()
            cancelEditing()
            isAddingAccount = false
            newOriginInput = ""
            newUsernameInput = ""
            newPasswordInput = ""
            usernameInput = ""
            passwordInput = ""
            showImportConfirmation = false
            pendingImportData = nil
            pendingImportPreview = nil
            isImportingCSV = false
            csvReport = nil
            isCSVReportExpanded = false
            noticeMessage = ""
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in
            dismissRevealedSecret()
        }
        .onReceive(NotificationCenter.default.publisher(for: SiteCredentialStore.didSyncNotification)) { _ in
            refreshData()
        }
        .onChange(of: usernameInput) { _ in
            clearRevealedPassword()
        }
        .onChange(of: passwordInput) { _ in
            clearRevealedPassword()
        }
        .alert("계정 덮어쓰기 확인", isPresented: $showOverwriteAlert) {
            Button("덮어쓰기", role: .destructive) {
                performSave(replacing: true)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("이미 존재하는 계정(\(usernameInput))입니다. 비밀번호를 새로 덮어쓰시겠습니까?")
        }
        .alert("계정 삭제 확인", isPresented: $showDeleteAlert) {
            Button("삭제", role: .destructive) {
                performDelete(origin: targetOriginToDelete, username: targetUserToDelete)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("\(targetOriginToDelete) 사이트의 계정 '\(targetUserToDelete)'을(를) 삭제하시겠습니까?")
        }
        .alert(siteDeleteAlertTitle, isPresented: $showSiteDeleteAlert) {
            Button("삭제", role: .destructive) {
                let snapshot = pendingSiteDeleteTargets
                pendingSiteDeleteTargets = []
                authenticateAndPerformSiteDelete(targets: snapshot)
            }
            Button("취소", role: .cancel) {
                pendingSiteDeleteTargets = []
            }
        } message: {
            Text(siteDeleteAlertMessage)
        }
        .alert("선택한 사이트 열기", isPresented: $showBulkOpenAlert) {
            Button("열기") {
                let urls = pendingOriginsToOpen
                pendingOriginsToOpen = []
                openSitesInternally(urls)
            }
            Button("취소", role: .cancel) {
                pendingOriginsToOpen = []
            }
        } message: {
            Text("선택한 \(pendingOriginsToOpen.count)개 사이트를 한툴 새 탭으로 여시겠습니까?")
        }
        .alert("계정 아이디 변경 확인", isPresented: $showRenameAlert) {
            Button("변경", role: .destructive) {
                performRename()
            }
            Button("취소", role: .cancel) {}
        } message: {
            let cleanNew = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
            Text("기존 아이디 '\(selectedUsername)'을(를) 새 아이디 '\(cleanNew)'(으)로 변경하시겠습니까?")
        }
        .alert("브라우저 비밀번호 가져오기", isPresented: $showImportConfirmation) {
            Button("가져오기") {
                confirmWhaleCSVImport()
            }
            .disabled(pendingImportPreview?.newAccountCount == 0)
            Button("취소", role: .cancel) {
                showImportConfirmation = false
                pendingImportData = nil
                pendingImportPreview = nil
            }
        } message: {
            if let preview = pendingImportPreview {
                Text(whaleCSVConfirmationMessage(preview))
                    .font(.caption)
            }
        }
    }

    @ViewBuilder
    private var passwordsTabContent: some View {
        if let siteOrigin = selectedSiteOrigin {
            siteDetailView(for: siteOrigin)
        } else {
            siteListView
        }
    }

    private var siteListView: some View {
        let trimmedQuery = accountSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedQuery.isEmpty
        let totalCount = savedOrigins.count
        let filteredList = filteredSavedOrigins
        let filteredCount = filteredList.count
        let visibleSelected = filteredList.filter { selectedOriginsForBulkDelete.contains($0) }
        let allFilteredSelected = !filteredList.isEmpty && visibleSelected.count == filteredCount
        let partiallySelected = !visibleSelected.isEmpty && visibleSelected.count < filteredCount

        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Button("추가") {
                        openAddAccount(prefillOrigin: "")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)

                    Button("브라우저 비밀번호 가져오기") {
                        chooseWhaleCSVFile()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isImportingCSV)

                    Button("CSV 실패 원인 확인") {
                        chooseWhaleCSVForInspection()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(isImportingCSV)

                    Button {
                        showCSVHelpPopover.toggle()
                    } label: {
                        Image(systemName: "questionmark.circle")
                            .font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("CSV 가져오기 도움말")
                    .popover(isPresented: $showCSVHelpPopover, arrowEdge: .bottom) {
                        Text("Chrome·웨일·Edge·Firefox·Safari(암호 앱) 등에서 비밀번호를 CSV로 내보낸 뒤 '브라우저 비밀번호 가져오기'로 선택하세요.")
                            .font(.caption)
                            .foregroundColor(palette.textColor)
                            .padding(12)
                            .frame(width: 280, alignment: .leading)
                    }

                    Spacer(minLength: 0)
                }

                HStack(spacing: 8) {
                    Button("선택 열기") {
                        requestOpenSites(origins: visibleSelected)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(visibleSelected.isEmpty)

                    Button("선택 삭제", role: .destructive) {
                        requestBulkSiteDelete(origins: visibleSelected)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(visibleSelected.isEmpty)

                    Button("선택 해제") {
                        selectedOriginsForBulkDelete.removeAll()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(visibleSelected.isEmpty)

                    Spacer(minLength: 0)
                }
            }

            if isAddingAccount {
                addAccountCardView(lockedOrigin: nil)
            }

            if let report = csvReport {
                csvReportBannerView(report)
            }

            if !noticeMessage.isEmpty {
                Text(noticeMessage)
                    .font(.caption)
                    .foregroundColor(palette.accentColor)
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Button {
                        let filteredSet = Set(filteredList)
                        if allFilteredSelected {
                            selectedOriginsForBulkDelete.subtract(filteredSet)
                        } else {
                            selectedOriginsForBulkDelete.formUnion(filteredSet)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: allFilteredSelected ? "checkmark.square.fill" : (partiallySelected ? "minus.square.fill" : "square"))
                                .font(.subheadline)
                                .foregroundColor((allFilteredSelected || partiallySelected) ? palette.accentColor : .secondary)
                                .frame(width: 22, height: 22, alignment: .center)
                            Text(isSearching ? "검색 결과 전체 선택" : "전체 선택")
                                .font(.caption.bold())
                                .foregroundColor(filteredList.isEmpty ? .secondary : palette.textColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(filteredList.isEmpty)
                    .accessibilityLabel(isSearching ? "검색 결과 전체 선택" : "전체 선택")

                    Spacer(minLength: 8)

                    if isSearching {
                        Text("검색 결과 \(filteredCount)개 사이트 (전체 \(totalCount)개) · 선택 \(visibleSelected.count)개")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("저장된 사이트 \(totalCount)개 · 선택 \(visibleSelected.count)개")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(palette.surfaceColor.opacity(0.6))

                Divider()

                if savedOrigins.isEmpty {
                    Text("저장된 계정이 없습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(20)
                } else if filteredList.isEmpty {
                    Text("검색 결과가 없습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(20)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(filteredList, id: \.self) { origin in
                                let accountCount = (accountsByOrigin[origin] ?? []).count
                                let isSelected = selectedOriginsForBulkDelete.contains(origin)
                                HStack(spacing: 6) {
                                    Button {
                                        if isSelected {
                                            selectedOriginsForBulkDelete.remove(origin)
                                        } else {
                                            selectedOriginsForBulkDelete.insert(origin)
                                        }
                                    } label: {
                                        Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                            .font(.subheadline)
                                            .foregroundColor(isSelected ? palette.accentColor : .secondary)
                                            .frame(width: 22, height: 22, alignment: .center)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(isSelected ? "\(origin) 선택 해제" : "\(origin) 선택")

                                    Button {
                                        selectedSiteOrigin = origin
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: "globe")
                                                .font(.subheadline)
                                                .foregroundColor(palette.accentColor)
                                                .frame(width: 20, alignment: .center)
                                            Text(origin)
                                                .font(.subheadline)
                                                .foregroundColor(palette.textColor)
                                                .fixedSize(horizontal: false, vertical: true)
                                            Spacer(minLength: 8)
                                            Text("계정 \(accountCount)개")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            Image(systemName: "chevron.right")
                                                .font(.caption)
                                                .foregroundStyle(.tertiary)
                                        }
                                        .padding(.vertical, 10)
                                        .padding(.trailing, 8)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .background(isSelected ? palette.accentColor.opacity(0.10) : Color.clear)
                                .contextMenu {
                                    Button("사이트 열기") {
                                        requestOpenSites(origins: [origin])
                                    }
                                    .disabled(validatedWebURL(for: origin) == nil)
                                    Button("삭제", role: .destructive) {
                                        requestSingleSiteDelete(origin: origin)
                                    }
                                }
                                Divider()
                            }
                        }
                    }
                    .frame(minHeight: 180, maxHeight: .infinity)
                }
            }
            .background(palette.surfaceColor)
            .cornerRadius(8)
        }
    }

    private var searchFieldView: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("사이트 주소 또는 아이디로 검색", text: $accountSearchText)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .frame(minWidth: 160, maxWidth: .infinity)
            if !accountSearchText.isEmpty {
                Button {
                    accountSearchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("검색어 지우기")
            }
        }
    }

    private func csvReportBannerView(_ report: WhaleCSVReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                let prefix = report.isReadOnlyInspection ? "재검사(저장 안 함)" : "가져오기"
                let successLabel = report.isReadOnlyInspection ? "추가 가능" : "성공"
                let failLabel = report.isReadOnlyInspection ? "오류" : "실패"
                Text("\(prefix): 전체 \(report.totalRowCount) · \(successLabel) \(report.successOrNewCount) · 기존 중복 \(report.duplicateExistingCount) · 파일 중복 \(report.duplicateInFileCount) · \(failLabel) \(report.failures.count)")
                    .font(.caption.bold())
                    .foregroundColor(palette.textColor)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button {
                    csvReport = nil
                    isCSVReportExpanded = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("CSV 결과 닫기")
            }

            if report.isReadOnlyInspection {
                Text("저장 없이 파일만 검사했습니다. 과거 키체인 저장 실패는 재검사에서 재현되지 않습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !report.failures.isEmpty {
                DisclosureGroup(
                    isExpanded: $isCSVReportExpanded,
                    content: {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(report.failuresByCategory, id: \.category.id) { group in
                                    VStack(alignment: .leading, spacing: 2) {
                                        let rowList = group.rowNumbers.filter { $0 > 0 }.map(String.init).joined(separator: ", ")
                                        Text("\(group.category.title) (\(group.rowNumbers.count)건)\(rowList.isEmpty ? "" : " — 행 \(rowList)")")
                                            .font(.caption.bold())
                                            .foregroundColor(palette.textColor)
                                        Text(group.category.resolution)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 150)
                    },
                    label: {
                        Text("실패 원인별 상세 및 해결 방법 (\(report.failures.count)건)")
                            .font(.caption)
                            .foregroundColor(palette.accentColor)
                    }
                )
            }
        }
        .padding(8)
        .background(palette.surfaceColor)
        .cornerRadius(6)
    }

    private enum AccountTableLayout {
        static let spacing: CGFloat = 8
        static let usernameWidth: CGFloat = 260
        static let copyUsernameWidth: CGFloat = 36
        static let passwordWidth: CGFloat = 200
        static let revealWidth: CGFloat = 36
        static let copyPasswordWidth: CGFloat = 36
        static let autoLoginWidth: CGFloat = 96
        static let editWidth: CGFloat = 52
        static let deleteWidth: CGFloat = 52
    }

    private func siteDetailView(for origin: String) -> some View {
        let allAccounts = accountsByOrigin[origin] ?? []
        let query = accountSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let originMatchesQuery = !query.isEmpty && origin.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        let filteredAccounts: [String] = {
            if query.isEmpty || originMatchesQuery {
                return allAccounts
            }
            return allAccounts.filter {
                $0.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }()
        let otherMatchingCount = query.isEmpty ? 0 : filteredSavedOrigins.filter { $0 != origin }.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    selectedSiteOrigin = nil
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.caption.bold())
                        Text("뒤로가기")
                            .font(.caption.bold())
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if validatedWebURL(for: origin) != nil {
                    Button {
                        requestOpenSites(origins: [origin])
                    } label: {
                        HStack(spacing: 4) {
                            Text(origin)
                                .font(.headline)
                                .foregroundColor(palette.textColor)
                                .fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption)
                        }
                    }
                    .buttonStyle(.link)
                } else {
                    Text(origin)
                        .font(.headline)
                        .foregroundColor(palette.textColor)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer()

                if otherMatchingCount > 0 {
                    Button("다른 사이트 \(otherMatchingCount)개 보기") {
                        selectedSiteOrigin = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("추가") {
                    openAddAccount(prefillOrigin: origin)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if isAddingAccount {
                addAccountCardView(lockedOrigin: origin)
            }

            if !noticeMessage.isEmpty {
                Text(noticeMessage)
                    .font(.caption)
                    .foregroundColor(palette.accentColor)
            }

            Divider()

            if allAccounts.isEmpty {
                Text("이 사이트에 저장된 계정이 없습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(12)
                Spacer()
            } else if filteredAccounts.isEmpty {
                VStack(spacing: 8) {
                    Text("'\(query)'에 해당하는 계정이 이 사이트에 없습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("전체 사이트 목록에서 '\(query)' 검색") {
                        selectedSiteOrigin = nil
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(12)
                Spacer()
            } else {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .center, spacing: AccountTableLayout.spacing) {
                            Text("아이디")
                                .frame(width: AccountTableLayout.usernameWidth, alignment: .leading)
                            Text("복사")
                                .frame(width: AccountTableLayout.copyUsernameWidth, alignment: .center)
                            Text("비밀번호")
                                .frame(width: AccountTableLayout.passwordWidth, alignment: .leading)
                            Text("보기")
                                .frame(width: AccountTableLayout.revealWidth, alignment: .center)
                            Text("복사")
                                .frame(width: AccountTableLayout.copyPasswordWidth, alignment: .center)
                            Text("자동 로그인")
                                .frame(width: AccountTableLayout.autoLoginWidth, alignment: .center)
                            Text("수정")
                                .frame(width: AccountTableLayout.editWidth, alignment: .center)
                            Text("삭제")
                                .frame(width: AccountTableLayout.deleteWidth, alignment: .center)
                        }
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(palette.surfaceColor.opacity(0.6))

                        Divider()

                        ForEach(filteredAccounts, id: \.self) { acct in
                            accountCardView(origin: origin, account: acct)
                            Divider()
                        }
                    }
                    .background(palette.surfaceColor)
                    .cornerRadius(8)
                }
                .frame(minHeight: 180, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func accountCardView(origin: String, account: String) -> some View {
        let rowKey = "\(origin)\0\(account)"
        let isRevealed = (revealedAccountKey == rowKey && revealedPasswordText != nil)

        if editingOrigin == origin && editingOriginalUser == account {
            VStack(alignment: .leading, spacing: 10) {
                Text("계정 수정").font(.subheadline.bold())
                HStack(spacing: 8) {
                    TextField("아이디 또는 이메일", text: $usernameInput)
                        .textFieldStyle(.roundedBorder)
                    SecureField("비밀번호 (비워두면 기존 유지)", text: $passwordInput)
                        .textFieldStyle(.roundedBorder)
                }
                HStack {
                    Spacer()
                    Button("취소") {
                        cancelEditing()
                    }
                    Button("저장") {
                        performEditSave()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(12)
            .background(palette.accentColor.opacity(0.06))
        } else {
            HStack(alignment: .center, spacing: AccountTableLayout.spacing) {
                Text(account)
                    .font(.subheadline)
                    .foregroundColor(palette.textColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: AccountTableLayout.usernameWidth, alignment: .leading)

                Button {
                    copyUsernameToPasteboard(account)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .frame(width: AccountTableLayout.copyUsernameWidth, alignment: .center)
                .accessibilityLabel("\(origin)의 \(account) 아이디 복사")

                VStack(alignment: .leading, spacing: 2) {
                    if isRevealed, let revealed = revealedPasswordText {
                        Text(revealed)
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundColor(palette.textColor)
                            .textSelection(.disabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("10초 후 자동 숨김")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        Text("••••••••")
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: AccountTableLayout.passwordWidth, alignment: .leading)

                Button {
                    if isRevealed {
                        clearRevealedPassword()
                    } else {
                        requestRevealPassword(origin: origin, account: account)
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isAuthenticating)
                .frame(width: AccountTableLayout.revealWidth, alignment: .center)
                .accessibilityLabel(isRevealed ? "\(origin)의 \(account) 비밀번호 숨기기" : "\(origin)의 \(account) 비밀번호 보기")

                Button {
                    if isRevealed, let revealed = revealedPasswordText {
                        copyPasswordToPasteboard(revealed)
                    } else {
                        authenticateAndCopyPassword(origin: origin, account: account)
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isAuthenticating)
                .frame(width: AccountTableLayout.copyPasswordWidth, alignment: .center)
                .accessibilityLabel("\(origin)의 \(account) 비밀번호 복사")

                Toggle("", isOn: autoLoginBinding(origin: origin, username: account))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .frame(width: AccountTableLayout.autoLoginWidth, alignment: .center)
                    .accessibilityLabel("\(origin)의 \(account) 자동 로그인")

                Button("수정") {
                    clearRevealedPassword()
                    startEditing(origin: origin, account: account)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .frame(width: AccountTableLayout.editWidth, alignment: .center)

                Button("삭제", role: .destructive) {
                    clearRevealedPassword()
                    targetOriginToDelete = origin
                    targetUserToDelete = account
                    showDeleteAlert = true
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .frame(width: AccountTableLayout.deleteWidth, alignment: .center)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private func accountCardLeftColumn(origin: String, account: String, isRevealed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("아이디")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
                Text(account)
                    .font(.subheadline)
                    .foregroundColor(palette.textColor)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    copyUsernameToPasteboard(account)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .accessibilityLabel("\(origin)의 \(account) 아이디 복사")
            }

            HStack(spacing: 6) {
                Text("비밀번호")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .frame(width: 52, alignment: .leading)
                if isRevealed, let revealed = revealedPasswordText {
                    Text(revealed)
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundColor(palette.textColor)
                        .textSelection(.disabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("••••••••••••")
                        .font(.system(.subheadline, design: .monospaced))
                        .foregroundStyle(.secondary)
                }

                Button {
                    if isRevealed {
                        clearRevealedPassword()
                    } else {
                        requestRevealPassword(origin: origin, account: account)
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isAuthenticating)
                .accessibilityLabel(isRevealed ? "\(origin)의 \(account) 비밀번호 숨기기" : "\(origin)의 \(account) 비밀번호 보기")

                Button {
                    if isRevealed, let revealed = revealedPasswordText {
                        copyPasswordToPasteboard(revealed)
                    } else {
                        authenticateAndCopyPassword(origin: origin, account: account)
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isAuthenticating)
                .accessibilityLabel("\(origin)의 \(account) 비밀번호 복사")

                if isRevealed {
                    Text("10초 후 자동 숨김")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func accountCardRightColumn(origin: String) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            if let url = URL(string: origin) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    HStack(spacing: 4) {
                        Text(origin)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                    }
                }
                .buttonStyle(.link)
            } else {
                Text(origin)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func addAccountCardView(lockedOrigin: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("새 계정 추가").font(.subheadline.bold())
            if let locked = lockedOrigin {
                HStack {
                    Text("사이트 주소:").font(.caption.bold())
                    Text(locked).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                TextField("사이트 주소 (예: https://example.com)", text: $newOriginInput)
                    .textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 8) {
                TextField("아이디 또는 이메일", text: $newUsernameInput)
                    .textFieldStyle(.roundedBorder)
                SecureField("비밀번호", text: $newPasswordInput)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("취소") {
                    isAddingAccount = false
                    newOriginInput = ""
                    newUsernameInput = ""
                    newPasswordInput = ""
                }
                Button("저장") {
                    performNewAccountSave(lockedOrigin: lockedOrigin)
                }
                .buttonStyle(.borderedProminent)
                .disabled(newUsernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newPasswordInput.isEmpty || ((lockedOrigin ?? newOriginInput).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding(10)
        .background(palette.surfaceColor)
        .cornerRadius(8)
    }

    private var settingsTabContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("• HTTP·HTTPS 사이트 주소(포트 포함)별로 계정을 macOS 키체인에 안전하게 저장합니다.")
                    Text("• 웨일 브라우저의 공식 내보내기 CSV를 선택해 여러 계정을 추가할 수 있습니다. 파일은 외부로 전송되지 않으며 기존에 저장된 계정은 덮어쓰지 않습니다.")
                    Text("• 지원되는 양식에서 사용자가 로그인/제출한 후 저장을 제안할 수 있으며, 사용자 동의 없이 임의로 저장하지 않습니다.")
                    Text("• 자동 로그인은 기본적으로 꺼져 있으며, 켠 계정만 일반 브라우저 탭에서 2차 인증·보안문자가 없는 로그인 화면일 때 자동으로 채우고 제출합니다.")
                    Text("• 비밀번호 보기·복사·수정 시 macOS 본인인증이 필요하며, 10초 후 또는 화면 전환·앱 비활성 시 자동 숨김 처리됩니다. 복사된 비밀번호는 60초 후 클립보드에서 자동으로 지워집니다.")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Divider()

                if !currentOrigin.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("현재 사이트: \(currentOrigin)").font(.subheadline.bold())

                        let currentAccounts = accountsByOrigin[currentOrigin] ?? []
                        if !currentAccounts.isEmpty {
                            HStack {
                                Text("계정 선택:").font(.caption.bold())
                                Picker("계정 선택", selection: $selectedUsername) {
                                    ForEach(currentAccounts, id: \.self) { acct in
                                        Text(acct).tag(acct)
                                    }
                                }
                                .pickerStyle(.menu)
                                .onChange(of: selectedUsername) { _ in
                                    loadSelectedCredential()
                                }
                            }
                        }

                        HStack(spacing: 8) {
                            TextField("아이디 또는 이메일", text: $usernameInput)
                                .textFieldStyle(.roundedBorder)
                            SecureField("비밀번호 (변경 시 입력)", text: $passwordInput)
                                .textFieldStyle(.roundedBorder)

                            Button("저장/변경") {
                                let cleanUser = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                                let existing = SiteCredentialStore.accounts(forOrigin: currentOrigin)
                                if existing.contains(cleanUser) {
                                    showOverwriteAlert = true
                                } else {
                                    performSave(replacing: false)
                                }
                            }
                            .disabled(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (passwordInput.isEmpty && !currentAccounts.contains(usernameInput.trimmingCharacters(in: .whitespacesAndNewlines))))

                            let cleanNewName = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            Button("아이디 변경") {
                                showRenameAlert = true
                            }
                            .disabled(cleanNewName.isEmpty || selectedUsername.isEmpty || cleanNewName == selectedUsername || !currentAccounts.contains(selectedUsername) || currentAccounts.contains(cleanNewName))
                        }

                        if !currentAccounts.isEmpty {
                            if !selectedUsername.isEmpty && currentAccounts.contains(selectedUsername) {
                                Toggle("자동 로그인 (페이지 열릴 때 자동 제출)", isOn: autoLoginBinding(origin: currentOrigin, username: selectedUsername))
                                    .font(.caption)
                                    .toggleStyle(.checkbox)
                            }
                            HStack {
                                Button("현재 페이지에 지금 채우기") {
                                    performAutofill(origin: currentOrigin, username: selectedUsername.isEmpty ? usernameInput : selectedUsername)
                                }
                                .buttonStyle(.borderedProminent)
                                .disabled(selectedUsername.isEmpty && usernameInput.isEmpty)

                                Button("계정 삭제", role: .destructive) {
                                    let userDel = selectedUsername.isEmpty ? usernameInput : selectedUsername
                                    guard !userDel.isEmpty else { return }
                                    targetOriginToDelete = currentOrigin
                                    targetUserToDelete = userDel
                                    showDeleteAlert = true
                                }
                            }
                        } else if let firstOffered = SiteCredentialStore.offeredAccounts(forPageOrigin: currentOrigin).first {
                            HStack {
                                Button("현재 페이지에 지금 채우기 (\(firstOffered.username))") {
                                    performAutofill(origin: firstOffered.storageOrigin, username: firstOffered.username)
                                }
                                .buttonStyle(.borderedProminent)
                            }
                        }
                    }
                    .padding(10)
                    .background(palette.surfaceColor)
                    .cornerRadius(8)
                } else {
                    Text("HTTP·HTTPS 페이지가 열려 있을 때 현재 사이트 계정을 저장할 수 있습니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if !noticeMessage.isEmpty {
                    Text(noticeMessage)
                        .font(.caption)
                        .foregroundColor(palette.accentColor)
                }
            }
        }
    }

    private func openAddAccount(prefillOrigin: String) {
        clearRevealedPassword()
        cancelEditing()
        newOriginInput = prefillOrigin
        newUsernameInput = ""
        newPasswordInput = ""
        isAddingAccount = true
    }

    private func performNewAccountSave(lockedOrigin: String?) {
        let rawOrigin = (lockedOrigin ?? newOriginInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawOrigin),
              let canonical = SiteCredentialStore.canonicalOrigin(for: url) else {
            noticeMessage = "올바른 HTTP 또는 HTTPS 사이트 주소를 입력해 주세요."
            return
        }
        let cleanUser = newUsernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, !newPasswordInput.isEmpty else {
            noticeMessage = "아이디와 비밀번호를 모두 입력해 주세요."
            return
        }
        if SiteCredentialStore.accounts(forOrigin: canonical).contains(cleanUser) {
            noticeMessage = "이미 저장된 계정입니다. 기존 계정은 덮어쓰지 않습니다."
            return
        }
        if SiteCredentialStore.save(origin: canonical, username: cleanUser, password: newPasswordInput, replacing: false) {
            model.appModel?.autoLoginSettingsRevision &+= 1
            newOriginInput = ""
            newUsernameInput = ""
            newPasswordInput = ""
            isAddingAccount = false
            noticeMessage = "새 계정을 키체인에 저장했습니다."
            refreshData()
        } else {
            noticeMessage = "계정 저장에 실패했습니다."
        }
    }

    private func copyUsernameToPasteboard(_ username: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(username, forType: .string) {
            noticeMessage = "아이디를 클립보드에 복사했습니다."
        } else {
            noticeMessage = "클립보드 복사에 실패했습니다."
        }
    }

    private func startEditing(origin: String, account: String) {
        editSessionID = UUID()
        editingOrigin = origin
        editingOriginalUser = account
        usernameInput = account
        passwordInput = ""
    }

    private func cancelEditing() {
        editSessionID = nil
        editingOrigin = nil
        editingOriginalUser = ""
        passwordInput = ""
        loadSelectedCredential()
    }

    private func performEditSave() {
        clearRevealedPassword()
        guard let origin = editingOrigin, let capturedEditSessionID = editSessionID else { return }
        let cleanOld = editingOriginalUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNew.isEmpty else {
            noticeMessage = "아이디를 입력해 주세요."
            return
        }

        if passwordInput.isEmpty {
            authenticateWithDeviceOwner(reason: "계정 수정을 위해 기존 비밀번호를 확인합니다.") { success in
                guard success else { return }
                guard self.editSessionID == capturedEditSessionID,
                      self.editingOrigin == origin,
                      self.editingOriginalUser.trimmingCharacters(in: .whitespacesAndNewlines) == cleanOld else {
                    return
                }
                guard SiteCredentialStore.accounts(forOrigin: origin).contains(cleanOld),
                      let prior = SiteCredentialStore.read(origin: origin, username: cleanOld) else {
                    self.noticeMessage = "기존 계정 정보를 읽지 못했습니다."
                    return
                }
                self.commitEditSave(origin: origin, cleanOld: cleanOld, cleanNew: cleanNew, passToSave: prior.password)
            }
        } else {
            commitEditSave(origin: origin, cleanOld: cleanOld, cleanNew: cleanNew, passToSave: passwordInput)
        }
    }

    private func commitEditSave(origin: String, cleanOld: String, cleanNew: String, passToSave: String) {
        let existingAccounts = SiteCredentialStore.accounts(forOrigin: origin)
        guard existingAccounts.contains(cleanOld) else {
            noticeMessage = "기존 계정 정보를 찾을 수 없습니다."
            return
        }
        guard !passToSave.isEmpty else {
            noticeMessage = "비밀번호를 확인할 수 없습니다."
            return
        }

        if cleanOld == cleanNew {
            if SiteCredentialStore.save(origin: origin, username: cleanNew, password: passToSave, replacing: true) {
                model.appModel?.clearAutoLoginFailure(storageOrigin: origin, username: cleanNew)
                model.appModel?.autoLoginSettingsRevision &+= 1
                if origin == currentOrigin && selectedUsername == cleanOld {
                    selectedUsername = cleanNew
                }
                noticeMessage = "계정 정보를 수정했습니다."
                cancelEditing()
                refreshData()
            } else {
                noticeMessage = "계정 정보 수정에 실패했습니다."
            }
        } else {
            if existingAccounts.contains(cleanNew) {
                noticeMessage = "이미 존재하는 아이디입니다."
                return
            }
            if SiteCredentialStore.replace(origin: origin, oldUsername: cleanOld, username: cleanNew, password: passToSave) {
                model.appModel?.clearAutoLoginFailure(storageOrigin: origin, username: cleanOld)
                model.appModel?.clearAutoLoginFailure(storageOrigin: origin, username: cleanNew)
                model.appModel?.autoLoginSettingsRevision &+= 1
                if origin == currentOrigin && selectedUsername == cleanOld {
                    selectedUsername = cleanNew
                    usernameInput = cleanNew
                }
                noticeMessage = "계정 정보를 수정했습니다."
                cancelEditing()
                refreshData()
            } else {
                noticeMessage = "계정 정보 수정에 실패했습니다."
            }
        }
    }

    private func performRename() {
        clearRevealedPassword()
        let cleanOld = selectedUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty, cleanOld != cleanNew else {
            noticeMessage = "변경할 새 아이디를 올바르게 입력해 주세요."
            return
        }

        var passToSave = passwordInput
        if passToSave.isEmpty {
            guard let prior = SiteCredentialStore.read(origin: currentOrigin, username: cleanOld) else {
                noticeMessage = "기존 계정 정보를 읽을 수 없습니다."
                return
            }
            passToSave = prior.password
        }
        guard !passToSave.isEmpty else {
            noticeMessage = "비밀번호를 확인할 수 없습니다."
            return
        }

        if SiteCredentialStore.replace(origin: currentOrigin, oldUsername: cleanOld, username: cleanNew, password: passToSave) {
            model.appModel?.clearAutoLoginFailure(storageOrigin: currentOrigin, username: cleanOld)
            model.appModel?.clearAutoLoginFailure(storageOrigin: currentOrigin, username: cleanNew)
            model.appModel?.autoLoginSettingsRevision &+= 1
            selectedUsername = cleanNew
            usernameInput = cleanNew
            passwordInput = ""
            noticeMessage = "아이디를 성공적으로 변경했습니다."
            refreshData()
        } else {
            noticeMessage = "아이디 변경에 실패했습니다."
        }
    }

    private func performSave(replacing: Bool) {
        clearRevealedPassword()
        let cleanUser = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        var passToSave = passwordInput
        if passToSave.isEmpty {
            // Retain prior password only after explicit save
            if let prior = SiteCredentialStore.read(origin: currentOrigin, username: cleanUser) {
                passToSave = prior.password
            }
        }
        guard !passToSave.isEmpty else {
            noticeMessage = "비밀번호를 입력해 주세요."
            return
        }

        if SiteCredentialStore.save(origin: currentOrigin, username: cleanUser, password: passToSave, replacing: replacing) {
            model.appModel?.clearAutoLoginFailure(storageOrigin: currentOrigin, username: cleanUser)
            model.appModel?.autoLoginSettingsRevision &+= 1
            selectedUsername = cleanUser
            passwordInput = ""
            noticeMessage = "키체인에 안전하게 저장했습니다."
            refreshData()
        } else {
            noticeMessage = "저장에 실패했습니다."
        }
    }

    private func performDelete(origin: String, username: String) {
        clearRevealedPassword()
        let status = SiteCredentialStore.delete(origin: origin, username: username)
        if status == errSecSuccess {
            model.appModel?.clearAutoLoginFailure(storageOrigin: origin, username: username)
            model.appModel?.autoLoginSettingsRevision &+= 1
            if origin == currentOrigin && username == selectedUsername {
                usernameInput = ""
                passwordInput = ""
                selectedUsername = ""
            }
            refreshData()
            noticeMessage = "삭제했습니다."
        } else {
            noticeMessage = "삭제에 실패했습니다. (OSStatus \(status))"
        }
    }

    private func requestSingleSiteDelete(origin: String) {
        let accounts = SiteCredentialStore.accounts(forOrigin: origin)
        guard !accounts.isEmpty else {
            refreshData()
            return
        }
        pendingSiteDeleteTargets = [SiteDeleteTarget(origin: origin, usernames: accounts)]
        siteDeleteAlertTitle = "사이트 계정 삭제 확인"
        siteDeleteAlertMessage = "\(origin) 사이트의 계정 \(accounts.count)개를 모두 삭제하시겠습니까? 이 작업은 되돌릴 수 없습니다."
        showSiteDeleteAlert = true
    }

    private func requestBulkSiteDelete(origins: [String]) {
        let targets: [SiteDeleteTarget] = origins.compactMap { origin in
            let accounts = SiteCredentialStore.accounts(forOrigin: origin)
            guard !accounts.isEmpty else { return nil }
            return SiteDeleteTarget(origin: origin, usernames: accounts)
        }
        guard !targets.isEmpty else {
            refreshData()
            return
        }
        let totalAccounts = targets.reduce(0) { $0 + $1.usernames.count }
        pendingSiteDeleteTargets = targets
        siteDeleteAlertTitle = "선택한 사이트 계정 삭제 확인"
        if targets.count == 1, let only = targets.first {
            siteDeleteAlertMessage = "\(only.origin) 사이트의 계정 \(totalAccounts)개를 모두 삭제하시겠습니까? 이 작업은 되돌릴 수 없습니다."
        } else {
            siteDeleteAlertMessage = "선택한 \(targets.count)개 사이트의 계정 총 \(totalAccounts)개를 모두 삭제하시겠습니까? 이 작업은 되돌릴 수 없습니다."
        }
        showSiteDeleteAlert = true
    }

    private func authenticateAndPerformSiteDelete(targets: [SiteDeleteTarget]) {
        guard !targets.isEmpty else { return }
        guard checkCurrentConsoleUserIsAdmin() else {
            noticeMessage = "관리자 권한이 있는 사용자만 계정을 삭제할 수 있습니다."
            return
        }
        authenticateWithDeviceOwner(reason: "선택한 사이트의 계정을 삭제합니다.") { success in
            guard success else { return }
            self.performSnapshotSiteDelete(targets: targets)
        }
    }

    private func performSnapshotSiteDelete(targets: [SiteDeleteTarget]) {
        clearRevealedPassword()
        var deletedCount = 0
        var failedCount = 0
        var lastErrorStatus: OSStatus = errSecSuccess

        for target in targets {
            for username in target.usernames {
                let status = SiteCredentialStore.delete(origin: target.origin, username: username)
                if status == errSecSuccess {
                    deletedCount += 1
                    model.appModel?.clearAutoLoginFailure(storageOrigin: target.origin, username: username)
                    model.appModel?.autoLoginSettingsRevision &+= 1
                    if target.origin == currentOrigin && username == selectedUsername {
                        usernameInput = ""
                        passwordInput = ""
                        selectedUsername = ""
                    }
                } else {
                    failedCount += 1
                    lastErrorStatus = status
                }
            }
            if SiteCredentialStore.accounts(forOrigin: target.origin).isEmpty {
                selectedOriginsForBulkDelete.remove(target.origin)
            }
        }

        refreshData()
        if failedCount > 0 {
            if deletedCount > 0 {
                noticeMessage = "일부 계정 삭제에 실패했습니다. (성공 \(deletedCount)개, 실패 \(failedCount)개, OSStatus \(lastErrorStatus))"
            } else {
                noticeMessage = "계정 삭제에 실패했습니다. (OSStatus \(lastErrorStatus))"
            }
        } else if deletedCount > 0 {
            noticeMessage = "\(deletedCount)개 계정을 삭제했습니다."
        }
    }

    private func lockCurrentWindowSession() {
        invalidatePendingAuthentication()
        authSession.lock()
        clearRevealedPassword()
        noticeMessage = "현재 창의 비밀번호 인증을 다시 잠갔습니다."
    }

    private func performAutofill(origin: String, username: String) {
        guard let wv = model.webView else {
            model.notice = "웹뷰를 찾을 수 없습니다."
            model.appModel?.selectedTab = .browser
            return
        }

        let capturePopupCommittedURL = model.popupCommittedURL
        let captureGen = model.generation

        let isCurrent: () -> Bool = { [weak model, weak wv] in
            guard let m = model, let wv = wv, let app = m.appModel else { return false }
            guard m.popupCommittedURL == capturePopupCommittedURL else { return false }
            guard app.selectedTab == .browser, app.browser === m, m.webView === wv else { return false }
            guard m.generation == captureGen else { return false }
            return true
        }

        SiteAutofill.fill(
            in: wv,
            origin: origin,
            username: username,
            isCurrent: isCurrent
        ) { msg in
            model.notice = msg
        }
        model.appModel?.selectedTab = .browser
    }

    private func dismissRevealedSecret() {
        autoHideWorkItem?.cancel()
        autoHideWorkItem = nil
        revealedAccountKey = nil
        revealedPasswordText = nil
    }

    private func clearRevealedPassword() {
        dismissRevealedSecret()
    }

    private func checkCurrentConsoleUserIsAdmin() -> Bool {
        guard let adminGr = getgrnam("admin") else { return false }
        let adminGid = adminGr.pointee.gr_gid

        if getgid() == adminGid {
            return true
        }

        let groupCount = getgroups(0, nil)
        if groupCount > 0 {
            var groups = [gid_t](repeating: 0, count: Int(groupCount))
            let actualCount = getgroups(groupCount, &groups)
            if actualCount > 0 {
                for i in 0..<Int(actualCount) {
                    if groups[i] == adminGid {
                        return true
                    }
                }
            }
        }

        return false
    }

    private func invalidatePendingAuthentication() {
        authGeneration &+= 1
        activeAuthContext?.invalidate()
        activeAuthContext = nil
        isAuthenticating = false
    }

    private func authenticateWithDeviceOwner(reason: String, completion: @escaping (Bool) -> Void) {
        guard !isAuthenticating else { return }
        if let window = authSession.attachedWindow,
           WindowAuthRegistry.shared.isAuthenticated(window: window) {
            authSession.refreshStatus()
            completion(true)
            return
        }
        guard let window = authSession.attachedWindow, window.isVisible else {
            noticeMessage = "창 상태를 확인할 수 없어 본인인증을 진행할 수 없습니다."
            completion(false)
            return
        }
        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            noticeMessage = "macOS 본인인증을 사용할 수 없습니다."
            completion(false)
            return
        }
        let capturedAuthGen = authGeneration
        let capturedWindowGen = WindowAuthRegistry.shared.currentGeneration(for: window)
        WindowAuthRegistry.shared.entry(for: window).activeContext = context
        activeAuthContext = context
        isAuthenticating = true
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            DispatchQueue.main.async { [weak window] in
                guard self.authGeneration == capturedAuthGen else { return }
                self.activeAuthContext = nil
                self.isAuthenticating = false
                guard let window, window.isVisible else {
                    completion(false)
                    return
                }
                if success {
                    let marked = WindowAuthRegistry.shared.markAuthenticated(
                        window: window,
                        expectedGeneration: capturedWindowGen
                    )
                    self.authSession.refreshStatus()
                    if !marked {
                        completion(false)
                        return
                    }
                    completion(true)
                } else {
                    self.authSession.refreshStatus()
                    self.noticeMessage = "본인인증이 취소되었거나 실패했습니다."
                    completion(false)
                }
            }
        }
    }

    private func requestRevealPassword(origin: String, account: String) {
        clearRevealedPassword()

        guard checkCurrentConsoleUserIsAdmin() else {
            noticeMessage = "관리자 권한이 있는 사용자만 비밀번호를 확인할 수 있습니다."
            return
        }

        authenticateWithDeviceOwner(reason: "저장된 비밀번호를 확인합니다.") { success in
            guard success else { return }
            guard self.selectedTab == .passwords,
                  SiteCredentialStore.accounts(forOrigin: origin).contains(account),
                  let record = SiteCredentialStore.read(origin: origin, username: account) else {
                self.noticeMessage = "키체인에서 비밀번호를 읽지 못했습니다."
                return
            }

            let expectedKey = "\(origin)\0\(account)"
            self.revealedAccountKey = expectedKey
            self.revealedPasswordText = record.password
            self.noticeMessage = ""

            let workItem = DispatchWorkItem { [weak model] in
                _ = model
                if self.revealedAccountKey == expectedKey {
                    self.clearRevealedPassword()
                }
            }
            self.autoHideWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: workItem)
        }
    }

    private func authenticateAndCopyPassword(origin: String, account: String) {
        guard checkCurrentConsoleUserIsAdmin() else {
            noticeMessage = "관리자 권한이 있는 사용자만 비밀번호를 복사할 수 있습니다."
            return
        }

        authenticateWithDeviceOwner(reason: "저장된 비밀번호를 복사합니다.") { success in
            guard success else { return }
            guard self.selectedTab == .passwords,
                  SiteCredentialStore.accounts(forOrigin: origin).contains(account),
                  let record = SiteCredentialStore.read(origin: origin, username: account) else {
                self.noticeMessage = "키체인에서 비밀번호를 읽지 못했습니다."
                return
            }
            self.copyPasswordToPasteboard(record.password)
        }
    }

    private func copyPasswordToPasteboard(_ secret: String) {
        let item = NSPasteboardItem()
        let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

        guard item.setString(secret, forType: .string),
              item.setString("", forType: concealedType) else {
            noticeMessage = "클립보드 복사에 실패했습니다."
            return
        }

        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)

        guard pasteboard.writeObjects([item]) else {
            noticeMessage = "클립보드 복사에 실패했습니다."
            return
        }

        let capturedCount = pasteboard.changeCount
        noticeMessage = "비밀번호를 클립보드에 복사했습니다. (60초 후 자동 비움)"

        DispatchQueue.main.asyncAfter(deadline: .now() + 60.0) {
            let currentPb = NSPasteboard.general
            if currentPb.changeCount == capturedCount {
                currentPb.clearContents()
            }
        }
    }
}

// MARK: - Reusable Encrypted Shared-Folder Storage & Site Credential Sync

public enum HanaEncryptedSyncStorage {
    public static let minPassphraseLength = 12
    public static let maxPassphraseUTF8Bytes = 512
    public static let pbkdf2SaltBytes = 32
    public static let pbkdf2KeyBytes = 32
    public static let defaultPBKDF2Iterations: UInt32 = 600_000
    public static let minPBKDF2Iterations: UInt32 = 300_000
    public static let maxPBKDF2Iterations: UInt32 = 2_000_000
    public static let maxPlaintextBytes = 4 * 1024 * 1024
    public static let maxEncryptedEnvelopeBytes = 8 * 1024 * 1024
    public static let maxDeviceFilesPerScope = 32

    private static let rootDirectoryName = "HanstreeEncryptedSync"
    private static let fileExtension = "hsync"

    public enum PassphraseValidationError: Error, Equatable, Sendable {
        case empty
        case tooLong
        case tooShort
        case tooWeak

        public var message: String {
            switch self {
            case .empty:
                return "동기화 전용 암호를 입력해 주세요."
            case .tooLong:
                return "동기화 암호가 너무 깁니다. 512바이트 이하로 입력해 주세요."
            case .tooShort:
                return "동기화 암호는 12자 이상이어야 합니다."
            case .tooWeak:
                return "영문 대·소문자, 숫자, 기호 중 3종류 이상(또는 16자 이상 2종류 이상)을 조합한 강한 암호를 입력해 주세요."
            }
        }
    }

    public enum StorageError: Error, Equatable, Sendable {
        case invalidPassphrase(PassphraseValidationError)
        case invalidOwnerScope
        case invalidNamespace
        case invalidDeviceId
        case folderUnavailable
        case authenticationFailed
        case invalidFormat
        case inputTooLarge
        case cryptoFailed
        case ioFailed
    }

    public struct DecryptedDevicePayload: Equatable, Sendable {
        public let fileId: String
        public let data: Data

        public init(fileId: String, data: Data) {
            self.fileId = fileId
            self.data = data
        }
    }

    public struct DevicePayloadReadResult: Equatable, Sendable {
        public let payloads: [DecryptedDevicePayload]
        public let hasPendingCloudDownloads: Bool

        public init(payloads: [DecryptedDevicePayload], hasPendingCloudDownloads: Bool) {
            self.payloads = payloads
            self.hasPendingCloudDownloads = hasPendingCloudDownloads
        }
    }

    private struct EncryptedEnvelope: Codable {
        var v: Int
        var i: UInt32
        var s: Data
        var d: Data
    }

    public static func validatePassphrase(_ passphrase: String) -> PassphraseValidationError? {
        if passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .empty
        }
        if passphrase.utf8.count > maxPassphraseUTF8Bytes {
            return .tooLong
        }
        if passphrase.count < minPassphraseLength {
            return .tooShort
        }

        var hasLower = false
        var hasUpper = false
        var hasOtherLetter = false
        var hasDigit = false
        var hasSymbol = false

        for scalar in passphrase.unicodeScalars {
            if CharacterSet.lowercaseLetters.contains(scalar) {
                hasLower = true
            } else if CharacterSet.uppercaseLetters.contains(scalar) {
                hasUpper = true
            } else if CharacterSet.letters.contains(scalar) {
                hasOtherLetter = true
            } else if CharacterSet.decimalDigits.contains(scalar) {
                hasDigit = true
            } else if !CharacterSet.controlCharacters.contains(scalar) {
                hasSymbol = true
            }
        }

        let letterWithoutCase = (!hasLower && !hasUpper && hasOtherLetter)
        let classCount = [hasLower, hasUpper, letterWithoutCase, hasDigit, hasSymbol].filter { $0 }.count
        if classCount >= 3 || (passphrase.count >= 16 && classCount >= 2) {
            return nil
        }
        return .tooWeak
    }

    public static func isValidOwnerHash(_ ownerHash: String) -> Bool {
        guard ownerHash.count == 64 else { return false }
        return ownerHash.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }

    public static func isValidOpaqueFileId(_ fileId: String) -> Bool {
        guard fileId.count == 32 else { return false }
        return fileId.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
        }
    }

    public static func opaqueId(domain: String, parts: [String]) -> String {
        var material = Data("hanstree.opaque.v1".utf8)
        appendLengthPrefixed(domain, to: &material)
        for part in parts {
            appendLengthPrefixed(part, to: &material)
        }
        let digest = SHA256.hash(data: material)
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func scopeDirectory(in rootFolderURL: URL, ownerHash: String, namespace: String) -> URL {
        let rootDir = rootFolderURL.appendingPathComponent(rootDirectoryName, isDirectory: true)
        let scopeId = opaqueId(domain: "scope.v1", parts: [ownerHash, namespace])
        return rootDir.appendingPathComponent(scopeId, isDirectory: true)
    }

    public static func deviceFileId(ownerHash: String, namespace: String, deviceId: String) -> String {
        opaqueId(domain: "device.v1", parts: [ownerHash, namespace, deviceId])
    }

    public static func encrypt(
        plaintext: Data,
        passphrase: String,
        ownerHash: String,
        namespace: String,
        fileId: String
    ) throws -> Data {
        guard isValidOwnerHash(ownerHash) else { throw StorageError.invalidOwnerScope }
        guard !namespace.isEmpty, namespace.utf8.count <= 128 else { throw StorageError.invalidNamespace }
        guard isValidOpaqueFileId(fileId) else { throw StorageError.invalidDeviceId }
        guard !passphrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              passphrase.utf8.count <= maxPassphraseUTF8Bytes else {
            throw StorageError.invalidPassphrase(.empty)
        }
        guard plaintext.count <= maxPlaintextBytes else { throw StorageError.inputTooLarge }

        var salt = Data(count: pbkdf2SaltBytes)
        let saltStatus = salt.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, pbkdf2SaltBytes, base)
        }
        guard saltStatus == errSecSuccess else { throw StorageError.cryptoFailed }

        let iterations = defaultPBKDF2Iterations
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let aad = buildAAD(
            version: 1,
            ownerHash: ownerHash,
            namespace: namespace,
            fileId: fileId,
            iterations: iterations,
            salt: salt
        )

        let combined: Data
        do {
            let nonce = AES.GCM.Nonce()
            let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
            guard let rawCombined = sealed.combined else { throw StorageError.cryptoFailed }
            combined = rawCombined
        } catch let err as StorageError {
            throw err
        } catch {
            throw StorageError.cryptoFailed
        }

        let envelope = EncryptedEnvelope(v: 1, i: iterations, s: salt, d: combined)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(envelope),
              encoded.count <= maxEncryptedEnvelopeBytes else {
            throw StorageError.inputTooLarge
        }
        return encoded
    }

    public static func decrypt(
        envelopeData: Data,
        passphrase: String,
        ownerHash: String,
        namespace: String,
        fileId: String
    ) throws -> Data {
        guard isValidOwnerHash(ownerHash) else { throw StorageError.invalidOwnerScope }
        guard !namespace.isEmpty, namespace.utf8.count <= 128 else { throw StorageError.invalidNamespace }
        guard isValidOpaqueFileId(fileId) else { throw StorageError.invalidDeviceId }
        guard !passphrase.isEmpty, passphrase.utf8.count <= maxPassphraseUTF8Bytes else {
            throw StorageError.authenticationFailed
        }
        guard envelopeData.count <= maxEncryptedEnvelopeBytes else { throw StorageError.inputTooLarge }

        let envelope: EncryptedEnvelope
        do {
            envelope = try JSONDecoder().decode(EncryptedEnvelope.self, from: envelopeData)
        } catch {
            throw StorageError.invalidFormat
        }

        guard envelope.v == 1,
              envelope.i >= minPBKDF2Iterations,
              envelope.i <= maxPBKDF2Iterations,
              envelope.s.count == pbkdf2SaltBytes,
              envelope.d.count >= 28,
              envelope.d.count <= maxPlaintextBytes + 28 else {
            throw StorageError.invalidFormat
        }

        let key = try deriveKey(passphrase: passphrase, salt: envelope.s, iterations: envelope.i)
        let aad = buildAAD(
            version: envelope.v,
            ownerHash: ownerHash,
            namespace: namespace,
            fileId: fileId,
            iterations: envelope.i,
            salt: envelope.s
        )

        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.d)
            plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw StorageError.authenticationFailed
        }

        guard plaintext.count <= maxPlaintextBytes else { throw StorageError.inputTooLarge }
        return plaintext
    }

    public static func isValidSyncRootDirectory(_ url: URL) -> Bool {
        let standardized = url.standardizedFileURL.path
        guard !standardized.isEmpty, standardized != "/" else { return false }
        let forbidden: Set<String> = [
            "/System", "/Library", "/Applications", "/usr", "/bin",
            "/sbin", "/private", "/var", "/dev", "/Volumes",
            NSHomeDirectory()
        ]
        guard !forbidden.contains(standardized) else { return false }
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true,
              values.isSymbolicLink != true else {
            return false
        }
        return true
    }

    public static func writeDevicePayload(
        _ payload: Data,
        toFolder rootFolderURL: URL,
        ownerHash: String,
        namespace: String,
        deviceId: String,
        passphrase: String
    ) throws {
        guard isValidSyncRootDirectory(rootFolderURL) else { throw StorageError.folderUnavailable }
        guard isValidOwnerHash(ownerHash) else { throw StorageError.invalidOwnerScope }
        guard !namespace.isEmpty, namespace.utf8.count <= 128 else { throw StorageError.invalidNamespace }
        guard !deviceId.isEmpty, deviceId.utf8.count <= 128 else { throw StorageError.invalidDeviceId }

        let rootDir = rootFolderURL.appendingPathComponent(rootDirectoryName, isDirectory: true)
        let scopeDir = scopeDirectory(in: rootFolderURL, ownerHash: ownerHash, namespace: namespace)
        do {
            try ensureSafeDirectory(rootDir)
            try ensureSafeDirectory(scopeDir)
        } catch let err as StorageError {
            throw err
        } catch {
            throw StorageError.ioFailed
        }

        let fileId = deviceFileId(ownerHash: ownerHash, namespace: namespace, deviceId: deviceId)
        let fileURL = scopeDir.appendingPathComponent("\(fileId).\(fileExtension)", isDirectory: false)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
               values.isSymbolicLink == true || values.isRegularFile == false {
                throw StorageError.ioFailed
            }
        }

        let encrypted = try encrypt(
            plaintext: payload,
            passphrase: passphrase,
            ownerHash: ownerHash,
            namespace: namespace,
            fileId: fileId
        )

        do {
            try encrypted.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            throw StorageError.ioFailed
        }
    }

    public static func readAllDevicePayloads(
        inFolder rootFolderURL: URL,
        ownerHash: String,
        namespace: String,
        passphrase: String
    ) throws -> DevicePayloadReadResult {
        guard isValidSyncRootDirectory(rootFolderURL) else { throw StorageError.folderUnavailable }
        guard isValidOwnerHash(ownerHash) else { throw StorageError.invalidOwnerScope }
        guard !namespace.isEmpty, namespace.utf8.count <= 128 else { throw StorageError.invalidNamespace }
        guard !passphrase.isEmpty, passphrase.utf8.count <= maxPassphraseUTF8Bytes else {
            throw StorageError.authenticationFailed
        }

        let rootDir = rootFolderURL.appendingPathComponent(rootDirectoryName, isDirectory: true)
        let scopeDir = scopeDirectory(in: rootFolderURL, ownerHash: ownerHash, namespace: namespace)
        let fm = FileManager.default
        guard fm.fileExists(atPath: scopeDir.path) else {
            return DevicePayloadReadResult(payloads: [], hasPendingCloudDownloads: false)
        }
        guard isSafeExistingDirectory(rootDir), isSafeExistingDirectory(scopeDir) else {
            throw StorageError.folderUnavailable
        }

        let items: [URL]
        do {
            items = try fm.contentsOfDirectory(
                at: scopeDir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsSubdirectoryDescendants]
            )
        } catch {
            throw StorageError.ioFailed
        }

        var hasPendingCloudDownloads = false
        var syncFiles: [(fileId: String, url: URL)] = []

        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            if name.hasPrefix(".") && name.hasSuffix(".icloud") && name.contains(".\(fileExtension)") {
                hasPendingCloudDownloads = true
                try? fm.startDownloadingUbiquitousItem(at: url)
                continue
            }
            guard !name.hasPrefix("."), url.pathExtension == fileExtension else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            guard isValidOpaqueFileId(stem) else { continue }

            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else {
                throw StorageError.invalidFormat
            }
            if let fileSize = values?.fileSize, fileSize > maxEncryptedEnvelopeBytes {
                throw StorageError.inputTooLarge
            }
            syncFiles.append((fileId: stem, url: url))
        }

        guard syncFiles.count <= maxDeviceFilesPerScope else {
            throw StorageError.inputTooLarge
        }

        var payloads: [DecryptedDevicePayload] = []
        payloads.reserveCapacity(syncFiles.count)
        for entry in syncFiles {
            let rawData: Data
            do {
                rawData = try Data(contentsOf: entry.url)
            } catch {
                throw StorageError.ioFailed
            }
            let plaintext = try decrypt(
                envelopeData: rawData,
                passphrase: passphrase,
                ownerHash: ownerHash,
                namespace: namespace,
                fileId: entry.fileId
            )
            payloads.append(DecryptedDevicePayload(fileId: entry.fileId, data: plaintext))
        }

        return DevicePayloadReadResult(payloads: payloads, hasPendingCloudDownloads: hasPendingCloudDownloads)
    }

    public static func createFolderBookmark(for url: URL) -> Data? {
        if let scoped = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return scoped
        }
        return try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    public static func resolveFolderBookmark(_ data: Data) -> (url: URL, refreshedBookmark: Data?)? {
        var stale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope, .withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) {
            return (url, stale ? createFolderBookmark(for: url) : nil)
        }
        stale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        ) {
            return (url, stale ? createFolderBookmark(for: url) : nil)
        }
        return nil
    }

    public static func withFolderAccess<T>(
        bookmarkData: Data?,
        fallbackPath: String?,
        _ work: (URL, Data?) throws -> T
    ) throws -> T {
        let resolvedURL: URL
        let refreshed: Data?
        if let bookmarkData, let res = resolveFolderBookmark(bookmarkData) {
            resolvedURL = res.url
            refreshed = res.refreshedBookmark
        } else if let fallbackPath, !fallbackPath.isEmpty {
            // 표시용 경로(~/...)를 실제 절대 경로로 바꾸고, 상대 경로는 절대 사용하지 않는다.
            let expanded = (fallbackPath as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { throw StorageError.folderUnavailable }
            resolvedURL = URL(fileURLWithPath: expanded, isDirectory: true)
            refreshed = createFolderBookmark(for: resolvedURL)
        } else {
            throw StorageError.folderUnavailable
        }

        let didStart = resolvedURL.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                resolvedURL.stopAccessingSecurityScopedResource()
            }
        }
        guard isValidSyncRootDirectory(resolvedURL) else {
            throw StorageError.folderUnavailable
        }
        return try work(resolvedURL, refreshed)
    }

    @discardableResult
    public static func savePassphrase(
        _ passphrase: String,
        service: String,
        account: String,
        label: String
    ) -> OSStatus {
        guard !service.isEmpty, !account.isEmpty,
              let data = passphrase.data(using: .utf8),
              !data.isEmpty,
              data.count <= maxPassphraseUTF8Bytes else {
            return errSecParam
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, updateAttrs as CFDictionary)
        if status == errSecInvalidOwnerEdit {
            _ = deletePassphrase(service: service, account: account)
            status = errSecItemNotFound
        }
        if status == errSecItemNotFound {
            var addQuery = query
            for (k, v) in updateAttrs {
                addQuery[k] = v
            }
            status = SecItemAdd(addQuery as CFDictionary, nil)
        }
        return status
    }

    public static func readPassphrase(
        service: String,
        account: String
    ) -> (status: OSStatus, passphrase: String?) {
        guard !service.isEmpty, !account.isEmpty else { return (errSecParam, nil) }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess else {
            return (status, nil)
        }
        guard let data = out as? Data,
              data.count <= maxPassphraseUTF8Bytes,
              let passphrase = String(data: data, encoding: .utf8),
              !passphrase.isEmpty else {
            return (errSecDecode, nil)
        }
        return (errSecSuccess, passphrase)
    }

    @discardableResult
    public static func deletePassphrase(service: String, account: String) -> OSStatus {
        guard !service.isEmpty, !account.isEmpty else { return errSecParam }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        var status = SecItemDelete(query as CFDictionary)
        if status == errSecInvalidOwnerEdit {
            var itemRef: SecKeychainItem?
            let findStatus = SecKeychainFindGenericPassword(
                nil,
                UInt32(service.utf8.count), service,
                UInt32(account.utf8.count), account,
                nil, nil, &itemRef
            )
            if findStatus == errSecSuccess, let itemRef {
                status = SecKeychainItemDelete(itemRef)
            }
        }
        return (status == errSecItemNotFound) ? errSecSuccess : status
    }

    private static func deriveKey(passphrase: String, salt: Data, iterations: UInt32) throws -> SymmetricKey {
        let passwordData = Data(passphrase.utf8)
        guard !passwordData.isEmpty, !salt.isEmpty else { throw StorageError.cryptoFailed }

        var derived = Data(count: pbkdf2KeyBytes)
        let derivedCount = derived.count
        let status: Int32 = passwordData.withUnsafeBytes { passRaw in
            salt.withUnsafeBytes { saltRaw in
                derived.withUnsafeMutableBytes { outRaw in
                    let passPtr = passRaw.bindMemory(to: Int8.self).baseAddress
                    let saltPtr = saltRaw.bindMemory(to: UInt8.self).baseAddress
                    let outPtr = outRaw.bindMemory(to: UInt8.self).baseAddress
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr,
                        passwordData.count,
                        saltPtr,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        iterations,
                        outPtr,
                        derivedCount
                    )
                }
            }
        }
        defer { derived.resetBytes(in: 0..<derived.count) }

        guard status == kCCSuccess else {
            throw StorageError.cryptoFailed
        }
        return SymmetricKey(data: derived)
    }

    private static func buildAAD(
        version: Int,
        ownerHash: String,
        namespace: String,
        fileId: String,
        iterations: UInt32,
        salt: Data
    ) -> Data {
        var data = Data("hanstree.encrypted-sync.aad.v1".utf8)
        appendLengthPrefixed(String(version), to: &data)
        appendLengthPrefixed(ownerHash, to: &data)
        appendLengthPrefixed(namespace, to: &data)
        appendLengthPrefixed(fileId, to: &data)
        appendLengthPrefixed(String(iterations), to: &data)
        var saltLen = UInt32(salt.count).bigEndian
        withUnsafeBytes(of: &saltLen) { data.append(contentsOf: $0) }
        data.append(salt)
        return data
    }

    private static func appendLengthPrefixed(_ string: String, to data: inout Data) {
        let utf8 = Data(string.utf8)
        var len = UInt32(utf8.count).bigEndian
        withUnsafeBytes(of: &len) { data.append(contentsOf: $0) }
        data.append(utf8)
    }

    private static func ensureSafeDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            guard isSafeExistingDirectory(url) else {
                throw StorageError.folderUnavailable
            }
            return
        }
        try fm.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private static func isSafeExistingDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isDirectory == true && values.isSymbolicLink != true
    }
}

public enum SiteCredentialSyncStatus: Equatable {
    case off
    case waitingForHanaSync
    case signedOut
    case otherAccount
    case awaitingFirstUploadApproval(Int)
    case paused
    case needsSetup
    case needsPassphrase
    case folderUnavailable
    case wrongPassphrase
    case offline
    case unsupported
    case ready
    case syncing
    case synced(Date)
    case failed(String)

    public var message: String {
        switch self {
        case .off:
            return "꺼짐"
        case .waitingForHanaSync:
            return "하나 계정 로그인을 확인하면 자동으로 맞춥니다."
        case .signedOut:
            return "하나 로그인이 필요합니다. 로그인하면 사이트 아이디·비밀번호를 이어서 맞춥니다."
        case .otherAccount:
            return "하나 계정이 바뀌어 이전 계정의 사이트 로그인 정보 동기화를 멈췄습니다."
        case .awaitingFirstUploadApproval(let count):
            return "이 Mac에 저장된 사이트 계정 \(count)개를 잠시 후 하나 계정에 암호화해 자동으로 맞춥니다. 원하지 않으면 지금 일시정지하세요."
        case .paused:
            return "이 Mac에서 사이트 아이디·비밀번호 동기화를 일시정지했습니다. 저장된 항목은 그대로입니다."
        case .needsSetup, .needsPassphrase, .folderUnavailable, .wrongPassphrase:
            return "하나 계정에 로그인하면 자동으로 맞춥니다."
        case .offline:
            return "서버에 연결하지 못했습니다. 저장된 변경은 남겨 두었다가 다시 맞춥니다."
        case .unsupported:
            return "서버가 아직 계정 보관소 동기화를 지원하지 않습니다. 이 Mac의 저장 계정은 그대로입니다."
        case .ready:
            return "켜짐 · 곧 맞춥니다"
        case .syncing:
            return "하나 계정과 사이트 아이디·비밀번호 맞추는 중…"
        case .synced(let date):
            return "마지막으로 맞춘 시각 " + date.formatted(date: .abbreviated, time: .shortened)
        case .failed(let why):
            return why
        }
    }
}

public enum SiteCredentialSyncEnableOutcome: Equatable {
    case enabled
    case failed(String)
}

enum SiteCredentialSyncGate: Equatable {
    case hanaSyncOff
    case signedOut
    case otherAccount
    case allowed
}

/// `SiteCredentialStore`에 앱이 직접 저장한 사이트 아이디·비밀번호를
/// 하나 계정 보관소(`/api/browser-profile-vault/site-credentials`)를 통해 AES-GCM으로 암호화해 동기화한다.
@MainActor
public final class SiteCredentialSyncCoordinator: ObservableObject {
    public enum VaultAuthFailure: Equatable {
        case signedOut
        case otherAccount
    }

    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var status: SiteCredentialSyncStatus = .off
    @Published public private(set) var folderDisplayPath: String?
    @Published public private(set) var hasConfirmedOwner: Bool = false
    @Published public private(set) var credentialsEnabled: Bool = false
    @Published public private(set) var needsFirstUploadApproval: Bool = false
    @Published public private(set) var pendingFirstUploadCount: Int = 0

    var onAuthFailure: ((VaultAuthFailure) -> Void)?

    private static let maxLocalFileBytes = 4 * 1024 * 1024
    private static let maxItemsPerDeviceFile = 2000
    private static let maxCasAttempts = 4

    private struct SyncStateFile: Codable, Equatable {
        var version: Int = 2
        var enabled: Bool = false
        var deviceId: String = UUID().uuidString
        var consentedOwnerHash: String?
        var folderBookmarkData: Data?
        var folderDisplayPath: String?
        var credentials: Bool?
        /// 하나 계정 보관소 동기화가 처음 확인·승인된 계정 해시 목록.
        var approvedVaultOwnerHashes: [String]?
        /// 계정 전환 전부터 이 Mac에 있던 항목. 새 계정으로 자동 업로드하지 않는다.
        var priorAccountHeldKeys: [String: String]?
        /// 사용자가 이 Mac에서 사이트 계정 동기화를 직접 일시정지한 계정 해시 목록. 자동으로 다시 켜지 않는다.
        var pausedVaultOwnerHashes: [String]?
    }

    /// 처음 자동으로 올리기 전, 안내를 보고 일시정지할 수 있도록 기다리는 시간.
    static let firstUploadGraceSeconds: TimeInterval = 20
    private var firstUploadGraceUntil: [String: Date] = [:]
    /// 첫 업로드 안내가 실제로 화면에 표시된 계정 해시. 표시되기 전에는 유예가 끝나지 않는다.
    private var firstUploadNoticeShownOwners: Set<String> = []
    private var firstUploadGraceTask: Task<Void, Never>?
    /// 유예가 끝나 자동으로 이어서 맞출 때 부른다.
    var onFirstUploadGraceElapsed: (() -> Void)?

    private struct LedgerEntry: Codable, Equatable {
        var origin: String
        var username: String
        var localUpdatedAtMs: Int64
        var localRevisionId: String
        var localWriterDeviceId: String = ""
        var deleted: Bool
        var dirty: Bool
        var wasSynced: Bool
        var syncedUpdatedAtMs: Int64
        var syncedRevisionId: String
        var syncedWriterDeviceId: String = ""
        var ignoredTombstoneMs: Int64 = 0
    }

    private struct LedgerFile: Codable, Equatable {
        var version: Int = 2
        var entries: [String: LedgerEntry] = [:]
    }

    private struct SyncCredentialItem: Codable, Equatable, Sendable {
        var origin: String
        var username: String
        var password: String?
        var updatedAtMs: Int64
        var deleted: Bool
        var revisionId: String
        var writerDeviceId: String
    }

    private struct DeviceCredentialSnapshot: Codable, Equatable, Sendable {
        var version: Int = 1
        var deviceId: String
        var exportedAtMs: Int64
        var items: [SyncCredentialItem]
    }

    private let directory: URL
    private weak var vaultTransport: HanaVaultTransport?
    private var state = SyncStateFile()
    private var pauseSavePending = false
    private var ledger = LedgerFile()
    private var gate: SiteCredentialSyncGate = .hanaSyncOff
    private var confirmedOwner: String?
    private var confirmedOwnerHash: String?
    private var generation = 0
    private var busy = false
    private var again = false

    private var stateURL: URL { directory.appendingPathComponent("credential-sync-state.json") }
    private var ledgerURL: URL { directory.appendingPathComponent("credential-sync-ledger.json") }

    init(directory: URL, vaultTransport: HanaVaultTransport? = nil) {
        self.directory = directory
        self.vaultTransport = vaultTransport
        loadState()
        loadLedger()
        isEnabled = false
        credentialsEnabled = false
        folderDisplayPath = nil
        updateStatusForGate()
    }

    private static let maxPassesPerSync = 3

    var isSyncPermitted: Bool {
        gate == .allowed &&
        confirmedOwner != nil &&
        !isPausedForCurrentOwner &&
        isApproved(ownerHash: confirmedOwnerHash)
    }

    var pendingApprovalOwnerHash: String? { firstUploadGraceOwnerHash }

    public var activeOwnerHash: String? {
        guard isSyncPermitted, let ownerHash = confirmedOwnerHash else { return nil }
        return ownerHash
    }

    func markAgainIfBusy() {
        if busy { again = true }
    }

    func setGate(_ newGate: SiteCredentialSyncGate, confirmedOwnerHash newOwnerHash: String?) {
        setGate(newGate, confirmedOwner: nil, confirmedOwnerHash: newOwnerHash)
    }

    func setGate(_ newGate: SiteCredentialSyncGate, confirmedOwner newOwner: String?, confirmedOwnerHash newOwnerHash: String?) {
        let cleanOwner = newOwner.flatMap { HanaVaultCrypto.isValidOwner($0) ? $0 : nil }
        let cleanHash = newOwnerHash.flatMap { HanaEncryptedSyncStorage.isValidOwnerHash($0) ? $0 : nil }

        if let consented = state.consentedOwnerHash,
           let cleanHash,
           consented != cleanHash {
            clearConsentForAccountChange(markOtherAccount: true, preserveExistingLocalHold: true)
        }

        let changed = (gate != newGate) || (confirmedOwner != cleanOwner) || (confirmedOwnerHash != cleanHash)
        gate = newGate
        confirmedOwner = cleanOwner
        confirmedOwnerHash = cleanHash
        hasConfirmedOwner = (newGate == .allowed && cleanOwner != nil && cleanHash != nil)

        if newGate == .allowed, let cleanHash {
            evaluateFirstUploadGate(ownerHash: cleanHash)
        } else {
            needsFirstUploadApproval = false
            pendingFirstUploadCount = 0
            isEnabled = false
            credentialsEnabled = false
        }

        if changed && newGate != .allowed {
            generation += 1
        }
        updateStatusForGate()
    }

    /// 지금 확인된 계정으로 바로 맞춘다(안내 유예를 건너뛰거나 일시정지를 푼다).
    @discardableResult
    func approveFirstUpload() -> Bool {
        guard gate == .allowed, let ownerHash = confirmedOwnerHash else { return false }
        guard persistApproval(ownerHash: ownerHash) else {
            status = .failed("사이트 계정 동기화 설정을 저장하지 못했습니다.")
            return false
        }
        firstUploadGraceUntil[ownerHash] = nil
        needsFirstUploadApproval = false
        pendingFirstUploadCount = 0
        isEnabled = true
        credentialsEnabled = true
        status = .ready
        return true
    }

    /// 이 Mac에서 지금 계정의 사이트 계정 동기화만 일시정지한다. 저장 항목과 서버 자료는 그대로 둔다.
    func pauseCredentialSync() {
        generation += 1
        again = false
        if let ownerHash = confirmedOwnerHash {
            firstUploadGraceUntil[ownerHash] = nil
            var paused = state.pausedVaultOwnerHashes ?? []
            if !paused.contains(ownerHash) { paused.append(ownerHash) }
            var next = state
            next.pausedVaultOwnerHashes = paused
            next.approvedVaultOwnerHashes = (state.approvedVaultOwnerHashes ?? []).filter { $0 != ownerHash }
            if next.consentedOwnerHash == ownerHash { next.credentials = false }
            // 저장이 실패해도 이 실행에서는 즉시 차단한다. 다음 동기화 때 최신 상태로 다시 저장한다.
            state = next
            pauseSavePending = !write(state, to: stateURL)
        }
        needsFirstUploadApproval = false
        pendingFirstUploadCount = 0
        isEnabled = false
        credentialsEnabled = false
        status = pauseStatus
    }

    private var pauseStatus: SiteCredentialSyncStatus {
        pauseSavePending
            ? .failed("동기화는 멈췄지만 일시정지 설정을 저장하지 못했습니다. 앱을 닫기 전에 저장 공간을 확인하고 다시 저장해 주세요.")
            : .paused
    }

    var needsPauseSaveRetry: Bool { pauseSavePending && isPausedForCurrentOwner }

    func retryPauseSave() {
        guard needsPauseSaveRetry else { return }
        pauseSavePending = !write(state, to: stateURL)
        updateStatusForGate()
    }

    var isPausedForCurrentOwner: Bool {
        guard let ownerHash = confirmedOwnerHash else { return false }
        return isPaused(ownerHash: ownerHash)
    }

    public func setCredentialsEnabled(_ on: Bool) {
        if on {
            approveFirstUpload()
        } else {
            pauseCredentialSync()
        }
    }

    private func persistApproval(ownerHash: String) -> Bool {
        var approved = state.approvedVaultOwnerHashes ?? []
        if !approved.contains(ownerHash) { approved.append(ownerHash) }
        var next = state
        next.version = 2
        next.enabled = true
        next.consentedOwnerHash = ownerHash
        next.credentials = true
        next.approvedVaultOwnerHashes = approved
        let paused = (state.pausedVaultOwnerHashes ?? []).filter { $0 != ownerHash }
        next.pausedVaultOwnerHashes = paused.isEmpty ? nil : paused
        guard next == state || write(next, to: stateURL) else { return false }
        if next != state { pauseSavePending = false }
        state = next
        return true
    }

    private func isPaused(ownerHash: String) -> Bool {
        if (state.pausedVaultOwnerHashes ?? []).contains(ownerHash) { return true }
        // 1.61.20에서 같은 계정의 사이트 계정 동기화를 직접 끈 기기는 그대로 멈춰 둔다.
        if state.consentedOwnerHash == ownerHash, state.credentials == false,
           !(state.approvedVaultOwnerHashes ?? []).contains(ownerHash) {
            return true
        }
        return false
    }

    private func scheduleFirstUploadGraceEnd(ownerHash: String, until: Date) {
        firstUploadGraceTask?.cancel()
        let delay = max(0.5, until.timeIntervalSinceNow + 0.5)
        firstUploadGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.firstUploadGraceUntil[ownerHash] != nil,
                  self.confirmedOwnerHash == ownerHash, self.gate == .allowed else { return }
            self.onFirstUploadGraceElapsed?()
        }
    }

    public func disable() {
        generation += 1
        again = false
        isEnabled = false
        credentialsEnabled = false
        needsFirstUploadApproval = false
        pendingFirstUploadCount = 0
        status = .off
    }

    func clearConsentForAccountChange(markOtherAccount: Bool = false, preserveExistingLocalHold: Bool = false) {
        let hadState = state.enabled || state.consentedOwnerHash != nil || !(state.approvedVaultOwnerHashes ?? []).isEmpty
        generation += 1
        again = false
        firstUploadGraceUntil = [:]
        firstUploadNoticeShownOwners = []
        firstUploadGraceTask?.cancel()
        firstUploadGraceTask = nil

        var heldKeys = state.priorAccountHeldKeys ?? [:]
        if preserveExistingLocalHold {
            let indexed = SiteCredentialStore.indexedEntriesSnapshot()
            let mutations = SiteCredentialStore.localMutationSnapshot()
            for entry in indexed {
                heldKeys[entry.accountKey] = mutations[entry.accountKey]?.revisionId ?? "__existing__"
            }
        }

        var next = state
        next.version = 2
        next.enabled = false
        next.consentedOwnerHash = nil
        next.credentials = nil
        next.approvedVaultOwnerHashes = nil
        next.priorAccountHeldKeys = heldKeys.isEmpty ? nil : heldKeys
        if next.deviceId.isEmpty {
            next.deviceId = UUID().uuidString
        }
        _ = write(next, to: stateURL)
        state = next
        ledger = LedgerFile()
        _ = saveLedger()
        isEnabled = false
        credentialsEnabled = false
        needsFirstUploadApproval = false
        pendingFirstUploadCount = 0
        if markOtherAccount && hadState {
            status = .otherAccount
        } else {
            updateStatusForGate()
        }
    }

    func cancelPending() {
        generation += 1
        again = false
    }

    private func isApproved(ownerHash: String?) -> Bool {
        guard let ownerHash else { return false }
        return (state.approvedVaultOwnerHashes ?? []).contains(ownerHash)
    }

    /// 확인된 같은 하나 계정 로그인만으로 자동으로 켠다. 별도 승인 단추는 없다.
    /// 사용자가 일시정지한 계정은 그대로 멈춰 두고, 처음 올릴 항목이 있으면 짧게 안내·일시정지 기회를 준 뒤 이어서 맞춘다.
    /// 이전 계정에서 남아 있던 항목(priorAccountHeldKeys)은 이 경로로도 올리지 않는다.
    private func evaluateFirstUploadGate(ownerHash: String) {
        needsFirstUploadApproval = false
        if isPaused(ownerHash: ownerHash) {
            retryPauseSave()
            firstUploadGraceUntil[ownerHash] = nil
            pendingFirstUploadCount = 0
            isEnabled = false
            credentialsEnabled = false
            return
        }
        if isApproved(ownerHash: ownerHash) {
            pendingFirstUploadCount = 0
            isEnabled = true
            credentialsEnabled = true
            return
        }

        // 기존 1.61.20에서 이미 같은 계정의 아이디·비밀번호 동기화를 켰던 기기, 또는 올릴 항목이 없는 기기는 바로 이어간다.
        let continuedFromLegacy = state.enabled && state.consentedOwnerHash == ownerHash && (state.credentials ?? true)
        let uploadableCount = uploadableLocalCredentialCount()
        let now = Date()
        if !continuedFromLegacy && uploadableCount > 0 {
            let until = firstUploadGraceUntil[ownerHash] ?? now.addingTimeInterval(Self.firstUploadGraceSeconds)
            let noticeShown = firstUploadNoticeShownOwners.contains(ownerHash)
            // 안내가 실제로 표시되기 전에는 유예가 끝나지 않는다(보이는 창이 없으면 표시될 때까지 올리지 않는다).
            if until > now || !noticeShown {
                if firstUploadGraceUntil[ownerHash] == nil {
                    firstUploadGraceUntil[ownerHash] = until
                    if noticeShown { scheduleFirstUploadGraceEnd(ownerHash: ownerHash, until: until) }
                }
                pendingFirstUploadCount = uploadableCount
                isEnabled = true
                credentialsEnabled = true
                return
            }
        }

        firstUploadGraceUntil[ownerHash] = nil
        guard persistApproval(ownerHash: ownerHash) else {
            pendingFirstUploadCount = 0
            isEnabled = false
            credentialsEnabled = false
            return
        }
        pendingFirstUploadCount = 0
        isEnabled = true
        credentialsEnabled = true
    }

    /// 처음 올리기 전 안내 중인지(이 동안에는 아무것도 보내지 않는다).
    var isInFirstUploadGrace: Bool {
        guard let ownerHash = confirmedOwnerHash, let until = firstUploadGraceUntil[ownerHash] else { return false }
        return until > Date() || !firstUploadNoticeShownOwners.contains(ownerHash)
    }

    /// 첫 업로드 안내가 화면에 표시되었음을 알린다. 이때부터 유예 시간을 다시 센다.
    func markFirstUploadNoticeShown() {
        guard gate == .allowed, let ownerHash = confirmedOwnerHash,
              firstUploadGraceUntil[ownerHash] != nil,
              firstUploadNoticeShownOwners.insert(ownerHash).inserted else { return }
        let until = Date().addingTimeInterval(Self.firstUploadGraceSeconds)
        firstUploadGraceUntil[ownerHash] = until
        scheduleFirstUploadGraceEnd(ownerHash: ownerHash, until: until)
    }

    var firstUploadGraceOwnerHash: String? {
        isInFirstUploadGrace ? confirmedOwnerHash : nil
    }

    private func uploadableLocalCredentialCount() -> Int {
        let indexed = SiteCredentialStore.indexedEntriesSnapshot()
        guard !indexed.isEmpty else { return 0 }
        let held = state.priorAccountHeldKeys ?? [:]
        if held.isEmpty { return indexed.count }
        let mutations = SiteCredentialStore.localMutationSnapshot()
        return indexed.filter { entry in
            guard let heldRev = held[entry.accountKey] else { return true }
            let currentRev = mutations[entry.accountKey]?.revisionId ?? "__existing__"
            return currentRev != heldRev
        }.count
    }

    func sync() async {
        guard gate == .allowed, let ownerHash = confirmedOwnerHash else {
            updateStatusForGate()
            return
        }
        evaluateFirstUploadGate(ownerHash: ownerHash)
        guard isSyncPermitted else {
            updateStatusForGate()
            return
        }
        if busy {
            again = true
            return
        }
        busy = true
        defer { busy = false }
        var passes = 0
        repeat {
            again = false
            passes += 1
            await pass()
        } while again && passes < Self.maxPassesPerSync && isSyncPermitted
    }

    private func updateStatusForGate() {
        switch gate {
        case .hanaSyncOff:
            status = .off
        case .signedOut:
            status = .signedOut
        case .otherAccount:
            status = .otherAccount
        case .allowed:
            if isPausedForCurrentOwner {
                status = pauseStatus
                return
            }
            if isInFirstUploadGrace {
                status = .awaitingFirstUploadApproval(pendingFirstUploadCount)
                return
            }
            if !isSyncPermitted {
                status = .waitingForHanaSync
                return
            }
            switch status {
            case .off, .waitingForHanaSync, .signedOut, .otherAccount, .awaitingFirstUploadApproval, .paused,
                 .needsSetup, .needsPassphrase, .folderUnavailable, .wrongPassphrase:
                status = .ready
            case .offline, .unsupported, .ready, .syncing, .synced, .failed:
                break
            }
        }
    }

    private func pass() async {
        guard gate == .allowed,
              let owner = confirmedOwner,
              let ownerHash = confirmedOwnerHash,
              isApproved(ownerHash: ownerHash),
              let vaultTransport else {
            updateStatusForGate()
            return
        }

        let mine = generation
        let myDeviceId = state.deviceId
        let myFileId = HanaEncryptedSyncStorage.deviceFileId(
            ownerHash: ownerHash,
            namespace: HanaVaultNamespace.siteCredentials.rawValue,
            deviceId: myDeviceId
        )
        guard HanaEncryptedSyncStorage.isValidOpaqueFileId(myFileId) else {
            status = .failed("동기화 기기 식별자를 확인하지 못해 멈췄습니다. 기존 항목은 그대로 유지됩니다.")
            return
        }

        for _ in 0..<Self.maxCasAttempts {
            guard mine == generation, gate == .allowed, confirmedOwner == owner, confirmedOwnerHash == ownerHash else {
                updateStatusForGate()
                return
            }
            status = .syncing

            let fetchResult = await vaultTransport.fetchVault(namespace: .siteCredentials, expected: owner)
            guard mine == generation, gate == .allowed, confirmedOwner == owner, confirmedOwnerHash == ownerHash else {
                updateStatusForGate()
                return
            }

            let remote: HanaVaultRemote
            switch fetchResult {
            case .ok(let value):
                remote = value
            case .signedOut:
                status = .signedOut
                onAuthFailure?(.signedOut)
                return
            case .accountChanged:
                status = .otherAccount
                onAuthFailure?(.otherAccount)
                return
            case .unavailable:
                status = .offline
                return
            case .unsupported:
                status = .unsupported
                return
            case .tooLarge:
                status = .failed("하나 계정에 저장된 사이트 계정 크기가 허용 한도를 넘어 적용하지 않았습니다.")
                return
            case .invalid:
                status = .failed("하나 계정에 저장된 사이트 계정 형식이 맞지 않아 적용하지 않았습니다. 기존 항목은 그대로 유지됩니다.")
                return
            }

            var remoteByKey: [String: SyncCredentialItem] = [:]
            var myDeviceFileItems: [String: SyncCredentialItem]?
            let decoder = JSONDecoder()

            for (fileId, combined) in remote.devices.sorted(by: { $0.key < $1.key }) {
                guard let plaintext = HanaVaultCrypto.decrypt(
                    combined: combined,
                    key: remote.key,
                    owner: owner,
                    namespace: .siteCredentials,
                    fileId: fileId
                ) else {
                    status = .failed("하나 계정의 암호화된 사이트 계정을 풀지 못해 적용하지 않았습니다. 기존 항목은 그대로 유지됩니다.")
                    return
                }
                guard let snapshot = try? decoder.decode(DeviceCredentialSnapshot.self, from: plaintext),
                      snapshot.version == 1,
                      !snapshot.deviceId.isEmpty,
                      snapshot.deviceId.utf8.count <= 128,
                      snapshot.items.count <= Self.maxItemsPerDeviceFile else {
                    status = .failed("동기화 보관소의 사이트 계정 형식이 올바르지 않아 적용하지 않았습니다. 기존 항목은 그대로 유지됩니다.")
                    return
                }

                var perFileMap: [String: SyncCredentialItem] = [:]
                for rawItem in snapshot.items {
                    guard let cleanItem = Self.validatedItem(rawItem) else {
                        status = .failed("동기화 보관소의 항목 값이 허용 범위를 벗어나 적용하지 않았습니다. 기존 항목은 그대로 유지됩니다.")
                        return
                    }
                    let key = SiteCredentialStore.accountKey(origin: cleanItem.origin, username: cleanItem.username)
                    if let existingInFile = perFileMap[key] {
                        if Self.isNewerItem(cleanItem, than: existingInFile) {
                            perFileMap[key] = cleanItem
                        }
                    } else {
                        perFileMap[key] = cleanItem
                    }

                    if let existingRemote = remoteByKey[key] {
                        if Self.isNewerItem(cleanItem, than: existingRemote) {
                            remoteByKey[key] = cleanItem
                        }
                    } else {
                        remoteByKey[key] = cleanItem
                    }
                }

                if fileId == myFileId {
                    myDeviceFileItems = perFileMap
                }
            }

            // 계정 전환 전부터 이 Mac에 있던 항목(priorAccountHeldKeys)은 새 계정에 같은 키가 있어도 보류를 풀지 않는다.
            // 사용자가 전환 뒤 이 Mac에서 직접 고친 경우에만(applyLocalMutationIfAllowed) 보류가 풀린다.

            reconcileLocalIntoLedger()
            _ = saveLedger()

            let allKeys = Set(ledger.entries.keys).union(remoteByKey.keys).sorted()
            let mutationsAtStart = SiteCredentialStore.localMutationSnapshot()
            var anyLocalApplied = false
            var firstLocalError: OSStatus?

            for key in allKeys {
                guard mine == generation, gate == .allowed, confirmedOwner == owner, confirmedOwnerHash == ownerHash else {
                    _ = saveLedger()
                    updateStatusForGate()
                    return
                }

                if let mutation = mutationsAtStart[key] {
                    applyLocalMutationIfAllowed(mutation, forKey: key)
                }
                // 보류 중인 이전 계정 항목: 새 계정으로 올리지도, 새 계정 값으로 이 Mac 항목을 덮어쓰지도 않는다.
                if ledger.entries[key] == nil, state.priorAccountHeldKeys?[key] != nil {
                    continue
                }
                let local = ledger.entries[key]
                let remoteItem = remoteByKey[key]

                switch (local, remoteItem) {
                case (.some(var entry), .none):
                    if entry.deleted {
                        entry.dirty = false
                        entry.wasSynced = false
                        ledger.entries[key] = entry
                    } else {
                        entry.dirty = true
                        ledger.entries[key] = entry
                    }

                case (.none, .some(let remoteItem)):
                    if remoteItem.deleted {
                        ledger.entries[key] = LedgerEntry(
                            origin: remoteItem.origin,
                            username: remoteItem.username,
                            localUpdatedAtMs: remoteItem.updatedAtMs,
                            localRevisionId: remoteItem.revisionId,
                            localWriterDeviceId: remoteItem.writerDeviceId,
                            deleted: true,
                            dirty: false,
                            wasSynced: true,
                            syncedUpdatedAtMs: remoteItem.updatedAtMs,
                            syncedRevisionId: remoteItem.revisionId,
                            syncedWriterDeviceId: remoteItem.writerDeviceId
                        )
                    } else if let password = remoteItem.password {
                        if SiteCredentialStore.upsertLocalFromSync(
                            origin: remoteItem.origin,
                            username: remoteItem.username,
                            password: password,
                            updatedAtMs: remoteItem.updatedAtMs,
                            revisionId: remoteItem.revisionId
                        ) {
                            ledger.entries[key] = LedgerEntry(
                                origin: remoteItem.origin,
                                username: remoteItem.username,
                                localUpdatedAtMs: remoteItem.updatedAtMs,
                                localRevisionId: remoteItem.revisionId,
                                localWriterDeviceId: remoteItem.writerDeviceId,
                                deleted: false,
                                dirty: false,
                                wasSynced: true,
                                syncedUpdatedAtMs: remoteItem.updatedAtMs,
                                syncedRevisionId: remoteItem.revisionId,
                                syncedWriterDeviceId: remoteItem.writerDeviceId
                            )
                            anyLocalApplied = true
                        } else if firstLocalError == nil {
                            firstLocalError = errSecIO
                        }
                    }

                case (.some(var entry), .some(let remoteItem)):
                    if !entry.dirty && entry.wasSynced &&
                        remoteItem.revisionId == entry.syncedRevisionId &&
                        remoteItem.updatedAtMs == entry.syncedUpdatedAtMs {
                        continue
                    }
                    if entry.localUpdatedAtMs == remoteItem.updatedAtMs &&
                        remoteItem.revisionId == entry.localRevisionId {
                        entry.dirty = false
                        entry.wasSynced = true
                        entry.syncedUpdatedAtMs = remoteItem.updatedAtMs
                        entry.syncedRevisionId = remoteItem.revisionId
                        entry.syncedWriterDeviceId = remoteItem.writerDeviceId
                        if entry.localWriterDeviceId.isEmpty {
                            entry.localWriterDeviceId = remoteItem.writerDeviceId
                        }
                        ledger.entries[key] = entry
                        continue
                    }

                    if shouldRemoteWin(local: entry, remote: remoteItem) {
                        if remoteItem.deleted {
                            if !entry.wasSynced && !entry.deleted {
                                if entry.ignoredTombstoneMs < remoteItem.updatedAtMs {
                                    entry.ignoredTombstoneMs = remoteItem.updatedAtMs
                                    entry.dirty = false
                                    ledger.entries[key] = entry
                                }
                                continue
                            }
                            if let newer = mutationsAtStart[key],
                               newer.updatedAtMs > remoteItem.updatedAtMs {
                                again = true
                                continue
                            }
                            let delStatus = SiteCredentialStore.deleteLocalFromSync(
                                origin: entry.origin,
                                username: entry.username,
                                updatedAtMs: remoteItem.updatedAtMs,
                                revisionId: remoteItem.revisionId
                            )
                            if delStatus == errSecSuccess {
                                entry.deleted = true
                                entry.dirty = false
                                entry.wasSynced = true
                                entry.localUpdatedAtMs = remoteItem.updatedAtMs
                                entry.localRevisionId = remoteItem.revisionId
                                entry.localWriterDeviceId = remoteItem.writerDeviceId
                                entry.syncedUpdatedAtMs = remoteItem.updatedAtMs
                                entry.syncedRevisionId = remoteItem.revisionId
                                entry.syncedWriterDeviceId = remoteItem.writerDeviceId
                                ledger.entries[key] = entry
                                anyLocalApplied = true
                            } else if firstLocalError == nil {
                                firstLocalError = delStatus
                            }
                        } else if let password = remoteItem.password {
                            if let newer = mutationsAtStart[key],
                               newer.updatedAtMs > remoteItem.updatedAtMs {
                                again = true
                                continue
                            }
                            if SiteCredentialStore.upsertLocalFromSync(
                                origin: remoteItem.origin,
                                username: remoteItem.username,
                                password: password,
                                updatedAtMs: remoteItem.updatedAtMs,
                                revisionId: remoteItem.revisionId
                            ) {
                                entry.deleted = false
                                entry.dirty = false
                                entry.wasSynced = true
                                entry.localUpdatedAtMs = remoteItem.updatedAtMs
                                entry.localRevisionId = remoteItem.revisionId
                                entry.localWriterDeviceId = remoteItem.writerDeviceId
                                entry.syncedUpdatedAtMs = remoteItem.updatedAtMs
                                entry.syncedRevisionId = remoteItem.revisionId
                                entry.syncedWriterDeviceId = remoteItem.writerDeviceId
                                entry.ignoredTombstoneMs = 0
                                ledger.entries[key] = entry
                                anyLocalApplied = true
                            } else if firstLocalError == nil {
                                firstLocalError = errSecIO
                            }
                        }
                    } else {
                        if entry.deleted && !entry.wasSynced {
                            entry.dirty = false
                            ledger.entries[key] = entry
                            continue
                        }
                    }

                case (.none, .none):
                    break
                }
            }

            var outgoingItemsByKey: [String: SyncCredentialItem] = [:]
            var exportedKeys: [(key: String, updatedAtMs: Int64, revisionId: String, writerDeviceId: String, deleted: Bool)] = []

            for key in ledger.entries.keys.sorted() {
                guard let entry = ledger.entries[key] else { continue }
                if entry.deleted {
                    guard entry.wasSynced || entry.dirty else { continue }
                    let writer = entry.localWriterDeviceId.isEmpty ? myDeviceId : entry.localWriterDeviceId
                    let item = SyncCredentialItem(
                        origin: entry.origin,
                        username: entry.username,
                        password: nil,
                        updatedAtMs: entry.localUpdatedAtMs,
                        deleted: true,
                        revisionId: entry.localRevisionId,
                        writerDeviceId: writer
                    )
                    outgoingItemsByKey[key] = item
                    exportedKeys.append((key, entry.localUpdatedAtMs, entry.localRevisionId, writer, true))
                } else {
                    guard let rec = SiteCredentialStore.read(origin: entry.origin, username: entry.username) else {
                        continue
                    }
                    let writer = entry.localWriterDeviceId.isEmpty ? myDeviceId : entry.localWriterDeviceId
                    let item = SyncCredentialItem(
                        origin: entry.origin,
                        username: entry.username,
                        password: rec.password,
                        updatedAtMs: entry.localUpdatedAtMs,
                        deleted: false,
                        revisionId: entry.localRevisionId,
                        writerDeviceId: writer
                    )
                    outgoingItemsByKey[key] = item
                    exportedKeys.append((key, entry.localUpdatedAtMs, entry.localRevisionId, writer, false))
                }
            }

            if outgoingItemsByKey.count > Self.maxItemsPerDeviceFile {
                _ = saveLedger()
                if anyLocalApplied {
                    SiteCredentialStore.postDidSyncNotification()
                }
                status = .failed("동기화할 계정 수가 허용 한도(\(Self.maxItemsPerDeviceFile)개)를 넘어 올리지 않았습니다.")
                return
            }

            let needsWrite = (myDeviceFileItems == nil) || (myDeviceFileItems != outgoingItemsByKey)
            if needsWrite {
                if remote.devices[myFileId] == nil && remote.devices.count >= HanaVaultCrypto.maxDevicesPerNamespace {
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .failed("이 계정의 동기화 기기 수 한도(\(HanaVaultCrypto.maxDevicesPerNamespace)대)를 넘어 올리지 못했습니다.")
                    return
                }

                let sortedItems = outgoingItemsByKey.keys.sorted().compactMap { outgoingItemsByKey[$0] }
                let snapshot = DeviceCredentialSnapshot(
                    version: 1,
                    deviceId: myDeviceId,
                    exportedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    items: sortedItems
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                guard let payloadData = try? encoder.encode(snapshot),
                      payloadData.count <= HanaVaultCrypto.maxPlaintextBytes,
                      let encrypted = HanaVaultCrypto.encrypt(
                          plaintext: payloadData,
                          key: remote.key,
                          owner: owner,
                          namespace: .siteCredentials,
                          fileId: myFileId
                      ) else {
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .failed("동기화 데이터 크기가 허용 한도를 넘어 올리지 않았습니다.")
                    return
                }

                let projectedBytes = HanaVaultCrypto.encodedDevicesBytes(
                    existing: remote.devices,
                    replacingFileId: myFileId,
                    with: HanaVaultCrypto.base64EncodedLength(byteCount: encrypted.count)
                )
                guard projectedBytes <= HanaVaultCrypto.maxEncodedNamespaceBytes else {
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .failed("동기화 보관소 전체 크기 한도를 넘어 올리지 않았습니다.")
                    return
                }

                let pushResult = await vaultTransport.pushVault(
                    namespace: .siteCredentials,
                    expected: owner,
                    baseRevision: remote.revision,
                    fileId: myFileId,
                    encryptedCombined: encrypted
                )

                guard mine == generation, gate == .allowed, confirmedOwner == owner, confirmedOwnerHash == ownerHash else {
                    _ = saveLedger()
                    updateStatusForGate()
                    return
                }

                switch pushResult {
                case .saved:
                    let latestMutations = SiteCredentialStore.localMutationSnapshot()
                    for item in exportedKeys {
                        if let newer = latestMutations[item.key], newer.updatedAtMs > item.updatedAtMs {
                            again = true
                            continue
                        }
                        if var entry = ledger.entries[item.key] {
                            entry.dirty = false
                            if !item.deleted && entry.ignoredTombstoneMs > 0 &&
                                item.updatedAtMs <= entry.ignoredTombstoneMs {
                                ledger.entries[item.key] = entry
                                continue
                            }
                            entry.wasSynced = true
                            entry.syncedUpdatedAtMs = item.updatedAtMs
                            entry.syncedRevisionId = item.revisionId
                            entry.syncedWriterDeviceId = item.writerDeviceId
                            if !item.deleted {
                                entry.ignoredTombstoneMs = 0
                            }
                            ledger.entries[item.key] = entry
                        }
                    }
                case .conflict:
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    continue
                case .signedOut:
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .signedOut
                    onAuthFailure?(.signedOut)
                    return
                case .accountChanged:
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .otherAccount
                    onAuthFailure?(.otherAccount)
                    return
                case .unavailable:
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .offline
                    return
                case .unsupported:
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .unsupported
                    return
                case .rejected:
                    _ = saveLedger()
                    if anyLocalApplied {
                        SiteCredentialStore.postDidSyncNotification()
                    }
                    status = .failed("서버가 사이트 계정 변경을 받지 않았습니다. 이 Mac의 항목은 그대로입니다.")
                    return
                }
            }

            _ = saveLedger()
            if anyLocalApplied {
                SiteCredentialStore.postDidSyncNotification()
            }
            if let err = firstLocalError {
                status = .failed(Self.errorMessage(for: err))
            } else {
                status = .synced(Date())
            }
            return
        }

        _ = saveLedger()
        status = .failed("다른 기기와 동시에 바뀌었습니다. 잠시 후 다시 맞춥니다.")
    }

    private func shouldRemoteWin(local: LedgerEntry, remote: SyncCredentialItem) -> Bool {
        if !local.dirty && local.wasSynced &&
            remote.revisionId != local.syncedRevisionId &&
            remote.updatedAtMs >= local.localUpdatedAtMs {
            return true
        }
        if remote.updatedAtMs != local.localUpdatedAtMs {
            return remote.updatedAtMs > local.localUpdatedAtMs
        }
        let localWriter = local.localWriterDeviceId.isEmpty ? state.deviceId : local.localWriterDeviceId
        if remote.writerDeviceId != localWriter {
            return remote.writerDeviceId > localWriter
        }
        return remote.revisionId > local.localRevisionId
    }

    private static func isNewerItem(_ lhs: SyncCredentialItem, than rhs: SyncCredentialItem) -> Bool {
        if lhs.updatedAtMs != rhs.updatedAtMs {
            return lhs.updatedAtMs > rhs.updatedAtMs
        }
        if lhs.writerDeviceId != rhs.writerDeviceId {
            return lhs.writerDeviceId > rhs.writerDeviceId
        }
        return lhs.revisionId > rhs.revisionId
    }

    private static func validatedItem(_ item: SyncCredentialItem) -> SyncCredentialItem? {
        guard item.origin.utf8.count <= 2048,
              let url = URL(string: item.origin),
              SiteCredentialStore.canonicalOrigin(for: url) == item.origin else {
            return nil
        }
        let cleanUser = item.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanUser.isEmpty, cleanUser.utf8.count <= 512 else { return nil }
        guard !item.revisionId.isEmpty, item.revisionId.utf8.count <= 128 else { return nil }
        guard !item.writerDeviceId.isEmpty, item.writerDeviceId.utf8.count <= 128 else { return nil }
        if item.deleted {
            var copy = item
            copy.username = cleanUser
            copy.password = nil
            return copy
        } else {
            guard let password = item.password,
                  !password.isEmpty,
                  password.utf8.count <= 4096 else {
                return nil
            }
            var copy = item
            copy.username = cleanUser
            return copy
        }
    }

    private func reconcileLocalIntoLedger() {
        let indexed = SiteCredentialStore.indexedEntriesSnapshot()
        let mutations = SiteCredentialStore.localMutationSnapshot()
        let indexedByKey = Dictionary(uniqueKeysWithValues: indexed.map { ($0.accountKey, $0) })

        for (key, mutation) in mutations {
            applyLocalMutationIfAllowed(mutation, forKey: key)
        }

        for entry in indexed {
            if let heldRev = state.priorAccountHeldKeys?[entry.accountKey] {
                let currentRev = mutations[entry.accountKey]?.revisionId ?? "__existing__"
                if currentRev == heldRev {
                    continue
                }
                releasePriorAccountHold(forKey: entry.accountKey)
            }
            if let existing = ledger.entries[entry.accountKey], !existing.deleted {
                continue
            }
            guard let modMs = SiteCredentialStore.localItemModificationTimestampMs(
                origin: entry.origin,
                username: entry.username
            ) else {
                continue
            }
            let prev = ledger.entries[entry.accountKey]
            ledger.entries[entry.accountKey] = LedgerEntry(
                origin: entry.origin,
                username: entry.username,
                localUpdatedAtMs: modMs,
                localRevisionId: UUID().uuidString,
                localWriterDeviceId: state.deviceId,
                deleted: false,
                dirty: true,
                wasSynced: prev?.wasSynced ?? false,
                syncedUpdatedAtMs: prev?.syncedUpdatedAtMs ?? 0,
                syncedRevisionId: prev?.syncedRevisionId ?? "",
                syncedWriterDeviceId: prev?.syncedWriterDeviceId ?? ""
            )
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for key in Array(ledger.entries.keys) {
            guard let existing = ledger.entries[key], !existing.deleted else { continue }
            if indexedByKey[key] == nil {
                var updated = existing
                updated.deleted = true
                updated.localUpdatedAtMs = max(nowMs, existing.localUpdatedAtMs + 1)
                updated.localRevisionId = UUID().uuidString
                updated.localWriterDeviceId = state.deviceId
                updated.dirty = existing.wasSynced
                ledger.entries[key] = updated
            }
        }
    }

    private func releasePriorAccountHold(forKey key: String) {
        guard var held = state.priorAccountHeldKeys, held.removeValue(forKey: key) != nil else { return }
        var next = state
        next.priorAccountHeldKeys = held.isEmpty ? nil : held
        if write(next, to: stateURL) {
            state = next
        }
    }

    private func applyLocalMutationIfAllowed(_ mutation: SiteCredentialStore.LocalMutationMeta, forKey key: String) {
        if let heldRev = state.priorAccountHeldKeys?[key] {
            if mutation.revisionId == heldRev {
                return
            }
            releasePriorAccountHold(forKey: key)
        }
        applyLocalMutation(mutation, forKey: key)
    }

    private func applyLocalMutation(_ mutation: SiteCredentialStore.LocalMutationMeta, forKey key: String) {
        if var existing = ledger.entries[key] {
            if mutation.revisionId != existing.localRevisionId &&
                mutation.updatedAtMs >= existing.localUpdatedAtMs {
                existing.localUpdatedAtMs = mutation.updatedAtMs
                existing.localRevisionId = mutation.revisionId
                existing.localWriterDeviceId = state.deviceId
                existing.deleted = mutation.deleted
                existing.dirty = (existing.syncedRevisionId != mutation.revisionId)
                ledger.entries[key] = existing
            }
        } else {
            ledger.entries[key] = LedgerEntry(
                origin: mutation.origin,
                username: mutation.username,
                localUpdatedAtMs: mutation.updatedAtMs,
                localRevisionId: mutation.revisionId,
                localWriterDeviceId: state.deviceId,
                deleted: mutation.deleted,
                dirty: true,
                wasSynced: false,
                syncedUpdatedAtMs: 0,
                syncedRevisionId: "",
                syncedWriterDeviceId: ""
            )
        }
    }

    private static func errorMessage(for status: OSStatus) -> String {
        switch status {
        case errSecAuthFailed, errSecInteractionNotAllowed:
            return "이 Mac의 키체인 잠금을 확인하지 못해 잠시 멈췄습니다. 저장된 항목은 유지되며 다시 시도합니다."
        default:
            return "로컬 키체인에 접근하지 못했습니다 (오류 코드: \(status))."
        }
    }

    // MARK: - 파일

    private func loadState() {
        guard FileManager.default.fileExists(atPath: stateURL.path),
              let data = try? read(stateURL),
              let decoded = try? JSONDecoder().decode(SyncStateFile.self, from: data),
              decoded.version == 2 else {
            return
        }
        state = decoded
        if state.deviceId.isEmpty {
            state.deviceId = UUID().uuidString
        }
    }

    private func loadLedger() {
        guard FileManager.default.fileExists(atPath: ledgerURL.path),
              let data = try? read(ledgerURL),
              let decoded = try? JSONDecoder().decode(LedgerFile.self, from: data),
              decoded.version == 2 else {
            return
        }
        ledger = decoded
    }

    @discardableResult
    private func saveLedger() -> Bool {
        write(ledger, to: ledgerURL)
    }

    private func read(_ url: URL) throws -> Data {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxLocalFileBytes else { throw CocoaError(.fileReadTooLarge) }
        return try Data(contentsOf: url)
    }

    private func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(value).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            NSLog("[SiteCredentialSync] could not write sync metadata file")
            return false
        }
    }
}
