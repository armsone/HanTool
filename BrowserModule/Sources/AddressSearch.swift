import SwiftUI
import HTTThemeCore
import AppKit
import MapKit
import CoreLocation
import UniformTypeIdentifiers

// MARK: - Text helpers

enum AddressText {
    static let maxQueryLength = 300
    static let maxNameLength = 40
    static let maxPlaceLength = 80
    static let reservedDirections = "길찾기"

    /// Comparison key for names and aliases: whitespace runs become one space, Korean text is composed (NFC),
    /// case and character width are ignored.
    static func fold(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "ko_KR"))
    }

    /// Trimmed, with every whitespace character (newline, tab, …) turned into a plain space.
    static func normalizedInput(_ text: String) -> String {
        var out = ""
        for ch in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            out.append(ch.isWhitespace ? " " : ch)
        }
        return out
    }

    static func hasControlCharacters(_ s: String) -> Bool {
        s.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    /// Whitespace-separated words of `text` with their ranges (so the rest of the original text stays exact).
    static func words(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        var result: [(word: String, range: Range<String.Index>)] = []
        var start: String.Index?
        var i = text.startIndex
        while i < text.endIndex {
            if text[i].isWhitespace {
                if let s = start {
                    result.append((word: String(text[s..<i]), range: s..<i))
                    start = nil
                }
            } else if start == nil {
                start = i
            }
            i = text.index(after: i)
        }
        if let s = start {
            result.append((word: String(text[s..<text.endIndex]), range: s..<text.endIndex))
        }
        return result
    }

    /// A word with something before and after '@' (e-mail / account shaped). Used only to refuse ambiguous bare
    /// address-or-account input and account-like names/places; a search phrase that merely contains '@' is not refused.
    static func looksLikeAccount(_ text: String) -> Bool {
        words(text).contains { w in
            guard let at = w.word.firstIndex(of: "@") else { return false }
            return at != w.word.startIndex && w.word.index(after: at) != w.word.endIndex
        }
    }
}

// MARK: - Search address templates

/// `https://host/path?q={query}` templates. The query is percent-encoded once, value only (every character
/// except unreserved ones), so it can never add a parameter, change the path or double-encode the template's own text.
enum AddressTemplate {
    static let placeholder = "{query}"
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    /// nil = acceptable; otherwise a short message for the user.
    static func validate(_ template: String) -> String? {
        let t = template
        guard t.hasPrefix("https://") else { return "검색 주소는 https:// 로 시작해야 합니다." }
        guard t.count <= 1000, t.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value != 0x7F }) else {
            return "검색 주소에는 공백이나 한글을 직접 쓸 수 없습니다."
        }
        guard let r = t.range(of: placeholder) else { return "검색 주소에 \(placeholder) 가 필요합니다." }
        let authorityEnd = t.dropFirst(8).firstIndex(where: { "/?#".contains($0) }) ?? t.endIndex
        guard r.lowerBound > authorityEnd else { return "\(placeholder) 는 사이트 이름 뒤쪽에만 쓸 수 있습니다." }
        if let hash = t.firstIndex(of: "#"), hash < r.lowerBound { return "\(placeholder) 는 # 앞에 있어야 합니다." }
        guard url(t, query: "테스트 a&b+c/d?e#f") != nil else { return "검색 주소 형식이 올바르지 않습니다." }
        return nil
    }

    static func isUsable(_ template: String) -> Bool {
        !template.isEmpty && validate(template) == nil
    }

    static func url(_ template: String, query: String) -> URL? {
        guard template.hasPrefix("https://"), !query.isEmpty else { return nil }
        let s = template.replacingOccurrences(of: placeholder, with: encode(query))
        guard let c = URLComponents(string: s), c.scheme == "https", let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil else { return nil }
        return c.url
    }
}

// MARK: - Services

struct AddressService: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var aliases: [String]
    var homeURL: String
    /// Empty = this site has no known stable search address: typing `name 검색어` is then an ordinary search.
    var searchTemplate: String
    var enabled: Bool
    /// 추천 검색: listed under the address field for ordinary search words. Independent of `enabled`.
    var recommended: Bool

    init(id: String, name: String, aliases: [String] = [], homeURL: String, searchTemplate: String = "", enabled: Bool = true, recommended: Bool = false) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.homeURL = homeURL
        self.searchTemplate = searchTemplate
        self.enabled = enabled
        self.recommended = recommended
    }

    enum CodingKeys: String, CodingKey { case id, name, aliases, homeURL, searchTemplate, enabled, recommended }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        self.homeURL = try c.decodeIfPresent(String.self, forKey: .homeURL) ?? ""
        self.searchTemplate = try c.decodeIfPresent(String.self, forKey: .searchTemplate) ?? ""
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        // Settings saved before 추천 검색 existed have no key: the default sites are listed, custom ones are not.
        self.recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended)
            ?? AddressServiceDefaults.defaultRecommendedIDs.contains(id)
    }

    var isBuiltin: Bool { AddressServiceDefaults.builtinIDs.contains(id) }
    var allNames: [String] { [name] + aliases }
    var supportsSearch: Bool { !searchTemplate.isEmpty }
    var canRecommend: Bool { AddressTemplate.isUsable(searchTemplate) }
}

enum AddressServiceDefaults {
    static let mapID = "map"
    /// Listed order follows `all`: Google, 네이버, YouTube, 쿠팡.
    static let defaultRecommendedIDs: Set<String> = ["google", "naver", "youtube", "coupang"]

    static let all: [AddressService] = [
        AddressService(id: "google", name: "Google", aliases: ["구글"],
                       homeURL: "https://www.google.com/",
                       searchTemplate: "https://www.google.com/search?q={query}", recommended: true),
        AddressService(id: "naver", name: "네이버", aliases: ["naver"],
                       homeURL: "https://www.naver.com/",
                       searchTemplate: "https://search.naver.com/search.naver?where=nexearch&query={query}&sm=top_hty&fbm=0&ie=utf8", recommended: true),
        AddressService(id: "youtube", name: "YouTube", aliases: ["유튜브"],
                       homeURL: "https://www.youtube.com/",
                       searchTemplate: "https://www.youtube.com/results?search_query={query}", recommended: true),
        AddressService(id: "images", name: "이미지", aliases: ["images", "image", "구글이미지"],
                       homeURL: "https://www.google.com/imghp",
                       searchTemplate: "https://www.google.com/search?q={query}&tbm=isch"),
        AddressService(id: "coupang", name: "쿠팡", aliases: ["coupang"],
                       homeURL: "https://www.coupang.com/",
                       searchTemplate: "https://www.coupang.com/np/search?q={query}", recommended: true),
        AddressService(id: mapID, name: "지도", aliases: ["map", "navermap", "네이버지도"],
                       homeURL: "https://map.naver.com/",
                       searchTemplate: "https://map.naver.com/p/search/{query}"),
        // No stable official search address is known for Instagram: home only.
        AddressService(id: "instagram", name: "인스타그램", aliases: ["instagram"],
                       homeURL: "https://www.instagram.com/"),
        AddressService(id: "github", name: "깃허브", aliases: ["github"],
                       homeURL: "https://github.com/",
                       searchTemplate: "https://github.com/search?q={query}"),
        AddressService(id: "googlephotos", name: "구글포토", aliases: ["googlephotos", "구글 포토", "google photos"],
                       homeURL: "https://photos.google.com/",
                       searchTemplate: "https://photos.google.com/search/{query}"),
        AddressService(id: "telegram", name: "텔레그램", aliases: ["telegram"],
                       homeURL: "https://web.telegram.org/"),
    ]

    static let builtinIDs: Set<String> = Set(all.map { $0.id })

    static func factory(_ id: String) -> AddressService? { all.first { $0.id == id } }
}

/// Text the settings editor works on (committed only after it validates as a whole).
struct AddressServiceDraft: Equatable {
    var name = ""
    var aliasesText = ""
    var homeURL = ""
    var searchTemplate = ""
    var enabled = true
    /// Off until the user turns it on; saved as off while the search address cannot be used.
    var recommended = false

    init() {}

    init(_ s: AddressService) {
        name = s.name
        aliasesText = s.aliases.joined(separator: ", ")
        homeURL = s.homeURL
        searchTemplate = s.searchTemplate
        enabled = s.enabled
        recommended = s.recommended
    }

    var canRecommend: Bool {
        AddressTemplate.isUsable(searchTemplate.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

// MARK: - App Shortcuts & Steps

enum ShortcutStepKind: String, Codable, CaseIterable, Equatable {
    case text
    case tab
    case `return`

    var displayName: String {
        switch self {
        case .text: return "텍스트 입력"
        case .tab: return "Tab 키"
        case .return: return "Return(Enter) 키"
        }
    }
}

struct ShortcutStep: Identifiable, Codable, Equatable {
    var id: String
    var kind: ShortcutStepKind
    var text: String

    init(id: String = UUID().uuidString, kind: ShortcutStepKind = .text, text: String = "") {
        self.id = id
        self.kind = kind
        self.text = text
    }

    enum CodingKeys: String, CodingKey { case id, kind, text }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        kind = try c.decodeIfPresent(ShortcutStepKind.self, forKey: .kind) ?? .text
        text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
    }
}

struct AppShortcut: Identifiable, Codable, Equatable {
    var id: String
    var alias: String
    var appPath: String
    var bundleIdentifier: String
    var displayName: String
    var steps: [ShortcutStep]

    init(id: String = UUID().uuidString, alias: String, appPath: String, bundleIdentifier: String = "", displayName: String = "", steps: [ShortcutStep] = []) {
        self.id = id
        self.alias = alias
        self.appPath = appPath
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName.isEmpty ? (URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent) : displayName
        self.steps = steps
    }

    enum CodingKeys: String, CodingKey { case id, alias, appPath, bundleIdentifier, displayName, steps }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        alias = try c.decodeIfPresent(String.self, forKey: .alias) ?? ""
        appPath = try c.decodeIfPresent(String.self, forKey: .appPath) ?? ""
        bundleIdentifier = try c.decodeIfPresent(String.self, forKey: .bundleIdentifier) ?? ""
        let name = try c.decodeIfPresent(String.self, forKey: .displayName) ?? ""
        displayName = name.isEmpty ? (URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent) : name
        steps = try c.decodeIfPresent([ShortcutStep].self, forKey: .steps) ?? []
    }
}

private struct AddressSearchData: Codable {
    var version = 2
    var services: [AddressService] = []
    var directionsEnabled = true
    var departFromCurrentLocation = true
    var appShortcuts: [AppShortcut] = []
    var folderShortcuts: [FolderShortcut] = []
    var contactsSearchEnabled: Bool = false
    var homebrewInstalledMarker: Bool = false
    var defaultFoldersSeededMarker: Bool = false

    init() {}

    enum CodingKeys: String, CodingKey { case version, services, directionsEnabled, departFromCurrentLocation, appShortcuts, folderShortcuts, contactsSearchEnabled, homebrewInstalledMarker, defaultFoldersSeededMarker }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        services = try c.decodeIfPresent([AddressService].self, forKey: .services) ?? []
        directionsEnabled = try c.decodeIfPresent(Bool.self, forKey: .directionsEnabled) ?? true
        departFromCurrentLocation = try c.decodeIfPresent(Bool.self, forKey: .departFromCurrentLocation) ?? true
        appShortcuts = try c.decodeIfPresent([AppShortcut].self, forKey: .appShortcuts) ?? []
        folderShortcuts = try c.decodeIfPresent([FolderShortcut].self, forKey: .folderShortcuts) ?? []
        contactsSearchEnabled = try c.decodeIfPresent(Bool.self, forKey: .contactsSearchEnabled) ?? false
        homebrewInstalledMarker = try c.decodeIfPresent(Bool.self, forKey: .homebrewInstalledMarker) ?? false
        defaultFoldersSeededMarker = try c.decodeIfPresent(Bool.self, forKey: .defaultFoldersSeededMarker) ?? false
    }
}

/// The address bar's own settings (`address-search.json`, separate from browser-preferences.json). Every change is
/// validated as a whole, written atomically, and only then published; an invalid or failed change leaves the
/// current settings (and the file) untouched.
@MainActor
final class AddressSearchStore: ObservableObject {
    static let maxCustomServices = 50
    static let maxAliasesPerService = 10
    static let maxFileSizeBytes = 256 * 1024

