import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import CryptoKit
import OSLog

/// 시스템 전체 오프라인 받아쓰기 컨트롤러.
/// - 기본 켜짐(사용자가 끈 설정은 보존). 기본 모델은 앱에 포함된 TinyASR 한국어이며 녹음 중 중간 결과를 상태 패널에 보여 준다.
///   켜져 있으면 단독 🌐/Fn 키를 두 번 탭(누름·뗌 ×2)해 녹음을 시작하고, 녹음 중 한 번 탭하면 바로 끝내고 받아쓴다. 녹음·변환 중 Esc 는 취소한다.
/// - 인식은 앱 번들의 Contents/Helpers/whisper-cli(Whisper: small / turbo-q5 / turbo-q8) 또는 tinyasr-cli(TinyASR 한국어: tiny-ko)와,
///   사용자가 고른 모델 하나만 사용한다. 온라인 인식 없음.
/// - Whisper 모델은 사용자가 고를 때만 확인 후 내려받고(크기·SHA-256 검증), 이후에는 네트워크 없이 동작한다. 설치·이어받기 파일의 총합은 1,000,000,000바이트를 넘지 않으므로 Whisper 모델은 한 번에 하나만 저장하고, 작은 TinyASR 모델은 함께 둔다.
/// - 입력된 글자는 읽지 않는다. 키 이벤트는 제스처 무효화 용도로만 쓰고 characters 는 접근하지 않는다.
/// - 모든 비동기 결과(권한 콜백·내려받기·변환·정리)는 고유 토큰(세대)에 묶여, 끄기/중지로 무효화된 뒤에는 아무 영향도 주지 못한다.
@MainActor
final class HandyDictationController: NSObject {
    static let shared = HandyDictationController()

    // MARK: - 상수

    private typealias Storage = HandyDictationModelStorage

    private let enabledKey = "HandyDictationEnabled"
    private let modelKey = "HandyDictationModel"
    private let languageKey = "HandyDictationLanguage"
    private let pendingModelKey = "HandyDictationPendingModel" // 전환 중 이전 모델을 지운 뒤 아직 끝나지 않은 목표
    private let tinyDefaultKey = "HandyDictationTinyDefaultApplied" // TinyASR 기본 전환은 한 번만
    private let fnKeyCode: UInt16 = 63
    private let escKeyCode: UInt16 = 53
    private let maxTapDuration: TimeInterval = 0.45
    private let maxTapInterval: TimeInterval = 0.45
    private let maxRecordingSeconds: TimeInterval = 300
    private let minRecordingSeconds: TimeInterval = 0.6
    private let transcribeTimeout: TimeInterval = 180

    private static let globeHelp = """
        한툴 받아쓰기는 🌐(Fn) 키를 두 번 탭해 시작하고, 녹음 중 한 번 탭하면 끝내고 받아씁니다. 녹음·변환 중 Esc를 누르면 입력 없이 취소합니다. macOS가 같은 키에 동작을 걸어 두었다면 겹칠 수 있습니다.

        • 시스템 설정 › 키보드 › '🌐 키를 눌러서'(이모지/입력 소스 전환/받아쓰기)를 '아무것도 안 함'으로 두면 가장 깔끔합니다.
        • 시스템 설정 › 키보드 › 받아쓰기 단축키가 '🌐 두 번 누르기'(또는 Fn 두 번)라면 다른 단축키로 바꾸거나 끄세요.

        한툴은 이 시스템 설정을 바꾸지 않습니다.
        """

    // MARK: - 상태

    enum State: Equatable {
        case off
        case idle
        case downloading(percent: Int)
        case needsModel // 켜 둔 상태인데 선택한 모델 파일이 없다(복구 필요)
        case recording
        case transcribing
    }

    var onMenuStateChanged: (() -> Void)?
    private(set) var state: State = .off {
        didSet {
            updateGlobeArm()
            guard state != oldValue else { return }
            updateHUD()
            onMenuStateChanged?()
        }
    }
    /// 저장값이 없으면(한 번도 끄거나 켜지 않음) 켜진 것으로 본다.
    var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    private(set) var lastTranscript: String? {
        didSet {
            if (oldValue == nil) != (lastTranscript == nil) { onMenuStateChanged?() }
        }
    }

    private var started = false
    private var monitors: [Any] = []

    private enum Phase {
        case idle
        case pressed(TimeInterval, taps: Int)
        case released(TimeInterval, taps: Int)
    }
    private var phase: Phase = .idle
    private var lastEventTimestamp: TimeInterval = -1

    // 세대 토큰: 0 은 "활성 없음". 새 작업마다 고유 값을 받고, 끄기/중지/취소 시 0 으로 무효화한다.
    private var tokenCounter: UInt64 = 0
    private var setupToken: UInt64 = 0 // 켜기 절차(권한 콜백·모델 내려받기)

    private struct Session {
        let token: UInt64
        let dir: URL
        let wav: URL
        var target: DictationTarget
        var job: WhisperJob?
        var preview: TinyASRLivePreview?
    }
    private var previewText = ""
    private var accessibilityWatch: Timer?
    private var session: Session?

    private var recorder: AVAudioRecorder?
    private var recordingStart: Date?
    private var recordingTimer: Timer?

    /// 모델 내려받기를 요청한 이유. enable 은 켜기 절차(setupToken)에 묶인다.
    private enum Purpose {
        case enable(setup: UInt64)
        case select
        case recover
    }
    private struct ActiveDownload {
        let id: UInt64
        let model: HandyDictationModel
        let previous: HandyDictationModel
        let purpose: Purpose
        let downloader: ModelDownloader
        var cancelled = false
    }
    /// 완료 콜백이 올 때까지 유지한다(취소해도 마찬가지). 그동안 새 모델 작업은 거절해 .part 경합을 막는다.
    private var activeDownload: ActiveDownload? { didSet { onMenuStateChanged?() } }
    /// 확인·삭제·내려받기를 포함한 모델 작업 하나의 토큰(0 = 없음)
    private var modelRequestToken: UInt64 = 0 { didSet { if (oldValue == 0) != (modelRequestToken == 0) { onMenuStateChanged?() } } }
    private var deletingOldModel = false
    private var hud: DictationHUD?
    private var hudHideWork: DispatchWorkItem?
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.local.screentranslator", category: "HandyDictation")

    private func newToken() -> UInt64 {
        tokenCounter &+= 1
        if tokenCounter == 0 { tokenCounter = 1 }
        return tokenCounter
    }

    private func setEnabled(_ on: Bool) { UserDefaults.standard.set(on, forKey: enabledKey) }

    // MARK: - 모델·언어 선택 (저장값)

    private var savedModel: HandyDictationModel? {
        UserDefaults.standard.string(forKey: modelKey).flatMap(HandyDictationModel.init(rawValue:))
    }
    /// 저장된 선택. 저장값이 없으면 앱에 포함된 TinyASR 한국어.
    var selectedModel: HandyDictationModel { savedModel ?? .tinyKo }
    private var pendingModel: HandyDictationModel? {
        UserDefaults.standard.string(forKey: pendingModelKey).flatMap(HandyDictationModel.init(rawValue:))
    }
    private lazy var defaultLanguage: HandyDictationLanguage = HandyDictationLanguage.systemDefault()
    var selectedLanguage: HandyDictationLanguage {
        UserDefaults.standard.string(forKey: languageKey).flatMap(HandyDictationLanguage.init(rawValue:)) ?? defaultLanguage
    }

    private func setSelected(_ model: HandyDictationModel) {
        UserDefaults.standard.set(model.rawValue, forKey: modelKey)
        UserDefaults.standard.removeObject(forKey: pendingModelKey)
        onMenuStateChanged?()
    }

    /// 신규 설치와 이전 설치 모두 한 번만 TinyASR 한국어로 맞춘다. 이후의 선택은 그대로 둔다.
    /// 모델 파일을 내려받거나 옮기거나 지우지 않으며, 켜짐/꺼짐과 언어 설정은 바꾸지 않는다.
    func applyTinyDefaultOnce() {
        guard !UserDefaults.standard.bool(forKey: tinyDefaultKey), Storage.bundledTinyModel != nil else { return }
        setSelected(.tinyKo)
        UserDefaults.standard.set(true, forKey: tinyDefaultKey)
    }

    var canChangeModel: Bool {
        switch state {
        case .off, .idle, .needsModel: break
        default: return false
        }
        return session == nil && setupToken == 0 && modelRequestToken == 0 && activeDownload == nil
    }

    func isModelInstalled(_ model: HandyDictationModel) -> Bool { Storage.looksInstalled(model) }

    /// 지금 내려받는 중인 모델(없으면 nil). 오른쪽 본문의 진행 표시에 쓴다.
    var downloadingModel: HandyDictationModel? { activeDownload?.model }

    /// 마지막 알림(HUD와 같은 문구)과 오류 여부. 오른쪽 본문이 진행·오류를 보여 주는 데 쓴다.
    private(set) var lastNotice: (message: String, isError: Bool, date: Date)?

