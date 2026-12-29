import SwiftUI
import AppKit
import Combine

/// HTD 임베디드 호스트 익스포트 파사드 (HTTHTDCore)
///
/// HTT와 동일 프로세스 내 단일 메인 윈도우로 통합될 때 브라우저 뷰 컨트롤러를 생성하고
/// 테마, 수명주기, URL 열기, 호스트 도구 선택 상태를 중재합니다.
@MainActor
public final class HTDHostExport: ObservableObject {
    public static let shared = HTDHostExport()

    public let appModel: AppModel
    let appearance: AppearanceStore

    @Published public private(set) var hostedToolID: String? = nil
    @Published public private(set) var hostCommandSections: [HTDHostCommandSection] = []

    public var hostCommandsProvider: (() -> [HTDHostCommandSection])? = nil
    public var onToolSelected: ((String) -> Void)? = nil
    public var onScreenCaptureRequested: (() -> Void)? = nil
    public var hostedTranslationControl: ((String) -> AnyView?)? = nil
    /// 메일 탭 전용 한 줄 머리글(제목·메일 동작 4개)을 호스트가 제공한다. 모듈은 내용을 알지 못하고 자리만 맡는다.
    public var hostedMailHeaderActions: (() -> AnyView?)? = nil
    public var hostedFeatureSettings: ((String) -> AnyView?)? = nil
    /// 호스트의 번역 OCR(ImageTextRecognizer) 연결. 없으면 nil(OCR 불가). 이미지는 호출 전에 이미 마스킹된 것이어야 하고,
    /// 결과는 인식 순서대로 합친 텍스트다. 취소는 CancellationError로 전파된다.
    public var hostedImageTextRecognizer: ((CGImage) async throws -> String)? = nil
    /// 호스트가 가진 호출 단축키(한브라·비서 두 번 누르기) 읽기·쓰기. 계정 동기화에서만 쓴다.
    public var hostedShortcutSettings: (read: () -> [String: String], write: ([String: String]) -> Void)? = nil {
        didSet { HTDHostExportAccess.shortcuts = hostedShortcutSettings }
    }
    /// 계정 동기화 설정을 저장한 뒤 이를 소유한 호스트 기능에도 반영한다.
    public var hostedSettingsSyncApply: ((Set<String>) -> Bool)? = nil {
        didSet { HTDHostExportAccess.settingsSyncApply = hostedSettingsSyncApply }
    }

    private var cachedController: NSViewController? = nil

    private init() {
        ExternalURLCoordinator.shared.ingestLaunchArguments(CommandLine.arguments)
        self.appModel = AppModel()
        self.appearance = AppearanceStore()
        ScrollGestureCenter.shared.app = appModel
        ScrollGestureCenter.shared.install()
        TorrentPeerDownloadSession.shared.bind(appModel: self.appModel)
        TorrentWatchFolderManager.shared.restoreIfEnabled(appModel: self.appModel)
    }