    @Published private(set) var services: [AddressService] = AddressServiceDefaults.all
    @Published private(set) var directionsEnabled = true
    @Published private(set) var departFromCurrentLocation = true
    @Published private(set) var appShortcuts: [AppShortcut] = []
    @Published private(set) var folderShortcuts: [FolderShortcut] = []
    @Published private(set) var contactsSearchEnabled: Bool = false
    @Published private(set) var homebrewInstalledMarker: Bool = false
    @Published private(set) var defaultFoldersSeededMarker: Bool = false

    /// Set when an existing address-search.json could not be read. The file is left untouched until the user's first
    /// explicit save, which must first make a fresh, uniquely named copy of that exact file.
    private var unreadableFilePending = false
    @Published private(set) var loadWarning: String?
    /// 계정 동기화용: 파일 없이 시작했거나 온전히 읽지 못했는지.
    private(set) var syncHealth: ProfileLocalHealth = .ok

    private let storeURL: URL

    init(storeDirectory: URL) {
        self.storeURL = storeDirectory.appendingPathComponent("address-search.json")
        load()
    }

    // MARK: Validation

    struct ValidationError: Error { let message: String }

    /// Why `alias` cannot be a name or alias; nil when fine.
    static func aliasProblem(_ alias: String) -> String? {
        let a = AddressText.fold(alias)
        guard !a.isEmpty else { return "이름이 비어 있습니다." }
        guard alias.count <= AddressText.maxNameLength, !AddressText.hasControlCharacters(alias) else {
            return "이름은 \(AddressText.maxNameLength)자 이하의 한 줄이어야 합니다."
        }
        guard !alias.contains(",") else { return "이름에는 쉼표를 쓸 수 없습니다." }
        guard !AddressText.looksLikeAccount(alias) else { return "계정처럼 보이는 이름은 쓸 수 없습니다." }
        if a.split(separator: " ").first.map({ String($0) }) == AddressText.fold(AddressText.reservedDirections) {
            return "'\(AddressText.reservedDirections)'는 길찾기 전용입니다."
        }
        let reserved = ["인공지능", "ai", "하나", "하나야", "하나씨", "하나 새창", "새대화", "새하나", "맥스"]
        if reserved.contains(a) {
            return "'\(alias)'는 예약된 명령어입니다."
        }
        guard AddressInput.classify(alias) != .url else { return "주소처럼 보이는 이름은 쓸 수 없습니다." }
        return nil
    }

    /// First name/alias of `candidate` that another service or registered app shortcut already uses.
    private static func conflict(of candidate: AddressService, with others: [AddressService], apps: [AppShortcut] = []) -> String? {
        for name in candidate.allNames {
            let key = AddressText.fold(name)
            if let other = others.first(where: { $0.id != candidate.id && $0.allNames.contains { AddressText.fold($0) == key } }) {
                return "'\(name)'는 '\(other.name)'에서 이미 쓰고 있습니다."
            }
            if let app = apps.first(where: { AddressText.fold($0.alias) == key }) {
                return "'\(name)'는 등록된 앱 '\(app.alias)'에서 이미 쓰고 있습니다."
            }
        }
        return nil
    }

    static func validate(_ draft: AddressServiceDraft, editing id: String?, among services: [AddressService], apps: [AppShortcut] = []) -> Result<AddressService, ValidationError> {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let p = aliasProblem(name) { return .failure(ValidationError(message: p)) }
        var aliases: [String] = []
        var seen: Set<String> = [AddressText.fold(name)]
        for raw in draft.aliasesText.split(separator: ",", omittingEmptySubsequences: true) {
            let a = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if a.isEmpty { continue }
            if let p = aliasProblem(a) { return .failure(ValidationError(message: "별칭 '\(a)': \(p)")) }
            if seen.insert(AddressText.fold(a)).inserted { aliases.append(a) }
        }
        guard aliases.count <= maxAliasesPerService else {
            return .failure(ValidationError(message: "별칭은 \(maxAliasesPerService)개까지 쓸 수 있습니다."))
        }
        guard let home = BrowserPreferences.validateWebURL(draft.homeURL) else {
            return .failure(ValidationError(message: "홈 주소는 http:// 또는 https:// 주소여야 합니다."))
        }
        let template = draft.searchTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !template.isEmpty, let p = AddressTemplate.validate(template) {
            return .failure(ValidationError(message: p))
        }
        let service = AddressService(id: id ?? "custom-\(UUID().uuidString)", name: name, aliases: aliases,
                                     homeURL: home, searchTemplate: template, enabled: draft.enabled,
                                     recommended: draft.recommended && AddressTemplate.isUsable(template))
        if let c = conflict(of: service, with: services, apps: apps) { return .failure(ValidationError(message: c)) }
        return .success(service)
    }

    // MARK: Lookups

    func service(id: String) -> AddressService? { services.first { $0.id == id } }

    func isModified(_ s: AddressService) -> Bool {
        guard let f = AddressServiceDefaults.factory(s.id) else { return false }
        return f != s
    }

    /// The 추천 검색 rows, in site list order. The one source for what the address field shows and opens.
    var recommendedSearches: [AddressService] {
        services.filter { $0.recommended && $0.canRecommend }
    }

    // MARK: Changes (each returns a short error message, nil on success)

    func add(_ draft: AddressServiceDraft) -> String? {
        guard services.filter({ !$0.isBuiltin }).count < Self.maxCustomServices else {
            return "직접 추가한 사이트는 \(Self.maxCustomServices)개까지 쓸 수 있습니다."
        }
        switch Self.validate(draft, editing: nil, among: services, apps: appShortcuts) {
        case .failure(let e): return e.message
        case .success(let s): return commit(services: services + [s])
        }
    }