    func selectLanguage(_ language: HandyDictationLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: languageKey)
        onMenuStateChanged?()
        flash("받아쓰기 언어: \(language.koreanName)", isError: false)
    }

    // MARK: - 수명 주기

    func start() {
        guard !started else { return }
        started = true
        Storage.removeStalePartials() // 이 프로세스에 진행 중인 내려받기가 없으므로 앱 이름 규칙의 .part 만 정리
        applyTinyDefaultOnce()
        guard isEnabled else { state = .off; return }

        // 권한이 아직 없어도 켜짐 설정은 유지하고 정식 안내만 한다. 시스템 설정은 바꾸지 않는다.
        guard helperURL(for: selectedModel) != nil else {
            state = .off
            flash("받아쓰기 도우미를 찾지 못했습니다. 앱을 다시 설치해 주세요.", isError: true)
            return
        }
        guard modelIsReady(selectedModel) else {
            // 켜 둔 의도는 유지한 채 복구 경로를 안내한다(모델 전환이 중단된 경우 포함).
            state = .needsModel
            if let p = pendingModel {
                flash("모델 전환(\(p.shortName))이 끝나지 않았습니다. 메뉴의 '받아쓰기 모델 복구'로 이어서 진행해 주세요.", isError: true)
            } else {
                flash("받아쓰기 모델(\(selectedModel.shortName))이 없습니다. 메뉴의 '받아쓰기 모델 복구'를 눌러 주세요.", isError: true)
            }
            return
        }
        installMonitors()
        state = .idle
        if !Self.accessibilityReady() {
            flash("받아쓰기를 쓰려면 시스템 설정 › 개인정보 보호 및 보안 › 손쉬운 사용에서 한툴을 허용해 주세요.", isError: true)
            watchAccessibility()
        } else if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            flash("🌐(Fn)를 두 번 누르면 마이크 권한을 요청합니다.", isError: false)
        } else if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            flash("받아쓰기 켜짐 — 마이크 권한이 꺼져 있습니다. 시스템 설정 › 마이크를 확인해 주세요.", isError: true)
        } else if Self.globeMayConflict {
            flash("받아쓰기 켜짐 — 🌐 키가 다른 동작과 겹칠 수 있습니다(시스템 설정 › 키보드).", isError: true)
        } else {
            flash("받아쓰기 켜짐 — 🌐(Fn)를 두 번 눌러 시작하세요.", isError: false)
        }
    }

    /// 손쉬운 사용이 나중에 허용되면 앱을 다시 켜지 않아도 키 감시를 새로 등록한다.
    private func watchAccessibility() {
        accessibilityWatch?.invalidate()
        accessibilityWatch = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.accessibilityWatch != nil, AXIsProcessTrusted() else { return }
                self.accessibilityWatch?.invalidate(); self.accessibilityWatch = nil
                guard self.isEnabled, self.state == .idle else { return }
                self.removeMonitors()
                self.installMonitors()
                HotKeyPriorityTap.shared.ensureInstalled()
            }
        }
    }

    /// 🌐 두 번째(녹음 중에는 한 번째) 단독 탭을 한툴이 실제로 처리할 때만 시스템의 🌐 동작을 막는다.
    private func updateGlobeArm() {
        var taps: Int?
        if isEnabled, !monitors.isEmpty {
            if state == .recording {
                taps = 1
            } else if state == .idle, AXIsProcessTrusted(), AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                taps = 2
            }
        }
        if taps != nil { HotKeyPriorityTap.shared.ensureInstalled() }
        HotKeyPriorityTap.shared.filter.setGlobeArm(taps)
    }

    func stop() {
        setupToken = 0
        modelRequestToken = 0
        activeDownload?.downloader.cancel(); activeDownload = nil
        cancelSession()
        removeMonitors()
        accessibilityWatch?.invalidate(); accessibilityWatch = nil
        hud?.orderOut(nil)
        started = false
        state = .off
    }

    /// 메뉴에서 호출. 켜기는 권한·모델 준비를 포함하고, 끄기는 즉시 모든 감시와 진행 중 작업을 무효화한다.
    func toggleEnabled() {
        if activeDownload != nil { cancelDownload(); return }
        if deletingOldModel {
            flash("이전 모델을 정리하는 중입니다. 잠시 후 다시 눌러 주세요.", isError: true); return
        }
        if setupToken != 0 || modelRequestToken != 0 {
            let wasEnabling = setupToken != 0
            cancelSetup()
            flash(wasEnabling ? "받아쓰기 켜기를 취소했습니다." : "모델 작업을 취소했습니다.", isError: false)
            return
        }
        if state == .needsModel { recoverModel(); return }
        if isEnabled {
            setEnabled(false)
            cancelSession()
            removeMonitors()
            state = .off
            flash("받아쓰기를 껐습니다.", isError: false)
        } else {
            enableWithSetup()
        }
    }

    /// 내려받기 이전 단계(권한 대기·검증·확인)를 취소한다. 켜기 절차였다면 꺼진 상태로 돌아간다.
    private func cancelSetup() {
        let wasEnabling = setupToken != 0
        setupToken = 0
        modelRequestToken = 0
        if wasEnabling { setEnabled(false); state = .off }
    }

    /// 진행 중인 내려받기를 취소한다. .part 는 완료 콜백에서 정리되고, 그 전에는 새 모델 작업이 거절된다.
    private func cancelDownload() {
        guard var a = activeDownload else { return }
        if a.cancelled { flash("취소 중입니다. 잠시만 기다려 주세요.", isError: false); return }
        // 취소가 확정된 경우에만 표시한다. 이미 게시가 끝났다면 대기 중인 완료 처리가 그대로 진행된다.
        guard a.downloader.cancelIfPossible() else {
            flash("내려받기가 거의 끝나 취소할 수 없습니다. 곧 완료됩니다.", isError: false)
            return
        }
        a.cancelled = true
        activeDownload = a
        if case .enable = a.purpose {
            setupToken = 0
            setEnabled(false)
            state = .off
            flash("모델 내려받기를 취소했습니다.", isError: false)
        } else {
            state = isEnabled ? .needsModel : .off
            if Storage.looksInstalled(selectedModel) {
                flash("모델 내려받기를 취소했습니다.", isError: false)
            } else {
                flash("내려받기를 취소했습니다. 이전 모델 파일이 없어 오프라인 받아쓰기를 쓸 수 없습니다. 메뉴에서 모델을 다시 골라 받아 주세요.", isError: true)
            }
        }
    }

    /// 메뉴 항목 제목
    var menuTitle: String {
        switch state {
        case .off, .idle: return "받아쓰기"
        case .downloading(let p): return "받아쓰기 모델 받는 중 \(p)% (클릭: 취소)"
        case .needsModel: return "받아쓰기 모델 복구 필요"
        case .recording: return "받아쓰기 녹음 중 (🌐 끝내기, Esc 취소)"
        case .transcribing: return "받아쓰기 변환 중 (Esc 취소)"
        }
    }

    var menuIsOn: Bool { isEnabled && state != .needsModel }

    func copyLastTranscript() {
        guard let text = lastTranscript, !text.isEmpty else {
            flash("복사할 받아쓰기 내용이 없습니다.", isError: true); return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flash("마지막 받아쓰기를 복사했습니다.", isError: false)
    }

    // MARK: - 권한 판정

    /// 실제로 손쉬운 사용 API 가 동작하는지 확인한다(신뢰 목록에 있어도 API 가 꺼져 있으면 false).
    private static func accessibilityReady() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var value: CFTypeRef?
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.25)
        let err = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &value)
        return err != .apiDisabled && err != .notImplemented
    }

    /// 🌐 키에 시스템 동작이 걸려 있을 가능성(AppleFnUsageType: 0 = 아무것도 안 함). 설정은 읽기만 한다.
    private static var globeMayConflict: Bool {
        let v = CFPreferencesCopyAppValue("AppleFnUsageType" as CFString, "com.apple.HIToolbox" as CFString)
        if let n = v as? Int { return n != 0 }
        return true // 값이 없으면 macOS 기본(이모지/입력 소스 전환)이 적용된다.
    }

    private func showGlobeHelp() {
        let a = NSAlert()
        a.messageText = "🌐 키 충돌 안내"
        a.informativeText = Self.globeHelp
        a.addButton(withTitle: "키보드 설정 열기")
        a.addButton(withTitle: "확인")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 켜기 절차 (명시적 사용자 동작에서만 권한·다운로드 요청)

    private func enableWithSetup() {
        guard helperURL(for: selectedModel) != nil else {
            alert("받아쓰기 도우미를 찾을 수 없습니다", "앱 안에 \(selectedModel.helperName) 도우미가 없습니다. 앱을 다시 설치해 주세요.")
            return
        }
        let token = newToken()
        setupToken = token
        // 1) 마이크 권한(표준 시스템 대화상자)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            continueEnable(token)
        case .notDetermined:
            flash("마이크 권한 요청에 응답해 주세요.", isError: false)
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    guard let self, self.setupToken == token else { return } // 취소·끄기로 무효화된 콜백은 무시
                    if granted { self.continueEnable(token) } else { self.setupToken = 0; self.showMicDenied() }
                }
            }
        default:
            setupToken = 0
            showMicDenied()
        }
    }

    private func showMicDenied() {
        let a = NSAlert()
        a.messageText = "마이크 권한이 필요합니다"
        a.informativeText = "시스템 설정 › 개인정보 보호 및 보안 › 마이크에서 한툴을 허용한 뒤 다시 켜 주세요."
        a.addButton(withTitle: "시스템 설정 열기")
        a.addButton(withTitle: "닫기")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    private func continueEnable(_ token: UInt64) {
        guard setupToken == token else { return }
        // 2) 손쉬운 사용 권한: 실제로 허용되기 전에는 켜지 않는다.
        guard Self.accessibilityReady() else {
            let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            setupToken = 0
            setEnabled(false)
            state = .off
            let a = NSAlert()
            a.messageText = "손쉬운 사용 권한이 필요합니다"
            a.informativeText = "다른 앱의 입력 칸에 받아쓴 글을 넣으려면 손쉬운 사용 권한이 필요합니다. 시스템 설정 › 개인정보 보호 및 보안 › 손쉬운 사용에서 한툴을 허용한 뒤, 메뉴에서 받아쓰기를 다시 켜 주세요. 허용되기 전까지 받아쓰기는 켜지지 않습니다."
            a.addButton(withTitle: "시스템 설정 열기")
            a.addButton(withTitle: "닫기")
            NSApp.activate(ignoringOtherApps: true)
            if a.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        // 3) 모델 확인/내려받기
        let model = selectedModel
        if modelIsReady(model) {
            finishEnable(token)
            return
        }
        requestModelInstall(model, purpose: .enable(setup: token))
    }

    private func finishEnable(_ token: UInt64) {
        guard setupToken == token else { return }
        setupToken = 0
        setEnabled(true)
        installMonitors()
        state = .idle
        flash("받아쓰기를 켰습니다. 🌐(Fn)를 두 번 눌러 시작하세요.", isError: false)
        if Self.globeMayConflict {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isEnabled else { return }
                self.showGlobeHelp()
            }
        }
    }

    // MARK: - 모델 저장소·검증

    private func helperURL(for model: HandyDictationModel) -> URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(model.helperName)")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// 선택한 모델 파일이 있고 크기·검증 표식/SHA-256이 맞으면 true. 맞지 않는 파일은 건드리지 않는다.
    private func modelIsReady(_ model: HandyDictationModel) -> Bool {
        Storage.quickReady(model)
    }

    // MARK: - 모델 선택·전환 (한 번에 하나만 저장)

    /// 메뉴에서 호출. 켜기 여부와 무관하게 선택할 수 있고, 마이크 권한은 요청하지 않으며 받아쓰기를 켜지도 않는다.
    func selectModel(_ model: HandyDictationModel) {
        guard canChangeModel else {
            flash("녹음·변환·내려받기 중에는 모델을 바꿀 수 없습니다. 끝난 뒤 다시 선택해 주세요.", isError: true)
            return
        }
        if model == selectedModel, modelIsReady(model), pendingModel == nil {
            flash("이미 선택된 모델입니다.", isError: false); return
        }
        requestModelInstall(model, purpose: .select)
    }

    /// 켜 둔 채 모델 파일이 없을 때(시작 시 복구 필요, 전환 중단 등)의 복구 안내.
    private func recoverModel() {
        guard modelRequestToken == 0, activeDownload == nil else { return }
        let sel = selectedModel
        let pending = pendingModel.flatMap { $0 != sel ? $0 : nil }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "받아쓰기 모델을 복구할까요?"
        if let p = pending {
            a.informativeText = "모델을 '\(sel.shortName)'에서 '\(p.shortName)'(으)로 바꾸는 중에 중단되어 지금은 쓸 수 있는 모델 파일이 없습니다. 모델이 준비될 때까지 오프라인 받아쓰기는 동작하지 않습니다. 이어서 '\(p.shortName)' \(p.sizeLabel)을 내려받거나, 이전 모델을 다시 받을 수 있습니다."
            a.addButton(withTitle: "'\(p.shortName)' 내려받기")
            a.addButton(withTitle: "이전 '\(sel.shortName)' 다시 받기")
        } else {
            a.informativeText = "선택한 모델 '\(sel.shortName)'(\(sel.sizeLabel)) 파일이 없어 오프라인 받아쓰기를 쓸 수 없습니다. 다시 내려받으시겠어요?"
            a.addButton(withTitle: "다시 내려받기")
        }
        a.addButton(withTitle: "받아쓰기 끄기")
        a.addButton(withTitle: "나중에")
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        let buttons = pending != nil ? 4 : 3
        let index = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        switch index {
        case 0:
            requestModelInstall(pending ?? sel, purpose: .recover)
        case 1 where buttons == 4:
            requestModelInstall(sel, purpose: .recover)
        case (buttons - 2):
            setEnabled(false); state = .off
            flash("받아쓰기를 껐습니다.", isError: false)
        default: break
        }
    }

    /// 모델 파일을 준비한다: 이미 검증된 파일이면 네트워크 없이 선택, 아니면 (필요 시 이전 모델 삭제 확인 후) 내려받는다.
    private func requestModelInstall(_ target: HandyDictationModel, purpose: Purpose) {
        func refuse(_ message: String) {
            if case .enable(let t) = purpose, setupToken == t { setupToken = 0; state = .off }
            flash(message, isError: true)
        }
        guard modelRequestToken == 0, activeDownload == nil else {
            refuse("이전 모델 작업을 정리하는 중입니다. 잠시 후 다시 시도해 주세요."); return
        }
        let token = newToken()
        modelRequestToken = token
        let previous = selectedModel
        Task { [weak self] in
            let plan = await Task.detached(priority: .userInitiated) { Storage.plan(for: target) }.value
            guard let self, self.modelRequestToken == token else { return }
            self.handlePlan(plan, target: target, previous: previous, purpose: purpose, token: token)
        }
    }

    private func abortRequest(_ token: UInt64, purpose: Purpose) {
        guard modelRequestToken == token else { return }
        modelRequestToken = 0
        if case .enable(let t) = purpose, setupToken == t { setupToken = 0; state = .off }
    }

    private func handlePlan(_ plan: Storage.Plan, target: HandyDictationModel, previous: HandyDictationModel,
                            purpose: Purpose, token: UInt64) {
        let dir = Storage.directory.path
        switch plan {
        case .alreadyVerified:
            // 이미 받아 둔 검증된 파일: 네트워크 없이 바로 선택한다.
            modelRequestToken = 0
            Storage.markVerified(target)
            setSelected(target)
            modelBecameReady(target, purpose: purpose, downloaded: false)
        case .blockedTarget:
            abortRequest(token, purpose: purpose)
            alert("같은 이름의 파일이 이미 있습니다", "'\(target.fileName)' 이름의 파일이 있지만 올바른 모델이 아니거나 일반 파일이 아니어서 덮어쓰거나 지우지 않았습니다. 직접 확인해 옮기거나 지운 뒤 다시 선택해 주세요.\n\(dir)")
        case .blockedOther(let m):
            abortRequest(token, purpose: purpose)
            alert("저장 공간 한도 때문에 진행할 수 없습니다", "받아쓰기 모델 저장 공간은 합쳐서 1GB로 제한됩니다. '\(m.fileName)' 파일이 올바른 모델이 아니라서 한툴이 지우지 않습니다. 직접 확인해 옮기거나 지운 뒤 다시 선택해 주세요.\n\(dir)")
        case .ready(let deleting):
            confirmAndInstall(deleting: deleting, target: target, previous: previous, purpose: purpose, token: token)
        }
    }

    private func confirmAndInstall(deleting: [HandyDictationModel], target: HandyDictationModel, previous: HandyDictationModel,
                                   purpose: Purpose, token: UInt64) {
        let a = NSAlert()
        if deleting.isEmpty {
            a.messageText = "음성 인식 모델을 내려받을까요?"
            a.informativeText = "오프라인 받아쓰기를 위해 다국어 '\(target.shortName)' 모델(\(target.sizeLabel))을 Hugging Face에서 한 번만 내려받습니다. 내려받은 뒤에는 인터넷 없이 동작하며 음성은 Mac 밖으로 나가지 않습니다."
            a.addButton(withTitle: "내려받기")
        } else {
            let names = deleting.map { "'\($0.shortName)'" }.joined(separator: ", ")
            a.alertStyle = .warning
            a.messageText = "\(names)을(를) 지우고 '\(target.shortName)'(으)로 바꿀까요?"
            a.informativeText = "저장 공간이 제한되어 두 Whisper 모델을 함께 둘 수 없습니다. 먼저 기존 \(names) 파일을 지운 뒤 '\(target.shortName)'(\(target.sizeLabel))을 내려받습니다.\n\n내려받는 동안이나 취소·실패 시에는 새 모델이 준비될 때까지 오프라인 받아쓰기를 쓸 수 없습니다. 선택은 새 모델을 다 받은 뒤에 바뀌며, 실패하면 다시 시도하거나 이전 모델을 다시 받을 수 있습니다."
            a.addButton(withTitle: "삭제하고 내려받기")
        }
        a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn, modelRequestToken == token else {
            abortRequest(token, purpose: purpose)
            return
        }
        if case .enable(let t) = purpose, setupToken != t { modelRequestToken = 0; return }

        // 녹음·감시를 멈추고 내려받는 동안 사용할 수 없음을 상태로 드러낸다.
        removeMonitors()
        state = .downloading(percent: 0)
        guard !deleting.isEmpty else {
            startDownload(target, previous: previous, purpose: purpose, token: token)
            return
        }
        // 의도(목표)를 먼저 남겨, 중간에 앱이 꺼져도 시작 시 복구 경로가 생기게 한다. 저장된 선택은 아직 그대로다.
        UserDefaults.standard.set(target.rawValue, forKey: pendingModelKey)
        deletingOldModel = true
        Task { [weak self] in
            let ok = await Task.detached(priority: .userInitiated) { Storage.deleteVerified(deleting) }.value
            guard let self else { return }
            self.deletingOldModel = false
            guard self.modelRequestToken == token else { return }
            guard ok else {
                self.modelRequestToken = 0
                if Storage.looksInstalled(self.selectedModel) { UserDefaults.standard.removeObject(forKey: self.pendingModelKey) }
                if case .enable(let t) = purpose, self.setupToken == t { self.setupToken = 0; self.setEnabled(false) }
                self.state = (self.isEnabled && !Storage.looksInstalled(self.selectedModel)) ? .needsModel : (self.isEnabled ? .idle : .off)
                if self.state == .idle { self.installMonitors() }
                self.alert("이전 모델을 지우지 못했습니다", "파일이 바뀌었거나 삭제할 수 없어 아무것도 바꾸지 않았습니다.")
                return
            }
            self.startDownload(target, previous: previous, purpose: purpose, token: token)
        }
    }

    private func startDownload(_ target: HandyDictationModel, previous: HandyDictationModel, purpose: Purpose, token: UInt64) {
        guard modelRequestToken == token else { return }
        func failNow(_ f: ModelDownloader.Failure) {
            modelRequestToken = 0
            downloadFailed(f, target: target, previous: previous, purpose: purpose)
        }
        do {
            try FileManager.default.createDirectory(at: Storage.directory, withIntermediateDirectories: true)
        } catch { return failNow(.disk) }
        // 이미 있는 바이트(다른 모델·조각)를 한도에서 뺀 만큼만 쓸 수 있다. 모자라면 한 바이트도 받지 않는다.
        let room = Storage.maxTotalBytes - Storage.bytesInUse(excluding: target)
        guard room >= target.byteCount else { return failNow(.tooLarge) }
        let id = token
        let dl = ModelDownloader(
            model: target, limit: min(target.byteCount, room), directory: Storage.directory,
            progress: { [weak self] p in
                Task { @MainActor in
                    guard let self, let a = self.activeDownload, a.id == id, !a.cancelled else { return }
                    self.state = .downloading(percent: p)
                }
            },
            completion: { [weak self] result in
                Task { @MainActor in self?.downloadFinished(id: id, result: result) }
            })
        activeDownload = ActiveDownload(id: id, model: target, previous: previous, purpose: purpose, downloader: dl)
        state = .downloading(percent: 0)
        dl.start()
    }

    private func downloadFinished(id: UInt64, result: Result<Void, ModelDownloader.Failure>) {
        // 무효화된 내려받기(stop)의 결과는 무시한다. 취소된 것은 상태가 이미 정리됐으므로 점유만 해제한다.
        guard let a = activeDownload, a.id == id else { return }
        activeDownload = nil
        modelRequestToken = 0
        if a.cancelled { return }
        switch result {
        case .success:
            // 게시된 최종 파일을 다시 확인한다. 통과해야만 저장된 선택이 바뀐다.
            Storage.invalidateStamp(a.model)
            if modelIsReady(a.model) {
                setSelected(a.model)
                modelBecameReady(a.model, purpose: a.purpose, downloaded: true)
            } else {
                downloadFailed(.hashMismatch, target: a.model, previous: a.previous, purpose: a.purpose)
            }
        case .failure(let f):
            downloadFailed(f, target: a.model, previous: a.previous, purpose: a.purpose)
        }
    }

    /// 선택이 확정된 뒤: 켜기 절차면 켜고, 켜져 있던 상태면 감시를 되살리며, 꺼져 있었다면 꺼진 채로 둔다.
    private func modelBecameReady(_ model: HandyDictationModel, purpose: Purpose, downloaded: Bool) {
        let verb = downloaded ? "내려받아 선택했습니다" : "선택했습니다(내려받기 없이 사용)"
        if case .enable(let t) = purpose, setupToken == t {
            finishEnable(t); return
        }
        if isEnabled {
            if Self.accessibilityReady() {
                installMonitors()
                state = .idle
                flash("받아쓰기 모델: \(model.shortName) — \(verb).", isError: false)
            } else {
                installMonitors()
                state = .idle
                watchAccessibility()
                flash("모델은 준비됐습니다. 받아쓰기를 쓰려면 손쉬운 사용에서 한툴을 허용해 주세요.", isError: true)
            }
        } else {
            state = .off
            flash("받아쓰기 모델: \(model.shortName) — \(verb). 받아쓰기는 꺼져 있습니다.", isError: false)
        }
    }

    private func downloadFailed(_ failure: ModelDownloader.Failure, target: HandyDictationModel,
                                previous: HandyDictationModel, purpose: Purpose) {
        var enableRetry = false
        if case .enable(let t) = purpose, setupToken == t {
            setupToken = 0; setEnabled(false); state = .off; enableRetry = true
        } else {
            state = (isEnabled && !Storage.looksInstalled(selectedModel)) ? .needsModel : (isEnabled ? .idle : .off)
            if state == .idle, Self.accessibilityReady() { installMonitors() }
        }
        if case .cancelled = failure { return }
        let previousMissing = previous != target && !Storage.looksInstalled(previous)
        flash(failure.koreanMessage, isError: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.started, self.modelRequestToken == 0, self.activeDownload == nil,
                  !self.deletingOldModel else { return }
            let a = NSAlert()
            a.alertStyle = .warning
            a.messageText = "'\(target.shortName)' 모델을 받지 못했습니다"
            var info = failure.koreanMessage
            if previousMissing { info += "\n\n이전 모델 '\(previous.shortName)' 파일은 이미 지워져 지금은 오프라인 받아쓰기를 쓸 수 없습니다." }
            a.informativeText = info
            a.addButton(withTitle: "다시 시도")
            if previousMissing { a.addButton(withTitle: "이전 '\(previous.shortName)' 다시 받기") }
            a.addButton(withTitle: "닫기")
            NSApp.activate(ignoringOtherApps: true)
            let index = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if index == 0 {
                if enableRetry { self.enableWithSetup() } else { self.requestModelInstall(target, purpose: .recover) }
            } else if index == 1, previousMissing {
                self.requestModelInstall(previous, purpose: .recover)
            }
        }
    }

    // MARK: - 키 감시 (🌐/Fn 단독 두 번 탭)

    private func installMonitors() {
        guard monitors.isEmpty else { return }
        phase = .idle
        let flagsMask: NSEvent.EventTypeMask = .flagsChanged
        if let m = NSEvent.addLocalMonitorForEvents(matching: flagsMask, handler: { [weak self] e in
            self?.handleFlags(e); return e
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: flagsMask, handler: { [weak self] e in
            self?.handleFlags(e)
        }) { monitors.append(m) }
        // 다른 키/마우스 입력은 제스처 무효화에만 쓴다(Fn+방향키·Fn+F키 등 다른 조합은 그대로 통과, 문자 값은 읽지 않음).
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            self?.handleKeyDown(e); return e
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            self?.handleKeyDown(e)
        }) { monitors.append(m) }
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let m = NSEvent.addLocalMonitorForEvents(matching: mouse, handler: { [weak self] e in
            self?.phase = .idle; return e
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mouse, handler: { [weak self] _ in
            self?.phase = .idle
        }) { monitors.append(m) }
        updateGlobeArm()
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        phase = .idle
        updateGlobeArm()
    }

    /// 키 입력은 제스처 무효화에만 쓰고, 보조키 없는 단독 Esc(반복 제외)만 녹음·변환 취소로 처리한다. 문자 값은 읽지 않는다.
    private func handleKeyDown(_ event: NSEvent) {
        if event.keyCode == UInt16(HotKeyPriorityFilter.globeKeyCode) { return } // 🌐 단독 탭의 부속 이벤트
        phase = .idle
        guard isEnabled, event.keyCode == escKeyCode, !event.isARepeat else { return }
        guard event.modifierFlags.intersection([.command, .shift, .option, .control, .function]).isEmpty else { return }
        cancelDictation()
    }

    /// 녹음 중이거나 변환 중일 때만 취소한다. 세션을 무효화하므로 늦게 도착한 변환 결과는 입력되지 않고, 이전 받아쓰기 기록은 그대로 둔다.
    private func cancelDictation() {
        switch state {
        case .recording, .transcribing:
            cancelSession()
            state = isEnabled ? .idle : .off
            flash("받아쓰기를 취소했습니다. 입력하지 않았습니다.", isError: false)
        default: break
        }
    }

    private func handleFlags(_ event: NSEvent) {
        guard isEnabled else { phase = .idle; return }
        let ts = event.timestamp
        if ts == lastEventTimestamp { return } // 로컬/전역 중복 방지
        lastEventTimestamp = ts

        guard event.keyCode == fnKeyCode else { phase = .idle; return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // 다른 보조키가 함께 눌렸으면 단독 탭이 아니다.
        if !flags.intersection([.command, .shift, .option, .control]).isEmpty { phase = .idle; return }
        let down = flags.contains(.function)

        switch phase {
        case .idle:
            if down { phase = .pressed(ts, taps: 0) }
        case .pressed(let t, let taps):
            if !down, ts - t <= maxTapDuration {
                let n = taps + 1
                if n >= (state == .recording ? 1 : 2) { phase = .idle; gestureCompleted() } else { phase = .released(ts, taps: n) }
            } else { phase = .idle }
        case .released(let t, let taps):
            if down, ts - t <= maxTapInterval { phase = .pressed(ts, taps: taps) }
            else if down { phase = .pressed(ts, taps: 0) }
            else { phase = .idle }
        }
    }

    private func gestureCompleted() {
        switch state {
        case .idle: beginRecording()
        case .recording: finishRecording()
        case .transcribing: flash("변환 중입니다. 취소하려면 Esc를 누르세요.", isError: false)
        default: break
        }
    }

    // MARK: - 녹음

    private func beginRecording() {
        guard Self.accessibilityReady() else {
            logger.error("Dictation start failed: stage=permission_denied")
            let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            flash("손쉬운 사용 권한이 필요합니다. 시스템 설정에서 한툴을 허용해 주세요.", isError: true); return
        }
        if IsSecureEventInputEnabled() {
            logger.error("Dictation start failed: stage=secure_event_input")
            flash("보안 입력 중에는 받아쓰기를 시작할 수 없습니다.", isError: true); return
        }
        var t = DictationTarget.capture()
        // AX로 편집 요소를 확정하지 못한 대상도, 기록 시작 시점의 창을 남겨 두면
        // 붙여넣기 전에 포커스가 같은 앱·창에 있는지 다시 확인할 수 있다.
        if t.isCopyOnly, t.pid != ProcessInfo.processInfo.processIdentifier, !t.isSecure, !t.isNonEditable, !t.blocksPaste {
            t.pasteWindow = DictationTarget.focusedWindow(for: t.pid)
        }
        if t.isSecure {
            logger.error("Dictation start failed: stage=secure_text_field")
            flash("비밀번호 칸에는 받아쓰기를 사용할 수 없습니다.", isError: true); return
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            // 첫 사용: 표준 시스템 대화상자로 요청만 한다.
            flash("마이크 권한 요청에 응답한 뒤 🌐(Fn)를 다시 두 번 눌러 주세요.", isError: false)
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in self?.updateGlobeArm() }
            }
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            logger.error("Dictation start failed: stage=mic_permission_denied")
            flash("마이크 권한이 꺼져 있습니다. 시스템 설정 › 개인정보 보호 및 보안 › 마이크를 확인해 주세요.", isError: true); return
        }
        guard helperURL(for: selectedModel) != nil else {
            logger.error("Dictation start failed: stage=helper_missing")
            removeMonitors(); state = .off
            flash("받아쓰기 도우미를 찾을 수 없습니다. 앱을 다시 설치해 주세요.", isError: true)
            return
        }
        guard modelIsReady(selectedModel) else {
            logger.error("Dictation start failed: stage=model_missing")
            removeMonitors(); state = .needsModel
            flash("음성 인식 모델이 없습니다. 메뉴의 '받아쓰기 모델 복구'를 눌러 다시 받아 주세요.", isError: true)
            return
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("HanToolDictation-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let url = dir.appendingPathComponent("rec.wav")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000.0,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            let r = try AVAudioRecorder(url: url, settings: settings)
            guard r.prepareToRecord(), r.record() else {
                try? FileManager.default.removeItem(at: dir)
                flash("녹음을 시작하지 못했습니다. 마이크 연결을 확인해 주세요.", isError: true); return
            }
            let token = newToken()
            recorder = r; recordingStart = Date()
            previewText = ""
            session = Session(token: token, dir: dir, wav: url, target: t, job: nil, preview: nil)
            state = .recording
            startLivePreview(token: token, wav: url)
            if t.isCopyOnly, !t.isNonEditable,
               NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.openai.codex",
               let initialWindow = DictationTarget.focusedWindow(for: t.pid) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.refreshCodexTargetIfNeeded(token: token, expectedPID: t.pid, expectedWindow: initialWindow, attempt: 0)
                }
            }
            recordingTimer = Timer.scheduledTimer(withTimeInterval: maxRecordingSeconds, repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.session?.token == token, self.state == .recording else { return }
                    self.finishRecording()
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: dir)
            flash("녹음을 시작하지 못했습니다.", isError: true)
        }
    }

    /// TinyASR 선택 시에만 녹음 중 중간 결과를 보여 준다. 실패하면 조용히 최종 변환만 쓴다.
    private func startLivePreview(token: UInt64, wav: URL) {
        let model = selectedModel
        guard model.isTinyASR, let helper = helperURL(for: model),
              let vad = Bundle.main.url(forResource: "silero_vad.onnx", withExtension: "gz", subdirectory: "TinyASR") else { return }
        let preview = TinyASRLivePreview(helper: helper, model: Storage.runtimeURL(for: model), vad: vad, wav: wav,
                                         threads: max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))
        let started = preview.start { [weak self] text in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.session?.token == token, self.state == .recording else { return }
                    self.previewText = text
                    self.updateHUD()
                }
            }
        }
        if started { session?.preview = preview } else { logger.error("Dictation preview failed: stage=launch") }
    }

    /// com.openai.codex 에서 AXManualAccessibility 활성화 직후 지연 노출되는 입력 요소를 비동기로 재확인한다.
    private func refreshCodexTargetIfNeeded(token: UInt64, expectedPID: pid_t, expectedWindow: AXUIElement, attempt: Int) {
        guard isEnabled, state == .recording, var currentSession = session,
              currentSession.token == token, currentSession.target.isCopyOnly else { return }
        if IsSecureEventInputEnabled() {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("보안 입력 중에는 받아쓰기를 사용할 수 없습니다.", isError: true)
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == expectedPID,
              front.bundleIdentifier == "com.openai.codex",
              let currentWindow = DictationTarget.focusedWindow(for: expectedPID),
              CFEqual(currentWindow, expectedWindow) else { return }
        let refreshed = DictationTarget.capture()
        if refreshed.isSecure {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("비밀번호 칸에는 받아쓰기를 사용할 수 없습니다.", isError: true)
            return
        }
        if refreshed.isNonEditable { return }
        if !refreshed.isCopyOnly {
            currentSession.target = refreshed
            session = currentSession
            return
        }
        if attempt + 1 < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.refreshCodexTargetIfNeeded(token: token, expectedPID: expectedPID, expectedWindow: expectedWindow, attempt: attempt + 1)
            }
        }
    }

    /// 현재 세션을 무효화하고, 그 세션이 만든 임시 폴더·녹음기·변환 프로세스만 정리한다.
    private func cancelSession() {
        recordingTimer?.invalidate(); recordingTimer = nil
        recorder?.stop(); recorder = nil
        recordingStart = nil
        previewText = ""
        if let s = session {
            s.preview?.stop()
            s.job?.cancel()
            try? FileManager.default.removeItem(at: s.dir)
        }
        session = nil
    }

    private func finishRecording() {
        guard let s = session else { state = isEnabled ? .idle : .off; return }
        recordingTimer?.invalidate(); recordingTimer = nil
        let duration = recordingStart.map { Date().timeIntervalSince($0) } ?? 0
        recorder?.stop(); recorder = nil
        recordingStart = nil
        s.preview?.stop() // 최종 결과는 전체 녹음을 다시 인식해 만든다.
        session?.preview = nil
        if duration < minRecordingSeconds {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("녹음이 너무 짧습니다.", isError: true); return
        }
        state = .transcribing
        transcribe(s)
    }

    // MARK: - 변환 (오프라인 whisper-cli)

    private func transcribe(_ s: Session) {
        let selected = selectedModel
        guard let helper = helperURL(for: selected) else {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("받아쓰기 도우미를 찾을 수 없습니다.", isError: true); return
        }
        // 변환 시작 시점의 정확한 모델과 언어를 고정한다. 폴백(GPU 끔)에서도 같은 값을 쓴다.
        let model = Storage.runtimeURL(for: selected)
        // TinyASR는 한국어 전용이다. 저장된 언어 설정은 바꾸지 않는다.
        let language = selected.isTinyASR ? HandyDictationLanguage.korean.whisperCode : selectedLanguage.whisperCode
        let vad = selected.isTinyASR ? Bundle.main.url(forResource: "silero_vad.onnx", withExtension: "gz", subdirectory: "TinyASR") : nil
        if selected.isTinyASR && vad == nil {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("TinyASR 구성 파일이 없습니다. 앱을 다시 설치해 주세요.", isError: true); return
        }
        let timeout = transcribeTimeout
        let threads = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 1))
        let job = WhisperJob()
        session?.job = job
        let token = s.token, dir = s.dir, wav = s.wav

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var result = HandyDictationController.runWhisper(job: job, helper: helper, model: model, vad: vad, wav: wav,
                                                             language: language, threads: threads, noGPU: false, timeout: timeout)
            // GPU를 끄고 다시 시도하는 것은 whisper-cli에만 해당한다.
            if vad == nil, case .failure(.exitCode) = result, !job.isCancelled {
                result = HandyDictationController.runWhisper(job: job, helper: helper, model: model, vad: nil, wav: wav,
                                                             language: language, threads: threads, noGPU: true, timeout: timeout)
            }
            Task { @MainActor in self?.transcriptionFinished(token: token, dir: dir, result) }
        }
    }

    private enum WhisperFailure: Error { case launch, exitCode, timeout, tooLarge, cancelled }

    /// 변환 프로세스를 다른 스레드에서 안전하게 취소하기 위한 핸들.
    private final class WhisperJob: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        func attach(_ p: Process) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if cancelled { return false }
            process = p
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let p = process
            lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }
    }

    private nonisolated static func runWhisper(job: WhisperJob, helper: URL, model: URL, vad: URL?, wav: URL, language: String, threads: Int,
                                               noGPU: Bool, timeout: TimeInterval) -> Result<String, WhisperFailure> {
        if job.isCancelled { return .failure(.cancelled) }
        let p = Process()
        p.executableURL = helper
        var args = ["-m", model.path, "-f", wav.path, "-l", language, "-t", String(threads)]
        if let vad { args += ["-v", vad.path] } else { args += ["-nt", "-np"] }
        if noGPU { args.append("-ng") }
        p.arguments = args
        p.environment = ["PATH": "/usr/bin:/bin", "LANG": "ko_KR.UTF-8"]
        p.currentDirectoryURL = wav.deletingLastPathComponent()
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(.launch) }
        if !job.attach(p) {
            p.terminate(); p.waitUntilExit()
            return .failure(.cancelled)
        }

        var data = Data()
        var overflow = false
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            let h = out.fileHandleForReading
            while true {
                let chunk = h.availableData
                if chunk.isEmpty { break }
                if data.count + chunk.count > 1_000_000 { overflow = true; p.terminate(); break }
                data.append(chunk)
            }
            reader.leave()
        }
        let deadline = DispatchTime.now() + timeout
        if reader.wait(timeout: deadline) == .timedOut {
            p.terminate()
            _ = reader.wait(timeout: .now() + 3)
            return .failure(job.isCancelled ? .cancelled : .timeout)
        }
        p.waitUntilExit()
        if job.isCancelled { return .failure(.cancelled) }
        if overflow { return .failure(.tooLarge) }
        guard p.terminationStatus == 0 else { return .failure(.exitCode) }
        return .success(String(decoding: data, as: UTF8.self))
    }

    private func transcriptionFinished(token: UInt64, dir: URL, _ result: Result<String, WhisperFailure>) {
        // 이 세션이 만든 폴더만 지운다(고유 UUID 경로이므로 새 세션 파일과 겹치지 않는다).
        try? FileManager.default.removeItem(at: dir)
        // 끄기/중지/취소로 무효화됐거나 새 세션으로 대체됐다면 결과를 버린다(입력·상태 변경 없음).
        guard let s = session, s.token == token else { return }
        session = nil
        previewText = ""
        state = isEnabled ? .idle : .off
        guard isEnabled else { return }
        switch result {
        case .failure(.cancelled): return
        case .failure(.timeout): flash("변환 시간이 너무 오래 걸려 중단했습니다.", isError: true)
        case .failure(.launch): flash("받아쓰기 도우미를 실행하지 못했습니다.", isError: true)
        case .failure: flash("음성을 글자로 바꾸지 못했습니다.", isError: true)
        case .success(let raw):
            let text = Self.clean(raw)
            guard !text.isEmpty else { flash("인식된 말이 없습니다.", isError: true); return }
            lastTranscript = text
            insert(text, into: s.target)
        }
    }

    /// 잡음 표기([BLANK_AUDIO], (음악) 등)와 줄바꿈 정리
    private static func clean(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\[[^\\]]*\\]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\((?:music|Music|음악|박수|noise|silence)[^)]*\\)", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - 입력 (AX 선택 영역 → 앱 내부 입력 → PID 지정 유니코드 이벤트)

    private func insert(_ text: String, into original: DictationTarget) {
        let copyHint = "메뉴의 '마지막 받아쓰기 복사'로 가져올 수 있습니다."
        // AX 편집 요소가 확정되지 않은 대상(Electron/웹 편집기 등)은 글자 하나하나를
        // 추측해 치지 않고, 원래 대상이 그대로일 때만 클립보드 경유 ⌘V로 보낸다.
        if original.isCopyOnly {
            insertByPaste(text, into: original, copyHint: copyHint)
            return
        }
        guard Self.accessibilityReady() else {
            logger.error("Dictation insert failed: stage=permission_denied")
            flash("손쉬운 사용 권한이 없어 입력하지 못했습니다. \(copyHint)", isError: true); return
        }
        // 전달 시점의 보안 입력 재확인
        if IsSecureEventInputEnabled() {
            logger.error("Dictation insert failed: stage=secure_event_input")
            flash("보안 입력 중이라 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        let now = DictationTarget.capture()
        guard !now.isSecure else {
            logger.error("Dictation insert failed: stage=secure_text_field")
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        if now.isCopyOnly {
            logger.error("Dictation insert failed: stage=focus_unavailable")
            flash("입력할 곳을 확인하지 못했습니다. \(copyHint)", isError: true); return
        }
        guard now.matches(original) else {
            logger.error("Dictation insert failed: stage=target_changed")
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        // 사용자가 보조키를 누르고 있으면 끼어들지 않는다.
        if !NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            logger.error("Dictation insert failed: stage=modifiers_held")
            flash("키를 누른 상태라 입력하지 않았습니다. 다시 시도해 주세요.", isError: true); return
        }
        if now.deliver(text) {
            flash("입력했습니다.", isError: false)
        } else {
            logger.error("Dictation insert failed: stage=deliver_failed")
            flash("입력하지 못했습니다. \(copyHint)", isError: true)
        }
    }

    /// AX가 편집 요소를 확정하지 못한 대상(Electron/웹 편집기 등)에서 ⌘V를 보낸다.
    /// 기존 클립보드 내용이 있으면 붙여넣기 후 변경되지 않았을 때만 안전하게 복구한다.
    private func insertByPaste(_ text: String, into original: DictationTarget, copyHint: String) {
        if original.isSecure || IsSecureEventInputEnabled() {
            logger.error("Dictation insert failed: stage=secure_input")
            flash("보안 입력 중이라 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        if original.isNonEditable {
            logger.error("Dictation insert failed: stage=target_not_editable")
            flash("자동 입력할 수 없는 위치입니다. \(copyHint)", isError: false); return
        }
        if original.blocksPaste {
            logger.error("Dictation insert failed: stage=target_ambiguous")
            flash("입력 위치를 확인하지 못했습니다. \(copyHint)", isError: true); return
        }
        // 자기 프로세스 AX는 응답자 체인으로 판정한다. AX 기반 재확인은 교차 프로세스 대상에만 적용한다.
        if original.pid == ProcessInfo.processInfo.processIdentifier {
            logger.error("Dictation insert failed: stage=own_app_target_unavailable")
            flash("자동 입력할 수 없는 위치입니다. \(copyHint)", isError: false); return
        }
        // 앱 PID만 같아서는 붙여넣지 않는다. 시작할 때 확인한 창과 전송 직전의 창이 모두
        // 확인되고 같아야 하며, 그 사이 식별 가능한 포커스 요소가 바뀌어도 보내지 않는다.
        guard let expectedWindow = original.pasteWindow else {
            logger.error("Dictation insert failed: stage=target_window_unavailable")
            flash("입력 위치를 확인하지 못했습니다. \(copyHint)", isError: true); return
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == original.pid else {
            logger.error("Dictation insert failed: stage=target_app_changed")
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        guard let currentWindow = DictationTarget.focusedWindow(for: original.pid),
              CFEqual(currentWindow, expectedWindow) else {
            logger.error("Dictation insert failed: stage=target_window_changed")
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        // AX가 불완전한 웹/Electron 입력창은 시작 시 copyOnly로 남았다가 뒤늦게 편집 가능으로
        // 노출될 수 있다. 같은 앱·같은 창·동일 포커스임을 확인하고 보안·비편집·모호 상태는 차단한다.
        let current = DictationTarget.capture()
        guard current.pid == original.pid else {
            logger.error("Dictation insert failed: stage=target_changed")
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        guard !current.isSecure else {
            logger.error("Dictation insert failed: stage=secure_text_field")
            flash("비밀번호 칸에는 받아쓰기를 사용할 수 없습니다. \(copyHint)", isError: true); return
        }
        guard !current.isNonEditable else {
            logger.error("Dictation insert failed: stage=target_not_editable")
            flash("자동 입력할 수 없는 위치입니다. \(copyHint)", isError: false); return
        }
        guard !current.blocksPaste else {
            logger.error("Dictation insert failed: stage=target_ambiguous")
            flash("입력 위치를 확인하지 못했습니다. \(copyHint)", isError: true); return
        }
        guard original.matchesPasteFocus(current) else {
            logger.error("Dictation insert failed: stage=target_focus_changed")
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        if DictationTarget.currentFocusedIsSecure(pid: original.pid) {
            logger.error("Dictation insert failed: stage=secure_text_field")
            flash("비밀번호 칸에는 받아쓰기를 사용할 수 없습니다. \(copyHint)", isError: true); return
        }
        if !NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            logger.error("Dictation insert failed: stage=modifiers_held")
            flash("키를 누른 상태라 입력하지 않았습니다. 다시 시도해 주세요.", isError: true); return
        }

        // 기존 클립보드 내용을 백업해 두고, 붙여넣기 후 외부 변경이 없을 때만 복구한다.
        let pasteboard = NSPasteboard.general
        let savedItems = Self.snapshotPasteboard(pasteboard)
        pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string) else {
            Self.restorePasteboard(pasteboard, items: savedItems)
            logger.error("Dictation insert failed: stage=clipboard_write_failed")
            flash("클립보드에 복사하지 못해 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        let changeCount = pasteboard.changeCount
        if sendPasteCommand(to: original.pid, expectedChangeCount: changeCount, expectedWindow: expectedWindow) {
            if !savedItems.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    guard pasteboard.changeCount == changeCount else { return }
                    Self.restorePasteboard(pasteboard, items: savedItems)
                }
            }
            flash("입력했습니다.", isError: false)
        } else {
            if pasteboard.changeCount == changeCount, !savedItems.isEmpty {
                Self.restorePasteboard(pasteboard, items: savedItems)
            }
            logger.error("Dictation insert failed: stage=paste_event_failed")
            flash("자동 입력할 수 없는 위치입니다. \(copyHint)", isError: false)
        }
    }

    private static func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).compactMap { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict.isEmpty ? nil : dict
        }
    }

    private static func restorePasteboard(_ pasteboard: NSPasteboard, items: [[NSPasteboard.PasteboardType: Data]]) {
        guard !items.isEmpty else { return }
        let restored: [NSPasteboardItem] = items.map { dict in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.clearContents()
        pasteboard.writeObjects(restored)
    }

    /// 클립보드 내용은 바꾸지 않고 대상 프로세스에 ⌘V 한 쌍만 보낸다.
    /// 전송 직전 클립보드 변경 횟수와 포커스 창이 예상과 같은지 다시 확인해, 외부 복사본에
    /// 잘못 붙거나 다른 창으로 입력되는 것을 막는다.
    private func sendPasteCommand(to pid: pid_t, expectedChangeCount: Int, expectedWindow: AXUIElement) -> Bool {
        let source = CGEventSource(stateID: .privateState)
        // 0x09: kVK_ANSI_V
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false) else { return false }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        guard !IsSecureEventInputEnabled(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let currentWindow = DictationTarget.focusedWindow(for: pid),
              CFEqual(currentWindow, expectedWindow),
              NSPasteboard.general.changeCount == expectedChangeCount else { return false }
        keyDown.postToPid(pid)
        keyUp.postToPid(pid)
        return true
    }

    // MARK: - 표시(비활성 패널)

    private func updateHUD() {
        switch state {
        case .recording: showHUD("녹음 중 — 🌐(Fn)를 한 번 눌러 끝내기 · Esc 취소", color: .systemRed, sticky: true, preview: previewText)
        case .transcribing:
            showHUD(previewText.isEmpty ? "글자로 바꾸는 중… · Esc 취소" : "전체 녹음을 최종 확인하는 중… · Esc 취소",
                    color: .systemBlue, sticky: true, preview: previewText)
        case .downloading(let p): showHUD("모델 내려받는 중 \(p)%", color: .systemBlue, sticky: true)
        case .idle, .off, .needsModel:
            hudHideWork?.cancel()
            hud?.orderOut(nil)
        }
    }

    private func flash(_ message: String, isError: Bool) {
        lastNotice = (message, isError, Date())
        onMenuStateChanged?()
        showHUD(message, color: isError ? .systemOrange : .systemGreen, sticky: false)
    }

    private func showHUD(_ text: String, color: NSColor, sticky: Bool, preview: String = "") {
        hudHideWork?.cancel()
        if hud == nil { hud = DictationHUD() }
        hud?.show(text: text, dotColor: color, preview: preview)
        if !sticky {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                switch self.state {
                case .recording, .transcribing, .downloading: self.updateHUD()
                default: self.hud?.orderOut(nil)
                }
            }
            hudHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (color == .systemOrange ? 4.5 : 2.2), execute: work)
        }
    }

    private func alert(_ title: String, _ info: String) {
        lastNotice = ("\(title) — \(info)", true, Date())
        onMenuStateChanged?()
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.addButton(withTitle: "확인")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

// MARK: - 입력 대상(앱 + 포커스 요소) 식별

/// 시작 시점의 앞 앱과 포커스된 입력 요소. 값(입력된 글자)은 읽지 않고 역할/하위 역할/속성 이름만 본다.
/// 한툴/Hanbra 자신의 입력 칸은 AX 대신 AppKit 응답자 체인으로 다룬다(자기 프로세스 AX 호출의 교착 방지).
@MainActor
private struct DictationTarget {
    let pid: pid_t
    let element: AXUIElement?        // 다른 앱(AX 입력 요소)
    weak var responder: NSResponder? // 우리 앱
    let window: AXUIElement?         // Sublime Text 등 AX 입력 요소가 없는 신뢰 편집기의 창
    let windowTitle: String?
    let windowNumber: Int
    let isSecure: Bool
    let isNonEditable: Bool
    let blocksPaste: Bool
    let focusElements: [AXUIElement]

    /// AX로 편집 가능 여부를 확정하지 못한 대상에서, 붙여넣기 전에 시작 창과 전송 직전 창이 같은지 확인할 창.
    /// nil이면 창을 실제로 확인하지 못한 것이므로 붙여넣기하지 않는다.
    var pasteWindow: AXUIElement? = nil

    var isCopyOnly: Bool { element == nil && responder == nil && window == nil }

    private static let textRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String, "AXSearchField",
    ]
    // 창이나 패널 같은 컨테이너는 텍스트 입력 요소가 아니지만, 그 자체가 "비편집 내용"은 아니다.
    // 포커스가 창에 잡힌 경우까지 비편집으로 단정하면 웹/Electron의 입력창을 놓친다.
    private static let nonEditableRoles: Set<String> = [
        kAXStaticTextRole as String, "AXHeading", "AXLink", kAXImageRole as String,
        kAXButtonRole as String, kAXRadioButtonRole as String, kAXCheckBoxRole as String,
        kAXPopUpButtonRole as String, kAXMenuButtonRole as String, kAXSliderRole as String,
        kAXIncrementorRole as String, kAXScrollBarRole as String, kAXMenuRole as String,
        kAXMenuItemRole as String, kAXTabGroupRole as String, kAXToolbarRole as String,
        kAXSheetRole as String, "AXDialog", kAXDrawerRole as String,
    ]

    private static func copyOnly(pid: pid_t, isSecure: Bool = false, isNonEditable: Bool = false,
                                 blocksPaste: Bool = false, focusElements: [AXUIElement] = []) -> DictationTarget {
        DictationTarget(pid: pid, element: nil, responder: nil, window: nil, windowTitle: nil, windowNumber: 0,
                        isSecure: isSecure, isNonEditable: isNonEditable, blocksPaste: blocksPaste,
                        focusElements: deduplicateElements(focusElements))
    }

    private static func deduplicateElements(_ elements: [AXUIElement]) -> [AXUIElement] {
        var unique: [AXUIElement] = []
        for el in elements where !unique.contains(where: { CFEqual($0, el) }) {
            unique.append(el)
        }
        return unique
    }

    static func capture() -> DictationTarget {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication else { return copyOnly(pid: 0) }
        if app.processIdentifier == ownPID { return captureOwn() }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        if app.bundleIdentifier == "com.openai.codex" {
            AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let pid = app.processIdentifier
        var candidates = focusedElements(for: pid, appElement: appElement)
        // 앱과 시스템이 모두 포커스를 놓친 경우에만 같은 창에서 한 번 더 확인한다.
        // 다른 입력 칸을 탐색하거나 이전에 읽은 입력 대상을 대신 쓰지 않는다.
        if candidates.isEmpty, !IsSecureEventInputEnabled(),
           NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           let window = focusedWindow(for: pid) {
            AXUIElementSetMessagingTimeout(appElement, 0.08)
            let retry = focusedElements(for: pid, appElement: appElement)
            guard !IsSecureEventInputEnabled(),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  let current = focusedWindow(for: pid), CFEqual(window, current) else {
                return copyOnly(pid: pid, isSecure: IsSecureEventInputEnabled(), blocksPaste: true)
            }
            candidates = retry
        }
        let uniqueCandidates = deduplicateElements(candidates)
        for element in uniqueCandidates where isSecureElement(element) {
            return copyOnly(pid: app.processIdentifier, isSecure: true, blocksPaste: true, focusElements: uniqueCandidates)
        }
        let editableCandidates = uniqueCandidates.filter { element in
            let role = stringAttribute(element, kAXRoleAttribute as CFString)
            return isEditableElement(element, role: role)
        }
        if let first = editableCandidates.first {
            guard editableCandidates.dropFirst().allSatisfy({ CFEqual($0, first) }) else {
                return copyOnly(pid: app.processIdentifier, blocksPaste: true, focusElements: uniqueCandidates)
            }
            return DictationTarget(pid: app.processIdentifier, element: first, responder: nil,
                                   window: nil, windowTitle: nil, windowNumber: 0, isSecure: false, isNonEditable: false,
                                   blocksPaste: false, focusElements: uniqueCandidates)
        }

        if isTrustedWindowEditor(bundleIdentifier: app.bundleIdentifier),
           let (win, title) = focusedStandardWindow(for: app.processIdentifier, appElement: appElement),
           uniqueCandidates.allSatisfy({ isAllowedWindowFallbackCandidate($0, window: win) }) {
            return DictationTarget(pid: app.processIdentifier, element: nil, responder: nil,
                                   window: win, windowTitle: title, windowNumber: 0, isSecure: false, isNonEditable: false,
                                   blocksPaste: false, focusElements: uniqueCandidates)
        }
        // 포커스 후보가 모두 알려진 비편집 역할일 때만 단정한다. 하나라도 역할이 불명확한
        // 후보가 있으면 웹/Electron 입력창일 수 있으므로 비편집으로 단정하지 않고 붙여넣기 경로에 맡긴다.
        let hasNonEditable = !uniqueCandidates.isEmpty && uniqueCandidates.allSatisfy { element in
            guard let role = stringAttribute(element, kAXRoleAttribute as CFString) else { return false }
            return nonEditableRoles.contains(role)
        }
        return copyOnly(pid: app.processIdentifier, isNonEditable: hasNonEditable, focusElements: uniqueCandidates)
    }

    private static func focusedElements(for pid: pid_t, appElement: AXUIElement) -> [AXUIElement] {
        var result: [AXUIElement] = []
        for root in [appElement, systemWideElement()] {
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { continue }
            let element = focused as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.5)
            var elementPID: pid_t = 0
            if AXUIElementGetPid(element, &elementPID) == .success, elementPID == pid {
                result.append(element)
            }
        }
        return result
    }

    private static func systemWideElement() -> AXUIElement {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.5)
        return sys
    }

    private static func stringAttribute(_ element: AXUIElement, _ attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func isSecureElement(_ element: AXUIElement) -> Bool {
        stringAttribute(element, kAXSubroleAttribute as CFString) == (kAXSecureTextFieldSubrole as String)
            || stringAttribute(element, kAXRoleAttribute as CFString) == "AXSecureTextField"
    }

    /// 붙여넣기 직전 현재 포커스가 비밀번호 입력칸으로 바뀌었는지 확인한다.
    /// AX 정보가 불완전한 앱에서는 nil(판단 불가)을 안전 측으로 오인하지 않도록 false 로 둔다.
    fileprivate static func currentFocusedIsSecure(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        for element in focusedElements(for: pid, appElement: appElement) {
            if isSecureElement(element) { return true }
        }
        return false
    }

    static func focusedWindow(for pid: pid_t) -> AXUIElement? {
        guard pid != 0 else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        let win = winRef as! AXUIElement
        AXUIElementSetMessagingTimeout(win, 0.5)
        var winPID: pid_t = 0
        guard AXUIElementGetPid(win, &winPID) == .success, winPID == pid else { return nil }
        return win
    }

    private static func focusedStandardWindow(for pid: pid_t, appElement: AXUIElement) -> (AXUIElement, String)? {
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        let win = winRef as! AXUIElement
        AXUIElementSetMessagingTimeout(win, 0.5)
        var winPID: pid_t = 0
        guard AXUIElementGetPid(win, &winPID) == .success, winPID == pid else { return nil }
        guard stringAttribute(win, kAXRoleAttribute as CFString) == (kAXWindowRole as String),
              stringAttribute(win, kAXSubroleAttribute as CFString) == (kAXStandardWindowSubrole as String),
              let title = stringAttribute(win, kAXTitleAttribute as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return (win, title)
    }

    private static func isTrustedWindowEditor(bundleIdentifier: String?) -> Bool {
        bundleIdentifier == "com.sublimetext.4"
    }

    private static func isAllowedWindowFallbackCandidate(_ element: AXUIElement, window: AXUIElement) -> Bool {
        if CFEqual(element, window) { return true }
        return stringAttribute(element, kAXRoleAttribute as CFString) == (kAXGroupRole as String)
    }

    private static func isEditableElement(_ element: AXUIElement, role: String?) -> Bool {
        // AXEditable이 명시적으로 true이면 역할 이름만 보고 비편집이라고 단정하지 않는다.
        var editableRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editableRef) == .success,
           let editable = editableRef as? Bool, editable {
            return true
        }
        if let role, nonEditableRoles.contains(role) { return false }
        if let role, textRoles.contains(role) { return true }
        return selectedTextSettable(element)
            || attributeSettable(element, kAXSelectedTextRangeAttribute as CFString)
    }

    private static func captureOwn() -> DictationTarget {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard NSApp.isActive, let window = NSApp.keyWindow, let r = window.firstResponder, !(r is NSWindow),
              r is NSTextInputClient else { return copyOnly(pid: ownPID) }
        if let tv = r as? NSTextView, !tv.isEditable { return copyOnly(pid: ownPID) }
        var secure = false
        if let tv = r as? NSTextView {
            if let field = tv.delegate as? NSTextField, field is NSSecureTextField || field.cell is NSSecureTextFieldCell { secure = true }
        }
        if secure { return copyOnly(pid: ownPID, isSecure: true) }
        return DictationTarget(pid: ownPID, element: nil, responder: r,
                               window: nil, windowTitle: nil, windowNumber: window.windowNumber, isSecure: false, isNonEditable: false,
                               blocksPaste: false, focusElements: [])
    }

    /// copyOnly 붙여넣기 경로에서 시작 시점과 직전 시점의 식별 가능한 포커스 요소가 동일한지 확인한다.
    /// 시작 시점에 포커스 요소가 식별되지 않았다면(AX 불완전) 같은 창 조건에 맡긴다.
    func matchesPasteFocus(_ current: DictationTarget) -> Bool {
        if focusElements.isEmpty { return true }
        guard !current.focusElements.isEmpty else { return false }
        return focusElements.count == current.focusElements.count
            && focusElements.allSatisfy { orig in current.focusElements.contains { CFEqual(orig, $0) } }
    }

    func matches(_ other: DictationTarget) -> Bool {
        guard pid == other.pid, !isCopyOnly, !other.isCopyOnly, !isSecure, !other.isSecure else { return false }
        if let a = element, let b = other.element { return CFEqual(a, b) }
        if element == nil, other.element == nil {
            if let a = responder, let b = other.responder {
                return a === b && windowNumber == other.windowNumber
            }
            if let w1 = window, let w2 = other.window,
               let t1 = windowTitle, let t2 = other.windowTitle, !t1.isEmpty {
                return CFEqual(w1, w2) && t1 == t2
            }
        }
        return false
    }

    private static func selectedTextSettable(_ element: AXUIElement) -> Bool {
        attributeSettable(element, kAXSelectedTextAttribute as CFString)
    }

    private static func attributeSettable(_ element: AXUIElement, _ attr: CFString) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attr, &settable) == .success else { return false }
        return settable.boolValue
    }

    /// 1순위: AX 선택 텍스트 교체(클립보드 미사용). 2순위: 우리 앱 입력 클라이언트. 3순위: 대상 PID 로 보내는 유니코드 키 이벤트.
    func deliver(_ text: String) -> Bool {
        if let element {
            // Codex 앱의 입력창은 AXSelectedText 쓰기에 성공을 반환해도 값이 바뀌지 않을 수 있어 유니코드 키 이벤트로 직접 입력한다.
            if let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
               bundleID == "com.openai.codex" {
                return postUnicode(text)
            }
            if Self.selectedTextSettable(element),
               AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
                return true
            }
        } else if let client = responder as? NSTextInputClient {
            client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        return postUnicode(text)
    }

    /// 클립보드를 건드리지 않고, 대상 프로세스에만 유니코드 키 이벤트를 보낸다(이벤트당 최대 16 UTF-16 단위, 글자 경계 유지).
    private func postUnicode(_ text: String) -> Bool {
        guard let src = CGEventSource(stateID: .combinedSessionState) else { return false }
        var posted = false
        // 합성된 글자(Character) 하나당 키 이벤트 한 쌍. 여러 UTF-16 단위/문장부호도 그대로 유지한다.
        for ch in text {
            let units = Array(String(ch).utf16)
            guard !units.isEmpty,
                  let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { return false }
            for e in [down, up] {
                e.flags = []
                units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            }
            down.postToPid(pid)
            up.postToPid(pid)
            posted = true
        }
        return posted
    }
}

// MARK: - 상태 패널 (비활성, 클릭 통과)

@MainActor
private final class DictationHUD: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView()
    private let previewLabel = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 360, height: 40),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 360, height: 40))
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 20
        effect.layer?.masksToBounds = true
        contentView = effect

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.frame = NSRect(x: 16, y: 15, width: 10, height: 10)
        effect.addSubview(dot)

        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.frame = NSRect(x: 34, y: 10, width: 316, height: 20)
        effect.addSubview(label)

        previewLabel.font = .systemFont(ofSize: 15)
        previewLabel.maximumNumberOfLines = 3
        previewLabel.isSelectable = false
        previewLabel.isHidden = true
        effect.addSubview(previewLabel)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// preview 가 있으면 상태 줄 아래에 최근에 말한 부분을 최대 세 줄로 보여 준다. 키 창이 되지 않아 입력 위치는 그대로다.
    func show(text: String, dotColor: NSColor, preview: String = "") {
        label.stringValue = text
        dot.layer?.backgroundColor = dotColor.cgColor
        let hasPreview = !preview.isEmpty
        previewLabel.isHidden = !hasPreview
        previewLabel.stringValue = preview.count > 90 ? "…" + String(preview.suffix(90)) : preview
        let natural = min(max(label.attributedStringValue.size().width + 56, 200), 640)
        let width: CGFloat = hasPreview ? 560 : natural
        let height: CGFloat = hasPreview ? 112 : 40
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        setFrame(NSRect(x: frame.midX - width / 2, y: frame.maxY - 40 - height, width: width, height: height), display: false)
        contentView?.frame = NSRect(x: 0, y: 0, width: width, height: height)
        dot.frame = NSRect(x: 16, y: height - 25, width: 10, height: 10)
        label.frame = NSRect(x: 34, y: height - 30, width: width - 50, height: 20)
        previewLabel.frame = NSRect(x: 34, y: 12, width: width - 50, height: 64)
        orderFrontRegardless()
    }
}

