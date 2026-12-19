import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

enum HanCaptureShortcutAction: String, CaseIterable, Identifiable, Sendable {
    case screenshotScreen
    case screenshotRegion
    case screenRecording

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenshotScreen: return "전체 화면 캡처"
        case .screenshotRegion: return "영역·창 캡처"
        case .screenRecording: return "화면 녹화 선택"
        }
    }

    var keyDisplay: String {
        switch self {
        case .screenshotScreen: return "⇧⌘3"
        case .screenshotRegion: return "⇧⌘4"
        case .screenRecording: return "⇧⌘5"
        }
    }

    var keyEquivalent: String {
        switch self {
        case .screenshotScreen: return "3"
        case .screenshotRegion: return "4"
        case .screenRecording: return "5"
        }
    }

    nonisolated var keyCode: UInt32 {
        switch self {
        case .screenshotScreen: return UInt32(kVK_ANSI_3)
        case .screenshotRegion: return UInt32(kVK_ANSI_4)
        case .screenRecording: return UInt32(kVK_ANSI_5)
        }
    }

    nonisolated var carbonHotKeyID: UInt32 {
        switch self {
        case .screenshotScreen: return 4
        case .screenshotRegion: return 5
        case .screenRecording: return 6
        }
    }

    var symbolicHotKeyID: Int {
        switch self {
        case .screenshotScreen: return 28
        case .screenshotRegion: return 30
        case .screenRecording: return 184
        }
    }
}

enum HanCaptureShortcutMethod: Equatable, Sendable {
    case unregistered
    case carbonExclusive
    case hidHeadTap
    case sessionHeadTap
    case unavailable(String)
}

struct HanCaptureShortcutStatus: Identifiable, Equatable, Sendable {
    var id: String { action.rawValue }
    let action: HanCaptureShortcutAction
    let method: HanCaptureShortcutMethod
    let conflictNote: String?

    var isAvailable: Bool {
        switch method {
        case .carbonExclusive, .hidHeadTap, .sessionHeadTap:
            return true
        case .unregistered, .unavailable:
            return false
        }
    }

    var shortBadge: String {
        switch method {
        case .carbonExclusive, .hidHeadTap, .sessionHeadTap:
            return "사용 가능"
        case .unregistered:
            return "대기"
        case .unavailable:
            return "사용 불가"
        }
    }

    /// 사용자 설정 화면용 쉬운 한국어 상태 문구 (내부 기술 용어·키 중복 제외)
    var userStatusDescription: String {
        switch method {
        case .carbonExclusive, .hidHeadTap, .sessionHeadTap:
            switch action {
            case .screenshotScreen:
                return "⇧⌘3을 누르면 전체 화면을 바로 캡처합니다."
            case .screenshotRegion:
                return "⇧⌘4를 누르면 원하는 영역이나 창을 캡처합니다."
            case .screenRecording:
                return "⇧⌘5를 누르면 녹화할 화면을 선택할 수 있습니다."
            }
        case .unregistered:
            return "아직 준비 중입니다."
        case .unavailable(let reason):
            return reason
        }
    }

    var statusDescription: String {
        let base: String
        switch method {
        case .carbonExclusive:
            base = "\(action.keyDisplay) 등록됨 (Carbon 단독)"
        case .hidHeadTap:
            base = "\(action.keyDisplay) 등록됨 (HID 헤드 이벤트 탭)"
        case .sessionHeadTap:
            base = "\(action.keyDisplay) 등록됨 (세션 헤드 이벤트 탭)"
        case .unregistered:
            base = "\(action.keyDisplay) 등록 전"
        case .unavailable(let reason):
            base = "\(action.keyDisplay) 사용 불가: \(reason)"
        }
        if let conflictNote, !conflictNote.isEmpty, isAvailable {
            return "\(base) · \(conflictNote)"
        }
        return base
    }
}

