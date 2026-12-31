import Network
import SwiftUI
import HTTThemeCore
import AppKit
import WebKit
import Combine
import Security

/// One browser tab (the "브라우저" screen shows the active one; the former login window routes here). Owned by AppModel
/// (`tabs`) so it survives sidebar changes; every tab keeps its own WebView, history, candidates and callbacks, while
/// the session store (cookies) is shared. Shows the real navigation state (loading, address, secure or not, errors);
/// it never claims "logged in" just because cookies exist — the user checks the site's own page.
@MainActor
final class LoginBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    /// Identity of this tab inside AppModel.tabs (memory only).
    let tabID = UUID()
    /// Tabs get disjoint session-token ranges, so a candidate or callback can never be mistaken for another tab's.
    private static var tokenBlock = 0
    private static func nextTokenBase() -> Int {
        tokenBlock += 1
        return tokenBlock * 1_000_000
    }
    /// Popup tabs one document may open (a new document starts over) and the page-level pop-up budget.
    private static let maxPopupsPerDocument = 3
    private var popupsOpened = 0
    private var showingPopupPrompt = false
    private var popupDocumentGeneration = -1
    /// The tab's own user content controller (script + message handler); never the opener's.
    private var ownedUCC: WKUserContentController?
    /// Active per-tab mobile emulation script injected in `.page` world at document start.
    private var mobileEmulationScript: WKUserScript?
    /// Connection mode (helper generation, nil = system connection) the current WebView/store was built for.
    private(set) var viewMode: Int?
    /// Route (connection path + store) of the current WebView. Pages and pop-ups opened from it inherit it only when
    /// their own site has no explicit choice; inheriting never writes a choice.
    @Published private(set) var viewRoute: BrowsingRoute = .direct
    /// True when the current WebView sits on the primary (long-standing identifier) store.
    private(set) var usesPrimaryStore = true
    /// Route chosen for the view `prepare()` builds next (an explicit address or a rebuild); nil = decide from the
    /// pending address and the global default.
    private var pendingRoute: BrowsingRoute?
    var hasWebView: Bool { webView != nil }

    /// True if this tab is the currently active/focused tab in either ordinary AppModel or its SAW project session.
    var isCurrentActiveBrowser: Bool {
        if let sawWorkspace = sawWorkspace, let pid = sawProjectID {
            guard let sess = sawWorkspace.sessions[pid] else { return false }
            return sess.activeBrowser === self
        }
        return appModel?.browser === self
    }

    /// Helper behind this tab's route (nil = system connection). Only valid for the current view.
    var routeConnection: ConnectionManager? { appModel?.connectionManager(for: viewRoute) }
    /// Bumped whenever this tab stops being the active one: automatic recovery of an older activation
    /// (timer, helper acknowledgement) is dropped.
    private var activationEpoch = 0
    private var credentialAutofillPromptedForDocument = false
    private var activeCredentialAlertPresented = false
    /// A pop-up tab's first navigation waits (in the policy decision, without a second request) for the helper.
    private var awaitsHelperPolicyForFirstNavigation = false
    @Published var address = ""
    @Published var currentURL: URL? {
        didSet {
            MainActor.assumeIsolated {
                PageRefreshCoordinator.coordinator(for: self).currentURLDidChange(currentURL)
            }
        }
    }
    /// Bumped whenever a site-specific location decision changes, so the toolbar's location menu redraws.
    @Published private(set) var locationRevision = 0
    /// A shared notification lets every tab's menu follow a decision made in another tab of the same origin.
    nonisolated(unsafe) private var locationDecisionObserver: NSObjectProtocol?
    /// Weak reference to the currently presented geolocation permission sheet (`NSAlert.window`), so navigation,
    /// teardown, or a same-origin policy change can dismiss only that sheet via `endSheet(.alertSecondButtonReturn)`.
    weak var pendingLocationPermissionSheet: NSWindow?
    var pendingLocationSheetContext: (origin: SiteLocationOrigin, generation: Int, webView: ObjectIdentifier)?
    var pendingLocationSheetWaiters: [(WKPermissionDecision) -> Void] = []
    /// The document generation that last asked for location. A saved change reloads a safe GET page so the new decision
    /// applies immediately; a page whose request cannot be replayed safely is closed instead of replaying a POST.
    var locationRequestedGeneration: Int?
    var geolocationPermissionsPolicyDeniedURL: URL?
    lazy var geolocationCoordinator = BrowserGeolocationCoordinator(model: self)
    lazy var commentSuggestions = CommentSuggestions(model: self)

    func receiveCommentSuggestionMessage(_ message: WKScriptMessage, sessionToken: Int) {
        guard sessionToken == self.sessionToken, let wv = webView, message.webView === wv else { return }
        commentSuggestions.attach(webView: wv)
        commentSuggestions.handleMessage(message)
    }

    deinit {
        if let observer = locationDecisionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    private var authorizedPlannerReportURL: URL?
    private var authorizedExternalHTMLURL: URL?
    /// The committed main-frame URL of this tab's webView, reset at view install/teardown/home.
    @Published public private(set) var popupCommittedURL: URL?
    /// App URLs can arrive through both the click bridge and WebKit's navigation path (or be repeated by page script).
    /// One launch is claimed at a time; the claim is released when NSWorkspace finishes.
    private var externalAppLaunchInFlight = Set<String>()
    private var lastExternalAppLaunch: (url: String, at: Date)?
    /// The last URL recorded into visit history for this tab, preventing duplicate records on commit+finish or KVO.
    private var currentHistoryID: UUID?
    private var historyPreviewTask: Task<Void, Never>?
    private var historyPreviewSavedID: UUID?
    private var lastRecordedVisitURL: URL?
    @Published var pageTitle = ""
    @Published var isLoading = false
    /// Optional project workspace and ID when this tab is owned by a SAW project session.
    weak var sawWorkspace: SAWWorkspace?
    var sawProjectID: UUID?
    var onOpenSAWPopup: ((LoginBrowserModel, WKWebViewConfiguration, URL?) -> WKWebView?)?
    var onCloseSAWTab: ((LoginBrowserModel) -> Void)?
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var secureContent = true
    @Published var lastError: String?
    /// Settled info banners (notice / modeNotice / adWallNotice) hide themselves ~3 s after the LAST assignment of
    /// that banner. Every assignment bumps its sequence, so a repeated identical text restarts the timer and an old
    /// timer never clears a newer value; the timers live in this tab's model, so other tabs are never touched.
    private static let noticeLifetime: UInt64 = 3_000_000_000
    private var noticeSeq = 0, modeNoticeSeq = 0, adWallNoticeSeq = 0
    /// Set (by `postPendingNotice`) while the banner explains a wait or blocker; such a banner is cleared by its own flow.
    private var noticeIsPending = false
    @Published var notice: String? {
        didSet {
            noticeIsPending = false
            noticeSeq += 1
            scheduleDismiss(seq: noticeSeq, isCurrent: { $0.noticeSeq }, active: notice != nil, blocked: { $0.noticeIsPending || $0.recoveryInProgress || $0.activeEditorOrCapture }) { $0.notice = nil }
        }
    }
    /// Kept until the user opens a page again: the session was replaced because the connection path changed.
    @Published var modeNotice: String? {
        didSet {
            modeNoticeSeq += 1
            scheduleDismiss(seq: modeNoticeSeq, isCurrent: { $0.modeNoticeSeq }, active: modeNotice != nil, blocked: { $0.directRetryOffer != nil || $0.routeConnection?.isFailed == true }) { $0.modeNotice = nil }
        }
    }
    /// Visible only while the offer of the "일반 연결로 한 번 다시 열기" button is valid for the current attempt.
    @Published private(set) var directRetryOffer: DirectRetryOffer?
    @Published private(set) var webView: WKWebView?
    @Published var isShowingHome: Bool = true
    private var hasStartedUp = false

    /// Video candidates of the current top-level page (memory only).
    @Published private(set) var candidates: [MediaCandidate] = []
    /// Length (seconds) of the main video the open page announces through standard metadata; nil = none. Read by `MediaTraits`.
    @Published private(set) var pageDeclaredDuration: Double?
    /// Candidate id → job id queued from it on this page.
    @Published private(set) var queuedJobs: [String: String] = [:]
    @Published private(set) var discoveryProblem: String?

    /// Where the bounded initial search for the current page stands. `.settled` only means the timed search window
    /// ended without being a verdict: automatic updates from player events continue and the page can still be
    /// re-searched or analysed. Driven by the model's own timer, never by anything the page reports.
    enum DiscoveryPhase { case searching, settled }
    @Published private(set) var discoveryPhase: DiscoveryPhase = .searching
    private var discoveryTask: Task<Void, Never>?
    /// Embedded frames that reported on this page (bounded), so "다시 찾기" can reach them too.
    private var reportingFrames: [WKFrameInfo] = []
    private static let discoveryWindowNanos: UInt64 = 12_000_000_000
    private static let discoveryLoadExtensionNanos: UInt64 = 5_000_000_000
    private static let discoveryMaxLoadExtensions = 3
    private static let maxReportingFrames = 8

    weak var appModel: AppModel? {
        didSet {
            setupBlockedSubscription()
        }
    }
    private var blockedSubscription: AnyCancellable?

    /// ATTRIBUTION LIMITATION NOTE:
    /// The fixed client tag (browserClient = "web") cannot cryptographically prove which previous
    /// document or frame originated a delayed refusal event, and timestamps alone cannot provide
    /// perfect document provenance or distinguish advertising/tracker requests from required site CDNs.
    /// In accordance with user approval authorizing public extra hosts requested by the enabled app
    /// browser, automatic recovery is bounded to the current stable GET page, logical attempt,
    /// sessionToken, and helper generation. It enforces brief coalescing, strict per-attempt budgets,
    /// no-progress loop prevention, and prompt invalidation on cancellation, navigation, or stop.
    private(set) var logicalAttemptId = 0
    private var attemptRoundsUsed = 0
    private var attemptAllowedHosts = Set<String>()
    private(set) var currentMainFrameMethod = "GET"
    private var isAutoReloading = false
    private var scheduledRecoveryTask: Task<Void, Never>?
    private var activeRecoveryTicket = 0
    private var recoveryEnabled = true
    private var stopEpoch = 0
    private var lastMainFrameURL: URL?

    static let mlbparkNaverChoiceKey = "MLBPARKRememberedNaverLogin"
    private enum MLBPARKLoginState: Equatable {
        case idle
        case openingArticle(articleURL: URL)
        case awaitingLogin(articleURL: URL, autoAssistArmed: Bool)
        case autoNavigatedNaver(articleURL: URL)
        case returnedToNotice(articleURL: URL)
    }
    private var mlbparkLoginState: MLBPARKLoginState = .idle
    private var isOrdinaryBrowsingTab: Bool {
        sawWorkspace == nil && sawProjectID == nil && onOpenSAWPopup == nil && !isUnseenPreview
    }

    private static func isStandardHTTPS(_ url: URL, host expectedHost: String, path expectedPath: String? = nil) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              url.host?.lowercased() == expectedHost else { return false }
        if let expectedPath {
            return url.path == expectedPath
        }
        return true
    }

    private static func isMLBPARKSameSiteArticleURL(_ url: URL) -> Bool {
        guard isStandardHTTPS(url, host: "mlbpark.donga.com", path: "/mp/b.php"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        let idItems = items.filter { $0.name == "id" }
        let bItems = items.filter { $0.name == "b" }
        guard idItems.count == 1, let idVal = idItems.first?.value, !idVal.isEmpty,
              idVal.allSatisfy({ $0.isASCII && $0.isNumber }), idVal.contains(where: { $0 != "0" }),
              bItems.count == 1, let bVal = bItems.first?.value, !bVal.isEmpty,
              bVal.lowercased() != "notice" else { return false }
        return true
    }

    private static func validatedMLBPARKGourl(from url: URL) -> URL? {
        guard isStandardHTTPS(url, host: "secure.donga.com"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let gourlItems = items.filter { $0.name == "gourl" }
        guard gourlItems.count == 1, let raw = gourlItems.first?.value,
              let target = URL(string: raw),
              isMLBPARKSameSiteArticleURL(target) else { return nil }
        return target
    }

    private static func isMLBPARKNaverJoinURL(_ url: URL) -> Bool {
        guard isStandardHTTPS(url, host: "secure.donga.com", path: "/membership/join_sns.php"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        let sidItems = items.filter { $0.name == "sid" }
        return sidItems.count == 1 && sidItems.first?.value == "4"
    }

    private static func isMLBPARKLogoutURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              host == "mlbpark.donga.com" || host == "secure.donga.com" else { return false }
        return url.path.lowercased().contains("logout")
    }

    private static func isMLBPARKPhoneNoticeURL(_ url: URL) -> Bool {
        guard isStandardHTTPS(url, host: "mlbpark.donga.com", path: "/mp/b.php"),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        let bItems = items.filter { $0.name == "b" }
        let idItems = items.filter { $0.name == "id" }
        return bItems.count == 1 && bItems.first?.value == "notice"
            && idItems.count == 1 && idItems.first?.value == "202509300000001959"
    }

    private static func isMLBPARKProviderChainURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host == "secure.donga.com" || host == "nid.naver.com" || host == "mlbpark.donga.com"
    }
    private var currentNavigation: WKNavigation?
    private var outstandingClaudeHandoffAttemptID: UUID?
    private struct ClaudeManualAuthGrant {
        let sessionToken: Int
        let generation: Int
        let committedURL: URL
        let timestamp: ContinuousClock.Instant
    }
    private var claudeManualAuthGrant: ClaudeManualAuthGrant?

    private struct PendingAutoLogin {
        let storageOrigin: String
        let pageOrigin: String
        let username: String
        let loginURL: URL
        let sessionToken: Int
        let attemptEpoch: Int
        var sawAlertFailure = false
    }
    private var pendingAutoLogin: PendingAutoLogin?
    private var autoLoginAttemptEpoch = 0
    private var autoLoginAttemptedGeneration = -1
    private var autoLoginCheckTask: Task<Void, Never>?

    private struct SafeRetryRequest {
        let request: URLRequest
        let url: URL
        let attemptId: Int
        let sessionToken: Int
        let helperGeneration: Int
        /// Built by this app's own programmatic GET of an address (typed / bookmark / route switch). A request that WebKit
        /// built for a link, redirect or script is not known to be header-free, so it never qualifies for the direct retry.
        let programmaticAddress: Bool
    }
    private var safeRetryRequest: SafeRetryRequest?
    /// Host of the first main-frame GET of the current navigation chain (a redirect to another host never counts as it).
    private var chainOriginHost: String?
    /// What the button shows (host only). The binding to attempt / session / navigation is `directRetryBinding`.
    struct DirectRetryOffer: Equatable { let host: String }
    private struct DirectRetryBinding {
        let url: URL
        let host: String
        let attemptId: Int
        let sessionToken: Int
        let navigation: WKNavigation
        weak var view: WKWebView?
    }
    private var directRetryBinding: DirectRetryBinding?
    /// Set only on a view rebuilt by the explicit direct retry: the one host that view may keep on the system
    /// connection. Runtime only (never a saved site rule); cleared whenever the view is replaced.
    private var directFallbackHost: String?
    /// True only from the fallback's replay until that navigation commits, fails, or any fresh navigation starts: the
    /// window in which the replay (and its same-host server redirects) may stay on the system connection.
    private var directFallbackChain = false
    /// The one address the fallback replay may load (fragment ignored); every top-level redirect away from it is cancelled.
    private var directFallbackURL: String?

    /// YouTube's embedded player answers error 153 when a top-level embed request has no Referer, and a request this app
    /// re-issues itself (link replay, retry, ad-wall reload) has none. Per YouTube's required-minimum-functionality policy
    /// such a request gets the app's own identity, the https bundle ID, and nothing else changes. Only exact https
    /// /embed/VIDEO_ID addresses on YouTube's own hosts that carry no Referer; every other request is returned as-is.
    static func youTubeEmbedReferer(_ request: URLRequest) -> URLRequest {
        guard request.value(forHTTPHeaderField: "Referer") == nil, let url = request.url,
              url.scheme?.lowercased() == "https", url.port == nil, url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              ["www.youtube.com", "youtube.com", "www.youtube-nocookie.com", "youtube-nocookie.com"].contains(host),
              url.path.range(of: #"^/embed/[A-Za-z0-9_-]{6,32}$"#, options: .regularExpression) != nil,
              let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return request }
        var out = request
        out.setValue("https://" + bundleID, forHTTPHeaderField: "Referer")
        return out
    }

    static func createSafeGETRequest(for url: URL) -> URLRequest? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.httpBody = nil
        req.httpBodyStream = nil
        return req
    }

    static let autoRecoveryMaxRounds = 8
    static let autoRecoveryMaxHosts = 32

    @Published private(set) var recoveryStatus: String?
    @Published private(set) var recoveryProblem: String?
    @Published private(set) var pageStartedAt = Date()
    @Published private(set) var recoveryInProgress = false

    private var observations: [NSKeyValueObservation] = []
    private var pendingURL: URL?
    /// A tab recreated from the saved session: `pendingURL` is opened like an entered address when first shown.
    private(set) var restoresOnActivate = false
    /// 되살린 탭·라운지에서 연 뒤쪽 탭·연결 방식 변경 뒤의 뒤쪽 탭: 탭 전체보기에 카드가 보이면 불러와 미리보기를 만들 수 있다(저장하지 않는다).
    var previewsInOverview = false
    /// 전체보기 카드에 보일 미리보기 진행 상태. 실패한 탭은 다음 전체보기나 "다시 시도" 전에는 다시 부르지 않는다.
    enum PreviewState: Equatable {
        case none, loading
        case failed(String, retryable: Bool)
    }
    @Published var previewState: PreviewState = .none
    var previewFailed: Bool { if case .failed = previewState { return true } else { return false } }
    /// 미리보기용으로만 불러왔고 아직 화면에 보인 적 없는 상태: 소리·방문 기록·팝업·파일 저장·자동 입력은 하지 않는다.
    private(set) var isUnseenPreview = false
    /// 미리보기용 페이지가 다 열렸다. 그 전의 빈 화면은 미리보기로 남기지 않는다.
    private(set) var previewPageReady = false
    /// True once this tab has ever been explicitly opened or activated for the user.
    private(set) var hasBeenPresented = false
    private var previewSource: (url: URL, title: String, route: BrowsingRoute?, restores: Bool, backURLs: [URL], forwardURLs: [URL])?
    private var restoredBackURLs: [URL] = []
    private var restoredForwardURLs: [URL] = []
    var previewSourceURL: URL? { previewSource?.url }

    private static func isSafePreviewSourceURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              !url.absoluteString.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        return true
    }

    var canReclaimAfterOverviewThumbnail: Bool {
        guard isUnseenPreview, previewPageReady, !hasBeenPresented, !isShowingHome,
              let wv = webView, !wv.isLoading, !isLoading,
              wv.fullscreenState == .notInFullscreen,
              wv.configuration.websiteDataStore.isPersistent,
              sawWorkspace == nil, sawProjectID == nil, onOpenSAWPopup == nil,
              currentMainFrameMethod == "GET", !pendingAsDownload,
              authorizedPlannerReportURL == nil, authorizedExternalHTMLURL == nil,
              directFallbackHost == nil, !directFallbackChain,
              !recoveryInProgress, !activeCredentialAlertPresented, pendingAutoLogin == nil, !showingPopupPrompt,
              queuedJobs.isEmpty, pendingResponseCandidate == nil, committedMediaPage == nil,
              lastError == nil,
              let source = previewSource, Self.isSafePreviewSourceURL(source.url) else {
            return false
        }
        return true
    }
    /// 뷰 없이 열 주소만 기억하고 있는 탭.
    var holdsPendingAddress: Bool { webView == nil && pendingURL != nil }
    /// 미리보기를 지금 시작할 수 있는지. 연결 도움이 필요한 경로면 준비를 요청한다. 멈춘 도움은 다시 켜지 않는다.
    enum PreviewRoute { case ready, starting, unavailable }
    var overviewPreviewRoute: PreviewRoute {
        guard let app = appModel else { return .unavailable }
        guard (pendingRoute ?? app.route(forHost: pendingURL?.host)) == .assist else { return .ready }
        let helper = app.prepareAssistRoute()
        return helper.isReady ? .ready : (helper.isStarting ? .starting : .unavailable)
    }

    /// 실패·시간 초과: 아직 보지 않은 로드는 멈추고 처음 주소만 기억하는 상태로 되돌린다.
    func failPreview(_ message: String, retryable: Bool) {
        if isUnseenPreview { revertUnseenPreview() }
        previewsInOverview = false
        previewState = .failed(message, retryable: retryable)
    }

    /// 전체보기를 닫을 때: 끝나지 않은 미리보기 로드를 멈추고 다음 전체보기에서 다시 할 수 있게 둔다.
    func cancelUnfinishedPreview() {
        if isUnseenPreview {
            revertUnseenPreview()
            previewsInOverview = holdsPendingAddress
        }
        if previewState == .loading { previewState = .none }
    }

    /// 다시 시도할 수 있는 실패만 풀어 준다. 되돌린 탭은 GET 으로 열던 처음 주소만 갖고 있다.
    func resetPreviewForRetry() {
        guard case .failed(_, true) = previewState else { return }
        previewState = .none
        previewsInOverview = holdsPendingAddress && !hasStartedUp
    }
    /// The original action was a link with the HTML `download` attribute: the replayed load on `pendingURL` stays a save.
    private var pendingAsDownload = false
    /// Which start page applies when this tab starts up empty (first tab of a window = new window, "+" tab = new tab).
    var startTarget: StartPageTarget = .newTab
    /// The tab is created for an explicit address: the saved start page must not be loaded first.
    var skipStartPage = false
    /// The user asked for the browser (tab shown or address opened); only then is a session store created.
    private var wanted = false
    /// Bumped for every new WebView/session and on teardown: late callbacks of an old browser are ignored.
    private(set) var sessionToken = LoginBrowserModel.nextTokenBase()
    /// Bumped for every new top-level document: candidates and selections of an older page are refused.
    private(set) var generation = 0
    private var pendingResponseCandidate: URL?
    private var pendingResponseKind: MediaCandidate.Kind?
    /// The committed top-level document is a validated direct media response (WebKit's built-in player shows it).
    private var committedMediaPage: URL?

    /// The tab's own controller (lets a pop-up check that WebKit's configuration did not keep sharing the opener's).
    var contentController: WKUserContentController? { ownedUCC }

    // MARK: Ad blocker (per tab) and ad-blocker wall handling

    /// Rule stage of THIS tab only: `.full` normally; `.reduced` / `.off` only while this tab shows one site whose
    /// visible ad-blocker wall asked for it. The stored global preference is never written from here.
    private(set) var adBlockStage: BrowserAdBlockMode = .full
    /// Visible Korean notice while this tab runs with less ad blocking than usual.
    @Published private(set) var adWallNotice: String? {
        didSet {
            adWallNoticeSeq += 1
            scheduleDismiss(seq: adWallNoticeSeq, isCurrent: { $0.adWallNoticeSeq }, active: adWallNotice != nil, blocked: { $0.activeEditorOrCapture }) { $0.adWallNotice = nil }
        }
    }
    private var adWallOrigin: String?
    /// Bumped by every top-level navigation decision and every reset: pending bounded checks of an older page stop.
    private var adWallTicket = 0
    /// Per-tab ticket of the pending (not yet started) main-frame load in loadWhenAllowed/startLoadWhenAllowed. Bumped by
    /// every new logical navigation, Home/Stop/teardown and top-level delegate decision, so a stale async continuation never loads.
    private var loadTicket = 0
    /// Bumped on every new document, navigation stop, home transition or teardown to drop stale bookmark thumbnail work.
    private var bookmarkThumbnailTicket = 0

    private var activeEditorOrCapture: Bool {
        BrowserAdHideManager.shared.isEditing || BrowserScreenshotManager.shared.captureStatus != nil
    }

    private func postPendingNotice(_ text: String) {
        notice = text
        noticeIsPending = true
    }

    /// Hides the banner after the lifetime unless it was replaced meanwhile or is currently not dismissible (the
    /// banner's own state — ad-block stage, connection state, pending retry — is left untouched).
    private func scheduleDismiss(seq: Int, isCurrent: @escaping (LoginBrowserModel) -> Int, active: Bool,
                                 blocked: @escaping (LoginBrowserModel) -> Bool, clear: @escaping (LoginBrowserModel) -> Void) {
        guard active else { return }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.noticeLifetime)
            guard let self = self, isCurrent(self) == seq, !blocked(self) else { return }
            clear(self)
        }
    }

    private var adBlockPrefEnabled: Bool { appModel?.preferences.adBlockingEnabled ?? true }

    /// What this tab should carry right now (global OFF always wins).
    var effectiveAdBlockMode: BrowserAdBlockMode { adBlockPrefEnabled ? adBlockStage : .off }

    /// Brings this tab's own user content controller to the desired rule set. Safe to call any time; when a list is
    /// still compiling, the then-current desired mode is re-read when it finishes, so "off" requested meanwhile wins.
    func refreshAdBlock() {
        guard let ucc = ownedUCC else { return }
        let blocker = BrowserAdBlocker.shared
        let mode = effectiveAdBlockMode
        blocker.apply(mode, to: ucc)
        guard mode != .off, !blocker.isSettled(mode) else { return }
        blocker.getRuleList(mode) { [weak self, weak ucc] _ in
            guard let self = self, let ucc = ucc, self.ownedUCC === ucc else { return }
            BrowserAdBlocker.shared.apply(self.effectiveAdBlockMode, to: ucc)
        }
    }

    /// The global ad-block preference changed (already stored by the caller): back to the normal stage for this tab.
    func setAdBlockingEnabled(_ enabled: Bool) {
        resetAdWall()
        bookmarkThumbnailTicket += 1
        refreshAdBlock()
    }

    private func resetAdWall() {
        adWallTicket += 1
        adWallOrigin = nil
        adWallNotice = nil
        adBlockStage = .full
    }

    private static func originKey(_ url: URL?) -> String? {
        guard let url = url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return "\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    /// Called for every top-level navigation decision: older checks stop, and leaving the site that needed the
    /// reduced/off stage restores normal blocking.
    private func adWallWillNavigate(to url: URL) {
        adWallTicket += 1
        loadTicket += 1
        bookmarkThumbnailTicket += 1
        if adBlockStage != .full, Self.originKey(url) != adWallOrigin {
            resetAdWall()
            refreshAdBlock()
        }
    }

    static let adWallAuthPathWords = ["login", "log-in", "logon", "signin", "sign-in", "signup", "sign-up",
                                              "auth", "oauth", "sso", "saml", "account", "password", "passwd",
                                              "logout", "register", "verify", "captcha", "checkout", "payment"]
    static let adWallAuthHostLabels: Set<String> = ["login", "auth", "accounts", "account", "sso", "signin", "id", "secure"]
    private static let adWallAuthQueryNames: Set<String> = ["code", "token", "access_token", "id_token", "state", "ticket",
                                                            "password", "samlresponse", "saml", "sessionid", "session"]

    private static func looksLikeAuthPage(_ url: URL) -> Bool {
        if let first = url.host?.lowercased().split(separator: ".").first, adWallAuthHostLabels.contains(String(first)) { return true }
        let path = url.path.lowercased()
        if adWallAuthPathWords.contains(where: { path.contains($0) }) { return true }
        if let fragment = url.fragment?.lowercased(), fragment.contains("access_token") || fragment.contains("id_token") { return true }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           items.contains(where: { adWallAuthQueryNames.contains($0.name.lowercased()) }) { return true }
        return false
    }

    /// The page is the result of an exact, header-free GET this app can replay: never a POST/form result, an
    /// authenticated request, a media response, an authentication page, or a page already moved to another origin.
    private func adWallEligible(_ wv: WKWebView) -> Bool {
        guard webView === wv, !isShowingHome, directFallbackHost == nil, adBlockPrefEnabled, adBlockStage != .off,
              let url = wv.url, let origin = Self.originKey(url), url.user == nil, url.password == nil,
              currentMainFrameMethod == "GET", committedMediaPage == nil,
              let retry = safeRetryRequest, retry.sessionToken == sessionToken,
              Self.withoutFragment(retry.url) == Self.withoutFragment(url),
              !Self.looksLikeAuthPage(url) else { return false }
        if adBlockStage != .full, adWallOrigin != origin { return false }
        return true
    }

    /// Main-frame only, run in the app's own isolated world (page scripts cannot tamper with the check or its result).
    /// High confidence = a visible, hit-testable overlay that covers (or sits on a page-covering backdrop) AND whose
    /// short visible text both names the ad blocker and asks to disable/allow it. Hidden copy, long articles, password
    /// forms and ordinary error text do not match.
    private static let adWallDetectScript = #"""
    (() => {
      try {
        if (window.top !== window) return false;
        const vw = window.innerWidth, vh = window.innerHeight;
        if (!(vw > 200 && vh > 200)) return false;
        const named = /(ad[\s\-_]?block(er|ers|ing)?|adblock\s?plus|ublock|ads?\s*blocker|block(ing)?\s+ads|광고\s*차단|광고차단|광고\s*방지|애드\s*블록|애드블록|에드\s*블록|广告拦截|广告屏蔽|広告ブロック)/i;
        const asks = /(disable|turn\s*off|switch\s*off|deactivate|pause|white\s?list|allow\s+(ads|us|this)|해제|꺼\s*주|끄고|끄세요|꺼야|비활성|사용\s*중지|허용해|禁用|关闭|停用|無効|オフにし)/i;
        const area = r => Math.max(0, r.width) * Math.max(0, r.height);
        const vpArea = vw * vh;
        const chainOpacity = el => { let o = 1; for (let n = el, i = 0; n && i < 30; n = n.parentElement, i++) o *= parseFloat(getComputedStyle(n).opacity || '1'); return o; };
        const fixedCover = el => { let best = 0; for (let n = el, i = 0; n && n !== document.documentElement && i < 30; n = n.parentElement, i++) { if (getComputedStyle(n).position === 'fixed') best = Math.max(best, area(n.getBoundingClientRect())); } return best / vpArea; };
        const points = [[.5,.5],[.5,.3],[.5,.7],[.3,.5],[.7,.5]];
        const corners = [[.1,.1],[.9,.1],[.1,.9],[.9,.9]];
        let covered = 0;
        for (const [x, y] of corners) { const e = document.elementFromPoint(vw * x, vh * y); if (e && fixedCover(e) >= 0.6) covered++; }
        for (const [x, y] of points) {
          let el = document.elementFromPoint(vw * x, vh * y);
          for (let depth = 0; el && el !== document.body && el !== document.documentElement && depth < 14; el = el.parentElement, depth++) {
            const cs = getComputedStyle(el);
            if (!(cs.position === 'fixed' || cs.position === 'absolute' || cs.position === 'sticky')) continue;
            if (cs.display === 'none' || cs.visibility !== 'visible') continue;
            if (el.tagName === 'ARTICLE' || el.closest('article')) continue;
            const rect = el.getBoundingClientRect();
            const share = area(rect) / vpArea;
            if (share < 0.08) continue;
            if (!(share >= 0.5 || covered >= 3)) continue;
            if (chainOpacity(el) < 0.5) continue;
            if (el.querySelector('input[type=password]')) continue;
            const text = (el.innerText || '').replace(/\s+/g, ' ').trim();
            if (text.length < 20 || text.length > 1200) continue;
            if (named.test(text) && asks.test(text)) return true;
          }
        }
        return false;
      } catch (e) { return false; }
    })()
    """#

    private func detectAdWall(in wv: WKWebView) async -> Bool {
        do {
            let result = try await wv.evaluateJavaScript(Self.adWallDetectScript, contentWorld: .defaultClient)
            return (result as? Bool) == true
        } catch {
            return false
        }
    }

    /// Bounded: three checks (≈0.4 s, 2.2 s, 6.7 s after load finished) per document, each one script run.
    private static let adWallCheckGaps: [UInt64] = [400_000_000, 1_800_000_000, 4_500_000_000]

    private func scheduleAdWallChecks(for wv: WKWebView) {
        adWallTicket += 1
        let ticket = adWallTicket
        guard adWallEligible(wv), let url = wv.url else { return }
        let token = sessionToken
        let gen = generation
        Task { @MainActor [weak self, weak wv] in
            for gap in Self.adWallCheckGaps {
                try? await Task.sleep(nanoseconds: gap)
                guard let self = self, let wv = wv, self.adWallTicket == ticket, self.sessionToken == token,
                      self.generation == gen, self.webView === wv, wv.url == url, !wv.isLoading,
                      self.adWallEligible(wv) else { return }
                let hit = await self.detectAdWall(in: wv)
                guard self.adWallTicket == ticket, self.sessionToken == token, self.generation == gen,
                      self.webView === wv, wv.url == url else { return }
                if hit {
                    self.escalateAdWall(wv, url: url)
                    return
                }
            }
        }
    }

    /// One stage, one reload: normal → reduced (only if that set is materially different) → off for this tab/site.
    private func escalateAdWall(_ wv: WKWebView, url: URL) {
        guard let origin = Self.originKey(url), Self.createSafeGETRequest(for: url) != nil else { return }
        let next: BrowserAdBlockMode
        switch adBlockStage {
        case .full: next = BrowserAdBlocker.reducedIsDistinct ? .reduced : .off
        case .reduced: next = .off
        case .off: return
        }
        adWallTicket += 1
        let ticket = adWallTicket
        let gen = generation
        adWallOrigin = origin
        let token = sessionToken
        let proceed: () -> Void = { [weak self, weak wv] in
            guard let self = self, let wv = wv, self.adWallTicket == ticket, self.generation == gen,
                  self.webView === wv, self.sessionToken == token, wv.url == url, !wv.isLoading,
                  self.adWallOrigin == origin, self.adBlockPrefEnabled, !self.isShowingHome,
                  self.adWallEligible(wv) else { return }
            var stage = next
            // The reduced rules failed to compile: that would be "no rules" anyway, so say and do exactly that once.
            if stage == .reduced, BrowserAdBlocker.shared.compiledList(.reduced) == nil { stage = .off }
            self.adBlockStage = stage
            self.adWallNotice = stage == .reduced
                ? "이 사이트가 광고 차단 해제를 요구하는 안내창을 표시해, 이 탭에서만 일부 광고 차단을 줄여 한 번 다시 불러옵니다. 이 사이트를 벗어나면 원래대로 돌아갑니다."
                : "이 사이트가 광고 차단 해제를 계속 요구해, 이 탭의 이 사이트에서만 광고 차단을 잠시 끄고 한 번 다시 불러옵니다. 이 사이트를 벗어나면 원래대로 돌아가며, 전체 설정과 다른 탭은 바뀌지 않습니다."
            self.refreshAdBlock()
            self.pageStartedAt = Date()
            self.loadWhenAllowed(url, in: wv)
        }
        if next == .reduced, !BrowserAdBlocker.shared.isSettled(.reduced) {
            BrowserAdBlocker.shared.getRuleList(.reduced) { _ in proceed() }
        } else {
            proceed()
        }
    }

    // MARK: Visited Bookmark Thumbnail Extraction

    private static let bookmarkThumbnailRetryGaps: [UInt64] = [400_000_000, 1_400_000_000, 3_000_000_000]

    private static func trailingSlashTrimmedKey(_ key: String) -> String {
        guard var comps = URLComponents(string: key) else { return key }
        while comps.path.count > 1 && comps.path.hasSuffix("/") {
            comps.path.removeLast()
        }
        return comps.string ?? key
    }

    private func matchedPublicBookmarkKey(for loadedURL: URL) -> String? {
        let appearanceManager = BookmarkAppearanceManager.shared
        guard let loadedKey = appearanceManager.pageCacheKey(for: loadedURL.absoluteString),
              !Self.looksLikeAuthPage(loadedURL),
              let app = appModel else { return nil }

        var scopeKeys: [String] = []
        var seen = Set<String>()
        for bookmark in app.preferences.bookmarks {
            if let key = appearanceManager.pageCacheKey(for: bookmark.url), seen.insert(key).inserted {
                scopeKeys.append(key)
            }
        }
        if let lounge = app.lounge {
            scopeKeys.append(contentsOf: loungePromoBookmarkURLs.compactMap { appearanceManager.pageCacheKey(for: $0) })
            for thread in lounge.threads where thread.kind == .collection {
                for link in LoungeLinkPolicy.openable(thread.links) {
                    if let key = appearanceManager.pageCacheKey(for: link.url), seen.insert(key).inserted {
                        scopeKeys.append(key)
                    }
                }
            }
        }

        if let exact = scopeKeys.first(where: { $0 == loadedKey }) {
            return exact
        }
        let normalizedLoaded = Self.trailingSlashTrimmedKey(loadedKey)
        return scopeKeys.first(where: { Self.trailingSlashTrimmedKey($0) == normalizedLoaded })
    }

    private static let bookmarkThumbnailExtractScript = #"""
    const isVisible = el => {
        const r = el.getBoundingClientRect();
        return r.width > 0 && r.height > 0 && r.bottom > 0 && r.top < innerHeight && getComputedStyle(el).visibility !== 'hidden';
    };
    if (Array.from(document.querySelectorAll('input[type="password"],input[autocomplete="one-time-code"],input[autocomplete^="cc-"]')).some(isVisible)) return [];
    const urls = [];
    function add(raw) {
        if (!raw) return;
        try {
            const u = new URL(raw, document.baseURI);
            if (u.protocol === 'https:' && !urls.includes(u.href)) urls.push(u.href);
        } catch (_) {}
    }
    if (profileKind === 'model') {
        const photo = document.querySelector('#avatarPicture #getAvatar, .topProfileHeader #getAvatar');
        if (photo?.complete && photo.naturalWidth >= 24) add(photo.currentSrc || photo.src);
        return urls;
    }
    if (profileKind === 'carousel') {
        // The account header stacks the current and next photo in the same avatar button.
        const photos = Array.from(document.querySelectorAll('button img[src*="/photos/"]')).filter(img => {
            const button = img.closest('button');
            const avatar = button?.parentElement?.nextElementSibling;
            const account = document.title.split('|')[0].trim().toLowerCase();
            const box = img.getBoundingClientRect();
            return account && avatar?.textContent.trim().toLowerCase().startsWith(account) &&
                img.complete && img.naturalWidth >= 48 && box.width >= 48 && box.height >= 48 &&
                getComputedStyle(img).visibility !== 'hidden' && Number(getComputedStyle(img).opacity) > 0.5;
        });
        // On a cross-fade the later sibling is painted over the opaque base.
        const photo = photos.pop();
        if (photo) add(photo.currentSrc || photo.src);
        return urls;
    }
    const images = Array.from(document.images);
    for (const key of ['og:image', 'og:image:secure_url', 'og:image:url', 'twitter:image', 'twitter:image:src']) {
        const tag = document.querySelector('meta[property="' + key + '"],meta[name="' + key + '"]');
        if (tag) add(tag.content);
    }
    add(document.querySelector('link[rel~="image_src"]')?.href);
    add(document.querySelector('meta[itemprop="image"],meta[itemprop="thumbnailUrl"]')?.content);
    const ranked = [];
    for (const img of images) {
        if (!img.complete || img.naturalWidth < 48 || img.naturalHeight < 48) continue;
        if (img.closest('nav,footer,aside,[role="navigation"],[class*="comment"],[class*="reply"],[aria-hidden="true"]')) continue;
        const hint = [img.alt, img.className, img.id, img.parentElement?.className, img.getAttribute("data-testid")].join(' ');
        if (/favicon|wordmark|sprite|logo|tracking|banner-ad/i.test(hint)) continue;
        const profile = /profile|avatar|user[-_]?pic|channel[-_]?icon|author[-_]?photo/i.test(hint);
        const main = img.closest('article,main,[role="main"],#content,[class*="profile"],[class*="channel"]');
        if (!profile && !main) continue;
        const rect = img.getBoundingClientRect();
        if (rect.width < 32 || rect.height < 32 || getComputedStyle(img).visibility === 'hidden') continue;
        ranked.push({img, score:(profile ? 1e7 : 0) + Math.min(rect.width * rect.height, 1e6)});
    }
    ranked.sort((a,b) => b.score - a.score);
    if (ranked.length) add(ranked[0].img.currentSrc || ranked[0].img.src);
    const video = document.querySelector('main video[poster],article video[poster],video[poster]');
    if (video) add(video.poster);
    return urls.slice(0, 4);
    """#

    private func scheduleBookmarkThumbnailExtraction(for wv: WKWebView) {
        guard isOrdinaryBrowsingTab, !isShowingHome, !isUnseenPreview, webView === wv,
              let url = wv.url, let key = matchedPublicBookmarkKey(for: url) else { return }
        let manager = BookmarkAppearanceManager.shared
        let profileKind = BookmarkAppearanceManager.profilePhotoKind(for: key)
        let isKnownProfile = profileKind != nil
        guard isKnownProfile || !manager.hasFreshVisitedPagePreview(for: key) else { return }
        bookmarkThumbnailTicket += 1
        let ticket = bookmarkThumbnailTicket
        let cacheGeneration = manager.cacheGeneration
        Task { @MainActor [weak self, weak wv] in
            guard let self, let wv else { return }
            @MainActor func isCurrent() -> Bool {
                self.bookmarkThumbnailTicket == ticket && self.webView === wv && wv.url == url
                    && !self.isShowingHome && !self.isUnseenPreview && !wv.isLoading
                    && manager.cacheGeneration == cacheGeneration && self.matchedPublicBookmarkKey(for: url) == key
            }
            let config = URLSessionConfiguration.ephemeral
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.proxyConfigurations = wv.configuration.websiteDataStore.proxyConfigurations
            config.timeoutIntervalForResource = 6
            let imageSession = URLSession(configuration: config)
            defer { imageSession.invalidateAndCancel() }
            var tried = Set<String>()
            for gap in Self.bookmarkThumbnailRetryGaps {
                try? await Task.sleep(nanoseconds: gap)
                if !isKnownProfile, manager.hasFreshVisitedPagePreview(for: key) { return }
                if !isCurrent() { continue }
                let urls: [String] = await withCheckedContinuation { continuation in
                    wv.callAsyncJavaScript(Self.bookmarkThumbnailExtractScript, arguments: ["profileKind": profileKind ?? ""], in: nil, in: .defaultClient) { result in
                        continuation.resume(returning: (try? result.get()) as? [String] ?? [])
                    }
                }
                guard isCurrent() else { continue }
                for candidate in urls where tried.insert(candidate).inserted {
                    guard isCurrent() else { return }
                    if let data = await manager.visitedPreviewData(from: candidate, pageURL: url, session: imageSession),
                       isCurrent(), manager.decodeAndStoreVisitedPagePreview(imageData: data,
                           forBookmarkKey: key, expectedGeneration: cacheGeneration) { return }
                }
            }
        }
    }

    /// Label of the tab strip: page title, else host, else a blank tab.
    var tabTitle: String {
        if isShowingHome { return "새 탭" }
        if !pageTitle.isEmpty { return pageTitle }
        if let host = currentURL?.host ?? URL(string: address)?.host ?? pendingURL?.host, !host.isEmpty { return host }
        return "새 탭"
    }

    /// Another tab (or nothing) became the active one. The page, history and candidates stay as they are; only
    /// automatic recovery that was prepared while this tab was active is dropped (it must not reload a hidden page).
    func didDeactivate() {
        activationEpoch += 1
        cancelPendingAutoLoginCheck()
        BrowserScreenshotManager.shared.cancelCapture(for: self)
        BrowserAdHideManager.shared.cancel(for: self, reapply: true)
        cancelScheduledRecovery()
    }

    /// The tab became visible (also called each time the browser screen appears; the activation epoch only changes
    /// in `didDeactivate`, so re-showing the same tab never drops its own pending recovery).
    func activate() {
        previewState = .none
        previewsInOverview = false
        hasBeenPresented = true
        let wasUnseen = isUnseenPreview
        isUnseenPreview = false
        previewSource = nil
        startUp()
        if wasUnseen { showUnseenPreview() }
        else if let webView, previewPageReady {
            scheduleBookmarkThumbnailExtraction(for: webView)
            scheduleAutoLoginAfterPageReady(for: webView)
        }
    }

    /// 아직 보지 않은 탭을 선택·화면 이동 없이 보통 탭과 같은 방식으로 불러온다.
    func loadForOverviewPreview() {
        guard previewsInOverview, !hasStartedUp, webView == nil, let url = pendingURL else { return }
        previewsInOverview = false
        previewSource = (url, pageTitle, pendingRoute, restoresOnActivate, restoredBackURLs, restoredForwardURLs)
        isUnseenPreview = true
        previewState = .loading
        startUp()
    }

    /// 미리보기로 불러 둔 페이지를 처음 보일 때 미뤄 둔 일을 한다.
    private func showUnseenPreview() {
        guard let webView else { return }
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        guard popupCommittedURL != nil else { return }   // 아직 열리는 중이면 didCommit 이 기록한다.
        recordVisitIfNeeded(for: webView.url, title: webView.title ?? pageTitle)
        if previewPageReady {
            scheduleBookmarkThumbnailExtraction(for: webView)
            scheduleAutoLoginAfterPageReady(for: webView)
        }
    }

    /// 화면에 띄울 수 없는 응답(파일 저장)은 보기 전 상태로 되돌린다. 탭을 고르면 보통 탭처럼 연다.
    private func revertUnseenPreview(preservingTitle titleOverride: String? = nil) {
        guard let source = previewSource else { return }
        teardown()
        isUnseenPreview = false
        restoreDeferred(
            source.url,
            title: titleOverride ?? source.title,
            backURLs: source.backURLs,
            forwardURLs: source.forwardURLs
        )
        // 연결 방식 변경 뒤의 탭은 물려받은 경로와 선택 시 여는 방식을 그대로 돌려놓는다.
        restoresOnActivate = source.restores
        pendingRoute = source.route
    }

    /// Reclaims a preview-only WKWebView after its overview thumbnail was committed, keeping deferred GET navigation, title, route, and tabID.
    func reclaimAfterOverviewThumbnail() {
        guard canReclaimAfterOverviewThumbnail, let source = previewSource else { return }
        let liveTitle = (webView?.title?.isEmpty == false ? webView?.title : nil)
            ?? (pageTitle.isEmpty ? nil : pageTitle)
            ?? source.title
        revertUnseenPreview(preservingTitle: liveTitle)
        previewsInOverview = false
        previewState = .none
        lastError = nil
    }

    private func startUp() {
        wanted = true
        if !hasStartedUp {
            hasStartedUp = true
            if let pending = pendingURL {
                isShowingHome = false
                if restoresOnActivate {
                    restoresOnActivate = false
                    open(pending.absoluteString, clearingRestoredForward: false)
                } else {
                    prepare()
                }
            } else if skipStartPage {
                isShowingHome = true
                prepare()
            } else {
                let start = appModel?.preferences.startPage(for: startTarget)
                if start?.mode == .customURL, let custom = start?.url, !custom.isEmpty {
                    isShowingHome = false
                    prepare()
                    open(custom)
                } else {
                    isShowingHome = true
                    prepare()
                }
            }
        } else {
            // Tab switch: preserve current state (page, session, or home)
            prepare()
        }
    }

    /// Remembers a saved page without creating a view or loading anything (see `activate`).
    func restoreDeferred(_ url: URL, title: String, backURLs: [URL] = [], forwardURLs: [URL] = []) {
        pendingURL = url
        restoredBackURLs = backURLs
        restoredForwardURLs = forwardURLs
        address = url.absoluteString
        pageTitle = title
        isShowingHome = false
        restoresOnActivate = true
        syncHistoryState()
    }

    private static func isNaverMapPCWithLocationQuery(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "map.naver.com",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return false
        }
        let path = components.path
        guard path == "/p" || path == "/p/" || path.hasPrefix("/p/") else {
            return false
        }
        let queryNames = Set(queryItems.map { $0.name.lowercased() })
        return queryNames.contains("lat") && queryNames.contains("lng")
    }

    /// What a normal quit saves for this tab. nil = left out: a project (SAW) tab, a form / POST result, or an
    /// address that is not an ordinary http(s) page.
    var sessionEntry: BrowserSession.Tab? {
        guard sawProjectID == nil else { return nil }
        if isShowingHome { return BrowserSession.Tab() }
        // `address` covers the moment between handing a URL to a new view and the view reporting it.
        guard currentMainFrameMethod == "GET",
              let url = currentURL ?? pendingURL ?? lastMainFrameURL ?? URL(string: address) else { return nil }
        let backURLs: [String]
        let forwardURLs: [String]
        if let wv = webView {
            if wv.configuration.websiteDataStore.isPersistent {
                backURLs = restoredBackURLs.map(\.absoluteString) + wv.backForwardList.backList.map(\.url.absoluteString)
                forwardURLs = wv.backForwardList.forwardList.map(\.url.absoluteString) + restoredForwardURLs.map(\.absoluteString)
            } else {
                backURLs = []
                forwardURLs = []
            }
        } else {
            backURLs = restoredBackURLs.map(\.absoluteString)
            forwardURLs = restoredForwardURLs.map(\.absoluteString)
        }
        if Self.isNaverMapPCWithLocationQuery(url) {
            return BrowserSessionStore.safeTab("https://map.naver.com/p", title: "")
        }
        return BrowserSessionStore.safeTab(url.absoluteString, title: pageTitle, backURLs: backURLs, forwardURLs: forwardURLs)
    }

    /// Builds the WebView only once the session store exists with the current connection policy applied.
    func prepare() {
        guard wanted, let app = appModel, webView == nil else { return }
        if blockedSubscription == nil { setupBlockedSubscription() }
        let route = pendingRoute ?? app.route(forHost: pendingURL?.host)
        let manager: ConnectionManager? = route == .assist ? app.prepareAssistRoute() : nil
        if let manager, !manager.isReady {
            // Fail closed: a page that needs the assist route never opens on the system connection instead.
            if manager === app.connection {
                postPendingNotice(manager.isStarting ? "HTTPS 연결 도움을 준비하는 중입니다. 준비되면 페이지가 열립니다."
                    : "HTTPS 연결 도움이 준비되지 않았습니다. 맨 위 'HTTPS 연결 도움' 옆 상태를 확인해 주세요.")
            } else {
                postPendingNotice(manager.isStarting ? "이 사이트용 HTTPS 연결 도움을 준비하는 중입니다. 준비되면 페이지가 열립니다."
                    : "이 사이트용 HTTPS 연결 도움이 준비되지 않아 페이지를 열지 않았습니다. 주소창 옆 연결 메뉴에서 다시 시작해 주세요.")
            }
            return
        }
        var proxy: ProxyConfiguration?
        if route == .assist {
            guard let configured = manager?.webProxyConfiguration() else {
                postPendingNotice("HTTPS 연결 도움 설정을 확인하지 못해 페이지를 열지 않았습니다.")
                return
            }
            proxy = configured
        }
        if app.session.isClearing {
            postPendingNotice("세션을 지우는 중입니다. 끝나면 페이지가 열립니다.")
            app.session.whenClearFinished { [weak self] in self?.prepare() }
            return
        }
        notice = nil
        recoveryInProgress = false
        let mode: Int? = manager?.generation
        let primary = app.isPrimaryRoute(route)
        let store: WKWebsiteDataStore
        if primary {
            if app.session.hasPrimaryStore && app.session.proxyGeneration != mode {
                // A store keeps the connection path it was created with: never reuse it under another mode. Other tabs
                // still hold views on that store, so they are reset first. The store is only detached, never wiped: the
                // fixed-identifier persistent store (and its cookies) is reopened below under the new connection policy.
                app.teardownOtherTabs(usingPrimaryStore: true, except: self)
                app.session.detachConnectionStore()
            }
            store = app.session.ensureStore(proxy: proxy, generation: mode)
        } else {
            if app.session.alternateStore != nil && app.session.alternateProxyGeneration != mode {
                app.teardownOtherTabs(usingPrimaryStore: false, except: self)
                app.session.detachAlternateStore()
            }
            store = app.session.ensureAlternateStore(proxy: proxy, generation: mode)
        }
        pendingRoute = nil
        sessionToken += 1
        safeRetryRequest = nil
        lastMainFrameURL = nil
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        // Ordinary tabs receive popup requests in the UI delegate so the user can authorize them.
        config.preferences = WKPreferences()
        config.preferences.javaScriptCanOpenWindowsAutomatically = onOpenSAWPopup == nil
        config.preferences.isElementFullscreenEnabled = true
        app.extensions.attach(to: config)
        installDiscovery(into: config)
        Self.installAliExpressSearchPatch(into: config)
        PageAudioController.shared.prepareConfiguration(config)
        ScrollGestureWeb.prepare(config)
        let wv = LinkMenuWebView(frame: .zero, configuration: config)
        wv.customUserAgent = app.mobileMode(for: tabID)?.profile.userAgent ?? SessionManager.userAgent
        applyMobileEmulation(app.mobileMode(for: tabID))
        install(wv, mode: mode, route: route, primary: primary)
        // A new view starts at the normal stage; rules go onto this tab's own controller before its first load.
        resetAdWall()
        bookmarkThumbnailTicket += 1
        refreshAdBlock()
        if let url = pendingURL {
            let asDownload = pendingAsDownload
            pendingURL = nil
            pendingAsDownload = false
            loadWhenAllowed(url, in: wv, asDownload: asDownload)
        }
    }

    /// Gives `config` this tab's own user content controller: discovery script plus a message handler that targets
    /// this model only. Never registers on a controller another tab uses (a duplicate name would raise, and closing
    /// one tab would remove the other's handler).
    /// `existing` is the controller of an already running view that this tab takes over (`adoptLiveView`).
    private func installDiscovery(into config: WKWebViewConfiguration, existing: WKUserContentController? = nil) {
        ownedUCC = nil
        if let source = MediaDiscovery.scriptSource() {
            // Isolated world: page scripts can neither see nor call the handler.
            let world = WKContentWorld.world(name: MediaDiscovery.worldName)
            let ucc = existing ?? WKUserContentController()
            ucc.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
            ucc.add(MediaScriptHandler(model: self, sessionToken: sessionToken), contentWorld: world,
                    name: MediaDiscovery.handlerName)
            ucc.addUserScript(YouTubeLink.dragScript)
            ucc.addUserScript(YouTubeLink.disableCaptionsScript)
            installLinkMenuCapture(into: ucc)
            AutoShorts.install(into: ucc, model: self)
            BrowserGeolocationCoordinator.install(into: ucc, model: self, sessionToken: sessionToken)
            CommentSuggestions.install(into: ucc, model: self, sessionToken: sessionToken)
            config.userContentController = ucc
            ownedUCC = ucc
            discoveryProblem = nil
        } else {
            let ucc = existing ?? WKUserContentController()
            ucc.addUserScript(YouTubeLink.dragScript)
            ucc.addUserScript(YouTubeLink.disableCaptionsScript)
            installLinkMenuCapture(into: ucc)
            AutoShorts.install(into: ucc, model: self)
            BrowserGeolocationCoordinator.install(into: ucc, model: self, sessionToken: sessionToken)
            CommentSuggestions.install(into: ucc, model: self, sessionToken: sessionToken)
            config.userContentController = ucc
            discoveryProblem = "영상 찾기 기능을 불러오지 못했습니다. '현재 페이지 분석'은 그대로 쓸 수 있습니다."
        }
    }

    /// Updates this tab's `customUserAgent` and per-tab `.page` world document-start mobile emulation script
    /// without disturbing any existing user scripts (media discovery, link menu, extensions, etc.).
    func applyMobileEmulation(_ mode: TabMobileMode?) {
        let targetUA = mode?.profile.userAgent ?? SessionManager.userAgent
        if let wv = webView, wv.customUserAgent != targetUA {
            wv.customUserAgent = targetUA
        }
        guard let ucc = ownedUCC else {
            mobileEmulationScript = nil
            return
        }
        if let existing = mobileEmulationScript {
            let preserved = ucc.userScripts.filter { $0 !== existing }
            ucc.removeAllUserScripts()
            for script in preserved {
                ucc.addUserScript(script)
            }
            mobileEmulationScript = nil
        }
        if let mode {
            let script = WKUserScript(
                source: mode.emulationScriptSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            )
            mobileEmulationScript = script
            ucc.addUserScript(script)
        }
    }

    /// Fix zero-size lazy-load placeholder div in AliExpress search bundle that causes offscreen image translation
    private static func installAliExpressSearchPatch(into config: WKWebViewConfiguration) {
        let scriptSource = """
        if ((location.hostname === "ko.aliexpress.com" || location.hostname === "www.aliexpress.com") && location.pathname.startsWith("/w/")) {
            const sheet = new CSSStyleSheet();
            sheet.replaceSync('.search-card-item [class*="images--imageWindow--"] > .lazy-load { flex: 0 0 100% !important; height: 100% !important; }');
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
        }
        """
        let world = WKContentWorld.world(name: MediaDiscovery.worldName)
        let userScript = WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world)
        config.userContentController.addUserScript(userScript)
    }

    /// Right-click target capture (isolated world, all frames): the exact link of each trusted `contextmenu` event is
    /// reported before WebKit opens its native menu. Only this tab's own controller carries the handler.
    private func installLinkMenuCapture(into ucc: WKUserContentController) {
        SiteCredentialCapture.install(into: ucc, model: self)
        ucc.addUserScript(LinkMenuCapture.script)
        ucc.add(LinkMenuHandler(model: self, sessionToken: sessionToken), contentWorld: LinkMenuCapture.world,
                name: LinkMenuCapture.handlerName)
    }

    /// Schemes that belong to the page/browser payload rather than an installed app's own protocol. Magnet links keep
    /// their dedicated download path and are deliberately not forwarded to a generic app launcher.
    private static let nonAppURLSchemes: Set<String> = [
        "http", "https", "ws", "wss", "ftp", "ftps", "file", "data", "blob", "javascript", "about", "magnet"
    ]

    /// True when the URL names an installed application's own protocol (`kakaoopen://`, `slack://`, ...). This is
    /// deliberately a protocol check, not a site or app allow-list.
    private static func isExternalAppURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme.range(of: "^[a-z][a-z0-9+.-]*$", options: .regularExpression) != nil,
              url.user == nil, url.password == nil,
              !nonAppURLSchemes.contains(scheme) else { return false }
        return true
    }

    /// Claims the single launch for one app URL. A click that WebKit also reports as a navigation (and repeated
    /// `location.href` writes before a redirect settles) must not open the same app twice.
    private func claimExternalAppLaunch(_ url: URL) -> Bool {
        let key = url.absoluteString
        guard !externalAppLaunchInFlight.contains(key) else { return false }
        if let last = lastExternalAppLaunch, last.url == key,
           Date().timeIntervalSince(last.at) < 1 {
            return false
        }
        externalAppLaunchInFlight.insert(key)
        lastExternalAppLaunch = (url: key, at: Date())
        return true
    }

    private func finishExternalAppLaunch(_ url: URL) {
        externalAppLaunchInFlight.remove(url.absoluteString)
    }

    /// The shared entry point for every app-specific URL a page can start: an anchor click (LinkMenuCapture),
    /// `location.href = "scheme://..."`, a redirect, a new-window request or a sub-frame navigation. Returns true when
    /// the request was consumed (launched, rejected as an internal app URL, or reported as unavailable); false means
    /// the URL is not an app URL and the caller keeps its existing scheme handling.
    private func openExternalAppURL(_ url: URL, page: URL?, committed: URL?) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme.range(of: "^[a-z][a-z0-9+.-]*$", options: .regularExpression) != nil,
              url.absoluteString.count <= 4096 else { return false }
        guard let page, (page.scheme?.lowercased() == "http" || page.scheme?.lowercased() == "https"),
              let committed, (committed.scheme?.lowercased() == "http" || committed.scheme?.lowercased() == "https") else {
            // A custom scheme must not escape through a page that is no longer a regular web document.
            return true
        }
        guard sawProjectID == nil,
              let app = appModel, app.browser === self, app.selectedTab == .browser,
              let window = webView?.window, window.isVisible else {
            // A background tab, a project tab or a hidden view must not launch an app on the user's behalf.
            return true
        }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           components.scheme?.lowercased() == "claude",
           components.host?.lowercased() == "login",
           components.path == "/google-auth" || components.path == "/google-auth/" {
            return true
        }
        guard let applicationURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            lastError = "이 Mac에 ‘\(scheme)’ 주소를 열 앱이 설치되어 있지 않아 실행하지 못했습니다."
            return true
        }
        let standardizedAppURL = applicationURL.standardizedFileURL
        let myBundleURL = Bundle.main.bundleURL.standardizedFileURL
        if standardizedAppURL == myBundleURL { return true }
        let targetBundleID = Bundle(url: standardizedAppURL)?.bundleIdentifier
        if targetBundleID == Bundle.main.bundleIdentifier { return true }
        guard claimExternalAppLaunch(url) else { return true }

        lastError = nil
        let token = sessionToken
        let capturedGen = self.generation
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([url], withApplicationAt: standardizedAppURL, configuration: config) { [weak self] _, error in
            DispatchQueue.main.async {
                self?.finishExternalAppLaunch(url)
                guard let self = self, error != nil else { return }
                guard self.sessionToken == token, self.generation == capturedGen else { return }
                self.lastError = "요청한 외부 앱을 실행하는 중 오류가 발생했습니다."
            }
        }
        return true
    }

    /// Only the isolated link-menu world of the current view of this tab may report; the payload is re-validated.
    func receiveLinkMenuMessage(_ message: WKScriptMessage, sessionToken token: Int) {
        guard token == sessionToken, let wv = webView as? LinkMenuWebView, message.webView === wv,
              message.world.name == LinkMenuCapture.worldName,
              let body = message.body as? [String: Any] else { return }
        if (body["kind"] as? String) == "claudeManualAuthClick" {
            guard message.frameInfo.isMainFrame,
                  let frameURL = message.frameInfo.request.url,
                  isPermittedClaudeAuthSource(frameURL),
                  sawProjectID == nil,
                  let app = appModel,
                  app.browser === self,
                  app.selectedTab == .browser,
                  let window = wv.window,
                  window.isVisible,
                  let committed = popupCommittedURL,
                  isPermittedClaudeAuthSource(committed),
                  let page = wv.url,
                  isPermittedClaudeAuthSource(page) else { return }

            let origin = message.frameInfo.securityOrigin
            guard origin.protocol.lowercased() == "https",
                  origin.host.lowercased() == "claude.ai",
                  origin.port == 0 || origin.port == 443 else { return }

            claudeManualAuthGrant = ClaudeManualAuthGrant(
                sessionToken: token,
                generation: self.generation,
                committedURL: committed,
                timestamp: .now
            )
            return
        }
        if (body["kind"] as? String) == "magnetClick" {
            // A trusted click on a magnet link of the visible main-browser tab: the only way a page starts a torrent.
            guard sawProjectID == nil,
                  let app = appModel,
                  app.browser === self,
                  app.selectedTab == .browser,
                  let window = wv.window,
                  window.isVisible,
                  let link = body["link"] as? String,
                  TorrentMagnet.looksLikeMagnetInput(link),
                  let page = wv.url,
                  let pageScheme = page.scheme?.lowercased(),
                  pageScheme == "http" || pageScheme == "https",
                  let pageHost = page.host?.lowercased(),
                  let committed = popupCommittedURL,
                  committed.scheme?.lowercased() == pageScheme,
                  committed.host?.lowercased() == pageHost,
                  message.frameInfo.securityOrigin.protocol == pageScheme,
                  message.frameInfo.securityOrigin.host.lowercased() == pageHost else { return }

            lastError = nil
            switch app.startMagnetDownload(link) {
            case .enqueued, .retried, .alreadyActive:
                notice = nil
            case .invalid(let reason), .failed(let reason):
                notice = reason
            }
            return
        }
        if (body["kind"] as? String) == "externalAppClick" {
            guard sawProjectID == nil,
                  let app = appModel,
                  app.browser === self,
                  app.selectedTab == .browser,
                  let window = wv.window,
                  window.isVisible,
                  let committed = popupCommittedURL,
                  let page = wv.url,
                  let raw = body["link"] as? String, raw.count <= 4096,
                  let targetURL = URL(string: raw),
                  targetURL.user == nil, targetURL.password == nil else { return }

            if let components = URLComponents(url: targetURL, resolvingAgainstBaseURL: false) {
                let parsedScheme = components.scheme?.lowercased()
                let parsedHost = components.host?.lowercased()
                let parsedPath = components.path
                if parsedScheme == "claude" && parsedHost == "login" && (parsedPath == "/google-auth" || parsedPath == "/google-auth/") {
                    return
                }
            }

            guard let pageScheme = page.scheme?.lowercased(),
                  (pageScheme == "http" || pageScheme == "https"),
                  let pageHost = page.host?.lowercased(),
                  let committedScheme = committed.scheme?.lowercased(),
                  (committedScheme == "http" || committedScheme == "https"),
                  let committedHost = committed.host?.lowercased() else { return }

            let origin = message.frameInfo.securityOrigin
            guard (origin.protocol == "http" || origin.protocol == "https"),
                  !origin.host.isEmpty,
                  pageScheme == origin.protocol,
                  pageHost == origin.host.lowercased(),
                  committedScheme == origin.protocol,
                  committedHost == origin.host.lowercased() else { return }

            guard openExternalAppURL(targetURL, page: page, committed: committed) else { return }
        }
        var link: String? = nil
        if let raw = body["link"] as? String, raw.count <= 4096 { link = raw }
        let hasImage = (body["hasImage"] as? Bool) ?? false
        let imageX = (body["imageX"] as? NSNumber)?.doubleValue
        let imageY = (body["imageY"] as? NSNumber)?.doubleValue
        var imageSrc: String? = nil
        if let rawSrc = body["imageSrc"] as? String, rawSrc.count <= 2048 { imageSrc = rawSrc }
        guard let ms = (body["time"] as? NSNumber)?.doubleValue, ms.isFinite else { return }
        wv.receiveLinkCapture(link, page: body["page"] as? String, eventTime: ms / 1000,
                              origin: message.frameInfo.securityOrigin,
                              hasImage: hasImage, imageX: imageX, imageY: imageY, imageSrc: imageSrc)
    }

    /// AutoShorts state queries from the main frame on YouTube.
    func receiveAutoShortsMessage(_ message: WKScriptMessage) {
        guard AutoShorts.isBundledInHTT else { return }
        guard message.frameInfo.isMainFrame else { return }
        guard let wv = webView, message.webView === wv else { return }
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        if type == "getState" {
            let enabled = AutoShorts.isEnabled
            wv.evaluateJavaScript("window.__htdAutoShorts?.setEnabled(\(enabled));", completionHandler: nil)
            wv.evaluateJavaScript(AutoShorts.adSkipStateJS(AutoShorts.isAdSkipEnabled), completionHandler: nil)
        }
    }

    /// Follows decisions made in any tab of the same origin; updates the menu revision and reloads only tabs of
    /// the changed origin that already requested location on a safe GET page.
    private func observeLocationDecisionChanges() {
        guard locationDecisionObserver == nil else { return }
        locationDecisionObserver = NotificationCenter.default.addObserver(
            forName: .siteLocationDecisionDidChange, object: nil, queue: .main
        ) { [weak self] notification in
            let changedStorageKey = notification.userInfo?["storageKey"] as? String
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.locationRevision += 1
                guard let changedStorageKey,
                      !self.isShowingHome,
                      self.locationRequestedGeneration == self.generation,
                      let origin = self.locationOrigin,
                      origin.scheme == "https",
                      origin.storageKey == changedStorageKey,
                      let wv = self.webView,
                      let liveURL = wv.url,
                      SiteLocationPolicy.origin(for: liveURL) == origin else { return }
                self.cancelPendingLocationPermissionSheet()
                self.geolocationCoordinator.cancelAll(reasonCode: 3, message: "Location policy changed.")
                guard self.currentMainFrameMethod == "GET",
                      Self.createSafeGETRequest(for: liveURL) != nil else {
                    self.stopLocationRequestAfterUnrefreshableChange()
                    return
                }
                wv.reload()
            }
        }
    }

    private func install(_ wv: WKWebView, mode: Int?, route: BrowsingRoute, primary: Bool) {
        observeLocationDecisionChanges()
        popupCommittedURL = nil
        lastRecordedVisitURL = nil
        viewRoute = route
        usesPrimaryStore = primary
        wv.customUserAgent = appModel?.mobileMode(for: tabID)?.profile.userAgent ?? SessionManager.userAgent
        (wv as? LinkMenuWebView)?.owner = self
        wv.navigationDelegate = self
        wv.uiDelegate = self
        viewMode = mode
        observe(wv)
        webView = wv
        PageAudioController.shared.register(webView: wv, model: self)
        previewPageReady = false
        if isUnseenPreview { wv.setAllMediaPlaybackSuspended(true, completionHandler: nil) }
        newDocument()
    }

    private var policyTicket = 0

    /// With connection assist on, navigation starts only after the helper confirmed the site policy; a failed or
    /// late confirmation leaves the page unopened with the reason shown (no direct fallback).
    private func loadWhenAllowed(_ url: URL, in wv: WKWebView, asDownload: Bool = false) {
        // The first navigation waits (the compile always ends, with or without a list) until the desired rule list is
        // installed, so it is never started unprotected; the mode is re-read when the wait is over.
        loadTicket += 1
        let loadTick = loadTicket
        let mode = effectiveAdBlockMode
        if mode != .off, !BrowserAdBlocker.shared.isSettled(mode) {
            let token = sessionToken
            BrowserAdBlocker.shared.getRuleList(mode) { [weak self, weak wv] _ in
                guard let self = self, let wv = wv, self.webView === wv, self.sessionToken == token,
                      self.loadTicket == loadTick else { return }
                self.refreshAdBlock()
                self.startLoadWhenAllowed(url, in: wv, loadTick: loadTick, asDownload: asDownload)
            }
            return
        }
        startLoadWhenAllowed(url, in: wv, loadTick: loadTick, asDownload: asDownload)
    }

    private func startLoadWhenAllowed(_ url: URL, in wv: WKWebView, loadTick: Int, asDownload: Bool = false) {
        guard let connection = routeConnection, connection.enabled else {
            startLoad(URLRequest(url: url), in: wv, asDownload: asDownload)
            return
        }
        if connection.autoAllowPublicConfirmed {
            notice = nil
            pageStartedAt = Date()
            startLoad(URLRequest(url: url), in: wv, asDownload: asDownload)
            return
        }
        policyTicket += 1
        let ticket = policyTicket
        recoveryInProgress = false
        postPendingNotice("연결 도움에 이 사이트 허용을 적용하는 중...")
        connection.awaitPolicyApplied { [weak self] problem in
            guard let self = self, self.policyTicket == ticket, self.loadTicket == loadTick, self.webView === wv else { return }
            self.notice = nil
            if let problem = problem {
                self.lastError = "페이지를 열지 않았습니다: " + problem
                return
            }
            self.pageStartedAt = Date()
            self.startLoad(URLRequest(url: url), in: wv, asDownload: asDownload)
        }
    }

        /// Same request either way; a link with the HTML `download` attribute is saved instead of displayed (it was already
    /// cancelled and replayed here for the connection policy, which would otherwise drop that intent).
    private func startLoad(_ request: URLRequest, in wv: WKWebView, asDownload: Bool) {
        // 아직 보지 않은 미리보기에서는 경로 전환·다시 보내기를 거친 저장 요청도 시작하지 않는다.
        if asDownload && isUnseenPreview {
            failPreview("파일 내려받기 주소는 미리보기를 만들지 않습니다", retryable: false)
            return
        }
        guard asDownload, let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            wv.load(Self.youTubeEmbedReferer(request))
            return
        }
        wv.startDownload(using: request) { [weak self] download in
            Task { @MainActor in
                if let app = self?.appModel { app.fileDownloads.adopt(download) } else { download.cancel { _ in } }
            }
        }
    }

/// "허용 후 다시 시도" in the browser: allows exactly the listed hosts (refused as not_allowed for this browser
    /// since the current page started loading), waits for the helper's acknowledgement, then reloads the page.
    func allowBlockedAndReload(_ list: [String]) {
        guard let connection = routeConnection, connection.enabled, connection.isReady,
              let wv = webView, !recoveryInProgress else { return }
        let needed = list.filter { !connection.covers(host: $0) }
        let sent = connection.allowExactHosts(needed)
        guard sent.count == needed.count else {
            lastError = "차단 기록이 바뀌어 일부 주소를 허용하지 않았습니다. 페이지를 새로 고친 뒤 다시 확인해 주세요."
            return
        }
        policyTicket += 1
        let ticket = policyTicket
        recoveryInProgress = true
        postPendingNotice("선택한 주소의 허용을 적용하는 중...")
        connection.awaitPolicyApplied { [weak self] problem in
            guard let self = self, self.policyTicket == ticket, self.webView === wv else { return }
            self.recoveryInProgress = false
            self.notice = nil
            if let problem = problem {
                self.lastError = "허용을 적용하지 못해 다시 불러오지 않았습니다: " + problem
                return
            }
            self.lastError = nil
            self.pageStartedAt = Date()
            if let safeReq = self.safeRetryRequest, self.currentMainFrameMethod == "GET" {
                wv.load(Self.youTubeEmbedReferer(safeReq.request))
            } else if wv.url != nil {
                wv.reload()
            } else if let url = self.currentURL ?? URL(string: self.address) {
                wv.load(URLRequest(url: url))
            }
        }
    }

    func setupBlockedSubscription() {
        guard let app = appModel else {
            blockedSubscription = nil
            return
        }
        guard blockedSubscription == nil else { return }
        blockedSubscription = app.connection.$blocked
            .merge(with: app.browsingConnection.$blocked)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] blocked in
                self?.handleBlockedUpdate(blocked)
            }
    }

    private func startNewLogicalAttempt() {
        adWallTicket += 1
        loadTicket += 1
        logicalAttemptId += 1
        attemptRoundsUsed = 0
        attemptAllowedHosts.removeAll()
        recoveryProblem = nil
        isAutoReloading = false
        safeRetryRequest = nil
        chainOriginHost = nil
        lastMainFrameURL = nil
        currentNavigation = nil
        clearDirectRetryOffer()
        cancelScheduledRecovery()
    }

    private func clearDirectRetryOffer() {
        directRetryBinding = nil
        if directRetryOffer != nil {
            directRetryOffer = nil
            modeNotice = nil   // the offer's own explanation must not outlive its button
        }
    }

    func cancelScheduledRecovery() {
        scheduledRecoveryTask?.cancel()
        scheduledRecoveryTask = nil
        activeRecoveryTicket += 1
        recoveryInProgress = false
        recoveryStatus = nil
        isAutoReloading = false
    }

    func stopLoading() {
        recoveryEnabled = false
        stopEpoch += 1
        cancelScheduledRecovery()
        policyTicket += 1
        loadTicket += 1
        adWallTicket += 1
        bookmarkThumbnailTicket += 1
        currentNavigation = nil
        safeRetryRequest = nil
        clearDirectRetryOffer()
        isAutoReloading = false
        webView?.stopLoading()
        isLoading = false
        notice = nil
    }

    func reload() {
        pendingAutoLogin = nil
        startNewLogicalAttempt()
        recoveryEnabled = true
        webView?.reload()
    }

    /// Toolbar, Cmd+Left, Cmd+[ and mouse button 3 all end here and use the current WKWebView's own history; the
    /// published flags are only a mirror, so the live view decides (they can lag behind SPA/pushState changes).
    @discardableResult
    func goBack() -> Bool {
        if let wv = webView, wv.canGoBack {
            pendingAutoLogin = nil
            startNewLogicalAttempt()
            recoveryEnabled = true
            wv.goBack()
            return true
        }
        guard !restoredBackURLs.isEmpty else {
            syncHistoryState()
            return false
        }
        let wvForwardURLs = webView?.backForwardList.forwardList.map(\.url) ?? []
        let target = restoredBackURLs.removeLast()
        var prepended: [URL] = []
        if let current = currentURL ?? pendingURL {
            prepended.append(current)
        }
        prepended.append(contentsOf: wvForwardURLs)
        if !prepended.isEmpty {
            restoredForwardURLs.insert(contentsOf: prepended, at: 0)
        }
        openRestoredHistoryURL(target)
        syncHistoryState()
        return true
    }

    @discardableResult
    func goForward() -> Bool {
        if let wv = webView, wv.canGoForward {
            pendingAutoLogin = nil
            startNewLogicalAttempt()
            recoveryEnabled = true
            wv.goForward()
            return true
        }
        guard !restoredForwardURLs.isEmpty else {
            syncHistoryState()
            return false
        }
        let wvBackURLs = webView?.backForwardList.backList.map(\.url) ?? []
        let target = restoredForwardURLs.removeFirst()
        restoredBackURLs.append(contentsOf: wvBackURLs)
        if let current = currentURL ?? pendingURL {
            restoredBackURLs.append(current)
        }
        openRestoredHistoryURL(target)
        syncHistoryState()
        return true
    }

    private func openRestoredHistoryURL(_ url: URL) {
        pendingAutoLogin = nil
        startNewLogicalAttempt()
        recoveryEnabled = true
        authorizedPlannerReportURL = nil
        authorizedExternalHTMLURL = nil
        if !isUnseenPreview { hasBeenPresented = true }
        let route = routeForAddressEntry(url)
        let routeChanged = webView != nil && route != viewRoute
        rebuildView(route: route, url: url, preservingRestoredHistory: true, showRouteNotice: routeChanged)
    }

    private func syncHistoryState() {
        canGoBack = (webView?.canGoBack ?? false) || !restoredBackURLs.isEmpty
        canGoForward = (webView?.canGoForward ?? false) || !restoredForwardURLs.isEmpty
    }

    /// Hosts this page itself validated natively: its main document, embedded frames and media candidates.
    private func ownValidatedHosts() -> Set<String> {
        var hosts = Set<String>()
        func add(_ host: String?) {
            if let h = host?.lowercased(), !h.isEmpty { hosts.insert(h) }
        }
        add(currentURL?.host)
        add(webView?.url?.host)
        add(lastMainFrameURL?.host)
        for c in candidates {
            add(c.url?.host)
            add(c.pageURL.host)
            add(c.frameURL?.host)
            add(c.frameHost)
        }
        for frame in reportingFrames {
            add(frame.request.url?.host)
            add(frame.securityOrigin.host)
        }
        return hosts
    }

    /// The shared browser client tag ("web") cannot prove which tab caused a refusal. With one live page the refusals
    /// are this page's; with several, only hosts this page itself validated are attributed to it, the rest are left
    /// refused (never allowed on a guess).
    private func attributable(_ allowable: [String]) -> (ok: [String], unattributed: [String]) {
        guard let app = appModel, app.liveTabCount > 1 else { return (allowable, []) }
        let own = ownValidatedHosts()
        return (allowable.filter { own.contains($0) }, allowable.filter { !own.contains($0) })
    }

    private func handleBlockedUpdate(_ blocked: [ConnectionManager.BlockedHost]) {
        guard let connection = routeConnection, connection.enabled, connection.isReady else { return }
        if connection.autoAllowPublicConfirmed {
            // Under approved automatic public policy, authenticated public requests succeed directly
            // in the helper; no auto-reload loop or multi-tab attribution warning needed.
            return
        }
        guard recoveryEnabled, wanted, !isShowingHome, webView != nil else { return }
        // Only the tab the user is looking at recovers by itself; a background page keeps its state untouched.
        guard isCurrentActiveBrowser else { return }
        guard currentMainFrameMethod == "GET" else { return }
        guard !recoveryInProgress else { return }
        guard let safeReq = safeRetryRequest,
              safeReq.attemptId == logicalAttemptId,
              safeReq.sessionToken == sessionToken,
              safeReq.helperGeneration == connection.generation else { return }

        // Only consider fresh not_allowed records for browserClient ("web") since current page started
        let freshRefusals = connection.refusals(forClient: ConnectionManager.browserClient, since: pageStartedAt)
        guard !freshRefusals.isEmpty else { return }

        // Exact valid public DNS names only
        let allowable = Array(Set(freshRefusals.filter { $0.canAllow }.map { $0.host }))
        let candidatesNeeded = allowable.filter { !connection.covers(host: $0) && !attemptAllowedHosts.contains($0) }
        let attributed = attributable(candidatesNeeded)
        let needed = attributed.ok
        guard !needed.isEmpty else { return }

        // Budget check per logical attempt
        guard attemptRoundsUsed < Self.autoRecoveryMaxRounds else {
            recoveryProblem = "추가 주소 자동 허용 한도(최대 \(Self.autoRecoveryMaxRounds)회)에 도달해 멈췄습니다."
            return
        }
        guard attemptAllowedHosts.count + needed.count <= Self.autoRecoveryMaxHosts else {
            recoveryProblem = "추가 주소 자동 허용 한도(최대 \(Self.autoRecoveryMaxHosts)개)를 초과하여 더 이상 자동으로 허용하지 않았습니다."
            return
        }

        // Brief coalescing (~0.35s)
        scheduledRecoveryTask?.cancel()
        let attemptId = logicalAttemptId
        let token = sessionToken
        let helperGen = connection.generation
        let wv = webView
        let ticket = activeRecoveryTicket
        let epoch = activationEpoch

        scheduledRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self = self, !Task.isCancelled else { return }
            self.executeCoalescedRecovery(
                attemptId: attemptId,
                sessionToken: token,
                helperGeneration: helperGen,
                targetWebView: wv,
                ticket: ticket,
                activationEpoch: epoch
            )
        }
    }

    private func executeCoalescedRecovery(
        attemptId: Int,
        sessionToken: Int,
        helperGeneration: Int,
        targetWebView: WKWebView?,
        ticket: Int,
        activationEpoch epoch: Int
    ) {
        guard recoveryEnabled,
              self.activationEpoch == epoch, isCurrentActiveBrowser,
              let connection = routeConnection, connection.enabled, connection.isReady,
              self.logicalAttemptId == attemptId,
              self.sessionToken == sessionToken,
              connection.generation == helperGeneration,
              self.webView != nil, self.webView === targetWebView,
              self.activeRecoveryTicket == ticket,
              !self.isShowingHome,
              self.currentMainFrameMethod == "GET",
              let safeReq = self.safeRetryRequest,
              safeReq.attemptId == attemptId,
              safeReq.sessionToken == sessionToken,
              safeReq.helperGeneration == helperGeneration else {
            return
        }

        let fresh = connection.refusals(forClient: ConnectionManager.browserClient, since: self.pageStartedAt)
        let allowable = Array(Set(fresh.filter { $0.canAllow }.map { $0.host }))
        let candidatesNeeded = allowable.filter { !connection.covers(host: $0) && !self.attemptAllowedHosts.contains($0) }
        let attributed = attributable(candidatesNeeded)
        let needed = attributed.ok
        guard !needed.isEmpty else { return }

        guard self.attemptRoundsUsed < Self.autoRecoveryMaxRounds else {
            self.recoveryProblem = "추가 주소 자동 허용 한도(최대 \(Self.autoRecoveryMaxRounds)회)에 도달해 멈췄습니다."
            return
        }
        guard self.attemptAllowedHosts.count + needed.count <= Self.autoRecoveryMaxHosts else {
            self.recoveryProblem = "추가 주소 자동 허용 한도(최대 \(Self.autoRecoveryMaxHosts)개)를 초과하여 더 이상 자동으로 허용하지 않았습니다."
            return
        }

        let sent = connection.allowExactHosts(needed)
        guard !sent.isEmpty else { return }

        self.attemptAllowedHosts.formUnion(sent)
        self.attemptRoundsUsed += 1
        self.recoveryInProgress = true
        self.recoveryProblem = nil
        self.recoveryStatus = "추가 주소 연결을 자동으로 적용하고 페이지를 다시 불러오는 중... (\(self.attemptRoundsUsed)/\(Self.autoRecoveryMaxRounds))"

        policyTicket += 1
        let myPolicyTicket = policyTicket
        let recoveryTicket = self.activeRecoveryTicket
        let capturedStopEpoch = self.stopEpoch

        connection.awaitPolicyApplied { [weak self] problem in
            guard let self = self else { return }
            guard self.recoveryEnabled,
                  self.activationEpoch == epoch, self.isCurrentActiveBrowser,
                  self.stopEpoch == capturedStopEpoch,
                  self.logicalAttemptId == attemptId,
                  self.sessionToken == sessionToken,
                  self.webView === targetWebView,
                  self.activeRecoveryTicket == recoveryTicket,
                  self.policyTicket == myPolicyTicket,
                  !self.isShowingHome,
                  self.currentMainFrameMethod == "GET",
                  let safeReq = self.safeRetryRequest,
                  safeReq.attemptId == attemptId,
                  safeReq.sessionToken == sessionToken,
                  safeReq.helperGeneration == helperGeneration,
                  let currentConn = self.routeConnection,
                  currentConn.enabled, currentConn.isReady,
                  currentConn.generation == helperGeneration else {
                return
            }

            self.recoveryInProgress = false
            self.recoveryStatus = nil

            if let problem = problem {
                self.recoveryProblem = "추가 주소 허용을 적용하지 못했습니다: \(problem)"
                self.lastError = "허용을 적용하지 못해 다시 불러오지 않았습니다: " + problem
                return
            }

            self.lastError = nil
            self.pageStartedAt = Date()
            self.isAutoReloading = true
            if let wv = self.webView {
                wv.load(Self.youTubeEmbedReferer(safeReq.request))
            }
        }
    }

    private final class WeakModel: @unchecked Sendable {
        weak var model: LoginBrowserModel?
        init(_ model: LoginBrowserModel) { self.model = model }
    }

    private nonisolated static func hop(_ ref: WeakModel, _ body: @escaping @MainActor (LoginBrowserModel) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                if let m = ref.model { body(m) }
            }
        }
    }

    static func withoutFragment(_ url: URL?) -> String? {
        guard let url = url, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        c.fragment = nil
        return c.string
    }

    private func observe(_ wv: WKWebView) {
        let ref = WeakModel(self)
        observations = [
            wv.observe(\.estimatedProgress) { v, _ in let p = v.estimatedProgress; Self.hop(ref) { if !$0.isShowingHome { $0.progress = p } } },
            wv.observe(\.isLoading) { v, _ in let l = v.isLoading; Self.hop(ref) { if !$0.isShowingHome { $0.isLoading = l; $0.appModel?.extensions.tabChanged($0, .loading) } } },
            wv.observe(\.title) { v, _ in let t = v.title ?? ""; Self.hop(ref) { if !$0.isShowingHome { $0.pageTitle = t; $0.appModel?.extensions.tabChanged($0, .title) } } },
            // Only the model's current view may update the mirrored flags (a replaced view must not leak its state).
            wv.observe(\.canGoBack) { v, _ in let vid = ObjectIdentifier(v); Self.hop(ref) { if let c = $0.webView, ObjectIdentifier(c) == vid { $0.syncHistoryState() } } },
            wv.observe(\.canGoForward) { v, _ in let vid = ObjectIdentifier(v); Self.hop(ref) { if let c = $0.webView, ObjectIdentifier(c) == vid { $0.syncHistoryState() } } },
            wv.observe(\.hasOnlySecureContent) { v, _ in let s = v.hasOnlySecureContent; Self.hop(ref) { $0.secureContent = s } },
            wv.observe(\.url) { v, _ in
                let u = v.url
                let vid = ObjectIdentifier(v)
                let itemURL = v.backForwardList.currentItem?.url
                Self.hop(ref) { m in
                    guard let current = m.webView, ObjectIdentifier(current) == vid, !m.isShowingHome else { return }
                    let old = m.currentURL
                    m.currentURL = u
                    m.appModel?.extensions.tabChanged(m, .url)
                    if let u = u, ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
                        m.address = u.absoluteString
                        m.appModel?.session.noteVisited(u)
                    }
                    // Same-document page change (history.pushState/replaceState/hash): record visit and refresh candidates.
                    // Must not rely on !isLoading alone because SPA route changes can occur while resources/images are still loading after document commit.
                    // Only record when a real top-level document has already committed and there is no active uncommitted provisional navigation.
                    if old != nil, old != u {
                        if m.popupCommittedURL != nil, itemURL == u {
                            m.recordVisitIfNeeded(for: u, title: current.title ?? m.pageTitle)
                        } else if let candURL = u {
                            let candAddr = candURL.absoluteString
                            current.evaluateJavaScript("window.location.href", in: nil, in: .defaultClient) { [weak current, weak m] result in
                                guard case .success(let value) = result, let href = value as? String, href == candAddr else { return }
                                DispatchQueue.main.async {
                                    guard let cur = current, let model = m,
                                          candURL == cur.url, model.webView === cur, !model.isShowingHome, old != nil else { return }
                                    model.recordVisitIfNeeded(for: candURL, title: cur.title ?? model.pageTitle)
                                }
                            }
                        }
                    }
                    if !m.isLoading, old != nil, Self.withoutFragment(old) != Self.withoutFragment(u) {
                        m.newDocument()
                        m.scheduleBookmarkThumbnailExtraction(for: current)
                        m.scheduleAutoLoginAfterPageReady(for: current)
                    }
                    m.syncHistoryState()   // pushState changes the back list without always firing a canGoBack change
                }
            }
        ]
    }

    @discardableResult
    func openPlannerReport(_ artifact: SAWArtifact) -> Bool {
        guard let pid = sawProjectID, let fileURL = SAWReport.validatedURL(artifact, projectID: pid) else {
            return false
        }
        authorizedPlannerReportURL = fileURL
        authorizedExternalHTMLURL = nil
        if !isUnseenPreview { hasBeenPresented = true }
        startNewLogicalAttempt()
        wanted = true
        hasStartedUp = true
        isShowingHome = false
        pendingURL = nil
        pendingAsDownload = false
        prepare()
        guard let wv = webView else { return false }
        wv.stopLoading()
        address = "보고서"
        currentURL = fileURL
        pageTitle = artifact.title
        lastError = nil
        wv.loadFileURL(fileURL, allowingReadAccessTo: fileURL.deletingLastPathComponent())
        return true
    }

    @discardableResult
    func openExternalHTMLFile(_ fileURL: URL) -> Bool {
        guard fileURL.isFileURL else { return false }
        let standardized = fileURL.standardizedFileURL.resolvingSymlinksInPath()
        let path = standardized.path
        guard path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return false
        }
        let ext = standardized.pathExtension.lowercased()
        guard ext == "html" || ext == "htm" || ext == "xhtml" else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        authorizedPlannerReportURL = nil
        guard appModel?.beginFavoritesNavigation(self) != false else { return false }
        authorizedExternalHTMLURL = standardized
        if !isUnseenPreview { hasBeenPresented = true }
        startNewLogicalAttempt()
        wanted = true
        hasStartedUp = true
        isShowingHome = false
        pendingURL = nil
        pendingAsDownload = false
        prepare()
        guard let wv = webView else { return false }
        wv.stopLoading()
        address = standardized.lastPathComponent
        currentURL = standardized
        pageTitle = standardized.lastPathComponent
        lastError = nil
        let documentDir = standardized.deletingLastPathComponent()
        let homePath = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        let docPath = documentDir.path
        let isBroadContainer = docPath == "/" || docPath == "/Users" || docPath == homePath
        let readAccessURL = isBroadContainer ? standardized : documentDir
        wv.loadFileURL(standardized, allowingReadAccessTo: readAccessURL)
        return true
    }

    func open(_ raw: String, clearingRestoredForward: Bool = true) {
        pendingAutoLogin = nil
        startNewLogicalAttempt()
        recoveryEnabled = true
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let fileURL = URL(string: trimmed), fileURL.isFileURL {
            if openExternalHTMLFile(fileURL) {
                return
            }
            lastError = "유효하지 않거나 접근할 수 없는 HTML 파일입니다."
            return
        }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else {
            lastError = "http 또는 https 주소만 열 수 있습니다."
            return
        }
        authorizedPlannerReportURL = nil
        authorizedExternalHTMLURL = nil
        if clearingRestoredForward {
            restoredForwardURLs = []
            syncHistoryState()
        }
        guard appModel?.beginFavoritesNavigation(self) != false else { return }
        if !isUnseenPreview { hasBeenPresented = true }
        let route = routeForAddressEntry(url)
        if webView != nil, route != viewRoute {
            // The address needs the other route's store: this tab's view cannot change its connection path.
            rebuildView(route: route, url: url)
            return
        }
        openResolved(url, route: route, build: true)
    }

    /// A typed / bookmarked / home address starts fresh: the destination's explicit choice, else the global default.
    /// Re-entering an address of the very page that is open keeps that page's route (no silent change on Enter).
    private func routeForAddressEntry(_ url: URL) -> BrowsingRoute {
        guard let app = appModel else { return .direct }
        var inherited: BrowsingRoute?
        if webView != nil, !isShowingHome, directFallbackHost == nil, let current = currentURL?.host?.lowercased(),
           current == url.host?.lowercased() {
            inherited = viewRoute
        }
        return app.route(forHost: url.host, inherited: inherited)
    }

    /// Starts navigating to `url` on `route`. A live WebView must already be on that route.
    private func openResolved(_ url: URL, route: BrowsingRoute, build: Bool, userEntered: Bool = true, asDownload: Bool = false) {
        discardStaleHomeView()
        lastError = nil
        modeNotice = nil
        wanted = true
        hasStartedUp = true
        isShowingHome = false
        address = url.absoluteString
        lastMainFrameURL = url
        currentMainFrameMethod = "GET"
        if chainOriginHost == nil { chainOriginHost = SiteRouteRules.normalizedHost(url.host) }
        let manager = appModel?.connectionManager(for: route)
        if let safeReq = Self.createSafeGETRequest(for: url) {
            safeRetryRequest = SafeRetryRequest(
                request: safeReq,
                url: url,
                attemptId: logicalAttemptId,
                sessionToken: sessionToken,
                helperGeneration: manager?.generation ?? 0,
                programmaticAddress: userEntered
            )
        } else {
            safeRetryRequest = nil
        }
        allowSite(url, route: route)
        if let wv = webView {
            loadWhenAllowed(url, in: wv, asDownload: asDownload)
        } else {
            pendingURL = url
            pendingAsDownload = asDownload
            pendingRoute = route
            if build { prepare() }
        }
    }

    /// The address is one the user chose on purpose: allow its site on the global helper (as before) and, for the
    /// assist route while the global switch is off, on the browsing helper.
    private func allowSite(_ url: URL, route: BrowsingRoute) {
        guard let app = appModel else { return }
        app.connection.allowSite(forURL: url.absoluteString)
        if route == .assist, app.assistConnection !== app.connection {
            app.assistConnection.allowSite(forURL: url.absoluteString)
        }
    }

    /// A fresh tab (no view yet) that will open `url` on `route` once it is shown.
    func startOnRoute(_ url: URL, route: BrowsingRoute) {
        openResolved(url, route: route, build: false)
    }

    /// Replaces only this tab's WebView so `url` opens on `route` (the other store / connection path). Other tabs,
    /// the shared stores and running downloads are untouched. History of the replaced view does not carry over.
    /// Callers have already checked that the navigation is a plain GET that can be replayed.
    private func rebuildView(
        route: BrowsingRoute,
        url: URL,
        fallbackHost: String? = nil,
        asDownload: Bool = false,
        preservingRestoredHistory: Bool = false,
        showRouteNotice: Bool = true
    ) {
        teardown(preservingRestoredHistory: preservingRestoredHistory)
        startNewLogicalAttempt()
        recoveryEnabled = true
        if let fallbackHost {
            // Armed before the load starts so the replay's first decidePolicyFor already sees the guard.
            directFallbackHost = fallbackHost
            directFallbackChain = true
            directFallbackURL = Self.withoutFragment(url)
        }
        // A rebuilt view (route switch for a link / redirect, or the fallback itself) is never a fresh user-entered address.
        openResolved(url, route: route, build: true, userEntered: false, asDownload: asDownload)
        if showRouteNotice {
            modeNotice = "이 사이트는 \(route.label)(으)로 열도록 설정되어 있어 탭을 새 연결로 다시 열었습니다. 연결마다 로그인 저장소가 따로이고, 이전 이동 기록은 이어지지 않습니다."
        }
    }

    /// A request may move to another store only if it is a plain GET without a body: nothing else is ever resent.
    static func isReplayable(_ request: URLRequest) -> Bool {
        let method = request.httpMethod?.uppercased() ?? "GET"
        guard method == "GET", request.httpBody == nil, request.httpBodyStream == nil,
              let url = request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host != nil, url.user == nil, url.password == nil else { return false }
        return true
    }

    // MARK: Site route (toolbar)

    /// Host the toolbar's site route control refers to: the page this tab shows.
    var routeSubjectHost: String? {
        guard !isShowingHome, webView != nil, let url = currentURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return SiteRouteRules.normalizedHost(url.host)
    }

    /// Sets (on/off) or clears (nil) the explicit choice of the shown page's host, then moves this tab to the matching
    /// route when it is on another one. A page that cannot be replayed safely (POST result, ...) stays as it is and
    /// the choice applies from the next navigation; nothing is resent.
    func setSiteRoute(_ choice: SiteRouteChoice?) {
        guard let app = appModel, let host = routeSubjectHost, let url = currentURL else { return }
        switch app.siteRoutes.set(choice, forHost: host) {
        case .notRoutable:
            notice = "IP 주소, localhost, 내부망 주소 등에는 사이트별 연결 설정을 저장하지 않습니다."
            return
        case .limitReached:
            notice = "사이트별 연결 설정은 최대 \(SiteRouteRules.maxRules)개까지 저장할 수 있습니다."
            return
        case .saved, .cleared, .unchanged:
            break
        }
        let target = app.route(forHost: host)
        guard target != viewRoute else { return }
        guard currentMainFrameMethod == "GET" else {
            notice = "이 화면은 양식 제출 결과라 다른 연결로 안전하게 다시 열 수 없습니다. 설정은 저장했고, 이 사이트로 새로 이동할 때부터 적용됩니다."
            return
        }
        rebuildView(route: target, url: url)
    }

    /// Return to home: built-in home screen or configured custom start page.
    func goHome() {
        guard let app = appModel else {
            showBuiltInHome()
            return
        }
        let prefs = app.preferences
        let start = prefs.startPage(for: .newTab)
        if start.mode == .customURL && !start.url.isEmpty {
            discardStaleHomeView()
            open(start.url)
        } else {
            showBuiltInHome()
        }
    }

    /// While the built-in home is shown, this tab's WKWebView is only hidden: it still holds the previous page's
    /// document. Leaving home for a new navigation must never reveal that frame before the new page commits, so the
    /// hidden view is dropped first and the navigation starts on a fresh, blank one. Only this tab's view goes; the
    /// shared stores (cookies, other tabs' history, downloads) are untouched. Normal back/forward and tab switches
    /// never pass here (they do not leave the home state).
    private func discardStaleHomeView() {
        guard isShowingHome, webView != nil else { return }
        let keepRecovery = recoveryEnabled
        teardown()
        recoveryEnabled = keepRecovery
        wanted = true
        hasStartedUp = true
    }

    /// Safely transitions to the built-in home screen (bookmark list), invalidating any outstanding
    /// navigation, helper policy wait, or pending load.
    func showBuiltInHome() {
        resetAutoLoginAttemptState()
        recoveryEnabled = false
        stopEpoch += 1
        wanted = true
        hasStartedUp = true
        pendingURL = nil
        pendingAsDownload = false
        policyTicket += 1
        loadTicket += 1
        adWallTicket += 1
        bookmarkThumbnailTicket += 1
        cancelScheduledRecovery()
        startNewLogicalAttempt()
        currentNavigation = nil
        safeRetryRequest = nil
        lastMainFrameURL = nil
        webView?.stopLoading()
        isShowingHome = true
        geolocationPermissionsPolicyDeniedURL = nil
        cancelPendingLocationPermissionSheet()
        geolocationCoordinator.cancelAll(reasonCode: 3, message: "Location request cancelled.")
        popupCommittedURL = nil
        lastRecordedVisitURL = nil
        address = ""
        isLoading = false
        progress = 0
        lastError = nil
        notice = nil
        mlbparkLoginState = .idle
        pendingResponseCandidate = nil
        pendingResponseKind = nil
        committedMediaPage = nil
        cancelDiscoveryWindow()
    }

    /// Connection assist was turned on/off or restarted: the old WebView (and its session store) used the old path,
    /// so both are dropped and the page is reopened in a new session once the new path is ready.
    /// What a tab had open when the connection mode changed (AppModel snapshots every tab, clears the shared session
    /// once, then lets each tab reopen its own page).
    struct ModeSnapshot {
        let last: URL?
        let hadPage: Bool
        let hadSession: Bool
        let wasWanted: Bool
        let wasHome: Bool
        /// Route to carry over: a view on the alternate store (explicit rule or inherited route) keeps its route; a view on
        /// the primary store follows the default as before. A not-yet-built tab's pending route only when `carryPending`.
        let route: BrowsingRoute?
        /// The shown page was a GET: a form / POST result is never loaded again without the user selecting the tab.
        let wasGET: Bool
    }

    func captureModeSnapshot(carryPending: Bool = false) -> ModeSnapshot {
        cancelScheduledRecovery()
        startNewLogicalAttempt()
        let carried: BrowsingRoute? = webView != nil ? ((usesPrimaryStore || directFallbackHost != nil) ? nil : viewRoute) : (carryPending ? pendingRoute : nil)
        // 미리보기 GET 을 WebKit 에 넘긴 뒤 첫 commit 전에는 currentURL·pendingURL 이 모두 비어 있을 수 있다.
        let inFlightPreview = isUnseenPreview && currentMainFrameMethod == "GET" && !pendingAsDownload ? previewSource?.url : nil
        return ModeSnapshot(last: currentURL ?? pendingURL ?? inFlightPreview,
                            hadPage: webView != nil || pendingURL != nil || inFlightPreview != nil,
                            hadSession: appModel?.session.isAlive ?? false, wasWanted: wanted, wasHome: isShowingHome,
                            route: carried, wasGET: currentMainFrameMethod == "GET")
    }

    /// After the session was cleared (this tab is torn down): the active tab reopens its page in the new session as
    /// before; a background tab keeps its address and opens it when selected, or earlier as an unseen preview when its
    /// tab overview card is visible.
    func reopenAfterModeChange(_ s: ModeSnapshot, active: Bool) {
        isUnseenPreview = false
        previewsInOverview = false
        previewState = .none
        guard s.hadPage || s.wasWanted else { return }
        let reopenURL: URL? = s.wasHome ? nil : s.last.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
        if let url = reopenURL {
            // An explicit choice for the destination wins; otherwise the carried (inherited) route is kept so a helper
            // restart never moves the page to another path; nil = the global default.
            let resolved = appModel?.route(forHost: url.host, inherited: s.route) ?? .direct
            appModel?.connection.allowSite(forURL: url.absoluteString)
            if let app = appModel, resolved == .assist, app.assistConnection !== app.connection {
                app.assistConnection.allowSite(forURL: url.absoluteString)
            }
            pendingURL = url
            pendingAsDownload = false
            pendingRoute = s.route == nil ? nil : resolved
            address = url.absoluteString
        }
        if active {
            wanted = true
            hasStartedUp = true
            isShowingHome = reopenURL == nil
            prepare()
        } else if reopenURL != nil {
            // activate() builds the view and opens the remembered address when this tab is selected.
            isShowingHome = false
            previewsInOverview = s.wasGET && sawWorkspace == nil && sawProjectID == nil && onOpenSAWPopup == nil
        }
    }

    /// Compatibility entry of the former single browser: the mode change now covers every tab (see AppModel).
    func connectionModeChanged() {
        appModel?.connectionModeChangedForAllTabs()
    }

    /// Helper became ready or failed.
    func connectionStatusChanged() {
        // 미리보기 요청이 연결 도움 준비보다 빨랐던 탭도 여기서 이어 연다(뷰가 없을 때 한 번만 만든다).
        if wanted && webView == nil && (isCurrentActiveBrowser || isUnseenPreview) {
            prepare()
        } else if webView != nil, let app = appModel, let helper = routeConnection,
                  helper === app.browsingConnection, helper.isFailed {
            // The page keeps its proxy settings and fails closed; it is never moved to a direct connection by itself.
            modeNotice = "이 사이트용 HTTPS 연결 도움이 멈췄습니다. 직접 연결로 바꾸지 않았습니다. 주소창 옆 연결 메뉴에서 다시 시작해 주세요."
        }
    }

    /// Closing the tab (or a global reset): stops only this tab's own loading, callbacks and observations and
    /// invalidates its session token. The shared cookie store and the other tabs are not touched.
    func teardown(preservingRestoredHistory: Bool = false) {
        cancelPendingLocationPermissionSheet()
        geolocationCoordinator.cancelAll(reasonCode: 3, message: "Location request cancelled.")
        if let observer = locationDecisionObserver {
            NotificationCenter.default.removeObserver(observer)
            locationDecisionObserver = nil
        }
        resetAutoLoginAttemptState()
        recoveryEnabled = false
        stopEpoch += 1
        cancelScheduledRecovery()
        startNewLogicalAttempt()
        observations = []
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            // Silence the discarded page's audio natively; the completion handler keeps the view alive until
            // WebKit has applied the suspension, then releases it.
            wv.setAllMediaPlaybackSuspended(true) { _ = wv }
        }
        resetAdWall()
        bookmarkThumbnailTicket += 1
        ownedUCC?.removeAllScriptMessageHandlers()
        ownedUCC?.removeAllUserScripts()
        ownedUCC = nil
        mobileEmulationScript = nil
        awaitsHelperPolicyForFirstNavigation = false
        pendingRoute = nil
        webView = nil
        isUnseenPreview = false
        previewPageReady = false
        previewSource = nil
        hasBeenPresented = false
        wanted = false
        hasStartedUp = false
        isShowingHome = true
        geolocationPermissionsPolicyDeniedURL = nil
        pendingURL = nil
        restoresOnActivate = false
        if !preservingRestoredHistory {
            restoredBackURLs = []
            restoredForwardURLs = []
        }
        pendingAsDownload = false
        policyTicket += 1
        recoveryInProgress = false
        sessionToken += 1
        newDocument()
        cancelDiscoveryWindow()
        isLoading = false
        progress = 0
        currentURL = nil
        popupCommittedURL = nil
        lastRecordedVisitURL = nil
        currentNavigation = nil
        safeRetryRequest = nil
        directFallbackHost = nil
        directFallbackChain = false
        directFallbackURL = nil
        lastMainFrameURL = nil
        pageTitle = ""
        canGoBack = false
        canGoForward = false
        notice = nil
        mlbparkLoginState = .idle
    }

    // MARK: Video candidates

    func cancelPendingLocationPermissionSheet() {
        let waiters = pendingLocationSheetWaiters
        pendingLocationSheetWaiters.removeAll()
        pendingLocationSheetContext = nil
        if let sheet = pendingLocationPermissionSheet {
            pendingLocationPermissionSheet = nil
            if let parent = sheet.sheetParent {
                parent.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            } else {
                sheet.orderOut(nil)
            }
        }
        for waiter in waiters {
            waiter(.deny)
        }
    }

    private func newDocument() {
        generation += 1
        locationRequestedGeneration = nil
        cancelPendingLocationPermissionSheet()
        geolocationCoordinator.cancelStale(currentSessionToken: sessionToken, currentGeneration: generation)
        bookmarkThumbnailTicket += 1
        candidates = []
        pageDeclaredDuration = nil
        queuedJobs = [:]
        reportingFrames = []
        startDiscoveryWindow()
    }

    /// One bounded search window per document (and per manual "다시 찾기"): 12 s, extended in short steps (at most 3×5 s)
    /// only while the page is still loading. Restarted solely by a new document or a manual re-search, never by
    /// candidate/blob reports; cancelled on teardown/home; a stale generation or session never settles a newer page.
    private func startDiscoveryWindow() {
        discoveryTask?.cancel()
        discoveryPhase = .searching
        let gen = generation
        let token = sessionToken
        discoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.discoveryWindowNanos)
            var extensions = 0
            while let s = self, !Task.isCancelled, s.generation == gen, s.sessionToken == token,
                  s.isLoading, extensions < Self.discoveryMaxLoadExtensions {
                extensions += 1
                try? await Task.sleep(nanoseconds: Self.discoveryLoadExtensionNanos)
            }
            guard let s = self, !Task.isCancelled, s.generation == gen, s.sessionToken == token else { return }
            s.discoveryPhase = .settled
            s.discoveryTask = nil
        }
    }

    private func cancelDiscoveryWindow() {
        discoveryTask?.cancel()
        discoveryTask = nil
        reportingFrames = []
        discoveryPhase = .settled
    }

    /// Messages come only from the isolated discovery world; everything is re-validated here and bounded.
    func receiveMediaMessage(_ message: WKScriptMessage, sessionToken token: Int) {
        guard token == sessionToken, let wv = webView, message.webView === wv,
              message.world.name == MediaDiscovery.worldName,
              let page = wv.url, ["http", "https"].contains(page.scheme?.lowercased() ?? ""),
              let body = message.body as? [String: Any], body["type"] as? String == "media",
              let items = body["items"] as? [Any], items.count <= MediaDiscovery.maxItemsPerMessage else { return }
        let frame = message.frameInfo
        if frame.isMainFrame {
            // A late message from the previous top-level document is dropped.
            guard frame.request.url?.host?.lowercased() == page.host?.lowercased() else { return }
        }
        if frame.isMainFrame, let n = (body["pageDurationSec"] as? NSNumber)?.doubleValue,
           n.isFinite, n > 0, n < 1_000_000, pageDeclaredDuration != n { pageDeclaredDuration = n }
        let frameHost = frame.securityOrigin.host
        // Trusted native value (not the message payload): the frame's own document is the media request's Referer source.
        var frameURL: URL? = nil
        if !frame.isMainFrame, let u = frame.request.url, ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil {
            frameURL = u
        }
        if !frame.isMainFrame, reportingFrames.count < Self.maxReportingFrames,
           !reportingFrames.contains(where: { $0 === frame || $0.request.url == frame.request.url }) {
            reportingFrames.append(frame)
        }
        for item in items {
            guard let d = item as? [String: Any],
                  let kind = d["kind"] as? String, kind.count < 16,
                  let source = d["source"] as? String, source == "element" || source == "resource" || source == "metadata" else { continue }
            let title = Self.cleanTitle(d["title"] as? String)
            let thumb = MediaDiscovery.validateThumbnail(rawThumbnail: d["thumbnail"] as? String)
            let domId = (d["domId"] as? String).flatMap { $0.count < 64 ? $0 : nil }
            let reportedWidth = ((d["reportedWidth"] as? NSNumber)?.intValue).flatMap { (1...32768).contains($0) ? $0 : nil }
            let reportedHeight = ((d["reportedHeight"] as? NSNumber)?.intValue).flatMap { (1...32768).contains($0) ? $0 : nil }
            let isMaster = (d["isMaster"] as? Bool) ?? false
            let sourceDesc = (d["sourceDescription"] as? String).flatMap { $0.count < 256 ? $0 : nil }
            let matchedElId = (d["matchedElementId"] as? String).flatMap { $0.count < 64 ? $0 : nil }
            let matchedAlt = (d["matchedImageAlt"] as? String).flatMap { $0.count < 256 ? $0 : nil }
            let canHighlight = (d["canHighlightOnPage"] as? Bool) ?? false
            let variantHeights: [Int] = Array(((d["variantHeights"] as? [Any]) ?? []).prefix(16)
                .compactMap { ($0 as? NSNumber)?.intValue }.filter { (1...32768).contains($0) })
            let reportedSize: Int64? = (d["sizeBytes"] as? NSNumber).map { $0.int64Value }
                .flatMap { (2048...2_199_023_255_552).contains($0) ? $0 : nil }
            let previewHint = (d["preview"] as? Bool) ?? false
            let reportedDuration = (d["durationSec"] as? NSNumber).map { $0.doubleValue }.flatMap { $0.isFinite && $0 > 0 && $0 < 1_000_000 ? $0 : nil }
            let rawMasterURL = d["masterURL"] as? String
            let parsedMasterURL: URL?
            if let rawM = rawMasterURL, let v = MediaDiscovery.validate(rawURL: rawM, reportedKind: "hls", source: source) {
                parsedMasterURL = v.0
            } else {
                parsedMasterURL = nil
            }
            let obsSource: MediaCandidate.ObservationSource
            if source == "element" {
                obsSource = .element
            } else if source == "resource" {
                obsSource = .resource
            } else if source == "metadata" {
                obsSource = .metadata
            } else {
                obsSource = .navigation
            }
            if kind == "blob" {
                if source == "element" {
                    addCandidate(url: nil, kind: .blob, title: title, isMainFrame: frame.isMainFrame, frameHost: frameHost, page: page, frameURL: frameURL, observationSource: obsSource, thumbnailDataURL: thumb, domElementId: domId, reportedWidth: reportedWidth, reportedHeight: reportedHeight, masterURL: parsedMasterURL, isMasterPlaylist: isMaster, sourceDescription: sourceDesc, matchedElementId: matchedElId, matchedImageAlt: matchedAlt, canHighlightOnPage: canHighlight, variantHeights: variantHeights, reportedSize: reportedSize, previewHint: previewHint, reportedDuration: reportedDuration)
                }
                continue
            }
            guard let raw = d["url"] as? String,
                  let valid = MediaDiscovery.validate(rawURL: raw, reportedKind: kind, source: source) else { continue }
            addCandidate(url: valid.0, kind: valid.1, title: title, isMainFrame: frame.isMainFrame, frameHost: frameHost, page: page, frameURL: frameURL, observationSource: obsSource, thumbnailDataURL: thumb, domElementId: domId, reportedWidth: reportedWidth, reportedHeight: reportedHeight, masterURL: parsedMasterURL, isMasterPlaylist: isMaster, sourceDescription: sourceDesc, matchedElementId: matchedElId, matchedImageAlt: matchedAlt, canHighlightOnPage: canHighlight, variantHeights: variantHeights, reportedSize: reportedSize, previewHint: previewHint, reportedDuration: reportedDuration)
        }
    }

    private static func cleanTitle(_ raw: String?) -> String {
        let s = String((raw ?? "").unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return redactPersistedText(String(s.trimmingCharacters(in: .whitespaces).prefix(200)))
    }

    private func addCandidate(url: URL?, kind: MediaCandidate.Kind, title: String, isMainFrame: Bool, frameHost: String, page: URL, frameURL: URL? = nil, observationSource: MediaCandidate.ObservationSource = .navigation, thumbnailDataURL: String? = nil, domElementId: String? = nil, reportedWidth: Int? = nil, reportedHeight: Int? = nil, masterURL: URL? = nil, isMasterPlaylist: Bool = false, sourceDescription: String? = nil, matchedElementId: String? = nil, matchedImageAlt: String? = nil, canHighlightOnPage: Bool = false, variantHeights: [Int] = [], reportedSize: Int64? = nil, previewHint: Bool = false, reportedDuration: Double? = nil) {
        let id = url?.absoluteString ?? "blob|\(frameHost)|\(domElementId ?? "")"
        let fallback = url.map { $0.lastPathComponent.isEmpty ? ($0.host ?? "영상") : $0.lastPathComponent } ?? "영상"
        if let idx = candidates.firstIndex(where: { $0.id == id }) {
            let existing = candidates[idx]
            guard url != nil, existing.url != nil else { return }
            guard existing.url == url, existing.pageURL == page, existing.sessionToken == sessionToken, existing.generation == generation else {
                return
            }

            // Provenance / priority:
            // .element > .resource > .metadata
            let resolvedObsSource: MediaCandidate.ObservationSource
            let resolvedKind: MediaCandidate.Kind
            let resolvedIsMainFrame: Bool
            let resolvedFrameHost: String
            let resolvedFrameURL: URL?

            if existing.observationSource == .metadata && (observationSource == .resource || observationSource == .element) {
                resolvedObsSource = observationSource
                resolvedKind = (existing.kind == .element) ? kind : (kind == .element ? existing.kind : kind)
                resolvedIsMainFrame = isMainFrame
                resolvedFrameHost = frameHost
                resolvedFrameURL = frameURL
            } else if existing.observationSource == .resource && observationSource == .element {
                resolvedObsSource = .element
                resolvedKind = (existing.kind == .element) ? kind : existing.kind
                resolvedIsMainFrame = isMainFrame
                resolvedFrameHost = frameHost
                resolvedFrameURL = frameURL
            } else if observationSource == .metadata && (existing.observationSource == .resource || existing.observationSource == .element) {
                // Incoming is low confidence metadata; do not crowd out or overwrite existing provenance
                resolvedObsSource = existing.observationSource
                resolvedKind = existing.kind
                resolvedIsMainFrame = existing.isMainFrame
                resolvedFrameHost = existing.frameHost
                resolvedFrameURL = existing.frameURL
            } else {
                resolvedObsSource = existing.observationSource
                resolvedKind = (existing.kind == .element && kind != .element) ? kind : existing.kind
                resolvedIsMainFrame = existing.isMainFrame
                resolvedFrameHost = existing.frameHost
                resolvedFrameURL = existing.frameURL
            }

            let oldTitle = existing.title
            let resolvedTitle: String
            if (oldTitle.isEmpty || oldTitle == fallback || oldTitle == "영상" || oldTitle == "내장 플레이어 영상") && !title.isEmpty && title != "영상" && title != "내장 플레이어 영상" {
                resolvedTitle = title
            } else {
                resolvedTitle = oldTitle
            }

            let resolvedDomId = existing.domElementId ?? domElementId
            let resolvedW = max(existing.reportedWidth ?? 0, reportedWidth ?? 0)
            let resolvedH = max(existing.reportedHeight ?? 0, reportedHeight ?? 0)
            let resolvedMasterURL = existing.masterURL ?? masterURL
            let resolvedIsMaster = existing.isMasterPlaylist || isMasterPlaylist
            let resolvedSourceDesc = sourceDescription ?? existing.sourceDescription
            let resolvedMatchedElId = matchedElementId ?? existing.matchedElementId
            let resolvedMatchedAlt = matchedImageAlt ?? existing.matchedImageAlt
            let resolvedCanHighlight = canHighlightOnPage || existing.canHighlightOnPage
            let resolvedVariantHeights = variantHeights.isEmpty ? existing.variantHeights : variantHeights
            let resolvedSize = reportedSize ?? existing.reportedSize
            // The script reports the merged state of the address (a real player using it clears the hint).
            let resolvedPreview = previewHint
            // Site modules only: the page's own <video> length, kept once reported.
            let resolvedDuration = reportedDuration ?? existing.reportedDuration

            // Thumbnail enrichment: never associate thumbnail from different frames when merging.
            // Compare isMainFrame, frameHost, frameURL before copying or retaining previous thumbnail if moving provenance.
            let resolvedThumbnail: String?
            if existing.observationSource != resolvedObsSource ||
                existing.isMainFrame != resolvedIsMainFrame ||
                existing.frameHost != resolvedFrameHost ||
                existing.frameURL != resolvedFrameURL {
                if existing.isMainFrame == resolvedIsMainFrame &&
                    existing.frameHost == resolvedFrameHost &&
                    existing.frameURL == resolvedFrameURL {
                    resolvedThumbnail = existing.thumbnailDataURL ?? thumbnailDataURL
                } else {
                    // Frame/provenance changed across frames: do not copy or retain mismatched thumbnail across frames
                    resolvedThumbnail = thumbnailDataURL
                }
            } else {
                resolvedThumbnail = existing.thumbnailDataURL ?? thumbnailDataURL
            }

            // Avoid unnecessary repeated candidate assignments on equal values
            if existing.observationSource == resolvedObsSource &&
                existing.kind == resolvedKind &&
                existing.title == resolvedTitle &&
                existing.isMainFrame == resolvedIsMainFrame &&
                existing.frameHost == resolvedFrameHost &&
                existing.frameURL == resolvedFrameURL &&
                existing.thumbnailDataURL == resolvedThumbnail &&
                existing.domElementId == resolvedDomId &&
                (existing.reportedWidth ?? 0) == resolvedW &&
                (existing.reportedHeight ?? 0) == resolvedH &&
                existing.masterURL == resolvedMasterURL &&
                existing.isMasterPlaylist == resolvedIsMaster &&
                existing.sourceDescription == resolvedSourceDesc &&
                existing.matchedElementId == resolvedMatchedElId &&
                existing.matchedImageAlt == resolvedMatchedAlt &&
                existing.canHighlightOnPage == resolvedCanHighlight &&
                existing.variantHeights == resolvedVariantHeights &&
                existing.reportedSize == resolvedSize &&
                existing.previewHint == resolvedPreview &&
                existing.reportedDuration == resolvedDuration {
                return
            }

            candidates[idx] = MediaCandidate(
                id: existing.id,
                url: existing.url,
                kind: resolvedKind,
                title: resolvedTitle,
                pageURL: existing.pageURL,
                isMainFrame: resolvedIsMainFrame,
                frameHost: resolvedFrameHost,
                frameURL: resolvedFrameURL,
                observationSource: resolvedObsSource,
                sessionToken: existing.sessionToken,
                generation: existing.generation,
                thumbnailDataURL: resolvedThumbnail,
                domElementId: resolvedDomId,
                reportedWidth: resolvedW > 0 ? resolvedW : nil,
                reportedHeight: resolvedH > 0 ? resolvedH : nil,
                masterURL: resolvedMasterURL,
                isMasterPlaylist: resolvedIsMaster,
                sourceDescription: resolvedSourceDesc,
                matchedElementId: resolvedMatchedElId,
                matchedImageAlt: resolvedMatchedAlt,
                canHighlightOnPage: resolvedCanHighlight,
                variantHeights: resolvedVariantHeights,
                reportedSize: resolvedSize,
                previewHint: resolvedPreview,
                reportedDuration: resolvedDuration,
                discoveryOrder: existing.discoveryOrder
            )
            return
        }

        // Reserve capacity for real videos: evict metadata if cap for real items
        if candidates.count >= MediaDiscovery.maxCandidates {
            if observationSource == .element || observationSource == .resource {
                if let metaIdx = candidates.firstIndex(where: { $0.observationSource == .metadata }) {
                    candidates.remove(at: metaIdx)
                } else {
                    return
                }
            } else {
                return
            }
        }

        candidates.append(MediaCandidate(
            id: id, url: url, kind: kind, title: title.isEmpty ? fallback : title, pageURL: page,
            isMainFrame: isMainFrame, frameHost: frameHost, frameURL: frameURL, observationSource: observationSource, sessionToken: sessionToken, generation: generation, thumbnailDataURL: thumbnailDataURL,
            domElementId: domElementId, reportedWidth: reportedWidth, reportedHeight: reportedHeight,
            masterURL: masterURL, isMasterPlaylist: isMasterPlaylist,
            sourceDescription: sourceDescription, matchedElementId: matchedElementId, matchedImageAlt: matchedImageAlt, canHighlightOnPage: canHighlightOnPage,
            variantHeights: variantHeights, reportedSize: reportedSize, previewHint: previewHint,
            reportedDuration: reportedDuration, discoveryOrder: nextCandidateOrder()))
    }

    private var candidateOrderCounter = 0
    private func nextCandidateOrder() -> Int { candidateOrderCounter += 1; return candidateOrderCounter }

    /// "페이지에서 보기": scrolls to and highlights the matched <video> or <a><img> element on the page
    func highlightCandidateOnPage(_ c: MediaCandidate) {
        guard c.sessionToken == sessionToken, c.generation == generation, let wv = webView else { return }
        guard let targetId = c.matchedElementId ?? c.domElementId, !targetId.isEmpty else { return }
        // Verify identifier safety (strict alphanumeric/underscore/hyphen only)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard targetId.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return }

        let world = WKContentWorld.world(name: MediaDiscovery.worldName)
        let js = "if (window.__hdHighlightElement) { window.__hdHighlightElement('\(targetId)'); } 0;"

        // If candidate is from an embedded frame, evaluate in that frame if known; otherwise in main frame and all reporting frames
        if !c.isMainFrame {
            for frame in reportingFrames {
                if frame.securityOrigin.host == c.frameHost || frame.request.url == c.frameURL {
                    wv.evaluateJavaScript(js, in: frame, in: world, completionHandler: nil)
                    return
                }
            }
        }
        wv.evaluateJavaScript(js, in: nil, in: world, completionHandler: nil)
        for frame in reportingFrames {
            wv.evaluateJavaScript(js, in: frame, in: world, completionHandler: nil)
        }
    }

    /// "다시 찾기": clears the list, restarts the bounded search window and asks the discovery script of the main frame
    /// and of embedded frames that already reported to scan again (local page reads only; each runs a short burst).
    func rescan() {
        candidates = []
        lastError = nil
        startDiscoveryWindow()
        guard let wv = webView else { return }
        let world = WKContentWorld.world(name: MediaDiscovery.worldName)
        let js = "if (window.__hdScan) { window.__hdScan(); } 0;"
        wv.evaluateJavaScript(js, in: nil, in: world, completionHandler: nil)
        for frame in reportingFrames { wv.evaluateJavaScript(js, in: frame, in: world, completionHandler: nil) }
    }

    /// "MP4로 저장": queues the address into the normal extraction → quality → MP4 flow, bound to this page.
    /// Returns the job id, or nil with the reason in `lastError`.
    @discardableResult
    func saveCandidate(_ c: MediaCandidate, maxHeight: Int? = nil, audioOnly: Bool = false) -> String? {
        guard c.sessionToken == sessionToken, c.generation == generation, webView != nil,
              let latest = candidates.first(where: { $0.id == c.id }),
              latest.sessionToken == sessionToken, latest.generation == generation,
              latest.url == c.url, latest.pageURL == c.pageURL else {
            lastError = "페이지가 바뀌었거나 세션이 새로 시작되어 이전 목록의 영상은 저장하지 않았습니다. 목록에서 다시 골라 주세요."
            return nil
        }
        guard latest.supported, let url = latest.url else {
            lastError = "이 영상은 페이지 안에서 조각을 이어 붙여 재생하는 방식이라 주소로 바로 받을 수 없습니다. 목록에 HLS/DASH 후보가 있으면 그것을 고르거나 '영상 찾아받기'를 눌러 보세요."
            return nil
        }
        if let why = mediaRefusal(for: latest) {   // content traits: an intro, a preview or a different video than the page's main one
            lastError = why
            return nil
        }
        if let existing = queuedJobs[latest.id], isLiveQueuedJob(existing) {
            notice = "이미 대기열에 추가한 영상입니다. 진행 상황은 '다운로드 > 진행 중'에서 볼 수 있습니다."
            return existing
        }
        if let existing = appModel?.duplicateMediaJob(url, audioOnly: audioOnly, maxHeight: maxHeight) {
            queuedJobs[latest.id] = existing.id
            notice = "이미 받았거나 받는 중인 영상입니다. 진행 상황은 '다운로드' 목록에서 볼 수 있습니다."
            lastError = nil
            return existing.id
        }
        guard let app = appModel, let jobId = app.addJobFromBrowserMedia(url, pageURL: latest.pageURL, refererURL: latest.frameURL, title: latest.title, route: viewRoute, maxHeight: maxHeight, audioOnly: audioOnly, sizeHint: latest.reportedSize) else { return nil }
        queuedJobs[latest.id] = jobId
        lastError = nil
        let what = audioOnly ? "음원만(원본 음성 형식)" : (maxHeight.map { "\($0)p 이하 화질로" } ?? "")
        let kind = MediaDeliveryKind.classify(kind: latest.kind, url: url, size: latest.reportedSize)
        let way = !audioOnly && !kind.firstExecutors.isEmpty ? " " + kind.routeNote : ""
        notice = "\(what.isEmpty ? "" : what + " ")대기열에 추가했습니다.\(way) 진행 상황은 '다운로드 > 진행 중'에서 볼 수 있습니다."
        return jobId
    }

    /// A queued job counts as present unless it is a direct page download that failed or was cancelled: such an entry
    /// cannot be retried from the queue, so the video may be chosen again from the list.
    private func isLiveQueuedJob(_ jobId: String) -> Bool {
        guard let job = appModel?.jobs.first(where: { $0.id == jobId }) else { return false }
        return !(appModel?.isFileDownload(job) == true && (job.state == .failed || job.state == .cancelled))
    }

    /// "열린 페이지에서 직접 받기": the video file the open page itself serves, saved by WebKit's own download in THIS
    /// tab's web view (`WKWebView.startDownload`, same view and session as the page). Nothing is handed to the engine, an
    /// executor, another view or URLSession, and nothing else is tried when the server or the check says no. Only a public
    /// single file is taken; streams (HLS/DASH), blob players and every refusal are explained, never worked around.
    @discardableResult
    func directSaveCandidate(_ c: MediaCandidate) -> Bool {
        guard c.sessionToken == sessionToken, c.generation == generation, let wv = webView,
              let latest = candidates.first(where: { $0.id == c.id }),
              latest.sessionToken == sessionToken, latest.generation == generation,
              latest.url == c.url, latest.pageURL == c.pageURL else {
            lastError = "페이지가 바뀌었거나 세션이 새로 시작되어 이전 목록의 영상은 받지 않았습니다. 목록에서 다시 골라 주세요."
            return false
        }
        guard DirectPageDownload.samePageSite(live: wv.url, candidatePage: latest.pageURL) else {
            lastError = "이 탭에서 열린 페이지가 목록을 만든 페이지와 달라 받지 않았습니다. '다시 찾기'를 누른 뒤 골라 주세요."
            return false
        }
        guard let app = appModel else { return false }
        if let why = mediaRefusal(for: latest) {   // content traits: an intro, a preview or a different video than the page's main one
            lastError = why
            return false
        }
        if let existing = queuedJobs[latest.id], isLiveQueuedJob(existing) {
            notice = "이미 받았거나 받는 중인 영상입니다. 진행 상황은 '다운로드 > 진행 중'에서 볼 수 있습니다."
            return false
        }
        let url: URL
        switch DirectPageDownload.plan(kind: latest.kind.rawValue, url: latest.url) {
        case .refused(let reason):
            lastError = reason
            return false
        case .allowed(let u):
            url = u
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        // The same Referer a player on this page would send (WebKit adds the page's own cookies by itself).
        if let referer = MediaDiscovery.referer(page: latest.frameURL ?? latest.pageURL, media: url) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        let candidateId = latest.id
        let expectation = directExpectation(for: latest)
        let context = DirectPageDownloadContext(
            key: DirectPageDownload.normalizedKey(url), pageURL: latest.pageURL.absoluteString, expectation: expectation,
            started: { [weak self] jobId in
                self?.queuedJobs[candidateId] = jobId
                self?.lastError = nil
                self?.notice = "열린 페이지에서 직접 받는 중입니다. 진행 상황은 '다운로드 > 진행 중'에서 볼 수 있습니다."
            },
            refused: { [weak self] reason in
                self?.lastError = reason
            })
        lastError = nil
        notice = "열린 페이지에서 직접 받기를 시작했습니다..."
        return app.fileDownloads.startDirect(in: wv, request: request, context: context)
    }

    /// Supported candidates of the current list that are not yet queued, deduplicated by normalized address
    /// (scheme/host case and fragment ignored). Finite snapshot in list order; blob/unsupported are never included.
    var bulkSendableCandidates: [MediaCandidate] {
        var seen = Set<String>()
        var result: [MediaCandidate] = []
        // Apply primary candidate list to bulk send to avoid sending duplicate renditions or clutter
        for c in primaryCandidates where c.supported {
            guard let url = c.url else { continue }
            if mediaRefusal(for: c) != nil { continue }
            if let existing = queuedJobs[c.id], isLiveQueuedJob(existing) { continue }
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.fragment = nil
            let lowScheme = comps?.scheme?.lowercased()
            let lowHost = comps?.host?.lowercased()
            comps?.scheme = lowScheme
            comps?.host = lowHost
            let key = comps?.string ?? url.absoluteString
            guard seen.insert(key).inserted else { continue }
            result.append(c)
            if result.count >= 200 { break }
        }
        return result
    }

    /// The suggested one among the primary candidates (verified HLS master, else largest known file, else the playing
    /// video) with the reason shown to the user; nil when there is nothing clearly better or only one video.
    var recommendedCandidate: (id: String, reason: String)? {
        MediaDiscovery.recommendation(among: primaryCandidates)
    }

    /// Resolutions actually known for the video behind a candidate: the master playlist's declaration, else the
    /// renditions of the same video found on the page. Empty when unknown.
    func knownHeights(for c: MediaCandidate) -> [Int] {
        if !c.variantHeights.isEmpty { return c.variantHeights }
        let key = c.distinctVideoKey
        let hs = candidates.filter { $0.distinctVideoKey == key }.compactMap(\.reportedHeight)
        return Array(Set(hs)).sorted(by: >)
    }

    // MARK: Content traits of the list (the same rules for every page; no address or site name is read)

    /// What `MediaTraits` found in the current list: entries that are not the page's video (listed no more) or cannot be
    /// saved yet, with the reason. Pages without such a trait are not touched.
    private var traitVerdict: MediaListVerdict {
        MediaTraits.evaluate(candidates: candidates, declaredDuration: pageDeclaredDuration)
    }

    /// One line the rules want shown above the list (what they did and why), or nil.
    var mediaNote: String? { traitVerdict.note }

    /// Why saving this candidate is refused (intro, preview or a different video than the page's main one), or nil.
    func mediaRefusal(for c: MediaCandidate) -> String? { traitVerdict.refusal(for: c.id) }

    /// What the page announces about this video, for the finished file's check (nil = nothing that applies).
    func directExpectation(for c: MediaCandidate) -> DirectFileExpectation? {
        MediaTraits.expectation(for: c, in: candidates, declaredDuration: pageDeclaredDuration, verdict: traitVerdict)
    }

    /// The list without the entries the rules hid (they are never offered nor saved).
    private var listedCandidates: [MediaCandidate] {
        let hidden = traitVerdict.hidden
        return hidden.isEmpty ? candidates : candidates.filter { hidden[$0.id] == nil }
    }

    /// Primary candidates: one primary selectable preview per actual video, picking highest usable rendition
    /// with sound and preventing duplicate rendition links or ancillary clutter.
    var primaryCandidates: [MediaCandidate] {
        let candidates = listedCandidates
        var groups: [String: [MediaCandidate]] = [:]
        var groupOrder: [String] = []

        // Pass 1: element candidates or genuine candidates that have a distinct positive group key
        // Resource-only tiny extras default to secondary when genuine candidates are available
        let hasGenuineCandidates = candidates.contains { $0.observationSource == .element || $0.kind == .hls || $0.kind == .dash || ($0.reportedHeight ?? 0) >= 360 }
        // Card/hover previews (muted, looping, no controls) never crowd out the page's real video: with any other
        // candidate on the page (a player, a stream, an official file link, a blob player) they go under "기타".
        let hasNonPreviewCandidate = candidates.contains { !$0.previewHint && !($0.observationSource == .resource && $0.kind == .file) }

        for c in candidates {
            if hasNonPreviewCandidate && c.previewHint { continue }
            if hasGenuineCandidates && c.observationSource == .resource && c.kind == .file && (c.reportedHeight ?? 0) < 360 && c.domElementId == nil {
                // Ancillary resource-only tiny extras go straight to secondary if genuine candidates exist
                continue
            }
            let key = c.distinctVideoKey
            if groups[key] == nil {
                groupOrder.append(key)
                groups[key] = [c]
            } else {
                groups[key]?.append(c)
            }
        }

        // If no primary groups were formed (e.g. only resource candidates on page), allow all
        if groupOrder.isEmpty {
            for c in candidates {
                let key = c.distinctVideoKey
                if groups[key] == nil {
                    groupOrder.append(key)
                    groups[key] = [c]
                } else {
                    groups[key]?.append(c)
                }
            }
        }

        var primaries: [MediaCandidate] = []
        for key in groupOrder {
            guard let items = groups[key], !items.isEmpty else { continue }
            // Pick highest usable rendition:
            // Within each proven HLS group, explicitly prefer supported verified master above any variant, independent of score.
            let sorted = items.sorted { a, b in
                if a.supported != b.supported { return a.supported && !b.supported }
                let aIsProvenHlsMaster = a.supported && a.kind == .hls && a.isMasterPlaylist
                let bIsProvenHlsMaster = b.supported && b.kind == .hls && b.isMasterPlaylist
                if aIsProvenHlsMaster != bIsProvenHlsMaster {
                    return aIsProvenHlsMaster && !bIsProvenHlsMaster
                }
                return a.usabilityScore > b.usabilityScore
            }
            if let best = sorted.first {
                primaries.append(best)
            }
        }

        // Suppress unsupported blob placeholder in frame where selectable supported media exists
        // Swift exclusivity: avoid mutating primaries while a closure captures and reads it.
        let supportedPrimaries = primaries.filter(\.supported)
        let hasSelectableMediaInFrame: (Bool, String, URL?) -> Bool = { isMain, fHost, fURL in
            supportedPrimaries.contains { $0.isMainFrame == isMain && $0.frameHost == fHost && $0.frameURL == fURL }
        }
        return primaries.filter { candidate in
            candidate.supported || !hasSelectableMediaInFrame(candidate.isMainFrame, candidate.frameHost, candidate.frameURL)
        }
    }

    /// Secondary candidates: alternative renditions or formats for videos that have multiple candidates
    var secondaryCandidates: [MediaCandidate] {
        let candidates = listedCandidates
        let primaryCandidatesList = primaryCandidates
        let primaryIDs = Set(primaryCandidatesList.map(\.id))
        let remaining = candidates.filter { !primaryIDs.contains($0.id) }

        // Find which frames and DOM elements have proven selectable media
        let hasSelectableMediaInFrame: (Bool, String, URL?) -> Bool = { isMain, fHost, fURL in
            primaryCandidatesList.contains { $0.supported && $0.isMainFrame == isMain && $0.frameHost == fHost && $0.frameURL == fURL }
        }
        let provenDomIds = Set(primaryCandidatesList.compactMap(\.domElementId))
        let provenMasterURLs = Set(primaryCandidatesList.compactMap { c -> String? in
            if c.isMasterPlaylist, let u = c.url { return u.absoluteString }
            return c.masterURL?.absoluteString
        })
        let provenFamilyKeys = Set(primaryCandidatesList.map(\.distinctVideoKey))

        return remaining.filter { c in
            // Suppress unsupported blob placeholder in frame where selectable media exists
            if !c.supported && hasSelectableMediaInFrame(c.isMainFrame, c.frameHost, c.frameURL) {
                return false
            }
            // Secondary must not re-show resolved family
            if provenFamilyKeys.contains(c.distinctVideoKey) {
                return false
            }
            // Suppress child variants whose master playlist is already selected as primary
            if let m = c.masterURL, provenMasterURLs.contains(m.absoluteString) {
                return false
            }
            // Suppress other proven DOM sibling renditions in secondary as user wants exactly one visible video
            if let domId = c.domElementId, provenDomIds.contains(domId) {
                return false
            }
            return true
        }
    }

    /// "전체를 다운로드로 보내기": runs the per-item `saveCandidate` (same provenance checks, no recording intent)
    /// over a snapshot of the current list. The loop stops as soon as the session or page generation changes.
    func saveAllCandidates(quality: [String: Int] = [:]) {
        guard let app = appModel else { return }
        let snapshot = bulkSendableCandidates.filter { downloadJob(forVideo: $0, in: app.serviceOwner.jobs) == nil }
        guard !snapshot.isEmpty else {
            app.setDropFeedback("다운로드로 보낼 수 있는 영상이 없습니다.")
            return
        }
        let token = sessionToken
        let gen = generation
        let jobIdsBefore = Set(app.jobs.map(\.id))
        var added = 0
        var skipped = 0
        var staleStop = false
        app.performQueueBatch {
            for c in snapshot {
                guard token == sessionToken, gen == generation else {
                    staleStop = true
                    break
                }
                if let id = saveCandidate(c, quality: quality[c.id]), !jobIdsBefore.contains(id) {
                    added += 1
                } else {
                    skipped += 1
                }
            }
        }
        if staleStop {
            app.setDropFeedback("페이지가 바뀌어 전송을 중단했습니다. (\(added)개 추가)")
        } else if skipped > 0 {
            app.setDropFeedback("\(added)개 영상을 다운로드로 보냈습니다. (\(skipped)개 제외)")
        } else {
            app.setDropFeedback("\(added)개 영상을 다운로드로 보냈습니다.")
        }
    }

    /// Entries the content rules removed from the list (lead-in, preview), with why. Shown folded, never savable.
    var excludedCandidates: [(candidate: MediaCandidate, reason: String)] {
        let hidden = traitVerdict.hidden
        return candidates.compactMap { c in hidden[c.id].map { (c, $0) } }
    }

    /// Saves the chosen resolution of a video: a separately listed rendition of that height when the page has one,
    /// else the same entry with a height cap (the normal quality step picks it from the playlist).
    @discardableResult
    func saveCandidate(_ c: MediaCandidate, quality: Int?) -> String? {
        guard let quality else { return saveCandidate(c) }
        if c.variantHeights.isEmpty, c.reportedHeight != quality,
           let rendition = listedCandidates.first(where: {
               $0.supported && $0.distinctVideoKey == c.distinctVideoKey && $0.reportedHeight == quality
           }) {
            return saveCandidate(rendition)
        }
        return saveCandidate(c, maxHeight: quality)
    }

    /// The download this video already has: one queued from this list, else a finished or running one for the same
    /// address. A failed direct page download is not returned (it can only be chosen again from the list).
    func downloadJob(forVideo c: MediaCandidate, in jobs: [JobRecord]) -> JobRecord? {
        guard let app = appModel else { return nil }
        let renditions = [c] + listedCandidates.filter { $0.id != c.id && $0.distinctVideoKey == c.distinctVideoKey }
        for rendition in renditions {
            if let id = queuedJobs[rendition.id], isLiveQueuedJob(id), let job = jobs.first(where: { $0.id == id }) { return job }
        }
        for rendition in renditions {
            if let url = rendition.url, let job = app.existingMediaJob(url) { return job }
        }
        return nil
    }

    /// The open page's own http(s) address at this moment, for "send to downloader". Never the address field text.
    var downloaderPageAddress: URL? {
        guard !isShowingHome, let url = webView?.url ?? currentURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// "현재 페이지 분석": the existing yt-dlp page extraction with this session.
    func analyzePage() {
        guard let url = currentURL, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        appModel?.addJobFromLoginPage(url, route: viewRoute)
    }

    // MARK: WKNavigationDelegate

    /// A page the user deliberately opened from a link/pop-up on another site: with connection assist on, its site is
    /// allowed first (explicit user action, not a wildcard) and it is opened through the same proxy path.
    private func openUserInitiated(_ url: URL, in wv: WKWebView, asDownload: Bool = false) -> Bool {
        guard let connection = routeConnection, connection.enabled, let host = url.host,
              !connection.covers(host: host) else { return false }
        if connection.autoAllowPublicConfirmed {
            return false
        }
        connection.allowSite(forURL: url.absoluteString)
        loadWhenAllowed(url, in: wv, asDownload: asDownload)
        return true
    }

    /// Route a destination must use regardless of what this page inherited: its explicit choice. On a view that is only
    /// on the system connection because of the direct fallback, only the one replay request (exact original address;
    /// every redirect is cancelled in decidePolicyFor) may stay there; every other destination, fresh navigation,
    /// reload and new tab goes back to the saved explicit choice or the normal default, so the fallback never spreads
    /// or outlives the one chain it was made for.
    func routeNeeded(forHost host: String?, app: AppModel, forNewTab: Bool = false) -> BrowsingRoute? {
        guard let fallbackHost = directFallbackHost else { return app.explicitRoute(forHost: host) }
        if !forNewTab, directFallbackChain, SiteRouteRules.normalizedHost(host) == fallbackHost { return nil }
        return app.explicitRoute(forHost: host) ?? app.defaultRoute
    }

    /// True when the helper recorded a policy refusal of this host since the page started, or cannot be consulted.
    private func hasPolicyRefusal(forHost host: String) -> Bool {
        let policyCodes: Set<String> = ["private_address", "not_allowed", "bad_host", "port_denied", "bad_request"]
        guard let helper = routeConnection else { return true }
        let records = helper.refusals(forClient: ConnectionManager.browserClient, since: pageStartedAt)
        return records.contains(where: { $0.host == host && policyCodes.contains($0.code) })
    }

    /// A provisional address navigation through connection assist failed to connect. Only an offer is recorded (a visible
    /// button); nothing is sent over the system connection until the user clicks it. Everything unproven fails closed.
    private func offerDirectRetry(_ error: Error, navigation: WKNavigation?) {
        clearDirectRetryOffer()
        guard let app = appModel, recoveryEnabled, let wv = webView,
              viewRoute == .assist, directFallbackHost == nil,
              let navigation, let current = currentNavigation, navigation === current,
              let retry = safeRetryRequest, retry.attemptId == logicalAttemptId, retry.sessionToken == sessionToken,
              retry.url.scheme?.lowercased() == "https", retry.request.httpMethod == "GET",
              currentMainFrameMethod == "GET",
              retry.request.httpBody == nil, retry.request.httpBodyStream == nil,
              retry.request.allHTTPHeaderFields?.isEmpty ?? true,
              retry.programmaticAddress, retry.url.user == nil, retry.url.password == nil,
              retry.url.query == nil, retry.url.port == nil || retry.url.port == 443,
              let host = SiteRouteRules.normalizedHost(retry.url.host), host == chainOriginHost,
              SiteRouteRules.isRoutable(host: host),
              app.explicitRoute(forHost: host) != .direct, app.route(forHost: host) == .assist else { return }
        let ns = error as NSError
        let connectionClass: Set<Int> = [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                                         NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed]
        guard ns.domain == NSURLErrorDomain, connectionClass.contains(ns.code),
              let failing = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL,
              Self.withoutFragment(failing) == Self.withoutFragment(retry.url) else { return }
        // The helper's records are only a negative signal (they cannot be bound to this one request): any policy refusal
        // of this host since the page started (private/loopback address, not allowed, bad host/port) means no offer.
        guard !hasPolicyRefusal(forHost: host) else { return }
        directRetryBinding = DirectRetryBinding(url: retry.url, host: host, attemptId: logicalAttemptId,
                                                sessionToken: sessionToken, navigation: navigation, view: wv)
        directRetryOffer = DirectRetryOffer(host: host)
        modeNotice = "연결 도움으로 \(host)을(를) 열지 못했습니다. 아래 버튼을 누르면 이 주소 하나만 연결 도움 없이(일반 연결로) 한 번 다시 엽니다. 연결 도움의 보호(사설망 차단 등)가 적용되지 않고, 이 사이트의 저장된 켜짐/꺼짐은 바뀌지 않으며, 다른 주소로 이동시키면 따라가지 않습니다. 쿠키·로그인 저장소는 따로입니다."
    }

    /// The "일반 연결로 한 번 다시 열기" button. Re-validates that the offer still belongs to the current attempt, session,
    /// view and failed navigation, consumes it first, then opens exactly the original address once on the system connection.
    func retryOnceDirect() {
        guard let binding = directRetryBinding, directRetryOffer != nil else { return }
        clearDirectRetryOffer()   // consumed: a second click or a later failure cannot reuse it
        guard let app = appModel, let wv = webView, binding.view === wv, !isShowingHome,
              binding.attemptId == logicalAttemptId, binding.sessionToken == sessionToken,
              let current = currentNavigation, current === binding.navigation,
              viewRoute == .assist, directFallbackHost == nil,
              app.explicitRoute(forHost: binding.host) != .direct, app.route(forHost: binding.host) == .assist else {
            modeNotice = nil
            return
        }
        // Late refusal events may have arrived after the offer was made: re-check just before reopening.
        guard !hasPolicyRefusal(forHost: binding.host) else {
            modeNotice = nil
            return
        }
        let url = binding.url
        rebuildView(route: .direct, url: url, fallbackHost: binding.host)
        modeNotice = "\(binding.host) 주소 하나를 연결 도움 없이 일반 연결로 한 번 다시 열었습니다. 이 사이트의 저장된 연결 설정(켜짐/꺼짐)은 바뀌지 않았고, 다시 불러오기·새 이동·새 탭은 원래 설정을 따릅니다. 다른 주소로 이동시키면 따라가지 않으며, 일반 연결은 로그인 저장소가 따로입니다."
    }

    /// The navigation's destination has an explicit choice for another route. A plain GET is cancelled here and reopened
    /// in a replacement view on the right store; anything else (POST, a body, credentials in the address) is cancelled
    /// and reported, never resent through a different connection.
    private func switchRouteForNavigation(_ action: WKNavigationAction, in wv: WKWebView, to route: BrowsingRoute,
                                          url: URL) -> WKNavigationActionPolicy {
        guard Self.isReplayable(action.request) else {
            let method = action.request.httpMethod?.uppercased() ?? "GET"
            lastError = "이 사이트는 \(route.label)(으)로 열도록 설정되어 있지만, 현재 연결에서 보낸 \(method) 요청은 다른 연결로 안전하게 다시 보낼 수 없어 열지 않았습니다. 주소를 직접 열어 주세요."
            return .cancel
        }
        // A link with the HTML `download` attribute keeps its save intent on the replacement view (http(s) only, as
        // startLoad enforces); the route's store / proxy / credentials come from the rebuilt view, unchanged.
        let asDownload = action.shouldPerformDownload
        let token = sessionToken
        Task { @MainActor [weak self, weak wv] in
            guard let self, let wv, self.webView === wv, self.sessionToken == token else { return }
            self.rebuildView(route: route, url: url, asDownload: asDownload)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let policy = await decideNavigationAction(webView, navigationAction)
        // Link with the HTML `download` attribute (pdf, image, ...): WebKit would otherwise just display it. Every check
        // above has already allowed this request; only http(s) is turned into a save.
        if policy == .allow, navigationAction.shouldPerformDownload,
           let scheme = navigationAction.request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            // 아직 보지 않은 미리보기 페이지는 파일을 저장하지 않는다.
            if isUnseenPreview {
                if navigationAction.targetFrame?.isMainFrame == true {
                    failPreview("파일 내려받기 주소는 미리보기를 만들지 않습니다", retryable: false)
                }
                return .cancel
            }
            return .download
        }
        return policy
    }

    private func isPermittedClaudeAuthSource(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        guard components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "claude.ai",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443 else {
            return false
        }
        return components.path == "/login/popup-google-auth" || components.path == "/login/popup-google-auth/"
    }

    private func handleClaudeGoogleAuthHandoffIfNeeded(
        _ webView: WKWebView,
        _ navigationAction: WKNavigationAction,
        url: URL
    ) -> Bool {
        guard webView === self.webView,
              sawProjectID == nil,
              let app = appModel,
              app.browser === self,
              app.selectedTab == .browser,
              let window = webView.window,
              window.isVisible,
              navigationAction.sourceFrame.isMainFrame,
              !navigationAction.shouldPerformDownload,
              let sourceURL = navigationAction.sourceFrame.request.url,
              isPermittedClaudeAuthSource(sourceURL),
              let committedURL = popupCommittedURL,
              isPermittedClaudeAuthSource(committedURL) else {
            return false
        }

        let origin = navigationAction.sourceFrame.securityOrigin
        guard origin.protocol.lowercased() == "https",
              origin.host.lowercased() == "claude.ai",
              origin.port == 0 || origin.port == 443 else {
            return false
        }

        if let targetFrame = navigationAction.targetFrame, !targetFrame.isMainFrame {
            return false
        }

        guard let dest = URLComponents(url: url, resolvingAgainstBaseURL: false),
              dest.scheme?.lowercased() == "claude",
              dest.host?.lowercased() == "login",
              dest.path == "/google-auth",
              dest.user == nil,
              dest.password == nil,
              dest.port == nil,
              dest.fragment == nil else {
            return false
        }

        let queryItems = dest.queryItems ?? []
        let codes = queryItems.filter { $0.name == "code" }
        let nonces = queryItems.filter { $0.name == "hop_nonce" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty,
              nonces.count == 1, let nonce = nonces.first?.value, !nonce.isEmpty else {
            return false
        }

        guard let grant = claudeManualAuthGrant else { return false }
        claudeManualAuthGrant = nil
        guard grant.sessionToken == sessionToken,
              grant.generation == generation,
              grant.committedURL == committedURL,
              grant.timestamp.duration(to: .now) <= .seconds(1) else {
            return false
        }

        guard let applicationURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") else {
            return false
        }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(applicationURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return false
        }

        var requirement: SecRequirement?
        let reqString = "identifier \"com.anthropic.claudefordesktop\" and anchor apple generic and certificate leaf[subject.OU] = \"Q6L2SF6YDW\"" as CFString
        guard SecRequirementCreateWithString(reqString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(staticCode, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess else {
            return false
        }

        lastError = nil
        guard outstandingClaudeHandoffAttemptID == nil else {
            return true
        }
        let attemptID = UUID()
        outstandingClaudeHandoffAttemptID = attemptID

        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([url], withApplicationAt: applicationURL, configuration: configuration) { [weak self] _, error in
            Task { @MainActor [weak self] in
                guard let self, self.outstandingClaudeHandoffAttemptID == attemptID else { return }
                self.outstandingClaudeHandoffAttemptID = nil
                if error != nil {
                    self.lastError = "Claude 앱을 열지 못했습니다."
                }
            }
        }
        return true
    }

    private func decideNavigationAction(_ webView: WKWebView, _ navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard webView === self.webView else { return .cancel }
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        if handleClaudeGoogleAuthHandoffIfNeeded(webView, navigationAction, url: url) {
            return .cancel
        }
        if scheme == "magnet" {
            // `LinkMenuCapture` takes over a real click on a magnet link before WebKit navigates. What still arrives
            // here (script, redirect, hidden or unverifiable frame, new-window request) never starts a download and
            // never opens a tab or another app.
            lastError = "자동으로 열렸거나 확인할 수 없는 마그넷 요청은 받지 않았습니다. 받으려면 마그넷 링크를 직접 눌러 주세요."
            return .cancel
        }
        if Self.isExternalAppURL(url) {
            // One common path for anchor clicks, location.href assignments, redirects, new-window requests and
            // sub-frame navigations; the dedicated handlers above keep magnet and Claude-specific behavior.
            _ = openExternalAppURL(url, page: webView.url, committed: popupCommittedURL)
            return .cancel
        }
        if url.scheme?.lowercased() == "file" {
            if navigationAction.targetFrame?.isMainFrame == true {
                if let authURL = authorizedPlannerReportURL,
                   let pid = sawProjectID,
                   url.standardizedFileURL.resolvingSymlinksInPath() == authURL.standardizedFileURL.resolvingSymlinksInPath(),
                   SAWReport.validatedURL(SAWArtifact(title: "", filename: authURL.lastPathComponent, fileURL: authURL.path), projectID: pid) == authURL {
                    return .allow
                }
                if let authExtURL = authorizedExternalHTMLURL,
                   url.standardizedFileURL.resolvingSymlinksInPath() == authExtURL.standardizedFileURL.resolvingSymlinksInPath() {
                    return .allow
                }
            }
            return .cancel
        }

        if authorizedPlannerReportURL != nil,
           navigationAction.navigationType == .linkActivated,
           let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
           url.user == nil, url.password == nil {
            if let pid = sawProjectID {
                let session = sawWorkspace?.existingSession(for: pid)
                _ = session?.newTab(url: url)
            }
            return .cancel
        }

        if navigationAction.targetFrame == nil {
            // New-window request (target=_blank, window.open): not a navigation of this page. Only the scheme rules are
            // checked here; createWebViewWith makes the tab and WebKit performs the one request (method and body
            // included) there. Nothing is loaded into this view and this page's main-frame state stays untouched.
            if scheme == "https" || scheme == "http" { return .allow }
            if url.absoluteString == "about:blank" { return .allow }
            lastError = "이 브라우저에서는 http/https 웹 페이지만 열 수 있습니다. 다른 앱이나 파일을 여는 요청은 막았습니다."
            return .cancel
        }
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        if isMain { clearDirectRetryOffer() }
        if isMain, directFallbackChain, Self.withoutFragment(url) != directFallbackURL {
            // Redirect (any host, scheme or port) during the one fallback replay: never followed on this connection.
            directFallbackChain = false
            lastError = "시스템 연결로 보낸 새 요청이 다른 주소로 이동시켜 열지 않았습니다. 이동하려면 주소를 직접 열어 주세요."
            return .cancel
        }
        if isMain { adWallWillNavigate(to: url) }
        if isMain, scheme == "http" || scheme == "https", let app = appModel,
           let needed = routeNeeded(forHost: url.host, app: app), needed != viewRoute {
            // Same-tab cross-site navigation (also the first real request of a pop-up that started on about:blank) to a
            // site with its own explicit choice: this view's store / proxy cannot serve it.
            return switchRouteForNavigation(navigationAction, in: webView, to: needed, url: url)
        }
        if isMain {
            if (isOrdinaryBrowsingTab || isUnseenPreview), scheme == "https",
               Self.isMLBPARKSameSiteArticleURL(url),
               (navigationAction.request.httpMethod?.uppercased() ?? "GET") == "GET" {
                if case .returnedToNotice(let savedArticle) = mlbparkLoginState,
                   Self.withoutFragment(url) == Self.withoutFragment(savedArticle) {
                    // Keep the explicit return action state so the notice handler can reload the saved article.
                } else {
                    mlbparkLoginState = .openingArticle(articleURL: url)
                }
            }
            if isOrdinaryBrowsingTab && (scheme == "https" || scheme == "http") && navigationAction.navigationType != .backForward && Self.looksLikeLogoutURL(url) {
                pendingAutoLogin = nil
                cancelPendingAutoLoginCheck()
                if let cur = currentURL ?? popupCommittedURL, let curOrigin = SiteCredentialStore.canonicalOrigin(for: cur) {
                    appModel?.noteExplicitLogout(forOrigin: curOrigin)
                }
                if let destOrigin = SiteCredentialStore.canonicalOrigin(for: url) {
                    appModel?.noteExplicitLogout(forOrigin: destOrigin)
                }
            }
            if isOrdinaryBrowsingTab && scheme == "https",
               let policy = handleMLBPARKNavigationAction(webView, navigationAction, url: url) {
                return policy
            }
            if scheme == "https", let host = url.host, let session = appModel?.session {
                let store = webView.configuration.websiteDataStore
                await session.restoreSessionCookiesIfNeeded(forHost: host, store: store)
                guard webView === self.webView, self.appModel?.session === session else { return .cancel }
            }

            let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
            let methodChanged = method != currentMainFrameMethod
            let urlChanged = url != lastMainFrameURL
            currentMainFrameMethod = method

            var isExplicitUserNav = false
            if isAutoReloading {
                isAutoReloading = false
            } else if navigationAction.navigationType == .linkActivated
                        || navigationAction.navigationType == .backForward
                        || navigationAction.navigationType == .reload {
                if navigationAction.navigationType == .linkActivated, !restoredForwardURLs.isEmpty {
                    restoredForwardURLs = []
                    syncHistoryState()
                }
                startNewLogicalAttempt()
                recoveryEnabled = true
                isExplicitUserNav = true
            }

            if methodChanged || urlChanged || isExplicitUserNav {
                cancelScheduledRecovery()
                lastMainFrameURL = url
                let plainRequest = Self.isReplayable(navigationAction.request)
                    && navigationAction.request.value(forHTTPHeaderField: "Authorization") == nil
                    && navigationAction.request.value(forHTTPHeaderField: "Proxy-Authorization") == nil
                if plainRequest, chainOriginHost == nil { chainOriginHost = SiteRouteRules.normalizedHost(url.host) }
                if method == "GET", plainRequest, let safeReq = Self.createSafeGETRequest(for: url) {
                    safeRetryRequest = SafeRetryRequest(
                        request: safeReq,
                        url: url,
                        attemptId: logicalAttemptId,
                        sessionToken: sessionToken,
                        helperGeneration: routeConnection?.generation ?? 0,
                        programmaticAddress: false
                    )
                } else {
                    safeRetryRequest = nil
                }
            }
        }
        if scheme == "http" || scheme == "https" {
            if isMain && routeConnection != nil {
                if awaitsHelperPolicyForFirstNavigation {
                    // First http(s) request of a pop-up tab (also after an about:blank start): WebKit itself performs this
                    // one request (any method, same body) once the helper confirmed the policy for exactly this URL;
                    // nothing is loaded by hand or resent. The flag stays set until such a request was allowed.
                    guard let connection = routeConnection, connection.isReady,
                          url.user == nil, url.password == nil, let host = url.host, !host.isEmpty else {
                        lastError = "페이지를 열지 않았습니다: 연결 도움이 준비되지 않았거나 주소를 확인할 수 없습니다."
                        return .cancel
                    }
                    awaitsHelperPolicyForFirstNavigation = false
                    if connection.autoAllowPublicConfirmed {
                        notice = nil
                        pageStartedAt = Date()
                        return .allow
                    }
                    let token = sessionToken
                    let helperGen = connection.generation
                    let mode = viewMode
                    let requestURL = url
                    let requestMethod = navigationAction.request.httpMethod?.uppercased() ?? "GET"
                    policyTicket += 1
                    let ticket = policyTicket
                    postPendingNotice("연결 도움에 이 사이트 허용을 적용하는 중...")
                    connection.allowSite(forURL: requestURL.absoluteString)
                    let problem: String? = await withCheckedContinuation { cont in
                        connection.awaitPolicyApplied { cont.resume(returning: $0) }
                    }
                    guard self.webView === webView, sessionToken == token, policyTicket == ticket,
                          viewMode == mode, mode == helperGen,
                          let now = routeConnection, now.enabled, now.isReady, now.generation == helperGen,
                          navigationAction.request.url == requestURL,
                          (navigationAction.request.httpMethod?.uppercased() ?? "GET") == requestMethod else {
                        if self.webView === webView, sessionToken == token, policyTicket == ticket { awaitsHelperPolicyForFirstNavigation = true }
                        return .cancel
                    }
                    notice = nil
                    if let problem = problem {
                        awaitsHelperPolicyForFirstNavigation = true
                        lastError = "페이지를 열지 않았습니다: " + problem
                        return .cancel
                    }
                    pageStartedAt = Date()
                    return .allow
                }
                if navigationAction.navigationType == .linkActivated,
                   (navigationAction.request.httpMethod ?? "GET") == "GET", openUserInitiated(url, in: webView, asDownload: navigationAction.shouldPerformDownload) {
                    return .cancel
                }
            }
            return .allow
        }
        if !isMain && ["about", "data", "blob"].contains(scheme) { return .allow }
        if isMain && scheme == "about" && url.absoluteString == "about:blank" { return .allow }
        lastError = "이 브라우저에서는 http/https 웹 페이지만 열 수 있습니다. 다른 앱이나 파일을 여는 요청은 막았습니다."
        return .cancel
    }

    private static func permissionsPolicyDeniesGeolocation(_ header: String) -> Bool {
        header.split(separator: ",").contains {
            $0.replacingOccurrences(of: " ", with: "").lowercased() == "geolocation=()"
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard webView === self.webView else { return .cancel }
        if let url = navigationResponse.response.url, Self.isExternalAppURL(url) {
            // A redirect/response that lands on an app protocol follows the same common launch path.
            _ = openExternalAppURL(url, page: webView.url, committed: popupCommittedURL)
            return .cancel
        }
        if navigationResponse.isForMainFrame {
            if let httpResponse = navigationResponse.response as? HTTPURLResponse,
               let policyHeader = httpResponse.value(forHTTPHeaderField: "Permissions-Policy"),
               Self.permissionsPolicyDeniesGeolocation(policyHeader) {
                geolocationPermissionsPolicyDeniedURL = httpResponse.url ?? navigationResponse.response.url
            } else {
                geolocationPermissionsPolicyDeniedURL = nil
            }
        }
        if navigationResponse.isForMainFrame, let url = navigationResponse.response.url,
           let kind = MediaDiscovery.kind(forMIME: navigationResponse.response.mimeType),
           let valid = MediaDiscovery.validate(rawURL: url.absoluteString, reportedKind: kind.rawValue, source: "element") {
            let clean = valid.0
            if navigationResponse.canShowMIMEType {
                // Becomes a candidate of the media page once it commits.
                pendingResponseCandidate = clean
                pendingResponseKind = valid.1
            } else {
                // Not displayable (e.g. MKV): offered from the page that linked to it, which stays open.
                addCandidate(url: clean, kind: valid.1, title: clean.lastPathComponent, isMainFrame: true,
                             frameHost: clean.host ?? "", page: currentURL ?? clean)
                notice = "이 영상 파일은 오른쪽 목록에서 'MP4로 저장'으로 받을 수 있습니다."
                return .cancel
            }
        }
        let isAttachment = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased()
            .trimmingCharacters(in: .whitespaces).hasPrefix("attachment") == true
        if navigationResponse.isForMainFrame && (!navigationResponse.canShowMIMEType || isAttachment) {
            if isUnseenPreview {
                failPreview("파일 내려받기 주소는 미리보기를 만들지 않습니다", retryable: false)
                return .cancel
            }
            // Ordinary file (zip, dmg, pdf attachment, ...): WebKit saves it itself via a WKDownload (see below).
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        // The app model owns the transfer and lists it with the other downloads (see FileDownloadCoordinator).
        if let app = appModel { app.fileDownloads.adopt(download) } else { download.cancel { _ in } }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        if let app = appModel { app.fileDownloads.adopt(download) } else { download.cancel { _ in } }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        lastError = nil
        if webView === self.webView {
            cancelPendingAutoLoginCheck()
            outstandingClaudeHandoffAttemptID = nil
            claudeManualAuthGrant = nil
            popupCommittedURL = nil
            webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = onOpenSAWPopup == nil
            guard !isShowingHome else { return }
            isShowingHome = false
            cancelPendingLocationPermissionSheet()
            geolocationCoordinator.cancelAll(reasonCode: 3, message: "Location request cancelled.")
            clearDirectRetryOffer()
            currentNavigation = navigation
            pageStartedAt = Date()
        }
    }

    private func recordVisitIfNeeded(for url: URL?, title: String) {
        guard let url = url else { return }
        guard !Self.isNaverMapPCWithLocationQuery(url) else { return }
        // Distinguish a real opened top-level page in a user-facing browser tab
        // from subresources/placeholder home/no real page or hidden background tooling.
        guard !isShowingHome, !isUnseenPreview else { return }
        guard appModel?.tabs.contains(where: { $0 === self }) == true else { return }
        guard self.webView != nil else { return }
        if let last = lastRecordedVisitURL, last == url {
            return
        }
        lastRecordedVisitURL = url
        currentHistoryID = appModel?.visitHistory.recordVisit(urlString: url.absoluteString, title: title)
        scheduleHistoryPreview(for: url)
    }

    /// Retry gaps (ns) for the history thumbnail: lazy-loaded and late-rendered main images are picked up on later tries.
    private static let historyPreviewGaps: [UInt64] = [950_000_000, 1_200_000_000, 2_000_000_000, 3_500_000_000]

    /// 공개 http(s) 웹페이지만 (localhost, 사설/링크로컬 IP, .local/.internal, 점 없는 내부 호스트 제외).
    private static func isPublicWebURL(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), host.contains("."), host != "localhost" else { return false }
        if host.hasSuffix(".local") || host.hasSuffix(".internal") || host.hasSuffix(".localhost") || host.hasSuffix(".lan") { return false }
        if host.contains(":") { return false }
        let p = host.split(separator: ".").compactMap { Int($0) }
        if p.count == 4 {
            if p[0] == 10 || p[0] == 127 || p[0] == 0 || (p[0] == 169 && p[1] == 254) || (p[0] == 192 && p[1] == 168) || (p[0] == 172 && (16...31).contains(p[1])) { return false }
        }
        return true
    }

    private static func isAliExpressItemPage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              host == "aliexpress.com" || host.hasSuffix(".aliexpress.com") else { return false }
        return url.path.range(of: #"^/item/\d+\.html$"#, options: .regularExpression) != nil
    }

    private static func isCoupangItemPage(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(), host == "coupang.com" || host.hasSuffix(".coupang.com") else { return false }
        return url.path.range(of: #"^/vp/products/\d+/?$"#, options: .regularExpression) != nil
    }

    /// Only https://thumbnail*.coupangcdn.com/thumbnails/... or https://image*.coupangcdn.com/image/... is fetched (query dropped).
    private static func trustedCoupangImageURLs(from raw: String) -> [URL] {
        guard let u = URL(string: raw), u.scheme?.lowercased() == "https", u.user == nil, u.password == nil,
              u.port == nil, let host = u.host?.lowercased(),
              host.range(of: #"^(thumbnail|image)\d{0,3}\.coupangcdn\.com$"#, options: .regularExpression) != nil,
              u.path.hasPrefix(host.hasPrefix("thumbnail") ? "/thumbnails/" : "/image/"),
              u.path.count < 400, !u.path.contains("..") else { return [] }
        var c = URLComponents()
        c.scheme = "https"; c.host = host; c.percentEncodedPath = u.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? ""
        return c.url.map { [$0] } ?? []
    }

    /// Only https://*.aliexpress-media.com/kf/<file>.<jpg|jpeg|png|webp> is fetched. Size/format suffixes that follow the
    /// extension (e.g. `_960x960q75.jpg_.avif`) are removed so a decodable original is requested; the query is dropped.
    private static func trustedAliImageURLs(from raw: String) -> [URL] {
        guard let u = URL(string: raw), u.scheme?.lowercased() == "https", u.user == nil, u.password == nil,
              u.port == nil, let host = u.host?.lowercased(), host.hasSuffix(".aliexpress-media.com"),
              u.path.hasPrefix("/kf/"), u.path.count < 300 else { return [] }
        var results: [URL] = []
        func make(_ path: String) {
            var c = URLComponents()
            c.scheme = "https"; c.host = host; c.percentEncodedPath = path
            if let r = c.url, !results.contains(r) { results.append(r) }
        }
        let path = u.path
        if let r = path.range(of: #"\.(jpe?g|png|webp)"#, options: [.regularExpression, .caseInsensitive]) {
            make(String(path[..<r.upperBound]).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")
        }
        if !path.lowercased().hasSuffix(".avif"), !path.lowercased().contains(".avif") {
            make(path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")
        }
        return results
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Cookie-less, credential-less, referrer-less, redirect-less fetch with a hard byte cap; returns a downsampled JPEG.
    private static func fetchAliThumbnailJPEG(_ url: URL, configure: (URLSessionConfiguration) -> Void) async -> Data? {
        let maxBytes = 6_000_000
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        configure(config)
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        request.setValue("image/jpeg,image/png,image/webp", forHTTPHeaderField: "Accept")
        guard let (bytes, response) = try? await session.bytes(for: request, delegate: NoRedirectDelegate()),
              let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              let type = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
              type.hasPrefix("image/jpeg") || type.hasPrefix("image/png") || type.hasPrefix("image/webp"),
              http.expectedContentLength <= Int64(maxBytes) else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes || Task.isCancelled { return nil }
            }
        } catch { return nil }
        guard data.count > 512, let src = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(src) >= 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w >= 100, h >= 76, w * h <= 40_000_000 else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 400
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    private func scheduleHistoryPreview(for url: URL) {
        historyPreviewTask?.cancel()
        guard let id = currentHistoryID, let view = webView,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              view.configuration.websiteDataStore.isPersistent else { return }
        if historyPreviewSavedID == id { return }
        let isAliItem = Self.isAliExpressItemPage(url)
        let isCoupangItem = Self.isCoupangItemPage(url)
        historyPreviewTask = Task { @MainActor [weak self, weak view] in
            @MainActor func isCurrent() -> Bool {
                guard !Task.isCancelled, let self, let view, self.webView === view,
                      self.currentHistoryID == id, view.url == url, !view.isLoading,
                      !self.isShowingHome, !self.isUnseenPreview, let app = self.appModel,
                      app.tabs.contains(where: { $0 === self }),
                      app.visitHistory.items.contains(where: { $0.id == id && !$0.isRedacted }) else { return false }
                return true
            }
            // Sensitive pages return null; an AliExpress item page additionally reports its main-image URLs.
            // The crop box needs the image fully painted and on top (5 sample points), so it is retried as it lazy-loads.
            let script = #"""
            (() => {
              if (document.querySelector('input[type=password],input[autocomplete^="cc-"],input[autocomplete="one-time-code"],input[autocomplete$="-password"],input[inputmode="numeric"][maxlength="6"],input[name*="otp" i],input[id*="otp" i],input[name*="cvc" i],input[name*="cvv" i],input[name*="cardnum" i],input[name*="card-num" i],input[name*="passwd" i],input[name*="ssn" i],input[name*="captcha" i]') ||
                  /(?:otp|verify|verification|2fa|mfa|pay\b|billing|인증|비밀번호|결제)/i.test(location.pathname) ||
                  /(?:login|signin|checkout|payment|account|mail|bank|wallet|health|patient|medical|profile|messages|inbox|auth\.|\/auth\b)/i.test(location.hostname+location.pathname))
                return null;
              const urls = [];
              if (isAli) {
                const add = r => { try { const u = new URL(r, document.baseURI); if (u.protocol === 'https:' && !urls.includes(u.href)) urls.push(u.href); } catch (_) {} };
                const m = document.querySelector('img[class*="magnifier--image"]');
                if (m) { add(m.currentSrc); add(m.getAttribute('src')); add(m.getAttribute('data-src')); add(m.getAttribute('data-lazy-src')); }
                add(document.querySelector('meta[property="og:image"]')?.content);
              }
              let pool = document.images;
              if (isAli) pool = document.querySelectorAll('img[class*="magnifier--image"]');
              if (isCoupang) {
                // Product main image only (never recommendations): og:image and the main gallery image.
                const add = r => { try { if (!r) return; const u = new URL(r, document.baseURI); if (u.protocol === 'https:' && !urls.includes(u.href)) urls.push(u.href); } catch (_) {} };
                const mains = Array.from(document.querySelectorAll('img.prod-image__detail, .prod-image__detail img, .prod-image__item img, .twc-prod-image img, .prod-image img'));
                for (const m of mains.slice(0, 3)) { add(m.currentSrc); add(m.getAttribute('src')); add(m.getAttribute('data-src')); add(m.getAttribute('data-lazy-src')); }
                add(document.querySelector('meta[property="og:image"]')?.content);
                pool = mains;
              }
              // A hit is fine if it is the image itself or a text-free wrapper around it (not a banner/popup/consent overlay).
              // Only the image, its descendants, or a near (<=3 levels), text-free, visible wrapper of similar size qualify.
              const clear = (img, el) => {
                if (!el) return false;
                if (el === img) return true;
                if ((el.innerText || '').trim()) return false;
                if (img.contains(el)) return true;
                let p = img, n = 0;
                while (p && n < 3) { p = p.parentElement; n++; if (p === el) break; }
                if (p !== el) return false;
                const cs = getComputedStyle(el);
                if (cs.visibility === 'hidden' || cs.display === 'none' || parseFloat(cs.opacity) === 0) return false;
                const a = img.getBoundingClientRect(), b = el.getBoundingClientRect();
                return b.width * b.height <= 2 * a.width * a.height + 1;
              };
              let best = null, score = 0;
              for (const img of pool) {
                if (!img.complete || img.naturalWidth < 100 || img.naturalHeight < 70) continue;
                const r = img.getBoundingClientRect();
                const x = Math.max(0,r.left), y = Math.max(0,r.top);
                const w = Math.min(innerWidth,r.right)-x, h = Math.min(innerHeight,r.bottom)-y;
                if (w < 80 || h < 60 || w/h > 5 || h/w > 5 || w*h <= score) continue;
                if (w*h < 0.5*r.width*r.height) continue;
                if (!clear(img, document.elementFromPoint(x+w*.5,y+h*.5))) continue;
                if ([[.1,.1],[.9,.1],[.1,.9],[.9,.9]].filter(
                    ([u,v]) => clear(img, document.elementFromPoint(x+w*u,y+h*v))).length < 3) continue;
                score = w*h;
                best = [x/innerWidth,y/innerHeight,w/innerWidth,h/innerHeight];
              }
              return { urls: urls, box: best };
            })()
            """#
            let fullScript = "const isAli = \(isAliItem ? "true" : "false"); const isCoupang = \(isCoupangItem ? "true" : "false");\n" + "return " + script
            var fallbackSaved = false
            for gap in Self.historyPreviewGaps {
                var tried = Set<URL>()   // per round: failed images are retried on later rounds, never twice in one
                try? await Task.sleep(nanoseconds: gap)
                guard !Task.isCancelled else { return }
                guard isCurrent(), let self, let view, let app = self.appModel else { continue }
                let store = app.visitHistory
                store.finishVisit(id: id, url: url, title: view.title, jpeg: nil)
                guard let value = try? await view.callAsyncJavaScript(fullScript, arguments: [:], in: nil, contentWorld: .defaultClient),
                      let dict = value as? [String: Any], isCurrent() else {
                    continue   // null = sensitive page (retries stay null) or not ready
                }
                // 1) Main product image from the trusted AliExpress CDN (same photo as the on-page main image).
                if isAliItem, let raws = dict["urls"] as? [String] {
                    for raw in raws {
                        for candidate in Self.trustedAliImageURLs(from: raw) where tried.insert(candidate).inserted {
                            guard isCurrent() else { break }
                            let store0 = view.configuration.websiteDataStore
                            guard let jpeg = await Self.fetchAliThumbnailJPEG(candidate, configure: { $0.proxyConfigurations = store0.proxyConfigurations }), isCurrent() else { continue }
                            store.finishVisit(id: id, url: url, title: view.title, jpeg: jpeg)
                            self.historyPreviewSavedID = id
                            return
                        }
                    }
                }
                if isCoupangItem, let raws = dict["urls"] as? [String] {
                    for raw in raws {
                        for candidate in Self.trustedCoupangImageURLs(from: raw) where tried.insert(candidate).inserted {
                            guard isCurrent() else { break }
                            let store0 = view.configuration.websiteDataStore
                            guard let jpeg = await Self.fetchAliThumbnailJPEG(candidate, configure: { $0.proxyConfigurations = store0.proxyConfigurations }), isCurrent() else { continue }
                            store.finishVisit(id: id, url: url, title: view.title, jpeg: jpeg)
                            self.historyPreviewSavedID = id
                            return
                        }
                    }
                }
                // 2) Crop the dominant, unobstructed visible image from the page itself.
                guard let box = dict["box"] as? [NSNumber], box.count == 4 else {
                    // 큰 사진이 없거나 아직 안 뜸: 보이는 웹페이지 영역을 축소해 빠르게 한 번 저장하고, 이후 라운드에서 대표사진이 뜨면 갱신한다.
                    if !fallbackSaved, Self.isPublicWebURL(url) {
                        let fb = WKSnapshotConfiguration()
                        fb.rect = view.bounds   // WKWebView 영역만 (주소창/데스크톱 제외)
                        fb.snapshotWidth = 240
                        if let image = try? await view.takeSnapshot(configuration: fb), isCurrent(),
                           // 촬영 중 민감 화면으로 바뀌지 않았는지 다시 확인
                           let again = try? await view.callAsyncJavaScript(fullScript, arguments: [:], in: nil, contentWorld: .defaultClient),
                           again is [String: Any], isCurrent(),
                           let bytes = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: bytes),
                           let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.5]) {
                            store.finishVisit(id: id, url: url, title: view.title, jpeg: jpeg, isFallback: true)
                            fallbackSaved = true
                        }
                    }
                    continue
                }
                let bounds = view.bounds
                let rect = CGRect(x: bounds.width * box[0].doubleValue, y: bounds.height * box[1].doubleValue,
                                  width: bounds.width * box[2].doubleValue, height: bounds.height * box[3].doubleValue)
                    .intersection(bounds)
                guard rect.width > 1, rect.height > 1 else { continue }
                let config = WKSnapshotConfiguration()
                config.rect = rect
                config.snapshotWidth = NSNumber(value: min(200, 240 * rect.width / rect.height))
                guard let image = try? await view.takeSnapshot(configuration: config), isCurrent(),
                      let bytes = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: bytes),
                      let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.64]) else { continue }
                store.finishVisit(id: id, url: url, title: view.title, jpeg: jpeg)
                self.historyPreviewSavedID = id
                return
            }
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === self.webView, !isShowingHome else { return }
        guard navigation == nil || currentNavigation == nil || navigation === currentNavigation else { return }
        directFallbackChain = false
        clearDirectRetryOffer()
        isShowingHome = false
        BrowserAdHideManager.shared.cancel(for: self, reapply: false)
        newDocument()
        committedMediaPage = nil

        let committedURL = webView.url
        popupCommittedURL = committedURL
        if let committedURL, !Self.isMLBPARKProviderChainURL(committedURL) {
            mlbparkLoginState = .idle
        }
        // Dynamically update javaScriptCanOpenWindowsAutomatically for committed top-level opener
        let isCommittedAllowed = PopupSitePermissions.shared.isAllowed(url: committedURL)
        webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically = onOpenSAWPopup == nil || isCommittedAllowed

        lastRecordedVisitURL = nil
        recordVisitIfNeeded(for: committedURL, title: webView.title ?? pageTitle)

        if let pending = pendingResponseCandidate, let kind = pendingResponseKind,
           Self.withoutFragment(webView.url) == pending.absoluteString {
            addCandidate(url: pending, kind: kind, title: pending.lastPathComponent, isMainFrame: true,
                         frameHost: pending.host ?? "", page: pending)
            committedMediaPage = pending
        }
        pendingResponseCandidate = nil
        pendingResponseKind = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let cur = currentURL {
            let standardizedCur = cur.standardizedFileURL.resolvingSymlinksInPath()
            if let authURL = authorizedPlannerReportURL,
               standardizedCur == authURL.standardizedFileURL.resolvingSymlinksInPath() {
                return
            }
            if let authExtURL = authorizedExternalHTMLURL,
               standardizedCur == authExtURL.standardizedFileURL.resolvingSymlinksInPath() {
                return
            }
        }
        guard webView === self.webView, !isShowingHome else { return }
        recordVisitIfNeeded(for: webView.url, title: webView.title ?? pageTitle)
        if let url = webView.url, url == lastRecordedVisitURL { scheduleHistoryPreview(for: url) }
        previewPageReady = true
        appModel?.captureTabThumbnail(for: self, force: true)
        scheduleAdWallChecks(for: webView)
        BrowserAdHideManager.shared.reapply(for: self)
        BrowserInteractionUnlock.shared.apply(to: webView, url: webView.url ?? currentURL)
        handleMLBPARKPageFinished(webView)
        scheduleBookmarkThumbnailExtraction(for: webView)
        scheduleAutoLoginAfterPageReady(for: webView)
    }

    private func handleMLBPARKNavigationAction(_ webView: WKWebView, _ navigationAction: WKNavigationAction, url: URL) -> WKNavigationActionPolicy? {
        if Self.isMLBPARKLogoutURL(url) {
            HTDBrowserDefaults.standard.removeObject(forKey: Self.mlbparkNaverChoiceKey)
            mlbparkLoginState = .idle
            return nil
        }

        let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
        if navigationAction.navigationType == .linkActivated,
           navigationAction.sourceFrame.isMainFrame,
           method == "GET",
           Self.isMLBPARKNaverJoinURL(url),
           let sourceURL = navigationAction.sourceFrame.request.url,
           Self.isStandardHTTPS(sourceURL, host: "secure.donga.com", path: "/mlbpark/login.php"),
           let sourceGourl = Self.validatedMLBPARKGourl(from: sourceURL),
           let clickGourl = Self.validatedMLBPARKGourl(from: url),
           Self.withoutFragment(clickGourl) == Self.withoutFragment(sourceGourl) {
            if appModel?.session.isLoginContinuityEnabled(forHost: "secure.donga.com") == true && appModel?.session.isLoginContinuityEnabled(forHost: "mlbpark.donga.com") == true {
                HTDBrowserDefaults.standard.set(true, forKey: Self.mlbparkNaverChoiceKey)
            }
            mlbparkLoginState = .autoNavigatedNaver(articleURL: clickGourl)
            return nil
        }

        if Self.isStandardHTTPS(url, host: "secure.donga.com", path: "/mlbpark/login.php"),
           let articleURL = Self.validatedMLBPARKGourl(from: url) {
            let isNormalGET = method == "GET"
                && navigationAction.navigationType != .backForward
                && navigationAction.navigationType != .reload
            if case .autoNavigatedNaver = mlbparkLoginState {
                // Prevent auto-loop if login.php is reached again in the same attempt.
                mlbparkLoginState = .awaitingLogin(articleURL: articleURL, autoAssistArmed: false)
            } else {
                mlbparkLoginState = .awaitingLogin(articleURL: articleURL, autoAssistArmed: isNormalGET)
            }
            return nil
        }

        if navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .backForward {
            if case .returnedToNotice(let savedArticle) = mlbparkLoginState,
               Self.withoutFragment(url) == Self.withoutFragment(savedArticle),
               method == "GET",
               navigationAction.request.cachePolicy != .reloadIgnoringLocalCacheData {
                mlbparkLoginState = .idle
                let token = sessionToken
                let gen = generation
                DispatchQueue.main.async { [weak self, weak webView] in
                    guard let self, let webView, self.webView === webView,
                          self.sessionToken == token, self.generation == gen, !self.isShowingHome else { return }
                    webView.load(URLRequest(url: savedArticle, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
                }
                return .cancel
            } else if !Self.isMLBPARKPhoneNoticeURL(url) {
                mlbparkLoginState = .idle
            }
        }
        if !Self.isMLBPARKProviderChainURL(url) {
            mlbparkLoginState = .idle
        }
        return nil
    }

    private func handleMLBPARKPageFinished(_ webView: WKWebView) {
        guard (isOrdinaryBrowsingTab || isUnseenPreview), !isShowingHome,
              webView === self.webView, let finishedURL = webView.url else { return }
        if Self.isStandardHTTPS(finishedURL, host: "secure.donga.com", path: "/mlbpark/login.php") {
            guard !isUnseenPreview else { return }
            if case .awaitingLogin(let articleURL, autoAssistArmed: true) = mlbparkLoginState,
               appModel?.session.isLoginContinuityEnabled(forHost: "secure.donga.com") == true && appModel?.session.isLoginContinuityEnabled(forHost: "mlbpark.donga.com") == true,
               HTDBrowserDefaults.standard.bool(forKey: Self.mlbparkNaverChoiceKey) {
                mlbparkLoginState = .autoNavigatedNaver(articleURL: articleURL)
                notice = "저장된 네이버 로그인으로 이동합니다. 다른 계정으로 로그인하려면 뒤로 가거나 취소하세요."
                guard let jsonData = try? JSONSerialization.data(withJSONObject: [articleURL.absoluteString, finishedURL.absoluteString]),
                      let jsonArray = String(data: jsonData, encoding: .utf8) else { return }
                let js = """
                (function() {
                  var args = (\(jsonArray));
                  if (location.href !== args[1]) return;
                  var a = document.querySelector('a.btn_naver');
                  if (!a || !a.href) return;
                  var u;
                  try { u = new URL(a.href); } catch (e) { return; }
                  if (u.protocol !== 'https:' || u.origin !== 'https://secure.donga.com' || u.pathname !== '/membership/join_sns.php') return;
                  if (u.username !== '' || u.password !== '' || u.hash !== '') return;
                  var keys = Array.from(u.searchParams.keys());
                  for (var i = 0; i < keys.length; i++) {
                    if (keys[i] !== 'sid' && keys[i] !== 'gourl') return;
                  }
                  var sids = u.searchParams.getAll('sid');
                  var gourls = u.searchParams.getAll('gourl');
                  if (sids.length !== 1 || sids[0] !== '4') return;
                  if (gourls.length !== 1 || gourls[0] !== args[0]) return;
                  a.click();
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
        } else if Self.isMLBPARKPhoneNoticeURL(finishedURL) {
            let articleURL: URL?
            switch mlbparkLoginState {
            case .openingArticle(let a), .awaitingLogin(let a, _), .autoNavigatedNaver(let a): articleURL = a
            case .returnedToNotice, .idle: articleURL = nil
            }
            guard let target = articleURL, Self.isMLBPARKSameSiteArticleURL(target) else { return }
            mlbparkLoginState = .returnedToNotice(articleURL: target)
            guard let jsonData = try? JSONSerialization.data(withJSONObject: [target.absoluteString, finishedURL.absoluteString]),
                  let jsonArray = String(data: jsonData, encoding: .utf8) else { return }
            let js = """
            (function() {
              var args = (\(jsonArray));
              if (location.href !== args[1]) return;
              if (document.getElementById('htd-mlbpark-return-banner')) return;
              var url = args[0];
              var bar = document.createElement('div');
              bar.id = 'htd-mlbpark-return-banner';
              bar.style.cssText = 'position:sticky;top:0;z-index:2147483647;background:#1f2937;color:#fff;padding:10px 14px;font-size:13px;display:flex;align-items:center;justify-content:space-between;gap:12px;box-shadow:0 2px 6px rgba(0,0,0,0.2);';
              var msg = document.createElement('span');
              msg.textContent = '본인확인/공지 안내 페이지로 이동했습니다. 원래 보던 글로 돌아갈 수 있습니다.';
              var actions = document.createElement('span');
              actions.style.cssText = 'display:flex;align-items:center;gap:8px;flex-shrink:0;';
              var link = document.createElement('a');
              link.href = url;
              link.textContent = '원래 글로 돌아가기';
              link.style.cssText = 'background:#10b981;color:#fff;padding:5px 10px;border-radius:5px;text-decoration:none;font-weight:600;';
              var close = document.createElement('button');
              close.type = 'button';
              close.textContent = '닫기';
              close.style.cssText = 'background:transparent;color:#d1d5db;border:1px solid #4b5563;padding:4px 8px;border-radius:5px;cursor:pointer;';
              close.onclick = function() { bar.remove(); };
              actions.appendChild(link);
              actions.appendChild(close);
              bar.appendChild(msg);
              bar.appendChild(actions);
              if (document.body) { document.body.insertBefore(bar, document.body.firstChild); }
            })();
            """
            webView.evaluateJavaScript(js, completionHandler: nil)
        } else if case .autoNavigatedNaver(let articleURL) = mlbparkLoginState,
                  Self.withoutFragment(finishedURL) == Self.withoutFragment(articleURL) {
            mlbparkLoginState = .idle
        } else if case .openingArticle = mlbparkLoginState,
                  Self.isMLBPARKSameSiteArticleURL(finishedURL) {
            mlbparkLoginState = .idle
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, !isShowingHome else { return }
        guard navigation == nil || currentNavigation == nil || navigation === currentNavigation else { return }
        directFallbackChain = false
        recordAutoLoginNavigationFailureIfNeeded(error)
        offerDirectRetry(error, navigation: navigation)
        report(error)
        failPreviewLoad(error)
    }

    /// 아직 보지 않은 미리보기의 로드 오류는 바로 실패로 끝낸다(취소·정책 중단은 다음 이동이 이어지므로 제외).
    private func failPreviewLoad(_ error: Error) {
        let ns = error as NSError
        guard isUnseenPreview, !previewPageReady,
              !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled),
              !(ns.domain == "WebKitErrorDomain" && ns.code == 102) else { return }
        failPreview("미리보기를 불러오지 못했습니다", retryable: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, !isShowingHome else { return }
        guard navigation == nil || currentNavigation == nil || navigation === currentNavigation else { return }
        directFallbackChain = false
        clearDirectRetryOffer()
        let ns = error as NSError
        // WebKitErrorDomain 204 ("plug-in handled load"): after a direct media response commits, WebKit hands the
        // stream to its built-in player and ends the frame load this way. Expected only for that committed media page.
        if ns.domain == "WebKitErrorDomain" && ns.code == 204, webView === self.webView,
           let media = committedMediaPage, Self.withoutFragment(webView.url) == media.absoluteString {
            return
        }
        recordAutoLoginNavigationFailureIfNeeded(error)
        report(error)
        failPreviewLoad(error)
    }

    private func report(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }   // frame load interrupted (policy cancel)
        guard recoveryEnabled else { return }
        var message = "페이지를 열지 못했습니다: \(ns.localizedDescription)"
        if let helper = routeConnection {
            if let problem = recoveryProblem {
                message += " (\(problem))"
            } else if helper.autoAllowPublicConfirmed != true {
                message += " HTTPS 연결 도움이 일부 연결을 막았거나 처리 중일 수 있습니다."
            }
        }
        lastError = redactPersistedText(message)
    }

    // MARK: WKUIDelegate

    /// JavaScript alert / confirm / prompt. Without these a site's own message (e.g. a failed login's "wrong password"
    /// notice, served as `alert(...); history.back()`) was never shown and the page sat blank. The message is shown as a
    /// sheet on this tab's window, labelled with the page's host so it cannot pass for an app message. A tab that is
    /// not the one on screen answers with the dismissed default instead of blocking the page.
    private func presentScriptDialog(_ webView: WKWebView, frame: WKFrameInfo, message: String, defaultText: String?,
                                     cancellable: Bool, completion: @escaping (_ confirmed: Bool, _ text: String?) -> Void) {
        guard webView === self.webView, let app = appModel, app.browser === self, app.selectedTab == .browser,
              let window = webView.window, window.isVisible else {
            completion(false, nil)
            return
        }
        let host = frame.request.url?.host ?? webView.url?.host ?? ""
        let alert = NSAlert()
        alert.messageText = host.isEmpty ? "웹 페이지의 메시지" : "\(host) 페이지의 메시지"
        alert.informativeText = message.count > 2000 ? String(message.prefix(2000)) + "…" : message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "확인")
        if cancellable { alert.addButton(withTitle: "취소") }
        var field: NSTextField?
        if let defaultText {
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            input.stringValue = defaultText
            alert.accessoryView = input
            field = input
        }
        alert.beginSheetModal(for: window) { response in
            let confirmed = response == .alertFirstButtonReturn
            completion(confirmed, confirmed ? field?.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let alertEpoch: Int?
        let capturedToken = sessionToken
        if webView === self.webView, let pending = pendingAutoLogin {
            pendingAutoLogin?.sawAlertFailure = true
            alertEpoch = pending.attemptEpoch
        } else {
            alertEpoch = nil
        }
        presentScriptDialog(webView, frame: frame, message: message, defaultText: nil, cancellable: false) { [weak self, weak webView] _, _ in
            completionHandler()
            guard let self, let webView, let alertEpoch else { return }
            Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, let webView,
                      self.webView === webView,
                      !webView.isLoading,
                      self.sessionToken == capturedToken,
                      self.pendingAutoLogin?.attemptEpoch == alertEpoch else { return }
                self.verifyPendingAutoLoginState(in: webView)
            }
        }
    }

    // MARK: - Optional Per-Site / Per-Account Auto-Login

    func handleExplicitLogoutDetected(origin: String) {
        pendingAutoLogin = nil
        cancelPendingAutoLoginCheck()
        appModel?.noteExplicitLogout(forOrigin: origin)
    }

    func handleManualCredentialSubmitted(origin: String) {
        pendingAutoLogin = nil
        appModel?.clearAllAutoLoginBlocks(forOrigin: origin)
    }

    func scheduleAutoLoginIfNeeded() {
        guard let webView else { return }
        scheduleAutoLoginAfterPageReady(for: webView)
    }

    private func cancelPendingAutoLoginCheck() {
        autoLoginCheckTask?.cancel()
        autoLoginCheckTask = nil
    }

    private func resetAutoLoginAttemptState() {
        cancelPendingAutoLoginCheck()
        pendingAutoLogin = nil
        autoLoginAttemptedGeneration = -1
        autoLoginAttemptEpoch &+= 1
    }

    private func recordAutoLoginNavigationFailureIfNeeded(_ error: Error) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && (ns.code == 102 || ns.code == 204) { return }
        guard !isUnseenPreview, let pending = pendingAutoLogin, pending.sessionToken == sessionToken else { return }
        appModel?.markAutoLoginFailed(storageOrigin: pending.storageOrigin, username: pending.username)
        pendingAutoLogin = nil
    }

    static func looksLikeLogoutURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        let logoutTokens = ["logout", "log-out", "log_out", "signout", "sign-out", "sign_out", "logoff", "log-off"]
        if logoutTokens.contains(where: { path.contains($0) }) { return true }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            let actionKeys: Set<String> = ["action", "mode", "cmd", "type", "op", "do"]
            for item in items where actionKeys.contains(item.name.lowercased()) {
                if let val = item.value?.lowercased(), logoutTokens.contains(val) {
                    return true
                }
            }
        }
        return false
    }

    static func looksLikeAuthChallengeURL(_ url: URL) -> Bool {
        let combined = (url.path + "?" + (url.query ?? "") + "#" + (url.fragment ?? "")).lowercased()
        let markers = ["mfa", "2fa", "two-factor", "two_factor", "otp", "totp", "captcha", "turnstile", "recaptcha", "hcaptcha", "challenge", "verify-device"]
        return markers.contains { token in
            combined.range(of: "(?:^|[^a-z0-9])" + NSRegularExpression.escapedPattern(for: token) + "(?:$|[^a-z0-9])",
                           options: .regularExpression) != nil
        }
    }

    private struct AutoLoginContext {
        let app: AppModel
        let pageOrigin: String
        let candidate: SiteCredentialStore.OfferedAccount
        let committedURL: URL
    }

    private func canRunAutoLoginNow(in wv: WKWebView) -> AutoLoginContext? {
        guard isOrdinaryBrowsingTab, !isShowingHome, !isUnseenPreview,
              webView === wv,
              wv.configuration.websiteDataStore.isPersistent,
              let app = appModel,
              app.selectedTab == .browser,
              app.browser === self,
              !app.isLoungePresented,
              !app.isTabOverviewPresented,
              let window = wv.window,
              window.isKeyWindow,
              window.isVisible,
              window.attachedSheet == nil,
              !(window.firstResponder is NSTextView),
              let url = wv.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let committed = popupCommittedURL,
              SiteCredentialCapture.isCommittedDocument(url, committedURL: committed),
              let pageOrigin = SiteCredentialStore.canonicalOrigin(for: url),
              !Self.looksLikeAuthChallengeURL(url),
              !Self.looksLikeLogoutURL(url),
              pendingAutoLogin == nil,
              autoLoginAttemptedGeneration != generation else {
            return nil
        }

        switch SiteCredentialStore.autoLoginCandidate(forPageOrigin: pageOrigin) {
        case .none:
            return nil
        case .ambiguous:
            autoLoginAttemptedGeneration = generation
            return nil
        case .selected(let account):
            guard !app.isAutoLoginSuppressedByLogout(forPageOrigin: pageOrigin, storageOrigin: account.storageOrigin),
                  !app.hasFailedAutoLogin(storageOrigin: account.storageOrigin, username: account.username) else {
                return nil
            }
            return AutoLoginContext(app: app, pageOrigin: pageOrigin, candidate: account, committedURL: committed)
        }
    }

    private func scheduleAutoLoginAfterPageReady(for wv: WKWebView) {
        guard isOrdinaryBrowsingTab, !isShowingHome, !isUnseenPreview, webView === wv else { return }
        if pendingAutoLogin != nil {
            verifyPendingAutoLoginState(in: wv)
            return
        }
        startBoundedAutoLoginIfEligible(in: wv)
    }

    private func verifyPendingAutoLoginState(in wv: WKWebView) {
        guard let pending = pendingAutoLogin,
              pending.sessionToken == sessionToken,
              let url = wv.url,
              SiteCredentialCapture.isCommittedDocument(url, committedURL: popupCommittedURL) else { return }
        let capturedURL = url
        let capturedToken = sessionToken
        Task { @MainActor [weak self, weak wv] in
            guard let self, let wv else { return }
            let state = await SiteAutofill.inspectPageState(in: wv)
            guard self.webView === wv,
                  !self.isShowingHome,
                  self.sessionToken == capturedToken,
                  wv.url == capturedURL,
                  self.pendingAutoLogin?.attemptEpoch == pending.attemptEpoch else { return }

            let sameLoginPage = Self.withoutFragment(capturedURL) == Self.withoutFragment(pending.loginURL)
            if pending.sawAlertFailure || state.hasPasswordForm || (sameLoginPage && state.hasChallengeOrMFA) {
                self.appModel?.markAutoLoginFailed(storageOrigin: pending.storageOrigin, username: pending.username)
                self.pendingAutoLogin = nil
                self.notice = "자동 로그인을 완료하지 못해 다시 시도하지 않습니다. 직접 확인해 주세요."
                return
            }
            if state.hasChallengeOrMFA || Self.looksLikeAuthChallengeURL(capturedURL) {
                self.pendingAutoLogin = nil
                self.notice = "추가 인증 또는 보안 확인이 필요해 직접 입력해 주세요."
                return
            }
            if !LiveWidgetRenderer.looksLikeLogin(capturedURL) {
                self.pendingAutoLogin = nil
            }
        }
    }

    private func startBoundedAutoLoginIfEligible(in wv: WKWebView) {
        cancelPendingAutoLoginCheck()
        guard canRunAutoLoginNow(in: wv) != nil else { return }
        let capturedGen = generation
        let capturedToken = sessionToken
        let delays: [UInt64] = [0, 300_000_000, 700_000_000]

        autoLoginCheckTask = Task { @MainActor [weak self, weak wv] in
            for delay in delays {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard let self, let wv, !Task.isCancelled,
                      self.generation == capturedGen,
                      self.sessionToken == capturedToken,
                      let ctx = self.canRunAutoLoginNow(in: wv) else { return }

                let probe = await SiteAutofill.probeEligibleLoginForm(
                    in: wv,
                    storageOrigin: ctx.candidate.storageOrigin,
                    username: ctx.candidate.username
                )
                guard !Task.isCancelled,
                      self.generation == capturedGen,
                      self.sessionToken == capturedToken,
                      let ctx2 = self.canRunAutoLoginNow(in: wv),
                      ctx2.candidate == ctx.candidate else { return }

                switch probe {
                case .noForm:
                    continue
                case .challengeOrMFA:
                    self.autoLoginAttemptedGeneration = capturedGen
                    self.autoLoginCheckTask = nil
                    self.notice = "추가 인증 또는 보안 확인이 필요해 자동 로그인을 실행하지 않았습니다."
                    return
                case .ambiguous, .failed:
                    self.autoLoginAttemptedGeneration = capturedGen
                    self.autoLoginCheckTask = nil
                    return
                case .ready:
                    self.autoLoginAttemptedGeneration = capturedGen
                    self.autoLoginCheckTask = nil
                    self.autoLoginAttemptEpoch &+= 1
                    let attemptEpoch = self.autoLoginAttemptEpoch
                    let loginURL = wv.url ?? ctx2.committedURL
                    self.pendingAutoLogin = PendingAutoLogin(
                        storageOrigin: ctx2.candidate.storageOrigin,
                        pageOrigin: ctx2.pageOrigin,
                        username: ctx2.candidate.username,
                        loginURL: loginURL,
                        sessionToken: capturedToken,
                        attemptEpoch: attemptEpoch
                    )
                    SiteAutofill.autoLogin(
                        in: wv,
                        origin: ctx2.candidate.storageOrigin,
                        username: ctx2.candidate.username,
                        isCurrent: { [weak self, weak wv] in
                            guard let self, let wv,
                                  self.webView === wv,
                                  self.sessionToken == capturedToken,
                                  self.generation == capturedGen,
                                  self.isOrdinaryBrowsingTab,
                                  !self.isShowingHome,
                                  !self.isUnseenPreview,
                                  wv.configuration.websiteDataStore.isPersistent,
                                  let app = self.appModel,
                                  app.selectedTab == .browser,
                                  app.browser === self,
                                  !app.isLoungePresented,
                                  !app.isTabOverviewPresented,
                                  let win = wv.window,
                                  win.isKeyWindow,
                                  win.isVisible,
                                  win.attachedSheet == nil,
                                  let curURL = wv.url,
                                  self.popupCommittedURL == ctx2.committedURL,
                                  SiteCredentialCapture.isCommittedDocument(curURL, committedURL: ctx2.committedURL),
                                  SiteCredentialStore.canonicalOrigin(for: curURL) == ctx2.pageOrigin,
                                  SiteCredentialStore.autoLoginCandidate(forPageOrigin: ctx2.pageOrigin) == .selected(ctx2.candidate),
                                  !app.isAutoLoginSuppressedByLogout(forPageOrigin: ctx2.pageOrigin, storageOrigin: ctx2.candidate.storageOrigin),
                                  !app.hasFailedAutoLogin(storageOrigin: ctx2.candidate.storageOrigin, username: ctx2.candidate.username) else {
                                return false
                            }
                            return true
                        },
                        completion: { [weak self] outcome in
                            guard let self else { return }
                            switch outcome {
                            case .submitted:
                                self.notice = "저장된 계정(\(ctx2.candidate.username))으로 자동 로그인을 진행합니다."
                            case .challengeOrMFA:
                                if self.pendingAutoLogin?.attemptEpoch == attemptEpoch {
                                    self.pendingAutoLogin = nil
                                }
                                self.notice = "추가 인증 또는 보안 확인이 필요해 자동 로그인을 실행하지 않았습니다."
                            case .keychainMissing:
                                if self.pendingAutoLogin?.attemptEpoch == attemptEpoch {
                                    self.pendingAutoLogin = nil
                                }
                                self.notice = "저장된 로그인 정보를 키체인에서 읽지 못했습니다."
                            case .filled, .noForm, .ambiguous, .notRetained, .validationFailed, .staleOrBlocked, .failed:
                                if self.pendingAutoLogin?.attemptEpoch == attemptEpoch {
                                    self.pendingAutoLogin = nil
                                }
                            }
                        }
                    )
                    return
                }
            }
            self?.autoLoginCheckTask = nil
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        presentScriptDialog(webView, frame: frame, message: message, defaultText: nil, cancellable: true) { confirmed, _ in
            completionHandler(confirmed)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        presentScriptDialog(webView, frame: frame, message: prompt, defaultText: defaultText ?? "", cancellable: true) { _, text in
            completionHandler(text)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard webView === self.webView, isCurrentActiveBrowser,
              let window = webView.window, window.isVisible else {
            completionHandler(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.resolvesAliases = true
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    /// Pop-up / target=_blank requests open in a NEW tab of this browser (http/https or an about:blank placeholder
    /// only); a request for an app protocol is launched instead. WebKit performs the original web request (method
    /// and body included) in the returned view.
    /// The checks below add the app-level limits.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !isUnseenPreview else { return nil }
        if let url = navigationAction.request.url,
           handleClaudeGoogleAuthHandoffIfNeeded(webView, navigationAction, url: url) {
            return nil
        }
        if let url = navigationAction.request.url, Self.isExternalAppURL(url) {
            guard webView === self.webView else { return nil }
            // A new-window request for an app protocol is consumed here; it must not become a blank browser tab.
            _ = openExternalAppURL(url, page: webView.url, committed: popupCommittedURL)
            return nil
        }
        // Routed popup handling for SAW project tab pools (H3)
        if let onOpenSAWPopup = self.onOpenSAWPopup {
            guard webView === self.webView, let app = appModel else { return nil }

            let isAutomaticAllowed = webView.configuration.preferences.javaScriptCanOpenWindowsAutomatically
            if isAutomaticAllowed {
                guard let committed = popupCommittedURL,
                      let committedHost = committed.host, !committedHost.isEmpty,
                      let committedScheme = committed.scheme?.lowercased(),
                      committedScheme == "http" || committedScheme == "https",
                      PopupSitePermissions.shared.isAllowed(url: committed) else {
                    return nil
                }
                let sourceFrame = navigationAction.sourceFrame
                guard sourceFrame.isMainFrame else {
                    return nil
                }
                let origin = sourceFrame.securityOrigin
                guard origin.`protocol`.lowercased() == committedScheme,
                      origin.host.caseInsensitiveCompare(committedHost) == .orderedSame else {
                    return nil
                }
            }

            guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else { return nil }
            let isBlank = url.absoluteString == "about:blank"
            guard scheme == "http" || scheme == "https" || isBlank else {
                lastError = "이 브라우저에서는 http/https 웹 페이지만 열 수 있습니다. 다른 앱이나 파일을 여는 요청은 막았습니다."
                return nil
            }
            let targetURL = isBlank ? nil : url
            if let target = targetURL, let needed = routeNeeded(forHost: target.host, app: app, forNewTab: true), needed != viewRoute {
                guard Self.isReplayable(navigationAction.request) else {
                    let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
                    lastError = "새 창의 사이트는 \(needed.label)(으)로 열도록 설정되어 있지만, \(method) 요청은 다른 연결로 안전하게 다시 보낼 수 없어 열지 않았습니다."
                    return nil
                }
                // Open fresh tab on destination route inside SAW project pool without stealing ordinary browser
                if let pid = sawProjectID, let session = sawWorkspace?.sessions[pid] {
                    let newTab = session.newTab()
                    newTab.startOnRoute(target, route: needed)
                    newTab.activate()
                }
                return nil
            }
            let helper = routeConnection
            if let helper {
                guard helper.isReady else {
                    lastError = "HTTPS 연결 도움이 준비되지 않아 새 탭을 열지 않았습니다."
                    return nil
                }
            }
            let mode: Int? = helper?.generation
            let openerStore = usesPrimaryStore ? app.session.dataStore : app.session.alternateStore
            let openerStoreMode = usesPrimaryStore ? app.session.proxyGeneration : app.session.alternateProxyGeneration
            guard viewMode == mode, let openerStore, openerStoreMode == mode,
                  configuration.websiteDataStore === openerStore else {
                lastError = "연결 방식이나 세션이 바뀌어 새 탭을 열지 않았습니다. 주소를 다시 열어 주세요."
                return nil
            }
            return onOpenSAWPopup(self, configuration, targetURL)
        }

        // A stale, hidden or closed opener never spawns a tab.
        guard webView === self.webView, let app = appModel, app.tabs.contains(where: { $0 === self }),
              app.browser === self, app.selectedTab == .browser, !isShowingHome else { return nil }

        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else { return nil }
        let isBlank = url.absoluteString == "about:blank"
        guard scheme == "http" || scheme == "https" || isBlank else {
            lastError = "이 브라우저에서는 http/https 웹 페이지만 열 수 있습니다. 다른 앱이나 파일을 여는 요청은 막았습니다."
            return nil
        }
        guard let committed = popupCommittedURL, let host = committed.host?.lowercased(),
              ["http", "https"].contains(committed.scheme?.lowercased() ?? "") else { return nil }
        let origin = navigationAction.sourceFrame.securityOrigin
        let source = origin.host.lowercased()
        let isNaverPay = host == "orders.pay.naver.com" && committed.scheme == "https"
        let allowed = PopupSitePermissions.shared.isAllowed(url: committed)
        if !allowed {
            guard !showingPopupPrompt else { return nil }
            let document = generation
            showingPopupPrompt = true
            defer { showingPopupPrompt = false }
            let prompt = NSAlert()
            prompt.messageText = "팝업을 열까요?"
            let requester = source.isEmpty ? "삽입된 화면" : source
            prompt.informativeText = "현재 사이트: " + host + "\n요청한 화면: " + requester
                + "\n열릴 주소: " + (url.host ?? "빈 창 (다음 단계에서 이동)")
                + "\n‘이 사이트 항상 허용’은 현재 사이트(" + host + ")의 삽입 화면을 포함한 모든 팝업에 적용됩니다."
            prompt.addButton(withTitle: "이번만 허용")
            prompt.addButton(withTitle: "차단").keyEquivalent = "\u{1b}"
            prompt.addButton(withTitle: "이 사이트 항상 허용")
            let alertWindow = prompt.window
            var dismissedOutside = false
            let dismissOutside = {
                dismissedOutside = true
                // 대기 중인 아래 모달 루프를 깨웁니다.
                if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    NSApp.postEvent(wake, atStart: false)
                }
            }
            let mouseDown: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            // 다른 앱·바탕화면 클릭(앱이 뒤에 있을 때 포함). 마우스 감시는 추가 권한이 필요 없습니다.
            let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDown) { _ in dismissOutside() }
            let resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: NSApp,
                queue: .main
            ) { _ in
                dismissOutside()
            }
            defer {
                if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
                NotificationCenter.default.removeObserver(resignObserver)
            }
            // runModal()은 같은 앱의 다른 창 클릭을 감시기에 전달하지 않고 버리므로, 모달 세션을 직접 돌리며 먼저 확인합니다.
            prompt.layout()
            let session = NSApp.beginModalSession(for: alertWindow)
            var decision = NSApplication.ModalResponse.continue
            while !dismissedOutside && decision == .continue {
                if let event = NSApp.nextEvent(matching: mouseDown, until: nil, inMode: .modalPanel, dequeue: false),
                   event.window !== alertWindow {
                    // 바깥 클릭은 꺼내 버려 뒤의 브라우저 조작으로 이어지지 않게 합니다.
                    _ = NSApp.nextEvent(matching: mouseDown, until: nil, inMode: .modalPanel, dequeue: true)
                    dismissedOutside = true
                } else {
                    decision = NSApp.runModalSession(session)
                    if decision == .continue && !dismissedOutside {
                        _ = NSApp.nextEvent(matching: .any, until: .distantFuture, inMode: .modalPanel, dequeue: false)
                    }
                }
            }
            NSApp.endModalSession(session)
            alertWindow.orderOut(nil)
            guard !dismissedOutside else { return nil }
            guard webView === self.webView, app.browser === self, app.selectedTab == .browser,
                  generation == document, popupCommittedURL == committed else { return nil }
            if decision == .alertThirdButtonReturn {
                PopupSitePermissions.shared.add(input: host)
            } else if decision != .alertFirstButtonReturn { return nil }
        }
        let keepOpenerSelected = allowed && !isNaverPay
        let targetURL = isBlank ? nil : url
        if let target = targetURL, let needed = routeNeeded(forHost: target.host, app: app, forNewTab: true), needed != viewRoute {
            // The destination's explicit choice outranks this page's route. WebKit's configuration for the new window is
            // bound to this page's store, so it cannot be used: a GET opens in a fresh tab on the right route (the page
            // gets no window handle); anything else is refused rather than resent through another connection.
            guard Self.isReplayable(navigationAction.request) else {
                let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
                lastError = "새 창의 사이트는 \(needed.label)(으)로 열도록 설정되어 있지만, \(method) 요청은 다른 연결로 안전하게 다시 보낼 수 없어 열지 않았습니다."
                return nil
            }
            if app.openRoutedTab(from: self, url: target, route: needed, keepOpenerSelected: keepOpenerSelected) == nil {
                lastError = "새 탭을 열지 못했습니다. 열려 있는 탭을 닫고 다시 시도해 주세요."
            }
            return nil
        }
        // Unset destination: the new window inherits this page's effective route (runtime only, no choice is saved).
        let helper = routeConnection
        if let helper {
            guard helper.isReady else {
                lastError = "HTTPS 연결 도움이 준비되지 않아 새 탭을 열지 않았습니다."
                return nil
            }
        }
        // The new tab must run on the same store and connection mode as this page (never an old store under a new proxy).
        let mode: Int? = helper?.generation
        let openerStore = usesPrimaryStore ? app.session.dataStore : app.session.alternateStore
        let openerStoreMode = usesPrimaryStore ? app.session.proxyGeneration : app.session.alternateProxyGeneration
        guard viewMode == mode, let openerStore, openerStoreMode == mode,
              configuration.websiteDataStore === openerStore else {
            lastError = "연결 방식이나 세션이 바뀌어 새 탭을 열지 않았습니다. 주소를 다시 열어 주세요."
            return nil
        }
        guard let newTab = app.openPopupTab(from: self, configuration: configuration, targetURL: targetURL,
                                            mode: mode, route: viewRoute, primaryStore: usesPrimaryStore,
                                            keepOpenerSelected: keepOpenerSelected) else {
            return nil
        }
        return newTab.webView
    }

    /// `window.close()` of a page this tab shows: closes this tab only.
    func webViewDidClose(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        if let onCloseSAWTab = self.onCloseSAWTab {
            onCloseSAWTab(self)
            return
        }
        guard let app = appModel, app.tabs.contains(where: { $0 === self }) else { return }
        app.closeTab(tabID)
    }

    /// Pop-up tab: adopts a view created from WebKit's own configuration for the opener's request. The configuration
    /// object (process pool, data store, opener relation) is used as given; only its user content controller is
    /// replaced by this tab's own, so no handler is shared with or removed from the opener. Returns nil (nothing
    /// adopted) when the controller could not be made separate.
    func adoptPopup(configuration: WKWebViewConfiguration, openerUCC: WKUserContentController?, targetURL: URL?,
                    mode: Int?, route: BrowsingRoute, primaryStore: Bool) -> WKWebView? {
        guard webView == nil, let app = appModel else { return nil }
        sessionToken += 1
        recoveryEnabled = true
        // Ordinary tabs receive popup requests in the UI delegate so the user can authorize them.
        configuration.preferences = WKPreferences()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = onOpenSAWPopup == nil
        configuration.preferences.isElementFullscreenEnabled = true
        app.extensions.attach(to: configuration)
        installDiscovery(into: configuration)
        Self.installAliExpressSearchPatch(into: configuration)
        guard configuration.userContentController !== openerUCC else {
            ownedUCC = nil
            sessionToken += 1
            return nil
        }
        PageAudioController.shared.prepareConfiguration(configuration)
        wanted = true
        hasStartedUp = true
        hasBeenPresented = true
        isShowingHome = false
        ScrollGestureWeb.prepare(configuration)
        let wv = LinkMenuWebView(frame: .zero, configuration: configuration)
        install(wv, mode: mode, route: route, primary: primaryStore)
        resetAdWall()
        bookmarkThumbnailTicket += 1
        refreshAdBlock()
        if let url = targetURL { address = url.absoluteString }
        // Also for an about:blank start: the first real http(s) request waits for its own exact allow + acknowledgement
        // inside its policy decision (see decidePolicyFor); no site is allowed here in advance. A first request whose
        // site has an explicit choice for another route is moved to a replacement view there before this wait applies.
        if routeConnection != nil { awaitsHelperPolicyForFirstNavigation = true }
        return wv
    }

    /// Takes over a running view that already committed the result of a request the user sent (live widget form
    /// result): nothing is loaded or sent again. The caller has removed its own delegates and handlers. Extensions
    /// cannot be attached to a running view; user scripts of this tab apply from the next document.
    func adoptLiveView(_ wv: LinkMenuWebView, mode: Int?, route: BrowsingRoute, primaryStore: Bool,
                       method: String) -> Bool {
        guard webView == nil, appModel != nil else { return false }
        sessionToken += 1
        recoveryEnabled = true
        let configuration = wv.configuration
        installDiscovery(into: configuration, existing: configuration.userContentController)
        Self.installAliExpressSearchPatch(into: configuration)
        PageAudioController.shared.prepareConfiguration(configuration)
        wanted = true
        hasStartedUp = true
        hasBeenPresented = true
        isShowingHome = false
        install(wv, mode: mode, route: route, primary: primaryStore)
        resetAdWall()
        bookmarkThumbnailTicket += 1
        refreshAdBlock()
        currentMainFrameMethod = method
        currentURL = wv.url
        address = wv.url?.absoluteString ?? ""
        pageTitle = wv.title ?? ""
        isLoading = wv.isLoading
        canGoBack = wv.canGoBack
        canGoForward = wv.canGoForward
        secureContent = wv.hasOnlySecureContent
        // The commit already happened under the previous delegate.
        self.webView(wv, didCommit: nil)
        return true
    }
}

/// Right-click link capture. A user script in an isolated world (all frames, page scripts cannot see it) listens for
/// TRUSTED `contextmenu` events (`event.isTrusted`, so page-made events cannot forge a link) and reports the link of
/// the exact event target (`composedPath`, shadow roots and YouTube cards included) before WebKit opens its menu.
/// Same-origin frames are reported; a cross-origin frame reports "no link" (fail closed). Nothing is recomputed from
/// coordinates later, so layout shifts (notice banner, scroll, page zoom) cannot change the target.
enum LinkMenuCapture {
    static let worldName = "HttpsDownLinkMenu"
    static let handlerName = "htdLinkMenu"
    static let world = WKContentWorld.world(name: worldName)

    static var script: WKUserScript {
        let source = """
        (function () { try {
          if (window.__htdLinkMenuCapture) return; window.__htdLinkMenuCapture = true;
          \(YouTubeLink.functions)
          function sameOriginChain() {
            try { var w = window; for (var i = 0; i < 8 && w !== w.top; i++) { w = w.parent; void w.document.body; } return w === w.top; }
            catch (e) { return false; }
          }
          function findAnchor(e) {
            if (!sameOriginChain()) return null;
            var path = e.composedPath ? e.composedPath() : [e.target];
            for (var i = 0; i < path.length && i < 60; i++) {
              var n = path[i];
              if (n && n.nodeType === 1 && n.tagName === 'A' && n.getAttribute('href') !== null) {
                if (n.hasAttribute('download')) return null;
                var raw = (typeof n.href === 'string') ? n.href : n.getAttribute('href');
                try { return new URL(raw, n.baseURI).href; } catch (err) { return null; }
              }
            }
            return null;
          }
          // Pass one extra unit so an oversized link always fails native validation instead of being accepted truncated.
          function findMagnetLink(e) {
            if (!sameOriginChain()) return null;
            var path = e.composedPath ? e.composedPath() : [e.target];
            for (var i = 0; i < path.length && i < 60; i++) {
              var n = path[i];
              if (n && n.nodeType === 1 && (n.localName === 'a' || n.localName === 'area') && n.getAttribute('href') !== null) {
                var raw = String((typeof n.href === 'string') ? n.href : n.getAttribute('href')).trim();
                return raw.slice(0, 7).toLowerCase() === 'magnet:' ? raw.slice(0, \(TorrentMagnet.maxRawMagnetLength + 1)) : null;
              }
            }
            return null;
          }
          function isCustomAppScheme(url) {
            if (typeof url !== 'string' || url.length > 4096) return false;
            var m = url.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);
            if (!m) return false;
            var s = m[1].toLowerCase();
            var standard = { http:1, https:1, ws:1, wss:1, ftp:1, ftps:1, file:1, data:1, blob:1, javascript:1, about:1 };
            return !standard.hasOwnProperty(s);
          }
          function isClaudeOAuthURL(url) {
            if (typeof url !== 'string' || url.length > 4096) return false;
            try {
              var u = new URL(url);
              if (u.protocol.toLowerCase() !== 'claude:') return false;
              if (u.hostname.toLowerCase() !== 'login') return false;
              var p = u.pathname;
              return p === '/google-auth' || p === '/google-auth/';
            } catch (err) {
              return false;
            }
          }
          function isOfficialClaudeAuthPage() {
            try {
              if (window !== window.top) return false;
              var loc = window.location;
              if (loc.protocol !== 'https:' || loc.hostname.toLowerCase() !== 'claude.ai') return false;
              var port = loc.port;
              if (port && port !== '443') return false;
              var path = loc.pathname;
              return path === '/login/popup-google-auth' || path === '/login/popup-google-auth/';
            } catch (err) { return false; }
          }
          function findClaudeManualAuthElement(e) {
            if (!isOfficialClaudeAuthPage()) return null;
            var path = e.composedPath ? e.composedPath() : [e.target];
            for (var i = 0; i < path.length && i < 60; i++) {
              var n = path[i];
              if (!n || n.nodeType !== 1) continue;
              if (n.tagName === 'BUTTON' && !n.disabled) return { type: 'button' };
              if (n.tagName === 'A' && n.getAttribute('href') !== null) {
                if (n.hasAttribute('download')) return null;
                var raw = (typeof n.href === 'string') ? n.href : n.getAttribute('href');
                if (isClaudeOAuthURL(raw)) return { type: 'claudeAnchor', href: raw };
              }
            }
            return null;
          }
          function handleClick(e) {
            if (!e.isTrusted) return;
            if (e.type === 'click' && e.button !== 0) return;
            var authTarget = findClaudeManualAuthElement(e);
            if (authTarget) {
              try {
                window.webkit.messageHandlers.\(handlerName).postMessage({ kind: 'claudeManualAuthClick' });
              } catch (err) {}
              if (authTarget.type === 'claudeAnchor') return;
            }
            var magnet = findMagnetLink(e);
            if (magnet) {
              e.preventDefault();
              try {
                window.webkit.messageHandlers.\(handlerName).postMessage({ kind: 'magnetClick', link: magnet });
              } catch (err) {}
              return;
            }
            var href = findAnchor(e);
            if (!href || !isCustomAppScheme(href)) return;
            if (isClaudeOAuthURL(href)) return;
            e.preventDefault();
            try {
              window.webkit.messageHandlers.\(handlerName).postMessage({ kind: 'externalAppClick', link: href });
            } catch (err) {}
          }
          window.addEventListener('click', handleClick, true);
          function findContextImage(e) {
            try {
              if (window !== window.top) return null;
              if (location.protocol !== 'http:' && location.protocol !== 'https:') return null;
              function isUsableImage(n) {
                if (!n || n.nodeType !== 1 || !n.isConnected) return false;
                if (n.tagName === 'IMG') {
                  if (!n.complete || !(n.naturalWidth > 0 && n.naturalHeight > 0)) return false;
                  var r = n.getBoundingClientRect();
                  return r.width >= 20 && r.height >= 20;
                }
                if (n.tagName === 'CANVAS' && n.matches && n.matches('canvas.page-image, .page-image canvas, .js-page-area canvas')) {
                  if (!(n.width >= 64 && n.height >= 32)) return false;
                  var cr = n.getBoundingClientRect();
                  return cr.width >= 40 && cr.height >= 20;
                }
                return false;
              }
              var path = e.composedPath ? e.composedPath() : [e.target];
              for (var i = 0; i < path.length && i < 15; i++) {
                if (isUsableImage(path[i])) return path[i];
              }
              if (typeof document.elementsFromPoint === 'function' && Number.isFinite(e.clientX) && Number.isFinite(e.clientY)) {
                var stack = document.elementsFromPoint(e.clientX, e.clientY);
                for (var j = 0; j < stack.length && j < 15; j++) {
                  var el = stack[j];
                  if (el && el.nodeName && el.nodeName.indexOf('SMT-TRANSLATOR-') === 0) continue;
                  if (isUsableImage(el)) return el;
                }
              }
            } catch (err) {}
            return null;
          }
          window.addEventListener('contextmenu', function (e) {
            if (!e.isTrusted) return;
            var link = null, page = null, time = 0, hasImage = false, imageX = null, imageY = null, imageSrc = null;
            try { page = window.top.location.href; } catch (err) { page = null; }
            try {
              var ts = e.timeStamp;
              time = ts > 1e12 ? ts : ((performance.timeOrigin || (Date.now() - performance.now())) + ts);
            } catch (err) { time = 0; }
            try {
              if (sameOriginChain()) {
                var path = e.composedPath ? e.composedPath() : [e.target];
                if (htdYTHost.test(location.hostname)) link = htdYTNode(path[0]);
                for (var i = 0; !link && i < path.length && i < 60; i++) {
                  var n = path[i];
                  if (n && n.nodeType === 1 && n.tagName === 'A' && n.getAttribute('href') !== null) {
                    var raw = (typeof n.href === 'string') ? n.href : n.getAttribute('href');
                    link = new URL(raw, n.baseURI).href;
                    break;
                  }
                }
              }
            } catch (err) { link = null; }
            try {
              var imgEl = findContextImage(e);
              if (imgEl && Number.isFinite(e.clientX) && Number.isFinite(e.clientY)) {
                hasImage = true;
                imageX = e.clientX;
                imageY = e.clientY;
                if (imgEl.tagName === 'IMG') {
                  var rawSrc = imgEl.currentSrc || imgEl.src || '';
                  if (typeof rawSrc === 'string' && rawSrc.length > 0) imageSrc = rawSrc.slice(0, 2048);
                }
              }
            } catch (err) { hasImage = false; }
            try {
              window.webkit.messageHandlers.\(handlerName).postMessage({
                link: link, page: page, time: time,
                hasImage: hasImage, imageX: imageX, imageY: imageY, imageSrc: imageSrc
              });
            } catch (err) {}
          }, true);
        } catch (e) {} })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }
}

final class LinkMenuHandler: NSObject, WKScriptMessageHandler {
    weak var model: LoginBrowserModel?
    let sessionToken: Int

    init(model: LoginBrowserModel, sessionToken: Int) {
        self.model = model
        self.sessionToken = sessionToken
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        model?.receiveLinkMenuMessage(message, sessionToken: sessionToken)
    }
}

/// WKWebView that adds one native item, '링크를 다운로드로 보내기', to WebKit's own context menu through the public
/// `NSView.willOpenMenu(_:with:)` hook (all original WebKit items stay). The link is the one `LinkMenuCapture`
/// reported for THIS right click (it must be newer than the native mouse event, fresh, for the same page, and is
/// consumed once). A report that has not arrived yet enables the item when it does; if none comes the item is hidden.
/// A closed menu, a newer click, a navigation or a replaced view drops late results. The address is checked again
/// with URLDropValidator and goes through `addJobs(from:)` unchanged.
class LinkMenuWebView: WKWebView {
    weak var owner: LoginBrowserModel?
    private static let itemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.sendLinkToDownloads")
    private static let translateItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.translatePage")
    private static let translateImageItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.translateImage")
    private static let captureAreaItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.captureArea")
    private static let captureFullItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.captureFull")
    private struct ImageTarget { let clientX: Double; let clientY: Double; let imageSrc: String?; let page: URL }
    private struct Capture {
        let link: String?
        let page: URL
        let eventTime: TimeInterval
        let uptime: TimeInterval
        let hasImage: Bool
        let imageX: Double?
        let imageY: Double?
        let imageSrc: String?
    }
    private static let eventTolerance: TimeInterval = 0.5
    private var clickGeneration = 0
    private var resolvedLink: String?
    private var resolvedPage: URL?
    private var resolvedImage: ImageTarget?
    private var capture: Capture?
    private weak var pendingItem: NSMenuItem?
    private weak var pendingImageItem: NSMenuItem?
    private var pendingEventTime: TimeInterval = 0
    private var pendingPage: URL?

    /// Wall-clock creation time of a native event (`NSEvent.timestamp` counts system uptime).
    private static func wallTime(of event: NSEvent) -> TimeInterval {
        Date().timeIntervalSince1970 - (ProcessInfo.processInfo.systemUptime - event.timestamp)
    }

    /// `page` is the main-page address the script saw (nil: cross-origin, unverifiable), `eventTime` the page event's
    /// creation time (epoch seconds). A report for another document, another origin, or a stale/future time is dropped
    /// or, for a foreign origin, turned into "no link"; it never carries an older link forward.
    func receiveLinkCapture(_ link: String?, page: String?, eventTime: TimeInterval, origin: WKSecurityOrigin,
                            hasImage: Bool = false, imageX: Double? = nil, imageY: Double? = nil, imageSrc: String? = nil) {
        guard let current = url, owner?.webView === self else { return }
        let now = Date().timeIntervalSince1970
        guard eventTime <= now + 1, now - eventTime < 3 else { return }
        var link = link
        var hasImage = hasImage
        if let page = page {
            guard page == current.absoluteString else { return }
        } else {
            link = nil
            hasImage = false
        }
        if origin.`protocol`.lowercased() != current.scheme?.lowercased() || origin.host.lowercased() != current.host?.lowercased()
            || origin.port != (current.port ?? 0) {
            link = nil
            hasImage = false
        }
        let c = Capture(
            link: link, page: current, eventTime: eventTime, uptime: ProcessInfo.processInfo.systemUptime,
            hasImage: hasImage, imageX: imageX, imageY: imageY, imageSrc: imageSrc
        )
        if (pendingItem != nil || pendingImageItem != nil), c.page == pendingPage, abs(eventTime - pendingEventTime) <= Self.eventTolerance {
            if let item = pendingItem {
                pendingItem = nil
                apply(c.link, page: c.page, to: item)
            }
            if let imageItem = pendingImageItem {
                pendingImageItem = nil
                applyImage(c, to: imageItem)
            }
        } else {
            capture = c
        }
    }

    private func applyImage(_ c: Capture, to item: NSMenuItem) {
        guard c.hasImage,
              let x = c.imageX, x.isFinite,
              let y = c.imageY, y.isFinite,
              let model = owner, let app = model.appModel,
              app.selectedTab == .browser, app.browser === model,
              model.webView === self, !model.isShowingHome,
              url == c.page,
              let scheme = c.page.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            item.isHidden = true
            return
        }
        let target = ImageTarget(clientX: x, clientY: y, imageSrc: c.imageSrc, page: c.page)
        resolvedImage = target
        item.representedObject = target
        item.action = #selector(LinkMenuWebView.translateClickedImage(_:))
        item.isEnabled = true
        item.isHidden = false
    }

    private func apply(_ raw: String?, page: URL, to item: NSMenuItem) {
        guard owner?.webView === self, url == page else { item.isHidden = true; return }
        if let raw = raw, let valid = URLDropValidator.validateSingleURL(raw) {
            resolvedLink = valid
            resolvedPage = url
            // The item itself carries the exact link it was resolved for; the action only accepts that one.
            item.representedObject = valid
            item.action = #selector(LinkMenuWebView.sendLinkToDownloads(_:))
            item.isEnabled = true
            item.isHidden = false
        } else {
            item.isHidden = true
        }
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        clickGeneration += 1
        let generation = clickGeneration
        resolvedLink = nil
        resolvedPage = nil
        resolvedImage = nil
        pendingItem = nil
        pendingImageItem = nil
        // A reused menu object must never collect a second copy of our item from an earlier click.
        for old in menu.items where old.identifier == Self.itemID { menu.removeItem(old) }
        for old in menu.items where old.identifier == Self.translateItemID { menu.removeItem(old) }
        for old in menu.items where old.identifier == Self.translateImageItemID { menu.removeItem(old) }
        for old in menu.items where old.identifier == Self.captureAreaItemID { menu.removeItem(old) }
        for old in menu.items where old.identifier == Self.captureFullItemID { menu.removeItem(old) }
        for old in menu.items where old.identifier == AutoShorts.menuItemID { menu.removeItem(old) }

        if let model = owner, model.webView === self {
            model.commentSuggestions.willOpenMenu(menu, with: event, in: self)
        }

        var imageTranslateItem: NSMenuItem? = nil
        if let model = owner, let app = model.appModel, app.selectedTab == .browser,
           app.browser === model, model.webView === self {
            let translateItem = NSMenuItem(title: "번역", action: #selector(translateCurrentPage(_:)), keyEquivalent: "")
            translateItem.identifier = Self.translateItemID
            translateItem.target = self
            if let img = NSImage(systemSymbolName: "translate", accessibilityDescription: "번역") {
                translateItem.image = img
            }
            translateItem.isEnabled = true
            translateItem.isHidden = false
            menu.addItem(translateItem)

            let imgItem = NSMenuItem(title: "이미지 번역", action: nil, keyEquivalent: "")
            imgItem.identifier = Self.translateImageItemID
            imgItem.target = self
            if let img = NSImage(systemSymbolName: "photo.badge.arrow.down", accessibilityDescription: "이미지 번역")
                ?? NSImage(systemSymbolName: "translate", accessibilityDescription: "이미지 번역") {
                imgItem.image = img
            }
            imgItem.isEnabled = false
            imgItem.isHidden = true
            menu.addItem(imgItem)
            imageTranslateItem = imgItem

            let isCaptureBusy = BrowserScreenshotManager.shared.isCapturing
            let isHomeOrNoWeb = model.isShowingHome || model.webView == nil

            let areaItem = NSMenuItem(title: "영역 캡처", action: #selector(captureAreaPage(_:)), keyEquivalent: "")
            areaItem.identifier = Self.captureAreaItemID
            areaItem.target = self
            if let img = NSImage(systemSymbolName: "camera", accessibilityDescription: "영역 캡처") {
                areaItem.image = img
            }
            areaItem.isEnabled = !isHomeOrNoWeb && !isCaptureBusy
            areaItem.isHidden = false
            menu.addItem(areaItem)

            let fullItem = NSMenuItem(title: "전체 캡처", action: #selector(captureFullPage(_:)), keyEquivalent: "")
            fullItem.identifier = Self.captureFullItemID
            fullItem.target = self
            if let img = NSImage(systemSymbolName: "doc.viewfinder", accessibilityDescription: "전체 캡처") {
                fullItem.image = img
            }
            fullItem.isEnabled = !isHomeOrNoWeb && !isCaptureBusy
            fullItem.isHidden = false
            menu.addItem(fullItem)
        }

        let credentialItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.fillSavedAccount")
        for old in menu.items where old.identifier == credentialItemID { menu.removeItem(old) }
        if let model = owner, let app = model.appModel, app.selectedTab == .browser,
           app.browser === model, model.webView === self,
           SiteCredentialCapture.isCommittedDocument(url, committedURL: model.popupCommittedURL),
           let origin = SiteCredentialStore.canonicalOrigin(for: url),
           SiteCredentialStore.hasOfferedCredential(forPageOrigin: origin) {
            let fillItem = NSMenuItem(title: "저장된 계정 채우기",
                                      action: #selector(fillSavedAccount), keyEquivalent: "")
            fillItem.identifier = credentialItemID
            fillItem.target = self
            menu.addItem(fillItem)
        }

        if AutoShorts.isBundledInHTT, AutoShorts.isShortsURL(url) {
            let shortsItem = NSMenuItem(
                title: AutoShorts.isEnabled ? "YouTube Shorts 자동 넘김 (켬)" : "YouTube Shorts 자동 넘김 (끔)",
                action: #selector(toggleAutoShorts(_:)),
                keyEquivalent: ""
            )
            shortsItem.identifier = AutoShorts.menuItemID
            shortsItem.target = self
            shortsItem.state = AutoShorts.isEnabled ? .on : .off
            shortsItem.isEnabled = true
            shortsItem.isHidden = false
            menu.addItem(shortsItem)
        }
        // One app download item: WebKit's own '링크된 파일 다운로드' item is reused (retitled, re-targeted, no WKDownload);
        // only when it is absent is one custom item added.
        let item: NSMenuItem
        if let native = menu.items.first(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierDownloadLinkedFile" }) {
            item = native
            item.title = "링크를 다운로드로 보내기"
            item.identifier = Self.itemID
        } else {
            item = NSMenuItem(title: "링크를 다운로드로 보내기", action: nil, keyEquivalent: "")
            item.identifier = Self.itemID
            menu.addItem(item)
        }
        item.target = self
        item.action = nil
        item.representedObject = nil
        item.isHidden = false
        item.isEnabled = false

        let page = url
        let c = capture
        capture = nil
        let eventWall = Self.wallTime(of: event)
        if let c = c, c.page == page, abs(c.eventTime - eventWall) <= Self.eventTolerance,
           ProcessInfo.processInfo.systemUptime - c.uptime < 3 {
            apply(c.link, page: c.page, to: item)
            if let imgItem = imageTranslateItem {
                applyImage(c, to: imgItem)
            }
            return
        }
        // The report for this click has not arrived (yet): wait briefly for it, then give up (item hidden).
        pendingItem = item
        pendingImageItem = imageTranslateItem
        pendingEventTime = eventWall
        pendingPage = page
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak item, weak imageTranslateItem] in
            guard let self = self, generation == self.clickGeneration else { return }
            if let item = item, self.pendingItem === item {
                self.pendingItem = nil
                item.isHidden = true
            }
            if let imgItem = imageTranslateItem, self.pendingImageItem === imgItem {
                self.pendingImageItem = nil
                imgItem.isHidden = true
            }
        }
    }

    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        // Late results must not touch the closed menu; the resolved link stays until the next click so the chosen
        // item's action (which may be delivered after the menu closed) still has its exact address.
        clickGeneration += 1
        pendingItem = nil
        pendingImageItem = nil
        capture = nil
        owner?.commentSuggestions.didCloseMenu()
    }

    @objc func sendLinkToDownloads(_ sender: Any?) {
        guard let link = resolvedLink, resolvedPage == url, owner?.webView === self,
              (sender as? NSMenuItem)?.representedObject as? String == link,
              let valid = URLDropValidator.validateSingleURL(link), let app = owner?.appModel else {
            owner?.notice = "링크를 확인하지 못했습니다. 다시 한 번 우클릭해 주세요."
            return
        }
        resolvedLink = nil
        resolvedPage = nil
        if app.addJobs(from: [valid], bypassBrowserRouting: true) > 0 {
            owner?.notice = "링크를 다운로드 대기열에 보냈습니다."
        } else {
            owner?.notice = "이 링크는 다운로드 대기열에 추가할 수 없습니다."
        }
    }

    @objc private func fillSavedAccount() {
        guard let owner, owner.webView === self else { return }
        SiteCredentialCapture.triggerManualFill(model: owner)
    }

    @objc func requestCommentSuggestions(_ sender: Any?) {
        guard let model = owner, model.webView === self else { return }
        model.commentSuggestions.triggerFromContextMenu()
    }

    @objc private func translateCurrentPage(_ sender: Any?) {
        guard let model = owner, let app = model.appModel,
              app.selectedTab == .browser, app.browser === model,
              model.webView === self else { return }
        app.extensions.performForcedPageTranslation()
    }

    @objc private func translateClickedImage(_ sender: Any?) {
        guard let target = resolvedImage,
              target.page == url,
              let model = owner, let app = model.appModel,
              app.selectedTab == .browser, app.browser === model,
              model.webView === self, !model.isShowingHome else {
            owner?.notice = "이미지를 확인하지 못했습니다. 다시 한 번 우클릭해 주세요."
            return
        }
        resolvedImage = nil
        app.extensions.performImageTranslationAction(
            clientX: target.clientX,
            clientY: target.clientY,
            imageSrc: target.imageSrc
        )
    }

    @objc private func captureAreaPage(_ sender: Any?) {
        guard let model = owner, let app = model.appModel,
              app.selectedTab == .browser, app.browser === model,
              model.webView === self, !model.isShowingHome,
              !BrowserScreenshotManager.shared.isCapturing else { return }
        BrowserScreenshotManager.shared.captureVisibleArea(appModel: app, model: model)
    }

    @objc private func captureFullPage(_ sender: Any?) {
        guard let model = owner, let app = model.appModel,
              app.selectedTab == .browser, app.browser === model,
              model.webView === self, !model.isShowingHome,
              !BrowserScreenshotManager.shared.isCapturing else { return }
        BrowserScreenshotManager.shared.captureFullPage(appModel: app, model: model)
    }

    @objc func toggleAutoShorts(_ sender: Any?) {
        guard AutoShorts.isBundledInHTT else { return }
        AutoShorts.isEnabled.toggle()
        let newState = AutoShorts.isEnabled
        owner?.notice = newState ? "YouTube Shorts 자동 넘김을 켰습니다." : "YouTube Shorts 자동 넘김을 껐습니다."
        if let tabs = owner?.appModel?.tabs {
            for tab in tabs {
                tab.webView?.evaluateJavaScript("window.__htdAutoShorts?.setEnabled(\(newState));", completionHandler: nil)
            }
        } else {
            evaluateJavaScript("window.__htdAutoShorts?.setEnabled(\(newState));", completionHandler: nil)
        }
    }
}

/// Hosts the tab's web view inside a plain AppKit container. For an HTML element (video player) fullscreen WebKit
/// replaces the web view in its superview with a placeholder and moves the web view into its own fullscreen window
/// (see `WKWebView.fullscreenState`). SwiftUI must therefore never own or re-add the `WKWebView` itself: it only owns
/// this container, and the web view is attached once and never touched while it is in or entering fullscreen.
struct LoginWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    var nativeInputAllowed: () -> Bool = { true }
    /// True while an opaque surface (lounge, another screen) fully covers this page. The container is then hidden in
    /// place so WebKit treats the page as not visible and stops compositing it; nothing is reloaded, reparented or
    /// resized, and un-hiding resumes the very same page. Never applied during element fullscreen.
    var isObscured: Bool = false

    final class Container: NSView {
        private(set) var webView: WKWebView?
        private var observation: NSKeyValueObservation?
        var nativeInputAllowed: () -> Bool = { true }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            wantsLayer = true
            layer?.masksToBounds = true
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard nativeInputAllowed() else { return nil }
            let localPoint = superview != nil ? convert(point, from: superview) : point
            guard bounds.contains(localPoint) else { return nil }
            return super.hitTest(point)
        }

        /// Hides or shows the container only; the web view stays attached at its size so state and scroll are kept.
        func applyObscured(_ obscured: Bool) {
            let target = obscured && webView?.fullscreenState == .notInFullscreen
            if isHidden != target { isHidden = target }
        }

        func attach(_ wv: WKWebView) {
            guard webView !== wv else {
                reattachIfNeeded()
                return
            }
            webView = wv
            observation = wv.observe(\.fullscreenState, options: [.new]) { [weak self] v, _ in
                guard v.fullscreenState == .notInFullscreen else {
                    // Element fullscreen always wins over the covered state.
                    DispatchQueue.main.async { if self?.isHidden == true { self?.isHidden = false } }
                    return
                }
                DispatchQueue.main.async { self?.reattachIfNeeded() }
            }
            reattachIfNeeded()
        }

        /// Adds the web view only when WebKit is not holding it for fullscreen (restore after exit is WebKit's own
        /// placeholder swap; this only covers a container rebuilt while fullscreen was active).
        private func reattachIfNeeded() {
            guard let wv = webView, wv.fullscreenState == .notInFullscreen, wv.superview !== self else { return }
            wv.removeFromSuperview()
            wv.frame = bounds
            wv.autoresizingMask = [.width, .height]
            addSubview(wv)
        }
    }

    func makeNSView(context: Context) -> Container {
        let container = Container()
        container.nativeInputAllowed = nativeInputAllowed
        container.attach(webView)
        container.applyObscured(isObscured)
        return container
    }

    func updateNSView(_ nsView: Container, context: Context) {
        nsView.nativeInputAllowed = nativeInputAllowed
        nsView.attach(webView)
        nsView.applyObscured(isObscured)
    }

    // Take exactly the space offered so the page never drives the window's minimum/ideal size.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Container, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 320, height: 240))
    }
}

/// Shared list of hosts the connection-assist proxy refused, with explicit per-session allow actions.
struct BlockedHostsList: View {
    @ObservedObject var connection: ConnectionManager
    var limit: Int = 50

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(connection.blocked.prefix(limit)) { item in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.host + (item.port > 0 && item.port != 443 ? ":\(item.port)" : "") + (item.count > 1 ? " ×\(item.count)" : ""))
                            .font(.caption.bold())
                        Text(item.reason).font(.caption2).foregroundColor(.secondary)
                    }
                    Spacer()
                    if item.code == "not_allowed" {
                        Button("이 주소만 허용") { connection.allowBlocked(item) }
                            .accessibilityLabel("\(item.host) 연결을 이번 세션 동안 허용")
                        if let site = siteDomain(forHost: item.host), site != item.host {
                            Button("\(site) 전체 허용") { connection.allowBlockedSite(item) }
                                .accessibilityLabel("\(site) 사이트 전체 연결을 이번 세션 동안 허용")
                        }
                    }
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

// MARK: - Browser Ad Blocker (WKContentRuleList)

/// Rule set applied to one tab. `.reduced` / `.off` are only ever used per tab after an explicit ad-blocker wall was
/// seen on that tab's current site; the global preference is never changed by them.
enum BrowserAdBlockMode: Equatable {
    case full
    case reduced
    case off
}

@MainActor
final class BrowserAdBlocker {
    static let shared = BrowserAdBlocker()

    static let ruleListIdentifier = "HTDBrowserAdBlockRules"
    static let reducedRuleListIdentifier = "HTDBrowserAdBlockRulesReduced"

    /// Maintained-in-source list of specific third-party ad domains.
    /// Strictly avoids broad URL matching and requires no external network fetch or dependency.
    static let adDomains: [String] = [
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "adservice.google.com",
        "adnxs.com",
        "criteo.com",
        "criteo.net",
        "openx.net",
        "rubiconproject.com",
        "pubmatic.com",
        "casalemedia.com",
        "taboola.com",
        "outbrain.com",
        "amazon-adsystem.com",
        "adroll.com",
        "zedo.com",
        "smartadserver.com",
        "popads.net",
        "popcash.net",
        "propellerads.com"
    ]

    /// Domains that ad-blocker detection scripts most commonly use as "bait" (they request a Google ad script or pixel
    /// and treat a blocked request as "ad blocker present"). The reduced set drops exactly these and keeps every other
    /// ad domain blocked. It is a heuristic subset, not a guarantee that a given site's detector stays quiet.
    static let detectionTriggerDomains: Set<String> = [
        "doubleclick.net",
        "googlesyndication.com",
        "googleadservices.com",
        "adservice.google.com"
    ]

    static var reducedAdDomains: [String] { adDomains.filter { !detectionTriggerDomains.contains($0) } }

    /// The reduced stage exists only while its rules differ materially from the full set (non-empty and strictly
    /// smaller); otherwise the wall handling goes straight to "off for this tab" instead of reloading twice.
    static var reducedIsDistinct: Bool {
        let reduced = reducedAdDomains
        return !reduced.isEmpty && reduced.count < adDomains.count
    }

    private struct Slot {
        var list: WKContentRuleList?
        var isCompiling = false
        var finished = false
        var callbacks: [(WKContentRuleList?) -> Void] = []
    }
    private var slots: [BrowserAdBlockMode: Slot] = [:]

    private init() {}

    static func ruleListJSON(domains: [String] = adDomains) -> String {
        let rules: [[String: Any]] = domains.map { domain in
            let escaped = NSRegularExpression.escapedPattern(for: domain)
            return [
                "trigger": [
                    "url-filter": "^https?://([a-zA-Z0-9.-]+\\.)?\(escaped)[:/]",
                    "load-type": ["third-party"]
                ],
                "action": [
                    "type": "block"
                ]
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: rules, options: []),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "[]"
    }

    /// True once a compile attempt of this mode finished (successfully or not): nothing is left to wait for.
    func isSettled(_ mode: BrowserAdBlockMode) -> Bool {
        guard mode != .off else { return true }
        return slots[mode]?.finished ?? false
    }

    func compiledList(_ mode: BrowserAdBlockMode) -> WKContentRuleList? {
        slots[mode]?.list
    }

    /// Compiles (once) and returns the rule list of `mode` (`.full` or `.reduced`); `.off` yields nil.
    func getRuleList(_ mode: BrowserAdBlockMode = .full, completion: @escaping (WKContentRuleList?) -> Void) {
        guard mode != .off else { completion(nil); return }
        var slot = slots[mode] ?? Slot()
        if let list = slot.list {
            completion(list)
            return
        }
        slot.callbacks.append(completion)
        let alreadyCompiling = slot.isCompiling
        slot.isCompiling = true
        slots[mode] = slot
        guard !alreadyCompiling else { return }

        let identifier = mode == .full ? Self.ruleListIdentifier : Self.reducedRuleListIdentifier
        let json = Self.ruleListJSON(domains: mode == .full ? Self.adDomains : Self.reducedAdDomains)
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: identifier,
            encodedContentRuleList: json
        ) { [weak self] list, error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                var slot = self.slots[mode] ?? Slot()
                slot.isCompiling = false
                slot.finished = true
                slot.list = list
                let callbacks = slot.callbacks
                slot.callbacks = []
                self.slots[mode] = slot
                if let error = error {
                    NSLog("[HttpsDown] Failed to compile ad block content rule list (\(identifier)): \(error.localizedDescription)")
                }
                for cb in callbacks { cb(list) }
            }
        }
    }

    /// Makes `ucc` carry exactly the compiled list of `mode` (none for `.off`). Synchronous and idempotent; a list
    /// that is not compiled yet is skipped here (the caller re-applies its then-current mode when compile finishes).
    func apply(_ mode: BrowserAdBlockMode, to ucc: WKUserContentController) {
        for other in [BrowserAdBlockMode.full, .reduced] where other != mode {
            if let list = slots[other]?.list { ucc.remove(list) }
        }
        if mode != .off, let list = slots[mode]?.list {
            ucc.remove(list)   // never stacked twice
            ucc.add(list)
        }
    }
}
