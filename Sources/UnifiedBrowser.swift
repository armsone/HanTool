import AppKit
import Combine
import Foundation
import SwiftUI
import HTTHTDCore
import HTTThemeCore

/// HTT 루트 호스트와 HTTHTDCore 모듈 간의 단일 창·통합 사이드바·도구 라우팅 브리지.
@MainActor
public final class UnifiedBrowserManager {
    public static let shared = UnifiedBrowserManager()

    private var isUpdatingFromModule = false
    private var isUpdatingFromHost = false
    private var isInitialized = false
    private var hasRequestedAccountThemeRefresh = false
    private var hostedToolCancellable: AnyCancellable?

    private init() {}

    /// 브라우저 작업 공간 및 HTDHostExport 초기화 전 오프라인 마이그레이션과 레거시 프로세스 부재를 확인한다.
    public func ensureReady() -> Bool {
        if !isInitialized {
            let result = BrowserDataMigration.performMigrationIfNeeded()
            switch result {
            case .alreadyDone, .freshInstall, .migrated:
                break
            case .blockedLegacyRunning:
                return false
            case .failed(let reason):
                let alert = NSAlert()
                alert.messageText = "브라우저 자료를 옮기지 못했습니다"
                alert.informativeText = "기존 원본 자료는 안전하게 보존되어 있습니다. 아래 원인을 해결한 후 다시 시도해 주세요.\n\n원인: \(reason)"
                alert.alertStyle = .warning
                alert.addButton(withTitle: "확인")
                alert.runModal()
                return false
            }
            if BrowserDataMigration.isLegacyAppRunning() {
                BrowserDataMigration.showLegacyRunningAlert()
                return false
            }
            isInitialized = true
            subscribeToHostedToolChanges()
            if TorrentResumeStore.hasPendingEntries() {
                _ = HTDHostExport.shared
            }
        }
        if !hasRequestedAccountThemeRefresh {
            hasRequestedAccountThemeRefresh = true
            // 브라우저 구성(AppModel)이 만들어진 다음 차례에 계정 테마를 읽는다.
            DispatchQueue.main.async { HTTThemeCenter.shared.requestAccountRefresh() }
        }
        return true
    }

    /// 백그라운드 시작 시 토렌트 감시 폴더가 켜져 있거나 이어받을 토렌트 작업이 있고 무프롬프트 준비가 끝난 경우 모듈을 초기화한다.
    public func restoreTorrentWatchFolderIfEnabled() {
        guard !isInitialized else { return }
        guard TorrentWatchFolderManager.isSavedWatchFolderEnabled() || TorrentResumeStore.hasPendingEntries() else { return }
        guard BrowserDataMigration.isReadyWithoutPrompt else { return }
        isInitialized = true
        subscribeToHostedToolChanges()
        _ = HTDHostExport.shared
    }

    /// 전역 단축키가 주소창 명령을 읽고 실행할 모듈. 자료 준비가 프롬프트 없이 끝나지 않으면 nil.
    func addressCommandHost() -> HTDHostExport? {
        if !isInitialized {
            guard BrowserDataMigration.isReadyWithoutPrompt else { return nil }
            isInitialized = true
            subscribeToHostedToolChanges()
        }
        return HTDHostExport.shared
    }

    /// 모듈이 소유한 캐시된 단일 컨트롤러(내부에 통합 바깥 사이드바 + 브라우저/Planner + 주입된 단일 불투명 toolView 포함)를 반환한다.
    public func makeMainBrowserViewController(toolView: AnyView) -> NSViewController? {
        guard ensureReady() else { return nil }
        installHostHooks()
        return HTDHostExport.shared.makeMainBrowserViewController(toolView: toolView) { [weak self] toolID in
            self?.handleToolSelectedFromModule(toolID)
        }
    }

