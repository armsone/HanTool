import SwiftUI
import AppKit
import WebKit

extension AppModel {
    /// 주소창 입력과 웹페이지의 마그넷 링크 클릭이 함께 쓰는 처리: 검증해 작업을 등록하면(같은 작업이 이미 있으면
    /// 그 작업 그대로) 다운로드 > 토렌트로 이동합니다. 실패하면 이동하지 않고 결과만 돌려줍니다.
    @MainActor
    @discardableResult
    func startMagnetDownload(_ rawInput: String) -> MagnetEnqueueOutcome {
        // 추가 브라우저 창에서도 토렌트 작업은 작업 대기열을 가진 주 모델 하나가 받는다.
        if let primary = primaryModel { return primary.startMagnetDownload(rawInput) }
        TorrentPeerDownloadSession.shared.bind(appModel: self)
        let outcome = TorrentPeerDownloadSession.shared.enqueueMagnet(
            rawInput: rawInput,
            destinationFolder: destinationFolder
        )
        switch outcome {
        case .enqueued, .retried, .alreadyActive:
            #if HTT_HOST
            HTDHostExport.shared.clearHostedTool()
            #endif
            UnifiedNavigationModel.shared.selectDownloadTab(.torrent, appModel: self) {
                #if HTT_HOST
                HTDHostExport.shared.clearHostedTool()
                #endif
            }
        case .invalid, .failed:
            break
        }
        return outcome
    }
}

/// "브라우저" tab: a compact tab strip above the active tab's page. Observes the AppModel, so a tab change always
/// hands the pane the new active model; its video list is the "이 페이지의 영상" tab.
struct BrowserView: View {
    static let footerHeight: CGFloat = 28
    static let headerHeight: CGFloat = 36 // Compact one-row header height.
    @ObservedObject var appModel: AppModel
    @Environment(\.bkPalette) private var palette
    /// False while the host keeps this screen mounted behind another destination (settings, downloads, a tool).
    private let isSurfaceActive: Bool

    init(appModel: AppModel, isSurfaceActive: Bool = true) {
        self.appModel = appModel
        self.isSurfaceActive = isSurfaceActive
    }

    var body: some View {
        BrowserPane(appModel: appModel, model: appModel.displayedBrowser, isSurfaceActive: isSurfaceActive)
            .background(palette.cardColor)
            .onAppear {
                HanaPanelHost.shared.attachAppModel(
                    appModel,
                    activeWebView: { [weak appModel] in appModel?.displayedBrowser.webView },
                    bookmarks: { [weak appModel] in appModel?.preferences.bookmarks ?? [] }
                )
                SiteCredentialStore.migrateLegacyGoogleCredentialIfNeeded()
                appModel.siteLoginKeeper.start()
            }
    }
}