    /// 호스트 메인 윈도우용 브라우저 뷰 컨트롤러 생성 (단일 인스턴스 캐싱)
    ///
    /// - Parameters:
    ///   - toolView: 호스트 도구가 선택되었을 때 상세 영역 위에 표시될 오버레이 AnyView
    ///   - onToolSelected: 사이드바에서 호스트 도구가 선택되었을 때 호출되는 라우트 콜백
    public func makeMainBrowserViewController(
        toolView: AnyView,
        onToolSelected: @escaping (String) -> Void
    ) -> NSViewController {
        self.onToolSelected = onToolSelected

        // Before the window attaches and delivers waiting external addresses.
        appModel.restoreBrowserSessionIfNeeded()

        if let existing = cachedController {
            return existing
        }

        appearance.startObservingSystem()

        let rootView = MainView(appModel: appModel, toolView: toolView)
            .background(MainWindowKeyMonitor(appModel: appModel))
            .background(
                AILoginProbeSurfaceView()
                    .frame(width: 800, height: 680)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
            .modifier(AppearanceThemingModifier(appearance: appearance))
            .onAppear { [weak appearance] in
                appearance?.startObservingSystem()
            }
            .frame(minWidth: 860, idealWidth: 1120, minHeight: 560, idealHeight: 760)

        let controller = NSHostingController(rootView: rootView)
        self.cachedController = controller
        return controller
    }

    /// 브라우저 단축키(⌘W) 닫기 요청을 전달합니다.
    public func handleCloseBrowserShortcut() {
        appModel.handleCloseBrowserShortcut()
    }

    /// 브라우저 뷰로 전환하고 선택적으로 주소들을 엽니다.
    private var assistantFocusGeneration = 0

    public func showBrowser(urls: [URL] = []) {
        assistantFocusGeneration += 1
        appModel.resetEmptyBrowserWindowClose()
        // First, so that addresses of this request open on top of the restored tabs.
        appModel.restoreBrowserSessionIfNeeded()
        if self.hostedToolID != nil {
            cachedController?.view.window?.makeFirstResponder(nil)
        }
        self.hostedToolID = nil
        self.appModel.selectedTab = .browser
        UnifiedNavigationModel.shared.navigateTo(
            destination: .browser,
            appModel: self.appModel,
            selectTool: { [weak self] id in self?.selectToolFromSidebar(id) },
            clearTool: { [weak self] in self?.clearHostedTool() }
        )
        if !urls.isEmpty {
            ExternalURLCoordinator.shared.receive(urls)
        } else {
            // Keep the launch/new-tab request: its nil attempt binding survives
            // the first page activation before the window is attached.
            let pending = appModel.addressFocusRequest
            if pending?.tabID != appModel.browser.tabID || pending?.isNewTab != true {
                appModel.requestAddressFocus(for: appModel.browser, isExplicit: true)
            }
        }
    }

    /// 호스트 코드에서 프로그래밍 방식으로 도구를 선택 표시합니다.
    /// 비서 대화창이 지금 붙어 있는 창의 모델(주 창 또는 추가 창).
    private func assistantHostModel() -> AppModel {
        if let id = appModel.assistantHostID,
           let model = appModel.liveSatellites.first(where: { $0.ownerUUID == id }) { return model }
        return appModel
    }

    /// 실제 보이는 비서 패널을 닫고 주소줄 포커스로 복귀합니다.
    /// `additionalWindow` 가 있으면 그 추가 창이 호출 대상이다(패널이 그 창에 붙어 보일 때만 닫고, 주소줄도 그 창에 준다).
    @discardableResult
    public func closeAssistantIfVisible(requireActiveWindow: Bool = true, additionalWindow: NSWindow? = nil) -> Bool {
        let host = assistantHostModel()
        let hostIsPrimary = host === appModel
        let targetModel = additionalWindow.flatMap { BrowserWindowRegistry.shared.model(for: $0) }
        if requireActiveWindow {
            let hostWindow = hostIsPrimary ? cachedController?.view.window : host.browserWindow
            guard let window = hostWindow,
                  window.isVisible,
                  !window.isMiniaturized,
                  window.isKeyWindow,
                  NSApp.isActive,
                  !NSApp.isHidden,
                  (additionalWindow == nil ? hostIsPrimary : window === additionalWindow),
                  !hostIsPrimary || self.hostedToolID == nil else {
                return false
            }
        } else if hostIsPrimary {
            guard self.hostedToolID == nil else {
                return false
            }
        }

        if hostIsPrimary {
            guard appModel.selectedTab == .browser,
                  UnifiedNavigationModel.shared.destination == .browser,
                  appModel.isAIPanelOpen else {
                return false
            }
        } else {
            guard host.selectedTab == .browser, appModel.isAIPanelOpen else { return false }
        }

        self.assistantFocusGeneration += 1
        appModel.setAIPanelOpen(false)
        let focusModel = targetModel ?? host
        focusModel.requestAddressFocus(for: focusModel.browser, isExplicit: true)
        return true
    }
    /// 브라우저가 이미 앞에 보일 때만 라운지와 번갈아 보입니다. 숨김·다른 앱·다른 도구·다른 창이면 아무것도 하지 않고 false.
    public func toggleLoungeIfBrowserFrontmost() -> Bool {
        guard let window = cachedController?.view.window, window.isVisible, !window.isMiniaturized,
              window.isKeyWindow, window.attachedSheet == nil, NSApp.isActive, !NSApp.isHidden,
              hostedToolID == nil, appModel.selectedTab == .browser,
              UnifiedNavigationModel.shared.destination == .browser, appModel.lounge != nil else {
            return false
        }
        assistantFocusGeneration += 1
        appModel.toggleLounge()
        return true
    }

    /// Shift 두 번 누르기 폴백: 라운지·오버레이·모아보기를 닫고 현재 보이는 브라우저의 주소줄 포커스를 준비합니다.
    public func prepareBrowserForAddressEditing() {
        assistantFocusGeneration += 1
        appModel.cancelAwaitsFirstBrowserScreen()
        appModel.closeLounge(why: .shiftShortcut)
        if appModel.isTabOverviewPresented {
            appModel.setTabOverviewPresented(false)
        }
        if appModel.isMediaCandidatePresented {
            appModel.isMediaCandidatePresented = false
        }
        appModel.requestAddressFocus(for: appModel.displayedBrowser, isExplicit: true)
    }

    /// 활성 한브라 브라우저의 실제 주소 입력창이 키보드 입력을 가지고 있을 때만 라운지를 엽니다.
    public func openLoungeIfAddressEditorFocused() -> Bool {
        guard let window = cachedController?.view.window, window.isVisible, !window.isMiniaturized,
              window.isKeyWindow, window.attachedSheet == nil, NSApp.isActive, !NSApp.isHidden,
              hostedToolID == nil, appModel.selectedTab == .browser,
              UnifiedNavigationModel.shared.destination == .browser,
              !appModel.isLoungePresented, !appModel.isTabOverviewPresented,
              !appModel.isMediaCandidatePresented, appModel.lounge != nil,
              let editor = window.firstResponder as? NSTextView,
              let anchor = appModel.activeAddressFieldAnchor,
              anchor.isEditing(editor) else {
            return false
        }
        assistantFocusGeneration += 1
        appModel.toggleLounge()
        return true
    }

    /// 메뉴의 닫기: 앞의 브라우저 창에 라운지나 빈 즐겨찾기 홈이 보일 때만 처리합니다. 아니면 아무것도 하지 않고 false.
    public func closeLoungeIfShown(in key: NSWindow) -> Bool {
        guard let window = cachedController?.view.window, window === key, window.attachedSheet == nil,
              hostedToolID == nil, appModel.selectedTab == .browser,
              UnifiedNavigationModel.shared.destination == .browser,
              appModel.isLoungePresented || appModel.isFavoritesHomeVisible else {
            return false
        }
        assistantFocusGeneration += 1
        appModel.handleCloseBrowserShortcut()
        return true
    }

    /// 기본 AI/사용자 설정은 바꾸지 않고, 이번에만 하나 대화 패널을 연다. 놀이터 미연결이면 false.
    @discardableResult
    public func showHanaInBrowser() -> Bool {
        guard HanstreePlaygroundStore.shared.isConnected else { return false }
        appModel.temporaryShowHanaPanel = true
        if appModel.isAIPanelOpen {
            // 이미 다른 서비스로 열려 있으면 패널 호스트만 하나로 전환한다.
            appModel.setAIPanelOpen(true)
        }
        return showAssistantInBrowser()
    }

    /// 놀이터(Hanstree-AI) 웹 화면(고정 신뢰 주소의 첫 화면)을 한툴 로그인 세션을 쓰는 내장 브라우저의 새 탭으로 엽니다.
    /// 기존 탭은 그대로 두고, 하나 대화·API·로그인 창은 열지 않습니다. 놀이터 미연결이면 false.
    @discardableResult
    public func openPlaygroundWeb() -> Bool {
        let playground = HanstreePlaygroundStore.shared
        guard playground.isConnected else { return false }
        // 기존 저장소를 쓰는 표준 내장 브라우저 새 탭으로만 연다. 쿠키·세션은 조회/복사/덮어쓰기하지 않는다.
        showBrowser(urls: [HanstreePlaygroundStore.canonicalOrigin])
        return true
    }

    /// 브라우저 창에서 비서(Hana/AI 패널)를 열고 포커스합니다.
    @discardableResult
    public func showAssistantInBrowser(additionalWindow: NSWindow? = nil) -> Bool {
        assistantFocusGeneration += 1
        let currentGeneration = assistantFocusGeneration
        // 호출 대상이 추가 창이면 비서 대화창(공유 패널)을 그 창에 붙인다. 주 창이면 주 창으로 되가져온다.
        let target: AppModel = additionalWindow.flatMap { BrowserWindowRegistry.shared.model(for: $0) }.flatMap { $0.isSatellite ? $0 : nil } ?? appModel
        let targetIsPrimary = target === appModel
        func targetWindow() -> NSWindow? { targetIsPrimary ? cachedController?.view.window : target.browserWindow }

        target.clearAddressFocusRequest()
        if !appModel.isAIPanelOpen {
            if appModel.aiServices.enabledServices.isEmpty {
                guard HanstreePlaygroundStore.shared.isConnected else {
                    appModel.selectedTab = .ai
                    return false
                }
                appModel.temporaryShowHanaPanel = true
            }
            target.setAIPanelOpen(true)
        } else if !target.hostsAssistantDock {
            // 이미 열려 있는 패널을 대화 그대로 이 창으로 옮긴다.
            appModel.assistantHostID = targetIsPrimary ? nil : target.ownerUUID
        }
        if target.isSatellite {
            target.selectedTab = .browser
            if target.isTabOverviewPresented { target.setTabOverviewPresented(false) }
        }

        // 최초 1회만 창을 표시 및 활성화 시도
        if let window = targetWindow(), window.isVisible, !window.isMiniaturized {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        let launchUptime = ProcessInfo.processInfo.systemUptime
        let deadline = launchUptime + 10.0
        let initialTabID = target.browser.tabID
        let initialServiceID = appModel.aiServices.selectedServiceID

        var didBecomeKey = false

        func scheduleFocusAttempt(delay: TimeInterval) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }

                let now = ProcessInfo.processInfo.systemUptime

                // 취소 조건: 다른 비서 포커스 세대, 패널 닫힘, 주소줄 포커스 요청 발생, deadline 초과
                guard self.assistantFocusGeneration == currentGeneration,
                      self.appModel.isAIPanelOpen,
                      target.hostsAssistantDock,
                      target.addressFocusRequest == nil,
                      now < deadline else { return }

                // 탭 ID 및 AI 서비스 선택 변경 감지 시 취소
                guard target.browser.tabID == initialTabID,
                      self.appModel.aiServices.selectedServiceID == initialServiceID else { return }

                // 브라우저/도구 이동 감지 시 취소
                guard targetIsPrimary
                        ? (self.hostedToolID == nil && self.appModel.selectedTab == .browser
                           && UnifiedNavigationModel.shared.destination == .browser)
                        : target.selectedTab == .browser else { return }

                // 창 상태 확인: 최초 attach 전(window nil)이면 준비 대기, 보이지 않거나 최소화되었거나 sheet가 떠 있으면 취소
                guard let window = targetWindow() else {
                    if now + 0.1 < deadline { scheduleFocusAttempt(delay: 0.1) }
                    return
                }
                guard window.isVisible, !window.isMiniaturized,
                      window.attachedSheet == nil else { return }

                // 키 창 상태 확인: 준비 중(nil)이면 재예약, 다른 non-nil keyWindow이면 취소
                if window.isKeyWindow || NSApp.keyWindow === window {
                    didBecomeKey = true
                } else if didBecomeKey {
                    return
                } else if let otherKey = NSApp.keyWindow, otherKey !== window {
                    return
                } else {
                    if now + 0.1 < deadline { scheduleFocusAttempt(delay: 0.1) }
                    return
                }

                let lastClickAge = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
                if lastClickAge >= 0 {
                    let elapsedTime = now - launchUptime
                    if lastClickAge < elapsedTime {
                        return
                    }
                }

                if self.appModel.activeAIPanelIsHana {
                    let host = HanaPanelHost.shared
                    guard host.webView.window === window,
                          HanaPanelHost.isTrustedAlfredURL(host.webView.url) else {
                        if now + 0.1 < deadline { scheduleFocusAttempt(delay: 0.1) }
                        return
                    }
                    window.makeFirstResponder(host.webView)
                    // Focus only; preserve the draft and never read or submit it.
                    host.webView.evaluateJavaScript("""
                    (() => { const input = document.getElementById('afInput');
                      if (input instanceof HTMLTextAreaElement && !input.disabled && !input.readOnly) {
                        input.focus();
                        return document.activeElement === input;
                      } return false; })()
                    """) { res, _ in
                        if (res as? Bool) != true && ProcessInfo.processInfo.systemUptime + 0.1 < deadline {
                            scheduleFocusAttempt(delay: 0.1)
                        }
                    }
                } else {
                    guard let service = self.appModel.thirdPartyAIHost.currentService else {
                        if now + 0.15 < deadline { scheduleFocusAttempt(delay: 0.15) }
                        return
                    }
                    let webView = self.appModel.thirdPartyAIHost.webView
                    guard webView.window === window,
                          let currentURL = webView.url,
                          let currentHost = currentURL.host?.lowercased() else {
                        if now + 0.15 < deadline { scheduleFocusAttempt(delay: 0.15) }
                        return
                    }

                    let expectedHost = URL(string: service.homeURL)?.host?.lowercased()
                    let isAllowedHost: Bool
                    if service.id == "copilot" {
                        let copilotAllowed = ["m365.cloud.microsoft", "copilot.microsoft.com"]
                        isAllowedHost = copilotAllowed.contains { currentHost == $0 || currentHost.hasSuffix("." + $0) }
                            || (expectedHost != nil && (currentHost == expectedHost! || currentHost.hasSuffix("." + expectedHost!)))
                    } else if let expectedHost {
                        isAllowedHost = currentHost == expectedHost || currentHost.hasSuffix("." + expectedHost)
                    } else {
                        isAllowedHost = false
                    }

                    guard isAllowedHost else {
                        if now + 0.15 < deadline { scheduleFocusAttempt(delay: 0.15) }
                        return
                    }
                    window.makeFirstResponder(webView)

                    let selectorScript: String
                    switch service.id {
                    case "chatgpt":
                        selectorScript = "#prompt-textarea, [data-composer-body] [data-composer-markdown][contenteditable='true'][role='textbox']"
                    case "claude":
                        selectorScript = "div[contenteditable='true'][role='textbox'], div.ProseMirror[contenteditable='true']"
                    case "gemini":
                        selectorScript = "rich-textarea .ql-editor[contenteditable='true'], rich-textarea [contenteditable='true'], rich-textarea textarea[aria-label*='prompt' i]"
                    case "perplexity":
                        selectorScript = ".composer-editable[data-lexical-editor='true'][role='textbox'][contenteditable='true']"
                    case "grok":
                        selectorScript = "[data-testid='chat-input'] div[contenteditable='true'][role='combobox'].ProseMirror"
                    case "copilot":
                        selectorScript = "span[id='m365-chat-editor-target-element'][role='textbox'][contenteditable='true']"
                    case "meta":
                        selectorScript = "div[data-lexical-editor='true'][role='textbox'][contenteditable='true']"
                    default:
                        selectorScript = "textarea:not([type='password']), [role='textbox'][contenteditable='true']"
                    }

                    guard !selectorScript.isEmpty else { return }

                    let js = """
                    (() => {
                      const isVisible = (el) => {
                        if (!el) return false;
                        const s = window.getComputedStyle(el);
                        if (s.display === 'none' || s.visibility === 'hidden' || s.opacity === '0') return false;
                        const r = el.getBoundingClientRect();
                        return r.width > 0 && r.height > 0;
                      };
                      const isUsable = (el) => {
                        if (!isVisible(el)) return false;
                        if (el.getAttribute('type') === 'password') return false;
                        if (el.getAttribute('contenteditable') === 'false' || el.getAttribute('aria-readonly') === 'true') return false;
                        if (el.disabled || el.readOnly) return false;
                        if (el.closest('[aria-hidden="true"], [inert], [readonly], [disabled], [aria-readonly="true"]')) return false;
                        return true;
                      };
                      const nodes = Array.from(document.querySelectorAll(\(selectorScript.debugDescription)));
                      const valid = nodes.filter(isUsable);
                      let target = null;
                      if (valid.length === 1) {
                        target = valid[0];
                      } else if (valid.length > 1) {
                        const innermost = valid.filter(el => !valid.some(other => other !== el && el.contains(other)));
                        if (innermost.length === 1) {
                          target = innermost[0];
                        }
                      }
                      if (target) {
                        target.focus();
                        return document.activeElement === target || target.contains(document.activeElement);
                      }
                      return false;
                    })()
                    """

                    webView.evaluateJavaScript(js) { res, _ in
                        if (res as? Bool) != true && ProcessInfo.processInfo.systemUptime + 0.15 < deadline {
                            scheduleFocusAttempt(delay: 0.15)
                        }
                    }
                }
            }
        }

