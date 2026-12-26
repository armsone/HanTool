import Foundation
import AppKit
import WebKit

/// Reads visible content and same-origin article links from a user-requested website
/// using the active browser tab or a non-interactive WKWebView sharing HanTool's WKWebsiteDataStore.
@MainActor
final class HanaSiteReadScriptMessageHandler: NSObject, WKScriptMessageHandlerWithReply {
    struct ArticleItem {
        let title: String
        let url: String
        let date: String
        let text: String

        func dictionaryRepresentation() -> [String: String] {
            [
                "title": title,
                "url": url,
                "date": date,
                "text": text
            ]
        }
    }

    private struct QuestionGrant {
        let normalizedQuestion: String
        let generation: Int
        let expiresAt: Date
    }

    static let handlerName = "maxSiteRead"
    static let maxPayloadLength = 32_000
    static let overallTimeoutSeconds: TimeInterval = 60.0
    static let pageLoadTimeoutSeconds: TimeInterval = 15.0
    static let domPollTimeoutSeconds: TimeInterval = 10.0
    static let authorizationTTLSeconds: TimeInterval = 120.0

    weak var host: HanaPanelHost?
    private var activeSession: HanaSiteReadSession?
    private var activeReplyOnce: ReplyOnce?
    private var activeGrant: QuestionGrant?

    init(host: HanaPanelHost? = nil) {
        self.host = host
        super.init()
    }

    /// Grants a short-lived, one-time read permission bound to the exact user question and document generation.
    func authorizeQuestion(_ question: String, generation: Int) {
        let normalized = Self.normalizeForMatch(question)
        guard !normalized.isEmpty else { return }
        activeGrant = QuestionGrant(
            normalizedQuestion: normalized,
            generation: generation,
            expiresAt: Date().addingTimeInterval(Self.authorizationTTLSeconds)
        )
    }

    func revokeAuthorization() {
        activeGrant = nil
    }

