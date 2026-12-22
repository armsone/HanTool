import AppKit
import SwiftUI
import WebKit
import Charts
import Combine
import Security

private struct LoungeSalesPoint: Identifiable, Codable, Equatable {
    let date: Date
    let amount: Double
    var id: Date { date }
}

/// 한통 매출을 보이거나 요청해도 되는 조건의 단일 판단.
/// 저장된 연결 값이 아니라, 이번 실행에서 놀이터 서버가 확인한 현재 세션(계정 식별값 포함)과
/// 라운지가 같은 계정으로 읽은 로그인(기존 라운지 계정 확인)이 모두 맞을 때만 true 이다.
/// 한통(HTOMS) 로그인과 그쪽 권한·자료 출처는 이 판단과 별개이며 그대로 둔다.
@MainActor
enum LoungeSalesAccess {
    nonisolated static let salesURL = URL(string: "https://htoms.cafe24.com/data-calendar")!

    static func isAllowed(playground: HanstreePlaygroundStore, lounge: LoungeStore?) -> Bool {
        guard playground.isConnected, let key = playground.accountKey,
              let lounge, lounge.session == .signedIn, lounge.account?.key == key else { return false }
        return true
    }

    static func isAllowed(appModel: AppModel) -> Bool {
        isAllowed(playground: HanstreePlaygroundStore.shared, lounge: appModel.lounge)
    }
}

/// Reads only daily and monthly totals from the owner's authenticated HTOMS session.
/// Sales data stays in this Mac app and is never sent to another service.
/// 요청과 결과(캐시 포함)는 `LoungeSalesAccess` 가 허용하는 동안, 그리고 요청 직전에 놀이터 서버가 현재 세션을
/// 다시 확인해 준 뒤에만 존재한다. 만료·재로그인·계정 변경이 확인되면 즉시 비운다.
@MainActor
private final class LoungeSalesStore: NSObject, ObservableObject, WKNavigationDelegate {
    static let shared = LoungeSalesStore()

    @Published private(set) var weekPoints: [LoungeSalesPoint] = []
    @Published private(set) var monthPoints: [LoungeSalesPoint] = []
    @Published private(set) var yearPoints: [LoungeSalesPoint] = []
    @Published private(set) var month: Date?
    @Published private(set) var todayAmount: Double?
    @Published private(set) var monthTotal: Double?
    @Published private(set) var yearTotal: Double?
    @Published private(set) var monthTarget: Double?
    @Published private(set) var yearTarget: Double?
    @Published private(set) var connected = false
    @Published private(set) var hasYearData = false
    @Published private(set) var needsLogin = false
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    @Published private(set) var dailyLoading = false
    @Published private(set) var monthlyLoading = false
    @Published private(set) var dailyFailed = false
    @Published private(set) var monthlyFailed = false
    @Published private(set) var cachedSnapshotDate: Date?

    @Published private(set) var webView: WKWebView?
    private var scrapeGeneration = 0
    private var sessionIsClearing = false
    private weak var observedSession: SessionManager?
    private var sessionClearingCancellable: AnyCancellable?
    private let salesURL = LoungeSalesAccess.salesURL

    // 놀이터 세션 확인에 묶는 상태
    private weak var gateAppModel: AppModel?
    private var playgroundCancellable: AnyCancellable?
    private var loungeCancellable: AnyCancellable?
    private var observedLoungeID: ObjectIdentifier?
    private var confirmTask: Task<Void, Never>?
    private var confirmToken: UUID?
    /// 지금 보이는 결과를 읽을 때의 놀이터 세션 번호. 달라지면(만료·재로그인·계정 변경) 결과를 버린다.
    private var dataSessionRevision: Int?
    private weak var activeSourceWebView: WKWebView?
    private weak var activeSourceStore: WKWebsiteDataStore?

    // 직전 메모리 캐시 및 현재 표시·갱신 상태
    private struct CachedSalesSnapshot {
        let accountKey: String
        let sessionRevision: Int
        let htomsSessionID: String
        let dataStoreID: ObjectIdentifier
        let fetchedAt: Date
        let weekPoints: [LoungeSalesPoint]
        let monthPoints: [LoungeSalesPoint]
        let yearPoints: [LoungeSalesPoint]
        let month: Date?
        let todayAmount: Double?
        let monthTotal: Double?
        let yearTotal: Double?
        let hasYearData: Bool
        let dailyMonthTotal: Double?
        let parsedMonthly: [String: Double]?
        let parsedTargets: [String: Double]?
    }

    private struct PersistedSalesSnapshot: Codable {
        let accountKey: String
        let htomsSessionID: String
        let fetchedAt: Date
        let weekPoints: [LoungeSalesPoint]
        let monthPoints: [LoungeSalesPoint]
        let yearPoints: [LoungeSalesPoint]
        let month: Date?
        let todayAmount: Double?
        let monthTotal: Double?
        let yearTotal: Double?
        let hasYearData: Bool
        let dailyMonthTotal: Double?
        let parsedMonthly: [String: Double]?
        let parsedTargets: [String: Double]?
    }

    private static let keychainService = "com.hanstree.hantool.lounge-private-sales"
    private static let keychainAccount = "latest-sales-snapshot"
    private static let maxPersistedSnapshotBytes = 64 * 1024

    private struct ConfirmedPlaygroundSession {
        let accountKey: String
        let sessionRevision: Int
    }

    private var cachedSnapshot: CachedSalesSnapshot?
    private var confirmedSession: ConfirmedPlaygroundSession?
    private var canTreatSignedOutAsConfirmed = false
    private var displayedAccountKey: String?
    private var displayedSessionRevision: Int?
    private var displayedDataStoreID: ObjectIdentifier?
    private var activeHTOMSSessionID: String?
    private var dailySessionID: String?
    private var monthlySessionID: String?
    private var targetSessionID: String?
    private var activeAppearanceToken: UUID?
    private var appearanceHTOMSVerified = false
    private var verifyingHTOMSSession = false
    private var hasFreshDailyData = false
    private var hasFreshMonthlyData = false
    private var hasFreshTargetData = false

    /// 같은 화면을 다시 열었을 때 이미 읽어 둔 숫자를 얼마 동안 다시 받지 않을지.
    /// 세션 확인 자체는 계속하지만, 일별·월별·목표 조회 전체를 반복하지 않는다.
    private let dataRefreshInterval: TimeInterval = 10 * 60
    private var dailyRefreshedAt: Date?
    private var monthlyRefreshedAt: Date?
    private var targetRefreshedAt: Date?

    // 일별/월별/목표 독립 요청 및 부분 결과 병합 상태
    private var awaitingNavigation = false
    private var pendingFetchDaily = false
    private var pendingFetchMonthly = false
    private var pendingFetchTarget = false
    private var targetLoading = false
    private var targetFailed = false
    private var dailyMonthTotal: Double?
    private var parsedMonthly: [String: Double]?
    private var parsedTargets: [String: Double]?

    private var dailyLoaded: Bool { dailyMonthTotal != nil }
    private var monthlyLoaded: Bool { parsedMonthly != nil }
    var hasPartialFailure: Bool { dailyFailed || monthlyFailed }
    var cachedReferenceDate: Date? {
        guard let date = cachedSnapshotDate, !hasFreshDailyData || !hasFreshMonthlyData else { return nil }
        return date
    }

    private enum SalesEndpoint {
        case daily
        case monthly
        case target

        var path: String {
            switch self {
            case .daily: "/api/data-view/sales-chart-data/30"
            case .monthly: "/api/dynamic-crud/v_monthly_sales_amount/all"
            case .target: "/api/data-view/sales-target/\(LoungeSalesStore.koreanCurrentYear())"
            }
        }
    }

    private override init() { super.init() }

    private var accessAllowed: Bool {
        guard let appModel = gateAppModel else { return false }
        return LoungeSalesAccess.isAllowed(appModel: appModel)
    }

    /// 마지막 성공 조회가 아직 유효한지를 본다. 실패·중단된 요청은 시각을 남기지 않으므로
    /// 자동으로 만료된 것으로 취급한다.
    private func isDataFresh(_ timestamp: Date?, now: Date = Date()) -> Bool {
        guard let timestamp else { return false }
        let age = now.timeIntervalSince(timestamp)
        return age >= 0 && age < dataRefreshInterval
    }

    /// 창이 다시 열렸을 때 지금 보여 줄 수 있는지. 이미 검증·표시된 숫자를 같은
    /// 인증 계정·세션 안에서 그대로 이어 쓰는 경우이며, 인증 검증 자체를 생략하는 것은 아니다.
    /// 이 검사는 이번 화면의 출현 검증(`appearanceHTOMSVerified`)과 별개로, 첫 body에도
    /// 이미 표시된 값이 남아 있는지를 판단한다. 표시 후 다시 열리면 `viewAppeared`가
    /// 하던 것처럼 세션 확인과 필요한 재조회를 그대로 이어서 수행한다.
    func canResumeDisplayedSales(for appModel: AppModel) -> Bool {
        guard connected,
              displayedAccountKey != nil,
              LoungeSalesAccess.isAllowed(appModel: appModel),
              !appModel.session.isClearing else { return false }
        let playground = HanstreePlaygroundStore.shared
        return displayedAccountKey == playground.accountKey
            && displayedSessionRevision == playground.sessionRevision
    }