        scheduleFocusAttempt(delay: 0.0)
        return true
    }
    /// (호스트 재귀 호출 방지를 위해 onToolSelected 콜백은 트리거하지 않습니다)
    public func showTool(_ id: String) {
        appModel.restoreBrowserSessionIfNeeded()
        if self.hostedToolID != id {
            cachedController?.view.window?.makeFirstResponder(nil)
        }
        self.hostedToolID = id
        UnifiedNavigationModel.shared.syncFromExternal(hostedToolID: id, selectedTab: appModel.selectedTab)
    }

    /// 사이드바에서 사용자가 호스트 도구를 클릭했을 때 호출됩니다.
    public func selectToolFromSidebar(_ id: String) {
        if self.hostedToolID != id {
            cachedController?.view.window?.makeFirstResponder(nil)
        }
        self.hostedToolID = id
        self.onToolSelected?(id)
    }

    /// 놀이터 로그인은 앱 설정(권한·연결)의 놀이터 카드에서만 시작합니다. 다른 화면은 로그인을 직접 열지 않고
    /// 이 함수로 그 설정 화면으로 안내만 합니다.
    public func openPlaygroundSettings() {
        UnifiedNavigationModel.shared.navigateTo(
            destination: .appSettings,
            appModel: appModel,
            selectTool: { [weak self] id in self?.selectToolFromSidebar(id) },
            clearTool: { [weak self] in self?.clearHostedTool() }
        )
    }

    /// Mac 관리 설정(‘시작 > 로그인 시 자동 시작’ 토글이 있는 화면; 사이드바 Mac 관리 설정과 같은 경로)을 엽니다. 값은 바꾸지 않습니다.
    public func openMacManagementSettings() {
        UnifiedNavigationModel.shared.openFeatureSettings(
            for: .macManagement,
            appModel: appModel,
            currentToolID: hostedToolID,
            selectTool: { [weak self] id in self?.selectToolFromSidebar(id) },
            clearTool: { [weak self] in self?.clearHostedTool() }
        )
    }

    /// 기존 비서 설정(설정 > 비서; 툴바 ‘비서’ 메뉴 > ‘설정’과 같은 화면)을 엽니다. 열린 탭은 건드리지 않습니다.
    public func openAssistantSettings() {
        UnifiedNavigationModel.shared.openAISettings(
            appModel: appModel,
            currentToolID: hostedToolID,
            selectTool: { [weak self] id in self?.selectToolFromSidebar(id) },
            clearTool: { [weak self] in self?.clearHostedTool() }
        )
    }

    /// 브라우저 툴바 등에서 현재 보고 있는 페이지 위에 바로 화면 번역 캡처 창을 띄우도록 요청합니다.
    public func startScreenCapture() {
        if let onScreenCaptureRequested {
            onScreenCaptureRequested()
        } else {
            onToolSelected?("capture.screen")
        }
    }

    /// 호스트 도구 선택을 해제하고 네이티브 브라우저/작업 공간 뷰를 노출합니다.
    public func clearHostedTool() {
        if self.hostedToolID != nil {
            cachedController?.view.window?.makeFirstResponder(nil)
        }
        self.hostedToolID = nil
    }

    public func refreshHostCommands() {
        guard let provider = hostCommandsProvider else { return }
        hostCommandSections = provider()
    }

    public func applyHostCommandSections(_ sections: [HTDHostCommandSection]) {
        hostCommandSections = sections
    }

    /// 정상 종료 직전(탭 해제 전): 열려 있는 일반 탭을 다음 실행용으로 저장한다.
    public func saveBrowserSession() {
        appModel.saveBrowserSession()
    }

    /// 사용자가 닫은 것이 아닌 창 닫기(업데이트 재실행 요청) 직전: 지금 탭을 보관한다.
    public func holdBrowserSession() {
        appModel.holdBrowserSession()
    }

    // MARK: 추가 브라우저 창(⌘N·탭 분리)과 두 번 누르기 호출 대상

    /// 주 작업 창이 화면에 나왔음을 알린다(열린 순서 기록). 이미 열린 것으로 올라 있으면 순서는 그대로다.
    public func noteWorkbenchWindowOpened(_ window: NSWindow) {
        BrowserWindowRegistry.shared.noteOpened(window: window, model: appModel, isPrimary: true)
    }

    /// 주 작업 창이 닫혔음을 알린다(닫힌 창은 호출 대상에서 빠진다).
    public func noteWorkbenchWindowClosed(_ window: NSWindow) {
        BrowserWindowRegistry.shared.noteClosed(window: window)
    }

    /// 두 번 누르기로 호출할 한브라 창. 열린 창(주 창 포함, 닫힌 창 제외) 중 연 순서만 보며 포커스와 무관하다.
    /// 기본은 가장 나중에 연 창, `oldestFirst` 면 가장 먼저 연 창. 열린 창이 없으면 nil(호출한 쪽이 주 창을 새로 만든다).
    public func invocationTargetWindow(oldestFirst: Bool) -> NSWindow? {
        BrowserWindowRegistry.shared.invocationTarget(oldestFirst: oldestFirst)?.window
    }

    /// 추가 브라우저 창(주 창이 아닌 창)인지.
    public func isAdditionalBrowserWindow(_ window: NSWindow?) -> Bool {
        BrowserWindowRegistry.shared.model(for: window)?.isSatellite == true
    }

    /// 새 브라우저 창을 연다(⌘N). 활성 창 옆에 놓이고, 탭·세션·로그인은 기존 창과 공유 서비스를 그대로 쓴다.
    @discardableResult
    public func openNewBrowserWindow(urls: [URL] = []) -> NSWindow? {
        BrowserWindowManager.shared.openWindow(urls: urls).browserWindow
    }

    /// 추가 창이 앞에 보이는 중이면 그 창의 보던 페이지 ↔ 라운지를 번갈아 보인다(주 창의 `toggleLoungeIfBrowserFrontmost` 와 같은 조건, 창만 다르다).
    public func toggleLoungeIfFrontmost(additionalWindow window: NSWindow) -> Bool {
        guard let model = BrowserWindowRegistry.shared.model(for: window), model.isSatellite,
              window.isVisible, !window.isMiniaturized, window.isKeyWindow, window.attachedSheet == nil,
              NSApp.isActive, !NSApp.isHidden, model.selectedTab == .browser, model.lounge != nil else { return false }
        model.toggleLounge()
        return true
    }

    /// 추가 창의 주소 입력창이 키보드 입력을 가지고 있을 때만 그 창의 라운지를 연다(주 창의 `openLoungeIfAddressEditorFocused` 와 같은 조건).
    public func openLoungeIfAddressEditorFocused(additionalWindow window: NSWindow) -> Bool {
        guard let model = BrowserWindowRegistry.shared.model(for: window), model.isSatellite,
              window.isVisible, !window.isMiniaturized, window.isKeyWindow, window.attachedSheet == nil,
              NSApp.isActive, !NSApp.isHidden, model.selectedTab == .browser,
              !model.isLoungePresented, !model.isTabOverviewPresented, !model.isMediaCandidatePresented,
              model.lounge != nil,
              let editor = window.firstResponder as? NSTextView,
              let anchor = model.activeAddressFieldAnchor, anchor.isEditing(editor) else { return false }
        model.toggleLounge()
        return true
    }

    /// 추가 창을 앞으로 가져와 주소줄에 입력 포커스를 준비한다. `urls` 가 있으면 그 창의 탭으로 연다. 열린 창이 아니면 false.
    @discardableResult
    public func focusAdditionalBrowserWindow(_ window: NSWindow, urls: [URL] = [], closingLounge: Bool = false) -> Bool {
        guard let model = BrowserWindowRegistry.shared.model(for: window), model.isSatellite else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if !urls.isEmpty {
            model.openExternalURLs(urls.map(\.absoluteString))
        } else {
            prepareAdditionalBrowserWindowForAddressEditing(window, closingLounge: closingLounge)
        }
        return true
    }

    /// 비서 두 번 누르기: 호출 대상이 추가 창일 때 그 창에 비서 대화창을 보인다(`toggleClose` 면 이미 보일 때는 닫는다).
    @discardableResult
    public func showAssistant(inAdditionalWindow window: NSWindow, toggleClose: Bool) -> Bool {
        guard let model = BrowserWindowRegistry.shared.model(for: window), model.isSatellite else { return false }
        if toggleClose, closeAssistantIfVisible(additionalWindow: window) { return true }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        _ = showAssistantInBrowser(additionalWindow: window)
        return true
    }

    /// Shift 두 번 누르기: 추가 창의 모아보기·미디어 목록을 닫고 보이는 탭의 주소줄 포커스를 준비한다.
    public func prepareAdditionalBrowserWindowForAddressEditing(_ window: NSWindow, closingLounge: Bool = false) {
        guard let model = BrowserWindowRegistry.shared.model(for: window), model.isSatellite else { return }
        if closingLounge { model.closeLounge(why: .shiftShortcut) }
        model.selectedTab = .browser
        if model.isTabOverviewPresented { model.setTabOverviewPresented(false) }
        if model.isMediaCandidatePresented { model.isMediaCandidatePresented = false }
        model.requestAddressFocus(for: model.displayedBrowser, isExplicit: true)
    }

    /// 앞의 창이 추가 브라우저 창이면 ⌘W(메뉴·제스처 포함)를 그 창의 탭 닫기 규칙으로 처리하고 true.
    public func handleCloseBrowserShortcut(in window: NSWindow) -> Bool {
        guard let model = BrowserWindowRegistry.shared.model(for: window), model.isSatellite else { return false }
        if window.attachedSheet != nil { return true }
        model.handleCloseBrowserShortcut()
        return true
    }

    /// 다른 창에서 주 창으로 탭을 옮긴 뒤, 주 창이 호스트 도구 화면이면 브라우저 화면으로 돌려 옮긴 탭이 보이게 한다.
    func revealBrowserForTransferredTab() {
        self.hostedToolID = nil
        appModel.selectedTab = .browser
        UnifiedNavigationModel.shared.navigateTo(
            destination: .browser,
            appModel: appModel,
            selectTool: { [weak self] id in self?.selectToolFromSidebar(id) },
            clearTool: { [weak self] in self?.clearHostedTool() }
        )
    }

    /// 호스트 종료 시 자식 프로세스(엔진, ffmpeg, deno 등)를 안전하게 정리합니다.
    public func shutdown() {
        BrowserWindowManager.shared.shutdownAdditionalWindows()
        TorrentWatchFolderManager.shared.stop()
        TorrentPeerDownloadSession.shared.shutdownAll()
        appModel.shutdown()
    }

    /// Cmd+Q 브라우저 종료: 모든 브라우저 탭 및 웹뷰/미디어 실행을 중단·해제하고 새 탭 초기 상태로 재설정한다.
    public func terminateBrowserExecution() {
        self.hostedToolID = nil
        appModel.terminateBrowserExecution()
    }

    /// 현재 진행 중인 백그라운드 다운로드나 활성 플래너 작업이 있는지 확인합니다.
    public var hasActiveWork: Bool {
        let activeJobs = appModel.jobs.contains { job in
            !job.state.isTerminal && job.state != .paused
        }
        return activeJobs || appModel.hasActiveRun || TorrentPeerDownloadSession.shared.hasActiveDownloads
    }
}

