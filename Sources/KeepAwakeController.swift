import AppKit
import HTTHTDCore
import IOKit
import IOKit.pwr_mgt
import QuartzCore

/// 주 메뉴 막대 버튼 위에 겹치는 '화면 켜 두기' 작동 테두리. 아이콘 이미지는 건드리지 않고 클릭은 버튼으로 통과시킨다.
/// 빨강→흰색→검정→빨강을 6초 주기로 보간하며, '동작 줄이기'에서는 빨강으로 고정한다.
final class KeepAwakeRingView: NSView {
    private static let animationKey = "keepAwakeRingColor"
    private static let red = CGColor(srgbRed: 1, green: 0.05, blue: 0.05, alpha: 1)
    private static let white = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
    private static let black = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

    /// 흰색·검정 구간도 밝고 어두운 배경에서 보이도록 테두리 양옆에 0.25pt씩 드러나는 회색 윤곽.
    private let outlineLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()
    private var isActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        outlineLayer.lineWidth = 1.5
        outlineLayer.strokeColor = CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        ringLayer.lineWidth = 1
        ringLayer.strokeColor = Self.red
        for shape in [outlineLayer, ringLayer] {
            shape.fillColor = nil
            layer?.addSublayer(shape)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    /// 반복 호출해도 진행 중인 색상 주기는 다시 시작하지 않고, 시스템이 제거한 애니메이션만 다시 건다.
    func setActive(_ active: Bool) {
        isActive = active
        isHidden = !active
        needsLayout = true
        updateAnimation()
    }

    override func layout() {
        super.layout()
        // 선 전체가 버튼 안에 들어오도록 가장 굵은 선의 절반만큼 안쪽에 그려 모서리 잘림을 막는다.
        let side = min(bounds.width, bounds.height, 22)
        let rect = CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
            .insetBy(dx: 0.75, dy: 0.75)
        guard rect.width > 0, rect.height > 0 else { return }
        let path = CGPath(roundedRect: rect, cornerWidth: 5.75, cornerHeight: 5.75, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shape in [outlineLayer, ringLayer] {
            shape.frame = bounds
            shape.contentsScale = window?.backingScaleFactor ?? 2
            shape.path = path
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsLayout = true
        updateAnimation()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    @objc private func displayOptionsChanged() {
        updateAnimation()
    }

    private func updateAnimation() {
        guard isActive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            ringLayer.removeAnimation(forKey: Self.animationKey)
            return
        }
        guard ringLayer.animation(forKey: Self.animationKey) == nil else { return }
        let animation = CAKeyframeAnimation(keyPath: "strokeColor")
        animation.values = [Self.red, Self.white, Self.black, Self.red]
        animation.keyTimes = [0, NSNumber(value: 1.0 / 3.0), NSNumber(value: 2.0 / 3.0), 1]
        animation.duration = 6
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        ringLayer.add(animation, forKey: Self.animationKey)
    }
}

/// 메뉴 막대 '화면 켜 두기'. 표준 IOKit 전원 assertion만 사용한다(시스템 설정은 바꾸지 않는다).
/// 실제로 작동하는 동안에는 assertion으로 유휴 잠자기와 유휴 화면 꺼짐을 막는다.
/// 화면 보호기와 자동 잠금의 유휴 시간은 화면 꺼짐과 따로 설정되어 display assertion만으로는 막는다고 볼 수 없으므로,
/// 잠기지 않은 활성 세션에서 화면이 켜져 있고 화면 보호기가 돌지 않을 때만 사용자 활동 선언을 주기적으로 갱신한다.
/// 이 선언은 화면을 켤 수 있어 화면 잠금·화면 절전·Mac 잠자기·세션 전환 중에는 중단하고 해제한다(입력은 흉내 내지 않는다).
/// 덮개 닫기·Apple 메뉴의 잠자기·직접 잠금·화면 보호기 직접 실행·관리 정책은 막지 않으며,
/// 유휴 화면 보호기·자동 잠금 억제는 macOS와 관리 정책의 동작에 따라 보장되지 않는다.
/// 모드는 저장하지 않아 실행할 때마다 꺼짐으로 시작하고, 마지막으로 직접 고른 시간만 기억한다.
@MainActor
final class KeepAwakeController: NSObject {
    private enum Mode: Equatable {
        case off
        /// `minutes`가 0이면 계속(종료 시각 없음).
        case manual(minutes: Int, end: Date?)
        /// 다운로드·작업이 있는 동안에만 assertion을 잡는다.
        case automatic
    }

    private static let noAssertion = IOPMAssertionID(0)
    private static let lastManualMinutesDefaultsKey = "keepAwakeLastManualMinutes"
    private static let defaultManualMinutes = 60
    /// 화면 보호기·화면 꺼짐의 가장 짧은 설정(1분)보다 짧게 갱신한다.
    private static let activityInterval: TimeInterval = 30
    private static let screenSaverBundleID = "com.apple.ScreenSaver.Engine"
    private static let durations: [(minutes: Int, title: String)] = [
        (15, "15분"), (30, "30분"), (60, "1시간"), (120, "2시간"), (0, "계속")
    ]

    /// 전원 assertion 상태를 적용할 때마다 실제 보유 여부를 알린다(메뉴 막대 테두리 동기화).
    var onAssertionStateChange: ((Bool) -> Void)?
    private var mode: Mode = .off
    private var systemAssertion = KeepAwakeController.noAssertion
    private var displayAssertion = KeepAwakeController.noAssertion
    /// 수동 모드에서는 만료 타이머, 자동 모드에서는 작업 확인 타이머. 꺼짐이면 없다.
    private var timer: Timer?
    private var failureMessage: String?
    /// 사용자 활동 선언 ID와 갱신 타이머. 타이머는 작동 중에만 있다.
    private var activityAssertion = KeepAwakeController.noAssertion
    private var activityTimer: Timer?
    private var activityFailureMessage: String?
    private var isScreenLocked = false
    private var areScreensAsleep = false
    private var isSystemSleeping = false
    private var isSessionInactive = false
    private var isScreenSaverRunning = false

    override init() {
        super.init()
        let workspace = NSWorkspace.shared.notificationCenter
        let workspaceEvents: [(NSNotification.Name, Selector)] = [
            (NSWorkspace.willSleepNotification, #selector(systemWillSleep)),
            (NSWorkspace.didWakeNotification, #selector(systemDidWake)),
            (NSWorkspace.screensDidSleepNotification, #selector(screensDidSleep)),
            (NSWorkspace.screensDidWakeNotification, #selector(screensDidWake)),
            (NSWorkspace.sessionDidResignActiveNotification, #selector(sessionDidResign)),
            (NSWorkspace.sessionDidBecomeActiveNotification, #selector(sessionDidBecomeActive))
        ]
        for (name, selector) in workspaceEvents {
            workspace.addObserver(self, selector: selector, name: name, object: nil)
        }
        // 잠금·화면 보호기 알림 이름은 문서화되어 있지 않아 세션 정보·실행 중인 앱 확인과 함께 쓴다.
        let distributedEvents: [(String, Selector)] = [
            ("com.apple.screenIsLocked", #selector(screenDidLock)),
            ("com.apple.screenIsUnlocked", #selector(screenDidUnlock)),
            ("com.apple.screensaver.didstart", #selector(screenSaverDidStart)),
            ("com.apple.screensaver.didstop", #selector(screenSaverDidStop))
        ]
        for (name, selector) in distributedEvents {
            DistributedNotificationCenter.default().addObserver(
                self, selector: selector, name: Notification.Name(name), object: nil,
                suspensionBehavior: .deliverImmediately)
        }
    }

    /// 앱 종료 때 타이머와 assertion을 모두 해제한다.
    func shutdown() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        turnOff()
    }

    // MARK: - 상태 전환

    private func setMode(_ newMode: Mode) {
        timer?.invalidate()
        timer = nil
        failureMessage = nil
        mode = newMode
        scheduleTimer()
        applyAssertions()
    }

    private func turnOff() {
        setMode(.off)
    }

    private func scheduleTimer() {
        let newTimer: Timer
        switch mode {
        case .off, .manual(_, nil):
            return
        case .manual(_, let end?):
            newTimer = Timer(fireAt: end, interval: 0, target: self,
                             selector: #selector(timerFired), userInfo: nil, repeats: false)
        case .automatic:
            newTimer = Timer(timeInterval: 15, target: self,
                             selector: #selector(timerFired), userInfo: nil, repeats: true)
            newTimer.tolerance = 5
        }
        // 메뉴가 열려 있는 동안에도 만료·해제가 동작하도록 common 모드에 등록한다.
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func expireIfNeeded() {
        if case .manual(_, let end?) = mode, end <= Date() {
            turnOff()
        }
    }

    @objc private func timerFired() {
        expireIfNeeded()
        if mode == .automatic {
            applyAssertions()
        }
    }

    @objc private func systemDidWake() {
        isSystemSleeping = false
        expireIfNeeded()
        // 잠자는 동안 지난 시간을 반영해 타이머를 다시 잡고 현재 작업 상태를 확인한다.
        timer?.invalidate()
        timer = nil
        scheduleTimer()
        applyAssertions()
    }

    // MARK: - 잠금·절전·세션 변화

    @objc private func systemWillSleep() {
        isSystemSleeping = true
        applyAssertions()
    }

    @objc private func screensDidSleep() {
        areScreensAsleep = true
        applyAssertions()
    }

    @objc private func screensDidWake() {
        areScreensAsleep = false
        resumeIfAllowed()
    }

    @objc private func sessionDidResign() {
        isSessionInactive = true
        applyAssertions()
    }

    @objc private func sessionDidBecomeActive() {
        isSessionInactive = false
        resumeIfAllowed()
    }

    @objc private func screenDidLock() {
        isScreenLocked = true
        applyAssertions()
    }

    @objc private func screenDidUnlock() {
        isScreenLocked = false
        isScreenSaverRunning = false
        resumeIfAllowed()
    }

    @objc private func screenSaverDidStart() {
        isScreenSaverRunning = true
        applyAssertions()
    }

    @objc private func screenSaverDidStop() {
        isScreenSaverRunning = false
        resumeIfAllowed()
    }

    private func resumeIfAllowed() {
        expireIfNeeded()
        applyAssertions()
    }

    /// 로그인한 콘솔 세션이 잠기지 않았고 화면이 켜져 있을 때만 참. 세션 정보를 읽지 못하면 거짓.
    private var isScreenAvailable: Bool {
        guard !isScreenLocked, !areScreensAsleep, !isSystemSleeping, !isSessionInactive,
              CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    // MARK: - 사용자 활동 선언

    /// 작동 중에는 갱신 타이머를 유지하고, 허용되는 상태에서만 선언한다. 그 외에는 바로 해제한다.
    private func updateUserActivity(awake: Bool) {
        guard awake else {
            activityTimer?.invalidate()
            activityTimer = nil
            releaseUserActivity()
            return
        }
        if activityTimer == nil {
            let newTimer = Timer(timeInterval: Self.activityInterval, target: self,
                                 selector: #selector(activityTimerFired), userInfo: nil, repeats: true)
            newTimer.tolerance = 5
            RunLoop.main.add(newTimer, forMode: .common)
            activityTimer = newTimer
        }
        let screenSaverActive = isScreenSaverRunning
            || !NSRunningApplication.runningApplications(withBundleIdentifier: Self.screenSaverBundleID).isEmpty
        guard isScreenAvailable, !screenSaverActive else {
            releaseUserActivity()
            return
        }
        let result = IOPMAssertionDeclareUserActivity("한툴 화면 켜 두기" as CFString,
                                                      kIOPMUserActiveLocal, &activityAssertion)
        if result == kIOReturnSuccess {
            activityFailureMessage = nil
        } else {
            activityFailureMessage = String(format: "화면 보호기·자동 잠금 억제 실패 (오류 0x%08X)", UInt32(bitPattern: result))
            NSLog("HanTool keep awake user activity failed status=0x%08X", UInt32(bitPattern: result))
        }
    }

    /// 선언은 시간이 지나면 시스템이 먼저 해제할 수 있어 해제 결과와 무관하게 ID를 버린다.
    private func releaseUserActivity() {
        activityFailureMessage = nil
        guard activityAssertion != KeepAwakeController.noAssertion else { return }
        IOPMAssertionRelease(activityAssertion)
        activityAssertion = KeepAwakeController.noAssertion
    }

    @objc private func activityTimerFired() {
        resumeIfAllowed()
    }

    // MARK: - 아이콘 우클릭

    /// 작동 중이면 해제하고, 꺼짐·자동 대기 중이면 기억한 시간으로 바로 켠다. 실패하면 이유를 돌려준다.
    func quickToggle() -> String? {
        expireIfNeeded()
        if case .manual = mode {
            turnOff()
        } else if isHoldingAssertion {
            turnOff()
        } else {
            startManual(minutes: rememberedMinutes)
        }
        return failureMessage
    }

    /// 마지막으로 직접 고른 시간(0은 계속). 기록이 없거나 목록에 없는 값이면 1시간.
    private var rememberedMinutes: Int {
        guard let stored = UserDefaults.standard.object(forKey: Self.lastManualMinutesDefaultsKey) as? Int,
              Self.durations.contains(where: { $0.minutes == stored }) else {
            return Self.defaultManualMinutes
        }
        return stored
    }

    /// 지금부터 해당 기간 전체를 새로 센다.
    private func startManual(minutes: Int) {
        let end = minutes > 0 ? Date().addingTimeInterval(TimeInterval(minutes * 60)) : nil
        setMode(.manual(minutes: minutes, end: end))
    }

    private var isHoldingAssertion: Bool {
        systemAssertion != KeepAwakeController.noAssertion || displayAssertion != KeepAwakeController.noAssertion
    }

    private var quickToggleHint: String {
        let minutes = rememberedMinutes
        let title = Self.durations.first(where: { $0.minutes == minutes })?.title ?? "1시간"
        var isManual = false
        if case .manual = mode { isManual = true }
        return isManual || isHoldingAssertion
            ? "아이콘 우클릭: 해제 (기억한 시간: \(title))"
            : "아이콘 우클릭: 바로 켜기 (\(title))"
    }

    // MARK: - IOKit assertion

    private var shouldStayAwake: Bool {
        switch mode {
        case .off: return false
        case .manual: return true
        case .automatic: return HTDHostExport.shared.hasActiveWork
        }
    }

    private func applyAssertions() {
        // 성공·실패와 무관하게 실제 보유 중인 assertion 기준으로 알린다.
        defer { onAssertionStateChange?(isHoldingAssertion) }
        let awake = shouldStayAwake
        let systemResult = update(&systemAssertion, wanted: awake,
                                  type: kIOPMAssertionTypePreventUserIdleSystemSleep)
        // 잠금·화면 절전·세션 전환 중에는 화면 쪽만 풀고, 작업이 이어지도록 유휴 잠자기 방지는 유지한다.
        let displayResult = update(&displayAssertion, wanted: awake && isScreenAvailable,
                                   type: kIOPMAssertionTypePreventUserIdleDisplaySleep)
        guard let code = [systemResult, displayResult].first(where: { $0 != kIOReturnSuccess }) else {
            failureMessage = nil
            updateUserActivity(awake: awake)
            return
        }
        let message = String(format: "%@ 실패 (오류 0x%08X)", awake ? "화면 켜 두기" : "화면 켜 두기 해제", UInt32(bitPattern: code))
        NSLog("HanTool keep awake failed status=0x%08X", UInt32(bitPattern: code))
        // 수동 모드는 일부만 켜진 채로 두지 않고 끈다. 자동 모드는 다음 확인 때 다시 시도한다.
        if awake, case .manual = mode {
            turnOff()
        } else {
            updateUserActivity(awake: awake)
        }
        failureMessage = message
    }

    /// 원하는 상태와 다를 때만 만들거나 해제한다. 해제에 실패하면 ID를 남겨 다음에 다시 시도한다.
    private func update(_ assertion: inout IOPMAssertionID, wanted: Bool, type: String) -> IOReturn {
        let held = assertion != KeepAwakeController.noAssertion
        guard wanted != held else { return kIOReturnSuccess }
        if wanted {
            var created = KeepAwakeController.noAssertion
            let result = IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                     "한툴 화면 켜 두기" as CFString, &created)
            if result == kIOReturnSuccess { assertion = created }
            return result
        }
        let result = IOPMAssertionRelease(assertion)
        if result == kIOReturnSuccess { assertion = KeepAwakeController.noAssertion }
        return result
    }

    // MARK: - 메뉴

    /// 메뉴를 열 때마다 현재 상태로 새로 만든다.
    func makeMenuItem() -> NSMenuItem {
        expireIfNeeded()
        // 자동 모드는 최신 작업 상태를 반영하고, 끈 뒤 해제되지 않은 assertion이 있으면 다시 해제한다.
        let releasePending = mode == .off && isHoldingAssertion
        if mode == .automatic || releasePending { applyAssertions() }

        let submenu = NSMenu()
        submenu.autoenablesItems = false
        submenu.addItem(info(statusText))
        if let failureMessage {
            submenu.addItem(info(failureMessage))
        }
        if let activityFailureMessage {
            submenu.addItem(info(activityFailureMessage))
        }
        submenu.addItem(info(quickToggleHint))
        submenu.addItem(.separator())

        submenu.addItem(action("끄기", #selector(selectOff), checked: mode == .off))
        for duration in Self.durations {
            var checked = false
            if case .manual(let minutes, _) = mode { checked = minutes == duration.minutes }
            let item = action(duration.title, #selector(selectDuration(_:)), checked: checked)
            item.tag = duration.minutes
            submenu.addItem(item)
        }
        submenu.addItem(action("다운로드·작업 중 자동", #selector(selectAutomatic), checked: mode == .automatic))
        submenu.addItem(.separator())
        submenu.addItem(info("직접 잠금·관리 정책은 막지 않습니다"))
        submenu.addItem(info("덮개 닫고 사용: 전원·외부 화면·키보드·마우스 연결"))
        submenu.addItem(info("연결 없이 덮개를 닫으면 잠자기에 들어갑니다"))

        let root = NSMenuItem(title: "화면 켜 두기", action: nil, keyEquivalent: "")
        root.state = systemAssertion != KeepAwakeController.noAssertion ? .on : .off
        root.submenu = submenu
        return root
    }

    private var statusText: String {
        let held = systemAssertion != KeepAwakeController.noAssertion
        switch mode {
        case .off:
            return held ? "끄는 중 · 해제되지 않음" : "꺼짐"
        case .manual(_, nil):
            return "켜짐 · 끌 때까지 계속"
        case .manual(_, let end?):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ko_KR")
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            formatter.doesRelativeDateFormatting = true
            return "켜짐 · \(formatter.string(from: end))까지"
        case .automatic:
            return held ? "자동 · 작업 중이라 켜짐" : "자동 · 작업 대기 중 (꺼짐)"
        }
    }

    private func info(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, checked: Bool) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.state = checked ? .on : .off
        return item
    }

    @objc private func selectOff() {
        turnOff()
    }

    /// 시간을 고르면 바로 켜진다. 다시 고르면 지금부터 새로 센다.
    @objc private func selectDuration(_ sender: NSMenuItem) {
        let minutes = sender.tag
        UserDefaults.standard.set(minutes, forKey: Self.lastManualMinutesDefaultsKey)
        startManual(minutes: minutes)
    }

    @objc private func selectAutomatic() {
        setMode(.automatic)
    }
}
