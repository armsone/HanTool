import AppKit
import ApplicationServices
import CoreGraphics

/// ⌘만 누른 한 손가락이 트랙패드 가장자리에 있는 동안에만 포인터를 숨기고 그 자리에 붙잡는다.
///
/// - 포인터 고정(지금 위치 기준)과 조작(가장자리에서 시작한 접촉만)은 따로 판단한다. 고정이 한 번이라도 풀리면
///   그 접촉의 조작은 끝나지만, 가장자리에 다시 들어오면 고정은 다시 건다.
/// - 고정 여부는 원본 터치 프레임 스레드(`ingest`)가 정한다. 메인 스레드를 거치면 지연되는 동안 커서가 새고,
///   감시 타이머가 프레임 끊김으로 오인해 푼 뒤 다시 걸 경로가 없었다.
/// - 이동 이벤트 탭은 기능이 켜져 있는 동안 미리 만들어 두고, 고정 중이 아니면 모두 통과시킨다.
///   첫 프레임 뒤에 탭을 만들면 준비되기 전의 이동이 그대로 지나간다.
/// - `CGAssociateMouseAndMouseCursorPosition(0)`으로 트랙패드와 커서를 분리하고, 한툴이 뒤에 있어 분리가
///   듣지 않는 경우를 위해 전용 큐의 타이머가 벗어난 커서만 되돌린다. 워프는 이벤트를 만들지 않아 되먹임이 없다.
/// - ⌘를 누른 채 좌·우·하단 가장자리에서 시작한 한 손가락 조작 중의 버튼 누름은 같은 탭에서 버리고, 그 버튼의
///   끌기와 뗌은 세션이 먼저 끝나도(손·⌘를 먼저 떼도) 짝이 맞게 버린다. 이전부터 누른 버튼은 건드리지 않는다.
/// - 탭은 손쉬운 사용 권한이 이미 있을 때만 만든다(권한을 요청하지 않는다).
/// - 해제는 호출 측 외에도 감시 타이머(⌘ 해제, 터치 프레임 끊김), 잠자기·화면 잠자기·사용자 전환·종료 알림이
///   보장한다. 타이머는 메인 스레드와 무관하게 돈다. 프로세스가 비정상 종료하면 macOS가 분리를 되돌린다.
final class TrackpadPointerLock: @unchecked Sendable {
    static let shared = TrackpadPointerLock()

    /// 터치 프레임이 이 시간 넘게 오지 않으면 입력이 유실된 것으로 보고 푼다.
    private static let frameTimeout: TimeInterval = 0.25
    /// 가장자리에서 끊긴 신호가 이 시간 안에 가장자리에서 다시 오면 같은 접촉으로 잇는다.
    private static let bridgeTimeout: TimeInterval = 0.2

    /// 메인 처리로 넘기는 한 프레임. 영역은 접촉 시작 때 여기서 한 번만 판단한다.
    struct Frame: Sendable {
        let generation: UInt64
        let zone: TrackpadEdgeZone?
        let contacts: [MultitouchMonitor.Contact]
        /// 시작 뒤 조건이 한 번이라도 깨진 접촉. 조작을 취소해야 한다.
        var blocked = false
    }

    private struct Touch {
        var finger: Int32
        let zone: TrackpadEdgeZone?
        var x: Double
        var y: Double
        /// 손을 모두 뗄 때까지 조작하지 않는다.
        var actionBlocked = false
        /// 키·클릭·끌기·취소 뒤. 가장자리를 벗어나거나 ⌘를 떼기 전에는 다시 고정하지 않는다.
        var suppressed = false
        /// 신호가 끊긴 시각. 잇기를 기다리는 동안에만 값이 있다.
        var liftedAt: TimeInterval?
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "hantool.trackpad-pointer-lock", qos: .userInteractive)
    private var anchor: CGPoint?
    private var lastFrame: TimeInterval = 0
    private var engagedAt: TimeInterval = 0
    /// 성공한 숨김이 있을 때만 true. 그때만 한 번 다시 보인다.
    private var cursorHidden = false
    private var timer: DispatchSourceTimer?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapLoop: CFRunLoop?
    private var enabled = false
    /// 누름을 버린 버튼 번호. 짝이 맞는 뗌까지 끌기와 뗌을 버린다.
    private var swallowedButtons: Set<Int64> = []
    /// 마지막으로 누름을 버린 시각. 그때까지의 클릭은 취소 사유로 세지 않는다.
    private var swallowedAt: TimeInterval = 0
    private var topCount = 0
    private var sizes = TrackpadEdgeSizes.standard
    /// 지금 접촉 중인 손가락.
    private var touch: Touch?
    private var generation: UInt64 = 0
    /// 끊긴 접촉이 시간 안에 돌아오지 않았을 때 손 뗌을 알린다.
    private var onLift: (@Sendable (UInt64) -> Void)?