    func connect(appModel: AppModel, presentLogin: Bool = false) {
        observeSessionClearing(appModel)
        observeAccess(appModel)
        // 놀이터 세션이 확인되어 있지 않으면 한통 매출 요청도, 남은 결과도 없다.
        guard LoungeSalesAccess.isAllowed(appModel: appModel) else {
            deletePersistedSnapshotIfConfirmedSessionEnded(appModel: appModel)
            revoke()
            return
        }
        if appModel.session.isClearing {
            sessionClearingChanged(true, appModel: appModel)
            return
        }
        // 이미 진행 중인 세션 확인이나 요청이 있으면 새 요청을 만들지 않는다.
        // 로그인 화면을 다시 여는 명시적 요청은 예외로 둔다.
        guard confirmTask == nil || presentLogin else { return }
        guard !loading || presentLogin else { return }
        // 요청 직전에 놀이터 서버가 지금 이 계정의 세션을 확인해 줄 때만 시작한다(저장값·이전 결과는 쓰지 않는다).
        confirmAndRun(appModel: appModel) { [weak self] appModel in
            self?.performConnect(appModel: appModel, presentLogin: presentLogin)
        }
    }

    private func confirmAndRun(appModel: AppModel, onConfirmed: @escaping @MainActor (AppModel) -> Void) {
        let token = UUID()
        confirmToken = token
        confirmTask?.cancel()
        confirmTask = Task { @MainActor [weak self, weak appModel] in
            let confirmedKey = await HanstreePlaygroundStore.shared.confirmCurrentSession()
            guard let self, self.confirmToken == token else { return }
            self.confirmTask = nil
            self.confirmToken = nil
            guard !Task.isCancelled else {
                self.syncStatus()
                return
            }
            guard let appModel, let confirmedKey,
                  LoungeSalesAccess.isAllowed(appModel: appModel),
                  HanstreePlaygroundStore.shared.accountKey == confirmedKey else {
                // 서버가 현재 세션을 확인해 주지 않았다: 요청 없이 비우고, 보이는 동안에는 읽지 못했다고만 알린다.
                self.revoke()
                self.failed = true
                return
            }
            onConfirmed(appModel)
        }
        syncStatus()
    }

    private func recordConfirmedAccessIfAllowed(_ appModel: AppModel) {
        if let lounge = appModel.lounge, lounge.session != .signedOut {
            canTreatSignedOutAsConfirmed = true
        }
        guard LoungeSalesAccess.isAllowed(appModel: appModel),
              let accountKey = HanstreePlaygroundStore.shared.accountKey else { return }
        confirmedSession = ConfirmedPlaygroundSession(
            accountKey: accountKey,
            sessionRevision: HanstreePlaygroundStore.shared.sessionRevision
        )
        canTreatSignedOutAsConfirmed = true
    }

    private func deletePersistedSnapshotIfConfirmedSessionEnded(appModel: AppModel?) {
        if appModel?.lounge?.session == .signedOut {
            if canTreatSignedOutAsConfirmed || confirmedSession != nil {
                Self.deletePersistedSnapshot()
                confirmedSession = nil
                canTreatSignedOutAsConfirmed = false
            }
            return
        }
        if let lounge = appModel?.lounge, lounge.session != .signedOut {
            canTreatSignedOutAsConfirmed = true
        }
        guard let confirmed = confirmedSession else { return }
        let playground = HanstreePlaygroundStore.shared
        let centralEndedOrChanged = !playground.isConnected
            || playground.accountKey != confirmed.accountKey
            || playground.sessionRevision != confirmed.sessionRevision
        var loungeAccountChanged = false
        if let loungeKey = appModel?.lounge?.account?.key, loungeKey != confirmed.accountKey {
            loungeAccountChanged = true
        }
        if centralEndedOrChanged || loungeAccountChanged {
            Self.deletePersistedSnapshot()
            confirmedSession = nil
        }
    }