    func cancelPending(reason: String = "요청 중 화면이 이동되어 사이트 읽기를 중단했습니다.") {
        activeGrant = nil
        activeSession?.cancel()
        activeSession = nil
        if let reply = activeReplyOnce {
            activeReplyOnce = nil
            reply.fail(reason)
        }
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        let reply = ReplyOnce(replyHandler)

        guard let host = self.host else {
            reply.fail("하나 대화창 연결을 확인할 수 없습니다.")
            return
        }

        guard message.frameInfo.isMainFrame,
              let senderWebView = message.webView,
              senderWebView === host.webView,
              HanaPanelHost.isTrustedAlfredURL(message.frameInfo.request.url),
              HanaPanelHost.isTrustedAlfredURL(senderWebView.url) else {
            reply.fail("허용된 하나 화면에서만 사이트를 읽을 수 있습니다.")
            return
        }

        guard let body = message.body as? [String: Any],
              let rawQuestion = body["question"] as? String else {
            reply.fail("질문(question) 정보가 필요합니다.")
            return
        }

        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = ((body["target"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let currentTab = (body["currentTab"] as? Bool) == true

        guard !question.isEmpty else {
            reply.fail("질문(question)이 비어 있습니다.")
            return
        }

        guard !target.isEmpty else {
            reply.fail("읽을 대상(target) 정보가 필요합니다.")
            return
        }

        // Verify and consume the short-lived one-time question grant.
        guard let grant = activeGrant else {
            reply.fail("사용자가 직접 보낸 질문에서만 사이트를 읽을 수 있습니다.")
            return
        }
        activeGrant = nil

        let normalizedQuestion = Self.normalizeForMatch(question)
        guard Date() <= grant.expiresAt,
              grant.generation == host.currentNavigationGeneration,
              grant.normalizedQuestion == normalizedQuestion else {
            reply.fail("질문 승인 정보가 만료되었거나 일치하지 않습니다.")
            return
        }

        guard Self.isTargetMentioned(target, inNormalizedQuestion: normalizedQuestion) else {
            reply.fail("질문에 포함되지 않은 대상은 읽을 수 없습니다.")
            return
        }

        guard let appModel = host.appModel else {
            reply.fail("한툴 브라우저 세션에 연결할 수 없습니다.")
            return
        }

        let resolvedTarget: ResolvedSiteTarget
        do {
            resolvedTarget = try Self.resolveTarget(
                target: target,
                currentTab: currentTab,
                appModel: appModel,
                activeWebView: host.activeBrowserWebView,
                bookmarks: host.browserBookmarks
            )
        } catch let err as HanaSiteReadError {
            reply.fail(err.message)
            return
        } catch {
            reply.fail("읽을 사이트 주소를 확인할 수 없습니다. 정확한 주소를 알려 주세요.")
            return
        }

        // Cancel any previous in-flight read without clearing the just-validated request.
        activeSession?.cancel()
        activeSession = nil
        if let prevReply = activeReplyOnce {
            activeReplyOnce = nil
            prevReply.fail("새 사이트 읽기 요청이 시작되어 이전 요청을 중단했습니다.")
        }

        let expectedGen = host.currentNavigationGeneration
        let session = HanaSiteReadSession(
            appModel: appModel,
            hostWebView: senderWebView,
            target: resolvedTarget,
            isOriginStillValid: { [weak self, weak senderWebView] in
                guard let self, let host = self.host, let senderWebView else { return false }
                return host.webView === senderWebView
                    && host.currentNavigationGeneration == expectedGen
                    && HanaPanelHost.isTrustedAlfredURL(senderWebView.url)
            }
        )
        self.activeSession = session
        self.activeReplyOnce = reply

        session.start { [weak self] result in
            guard let self else {
                reply.fail("사이트 읽기 세션이 종료되었습니다.")
                return
            }
            if self.activeSession === session {
                self.activeSession = nil
                self.activeReplyOnce = nil
            }
            switch result {
            case .success(let payload):
                reply.succeed(payload)
            case .failure(let error):
                reply.fail(error.localizedDescription)
            }
        }
    }

    // MARK: - Matching & Target Resolution

    static func normalizeForMatch(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .lowercased()
            .filter { !$0.isWhitespace }
    }

    private static func isTargetMentioned(_ target: String, inNormalizedQuestion normalizedQuestion: String) -> Bool {
        let normTarget = normalizeForMatch(target)
        guard !normTarget.isEmpty else { return false }
        if normalizedQuestion.contains(normTarget) {
            return true
        }
        if let url = parseDirectWebURL(target), let host = url.host?.lowercased() {
            let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            if !bareHost.isEmpty && normalizedQuestion.contains(bareHost) {
                return true
            }
        }
        return false
    }

    private static func resolveTarget(
        target: String,
        currentTab: Bool,
        appModel: AppModel,
        activeWebView: WKWebView?,
        bookmarks: [BookmarkItem]
    ) throws -> ResolvedSiteTarget {
        if currentTab {
            guard let active = activeWebView,
                  let url = active.url,
                  let safeURL = SiteReadURLGuard.validatedWebURL(url) else {
                throw HanaSiteReadError(message: "현재 열려 있는 웹 페이지가 없습니다. 읽을 사이트 주소를 알려 주세요.")
            }
            return ResolvedSiteTarget(url: safeURL, preferredTabWebView: active, readCurrentPageOnly: true, isDirectURL: false)
        }

        if let directURL = parseDirectWebURL(target) {
            guard let safeURL = SiteReadURLGuard.validatedWebURL(directURL) else {
                throw HanaSiteReadError(message: "읽을 수 없는 주소입니다. 일반 http/https 웹 주소를 알려 주세요.")
            }
            let matchingTab = findOpenTab(matching: safeURL, appModel: appModel, activeWebView: activeWebView)
            return ResolvedSiteTarget(url: safeURL, preferredTabWebView: matchingTab, readCurrentPageOnly: false, isDirectURL: true)
        }

        let query = normalizeForMatch(target)
        guard !query.isEmpty else {
            throw HanaSiteReadError(message: "읽을 사이트 이름이나 주소를 알려 주세요.")
        }

        struct Candidate {
            let url: URL
            let key: String
            let tabWebView: WKWebView?
        }

        var orderedTabViews: [WKWebView] = []
        if let active = activeWebView {
            orderedTabViews.append(active)
        }
        for tab in appModel.allBrowserTabs {
            if let wv = tab.webView, !orderedTabViews.contains(where: { $0 === wv }) {
                orderedTabViews.append(wv)
            }
        }

        var exactBookmarkCandidates: [String: Candidate] = [:]
        for item in bookmarks {
            guard let rawURL = URL(string: item.url),
                  let safeURL = SiteReadURLGuard.validatedWebURL(rawURL) else { continue }
            let titleNorm = normalizeForMatch(item.title)
            guard !titleNorm.isEmpty && titleNorm == query else { continue }
            let key = canonicalURLKey(safeURL)
            if exactBookmarkCandidates[key] == nil {
                let existingTab = findOpenTab(matching: safeURL, appModel: appModel, activeWebView: activeWebView)
                exactBookmarkCandidates[key] = Candidate(url: safeURL, key: key, tabWebView: existingTab)
            }
        }

        var exactTabCandidates: [String: Candidate] = [:]
        for wv in orderedTabViews {
            guard let url = wv.url, let safeURL = SiteReadURLGuard.validatedWebURL(url) else { continue }
            let titleNorm = normalizeForMatch(wv.title ?? "")
            guard !titleNorm.isEmpty && titleNorm == query else { continue }
            let key = canonicalURLKey(safeURL)
            if exactTabCandidates[key] == nil {
                exactTabCandidates[key] = Candidate(url: safeURL, key: key, tabWebView: wv)
            }
        }

        if exactBookmarkCandidates.count > 1 {
            throw HanaSiteReadError(message: "'\(target)'와 일치하는 즐겨찾기가 여러 개입니다. 읽을 사이트의 정확한 주소를 알려 주세요.")
        }
        if exactTabCandidates.count > 1 {
            throw HanaSiteReadError(message: "'\(target)'와 일치하는 열린 탭이 여러 개입니다. 읽을 사이트의 정확한 주소를 알려 주세요.")
        }
        if let onlyBookmark = exactBookmarkCandidates.values.first {
            if let onlyTab = exactTabCandidates.values.first {
                let bookmarkHost = onlyBookmark.url.host?.lowercased() ?? ""
                let tabHost = onlyTab.url.host?.lowercased() ?? ""
                if bookmarkHost != tabHost {
                    throw HanaSiteReadError(message: "'\(target)'와 일치하는 즐겨찾기와 열린 탭의 사이트가 서로 다릅니다. 읽을 사이트의 정확한 주소를 알려 주세요.")
                }
            }
            return ResolvedSiteTarget(url: onlyBookmark.url, preferredTabWebView: onlyBookmark.tabWebView, readCurrentPageOnly: false)
        }
        if let onlyTab = exactTabCandidates.values.first {
            return ResolvedSiteTarget(url: onlyTab.url, preferredTabWebView: onlyTab.tabWebView, readCurrentPageOnly: false)
        }

        var tabCandidates: [String: Candidate] = [:]
        for wv in orderedTabViews {
            guard let url = wv.url, let safeURL = SiteReadURLGuard.validatedWebURL(url) else { continue }
            let titleNorm = normalizeForMatch(wv.title ?? "")
            if (!titleNorm.isEmpty && titleNorm.contains(query)) || matchesHost(safeURL.host, query: query) {
                let key = canonicalURLKey(safeURL)
                if tabCandidates[key] == nil {
                    tabCandidates[key] = Candidate(url: safeURL, key: key, tabWebView: wv)
                }
            }
        }

        if tabCandidates.count == 1, let only = tabCandidates.values.first {
            return ResolvedSiteTarget(url: only.url, preferredTabWebView: only.tabWebView, readCurrentPageOnly: false)
        }
        if tabCandidates.count > 1 {
            throw HanaSiteReadError(message: "'\(target)'와 일치하는 열린 탭이 여러 개입니다. 읽을 사이트의 정확한 주소를 알려 주세요.")
        }

        var bookmarkCandidates: [String: Candidate] = [:]
        for item in bookmarks {
            guard let rawURL = URL(string: item.url),
                  let safeURL = SiteReadURLGuard.validatedWebURL(rawURL) else { continue }
            let titleNorm = normalizeForMatch(item.title)
            if (!titleNorm.isEmpty && titleNorm.contains(query)) || matchesHost(safeURL.host, query: query) {
                let key = canonicalURLKey(safeURL)
                if bookmarkCandidates[key] == nil {
                    let existingTab = findOpenTab(matching: safeURL, appModel: appModel, activeWebView: activeWebView)
                    bookmarkCandidates[key] = Candidate(url: safeURL, key: key, tabWebView: existingTab)
                }
            }
        }

        if bookmarkCandidates.count == 1, let only = bookmarkCandidates.values.first {
            return ResolvedSiteTarget(url: only.url, preferredTabWebView: only.tabWebView, readCurrentPageOnly: false)
        }
        if bookmarkCandidates.count > 1 {
            throw HanaSiteReadError(message: "'\(target)'와 일치하는 즐겨찾기가 여러 개입니다. 읽을 사이트의 정확한 주소를 알려 주세요.")
        }

        let queryWords = normalizedWords(target)
        let queryAcronyms = uppercaseAcronymWords(target)
        if queryWords.count >= 3, !queryAcronyms.isEmpty {
            var fallbackCandidates: [String: Candidate] = [:]
            for item in bookmarks {
                guard let rawURL = URL(string: item.url),
                      let safeURL = SiteReadURLGuard.validatedWebURL(rawURL) else { continue }
                let titleWords = normalizedWords(item.title)
                let titleAcronyms = uppercaseAcronymWords(item.title)
                guard !titleAcronyms.isDisjoint(with: queryAcronyms),
                      containsContiguousMultiWordTitle(queryWords: queryWords, titleWords: titleWords) else { continue }
                let key = canonicalURLKey(safeURL)
                if fallbackCandidates[key] == nil {
                    let existingTab = findOpenTab(matching: safeURL, appModel: appModel, activeWebView: activeWebView)
                    fallbackCandidates[key] = Candidate(url: safeURL, key: key, tabWebView: existingTab)
                }
            }

            if fallbackCandidates.count == 1, let only = fallbackCandidates.values.first {
                return ResolvedSiteTarget(url: only.url, preferredTabWebView: only.tabWebView, readCurrentPageOnly: false)
            }
            if fallbackCandidates.count > 1 {
                throw HanaSiteReadError(message: "'\(target)'와 일치하는 즐겨찾기가 여러 개입니다. 읽을 사이트의 정확한 주소를 알려 주세요.")
            }
        }

        throw HanaSiteReadError(message: "'\(target)'에 해당하는 열린 탭이나 즐겨찾기를 찾지 못했습니다. 읽을 사이트 주소를 알려 주세요.")
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.precomposedStringWithCanonicalMapping
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .filter { !$0.isEmpty }
    }

    private static func uppercaseAcronymWords(_ text: String) -> Set<String> {
        let words = text.precomposedStringWithCanonicalMapping
            .split(whereSeparator: { $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: .punctuationCharacters) }
            .filter { word in
                word.count >= 2
                    && word.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
                    && word.filter { $0.isASCII && $0.isUppercase }.count >= 2
            }
        return Set(words)
    }

    private static func containsContiguousMultiWordTitle(queryWords: [String], titleWords: [String]) -> Bool {
        guard titleWords.count >= 2, queryWords.count > titleWords.count else { return false }
        let lastStart = queryWords.count - titleWords.count
        for start in 0...lastStart {
            if Array(queryWords[start..<(start + titleWords.count)]) == titleWords {
                return true
            }
        }
        return false
    }

    private static func matchesHost(_ host: String?, query: String) -> Bool {
        let hostNorm = normalizeForMatch(host ?? "")
        guard !hostNorm.isEmpty, !query.isEmpty else { return false }
        if hostNorm == query {
            return true
        }
        let bareHost = hostNorm.hasPrefix("www.") ? String(hostNorm.dropFirst(4)) : hostNorm
        return !bareHost.isEmpty && bareHost == query
    }

    private static func parseDirectWebURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = url.host, !host.isEmpty {
            return url
        }
        if !trimmed.contains("://"),
           trimmed.contains("."),
           let url = URL(string: "https://" + trimmed),
           let host = url.host,
           host.contains("."),
           !host.hasPrefix("."),
           !host.hasSuffix(".") {
            return url
        }
        return nil
    }

    private static func findOpenTab(matching url: URL, appModel: AppModel, activeWebView: WKWebView?) -> WKWebView? {
        let targetKey = canonicalURLKey(url)
        if let active = activeWebView, let activeURL = active.url, canonicalURLKey(activeURL) == targetKey {
            return active
        }
        for tab in appModel.allBrowserTabs {
            if let wv = tab.webView, let tabURL = wv.url, canonicalURLKey(tabURL) == targetKey {
                return wv
            }
        }
        return nil
    }

    private static func canonicalURLKey(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString.lowercased()
        }
        comps.fragment = nil
        let scheme = (comps.scheme ?? "").lowercased()
        let host = (comps.host ?? "").lowercased()
        let port = comps.port.map { ":\($0)" } ?? ""
        let path = comps.path.isEmpty ? "/" : comps.path
        let query = comps.query.map { "?\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)\(path)\(query)"
    }

    private final class ReplyOnce {
        private var handler: ((Any?, String?) -> Void)?

        init(_ handler: @escaping (Any?, String?) -> Void) {
            self.handler = handler
        }

        func succeed(_ value: Any) {
            guard let h = handler else { return }
            handler = nil
            h(value, nil)
        }

        func fail(_ message: String) {
            guard let h = handler else { return }
            handler = nil
            h(nil, message)
        }
    }
}

private struct HanaSiteReadError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private struct ResolvedSiteTarget {
    let url: URL
    let preferredTabWebView: WKWebView?
    let readCurrentPageOnly: Bool
    let isDirectURL: Bool

    init(
        url: URL,
        preferredTabWebView: WKWebView?,
        readCurrentPageOnly: Bool,
        isDirectURL: Bool = false
    ) {
        self.url = url
        self.preferredTabWebView = preferredTabWebView
        self.readCurrentPageOnly = readCurrentPageOnly
        self.isDirectURL = isDirectURL
    }
}

private struct SiteOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int?

    init?(url: URL) {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host?.lowercased(),
              !host.isEmpty,
              comps.user == nil,
              comps.password == nil else {
            return nil
        }
        self.scheme = scheme
        self.host = host
        let defaultPort = (scheme == "https") ? 443 : 80
        self.port = (comps.port == defaultPort) ? nil : comps.port
    }
}

private enum SiteReadURLGuard {
    static let sensitiveQueryKeys: Set<String> = [
        "token", "access_token", "id_token", "refresh_token",
        "auth", "authorization", "key", "api_key", "apikey",
        "secret", "password", "passwd", "pwd", "session",
        "sessionid", "sid", "sig", "signature", "credential",
        "bearer", "cookie", "jwt", "csrf", "xsrf",
        "otp", "passcode", "private_key", "access_key", "client_secret"
    ]

