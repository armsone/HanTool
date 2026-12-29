import AppKit
import ApplicationServices
import AVFoundation
import Combine
import Contacts
import CoreGraphics
import HTTHTDCore
import HTTThemeCore
import ServiceManagement
import SwiftUI
import UserNotifications

/// 새 사용자 첫 설정의 시작 방식 선택.
enum FirstRunStartMode: String, CaseIterable, Identifiable {
    case playground
    case localOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .playground: return "놀이터와 시작"
        case .localOnly: return "놀이터 없이 시작"
        }
    }

    var subtitle: String {
        switch self {
        case .playground:
            return "하나 계정으로 로그인해 기존 설정을 자동으로 맞춥니다."
        case .localOnly:
            return "계정 없이 이 Mac에서 바로 모든 로컬 기능을 사용합니다."
        }
    }

    var systemImage: String {
        switch self {
        case .playground: return "square.3.layers.3d"
        case .localOnly: return "laptopcomputer"
        }
    }
}

/// Apple macOS 설정 도우미 스타일의 단계 흐름.
private enum FirstRunStep: Int, CaseIterable, Identifiable {
    case welcome
    case playgroundConnect
    case permissions
    case assistant
    case ready

    var id: Int { rawValue }
}

/// 새 사용자 첫 설정 창과 최초 실행 판정을 관리한다.
/// - 기존 설치 판정은 앱 시작 시 마이그레이션·로그인 항목 등록 등이 저장소를 쓰기 전에 1회 수행한다.
/// - 자동 실행(로그인/잠자기/브라우저 도우미)이나 URL·파일 열기 실행에서는 자동으로 띄우지 않는다.
@MainActor
final class FirstRunSetupCoordinator: NSObject, NSWindowDelegate, ObservableObject {
    static let shared = FirstRunSetupCoordinator()

    private static let completedKey = "HanTool.firstRunSetup.completed"
    private static let dismissedKey = "HanTool.firstRunSetup.dismissed"
    private static let pendingKey = "HanTool.firstRunSetup.pending"
    private static let modeKey = "HanTool.firstRunSetup.mode"
    /// 권한 단계 진행 중 표시. 값은 이미 지나간(건너뛴) 항목 목록이며, 키가 있으면 다음 실행에 권한 화면을 복원한다.
    private static let permissionsProgressKey = "HanTool.firstRunSetup.permissionsProgress.v1"
    /// 신규 설치 1회 추천 기본값 적용 마커(초기 설정 pending 마커와 분리).
    private static let recommendedDefaultsAppliedKey = "HanTool.firstRunSetup.recommendedDefaultsApplied.v1"
    /// 신규 설치 여부 영구 기록(계정 확인 후 추천 기본값 및 서버 현황 1회 적용 판정용).
    private static let isNewInstallKey = "HanTool.firstRunSetup.isNewInstall.v1"
    /// 신규 설치에서 놀이터 로그인 후 백업 없음 확인 시 서버 현황·메뉴 막대 1회 자동 켜기 마커.
    private static let playgroundServerDefaultsAppliedKey = "HanTool.firstRunSetup.playgroundServerDefaultsApplied.v1"

    /// 1.81.1까지의 '놀이터 경로를 골랐음' 기록. 계정 연결 여부를 알 수 없으므로 보수적으로 보호한다(새로 쓰지 않음).
    private static let playgroundAttemptedKey = "HanTool.firstRunSetup.playgroundAttempted.v1"
    /// 계정이 실제로 연결되었거나 동기화가 시작된 기록(이후 로컬 전환에는 자동 추천 금지).
    private static let accountInvolvedKey = "HanTool.firstRunSetup.accountInvolved.v1"
    /// 신규 설치의 하나 비서 자동 선택 1회 판정 마커.
    private static let hanaAssistantDecidedKey = "HanTool.firstRunSetup.hanaAssistantDecided.v1"

    /// 기존 설치 흔적을 확인하는 UserDefaults 키 목록(앱 시작 초기화가 쓰기 전에 판정).
    private static let existingInstallDefaultsKeys: [String] = [
        "LoginItemEnabledPreference",
        "WakeLaunchEnabledPreference",
        "HTT.BTN.migrationCompleted",
        "HTT.BTN.managementEnabled",
        "HTTWorkbenchWindowSavedFrame",
        "ccmbEnabled",
        "HandyDictationEnabled",
        "TrackpadEdge.preferences.v1",
        "TrackpadGuard.didPromptForAccessibility",
        "appearanceHotKeyIncludeShift",
        "attachedMailTranslationButton"
    ]

    @Published var selectedMode: FirstRunStartMode {
        didSet {
            guard !suppressModePersistence else { return }
            UserDefaults.standard.set(selectedMode.rawValue, forKey: Self.modeKey)
        }
    }
    @Published private(set) var presentationRefreshToken: Int = 0
    @Published private(set) var lastPresetAppliedNotice: String?

    private(set) var shouldAutoPresentOnFirstLaunch = false
    private var didCaptureInitialState = false
    private var suppressModePersistence = false
    private var window: NSWindow?
    private weak var loginItem: LoginItemManager?
    private var isAutomaticFirstRunSession = false
    private var onFirstRunFinish: (() -> Void)?
    /// 로컬을 골랐지만 놀이터 연결 확인이 끝나지 않아 추천 기본값 판정을 미룬 상태.
    private var pendingLocalDefaults = false

    private override init() {
        let savedMode = UserDefaults.standard.string(forKey: Self.modeKey)
            .flatMap(FirstRunStartMode.init(rawValue:))
        self.selectedMode = savedMode ?? (HanstreePlaygroundStore.shared.isConnected ? .playground : .localOnly)
        super.init()
    }

    var isNewInstall: Bool {
        UserDefaults.standard.bool(forKey: Self.isNewInstallKey)
    }

    /// 앱 시작 직후(마이그레이션·로그인 등록 등 저장 흔적을 쓰기 전)에 1회 호출해 신규 설치 여부를 판정한다.
    /// 주의: 계정 확인 전에는 추천 기본값을 즉시 적용하지 않는다.
    func captureInitialInstallationStateIfNeeded(loginItem: LoginItemManager) {
        self.loginItem = loginItem
        guard !didCaptureInitialState else { return }
        didCaptureInitialState = true

        let defaults = UserDefaults.standard
        // 완료한 뒤 메뉴에서 다시 연 수동 초기 설정도 권한 단계에서 종료됐다면 복원한다.
        let isResumingPermissions = permissionsProgress != nil
        if defaults.bool(forKey: Self.completedKey) || defaults.bool(forKey: Self.dismissedKey) {
            defaults.removeObject(forKey: Self.pendingKey)
            consumeAutomaticRecommendation()
            shouldAutoPresentOnFirstLaunch = isResumingPermissions
            return
        }

        if isResumingPermissions || defaults.bool(forKey: Self.pendingKey) {
            shouldAutoPresentOnFirstLaunch = true
            return
        }

        let persistent = Bundle.main.bundleIdentifier
            .flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
        let hasExistingDefaults = Self.existingInstallDefaultsKeys.contains {
            persistent[$0] != nil
        }
        let diagnosticsLog = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/ScreenTranslator/diagnostics.log")
        let hasDiagnosticsLog = FileManager.default.fileExists(atPath: diagnosticsLog.path)

        if hasExistingDefaults || hasDiagnosticsLog {
            // 기존 설치 사용자는 첫 설정을 자동으로 띄우지 않고 기존 설정·탭을 그대로 유지한다.
            shouldAutoPresentOnFirstLaunch = false
            return
        }

        defaults.set(true, forKey: Self.pendingKey)
        defaults.set(true, forKey: Self.isNewInstallKey)
        shouldAutoPresentOnFirstLaunch = true
    }

    var permissionsProgress: [String]? {
        UserDefaults.standard.stringArray(forKey: Self.permissionsProgressKey)
    }

    /// nil 이면 진행 중 표시를 지운다.
    func savePermissionsProgress(_ passed: [String]?) {
        if let passed {
            UserDefaults.standard.set(passed, forKey: Self.permissionsProgressKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.permissionsProgressKey)
        }
    }

    /// 로그인 창이 닫힌 뒤 열려 있는 초기 설정 창을 다시 앞으로 가져온다.
    func refocusWindow() {
        guard let window, window.isVisible else { return }
        window.makeKeyAndOrderFront(nil)
    }