// MARK: - 모델 다운로더 (정확한 크기 + 스트리밍 상한 + SHA-256)

private final class ModelDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error {
        case cancelled, network, tooLarge, badResponse, hashMismatch, disk, occupied

        var koreanMessage: String {
            switch self {
            case .cancelled: return "내려받기를 취소했습니다."
            case .network: return "네트워크 오류로 모델을 내려받지 못했습니다. 연결을 확인한 뒤 다시 시도해 주세요."
            case .tooLarge: return "모델 크기가 예상과 달랐거나 저장 한도(1GB)를 넘을 수 있어 중단했습니다."
            case .badResponse: return "모델 서버 응답이 올바르지 않습니다."
            case .hashMismatch: return "내려받은 모델의 SHA-256 검증에 실패해 폐기했습니다."
            case .disk: return "모델을 저장하지 못했습니다. 저장 공간을 확인해 주세요."
            case .occupied: return "같은 이름의 다른 파일이 있어 덮어쓰지 않고 중단했습니다."
            }
        }
    }

    private let model: HandyDictationModel
    private let limit: Int64          // 이 내려받기가 쓸 수 있는 최대 바이트(모델 크기와 남은 저장 한도 중 작은 값)
    private let directory: URL
    private let progress: @Sendable (Int) -> Void
    private let completion: @Sendable (Result<Void, Failure>) -> Void

    private var session: URLSession?
    private var handle: FileHandle?
    private var partURL: URL?
    private var hasher = SHA256()
    private var received: Int64 = 0
    private var total: Int64 = 0
    private var lastPercent = -1
    private var failure: Failure?
    private var finished = false
    private let lock = NSLock()
    private var cancelled = false
    private var committed = false    // 게시(publish)가 끝난 뒤에는 취소할 수 없다(lock 보호)

    init(model: HandyDictationModel, limit: Int64, directory: URL,
         progress: @escaping @Sendable (Int) -> Void,
         completion: @escaping @Sendable (Result<Void, Failure>) -> Void) {
        self.model = model; self.limit = limit; self.directory = directory
        self.progress = progress; self.completion = completion
    }

    func start() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        var req = URLRequest(url: model.downloadURL)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        session?.dataTask(with: req).resume()
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        session?.invalidateAndCancel()
    }

    /// UI 취소용. 이미 게시가 확정됐다면 취소하지 않고 false 를 돌려준다.
    func cancelIfPossible() -> Bool {
        lock.lock()
        if committed { lock.unlock(); return false }
        cancelled = true
        lock.unlock()
        session?.invalidateAndCancel()
        return true
    }

    // 리디렉션은 https 만 허용
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            failure = .badResponse; completionHandler(.cancel); return
        }
        let len = http.expectedContentLength
        // 길이를 알리는 응답은 기대 크기와 정확히 같아야 하고, 한도를 넘으면 한 바이트도 쓰기 전에 중단한다.
        if len > limit || (len > 0 && len != model.byteCount) { failure = .tooLarge; completionHandler(.cancel); return }
        total = len > 0 ? len : 0
        // 최종 위치 밖(임시 .part)에 O_EXCL|O_NOFOLLOW 로 만들고 검증 후에만 게시한다.
        let part = directory.appendingPathComponent(".\(model.fileName).\(UUID().uuidString).part")
        let fd = open(part.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { failure = .disk; completionHandler(.cancel); return }
        partURL = part
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if received + Int64(data.count) > limit { // 한도를 넘기는 조각은 쓰기 전에 차단
            failure = .tooLarge; dataTask.cancel(); return
        }
        received += Int64(data.count)
        hasher.update(data: data)
        do { try handle?.write(contentsOf: data) } catch { failure = .disk; dataTask.cancel(); return }
        if total > 0 {
            let p = Int(received * 100 / total)
            lock.lock(); let c = cancelled; lock.unlock()
            if p != lastPercent, !c { lastPercent = p; progress(min(p, 99)) }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !finished else { return }
        finished = true
        try? handle?.close(); handle = nil
        session.finishTasksAndInvalidate()

        func fail(_ f: Failure) {
            if let p = partURL { try? FileManager.default.removeItem(at: p) }
            completion(.failure(f))
        }
        lock.lock(); let wasCancelled = cancelled; lock.unlock()
        if wasCancelled { return fail(.cancelled) }
        if let f = failure { return fail(f) }
        if error != nil { return fail(.network) }
        guard received == model.byteCount, total == 0 || received == total else { return fail(.badResponse) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == model.sha256 else { return fail(.hashMismatch) }
        guard let part = partURL else { return fail(.disk) }
        // 취소 확인과 게시를 같은 잠금 안에서 해, 취소된 내려받기가 모델 파일을 건드리지 못하게 한다. 기존 파일은 덮어쓰지 않는다.
        lock.lock()
        if cancelled { lock.unlock(); return fail(.cancelled) }
        let published = HandyDictationModelStorage.publish(part: part, as: model)
        if published { committed = true }
        lock.unlock()
        guard published else { return fail(.occupied) }
        completion(.success(()))
    }
}

private extension Error {
    var koreanMessage: String {
        (self as? ModelDownloader.Failure)?.koreanMessage ?? "모델을 내려받지 못했습니다."
    }
}