    /// 모듈이 호스트 기능(번역 단추·설정 화면·단축키 동기화·OCR·화면 번역)을 부를 연결. 주 창을 만들 때와 주 창 없이 추가 브라우저 창을
    /// 먼저 열 때 모두 필요하며, 같은 값을 다시 넣어도 무해하다.
    private func installHostHooks() {
        HTDHostExport.shared.hostedTranslationControl = { id in
            guard id == "mail" || id == "screen" else { return nil }
            return AnyView(HostedTranslationToolbarButton(context: id))
        }
        HTDHostExport.shared.hostedMailHeaderActions = {
            AnyView(MailHeaderActions())
        }
        HTDHostExport.shared.hostedFeatureSettings = { key in
            if key == "shortcuts" { return AnyView(HostShortcutsView()) }
            if key == "trackpadGesture" { return AnyView(HostTrackpadGestureView()) }
            guard key == "browser" else { return nil }
            return AnyView(AISettingsView(scope: .browser, isEmbedded: true))
        }
        HTDHostExport.shared.hostedShortcutSettings = (
            read: {
                ["shortcut.browser": BrowserDoubleTapShortcut.shared.browserModifier.rawValue,
                 "shortcut.assistant": BrowserDoubleTapShortcut.shared.assistantModifier.rawValue]
            },
            write: { values in
                let shortcut = BrowserDoubleTapShortcut.shared
                if let value = values["shortcut.browser"].flatMap(BrowserDoubleTapModifier.init(rawValue:)), value != shortcut.browserModifier {
                    shortcut.browserModifier = value
                }
                if let value = values["shortcut.assistant"].flatMap(BrowserDoubleTapModifier.init(rawValue:)), value != shortcut.assistantModifier {
                    shortcut.assistantModifier = value
                }
            })
        HTDHostExport.shared.hostedSettingsSyncApply = { keys in
            let defaults = UserDefaults.standard
            if keys.contains("inputMate.preferences") {
                guard let data = defaults.data(forKey: "TrackpadGuard.preferences.v1"),
                      let preferences = try? JSONDecoder().decode(GuardPreferences.self, from: data) else { return false }
                InputMateCoordinator.shared.settings.preferences = preferences
            }
            if keys.contains("inputMate.rulesEnabled") || keys.contains("inputMate.appLanguageRules") {
                guard let data = defaults.data(forKey: "TrackpadGuard.appInputLanguageRules.v1"),
                      let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let enabled = raw["isEnabled"] as? Bool,
                      let rulesData = try? JSONSerialization.data(withJSONObject: raw["rules"] ?? []),
                      let rules = try? JSONDecoder().decode([AppInputLanguageRule].self, from: rulesData) else { return false }
                InputMateCoordinator.shared.appInputLanguageStore.isEnabled = enabled
                InputMateCoordinator.shared.appInputLanguageStore.rules = rules
            }
            if keys.contains("inputMate.personalDictionary") || keys.contains("inputMate.personalDictionaryOrigins") {
                guard let entries = defaults.dictionary(forKey: "InputMate.personalDictionary") as? [String: String] else { return false }
                let raw = defaults.dictionary(forKey: "InputMate.personalDictionaryOrigins.v1") as? [String: String] ?? [:]
                let origins = raw.reduce(into: [String: PersonalDictionaryStore.EntryOrigin]()) { result, item in
                    if let origin = PersonalDictionaryStore.EntryOrigin(rawValue: item.value) { result[item.key] = origin }
                }
                guard PersonalDictionaryStore.shared.applySynced(entries: entries, origins: origins) else { return false }
            }
            if keys.contains(where: { $0.hasPrefix("ccmb.") }) {
                let server = CCMBIntegration.shared
                if keys.contains("ccmb.dataSource") {
                    server.setDataSource(defaults.string(forKey: CCMBIntegration.dataSourceKey) ?? CCMBIntegration.sourceNAS)
                }
                if keys.contains("ccmb.serverTarget") {
                    server.targetDraft = defaults.string(forKey: CCMBIntegration.serverTargetKey) ?? ""
                    guard server.applyTargetDraft() else { return false }
                }
                if keys.contains("ccmb.showMenuBar") {
                    server.setShowMenuBar(defaults.bool(forKey: CCMBIntegration.showMenuBarKey))
                }
                if keys.contains("ccmb.enabled") {
                    server.setEnabled(defaults.bool(forKey: CCMBIntegration.enabledKey))
                }
            }
            if keys.contains("appleIntelligenceRefine.enabled") {
                AppleTranslationRefiner.isEnabled = defaults.bool(forKey: "appleIntelligenceRefineEnabled")
            }
            if keys.contains("aibi.alwaysShowBrowser") {
                AIBIAccounts.shared.alwaysShowBrowser = defaults.bool(forKey: "aibiAlwaysShowBrowser")
            }
            let clipboard = ClipboardPanelPreferences.shared
            if keys.contains("clipboard.useCustomColor") {
                clipboard.useCustomColor = defaults.bool(forKey: ClipboardPanelPreferences.useCustomColorKey)
            }
            if keys.contains("clipboard.customColorHex") {
                clipboard.customColorHex = defaults.string(forKey: ClipboardPanelPreferences.customColorKey) ?? ""
            }
            if keys.contains("clipboard.opacityPermille") {
                clipboard.opacity = (defaults.object(forKey: ClipboardPanelPreferences.opacityKey) as? Double) ?? 1.0
            }
            if keys.contains("appearance.iconStyle") {
                guard let raw = defaults.string(forKey: "HTTIconStyleSelection"),
                      let style = HTTIconStyle(rawValue: raw) else { return false }
                HTTAppearanceStore.shared.iconStyle = style
            }
            return true
        }
        HTDHostExport.shared.hostedImageTextRecognizer = { image in
            let regions = try await ImageTextRecognizer.recognize(image, assetID: "page-view")
            return regions.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        HTDHostExport.shared.onScreenCaptureRequested = {
            MailWindowCoordinator.shared.startCaptureModeFromWorkbench()
        }
    }

    /// 설치한 웹 앱의 요청: 전용 브라우저 창을 열거나 닫는다. 열지 않는 경우(닫기)는 브라우저를 새로 준비하지 않는다.
    func handleWebApp(_ request: WebAppHosting.Request) {
        if request.opens {
            guard ensureReady() else { return }
            installHostHooks()
            WebAppHosting.open(request.id)
        } else if isInitialized {
            WebAppHosting.close(request.id)
        }
    }

    /// 호스트에서 모듈로 특정 도구 표시를 요청한다. (재귀 호출 방지)
    public func showTool(section: SettingsSection, inputPage: InputMatePage = .appLanguage) {
        guard ensureReady() else { return }
        guard !isUpdatingFromModule else { return }
        isUpdatingFromHost = true
        defer { isUpdatingFromHost = false }

        let toolID = Self.toolID(for: section, inputPage: inputPage)
        HTDHostExport.shared.showTool(toolID)
    }

    /// 메뉴의 닫기: 브라우저 창에 라운지가 보이면 라운지를 닫고 true.
    public func closeLoungeIfShown(in window: NSWindow) -> Bool {
        guard ensureReady() else { return false }
        return HTDHostExport.shared.closeLoungeIfShown(in: window)
    }

    /// 실제 보이는 비서 패널을 닫고 주소줄 포커스로 복귀한다.
    @discardableResult
    public func closeAssistantIfVisible(requireActiveWindow: Bool = true, additionalWindow: NSWindow? = nil) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.closeAssistantIfVisible(requireActiveWindow: requireActiveWindow, additionalWindow: additionalWindow)
    }