// MARK: - 주소창 명령 (호스트 전역 단축키)

/// 저장 목록의 영속 ID만 가리킨다. 실행할 때마다 최신 설정을 다시 읽는다.
public struct HTDAddressCommandRef: Codable, Hashable {
    public enum Kind: String, Codable, CaseIterable {
        case app, folder, siteHome, siteSearch, directions

        public var title: String {
            switch self {
            case .app: return "앱 실행"
            case .folder: return "폴더 열기"
            case .siteHome: return "사이트 열기"
            case .siteSearch: return "검색 (입력 대기)"
            case .directions: return "길찾기 (입력 대기)"
            }
        }
    }

    public var kind: Kind
    public var id: String

    public init(kind: Kind, id: String) {
        self.kind = kind
        self.id = id
    }

    /// 목록에 키를 표시할 때 쓰는 행 식별자
    public var rowKey: String {
        switch kind {
        case .app: return "app:" + id
        case .folder: return "folder:" + id
        case .siteHome, .siteSearch: return "service:" + id
        case .directions: return id
        }
    }
}

public struct HTDAddressCommandItem: Identifiable {
    public let ref: HTDAddressCommandRef
    public let name: String
    public var id: HTDAddressCommandRef { ref }
}

/// 새 명령을 만드는 기존 주소창 편집 화면의 종류
public enum HTDAddressEditorKind: String, Identifiable, CaseIterable {
    case app, folder, site
    public var id: String { rawValue }
}