    /// 신규 설치에서 로컬 직접 선택 시 또는 놀이터 로그인 후 백업 없음 확인 시에만 1회 추천 기본값을 적용한다.
    /// 기존 설치·기존 계정 백업 복원·동기화 실패/확인 중에는 절대 덮어쓰지 않는다.
    @discardableResult
    func applyNewInstallRecommendedDefaultsIfEligible(includePlaygroundServerDefaults: Bool) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: Self.isNewInstallKey),
              !defaults.bool(forKey: Self.recommendedDefaultsAppliedKey),
              !defaults.bool(forKey: Self.completedKey),
              !defaults.bool(forKey: Self.dismissedKey) else {
            return false
        }
        consumeAutomaticRecommendation()
        applyRecommendedPreset(overwriteExisting: false)

        if includePlaygroundServerDefaults,
           selectedMode == .playground,
           HanstreePlaygroundStore.shared.isConnected,
           !defaults.bool(forKey: Self.playgroundServerDefaultsAppliedKey) {
            defaults.set(true, forKey: Self.playgroundServerDefaultsAppliedKey)
            CCMBIntegration.shared.setEnabled(true)
            CCMBIntegration.shared.setShowMenuBar(true)
        }
        return true
    }

    /// 자동 추천 자격을 영구히 소진한다. 수동 '추천 설정 적용'에는 영향이 없다.
    func consumeAutomaticRecommendation() {
        UserDefaults.standard.set(true, forKey: Self.recommendedDefaultsAppliedKey)
    }

    func noteAccountInvolved() {
        UserDefaults.standard.set(true, forKey: Self.accountInvolvedKey)
    }

    private var isAccountInvolved: Bool {
        UserDefaults.standard.bool(forKey: Self.accountInvolvedKey)
            || UserDefaults.standard.bool(forKey: Self.playgroundAttemptedKey)
            || HanstreePlaygroundStore.shared.isConnected
    }

    /// 로컬 시작 선택. 로그인을 끝내기 전에 취소했다면 처음부터 로컬을 고른 것과 같게 처리한다.
    func chooseLocalStart() {
        pendingLocalDefaults = true
        resolvePendingLocalStart()
    }

    /// 연결 확인이 끝난 뒤에만 판정한다. 계정이 연결된 적이 있으면 추천값 없이 자격만 소진한다.
    func resolvePendingLocalStart() {
        guard pendingLocalDefaults, selectedMode == .localOnly else { return }
        if isAccountInvolved {
            consumeAutomaticRecommendation()
        } else {
            guard !HanstreePlaygroundStore.shared.isChecking else { return }
            _ = applyNewInstallRecommendedDefaultsIfEligible(includePlaygroundServerDefaults: false)
        }
        pendingLocalDefaults = false
    }

    /// 신규 설치의 현재 계정 동기화가 성공했을 때 1회만 판정한다. 백업이 있으면 아무것도 바꾸지 않는다.
    func decideHanaAssistantIfEligible(hasRemoteBackup: Bool, appModel: HTTHTDCore.AppModel) {
        let defaults = UserDefaults.standard
        guard isNewInstall, selectedMode == .playground,
              !defaults.bool(forKey: Self.hanaAssistantDecidedKey),
              !defaults.bool(forKey: Self.completedKey),
              !defaults.bool(forKey: Self.dismissedKey) else { return }
        defaults.set(true, forKey: Self.hanaAssistantDecidedKey)
        if !hasRemoteBackup {
            FirstRunAssistantDefaults.enableHanaIfUntouched(appModel: appModel)
        }
    }

    /// 기존 설치 사용자도 원할 때 세부 설정에서 명시적으로 호출할 수 있는 추천 설정 적용.
    func applyRecommendedPresetByUser() {
        applyRecommendedPreset(overwriteExisting: true)
        lastPresetAppliedNotice = "추천 설정을 적용했습니다. 휴지통 이동을 수반하는 자동 정리는 별도 선택으로 유지했습니다."
    }

    private func applyRecommendedPreset(overwriteExisting: Bool) {
        // 1. 입력 도우미 & 트랙패드 보호 & 네 손가락 제스처
        if !InputMateCoordinator.shared.migrationFailed {
            var prefs = InputMateCoordinator.shared.settings.preferences
            prefs.isEnabled = true
            prefs.correctKoreanTypos = true
            prefs.preferKoreanTypoCorrection = true
            prefs.correctMixedAndRestoreEnglish = true
            prefs.continuousLanguageSwitching = true
            prefs.manualWordConversionEnabled = true
            prefs.sentenceTranslationEnabled = true
            prefs.personalDictionaryEnabled = true
            prefs.personalDictionaryAutoLearnEnabled = true
            prefs.firstWordRecoveryEnabled = false
            prefs.trackpadProtectionEnabled = true
            prefs.blockClicks = true
            prefs.blockScrolling = true
            prefs.blockPointerMovement = true
            prefs.fourFingerSwipeEnabled = true
            prefs.fourFingerSwipeUp = FourFingerSwipeAction(.missionControl)
            prefs.fourFingerSwipeDown = FourFingerSwipeAction(.close)
            prefs.fourFingerSwipeLeft = FourFingerSwipeAction(.back)
            prefs.fourFingerSwipeRight = FourFingerSwipeAction(.back)
            InputMateCoordinator.shared.settings.preferences = prefs
        }

        // 2. 트랙패드 가장자리 (상단: 다운로드 · 음소거 · 밝기 전환) — 기존 맞춤 슬롯 보존
        let edgePrefs = TrackpadEdgePreferences.shared
        var edge = edgePrefs.value
        edge.enabled = true
        if overwriteExisting || edge.slots.isEmpty {
            edge.slots = [
                TrackpadEdgeSlot(action: TrackpadEdgeAction(kind: .folderShortcut, value: "builtin-downloads", name: "다운로드")),
                TrackpadEdgeSlot(action: TrackpadEdgeAction(kind: .toggleMute, value: "", name: "음소거 전환")),
                TrackpadEdgeSlot(action: TrackpadEdgeAction(kind: .toggleBrightness, value: "", name: "밝기 전환"))
            ]
        }
        edgePrefs.value = edge

        // 3. 앱별 입력 언어 활성화 (터미널·iTerm2·BetterTouchTool = ABC, Codex·ChatGPT·카카오톡(일반/개발) = 두벌식)
        let langStore = InputMateCoordinator.shared.appInputLanguageStore
        langStore.isEnabled = true
        let installedSources = AppInputLanguageStore.installedInputSources()
        let abcSource = installedSources.first { $0.inputSourceID == "com.apple.keylayout.ABC" }
            ?? installedSources.first { $0.inputSourceID.lowercased().contains("abc") }
            ?? InstalledInputSource(inputSourceID: "com.apple.keylayout.ABC", localizedName: "ABC")
        let koreanSource = installedSources.first { $0.inputSourceID == "com.apple.inputmethod.Korean.2SetKorean" }
            ?? installedSources.first { $0.inputSourceID.lowercased().contains("2setkorean") }
            ?? InstalledInputSource(inputSourceID: "com.apple.inputmethod.Korean.2SetKorean", localizedName: "두벌식")

        let defaultLanguageRules: [AppInputLanguageRule] = [
            AppInputLanguageRule(bundleID: "com.apple.Terminal", displayName: "터미널", inputSourceID: abcSource.inputSourceID, inputSourceName: abcSource.localizedName),
            AppInputLanguageRule(bundleID: "com.googlecode.iterm2", displayName: "iTerm2", inputSourceID: abcSource.inputSourceID, inputSourceName: abcSource.localizedName),
            AppInputLanguageRule(bundleID: "com.hegenberg.BetterTouchTool", displayName: "BetterTouchTool", inputSourceID: abcSource.inputSourceID, inputSourceName: abcSource.localizedName),
            AppInputLanguageRule(bundleID: "com.openai.codex", displayName: "Codex", inputSourceID: koreanSource.inputSourceID, inputSourceName: koreanSource.localizedName),
            AppInputLanguageRule(bundleID: "com.openai.chat", displayName: "ChatGPT", inputSourceID: koreanSource.inputSourceID, inputSourceName: koreanSource.localizedName),
            AppInputLanguageRule(bundleID: "com.kakao.KakaoTalkMac", displayName: "카카오톡", inputSourceID: koreanSource.inputSourceID, inputSourceName: koreanSource.localizedName),
            AppInputLanguageRule(bundleID: "com.kakao.KakaoTalkDevMac", displayName: "카카오톡 (개발)", inputSourceID: koreanSource.inputSourceID, inputSourceName: koreanSource.localizedName)
        ]
        if overwriteExisting {
            langStore.addOrUpdateRules(defaultLanguageRules)
        } else {
            let missingRules = defaultLanguageRules.filter { langStore.rule(for: $0.bundleID) == nil }
            if !missingRules.isEmpty {
                langStore.addOrUpdateRules(missingRules)
            }
        }

        // 4. 네트워크 속도 메뉴 막대 표시
        NetworkRateDisplayStore.shared.location = .menuBar

        // 5. 호출 단축키 (Shift 두 번 한툴, Command 두 번 비서 유지)
        if overwriteExisting {
            BrowserDoubleTapShortcut.shared.browserModifier = .shift
            BrowserDoubleTapShortcut.shared.assistantModifier = .command
        }

        // 6. Mac 관리 켜기·자동 새로고침·파일 자동 검사 (휴지통 이동 자동 정리는 별도 사용자 동의만)
        let btn = BTNIntegration.shared
        if !btn.hasMigrationError {
            btn.isManagementEnabled = true
            btn.isAutoRefreshEnabled = true
            btn.model.fileCare.isAutoScanEnabled = true
        }

        // 7. 받아쓰기 신규 기본 Turbo Q8 (확인 없이 대용량 내려받지 않음)
        HandyDictationController.shared.applyPreferredModelIfUnset(.turboQ8)
    }

    /// 첫 직접 실행 시 브라우저보다 먼저 첫 설정 창을 띄운다.
    func presentForAutomaticFirstRun(onFinish: @escaping () -> Void) {
        shouldAutoPresentOnFirstLaunch = false
        isAutomaticFirstRunSession = true
        onFirstRunFinish = onFinish
        showWindow()
    }

    /// 메뉴('한툴 > 초기 설정…') 또는 앱 설정 맨 위 버튼에서 언제든 다시 연다.
    func presentFromSettings() {
        if !isAutomaticFirstRunSession {
            onFirstRunFinish = nil
        }
        showWindow()
    }

    /// '나중에' 클릭: 이번 첫 설정을 건너뛰고 다음 실행에 다시 강제로 띄우지 않는다.
    func deferSetup() {
        UserDefaults.standard.set(true, forKey: Self.dismissedKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        shouldAutoPresentOnFirstLaunch = false
        finishAndClose()
    }

    /// '완료' 클릭: 첫 설정 완료를 기록하고 닫는다.
    func completeSetup() {
        UserDefaults.standard.set(true, forKey: Self.completedKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        shouldAutoPresentOnFirstLaunch = false
        finishAndClose()
    }

    /// '한툴 시작': 완료를 기록하고 실제 한툴 창을 연다.
    func startHanTool() {
        let wasAuto = isAutomaticFirstRunSession
        completeSetup()
        // 최초 실행 세션은 완료 콜백이 창을 연다.
        if !wasAuto {
            MailWindowCoordinator.shared.openBrowserMain()
        }
    }

    private func finishAndClose() {
        savePermissionsProgress(nil)
        consumeAutomaticRecommendation()
        let completion = onFirstRunFinish
        let wasAuto = isAutomaticFirstRunSession
        onFirstRunFinish = nil
        isAutomaticFirstRunSession = false
        window?.orderOut(nil)
        if wasAuto {
            completion?()
        }
    }

    private func syncDefaultModeIfUnset() {
        guard UserDefaults.standard.string(forKey: Self.modeKey) == nil else { return }
        let defaultMode: FirstRunStartMode = HanstreePlaygroundStore.shared.isConnected ? .playground : .localOnly
        guard selectedMode != defaultMode else { return }
        suppressModePersistence = true
        selectedMode = defaultMode
        suppressModePersistence = false
    }

    private func showWindow() {
        syncDefaultModeIfUnset()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        let targetWindow = window ?? makeWindow()
        if targetWindow.isMiniaturized {
            targetWindow.deminiaturize(nil)
        }
        presentationRefreshToken &+= 1
        NSApp.activate(ignoringOtherApps: true)
        targetWindow.makeKeyAndOrderFront(nil)
        targetWindow.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        let rootView = FirstRunSetupView(
            coordinator: self,
            loginItem: loginItem ?? LoginItemManager()
        )
        let hosting = NSHostingController(rootView: rootView)
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(640, max(560, visibleFrame.width - 80))
        let height = min(560, max(460, visibleFrame.height - 80))
        let contentSize = NSSize(width: width, height: height)
        let frame = NSRect(
            x: visibleFrame.midX - width / 2,
            y: visibleFrame.midY - height / 2,
            width: width,
            height: height
        ).integral

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.contentViewController = hosting
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = []
        }
        hosting.preferredContentSize = contentSize
        win.title = "한툴 초기 설정"
        win.identifier = NSUserInterfaceItemIdentifier("htt-first-run-setup")
        win.isReleasedWhenClosed = false
        win.minSize = NSSize(width: 540, height: 440)
        win.contentMinSize = NSSize(width: 540, height: 440)
        win.setContentSize(contentSize)
        win.delegate = self
        win.center()
        self.window = win
        return win
    }

    func windowWillClose(_ notification: Notification) {
        // 사용자가 창을 직접 닫은 경우(앱 종료 때는 호출되지 않음)에는 다시 복원하지 않는다.
        savePermissionsProgress(nil)
        consumeAutomaticRecommendation()
        guard isAutomaticFirstRunSession else { return }
        UserDefaults.standard.set(true, forKey: Self.dismissedKey)
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        shouldAutoPresentOnFirstLaunch = false
        let completion = onFirstRunFinish
        onFirstRunFinish = nil
        isAutomaticFirstRunSession = false
        DispatchQueue.main.async {
            completion?()
        }
    }
}

