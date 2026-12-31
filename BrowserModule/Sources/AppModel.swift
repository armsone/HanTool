import Foundation
import Darwin
import SwiftUI
import Combine
import os
import AppKit
import WebKit
import UniformTypeIdentifiers

public enum TabSelection: String, CaseIterable, Identifiable {
    case browser = "브라우저"
    case queue = "대기열"
    case history = "완료기록"
    case settings = "설정"
    case speed = "속도측정"
    case pageVideos = "이 페이지의 영상"
    case addressSearch = "주소창·검색"
    case ai = "비서"
    case saw = "AI플레너"

    public var id: String { rawValue }
    public var iconName: String {
        switch self {
        case .browser: return "globe"
        case .queue: return "arrow.down.circle"
        case .history: return "clock.arrow.circlepath"
        case .settings: return "gearshape"
        case .speed: return "speedometer"
        case .pageVideos: return "film"
        case .addressSearch: return "magnifyingglass"
        case .ai: return "sparkles"
        case .saw: return "checklist"
        }
    }
}

/// Where the app keeps its state. Production defaults are unchanged; the support directory can be redirected
/// (HTTPSDOWN_APP_SUPPORT_DIR) so verification and UI inspection never touch the real history or Downloads.
public struct AppConfiguration {
    public var storeDirectory: URL
    public var workRoot: URL
    public var defaultDestination: String
    public var usesUserDefaults: Bool
    public var refreshHealthOnLaunch = true

    public init(storeDirectory: URL, workRoot: URL, defaultDestination: String, usesUserDefaults: Bool) {
        self.storeDirectory = storeDirectory
        self.workRoot = workRoot
        self.defaultDestination = defaultDestination
        self.usesUserDefaults = usesUserDefaults
    }

    public static func production() -> AppConfiguration {
        let env = ProcessInfo.processInfo.environment
        if let override = env["HTTPSDOWN_APP_SUPPORT_DIR"], override.hasPrefix("/") {
            let dir = URL(fileURLWithPath: override, isDirectory: true)
            let dest = env["HTTPSDOWN_DEFAULT_DESTINATION"].flatMap { $0.hasPrefix("/") ? $0 : nil }
                ?? dir.appendingPathComponent("Downloads").path
            return AppConfiguration(storeDirectory: dir, workRoot: dir.appendingPathComponent("work", isDirectory: true),
                                    defaultDestination: dest, usesUserDefaults: false)
        }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? NSHomeDirectory() + "/Downloads"
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        let dir = support.appendingPathComponent("HttpsDown", isDirectory: true)
        return AppConfiguration(storeDirectory: dir, workRoot: dir.appendingPathComponent("work", isDirectory: true),
                                defaultDestination: downloads, usesUserDefaults: true)
    }
}

/// Why a failed job's connections were refused by "HTTPS 연결 도움", bound to that job's generation and to the helper
/// session it ran on (memory only, hostnames and reason codes only — never paths, queries or credentials).
public struct ConnectionRecovery: Equatable {
    public struct Refusal: Identifiable, Equatable {
        public var id: String { "\(host)|\(code)" }
        public let host: String
        public let code: String
        public let reason: String
    }
    public let generation: Int
    public let helperGeneration: Int
    /// Exact hosts refused as not_allowed: what '허용 후 다시 시도' allows, nothing else (bounded).
    public let allowable: [String]
    /// Not-allowed refusals beyond the bound (not allowed by the button).
    public let omitted: Int
    /// Other refusals (private address, port, DNS, connect failure, plain http): reason only, no allow action.
    public let others: [Refusal]
    public var inProgress = false
    public var problem: String?
}

@MainActor
public final class AppModel: ObservableObject, FileDownloadHosting {
    let visitHistory: VisitHistoryStore
    private let browserSessionStore: BrowserSessionStore
    /// True while a saved session may still be waiting for the first browser screen of this process. Until then a quit
    /// (background / menu-bar-only run) leaves the saved file untouched.
    private var browserSessionPending = true
    @Published public var jobs: [JobRecord] = []
    /// Job id → refusals seen by that job's last failed run (see ConnectionRecovery).
    @Published public private(set) var connectionRecoveries: [String: ConnectionRecovery] = [:]
    /// Per-job multi-engine strategy state (memory only).
    private var jobStrategies: [String: JobStrategyState] = [:]
    /// Jobs whose integrated first path was already started once (memory only): it never runs twice for one job.
    private var integratedAttempted: Set<String> = []
    /// Per-job state of the independent technique executors (htd-tech-*), memory only. Present only after the existing
    /// engine procedure gave up on a plain "cannot / not now" failure; one chain per job, each executor at most once.
    private var executorChains: [String: ExecutorChainState] = [:]
    /// Jobs whose finished result was rejected by the common inspection and handed to the recovery engine once (memory only,
    /// job id -> the short sentence shown to the user): a job is recovered at most once, so a result can never be
    /// re-downloaded in a loop, and the final message still says that and why it was recovered.
    private var inspectionRecovered: [String: String] = [:]
    nonisolated static let recoveryHostLimit = 32
    /// Automatic "추가 서버 허용 후 다시 시도" bounds, per logical user attempt (automatic retries do not reset them).
    nonisolated static let autoRecoveryMaxRounds = 8
    nonisolated static let autoRecoveryMaxHosts = 32
    /// '속도 측정' (memory only; see Engine/speed.py).
    @Published public private(set) var speedTest = SpeedTestState()
    @Published public var selectedJobId: String? = nil
    @Published public var selectedTab: TabSelection = .browser {
        didSet {
            if oldValue != selectedTab && (oldValue == .browser || oldValue == .saw || selectedTab == .browser || selectedTab == .saw) {
                browserWindow?.makeFirstResponder(nil)
            }
            if selectedTab != .browser {
                resetEmptyBrowserWindowClose()
                cancelPendingPopupBurstFocus()
                if isTabOverviewPresented {
                    isTabOverviewPresented = false
                }
            }
        }
    }
    @Published public var destinationFolder: String
    nonisolated static let defaultMaxConcurrentJobs = 3
    nonisolated static let minConcurrentJobs = 1
    nonisolated static let maxAllowedConcurrentJobs = 8
    nonisolated static let maxConcurrentJobsKey = "maxConcurrentJobs"
    @Published public var maxConcurrentJobs: Int {
        didSet {
            let clamped = max(Self.minConcurrentJobs, min(Self.maxAllowedConcurrentJobs, maxConcurrentJobs))
            if maxConcurrentJobs != clamped {
                maxConcurrentJobs = clamped
            }
            if config.usesUserDefaults {
                HTDBrowserDefaults.standard.set(clamped, forKey: Self.maxConcurrentJobsKey)
            }
            processQueue()
        }
    }

    @Published public var engineHealth: EngineHealthStatus = EngineHealthStatus()
    @Published public var urlInput: String = ""
    @Published public var alertMessage: String? = nil
    @Published public var showingAlert: Bool = false
    /// Set when an engine process group could not be confirmed gone; the queue will not start new work.
    @Published public var queueBlockedReason: String? = nil
    /// Attach the app's own login session to the address typed in the main bar (only offered while a session exists).
    @Published public var useLoginSessionForInput: Bool = false
    /// Nonmodal feedback for drag-and-drop or batch ingestion (auto-dismissed; avoids popping alerts per item).
    @Published public var dropFeedback: String? = nil
    /// Per-tab mobile browsing mode (profile + orientation). Nil means normal desktop mode.
    @Published public var tabMobileModes: [UUID: TabMobileMode] = [:]

    public func mobileMode(for tabID: UUID) -> TabMobileMode? {
        tabMobileModes[tabID]
    }

    func setMobileMode(_ mode: TabMobileMode?, for model: LoginBrowserModel) {
        let previous = tabMobileModes[model.tabID]
        if let mode {
            tabMobileModes[model.tabID] = mode
        } else {
            tabMobileModes.removeValue(forKey: model.tabID)
        }
        model.applyMobileEmulation(mode)
        guard let wv = model.webView else { return }
        if previous?.profile == mode?.profile {
            if let mode, !model.isShowingHome {
                wv.evaluateJavaScript(mode.orientationUpdateScriptSource, in: nil, in: .page, completionHandler: nil)
            }
            return
        }
        // Only reload safe HTTP(S) pages when the profile (or desktop/mobile mode) actually changed.
        guard !model.isShowingHome,
              let url = wv.url ?? model.currentURL,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return
        }
        if wv.isLoading {
            wv.stopLoading()
        }
        wv.load(URLRequest(url: url))
    }

    public func setDropFeedback(_ message: String) {
        dropFeedback = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self.dropFeedback == message {
                self.dropFeedback = nil
            }
        }
    }

    /// "연결 도움" (app-only loopback proxy). Off by default.
    public let connection: ConnectionManager
    /// Per-site "HTTPS 연결 도움" choices of the in-app browser (exact host, unset/on/off).
    let siteRoutes: SiteRouteRules
    /// Helper for the browser's assist route while the global switch is OFF (a site was set to ON). It serves browser
    /// tabs only: downloads, the queue, speed checks and the header switch keep using `connection` alone, and a tab
    /// whose site needs it never falls back to a direct connection when it is not ready.
    let browsingConnection: ConnectionManager
    /// App-owned login session (own persistent WebKit store; cleared only by the user).
    public let session: SessionManager
    /// Separately installed HTT translation extension (see BrowserExtensions.swift); created on first use.
    private lazy var ownExtensions: BrowserExtensionManager = BrowserExtensionManager(appModel: self, persists: config.usesUserDefaults)
    /// 추가 브라우저 창은 확장 컨트롤러를 따로 만들지 않고 주 창의 것을 함께 쓴다(공유 서비스 중복 방지).
    var extensions: BrowserExtensionManager { primaryModel?.extensions ?? ownExtensions }
    /// 확장에 탭 수명 주기를 알리는 통로. 확장 컨트롤러는 창 하나만 알기 때문에 추가 창의 탭은 알리지 않는다.
    private var extensionLifecycle: BrowserExtensionManager? { primaryModel == nil ? ownExtensions : nil }
    /// 일반 브라우저 열린 웹 탭의 로그인 세션을 4분 간격으로 유지한다.
    private lazy var ownSiteLoginKeeper = SiteLoginKeeper(appModel: self)
    var siteLoginKeeper: SiteLoginKeeper { primaryModel?.siteLoginKeeper ?? ownSiteLoginKeeper }

    func setSiteLoginKeepEnabled(_ enabled: Bool, for tab: LoginBrowserModel) {
        let url = tab.webView?.url ?? tab.currentURL
        guard SiteLoginPolicy.isEligible(url) else { return }
        SiteLoginPolicy.setEnabled(enabled, for: url)
        if enabled {
            siteLoginKeeper.resetFailureState(for: url)
            siteLoginKeeper.start()
        }
    }
    /// Open browser tabs (written to disk only by `saveBrowserSession`, once per normal quit). Each tab is its own
    /// LoginBrowserModel with its own WebView, history, candidates and callbacks; they share this app's one session store.
    @Published private(set) var tabs: [LoginBrowserModel]
    /// 이 창의 롤링 탭 자동화. 창마다 하나의 타이머·입력 감시만 가지며, 탭 순서는 매 전환마다 다시 읽는다.
    let rollingTabs = RollingTabs()
    @Published private(set) var selectedTabID: UUID
    static let maxTabs = 20
    /// Hard bound including explicit external addresses: those may go over `maxTabs` by one request's worth, so that
    /// a full restored session neither loses a saved tab nor swallows the address the user just asked to open.
    static let maxOpenTabs = maxTabs + maxExternalURLsPerRequest
    /// Bound of saved and restored tabs, and of what the lounge may open: its bulk lists (up to 30) are added next to
    /// the tabs already open, so a saved session can be larger than the limits above and must come back whole.
    static let maxSessionTabs = 100
    /// 저장 파일에서 되살릴 탭 수의 안전 한도(창당 한도 100과 별개로, 여러 창의 합).
    static let maxStoredSessionTabs = 5000
    /// Whether the browser tab overview grid is shown over the browser content area (memory only).
    @Published public private(set) var isTabOverviewPresented: Bool = false {
        didSet {
            guard oldValue != isTabOverviewPresented else { return }
            if isTabOverviewPresented {
                // 새로 열 때마다 일시 실패한 미리보기에 한 번 더 기회를 준다.
                resetTabPreviewQueue()
                for tab in tabs { tab.resetPreviewForRetry() }
            } else {
                // 닫으면서 탭을 고른 경우를 위해, 선택이 끝난 다음에 남은 작업을 멈춘다.
                Task { @MainActor [weak self] in
                    guard let self, !self.isTabOverviewPresented else { return }
                    self.resetTabPreviewQueue()
                }
            }
        }
    }
    /// Lightweight bounded in-memory page snapshots keyed by tabID (never persisted to disk).
    struct TabThumbnailEntry {
        let tabID: UUID
        let urlString: String
        let sourceURLString: String?
        let attemptId: Int
        let image: NSImage

        init(tabID: UUID, urlString: String, sourceURLString: String? = nil, attemptId: Int, image: NSImage) {
            self.tabID = tabID
            self.urlString = urlString
            self.sourceURLString = sourceURLString
            self.attemptId = attemptId
            self.image = image
        }
    }
    @Published private(set) var tabThumbnails: [UUID: TabThumbnailEntry] = [:]
    private var tabThumbnailGeneration: [UUID: Int] = [:]
    private var tabThumbnailCaptures: Set<UUID> = []
    /// 미리보기를 위해 한 번에 불러오는 뒤쪽 라운지 탭 수.
    private static let maxPreviewLoads = 2
    private var previewRequests: Set<UUID> = []
    /// Overview cards on screen now: asked again after a connection change, since they do not reappear by themselves.
    private var previewVisibleIDs: Set<UUID> = []
    private var previewLoads: [UUID: Date] = [:]
    /// 연결 도움 준비를 기다리기 시작한 시각.
    private var previewRouteWaits: [UUID: Date] = [:]
    private var previewPump: Task<Void, Never>?
    private static let previewLoadLimit: TimeInterval = 10
    private static let previewRouteLimit: TimeInterval = 15
    private static let maxThumbnailWidth: CGFloat = 320
    /// Tab whose address field should take input focus once its view is attached (built-in New Tab only).
    /// BrowserPane consumes and clears it; it is never persisted.
    /// One-shot address-field focus request bound to a tab and (when known) its logical navigation attempt.
    /// `isNewTab`: the tab was just created / reset as a New Tab, so focus applies even if a custom start page loads.
    /// Otherwise (revisiting an empty built-in home) it applies only while the tab still shows an empty home.
    struct AddressFocusRequest: Equatable {
        let tabID: UUID
        let attemptId: Int?   // nil: first launch, the tab is not activated yet (activation opens the start page)
        let isNewTab: Bool
        let isExplicit: Bool

        init(tabID: UUID, attemptId: Int?, isNewTab: Bool = false, isExplicit: Bool = false) {
            self.tabID = tabID
            self.attemptId = attemptId
            self.isNewTab = isNewTab
            self.isExplicit = isExplicit
        }
    }
    @Published private(set) var addressFocusRequest: AddressFocusRequest?
    weak var activeAddressFieldAnchor: AddressFieldAnchorBox?
    /// 웹 앱 전용 창: 같은 ⌘L 키 입력이 두 경로로 들어와도 한 번만 전환한다.
    private var lastWebAppCommandLTimestamp: TimeInterval?
    static func isCommandKey(_ event: NSEvent, keyCode: UInt16, character: String) -> Bool {
        event.type == .keyDown
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
            && (event.keyCode == keyCode || event.charactersIgnoringModifiers?.lowercased() == character)
    }
    func requestAddressFocus(for tab: LoginBrowserModel, isNewTab: Bool = false, isExplicit: Bool = false) {
        if webAppID != nil {
            // 클릭·자동 focus·⌘T 요청은 버리고, 사용자가 직접 누른 ⌘L 만 도구 줄을 보이거나 숨긴다.
            guard let event = NSApp.currentEvent, Self.isCommandKey(event, keyCode: 37, character: "l"),
                  !event.isARepeat, event.timestamp != lastWebAppCommandLTimestamp else { return }
            lastWebAppCommandLTimestamp = event.timestamp
            if webAppToolbarRevealed {
                webAppToolbarRevealed = false
                clearAddressFocusRequest()
                return
            }
            webAppToolbarRevealed = true
        }
        addressFocusRequest = AddressFocusRequest(tabID: tab.tabID, attemptId: tab.logicalAttemptId, isNewTab: isNewTab, isExplicit: isExplicit)
    }
    func clearAddressFocusRequest() { addressFocusRequest = nil }
    @Published public private(set) var downloadInputFocusRequest: Int = 0
    public func requestDownloadInputFocus() {
        downloadInputFocusRequest &+= 1
    }
    /// Burst of permitted popups: track pending focus to select the first popup after popups settle.
    private var pendingPopupBurstFocusTask: Task<Void, Never>?
    private var pendingPopupBurstFirstTabID: UUID?

    private func schedulePopupBurstFocus(firstTabID: UUID, openerID: UUID) {
        if pendingPopupBurstFirstTabID == nil {
            pendingPopupBurstFirstTabID = firstTabID
        }
        pendingPopupBurstFocusTask?.cancel()
        pendingPopupBurstFocusTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 300_000_000)
            } catch {
                return
            }
            guard let self = self else { return }
            guard !Task.isCancelled else { return }
            defer {
                self.pendingPopupBurstFocusTask = nil
                self.pendingPopupBurstFirstTabID = nil
            }
            guard self.selectedTab == .browser,
                  self.selectedTabID == openerID,
                  let targetID = self.pendingPopupBurstFirstTabID,
                  self.tabs.contains(where: { $0.tabID == targetID }) else {
                return
            }
            self.selectTab(targetID)
        }
    }

    private func cancelPendingPopupBurstFocus() {
        pendingPopupBurstFocusTask?.cancel()
        pendingPopupBurstFocusTask = nil
        pendingPopupBurstFirstTabID = nil
    }
    /// Tab opener relationships (child tabID -> opener tabID).
    private var tabOpeners: [UUID: UUID] = [:]
    func setTabOpener(childID: UUID, openerID: UUID) { tabOpeners[childID] = openerID }
    func tabOpener(for childID: UUID) -> UUID? { tabOpeners[childID] }

    /// The ACTIVE browser tab. Everything that used the app's single browser (the browser screen, the video list,
    /// recovery, job context) keeps working through this accessor; changing the selection republishes the AppModel.
    var browser: LoginBrowserModel { tabs.first(where: { $0.tabID == selectedTabID }) ?? tabs[0] }
    /// Tabs with a live page (can issue requests of their own).
    var liveTabCount: Int { tabs.filter { $0.webView != nil && !$0.isShowingHome }.count }
    /// Browser bookmarks and home/start screen settings.
    public let preferences: BrowserPreferences
    /// Preferred AI services catalog, selection, and custom services store.
    public let aiServices: AIServiceStore
    /// Unprivileged side-panel host for third-party AI web chat.
    public let thirdPartyAIHost: ThirdPartyAIPanelHost
    /// Whether the embedded AI side-panel is currently open.
    @Published public var isAIPanelOpen: Bool = false
    /// Whether the passive video candidates popover in the browser toolbar is currently open.
    @Published public var isMediaCandidatePresented: Bool = false
    /// Set when a specific '하나' command routed explicitly to Hana while a non-Hana provider is selected.
    @Published public var temporaryShowHanaPanel: Bool = false {
        didSet {
            // 추가 창에서 쓴 값도 패널을 가진 주 모델의 것이다.
            if let primary = primaryModel, primary.temporaryShowHanaPanel != temporaryShowHanaPanel {
                primary.temporaryShowHanaPanel = temporaryShowHanaPanel
            }
        }
    }
    /// 비서 대화창이 붙어 있는 창(그 창 모델의 `ownerUUID`). nil 이면 주 창. 추가 창 모델은 주 모델의 값을 그대로 따라 본다.
    @Published var assistantHostID: UUID?
    private var primaryAssistantHostObservation: AnyCancellable?
    /// 비서 대화창(공유 패널 하나)을 이 창에 보여야 하는지.
    var hostsAssistantDock: Bool {
        if let id = assistantHostID { return id == ownerUUID }
        return !isSatellite
    }
    /// Transient queue of batch tabs opened for navigation across candidate panels.
    @Published private var batchMediaTabs: [(id: UUID, url: URL)] = []
    /// Sanitized diagnostic trace (memory ring + `<storeDirectory>/Diagnostics`), see Diagnostics.swift.
    let diagnostics: DiagnosticsStore
    /// True from pressing '진단 로그 내보내기' until the ZIP is written or the save panel is dismissed.
    @Published public private(set) var diagnosticsExportBusy = false
    /// Supervised AI Work (SAW) persistent project workspace with independent tab pools.
    private var _sawWorkspace: SAWWorkspace?
    var sawWorkspace: SAWWorkspace {
        if let primary = primaryModel { return primary.sawWorkspace }
        if let existing = _sawWorkspace { return existing }
        let ws = SAWWorkspace(appModel: self)
        _sawWorkspace = ws
        return ws
    }

    /// All browser tabs including ordinary tabs, the tabs of every additional browser window and all active SAW project session tabs.
    var allBrowserTabs: [LoginBrowserModel] {
        if let primary = primaryModel { return primary.allBrowserTabs }
        var list = tabs
        for satellite in liveSatellites { list.append(contentsOf: satellite.tabs) }
        if let ws = _sawWorkspace {
            for session in ws.sessions.values {
                list.append(contentsOf: session.tabs)
            }
        }
        return list
    }

    /// 모든 브라우저 창의 사용자에게 보이는 탭(주 창 + 추가 창).
    var allPageTabs: [LoginBrowserModel] {
        if let primary = primaryModel { return primary.allPageTabs }
        return pageTabs + liveSatellites.flatMap(\.pageTabs)
    }

    /// 창마다 지금 보이는 탭(연결 방식이 바뀌어 탭을 다시 열 때 각 창의 보이는 탭을 먼저 연다).
    private var allSelectedTabIDs: Set<UUID> {
        if let primary = primaryModel { return primary.allSelectedTabIDs }
        var ids: Set<UUID> = [selectedTabID]
        for satellite in liveSatellites { ids.insert(satellite.selectedTabID) }
        return ids
    }

    // MARK: - 추가 브라우저 창(⌘N·탭 분리)

    /// 이 모델이 추가 브라우저 창의 모델이면 서비스(작업 대기열·연결 도움·세션·확장·플래너·라운지)를 가진 주 모델.
    /// 추가 창은 자기 탭 묶음과 창 상태만 따로 갖고 나머지는 주 모델의 것을 그대로 쓴다(중복 생성 없음).
    private(set) weak var primaryModel: AppModel?
    private var primaryAIPanelObservation: AnyCancellable?
    var isSatellite: Bool { primaryModel != nil }
    /// 설치한 웹 앱의 전용 창이면 그 앱 ID. 다른 창의 탭을 받지 않고, 저장·두 번 누르기 호출 대상에서 빠진다.
    var webAppID: UUID?
    /// 웹 앱 전용 창은 사이트만 보인다. 주소 입력(⌘L 등)을 부른 동안에만 기존 도구 줄과 상태 줄을 잠시 보인다.
    @Published var webAppToolbarRevealed = false
    private struct WeakAppModel { weak var model: AppModel? }
    private var satelliteRefs: [WeakAppModel] = []
    /// 주 모델이 거느린 열린 추가 창 모델(생성 순서).
    var liveSatellites: [AppModel] {
        satelliteRefs.compactMap(\.model)
    }
    /// 작업 대기열·엔진·다운로드를 소유한 모델(주 모델).
    var serviceOwner: AppModel { primaryModel ?? self }
    /// 이 창이 사라져 달라고 요청할 때(마지막 탭이 닫힘 등) 창 쪽에서 처리하는 연결.
    var onRequestWindowClose: (() -> Void)?
    /// Keys (never values) of the last engine context, for diagnostics/verification.
    private(set) var debugLastContextKeys: [String] = []

    private enum RunKind { case extract, download, record, publish }

    private final class ActiveRun {
        let jobId: String
        let generation: Int
        let kind: RunKind
        let startedAt = Date()
        var handle: EngineTaskHandle?
        var onCancel: (() -> Void)?
        var publishControl: PublishControl?
        /// Pause/cancel/delete/quit: the outcome may never be promoted to success.
        var userStopped = false
        /// "녹화 마치고 저장": cooperative finish. Deliberately separate from `userStopped`, because a finished
        /// recording is still decided by the engine's terminal event and the normal exit checks.
        var gracefulFinish = false
        var terminal: String?
        var terminalPayload: [String: Any] = [:]
        var extractPayload: [String: Any]?
        /// Integrated first path (analysis + transfer in one engine process); `integratedDelegate` = the engine's own
        /// pre-transfer hand-over to the separated procedure (not a terminal outcome).
        var integrated = false
        var integratedDelegate: String?
        /// Set when this run is one of the independent technique executors instead of the engine.
        var executor: TechniqueExecutorID?
        /// Set when this run is the common inspection (htd-tech-hantool --inspect-file) of the result that `inspectedRun`
        /// reported as verified. It never downloads or changes anything; the judged run's outcome is completed from here.
        var inspectedRun: ActiveRun?
        var inspectedResult: EngineTaskResult?
        var restoreStateOnStop: JobState?
        /// Proxy client tag of this run ("j<n>"), so the helper's refusals are bound to this run only.
        var proxyClient = ""
        var helperGeneration = 0
        /// Set only for one probe of a parallel assist analysis: its coordinating run, forced route and failure sink.
        var parent: ActiveRun?
        var forcedRoute: BrowsingRoute?
        var abort: ((String) -> Void)?
        var probeDone = false
        /// Diagnostics only: what this run asked for, and what the exact context submitted to the engine carried.
        var requestedContext: DiagAttachment?
        var attachedContext: DiagAttachment?
        /// Diagnostics only: what is written about this run (method, route, times); no decision reads it.
        var diag = DiagRunLink()
        init(jobId: String, generation: Int, kind: RunKind) {
            self.jobId = jobId
            self.generation = generation
            self.kind = kind
        }
    }

    @Published private var activeRuns: [String: ActiveRun] = [:]
    private var isProcessingQueue = false
    private var runSerial = 0
    private var uncleanProcessGroups: [pid_t: EngineTaskHandle] = [:]
    private var hasUnresolvedUnknownCleanup = false
    private var priorNonCleanupBlocker: String? = nil
    private static let engineCleanupBlockedMessage = "엔진 하위 프로세스가 종료되었는지 확인하지 못했습니다. 설정 및 진단에서 '엔진 정리 재확인' 후 다시 시작해 주세요."
    public let config: AppConfiguration
    private let storeURL: URL
    var thumbnailDirectory: URL { config.storeDirectory.appendingPathComponent("thumbnails", isDirectory: true) }

    /// Exact scoped sidecar URL (`<storeDirectory>/support-catalog.json`); respects isolated `HTTPSDOWN_APP_SUPPORT_DIR`.
    public var supportCatalogSidecarURL: URL {
        config.storeDirectory.appendingPathComponent("support-catalog.json", isDirectory: false)
    }

    /// Automatic recovery used so far by one logical user attempt (job id → rounds and exact hosts allowed).
    private struct AutoRecoveryBudget {
        var rounds = 0
        var hosts = 0
    }
    private var autoRecoveryBudgets: [String: AutoRecoveryBudget] = [:]
    private var jobTransportRoutes: [String: BrowsingRoute] = [:]
    private var jobStoreIsAlternate: [String: Bool] = [:]
    private var jobDirectRetried: [String: DiagReason] = [:]
    /// Memory only. Jobs whose running attempt used connection assist: every automatic retry keeps it.
    private var assistPinnedJobs: Set<String> = []
    /// Memory only. The generation at which an assist job failed with nothing left to try automatically.
    private var assistExhausted: [String: Int] = [:]
    /// Memory only. Jobs the user explicitly asked to receive without assist, with the route to restore afterwards.
    private var directChosenJobs: [String: BrowsingRoute?] = [:]
    /// FC2 content page only: delayed retries already used per job and stage ("<jobId>:extract" / "<jobId>:download").
    /// Bounded by `fc2ResetRetryDelays`; cleared by a genuinely new user attempt (`resetAutoRecovery`).
    private var fc2ResetRetryCounts: [String: Int] = [:]
    /// Verification probe only: called when a delayed FC2 retry is scheduled (stage, 1-based retry number, delay).
    var debugFC2ResetRetryScheduled: ((String, Int, TimeInterval) -> Void)?
    nonisolated static let fc2ResetRetryDelays: [TimeInterval] = [2, 3, 4, 5, 6, 8, 10, 10, 10, 10, 10, 10]
    /// Job id → generation of an automatic retry that waits for the helper's `policyApplied` (kept out of the queue
    /// until then; removed by cancel/pause/delete/retry/quit, so a late acknowledgement starts nothing).
    private var autoRecoveryWaiting: [String: Int] = [:]
    /// Verification probe only: called right before an automatic retry awaits the helper.
    var debugAutoRecoveryWillAwait: ((String) -> Void)?

    /// In-memory dependency plan for trusted owned engine fallback (bound to clean extract completion).
    private struct DependencyPlan {
        let jobId: String
        let generation: Int
        let helperGeneration: Int
        let hosts: [String]
    }
    private var dependencyPlans: [String: DependencyPlan] = [:]

    /// The one user-started speed measurement (never concurrent with a job: the queue waits while it runs).
    private final class SpeedRun {
        let generation: Int
        let viaHelper: Bool
        var handle: EngineTaskHandle?
        var stopped = false
        /// Proxy client tag ("s<n>") and helper generation pinned at start (helper mode only).
        var client = ""
        var helperGeneration = 0
        var result: [String: Any]?
        var engineError: String?
        init(generation: Int, viaHelper: Bool) {
            self.generation = generation
            self.viaHelper = viaHelper
        }
    }
    private var speedRun: SpeedRun?
    private var speedSerial = 0

    /// True while an engine process or publish is in flight.
    public var hasActiveRun: Bool { primaryModel?.hasActiveRun ?? !activeRuns.isEmpty }

    /// True from '속도 측정' until the measurement's own process group is gone.
    public var isMeasuringSpeed: Bool { primaryModel?.isMeasuringSpeed ?? (speedRun != nil) }

    /// Generation of the running measurement (verification probes: a second press must not start another).
    var debugSpeedRunGeneration: Int? { speedRun?.generation }

    /// Engine handle of an active task (diagnostics and verification probes; serial compatibility).
    var debugActiveHandle: EngineTaskHandle? { activeRuns.values.compactMap { $0.handle }.first }

    /// Engine handle of the active task for a specific job (if running).
    func debugActiveHandle(for jobId: String) -> EngineTaskHandle? { activeRuns[jobId]?.handle }

    public init(configuration: AppConfiguration = .production()) {
        let firstTab = LoginBrowserModel()
        firstTab.startTarget = .newWindow
        self.connection = ConnectionManager()
        self.browsingConnection = ConnectionManager()
        self.tabs = [firstTab]
        self.selectedTabID = firstTab.tabID
        self.addressFocusRequest = AddressFocusRequest(tabID: firstTab.tabID, attemptId: nil, isNewTab: true)   // launch: built-in New Tab takes address focus
        self.visitHistory = VisitHistoryStore(directory: configuration.storeDirectory)
        self.browserSessionStore = BrowserSessionStore(directory: configuration.storeDirectory)
        self.config = configuration
        self.session = SessionManager(persistent: configuration.usesUserDefaults)
        self.siteRoutes = SiteRouteRules(persists: configuration.usesUserDefaults)
        if configuration.usesUserDefaults,
           let saved = HTDBrowserDefaults.standard.string(forKey: "destinationFolder") {
            self.destinationFolder = saved
        } else {
            self.destinationFolder = configuration.defaultDestination
        }
        if configuration.usesUserDefaults {
            if let saved = HTDBrowserDefaults.standard.object(forKey: Self.maxConcurrentJobsKey) {
                let intVal = (saved as? NSNumber)?.intValue ?? Self.defaultMaxConcurrentJobs
                self.maxConcurrentJobs = max(Self.minConcurrentJobs, min(Self.maxAllowedConcurrentJobs, intVal))
            } else {
                self.maxConcurrentJobs = Self.defaultMaxConcurrentJobs
            }
        } else {
            self.maxConcurrentJobs = Self.defaultMaxConcurrentJobs
        }
        // The old "maxConcurrentFragments" preference stays in UserDefaults untouched but is deprecated and never read.
        try? FileManager.default.createDirectory(at: configuration.storeDirectory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.createDirectory(at: configuration.workRoot, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        self.storeURL = configuration.storeDirectory.appendingPathComponent("jobs.json")
        self.preferences = BrowserPreferences(storeDirectory: configuration.storeDirectory)
        self.aiServices = AIServiceStore(storeDirectory: configuration.storeDirectory)
        self.thirdPartyAIHost = ThirdPartyAIPanelHost()
        self.diagnostics = DiagnosticsStore(
            directory: configuration.storeDirectory.appendingPathComponent("Diagnostics", isDirectory: true))
        // Derived bookmark icon/color cache lives in this configuration's own store directory (isolated runs never touch production).
        BookmarkAppearanceManager.shared.configurePersistence(
            fileURL: configuration.storeDirectory.appendingPathComponent(BookmarkAppearanceManager.cacheFileName, isDirectory: false))

        loadJobs()
        if configuration.refreshHealthOnLaunch { refreshEngineHealth() }
        firstTab.appModel = self
        rollingTabs.appModel = self
        rollingTabs.startIfEnabled()
        rollingTabsObservation = rollingTabs.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        connection.onStatusChange = { [weak self] in
            guard let self = self, !self.suppressTabStatusCallback else { return }
            if self.connection.enabled, case .failed = self.connection.status, !self.hasActiveRun && !self.isMeasuringSpeed {
                self.setConnectionAssist(false)
                return
            }
            self.speedConnectionChanged()
            self.processQueue()
            for tab in self.allBrowserTabs { tab.connectionStatusChanged() }
        }
        browsingConnection.onStatusChange = { [weak self] in
            guard let self = self, !self.suppressTabStatusCallback else { return }
            if self.browsingConnection.isReady { self.resetStaleAlternateRouteTabs() }
            for tab in self.allBrowserTabs { tab.connectionStatusChanged() }
        }
        // The user's last "HTTPS 연결 도움" choice (production only; isolated runs start off and never touch preferences).
        connection.persistsChoice = configuration.usesUserDefaults
        // Opt-in browser TLS retry (default off) is applied to both route helpers before they start.
        connection.setAutoRetryTLS(preferences.autoRetryTLS)
        browsingConnection.setAutoRetryTLS(preferences.autoRetryTLS)
        if configuration.usesUserDefaults && ConnectionManager.savedChoice() {
            connection.setEnabled(true)
        }
        processQueue()
        // Eagerly initialize SAW workspace and scheduler once configs and stores are ready
        _ = sawWorkspace
        attachAssistantPlanner()
        session.onLoginContinuityAccessIssue = { [weak self] issue in
            self?.browser.notice = issue
        }
        if let existingIssue = session.loginContinuityAccessIssue {
            browser.notice = existingIssue
        }
        // 하나 계정 동기화(이 Mac 에서 켠 경우에만 동작). 격리 실행에는 두지 않는다.
        if configuration.usesUserDefaults {
            profileSync = HanaProfileSync(appModel: self, directory: configuration.storeDirectory)
            let store = LoungeStore(transport: HanaLoungeTransport(), origin: .hana, preferences: preferences,
                                    directory: configuration.storeDirectory.appendingPathComponent("Lounge", isDirectory: true),
                                    defaults: HTDBrowserDefaults.standard, locate: {
                let locator = OneShotLocation()
                guard case .success(let found) = await locator.fetch(timeout: 30) else { return nil }
                return .rounded(latitude: found.latitude, longitude: found.longitude)
            })
            store.reader = LoungeReaderHost(origin: .hana, dataStore: HanaPanelHost.shared.webView.configuration.websiteDataStore)
            attachLounge(store)
            store.start(cookieStore: HanaPanelHost.shared.webView.configuration.websiteDataStore.httpCookieStore)
        }
        observeHomeLoungeScreens()
    }

    /// 추가 브라우저 창용 모델. 작업 대기열·엔진·연결 도움·로그인 세션·기록·즐겨찾기·설정은 모두 `primary` 의 것을 그대로 쓰고
    /// (같은 객체를 가리키므로 두 번 만들어지거나 같은 파일을 두 곳에서 덮어쓰지 않는다), 이 창의 탭 묶음과 화면 상태만 따로 가진다.
    /// `adopting` 이 있으면 그 탭(웹뷰·기록·로그인 그대로)이 첫 탭이 되고, 없으면 새 창 시작 화면의 빈 탭 하나로 시작한다.
    init(satelliteOf primary: AppModel, adopting adopted: LoginBrowserModel? = nil) {
        let firstTab = adopted ?? LoginBrowserModel()
        if adopted == nil { firstTab.startTarget = .newWindow }
        self.connection = primary.connection
        self.browsingConnection = primary.browsingConnection
        self.tabs = [firstTab]
        self.selectedTabID = firstTab.tabID
        self.addressFocusRequest = adopted == nil
            ? AddressFocusRequest(tabID: firstTab.tabID, attemptId: nil, isNewTab: true) : nil
        self.visitHistory = primary.visitHistory
        self.browserSessionStore = primary.browserSessionStore
        self.config = primary.config
        self.session = primary.session
        self.siteRoutes = primary.siteRoutes
        self.destinationFolder = primary.destinationFolder
        self.maxConcurrentJobs = primary.maxConcurrentJobs
        self.storeURL = primary.storeURL
        self.preferences = primary.preferences
        self.aiServices = primary.aiServices
        self.thirdPartyAIHost = primary.thirdPartyAIHost
        self.diagnostics = primary.diagnostics
        self.primaryModel = primary
        // 이 창은 저장된 탭을 되살리지도(주 창만), 첫 화면을 라운지로 미루지도 않는다.
        self.browserSessionPending = false
        self.awaitsFirstBrowserScreen = false
        firstTab.appModel = self
        rollingTabs.appModel = self
        rollingTabs.startIfEnabled()
        rollingTabsObservation = rollingTabs.objectWillChange.sink { [weak self] in
            self?.objectWillChange.send()
        }
        primary.satelliteRefs.removeAll { $0.model == nil }
        primary.satelliteRefs.append(WeakAppModel(model: self))
        observeHomeLoungeScreens()
        // 하나 연결이 풀리면 이 창의 라운지도 걷는다(주 창은 자기 관찰에서 처리한다).
        satelliteConnectionObservation = HanstreePlaygroundStore.shared.$isConnected.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] connected in
                MainActor.assumeIsolated {
                    guard let self, !connected, self.isLoungePresented else { return }
                    self.isLoungePresented = false
                    self.releaseSatelliteLoungePresence()
                }
            }
        // 비서 패널은 주 창에만 있다. 이 창의 비서 단추가 주 창의 열림 상태를 그대로 보이게 한다(누르면 주 창의 패널을 연다·닫는다).
        primaryAIPanelObservation = primary.$isAIPanelOpen.removeDuplicates().sink { [weak self] open in
            MainActor.assumeIsolated { self?.isAIPanelOpen = open }
        }
        primaryAssistantHostObservation = primary.$assistantHostID.removeDuplicates().sink { [weak self] id in
            MainActor.assumeIsolated { self?.assistantHostID = id }
        }
    }

    /// 추가 창이 닫힐 때: 이 창의 탭을 정리하고 주 모델의 목록에서 뺀다. 탭을 다른 창으로 옮긴 뒤라면 `tabs` 에 남은 것만 정리된다.
    func satelliteWindowDidClose() {
        guard let primary = primaryModel else { return }
        rollingTabs.suspend()
        // 이 창에 붙어 있던 비서 대화창은 주 창으로 돌려보낸다(열림 상태와 대화는 그대로).
        if primary.assistantHostID == ownerUUID { primary.assistantHostID = nil }
        cancelPendingPopupBurstFocus()
        clearAllTabThumbnails()
        isLoungePresented = false
        releaseSatelliteLoungePresence()
        satelliteConnectionObservation = nil
        satelliteLoungeReader?.reset()
        satelliteLoungeReader = nil
        for tab in tabs {
            tab.webView?.stopLoading()
            tab.teardown()
        }
        tabOpeners.removeAll()
        primary.satelliteRefs.removeAll { $0.model == nil || $0.model === self }
        primary.objectWillChange.send()
    }

    private(set) var profileSync: HanaProfileSync?

    // MARK: - 라운지(네이티브 화면)

    private var _lounge: LoungeStore?
    /// 추가 창은 주 모델의 라운지 스토어(데이터·계정·공유)를 그대로 쓰고, 보이는 상태와 모아보기 웹뷰만 창마다 따로 가진다.
    private var sharedLoungeStore: LoungeStore? { primaryModel?._lounge ?? _lounge }
    var lounge: LoungeStore? { HanstreePlaygroundStore.shared.isConnected ? sharedLoungeStore : nil }
    var supportsFavoritesHome: Bool { sharedLoungeStore != nil }
    /// 이 창에 붙일 모아보기 화면. 주 창은 스토어의 것, 추가 창은 창마다 따로 만든 것(웹뷰 하나를 여러 창에 붙이지 않는다).
    var loungeReader: LoungeReaderHost? {
        guard let store = lounge else { return nil }
        guard isSatellite else { return store.reader }
        if satelliteLoungeReader == nil {
            let reader = LoungeReaderHost(origin: store.origin,
                                          dataStore: HanstreePlaygroundStore.shared.activeStore)
            reader.tabRoom = { [weak self] in self?.loungeTabRoom ?? 0 }
            satelliteLoungeReader = reader
        }
        return satelliteLoungeReader
    }
    private var satelliteLoungeReader: LoungeReaderHost?
    private var satellitePresentsLounge = false
    private var satelliteConnectionObservation: AnyCancellable?
    /// 라운지가 지금 탭의 페이지 자리에 보이는지. 탭과 페이지는 그대로 남는다.
    @Published private(set) var isLoungePresented = false
    private var loungeObservation: AnyCancellable?
    private var playgroundConnectionObservation: AnyCancellable?
    private var playgroundCheckObservation: AnyCancellable?
    private var sawFirstSessionCheck = false
    /// 실행 직후에는 놀이터 로그인을 서버가 확인하기 전이라 `lounge` 가 아직 nil 이다(`isConnected` 는 매 실행 false 로 시작).
    /// 지난번에 로그인했던 Mac 이면 이 확인이 끝날 때까지 첫 화면을 라운지로 간주해, 되살린 탭이 라운지 뒤에서 미리 불리지 않게 한다.
    /// 확인이 끝나면(로그인·미로그인·일시 실패 모두) 풀려서, 라운지가 없으면 탭이 보통대로 열린다.
    @Published private var awaitsFirstSessionVerdict = false
    /// The fixed favorites home owns its address field but is not an open page.
    @Published private(set) var favoritesHome: LoginBrowserModel?
    private var returnToFavoritesHome = false
    var isFavoritesHomeVisible: Bool { favoritesHome != nil && !isTabOverviewPresented && !isLoungePresented && selectedTab == .browser }
    var displayedBrowser: LoginBrowserModel {
        if isFavoritesHomeVisible, let favoritesHome { return favoritesHome }
        return browser
    }

    func selectFavoritesHome(focusAddress: Bool = true) {
        resetEmptyBrowserWindowClose()
        guard supportsFavoritesHome else { openExplicitBlankTab(); return }
        selectedTab = .browser
        isTabOverviewPresented = false
        if pageTabs.isEmpty {
            returnToFavoritesHome = true
        }
        if favoritesHome == nil {
            let home = LoginBrowserModel()
            home.skipStartPage = true
            home.appModel = self
            favoritesHome = home
        }
        setLoungePresented(false, why: .favoritesHome)
        if !focusAddress {
            clearAddressFocusRequest()
        } else if let home = favoritesHome {
            requestAddressFocus(for: home, isExplicit: true)
        }
    }

    func pressFavoritesButton() {
        if !supportsFavoritesHome || isFavoritesHomeVisible { openExplicitBlankTab() }
        else { selectFavoritesHome() }
    }

    func openExplicitBlankTab() {
        resetEmptyBrowserWindowClose()
        if webAppID != nil { return }   // 웹 앱 전용 창의 ⌘T: 빈 탭도 주소줄도 없이 무시한다.
        if supportsFavoritesHome, let blank = pageTabs.first(where: { $0.isShowingHome && $0.currentURL == nil }) {
            selectTab(blank.tabID)
            requestAddressFocus(for: blank, isNewTab: true, isExplicit: true)
            return
        }
        guard pageTabs.count < Self.maxTabs else {
            displayedBrowser.notice = "더 이상 탭을 열 수 없습니다. (최대 \(Self.maxTabs)개)"
            return
        }
        // + and Cmd-T create a blank page for typing; other launch routes keep their start-page preference.
        if let tab = newTab(explicitURL: supportsFavoritesHome) { requestAddressFocus(for: tab, isNewTab: true, isExplicit: true) }
    }

    /// 탭 줄 놀이터 버튼이 이 창에서 연 탭(저장하지 않는다).
    @Published private var playgroundTabID: UUID?
    /// 그 탭의 주소가 바뀌면 버튼 표시도 다시 그린다.
    private var playgroundURLObservation: AnyCancellable?

    /// 그 탭이 이 창에 남아 있고 지금도 공식 놀이터 origin 일 때만 돌려준다.
    var playgroundTab: LoginBrowserModel? {
        pageTabs.first {
            $0.tabID == playgroundTabID
                && HanstreePlaygroundStore.isCanonicalOrigin($0.currentURL ?? URL(string: $0.address))
        }
    }

    /// 놀이터 고정 주소를 이 창의 보통 탭으로 열고, 이미 열어 둔 탭이 있으면 그 자리로 돌아간다.
    /// 쿠키·세션은 읽거나 바꾸지 않는다.
    func openPlaygroundTab() {
        guard HanstreePlaygroundStore.shared.isConnected else { return }
        resetEmptyBrowserWindowClose()
        restoreBrowserSessionIfNeeded()
        selectedTab = .browser
        if let tab = playgroundTab {
            selectTab(tab.tabID)
            return
        }
        guard pageTabs.count < Self.maxTabs else {
            displayedBrowser.notice = "더 이상 탭을 열 수 없습니다. (최대 \(Self.maxTabs)개)"
            return
        }
        guard let tab = newTab(explicitURL: true) else { return }
        playgroundTabID = tab.tabID
        playgroundURLObservation = tab.$currentURL.removeDuplicates().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
        clearAddressFocusRequest()
        tab.open(HanstreePlaygroundStore.canonicalOriginString)
    }

    /// A valid navigation promotes the draft itself to a page, preserving its address and navigation request.
    func beginFavoritesNavigation(_ tab: LoginBrowserModel) -> Bool {
        resetEmptyBrowserWindowClose()
        guard favoritesHome === tab else {
            if supportsFavoritesHome && !isLoungePresented && pageTabs.count == 1 && pageTabs.first === tab && tab.isShowingHome && tab.currentURL == nil {
                returnToFavoritesHome = true
            }
            return true
        }
        guard pageTabs.count < Self.maxTabs else {
            tab.notice = "더 이상 탭을 열 수 없습니다. (최대 \(Self.maxTabs)개)"
            return false
        }
        let backing = isBackingOnly ? tabs[0] : nil
        let previous = browser
        let index = tabs.firstIndex { $0.tabID == selectedTabID } ?? tabs.count - 1
        captureTabThumbnail(for: previous, force: true)
        previous.didDeactivate()
        tabs.insert(tab, at: index + 1)
        selectedTabID = tab.tabID
        favoritesHome = nil
        extensionLifecycle?.tabOpened(tab)
        extensionLifecycle?.tabActivated(tab, previous: previous)
        if let backing { discardBackingTab(backing) }
        clearAddressFocusRequest()
        return true
    }

    private func leaveFavoritesHome() {
        favoritesHome?.teardown()
        favoritesHome = nil
    }

    /// 라운지가 있는 앱은 열린 페이지가 없어도 모델 하나를 둔다(`browser`의 불변식). 이 ID의 모델이 유일한 동안은
    /// 탭이 아니다: 탭 줄·모아보기에 보이지 않고 라운지를 걷어 드러내지도 않는다. 홈을 벗어나면 보통 탭이 된다.
    @Published private var backingTabID: UUID?
    private var backingObservation: AnyCancellable?
    private var isBackingOnly: Bool { tabs.count == 1 && tabs[0].tabID == backingTabID }
    /// 사용자에게 보이는 탭.
    var pageTabs: [LoginBrowserModel] { isBackingOnly ? [] : tabs }

    private func markBackingTab(_ tab: LoginBrowserModel) {
        backingTabID = tab.tabID
        backingObservation = tab.$isShowingHome.filter { !$0 }.first().sink { [weak self] _ in
            MainActor.assumeIsolated { self?.revealBackingTab() }
        }
    }

    /// 사용자가 이 모델에서 바로 이동하려 할 때(주소·즐겨찾기·외부 주소·홈) 보통 탭으로 바꾼다.
    private func revealBackingTab() {
        guard backingTabID != nil else { return }
        backingTabID = nil
        backingObservation = nil
    }

    /// 새 탭이 뒤에 붙은 다음, 한 번도 탭이 아니었던 모델을 치운다.
    private func discardBackingTab(_ tab: LoginBrowserModel) {
        revealBackingTab()
        removeTabThumbnail(for: tab.tabID)
        tab.teardown()
        tabs.removeAll { $0 === tab }
        extensionLifecycle?.tabClosed(tab)
    }

    /// 라운지 닫힘 진단용 고정 사유 식별자(정적 문자열만 기록한다).
    enum LoungeCloseReason: String {
        case store = "store_or_user"
        case user = "user_close"
        case shiftShortcut = "shift_shortcut"
        case toggle = "toggle"
        case tabSelect = "tab_select"
        case newTab = "new_tab"
        case externalURL = "external_url"
        case tabOverview = "tab_overview"
        case favoritesHome = "favorites_home"
        case navigation = "navigation"
        case authRevoked = "auth_revoked"
        case noStore = "no_store"
    }
    private var pendingLoungeCloseReason: LoungeCloseReason = .store
    private static let loungeLog = Logger(subsystem: "com.local.screentranslator", category: "lounge")
    private func logLoungeClosed(_ reason: LoungeCloseReason) {
        Self.loungeLog.notice("lounge closed: \(reason.rawValue, privacy: .public)")
    }

    func attachLounge(_ store: LoungeStore) {
        _lounge = store
        if awaitsFirstBrowserScreen, lounge != nil, tabs.count == 1, tabs[0].isShowingHome, tabs[0].address.isEmpty { markBackingTab(tabs[0]) }
        store.canClose = { [weak self] in self?.isBackingOnly != true || self?.favoritesHome != nil }
        store.onUserClose = { [weak self] in self?.closeLounge() }
        store.onNotice = { [weak self] text in self?.browser.notice = text }
        store.reader?.tabRoom = { [weak self] in self?.loungeTabRoom ?? 0 }
        loungeObservation = store.$isOpen.removeDuplicates().sink { [weak self] open in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.lounge != nil else {
                    if self.isLoungePresented { self.logLoungeClosed(.noStore) }
                    self.isLoungePresented = false
                    return
                }
                if open {
                    if self.pageTabs.isEmpty {
                        self.returnToFavoritesHome = false
                    }
                    self.leaveFavoritesHome()
                    if self.selectedTab != .browser { self.selectedTab = .browser }
                    if self.isTabOverviewPresented { self.isTabOverviewPresented = false }
                    self.clearAddressFocusRequest()
                    self.isMediaCandidatePresented = false
                    self.browserWindow?.makeFirstResponder(nil)
                }
                let wasPresented = self.isLoungePresented
                self.isLoungePresented = open
                if !open {
                    if wasPresented { self.logLoungeClosed(self.pendingLoungeCloseReason) }
                    self.pendingLoungeCloseReason = .store
                    self.browser.scheduleAutoLoginIfNeeded()
                }
            }
        }
        let playground = HanstreePlaygroundStore.shared
        if !playground.isConnected, awaitsFirstBrowserScreen,
           UserDefaults.standard.bool(forKey: "hanstreePlaygroundConnected") {
            awaitsFirstSessionVerdict = true
            // 확인이 시작도 끝도 하지 않는 경우에도 첫 화면이 영영 비어 있지 않게 한다.
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                MainActor.assumeIsolated { self?.awaitsFirstSessionVerdict = false }
            }
            playgroundCheckObservation = playground.$isChecking
                .removeDuplicates()
                .receive(on: RunLoop.main)
                .sink { [weak self] checking in
                    MainActor.assumeIsolated {
                        guard let self, self.awaitsFirstSessionVerdict else { return }
                        if checking { self.sawFirstSessionCheck = true }
                        else if self.sawFirstSessionCheck { self.awaitsFirstSessionVerdict = false }
                    }
                }
        }
        playgroundConnectionObservation = playground.$isConnected
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] connected in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.objectWillChange.send()
                    if connected {
                        self.awaitsFirstSessionVerdict = false
                        if self.isAIPanelOpen, self.activeAIPanelIsHana, self.thirdPartyAIHost.isPanelOpen {
                            self.setAIPanelOpen(true)
                        }
                        if self.awaitsFirstBrowserScreen, self.tabs.count == 1, self.tabs[0].isShowingHome, self.tabs[0].address.isEmpty {
                            self.markBackingTab(self.tabs[0])
                        }
                        if self.awaitsFirstBrowserScreen {
                            self.setLoungePresented(true)
                        }
                    } else {
                        self.revealBackingTab()
                        if self.isLoungePresented {
                            self.logLoungeClosed(.authRevoked)
                            self.isLoungePresented = false
                        }
                        self._lounge?.close()
                        // selectedService already reflects the disconnected fallback here.
                        let wasHanaPanel = self.isAIPanelOpen && (self.temporaryShowHanaPanel
                            || HanaPanelHost.shared.isPanelOpen || self.aiServices.selectedServiceID == CuratedAIServices.hanaID)
                        self.temporaryShowHanaPanel = false
                        if wasHanaPanel {
                            if self.aiServices.enabledServices.contains(where: { $0.id == self.aiServices.selectedService.id }) {
                                self.setAIPanelOpen(true)
                            } else {
                                self.setAIPanelOpen(false)
                            }
                        }
                    }
                }
            }
    }

    /// 실행 뒤 처음 보이는 한브라 화면은 라운지다(되살린 탭은 뒤에 그대로 있다). 한 번만 정한다.
    @Published private var awaitsFirstBrowserScreen = true

    var isLoungeCoveringPage: Bool {
        isLoungePresented || (awaitsFirstBrowserScreen && (lounge != nil || awaitsFirstSessionVerdict))
    }

    func cancelAwaitsFirstBrowserScreen() {
        if awaitsFirstBrowserScreen { awaitsFirstBrowserScreen = false }
    }

    /// 한브라 화면이 보일 때마다 부른다. 그보다 먼저 사용자가 주소·탭을 직접 골랐으면 그 선택을 덮지 않는다.
    func browserScreenDidAppear() {
        guard awaitsFirstBrowserScreen, lounge != nil else { return }
        setLoungePresented(true)
    }

    func setLoungePresented(_ presented: Bool) {
        setLoungePresented(presented, why: .navigation)
    }

    func setLoungePresented(_ presented: Bool, why: LoungeCloseReason) {
        resetEmptyBrowserWindowClose()
        guard let lounge else {
            // Explicit navigation during the initial connection check wins even without a store.
            if !presented { cancelAwaitsFirstBrowserScreen() }
            if isLoungePresented { logLoungeClosed(.noStore); isLoungePresented = false }
            return
        }
        // 열린 페이지가 없으면 라운지를 걷지 않는다(첫 화면 예약도 그대로 둔다).
        if !presented && isBackingOnly && favoritesHome == nil { return }
        cancelAwaitsFirstBrowserScreen()
        if presented {
            if pageTabs.isEmpty {
                returnToFavoritesHome = false
            }
            if isTabOverviewPresented { isTabOverviewPresented = false }
            leaveFavoritesHome()
            if isSatellite { satelliteShowLounge(lounge) } else { lounge.open() }
        } else if isLoungePresented {
            if isSatellite {
                satelliteHideLounge(why)
            } else {
                pendingLoungeCloseReason = why
                lounge.close()
                pendingLoungeCloseReason = .store
            }
        }
    }

    /// 추가 창의 라운지 열기: 주 창의 열림 상태(공유 스토어의 `isOpen`)는 바꾸지 않고 이 창만 라운지를 보인다.
    private func satelliteShowLounge(_ store: LoungeStore) {
        if selectedTab != .browser { selectedTab = .browser }
        if isTabOverviewPresented { isTabOverviewPresented = false }
        clearAddressFocusRequest()
        isMediaCandidatePresented = false
        browserWindow?.makeFirstResponder(nil)
        guard !isLoungePresented else { return }
        isLoungePresented = true
        if !satellitePresentsLounge {
            satellitePresentsLounge = true
            store.windowDidPresent()
        }
    }

    private func satelliteHideLounge(_ why: LoungeCloseReason) {
        guard isLoungePresented else { return }
        isLoungePresented = false
        releaseSatelliteLoungePresence()
        logLoungeClosed(why)
        browser.scheduleAutoLoginIfNeeded()
    }

    private func releaseSatelliteLoungePresence() {
        guard satellitePresentsLounge else { return }
        satellitePresentsLounge = false
        sharedLoungeStore?.windowDidDismiss()
    }

    /// 사용자가 직접 라운지를 닫을 때만 쓴다. 열린 페이지가 없으면 빈 새 탭 하나를 열어 주소줄에 포커스한다.
    /// 이동에 따른 암묵적 걷기는 `setLoungePresented(false)` 그대로다.
    func closeLounge() {
        closeLounge(why: .user)
    }

    func closeLounge(why: LoungeCloseReason) {
        guard lounge != nil, isLoungePresented else { return }
        if why == .user && !isHandlingUserClose {
            isHandlingUserClose = true
            defer { isHandlingUserClose = false }
            if pageTabs.isEmpty {
                openExplicitBlankTab()
            } else {
                setLoungePresented(false, why: why)
            }
            return
        }
        if pageTabs.isEmpty { openExplicitBlankTab() } else { setLoungePresented(false, why: why) }
    }

    /// 사이드바 '브라우저' 제목/'웹 탐색' 선택: 실제 사용자 탭(`pageTabs`)이 있으면 현재(무효면 첫) 탭을,
    /// 없으면 기존 즐겨찾기 홈을 보인다. 탭 URL·순서·개수는 바꾸지 않는다. 홈이 이미 보여도 홈을 유지한다(멱등).
    /// 홈은 탭이 아니므로 새 탭이 생기지 않는다. 라운지는 명시 버튼(`setLoungePresented(true)`)으로만 연다.
    func presentWebBrowsing() {
        if let page = pageTabs.first(where: { $0.tabID == selectedTabID }) ?? pageTabs.first {
            selectTab(page.tabID)
        } else {
            selectFavoritesHome()
        }
    }

    /// 두 번 누르기 단축키: 보던 페이지와 라운지를 번갈아 보인다. 탭·페이지·모아보기 위치는 그대로다.
    func toggleLounge() {
        guard lounge != nil else { return }
        if isLoungePresented {
            let hadPages = !pageTabs.isEmpty
            closeLounge(why: .toggle)
            if hadPages { requestAddressFocus(for: browser, isExplicit: true) }
        } else {
            setLoungePresented(true)
        }
    }

    /// 라운지에서 한 번에 연 글 묶음(메모리에만 둔다). 마지막 글을 닫으면 열기 전에 보던 곳으로 돌아간다.
    private struct LoungeReturnContext {
        var remainingTabIDs: Set<UUID>
        let priorTabID: UUID
        let earlierTabIDs: Set<UUID>   // 열기 전부터 있던 탭
        var returnToLounge: Bool
    }
    private var loungeReturnContext: LoungeReturnContext?
    @Published var autoLoginSettingsRevision: Int = 0
    private var autoLoginLogoutSuppressedOrigins = Set<String>()
    private var failedAutoLoginKeys = Set<String>()
    private var loungeLoginRestoreTabIDs = Set<UUID>()

    func setAutoLoginEnabled(_ enabled: Bool, origin: String, username: String) {
        SiteCredentialStore.setAutoLoginEnabled(enabled, origin: origin, username: username)
        if enabled {
            clearAutoLoginLogoutSuppression(forOrigin: origin)
            clearAutoLoginFailure(storageOrigin: origin, username: username)
        }
        autoLoginSettingsRevision &+= 1
    }

    private func relatedAutoLoginOrigins(for origin: String) -> Set<String> {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let canonical = SiteCredentialStore.canonicalOrigin(for: URL(string: trimmed)) ?? (trimmed.isEmpty ? nil : trimmed) else {
            return []
        }
        var related: Set<String> = [canonical]
        if let apex = SiteCredentialStore.trustedStorageOrigin(forPageOrigin: canonical) {
            related.insert(apex)
        }
        if let www = SiteCredentialStore.trustedPageOrigin(forStorageOrigin: canonical) {
            related.insert(www)
        }
        if SiteCredentialStore.unipostAutoLoginOrigins.contains(canonical) {
            related.formUnion(SiteCredentialStore.unipostAutoLoginOrigins)
        }
        return related
    }

    func noteExplicitLogout(forOrigin origin: String) {
        autoLoginLogoutSuppressedOrigins.formUnion(relatedAutoLoginOrigins(for: origin))
    }

    func clearAutoLoginLogoutSuppression(forOrigin origin: String) {
        autoLoginLogoutSuppressedOrigins.subtract(relatedAutoLoginOrigins(for: origin))
    }

    func isAutoLoginSuppressedByLogout(forPageOrigin pageOrigin: String, storageOrigin: String) -> Bool {
        autoLoginLogoutSuppressedOrigins.contains(pageOrigin) || autoLoginLogoutSuppressedOrigins.contains(storageOrigin)
    }

    private func autoLoginAccountKey(storageOrigin: String, username: String) -> String {
        "\(storageOrigin)\0\(username)"
    }

    func hasFailedAutoLogin(storageOrigin: String, username: String) -> Bool {
        failedAutoLoginKeys.contains(autoLoginAccountKey(storageOrigin: storageOrigin, username: username))
    }

    func markAutoLoginFailed(storageOrigin: String, username: String) {
        failedAutoLoginKeys.insert(autoLoginAccountKey(storageOrigin: storageOrigin, username: username))
    }

    func clearAutoLoginFailure(storageOrigin: String, username: String) {
        failedAutoLoginKeys.remove(autoLoginAccountKey(storageOrigin: storageOrigin, username: username))
    }

    func clearAllAutoLoginBlocks(forOrigin origin: String) {
        let related = relatedAutoLoginOrigins(for: origin)
        autoLoginLogoutSuppressedOrigins.subtract(related)
        failedAutoLoginKeys = failedAutoLoginKeys.filter { key in
            guard let sep = key.firstIndex(of: "\0") else { return true }
            return !related.contains(String(key[..<sep]))
        }
    }

    func markLoungeLoginRestoreTab(_ tabID: UUID) {
        loungeLoginRestoreTabIDs.insert(tabID)
    }

    /// 유니포스트 대시보드 카드를 모두 새로 고쳤으면 true.
    @discardableResult
    func completeLoungeLoginRestore(tabID: UUID) -> Bool {
        guard loungeLoginRestoreTabIDs.remove(tabID) != nil else { return false }
        if lounge != nil,
           selectedTab == .browser,
           !isTabOverviewPresented,
           !isLoungePresented,
           selectedTabID == tabID,
           tabs.contains(where: { $0.tabID == tabID }) {
            if var batch = loungeReturnContext, batch.remainingTabIDs.contains(tabID) {
                batch.returnToLounge = true
                loungeReturnContext = batch
            }
            closeTab(tabID)
            if selectedTab == .browser, !isLoungePresented {
                setLoungePresented(true)
            }
        }
        LiveWidgetSession.refreshUnipostDashboards()
        return true
    }

    var loungeTabRoom: Int { max(0, Self.maxSessionTabs - pageTabs.count) }

    /// 라운지(모아보기·함께 나누기)에서 고른 글: 이 창의 일반 탭으로 고른 순서대로 지금 탭 뒤에 열고 첫 글을 보인다.
    /// 보던 탭은 그대로 두며, 뒤의 탭도 보이지 않는 상태에서 미리 불러와 선택 시 중복 로드하지 않는다.
    func openLoungeLinks(_ links: [LoungeLink]) {
        restoreBrowserSessionIfNeeded()
        var seen = Set<String>()
        let targets = links.compactMap { link -> (title: String, url: URL)? in
            guard BrowserWebAddress.isWeb(link.url), let url = URL(string: link.url),
                  seen.insert(link.url).inserted else { return nil }
            return (link.title, url)
        }
        let added = targets.prefix(loungeTabRoom).map { target -> LoginBrowserModel in
            let tab = LoginBrowserModel()
            tab.appModel = self
            tab.restoreDeferred(target.url, title: target.title)
            tab.previewsInOverview = true
            return tab
        }
        let full = "열린 탭이 \(Self.maxSessionTabs)개라 일부 글을 열지 못했습니다. 탭을 닫고 다시 열어 주세요."
        guard let first = added.first else {
            if !targets.isEmpty { browser.notice = full }
            return
        }
        let backing = isBackingOnly ? tabs[0] : nil
        let priorTab = browser
        let returnToLounge = priorTab.isShowingHome && !tabs.contains(where: { !$0.isShowingHome })
        loungeReturnContext = LoungeReturnContext(
            remainingTabIDs: Set(added.map(\.tabID)),
            priorTabID: priorTab.tabID,
            earlierTabIDs: Set(tabs.map(\.tabID)),
            returnToLounge: returnToLounge
        )
        let index = tabs.firstIndex { $0.tabID == selectedTabID }.map { $0 + 1 } ?? tabs.count
        tabs.insert(contentsOf: added, at: index)
        for tab in added { extensionLifecycle?.tabOpened(tab) }
        selectTab(first.tabID)
        if let backing { discardBackingTab(backing) }
        for tab in added.dropFirst() { tab.loadForOverviewPreview() }
        if added.count < targets.count { first.notice = full }
    }

    /// 비밀번호 관리자 등에서 전달된 HTTP(S) 주소들을 기존 탭을 보존한 채 현재 탭 뒤에 새 탭으로 열고 첫 탭을 보인다.
    func openSitesInNewTabs(_ urls: [URL]) {
        let validURLs = urls.filter {
            let scheme = $0.scheme?.lowercased()
            return scheme == "http" || scheme == "https"
        }
        guard !validURLs.isEmpty else { return }
        restoreBrowserSessionIfNeeded()
        let added = validURLs.map { url -> LoginBrowserModel in
            let tab = LoginBrowserModel()
            tab.appModel = self
            tab.restoreDeferred(url, title: url.host ?? url.absoluteString)
            return tab
        }
        guard let first = added.first else { return }
        let backing = isBackingOnly ? tabs[0] : nil
        let index = tabs.firstIndex { $0.tabID == selectedTabID }.map { $0 + 1 } ?? tabs.count
        tabs.insert(contentsOf: added, at: index)
        for tab in added { extensionLifecycle?.tabOpened(tab) }
        selectTab(first.tabID)
        if let backing { discardBackingTab(backing) }
        presentWebBrowsing()
    }

    /// 라이브위젯에서 사용자가 연 결과(새 창·양식 결과)를 담은 탭 하나를 지금 탭 뒤에 열어 보인다.
    /// `adopt` 가 웹뷰를 넘겨받지 못하거나 탭 자리가 없으면 아무것도 열지 않는다. 닫으면 보던 곳으로 돌아간다.
    func openWidgetTab(_ adopt: (LoginBrowserModel) -> Bool) -> LoginBrowserModel? {
        restoreBrowserSessionIfNeeded()
        guard loungeTabRoom > 0 else { return nil }
        let tab = LoginBrowserModel()
        tab.appModel = self
        guard adopt(tab) else { return nil }
        let backing = isBackingOnly ? tabs[0] : nil
        let priorTab = browser
        loungeReturnContext = LoungeReturnContext(
            remainingTabIDs: [tab.tabID],
            priorTabID: priorTab.tabID,
            earlierTabIDs: Set(tabs.map(\.tabID)),
            returnToLounge: priorTab.isShowingHome && !tabs.contains(where: { !$0.isShowingHome })
        )
        let index = tabs.firstIndex { $0.tabID == selectedTabID }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: index)
        extensionLifecycle?.tabOpened(tab)
        selectTab(tab.tabID)
        if let backing { discardBackingTab(backing) }
        return tab
    }

    /// 지금 페이지를 가리는 화면(탭 모아 보기·라운지)을 걷는다.
    func dismissPageOverlays(for model: LoginBrowserModel? = nil) {
        if let model, favoritesHome === model { return }
        leaveFavoritesHome()
        if isTabOverviewPresented { setTabOverviewPresented(false) }
        revealBackingTab()
        setLoungePresented(false)
    }

    /// Owner of the common planner trigger for every chat host (Hana panel and the third-party panel, catalog and custom
    /// services alike). The sessions share the workspace's one coordinator; lifecycle events only wake its outbox.
    private func attachAssistantPlanner() {
        let coordinator = sawWorkspace.assistantPlanner
        let sessions = [HanaPanelHost.shared.attachPlanner(coordinator: coordinator),
                        thirdPartyAIHost.attachPlanner(coordinator: coordinator)]
        for session in sessions {
            session.onLifecycle = { [weak self] _ in self?._sawWorkspace?.wakeAssistantOutbox() }
        }
    }

    /// Stable owner identity for dock delegation and assistant handoff callbacks.
    public let ownerUUID = UUID()

    /// The pane that currently owns the typed/manual handoff callbacks of the chat hosts (memory only).
    var assistantHandoffOwner: UUID?

    public func setDestinationFolder(_ path: String) {
        if let primary = primaryModel {
            primary.setDestinationFolder(path)
            self.destinationFolder = primary.destinationFolder
            return
        }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            self.destinationFolder = path
            if config.usesUserDefaults { HTDBrowserDefaults.standard.set(path, forKey: "destinationFolder") }
            for satellite in liveSatellites { satellite.destinationFolder = path }
        }
    }

    public func refreshEngineHealth() {
        EngineBridge.shared.checkHealth { [weak self] status in
            MainActor.assumeIsolated { self?.engineHealth = status }
        }
    }

    /// Called when the app quits: cancels every engine group and waits (bounded) for them to disappear.
    public func shutdown() {
        // Capture the resume intent of really-running assistant runs before anything rewrites run state.
        sawWorkspace.beginAssistantShutdown()
        for run in activeRuns.values {
            if let i = jobs.firstIndex(where: { $0.id == run.jobId }) { noteStop(index: i, reason: .appQuit) }
            run.userStopped = true
            noteAbort(run)
            _ = run.publishControl?.requestCancel()
            run.handle?.cancel()
        }
        _ = diagnostics.currentLosses()   // the quit records and loss counters reach the disk before the app ends
        if let run = speedRun {
            run.stopped = true
            run.handle?.cancel()
        }
        // An automatic retry still waiting for the helper must not start on the next launch by itself.
        for (jobId, generation) in autoRecoveryWaiting {
            if let i = jobs.firstIndex(where: { $0.id == jobId && $0.generation == generation }), jobs[i].state == .queued {
                jobs[i].state = .interrupted
                jobs[i].stateMessage = "추가 서버를 허용해 자동으로 다시 시도하기 전에 앱이 종료되었습니다. '다시 시도'를 눌러 주세요."
            }
        }
        autoRecoveryWaiting = [:]
        dependencyPlans.removeAll()
        connection.onStatusChange = nil
        browsingConnection.onStatusChange = nil
        for tab in tabs { tab.teardown() }
        clearAllTabThumbnails()
        isTabOverviewPresented = false
        connection.stop()
        browsingConnection.stop()
        thirdPartyAIHost.teardown()
        sawWorkspace.shutdown()
        _ = EngineBridge.shared.terminateAll(timeout: 6.0)
        persistJobs()
    }

    /// Cmd+Q 브라우저 종료: 모든 브라우저 탭과 WKWebView 실행을 즉시 중단하고 해제하며,
    /// 쿠키·로그인·비밀번호·북마크 및 백그라운드 다운로드/플래너 작업은 온전히 보존한 채
    /// 다음 실행 시 주소창 포커스를 가진 새 탭 홈 상태로 시작할 수 있도록 초기화한다.
    public func terminateBrowserExecution() {
        homeLoungeTracker.reset()
        leaveFavoritesHome()
        // 마지막 브라우저 창을 닫으면 라운지 음악은 곡을 잃지 않고 멈춘다.
        LoungePpabangPlayerController.shared.pause()
        cancelPendingPopupBurstFocus()
        isTabOverviewPresented = false
        clearAllTabThumbnails()
        tabOpeners.removeAll()
        loungeReturnContext = nil
        loungeLoginRestoreTabIDs.removeAll()
        for tab in tabs {
            tab.webView?.stopLoading()
            tab.teardown()
            extensionLifecycle?.tabClosed(tab)
        }
        let freshTab = LoginBrowserModel()
        freshTab.startTarget = .newWindow   // reopened window: its first tab starts with the new-window start page
        freshTab.skipStartPage = false
        freshTab.appModel = self
        self.tabs = [freshTab]
        self.selectedTabID = freshTab.tabID
        // 확장 컨트롤러에도 새 탭을 알려야 번역 팝업·내용 스크립트의 발신 탭을 찾을 수 있다(없으면 "Tab not found").
        extensionLifecycle?.tabOpened(freshTab)
        extensionLifecycle?.tabActivated(freshTab, previous: nil)
        self.selectedTab = .browser
        if lounge != nil {
            markBackingTab(freshTab)
            clearAddressFocusRequest()
            setLoungePresented(true)
        } else {
            requestAddressFocus(for: freshTab, isNewTab: true, isExplicit: true)
        }
    }

    // MARK: - Browser session (normal quit → next launch)

    private var lastSavedBrowserSession: BrowserSession?

    /// Called at a normal app quit, before any tab is torn down. Closing the browser window or ⌘Q already reset the
    /// tabs to one start page, so nothing the user closed is written.
    func saveBrowserSession() {
        // 추가 창은 저장 파일을 따로 쓰지 않는다(주 모델이 모든 창의 탭을 한 번에 저장해 서로 덮어쓰지 않는다).
        guard primaryModel == nil, !browserSessionPending else { return }
        let selected = tabs.firstIndex { $0.tabID == selectedTabID } ?? 0
        // 창마다 따로 걸러 창별 그룹과 순서를 남긴다. 추가 창은 실제 페이지 탭(빈 새 탭 제외)만 저장하며, 합친 탭 수로 자르지 않는다.
        var windows: [(entries: [BrowserSession.Tab?], selected: Int)] = [(tabs.map(\.sessionEntry), selected)]
        for satellite in liveSatellites where satellite.webAppID == nil {
            let entries = satellite.tabs.map { tab -> BrowserSession.Tab? in
                if let entry = tab.sessionEntry, entry.url != nil { return entry }
                return nil
            }
            windows.append((entries, satellite.tabs.firstIndex { $0.tabID == satellite.selectedTabID } ?? 0))
        }
        let snapshot = BrowserSessionStore.merged(windows)
        guard snapshot != lastSavedBrowserSession else { return }
        if browserSessionStore.save(snapshot) {
            lastSavedBrowserSession = snapshot
        }
    }

    /// The windows are about to close without the user closing them (update relaunch request): keep what is open now
    /// for the next browser screen, in this process or the next one.
    func holdBrowserSession() {
        saveBrowserSession()
        browserSessionPending = true
    }

    /// First browser screen (or the first external address, whichever comes first): recreates the saved tabs in order.
    /// No page is loaded here; each web tab loads only when it is shown or its tab overview card is visible.
    func restoreBrowserSessionIfNeeded() {
        guard browserSessionPending else { return }
        browserSessionPending = false
        guard tabs.count == 1, tabs[0].isShowingHome, tabs[0].address.isEmpty else { return }
        lastSavedBrowserSession = nil
        guard let saved = browserSessionStore.consume(maxTabs: Self.maxStoredSessionTabs), !saved.tabs.isEmpty else { return }
        let slices = saved.windowSlices
        if let first = slices.first, !first.tabs.isEmpty {
            let restored = makeRestoredTabs(first.tabs)
            let current = restored[max(0, min(first.active, restored.count - 1))]
            cancelPendingPopupBurstFocus()
            clearAllTabThumbnails()
            tabOpeners.removeAll()
            loungeReturnContext = nil
            loungeLoginRestoreTabIDs.removeAll()
            for tab in tabs {
                tab.teardown()
                extensionLifecycle?.tabClosed(tab)
            }
            tabs = restored
            selectedTabID = current.tabID
            rollingTabs.startIfEnabled()
            for tab in restored { extensionLifecycle?.tabOpened(tab) }
            extensionLifecycle?.tabActivated(current, previous: nil)
            if current.isShowingHome {
                requestAddressFocus(for: current, isNewTab: true, isExplicit: true)
            } else {
                clearAddressFocusRequest()
            }
        }
        // 저장 때의 추가 창은 같은 순서로 다시 연다(열린 순서가 두 번 누르기 대상 순서이므로 순서를 지킨다).
        #if HTT_HOST
        let extra = slices.dropFirst().filter { !$0.tabs.isEmpty }
        if !extra.isEmpty {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    for slice in extra {
                        BrowserWindowManager.shared.openRestoredWindow(entries: slice.tabs, active: slice.active)
                    }
                }
            }
        }
        #endif
    }

    private func makeRestoredTabs(_ entries: [BrowserSession.Tab]) -> [LoginBrowserModel] {
        entries.map { entry -> LoginBrowserModel in
            let tab = LoginBrowserModel()
            tab.appModel = self
            if let raw = entry.url, let url = URL(string: raw) {
                let backURLs = (entry.backURLs ?? []).compactMap { URL(string: $0) }
                let forwardURLs = (entry.forwardURLs ?? []).compactMap { URL(string: $0) }
                tab.restoreDeferred(url, title: entry.title ?? "", backURLs: backURLs, forwardURLs: forwardURLs)
                tab.previewsInOverview = true
            } else {
                tab.skipStartPage = true
            }
            return tab
        }
    }

    /// 저장된 추가 창의 탭을 이 추가 창에 되살린다(처음 만든 빈 탭은 정리한다). 페이지는 보일 때 불러온다.
    func restoreSatelliteSession(entries: [BrowserSession.Tab], active: Int) {
        guard isSatellite, !entries.isEmpty, tabs.count == 1, tabs[0].isShowingHome, tabs[0].address.isEmpty else { return }
        let restored = makeRestoredTabs(entries)
        let current = restored[max(0, min(active, restored.count - 1))]
        let old = tabs
        tabs = restored
        selectedTabID = current.tabID
        rollingTabs.startIfEnabled()
        for tab in old {
            tab.teardown()
            extensionLifecycle?.tabClosed(tab)
        }
        for tab in restored { extensionLifecycle?.tabOpened(tab) }
        extensionLifecycle?.tabActivated(current, previous: nil)
        clearAddressFocusRequest()
    }

    // MARK: - Connection assist / login session

    /// The one "HTTPS 연결 도움" switch: proxy and TLS first-record split together (on) or neither (off).
    /// Mode changes only while nothing runs, so a job never silently switches its connection path mid-way.
    /// One actual change = one helper start/stop and one browser session reset.
    public func setConnectionAssist(_ on: Bool) {
        if let primary = primaryModel { primary.setConnectionAssist(on); return }
        guard on != connection.enabled else { return }
        guard !hasActiveRun else {
            showAlert("다운로드·녹화가 진행 중일 때는 연결 방식을 바꿀 수 없습니다. 작업이 끝난 뒤 바꿔 주세요.")
            return
        }
        guard !isMeasuringSpeed else {
            showAlert("속도 측정 중에는 연결 방식을 바꿀 수 없습니다. 측정이 끝나거나 취소한 뒤 바꿔 주세요.")
            return
        }
        dependencyPlans.removeAll()
        // stop() fires onStatusChange synchronously, before tabs are snapshotted: a tab could prepare() against the old
        // store and consume its pendingURL. Hold the tab callback until the tabs were torn down and reopened.
        suppressTabStatusCallback = true
        connection.setEnabled(on)
        connectionModeChangedForAllTabs()
        suppressTabStatusCallback = false
        speedConnectionChanged()
        processQueue()
    }
    private var suppressTabStatusCallback = false

    /// Pre-0.4 entry point: the split is no longer a separate option, so this is the same switch.
    public func setSplitTLS(_ on: Bool) {
        setConnectionAssist(on)
    }

    public func restartConnectionAssist() {
        if let primary = primaryModel { primary.restartConnectionAssist(); return }
        guard !hasActiveRun else {
            showAlert("다운로드·녹화가 진행 중일 때는 연결 도움을 다시 시작할 수 없습니다.")
            return
        }
        guard !isMeasuringSpeed else {
            showAlert("속도 측정 중에는 연결 도움을 다시 시작할 수 없습니다. 측정이 끝나거나 취소한 뒤 다시 시도해 주세요.")
            return
        }
        guard connection.enabled else { return }
        dependencyPlans.removeAll()
        connection.restart()
        // Same switch state: the route of every tab (including a pending inherited one) stays what it was.
        connectionModeChangedForAllTabs(carryPending: true)
    }

    /// "허용 후 다시 시도" on a failed job: allows exactly the hosts this job's last run was refused as not_allowed
    /// (shown on the button), waits until the helper confirmed the update, then retries the same job. Nothing is
    /// allowed for a stale record (job retried/changed, helper restarted or switched off).
    public func allowBlockedAndRetry(jobId: String) {
        guard let rec = connectionRecoveries[jobId], !rec.inProgress, !rec.allowable.isEmpty,
              let index = jobs.firstIndex(where: { $0.id == jobId }),
              jobs[index].generation == rec.generation, jobs[index].state == .failed else { return }
        if jobs[index].urlWasRedacted {
            connectionRecoveries[jobId]?.problem = "보안을 위해 주소의 일부가 저장되지 않아 다시 받을 수 없습니다. 주소를 새로 입력해 주세요."
            return
        }
        guard connection.enabled, connection.isReady, connection.generation == rec.helperGeneration else {
            connectionRecoveries[jobId]?.problem = "HTTPS 연결 도움이 다시 시작되었거나 꺼져 이전 차단 기록으로는 허용하지 않았습니다. '다시 시도'를 눌러 주세요."
            return
        }
        let needed = rec.allowable.filter { !connection.covers(host: $0) }
        let sent = connection.allowExactHosts(needed)
        if sent.count != needed.count {
            let missing = needed.filter { !sent.contains($0) }.joined(separator: ", ")
            connectionRecoveries[jobId]?.problem = "차단 기록이 지워져 다음 주소는 허용하지 않았습니다: \(missing). '다시 시도'로 다시 확인해 주세요."
            if sent.isEmpty { return }
        }
        connectionRecoveries[jobId]?.inProgress = true
        let generation = rec.generation
        connection.awaitPolicyApplied { [weak self] problem in
            guard let self = self, let current = self.connectionRecoveries[jobId], current.generation == generation,
                  let i = self.jobs.firstIndex(where: { $0.id == jobId }), self.jobs[i].generation == generation,
                  self.jobs[i].state == .failed else { return }
            if let problem = problem {
                self.connectionRecoveries[jobId]?.inProgress = false
                self.connectionRecoveries[jobId]?.problem = problem
                return
            }
            if sent.count != needed.count {
                // Partially applied: the user retries explicitly after reading which hosts were not allowed.
                self.connectionRecoveries[jobId]?.inProgress = false
                return
            }
            self.retryJob(jobId: jobId)
        }
    }

    // MARK: Automatic recovery of extra download servers

    enum AutoRecoveryVerdict: Equatable {
        case allow([String])
        /// Empty reason: nothing to say (no allowable host at all).
        case stop(String)
    }

    /// Whether a failed run's refusals may be allowed automatically (pure: also checked in isolation).
    /// Only exact DNS hosts refused as not_allowed for THIS run's client tag, only when they are the whole story of
    /// a normal engine failure, and only within the per-attempt budget. Everything else keeps the manual path.
    nonisolated static func autoRecoveryVerdict(
        allowable: [String], omitted: Int, otherRefusals: Int, uncovered: [String],
        roundsUsed: Int, hostsUsed: Int, cleanFailure: Bool, errorCode: String?, errorDetail: String,
        sourceRedacted: Bool
    ) -> AutoRecoveryVerdict {
        guard !allowable.isEmpty else { return .stop("") }
        if sourceRedacted {
            return .stop("보안을 위해 주소의 일부가 저장되지 않아 자동으로 다시 시도하지 않았습니다. 주소를 새로 입력해 주세요.")
        }
        if !cleanFailure || !["extract_failed", "download_failed"].contains(errorCode ?? "") {
            return .stop("이 실패는 추가 서버 차단만으로 설명되지 않아(엔진 시간 초과·비정상 종료 또는 다른 오류) 자동으로 허용하지 않았습니다.")
        }
        let detail = errorDetail.lowercased()
        let authMarkers = ["http error 401", "http error 403", "http error 407", "login", "log in", "sign in", "sign-in",
                           "cookie", "authenticat", "password", "private video", "members-only", "premium"]
        if authMarkers.contains(where: { detail.contains($0) }) {
            return .stop("로그인·권한 문제로 보이는 실패라 자동으로 허용하지 않았습니다.")
        }
        if detail.contains("http error ") {
            return .stop("서버가 오류 응답을 보낸 실패라 자동으로 허용하지 않았습니다.")
        }
        if otherRefusals > 0 {
            return .stop("사설망·포트·DNS·연결 실패 등 다른 이유로 막힌 연결도 있어 자동으로 허용하지 않았습니다.")
        }
        if uncovered.isEmpty {
            return .stop("새로 허용할 서버가 없는데도 실패해 자동으로 다시 시도하지 않았습니다.")
        }
        if roundsUsed >= autoRecoveryMaxRounds {
            return .stop("자동 재시도 한도(\(autoRecoveryMaxRounds)회)에 도달해 멈췄습니다.")
        }
        if omitted > 0 || hostsUsed + uncovered.count > autoRecoveryMaxHosts {
            return .stop("자동 허용 한도(작업당 추가 서버 \(autoRecoveryMaxHosts)개)를 넘어 더 허용하지 않았습니다.")
        }
        return .allow(uncovered)
    }

    /// Called from `failJob` (same main-actor turn as the exit, so the helper/run state is the one that failed).
    /// Allows exactly the run's not_allowed hosts, requeues the same job as a new generation and keeps it out of the
    /// queue until the helper confirmed the policy. Returns false (manual fallback, reason in the record) otherwise.
    private func startAutoRecovery(index: Int, run: ActiveRun, result: EngineTaskResult,
                                   refused: [ConnectionManager.BlockedHost]) -> Bool {
        let job = jobs[index]
        guard run.kind != .publish, run.restoreStateOnStop == nil, job.runMode == .full,
              connection.enabled, connection.isReady, connection.generation == run.helperGeneration else { return false }
        var allowable: [String] = []
        for host in refused.filter({ $0.canAllow }).map({ $0.host }) where !allowable.contains(host) {
            allowable.append(host)
        }
        let others = refused.filter { !$0.canAllow }.count
        let budget = autoRecoveryBudgets[job.id] ?? AutoRecoveryBudget()
        let clean = run.terminal == "error" && !result.cancelled && !result.timedOut && result.terminatedBySignal == nil
            && result.spawnError == nil && result.readyHandshake && result.groupClean && result.pipesDrained
        // Allow the full in-budget batch; do not let display-cap constants prematurely block automatic recovery
        let uncovered = allowable.filter { !connection.covers(host: $0) }
        let verdict = Self.autoRecoveryVerdict(
            allowable: allowable, omitted: max(0, allowable.count - Self.autoRecoveryMaxHosts), otherRefusals: others,
            uncovered: uncovered,
            roundsUsed: budget.rounds, hostsUsed: budget.hosts, cleanFailure: clean,
            errorCode: run.terminalPayload["code"] as? String,
            errorDetail: run.terminalPayload["detail"] as? String ?? "", sourceRedacted: job.urlWasRedacted)
        guard case .allow(let hosts) = verdict else {
            if case .stop(let why) = verdict, !why.isEmpty {
                connectionRecoveries[job.id]?.problem = why
                noteJob(.skip, index: index, stage: diagnosticStage(run.kind) ?? .extract) { $0.reason = DiagReason.recoveryStop(why) }
            }
            return false
        }
        let sent = connection.allowExactHosts(hosts)
        guard !sent.isEmpty, Set(sent) == Set(hosts) else {
            noteJob(.skip, index: index, stage: diagnosticStage(run.kind) ?? .extract) { $0.reason = .hostAllowFailed }
            connectionRecoveries[job.id]?.problem = "차단 기록이 바뀌어 자동으로 허용하지 않았습니다. 아래 주소를 확인한 뒤 다시 시도해 주세요."
            return false
        }
        let used = AutoRecoveryBudget(rounds: budget.rounds + 1, hosts: budget.hosts + sent.count)
        autoRecoveryBudgets[job.id] = used
        connectionRecoveries[job.id] = nil
        captureFailureDiagnostics(index: index, run: run, result: result)
        noteJob(.retry, index: index, stage: diagnosticStage(run.kind) ?? .extract) {
            $0.reason = .assistExtraServers; $0["count"] = used.rounds; $0["limit"] = Self.autoRecoveryMaxRounds
            $0["hosts"] = sent.count; $0["next"] = job.generation + 1
        }
        requeueForRetry(index)
        let generation = jobs[index].generation
        jobs[index].stateMessage = "추가 서버 연결을 허용하고 자동으로 다시 시도하는 중... "
            + "(자동 재시도 \(used.rounds)/\(Self.autoRecoveryMaxRounds), 허용한 서버: \(sent.joined(separator: ", ")))"
        autoRecoveryWaiting[job.id] = generation
        let helperGeneration = run.helperGeneration
        debugAutoRecoveryWillAwait?(job.id)
        connection.awaitPolicyApplied { [weak self] problem in
            self?.finishAutoRecovery(jobId: job.id, generation: generation, helperGeneration: helperGeneration,
                                     problem: problem)
        }
        return true
    }

    /// The helper answered (or could not): release the requeued job to the queue, or stop with a reason. A job that
    /// was cancelled, paused, deleted, retried by the user or changed meanwhile is left alone.
    private func finishAutoRecovery(jobId: String, generation: Int, helperGeneration: Int, problem: String?) {
        guard autoRecoveryWaiting[jobId] == generation else { return }
        autoRecoveryWaiting[jobId] = nil
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].generation == generation,
              jobs[i].state == .queued else { return }
        var reason = problem
        if reason == nil, !(connection.enabled && connection.isReady && connection.generation == helperGeneration) {
            reason = "HTTPS 연결 도움이 다시 시작되었거나 꺼졌습니다."
        }
        if let reason = reason {
            noteJob(.abort, index: i, stage: .extract) { $0.reason = .policyNotConfirmed }
            jobs[i].state = .failed
            jobs[i].pendingDownload = false
            jobs[i].stateMessage = redactPersistedText(
                "추가 서버 허용이 적용되었는지 확인하지 못해 자동으로 다시 시도하지 않았습니다: \(reason) '다시 시도'를 눌러 주세요.")
        }
        jobs[i].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    /// A genuinely new user attempt (retry, resume, new selection, delete): the automatic budget starts over and any
    /// automatic retry still waiting for the helper is dropped.
    private func resetAutoRecovery(_ jobId: String) {
        autoRecoveryBudgets[jobId] = nil
        autoRecoveryWaiting[jobId] = nil
        jobDirectRetried[jobId] = nil
        fc2ResetRetryCounts["\(jobId):extract"] = nil
        fc2ResetRetryCounts["\(jobId):download"] = nil
    }

    // MARK: - Speed test (user-started, bounded, on the current connection path)

    /// '속도 측정': one bounded measurement against the fixed Cloudflare endpoints on the app's CURRENT path (off →
    /// direct; on → the authenticated helper with its own client tag, after the helper confirmed that exactly
    /// speed.cloudflare.com is allowed). Never concurrent with a job: refused while one runs, and the queue waits
    /// while it measures. A second press while measuring does nothing.
    public func startSpeedTest() {
        guard speedRun == nil else { return }
        var state = SpeedTestState()
        state.viaHelper = connection.enabled
        if hasActiveRun {
            state.phase = .unavailable
            state.message = "다운로드·녹화·저장이 진행 중이라 측정하지 않았습니다. 작업이 끝난 뒤 '다시 측정'을 눌러 주세요."
            speedTest = state
            return
        }
        if connection.enabled && !(connection.isReady && connection.splitConfirmed) {
            state.phase = .unavailable
            state.message = "HTTPS 연결 도움이 준비되지 않아 측정하지 않았습니다 (직접 연결로 바꿔 재지 않습니다). 연결 도움 상태를 확인해 주세요."
            speedTest = state
            return
        }
        speedSerial += 1
        let run = SpeedRun(generation: speedSerial, viaHelper: connection.enabled)
        speedRun = run
        state.phase = .preparing
        state.message = run.viaHelper ? "HTTPS 연결 도움에 측정 서버(\(ConnectionManager.speedTestHost))만 허용하는 중..."
            : "측정을 준비하는 중..."
        speedTest = state
        guard run.viaHelper else {
            launchSpeedTest(run, context: [:])
            return
        }
        runSerial += 1
        run.client = "s\(runSerial)"
        run.helperGeneration = connection.generation
        guard let proxy = connection.engineProxyURL(client: run.client) else {
            endSpeedTest(run, failure: "HTTPS 연결 도움이 준비되지 않아 측정하지 않았습니다.")
            return
        }
        connection.allowSpeedTestHost()
        connection.awaitPolicyApplied { [weak self] problem in
            guard let self = self, self.speedRun === run, !run.stopped else { return }
            if let problem = problem {
                self.endSpeedTest(run, failure: problem)
                return
            }
            guard self.connection.generation == run.helperGeneration,
                  self.connection.engineProxyURL(client: run.client) == proxy else {
                self.endSpeedTest(run, failure: "기다리는 동안 HTTPS 연결 도움이 다시 시작되어 측정하지 않았습니다.")
                return
            }
            self.launchSpeedTest(run, context: ["proxy": proxy])
        }
    }

    /// Cancel / close of the sheet. Only this measurement's own process group is stopped; the queue resumes once it
    /// is gone. Numbers already measured stay visible as such (never promoted to a full result).
    public func cancelSpeedTest() {
        stopSpeedTest(phase: .cancelled, message: "측정을 취소했습니다. 이미 잰 항목만 보여 줍니다.")
    }

    private func stopSpeedTest(phase: SpeedTestState.Phase, message: String) {
        guard let run = speedRun, !run.stopped else { return }
        run.stopped = true
        speedTest.phase = phase
        speedTest.message = message
        speedTest.liveMbps = nil
        if let handle = run.handle {
            handle.cancel()   // handleSpeedExit releases the queue after the group is swept
        } else {
            speedRun = nil
            processQueue()
        }
    }

    /// Helper restarted/failed/switched off during a helper-mode measurement: stop it (no direct fallback).
    private func speedConnectionChanged() {
        guard let run = speedRun, !run.stopped, run.viaHelper else { return }
        if !connection.enabled || !connection.isReady || connection.generation != run.helperGeneration {
            stopSpeedTest(phase: .failed,
                          message: "측정 중 HTTPS 연결 도움 상태가 바뀌어 측정을 중단했습니다 (직접 연결로 바꿔 재지 않았습니다).")
        }
    }

    private func launchSpeedTest(_ run: SpeedRun, context: [String: Any]) {
        run.handle = EngineBridge.shared.startSpeedTest(
            generation: run.generation, context: context,
            onEvent: { [weak self] event, payload in
                MainActor.assumeIsolated { self?.handleSpeedEvent(run, event: event, payload: payload) }
            },
            onExit: { [weak self] result in
                MainActor.assumeIsolated { self?.handleSpeedExit(run, result: result) }
            })
    }

    /// Ends a measurement that never started its engine process.
    private func endSpeedTest(_ run: SpeedRun, failure: String) {
        guard speedRun === run else { return }
        speedRun = nil
        speedTest.phase = .failed
        speedTest.message = "측정하지 못했습니다."
        speedTest.failure = failure
        processQueue()
    }

    private static func metric(_ value: Any?) -> Double? {
        guard let v = (value as? NSNumber)?.doubleValue, v.isFinite, v >= 0 else { return nil }
        return v
    }

    private func handleSpeedEvent(_ run: SpeedRun, event: String, payload: [String: Any]) {
        guard speedRun === run, !run.stopped else { return }
        switch event {
        case "speedProgress":
            if let raw = payload["phase"] as? String, let phase = SpeedTestState.Phase(rawValue: raw),
               [.connect, .latency, .download, .upload].contains(phase) {
                speedTest.phase = phase
            }
            if let message = payload["message"] as? String { speedTest.message = String(message.prefix(160)) }
            speedTest.liveMbps = Self.metric(payload["liveMbps"])
            if let v = Self.metric(payload["latencyMs"]) { speedTest.latencyMs = v }
            if let v = Self.metric(payload["downloadMbps"]) { speedTest.downloadMbps = v }
            if let v = Self.metric(payload["uploadMbps"]) { speedTest.uploadMbps = v }
            if let b = (payload["bytesUsed"] as? NSNumber)?.int64Value, b >= 0 { speedTest.bytesUsed = b }
        case "speedResult":
            run.result = payload
        case "error":
            run.engineError = payload["message"] as? String
        default:
            break
        }
    }

    /// Outcome only from a clean exit with a reported result; anything else is a visible failure.
    private func handleSpeedExit(_ run: SpeedRun, result: EngineTaskResult) {
        guard speedRun === run else { return }
        speedRun = nil
        if !result.groupClean {
            recordUncleanProcess(run.handle)
        }
        var s = speedTest
        s.liveMbps = nil
        let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean
            && result.pipesDrained
        if run.stopped {
            // Cancel/close/helper change already set the visible state.
        } else if clean, let r = run.result {
            s.latencyMs = Self.metric(r["latencyMs"])
            s.latencySamples = (r["latencySamples"] as? NSNumber)?.intValue ?? 0
            s.downloadMbps = Self.metric(r["downloadMbps"])
            s.downloadPartial = r["downloadPartial"] as? Bool ?? false
            s.uploadMbps = Self.metric(r["uploadMbps"])
            if let b = (r["bytesUsed"] as? NSNumber)?.int64Value, b >= 0 { s.bytesUsed = b }
            s.seconds = Self.metric(r["seconds"])
            s.failure = (r["failure"] as? String).map { String($0.prefix(240)) }
            if r["ok"] as? Bool == true {
                s.phase = .finished
                s.message = r["complete"] as? Bool == true ? "측정을 마쳤습니다." : "일부 항목만 측정했습니다."
            } else {
                s.phase = .failed
                s.message = "측정하지 못했습니다."
            }
        } else {
            s.phase = .failed
            s.message = "측정하지 못했습니다."
            if result.timedOut {
                s.failure = "측정이 제한 시간 안에 끝나지 않아 중단했습니다."
            } else if let spawn = result.spawnError {
                s.failure = spawn
            } else if let e = run.engineError {
                s.failure = String(e.prefix(240))
            } else {
                s.failure = "측정 엔진이 결과를 알리지 않고 끝났습니다."
            }
        }
        if run.viaHelper, !run.client.isEmpty, connection.generation == run.helperGeneration,
           let refusal = connection.refusals(forClient: run.client).first {
            s.failure = [s.failure, "HTTPS 연결 도움이 막은 연결: \(refusal.host) — \(refusal.reason)"]
                .compactMap { $0 }.joined(separator: " ")
        }
        speedTest = s
        processQueue()
    }

    /// Login entry points open the in-app browser tab (there is no separate login window any more).
    public func openLoginWindow(url: String? = nil) {
        selectedTab = .browser
        if let url = url, !url.isEmpty { browser.open(url) } else { browser.activate() }
    }

    /// Opens the login window with the address currently typed in the main bar (if it is an http/https address).
    public func openLoginWindowFromInput() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
           url.host != nil {
            openLoginWindow(url: trimmed)
        } else {
            openLoginWindow(url: nil)
        }
    }

    /// Clears the one shared session: every tab's page is reset (their views used the cleared store).
    public func clearLoginSession() {
        if let primary = primaryModel { primary.clearLoginSession(); return }
        clearAllTabThumbnails()
        for tab in allBrowserTabs { tab.teardown() }
        if let ws = _sawWorkspace {
            for session in ws.sessions.values {
                if session.runStatus == "running" {
                    session.takeoverManual()
                }
            }
        }
        LiveWidgetSession.resetAll()
        session.clearPersisted()
        useLoginSessionForInput = false
        loungeLoginRestoreTabIDs.removeAll()
        autoLoginLogoutSuppressedOrigins.removeAll()
    }

    /// Settings "캐시 정리" state: the button is disabled while `isClearingCache`, the outcome stays visible in `cacheCleanupMessage`.
    @Published public private(set) var isClearingCache = false
    @Published public private(set) var cacheCleanupMessage: String?

    /// Clears only the browser's HTTP cache (WebKit memory/disk cache of the app's store), generated preview images and the
    /// saved bookmark icon/color cache (they are fetched again on the next visit to the start page).
    /// Cookies, logins, site storage, downloads, history and job work folders are not touched; previews of jobs that
    /// are not finished (active or retryable) are kept. Overlapping calls are ignored.
    /// Size of what "캐시 정리" can remove and measure (previews + bookmark icon file). nil = not measured yet or unreadable.
    /// The WebKit HTTP cache is cleared too but has no reliable public size API, so it is never part of this number.
    @Published public private(set) var measuredCacheBytes: Int64?
    @Published public private(set) var isMeasuringCache = false
    private var cacheMeasureToken = 0

    /// Re-measures off the main thread. Only the latest call may publish; a failed part yields nil (no partial total).
    public func refreshCacheUsage() {
        cacheMeasureToken += 1
        let token = cacheMeasureToken
        isMeasuringCache = true
        let keepIds = Set(jobs.filter { $0.state != .completed && $0.state != .completedWithSubtitleFailure }.map { $0.id })
        let thumbnails = thumbnailDirectory
        let bookmarkFile = config.storeDirectory.appendingPathComponent(BookmarkAppearanceManager.cacheFileName, isDirectory: false)
        Task { [weak self] in
            let thumbBytes = await JobThumbnailCache.measureGenerated(directory: thumbnails, keepJobIds: keepIds)
            let bookmarkBytes = await Task.detached(priority: .utility) { () -> Int64? in
                var st = stat()
                if lstat(bookmarkFile.path, &st) != 0 { return errno == ENOENT ? 0 : nil }
                return (st.st_mode & S_IFMT) == S_IFREG ? Int64(st.st_size) : 0   // symlinks are neither counted nor removed
            }.value
            guard let self, token == self.cacheMeasureToken else { return }
            if let t = thumbBytes, let b = bookmarkBytes { self.measuredCacheBytes = t + b } else { self.measuredCacheBytes = nil }
            self.isMeasuringCache = false
        }
    }

    public func clearCaches() {
        guard !isClearingCache else { return }
        isClearingCache = true
        cacheCleanupMessage = "캐시를 정리하는 중입니다..."
        let keepIds = Set(jobs.filter { $0.state != .completed && $0.state != .completedWithSubtitleFailure }.map { $0.id })
        let thumbnails = thumbnailDirectory
        // Synchronous: bumps the cache generation now so fetches already in flight cannot re-save stale results.
        let bookmarkIcons = BookmarkAppearanceManager.shared.clearCachedAppearances()
        Task { [weak self] in
            guard let self else { return }
            let web = await self.session.clearHTTPCache()
            let thumbs = await JobThumbnailCache.clearGenerated(directory: thumbnails, keepJobIds: keepIds)
            let size = ByteCountFormatter.string(fromByteCount: thumbs.bytes, countStyle: .file)
            let webText: String
            switch web {
            case .cleared: webText = "브라우저 캐시를 비웠습니다"
            case .busy: webText = "세션을 지우는 중이라 브라우저 캐시는 건너뜀"
            case .nothingToClear: webText = "비울 브라우저 캐시 없음"
            }
            self.cacheCleanupMessage = "\(webText) · 미리보기 이미지 \(thumbs.files)개(\(size)) 삭제 · 즐겨찾기 아이콘·색상 \(bookmarkIcons)개 삭제. 로그인·다운로드·기록은 그대로입니다."
            self.isClearingCache = false
            self.refreshCacheUsage()
        }
    }

    /// Helper/mode change: each tab remembers what it had open, the shared connection store is detached,
    /// then the active tab reopens its page in the new session and background tabs reopen theirs when selected.
    func connectionModeChangedForAllTabs(skippingActiveReopen: LoginBrowserModel? = nil, carryPending: Bool = false) {
        // Stopping the browsing helper reports a status change; tabs must not prepare against stores about to be detached.
        let previousSuppression = suppressTabStatusCallback
        suppressTabStatusCallback = true
        defer { suppressTabStatusCallback = previousSuppression }
        let activeIDs = allSelectedTabIDs
        let inventory = allBrowserTabs
        let snapshots = inventory.compactMap { tab -> (LoginBrowserModel, LoginBrowserModel.ModeSnapshot)? in
            if tab === skippingActiveReopen {
                return nil
            }
            return (tab, tab.captureModeSnapshot(carryPending: carryPending))
        }
        if let incoming = skippingActiveReopen {
            incoming.teardown()
        }
        for (tab, _) in snapshots {
            removeTabThumbnail(for: tab.tabID)
            tab.teardown()
        }
        LiveWidgetSession.resetAll()
        session.detachConnectionStore()
        session.detachAlternateStore()
        // With the global switch on, the assist route is the global helper; the browsing-only helper is not needed.
        if connection.enabled { browsingConnection.setEnabled(false) }
        for (tab, snapshot) in snapshots {
            let isActive: Bool
            if let pid = tab.sawProjectID {
                let isSessActive = tab.sawWorkspace?.sessions[pid]?.activeBrowser?.tabID == tab.tabID
                let isProjSelected = tab.sawWorkspace?.selectedProjectID == pid
                isActive = isSessActive && isProjSelected
            } else {
                isActive = activeIDs.contains(tab.tabID)
            }
            tab.reopenAfterModeChange(snapshot, active: isActive)
        }
        resumeVisibleTabPreviews()
    }

    /// Resets the other tabs that sit on the same store as the tab about to replace that store (their pages stay as
    /// remembered addresses only). Tabs on the other route's store are not touched.
    func teardownOtherTabs(usingPrimaryStore primary: Bool, except keep: LoginBrowserModel) {
        LiveWidgetSession.resetAll()
        // A restored tab not shown yet holds no view on either store; tearing it down would only drop its address.
        // The same holds for a tab that only remembers its address after a connection change.
        for tab in allBrowserTabs where tab !== keep && !tab.restoresOnActivate && !tab.holdsPendingAddress
            && tab.usesPrimaryStore == primary { tab.teardown() }
    }

    // MARK: - Per-site connection route

    /// Route of sites without a choice: the global switch.
    var defaultRoute: BrowsingRoute { connection.enabled ? .assist : .direct }

    /// The helper behind the assist route: the global one when the switch is on, else the browsing-only one.
    var assistConnection: ConnectionManager { connection.enabled ? connection : browsingConnection }

    func connectionManager(for route: BrowsingRoute) -> ConnectionManager? {
        route == .assist ? assistConnection : nil
    }

    /// The primary store (the long-standing identifier) serves the global switch's route; the alternate store the other.
    func isPrimaryRoute(_ route: BrowsingRoute) -> Bool { (route == .assist) == connection.enabled }

    /// The user's explicit choice for this exact host, as a route (nil = unset).
    func explicitRoute(forHost host: String?) -> BrowsingRoute? { siteRoutes.choice(forHost: host)?.route }

    /// Explicit destination choice first, then the route the navigation inherits (opener / current page), then the
    /// global default. The inherited route is a runtime value and never becomes an explicit choice.
    func route(forHost host: String?, inherited: BrowsingRoute? = nil) -> BrowsingRoute {
        explicitRoute(forHost: host) ?? inherited ?? defaultRoute
    }

    /// Returns the exact persistent WKWebsiteDataStore instance for the given service URL/route.
    public func store(for service: AIService) -> WKWebsiteDataStore {
        if service.isHana {
            return HanaPanelHost.shared.webView.configuration.websiteDataStore
        }
        guard let url = URL(string: service.homeURL), let host = url.host else {
            let helper = connectionManager(for: defaultRoute)
            let proxy = defaultRoute == .assist ? helper?.webProxyConfiguration() : nil
            return session.ensureStore(proxy: proxy, generation: helper?.generation)
        }
        let targetRoute = route(forHost: host)
        let isPrimary = isPrimaryRoute(targetRoute)
        let helper = connectionManager(for: targetRoute)
        let mode: Int? = helper?.generation
        let proxy = targetRoute == .assist ? helper?.webProxyConfiguration() : nil
        if isPrimary {
            return session.ensureStore(proxy: proxy, generation: mode)
        } else {
            return session.ensureAlternateStore(proxy: proxy, generation: mode)
        }
    }

    /// Makes sure the assist route has a helper that is running or starting, and returns it. While the global switch is
    /// off this starts the browsing-only helper on demand; an already failed helper is not restarted silently.
    func prepareAssistRoute() -> ConnectionManager {
        if connection.enabled { return connection }
        if !browsingConnection.enabled { browsingConnection.setEnabled(true) }
        return browsingConnection
    }

    /// Saves the browser's TLS auto-retry preference and applies it live to both route helpers (no restart).
    func setBrowserAutoRetryTLS(_ on: Bool) {
        preferences.setAutoRetryTLS(on)
        connection.setAutoRetryTLS(on)
        browsingConnection.setAutoRetryTLS(on)
    }

    func restartBrowsingAssist() {
        guard !connection.enabled, browsingConnection.enabled else { return }
        browsingConnection.restart()
    }

    /// The browsing helper restarted with new credentials: views on the alternate store still point at the old helper
    /// and are reset (only those; tabs on the primary store and running downloads are untouched).
    private func resetStaleAlternateRouteTabs() {
        guard !connection.enabled, session.alternateStore != nil,
              session.alternateProxyGeneration != browsingConnection.generation else { return }
        let affected = allBrowserTabs.filter { !$0.usesPrimaryStore && $0.hasWebView }
        let activeIDs = allSelectedTabIDs
        let snapshots = affected.map { ($0, $0.captureModeSnapshot(carryPending: true)) }
        for (tab, _) in snapshots {
            removeTabThumbnail(for: tab.tabID)
            tab.teardown()
        }
        LiveWidgetSession.resetAll()
        session.detachAlternateStore()
        for (tab, snapshot) in snapshots {
            let isActive: Bool
            if let pid = tab.sawProjectID {
                let isSessActive = tab.sawWorkspace?.sessions[pid]?.activeBrowser?.tabID == tab.tabID
                let isProjSelected = tab.sawWorkspace?.selectedProjectID == pid
                isActive = isSessActive && isProjSelected
            } else {
                isActive = activeIDs.contains(tab.tabID)
            }
            tab.reopenAfterModeChange(snapshot, active: isActive)
        }
        resumeVisibleTabPreviews()
    }

    /// A pop-up / `target=_blank` whose destination has an explicit choice different from the opener's route cannot
    /// use WebKit's configuration (it is bound to the opener's store). A fresh tab is opened on the destination's route
    /// instead; it has no `window.opener`. Nil = nothing was opened.
    func openRoutedTab(from opener: LoginBrowserModel, url: URL, route: BrowsingRoute,
                       keepOpenerSelected: Bool) -> LoginBrowserModel? {
        guard browser === opener, tabs.count < Self.maxTabs,
              let index = tabs.firstIndex(where: { $0 === opener }) else { return nil }
        let tab = LoginBrowserModel()
        tab.appModel = self
        setTabOpener(childID: tab.tabID, openerID: opener.tabID)
        tab.startOnRoute(url, route: route)
        if keepOpenerSelected && webAppID == nil {
            tabs.insert(tab, at: index + 1)
            extensionLifecycle?.tabOpened(tab)
            schedulePopupBurstFocus(firstTabID: tab.tabID, openerID: opener.tabID)
            tab.prepare()
        } else {
            captureTabThumbnail(for: opener, force: true)
            opener.didDeactivate()
            tabs.insert(tab, at: index + 1)
            selectedTabID = tab.tabID
            tab.activate()
            extensionLifecycle?.tabOpened(tab)
            extensionLifecycle?.tabActivated(tab, previous: opener)
        }
        return tab
    }

    // MARK: - 창 사이 탭 이동(탭 줄 드래그)

    /// 창 사이를 옮겨 가는 탭. 웹뷰·기록·로그인(공유 세션)·모바일 보기 설정이 그대로 따라간다.
    struct TransferredTab {
        let tab: LoginBrowserModel
        let mobileMode: TabMobileMode?
    }

    /// 이 창의 탭 줄 안에서 탭 순서만 바꾼다(탭·페이지·선택은 그대로). 바뀐 것이 없으면 false.
    @discardableResult
    func reorderTab(_ id: UUID, toIndex target: Int) -> Bool {
        guard !isBackingOnly, let from = tabs.firstIndex(where: { $0.tabID == id }) else { return false }
        let destination = max(0, min(target, tabs.count - 1))
        guard destination != from else { return false }
        var reordered = tabs
        let moving = reordered.remove(at: from)
        reordered.insert(moving, at: destination)
        tabs = reordered
        return true
    }

    /// 다른 창이 이 탭을 받을 수 있는지(플래너 프로젝트 탭·라운지 자리 탭은 옮기지 않는다).
    func canGiveTab(_ id: UUID) -> Bool {
        guard !isBackingOnly, let tab = tabs.first(where: { $0.tabID == id }) else { return false }
        return tab.sawProjectID == nil
    }

    /// 이 창이 탭 하나를 더 받을 자리가 있는지.
    var canReceiveTransferredTab: Bool { webAppID == nil && pageTabs.count < Self.maxTabs }

    /// 탭을 이 창에서 떼어 낸다. 웹뷰는 해제하지 않고 그대로 넘기며(teardown 없음), 호출한 쪽이 곧바로 다른 창에 붙여야 한다.
    /// 떼고 나면 이 창이 비는 경우: 추가 창은 빈 새 탭을 채우고(호출한 쪽이 창을 닫는다), 주 창은 평소 마지막 탭을 닫을 때와
    /// 같게 라운지(또는 새 탭)로 돌아간다. 이동할 수 없으면 아무것도 바꾸지 않고 nil.
    func takeTabForTransfer(_ id: UUID) -> TransferredTab? {
        guard canGiveTab(id), let index = tabs.firstIndex(where: { $0.tabID == id }) else { return nil }
        let tab = tabs[index]
        if id == pendingPopupBurstFirstTabID { cancelPendingPopupBurstFocus() }
        removeTabThumbnail(for: id)
        previewRequests.remove(id)
        previewLoads.removeValue(forKey: id)
        previewRouteWaits.removeValue(forKey: id)
        previewVisibleIDs.remove(id)
        tabOpeners.removeValue(forKey: id)
        for (child, opener) in tabOpeners where opener == id { tabOpeners.removeValue(forKey: child) }
        loungeLoginRestoreTabIDs.remove(id)
        if let batch = loungeReturnContext, batch.remainingTabIDs.contains(id) || batch.priorTabID == id {
            loungeReturnContext = nil
        }
        let mobileMode = tabMobileModes.removeValue(forKey: id)
        let wasSelected = id == selectedTabID
        if wasSelected { tab.didDeactivate() }
        extensionLifecycle?.tabClosed(tab)

        if tabs.count == 1 {
            if isSatellite {
                let filler = LoginBrowserModel()
                filler.startTarget = .newWindow
                filler.appModel = self
                tabs = [filler]
                selectedTabID = filler.tabID
            } else if lounge != nil {
                let backing = LoginBrowserModel()
                backing.appModel = self
                backing.skipStartPage = true
                clearAllTabThumbnails()
                tabOpeners.removeAll()
                loungeReturnContext = nil
                loungeLoginRestoreTabIDs.removeAll()
                isTabOverviewPresented = false
                selectedTab = .browser
                tabs = [backing]
                selectedTabID = backing.tabID
                markBackingTab(backing)
                clearAddressFocusRequest()
                extensionLifecycle?.tabOpened(backing)
                extensionLifecycle?.tabActivated(backing, previous: nil)
                if returnToFavoritesHome { selectFavoritesHome() } else { setLoungePresented(true) }
            } else {
                let fresh = LoginBrowserModel()
                fresh.startTarget = .newWindow
                fresh.appModel = self
                isTabOverviewPresented = false
                selectedTab = .browser
                tabs = [fresh]
                selectedTabID = fresh.tabID
                fresh.activate()
                extensionLifecycle?.tabOpened(fresh)
                extensionLifecycle?.tabActivated(fresh, previous: nil)
                requestAddressFocus(for: fresh, isNewTab: true)
            }
        } else {
            tabs.remove(at: index)
            pruneOrphanedTabThumbnails()
            if wasSelected {
                let next = tabs[min(index, tabs.count - 1)]
                selectedTabID = next.tabID
                next.activate()
                extensionLifecycle?.tabActivated(next, previous: nil)
            }
        }
        return TransferredTab(tab: tab, mobileMode: mobileMode)
    }

    /// `takeTabForTransfer` 로 떼어 낸 탭을 이 창에 붙이고 보여 준다(보던 탭 뒤, 이 창의 라운지·모아보기는 걷는다).
    func adoptTransferredTab(_ moved: TransferredTab) {
        let tab = moved.tab
        leaveFavoritesHome()
        let backing = isBackingOnly ? tabs[0] : nil
        revealBackingTab()
        setLoungePresented(false, why: .newTab)
        if isTabOverviewPresented { isTabOverviewPresented = false }
        selectedTab = .browser
        tab.appModel = self
        if let mode = moved.mobileMode { tabMobileModes[tab.tabID] = mode }
        let previous = browser
        captureTabThumbnail(for: previous, force: true)
        previous.didDeactivate()
        let index = tabs.firstIndex { $0.tabID == selectedTabID }.map { $0 + 1 } ?? tabs.count
        tabs.insert(tab, at: index)
        selectedTabID = tab.tabID
        tab.activate()
        extensionLifecycle?.tabOpened(tab)
        extensionLifecycle?.tabActivated(tab, previous: previous)
        if let backing { discardBackingTab(backing) }
        clearAddressFocusRequest()
    }

    /// 새 창이 첫 탭으로 받은 탭에 필요한 마무리(모바일 보기 설정 인계·활성화).
    func finishAdoptingFirstTab(_ moved: TransferredTab) {
        if let mode = moved.mobileMode { tabMobileModes[moved.tab.tabID] = mode }
        moved.tab.activate()
    }

    // MARK: - Browser tabs

    public func setTabOverviewPresented(_ presented: Bool) {
        if presented {
            setLoungePresented(false, why: .tabOverview)
            if selectedTab != .browser {
                selectedTab = .browser
            }
            clearAddressFocusRequest()
            isMediaCandidatePresented = false
            refreshTabOverviewThumbnails()
            isTabOverviewPresented = true
        } else {
            guard isTabOverviewPresented else { return }
            isTabOverviewPresented = false
            browser.scheduleAutoLoginIfNeeded()
        }
    }

    public func toggleTabOverview() {
        if selectedTab != .browser {
            setTabOverviewPresented(true)
        } else {
            setTabOverviewPresented(!isTabOverviewPresented)
        }
    }

    public func selectTabFromOverview(_ id: UUID) {
        if selectedTab != .browser {
            selectedTab = .browser
        }
        isTabOverviewPresented = false
        selectTab(id)
    }

    func tabThumbnail(for tab: LoginBrowserModel) -> NSImage? {
        guard !tab.isShowingHome,
              let entry = tabThumbnails[tab.tabID] else {
            return nil
        }
        if let currentURL = tab.currentURL?.absoluteString, !currentURL.isEmpty {
            return entry.urlString == currentURL ? entry.image : nil
        }
        guard tab.holdsPendingAddress,
              !tab.address.isEmpty,
              entry.urlString == tab.address || entry.sourceURLString == tab.address else {
            return nil
        }
        return entry.image
    }

    func removeTabThumbnail(for tabID: UUID) {
        tabThumbnailGeneration[tabID, default: 0] &+= 1
        tabThumbnails.removeValue(forKey: tabID)
    }

    func clearAllTabThumbnails() {
        for key in tabThumbnailGeneration.keys {
            tabThumbnailGeneration[key, default: 0] &+= 1
        }
        tabThumbnails.removeAll()
    }

    func pruneOrphanedTabThumbnails() {
        let validIDs = Set(tabs.map(\.tabID))
        for key in Array(tabThumbnails.keys) where !validIDs.contains(key) {
            tabThumbnails.removeValue(forKey: key)
        }
        for key in Array(tabThumbnailGeneration.keys) where !validIDs.contains(key) {
            tabThumbnailGeneration.removeValue(forKey: key)
        }
    }

    /// Keep detached tabs in the real window's rendering tree behind its content while WebKit paints their preview.
    func captureTabThumbnail(for tab: LoginBrowserModel, force: Bool = false) {
        let tabID = tab.tabID
        guard tabs.contains(where: { $0.tabID == tabID }), !tab.isShowingHome,
              let currentURL = tab.currentURL?.absoluteString,
              !tab.isUnseenPreview || tab.previewPageReady,
              let webView = tab.webView, webView.fullscreenState == .notInFullscreen else { return }
        let expectedAttempt = tab.logicalAttemptId
        let sourceURLString = tab.isUnseenPreview ? tab.previewSourceURL?.absoluteString : nil
        if !force, let entry = tabThumbnails[tabID],
           entry.urlString == currentURL, entry.attemptId == expectedAttempt { return }
        guard tabThumbnailCaptures.insert(tabID).inserted else { return }

        let generation = (tabThumbnailGeneration[tabID] ?? 0) &+ 1
        tabThumbnailGeneration[tabID] = generation
        let originalParent = webView.superview
        let originalFrame = webView.frame
        let originalAutoresizing = webView.autoresizingMask
        var renderHost: NSView?
        if webView.window == nil || webView.bounds.width <= 1 || webView.bounds.height <= 1 {
            let window = browser.webView?.window ?? NSApp.windows.first {
                $0.isVisible && $0.identifier?.rawValue == "htt-workbench"
            }
            guard let content = window?.contentView else {
                tabThumbnailCaptures.remove(tabID)
                return
            }
            let size = originalFrame.width > 10 && originalFrame.height > 10
                ? originalFrame.size : NSSize(width: 1000, height: 700)
            let host = NSView(frame: NSRect(origin: .zero, size: size))
            host.wantsLayer = true
            host.layer?.masksToBounds = true
            content.addSubview(host, positioned: .below, relativeTo: content.subviews.first)
            webView.removeFromSuperview()
            webView.autoresizingMask = [.width, .height]
            webView.frame = host.bounds
            host.addSubview(webView)
            host.layoutSubtreeIfNeeded()
            renderHost = host
        }

        var finished = false
        func finish() {
            guard !finished else { return }
            finished = true
            // A user selecting this tab may already have reclaimed its web view; never move it back then.
            if let host = renderHost, webView.superview === host {
                webView.removeFromSuperview()
                webView.frame = originalFrame
                webView.autoresizingMask = originalAutoresizing
                if let parent = originalParent as? LoginWebViewRepresentable.Container {
                    if parent.webView === webView { parent.addSubview(webView) }
                } else {
                    originalParent?.addSubview(webView)
                }
            }
            renderHost?.removeFromSuperview()
            self.tabThumbnailCaptures.remove(tabID)
        }
        func isCurrentCapture() -> Bool {
            !finished && self.tabThumbnailGeneration[tabID] == generation
                && self.tabs.contains(where: { $0 === tab })
                && tab.webView === webView && !tab.isShowingHome
                && tab.logicalAttemptId == expectedAttempt
                && tab.currentURL?.absoluteString == currentURL
        }
        func snapshot(_ retries: Int) {
            guard isCurrentCapture() else { finish(); return }
            let config = WKSnapshotConfiguration()
            config.afterScreenUpdates = true
            config.snapshotWidth = NSNumber(value: Double(Self.maxThumbnailWidth))
            let bounds = webView.bounds
            config.rect = CGRect(x: bounds.minX, y: bounds.minY,
                                 width: max(1, bounds.width), height: max(1, min(bounds.height, bounds.width * 0.72)))
            webView.takeSnapshot(with: config) { [weak self] image, error in
                Task { @MainActor in
                    guard let self, isCurrentCapture() else { finish(); return }
                    if error == nil, let image, image.size.width > 1, image.size.height > 1 {
                        self.tabThumbnails[tabID] = TabThumbnailEntry(
                            tabID: tabID,
                            urlString: currentURL,
                            sourceURLString: sourceURLString,
                            attemptId: expectedAttempt,
                            image: image
                        )
                        finish()
                        self.reclaimPreviewTabIfEligible(
                            tab,
                            expectedGeneration: generation,
                            expectedWebView: webView,
                            expectedAttempt: expectedAttempt,
                            committedURLString: currentURL
                        )
                    } else if retries > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { snapshot(retries - 1) }
                    } else {
                        finish()
                    }
                }
            }
        }
        // A real window attachment needs a layout/paint turn before its first snapshot.
        DispatchQueue.main.asyncAfter(deadline: .now() + (renderHost == nil ? 0 : 0.15)) { snapshot(2) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { finish() }
    }

    private func reclaimPreviewTabIfEligible(
        _ tab: LoginBrowserModel,
        expectedGeneration: Int,
        expectedWebView: WKWebView,
        expectedAttempt: Int,
        committedURLString: String
    ) {
        let tabID = tab.tabID
        guard tabs.contains(where: { $0 === tab }),
              selectedTabID != tabID,
              browser !== tab,
              displayedBrowser !== tab,
              favoritesHome !== tab,
              backingTabID != tabID,
              !session.isClearing,
              !tabThumbnailCaptures.contains(tabID),
              tabThumbnailGeneration[tabID] == expectedGeneration,
              tab.webView === expectedWebView,
              tab.logicalAttemptId == expectedAttempt,
              let entry = tabThumbnails[tabID],
              entry.urlString == committedURLString,
              entry.attemptId == expectedAttempt,
              !loungeLoginRestoreTabIDs.contains(tabID),
              pendingPopupBurstFirstTabID != tabID,
              tab.canReclaimAfterOverviewThumbnail else {
            return
        }
        tab.reclaimAfterOverviewThumbnail()
        previewRequests.remove(tabID)
        previewLoads.removeValue(forKey: tabID)
        previewRouteWaits.removeValue(forKey: tabID)
    }

    func refreshTabOverviewThumbnails() {
        pruneOrphanedTabThumbnails()
        for tab in tabs {
            captureTabThumbnail(for: tab, force: true)
        }
    }

    /// 탭 전체보기에 아직 불러오지 않은 탭(되살린 탭·라운지 탭)의 카드가 보였다.
    func requestTabPreview(_ id: UUID) {
        previewVisibleIDs.insert(id)
        guard isTabOverviewPresented, let tab = tabs.first(where: { $0.tabID == id }), !tab.previewFailed,
              tab.previewsInOverview || (tab.isUnseenPreview && tabThumbnail(for: tab) == nil) else { return }
        tab.previewState = .loading
        // 이미 뒤에서 불러오는 중인 탭(라운지)도 같은 시간 제한으로 지켜본다.
        if tab.isUnseenPreview {
            if previewLoads[id] == nil { previewLoads[id] = Date() }
        } else {
            // 연결 변경으로 초기화된 탭의 이전 로드 기록은 버린다.
            previewLoads[id] = nil
            previewRequests.insert(id)
        }
        guard previewPump == nil else { return }
        previewPump = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, self.isTabOverviewPresented, self.advanceTabPreviews() {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            // 취소된 이전 작업은 새로 만든 작업의 자리를 비우지 않는다.
            if !Task.isCancelled { self?.previewPump = nil }
        }
    }

    func cancelTabPreviewRequest(_ id: UUID) {
        previewVisibleIDs.remove(id)
        previewRouteWaits[id] = nil
        if previewRequests.remove(id) != nil { tabs.first { $0.tabID == id }?.previewState = .none }
    }

    /// "다시 시도": 실패를 풀고 한 번 더 요청한다. 연결 도움은 여기서 다시 켜지 않는다.
    func retryTabPreview(_ id: UUID) {
        guard let tab = tabs.first(where: { $0.tabID == id }) else { return }
        tab.resetPreviewForRetry()
        requestTabPreview(id)
    }

    private func resetTabPreviewQueue() {
        previewPump?.cancel()
        previewPump = nil
        // 전체보기가 맡은 것만 멈춘다. 닫은 직후 라운지가 시작한 뒤쪽 로드는 건드리지 않는다.
        let tracked = previewRequests.union(previewLoads.keys)
        previewRequests.removeAll()
        previewRouteWaits.removeAll()
        previewLoads.removeAll()
        for tab in tabs where tracked.contains(tab.tabID) {
            // 다 열린 미리보기 페이지는 캡처가 진행 중일 때만 그대로 두고, 끝나지 않았거나 캡처가 없는 것은 멈춘다.
            if tab.isUnseenPreview && tab.previewPageReady && tabThumbnailCaptures.contains(tab.tabID) {
                tab.previewState = .none
            } else {
                tab.cancelUnfinishedPreview()
            }
        }
    }

    private func resumeVisibleTabPreviews() {
        for id in previewVisibleIDs { requestTabPreview(id) }
    }

    /// 끝났거나 실패했거나 오래 걸리는 것은 자리에서 빼고, 보이는 카드를 탭 순서대로 이어서 불러온다. 남은 일이 없으면 false.
    private func advanceTabPreviews() -> Bool {
        previewLoads = previewLoads.filter { id, started in
            guard let tab = tabs.first(where: { $0.tabID == id }) else { return false }
            if tabThumbnail(for: tab) != nil {
                tab.previewState = .none
                return false
            }
            // 선택했거나 이미 실패 처리된 탭.
            guard tab.isUnseenPreview else {
                if tab.previewState == .loading { tab.previewState = .none }
                return false
            }
            let expired = Date().timeIntervalSince(started) >= Self.previewLoadLimit
            if expired || (tab.lastError != nil && !tab.isLoading && !tab.previewPageReady) {
                tab.failPreview("미리보기를 불러오지 못했습니다", retryable: true)
                return false
            }
            if tab.previewPageReady { captureTabThumbnail(for: tab) }
            return true
        }
        for tab in tabs where previewRequests.contains(tab.tabID) {
            guard tab.previewsInOverview else {
                previewRequests.remove(tab.tabID)
                continue
            }
            switch tab.overviewPreviewRoute {
            case .ready:
                previewRouteWaits[tab.tabID] = nil
                guard previewLoads.count < Self.maxPreviewLoads else { continue }
                previewRequests.remove(tab.tabID)
                previewLoads[tab.tabID] = Date()
                tab.loadForOverviewPreview()
            case .starting:
                let since = previewRouteWaits[tab.tabID] ?? Date()
                previewRouteWaits[tab.tabID] = since
                guard Date().timeIntervalSince(since) >= Self.previewRouteLimit else { continue }
                fallthrough
            case .unavailable:
                previewRequests.remove(tab.tabID)
                previewRouteWaits[tab.tabID] = nil
                tab.failPreview("연결 도움이 준비되지 않아 미리보기를 만들지 못했습니다", retryable: true)
            }
        }
        previewRequests.formIntersection(tabs.map(\.tabID))
        return !previewLoads.isEmpty || !previewRequests.isEmpty
    }

    /// "+": a blank tab with the usual start behaviour (built-in home or the user's start page).
    @discardableResult
    func newTab(explicitURL: Bool = false) -> LoginBrowserModel? {
        // 웹 앱 전용 창에는 탭 줄이 없다: 숨은 탭을 만들지 않고 보고 있는 화면에서 연다(뒤로 가기로 돌아온다).
        if webAppID != nil {
            return browser
        }
        leaveFavoritesHome()
        let backing = isBackingOnly ? tabs[0] : nil
        revealBackingTab()
        setLoungePresented(false, why: .newTab)
        if isTabOverviewPresented {
            isTabOverviewPresented = false
        }
        let tab = LoginBrowserModel()
        tab.skipStartPage = explicitURL
        tab.appModel = self
        let index = tabs.firstIndex(where: { $0.tabID == selectedTabID }) ?? (tabs.count - 1)
        let previous = browser
        captureTabThumbnail(for: previous, force: true)
        browser.didDeactivate()
        tabs.insert(tab, at: index + 1)
        selectedTabID = tab.tabID
        tab.activate()
        extensionLifecycle?.tabOpened(tab)
        extensionLifecycle?.tabActivated(tab, previous: previous)
        if let backing { discardBackingTab(backing) }
        requestAddressFocus(for: tab, isNewTab: true, isExplicit: !explicitURL)
        return tab
    }

    /// Upper bound of addresses taken from one external request (`open -a ... URL`, command line, URL event).
    static let maxExternalURLsPerRequest = 10

    /// Opens http(s) addresses handed over by the OS (normal tabs of this app only; no private mode, no downloads).
    /// Each address passes `BrowserPreferences.validateWebURL` (credentials, control characters, overlong, other
    /// schemes are dropped). A blank/home tab is reused first; otherwise a new tab is added while `maxOpenTabs` allows.
    /// Routing is `LoginBrowserModel.open`'s own: the destination's explicit choice, else the global default.
    /// Returns how many were opened and how many were not (invalid, duplicate, over the list bound or the tab cap).
    @discardableResult
    func openExternalURLs(_ rawURLs: [String]) -> (opened: Int, skipped: Int) {
        openURLs(rawURLs, limit: Self.maxExternalURLsPerRequest)
    }

    @discardableResult
    func openHistoryURLs(_ urls: [String]) -> (opened: Int, skipped: Int) {
        openURLs(urls, limit: Self.maxOpenTabs)
    }

    private func openURLs(_ rawURLs: [String], limit: Int) -> (opened: Int, skipped: Int) {
        var valid: [String] = []
        for raw in rawURLs.prefix(64) {   // bounded scan
            if valid.count >= limit { break }
            if let fileCandidate = URL(string: raw), fileCandidate.isFileURL {
                let standardized = fileCandidate.standardizedFileURL.resolvingSymlinksInPath()
                let path = standardized.path
                if path.utf8.count <= 4096,
                   !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
                    let ext = standardized.pathExtension.lowercased()
                    if ext == "html" || ext == "htm" || ext == "xhtml" {
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue {
                            let validatedStr = standardized.absoluteString
                            if !valid.contains(validatedStr) {
                                valid.append(validatedStr)
                                continue
                            }
                        }
                    }
                }
            }
            if let url = BrowserPreferences.validateWebURL(raw), !valid.contains(url) {
                valid.append(url)
            }
        }
        let candidates = Array(valid.prefix(limit))
        var opened = 0
        // Saved tabs come first, so these addresses open on top of them in either launch order.
        guard !candidates.isEmpty else { return (0, rawURLs.count) }
        restoreBrowserSessionIfNeeded()
        guard browser.isShowingHome || tabs.count < Self.maxOpenTabs else {
            browser.notice = "열린 탭이 \(Self.maxOpenTabs)개라 일부 주소를 열지 못했습니다. 탭을 닫고 다시 열어 주세요."
            return (0, rawURLs.count)
        }
        selectedTab = .browser
        leaveFavoritesHome()
        revealBackingTab()
        setLoungePresented(false, why: .externalURL)
        for url in candidates {
            let current = browser
            if current.isShowingHome || webAppID != nil {   // blank/home tab: open() drops its stale home view
                current.open(url)
            } else if tabs.count < Self.maxOpenTabs, let tab = newTab(explicitURL: true) {
                tab.open(url)
            } else {
                continue
            }
            opened += 1
        }
        if opened < candidates.count {
            browser.notice = "열린 탭이 \(Self.maxOpenTabs)개라 일부 주소를 열지 못했습니다. 탭을 닫고 다시 열어 주세요."
        }
        return (opened, max(0, rawURLs.count - opened))
    }

    /// Switching only changes which tab is shown: no page, view, candidate list or session is touched.
    func selectTab(_ id: UUID) {
        guard let next = tabs.first(where: { $0.tabID == id }) else { return }
        leaveFavoritesHome()
        cancelPendingPopupBurstFocus()
        setLoungePresented(false, why: .tabSelect)
        if isTabOverviewPresented {
            isTabOverviewPresented = false
        }
        guard id != selectedTabID else {
            if !next.hasBeenPresented && (next.restoresOnActivate || next.isUnseenPreview) {
                next.activate()
            }
            return
        }
        previewRequests.remove(id)
        previewLoads.removeValue(forKey: id)
        previewRouteWaits.removeValue(forKey: id)
        let previous = browser
        captureTabThumbnail(for: previous, force: true)
        browser.didDeactivate()
        selectedTabID = id
        next.activate()
        extensionLifecycle?.tabActivated(next, previous: previous)
        if next.isShowingHome && next.address.isEmpty { requestAddressFocus(for: next) } else { clearAddressFocusRequest() }
    }

    /// Closes one tab: its own loading, callbacks and observations stop and its token is invalidated. The shared
    /// cookie store and the other tabs are untouched. With a lounge, closing the last tab (page or New Tab) leaves the
    /// lounge and no tab (only the hidden backing model). Without a lounge (isolated runs) the last page resets to a
    /// New Tab, and closing the sole New Tab terminates the application.
    func closeTab(_ id: UUID) {
        if id == pendingPopupBurstFirstTabID {
            cancelPendingPopupBurstFocus()
        }
        removeTabThumbnail(for: id)
        previewRequests.remove(id)
        previewLoads.removeValue(forKey: id)
        previewRouteWaits.removeValue(forKey: id)
        previewVisibleIDs.remove(id)
        // 웹 앱 전용 창: 마지막 화면을 닫으면 창을 닫고, 팝업을 닫으면 그것을 연 화면으로 돌아간다.
        if webAppID != nil, tabs.count == 1, tabs[0].tabID == id {
            onRequestWindowClose?()
            return
        }
        let webAppOpener = webAppID == nil ? nil : tabOpeners[id]
        tabOpeners.removeValue(forKey: id)
        loungeLoginRestoreTabIDs.remove(id)
        var finishedBatch: LoungeReturnContext?
        if var batch = loungeReturnContext, batch.remainingTabIDs.remove(id) != nil {
            if batch.remainingTabIDs.isEmpty { finishedBatch = batch }
            loungeReturnContext = finishedBatch == nil ? batch : nil
        }
        guard let index = tabs.firstIndex(where: { $0.tabID == id }) else { return }
        let closing = tabs[index]
        if lounge != nil && tabs.count == 1 && !isSatellite {
            if !isBackingOnly { replaceLastTabWithBacking() }
            if returnToFavoritesHome {
                selectFavoritesHome()
            } else {
                setLoungePresented(true)
            }
            return
        }
        if tabs.count == 1 && closing.isShowingHome {
            if isSatellite {
                // 추가 창의 마지막 빈 탭: 앱이 아니라 이 창만 닫는다(탭 정리는 창이 닫히며 한다).
                onRequestWindowClose?()
                return
            }
            // 다른 브라우저 창이 열려 있으면 앱을 끝내지 않고 이 창만 닫는다(그 창들의 탭을 잃지 않는다).
            if !liveSatellites.isEmpty, let window = browserWindow {
                window.performClose(nil)
                return
            }
            closing.teardown()
            NSApplication.shared.terminate(nil)
            return
        }
        closing.teardown()
        tabMobileModes.removeValue(forKey: closing.tabID)
        guard tabs.count > 1 else {
            // Last loaded tab: always come back as a fresh New Tab (built-in home), never the custom start page.
            isTabOverviewPresented = false
            selectedTab = .browser
            closing.showBuiltInHome()
            closing.activate()
            requestAddressFocus(for: closing, isNewTab: true)
            return
        }
        let wasSelected = id == selectedTabID
        tabs.remove(at: index)
        pruneOrphanedTabThumbnails()
        extensionLifecycle?.tabClosed(closing)
        // 라운지로 돌아가는 묶음은 그 뒤에 새로 연 탭이나 실제 페이지가 남아 있으면 평소처럼 닫는다(새 탭을 가리지 않는다).
        if let batch = finishedBatch, batch.returnToLounge,
           !tabs.allSatisfy({ $0.isShowingHome && batch.earlierTabIDs.contains($0.tabID) }) {
            finishedBatch = nil
        }
        if wasSelected {
            var next = tabs[min(index, tabs.count - 1)]
            if let webAppOpener, let opener = tabs.first(where: { $0.tabID == webAppOpener }) { next = opener }
            if let batch = finishedBatch, let prior = tabs.first(where: { $0.tabID == batch.priorTabID }) {
                next = prior
                if !batch.returnToLounge { setLoungePresented(false) }
            }
            selectedTabID = next.tabID
            next.activate()
            extensionLifecycle?.tabActivated(next, previous: nil)
        }
        if let batch = finishedBatch, batch.returnToLounge, selectedTab == .browser,
           wasSelected || selectedTabID == batch.priorTabID {
            setLoungePresented(true)
        }
    }

    private func replaceLastTabWithBacking() {
        let closing = tabs[0]
        let backing = LoginBrowserModel()
        backing.appModel = self
        backing.skipStartPage = true
        cancelPendingPopupBurstFocus()
        clearAllTabThumbnails()
        tabOpeners.removeAll()
        loungeReturnContext = nil
        loungeLoginRestoreTabIDs.removeAll()
        isTabOverviewPresented = false
        selectedTab = .browser
        closing.teardown()
        tabMobileModes.removeValue(forKey: closing.tabID)
        tabs = [backing]
        selectedTabID = backing.tabID
        markBackingTab(backing)
        clearAddressFocusRequest()
        extensionLifecycle?.tabClosed(closing)
        extensionLifecycle?.tabOpened(backing)
        extensionLifecycle?.tabActivated(backing, previous: nil)
    }

    /// The browser's main window (registered by the window's key monitor). Only this window gets tab-close semantics.
    nonisolated(unsafe) weak var browserWindow: NSWindow?
    private var rollingTabsObservation: AnyCancellable?
    private var isHandlingUserClose = false

    /// ⌘W 가 이 창의 홈↔라운지를 막 바꿔 놓았는지 기억한다(창마다 따로). 다음 ⌘W 가 같은 화면에서 이어지면 창을 닫고,
    /// 그 사이에 사용자가 직접 다른 곳으로 옮기면(화면이 달라지면) 처음부터 다시 센다. 실제 화면 기준이며 시간·횟수 누적은 없다.
    private var homeLoungeTracker = HomeLoungeShuffleTracker()
    private var homeLoungeObservation: AnyCancellable?

    private var currentHomeLoungeScreen: HomeLoungeShuffleTracker.Screen? {
        guard selectedTab == .browser, !isTabOverviewPresented else { return nil }
        if isLoungePresented { return .lounge }
        if isFavoritesHomeVisible { return .home }
        // 라운지에서 닫기로 나온 빈 새 탭도 사용자에게는 홈 화면이다(실제 페이지·입력 중인 주소가 있으면 홈이 아니다).
        if lounge != nil, !isBackingOnly, isEmptyBlankTab(browser) { return .home }
        return nil
    }

    private func observeHomeLoungeScreens() {
        let triggers: [AnyPublisher<Void, Never>] = [
            $isLoungePresented.map { _ in () }.eraseToAnyPublisher(),
            $favoritesHome.map { _ in () }.eraseToAnyPublisher(),
            $isTabOverviewPresented.map { _ in () }.eraseToAnyPublisher(),
            $selectedTab.map { _ in () }.eraseToAnyPublisher(),
            $selectedTabID.map { _ in () }.eraseToAnyPublisher(),
            $tabs.map { _ in () }.eraseToAnyPublisher(),
            // 선택된 탭이 빈 홈에서 실제 페이지로(또는 그 반대로) 바뀌는 것도 화면 전환이다.
            Publishers.CombineLatest($tabs, $selectedTabID)
                .map { tabs, id -> AnyPublisher<Void, Never> in
                    guard let tab = tabs.first(where: { $0.tabID == id }) else { return Empty().eraseToAnyPublisher() }
                    return Publishers.MergeMany([
                        tab.$isShowingHome.map { _ in () }.eraseToAnyPublisher(),
                        tab.$currentURL.map { _ in () }.eraseToAnyPublisher(),
                        tab.$address.map { _ in () }.eraseToAnyPublisher(),
                        tab.$isLoading.map { _ in () }.eraseToAnyPublisher()
                    ]).eraseToAnyPublisher()
                }
                .switchToLatest()
                .eraseToAnyPublisher()
        ]
        // 값이 바뀐 뒤(다음 런루프)의 실제 화면만 본다.
        homeLoungeObservation = Publishers.MergeMany(triggers)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self else { return }
                self.homeLoungeTracker.observe(self.currentHomeLoungeScreen)
            }
    }

    /// ⌘W 두 번으로 창 닫기: 홈 → ⌘W(라운지) → ⌘W(창 닫기), 또는 라운지 → ⌘W(홈) → ⌘W(창 닫기).
    /// 첫 ⌘W 가 이 창의 화면을 홈↔라운지로 실제로 바꿨고 그 화면이 그대로일 때만 다음 ⌘W 가 창을 닫는다(뒤에 웹 탭이 있어도 탭 데이터는
    /// 건드리지 않고 창만 닫는다). 실제 웹페이지가 보이는 중이면 해당 없음(기존 탭 닫기). 창마다 따로 센다.
    private func closeWindowAfterHomeLoungeStepIfNeeded() -> Bool {
        guard browserWindow != nil, homeLoungeTracker.consumeIfArmed(current: currentHomeLoungeScreen) else { return false }
        closeBrowserWindow()
        return true
    }

    /// 예전의 "빈 창에서 닫기 두 번" 연타 판정은 없앴다(닫기 횟수가 아니라 실제 화면 전환으로만 창을 닫는다).
    /// 호출부 호환을 위해 남긴 빈 함수.
    func resetEmptyBrowserWindowClose() {}

    private func isEmptyBlankTab(_ tab: LoginBrowserModel) -> Bool {
        tab.isShowingHome && tab.currentURL == nil && tab.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !tab.isLoading
    }

    func closeTabFromUser(_ id: UUID) {
        if isHandlingUserClose {
            closeTab(id)
            return
        }
        isHandlingUserClose = true
        defer { isHandlingUserClose = false }
        closeTab(id)
    }

    private func closeBrowserWindow() {
        guard let target = browserWindow else { return }
        homeLoungeTracker.reset()
        rollingTabs.suspend()
        target.performClose(nil)
    }

    /// Close command (⌘W / File > Close) declared in the app's menu model, so it does not depend on rebinding a
    /// SwiftUI-owned menu item. The browser window closes tabs; any other window (open/save panel, alert) keeps the
    /// standard close.
    func performStandardClose() {
        guard let key = NSApp.keyWindow else { return }
        if key === browserWindow {
            handleCloseBrowserShortcut()
        } else {
            key.performClose(nil)
        }
    }

    // MARK: - AI Side-Panel Control

    public var activeAIPanelIsHana: Bool {
        (serviceOwner.temporaryShowHanaPanel && HanstreePlaygroundStore.shared.isConnected) || aiServices.selectedService.isHana
    }

    public func setAIPanelOpen(_ open: Bool) {
        // 비서 패널(공유 패널 하나)은 한 번에 한 창에만 붙는다. 추가 창에서 열면 그 창에 붙고, 닫으면 패널이 닫힌다.
        if let primary = primaryModel {
            primary.setAIPanelOpen(open)
            if open {
                primary.assistantHostID = ownerUUID
                browserWindow?.makeKeyAndOrderFront(nil)
            }
            return
        }
        if open && !isAIPanelOpen { assistantHostID = nil }
        if !open { assistantHostID = nil }
        if temporaryShowHanaPanel && !HanstreePlaygroundStore.shared.isConnected {
            temporaryShowHanaPanel = false
        }
        if open && aiServices.enabledServices.isEmpty && !temporaryShowHanaPanel {
            selectedTab = .ai
            isAIPanelOpen = false
            HanaPanelHost.shared.isPanelOpen = false
            thirdPartyAIHost.isPanelOpen = false
            return
        }

        isAIPanelOpen = open
        if !open {
            temporaryShowHanaPanel = false
            HanaPanelHost.shared.isPanelOpen = false
            thirdPartyAIHost.isPanelOpen = false
        } else {
            if activeAIPanelIsHana {
                HanaPanelHost.shared.isPanelOpen = true
                thirdPartyAIHost.isPanelOpen = false
            } else {
                HanaPanelHost.shared.isPanelOpen = false
                thirdPartyAIHost.isPanelOpen = true
                thirdPartyAIHost.rebindStoreIfNeeded(store(for: aiServices.selectedService))
                thirdPartyAIHost.load(service: aiServices.selectedService)
            }
        }
    }

    public func toggleAIPanel() {
        if primaryModel != nil {
            // 다른 창에 붙어 있는 패널은 이 창으로 옮겨 오고, 이 창에 붙어 있으면 닫는다.
            setAIPanelOpen(!(isAIPanelOpen && hostsAssistantDock))
            return
        }
        setAIPanelOpen(!isAIPanelOpen)
    }

    public func openAIPanel() {
        temporaryShowHanaPanel = false
        setAIPanelOpen(true)
    }

    /// Handles keyboard shortcut for closing the browser or current tab.
    /// If the embedded Hana or third-party AI panel has focus, closes that panel while preserving the browser page/tab and conversation.
    /// Otherwise:
    /// On .browser: closes the selected browser tab.
    /// On .queue: switches selectedTab to .browser.
    /// Elsewhere: no-op.
    func handleCloseBrowserShortcut() {
        if HanaPanelHost.shared.isHanaPanelFocused(in: browserWindow ?? NSApp.keyWindow) {
            setAIPanelOpen(false)
            return
        }
        if thirdPartyAIHost.isFocused(in: browserWindow ?? NSApp.keyWindow) {
            setAIPanelOpen(false)
            return
        }
        #if HTT_HOST
        // 추가 브라우저 창에는 호스트 도구·사이드바 이동이 없다(그 상태는 주 창의 것이다).
        if !isSatellite, HTDHostExport.shared.hostedToolID != nil {
            HTDHostExport.shared.showBrowser()
            return
        }
        #endif
        if !isSatellite, UnifiedNavigationModel.shared.destination != .browser {
            #if HTT_HOST
            HTDHostExport.shared.showBrowser()
            #else
            UnifiedNavigationModel.shared.navigateTo(
                destination: .browser,
                appModel: self,
                selectTool: { _ in },
                clearTool: {}
            )
            #endif
            return
        }
        switch selectedTab {
        case .browser:
            guard !isHandlingUserClose else { return }
            if closeWindowAfterHomeLoungeStepIfNeeded() { return }
            isHandlingUserClose = true
            defer { isHandlingUserClose = false }
            let screenBefore = currentHomeLoungeScreen
            // 라운지가 보이면 ⌘W 는 홈으로, 홈이 보이면 라운지로 옮긴다(뒤에 열린 페이지가 있어도 같다). 탭은 닫지 않는다.
            switch screenBefore {
            case .lounge:
                selectFavoritesHome()
            case .home:
                setLoungePresented(true)
            case nil:
                if isLoungePresented { closeLounge(why: .user) } else { closeTab(selectedTabID) }
            }
            // 이 ⌘W 가 홈↔라운지를 실제로 바꿨을 때만 다음 ⌘W 의 창 닫기를 예약한다(그 밖의 닫기는 예약을 지운다).
            // 화면 상태가 자리잡은 다음 턴의 실제 화면을 본다.
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.homeLoungeTracker.noteCloseCommand(before: screenBefore, after: self.currentHomeLoungeScreen)
                }
            }
        default:
            if isSatellite {
                selectedTab = .browser
                return
            }
            #if HTT_HOST
            HTDHostExport.shared.showBrowser()
            #else
            UnifiedNavigationModel.shared.navigateTo(
                destination: .browser,
                appModel: self,
                selectTool: { _ in },
                clearTool: {}
            )
            #endif
        }
    }

    /// A page of the active tab asked for a window (`target=_blank`, `window.open`): the new tab takes WebKit's own
    /// configuration for it and is shown; the opener keeps its page. Nil = nothing was opened.
    func openPopupTab(from opener: LoginBrowserModel, configuration: WKWebViewConfiguration, targetURL: URL?,
                      mode: Int?, route: BrowsingRoute, primaryStore: Bool,
                      keepOpenerSelected: Bool = false) -> LoginBrowserModel? {
        guard browser === opener,
              let index = tabs.firstIndex(where: { $0 === opener }) else { return nil }
        let tab = LoginBrowserModel()
        tab.appModel = self
        setTabOpener(childID: tab.tabID, openerID: opener.tabID)
        guard tab.adoptPopup(configuration: configuration, openerUCC: opener.contentController,
                             targetURL: targetURL, mode: mode, route: route,
                             primaryStore: primaryStore) != nil else { return nil }
        if keepOpenerSelected && webAppID == nil {
            tabs.insert(tab, at: index + 1)
            extensionLifecycle?.tabOpened(tab)
            schedulePopupBurstFocus(firstTabID: tab.tabID, openerID: opener.tabID)
        } else {
            captureTabThumbnail(for: opener, force: true)
            opener.didDeactivate()
            tabs.insert(tab, at: index + 1)
            selectedTabID = tab.tabID
            tab.activate()
            extensionLifecycle?.tabOpened(tab)
            extensionLifecycle?.tabActivated(tab, previous: opener)
        }
        return tab
    }

    // MARK: - Queue & Job Lifecycle

    func validateBeegWebURL(_ rawURL: String) -> (validated: String, url: URL)? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validated = BrowserPreferences.validateWebURL(trimmed),
              let url = URL(string: validated),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.user == nil, comps.password == nil,
              let scheme = comps.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              (comps.port == nil || (scheme == "http" ? comps.port == 80 : comps.port == 443)),
              let host = comps.host?.lowercased(), (host == "beeg.com" || host == "www.beeg.com"),
              comps.percentEncodedPath.range(of: "^/(?:video/)?-?[0-9]+/?$", options: .regularExpression) != nil else {
            return nil
        }
        return (validated, url)
    }

    func validateAv19cKoreaDetailURL(_ rawURL: String) -> (validated: String, url: URL)? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validated = BrowserPreferences.validateWebURL(trimmed),
              let url = URL(string: validated),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.user == nil, comps.password == nil,
              let scheme = comps.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              (comps.port == nil || (scheme == "http" ? comps.port == 80 : comps.port == 443)),
              let host = comps.host?.lowercased(), (host == "av19c.com" || host == "www.av19c.com"),
              comps.percentEncodedPath.range(of: "^/korea/[0-9]+/?$", options: .regularExpression) != nil else {
            return nil
        }
        return (validated, url)
    }

    func validateFC2ContentURL(_ rawURL: String) -> (validated: String, url: URL)? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let validated = BrowserPreferences.validateWebURL(trimmed),
              let url = URL(string: validated),
              LinkMediaResolver.fc2ContentID(from: url) != nil else {
            return nil
        }
        return (validated, url)
    }

    private func validateBrowserMediaCandidateURL(_ rawURL: String) -> (validated: String, url: URL)? {
        validateBeegWebURL(rawURL)
    }

    private func routeBeegURLToBrowser(_ rawURL: String) -> (matched: Bool, handled: Bool) {
        guard let (validated, url) = validateBrowserMediaCandidateURL(rawURL) else {
            return (false, false)
        }

        let handled: Bool
        if let existingTab = tabs.first(where: { $0.currentURL == url }) {
            selectTab(existingTab.tabID)
            handled = true
        } else {
            handled = openExternalURLs([validated]).opened > 0
        }

        if handled {
            selectedTab = .browser
            isMediaCandidatePresented = true
            return (true, true)
        } else {
            showAlert("탭 한도에 도달하여 브라우저에서 주소를 열 수 없습니다.")
            return (true, false)
        }
    }

    func nextBatchMediaTarget(for model: LoginBrowserModel) -> (id: UUID, url: URL)? {
        let existingMap = Dictionary(uniqueKeysWithValues: tabs.map { ($0.tabID, $0) })

        func matches(_ entry: (id: UUID, url: URL), tab: LoginBrowserModel) -> Bool {
            if let current = tab.currentURL {
                return current == entry.url
            }
            return tab.address == entry.url.absoluteString
        }

        guard batchMediaTabs.contains(where: { $0.id == model.tabID && matches($0, tab: model) }),
              let currentIndex = batchMediaTabs.firstIndex(where: { $0.id == model.tabID }) else {
            return nil
        }

        let nextIndex = batchMediaTabs.index(after: currentIndex)
        for i in nextIndex..<batchMediaTabs.endIndex {
            let entry = batchMediaTabs[i]
            if let tab = existingMap[entry.id], matches(entry, tab: tab) {
                return entry
            }
        }
        return nil
    }

    func advanceNextBatchMediaTab(for model: LoginBrowserModel) {
        guard let target = nextBatchMediaTarget(for: model) else { return }
        selectTab(target.id)
        selectedTab = .browser
        isMediaCandidatePresented = true
    }

    /// Ingests dropped or batch URLs immediately: validates scheme/host/credentials,
    /// enqueues as analysis-only jobs, keeps the current tab, and starts queue processing.
    @discardableResult
    public func addJobs(from urlStrings: [String], bypassBrowserRouting: Bool = false) -> Int {
        if let primary = primaryModel {
            if !bypassBrowserRouting, urlStrings.count == 1, let single = urlStrings.first {
                let route = routeBeegURLToBrowser(single)
                if route.matched { return route.handled ? 1 : 0 }
            }
            return primary.addJobs(from: urlStrings, bypassBrowserRouting: true)
        }
        if !bypassBrowserRouting, urlStrings.count == 1, let single = urlStrings.first {
            let route = routeBeegURLToBrowser(single)
            if route.matched {
                return route.handled ? 1 : 0
            }
        }

        var beegURLs: [(validated: String, url: URL)] = []
        var nonBeegStrings: [String] = []
        var seenBeegURLs = Set<URL>()

        for raw in urlStrings {
            if !bypassBrowserRouting, let parsed = validateBrowserMediaCandidateURL(raw) {
                if !seenBeegURLs.contains(parsed.url) {
                    seenBeegURLs.insert(parsed.url)
                    beegURLs.append(parsed)
                }
            } else {
                nonBeegStrings.append(raw)
            }
        }

        var handledBeegCount = 0
        if !beegURLs.isEmpty {
            let originalSelectedTabID = selectedTabID
            let wasCandidatePresented = (selectedTab == .browser && isMediaCandidatePresented)

            var newBatchEntries: [(id: UUID, url: URL)] = []
            var hitCap = false

            for item in beegURLs {
                if let existing = tabs.first(where: {
                    $0.currentURL == item.url || ($0.currentURL == nil && $0.address == item.validated)
                }) {
                    newBatchEntries.append((id: existing.tabID, url: item.url))
                    handledBeegCount += 1
                } else if tabs.count < Self.maxTabs {
                    if let tab = newTab(explicitURL: true) {
                        tab.open(item.validated)
                        newBatchEntries.append((id: tab.tabID, url: item.url))
                        handledBeegCount += 1
                    }
                } else {
                    hitCap = true
                }
            }

            for entry in newBatchEntries {
                if let existingIndex = batchMediaTabs.firstIndex(where: { $0.id == entry.id }) {
                    batchMediaTabs[existingIndex] = entry
                } else {
                    batchMediaTabs.append(entry)
                }
            }

            let validTabIDs = Set(tabs.map { $0.tabID })
            batchMediaTabs.removeAll { !validTabIDs.contains($0.id) }

            if hitCap {
                showAlert("탭 한도에 도달하여 브라우저에서 주소를 열 수 없습니다.")
            }

            if wasCandidatePresented, tabs.contains(where: { $0.tabID == originalSelectedTabID }) {
                selectTab(originalSelectedTabID)
                selectedTab = .browser
                isMediaCandidatePresented = true
            } else if let firstEntry = newBatchEntries.first {
                selectTab(firstEntry.id)
                selectedTab = .browser
                isMediaCandidatePresented = true
            }
        }

        var addedJobs: [JobRecord] = []
        for raw in nonBeegStrings {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 4096 else { continue }
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  !url.isFileURL,
                  let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil else { continue }
            if let comps = URLComponents(string: trimmed), (comps.user != nil || comps.password != nil) {
                continue
            }
            var newJob = JobRecord(sourceURL: trimmed, destinationFolder: destinationFolder, title: "주소 분석 중: \(host)")
            newJob.autoConfirm = true
            if let safe = validateSafeRetryPageURL(canonicalYouTubeWatchURL(from: trimmed) ?? trimmed, fromBrowser: false, hasPageProvenance: false) {
                newJob.retryPageURL = safe
            }
            if useLoginSessionForInput && session.isAlive {
                if let site = siteDomain(forHost: host) {
                    newJob.useLoginSession = true
                    newJob.loginSite = site
                }
            }
            addedJobs.append(newJob)
        }
        guard !addedJobs.isEmpty else { return handledBeegCount }
        jobs.append(contentsOf: addedJobs)
        selectedJobId = addedJobs.first?.id
        for j in addedJobs {
            jobStoreIsAlternate[j.id] = false
        }
        persistJobs()
        processQueue()
        return addedJobs.count + handledBeegCount
    }

    public func addJobFromInput() {
        let trimmed = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let route = routeBeegURLToBrowser(trimmed)
        if route.matched {
            if route.handled {
                urlInput = ""
            }
            return
        }

        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else {
            showAlert("유효한 HTTP 또는 HTTPS 주소를 입력해 주세요.")
            return
        }

        var newJob = JobRecord(sourceURL: trimmed, destinationFolder: destinationFolder, title: "주소 분석 중: \(host)")
        newJob.autoConfirm = true
        if let safe = validateSafeRetryPageURL(canonicalYouTubeWatchURL(from: trimmed) ?? trimmed, fromBrowser: false, hasPageProvenance: false) {
            newJob.retryPageURL = safe
        }
        if useLoginSessionForInput && session.isAlive {
            guard let site = siteDomain(forHost: host) else {
                showAlert("이 주소에는 로그인 세션을 연결할 수 없습니다 (사이트 이름을 확인할 수 없는 주소).")
                return
            }
            newJob.useLoginSession = true
            newJob.loginSite = site
        }
        jobs.append(newJob)
        selectedJobId = newJob.id
        jobStoreIsAlternate[newJob.id] = false
        urlInput = ""
        persistJobs()
        processQueue()
    }

    /// A finished (file still present) or unfinished download of exactly this address, video only.
    func existingMediaJob(_ url: URL) -> JobRecord? {
        serviceOwner.jobs.last { $0.sourceURL == url.absoluteString && !$0.requestedAudioOnly && Self.blocksDuplicate($0) }
    }

    func duplicateMediaJob(_ url: URL, audioOnly: Bool, maxHeight: Int?) -> JobRecord? {
        serviceOwner.jobs.last {
            $0.sourceURL == url.absoluteString && $0.requestedAudioOnly == audioOnly && $0.requestedMaxHeight == maxHeight
                && Self.blocksDuplicate($0)
        }
    }

    private static func blocksDuplicate(_ job: JobRecord) -> Bool {
        if job.state == .completed || job.state == .completedWithSubtitleFailure {
            guard let path = job.publishedMediaPath else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
        return !job.state.isTerminal
    }

    enum PageAddressSendResult: Equatable {
        case added(host: String), alreadyQueued, openedInBrowser, failed

        var message: String {
            switch self {
            case .added(let host): return "\(host) 주소를 다운로더에 등록했습니다."
            case .alreadyQueued: return "이미 다운로드 목록에 있는 주소입니다."
            case .openedInBrowser: return "이 사이트는 브라우저의 영상 목록에서 골라 받습니다."
            case .failed: return "이 주소는 등록하지 못했습니다."
            }
        }
    }

    /// Hands the open page's address to the downloader exactly as if it were typed there and registered. Whatever the
    /// user was typing in the downloader's field is kept.
    func sendPageAddressToDownloader(_ url: URL) -> PageAddressSendResult {
        let owner = serviceOwner
        let address = url.absoluteString
        guard address.count <= 4096, let host = url.host else { return .failed }
        if owner.jobs.contains(where: { $0.sourceURL == address && Self.blocksDuplicate($0) }) { return .alreadyQueued }
        let typed = owner.urlInput
        let before = Set(owner.jobs.map(\.id))
        owner.urlInput = address
        owner.addJobFromInput()
        // The normal path empties the field when it accepted the address.
        let accepted = owner.urlInput.isEmpty
        owner.urlInput = typed
        if owner.jobs.contains(where: { !before.contains($0.id) }) {
            setDropFeedback(PageAddressSendResult.added(host: host).message)
            return .added(host: host)
        }
        return accepted ? .openedInBrowser : .failed
    }

    /// "이 페이지를 다운로드에 사용" from the login window: the job is bound to that page's site and session.
    func addJobFromLoginPage(_ url: URL, route sourceRoute: BrowsingRoute? = nil) {
        if let primary = primaryModel { primary.addJobFromLoginPage(url, route: sourceRoute); return }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, let site = siteDomain(forHost: host) else {
            showAlert("이 페이지 주소는 다운로드에 사용할 수 없습니다.")
            return
        }
        var newJob = JobRecord(sourceURL: url.absoluteString, destinationFolder: destinationFolder, title: "주소 분석 중: \(host)")
        newJob.useLoginSession = true
        newJob.loginSite = site
        newJob.sourceRoute = sourceRoute?.rawValue
        newJob.originStoreIsAlternate = sourceRoute.map { !isPrimaryRoute($0) } ?? false
        newJob.autoConfirm = true
        // Hostname of the browser's native current page (diagnostics only; fromBrowser meaning is unchanged).
        newJob.pageHost = DiagSanitize.host(url.host)
        if let safe = validateSafeRetryPageURL(canonicalYouTubeWatchURL(from: url.absoluteString) ?? url.absoluteString, fromBrowser: false, hasPageProvenance: true) {
            newJob.retryPageURL = safe
            newJob.browserPageReference = safe
        }
        jobs.append(newJob)
        selectedJobId = newJob.id
        jobStoreIsAlternate[newJob.id] = sourceRoute.map { !isPrimaryRoute($0) } ?? false
        if let route = sourceRoute {
            jobTransportRoutes[newJob.id] = route
        }
        persistJobs()
        processQueue()
    }

    /// "MP4로 저장" on a video candidate of the in-app browser. The job goes through the normal extraction → quality →
    /// verified MP4 flow. Context kept in memory only: the page's Referer (browser default policy) and, when the
    /// browser session is open, cookies of the media address's own site (never the whole session, never a global
    /// Cookie header). Returns the new job id.
    func addJobFromBrowserMedia(_ media: URL, pageURL: URL, refererURL: URL? = nil, title: String,
                                route sourceRoute: BrowsingRoute? = nil,
                                maxHeight: Int? = nil, audioOnly: Bool = false, sizeHint: Int64? = nil) -> String? {
        if let primary = primaryModel {
            return primary.addJobFromBrowserMedia(media, pageURL: pageURL, refererURL: refererURL, title: title, route: sourceRoute,
                                                  maxHeight: maxHeight, audioOnly: audioOnly, sizeHint: sizeHint)
        }
        guard let scheme = media.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = media.host, !host.isEmpty else {
            showAlert("이 영상 주소는 받을 수 없습니다 (http/https 주소만 가능합니다).")
            return nil
        }
        if scheme == "http" && connection.enabled {
            showAlert("연결 도움을 켠 동안에는 암호화되지 않은 http:// 영상 주소를 받을 수 없습니다. 연결 도움을 끄고 다시 골라 주세요.")
            return nil
        }
        let shownTitle = title.isEmpty ? "브라우저에서 고른 영상: \(host)" : title
        var newJob = JobRecord(sourceURL: media.absoluteString, destinationFolder: destinationFolder, title: shownTitle)
        newJob.fromBrowser = true
        newJob.sourceRoute = sourceRoute?.rawValue
        newJob.originStoreIsAlternate = sourceRoute.map { !isPrimaryRoute($0) } ?? false
        newJob.autoConfirm = true
        newJob.requestedMaxHeight = maxHeight.flatMap { (144...8640).contains($0) ? $0 : nil }
        newJob.requestedAudioOnly = audioOnly
        newJob.pageReferer = MediaDiscovery.referer(page: refererURL ?? pageURL, media: media)
        // Hostnames of the browser's native top page / chosen frame (not page-script values), for diagnostics only.
        newJob.pageHost = DiagSanitize.host(pageURL.host)
        newJob.frameHost = DiagSanitize.host(refererURL?.host)
        if session.isAlive {
            if let site = siteDomain(forHost: host) {
                newJob.useLoginSession = true
                newJob.loginSite = site
            } else {
                newJob.stateMessage = "이 영상 주소(사이트 이름이 없는 주소)에는 로그인 정보를 붙일 수 없어 로그인 없이 받습니다."
            }
        }
        // Only this candidate's own validated page first, then its own frame referer; never the global active tab.
        if let safe = validateSafeRetryPageURL(pageURL.absoluteString, fromBrowser: false, hasPageProvenance: true) {
            newJob.browserPageReference = safe
        } else if let referer = newJob.pageReferer,
                  let safe = validateSafeRetryPageURL(referer, fromBrowser: false, hasPageProvenance: true) {
            newJob.browserPageReference = safe
        }
        jobs.append(newJob)
        selectedJobId = newJob.id
        jobStoreIsAlternate[newJob.id] = sourceRoute.map { !isPrimaryRoute($0) } ?? false
        if let route = sourceRoute {
            jobTransportRoutes[newJob.id] = route
        }
        if !audioOnly { beginKindRoute(jobId: newJob.id, sizeHint: sizeHint) }
        persistJobs()
        processQueue()
        return newJob.id
    }

    // MARK: Delivery kinds: the receiving way is chosen from what the video is (see MediaDeliveryKind)

    /// Jobs that started on their kind's own way (memory only) and what that way already tried.
    private var kindRouteJobs: Set<String> = []
    private var kindRouteTried: [String: [TechniqueExecutorID]] = [:]

    /// A browser candidate of a kind with its own way (a very large file, a DASH manifest) starts on that way directly,
    /// before the general procedure; every other kind keeps the general procedure unchanged. Nothing changes for jobs the
    /// executors may not take (login sessions, protected targets, live, audio-only ...): `executorAllowed` decides.
    private func beginKindRoute(jobId: String, sizeHint: Int64?) {
        guard let index = jobs.firstIndex(where: { $0.id == jobId }), let url = URL(string: jobs[index].sourceURL),
              executorAllowed(jobs[index]) else { return }
        let kind = MediaDeliveryKind.classify(url: url, size: sizeHint)
        let available = TechniqueExecutorChain.availableExecutors()
        let order = kind.firstExecutors.filter { available.contains($0) }
        guard !order.isEmpty else { return }
        var chain = ExecutorChainState(order: order)
        guard chain.advance() != nil else { return }
        executorChains[jobId] = chain
        kindRouteJobs.insert(jobId)
        jobs[index].pendingDownload = true
        jobs[index].stateMessage = kind.routeNote
        noteJob(.change, index: index, stage: .download) { $0.toMethod = chain.current.map { DiagMethod($0) }; $0.reason = .kindRoute }
        StrategyTrace.emit(.kindRouteStart)
    }

    /// The kind's own way could not take the video (a plain "cannot / not now"): hand the job to the general procedure,
    /// which then runs exactly as it would have without a kind way. Returns false when this job was not on a kind way.
    private func fallBackToGeneralProcedure(index: Int, tried: [TechniqueExecutorID]) -> Bool {
        let jobId = jobs[index].id
        guard kindRouteJobs.remove(jobId) != nil else { return false }
        kindRouteTried[jobId] = tried
        executorChains[jobId] = nil
        StrategyTrace.emit(.kindRouteFallback)
        noteJob(.change, index: index, stage: .download) {
            $0.method = tried.last.map { DiagMethod($0) }; $0.reason = .kindRouteFailed; $0["next"] = jobs[index].generation + 1
        }
        removeWorkDirectory(for: jobs[index])
        jobs[index].generation += 1
        jobs[index].workDirectory = nil
        jobs[index].manifest = nil
        jobs[index].state = .queued
        jobs[index].pendingDownload = false
        jobs[index].autoConfirm = true
        jobs[index].progressPercent = 0
        jobs[index].downloadedBytes = 0
        jobs[index].totalBytes = 0
        jobs[index].speed = 0
        jobs[index].eta = 0
        jobs[index].stateMessage = "이 종류에 맞는 받기 방식으로는 받지 못해 기본 방식으로 이어서 받습니다."
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
        return true
    }

    public func processQueue() {
        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        defer { isProcessingQueue = false }

        // A speed measurement holds the queue: jobs wait (they are not lost) and start once it ended.
        // Wait for the helper instead of starting on a half-configured path (status change re-enters here).
        let flixmate = FlixmatePipelineEngine.shared
        guard flixmate.mayRun(speedRunActive: speedRun != nil, blocked: queueBlockedReason != nil,
                              helperStarting: connection.enabled && connection.isStarting) else { return }

        var seenInCycle = Set<String>()
        while flixmate.hasFreeSlot(activeCount: activeRuns.count, limit: maxConcurrentJobs) {
            // Automatic retries start only after the helper confirmed the extra hosts (finishAutoRecovery re-enters).
            guard let job = flixmate.nextJob(in: jobs, recoveryWaiting: Set(autoRecoveryWaiting.keys),
                                             running: Set(activeRuns.keys), seenInCycle: seenInCycle) else { break }
            seenInCycle.insert(job.id)

            switch flixmate.action(for: job) {
            case .publish:
                beginPublish(jobId: job.id)
            case .interruptRedacted:
                if let i = jobs.firstIndex(where: { $0.id == job.id }) { noteJob(.abort, index: i, stage: .extract) { $0.reason = .addressRedacted } }
                updateJob(job.id) {
                    $0.state = .interrupted
                    $0.pendingDownload = false
                    $0.stateMessage = "보안을 위해 주소의 일부가 저장되지 않아 자동으로 다시 시작할 수 없습니다. 주소를 다시 입력해 주세요."
                }
                persistJobs()
            case .download:
                startDownload(job: job)
            case .extract:
                startExtracting(job: job)
            }
        }
    }

    /// Runs a synchronous bulk queue change (e.g. clearing many jobs) without starting queued work in between:
    /// processQueue is held off during `body` and pumped exactly once afterwards. A nested batch only restores the
    /// held state and does not pump.
    @MainActor
    public func performQueueBatch(_ body: () -> Void) {
        let prior = isProcessingQueue
        isProcessingQueue = true
        defer {
            isProcessingQueue = prior
            if !prior { processQueue() }
        }
        body()
    }

    // MARK: Extraction

    private var isStableRuntimeAvailable: Bool {
        EngineBridge.shared.stableRuntimeResolution().mode == .bundled
    }

    private func resolvedBeegOrAv19cPageURL(for job: JobRecord) -> URL? {
        validateBeegWebURL(job.sourceURL)?.url
            ?? validateAv19cKoreaDetailURL(job.sourceURL)?.url
            ?? (!job.fromBrowser ? (job.browserPageReference.flatMap { validateBeegWebURL($0)?.url ?? validateAv19cKoreaDetailURL($0)?.url }
                ?? job.retryPageURL.flatMap { validateBeegWebURL($0)?.url ?? validateAv19cKoreaDetailURL($0)?.url }) : nil)
    }

    /// The av19c / FC2 content page of a job (also from the remembered page once the address became a media address).
    private func resolvedPrimaryVideoPageURL(for job: JobRecord) -> URL? {
        func page(_ raw: String?) -> URL? {
            guard let raw = raw else { return nil }
            return validateAv19cKoreaDetailURL(raw)?.url ?? validateFC2ContentURL(raw)?.url
        }
        return page(job.sourceURL)
            ?? (!job.fromBrowser ? (page(job.browserPageReference) ?? page(job.retryPageURL)) : nil)
    }

    private func analysisCapabilities(for job: JobRecord) -> AnalysisCapabilities {
        AnalysisCapabilities(dedicatedBrowser: resolvedBeegOrAv19cPageURL(for: job) != nil,
                             primaryVideo: resolvedPrimaryVideoPageURL(for: job) != nil)
    }

    /// FC2 content jobs keep the FC2 freeze+silence verification and the stable-transfer ban even after the address
    /// was resolved from the page (the extractor then reports a generic HLS address).
    func isFC2Job(_ job: JobRecord) -> Bool {
        if (job.extractor ?? "").lowercased() == "fc2" { return true }
        if (job.pageHost ?? "").lowercased() == "video.fc2.com" { return true }
        for raw in [job.sourceURL, job.browserPageReference, job.retryPageURL] {
            if let raw = raw, validateFC2ContentURL(raw) != nil { return true }
        }
        return false
    }

    /// The av19c Korea detail jobs: their embed chain (detail page → player iframe → signed playlist) is
    /// only followed with the connection-assist proxy, so every attempt of such a job uses that route.
    private func isAv19cKoreaJob(_ job: JobRecord) -> Bool {
        for raw in [job.sourceURL, job.browserPageReference, job.retryPageURL] {
            if let raw = raw, validateAv19cKoreaDetailURL(raw) != nil { return true }
        }
        return false
    }

    private func initialPageHostOrURL(for job: JobRecord) -> String {
        job.pageHost ?? job.browserPageReference ?? job.retryPageURL ?? job.sourceURL
    }

    private func isAutoSwitchAllowed(run: ActiveRun, result: EngineTaskResult) -> Bool {
        guard run.terminal == "error",
              !result.cancelled, !run.userStopped,
              result.groupClean, result.pipesDrained else {
            return false
        }
        let diag = run.terminalPayload["diag"] as? [String: Any]
        return DownloadStrategyRegistry.isAutoSwitchAllowed(
            errorCode: run.terminalPayload["code"] as? String,
            category: diag?["category"] as? String,
            message: run.terminalPayload["message"] as? String,
            detail: run.terminalPayload["detail"] as? String,
            httpStatus: (diag?["httpStatus"] as? NSNumber)?.intValue
        )
    }

    /// First path for a plain public single video: a direct .mp4 / .m3u8 address that was just entered (auto-confirm),
    /// no login session, referer, browser choice, quality choice, connection assist or special page. Everything else
    /// (and any job whose integrated attempt already happened) uses the separated analysis -> transfer procedure.
    private func isIntegratedEligible(_ job: JobRecord) -> Bool {
        guard job.autoConfirm, job.runMode == .full, !integratedAttempted.contains(job.id),
              !job.fromBrowser, !job.useLoginSession, !job.urlWasRedacted, !job.isLive, !job.pendingDownload,
              job.pageReferer == nil, job.browserPageReference == nil,
              job.requestedMaxHeight == nil, !job.requestedAudioOnly,
              dependencyPlans[job.id] == nil,
              resolvedBeegOrAv19cPageURL(for: job) == nil, resolvedPrimaryVideoPageURL(for: job) == nil,
              !isFC2Job(job), !isFileDownload(job),
              !usesAssist(job),
              let url = URL(string: job.sourceURL), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              ["mp4", "m3u8"].contains(url.pathExtension.lowercased()) else { return false }
        return true
    }

    private func startExtracting(job: JobRecord) {
        guard activeRuns[job.id] == nil else { return }
        dependencyPlans[job.id] = nil
        if isIntegratedEligible(job) {
            StrategyTrace.emit(.integratedApply)
            integratedAttempted.insert(job.id)
            startDownload(job: job, integrated: true)
            return
        }
        StrategyTrace.emit(.integratedSkip)
        let resolvedPageURL = resolvedBeegOrAv19cPageURL(for: job)
        let primaryPageURL = resolvedPrimaryVideoPageURL(for: job)
        let supportsBrowserDiscovery = (resolvedPageURL != nil)
        let supportsPrimaryVideo = (primaryPageURL != nil)
        let stableAvailable = isStableRuntimeAvailable
        let hostKey = initialPageHostOrURL(for: job)
        var strategyState = jobStrategies[job.id] ?? JobStrategyState(
            initialAnalysis: DownloadStrategyRegistry.shared.preferredAnalysisStrategy(
                for: hostKey, usesUserDefaults: config.usesUserDefaults,
                supportsBrowserDiscovery: supportsBrowserDiscovery, stableAvailable: stableAvailable,
                supportsPrimaryVideo: supportsPrimaryVideo),
            initialTransfer: DownloadStrategyRegistry.shared.preferredTransferStrategy(
                for: hostKey, usesUserDefaults: config.usesUserDefaults,
                stableAvailable: stableAvailable))
        if strategyState.triedAnalysis.isEmpty {
            let pref = DownloadStrategyRegistry.shared.preferredAnalysisStrategy(
                for: hostKey, usesUserDefaults: config.usesUserDefaults,
                supportsBrowserDiscovery: supportsBrowserDiscovery, stableAvailable: stableAvailable,
                supportsPrimaryVideo: supportsPrimaryVideo)
            strategyState.currentAnalysis = pref
            strategyState.triedAnalysis = [pref]
        }
        jobStrategies[job.id] = strategyState
        var analysisStrategy = strategyState.currentAnalysis
        // A remembered/stale strategy that cannot run for this job (no matching page) falls back to the generic one.
        if (analysisStrategy == .browserDiscovery && resolvedPageURL == nil)
            || (analysisStrategy == .browserPrimaryVideo && primaryPageURL == nil) {
            analysisStrategy = .ytdlpDefault
        }

        // Sequential technique stages, observable only with HTD_STRATEGY_TRACE=1 (fixed identifiers).
        if AddoncropYouTubeEngine.shared.normalizedAddress(URL(string: job.sourceURL) ?? URL(fileURLWithPath: "/")) != nil {
            StrategyTrace.emit(.addoncropApply)
        } else {
            StrategyTrace.emit(.addoncropSkip)
        }
        let extractionPath = DownieExtractionEngine.shared.path(for: analysisStrategy)
        if let extractionPath = extractionPath { DownieExtractionEngine.shared.traceApply(extractionPath) }
        switch analysisStrategy {
        case .ytdlpDefault, .ytdlpStable: break
        case .browserDiscovery: StrategyTrace.emit(.maxDedicatedApply)
        case .browserPrimaryVideo: StrategyTrace.emit(.maxPrimaryApply)
        }
        if analysisStrategy != .browserDiscovery && !supportsBrowserDiscovery { StrategyTrace.emit(.maxDedicatedSkip) }
        if analysisStrategy != .browserPrimaryVideo && !supportsPrimaryVideo { StrategyTrace.emit(.maxPrimarySkip) }

        updateJob(job.id) {
            $0.state = .extracting
            $0.stateMessage = "영상 정보 및 화질 목록을 확인하는 중입니다..."
            $0.updatedAt = Date()
        }
        let run = ActiveRun(jobId: job.id, generation: job.generation, kind: .extract)
        run.diag.method = DiagMethod(analysisStrategy)
        activeRuns[job.id] = run
        persistJobs()

        // The av19c Korea detail pages need the connection-assist route: the engine only follows their
        // embed chain through the proxy. A direct choice the user made explicitly still wins.
        if isAv19cKoreaJob(job), directChosenJobs[job.id] == nil {
            assistPinnedJobs.insert(job.id)
        }

        let analysisRoute = jobTransportRoutes[job.id]
            ?? job.sourceRoute.flatMap(BrowsingRoute.init(rawValue:))
            ?? (resolvedPageURL ?? primaryPageURL).map { self.route(forHost: $0.host) }
            ?? defaultRoute
        if usesAssist(job) || (analysisRoute == .assist && directChosenJobs[job.id] == nil) {
            startAssistAnalysis(job: job, run: run, preferred: analysisStrategy,
                                dedicatedPage: resolvedPageURL, primaryPage: primaryPageURL)
            return
        }

        var browserPage: (url: URL, mode: LinkMediaResolver.Mode)?
        if analysisStrategy == .browserDiscovery, let url = resolvedPageURL {
            browserPage = (url: url, mode: LinkMediaResolver.Mode.dedicated)
        } else if analysisStrategy == .browserPrimaryVideo, let url = primaryPageURL {
            browserPage = (url: url, mode: LinkMediaResolver.Mode.primaryPlaying)
        }
        if let browserPage = browserPage {
            let pageURL = browserPage.url
            let route = jobTransportRoutes[job.id]
                ?? (job.sourceRoute.flatMap(BrowsingRoute.init(rawValue:))
                    ?? self.route(forHost: pageURL.host))

            let startResolver: () -> Void = { [weak self] in
                guard let self = self, self.activeRuns[job.id] === run else { return }
                if run.userStopped {
                    self.activeRuns.removeValue(forKey: job.id)
                    self.persistJobs()
                    self.processQueue()
                    return
                }
                let helper = self.connectionManager(for: route)
                if route == .assist {
                    self.assistPinnedJobs.insert(job.id)
                    guard let helper = helper, helper.isReady, helper.webProxyConfiguration() != nil else {
                        self.abortRun(run, message: "연결 도움이 준비되지 않아 시작할 수 없습니다.", reason: .helperNotReady)
                        return
                    }
                }
                let proxy = helper?.webProxyConfiguration()
                let expectedGeneration: Int? = proxy == nil ? nil : helper?.generation
                let store: WKWebsiteDataStore
                if self.isPrimaryRoute(route) {
                    if self.session.dataStore != nil && self.session.proxyGeneration != expectedGeneration {
                        self.abortRun(run, message: "브라우저 세션 저장소 상태가 현재 연결 경로와 맞지 않아 시작할 수 없습니다.", reason: .sessionMismatch)
                        return
                    }
                    store = self.session.ensureStore(proxy: proxy, generation: expectedGeneration)
                } else {
                    if self.session.alternateStore != nil && self.session.alternateProxyGeneration != expectedGeneration {
                        self.abortRun(run, message: "브라우저 세션 저장소 상태가 현재 연결 경로와 맞지 않아 시작할 수 없습니다.", reason: .sessionMismatch)
                        return
                    }
                    store = self.session.ensureAlternateStore(proxy: proxy, generation: expectedGeneration)
                }
                let resolver = LinkMediaResolver(pageURL: pageURL, mode: browserPage.mode)
                run.onCancel = { resolver.cancel() }
                self.noteAttempt(run, route: route == .assist ? .assist : .direct)
                resolver.start(dataStore: store) { [weak self] result in
                    guard let self = self, self.activeRuns[job.id] === run else { return }
                    run.onCancel = nil
                    if run.userStopped {
                        self.activeRuns.removeValue(forKey: job.id)
                        self.persistJobs()
                        self.processQueue()
                        return
                    }
                    switch result {
                    case .failure(let error):
                        self.noteResolverFailure(run, error: error)
                        let isKnownRetryableResolverError: Bool
                        if let resolverError = error as? LinkMediaResolver.ResolverError {
                            switch resolverError {
                            case .timedOut, .noMediaFound:
                                isKnownRetryableResolverError = true
                            case .scriptUnavailable, .cancelled, .navigationFailed, .pageChanged:
                                isKnownRetryableResolverError = false
                            }
                        } else {
                            isKnownRetryableResolverError = false
                        }
                        let isResolverCancel: Bool
                        if case .cancelled? = error as? LinkMediaResolver.ResolverError { isResolverCancel = true }
                        else { isResolverCancel = false }
                        if isKnownRetryableResolverError || (route == .assist && !isResolverCancel),
                           !DownloadStrategyRegistry.hasBlockedFailureSignals(
                               errorCode: nil, message: error.localizedDescription, detail: nil, httpStatus: nil),
                           var state = self.jobStrategies[job.id],
                           let index = self.jobs.firstIndex(where: { $0.id == job.id && $0.generation == run.generation }),
                           let next = DownloadStrategyRegistry.shared.nextAnalysisStrategy(
                               after: state.triedAnalysis,
                               supportsBrowserDiscovery: supportsBrowserDiscovery,
                               stableAvailable: self.isStableRuntimeAvailable,
                               supportsPrimaryVideo: supportsPrimaryVideo) {
                            StrategyTrace.emit(.switchAnalysis)
                            self.activeRuns.removeValue(forKey: job.id)
                            state.triedAnalysis.append(next)
                            state.currentAnalysis = next
                            self.jobStrategies[job.id] = state
                            self.noteChange(index: index, run: run, to: DiagMethod(next), reason: .analysisFailed)
                            self.jobs[index].generation += 1
                            self.jobs[index].state = .queued
                            self.jobs[index].pendingDownload = false
                            self.jobs[index].stateMessage = "분석 방식 전환 중: \(next.displayName)..."
                            self.jobs[index].updatedAt = Date()
                            self.persistJobs()
                            self.processQueue()
                            return
                        }
                        if !isKnownRetryableResolverError || DownloadStrategyRegistry.hasBlockedFailureSignals(
                            errorCode: nil, message: error.localizedDescription, detail: nil, httpStatus: nil) {
                            StrategyTrace.emit(.stopBlocked)
                        }
                        self.jobStrategies[job.id] = nil
                        if route == .assist, !isResolverCancel { self.assistExhausted[job.id] = run.generation }
                        self.abortRun(run, message: error.localizedDescription, reason: .resolverFailed)
                    case .success(let resolved):
                        self.noteFound(run, url: resolved.mediaURL)
                        guard let index = self.jobs.firstIndex(where: { $0.id == job.id && $0.generation == run.generation }) else {
                            self.activeRuns.removeValue(forKey: job.id)
                            self.persistJobs()
                            self.processQueue()
                            return
                        }
                        if self.jobs[index].useLoginSession {
                            guard let originalSite = self.jobs[index].loginSite,
                                  let mediaHost = resolved.mediaURL.host,
                                  let mediaSite = siteDomain(forHost: mediaHost) else {
                                self.abortRun(run, message: "이 영상 주소에는 로그인 사이트를 확인할 수 없어 시작하지 않았습니다.", reason: .loginSiteUnknown)
                                return
                            }
                            let pageSite = resolved.pageURL.host.flatMap { siteDomain(forHost: $0) }
                            if originalSite == pageSite,
                               mediaSite != originalSite,
                               resolved.mediaURL.scheme?.lowercased() == "https" {
                                self.jobs[index].useLoginSession = false
                                self.jobs[index].loginSite = nil
                                self.jobs[index].stateMessage = "외부 미디어 주소는 페이지 로그인 정보 없이 받습니다."
                            }
                        }
                        self.jobs[index].sourceURL = resolved.mediaURL.absoluteString
                        self.jobs[index].fromBrowser = true
                        if self.directChosenJobs[job.id] == nil {   // a one-time direct choice is never saved
                            self.jobs[index].sourceRoute = route.rawValue
                            self.jobs[index].originStoreIsAlternate = !self.isPrimaryRoute(route)
                            self.jobStoreIsAlternate[job.id] = !self.isPrimaryRoute(route)
                        }
                        self.jobTransportRoutes[job.id] = route
                        self.jobs[index].pageReferer = MediaDiscovery.referer(page: resolved.refererURL ?? resolved.pageURL, media: resolved.mediaURL)
                        self.jobs[index].pageHost = DiagSanitize.host(resolved.pageURL.host)
                        self.jobs[index].frameHost = DiagSanitize.host(resolved.refererURL?.host)
                        if self.jobs[index].browserPageReference == nil,
                           let safe = validateSafeRetryPageURL(resolved.pageURL.absoluteString, fromBrowser: false, hasPageProvenance: true) {
                            self.jobs[index].browserPageReference = safe
                        }
                        if !resolved.title.isEmpty {
                            self.jobs[index].title = resolved.title
                        }
                        let updatedJob = self.jobs[index]
                        self.persistJobs()
                        self.prepareContext(for: updatedJob, run: run) { [weak self] context in
                            guard let self = self, self.activeRuns[job.id] === run else { return }
                            run.handle = EngineBridge.shared.extractInfo(
                                jobId: job.id, generation: job.generation, url: updatedJob.sourceURL, context: context,
                                onEvent: { [weak self] event, payload in
                                    MainActor.assumeIsolated { self?.handleEngineEvent(run: run, event: event, payload: payload) }
                                },
                                onExit: { [weak self] result in
                                    MainActor.assumeIsolated { self?.handleExit(run: run, result: result) }
                                })
                        }
                    }
                }
            }

            if route == .assist {
                let helper = prepareAssistRoute()
                if !helper.isReady {
                    if helper.isFailed {
                        abortRun(run, message: "HTTPS 연결 도움을 시작하지 못했습니다. 위의 연결 도움 상태를 확인해 주세요.", reason: .helperFailed)
                        return
                    }
                    Task { @MainActor [weak self] in
                        guard let self = self, self.activeRuns[job.id] === run else { return }
                        var waited = 0
                        while !helper.isReady && !helper.isFailed && waited < 160 {
                            if run.userStopped || self.activeRuns[job.id] !== run { break }
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            waited += 1
                        }
                        guard self.activeRuns[job.id] === run else { return }
                        guard helper.isReady else {
                            self.abortRun(run, message: "HTTPS 연결 도움이 준비되지 않아 시작하지 않았습니다. 위의 연결 도움 상태를 확인해 주세요.", reason: .helperNotReady)
                            return
                        }
                        startResolver()
                    }
                    return
                }
            }

            startResolver()
            return
        }

        prepareContext(for: job, run: run) { [weak self] context in
            guard let self = self, self.activeRuns[job.id] === run else { return }
            // Browser strategies returned above, so the path exists; fall back to the generic one defensively.
            let path = extractionPath ?? DownieGenericPath()
            run.handle = DownieExtractionEngine.shared.execute(
                path, jobId: job.id, generation: job.generation, sourceURL: job.sourceURL, context: context,
                onEvent: { [weak self] event, payload in
                    MainActor.assumeIsolated { self?.handleEngineEvent(run: run, event: event, payload: payload) }
                },
                onExit: { [weak self] result in
                    MainActor.assumeIsolated { self?.handleExit(run: run, result: result) }
                })
        }
    }

    // MARK: Assist analysis: two assist probes at a time, then (only if all failed) direct probes

    private func isCurrent(_ run: ActiveRun) -> Bool {
        guard let parent = run.parent else { return activeRuns[run.jobId] === run }
        return !run.probeDone && activeRuns[run.jobId] === parent
    }

    private func dropStoppedRun(_ run: ActiveRun) {
        if run.parent != nil { run.abort?(""); return }
        activeRuns.removeValue(forKey: run.jobId)
        persistJobs()
        processQueue()
    }

    private final class AnalysisProbe {
        let run: ActiveRun
        let strategy: AnalysisStrategy
        var job: JobRecord
        var started = false
        var result: EngineTaskResult?
        var message = ""
        init(run: ActiveRun, strategy: AnalysisStrategy, job: JobRecord) {
            self.run = run
            self.strategy = strategy
            self.job = job
        }
    }

    private final class AnalysisRace {
        let parent: ActiveRun
        let job: JobRecord
        let strategies: [AnalysisStrategy]
        let dedicatedPage: URL?
        let primaryPage: URL?
        var route = BrowsingRoute.assist
        var pending: [AnalysisStrategy]
        var running: [AnalysisProbe] = []
        var failed: [AnalysisProbe] = []
        var winner: AnalysisProbe?
        var protected: AnalysisProbe?
        var unclean = false
        var finished = false
        /// Diagnostics only.
        var started = 0
        var notRun = 0
        init(parent: ActiveRun, job: JobRecord, strategies: [AnalysisStrategy], dedicatedPage: URL?, primaryPage: URL?) {
            self.parent = parent
            self.job = job
            self.strategies = strategies
            self.pending = strategies
            self.dedicatedPage = dedicatedPage
            self.primaryPage = primaryPage
        }
    }

    private func startAssistAnalysis(job: JobRecord, run: ActiveRun, preferred: AnalysisStrategy,
                                     dedicatedPage: URL?, primaryPage: URL?) {
        var chain = DownloadStrategyRegistry.shared.availableAnalysisChain(
            supportsBrowserDiscovery: dedicatedPage != nil, stableAvailable: isStableRuntimeAvailable,
            supportsPrimaryVideo: primaryPage != nil)
        if let i = chain.firstIndex(of: preferred) { chain.insert(chain.remove(at: i), at: 0) }
        let race = AnalysisRace(parent: run, job: job, strategies: chain,
                                dedicatedPage: dedicatedPage, primaryPage: primaryPage)
        bindRaceCancel(race)
        advanceAnalysis(race)
    }

    /// Pause/cancel/delete: stop every probe; late answers are ignored because the parent is stopped.
    private func bindRaceCancel(_ race: AnalysisRace) {
        race.parent.onCancel = { [weak self] in
            race.parent.userStopped = true
            self?.stopProbes(race, reason: race.parent.diag.stopReason ?? .other)
            Task { @MainActor [weak self] in self?.advanceAnalysis(race) }
        }
    }

    private func stopProbes(_ race: AnalysisRace, reason: DiagReason) {
        noteNotStarted(race, reason: reason)
        race.pending = []
        for probe in race.running { probe.run.userStopped = true; probe.run.diag.stopReason = reason }
        for probe in race.running {
            probe.run.onCancel?()
            if let handle = probe.run.handle {
                handle.cancel()   // leaves `running` when the process has exited
            } else {
                if probe.run.diag.launchedAt == nil { noteAbort(probe.run) }
                else { noteEnd(probe.run, result: reason == .raceWon ? .lost : .cancelled, reason: reason) }
                endProbe(race, probe)
            }
        }
    }

    private func endProbe(_ race: AnalysisRace, _ probe: AnalysisProbe) {
        probe.run.probeDone = true
        probe.run.abort = nil
        probe.run.onCancel = nil
        race.running.removeAll { $0 === probe }
    }

    private func probeFailed(_ race: AnalysisRace, _ probe: AnalysisProbe, message: String) {
        guard !probe.run.probeDone else { return }
        endProbe(race, probe)
        noteAbort(probe.run)
        probe.message = message
        if !probe.run.userStopped, race.winner == nil { race.failed.append(probe) }
        // Deferred: a probe can fail synchronously while the free places are still being filled.
        Task { @MainActor [weak self] in self?.advanceAnalysis(race) }
    }

    /// Fills the free probe places, or settles the analysis once nothing runs any more.
    private func advanceAnalysis(_ race: AnalysisRace) {
        guard !race.finished, activeRuns[race.job.id] === race.parent else { return }
        if race.parent.userStopped {
            guard race.running.isEmpty else { return }
            finishRace(race)
            activeRuns.removeValue(forKey: race.job.id)
            persistJobs()
            processQueue()
            return
        }
        if race.winner == nil, race.protected == nil, !race.unclean {
            let limit = race.route == .assist ? 2 : 1
            while race.running.count < limit, !race.pending.isEmpty {
                startProbe(race, race.pending.removeFirst())
            }
        }
        guard race.running.isEmpty else { return }
        settleAnalysis(race)
    }

    private func finishRace(_ race: AnalysisRace) {
        race.finished = true
        race.parent.onCancel = nil
    }

    private func startProbe(_ race: AnalysisRace, _ strategy: AnalysisStrategy) {
        let child = ActiveRun(jobId: race.job.id, generation: race.job.generation, kind: .extract)
        child.parent = race.parent
        child.forcedRoute = race.route
        child.diag.method = DiagMethod(strategy)
        race.started += 1
        let probe = AnalysisProbe(run: child, strategy: strategy, job: race.job)
        race.running.append(probe)
        child.abort = { [weak self] message in self?.probeFailed(race, probe, message: message) }

        let page: (url: URL, mode: LinkMediaResolver.Mode)?
        switch strategy {
        case .browserDiscovery: page = race.dedicatedPage.map { ($0, .dedicated) }
        case .browserPrimaryVideo: page = race.primaryPage.map { ($0, .primaryPlaying) }
        case .ytdlpDefault, .ytdlpStable: page = nil
        }
        guard let browserPage = page else {
            guard let path = DownieExtractionEngine.shared.path(for: strategy) else {
                child.diag.abortReason = .methodUnavailable
                probeFailed(race, probe, message: "이 확인 방식은 사용할 수 없습니다.")
                return
            }
            prepareContext(for: probe.job, run: child) { [weak self] context in
                guard let self = self, self.isCurrent(child), !child.userStopped else { return }
                probe.started = true
                if child.forcedRoute == .assist { self.assistPinnedJobs.insert(race.job.id) }
                child.handle = DownieExtractionEngine.shared.execute(
                    path, jobId: child.jobId, generation: child.generation, sourceURL: probe.job.sourceURL, context: context,
                    onEvent: { [weak self] event, payload in
                        MainActor.assumeIsolated { self?.handleProbeEvent(child, event: event, payload: payload) }
                    },
                    onExit: { [weak self] result in
                        MainActor.assumeIsolated { self?.handleProbeExit(race, probe, result) }
                    })
            }
            return
        }

        let route = race.route
        let helper: ConnectionManager? = route == .assist ? prepareAssistRoute() : nil
        Task { @MainActor [weak self] in
            var waited = 0
            while let helper = helper, !helper.isReady, !helper.isFailed, waited < 160, !child.userStopped, !child.probeDone {
                try? await Task.sleep(nanoseconds: 50_000_000)
                waited += 1
            }
            guard let self = self, self.isCurrent(child), !child.userStopped else { return }
            if let helper = helper, !helper.isReady || helper.webProxyConfiguration() == nil {
                child.diag.abortReason = .helperNotReady
                self.probeFailed(race, probe, message: "HTTPS 연결 도움이 준비되지 않아 시작하지 않았습니다. 위의 연결 도움 상태를 확인해 주세요.")
                return
            }
            let proxy = helper?.webProxyConfiguration()
            let expected: Int? = proxy == nil ? nil : helper?.generation
            let primary = self.isPrimaryRoute(route)
            let mismatch = primary
                ? self.session.dataStore != nil && self.session.proxyGeneration != expected
                : self.session.alternateStore != nil && self.session.alternateProxyGeneration != expected
            if mismatch {
                child.diag.abortReason = .sessionMismatch
                self.probeFailed(race, probe, message: "브라우저 세션 저장소 상태가 현재 연결 경로와 맞지 않아 시작할 수 없습니다.")
                return
            }
            let store = primary ? self.session.ensureStore(proxy: proxy, generation: expected)
                : self.session.ensureAlternateStore(proxy: proxy, generation: expected)
            probe.started = true
            if route == .assist { self.assistPinnedJobs.insert(race.job.id) }
            let resolver = LinkMediaResolver(pageURL: browserPage.url, mode: browserPage.mode)
            child.onCancel = { resolver.cancel() }
            self.noteAttempt(child, route: route == .assist ? .assist : .direct)
            resolver.start(dataStore: store) { [weak self] result in
                guard let self = self, self.isCurrent(child) else { return }
                child.onCancel = nil
                switch result {
                case .failure(let error):
                    self.noteResolverFailure(child, error: error)
                    self.probeFailed(race, probe, message: error.localizedDescription)
                case .success(let resolved):
                    self.noteFound(child, url: resolved.mediaURL)
                    self.extractResolved(race, probe, resolved)
                }
            }
        }
    }

    /// The browser found the media address: analyse it on a private copy of the job (applied only if this probe wins).
    private func extractResolved(_ race: AnalysisRace, _ probe: AnalysisProbe, _ resolved: LinkMediaResolver.ResolvedMedia) {
        let child = probe.run
        var job = probe.job
        if job.useLoginSession {
            guard let originalSite = job.loginSite, let mediaHost = resolved.mediaURL.host,
                  let mediaSite = siteDomain(forHost: mediaHost) else {
                child.diag.abortReason = .loginSiteUnknown
                probeFailed(race, probe, message: "이 영상 주소에는 로그인 사이트를 확인할 수 없어 시작하지 않았습니다.")
                return
            }
            if originalSite == resolved.pageURL.host.flatMap({ siteDomain(forHost: $0) }), mediaSite != originalSite,
               resolved.mediaURL.scheme?.lowercased() == "https" {
                job.useLoginSession = false
                job.loginSite = nil
            }
        }
        job.sourceURL = resolved.mediaURL.absoluteString
        job.fromBrowser = true
        // The job keeps the assist route and its session store even when this address was confirmed directly.
        job.sourceRoute = BrowsingRoute.assist.rawValue
        job.originStoreIsAlternate = !isPrimaryRoute(.assist)
        job.pageReferer = MediaDiscovery.referer(page: resolved.refererURL ?? resolved.pageURL, media: resolved.mediaURL)
        job.pageHost = DiagSanitize.host(resolved.pageURL.host)
        job.frameHost = DiagSanitize.host(resolved.refererURL?.host)
        if job.browserPageReference == nil,
           let safe = validateSafeRetryPageURL(resolved.pageURL.absoluteString, fromBrowser: false, hasPageProvenance: true) {
            job.browserPageReference = safe
        }
        if !resolved.title.isEmpty { job.title = resolved.title }
        probe.job = job
        prepareContext(for: job, run: child) { [weak self] context in
            guard let self = self, self.isCurrent(child), !child.userStopped else { return }
            child.handle = EngineBridge.shared.extractInfo(
                jobId: child.jobId, generation: child.generation, url: job.sourceURL, context: context,
                onEvent: { [weak self] event, payload in
                    MainActor.assumeIsolated { self?.handleProbeEvent(child, event: event, payload: payload) }
                },
                onExit: { [weak self] result in
                    MainActor.assumeIsolated { self?.handleProbeExit(race, probe, result) }
                })
        }
    }

    private func handleProbeEvent(_ child: ActiveRun, event: String, payload: [String: Any]) {
        guard isCurrent(child), !child.userStopped else { return }
        markEventTimes(child, event: event, payload: payload)
        switch event {
        case "formatsExtracted":
            child.extractPayload = payload
        case "extractCompleted", "selectionChanged", "verificationIncomplete", "verificationFailed", "error":
            child.terminal = event
            child.terminalPayload = payload
        default:
            break
        }
    }

    private func handleProbeExit(_ race: AnalysisRace, _ probe: AnalysisProbe, _ result: EngineTaskResult) {
        let child = probe.run
        guard !child.probeDone else { return }
        if !result.groupClean {
            recordUncleanProcess(child.handle)
            race.unclean = true
        }
        endProbe(race, probe)
        probe.result = result
        if !child.userStopped, race.winner == nil {
            let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
            let category = (child.terminalPayload["diag"] as? [String: Any])?["category"] as? String
            if clean, child.terminal == "extractCompleted", child.extractPayload != nil {
                race.winner = probe
                captureProbeExit(probe.run, result: result)
                stopProbes(race, reason: .raceWon)
            } else if category?.lowercased() == "drm" || child.terminalPayload["code"] as? String == "drm" {
                // Like DRM: a definitive protection stop the direct re-run must not overwrite with a generic failure.
                race.protected = probe
                captureProbeExit(probe.run, result: result)
                stopProbes(race, reason: .raceProtected)
            } else if child.terminalPayload["code"] as? String == "browser_required" {
                // Protection the app browser must answer, but a check still running may extract it itself
                // (for example a newer engine's own gate helper). No new checks start afterwards; if none
                // of the running ones wins, this stop still decides the outcome as a protection failure.
                race.protected = probe
                captureProbeExit(probe.run, result: result)
            } else {
                race.failed.append(probe)
                captureProbeExit(probe.run, result: result)
                if race.unclean { stopProbes(race, reason: .raceCleanup) }
            }
        } else {
            captureProbeExit(child, result: result)
        }
        advanceAnalysis(race)
    }

    private func settleAnalysis(_ race: AnalysisRace) {
        let jobId = race.job.id
        guard let index = jobs.firstIndex(where: { $0.id == jobId && $0.generation == race.job.generation }) else {
            finishRace(race)
            activeRuns.removeValue(forKey: jobId)
            persistJobs()
            processQueue()
            return
        }
        if var state = jobStrategies[jobId] {
            state.triedAnalysis = race.strategies   // every way is covered here: no sequential switch afterwards
            if let winner = race.winner { state.currentAnalysis = winner.strategy }
            jobStrategies[jobId] = state
        }

        noteRace(race, index: index)
        if let winner = race.winner, let result = winner.result {
            finishRace(race)
            let found = winner.job
            if found.sourceURL != race.job.sourceURL {
                jobs[index].sourceURL = found.sourceURL
                jobs[index].fromBrowser = true
                jobs[index].useLoginSession = found.useLoginSession
                jobs[index].loginSite = found.loginSite
                jobs[index].sourceRoute = found.sourceRoute
                jobs[index].originStoreIsAlternate = found.originStoreIsAlternate
                jobStoreIsAlternate[jobId] = found.originStoreIsAlternate
                jobs[index].pageReferer = found.pageReferer
                jobs[index].pageHost = found.pageHost
                jobs[index].frameHost = found.frameHost
                jobs[index].browserPageReference = found.browserPageReference
                jobs[index].title = found.title
            }
            jobTransportRoutes[jobId] = .assist   // the transfer follows the connection-assist setting
            activeRuns[jobId] = winner.run
            handleExit(run: winner.run, result: result)
            if race.route == .direct, let i = jobs.firstIndex(where: { $0.id == jobId }) {
                jobs[i].stateMessage = (jobs[i].stateMessage.map { $0 + " " } ?? "") + "(영상 확인만 직접 연결로 했습니다.)"
                persistJobs()
            }
            return
        }

        let engineProbe = race.failed.last { $0.result != nil }
        // Direct probes only after assist probes really ran and all of them failed.
        if race.route == .assist, race.protected == nil, !race.unclean, race.failed.contains(where: { $0.started }) {
            // Assist ways first: allow the extra servers the helper refused, or the FC2 delayed retry.
            if connection.enabled {
                let refused = race.failed.filter { !$0.run.proxyClient.isEmpty && $0.run.helperGeneration == connection.generation }
                    .flatMap { connection.refusals(forClient: $0.run.proxyClient) }
                if !refused.isEmpty, let probe = race.failed.last(where: { $0.result != nil && $0.run.terminal == "error" }),
                   let result = probe.result {
                    activeRuns.removeValue(forKey: jobId)
                    if startAutoRecovery(index: index, run: probe.run, result: result, refused: refused) {
                        finishRace(race)
                        persistJobs()
                        processQueue()
                        return
                    }
                    activeRuns[jobId] = race.parent
                }
            }
            if let probe = engineProbe, let result = probe.result {
                activeRuns.removeValue(forKey: jobId)
                if startFC2ResetRetry(index: index, run: probe.run, result: result) {
                    finishRace(race)
                    return
                }
                activeRuns[jobId] = race.parent
            }
            noteJob(.change, index: index, stage: .extract) { $0.reason = .assistChecksFailed; $0.route = .direct }
            race.route = .direct
            race.pending = race.strategies
            race.failed = []
            jobs[index].stateMessage = "연결 도움으로 확인하지 못해 직접 연결로 확인하는 중입니다 (이번 확인에만 적용)..."
            jobs[index].updatedAt = Date()
            persistJobs()
            advanceAnalysis(race)
            return
        }

        finishRace(race)
        activeRuns.removeValue(forKey: jobId)
        jobStrategies[jobId] = nil
        jobDirectRetried[jobId] = .other
        if let probe = race.protected ?? engineProbe, let result = probe.result {
            failJob(index, run: probe.run, result: result, defaultMessage: "영상 정보를 분석하지 못했습니다.")
        } else {
            jobs[index].state = .failed
            jobs[index].stateMessage = redactPersistedText(race.failed.last?.message ?? "영상 정보를 분석하지 못했습니다.")
            jobs[index].pendingDownload = false
            jobs[index].autoConfirm = false
        }
        // The explicit direct retry is offered only when assist really ran and this is not a protection stop.
        if race.protected == nil, !race.unclean, race.route == .direct, jobs[index].state == .failed {
            assistExhausted[jobId] = jobs[index].generation
        }
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    /// Builds the per-run engine context (memory only, delivered through stdin):
    ///  * connection assist on → the proxy URL with this session's credentials (no direct fallback); the job's site
    ///    and its known dependencies are allowed because the user explicitly asked for this address
    ///  * login session attached → cookies of the bound site only, fetched from the live session right now
    /// Fails the run visibly instead of silently running on another path or logged out.
    private func prepareContext(for job: JobRecord, run: ActiveRun, launch: @escaping ([String: Any]) -> Void) {
        var route = jobTransportRoutes[job.id] ?? (job.sourceRoute.flatMap(BrowsingRoute.init(rawValue:)) ?? defaultRoute)
        if assistPinnedJobs.contains(job.id) { route = .assist }
        if let forced = run.forcedRoute { route = forced }
        if run.forcedRoute == nil, route != .assist, dependencyPlans[job.id] != nil {
            route = .assist
            jobTransportRoutes[job.id] = .assist
        }
        guard route == .assist else {
            prepareSessionContext(for: job, run: run, base: [:], launch: launch)
            return
        }
        if run.parent == nil { assistPinnedJobs.insert(job.id) }

        let helper = prepareAssistRoute()
        if !helper.isReady {
            if helper.isFailed {
                abortRun(run, message: "HTTPS 연결 도움을 시작하지 못했습니다. 위의 연결 도움 상태를 확인해 주세요.", reason: .helperFailed)
                return
            }
            Task { @MainActor [weak self] in
                guard let self = self, self.isCurrent(run) else { return }
                if run.userStopped {
                    self.dropStoppedRun(run)
                    return
                }
                var waited = 0
                while !helper.isReady && !helper.isFailed && waited < 160 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    waited += 1
                }
                guard self.isCurrent(run) else { return }
                guard helper.isReady else {
                    self.abortRun(run, message: "HTTPS 연결 도움이 준비되지 않아 시작하지 않았습니다. 위의 연결 도움 상태를 확인해 주세요.", reason: .helperNotReady)
                    return
                }
                self.continuePrepareAssistContext(for: job, run: run, helper: helper, launch: launch)
            }
            return
        }
        continuePrepareAssistContext(for: job, run: run, helper: helper, launch: launch)
    }

    private func continuePrepareAssistContext(for job: JobRecord, run: ActiveRun, helper: ConnectionManager,
                                              launch: @escaping ([String: Any]) -> Void) {
        runSerial += 1
        run.proxyClient = "j\(runSerial)"
        run.helperGeneration = helper.generation
        guard let proxy = helper.engineProxyURL(client: run.proxyClient) else {
            abortRun(run, message: "HTTPS 연결 도움이 준비되지 않아 시작하지 않았습니다. 위의 연결 도움 상태를 확인해 주세요.", reason: .helperNotReady)
            return
        }

        if run.kind == .download && job.runMode == .full {
            if let plan = dependencyPlans[job.id] {
                if plan.jobId != job.id || plan.generation != job.generation || plan.helperGeneration != helper.generation {
                    // wrong/stale generation/helper: discard rather than apply
                    dependencyPlans[job.id] = nil
                } else {
                    guard plan.hosts.count <= 16 else {
                        dependencyPlans[job.id] = nil
                        abortRun(run, message: "허용할 추가 서버 목록이 제한(16개)을 초과하여 다운로드를 시작하지 않았습니다.", reason: .tooManyHosts)
                        return
                    }
                    guard plan.hosts.allSatisfy({ $0.count <= 253 && ConnectionManager.isAllowableHost($0) }) else {
                        dependencyPlans[job.id] = nil
                        abortRun(run, message: "유효하지 않은 추가 서버 주소가 포함되어 다운로드를 시작하지 않았습니다.", reason: .invalidHosts)
                        return
                    }
                    guard helper.isReady else {
                        dependencyPlans[job.id] = nil
                        abortRun(run, message: "HTTPS 연결 도움이 준비되지 않아 추가 서버를 허용하지 못했습니다. 연결 도움 상태를 확인해 주세요.", reason: .helperNotReady)
                        return
                    }
                    let needed = plan.hosts.filter { !helper.covers(host: $0) }
                    if !needed.isEmpty {
                        let budget = autoRecoveryBudgets[job.id] ?? AutoRecoveryBudget()
                        if budget.hosts + needed.count > Self.autoRecoveryMaxHosts {
                            dependencyPlans[job.id] = nil
                            abortRun(run, message: "다운로드에 필요한 추가 서버(\(needed.count)개)가 자동 허용 한도(작업당 최대 \(Self.autoRecoveryMaxHosts)개 중 남은 \(max(0, Self.autoRecoveryMaxHosts - budget.hosts))개)를 초과하여 다운로드를 시작하지 않았습니다. 직접 주소를 확인해 주세요.", reason: .hostBudget)
                            return
                        }
                        let sent = helper.allowPlannedHosts(needed)
                        guard !sent.isEmpty, Set(sent) == Set(needed) else {
                            dependencyPlans[job.id] = nil
                            abortRun(run, message: "추가 서버 허용을 연결 도움에 전달하지 못해 다운로드를 시작하지 않았습니다.", reason: .hostAllowFailed)
                            return
                        }
                        autoRecoveryBudgets[job.id] = AutoRecoveryBudget(rounds: budget.rounds, hosts: budget.hosts + sent.count)
                    }
                    dependencyPlans[job.id] = nil
                }
            }
        }

        helper.allowSite(forURL: job.sourceURL)
        // The engine may only start once the helper confirmed this site's policy (no first-request race).
        helper.awaitPolicyApplied { [weak self] problem in
            guard let self = self, self.isCurrent(run) else { return }
            if run.userStopped {
                self.dropStoppedRun(run)
                return
            }
            if let problem = problem {
                self.abortRun(run, message: problem, reason: .policyNotConfirmed)
                return
            }
            guard helper.engineProxyURL(client: run.proxyClient) == proxy else {
                self.abortRun(run, message: "기다리는 동안 연결 도움이 다시 시작되어 시작하지 않았습니다. '다시 시도'를 눌러 주세요.", reason: .helperRestarted)
                return
            }
            self.prepareSessionContext(for: job, run: run, base: ["proxy": proxy], launch: launch)
        }
    }

    private func prepareSessionContext(for job: JobRecord, run: ActiveRun, base initial: [String: Any],
                                       launch rawLaunch: @escaping ([String: Any]) -> Void) {
        var context = initial
        // Browser-chosen media: the page Referer goes with this job's requests only (memory/stdin).
        if let referer = job.pageReferer { context["referer"] = referer }
        // Browser-chosen direct media: its validated canonical page lets the engine re-resolve the player context
        // for this attempt (memory/stdin only; the engine re-validates and only applies an exact media match).
        if job.fromBrowser, job.runMode == .full, let page = job.browserPageReference,
           let safe = validateSafeRetryPageURL(page, fromBrowser: false, hasPageProvenance: true) {
            context["pageURL"] = safe
        }
        let isProxy = context["proxy"] != nil
        let requested = DiagAttachment(proxy: isProxy, referrer: job.pageReferer != nil,
                                       session: job.useLoginSession, userAgent: job.useLoginSession)
        let launch: ([String: Any]) -> Void = { [weak self] ctx in
            self?.debugLastContextKeys = ctx.keys.sorted()
            run.diag.loginSession = job.useLoginSession
            run.requestedContext = requested
            run.attachedContext = DiagAttachment(context: ctx)
            self?.noteAttempt(run, route: isProxy ? .assist : .direct)
            rawLaunch(ctx)
        }
        guard job.useLoginSession else {
            launch(context)
            return
        }
        guard session.isAlive, let site = job.loginSite ?? siteDomain(forURL: job.sourceURL) else {
            abortRun(run, message: "이 작업에 연결된 로그인 세션이 끝났습니다. 브라우저에서 다시 로그인한 뒤 '다시 시도'를 눌러 주세요.", reason: .loginSessionEnded)
            return
        }
        let base = context
        let fromAlternate: Bool
        if let explicit = job.originStoreIsAlternate ?? jobStoreIsAlternate[job.id] {
            fromAlternate = explicit
        } else if job.fromBrowser && job.useLoginSession {
            abortRun(run, message: "이전 버전에서 추가된 브라우저 로그인 작업의 저장소를 확인할 수 없습니다. 브라우저에서 다시 선택해 주세요.", reason: .storeUnknown)
            return
        } else {
            fromAlternate = false
        }
        Task { @MainActor [weak self] in
            let exported = await self?.session.cookiePayload(site: site, fromAlternate: fromAlternate)
            guard let self = self, self.isCurrent(run) else { return }
            if run.userStopped {
                self.dropStoppedRun(run)
                return
            }
            guard let exported = exported else {
                self.abortRun(run, message: "이 작업에 연결된 로그인 세션이 끝났습니다. 브라우저에서 다시 로그인한 뒤 '다시 시도'를 눌러 주세요.", reason: .loginSessionEnded)
                return
            }
            run.diag.cookiesSent = exported.accepted
            run.diag.cookiesSkipped = exported.rejected
            var ctx = base
            ctx["session"] = exported.payload
            launch(ctx)
        }
    }

    /// Ends a run that never started an engine process.
    private func abortRun(_ run: ActiveRun, message: String, reason: DiagReason = .other) {
        run.diag.abortReason = reason
        run.diag.abortMessage = message
        if run.parent != nil { run.abort?(message); return }
        guard activeRuns[run.jobId] === run else { return }
        activeRuns.removeValue(forKey: run.jobId)
        noteAbort(run)
        if !run.userStopped, let index = jobs.firstIndex(where: { $0.id == run.jobId && $0.generation == run.generation }) {
            jobs[index].state = .failed
            jobs[index].stateMessage = message
            jobs[index].updatedAt = Date()
        }
        persistJobs()
        processQueue()
    }

    private func captureDependencyPlan(from payload: [String: Any], run: ActiveRun) -> DependencyPlan? {
        guard (payload["extractor"] as? String)?.lowercased() == "generic",
              (payload["mediaId"] as? String)?.hasPrefix("pageembed-") == true,
              payload["isLive"] as? Bool == false else { return nil }
        guard let helper = connectionManager(for: .assist), helper.enabled, helper.isReady,
              run.helperGeneration > 0, run.helperGeneration == helper.generation else {
            return nil
        }
        guard let rawList = payload["dependencyHosts"] as? [Any] else {
            return nil
        }
        guard rawList.count <= 16 else { return nil }
        var validated: [String] = []
        for item in rawList {
            guard let raw = item as? String, raw.count <= 253 else { return nil }
            let host = raw.lowercased()
            guard ConnectionManager.isAllowableHost(host) else { return nil }
            if !validated.contains(host) { validated.append(host) }
        }
        guard !validated.isEmpty else { return nil }
        return DependencyPlan(jobId: run.jobId, generation: run.generation,
                              helperGeneration: run.helperGeneration, hosts: validated)
    }

    /// Returns a short note when the quality choice made on the candidate could not be met exactly.
    @discardableResult
    private func applyExtracted(_ payload: [String: Any], to index: Int) -> String? {
        if let title = payload["title"] as? String { jobs[index].title = title }
        if let extractor = payload["extractor"] as? String { jobs[index].extractor = extractor }
        if let mediaId = payload["mediaId"] as? String { jobs[index].mediaId = mediaId }
        jobs[index].duration = (payload["duration"] as? NSNumber)?.doubleValue
        jobs[index].isLive = payload["isLive"] as? Bool ?? false
        jobs[index].liveStatus = payload["liveStatus"] as? String

        var formats: [MediaFormat] = []
        for f in payload["formats"] as? [[String: Any]] ?? [] {
            guard let fid = f["formatId"] as? String, let ext = f["ext"] as? String else { continue }
            formats.append(MediaFormat(
                formatId: fid, ext: ext,
                vcodec: f["vcodec"] as? String, acodec: f["acodec"] as? String,
                width: (f["width"] as? NSNumber)?.intValue, height: (f["height"] as? NSNumber)?.intValue,
                fps: (f["fps"] as? NSNumber)?.doubleValue, filesize: (f["filesize"] as? NSNumber)?.int64Value,
                tbr: (f["tbr"] as? NSNumber)?.doubleValue, formatNote: f["formatNote"] as? String,
                protocolName: f["protocolName"] as? String))
        }
        jobs[index].availableFormats = formats
        StrategyTrace.emit(FetchVHLSEngine.shared.applies(to: formats) ? .fetchvHLSApply : .fetchvHLSSkip)

        let videoOnly = formats.filter { $0.isVideoOnly }.sorted {
            if ($0.height ?? 0) != ($1.height ?? 0) {
                return ($0.height ?? 0) > ($1.height ?? 0)
            }
            if ($0.fps ?? 0) != ($1.fps ?? 0) {
                return ($0.fps ?? 0) > ($1.fps ?? 0)
            }
            return ($0.tbr ?? 0) > ($1.tbr ?? 0)
        }
        let audioOnly = formats.filter { $0.isAudioOnly }.sorted { ($0.tbr ?? 0) > ($1.tbr ?? 0) }
        let muxed = formats.filter { $0.isMuxed }.sorted {
            if ($0.height ?? 0) != ($1.height ?? 0) {
                return ($0.height ?? 0) > ($1.height ?? 0)
            }
            if ($0.fps ?? 0) != ($1.fps ?? 0) {
                return ($0.fps ?? 0) > ($1.fps ?? 0)
            }
            return ($0.tbr ?? 0) > ($1.tbr ?? 0)
        }
        jobs[index].selectedVideoFormatId = nil
        jobs[index].selectedAudioFormatId = nil
        if let bestVideo = videoOnly.first, !audioOnly.isEmpty, ((bestVideo.height ?? 0) >= (muxed.first?.height ?? 0) || muxed.isEmpty) {
            jobs[index].selectedVideoFormatId = bestVideo.formatId
            jobs[index].selectedAudioFormatId = audioOnly.first?.formatId
        } else if let bestMux = muxed.first {
            jobs[index].selectedVideoFormatId = bestMux.formatId
        } else if let bestVideo = videoOnly.first {
            // No audio available anywhere, pick best video-only
            jobs[index].selectedVideoFormatId = bestVideo.formatId
        } else if let bestAudio = audioOnly.first {
            jobs[index].selectedAudioFormatId = bestAudio.formatId
        }

        var subs: [SubtitleOption] = []
        for s in payload["subtitles"] as? [[String: Any]] ?? [] {
            if let lang = s["lang"] as? String {
                subs.append(SubtitleOption(lang: lang, name: s["name"] as? String, isAuto: s["isAuto"] as? Bool ?? false))
            }
        }
        jobs[index].availableSubtitles = subs
        jobs[index].selectedSubtitleIds = []

        // Quality choice made on the browser candidate (single save button): applied on top of the default selection.
        var choiceNote: String? = nil
        if jobs[index].requestedAudioOnly || jobs[index].requestedMaxHeight != nil,
           let pick = FetchVHLSEngine.shared.pick(formats, maxHeight: jobs[index].requestedMaxHeight,
                                                  audioOnly: jobs[index].requestedAudioOnly) {
            choiceNote = pick.note
            if pick.video != nil || pick.audio != nil {
                jobs[index].selectedVideoFormatId = pick.video
                jobs[index].selectedAudioFormatId = pick.audio
            }
        }
        return choiceNote
    }

    // MARK: Download

    /// Builds the exact request sent to the engine. Only conditions known at selection time are expected.
    func makeDownloadSpec(job: JobRecord, outputDir: String) -> (spec: [String: Any], componentIds: [String])? {
        let video = job.availableFormats.first { $0.formatId == job.selectedVideoFormatId }
        var audio = job.availableFormats.first { $0.formatId == job.selectedAudioFormatId }
        var comps: [MediaFormat] = []
        if let v = video {
            comps.append(v)
            if v.isVideoOnly {
                if audio == nil {
                    audio = job.availableFormats.filter { $0.isAudioOnly }.max { ($0.tbr ?? 0) < ($1.tbr ?? 0) }
                }
                if let a = audio, a.isAudioOnly { comps.append(a) }
            }
        } else if let a = audio, a.isAudioOnly {
            comps.append(a)
        }
        guard !comps.isEmpty else { return nil }

        let intent: String
        if comps.contains(where: { $0.vcodec != nil && $0.vcodec != "none" }) {
            intent = "video"
        } else if comps.allSatisfy({ $0.isAudioOnly }) {
            intent = "audio"
        } else {
            intent = "media"
        }

        var components: [[String: Any]] = []
        for f in comps {
            var d: [String: Any] = ["formatId": f.formatId]
            if let h = f.height { d["height"] = h }
            if let w = f.width { d["width"] = w }
            if let v = f.vcodec { d["vcodec"] = v }
            if let a = f.acodec { d["acodec"] = a }
            if let p = f.protocolName { d["protocol"] = p }
            components.append(d)
        }
        var expected: [String: Any] = ["components": components, "intent": intent]
        if let e = job.extractor, !e.isEmpty { expected["extractor"] = e }
        if let m = job.mediaId, !m.isEmpty { expected["mediaId"] = m }
        if isFC2Job(job) { expected["fc2Verify"] = true }

        let ids = comps.map { $0.formatId }
        let spec: [String: Any] = [
            "mode": RunMode.full.rawValue,
            "outputDir": outputDir,
            "formatId": ids.joined(separator: "+"),
            "expected": expected,
            "subtitles": subtitleSpecs(for: job)
        ]
        return (spec, ids)
    }

    /// One subtitle track at most (manual or auto is part of the choice and is enforced by the engine).
    private func subtitleSpecs(for job: JobRecord) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for id in job.selectedSubtitleIds {
            if let s = job.availableSubtitles.first(where: { $0.id == id }) {
                let item: [String: Any] = ["lang": s.lang, "isAuto": s.isAuto]
                out.append(item)
            }
        }
        return out
    }

    public func confirmSelectionAndDownload(jobId: String) {
        guard let index = jobs.firstIndex(where: { $0.id == jobId }),
              jobs[index].state == .awaitingSelection else { return }
        guard hasUsableSourceForStart(jobs[index]) else {
            jobs[index].stateMessage = "원본 주소 재입력 필요: 보안을 위해 주소가 저장되지 않았습니다."
            showAlert("보안을 위해 원본 주소가 저장되지 않아 시작할 수 없습니다. 원본 주소를 다시 입력해 분석해 주세요.")
            return
        }
        guard makeDownloadSpec(job: jobs[index], outputDir: "/") != nil else {
            showAlert("저장할 화질 또는 음원을 선택해 주세요.")
            return
        }
        resetAutoRecovery(jobId)
        jobs[index].pendingDownload = true
        jobs[index].runMode = .full
        jobs[index].state = .queued
        jobs[index].stateMessage = jobs[index].isLive ? "녹화 대기 중입니다." : "다운로드 대기 중입니다."
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    private func newWorkDirectory(job: JobRecord) -> URL? {
        let dir = config.workRoot
            .appendingPathComponent(job.id, isDirectory: true)
            .appendingPathComponent("gen\(job.generation)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return dir
        } catch {
            return nil
        }
    }

    private func startDownload(job: JobRecord, integrated: Bool = false) {
        guard activeRuns[job.id] == nil else { return }
        // Assist turned on after the chain was planned: drop the chain, the general procedure carries assist.
        if usesAssist(job) { executorChains[job.id] = nil }
        if !integrated, let chain = executorChains[job.id], chain.current != nil {
            startExecutorRun(job: job, chain: chain)
            return
        }
        guard let dir = newWorkDirectory(job: job) else {
            noteStartFailure(job, method: integrated ? .integrated : nil, reason: .workDirectoryFailed)
            updateJob(job.id) { $0.state = .failed; $0.stateMessage = "작업 폴더를 만들 수 없습니다." }
            persistJobs()
            processQueue()
            return
        }
        var spec: [String: Any]
        if integrated {
            // No chosen format, no expectation, no subtitles: the engine confirms the single format itself and derives
            // the expectation from that same extraction before transferring.
            spec = ["mode": RunMode.full.rawValue, "outputDir": dir.path, "integrated": true]
        } else if job.runMode == .subtitlesOnly {
            var expected: [String: Any] = [:]
            if let e = job.extractor, !e.isEmpty { expected["extractor"] = e }
            if let m = job.mediaId, !m.isEmpty { expected["mediaId"] = m }
            spec = ["mode": RunMode.subtitlesOnly.rawValue, "outputDir": dir.path, "expected": expected,
                    "subtitles": subtitleSpecs(for: job)]
        } else if let built = makeDownloadSpec(job: job, outputDir: dir.path) {
            spec = built.spec
        } else {
            noteStartFailure(job, method: nil, reason: .noFormatSelected)
            updateJob(job.id) { $0.state = .failed; $0.stateMessage = "선택한 형식을 확인할 수 없습니다. 다시 분석해 주세요."; $0.pendingDownload = false }
            persistJobs()
            processQueue()
            return
        }
        spec["outputDir"] = dir.path
        let recording = !integrated && job.isLive && job.runMode == .full
        let limit = max(60, min(job.recordLimitSeconds, 43200))
        if recording { spec["limitSeconds"] = limit }
        var transferStrategy: TransferStrategy = .adaptive
        if !recording && job.runMode == .full {
            let hostKey = initialPageHostOrURL(for: job)
            let caps = analysisCapabilities(for: job)
            let supportsBrowser = caps.dedicatedBrowser
            let stableAvailable = isStableRuntimeAvailable
            let isFC2 = isFC2Job(job)
            let transferStableAvailable = isFC2 ? false : stableAvailable
            var state = jobStrategies[job.id] ?? JobStrategyState(
                initialAnalysis: DownloadStrategyRegistry.shared.preferredAnalysisStrategy(
                    for: hostKey, usesUserDefaults: config.usesUserDefaults,
                    supportsBrowserDiscovery: supportsBrowser, stableAvailable: stableAvailable,
                    supportsPrimaryVideo: caps.primaryVideo),
                initialTransfer: DownloadStrategyRegistry.shared.preferredTransferStrategy(
                    for: hostKey, usesUserDefaults: config.usesUserDefaults,
                    stableAvailable: transferStableAvailable))
            if state.triedTransfer.isEmpty {
                let pref = DownloadStrategyRegistry.shared.preferredTransferStrategy(
                    for: hostKey, usesUserDefaults: config.usesUserDefaults,
                    stableAvailable: transferStableAvailable)
                state.currentTransfer = pref
                state.triedTransfer = [pref]
            }
            if isFC2 && state.currentTransfer == .stableAdaptive {
                StrategyTrace.emit(.stableTransferBannedFC2)
                state.currentTransfer = .adaptive
                if state.triedTransfer.isEmpty {
                    state.triedTransfer = [.adaptive]
                } else {
                    state.triedTransfer = state.triedTransfer.map { $0 == .stableAdaptive ? .adaptive : $0 }
                }
            }
            if integrated {
                // The integrated path always runs on the enhanced engine with adaptive transfer (what it records on success).
                state.currentAnalysis = .ytdlpDefault
                state.triedAnalysis = [.ytdlpDefault]
                state.currentTransfer = .adaptive
                state.triedTransfer = [.adaptive]
            }
            transferStrategy = state.currentTransfer
            jobStrategies[job.id] = state
            spec["transferMode"] = transferStrategy.engineTransferMode
            switch transferStrategy {
            case .adaptive: StrategyTrace.emit(.fetchvTransferAdaptive)
            case .sequential: StrategyTrace.emit(.fetchvTransferSequential)
            case .stableAdaptive: StrategyTrace.emit(.fetchvTransferStable)
            }
            StrategyTrace.emit(.flixmateQueueApply)
            if !integrated {
                let chosen = job.availableFormats.filter {
                    $0.formatId == job.selectedVideoFormatId || $0.formatId == job.selectedAudioFormatId }
                FlixmatePipelineEngine.shared.trace(FlixmatePipelineEngine.shared.plan(components: chosen))
            }
            StrategyTrace.emit(isFC2 ? .verifyFC2Apply : .verifyFC2Skip)
        }

        updateJob(job.id) {
            $0.state = recording ? .recording : .downloading
            $0.stateMessage = recording ? "녹화를 준비하는 중입니다..."
                : ($0.runMode == .subtitlesOnly ? "자막만 다시 받는 중입니다..."
                   : (integrated ? "영상을 확인하고 바로 받는 중입니다..." : "다운로드를 시작합니다..."))
            $0.progressPercent = 0
            $0.downloadedBytes = 0
            $0.totalBytes = 0
            $0.speed = 0
            $0.eta = 0
            $0.recordedSeconds = 0
            $0.phase = recording ? "recording" : "downloading"
            $0.workDirectory = dir.path
            $0.manifest = $0.runMode == .full ? nil : $0.manifest
            $0.updatedAt = Date()
        }
        let run = ActiveRun(jobId: job.id, generation: job.generation, kind: recording ? .record : .download)
        run.integrated = integrated
        run.diag.method = integrated ? .integrated : recording ? .liveRecord
            : job.runMode == .subtitlesOnly ? .subtitlesOnly : DiagMethod(transferStrategy)
        run.diag.parts = ((spec["expected"] as? [String: Any])?["components"] as? [Any])?.count
        if job.runMode == .subtitlesOnly { run.restoreStateOnStop = .completedWithSubtitleFailure }
        activeRuns[job.id] = run
        persistJobs()
        let finalSpec = spec
        prepareContext(for: job, run: run) { [weak self] context in
            guard let self = self, self.activeRuns[job.id] === run else { return }
            let onEvent: (String, [String: Any]) -> Void = { [weak self] event, payload in
                MainActor.assumeIsolated { self?.handleEngineEvent(run: run, event: event, payload: payload) }
            }
            let onExit: (EngineTaskResult) -> Void = { [weak self] result in
                MainActor.assumeIsolated { self?.handleExit(run: run, result: result) }
            }
            if recording {
                // Hard bound also covers verification and a possible post-capture MP4 conversion; the engine ends
                // its own conversion earlier (Engine/live.py `_convert_deadline` mirrors `limit * 7 + 3000`).
                run.handle = EngineBridge.shared.startRecording(
                    jobId: job.id, generation: job.generation, url: job.sourceURL, spec: finalSpec,
                    context: context, limitSeconds: limit * 7 + 3000, onEvent: onEvent, onExit: onExit)
                if run.gracefulFinish { run.handle?.requestGracefulStop() }
            } else {
                run.handle = EngineBridge.shared.startDownload(
                    jobId: job.id, generation: job.generation, url: job.sourceURL, spec: finalSpec,
                    context: context, useStableRuntime: transferStrategy.usesStableRuntime,
                    onEvent: onEvent, onExit: onExit)
            }
        }
    }

    /// "녹화 마치고 저장": FFmpeg finishes the container and only the captured portion is verified and published.
    /// Not a cancel: `userStopped` stays false, and the outcome still comes from the engine's terminal event.
    public func finishRecording(jobId: String) {
        guard let run = activeRuns[jobId], run.kind == .record, !run.userStopped, !run.gracefulFinish,
              let index = jobs.firstIndex(where: { $0.id == jobId && $0.generation == run.generation }),
              jobs[index].state == .recording else { return }
        run.gracefulFinish = true
        run.handle?.requestGracefulStop()
        jobs[index].state = .processing
        jobs[index].stateMessage = "녹화를 마무리하는 중입니다. 지금까지 녹화한 구간만 저장합니다..."
        jobs[index].updatedAt = Date()
        persistJobs()
    }

    public func setRecordLimit(jobId: String, seconds: Int) {
        guard let index = jobs.firstIndex(where: { $0.id == jobId }), jobs[index].state == .awaitingSelection else { return }
        jobs[index].recordLimitSeconds = max(60, min(seconds, 43200))
    }

    // MARK: Independent technique executors (htd-tech-*): automatic, ordered recovery

    /// Job-level gate: judged by the actual request state, never by a site name, a brand or an address prefix. The
    /// executors are started with the address (and a validated page referer) only: never cookies, user agent, proxy
    /// or any login data (see `TechniqueExecutorChain.arguments` and `executorReferer`). The protection of the CONTENT
    /// itself is checked on what is fetched (encrypted/DRM-marked manifests and encrypted MP4 boxes are refused by every
    /// executor); no job type is excluded up front.
    private func executorAllowed(_ job: JobRecord) -> Bool {
        // The executors cannot carry the connection-assist route: they are skipped, never run directly instead.
        guard !usesAssist(job), job.runMode == .full, job.publishedMediaPath == nil, !job.pendingPublish,
              let url = URL(string: job.sourceURL), TechniqueExecutorChain.addressAllowed(url) else { return false }
        return true
    }

    /// Whether this job's traffic must go through connection assist.
    private func usesAssist(_ job: JobRecord) -> Bool {
        if directChosenJobs[job.id] != nil { return false }
        if assistPinnedJobs.contains(job.id) || dependencyPlans[job.id] != nil { return true }
        return (jobTransportRoutes[job.id] ?? job.sourceRoute.flatMap(BrowsingRoute.init(rawValue:)) ?? defaultRoute) == .assist
    }

    /// An assist run that ended with no error event (timeout, crash) still has the other ways left to try.
    private func continueAssistAfterSilentExit(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        guard usesAssist(jobs[index]), !run.proxyClient.isEmpty, run.executor == nil, run.terminal == nil,
              run.restoreStateOnStop == nil, !run.userStopped, !result.cancelled || result.timedOut,
              result.groupClean, result.pipesDrained else { return false }
        captureFailureDiagnostics(index: index, run: run, result: result)
        return switchToNextAssistStrategy(index: index, kind: run.kind, from: run, reason: .assistSilentExit)
    }

    /// Requeues the job on the next untried engine way (all of them carry assist). False when none is left.
    private func switchToNextAssistStrategy(index: Int, kind: RunKind, from run: ActiveRun, reason: DiagReason) -> Bool {
        let job = jobs[index]
        guard job.runMode == .full, var state = jobStrategies[job.id] else { return false }
        let name: String
        let nextMethod: DiagMethod
        if kind == .extract {
            let capabilities = analysisCapabilities(for: job)
            guard let next = DownloadStrategyRegistry.shared.nextAnalysisStrategy(
                after: state.triedAnalysis, supportsBrowserDiscovery: capabilities.dedicatedBrowser,
                stableAvailable: isStableRuntimeAvailable, supportsPrimaryVideo: capabilities.primaryVideo) else { return false }
            state.triedAnalysis.append(next)
            state.currentAnalysis = next
            nextMethod = DiagMethod(next)
            name = "분석 방식 전환 중: \(next.displayName)..."
        } else if kind == .download {
            guard let next = DownloadStrategyRegistry.shared.nextTransferStrategy(
                after: state.triedTransfer, stableAvailable: isFC2Job(job) ? false : isStableRuntimeAvailable) else { return false }
            state.triedTransfer.append(next)
            state.currentTransfer = next
            nextMethod = DiagMethod(next)
            removeWorkDirectory(for: job)
            name = "전송 방식 전환 중: \(next.displayName)..."
        } else {
            return false
        }
        jobStrategies[job.id] = state
        noteChange(index: index, run: run, to: nextMethod, reason: reason)
        jobs[index].generation += 1
        jobs[index].workDirectory = nil
        jobs[index].state = .queued
        jobs[index].pendingDownload = (kind == .download)
        jobs[index].stateMessage = name
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
        return true
    }

    /// Offered only after an assist job failed and no assist way is left ("허용 후 다시 시도" counts as a way).
    public func canRetryWithoutAssist(_ job: JobRecord) -> Bool {
        job.state == .failed && assistExhausted[job.id] == job.generation && job.runMode == .full
            && !job.pendingPublish && job.publishedMediaPath == nil && !isFileDownload(job)
            && (connectionRecoveries[job.id]?.allowable.isEmpty ?? true)
    }

    /// The user's explicit choice: this job only is received directly. The global setting is not changed.
    public func retryJobWithoutAssist(jobId: String) {
        guard activeRuns[jobId] == nil, let index = jobs.firstIndex(where: { $0.id == jobId }),
              canRetryWithoutAssist(jobs[index]) else { return }
        let previous = jobTransportRoutes[jobId]
        // A plan bound to the assist session cannot be used directly: analyse again.
        if dependencyPlans[jobId] != nil {
            dependencyPlans[jobId] = nil
            jobs[index].availableFormats = []
        }
        assistPinnedJobs.remove(jobId)
        jobTransportRoutes[jobId] = .direct
        directChosenJobs[jobId] = .some(previous)
        restartJob(jobId: jobId)
    }

    /// A new user action follows the job's usual route again.
    private func clearAssistChoice(_ jobId: String) {
        assistPinnedJobs.remove(jobId)
        if let previous = directChosenJobs.removeValue(forKey: jobId) { jobTransportRoutes[jobId] = previous }
    }

    /// The referer an executor may receive. A job that used the login session sends the page referer only when the
    /// existing page-address validation accepts it (no credentials, token/session/auth paths or unknown queries);
    /// otherwise the referer is simply left out, the executor still runs. Other jobs keep their referer as before.
    private func executorReferer(for job: JobRecord) -> String? {
        guard let raw = job.pageReferer else { return nil }
        guard job.useLoginSession else { return raw }
        return validateSafeRetryPageURL(raw, fromBrowser: false, hasPageProvenance: true)
    }

    /// The existing engine procedure ended with a plain "cannot / not now" failure: hand over, once per job, to the
    /// executors in order (simple and universal first). Protection, login, TLS/proxy, cancel and verification outcomes
    /// never start it; the engine runs and their classification are untouched.
    private func startExecutorChain(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        let job = jobs[index]
        guard run.executor == nil, executorChains[job.id] == nil, run.restoreStateOnStop == nil,
              run.terminal == "error", !run.userStopped, !result.cancelled,
              result.groupClean, result.pipesDrained,
              executorAllowed(job), let url = URL(string: job.sourceURL) else { return false }
        let diag = run.terminalPayload["diag"] as? [String: Any]
        guard TechniqueExecutorChain.mayStart(
            code: run.terminalPayload["code"] as? String, category: diag?["category"] as? String,
            message: run.terminalPayload["message"] as? String, detail: run.terminalPayload["detail"] as? String,
            httpStatus: (diag?["httpStatus"] as? NSNumber)?.intValue) else { return false }
        let alreadyTried = kindRouteTried[job.id] ?? []
        let order = TechniqueExecutorChain.plan(for: url, available: TechniqueExecutorChain.availableExecutors())
            .filter { !alreadyTried.contains($0) }
        var chain = ExecutorChainState(order: order)
        guard let first = chain.advance() else { return false }
        captureFailureDiagnostics(index: index, run: run, result: result)
        StrategyTrace.emit(.executorChainStart)
        noteChange(index: index, run: run, to: DiagMethod(first), reason: .generalFailed)
        executorChains[job.id] = chain
        jobStrategies[job.id] = nil
        requeueForExecutor(index: index, message: "기본 방식으로 받지 못해 다른 받기 방식으로 자동 전환합니다: \(first.displayName)")
        return true
    }

    /// One executor ended: a temporary error or "cannot take it" moves to the next eligible executor; success,
    /// cancel, protection, login and verification outcomes end the chain (success is handled by the normal verified path).
    private func advanceExecutorChain(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        guard let id = run.executor, var chain = executorChains[run.jobId] else { return false }
        let decision = TechniqueExecutorChain.decide(terminal: run.terminal, payload: run.terminalPayload,
                                                     result: result, userStopped: run.userStopped)
        guard case .next(let why) = decision else {
            StrategyTrace.emit(.executorStop)
            executorChains[run.jobId] = nil
            kindRouteJobs.remove(run.jobId)
            return false
        }
        chain.notes.append("\(id.rawValue):\(why)")
        captureFailureDiagnostics(index: index, run: run, result: result)
        guard let next = chain.advance() else {
            if fallBackToGeneralProcedure(index: index, tried: chain.tried) { return true }
            // Every eligible executor was tried: end with an honest summary instead of the last executor's words alone.
            let tried = chain.tried.map { $0.displayName }.joined(separator: " → ")
            let last = run.terminalPayload["message"] as? String ?? "받지 못했습니다."
            run.terminalPayload["message"] = "자동으로 시도한 받기 방식(\(tried))으로도 받지 못했습니다. \(last)"
            run.terminal = run.terminal ?? "error"
            StrategyTrace.emit(.executorStop)
            executorChains[run.jobId] = nil
            return false
        }
        StrategyTrace.emit(.executorSwitch)
        noteChange(index: index, run: run, to: DiagMethod(next), reason: .executorFailed)
        executorChains[run.jobId] = chain
        requeueForExecutor(index: index, message: "다음 받기 방식으로 자동 전환합니다: \(next.displayName)")
        return true
    }

    private func requeueForExecutor(index: Int, message: String) {
        removeWorkDirectory(for: jobs[index])   // this attempt's own folder only; nothing from it is kept or published
        jobs[index].generation += 1
        jobs[index].workDirectory = nil
        jobs[index].manifest = nil
        jobs[index].state = .queued
        jobs[index].pendingDownload = true
        jobs[index].autoConfirm = false
        jobs[index].progressPercent = 0
        jobs[index].downloadedBytes = 0
        jobs[index].totalBytes = 0
        jobs[index].speed = 0
        jobs[index].eta = 0
        jobs[index].stateMessage = message
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    private func startExecutorRun(job: JobRecord, chain: ExecutorChainState) {
        guard let id = chain.current, activeRuns[job.id] == nil else { return }
        guard let dir = newWorkDirectory(job: job) else {
            noteStartFailure(job, method: DiagMethod(id), reason: .workDirectoryFailed)
            executorChains[job.id] = nil
            updateJob(job.id) { $0.state = .failed; $0.stateMessage = "작업 폴더를 만들 수 없습니다."; $0.pendingDownload = false }
            persistJobs()
            processQueue()
            return
        }
        updateJob(job.id) {
            $0.state = .downloading
            $0.stateMessage = inspectionRecovered[job.id] != nil
                ? "검사에서 문제가 확인된 결과를 버리고 \(id.displayName) 방식으로 다시 받는 중입니다..."
                : "자동 전환: \(id.displayName) 방식으로 받는 중입니다..."
            $0.progressPercent = 0
            $0.downloadedBytes = 0
            $0.totalBytes = 0
            $0.speed = 0
            $0.eta = 0
            $0.phase = "downloading"
            $0.workDirectory = dir.path
            $0.manifest = nil
            $0.updatedAt = Date()
        }
        let run = ActiveRun(jobId: job.id, generation: job.generation, kind: .download)
        run.executor = id
        run.diag.method = DiagMethod(id)
        activeRuns[job.id] = run
        noteAttempt(run, route: .direct)
        StrategyTrace.emit(id.applyTrace)
        persistJobs()

        guard let exe = TechniqueExecutorChain.executablePath(id) else {
            // The executable vanished between planning and start: this executor is simply unavailable (next one may run).
            var r = EngineTaskResult()
            r.spawnError = "받기 도구를 찾을 수 없습니다."
            r.groupClean = true
            r.pipesDrained = true
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.handleExit(run: run, result: r) } }
            return
        }
        let resources = Bundle.main.resourceURL
        let toolsDir = resources.map { $0.appendingPathComponent("EngineRuntime/_internal/tools").path }
            .flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        let engineDir = resources.map { $0.appendingPathComponent("EngineRuntime").path }
            .flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        let args = TechniqueExecutorChain.arguments(
            for: id, url: job.sourceURL, outDir: dir.path, jobId: job.id, generation: job.generation,
            maxHeight: job.requestedMaxHeight, referer: executorReferer(for: job), toolsDir: toolsDir, engineDir: engineDir)
        let jobId = job.id, generation = job.generation
        run.handle = EngineBridge.shared.launch(
            jobId: jobId, generation: generation, executable: exe, arguments: args,
            workingDirectory: dir.path,
            onLine: { [weak self] line in
                guard let data = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["jobID"] as? String) == jobId,
                      (json["generation"] as? NSNumber)?.intValue == generation else { return }
                let event = json["event"] as? String ?? ""
                let payload = json["payload"] as? [String: Any] ?? [:]
                DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.handleEngineEvent(run: run, event: event, payload: payload) } }
            },
            onExit: { [weak self] result in
                MainActor.assumeIsolated { self?.handleExit(run: run, result: result) }
            })
    }

    // MARK: Engine events (live display + remembering the terminal event only)

    /// Entry used by the engine closures and by tests. Late events from an older run/generation are dropped.
    @discardableResult
    func deliverEngineEvent(jobId: String, generation: Int, event: String, payload: [String: Any]) -> Bool {
        guard let run = activeRuns[jobId], run.generation == generation else { return false }
        return handleEngineEvent(run: run, event: event, payload: payload)
    }

    @discardableResult
    private func handleEngineEvent(run: ActiveRun, event: String, payload: [String: Any]) -> Bool {
        guard activeRuns[run.jobId] === run,
              let index = jobs.firstIndex(where: { $0.id == run.jobId && $0.generation == run.generation }) else { return false }
        if run.userStopped { return false }
        markEventTimes(run, event: event, payload: payload)
        captureEventDiagnostics(run: run, index: index, event: event, payload: payload)

        switch event {
        case "progress" where run.kind == .record:
            let phase = payload["phase"] as? String ?? jobs[index].phase
            jobs[index].phase = phase
            if phase == "verifying" {
                jobs[index].state = .verifying
            } else if phase == "converting" {
                // Post-capture MP4 remux/conversion of the verified recording (engine mp4.py).
                jobs[index].state = .processing
                if let p = (payload["percent"] as? NSNumber)?.doubleValue { jobs[index].progressPercent = p }
            } else if phase == "recording" && !run.gracefulFinish && jobs[index].state == .recording {
                if let s = (payload["recordedSeconds"] as? NSNumber)?.doubleValue { jobs[index].recordedSeconds = s }
                if let d = (payload["downloadedBytes"] as? NSNumber)?.int64Value { jobs[index].downloadedBytes = d }
                if let p = (payload["percent"] as? NSNumber)?.doubleValue { jobs[index].progressPercent = p }
            }
            if !run.gracefulFinish || phase == "verifying" || phase == "converting", let msg = payload["message"] as? String {
                jobs[index].stateMessage = redactPersistedText(msg)
            }

        case "progress":
            if run.kind == .download {
                let phase = payload["phase"] as? String ?? jobs[index].phase
                jobs[index].phase = phase
                if phase == "verifying" { jobs[index].state = .verifying }
                if phase == "converting" { jobs[index].state = .processing }   // final MP4 remux/conversion
                if let p = (payload["percent"] as? NSNumber)?.doubleValue { jobs[index].progressPercent = p }
                if let d = (payload["downloadedBytes"] as? NSNumber)?.int64Value { jobs[index].downloadedBytes = d }
                if let t = (payload["totalBytes"] as? NSNumber)?.int64Value { jobs[index].totalBytes = t }
                if let s = (payload["speed"] as? NSNumber)?.doubleValue { jobs[index].speed = s }
                if let e = (payload["eta"] as? NSNumber)?.doubleValue { jobs[index].eta = e }
            }
            if let msg = payload["message"] as? String { jobs[index].stateMessage = redactPersistedText(msg) }

        case "processing":
            if (run.kind == .download || run.kind == .record) && jobs[index].state != .verifying {
                jobs[index].state = .processing
                jobs[index].stateMessage = payload["message"] as? String ?? "오디오/비디오 병합 중..."
            }

        case "formatsExtracted":
            run.extractPayload = payload
            // Integrated run: the engine confirmed one single format before transferring; show it like an analysis result.
            if run.integrated && run.kind == .download { applyExtracted(payload, to: index) }

        case "integratedDelegate":
            // Not a terminal outcome: only the engine's hand-over before any transfer (decided at exit).
            if run.integrated && run.kind == .download { run.integratedDelegate = payload["reason"] as? String ?? "format" }

        case "extractCompleted", "selectionChanged", "verificationIncomplete", "verificationFailed", "error", "verified", "inspected":
            run.terminal = event
            run.terminalPayload = payload

        default:
            break
        }
        return true
    }

    private func recordUncleanProcess(_ handle: EngineTaskHandle?) {
        if queueBlockedReason != nil && queueBlockedReason != Self.engineCleanupBlockedMessage && priorNonCleanupBlocker == nil {
            priorNonCleanupBlocker = queueBlockedReason
        }
        queueBlockedReason = Self.engineCleanupBlockedMessage
        if let handle = handle, handle.processGroupId > 0 {
            uncleanProcessGroups[handle.processGroupId] = handle
        } else {
            hasUnresolvedUnknownCleanup = true
        }
    }

    // MARK: Process exit = the only place where outcomes are decided

    private func handleExit(run: ActiveRun, result: EngineTaskResult) {
        guard activeRuns[run.jobId] === run else { return }
        activeRuns.removeValue(forKey: run.jobId)

        if !result.groupClean {
            recordUncleanProcess(run.handle)
        }

        guard let index = jobs.firstIndex(where: { $0.id == run.jobId && $0.generation == run.generation }) else {
            persistJobs()
            processQueue()
            return
        }
        captureExitDiagnostics(run: run, index: index, result: result)

        if run.userStopped || (result.cancelled && !result.timedOut) {
            // pause/cancel already set the visible state; nothing may be promoted to success.
            persistJobs()
            processQueue()
            return
        }

        if let judged = run.inspectedRun, let judgedResult = run.inspectedResult {
            handleInspectionExit(index: index, run: run, result: result, judged: judged, judgedResult: judgedResult)
            return
        }

        // A timeout is never success (the killed group cannot pass `clean`); it falls through to failJob below.
        let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
        if run.kind == .download && run.integrated {
            if fallBackFromIntegrated(index: index, run: run, result: result, clean: clean) { return }
            jobs[index].autoConfirm = false   // one-shot, like the analysis completion that normally consumes it
        }
        switch run.kind {
        case .extract:
            if clean, run.terminal == "extractCompleted", let payload = run.extractPayload {
                let choiceNote = applyExtracted(payload, to: index)
                if let plan = captureDependencyPlan(from: payload, run: run) {
                    dependencyPlans[run.jobId] = plan
                } else {
                    dependencyPlans[run.jobId] = nil
                }
                jobs[index].state = .awaitingSelection
                jobs[index].stateMessage = jobs[index].isLive
                    ? "실시간 방송입니다. 녹화할 화질과 최대 녹화 시간을 고른 뒤 '녹화 시작'을 눌러 주세요."
                    : "다운로드할 화질과 자막을 선택해 주세요."
                // Every new link is analysed and then downloaded at once with the existing default selection
                // (best video + audio from `applyExtracted`). One-shot: the flag is consumed here, so selection
                // changes, retries and live recordings never inherit it. Live streams never start by themselves.
                let job = jobs[index]
                if job.autoConfirm {
                    jobs[index].autoConfirm = false
                    if job.isLive {
                        jobs[index].stateMessage = "실시간 방송입니다. 녹화할 화질과 최대 녹화 시간을 고른 뒤 '녹화 시작'을 눌러 주세요."
                    } else if !hasUsableSourceForStart(job) {
                        jobs[index].stateMessage = "원본 주소 재입력 필요: 보안을 위해 주소가 저장되지 않아 자동으로 받지 않았습니다."
                    } else if makeDownloadSpec(job: job, outputDir: "/") != nil {
                        resetAutoRecovery(job.id)
                        jobs[index].pendingDownload = true
                        jobs[index].runMode = .full
                        jobs[index].state = .queued
                        jobs[index].stateMessage = "다운로드 대기 중입니다." + (choiceNote.map { " " + $0 } ?? "")
                    } else {
                        jobs[index].stateMessage = "자동으로 받을 수 있는 화질이 없습니다. 화질을 직접 고른 뒤 '다운로드 시작'을 눌러 주세요."
                    }
                }
            } else {
                dependencyPlans[run.jobId] = nil
                if startFC2ResetRetry(index: index, run: run, result: result) { return }
                if isAutoSwitchAllowed(run: run, result: result),
                   var state = jobStrategies[run.jobId],
                   let next = DownloadStrategyRegistry.shared.nextAnalysisStrategy(
                       after: state.triedAnalysis,
                       supportsBrowserDiscovery: analysisCapabilities(for: jobs[index]).dedicatedBrowser,
                       stableAvailable: isStableRuntimeAvailable,
                       supportsPrimaryVideo: analysisCapabilities(for: jobs[index]).primaryVideo) {
                    StrategyTrace.emit(.switchAnalysis)
                    state.triedAnalysis.append(next)
                    state.currentAnalysis = next
                    jobStrategies[run.jobId] = state
                    captureFailureDiagnostics(index: index, run: run, result: result)
                    noteChange(index: index, run: run, to: DiagMethod(next), reason: .analysisFailed)
                    jobs[index].generation += 1
                    jobs[index].state = .queued
                    jobs[index].pendingDownload = false
                    jobs[index].stateMessage = "분석 방식 전환 중: \(next.displayName)..."
                    jobs[index].updatedAt = Date()
                    persistJobs()
                    processQueue()
                    return
                }
                if startExecutorChain(index: index, run: run, result: result) { return }
                if continueAssistAfterSilentExit(index: index, run: run, result: result) { return }
                if !isAutoSwitchAllowed(run: run, result: result) { StrategyTrace.emit(.stopBlocked) }
                jobStrategies[run.jobId] = nil
                failJob(index, run: run, result: result, defaultMessage: "영상 정보를 분석하지 못했습니다.")
            }

        case .download, .record:
            switch (run.terminal, clean) {
            case ("verified", true):
                // Every finished result of the engine and of every executor is judged once more by the common inspection
                // before it is accepted for saving (HanTool Engine's own results were inspected by itself already).
                if startInspection(index: index, run: run, result: result) { return }
                if run.kind == .download, run.executor != .hantool {
                    noteJob(.skip, index: index, stage: .download) { $0.method = .inspect; $0.reason = .methodUnavailable }
                }
                if finishVerified(index: index, run: run, result: result) { return }
            case ("selectionChanged", _) where run.kind == .record:
                captureFailureDiagnostics(index: index, run: run, result: result)
                // Live formats come and go: re-analyse instead of retrying a stale selection.
                jobs[index].state = .selectionChanged
                jobs[index].pendingDownload = false
                jobs[index].availableFormats = []
                jobs[index].stateMessage = redactPersistedText(run.terminalPayload["reason"] as? String ?? "방송 상태가 바뀌어 녹화하지 않았습니다.")
            case ("selectionChanged", _):
                captureFailureDiagnostics(index: index, run: run, result: result)
                jobs[index].state = .selectionChanged
                jobs[index].pendingDownload = false
                jobs[index].stateMessage = redactPersistedText(run.terminalPayload["reason"] as? String ?? "선택한 규격과 서버 응답이 달라져 다운로드를 차단했습니다.")
            case ("verificationIncomplete", _):
                captureFailureDiagnostics(index: index, run: run, result: result)
                jobs[index].state = .verificationIncomplete
                jobs[index].stateMessage = redactPersistedText(run.terminalPayload["reason"] as? String ?? "파일을 끝까지 검증하지 못해 저장하지 않았습니다.")
            case ("verificationFailed", _):
                captureFailureDiagnostics(index: index, run: run, result: result)
                jobs[index].state = .failed
                jobs[index].stateMessage = redactPersistedText(run.terminalPayload["reason"] as? String ?? "손상되었거나 영상이 아닌 파일이라 저장하지 않았습니다.")
            default:
                if run.executor != nil, advanceExecutorChain(index: index, run: run, result: result) { return }
                if startFC2ResetRetry(index: index, run: run, result: result) { return }
                if run.kind == .download && jobs[index].runMode == .full,
                   isAutoSwitchAllowed(run: run, result: result),
                   var state = jobStrategies[run.jobId],
                   let next = DownloadStrategyRegistry.shared.nextTransferStrategy(
                       after: state.triedTransfer,
                       stableAvailable: isFC2Job(jobs[index]) ? false : isStableRuntimeAvailable) {
                    StrategyTrace.emit(.switchTransfer)
                    state.triedTransfer.append(next)
                    state.currentTransfer = next
                    jobStrategies[run.jobId] = state
                    captureFailureDiagnostics(index: index, run: run, result: result)
                    noteChange(index: index, run: run, to: DiagMethod(next), reason: .transferFailed)
                    jobs[index].generation += 1
                    jobs[index].workDirectory = nil
                    jobs[index].state = .queued
                    jobs[index].pendingDownload = true
                    jobs[index].stateMessage = "전송 방식 전환 중: \(next.displayName)..."
                    jobs[index].updatedAt = Date()
                    persistJobs()
                    processQueue()
                    return
                }
                if run.kind == .download, run.executor == nil, startExecutorChain(index: index, run: run, result: result) { return }
                if continueAssistAfterSilentExit(index: index, run: run, result: result) { return }
                if run.kind == .download && !isAutoSwitchAllowed(run: run, result: result) { StrategyTrace.emit(.stopBlocked) }
                jobStrategies[run.jobId] = nil
                executorChains[run.jobId] = nil
                failJob(index, run: run, result: result,
                        defaultMessage: run.kind == .record ? "녹화에 실패했습니다." : "다운로드에 실패했습니다.")
            }
            if let restore = run.restoreStateOnStop, jobs[index].state != .selectionChanged,
               jobs[index].publishedMediaPath != nil {
                let msg = jobs[index].stateMessage
                jobs[index].state = restore
                jobs[index].stateMessage = "자막을 다시 받지 못했습니다: \(msg ?? "")"
                jobs[index].runMode = .full
            }

        case .publish:
            break
        }
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    // MARK: Common result inspection (HanTool Engine `--inspect-file`)

    /// A verified result is accepted for saving: remember what worked, then publish (exactly once). Returns true when the
    /// publish step was started (nothing may follow), false after the job was failed here.
    private func finishVerified(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        let verified = acceptVerified(index: index, payload: run.terminalPayload)
        if verified { StrategyTrace.emit(.flixmateFinalizeDone) }
        if verified, run.executor != nil { StrategyTrace.emit(.executorSuccess) }
        if verified, run.kind == .download && jobs[index].runMode == .full {
            let hostKey = initialPageHostOrURL(for: jobs[index])
            if let strat = jobStrategies[run.jobId] {
                DownloadStrategyRegistry.shared.recordAnalysisSuccess(
                    strat.currentAnalysis, for: hostKey, usesUserDefaults: config.usesUserDefaults)
                DownloadStrategyRegistry.shared.recordTransferSuccess(
                    strat.currentTransfer, for: hostKey, usesUserDefaults: config.usesUserDefaults)
                StrategyTrace.emit(.successMemoryRecorded)
            }
        }
        jobStrategies[run.jobId] = nil
        executorChains[run.jobId] = nil
        kindRouteJobs.remove(run.jobId)
        if verified {
            persistJobs()
            beginPublish(jobId: run.jobId)
            return true
        }
        inspectionRecovered[run.jobId] = nil
        failJob(index, run: run, result: result, defaultMessage: "엔진이 알려준 산출물 정보를 신뢰할 수 없어 저장하지 않았습니다.")
        return false
    }

    /// Starts the common inspection of the file a run just reported as verified. Applies to the engine and to every
    /// executor except HanTool Engine itself (it inspected its own result before reporting). The inspection only reads
    /// the file: nothing is downloaded, changed or published here. Returns false when it does not apply or cannot start
    /// (then the result goes on exactly as before: it was already verified by its own engine).
    private func startInspection(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        let job = jobs[index]
        guard run.kind == .download, run.inspectedRun == nil, run.executor != .hantool,
              job.runMode == .full, !job.isLive,
              let primary = run.terminalPayload["primary"] as? [String: Any], let path = primary["path"] as? String,
              let work = job.workDirectory,
              (try? Publisher.validateOwnedRegularFile(path: path, root: work)) != nil,
              let exe = TechniqueExecutorChain.executablePath(.hantool) else { return false }
        var args = ["--inspect-file", path, "--tail-check", "--job-id", job.id, "--generation", "\(job.generation)"]
        if let tools = Bundle.main.resourceURL.map({ $0.appendingPathComponent("EngineRuntime/_internal/tools").path }),
           FileManager.default.fileExists(atPath: tools) { args += ["--tools-dir", tools] }
        if job.requestedAudioOnly { args.append("--audio-only") }
        // A finished public HLS playlist knows how long the result must be: skipped fragments then cannot go unnoticed.
        // Assist jobs: the file is still inspected, but the playlist is not fetched outside the assist route.
        if !usesAssist(job), !job.useLoginSession, !job.urlWasRedacted, let url = URL(string: job.sourceURL),
           TechniqueExecutorChain.addressAllowed(url), TechniqueExecutorChain.addressKind(url) == .hls {
            args += ["--expect-playlist", job.sourceURL]
            if let r = job.pageReferer, let u = URL(string: r), u.scheme?.hasPrefix("http") == true { args += ["--referer", r] }
        }
        let inspection = ActiveRun(jobId: job.id, generation: job.generation, kind: .download)
        inspection.inspectedRun = run
        inspection.inspectedResult = result
        inspection.diag.method = .inspect
        activeRuns[job.id] = inspection
        noteAttempt(inspection, route: .local)
        StrategyTrace.emit(.inspectStart)
        jobs[index].state = .verifying
        jobs[index].phase = "verifying"
        jobs[index].stateMessage = "받은 영상을 저장하기 전에 끝까지 최종 검사하는 중입니다..."
        jobs[index].updatedAt = Date()
        persistJobs()
        let jobId = job.id, generation = job.generation
        inspection.handle = EngineBridge.shared.launch(
            jobId: jobId, generation: generation, executable: exe, arguments: args,
            workingDirectory: work, timeout: 900,
            onLine: { [weak self] line in
                guard let data = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["jobID"] as? String) == jobId,
                      (json["generation"] as? NSNumber)?.intValue == generation else { return }
                let event = json["event"] as? String ?? ""
                let payload = json["payload"] as? [String: Any] ?? [:]
                DispatchQueue.main.async { MainActor.assumeIsolated { _ = self?.handleEngineEvent(run: inspection, event: event, payload: payload) } }
            },
            onExit: { [weak self] result in
                MainActor.assumeIsolated { self?.handleExit(run: inspection, result: result) }
            })
        processQueue()
        return true
    }

    /// The inspection ended. Only a definite defect stops the result: `ok` and `unavailable` (tool missing, timeout,
    /// crash) let the already verified result go on unchanged. A defective result is never saved; it is requested again
    /// once through HanTool Engine when the address allows it, otherwise the job fails with the reason.
    private func handleInspectionExit(index: Int, run: ActiveRun, result: EngineTaskResult, judged: ActiveRun, judgedResult: EngineTaskResult) {
        let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
        guard result.groupClean, result.pipesDrained else {
            // A leftover inspection process is a cleanup problem exactly like an unclean engine run: the result is not saved.
            jobStrategies[run.jobId] = nil
            executorChains[run.jobId] = nil
            failJob(index, run: run, result: result, defaultMessage: "결과물 검사 프로세스를 정리하지 못해 저장하지 않았습니다.")
            jobs[index].updatedAt = Date()
            persistJobs()
            processQueue()
            return
        }
        var verdict = "unavailable"
        var findings: [[String: Any]] = []
        if clean, run.terminal == "inspected" {
            verdict = run.terminalPayload["verdict"] as? String ?? "unavailable"
            findings = run.terminalPayload["findings"] as? [[String: Any]] ?? []
        }
        guard verdict == "defect", !findings.isEmpty else {
            StrategyTrace.emit(verdict == "ok" ? .inspectOK : .inspectUnavailable)
            if finishVerified(index: index, run: judged, result: judgedResult) { return }
            jobs[index].updatedAt = Date()
            persistJobs()
            processQueue()
            return
        }

        StrategyTrace.emit(.inspectDefect)
        let reason = findings.prefix(2).compactMap { $0["message"] as? String }.joined(separator: " ")
        let safeReason = redactPersistedText(String(reason.prefix(240)))
        diagnostics.noteFailure(jobId: run.jobId, generation: run.generation, stage: .download, code: "inspection_defect", category: "verification",
                                httpStatus: nil, tuning: nil, context: diagnosticContext(index, run: judged), link: judged.diag) {
            $0.inspection = DiagInspection(payload: run.terminalPayload)
            $0.cause = DiagCause.classify(code: nil, httpStatus: nil, texts: findings.map { $0["message"] as? String })
        }
        let job = jobs[index]
        // A cut-off file (picture and sound frozen to the end) is what the source delivers: receiving it again would give the same file.
        let contentDefect = findings.contains { ($0["code"] as? String) == "frozen_silent_tail" }
        if inspectionRecovered[job.id] == nil, !contentDefect, judged.executor != .hantool, executorAllowed(job),
           let url = URL(string: job.sourceURL), [.file, .hls].contains(TechniqueExecutorChain.addressKind(url)),
           TechniqueExecutorChain.executablePath(.hantool) != nil {
            inspectionRecovered[job.id] = "받은 영상의 검사에서 문제가 확인되어 그 결과는 저장하지 않고, 복구 엔진으로 다시 받아 검증했습니다. (\(safeReason))"
            var chain = ExecutorChainState(order: [.hantool])
            chain.notes.append("inspection:" + ((findings.first?["code"] as? String) ?? "defect"))
            _ = chain.advance()
            executorChains[job.id] = chain
            jobStrategies[job.id] = nil
            StrategyTrace.emit(.inspectRecover)
            noteChange(index: index, run: judged, to: .execHantool, reason: .inspectionDefect)
            // The damaged result is dropped (its own work folder is removed by the requeue); nothing from it is kept or published.
            requeueForExecutor(index: index, message: "받은 영상을 검사했더니 문제가 있어 저장하지 않고 복구 엔진으로 다시 받습니다. \(safeReason)")
            return
        }
        if usesAssist(job), !contentDefect {
            if switchToNextAssistStrategy(index: index, kind: .download, from: judged, reason: .inspectionDefect) { return }
            assistExhausted[job.id] = jobs[index].generation
        }
        jobStrategies[job.id] = nil
        executorChains[job.id] = nil
        inspectionRecovered[job.id] = nil
        jobs[index].state = .failed
        jobs[index].stateMessage = "받은 영상을 검사했더니 문제가 있어 저장하지 않았습니다. \(safeReason)"
        jobs[index].pendingDownload = false
        jobs[index].autoConfirm = false
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    /// A plain "the server closed the connection" failure (connection reset) of the engine: typed network category,
    /// no HTTP status, no protection/login/TLS/proxy/cancel signal, and the engine's own words name a reset.
    /// Timeouts, refusals, DNS and everything else are NOT a plain reset. Pure: also checked in isolation.
    nonisolated static func isPlainConnectionReset(errorCode: String?, category: String?, httpStatus: Int?,
                                                   message: String?, detail: String?) -> Bool {
        guard ["extract_failed", "download_failed"].contains((errorCode ?? "").lowercased()),
              (category ?? "").lowercased() == "network", httpStatus == nil,
              !DownloadStrategyRegistry.hasBlockedFailureSignals(errorCode: errorCode, message: message,
                                                                 detail: detail, httpStatus: httpStatus) else { return false }
        let text = ((message ?? "") + " " + (detail ?? "")).lowercased()
        guard ["connection reset", "reset by peer", "econnreset"].contains(where: { text.contains($0) }) else { return false }
        let notPlain = ["timed out", "timeout", "refused", "unreachable", "name resolution", "nodename",
                        "certificate", "ssl", "tls", "proxy", "http error"]
        return !notPlain.contains(where: { text.contains($0) })
    }

    /// FC2 content web page only. A plain connection reset (FC2's edge drops some fresh connections) is retried a
    /// few times with growing delays on the SAME stage and strategy: the separated analysis -> transfer procedure,
    /// the user's selection, session/login settings and the strategy chain stay exactly as they were. Bounded per
    /// job and stage; cancel/pause/delete/user retry drop a waiting retry; a verified result is never retried.
    private func startFC2ResetRetry(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        let job = jobs[index]
        guard run.kind == .extract || run.kind == .download, run.restoreStateOnStop == nil,
              run.terminal == "error", !run.userStopped, !result.cancelled, !result.timedOut,
              result.terminatedBySignal == nil, result.spawnError == nil, result.readyHandshake,
              result.groupClean, result.pipesDrained,
              job.runMode == .full, !job.urlWasRedacted, !job.isLive, !job.fromBrowser,
              job.state != .cancelled, job.state != .paused, job.publishedMediaPath == nil, !job.pendingPublish,
              validateFC2ContentURL(job.sourceURL) != nil else { return false }
        // Connecting stage only: nothing was transferred yet (a mid-transfer failure keeps its normal handling).
        guard job.downloadedBytes == 0 else { return false }
        let diag = run.terminalPayload["diag"] as? [String: Any]
        guard Self.isPlainConnectionReset(
            errorCode: run.terminalPayload["code"] as? String,
            category: diag?["category"] as? String,
            httpStatus: (diag?["httpStatus"] as? NSNumber)?.intValue,
            message: run.terminalPayload["message"] as? String,
            detail: run.terminalPayload["detail"] as? String) else { return false }
        let stage = run.kind == .download ? "download" : "extract"
        let key = "\(job.id):\(stage)"
        let used = fc2ResetRetryCounts[key] ?? 0
        guard used < Self.fc2ResetRetryDelays.count else { return false }
        let delay = Self.fc2ResetRetryDelays[used]
        fc2ResetRetryCounts[key] = used + 1
        captureFailureDiagnostics(index: index, run: run, result: result)
        noteJob(.retry, index: index, stage: run.kind == .download ? .download : .extract) {
            $0.method = run.diag.method; $0.reason = .connectionReset; $0["count"] = used + 1
            $0["limit"] = Self.fc2ResetRetryDelays.count; $0["waitMs"] = Int(delay * 1000); $0["next"] = job.generation + 1
        }
        removeWorkDirectory(for: jobs[index])   // this attempt's own folder only (nothing was transferred)
        jobs[index].generation += 1
        jobs[index].workDirectory = nil
        jobs[index].state = .queued
        jobs[index].pendingDownload = (run.kind == .download)   // same stage again; selection fields untouched
        jobs[index].progressPercent = 0
        jobs[index].downloadedBytes = 0
        jobs[index].totalBytes = 0
        jobs[index].speed = 0
        jobs[index].eta = 0
        jobs[index].stateMessage = "FC2 서버가 연결을 끊어 \(Int(delay))초 뒤 자동으로 다시 시도합니다. "
            + "(\(run.kind == .download ? "전송" : "분석") 재시도 \(used + 1)/\(Self.fc2ResetRetryDelays.count))"
        jobs[index].updatedAt = Date()
        let generation = jobs[index].generation
        autoRecoveryWaiting[job.id] = generation
        persistJobs()
        debugFC2ResetRetryScheduled?(stage, used + 1, delay)
        let jobId = job.id
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.finishFC2ResetWait(jobId: jobId, generation: generation) }
        }
        return true
    }

    /// The delay passed: release the requeued job unless it was cancelled, paused, deleted, retried by the user or
    /// changed meanwhile (all of those drop `autoRecoveryWaiting` or the generation/state).
    private func finishFC2ResetWait(jobId: String, generation: Int) {
        guard autoRecoveryWaiting[jobId] == generation else { return }
        autoRecoveryWaiting[jobId] = nil
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].generation == generation,
              jobs[i].state == .queued else { return }
        jobs[i].stateMessage = jobs[i].pendingDownload ? "다운로드 대기 중입니다." : "분석 대기 중입니다."
        jobs[i].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    /// The integrated first path ended without a verified result. Only (a) the engine's own hand-over before any
    /// transfer, or (b) an ordinary transient error (same strict classification as every other auto-switch) moves on —
    /// once — to the separated analysis -> transfer procedure. Protection, auth, verification, cancel, selection and
    /// key/encryption outcomes never reach here as switchable: they stay terminal exactly as before.
    private func fallBackFromIntegrated(index: Int, run: ActiveRun, result: EngineTaskResult, clean: Bool) -> Bool {
        let delegated = clean && run.terminal == nil && run.integratedDelegate != nil && !result.timedOut
        guard delegated || isAutoSwitchAllowed(run: run, result: result) else { return false }
        StrategyTrace.emit(delegated ? .integratedDelegate : .integratedFallback)
        if !delegated { captureFailureDiagnostics(index: index, run: run, result: result) }
        noteChange(index: index, run: run, to: nil, reason: delegated ? .integratedDelegated : .integratedFailed)
        removeWorkDirectory(for: jobs[index])   // this attempt's own folder only; nothing from it is kept or reused
        jobStrategies[run.jobId] = nil           // the separated path rebuilds its own strategy state
        jobs[index].generation += 1
        jobs[index].workDirectory = nil
        jobs[index].availableFormats = []
        jobs[index].availableSubtitles = []
        jobs[index].selectedVideoFormatId = nil
        jobs[index].selectedAudioFormatId = nil
        jobs[index].state = .queued
        jobs[index].pendingDownload = false
        jobs[index].progressPercent = 0
        // A new attempt (e.g. integrated -> separated) must not show the previous attempt's numbers.
        jobs[index].downloadedBytes = 0
        jobs[index].totalBytes = 0
        jobs[index].speed = 0
        jobs[index].eta = 0
        jobs[index].stateMessage = "분석과 전송을 나누어 진행하는 방식으로 전환 중..."
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
        return true
    }

    // MARK: Diagnostic trace capture (whitelist fields only; see Diagnostics.swift)

    private func diagnosticStage(_ kind: RunKind) -> DiagStage? {
        switch kind {
        case .extract: return .extract
        case .download: return .download
        case .record: return .record
        case .publish: return .publish
        }
    }

    /// Publish stage: fixed phase/code/category only; the error's text, paths and manifest are never read.
    private func capturePublishPhase(run: ActiveRun, index: Int, phase: String) {
        guard jobs[index].generation == run.generation else { return }
        diagnostics.notePhase(jobId: run.jobId, generation: run.generation, stage: .publish, phase: phase,
                              context: diagnosticContext(index, run: run), link: run.diag)
    }

    private func capturePublishFailure(run: ActiveRun, index: Int, error: Error, freeMB: Int?) {
        guard jobs[index].generation == run.generation else { return }
        if case PublishError.cancelledBeforePublish = error {   // a cancellation is not a failure
            noteEnd(run, result: .cancelled, reason: run.diag.stopReason)
            return
        }
        let (cause, code_) = Self.publishCause(error)
        noteEnd(run, result: .failed, cause: cause)
        let code = run.restoreStateOnStop != nil ? "subtitle_publish_failed" : "publish_failed"
        let category = error is CocoaError || error is POSIXError || error is PublishError ? "filesystem" : "other"
        diagnostics.noteFailure(jobId: run.jobId, generation: run.generation, stage: .publish, code: code,
                                category: category, httpStatus: nil, tuning: nil, context: diagnosticContext(index, run: run), link: run.diag) {
            $0.cause = cause
            var why = error.localizedDescription
            if case PublishError.copyFailed(let text) = error { why += " | " + text }
            if case PublishError.renameFailed(let text) = error { why += " | " + text }
            $0.message = DiagMask.message([why], hide: diagnosticHidden(index))
            $0["errno"] = code_
            $0["freeMB"] = freeMB
            $0["ms"] = DiagRunLink.ms(run.diag.launchedAt)
        }
    }

    /// Minimal facts of the current job: host of its address (URL.host only), extractor, protocol of the chosen format.
    /// `run` is the explicitly retained run (terminal paths clear `activeRun` first); it is used only when it belongs to
    /// this job and generation, otherwise the live `activeRun` is tried under the same check, else no snapshot.
    private func diagnosticContext(_ index: Int, run: ActiveRun? = nil) -> DiagContext {
        let job = jobs[index]
        let chosen = job.availableFormats.first { $0.formatId == job.selectedVideoFormatId }
            ?? job.availableFormats.first { $0.formatId == job.selectedAudioFormatId }
        let sourceHost = URL(string: job.sourceURL)?.host
        var context = DiagContext(host: sourceHost, extractor: job.extractor, proto: chosen?.protocolName)
        context.pageHost = job.pageHost ?? (job.fromBrowser ? nil : DiagSanitize.host(sourceHost))
        context.frameHost = job.frameHost
        func owned(_ r: ActiveRun?) -> ActiveRun? {
            guard let r = r, r.jobId == job.id, r.generation == job.generation else { return nil }
            return r
        }
        if let owner = owned(run) ?? owned(activeRuns[job.id]) {
            context.requested = owner.requestedContext
            context.attached = owner.attachedContext
        }
        return context
    }

    /// Phase and tuning-decision changes only (the store drops repeats); called after the job/generation guard.
    private func captureEventDiagnostics(run: ActiveRun, index: Int, event: String, payload: [String: Any]) {
        guard let stage = diagnosticStage(run.kind) else { return }
        switch event {
        case "progress":
            let context = diagnosticContext(index, run: run)
            if let phase = payload["phase"] as? String {
                diagnostics.notePhase(jobId: run.jobId, generation: run.generation, stage: stage, phase: phase, context: context, link: run.diag)
            }
            if let tuning = payload["tuning"] {
                diagnostics.noteTuning(jobId: run.jobId, generation: run.generation, stage: stage, tuning: tuning, context: context, link: run.diag)
            }
        case "processing":
            diagnostics.notePhase(jobId: run.jobId, generation: run.generation, stage: stage, phase: "processing",
                                  context: diagnosticContext(index, run: run), link: run.diag)
        case "diagnostic" where !run.diag.metricsNoted:
            guard let metrics = DiagMetrics(payload: payload) else { break }
            run.diag.metricsNoted = true
            run.diag.failedRequests = (metrics.json["requests"] as? [Any] ?? []).compactMap { DiagAddress(json: $0) }.filter { $0.role == "failed" }
            diagnostics.note(.metrics, jobId: run.jobId, generation: run.generation, stage: stage,
                             context: diagnosticContext(index, run: run), link: run.diag) { $0.metrics = metrics }
        case "inspected":
            guard let verdict = DiagInspection(payload: payload) else { break }
            diagnostics.note(.inspection, jobId: run.jobId, generation: run.generation, stage: stage,
                             context: diagnosticContext(index, run: run), link: run.diag) { $0.inspection = verdict }
        default:
            break
        }
    }

    private func captureExitDiagnostics(run: ActiveRun, index: Int, result: EngineTaskResult) {
        guard let stage = diagnosticStage(run.kind), !run.diag.outcomeNoted else { return }
        run.diag.outcomeNoted = true
        var context = diagnosticContext(index, run: run)
        if context.extractor == nil { context.extractor = run.extractPayload?["extractor"] as? String }
        diagnostics.noteOutcome(jobId: run.jobId, generation: run.generation, stage: stage, terminal: run.terminal,
                                result: result, context: context, link: run.diag) { d in
            let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
            let category = (run.terminalPayload["diag"] as? [String: Any])?["category"] as? String
            if run.userStopped || (result.cancelled && !result.timedOut) {
                d.result = run.diag.stopReason == .raceWon ? .lost : .cancelled
                d.reason = run.diag.stopReason
            } else if result.timedOut { d.result = .timeout }
            else if clean, ["extractCompleted", "verified", "inspected"].contains(run.terminal ?? "") { d.result = .success }
            else if clean, run.terminal == nil, run.integratedDelegate != nil { d.result = .delegated }
            else if category?.lowercased() == "drm" || run.terminalPayload["code"] as? String == "drm" { d.result = .protected }
            else { d.result = .failed }
            if d.result == .failed || d.result == .timeout || d.result == .protected { d.cause = diagnosticCause(run, result) }
            fillTimes(run, &d)
            fillRefusals(run, &d)
            if run.diag.cookiesAccepted != nil { run.diag.fillLogin(&d) }
            if run.terminal == "verified", let p = run.terminalPayload["primary"] as? [String: Any] {
                d.tracks = (Diag.bool(p["hasVideo"]) == true ? ["video"] : []) + (Diag.bool(p["hasAudio"]) == true ? ["audio"] : [])
                d["durationSec"] = (p["duration"] as? NSNumber).flatMap { $0.doubleValue.isFinite ? Int(max(0, min($0.doubleValue, 1e7))) : nil }
                d["sizeBytes"] = Diag.int(p["size"], 0...1_000_000_000_000_000)
            }
        }
    }

    /// Failure class from the engine's typed `diag`/`code`/`tuning` fields. message/detail are only matched against the
    /// fixed phrases of `DiagCause` (memory only); the text itself is never handed to the store.
    private func captureFailureDiagnostics(index: Int, run: ActiveRun, result: EngineTaskResult) {
        guard let stage = diagnosticStage(run.kind), !run.diag.failureNoted else { return }
        run.diag.failureNoted = true
        var code: String?
        var category: String
        var status: Any?
        var tuning: Any?
        if run.terminal == "error" {
            code = run.terminalPayload["code"] as? String
            let diag = run.terminalPayload["diag"] as? [String: Any]
            category = diag?["category"] as? String ?? "other"
            status = diag?["httpStatus"]
            tuning = run.terminalPayload["tuning"]
        } else if ["verificationFailed", "verificationIncomplete"].contains(run.terminal ?? "") {
            code = run.terminal
            category = "verification"
        } else if run.terminal == "selectionChanged" {
            code = run.terminal
            category = "other"
        } else if result.timedOut {
            category = "timeout"
        } else if result.spawnError != nil || result.terminatedBySignal != nil || !result.readyHandshake {
            category = "process"
        } else {
            category = "other"
        }
        var context = diagnosticContext(index, run: run)
        if let diag = run.terminalPayload["diag"] as? [String: Any] {
            if category == "http" { context.requestHost = DiagSanitize.dnsHost(diag["requestHost"] as? String) }
            context.httpEvidence = DiagHttpEvidence(json: diag)
        }
        // Only this run's own proxy client tag in the current helper generation (never the browser's or other jobs').
        // `activeRun` is already cleared by handleExit, so ownership is the run's job/generation against the current job.
        if jobs[index].id == run.jobId, jobs[index].generation == run.generation,
           connection.enabled, !run.proxyClient.isEmpty, connection.generation == run.helperGeneration,
           let refusal = connection.refusals(forClient: run.proxyClient).first {
            context.refusalHost = refusal.host
            context.refusalCode = DiagRefusalCode(rawValue: refusal.code)?.rawValue ?? DiagRefusalCode.other.rawValue
        }
        diagnostics.noteFailure(jobId: run.jobId, generation: run.generation, stage: stage, code: code, category: category,
                                httpStatus: status, tuning: tuning, context: context, link: run.diag) { d in
            d.cause = diagnosticCause(run, result)
            d["ms"] = DiagRunLink.ms(run.diag.launchedAt)
            fillRefusals(run, &d)
            let texts = diagnosticTexts(run, result)
            d.message = DiagMask.message(texts, hide: diagnosticHidden(index))
            d.addresses = Array(run.diag.failedRequests.prefix(3))
            let engineDiag = run.terminalPayload["diag"] as? [String: Any]
            if d.addresses.isEmpty, let raw = engineDiag?["rawURL"] as? String, var a = DiagAddress(url: raw, role: "failed") {
                a.status = Diag.int(status, 100...599)
                d.addresses = [a]
            }
            if d.addresses.isEmpty, let a = DiagAddress(hostOnly: (run.terminalPayload["diag"] as? [String: Any])?["requestHost"] as? String,
                                                        status: Diag.int(status, 100...599)) { d.addresses = [a] }
            run.diag.fillLogin(&d)
            d["atBytes"] = run.diag.lastBytes
            d["atPercent"] = run.diag.lastPercent
            d["fragment"] = DiagCause.number("fragment\\s+([0-9]{1,7})", in: texts, range: 0...10_000_000)
            d["retriesReported"] = DiagCause.number("giving up after ([0-9]{1,5}) retries", in: texts, range: 0...100_000)
            d["errno"] = DiagCause.number("errno ([0-9]{1,3})", in: texts, range: 1...255)
            if [.diskFull, .writeFailed, .ioError, .readOnlyVolume, .permissionDenied].contains(d.cause) || category == "filesystem" {
                d["freeMB"] = Self.diagnosticFreeMB(config.workRoot.path)
            }
        }
    }

    // MARK: Detail records (observation only: fixed vocabulary and numbers, nothing here decides anything)

    private func diagnosticTexts(_ run: ActiveRun, _ result: EngineTaskResult) -> [String?] {
        // The engine's uncut error sentence stays in memory only; the store gets it through `DiagMask` alone.
        let uncut = (run.terminalPayload["diag"] as? [String: Any])?["rawError"] as? String
        return [run.terminalPayload["message"] as? String, uncut ?? run.terminalPayload["detail"] as? String,
                run.terminalPayload["reason"] as? String, result.spawnError]
    }

    private func diagnosticCause(_ run: ActiveRun, _ result: EngineTaskResult) -> DiagCause? {
        if run.terminal == "verified" { return .resultUntrusted }
        if run.terminal != nil {
            let status = Diag.int((run.terminalPayload["diag"] as? [String: Any])?["httpStatus"], 100...599)
            return DiagCause.classify(code: run.terminalPayload["code"] as? String, httpStatus: status, texts: diagnosticTexts(run, result))
        }
        if result.timedOut { return .engineTimeout }
        if result.spawnError != nil { return DiagCause.classify(code: nil, httpStatus: nil, texts: [result.spawnError]) ?? .spawnFailed }
        if result.terminatedBySignal != nil { return .killedBySignal }
        if !result.groupClean || !result.pipesDrained { return .cleanupIncomplete }
        if !result.readyHandshake { return .handshakeMissing }
        return .abnormalExit
    }

    nonisolated private static func diagnosticFreeMB(_ path: String) -> Int? {
        ((try? FileManager.default.attributesOfFileSystem(forPath: path))?[.systemFreeSize] as? NSNumber).map { Int($0.int64Value / 1_048_576) }
    }

    /// Case of the publish error plus the system error number whose standard text it carries.
    nonisolated private static func publishCause(_ error: Error) -> (DiagCause?, Int?) {
        var text = ""
        var cause: DiagCause?
        switch error as? PublishError {
        case .sourceNotFound: cause = .publishSourceMissing
        case .unsafeSource: cause = .publishUnsafe
        case .destinationNotWritable: cause = .destinationNotWritable
        case .copyFailed(let why): cause = .publishCopyFailed; text = why
        case .renameFailed(let why): cause = .publishRenameFailed; text = why
        case .tooManyNameCollisions: cause = .tooManyNames
        case .cancelledBeforePublish, nil: break
        }
        let known: [Int32] = [ENOSPC, EDQUOT, EACCES, EPERM, EROFS, EIO, ENOENT, ENAMETOOLONG, EEXIST, EXDEV, ENOTSUP, EINVAL, ENOTDIR, ENXIO, ESTALE]
        var number = known.first { !text.isEmpty && text.contains(String(cString: strerror($0))) }
        if number == nil {
            let ns = error as NSError
            if let u = (ns.domain == NSPOSIXErrorDomain ? ns : ns.userInfo[NSUnderlyingErrorKey] as? NSError), u.domain == NSPOSIXErrorDomain {
                number = Int32(u.code)
            }
        }
        switch number {
        case ENOSPC, EDQUOT: cause = .diskFull
        case EROFS: cause = .readOnlyVolume
        case EACCES, EPERM: cause = .permissionDenied
        case EIO: cause = .ioError
        default: break
        }
        return (cause, number.map { Int($0) })
    }

    /// Titles and media ids never appear in a stored error sentence.
    private func diagnosticHidden(_ index: Int) -> [String] {
        let job = jobs[index]
        return [job.title, job.mediaId ?? ""].filter { !$0.isEmpty && !$0.contains("://") }
    }

    /// The address the built-in browser found (masked): host, known path words, query names, sign-in marks.
    private func noteFound(_ run: ActiveRun, url: URL) {
        guard let index = diagnosticIndex(run), let stage = diagnosticStage(run.kind),
              let address = DiagAddress(url: url.absoluteString, role: "found") else { return }
        diagnostics.note(.step, jobId: run.jobId, generation: run.generation, stage: stage,
                         context: diagnosticContext(index, run: run), link: run.diag) {
            $0.reason = .addressFound; $0.addresses = [address]
            $0["loginSession"] = jobs[index].useLoginSession ? 1 : 0
        }
    }

    private func markEventTimes(_ run: ActiveRun, event: String, payload: [String: Any]) {
        if let n = (payload["downloadedBytes"] as? NSNumber)?.int64Value, n > 0 { run.diag.lastBytes = Int(n) }
        if let p = (payload["percent"] as? NSNumber)?.doubleValue, p.isFinite, p >= 0, p <= 100 { run.diag.lastPercent = Int(p) }
        if event == "cookieResult" {
            run.diag.cookiesAccepted = Diag.int(payload["accepted"], 0...100_000)
            run.diag.cookiesRejected = Diag.int(payload["rejected"], 0...100_000)
        }
        guard run.diag.firstDataAt == nil else { return }
        if run.diag.firstEventAt == nil { run.diag.firstEventAt = Date() }
        if event == "formatsExtracted" || ((payload["downloadedBytes"] as? NSNumber)?.int64Value ?? 0) > 0 { run.diag.firstDataAt = Date() }
    }

    private func fillTimes(_ run: ActiveRun, _ d: inout DiagDetail) {
        guard let start = run.diag.launchedAt else { return }
        d["ms"] = DiagRunLink.ms(start)
        d["firstEventMs"] = run.diag.firstEventAt.flatMap { DiagRunLink.ms(start, $0) }
        d["firstDataMs"] = run.diag.firstDataAt.flatMap { DiagRunLink.ms(start, $0) }
    }

    /// Servers the connection assist refused for this very run (its own client tag in the same helper generation).
    private func fillRefusals(_ run: ActiveRun, _ d: inout DiagDetail) {
        guard !run.proxyClient.isEmpty, let helper = connectionManager(for: .assist), helper.generation == run.helperGeneration else { return }
        let refused = helper.refusals(forClient: run.proxyClient)
        d["refusedHosts"] = refused.count
        d.refusals = refused.prefix(8).compactMap { DiagRefusal(host: $0.host, code: $0.code, count: $0.count) }
        if refused.count > d.refusals.count { d["refusalsOmitted"] = refused.count - d.refusals.count }
    }

    private func diagnosticIndex(_ run: ActiveRun) -> Int? {
        jobs.firstIndex { $0.id == run.jobId && $0.generation == run.generation }
    }

    /// A record about the job itself (retry, change, stop …), not about one run.
    private func noteJob(_ kind: DiagKind, index: Int, stage: DiagStage, link: DiagRunLink? = nil, _ fill: (inout DiagDetail) -> Void = { _ in }) {
        diagnostics.note(kind, jobId: jobs[index].id, generation: jobs[index].generation, stage: stage,
                         context: diagnosticContext(index), link: link, fill)
    }

    private func noteChange(index: Int, run: ActiveRun, to next: DiagMethod?, reason: DiagReason) {
        noteJob(.change, index: index, stage: diagnosticStage(run.kind) ?? .extract) {
            $0.method = run.diag.method; $0.toMethod = next; $0.reason = reason; $0["next"] = jobs[index].generation + 1
        }
    }

    /// The run really starts now, on this route. A browser run that found an address goes on in the same run: one step.
    private func noteAttempt(_ run: ActiveRun, route: DiagRoute) {
        guard let index = diagnosticIndex(run), let stage = diagnosticStage(run.kind) else { return }
        if run.diag.launchedAt != nil {
            diagnostics.note(.step, jobId: run.jobId, generation: run.generation, stage: stage,
                             context: diagnosticContext(index, run: run), link: run.diag) {
                $0.reason = .addressFound; $0["ms"] = DiagRunLink.ms(run.diag.launchedAt)
            }
            return
        }
        let job = jobs[index]
        run.diag.route = route
        if route == .local { run.diag.routeReason = .localWork }
        else if run.executor != nil { run.diag.routeReason = .executorDirectOnly }
        else if run.forcedRoute == .direct { run.diag.routeReason = .assistChecksFailed }
        else if directChosenJobs[job.id] != nil { run.diag.routeReason = .userDirectChoice }
        else if route == .assist, let retryReason = jobDirectRetried[job.id], jobTransportRoutes[job.id] == .assist { run.diag.routeReason = retryReason }
        else if jobTransportRoutes[job.id] != nil || job.sourceRoute != nil { run.diag.routeReason = .jobRoute }
        else { run.diag.routeReason = .defaultSetting }
        run.diag.launchedAt = Date()
        diagnostics.note(.attempt, jobId: run.jobId, generation: run.generation, stage: stage,
                         context: diagnosticContext(index, run: run), link: run.diag) {
            $0["prepMs"] = DiagRunLink.ms(run.diag.createdAt); $0["parts"] = run.diag.parts
            run.diag.fillLogin(&$0)
            if let a = DiagAddress(url: job.sourceURL, role: "input") { $0.addresses = [a] }
        }
    }

    /// End of a run that has no engine process result (page observation, publishing).
    private func noteEnd(_ run: ActiveRun, result: DiagResult, reason: DiagReason? = nil, cause: DiagCause? = nil) {
        guard run.diag.launchedAt != nil, !run.diag.outcomeNoted, let index = diagnosticIndex(run),
              let stage = diagnosticStage(run.kind) else { return }
        run.diag.outcomeNoted = true
        diagnostics.note(.outcome, jobId: run.jobId, generation: run.generation, stage: stage,
                         context: diagnosticContext(index, run: run), link: run.diag) {
            $0.result = result; $0.reason = reason; $0.cause = cause
            fillTimes(run, &$0)
        }
    }

    /// The run ended before its engine started. When the page observation had already run, that part gets its end instead.
    private func noteAbort(_ run: ActiveRun) {
        guard !run.diag.outcomeNoted, let index = diagnosticIndex(run), let stage = diagnosticStage(run.kind) else { return }
        if run.diag.launchedAt != nil {
            noteEnd(run, result: run.userStopped ? .cancelled : .failed, reason: run.userStopped ? run.diag.stopReason : run.diag.abortReason)
            return
        }
        run.diag.outcomeNoted = true
        diagnostics.note(.abort, jobId: run.jobId, generation: run.generation, stage: stage,
                         context: diagnosticContext(index, run: run), link: run.diag) {
            $0.reason = run.userStopped ? run.diag.stopReason : run.diag.abortReason ?? .other
            $0["prepMs"] = DiagRunLink.ms(run.diag.createdAt)
            $0.message = DiagMask.message([run.diag.abortMessage], hide: diagnosticHidden(index))
            run.diag.fillLogin(&$0)
            if let a = DiagAddress(url: jobs[index].sourceURL, role: "input") { $0.addresses = [a] }
        }
    }

    private func noteStartFailure(_ job: JobRecord, method: DiagMethod?, reason: DiagReason) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        noteJob(.abort, index: index, stage: .download) {
            $0.method = method; $0.reason = reason
            if reason == .workDirectoryFailed { $0["freeMB"] = Self.diagnosticFreeMB(config.storeDirectory.path) }
        }
    }

    private func noteStop(index: Int, reason: DiagReason) {
        activeRuns[jobs[index].id]?.diag.stopReason = reason
        noteJob(.stop, index: index, stage: activeRuns[jobs[index].id].flatMap { diagnosticStage($0.kind) } ?? .extract) { $0.reason = reason }
    }

    private func noteResolverFailure(_ run: ActiveRun, error: Error) {
        guard let index = diagnosticIndex(run), !run.diag.failureNoted else { return }
        var cause: DiagCause?
        var cancelled = false
        switch error as? LinkMediaResolver.ResolverError {
        case .scriptUnavailable: cause = .scriptRuntime
        case .cancelled: cancelled = true
        case .timedOut: cause = .timedOut
        case .navigationFailed(let why): cause = DiagCause.classify(code: nil, httpStatus: nil, texts: [why]) ?? .pageLoadFailed
        case .noMediaFound: cause = .noVideoFound
        case .pageChanged: cause = .pageChanged
        case nil: break
        }
        noteEnd(run, result: cancelled ? .cancelled : cause == .timedOut ? .timeout : .failed, reason: cancelled ? run.diag.stopReason : nil, cause: cause)
        guard !cancelled else { return }
        run.diag.failureNoted = true
        diagnostics.noteFailure(jobId: run.jobId, generation: run.generation, stage: .extract, code: "resolver_failed",
                                category: cause == .timedOut ? "timeout" : "other", httpStatus: nil, tuning: nil,
                                context: diagnosticContext(index, run: run), link: run.diag) {
            $0.cause = cause; $0["ms"] = DiagRunLink.ms(run.diag.launchedAt)
            $0.message = DiagMask.message([error.localizedDescription], hide: diagnosticHidden(index))
        }
    }

    /// One probe of the parallel analysis ended (winner, failed, protected, or stopped because another one decided it).
    private func captureProbeExit(_ run: ActiveRun, result: EngineTaskResult) {
        guard let index = diagnosticIndex(run) else { return }
        captureExitDiagnostics(run: run, index: index, result: result)
        let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
        if !run.userStopped, !(clean && run.terminal == "extractCompleted") { captureFailureDiagnostics(index: index, run: run, result: result) }
    }

    private func noteNotStarted(_ race: AnalysisRace, reason: DiagReason) {
        guard let index = diagnosticIndex(race.parent) else { return }
        for strategy in race.pending {
            race.notRun += 1
            noteJob(.skip, index: index, stage: .extract) {
                $0.method = DiagMethod(strategy); $0.route = race.route == .assist ? .assist : .direct; $0.reason = reason
            }
        }
    }

    /// Settled round of the parallel analysis (one record per route).
    private func noteRace(_ race: AnalysisRace, index: Int) {
        let failed = race.failed.count + (race.protected == nil ? 0 : 1)
        noteJob(.race, index: index, stage: .extract) {
            $0.method = race.winner?.run.diag.method
            $0.route = race.route == .assist ? .assist : .direct
            $0.reason = race.winner != nil ? .raceWon : race.protected != nil ? .raceProtected : race.unclean ? .raceCleanup : nil
            $0["started"] = race.started; $0["failed"] = failed; $0["notRun"] = race.notRun
            $0["cancelled"] = max(0, race.started - failed - (race.winner == nil ? 0 : 1))
        }
        race.started = 0
        race.notRun = 0
    }

    private func noteFileDownloadCancelled(index: Int, reason: DiagReason) {
        let link = fileDownloadLinks.removeValue(forKey: jobs[index].id)
        noteJob(.outcome, index: index, stage: .download, link: link) {
            $0.result = .cancelled; $0.reason = reason; $0["ms"] = DiagRunLink.ms(link?.launchedAt)
        }
    }

    private func noteFileDownloadEnd(index: Int, error: String?) {
        let job = jobs[index]
        let link = fileDownloadLinks.removeValue(forKey: job.id)
        let raw = fileDownloadErrors.removeValue(forKey: job.id).map { $0 as NSError }
        let ms = DiagRunLink.ms(link?.launchedAt)
        guard let error = error else {
            noteJob(.outcome, index: index, stage: .download, link: link) { $0.result = .success; $0["ms"] = ms }
            return
        }
        var cause = DiagCause.classify(code: nil, httpStatus: nil, texts: [error])
        if error.contains("저장하지 못했습니다. 완성된 파일은") { cause = .publishRenameFailed }
        if error.contains("끝까지 검사하지 못해") { cause = .inspectionIncomplete }
        let byNumber: [Int: DiagCause] = [NSURLErrorTimedOut: .timedOut, NSURLErrorCannotFindHost: .dnsFailed, NSURLErrorDNSLookupFailed: .dnsFailed,
                                          NSURLErrorCannotConnectToHost: .unreachable, NSURLErrorNotConnectedToInternet: .unreachable,
                                          NSURLErrorNetworkConnectionLost: .brokenEarly, NSURLErrorSecureConnectionFailed: .tlsFailed,
                                          NSURLErrorServerCertificateUntrusted: .tlsCertificate, NSURLErrorCannotWriteToFile: .writeFailed]
        if let raw = raw, raw.domain == NSURLErrorDomain, let known = byNumber[raw.code] { cause = known }
        noteJob(.outcome, index: index, stage: .download, link: link) { $0.result = .failed; $0.cause = cause; $0["ms"] = ms }
        diagnostics.noteFailure(jobId: job.id, generation: job.generation, stage: .download, code: "file_download_failed",
                                category: raw?.domain == NSURLErrorDomain ? "network" : "other", httpStatus: nil, tuning: nil,
                                context: diagnosticContext(index), link: link) {
            $0.cause = cause; $0["ms"] = ms
            if let raw = raw, raw.domain == NSURLErrorDomain { $0["urlError"] = abs(raw.code) }
            $0.message = DiagMask.message([error, raw?.localizedDescription], hide: diagnosticHidden(index))
            let failing = (raw?.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString
            if var a = DiagAddress(url: failing ?? job.sourceURL, role: failing == nil ? "input" : "failed") {
                if let raw = raw, raw.domain == NSURLErrorDomain { a.urlError = abs(raw.code) }
                $0.addresses = [a]
            }
        }
    }

    /// Local check of a page-started file download: verdict and the tool's own end.
    func noteDirectCheck(jobId: String, inspected: [String: Any]?, metrics: [String: Any]?) {
        guard let index = jobs.firstIndex(where: { $0.id == jobId }) else { return }
        let link = fileDownloadLinks[jobId]
        if let verdict = DiagInspection(payload: inspected) { noteJob(.inspection, index: index, stage: .download, link: link) { $0.inspection = verdict } }
        if let m = DiagMetrics(payload: metrics) { noteJob(.metrics, index: index, stage: .download, link: link) { $0.metrics = m } }
    }

    // MARK: Diagnostic export (user-initiated, read-only, nothing is sent anywhere)

    /// '진단 로그 내보내기': versions come from the cached health or one local check, then the user picks a ZIP
    /// destination in a non-blocking save panel. Running downloads are not touched.
    /// When `jobId` is provided, exports only the selected job's diagnostics.
    public func exportDiagnostics(jobId: String? = nil) {
        guard !diagnosticsExportBusy else { return }
        let targetJobId = jobId
        if let tid = targetJobId {
            guard jobs.contains(where: { $0.id == tid }) else { return }
        }
        diagnosticsExportBusy = true
        if engineHealth.checked {
            presentDiagnosticsSavePanel(health: engineHealth, jobId: targetJobId)
            return
        }
        EngineBridge.shared.checkHealth { [weak self] status in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                self.engineHealth = status
                if let tid = targetJobId, !self.jobs.contains(where: { $0.id == tid }) {
                    self.diagnosticsExportBusy = false
                    return
                }
                self.presentDiagnosticsSavePanel(health: status, jobId: targetJobId)
            }
        }
    }

    /// '분석용 복사': copies a compact, chat-pasteable summary to the clipboard. Nothing leaves the app;
    /// the ZIP export ('로그 저장') stays the complete record. Uses cached engine health when available.
    public func copyDiagnosticsSummary(jobId: String? = nil) {
        guard !diagnosticsExportBusy else { return }
        let targetJobId = jobId
        if let tid = targetJobId {
            guard jobs.contains(where: { $0.id == tid }) else { return }
        }
        let allEvents = diagnostics.snapshot()
        let events: [DiagEvent]
        let connectionFailures: [ConnectionManager.BlockedHost]
        if let tid = targetJobId {
            connectionFailures = []
            if let job = jobs.first(where: { $0.id == tid }),
               let traceId = diagnostics.traceJobId(jobId: job.id, generation: job.generation) {
                // Same filtering as the ZIP export: every generation of the selected job.
                events = allEvents.filter { $0.job == traceId }
            } else {
                events = []
            }
        } else {
            connectionFailures = Array(connection.blocked)
            events = allEvents
        }
        let queue = captureQueueSnapshot(events: events, jobId: targetJobId)
        let text = DiagnosticsExporter.summaryText(
            health: engineHealth, connectionHelp: connection.enabled,
            runtimeMode: EngineBridge.shared.runtimeModeName,
            events: events, queue: queue, connectionFailures: connectionFailures)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(text, forType: .string) {
            setDropFeedback("분석용 요약을 클립보드에 복사했습니다. 메신저나 채팅창에 붙여넣기 하세요.")
        } else {
            setDropFeedback("클립보드 복사에 실패했습니다. 다시 시도해 주세요.")
        }
    }

    private func presentDiagnosticsSavePanel(health: EngineHealthStatus, jobId: String? = nil) {
        let targetJobId = jobId
        if let tid = targetJobId, !jobs.contains(where: { $0.id == tid }) {
            diagnosticsExportBusy = false
            return
        }
        let panel = NSSavePanel()
        panel.title = "로그 저장"
        if targetJobId != nil {
            panel.message = "선택한 작업의 상태와 최근 진단 기록, 안전하게 보관할 수 있는 공개 페이지 참조를 ZIP으로 저장합니다. 영상·제목·쿠키·비밀번호는 포함하지 않으며, 어디로도 자동 전송하지 않습니다."
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd-HHmmss"
            panel.nameFieldStringValue = "HTD-job-diagnostics-\(f.string(from: Date())).zip"
        } else {
            panel.message = "현재 작업 상태와 최근 진단 기록, 안전하게 보관할 수 있는 공개 페이지 참조를 ZIP으로 저장합니다. 영상·제목·쿠키·비밀번호는 포함하지 않으며, 어디로도 자동 전송하지 않습니다."
            panel.nameFieldStringValue = DiagnosticsExporter.suggestedFileName()
        }
        panel.prompt = "저장"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                guard response == .OK, let url = panel.url else {
                    self.diagnosticsExportBusy = false
                    return
                }
                if let tid = targetJobId, !self.jobs.contains(where: { $0.id == tid }) {
                    self.diagnosticsExportBusy = false
                    return
                }
                self.writeDiagnosticsZip(to: url, health: health, jobId: targetJobId)
            }
        }
    }

    private func writeDiagnosticsZip(to url: URL, health: EngineHealthStatus, jobId: String? = nil) {
        let targetJobId = jobId
        if let tid = targetJobId, !jobs.contains(where: { $0.id == tid }) {
            diagnosticsExportBusy = false
            return
        }

        let allEvents = diagnostics.snapshot()
        let events: [DiagEvent]
        let connectionFailures: [ConnectionManager.BlockedHost]

        if let tid = targetJobId {
            connectionFailures = []
            if let job = jobs.first(where: { $0.id == tid }),
               let traceId = diagnostics.traceJobId(jobId: job.id, generation: job.generation) {
                // Every generation of the job, also those of earlier app launches.
                events = allEvents.filter { $0.job == traceId }
            } else {
                events = []
            }
        } else {
            connectionFailures = Array(connection.blocked)
            events = allEvents
        }

        let queueSnapshot = captureQueueSnapshot(events: events, jobId: targetJobId)
        let trace = DiagnosticsExporter.traceData(events)
        let detail = DiagnosticsDetailSummary(events: events, all: allEvents, losses: diagnostics.currentLosses())
        let report = DiagnosticsExporter.reportData(events, queue: queueSnapshot, detail: detail)
        let manifest = DiagnosticsExporter.manifestData(
            health: health, connectionHelp: connection.enabled,
            runtimeMode: EngineBridge.shared.runtimeModeName, eventCount: events.count,
            queue: queueSnapshot, connectionFailures: connectionFailures, detail: detail)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ok = DiagnosticsExporter.writeZip(manifest: manifest, trace: trace, report: report, destination: url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.diagnosticsExportBusy = false
                    self?.setDropFeedback(ok ? "진단 로그를 ZIP 파일로 저장했습니다." : "진단 로그를 저장하지 못했습니다. 다른 위치를 골라 다시 시도해 주세요.")
                }
            }
        }
    }

    @MainActor
    func captureQueueSnapshot(events: [DiagEvent], jobId: String? = nil) -> DiagnosticsQueueSnapshot {
        let total: Int
        let included: Int
        let truncated: Int
        let slice: [JobRecord]

        if let targetId = jobId {
            if let targetJob = jobs.first(where: { $0.id == targetId }) {
                total = 1
                included = 1
                truncated = 0
                slice = [targetJob]
            } else {
                total = 0
                included = 0
                truncated = 0
                slice = []
            }
        } else {
            total = jobs.count
            let cap = DiagnosticsQueueSnapshot.maxSnapshotRows
            // Newest records first: the list order puts new downloads at the bottom, the cap still keeps the newest.
            slice = Array(jobs.sorted { $0.createdAt > $1.createdAt }.prefix(cap))
            included = slice.count
            truncated = max(0, total - included)
        }

        var latestFailuresByTraceJobId: [String: DiagEvent] = [:]
        for e in events where e.kind == .failure {
            latestFailuresByTraceJobId[e.job] = e
        }

        var items: [DiagnosticsQueueItem] = []
        items.reserveCapacity(included)

        for job in slice {
            let traceId = diagnostics.traceJobId(jobId: job.id, generation: job.generation)
            let traceLinked = (traceId != nil)
            let failureEvent = traceId.flatMap { latestFailuresByTraceJobId[$0] }

            let chosenVideo = job.availableFormats.first { $0.formatId == job.selectedVideoFormatId }
            let chosenAudio = job.availableFormats.first { $0.formatId == job.selectedAudioFormatId }
            var formatIds: [String] = []
            if let vid = chosenVideo?.formatId, let s = DiagSanitize.formatId(vid) { formatIds.append(s) }
            if let aid = chosenAudio?.formatId, let s = DiagSanitize.formatId(aid), !formatIds.contains(s) { formatIds.append(s) }

            let chosenFormat = chosenVideo ?? chosenAudio
            let rawExt = chosenFormat?.ext.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let safeExt: String? = {
                guard let e = rawExt, !e.isEmpty, e.count <= 10,
                      e.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") }) else { return nil }
                return e
            }()

            let safeProto = DiagSanitize.proto(chosenFormat?.protocolName)?.rawValue
            let safeRes: String? = {
                guard let f = chosenFormat else { return nil }
                if let h = f.height, (1...65536).contains(h) {
                    if let w = f.width, (1...65536).contains(w) { return "\(w)x\(h)" }
                    return "\(h)p"
                }
                return f.isAudioOnly ? "오디오 전용" : nil
            }()

            let sourceHost = URL(string: job.sourceURL)?.host
            let safeSourceHost = DiagSanitize.dnsHost(sourceHost)
            let safePageHost = DiagSanitize.dnsHost(job.pageHost)
            let safeFrameHost = DiagSanitize.dnsHost(job.frameHost)

            let safeBrowserPage = (job.browserPageReference ?? job.retryPageURL).flatMap {
                validateSafeRetryPageURL($0, fromBrowser: false, hasPageProvenance: true)
            }

            let isPendingRetry = autoRecoveryWaiting[job.id] == job.generation

            let item = DiagnosticsQueueItem(
                jobId: UUID(uuidString: job.id)?.uuidString.lowercased(),
                frameHost: safeFrameHost,
                id: traceId,
                traceLinked: traceLinked,
                state: job.state.rawValue,
                generation: max(0, min(job.generation, 9999)),
                sourceHost: safeSourceHost,
                pageHost: safePageHost,
                fromBrowser: job.fromBrowser,
                safeBrowserPageReference: safeBrowserPage,
                extractor: DiagSanitize.extractor(job.extractor),
                selectedFormatIds: formatIds,
                ext: safeExt,
                protocolName: safeProto,
                resolution: safeRes,
                filesize: job.totalBytes > 0 ? job.totalBytes : (chosenFormat?.filesize.flatMap { $0 > 0 ? $0 : nil }),
                progressPercent: job.progressPercent.isFinite ? max(0, min(job.progressPercent, 100)) : nil,
                speedBytesPerSec: job.speed.isFinite && job.speed >= 0 ? min(job.speed, 1e12) : nil,
                downloadedBytes: max(0, job.downloadedBytes),
                totalBytes: max(0, job.totalBytes),
                isLive: job.isLive,
                recordLimitSeconds: job.isLive ? max(60, min(job.recordLimitSeconds, 43200)) : nil,
                pendingDownload: job.pendingDownload,
                pendingPublish: job.pendingPublish,
                pendingRetry: isPendingRetry,
                helperEnabled: connection.enabled,
                latestFailureHttpStatus: failureEvent?.httpStatus,
                latestFailureCategory: failureEvent?.errorCategory?.rawValue,
                latestFailureCode: failureEvent?.errorCode,
                latestFailureStage: failureEvent?.httpEvidence?.failureStage?.rawValue ?? failureEvent?.stage.rawValue,
                latestHttpEvidence: failureEvent?.httpEvidence.map { DiagHttpEvidenceSummary(evidence: $0) }
            )
            items.append(item)
        }

        return DiagnosticsQueueSnapshot(
            totalCount: total,
            includedCount: included,
            truncatedCount: truncated,
            isTruncated: truncated > 0,
            items: items
        )
    }

    private func failJob(_ index: Int, run: ActiveRun, result: EngineTaskResult, defaultMessage: String) {
        captureFailureDiagnostics(index: index, run: run, result: result)
        var message = defaultMessage
        if run.terminal == "error", let m = run.terminalPayload["message"] as? String {
            message = m
            if let detail = run.terminalPayload["detail"] as? String, !detail.isEmpty { message += " (\(detail))" }
        } else if let spawn = result.spawnError {
            message = spawn
        } else if result.timedOut {
            message = "엔진 응답 시간이 초과되었습니다."
        } else if let sig = result.terminatedBySignal {
            message = "엔진이 신호 \(sig)로 종료되었습니다."
        } else if !result.readyHandshake && result.exitCode != nil {
            message = "엔진 프로세스 소유권 확인에 실패했습니다."
        } else if let code = result.exitCode, code != 0 {
            message = defaultMessage + " (엔진 종료 코드 \(code))"
        } else if !result.groupClean {
            message = "엔진 하위 프로세스를 정리하지 못했습니다."
        }
        let engineMessage = message
        // Proxy refusals of THIS run (its own client tag) are reported separately from site/login errors and kept
        // for "허용 후 다시 시도" (hostnames and reason codes only, no paths or secrets).
        connectionRecoveries[run.jobId] = nil
        if connection.enabled, !run.proxyClient.isEmpty, connection.generation == run.helperGeneration {
            let refused = connection.refusals(forClient: run.proxyClient)
            if !refused.isEmpty {
                let allowable = refused.filter { $0.canAllow }.map { $0.host }
                let others = refused.filter { !$0.canAllow }.prefix(4).map {
                    ConnectionRecovery.Refusal(host: $0.host, code: $0.code, reason: $0.reason)
                }
                connectionRecoveries[run.jobId] = ConnectionRecovery(
                    generation: run.generation, helperGeneration: run.helperGeneration,
                    allowable: Array(allowable.prefix(Self.recoveryHostLimit)),
                    omitted: max(0, allowable.count - Self.recoveryHostLimit), others: Array(others))
                // The user authorized allowing the extra servers a download needs: try that first, within bounds.
                if startAutoRecovery(index: index, run: run, result: result, refused: refused) { return }
                let hosts = refused.prefix(4).map { $0.host }.joined(separator: ", ")
                let matchingRec = connectionRecoveries[run.jobId]
                let isOwned = matchingRec?.generation == run.generation && matchingRec?.helperGeneration == run.helperGeneration
                var explanations: [String] = []
                if isOwned, let prob = matchingRec?.problem, !prob.isEmpty {
                    explanations.append(prob)
                }
                if isOwned, let otherRefusals = matchingRec?.others, !otherRefusals.isEmpty {
                    let keyOthers = otherRefusals.prefix(2).map { "\($0.host) (\($0.reason))" }.joined(separator: ", ")
                    explanations.append("허용 불가 연결: \(keyOthers)")
                }
                let why = explanations.isEmpty ? "" : " (" + explanations.joined(separator: " / ") + ")"
                message = "HTTPS 연결 도움이 이 작업의 연결을 막았습니다: \(hosts).\(why) (엔진 메시지: \(engineMessage))"
            }
        }
        if startDirectFallbackRetry(index: index, run: run, result: result) { return }
        // Only after the engine really ran over assist and ended cleanly; protected content is not a connection matter.
        if usesAssist(jobs[index]), !run.proxyClient.isEmpty, !run.userStopped,
           result.groupClean, result.pipesDrained,
           ((run.terminalPayload["diag"] as? [String: Any])?["category"] as? String)?.lowercased() != "drm",
           run.terminalPayload["code"] as? String != "drm",
           run.terminalPayload["code"] as? String != "browser_required" {
            assistExhausted[run.jobId] = jobs[index].generation
        }
        if run.kind == .extract, jobs[index].browserPageReference != nil {
            message += " ('페이지 열기'로 페이지에서 다시 선택해 보세요.)"
        }
        jobs[index].state = .failed
        jobs[index].stateMessage = redactPersistedText(message)
        jobs[index].pendingDownload = false
        jobs[index].autoConfirm = false
    }

    private func startDirectFallbackRetry(index: Int, run: ActiveRun, result: EngineTaskResult) -> Bool {
        let job = jobs[index]
        guard run.kind != .publish, run.restoreStateOnStop == nil, run.executor == nil,
              !run.userStopped, !job.urlWasRedacted,
              (!result.cancelled || result.timedOut),
              result.terminatedBySignal == nil,
              run.proxyClient.isEmpty,
              jobDirectRetried[job.id] == nil,
              directChosenJobs[job.id] == nil else {
            return false
        }
        let isTimeout = result.timedOut
        let detail = (run.terminalPayload["detail"] as? String ?? "").lowercased()
        let msg = (run.terminalPayload["message"] as? String ?? "").lowercased()
        let combined = msg + " " + detail
        let resetMarkers = ["connection reset", "reset by peer", "econnreset", "connection refused", "network unreachable", "network is unreachable", "timed out", "timeout"]
        let isTimeoutOrReset = isTimeout || resetMarkers.contains(where: { combined.contains($0) })

        // Every ordinary direct failure now offers the assist path once; only things the other path cannot fix
        // (DRM, login/cookie problems) are excluded.
        let diag = run.terminalPayload["diag"] as? [String: Any]
        if (run.terminalPayload["code"] as? String)?.lowercased() == "drm"
            || ((diag?["category"] as? String)?.lowercased() == "drm") { return false }
        if DownloadStrategyRegistry.hasBlockedFailureSignals(
            errorCode: run.terminalPayload["code"] as? String,
            message: run.terminalPayload["message"] as? String,
            detail: run.terminalPayload["detail"] as? String,
            httpStatus: (diag?["httpStatus"] as? NSNumber)?.intValue) {
            return false
        }
        let authMarkers = ["http error 401", "http error 403", "http error 407", "login", "log in", "sign in", "sign-in", "cookie", "authenticat", "password", "private video", "members-only", "premium"]
        if authMarkers.contains(where: { combined.contains($0) }) { return false }

        let reason: DiagReason = isTimeoutOrReset ? .directTimeoutOrReset : .directFailure
        jobDirectRetried[job.id] = reason
        jobTransportRoutes[job.id] = .assist
        let hadAutoConfirm = job.autoConfirm
        noteJob(.retry, index: index, stage: diagnosticStage(run.kind) ?? .extract) {
            $0.method = run.diag.method; $0.route = .assist; $0.reason = reason
            $0["count"] = 1; $0["limit"] = 1; $0["next"] = job.generation + 1
        }
        requeueForRetry(index)
        if hadAutoConfirm {
            jobs[index].autoConfirm = true
        }
        jobs[index].stateMessage = isTimeoutOrReset
            ? "직접 연결 응답 시간 초과 또는 재설정으로 HTTPS 연결 도움으로 자동 재시도 중입니다."
            : "직접 연결이 실패해 HTTPS 연결 도움으로 자동 재시도 중입니다."
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
        return true
    }

    private func acceptVerified(index: Int, payload: [String: Any]) -> Bool {
        var manifest = jobs[index].runMode == .subtitlesOnly ? (jobs[index].manifest ?? OutputManifest()) : OutputManifest()
        manifest.subtitleFiles = []
        if jobs[index].runMode == .full {
            guard let primary = payload["primary"] as? [String: Any],
                  let path = primary["path"] as? String,
                  let work = jobs[index].workDirectory,
                  let size = try? Publisher.validateOwnedRegularFile(path: path, root: work),
                  size == (primary["size"] as? NSNumber)?.int64Value else { return false }
            manifest.primaryMediaFile = path
            manifest.primarySize = size
            manifest.formatName = primary["format"] as? String
            manifest.duration = (primary["duration"] as? NSNumber)?.doubleValue
            manifest.width = (primary["width"] as? NSNumber)?.intValue
            manifest.height = (primary["height"] as? NSNumber)?.intValue
            manifest.vcodec = primary["vcodec"] as? String
            manifest.acodec = primary["acodec"] as? String
            manifest.completeness = primary["completeness"] as? String
            if let rec = payload["recording"] as? [String: Any] {
                manifest.isRecording = true
                manifest.recordedSeconds = (rec["seconds"] as? NSNumber)?.doubleValue
                manifest.recordingEndReason = rec["endReason"] as? String
            }
        }
        guard let work = jobs[index].workDirectory else { return false }
        for s in payload["subtitles"] as? [[String: Any]] ?? [] {
            guard let path = s["path"] as? String, let lang = s["lang"] as? String,
                  let size = try? Publisher.validateOwnedRegularFile(path: path, root: work) else { continue }
            manifest.subtitleFiles.append(SubtitleFile(
                path: path, lang: lang, isAuto: s["isAuto"] as? Bool ?? false,
                ext: s["ext"] as? String ?? "vtt", size: size))
        }
        manifest.subtitlesFailed = payload["subtitlesFailed"] as? Bool ?? false
        manifest.subtitleError = (payload["subtitleError"] as? String).map(redactPersistedText)
        if jobs[index].runMode == .subtitlesOnly && manifest.subtitleFiles.isEmpty { return false }
        jobs[index].manifest = manifest
        jobs[index].pendingPublish = true
        return true
    }

    // MARK: Publish (serialized with cancel through PublishControl; never blocks the main actor)

    private func beginPublish(jobId: String) {
        guard activeRuns[jobId] == nil,
              let index = jobs.firstIndex(where: { $0.id == jobId }),
              let manifest = jobs[index].manifest,
              let work = jobs[index].workDirectory else { return }

        jobs[index].state = .publishing
        jobs[index].pendingPublish = true
        jobs[index].stateMessage = "안전하게 저장 폴더로 이동 중..."
        jobs[index].updatedAt = Date()

        let run = ActiveRun(jobId: jobId, generation: jobs[index].generation, kind: .publish)
        let control = PublishControl()
        run.publishControl = control
        if jobs[index].runMode == .subtitlesOnly { run.restoreStateOnStop = .completedWithSubtitleFailure }
        activeRuns[jobId] = run
        run.diag.method = .publish
        noteAttempt(run, route: .local)
        capturePublishPhase(run: run, index: index, phase: "publishing")
        persistJobs()   // intent is on disk before the first byte moves
        processQueue()

        let destination = jobs[index].destinationFolder
        let workRoot = config.workRoot.path
        let journal = URL(fileURLWithPath: work).appendingPathComponent(".publish-journal.json")
        let generation = jobs[index].generation
        let existingBase = jobs[index].runMode == .subtitlesOnly
            ? jobs[index].publishedMediaPath.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
            : nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = Result<PublishResult, Error> {
                try Publisher.publish(
                    manifest: manifest, destinationFolder: destination, workRoot: workRoot,
                    journalURL: journal, jobId: jobId, generation: generation,
                    existingBaseName: existingBase, control: control)
            }
            // Free space is looked at here (a slow or detached volume must never hold up the main thread).
            var freeMB: Int?
            if case .failure = outcome { freeMB = Self.diagnosticFreeMB(destination) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finishPublish(run: run, outcome: outcome, freeMB: freeMB) }
            }
        }
    }

    private func finishPublish(run: ActiveRun, outcome: Result<PublishResult, Error>, freeMB: Int? = nil) {
        guard activeRuns[run.jobId] === run else { return }
        activeRuns.removeValue(forKey: run.jobId)
        guard let index = jobs.firstIndex(where: { $0.id == run.jobId && $0.generation == run.generation }) else {
            persistJobs()
            processQueue()
            return
        }
        jobs[index].pendingPublish = false

        switch outcome {
        case .success(let result):
            capturePublishPhase(run: run, index: index, phase: "published")
            noteEnd(run, result: .success)
            let subtitleOnly = jobs[index].runMode == .subtitlesOnly
            if let media = result.publishedMediaPath { jobs[index].publishedMediaPath = media }
            // The saved file is the authority for the final size: only a verified, non-subtitle-only publish with a
            // real published path and a positive manifest size replaces the last engine progress numbers.
            if !subtitleOnly, result.publishedMediaPath != nil,
               let savedSize = jobs[index].manifest?.primarySize, savedSize > 0 {
                jobs[index].downloadedBytes = savedSize
                jobs[index].totalBytes = savedSize
                jobs[index].speed = 0
                jobs[index].eta = 0
            }
            jobs[index].publishedSubtitlePaths = (subtitleOnly ? jobs[index].publishedSubtitlePaths : []) + result.publishedSubtitlePaths
            jobs[index].progressPercent = 100
            jobs[index].pendingDownload = false
            let manifestFailed = jobs[index].manifest?.subtitlesFailed ?? false
            if manifestFailed || !result.failedSubtitleLangs.isEmpty {
                jobs[index].state = .completedWithSubtitleFailure
                let base = jobs[index].manifest?.subtitleError ?? "영상은 저장되었으나 자막을 가져오지 못했습니다."
                jobs[index].stateMessage = base
            } else if jobs[index].manifest?.isRecording == true {
                jobs[index].state = .completed
                let m = jobs[index].manifest
                let length = formatClock(m?.recordedSeconds ?? m?.duration ?? 0)
                let why = m?.recordingEndDescription.map { ", \($0)" } ?? ""
                jobs[index].stateMessage = "녹화 구간 저장 (녹화 길이 \(length)\(why)). 원본 방송 전체가 아니라 녹화한 구간입니다."
            } else {
                jobs[index].state = .completed
                jobs[index].stateMessage = subtitleOnly ? "자막을 저장했습니다." : "정상적으로 저장되었습니다."
                    + (inspectionRecovered[run.jobId].map { " " + $0 } ?? "")
                inspectionRecovered[run.jobId] = nil
                jobs[index].manifest?.subtitlesFailed = false
                jobs[index].manifest?.subtitleError = nil
            }
            jobs[index].runMode = .full
            removeWorkDirectory(for: jobs[index])

        case .failure(let error):
            capturePublishFailure(run: run, index: index, error: error, freeMB: freeMB)
            if let restore = run.restoreStateOnStop, jobs[index].publishedMediaPath != nil {
                jobs[index].state = restore
                jobs[index].runMode = .full
                jobs[index].stateMessage = "자막 저장에 실패했습니다: \(error.localizedDescription)"
            } else if case PublishError.cancelledBeforePublish = error {
                jobs[index].state = .cancelled
                jobs[index].stateMessage = error.localizedDescription
                jobs[index].pendingPublish = jobs[index].manifest != nil   // verified output stays re-publishable
            } else {
                jobs[index].state = .failed
                jobs[index].stateMessage = redactPersistedText("파일 저장 실패: \(error.localizedDescription)")
                jobs[index].pendingPublish = true   // verified output is still in the work folder and can be re-published
            }
        }
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    private func removeWorkDirectory(for job: JobRecord) {
        guard let work = job.workDirectory,
              let realRoot = Publisher.realPath(config.workRoot.path),
              let realWork = Publisher.realPath(work),
              realWork.hasPrefix(realRoot + "/") else { return }
        try? FileManager.default.removeItem(atPath: realWork)
        let parent = (realWork as NSString).deletingLastPathComponent
        if let rest = try? FileManager.default.contentsOfDirectory(atPath: parent), rest.isEmpty, parent != realRoot {
            try? FileManager.default.removeItem(atPath: parent)
        }
    }

    // MARK: - Pause, Cancel, Retry Actions

    public func pauseJob(jobId: String) {
        guard let index = jobs.firstIndex(where: { $0.id == jobId }), !isFileDownload(jobs[index]) else { return }
        guard [.extracting, .downloading, .processing, .verifying, .queued].contains(jobs[index].state) else { return }
        // A live recording cannot be paused and resumed later; it is finished (saved) or cancelled.
        if jobs[index].isLive && jobs[index].pendingDownload { return }
        noteStop(index: index, reason: .userPause)
        if let run = activeRuns[jobId], run.generation == jobs[index].generation, run.kind != .publish {
            run.userStopped = true
            run.onCancel?()
            run.handle?.cancel()
        }
        autoRecoveryWaiting[jobId] = nil
        executorChains[jobId] = nil
        inspectionRecovered[jobId] = nil
        jobs[index].state = .paused
        jobs[index].stateMessage = "사용자에 의해 일시 정지되었습니다. 재개하면 처음부터 다시 받습니다."
        jobs[index].updatedAt = Date()
        persistJobs()
    }

    public func resumeJob(jobId: String) {
        guard activeRuns[jobId] == nil else { return }
        guard let index = jobs.firstIndex(where: { $0.id == jobId }), jobs[index].state == .paused else { return }
        if jobs[index].urlWasRedacted {
            if jobs[index].runMode == .full, resolveBrowserURL(for: jobs[index]) != nil {
                retryJob(jobId: jobId)
                return
            }
            showAlert("보안을 위해 주소의 일부가 저장되지 않아 재개할 수 없습니다. 주소를 다시 입력해 주세요.")
            return
        }
        resetAutoRecovery(jobId)
        noteJob(.retry, index: index, stage: .extract) { $0.reason = .userResume; $0["next"] = jobs[index].generation + 1 }
        jobs[index].generation += 1
        jobs[index].state = .queued
        jobs[index].stateMessage = "재시작 대기 중입니다 (새 작업 폴더에서 처음부터)."
        jobs[index].progressPercent = 0
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    public func cancelJob(jobId: String) {
        dependencyPlans[jobId] = nil
        executorChains[jobId] = nil
        inspectionRecovered[jobId] = nil
        guard let index = jobs.firstIndex(where: { $0.id == jobId }) else { return }

        if isFileDownload(jobs[index]) {
            if jobs[index].state == .downloading {
                noteFileDownloadCancelled(index: index, reason: .userCancel)
                fileDownloadCancels[jobId]?()
                fileDownloadCancels[jobId] = nil
                jobs[index].state = .cancelled
                jobs[index].speed = 0
                jobs[index].stateMessage = "다운로드가 취소되었습니다. 받던 파일은 저장하지 않았습니다."
                jobs[index].updatedAt = Date()
                persistJobs()
            }
            return
        }

        if jobs[index].state == .publishing, let run = activeRuns[jobId], run.generation == jobs[index].generation,
           run.kind == .publish, let control = run.publishControl {
            noteStop(index: index, reason: .userCancel)
            switch control.requestCancel() {
            case .alreadyCommitted:
                showAlert("이미 저장이 확정되어 취소할 수 없습니다. 저장된 파일은 그대로 유지됩니다.")
            case .accepted:
                jobs[index].stateMessage = "저장을 취소하는 중입니다..."
                persistJobs()
            }
            return
        }

        if jobs[index].state.isActive || activeRuns[jobId] != nil { noteStop(index: index, reason: .userCancel) }
        if let run = activeRuns[jobId], run.generation == jobs[index].generation {
            run.userStopped = true
            run.onCancel?()
            run.handle?.cancel()
        }
        // Cancel beats a late helper acknowledgement: the waiting automatic retry is dropped here.
        autoRecoveryWaiting[jobId] = nil
        if jobs[index].runMode == .subtitlesOnly, jobs[index].publishedMediaPath != nil {
            jobs[index].state = .completedWithSubtitleFailure
            jobs[index].runMode = .full
            jobs[index].stateMessage = "자막 다시 받기를 취소했습니다. 영상은 이미 저장되어 있습니다."
        } else if jobs[index].isLive && jobs[index].pendingDownload {
            jobs[index].state = .cancelled
            jobs[index].stateMessage = "녹화를 취소했습니다. 녹화한 내용은 저장하지 않았습니다."
        } else {
            jobs[index].state = .cancelled
            jobs[index].stateMessage = "다운로드가 취소되었습니다."
        }
        jobs[index].pendingDownload = false
        jobs[index].updatedAt = Date()
        persistJobs()
    }

    public func retryJob(jobId: String) {
        guard activeRuns[jobId] == nil else { return }
        clearAssistChoice(jobId)
        restartJob(jobId: jobId)
    }

    private func restartJob(jobId: String) {
        guard activeRuns[jobId] == nil else { return }
        guard let index = jobs.firstIndex(where: { $0.id == jobId }), !isFileDownload(jobs[index]) else { return }
        connectionRecoveries[jobId] = nil
        jobStrategies[jobId] = nil
        executorChains[jobId] = nil
        inspectionRecovered[jobId] = nil
        integratedAttempted.remove(jobId)
        resetAutoRecovery(jobId)   // a user retry (also '허용 후 다시 시도') is a new logical attempt

        // A verified output still waiting in the work folder is re-published, not downloaded again.
        if jobs[index].pendingPublish, jobs[index].publishedMediaPath == nil || jobs[index].runMode == .subtitlesOnly,
           let media = jobs[index].manifest?.primaryMediaFile ?? jobs[index].manifest?.subtitleFiles.first?.path,
           let work = jobs[index].workDirectory,
           (try? Publisher.validateOwnedRegularFile(path: media, root: work)) != nil {
            noteJob(.retry, index: index, stage: .publish) { $0.reason = .userRepublish }
            jobs[index].state = .queued
            jobs[index].stateMessage = "저장을 다시 시도합니다."
            persistJobs()
            processQueue()
            return
        }

        if jobs[index].runMode == .subtitlesOnly {
            if jobs[index].urlWasRedacted {
                showAlert("이 작업의 이전 기록에 원래 페이지 주소가 남아 있지 않아 자막을 다시 받을 수 없습니다. 주소를 새로 입력해 영상을 다시 받아야 합니다.")
                return
            }
        } else if jobs[index].urlWasRedacted
            || (jobs[index].fromBrowser && !isValidRuntimeSourceURL(jobs[index].sourceURL))
            || (jobs[index].state == .failed && jobs[index].fromBrowser && jobs[index].runMode == .full && jobs[index].browserPageReference != nil) {
            if let safePage = resolveBrowserURL(for: jobs[index]) {
                let oldHost = URL(string: jobs[index].sourceURL)?.host?.lowercased()
                let newHost = URL(string: safePage)?.host?.lowercased()
                if oldHost != newHost {
                    jobs[index].pageReferer = nil
                    if let newHost, let newSite = siteDomain(forHost: newHost) {
                        jobs[index].loginSite = newSite
                    } else {
                        jobs[index].loginSite = nil
                    }
                }
                jobs[index].sourceURL = safePage
                jobs[index].urlWasRedacted = false
                jobs[index].fromBrowser = false
                jobs[index].availableFormats = []
                jobs[index].availableSubtitles = []
            } else if jobs[index].urlWasRedacted {
                showAlert("이 작업의 이전 기록에 원래 페이지 주소가 남아 있지 않아 다시 받을 수 없습니다. 주소를 새로 입력해 주세요.")
                return
            }
        }

        let isBeeg = validateBeegWebURL(jobs[index].sourceURL) != nil
        noteJob(.retry, index: index, stage: .extract) {
            $0.reason = directChosenJobs[jobId] != nil ? .userDirectChoice : .userRetry; $0["next"] = jobs[index].generation + 1
        }
        requeueForRetry(index)
        if isBeeg {
            jobs[index].autoConfirm = true
        }
        persistJobs()
        processQueue()
    }

    /// Same job, new generation (new work folder): re-download the chosen formats, or re-analyse when the server's
    /// answer changed / nothing was chosen yet / it is live. Shared by user retries and automatic recovery.
    private func requeueForRetry(_ index: Int) {
        let wasSelection = jobs[index].state == .selectionChanged
        let embeddedHLS = jobs[index].extractor?.lowercased() == "generic"
            && jobs[index].mediaId?.hasPrefix("pageembed-") == true
        jobs[index].generation += 1
        jobs[index].state = .queued
        jobs[index].pendingPublish = false
        jobs[index].manifest = nil
        // Live: the stream moved on, so always re-analyse and let the user start a new recording.
        // Embedded streams need a fresh signed address and a plan bound to this helper session.
        if wasSelection || jobs[index].availableFormats.isEmpty || jobs[index].isLive || embeddedHLS {
            // The server's answer changed: re-extract and let the user confirm again.
            jobs[index].pendingDownload = false
            jobs[index].availableFormats = []
            jobs[index].availableSubtitles = []
            jobs[index].stateMessage = "다시 분석하기 위해 대기 중입니다."
            dependencyPlans[jobs[index].id] = nil
        } else {
            jobs[index].pendingDownload = true
            jobs[index].stateMessage = "재시도 대기열에 추가되었습니다."
        }
        jobs[index].progressPercent = 0
        jobs[index].updatedAt = Date()
    }

    /// Re-fetches only the chosen subtitle; the already published video is neither downloaded nor touched.
    public func retrySubtitleOnly(jobId: String) {
        guard activeRuns[jobId] == nil else { return }
        clearAssistChoice(jobId)
        guard let index = jobs.firstIndex(where: { $0.id == jobId }),
              jobs[index].state == .completedWithSubtitleFailure,
              jobs[index].publishedMediaPath != nil else { return }
        if jobs[index].urlWasRedacted {
            showAlert("이 작업의 이전 기록에 원래 페이지 주소가 남아 있지 않아 자막을 다시 받을 수 없습니다. 주소를 새로 입력해 영상을 다시 받아야 합니다.")
            return
        }
        guard !jobs[index].selectedSubtitleIds.isEmpty else {
            showAlert("다시 받을 자막이 선택되어 있지 않습니다.")
            return
        }
        resetAutoRecovery(jobId)
        noteJob(.retry, index: index, stage: .download) { $0.reason = .userSubtitleRetry; $0["next"] = jobs[index].generation + 1 }
        jobs[index].generation += 1
        jobs[index].runMode = .subtitlesOnly
        jobs[index].pendingDownload = true
        jobs[index].state = .queued
        jobs[index].stateMessage = "자막 다시 받기 대기 중..."
        jobs[index].updatedAt = Date()
        persistJobs()
        processQueue()
    }

    /// Settings button: re-check a process group that could not be confirmed gone.
    public func recheckEngineCleanup() {
        guard queueBlockedReason != nil else { return }
        guard !uncleanProcessGroups.isEmpty || hasUnresolvedUnknownCleanup else { return }

        var remaining: [pid_t: EngineTaskHandle] = [:]
        for (pgid, handle) in uncleanProcessGroups {
            guard pgid > 0 else {
                remaining[pgid] = handle
                continue
            }
            errno = 0
            let res = kill(-pgid, 0)
            let err = errno
            if res == 0 {
                remaining[pgid] = handle
            } else if err != ESRCH {
                remaining[pgid] = handle
            }
        }
        uncleanProcessGroups = remaining

        if !uncleanProcessGroups.isEmpty || hasUnresolvedUnknownCleanup {
            showAlert("엔진 하위 프로세스가 아직 남아 있습니다. 잠시 후 다시 확인해 주세요.")
            return
        }

        queueBlockedReason = priorNonCleanupBlocker
        priorNonCleanupBlocker = nil
        if queueBlockedReason == nil {
            processQueue()
        }
    }

    // MARK: - History Open / Finder / Delete

    private func existingRegularFile(_ path: String) -> URL? {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return URL(fileURLWithPath: path)
    }

    private func isTorrentJob(_ job: JobRecord) -> Bool {
        job.sourceURL.hasPrefix("torrent://")
    }

    private func existingTorrentOutput(_ path: String) -> URL? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else { return nil }
        return URL(fileURLWithPath: path)
    }

    public func openInFinder(jobId: String) {
        guard let job = jobs.first(where: { $0.id == jobId }), let mediaPath = job.publishedMediaPath else {
            showAlert("저장된 파일 경로 정보를 찾을 수 없습니다.")
            return
        }
        let resolvedURL = isTorrentJob(job) ? existingTorrentOutput(mediaPath) : existingRegularFile(mediaPath)
        guard let url = resolvedURL else {
            showAlert("파일이 존재하지 않거나 저장 볼륨이 분리되어 있습니다.")
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func openFile(jobId: String) {
        guard let job = jobs.first(where: { $0.id == jobId }), let mediaPath = job.publishedMediaPath else {
            showAlert("저장된 파일 경로 정보를 찾을 수 없습니다.")
            return
        }
        let resolvedURL = isTorrentJob(job) ? existingTorrentOutput(mediaPath) : existingRegularFile(mediaPath)
        guard let url = resolvedURL else {
            showAlert("파일이 존재하지 않거나 저장 볼륨이 분리되어 있습니다.")
            return
        }
        NSWorkspace.shared.open(url)
    }

    public func canOpenJobStartPage(_ job: JobRecord) -> Bool {
        resolveBrowserURL(for: job) != nil
    }

    public func openJobInBrowser(jobId: String) {
        guard let job = jobs.first(where: { $0.id == jobId }) else { return }
        if let target = resolveBrowserURL(for: job) {
            selectedTab = .browser
            newTab(explicitURL: true)?.open(target)
        } else {
            showAlert("이 작업의 이전 기록에 원래 페이지 주소가 남아 있지 않아 브라우저에서 열 수 없습니다.")
        }
    }

    func hasActiveRun(jobId: String) -> Bool { activeRuns[jobId] != nil }

    public func deleteJob(jobId: String, removeFile: Bool, suppressAlert: Bool = false) {
        dependencyPlans[jobId] = nil
        executorChains[jobId] = nil
        inspectionRecovered[jobId] = nil
        guard let index = jobs.firstIndex(where: { $0.id == jobId }) else { return }
        let job = jobs[index]
        if isFileDownload(job), holdFilePartRecord(index: index, suppressAlert: suppressAlert) { return }
        if isFileDownload(job), job.state == .downloading {
            noteFileDownloadCancelled(index: index, reason: .userDelete)
            fileDownloadCancels[jobId]?()
            fileDownloadCancels[jobId] = nil
        }
        if let run = activeRuns[jobId] {
            if run.kind == .publish, run.publishControl?.requestCancel() == .alreadyCommitted {
                if !suppressAlert { showAlert("저장이 진행 중이라 지금은 삭제할 수 없습니다.") }
                return
            }
            noteStop(index: index, reason: .userDelete)
            run.userStopped = true
            noteAbort(run)   // the record is removed below: its end is written now
            run.onCancel?()
            run.handle?.cancel()
        }

        var skippedTorrentDirectory = false
        if removeFile {
            let torrentJob = isTorrentJob(job)
            for path in [job.publishedMediaPath].compactMap({ $0 }) + job.publishedSubtitlePaths {
                if let url = existingRegularFile(path) {
                    try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
                } else if torrentJob {
                    var st = stat()
                    if lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR {
                        skippedTorrentDirectory = true
                    }
                }
            }
        }
        if activeRuns[jobId] == nil { removeWorkDirectory(for: job) }
        jobs.remove(at: index)
        JobThumbnailCache.remove(jobId: jobId, directory: thumbnailDirectory)
        connectionRecoveries[jobId] = nil
        jobStrategies[jobId] = nil
        integratedAttempted.remove(jobId)
        resetAutoRecovery(jobId)
        if selectedJobId == jobId { selectedJobId = nil }
        persistJobs()
        if skippedTorrentDirectory {
            setDropFeedback("토렌트 폴더는 사용자 파일 보호를 위해 삭제하지 않고 목록 기록만 지웠습니다.")
        }
    }

    /// A file-download record whose owned `.HanTool-<UUID>.part` folder may still hold received data is never dropped
    /// from the list before the transfer has ended and the folder is confirmed gone: the record is the only place that
    /// remembers where the data is. Returns true when the record was kept (the caller must not remove it).
    /// - live transfer: it is cancelled (the coordinator removes only its own folder when WebKit confirms) and the record
    ///   is removed by `clearFilePart` once that cleanup is confirmed;
    /// - settled record: an empty folder is removed with `rmdir` (cannot touch content); any other folder is kept and
    ///   the record stays so the location is still shown after a restart.
    private func holdFilePartRecord(index: Int, suppressAlert: Bool) -> Bool {
        let job = jobs[index]
        guard let dir = job.filePartDirectory, Self.isOwnedPartFolderName((dir as NSString).lastPathComponent) else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            if job.state != .downloading {
                // `fileExists == false` also happens when a NAS volume is detached or access is temporarily denied,
                // so the record is dropped only when the folder is positively confirmed absent.
                if Self.isPartFolderConfirmedAbsent(dir) { return false }
                if !suppressAlert {
                    showAlert("임시 폴더를 확인할 수 없어 목록에서 지우지 않았습니다. NAS 등 저장 볼륨의 연결과 접근 권한을 확인한 뒤 다시 시도하세요: \(dir)")
                }
                return true
            }
            return startFilePartCancelAndDelete(index: index, dir: dir, suppressAlert: suppressAlert)
        }
        if job.state == .downloading {
            return startFilePartCancelAndDelete(index: index, dir: dir, suppressAlert: suppressAlert)
        }
        if rmdir(dir) == 0 { return false }
        if !suppressAlert {
            showAlert("받은 파일이 남아 있는 임시 폴더가 있어 목록에서 지우지 않았습니다. 파일을 확인한 뒤 폴더를 직접 정리하면 지울 수 있습니다: \(dir)")
        }
        return true
    }

    /// True only when `lstat` reports ENOENT while the parent folder is readable and, for `/Volumes/<name>/…` paths,
    /// the volume itself is a live mount. Any other outcome (permission error, detached volume, unreadable parent) is
    /// "unknown" and must keep the record.
    static func isPartFolderConfirmedAbsent(_ dir: String) -> Bool {
        FileDownloadCoordinator.isPartFolderConfirmedAbsent(dir)
    }

    private func startFilePartCancelAndDelete(index: Int, dir: String, suppressAlert: Bool) -> Bool {
        let jobId = jobs[index].id
        let hasCleanup = fileDownloadCancels[jobId] != nil
        if jobs[index].state == .downloading { noteFileDownloadCancelled(index: index, reason: .userDelete) }
        fileDownloadCancels[jobId]?()
        fileDownloadCancels[jobId] = nil
        jobs[index].state = .cancelled
        jobs[index].speed = 0
        jobs[index].stateMessage = hasCleanup
            ? "다운로드를 취소하고 받던 임시 폴더를 정리하는 중입니다. 정리가 끝나면 목록에서 지워집니다."
            : "다운로드를 취소했습니다. 받던 임시 폴더는 자동 삭제하지 않고 보존했습니다: \(dir)"
        jobs[index].updatedAt = Date()
        if hasCleanup { fileDownloadDeletesPending.insert(jobId) }
        persistJobs()
        return true
    }

    /// Short note for batch deletes: records that were kept because a file-download folder still exists or is being cleaned.
    func heldFilePartNotice(ids: [String]) -> String {
        let idSet = Set(ids)
        let held = jobs.filter { idSet.contains($0.id) && isFileDownload($0) && $0.filePartDirectory != nil }.count
        return held > 0 ? " 받은 파일의 임시 폴더가 남아 있는 \(held)개 기록은 위치 안내를 위해 남겼습니다." : ""
    }

    // MARK: - Plain file downloads (WebKit saves the file; the job only mirrors it in the same list)

    static let fileDownloadTag = "파일"
    private var fileDownloadCancels: [String: () -> Void] = [:]
    /// Deleted by the user while its transfer was still being cancelled: removed from the list once cleanup is confirmed.
    private var fileDownloadDeletesPending: Set<String> = []
    /// Diagnostics only: run link and the system's error number of a page-started file download.
    private var fileDownloadLinks: [String: DiagRunLink] = [:]
    private var fileDownloadErrors: [String: Error] = [:]
    func noteFileDownloadError(jobId: String, error: Error) { fileDownloadErrors[jobId] = error }
    private var fileDownloadStamps: [String: (time: Date, bytes: Int64)] = [:]
    private lazy var ownFileDownloads = FileDownloadCoordinator(app: self)
    /// 웹페이지의 파일 저장은 작업 대기열을 가진 주 모델이 받는다(추가 창에서 시작한 저장도 같은 목록에 쌓인다).
    var fileDownloads: FileDownloadCoordinator { primaryModel?.fileDownloads ?? ownFileDownloads }

    func isFileDownload(_ job: JobRecord) -> Bool { job.extractor == Self.fileDownloadTag }

    /// Adds a running file download to the list. `cancel` stops the transfer and removes the partial file.
    func beginFileDownload(source: String, destination: String, partDirectory: String? = nil, partFile: String? = nil,
                           pageURL: String? = nil, cancel: @escaping () -> Void) -> String {
        let url = URL(fileURLWithPath: destination)
        var job = JobRecord(sourceURL: source, destinationFolder: url.deletingLastPathComponent().path,
                            title: url.lastPathComponent)
        job.extractor = Self.fileDownloadTag
        job.filePartDirectory = partDirectory
        job.filePartFile = partFile
        if let pageURL,
           pageURL != source,
           let safe = validateSafeRetryPageURL(pageURL, fromBrowser: false, hasPageProvenance: true) {
            job.browserPageReference = safe
        }
        job.state = .downloading
        job.stateMessage = "파일을 받는 중입니다."
        jobs.append(job)
        fileDownloadCancels[job.id] = cancel
        var link = DiagRunLink()
        link.method = .webkitFile
        link.launchedAt = Date()
        fileDownloadLinks[job.id] = link
        noteJob(.attempt, index: jobs.count - 1, stage: .download, link: link)
        persistJobs()
        return job.id
    }

    /// total <= 0 means the server gave no size: the list then shows an indeterminate bar.
    func updateFileDownload(jobId: String, downloaded: Int64, total: Int64) {
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].state == .downloading else { return }
        let now = Date()
        if let last = fileDownloadStamps[jobId], now.timeIntervalSince(last.time) >= 1 {
            jobs[i].speed = Double(max(0, downloaded - last.bytes)) / now.timeIntervalSince(last.time)
            fileDownloadStamps[jobId] = (now, downloaded)
        } else if fileDownloadStamps[jobId] == nil {
            fileDownloadStamps[jobId] = (now, downloaded)
        }
        jobs[i].downloadedBytes = max(0, downloaded)
        jobs[i].totalBytes = max(0, total)
        jobs[i].progressPercent = total > 0 ? min(99.9, Double(downloaded) / Double(total) * 100) : 0
    }

    /// Status line of a running file download (e.g. while the finished file is being checked); only while it is running.
    func setFileDownloadMessage(jobId: String, message: String) {
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].state == .downloading else { return }
        jobs[i].stateMessage = message
        jobs[i].speed = 0
        jobs[i].progressPercent = 99.9
        persistJobs()
    }

    func checkDirectFile(path: String, workDirectory: String, jobId: String, expectation: DirectFileExpectation?,
                         completion: @escaping @MainActor (DirectFileVerdict) -> Void) -> () -> Void {
        startDirectFileCheck(path: path, workDirectory: workDirectory, jobId: jobId, expectation: expectation, completion: completion)
    }

    /// The transfer itself finished: the partial file is complete. Persisted before the final move so a stop in between
    /// is reported as "complete, preserved" instead of "maybe incomplete".
    func markFileDownloadTransferred(jobId: String) {
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].filePartDirectory != nil else { return }
        jobs[i].filePartFinished = true
        persistJobs()
    }

    /// The coordinator removed the work folder (confirmed gone). A delete requested meanwhile is completed now.
    func clearFilePart(jobId: String) {
        guard let i = jobs.firstIndex(where: { $0.id == jobId }) else { fileDownloadDeletesPending.remove(jobId); return }
        if jobs[i].filePartDirectory != nil {
            jobs[i].filePartDirectory = nil; jobs[i].filePartFile = nil; jobs[i].filePartFinished = false
            persistJobs()
        }
        if fileDownloadDeletesPending.remove(jobId) != nil {
            deleteJob(jobId: jobId, removeFile: false, suppressAlert: true)
        }
    }

    /// Cleanup could not remove the folder: its location stays on the record (and a pending delete is dropped).
    func keepFilePart(jobId: String) {
        fileDownloadDeletesPending.remove(jobId)
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), let dir = jobs[i].filePartDirectory else { return }
        if jobs[i].state == .cancelled {
            jobs[i].stateMessage = "다운로드를 취소했지만 받던 임시 폴더를 정리하지 못해 보존했습니다(자동 삭제하지 않음): \(dir)"
        }
        persistJobs()
    }

    /// `error == nil` is a verified success (file exists at `path`); anything else is recorded as a failure.
    /// `keepPart`: the work folder still holds the received file, so its recorded location is kept.
    func finishFileDownload(jobId: String, path: String, error: String?, keepPart: Bool = false, successMessage: String? = nil) {
        fileDownloadCancels[jobId] = nil
        fileDownloadStamps[jobId] = nil
        if !keepPart, let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].filePartDirectory != nil {
            jobs[i].filePartDirectory = nil; jobs[i].filePartFile = nil; jobs[i].filePartFinished = false
        }
        guard let i = jobs.firstIndex(where: { $0.id == jobId }), jobs[i].state == .downloading else {
            fileDownloadLinks[jobId] = nil
            fileDownloadErrors[jobId] = nil
            return
        }
        noteFileDownloadEnd(index: i, error: error)
        jobs[i].speed = 0
        jobs[i].updatedAt = Date()
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        if error == nil, let size {
            jobs[i].state = .completed
            jobs[i].publishedMediaPath = path
            jobs[i].title = URL(fileURLWithPath: path).lastPathComponent
            jobs[i].downloadedBytes = size
            jobs[i].totalBytes = size
            jobs[i].progressPercent = 100
            jobs[i].stateMessage = successMessage ?? "파일을 받았습니다."
        } else {
            jobs[i].state = .failed
            jobs[i].stateMessage = error ?? "파일을 받았지만 저장된 파일을 확인하지 못했습니다."
        }
        persistJobs()
    }

    // MARK: - Persistence & Reconciliation

    /// False when the history file could not be saved.
    @discardableResult
    public func recordCompletedTorrentJob(_ record: JobRecord) -> Bool {
        guard !jobs.contains(where: { $0.id == record.id }) else { return true }
        jobs.insert(record, at: 0)
        return persistJobs()
    }

    @discardableResult
    private func persistJobs() -> Bool {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(jobs)
            try data.write(to: storeURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
            return true
        } catch {
            NSLog("[HttpsDown] job store write failed")
            return false
        }
    }

    private func loadJobs() {
        guard FileManager.default.fileExists(atPath: storeURL.path) else { return }
        guard let data = try? Data(contentsOf: storeURL),
              let loaded = try? JSONDecoder().decode([JobRecord].self, from: data) else {
            // Never overwrite an unreadable history with an empty one: keep it aside for recovery.
            let aside = storeURL.deletingLastPathComponent()
                .appendingPathComponent("jobs.unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? FileManager.default.moveItem(at: storeURL, to: aside)
            return
        }

        var interrupted: [(id: String, stage: DiagStage)] = []
        defer {   // written once the list exists: attempts cut off by the previous launch keep a visible end
            for cut in interrupted {
                if let i = jobs.firstIndex(where: { $0.id == cut.id }) { noteJob(.stop, index: i, stage: cut.stage) { $0.reason = .appRestarted } }
            }
        }
        jobs = loaded.map { job in
            var j = job
            let wasActive = j.state.isActive && j.state != .publishing
            if let retry = j.retryPageURL,
               let validated = validateSafeRetryPageURL(retry, fromBrowser: j.fromBrowser, hasPageProvenance: true),
               isConsistentReference(retryURL: validated, sourceURL: j.sourceURL) {
                j.sourceURL = validated
                j.retryPageURL = validated
                j.urlWasRedacted = false
            } else if !j.fromBrowser, isKnownModelsPageRoute(j.sourceURL),
                      let route = validateSafeRetryPageURL(j.sourceURL, fromBrowser: false, hasPageProvenance: true),
                      isConsistentReference(retryURL: route, sourceURL: j.sourceURL) {
                // Known public page route stored without its (old, stripped) query: restore only the canonical address.
                j.retryPageURL = route
                if j.browserPageReference == nil { j.browserPageReference = route }
                j.urlWasRedacted = false
            } else if !j.fromBrowser, j.extractor?.lowercased() == "youtube", isYouTubeWatchSource(j.sourceURL),
                      let ref = canonicalYouTubeWatchURL(videoID: j.mediaId),
                      validateSafeRetryPageURL(ref, fromBrowser: false, hasPageProvenance: true) == ref,
                      isConsistentReference(retryURL: ref, sourceURL: j.sourceURL) {
                // Failed/old YouTube record whose watch query was stripped: rebuild only the canonical public address
                // from the known extractor + media id. Record state and files are untouched.
                j.sourceURL = ref
                j.retryPageURL = ref
                j.urlWasRedacted = false
            } else {
                j.retryPageURL = nil
                // The private address was never persisted; what we loaded cannot reproduce the original request.
                j.urlWasRedacted = j.urlWasRedacted || persistableURL(j.sourceURL).redacted
            }
            if let bRef = j.browserPageReference {
                j.browserPageReference = validateSafeRetryPageURL(bRef, fromBrowser: false, hasPageProvenance: true)
            }
            // The page context (Referer, browser session) of a browser-chosen video lived only in memory. It can be
            // restored only for a complete (never redacted) media address plus a validated canonical page reference;
            // everything else keeps the block. The source-redaction truth itself is left as it is.
            if j.fromBrowser && j.state != .completed && j.state != .completedWithSubtitleFailure {
                if !j.urlWasRedacted, let page = j.browserPageReference,
                   let pageURL = URL(string: page), let mediaURL = URL(string: j.sourceURL) {
                    if j.pageReferer == nil { j.pageReferer = MediaDiscovery.referer(page: pageURL, media: mediaURL) }
                } else {
                    j.urlWasRedacted = true
                }
            }

            if j.state == .publishing {
                reconcilePublishing(&j)
            } else if j.state.isActive {
                interrupted.append((j.id, j.state == .extracting ? .extract : j.state == .recording ? .record : .download))
                j.state = .interrupted
                j.stateMessage = "이전 실행 중 앱이 종료되어 안전하게 중단되었습니다."
            }
            // Rebuilt on every start from the stored (never redacted) folder/file paths: the persisted status text may have
            // had a long id in the path masked, so it is not trusted to carry the location.
            if j.extractor == Self.fileDownloadTag, j.filePartDirectory != nil, j.state != .completed {
                describeFilePart(&j, interruptedNow: wasActive)
            }
            return j
        }
        persistJobs()
    }

    /// An ordinary-file download record that still names its work folder (cut short by an app/system stop, cancelled while
    /// the cleanup was pending, or finished but not moved). Nothing is deleted or moved: the message only says where the
    /// received data is and whether it was complete. An empty folder (the file was already moved) is removed with
    /// `rmdir`, which cannot touch any content.
    private func describeFilePart(_ job: inout JobRecord, interruptedNow: Bool) {
        guard let dir = job.filePartDirectory,
              Self.isOwnedPartFolderName((dir as NSString).lastPathComponent) else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            // `fileExists == false` also happens for a detached NAS volume or denied access: forget the location only
            // when the folder is positively confirmed absent, otherwise keep it so the next launch can still find it.
            if Self.isPartFolderConfirmedAbsent(dir) {
                job.filePartDirectory = nil; job.filePartFile = nil; job.filePartFinished = false
            } else {
                job.stateMessage = "임시 폴더를 확인할 수 없어 위치 기록을 보존했습니다. NAS 등 저장 볼륨의 연결과 접근 권한을 확인해 주세요: \(dir)"
            }
            return
        }
        let cancelled = job.state == .cancelled
        let file = job.filePartFile.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
        if let file {
            let size = (try? FileManager.default.attributesOfItem(atPath: file)[.size] as? NSNumber)?.int64Value ?? 0
            let sizeText = ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
            if job.filePartFinished {
                job.stateMessage = "받기는 끝났지만 최종 폴더로 옮기지 못했거나 옮기기 전에 앱이 종료되었습니다. 완성된 파일(\(sizeText))이 여기에 보존되어 있습니다: \(file)"
            } else if cancelled {
                job.stateMessage = "취소 정리가 끝나기 전에 앱이 종료되어 받던 파일(\(sizeText))이 여기에 남아 있습니다. 완성 여부는 알 수 없어 자동 삭제하지 않았습니다: \(file)"
            } else {
                job.stateMessage = "받는 도중 앱이 종료되었습니다. 받은 부분(\(sizeText))은 완성되지 않았을 수 있으며 여기에 보존되어 있습니다(자동 삭제하지 않음): \(file)"
            }
        } else if rmdir(dir) == 0 {
            job.filePartDirectory = nil; job.filePartFile = nil
            if job.filePartFinished && !cancelled {
                job.stateMessage = "받기를 마친 뒤 앱이 종료되었습니다. 파일이 이미 \(job.destinationFolder) 폴더로 옮겨졌을 수 있으니 확인해 주세요."
            }
            job.filePartFinished = false
        } else {
            job.stateMessage = "앱이 종료되어 임시 폴더를 자동 삭제하지 않고 보존했습니다: \(dir)"
        }
    }

    static func isOwnedPartFolderName(_ name: String) -> Bool {
        guard name.hasPrefix(".HanTool-"), name.hasSuffix(".part") else { return false }
        return UUID(uuidString: String(name.dropFirst(9).dropLast(5))) != nil
    }

    /// An app/system crash during publish: decide from the write-ahead journal what actually reached the destination.
    private func reconcilePublishing(_ job: inout JobRecord) {
        let journal = job.workDirectory.map { URL(fileURLWithPath: $0).appendingPathComponent(".publish-journal.json") }
        let outcome = journal.map { Publisher.reconcile(journalURL: $0) } ?? .notCommitted
        switch outcome {
        case .committed(let media, let subs):
            if let media = media { job.publishedMediaPath = media }
            job.publishedSubtitlePaths = (job.runMode == .subtitlesOnly ? job.publishedSubtitlePaths : []) + subs
            job.pendingPublish = false
            job.pendingDownload = false
            job.progressPercent = 100
            let subtitleFailed = (job.manifest?.subtitlesFailed ?? false)
                || (job.manifest.map { $0.subtitleFiles.count > subs.count } ?? false)
            job.state = subtitleFailed ? .completedWithSubtitleFailure : .completed
            job.stateMessage = "저장 도중 앱이 종료되었지만 파일이 이미 저장된 것을 확인했습니다."
            job.runMode = .full
            removeWorkDirectory(for: job)
        case .notCommitted:
            job.state = .interrupted
            job.pendingPublish = job.manifest != nil
            job.stateMessage = "저장이 확정되기 전에 앱이 종료되었습니다. 받은 파일은 보존되어 있으며 '다시 시도'로 저장할 수 있습니다."
        }
    }

    private func updateJob(_ jobId: String, mutate: (inout JobRecord) -> Void) {
        if let idx = jobs.firstIndex(where: { $0.id == jobId }) {
            mutate(&jobs[idx])
        }
    }

    func showAlert(_ message: String) {
        self.alertMessage = message
        self.showingAlert = true
    }
}


/// 한 창에서 ⌘W 가 홈↔라운지를 바꾼 직후의 상태. 바로 다음 ⌘W 가 같은 화면에서 이어질 때만 창을 닫는다.
/// ⌘W 가 아닌 이동(직접 클릭·주소 입력·탭 선택 등)으로 화면이 달라지면 예약이 사라져 처음부터 다시 센다.
struct HomeLoungeShuffleTracker {
    enum Screen { case home, lounge }
    /// 직전 ⌘W 가 만들어 낸 화면. nil 이면 예약 없음.
    private(set) var armedScreen: Screen?

    /// ⌘W 처리 직후 호출: 홈↔라운지로 실제로 바뀐 경우에만 예약한다.
    mutating func noteCloseCommand(before: Screen?, after: Screen?) {
        if let before, let after, before != after {
            armedScreen = after
        } else {
            armedScreen = nil
        }
    }

    /// 화면이 바뀐 뒤(다음 런루프)의 실제 화면. 예약된 화면과 다르면(다른 화면·모아보기·탭 선택 등) 예약을 지운다.
    mutating func observe(_ screen: Screen?) {
        if screen != armedScreen { armedScreen = nil }
    }

    /// 다음 ⌘W 가 왔을 때: 예약된 화면이 그대로면 true(창을 닫는다). 어느 쪽이든 예약은 소모한다.
    mutating func consumeIfArmed(current: Screen?) -> Bool {
        defer { armedScreen = nil }
        guard let armed = armedScreen, let current else { return false }
        return armed == current
    }

    mutating func reset() { armedScreen = nil }
}
