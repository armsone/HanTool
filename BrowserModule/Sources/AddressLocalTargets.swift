import Foundation
import AppKit
import Contacts

// MARK: - Folder shortcuts

struct FolderShortcut: Identifiable, Codable, Equatable {
    var id: String
    var alias: String
    var aliases: [String]
    var folderPath: String
    var displayName: String

    var allNames: [String] { [alias] + aliases }

    init(id: String = UUID().uuidString, alias: String, aliases: [String] = [], folderPath: String, displayName: String = "") {
        self.id = id
        self.alias = alias
        self.aliases = aliases
        self.folderPath = folderPath
        let fallback = URL(fileURLWithPath: folderPath).lastPathComponent
        self.displayName = displayName.isEmpty ? (fallback.isEmpty ? folderPath : fallback) : displayName
    }

    enum CodingKeys: String, CodingKey { case id, alias, aliases, folderPath, displayName }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        alias = try c.decodeIfPresent(String.self, forKey: .alias) ?? ""
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        folderPath = try c.decodeIfPresent(String.self, forKey: .folderPath) ?? ""
        let name = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        let fallback = URL(fileURLWithPath: folderPath).lastPathComponent
        displayName = name.isEmpty ? (fallback.isEmpty ? folderPath : fallback) : name
    }
}

// MARK: - Installed apps index (background, cached)

struct InstalledAppEntry: Identifiable, Equatable {
    let id: String
    let path: String
    let bundleIdentifier: String
    let displayName: String
    let englishName: String
    let searchKeys: [String]
}

@MainActor
final class InstalledAppsIndex: ObservableObject {
    static let shared = InstalledAppsIndex()

    @Published private(set) var apps: [InstalledAppEntry] = []
    private var hasStarted = false

    private init() {}

    func ensureLoaded() {
        guard !hasStarted else { return }
        hasStarted = true
        Task.detached(priority: .utility) {
            let scanned = Self.scanInstalledApps()
            await MainActor.run {
                self.apps = scanned
            }
        }
    }

    nonisolated private static func scanInstalledApps() -> [InstalledAppEntry] {
        let fm = FileManager.default
        let homeApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeApps,
            URL(fileURLWithPath: "/System/Applications", isDirectory: true)
        ]

        var seenKeys = Set<String>()
        var results: [InstalledAppEntry] = []

        for root in roots {
            guard fm.fileExists(atPath: root.path) else { continue }
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .localizedNameKey],
                options: [.skipsPackageDescendants, .skipsHiddenFiles]
            ) else { continue }

            for case let url as URL in enumerator {
                guard url.pathExtension.lowercased() == "app" else { continue }
                enumerator.skipDescendants()

                let path = url.path
                let bundle = Bundle(url: url)
                let bundleID = bundle?.bundleIdentifier ?? ""
                let dedupKey = bundleID.isEmpty ? path : bundleID
                guard seenKeys.insert(dedupKey).inserted else { continue }

                let english = url.deletingPathExtension().lastPathComponent
                let rawDisplay = fm.displayName(atPath: path)
                let localized: String
                if rawDisplay.lowercased().hasSuffix(".app") {
                    localized = String(rawDisplay.dropLast(4))
                } else {
                    localized = rawDisplay
                }
                let displayName = localized.isEmpty ? english : localized

                var keys: [String] = []
                var candidates = [displayName, english]
                if bundleID == "com.apple.calculator" || english.lowercased() == "calculator" {
                    candidates.append("계산기")
                }
                for c in candidates {
                    let folded = AddressText.fold(c)
                    if !folded.isEmpty && !keys.contains(folded) {
                        keys.append(folded)
                    }
                }
                if !keys.isEmpty {
                    results.append(InstalledAppEntry(
                        id: path,
                        path: path,
                        bundleIdentifier: bundleID,
                        displayName: displayName,
                        englishName: english,
                        searchKeys: keys
                    ))
                }
            }
        }

        return results.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }
}