// MARK: - 권한 상태 관찰자

private enum PermissionAssessment: Equatable {
    case granted
    case notRequested
    case denied
    case notAllowed
    case unavailable
    case requiresApproval

    var label: String {
        switch self {
        case .granted: return "허용됨"
        case .notRequested: return "요청 필요"
        case .denied: return "거부됨"
        case .notAllowed: return "미허용"
        case .unavailable: return "확인 불가"
        case .requiresApproval: return "승인 필요"
        }
    }

    var systemImage: String {
        switch self {
        case .granted: return "checkmark.circle.fill"
        case .notRequested: return "circle"
        case .denied: return "xmark.circle.fill"
        case .notAllowed: return "exclamationmark.circle"
        case .unavailable: return "questionmark.circle"
        case .requiresApproval: return "exclamationmark.circle.fill"
        }
    }

    var tintColor: Color {
        switch self {
        case .granted: return .green
        case .notRequested: return .secondary
        case .denied: return .orange
        case .notAllowed: return .orange
        case .unavailable: return .secondary
        case .requiresApproval: return .orange
        }
    }
}

@MainActor
private final class FirstRunPermissionsModel: ObservableObject {
    @Published var accessibilityGranted: Bool = false
    @Published var screenRecordingGranted: Bool = false
    @Published var microphoneStatus: AVAuthorizationStatus = .notDetermined
    @Published var loginItemStatus: SMAppService.Status = .notRegistered
    @Published var loginItemDescription: String = "확인 중"
    @Published var loginItemError: String?
    /// nil 이면 아직 조회 중.
    @Published var notificationStatus: UNAuthorizationStatus?
    @Published var contactsStatus: CNAuthorizationStatus = .notDetermined

    /// 사용자가 화면 기록 권한을 요청하거나 설정을 열었으나 아직 반영되지 않은 경우(재시작 안내 구분용).
    @Published var didAttemptScreenRecording: Bool = false
    /// 사용자가 손쉬운 사용 권한을 요청하거나 설정을 열었으나 아직 허용되지 않은 경우.
    @Published var didAttemptAccessibility: Bool = false

    private let loginItem: LoginItemManager
    private var activeObserver: AnyCancellable?

