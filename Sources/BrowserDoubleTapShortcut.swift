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

/// 두 번 누르기로 호출할 한브라 창. 열린 한브라 창(주 창과 ⌘N·탭 분리로 만든 창, 닫힌 창 제외)의 연 순서만 본다.
/// 키보드 포커스·앞뒤 순서와는 무관하며, 열린 창이 하나도 없으면 기존처럼 새로 만든다.
enum BrowserDoubleTapWindowTarget: String, CaseIterable, Identifiable {
    case newest = "newest"
    case oldest = "oldest"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .newest: return "가장 나중에 연 창"
        case .oldest: return "가장 먼저 연 창"
        }
    }
}

/// 보조키 두 번 탭 제스처의 공통 판정 기준(한브라·비서·클립보드 감지기가 함께 쓴다).
enum ModifierTapGesture {
    /// 한 번 누른 키를 이 시간 안에 떼야 '탭'이다. 다른 입력 없이 이보다 오래 누르면 탭이 아니다.
    static let maxTapDuration: TimeInterval = 0.5

    /// 첫 탭을 뗀 뒤 두 번째 누름까지의 허용 간격. 사용자가 시스템 설정에서 정한 더블클릭 간격을 따르되 너무 짧거나 길지 않게 제한한다.
    @MainActor
    static var maxTapInterval: TimeInterval {
        min(max(NSEvent.doubleClickInterval, 0.5), 0.8)
    }

    /// 판정에 쓰는 보조키 비트. 상태로 유지되는 Caps Lock은 켜져 있어도 보조키 조합이 아니므로 제외한다
    /// (포함하면 Caps Lock이 켜진 동안 모든 탭이 '다른 보조키가 눌림'으로 취소된다).
    static func effectiveFlags(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        flags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
    }
}

