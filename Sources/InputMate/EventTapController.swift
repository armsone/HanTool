import AppKit
import ApplicationServices
import OSLog

private let eventTapLogger = Logger(subsystem: "com.local.screentranslator", category: "EventTap")

final class EventTapController {
    var onSpacePanKeyDown: ((CGEvent) -> Bool)?
    var beforeEvent: ((CGEventType, CGEvent, CGEventTapProxy) -> Bool)?
    var onKeyDown: ((CGEvent) -> Bool)?
    var onEmergencyUnlock: (() -> Void)?
    var shouldBlock: ((CGEventType, CGEvent) -> Bool)?
    /// 메인 스레드가 바빠 키 이벤트를 처리하지 못해 그대로 통과시킨 경우, 메인 스레드가 풀린 뒤 한 번 호출된다.
    /// 교정 엔진 등 키 순서를 추적하는 상태가 어긋나므로 초기화하는 용도다.
    var onKeyboardEventSkipped: (() -> Void)?
    /// 건너뛴 keyDown도 타이핑 잠금에는 반영해야 하므로 키 코드와 수식키만 넘긴다(저장·기록하지 않는다).
    var onSkippedKeyDown: ((CGKeyCode, CGEventFlags) -> Void)?
    /// 키를 뗀 키 코드와 탭이 받은 시점의 단조시각(ns). 메인 스레드에 비동기로만 알린다(저장·기록하지 않는다).
    var onKeyUp: ((CGKeyCode, UInt64) -> Void)?

    /// 이 앱이 만들어 보낸 키(교정 입력 등)는 사용자가 실제로 누른 키가 아니다.
    static func isOwnSyntheticEvent(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(ProcessInfo.processInfo.processIdentifier)
    }

    /// 키보드 탭이 메인 스레드를 기다리는 최대 시간. 메인 스레드가 이 시간 안에 해당 키 처리를 시작하지 못하면
    /// 키는 변경 없이 즉시 통과한다. 이미 처리를 시작한 키는 끝날 때까지 기다리므로 중복 처리나 이중 입력이 없다.
    static let keyboardMainThreadStartDeadline: TimeInterval = 0.04

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    // 세션 탭에 도달하기 전에 커서가 이미 움직일 수 있어, 잠금 중에만 켜는 HID 선단 탭을 따로 둔다.
    private var hidPointerTap: CFMachPort?
    private var hidPointerRunLoopSource: CFRunLoopSource?
    private var pointerLockActive = false
    // 이벤트를 차단해도 커서 좌표는 움직일 수 있어, 잠금 진입 순간의 좌표를 한 번만 저장한다(잠금 중 키 입력으로 갱신하지 않는다).
    private var pointerLockAnchor: CGPoint?
    private var keyboardEventTap: CFMachPort?
    private var keyboardRunLoopSource: CFRunLoopSource?
    private var buttonBlockStates: [Int64: Bool] = [:]
    private var lastCallbackEndNanos: UInt64 = 0
    private var lastCallbackDurationMs: UInt64 = 0
    // 키보드 탭은 시스템 전체 키 입력을 동기로 거치므로 메인 스레드 정체와 분리된 전용 스레드의 런루프에서 처리한다.
    private let stateLock = NSLock()
    private var keyboardThread: Thread?
    private var keyboardRunLoop: CFRunLoop?

    var isRunning: Bool { eventTap != nil && keyboardEventTap != nil }

