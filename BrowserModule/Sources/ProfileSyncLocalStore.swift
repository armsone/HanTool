import Foundation
import CoreFoundation

/// 이 Mac 의 실제 저장소와 동기화 문서 사이의 변환. 여기에서 읽는 값만 계정으로 올라간다.
@MainActor
struct ProfileSyncHooks {
    var networkRate: () -> String? = { nil }
    var setNetworkRate: (String) -> Void = { _ in }
    /// nil = 이 실행에는 호출 단축키 설정이 없다(계정 값을 건드리지 않는다).
    var shortcuts: () -> [String: String]? = { nil }
    var setShortcuts: ([String: String]) -> Void = { _ in }
    var maxConcurrentJobs: () -> Int? = { nil }
    var setMaxConcurrentJobs: (Int) -> Void = { _ in }
    /// 저장까지 끝난 뒤 실행 중인 화면에 반영한다.
    var didApply: (_ changedSettings: [String: SyncValue]) -> Void = { _ in }
    /// 저장된 앱 호스트 설정을 해당 기능의 실행 중 상태에도 반영한다.
    var didApplyHostSettings: (_ changedKeys: Set<String>) -> Bool = { _ in true }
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
    private static let inputPreferencesKey = "TrackpadGuard.preferences.v1"
    private static let inputRulesKey = "TrackpadGuard.appInputLanguageRules.v1"
    private static let inputDictionaryKey = "InputMate.personalDictionary"
    private static let inputOriginsKey = "InputMate.personalDictionaryOrigins.v1"
    private static let ccmbEnabledKey = "ccmbEnabled"
    private static let ccmbShowMenuBarKey = "ccmbShowMenuBar"
    private static let ccmbServerTargetKey = "ccmbServerTarget"
    private static let ccmbDataSourceKey = "ccmbDataSource"
    private static let marketSelectedKey = "lounge.market.selected"
    private static let marketOrderKey = "lounge.market.order.v1"
    private static let marketPeriodKey = "lounge.market.period"
    private static let liveWidgetDisplayKey = "lounge.liveWidgetDisplay"
    private static let loungeReaderShareKey = "lounge.readerShare"
    private static let selectedAIServiceKey = "SelectedAIServiceID"
    private static let googleAutofillEnabledKey = "googleAutofillEnabled"
    private static let customColorKey = "clipboardPanelCustomColorHex"
    private static let customColorEnabledKey = "clipboardPanelUseCustomColor"
    private static let clipboardOpacityKey = "clipboardPanelOpacity"
    private static let iconStyleKey = "HTTIconStyleSelection"
    private static let appleIntelligenceRefineKey = "appleIntelligenceRefineEnabled"
    private static let aibiAlwaysShowBrowserKey = "aibiAlwaysShowBrowser"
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

    /// 손상된 기존 설정은 로컬에 보존하고, 스키마 검사에서 걸리는 값으로 표시한다.
    private static func permille(_ value: Double) -> SyncValue {
        guard value.isFinite, (0.1...1.0).contains(value) else { return .int(-1) }
        return .int(Int64((value * 1000).rounded()))
    }

