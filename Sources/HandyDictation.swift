import AppKit
import ApplicationServices
import AVFoundation
import Carbon.HIToolbox
import CryptoKit

/// 시스템 전체 오프라인 받아쓰기 컨트롤러.
/// - 선택 기능(기본 꺼짐). 켜면 단독 🌐/Fn 키를 두 번 탭(누름·뗌 ×2)해 녹음을 시작하고, 다시 두 번 탭하면 끝내고 받아쓴다.
/// - 인식은 앱 번들의 Contents/Helpers/whisper-cli 와 다국어 small 모델(ggml-small.bin) 하나만 사용한다. 온라인 인식 없음.
/// - 모델은 켤 때 사용자 확인 후 한 번만 내려받고(SHA-256 검증), 이후에는 네트워크 없이 동작한다.
/// - 입력된 글자는 읽지 않는다. 키 이벤트는 제스처 무효화 용도로만 쓰고 characters 는 접근하지 않는다.
/// - 모든 비동기 결과(권한 콜백·내려받기·변환·정리)는 고유 토큰(세대)에 묶여, 끄기/중지로 무효화된 뒤에는 아무 영향도 주지 못한다.
@MainActor
final class HandyDictationController: NSObject {
    static let shared = HandyDictationController()

    // MARK: - 상수

    static let modelURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.bin")!
    static let modelFileName = "ggml-small.bin"
    static let modelSHA256 = "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b"
    /// 허용하는 최대 총 크기(바이트). 스트리밍 중 초과하면 즉시 중단하고 저장하지 않는다.
    static let maxModelBytes: Int64 = 1_000_000_000
    private static let approxModelMB = 488

    private let enabledKey = "HandyDictationEnabled"
    private let verifiedKey = "HandyDictationModelVerified" // "크기:수정시각" 표식
    private let fnKeyCode: UInt16 = 63
    private let maxTapDuration: TimeInterval = 0.45
    private let maxTapInterval: TimeInterval = 0.45
    private let maxRecordingSeconds: TimeInterval = 300
    private let minRecordingSeconds: TimeInterval = 0.6
    private let transcribeTimeout: TimeInterval = 180

    private static let globeHelp = """
        한툴 받아쓰기는 🌐(Fn) 키를 두 번 탭해 시작·종료합니다. macOS가 같은 키에 동작을 걸어 두었다면 겹칠 수 있습니다.

        • 시스템 설정 › 키보드 › '🌐 키를 눌러서'(이모지/입력 소스 전환/받아쓰기)를 '아무것도 안 함'으로 두면 가장 깔끔합니다.
        • 시스템 설정 › 키보드 › 받아쓰기 단축키가 '🌐 두 번 누르기'(또는 Fn 두 번)라면 다른 단축키로 바꾸거나 끄세요.

        한툴은 이 시스템 설정을 바꾸지 않습니다.
        """

    // MARK: - 상태

    enum State: Equatable {
        case off
        case idle
        case downloading(percent: Int)
        case recording
        case transcribing
    }