    private init() {
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            _ = workspace.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.release() }
        }
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                   object: nil, queue: nil) { [weak self] _ in self?.release() }
    }

    static var onlyCommandHeld: Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        return flags.contains(.maskCommand)
            && flags.intersection([.maskShift, .maskControl, .maskAlternate]).isEmpty
    }

    /// 영역 크기가 바뀌었으면 true. 진행 중인 접촉의 조작은 끝내고 고정을 풀며, 다음 프레임이 새 크기로 다시 판단한다.
    @discardableResult
    func configure(topCount: Int, sizes: TrackpadEdgeSizes) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.topCount = topCount
        guard self.sizes != sizes else { return false }
        self.sizes = sizes
        touch?.actionBlocked = true
        releaseLocked()
        return true
    }

    /// 기능을 켤 때 부른다. 탭을 미리 준비한다.
    func prepare(onLift: @escaping @Sendable (UInt64) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        enabled = true
        self.onLift = onLift
        installTapLocked()
    }

    /// 기능을 끌 때 부른다. 뒤늦게 도착한 프레임은 무시된다.
    func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        enabled = false
        onLift = nil
        touch = nil
        releaseLocked()
        // 버린 누름의 뗌이 남아 있으면 그 뗌까지 버린 뒤 탭을 없앤다.
        if swallowedButtons.isEmpty { removeTapLocked() }
    }

    /// 터치 프레임 스레드에서 매 프레임 부른다. nil이면 꺼져 있거나 끊긴 접촉을 기다리는 중이라 넘길 것이 없다.
    func ingest(_ contacts: [MultitouchMonitor.Contact]) -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard let contact = contacts.first else {
            // 끝선에 걸친 손가락은 신호가 잠깐 사라질 수 있다. 가장자리에서 고정 중이면 바로 풀지 않는다.
            if let current = touch, current.liftedAt != nil || canBridgeLocked(current),
               Self.onlyCommandHeld {
                if current.liftedAt == nil {
                    touch?.liftedAt = now
                    scheduleLiftLocked(liftedAt: now)
                }
                return nil
            }
            touch = nil
            releaseLocked()
            return Frame(generation: generation, zone: nil, contacts: [])
        }
        let single = contacts.count == 1
        let command = Self.onlyCommandHeld
        if let current = touch, current.liftedAt != nil || (single && current.finger != contact.id) {
            if single, Self.continues(current, with: contact, now: now, sizes: sizes) {
                touch?.finger = contact.id
                touch?.liftedAt = nil
            } else if current.liftedAt != nil {
                // 이어지지 않는 접촉이면 이전 것은 끝났다. 아래에서 새 접촉으로 판단한다.
                touch = nil
                releaseLocked()
            } else {
                // 손을 모두 떼지 않고 손가락이 바뀌었다. 조작은 끝내고 고정만 다시 판단한다.
                touch?.finger = contact.id
                touch?.actionBlocked = true
            }
        }
        if touch == nil {
            generation &+= 1
            // 조작은 ⌘를 누른 채 가장자리에서 시작한 접촉만 한다.
            let zone = single && command ? TrackpadEdgeGeometry.zone(x: contact.x, y: contact.y, topCount: topCount, sizes: sizes) : nil
            touch = Touch(finger: contact.id, zone: zone, x: contact.x, y: contact.y)
        }

        let inEdge = single && TrackpadEdgeGeometry.isInEdge(x: contact.x, y: contact.y, sizes: sizes)
        if single {
            touch?.x = contact.x
            touch?.y = contact.y
        }
        if !single || !command || !inEdge { touch?.actionBlocked = true }
        if !command || (single && !inEdge) { touch?.suppressed = false }

        if command, inEdge, touch?.suppressed == false {
            lastFrame = now
            if anchor != nil, Self.otherInput(since: engagedAt, clicksSince: max(engagedAt, swallowedAt)) {
                suppressLocked()
            } else {
                // 프레임이 잠시 끊겨 감시 타이머가 풀었더라도 같은 접촉이면 다시 고정한다.
                engageLocked()
            }
        } else {
            releaseLocked()
        }
        return Frame(generation: generation, zone: touch?.zone, contacts: contacts,
                     blocked: touch?.actionBlocked ?? false)
    }

    /// 상단에서 시작한 접촉은 탭 전용이라 잇지 않는다(손 뗌을 늦추면 탭 실행을 놓친다).
    /// 가장자리(설정한 영역 크기) 밖에서 뗀 손가락은 바로 푼다.
    private func canBridgeLocked(_ touch: Touch) -> Bool {
        if case .top? = touch.zone { return false }
        return anchor != nil && TrackpadEdgeGeometry.isInEdge(x: touch.x, y: touch.y, sizes: sizes)
    }

    /// ID가 바뀌었거나 잠깐 끊긴 신호가 가장자리 근처에서 이어지는지.
    private static func continues(_ touch: Touch, with contact: MultitouchMonitor.Contact,
                                  now: TimeInterval, sizes: TrackpadEdgeSizes) -> Bool {
        guard TrackpadEdgeGeometry.isInEdge(x: contact.x, y: contact.y, sizes: sizes) else { return false }
        let distance = hypot(contact.x - touch.x, contact.y - touch.y)
        guard let liftedAt = touch.liftedAt else { return distance <= 0.12 }
        return now - liftedAt < bridgeTimeout && distance <= 0.2
    }

    /// 고정 중에 일반 키를 눌렀거나 (버리지 않은) 클릭을 했는지.
    private static func otherInput(since start: TimeInterval, clicksSince clickStart: TimeInterval) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < now - start {
            return true
        }
        return [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown].contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < now - clickStart
        }
    }

    /// 마지막으로 클릭을 버린 시각(없으면 0).
    var lastSwallowedClick: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return swallowedAt
    }

    private func scheduleLiftLocked(liftedAt: TimeInterval) {
        let expected = generation
        queue.asyncAfter(deadline: .now() + Self.bridgeTimeout) { [weak self] in
            self?.expireLift(generation: expected, liftedAt: liftedAt)
        }
    }

    private func expireLift(generation expected: UInt64, liftedAt: TimeInterval) {
        lock.lock()
        guard generation == expected, touch?.liftedAt == liftedAt else { return lock.unlock() }
        touch = nil
        releaseLocked()
        let notify = onLift
        lock.unlock()
        notify?(expected)
    }

    /// 메인 처리에서 접촉을 취소했을 때. 늦게 도착한 이전 접촉의 취소는 새 접촉을 풀지 않는다.
    func block(_ generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if generation == self.generation { suppressLocked() }
    }

    /// 길게 대기 판정용. 그 접촉이 지금도 끊김·취소 없이 닿아 있는지(메인 처리 지연과 무관한 최신 상태).
    func isHolding(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, generation == self.generation, let touch, touch.liftedAt == nil,
              !touch.actionBlocked else { return false }
        return ProcessInfo.processInfo.systemUptime - lastFrame < Self.frameTimeout
    }

    /// 장치 연결 종료·잠자기·앱 종료. 고정돼 있지 않으면 접촉 상태만 지운다. 어느 스레드에서 몇 번 불러도 된다.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        touch = nil
        releaseLocked()
    }

    private func suppressLocked() {
        touch?.actionBlocked = true
        touch?.suppressed = true
        releaseLocked()
    }

    private func engageLocked() {
        guard anchor == nil else { return }
        // 버튼을 누른 끌기 중에는 고정하지 않는다(여기서 버린 버튼은 제외).
        let dragging = [CGMouseButton.left, .right].contains {
            !swallowedButtons.contains(Int64($0.rawValue))
                && CGEventSource.buttonState(.combinedSessionState, button: $0)
        }
        guard !dragging else { return suppressLocked() }
        // 권한이 나중에 허용됐거나 탭이 무효화·비활성화된 경우를 복구한다.
        installTapLocked()
        // 순간이동하지 않도록 항상 지금 위치를 기준으로 잡는다.
        guard let location = CGEvent(source: nil)?.location else { return }
        anchor = location
        engagedAt = ProcessInfo.processInfo.systemUptime
        CGAssociateMouseAndMouseCursorPosition(0)
        if !cursorHidden {
            Self.allowBackgroundCursorControl
            cursorHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    /// 한툴이 뒤에 있어도 커서 숨김이 적용되게 창 서버 연결 속성을 한 번 켠다. 함수를 못 찾으면 건너뛴다.
    private static let allowBackgroundCursorControl: Void = {
        typealias Connection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let global = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let connectionSymbol = dlsym(global, "CGSMainConnectionID"),
              let propertySymbol = dlsym(global, "CGSSetConnectionProperty") else { return }
        let connection = unsafeBitCast(connectionSymbol, to: Connection.self)()
        _ = unsafeBitCast(propertySymbol, to: SetProperty.self)(
            connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }()

    private func releaseLocked() {
        guard anchor != nil else { return }
        timer?.cancel()
        timer = nil
        holdLocked()
        anchor = nil
        // 다시 연결하면 워프 직후의 입력 억제 시간도 함께 풀린다.
        CGAssociateMouseAndMouseCursorPosition(1)
        if cursorHidden {
            cursorHidden = false
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    /// 벗어난 경우에만 되돌린다.
    private func holdLocked() {
        guard let anchor, let now = CGEvent(source: nil)?.location,
              abs(now.x - anchor.x) > 0.5 || abs(now.y - anchor.y) > 0.5 else { return }
        CGWarpMouseCursorPosition(anchor)
        // 워프가 거는 입력 억제(⌘ 해제 지연 등)를 없앤 뒤 다시 분리한다.
        CGAssociateMouseAndMouseCursorPosition(1)
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    private func tick() {
        lock.lock()
        defer { lock.unlock() }
        guard anchor != nil else { return }
        guard Self.onlyCommandHeld else {
            touch?.actionBlocked = true
            return releaseLocked()
        }
        guard !Self.otherInput(since: engagedAt, clicksSince: max(engagedAt, swallowedAt)) else {
            return suppressLocked()
        }
        guard ProcessInfo.processInfo.systemUptime - lastFrame < Self.frameTimeout else { return releaseLocked() }
        holdLocked()
    }

    private func removeTapLocked() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let tapLoop {
            if let tapSource { CFRunLoopRemoveSource(tapLoop, tapSource, .commonModes) }
            CFRunLoopStop(tapLoop)
        }
        tap = nil
        tapSource = nil
        tapLoop = nil
        swallowedButtons = []
    }

    /// 탭은 전용 스레드에서 돌려 메인 스레드가 바빠도 포인터 입력이 밀리지 않게 한다. lock을 잡은 채 부른다.
    private func installTapLocked() {
        if let tap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        removeTapLocked()
        guard AXIsProcessTrusted() else { return }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                    .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                    .leftMouseUp, .rightMouseUp, .otherMouseUp]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<TrackpadPointerLock>.fromOpaque(info).takeUnretainedValue()
            return owner.consume(type, button: event.getIntegerValueField(.mouseEventButtonNumber))
                ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        self.tap = tap
        tapSource = source
        let thread = Thread { [weak self] in
            guard let self, let loop = CFRunLoopGetCurrent() else { return }
            self.lock.lock()
            // 스레드가 뜨기 전에 이미 풀렸으면 런루프를 돌리지 않는다.
            guard self.tap === tap else { return self.lock.unlock() }
            self.tapLoop = loop
            CFRunLoopAddSource(loop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            self.lock.unlock()
            // 해제와 실행 사이의 경합으로 정지 신호를 놓쳐도 스레드가 남지 않게 짧게 나눠 돈다.
            while CFMachPortIsValid(tap) {
                if CFRunLoopRunInMode(.defaultMode, 0.25, false) == .finished { break }
            }
        }
        thread.name = "com.hantool.TrackpadPointerLock"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// 좌·우·하단에서 시작해 지금도 고정·조작 중인 한 손가락 세션인지. 클릭은 이때만 버린다.
    private var protectsClicksLocked: Bool {
        guard enabled, anchor != nil, let touch, !touch.actionBlocked, !touch.suppressed,
              touch.liftedAt != nil || ProcessInfo.processInfo.systemUptime - lastFrame < Self.frameTimeout,
              Self.onlyCommandHeld else { return false }
        switch touch.zone {
        case .left?, .right?, .bottom?: return true
        default: return false
        }
    }

    private func consume(_ type: CGEventType, button: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // 시스템이 탭을 끄면 바로 다시 켠다. 그대로 두면 남은 접촉 동안 이동이 통과한다.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if enabled || !swallowedButtons.isEmpty, let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // 뗌을 놓쳐 남은 기록은 새 누름에서 지운다. 일반 클릭은 그대로 통과한다.
            swallowedButtons.remove(button)
            guard protectsClicksLocked else { return false }
            swallowedButtons.insert(button)
            swallowedAt = ProcessInfo.processInfo.systemUptime
            holdLocked()
            return true
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard swallowedButtons.remove(button) != nil else { return false }
            if !enabled, swallowedButtons.isEmpty { removeTapLocked() }
            return true
        case .mouseMoved:
            guard anchor != nil else { return false }
            holdLocked()
            return true
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if swallowedButtons.contains(button) {
                holdLocked()
                return true
            }
            // 일반 끌기가 시작되면 고정을 포기한다.
            if anchor != nil { suppressLocked() }
            return false
        default:
            return false
        }
    }
}
