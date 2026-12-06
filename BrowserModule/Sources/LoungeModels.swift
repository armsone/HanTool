import Foundation
import CryptoKit

// 한브라 라운지: 하나 계정으로 로그인한 사람들이 직접 고른 생각·질문·링크 모음을 나누는 네이티브 패널의 자료 형식.
// 서버 계약은 Hanstree-Workroom `lounge.mjs` 의 `/api/lounge` 와 같다.

struct LoungeAccount: Equatable {
    /// 서버가 세션에서 정한 계정 값('master' 또는 계정 id). 쓰기 요청이 이 계정인지 확인하는 데만 쓴다.
    var key: String
    var name: String
}

struct LoungeLink: Codable, Equatable, Hashable {
    var title: String
    var url: String

    var host: String { URLComponents(string: url)?.host ?? "" }
}

struct LoungeReply: Decodable, Identifiable, Equatable {
    var id: String
    var text: String
    var links: [LoungeLink]
    var authorName: String
    var mine: Bool
    var createdAt: Double
}

struct LoungeShareRecord: Decodable, Equatable {
    var ref: String
    var id: String
    var title: String
    var note: String
    var links: [LoungeLink]
    var authorName: String
    var mine: Bool
    var createdAt: Double
    var updatedAt: Double
    /// 서버가 정한 공유 만료 시각(ms). 7일 만료가 없는 이전 서버는 보내지 않는다.
    var expiresAt: Double?
    var replies: [LoungeReply]
}

struct LoungePostRecord: Decodable, Equatable {
    var ref: String
    var id: String
    var kind: String
    var text: String
    var links: [LoungeLink]
    var authorName: String
    var mine: Bool
    var createdAt: Double
    var replies: [LoungeReply]
}

/// 로그인한 계정만의 공유 모음 보기 설정. 값은 모음의 `ref` 다.
struct LoungeCollectionLayout: Codable, Equatable {
    /// 서버가 받는 목록 길이(`lounge.mjs` 의 `layoutRefs`).
    static let maxRefs = 1000

    var collapsed: [String] = []
    var order: [String] = []

    /// 저장한 순서를 따르고, 순서에 없는 새 모음은 받은 순서 그대로 뒤에 붙인다.
    func arranged(_ refs: [String]) -> [String] {
        let present = Set(refs)
        let known = order.filter { present.contains($0) }
        let placed = Set(known)
        return known + refs.filter { !placed.contains($0) }
    }

    /// 보이는 모음 `visible`(화면 순서)에서 `ref` 를 한 칸 옮긴 전체 순서. 옮길 수 없으면 nil.
    /// 지금 안 보이는 모음의 저장 위치는 그대로 둔다.
    func moving(_ ref: String, by offset: Int, visible: [String]) -> [String]? {
        guard let from = visible.firstIndex(of: ref), visible.indices.contains(from + offset) else { return nil }
        let saved = Set(order)
        var next = order + visible.filter { !saved.contains($0) }
        guard let a = next.firstIndex(of: ref), let b = next.firstIndex(of: visible[from + offset]) else { return nil }
        next.swapAt(a, b)
        return Self.bounded(next, keeping: Set(visible))
    }

    /// 보이는 모음을 `visible` 순서로 놓은 전체 순서. 지금 안 보이는 모음의 저장 위치는 그대로 둔다.
    func reordered(_ visible: [String]) -> [String] {
        let saved = Set(order)
        let shown = Set(visible)
        var queue = visible.makeIterator()
        let next = (order + visible.filter { !saved.contains($0) }).map { shown.contains($0) ? queue.next() ?? $0 : $0 }
        return Self.bounded(next, keeping: shown)
    }

    /// 한도를 넘으면 지금 안 보이는 식별자를 앞에서부터 버린다.
    static func bounded(_ refs: [String], keeping visible: Set<String>) -> [String] {
        var excess = refs.count - maxRefs
        guard excess > 0 else { return refs }
        let trimmed = refs.filter { ref in
            guard excess > 0, !visible.contains(ref) else { return true }
            excess -= 1
            return false
        }
        return Array(trimmed.prefix(maxRefs))
    }
}

/// `POST /api/lounge/layout` 의 응답.
struct LoungeLayoutReply: Decodable {
    var collectionLayout: LoungeCollectionLayout
}

