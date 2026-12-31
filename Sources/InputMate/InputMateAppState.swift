import AppKit
import ApplicationServices
import Combine
import OSLog
import ServiceManagement

@MainActor
final class InputMateAppState: ObservableObject {
    enum ServiceStatus: Equatable {
        case off
        case needsAccessibility
        case ready
        case unavailable(String)
    }

    @Published private(set) var isLocked = false
    @Published private(set) var serviceStatus: ServiceStatus = .off
    @Published private(set) var trackpadConnected = true
    @Published var transientMessage: String?
    @Published private(set) var isLegacyInputMateRunning = false

    let settings: SettingsStore

    private(set) var isStarted = false

    private let eventTap = EventTapController()
    private let typoCorrector = KoreanTypoCorrector()
    private let firstWordRecovery = FirstWordRecovery()
    /// 트랙패드 가장자리 기능도 이 하나를 함께 쓴다(중복 등록 금지).
    let multitouchMonitor = MultitouchMonitor()
    private let healthMonitor = ProcessHealthMonitor()
    private var cancellables = Set<AnyCancellable>()
    private var accessibilityPollingCancellable: AnyCancellable?
    /// 마지막 일반 키를 뗀 시점 + 설정한 지연 시간에 한 번 실행되는 해제 타이머와 그 단조시각(ns).
    private var automaticUnlockTimer: DispatchSourceTimer?
    private var automaticUnlockDeadlineNanos: UInt64 = 0
    /// keyUp이 누락됐을 때만 쓰는 안전장치.
    private var missedKeyUpTimer: DispatchSourceTimer?
    private var keysSeenReleased = Set<CGKeyCode>()
    private var lastAutomaticServiceRecoveryAt: Date?
    private var lastActualKeyDownUptime: Double = 0
    private var localKeyDownMonitor: Any?
    /// 지금 눌려 있는 일반 키의 키 코드만 메모리에 잠깐 둔다(입력 내용은 저장·기록하지 않는다).
    private var heldGeneralKeys = Set<CGKeyCode>()
    private let deferredKeyEventSentinel: Int64 = 0x494D_4445_4645_5231

    // 권한 요청 창을 이미 한 번 띄웠는지만 기억한다. 권한이 있다는 근거로는 쓰지 않고 자동 재요청을 막는 데만 쓴다.
    private let accessibilityPromptedKey = "TrackpadGuard.didPromptForAccessibility"
    private let healthLogger = Logger(subsystem: "com.local.screentranslator", category: "Health")