    /// 놀이터 세션 또는 라운지 계정이 달라지는 즉시 한통 매출을 숨기고 결과를 비운다.
    private func observeAccess(_ appModel: AppModel) {
        gateAppModel = appModel
        recordConfirmedAccessIfAllowed(appModel)
        if playgroundCancellable == nil {
            let playground = HanstreePlaygroundStore.shared
            playgroundCancellable = Publishers.CombineLatest3(playground.$isConnected, playground.$accountKey, playground.$sessionRevision)
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _, _, _ in
                    MainActor.assumeIsolated { self?.accessMayHaveChanged() }
                }
        }
        if let lounge = appModel.lounge, observedLoungeID != ObjectIdentifier(lounge) {
            observedLoungeID = ObjectIdentifier(lounge)
            loungeCancellable = lounge.$session.combineLatest(lounge.$account)
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] _, _ in
                    MainActor.assumeIsolated { self?.accessMayHaveChanged() }
                }
        }
    }

    private func accessMayHaveChanged() {
        guard accessAllowed else {
            deletePersistedSnapshotIfConfirmedSessionEnded(appModel: gateAppModel)
            revoke()
            return
        }
        if let confirmed = confirmedSession {
            let playground = HanstreePlaygroundStore.shared
            if playground.accountKey != confirmed.accountKey || playground.sessionRevision != confirmed.sessionRevision {
                Self.deletePersistedSnapshot()
                confirmedSession = nil
            }
        }
        if let appModel = gateAppModel {
            recordConfirmedAccessIfAllowed(appModel)
        }
        // 계속 허용되더라도 다른 세션·계정으로 바뀌었다면 이전 결과는 버리고 새로 확인한 뒤 다시 읽는다.
        if let read = dataSessionRevision, read != HanstreePlaygroundStore.shared.sessionRevision, let appModel = gateAppModel {
            revoke()
            connect(appModel: appModel)
        }
    }

    private func resetFetchState(stopWebView: Bool) {
        scrapeGeneration += 1
        activeSourceWebView = nil
        activeSourceStore = nil
        activeHTOMSSessionID = nil
        verifyingHTOMSSession = false
        awaitingNavigation = false
        pendingFetchDaily = false
        pendingFetchMonthly = false
        pendingFetchTarget = false
        dailyLoading = false
        monthlyLoading = false
        targetLoading = false
        dailyFailed = false
        monthlyFailed = false
        targetFailed = false
        if stopWebView {
            webView?.stopLoading()
            webView = nil
        }
    }

    /// 요청을 멈추고 화면·메모리의 한통 매출 결과를 모두 비운다. 한통(HTOMS) 로그인 자체는 건드리지 않는다.
    private func revoke() {
        confirmTask?.cancel()
        confirmTask = nil
        confirmToken = nil
        appearanceHTOMSVerified = false
        dataSessionRevision = nil
        resetFetchState(stopWebView: true)
        discardCachedSales()
        clearDisplayedSales()
        month = nil
        loading = false
        needsLogin = false
        failed = false
    }

    private func performConnect(appModel: AppModel, presentLogin: Bool) {
        guard !appModel.session.isClearing else {
            syncStatus()
            return
        }
        recordConfirmedAccessIfAllowed(appModel)
        let accountKey = HanstreePlaygroundStore.shared.accountKey
        let sessionRevision = HanstreePlaygroundStore.shared.sessionRevision
        dataSessionRevision = sessionRevision
        guard let dataStore = salesDataStore(appModel: appModel) else {
            scrapeGeneration += 1
            discardCachedSales()
            clearDisplayedSales()
            month = nil
            activeSourceWebView = nil
            activeSourceStore = nil
            activeHTOMSSessionID = nil
            verifyingHTOMSSession = false
            dailyFailed = !presentLogin
            monthlyFailed = !presentLogin
            failed = presentLogin
            syncStatus()
            return
        }
        let dataStoreID = ObjectIdentifier(dataStore)
        if presentLogin {
            appearanceHTOMSVerified = false
            resetFetchState(stopWebView: true)
            needsLogin = false
            failed = false
            discardCachedSales()
            clearDisplayedSales()
            month = nil
            syncStatus()
            openSalesCalendarTab(appModel: appModel, dataStore: dataStore)
            return
        }
        let matchesDisplayedIdentity = displayedAccountKey == accountKey
            && displayedSessionRevision == sessionRevision
            && displayedDataStoreID == dataStoreID
        if !matchesDisplayedIdentity {
            clearDisplayedSales()
            month = nil
        }
        if let cachedSnapshot,
           !(cachedSnapshot.accountKey == accountKey
             && cachedSnapshot.sessionRevision == sessionRevision
             && cachedSnapshot.dataStoreID == dataStoreID) {
            discardCachedSales()
        }
        // 창이 열려 있는 동안에는 마지막 성공 조회 시각을 기준으로 부분 재조회만 한다.
        // 10분이 지나지 않은 항목은 새 요청을 보내지 않고, 화면의 기존 숫자를 그대로 쓴다.
        let now = Date()
        let refreshDaily = dailyFailed || !dailyLoaded || !isDataFresh(dailyRefreshedAt, now: now)
        let refreshMonthly = monthlyFailed || !monthlyLoaded || !isDataFresh(monthlyRefreshedAt, now: now)
        let refreshTarget = targetFailed || parsedTargets == nil || !isDataFresh(targetRefreshedAt, now: now)
        let fetchDaily = refreshDaily
        let fetchMonthly = refreshMonthly
        let fetchTarget = refreshTarget
        if !refreshDaily, !refreshMonthly, !refreshTarget {
            // 이미 검증되어 표시 중인 숫자다. 상태를 초기화하거나 화면을 다시 그리지 않는다.
            syncStatus()
            return
        }
        activeHTOMSSessionID = nil
        verifyingHTOMSSession = false
        hasFreshDailyData = false
        hasFreshMonthlyData = false
        hasFreshTargetData = false
        needsLogin = false
        failed = false
        dailyFailed = false
        monthlyFailed = false
        targetFailed = false
        awaitingNavigation = false
        pendingFetchDaily = false
        pendingFetchMonthly = false
        pendingFetchTarget = false
        dailyLoading = false
        monthlyLoading = false
        targetLoading = false
        scrapeGeneration += 1
        let generation = scrapeGeneration

        if let source = existingSourceTab(appModel: appModel, dataStore: dataStore) {
            if let sourceView = source.webView {
                verifyHTOMSSessionAndStartFetches(in: sourceView, generation: generation,
                                                   fetchDaily: fetchDaily, fetchMonthly: fetchMonthly, fetchTarget: fetchTarget)
            } else {
                activeSourceWebView = nil
                activeSourceStore = nil
                dailyFailed = fetchDaily
                monthlyFailed = fetchMonthly
                targetFailed = fetchTarget
                syncStatus()
            }
            return
        }
        guard let view = makeWebView(dataStore: dataStore) else {
            activeSourceWebView = nil
            activeSourceStore = nil
            dailyFailed = fetchDaily
            monthlyFailed = fetchMonthly
            targetFailed = fetchTarget
            syncStatus()
            return
        }
        if view.url == nil {
            activeSourceWebView = view
            activeSourceStore = dataStore
            pendingFetchDaily = fetchDaily
            pendingFetchMonthly = fetchMonthly
            pendingFetchTarget = fetchTarget
            awaitingNavigation = true
            syncStatus()
            view.load(URLRequest(url: salesURL))
        } else {
            verifyHTOMSSessionAndStartFetches(in: view, generation: generation,
                                               fetchDaily: fetchDaily, fetchMonthly: fetchMonthly, fetchTarget: fetchTarget)
        }
    }

    private func existingSourceTab(appModel: AppModel, dataStore: WKWebsiteDataStore) -> LoginBrowserModel? {
        appModel.allBrowserTabs
            .sorted { left, right in
                let leftPreferred = left.isCurrentActiveBrowser || left.webView?.url?.path == "/data-calendar"
                let rightPreferred = right.isCurrentActiveBrowser || right.webView?.url?.path == "/data-calendar"
                return leftPreferred && !rightPreferred
            }
            .filter { Self.isExactSalesOrigin($0.webView?.url) }
            .first { $0.webView?.configuration.websiteDataStore === dataStore }
    }

    private func reusableCalendarTab(in appModel: AppModel, dataStore: WKWebsiteDataStore) -> LoginBrowserModel? {
        appModel.tabs
            .filter { tab in
                if let webView = tab.webView {
                    guard webView.configuration.websiteDataStore === dataStore,
                          let url = webView.url, url.host == salesURL.host else { return false }
                    return url.path == salesURL.path || url.path.localizedCaseInsensitiveContains("login")
                }
                guard let url = tab.currentURL, url.host == salesURL.host else { return false }
                return url.path == salesURL.path
            }
            .sorted { left, right in
                let leftCalendar = (left.webView?.url ?? left.currentURL)?.path == salesURL.path
                let rightCalendar = (right.webView?.url ?? right.currentURL)?.path == salesURL.path
                if leftCalendar != rightCalendar { return leftCalendar }
                return left.isCurrentActiveBrowser && !right.isCurrentActiveBrowser
            }
            .first
    }

    private func openSalesCalendarTab(appModel: AppModel, dataStore: WKWebsiteDataStore) {
        if let existing = reusableCalendarTab(in: appModel, dataStore: dataStore) {
            appModel.selectedTab = .browser
            appModel.selectTab(existing.tabID)
            return
        }
        let result = appModel.openExternalURLs([salesURL.absoluteString])
        if result.opened == 0 {
            failed = true
        }
    }

    func sessionClearingChanged(_ isClearing: Bool, appModel: AppModel) {
        sessionIsClearing = isClearing
        guard !isClearing else {
            confirmTask?.cancel()
            confirmTask = nil
            confirmToken = nil
            appearanceHTOMSVerified = false
            resetFetchState(stopWebView: false)
            Self.deletePersistedSnapshot()
            discardCachedSales()
            clearDisplayedSales()
            loading = false
            needsLogin = false
            failed = true
            return
        }
        connect(appModel: appModel)
    }

    private func observeSessionClearing(_ appModel: AppModel) {
        guard observedSession !== appModel.session else { return }
        observedSession = appModel.session
        sessionClearingCancellable = appModel.session.$isClearing
            .dropFirst()
            .sink { [weak self, weak appModel] isClearing in
                Task { @MainActor [weak self, weak appModel] in
                    guard let self, let appModel else { return }
                    self.sessionClearingChanged(isClearing, appModel: appModel)
                }
            }
    }

    private func discardCachedSales() {
        cachedSnapshot = nil
    }

    private func clearDisplayedSales() {
        connected = false
        weekPoints = []
        monthPoints = []
        yearPoints = []
        todayAmount = nil
        monthTotal = nil
        yearTotal = nil
        monthTarget = nil
        yearTarget = nil
        hasYearData = false
        cachedSnapshotDate = nil
        dailyMonthTotal = nil
        parsedMonthly = nil
        parsedTargets = nil
        dailySessionID = nil
        monthlySessionID = nil
        targetSessionID = nil
        displayedAccountKey = nil
        displayedSessionRevision = nil
        displayedDataStoreID = nil
        hasFreshDailyData = false
        hasFreshMonthlyData = false
        hasFreshTargetData = false
        dailyRefreshedAt = nil
        monthlyRefreshedAt = nil
        targetRefreshedAt = nil
    }

    private func syncStatus() {
        let nextConnected = dailyLoaded || monthlyLoaded
        if connected != nextConnected { connected = nextConnected }
        let nextLoading = confirmTask != nil || awaitingNavigation || verifyingHTOMSSession || dailyLoading || monthlyLoading || targetLoading
        if loading != nextLoading { loading = nextLoading }
        let nextFailed = !connected && !needsLogin && !loading && (dailyFailed || monthlyFailed)
        if failed != nextFailed { failed = nextFailed }
    }

    func canDisplaySales(for appModel: AppModel, appearanceToken: UUID?) -> Bool {
        guard let appearanceToken,
              appearanceToken == activeAppearanceToken,
              appearanceHTOMSVerified,
              connected,
              !appModel.session.isClearing,
              LoungeSalesAccess.isAllowed(appModel: appModel) else { return false }
        let playground = HanstreePlaygroundStore.shared
        return displayedAccountKey == playground.accountKey
            && displayedSessionRevision == playground.sessionRevision
    }

    private func isCurrentSessionStore(_ candidate: WKWebsiteDataStore) -> Bool {
        if let current = observedSession?.dataStore, current === candidate { return true }
        if let current = observedSession?.alternateStore, current === candidate { return true }
        return false
    }

    private func salesDataStore(appModel: AppModel) -> WKWebsiteDataStore? {
        let route = appModel.route(forHost: salesURL.host)
        let helper = route == .assist ? appModel.prepareAssistRoute() : nil
        guard helper?.isReady != false else { return nil }
        let proxy = route == .assist ? helper?.webProxyConfiguration() : nil
        let mode = helper?.generation
        if appModel.isPrimaryRoute(route) {
            if let existing = appModel.session.dataStore { return existing }
            return appModel.session.ensureStore(proxy: proxy, generation: mode)
        }
        if let existing = appModel.session.alternateStore { return existing }
        return appModel.session.ensureAlternateStore(proxy: proxy, generation: mode)
    }

    private func makeWebView(dataStore: WKWebsiteDataStore) -> WKWebView? {
        if let webView, webView.configuration.websiteDataStore === dataStore { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        ScrollGestureWeb.prepare(configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        webView = view
        return view
    }

    func viewAppeared(token: UUID, appModel: AppModel) {
        activeAppearanceToken = token
        // 같은 계정에서 이미 검증되어 표시하던 숫자가 있으면 지우지 않고 즉시 다시 보여 준다.
        appearanceHTOMSVerified = canResumeDisplayedSales(for: appModel)
        loadIfNeeded(appModel: appModel)
    }

    func viewDisappeared(token: UUID?) {
        guard let token, token == activeAppearanceToken else { return }
        activeAppearanceToken = nil
        appearanceHTOMSVerified = false
        confirmTask?.cancel()
        confirmTask = nil
        confirmToken = nil
        // 네트워크 요청과 WebView만 내려놓고, 화면에 표시하던 숫자와 캐시는 보존한다.
        // 같은 계정의 창이 다시 열리면 먼저 보여 주고, 만료된 항목만 다시 읽는다.
        resetFetchState(stopWebView: true)
        loading = false
        needsLogin = false
        failed = false
    }

    func loadIfNeeded(appModel: AppModel) {
        let playground = HanstreePlaygroundStore.shared
        let allowed = LoungeSalesAccess.isAllowed(appModel: appModel)
        let identityMatches = displayedAccountKey == playground.accountKey
            && displayedSessionRevision == playground.sessionRevision
        if connected && (!allowed || !identityMatches) {
            revoke()
        } else if !allowed || !identityMatches {
            // 연결된 숫자가 없더라도 로그아웃·계정 변경의 결과가 남지 않게 한다.
            clearDisplayedSales()
            month = nil
        }
        guard !loading else { return }
        connect(appModel: appModel)
    }

    private func resolveSourceWebView(appModel: AppModel, dataStore: WKWebsiteDataStore) -> WKWebView? {
        if let tabView = existingSourceTab(appModel: appModel, dataStore: dataStore)?.webView {
            return tabView
        }
        if let webView, webView.configuration.websiteDataStore === dataStore, Self.isExactSalesOrigin(webView.url) {
            return webView
        }
        return nil
    }

    func retryFailed(appModel: AppModel) {
        observeSessionClearing(appModel)
        observeAccess(appModel)
        guard LoungeSalesAccess.isAllowed(appModel: appModel) else {
            deletePersistedSnapshotIfConfirmedSessionEnded(appModel: appModel)
            revoke()
            return
        }
        if appModel.session.isClearing {
            sessionClearingChanged(true, appModel: appModel)
            return
        }
        guard confirmTask == nil else { return }
        let needDaily = dailyFailed && !dailyLoading
        let needMonthly = monthlyFailed && !monthlyLoading
        let needTarget = targetFailed && !targetLoading
        guard needDaily || needMonthly || needTarget else {
            if !loading { connect(appModel: appModel) }
            return
        }
        let expectedGeneration = scrapeGeneration
        let expectedRevision = dataSessionRevision
        confirmAndRun(appModel: appModel) { [weak self] appModel in
            self?.performRetryFailed(appModel: appModel,
                                     expectedGeneration: expectedGeneration,
                                     expectedRevision: expectedRevision)
        }
    }

    private func performRetryFailed(appModel: AppModel, expectedGeneration: Int, expectedRevision: Int?) {
        guard !appModel.session.isClearing else {
            sessionClearingChanged(true, appModel: appModel)
            return
        }
        let needDaily = dailyFailed && !dailyLoading
        let needMonthly = monthlyFailed && !monthlyLoading
        let needTarget = targetFailed && !targetLoading
        guard needDaily || needMonthly || needTarget else {
            if !needsLogin && !loading && !(dailyLoaded && monthlyLoaded) {
                performConnect(appModel: appModel, presentLogin: false)
            } else {
                syncStatus()
            }
            return
        }
        if scrapeGeneration == expectedGeneration,
           let expectedRevision,
           expectedRevision == HanstreePlaygroundStore.shared.sessionRevision,
           let dataStore = salesDataStore(appModel: appModel),
           activeSourceStore === dataStore,
           let sourceView = resolveSourceWebView(appModel: appModel, dataStore: dataStore),
           sourceView === activeSourceWebView,
           sourceView.configuration.websiteDataStore === dataStore,
           Self.isExactSalesOrigin(sourceView.url),
           !sourceView.isLoading,
           !awaitingNavigation {
            verifyHTOMSSessionAndStartFetches(in: sourceView, generation: expectedGeneration,
                                               fetchDaily: needDaily, fetchMonthly: needMonthly, fetchTarget: needTarget)
            return
        }
        performConnect(appModel: appModel, presentLogin: false)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme == "https",
              let host = url.host,
              host == "cafe24.com" || host.hasSuffix(".cafe24.com") else {
            decisionHandler(.cancel)
            return
        }
        guard let session = observedSession else {
            decisionHandler(.cancel)
            return
        }
        let targetStore = webView.configuration.websiteDataStore
        Task { @MainActor [weak self, weak webView] in
            await session.restoreSessionCookiesIfNeeded(forHost: host, store: targetStore)
            guard let self, let webView, !self.sessionIsClearing,
                  self.isCurrentSessionStore(targetStore),
                  webView.configuration.websiteDataStore === targetStore else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, awaitingNavigation else { return }
        guard accessAllowed, dataSessionRevision == HanstreePlaygroundStore.shared.sessionRevision,
              !sessionIsClearing else { return }
        guard isCurrentSessionStore(webView.configuration.websiteDataStore),
              Self.isExactSalesOrigin(webView.url) else {
            handleNavigationFailure(webView)
            return
        }
        let fetchDaily = pendingFetchDaily
        let fetchMonthly = pendingFetchMonthly
        let fetchTarget = pendingFetchTarget
        awaitingNavigation = false
        pendingFetchDaily = false
        pendingFetchMonthly = false
        pendingFetchTarget = false
        guard fetchDaily || fetchMonthly || fetchTarget else {
            syncStatus()
            return
        }
        verifyHTOMSSessionAndStartFetches(in: webView, generation: scrapeGeneration,
                                           fetchDaily: fetchDaily, fetchMonthly: fetchMonthly, fetchTarget: fetchTarget)
    }

    private static let expectedSalesOrigin = "https://htoms.cafe24.com"

    private static func isExactSalesOrigin(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "htoms.cafe24.com",
              url.port == nil || url.port == 443 else { return false }
        return true
    }

    private static let htomsTokenHashJSSnippet = """
    if (window.location.origin !== '\(expectedSalesOrigin)') {
      return { wrongOrigin: true };
    }
    const token = (localStorage.getItem('keep-signed-in') === 'true'
      ? localStorage.getItem('token') : null) || sessionStorage.getItem('token');
    let tokenHash = null;
    if (token && globalThis.crypto && globalThis.crypto.subtle) {
      const digest = await globalThis.crypto.subtle.digest('SHA-256', new TextEncoder().encode(token));
      tokenHash = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('');
    }
    """

    private func fetchHTOMSSessionID(in source: WKWebView, completion: @escaping @MainActor (String?) -> Void) {
        guard Self.isExactSalesOrigin(source.url) else {
            completion(nil)
            return
        }
        let script = """
        \(Self.htomsTokenHashJSSnippet)
        return { wrongOrigin: false, tokenHash };
        """
        source.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
            Task { @MainActor in
                guard let payload = (try? result.get()) as? [String: Any],
                      payload["wrongOrigin"] as? Bool != true,
                      let tokenHash = payload["tokenHash"] as? String,
                      !tokenHash.isEmpty else {
                    completion(nil)
                    return
                }
                completion("token:\(tokenHash)")
            }
        }
    }

    private static var keychainQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }

    private static func loadPersistedSnapshot() -> PersistedSalesSnapshot? {
        var query = keychainQuery
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        guard data.count <= maxPersistedSnapshotBytes else {
            deletePersistedSnapshot()
            return nil
        }
        do {
            let snapshot = try JSONDecoder().decode(PersistedSalesSnapshot.self, from: data)
            guard !snapshot.accountKey.isEmpty,
                  !snapshot.htomsSessionID.isEmpty,
                  snapshot.weekPoints.count <= 31,
                  snapshot.monthPoints.count <= 62,
                  snapshot.yearPoints.count <= 24,
                  (snapshot.parsedMonthly?.count ?? 0) <= 60,
                  (snapshot.parsedTargets?.count ?? 0) <= 60 else {
                deletePersistedSnapshot()
                return nil
            }
            return snapshot
        } catch {
            deletePersistedSnapshot()
            return nil
        }
    }

    private static func savePersistedSnapshot(_ snapshot: PersistedSalesSnapshot) {
        guard !snapshot.accountKey.isEmpty,
              !snapshot.htomsSessionID.isEmpty,
              let data = try? JSONEncoder().encode(snapshot),
              data.count <= maxPersistedSnapshotBytes else {
            return
        }
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(keychainQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = keychainQuery
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            _ = SecItemAdd(addQuery as CFDictionary, nil)
        }
    }

    private static func deletePersistedSnapshot() {
        _ = SecItemDelete(keychainQuery as CFDictionary)
    }

    private func restoreCachedSales(_ snapshot: CachedSalesSnapshot) {
        let now = Date()
        let calendar = Self.koreanCalendar()
        let isSameDay = calendar.isDate(snapshot.fetchedAt, inSameDayAs: now)
        let isSameMonth = calendar.isDate(snapshot.fetchedAt, equalTo: now, toGranularity: .month)
        let isSameYear = calendar.isDate(snapshot.fetchedAt, equalTo: now, toGranularity: .year)

        weekPoints = snapshot.weekPoints
        monthPoints = snapshot.monthPoints
        yearPoints = snapshot.yearPoints
        month = isSameMonth ? snapshot.month : nil
        todayAmount = isSameDay ? snapshot.todayAmount : nil
        monthTotal = isSameMonth ? snapshot.monthTotal : nil
        yearTotal = isSameYear ? snapshot.yearTotal : nil
        hasYearData = snapshot.hasYearData
        cachedSnapshotDate = snapshot.fetchedAt
        dailyMonthTotal = isSameMonth ? snapshot.dailyMonthTotal : nil
        parsedMonthly = snapshot.parsedMonthly
        parsedTargets = snapshot.parsedTargets
        dailySessionID = (isSameMonth && snapshot.dailyMonthTotal != nil) ? snapshot.htomsSessionID : nil
        monthlySessionID = snapshot.parsedMonthly != nil ? snapshot.htomsSessionID : nil
        targetSessionID = snapshot.parsedTargets != nil ? snapshot.htomsSessionID : nil
        displayedAccountKey = snapshot.accountKey
        displayedSessionRevision = snapshot.sessionRevision
        displayedDataStoreID = snapshot.dataStoreID
        reconcileTargets(now: now)
        hasFreshDailyData = false
        hasFreshMonthlyData = false
        hasFreshTargetData = false
        dailyRefreshedAt = snapshot.dailyMonthTotal != nil ? snapshot.fetchedAt : nil
        monthlyRefreshedAt = snapshot.parsedMonthly != nil ? snapshot.fetchedAt : nil
        targetRefreshedAt = snapshot.parsedTargets != nil ? snapshot.fetchedAt : nil
    }

    private func markDisplayedOwnership(dataStore: WKWebsiteDataStore) {
        guard let accountKey = HanstreePlaygroundStore.shared.accountKey,
              let sessionRevision = dataSessionRevision,
              sessionRevision == HanstreePlaygroundStore.shared.sessionRevision,
              dailyLoaded || monthlyLoaded else { return }
        displayedAccountKey = accountKey
        displayedSessionRevision = sessionRevision
        displayedDataStoreID = ObjectIdentifier(dataStore)
        reconcileTargets()
        if activeAppearanceToken != nil {
            appearanceHTOMSVerified = true
        }
    }

    private func saveCachedSalesIfEligible(htomsSessionID: String?, dataStore: WKWebsiteDataStore) {
        guard let accountKey = HanstreePlaygroundStore.shared.accountKey,
              let sessionRevision = dataSessionRevision,
              sessionRevision == HanstreePlaygroundStore.shared.sessionRevision,
              let htomsSessionID, !htomsSessionID.isEmpty,
              dailyLoaded || monthlyLoaded else { return }
        let now = Date()
        let fetchedAt = (hasFreshDailyData && hasFreshMonthlyData)
            ? now
            : (cachedSnapshot?.fetchedAt ?? now)
        let dataStoreID = ObjectIdentifier(dataStore)
        let boundedWeek = Array(weekPoints.suffix(7))
        let boundedMonth = Array(monthPoints.suffix(31))
        let boundedYear = Array(yearPoints.suffix(12))
        let boundedMonthly = parsedMonthly.map { dict in
            Dictionary(uniqueKeysWithValues: dict.sorted { $0.key > $1.key }.prefix(24).map { ($0.key, $0.value) })
        }
        let boundedTargets = parsedTargets.map { dict in
            Dictionary(uniqueKeysWithValues: dict.sorted { $0.key > $1.key }.prefix(24).map { ($0.key, $0.value) })
        }
        cachedSnapshot = CachedSalesSnapshot(
            accountKey: accountKey,
            sessionRevision: sessionRevision,
            htomsSessionID: htomsSessionID,
            dataStoreID: dataStoreID,
            fetchedAt: fetchedAt,
            weekPoints: boundedWeek,
            monthPoints: boundedMonth,
            yearPoints: boundedYear,
            month: month,
            todayAmount: todayAmount,
            monthTotal: monthTotal,
            yearTotal: yearTotal,
            hasYearData: hasYearData,
            dailyMonthTotal: dailyMonthTotal,
            parsedMonthly: boundedMonthly,
            parsedTargets: boundedTargets
        )
        Self.savePersistedSnapshot(PersistedSalesSnapshot(
            accountKey: accountKey,
            htomsSessionID: htomsSessionID,
            fetchedAt: fetchedAt,
            weekPoints: boundedWeek,
            monthPoints: boundedMonth,
            yearPoints: boundedYear,
            month: month,
            todayAmount: todayAmount,
            monthTotal: monthTotal,
            yearTotal: yearTotal,
            hasYearData: hasYearData,
            dailyMonthTotal: dailyMonthTotal,
            parsedMonthly: boundedMonthly,
            parsedTargets: boundedTargets
        ))
    }

    private func verifyHTOMSSessionAndStartFetches(in source: WKWebView, generation: Int,
                                                  fetchDaily: Bool, fetchMonthly: Bool, fetchTarget: Bool) {
        guard Self.isExactSalesOrigin(source.url) else {
                    
        
        
            if fetchDaily { dailyFailed = true }
            if fetchMonthly { monthlyFailed = true }
            if fetchTarget { targetFailed = true }
            syncStatus()
            return
        }
        verifyingHTOMSSession = true
        syncStatus()
        fetchHTOMSSessionID(in: source) { [weak self] htomsSessionID in
            guard let self, generation == self.scrapeGeneration else { return }
            self.verifyingHTOMSSession = false
            guard self.accessAllowed,
                  self.dataSessionRevision == HanstreePlaygroundStore.shared.sessionRevision,
                  !self.sessionIsClearing,
                  self.isCurrentSessionStore(source.configuration.websiteDataStore),
                  Self.isExactSalesOrigin(source.url) else {
                if !self.accessAllowed {
                    self.revoke()
                } else {
                    if fetchDaily { self.dailyFailed = true }
                    if fetchMonthly { self.monthlyFailed = true }
                    if fetchTarget { self.targetFailed = true }
                    self.syncStatus()
                }
                return
            }
            let accountKey = HanstreePlaygroundStore.shared.accountKey
            let sessionRevision = HanstreePlaygroundStore.shared.sessionRevision
            let dataStoreID = ObjectIdentifier(source.configuration.websiteDataStore)
            var matchedCache: CachedSalesSnapshot?
            if let htomsSessionID,
               let cached = self.cachedSnapshot,
               cached.accountKey == accountKey,
               cached.sessionRevision == sessionRevision,
               cached.dataStoreID == dataStoreID,
               cached.htomsSessionID == htomsSessionID {
                matchedCache = cached
            } else if let accountKey,
                      let persisted = Self.loadPersistedSnapshot() {
                if persisted.accountKey != accountKey {
                    Self.deletePersistedSnapshot()
                } else if let htomsSessionID {
                    if persisted.htomsSessionID == htomsSessionID {
                        let rebound = CachedSalesSnapshot(
                            accountKey: accountKey,
                            sessionRevision: sessionRevision,
                            htomsSessionID: htomsSessionID,
                            dataStoreID: dataStoreID,
                            fetchedAt: persisted.fetchedAt,
                            weekPoints: persisted.weekPoints,
                            monthPoints: persisted.monthPoints,
                            yearPoints: persisted.yearPoints,
                            month: persisted.month,
                            todayAmount: persisted.todayAmount,
                            monthTotal: persisted.monthTotal,
                            yearTotal: persisted.yearTotal,
                            hasYearData: persisted.hasYearData,
                            dailyMonthTotal: persisted.dailyMonthTotal,
                            parsedMonthly: persisted.parsedMonthly,
                            parsedTargets: persisted.parsedTargets
                        )
                        self.cachedSnapshot = rebound
                        matchedCache = rebound
                    } else {
                        Self.deletePersistedSnapshot()
                    }
                }
            }

            if let htomsSessionID, let cached = matchedCache {
                self.activeHTOMSSessionID = htomsSessionID
                if !self.connected {
                    self.restoreCachedSales(cached)
                }
                if self.activeAppearanceToken != nil {
                    self.appearanceHTOMSVerified = true
                }
                self.syncStatus()
                self.startIndependentFetches(in: source, generation: generation,
                                             fetchDaily: fetchDaily, fetchMonthly: fetchMonthly, fetchTarget: fetchTarget)
            } else {
                self.activeHTOMSSessionID = htomsSessionID
                self.appearanceHTOMSVerified = false
                self.discardCachedSales()
                self.clearDisplayedSales()
                self.month = nil
                self.startIndependentFetches(in: source, generation: generation,
                                             fetchDaily: fetchDaily, fetchMonthly: fetchMonthly, fetchTarget: fetchTarget)
            }
        }
    }

    private func startIndependentFetches(in source: WKWebView, generation: Int,
                                         fetchDaily: Bool, fetchMonthly: Bool, fetchTarget: Bool) {
        activeSourceWebView = source
        activeSourceStore = source.configuration.websiteDataStore
        if fetchDaily {
            dailyLoading = true
            dailyFailed = false
        }
        if fetchMonthly {
            monthlyLoading = true
            monthlyFailed = false
        }
        if fetchTarget {
            targetLoading = true
            targetFailed = false
        }
        syncStatus()
        if fetchDaily {
            fetchEndpoint(.daily, in: source, generation: generation, attempt: 0)
        }
        if fetchMonthly {
            fetchEndpoint(.monthly, in: source, generation: generation, attempt: 0)
        }
        if fetchTarget {
            fetchEndpoint(.target, in: source, generation: generation, attempt: 0)
        }
    }

    private func isValidEndpointContext(source: WKWebView, generation: Int, endpoint: SalesEndpoint) -> Bool {
        guard generation == scrapeGeneration else { return false }
        guard accessAllowed,
              dataSessionRevision == HanstreePlaygroundStore.shared.sessionRevision,
              !sessionIsClearing else {
            if !accessAllowed {
                revoke()
            }
            return false
        }
        guard isCurrentSessionStore(source.configuration.websiteDataStore),
              Self.isExactSalesOrigin(source.url) else {
            markEndpointFailed(endpoint)
            return false
        }
        return true
    }

    /// Fetches Cafe24's daily or monthly summary independently and updates the UI as soon as each responds.
    private func fetchEndpoint(_ endpoint: SalesEndpoint, in source: WKWebView, generation: Int, attempt: Int) {
        guard isValidEndpointContext(source: source, generation: generation, endpoint: endpoint) else { return }
        let script = """
        const headers = { Accept: 'application/json' };
        \(Self.htomsTokenHashJSSnippet)
        if (token) headers.Authorization = 'Bearer ' + token;
        try {
          const response = await fetch(path, { credentials: 'include', headers });
          const body = response.ok ? await response.json().catch(() => null) : null;
          return { path: location.pathname, status: response.status, redirected: response.redirected,
                   responsePath: new URL(response.url).pathname,
                   contentType: response.headers.get('content-type') || '', tokenHash, body };
        } catch (_) {
          return { path: location.pathname, status: 0, responsePath: '', contentType: '', tokenHash, body: null };
        }
        """
        source.callAsyncJavaScript(script, arguments: ["path": endpoint.path], in: nil, in: .page) { [weak self] result in
            Task { @MainActor in
                // 응답이 돌아온 시점에도 놀이터 세션·사용자·세대·호스트가 일치할 때만 결과를 받아들인다.
                guard let self,
                      self.isValidEndpointContext(source: source, generation: generation, endpoint: endpoint) else { return }
                guard let payload = (try? result.get()) as? [String: Any],
                      payload["wrongOrigin"] as? Bool != true else {
                    self.markEndpointFailed(endpoint)
                    return
                }
                let path = payload["path"] as? String ?? ""
                let status = payload["status"] as? Int
                let responsePath = payload["responsePath"] as? String ?? ""
                let responseTokenHash = (payload["tokenHash"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let responseSessionID = responseTokenHash.map { "token:\($0)" }
                let records = Self.records(payload)

                let dailyPointsResult = endpoint == .daily ? records.flatMap(Self.chartPoints) : nil
                let monthlyResult = endpoint == .monthly ? records.flatMap(Self.monthlyAmountsByKey) : nil
                let targetResult = endpoint == .target ? records.flatMap(Self.targetsByMonth) : nil
                let hasValidData: Bool
                switch endpoint {
                case .daily: hasValidData = dailyPointsResult != nil
                case .monthly: hasValidData = monthlyResult != nil
                case .target: hasValidData = targetResult != nil
                }

                let sessionMismatch = self.activeHTOMSSessionID != nil && responseSessionID != self.activeHTOMSSessionID
                // A surviving login-page URL can coexist with a valid authenticated API response.
                // Treat actual auth failure as invalidating all displayed sales and ignoring late responses.
                let isAuthFailure = sessionMismatch
                    || responsePath.localizedCaseInsensitiveContains("login")
                    || status == 401 || status == 403
                    || (path.localizedCaseInsensitiveContains("login") && !hasValidData)
                if isAuthFailure {
                    self.scrapeGeneration += 1
                    self.activeHTOMSSessionID = nil
                    self.appearanceHTOMSVerified = false
                    Self.deletePersistedSnapshot()
                    self.discardCachedSales()
                    self.clearDisplayedSales()
                    self.needsLogin = true
                    self.dailyLoading = false
                    self.monthlyLoading = false
                    self.targetLoading = false
                    self.dailyFailed = false
                    self.monthlyFailed = false
                    self.targetFailed = false
                    self.syncStatus()
                    return
                }

                if !hasValidData {
                    if attempt < 8 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                            self?.fetchEndpoint(endpoint, in: source, generation: generation, attempt: attempt + 1)
                        }
                        return
                    }
                    self.markEndpointFailed(endpoint)
                    return
                }

                let now = Date()
                let calendar = Self.koreanCalendar()
                let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
                if self.month != monthStart { self.month = monthStart }

                self.clearMismatchedSessions(for: endpoint, responseSessionID: responseSessionID)

                switch endpoint {
                case .daily:
                    if let allDailyPoints = dailyPointsResult {
                        let current = Self.dailyPoints(allDailyPoints, month: monthStart, now: now)
                        let today = calendar.startOfDay(for: now)
                        let nextWeek = Self.rollingDailyPoints(allDailyPoints, endingAt: today, days: 7, calendar: calendar)
                        let nextMonth = Self.rollingDailyPoints(allDailyPoints, endingAt: today, days: 30, calendar: calendar)
                        let nextTodayAmount = current.first(where: { calendar.isDate($0.date, inSameDayAs: today) })?.amount ?? 0
                        let nextDailyMonthTotal = current.reduce(0) { $0 + $1.amount }
                        // 값이 같으면 기존 배열을 보존한다. 같은 결과를 새 배열로 바꿔
                        // 차트가 깜박이거나 스크롤이 흔들리지 않게 한다.
                        if self.weekPoints != nextWeek { self.weekPoints = nextWeek }
                        if self.monthPoints != nextMonth { self.monthPoints = nextMonth }
                        if self.todayAmount != nextTodayAmount { self.todayAmount = nextTodayAmount }
                        if self.dailyMonthTotal != nextDailyMonthTotal { self.dailyMonthTotal = nextDailyMonthTotal }
                        self.dailySessionID = responseSessionID
                        self.hasFreshDailyData = true
                        self.dailyLoading = false
                        self.dailyFailed = false
                        self.dailyRefreshedAt = now
                    }
                case .monthly:
                    if let parsedMonthly = monthlyResult {
                        if self.parsedMonthly != parsedMonthly { self.parsedMonthly = parsedMonthly }
                        self.monthlySessionID = responseSessionID
                        self.hasFreshMonthlyData = true
                        self.monthlyLoading = false
                        self.monthlyFailed = false
                        self.monthlyRefreshedAt = now
                    }
                case .target:
                    if let parsedTargets = targetResult {
                        if self.parsedTargets != parsedTargets { self.parsedTargets = parsedTargets }
                        self.targetSessionID = responseSessionID
                        self.hasFreshTargetData = true
                        self.targetLoading = false
                        self.targetFailed = false
                        self.targetRefreshedAt = now
                    }
                }
                if self.activeHTOMSSessionID == nil, let responseSessionID {
                    self.activeHTOMSSessionID = responseSessionID
                }
                self.reconcileMonthAndYear(now: now, calendar: calendar)
                self.reconcileTargets(now: now)
                self.markDisplayedOwnership(dataStore: source.configuration.websiteDataStore)
                self.saveCachedSalesIfEligible(htomsSessionID: responseSessionID,
                                               dataStore: source.configuration.websiteDataStore)
                self.syncStatus()
            }
        }
    }

    private func clearMismatchedSessions(for endpoint: SalesEndpoint, responseSessionID: String?) {
        var cleared = false
        if endpoint != .daily, dailyLoaded, dailySessionID != responseSessionID {
            weekPoints = []
            monthPoints = []
            todayAmount = nil
            dailyMonthTotal = nil
            dailySessionID = nil
            hasFreshDailyData = false
            dailyFailed = false
            cleared = true
        }
        if endpoint != .monthly, monthlyLoaded, monthlySessionID != responseSessionID {
            parsedMonthly = nil
            monthlySessionID = nil
            hasFreshMonthlyData = false
            monthlyFailed = false
            cleared = true
        }
        if endpoint != .target, parsedTargets != nil, targetSessionID != responseSessionID {
            parsedTargets = nil
            targetSessionID = nil
            monthTarget = nil
            yearTarget = nil
            hasFreshTargetData = false
            targetFailed = false
            cleared = true
        }
        if cleared {
            discardCachedSales()
        }
    }

    private func markEndpointFailed(_ endpoint: SalesEndpoint) {
        switch endpoint {
        case .daily:
            dailyLoading = false
            dailyFailed = true
        case .monthly:
            monthlyLoading = false
            monthlyFailed = true
        case .target:
            targetLoading = false
            targetFailed = true
            monthTarget = nil
            yearTarget = nil
        }
        syncStatus()
    }

    private func reconcileMonthAndYear(now: Date, calendar: Calendar) {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        let currentMonth = formatter.string(from: now)

        let isKoreanDay31 = calendar.component(.day, from: now) == 31

        let monthlyCurrent = parsedMonthly?[currentMonth]
        let resolvedMonthTotal: Double?
        if hasFreshDailyData != hasFreshMonthlyData {
            resolvedMonthTotal = hasFreshDailyData
                ? (dailyMonthTotal ?? monthlyCurrent)
                : (monthlyCurrent ?? dailyMonthTotal)
        } else {
            resolvedMonthTotal = isKoreanDay31
                ? (monthlyCurrent ?? dailyMonthTotal)
                : (dailyMonthTotal ?? monthlyCurrent)
        }
        if monthTotal != resolvedMonthTotal { monthTotal = resolvedMonthTotal }

        if let parsedMonthly {
            let yearly = Self.yearPoints(parsedMonthly, monthStart: monthStart, yearMonth: currentMonth,
                                         currentMonthTotal: resolvedMonthTotal)
            if yearPoints != yearly { yearPoints = yearly }
            let nextHasYearData = !yearly.isEmpty
            if hasYearData != nextHasYearData { hasYearData = nextHasYearData }
            let nextYearTotal = Self.calendarYearTotal(parsedMonthly, now: now, calendar: calendar, currentMonth: currentMonth, currentMonthTotal: resolvedMonthTotal)
       
            if yearTotal != nextYearTotal { yearTotal = nextYearTotal }
            
            

        } else {
            if !yearPoints.isEmpty { yearPoints = [] }
            if hasYearData { hasYearData = false }
            if yearTotal != nil { yearTotal = nil }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView)
    }

    private func handleNavigationFailure(_ webView: WKWebView) {
        guard webView === self.webView, awaitingNavigation, accessAllowed else { return }
        scrapeGeneration += 1
        awaitingNavigation = false
        dailyLoading = false
        monthlyLoading = false
        targetLoading = false
        if pendingFetchDaily { dailyFailed = true }
        if pendingFetchMonthly { monthlyFailed = true }
        if pendingFetchTarget { targetFailed = true }
        pendingFetchDaily = false
        pendingFetchMonthly = false
        pendingFetchTarget = false
        if !connected {
            clearDisplayedSales()
        }
        syncStatus()
    }

    private static func amount(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            let result = number.doubleValue
            return result.isFinite && result >= 0 ? result : nil
        }
        if let string = value as? String {
            let normalized = string.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "원", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let result = Double(normalized), result.isFinite, result >= 0 { return result }
        }
        return nil
    }

    /// Cafe24 endpoints may return rows directly or inside a small JSON envelope.
    private static func records(_ value: Any?, depth: Int = 0) -> [[String: Any]]? {
        guard depth < 4, let response = value as? [String: Any],
              let body = response["body"] else { return nil }
        if let rows = body as? [[String: Any]] { return rows }
        guard let object = body as? [String: Any] else { return nil }
        if let rows = object["chartData"] as? [[String: Any]] { return rows }
        for key in ["data", "items", "results", "rows", "list"] {
            if let rows = object[key] as? [[String: Any]] { return rows }
            if let nested = object[key],
               let rows = records(["body": nested], depth: depth + 1) { return rows }
        }
        return nil
    }

    private static func chartPoints(_ records: [[String: Any]]) -> [LoungeSalesPoint]? {
        let calendar = koreanCalendar()
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var byDate: [Date: Double] = [:]
        for record in records {
            guard let rawDate = (record["dateTime"] ?? record["date"] ?? record["sales_date"] ?? record["calendar_date"] ?? record["day"]) as? String,
                  let date = formatter.date(from: String(rawDate.prefix(10))),
                  let amount = amount(record["sales"] ?? record["sales_amount"] ?? record["daily_sales_amount"] ?? record["amount"]) else { continue }
            byDate[calendar.startOfDay(for: date)] = amount
        }
        guard records.isEmpty || !byDate.isEmpty else { return nil }
        return byDate.keys.sorted().compactMap { date in
            byDate[date].map { LoungeSalesPoint(date: date, amount: $0) }
        }
    }

    private static func dailyPoints(_ points: [LoungeSalesPoint], month: Date, now: Date) -> [LoungeSalesPoint] {
        let calendar = koreanCalendar()
        let byDate = Dictionary(uniqueKeysWithValues: points
            .filter { calendar.isDate($0.date, equalTo: month, toGranularity: .month) }
            .map { ($0.date, $0.amount) })
        let endDay = calendar.isDate(now, equalTo: month, toGranularity: .month)
            ? calendar.component(.day, from: now)
            : (calendar.range(of: .day, in: .month, for: month)?.count ?? 31)
        return (1...max(1, endDay)).compactMap { day in
            guard let date = calendar.date(byAdding: .day, value: day - 1, to: month) else { return nil }
            let start = calendar.startOfDay(for: date)
            return LoungeSalesPoint(date: start, amount: byDate[start] ?? 0)
        }
    }

    private static func rollingDailyPoints(_ points: [LoungeSalesPoint], endingAt today: Date,
                                           days: Int, calendar: Calendar) -> [LoungeSalesPoint] {
        let byDate = Dictionary(
            points.map { (calendar.startOfDay(for: $0.date), $0.amount) },
            uniquingKeysWith: { _, latest in latest }
        )
        return (-(days - 1)...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let start = calendar.startOfDay(for: date)
            return LoungeSalesPoint(date: start, amount: byDate[start] ?? 0)
        }
    }

    private static func monthlyAmountsByKey(_ records: [[String: Any]]) -> [String: Double]? {
        let calendar = koreanCalendar()
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        var byMonth: [String: Double] = [:]
        for record in records {
            guard let rawMonth = (record["year_month"] ?? record["month"]) as? String else { continue }
            let key = String(rawMonth.prefix(7))
            guard formatter.date(from: key) != nil,
                  let total = amount(record["monthly_sales_amount"] ?? record["sales_amount"] ?? record["amount"]) else { continue }
            byMonth[key] = total
        }
        if !records.isEmpty && byMonth.isEmpty { return nil }
        return byMonth
    }

    private static func yearPoints(_ parsedMonthly: [String: Double], monthStart: Date,
                                   yearMonth: String, currentMonthTotal: Double?) -> [LoungeSalesPoint] {
        let calendar = koreanCalendar()
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        var byMonth = parsedMonthly
        if let currentMonthTotal {
            byMonth[yearMonth] = currentMonthTotal
        }
        return (-11...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .month, value: offset, to: monthStart) else { return nil }
            let start = calendar.startOfDay(for: date)
            let key = formatter.string(from: start)
            return LoungeSalesPoint(date: start, amount: byMonth[key] ?? 0)
        }
    }

    private static func calendarYearTotal(_ parsedMonthly: [String: Double], now: Date, calendar: Calendar,
                                          currentMonth: String, currentMonthTotal: Double?) -> Double {
        let currentYear = calendar.component(.year, from: now)
        let currentMonthNum = calendar.component(.month, from: now)
        var sum: Double = 0
        if currentMonthNum > 1 {
            for m in 1..<currentMonthNum {
                let key = String(format: "%04d-%02d", currentYear, m)
                sum += parsedMonthly[key] ?? 0
            }
        }
        if let currentMonthTotal {
            sum += currentMonthTotal
        } else if let monthlyCurrent = parsedMonthly[currentMonth] {
            sum += monthlyCurrent
        }
        return sum
    }

    nonisolated private static func koreanCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .autoupdatingCurrent
        return calendar
    }

    nonisolated private static func koreanCurrentYear(now: Date = Date()) -> Int {
        koreanCalendar().component(.year, from: now)
    }

    private static func targetsByMonth(_ records: [[String: Any]]) -> [String: Double]? {
        let formatter = DateFormatter()
        formatter.calendar = koreanCalendar()
        formatter.timeZone = formatter.calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        var byMonth: [String: Double] = [:]
        for record in records {
            guard let rawDate = record["date"] as? String else { continue }
            let key = String(rawDate.prefix(7))
            guard formatter.date(from: key) != nil,
                  let target = amount(record["sales_target"]) else { continue }
            byMonth[key] = target
        }
        if !records.isEmpty && byMonth.isEmpty { return nil }
        return byMonth
    }

    private func reconcileTargets(now: Date = Date()) {
        guard let parsedTargets else {
            if monthTarget != nil { monthTarget = nil }
            if yearTarget != nil { yearTarget = nil }
            return
        }
        let calendar = Self.koreanCalendar()
        let year = calendar.component(.year, from: now)
        let month = calendar.component(.month, from: now)
        let monthKey = String(format: "%04d-%02d", year, month)
        let yearPrefix = String(format: "%04d-", year)

        let mVal = parsedTargets[monthKey]
        let nextMonthTarget = (mVal ?? 0) > 0 ? mVal : nil
        if monthTarget != nextMonthTarget { monthTarget = nextMonthTarget }

        let ySum = parsedTargets
            .filter { $0.key.hasPrefix(yearPrefix) }
            .reduce(0.0) { $0 + $1.value }
        let nextYearTarget = ySum > 0 ? ySum : nil
        if yearTarget != nextYearTarget { yearTarget = nextYearTarget }
    }
}