/// Exact-match-only event tap state for fallback Cmd+Shift+3/4/5 shortcuts.
/// Never logs, stores, or inspects unrelated keys.
private final class CaptureEventTapState: @unchecked Sendable {
    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var actionsByKeyCode: [Int64: HanCaptureShortcutAction] = [:]
    private var consumedKeyCodes: Set<Int64> = []
    private var onTrigger: (@Sendable (HanCaptureShortcutAction) -> Void)?

    func configure(
        tap: CFMachPort,
        actionsByKeyCode: [Int64: HanCaptureShortcutAction],
        onTrigger: @escaping @Sendable (HanCaptureShortcutAction) -> Void
    ) {
        lock.lock()
        self.eventTap = tap
        self.actionsByKeyCode = actionsByKeyCode
        self.consumedKeyCodes.removeAll()
        self.onTrigger = onTrigger
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        let tap = eventTap
        eventTap = nil
        actionsByKeyCode.removeAll()
        consumedKeyCodes.removeAll()
        onTrigger = nil
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
    }

    func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        lock.lock()
        let matchedAction = actionsByKeyCode[keyCode]
        lock.unlock()

        guard let action = matchedAction else {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp {
            lock.lock()
            let wasConsumed = consumedKeyCodes.remove(keyCode) != nil
            lock.unlock()
            return wasConsumed ? nil : Unmanaged.passUnretained(event)
        }

        let relevantModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
        let expectedModifiers: CGEventFlags = [.maskCommand, .maskShift]
        let flagsMatch = event.flags.intersection(relevantModifiers) == expectedModifiers
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if isRepeat {
            lock.lock()
            let wasConsumed = consumedKeyCodes.contains(keyCode)
            lock.unlock()
            return (wasConsumed && flagsMatch) ? nil : Unmanaged.passUnretained(event)
        }

        guard flagsMatch else {
            return Unmanaged.passUnretained(event)
        }

        lock.lock()
        consumedKeyCodes.insert(keyCode)
        let trigger = onTrigger
        lock.unlock()

        // 키 이벤트가 앱(메뉴)에 전달되기 전에, 자기 메뉴가 열려 있으면 화면 고정을 즉시 시작한다.
        if action == .screenshotScreen || action == .screenshotRegion {
            HanFrozenScreens.prefetchIfOwnMenuOpen()
        }
        // 메뉴 추적(eventTracking) 모드에서도 실행되도록 공통 모드로 예약한다.
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            trigger?(action)
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return nil
    }
}

private let hanCaptureShortcutTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else {
        return Unmanaged.passUnretained(event)
    }
    let state = Unmanaged<CaptureEventTapState>.fromOpaque(userInfo).takeUnretainedValue()
    return state.handleEvent(type: type, event: event)
}

/// 캡처 단축키 폴백 탭 전용 런루프 스레드.
/// 기본 탭(defaultTap)은 시스템 전체의 모든 키 입력을 콜백이 끝날 때까지 붙잡아 두므로,
/// 메인 스레드 런루프에 올리면 메인이 바쁠 때 모든 키 입력이 같이 밀린다. 콜백은 잠금만 쓰는 순수 판정이라
/// 전용 스레드에서 처리하고, 실제 캡처 실행만 메인으로 넘긴다.
private final class CaptureTapRunLoopThread: @unchecked Sendable {
    private let lock = NSLock()
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    /// 스레드가 끝날 때까지 상태 객체를 붙들어 두어 탭 콜백이 해제된 userInfo를 읽지 않게 한다.
    private let retainedState: AnyObject

    init(retaining state: AnyObject) {
        self.retainedState = state
    }

    /// 스레드를 시작하고 런루프가 준비되면 반환한다. 준비하지 못하면 nil.
    func start() -> CFRunLoop? {
        let ready = DispatchSemaphore(value: 0)
        let state = retainedState
        let thread = Thread { [weak self] in
            let loop = CFRunLoopGetCurrent()
            // 탭 소스를 붙이기 전에 런루프가 끝나지 않도록 유지용 소스를 둔다.
            var context = CFRunLoopSourceContext()
            context.perform = { _ in }
            let anchor = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
            CFRunLoopAddSource(loop, anchor, .commonModes)
            self?.lock.lock()
            self?.runLoop = loop
            self?.lock.unlock()
            ready.signal()
            CFRunLoopRun()
            CFRunLoopRemoveSource(loop, anchor, .commonModes)
            withExtendedLifetime(state) {}
        }
        thread.name = "com.hantool.HanCaptureShortcuts.EventTap"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + 2) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        self.thread = thread
        return runLoop
    }

    func stop() {
        lock.lock()
        let loop = runLoop
        runLoop = nil
        thread = nil
        lock.unlock()
        if let loop { CFRunLoopStop(loop) }
    }
}

