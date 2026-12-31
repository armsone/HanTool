import AppKit
import Combine
import HTTHTDCore

/// ⌘를 누른 채 한 손가락을 트랙패드 가장자리에서 시작했을 때만 동작한다.
/// 터치는 InputMate와 같은 `MultitouchMonitor` 하나에서 받는다(따로 등록하지 않는다).
@MainActor
final class TrackpadEdgeController: ObservableObject {
    static let shared = TrackpadEdgeController()

    @Published private(set) var status = "꺼짐"

    let display = TrackpadDisplayControl()
    private let preferences = TrackpadEdgePreferences.shared
    private let hud = TrackpadEdgeHUD.shared
    private let clickGuard = TrackpadEdgeClickGuard()
    private let pointerLock = TrackpadPointerLock.shared
    private var cancellable: AnyCancellable?
    private var screenCancellable: AnyCancellable?
    private var slotCancellable: AnyCancellable?
    /// 지금 처리 중인 접촉의 포인터 고정 번호.
    private var generation: UInt64 = 0
    private var isListening = false

    private struct Session {
        let zone: TrackpadEdgeZone
        let startX: Double
        let startY: Double
        var lastX: Double
        var lastY: Double
        var maxTravel = 0.0
        let started: TimeInterval
        var engaged = false
        var displayBases: [(display: TrackpadDisplayControl.Display, level: Float)] = []
        var volumeBase: Float = 0
        var applied: Double?
        /// 상단 칸: 대기 중 움직였거나 칸을 벗어남.
        var holdBroken = false
        /// 길게 대기가 실행됨. 손을 떼도 아무것도 하지 않는다.
        var longPressed = false
    }

    private static let longPressDelay: TimeInterval = 0.7
    private var longPress: DispatchWorkItem?

    private var session: Session?
    /// 조건에 맞지 않게 시작했거나 취소한 접촉은 손가락을 모두 뗄 때까지 무시한다.
    private var waitingForLift = false

    private init() {}