public extension HTDHostExport {
    /// 지금 실행할 수 있는 저장 명령(지워졌거나 꺼진 것은 빠진다).
    func addressCommandItems() -> [HTDAddressCommandItem] {
        let store = appModel.preferences.addressSearch
        func item(_ kind: HTDAddressCommandRef.Kind, _ id: String, _ name: String) -> HTDAddressCommandItem {
            HTDAddressCommandItem(ref: HTDAddressCommandRef(kind: kind, id: id), name: name)
        }
        let services = store.services.filter(\.enabled)
        return store.appShortcuts.map { item(.app, $0.id, $0.alias) }
            + store.folderShortcuts.map { item(.folder, $0.id, $0.alias) }
            + services.map { item(.siteHome, $0.id, $0.name) }
            + services.filter(\.supportsSearch).map { item(.siteSearch, $0.id, $0.name) }
            + (store.directionsEnabled ? [item(.directions, "directions", AddressText.reservedDirections)] : [])
    }

    /// 주소창 설정이 바뀌기 직전에 알린다. 새 값은 다음 런루프 이후에 읽는다.
    var addressCommandChanges: AnyPublisher<Void, Never> {
        appModel.preferences.addressSearch.objectWillChange
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    /// 행 식별자(`HTDAddressCommandRef.rowKey`)별 지정 키 표시를 바꾼다.
    func setAddressShortcutKeys(_ keys: [String: [String]]) {
        AddressShortcutKeys.shared.keys = keys
    }

    /// 주소창과 같은 실행 경로를 쓴다. 실패하면 사용자에게 보일 이유를 돌려준다.
    func performAddressCommand(_ ref: HTDAddressCommandRef, openMainWindow: @escaping () -> Void) -> String? {
        guard let item = addressCommandItems().first(where: { $0.ref == ref }) else {
            return "삭제되었거나 꺼진 주소창 명령입니다."
        }
        let openBrowser = { [unowned self] in
            openMainWindow()
            self.showBrowser()
        }
        switch ref.kind {
        case .app:
            return performTrackpadEdgeAction(TrackpadEdgeAction(kind: .appShortcut, value: ref.id, name: item.name),
                                             openMainWindow: openBrowser)
        case .folder:
            return performTrackpadEdgeAction(TrackpadEdgeAction(kind: .folderShortcut, value: ref.id, name: item.name),
                                             openMainWindow: openBrowser)
        case .siteHome:
            guard let service = appModel.preferences.addressSearch.service(id: ref.id),
                  let home = BrowserPreferences.validateWebURL(service.homeURL), let url = URL(string: home) else {
                return "'\(item.name)' 홈 주소를 열 수 없습니다. 설정을 확인해 주세요."
            }
            openMainWindow()
            showBrowser(urls: [url])
        case .siteSearch, .directions:
            // 검색어·도착지가 필요하므로 이름만 채우고 입력을 기다린다(아무것도 보내지 않는다).
            openBrowser()
            prepareBrowserForAddressEditing()
            let text = item.name + " "
            appModel.displayedBrowser.address = text
            moveAddressCaretToEnd(text, attempts: 20)
        }
        return nil
    }

    /// 입력란이 포커스를 받으면 전체 선택되므로, 이어 칠 수 있게 커서를 끝으로 옮긴다.
    private func moveAddressCaretToEnd(_ text: String, attempts: Int) {
        guard attempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.appModel.displayedBrowser.address == text else { return }
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.string == text,
               self.appModel.activeAddressFieldAnchor?.isEditing(editor) == true {
                editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            } else {
                self.moveAddressCaretToEnd(text, attempts: attempts - 1)
            }
        }
    }