    init(settings: SettingsStore) {
        self.settings = settings

        eventTap.onSpacePanKeyDown = { [weak self] event in
            guard let self, self.isStarted else { return false }
            guard HanCaptureEditorPanIntent.isSpacePanEvent(event) || HanCaptureStudio.shared.isSelectingScreenshot else { return false }
            self.unlock(reason: nil)
            return true
        }
        eventTap.beforeEvent = { [weak self] type, event, proxy in
            guard let self, self.isStarted else { return false }
            let consumed = self.firstWordRecovery.handleEvent(type: type, event: event, proxy: proxy)
            if consumed && type == .keyDown && self.settings.preferences.trackpadProtectionEnabled {
                self.lockForTyping(event)
            }
            return consumed
        }
        eventTap.onKeyDown = { [weak self] event in
            guard let self, self.isStarted else { return false }
            if self.settings.preferences.trackpadProtectionEnabled {
                self.lockForTyping(event)
            }
            if self.shouldDeferKeyDownToLocalMonitor(event) {
                self.markDeferredKeyEvent(event)
                return false
            }
            return self.typoCorrector.handleKeyDown(event)
        }
        eventTap.onKeyboardEventSkipped = { [weak self] in
            // 메인 스레드가 바빠 통과시킨 키가 있으면 키 순서 기반 추적(교정 버퍼·첫 단어·실시간 단어)이 화면과 어긋난다.
            guard let self, self.isStarted else { return }
            self.typoCorrector.reset()
            self.firstWordRecovery.suppressTrackingUntilBoundary()
        }
        eventTap.onSkippedKeyDown = { [weak self] keyCode, flags in
            // 단축키는 제외하고 일반 키 입력만 잠금에 반영한다.
            guard let self, Self.isGeneralKeyInput(flags) else { return }
            self.lockForTyping(keyCode: keyCode, flags: flags)
        }
        eventTap.onKeyUp = { [weak self] keyCode, upNanos in
            self?.handleKeyUp(keyCode, at: upNanos)
        }
        firstWordRecovery.replacementProvider = { [weak typoCorrector] in
            typoCorrector?.cachedReplacements ?? [:]
        }
        firstWordRecovery.textFormatter = { [weak typoCorrector] keys in
            typoCorrector?.firstWordText(forKeys: keys)
        }
        firstWordRecovery.onWarning = { [weak self] message in
            if self?.transientMessage != message {
                self?.transientMessage = message
            }
        }
        typoCorrector.onLivePaused = { [weak self] in
            let message = "실시간 한영 전환을 멈췄습니다. 입력창의 선택 영역을 클릭이나 방향키로 해제한 뒤 방금 누른 키를 다시 입력해 주세요."
            if self?.transientMessage != message { self?.transientMessage = message }
        }
        typoCorrector.onManualConversionMessage = { [weak self] message in
            if self?.transientMessage != message { self?.transientMessage = message }
        }
        eventTap.onEmergencyUnlock = { [weak self] in
            self?.unlock(reason: "긴급 해제 단축키로 트랙패드를 다시 켰습니다.")
        }
        eventTap.shouldBlock = { [weak self] type, event in
            self?.shouldBlock(type, event: event) ?? false
        }
        multitouchMonitor.onFourFingerSwipe = { [weak self] direction in
            self?.performFourFingerSwipe(direction)
        }
        multitouchMonitor.onConnectionChange = { [weak self] connected in
            self?.trackpadConnected = connected
        }
        multitouchMonitor.onActivationTouch = { [weak self] touchUptime in
            guard let self, self.isLocked else { return }
            // Stale guard: verify touch is not older than the latest actual keyDown
            if touchUptime < self.lastActualKeyDownUptime {
                return
            }
            // 일반 키를 누르고 있는 동안에는 활성 영역 접촉으로 풀지 않고, 키를 뗀 뒤를 위해 다시 대기시킨다.
            if self.isGeneralKeyHeld {
                self.multitouchMonitor.arm(earliestActivationUptime: ProcessInfo.processInfo.systemUptime + 0.250)
                return
            }
            self.unlock(reason: nil)
        }
        healthMonitor.onIssue = { [weak self] issue, snapshot in
            self?.recoverFromHealthIssue(issue, snapshot: snapshot)
        }

        settings.$preferences
            .dropFirst()
            .sink { [weak self] preferences in
                guard let self, self.isStarted else { return }
                // 해제 지연 시간만 바뀌면(슬라이더 드래그) 서비스를 다시 적용하지 않는다. 값은 다음 해제 예약 때 읽는다.
                // @Published는 저장 직전에 알리므로 settings.preferences는 아직 이전 값이다.
                var previous = self.settings.preferences
                if previous.unlockDelaySeconds != preferences.unlockDelaySeconds {
                    previous.unlockDelaySeconds = preferences.unlockDelaySeconds
                    if previous == preferences { return }
                }
                self.apply(preferences)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self,
                      self.isStarted,
                      case .needsAccessibility = self.serviceStatus,
                      self.accessibilityGranted else { return }
                self.retry()
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self,
                      self.isStarted,
                      self.settings.preferences.isEnabled,
                      self.settings.preferences.restartProtectionAfterWake else { return }
                self.retry()
            }
            .store(in: &cancellables)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        apply(settings.preferences)
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false
        stopServices()
        accessibilityPollingCancellable?.cancel()
        accessibilityPollingCancellable = nil
        serviceStatus = .off
    }

    var accessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    var statusText: String {
        if isLegacyInputMateRunning {
            return "InputMate 중복 실행으로 일시중지됨"
        }
        switch serviceStatus {
        case .off: return "입력 기능 꺼짐"
        case .needsAccessibility: return "손쉬운 사용 권한 필요"
        case .ready:
            if !trackpadConnected, settings.preferences.trackpadProtectionEnabled || settings.preferences.fourFingerSwipeActive {
                return "트랙패드 연결 미확인 · 복구 중"
            }
            return isLocked ? "입력 중 · 트랙패드 잠김" : "입력 기능 준비됨"
        case let .unavailable(message): return message
        }
    }

    func setLegacyInputMateRunning(_ running: Bool) {
        guard isLegacyInputMateRunning != running else { return }
        isLegacyInputMateRunning = running
        if isStarted {
            apply(settings.preferences)
        }
    }

    // 실행 때는 시스템에 현재 권한 상태만 묻는다(요청 창 없음). 이미 허용돼 있으면 그대로 쓰고,
    // 허용돼 있지 않고 이 Mac에서 한 번도 안내한 적이 없을 때만 최초 1회 요청 창을 띄운다.
    // 이후 앱을 다시 실행하거나 업데이트해 권한이 맞지 않아도 자동으로 창을 띄우지 않고, 상태 표시와 설정의 버튼으로만 안내한다.
    func requestAccessibilityOnFirstLaunchIfNeeded() {
        guard settings.preferences.isEnabled else { return }
        let defaults = UserDefaults.standard
        if AXIsProcessTrusted() {
            defaults.set(true, forKey: accessibilityPromptedKey)
            return
        }
        guard !defaults.bool(forKey: accessibilityPromptedKey) else { return }
        defaults.set(true, forKey: accessibilityPromptedKey)
        requestAccessibilityAndRetry()
    }

