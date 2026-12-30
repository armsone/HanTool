import AppKit
import Carbon.HIToolbox

/// Carbon RegisterEventHotKey로 등록하는 전역 단축키 하나. 화면 번역(⌃⌥⇧⌘T), 창·시스템 단축키(WindowShortcuts) 등이
/// 각자 인스턴스를 가지며, 등록 실패(다른 앱과 충돌)와 해제를 따로 처리한다.
/// Carbon 등록만으로는 같은 키의 macOS 단축키를 앞설 수 없으므로, 손쉬운 사용 권한이 있으면 HotKeyPriorityTap이
/// 등록된 조합만 먼저 처리한다(그때 Carbon 콜백은 오지 않아 두 번 실행되지 않는다). 권한이 없으면 Carbon만 동작한다.
/// 콜백에는 자기 자신을 unretained로 넘기므로, 소유자(AppDelegate)가 앱 수명 동안
/// 이 객체를 강하게 붙잡고 종료 시 unregister()를 호출해야 한다.
@MainActor
final class GlobalHotKey {
    nonisolated static let displayString = "⌃⌥⇧⌘T"

    /// 메뉴 항목 keyEquivalent 표기용(실제 등록은 Carbon RegisterEventHotKey로 별도 수행됨)
    nonisolated static let screenKeyEquivalent = "t"
    nonisolated static let hotKeyModifierMask: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    nonisolated static let screenModifierMask = hotKeyModifierMask

    private static let signature: OSType = 0x5354_524E // 'STRN'
    nonisolated static let screenHotKeyID: UInt32 = 1
    nonisolated static let appearanceHotKeyID: UInt32 = 7

    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let keyCode: UInt32
    private let modifiers: UInt32
    nonisolated private let hotKeyID: UInt32
    let display: String
    private let action: () -> Void
    /// 메인 큐 예약 전에 콜백 안에서 즉시 실행할 선처리(메뉴 추적 중 화면 고정 시작 등). 어느 스레드에서도 안전해야 한다.
    nonisolated(unsafe) var immediate: (@Sendable () -> Void)?

    /// 등록 결과를 메뉴/진단에 표시하기 위한 상태 문구
    private(set) var statusDescription = "아직 켜지지 않음"
    private(set) var lastOSStatus: OSStatus?
    private(set) var isRegistered = false

    /// 기본값은 기존 화면 번역 단축키(⌃⌥⇧⌘T)
    init(keyCode: UInt32 = UInt32(kVK_ANSI_T),
         id: UInt32 = GlobalHotKey.screenHotKeyID,
         modifiers: UInt32 = UInt32(cmdKey | controlKey | optionKey | shiftKey),
         display: String = GlobalHotKey.displayString,
         action: @escaping () -> Void) {
        self.keyCode = keyCode
        self.hotKeyID = id
        self.modifiers = modifiers
        self.display = display
        self.action = action
    }

    func register() {
        guard !isRegistered else { return }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(event,
                                           EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID),
                                           nil,
                                           MemoryLayout<EventHotKeyID>.size,
                                           nil,
                                           &id)
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue()
            // 다른 인스턴스의 단축키 이벤트는 처리하지 않고 다음 처리기로 넘긴다.
            guard status == noErr, id.signature == GlobalHotKey.signature, id.id == hotKey.hotKeyID else {
                return OSStatus(eventNotHandledErr)
            }
            hotKey.immediate?()
            // 메뉴 추적 모드에서도 실행되도록 공통 모드로 예약한다.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { hotKey.action() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
            return noErr
        }, 1, &eventType, userData, &handlerRef)

        guard installStatus == noErr else {
            lastOSStatus = installStatus
            statusDescription = "\(display) 단축키를 켜지 못했습니다"
            return
        }

        let id = EventHotKeyID(signature: Self.signature, id: hotKeyID)
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status != noErr {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            handlerRef = nil
            hotKeyRef = nil
        }

        let priority = HotKeyPriorityTap.shared
        priority.filter.add(owner: ObjectIdentifier(self), keyCode: keyCode, carbonModifiers: modifiers) { [weak self] in
            guard let self else { return }
            self.immediate?()
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { self.action() }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
        if priority.ensureInstalled() || status == noErr {
            lastOSStatus = status == noErr ? nil : status
            isRegistered = true
            statusDescription = "\(display) 사용 중"
        } else {
            priority.filter.remove(owner: ObjectIdentifier(self))
            lastOSStatus = status
            if status == OSStatus(eventHotKeyExistsErr) {
                statusDescription = "\(display) 다른 앱에서 이미 쓰고 있습니다. 그 앱의 단축키를 바꾼 뒤 한툴을 다시 열어 주세요."
            } else {
                statusDescription = "\(display) 단축키를 켜지 못했습니다"
            }
        }
    }

    func unregister() {
        HotKeyPriorityTap.shared.filter.remove(owner: ObjectIdentifier(self))
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
        isRegistered = false
        statusDescription = "꺼짐"
    }
}