private struct BrowserHomeQuickActionRow: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var model: LoginBrowserModel
    @Environment(\.bkPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Button {
                appModel.requestAddressFocus(for: model, isExplicit: true)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                    Text("주소창·검색")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(palette.textColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color))
            }
            .buttonStyle(.plain)
            .help("주소 입력창으로 바로 이동합니다")
            .accessibilityLabel("주소창·검색")

            #if HTT_HOST
            Button {
                HTDHostExport.shared.startScreenCapture()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 11))
                    Text("화면 번역")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(palette.textColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color))
            }
            .buttonStyle(.plain)
            .help("화면 번역 캡처를 시작합니다")
            .accessibilityLabel("화면 번역")
            #endif

            Button {
                #if HTT_HOST
                HTDHostExport.shared.clearHostedTool()
                #endif
                UnifiedNavigationModel.shared.navigateTo(
                    destination: .planner,
                    appModel: appModel,
                    selectTool: { _ in },
                    clearTool: {
                        #if HTT_HOST
                        HTDHostExport.shared.clearHostedTool()
                        #endif
                    }
                )
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "checklist")
                        .font(.system(size: 11))
                    Text("플래너")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(palette.textColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color))
            }
            .buttonStyle(.plain)
            .help("플래너를 엽니다")
            .accessibilityLabel("플래너")

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(palette.cardColor)
        .overlay(Divider(), alignment: .bottom)
    }
}
/// The active tab's page: address bar, status, banners, home or WebView, bottom bar (the former whole browser screen).
struct BrowserPane: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var model: LoginBrowserModel
    @ObservedObject var connection: ConnectionManager
    @ObservedObject var session: SessionManager
    @ObservedObject var siteRoutes: SiteRouteRules
    @ObservedObject var browsingConnection: ConnectionManager
    @ObservedObject var preferences: BrowserPreferences
    @ObservedObject var addressStore: AddressSearchStore
    @StateObject private var addressFlow = AddressRouteFlow()
    @State private var isShorteningLink = false
    @State private var shortLinkGeneration = 0
    @State private var shortLinkFeedback: ShortLinkFeedback?
    @State private var shortLinkFeedbackTask: Task<Void, Never>?

    private enum ShortLinkFeedback: Equatable {
        case creating
        case copied
        case unsupported
        case createFailed
        case copyFailed

        var label: String {
            switch self {
            case .creating: return "만드는 중"
            case .copied: return "복사 완료"
            case .unsupported: return "단축 불가"
            case .createFailed: return "생성 실패"
            case .copyFailed: return "복사 실패"
            }
        }

        var isFailure: Bool {
            switch self {
            case .unsupported, .createFailed, .copyFailed: return true
            case .creating, .copied: return false
            }
        }

        var hideDelayNanoseconds: UInt64? {
            switch self {
            case .creating: return nil
            case .copied: return 2_000_000_000
            case .unsupported, .createFailed, .copyFailed: return 3_200_000_000
            }
        }
    }

    private var shortLinkCandidateURL: URL? {
        guard !model.isShowingHome,
              let url = model.currentURL,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              !host.isEmpty,
              !Self.isLocalHost(host) else {
            return nil
        }
        let sensitiveKeys: Set<String> = [
            "token", "access_token", "id_token", "refresh_token",
            "auth", "authorization", "key", "api_key", "apikey",
            "secret", "password", "passwd", "pwd", "session",
            "sessionid", "sid", "code", "state", "sig", "signature",
            "credential", "bearer", "cookie", "jwt"
        ]
        if let items = components.queryItems,
           items.contains(where: { sensitiveKeys.contains($0.name.lowercased()) }) {
            return nil
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            let fragmentKeys = fragment
                .split(whereSeparator: { $0 == "&" || $0 == ";" })
                .compactMap { $0.split(separator: "=", maxSplits: 1).first?.lowercased() }
            if fragmentKeys.contains(where: { sensitiveKeys.contains($0) }) {
                return nil
            }
        }
        return url
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host.hasSuffix(".") || !host.contains(".") {
            return true
        }
        if host.contains(":") || host.hasPrefix("[") || host.hasSuffix("]") {
            return true
        }
        let internalSuffixes = [
            ".localhost", ".local", ".internal", ".home.arpa",
            ".lan", ".corp", ".intranet", ".localdomain"
        ]
        if host == "localhost" || internalSuffixes.contains(where: { host.hasSuffix($0) }) {
            return true
        }
        let labels = host.split(separator: ".")
        if labels.count == 4 && labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
            return true
        }
        return false
    }

    private static func validatedShortLink(from data: Data) -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = (object["shortUrl"] ?? object["short_url"] ?? object["shortURL"] ?? object["url"]) as? String,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.host?.lowercased() == "hanstree.com",
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.hasPrefix("/s/") else {
            return nil
        }
        let code = components.path.dropFirst(3)
        guard !code.isEmpty,
              code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            return nil
        }
        return components.url
    }

    private final class ShortLinkRedirectBlocker: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private func cancelShortLinkState() {
        shortLinkGeneration += 1
        shortLinkFeedbackTask?.cancel()
        shortLinkFeedbackTask = nil
        isShorteningLink = false
        shortLinkFeedback = nil
    }

    private func showShortLinkFeedback(_ feedback: ShortLinkFeedback, generation: Int) {
        shortLinkFeedbackTask?.cancel()
        shortLinkFeedbackTask = nil
        shortLinkFeedback = feedback
        guard let delay = feedback.hideDelayNanoseconds else { return }
        shortLinkFeedbackTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, shortLinkGeneration == generation else { return }
            shortLinkFeedback = nil
            shortLinkFeedbackTask = nil
        }
    }

    private func copyShortLink() {
        guard !isShorteningLink else { return }
        guard let targetURL = shortLinkCandidateURL else {
            shortLinkGeneration += 1
            showShortLinkFeedback(.unsupported, generation: shortLinkGeneration)
            return
        }
        guard let endpoint = URL(string: "https://hanstree.com/api/short-links"),
              let body = try? JSONSerialization.data(withJSONObject: ["url": targetURL.absoluteString]) else {
            shortLinkGeneration += 1
            showShortLinkFeedback(.createFailed, generation: shortLinkGeneration)
            return
        }

        shortLinkGeneration += 1
        let generation = shortLinkGeneration
        let targetModelID = ObjectIdentifier(model)
        let targetURLString = targetURL.absoluteString
        isShorteningLink = true
        showShortLinkFeedback(.creating, generation: generation)

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData

        let urlSession = URLSession(configuration: config, delegate: ShortLinkRedirectBlocker(), delegateQueue: nil)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://hanstree.com", forHTTPHeaderField: "Origin")
        request.httpBody = body

        Task { @MainActor in
            defer {
                urlSession.finishTasksAndInvalidate()
                if shortLinkGeneration == generation {
                    isShorteningLink = false
                    if shortLinkFeedback == .creating {
                        shortLinkFeedback = nil
                    }
                }
            }
            do {
                let (data, response) = try await urlSession.data(for: request)
                guard shortLinkGeneration == generation,
                      ObjectIdentifier(model) == targetModelID,
                      !model.isShowingHome,
                      model.currentURL?.absoluteString == targetURLString else {
                    return
                }
                guard let http = response as? HTTPURLResponse,
                      (200...299).contains(http.statusCode),
                      let shortURL = Self.validatedShortLink(from: data) else {
                    showShortLinkFeedback(.createFailed, generation: generation)
                    return
                }
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                guard pasteboard.setString(shortURL.absoluteString, forType: .string),
                      pasteboard.string(forType: .string) == shortURL.absoluteString else {
                    showShortLinkFeedback(.copyFailed, generation: generation)
                    return
                }
                showShortLinkFeedback(.copied, generation: generation)
            } catch {
                guard shortLinkGeneration == generation,
                      ObjectIdentifier(model) == targetModelID,
                      !model.isShowingHome,
                      model.currentURL?.absoluteString == targetURLString else {
                    return
                }
                showShortLinkFeedback(.createFailed, generation: generation)
            }
        }
    }

    @ObservedObject var extensions: BrowserExtensionManager
    @ObservedObject private var installedAppsIndex = InstalledAppsIndex.shared
    @ObservedObject private var contactsIndex = LocalContactsIndex.shared
    @EnvironmentObject private var appearance: AppearanceStore
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var screenshotManager = BrowserScreenshotManager.shared
    @ObservedObject private var interactionUnlock = BrowserInteractionUnlock.shared
    @State private var bookmarkTarget: BookmarkItem?
    @State private var showingHomeSettings = false
    @State private var showingCacheSettings = false
    @State private var showingInstalledApps = false
    @State private var showingBrowserMenu = false
    @State private var menuPage = BrowserMenuPage.grid
    // 주소줄에 고정한 도구. 고정하지 않아도 ☰ 메뉴에서 같은 기능을 쓴다.
    @AppStorage("browserToolbarPinHome", store: HTDBrowserDefaults.standard) private var pinHome = true
    @AppStorage("browserToolbarPinBookmark", store: HTDBrowserDefaults.standard) private var pinBookmark = true
    @AppStorage("browserToolbarPinShortLink", store: HTDBrowserDefaults.standard) private var pinShortLink = false
    @AppStorage("browserToolbarPinSiteRoute", store: HTDBrowserDefaults.standard) private var pinSiteRoute = false
    @AppStorage("browserToolbarPinMobile", store: HTDBrowserDefaults.standard) private var pinMobile = false
    @AppStorage("browserToolbarPinInteractionUnlock", store: HTDBrowserDefaults.standard) private var pinInteractionUnlock = false
    @AppStorage("browserToolbarPinCapture", store: HTDBrowserDefaults.standard) private var pinCapture = true
    @State private var siteLoginPolicyRevision = 0
    @AppStorage(AutoShorts.storageKey, store: HTDBrowserDefaults.standard) private var autoShortsEnabled = true
    @State private var showingPopupSettings = false
    @State private var showingAdManagement = false
    @State private var activeExtensionProblem: String? = nil
    @State private var activeExtensionNotice: String? = nil
    @State private var extensionProblemDismissTask: Task<Void, Never>? = nil
    @State private var extensionNoticeDismissTask: Task<Void, Never>? = nil
    @State private var lastSeenProblemRaw: String? = nil
    @State private var lastScheduledNoticeToken: Int = 0
    @State private var showingStatusNoticePopover = false
    @FocusState private var addressFocused: Bool
    @State private var fieldFocused = false
    @State private var pickerHovering = false
    @State private var pickerSelection = 0
    /// Address text the picker must stay hidden for: text the app itself put in the field (navigation, focus gain,
    /// a finished choice, Esc). Only text that differs from it was typed or pasted by the user.
    @State private var pickerSuppressedText: String? = nil
    @State private var pickerKeyMonitor: Any?
    @State private var addressFieldAnchor = AddressFieldAnchorBox()
    /// Address text the highlighted row was moved on; the highlight returns to the first row for any other text.
    @State private var pickerSelectionText: String? = nil
    @State private var pendingContactsPickerQuery: String? = nil
    @State private var restoringContactsPickerFocus = false
    @State private var paneAvailableHeight: CGFloat = 400
    // The status bar lives in a bottom overlay so it never reserves layout height while hidden. The generation token
    // keeps a cancelled sleep from clearing a newer timer.
    @State private var isBottomStatusBarVisible = false
    @State private var isBottomStatusBarHovered = false
    @State private var bottomStatusBarHideTask: Task<Void, Never>? = nil
    @State private var bottomStatusBarGeneration = 0
    @State private var bottomStatusBarDeadline: Date? = nil
    @State private var bottomStatusBarRemaining: TimeInterval? = nil
    @StateObject private var webPageAgent = WebPageAgentCoordinator()
    @StateObject private var pageFind = PageFindController()
    let plannerSession: SAWProjectSession?
    private let isSurfaceActive: Bool

    init(appModel: AppModel, model: LoginBrowserModel, plannerSession: SAWProjectSession? = nil, isSurfaceActive: Bool = true) {
        self.appModel = appModel
        self.model = model
        self.plannerSession = plannerSession
        self.isSurfaceActive = isSurfaceActive
        self.connection = appModel.connection
        self.session = appModel.session
        self.siteRoutes = appModel.siteRoutes
        self.browsingConnection = appModel.browsingConnection
        self.preferences = appModel.preferences
        self.addressStore = appModel.preferences.addressSearch
        self.extensions = appModel.extensions
    }

    var isPaneActive: Bool {
        if let ps = plannerSession {
            return appModel.selectedTab == .saw && ps.workspace.selectedProjectID == ps.projectID && ps.selectedTabID == model.tabID
        }
        let isBrowserContext = appModel.selectedTab == .browser || appModel.selectedTab == .speed || appModel.selectedTab == .pageVideos
        return isBrowserContext && appModel.displayedBrowser === model
    }

    private var isPageCovered: Bool {
        appModel.isLoungeCoveringPage || appModel.isTabOverviewPresented || !isPaneActive
    }

    /// The page is fully hidden behind an opaque surface (the lounge overlay, or another screen the host put in front)
    /// and nothing needs it to keep rendering: no playing media, no running page agent, no capture. Hiding only tells
    /// WebKit the page is not visible; the web view is neither reloaded nor reparented and wakes up as it was.
    private var isPageObscured: Bool {
        guard plannerSession == nil, model.webView != nil, !model.isShowingHome else { return false }
        // Same condition the overlay uses to actually draw the lounge, so a page is never hidden under nothing.
        let loungeDrawn = appModel.isLoungePresented && !appModel.isTabOverviewPresented
            && appModel.loungeReader != nil
        guard loungeDrawn || !isSurfaceActive else { return false }
        guard !screenshotManager.isCapturing, screenshotManager.captureStatus == nil else { return false }
        switch webPageAgent.mode {
        case .idle, .stopped, .completed, .error: break
        default: return false
        }
        return PageAudioController.shared.audioState(for: model.webView) == .silent
    }

    /// No page tab is open (only the lounge's backing start page exists) and the lounge is actually drawn over it.
    private var isBackingHomeCoveredByLounge: Bool {
        plannerSession == nil && model.isShowingHome && appModel.pageTabs.isEmpty
            && appModel.isLoungePresented && !appModel.isTabOverviewPresented && appModel.loungeReader != nil
    }

    private var isUnseenRestoration: Bool {
        plannerSession == nil && !model.hasBeenPresented && ((model.restoresOnActivate && model.holdsPendingAddress) || model.isUnseenPreview)
    }

    private var sessionModeMismatch: Bool {
        guard session.isAlive, session.hasPrimaryStore else { return false }
        let current: Int? = connection.enabled ? connection.generation : nil
        return session.proxyGeneration != current
    }

    private var isCurrentURLBookmarked: Bool {
        guard let url = model.currentURL?.absoluteString else { return false }
        return preferences.isBookmarked(url: url)
    }

    private func toggleBookmark() {
        guard let url = model.currentURL?.absoluteString else { return }
        if isCurrentURLBookmarked {
            if preferences.removeBookmark(url: url) {
                model.notice = "즐겨찾기를 해제했습니다."
            }
        } else {
            let title = model.pageTitle.isEmpty ? (model.currentURL?.host ?? "웹 페이지") : model.pageTitle
            if preferences.addBookmark(url: url, title: title) {
                model.notice = "즐겨찾기에 추가했습니다."
            }
        }
    }

    private func chooseBookmarkCategory() {
        guard let url = model.currentURL, !model.isShowingHome else { return }
        let title = model.pageTitle.isEmpty ? (url.host ?? "웹 페이지") : model.pageTitle
        bookmarkTarget = BookmarkItem(title: title, url: url.absoluteString)
    }

    private func categoryChoice(_ name: String, id: UUID?, target: BookmarkItem) -> some View {
        let existing = preferences.bookmark(for: target.url)
        let alreadyInCategory = existing.map { item in
            preferences.bookmarks.contains { $0.url == item.url && $0.categoryID == id }
        } ?? false
        return Button {
            bookmarkTarget = nil
            guard !alreadyInCategory else { return }
            let saved: Bool
            if let existing {
                saved = preferences.moveBookmark(id: existing.id, toCategory: id, atCategoryIndex: Int.max)
            } else {
                saved = preferences.addBookmark(url: target.url, title: target.title, categoryID: id)
            }
            model.notice = saved ? "\(name)에 저장했습니다." : preferences.errorMessage
        } label: {
            HStack {
                Text(name)
                Spacer()
                if alreadyInCategory { Image(systemName: "checkmark") }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 웹 앱 전용 창: 브라우저 UI 없이 페이지만 보인다.
    private var isWebAppPane: Bool { plannerSession == nil && appModel.webAppID != nil }
    private var showsChrome: Bool { !isWebAppPane || appModel.webAppToolbarRevealed }

    var body: some View {
        VStack(spacing: 0) {
            if showsChrome {
                toolbar
                    .zIndex(1)   // the address search picker hangs below the toolbar over the page
                    .onExitCommand { if isWebAppPane { appModel.webAppToolbarRevealed = false } }
            }
            if connection.enabled && (model.recoveryInProgress || model.recoveryProblem != nil || hasUnallowableRefusals) { recoveryPanel }
            if pageFind.isPresented { PageFindBar(find: pageFind) }

            if showsChrome { Divider() }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    Group {
                        if isBackingHomeCoveredByLounge || (!showsChrome && model.isShowingHome) {
                            // The placeholder start page behind the lounge is never seen (closing the lounge opens a new
                            // tab or the favorites home), so its whole tile grid is not built while the lounge is up.
                            Color.clear
                        } else if model.isShowingHome {
                            VStack(spacing: 0) {
                                BrowserHomeView(appModel: appModel, model: model, preferences: preferences, onOpenNewTab: { target in
                                    guard let validated = BrowserPreferences.validateWebURL(target),
                                          let url = URL(string: validated) else { return }
                                    if let ps = plannerSession {
                                        ps.newTab(url: url)
                                    } else {
                                        if appModel.pageTabs.count >= AppModel.maxTabs {
                                            model.notice = "더 이상 탭을 열 수 없습니다. (최대 \(AppModel.maxTabs)개)"
                                            return
                                        }
                                        appModel.newTab(explicitURL: true)?.open(validated)
                                    }
                                })
                            }
                        } else {
                            pageArea
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.bgColor)
                }
                .onAppear { paneAvailableHeight = geo.size.height }
                .onChange(of: geo.size.height) { _, newHeight in paneAvailableHeight = newHeight }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if plannerSession == nil && appModel.isTabOverviewPresented {
                    TabOverviewView(appModel: appModel)
                } else if plannerSession == nil && appModel.isLoungePresented, let lounge = appModel.lounge, let reader = appModel.loungeReader {
                    LoungeWorkspaceView(
                        store: lounge, preferences: preferences, reader: reader, appearance: appearance,
                        currentPage: loungeCurrentPage,
                        openLinks: { appModel.openLoungeLinks($0) },
                        openHana: {
                            appModel.serviceOwner.temporaryShowHanaPanel = true
                            appModel.serviceOwner.setAIPanelOpen(true)
                        },
                        onUserClose: appModel.isSatellite ? { appModel.closeLounge() } : nil,
                        appModel: appModel)
                    .environment(\.loungeSurfaceActive, isSurfaceActive)
                }
            }
        }
        .background(palette.cardColor)
        .overlay(alignment: .bottom) {
            bottomStatusBarHost
        }
        .modifier(PageFindLifecycle(find: pageFind, appModel: appModel, model: model,
                                    isEnabled: plannerSession == nil && isSurfaceActive))
        .modifier(TrackpadEdgeShortcutRunner(isActive: plannerSession == nil && isPaneActive,
                                             run: { launchAppShortcut($0) }))
        .onAppear {
            if plannerSession == nil && isPaneActive {
                appModel.activeAddressFieldAnchor = addressFieldAnchor
            }
            if !isPageCovered || !isUnseenRestoration {
                model.activate()
            }
            if bottomStatusBarIsAvailable {
                showBottomStatusBar()
            }
            webPageAgent.syncContext(tab: model)
            syncExtensionProblemBanner(extensions.problemText)
            syncExtensionNoticeBanner(extensions.notice, revision: extensions.noticeRevision)
        }
        .onChange(of: extensions.problemText) { _, newProblem in
            syncExtensionProblemBanner(newProblem)
        }
        .onChange(of: extensions.noticeRevision) { _, newRev in
            syncExtensionNoticeBanner(extensions.notice, revision: newRev)
        }
        .onChange(of: bottomStatusBarSignature) { _, _ in
            showBottomStatusBar()
        }
        // A 길찾기 lookup belongs to the tab it was started in: leaving that tab or this screen drops it.
        .onChange(of: model.tabID) { _, _ in
            if plannerSession == nil && isPaneActive {
                appModel.activeAddressFieldAnchor = addressFieldAnchor
            }
            if !isPageCovered || !isUnseenRestoration {
                model.activate()
            }
            addressFlow.cancel()
            webPageAgent.syncContext(tab: model)
        }
        .onChange(of: isPaneActive) { _, active in
            guard plannerSession == nil else { return }
            if active {
                appModel.activeAddressFieldAnchor = addressFieldAnchor
            } else if appModel.activeAddressFieldAnchor === addressFieldAnchor {
                appModel.activeAddressFieldAnchor = nil
            }
        }
        .onChange(of: appModel.selectedTab) { _, selection in
            if !isPaneActive {
                addressFocused = false
                fieldFocused = false
                pickerHovering = false
                addressFlow.cancel()
                webPageAgent.teardown()
            } else {
                webPageAgent.syncContext(tab: model)
                consumeAddressFocusRequest()
                syncExtensionProblemBanner(extensions.problemText)
                syncExtensionNoticeBanner(extensions.notice, revision: extensions.noticeRevision)
            }
        }
        .onChange(of: appModel.isLoungePresented) { _, presented in
            guard plannerSession == nil, presented else { return }
            BrowserScreenshotManager.shared.cancelLiveWidgetPin()
            addressFocused = false
            fieldFocused = false
            pickerHovering = false
            addressFlow.cancel()
        }
        .onChange(of: appModel.isTabOverviewPresented) { _, presented in
            guard plannerSession == nil else { return }
            if presented {
                BrowserScreenshotManager.shared.cancelLiveWidgetPin()
                addressFocused = false
                fieldFocused = false
                pickerHovering = false
                addressFlow.cancel()
            }
        }
        .onChange(of: isPageCovered) {
            if !isPageCovered && isUnseenRestoration {
                model.activate()
            }
        }
        .onChange(of: model.isLoading) { _, loading in
            if !loading {
                if !model.isShowingHome {
                    interactionUnlock.apply(to: model.webView, url: model.webView?.url ?? model.currentURL)
                }
                if plannerSession == nil {
                    appModel.captureTabThumbnail(for: model, force: true)
                }
            }
        }
        .onChange(of: model.tabID) { _, _ in
            if !model.isShowingHome {
                interactionUnlock.apply(to: model.webView, url: model.webView?.url ?? model.currentURL)
            }
        }
        .onChange(of: model.currentURL) { _, newURL in
            if isWebAppPane { appModel.webAppToolbarRevealed = false }   // 이동이 끝나면 다시 사이트만 보인다.
            if !model.isShowingHome {
                interactionUnlock.apply(to: model.webView, url: model.webView?.url ?? newURL)
            }
        }
        .onDisappear {
            pendingContactsPickerQuery = nil
            if plannerSession == nil && appModel.activeAddressFieldAnchor === addressFieldAnchor {
                appModel.activeAddressFieldAnchor = nil
            }
            addressFlow.cancel()
            bottomStatusBarHideTask?.cancel()
            bottomStatusBarHideTask = nil
            bottomStatusBarGeneration += 1
            isBottomStatusBarHovered = false
            webPageAgent.teardown()
            extensionProblemDismissTask?.cancel()
            extensionProblemDismissTask = nil
            activeExtensionProblem = nil
            extensionNoticeDismissTask?.cancel()
            extensionNoticeDismissTask = nil
            activeExtensionNotice = nil
        }
        .sheet(isPresented: Binding(get: { addressFlow.isPresented },
                                    set: { if !$0 { addressFlow.cancel() } })) {
            AddressRouteSheet(flow: addressFlow)
                .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingInstalledApps) {
            InstalledWebAppsView {
                showingInstalledApps = false
            }
            .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingCacheSettings) {
            BrowserCacheSettingsSheet(appModel: appModel) {
                showingCacheSettings = false
            }
            .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingPopupSettings) {
            BrowserPopupSettingsSheet {
                showingPopupSettings = false
            }
            .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingAdManagement) {
            BrowserAdManagementSheet(appModel: appModel, model: model, preferences: preferences) {
                showingAdManagement = false
            }
            .byungkiThemed(palette)
        }
        .sheet(isPresented: $showingHomeSettings) {
            BrowserHomeSettingsSheet(preferences: preferences, model: model) {
                showingHomeSettings = false
            }
            .byungkiThemed(palette)
        }
    }

    /// The page itself keeps the system appearance, so the theme never changes how a site renders.
    private func keepSystemAppearance(_ wv: WKWebView) {
        let name: NSAppearance.Name = appearance.systemIsDark ? .darkAqua : .aqua
        if wv.appearance?.name != name { wv.appearance = NSAppearance(named: name) }
    }

    @State private var isRefreshPopoverPresented = false

    private var toolbar: some View {
        HStack(spacing: 8) {
            navigationGroup

            addressBarGroup

            primaryActionGroup
        }
        .padding(.horizontal, 10)
        .frame(height: BrowserView.headerHeight)
        .contentShape(Rectangle())
        .contextMenu { toolbarPinItems }
    }

    @ViewBuilder
    private var toolbarPinItems: some View {
        Toggle("홈 버튼 고정", isOn: $pinHome)
        Toggle("즐겨찾기 별 고정", isOn: $pinBookmark)
        Toggle("단축 주소 고정", isOn: $pinShortLink)
        Toggle("연결 도움 고정", isOn: $pinSiteRoute)
        Toggle("모바일 보기 고정", isOn: $pinMobile)
        Toggle("우클릭 해제 고정", isOn: $pinInteractionUnlock)
        Toggle("화면 캡처 고정", isOn: $pinCapture)
    }

    private var navigationGroup: some View {
        HStack(spacing: 3) {
            Button {
                if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(model.isShowingHome || !model.canGoBack)
            .help("뒤로")
            .accessibilityLabel("뒤로 가기")

            Button {
                if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
                model.goForward()
            } label: {
                Image(systemName: "chevron.right")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(model.isShowingHome || !model.canGoForward)
            .help("앞으로")
            .accessibilityLabel("앞으로 가기")

            PageRefreshButton(
                model: model,
                isEnabled: !model.isShowingHome && model.webView != nil,
                onLongPress: {
                    isRefreshPopoverPresented = true
                }
            ) {
                if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
                if model.isLoading { model.stopLoading() } else { model.reload() }
            }
            .frame(width: 22, height: 22)
            .popover(isPresented: $isRefreshPopoverPresented, arrowEdge: .bottom) {
                PageRefreshPopoverView(
                    coordinator: PageRefreshCoordinator.coordinator(for: model)
                ) {
                    isRefreshPopoverPresented = false
                }
            }
            .onChange(of: model.tabID) { _, _ in
                isRefreshPopoverPresented = false
            }

            if pinHome && !isWebAppPane {
            Button {
                if plannerSession == nil, appModel.supportsFavoritesHome {
                    appModel.selectFavoritesHome()
                    return
                }
                if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
                model.goHome()
                appModel.requestAddressFocus(for: model)
            } label: {
                Image(systemName: "house")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help(homeButtonHelpText)
            .accessibilityLabel("시작 화면으로 이동")
            .background { homeRollingAnchor }
            }

            if pinBookmark {
            Button(action: toggleBookmark) {
                Image(systemName: isCurrentURLBookmarked ? "star.fill" : "star")
                    .foregroundColor(isCurrentURLBookmarked ? .yellow : palette.textColor)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .disabled(model.isShowingHome || model.currentURL == nil)
            .highPriorityGesture(
                LongPressGesture(minimumDuration: 0.5)
                    .exclusively(before: TapGesture())
                    .onEnded { gesture in
                        switch gesture {
                        case .first(true): chooseBookmarkCategory()
                        case .second: toggleBookmark()
                        default: break
                        }
                    }
            )
            .popover(item: $bookmarkTarget, arrowEdge: .bottom) { target in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(preferences.categories) { category in
                            categoryChoice(category.name, id: category.id, target: target)
                        }
                        categoryChoice("미분류", id: nil, target: target)
                    }
                }
                .padding(6)
                .frame(width: 200, height: min(320, CGFloat(preferences.categories.count + 1) * 26 + 12))
                .accessibilityLabel("즐겨찾기 카테고리")
            }
            .accessibilityAction(named: "카테고리 선택", chooseBookmarkCategory)
            .help((isCurrentURLBookmarked ? "즐겨찾기 해제" : "현재 페이지를 즐겨찾기에 추가") + " · 길게 눌러 카테고리 선택")
            .accessibilityLabel(isCurrentURLBookmarked ? "즐겨찾기 해제" : "현재 페이지를 즐겨찾기에 추가")
            }
        }
        .foregroundColor(palette.textColor)
    }

    private var hasHomeRollingMenu: Bool {
        plannerSession == nil && appModel.supportsFavoritesHome && isPaneActive && isSurfaceActive
    }

    private var homeButtonHelpText: String {
        let text: String = "시작 화면으로 이동"
        return hasHomeRollingMenu ? text + "\n우클릭으로 롤링 탭 설정" : text
    }

    /// 주소줄 집 단추의 우클릭(롤링 탭) 자리. 즐겨찾기 홈으로 가는 화면에서만 둔다.
    @ViewBuilder
    private var homeRollingAnchor: some View {
        if hasHomeRollingMenu {
            TitlebarRollingMenuAnchor(appModel: appModel, screen: .home, accent: palette.accentColor)
        }
    }

    private var addressBarGroup: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
            TextField("주소, 검색, 명령어", text: $model.address)
                .textFieldStyle(.plain)
                .focused($addressFocused)
                .onSubmit { submitAddressField() }
                .background(AddressFieldAnchor(box: addressFieldAnchor))
                .onChange(of: model.address) { _, newValue in
                    if newValue != pickerSelectionText {
                        pickerSelection = 0
                        pickerSelectionText = nil
                    }
                    if newValue != pendingContactsPickerQuery {
                        pendingContactsPickerQuery = nil
                    }
                    if !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       model.notice == "클립보드에 주소가 없습니다." {
                        model.notice = nil
                    }
                    if !addressFocused { pickerSuppressedText = newValue }
                }
                .onChange(of: addressFocused) { _, focused in
                    fieldFocused = focused
                    if focused {
                        if restoringContactsPickerFocus {
                            restoringContactsPickerFocus = false
                        } else {
                            pickerSuppressedText = model.address
                        }
                    }
                }
                .onChange(of: model.currentURL) { _, _ in pickerSuppressedText = model.address }
                .onChange(of: model.isShowingHome) { _, _ in pickerSuppressedText = model.address }
                .onAppear {
                    installPickerKeyMonitor()
                    consumeAddressFocusRequest()
                    installedAppsIndex.ensureLoaded()
                    if addressStore.contactsSearchEnabled {
                        contactsIndex.loadIfAuthorized(enabled: true)
                    }
                }
                .onDisappear { removePickerKeyMonitor() }
                // A tab switch reuses this view, while the monitor keeps the `model` it was installed with.
                .onChange(of: ObjectIdentifier(model)) { _, _ in installPickerKeyMonitor() }
                // A site was added, removed or switched in settings: an old row number must not point at another site.
                .onChange(of: searchRecommendationIDs) { _, _ in
                    pickerSelection = 0
                    pickerSelectionText = nil
                }
                .onChange(of: appModel.addressFocusRequest) { _, _ in consumeAddressFocusRequest() }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in consumeAddressFocusRequest() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    consumeAddressFocusRequest()
                    if addressStore.contactsSearchEnabled {
                        contactsIndex.refreshAuthorizationStatus()
                        if contactsIndex.isAuthorized {
                            contactsIndex.loadIfAuthorized(enabled: true)
                        }
                    }
                    restorePendingContactsPickerIfNeeded()
                }
                .onChange(of: contactsIndex.authorizationStatus) { _, _ in
                    restorePendingContactsPickerIfNeeded()
                }
                .accessibilityLabel("사이트 주소")

            Button { submitAddressField() } label: {
                Image(systemName: "arrow.right.circle.fill")
                    .foregroundStyle(palette.accentColor)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
                .buttonStyle(.plain)
                .highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.5)
                        .exclusively(before: TapGesture())
                        .onEnded { result in
                            switch result {
                            case .first(true):
                                model.address = ""
                                let pasted = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                if pasted.isEmpty {
                                    model.notice = "클립보드에 주소가 없습니다."
                                } else {
                                    model.address = pasted
                                    pickerSelection = 0   // a pasted search phrase goes straight to the default engine
                                    runAddressCommand()
                                }
                            case .second:
                                submitAddressField()
                            default:
                                break
                            }
                        }
                )
                .help("짧게 누르면 주소 열기, 길게 누르면 클립보드 주소 붙여 넣고 바로 열기")
                .accessibilityLabel("주소 열기")
                .accessibilityHint("짧게 누르면 주소 열기, 길게 누르면 클립보드 주소 붙여 넣고 바로 열기")
            }
            .padding(.leading, 7)
            .padding(.trailing, 3)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .strokeBorder(addressFocused ? palette.accentColor : Color(nsColor: .separatorColor),
                              lineWidth: addressFocused ? 2 : 1)
                .allowsHitTesting(false))
                .overlay(alignment: .topLeading) {
                    if slashListVisible {
                        AddressSlashPicker(choices: slashChoices,
                                           maxAvailableHeight: max(60, paneAvailableHeight - 8),
                                           selection: $pickerSelection,
                                           onHover: { pickerHovering = $0 },
                                           onChoose: { chooseSlash($0) })
                            .offset(y: 28)
                            .frame(maxWidth: 420)
                    } else if addressPickerEligible {
                        let rows = localTargets
                        if !rows.isEmpty || !searchRecommendations.isEmpty || contactsAffordanceVisible {
                            AddressLocalAndSearchPicker(query: pickerQuery ?? "",
                                                        localTargets: rows,
                                                        services: searchRecommendations,
                                                        contactsState: contactsAffordanceState,
                                                        maxAvailableHeight: max(60, paneAvailableHeight - 8),
                                                        selection: $pickerSelection,
                                                        showsSelection: !rows.isEmpty || isDefaultSearchSelection || pickerSelectionText == model.address,
                                                        allowHoverSelection: !rows.isEmpty || isDefaultSearchSelection,
                                                        onHover: { pickerHovering = $0 },
                                                        onChooseLocal: { chooseLocalTarget($0) },
                                                        onChooseSearch: { openSearch(serviceID: $0) },
                                                        onEnableContacts: { enableContactsSearchFromPicker() },
                                                        onOpenContactsPrivacy: { openContactsPrivacySettings() })
                                .offset(y: 28)
                                .frame(maxWidth: 420)
                        }
                    }
                }
            .zIndex(1)

            if pinShortLink || shortLinkFeedback != nil {
            Button {
                copyShortLink()
            } label: {
                Group {
                    switch shortLinkFeedback {
                    case .creating:
                        ProgressView()
                            .controlSize(.mini)
                    case .copied:
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    case .unsupported, .createFailed, .copyFailed:
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    case nil:
                        Image(systemName: "link")
                    }
                }
                .frame(width: 16, height: 16)
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .disabled(isShorteningLink || shortLinkCandidateURL == nil)
            .help("단축 주소 복사 (현재 페이지 전체 주소를 Hanstree로 보내 단축 주소를 만듭니다)")
            .accessibilityLabel("단축 주소 복사")
            .accessibilityValue(shortLinkFeedback?.label ?? "")
            .accessibilityHint("누르면 현재 페이지의 전체 주소를 Hanstree로 보내 단축 주소를 만들고 클립보드에 복사합니다")
            .overlay(alignment: .leading) {
                if let feedback = shortLinkFeedback {
                    Text(feedback.label)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color(nsColor: .windowBackgroundColor))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        )
                        .fixedSize()
                        .allowsHitTesting(false)
                        .alignmentGuide(.leading) { dimensions in
                            dimensions[.trailing] + 6
                        }
                        .accessibilityHidden(true)
                }
            }
            .zIndex(1)
            }

            if pinSiteRoute || siteRouteNeedsAttention {
                siteRouteControl
            }
        }
        .frame(minWidth: 160, maxWidth: .infinity)
        .onChange(of: ObjectIdentifier(model)) { _, _ in cancelShortLinkState() }
        .onChange(of: model.currentURL) { _, _ in cancelShortLinkState() }
        .onChange(of: model.isShowingHome) { _, _ in cancelShortLinkState() }
        .onDisappear { cancelShortLinkState() }
    }

    private var addressCommand: AddressCommand {
        AddressCommandResolver.resolve(model.address, store: addressStore)
    }

    private var isDefaultSearchSelection: Bool {
        if case .pickEngine = addressCommand { return true }
        return false
    }

    /// The search words while the field text is an ordinary search or an exact command/shortcut.
    private var pickerQuery: String? {
        switch addressCommand {
        case .pickEngine(let query):
            return query
        case .openURL:
            let folded = AddressText.fold(model.address)
            guard !folded.isEmpty,
                  addressStore.services.contains(where: {
                      $0.enabled && $0.allNames.contains { AddressText.fold($0) == folded }
                  }) else {
                return nil
            }
            let normalized = AddressText.normalizedInput(model.address)
            return normalized.isEmpty ? nil : normalized
        case .openApp, .openFolder:
            let normalized = AddressText.normalizedInput(model.address)
            return normalized.isEmpty ? nil : normalized
        case .openAI, .hana, .maxQuestion, .hanaWindow, .route, .empty, .open, .invalid:
            return nil
        }
    }

    /// The rows of the search choice: what is shown, moved through and opened.
    private var searchRecommendations: [AddressService] { addressStore.recommendedSearches }
    private var searchRecommendationIDs: [String] { searchRecommendations.map { $0.id } }

    private var localTargets: [AddressLocalTarget] {
        guard let query = pickerQuery, !query.isEmpty, slashChoices.isEmpty else { return [] }
        return AddressLocalMatcher.match(
            query: query,
            bookmarks: preferences.bookmarks,
            store: addressStore,
            installedApps: installedAppsIndex.apps,
            contacts: contactsIndex.contacts,
            contactsEnabled: addressStore.contactsSearchEnabled
        )
    }

    private var contactsAffordanceState: AddressContactsAffordanceState {
        guard let query = pickerQuery, slashChoices.isEmpty, Self.looksLikeNameQuery(query) else {
            return .none
        }
        if !addressStore.contactsSearchEnabled {
            return .optInPrompt
        }
        switch contactsIndex.authorizationStatus {
        case .notDetermined:
            return .optInPrompt
        case .denied:
            return .denied
        case .restricted:
            return .restricted
        case .authorized:
            if contactsIndex.isLoading && contactsIndex.contacts.isEmpty {
                return .loading
            }
            return .none
        @unknown default:
            return .restricted
        }
    }

    private var contactsAffordanceVisible: Bool {
        contactsAffordanceState != .none
    }

    private static func looksLikeNameQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= AddressText.maxNameLength else { return false }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("@") else { return false }
        guard AddressInput.classify(trimmed) != .url else { return false }
        return trimmed.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    private func enableContactsSearchFromPicker() {
        if let err = addressStore.setContactsSearchEnabled(true) {
            model.notice = err
            return
        }
        pendingContactsPickerQuery = model.address
        contactsIndex.requestAccessAndLoadIfNeeded()
        addressFocused = true
    }

    private func openContactsPrivacySettings() {
        pendingContactsPickerQuery = model.address
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Contacts") {
            NSWorkspace.shared.open(url)
        }
    }

    private func restorePendingContactsPickerIfNeeded() {
        guard isPaneActive,
              let pending = pendingContactsPickerQuery,
              !pending.isEmpty,
              pending == model.address else { return }
        guard addressStore.contactsSearchEnabled, contactsIndex.isAuthorized else { return }
        pendingContactsPickerQuery = nil
        if pickerSuppressedText == model.address {
            pickerSuppressedText = nil
        }
        if !addressFocused {
            restoringContactsPickerFocus = true
            addressFocused = true
        }
    }

    private var addressPickerEligible: Bool {
        guard fieldFocused || pickerHovering else { return false }
        guard !TorrentMagnet.looksLikeMagnetInput(model.address) else { return false }
        return model.address != pickerSuppressedText && pickerQuery != nil && slashChoices.isEmpty
    }
    private var addressPickerVisible: Bool {
        return addressPickerEligible && (!localTargets.isEmpty || !searchRecommendations.isEmpty || contactsAffordanceVisible)
    }

    /// Rows of the `/` command list for the current field text (empty when the text is not a `/` prefix).
    private var slashChoices: [SlashChoice] {
        AddressCommandResolver.slashChoices(model.address, store: addressStore)
    }

    private var slashListVisible: Bool {
        guard fieldFocused || pickerHovering else { return false }
        return model.address != pickerSuppressedText && !slashChoices.isEmpty
    }

    /// Writes the chosen name and a space into the field and keeps typing there; nothing is opened yet.
    private func chooseSlash(_ index: Int) {
        let choices = slashChoices
        guard choices.indices.contains(index) else { return }
        pickerHovering = false
        pickerSelection = 0
        model.address = choices[index].insertion
        pickerSuppressedText = model.address
        addressFocused = true
    }

    private func submitAddressField() {
        if addressPickerVisible {
            let locals = localTargets
            if pickerSelectionText == model.address {
                if pickerSelection < locals.count {
                    chooseLocalTarget(locals[pickerSelection])
                } else {
                    chooseSearch(pickerSelection - locals.count)
                }
                return
            }
            if !locals.isEmpty, isDefaultSearchSelection {
                chooseLocalTarget(locals[0])
                return
            }
        }
        runAddressCommand()
    }

    /// Enter / 열기: a web address opens as before; a known name, `이름 검색어` or a route command is carried out;
    /// ordinary search words go to the highlighted 추천 검색 site; empty input does nothing.
    private func runAddressCommand() {
        let rawInput = model.address.trimmingCharacters(in: .whitespacesAndNewlines)
        if TorrentMagnet.looksLikeMagnetInput(rawInput) {
            handleMagnetAddressInput(rawInput)
            return
        }
        let aliases = ["플래너", "플레너", "플래너에게", "플레너에게"]
        var matchedAlias: String? = nil
        var remainder = ""

        for alias in aliases {
            if rawInput == alias {
                matchedAlias = alias
                remainder = ""
                break
            } else if rawInput.hasPrefix(alias + ":") {
                matchedAlias = alias
                remainder = String(rawInput.dropFirst(alias.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            } else if rawInput.hasPrefix(alias + " ") {
                matchedAlias = alias
                remainder = String(rawInput.dropFirst(alias.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        if let _ = matchedAlias {
            finishAddressEntry()
            model.address = model.currentURL?.absoluteString ?? ""

            appModel.selectedTab = .saw
            let workspace = appModel.sawWorkspace
            workspace.ensureUsableContext()

            guard let projectID = workspace.selectedProjectID else { return }
            let session = workspace.session(for: projectID)

            if remainder.isEmpty {
                session.showingPlannerSurface = true
                return
            }

            if session.runStatus == "running" {
                session.sendUserMessage(remainder)
            } else if session.runStatus == "queued" && (session.project?.goal.isEmpty ?? true) {
                session.startRun(goal: remainder)
            } else {
                let lines = remainder.components(separatedBy: "\n")
                let firstLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "새 프로젝트"
                let title = String(firstLine.prefix(40))
                let newProject = workspace.createProject(title: title, goal: remainder)
                workspace.selectProject(newProject.id)
                let newSession = workspace.session(for: newProject.id)
                newSession.startRun(goal: remainder)
            }
            return
        }

        if !slashChoices.isEmpty {   // a `/` list is showing: Enter picks a row, it is never a search for "/…"
            chooseSlash(pickerSelection)
            return
        }
        switch addressCommand {
        case .empty:
            break
        case .open(let text):
            if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
            model.open(text)
        case .openURL(let url):
            if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
            finishAddressEntry()
            model.open(url.absoluteString)
        case .openAI:
            if let ps = plannerSession {
                finishAddressEntry()
                model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
                ps.showingPlannerSurface = true
                return
            }
            finishAddressEntry()
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            appModel.temporaryShowHanaPanel = false
            if appModel.aiServices.enabledServices.isEmpty {
                appModel.selectedTab = .ai
                model.notice = "상단 비서 메뉴 > 설정에서 사용할 AI를 켜 주세요."
            } else {
                appModel.setAIPanelOpen(true)
            }
        case .openApp(let shortcut):
            finishAddressEntry()
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            launchAppShortcut(shortcut)
        case .openFolder(let folder):
            finishAddressEntry()
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            openFolderShortcut(folder)
        case .hana(let question, let fresh):
            if let ps = plannerSession {
                ps.composerDraft = question
                ps.showingPlannerSurface = true
                finishAddressEntry()
                return
            }
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            finishAddressEntry()
            guard HanstreePlaygroundStore.shared.isConnected else {
                model.notice = "앱 설정의 ‘놀이터’에서 먼저 로그인해 주세요."
                HTDHostExport.shared.openPlaygroundSettings()
                return
            }
            appModel.temporaryShowHanaPanel = true
            if appModel.aiServices.selectedService.isHana {
                appModel.setAIPanelOpen(true)
                HanaPanelHost.shared.submitAddressCommand(question: question, fresh: fresh)
            } else {
                appModel.setAIPanelOpen(true)
                HanaPanelHost.shared.submitAddressCommand(question: question, fresh: fresh)
                model.notice = "하나 전용 질문이므로 하나 대화창으로 연결했습니다. (현재 기본 AI: \(appModel.aiServices.selectedService.name))"
            }
        case .maxQuestion(let question):
            if let ps = plannerSession {
                ps.composerDraft = question
                ps.showingPlannerSurface = true
                finishAddressEntry()
                return
            }
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            finishAddressEntry()
            guard HanstreePlaygroundStore.shared.isConnected else {
                model.notice = "앱 설정의 ‘놀이터’에서 먼저 로그인해 주세요."
                HTDHostExport.shared.openPlaygroundSettings()
                return
            }
            appModel.temporaryShowHanaPanel = true
            appModel.setAIPanelOpen(true)
            HanaPanelHost.shared.attachAppModel(appModel)
            HanaPanelHost.shared.submitMaxAddressCommand(question: question)
            if !appModel.aiServices.selectedService.isHana {
                model.notice = "맥스 전용 질문이므로 하나 대화창(맥스 모드)으로 연결했습니다. (현재 기본 AI: \(appModel.aiServices.selectedService.name))"
            }
        case .hanaWindow:
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            finishAddressEntry()
            openExternalHanaWindow()
        case .route(let request):
            if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
            finishAddressEntry()
            addressFlow.start(request, owner: model, appModel: appModel)
        case .pickEngine:
            chooseSearch(pickerSelection)
        case .invalid(let message):
            model.notice = message
        }
    }

    private func finishAddressEntry() {
        pendingContactsPickerQuery = nil
        pickerSuppressedText = model.address
        pickerSelectionText = nil
        pickerHovering = false
        addressFocused = false
    }

    private func handleMagnetAddressInput(_ rawInput: String) {
        pickerHovering = false
        switch appModel.startMagnetDownload(rawInput) {
        case .enqueued, .retried, .alreadyActive:
            // 다운로드만 시작한다: 열린 페이지가 없을 때 빈 탭을 만들지 않는다.
            if plannerSession == nil {
                appModel.setTabOverviewPresented(false)
                appModel.setLoungePresented(false)
            }
            finishAddressEntry()
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            model.notice = nil
        case .invalid(let message), .failed(let message):
            model.notice = message
        }
    }

    private func openExternalHanaWindow() {
        var components = URLComponents()
        components.scheme = "x-alfred-playground"
        components.host = "ask"
        components.queryItems = [URLQueryItem(name: "text", value: "")]
        guard let url = components.url else {
            model.notice = "하나 외부 창 주소를 생성할 수 없습니다."
            return
        }
        guard NSWorkspace.shared.urlForApplication(toOpen: url) != nil else {
            model.notice = "하나 전용 창 앱이 설치되어 있지 않거나 연결 프로그램을 찾을 수 없습니다."
            return
        }
        if !NSWorkspace.shared.open(url) {
            model.notice = "하나 전용 창을 열지 못했습니다."
        }
    }

    private func launchAppShortcut(_ shortcut: AppShortcut) {
        let ws = NSWorkspace.shared
        let fileURL = URL(fileURLWithPath: shortcut.appPath)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        let isTerminal = shortcut.bundleIdentifier == "com.apple.Terminal" || (!shortcut.appPath.isEmpty && fileURL.path == "/System/Applications/Utilities/Terminal.app") || (!shortcut.appPath.isEmpty && fileURL.path == "/Applications/Utilities/Terminal.app")

        // Special handling for Terminal: create a dedicated new window via Apple Event do script ""
        if isTerminal {
            launchTerminalShortcut(shortcut)
            return
        }

        func handleLaunchedApp(_ runningApp: NSRunningApplication?) {
            guard let runningApp else { return }
            if !shortcut.steps.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    self.executeShortcutSteps(shortcut.steps, targetApp: runningApp, targetWindowElement: nil)
                }
            }
        }

        // 1. Prefer selected bundle URL if still valid and matches selected bundle ID
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let actualBundleID = Bundle(url: fileURL)?.bundleIdentifier
            if shortcut.bundleIdentifier.isEmpty || actualBundleID == shortcut.bundleIdentifier {
                ws.openApplication(at: fileURL, configuration: config) { app, error in
                    DispatchQueue.main.async {
                        if let error {
                            self.model.notice = "'\(shortcut.alias)' 앱을 실행하지 못했습니다: \(error.localizedDescription)"
                        } else {
                            handleLaunchedApp(app)
                        }
                    }
                }
                return
            }
        }

        // 2. Validated NSWorkspace bundle-id fallback if app moved
        if !shortcut.bundleIdentifier.isEmpty,
           let fallbackURL = ws.urlForApplication(withBundleIdentifier: shortcut.bundleIdentifier) {
            ws.openApplication(at: fallbackURL, configuration: config) { app, error in
                DispatchQueue.main.async {
                    if let error {
                        self.model.notice = "'\(shortcut.alias)' 앱을 실행하지 못했습니다: \(error.localizedDescription)"
                    } else {
                        handleLaunchedApp(app)
                    }
                }
            }
            return
        }

        model.notice = "'\(shortcut.alias)' 앱을 찾을 수 없습니다: \(shortcut.displayName)"
    }

    private func launchTerminalShortcut(_ shortcut: AppShortcut) {
        let ws = NSWorkspace.shared
        let terminalBundleID = "com.apple.Terminal"
        guard let terminalURL = ws.urlForApplication(withBundleIdentifier: terminalBundleID) ?? (FileManager.default.fileExists(atPath: shortcut.appPath) ? URL(fileURLWithPath: shortcut.appPath) : nil) else {
            model.notice = "터미널(Terminal.app)을 찾을 수 없습니다."
            return
        }

        // Get window IDs of Terminal before launching new window
        let preWindowScript = """
        tell application "Terminal"
            set winIDs to id of windows
            return winIDs
        end tell
        """
        var preIDs: [Int] = []
        if let preDesc = NSAppleScript(source: preWindowScript)?.executeAndReturnError(nil) {
            if preDesc.descriptorType == typeAEList {
                for i in 1...preDesc.numberOfItems {
                    if let item = preDesc.atIndex(i) {
                        preIDs.append(Int(item.int32Value))
                    }
                }
            } else if let id = Int(preDesc.stringValue ?? "") {
                preIDs.append(id)
            }
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        ws.openApplication(at: terminalURL, configuration: config) { app, error in
            DispatchQueue.main.async {
                if let error {
                    self.model.notice = "터미널 앱을 실행하지 못했습니다: \(error.localizedDescription)"
                    return
                }
                guard let app = app ?? NSRunningApplication.runningApplications(withBundleIdentifier: terminalBundleID).first else {
                    self.model.notice = "실행 중인 터미널 앱을 찾지 못했습니다."
                    return
                }

                // Create dedicated NEW Terminal window using Apple Event 'do script ""'
                // This ensures we NEVER inject into an existing session/window.
                let scriptSource = """
                tell application "Terminal"
                    activate
                    set newTab to do script ""
                    set targetWin to (first window whose selected tab is newTab)
                    set winId to id of targetWin
                    set tabTTY to tty of newTab
                    return (winId as text) & "," & (tabTTY as text)
                end tell
                """

                guard let appleScript = NSAppleScript(source: scriptSource) else {
                    self.model.notice = "터미널 제어 스크립트를 생성하지 못했습니다."
                    return
                }

                var errorInfo: NSDictionary?
                let descriptor = appleScript.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let msg = errorInfo[NSAppleScript.errorMessage] as? String ?? "알 수 없는 오류"
                    self.model.notice = "터미널 새 창을 열지 못했습니다: \(msg). 시스템 설정 > 개인정보 보호 및 보안 > 자동화 권한을 확인해 주세요."
                    return
                }

                let resultString = descriptor.stringValue ?? ""
                let parts = resultString.split(separator: ",").map(String.init)
                guard parts.count >= 2, let targetWindowID = Int(parts[0]) else {
                    self.model.notice = "터미널 새 창 식별자를 확인하지 못했습니다."
                    return
                }
                let targetTTY = parts[1]

                guard !preIDs.contains(targetWindowID) else {
                    self.model.notice = "기존 터미널 창과 분리된 전용 새 창이 아니어서 실행을 중단했습니다."
                    return
                }

                guard !shortcut.steps.isEmpty else { return }

                // Wait for the new window, tty and shell prompt to be positively identified and ready
                self.waitForTerminalReadyAndInject(steps: shortcut.steps, targetApp: app, targetWindowID: targetWindowID, targetTTY: targetTTY, attemptsLeft: 15)
            }
        }
    }

    private func waitForTerminalReadyAndInject(steps: [ShortcutStep], targetApp: NSRunningApplication, targetWindowID: Int, targetTTY: String, attemptsLeft: Int) {
        guard attemptsLeft > 0 else {
            self.model.notice = "터미널 새 창 준비 대기 시간이 초과되어 명령 입력을 중단했습니다."
            return
        }

        // Positively identify front window, target window ID, selected tab tty and ready prompt before injecting command.
        // Never capture history of unrelated windows; never set index. Ensure not-front state stops.
        let checkScript = """
        tell application "Terminal"
            if not frontmost then return "not_front"
            set w to front window
            if (id of w as integer) is not \(targetWindowID) then return "not_target_window"
            set t to selected tab of w
            if (tty of t as text) is not "\(targetTTY)" then return "not_target_tab"
            if busy of t is true then return "busy"
            set hist to history of t
            if hist is "" then return "not_ready"
            return "ready"
        end tell
        """

        var errorInfo: NSDictionary?
        let desc = NSAppleScript(source: checkScript)?.executeAndReturnError(&errorInfo)
        let status = desc?.stringValue ?? ""

        if status == "ready" {
            // Positively identified ready prompt in dedicated new window!
            // Now obtain the focused AXUIElement window and execute steps
            let appElement = AXUIElementCreateApplication(targetApp.processIdentifier)
            var focusedWindowValue: AnyObject?
            let windowResult = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowValue)
            var targetAXWindow: AXUIElement? = nil
            if windowResult == .success, let focusedWindowValue, CFGetTypeID(focusedWindowValue) == AXUIElementGetTypeID() {
                targetAXWindow = (focusedWindowValue as! AXUIElement)
            }
            self.executeShortcutSteps(steps, targetApp: targetApp, targetWindowElement: targetAXWindow)
        } else if status == "not_front" || status == "not_target_window" || status == "not_target_tab" {
            // Front state lost or switched; do not switch back, stop execution safely
            self.model.notice = "터미널 대상 창의 활성 상태가 변경되어 단축키 입력을 안전하게 중단했습니다."
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.waitForTerminalReadyAndInject(steps: steps, targetApp: targetApp, targetWindowID: targetWindowID, targetTTY: targetTTY, attemptsLeft: attemptsLeft - 1)
            }
        }
    }

    private func executeShortcutSteps(_ steps: [ShortcutStep], targetApp: NSRunningApplication, targetWindowElement: AXUIElement?) {
        let pid = targetApp.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)

        // Ensure AX trust / Accessibility permission
        guard AXIsProcessTrusted() else {
            self.model.notice = "손쉬운 사용 권한이 필요합니다. 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용에서 한툴을 허용해 주세요."
            return
        }

        // Ensure target app is active and has focus
        guard targetApp.isActive else {
            self.model.notice = "실행 대상 앱이 활성 상태가 아니어서 단축키 입력을 중단했습니다."
            return
        }

        // Capture initial focused window if not provided
        var initialWindow: AXUIElement? = targetWindowElement
        if initialWindow == nil {
            var val: AnyObject?
            if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &val) == .success,
               let val, CFGetTypeID(val) == AXUIElementGetTypeID() {
                initialWindow = (val as! AXUIElement)
            }
        }

        func verifyFocusedWindow() -> Bool {
            guard targetApp.isActive else { return false }
            guard let initialWindow else { return true }
            var currentVal: AnyObject?
            guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &currentVal) == .success,
                  let currentVal, CFGetTypeID(currentVal) == AXUIElementGetTypeID() else {
                return false
            }
            return CFEqual(initialWindow, (currentVal as! AXUIElement))
        }

        func postEvent(_ event: CGEvent) -> Bool {
            event.postToPid(pid)
            return true
        }

        func sendKey(keyCode: CGKeyCode, flags: CGEventFlags = []) -> Bool {
            let src = CGEventSource(stateID: .hidSystemState)
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
                return false
            }
            down.flags = flags
            up.flags = flags
            return postEvent(down) && postEvent(up)
        }

        func sendStringChunks(_ str: String) -> Bool {
            // Strictly without control characters (\r, \n, \u{1B} ESC, etc.)
            let filteredScalars = str.unicodeScalars.filter { scalar in
                if scalar == "\r" || scalar == "\n" || scalar.value == 0x1B { return false }
                if CharacterSet.controlCharacters.contains(scalar) { return false }
                return true
            }
            let clean = String(String.UnicodeScalarView(filteredScalars))
            guard !clean.isEmpty else { return true }

            let src = CGEventSource(stateID: .hidSystemState)
            let chunkSize = 16
            let utf16Array = Array(clean.utf16)
            var offset = 0

            while offset < utf16Array.count {
                guard verifyFocusedWindow() else { return false }
                var chunkCount = min(chunkSize, utf16Array.count - offset)
                // Ensure surrogate pairs are not sliced across chunks
                if offset + chunkCount < utf16Array.count {
                    let lastUnit = utf16Array[offset + chunkCount - 1]
                    if (0xD800...0xDBFF).contains(lastUnit) {
                        chunkCount -= 1
                    }
                }
                guard chunkCount > 0 else { break }
                var buffer = Array(utf16Array[offset..<(offset + chunkCount)])
                guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                    return false
                }
                down.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: &buffer)
                up.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: &buffer)
                guard postEvent(down) && postEvent(up) else { return false }
                offset += chunkCount
            }
            return true
        }

        func executeStep(at index: Int) {
            guard index < steps.count else { return }

            guard verifyFocusedWindow() else {
                self.model.notice = "단축키 단계 진행 중 대상 앱의 창 포커스가 변경되어 실행을 중단했습니다."
                return
            }

            let step = steps[index]
            var stepSuccess = true
            switch step.kind {
            case .text:
                stepSuccess = sendStringChunks(step.text)
            case .tab:
                stepSuccess = sendKey(keyCode: 48) // Tab key
            case .return:
                stepSuccess = sendKey(keyCode: 36) // Return key
            }

            guard stepSuccess else {
                self.model.notice = "단축키 단계 입력 중 오류가 발생하여 실행을 중단했습니다."
                return
            }

            if index + 1 < steps.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    executeStep(at: index + 1)
                }
            }
        }

        executeStep(at: 0)
    }

    /// Enter / 열기 on search words: the highlighted row, or the first one when the row number is out of date.
    /// With every 추천 검색 off the words are not sent anywhere.
    private func chooseSearch(_ index: Int) {
        let services = searchRecommendations
        guard !services.isEmpty else {
            model.notice = "켜 둔 추천 검색이 없습니다. '브라우저 및 주소창 설정'에서 '추천 검색'을 켜 주세요."
            return
        }
        openSearch(serviceID: services[services.indices.contains(index) ? index : 0].id)
    }

    private func openSearch(serviceID: String) {
        guard let query = pickerQuery,
              let service = searchRecommendations.first(where: { $0.id == serviceID }),
              let url = AddressTemplate.url(service.searchTemplate, query: query) else { return }
        if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
        finishAddressEntry()
        model.open(url.absoluteString)
    }

    /// Arrow / Return / Esc for the picker. Runs before the field editor. Keys that belong to an IME composition
    /// (marked text) go to the IME; only ↑ ↓ also move the selection once a Hangul composition has committed.
    /// Replaces any earlier monitor, so the closure always reads the current tab's `model`.
    private func installPickerKeyMonitor() {
        removePickerKeyMonitor()
        pickerKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard isPaneActive else { return event }
            guard fieldFocused, [126,125,36,76,53].contains(event.keyCode) else { return event }
            guard slashListVisible || addressPickerVisible else { return event }
            let keyWindow = NSApp.keyWindow
            if let eventWindow = event.window, let keyWindow, eventWindow !== keyWindow { return event }
            guard let editor = keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            // Another window's or field's editor stays out when FocusState is left over. Marked text is not in
            // model.address yet, so during a composition the editor is matched by the address field's position.
            guard editor.hasMarkedText() ? addressFieldAnchor.isEditing(editor)
                                         : editor.string == model.address else { return event }
            if editor.hasMarkedText() {
                let marked = editor.markedRange()
                guard event.keyCode == 125 || event.keyCode == 126,
                      (editor.string as NSString).substring(with: marked)
                          .range(of: "\\p{Hangul}", options: .regularExpression) != nil else { return event }
                DispatchQueue.main.async {
                    // Still marked: the IME used the arrow itself (e.g. Hanja candidates).
                    let end = NSMaxRange(marked)
                    guard !editor.hasMarkedText(), editor.string == model.address,
                          end <= (editor.string as NSString).length,
                          slashListVisible || addressPickerVisible else { return }
                    editor.setSelectedRange(NSRange(location: end, length: 0))   // ↑ must not leave the caret at the start
                    movePickerSelection(down: event.keyCode == 125)
                }
                return event
            }
            let slash = slashListVisible
            switch event.keyCode {
            case 126: movePickerSelection(down: false); return nil
            case 125: movePickerSelection(down: true); return nil
            case 36, 76:
                if slash {
                    chooseSlash(pickerSelection)
                } else if addressPickerVisible {
                    submitAddressField()
                } else if case .pickEngine = addressCommand {
                    chooseSearch(pickerSelection)
                } else {
                    submitAddressField()
                }
                return nil
            case 53:
                pendingContactsPickerQuery = nil
                pickerSuppressedText = model.address
                pickerSelectionText = nil
                return nil
            default: return event
            }
        }
    }

    private func movePickerSelection(down: Bool) {
        let count = slashListVisible ? slashChoices.count : (localTargets.count + searchRecommendations.count)
        guard count > 0 else { return }
        if !slashListVisible, localTargets.isEmpty, !isDefaultSearchSelection, pickerSelectionText != model.address {
            pickerSelectionText = model.address
            pickerSelection = down ? 0 : count - 1
            return
        }
        let current = (0..<count).contains(pickerSelection) ? pickerSelection : 0
        pickerSelectionText = model.address
        pickerSelection = (current + (down ? 1 : count - 1)) % count
    }

    private func openFolderShortcut(_ folder: FolderShortcut) {
        let url = URL(fileURLWithPath: folder.folderPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            model.notice = "폴더를 찾을 수 없습니다: \(folder.folderPath)"
            return
        }
        let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
        guard !isPackage else {
            model.notice = "폴더가 아닌 패키지입니다: \(folder.folderPath)"
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func chooseLocalTarget(_ target: AddressLocalTarget) {
        if case .contactHeader = target {
            // Keep picker open and address field focused; selection of person alone must not initiate a call.
            addressFocused = true
            return
        }
        if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
        finishAddressEntry()
        switch target {
        case .bookmark(_, _, let url):
            model.open(url)
        case .service(_, _, let homeURL):
            model.open(homeURL)
        case .appShortcut(let shortcut):
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            launchAppShortcut(shortcut)
        case .folderShortcut(let folder):
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            openFolderShortcut(folder)
        case .installedApp(let app):
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            let url = URL(fileURLWithPath: app.path)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
                if let error {
                    DispatchQueue.main.async {
                        self.model.notice = "'\(app.displayName)' 앱을 실행하지 못했습니다: \(error.localizedDescription)"
                    }
                }
            }
        case .contactHeader:
            // Selection of person alone must not initiate a call.
            break
        case .contactCall(_, _, _, _, let sanitized):
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            if let url = LocalContactsIndex.telURL(for: sanitized) {
                NSWorkspace.shared.open(url)
            }
        case .contactMessage(_, _, _, _, let sanitized):
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            if let url = LocalContactsIndex.smsURL(for: sanitized) {
                NSWorkspace.shared.open(url)
            }
        case .contactCard(_, let contactId, let name):
            model.address = model.isShowingHome ? "" : (model.currentURL?.absoluteString ?? "")
            if let url = LocalContactsIndex.contactCardURL(for: contactId) {
                if !NSWorkspace.shared.open(url) {
                    model.notice = "'\(name)' 연락처 카드를 열지 못했습니다."
                }
            } else {
                model.notice = "'\(name)' 연락처 카드 주소를 만들지 못했습니다."
            }
        }
    }

    /// Focus the address field once, after the view is attached. A request for a newly created tab applies even when
    /// a custom start page loads; a revisit applies only to an empty built-in home. The deferred focus is dropped if
    /// the tab changed, a newer navigation began (logical attempt differs), the field was focused, or another text
    /// editor owns the keyboard. While the app/window is not active the request stays pending and is retried when
    /// the app or window becomes active/key (no polling); metadata or URL changes never create a request.
    private func consumeAddressFocusRequest() {
        guard isPaneActive else { return }
        guard let request = appModel.addressFocusRequest, request.tabID == model.tabID else { return }
        guard NSApp.isActive, NSApp.keyWindow != nil else { return }
        // A retained window can keep FocusState true after its native editor lost focus.
        // Only an explicit browser-open request resets it before the existing deferred focus.
        if request.isExplicit { addressFocused = false }
        DispatchQueue.main.async {
            guard isPaneActive else { return }
            guard NSApp.isActive, let window = NSApp.keyWindow else { return }
            guard appModel.addressFocusRequest == request else { return }
            appModel.clearAddressFocusRequest()
            let canFocus = request.isExplicit || request.isNewTab || (model.isShowingHome && model.address.isEmpty)
            let textPass = request.isExplicit || !(window.firstResponder is NSTextView)
            guard isPaneActive, model.tabID == request.tabID,
                  request.attemptId == nil || request.attemptId == model.logicalAttemptId,
                  canFocus, !addressFocused, textPass else { return }
            addressFocused = true
        }
    }

    private func removePickerKeyMonitor() {
        if let m = pickerKeyMonitor { NSEvent.removeMonitor(m) }
        pickerKeyMonitor = nil
    }

    /// Per-site "HTTPS 연결 도움" for the page this tab shows. Clicking sets an explicit on/off for this exact host
    /// (opposite of what the page uses now); the menu can also clear the choice (back to the global default).
    private struct SiteRouteState {
        let host: String?
        let routable: Bool
        let choice: SiteRouteChoice?
        let pageRoute: BrowsingRoute
        let effective: BrowsingRoute
        let waiting: Bool
        let inherited: Bool
        let currentHTTPURL: URL?
    }

    private var siteRouteState: SiteRouteState {
        let host = model.routeSubjectHost
        let routable = host.map { SiteRouteRules.isRoutable(host: $0) } ?? false
        let choice = siteRoutes.choice(forHost: host)
        let pageRoute = model.viewRoute
        let effective = choice?.route ?? pageRoute
        let waiting = choice != nil && choice?.route != pageRoute
        let inherited = choice == nil && pageRoute != appModel.defaultRoute
        let currentHTTPURL: URL? = {
            guard let currentURL = model.currentURL, !model.isShowingHome,
                  let scheme = currentURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            return currentURL
        }()
        return SiteRouteState(host: host, routable: routable, choice: choice, pageRoute: pageRoute, effective: effective,
                              waiting: waiting, inherited: inherited, currentHTTPURL: currentHTTPURL)
    }

    /// 설정이 아직 적용되지 않았거나 연결 도움이 실패한 때에는 고정하지 않아도 주소줄에 보인다.
    private var siteRouteNeedsAttention: Bool {
        let state = siteRouteState
        return state.waiting || (state.pageRoute == .assist && !connection.enabled && browsingConnection.isFailed)
    }

    /// 네이티브 메뉴 항목은 처음 만든 글자를 유지하므로, 보이는 값이 바뀌면 메뉴를 다시 만든다.
    private var siteRouteKey: String {
        let state = siteRouteState
        return "\(state.host ?? "-")|\(state.choice?.rawValue ?? "-")|\(state.pageRoute.rawValue)|\(appModel.defaultRoute.rawValue)|\(connection.enabled)|\(browsingConnection.isFailed)|\(extensions.siteAutoOptOutRevision)|\(state.currentHTTPURL?.absoluteString ?? "-")"
    }

    @ViewBuilder
    private var siteRouteItems: some View {
        let state = siteRouteState
        let host = state.host, routable = state.routable, choice = state.choice, pageRoute = state.pageRoute
        let waiting = state.waiting, inherited = state.inherited, currentHTTPURL = state.currentHTTPURL
        if let host {
            Text("사이트: \(host)")
            Text(choice == nil ? "저장된 설정 없음 (기본값: 연결 도움 \(appModel.defaultRoute == .assist ? "켜짐" : "꺼짐"))"
                 : "저장된 설정: 연결 도움 \(choice == .on ? "켜짐" : "꺼짐")")
            Text("이 탭의 연결: \(pageRoute.label)\(inherited ? " (열어 준 페이지에서 이어받음, 저장되지 않음)" : "")\(waiting ? " — 설정은 다음 이동부터 적용" : "")")
            Divider()
        }
        Button(choice == .on ? "✓ 이 사이트는 연결 도움 켜기" : "이 사이트는 연결 도움 켜기") { model.setSiteRoute(.on) }
            .disabled(!routable)
        Button(choice == .off ? "✓ 이 사이트는 연결 도움 끄기" : "이 사이트는 연결 도움 끄기") { model.setSiteRoute(.off) }
            .disabled(!routable)
        Button("설정 지우기 (기본값 따르기)") { model.setSiteRoute(nil) }
            .disabled(!routable || choice == nil)
        if pageRoute == .assist, !connection.enabled, browsingConnection.isFailed {
            Divider()
            Button("이 사이트용 연결 도움 다시 시작") { appModel.restartBrowsingAssist() }
        }
        if let currentURL = currentHTTPURL {
            Divider()
            let siteOptedOut = extensions.isSiteAutoTranslateOptedOut(for: currentURL)
            Button(siteOptedOut ? "이 사이트 자동 번역 켜기" : "이 사이트 자동 번역 끄기") {
                extensions.toggleSiteAutoTranslateOptOut(for: currentURL, tabModel: model)
            }
        }
    }

    private var siteRouteControl: some View {
        let state = siteRouteState
        let host = state.host, routable = state.routable, effective = state.effective
        let waiting = state.waiting, currentHTTPURL = state.currentHTTPURL
        return Menu {
            siteRouteItems
        } label: {
            Image(systemName: effective == .assist ? "network.badge.shield.half.filled" : "network")
                .foregroundColor(waiting ? palette.warnColor : (effective == .assist ? palette.successColor : palette.textColor))
                .frame(width: 22, height: 22)
        } primaryAction: {
            guard routable else { return }
            model.setSiteRoute(effective == .assist ? .off : .on)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled((host == nil || !routable) && currentHTTPURL == nil)
        .help(host == nil ? "열린 페이지가 없습니다."
              : !routable ? "IP 주소, localhost, 내부망 주소에는 사이트별 연결 설정을 쓸 수 없습니다."
              : "이 사이트(\(host ?? ""))만 HTTPS 연결 도움을 \(effective == .assist ? "끄려면" : "켜려면") 누르세요. 현재: \(effective == .assist ? "켜짐" : "꺼짐")")
        .accessibilityLabel("이 사이트\(host.map { "(\($0))" } ?? "")의 HTTPS 연결 도움: \(effective == .assist ? "켜짐" : "꺼짐")")
        .menuIndicator(.hidden)
        .id(siteRouteKey)
    }

    /// 지금 보던 공개 웹페이지(라운지에서 사용자가 추천·붙이기를 누를 때만 쓴다).
    private var loungeCurrentPage: LoungeLink? {
        guard !model.isShowingHome, let url = model.currentURL?.absoluteString,
              LoungeLinkPolicy.publicURL(url) != nil else { return nil }
        return LoungeLink(title: LoungeLinkPolicy.cleanTitle(model.pageTitle, fallback: model.currentURL?.host ?? "웹 페이지"), url: url)
    }

    private var primaryActionGroup: some View {
        HStack(spacing: 6) {
            if pinCapture {
                Menu {
                    Button {
                        BrowserScreenshotManager.shared.captureVisibleArea(appModel: appModel, model: model)
                    } label: {
                        Label("영역 캡처", systemImage: "camera")
                    }
                    .disabled(model.isShowingHome || model.webView == nil || screenshotManager.isCapturing)

                    Button {
                        BrowserScreenshotManager.shared.captureFullPage(appModel: appModel, model: model)
                    } label: {
                        Label("전체 페이지 스크롤 캡처", systemImage: "doc.viewfinder")
                    }
                    .disabled(model.isShowingHome || model.webView == nil || screenshotManager.isCapturing)

                    if plannerSession == nil && appModel.lounge != nil {
                        Divider()
                        Button {
                            BrowserScreenshotManager.shared.pinLiveWidget(appModel: appModel, model: model)
                        } label: {
                            Label("라이브위젯", systemImage: "pin")
                        }
                        .disabled(model.isShowingHome || model.webView == nil || screenshotManager.isCapturing
                                    || appModel.isLoungePresented || appModel.isTabOverviewPresented)
                    }
                } label: {
                    Image(nsImage: ToolbarArtwork.image(for: .camera, height: 18, tint: NSColor(palette.textColor)))
                        .frame(width: 24, height: 22, alignment: .center)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(model.isShowingHome || model.webView == nil)
                .help("화면 캡처")
                .accessibilityLabel("화면 캡처")
            }

            if pinMobile || appModel.mobileMode(for: model.tabID) != nil {
                mobileModeMenu
            }

            if pinInteractionUnlock {
                interactionUnlockMenu
            }

            ExtensionActionButton(manager: extensions)
                .fixedSize()
                .foregroundStyle(palette.textColor)

            videoDownloadButton

            browserMenuButton
        }
        // 버튼 묶음 어디에 링크를 끌어다 놓아도 바로 등록한다.
        .urlDropTarget(appModel: appModel)
    }

    private var videoDownloadButton: some View {
        let count = model.isShowingHome ? 0 : model.primaryCandidates.filter(\.supported).count
        let hasVideos = count > 0
        let skyTint = NSColor(BrowserBlue.ink(palette))
        return Button {
            appModel.isMediaCandidatePresented.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(nsImage: ToolbarArtwork.image(
                    for: .download(hasVideo: hasVideos),
                    height: 18,
                    tint: hasVideos ? nil : .secondaryLabelColor
                ))
                if hasVideos {
                    Text("영상 \(count)개")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(BrowserBlue.ink(palette))
                        .lineLimit(1)
                }
                Image(nsImage: ToolbarArtwork.image(
                    for: .chevron,
                    height: 6,
                    tint: hasVideos ? skyTint : .secondaryLabelColor
                ))
            }
            .padding(.horizontal, hasVideos ? 8 : 4)
            .frame(height: 26, alignment: .center)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(hasVideos ? Color.cyan.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(hasVideos ? Color.cyan.opacity(0.55) : Color.clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(hasVideos
            ? "영상 \(count)개 감지됨. 영상 받기 목록을 열거나 현재 주소를 다운로더로 보냅니다."
            : "감지된 영상 없음. 영상 받기 목록을 열거나 현재 주소를 다운로더로 보냅니다.")
        .accessibilityLabel(hasVideos
            ? "영상 \(count)개 감지됨, 영상 받기 열기"
            : "감지된 영상 없음, 영상 받기 열기")
        .accessibilityHint("누르면 이 페이지의 영상 받기 목록을 엽니다")
        // 화면에 보이는 이 창의 페이지만 다룬다(작업창 탭·즐겨찾기 홈 뒤의 다른 탭 주소를 보내지 않는다).
        .popover(isPresented: Binding(
            get: { isPaneActive && appModel.isMediaCandidatePresented },
            set: { if isPaneActive { appModel.isMediaCandidatePresented = $0 } }
        ), arrowEdge: .bottom) {
            MediaCandidatePanel(appModel: appModel, model: model) {
                appModel.isMediaCandidatePresented = false
            }
            .byungkiThemed(palette)
            .id(model.tabID)
        }
    }

    private enum BrowserMenuPage: Equatable {
        case grid, bookmarks, mobile, refresh, interactionUnlock, addressBar, settings

        var title: String {
            switch self {
            case .grid: return ""
            case .bookmarks: return "즐겨찾기"
            case .mobile: return "모바일 보기"
            case .refresh: return "자동 새로고침"
            case .interactionUnlock: return "우클릭 해제"
            case .addressBar: return "주소줄 설정"
            case .settings: return "브라우저 설정"
            }
        }
    }

    private var browserMenuButton: some View {
        Button {
            menuPage = .grid
            showingBrowserMenu.toggle()
        } label: {
            Image(nsImage: ToolbarArtwork.image(for: .gear, height: 18, tint: NSColor(palette.textColor)))
                .frame(width: 26, height: 26, alignment: .center)
                .background(RoundedRectangle(cornerRadius: 7)
                    .fill(showingBrowserMenu ? palette.surface2Color : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("메뉴 — 즐겨찾기, 앱, 주소줄, 브라우저 설정")
        .accessibilityLabel("브라우저 메뉴")
        .popover(isPresented: $showingBrowserMenu, arrowEdge: .bottom) {
            browserMenuContent
                .byungkiThemed(palette)
        }
        .onChange(of: model.tabID) { _, _ in showingBrowserMenu = false }
    }

    private var browserMenuContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if menuPage == .grid {
                browserMenuGrid
            } else {
                Button {
                    menuPage = .grid
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                        Text(menuPage.title).font(.system(size: 14, weight: .bold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(menuPage.title), 메뉴로 돌아가기")
                Divider()
                switch menuPage {
                case .bookmarks: bookmarksMenuPage
                case .mobile:
                    VStack(alignment: .leading, spacing: 2) { mobileModeItems }
                        .buttonStyle(BrowserMenuRowStyle())
                case .refresh:
                    PageRefreshPopoverView(coordinator: PageRefreshCoordinator.coordinator(for: model)) {
                        menuPage = .grid
                    }
                    .frame(maxWidth: .infinity)
                case .interactionUnlock:
                    VStack(alignment: .leading, spacing: 2) { interactionUnlockPopoverItems }
                        .buttonStyle(BrowserMenuRowStyle())
                case .addressBar:
                    VStack(alignment: .leading, spacing: 8) { toolbarPinItems }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .padding(.horizontal, 8)
                case .settings: settingsMenuPage
                case .grid: EmptyView()
                }
            }
        }
        .padding(14)
        .frame(width: menuPage == .grid ? 344 : 452)
        .background(palette.cardColor)
        .foregroundColor(palette.textColor)
    }

    /// 팝오버를 닫은 뒤 시트나 다른 화면을 연다.
    private func closeMenu(then action: @escaping () -> Void) {
        showingBrowserMenu = false
        DispatchQueue.main.async(execute: action)
    }

    @ViewBuilder
    private var browserMenuGrid: some View {
        let siteURL = interactionUnlockSiteURL
        let canInstall = !model.isShowingHome && ["http", "https"].contains(siteURL?.scheme?.lowercased() ?? "")
        let refresh = PageRefreshCoordinator.coordinator(for: model)
        let interval = refresh.isTimerActive ? refresh.displayInterval.map { Int($0.rounded()) } : nil
        let mobile = appModel.mobileMode(for: model.tabID)
        let unlockMode = interactionUnlock.effectiveMode(for: siteURL)
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                BrowserMenuTile(title: "즐겨찾기", symbol: isCurrentURLBookmarked ? "star.fill" : "star",
                                iconColor: .yellow, isPinned: pinBookmark,
                                onTogglePin: { pinBookmark.toggle() }) {
                    menuPage = .bookmarks
                }
                BrowserMenuTile(title: "앱으로 설치", symbol: "plus.app", isEnabled: canInstall) {
                    closeMenu {
                        guard let webView = model.webView, let url = webView.url else { return }
                        Task { @MainActor in await WebAppInstaller.present(webView: webView, url: url) }
                    }
                }
                BrowserMenuTile(title: "설치한 앱", symbol: "square.grid.2x2") {
                    closeMenu { showingInstalledApps = true }
                }
            }
            HStack(spacing: 8) {
                BrowserMenuTile(title: "모바일 보기", symbol: mobile?.profile.systemImageName ?? "iphone",
                                subtitle: mobile?.profile.displayName, isOn: mobile != nil, isPinned: pinMobile,
                                onTogglePin: { pinMobile.toggle() }) {
                    menuPage = .mobile
                }
                BrowserMenuTile(title: "자동 새로고침", symbol: "clock.arrow.2.circlepath",
                                subtitle: interval.map { Self.refreshLabel($0) },
                                iconColor: BrowserBlue.ink(palette), isOn: interval != nil,
                                isEnabled: !model.isShowingHome && model.webView != nil) {
                    menuPage = .refresh
                }
                BrowserMenuTile(title: "우클릭 해제", symbol: unlockMode.symbolName,
                                subtitle: unlockMode.shortLabel,
                                iconColor: BrowserBlue.ink(palette), isOn: unlockMode != .off,
                                isPinned: pinInteractionUnlock,
                                onTogglePin: { pinInteractionUnlock.toggle() }) {
                    menuPage = .interactionUnlock
                }
            }
            HStack(spacing: 8) {
                BrowserMenuTile(title: "단축 주소", symbol: "link", subtitle: shortLinkFeedback?.label,
                                iconColor: BrowserBlue.ink(palette), isPinned: pinShortLink,
                                isEnabled: !isShorteningLink && shortLinkCandidateURL != nil,
                                onTogglePin: { pinShortLink.toggle() }) {
                    copyShortLink()
                }
                BrowserMenuTile(title: "주소줄 설정", symbol: "pin") { menuPage = .addressBar }
                BrowserMenuTile(title: "브라우저 설정", symbol: "gearshape") { menuPage = .settings }
            }
            Divider()
            Label("우클릭으로 주소줄에 고정", systemImage: "pin")
                .font(.system(size: 11))
                .foregroundColor(palette.mutedColor)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func refreshLabel(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)초마다" }
        return seconds % 60 == 0 ? "\(seconds / 60)분마다" : "\(seconds / 60)분 \(seconds % 60)초마다"
    }

    @ViewBuilder
    private var bookmarksMenuPage: some View {
        let count = preferences.bookmarks.count
        let groups = preferences.categories.map { ($0.name, Optional($0.id)) } + [("미분류", nil)]
        VStack(alignment: .leading, spacing: 2) {
            Button {
                closeMenu {
                    if plannerSession == nil, appModel.supportsFavoritesHome { appModel.selectFavoritesHome() }
                    else { model.showBuiltInHome() }
                }
            } label: {
                Label("시작 화면 열기", systemImage: "house")
            }
            Button(action: toggleBookmark) {
                Label(isCurrentURLBookmarked ? "즐겨찾기 해제" : "현재 페이지 즐겨찾기 추가",
                      systemImage: isCurrentURLBookmarked ? "star.fill" : "star")
            }
            .disabled(model.isShowingHome || model.currentURL == nil)
            if plannerSession == nil && appModel.lounge != nil {
                Button {
                    closeMenu {
                        if let page = loungeCurrentPage { appModel.lounge?.recommend(title: page.title, url: page.url) }
                    }
                } label: {
                    Label("현재 페이지를 라운지에 추천", systemImage: "newspaper")
                }
                .disabled(loungeCurrentPage == nil)
            }
        }
        .buttonStyle(BrowserMenuRowStyle())
        Divider()
        if count == 0 {
            Text("저장된 즐겨찾기 없음").font(.system(size: 12)).foregroundColor(palette.mutedColor)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(groups, id: \.0) { name, id in
                        let items = preferences.bookmarks.filter { $0.categoryID == id }
                        if !items.isEmpty {
                            Text(name)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(palette.mutedColor)
                                .padding(.top, 4)
                            ForEach(items) { item in
                                Button(item.title) {
                                    closeMenu {
                                        if plannerSession == nil { appModel.dismissPageOverlays(for: model) }
                                        model.open(item.url)
                                    }
                                }
                            }
                        }
                    }
                }
                .buttonStyle(BrowserMenuRowStyle())
            }
            .frame(height: min(300, CGFloat(count) * 32 + 80))
        }
    }

    @ViewBuilder
    private var settingsMenuPage: some View {
        let siteURL = model.webView?.url ?? model.currentURL
        let isPersistentStore = model.webView?.configuration.websiteDataStore.isPersistent == true
        VStack(alignment: .leading, spacing: 2) {
            Button { closeMenu { showingAdManagement = true } } label: {
                Label("광고 차단 관리", systemImage: "shield.lefthalf.filled")
            }
            Button { closeMenu { showingPopupSettings = true } } label: {
                Label("팝업·리디렉션 관리", systemImage: "rectangle.on.rectangle.slash")
            }
            settingsSubmenu("연결 도움", symbol: "network") {
                siteRouteItems
                Divider()
                Toggle(isOn: Binding(
                    get: { appModel.preferences.autoRetryTLS },
                    set: { appModel.setBrowserAutoRetryTLS($0) }
                )) {
                    Text("HTTPS 첫 연결 자동 재시도")
                }
                Text("나눠 보내기 연결에만 적용 · 사이트별 연결 선택은 그대로")
            }
            .help("HTTPS 첫 연결 자동 재시도는 기본으로 켜져 있습니다. 연결 도움 안에서만 동작하며, 요청·로그인 정보는 다시 보내지 않습니다.")
            settingsSubmenu("번역 설정", symbol: "character.bubble") { translationItems }
            settingsSubmenu("우클릭 해제", symbol: "cursorarrow.click.2") { interactionUnlockNativeMenuItems }
            settingsSubmenu("마우스 제스처", symbol: "hand.draw") {
                Button("제스처 설정") {
                    closeMenu {
                        UnifiedNavigationModel.shared.openBrowserSettingsPane(
                            .gestures, appModel: appModel,
                            selectTool: { HTDHostExport.shared.selectToolFromSidebar($0) },
                            clearTool: { HTDHostExport.shared.clearHostedTool() })
                    }
                }
                Toggle("마우스 제스처 사용", isOn: Binding(
                    get: { appModel.preferences.mouseGesturesEnabled },
                    set: { appModel.preferences.setMouseGesturesEnabled($0) }
                ))
            }
            if AutoShorts.isBundledInHTT, AutoShorts.isYouTubeHost(siteURL?.host) {
                Toggle("YouTube 쇼츠 자동 넘김", isOn: $autoShortsEnabled)
                    .modifier(MenuSwitchRow())
                    .onChange(of: autoShortsEnabled) { _, enabled in
                        for tab in appModel.allBrowserTabs where AutoShorts.isShortsURL(tab.webView?.url) || AutoShorts.isYouTubeHost(tab.webView?.url?.host) {
                            tab.webView?.evaluateJavaScript("window.__htdAutoShorts?.setEnabled(\(enabled));", completionHandler: nil)
                        }
                    }
                Toggle("YouTube 광고 자동 넘김 (로그아웃 시 자동)", isOn: .constant(true))
                    .modifier(MenuSwitchRow())
                    .disabled(true)
                    .help("항상 켜져 있으며, 로그아웃 상태의 일반 영상에서만 자동으로 동작합니다. 로그인했거나 상태를 확인할 수 없으면 아무것도 바꾸지 않습니다.")
            }
            Button { closeMenu { showingCacheSettings = true } } label: {
                Label("캐시 정리", systemImage: "externaldrive.badge.xmark")
            }
            Button { closeMenu { showingHomeSettings = true } } label: {
                Label("시작 페이지 설정", systemImage: "house.badge.wifi")
            }
        }
        .buttonStyle(BrowserMenuRowStyle())
        Divider()
        loginSessionMenuItems(siteURL: siteURL, isPersistentStore: isPersistentStore)
    }

    private func settingsSubmenu<Content: View>(_ title: String, symbol: String,
                                                @ViewBuilder content: () -> Content) -> some View {
        Menu {
            content()
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundColor(palette.mutedColor)
            }
            .font(.system(size: 13))
            .foregroundColor(palette.textColor)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    @ViewBuilder
    private func loginSessionMenuItems(siteURL: URL?, isPersistentStore: Bool) -> some View {
        let isSiteLoginEligible = model.usesPrimaryStore && isPersistentStore && !model.isShowingHome && SiteLoginPolicy.isEligible(siteURL)
        let committedURL = model.popupCommittedURL
        let liveURL = model.webView?.url
        let continuityHost: String? = {
            guard model.usesPrimaryStore, !model.isShowingHome,
                  let committedURL, let liveURL,
                  committedURL.scheme?.lowercased() == "https",
                  liveURL.scheme?.lowercased() == "https",
                  let committedHost = committedURL.host?.lowercased(), !committedHost.isEmpty,
                  let liveHost = liveURL.host?.lowercased(), liveHost == committedHost,
                  committedURL.port == liveURL.port else {
                return nil
            }
            return committedHost
        }()
        let siteLoginDisabledReason: String? = {
            if isSiteLoginEligible { return nil }
            if !model.usesPrimaryStore { return "별도 연결에서는 로그인 유지를 지원하지 않습니다" }
            if model.isShowingHome || siteURL == nil { return "웹페이지가 열리면 설정할 수 있습니다" }
            if !isPersistentStore { return "임시 세션에서는 로그인 유지를 지원하지 않습니다" }
            return "이 주소에서는 로그인 유지를 지원하지 않습니다"
        }()
        let continuityDisabledReason: String? = {
            if continuityHost != nil { return nil }
            if !model.usesPrimaryStore { return "별도 연결에서는 로그인 복원을 지원하지 않습니다" }
            if model.isShowingHome || committedURL == nil || liveURL == nil { return "웹페이지가 열리면 설정할 수 있습니다" }
            if committedURL?.scheme?.lowercased() != "https" || liveURL?.scheme?.lowercased() != "https" {
                return "HTTPS 웹페이지에서만 설정할 수 있습니다"
            }
            return "페이지 이동이 완료되면 설정할 수 있습니다"
        }()

        VStack(alignment: .leading, spacing: 2) {
            if model.usesPrimaryStore,
               model.webView?.configuration.websiteDataStore.isPersistent != false,
               SiteCredentialCapture.isCommittedDocument(model.webView?.url, committedURL: model.popupCommittedURL),
               let pageOrigin = SiteCredentialStore.canonicalOrigin(for: model.popupCommittedURL) {
                let _ = appModel.autoLoginSettingsRevision
                ForEach(SiteCredentialStore.offeredAccounts(forPageOrigin: pageOrigin), id: \.username) { account in
                    Toggle("이 사이트 자동 로그인 (\(account.username))", isOn: Binding(
                        get: { SiteCredentialStore.isAutoLoginEnabled(origin: account.storageOrigin, username: account.username) },
                        set: { appModel.setAutoLoginEnabled($0, origin: account.storageOrigin, username: account.username) }
                    ))
                    .modifier(MenuSwitchRow())
                }
            }
            let _ = siteLoginPolicyRevision
            Toggle("탭을 열어 둔 동안 로그인 유지", isOn: Binding(
                get: { isSiteLoginEligible && siteURL.map { SiteLoginPolicy.isEnabled($0) } == true },
                set: { enabled in
                    // 메뉴를 연 뒤 페이지가 바뀌었으면 바꾸지 않는다.
                    guard isSiteLoginEligible, let siteURL,
                          let current = model.webView?.url ?? model.currentURL,
                          current.scheme?.lowercased() == siteURL.scheme?.lowercased(),
                          current.host?.lowercased() == siteURL.host?.lowercased(),
                          current.port == siteURL.port else { return }
                    appModel.setSiteLoginKeepEnabled(enabled, for: model)
                    siteLoginPolicyRevision &+= 1
                }
            ))
            .modifier(MenuSwitchRow())
            .disabled(!isSiteLoginEligible)
            if let siteLoginDisabledReason { menuReason(siteLoginDisabledReason) }

            // Login continuity snapshots belong to the primary store only (nothing is copied between route stores).
            Toggle("앱 재시작 시 로그인 복원", isOn: Binding(
                get: {
                    guard let continuityHost else { return false }
                    return session.isLoginContinuityEnabled(forHost: continuityHost)
                },
                set: { newValue in
                    guard let continuityHost,
                          model.usesPrimaryStore, !model.isShowingHome,
                          let currentCommitted = model.popupCommittedURL,
                          let currentLive = model.webView?.url,
                          currentCommitted.scheme?.lowercased() == "https",
                          currentLive.scheme?.lowercased() == "https",
                          currentCommitted.host?.lowercased() == continuityHost,
                          currentLive.host?.lowercased() == continuityHost,
                          currentCommitted.port == currentLive.port else {
                        return
                    }
                    session.setLoginContinuityEnabled(newValue, forHost: continuityHost)
                    siteLoginPolicyRevision &+= 1
                }
            ))
            .modifier(MenuSwitchRow())
            .disabled(continuityHost == nil)
            .help("한툴을 다시 열 때 이 사이트의 저장된 로그인 상태를 불러옵니다.")
            if let continuityDisabledReason { menuReason(continuityDisabledReason) }

            Button(role: .destructive) {
                closeMenu {
                    appModel.clearLoginSession()
                    model.notice = "로그인 세션을 지웠습니다. 주소를 다시 열면 새 세션으로 시작합니다."
                }
            } label: {
                Label("로그인 세션 지우기", systemImage: "trash")
            }
            .buttonStyle(BrowserMenuRowStyle())
        }
    }

    private func menuReason(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(palette.mutedColor)
            .padding(.horizontal, 8)
    }

    private struct MenuSwitchRow: ViewModifier {
        func body(content: Content) -> some View {
            content
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 13))
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
        }
    }

    @ViewBuilder
    private var translationItems: some View {
        Text("확장 상태: \(extensions.statusText)")
        if !extensions.issues.isEmpty {
            Text("확장 문제: \(extensions.issues.prefix(2).joined(separator: ", "))")
        }
        Divider()
        if extensions.isSupported {
            if extensions.isConnected {
                Button("한툴 번역 (바로 번역)") { extensions.performAction() }
                    .disabled(!extensions.canPerformAction)
                Button("원문 보기") { extensions.performOriginalAction() }
                    .disabled(!extensions.canPerformAction)
                Button("번역 상세 설정 및 메뉴") { extensions.openSettingsMenu() }
                    .disabled(!extensions.canPerformAction)
                Divider()
                Button("업데이트 다시 불러오기") { extensions.reload() }
                Button(extensions.isEnabled ? "연결 끄기" : "연결 켜기") {
                    extensions.setEnabled(!extensions.isEnabled)
                }
            } else if extensions.registeredAppPath != nil {
                Button("업데이트 다시 불러오기") { extensions.reload() }
                    .disabled(extensions.status == .loading)
                Button(extensions.isEnabled ? "연결 끄기" : "연결 켜기") {
                    extensions.setEnabled(!extensions.isEnabled)
                }
            }
            if !extensions.isInsideHTT {
                Button("한툴 번역 확장 연결") { extensions.chooseAppAndConnect() }
                    .disabled(extensions.status == .loading)
                if extensions.installedAppAvailable {
                    Button("설치된 한툴 연결 (\(BrowserExtensionManager.installedAppPath))") {
                        extensions.connectInstalledApp()
                    }
                    .disabled(extensions.status == .loading)
                }
            }
            if extensions.registeredAppPath != nil && !extensions.isInsideHTT {
                Divider()
                Button("확장 등록 제거") { extensions.removeRegistration() }
            }
        }
    }

    @ViewBuilder
    private var mobileModeItems: some View {
        let currentMode = appModel.mobileMode(for: model.tabID)
        if let mode = currentMode {
            Text("\(mode.profile.displayName) · \(mode.orientation.displayName)")
            Button {
                appModel.setMobileMode(
                    TabMobileMode(profile: mode.profile, orientation: .portrait),
                    for: model
                )
            } label: {
                Label("세로 화면", systemImage: mode.orientation == .portrait ? "checkmark" : "rectangle.portrait")
            }
            Button {
                appModel.setMobileMode(
                    TabMobileMode(profile: mode.profile, orientation: .landscape),
                    for: model
                )
            } label: {
                Label("가로 화면", systemImage: mode.orientation == .landscape ? "checkmark" : "rectangle")
            }
            Divider()
        }

        ForEach(MobileProfile.allCases) { profile in
            let isSelected = currentMode?.profile == profile
            Button {
                let orientation = currentMode?.orientation ?? .portrait
                appModel.setMobileMode(
                    TabMobileMode(profile: profile, orientation: orientation),
                    for: model
                )
            } label: {
                Label(
                    "\(profile.displayName) (\(profile.width)×\(profile.height))",
                    systemImage: isSelected ? "checkmark" : profile.systemImageName
                )
            }
        }

        if currentMode != nil {
            Divider()
            Button {
                appModel.setMobileMode(nil, for: model)
            } label: {
                Label("데스크톱으로 돌아가기", systemImage: "desktopcomputer")
            }
        }
    }

    private func interactionUnlockMenuTitle(for mode: InteractionUnlockMode) -> String {
        switch mode {
        case .auto: return "자동 해제"
        case .force: return "강제 해제"
        case .off: return "사용 안 함"
        }
    }

    private var interactionUnlockSiteURL: URL? {
        guard !model.isShowingHome else { return nil }
        if let webURL = model.webView?.url,
           BrowserInteractionUnlock.canonicalHost(for: webURL) != nil {
            return webURL
        }
        if let currentURL = model.currentURL,
           BrowserInteractionUnlock.canonicalHost(for: currentURL) != nil {
            return currentURL
        }
        return nil
    }

    private func applyInteractionUnlockGlobalMode(_ mode: InteractionUnlockMode) {
        interactionUnlock.setGlobalMode(mode)
        interactionUnlock.applyToAllTabs(appModel.allBrowserTabs)
    }

    private func applyInteractionUnlockSiteMode(_ mode: InteractionUnlockMode?, for siteURL: URL?) {
        guard let siteURL else { return }
        interactionUnlock.setSiteMode(mode, for: siteURL)
        interactionUnlock.applyToAllTabs(appModel.allBrowserTabs)
    }

    @ViewBuilder
    private var interactionUnlockNativeMenuItems: some View {
        let siteURL = interactionUnlockSiteURL
        let siteHost = BrowserInteractionUnlock.canonicalHost(for: siteURL)
        let siteException = interactionUnlock.siteException(for: siteURL)
        let effectiveMode = interactionUnlock.effectiveMode(for: siteURL)

        Text("현재 적용 · \(interactionUnlockMenuTitle(for: effectiveMode))")
        Divider()

        Text("모든 사이트 공통 적용")
        ForEach(InteractionUnlockMode.allCases) { mode in
            Toggle(interactionUnlockMenuTitle(for: mode), isOn: Binding(
                get: { interactionUnlock.globalMode == mode },
                set: { _ in applyInteractionUnlockGlobalMode(mode) }
            ))
        }

        Divider()
        Text(siteHost.map { "이 사이트 별도 적용 (\($0))" } ?? "이 사이트 별도 적용")
        Toggle("기본 설정 따르기", isOn: Binding(
            get: { siteHost != nil && siteException == nil },
            set: { _ in applyInteractionUnlockSiteMode(nil, for: siteURL) }
        ))
        .disabled(siteHost == nil)
        ForEach(InteractionUnlockMode.allCases) { mode in
            Toggle(interactionUnlockMenuTitle(for: mode), isOn: Binding(
                get: { siteHost != nil && siteException == mode },
                set: { _ in applyInteractionUnlockSiteMode(mode, for: siteURL) }
            ))
            .disabled(siteHost == nil)
        }
        if siteHost == nil {
            Text("사이트를 열면 설정할 수 있습니다")
        }
    }

    @ViewBuilder
    private var interactionUnlockPopoverItems: some View {
        let siteURL = interactionUnlockSiteURL
        let siteHost = BrowserInteractionUnlock.canonicalHost(for: siteURL)
        let siteException = interactionUnlock.siteException(for: siteURL)
        let effectiveMode = interactionUnlock.effectiveMode(for: siteURL)

        Text("현재 적용 · \(interactionUnlockMenuTitle(for: effectiveMode))")
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(palette.mutedColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        Divider()

        Text("모든 사이트 공통 적용")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(palette.mutedColor)
            .padding(.horizontal, 8)
            .padding(.top, 4)
        ForEach(InteractionUnlockMode.allCases) { mode in
            interactionUnlockPopoverRow(
                title: interactionUnlockMenuTitle(for: mode),
                isSelected: interactionUnlock.globalMode == mode
            ) {
                applyInteractionUnlockGlobalMode(mode)
            }
        }

        Divider()
        Text(siteHost.map { "이 사이트 별도 적용 (\($0))" } ?? "이 사이트 별도 적용")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(palette.mutedColor)
            .padding(.horizontal, 8)
            .padding(.top, 4)
        interactionUnlockPopoverRow(
            title: "기본 설정 따르기",
            isSelected: siteHost != nil && siteException == nil
        ) {
            applyInteractionUnlockSiteMode(nil, for: siteURL)
        }
        .disabled(siteHost == nil)
        ForEach(InteractionUnlockMode.allCases) { mode in
            interactionUnlockPopoverRow(
                title: interactionUnlockMenuTitle(for: mode),
                isSelected: siteHost != nil && siteException == mode
            ) {
                applyInteractionUnlockSiteMode(mode, for: siteURL)
            }
            .disabled(siteHost == nil)
        }
        if siteHost == nil {
            menuReason("사이트를 열면 설정할 수 있습니다")
        }
    }

    private func interactionUnlockPopoverRow(
        title: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 14, alignment: .center)
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(true)
                Text(title)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var interactionUnlockMenu: some View {
        let siteURL = interactionUnlockSiteURL
        let siteHost = BrowserInteractionUnlock.canonicalHost(for: siteURL)
        let siteException = interactionUnlock.siteException(for: siteURL)
        let effectiveMode = interactionUnlock.effectiveMode(for: siteURL)
        let tintColor = effectiveMode == .off
            ? NSColor(palette.textColor)
            : NSColor(BrowserBlue.ink(palette))
        let menuKey = "\(siteHost ?? "-")|\(interactionUnlock.globalMode.rawValue)|\(siteException?.rawValue ?? "-")|\(effectiveMode.rawValue)"
        return Menu {
            interactionUnlockNativeMenuItems
        } label: {
            Image(nsImage: ToolbarArtwork.interactionUnlockImage(mode: effectiveMode, height: 18, tint: tintColor))
                .frame(width: 24, height: 22, alignment: .center)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("우클릭 해제: \(interactionUnlockMenuTitle(for: effectiveMode))")
        .accessibilityLabel("우클릭 해제")
        .id(menuKey)
    }

    private var mobileModeMenu: some View {
        let currentMode = appModel.mobileMode(for: model.tabID)
        return Menu {
            mobileModeItems
        } label: {
            Image(systemName: currentMode?.profile.systemImageName ?? "iphone")
                .foregroundColor(currentMode != nil ? palette.accentColor : palette.textColor)
                .frame(width: 22, height: 22)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(currentMode.map { "모바일 보기: \($0.profile.displayName) (\($0.orientation.displayName))" } ?? "모바일 보기 전환")
        .accessibilityLabel("모바일 보기")
        .id("mobile-menu|\(model.tabID.uuidString)|\(currentMode?.profile.rawValue ?? "desktop")|\(currentMode?.orientation.rawValue ?? "-")")
    }

    @ViewBuilder
    private var pageArea: some View {
        if let wv = model.webView {
            let webContent = LoginWebViewRepresentable(webView: wv, nativeInputAllowed: {
                isPaneActive && !(plannerSession == nil && (appModel.isTabOverviewPresented || appModel.isLoungePresented))
            }, isObscured: isPageObscured)
                .id(ObjectIdentifier(wv))
                .onAppear {
                    keepSystemAppearance(wv)
                    let targetUA = appModel.mobileMode(for: model.tabID)?.profile.userAgent ?? SessionManager.userAgent
                    if wv.customUserAgent != targetUA {
                        wv.customUserAgent = targetUA
                    }
                    if !model.isShowingHome {
                        interactionUnlock.apply(to: wv, url: wv.url ?? model.currentURL)
                    }
                }
                .onChange(of: appearance.systemIsDark) { _, _ in keepSystemAppearance(wv) }

            if let mode = appModel.mobileMode(for: model.tabID) {
                let targetSize = mode.profile.logicalSize(for: mode.orientation)
                GeometryReader { geo in
                    let availW = max(1, geo.size.width - 24)
                    let availH = max(1, geo.size.height - 24)
                    let scale = min(1.0, min(availW / targetSize.width, availH / targetSize.height))
                    ZStack {
                        palette.bgColor
                        webContent
                            .frame(width: targetSize.width, height: targetSize.height)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(palette.borderColor, lineWidth: 1)
                            )
                            .scaleEffect(scale)
                            .frame(width: targetSize.width * scale, height: targetSize.height * scale)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            } else {
                webContent
            }
        } else {
            VStack(spacing: 10) {
                if connection.enabled && connection.isStarting {
                    ProgressView().controlSize(.small)
                    Text("연결 도움을 준비하는 중입니다...").foregroundStyle(.secondary)
                } else {
                    Image(systemName: "globe").font(.system(size: 36)).foregroundStyle(.secondary)
                    Text("위 주소창에 사이트 주소를 넣고 '열기'를 누르세요.")
                        .foregroundStyle(.secondary)
                    Text("영상을 재생하면 '이 페이지의 영상' 목록에 나타나고, 'MP4로 저장'으로 받을 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("로그인은 사이트 화면에서 직접 진행하세요. 로그인 상태는 이 앱 전용 세션으로 보관됩니다. (Google 계정 비밀번호 자동 입력은 ☰ 메뉴에서 설정할 수 있습니다.)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }

    private var bottomStatusBarIsAvailable: Bool {
        showsChrome || screenshotManager.captureStatus != nil
    }

    private var bottomStatusBarShouldAppear: Bool {
        guard bottomStatusBarIsAvailable else { return false }
        return isBottomStatusBarVisible || screenshotManager.captureStatus != nil
    }

    /// A value that changes only when the visible status information actually changes. URL, security, title,
    /// session state and notices all participate, so repeated identical updates do not restart the hide timer.
    private var bottomStatusBarSignature: String {
        let notices = bottomStatusNotices
            .map { "\($0.id)|\($0.kind.rawValue)|\($0.text)|\($0.isCapturing)" }
            .joined(separator: "§")
        if model.isShowingHome {
            return "home|\(notices)"
        }
        let secure = model.currentURL?.scheme?.lowercased() == "https" && model.secureContent
        return [
            "page",
            model.currentURL?.absoluteString ?? "-",
            secure ? "secure" : "insecure",
            model.pageTitle,
            "\(session.isAlive)",
            notices
        ].joined(separator: "|")
    }

    private var bottomStatusBarHost: some View {
        Group {
            if bottomStatusBarShouldAppear {
                bottomStatusBar
                    .overlay(alignment: .top) {
                        Rectangle().fill(palette.borderColor).frame(height: 1)
                    }
                    .onHover { hovering in
                        setBottomStatusBarHover(hovering)
                    }
            } else {
                // A narrow bottom-edge hit area reopens the bar without reserving layout height or covering the
                // page while hidden. The visible bar itself is the only wide pointer surface.
                Color.clear
                    .frame(height: 8)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            showBottomStatusBar()
                            setBottomStatusBarHover(true)
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(bottomStatusBarIsAvailable)
    }

    private func showBottomStatusBar() {
        guard bottomStatusBarIsAvailable else { return }
        cancelBottomStatusBarHideTimer()
        isBottomStatusBarVisible = true
        if isBottomStatusBarHovered {
            bottomStatusBarRemaining = 5
            return
        }
        scheduleBottomStatusBarHide(after: 5)
    }

    private func setBottomStatusBarHover(_ hovering: Bool) {
        guard isBottomStatusBarVisible || screenshotManager.captureStatus != nil else { return }
        guard hovering != isBottomStatusBarHovered else { return }
        if hovering {
            let remaining = bottomStatusBarDeadline.map { max(0, $0.timeIntervalSinceNow) } ?? 5
            cancelBottomStatusBarHideTimer()
            bottomStatusBarRemaining = remaining
        } else {
            let remaining = bottomStatusBarRemaining ?? 5
            bottomStatusBarRemaining = nil
            scheduleBottomStatusBarHide(after: remaining)
        }
        isBottomStatusBarHovered = hovering
    }

    private func scheduleBottomStatusBarHide(after delay: TimeInterval) {
        cancelBottomStatusBarHideTimer()
        let remaining = max(0, delay)
        bottomStatusBarDeadline = Date().addingTimeInterval(remaining)
        let generation = bottomStatusBarGeneration
        bottomStatusBarHideTask = Task { @MainActor in
            let nanoseconds = UInt64((remaining * 1_000_000_000).rounded())
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled,
                  generation == bottomStatusBarGeneration,
                  !isBottomStatusBarHovered else { return }
            isBottomStatusBarVisible = false
            bottomStatusBarHideTask = nil
            bottomStatusBarDeadline = nil
        }
    }

    private func cancelBottomStatusBarHideTimer() {
        bottomStatusBarHideTask?.cancel()
        bottomStatusBarHideTask = nil
        bottomStatusBarGeneration += 1
        bottomStatusBarDeadline = nil
    }

    private var bottomStatusBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                if model.isShowingHome {
                    Image(systemName: "house.fill")
                        .foregroundColor(palette.accentColor)
                        .accessibilityLabel("시작 화면")
                    Text("시작 화면")
                        .font(.caption.bold())
                        .lineLimit(1)
                } else if let url = model.currentURL {
                    let secure = url.scheme == "https" && model.secureContent
                    Image(systemName: secure ? "lock.fill" : "lock.open")
                        .foregroundColor(secure ? .green : palette.warnColor)
                        .accessibilityLabel(secure ? "암호화된 연결" : "암호화되지 않은 내용 포함")
                    Text(secure ? "암호화된 연결" : "암호화되지 않은 내용 포함")
                        .font(.caption2.bold())
                        .foregroundColor(secure ? palette.text2Color : palette.warnColor)
                        .lineLimit(1)
                    Text(url.host ?? "")
                        .font(.caption.bold())
                        .lineLimit(1)
                        .truncationMode(.tail)
                    SiteLocationMenu(model: model)
                    Text(model.pageTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text("열린 페이지 없음")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .help(pageStatusHelp)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if !bottomStatusNotices.isEmpty {
                bottomStatusNoticeArea
            } else {
                Spacer(minLength: 8)
            }

            HStack(spacing: 5) {
                Image(systemName: session.isAlive ? "shield.lefthalf.filled" : "shield")
                    .foregroundColor(palette.mutedColor)
                    .accessibilityHidden(true)
                Text(sessionStatusText)
                    .font(.caption2)
                    .foregroundColor(palette.text2Color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .help(sessionHint)
            .accessibilityLabel("세션 상태: \(sessionStatusText)")
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, minHeight: BrowserView.footerHeight, maxHeight: BrowserView.footerHeight, alignment: .leading)
        .background(palette.cardColor)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var pageStatusHelp: String {
        if model.isShowingHome {
            return "시작 화면"
        } else if let url = model.currentURL {
            let secureText = (url.scheme == "https" && model.secureContent) ? "암호화된 연결" : "암호화되지 않은 내용 포함"
            let host = url.host ?? ""
            if model.pageTitle.isEmpty {
                return "\(secureText) - \(host)"
            } else {
                return "\(secureText) - \(host): \(model.pageTitle)"
            }
        } else {
            return "열린 페이지 없음"
        }
    }

    private var sessionStatusText: String {
        session.isAlive
            ? "전용 로그인 세션 활성 (앱 종료 후에도 유지, 이 앱 전용)"
            : "로그인 세션 없음 (사이트 화면에서 직접 로그인 시 보관)"
    }

    private let sessionHint = "이 브라우저의 로그인은 이 앱 전용으로 저장되어 앱을 종료해도 유지되고, '세션 지우기'를 누를 때만 지워집니다. 사파리·크롬 등 다른 브라우저의 로그인 정보는 쓰지 않습니다."

    private func banner(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(fill)
    }

    private enum BottomStatusNoticeKind: Int, Comparable {
        case error = 0
        case warning = 1
        case info = 2

        static func < (lhs: BottomStatusNoticeKind, rhs: BottomStatusNoticeKind) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    private enum BottomStatusNoticeAction {
        case retryDirect
        case cancelCapture
    }

    private struct BottomStatusNoticeItem: Identifiable {
        let id: String
        let kind: BottomStatusNoticeKind
        let text: String
        let isCapturing: Bool
        let action: BottomStatusNoticeAction?

        var iconName: String {
            switch kind {
            case .error: return "exclamationmark.triangle.fill"
            case .warning: return "exclamationmark.circle.fill"
            case .info: return isCapturing ? "camera.viewfinder" : "info.circle.fill"
            }
        }
    }

    private var bottomStatusNotices: [BottomStatusNoticeItem] {
        var items: [BottomStatusNoticeItem] = []

        if let err = model.lastError, !err.isEmpty {
            items.append(BottomStatusNoticeItem(id: "lastError", kind: .error, text: err, isCapturing: false, action: nil))
        }
        if let text = activeExtensionProblem, !text.isEmpty {
            items.append(BottomStatusNoticeItem(id: "extProblem", kind: .error, text: text, isCapturing: false, action: nil))
        }
        if let prefErr = preferences.errorMessage, !prefErr.isEmpty, prefErr != model.lastError {
            items.append(BottomStatusNoticeItem(id: "prefErr", kind: .error, text: prefErr, isCapturing: false, action: nil))
        }

        if sessionModeMismatch {
            items.append(BottomStatusNoticeItem(
                id: "sessionModeMismatch",
                kind: .warning,
                text: "연결 방식이 바뀌었습니다. 지금 세션은 이전 연결 방식으로 만들어졌습니다. '세션 지우기' 후 다시 열어 주세요.",
                isCapturing: false,
                action: nil
            ))
        }
        if let text = model.modeNotice, !text.isEmpty {
            items.append(BottomStatusNoticeItem(id: "modeNotice", kind: .warning, text: text, isCapturing: false, action: nil))
        }
        if let text = model.adWallNotice, !text.isEmpty {
            items.append(BottomStatusNoticeItem(id: "adWallNotice", kind: .warning, text: text, isCapturing: false, action: nil))
        }
        if model.directRetryOffer != nil {
            items.append(BottomStatusNoticeItem(
                id: "directRetryOffer",
                kind: .warning,
                text: "일반 연결로 한 번 다시 열 수 있습니다.",
                isCapturing: false,
                action: .retryDirect
            ))
        }

        if let captureStatus = screenshotManager.captureStatus, !captureStatus.isEmpty {
            items.append(BottomStatusNoticeItem(
                id: "captureStatus",
                kind: .info,
                text: captureStatus,
                isCapturing: !screenshotManager.isPreviewing,
                action: .cancelCapture
            ))
        }
        if let text = model.notice, !text.isEmpty {
            items.append(BottomStatusNoticeItem(id: "notice", kind: .info, text: text, isCapturing: false, action: nil))
        }
        if let text = activeExtensionNotice, !text.isEmpty {
            items.append(BottomStatusNoticeItem(id: "extNotice", kind: .info, text: text, isCapturing: false, action: nil))
        }

        return items.sorted { $0.kind < $1.kind }
    }

    private func noticeInkColor(_ kind: BottomStatusNoticeKind) -> Color {
        switch kind {
        case .error: return palette.dangerColor
        case .warning: return palette.warnInkColor
        case .info: return palette.textColor
        }
    }

    private func noticeFillColor(_ kind: BottomStatusNoticeKind) -> Color {
        switch kind {
        case .error: return palette.dangerSoftColor
        case .warning: return palette.warnSoftColor
        case .info: return palette.accentSoftColor
        }
    }

    @ViewBuilder
    private var bottomStatusNoticeArea: some View {
        let items = bottomStatusNotices
        if let top = items.first {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    Button {
                        showingStatusNoticePopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            if top.isCapturing {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: top.iconName)
                                    .font(.caption2)
                            }
                            Text(top.text)
                                .font(.caption2)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if items.count > 1 {
                                Text("+\(items.count - 1)")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(noticeInkColor(top.kind).opacity(0.15)))
                            }
                        }
                        .foregroundColor(noticeInkColor(top.kind))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(noticeFillColor(top.kind)))
                    }
                    .buttonStyle(.plain)

                    Button {
                        showingStatusNoticePopover.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            if top.isCapturing {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: top.iconName)
                                    .font(.caption2)
                            }
                            Text("\(items.count)")
                                .font(.caption2.bold())
                        }
                        .foregroundColor(noticeInkColor(top.kind))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(noticeFillColor(top.kind)))
                    }
                    .buttonStyle(.plain)
                }
                .help(items.map(\.text).joined(separator: "\n"))
                .accessibilityLabel("알림 \(items.count)건: \(top.text)")

                if screenshotManager.captureStatus != nil {
                    Button("취소") {
                        screenshotManager.cancelCapture()
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("캡처 취소")
                } else if top.action == .retryDirect {
                    Button("다시 열기") {
                        model.retryOnceDirect()
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("일반 연결로 한 번 다시 열기")
                }
            }
            .popover(isPresented: $showingStatusNoticePopover, arrowEdge: .top) {
                bottomStatusNoticePopover(items: items)
            }
        }
    }

    private func bottomStatusNoticePopover(items: [BottomStatusNoticeItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("알림 (\(items.count))")
                    .font(.caption.bold())
                    .foregroundColor(palette.textColor)
                Spacer()
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .top, spacing: 6) {
                                if item.isCapturing {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: item.iconName)
                                        .font(.caption)
                                        .foregroundColor(noticeInkColor(item.kind))
                                }
                                Text(item.text)
                                    .font(.caption)
                                    .foregroundColor(noticeInkColor(item.kind))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if item.action == .retryDirect {
                                Button("일반 연결로 한 번 다시 열기") {
                                    model.retryOnceDirect()
                                    showingStatusNoticePopover = false
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("일반 연결로 한 번 다시 열기")
                            } else if item.action == .cancelCapture {
                                Button("취소") {
                                    screenshotManager.cancelCapture()
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("캡처 취소")
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 6).fill(noticeFillColor(item.kind)))
                    }
                }
            }
            .frame(maxHeight: 260)
        }
        .padding(10)
        .frame(width: 340)
        .background(palette.cardColor)
    }

    private func syncExtensionProblemBanner(_ raw: String?) {
        guard let raw = raw, !raw.isEmpty else {
            extensionProblemDismissTask?.cancel()
            extensionProblemDismissTask = nil
            lastSeenProblemRaw = nil
            activeExtensionProblem = nil
            return
        }
        guard raw != lastSeenProblemRaw else { return }
        lastSeenProblemRaw = raw
        activeExtensionProblem = raw
        extensionProblemDismissTask?.cancel()
        extensionProblemDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            activeExtensionProblem = nil
        }
    }

    private func syncExtensionNoticeBanner(_ notice: String?, revision: Int) {
        guard let notice = notice, !notice.isEmpty else {
            extensionNoticeDismissTask?.cancel()
            extensionNoticeDismissTask = nil
            activeExtensionNotice = nil
            return
        }
        guard revision != lastScheduledNoticeToken else { return }
        lastScheduledNoticeToken = revision
        activeExtensionNotice = notice
        extensionNoticeDismissTask?.cancel()
        extensionNoticeDismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            activeExtensionNotice = nil
        }
    }

    /// Refusals of this browser's connections since the current page started loading (not jobs, not older pages).
    private var pageRefusals: [ConnectionManager.BlockedHost] {
        connection.refusals(forClient: ConnectionManager.browserClient, since: model.pageStartedAt)
    }

    private func isSafetyPolicyViolation(_ refusal: ConnectionManager.BlockedHost) -> Bool {
        guard !refusal.canAllow else { return false }
        let c = refusal.code.lowercased()
        if c == "dns_failed" || c == ".dns_failed" || c == "connect_failed" || c == ".connect_failed"
            || c == "networkfailed" || c == "network_failed" || c == "network_error" {
            return false
        }
        return true
    }

    private var currentMainPageHost: String? {
        if let host = model.currentURL?.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty {
            return host.lowercased()
        }
        let raw = model.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let parsed = URL(string: raw) ?? URL(string: "https://" + raw)
        guard let host = parsed?.host?.trimmingCharacters(in: .whitespacesAndNewlines), !host.isEmpty else {
            return nil
        }
        return host.lowercased()
    }

    private var unallowablePolicyRefusals: [ConnectionManager.BlockedHost] {
        guard let mainHost = currentMainPageHost else { return [] }
        return pageRefusals.filter { refusal in
            isSafetyPolicyViolation(refusal) && refusal.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == mainHost
        }
    }

    private var hasUnallowableRefusals: Bool {
        !unallowablePolicyRefusals.isEmpty
    }

    @ViewBuilder
    private var recoveryPanel: some View {
        if model.recoveryInProgress {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.recoveryStatus ?? "추가 주소 연결을 자동으로 적용하고 페이지를 다시 불러오는 중...")
                    .font(.caption)
                    .foregroundColor(palette.textColor)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(palette.accentSoftColor)
        } else if let problem = model.recoveryProblem {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(palette.warnColor)
                Text(problem)
                    .font(.caption)
                    .foregroundColor(palette.warnInkColor)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(palette.warnSoftColor)
        } else if hasUnallowableRefusals {
            let others = unallowablePolicyRefusals
            let reasonText = others.prefix(2).map { "\($0.host): \($0.reason)" }.joined(separator: ", ")
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.fill").foregroundColor(palette.warnColor)
                Text("한툴 연결 도움의 연결 제한: \(reasonText)")
                    .font(.caption)
                    .foregroundColor(palette.warnInkColor)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(palette.warnSoftColor)
        }
    }
}

/// Cache cleanup settings, reusing the same section as the main Settings screen.
struct BrowserCacheSettingsSheet: View {
    @ObservedObject var appModel: AppModel
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    CacheSettingsSection(appModel: appModel)
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("닫기", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 360, idealHeight: 420)
    }
}

/// Popup/redirect site permissions, reusing the same section as the main Settings screen.
struct BrowserPopupSettingsSheet: View {
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    PopupSitePermissionsSection()
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("닫기", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 400, idealHeight: 480)
    }
}

/// 광고 차단 관리: global status, this tab's effective stage, built-in domain rule count, and the saved hide rules.
/// Lists only host names, counts and a sanitized selector summary (never page URLs/hashes/titles).
struct BrowserAdManagementSheet: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var model: LoginBrowserModel
    @ObservedObject var preferences: BrowserPreferences
    @ObservedObject private var screenshotManager = BrowserScreenshotManager.shared
    @ObservedObject private var interactionUnlock = BrowserInteractionUnlock.shared
    @Environment(\.bkPalette) private var palette
    var onClose: () -> Void

    private enum ClearTarget: Identifiable {
        case host(String)
        case legacy(String)
        var id: String {
            switch self {
            case .host(let h): return "h:" + h
            case .legacy(let k): return "k:" + k
            }
        }
    }

    @State private var pendingClear: ClearTarget?
    @State private var resultText: String?

    private var busy: Bool { screenshotManager.captureStatus != nil }
    private var currentHost: String? { BrowserPreferences.adHideSiteHost(model.webView?.url) }
    private var currentKey: String? { BrowserPreferences.adHidePageKey(model.webView?.url) }

    private var sortedSites: [AdHideSiteRule] { preferences.adHideSiteRules.sorted { $0.host < $1.host } }
    private var sortedPages: [AdHideRule] {
        preferences.adHideRules.sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.key < $1.key }
    }

    private var tabStatus: (title: String, why: String) {
        let blocker = BrowserAdBlocker.shared
        if !preferences.adBlockingEnabled {
            return ("꺼짐", "전역 광고 차단 스위치가 꺼져 있어 모든 탭에 적용되지 않습니다.")
        }
        switch model.effectiveAdBlockMode {
        case .full:
            if blocker.isSettled(.full), blocker.compiledList(.full) == nil {
                return ("기본(정상)", "기본 규칙 목록을 불러오지 못해 지금은 도메인 차단이 적용되지 않습니다.")
            }
            return ("기본(정상)", "이 탭은 내장 서드파티 도메인 규칙 전체를 사용합니다.")
        case .reduced:
            return ("축소", "이 탭의 현재 사이트에서 광고 차단 감지 안내가 확인되어, 감지에 자주 쓰이는 도메인 규칙만 이 탭에서 임시로 뺐습니다. 사이트를 벗어나면 기본으로 돌아옵니다.")
        case .off:
            return ("이 탭에서 꺼짐", "이 탭의 현재 사이트에서 광고 차단 해제 요청이 계속 확인되어 이 탭에서만 도메인 규칙을 껐습니다. 전역 설정은 바뀌지 않으며 사이트를 벗어나면 기본으로 돌아옵니다.")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    statusSection
                    Divider()
                    hideRulesSection
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if let resultText = resultText {
                    Text(resultText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button("닫기", action: onClose)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 520, idealWidth: 580, maxWidth: 720, minHeight: 400, idealHeight: 520, maxHeight: 680)
        .confirmationDialog(
            clearTitle,
            isPresented: Binding(get: { pendingClear != nil }, set: { if !$0 { pendingClear = nil } }),
            titleVisibility: .visible,
            presenting: pendingClear
        ) { target in
            Button("모두 삭제", role: .destructive) { clear(target) }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("삭제하면 열려 있는 탭에서 해당 요소가 다시 보입니다.")
        }
    }

    private var clearTitle: String {
        switch pendingClear {
        case .host(let h): return "\(h)의 숨김 규칙을 모두 삭제할까요?"
        case .legacy: return "이 이전 페이지 규칙을 모두 삭제할까요?"
        case nil: return ""
        }
    }

    private var statusSection: some View {
        let status = tabStatus
        return VStack(alignment: .leading, spacing: 8) {
            Text("광고 차단 상태").font(.headline)
            row("전역 광고 차단", preferences.adBlockingEnabled ? "켜짐" : "꺼짐")
            row("현재 탭", model.isShowingHome ? "시작 화면 (페이지 없음) · \(status.title)" : status.title)
            Text(status.why).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            row("내장 도메인 규칙", "서드파티 광고 도메인 \(BrowserAdBlocker.adDomains.count)개 (축소 단계 \(BrowserAdBlocker.reducedAdDomains.count)개)")
            Text("목록에 있는 도메인으로의 서드파티 연결만 막습니다. 모든 광고나 추적을 막는다는 뜻은 아닙니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            Text(value).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    private var hideRulesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("직접 숨긴 영역").font(.headline)
            Text("‘광고’ 버튼으로 숨긴 요소입니다. 주소나 페이지 내용은 표시하지 않고 사이트 이름과 요소 모양 요약만 보여 줍니다.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if sortedSites.isEmpty && sortedPages.isEmpty {
                Text("저장된 숨김 규칙이 없습니다.").foregroundStyle(.secondary)
            }
            ForEach(sortedSites, id: \.host) { site in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(site.host).font(.subheadline.weight(.semibold))
                        if site.host == currentHost { badge("현재 탭") }
                        Text("사이트 전체 · \(site.entries.count)개").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("사이트 규칙 모두 삭제", role: .destructive) { pendingClear = .host(site.host) }
                            .controlSize(.small).disabled(busy)
                    }
                    ForEach(site.entries, id: \.selector) { entry in
                        itemRow(summary: Self.selectorSummary(entry.selector),
                                scope: entry.ident == nil || entry.slot != nil ? "이 사이트의 모든 페이지" : "이 사이트의 모든 페이지 · 같은 광고 iframe이 있을 때만") {
                            deleteSiteEntry(host: site.host, selector: entry.selector)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceColor))
            }
            ForEach(Array(sortedPages.enumerated()), id: \.element.key) { index, page in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("이전 페이지 규칙 \(index + 1)").font(.subheadline.weight(.semibold))
                        if page.key == currentKey { badge("현재 페이지") }
                        Text("이전 방식 · 주소를 알 수 없음 · \(page.selectors.count)개").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("규칙 모두 삭제", role: .destructive) { pendingClear = .legacy(page.key) }
                            .controlSize(.small).disabled(busy)
                    }
                    ForEach(page.selectors, id: \.self) { selector in
                        itemRow(summary: Self.selectorSummary(selector), scope: "해당 한 페이지에서만") {
                            deletePageSelector(key: page.key, selector: selector)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceColor))
            }
            if busy {
                Text("화면 캡처 중에는 삭제할 수 없습니다.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func badge(_ text: String) -> some View {
        Text(text).font(.caption2)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(palette.accentSoftColor))
    }

    private func itemRow(summary: String, scope: String, delete: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text(summary).font(.system(.callout, design: .monospaced)).lineLimit(2)
                Text(scope).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("삭제", role: .destructive, action: delete).controlSize(.small).disabled(busy)
        }
    }

    // MARK: Deletion (saved through the existing preference setters, which roll back on a failed write)

    private func deleteSiteEntry(host: String, selector: String) {
        let current = preferences.adHideSiteEntries(forHost: host)
        guard current.contains(where: { $0.selector == selector }) else { return }
        finish(preferences.setAdHideSiteEntries(current.filter { $0.selector != selector }, forHost: host))
    }

    private func deletePageSelector(key: String, selector: String) {
        let current = preferences.adHideSelectors(forKey: key)
        guard current.contains(selector) else { return }
        finish(preferences.setAdHideSelectors(current.filter { $0 != selector }, forKey: key))
    }

    private func clear(_ target: ClearTarget) {
        switch target {
        case .host(let host): finish(preferences.setAdHideSiteEntries([], forHost: host))
        case .legacy(let key): finish(preferences.setAdHideSelectors([], forKey: key))
        }
        pendingClear = nil
    }

    private func finish(_ saved: Bool) {
        if saved {
            BrowserAdHideManager.shared.refreshAfterRuleChange(tabs: appModel.allBrowserTabs)
            resultText = "삭제했습니다. 열려 있는 탭에는 남은 규칙만 다시 적용했습니다."
        } else {
            resultText = "저장하지 못해 변경하지 않았습니다."
        }
    }

    /// `tag#id.class` of the element itself plus path depth; names are shortened and long digit runs masked,
    /// so nothing page-specific beyond a generic element shape is shown.
    static func selectorSummary(_ selector: String) -> String {
        let parts = selector.components(separatedBy: " > ")
        var last = parts.last ?? selector
        let positional = last.contains(":nth-of-type")
        if let r = last.range(of: ":") { last = String(last[..<r.lowerBound]) }
        var out = ""
        var token = ""
        func flush() {
            guard !token.isEmpty else { return }
            let masked = token.replacingOccurrences(of: "[0-9]{3,}", with: "#", options: .regularExpression)
            out += masked.count > 24 ? String(masked.prefix(24)) + "…" : masked
            token = ""
        }
        for ch in last {
            if ch == "#" || ch == "." { flush() }
            token.append(ch)
        }
        flush()
        if out.isEmpty { out = "요소" }
        return out + " · 경로 \(parts.count)단계" + (positional ? " · 위치 기준" : "")
    }
}


// MARK: - Address bar search picker

/// Remembers the AppKit view laid out behind the address field.
final class AddressFieldAnchorBox {
    weak var view: NSView?

    /// Whether `editor` is the field editor of the text field that sits on this anchor.
    @MainActor func isEditing(_ editor: NSTextView) -> Bool {
        guard let view, let window = view.window, editor.window === window,
              let field = editor.delegate as? NSTextField else { return false }
        let frame = field.convert(field.bounds, to: nil)
        return view.convert(view.bounds, to: nil).contains(NSPoint(x: frame.midX, y: frame.midY))
    }
}

private struct AddressFieldAnchor: NSViewRepresentable {
    let box: AddressFieldAnchorBox

    private final class PassthroughView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let view = PassthroughView()
        box.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { box.view = view }
}

enum AddressInput {
    enum Kind { case url, search, empty }

    static func searchQuery(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `.url` goes straight to `model.open` (which keeps rejecting non-http(s) schemes); only plain text with no
    /// address shape becomes `.search`. Single everyday words ("뉴스", "apple") are searches, not hosts.
    static func classify(_ text: String) -> Kind {
        let t = searchQuery(text)
        if t.isEmpty { return .empty }
        if t.contains("://") { return .url }          // explicit scheme: never sent to a search engine
        if t.rangeOfCharacter(from: .whitespacesAndNewlines) != nil { return .search }
        if t.contains("@") && t.contains(".") { return .url }   // userinfo-style address: never leak it into a search
        // host[:port][/path?query#fragment]
        let hostPort = String(t.prefix { !"/?#".contains($0) })
        if hostPort.hasPrefix("[") { return hostPort.contains("]") ? .url : .search }   // IPv6 literal
        var host = hostPort
        var hasPort = false
        if let colon = hostPort.lastIndex(of: ":") {
            let port = hostPort[hostPort.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { return .search }
            host = String(hostPort[..<colon]); hasPort = true
        }
        guard !host.isEmpty else { return .search }
        let lower = host.lowercased()
        if lower == "localhost" { return .url }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count == 4, labels.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) {
            return .url   // IPv4
        }
        if labels.count >= 2,
           labels.allSatisfy({ !$0.isEmpty && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                              && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }),
           let tld = labels.last, tld.count >= 2, tld.allSatisfy({ $0.isLetter || $0 == "-" }) {
            return .url
        }
        return hasPort ? .url : .search   // host:port (intranet name, dev server)
    }
}

private struct AddressSearchPicker: View {
    let query: String
    let services: [AddressService]
    var maxAvailableHeight: CGFloat = 400
    @Binding var selection: Int
    var showsSelection: Bool = true
    var allowHoverSelection: Bool = true
    let onHover: (Bool) -> Void
    /// Called with the clicked site's id, never a row number.
    let onChoose: (String) -> Void
    @Environment(\.bkPalette) private var palette

    private static let rowHeight: CGFloat = 28
    private static let maxVisibleRows = 10

    private var shown: String {
        query.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
    }

    private var contentHeight: CGFloat {
        CGFloat(services.count) * Self.rowHeight
    }

    private var pickerHeight: CGFloat {
        let limit = min(CGFloat(Self.maxVisibleRows) * Self.rowHeight, max(Self.rowHeight, maxAvailableHeight))
        return min(contentHeight, limit)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: contentHeight > pickerHeight) {
                VStack(spacing: 0) {
                    ForEach(Array(services.enumerated()), id: \.element.id) { index, service in
                        HStack(spacing: 8) {
                            SiteFaviconView(homeURL: service.homeURL)
                            Text(verbatim: "\(service.name)에서 '\(shown)' 검색")
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundColor(palette.textColor)
                            Spacer(minLength: 4)
                            if showsSelection, index == selection {
                                Image(systemName: "return").font(.caption).foregroundColor(.secondary)
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: Self.rowHeight)
                        .background(showsSelection && index == selection ? palette.accentSoftColor : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { onChoose(service.id) }
                        .onHover { if $0, allowHoverSelection { selection = index } }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(showsSelection && index == selection ? [.isButton, .isSelected] : .isButton)
                        .id(service.id)
                    }
                }
            }
            .frame(height: pickerHeight)
            .onChange(of: selection) { _, newIndex in
                guard services.indices.contains(newIndex) else { return }
                withAnimation(.easeInOut(duration: 0.1)) {
                    proxy.scrollTo(services[newIndex].id, anchor: nil)
                }
            }
        }
        .background(palette.cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.35), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .onHover(perform: onHover)
    }
}

/// The `/` list under the address field: compact, shows choices with keyboard and scroll tracking.
private struct AddressSlashPicker: View {
    let choices: [SlashChoice]
    var maxAvailableHeight: CGFloat = 400
    @Binding var selection: Int
    let onHover: (Bool) -> Void
    let onChoose: (Int) -> Void
    @Environment(\.bkPalette) private var palette

    private static let rowHeight: CGFloat = 28

    private var contentHeight: CGFloat {
        CGFloat(choices.count) * Self.rowHeight
    }

    private var pickerHeight: CGFloat {
        min(contentHeight, max(Self.rowHeight, maxAvailableHeight))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: contentHeight > pickerHeight) {
                VStack(spacing: 0) {
                    ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                        HStack(spacing: 8) {
                            iconView(for: choice.icon)
                            Text(choice.name)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundColor(palette.textColor)
                            Text(choice.hint)
                                .font(.caption)
                                .lineLimit(1)
                                .foregroundColor(palette.mutedColor)
                            Spacer(minLength: 4)
                            AddressShortcutKeysLabel(key: Self.shortcutRowKey(choice.id))
                            if index == selection {
                                Image(systemName: "return").font(.caption).foregroundColor(palette.mutedColor)
                            }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: Self.rowHeight)
                        .background(index == selection ? palette.accentSoftColor : Color.clear)
                        .contentShape(Rectangle())
                        .onTapGesture { onChoose(index) }
                        .onHover { if $0 { selection = index } }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(index == selection ? [.isButton, .isSelected] : .isButton)
                        .id(index)
                    }
                }
            }
            .frame(height: pickerHeight)
            .onChange(of: selection) { _, newIndex in
                withAnimation(.easeInOut(duration: 0.1)) {
                    proxy.scrollTo(newIndex, anchor: nil)
                }
            }
        }
        .background(palette.cardColor)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(palette.border2Color, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .onHover(perform: onHover)
    }

    /// `/` 목록 행 id(`app-…`, `folder-…`, 사이트 id)를 단축키 표시 식별자로 바꾼다.
    private static func shortcutRowKey(_ id: String) -> String {
        if id == "directions" { return id }
        for kind in ["app", "folder"] where id.hasPrefix(kind + "-") {
            return kind + ":" + id.dropFirst(kind.count + 1)
        }
        return "service:" + id
    }

    @ViewBuilder
    private func iconView(for icon: SlashChoiceIcon) -> some View {
        switch icon {
        case .site(let homeURL):
            SiteFaviconView(homeURL: homeURL, size: 16)
        case .app(let appPath, let bundleIdentifier):
            if let nsImage = Self.resolvedAppIcon(appPath: appPath, bundleIdentifier: bundleIdentifier) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: "app")
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
            }
        case .symbol(let name):
            Image(systemName: name)
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        }
    }

    private static func resolvedAppIcon(appPath: String, bundleIdentifier: String) -> NSImage? {
        if !appPath.isEmpty, FileManager.default.fileExists(atPath: appPath) {
            return NSWorkspace.shared.icon(forFile: appPath)
        }
        if !bundleIdentifier.isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return nil
    }
}