    /// 주소창 설정의 '추가' 화면을 그대로 연다.
    func addressCommandEditor(_ kind: HTDAddressEditorKind, onClose: @escaping () -> Void) -> AnyView {
        let store = appModel.preferences.addressSearch
        let editor: AnyView
        switch kind {
        case .app: editor = AnyView(AddressAppEditorSheet(store: store, shortcut: nil, onClose: onClose))
        case .folder: editor = AnyView(AddressFolderEditorSheet(store: store, shortcut: nil, onClose: onClose))
        case .site: editor = AnyView(AddressServiceEditorSheet(store: store, serviceID: nil, onClose: onClose))
        }
        return AnyView(editor.modifier(AppearanceThemingModifier(appearance: appearance)))
    }
}

/// AppearanceStore 관찰을 통해 테마 및 시스템 외형 변경을 뷰 트리에 반응형으로 전파하는 모디파이어
@MainActor
struct AppearanceThemingModifier: ViewModifier {
    @ObservedObject var appearance: AppearanceStore

    func body(content: Content) -> some View {
        content
            .environmentObject(appearance)
            .byungkiThemed(appearance.palette)
    }
}

public struct HTDHostCommandItem: Identifiable {
    public enum Kind {
        case action
        case info
        case separator
        case submenu([HTDHostCommandItem])
    }

