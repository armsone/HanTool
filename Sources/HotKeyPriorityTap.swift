import AppKit
import Carbon.HIToolbox
import CoreGraphics

/// 한툴이 실행 중일 때 한툴의 활성 전역 단축키가 macOS·다른 앱의 같은 키보다 먼저 처리되게 하는 판정기.
/// 등록된 조합과 정확히 같은 키만 소비하고 나머지는 그대로 통과시킨다. 문자 값은 읽거나 기록하지 않는다.
/// 이벤트 탭 전용 스레드에서 부르므로 모든 상태는 잠금으로 보호한다.
final class HotKeyPriorityFilter: @unchecked Sendable {
    static let fnKeyCode: Int64 = 63
    /// macOS가 🌐 키를 단독으로 눌렀다 뗄 때 내는 키 코드. 이것을 소비해야 이모지·입력 소스 전환이 겹치지 않는다.
    static let globeKeyCode: Int64 = 179
    private static let maxTap: TimeInterval = 0.45
    private static let swallowWindow: TimeInterval = 0.3
    /// Fn 플래그가 키 자체에 붙어 오는 키(F1~F20, 방향키, Home/End/Page, 앞쪽 삭제)
    private static let functionKeys: Set<Int64> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
        123, 124, 125, 126, 115, 119, 116, 121, 117,
    ]

    private struct Entry {
        let owner: ObjectIdentifier
        let fire: @Sendable () -> Void
    }
    private let lock = NSLock()
    private var entries: [UInt64: [Entry]] = [:]
    private var consumed: Set<Int64> = []
    // 🌐 제스처: 몇 번째 단독 탭에서 한툴이 동작하는지(nil = 받아쓰기가 처리하지 않음)
    private var armedTaps: Int?
    private var fnDownAt: TimeInterval?
    private var priorTaps = 0
    private var lastReleaseAt: TimeInterval = -10
    private var swallowUntil: TimeInterval = -10

    private static func key(_ keyCode: Int64, command: Bool, shift: Bool, control: Bool, option: Bool) -> UInt64 {
        UInt64(keyCode) << 8 | (command ? 1 : 0) | (shift ? 2 : 0) | (control ? 4 : 0) | (option ? 8 : 0)
    }

    private static func key(keyCode: UInt32, carbonModifiers m: UInt32) -> UInt64 {
        key(Int64(keyCode), command: m & UInt32(cmdKey) != 0, shift: m & UInt32(shiftKey) != 0,
            control: m & UInt32(controlKey) != 0, option: m & UInt32(optionKey) != 0)
    }

    func add(owner: ObjectIdentifier, keyCode: UInt32, carbonModifiers: UInt32, fire: @escaping @Sendable () -> Void) {
        lock.lock(); defer { lock.unlock() }
        entries[Self.key(keyCode: keyCode, carbonModifiers: carbonModifiers), default: []].append(Entry(owner: owner, fire: fire))
    }

    func remove(owner: ObjectIdentifier) {
        lock.lock(); defer { lock.unlock() }
        entries = entries.compactMapValues { list in
            let kept = list.filter { $0.owner != owner }
            return kept.isEmpty ? nil : kept
        }
    }

    func setGlobeArm(_ taps: Int?) {
        lock.lock(); defer { lock.unlock() }
        armedTaps = taps
    }

    /// 탭이 잠시 꺼졌다 켜지면 뗌 이벤트를 놓쳤을 수 있으므로 진행 상태를 버린다.
    func reset() {
        lock.lock(); defer { lock.unlock() }
        consumed.removeAll()
        fnDownAt = nil; priorTaps = 0; swallowUntil = -10
    }

    /// true 면 이벤트를 소비한다.
    func shouldConsume(type: CGEventType, event: CGEvent, now: TimeInterval, secureInput: Bool) -> Bool {
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        lock.lock()
        switch type {
        case .flagsChanged:
            // 보조키 변화는 소비하지 않는다(눌림 상태가 어긋나지 않게).
            let others: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]
            if secureInput || code != Self.fnKeyCode || !flags.intersection(others).isEmpty {
                fnDownAt = nil; priorTaps = 0
            } else if flags.contains(.maskSecondaryFn) {
                swallowUntil = -10 // 새 탭이 시작되면 앞 제스처의 🌐 억제 창은 끝난다.
                if now - lastReleaseAt > Self.maxTap { priorTaps = 0 }
                fnDownAt = now
            } else if let down = fnDownAt {
                fnDownAt = nil
                if now - down <= Self.maxTap {
                    priorTaps += 1
                    lastReleaseAt = now
                    if let armed = armedTaps, priorTaps >= armed { priorTaps = 0; swallowUntil = now + Self.swallowWindow }
                } else { priorTaps = 0 }
            }
            lock.unlock()
            return false
        case .keyUp:
            // 한툴이 스스로 보낸 뗌은 통과시킨다.
            let own = event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
            let was = !own && consumed.remove(code) != nil
            lock.unlock()
            return was
        case .keyDown:
            break
        default:
            lock.unlock()
            return false
        }

        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        // 처음 누름을 소비한 키의 반복은 보조키를 먼저 떼었거나 그사이 해제돼도 끝까지 소비한다.
        if isRepeat, consumed.contains(code) {
            lock.unlock()
            return true
        }
        // 보안 입력 중에는 새로 가로채지 않는다(Carbon에 등록된 단축키는 기존대로 동작).
        if secureInput {
            fnDownAt = nil; priorTaps = 0; swallowUntil = -10
            lock.unlock()
            return false
        }

        if code == Self.globeKeyCode {
            let completing: Bool = {
                if now <= swallowUntil { return true }
                guard let armed = armedTaps, let down = fnDownAt, now - down <= Self.maxTap else { return false }
                return priorTaps + 1 >= armed
            }()
            if completing {
                consumed.insert(code)
                swallowUntil = -10 // 제스처 하나에 🌐 한 번만 억제한다.
            }
            lock.unlock()
            return completing
        }
        fnDownAt = nil; priorTaps = 0 // 다른 키가 섞이면 단독 탭이 아니다.

        if !isRepeat { consumed.remove(code) }
        let match = entries[Self.key(code, command: flags.contains(.maskCommand), shift: flags.contains(.maskShift),
                                     control: flags.contains(.maskControl), option: flags.contains(.maskAlternate))]?.first
        // Fn+조합키는 건드리지 않는다. 한툴이 스스로 보낸 키도 통과시킨다.
        guard let match,
              !flags.contains(.maskSecondaryFn) || Self.functionKeys.contains(code),
              event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else {
            lock.unlock()
            return false
        }
        if isRepeat {
            lock.unlock()
            return false
        }
        consumed.insert(code)
        lock.unlock()
        match.fire()
        return true
    }
}