    func start() -> Bool {
        guard !isRunning else { return true }

        let types: [CGEventType] = [
            .mouseMoved,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
            .scrollWheel,
            .tabletPointer, .tabletProximity
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: trackpadGuardEventCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        let keyboardMask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        guard let keyboardTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: keyboardMask,
            callback: keyboardGuardEventCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let keyboardSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyboardTap, 0)

        // 키보드 탭 전용 스레드: 런루프가 준비될 때까지 기다린 뒤 소스를 등록한다.
        let ready = DispatchSemaphore(value: 0)
        let box = RunLoopBox()
        let thread = Thread {
            box.runLoop = CFRunLoopGetCurrent()
            // 소스가 없으면 런루프가 바로 끝나므로, 소스 등록 전까지 유지할 빈 포트를 둔다.
            var keepAlive = CFRunLoopSourceContext()
            keepAlive.perform = { _ in }
            let anchor = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &keepAlive)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), anchor, .commonModes)
            ready.signal()
            CFRunLoopRun()
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), anchor, .commonModes)
        }
        thread.name = "com.hantool.InputMate.KeyboardTap"
        thread.qualityOfService = .userInteractive
        thread.start()
        guard ready.wait(timeout: .now() + 2) == .success, let keyboardLoop = box.runLoop else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CGEvent.tapEnable(tap: keyboardTap, enable: false)
            CFMachPortInvalidate(tap)
            CFMachPortInvalidate(keyboardTap)
            return false
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopAddSource(keyboardLoop, keyboardSource, .commonModes)
        CFRunLoopWakeUp(keyboardLoop)
        stateLock.lock()
        eventTap = tap
        runLoopSource = source
        keyboardEventTap = keyboardTap
        keyboardRunLoopSource = keyboardSource
        keyboardThread = thread
        keyboardRunLoop = keyboardLoop
        stateLock.unlock()
        CGEvent.tapEnable(tap: tap, enable: true)
        CGEvent.tapEnable(tap: keyboardTap, enable: true)
        startHIDPointerTap()
        return true
    }

    /// 생성에 실패해도 기존 세션 탭이 그대로 차단을 담당한다. 버튼 이벤트는 세션 탭에서만 다룬다.
    private func startHIDPointerTap() {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel, .tabletPointer, .tabletProximity
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: hidPointerGuardEventCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        // 메인 런루프에 둔다: 메인이 멈추면 시스템이 탭을 시간 초과로 끄므로 포인터가 영구히 잠기지 않는다.
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        hidPointerTap = tap
        hidPointerRunLoopSource = source
        CGEvent.tapEnable(tap: tap, enable: pointerLockActive)
    }

    func setPointerLock(_ locked: Bool) {
        if !locked {
            pointerLockAnchor = nil
        } else if !pointerLockActive {
            pointerLockAnchor = CGEvent(source: nil)?.location
        }
        pointerLockActive = locked
        if let hidPointerTap { CGEvent.tapEnable(tap: hidPointerTap, enable: locked) }
    }

    fileprivate func handleHIDPointer(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if pointerLockActive, let hidPointerTap { CGEvent.tapEnable(tap: hidPointerTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        return filterPointer(type: type, event: event)
    }

    /// 버튼 이외의 포인터 이벤트를 거른다. 이동·드래그를 차단할 때는 콜백 안에서 즉시 고정 좌표를 복원한다.
    /// 워프는 이벤트를 만들지 않아 반복 호출이 생기지 않고, 타이머나 지연 복원은 두지 않는다.
    private func filterPointer(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let block = shouldBlock?(type, event) == true
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard let anchor = pointerLockAnchor else { break }
            if !block {
                // 캡처 선택·이동 차단 OFF처럼 통과시킨 이동은 따라가, 이후 차단 때 예전 좌표로 끌고 가지 않는다.
                pointerLockAnchor = event.location
            } else if CGEvent(source: nil)?.location != anchor || event.location != anchor {
                CGWarpMouseCursorPosition(anchor)
            }
        default:
            break
        }
        return block ? nil : Unmanaged.passUnretained(event)
    }

    private final class RunLoopBox: @unchecked Sendable {
        var runLoop: CFRunLoop?
    }

    func stop() {
        stateLock.lock()
        let loop = keyboardRunLoop
        keyboardRunLoop = nil
        keyboardThread = nil
        stateLock.unlock()
        if let source = keyboardRunLoopSource {
            if let loop { CFRunLoopRemoveSource(loop, source, .commonModes) }
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let source = hidPointerRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let hidPointerTap {
            CGEvent.tapEnable(tap: hidPointerTap, enable: false)
            CFMachPortInvalidate(hidPointerTap)
        }
        hidPointerRunLoopSource = nil
        hidPointerTap = nil
        pointerLockActive = false
        pointerLockAnchor = nil
        if let keyboardEventTap {
            CGEvent.tapEnable(tap: keyboardEventTap, enable: false)
            CFMachPortInvalidate(keyboardEventTap)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        stateLock.lock()
        keyboardRunLoopSource = nil
        keyboardEventTap = nil
        stateLock.unlock()
        runLoopSource = nil
        eventTap = nil
        buttonBlockStates.removeAll()
        if let loop { CFRunLoopStop(loop) }
    }

    fileprivate func handleTapDisabled(type: CGEventType, nowNanos: UInt64) {
        let pointerDisabled = eventTap.map { !CGEvent.tapIsEnabled(tap: $0) } ?? false
        let keyboardDisabled = keyboardTapSnapshot().map { !CGEvent.tapIsEnabled(tap: $0) } ?? false
        let tapKind: String
        switch (pointerDisabled, keyboardDisabled) {
        case (true, true): tapKind = "both"
        case (true, false): tapKind = "pointer"
        case (false, true): tapKind = "keyboard"
        case (false, false): tapKind = "unknown"
        }
        let sinceLastEndMs = lastCallbackEndNanos > 0 && nowNanos >= lastCallbackEndNanos
            ? (nowNanos - lastCallbackEndNanos) / 1_000_000
            : 0
        eventTapLogger.warning(
            "Event tap disabled by system (type: \(type.rawValue, privacy: .public), tap: \(tapKind, privacy: .public), lastCallbackMs: \(self.lastCallbackDurationMs, privacy: .public), sinceLastEndMs: \(sinceLastEndMs, privacy: .public)), re-enabling"
        )
        buttonBlockStates.removeAll()
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: true)
        }
        if let keyboardTap = keyboardTapSnapshot() {
            CGEvent.tapEnable(tap: keyboardTap, enable: true)
        }
    }

    fileprivate func keyboardTapSnapshot() -> CFMachPort? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return keyboardEventTap
    }

    /// 키보드 탭 전용 스레드에서 호출된다. 키 처리는 메인 스레드 상태를 쓰므로 메인으로 넘기되,
    /// 메인이 `keyboardMainThreadStartDeadline` 안에 시작하지 못하면 이벤트를 변경 없이 통과시켜 시스템 전체 키 입력이 밀리지 않게 한다.
    fileprivate func handleKeyboard(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // 재활성화는 스레드 안전하며 즉시 해야 하므로 여기서 하고, 로그와 포인터 탭 복구는 메인에서 한다.
            if let keyboardTap = keyboardTapSnapshot() {
                CGEvent.tapEnable(tap: keyboardTap, enable: true)
            }
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            DispatchQueue.main.async { [weak self] in
                self?.handleTapDisabled(type: type, nowNanos: nowNanos)
                self?.onKeyboardEventSkipped?()
            }
            return Unmanaged.passUnretained(event)
        }

        // 키를 뗀 이벤트는 소비하지 않고 메인 스레드도 기다리지 않는다. 잠금 해제 시각 계산용 값만 비동기로 넘긴다.
        // 메인 큐는 순서를 지키므로 같은 키의 keyDown 처리보다 먼저 실행되지 않는다.
        if type == .keyUp {
            if !Self.isOwnSyntheticEvent(event) {
                let upNanos = DispatchTime.now().uptimeNanoseconds
                let upKeyCode = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
                DispatchQueue.main.async { [weak self] in
                    self?.onKeyUp?(upKeyCode, upNanos)
                }
            }
            return Unmanaged.passUnretained(event)
        }

        let handoff = KeyboardHandoff()
        let unmanagedEvent = Unmanaged.passUnretained(event)
        // 통과된 이벤트는 나중에 읽을 수 없으므로 필요한 값만 미리 복사한다.
        let keyCode = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        let isOwnSynthetic = Self.isOwnSyntheticEvent(event)
        DispatchQueue.main.async { [self] in
            guard handoff.claim() else {
                // 시간 안에 시작하지 못해 이미 통과된 키다. 키 순서를 추적하는 상태만 안전하게 비운다.
                if type == .keyDown {
                    self.onKeyboardEventSkipped?()
                    if !isOwnSynthetic { self.onSkippedKeyDown?(keyCode, flags) }
                }
                return
            }
            let result = self.handle(proxy: proxy, type: type, event: unmanagedEvent.takeUnretainedValue())
            handoff.finish(consumed: result == nil)
        }

        if handoff.waitForClaim(deadline: Self.keyboardMainThreadStartDeadline) {
            return handoff.waitForResult() ? nil : unmanagedEvent
        }
        return unmanagedEvent
    }

    fileprivate func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let diagnosticsActivity: InputDelayDiagnostics.Activity = (type == .keyDown || type == .keyUp || type == .flagsChanged) ? .keyboard : .pointer
        let diagnosticsStart = InputDelayDiagnostics.shared.begin(diagnosticsActivity)
        defer { InputDelayDiagnostics.shared.end(diagnosticsActivity, diagnosticsStart) }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            handleTapDisabled(type: type, nowNanos: nowNanos)
            return Unmanaged.passUnretained(event)
        }

        defer {
            let endNanos = DispatchTime.now().uptimeNanoseconds
            lastCallbackDurationMs = endNanos >= nowNanos ? (endNanos - nowNanos) / 1_000_000 : 0
            lastCallbackEndNanos = endNanos
        }

        if type == .keyDown {
            let emergencyModifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand]
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == 53 && event.flags.intersection(emergencyModifiers) == emergencyModifiers {
                onEmergencyUnlock?()
                return Unmanaged.passUnretained(event)
            }
            if keyCode == 49, onSpacePanKeyDown?(event) == true {
                return Unmanaged.passUnretained(event)
            }
        }

        if beforeEvent?(type, event, proxy) == true {
            return nil
        }

        if type == .keyDown {
            if onKeyDown?(event) == true {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        let buttonNumber: Int64?
        switch type {
        case .leftMouseDown, .leftMouseUp:
            buttonNumber = 0
        case .rightMouseDown, .rightMouseUp:
            buttonNumber = 1
        case .otherMouseDown, .otherMouseUp:
            buttonNumber = event.getIntegerValueField(.mouseEventButtonNumber)
        default:
            buttonNumber = nil
        }

        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            let block = shouldBlock?(type, event) == true
            if let buttonNumber {
                buttonBlockStates[buttonNumber] = block
            }
            return block ? nil : Unmanaged.passUnretained(event)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let block = buttonNumber.flatMap { buttonBlockStates.removeValue(forKey: $0) } ?? (shouldBlock?(type, event) == true)
            return block ? nil : Unmanaged.passUnretained(event)
        default:
            return filterPointer(type: type, event: event)
        }
    }
}