    static let sensitiveQuerySubstrings: [String] = [
        "token", "secret", "password", "passwd", "apikey", "api_key",
        "session", "cookie", "jwt", "csrf", "xsrf", "credential",
        "bearer", "signature", "auth"
    ]

    static let dangerousActionTokens: Set<String> = [
        "del", "delete", "remove", "rm", "destroy", "drop", "purge", "revoke",
        "ban", "kick", "block", "unblock", "report", "flag",
        "approve", "approval", "reject", "deny", "confirm", "accept", "decline",
        "verify", "activate", "deactivate", "enable", "disable", "toggle",
        "publish", "unpublish", "archive", "restore", "reset",
        "cancel", "abort", "void", "refund", "charge", "pay", "payment",
        "checkout", "purchase", "order", "buy", "cart", "billing", "invoice",
        "subscribe", "unsubscribe", "upgrade", "downgrade",
        "logout", "signout", "login", "signin", "signup", "register",
        "oauth", "sso", "auth", "withdraw", "leave", "quit",
        "write", "edit", "modify", "update", "create", "new", "add", "insert",
        "save", "submit", "send", "reply", "comment", "like", "unlike",
        "vote", "upvote", "downvote", "bookmark", "favorite", "follow", "unfollow",
        "join", "invite", "share", "export", "import", "upload", "download", "attach",
        "admin", "manage", "manager", "management", "console", "dashboard",
        "setting", "settings", "config", "preference", "preferences",
        "account", "profile", "password", "passwd", "security",
        "permission", "permissions", "role", "roles", "member", "members", "audit"
    ]

    static let readOnlySectionNouns: Set<String> = [
        "order", "billing", "invoice",
        "admin", "manage", "manager", "management", "console", "dashboard",
        "setting", "settings", "config", "preference", "preferences",
        "account", "profile", "security",
        "permission", "permissions", "role", "roles", "member", "members", "audit"
    ]

    static let stateChangingActionTokens: Set<String> = dangerousActionTokens.subtracting(readOnlySectionNouns)

    static let dangerousKoreanKeywords: [String] = [
        "로그아웃", "회원탈퇴", "탈퇴", "삭제", "승인", "거절", "반려", "취소",
        "결제", "주문", "환불", "구매", "장바구니", "관리", "관리자", "설정",
        "권한", "비밀번호", "글쓰기", "수정", "등록", "작성", "제출",
        "다운로드", "업로드", "신고", "차단", "로그인", "회원가입"
    ]

    static let readOnlyKoreanSectionNouns: Set<String> = [
        "주문", "관리", "관리자", "설정", "권한"
    ]

    static let stateChangingKoreanKeywords: [String] = dangerousKoreanKeywords.filter { !readOnlyKoreanSectionNouns.contains($0) }

    static let actionQueryKeys: Set<String> = [
        "action", "act", "cmd", "command", "do", "mode",
        "op", "operation", "method", "_method", "task"
    ]

    static let readOnlyActionValues: Set<String> = [
        "view", "read", "show", "detail", "details", "list", "get",
        "article", "post", "doc", "content"
    ]

    static let nonArticleFileExtensions: Set<String> = [
        "pdf", "zip", "rar", "7z", "tar", "gz", "tgz", "dmg", "pkg", "exe", "msi",
        "apk", "ipa", "png", "jpg", "jpeg", "gif", "webp", "svg", "ico",
        "mp4", "mov", "avi", "mkv", "mp3", "wav",
        "doc", "docx", "xls", "xlsx", "ppt", "pptx", "hwp", "csv", "json", "xml", "rss", "atom"
    ]

    static let articlePathSegments: Set<String> = [
        "article", "articles", "post", "posts", "board", "boards",
        "doc", "docs", "document", "documents",
        "entry", "entries", "notice", "notices",
        "news", "story", "stories", "blog", "thread", "threads",
        "topic", "topics", "wiki",
        "content", "contents", "bbs", "forum", "forums", "p"
    ]

    static let allowedReadOnlyQueryKeys: Set<String> = [
        "page", "p", "pg", "page_no", "pageno",
        "sort", "order_by", "orderby", "dir",
        "lang", "locale", "hl",
        "view", "mode", "tab", "section", "category", "cat",
        "display", "format", "limit", "per_page", "size", "offset"
    ]

    static let dangerousCompoundSubstrings: [String] = [
        "delete", "remove", "destroy", "purge", "revoke",
        "unblock", "block", "report", "approve", "approval", "reject", "confirm", "decline",
        "verify", "activate", "deactivate", "enable", "disable", "toggle",
        "publish", "unpublish", "archive", "restore", "reset",
        "cancel", "abort", "refund", "charge", "payment",
        "checkout", "purchase", "order", "cart", "billing", "invoice",
        "subscribe", "unsubscribe", "upgrade", "downgrade",
        "logout", "signout", "login", "signin", "signup", "register",
        "oauth", "withdraw", "leave", "quit",
        "write", "edit", "modify", "update", "create", "insert",
        "save", "submit", "send", "reply", "comment", "unlike",
        "upvote", "downvote", "bookmark", "favorite", "follow", "unfollow",
        "invite", "export", "import", "upload", "download", "attach",
        "admin", "manage", "console", "dashboard",
        "setting", "config", "preference",
        "account", "profile", "password", "passwd", "security",
        "permission", "member", "audit", "drop", "kick"
    ]

    static let stateChangingCompoundSubstrings: [String] = dangerousCompoundSubstrings.filter { !readOnlySectionNouns.contains($0) }

    static let dangerousShortPrefixes: [String] = [
        "del", "rm", "add", "new", "ban", "pay", "buy", "like", "vote", "join", "flag", "deny", "void", "auth"
    ]

    static func validatedWebURL(_ url: URL) -> URL? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host?.lowercased(),
              !host.isEmpty,
              comps.user == nil,
              comps.password == nil else {
            return nil
        }
        if hasSensitiveQuery(comps) {
            return nil
        }
        return comps.url
    }

    static func isSameOrigin(_ url: URL, origin: SiteOrigin) -> Bool {
        guard let candidateOrigin = SiteOrigin(url: url) else { return false }
        return candidateOrigin == origin
    }

    static func isSafeUserStartURL(_ url: URL) -> Bool {
        isSafeNavigationURL(url, allowReadOnlySectionNouns: true)
    }

    static func isSafeNavigationURL(_ url: URL) -> Bool {
        isSafeNavigationURL(url, allowReadOnlySectionNouns: false)
    }

    private static func isSafeNavigationURL(_ url: URL, allowReadOnlySectionNouns: Bool) -> Bool {
        guard let safeURL = validatedWebURL(url),
              let comps = URLComponents(url: safeURL, resolvingAgainstBaseURL: false) else {
            return false
        }

        let segments = normalizedPathSegments(from: comps.percentEncodedPath)
        if let lastSegment = segments.last,
           let dotIndex = lastSegment.lastIndex(of: ".") {
            let ext = String(lastSegment[lastSegment.index(after: dotIndex)...])
            if nonArticleFileExtensions.contains(ext) {
                return false
            }
        }

        let isBlockedText: (String) -> Bool = allowReadOnlySectionNouns
            ? containsStateChangingActionText
            : containsDangerousText

        let decodedPath = segments.joined(separator: "/")
        if isBlockedText(decodedPath) {
            return false
        }

        if let queryItems = comps.percentEncodedQueryItems {
            for item in queryItems {
                let decodedName = decodeQueryComponent(item.name).lowercased()
                let decodedValue = decodeQueryComponent(item.value ?? "").lowercased()
                if isSensitiveQueryKey(decodedName) {
                    return false
                }
                if isBlockedText(decodedName) || isBlockedText(decodedValue) {
                    return false
                }
                if actionQueryKeys.contains(decodedName) && !decodedValue.isEmpty {
                    if !readOnlyActionValues.contains(decodedValue) {
                        return false
                    }
                }
            }
        } else if let rawQuery = comps.percentEncodedQuery, !rawQuery.isEmpty {
            let decodedQuery = decodeQueryComponent(rawQuery).lowercased()
            if isBlockedText(decodedQuery) {
                return false
            }
        }

        return true
    }