private enum AddressContactsAffordanceState: Equatable {
    case none
    case optInPrompt
    case denied
    case restricted
    case loading
}

private struct AddressLocalAndSearchPicker: View {
    let query: String
    let localTargets: [AddressLocalTarget]
    let services: [AddressService]
    var contactsState: AddressContactsAffordanceState = .none
    var maxAvailableHeight: CGFloat = 340
    @Binding var selection: Int
    var showsSelection: Bool = true
    var allowHoverSelection: Bool = true
    let onHover: (Bool) -> Void
    let onChooseLocal: (AddressLocalTarget) -> Void
    let onChooseSearch: (String) -> Void
    let onEnableContacts: () -> Void
    let onOpenContactsPrivacy: () -> Void
    @Environment(\.bkPalette) private var palette
    @State private var hoveredIndex: Int?

    private static let localRowHeight: CGFloat = 42
    private static let searchRowHeight: CGFloat = 28
    private static let headerHeight: CGFloat = 20
    private static let dividerHeight: CGFloat = 9
    private static let contactsAffordanceHeight: CGFloat = 36
    private static let verticalPadding: CGFloat = 12
    private static let rowSpacing: CGFloat = 2

    private var estimatedContentHeight: CGFloat {
        var total = Self.verticalPadding
        if !localTargets.isEmpty {
            total += Self.headerHeight + Self.rowSpacing
            total += CGFloat(localTargets.count) * (Self.localRowHeight + Self.rowSpacing)
            if contactsState != .none || !services.isEmpty {
                total += Self.dividerHeight + Self.rowSpacing
            }
        }
        if contactsState != .none {
            total += Self.contactsAffordanceHeight + Self.rowSpacing
            if !services.isEmpty {
                total += Self.dividerHeight + Self.rowSpacing
            }
        }
        if !services.isEmpty {
            total += Self.headerHeight + Self.rowSpacing
            total += CGFloat(services.count) * (Self.searchRowHeight + Self.rowSpacing)
        }
        return total
    }