private func trackpadGuardEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<EventTapController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.handle(proxy: proxy, type: type, event: event)
}

private func keyboardGuardEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<EventTapController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.handleKeyboard(proxy: proxy, type: type, event: event)
}

private func hidPointerGuardEventCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<EventTapController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.handleHIDPointer(type: type, event: event)
}

/// 키보드 탭 스레드와 메인 스레드 사이의 한 번짜리 인계. 메인이 먼저 시작하면(claim) 탭 스레드는 끝날 때까지 기다리고,
/// 탭 스레드가 먼저 포기하면(abandon) 메인은 그 이벤트를 건드리지 않는다. 둘 중 한쪽만 이긴다.
private final class KeyboardHandoff: @unchecked Sendable {
    private enum State { case pending, running, abandoned }
    private let lock = NSLock()
    private var state = State.pending
    private var consumed = false
    private let claimed = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    /// 메인 스레드: 아직 포기되지 않았을 때만 처리를 시작한다.
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .pending else { return false }
        state = .running
        claimed.signal()
        return true
    }

    func finish(consumed: Bool) {
        lock.lock()
        self.consumed = consumed
        lock.unlock()
        finished.signal()
    }

    /// 탭 스레드: 마감 안에 메인이 시작했으면 true. 아니면 포기를 시도하고, 그 사이 메인이 시작했다면 true.
    func waitForClaim(deadline: TimeInterval) -> Bool {
        if claimed.wait(timeout: .now() + deadline) == .success { return true }
        lock.lock()
        defer { lock.unlock() }
        if state == .pending {
            state = .abandoned
            return false
        }
        return true
    }

    func waitForResult() -> Bool {
        finished.wait()
        lock.lock()
        defer { lock.unlock() }
        return consumed
    }
}
