import Foundation

// '하나 계정 동기화'가 서버와 주고받는 문서의 형식·비밀값 걸러내기·세 방향 병합. Foundation 만 쓴다.
// 여기에 없는 항목(방문 기록·세션·쿠키·비밀번호·앱 실행 단축키·경로·권한 허용 목록 등)은 보내지도 받지도 않는다.

enum SyncValue: Codable, Equatable {
    case bool(Bool)
    case int(Int64)
    case string(String)
    case array([SyncValue])
    case object([String: SyncValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([SyncValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: SyncValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }
    var intValue: Int64? { if case .int(let v) = self { return v }; return nil }
    var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    var arrayValue: [SyncValue]? { if case .array(let v) = self { return v }; return nil }
    var objectValue: [String: SyncValue]? { if case .object(let v) = self { return v }; return nil }
    var strings: [String]? {
        guard let a = arrayValue else { return nil }
        let s = a.compactMap { $0.stringValue }
        return s.count == a.count ? s : nil
    }
    static func stringList(_ values: [String]) -> SyncValue { .array(values.map { .string($0) }) }
}

typealias SyncRecord = [String: SyncValue]

extension Dictionary where Key == String, Value == SyncValue {
    var syncID: String { self["id"]?.stringValue ?? "" }
    func text(_ key: String) -> String { self[key]?.stringValue ?? "" }
}

enum SyncList: String, CaseIterable {
    // 순서가 중요하다: 즐겨찾기는 카테고리 ID 가 먼저 정해져야 한다.
    case categories, searchSites, bookmarks, aiSites

    var limit: Int {
        switch self {
        case .categories: return 30
        case .bookmarks: return 100
        case .searchSites: return ProfileSchema.builtinSites.count + 50
        case .aiSites: return 50
        }
    }
    var displayName: String {
        switch self {
        case .categories: return "즐겨찾기 카테고리"
        case .bookmarks: return "즐겨찾기"
        case .searchSites: return "주소창 사이트"
        case .aiSites: return "직접 추가한 AI 서비스"
        }
    }
}

struct SyncDocument: Codable, Equatable {
    var schema = 1
    var settings: [String: SyncValue] = [:]
    var lists: [String: [SyncRecord]] = Dictionary(uniqueKeysWithValues: SyncList.allCases.map { ($0.rawValue, []) })

    subscript(list: SyncList) -> [SyncRecord] {
        get { lists[list.rawValue] ?? [] }
        set { lists[list.rawValue] = newValue }
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(self)
    }
}

/// 이 Mac 에서 올리지도 덮어쓰지도 않는 항목(비밀값처럼 보이는 값, 이 빌드가 다루지 않는 설정).
struct SyncHeld: Equatable {
    var settings: Set<String> = []
    var items: [SyncList: Set<String>] = [:]
    var itemCount: Int { items.values.reduce(0) { $0 + $1.count } }
}

// MARK: - 같은 페이지 비교

/// 공유 코드 가져오기와 동기화의 첫 짝짓기에서 같은 페이지인지 비교하는 키(저장하거나 열 때는 쓰지 않는다).
/// scheme·host 대소문자, 기본 포트, 빈 루트 경로만 같게 보고 path·query·fragment 는 적힌 그대로 둔다.
enum WebPageKey {
    static func make(_ url: String) -> String {
        guard var parts = URLComponents(string: url), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = parts.host, !host.isEmpty else { return url }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        if parts.percentEncodedPath.isEmpty { parts.percentEncodedPath = "/" }
        return parts.string ?? url
    }
}

// MARK: - 비밀값 걸러내기 (서버 browser-profile.mjs 와 같은 규칙)

enum ProfileSafety {
    private static let nameParts = ["token", "secret", "password", "passwd", "apikey", "accesskey", "privatekey", "signature", "credential", "sessionid", "sessid", "authorization"]
    private static let names: Set<String> = ["key", "pwd", "pw", "pass", "auth", "sid", "sig", "session", "jwt", "otp", "ticket", "samlresponse", "samlrequest", "assertion", "code", "authkey", "authcode", "resetkey", "magic"]
    private static let formats = [
        #"eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#,
        #"(^|[^A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}"#,
        #"gh[pousr]_[A-Za-z0-9]{30,}"#,
        #"github_pat_[A-Za-z0-9_]{30,}"#,
        #"(AKIA|ASIA)[0-9A-Z]{16}"#,
        #"AIza[0-9A-Za-z_-]{35}"#,
        #"xox[abprs]-[A-Za-z0-9-]{10,}"#,
        #"glpat-[A-Za-z0-9_-]{20,}"#,
        #"(^|[^0-9])[0-9]{8,10}:[A-Za-z0-9_-]{35}"#,
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let paths = [
        #"hooks\.slack\.com/(services|workflows|triggers)/"#,
        #"discord(app)?\.com/api/(v[0-9]+/)?webhooks/"#,
        #"/(reset|reset-password|password-reset|magic|magic-link|invite|verify|token|auth)/[A-Za-z0-9_.~-]{16,}"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// `%XX` 묶음만 한 번 푼다(UTF-8 이 아닌 묶음은 그대로).
    static func decodePercent(_ text: String) -> String {
        guard text.contains("%") else { return text }
        let chars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        func hex(_ s: Unicode.Scalar) -> UInt8? { Character(s).hexDigitValue.flatMap { s.isASCII ? UInt8($0) : nil } }
        while i < chars.count {
            var bytes: [UInt8] = []
            var j = i
            while j + 2 < chars.count, chars[j] == "%", let h = hex(chars[j + 1]), let l = hex(chars[j + 2]) {
                bytes.append(h << 4 | l)
                j += 3
            }
            if bytes.isEmpty {
                out.append(chars[i])
                i += 1
            } else {
                if let decoded = String(bytes: bytes, encoding: .utf8) { out.append(contentsOf: decoded.unicodeScalars) }
                else { out.append(contentsOf: chars[i..<j]) }
                i = j
            }
        }
        return String(out)
    }

    static func containsSecretFormat(_ text: String) -> Bool {
        let decoded = decodePercent(text)
        return formats.contains { matches($0, text) || matches($0, decoded) }
    }

    private static func isSecretName(_ name: String) -> Bool {
        let key = String(name.lowercased().unicodeScalars.filter { ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57) })
        return names.contains(key) || nameParts.contains { key.contains($0) }
    }

    private static func isBlank(_ s: Unicode.Scalar) -> Bool { s.value <= 0x20 || (s.value >= 0x7F && s.value <= 0x9F) }

    /// http(s), 계정 정보 없음, 비밀값처럼 보이는 질의·조각·경로 없음.
    static func isShareableURL(_ url: String, depth: Int = 0) -> Bool {
        guard !url.isEmpty, !url.unicodeScalars.contains(where: isBlank) else { return false }
        let lower = url.lowercased()
        let schemeLength: Int
        if lower.hasPrefix("https://") { schemeLength = 8 } else if lower.hasPrefix("http://") { schemeLength = 7 } else { return false }
        let rest = url.dropFirst(schemeLength)
        let authority = rest.prefix { !"/?#".contains($0) }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("\\") else { return false }
        if containsSecretFormat(url) { return false }
        let decodedLower = decodePercent(url).lowercased()
        if paths.contains(where: { matches($0, decodedLower) }) { return false }
        let tail = rest.dropFirst(authority.count)
        for piece in tail.unicodeScalars.split(omittingEmptySubsequences: false, whereSeparator: { "?&#;".unicodeScalars.contains($0) }) {
            let text = String(piece)
            guard let eq = text.unicodeScalars.firstIndex(of: "=") else { continue }
            let name = decodePercent(String(text.unicodeScalars[text.unicodeScalars.startIndex..<eq]))
            let segment = name.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let value = decodePercent(String(text.unicodeScalars[text.unicodeScalars.index(after: eq)...]))
            if value.isEmpty || value == "{query}" { continue }
            if isSecretName(segment) { return false }
            let valueLower = value.lowercased()
            if valueLower.hasPrefix("http://") || valueLower.hasPrefix("https://") {
                if depth >= 2 { return false }
                var cleaned = String.UnicodeScalarView()
                for s in value.unicodeScalars { if isBlank(s) { cleaned.append(contentsOf: "%20".unicodeScalars) } else { cleaned.append(s) } }
                if !isShareableURL(String(cleaned), depth: depth + 1) { return false }
            }
        }
        return true
    }
}

// MARK: - 형식 검사

enum ProfileSchema {
    static let maxDocumentBytes = 768 * 1024
    static let builtinSites = ["google", "naver", "youtube", "images", "coupang", "map", "instagram", "github", "googlephotos", "telegram"]
    static let sidebarSections = ["browser", "downloads", "planner", "translation", "inputHelper", "macManagement", "usbDrives", "server", "clipboardHistory", "settings", "help"]
    /// 배열 값이지만 순서 없는 집합으로 병합하는 설정.
    static let setSettings: Set<String> = ["sidebar.openSections", "aiSites.enabled"]
    /// 서버가 받는 라운지 시장 위젯 ID.
    static let serverMarketIDs: Set<String> = ["usd", "jpy", "gold", "sales", "php", "eur", "cny", "kospi", "kosdaq"]
    /// 보류 안내에 보여 줄 설정 이름(값은 보여 주지 않는다).
    static func settingDisplayName(_ key: String) -> String {
        switch key {
        case "lounge.market.selected": return "라운지 시장 위젯 선택"
        case "lounge.market.order": return "라운지 시장 위젯 순서"
        case "lounge.market.period": return "라운지 시장 위젯 기간"
        default: return key
        }
    }
    static let startPageSettings = ["startPage.newWindow", "startPage.newTab"]
    private static let boolSettings: Set<String> = [
        "mouseGestures", "adBlocking", "autoRetryTLS", "directions", "departFromCurrentLocation", "autoShorts",
        "sidebar.expanded", "sidebar.usageExpanded", "ccmb.enabled", "ccmb.showMenuBar", "inputMate.rulesEnabled", "googleAutofill.enabled",
        "appleIntelligenceRefine.enabled", "aibi.alwaysShowBrowser", "clipboard.useCustomColor"
    ]
    private static let choiceSettings: [String: [String]] = [
        "networkRate.location": ["appTop", "menuBar"],
        "mediaPicker.size": ["작게", "보통", "크게"],
        "shortcut.browser": ["off", "command", "shift"],
        "shortcut.assistant": ["off", "command", "shift"],
        "ccmb.dataSource": ["nas", "localMac"],
        // 서버(browser-profile.mjs)가 받는 값과 같아야 한다. 서버가 모르는 값(halfYear 등)은 이 Mac 에만 둔다.
        "lounge.market.period": ["week", "month", "year"],
        "lounge.widgetDisplay": ["shown", "hidden"],
        "appearance.iconStyle": ["simple", "dimension", "realistic"],
    ]

    static func isUUID(_ s: String) -> Bool { s == s.uppercased() && UUID(uuidString: s) != nil }
    static func isCustomID(_ s: String) -> Bool { s.hasPrefix("custom-") && isUUID(String(s.dropFirst(7))) }
    static func isServiceID(_ s: String) -> Bool {
        (1...64).contains(s.utf8.count) && s.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95 }
    }

    static func isText(_ s: String, min: Int, max: Int) -> Bool {
        let n = s.utf16.count
        return n >= min && n <= max && !s.unicodeScalars.contains { $0.value < 0x20 || ($0.value >= 0x7F && $0.value <= 0x9F) }
            && !ProfileSafety.containsSecretFormat(s)
    }

    static func isValidSetting(_ key: String, _ value: SyncValue) -> Bool {
        if boolSettings.contains(key) { return value.boolValue != nil }
        if let choices = choiceSettings[key] { return value.stringValue.map(choices.contains) ?? false }
        if key == "ccmb.serverTarget" {
            guard let target = value.stringValue else { return false }
            return target.isEmpty || (target.utf16.count <= 2048 && target.lowercased().hasPrefix("https://")
                && ProfileSafety.isShareableURL(target))
        }
        if key == "lounge.market.selected" || key == "lounge.market.order" {
            guard let text = value.stringValue else { return false }
            // 서버(browser-profile.mjs checkMarketIDs)가 받는 ID 와 정확히 같아야 한다. 서버가 모르는 ID(btc·eth·pp·wti 등)가
            // 들어 있으면 문서 전체가 400 으로 거절되어 즐겨찾기·주소창 별명까지 멈추므로, 그 설정만 이 Mac 에 보류한다.
            let allowed: Set<String> = ProfileSchema.serverMarketIDs
            let ids = text.split(separator: ",").map(String.init)
            return text.utf16.count <= 512 && !ProfileSafety.containsSecretFormat(text)
                && Set(ids).count == ids.count && ids.allSatisfy(allowed.contains)
        }
        if key == "aiSites.selected" {
            guard let id = value.stringValue else { return false }
            return id.isEmpty || isServiceID(id)
        }
        if key == "maxConcurrentJobs" { return value.intValue.map { (1...8).contains($0) } ?? false }
        if key == "clipboard.customColorHex" {
            guard let color = value.stringValue else { return false }
            return color.isEmpty || color.range(of: #"^#?(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$"#, options: .regularExpression) != nil
        }
        if key == "clipboard.opacityPermille" { return value.intValue.map { (100...1000).contains($0) } ?? false }
        if key == "lounge.readerSharePermille" { return value.intValue.map { (100...1000).contains($0) } ?? false }
        if key == "inputMate.preferences" {
            guard let fields = value.objectValue else { return false }
            let bools: Set<String> = ["isEnabled", "trackpadProtectionEnabled", "blockPointerMovement", "blockClicks", "blockScrolling",
                                      "launchAtLogin", "restartProtectionAfterWake", "automaticallyRecoverFromHighLoad", "correctKoreanTypos",
                                      "preferKoreanTypoCorrection", "correctMixedAndRestoreEnglish", "continuousLanguageSwitching",
                                      "firstWordRecoveryEnabled", "manualWordConversionEnabled", "sentenceTranslationEnabled",
                                      "personalDictionaryEnabled", "personalDictionaryAutoLearnEnabled"]
            guard bools.allSatisfy({ fields[$0]?.boolValue != nil }),
                  let bundleIDs = fields["firstWordRecoveryBundleIDs"]?.strings,
                  bundleIDs.count <= 100, Set(bundleIDs).count == bundleIDs.count,
                  let region = fields["activationRegion"]?.stringValue,
                  region.utf8.count <= 4096, validActivationRegion(region),
                  Set(fields.keys) == bools.union(Set(["firstWordRecoveryBundleIDs", "activationRegion"])) else { return false }
            return bundleIDs.allSatisfy { isText($0, min: 1, max: 256) }
        }
        if key == "inputMate.appLanguageRules" {
            guard let rules = value.objectValue, rules.count <= 500 else { return false }
            return rules.allSatisfy { bundleID, value in
                guard isText(bundleID, min: 1, max: 256), let fields = value.objectValue,
                      Set(fields.keys) == Set(["displayName", "inputSourceID", "inputSourceName"]),
                      let name = fields["displayName"]?.stringValue, let sourceID = fields["inputSourceID"]?.stringValue,
                      let sourceName = fields["inputSourceName"]?.stringValue else { return false }
                return isText(name, min: 0, max: 512) && isText(sourceID, min: 1, max: 512) && isText(sourceName, min: 0, max: 512)
            }
        }
        if key == "inputMate.personalDictionary" || key == "inputMate.personalDictionaryOrigins" {
            guard let entries = value.objectValue, entries.count <= 10_000 else { return false }
            return entries.allSatisfy { source, value in
                guard isText(source, min: 1, max: 32), source.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                      let text = value.stringValue else { return false }
                if key == "inputMate.personalDictionaryOrigins" {
                    return ["manual", "automatic", "unknown"].contains(text)
                }
                return isText(text, min: 1, max: 512)
            }
        }
        if startPageSettings.contains(key) {
            guard let o = value.objectValue, Set(o.keys) == ["mode", "url"], let mode = o["mode"]?.stringValue, let url = o["url"]?.stringValue else { return false }
            if mode == "home" { return url.isEmpty }
            return mode == "custom" && url.utf16.count <= 8192 && ProfileSafety.isShareableURL(url)
        }
        if key == "sidebar.openSections" {
            guard let s = value.strings else { return false }
            return Set(s).count == s.count && s.allSatisfy(sidebarSections.contains)
        }
        if key == "aiSites.enabled" {
            guard let s = value.strings else { return false }
            return s.count <= 120 && Set(s).count == s.count && s.allSatisfy(isServiceID)
        }
        return false
    }

    private static func validActivationRegion(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let region = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(region.keys) == Set(["bottomLeft", "bottomRight", "topRight", "topLeft"]) else { return false }
        return region.values.allSatisfy { value in
            guard let point = value as? [String: Any], Set(point.keys) == Set(["x", "y"]),
                  let x = point["x"] as? NSNumber, let y = point["y"] as? NSNumber else { return false }
            return x.doubleValue.isFinite && y.doubleValue.isFinite && (0...1).contains(x.doubleValue) && (0...1).contains(y.doubleValue)
        }
    }

    static func isValid(_ r: SyncRecord, in list: SyncList) -> Bool {
        func string(_ k: String) -> String? { r[k]?.stringValue }
        func keys(_ k: Set<String>) -> Bool { Set(r.keys) == k }
        func time() -> Bool { r["createdAt"]?.intValue.map { $0 >= -100_000_000_000_000 && $0 <= 100_000_000_000_000 } ?? false }
        func url(_ s: String, max: Int) -> Bool { s.utf16.count <= max && ProfileSafety.isShareableURL(s) }
        switch list {
        case .categories:
            guard keys(["id", "name", "createdAt"]), let id = string("id"), let name = string("name") else { return false }
            return isUUID(id) && isText(name, min: 1, max: 500) && time()
        case .bookmarks:
            guard keys(["id", "title", "url", "categoryID", "createdAt"]), let id = string("id"), let title = string("title"),
                  let u = string("url"), let cat = string("categoryID") else { return false }
            return isUUID(id) && isText(title, min: 1, max: 2000) && url(u, max: 8192) && (cat.isEmpty || isUUID(cat)) && time()
        case .searchSites:
            guard keys(["id", "name", "aliases", "homeURL", "searchTemplate", "enabled", "recommended"]), let id = string("id"),
                  let name = string("name"), let aliases = r["aliases"]?.strings, let home = string("homeURL"),
                  let template = string("searchTemplate"), r["enabled"]?.boolValue != nil, r["recommended"]?.boolValue != nil else { return false }
            return (builtinSites.contains(id) || isCustomID(id)) && isText(name, min: 1, max: 200)
                && aliases.count <= 10 && Set(aliases).count == aliases.count && aliases.allSatisfy { isText($0, min: 1, max: 200) }
                && url(home, max: 8192) && (template.isEmpty || (template.hasPrefix("https://") && url(template, max: 2000)))
        case .aiSites:
            guard keys(["id", "name", "url", "description"]), let id = string("id"), let name = string("name"),
                  let u = string("url"), let d = string("description") else { return false }
            return isCustomID(id) && isText(name, min: 1, max: 200) && u.lowercased().hasPrefix("https://") && url(u, max: 4000) && isText(d, min: 0, max: 2000)
        }
    }

    /// 받은 문서 전체가 맞아야 적용한다(부분 적용 없음).
    static func isValid(_ doc: SyncDocument) -> Bool {
        guard doc.schema == 1, Set(doc.lists.keys) == Set(SyncList.allCases.map(\.rawValue)),
              doc.settings.allSatisfy({ isValidSetting($0.key, $0.value) }) else { return false }
        if let dictionary = doc.settings["inputMate.personalDictionary"]?.objectValue,
           let origins = doc.settings["inputMate.personalDictionaryOrigins"]?.objectValue,
           !origins.keys.allSatisfy({ dictionary[$0] != nil }) { return false }
        for list in SyncList.allCases {
            let items = doc[list]
            guard items.count <= list.limit, Set(items.map(\.syncID)).count == items.count,
                  items.allSatisfy({ isValid($0, in: list) }) else { return false }
        }
        guard doc[.searchSites].filter({ !builtinSites.contains($0.syncID) }).count <= 50 else { return false }
        let categories = Set(doc[.categories].map(\.syncID))
        guard doc[.bookmarks].allSatisfy({ $0.text("categoryID").isEmpty || categories.contains($0.text("categoryID")) }) else { return false }
        return (doc.encoded()?.count ?? .max) <= maxDocumentBytes
    }

    /// 이 Mac 의 값 가운데 규칙을 통과하지 못해 이 Mac 에만 두는 항목.
    static func held(in local: SyncDocument) -> SyncHeld {
        var held = SyncHeld()
        for (key, value) in local.settings where !isValidSetting(key, value) { held.settings.insert(key) }
        for list in SyncList.allCases {
            let bad = local[list].filter { !isValid($0, in: list) }.map(\.syncID)
            if !bad.isEmpty { held.items[list] = Set(bad) }
        }
        return held
    }
}

// MARK: - 세 방향 병합

enum ProfileMergeError: Error, Equatable {
    case limit(SyncList)
    case aliasLimit
}

struct ProfileMergeResult {
    /// 계정에 저장할 문서.
    var upload: SyncDocument
    /// 이 Mac 에 적용할 문서.
    var local: SyncDocument
    /// 저장에 성공한 뒤 다음 비교의 기준.
    var base: SyncDocument
    /// 처음 만난 같은 항목을 계정의 ID 로 맞춘 뒤의 입력(이어 병합할 때 쓴다).
    var remappedLocal: SyncDocument
    /// 그때 바꾼 이 Mac 의 ID → 계정 ID.
    var idMap: [String: String]
}

/// base = 지난번에 맞춘 상태, local = 이 Mac, remote = 계정.
/// 한쪽만 바꾼 것은 그 값, 둘 다 바꾸면 항목의 필드별로 합치고 같은 필드는 이 Mac, 삭제와 수정이 겹치면 수정이 남는다.
/// base 가 없으면(처음·새 기기) 양쪽 항목을 모두 남기고, 같은 항목만 하나로 합친다.
enum ProfileMerge {
    static func merge(base: SyncDocument?, local input: SyncDocument, remote: SyncDocument?,
                      held: SyncHeld, defaults: SyncDocument) throws -> ProfileMergeResult {
        let theirs = remote ?? SyncDocument()
        let base = remote == nil ? nil : base
        var mine = input
        let idMap = pairNewItems(base: base, local: &mine, remote: theirs, held: held)

        var upload = SyncDocument(), local = SyncDocument(), next = SyncDocument()

        for key in Set(mine.settings.keys).union(theirs.settings.keys).union(base?.settings.keys.map { $0 } ?? []) {
            let l = mine.settings[key], r = theirs.settings[key], b = base?.settings[key]
            if l == nil, !held.settings.contains(key) {
                // 새 Mac 에 아직 생성되지 않은 설정은 계정에 있는 값을 복원한다.
                upload.settings[key] = r
                local.settings[key] = r
                next.settings[key] = r
                continue
            }
            guard let l, !held.settings.contains(key) else {
                // 이 Mac 이 올리지 않는 값: 계정 값과 기준은 그대로 두고 이 Mac 값도 건드리지 않는다.
                upload.settings[key] = r
                local.settings[key] = mine.settings[key]
                next.settings[key] = b
                continue
            }
            // 이 Mac 에만 두는 AI 서비스의 켜짐 여부는 목록과 같이 따로 남긴다.
            if key == "aiSites.enabled", let kept = held.items[.aiSites], let mineOn = l.strings {
                func without(_ v: SyncValue?) -> SyncValue? { v?.strings.map { .stringList($0.filter { !kept.contains($0) }) } }
                func restoring(_ merged: SyncValue, from source: [String]) -> SyncValue {
                    .stringList(Set(merged.strings ?? []).union(source.filter(kept.contains)).sorted())
                }
                let value = mergeSetting(key, base: without(b), local: without(l)!, remote: without(r), fallback: defaults.settings[key])
                upload.settings[key] = restoring(value, from: r?.strings ?? [])
                local.settings[key] = restoring(value, from: mineOn)
                next.settings[key] = restoring(value, from: b?.strings ?? [])
                continue
            }
            let value = mergeSetting(key, base: b, local: l, remote: r, fallback: defaults.settings[key])
            upload.settings[key] = value
            local.settings[key] = value
            next.settings[key] = value
        }

        for list in SyncList.allCases {
            let heldIDs = held.items[list] ?? []
            let l = index(mine[list]), r = index(theirs[list]), b = base.map { index($0[list]) } ?? [:]
            let factory = index(defaults[list])
            var merged: [String: SyncRecord] = [:]
            for id in Set(l.keys).union(r.keys) where !heldIDs.contains(id) {
                var value = mergeRecord(list: list, base: b[id], local: l[id], remote: r[id], fallback: factory[id])
                if list == .searchSites, let aliases = value?["aliases"]?.strings, aliases.count > 10 {
                    throw ProfileMergeError.aliasLimit
                }
                // 기본 사이트는 지워지지 않는다.
                if value == nil, factory[id] != nil, list == .searchSites { value = l[id] ?? r[id] }
                if let value { merged[id] = value }
            }
            let kept = Set(merged.keys).union(heldIDs)
            let order = mergeOrder(base: base.map { $0[list].map(\.syncID) }, local: mine[list].map(\.syncID),
                                   remote: theirs[list].map(\.syncID), kept: kept,
                                   preferLocalFirst: base == nil && list == .searchSites
                                    && isFactoryOrder(theirs[list].map(\.syncID), defaults[list].map(\.syncID)))
            upload[list] = order.compactMap { heldIDs.contains($0) ? r[$0] : merged[$0] }
            local[list] = order.compactMap { heldIDs.contains($0) ? l[$0] : merged[$0] }
            next[list] = order.compactMap { heldIDs.contains($0) ? b[$0] : merged[$0] }
        }

        normalize(&upload, protecting: held, defaults: defaults)
        normalize(&local, protecting: held, defaults: defaults)
        for list in SyncList.allCases {
            let heldIDs = held.items[list] ?? []
            let uploaded = index(upload[list])
            next[list] = next[list].map { heldIDs.contains($0.syncID) ? $0 : (uploaded[$0.syncID] ?? $0) }
            let custom: (SyncRecord) -> Bool = { list != .searchSites || !ProfileSchema.builtinSites.contains($0.syncID) }
            let limit = list == .searchSites ? 50 : list.limit
            // 합친 결과가 한도를 넘으면 아무것도 버리지 않고 전체를 보류한다.
            guard upload[list].filter(custom).count <= limit, local[list].filter(custom).count <= limit else { throw ProfileMergeError.limit(list) }
        }
        return ProfileMergeResult(upload: upload, local: local, base: next, remappedLocal: mine, idMap: idMap)
    }

    private static func index(_ items: [SyncRecord]) -> [String: SyncRecord] {
        Dictionary(items.map { ($0.syncID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func fold(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "ko_KR"))
    }

    private static func identity(_ r: SyncRecord, _ list: SyncList) -> String {
        switch list {
        case .categories: return r.text("name").precomposedStringWithCanonicalMapping
        // 같은 주소라도 분류가 다르면 다른 항목이다(카테고리 ID 는 먼저 맞춰 옮긴 값).
        case .bookmarks: return WebPageKey.make(r.text("url")) + "\n" + r.text("categoryID")
        case .searchSites: return [fold(r.text("name")), WebPageKey.make(r.text("homeURL")), r.text("searchTemplate")].joined(separator: "\n")
        case .aiSites: return [fold(r.text("name")), WebPageKey.make(r.text("url"))].joined(separator: "\n")
        }
    }

    /// 항목 ID 와 즐겨찾기의 카테고리 ID 를 함께 바꾼다.
    static func remap(_ doc: SyncDocument, _ map: [String: String]) -> SyncDocument {
        guard !map.isEmpty else { return doc }
        var doc = doc
        if let enabled = doc.settings["aiSites.enabled"]?.strings {
            doc.settings["aiSites.enabled"] = .stringList(Set(enabled.map { map[$0] ?? $0 }).sorted())
        }
        if let selected = doc.settings["aiSites.selected"]?.stringValue {
            doc.settings["aiSites.selected"] = .string(map[selected] ?? selected)
        }
        for list in SyncList.allCases {
            doc[list] = doc[list].map { record in
                var record = record
                if let mapped = map[record.syncID] { record["id"] = .string(mapped) }
                if list == .bookmarks, let mapped = map[record.text("categoryID")] { record["categoryID"] = .string(mapped) }
                return record
            }
        }
        return doc
    }

    /// 양쪽이 따로 만든 같은 항목(ID 만 다름)은 계정의 ID 로 합친다.
    private static func pairNewItems(base: SyncDocument?, local: inout SyncDocument, remote: SyncDocument, held: SyncHeld) -> [String: String] {
        var map: [String: String] = [:]
        for list in SyncList.allCases {
            // 카테고리를 먼저 맞춘 뒤 즐겨찾기의 참조를 옮긴다.
            if list == .bookmarks { local = remap(local, map) }
            let baseIDs = Set(base?[list].map(\.syncID) ?? [])
            let localIDs = Set(local[list].map(\.syncID)), remoteIDs = Set(remote[list].map(\.syncID))
            // 즐겨찾기는 같은 분류에서 적힌 주소까지 같은 것을 먼저 맞추고, 남은 것을 같은 페이지끼리 맞춘다.
            var keys: [(SyncRecord) -> String] = [{ identity($0, list) }]
            if list == .bookmarks { keys.insert({ $0.text("url") + "\n" + $0.text("categoryID") }, at: 0) }
            if list == .searchSites {
                keys.insert({ [fold($0.text("name")), $0.text("homeURL"), $0.text("searchTemplate")].joined(separator: "\n") }, at: 0)
            }
            var taken: Set<String> = []
            for keyOf in keys {
                var candidates: [String: [String]] = [:]
                for r in remote[list] where !baseIDs.contains(r.syncID) && !localIDs.contains(r.syncID) && !taken.contains(r.syncID) {
                    candidates[keyOf(r), default: []].append(r.syncID)
                }
                local[list] = local[list].map { record in
                    let id = record.syncID
                    guard !baseIDs.contains(id), !remoteIDs.contains(id), !(held.items[list]?.contains(id) ?? false) else { return record }
                    let key = keyOf(record)
                    guard var found = candidates[key], !found.isEmpty else { return record }
                    let target = found.removeFirst()
                    candidates[key] = found
                    taken.insert(target)
                    var record = record
                    record["id"] = .string(target)
                    map[id] = target
                    return record
                }
            }
        }
        local = remap(local, map)
        return map
    }

    private static func mergeSetting(_ key: String, base: SyncValue?, local: SyncValue, remote: SyncValue?, fallback: SyncValue?) -> SyncValue {
        guard let remote else { return local }
        if local == remote { return local }
        if ["inputMate.personalDictionary", "inputMate.personalDictionaryOrigins", "inputMate.appLanguageRules", "inputMate.preferences"].contains(key),
           let localMap = local.objectValue, let remoteMap = remote.objectValue {
            let baseMap = base?.objectValue ?? [:]
            return .object(mergeMap(base: baseMap, local: localMap, remote: remoteMap,
                                    fallback: fallback?.objectValue ?? [:]))
        }
        let isSet = ProfileSchema.setSettings.contains(key)
        guard let base else {
            // 처음 만남: 한쪽이 기본값이면 사용자가 바꾼 쪽을 남기고, 둘 다 바꿨으면 계정 값(집합은 합침).
            if local == fallback { return remote }
            if remote == fallback { return local }
            if isSet, let l = local.strings, let r = remote.strings { return .stringList(Set(l).union(r).sorted()) }
            return remote
        }
        if local == base { return remote }
        if remote == base { return local }
        if isSet, let l = local.strings, let r = remote.strings, let b = base.strings {
            let added = Set(l).subtracting(b), removed = Set(b).subtracting(l)
            return .stringList(Set(r).union(added).subtracting(removed).sorted())
        }
        return local
    }

    /// 입력 옵션은 필드별, 앱별 입력 규칙과 사전은 항목별로 병합한다.
    private static func mergeMap(base: [String: SyncValue], local: [String: SyncValue],
                                 remote: [String: SyncValue], fallback: [String: SyncValue]) -> [String: SyncValue] {
        var result: [String: SyncValue] = [:]
        for key in Set(base.keys).union(local.keys).union(remote.keys).union(fallback.keys) {
            let mine = local[key], theirs = remote[key], before = base[key]
            if mine == theirs { result[key] = mine; continue }
            if mine == before { result[key] = theirs; continue }
            if theirs == before { result[key] = mine; continue }
            if before == nil, mine == fallback[key] { result[key] = theirs; continue }
            if before == nil, theirs == fallback[key] { result[key] = mine; continue }
            if let mineMap = mine?.objectValue, let theirMap = theirs?.objectValue {
                result[key] = .object(mergeMap(base: before?.objectValue ?? [:], local: mineMap,
                                                remote: theirMap, fallback: fallback[key]?.objectValue ?? [:]))
            } else {
                // 같은 설정을 양쪽에서 다르게 바꾼 경우 이 Mac 값을 유지한다.
                result[key] = mine
            }
        }
        return result
    }

    private static func mergeAliases(base: [String], local: [String], remote: [String]) -> [String] {
        if local == base { return remote }
        if remote == base { return local }

        let baseFolded = Set(base.map(fold))
        let localFolded = Set(local.map(fold))
        let removedByLocal = baseFolded.subtracting(localFolded)

        var localByFold: [String: String] = [:]
        for alias in local {
            let key = fold(alias)
            if localByFold[key] == nil { localByFold[key] = alias }
        }
        var baseByFold: [String: String] = [:]
        for alias in base {
            let key = fold(alias)
            if baseByFold[key] == nil { baseByFold[key] = alias }
        }

        var result: [String] = []
        var seen: Set<String> = []
        for alias in remote {
            let key = fold(alias)
            guard !removedByLocal.contains(key), seen.insert(key).inserted else { continue }
            if let baseSpelling = baseByFold[key], alias == baseSpelling,
               let localSpelling = localByFold[key], localSpelling != baseSpelling {
                result.append(localSpelling)
            } else {
                result.append(alias)
            }
        }
        for alias in local {
            let key = fold(alias)
            guard !baseFolded.contains(key), seen.insert(key).inserted else { continue }
            result.append(alias)
        }
        return result
    }

    private static func mergeRecord(list: SyncList, base: SyncRecord?, local: SyncRecord?, remote: SyncRecord?, fallback: SyncRecord?) -> SyncRecord? {
        guard let base else {
            guard let local else { return remote }
            guard let remote else { return local }
            if let fallback {
                if local == fallback { return remote }
                if remote == fallback { return local }
                var merged = remote
                for (field, value) in local {
                    if list == .searchSites, field == "aliases" {
                        merged["aliases"] = .stringList(mergeAliases(base: fallback["aliases"]?.strings ?? [],
                                                                     local: value.strings ?? [],
                                                                     remote: remote["aliases"]?.strings ?? []))
                    } else if value != fallback[field], remote[field] == fallback[field] {
                        merged[field] = value
                    }
                }
                return merged
            }
            if list == .searchSites {
                var merged = remote
                merged["aliases"] = .stringList(mergeAliases(base: [],
                                                             local: local["aliases"]?.strings ?? [],
                                                             remote: remote["aliases"]?.strings ?? []))
                return merged
            }
            return remote
        }
        if local == base { return remote }
        if remote == base { return local }
        guard let local else { return remote }
        guard var merged = remote else { return local }
        for (field, value) in local where value != base[field] {
            if list == .searchSites, field == "aliases" {
                merged["aliases"] = .stringList(mergeAliases(base: base["aliases"]?.strings ?? [],
                                                             local: value.strings ?? [],
                                                             remote: remote?["aliases"]?.strings ?? []))
            } else {
                merged[field] = value
            }
        }
        return merged
    }

    private static func isFactoryOrder(_ remote: [String], _ factory: [String]) -> Bool {
        Array(remote.filter(factory.contains)) == factory.filter(remote.contains) && Array(remote.prefix(factory.count)).allSatisfy(factory.contains)
    }

    private static func mergeOrder(base: [String]?, local: [String], remote: [String], kept: Set<String>, preferLocalFirst: Bool) -> [String] {
        var localFirst = preferLocalFirst
        if let base {
            let common = Set(base).intersection(local)
            localFirst = base.filter(common.contains) != local.filter(common.contains)
        }
        let primary = localFirst ? local : remote, secondary = localFirst ? remote : local
        var result = primary.filter(kept.contains)
        var placed = Set(result)
        // 다른 쪽에만 있는 항목은 그쪽에서 바로 앞에 있던 항목 뒤에 둔다.
        var previous: String?
        for id in secondary where kept.contains(id) {
            if !placed.contains(id) {
                let at = previous.flatMap { p in result.firstIndex(of: p) }.map { $0 + 1 } ?? 0
                result.insert(id, at: at)
                placed.insert(id)
            }
            previous = id
        }
        return result
    }

    /// 병합으로 생긴 모순(사라진 카테고리, 겹친 이름)을 정리한다. 항목은 버리지 않는다.
    private static func normalize(_ doc: inout SyncDocument, protecting held: SyncHeld = SyncHeld(), defaults: SyncDocument = SyncDocument()) {
        func disambiguate(_ name: String, max: Int, taken: Set<String>, folding: (String) -> String) -> String {
            var n = 2
            var candidate = name
            repeat {
                let suffix = " (\(n))"
                candidate = String(name.prefix(max - suffix.count)) + suffix
                n += 1
            } while taken.contains(folding(candidate))
            return candidate
        }

        func uniqueNames(_ list: SyncList, max: Int, folding: (String) -> String) {
            let heldIDs = held.items[list] ?? []
            var taken = Set(doc[list].filter { heldIDs.contains($0.syncID) }.map { folding($0.text("name")) })
            if list == .searchSites {
                let factoryNames = Dictionary(defaults[.searchSites].map { ($0.syncID, $0.text("name")) }, uniquingKeysWith: { first, _ in first })
                let builtinNames = Set(doc[.searchSites].filter { ProfileSchema.builtinSites.contains($0.syncID) }.map { folding($0.text("name")) })
                taken.formUnion(builtinNames)
                for record in doc[.searchSites] where heldIDs.contains(record.syncID) && ProfileSchema.builtinSites.contains(record.syncID) {
                    for alias in record["aliases"]?.strings ?? [] {
                        taken.insert(folding(alias))
                    }
                }
                var builtinTaken = Set(doc[.searchSites].filter { heldIDs.contains($0.syncID) }.map { folding($0.text("name")) })
                doc[.searchSites] = doc[.searchSites].map { record in
                    guard ProfileSchema.builtinSites.contains(record.syncID), !heldIDs.contains(record.syncID) else { return record }
                    var record = record
                    var name = record.text("name")
                    if builtinTaken.contains(folding(name)) {
                        if let factoryName = factoryNames[record.syncID], !builtinTaken.contains(folding(factoryName)), !taken.contains(folding(factoryName)) {
                            name = factoryName
                        } else {
                            name = disambiguate(name, max: max, taken: builtinTaken.union(taken), folding: folding)
                        }
                        record["name"] = .string(name)
                    }
                    builtinTaken.insert(folding(name))
                    taken.insert(folding(name))
                    return record
                }
            }
            doc[list] = doc[list].map { record in
                var record = record
                var name = record.text("name")
                let isProtected = heldIDs.contains(record.syncID) || (list == .searchSites && ProfileSchema.builtinSites.contains(record.syncID))
                if taken.contains(folding(name)), !isProtected {
                    name = disambiguate(name, max: max, taken: taken, folding: folding)
                    record["name"] = .string(name)
                }
                taken.insert(folding(name))
                return record
            }
        }
        uniqueNames(.categories, max: 50, folding: { $0 })
        uniqueNames(.searchSites, max: 40, folding: fold)
        uniqueNames(.aiSites, max: 40, folding: fold)

        // 별칭은 한 사이트만 쓸 수 있다: 이름이 먼저, 그다음 앞선 사이트의 별칭(이 Mac에만 둔 항목 포함).
        var taken = Set(doc[.searchSites].map { fold($0.text("name")) })
        for record in doc[.searchSites] where held.items[.searchSites]?.contains(record.syncID) ?? false {
            for alias in record["aliases"]?.strings ?? [] {
                taken.insert(fold(alias))
            }
        }
        doc[.searchSites] = doc[.searchSites].map { record in
            var record = record
            if !(held.items[.searchSites]?.contains(record.syncID) ?? false) {
                if record.text("searchTemplate").isEmpty {
                    record["recommended"] = .bool(false)
                }
                if let aliases = record["aliases"]?.strings {
                    record["aliases"] = .stringList(aliases.filter { taken.insert(fold($0)).inserted })
                }
            }
            return record
        }

        let categories = Set(doc[.categories].map(\.syncID))
        doc[.bookmarks] = doc[.bookmarks].map { record in
            var record = record
            if !record.text("categoryID").isEmpty, !categories.contains(record.text("categoryID")) { record["categoryID"] = .string("") }
            return record
        }
    }
}