    // 사용자가 직접 누른 경우에만 호출한다.
    func requestAccessibilityAndRetry() {
        requestAccessibilityPermission()
        openAccessibilitySettings()
    }

    func requestAccessibilityPermission() {
        guard !AXIsProcessTrusted() else {
            retry()
            return
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        startAccessibilityPolling()
    }

    func checkAccessibilityStatus() {
        refreshAccessibilityStatus()
    }

    func prepareForSettings() {
        refreshAccessibilityStatus()
        if isLocked {
            unlock(reason: nil)
        }
    }

    func retry() {
        stopServices()
        if isStarted {
            apply(settings.preferences)
        }
    }

    func unlockManually() {
        unlock(reason: "트랙패드를 수동으로 다시 켰습니다.")
    }

    // 로그인 시 자동 시작은 HTT의 기존 LoginItemManager만 담당한다.
    // 복사된 원본 prefs.launchAtLogin은 보존하되 입력 도우미가 자동 OS 로그인 등록/취소를 하지 않는다.
    func updateLaunchAtLogin(_ enabled: Bool) {
        settings.preferences.launchAtLogin = enabled
    }

    func restartApplication() {
        retry()
        transientMessage = "입력 도우미 서비스를 다시 시작했습니다."
    }

    @discardableResult
    private func relaunchApplication(failureMessage: String?) -> Bool {
        // HTT 전체(화면번역/메일/BTN)를 종료하지 않고 입력 관련 서비스만 다시 시작한다.
        retry()
        return true
    }

    private func apply(_ preferences: GuardPreferences) {
        guard isStarted else {
            stopServices()
            return
        }
        if isLocked, !preferences.trackpadProtectionEnabled { unlock(reason: nil) }

        multitouchMonitor.setActivationRegion(preferences.activationRegion)
        multitouchMonitor.setFourFingerSwipeEnabled(preferences.fourFingerSwipeActive)
        if preferences.fourFingerSwipeActive {
            do { try multitouchMonitor.start(); trackpadConnected = multitouchMonitor.isConnected } catch { trackpadConnected = false }
        }
        let anyKeyboardFeature = preferences.correctKoreanTypos
            || preferences.manualWordConversionEnabled
            || preferences.sentenceTranslationEnabled
            || preferences.firstWordRecoveryEnabled
        typoCorrector.isAutomaticCorrectionEnabled = preferences.correctKoreanTypos
        typoCorrector.isManualWordConversionEnabled = preferences.manualWordConversionEnabled
        typoCorrector.isSentenceTranslationEnabled = preferences.sentenceTranslationEnabled
        typoCorrector.isPersonalDictionaryEnabled = preferences.personalDictionaryEnabled
        typoCorrector.isPersonalDictionaryAutoLearnEnabled = preferences.personalDictionaryAutoLearnEnabled
        typoCorrector.prefersKorean = preferences.preferKoreanTypoCorrection
        typoCorrector.correctsMixedAndEnglish = preferences.correctMixedAndRestoreEnglish
        typoCorrector.continuousSwitching = preferences.continuousLanguageSwitching
        typoCorrector.isEnabled = preferences.isEnabled && anyKeyboardFeature

        firstWordRecovery.isEnabled = preferences.isEnabled && preferences.firstWordRecoveryEnabled
        firstWordRecovery.targetBundleIDs = Set(preferences.firstWordRecoveryBundleIDs)

        if isLegacyInputMateRunning {
            stopServices()
            serviceStatus = .unavailable("기존 InputMate(TrackpadGuard)가 실행 중이어서 충돌을 방지하기 위해 일시중지했습니다.")
            return
        }

        let anyFeatureEnabled = preferences.isEnabled && (anyKeyboardFeature || preferences.trackpadProtectionEnabled)

        guard anyFeatureEnabled else {
            stopServices()
            accessibilityPollingCancellable?.cancel()
            accessibilityPollingCancellable = nil
            serviceStatus = .off
            return
        }

        guard AXIsProcessTrusted() else {
            stopServices()
            serviceStatus = .needsAccessibility
            // 시스템 설정에서 허용하면 요청 창 없이 상태만 다시 확인해 자동으로 이어서 시작한다.
            if accessibilityPollingCancellable == nil { startAccessibilityPolling() }
            return
        }

        if preferences.trackpadProtectionEnabled {
            do {
                try multitouchMonitor.start()
                trackpadConnected = multitouchMonitor.isConnected
            } catch {
                // 감시 타이머가 계속 재시도하므로 stop()하지 않고 실제 상태만 표시한다.
                trackpadConnected = false
                // 트랙패드가 없는 Mac에서도 키보드 기능은 정상 작동
            }
        } else if !preferences.fourFingerSwipeActive {
            multitouchMonitor.stop()
            trackpadConnected = true
        }

        guard eventTap.start() else {
            stopServices()
            serviceStatus = .unavailable("시스템 입력 필터를 시작하지 못했습니다.")
            return
        }

        installLocalKeyDownMonitorIfNeeded()
        serviceStatus = .ready
        if preferences.automaticallyRecoverFromHighLoad {
            healthMonitor.start()
        } else {
            healthMonitor.stop()
        }
    }

    private func refreshAccessibilityStatus() {
        guard isStarted, settings.preferences.isEnabled else { return }

        switch (serviceStatus, AXIsProcessTrusted()) {
        case (.needsAccessibility, true):
            accessibilityPollingCancellable?.cancel()
            accessibilityPollingCancellable = nil
            retry()
        case (.ready, false):
            apply(settings.preferences)
        default:
            break
        }
    }

    // 요청 창 없이 AXIsProcessTrusted()로 현재 상태만 확인한다. 허용되거나 보호가 꺼지면 멈춘다.
    private func startAccessibilityPolling() {
        accessibilityPollingCancellable?.cancel()

        accessibilityPollingCancellable = Timer.publish(every: 5, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                self.refreshAccessibilityStatus()

                if self.accessibilityGranted || !self.settings.preferences.isEnabled || !self.isStarted {
                    self.accessibilityPollingCancellable?.cancel()
                    self.accessibilityPollingCancellable = nil
                }
            }
    }

    private func stopServices() {
        firstWordRecovery.reset()
        firstWordRecovery.isEnabled = false
        typoCorrector.cancelPendingReplacements()
        typoCorrector.reset()
        typoCorrector.isEnabled = false
        healthMonitor.stop()
        resetKeyTracking()
        setLocked(false)
        removeLocalKeyDownMonitor()
        eventTap.stop()
        if isStarted && settings.preferences.fourFingerSwipeActive {
            multitouchMonitor.disarm()
        } else {
            multitouchMonitor.stop()
            trackpadConnected = true
        }
    }

    private func performFourFingerSwipe(_ direction: MultitouchMonitor.SwipeDirection) {
        let prefs = settings.preferences
        guard isStarted, prefs.fourFingerSwipeEnabled else { return }
        let action: FourFingerSwipeAction
        switch direction {
        case .up: action = prefs.fourFingerSwipeUp
        case .down: action = prefs.fourFingerSwipeDown
        case .left: action = prefs.fourFingerSwipeLeft
        case .right: action = prefs.fourFingerSwipeRight
        }
        switch action.kind {
        case .none: return
        case .back: postKey(33, flags: .maskCommand) // ⌘[
        case .forward: postKey(30, flags: .maskCommand) // ⌘]
        case .close:
            if direction == .down {
                postKey(13, flags: .maskCommand) // 아래 닫기: 활성 창에 ⌘W 한 번
            } else {
                PointerWindowCloser.closeWindowUnderPointer() // 포인터 아래 창에만 ⌘W
            }
        case .missionControl:
            // 시스템이 네 손가락 위 쓸기를 이미 Mission Control로 처리하면 두 번 토글되지 않도록 위쪽에서만 맡긴다.
            if direction == .up, Self.systemHandlesFourFingerUpSwipe() { return }
            NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Mission Control.app"))
        case .custom:
            guard action.isRunnable else { return }
            var flags: CGEventFlags = []
            if action.modifiers & FourFingerSwipeAction.commandBit != 0 { flags.insert(.maskCommand) }
            if action.modifiers & FourFingerSwipeAction.optionBit != 0 { flags.insert(.maskAlternate) }
            if action.modifiers & FourFingerSwipeAction.controlBit != 0 { flags.insert(.maskControl) }
            if action.modifiers & FourFingerSwipeAction.shiftBit != 0 { flags.insert(.maskShift) }
            postKey(CGKeyCode(action.keyCode), flags: flags)
        }
    }

    /// 읽기 전용 확인: 내장/블루투스 트랙패드의 네 손가락 세로 쓸기가 Mission Control(2)이고 Dock 제스처가 꺼져 있지 않으면 true.
    static func systemHandlesFourFingerUpSwipe() -> Bool {
        let domains = ["com.apple.AppleMultitouchTrackpad", "com.apple.driver.AppleBluetoothMultitouch.trackpad"]
        let enabled = domains.contains {
            (UserDefaults.standard.persistentDomain(forName: $0)?["TrackpadFourFingerVertSwipeGesture"] as? Int) == 2
        }
        let dockOff = (UserDefaults.standard.persistentDomain(forName: "com.apple.dock")?["showMissionControlGestureEnabled"] as? Bool) == false
        return enabled && !dockOff
    }

    private func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        guard AXIsProcessTrusted() else { return }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .combinedSessionState), virtualKey: keyCode, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cgSessionEventTap)
        }
    }

    private func recoverFromHealthIssue(_ issue: ProcessHealthIssue, snapshot: ProcessHealthSnapshot) {
        guard isStarted,
              settings.preferences.isEnabled,
              settings.preferences.automaticallyRecoverFromHighLoad else {
            healthMonitor.stop()
            return
        }

        let now = Date()
        let memoryMB = Double(snapshot.residentBytes) / 1_024 / 1_024
        healthLogger.warning(
            "Automatic recovery requested: \(issue.recoveryDescription, privacy: .public), CPU \(snapshot.cpuPercent, format: .fixed(precision: 1))%, memory \(memoryMB, format: .fixed(precision: 1)) MB, main delay \(snapshot.mainThreadDelay, format: .fixed(precision: 1)) seconds"
        )
        // HTT 전체를 종료(NSApp.terminate)하지 않고 입력 관련 서비스만 중지 후 재시작한다.
        lastAutomaticServiceRecoveryAt = now
        retry()
        transientMessage = "\(issue.recoveryDescription)을 감지해 입력 도우미 서비스를 자동으로 복구했습니다."
    }

    // @Published는 같은 값을 다시 대입해도 알림을 보내므로 실제 전환만 발행한다.
    private func lockForTyping(_ event: CGEvent) {
        guard !EventTapController.isOwnSyntheticEvent(event) else { return }
        let keyCode = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        lockForTyping(keyCode: keyCode, flags: event.flags)
    }

    private func lockForTyping(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard isStarted, settings.preferences.isEnabled, settings.preferences.trackpadProtectionEnabled, serviceStatus == .ready else { return }
        let now = ProcessInfo.processInfo.systemUptime
        lastActualKeyDownUptime = now
        setLocked(true)
        multitouchMonitor.arm(earliestActivationUptime: now + 0.250)

        if Self.isGeneralKeyInput(flags) {
            // 새 입력은 이전 해제 예약을 취소한다. 해제 시각은 모든 일반 키를 뗀 뒤에 정한다.
            cancelAutomaticUnlock()
            heldGeneralKeys.insert(keyCode)
            keysSeenReleased.remove(keyCode)
            startMissedKeyUpTimerIfNeeded()
        } else if heldGeneralKeys.isEmpty {
            // 단축키는 기존처럼 누른 시점부터 설정한 지연 시간. 이미 더 늦은 예약이 있으면 당기지 않는다.
            scheduleAutomaticUnlock(at: max(automaticUnlockDeadlineNanos, DispatchTime.now().uptimeNanoseconds + unlockDelayNanos))
        }
    }

    private func handleKeyUp(_ keyCode: CGKeyCode, at upNanos: UInt64) {
        guard heldGeneralKeys.remove(keyCode) != nil else { return }
        keysSeenReleased.remove(keyCode)
        guard heldGeneralKeys.isEmpty else { return }
        stopMissedKeyUpTimer()
        scheduleAutomaticUnlock(at: upNanos + unlockDelayNanos)
    }

    private func unlock(reason: String?) {
        resetKeyTracking()
        setLocked(false)
        multitouchMonitor.disarm()
        // 사유가 없는 자동 해제가 표시 중인 경고를 지우지 않도록, 새 사유가 있을 때만 갱신한다. 경고는 사용자가 확인을 눌러 닫는다.
        if let reason, transientMessage != reason {
            transientMessage = reason
        }
    }

    private func setLocked(_ locked: Bool) {
        guard isLocked != locked else { return }
        isLocked = locked
        eventTap.setPointerLock(locked)
    }

    private var unlockDelayNanos: UInt64 {
        UInt64((settings.preferences.unlockDelaySeconds * 1_000_000_000).rounded())
    }

    private func scheduleAutomaticUnlock(at deadlineNanos: UInt64) {
        cancelAutomaticUnlock()
        automaticUnlockDeadlineNanos = deadlineNanos
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: deadlineNanos), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.unlock(reason: nil) }
        }
        automaticUnlockTimer = timer
        timer.resume()
    }

    private func cancelAutomaticUnlock() {
        automaticUnlockTimer?.cancel()
        automaticUnlockTimer = nil
        automaticUnlockDeadlineNanos = 0
    }

    private func startMissedKeyUpTimerIfNeeded() {
        guard missedKeyUpTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.releaseMissedKeys() }
        }
        missedKeyUpTimer = timer
        timer.resume()
    }

    private func stopMissedKeyUpTimer() {
        missedKeyUpTimer?.cancel()
        missedKeyUpTimer = nil
        keysSeenReleased.removeAll()
    }

    /// 두 번 연속 떼어진 상태로 확인된 키만 정리한다. 곧 도착할 keyUp의 시각을 앞질러 쓰지 않기 위해서다.
    private func releaseMissedKeys() {
        let released = heldGeneralKeys.filter { !Self.isKeyDown($0) }
        heldGeneralKeys.subtract(released.intersection(keysSeenReleased))
        keysSeenReleased = released.intersection(heldGeneralKeys)
        guard heldGeneralKeys.isEmpty else { return }
        stopMissedKeyUpTimer()
        scheduleAutomaticUnlock(at: DispatchTime.now().uptimeNanoseconds + unlockDelayNanos)
    }

    private func resetKeyTracking() {
        cancelAutomaticUnlock()
        stopMissedKeyUpTimer()
        heldGeneralKeys.removeAll()
    }

    /// 수식키 단독 입력은 keyDown이 아니므로, ⌘·⌃ 단축키만 빼면 모두 일반 키 입력이다(공백·삭제·방향키 포함).
    private static func isGeneralKeyInput(_ flags: CGEventFlags) -> Bool {
        flags.intersection([.maskCommand, .maskControl]).isEmpty
    }

    private nonisolated static func isKeyDown(_ keyCode: CGKeyCode) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: keyCode) || CGEventSource.keyState(.combinedSessionState, key: keyCode)
    }

    private var isGeneralKeyHeld: Bool {
        heldGeneralKeys.contains(where: Self.isKeyDown)
    }

    private func shouldBlock(_ type: CGEventType, event: CGEvent) -> Bool {
        // 클릭으로 커서 위치가 바뀌면 교정 후보 구절이 무효가 되므로 비운다.
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            firstWordRecovery.pointerPressed()
            typoCorrector.pointerPressed()
        default:
            break
        }

        guard isStarted, settings.preferences.trackpadProtectionEnabled, isLocked, !HanCaptureStudio.shared.isSelectingScreenshot else { return false }

        // 잠금 중에는 터치 프레임·mouseEventSubtype 표식과 무관하게 설정대로 차단한다.
        // 외장 마우스를 확실히 구별할 수 없으므로 함께 차단하며, 포인터 이벤트로는 잠금을 풀지 않는다.
        let preferences = settings.preferences
        return switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            preferences.blockPointerMovement
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            preferences.blockClicks
        case .scrollWheel:
            preferences.blockScrolling
        default:
            false
        }
    }

    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    private func installLocalKeyDownMonitorIfNeeded() {
        guard localKeyDownMonitor == nil else { return }
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] nsEvent in
            guard let self else { return nsEvent }
            return self.handleLocalKeyDown(nsEvent)
        }
    }

    private func removeLocalKeyDownMonitor() {
        if let monitor = localKeyDownMonitor {
            NSEvent.removeMonitor(monitor)
            localKeyDownMonitor = nil
        }
    }

    private func shouldDeferKeyDownToLocalMonitor(_ event: CGEvent) -> Bool {
        localKeyDownMonitor != nil
            && typoCorrector.isEnabled
            && event.getIntegerValueField(.eventSourceUserData) == 0
            && isOwnAppFocusedWK()
    }

    private func isOwnAppFocusedWK() -> Bool {
        guard NSApp.isActive,
              let keyWindow = NSApp.keyWindow,
              let firstResponder = keyWindow.firstResponder,
              let wkWebViewClass = NSClassFromString("WKWebView") else {
            return false
        }
        var current: NSResponder? = firstResponder
        while let responder = current {
            if responder.isKind(of: wkWebViewClass) {
                return true
            }
            if let view = responder as? NSView {
                current = view.superview
            } else {
                current = responder.nextResponder
            }
        }
        return false
    }

    private func handleLocalKeyDown(_ nsEvent: NSEvent) -> NSEvent? {
        let diagnosticsActivity: InputDelayDiagnostics.Activity = .webKeyboard
        let diagnosticsStart = InputDelayDiagnostics.shared.begin(diagnosticsActivity)
        defer { InputDelayDiagnostics.shared.end(diagnosticsActivity, diagnosticsStart) }
        guard isStarted,
              typoCorrector.isEnabled,
              let cgEvent = nsEvent.cgEvent,
              cgEvent.getIntegerValueField(.eventSourceUserData) == deferredKeyEventSentinel,
              isOwnAppFocusedWK() else {
            return nsEvent
        }
        cgEvent.setIntegerValueField(.eventSourceUserData, value: 0)
        typoCorrector.prefetchSelfWKFocusIfNeeded()
        return typoCorrector.handleKeyDown(cgEvent) ? nil : nsEvent
    }

    private func markDeferredKeyEvent(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: deferredKeyEventSentinel)
    }
}