/// 한브라 및 비서 호출용 전역 보조키 2회 연속 탭 제스처 감지기.
/// - 한브라 / 비서 각각 Command 두 번, Shift 두 번 또는 사용 안 함 선택 가능.
/// - 개별 유효 저장값 > 기존 단일 설정(BrowserDoubleTapModifier) 유효값 > 기본값(한브라 Shift 두 번, 비서 Command 두 번) 순으로 적용.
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
    private let windowTargetUserDefaultsKey = "BrowserDoubleTapWindowTarget"

    private var maxTapDuration: TimeInterval { ModifierTapGesture.maxTapDuration }
    private var maxTapInterval: TimeInterval { ModifierTapGesture.maxTapInterval }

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

    /// 두 번 누르기로 호출할 창(기본: 가장 나중에 연 창). 설정으로 저장되어 다음 실행에도 유지된다.
    @Published var windowTarget: BrowserDoubleTapWindowTarget {
        didSet { UserDefaults.standard.set(windowTarget.rawValue, forKey: windowTargetUserDefaultsKey) }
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
    private var lastHandledEventSignature: (keyCode: UInt16, flags: UInt) = (0, 0)
    private var isStarted = false

    // 같은 키 지정 시 첫 호출은 항상 주소줄, 다음은 비서, 다음은 주소줄 순환
    private enum CycleNext {
        case browserNext
        case assistantNext
    }
    private var cycleState: CycleNext = .browserNext

    private init() {
        // 우선순위: 개별 유효 저장값 > 기존 legacy 단일 유효값 > 신규 기본값(브라우저 Shift 두 번, 비서 Command 두 번)
        let legacyModifier = UserDefaults.standard.string(forKey: legacyUserDefaultsKey)
            .flatMap(BrowserDoubleTapModifier.init(rawValue:))

        let savedBrowser = UserDefaults.standard.string(forKey: browserUserDefaultsKey)
            .flatMap(BrowserDoubleTapModifier.init(rawValue:))
        let bMod = savedBrowser ?? legacyModifier ?? .shift

        let savedAssistant = UserDefaults.standard.string(forKey: assistantUserDefaultsKey)
            .flatMap(BrowserDoubleTapModifier.init(rawValue:))
        let aMod = savedAssistant ?? legacyModifier ?? .command

        self.browserModifier = bMod
        self.assistantModifier = aMod
        self.windowTarget = UserDefaults.standard.string(forKey: windowTargetUserDefaultsKey)
            .flatMap(BrowserDoubleTapWindowTarget.init(rawValue:)) ?? .newest
        self.isAccessibilityTrusted = AXIsProcessTrusted()
    }

    func updateAccessibilityStatus() {
        let trusted = AXIsProcessTrusted()
        let becameTrusted = trusted && !isAccessibilityTrusted
        isAccessibilityTrusted = trusted
        // 권한을 허용하기 전에 만든 전역 모니터는 허용 뒤에도 이벤트를 받지 못할 수 있으므로 다시 등록한다.
        if becameTrusted && isStarted {
            removeMonitors()
            installMonitors()
        }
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

        installMonitors()
    }

    private func installMonitors() {
        // 재등록 시 중복 모니터가 남지 않게 기존 모니터를 먼저 제거한다.
        removeMonitors()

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

        removeMonitors()

        if let obs = activationObserver {
            NotificationCenter.default.removeObserver(obs)
            activationObserver = nil
        }

        resetGesture()
    }

    private func removeMonitors() {
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localMouseMonitor { NSEvent.removeMonitor(m); localMouseMonitor = nil }
        if let m = globalMouseMonitor { NSEvent.removeMonitor(m); globalMouseMonitor = nil }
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

        // local/global 모니터가 동일 이벤트를 중복 처리하지 않도록 방지.
        // 시각만 같은 서로 다른 이벤트(두 보조키 동시 입력 등)를 버리지 않도록 키 코드와 플래그까지 같을 때만 중복으로 본다.
        let timestamp = event.timestamp
        let keyCode = event.keyCode
        let signature = (keyCode: keyCode, flags: event.modifierFlags.rawValue)
        if timestamp == lastHandledEventTimestamp,
           signature.keyCode == lastHandledEventSignature.keyCode,
           signature.flags == lastHandledEventSignature.flags {
            return
        }
        lastHandledEventTimestamp = timestamp
        lastHandledEventSignature = signature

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

        let flags = ModifierTapGesture.effectiveFlags(event.modifierFlags)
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
        let oldestFirst = windowTarget == .oldest

        if isBrowserKey && isAssistantKey {
            // 같은 키: 첫 주소줄(패널이 열려 있으면 닫기), 다음 비서 열기, 다음 닫고 주소줄 순환
            switch cycleState {
            case .browserNext:
                cycleState = .assistantNext
                // 호출 대상 창이 추가 브라우저 창이면 그 창만 앞으로 가져온다(그 밖에는 기존 열기 그대로).
                if !EmbeddedBrowser.openAdditionalInvocationTarget(oldestFirst: oldestFirst) {
                    EmbeddedBrowser.open()
                }
                UnifiedBrowserManager.shared.closeAssistantIfVisible(
                    requireActiveWindow: false,
                    additionalWindow: UnifiedBrowserManager.shared.invocationTargetWindow(oldestFirst: oldestFirst)
                        .flatMap { UnifiedBrowserManager.shared.isAdditionalBrowserWindow($0) ? $0 : nil })
            case .assistantNext:
                cycleState = .browserNext
                // 호출 대상 창이 추가 브라우저 창이면 비서 대화창을 그 창에 보인다.
                if !EmbeddedBrowser.openAssistantInAdditionalInvocationTarget(oldestFirst: oldestFirst, toggleClose: false) {
                    EmbeddedBrowser.openAssistant()
                }
            }
        } else if isBrowserKey {
            // 호출 대상 창이 추가 브라우저 창이면 기존 호출 방식(Shift: 주소 입력 중이면 라운지, Command: 앞에 있으면 라운지 토글, 아니면 앞으로 + 주소줄)을 그 창에만 적용한다.
            if EmbeddedBrowser.openAdditionalInvocationTarget(
                oldestFirst: oldestFirst,
                lounge: modifier == .shift ? .openIfAddressFocused : .toggleIfFrontmost) {
                return
            }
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
            // 호출 대상 창이 추가 브라우저 창이면 그 창 기준으로 보이면 닫고, 아니면 그 창에 비서를 보인다.
            if EmbeddedBrowser.openAssistantInAdditionalInvocationTarget(oldestFirst: oldestFirst, toggleClose: true) {
                return
            }
            if !UnifiedBrowserManager.shared.closeAssistantIfVisible() {
                EmbeddedBrowser.openAssistant()
            }
        }
    }
}