@MainActor
final class HanCaptureShortcuts: ObservableObject {
    static let shared = HanCaptureShortcuts()

    @Published private(set) var statuses: [HanCaptureShortcutStatus] = HanCaptureShortcutAction.allCases.map {
        HanCaptureShortcutStatus(action: $0, method: .unregistered, conflictNote: nil)
    }
    @Published private(set) var hasUnavailableShortcuts: Bool = false
    @Published private(set) var needsPermissionForFallback: Bool = false
    @Published private(set) var statusSummaryBanner: String?

    private var carbonHotKeys: [HanCaptureShortcutAction: GlobalHotKey] = [:]
    private var tapState: CaptureEventTapState?
    private var runLoopSource: CFRunLoopSource?
    private var tapRunLoop: CFRunLoop?
    private var tapThread: CaptureTapRunLoopThread?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isStarted = false

    private init() {}

    var diagnosticItems: [(keys: String, title: String, status: String)] {
        statuses.map { ($0.action.keyDisplay, $0.action.title, $0.userStatusDescription) }
    }

    func status(for action: HanCaptureShortcutAction) -> HanCaptureShortcutStatus? {
        statuses.first { $0.action == action }
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        installWorkspaceObservers()
        registerAll()
    }

    func stop() {
        isStarted = false
        removeWorkspaceObservers()
        unregisterAll()
        statuses = HanCaptureShortcutAction.allCases.map {
            HanCaptureShortcutStatus(action: $0, method: .unregistered, conflictNote: nil)
        }
        hasUnavailableShortcuts = false
        needsPermissionForFallback = false
        statusSummaryBanner = nil
    }

    func refreshRegistration() {
        registerAll()
    }