    func start() {
        guard cancellable == nil else { return }
        // `@Published`는 저장 전에 알리므로 전달받은 값을 그대로 쓴다.
        slotCancellable = preferences.$value.map(\.slots.count).removeDuplicates()
            .combineLatest(preferences.$sizes.removeDuplicates())
            .sink { [weak self] count, sizes in
                guard let self else { return }
                // 영역 크기가 바뀌면 진행 중이던 접촉은 실행하지 않고 끝낸다.
                if self.pointerLock.configure(topCount: count, sizes: sizes), self.session != nil { self.abandon() }
            }
        cancellable = preferences.$value.map(\.enabled).removeDuplicates().sink { [weak self] enabled in
            self?.apply(enabled)
        }
        // 조절 중인 화면이 연결 해제·미러링으로 사라지면 그 접촉은 취소하고, 다음 접촉에서 대상을 다시 고른다.
        screenCancellable = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let bases = self.session?.displayBases, !bases.isEmpty else { return }
                let present = Set(self.display.displays().map(\.id))
                if bases.contains(where: { !present.contains($0.display.id) }) { self.cancel() }
            }
    }

    func stop() {
        cancellable = nil
        screenCancellable = nil
        slotCancellable = nil
        apply(false)
    }

    private func apply(_ enabled: Bool) {
        guard enabled != isListening else { return }
        isListening = enabled
        cancelLongPress()
        session = nil
        waitingForLift = false
        let monitor = InputMateCoordinator.shared.appState.multitouchMonitor
        if enabled {
            pointerLock.prepare { [weak self] generation in
                DispatchQueue.main.async { self?.lifted(generation) }
            }
            do {
                try monitor.setEdgeHandler { [weak self, gate = pointerLock] contacts in
                    // 메인으로 넘기기 전에 프레임 스레드에서 바로 고정·해제한다.
                    guard let frame = gate.ingest(contacts) else { return }
                    DispatchQueue.main.async { self?.handle(frame) }
                }
                status = "동작 중"
            } catch {
                status = "\(error.localizedDescription) 자동으로 다시 시도합니다."
            }
        } else {
            try? monitor.setEdgeHandler(nil)
            pointerLock.shutdown()
            clickGuard.remove()
            display.restore()
            hud.hide()
            status = "꺼짐"
        }
    }

    /// 접촉 중에 키를 눌렀거나(일반 단축키) 실제 클릭을 했는지. 조절 중에 버린 클릭은 세지 않는다.
    private func otherInput(since start: TimeInterval) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let clickStart = max(start, pointerLock.lastSwallowedClick)
        let events: [(CGEventType, TimeInterval)] = [(.keyDown, start), (.scrollWheel, start),
                                                     (.leftMouseDown, clickStart), (.rightMouseDown, clickStart)]
        return events.contains {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0.0) < now - $0.1
        }
    }

    private func lifted(_ generation: UInt64) {
        guard isListening, generation == self.generation else { return }
        finish()
        waitingForLift = false
    }

    private func handle(_ frame: TrackpadPointerLock.Frame) {
        guard isListening else { return }
        // 접촉은 손가락 ID가 아니라 고정 번호로 구분한다(ID가 바뀌어도 이어진 접촉은 번호가 같다).
        if frame.generation != generation {
            cancelLongPress()
            if session != nil {
                session = nil
                clickGuard.remove()
            }
            waitingForLift = false
            generation = frame.generation
        }
        let contacts = frame.contacts
        if contacts.isEmpty {
            finish()
            waitingForLift = false
            return
        }
        guard !waitingForLift else { return }
        // 이 조건들의 포인터 복구는 고정 쪽이 이미 처리했다. 조작만 버려야 가장자리 재진입 때 다시 고정된다.
        guard !frame.blocked, contacts.count == 1, let touch = contacts.first,
              TrackpadPointerLock.onlyCommandHeld else { return abandon() }

        guard var current = session else {
            guard let zone = frame.zone else {
                waitingForLift = true
                return
            }
            session = Session(zone: zone, startX: touch.x, startY: touch.y, lastX: touch.x, lastY: touch.y,
                              started: ProcessInfo.processInfo.systemUptime)
            if case let .top(index) = zone {
                clickGuard.install()
                scheduleLongPress(index)
            }
            return
        }
        guard !otherInput(since: current.started) else { return cancel() }

        current.lastX = touch.x
        current.lastY = touch.y
        let dx = touch.x - current.startX
        let dy = touch.y - current.startY
        current.maxTravel = max(current.maxTravel, hypot(dx, dy))
        session = current

        let vertical: Bool
        switch current.zone {
        case .left, .right: vertical = true
        case .bottom: vertical = false
        case .top:
            let zone = TrackpadEdgeGeometry.zone(x: touch.x, y: touch.y, topCount: preferences.value.slots.count,
                                                  sizes: preferences.sizes)
            if current.maxTravel >= 0.05 || zone != current.zone {
                session?.holdBroken = true
                cancelLongPress()
            }
            return
        }
        let along = vertical ? dy : dx
        let across = vertical ? dx : dy
        if !current.engaged {
            guard max(abs(along), abs(across)) >= 0.04 else { return }
            guard abs(along) > abs(across) * 1.5 else {
                // 안쪽(중앙)으로 향하는 이동만 취소한다. 끝선에 걸친 손가락의 바깥쪽 흔들림은 더 지켜본다.
                let inward = current.zone == .right ? -across : across
                if inward >= 0.04, inward > abs(along) { cancel() }
                return
            }
            current.engaged = true
            if vertical {
                current.displayBases = display.targets(rightSide: current.zone == .right,
                                                       selected: preferences.value.rightDisplayKeys)
                    .map { ($0, display.level(of: $0)) }
            } else {
                guard let volume = TrackpadAudioControl.volume() else {
                    hud.show("이 출력 장치는 음량을 조절할 수 없습니다.")
                    return cancel()
                }
                current.volumeBase = volume
            }
        }
        // 트랙패드 높이/폭의 약 80%를 움직이면 전체 범위.
        let delta = (along * 1.25 * 100).rounded() / 100
        if current.applied != delta {
            current.applied = delta
            if vertical {
                let lines = current.displayBases.map { item -> String in
                    // '밝기 전환'으로 20%보다 어두운 상태면 아래로 밀 때 갑자기 밝아지지 않게 그 값을 하한으로 둔다.
                    let floor = min(TrackpadDisplayControl.minimumDim, item.level)
                    guard let level = display.setLevel(item.level + Float(delta), of: item.display, dimFloor: floor) else {
                        return "\(item.display.name): 밝기를 바꿀 수 없습니다"
                    }
                    return "\(item.display.name) \(item.display.hardware ? "밝기" : "소프트웨어 감광") \(Int((level * 100).rounded()))%"
                }
                hud.show(lines.joined(separator: "\n"))
            } else {
                let level = min(1, max(0, current.volumeBase + Float(delta)))
                let ok = TrackpadAudioControl.setVolume(level, unmute: delta > 0)
                if ok, TrackpadEdgeHUD.showBuiltInVolume() {
                } else {
                    hud.show(ok ? "음량 \(Int((level * 100).rounded()))%" : "음량을 바꿀 수 없습니다.")
                }
            }
        }
        session = current
    }

    /// 조작을 취소하고 포인터도 바로 복구한다.
    private func cancel() {
        pointerLock.block(generation)
        abandon()
    }

    private func abandon() {
        cancelLongPress()
        // 길게 대기로 저장한 접촉은 취소돼도 뒤이은 ⌘클릭을 막는다.
        if session?.longPressed == true { clickGuard.swallow(for: 0.3) }
        else { clickGuard.remove() }
        session = nil
        waitingForLift = true
    }

    private func cancelLongPress() {
        longPress?.cancel()
        longPress = nil
    }

    /// '밝기 전환' 칸에 가만히 대고 있으면 현재 밝기를 새 프리셋으로 한 번 저장한다.
    private func scheduleLongPress(_ index: Int) {
        cancelLongPress()
        let slots = preferences.value.slots
        guard slots.indices.contains(index), slots[index].action.kind == .toggleBrightness,
              let started = session?.started else { return }
        let slotID = slots[index].id
        let generation = self.generation
        let work = DispatchWorkItem { [weak self] in
            self?.longPressFired(index: index, slotID: slotID, generation: generation, started: started)
        }
        longPress = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longPressDelay, execute: work)
    }

    private func longPressFired(index: Int, slotID: UUID, generation: UInt64, started: TimeInterval) {
        longPress = nil
        let slots = preferences.value.slots
        guard isListening, generation == self.generation, let current = session, current.started == started,
              !current.holdBroken, !current.longPressed, current.maxTravel < 0.05,
              slots.indices.contains(index), slots[index].id == slotID,
              slots[index].action.kind == .toggleBrightness,
              TrackpadPointerLock.onlyCommandHeld, !otherInput(since: started),
              pointerLock.isHolding(generation) else { return }
        session?.longPressed = true
        let result = TrackpadBrightnessPresets.shared.saveCurrent(display: display,
                                                                  selected: preferences.value.rightDisplayKeys)
        hud.show(result, duration: 2.5)
    }

    /// 상단 탭은 손가락을 뗄 때 짧고 거의 움직이지 않은 경우에만 한 번 실행한다.
    private func finish() {
        cancelLongPress()
        guard let current = session else { return }
        session = nil
        if current.longPressed { return clickGuard.swallow(for: 0.3) }
        guard case let .top(index) = current.zone, preferences.value.slots.indices.contains(index),
              TrackpadPointerLock.onlyCommandHeld, !otherInput(since: current.started),
              current.maxTravel < 0.05,
              ProcessInfo.processInfo.systemUptime - current.started < 0.6 else {
            clickGuard.remove()
            return
        }
        // '탭하여 클릭'이 켜져 있으면 뒤이어 오는 ⌘클릭 한 번이 포인터 아래에 전달되지 않게 한다.
        clickGuard.swallow(for: 0.3)
        let action = preferences.value.slots[index].action
        if action.kind == .toggleMute { return toggleMute() }
        if action.kind == .toggleBrightness {
            let result = TrackpadBrightnessPresets.shared.applyNext(display: display,
                                                                    selected: preferences.value.rightDisplayKeys)
            return hud.show(result, duration: 2.5)
        }
        let error = HTDHostExport.shared.performTrackpadEdgeAction(action) {
            MailWindowCoordinator.shared.openBrowserMain()
            NSApp.activate(ignoringOtherApps: true)
        }
        if let error { hud.show(error) }
    }

    private func toggleMute() {
        let result = TrackpadAudioControl.toggleMute()
        let state = result.muted.map { $0 ? "음소거 켜짐" : "음소거 해제" }
        if result.changed, TrackpadEdgeHUD.showBuiltInVolume() {
        } else if result.changed, let state {
            hud.show(state)
        } else {
            hud.show("이 출력 장치는 음소거를 바꿀 수 없습니다." + (state.map { " (현재: \($0))" } ?? ""))
        }
    }
}