// MARK: - Opt-in local Contacts index

struct LocalContactEntry: Identifiable, Equatable {
    struct PhoneEntry: Identifiable, Equatable {
        let id: String
        let label: String
        let displayNumber: String
        let sanitizedNumber: String
    }

    let id: String
    let displayName: String
    let organization: String
    let emails: [String]
    let phones: [PhoneEntry]
    let searchKeys: [String]

    init(
        id: String,
        displayName: String,
        organization: String,
        emails: [String],
        phones: [PhoneEntry]
    ) {
        self.id = id
        self.displayName = displayName
        self.organization = organization
        self.emails = emails
        self.phones = phones

        let nameFolded = AddressText.fold(displayName)
        var keys = [nameFolded, nameFolded.replacingOccurrences(of: " ", with: ""), AddressText.fold(organization)]
        keys.append(contentsOf: emails.map { AddressText.fold($0) })
        for phone in phones {
            keys.append(AddressText.fold(phone.displayNumber))
            keys.append(phone.sanitizedNumber)
        }
        self.searchKeys = keys.filter { !$0.isEmpty }
    }
}

@MainActor
final class LocalContactsIndex: ObservableObject {
    static let shared = LocalContactsIndex()

    @Published private(set) var authorizationStatus: CNAuthorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    @Published private(set) var contacts: [LocalContactEntry] = []
    @Published private(set) var lastError: String?

    @Published private(set) var isLoading = false
    private var isOptedIn = false
    private var loadTask: Task<Void, Never>?
    private var requestTask: Task<Void, Never>?
    private var storeObserver: NSObjectProtocol?