    func update(id: String, _ draft: AddressServiceDraft) -> String? {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return "사이트를 찾을 수 없습니다." }
        switch Self.validate(draft, editing: id, among: services, apps: appShortcuts) {
        case .failure(let e): return e.message
        case .success(let s):
            var next = services
            next[index] = s
            return commit(services: next)
        }
    }

    func setEnabled(id: String, _ enabled: Bool) -> String? {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return "사이트를 찾을 수 없습니다." }
        var next = services
        next[index].enabled = enabled
        return commit(services: next)
    }

    func setRecommended(id: String, _ recommended: Bool) -> String? {
        guard let index = services.firstIndex(where: { $0.id == id }) else { return "사이트를 찾을 수 없습니다." }
        guard !recommended || services[index].canRecommend else {
            return "추천 검색은 {query}가 들어간 검색 주소가 있어야 켤 수 있습니다."
        }
        var next = services
        next[index].recommended = recommended
        return commit(services: next)
    }

    /// Puts site `id` just before or after `targetID`. One write per completed move; an unchanged order writes nothing.
    func move(id: String, to targetID: String, after: Bool) -> String? {
        var next = services
        guard let from = next.firstIndex(where: { $0.id == id }), service(id: targetID) != nil else {
            return "사이트를 찾을 수 없습니다."
        }
        guard id != targetID else { return nil }
        let moved = next.remove(at: from)
        guard let target = next.firstIndex(where: { $0.id == targetID }) else { return "사이트를 찾을 수 없습니다." }
        next.insert(moved, at: after ? target + 1 : target)
        return next == services ? nil : commit(services: next)
    }

    func delete(id: String) -> String? {
        guard let s = service(id: id), !s.isBuiltin else { return "기본 사이트는 삭제할 수 없습니다." }
        return commit(services: services.filter { $0.id != id })
    }

    func restoreDefault(id: String) -> String? {
        guard let factory = AddressServiceDefaults.factory(id), let index = services.firstIndex(where: { $0.id == id }) else {
            return "기본값이 없는 사이트입니다."
        }
        if let c = Self.conflict(of: factory, with: services) { return c }
        var next = services
        next[index] = factory
        return commit(services: next)
    }

    func restoreAllDefaults() -> String? {
        var next = services
        for factory in AddressServiceDefaults.all {
            if let index = next.firstIndex(where: { $0.id == factory.id }) { next[index] = factory } else { next.append(factory) }
        }
        for s in next where s.isBuiltin {
            if let c = Self.conflict(of: s, with: next) { return c }
        }
        return commit(services: next)
    }

    func setDirectionsEnabled(_ on: Bool) -> String? {
        commit(services: services, directions: on)
    }

    /// 파일 없이 시작한 상태를 파일로 남긴다. 읽지 못한 파일은 건드리지 않는다.
    func materializeForSync() {
        guard syncHealth == .fresh else { return }
        if FileManager.default.fileExists(atPath: storeURL.path) || commit(services: services) == nil { syncHealth = .ok }
    }

    /// 동기화 결과를 적용한다. 규칙에 맞지 않는 사이트가 하나라도 있으면 아무것도 바꾸지 않는다.
    /// 이 Mac 의 앱 바로가기는 그대로 둔다.
    func applySynced(services next: [AddressService], directions: Bool, depart: Bool) -> Bool {
        guard !unreadableFilePending, Set(next.map { $0.id }).count == next.count else { return false }
        for s in next {
            let template = s.searchTemplate
            guard s.isBuiltin || s.id.hasPrefix("custom-"), Self.aliasProblem(s.name) == nil,
                  s.aliases.count <= Self.maxAliasesPerService, s.aliases.allSatisfy({ Self.aliasProblem($0) == nil }),
                  BrowserPreferences.validateWebURL(s.homeURL, maxLength: BrowserPreferences.maxSyncedURLLength) != nil,
                  template.isEmpty || AddressTemplate.validate(template) == nil else { return false }
        }
        let clean = Self.sanitized(next, maxURLLength: BrowserPreferences.maxSyncedURLLength)
        guard Set(next.map { $0.id }).isSubset(of: Set(clean.map { $0.id })) else { return false }
        return commit(services: clean, directions: directions, depart: depart) == nil
    }

    func setDepartFromCurrentLocation(_ on: Bool) -> String? {
        commit(services: services, depart: on)
    }

    func addAppShortcut(alias: String, appURL: URL, steps: [ShortcutStep] = []) -> String? {
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.aliasProblem(trimmedAlias) { return problem }
        let key = AddressText.fold(trimmedAlias)
        if let conflictService = services.first(where: { $0.allNames.contains { AddressText.fold($0) == key } }) {
            return "'\(trimmedAlias)'는 사이트 '\(conflictService.name)'에서 이미 쓰고 있습니다."
        }
        if appShortcuts.contains(where: { AddressText.fold($0.alias) == key }) {
            return "이미 등록된 별명입니다."
        }
        guard appURL.pathExtension.lowercased() == "app" || FileManager.default.fileExists(atPath: appURL.path) else {
            return "유효한 응용 프로그램 번들이 아닙니다."
        }
        let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? ""
        let name = appURL.deletingPathExtension().lastPathComponent
        let shortcut = AppShortcut(alias: trimmedAlias, appPath: appURL.path, bundleIdentifier: bundleID, displayName: name, steps: steps)
        return commit(services: services, appShortcuts: appShortcuts + [shortcut])
    }

    func updateAppShortcut(id: String, alias: String, appURL: URL, steps: [ShortcutStep]) -> String? {
        guard let index = appShortcuts.firstIndex(where: { $0.id == id }) else {
            return "단축키를 찾을 수 없습니다."
        }
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.aliasProblem(trimmedAlias) { return problem }
        let key = AddressText.fold(trimmedAlias)
        if let conflictService = services.first(where: { $0.allNames.contains { AddressText.fold($0) == key } }) {
            return "'\(trimmedAlias)'는 사이트 '\(conflictService.name)'에서 이미 쓰고 있습니다."
        }
        if appShortcuts.contains(where: { $0.id != id && AddressText.fold($0.alias) == key }) {
            return "이미 등록된 별명입니다."
        }
        guard appURL.pathExtension.lowercased() == "app" || FileManager.default.fileExists(atPath: appURL.path) else {
            return "유효한 응용 프로그램 번들이 아닙니다."
        }
        let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? ""
        let name = appURL.deletingPathExtension().lastPathComponent
        var next = appShortcuts
        next[index] = AppShortcut(id: id, alias: trimmedAlias, appPath: appURL.path, bundleIdentifier: bundleID, displayName: name, steps: steps)
        return commit(services: services, appShortcuts: next)
    }

    static func defaultHomebrewShortcut() -> AppShortcut {
        let alias = "홈브로"
        let terminalPath = "/System/Applications/Utilities/Terminal.app"
        let fallbackPath = "/Applications/Utilities/Terminal.app"
        let appPath = FileManager.default.fileExists(atPath: terminalPath) ? terminalPath : (FileManager.default.fileExists(atPath: fallbackPath) ? fallbackPath : terminalPath)
        let bundleID = "com.apple.Terminal"
        let brewCommand = "brew update && brew upgrade --greedy --yes && brew autoremove && brew cleanup && brew doctor && exit"
        let steps = [ShortcutStep(kind: .text, text: brewCommand)]
        return AppShortcut(alias: alias, appPath: appPath, bundleIdentifier: bundleID, displayName: "Terminal", steps: steps)
    }

    func installHomebrewDefaultShortcut() -> String? {
        let alias = "홈브로"
        let key = AddressText.fold(alias)
        if appShortcuts.contains(where: { AddressText.fold($0.alias) == key }) {
            return "이미 '홈브로' 단축키가 등록되어 있습니다."
        }
        if let conflictService = services.first(where: { $0.allNames.contains { AddressText.fold($0) == key } }) {
            return "'\(alias)'는 사이트 '\(conflictService.name)'에서 이미 쓰고 있습니다."
        }
        let shortcut = Self.defaultHomebrewShortcut()
        return commit(services: services, appShortcuts: appShortcuts + [shortcut], homebrewMarker: true)
    }

    func deleteAppShortcut(id: String) -> String? {
        commit(services: services, appShortcuts: appShortcuts.filter { $0.id != id })
    }

    static func defaultFolderShortcuts() -> [FolderShortcut] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            FolderShortcut(
                id: "builtin-applications",
                alias: "응용 프로그램",
                aliases: ["어플리케이션", "응용프로그램", "앱", "어플", "프로그램", "Applications", "애플리케이션"],
                folderPath: "/Applications",
                displayName: "Applications"
            ),
            FolderShortcut(
                id: "builtin-services",
                alias: "서비스",
                aliases: ["Services"],
                folderPath: home.appendingPathComponent("Library/Services").path,
                displayName: "Services"
            ),
            FolderShortcut(
                id: "builtin-downloads",
                alias: "다운로드",
                aliases: ["Downloads"],
                folderPath: home.appendingPathComponent("Downloads").path,
                displayName: "Downloads"
            ),
            FolderShortcut(
                id: "builtin-desktop",
                alias: "바탕화면",
                aliases: ["바탕 화면", "Desktop"],
                folderPath: home.appendingPathComponent("Desktop").path,
                displayName: "Desktop"
            ),
            FolderShortcut(
                id: "builtin-library",
                alias: "라이브러리",
                aliases: ["Library"],
                folderPath: home.appendingPathComponent("Library").path,
                displayName: "Library"
            )
        ]
    }

    private static func mergeDefaultFolders(into existing: [FolderShortcut]) -> [FolderShortcut] {
        var result = existing
        var takenKeys = Set(result.flatMap { $0.allNames.map { AddressText.fold($0) } })

        for def in defaultFolderShortcuts() {
            let defPath = URL(fileURLWithPath: def.folderPath).standardizedFileURL.path
            if let idx = result.firstIndex(where: { URL(fileURLWithPath: $0.folderPath).standardizedFileURL.path == defPath }) {
                for name in def.allNames {
                    let key = AddressText.fold(name)
                    if !takenKeys.contains(key), result[idx].aliases.count < maxAliasesPerService {
                        result[idx].aliases.append(name)
                        takenKeys.insert(key)
                    }
                }
            } else {
                let available = def.allNames.filter { !takenKeys.contains(AddressText.fold($0)) }
                guard !available.isEmpty else { continue }
                let primary = available[0]
                let extra = Array(available.dropFirst().prefix(maxAliasesPerService))
                result.append(FolderShortcut(id: def.id, alias: primary, aliases: extra, folderPath: def.folderPath, displayName: def.displayName))
                for name in [primary] + extra {
                    takenKeys.insert(AddressText.fold(name))
                }
            }
        }
        return result
    }

    private func validateFolderAliases(alias: String, aliasesText: String, excludingID: String?) -> Result<(alias: String, aliases: [String]), ValidationError> {
        let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = Self.aliasProblem(trimmedAlias) { return .failure(ValidationError(message: problem)) }
        var aliases: [String] = []
        var seen: Set<String> = [AddressText.fold(trimmedAlias)]
        for raw in aliasesText.split(separator: ",", omittingEmptySubsequences: true) {
            let a = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if a.isEmpty { continue }
            if let problem = Self.aliasProblem(a) {
                return .failure(ValidationError(message: "별칭 '\(a)': \(problem)"))
            }
            if seen.insert(AddressText.fold(a)).inserted {
                aliases.append(a)
            }
        }
        guard aliases.count <= Self.maxAliasesPerService else {
            return .failure(ValidationError(message: "별칭은 \(Self.maxAliasesPerService)개까지 쓸 수 있습니다."))
        }
        for candidate in [trimmedAlias] + aliases {
            let key = AddressText.fold(candidate)
            if folderShortcuts.contains(where: { $0.id != excludingID && $0.allNames.contains { AddressText.fold($0) == key } }) {
                return .failure(ValidationError(message: "'\(candidate)'는 이미 등록된 폴더 별명입니다."))
            }
        }
        return .success((trimmedAlias, aliases))
    }

    func addFolderShortcut(alias: String, aliasesText: String = "", folderURL: URL, allowMissing: Bool = false) -> String? {
        let parsed: (alias: String, aliases: [String])
        switch validateFolderAliases(alias: alias, aliasesText: aliasesText, excludingID: nil) {
        case .failure(let e): return e.message
        case .success(let value): parsed = value
        }
        var isDir: ObjCBool = false
        guard allowMissing || (FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir) && isDir.boolValue) else {
            return "유효한 폴더가 아닙니다."
        }
        let shortcut = FolderShortcut(alias: parsed.alias, aliases: parsed.aliases, folderPath: folderURL.path)
        return commit(services: services, folderShortcuts: folderShortcuts + [shortcut])
    }

    func updateFolderShortcut(id: String, alias: String, aliasesText: String = "", folderURL: URL, allowMissing: Bool = false) -> String? {
        guard let index = folderShortcuts.firstIndex(where: { $0.id == id }) else {
            return "폴더 바로가기를 찾을 수 없습니다."
        }
        let parsed: (alias: String, aliases: [String])
        switch validateFolderAliases(alias: alias, aliasesText: aliasesText, excludingID: id) {
        case .failure(let e): return e.message
        case .success(let value): parsed = value
        }
        var isDir: ObjCBool = false
        guard allowMissing || (FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir) && isDir.boolValue) else {
            return "유효한 폴더가 아닙니다."
        }
        var next = folderShortcuts
        next[index] = FolderShortcut(id: id, alias: parsed.alias, aliases: parsed.aliases, folderPath: folderURL.path)
        return commit(services: services, folderShortcuts: next)
    }

    func deleteFolderShortcut(id: String) -> String? {
        commit(services: services, folderShortcuts: folderShortcuts.filter { $0.id != id })
    }

    func setContactsSearchEnabled(_ enabled: Bool) -> String? {
        commit(services: services, contactsSearchEnabled: enabled)
    }

    private func commit(services next: [AddressService], directions: Bool? = nil, depart: Bool? = nil, appShortcuts nextShortcuts: [AppShortcut]? = nil, folderShortcuts nextFolders: [FolderShortcut]? = nil, contactsSearchEnabled nextContacts: Bool? = nil, homebrewMarker: Bool? = nil) -> String? {
        var data = AddressSearchData()
        data.version = 2
        data.services = next
        data.directionsEnabled = directions ?? directionsEnabled
        data.departFromCurrentLocation = depart ?? departFromCurrentLocation
        data.appShortcuts = nextShortcuts ?? appShortcuts
        data.folderShortcuts = nextFolders ?? folderShortcuts
        data.contactsSearchEnabled = nextContacts ?? contactsSearchEnabled
        data.homebrewInstalledMarker = homebrewMarker ?? homebrewInstalledMarker
        data.defaultFoldersSeededMarker = defaultFoldersSeededMarker
        if let error = persist(data) { return error }
        services = next
        directionsEnabled = data.directionsEnabled
        departFromCurrentLocation = data.departFromCurrentLocation
        appShortcuts = data.appShortcuts
        folderShortcuts = data.folderShortcuts
        contactsSearchEnabled = data.contactsSearchEnabled
        homebrewInstalledMarker = data.homebrewInstalledMarker
        return nil
    }

    // MARK: Persistence

    private func persist(_ data: AddressSearchData) -> String? {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let encoded = try encoder.encode(data)
            guard encoded.count <= Self.maxFileSizeBytes else { return "주소창 설정이 저장 가능한 크기를 초과했습니다." }
            if unreadableFilePending {
                // Fail closed: never replace the unreadable file unless a copy of it was made first. The name is new
                // every time, and copyItem never overwrites, so an older .damaged-* copy can't be lost.
                guard FileManager.default.fileExists(atPath: storeURL.path) else {
                    unreadableFilePending = false
                    return try persistWritten(encoded)
                }
                let stamp = String(Int(Date().timeIntervalSince1970))
                let backup = storeURL.appendingPathExtension("damaged-\(stamp)-\(UUID().uuidString.prefix(8))")
                do {
                    try FileManager.default.copyItem(at: storeURL, to: backup)
                } catch {
                    NSLog("[HttpsDown] could not back up unreadable address-search.json")
                    return "기존 설정 파일을 읽을 수 없고 백업도 만들지 못해 저장하지 않았습니다. 파일은 그대로 두었습니다."
                }
                unreadableFilePending = false
            }
            return try persistWritten(encoded)
        } catch {
            NSLog("[HttpsDown] failed to save address-search.json")
            return "설정을 파일에 저장하지 못했습니다."
        }
    }

    private func persistWritten(_ encoded: Data) throws -> String? {
        try encoded.write(to: storeURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
        loadWarning = nil
        return nil
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else {
            // New store: auto-seed 홈브로 and default folders immediately with persisted markers
            let initialServices = AddressServiceDefaults.all
            let initialHomebrew = Self.defaultHomebrewShortcut()
            let initialFolders = Self.defaultFolderShortcuts()
            var data = AddressSearchData()
            data.version = 2
            data.services = initialServices
            data.directionsEnabled = true
            data.departFromCurrentLocation = true
            data.appShortcuts = [initialHomebrew]
            data.folderShortcuts = initialFolders
            data.homebrewInstalledMarker = true
            data.defaultFoldersSeededMarker = true
            _ = persist(data)
            services = initialServices
            directionsEnabled = true
            departFromCurrentLocation = true
            appShortcuts = [initialHomebrew]
            folderShortcuts = initialFolders
            homebrewInstalledMarker = true
            defaultFoldersSeededMarker = true
            syncHealth = .fresh
            return
        }
        do {
            let attr = try FileManager.default.attributesOfItem(atPath: storeURL.path)
            if let size = attr[.size] as? Int64, size > Int64(Self.maxFileSizeBytes) {
                throw ValidationError(message: "too large")
            }
            let decoded = try JSONDecoder().decode(AddressSearchData.self, from: try Data(contentsOf: storeURL))
            services = Self.sanitized(decoded.services, maxURLLength: BrowserPreferences.maxSyncedURLLength)
            let aliasCounts = Dictionary(services.map { ($0.id, $0.aliases.count) }, uniquingKeysWith: { first, _ in first })
            // 저장된 사이트나 별칭이 빠졌으면 '삭제'로 동기화하지 않는다.
            if Set(decoded.services.map(\.id)).count != decoded.services.count
                || decoded.services.contains(where: { (aliasCounts[$0.id] ?? -1) < $0.aliases.count }) {
                syncHealth = .damaged
            }
            directionsEnabled = decoded.directionsEnabled
            departFromCurrentLocation = decoded.departFromCurrentLocation
            var shortcuts = decoded.appShortcuts
            var folders = decoded.folderShortcuts
            var marker = decoded.homebrewInstalledMarker
            var foldersMarker = decoded.defaultFoldersSeededMarker
            var needsPersist = false

            // Auto-seed 홈브로 on migrated stores if not previously marked, preserving alias conflicts
            if !marker {
                let alias = "홈브로"
                let key = AddressText.fold(alias)
                let aliasTakenByShortcut = shortcuts.contains { AddressText.fold($0.alias) == key }
                let aliasTakenByService = services.contains { $0.allNames.contains { AddressText.fold($0) == key } }
                if !aliasTakenByShortcut && !aliasTakenByService {
                    shortcuts.append(Self.defaultHomebrewShortcut())
                }
                marker = true
                needsPersist = true
            }

            // Once-only seeding of default folders on migrated stores, preserving existing ids/aliases/paths
            if !foldersMarker {
                folders = Self.mergeDefaultFolders(into: folders)
                foldersMarker = true
                needsPersist = true
            }

            if needsPersist {
                var updatedData = AddressSearchData()
                updatedData.version = 2
                updatedData.services = services
                updatedData.directionsEnabled = directionsEnabled
                updatedData.departFromCurrentLocation = departFromCurrentLocation
                updatedData.appShortcuts = shortcuts
                updatedData.folderShortcuts = folders
                updatedData.contactsSearchEnabled = decoded.contactsSearchEnabled
                updatedData.homebrewInstalledMarker = marker
                updatedData.defaultFoldersSeededMarker = foldersMarker
                _ = persist(updatedData)
            }

            appShortcuts = shortcuts
            folderShortcuts = folders
            contactsSearchEnabled = decoded.contactsSearchEnabled
            homebrewInstalledMarker = marker
            defaultFoldersSeededMarker = foldersMarker
        } catch {
            // Unreadable file: run on the defaults and leave the file alone. persist() backs it up (uniquely) before
            // the first explicit save replaces it, and refuses to save if that backup fails.
            NSLog("[HttpsDown] failed to load address-search.json")
            unreadableFilePending = true
            syncHealth = .damaged
            loadWarning = "저장된 주소창 설정을 읽지 못해 기본값을 쓰고 있습니다. 설정을 바꾸거나 '전체 기본값 복원'을 하면 기존 파일을 별도 백업한 뒤 새로 저장합니다."
        }
    }

    /// Stored services → usable ones: all built-ins always exist (a bad field falls back to its default),
    /// custom ones with an invalid field are dropped, and an alias another service already took is removed.
    /// Built-ins are checked first (they keep their names); the saved list order is then restored.
    private static func sanitized(_ stored: [AddressService], maxURLLength: Int = BrowserPreferences.maxURLLength) -> [AddressService] {
        var taken = Set<String>()
        var result: [AddressService] = []

        func clean(_ s: AddressService, fallback: AddressService?) -> AddressService? {
            var name = s.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if aliasProblem(name) != nil || taken.contains(AddressText.fold(name)) {
                guard let fallback else { return nil }
                name = fallback.name
                if taken.contains(AddressText.fold(name)) {
                    var n = 2
                    var candidate = name
                    repeat {
                        let suffix = " (\(n))"
                        candidate = String(name.prefix(AddressText.maxNameLength - suffix.count)) + suffix
                        n += 1
                    } while taken.contains(AddressText.fold(candidate))
                    name = candidate
                }
            }
            var out = AddressService(id: s.id, name: name, homeURL: "", enabled: s.enabled)
            var keys: Set<String> = [AddressText.fold(name)]
            for a in s.aliases.prefix(maxAliasesPerService) {
                let t = a.trimmingCharacters(in: .whitespacesAndNewlines)
                let k = AddressText.fold(t)
                if aliasProblem(t) == nil, !taken.contains(k), keys.insert(k).inserted { out.aliases.append(t) }
            }
            if let home = BrowserPreferences.validateWebURL(s.homeURL, maxLength: maxURLLength) {
                out.homeURL = home
            } else if let fallback {
                out.homeURL = fallback.homeURL
            } else {
                return nil
            }
            let template = s.searchTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
            if template.isEmpty || AddressTemplate.validate(template) == nil {
                out.searchTemplate = template
            } else {
                out.searchTemplate = fallback?.searchTemplate ?? ""
            }
            out.recommended = s.recommended && out.canRecommend
            taken.formUnion(keys)
            return out
        }

        for factory in AddressServiceDefaults.all {
            let source = stored.first { $0.id == factory.id } ?? factory
            result.append(clean(source, fallback: factory) ?? factory)
        }
        var ids = Set(result.map { $0.id })
        for s in stored where !AddressServiceDefaults.builtinIDs.contains(s.id) && s.id.hasPrefix("custom-") {
            guard result.count < AddressServiceDefaults.all.count + maxCustomServices, ids.insert(s.id).inserted,
                  let c = clean(s, fallback: nil) else { continue }
            result.append(c)
        }
        let savedPosition = Dictionary(stored.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
        var ordered = result.filter { savedPosition[$0.id] != nil }
            .sorted { savedPosition[$0.id, default: 0] < savedPosition[$1.id, default: 0] }
        // A built-in the file does not have yet goes after the one that precedes it in the default list.
        var previousID: String?
        for factory in AddressServiceDefaults.all {
            if savedPosition[factory.id] == nil, let missing = result.first(where: { $0.id == factory.id }) {
                let index = ordered.firstIndex { $0.id == previousID }.map { $0 + 1 } ?? 0
                ordered.insert(missing, at: index)
            }
            previousID = factory.id
        }
        return ordered
    }
}

// MARK: - Address command

/// One row of the `/` list: choosing it only writes `name ` into the address field.
enum SlashChoiceIcon: Equatable {
    case site(homeURL: String)
    case app(appPath: String, bundleIdentifier: String)
    case symbol(String)
}

struct SlashChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let hint: String
    let icon: SlashChoiceIcon
    var insertion: String { name + " " }
}