/// 네 손가락 '닫기 ⌘W': 제스처 인식 시점 포인터 아래 실제 창을 AX hit test로 찾아 그 앱(PID)에만 ⌘W를 한 번 보낸다.
/// 애매하면 어떤 창에도 보내지 않고 취소한다. AX 작업은 전용 직렬 큐에서만 수행해 입력 콜백/메인을 막지 않는다.
enum PointerWindowCloser {
    private static let queue = DispatchQueue(label: "hantool.pointer-window-closer", qos: .userInitiated)
    private static let lock = NSLock()
    private static var inFlight = false
    private static let timeout: Float = 0.4
    private static let blockedBundles: Set<String> = [
        "com.apple.dock", "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.notificationcenterui",
        "com.apple.loginwindow", "com.apple.WindowManager", "com.apple.Spotlight", "com.apple.universalcontrol"
    ]
    private static let blockedRoles: Set<String> = [
        "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXPopover", "AXSheet", "AXDrawer", "AXDockItem", "AXApplication"
    ]

    @MainActor
    static func closeWindowUnderPointer() {
        guard AXIsProcessTrusted() else { return }
        // Cocoa(좌하단 원점) → Quartz 전역(좌상단 원점, 주 디스플레이 기준). 보조 모니터의 음수/큰 좌표도 같은 변환으로 맞는다.
        guard let primary = NSScreen.screens.first else { return }
        let m = NSEvent.mouseLocation
        let point = CGPoint(x: m.x, y: primary.frame.maxY - m.y)

        // 포인터 맨 위 창이 한툴 자기 창이면 AX(자기 프로세스 호출)를 쓰지 않고 메인 스레드 AppKit으로 ⌘W와 같은 경로를 탄다.
        let topNumber = NSWindow.windowNumber(at: m, belowWindowWithWindowNumber: 0)
        if topNumber > 0 {
            if let own = NSApp.window(withWindowNumber: topNumber) {
                closeOwnWindow(own)
                return
            }
        }
        // 맨 위 창을 판별 못 한 경우에도 포인터가 한툴 보이는 창 위면 AX 자기호출을 피한다.
        if topNumber <= 0, NSApp.windows.contains(where: { $0.isVisible && $0.frame.contains(m) }) { return }

        lock.lock()
        if inFlight { lock.unlock(); return } // 중복 제스처 무시
        inFlight = true
        lock.unlock()

        queue.async {
            defer { lock.lock(); inFlight = false; lock.unlock() }
            run(at: point)
        }
    }

