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

        DispatchQueue.main.async {
            trigger?(action)
        }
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

            let hotKey = GlobalHotKey(
                keyCode: action.keyCode,
                id: action.carbonHotKeyID,
                modifiers: UInt32(cmdKey | shiftKey),
                display: action.keyDisplay
            ) { [weak self] in
                self?.trigger(action)
            }
            hotKey.register()

            if hotKey.isRegistered {
                carbonHotKeys[action] = hotKey
                resolved[action] = HanCaptureShortcutStatus(
                    action: action,
                    method: .carbonExclusive,
                    conflictNote: nil
                )
            } else {
                pendingFallback.append((
                    action,
                    "다른 앱과 단축키 충돌"
                ))
            }
        }

        var missingPermission = false

        if !pendingFallback.isEmpty {
            let fallbackActions = pendingFallback.map(\.action)
            if let tapMethod = installEventTap(for: fallbackActions) {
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

    private func unregisterAll() {
        for (_, hk) in carbonHotKeys {
            hk.unregister()
        }
        carbonHotKeys.removeAll()

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }

        if let state = tapState {
            state.invalidate()
            tapState = nil
        }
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

        self.tapState = state
        self.runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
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