struct RouteRequest: Equatable {
    enum Origin: Equatable {
        case currentLocation
        case place(String)
        /// No origin given and "현재 위치에서 출발" is off: ask for one.
        case ask
    }
    var origin: Origin
    var destination: String
}

enum AddressCommand: Equatable {
    case empty
    /// A real web address: handed to `model.open` unchanged.
    case open(String)
    case openURL(URL)
    case hana(question: String, fresh: Bool)
    case maxQuestion(String)
    case hanaWindow
    case openAI
    case openApp(AppShortcut)
    case openFolder(FolderShortcut)
    case route(RouteRequest)
    /// Ordinary search words: the 추천 검색 choice.
    case pickEngine(String)
    /// Short message for the user; nothing is opened or sent anywhere.
    case invalid(String)
}

/// Turns the address field's text into one command. Order: real web address → 길찾기 / 지도 `A, B` → `이름 검색어`
/// → exact name/alias → unprefixed `A, B` → search choice.
@MainActor
enum AddressCommandResolver {
    static let accountMessage = "이메일·계정만 단독으로 입력하면 열거나 검색하지 않습니다. 검색하려면 '구글 ' 처럼 사이트 이름을 앞에 붙이세요."
    private static let routeFormatHint = "출발지, 도착지 형식으로 입력하세요. 예) 길찾기 장항동, 부산서면"

    static func resolve(_ raw: String, store: AddressSearchStore) -> AddressCommand {
        let text = AddressText.normalizedInput(raw)
        if text.isEmpty { return .empty }

        if TorrentMagnet.looksLikeMagnetInput(raw) {
            switch TorrentMagnet.parse(raw) {
            case .failure(let err):
                return .invalid(err.message)
            case .success:
                return .invalid("마그넷 주소는 토렌트 다운로드로 연결됩니다.")
            }
        }

        // Reserved Max mode invocation inside Hana panel (exact first word `맥스`) ahead of URL classification
        if let maxQuestion = HanaAddressCommand.parseMax(raw) {
            return .maxQuestion(maxQuestion)
        }

        if AddressInput.classify(text) == .url {
            if !text.contains("://"), AddressText.looksLikeAccount(text) { return .invalid(accountMessage) }
            return .open(raw.trimmingCharacters(in: .whitespacesAndNewlines))   // the address itself is never rewritten
        }
        if text.count > AddressText.maxQueryLength {
            return .invalid("입력이 너무 깁니다. \(AddressText.maxQueryLength)자 이하로 줄여 주세요.")
        }

        let words = AddressText.words(text)
        // Only a bare single e-mail/account-shaped token is refused (it could be an address or credential typed by mistake).
        // `구글 user@example.com`, the search choice for a multi-word phrase, etc. may contain '@' on purpose.
        if words.count == 1, AddressText.looksLikeAccount(text) { return .invalid(accountMessage) }

        // Reserved Hana external window invocation: exact `하나 새창` only
        if HanaAddressCommand.isExternalWindowCommand(raw) {
            return .hanaWindow
        }

        // Reserved Hana companion invocation ahead of service aliases
        if let hanaParsed = HanaAddressCommand.parse(raw) {
            return .hana(question: hanaParsed.question, fresh: hanaParsed.fresh)
        }

        // Exact standalone generic AI shortcuts: `인공지능` and `AI` (case-insensitive)
        let foldedKey = AddressText.fold(text)
        if foldedKey == "인공지능" || foldedKey == "ai" || foldedKey == "/ai" || foldedKey == "/인공지능" {
            return .openAI
        }

        // An exact registered app alias entered by itself launches the chosen app
        if let shortcut = store.appShortcuts.first(where: { AddressText.fold($0.alias) == foldedKey }) {
            // 다른 Mac 에서 맞춘 사이트 이름·별칭이 이 Mac 의 앱 바로가기와 겹치면 어느 쪽인지 알 수 없으므로 실행하지 않는다.
            if let site = store.services.first(where: { $0.enabled && $0.allNames.contains { AddressText.fold($0) == foldedKey } }) {
                return .invalid("'\(shortcut.alias)'은(는) 앱 바로가기와 사이트 '\(site.name)'에서 함께 쓰여 실행하지 않았습니다. 주소창 설정에서 한쪽 이름이나 별칭을 바꿔 주세요.")
            }
            return .openApp(shortcut)
        }

        // An exact name or alias (`구글 포토`) wins over a shorter service prefix (`구글` + `포토`).
        let key = foldedKey
        if let s = store.services.first(where: { $0.enabled && $0.allNames.contains { AddressText.fold($0) == key } }) {
            guard let home = BrowserPreferences.validateWebURL(s.homeURL), let url = URL(string: home) else {
                return .invalid("'\(s.name)' 홈 주소를 열 수 없습니다. 설정을 확인해 주세요.")
            }
            return .openURL(url)
        }

        if let folder = store.folderShortcuts.first(where: { $0.allNames.contains { AddressText.fold($0) == foldedKey } }) {
            return .openFolder(folder)
        }

        let prefix = servicePrefix(text, words: words, services: store.services)

        if store.directionsEnabled {
            if let first = words.first, AddressText.fold(first.word) == AddressText.fold(AddressText.reservedDirections) {
                return explicitDirections(rest(of: text, after: first.range), store: store)
            }
            if let p = prefix, p.service.id == AddressServiceDefaults.mapID, p.rest.contains(",") {
                let parts = points(p.rest)
                guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return .invalid(routeFormatHint) }
                return routeCommand(origin: parts[0], destination: parts[1])
            }
        }

        if let p = prefix, p.service.supportsSearch {
            guard let url = AddressTemplate.url(p.service.searchTemplate, query: p.rest) else {
                return .invalid("'\(p.service.name)' 검색 주소를 만들 수 없습니다. 설정을 확인해 주세요.")
            }
            return .openURL(url)
        }