    private static func storedPermille(_ defaults: UserDefaults, key: String, fallback: Double) -> SyncValue {
        guard let stored = defaults.object(forKey: key) else { return permille(fallback) }
        guard let number = stored as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return .int(-1) }
        return permille(number.doubleValue)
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
            "ccmb.enabled": .bool(bool(standard, Self.ccmbEnabledKey, false)),
            "ccmb.showMenuBar": .bool(bool(standard, Self.ccmbShowMenuBarKey, false)),
            "ccmb.serverTarget": .string(standard.string(forKey: Self.ccmbServerTargetKey) ?? ""),
            "ccmb.dataSource": .string(standard.string(forKey: Self.ccmbDataSourceKey) ?? "nas"),
        ]
        if let data = standard.data(forKey: Self.inputPreferencesKey), let value = inputPreferences(data) {
            doc.settings["inputMate.preferences"] = value
        }
        if let data = standard.data(forKey: Self.inputRulesKey), let (enabled, rules) = inputRules(data) {
            doc.settings["inputMate.rulesEnabled"] = .bool(enabled)
            doc.settings["inputMate.appLanguageRules"] = .object(rules)
        }
        if let entries = stringMap(standard.dictionary(forKey: Self.inputDictionaryKey)) {
            doc.settings["inputMate.personalDictionary"] = .object(entries.mapValues(SyncValue.string))
        }
        if let entries = stringMap(standard.dictionary(forKey: Self.inputOriginsKey)) {
            doc.settings["inputMate.personalDictionaryOrigins"] = .object(entries.mapValues(SyncValue.string))
        }
        if let location = hooks.networkRate() { doc.settings["networkRate.location"] = .string(location) }
        for (key, value) in hooks.shortcuts() ?? [:] { doc.settings[key] = .string(value) }
        if let count = hooks.maxConcurrentJobs() { doc.settings["maxConcurrentJobs"] = .int(Int64(count)) }
        if let selected = suite.string(forKey: Self.selectedAIServiceKey) { doc.settings["aiSites.selected"] = .string(selected) }
        doc.settings["googleAutofill.enabled"] = .bool(bool(suite, Self.googleAutofillEnabledKey, false))
        doc.settings["appleIntelligenceRefine.enabled"] = .bool(bool(standard, Self.appleIntelligenceRefineKey, true))
        doc.settings["aibi.alwaysShowBrowser"] = .bool(bool(standard, Self.aibiAlwaysShowBrowserKey, false))
        doc.settings["clipboard.useCustomColor"] = .bool(bool(standard, Self.customColorEnabledKey, false))
        doc.settings["clipboard.customColorHex"] = .string(standard.string(forKey: Self.customColorKey) ?? "")
        doc.settings["clipboard.opacityPermille"] = Self.storedPermille(standard, key: Self.clipboardOpacityKey, fallback: 1.0)
        doc.settings["appearance.iconStyle"] = .string(standard.string(forKey: Self.iconStyleKey) ?? "simple")
        doc.settings["lounge.widgetDisplay"] = .string(suite.string(forKey: Self.liveWidgetDisplayKey) ?? "shown")
        doc.settings["lounge.readerSharePermille"] = Self.storedPermille(suite, key: Self.loungeReaderShareKey, fallback: 0.58)
        if let value = suite.string(forKey: Self.marketSelectedKey) { doc.settings["lounge.market.selected"] = .string(value) }
        if let value = suite.string(forKey: Self.marketOrderKey) { doc.settings["lounge.market.order"] = .string(value) }
        if let value = suite.string(forKey: Self.marketPeriodKey) { doc.settings["lounge.market.period"] = .string(value) }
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
        for (key, value) in factoryDefaults().settings where doc.settings[key] == nil {
            doc.settings[key] = value
        }
        return doc
    }

    private func openSections() -> [String] {
        guard let raw = standard.string(forKey: Self.sidebarSectionsKey) else { return Self.defaultSections }
        return Set(raw.split(separator: ",").map(String.init)).filter(ProfileSchema.sidebarSections.contains).sorted()
    }

    private func stringMap(_ raw: [String: Any]?) -> [String: String]? {
        guard let raw, raw.allSatisfy({ $0.value is String }) else { return nil }
        return raw.mapValues { $0 as! String }
    }

    private func inputPreferences(_ data: Data) -> SyncValue? {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let boolKeys = ["isEnabled", "trackpadProtectionEnabled", "blockPointerMovement", "blockClicks", "blockScrolling",
                        "launchAtLogin", "restartProtectionAfterWake", "automaticallyRecoverFromHighLoad", "correctKoreanTypos",
                        "preferKoreanTypoCorrection", "correctMixedAndRestoreEnglish", "continuousLanguageSwitching",
                        "firstWordRecoveryEnabled", "manualWordConversionEnabled", "sentenceTranslationEnabled",
                        "personalDictionaryEnabled", "personalDictionaryAutoLearnEnabled"]
        guard boolKeys.allSatisfy({ raw[$0] is Bool }), let bundleIDs = raw["firstWordRecoveryBundleIDs"] as? [String],
              let region = raw["activationRegion"], JSONSerialization.isValidJSONObject(region),
              let regionData = try? JSONSerialization.data(withJSONObject: region, options: [.sortedKeys]),
              let regionJSON = String(data: regionData, encoding: .utf8) else { return nil }
        var fields = Dictionary(uniqueKeysWithValues: boolKeys.map { ($0, SyncValue.bool(raw[$0] as! Bool)) })
        fields["firstWordRecoveryBundleIDs"] = .stringList(bundleIDs)
        fields["activationRegion"] = .string(regionJSON)
        return .object(fields)
    }

    private func inputRules(_ data: Data) -> (Bool, [String: SyncValue])? {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let enabled = raw["isEnabled"] as? Bool, let rules = raw["rules"] as? [[String: Any]] else { return nil }
        var mapped: [String: SyncValue] = [:]
        for rule in rules {
            guard let bundleID = rule["bundleID"] as? String,
                  let displayName = rule["displayName"] as? String,
                  let inputSourceID = rule["inputSourceID"] as? String,
                  let inputSourceName = rule["inputSourceName"] as? String else { return nil }
            mapped[bundleID] = .object(["displayName": .string(displayName), "inputSourceID": .string(inputSourceID), "inputSourceName": .string(inputSourceName)])
        }
        return (enabled, mapped)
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
            "ccmb.enabled": .bool(false), "ccmb.showMenuBar": .bool(false),
            "ccmb.serverTarget": .string(""), "ccmb.dataSource": .string("nas"),
            "inputMate.preferences": Self.defaultInputPreferences,
            "inputMate.rulesEnabled": .bool(false), "inputMate.appLanguageRules": .object([:]),
            "inputMate.personalDictionary": .object(["한병기": .string("Han byoungki")]),
            "inputMate.personalDictionaryOrigins": .object(["한병기": .string("unknown")]),
            "googleAutofill.enabled": .bool(false),
            "appleIntelligenceRefine.enabled": .bool(true), "aibi.alwaysShowBrowser": .bool(false),
            "clipboard.useCustomColor": .bool(false), "clipboard.customColorHex": .string(""), "clipboard.opacityPermille": .int(1000),
            "appearance.iconStyle": .string("simple"), "lounge.widgetDisplay": .string("shown"), "lounge.readerSharePermille": .int(580),
            "lounge.market.selected": .string("usd,jpy,gold,sales,kospi,kosdaq,btc,eth,pp,wti"),
            "lounge.market.order": .string(""), "lounge.market.period": .string("month"),
            "aiSites.selected": .string("hana"), "maxConcurrentJobs": .int(3),
        ]
        if hooks.networkRate() != nil { doc.settings["networkRate.location"] = .string("appTop") }
        for key in (hooks.shortcuts() ?? [:]).keys { doc.settings[key] = .string("command") }
        doc[.searchSites] = AddressServiceDefaults.all.map(Self.record)
        return doc
    }

    private static let defaultInputPreferences: SyncValue = .object([
        "isEnabled": .bool(false), "trackpadProtectionEnabled": .bool(false),
        "blockPointerMovement": .bool(true), "blockClicks": .bool(true), "blockScrolling": .bool(true),
        "launchAtLogin": .bool(false), "restartProtectionAfterWake": .bool(true),
        "automaticallyRecoverFromHighLoad": .bool(true), "correctKoreanTypos": .bool(false),
        "preferKoreanTypoCorrection": .bool(false), "correctMixedAndRestoreEnglish": .bool(true),
        "continuousLanguageSwitching": .bool(true), "firstWordRecoveryEnabled": .bool(false),
        "firstWordRecoveryBundleIDs": .stringList(["com.openai.codex"]),
        "manualWordConversionEnabled": .bool(true), "sentenceTranslationEnabled": .bool(true),
        "personalDictionaryEnabled": .bool(true), "personalDictionaryAutoLearnEnabled": .bool(true),
        "activationRegion": .string("{\"bottomLeft\":{\"x\":0,\"y\":0},\"bottomRight\":{\"x\":1,\"y\":0},\"topRight\":{\"x\":0.6666666666666666,\"y\":0.6666666666666666},\"topLeft\":{\"x\":0.3333333333333333,\"y\":0.6666666666666666}}"),
    ])

    // MARK: - 적용

    func apply(_ document: SyncDocument) -> Bool {
        let before = snapshot()
        if write(document, over: before) {
            let changed = document.settings.filter { before.settings[$0.key] != $0.value }
            let hostKeys = Set(changed.keys)
            guard hooks.didApplyHostSettings(hostKeys) else {
                _ = write(before, over: snapshot())
                _ = hooks.didApplyHostSettings(hostKeys)
                return false
            }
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
        if let v = changed("maxConcurrentJobs")?.intValue, (1...8).contains(v) { hooks.setMaxConcurrentJobs(Int(v)) }
        if let v = changed("aiSites.selected")?.stringValue, !v.isEmpty { aiServices.selectService(id: v) }
        if let v = changed("googleAutofill.enabled")?.boolValue { suite.set(v, forKey: Self.googleAutofillEnabledKey) }
        if let v = changed("appleIntelligenceRefine.enabled")?.boolValue { standard.set(v, forKey: Self.appleIntelligenceRefineKey) }
        if let v = changed("aibi.alwaysShowBrowser")?.boolValue { standard.set(v, forKey: Self.aibiAlwaysShowBrowserKey) }
        if let v = changed("clipboard.useCustomColor")?.boolValue { standard.set(v, forKey: Self.customColorEnabledKey) }
        if let v = changed("clipboard.customColorHex")?.stringValue { standard.set(v, forKey: Self.customColorKey) }
        if let v = changed("clipboard.opacityPermille")?.intValue, (100...1000).contains(v) {
            standard.set(Double(v) / 1000, forKey: Self.clipboardOpacityKey)
        }
        if let v = changed("appearance.iconStyle")?.stringValue { standard.set(v, forKey: Self.iconStyleKey) }
        if let v = changed("lounge.widgetDisplay")?.stringValue { suite.set(v, forKey: Self.liveWidgetDisplayKey) }
        if let v = changed("lounge.readerSharePermille")?.intValue, (100...1000).contains(v) {
            suite.set(Double(v) / 1000, forKey: Self.loungeReaderShareKey)
        }
        if let v = changed("ccmb.enabled")?.boolValue { standard.set(v, forKey: Self.ccmbEnabledKey) }
        if let v = changed("ccmb.showMenuBar")?.boolValue { standard.set(v, forKey: Self.ccmbShowMenuBarKey) }
        if let v = changed("ccmb.serverTarget")?.stringValue { standard.set(v, forKey: Self.ccmbServerTargetKey) }
        if let v = changed("ccmb.dataSource")?.stringValue { standard.set(v, forKey: Self.ccmbDataSourceKey) }
        if let v = changed("inputMate.preferences")?.objectValue,
           let json = inputPreferencesJSON(v) { standard.set(json, forKey: Self.inputPreferencesKey) }
        let inputRuleKeys = ["inputMate.rulesEnabled", "inputMate.appLanguageRules"]
        if inputRuleKeys.contains(where: { changed($0) != nil }),
           let enabled = (doc.settings["inputMate.rulesEnabled"] ?? current.settings["inputMate.rulesEnabled"])?.boolValue,
           let rules = (doc.settings["inputMate.appLanguageRules"] ?? current.settings["inputMate.appLanguageRules"])?.objectValue,
           let json = inputRulesJSON(enabled: enabled, rules: rules) {
            standard.set(json, forKey: Self.inputRulesKey)
        }
        if let v = changed("inputMate.personalDictionary")?.objectValue,
           let strings = stringValues(v) { standard.set(strings, forKey: Self.inputDictionaryKey) }
        if let v = changed("inputMate.personalDictionaryOrigins")?.objectValue,
           let strings = stringValues(v) { standard.set(strings, forKey: Self.inputOriginsKey) }
        if let v = changed("lounge.market.selected")?.stringValue { suite.set(v, forKey: Self.marketSelectedKey) }
        if let v = changed("lounge.market.order")?.stringValue { suite.set(v, forKey: Self.marketOrderKey) }
        if let v = changed("lounge.market.period")?.stringValue { suite.set(v, forKey: Self.marketPeriodKey) }
        var shortcuts: [String: String] = [:]
        for key in ["shortcut.browser", "shortcut.assistant"] { if let v = changed(key)?.stringValue { shortcuts[key] = v } }
        if !shortcuts.isEmpty { hooks.setShortcuts(shortcuts) }
        return true
    }

    private func stringValues(_ fields: [String: SyncValue]) -> [String: String]? {
        var result: [String: String] = [:]
        for (key, value) in fields {
            guard let text = value.stringValue else { return nil }
            result[key] = text
        }
        return result
    }

    private func inputPreferencesJSON(_ fields: [String: SyncValue]) -> Data? {
        var raw: [String: Any] = [:]
        for (key, value) in fields {
            switch value {
            case .bool(let v): raw[key] = v
            case .array(let list):
                let strings = list.compactMap(\.stringValue)
                guard strings.count == list.count else { return nil }
                raw[key] = strings
            case .string(let v):
                guard key == "activationRegion", let data = v.data(using: .utf8),
                      let region = try? JSONSerialization.jsonObject(with: data) else { return nil }
                raw[key] = region
            default: return nil
            }
        }
        guard JSONSerialization.isValidJSONObject(raw) else { return nil }
        return try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
    }

    private func inputRulesJSON(enabled: Bool, rules: [String: SyncValue]) -> Data? {
        var result: [[String: String]] = []
        for (bundleID, value) in rules {
            guard let fields = value.objectValue,
                  let displayName = fields["displayName"]?.stringValue,
                  let inputSourceID = fields["inputSourceID"]?.stringValue,
                  let inputSourceName = fields["inputSourceName"]?.stringValue else { return nil }
            result.append(["bundleID": bundleID, "displayName": displayName, "inputSourceID": inputSourceID, "inputSourceName": inputSourceName])
        }
        guard let data = try? JSONSerialization.data(withJSONObject: ["isEnabled": enabled, "rules": result], options: [.sortedKeys]) else { return nil }
        return data
    }
}