    private init() {
        storeObserver = NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isOptedIn else { return }
                self.reloadIfAuthorized()
            }
        }
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized
    }

    var statusDescription: String {
        switch authorizationStatus {
        case .authorized: return "연락처 접근 허용됨"
        case .denied: return "연락처 접근이 거부되었습니다. 시스템 설정 > 개인정보 보호 및 보안 > 연락처에서 허용해 주세요."
        case .restricted: return "이 Mac에서 연락처 접근이 제한되어 있습니다."
        case .notDetermined: return "아직 연락처 접근 권한을 요청하지 않았습니다."
        @unknown default: return "연락처 권한 상태를 확인할 수 없습니다."
        }
    }

    func refreshAuthorizationStatus() {
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
    }

    func clearCache() {
        isOptedIn = false
        loadTask?.cancel()
        loadTask = nil
        requestTask?.cancel()
        requestTask = nil
        isLoading = false
        contacts = []
        lastError = nil
    }

    /// Only called on explicit user action (enabling the opt-in toggle or clicking request).
    func requestAccessAndLoadIfNeeded() {
        isOptedIn = true
        refreshAuthorizationStatus()
        if isAuthorized {
            loadIfAuthorized(enabled: true)
            return
        }
        guard authorizationStatus == .notDetermined else {
            clearCache()
            lastError = statusDescription
            return
        }
        requestTask?.cancel()
        requestTask = Task.detached(priority: .userInitiated) { [weak self] in
            let store = CNContactStore()
            do {
                let granted = try await store.requestAccess(for: .contacts)
                let newStatus = CNContactStore.authorizationStatus(for: .contacts)
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.isOptedIn else { return }
                    self.authorizationStatus = newStatus
                    if granted {
                        self.lastError = nil
                        self.loadIfAuthorized(enabled: true)
                    } else {
                        self.clearCache()
                        self.lastError = self.statusDescription
                    }
                }
            } catch {
                let newStatus = CNContactStore.authorizationStatus(for: .contacts)
                await MainActor.run {
                    guard let self, !Task.isCancelled, self.isOptedIn else { return }
                    self.authorizationStatus = newStatus
                    self.clearCache()
                    self.lastError = "연락처 권한 요청 중 오류가 발생했습니다."
                }
            }
        }
    }

    func loadIfAuthorized(enabled: Bool) {
        guard enabled else {
            clearCache()
            return
        }
        isOptedIn = true
        refreshAuthorizationStatus()
        guard isAuthorized else {
            clearCache()
            return
        }
        guard !isLoading, contacts.isEmpty else { return }
        startFetchTask()
    }

    private func reloadIfAuthorized() {
        refreshAuthorizationStatus()
        guard isOptedIn, isAuthorized else {
            clearCache()
            return
        }
        loadTask?.cancel()
        isLoading = false
        startFetchTask()
    }

    private func startFetchTask() {
        isLoading = true
        loadTask = Task.detached(priority: .utility) { [weak self] in
            let loaded = Self.fetchContacts()
            await MainActor.run {
                guard let self, !Task.isCancelled, self.isOptedIn, self.isAuthorized else { return }
                self.contacts = loaded
                self.isLoading = false
            }
        }
    }

    nonisolated private static func fetchContacts() -> [LocalContactEntry] {
        let store = CNContactStore()
        let keys: [CNKeyDescriptor] = [
            CNContactIdentifierKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactNicknameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor
        ]
        let request = CNContactFetchRequest(keysToFetch: keys)
        var out: [LocalContactEntry] = []
        do {
            try store.enumerateContacts(with: request) { contact, _ in
                let fullName = [contact.familyName, contact.givenName]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "")
                let nickname = contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
                let org = contact.organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayName = !fullName.isEmpty ? fullName : (!nickname.isEmpty ? nickname : org)
                guard !displayName.isEmpty else { return }

                var phones: [LocalContactEntry.PhoneEntry] = []
                var seenNumbers = Set<String>()
                for (idx, labeled) in contact.phoneNumbers.enumerated() {
                    let raw = labeled.value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                    let sanitized = sanitizePhoneNumber(raw)
                    guard !sanitized.isEmpty, seenNumbers.insert(sanitized).inserted else { continue }
                    let label = CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: labeled.label ?? "")
                    phones.append(LocalContactEntry.PhoneEntry(
                        id: "\(contact.identifier)-\(idx)",
                        label: label,
                        displayNumber: raw,
                        sanitizedNumber: sanitized
                    ))
                }

                let emails = contact.emailAddresses
                    .map { ($0.value as String).trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }

                out.append(LocalContactEntry(
                    id: contact.identifier,
                    displayName: displayName,
                    organization: org,
                    emails: emails,
                    phones: phones
                ))
            }
        } catch {
            // Never log contact data.
        }
        return out
    }

    nonisolated static func sanitizePhoneNumber(_ raw: String) -> String {
        var result = ""
        for (i, ch) in raw.enumerated() {
            if ch == "+" && i == 0 {
                result.append(ch)
            } else if ch.isASCII && ch.isNumber {
                result.append(ch)
            }
        }
        return result.contains(where: { $0.isNumber }) ? result : ""
    }

    static func telURL(for sanitized: String) -> URL? {
        guard !sanitized.isEmpty else { return nil }
        return URL(string: "tel:\(sanitized)")
    }

    static func smsURL(for sanitized: String) -> URL? {
        guard !sanitized.isEmpty else { return nil }
        return URL(string: "sms:\(sanitized)")
    }

    static func contactCardURL(for contactId: String) -> URL? {
        guard !contactId.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        guard let encoded = contactId.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "addressbook://\(encoded)")
    }
}

// MARK: - Unified local target & matcher

enum AddressLocalTarget: Identifiable, Equatable {
    case bookmark(id: String, title: String, url: String)
    case service(id: String, name: String, homeURL: String)
    case appShortcut(AppShortcut)
    case folderShortcut(FolderShortcut)
    case installedApp(InstalledAppEntry)
    case contactHeader(id: String, name: String, subtitle: String)
    case contactCall(id: String, name: String, label: String, displayNumber: String, sanitizedNumber: String)
    case contactMessage(id: String, name: String, label: String, displayNumber: String, sanitizedNumber: String)
    case contactCard(id: String, contactId: String, name: String)