    private var pickerHeight: CGFloat {
        let cap = min(360, max(60, maxAvailableHeight))
        return min(estimatedContentHeight, cap)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: estimatedContentHeight > pickerHeight) {
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    Color.clear
                        .frame(height: 0)
                        .id("top-anchor")

                    if !localTargets.isEmpty {
                        Text("로컬 결과")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.top, 2)
                        ForEach(Array(localTargets.enumerated()), id: \.element.id) { index, target in
                            localRow(target, index: index)
                                .id("local-\(index)")
                        }
                        if contactsState != .none || !services.isEmpty {
                            Divider().padding(.vertical, 4)
                        }
                    }

                    if contactsState != .none {
                        contactsAffordanceRow
                        if !services.isEmpty {
                            Divider().padding(.vertical, 4)
                        }
                    }

                    if !services.isEmpty {
                        Text("추천 검색 · '\(query)'")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.top, 2)
                        ForEach(Array(services.enumerated()), id: \.element.id) { sIndex, service in
                            let index = localTargets.count + sIndex
                            searchRow(service, index: index)
                                .id("search-\(index)")
                        }
                    }
                }
                .padding(6)
            }
            .frame(height: pickerHeight)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(palette.cardColor)
                    .shadow(color: Color.black.opacity(0.18), radius: 8, y: 4)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(palette.borderColor, lineWidth: 1)
            )
            .onHover { hovering in
                onHover(hovering)
                if !hovering { hoveredIndex = nil }
            }
            .onChange(of: query) { _, _ in
                proxy.scrollTo("top-anchor", anchor: .top)
            }
            .onChange(of: selection) { _, newValue in
                if newValue < localTargets.count {
                    proxy.scrollTo("local-\(newValue)", anchor: .center)
                } else {
                    proxy.scrollTo("search-\(newValue)", anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var contactsAffordanceRow: some View {
        switch contactsState {
        case .none:
            EmptyView()
        case .optInPrompt:
            Button(action: onEnableContacts) {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.plus")
                        .foregroundColor(palette.accentColor)
                        .frame(width: 18, height: 18)
                    Text("연락처 검색 켜기")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(palette.textColor)
                    Spacer(minLength: 6)
                    Text("허용 요청")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(palette.accentSoftColor))
                        .foregroundColor(palette.accentColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color.opacity(0.6)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("연락처 검색 켜기")
        case .denied:
            Button(action: onOpenContactsPrivacy) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundColor(palette.warnColor)
                        .frame(width: 18, height: 18)
                    Text("연락처 접근이 꺼져 있습니다")
                        .font(.caption)
                        .foregroundColor(palette.textColor)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text("시스템 설정 열기")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(palette.surface2Color))
                        .foregroundColor(palette.accentColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("시스템 설정에서 연락처 접근 허용 열기")
        case .restricted:
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundColor(palette.warnColor)
                    .frame(width: 18, height: 18)
                Text("이 Mac에서 연락처 접근이 제한되어 있습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 18, height: 18)
                Text("연락처를 불러오는 중…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
    }

    private func isHighlighted(_ index: Int) -> Bool {
        if showsSelection && selection == index { return true }
        if allowHoverSelection && hoveredIndex == index { return true }
        return false
    }

    private static func shortcutRowKey(_ target: AddressLocalTarget) -> String? {
        switch target {
        case .appShortcut(let shortcut): return "app:" + shortcut.id
        case .folderShortcut(let folder): return "folder:" + folder.id
        case .service(let id, _, _): return "service:" + id
        default: return nil
        }
    }

    private func localRow(_ target: AddressLocalTarget, index: Int) -> some View {
        Button {
            onChooseLocal(target)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: target.systemImage)
                    .foregroundColor(palette.accentColor)
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(target.title)
                        .font(.subheadline)
                        .foregroundColor(palette.textColor)
                        .lineLimit(1)
                    Text(target.subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                if let key = Self.shortcutRowKey(target) {
                    AddressShortcutKeysLabel(key: key)
                }
                Text(target.badge)
                    .font(.caption2)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(palette.surface2Color))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, target.isSubordinate ? 22 : 8)
            .padding(.trailing, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHighlighted(index) ? palette.accentSoftColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredIndex = index
                if allowHoverSelection { selection = index }
            } else if hoveredIndex == index {
                hoveredIndex = nil
            }
        }
    }

    private func searchRow(_ service: AddressService, index: Int) -> some View {
        Button {
            onChooseSearch(service.id)
        } label: {
            HStack(spacing: 8) {
                SiteFaviconView(homeURL: service.homeURL, size: 16)
                Text(service.name)
                    .font(.subheadline)
                    .foregroundColor(palette.textColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
                AddressShortcutKeysLabel(key: "service:" + service.id)
                Text("검색")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHighlighted(index) ? palette.accentSoftColor : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredIndex = index
                if allowHoverSelection { selection = index }
            } else if hoveredIndex == index {
                hoveredIndex = nil
            }
        }
    }
}

// MARK: - 페이지에서 찾기 (⌘F)

/// 지금 보이는 탭의 WKWebView 기본 찾기(`find(_:configuration:)`)를 쓴다. 페이지 DOM·폼은 바꾸지 않고
/// 일치 부분을 선택 표시하며 그 자리로 스크롤한다. 찾기를 연 탭의 웹뷰에만 동작한다.
@MainActor
private final class PageFindController: ObservableObject {
    @Published private(set) var isPresented = false
    @Published private(set) var notFound = false
    /// 보이는 본문의 일치 총 건수와 현재 선택의 순서(1부터). 모르면 0.
    @Published private(set) var matchTotal = 0
    @Published private(set) var matchIndex = 0
    /// 값이 바뀔 때마다 검색칸에 포커스를 준다.
    @Published private(set) var focusRequest = 0
    private(set) var query = ""

    private weak var appModel: AppModel?
    private weak var target: WKWebView?
    private var monitor: Any?
    private var generation = 0

    func install(appModel: AppModel) {
        self.appModel = appModel
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let input = event
            let consumed = MainActor.assumeIsolated { self?.handle(input) ?? false }
            return consumed ? nil : event
        }
    }

    func uninstall() {
        close()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// 이 창에서 지금 실제로 보이는 웹 페이지. 홈·라운지·전체보기·다른 도구를 보는 중이면 nil.
    private var visibleWebView: WKWebView? {
        guard let appModel, appModel.selectedTab == .browser,
              !appModel.isTabOverviewPresented, !appModel.isLoungePresented else { return nil }
        if !appModel.isSatellite {
            guard UnifiedNavigationModel.shared.destination == .browser else { return nil }
            #if HTT_HOST
            guard HTDHostExport.shared.hostedToolID == nil else { return nil }
            #endif
        }
        let tab = appModel.displayedBrowser
        guard !tab.isShowingHome else { return nil }
        return tab.webView
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window = appModel?.browserWindow, event.window === window,
              window.isKeyWindow, window.attachedSheet == nil,
              let webView = visibleWebView, webView.window === window else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let responder = window.firstResponder as? NSView
        // 물리 F 키(keyCode 3)도 봐서 한글 자판에서도 동작한다.
        if flags == .command, event.keyCode == 3 || event.charactersIgnoringModifiers?.lowercased() == "f" {
            // 같은 창의 다른 웹 화면(비서 패널 등)에 포커스가 있으면 그쪽에 맡긴다.
            var view = responder
            while let current = view {
                if current is WKWebView && current !== webView { return false }
                view = current.superview
            }
            open(on: webView)
            return true
        }
        // 페이지에 포커스가 있을 때의 Esc. 검색칸의 Esc 는 검색칸이 처리한다.
        if isPresented, flags.isEmpty, event.keyCode == 53, responder?.isDescendant(of: webView) == true {
            close()
            return true
        }
        return false
    }

    private func open(on webView: WKWebView) {
        if target !== webView { close() }
        target = webView
        isPresented = true
        appModel?.rollingTabs.isFindPresented = true
        focusRequest += 1
    }

    func close() {
        guard isPresented else { return }
        generation += 1
        isPresented = false
        resetStatus()
        query = ""
        if let webView = target {
            webView.evaluateJavaScript("window.getSelection().removeAllRanges()", completionHandler: nil)
            // 검색칸에서 닫았고 같은 탭을 보고 있을 때만 페이지로 포커스를 돌린다.
            if let window = webView.window, window.firstResponder is NSTextView, visibleWebView === webView {
                window.makeFirstResponder(webView)
            }
        }
        target = nil
        appModel?.rollingTabs.isFindPresented = false
    }

    /// 검색어가 바뀌면 문서 처음부터 다시 찾는다.
    func updateQuery(_ text: String) {
        guard text != query else { return }
        query = text
        generation += 1
        resetStatus()
        let current = generation
        guard let webView = target, webView === visibleWebView else { close(); return }
        webView.evaluateJavaScript("window.getSelection().removeAllRanges()") { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == current else { return }
                self.search(backwards: false)
            }
        }
    }

    func search(backwards: Bool) {
        guard isPresented else { return }
        guard let webView = target, webView === visibleWebView else { close(); return }
        guard !query.isEmpty else { resetStatus(); return }
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        configuration.caseSensitive = false
        generation += 1
        let current = generation
        webView.find(query, configuration: configuration) { [weak self, weak webView] result in
            MainActor.assumeIsolated {
                guard let self, let webView, self.generation == current,
                      self.target === webView, self.visibleWebView === webView else { return }
                self.notFound = !result.matchFound
                if result.matchFound {
                    self.countMatches(in: webView, generation: current)
                } else {
                    self.matchTotal = 0
                    self.matchIndex = 0
                }
            }
        }
    }

    private func resetStatus() {
        notFound = false
        matchTotal = 0
        matchIndex = 0
    }

    /// 격리된 content world 에서 읽기만 한다. 검색어는 스크립트에 이어 붙이지 않고 인자로 넘긴다.
    private func countMatches(in webView: WKWebView, generation current: Int) {
        webView.callAsyncJavaScript(Self.countScript, arguments: ["query": query],
                                    in: nil, in: .defaultClient) { [weak self, weak webView] result in
            let values = (try? result.get()) as? [Int]
            MainActor.assumeIsolated {
                guard let self, let webView, self.generation == current,
                      self.target === webView, self.visibleWebView === webView else { return }
                self.matchTotal = values?.first ?? 0
                self.matchIndex = values?.last ?? 0
            }
        }
    }

    /// `[총 건수, 현재 순서]` 를 돌려준다. 화면에 그려지는 텍스트만 이어 붙여 일반 문자열로(대소문자 무시) 센다.
    /// 다른 출처의 iframe 은 읽을 수 없어 세지 않는다.
    private static let countScript = #"""
    let text = "";
    const nodes = [], offsets = [], selections = [];
    const skipped = new Set(["HEAD", "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "TEXTAREA", "SELECT"]);
    const push = (ch, node, offset) => { text += ch; nodes.push(node); offsets.push(offset); };
    const boundary = () => { if (text && !text.endsWith("\n")) push("\n", null, 0); };
    const addSelection = doc => {
        const selection = doc.defaultView.getSelection();
        if (selection && selection.rangeCount && !selection.isCollapsed) selections.push(selection.getRangeAt(0));
    };
    const addText = node => {
        const parent = node.parentElement || node.getRootNode().host;
        if (!parent) return;
        const style = node.ownerDocument.defaultView.getComputedStyle(parent);
        if (style.visibility !== "visible") return;
        const range = node.ownerDocument.createRange();
        range.selectNodeContents(node);
        if (!range.getClientRects().length) return;
        const preserve = style.whiteSpace.startsWith("pre") || style.whiteSpace === "break-spaces";
        const data = node.data;
        for (let i = 0; i < data.length; i++) {
            let ch = data[i];
            if (ch === "\u00a0") ch = " ";
            else if (!preserve && /[ \t\r\n\f]/.test(ch)) {
                if (text.endsWith(" ") || text.endsWith("\n")) continue;
                ch = " ";
            }
            push(ch, node, i);
        }
    };
    const walk = node => {
        if (node.nodeType === 3) { addText(node); return; }
        if (node.nodeType === 11) { node.childNodes.forEach(walk); return; }
        if (node.nodeType !== 1 || skipped.has(node.tagName.toUpperCase())) return;
        const style = node.ownerDocument.defaultView.getComputedStyle(node);
        if (style.display === "none" || style.opacity === "0" || style.contentVisibility === "hidden") return;
        const block = node.tagName === "BR" || !(style.display.startsWith("inline ") || style.display === "inline"
            || style.display === "contents" || style.display.startsWith("ruby"));
        if (block) boundary();
        if (node.tagName === "IFRAME" || node.tagName === "FRAME") {
            boundary();
            const doc = node.contentDocument;
            if (doc && doc.documentElement) { addSelection(doc); walk(doc.documentElement); }
            boundary();
        } else if (node.shadowRoot) {
            walk(node.shadowRoot);
        } else if (node.tagName === "SLOT" && node.assignedNodes().length) {
            node.assignedNodes().forEach(walk);
        } else {
            node.childNodes.forEach(walk);
        }
        if (block) boundary();
    };
    if (!document.documentElement) return [0, 0];
    addSelection(document);
    walk(document.documentElement);

    const literal = query.replace(/\u00a0/g, " ").replace(/[.*+?^${}()|[\]\\\/]/g, "\\$&");
    const pattern = new RegExp(literal, "giu");
    let total = 0, current = 0, match;
    while ((match = pattern.exec(text)) !== null) {
        total += 1;
        if (current) continue;
        const start = match.index, end = start + match[0].length - 1;
        if (!nodes[start] || !nodes[end] || nodes[start].ownerDocument !== nodes[end].ownerDocument) continue;
        const range = nodes[start].ownerDocument.createRange();
        range.setStart(nodes[start], offsets[start]);
        range.setEnd(nodes[end], offsets[end] + 1);
        for (const selected of selections) {
            if (selected.startContainer.getRootNode() !== range.startContainer.getRootNode()) continue;
            if (range.compareBoundaryPoints(Range.START_TO_END, selected) > 0
                && range.compareBoundaryPoints(Range.END_TO_START, selected) < 0) current = total;
        }
    }
    return [total, current];
    """#
}

/// 탭·페이지가 바뀌거나 페이지가 가려지면 찾기를 닫는다. 본문 `body` 의 타입 검사 부담을 늘리지 않도록 분리했다.
private struct PageFindLifecycle: ViewModifier {
    let find: PageFindController
    @ObservedObject var appModel: AppModel
    @ObservedObject var model: LoginBrowserModel
    let isEnabled: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { if isEnabled { find.install(appModel: appModel) } }
            .onDisappear { find.uninstall() }
            .onChange(of: isEnabled) { _, enabled in
                if enabled { find.install(appModel: appModel) } else { find.uninstall() }
            }
            .onChange(of: model.tabID) { _, _ in find.close() }
            .onChange(of: model.currentURL) { _, _ in find.close() }
            .onChange(of: model.isLoading) { _, loading in if loading { find.close() } }
            .onChange(of: model.isShowingHome) { _, _ in find.close() }
            .onChange(of: appModel.selectedTab) { _, _ in find.close() }
            .onChange(of: appModel.isLoungePresented) { _, _ in find.close() }
            .onChange(of: appModel.isTabOverviewPresented) { _, _ in find.close() }
    }
}

private struct PageFindBar: View {
    @ObservedObject var find: PageFindController

    private var status: String {
        if find.notFound { return "일치 없음" }
        guard find.matchTotal > 0 else { return "" }
        return find.matchIndex > 0 ? "\(find.matchIndex) / \(find.matchTotal)" : "총 \(find.matchTotal)건"
    }

    var body: some View {
        // 검색 묶음 전체를 가운데에 둔다. 좁은 창에서는 검색칸만 줄어든다.
        HStack(spacing: 6) {
            PageFindField(find: find, focusRequest: find.focusRequest)
                .frame(minWidth: 40, idealWidth: 220, maxWidth: 220)
            Text(status)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
                .frame(minWidth: 56)
                .accessibilityHidden(status.isEmpty)
            Button { find.search(backwards: true) } label: { Image(systemName: "chevron.up") }
                .help("이전 일치 (Shift+Enter)")
                .accessibilityLabel("이전 일치")
            Button { find.search(backwards: false) } label: { Image(systemName: "chevron.down") }
                .help("다음 일치 (Enter)")
                .accessibilityLabel("다음 일치")
            Button { find.close() } label: { Image(systemName: "xmark") }
                .help("찾기 닫기 (Esc)")
                .accessibilityLabel("찾기 닫기")
        }
        .controlSize(.small)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

/// 한글 조합 중에도 입력을 받고 Enter·Shift+Enter·Esc 를 구분하는 AppKit 검색칸.
private struct PageFindField: NSViewRepresentable {
    let find: PageFindController
    let focusRequest: Int

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let find: PageFindController
        var handledFocusRequest = 0
        init(find: PageFindController) { self.find = find }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let text = field.stringValue
            MainActor.assumeIsolated { find.updateQuery(text) }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            MainActor.assumeIsolated {
                if selector == #selector(NSResponder.insertNewline(_:)) {
                    let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
                    find.search(backwards: backwards)
                    return true
                }
                if selector == #selector(NSResponder.cancelOperation(_:)) {
                    find.close()
                    return true
                }
                return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(find: find) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "페이지에서 찾기"
        field.bezelStyle = .roundedBezel
        field.delegate = context.coordinator
        field.setAccessibilityLabel("페이지에서 찾기")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        guard context.coordinator.handledFocusRequest != focusRequest else { return }
        context.coordinator.handledFocusRequest = focusRequest
        // 창에 붙은 다음에 포커스를 준다.
        let input = field
        DispatchQueue.main.async {
            MainActor.assumeIsolated { input.selectText(nil) }
        }
    }
}