private let hotKeyPriorityCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<HotKeyPriorityTap>.fromOpaque(userInfo).takeUnretainedValue().handle(type: type, event: event)
}

/// 판정기를 시스템 키 이벤트에 연결한다. 손쉬운 사용 권한이 없어 탭을 만들 수 없으면 기존 Carbon 등록만 동작한다.
/// 설정이나 권한은 바꾸지 않는다.
final class HotKeyPriorityTap: @unchecked Sendable {
    static let shared = HotKeyPriorityTap()

    let filter = HotKeyPriorityFilter()
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var thread: CaptureTapRunLoopThread?
    private var activationObserver: NSObjectProtocol?

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return tap != nil }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            filter.reset()
            lock.lock(); let port = tap; lock.unlock()
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let consume = filter.shouldConsume(type: type, event: event, now: ProcessInfo.processInfo.systemUptime,
                                           secureInput: IsSecureEventInputEnabled())
        return consume ? nil : Unmanaged.passUnretained(event)
    }

    /// 탭이 없으면 만든다. 권한이 나중에 허용된 경우를 위해 앱 전환 때 다시 시도한다.
    @MainActor
    @discardableResult
    func ensureInstalled() -> Bool {
        if activationObserver == nil {
            activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { _ in
                Task { @MainActor in HotKeyPriorityTap.shared.ensureInstalled() }
            }
        }
        if isActive { return true }
        guard AXIsProcessTrusted() else { return false }
        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
            | CGEventMask(1) << CGEventType.keyUp.rawValue
            | CGEventMask(1) << CGEventType.flagsChanged.rawValue
        let info = Unmanaged.passUnretained(self).toOpaque()
        func create(_ location: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(tap: location, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: mask, callback: hotKeyPriorityCallback, userInfo: info)
        }
        guard let port = create(.cghidEventTap) ?? create(.cgSessionEventTap),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else { return false }
        // 키 입력이 메인 스레드 정체에 묶이지 않도록 전용 런루프에서 처리한다.
        let runLoopThread = CaptureTapRunLoopThread(retaining: self)
        guard let loop = runLoopThread.start() else { CFMachPortInvalidate(port); return false }
        lock.lock(); tap = port; thread = runLoopThread; lock.unlock()
        CFRunLoopAddSource(loop, source, .commonModes)
        CFRunLoopWakeUp(loop)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }
}