    var id: String {
        switch self {
        case .bookmark(let id, _, _): return "bm-\(id)"
        case .service(let id, _, _): return "svc-\(id)"
        case .appShortcut(let s): return "appshortcut-\(s.id)"
        case .folderShortcut(let f): return "folder-\(f.id)"
        case .installedApp(let a): return "app-\(a.id)"
        case .contactHeader(let id, _, _): return "contact-hdr-\(id)"
        case .contactCall(let id, _, _, _, _): return "call-\(id)"
        case .contactMessage(let id, _, _, _, _): return "sms-\(id)"
        case .contactCard(let id, _, _): return "card-\(id)"
        }
    }

    var isSubordinate: Bool {
        switch self {
        case .contactCall, .contactMessage, .contactCard: return true
        default: return false
        }
    }

    var title: String {
        switch self {
        case .bookmark(_, let title, let url): return title.isEmpty ? url : title
        case .service(_, let name, _): return name
        case .appShortcut(let s): return s.alias
        case .folderShortcut(let f): return f.alias
        case .installedApp(let a): return a.displayName
        case .contactHeader(_, let name, _): return name
        case .contactCall(_, _, let label, let num, _):
            return label.isEmpty ? "전화 연결 · \(num)" : "전화 연결 (\(label)) · \(num)"
        case .contactMessage(_, _, let label, let num, _):
            return label.isEmpty ? "문자 보내기 · \(num)" : "문자 보내기 (\(label)) · \(num)"
        case .contactCard:
            return "연락처 카드 보기"
        }
    }

    var subtitle: String {
        switch self {
        case .bookmark(_, _, let url): return url
        case .service(_, _, let homeURL): return homeURL
        case .appShortcut(let s): return s.displayName
        case .folderShortcut(let f): return f.folderPath
        case .installedApp(let a): return a.path
        case .contactHeader(_, _, let sub): return sub.isEmpty ? "연락처" : sub
        case .contactCall(_, let name, _, _, _): return name
        case .contactMessage(_, let name, _, _, _): return name
        case .contactCard(_, _, let name): return name
        }
    }

    var badge: String {
        switch self {
        case .bookmark: return "즐겨찾기"
        case .service: return "사이트"
        case .appShortcut: return "앱 단축키"
        case .folderShortcut: return "폴더"
        case .installedApp: return "응용 프로그램"
        case .contactHeader: return "사람"
        case .contactCall: return "전화"
        case .contactMessage: return "메시지"
        case .contactCard: return "연락처"
        }
    }

    var systemImage: String {
        switch self {
        case .bookmark: return "star.fill"
        case .service: return "globe"
        case .appShortcut, .installedApp: return "app"
        case .folderShortcut: return "folder.fill"
        case .contactHeader: return "person.crop.circle.fill"
        case .contactCall: return "phone.fill"
        case .contactMessage: return "message.fill"
        case .contactCard: return "person.text.rectangle"
        }
    }
}

