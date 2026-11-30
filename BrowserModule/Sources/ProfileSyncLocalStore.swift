import Foundation

/// 이 Mac 의 실제 저장소와 동기화 문서 사이의 변환. 여기에서 읽는 값만 계정으로 올라간다.
@MainActor
struct ProfileSyncHooks {
    var networkRate: () -> String? = { nil }
    var setNetworkRate: (String) -> Void = { _ in }
    /// nil = 이 실행에는 호출 단축키 설정이 없다(계정 값을 건드리지 않는다).
    var shortcuts: () -> [String: String]? = { nil }
    var setShortcuts: ([String: String]) -> Void = { _ in }
    /// 저장까지 끝난 뒤 실행 중인 화면에 반영한다.
    var didApply: (_ changedSettings: [String: SyncValue]) -> Void = { _ in }
}

@MainActor
final class ProfileSyncLocalStore: ProfileLocal {
    private let preferences: BrowserPreferences
    private let aiServices: AIServiceStore
    private let suite: UserDefaults
    private let standard: UserDefaults
    private let hooks: ProfileSyncHooks

    private static let autoShortsKey = AutoShorts.storageKey
    private static let sidebarExpandedKey = "hantool.sidebar.isExpanded"
    private static let sidebarSectionsKey = "HierarchicalSidebarView.expandedDestinations"
    private static let sidebarUsageKey = "SidebarUsageCompactExpanded"
    private static let mediaPickerKey = "hanTool_mediaPicker_size"
    private static let defaultSections = ["browser", "downloads", "inputHelper", "planner", "translation"]

    init(preferences: BrowserPreferences, aiServices: AIServiceStore, suite: UserDefaults, standard: UserDefaults, hooks: ProfileSyncHooks) {
        self.preferences = preferences
        self.aiServices = aiServices
        self.suite = suite
        self.standard = standard
        self.hooks = hooks
    }

    func health() -> ProfileLocalHealth {
        let all = [preferences.syncHealth, preferences.addressSearch.syncHealth, aiServices.syncHealth]
        if all.contains(.damaged) { return .damaged }
        return all.contains(.fresh) ? .fresh : .ok
    }

    func acknowledgeHealth() {
        preferences.materializeForSync()
        preferences.addressSearch.materializeForSync()
        aiServices.materializeForSync()
    }

    // MARK: - 읽기