    func trigger(_ action: HanCaptureShortcutAction) {
        HanCaptureStudio.shared.performShortcutAction(action)
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Registration Logic

    private func registerAll() {
        unregisterAll()

        let shottrActive = isShottrRunning()
        var pendingFallback: [(action: HanCaptureShortcutAction, reason: String)] = []
        var resolved: [HanCaptureShortcutAction: HanCaptureShortcutStatus] = [:]
        var preferTap: [HanCaptureShortcutAction] = []

        for action in HanCaptureShortcutAction.allCases {
            let symbolicEnabled = isSymbolicHotKeyEnabled(action.symbolicHotKeyID)
            let shottrOverlap = shottrActive && (action == .screenshotScreen || action == .screenshotRegion)

            if symbolicEnabled {
                pendingFallback.append((
                    action,
                    "macOS 시스템 단축키(ID \(action.symbolicHotKeyID))가 켜져 있어 이벤트 탭으로 처리"
                ))
                continue
            }

            if shottrOverlap {
                pendingFallback.append((
                    action,
                    "Shottr 실행 중이어서 헤드 이벤트 탭으로 우선 처리"
                ))
                continue
            }

            // ⇧⌘3/4는 전용 스레드 이벤트 탭을 먼저 쓴다(Carbon은 메뉴 추적 중 콜백이 지연됨).
            if action == .screenshotScreen || action == .screenshotRegion {
                preferTap.append(action)
                continue
            }

            if registerCarbon(action) {
                resolved[action] = HanCaptureShortcutStatus(action: action, method: .carbonExclusive, conflictNote: nil)
            } else {
                pendingFallback.append((action, "다른 앱과 단축키 충돌"))
            }
        }

        var preferTapInstalled: HanCaptureShortcutMethod?
        if !preferTap.isEmpty {
            let tapActions = pendingFallback.map(\.action) + preferTap
            if let method = installEventTap(for: tapActions) {
                preferTapInstalled = method
                for action in preferTap {
                    resolved[action] = HanCaptureShortcutStatus(action: action, method: method, conflictNote: nil)
                }
            } else {
                // 권한 없음/탭 생성 실패: 기존 Carbon 등록 유지
                for action in preferTap {
                    if registerCarbon(action) {
                        resolved[action] = HanCaptureShortcutStatus(action: action, method: .carbonExclusive, conflictNote: nil)
                    } else {
                        pendingFallback.append((action, "다른 앱과 단축키 충돌"))
                    }
                }
            }
        }

        var missingPermission = false

        if !pendingFallback.isEmpty {
            let fallbackActions = pendingFallback.map(\.action)
            // 위에서 이미 탭을 설치했다면 중복 설치하지 않고 같은 탭에 포함된 것으로 처리한다.
            if let tapMethod = preferTapInstalled ?? installEventTap(for: fallbackActions) {
                for entry in pendingFallback {
                    resolved[entry.action] = HanCaptureShortcutStatus(
                        action: entry.action,
                        method: tapMethod,
                        conflictNote: entry.reason
                    )
                }
            } else {
                let axTrusted = AXIsProcessTrusted()
                let listenAllowed = CGPreflightListenEventAccess()
                missingPermission = !axTrusted || !listenAllowed

                for entry in pendingFallback {
                    let symbolicEnabled = isSymbolicHotKeyEnabled(entry.action.symbolicHotKeyID)
                    let denialReason: String
                    if symbolicEnabled {
                        denialReason = missingPermission
                            ? "macOS 기본 단축키가 켜져 있고 손쉬운 사용 권한이 없어 사용할 수 없습니다."
                            : "macOS 기본 단축키가 사용 중이라 한툴 단축키를 쓸 수 없습니다."
                    } else if shottrActive {
                        denialReason = missingPermission
                            ? "Shottr와 겹치고 손쉬운 사용 권한이 없어 사용할 수 없습니다."
                            : "Shottr가 사용 중이라 한툴 단축키를 쓸 수 없습니다."
                    } else {
                        denialReason = missingPermission
                            ? "다른 앱과 겹치고 손쉬운 사용 권한이 없어 사용할 수 없습니다."
                            : "다른 앱과 겹쳐 사용할 수 없습니다."
                    }
                    resolved[entry.action] = HanCaptureShortcutStatus(
                        action: entry.action,
                        method: .unavailable(denialReason),
                        conflictNote: entry.reason
                    )
                }
            }
        }

        let orderedStatuses = HanCaptureShortcutAction.allCases.compactMap { resolved[$0] }
        self.statuses = orderedStatuses

        let unavailable = orderedStatuses.filter { !$0.isAvailable }
        self.hasUnavailableShortcuts = !unavailable.isEmpty
        self.needsPermissionForFallback = missingPermission && !unavailable.isEmpty

        if !unavailable.isEmpty {
            let keysList = unavailable.map { $0.action.keyDisplay }.joined(separator: ", ")
            if missingPermission {
                self.statusSummaryBanner = "단축키 \(keysList)은(는) 다른 앱이나 macOS 설정과 겹쳐 바로 쓸 수 없습니다. 손쉬운 사용 권한을 허용하거나 스튜디오·메뉴 막대에서 실행해 주세요."
            } else {
                self.statusSummaryBanner = "단축키 \(keysList)은(는) macOS 또는 다른 앱이 사용 중입니다. 스튜디오 버튼과 메뉴 막대에서 바로 실행할 수 있습니다."
            }
        } else {
            self.statusSummaryBanner = nil
        }
    }

    private func registerCarbon(_ action: HanCaptureShortcutAction) -> Bool {
        let hotKey = GlobalHotKey(
            keyCode: action.keyCode,
            id: action.carbonHotKeyID,
            modifiers: UInt32(cmdKey | shiftKey),
            display: action.keyDisplay
        ) { [weak self] in
            self?.trigger(action)
        }
        if action == .screenshotScreen || action == .screenshotRegion {
            hotKey.immediate = { HanFrozenScreens.prefetchIfOwnMenuOpen() }
        }
        hotKey.register()
        guard hotKey.isRegistered else { return false }
        carbonHotKeys[action] = hotKey
        return true
    }

    private func unregisterAll() {
        for (_, hk) in carbonHotKeys {
            hk.unregister()
        }
        carbonHotKeys.removeAll()

        if let source = runLoopSource {
            CFRunLoopRemoveSource(tapRunLoop ?? CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }

        if let state = tapState {
            state.invalidate()
            tapState = nil
        }

        tapThread?.stop()
        tapThread = nil
        tapRunLoop = nil
    }

    private func installEventTap(for actions: [HanCaptureShortcutAction]) -> HanCaptureShortcutMethod? {
        guard !actions.isEmpty else { return nil }

        let state = CaptureEventTapState()
        let userInfo = Unmanaged.passUnretained(state).toOpaque()
        let eventMask = CGEventMask(
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)
        )

        var createdTap: CFMachPort?
        var resolvedMethod: HanCaptureShortcutMethod?

        if let hidTap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: hanCaptureShortcutTapCallback,
            userInfo: userInfo
        ) {
            createdTap = hidTap
            resolvedMethod = .hidHeadTap
        } else if let sessionTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: hanCaptureShortcutTapCallback,
            userInfo: userInfo
        ) {
            createdTap = sessionTap
            resolvedMethod = .sessionHeadTap
        }