struct LoungeFeed: Decodable, Equatable {
    struct Viewer: Decodable, Equatable {
        var accountKey: String
        var name: String
    }
    var viewer: Viewer
    var shares: [LoungeShareRecord]
    var posts: [LoungePostRecord]
    var myShareIds: [String]
    /// 기간이 끝나 내려간 내 공유 식별자(공유 해제와 구별한다).
    var myExpiredShareIds: [String]?
    /// 응답을 만든 서버 시각(ms). `expiresAt` 까지 남은 시간은 이 값으로만 계산한다.
    var now: Double?
    /// 보기 설정을 저장하지 않는 이전 서버(또는 서버가 읽지 못한 때)는 보내지 않는다.
    var collectionLayout: LoungeCollectionLayout?
}

enum LoungeThreadKind: String, Equatable {
    case thought, question, collection

    var label: String {
        switch self {
        case .thought: return "생각"
        case .question: return "질문"
        case .collection: return "모음"
        }
    }

    var symbol: String {
        switch self {
        case .thought: return "lightbulb"
        case .question: return "questionmark.bubble"
        case .collection: return "folder"
        }
    }
}

/// 화면에 한 줄로 보이는 대화 하나(생각·질문·모음). `ref` 는 답글을 다는 대상이다.
struct LoungeThread: Identifiable, Equatable {
    var ref: String
    /// 삭제할 때 쓰는 식별자(글 id 또는 내 공유 id).
    var itemID: String
    var kind: LoungeThreadKind
    var title: String
    var text: String
    var links: [LoungeLink]
    var authorName: String
    var mine: Bool
    var createdAt: Double
    var activityAt: Double
    var replies: [LoungeReply]
    /// 모음에만 있다. 한마디는 만료되지 않는다.
    var expiresAt: Double?

    var id: String { ref }

    /// 최근 활동(새 글·수정·답글)이 위로 온다.
    static func merged(_ feed: LoungeFeed) -> [LoungeThread] {
        let posts = feed.posts.map { post in
            LoungeThread(ref: post.ref, itemID: post.id, kind: post.kind == "question" ? .question : .thought, title: "",
                         text: post.text, links: post.links, authorName: post.authorName, mine: post.mine,
                         createdAt: post.createdAt, activityAt: post.replies.map(\.createdAt).max() ?? post.createdAt,
                         replies: post.replies)
        }
        let shares = feed.shares.map { share in
            LoungeThread(ref: share.ref, itemID: share.id, kind: .collection, title: share.title, text: share.note,
                         links: Array(share.links.prefix(LoungeLinkPolicy.maxLinksPerShare)), authorName: share.authorName,
                         mine: share.mine, createdAt: share.createdAt,
                         activityAt: max(share.updatedAt, share.replies.map(\.createdAt).max() ?? 0),
                         replies: share.replies, expiresAt: share.expiresAt)
        }
        return (posts + shares).sorted { $0.activityAt == $1.activityAt ? $0.ref < $1.ref : $0.activityAt > $1.activityAt }
    }

    /// 이 페이지를 출처로 붙인 글·답글이 있는지.
    func mentions(pageKey: String) -> Bool {
        links.contains { LoungeLinkPolicy.pageKey($0.url) == pageKey }
            || replies.contains { reply in reply.links.contains { LoungeLinkPolicy.pageKey($0.url) == pageKey } }
    }
}

/// 날씨를 조회할 대략 위치(소수 둘째 자리, 약 1km). 하나 화면의 `af-weather-region` 형식과 같다.
struct LoungeRegion: Codable, Equatable {
    var latitude: Double
    var longitude: Double
    var name: String

    var isValid: Bool { latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180 }

    static func rounded(latitude: Double, longitude: Double, name: String = "") -> LoungeRegion {
        LoungeRegion(latitude: (latitude * 100).rounded() / 100, longitude: (longitude * 100).rounded() / 100,
                     name: String(name.prefix(80)))
    }
}

struct LoungeWeather: Equatable {
    struct Hour: Equatable {
        /// 조회 지역의 현지 시각 `yyyy-MM-ddTHH:mm`.
        var time: String
        var temperature: Double
        var code: Int
        var isDay: Bool
        /// 제공되지 않으면 nil(0 으로 채우지 않는다).
        var precipitation: Int?
    }

    struct Day: Equatable {
        /// 조회 지역의 날짜 `yyyy-MM-dd`.
        var date: String
        var code: Int
        var high: Double
        var low: Double
        var precipitation: Int?
    }