    /// 호출 대상이 추가 브라우저 창일 때 그 창에 비서 대화창을 보인다.
    func showAssistant(inAdditionalWindow window: NSWindow, toggleClose: Bool) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.showAssistant(inAdditionalWindow: window, toggleClose: toggleClose)
    }
    /// 브라우저가 앞에 보일 때만 보던 페이지와 라운지를 번갈아 보인다.
    public func toggleLoungeIfBrowserFrontmost() -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.toggleLoungeIfBrowserFrontmost()
    }

    /// 활성 한브라 브라우저의 실제 주소 입력창이 키보드 입력을 가지고 있을 때만 라운지를 연다.
    public func openLoungeIfAddressEditorFocused() -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.openLoungeIfAddressEditorFocused()
    }

    /// Shift 두 번 누르기 폴백: 라운지·오버레이·모아보기를 닫고 현재 보이는 브라우저의 주소줄 포커스를 준비한다.
    public func prepareBrowserForAddressEditing() {
        guard isInitialized else { return }
        HTDHostExport.shared.prepareBrowserForAddressEditing()
    }

    // MARK: - 추가 브라우저 창(⌘N·탭 분리)과 두 번 누르기 대상 창

    /// 주 작업 창이 화면에 나왔다/닫혔다(열린 순서 기록. 닫힌 창은 호출 대상에서 빠진다).
    func noteWorkbenchWindowOpened(_ window: NSWindow) {
        guard isInitialized else { return }
        HTDHostExport.shared.noteWorkbenchWindowOpened(window)
    }

    func noteWorkbenchWindowClosed(_ window: NSWindow) {
        guard isInitialized else { return }
        HTDHostExport.shared.noteWorkbenchWindowClosed(window)
    }

    /// 두 번 누르기로 호출할 창: 열린 한브라 창 중 연 순서 기준(포커스 무관). 열린 창이 없으면 nil.
    func invocationTargetWindow(oldestFirst: Bool) -> NSWindow? {
        guard isInitialized else { return nil }
        return HTDHostExport.shared.invocationTargetWindow(oldestFirst: oldestFirst)
    }

    func isAdditionalBrowserWindow(_ window: NSWindow?) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.isAdditionalBrowserWindow(window)
    }

    /// 새 브라우저 창(⌘N).
    @discardableResult
    func openNewBrowserWindow() -> NSWindow? {
        guard ensureReady() else { return nil }
        installHostHooks()
        return HTDHostExport.shared.openNewBrowserWindow()
    }

    @discardableResult
    func focusAdditionalBrowserWindow(_ window: NSWindow, closingLounge: Bool = false) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.focusAdditionalBrowserWindow(window, closingLounge: closingLounge)
    }

    func toggleLoungeIfFrontmost(additionalWindow window: NSWindow) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.toggleLoungeIfFrontmost(additionalWindow: window)
    }

    func openLoungeIfAddressEditorFocused(additionalWindow window: NSWindow) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.openLoungeIfAddressEditorFocused(additionalWindow: window)
    }

    /// 앞의 창이 추가 브라우저 창이면 그 창의 ⌘W 규칙으로 처리하고 true.
    func handleCloseShortcutInAdditionalWindow(_ window: NSWindow) -> Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.handleCloseBrowserShortcut(in: window)
    }

    /// 브라우저 창에서 비서를 열고 입력 포커스를 부여한다.
    @discardableResult
    public func showAssistantInBrowser() -> Bool {
        guard ensureReady() else { return false }
        return HTDHostExport.shared.showAssistantInBrowser()
    }

    /// 호스트에서 모듈 메인 브라우저 경로 열기를 요청한다.
    public func showBrowser(urls: [URL] = []) {
        guard ensureReady() else { return }
        HTDHostExport.shared.showBrowser(urls: urls)
    }
    /// 모듈의 바깥 사이드바/레일에서 도구가 선택되었을 때의 콜백 처리. (재귀 호출 방지)
    private func handleToolSelectedFromModule(_ toolID: String) {
        guard !isUpdatingFromHost else { return }
        isUpdatingFromModule = true
        defer { isUpdatingFromModule = false }

        switch toolID {
        case "capture.screen":
            MailWindowCoordinator.shared.startCaptureModeFromWorkbench()
        case "home":
            MailWindowCoordinator.shared.selectSectionFromModule(.home)
        case "mail":
            MailWindowCoordinator.shared.selectSectionFromModule(.mail)
        case "screen":
            MailWindowCoordinator.shared.selectSectionFromModule(.screen)
        case "browser":
            MailWindowCoordinator.shared.selectSectionFromModule(.browser)
        case "translationSettings":
            MailWindowCoordinator.shared.selectSectionFromModule(.translationSettings)
        case "input.appLanguage":
            MailWindowCoordinator.shared.selectInputPageFromModule(.appLanguage)
        case "input.koreanTypo":
            MailWindowCoordinator.shared.selectInputPageFromModule(.koreanTypo)
        case "input.personalDictionary":
            MailWindowCoordinator.shared.selectInputPageFromModule(.personalDictionary)
        case "input.trackpad":
            MailWindowCoordinator.shared.selectInputPageFromModule(.trackpad)
        case "input.general":
            MailWindowCoordinator.shared.selectInputPageFromModule(.general)
        case "macManagement":
            MailWindowCoordinator.shared.selectSectionFromModule(.macManagement)
        case "macManagementSettings":
            MailWindowCoordinator.shared.selectSectionFromModule(.macManagementSettings)
        case "cleanUSB":
            MailWindowCoordinator.shared.selectSectionFromModule(.cleanUSB)
        case "serverStatus":
            MailWindowCoordinator.shared.selectSectionFromModule(.serverStatus)
        case "serverStatusSettings":
            MailWindowCoordinator.shared.selectSectionFromModule(.serverStatusSettings)
        case "clipboardHistory":
            MailWindowCoordinator.shared.selectSectionFromModule(.clipboardHistory)
        case "capture":
            MailWindowCoordinator.shared.selectSectionFromModule(.capture)
        case "dictation":
            MailWindowCoordinator.shared.selectSectionFromModule(.dictation)
        case "appSettings":
            MailWindowCoordinator.shared.selectSectionFromModule(.appSettings)
        case "help":
            MailWindowCoordinator.shared.selectSectionFromModule(.help)
        case "general":
            MailWindowCoordinator.shared.selectSectionFromModule(.general)
        default:
            break
        }
    }

    /// 호스트 섹션 및 입력 페이지를 모듈 고정 도구 식별자 규격으로 변환
    public static func toolID(for section: SettingsSection, inputPage: InputMatePage) -> String {
        switch section {
        case .home: return "home"
        case .mail: return "mail"
        case .screen: return "screen"
        case .browser: return "browser"
        case .translationSettings: return "translationSettings"
        case .input:
            switch inputPage {
            case .appLanguage: return "input.appLanguage"
            case .koreanTypo: return "input.koreanTypo"
            case .personalDictionary: return "input.personalDictionary"
            case .trackpad: return "input.trackpad"
            case .general: return "input.general"
            }
        case .macManagement: return "macManagement"
        case .macManagementSettings: return "macManagementSettings"
        case .cleanUSB: return "cleanUSB"
        case .serverStatus: return "serverStatus"
        case .serverStatusSettings: return "serverStatusSettings"
        case .clipboardHistory: return "clipboardHistory"
        case .capture: return "capture"
        case .dictation: return "dictation"
        case .appSettings: return "appSettings"
        case .help: return "help"
        case .general: return "general"
        }
    }

    /// 모듈 내 진행 중인 활성 다운로드 또는 Planner 작업 존재 여부 (업데이터 종료 방지용)
    public var hasActiveWork: Bool {
        guard isInitialized else { return false }
        return HTDHostExport.shared.hasActiveWork
    }

    /// 정상 종료 직전: 열려 있는 브라우저 탭 저장(브라우저를 준비한 적이 없으면 저장 파일을 그대로 둔다).
    public func saveBrowserSession() {
        guard isInitialized else { return }
        HTDHostExport.shared.saveBrowserSession()
    }

    /// 업데이트 재실행 요청으로 창을 닫기 직전 현재 탭 보관.
    public func holdBrowserSession() {
        guard isInitialized else { return }
        HTDHostExport.shared.holdBrowserSession()
    }

    /// 앱 종료 시 모듈 정상 셧다운
    public func shutdown() {
        guard isInitialized else { return }
        HTDHostExport.shared.shutdown()
    }

    /// Cmd+Q 브라우저 종료 시 브라우저 페이지/웹뷰/미디어 실행을 완전히 종료하고 초기 상태로 되돌린다.
    public func terminateBrowserExecution() {
        guard isInitialized else { return }
        HTDHostExport.shared.terminateBrowserExecution()
    }

    /// 계정 테마를 읽고 쓰는 통로(하나 웹 세션). 브라우저 자료 준비가 끝나지 않았으면 아직 만들지 않는다.
    public func accountThemeTransport() -> HTTAccountThemeTransport? {
        guard isInitialized || BrowserDataMigration.isReadyWithoutPrompt else { return nil }
        return HTDThemeSync.transport()
    }

    /// 모듈 내 도구 선택 상태를 관찰하여 도구가 해제(nil)되고 네이티브 작업 공간으로 전환될 때 캡처 중단 상태를 정리한다.
    private func subscribeToHostedToolChanges() {
        guard hostedToolCancellable == nil else { return }
        hostedToolCancellable = HTDHostExport.shared.$hostedToolID
            .dropFirst()
            .removeDuplicates()
            .sink { toolID in
                if toolID == nil {
                    MailWindowCoordinator.shared.nativeWorkspaceDidSelect()
                }
            }
    }
}