    private func bool(_ defaults: UserDefaults, _ key: String, _ fallback: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    private static func startPage(_ mode: StartPageMode, _ url: String) -> SyncValue {
        .object(["mode": .string(mode.rawValue), "url": .string(mode == .customURL ? url : "")])
    }

    private static func millis(_ date: Date) -> SyncValue { .int(Int64((date.timeIntervalSince1970 * 1000).rounded())) }

    private static func record(_ s: AddressService) -> SyncRecord {
        ["id": .string(s.id), "name": .string(s.name), "aliases": .stringList(s.aliases), "homeURL": .string(s.homeURL),
         "searchTemplate": .string(s.searchTemplate), "enabled": .bool(s.enabled), "recommended": .bool(s.recommended)]
    }

    func snapshot() -> SyncDocument {
        let address = preferences.addressSearch
        var doc = SyncDocument()
        doc.settings = [
            "startPage.newWindow": Self.startPage(preferences.startPageMode, preferences.customHomeURL),
            "startPage.newTab": Self.startPage(preferences.newTabStartPageMode, preferences.newTabCustomHomeURL),
            "mouseGestures": .bool(preferences.mouseGesturesEnabled),
            "adBlocking": .bool(preferences.adBlockingEnabled),
            "autoRetryTLS": .bool(preferences.autoRetryTLS),
            "directions": .bool(address.directionsEnabled),
            "departFromCurrentLocation": .bool(address.departFromCurrentLocation),
            "autoShorts": .bool(bool(suite, Self.autoShortsKey, true)),
            "sidebar.expanded": .bool(bool(standard, Self.sidebarExpandedKey, true)),
            "sidebar.openSections": .stringList(openSections()),
            "sidebar.usageExpanded": .bool(bool(suite, Self.sidebarUsageKey, false)),
            "mediaPicker.size": .string(standard.string(forKey: Self.mediaPickerKey) ?? "작게"),
            "aiSites.enabled": .stringList(aiServices.enabledServiceIDs.sorted()),
        ]
        if let location = hooks.networkRate() { doc.settings["networkRate.location"] = .string(location) }
        for (key, value) in hooks.shortcuts() ?? [:] { doc.settings[key] = .string(value) }
        doc[.categories] = preferences.categories.map {
            ["id": .string($0.id.uuidString), "name": .string($0.name), "createdAt": Self.millis($0.createdAt)]
        }
        doc[.bookmarks] = preferences.bookmarks.map {
            ["id": .string($0.id.uuidString), "title": .string($0.title), "url": .string($0.url),
             "categoryID": .string($0.categoryID?.uuidString ?? ""), "createdAt": Self.millis($0.createdAt)]
        }
        doc[.searchSites] = address.services.map(Self.record)
        doc[.aiSites] = aiServices.customServices.map {
            ["id": .string($0.id), "name": .string($0.name), "url": .string($0.homeURL), "description": .string($0.serviceDescription)]
        }
        return doc
    }

    private func openSections() -> [String] {
        guard let raw = standard.string(forKey: Self.sidebarSectionsKey) else { return Self.defaultSections }
        return Set(raw.split(separator: ",").map(String.init)).filter(ProfileSchema.sidebarSections.contains).sorted()
    }

    func factoryDefaults() -> SyncDocument {
        let home = Self.startPage(.builtInHome, "")
        var doc = SyncDocument()
        doc.settings = [
            "startPage.newWindow": home, "startPage.newTab": home,
            "mouseGestures": .bool(true), "adBlocking": .bool(true), "autoRetryTLS": .bool(true),
            "directions": .bool(true), "departFromCurrentLocation": .bool(true), "autoShorts": .bool(true),
            "sidebar.expanded": .bool(true), "sidebar.openSections": .stringList(Self.defaultSections),
            "sidebar.usageExpanded": .bool(false), "mediaPicker.size": .string("작게"), "aiSites.enabled": .stringList([]),
        ]
        if hooks.networkRate() != nil { doc.settings["networkRate.location"] = .string("appTop") }
        for key in (hooks.shortcuts() ?? [:]).keys { doc.settings[key] = .string("command") }
        doc[.searchSites] = AddressServiceDefaults.all.map(Self.record)
        return doc
    }

    // MARK: - 적용

    func apply(_ document: SyncDocument) -> Bool {
        let before = snapshot()
        if write(document, over: before) {
            let changed = document.settings.filter { before.settings[$0.key] != nil && before.settings[$0.key] != $0.value }
            hooks.didApply(changed)
            return true
        }
        _ = write(before, over: snapshot())
        return false
    }

    /// 바뀐 저장소만 쓴다. 파일 저장소가 모두 성공한 뒤에 단순 설정을 쓴다.
    private func write(_ doc: SyncDocument, over current: SyncDocument) -> Bool {
        func differs(_ keys: [String], _ lists: [SyncList]) -> Bool {
            keys.contains { doc.settings[$0] != nil && doc.settings[$0] != current.settings[$0] } || lists.contains { doc[$0] != current[$0] }
        }
        func flag(_ key: String) -> Bool? { (doc.settings[key] ?? current.settings[key])?.boolValue }

        if differs(["startPage.newWindow", "startPage.newTab", "mouseGestures", "adBlocking", "autoRetryTLS"], [.categories, .bookmarks]) {
            let existingCategories = Dictionary(preferences.categories.map { ($0.id, $0.createdAt) }, uniquingKeysWith: { first, _ in first })
            let existingBookmarks = Dictionary(preferences.bookmarks.map { ($0.id, $0.createdAt) }, uniquingKeysWith: { first, _ in first })
            func date(_ r: SyncRecord, _ known: Date?) -> Date { known ?? Date(timeIntervalSince1970: Double(r["createdAt"]?.intValue ?? 0) / 1000) }
            var categories: [BookmarkCategory] = []
            for r in doc[.categories] {
                guard let id = UUID(uuidString: r.syncID) else { return false }
                categories.append(BookmarkCategory(id: id, name: r.text("name"), createdAt: date(r, existingCategories[id])))
            }
            var bookmarks: [BookmarkItem] = []
            for r in doc[.bookmarks] {
                guard let id = UUID(uuidString: r.syncID) else { return false }
                bookmarks.append(BookmarkItem(id: id, title: r.text("title"), url: r.text("url"),
                                              createdAt: date(r, existingBookmarks[id]), categoryID: UUID(uuidString: r.text("categoryID"))))
            }
            func page(_ key: String) -> (mode: StartPageMode, url: String)? {
                guard let o = (doc.settings[key] ?? current.settings[key])?.objectValue,
                      let mode = o["mode"]?.stringValue.flatMap(StartPageMode.init(rawValue:)) else { return nil }
                return (mode, o["url"]?.stringValue ?? "")
            }
            guard let newWindow = page("startPage.newWindow"), let newTab = page("startPage.newTab"),
                  let gestures = flag("mouseGestures"), let adBlocking = flag("adBlocking"), let retry = flag("autoRetryTLS"),
                  preferences.applySynced(categories: categories, bookmarks: bookmarks, newWindow: newWindow, newTab: newTab,
                                          mouseGestures: gestures, autoRetryTLS: retry, adBlocking: adBlocking) else { return false }
        }

        if differs(["directions", "departFromCurrentLocation"], [.searchSites]) {
            var services: [AddressService] = []
            for r in doc[.searchSites] {
                guard let aliases = r["aliases"]?.strings, let enabled = r["enabled"]?.boolValue,
                      let recommended = r["recommended"]?.boolValue else { return false }
                services.append(AddressService(id: r.syncID, name: r.text("name"), aliases: aliases, homeURL: r.text("homeURL"),
                                               searchTemplate: r.text("searchTemplate"), enabled: enabled, recommended: recommended))
            }
            guard let directions = flag("directions"), let depart = flag("departFromCurrentLocation"),
                  preferences.addressSearch.applySynced(services: services, directions: directions, depart: depart) else { return false }
        }

        if differs(["aiSites.enabled"], [.aiSites]) {
            let custom = doc[.aiSites].map {
                AIService(id: $0.syncID, name: $0.text("name"), homeURL: $0.text("url"), serviceDescription: $0.text("description"),
                          restrictions: "공식 웹 로그인 필요 · 수동 웹 대화", isCurated: false)
            }
            guard let enabled = (doc.settings["aiSites.enabled"] ?? current.settings["aiSites.enabled"])?.strings,
                  aiServices.applySynced(custom: custom, enabled: Set(enabled)) else { return false }
        }

        func changed(_ key: String) -> SyncValue? {
            guard let value = doc.settings[key], value != current.settings[key] else { return nil }
            return value
        }
        if let v = changed("autoShorts")?.boolValue {
            suite.set(v, forKey: Self.autoShortsKey)
        }
        if let v = changed("sidebar.expanded")?.boolValue { standard.set(v, forKey: Self.sidebarExpandedKey) }
        if let v = changed("sidebar.openSections")?.strings { standard.set(v.sorted().joined(separator: ","), forKey: Self.sidebarSectionsKey) }
        if let v = changed("sidebar.usageExpanded")?.boolValue { suite.set(v, forKey: Self.sidebarUsageKey) }
        if let v = changed("mediaPicker.size")?.stringValue { standard.set(v, forKey: Self.mediaPickerKey) }
        if let v = changed("networkRate.location")?.stringValue { hooks.setNetworkRate(v) }
        var shortcuts: [String: String] = [:]
        for key in ["shortcut.browser", "shortcut.assistant"] { if let v = changed(key)?.stringValue { shortcuts[key] = v } }
        if !shortcuts.isEmpty { hooks.setShortcuts(shortcuts) }
        return true
    }
}