    var temperature: Double
    var code: Int
    var isDay: Bool
    var place: String
    /// 어느 저장 지역을 썼는지 화면에 밝힌다.
    var origin: String
    var attribution: String
    /// 앱이 서버에서 받은 시각.
    var checkedAt: Date
    /// 날씨 제공처의 관측 기준 시각(현지). 상세 응답에만 있다.
    var observedAt: String = ""
    var timeZone: String = ""
    var hours: [Hour] = []
    var days: [Day] = []

    /// 상세 응답에서 형식이 맞는 시간·날짜만 담는다. 빠지거나 어긋난 값은 만들지 않는다.
    mutating func readForecast(_ object: [String: Any]) {
        observedAt = object["current_time"] as? String ?? ""
        timeZone = object["timezone"] as? String ?? ""
        func number(_ value: Any?) -> Double? {
            guard let found = (value as? NSNumber)?.doubleValue, found.isFinite else { return nil }
            return found
        }
        func chance(_ value: Any?) -> Int? {
            guard let found = number(value), (0...100).contains(found) else { return nil }
            return Int(found.rounded())
        }
        hours = Array((object["hourly"] as? [[String: Any]] ?? []).compactMap { item -> Hour? in
            guard let time = item["time"] as? String, time.count >= 13, let temperature = number(item["temperature_2m"]),
                  let code = number(item["weather_code"]) else { return nil }
            return Hour(time: time, temperature: temperature, code: Int(code), isDay: number(item["is_day"]) != 0,
                        precipitation: chance(item["precipitation_probability"]))
        }.prefix(7))
        days = Array((object["daily"] as? [[String: Any]] ?? []).compactMap { item -> Day? in
            guard let date = item["time"] as? String, date.count == 10, let code = number(item["weather_code"]),
                  let high = number(item["temperature_2m_max"]), let low = number(item["temperature_2m_min"]) else { return nil }
            return Day(date: date, code: Int(code), high: high, low: low,
                       precipitation: chance(item["precipitation_probability_max"]))
        }.prefix(7))
    }

    /// 조회 지역 시각으로 지금을 적는다(`지금`·`오늘`은 자료의 시각이 실제 지금일 때만 쓴다).
    private func local(_ format: String, _ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: timeZone) ?? .current
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    func hourLabel(_ hour: Hour, now: Date) -> String {
        if hour.time.hasPrefix(local("yyyy-MM-dd'T'HH", now)) { return "지금" }
        return Int(hour.time.dropFirst(11).prefix(2)).map { "\($0)시" } ?? ""
    }

    func isToday(_ day: Day, now: Date) -> Bool { day.date == local("yyyy-MM-dd", now) }

    func dayLabel(_ day: Day, now: Date) -> String {
        if isToday(day, now: now) { return "오늘" }
        let parts = day.date.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return day.date }
        return ["일", "월", "화", "수", "목", "금", "토"][calendar.component(.weekday, from: date) - 1]
    }

    /// 관측 기준 시각 `M.d HH:mm`.
    var observedStamp: String {
        guard observedAt.count >= 16, let month = Int(observedAt.dropFirst(5).prefix(2)),
              let day = Int(observedAt.dropFirst(8).prefix(2)) else { return "" }
        return "\(month).\(day) \(observedAt.dropFirst(11).prefix(5))"
    }

    static func degrees(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        return "\(rounded < 0 ? "−" : "")\(abs(rounded))°"
    }

    /// 하나 날씨 카드(`alfred.js`)와 같은 그림.
    static func emoji(_ code: Int, isDay: Bool) -> String {
        switch code {
        case 0: return isDay ? "☀️" : "🌙"
        case 1, 2: return isDay ? "⛅" : "☁️"
        case 45, 48: return "🌫️"
        case 51...57: return "🌦️"
        case 61...67, 80...82: return "🌧️"
        case 71...77, 85, 86: return "🌨️"
        case 95...99: return "⛈️"
        default: return "☁️"
        }
    }

    static func label(_ code: Int) -> String {
        switch code {
        case 0: return "맑음"
        case 1, 2: return "구름 조금"
        case 45, 48: return "안개"
        case 51...57: return "이슬비"
        case 61...67, 80...82: return "비"
        case 71...77, 85, 86: return "눈"
        case 95...: return "뇌우"
        default: return "흐림"
        }
    }

    var label: String { Self.label(code) }
}

/// 화면 파일에 의존하지 않는 최소 웹 주소 확인.
enum BrowserWebAddress {
    static func isWeb(_ raw: String) -> Bool {
        guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https", parts.user == nil, parts.password == nil,
              let host = parts.host, !host.isEmpty else { return false }
        return true
    }
}