        // Last before the search choice: `A, B` with exactly two places. A service that searches (`구글 고양이, 강아지`)
        // and an exact name already took their input above.
        if store.directionsEnabled, text.contains(",") {
            let parts = points(text)
            if parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
               AddressInput.classify(parts[0]) != .url, AddressInput.classify(parts[1]) != .url {
                return routeCommand(origin: parts[0], destination: parts[1])
            }
        }
        return .pickEngine(text)
    }

    /// `/` (optionally `/네`) in the address field: every enabled service once under its canonical name,
    /// built-in commands (Hana, AI, directions), and registered app shortcuts.
    /// Only while the text is `/` followed by a name prefix without spaces; empty = not a command list.
    static func slashChoices(_ raw: String, store: AddressSearchStore) -> [SlashChoice] {
        let text = raw.drop(while: { $0.isWhitespace })
        guard text.hasPrefix("/") else { return [] }
        let typed = text.dropFirst()
        guard !typed.contains(where: { $0.isWhitespace }) else { return [] }
        let filter = AddressText.fold(String(typed))
        func matches(_ names: [String]) -> Bool {
            filter.isEmpty || names.contains { AddressText.fold($0).hasPrefix(filter) }
        }
        var out: [SlashChoice] = []
        // Group 1: Enabled services with search support (hint: "검색어")
        for s in store.services where s.enabled && s.supportsSearch && matches(s.allNames) {
            out.append(SlashChoice(id: s.id, name: s.name, hint: "검색어", icon: .site(homeURL: s.homeURL)))
        }
        // Group 2: Enabled site rows without search (hint: "홈 열기") followed by enabled 길찾기
        for s in store.services where s.enabled && !s.supportsSearch && matches(s.allNames) {
            out.append(SlashChoice(id: s.id, name: s.name, hint: "홈 열기", icon: .site(homeURL: s.homeURL)))
        }
        if store.directionsEnabled, matches([AddressText.reservedDirections]) {
            out.append(SlashChoice(id: "directions", name: AddressText.reservedDirections, hint: "출발지, 도착지", icon: .symbol("map")))
        }
        // Group 3: Hana companion rows and generic AI
        if matches(["하나", "하나야", "하나씨"]) {
            out.append(SlashChoice(id: "hana-chat", name: "하나", hint: "대화", icon: .symbol("bubble.left.and.bubble.right")))
        }
        if matches(["하나 새창"]) {
            out.append(SlashChoice(id: "hana-window", name: "하나 새창", hint: "별도 창", icon: .symbol("macwindow.badge.plus")))
        }
        if matches(["새대화", "새하나"]) {
            out.append(SlashChoice(id: "hana-fresh", name: "새대화", hint: "새 대화", icon: .symbol("plus.bubble")))
        }
        if matches(["맥스"]) {
            out.append(SlashChoice(id: "hana-max", name: "맥스", hint: "맥스 대화", icon: .symbol("sparkles.rectangle.stack")))
        }
        if matches(["ai", "인공지능"]) {
            out.append(SlashChoice(id: "ai-panel", name: "AI", hint: "AI 대화창 열기", icon: .symbol("sparkles")))
        }
        // Group 4: Registered app shortcuts
        for app in store.appShortcuts where matches([app.alias]) {
            out.append(SlashChoice(id: "app-\(app.id)", name: app.alias, hint: "앱 실행", icon: .app(appPath: app.appPath, bundleIdentifier: app.bundleIdentifier)))
        }
        // Group 5: Folder shortcuts (including built-in /Applications fallback)
        for folder in store.folderShortcuts where matches(folder.allNames) {
            out.append(SlashChoice(id: "folder-\(folder.id)", name: folder.alias, hint: "폴더 열기", icon: .symbol("folder.fill")))
        }
        return out
    }

    /// Longest enabled name/alias that starts the text and is followed by whitespace (`네이버웹툰` never matches `네이버`).
    private static func servicePrefix(_ text: String, words: [(word: String, range: Range<String.Index>)],
                                      services: [AddressService]) -> (service: AddressService, rest: String)? {
        let folded = words.map { AddressText.fold($0.word) }
        var best: (service: AddressService, count: Int)?
        for s in services where s.enabled {
            for name in s.allNames {
                let parts = AddressText.fold(name).split(separator: " ").map(String.init)
                guard !parts.isEmpty, folded.count > parts.count, Array(folded.prefix(parts.count)) == parts else { continue }
                if parts.count > (best?.count ?? 0) { best = (s, parts.count) }
            }
        }
        guard let best else { return nil }
        return (best.service, rest(of: text, after: words[best.count - 1].range))
    }

    private static func rest(of text: String, after range: Range<String.Index>) -> String {
        String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    }

    private static func points(_ s: String) -> [String] {
        s.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func routeCommand(origin: String, destination: String) -> AddressCommand {
        guard origin.count <= AddressText.maxPlaceLength, destination.count <= AddressText.maxPlaceLength else {
            return .invalid("장소 이름이 너무 깁니다.")
        }
        return .route(RouteRequest(origin: .place(origin), destination: destination))
    }

    /// `길찾기 도착지` / `길찾기 도착지,` (current location → destination) and `길찾기 출발지, 도착지`.
    private static func explicitDirections(_ rest: String, store: AddressSearchStore) -> AddressCommand {
        guard !rest.isEmpty else { return .invalid("도착지를 입력하세요. 예) 길찾기 부산서면") }
        let parts = points(rest)
        guard parts.allSatisfy({ $0.count <= AddressText.maxPlaceLength }) else { return .invalid("장소 이름이 너무 깁니다.") }
        switch parts.count {
        case 1:
            return .route(RouteRequest(origin: store.departFromCurrentLocation ? .currentLocation : .ask, destination: parts[0]))
        case 2:
            if parts[0].isEmpty { return .invalid("출발지를 입력하세요. 예) 길찾기 장항동, 부산서면") }
            if parts[1].isEmpty { return .route(RouteRequest(origin: .currentLocation, destination: parts[0])) }
            return .route(RouteRequest(origin: .place(parts[0]), destination: parts[1]))
        default:
            return .invalid("출발지와 도착지 두 곳만 입력할 수 있습니다.")
        }
    }
}

// MARK: - Naver map route address

/// The public Naver web map route (car) address: `/p/directions/{x},{y},{name},,/{x},{y},{name},,/-/car`
/// with Web Mercator meters. The names are percent-encoded values, so a comma or slash in a name cannot split a field.
/// Whether the route page accepts exactly this form is to be confirmed on the live site (see the result notes).
enum NaverMapRoute {
    static func webMercator(latitude: Double, longitude: Double) -> (x: Double, y: Double) {
        let radius = 6378137.0
        let lat = max(min(latitude, 85.05112878), -85.05112878)
        return (radius * longitude * .pi / 180, radius * log(tan(.pi / 4 + lat * .pi / 360)))
    }

    static func url(origin: RoutePoint, destination: RoutePoint) -> URL? {
        func segment(_ p: RoutePoint) -> String? {
            let m = webMercator(latitude: p.latitude, longitude: p.longitude)
            guard m.x.isFinite, m.y.isFinite else { return nil }
            return String(format: "%.7f,%.7f,", m.x, m.y) + AddressTemplate.encode(p.name) + ",,"
        }
        guard let from = segment(origin), let to = segment(destination) else { return nil }
        var c = URLComponents()
        c.scheme = "https"
        c.host = "map.naver.com"
        c.percentEncodedPath = "/p/directions/" + from + "/" + to + "/-/car"
        return c.url
    }
}

struct RoutePoint: Equatable {
    var name: String
    var latitude: Double
    var longitude: Double
}

// MARK: - One-shot current location

/// One user-initiated location read. The system permission prompt appears only if the permission is still undecided;
/// a refusal, timeout or cancel just ends the read. The position is kept in memory for this call only.
@MainActor
final class OneShotLocation: NSObject, CLLocationManagerDelegate {
    enum Failure: Error {
        case denied, unavailable, timedOut, cancelled

        var message: String {
            switch self {
            case .denied: return "현재 위치 권한이 없습니다. 출발지를 직접 입력해 주세요."
            case .timedOut: return "현재 위치를 확인하지 못했습니다. 출발지를 직접 입력해 주세요."
            case .unavailable, .cancelled: return "현재 위치를 알 수 없습니다. 출발지를 직접 입력해 주세요."
            }
        }
    }

    private var manager: CLLocationManager?
    private var continuation: CheckedContinuation<Result<CLLocationCoordinate2D, Failure>, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var askedPermission = false
    private var requested = false
    /// Bumped by every `fetch`. The manager (compared by ===) and this token tie each delegate and timeout callback to the
    /// one fetch that created it, so a queued callback of a cancelled fetch can never complete a newer one.
    private var token = 0