@MainActor
func refreshLoungeSales(appModel: AppModel) {
    LoungeSalesStore.shared.connect(appModel: appModel)
}

struct LoungePrivateSalesCard: View {
    @ObservedObject private var store = LoungeSalesStore.shared
    @Environment(\.bkPalette) private var palette
    @State private var appearanceToken: UUID?

    let period: LoungeFXPeriod
    let appModel: AppModel
    var onOpen: (() -> Void)? = nil

    /// 서울 자정 시각을 UTC 자정 달력일로 옮기고, 공통 기간 안의 점만 남긴다.
    private var chartPoints: [LoungeMarketGraphPoint] {
        let source: [LoungeSalesPoint] = switch period {
        case .week: store.weekPoints
        case .month: store.monthPoints
        case .halfYear, .year: store.yearPoints
        }
        let domain = period.dateDomain()
        return source.compactMap { point in
            let day = LoungeChartRange.seoulDay(point.date)
            guard domain.contains(day) else { return nil }
            return LoungeMarketGraphPoint(date: day, value: point.amount / 10_000)
        }
    }

    private var periodCaption: String? {
        switch period {
        case .week: "최근 7일 · 날짜별 매출"
        case .month: "최근 30일 · 날짜별 매출"
        case .halfYear: "최근 6개월 · 월별 매출"
        case .year: nil
        }
    }