@MainActor
enum AddressLocalMatcher {
    static func match(
        query: String,
        bookmarks: [BookmarkItem],
        store: AddressSearchStore,
        installedApps: [InstalledAppEntry],
        contacts: [LocalContactEntry],
        contactsEnabled: Bool,
        maxResults: Int = 12
    ) -> [AddressLocalTarget] {
        let folded = AddressText.fold(query)
        let foldedNoSpaces = folded.replacingOccurrences(of: " ", with: "")
        guard !folded.isEmpty else { return [] }

        var exactMatches: [AddressLocalTarget] = []
        var prefixMatches: [AddressLocalTarget] = []
        var substringMatches: [AddressLocalTarget] = []

        func classify(_ keys: [String], target: AddressLocalTarget) {
            if keys.contains(where: { $0 == folded || (!foldedNoSpaces.isEmpty && $0.replacingOccurrences(of: " ", with: "") == foldedNoSpaces) }) {
                exactMatches.append(target)
            } else if keys.contains(where: { $0.hasPrefix(folded) || (!foldedNoSpaces.isEmpty && $0.replacingOccurrences(of: " ", with: "").hasPrefix(foldedNoSpaces)) }) {
                prefixMatches.append(target)
            } else if keys.contains(where: { $0.contains(folded) || (!foldedNoSpaces.isEmpty && $0.replacingOccurrences(of: " ", with: "").contains(foldedNoSpaces)) }) {
                substringMatches.append(target)
            }
        }

        // 1. Registered app shortcuts
        for s in store.appShortcuts {
            classify([AddressText.fold(s.alias), AddressText.fold(s.displayName)], target: .appShortcut(s))
        }

        // 2. Registered folder shortcuts
        for f in store.folderShortcuts {
            let keys = f.allNames.map { AddressText.fold($0) } + [AddressText.fold(f.displayName)]
            classify(keys, target: .folderShortcut(f))
        }

        // 3. Registered site aliases
        for svc in store.services where svc.enabled {
            let keys = svc.allNames.map { AddressText.fold($0) } + [AddressText.fold(svc.homeURL)]
            classify(keys, target: .service(id: svc.id, name: svc.name, homeURL: svc.homeURL))
        }

        // 4. Bookmarks (preserve distinct same-name URLs)
        for bm in bookmarks {
            let keys = [AddressText.fold(bm.title), AddressText.fold(bm.url)]
            classify(keys, target: .bookmark(id: bm.id.uuidString, title: bm.title, url: bm.url))
        }

        // 5. Installed apps
        for app in installedApps {
            classify(app.searchKeys, target: .installedApp(app))
        }

        var nonContactResults = Array((exactMatches + prefixMatches + substringMatches).prefix(maxResults))

        // 6. Opt-in Contacts (grouped by matching person: header + Call/Message per phone + Contact Card)
        if contactsEnabled {
            var exactContactGroups: [[AddressLocalTarget]] = []
            var prefixContactGroups: [[AddressLocalTarget]] = []
            var subContactGroups: [[AddressLocalTarget]] = []

            for c in contacts {
                let nonEmptyKeys = c.searchKeys
                let isExact = nonEmptyKeys.contains { $0 == folded || (!foldedNoSpaces.isEmpty && $0 == foldedNoSpaces) }
                let isPrefix = !isExact && nonEmptyKeys.contains { $0.hasPrefix(folded) || (!foldedNoSpaces.isEmpty && $0.hasPrefix(foldedNoSpaces)) }
                let isSub = !isExact && !isPrefix && nonEmptyKeys.contains { $0.contains(folded) || (!foldedNoSpaces.isEmpty && $0.contains(foldedNoSpaces)) }
                guard isExact || isPrefix || isSub else { continue }

                var group: [AddressLocalTarget] = [
                    .contactHeader(id: c.id, name: c.displayName, subtitle: c.organization)
                ]
                for p in c.phones {
                    group.append(.contactCall(
                        id: p.id, name: c.displayName, label: p.label,
                        displayNumber: p.displayNumber, sanitizedNumber: p.sanitizedNumber
                    ))
                    group.append(.contactMessage(
                        id: p.id, name: c.displayName, label: p.label,
                        displayNumber: p.displayNumber, sanitizedNumber: p.sanitizedNumber
                    ))
                }
                group.append(.contactCard(id: c.id, contactId: c.id, name: c.displayName))

                if isExact {
                    exactContactGroups.append(group)
                } else if isPrefix {
                    prefixContactGroups.append(group)
                } else {
                    subContactGroups.append(group)
                }
            }

            let orderedGroups = Array((exactContactGroups + prefixContactGroups + subContactGroups).prefix(5))
            for g in orderedGroups {
                nonContactResults.append(contentsOf: g)
            }
        }

        return nonContactResults
    }
}