/// 라운지에 올릴 수 있는 주소·글자 규칙. 서버(`lounge.mjs`)가 최종 판정하며, 앱은 보내기 전에 같은 기준으로 거른다.
enum LoungeLinkPolicy {
    static let maxURLLength = 2048
    static let maxLinkTitle = 200
    static let maxShareTitle = 120
    static let maxText = 2000
    static let maxLinksPerShare = 9
    static let maxActiveSharesPerAccount = 3
    /// 한 사람이 남길 수 있는 최신 한마디(질문 포함) 수. 답글과 즐겨찾기 공유는 세지 않는다.
    static let maxPostsPerAccount = 10
    private static let privateSuffixes: Set<String> = ["localhost", "local", "localdomain", "internal", "intranet", "lan", "home", "corp", "private", "test", "invalid", "example", "onion", "arpa"]

    /// 공인 인터넷의 이름(IP 주소·내부망 이름 제외).
    static func isPublicHost(_ raw: String) -> Bool {
        var host = raw.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, !host.contains(":"), !host.contains("["), !host.contains("%") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2, !labels.contains(""), let last = labels.last, !privateSuffixes.contains(last) else { return false }
        // 숫자로 끝나는 이름은 IP 주소(10진·16진 표기 포함)로 해석될 수 있다.
        return !last.allSatisfy({ $0.isASCII && $0.isNumber }) && !last.hasPrefix("0x")
    }

    /// 모아보기에서 열 수 있는 원문 주소(공개 HTTPS).
    static func publicArticleURL(_ raw: String) -> URL? {
        guard raw.utf16.count <= maxURLLength, let parts = URLComponents(string: raw), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, let host = parts.host, isPublicHost(host) else { return nil }
        return URL(string: raw)
    }

    /// 다른 회원이 올린 모음에서 열 수 있는 링크: 공개 주소만, 같은 페이지는 한 번, 올린 순서 그대로 최대 9개.
    static func openable(_ links: [LoungeLink]) -> [LoungeLink] {
        var seen = Set<String>()
        return Array(links.filter { publicURL($0.url) != nil && seen.insert(pageKey($0.url)).inserted }.prefix(maxLinksPerShare))
    }

    /// 모든 로그인 계정이 봐도 되는 공개 http(s) 주소면 그대로, 아니면 nil.
    static func publicURL(_ raw: String) -> String? {
        let url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, url.utf16.count <= maxURLLength, !url.contains("\\"),
              ProfileSafety.isShareableURL(url),
              let parts = URLComponents(string: url), parts.user == nil, parts.password == nil,
              let host = parts.host, isPublicHost(host) else { return nil }
        return url
    }

    /// 같은 페이지를 가리키는지 비교하는 키(저장하거나 보낼 때는 쓰지 않는다). 조각(#...)과 끝 빗금은 무시한다.
    static func pageKey(_ raw: String) -> String {
        guard var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              let host = parts.host?.lowercased() else { return raw }
        parts.scheme = scheme
        parts.host = host
        parts.fragment = nil
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path
        return parts.string ?? raw
    }

    private static func isUnsafe(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x00...0x08, 0x0B...0x1F, 0x7F...0x9F, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }

    static func cleanTitle(_ raw: String, fallback: String, limit: Int = maxLinkTitle) -> String {
        func clean(_ value: String) -> String {
            let safe = String(String.UnicodeScalarView(value.precomposedStringWithCanonicalMapping.unicodeScalars.filter { !isUnsafe($0) }))
            let joined = safe.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return String(String.UnicodeScalarView(joined.unicodeScalars.prefix(limit))).trimmingCharacters(in: .whitespaces)
        }
        let title = clean(raw)
        if !title.isEmpty { return title }
        let other = clean(fallback)
        return other.isEmpty ? "링크" : other
    }

    /// 본문: 줄바꿈은 유지하고 제어·방향 문자는 뺀다. 길이는 서버와 같이 유니코드 글자 수로 센다.
    static func cleanText(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .precomposedStringWithCanonicalMapping
        return String(String.UnicodeScalarView(normalized.unicodeScalars.filter { !isUnsafe($0) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 같은 입력이면 항상 같은 UUID(같은 분류를 다시 공유하면 새 글이 아니라 갱신이 된다).
    static func stableUUID(_ seed: String) -> String {
        var bytes = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15])).uuidString.lowercased()
    }
}