    var body: some View {
        LoungeMarketCardLayout {
            HStack(spacing: 5) {
                Image(systemName: "chart.bar.xaxis").accessibilityHidden(true)
                Text("한통 매출").font(.system(size: 12, weight: .semibold))
                Text("만원").font(.caption2).monospacedDigit().foregroundColor(palette.mutedColor)
                Spacer(minLength: 2)
                if let refDate = store.cachedReferenceDate {
                    Text("\(Self.referenceDateLabel(refDate)) 기준")
                        .font(.system(size: 9))
                        .foregroundColor(palette.mutedColor)
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if store.canDisplaySales(for: appModel, appearanceToken: appearanceToken)
                || store.canResumeDisplayedSales(for: appModel) {
                let labels = Self.periodHeaderLabels()
                metric(label: labels.day, value: store.todayAmount)
                metricWithTarget(label: labels.month, value: store.monthTotal, target: store.monthTarget)
                metricWithTarget(label: labels.year, value: store.yearTotal, target: store.yearTarget)
                if store.hasPartialFailure && !store.loading {
                    HStack(spacing: 4) {
                        Spacer(minLength: 2)
                        Button("일부 재시도") { store.retryFailed(appModel: appModel) }
                            .buttonStyle(.lounge)
                            .controlSize(.mini)
                    }
                }
                if !chartPoints.isEmpty {
                    LoungeMarketGraph(
                        points: chartPoints,
                        label: "한통 \(period.title) 매출 그래프 (만원 단위)",
                        formatDate: { Self.hoverDateLabel($0, isMonthly: period == .halfYear || period == .year) },
                        formatValue: { "\($0.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR"))))만원" },
                        dateDomain: period.dateDomain(),
                        formatID: period.rawValue,
                        zeroBased: true,
                        fitMonthlySales: period == .halfYear || period == .year)
                        .equatable()
                        .layoutValue(key: LoungeMarketChartSlot.self, value: true)
                } else {
                    HStack(spacing: 4) {
                        Spacer(minLength: 0)
                        // 아직 이번 기간 자료가 없으면 로딩 문구 대신 빈 그래프 자리를 유지한다.
                        if !isCurrentPeriodLoading {
                            Button("재시도") { store.retryFailed(appModel: appModel) }
                                .buttonStyle(.lounge)
                                .controlSize(.mini)
                            Text(emptyChartMessage).font(.system(size: 9)).foregroundColor(palette.mutedColor)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing).layoutValue(key: LoungeMarketChartSlot.self, value: true)
                }
            } else if store.loading {
                placeholderContent
            } else {
                HStack(spacing: 8) {
                    Spacer(minLength: 2)
                    Button(store.needsLogin ? "계속 로그인" : "한통 연결") {
                        store.connect(appModel: appModel, presentLogin: true)
                    }
                        .buttonStyle(.lounge)
                        .controlSize(.small)
                    Text(store.needsLogin ? "한통 로그인 후 매출을 불러옵니다" : (store.failed ? "한통 매출 자료를 읽지 못했습니다" : "로그인한 계정의 매출만 이 Mac에서 표시합니다"))
                        .font(.system(size: 10)).foregroundColor(palette.mutedColor)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
        .foregroundColor(palette.textColor)
        .padding(LoungeMarketCardMetrics.inset)
        .frame(maxWidth: .infinity, alignment: .topTrailing)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("한통 매출")
        .loungeMarketCardAction(onOpen)
        .onAppear {
            let token = UUID()
            appearanceToken = token
            store.viewAppeared(token: token, appModel: appModel)
        }
        .onDisappear {
            store.viewDisappeared(token: appearanceToken)
            appearanceToken = nil
        }
    }

    /// 아직 보여 줄 값이 없을 때의 자리. 숫자를 0이나 가짜 값으로 채우지 않고
    /// 같은 행과 같은 그래프 영역을 유지해, 첫 조회가 끝나도 카드 레이아웃이 튀지 않게 한다.
    @ViewBuilder private var placeholderContent: some View {
        let labels = Self.periodHeaderLabels()
        metric(label: labels.day, value: nil)
        metricWithTarget(label: labels.month, value: nil, target: nil)
        metricWithTarget(label: labels.year, value: nil, target: nil)
        HStack(spacing: 4) {
            Spacer(minLength: 0)
            ProgressView().controlSize(.mini)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .layoutValue(key: LoungeMarketChartSlot.self, value: true)
    }

    private func metric(label: String, value: Double?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(.system(size: 9)).foregroundColor(palette.mutedColor)
            Spacer(minLength: 2)
            Text(value.map { Self.manwon($0).formatted(.number.precision(.fractionLength(0))) } ?? "—")
                .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityLabel("\(label) 매출 \(value.map { String(Int(Self.manwon($0))) } ?? "자료 없음")\(value == nil ? "" : "만원")")
        }
    }

    private func metricWithTarget(label: String, value: Double?, target: Double?) -> some View {
        let rateText: String? = {
            guard let value, let target, target > 0 else { return nil }
            let pct = ((value / target) * 100).rounded()
            guard pct.isFinite else { return nil }
            return "\(pct.formatted(.number.precision(.fractionLength(0))))%"
        }()

        return HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(.system(size: 9)).foregroundColor(palette.mutedColor)
            if let rateText {
                Text(rateText)
                    .font(.system(size: 9, weight: .medium)).monospacedDigit()
                    .foregroundColor(palette.accentColor)
            } else {
                Text("–")
                    .font(.system(size: 9)).monospacedDigit()
                    .foregroundColor(palette.mutedColor)
            }
            Spacer(minLength: 2)
            Text(value.map { Self.manwon($0).formatted(.number.precision(.fractionLength(0))) } ?? "—")
                .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityLabel("\(label) 매출 \(value.map { String(Int(Self.manwon($0))) } ?? "자료 없음")\(value == nil ? "" : "만원")\(rateText.map { ", 달성률 \($0)" } ?? ", 목표 없음")")
        }
    }

    /// 화면 표시 전용: 원 단위 값을 만원 단위(500만원 = 500)로 환산한다. 저장·계산 값은 원 그대로 둔다.
    private static func manwon(_ won: Double) -> Double { (won / 10_000).rounded() }

    private static let referenceDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "M/d"
        return formatter
    }()

    private static func referenceDateLabel(_ date: Date) -> String {
        referenceDateFormatter.string(from: date)
    }

    private static let seoulCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .autoupdatingCurrent
        return calendar
    }()