    init(loginItem: LoginItemManager) {
        self.loginItem = loginItem
        refresh()
        activeObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refresh()
            }
    }

    var isInstalledInApplications: Bool {
        loginItem.isInstalledInApplications
    }

    var accessibilityAssessment: PermissionAssessment {
        if accessibilityGranted { return .granted }
        return didAttemptAccessibility ? .notAllowed : .notRequested
    }

    var screenRecordingAssessment: PermissionAssessment {
        if screenRecordingGranted { return .granted }
        return didAttemptScreenRecording ? .notAllowed : .notRequested
    }

    var microphoneAssessment: PermissionAssessment {
        switch microphoneStatus {
        case .authorized: return .granted
        case .notDetermined: return .notRequested
        case .denied, .restricted: return .denied
        @unknown default: return .unavailable
        }
    }

    var loginItemAssessment: PermissionAssessment {
        if !isInstalledInApplications { return .unavailable }
        switch loginItemStatus {
        case .enabled: return .granted
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound: return .notRequested
        @unknown default: return .unavailable
        }
    }

    func refresh() {
        accessibilityGranted = AXIsProcessTrusted()
        if accessibilityGranted { didAttemptAccessibility = false }
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        if screenRecordingGranted { didAttemptScreenRecording = false }
        microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        loginItem.reloadStatusNow()
        loginItemStatus = loginItem.menuStatus
        loginItemDescription = loginItem.menuStatusDescription
        loginItemError = loginItem.userFailureReason
        contactsStatus = CNContactStore.authorizationStatus(for: .contacts)
        refreshNotificationStatus()
    }

    private func refreshNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { @Sendable [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor [weak self] in
                self?.notificationStatus = status
            }
        }
    }

    var notificationAssessment: PermissionAssessment {
        switch notificationStatus {
        case .authorized, .provisional: return .granted
        case .notDetermined: return .notRequested
        case .denied: return .denied
        default: return .unavailable
        }
    }

    var contactsAssessment: PermissionAssessment {
        switch contactsStatus {
        case .authorized: return .granted
        case .notDetermined: return .notRequested
        case .denied, .restricted: return .denied
        default: return .unavailable
        }
    }

    /// 사용자가 버튼을 눌렀을 때만 호출한다.
    func requestNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { @Sendable [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    /// 사용자가 버튼을 눌렀을 때만 호출한다. 연락처 데이터는 읽지 않는다.
    func requestContacts() {
        CNContactStore().requestAccess(for: .contacts) { @Sendable [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func requestAccessibility() {
        didAttemptAccessibility = true
        InputMateCoordinator.shared.appState.requestAccessibilityPermission()
        refresh()
    }

    func openAccessibilitySettings() {
        didAttemptAccessibility = true
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestScreenRecording() {
        didAttemptScreenRecording = true
        _ = CGRequestScreenCaptureAccess()
        refresh()
    }

    func openScreenRecordingSettings() {
        didAttemptScreenRecording = true
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    func setLoginItemEnabled(_ enabled: Bool) {
        if enabled {
            loginItem.enableByUserClick()
        } else {
            loginItem.disableByUserClick()
        }
        refresh()
        HTDHostExport.shared.refreshHostCommands()
    }

    func openLoginItemsSettings() {
        loginItem.openSystemSettings()
    }

    func openPrivacySettings(anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    func openNotificationsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 하단 버튼이 하나씩 진행하는 권한 항목(표시 순서).
private enum FirstRunPermissionItem: String, CaseIterable {
    case accessibility, screenRecording, microphone, notifications, contacts, loginItem
    case filesAndFolders, fullDisk, automation

    var title: String {
        switch self {
        case .accessibility: return "손쉬운 사용"
        case .screenRecording: return "화면 기록"
        case .microphone: return "마이크"
        case .notifications: return "알림"
        case .contacts: return "연락처"
        case .loginItem: return "로그인 항목"
        case .filesAndFolders: return "파일 및 폴더"
        case .fullDisk: return "전체 디스크 접근"
        case .automation: return "자동화"
        }
    }

    /// 상태를 확인할 수 없어 설정 창만 여는 항목의 개인정보 보호 창 주소.
    var settingsOnlyAnchor: String? {
        switch self {
        case .filesAndFolders: return "Privacy_FilesAndFolders"
        case .fullDisk: return "Privacy_AllFiles"
        case .automation: return "Privacy_Automation"
        default: return nil
        }
    }
}

// MARK: - 첫 설정 메인 뷰 (Apple 설정 도우미 스타일)

private struct FirstRunSetupView: View {
    @ObservedObject var coordinator: FirstRunSetupCoordinator
    @StateObject private var permissions: FirstRunPermissionsModel

    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @ObservedObject private var playground = HanstreePlaygroundStore.shared
    @ObservedObject private var hostExport = HTDHostExport.shared
    @ObservedObject private var doubleTapShortcut = BrowserDoubleTapShortcut.shared

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var step: FirstRunStep = .welcome
    @State private var syncPhase: FirstRunProfileSyncPhase = .idle
    @State private var syncRetryTrigger: Int = 0
    @State private var awaitingWebAuthReturn: Bool = false
    @State private var loginAttemptFailedNotice: String?
    @State private var pendingCanonicalLoginAfterCheck: Bool = false
    @State private var assistantState: FirstRunAssistantState = .needsLogin
    @State private var showAdvancedSettingsSheet: Bool = false
    /// 건너뛰었거나 설정 창을 확인하고 돌아온 항목(순서대로). 허용으로 간주하지 않는다.
    @State private var passedPermissions: [FirstRunPermissionItem] = []
    @State private var openedSettingsItem: FirstRunPermissionItem?
    @State private var readyCameFromAssistant = false

    init(coordinator: FirstRunSetupCoordinator, loginItem: LoginItemManager) {
        self.coordinator = coordinator
        _permissions = StateObject(wrappedValue: FirstRunPermissionsModel(loginItem: loginItem))
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                switch step {
                case .welcome:
                    welcomeStepView
                case .playgroundConnect:
                    playgroundConnectStepView
                case .permissions:
                    permissionsStepView
                case .assistant:
                    assistantStepView
                case .ready:
                    readyStepView
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: step)

            Divider()

            footerBar
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(appearance.effectiveColorScheme(for: systemColorScheme))
        .background(
            FirstRunProfileSyncBridgeView(
                appModel: hostExport.appModel,
                autoSyncEnabled: step == .playgroundConnect && playground.isConnected,
                retryTrigger: syncRetryTrigger,
                onPhaseChange: handleSyncPhaseChange
            )
        )
        .background(
            FirstRunAssistantStateBridge(
                appModel: hostExport.appModel,
                probeEnabled: step == .permissions || step == .assistant,
                onChange: { next in
                    assistantState = next
                    if step == .assistant && next == .ready {
                        moveTo(.ready)
                    }
                }
            )
        )
        .sheet(isPresented: $showAdvancedSettingsSheet) {
            FirstRunAdvancedSettingsSheet(coordinator: coordinator)
        }
        .onAppear {
            resetToInitialState()
        }
        .onChange(of: coordinator.presentationRefreshToken) { _, _ in
            resetToInitialState()
        }
        .onChange(of: playground.isChecking) { _, isChecking in
            if !isChecking { coordinator.resolvePendingLocalStart() }
            guard !isChecking, pendingCanonicalLoginAfterCheck else { return }
            pendingCanonicalLoginAfterCheck = false
            if step == .playgroundConnect && !playground.isConnected {
                beginCanonicalPlaygroundLogin()
            }
        }
        .onChange(of: playground.isConnected) { _, connected in
            if connected {
                coordinator.noteAccountInvolved()
                awaitingWebAuthReturn = false
                loginAttemptFailedNotice = nil
                pendingCanonicalLoginAfterCheck = false
                if step == .playgroundConnect { coordinator.refocusWindow() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
            doubleTapShortcut.updateAccessibilityStatus()
            hostExport.refreshHostCommands()
            // 설정 창을 확인하고 돌아오면 다음 항목으로 넘어간다(허용 여부는 바꾸지 않는다).
            if let item = openedSettingsItem {
                openedSettingsItem = nil
                passPermission(item)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            guard awaitingWebAuthReturn, FirstRunPlaygroundLoginWindow.matches(note.object) else { return }
            // 성공 시에도 창이 닫히므로 서버 확인이 시작될 시간을 둔 뒤 판정한다.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard awaitingWebAuthReturn, !playground.isConnected, !playground.isChecking else { return }
                awaitingWebAuthReturn = false
                loginAttemptFailedNotice = "로그인 창이 닫혔거나 완료되지 않았습니다. 다시 로그인하거나 이전으로 돌아갈 수 있습니다."
            }
        }
    }

    private func resetToInitialState() {
        step = .welcome
        awaitingWebAuthReturn = false
        loginAttemptFailedNotice = nil
        pendingCanonicalLoginAfterCheck = false
        showAdvancedSettingsSheet = false
        passedPermissions = []
        openedSettingsItem = nil
        readyCameFromAssistant = false
        // 권한 단계에서 종료된 경우에는 계정·추천 설정을 다시 적용하지 않고 그 화면만 복원한다.
        if let saved = coordinator.permissionsProgress {
            passedPermissions = saved.compactMap(FirstRunPermissionItem.init(rawValue:))
            step = .permissions
        }
        permissions.refresh()
        doubleTapShortcut.updateAccessibilityStatus()
        hostExport.refreshHostCommands()
    }

    private func moveTo(_ next: FirstRunStep) {
        coordinator.savePermissionsProgress(next == .permissions ? passedPermissions.map(\.rawValue) : nil)
        if reduceMotion {
            step = next
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                step = next
            }
        }
    }

    // MARK: - 1단계: 시작 방식 선택 (스크롤 없이 한눈에)

    private var welcomeStepView: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)

            Image(systemName: "sparkles")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 16)
                .accessibilityHidden(true)

            Text("한툴 시작하기")
                .font(.title.bold())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 6)

            Text("사용 방식을 고르면 필요한 권한만 확인하고 바로 시작합니다.")
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 28)

            VStack(spacing: 10) {
                ForEach(FirstRunStartMode.allCases) { mode in
                    SetupChoiceRow(
                        systemImage: mode.systemImage,
                        title: mode.title,
                        subtitle: mode.subtitle,
                        action: { handleStartModeSelection(mode) }
                    )
                }
            }
            .frame(maxWidth: 440)

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleStartModeSelection(_ mode: FirstRunStartMode) {
        coordinator.selectedMode = mode
        switch mode {
        case .playground:
            loginAttemptFailedNotice = nil
            awaitingWebAuthReturn = false
            moveTo(.playgroundConnect)
            if playground.isConnected {
                // 이미 연결되어 있으면 비밀번호 재요청 없이 자동 동기화 진행
                syncRetryTrigger &+= 1
            } else if playground.isChecking {
                pendingCanonicalLoginAfterCheck = true
            } else {
                beginCanonicalPlaygroundLogin()
            }
        case .localOnly:
            // 신규 설치가 계정과 무관하게 처음 로컬을 선택한 경우에만 1회 추천 기본값 적용
            coordinator.chooseLocalStart()
            moveTo(.permissions)
        }
    }

    private func beginCanonicalPlaygroundLogin() {
        guard !playground.isConnected, !playground.isChecking else { return }
        guard let host = HanstreePlaygroundStore.canonicalOrigin.host, !host.isEmpty else {
            loginAttemptFailedNotice = "공식 놀이터 주소를 확인할 수 없습니다. 네트워크 상태를 확인하고 다시 시도하세요."
            return
        }
        loginAttemptFailedNotice = nil
        switch playground.beginLogin(host: host, onSuccess: {
            awaitingWebAuthReturn = false
            loginAttemptFailedNotice = nil
        }) {
        case .empty:
            awaitingWebAuthReturn = false
            loginAttemptFailedNotice = "공식 놀이터 주소를 확인할 수 없습니다."
        case .invalid(let message):
            awaitingWebAuthReturn = false
            loginAttemptFailedNotice = message
        case .valid:
            awaitingWebAuthReturn = true
        }
    }

    private func handleSyncPhaseChange(_ next: FirstRunProfileSyncPhase) {
        syncPhase = next
        guard playground.isConnected else { return }
        switch next {
        case .syncing, .synced, .otherAccount, .paused, .failed, .signedOut:
            coordinator.noteAccountInvolved()
        case .idle, .unavailable:
            break
        }
        switch next {
        case .synced(let account, let hasRemoteBackup, _):
            // 지금 로그인한 계정의 결과만 사용한다.
            guard isCurrentAccount(account) else { return }
            if hasRemoteBackup {
                coordinator.consumeAutomaticRecommendation()
            } else if coordinator.selectedMode == .playground {
                _ = coordinator.applyNewInstallRecommendedDefaultsIfEligible(includePlaygroundServerDefaults: true)
            }
            coordinator.decideHanaAssistantIfEligible(hasRemoteBackup: hasRemoteBackup, appModel: hostExport.appModel)
        case .otherAccount:
            coordinator.consumeAutomaticRecommendation()
        default:
            break
        }
    }

    /// 동기화 식별자는 'master' 또는 'account:<id>'.
    private func isCurrentAccount(_ account: String?) -> Bool {
        guard let account, let current = playground.accountKey else { return false }
        return account == current || account == "account:\(current)"
    }

    private var isSyncedForAnotherAccount: Bool {
        if case .synced(let account, _, _) = syncPhase { return !isCurrentAccount(account) }
        return false
    }

    /// 현재 계정의 동기화 성공(또는 사용자가 직접 일시정지한 상태)에서만 다음으로 넘어간다.
    private var canContinueFromPlayground: Bool {
        guard playground.isConnected, !playground.isChecking else { return false }
        switch syncPhase {
        case .synced(let account, _, _): return isCurrentAccount(account)
        case .paused: return true
        default: return false
        }
    }

    private func recoverSignedOut() {
        Task { @MainActor in
            await playground.refreshEligibility()
            guard step == .playgroundConnect else { return }
            if playground.isConnected {
                syncRetryTrigger &+= 1
            } else {
                beginCanonicalPlaygroundLogin()
            }
        }
    }

    // MARK: - 2단계: 놀이터 로그인 및 자동 동기화

    private var playgroundConnectStepView: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 20)

            Image(systemName: playgroundStepSymbol)
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 16)
                .accessibilityHidden(true)

            Text(playgroundStepTitle)
                .font(.title.bold())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .padding(.bottom, 6)

            Text(playgroundStepSubtitle)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 440)
                .padding(.bottom, 24)

            playgroundStatusContent
                .frame(maxWidth: 440)

            Spacer(minLength: 24)
        }
        .padding(.horizontal, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var playgroundStepSymbol: String {
        if !playground.isConnected {
            return "person.crop.circle"
        }
        switch syncPhase {
        case .synced:
            return "checkmark.circle"
        case .failed, .otherAccount:
            return "exclamationmark.circle"
        default:
            return "arrow.triangle.2.circlepath"
        }
    }

    private var playgroundStepTitle: String {
        if playground.isChecking {
            return "놀이터 연결 확인 중"
        }
        if !playground.isConnected {
            return awaitingWebAuthReturn ? "공식 로그인 진행 중" : "놀이터 로그인"
        }
        if isSyncedForAnotherAccount {
            return "계정 확인 필요"
        }
        switch syncPhase {
        case .syncing, .idle:
            return "기존 설정 동기화 중"
        case .synced(_, let hasRemoteBackup, _):
            return hasRemoteBackup ? "기존 설정을 가져왔습니다" : "새 계정 준비 완료"
        case .paused:
            return "놀이터 연결됨"
        case .otherAccount:
            return "다른 계정 확인 필요"
        case .signedOut:
            return "다시 로그인이 필요합니다"
        case .failed, .unavailable:
            return "동기화를 완료하지 못했습니다"
        }
    }

    private var playgroundStepSubtitle: String {
        if !playground.isConnected {
            return "로그인하면 기존 설정·즐겨찾기·저장된 항목을 자동으로 맞춥니다."
        }
        if isSyncedForAnotherAccount {
            return "지금 로그인한 계정의 동기화 결과가 아닙니다. 다시 시도해 주세요."
        }
        switch syncPhase {
        case .syncing, .idle:
            return "계정에 저장된 기존 설정이 있는지 확인하고 자동으로 가져옵니다."
        case .synced(_, let hasRemoteBackup, _):
            return hasRemoteBackup
                ? "이 계정의 기존 설정을 그대로 유지했습니다. 다음 단계에서 권한을 확인하세요."
                : "계정에 기존 백업이 없어 추천 설정을 준비했습니다. 다음 단계에서 권한을 확인하세요."
        case .paused:
            return "자동 동기화가 일시정지되어 있어 이 Mac의 설정을 그대로 유지합니다."
        case .otherAccount:
            return "기존 연결 계정과 달라 자동 덮어쓰기를 멈췄습니다. 세부 설정에서 계정을 전환할 수 있습니다."
        case .signedOut:
            return "세션이 만료되었습니다. 다시 로그인해 이어서 동기화하세요."
        case .failed(let message):
            return message
        case .unavailable:
            return "동기화 상태를 확인할 수 없습니다. 잠시 후 다시 시도하거나 이전으로 돌아갈 수 있습니다."
        }
    }

    @ViewBuilder
    private var playgroundStatusContent: some View {
        VStack(spacing: 12) {
            if playground.isChecking || (playground.isConnected && syncPhase == .syncing) {
                ProgressView()
                    .controlSize(.regular)
                    .padding(.vertical, 8)
            } else if !playground.isConnected {
                if let notice = loginAttemptFailedNotice {
                    Text(notice)
                        .font(.callout)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button(awaitingWebAuthReturn ? "로그인 창 다시 열기" : "하나 로그인") {
                    beginCanonicalPlaygroundLogin()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else if isSyncedForAnotherAccount {
                Button("다시 시도") { syncRetryTrigger &+= 1 }
                    .buttonStyle(.borderedProminent)
            } else {
                switch syncPhase {
                case .idle:
                    ProgressView()
                        .controlSize(.regular)
                    Button("다시 시도") { syncRetryTrigger &+= 1 }
                        .buttonStyle(.bordered)
                case .failed, .signedOut, .unavailable:
                    Button("다시 시도") {
                        if syncPhase == .signedOut {
                            recoverSignedOut()
                        } else {
                            syncRetryTrigger &+= 1
                        }
                    }
                    .buttonStyle(.borderedProminent)
                case .otherAccount:
                    Button("세부 설정에서 계정 전환…") {
                        showAdvancedSettingsSheet = true
                    }
                    .buttonStyle(.bordered)
                default:
                    EmptyView()
                }
            }
        }
    }

    // MARK: - 3단계: 필요한 권한 준비

    private func assessment(of item: FirstRunPermissionItem) -> PermissionAssessment? {
        switch item {
        case .accessibility: return permissions.accessibilityAssessment
        case .screenRecording: return permissions.screenRecordingAssessment
        case .microphone: return permissions.microphoneAssessment
        case .notifications: return permissions.notificationAssessment
        case .contacts: return permissions.contactsAssessment
        case .loginItem: return permissions.loginItemAssessment
        case .filesAndFolders, .fullDisk, .automation: return nil
        }
    }

    /// 허용됨·확인 불가·이미 지나간 항목을 뺀 지금 차례.
    private var currentPermissionItem: FirstRunPermissionItem? {
        FirstRunPermissionItem.allCases.first { item in
            !passedPermissions.contains(item)
                && assessment(of: item) != .granted
                && assessment(of: item) != .unavailable
        }
    }

    private func passPermission(_ item: FirstRunPermissionItem) {
        if !passedPermissions.contains(item) { passedPermissions.append(item) }
        if step == .permissions {
            coordinator.savePermissionsProgress(passedPermissions.map(\.rawValue))
        }
    }

    private func actionLabel(for item: FirstRunPermissionItem) -> String {
        if item.settingsOnlyAnchor != nil { return "\(item.title) 설정 열기" }
        if item == .loginItem {
            return permissions.loginItemStatus == .requiresApproval || permissions.loginItemError != nil
                ? "로그인 항목 설정 열기" : "로그인 항목 켜기"
        }
        return assessment(of: item) == .notRequested ? "\(item.title) 허용" : "\(item.title) 설정 열기"
    }

    private func perform(_ item: FirstRunPermissionItem) {
        if let anchor = item.settingsOnlyAnchor {
            openedSettingsItem = item
            permissions.openPrivacySettings(anchor: anchor)
            return
        }
        let firstRequest = assessment(of: item) == .notRequested
        switch item {
        case .accessibility:
            firstRequest ? permissions.requestAccessibility() : permissions.openAccessibilitySettings()
        case .screenRecording:
            firstRequest ? permissions.requestScreenRecording() : permissions.openScreenRecordingSettings()
        case .microphone:
            firstRequest ? permissions.requestMicrophone() : permissions.openMicrophoneSettings()
        case .notifications:
            firstRequest ? permissions.requestNotifications() : permissions.openNotificationsSettings()
        case .contacts:
            firstRequest ? permissions.requestContacts() : permissions.openPrivacySettings(anchor: "Privacy_Contacts")
        case .loginItem:
            if permissions.loginItemStatus == .requiresApproval || permissions.loginItemError != nil {
                permissions.openLoginItemsSettings()
            } else {
                permissions.setLoginItemEnabled(true)
            }
        case .filesAndFolders, .fullDisk, .automation:
            break
        }
    }

    private var permissionGuide: String {
        guard let item = currentPermissionItem else {
            return "순서대로 확인했습니다. 미허용 항목은 아래에서 다시 요청할 수 있습니다."
        }
        switch item {
        case .filesAndFolders:
            return "다음: 파일 및 폴더 — 목록에 한툴이 있으면 필요한 폴더를 켜세요. 없으면 사용할 때 macOS가 묻습니다."
        case .fullDisk:
            return "다음: 전체 디스크 접근 — 필요하면 목록에서 한툴을 켜세요. 없으면 + 로 추가합니다."
        case .automation:
            return "다음: 자동화 — 한툴 아래 Mail·System Events를 켜세요. 없으면 처음 사용할 때 macOS가 묻습니다."
        case .loginItem:
            return "다음: 로그인 항목 — Mac 시작 시 한툴이 자동 실행되게 합니다."
        default:
            return "다음: \(item.title) — 허용을 누르거나 설정에서 한툴을 켜세요."
        }
    }

    private var permissionsStepView: some View {
        ScrollView {
            VStack(spacing: 0) {
                Text("필요한 권한 준비")
                    .font(.title2.bold())
                    .padding(.top, 18)
                    .padding(.bottom, 4)

                Text(permissionGuide)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 480)
                    .padding(.bottom, 12)

                VStack(spacing: 0) {
                    permissionFlatRow(
                        symbol: "accessibility",
                        title: "손쉬운 사용",
                        detail: "입력 도우미·호출 단축키",
                        assessment: permissions.accessibilityAssessment,
                        actionTitle: actionTitle(permissions.accessibilityAssessment),
                        action: {
                            if permissions.accessibilityAssessment == .notRequested {
                                permissions.requestAccessibility()
                            } else {
                                permissions.openAccessibilitySettings()
                            }
                        }
                    )
                    Divider().padding(.leading, 40)
                    permissionFlatRow(
                        symbol: "rectangle.dashed.badge.record",
                        title: "화면 기록",
                        detail: permissions.screenRecordingAssessment == .notAllowed
                            ? "설정에서 켠 뒤에도 미허용이면 앱을 다시 열어 보세요."
                            : "화면 번역·캡처",
                        assessment: permissions.screenRecordingAssessment,
                        actionTitle: actionTitle(permissions.screenRecordingAssessment),
                        action: {
                            if permissions.screenRecordingAssessment == .notRequested {
                                permissions.requestScreenRecording()
                            } else {
                                permissions.openScreenRecordingSettings()
                            }
                        }
                    )
                    Divider().padding(.leading, 40)
                    permissionFlatRow(
                        symbol: "mic",
                        title: "마이크",
                        detail: "받아쓰기",
                        assessment: permissions.microphoneAssessment,
                        actionTitle: actionTitle(permissions.microphoneAssessment),
                        action: {
                            if permissions.microphoneAssessment == .notRequested {
                                permissions.requestMicrophone()
                            } else {
                                permissions.openMicrophoneSettings()
                            }
                        }
                    )
                    Divider().padding(.leading, 40)
                    permissionFlatRow(
                        symbol: "bell",
                        title: "알림",
                        detail: "작업 완료 알림",
                        assessment: permissions.notificationAssessment,
                        actionTitle: actionTitle(permissions.notificationAssessment),
                        action: {
                            if permissions.notificationAssessment == .notRequested {
                                permissions.requestNotifications()
                            } else {
                                permissions.openNotificationsSettings()
                            }
                        }
                    )
                    Divider().padding(.leading, 40)
                    permissionFlatRow(
                        symbol: "person.crop.circle",
                        title: "연락처",
                        detail: "주소창 연락처 검색",
                        assessment: permissions.contactsAssessment,
                        actionTitle: actionTitle(permissions.contactsAssessment),
                        action: {
                            if permissions.contactsAssessment == .notRequested {
                                permissions.requestContacts()
                            } else {
                                permissions.openPrivacySettings(anchor: "Privacy_Contacts")
                            }
                        }
                    )
                    Divider().padding(.leading, 40)
                    permissionFlatRow(
                        symbol: "power",
                        title: "로그인 항목",
                        detail: permissions.loginItemError ?? "Mac 시작 시 자동 실행",
                        assessment: permissions.loginItemAssessment,
                        actionTitle: permissions.loginItemStatus == .enabled || !permissions.isInstalledInApplications
                            ? nil
                            : (permissions.loginItemStatus == .requiresApproval ? "설정 열기" : "켜기"),
                        action: {
                            if permissions.loginItemStatus == .requiresApproval {
                                permissions.openLoginItemsSettings()
                            } else {
                                permissions.setLoginItemEnabled(true)
                            }
                        }
                    )
                    Divider().padding(.leading, 40)
                    extraPermissionFlatRow(
                        title: "파일 및 폴더",
                        open: { permissions.openPrivacySettings(anchor: "Privacy_FilesAndFolders") }
                    )
                    Divider().padding(.leading, 40)
                    extraPermissionFlatRow(
                        title: "전체 디스크 접근",
                        open: { permissions.openPrivacySettings(anchor: "Privacy_AllFiles") }
                    )
                    Divider().padding(.leading, 40)
                    extraPermissionFlatRow(
                        title: "자동화 (Mail · System Events)",
                        open: { permissions.openPrivacySettings(anchor: "Privacy_Automation") }
                    )
                }
                .modifier(SetupCardStyle())

                dictationSetupRow
                    .padding(.top, 12)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 32)
            .frame(maxWidth: .infinity)
        }
    }

    private func actionTitle(_ assessment: PermissionAssessment) -> String? {
        switch assessment {
        case .granted: return nil
        case .notRequested: return "허용"
        default: return "설정 열기"
        }
    }

    /// 신규 설치에서 받아쓰기가 아직 준비되지 않았을 때만 보이는 선택 항목.
    @ViewBuilder
    private var dictationSetupRow: some View {
        if coordinator.isNewInstall {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let dictation = HandyDictationController.shared
                if !dictation.menuIsOn {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform")
                            .foregroundStyle(.secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("받아쓰기 (선택)")
                                .font(.body.weight(.medium))
                            Text(dictationSetupDetail(dictation))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button(dictationSetupButtonTitle(dictation)) {
                            if dictation.canChangeModel {
                                dictation.applyPreferredModelIfUnset(.turboQ8)
                            }
                            dictation.toggleEnabled()
                            hostExport.refreshHostCommands()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .modifier(SetupCardStyle())
                }
            }
        }
    }

    private func dictationSetupDetail(_ dictation: HandyDictationController) -> String {
        if case .downloading(let percent) = dictation.state { return "음성 모델 받는 중 \(percent)%" }
        if !dictation.canChangeModel { return "준비 중" }
        return "켜면 필요한 음성 모델을 받습니다."
    }

    private func dictationSetupButtonTitle(_ dictation: HandyDictationController) -> String {
        if !dictation.canChangeModel { return "취소" }
        return dictation.state == .needsModel ? "모델 받기" : "켜기"
    }

    // MARK: - 비서용 AI 로그인 (사용 가능한 AI가 없을 때만)

    private var assistantStepView: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 42, weight: .light))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("비서를 사용하려면 AI 서비스 한 곳 이상에 로그인하세요.")
                    .font(.title3.bold())
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if assistantState == .checking {
                    ProgressView("로그인 확인 중")
                        .controlSize(.small)
                }
                FirstRunAssistantLoginView(appModel: hostExport.appModel)
                    .frame(maxWidth: 360)
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }

    private func permissionFlatRow(
        symbol: String,
        title: String,
        detail: String,
        assessment: PermissionAssessment,
        actionTitle: String?,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .center)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            HStack(spacing: 4) {
                Image(systemName: assessment.systemImage)
                    .font(.caption)
                Text(assessment.label)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(assessment.tintColor)
            .fixedSize(horizontal: true, vertical: false)

            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    private func extraPermissionFlatRow(
        title: String,
        open: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "questionmark.circle")
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.medium))
            Spacer(minLength: 8)
            Text("직접 확인")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("설정 열기", action: open)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    // MARK: - 마지막 단계: 준비 결과 (상태 요약만)

    private var readyStepView: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let unready = unreadyPermissionsList

            ScrollView {
                VStack(spacing: 0) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.secondary)
                        .padding(.top, 28)
                        .padding(.bottom, 12)
                        .accessibilityHidden(true)

                    Text("한툴을 시작할 수 있습니다")
                        .font(.title2.bold())
                        .padding(.bottom, 20)

                    Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 12) {
                        summaryRow("한툴", shortcutStatus(doubleTapShortcut.browserModifier))
                        summaryRow("비서", assistantState == .ready
                                   ? shortcutStatus(doubleTapShortcut.assistantModifier)
                                   : (assistantState == .checking ? "확인 중" : "로그인 필요"))
                        summaryRow("받아쓰기", dictationStatus)
                    }
                    .font(.title3)

                    if !unready.isEmpty {
                        Text("아직 허용하지 않은 권한: \(unready.joined(separator: " · "))")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 480)
                            .padding(.top, 20)
                    }
                }
                .padding(.bottom, 20)
                .padding(.horizontal, 32)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func summaryRow(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).fontWeight(.semibold)
            Text(value).foregroundStyle(.secondary)
        }
    }

    private func shortcutStatus(_ modifier: BrowserDoubleTapModifier) -> String {
        if modifier == .off { return "꺼짐" }
        if !permissions.accessibilityGranted { return "권한 필요" }
        return modifier == .shift ? "⇧ Shift 두 번" : "⌘ Command 두 번"
    }

    private var dictationStatus: String {
        let dictation = HandyDictationController.shared
        switch dictation.state {
        case .off: return "꺼짐"
        case .downloading(let percent): return "모델 받는 중 \(percent)%"
        case .needsModel: return "모델 필요"
        case .idle, .recording, .transcribing:
            if !permissions.accessibilityGranted || permissions.microphoneStatus != .authorized { return "권한 필요" }
            return "🌐 Fn 두 번"
        }
    }

    private var unreadyPermissionsList: [String] {
        var items: [String] = []
        if !permissions.accessibilityGranted { items.append("손쉬운 사용") }
        if !permissions.screenRecordingGranted { items.append("화면 기록") }
        if permissions.microphoneStatus != .authorized { items.append("마이크") }
        if permissions.notificationStatus != nil && permissions.notificationAssessment != .granted { items.append("알림") }
        if permissions.contactsAssessment != .granted { items.append("연락처") }
        if permissions.loginItemStatus != .enabled { items.append("로그인 항목") }
        return items
    }

    // MARK: - 하단 고정 막대

    private var footerBar: some View {
        HStack(spacing: 12) {
            if step == .welcome {
                Button("나중에") {
                    coordinator.deferSetup()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
            } else {
                Button("이전") {
                    goBack()
                }
                .buttonStyle(.bordered)
            }

            Spacer(minLength: 8)

            switch step {
            case .welcome:
                EmptyView()
            case .playgroundConnect:
                Button("계속") {
                    moveTo(.permissions)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canContinueFromPlayground)
                .keyboardShortcut(.defaultAction)
            case .permissions:
                if let item = currentPermissionItem {
                    Button("\(item.title) 건너뛰기") {
                        openedSettingsItem = nil
                        passPermission(item)
                    }
                    .buttonStyle(.bordered)

                    Button(actionLabel(for: item)) {
                        perform(item)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("계속") {
                        moveAfterPermissions()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            case .assistant:
                Button("나중에") {
                    moveTo(.ready)
                }
                .buttonStyle(.bordered)
            case .ready:
                Button("한툴 시작") {
                    coordinator.startHanTool()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func moveAfterPermissions() {
        readyCameFromAssistant = assistantState != .ready
        moveTo(assistantState == .ready ? .ready : .assistant)
    }

    private func goBack() {
        switch step {
        case .welcome:
            break
        case .playgroundConnect:
            // 끝내지 않은 로그인은 창까지 닫아 늦은 성공을 막는다.
            if awaitingWebAuthReturn && !playground.isConnected {
                awaitingWebAuthReturn = false
                FirstRunPlaygroundLoginWindow.close()
            }
            pendingCanonicalLoginAfterCheck = false
            loginAttemptFailedNotice = nil
            moveTo(.welcome)
        case .permissions:
            openedSettingsItem = nil
            if passedPermissions.popLast() == nil {
                moveTo(coordinator.selectedMode == .playground ? .playgroundConnect : .welcome)
            } else {
                coordinator.savePermissionsProgress(passedPermissions.map(\.rawValue))
            }
        case .assistant:
            moveTo(.permissions)
        case .ready:
            moveTo(readyCameFromAssistant && assistantState != .ready ? .assistant : .permissions)
        }
    }
}

private struct SetupCardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .frame(maxWidth: 480)
    }
}

// MARK: - 평평한 선택 행 (Apple 설정 도우미 스타일)

private struct SetupChoiceRow: View {
    let systemImage: String
    let title: String
    let subtitle: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isHovered ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.10) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - 별도 세부 설정 시트 (앱 설정에서 직접 열기 · 계정 충돌 복구)

struct FirstRunAdvancedSettingsSheet: View {
    @ObservedObject var coordinator: FirstRunSetupCoordinator

    @ObservedObject private var playground = HanstreePlaygroundStore.shared
    @ObservedObject private var ccmb = CCMBIntegration.shared
    @ObservedObject private var inputSettings = InputMateCoordinator.shared.settings
    @ObservedObject private var edgePrefs = TrackpadEdgePreferences.shared
    @ObservedObject private var btn = BTNIntegration.shared
    @ObservedObject private var hostExport = HTDHostExport.shared
    @ObservedObject private var doubleTapShortcut = BrowserDoubleTapShortcut.shared
    @ObservedObject private var captureShortcuts = HanCaptureShortcuts.shared

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("세부 설정")
                    .font(.headline)
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // 1. 추천 설정
                    advancedSection("추천 설정") {
                        HStack(spacing: 12) {
                            Text("입력 도우미·트랙패드·앱별 언어·네트워크 속도·Mac 관리 자동 검사·받아쓰기 Turbo Q8 기본값을 적용합니다.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button("추천 설정 적용") {
                                coordinator.applyRecommendedPresetByUser()
                            }
                            .buttonStyle(.bordered)
                        }
                        if let notice = coordinator.lastPresetAppliedNotice {
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(.green)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    // 2. 단축키
                    advancedSection("호출 단축키") {
                        HStack {
                            Text("한툴 열기")
                            Spacer()
                            Picker("한툴 열기", selection: $doubleTapShortcut.browserModifier) {
                                ForEach(BrowserDoubleTapModifier.allCases) { modifier in
                                    Text(modifier.displayName).tag(modifier)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                        }
                        HStack {
                            Text("비서 열기")
                            Spacer()
                            Picker("비서 열기", selection: $doubleTapShortcut.assistantModifier) {
                                ForEach(BrowserDoubleTapModifier.allCases) { modifier in
                                    Text(modifier.displayName).tag(modifier)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                        }
                        Text("화면 번역: \(GlobalHotKey.displayString) · 메일 번역: \(GlobalHotKey.mailDisplayString) · 캡처 단축키: ⇧⌘3 / ⇧⌘4 / ⇧⌘5")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    // 3. 받아쓰기 모델 및 언어
                    advancedSection("오프라인 받아쓰기") {
                        let dictation = HandyDictationController.shared
                        dictationSwitchRow
                        HStack {
                            Text("인식 모델")
                            Spacer()
                            Picker("인식 모델", selection: Binding<HandyDictationModel>(
                                get: { dictation.selectedModel },
                                set: { model in
                                    dictation.selectModel(model)
                                    hostExport.refreshHostCommands()
                                }
                            )) {
                                ForEach(HandyDictationModel.allCases, id: \.self) { model in
                                    Text("\(model.shortName) · \(model.sizeLabel)\(dictation.isModelInstalled(model) ? " · 설치됨" : "")")
                                        .tag(model)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260)
                            .disabled(!dictation.canChangeModel)
                        }
                        HStack {
                            Text("인식 언어")
                            Spacer()
                            Picker("인식 언어", selection: Binding<HandyDictationLanguage>(
                                get: { dictation.selectedLanguage },
                                set: { language in
                                    dictation.selectLanguage(language)
                                    hostExport.refreshHostCommands()
                                }
                            )) {
                                ForEach(HandyDictationLanguage.allCases, id: \.self) { language in
                                    Text(language.koreanName).tag(language)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 260)
                        }
                    }

                    // 4. 입력 도우미 & Mac 관리
                    advancedSection("입력 도우미 · Mac 관리") {
                        Toggle("입력 도우미 사용", isOn: $inputSettings.preferences.isEnabled)
                            .disabled(InputMateCoordinator.shared.migrationFailed)
                        Toggle("한글 오타 자동 교정", isOn: $inputSettings.preferences.correctKoreanTypos)
                            .disabled(!inputSettings.preferences.isEnabled)
                        Toggle("입력 중 트랙패드 잠금", isOn: $inputSettings.preferences.trackpadProtectionEnabled)
                            .disabled(!inputSettings.preferences.isEnabled)
                        Toggle("네 손가락 트랙패드 제스처", isOn: $inputSettings.preferences.fourFingerSwipeEnabled)
                            .disabled(!inputSettings.preferences.isEnabled)
                        Toggle("트랙패드 가장자리 조작", isOn: $edgePrefs.value.enabled)

                        Divider().padding(.vertical, 4)

                        Toggle("Mac 관리 사용", isOn: Binding(
                            get: { btn.isManagementEnabled },
                            set: { btn.isManagementEnabled = $0 }
                        ))
                        .disabled(btn.hasMigrationError)

                        Toggle("파일 자동 검사 (읽기 전용 스캔)", isOn: Binding(
                            get: { btn.model.fileCare.isAutoScanEnabled },
                            set: { btn.model.fileCare.isAutoScanEnabled = $0 }
                        ))
                        .disabled(!btn.isManagementEnabled || btn.hasMigrationError)

                        Toggle("Mac 관리 정리 기능 허용 (별도 동의)", isOn: Binding(
                            get: { btn.isCleanupEnabled },
                            set: { btn.isCleanupEnabled = $0 }
                        ))
                        .disabled(!btn.isManagementEnabled || btn.hasMigrationError)

                        Toggle("파일 안전 자동 정리 (휴지통 이동 수반 · 별도 동의)", isOn: Binding(
                            get: { btn.model.fileCare.isAutoSafeCleanupEnabled },
                            set: { btn.model.fileCare.isAutoSafeCleanupEnabled = $0 }
                        ))
                        .disabled(!btn.isManagementEnabled || !btn.isCleanupEnabled || btn.hasMigrationError)
                    }

                    // 5. 놀이터 · 서버 주소 고급 입력 · 동기화 · 서버 현황
                    advancedSection("놀이터 · 동기화 · 서버 현황") {
                        PlaygroundLoginSettingsCard(showExternalShortcuts: false)

                        if playground.isConnected {
                            ProfileSyncAppSettingsContent(appModel: hostExport.appModel)

                            Divider().padding(.vertical, 4)

                            Toggle("놀이터 서버 현황 사용", isOn: Binding(
                                get: { ccmb.isEnabled },
                                set: { ccmb.setEnabled($0) }
                            ))
                            if ccmb.isEnabled {
                                Toggle("메뉴 막대에 서버 요약 표시", isOn: Binding(
                                    get: { ccmb.showMenuBar },
                                    set: { ccmb.setShowMenuBar($0) }
                                ))
                            }
                        }
                    }

                    // 6. 추가 AI 서비스
                    advancedSection("추가 AI 서비스") {
                        LoginCenterView(appModel: hostExport.appModel)
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 560, minHeight: 500)
    }

    /// 실제 상태를 그대로 보여 주는 받아쓰기 스위치.
    private var dictationSwitchRow: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let dictation = HandyDictationController.shared
            let state = dictation.state
            let isOn = dictation.menuIsOn
            let isDownloading: Bool = { if case .downloading = state { return true }; return false }()
            let isPreparing = state == .off && !dictation.canChangeModel
            let microphone = AVCaptureDevice.authorizationStatus(for: .audio)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("받아쓰기")
                            .font(.body.weight(.medium))
                        if isOn && state == .idle && microphone == .authorized && AXIsProcessTrusted() {
                            Text("🌐 키를 두 번 눌러 시작")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Text(isOn ? "켜짐" : "꺼짐")
                        .foregroundStyle(.secondary)
                    Toggle("받아쓰기", isOn: Binding(
                        get: { dictation.menuIsOn },
                        set: { next in
                            guard next != dictation.menuIsOn else { return }
                            if next && dictation.canChangeModel {
                                dictation.applyPreferredModelIfUnset(.turboQ8)
                            }
                            dictation.toggleEnabled()
                            hostExport.refreshHostCommands()
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .disabled(isDownloading || isPreparing)
                }

                if case .downloading(let percent) = state {
                    HStack {
                        ProgressView(value: Double(percent), total: 100)
                        Text("\(percent)%").font(.caption.monospacedDigit())
                        Button("취소") {
                            dictation.toggleEnabled()
                            hostExport.refreshHostCommands()
                        }
                        .controlSize(.small)
                    }
                } else if isPreparing {
                    dictationIssueRow("준비 중", button: "취소") {
                        dictation.toggleEnabled()
                        hostExport.refreshHostCommands()
                    }
                } else if state == .needsModel {
                    dictationIssueRow("음성 모델이 없습니다.", button: "모델 받기") {
                        dictation.toggleEnabled()
                        hostExport.refreshHostCommands()
                    }
                } else if microphone == .denied || microphone == .restricted {
                    dictationIssueRow("마이크 권한이 필요합니다.", button: "설정 열기") {
                        openPrivacy("Privacy_Microphone")
                    }
                } else if isOn && !AXIsProcessTrusted() {
                    dictationIssueRow("손쉬운 사용 권한이 필요합니다.", button: "설정 열기") {
                        openPrivacy("Privacy_Accessibility")
                    }
                } else if let notice = dictation.lastNotice, notice.isError {
                    Text(notice.message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func dictationIssueRow(_ message: String, button: String, action: @escaping () -> Void) -> some View {
        HStack {
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
            Spacer(minLength: 8)
            Button(button, action: action)
                .controlSize(.small)
        }
    }

    private func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func advancedSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
        }
    }
}
