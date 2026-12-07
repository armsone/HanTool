import AppKit
import ApplicationServices
import Combine
import HTTHTDCore

/// 단축키로 호출할 대상 기능 (한브라 / 비서)
enum BrowserDoubleTapAction {
    case browser
    case assistant
}

/// 단축키 보조키 종류 (Command 두 번 / Shift 두 번 / 사용 안 함)
enum BrowserDoubleTapModifier: String, CaseIterable, Identifiable {
    case off = "off"
    case command = "command"
    case shift = "shift"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .command:
            return "Command 두 번"
        case .shift:
            return "Shift 두 번"
        case .off:
            return "사용 안 함"
        }
    }
}

/// 한브라 및 비서 호출용 전역 보조키 2회 연속 탭 제스처 감지기.
/// - 한브라 / 비서 각각 Command 두 번, Shift 두 번 또는 사용 안 함 선택 가능.
/// - 기존 단일 설정(BrowserDoubleTapModifier)에서 양쪽 모두 같은 기존 값으로 기본 설정.
/// - 달리 지정하면 반복해도 항상 지정 기능만 열고 주소줄 또는 비서 명령 입력에 포커스.
/// - 같은 키면 첫 호출은 항상 주소줄, 다음 호출은 비서, 다음은 주소줄 순환.
/// - 숨김·다른 앱에서도 창을 열고 정확한 입력을 준비. 한브라 전용 키는 브라우저가 앞에 보일 때 라운지와 번갈아 보임.
/// - 비지정 키/혼합/단축조합 오작동 방지.
@MainActor
final class BrowserDoubleTapShortcut: ObservableObject {
    static let shared = BrowserDoubleTapShortcut()

    private let legacyUserDefaultsKey = "BrowserDoubleTapModifier"
    private let browserUserDefaultsKey = "BrowserDoubleTapBrowserModifier"
    private let assistantUserDefaultsKey = "BrowserDoubleTapAssistantModifier"

    private let maxTapDuration: TimeInterval = 0.35
    private let maxTapInterval: TimeInterval = 0.35

    @Published var browserModifier: BrowserDoubleTapModifier {
        didSet {
            UserDefaults.standard.set(browserModifier.rawValue, forKey: browserUserDefaultsKey)
            resetGesture()
            cycleState = .browserNext
        }
    }

    @Published var assistantModifier: BrowserDoubleTapModifier {
        didSet {
            UserDefaults.standard.set(assistantModifier.rawValue, forKey: assistantUserDefaultsKey)
            resetGesture()
            cycleState = .browserNext
        }
    }

    /// 레거시 호환용 연산 프로퍼티
    var selectedModifier: BrowserDoubleTapModifier {
        get { browserModifier }
        set { browserModifier = newValue }
    }

    @Published private(set) var isAccessibilityTrusted: Bool = false

    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localMouseMonitor: Any?
    private var globalMouseMonitor: Any?

    private var activationObserver: NSObjectProtocol?

    // 제스처 상태 추적
    private enum GesturePhase {
        case idle
        case firstPressed(keyCode: UInt16, modifier: BrowserDoubleTapModifier, timestamp: TimeInterval)
        case firstReleased(keyCode: UInt16, modifier: BrowserDoubleTapModifier, pressTimestamp: TimeInterval, releaseTimestamp: TimeInterval)
        case secondPressed(keyCode: UInt16, modifier: BrowserDoubleTapModifier, firstPressTimestamp: TimeInterval, firstReleaseTimestamp: TimeInterval, secondPressTimestamp: TimeInterval)
    }

    private var phase: GesturePhase = .idle
    private var lastHandledEventTimestamp: TimeInterval = -1.0
    private var isStarted = false

    // 같은 키 지정 시 첫 호출은 항상 주소줄, 다음은 비서, 다음은 주소줄 순환
    private enum CycleNext {
        case browserNext
        case assistantNext
    }
    private var cycleState: CycleNext = .browserNext

