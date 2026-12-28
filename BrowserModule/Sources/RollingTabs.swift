import Foundation
import Combine
import AppKit

/// 롤링 대상 화면 하나. 고정 화면 3종(라운지·탭 전체보기·즐겨찾기 홈)과 일반 탭.
enum RollingScreen: Hashable {
    case lounge
    case tabOverview
    case home
    case tab(UUID)
}

/// 한 창에서 열려 있는 탭을 유휴 시간 뒤에 차례로 보여 주는 롤링 탭.
///
/// 실제 탭 순서는 매 전환 시점에 `AppModel.pageTabs` 에서 다시 읽으므로, 그 사이 닫힌 탭은 자연스럽게
/// 건너뛴다. 전환 대상은 사용자가 명시적으로 고른 탭과 고정 화면(라운지·탭 전체보기·즐겨찾기 홈)뿐이며, 선택이
/// 비어 있을 때 전체 탭을 임의로 자동 선택하지 않는다. 타이머 Task 는 하나만 유지하며,
/// 같은 창의 입력은 타이머를 취소하고 유휴 시간을 다시 잰다. 새 의존성 없이 기존 `AppModel` 의 화면 전환만
/// 재사용하며, 새 탭을 만들거나 페이지를 이동하지 않는다.
@MainActor
final class RollingTabs: ObservableObject {
    static let enabledDefaultsKey = "browserRollingTabsEnabled"
    static let idleDelayDefaultsKey = "browserRollingTabsIdleDelaySeconds"
    static let intervalDefaultsKey = "browserRollingTabsIntervalSeconds"
    static let includeLoungeDefaultsKey = "browserRollingTabsIncludeLounge"
    static let includeTabOverviewDefaultsKey = "browserRollingTabsIncludeTabOverview"
    static let includeHomeDefaultsKey = "browserRollingTabsIncludeHome"

    static let defaultIdleDelaySeconds = 30
    static let defaultIntervalSeconds = 15
    static let minAdjustableSeconds = 1
    static let maxAdjustableSeconds = 600

    /// 마우스 이동·클릭·해제·스크롤·키 입력. 다른 앱의 입력은 보지 않고, 이 창의 입력만 유휴 시계를 리셋한다.
    private static let interactionEvents: NSEvent.EventTypeMask = [
        .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel, .keyDown,
        .magnify, .swipe, .rotate
    ]

    private let defaults: UserDefaults
    /// 창 모델. 타이머가 실행되는 동안 이 창의 탭 순서와 선택 상태를 읽는다.
    weak var appModel: AppModel?

    private var interactionMonitor: Any?
    /// 유휴 대기와 탭 넘김을 함께 맡는 단 하나의 타이머.
    private var timerTask: Task<Void, Never>?