    private static func periodHeaderLabels(now: Date = Date()) -> (day: String, month: String, year: String) {
        let components = seoulCalendar.dateComponents([.year, .month, .day], from: now)
        let day = components.day ?? 1
        let month = components.month ?? 1
        let year = (components.year ?? 2000) % 100
        return ("\(day)일", "\(month)월", String(format: "%02d년", year))
    }

    private static let hoverDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .autoupdatingCurrent
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "yyyy.M.d"
        return formatter
    }()

    private static let hoverMonthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .autoupdatingCurrent
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "yyyy.M"
        return formatter
    }()

    private static func hoverDateLabel(_ date: Date, isMonthly: Bool) -> String {
        (isMonthly ? hoverMonthFormatter : hoverDayFormatter).string(from: date)
    }

    private var isCurrentPeriodLoading: Bool {
        switch period {
        case .week, .month: store.dailyLoading
        case .halfYear, .year: store.monthlyLoading
        }
    }

    private var emptyChartMessage: String {
        if period == .week {
            return store.dailyFailed ? "\(period.title) 매출 자료를 읽지 못했습니다" : "주간 매출 자료가 부족합니다"
        }
        if period == .month {
            return store.dailyFailed ? "\(period.title) 매출 자료를 읽지 못했습니다" : "그래프 자료가 부족합니다"
        }
        if (period == .halfYear || period == .year) && !store.hasYearData {
            return "\(period.title) 매출 자료를 읽지 못했습니다"
        }
        return "그래프 자료가 부족합니다"
    }
}