    static func sanitizedAutoVisitArticleURL(_ url: URL, origin: SiteOrigin, linkText: String) -> URL? {
        guard let safeURL = validatedWebURL(url),
              isSameOrigin(safeURL, origin: origin),
              isSafeNavigationURL(safeURL) else {
            return nil
        }
        let trimmedText = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty, !containsDangerousText(trimmedText) else {
            return nil
        }
        guard isConfirmedArticlePermalink(safeURL) else {
            return nil
        }
        guard var comps = URLComponents(url: safeURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        comps.user = nil
        comps.password = nil
        comps.query = nil
        comps.fragment = nil
        guard let strippedURL = comps.url,
              isSameOrigin(strippedURL, origin: origin),
              isSafeNavigationURL(strippedURL),
              isConfirmedArticlePermalink(strippedURL) else {
            return nil
        }
        return strippedURL
    }

    static func isSafeAutoVisitURL(_ url: URL, origin: SiteOrigin) -> Bool {
        guard let safeURL = validatedWebURL(url),
              isSameOrigin(safeURL, origin: origin),
              isSafeNavigationURL(safeURL),
              isConfirmedArticlePermalink(safeURL),
              let comps = URLComponents(url: safeURL, resolvingAgainstBaseURL: false) else {
            return false
        }
        return hasOnlyAllowedReadOnlyQuery(comps)
    }

    static func isSameArticleURL(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsOrigin = SiteOrigin(url: lhs),
              let rhsOrigin = SiteOrigin(url: rhs),
              lhsOrigin == rhsOrigin,
              let lhsComps = URLComponents(url: lhs, resolvingAgainstBaseURL: false),
              let rhsComps = URLComponents(url: rhs, resolvingAgainstBaseURL: false) else {
            return false
        }
        return rawPathSegments(from: lhsComps.percentEncodedPath) == rawPathSegments(from: rhsComps.percentEncodedPath)
    }

    static func sanitizedURLString(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return ""
        }
        comps.user = nil
        comps.password = nil
        comps.fragment = nil
        if let items = comps.queryItems {
            let filtered = items.filter { !isSensitiveQueryKey($0.name) }
            comps.queryItems = filtered.isEmpty ? nil : filtered
        }
        return comps.url?.absoluteString ?? ""
    }

    static func isConfirmedArticlePermalink(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        let rawSegments = rawPathSegments(from: comps.percentEncodedPath)
        guard rawSegments.count >= 2 else {
            return false
        }
        for seg in rawSegments {
            if containsDangerousText(seg) {
                return false
            }
        }
        let container = rawSegments[rawSegments.count - 2].lowercased()
        let last = rawSegments[rawSegments.count - 1]
        guard articlePathSegments.contains(container) else {
            return false
        }
        return isNumericID(last) || isUUID(last)
    }

    static func hasTrailingNumericArticleID(_ url: URL) -> Bool {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        let rawSegments = rawPathSegments(from: comps.percentEncodedPath)
        guard let last = rawSegments.last else {
            return false
        }
        return isNumericID(last)
    }

    private static func hasOnlyAllowedReadOnlyQuery(_ comps: URLComponents) -> Bool {
        if let queryItems = comps.percentEncodedQueryItems {
            for item in queryItems {
                let name = decodeQueryComponent(item.name).lowercased()
                let value = decodeQueryComponent(item.value ?? "").lowercased()
                guard allowedReadOnlyQueryKeys.contains(name) else {
                    return false
                }
                if actionQueryKeys.contains(name), !value.isEmpty, !readOnlyActionValues.contains(value) {
                    return false
                }
            }
            return true
        }
        if let rawQuery = comps.percentEncodedQuery, !rawQuery.isEmpty {
            return false
        }
        return true
    }

    private static func isNumericID(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 20 && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isUUID(_ text: String) -> Bool {
        let chars = Array(text)
        guard chars.count == 36 else { return false }
        for (idx, ch) in chars.enumerated() {
            if idx == 8 || idx == 13 || idx == 18 || idx == 23 {
                if ch != "-" { return false }
            } else {
                guard ch.isASCII && ch.isHexDigit else { return false }
            }
        }
        return true
    }

    private static func decodePercentRepeatedly(_ raw: String) -> String {
        var current = raw
        for _ in 0..<3 {
            guard let next = current.removingPercentEncoding, next != current else { break }
            current = next
        }
        return current
    }

    private static func decodeQueryComponent(_ raw: String) -> String {
        decodePercentRepeatedly(raw.replacingOccurrences(of: "+", with: " "))
    }

    private static func rawPathSegments(from percentEncodedPath: String) -> [String] {
        let decoded = decodePercentRepeatedly(percentEncodedPath)
        var resolved: [String] = []
        for rawSeg in decoded.split(separator: "/") {
            let seg = String(rawSeg)
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            resolved.append(seg)
        }
        return resolved
    }

    private static func normalizedPathSegments(from percentEncodedPath: String) -> [String] {
        rawPathSegments(from: percentEncodedPath).map { $0.lowercased() }
    }

    private static func tokenize(_ text: String) -> [String] {
        let precomposed = text.precomposedStringWithCanonicalMapping
        let chars = Array(precomposed)
        var tokens: [String] = []
        var current = ""
        for (i, ch) in chars.enumerated() {
            if ch.isLetter || ch.isNumber {
                if !current.isEmpty, ch.isUppercase {
                    let prev = chars[i - 1]
                    let nextIsLower = (i + 1 < chars.count) && chars[i + 1].isLowercase
                    if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                        tokens.append(current.lowercased())
                        current = ""
                    }
                }
                current.append(ch)
            } else if !current.isEmpty {
                tokens.append(current.lowercased())
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current.lowercased())
        }
        return tokens
    }

    private static func containsDangerousText(_ text: String) -> Bool {
        containsBlockedText(
            text,
            koreanKeywords: dangerousKoreanKeywords,
            actionTokens: dangerousActionTokens,
            compoundSubstrings: dangerousCompoundSubstrings
        )
    }

    private static func containsStateChangingActionText(_ text: String) -> Bool {
        containsBlockedText(
            text,
            koreanKeywords: stateChangingKoreanKeywords,
            actionTokens: stateChangingActionTokens,
            compoundSubstrings: stateChangingCompoundSubstrings
        )
    }