    private(set) var state: State = .off {
        didSet { if state != oldValue { updateHUD() } }
    }
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: enabledKey) }
    private(set) var lastTranscript: String?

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
        let target: DictationTarget
        var job: WhisperJob?
    }
    private var session: Session?

    private var recorder: AVAudioRecorder?
    private var recordingStart: Date?
    private var recordingTimer: Timer?

    private var downloader: ModelDownloader?
    private var hud: DictationHUD?
    private var hudHideWork: DispatchWorkItem?

    private func newToken() -> UInt64 {
        tokenCounter &+= 1
        if tokenCounter == 0 { tokenCounter = 1 }
        return tokenCounter
    }

    private func setEnabled(_ on: Bool) { UserDefaults.standard.set(on, forKey: enabledKey) }

    // MARK: - 수명 주기

    func start() {
        guard !started else { return }
        started = true
        guard isEnabled else { state = .off; return }

        // 시작 시점에 실제 권한·모델을 확인한다. 하나라도 빠지면 켜진 척하지 않고 끈 뒤 이유를 알린다.
        func fail(_ message: String) {
            setEnabled(false); state = .off
            flash(message, isError: true)
        }
        guard Self.accessibilityReady() else {
            fail("손쉬운 사용 권한이 없어 받아쓰기를 껐습니다. 시스템 설정에서 한툴을 허용한 뒤 메뉴에서 다시 켜 주세요."); return
        }
        guard helperURL != nil, modelIsReady() else {
            fail("음성 인식 모델/도우미를 찾지 못해 받아쓰기를 껐습니다. 메뉴에서 다시 켜 주세요."); return
        }
        installMonitors()
        state = .idle
        if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
            flash("받아쓰기 켜짐 — 마이크 권한이 꺼져 있습니다. 시스템 설정 › 마이크를 확인해 주세요.", isError: true)
        } else if Self.globeMayConflict {
            flash("받아쓰기 켜짐 — 🌐 키가 다른 동작과 겹칠 수 있습니다(시스템 설정 › 키보드).", isError: true)
        } else {
            flash("받아쓰기 켜짐 — 🌐(Fn)를 두 번 눌러 시작하세요.", isError: false)
        }
    }

    func stop() {
        setupToken = 0
        downloader?.cancel(); downloader = nil
        cancelSession()
        removeMonitors()
        hud?.orderOut(nil)
        started = false
        state = .off
    }

    /// 메뉴에서 호출. 켜기는 권한·모델 준비를 포함하고, 끄기는 즉시 모든 감시와 진행 중 작업을 무효화한다.
    func toggleEnabled() {
        var downloading = false
        if case .downloading = state { downloading = true }
        if setupToken != 0 || downloading {
            cancelSetup()
            flash(downloading ? "모델 내려받기를 취소했습니다." : "받아쓰기 켜기를 취소했습니다.", isError: false)
            return
        }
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

    private func cancelSetup() {
        setupToken = 0
        downloader?.cancel(); downloader = nil
        setEnabled(false)
        state = .off
    }

    /// 메뉴 항목 제목
    var menuTitle: String {
        switch state {
        case .off, .idle: return "오프라인 받아쓰기"
        case .downloading(let p): return "받아쓰기 모델 내려받는 중… \(p)% (클릭하면 취소)"
        case .recording: return "받아쓰기 녹음 중…"
        case .transcribing: return "받아쓰기 변환 중…"
        }
    }

    var menuIsOn: Bool { isEnabled }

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
        let err = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &value)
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
        guard helperURL != nil else {
            alert("받아쓰기 도우미를 찾을 수 없습니다", "앱 안에 whisper-cli 도우미가 없습니다. 앱을 다시 설치해 주세요.")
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
        if modelIsReady() {
            finishEnable(token)
            return
        }
        let a = NSAlert()
        a.messageText = "음성 인식 모델을 내려받을까요?"
        a.informativeText = "오프라인 받아쓰기를 위해 다국어 Whisper small 모델(약 \(Self.approxModelMB)MB)을 Hugging Face에서 한 번만 내려받습니다. 내려받은 뒤에는 인터넷 없이 동작하며 음성은 Mac 밖으로 나가지 않습니다."
        a.addButton(withTitle: "내려받기")
        a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else {
            if setupToken == token { setupToken = 0; state = .off }
            return
        }
        guard setupToken == token else { return }
        startDownload(token)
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

    private var modelDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("HanTool/HandyDictation", isDirectory: true)
    }
    private var modelPath: URL { modelDirectory.appendingPathComponent(Self.modelFileName) }

    private var helperURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/whisper-cli")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private func modelStamp() -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: modelPath.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        return "\(size):\(Int(mtime.timeIntervalSince1970))"
    }

    /// 파일이 있고 크기 상한 이내이며, 검증 표식이 맞거나 SHA-256이 일치하면 true.
    private func modelIsReady() -> Bool {
        guard let stamp = modelStamp() else { return false }
        let size = Int64(stamp.split(separator: ":")[0]) ?? Int64.max
        guard size > 0, size <= Self.maxModelBytes else { return false }
        if UserDefaults.standard.string(forKey: verifiedKey) == stamp { return true }
        guard let digest = ModelDownloader.sha256(of: modelPath), digest == Self.modelSHA256 else {
            try? FileManager.default.removeItem(at: modelPath)
            UserDefaults.standard.removeObject(forKey: verifiedKey)
            return false
        }
        UserDefaults.standard.set(stamp, forKey: verifiedKey)
        return true
    }

    private func startDownload(_ token: UInt64) {
        try? FileManager.default.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        let dl = ModelDownloader(
            url: Self.modelURL, maxBytes: Self.maxModelBytes, expectedSHA256: Self.modelSHA256,
            directory: modelDirectory, finalURL: modelPath,
            progress: { [weak self] p in
                Task { @MainActor in
                    guard let self, self.setupToken == token else { return }
                    self.state = .downloading(percent: p)
                }
            },
            completion: { [weak self] result in
                Task { @MainActor in
                    // 무효화된(취소·끄기) 내려받기의 결과는 상태·활성화·파일에 어떤 영향도 주지 않는다.
                    guard let self, self.setupToken == token else { return }
                    self.downloader = nil
                    switch result {
                    case .success:
                        UserDefaults.standard.removeObject(forKey: self.verifiedKey)
                        if self.modelIsReady() { self.finishEnable(token) }
                        else { self.setupToken = 0; self.state = .off; self.flash("모델 검증에 실패했습니다. 다시 시도해 주세요.", isError: true) }
                    case .failure(let err):
                        self.setupToken = 0
                        self.state = .off
                        if case ModelDownloader.Failure.cancelled = err { return }
                        self.flash(err.koreanMessage, isError: true)
                    }
                }
            })
        downloader = dl
        state = .downloading(percent: 0)
        dl.start()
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
            self?.phase = .idle; return e
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] _ in
            self?.phase = .idle
        }) { monitors.append(m) }
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let m = NSEvent.addLocalMonitorForEvents(matching: mouse, handler: { [weak self] e in
            self?.phase = .idle; return e
        }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mouse, handler: { [weak self] _ in
            self?.phase = .idle
        }) { monitors.append(m) }
    }

    private func removeMonitors() {
        monitors.forEach { NSEvent.removeMonitor($0) }
        monitors.removeAll()
        phase = .idle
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
                if n >= 2 { phase = .idle; gestureCompleted() } else { phase = .released(ts, taps: n) }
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
        case .transcribing: flash("변환 중입니다. 잠시만 기다려 주세요.", isError: false)
        default: break
        }
    }

    // MARK: - 녹음

    private func beginRecording() {
        guard Self.accessibilityReady() else {
            let opts = ["AXTrustedCheckOptionPrompt" as CFString: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            flash("손쉬운 사용 권한이 필요합니다. 시스템 설정에서 한툴을 허용해 주세요.", isError: true); return
        }
        if IsSecureEventInputEnabled() {
            flash("보안 입력 중에는 받아쓰기를 시작할 수 없습니다.", isError: true); return
        }
        guard let t = DictationTarget.capture() else {
            flash("입력할 수 있는 위치를 찾지 못했습니다. 글자를 입력할 칸을 선택해 주세요.", isError: true); return
        }
        if t.isSecure {
            flash("비밀번호 칸에는 받아쓰기를 사용할 수 없습니다.", isError: true); return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            flash("마이크 권한이 꺼져 있습니다. 시스템 설정 › 개인정보 보호 및 보안 › 마이크를 확인해 주세요.", isError: true); return
        }
        guard modelIsReady(), helperURL != nil else {
            setEnabled(false); removeMonitors(); state = .off
            flash("음성 인식 모델이 없습니다. 메뉴에서 받아쓰기를 다시 켜 모델을 내려받아 주세요.", isError: true)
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
            session = Session(token: token, dir: dir, wav: url, target: t, job: nil)
            state = .recording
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

    /// 현재 세션을 무효화하고, 그 세션이 만든 임시 폴더·녹음기·변환 프로세스만 정리한다.
    private func cancelSession() {
        recordingTimer?.invalidate(); recordingTimer = nil
        recorder?.stop(); recorder = nil
        recordingStart = nil
        if let s = session {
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
        if duration < minRecordingSeconds {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("녹음이 너무 짧습니다.", isError: true); return
        }
        state = .transcribing
        transcribe(s)
    }

    // MARK: - 변환 (오프라인 whisper-cli)

    private func transcribe(_ s: Session) {
        guard let helper = helperURL else {
            cancelSession(); state = isEnabled ? .idle : .off
            flash("받아쓰기 도우미를 찾을 수 없습니다.", isError: true); return
        }
        let model = modelPath
        let timeout = transcribeTimeout
        let threads = max(2, min(8, ProcessInfo.processInfo.activeProcessorCount - 1))
        let job = WhisperJob()
        session?.job = job
        let token = s.token, dir = s.dir, wav = s.wav

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var result = HandyDictationController.runWhisper(job: job, helper: helper, model: model, wav: wav,
                                                             threads: threads, noGPU: false, timeout: timeout)
            if case .failure(.exitCode) = result, !job.isCancelled {
                result = HandyDictationController.runWhisper(job: job, helper: helper, model: model, wav: wav,
                                                             threads: threads, noGPU: true, timeout: timeout)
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

    private nonisolated static func runWhisper(job: WhisperJob, helper: URL, model: URL, wav: URL, threads: Int,
                                               noGPU: Bool, timeout: TimeInterval) -> Result<String, WhisperFailure> {
        if job.isCancelled { return .failure(.cancelled) }
        let p = Process()
        p.executableURL = helper
        var args = ["-m", model.path, "-f", wav.path, "-l", "auto", "-nt", "-np", "-t", String(threads)]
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
        guard Self.accessibilityReady() else {
            flash("손쉬운 사용 권한이 없어 입력하지 못했습니다. \(copyHint)", isError: true); return
        }
        // 전달 시점의 보안 입력 재확인
        if IsSecureEventInputEnabled() {
            flash("보안 입력 중이라 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        guard let now = DictationTarget.capture(), now.matches(original), !now.isSecure else {
            flash("입력 위치가 바뀌어 입력하지 않았습니다. \(copyHint)", isError: true); return
        }
        // 사용자가 보조키를 누르고 있으면 끼어들지 않는다.
        if !NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            flash("키를 누른 상태라 입력하지 않았습니다. 다시 시도해 주세요.", isError: true); return
        }
        if now.deliver(text) {
            flash("입력했습니다.", isError: false)
        } else {
            flash("입력하지 못했습니다. \(copyHint)", isError: true)
        }
    }

    // MARK: - 표시(비활성 패널)

    private func updateHUD() {
        switch state {
        case .recording: showHUD("녹음 중 — 🌐(Fn)를 두 번 눌러 끝내기", color: .systemRed, sticky: true)
        case .transcribing: showHUD("글자로 바꾸는 중…", color: .systemBlue, sticky: true)
        case .downloading(let p): showHUD("모델 내려받는 중 \(p)%", color: .systemBlue, sticky: true)
        case .idle, .off:
            hudHideWork?.cancel()
            hud?.orderOut(nil)
        }
    }

    private func flash(_ message: String, isError: Bool) {
        showHUD(message, color: isError ? .systemOrange : .systemGreen, sticky: false)
    }

    private func showHUD(_ text: String, color: NSColor, sticky: Bool) {
        hudHideWork?.cancel()
        if hud == nil { hud = DictationHUD() }
        hud?.show(text: text, dotColor: color)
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
    let element: AXUIElement?        // 다른 앱
    weak var responder: NSResponder? // 우리 앱
    let windowNumber: Int
    let isSecure: Bool

    private static let textRoles: Set<String> = [
        kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String, "AXSearchField",
    ]

    static func capture() -> DictationTarget? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.processIdentifier == ownPID { return captureOwn() }

        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.5)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        let element = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.5)

        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == app.processIdentifier else { return nil }

        var role: CFTypeRef?
        var sub: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &sub)
        let secure = (sub as? String) == (kAXSecureTextFieldSubrole as String)

        // 입력 가능한 요소인지: 역할이 텍스트 계열이거나, 선택 텍스트가 쓰기 가능하거나, 선택 범위 속성이 있다(값은 읽지 않음).
        var isText = Self.textRoles.contains((role as? String) ?? "")
        if !isText { isText = Self.selectedTextSettable(element) }
        if !isText {
            var names: CFArray?
            if AXUIElementCopyAttributeNames(element, &names) == .success,
               let list = names as? [String], list.contains(kAXSelectedTextRangeAttribute as String) { isText = true }
        }
        guard isText else { return nil }
        return DictationTarget(pid: app.processIdentifier, element: element, responder: nil, windowNumber: 0, isSecure: secure)
    }

    private static func captureOwn() -> DictationTarget? {
        guard NSApp.isActive, let window = NSApp.keyWindow, let r = window.firstResponder, !(r is NSWindow),
              r is NSTextInputClient else { return nil }
        if let tv = r as? NSTextView, !tv.isEditable { return nil }
        var secure = false
        if let tv = r as? NSTextView {
            if let field = tv.delegate as? NSTextField, field is NSSecureTextField || field.cell is NSSecureTextFieldCell { secure = true }
        }
        return DictationTarget(pid: ProcessInfo.processInfo.processIdentifier, element: nil, responder: r,
                               windowNumber: window.windowNumber, isSecure: secure)
    }

    func matches(_ other: DictationTarget) -> Bool {
        guard pid == other.pid else { return false }
        if let a = element, let b = other.element { return CFEqual(a, b) }
        if element == nil, other.element == nil, let a = responder, let b = other.responder {
            return a === b && windowNumber == other.windowNumber
        }
        return false
    }

    private static func selectedTextSettable(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success else { return false }
        return settable.boolValue
    }

    /// 1순위: AX 선택 텍스트 교체(클립보드 미사용). 2순위: 우리 앱 입력 클라이언트. 3순위: 대상 PID 로 보내는 유니코드 키 이벤트.
    func deliver(_ text: String) -> Bool {
        if let element {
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
        guard let src = CGEventSource(stateID: .privateState) else { return false }
        var chunk: [UniChar] = []
        var chunks: [[UniChar]] = []
        for ch in text {
            let units = Array(String(ch).utf16)
            if chunk.count + units.count > 16, !chunk.isEmpty { chunks.append(chunk); chunk = [] }
            chunk.append(contentsOf: units)
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        for units in chunks {
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { return false }
            for e in [down, up] {
                e.flags = []
                units.withUnsafeBufferPointer { e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            }
            down.postToPid(pid)
            up.postToPid(pid)
        }
        return !chunks.isEmpty
    }
}

// MARK: - 상태 패널 (비활성, 클릭 통과)

@MainActor
private final class DictationHUD: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView()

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
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(text: String, dotColor: NSColor) {
        label.stringValue = text
        dot.layer?.backgroundColor = dotColor.cgColor
        let width = min(max(label.attributedStringValue.size().width + 56, 200), 640)
        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        setFrame(NSRect(x: frame.midX - width / 2, y: frame.maxY - 80, width: width, height: 40), display: false)
        contentView?.frame = NSRect(x: 0, y: 0, width: width, height: 40)
        label.frame = NSRect(x: 34, y: 10, width: width - 50, height: 20)
        orderFrontRegardless()
    }
}

// MARK: - 모델 다운로더 (스트리밍 상한 + SHA-256)

private final class ModelDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Error {
        case cancelled, network, tooLarge, badResponse, hashMismatch, disk

        var koreanMessage: String {
            switch self {
            case .cancelled: return "내려받기를 취소했습니다."
            case .network: return "네트워크 오류로 모델을 내려받지 못했습니다. 연결을 확인하고 다시 켜 주세요."
            case .tooLarge: return "모델 크기가 허용 한도(1GB)를 넘어 중단했습니다."
            case .badResponse: return "모델 서버 응답이 올바르지 않습니다."
            case .hashMismatch: return "내려받은 모델의 SHA-256 검증에 실패해 폐기했습니다."
            case .disk: return "모델을 저장하지 못했습니다. 저장 공간을 확인해 주세요."
            }
        }
    }

    private let url: URL
    private let maxBytes: Int64
    private let expected: String
    private let directory: URL
    private let finalURL: URL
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

    init(url: URL, maxBytes: Int64, expectedSHA256: String, directory: URL, finalURL: URL,
         progress: @escaping @Sendable (Int) -> Void,
         completion: @escaping @Sendable (Result<Void, Failure>) -> Void) {
        self.url = url; self.maxBytes = maxBytes; self.expected = expectedSHA256
        self.directory = directory; self.finalURL = finalURL
        self.progress = progress; self.completion = completion
    }

    func start() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        var req = URLRequest(url: url)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        session?.dataTask(with: req).resume()
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        session?.invalidateAndCancel()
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
        if len > maxBytes { failure = .tooLarge; completionHandler(.cancel); return }
        total = len > 0 ? len : 0
        // 최종 위치 밖(임시 .part)에 쓰고 검증 후에만 옮긴다.
        let part = directory.appendingPathComponent(".ggml-small.bin.\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: part.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let h = try? FileHandle(forWritingTo: part) else {
            failure = .disk; completionHandler(.cancel); return
        }
        partURL = part; handle = h
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        received += Int64(data.count)
        if received > maxBytes { // 저장 전에 스트리밍 중 즉시 차단
            failure = .tooLarge; dataTask.cancel(); return
        }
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
        guard received > 0, received <= maxBytes, total == 0 || received == total else { return fail(.badResponse) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected else { return fail(.hashMismatch) }
        guard let part = partURL else { return fail(.disk) }
        // 취소 확인과 이동을 같은 잠금 안에서 해, 취소된 내려받기가 기존/새 모델 파일을 건드리지 못하게 한다.
        lock.lock()
        if cancelled { lock.unlock(); return fail(.cancelled) }
        do {
            try? FileManager.default.removeItem(at: finalURL)
            try FileManager.default.moveItem(at: part, to: finalURL)
        } catch { lock.unlock(); return fail(.disk) }
        lock.unlock()
        completion(.success(()))
    }

    /// 파일 SHA-256(64KB 청크)
    static func sha256(of url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? h.read(upToCount: 1 << 20)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

private extension Error {
    var koreanMessage: String {
        (self as? ModelDownloader.Failure)?.koreanMessage ?? "모델을 내려받지 못했습니다."
    }
}