    /// 기본 rolling 의 켜기/끄기. 꺼진 동안에는 어떤 타이머나 입력 감시도 만들지 않는다.
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.enabledDefaultsKey)
            if enabled {
                installInteractionMonitorIfNeeded()
                restartIdle()
            } else {
                cancelTimer()
                removeInteractionMonitor()
            }
        }
    }

    /// 탭을 바꾸기 전에 기다리는 유휴 시간(초).
    @Published var idleDelaySeconds: Int {
        didSet {
            guard idleDelaySeconds != oldValue else { return }
            let clamped = Self.clampAdjustableSeconds(idleDelaySeconds)
            if clamped != idleDelaySeconds {
                idleDelaySeconds = clamped
                return
            }
            defaults.set(idleDelaySeconds, forKey: Self.idleDelayDefaultsKey)
            if enabled { restartIdle() }
        }
    }

    /// 한 탭을 보여 준 뒤 다음 탭으로 넘어가기까지의 간격(초).
    @Published var intervalSeconds: Int {
        didSet {
            guard intervalSeconds != oldValue else { return }
            let clamped = Self.clampAdjustableSeconds(intervalSeconds)
            if clamped != intervalSeconds {
                intervalSeconds = clamped
                return
            }
            defaults.set(intervalSeconds, forKey: Self.intervalDefaultsKey)
            if enabled { restartIdle() }
        }
    }

    /// 전환 순서에 고정 라운지를 포함할지. 기본값은 켜짐이지만, 일반 탭 선택과는 별개다.
    @Published var includeLounge: Bool {
        didSet {
            guard includeLounge != oldValue else { return }
            defaults.set(includeLounge, forKey: Self.includeLoungeDefaultsKey)
            if enabled { restartIdle() }
        }
    }

    /// 전환 순서에 열린 탭 전체보기를 포함할지. 기본값은 꺼짐.
    @Published var includeTabOverview: Bool {
        didSet {
            guard includeTabOverview != oldValue else { return }
            defaults.set(includeTabOverview, forKey: Self.includeTabOverviewDefaultsKey)
            if enabled { restartIdle() }
        }
    }

    /// 전환 순서에 즐겨찾기 홈을 포함할지. 기본값은 꺼짐.
    @Published var includeHome: Bool {
        didSet {
            guard includeHome != oldValue else { return }
            defaults.set(includeHome, forKey: Self.includeHomeDefaultsKey)
            if enabled { restartIdle() }
        }
    }

    /// 전환에 참여할 일반 탭의 명시적 선택. 비어 있으면 전체 자동 선택을 하지 않는다.
    @Published private(set) var selectedTabIDs: Set<UUID> = []

    /// 설정 팝오버가 떠 있는지. 떠 있는 동안에는 넘기지 않고, 닫으면 유휴 시간을 처음부터 다시 잰다.
    var isSettingsPresented = false {
        didSet {
            guard isSettingsPresented != oldValue else { return }
            if enabled { restartIdle() }
        }
    }

    /// 우클릭 메뉴를 열기 직전부터 닫힐 때까지 참. 그동안에는 타이머 자체를 없애고, 닫으면 유휴 시간을 처음부터 다시 잰다.
    var isMenuPresented = false {
        didSet {
            guard isMenuPresented != oldValue else { return }
            if isMenuPresented {
                cancelTimer()
            } else {
                restartIdle()
            }
        }
    }

    /// 페이지 찾기 막대가 떠 있는 동안에는 타이머를 없애고, 닫으면 유휴 시간을 처음부터 다시 잰다.
    var isFindPresented = false {
        didSet {
            guard isFindPresented != oldValue else { return }
            if isFindPresented {
                cancelTimer()
            } else {
                restartIdle()
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.object(forKey: Self.enabledDefaultsKey) as? Bool ?? false
        idleDelaySeconds = Self.loadAdjustableSeconds(
            defaults: defaults,
            key: Self.idleDelayDefaultsKey,
            fallback: Self.defaultIdleDelaySeconds
        )
        intervalSeconds = Self.loadAdjustableSeconds(
            defaults: defaults,
            key: Self.intervalDefaultsKey,
            fallback: Self.defaultIntervalSeconds
        )
        includeLounge = defaults.object(forKey: Self.includeLoungeDefaultsKey) as? Bool ?? true
        includeTabOverview = defaults.object(forKey: Self.includeTabOverviewDefaultsKey) as? Bool ?? false
        includeHome = defaults.object(forKey: Self.includeHomeDefaultsKey) as? Bool ?? false
    }

    func isIncluded(_ screen: RollingScreen) -> Bool {
        switch screen {
        case .lounge: return includeLounge
        case .tabOverview: return includeTabOverview
        case .home: return includeHome
        case .tab(let id): return isTabSelected(id)
        }
    }

    func setIncluded(_ screen: RollingScreen, _ included: Bool) {
        switch screen {
        case .lounge: includeLounge = included
        case .tabOverview: includeTabOverview = included
        case .home: includeHome = included
        case .tab(let id): setTabSelection(id, selected: included)
        }
    }

    /// 지금 이 창에서 보여 줄 수 있는 화면인지(라운지는 연결돼 있어야 하고, 홈은 지원해야 한다).
    func isAvailable(_ screen: RollingScreen) -> Bool {
        guard let model = appModel else { return false }
        switch screen {
        case .lounge: return model.lounge != nil
        case .tabOverview: return true
        case .home: return model.supportsFavoritesHome
        case .tab(let id): return model.pageTabs.contains { $0.tabID == id }
        }
    }

    /// 탭 표시줄 순서(라운지 → 전체보기 → 홈 → 일반 탭)의 전환 대상. 닫힌 탭은 여기서 빠진다.
    private var rotation: [RollingScreen] {
        guard let model = appModel else { return [] }
        var screens: [RollingScreen] = [.lounge, .tabOverview, .home]
        screens += model.pageTabs.map { RollingScreen.tab($0.tabID) }
        return screens.filter { isIncluded($0) && isAvailable($0) }
    }

    /// 롤링 탭 전환 목록에 이 탭을 넣거나 뺀다. 열린 탭이 하나도 없어도 이 목록은 그대로 유지된다.
    func setTabSelection(_ tabID: UUID, selected: Bool) {
        guard selected != selectedTabIDs.contains(tabID) else { return }
        if selected {
            selectedTabIDs.insert(tabID)
        } else {
            selectedTabIDs.remove(tabID)
        }
        if enabled { restartIdle() }
    }

    func isTabSelected(_ tabID: UUID) -> Bool {
        selectedTabIDs.contains(tabID)
    }

    /// 앱/창 모델을 붙인 직후, 저장된 켜짐 상태를 이어받아 타이머를 시작한다.
    func startIfEnabled() {
        guard enabled else { return }
        installInteractionMonitorIfNeeded()
        restartIdle()
    }

    /// 창을 닫거나 마지막 탭이 사라질 때 타이머와 입력 감시를 거둔다. 켜짐 선호는 지우지 않는다.
    func suspend() {
        cancelTimer()
        removeInteractionMonitor()
    }

    private func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func installInteractionMonitorIfNeeded() {
        guard interactionMonitor == nil else { return }
        interactionMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.interactionEvents) { [weak self] event in
            guard let self else { return event }
            nonisolated(unsafe) let input = event
            MainActor.assumeIsolated { self.noteUserInteraction(input) }
            return event
        }
    }

    private func removeInteractionMonitor() {
        guard let monitor = interactionMonitor else { return }
        NSEvent.removeMonitor(monitor)
        interactionMonitor = nil
    }

    /// 자체 전환(`selectTab`·`setLoungePresented`)은 입력 이벤트를 만들지 않으므로 여기로 들어오지 않는다.
    private func noteUserInteraction(_ event: NSEvent) {
        guard enabled, let model = appModel else { return }
        guard Self.eventBelongsTo(event, window: model.browserWindow) else { return }
        restartIdle()
    }

    /// 유휴 시간부터 다시 잰다. 유휴 시간이 지나면 넘기고, 이후에는 전환 간격마다 넘긴다.
    /// 지금 넘길 수 없는 상태(비활성 창·시트·숨김 등)면 멈추지 않고 유휴 시간을 처음부터 다시 잰다.
    private func restartIdle() {
        cancelTimer()
        // 메뉴가 떠 있는 동안 선택·설정이 바뀌어도 타이머를 되살리지 않는다.
        guard enabled, !isMenuPresented, !isFindPresented else { return }
        acceptMouseMovedEvents()
        timerTask = Task { @MainActor [weak self] in
            var delay = self?.idleDelaySeconds ?? Self.defaultIdleDelaySeconds
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(1, delay)) * 1_000_000_000)
                guard !Task.isCancelled, let self, self.enabled else { return }
                // 앱 실행 직후에는 창이 아직 없을 수 있어 매번 확인한다.
                self.acceptMouseMovedEvents()
                if self.canAdvance {
                    self.advanceOnce()
                    delay = self.intervalSeconds
                } else {
                    delay = self.idleDelaySeconds
                }
            }
        }
    }

    /// 마우스 이동만으로도 입력 감시가 동작하도록 창이 이동 이벤트를 받게 한다.
    private func acceptMouseMovedEvents() {
        appModel?.browserWindow?.acceptsMouseMovedEvents = true
    }

    /// 지금 선택으로는 넘길 대상이 부족한지. 설정 창 안내와 전환 조건이 같은 기준을 쓴다.
    var needsMoreSelection: Bool {
        rotation.count < 2
    }

    private var canAdvance: Bool {
        guard enabled, !isSettingsPresented, !isMenuPresented, !isFindPresented, let model = appModel, let window = model.browserWindow else { return false }
        // 숨기거나 최소화한 창, 시트가 떠 있는 창은 기다리지 않고 즉시 건너뛰지 않는다.
        guard window.isVisible, !window.isMiniaturized, window.attachedSheet == nil, window.sheetParent == nil else { return false }
        guard !NSApp.isHidden, NSApp.isActive, window.isKeyWindow else { return false }
        // 메뉴가 열려 있거나 버튼을 누른 채(드래그 포함)인 동안에는 넘기지 않는다.
        guard RunLoop.current.currentMode != .eventTracking, NSEvent.pressedMouseButtons == 0 else { return false }
        // 주 창에서 다른 메뉴·호스트 도구를 보는 중이면 뒤의 탭을 바꾸지 않는다(주소칸 포커스 이동 방지).
        if !model.isSatellite {
            guard UnifiedNavigationModel.shared.destination == .browser else { return false }
            #if HTT_HOST
            guard HTDHostExport.shared.hostedToolID == nil else { return false }
            #endif
        }
        guard model.selectedTab == .browser else { return false }
        // 두 화면 이상이어야 넘길 다음 화면이 있다. 전체보기·홈·라운지가 떠 있어도 순환은 계속한다.
        return !needsMoreSelection
    }

    /// 지금 보이는 화면.
    private func currentScreen(of model: AppModel) -> RollingScreen {
        if model.isTabOverviewPresented { return .tabOverview }
        if model.isLoungePresented { return .lounge }
        if model.isFavoritesHomeVisible { return .home }
        return .tab(model.selectedTabID)
    }

    /// 선택한 화면을 탭 표시줄 순서대로 한 칸 돌린다. 목록 밖 화면을 보고 있었다면 첫 대상부터 시작한다.
    private func advanceOnce() {
        guard let model = appModel else { return }
        let screens = rotation
        guard screens.count >= 2 else { return }
        let current = screens.firstIndex(of: currentScreen(of: model))
        let next = current.map { ($0 + 1) % screens.count } ?? 0

        switch screens[next] {
        case .lounge:
            model.setLoungePresented(true)
        case .tabOverview:
            model.setTabOverviewPresented(true)
        case .home:
            // 자동 전환은 주소칸 포커스를 가져오지 않는다.
            model.selectFavoritesHome(focusAddress: false)
        case .tab(let id):
            model.selectTab(id)
        }
    }

    private static func loadAdjustableSeconds(defaults: UserDefaults, key: String, fallback: Int) -> Int {
        guard let stored = defaults.object(forKey: key) as? NSNumber else { return fallback }
        return clampAdjustableSeconds(stored.intValue)
    }

    private static func clampAdjustableSeconds(_ value: Int) -> Int {
        max(minAdjustableSeconds, min(maxAdjustableSeconds, value))
    }

    private static func eventBelongsTo(_ event: NSEvent, window: NSWindow?) -> Bool {
        guard let window, let eventWindow = event.window else { return false }
        return eventWindow === window || eventWindow.sheetParent === window
            || eventWindow.parent === window || window.sheetParent === eventWindow
    }
}
