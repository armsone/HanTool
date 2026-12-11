import AppKit
import ApplicationServices
import OSLog

private let eventTapLogger = Logger(subsystem: "com.local.screentranslator", category: "EventTap")

final class EventTapController {
    var onSpacePanKeyDown: ((CGEvent) -> Bool)?
    var beforeEvent: ((CGEventType, CGEvent, CGEventTapProxy) -> Bool)?
    var onKeyDown: ((CGEvent) -> Bool)?
    var onEmergencyUnlock: (() -> Void)?
    var shouldBlock: ((CGEventType) -> Bool)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var keyboardEventTap: CFMachPort?
    private var keyboardRunLoopSource: CFRunLoopSource?
    private var buttonBlockStates: [Int64: Bool] = [:]
    private var lastCallbackEndNanos: UInt64 = 0
    private var lastCallbackDurationMs: UInt64 = 0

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
            callback: trackpadGuardEventCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let keyboardSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, keyboardTap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CFRunLoopAddSource(CFRunLoopGetMain(), keyboardSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CGEvent.tapEnable(tap: keyboardTap, enable: true)
        eventTap = tap
        runLoopSource = source
        keyboardEventTap = keyboardTap
        keyboardRunLoopSource = keyboardSource
        return true
    }

    func stop() {
        if let source = keyboardRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let keyboardEventTap {
            CGEvent.tapEnable(tap: keyboardEventTap, enable: false)
            CFMachPortInvalidate(keyboardEventTap)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        keyboardRunLoopSource = nil
        keyboardEventTap = nil
        runLoopSource = nil
        eventTap = nil
        buttonBlockStates.removeAll()
    }

    fileprivate func handle(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let diagnosticsActivity: InputDelayDiagnostics.Activity = (type == .keyDown || type == .keyUp || type == .flagsChanged) ? .keyboard : .pointer
        let diagnosticsStart = InputDelayDiagnostics.shared.begin(diagnosticsActivity)
        defer { InputDelayDiagnostics.shared.end(diagnosticsActivity, diagnosticsStart) }
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            let pointerDisabled = eventTap.map { !CGEvent.tapIsEnabled(tap: $0) } ?? false
            let keyboardDisabled = keyboardEventTap.map { !CGEvent.tapIsEnabled(tap: $0) } ?? false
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
            if let keyboardEventTap {
                CGEvent.tapEnable(tap: keyboardEventTap, enable: true)
            }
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
            let block = shouldBlock?(type) == true
            if let buttonNumber {
                buttonBlockStates[buttonNumber] = block
            }
            return block ? nil : Unmanaged.passUnretained(event)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            let block = buttonNumber.flatMap { buttonBlockStates.removeValue(forKey: $0) } ?? (shouldBlock?(type) == true)
            return block ? nil : Unmanaged.passUnretained(event)
        default:
            return (shouldBlock?(type) == true) ? nil : Unmanaged.passUnretained(event)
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
