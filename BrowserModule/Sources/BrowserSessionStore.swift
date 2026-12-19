import Foundation

/// 한툴을 정상 종료할 때 열려 있던 일반 브라우저 탭. 다음 실행에서 브라우저 화면을 처음 열 때 한 번만 읽고 지운다.
struct BrowserSession: Codable, Equatable {
    struct Tab: Codable, Equatable {
        /// nil = 기본 시작 화면 탭.
        var url: String?
        var title: String?
        /// 검증된 뒤로/앞으로 방문 주소 목록(민감정보·폼 데이터 제외).
        var backURLs: [String]?
        var forwardURLs: [String]?
    }
    var version = BrowserSession.currentVersion
    var tabs: [Tab]
    /// 주 창(첫 창)의 선택 탭 번호. 옛 파일과 같은 뜻이다.
    var activeIndex: Int
    /// 창별 탭 수(첫 값이 주 창, 합이 `tabs.count`). nil = 한 창뿐인 옛 파일. 옛 버전은 이 항목을 무시하고 모든 탭을 한 창으로 읽는다.
    var windowTabCounts: [Int]?
    /// 창별 선택 탭 번호(그 창의 탭 안에서).
    var windowActiveIndexes: [Int]?

    static let currentVersion = 1

    /// 창별로 나눈 탭. 창 정보가 없거나 맞지 않으면 모두 한 창으로 본다(탭을 잃지 않는다).
    var windowSlices: [(tabs: [Tab], active: Int)] {
        guard let counts = windowTabCounts, counts.count > 1, counts.allSatisfy({ $0 >= 0 }),
              counts.reduce(0, +) == tabs.count else { return [(tabs, activeIndex)] }
        var start = 0
        var slices: [(tabs: [Tab], active: Int)] = []
        for (index, count) in counts.enumerated() {
            let part = Array(tabs[start..<(start + count)])
            start += count
            let saved = (windowActiveIndexes.flatMap { $0.indices.contains(index) ? $0[index] : nil }) ?? 0
            slices.append((part, max(0, min(saved, max(0, count - 1)))))
        }
        return slices
    }
}

/// 저장 파일 하나(`browser-session.json`, 0600). 주소는 저장할 때와 읽을 때 모두 `safeURL`을 통과해야 한다.
@MainActor
final class BrowserSessionStore {
    static let fileName = "browser-session.json"
    private static let maxFileBytes = 8 * 1024 * 1024
    static let maxHistoryURLsPerDirection = 50
    private static let maxTitleLength = 200

    let fileURL: URL
    /// 이전 읽기 실패로 보존한 기존 파일을 다음 저장/정리에서 덮어쓰거나 지우지 않기 위한 표시.
    private var unreadableStoreOnConsume = false

    init(directory: URL) {
        fileURL = directory.appendingPathComponent(Self.fileName, isDirectory: false)
    }