    public let id: String
    public let title: String
    public let systemImage: String?
    public let toolTip: String?
    public let shortcutHint: String?
    public let keyEquivalent: String
    public let keyEquivalentModifierMask: NSEvent.ModifierFlags
    public let isEnabled: Bool
    public let isToggle: Bool
    public let isChecked: Bool
    public let isWarning: Bool
    public let kind: Kind
    public let perform: (() -> Void)?

    public init(
        id: String,
        title: String,
        systemImage: String? = nil,
        toolTip: String? = nil,
        shortcutHint: String? = nil,
        keyEquivalent: String = "",
        keyEquivalentModifierMask: NSEvent.ModifierFlags = [],
        isEnabled: Bool = true,
        isToggle: Bool = false,
        isChecked: Bool = false,
        isWarning: Bool = false,
        kind: Kind = .action,
        perform: (() -> Void)? = nil
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.toolTip = toolTip
        self.shortcutHint = shortcutHint
        self.keyEquivalent = keyEquivalent
        self.keyEquivalentModifierMask = keyEquivalentModifierMask
        self.isEnabled = isEnabled
        self.isToggle = isToggle
        self.isChecked = isChecked
        self.isWarning = isWarning
        self.kind = kind
        self.perform = perform
    }
}

public struct HTDHostCommandSection: Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let items: [HTDHostCommandItem]

    public init(
        id: String,
        title: String,
        systemImage: String,
        items: [HTDHostCommandItem]
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.items = items
    }
}