    func fetch(timeout: TimeInterval = 10) async -> Result<CLLocationCoordinate2D, Failure> {
        cancel()
        askedPermission = false
        requested = false
        token &+= 1
        let mine = token
        return await withCheckedContinuation { (cont: CheckedContinuation<Result<CLLocationCoordinate2D, Failure>, Never>) in
            continuation = cont
            let m = CLLocationManager()
            m.delegate = self
            m.desiredAccuracy = kCLLocationAccuracyHundredMeters
            manager = m
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.finish(.failure(.timedOut), token: mine)
            }
            evaluate(m.authorizationStatus, from: m)
        }
    }

    func cancel() {
        finish(.failure(.cancelled))
    }

    private func evaluate(_ status: CLAuthorizationStatus, from source: CLLocationManager) {
        guard continuation != nil, let m = manager, source === m else { return }
        switch status {
        case .notDetermined:
            if !askedPermission {
                askedPermission = true
                m.requestWhenInUseAuthorization()
            }
        case .authorizedAlways, .authorizedWhenInUse:
            if !requested {
                requested = true
                m.requestLocation()
            }
        default:
            finish(.failure(.denied), from: source)
        }
    }

    /// Completes the current fetch only when the callback comes from the manager that fetch created.
    private func finish(_ result: Result<CLLocationCoordinate2D, Failure>, from source: CLLocationManager) {
        guard continuation != nil, let m = manager, source === m else { return }
        finish(result)
    }

    /// Completes the current fetch only when the callback belongs to fetch number `token`.
    private func finish(_ result: Result<CLLocationCoordinate2D, Failure>, token: Int) {
        guard continuation != nil, token == self.token else { return }
        finish(result)
    }

    private func finish(_ result: Result<CLLocationCoordinate2D, Failure>) {
        timeoutTask?.cancel()
        timeoutTask = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        let c = continuation
        continuation = nil
        c?.resume(returning: result)
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        // The queued task holds the original manager strongly, so it cannot be freed (and its address reused by a
        // newer manager) before the identity check inside the task.
        Task { @MainActor in self.evaluate(status, from: manager) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last, loc.horizontalAccuracy >= 0 else { return }
        let lat = loc.coordinate.latitude
        let lon = loc.coordinate.longitude
        Task { @MainActor in self.finish(.success(CLLocationCoordinate2D(latitude: lat, longitude: lon)), from: manager) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let denied = (error as? CLError)?.code == .denied
        Task { @MainActor in self.finish(.failure(denied ? .denied : .unavailable), from: manager) }
    }
}

// MARK: - Route flow (place lookup, choice, open)

/// One 길찾기 attempt of one browser tab. Names are looked up only after the user pressed Enter (never per keystroke);
/// a lookup, a location read or a pending choice belongs to `generation` and to the tab that started it, and its
/// result is dropped (no navigation, no new tab) once the user cancelled, started another command or left that tab.
@MainActor
final class AddressRouteFlow: ObservableObject {
    struct Candidate: Identifiable, Equatable {
        let id = UUID()
        let name: String
        let detail: String
        let latitude: Double
        let longitude: Double
    }

    struct Choice: Equatable {
        let query: String
        let isOrigin: Bool
        let candidates: [Candidate]
    }

    enum Phase: Equatable {
        case idle
        case working(String)
        case choosing(Choice)
        case needOrigin(String)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    private var generation = 0
    private var task: Task<Void, Never>?
    private var activeSearch: MKLocalSearch?
    private let locator = OneShotLocation()
    private var choiceContinuation: CheckedContinuation<Candidate?, Never>?
    private weak var owner: LoginBrowserModel?
    private weak var appModel: AppModel?
    private var destinationText = ""
    /// What the tab showed when the user pressed Enter. If the tab shows something else when the route is ready
    /// (an external link reused it, the user opened a page meanwhile), the route is dropped instead of replacing it.
    private var startURL: URL?
    private var startedAtHome = true
    private var startAttempt = 0

    var isPresented: Bool { phase != .idle }

    func start(_ request: RouteRequest, owner: LoginBrowserModel, appModel: AppModel, keepingStartPage: Bool = false) {
        cancelWork()
        generation += 1
        let gen = generation
        self.owner = owner
        self.appModel = appModel
        if !keepingStartPage {
            startURL = owner.currentURL
            startedAtHome = owner.isShowingHome
            startAttempt = owner.logicalAttemptId
        }
        destinationText = request.destination
        if case .ask = request.origin {
            phase = .needOrigin("출발지를 입력하세요.")
            return
        }
        phase = .working("장소를 찾는 중…")
        task = Task { [weak self] in await self?.run(request, generation: gen) }
    }

    /// Manual origin after "ask" / a refused or failed location read.
    func submitOrigin(_ text: String) {
        let origin = AddressText.normalizedInput(text)
        guard let owner, let appModel else { cancel(); return }
        guard !origin.isEmpty, origin.count <= AddressText.maxPlaceLength, !origin.contains(","),
              !AddressText.looksLikeAccount(origin) else {
            phase = .needOrigin("출발지를 한 곳만 알맞게 입력해 주세요.")
            return
        }
        start(RouteRequest(origin: .place(origin), destination: destinationText), owner: owner, appModel: appModel,
              keepingStartPage: true)
    }

    func choose(_ candidate: Candidate) {
        guard let k = choiceContinuation else { return }
        choiceContinuation = nil
        phase = .working("경로를 만드는 중…")
        k.resume(returning: candidate)
    }

    func cancel() {
        cancelWork()
        generation += 1
        phase = .idle
    }

    private func cancelWork() {
        task?.cancel()
        task = nil
        activeSearch?.cancel()
        activeSearch = nil
        locator.cancel()
        let k = choiceContinuation
        choiceContinuation = nil
        k?.resume(returning: nil)
    }

    private func isCurrent(_ gen: Int) -> Bool {
        gen == generation && !Task.isCancelled
    }

    private func run(_ request: RouteRequest, generation gen: Int) async {
        let origin: RoutePoint
        switch request.origin {
        case .currentLocation:
            phase = .working("현재 위치를 확인하는 중…")
            let result = await locator.fetch()
            guard isCurrent(gen) else { return }
            switch result {
            case .success(let c):
                guard Self.inKorea(c.latitude, c.longitude) else {
                    phase = .needOrigin("현재 위치가 한국 밖입니다. 출발지를 직접 입력해 주세요.")
                    return
                }
                origin = RoutePoint(name: "현재 위치", latitude: c.latitude, longitude: c.longitude)
            case .failure(let why):
                phase = .needOrigin(why.message)
                return
            }
        case .place(let name):
            guard let p = await resolve(name, isOrigin: true, generation: gen) else { return }
            origin = p
        case .ask:
            return
        }
        guard isCurrent(gen) else { return }
        guard let destination = await resolve(request.destination, isOrigin: false, generation: gen) else { return }
        guard isCurrent(gen) else { return }
        guard let owner, let appModel, appModel.tabs.contains(where: { $0 === owner }),
              appModel.selectedTabID == owner.tabID, appModel.selectedTab == .browser,
              owner.currentURL == startURL, owner.isShowingHome == startedAtHome,
              owner.logicalAttemptId == startAttempt else {
            phase = .idle   // the tab is no longer in front or now shows something else: nothing is opened
            return
        }
        guard let url = NaverMapRoute.url(origin: origin, destination: destination) else {
            phase = .failed("길찾기 주소를 만들지 못했습니다.")
            return
        }
        phase = .idle
        owner.open(url.absoluteString)
    }

    /// One place: a single result is used; several results are always shown for the user to choose from.
    private func resolve(_ query: String, isOrigin: Bool, generation gen: Int) async -> RoutePoint? {
        guard isCurrent(gen) else { return nil }
        phase = .working(isOrigin ? "출발지를 찾는 중…" : "도착지를 찾는 중…")
        let found: [Candidate]
        do {
            found = try await searchPlaces(query)
        } catch {
            if isCurrent(gen) { phase = .failed("장소를 검색하지 못했습니다. 잠시 뒤 다시 시도해 주세요.") }
            return nil
        }
        guard isCurrent(gen) else { return nil }
        guard let first = found.first else {
            phase = .failed("'\(query)' 장소를 찾지 못했습니다. 더 자세한 이름으로 입력해 보세요.")
            return nil
        }
        var chosen = first
        if found.count > 1 {
            let picked: Candidate? = await withCheckedContinuation { (cont: CheckedContinuation<Candidate?, Never>) in
                choiceContinuation = cont
                phase = .choosing(Choice(query: query, isOrigin: isOrigin, candidates: found))
            }
            guard isCurrent(gen), let picked else { return nil }
            chosen = picked
        }
        return RoutePoint(name: chosen.name, latitude: chosen.latitude, longitude: chosen.longitude)
    }

    /// Apple place search (MapKit), biased to and limited to Korea because the route page is Naver's.
    private func searchPlaces(_ query: String) async throws -> [Candidate] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 36.0, longitude: 127.8),
                                            span: MKCoordinateSpan(latitudeDelta: 6.5, longitudeDelta: 5.5))
        let search = MKLocalSearch(request: request)
        activeSearch = search
        defer { activeSearch = nil }
        let response: MKLocalSearch.Response
        do {
            response = try await search.start()
        } catch let e as MKError where e.code == .placemarkNotFound {
            return []
        }
        var out: [Candidate] = []
        for item in response.mapItems {
            let c = item.placemark.coordinate
            guard CLLocationCoordinate2DIsValid(c), Self.inKorea(c.latitude, c.longitude) else { continue }
            let rawName = (item.name ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
            let name = String((rawName.isEmpty ? query : rawName).prefix(60))
            if out.contains(where: { $0.name == name && abs($0.latitude - c.latitude) < 0.0005 && abs($0.longitude - c.longitude) < 0.0005 }) {
                continue
            }
            out.append(Candidate(name: name, detail: item.placemark.title ?? "", latitude: c.latitude, longitude: c.longitude))
            if out.count == 5 { break }
        }
        return out
    }

    private static func inKorea(_ lat: Double, _ lon: Double) -> Bool {
        (33.0...38.7).contains(lat) && (124.5...132.0).contains(lon)
    }
}