        guard let tap = createdTap, let method = resolvedMethod else {
            return nil
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return nil
        }

        var keyMap: [Int64: HanCaptureShortcutAction] = [:]
        for action in actions {
            keyMap[Int64(action.keyCode)] = action
        }

        state.configure(tap: tap, actionsByKeyCode: keyMap) { action in
            MainActor.assumeIsolated {
                HanCaptureShortcuts.shared.trigger(action)
            }
        }

        // 전용 스레드 런루프에 올려 메인 스레드 정체가 시스템 전체 키 입력으로 번지지 않게 한다.
        // 스레드를 만들지 못하는 비정상 상황에서만 기존처럼 메인 런루프를 쓴다.
        let thread = CaptureTapRunLoopThread(retaining: state)
        let loop = thread.start()
        self.tapState = state
        self.runLoopSource = source
        if let loop {
            self.tapThread = thread
            self.tapRunLoop = loop
            CFRunLoopAddSource(loop, source, .commonModes)
            CFRunLoopWakeUp(loop)
        } else {
            thread.stop()
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        return method
    }

    private func isSymbolicHotKeyEnabled(_ symbolicID: Int) -> Bool {
        guard let dict = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
            .dictionary(forKey: "AppleSymbolicHotKeys"),
              let entry = dict[String(symbolicID)] as? [String: Any],
              let enabled = (entry["enabled"] as? NSNumber)?.boolValue else {
            return false
        }
        return enabled
    }

    private func isShottrRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            guard !app.isTerminated else { return false }
            let bundleID = app.bundleIdentifier?.lowercased() ?? ""
            let name = app.localizedName?.lowercased() ?? ""
            return bundleID.contains("shottr") || name == "shottr"
        }
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let launchObs = nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard Self.isShottrNotification(notification) else { return }
            Task { @MainActor [weak self] in
                self?.refreshRegistration()
            }
        }
        let terminateObs = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard Self.isShottrNotification(notification) else { return }
            Task { @MainActor [weak self] in
                self?.refreshRegistration()
            }
        }
        workspaceObservers = [launchObs, terminateObs]
    }

    private func removeWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            nc.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }

    private nonisolated static func isShottrNotification(_ notification: Notification) -> Bool {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return false
        }
        let bundleID = app.bundleIdentifier?.lowercased() ?? ""
        let name = app.localizedName?.lowercased() ?? ""
        return bundleID.contains("shottr") || name == "shottr"
    }
}