    private static func containsBlockedText(
        _ text: String,
        koreanKeywords: [String],
        actionTokens: Set<String>,
        compoundSubstrings: [String]
    ) -> Bool {
        let lower = text.precomposedStringWithCanonicalMapping.lowercased()
        for kw in koreanKeywords {
            if lower.contains(kw) {
                return true
            }
        }
        for token in tokenize(text) {
            if actionTokens.contains(token) {
                return true
            }
            if !articlePathSegments.contains(token) {
                for stem in compoundSubstrings {
                    if token.contains(stem) {
                        return true
                    }
                }
                for prefix in dangerousShortPrefixes {
                    if token.hasPrefix(prefix), token.count > prefix.count {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isSensitiveQueryKey(_ rawKey: String) -> Bool {
        let decoded = decodeQueryComponent(rawKey)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !decoded.isEmpty else { return false }
        if sensitiveQueryKeys.contains(decoded) {
            return true
        }
        for marker in sensitiveQuerySubstrings {
            if decoded.contains(marker) {
                return true
            }
        }
        return false
    }

    private static func hasSensitiveQuery(_ comps: URLComponents) -> Bool {
        if let items = comps.percentEncodedQueryItems,
           items.contains(where: { isSensitiveQueryKey($0.name) }) {
            return true
        }
        if let fragment = comps.percentEncodedFragment, !fragment.isEmpty {
            let decodedFragment = decodeQueryComponent(fragment)
            let keys = decodedFragment
                .split(whereSeparator: { $0 == "&" || $0 == ";" })
                .compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) }
            if keys.contains(where: { isSensitiveQueryKey($0) }) {
                return true
            }
        }
        return false
    }
}

private struct DiscoveredLink {
    let url: URL
    let title: String
    let date: String
}

private struct ExtractedPageSnapshot {
    let resolvedURL: URL
    let title: String
    let date: String
    let text: String
    let links: [DiscoveredLink]
    let hadUnconfirmedLinks: Bool
    let requiresLogin: Bool
    let hasExplicitBody: Bool
}

private final class NonInteractiveSiteReaderWebView: WKWebView {
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func becomeFirstResponder() -> Bool { false }
}

/// Manages a single read session using either an existing tab or a hidden-behind-content WKWebView.
@MainActor
private final class HanaSiteReadSession: NSObject, WKNavigationDelegate {
    private weak var appModel: AppModel?
    private weak var hostWebView: WKWebView?
    private let target: ResolvedSiteTarget
    private let targetOrigin: SiteOrigin
    private let isOriginStillValid: () -> Bool

    private var resolvedStore: WKWebsiteDataStore?
    private var resolvedRoute: BrowsingRoute?
    private var readerWebView: WKWebView?
    private var task: Task<Void, Never>?
    private var isCancelled = false
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var navigationTimeoutWorkItem: DispatchWorkItem?
    private var expectedMainFrameURL: URL?
    private var isAutoVisitingArticle = false

    init(
        appModel: AppModel,
        hostWebView: WKWebView,
        target: ResolvedSiteTarget,
        isOriginStillValid: @escaping () -> Bool
    ) {
        self.appModel = appModel
        self.hostWebView = hostWebView
        self.target = target
        self.targetOrigin = SiteOrigin(url: target.url) ?? SiteOrigin(url: URL(string: "https://invalid.local")!)!
        self.isOriginStillValid = isOriginStillValid
        super.init()
    }

    func start(completion: @escaping (Result<[String: Any], Error>) -> Void) {
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await self.runWithOverallTimeout()
            self.cleanup()
            completion(result)
        }
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        task?.cancel()
        task = nil
        resumeNavigation(throwing: HanaSiteReadError(message: "요청 중 화면이 이동되어 사이트 읽기를 중단했습니다."))
        cleanup()
    }

    private func cleanup() {
        navigationTimeoutWorkItem?.cancel()
        navigationTimeoutWorkItem = nil
        resumeNavigation(throwing: CancellationError())
        if let wv = readerWebView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.removeFromSuperview()
        }
        readerWebView = nil
    }

    private func resolveDataStore(for url: URL, deadline: Date) async throws -> WKWebsiteDataStore {
        guard let appModel else {
            throw HanaSiteReadError(message: "한툴 브라우저 세션에 연결할 수 없습니다.")
        }
        let session = appModel.session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.whenClearFinished { continuation.resume() }
        }
        try ensureValid()
        let route = appModel.route(forHost: url.host)
        let manager: ConnectionManager? = route == .assist ? appModel.prepareAssistRoute() : nil
        if let manager {
            let assistDeadline = min(deadline, Date().addingTimeInterval(8))
            while !manager.isReady, manager.isStarting, Date() < assistDeadline {
                try ensureValid()
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        try ensureValid()
        let proxy = manager?.webProxyConfiguration()
        if route == .assist && proxy == nil {
            throw HanaSiteReadError(message: "HTTPS 연결 도움이 준비되지 않아 사이트를 불러오지 못했습니다.")
        }
        guard !session.isClearing else {
            throw HanaSiteReadError(message: "브라우저 세션을 정리하는 중입니다. 끝난 뒤 다시 시도해 주세요.")
        }
        let mode: Int? = manager?.generation
        let mismatch = "연결 방식이 바뀌었습니다. 한툴 브라우저에서 해당 사이트를 한 번 연 뒤 다시 시도해 주세요."
        let store: WKWebsiteDataStore
        if appModel.isPrimaryRoute(route) {
            if session.hasPrimaryStore && session.proxyGeneration != mode {
                throw HanaSiteReadError(message: mismatch)
            }
            store = session.ensureStore(proxy: proxy, generation: mode)
        } else {
            if session.alternateStore != nil && session.alternateProxyGeneration != mode {
                throw HanaSiteReadError(message: mismatch)
            }
            store = session.ensureAlternateStore(proxy: proxy, generation: mode)
        }
        self.resolvedStore = store
        self.resolvedRoute = route
        return store
    }

    private func ensureReaderWebViewPrepared(with store: WKWebsiteDataStore) throws {
        if readerWebView != nil { return }
        guard let hostWebView,
              let contentView = hostWebView.window?.contentView else {
            throw HanaSiteReadError(message: "하나 창을 확인할 수 없어 사이트를 읽지 못했습니다.")
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.inactiveSchedulingPolicy = WKPreferences.InactiveSchedulingPolicy.none

        let bounds = contentView.bounds
        let frame = (bounds.width > 0 && bounds.height > 0)
            ? bounds
            : NSRect(x: 0, y: 0, width: 1024, height: 768)
        let wv = NonInteractiveSiteReaderWebView(frame: frame, configuration: config)
        wv.customUserAgent = SessionManager.userAgent
        wv.navigationDelegate = self
        wv.isHidden = false
        wv.alphaValue = 1.0
        wv.autoresizingMask = [.width, .height]

        if let firstSubview = contentView.subviews.first {
            contentView.addSubview(wv, positioned: .below, relativeTo: firstSubview)
        } else {
            contentView.addSubview(wv)
        }

        self.readerWebView = wv
    }

    private func ensureValid() throws {
        if isCancelled || Task.isCancelled {
            throw HanaSiteReadError(message: "요청 중 화면이 이동되어 사이트 읽기를 중단했습니다.")
        }
        guard isOriginStillValid() else {
            throw HanaSiteReadError(message: "요청 중 화면이 이동되어 사이트 읽기를 중단했습니다.")
        }
        if let resolvedStore, let resolvedRoute {
            guard let appModel,
                  !appModel.session.isClearing,
                  appModel.route(forHost: target.url.host) == resolvedRoute else {
                throw HanaSiteReadError(message: "브라우저 세션이 변경되어 사이트 읽기를 중단했습니다.")
            }
            let manager = appModel.connectionManager(for: resolvedRoute)
            let primary = appModel.isPrimaryRoute(resolvedRoute)
            let currentStore = primary ? appModel.session.dataStore : appModel.session.alternateStore
            let currentGeneration = primary ? appModel.session.proxyGeneration : appModel.session.alternateProxyGeneration
            guard currentStore === resolvedStore && currentGeneration == manager?.generation else {
                throw HanaSiteReadError(message: "브라우저 세션이 변경되어 사이트 읽기를 중단했습니다.")
            }
        }
    }

    private func runWithOverallTimeout() async -> Result<[String: Any], Error> {
        let deadline = Date().addingTimeInterval(HanaSiteReadScriptMessageHandler.overallTimeoutSeconds)
        do {
            try ensureValid()
            let store = try await resolveDataStore(for: target.url, deadline: deadline)
            try ensureValid()

            let entrySnapshot = try await readPage(
                url: target.url,
                preferredTab: target.preferredTabWebView,
                store: store,
                isAutoVisit: false,
                deadline: deadline
            )
            try ensureValid()

            if entrySnapshot.requiresLogin && entrySnapshot.text.isEmpty && entrySnapshot.links.isEmpty {
                throw HanaSiteReadError(message: "로그인이 필요한 페이지입니다. 한툴 브라우저에서 로그인한 뒤 다시 시도해 주세요.")
            }

            var collected: [HanaSiteReadScriptMessageHandler.ArticleItem] = []
            var partial = false

            let isSingleArticlePage = target.readCurrentPageOnly
                || SiteReadURLGuard.isConfirmedArticlePermalink(target.url)
                || (target.isDirectURL && SiteReadURLGuard.isConfirmedArticlePermalink(entrySnapshot.resolvedURL))
                || (target.isDirectURL
                    && SiteReadURLGuard.hasTrailingNumericArticleID(target.url)
                    && entrySnapshot.hasExplicitBody
                    && !entrySnapshot.text.isEmpty)

            // Only auto-visit confirmed same-origin article permalink candidates within the time and payload budgets.
            // When links are absent or unconfirmed, stay on the current visible body/list and mark partial if unclear links existed.
            if !isSingleArticlePage && entrySnapshot.links.count >= 2 {
                let totalLinks = entrySnapshot.links.count
                for (index, link) in entrySnapshot.links.enumerated() {
                    try ensureValid()
                    if Date() >= deadline {
                        partial = true
                        break
                    }
                    do {
                        let detail = try await readPage(
                            url: link.url,
                            preferredTab: matchingExistingTab(for: link.url, store: store),
                            store: store,
                            isAutoVisit: true,
                            deadline: deadline
                        )
                        try ensureValid()
                        if detail.requiresLogin && detail.text.isEmpty {
                            partial = true
                            continue
                        }
                        let title = detail.title.isEmpty ? (link.title.isEmpty ? "제목 없음" : link.title) : detail.title
                        let date = detail.date.isEmpty ? link.date : detail.date
                        let text = detail.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else {
                            partial = true
                            continue
                        }
                        let safeURLString = SiteReadURLGuard.sanitizedURLString(link.url)
                        collected.append(HanaSiteReadScriptMessageHandler.ArticleItem(
                            title: title,
                            url: safeURLString,
                            date: date,
                            text: text
                        ))
                        if Self.estimatedPayloadLength(articles: collected, partial: partial) >= HanaSiteReadScriptMessageHandler.maxPayloadLength {
                            if index + 1 < totalLinks {
                                partial = true
                            }
                            break
                        }
                    } catch let err as HanaSiteReadError {
                        if err.message.contains("화면이 이동") || err.message.contains("세션") {
                            throw err
                        }
                        partial = true
                    } catch {
                        if isCancelled || Task.isCancelled {
                            throw HanaSiteReadError(message: "요청 중 화면이 이동되어 사이트 읽기를 중단했습니다.")
                        }
                        partial = true
                    }
                }
            } else if !isSingleArticlePage && entrySnapshot.hadUnconfirmedLinks {
                partial = true
            }

            // Fallback to the entry page's own visible content when no sub-articles were collected.
            if collected.isEmpty && !entrySnapshot.text.isEmpty {
                let entryURLString = SiteReadURLGuard.sanitizedURLString(entrySnapshot.resolvedURL)
                let safeURLString = entryURLString.isEmpty
                    ? SiteReadURLGuard.sanitizedURLString(target.url)
                    : entryURLString
                collected.append(HanaSiteReadScriptMessageHandler.ArticleItem(
                    title: entrySnapshot.title.isEmpty ? (target.url.host ?? "웹 페이지") : entrySnapshot.title,
                    url: safeURLString,
                    date: entrySnapshot.date,
                    text: entrySnapshot.text
                ))
            }

            if collected.isEmpty {
                throw HanaSiteReadError(message: "페이지에서 읽을 수 있는 본문을 찾지 못했습니다.")
            }

            let trimmed = Self.fitPayloadBudget(
                articles: collected,
                initialPartial: partial,
                maxLength: HanaSiteReadScriptMessageHandler.maxPayloadLength
            )
            return .success([
                "articles": trimmed.articles.map { $0.dictionaryRepresentation() },
                "partial": trimmed.partial
            ])
        } catch {
            if let siteError = error as? HanaSiteReadError {
                return .failure(siteError)
            }
            return .failure(HanaSiteReadError(message: "사이트를 읽는 중 오류가 발생했습니다."))
        }
    }

    private func matchingExistingTab(for url: URL, store: WKWebsiteDataStore) -> WKWebView? {
        guard let appModel else { return nil }
        for tab in appModel.allBrowserTabs {
            guard let wv = tab.webView,
                  wv !== readerWebView,
                  wv.configuration.websiteDataStore === store,
                  let tabURL = wv.url,
                  SiteReadURLGuard.sanitizedURLString(tabURL) == SiteReadURLGuard.sanitizedURLString(url) else {
                continue
            }
            return wv
        }
        return nil
    }

    private static let shortenedRequiredStablePolls = 2
    private static let defaultStabilitySeconds: TimeInterval = 2.5

    private struct SnapshotStabilitySignature: Equatable {
        let title: String
        let text: String
        let linkURLs: [String]
        let requiresLogin: Bool
        let hasExplicitBody: Bool

        init(_ snapshot: ExtractedPageSnapshot, includeLinks: Bool) {
            self.title = snapshot.title
            self.text = snapshot.text
            self.linkURLs = includeLinks ? snapshot.links.map(\.url.absoluteString) : []
            self.requiresLogin = snapshot.requiresLogin
            self.hasExplicitBody = snapshot.hasExplicitBody
        }
    }

    private func readPage(
        url: URL,
        preferredTab: WKWebView?,
        store: WKWebsiteDataStore,
        isAutoVisit: Bool,
        deadline: Date
    ) async throws -> ExtractedPageSnapshot {
        if let tabWebView = preferredTab,
           tabWebView !== readerWebView,
           tabWebView.configuration.websiteDataStore === store,
           let tabURL = tabWebView.url,
           SiteReadURLGuard.isSameOrigin(tabURL, origin: targetOrigin),
           (!isAutoVisit || (SiteReadURLGuard.isSafeAutoVisitURL(tabURL, origin: targetOrigin) && SiteReadURLGuard.isSameArticleURL(tabURL, url))) {
            if let existing = try await pollSnapshot(
                on: tabWebView,
                expectedURL: url,
                isAutoVisit: isAutoVisit,
                timeout: tabWebView.isLoading ? 4.0 : 1.0,
                waitForStability: false,
                deadline: deadline
            ) {
                return existing
            }
        }

        try ensureReaderWebViewPrepared(with: store)
        try ensureValid()
        try await loadURL(url, isAutoVisit: isAutoVisit, deadline: deadline)
        try ensureValid()

        guard let wv = readerWebView else {
            throw HanaSiteReadError(message: "사이트 읽기 웹뷰가 종료되었습니다.")
        }
        if let snapshot = try await pollSnapshot(
            on: wv,
            expectedURL: url,
            isAutoVisit: isAutoVisit,
            timeout: HanaSiteReadScriptMessageHandler.domPollTimeoutSeconds,
            waitForStability: true,
            deadline: deadline
        ) {
            return snapshot
        }
        throw HanaSiteReadError(message: "페이지 본문을 불러오는 시간이 초과되었습니다.")
    }

    private func isSnapshotURLValid(_ currentURL: URL?, expectedURL: URL, isAutoVisit: Bool) -> Bool {
        guard let currentURL else { return false }
        if isAutoVisit {
            return SiteReadURLGuard.isSafeAutoVisitURL(currentURL, origin: targetOrigin)
                && SiteReadURLGuard.isSameArticleURL(currentURL, expectedURL)
        }
        return SiteReadURLGuard.isSameOrigin(currentURL, origin: targetOrigin)
    }

    private func pollSnapshot(
        on webView: WKWebView,
        expectedURL: URL,
        isAutoVisit: Bool,
        timeout: TimeInterval,
        waitForStability: Bool,
        deadline: Date
    ) async throws -> ExtractedPageSnapshot? {
        let pollDeadline = min(deadline, Date().addingTimeInterval(timeout))
        var lastSnapshot: ExtractedPageSnapshot?
        var lastSignature: SnapshotStabilitySignature?
        var stableObservationCount = 0
        var stableSince = Date()

        while Date() < pollDeadline {
            try ensureValid()
            guard resolvedStore == nil || webView.configuration.websiteDataStore === resolvedStore else {
                return nil
            }
            guard isSnapshotURLValid(webView.url, expectedURL: expectedURL, isAutoVisit: isAutoVisit) else {
                return nil
            }
            if let raw = try? await evaluateJS(Self.genericExtractionScript, on: webView) as? [String: Any] {
                try ensureValid()
                guard resolvedStore == nil || webView.configuration.websiteDataStore === resolvedStore else {
                    return nil
                }
                guard let currentURL = webView.url,
                      isSnapshotURLValid(currentURL, expectedURL: expectedURL, isAutoVisit: isAutoVisit) else {
                    return nil
                }
                let snapshot = parseSnapshot(from: raw, resolvedURL: currentURL)
                lastSnapshot = snapshot
                let hasContent = !snapshot.links.isEmpty || !snapshot.text.isEmpty || snapshot.requiresLogin
                let canShortenStability = isAutoVisit
                    ? (snapshot.hasExplicitBody || snapshot.requiresLogin)
                    : (snapshot.links.count >= 2 || snapshot.hasExplicitBody || snapshot.requiresLogin)

                if !waitForStability {
                    if canShortenStability || (!webView.isLoading && hasContent) {
                        return snapshot
                    }
                } else {
                    let signature = SnapshotStabilitySignature(snapshot, includeLinks: !isAutoVisit)
                    if signature == lastSignature {
                        stableObservationCount += 1
                    } else {
                        lastSignature = signature
                        stableObservationCount = 1
                        stableSince = Date()
                    }

                    let isStable = canShortenStability
                        ? (stableObservationCount >= Self.shortenedRequiredStablePolls)
                        : (Date().timeIntervalSince(stableSince) >= Self.defaultStabilitySeconds)

                    if !webView.isLoading, hasContent, isStable {
                        return snapshot
                    }
                }
            }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try ensureValid()
        guard resolvedStore == nil || webView.configuration.websiteDataStore === resolvedStore else {
            return nil
        }
        guard isSnapshotURLValid(webView.url, expectedURL: expectedURL, isAutoVisit: isAutoVisit) else {
            return nil
        }
        return lastSnapshot
    }

    private func parseSnapshot(from raw: [String: Any], resolvedURL: URL) -> ExtractedPageSnapshot {
        let title = ((raw["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let date = ((raw["date"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let text = ((raw["text"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let requiresLogin = (raw["requiresLogin"] as? Bool) ?? false
        let hasExplicitBody = (raw["hasExplicitBody"] as? Bool) ?? false

        var links: [DiscoveredLink] = []
        var seen = Set<String>()
        var hadUnconfirmedLinks = false
        if let rawLinks = raw["links"] as? [[String: Any]] {
            for item in rawLinks {
                guard let href = item["url"] as? String,
                      let url = URL(string: href) else { continue }
                let linkTitle = ((item["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let linkDate = ((item["date"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !linkTitle.isEmpty else { continue }
                guard let safeArticleURL = SiteReadURLGuard.sanitizedAutoVisitArticleURL(url, origin: targetOrigin, linkText: linkTitle) else {
                    hadUnconfirmedLinks = true
                    continue
                }
                let key = SiteReadURLGuard.sanitizedURLString(safeArticleURL)
                guard !key.isEmpty, !seen.contains(key) else { continue }
                seen.insert(key)
                links.append(DiscoveredLink(url: safeArticleURL, title: linkTitle, date: linkDate))
            }
        }

        return ExtractedPageSnapshot(
            resolvedURL: resolvedURL,
            title: title,
            date: date,
            text: text,
            links: links,
            hadUnconfirmedLinks: hadUnconfirmedLinks,
            requiresLogin: requiresLogin,
            hasExplicitBody: hasExplicitBody
        )
    }

    private func isAllowedNavigationTarget(_ url: URL, isAutoVisit: Bool) -> Bool {
        if isAutoVisit {
            return SiteReadURLGuard.isSafeAutoVisitURL(url, origin: targetOrigin)
        }
        return SiteReadURLGuard.validatedWebURL(url) != nil
            && SiteReadURLGuard.isSameOrigin(url, origin: targetOrigin)
            && SiteReadURLGuard.isSafeUserStartURL(url)
    }

    private func loadURL(_ url: URL, isAutoVisit: Bool, deadline: Date) async throws {
        guard let wv = readerWebView else {
            throw HanaSiteReadError(message: "사이트 읽기 웹뷰를 초기화하지 못했습니다.")
        }
        guard isAllowedNavigationTarget(url, isAutoVisit: isAutoVisit) else {
            throw HanaSiteReadError(message: "허용되지 않은 주소로 이동하여 사이트 읽기를 중단했습니다.")
        }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            throw HanaSiteReadError(message: "사이트 읽기 시간이 초과되었습니다.")
        }
        let timeout = min(HanaSiteReadScriptMessageHandler.pageLoadTimeoutSeconds, remaining)
        expectedMainFrameURL = url
        isAutoVisitingArticle = isAutoVisit

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.navigationContinuation = continuation

            let workItem = DispatchWorkItem { [weak self] in
                self?.resumeNavigation(throwing: HanaSiteReadError(message: "페이지 로딩 시간이 초과되었습니다."))
            }
            self.navigationTimeoutWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)

            wv.load(URLRequest(url: url))
        }
    }

    private func resumeNavigation(throwing error: Error? = nil) {
        navigationTimeoutWorkItem?.cancel()
        navigationTimeoutWorkItem = nil
        guard let cont = navigationContinuation else { return }
        navigationContinuation = nil
        if let error {
            cont.resume(throwing: error)
        } else {
            cont.resume(returning: ())
        }
    }

    private func evaluateJS(_ script: String, on targetWebView: WKWebView) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            targetWebView.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result)
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true

        if isMainFrame {
            if isAllowedNavigationTarget(url, isAutoVisit: isAutoVisitingArticle) {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            resumeNavigation(throwing: HanaSiteReadError(message: "다른 출처 또는 허용되지 않은 페이지로 이동하여 읽기를 중단했습니다."))
            return
        }

        if scheme == "about" || (SiteReadURLGuard.validatedWebURL(url) != nil && SiteReadURLGuard.isSameOrigin(url, origin: targetOrigin)) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard let currentURL = webView.url else { return }
        guard isAllowedNavigationTarget(currentURL, isAutoVisit: isAutoVisitingArticle) else {
            webView.stopLoading()
            resumeNavigation(throwing: HanaSiteReadError(message: "허용되지 않은 주소로 리다이렉트되어 사이트 읽기를 중단했습니다."))
            return
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let currentURL = webView.url,
              isAllowedNavigationTarget(currentURL, isAutoVisit: isAutoVisitingArticle) else {
            resumeNavigation(throwing: HanaSiteReadError(message: "허용되지 않은 주소로 이동하여 사이트 읽기를 중단했습니다."))
            return
        }
        resumeNavigation()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        resumeNavigation(throwing: HanaSiteReadError(message: "페이지를 불러오지 못했습니다."))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        resumeNavigation(throwing: HanaSiteReadError(message: "사이트 서버에 연결하지 못했습니다."))
    }

    // MARK: - Payload Budget

    private static func estimatedPayloadLength(
        articles: [HanaSiteReadScriptMessageHandler.ArticleItem],
        partial: Bool
    ) -> Int {
        let obj: [String: Any] = [
            "articles": articles.map { $0.dictionaryRepresentation() },
            "partial": partial
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return articles.reduce(64) { $0 + $1.title.count + $1.url.count + $1.date.count + $1.text.count + 48 }
        }
        return str.count
    }

    private static func fitPayloadBudget(
        articles: [HanaSiteReadScriptMessageHandler.ArticleItem],
        initialPartial: Bool,
        maxLength: Int
    ) -> (articles: [HanaSiteReadScriptMessageHandler.ArticleItem], partial: Bool) {
        var result: [HanaSiteReadScriptMessageHandler.ArticleItem] = []
        var partial = initialPartial

        for article in articles {
            let candidate = result + [article]
            if estimatedPayloadLength(articles: candidate, partial: partial) <= maxLength {
                result = candidate
                continue
            }

            partial = true
            let baseLen = estimatedPayloadLength(articles: result, partial: true)
            let overhead = article.title.count + article.url.count + article.date.count + 120
            let remaining = maxLength - baseLen - overhead
            if remaining > 100 {
                let truncatedText = String(article.text.prefix(remaining)) + " …"
                let trimmedArticle = HanaSiteReadScriptMessageHandler.ArticleItem(
                    title: article.title,
                    url: article.url,
                    date: article.date,
                    text: truncatedText
                )
                if estimatedPayloadLength(articles: result + [trimmedArticle], partial: true) <= maxLength {
                    result.append(trimmedArticle)
                }
            }
            break
        }

        return (articles: result, partial: partial)
    }

    // MARK: - Generic DOM Extraction Script

    private static let genericExtractionScript: String = #"""
    (() => {
        const origin = location.origin;
        const docs = [document];
        try {
            for (const iframe of document.querySelectorAll('iframe')) {
                try {
                    const iDoc = iframe.contentDocument;
                    if (iDoc && iDoc.body && iDoc !== document) {
                        const iOrigin = iDoc.location && iDoc.location.origin;
                        if (!iOrigin || iOrigin === 'null' || iOrigin === origin) {
                            docs.push(iDoc);
                        }
                    }
                } catch (e) {}
            }
        } catch (e) {}

        const isVisible = (el) => {
            if (!el || el.nodeType !== 1) return false;
            if (el.hidden || el.getAttribute('aria-hidden') === 'true') return false;
            const style = (el.ownerDocument.defaultView || window).getComputedStyle(el);
            if (!style || style.display === 'none' || style.visibility === 'hidden') return false;
            const rect = el.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
        };

        const extractCleanText = (root, keepInnerHeader = false, stripNonBodySections = false) => {
            if (!root) return '';
            const clone = root.cloneNode(true);
            const dropTags = [
                'script', 'style', 'noscript', 'template', 'iframe', 'svg', 'canvas',
                'nav', 'footer', 'aside', 'form',
                'input', 'textarea', 'select', 'option', 'button',
                '[hidden]', '[aria-hidden="true"]', '[type="password"]'
            ];
            if (!keepInnerHeader) {
                dropTags.push('header');
            }
            clone.querySelectorAll(dropTags.join(', ')).forEach((n) => n.remove());
            if (stripNonBodySections) {
                for (const node of clone.querySelectorAll('[id], [class]')) {
                    if (!clone.contains(node)) continue;
                    const tokens = tokenizeAttr(`${node.id || ''} ${typeof node.className === 'string' ? node.className : ''}`);
                    if (tokens.some((tok) => cloneExcludedTokens.has(tok))) {
                        node.remove();
                        continue;
                    }
                    if (tokens.includes('list') || tokens.includes('lists')) {
                        if (tokens.some((tok) => subjectTokens.has(tok)) || isCloneLinkHeavyList(node)) {
                            node.remove();
                        }
                    }
                }
            }
            return (clone.innerText || clone.textContent || '')
                .replace(/\r\n/g, '\n')
                .replace(/\n{3,}/g, '\n\n')
                .trim();
        };

        const extractDateFromContainer = (container) => {
            if (!container) return '';
            const timeEl = container.querySelector('time, [class*="date" i], [class*="time" i]');
            if (timeEl) {
                const t = (timeEl.getAttribute('datetime') || timeEl.textContent || '').replace(/\s+/g, ' ').trim();
                if (t && t.length <= 40) return t;
            }
            const cells = container.querySelectorAll('td');
            for (const td of cells) {
                const t = (td.textContent || '').trim();
                if (/^\d{4}[.\-/]\d{1,2}[.\-/]\d{1,2}\.?$/.test(t) || /^\d{1,2}:\d{2}$/.test(t)) return t;
            }
            return '';
        };

        const extractLinksFromDoc = (doc) => {
            const links = [];
            const seen = new Set();
            const addLink = (a, container) => {
                if (!a || !isVisible(a)) return;
                if (a.closest('nav, header, footer, aside, form, thead, button, [role="button"], [onclick], [role="navigation"], [role="banner"], [role="contentinfo"], [role="menu"], [role="menubar"], [role="toolbar"]')) return;
                if (a.hasAttribute('download') || a.hasAttribute('onclick') || a.hasAttribute('formaction') || a.hasAttribute('data-method') || a.hasAttribute('data-confirm')) return;
                const role = (a.getAttribute('role') || '').toLowerCase();
                if (role === 'button') return;
                const rawHref = (a.getAttribute('href') || '').trim();
                if (!rawHref || rawHref === '#' || /^(?:javascript|mailto|tel|data|blob):/i.test(rawHref)) return;
                let abs;
                try {
                    abs = new URL(rawHref, doc.baseURI || location.href);
                } catch (e) { return; }
                if (abs.origin !== origin) return;
                if (abs.username || abs.password) return;
                if (abs.pathname === location.pathname && abs.search === location.search) return;
                const title = (a.textContent || '').replace(/\s+/g, ' ').trim();
                if (title.length < 2) return;
                const key = abs.origin + abs.pathname + abs.search;
                if (seen.has(key)) return;
                seen.add(key);
                links.push({
                    url: abs.href,
                    title: title,
                    date: extractDateFromContainer(container)
                });
            };

            // 1) Generic table rows (e.g. boards, forums, lists)
            for (const tr of doc.querySelectorAll('tbody tr, table tr')) {
                if (tr.closest('thead') || !isVisible(tr)) continue;
                const rowLinks = Array.from(tr.querySelectorAll('a[href]')).filter((a) => isVisible(a));
                let best = null;
                for (const a of rowLinks) {
                    const t = (a.textContent || '').replace(/\s+/g, ' ').trim();
                    if (!best || t.length > (best.textContent || '').trim().length) {
                        best = a;
                    }
                }
                if (best) addLink(best, tr);
            }

            // 2) Generic list / article / main content links when table rows did not yield a list
            if (links.length < 2) {
                const container = doc.querySelector('main, [role="main"], article') || doc.body;
                if (container) {
                    for (const item of container.querySelectorAll('article, li')) {
                        if (!isVisible(item) || item.closest('nav, header, footer, aside, form')) continue;
                        const a = item.querySelector('h1 a[href], h2 a[href], h3 a[href], h4 a[href], a[href]');
                        if (a) addLink(a, item);
                    }
                }
            }

            return links;
        };

        let bestTitle = '';
        let bestDate = '';
        let bestText = '';
        let bestHasExplicitBody = false;
        let bestLinks = [];
        let requiresLogin = false;

        const tokenizeAttr = (raw) => {
            if (!raw || typeof raw !== 'string') return [];
            return raw
                .replace(/([a-z0-9])([A-Z])/g, '$1 $2')
                .replace(/([A-Z]+)([A-Z][a-z])/g, '$1 $2')
                .toLowerCase()
                .split(/[^a-z0-9]+/)
                .filter(Boolean);
        };

        const excludedRegionTokens = new Set([
            'comment', 'comments', 'reply', 'replies', 'cmt',
            'related', 'recommend', 'recommended', 'popular', 'trending',
            'list', 'lists', 'pagination', 'pager',
            'ad', 'ads', 'advert', 'advertisement', 'banner', 'promo', 'sponsor', 'sponsored',
            'menu', 'menus', 'nav', 'navigation', 'navbar', 'sidebar', 'aside', 'toolbar',
            'footer', 'breadcrumb', 'breadcrumbs', 'modal', 'popup', 'toast', 'tooltip',
            'loading', 'spinner', 'skeleton', 'placeholder'
        ]);

        const ancestorExcludedTokens = new Set([
            'comment', 'comments', 'reply', 'replies', 'cmt',
            'related', 'recommend', 'recommended', 'popular', 'trending',
            'ad', 'ads', 'advert', 'advertisement', 'banner', 'promo', 'sponsor', 'sponsored',
            'menu', 'menus', 'nav', 'navigation', 'navbar', 'sidebar', 'aside', 'toolbar',
            'footer', 'breadcrumb', 'breadcrumbs', 'modal', 'popup', 'toast', 'tooltip',
            'loading', 'spinner', 'skeleton', 'placeholder'
        ]);

        const cloneExcludedTokens = new Set([
            'comment', 'comments', 'reply', 'replies', 'cmt',
            'related', 'recommend', 'recommended', 'popular', 'trending',
            'pagination', 'pager',
            'ad', 'ads', 'advert', 'advertisement', 'banner', 'promo', 'sponsor', 'sponsored',
            'breadcrumb', 'breadcrumbs'
        ]);

        const isCloneLinkHeavyList = (el) => {
            const text = (el.textContent || '').replace(/\s+/g, ' ').trim();
            if (!text) return false;
            const links = el.querySelectorAll('a[href]');
            if (links.length < 4) return false;
            let linkTextLen = 0;
            for (const a of links) {
                linkTextLen += (a.textContent || '').replace(/\s+/g, ' ').trim().length;
            }
            return linkTextLen > 0 && (linkTextLen / text.length) > 0.7;
        };

        const subjectTokens = new Set([
            'article', 'post', 'entry', 'board', 'story', 'topic', 'thread', 'doc', 'document'
        ]);

        const specificBodyTokens = new Set([
            'body', 'content', 'contents', 'viewer', 'text', 'editor'
        ]);

        const bodyTokens = new Set([
            'body', 'content', 'contents', 'viewer', 'view', 'text', 'detail',
            'main', 'container', 'box', 'area', 'wrap', 'wrapper', 'editor'
        ]);

        const explicitSelector = [
            'article',
            '[itemprop="articleBody"]',
            '[role="article"]',
            '[class*="article" i]', '[id*="article" i]',
            '[class*="post" i]', '[id*="post" i]',
            '[class*="entry" i]', '[id*="entry" i]',
            '[class*="content" i]', '[id*="content" i]',
            '[class*="body" i]', '[id*="body" i]',
            '[class*="viewer" i]', '[id*="viewer" i]'
        ].join(', ');

        const isLoadingOrMenu = (el, text) => {
            if (!el) return true;
            if (el.closest('nav, header, footer, aside, [role="navigation"], [role="menu"], [role="menubar"], [aria-busy="true"]')) return true;
            const cls = (typeof el.className === 'string' ? el.className : '').toLowerCase();
            if (/\b(loading|spinner|skeleton|placeholder)\b/.test(cls)) return true;
            const lower = text.toLowerCase();
            return /^(loading|불러오는\s*중|로딩\s*중|잠시만\s*기다려)[\s.!…]*$/.test(lower);
        };

        const isExcludedRegion = (el, doc) => {
            if (!el || el === doc.body || el === doc.documentElement) return true;
            if (el.closest('nav, header, footer, aside, [role="navigation"], [role="menu"], [role="menubar"], [role="complementary"], [role="banner"], [role="contentinfo"], [aria-busy="true"]')) {
                return true;
            }
            const selfTokens = tokenizeAttr(`${el.id || ''} ${typeof el.className === 'string' ? el.className : ''}`);
            for (const tok of selfTokens) {
                if (excludedRegionTokens.has(tok)) return true;
            }
            let p = el.parentElement;
            while (p && p !== doc.body && p !== doc.documentElement) {
                const parentTokens = tokenizeAttr(`${p.id || ''} ${typeof p.className === 'string' ? p.className : ''}`);
                for (const tok of parentTokens) {
                    if (ancestorExcludedTokens.has(tok)) return true;
                }
                p = p.parentElement;
            }
            return false;
        };

        const explicitBodyPriority = (el, doc) => {
            if (isExcludedRegion(el, doc)) return 0;
            if (el.matches('[itemprop="articleBody"]')) return 2;
            const tokens = tokenizeAttr(`${el.id || ''} ${typeof el.className === 'string' ? el.className : ''}`);
            let hasSubject = false;
            let hasBody = false;
            let hasSpecificBody = false;
            for (const tok of tokens) {
                if (subjectTokens.has(tok)) hasSubject = true;
                if (bodyTokens.has(tok)) hasBody = true;
                if (specificBodyTokens.has(tok)) hasSpecificBody = true;
            }
            if (tokens.length >= 2 && hasSubject && hasSpecificBody) return 2;
            if (el.matches('article, [role="article"]')) return 1;
            if (tokens.length >= 2 && hasSubject && hasBody) return 1;
            return 0;
        };

        const isLinkHeavyList = (el, text) => {
            if (!el || !text) return false;
            const links = Array.from(el.querySelectorAll('a[href]')).filter((a) => isVisible(a));
            if (links.length < 4) return false;
            let linkTextLen = 0;
            for (const a of links) {
                linkTextLen += (a.textContent || '').replace(/\s+/g, ' ').trim().length;
            }
            return linkTextLen > 0 && (linkTextLen / text.length) > 0.7;
        };

        const isBodyReady = (el, text, candidateTitle) => {
            if (!text || isLoadingOrMenu(el, text)) return false;
            if (isLinkHeavyList(el, text)) return false;
            if (text.length >= 40) return true;
            if (text.length >= 10) {
                const hasStructure = Boolean(el.querySelector('p, h1, h2, h3, h4, img, pre, blockquote, br, li, table'));
                if (hasStructure || text.includes('\n') || Boolean(candidateTitle)) {
                    return true;
                }
            }
            return false;
        };

        for (const doc of docs) {
            if (!doc.body) continue;

            if (doc.querySelector('input[type="password"]')) {
                requiresLogin = true;
            }

            const titleEl = doc.querySelector('article h1, main h1, h1, h2');
            const candidateTitle = (titleEl ? (titleEl.textContent || '') : (doc.title || '')).replace(/\s+/g, ' ').trim();
            if (!bestTitle && candidateTitle) bestTitle = candidateTitle;

            let candidateDate = extractDateFromContainer(doc.querySelector('article, main, [role="main"]') || doc.body);

            let hasExplicitBody = false;
            let candidateText = '';
            let bestExplicitEl = null;
            let bestExplicitPriority = 0;
            const explicitCandidates = doc.querySelectorAll(explicitSelector);
            for (const el of explicitCandidates) {
                if (!isVisible(el)) continue;
                const priority = explicitBodyPriority(el, doc);
                if (priority === 0) continue;
                const t = extractCleanText(el, true, true);
                if (!isBodyReady(el, t, candidateTitle)) continue;
                if (priority > bestExplicitPriority || (priority === bestExplicitPriority && t.length > candidateText.length)) {
                    candidateText = t;
                    bestExplicitEl = el;
                    bestExplicitPriority = priority;
                    hasExplicitBody = true;
                }
            }
            if (!candidateDate && bestExplicitEl) {
                candidateDate = extractDateFromContainer(bestExplicitEl);
            }
            if (!bestDate && candidateDate) bestDate = candidateDate;

            if (!hasExplicitBody) {
                const fallbackRoot = doc.querySelector('main, [role="main"]') || doc.body;
                candidateText = extractCleanText(fallbackRoot, false);
            }
            if ((hasExplicitBody && !bestHasExplicitBody) || (hasExplicitBody === bestHasExplicitBody && candidateText.length > bestText.length)) {
                bestText = candidateText;
                bestHasExplicitBody = hasExplicitBody;
            }

            const candidateLinks = extractLinksFromDoc(doc);
            if (candidateLinks.length > bestLinks.length) {
                bestLinks = candidateLinks;
            }
        }

        return {
            title: bestTitle,
            date: bestDate,
            text: bestText,
            links: bestLinks,
            requiresLogin: requiresLogin,
            hasExplicitBody: bestHasExplicitBody
        };
    })()
    """#
}