/// 상단 탭 접촉 동안과 직후에만 존재하는 클릭 필터. 손쉬운 사용 권한이 없으면 만들어지지 않는다.
@MainActor
private final class TrackpadEdgeClickGuard {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var deadline: TimeInterval = 0
    private var swallowedDown = false
    private var removal: DispatchWorkItem?

    func install() {
        removal?.cancel()
        deadline = 0
        swallowedDown = false
        guard tap == nil else { return }
        let mask = (CGEventMask(1) << CGEventType.leftMouseDown.rawValue) | (CGEventMask(1) << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<TrackpadEdgeClickGuard>.fromOpaque(info).takeUnretainedValue()
            let drop = MainActor.assumeIsolated { owner.shouldDrop(type) }
            return drop ? nil : Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
    }

    private func shouldDrop(_ type: CGEventType) -> Bool {
        if type == .leftMouseDown, ProcessInfo.processInfo.systemUptime < deadline {
            swallowedDown = true
            return true
        }
        if type == .leftMouseUp, swallowedDown {
            swallowedDown = false
            return true
        }
        return false
    }

    func swallow(for seconds: TimeInterval) {
        deadline = ProcessInfo.processInfo.systemUptime + seconds
        let work = DispatchWorkItem { [weak self] in self?.remove() }
        removal?.cancel()
        removal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 0.2, execute: work)
    }