    private init() {
        // 기존 단일 설정에서 양쪽 모두 같은 기존 값으로 기본 설정
        let legacySaved = UserDefaults.standard.string(forKey: legacyUserDefaultsKey)
        let defaultVal = legacySaved.flatMap(BrowserDoubleTapModifier.init(rawValue:)) ?? .command

        let savedBrowser = UserDefaults.standard.string(forKey: browserUserDefaultsKey)
        let bMod = savedBrowser.flatMap(BrowserDoubleTapModifier.init(rawValue:)) ?? defaultVal

        let savedAssistant = UserDefaults.standard.string(forKey: assistantUserDefaultsKey)
        let aMod = savedAssistant.flatMap(BrowserDoubleTapModifier.init(rawValue:)) ?? defaultVal

        self.browserModifier = bMod
        self.assistantModifier = aMod
        self.isAccessibilityTrusted = AXIsProcessTrusted()
    }

    func updateAccessibilityStatus() {
        isAccessibilityTrusted = AXIsProcessTrusted()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        updateAccessibilityStatus()

        // 앱 활성화 시점에 권한 상태 갱신
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateAccessibilityStatus()
        }

        // 1. flagsChanged (보조키 누름/뗌 감지)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }

        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }

        // 2. keyDown (일반 키 입력, ⌘C 등 조합 키 누름 시 제스처 즉시 무효화)
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.resetGesture()
            return event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            self?.resetGesture()
        }

        // 3. 마우스 클릭 시 제스처 무효화
        let mouseMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseMask) { [weak self] event in
            self?.resetGesture()
            return event
        }

        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseMask) { [weak self] _ in
            self?.resetGesture()
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false

        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }

        if let obs = activationObserver {
            NotificationCenter.default.removeObserver(obs)
            activationObserver = nil
        }

        resetGesture()
    }

    func resetGesture() {
        phase = .idle
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        // 두 기능 모두 사용 안 함이면 무시
        guard browserModifier != .off || assistantModifier != .off else {
            resetGesture()
            return
        }

        // local/global 모니터가 동일 이벤트를 중복 처리하지 않도록 방지
        let timestamp = event.timestamp
        if timestamp == lastHandledEventTimestamp {
            return
        }
        lastHandledEventTimestamp = timestamp

        let keyCode = event.keyCode

        // 물리 키코드 확인:
        // Command: 54 (오른쪽 Command), 55 (왼쪽 Command)
        // Shift: 56 (왼쪽 Shift), 60 (오른쪽 Shift)
        let isCommandKey = (keyCode == 54 || keyCode == 55)
        let isShiftKey = (keyCode == 56 || keyCode == 60)

        guard isCommandKey || isShiftKey else {
            // 다른 보조키(Option, Control, CapsLock, Fn 등) 누름/뗌이면 시퀀스 즉시 무효화
            resetGesture()
            return
        }

        let eventMod: BrowserDoubleTapModifier = isCommandKey ? .command : .shift
        let targetFlag: NSEvent.ModifierFlags = isCommandKey ? .command : .shift

        // 해당 보조키가 브라우저나 비서 중 적어도 하나에 활성화되어 있는지 확인
        guard browserModifier == eventMod || assistantModifier == eventMod else {
            resetGesture()
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isPressed = flags.contains(targetFlag)

        // 대상 보조키 이외에 다른 보조키(Option, Control 등)가 함께 켜져 있는지 확인
        // (단일 보조키 단독 조작만 유효, 혼합/단축조합 오작동 방지)
        let nonTargetFlags = flags.subtracting(targetFlag)
        if !nonTargetFlags.isEmpty {
            resetGesture()
            return
        }

        switch phase {
        case .idle:
            if isPressed {
                phase = .firstPressed(keyCode: keyCode, modifier: eventMod, timestamp: timestamp)
            }

        case .firstPressed(let firstCode, let firstMod, let pressTime):
            if !isPressed {
                if keyCode == firstCode && eventMod == firstMod {
                    let duration = timestamp - pressTime
                    if duration <= maxTapDuration {
                        phase = .firstReleased(keyCode: keyCode, modifier: eventMod, pressTimestamp: pressTime, releaseTimestamp: timestamp)
                    } else {
                        // 너무 길게 누르고 있었음
                        resetGesture()
                    }
                } else {
                    resetGesture()
                }
            } else {
                resetGesture()
            }

        case .firstReleased(let firstCode, let firstMod, let pressTime1, let releaseTime1):
            if isPressed {
                if keyCode == firstCode && eventMod == firstMod {
                    let interval = timestamp - releaseTime1
                    if interval <= maxTapInterval {
                        phase = .secondPressed(
                            keyCode: keyCode,
                            modifier: eventMod,
                            firstPressTimestamp: pressTime1,
                            firstReleaseTimestamp: releaseTime1,
                            secondPressTimestamp: timestamp
                        )
                    } else {
                        // 간격 초과 -> 새로운 1차 누름으로 시작
                        phase = .firstPressed(keyCode: keyCode, modifier: eventMod, timestamp: timestamp)
                    }
                } else {
                    // 다른 물리키 누름 -> 새 1차 누름으로 시작
                    phase = .firstPressed(keyCode: keyCode, modifier: eventMod, timestamp: timestamp)
                }
            } else {
                resetGesture()
            }

        case .secondPressed(let secondCode, let secondMod, _, _, let pressTime2):
            if !isPressed {
                if keyCode == secondCode && eventMod == secondMod {
                    let duration = timestamp - pressTime2
                    if duration <= maxTapDuration {
                        // 2회 완전한 누름+뗌 완료
                        resetGesture()
                        triggerDoubleTapAction(for: eventMod)
                    } else {
                        resetGesture()
                    }
                } else {
                    resetGesture()
                }
            } else {
                resetGesture()
            }
        }
    }

    private func triggerDoubleTapAction(for modifier: BrowserDoubleTapModifier) {
        let isBrowserKey = (browserModifier == modifier)
        let isAssistantKey = (assistantModifier == modifier)

        if isBrowserKey && isAssistantKey {
            // 같은 키: 첫 주소줄(패널이 열려 있으면 닫기), 다음 비서 열기, 다음 닫고 주소줄 순환
            switch cycleState {
            case .browserNext:
                cycleState = .assistantNext
                EmbeddedBrowser.open()
                UnifiedBrowserManager.shared.closeAssistantIfVisible(requireActiveWindow: false)
            case .assistantNext:
                cycleState = .browserNext
                EmbeddedBrowser.openAssistant()
            }
        } else if isBrowserKey {
            if modifier == .shift {
                if !HanstreePlaygroundStore.shared.isConnected || !UnifiedBrowserManager.shared.openLoungeIfAddressEditorFocused() {
                    EmbeddedBrowser.open()
                    UnifiedBrowserManager.shared.prepareBrowserForAddressEditing()
                }
            } else {
                // 한브라 전용 키: 브라우저가 이미 앞에 있으면 보던 페이지 ↔ 라운지, 그 밖에는 기존대로 열고 주소줄에 포커스
                if !HanstreePlaygroundStore.shared.isConnected || !UnifiedBrowserManager.shared.toggleLoungeIfBrowserFrontmost() {
                    EmbeddedBrowser.open()
                }
            }
        } else if isAssistantKey {
            // 다른 키: 비서 키 누를 때 활성 한브라에 비서 패널이 실제 보이면 비서만 닫고 주소줄 포커스, 아니면 기존 openAssistant()로 열기
            if !UnifiedBrowserManager.shared.closeAssistantIfVisible() {
                EmbeddedBrowser.openAssistant()
            }
        }
    }
}