    /// 자사 창이 지금도 닫을 수 있는 정상 대상인지(시트·패널·최소화 등 제외).
    @MainActor
    fileprivate static func ownWindowClosable(_ window: NSWindow) -> Bool {
        window.isVisible && !window.isMiniaturized && window.attachedSheet == nil && window.sheetParent == nil
            && !(window is NSPanel)
            && (window.styleMask.contains(.closable) || MailWindowCoordinator.shared.isWorkbenchWindow(window))
    }

    /// 포인터 맨 위 창이 여전히 같은 자사 창인지.
    @MainActor
    fileprivate static func pointerStillOver(_ window: NSWindow) -> Bool {
        let n = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        return n > 0 && NSApp.window(withWindowNumber: n) === window
    }

    @MainActor
    private static func releaseInFlight() { lock.lock(); inFlight = false; lock.unlock() }

    @MainActor
    private static func closeOwnWindow(_ window: NSWindow) {
        guard ownWindowClosable(window), let delegate = NSApp.delegate as? AppDelegate else { return }
        lock.lock()
        if inFlight { lock.unlock(); return } // 중복 제스처 무시
        inFlight = true
        lock.unlock()
        // 이미 활성화되어 key인 자사창은 포커스 전환을 기다리지 않고 즉시 한 번만 닫는다.
        // 첫 hit test(closeWindowUnderPointer)에서 이미 포인터 아래 창임을 확인했으므로 두 번째 WindowServer 조회를 피한다.
        if NSApp.isActive, NSApp.keyWindow === window {
            delegate.closeKeyWindowLikeShortcut()
            releaseInFlight()
            return
        }
        // 비활성 자사창은 타이머 폴링 대신 실제 key/활성화 전환 알림에서 한 번만 처리한다.
        // inFlight는 전환이 성공하거나 포기 조건에 도달할 때까지 유지되어 중복 닫기를 막는다.
        let waiter = OwnWindowCloseWaiter(window: window, delegate: delegate) {
            releaseInFlight()
        }
        waiter.start()
    }