    func remove() {
        removal?.cancel()
        removal = nil
        deadline = 0
        swallowedDown = false
        if let tap { CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil
        source = nil
    }
}

/// 값과 오류를 잠깐 보여 주는 클릭 통과 표시.
@MainActor
final class TrackpadEdgeHUD {
    static let shared = TrackpadEdgeHUD()
    private var panel: NSPanel?
    private let track = NSView()
    private let fill = NSView()
    private let label = NSTextField(labelWithString: "")
    private var hideWork: DispatchWorkItem?

    /// 지금 조절한 출력에 내장 스피커가 있으면 macOS가 띄우지 않는 조절바를 내장 화면에 보인다.
    /// 외장 화면·TV는 자체 표시가 있어 내장 스피커가 없으면 아무것도 하지 않고 false.
    @discardableResult
    static func showBuiltInVolume() -> Bool {
        guard let state = MultiSpeakerController.shared.builtInOutputState() else { return false }
        let percent = Int((state.level * 100).rounded())
        shared.show(state.muted ? "맥북 스피커 음소거" : "맥북 스피커 \(percent)%",
                    level: state.muted ? 0 : state.level)
        return true
    }

    func show(_ text: String, duration: TimeInterval = 1.2, level: Float? = nil) {
        let panel = panel ?? makePanel()
        label.stringValue = text
        let size = label.intrinsicContentSize
        let builtIn = level == nil ? nil : NSScreen.screens.first {
            let id = $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            return id.map { CGDisplayIsBuiltin($0) != 0 } ?? false
        }
        let frame = (builtIn ?? NSScreen.main)?.visibleFrame ?? .zero
        let barSpace: CGFloat = level == nil ? 0 : 18
        let width = max(size.width + 40, level == nil ? 0 : 240), height = size.height + 24 + barSpace
        panel.setFrame(NSRect(x: frame.midX - width / 2, y: frame.minY + 80, width: width, height: height), display: true)
        label.frame = NSRect(x: (width - size.width) / 2, y: 12 + barSpace, width: size.width, height: size.height)
        track.isHidden = level == nil
        track.frame = NSRect(x: 20, y: 14, width: width - 40, height: 6)
        fill.frame = NSRect(x: 0, y: 0, width: track.frame.width * CGFloat(min(1, max(0, level ?? 0))), height: 6)
        panel.orderFrontRegardless()
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let background = NSView()
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        background.layer?.cornerRadius = 10
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.maximumNumberOfLines = 0
        background.addSubview(label)
        for (view, alpha) in [(track, 0.3), (fill, 1.0)] {
            view.wantsLayer = true
            view.layer?.backgroundColor = NSColor.white.withAlphaComponent(alpha).cgColor
            view.layer?.cornerRadius = 3
        }
        track.addSubview(fill)
        background.addSubview(track)
        panel.contentView = background
        self.panel = panel
        return panel
    }
}