struct AddressRouteSheet: View {
    @ObservedObject var flow: AddressRouteFlow
    @State private var originText = ""
    @Environment(\.bkPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("길찾기").font(.headline)
            switch flow.phase {
            case .idle:
                EmptyView()
            case .working(let text):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(text)
                }
            case .choosing(let choice):
                Text("\(choice.isOrigin ? "출발지" : "도착지") '\(choice.query)': 장소를 선택하세요")
                    .font(.subheadline)
                ForEach(choice.candidates) { c in
                    Button { flow.choose(c) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.name).lineLimit(1)
                            if !c.detail.isEmpty {
                                Text(c.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                }
            case .needOrigin(let message):
                Text(message).font(.subheadline)
                HStack(spacing: 8) {
                    TextField("출발지", text: $originText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { flow.submitOrigin(originText) }
                    Button("길찾기") { flow.submitOrigin(originText) }
                        .buttonStyle(.bkProminent)
                        .disabled(originText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            case .failed(let message):
                Text(message).font(.subheadline).foregroundColor(palette.dangerColor)
            }
            HStack {
                Spacer()
                Button(flow.phase.isFailed ? "닫기" : "취소") { flow.cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

private extension AddressRouteFlow.Phase {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - Site icon

/// The site's own favicon from the shared bookmark icon cache; a neutral globe until (or unless) there is one.
struct SiteFaviconView: View {
    let homeURL: String
    var size: CGFloat = 20
    @ObservedObject private var appearanceManager = BookmarkAppearanceManager.shared

    var body: some View {
        Group {
            if let favicon = appearanceManager.appearance(for: homeURL)?.favicon {
                Image(nsImage: favicon).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "globe").foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .task(id: homeURL) { appearanceManager.loadIfNeeded(for: homeURL) }
        .accessibilityHidden(true)
    }
}

// MARK: - Site row reordering

// A row is dragged with the pointer alone (no system drag session), so nothing can leave the settings screen.

/// Where the dragged row lands if the mouse button is released now.
private struct SiteDropTarget: Equatable {
    let rowID: String
    let after: Bool
}

private struct SiteDrag: Equatable {
    let id: String
    /// Stays valid while the list scrolls under a pointer that does not move.
    var windowPoint: CGPoint
    /// nil = outside the list: releasing here changes nothing.
    var target: SiteDropTarget?
}

/// Measured list geometry, all in the site list's coordinate space. A plain reference: measuring never redraws.
@MainActor
private final class SiteListGeometry {
    var rows: [String: CGRect] = [:]
    /// Fills the list, so it shares its coordinates and reaches the enclosing scroll view.
    weak var anchor: NSView?

    private static let slack: CGFloat = 24
    private static let scrollEdge: CGFloat = 36
    private static let scrollStep: CGFloat = 12

    /// The gap nearest to `point`: above the first row whose middle is below it, otherwise after the last row.
    func target(at point: CGPoint, order: [String]) -> SiteDropTarget? {
        guard let anchor else { return nil }
        let reach = anchor.bounds.insetBy(dx: -Self.slack, dy: -Self.slack)
        let seen = anchor.visibleRect.insetBy(dx: -Self.slack, dy: -Self.slack)
        guard reach.contains(point), seen.contains(point) else { return nil }
        if let id = order.first(where: { rows[$0].map { point.y < $0.midY } ?? false }) {
            return SiteDropTarget(rowID: id, after: false)
        }
        return order.last.map { SiteDropTarget(rowID: $0, after: true) }
    }

    /// Scrolls one step while the pointer is held at the top or bottom edge and more of the list is hidden there.
    func autoscroll(windowPoint: CGPoint) {
        guard let anchor else { return }
        let point = anchor.convert(windowPoint, from: nil)
        let visible = anchor.visibleRect
        guard !visible.isEmpty, point.x >= -Self.slack, point.x <= anchor.bounds.maxX + Self.slack else { return }
        let above = visible.minY + Self.scrollEdge - point.y
        let below = point.y - (visible.maxY - Self.scrollEdge)
        let strip: CGRect
        if below > 0, visible.maxY < anchor.bounds.maxY - 0.5 {
            let step = max(1, Self.scrollStep * min(1, below / Self.scrollEdge))
            strip = CGRect(x: visible.minX, y: visible.maxY + step - 1, width: 1, height: 1)
        } else if above > 0, visible.minY > anchor.bounds.minY + 0.5 {
            let step = max(1, Self.scrollStep * min(1, above / Self.scrollEdge))
            strip = CGRect(x: visible.minX, y: visible.minY - step, width: 1, height: 1)
        } else {
            return
        }
        anchor.scrollToVisible(strip)
    }
}

private struct SiteListAnchor: NSViewRepresentable {
    let geometry: SiteListGeometry

    final class AnchorView: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        geometry.anchor = view
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) { geometry.anchor = view }
}

// MARK: - 지정 단축키 표시

/// 호스트가 등록한 전역 단축키(행 식별자별). 호스트 없이 실행하면 비어 있다.
@MainActor
final class AddressShortcutKeys: ObservableObject {
    static let shared = AddressShortcutKeys()
    @Published var keys: [String: [String]] = [:]
}

struct AddressShortcutKeysLabel: View {
    let key: String
    @ObservedObject private var shortcuts = AddressShortcutKeys.shared

    var body: some View {
        if let keys = shortcuts.keys[key], !keys.isEmpty {
            Text(keys.joined(separator: "  "))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .accessibilityLabel("단축키 \(keys.joined(separator: ", "))")
        }
    }
}

// MARK: - Settings ("주소창·검색" part of the sidebar)

struct AddressEditorTarget: Identifiable {
    let id = UUID()
    /// nil = a new custom site.
    let serviceID: String?
}

struct AddressSearchSettingsView: View {
    @ObservedObject var store: AddressSearchStore
    @Environment(\.bkPalette) private var palette
    @State private var editing: AddressEditorTarget?
    @State private var showingAddApp = false
    @State private var editingShortcut: AppShortcut?
    @State private var showingAddFolder = false
    @State private var editingFolder: FolderShortcut?
    @ObservedObject private var contactsIndex = LocalContactsIndex.shared
    @State private var message: String?
    @State private var confirmRestoreAll = false
    @State private var drag: SiteDrag?
    /// Falls back to false when the system cancels a drag without ending it.
    @GestureState private var dragIsLive = false
    @State private var siteList = SiteListGeometry()
    /// A failed row change is also shown right under that row.
    @State private var rowError: (id: String, text: String)?

    private static let siteListSpace = "address-site-list"
    private static let siteRowHeight: CGFloat = 44
    private static let shortcutColumnWidth: CGFloat = 60
    private static let recommendColumnWidth: CGFloat = 64
    private static let editColumnWidth: CGFloat = 52
    /// Wide windows keep names next to their controls; narrower ones shrink every card of this screen.
    private static let contentMaxWidth: CGFloat = 520
    private static let appNameMaxWidth: CGFloat = 260

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let warning = store.loadWarning {
                Text(warning).font(.caption).foregroundStyle(.httWarn)
            }

            // 1. 길찾기
            GroupBox("길찾기") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Toggle("길찾기 사용", isOn: Binding(
                            get: { store.directionsEnabled },
                            set: { message = store.setDirectionsEnabled($0) }))
                        Spacer(minLength: 0)
                        AddressShortcutKeysLabel(key: "directions")
                    }
                    Toggle("출발지가 없으면 현재 위치에서 출발", isOn: Binding(
                        get: { store.departFromCurrentLocation },
                        set: { message = store.setDepartFromCurrentLocation($0) }))
                        .disabled(!store.directionsEnabled)
                    LabeledContent("이동 수단", value: "자동차")
                }
                .padding(8)
            }

            // 2. 바로가기 사이트 (incl 사이트 추가)
            GroupBox("바로가기 사이트") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("이름 부분을 끌어 순서를 바꿉니다(추천 검색에도 적용). '바로가기'는 이름 입력, '추천 검색'은 일반 검색어 목록에 표시하며 {query} 검색 주소가 필요합니다. 직접 추가한 사이트는 '수정'에서 삭제합니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            Text("사이트").frame(maxWidth: .infinity, alignment: .leading)
                            Text("바로가기").frame(width: Self.shortcutColumnWidth)
                            Text("추천 검색").frame(width: Self.recommendColumnWidth)
                            Color.clear.frame(width: Self.editColumnWidth, height: 1)
                        }
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                        Divider()
                        ForEach(store.services) { service in
                            row(service)
                        }
                    }
                    .background(SiteListAnchor(geometry: siteList))
                    .coordinateSpace(.named(Self.siteListSpace))
                    .onChange(of: dragIsLive) { _, live in
                        if !live { drag = nil }
                    }
                    .task(id: drag?.id) { await autoscrollWhileDragging() }
                    HStack {
                        Button("사이트 추가") { editing = AddressEditorTarget(serviceID: nil) }
                            .buttonStyle(.bordered)
                        Button("기본 사이트 모두 기본값으로") { confirmRestoreAll = true }
                            .buttonStyle(.bordered)
                    }
                    if let message {
                        Text(message).font(.caption).foregroundColor(palette.dangerColor)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 3. 앱 바로가기 (incl 앱 추가 및 홈브로 기본 등록)
            GroupBox("앱 바로가기") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("주소창에 이름(예: 카카오톡, 홈브로)을 입력하면 앱을 실행하고 등록한 단계(텍스트/Tab/Return)를 입력합니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if store.appShortcuts.isEmpty {
                        Text("등록된 앱 바로가기가 없습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(store.appShortcuts) { shortcut in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(shortcut.alias)
                                            .font(.subheadline.bold())
                                        if !shortcut.steps.isEmpty {
                                            Text("\(shortcut.steps.count)단계")
                                                .font(.caption2)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(RoundedRectangle(cornerRadius: 4).fill(palette.surface2Color))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(shortcut.displayName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: Self.appNameMaxWidth, alignment: .leading)
                                Button("수정") {
                                    editingShortcut = shortcut
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button("삭제") {
                                    message = store.deleteAppShortcut(id: shortcut.id)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Spacer(minLength: 0)
                                AddressShortcutKeysLabel(key: "app:" + shortcut.id)
                            }
                            Divider()
                        }
                    }

                    HStack(spacing: 8) {
                        Button("앱 추가") {
                            editingShortcut = nil
                            showingAddApp = true
                        }
                        .buttonStyle(.bordered)

                        Button("홈브로 기본값 설치") {
                            message = store.installHomebrewDefaultShortcut()
                        }
                        .buttonStyle(.bordered)
                        .help("터미널 새 창에서 brew 업데이트 명령어를 입력 대기하는 '홈브로' 단축키를 설치합니다.")
                    }
                    if let message {
                        Text(message).font(.caption).foregroundColor(palette.dangerColor)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 3-2. 폴더 바로가기
            GroupBox("폴더 바로가기") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("주소창에 별명을 입력해 Finder에서 폴더를 바로 열 수 있습니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if store.folderShortcuts.isEmpty {
                        Text("등록된 폴더 바로가기가 없습니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 4)
                    } else {
                        ForEach(store.folderShortcuts) { folder in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(folder.alias)
                                        .font(.subheadline.bold())
                                    if !folder.aliases.isEmpty {
                                        Text(folder.aliases.joined(separator: ", "))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Text(folder.folderPath)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: Self.appNameMaxWidth, alignment: .leading)
                                Button("수정") {
                                    editingFolder = folder
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button("삭제") {
                                    message = store.deleteFolderShortcut(id: folder.id)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Spacer(minLength: 0)
                                AddressShortcutKeysLabel(key: "folder:" + folder.id)
                            }
                            Divider()
                        }
                    }

                    Button("폴더 추가") {
                        editingFolder = nil
                        showingAddFolder = true
                    }
                    .buttonStyle(.bordered)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 3-3. 연락처 검색 (선택)
            GroupBox("연락처 검색 (선택)") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("주소창에서 로컬 연락처 검색", isOn: Binding(
                        get: { store.contactsSearchEnabled },
                        set: { enabled in
                            _ = store.setContactsSearchEnabled(enabled)
                            if enabled {
                                contactsIndex.requestAccessAndLoadIfNeeded()
                            } else {
                                contactsIndex.clearCache()
                            }
                        }
                    ))
                    Text("이름, 전화번호, 회사, 이메일로 검색해 전화 걸기 또는 메시지 보내기를 선택할 수 있습니다. 연락처 정보는 이 Mac 안에서만 쓰이며 외부로 전송되지 않습니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if store.contactsSearchEnabled {
                        HStack(spacing: 8) {
                            Text(contactsIndex.statusDescription)
                                .font(.caption2)
                                .foregroundColor(contactsIndex.isAuthorized ? palette.text2Color : palette.warnColor)
                            if contactsIndex.authorizationStatus == .denied {
                                Button("시스템 설정 열기") {
                                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
                                        NSWorkspace.shared.open(url)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 4. 입력 예시
            GroupBox("입력 예시") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI · 인공지능 · 하나 · 새대화 · 하나 새창")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    example("AI", "기본 AI 대화창 열기")
                    example("구글", "Google 홈 열기")
                    example("네이버 날씨", "네이버에서 날씨 검색")
                    example("지도 장항동", "네이버 지도에서 장소 검색")
                    example("길찾기 부산서면", "현재 위치에서 부산서면까지")
                    example("길찾기 장항동, 부산서면", "출발지, 도착지")
                    example("카카오톡", "등록된 카카오톡 앱 바로 실행")
                    example("그 밖의 검색어", "추천 검색 목록에서 고르기")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            // 5. 명령줄로 사이트 열기 (supporting content at the end)
            GroupBox("명령줄로 사이트 열기") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("터미널에서 아래 명령으로 사이트를 바로 엽니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    HStack {
                        Text(#"open -a "/Applications/HanTool.app" "https://www.youtube.com""#)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        Spacer()
                        Button("복사") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(#"open -a "/Applications/HanTool.app" "https://www.youtube.com""#, forType: .string)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $editing) { target in
            AddressServiceEditorSheet(store: store, serviceID: target.serviceID) { editing = nil }
                .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingAddApp) {
            AddressAppEditorSheet(store: store, shortcut: nil) {
                showingAddApp = false
            }
            .byungkiThemed(palette)
        }
        .sheet(item: $editingShortcut) { shortcut in
            AddressAppEditorSheet(store: store, shortcut: shortcut) {
                editingShortcut = nil
            }
            .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingAddFolder) {
            AddressFolderEditorSheet(store: store, shortcut: nil) {
                showingAddFolder = false
            }
            .byungkiThemed(palette)
        }
        .sheet(item: $editingFolder) { folder in
            AddressFolderEditorSheet(store: store, shortcut: folder) {
                editingFolder = nil
            }
            .byungkiThemed(palette)
        }
        .confirmationDialog("기본 사이트 \(AddressServiceDefaults.all.count)개를 기본값으로 되돌릴까요?", isPresented: $confirmRestoreAll) {
            Button("기본값으로 되돌리기") {
                rowError = nil
                message = store.restoreAllDefaults()
            }
            Button("취소", role: .cancel) {}
        }
    }

    /// Columns: draggable site identity, 바로가기, 추천 검색, 수정.
    private func row(_ service: AddressService) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    identity(service)
                    Toggle("바로가기", isOn: Binding(
                        get: { service.enabled },
                        set: { report(store.setEnabled(id: service.id, $0), row: service.id) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .frame(width: Self.shortcutColumnWidth)
                        .accessibilityLabel("\(service.name) 바로가기")
                    Toggle("추천 검색", isOn: Binding(
                        get: { service.recommended && service.canRecommend },
                        set: { report(store.setRecommended(id: service.id, $0), row: service.id) }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!service.canRecommend)
                        .frame(width: Self.recommendColumnWidth)
                        .help(service.canRecommend ? "일반 검색어를 입력할 때 이 사이트를 검색 목록에 보여 줍니다."
                                                   : "{query}가 들어간 검색 주소가 있어야 켤 수 있습니다. '수정'에서 입력하세요.")
                        .accessibilityLabel("\(service.name) 추천 검색")
                    Button("수정") { editing = AddressEditorTarget(serviceID: service.id) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(width: Self.editColumnWidth)
                        .accessibilityLabel("\(service.name) 수정")
                }
                .frame(height: Self.siteRowHeight)
                Divider()
            }
            .background(palette.accentColor.opacity(drag?.id == service.id ? 0.16 : 0))
            .overlay(alignment: drag?.target?.after == true ? .bottom : .top) {
                if drag?.target?.rowID == service.id {
                    Capsule().fill(palette.accentColor).frame(height: 4).allowsHitTesting(false)
                }
            }
            if let rowError, rowError.id == service.id {
                Text(rowError.text).font(.caption).foregroundColor(palette.dangerColor).padding(.vertical, 2)
            }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.siteListSpace)) } action: {
            siteList.rows[service.id] = $0
        }
    }

    /// Grip, favicon, name and home address: the whole area is the drag handle. The context menu moves without dragging.
    private func identity(_ service: AddressService) -> some View {
        let index = store.services.firstIndex { $0.id == service.id } ?? 0
        let last = store.services.count - 1
        return HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.secondary)
                .frame(width: 16)
                .accessibilityHidden(true)
            SiteFaviconView(homeURL: service.homeURL)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name).font(.subheadline.bold()).lineLimit(1)
                Text(verbatim: service.homeURL)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            AddressShortcutKeysLabel(key: "service:" + service.id)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .pointerStyle(drag == nil ? .grabIdle : .grabActive)
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.siteListSpace))
                .updating($dragIsLive) { _, live, _ in live = true }
                .onChanged { dragMoved(service.id, to: $0.location) }
                .onEnded { dragEnded(service.id, at: $0.location) }
        )
        .help("끌어서 순서 바꾸기 · \(service.homeURL)")
        .contextMenu {
            Button("맨 위로 이동") { move(service.id, toIndex: 0) }.disabled(index == 0)
            Button("위로 이동") { move(service.id, toIndex: index - 1) }.disabled(index == 0)
            Button("아래로 이동") { move(service.id, toIndex: index + 1) }.disabled(index >= last)
            Button("맨 아래로 이동") { move(service.id, toIndex: last) }.disabled(index >= last)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "위로 이동") { move(service.id, toIndex: index - 1) }
        .accessibilityAction(named: "아래로 이동") { move(service.id, toIndex: index + 1) }
    }

    private func dragMoved(_ id: String, to location: CGPoint) {
        guard let anchor = siteList.anchor else { return }
        drag = SiteDrag(id: id, windowPoint: anchor.convert(location, to: nil),
                        target: siteList.target(at: location, order: store.services.map(\.id)))
    }

    /// The only place a drag changes the order: a release inside the list.
    private func dragEnded(_ id: String, at location: CGPoint) {
        drag = nil
        if let target = siteList.target(at: location, order: store.services.map(\.id)) {
            move(id, to: target.rowID, after: target.after)
        }
    }

    /// Keeps the list moving and the insertion line current while the pointer rests at an edge or the wheel scrolls.
    private func autoscrollWhileDragging() async {
        while !Task.isCancelled, let current = drag {
            siteList.autoscroll(windowPoint: current.windowPoint)
            if let anchor = siteList.anchor {
                let target = siteList.target(at: anchor.convert(current.windowPoint, from: nil),
                                             order: store.services.map(\.id))
                if drag?.target != target { drag?.target = target }
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Moves a site so that it ends up at row `index`.
    private func move(_ id: String, toIndex index: Int) {
        guard store.services.indices.contains(index),
              let from = store.services.firstIndex(where: { $0.id == id }), from != index else { return }
        move(id, to: store.services[index].id, after: index > from)
    }

    private func move(_ id: String, to targetID: String, after: Bool) {
        report(store.move(id: id, to: targetID, after: after), row: id)
    }

    private func report(_ error: String?, row id: String) {
        message = error
        rowError = error.map { (id: id, text: $0) }
    }

    private func example(_ input: String, _ result: String) -> some View {
        HStack(spacing: 6) {
            Text(input).font(.system(.caption, design: .monospaced))
            Text("→ \(result)").font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct AddressAppEditorSheet: View {
    @ObservedObject var store: AddressSearchStore
    let shortcut: AppShortcut?
    let onClose: () -> Void
    @State private var alias = ""
    @State private var selectedAppURL: URL?
    @State private var steps: [ShortcutStep] = []
    @State private var errorMessage: String?
    @Environment(\.bkPalette) private var palette

    private var isEditing: Bool { shortcut != nil }

    private var appName: String? {
        selectedAppURL?.deletingPathExtension().lastPathComponent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isEditing ? "앱 단축키 수정" : "앱 단축키 추가").font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("이름(별칭)").font(.caption).foregroundStyle(.secondary)
                TextField("예: 카카오톡, 홈브로", text: $alias)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("실행할 응용 프로그램").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let name = appName {
                        Text(name)
                            .font(.subheadline)
                            .lineLimit(1)
                    } else {
                        Text("선택된 앱 없음")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("앱 선택…") {
                        chooseAppFile()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color))
            }

            // Ordered repeatable steps
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("실행 후 입력 단계 (선택)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Menu("단계 추가 +") {
                        Button("텍스트 입력 추가") {
                            steps.append(ShortcutStep(kind: .text, text: ""))
                        }
                        Button("Tab 키 추가") {
                            steps.append(ShortcutStep(kind: .tab))
                        }
                        Button("Return(Enter) 키 추가") {
                            steps.append(ShortcutStep(kind: .return))
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .font(.caption)
                }

                if steps.isEmpty {
                    Text("추가된 입력 단계가 없습니다. 앱만 실행됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                } else {
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                                HStack(spacing: 6) {
                                    Text("\(index + 1)")
                                        .font(.caption2.monospaced())
                                        .frame(width: 16)
                                        .foregroundStyle(.secondary)

                                    switch step.kind {
                                    case .text:
                                        HStack(spacing: 4) {
                                            Text("텍스트")
                                                .font(.caption2)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 2)
                                                .background(RoundedRectangle(cornerRadius: 4).fill(palette.surface2Color))
                                            TextField("입력할 텍스트", text: Binding(
                                                get: { steps[index].text },
                                                set: { steps[index].text = $0 }
                                            ))
                                            .textFieldStyle(.roundedBorder)
                                        }
                                    case .tab:
                                        HStack {
                                            Text("Tab 키 입력")
                                                .font(.caption)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(palette.surface2Color))
                                    case .return:
                                        HStack {
                                            Text("Return(Enter) 키 입력")
                                                .font(.caption)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 4).fill(palette.surface2Color))
                                    }

                                    // Controls: Up, Down, Delete
                                    Button {
                                        guard index > 0 else { return }
                                        steps.swapAt(index, index - 1)
                                    } label: {
                                        Image(systemName: "chevron.up")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(index == 0)
                                    .help("위로 이동")

                                    Button {
                                        guard index < steps.count - 1 else { return }
                                        steps.swapAt(index, index + 1)
                                    } label: {
                                        Image(systemName: "chevron.down")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(index == steps.count - 1)
                                    .help("아래로 이동")

                                    Button {
                                        steps.remove(at: index)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption2)
                                            .foregroundColor(palette.dangerColor)
                                    }
                                    .buttonStyle(.plain)
                                    .help("삭제")
                                }
                            }
                        }
                        .padding(4)
                    }
                    .frame(maxHeight: 150)
                    .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardColor))
                }
            }

            if let error = errorMessage {
                Text(error).font(.caption).foregroundColor(palette.dangerColor)
            }

            HStack {
                Spacer()
                Button("취소") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("저장") {
                    let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        errorMessage = "이름이 비어 있습니다."
                        return
                    }
                    guard let appURL = selectedAppURL else {
                        errorMessage = "실행할 앱을 선택해 주세요."
                        return
                    }
                    let err: String?
                    if let existing = shortcut {
                        err = store.updateAppShortcut(id: existing.id, alias: trimmed, appURL: appURL, steps: steps)
                    } else {
                        err = store.addAppShortcut(alias: trimmed, appURL: appURL, steps: steps)
                    }
                    if let err {
                        errorMessage = err
                    } else {
                        onClose()
                    }
                }
                .buttonStyle(.bkProminent)
            }
        }
        .padding(16)
        .frame(width: 480)
        .onAppear {
            if let shortcut {
                alias = shortcut.alias
                selectedAppURL = URL(fileURLWithPath: shortcut.appPath)
                steps = shortcut.steps
            }
        }
    }

    private func chooseAppFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "선택"
        panel.message = "바로가기로 등록할 응용 프로그램(.app)을 선택하세요."
        if panel.runModal() == .OK, let url = panel.url {
            selectedAppURL = url
            if alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                alias = url.deletingPathExtension().lastPathComponent
            }
            errorMessage = nil
        }
    }
}

struct AddressServiceEditorSheet: View {
    @ObservedObject var store: AddressSearchStore
    let serviceID: String?
    let onClose: () -> Void
    @State private var draft = AddressServiceDraft()
    @State private var loaded = false
    @State private var saveError: String?
    @State private var confirmDelete = false

    private var problem: String? {
        if case .failure(let e) = AddressSearchStore.validate(draft, editing: serviceID, among: store.services, apps: store.appShortcuts) { return e.message }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(serviceID == nil ? "사이트 추가" : "사이트 수정").font(.headline)
            TextField("이름", text: $draft.name)
                .textFieldStyle(.roundedBorder)
            TextField("별칭 (쉼표로 구분)", text: $draft.aliasesText)
                .textFieldStyle(.roundedBorder)
            TextField("홈 주소 (https://…)", text: $draft.homeURL)
                .textFieldStyle(.roundedBorder)
            TextField("검색 주소 (선택, 검색어 자리에 {query})", text: $draft.searchTemplate)
                .textFieldStyle(.roundedBorder)
            Text(verbatim: "검색 결과 주소에서 검색어 자리를 {query}로 바꿔 넣으세요. 예) https://example.com/search?q={query}")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                Toggle("바로가기 사용", isOn: $draft.enabled)
                Toggle("추천 검색", isOn: Binding(
                    get: { draft.recommended && draft.canRecommend },
                    set: { draft.recommended = $0 }))
                    .disabled(!draft.canRecommend)
            }
            if !draft.canRecommend {
                Text(verbatim: "추천 검색은 올바른 {query} 검색 주소(https://)를 입력해야 켤 수 있습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let text = saveError ?? (draft == AddressServiceDraft() ? nil : problem) {
                Text(text).font(.caption).foregroundStyle(.httDanger)
            }
            HStack {
                if let id = serviceID, let current = store.service(id: id) {
                    if !current.isBuiltin {
                        Button("사이트 삭제…", role: .destructive) { confirmDelete = true }
                    } else if store.isModified(current) {
                        Button("이 사이트 기본값 불러오기") {
                            if let f = AddressServiceDefaults.factory(id) { draft = AddressServiceDraft(f) }
                        }
                        .help("입력란을 기본값으로 채웁니다. '저장'을 눌러야 적용됩니다.")
                    }
                }
                Spacer()
                Button("취소") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("저장") { save() }
                    .buttonStyle(.bkProminent)
                    .disabled(problem != nil)
            }
        }
        .padding(16)
        .frame(width: 420)
        .onAppear {
            guard !loaded else { return }
            if let id = serviceID, let s = store.service(id: id) { draft = AddressServiceDraft(s) }
            loaded = true
        }
        .onChange(of: draft) { _, _ in saveError = nil }
        .confirmationDialog("이 사이트를 삭제할까요?", isPresented: $confirmDelete) {
            Button("삭제", role: .destructive) { delete() }
            Button("취소", role: .cancel) {}
        }
    }

    private func delete() {
        guard let id = serviceID else { return }
        if let error = store.delete(id: id) { saveError = error } else { onClose() }
    }

    private func save() {
        let error = serviceID.map { store.update(id: $0, draft) } ?? store.add(draft)
        if let error { saveError = error } else { onClose() }
    }
}

struct AddressFolderEditorSheet: View {
    @ObservedObject var store: AddressSearchStore
    let shortcut: FolderShortcut?
    let onClose: () -> Void

    @Environment(\.bkPalette) private var palette
    @State private var alias: String = ""
    @State private var aliasesText: String = ""
    @State private var selectedFolderURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(shortcut == nil ? "폴더 바로가기 추가" : "폴더 바로가기 수정")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                Text("주소창에서 부를 별명").font(.caption).foregroundStyle(.secondary)
                TextField("예: 다운로드, 작업폴더", text: $alias)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("추가 별칭 (선택, 쉼표로 구분)").font(.caption).foregroundStyle(.secondary)
                TextField("별칭 (쉼표로 구분)", text: $aliasesText)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("열 폴더").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let url = selectedFolderURL {
                        Text(url.path)
                            .font(.subheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else {
                        Text("선택된 폴더 없음")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("폴더 선택…") {
                        chooseFolder()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color))
            }

            if let error = errorMessage {
                Text(error).font(.caption).foregroundColor(palette.dangerColor)
            }

            HStack {
                Spacer()
                Button("취소") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("저장") {
                    let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        errorMessage = "별명이 비어 있습니다."
                        return
                    }
                    guard let folderURL = selectedFolderURL else {
                        errorMessage = "열 폴더를 선택해 주세요."
                        return
                    }
                    let err: String?
                    if let existing = shortcut {
                        err = store.updateFolderShortcut(id: existing.id, alias: trimmed, aliasesText: aliasesText, folderURL: folderURL)
                    } else {
                        err = store.addFolderShortcut(alias: trimmed, aliasesText: aliasesText, folderURL: folderURL)
                    }
                    if let err {
                        errorMessage = err
                    } else {
                        onClose()
                    }
                }
                .buttonStyle(.bkProminent)
            }
        }
        .padding(16)
        .frame(width: 460)
        .onAppear {
            if let shortcut {
                alias = shortcut.alias
                aliasesText = shortcut.aliases.joined(separator: ", ")
                selectedFolderURL = URL(fileURLWithPath: shortcut.folderPath)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        panel.message = "주소창에서 Finder로 열 폴더를 선택하세요."
        if panel.runModal() == .OK, let url = panel.url {
            selectedFolderURL = url
            if alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                alias = url.lastPathComponent
            }
            errorMessage = nil
        }
    }
}