    private static func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v
    }
    private static func str(_ e: AXUIElement, _ name: String) -> String? { attr(e, name) as? String }
    private static func elem(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(e, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    /// 포인터 아래 창과 PID. 닫을 수 없는 대상(메뉴·Dock·바탕화면·모달·시트 등)이면 nil.
    private static func resolveWindow(at point: CGPoint) -> (window: AXUIElement, pid: pid_t)? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success, let hit else { return nil }
        AXUIElementSetMessagingTimeout(hit, timeout)
        var pid: pid_t = 0
        guard AXUIElementGetPid(hit, &pid) == .success, pid > 0 else { return nil }
        // 한툴 자기 프로세스는 어떤 경우에도 AX로 다루지 않는다(AppKit 내부 충돌 방지).
        if pid == ProcessInfo.processInfo.processIdentifier { return nil }
        if let bid = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier, blockedBundles.contains(bid) { return nil }
        let role = str(hit, kAXRoleAttribute as String) ?? ""
        if blockedRoles.contains(role) { return nil }
        let window: AXUIElement
        if role == kAXWindowRole as String { window = hit }
        else if let w = elem(hit, kAXWindowAttribute as String) { window = w }
        else { return nil }
        AXUIElementSetMessagingTimeout(window, timeout)
        guard str(window, kAXRoleAttribute as String) == kAXWindowRole as String,
              str(window, kAXSubroleAttribute as String) == kAXStandardWindowSubrole as String,
              (attr(window, kAXModalAttribute as String) as? Bool) != true,
              (attr(window, kAXMinimizedAttribute as String) as? Bool) != true,
              let close = elem(window, kAXCloseButtonAttribute as String),
              (attr(close, kAXEnabledAttribute as String) as? Bool) != false else { return nil }
        // 붙은 시트가 있으면 ⌘W가 시트로 갈 수 있으므로 취소.
        if let kids = attr(window, kAXChildrenAttribute as String) as? [AXUIElement],
           kids.contains(where: { str($0, kAXRoleAttribute as String) == "AXSheet" }) { return nil }
        return (window, pid)
    }

    private static func focusedMatches(window: AXUIElement, pid: pid_t) -> Bool {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, timeout)
        guard let app = elem(systemWide, kAXFocusedApplicationAttribute as String) else { return false }
        var focusedPid: pid_t = 0
        guard AXUIElementGetPid(app, &focusedPid) == .success, focusedPid == pid else { return false }
        AXUIElementSetMessagingTimeout(app, timeout)
        guard let fw = elem(app, kAXFocusedWindowAttribute as String) else { return false }
        return CFEqual(fw, window)
    }

    private static func run(at point: CGPoint) {
        guard let target = resolveWindow(at: point) else { return }
        let (window, pid) = target
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, timeout)
        // 활성화 및 해당 창 올리기(기존 손쉬운 사용 권한만 사용).
        _ = AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, window)

        // 최대 약 1초 동안 포커스 일치를 기다린다(큐에서 대기하므로 메인/입력 콜백은 막지 않는다).
        var ok = false
        for _ in 0..<20 {
            if focusedMatches(window: window, pid: pid) { ok = true; break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard ok else { return }
        // 최종 확인: 포인터 아래 창이 여전히 같은 창이고 그 창이 포커스 상태여야 한다. 아니면 취소(재전송 없음).
        guard let again = resolveWindow(at: point), again.pid == pid, CFEqual(again.window, window),
              focusedMatches(window: window, pid: pid) else { return }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 13, keyDown: down)
            event?.flags = .maskCommand
            event?.postToPid(pid)
        }
    }
}