    /// 되살릴 것이 없으면(빈 목록, 시작 화면 탭 하나) 이전 파일을 지운다. 그 외에는 같은 폴더의 0600 임시 파일을
    /// 완전히 쓴 뒤 한 번에 바꿔치기한다. 인코딩·쓰기에 실패하면 이전 파일은 그대로 남는다.
    @discardableResult
    func save(_ session: BrowserSession) -> Bool {
        guard !unreadableStoreOnConsume else { return false }
        guard !session.tabs.isEmpty, session.tabs.count > 1 || session.tabs[0].url != nil else {
            clear()
            return true
        }
        let parent = fileURL.deletingLastPathComponent()
        let temporary = parent
            .appendingPathComponent(".\(Self.fileName).\(UUID().uuidString).tmp", isDirectory: false)
        // 성공하면 임시 이름은 이미 사라져 있다.
        defer { unlink(temporary.path) }
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var data = try JSONEncoder().encode(session)
            if data.count > Self.maxFileBytes {
                var trimmed = session
                trimmed.tabs = session.tabs.map { tab in
                    var copy = tab
                    copy.backURLs = nil
                    copy.forwardURLs = nil
                    return copy
                }
                data = try JSONEncoder().encode(trimmed)
            }
            guard data.count <= Self.maxFileBytes else { throw POSIXError(.EFBIG) }
            let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary.path, fileURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return true
        } catch {
            // 주소나 제목은 진단에 남기지 않는다.
            NSLog("HanTool browser session save failed status=%ld", (error as NSError).code)
            return false
        }
    }

    func clear() {
        unreadableStoreOnConsume = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// 한 번 읽으면 파일을 지운다(오래된 목록이 다시 살아나지 않게). 읽을 수 없거나 형식이 다르면 nil.
    /// 일시적 읽기 오류(EINTR/EAGAIN 등)에서는 파일을 지우지 않고 보존한다.
    func consume(maxTabs: Int) -> BrowserSession? {
        let fm = FileManager.default
        var st = stat()
        if lstat(fileURL.path, &st) != 0 {
            if errno == ENOENT {
                unreadableStoreOnConsume = false
            } else {
                unreadableStoreOnConsume = true
            }
            return nil
        }
        let size: Int
        do {
            let attrs = try fm.attributesOfItem(atPath: fileURL.path)
            guard let byteCount = (attrs[.size] as? NSNumber)?.intValue else {
                clear()
                return nil
            }
            size = byteCount
        } catch let error as NSError where Self.isNoSuchFileError(error) {
            unreadableStoreOnConsume = false
            return nil
        } catch {
            unreadableStoreOnConsume = true
            return nil
        }
        guard size <= Self.maxFileBytes else {
            clear()
            return nil
        }
        let data: Data
        do {
            data = try readDataRetryingTransient(at: fileURL)
        } catch let error as NSError where Self.isNoSuchFileError(error) {
            unreadableStoreOnConsume = false
            return nil
        } catch {
            unreadableStoreOnConsume = true
            return nil
        }
        clear()
        guard let stored = try? JSONDecoder().decode(BrowserSession.self, from: data),
              stored.version == BrowserSession.currentVersion,
              !stored.tabs.isEmpty, stored.tabs.count <= maxTabs else { return nil }
        let entries: [BrowserSession.Tab?] = stored.tabs.map { tab in
            guard let raw = tab.url else { return BrowserSession.Tab() }
            return Self.safeTab(raw, title: tab.title, backURLs: tab.backURLs, forwardURLs: tab.forwardURLs)
        }
        // 창 구분을 유지한 채 다시 걸러 낸다(걸러진 탭만 빠지고 창별 순서는 그대로).
        var offset = 0
        var windows: [(entries: [BrowserSession.Tab?], selected: Int)] = []
        for slice in stored.windowSlices {
            windows.append((Array(entries[offset..<(offset + slice.tabs.count)]), slice.active))
            offset += slice.tabs.count
        }
        return Self.merged(windows)
    }

    /// 창마다 걸러 낸 탭을 한 파일 형태로 합친다. 첫 창(주 창)은 비어도 자리를 지키고, 탭이 없는 추가 창은 뺀다.
    /// 합친 탭 수에는 창당 한도(100)를 적용하지 않는다(창마다 따로 100개까지이므로 합이 넘어도 잃지 않는다).
    static func merged(_ windows: [(entries: [BrowserSession.Tab?], selected: Int)]) -> BrowserSession {
        var tabs: [BrowserSession.Tab] = []
        var counts: [Int] = []
        var actives: [Int] = []
        for (index, window) in windows.enumerated() {
            let part = session(window.entries, selected: window.selected)
            if index > 0 && part.tabs.isEmpty { continue }
            tabs += part.tabs
            counts.append(part.tabs.count)
            actives.append(part.activeIndex)
        }
        var result = BrowserSession(tabs: tabs, activeIndex: actives.first ?? 0)
        if counts.count > 1 {
            result.windowTabCounts = counts
            result.windowActiveIndexes = actives
        }
        return result
    }

    private static func isNoSuchFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isNoSuchFileError(underlying)
        }
        return false
    }

    private func readDataRetryingTransient(at url: URL) throws -> Data {
        do {
            return try Data(contentsOf: url)
        } catch let error as NSError {
            let isTransientPosix = error.domain == NSPOSIXErrorDomain && (error.code == Int(EINTR) || error.code == Int(EAGAIN))
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            let isUnderlyingTransient = underlying?.domain == NSPOSIXErrorDomain &&
                (underlying?.code == Int(EINTR) || underlying?.code == Int(EAGAIN))
            guard isTransientPosix || isUnderlyingTransient else { throw error }
            return try Data(contentsOf: url)
        }
    }

    /// 제외된 자리(nil)를 빼고 순서를 유지한다. 선택 탭이 제외되면 그 앞의 가장 가까운 탭을 선택한다.
    static func session(_ entries: [BrowserSession.Tab?], selected: Int) -> BrowserSession {
        let kept = entries.compactMap { $0 }
        let keptThroughSelected = entries.prefix(max(0, min(selected, entries.count - 1)) + 1).compactMap { $0 }.count
        return BrowserSession(tabs: kept, activeIndex: max(0, keptThroughSelected - 1))
    }

    /// 웹 탭 하나의 저장 형태. 주소에서 무언가를 덜어냈으면 그 페이지의 제목과 방문 기록도 남기지 않는다.
    static func safeTab(_ raw: String, title: String?, backURLs: [String]? = nil, forwardURLs: [String]? = nil) -> BrowserSession.Tab? {
        guard let safe = safeURL(raw) else { return nil }
        let unchanged = safe == BrowserPreferences.validateWebURL(raw)
        let safeBack = unchanged ? safeHistoryURLs(backURLs, keepLatest: true) : nil
        let safeForward = unchanged ? safeHistoryURLs(forwardURLs, keepLatest: false) : nil
        return BrowserSession.Tab(
            url: safe,
            title: unchanged ? safeTitle(title) : nil,
            backURLs: safeBack,
            forwardURLs: safeForward
        )
    }

    private static func safeHistoryURLs(_ rawList: [String]?, keepLatest: Bool) -> [String]? {
        guard let rawList, !rawList.isEmpty else { return nil }
        let filtered = rawList.compactMap { item -> String? in
            guard let safe = safeURL(item), safe == BrowserPreferences.validateWebURL(item) else { return nil }
            return safe
        }
        guard !filtered.isEmpty else { return nil }
        if filtered.count <= maxHistoryURLsPerDirection { return filtered }
        return keepLatest
            ? Array(filtered.suffix(maxHistoryURLsPerDirection))
            : Array(filtered.prefix(maxHistoryURLsPerDirection))
    }

    private static func safeTitle(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return String(redactPersistedText(raw).prefix(maxTitleLength))
    }

    // MARK: - 저장해도 되는 주소

    /// 비교 전에 이름·경로 조각에서 구분 기호를 없애 `access_key`, `access-key`, `accessKey`를 같게 본다.
    private static func normalized(_ raw: String) -> String {
        (raw.removingPercentEncoding ?? raw).lowercased().filter { $0 != "-" && $0 != "_" && $0 != "." }
    }

    /// 이 매개변수만 지운다.
    private static let sensitiveNames: Set<String> = [
        "code", "auth", "authorization", "pw", "pwd", "key", "state", "nonce", "sid", "jwt", "otp", "pin", "cvc", "cvv",
        "ticket", "samlresponse", "samlrequest", "relaystate", "card", "cardnumber", "cardno"
    ]
    private static let sensitiveNameParts = [
        "token", "password", "passwd", "secret", "session", "credential", "apikey", "accesskey", "privatekey", "authkey"
    ]
    /// 서명된 주소를 알리는 매개변수: 주소 전체를 다시 열지 않는다.
    private static let signedNames: Set<String> = ["sig", "signature", "hmac", "keypairid", "googleaccessid", "hdnts", "hdnea"]
    private static let signedNamePrefixes = ["xamz", "xgoog"]
    /// 인증·재설정·결제 경로 조각(구분 기호·확장자를 없앤 뒤 정확히 일치).
    private static let sensitivePathWords: Set<String> = Set(LoginBrowserModel.adWallAuthPathWords.map(normalized)).union([
        "reset", "resetpassword", "passwordreset", "forgotpassword", "recover", "recovery", "verification", "verifyemail",
        "emailverification", "confirm", "confirmation", "activate", "activation", "invite", "invitation", "magic",
        "magiclink", "token", "session", "oauth2", "authorize", "authenticate", "authentication", "otp", "mfa", "2fa",
        "pay", "payments", "billing", "ordersheet", "orderform"
    ])
    private static let sensitiveHostLabels = LoginBrowserModel.adWallAuthHostLabels.union([
        "oauth", "nid", "pay", "payment", "payments", "checkout", "billing"
    ])

    private static func isSensitiveName(_ raw: String) -> Bool {
        let name = normalized(raw)
        return sensitiveNames.contains(name) || signedNames.contains(name)
            || sensitiveNameParts.contains { name.contains($0) }
    }

    private static func isSensitivePathSegment(_ segment: Substring) -> Bool {
        let decoded = String(segment).removingPercentEncoding ?? String(segment)
        let pieces = decoded.split(separator: ";", omittingEmptySubsequences: false)
        let head = String(pieces.first ?? "")
        let stem = head.split(separator: ".").first.map(String.init) ?? head
        return sensitivePathWords.contains(normalized(stem))
            || (head.hasPrefix("eyJ") && looksLikeSecret(Substring(head)))
            || looksLikeCardNumber(head)
            || pieces.dropFirst().contains { isSensitivePair($0) }
    }

    /// 로그인·재설정·결제 화면, 서명된 주소, 경로에 비밀값이 든 주소.
    private static func isSensitiveRoute(_ parts: URLComponents) -> Bool {
        let labels = (parts.host ?? "").lowercased().split(separator: ".").dropLast(2)
        if labels.contains(where: { sensitiveHostLabels.contains(String($0)) }) { return true }
        if parts.percentEncodedPath.split(separator: "/").contains(where: isSensitivePathSegment) { return true }
        return (parts.queryItems ?? []).contains { item in
            let name = normalized(item.name)
            return signedNames.contains(name) || signedNamePrefixes.contains { name.hasPrefix($0) }
        }
    }

    /// 무작위 토큰·키로 보이는 값(긴 영숫자에 숫자와 대문자가 섞임, 또는 긴 16진수)이나 JWT.
    private static func looksLikeSecret(_ value: Substring) -> Bool {
        if value.hasPrefix("eyJ"), value.count >= 24, value.contains(".") { return true }
        guard value.count >= 16, value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }),
              value.contains(where: \.isNumber) else { return false }
        return (value.count >= 22 && value.contains(where: \.isUppercase)) || (value.count >= 32 && value.allSatisfy(\.isHexDigit))
    }

    /// 결제 카드 번호 형태(공백·하이픈 허용, 13~19자리, Luhn 통과).
    private static func looksLikeCardNumber(_ value: String) -> Bool {
        let compact = value.filter { $0 != " " && $0 != "-" && $0 != "+" }
        guard (13...19).contains(compact.count), compact.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        let sum = compact.reversed().enumerated().reduce(0) { total, item in
            let digit = item.element.wholeNumberValue ?? 0
            return total + (item.offset % 2 == 0 ? digit : (digit * 2 > 9 ? digit * 2 - 9 : digit * 2))
        }
        return sum % 10 == 0
    }

    /// `이름=값` 조각 하나를 지워야 하는지. 값 안에 다시 인코딩된 주소·매개변수(redirect=...token=...)도 본다.
    private static func isSensitivePair(_ pair: Substring) -> Bool {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, isSensitiveName(String(parts[0])) { return true }
        var value = String(parts[parts.count - 1])
        for _ in 0..<2 { value = value.removingPercentEncoding ?? value }
        if looksLikeCardNumber(value) || (value.hasPrefix("eyJ") && looksLikeSecret(Substring(value))) { return true }
        // 돌아갈 주소(redirect=/reset/... 등)가 민감한 경로를 가리키는 경우.
        if value.hasPrefix("/") || value.lowercased().hasPrefix("http"),
           let target = URLComponents(string: value), isSensitiveRoute(target) { return true }
        guard value.contains("=") else { return false }
        return value.split(whereSeparator: { "?&#;".contains($0) }).contains { inner in
            guard let equals = inner.firstIndex(of: "=") else { return false }
            return isSensitiveName(String(inner[..<equals]))
        }
    }

    // MARK: - 라이브위젯에 저장하는 주소

    /// 화면 경로는 지키고 세션·인증 값만 덜어낸다(탭 기록 정책인 `safeURL`은 그대로다).
    /// 경로 자체가 비밀값(JWT·카드 번호·재설정 토큰)이면 nil.
    static func widgetURL(_ raw: String) -> String? {
        guard let valid = BrowserPreferences.validateWebURL(raw), var parts = URLComponents(string: valid),
              let path = widgetPath(parts.percentEncodedPath) else { return nil }
        parts.percentEncodedPath = path
        parts.percentEncodedQuery = parts.percentEncodedQuery.flatMap { widgetQuery($0) }
        parts.percentEncodedFragment = parts.percentEncodedFragment.flatMap { widgetFragment($0) }
        return parts.string.flatMap(BrowserPreferences.validateWebURL)
    }

    private static func widgetPath(_ path: String) -> String? {
        var afterSensitiveWord = false
        var kept: [String] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: false) {
            let pieces = String(segment).replacingOccurrences(of: "%3B", with: ";", options: .caseInsensitive)
                .split(separator: ";", omittingEmptySubsequences: false)
            let head = String(pieces.first ?? "")
            let decoded = head.removingPercentEncoding ?? head
            let secret = looksLikeSecret(Substring(decoded))
            if (secret && (afterSensitiveWord || decoded.hasPrefix("eyJ"))) || looksLikeCardNumber(decoded) { return nil }
            let stem = decoded.split(separator: ".").first.map(String.init) ?? decoded
            if sensitivePathWords.contains(normalized(stem)) { afterSensitiveWord = true }
            // `;이름=값` 매개변수 중 세션·인증 값만 지운다. 지울 것이 없으면 원문 그대로다.
            let safe = pieces.dropFirst().filter { !isSensitivePair($0) }
            kept.append(safe.count == pieces.count - 1 ? String(segment)
                        : ([head] + safe.map(String.init)).joined(separator: ";"))
        }
        return kept.joined(separator: "/")
    }

    private static func widgetQuery(_ query: String) -> String? {
        let kept = query.split(separator: "&", omittingEmptySubsequences: false).filter { pair in
            let name = normalized(String(pair.prefix { $0 != "=" }))
            return !isSensitivePair(pair) && !signedNamePrefixes.contains { name.hasPrefix($0) }
        }
        return kept.isEmpty ? nil : kept.joined(separator: "&")
    }

    private static func widgetFragment(_ fragment: String) -> String? {
        // `#/view/...`처럼 화면 경로인 조각은 경로·질의 규칙으로 정리해 남긴다.
        if fragment.hasPrefix("/") || fragment.hasPrefix("!/") {
            let parts = fragment.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            guard let route = widgetPath(String(parts[0])),
                  !route.split(whereSeparator: { "&;/".contains($0) }).contains(where: { isSensitivePair($0) })
            else { return nil }
            if parts.count == 2, let query = widgetQuery(String(parts[1])) { return route + "?" + query }
            return route
        }
        let pieces = fragment.split(whereSeparator: { "?&;".contains($0) })
        return pieces.contains(where: { isSensitivePair($0) || looksLikeSecret($0) }) ? nil : fragment
    }

    /// http/https 일반 주소만. 계정 정보가 있으면 버린다. 로그인·재설정·결제·서명 주소는 사이트 첫 화면으로 줄이고,
    /// 그 밖의 주소에서는 민감한 매개변수와 조각(fragment)만 지운다. 일반 검색어와 안전한 조각은 그대로 둔다.
    static func safeURL(_ raw: String) -> String? {
        guard let valid = BrowserPreferences.validateWebURL(raw), var parts = URLComponents(string: valid) else { return nil }
        if isSensitiveRoute(parts) {
            parts.percentEncodedPath = "/"
            parts.percentEncodedQuery = nil
            parts.percentEncodedFragment = nil
        }
        if let query = parts.percentEncodedQuery {
            let all = query.split(separator: "&", omittingEmptySubsequences: false)
            let kept = all.filter { !isSensitivePair($0) }
            if kept.count != all.count { parts.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&") }
        }
        if let fragment = parts.percentEncodedFragment {
            let pieces = fragment.split(whereSeparator: { "?&;/".contains($0) })
            // `#/reset/...`처럼 조각이 화면 경로인 사이트도 같은 경로 규칙을 적용한다.
            if pieces.contains(where: { isSensitivePair($0) || looksLikeSecret($0) })
                || (fragment.contains("/") && pieces.contains(where: isSensitivePathSegment)) {
                parts.percentEncodedFragment = nil
            }
        }
        return parts.string.flatMap(BrowserPreferences.validateWebURL)
    }
}