/// 비활성 자사창의 실제 key/활성화 전환을 기다린다. 타이머 폴링 대신 알림을 사용하고,
/// 완료 또는 포기 시 딱 한 번 completion을 호출해 inFlight가 잔류하지 않게 한다.
@MainActor
private final class OwnWindowCloseWaiter {
    private weak var window: NSWindow?
    private let delegate: AppDelegate
    private let completion: () -> Void
    private var keyObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var isFinished = false

    init(window: NSWindow, delegate: AppDelegate, completion: @escaping () -> Void) {
        self.window = window
        self.delegate = delegate
        self.completion = completion
    }

    func start() {
        guard !isFinished else { return }
        guard let window,
              PointerWindowCloser.ownWindowClosable(window),
              PointerWindowCloser.pointerStillOver(window) else {
            abandon()
            return
        }

        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [self] _ in
            MainActor.assumeIsolated { self.finishIfReady() }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [self] _ in
            MainActor.assumeIsolated { self.finishIfReady() }
        }
        // 전환이 끝나지 않는 비정상 경우의 정리용 타이머다. 정상 전환은 아래 알림에서 즉시 처리한다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [self] in
            MainActor.assumeIsolated { self.abandon() }
        }

        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        finishIfReady()
    }

    private func finishIfReady() {
        guard !isFinished, let window,
              NSApp.isActive,
              NSApp.keyWindow === window else { return }
        isFinished = true
        removeObservers()
        // 알림 동기 재진입 중 창을 닫고 start()의 makeKeyAndOrderFront가 다시 열지 않도록 다음 main 큐 턴에서 재검증 후 닫는다.
        DispatchQueue.main.async { [self, weak window] in
            guard let window,
                  NSApp.isActive,
                  NSApp.keyWindow === window,
                  PointerWindowCloser.ownWindowClosable(window),
                  PointerWindowCloser.pointerStillOver(window) else {
                completion()
                return
            }
            delegate.closeKeyWindowLikeShortcut()
            completion()
        }
    }

    private func abandon() {
        guard !isFinished else { return }
        isFinished = true
        removeObservers()
        completion()
    }

    private func removeObservers() {
        if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        keyObserver = nil
        activationObserver = nil
    }
}
