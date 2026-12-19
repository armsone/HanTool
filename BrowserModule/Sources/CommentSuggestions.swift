import AppKit
import Foundation
import SwiftUI
import WebKit
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - WKScriptMessageHandler (Weak Bridge)

final class CommentSuggestionsHandler: NSObject, WKScriptMessageHandler {
    weak var model: LoginBrowserModel?
    let sessionToken: Int

    init(model: LoginBrowserModel, sessionToken: Int) {
        self.model = model
        self.sessionToken = sessionToken
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        model?.receiveCommentSuggestionMessage(message, sessionToken: sessionToken)
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
struct GeneratedCommentSuggestions {
    @Guide(description: "한국어일 경우 반드시 정중한 해요체·합니다체 존댓말로 끝나는 따뜻하고 우호적인 첫 번째 추천 댓글 한 문장 (기본 길이, 독자 시점, 차분한 공감, 반말 금지)")
    var first: String

    @Guide(description: "한국어일 경우 반드시 정중한 해요체·합니다체 존댓말로 끝나는 부드럽고 우호적인 두 번째 추천 댓글 한 문장 (기본 길이, 독자 시점, 관련 질문, 반말 금지)")
    var second: String

    @Guide(description: "한국어일 경우 반드시 정중한 해요체·합니다체 존댓말로 끝나는 따뜻하고 우호적인 세 번째 추천 댓글 한 문장 (기본 길이의 약 1.5배, 독자 시점, 구체적 감상, 반말 금지)")
    var third: String

    @Guide(description: "한국어일 경우 반드시 정중한 해요체·합니다체 존댓말로 끝나는 따뜻하고 우호적인 네 번째 추천 댓글 한 문장 (기본 길이의 약 1.5배, 독자 시점, 응원·의견, 반말 금지)")
    var fourth: String
}

@available(macOS 26.0, *)
@Generable
internal struct GeneratedShortCommentSuggestions {
    @Guide(description: "아주 짧은 2~3어절, 약 10자, 독자의 공감, 정중한 해요체")
    var first: String

    @Guide(description: "아주 짧은 2~3어절, 약 10자, 독자의 질문, 정중한 해요체")
    var second: String

    @Guide(description: "짧은 3~4어절, 약 16자, 독자의 감상, 정중한 해요체")
    var third: String

    @Guide(description: "짧은 3~4어절, 약 16자, 독자의 응원, 정중한 해요체")
    var fourth: String
}
#endif

// MARK: - CommentSuggestions Coordinator

@MainActor
final class CommentSuggestions {
    static let worldName = "HTDCommentSuggestions"
    static let handlerName = "htdCommentSuggestions"
    static let menuItemID = NSUserInterfaceItemIdentifier("com.hanstree.HttpsDown.commentSuggestions")

    private struct ContextCapture {
        let eligible: Bool
        let pageURL: String
        let eventTime: TimeInterval
        let uptime: TimeInterval
    }

    private struct TargetRect {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private weak var model: LoginBrowserModel?
    private weak var webView: WKWebView?

    private var clickGeneration = 0
    private var lastContextCapture: ContextCapture?
    private weak var pendingMenuItem: NSMenuItem?
    private var pendingEventTime: TimeInterval = 0
    private var pendingPageURL: String?

    private var requestGeneration = 0
    nonisolated(unsafe) private var activeTask: Task<Void, Never>?
    private var previousSuggestions: [String] = []
    private var lastContextText: String = ""
    private var lastCommentSamples: [String] = []
    private var activeTargetToken: String?
    private var activeTargetFrameInfo: WKFrameInfo?
    private var lastContextFrameInfo: WKFrameInfo?

    private var panel: NSPanel?
    private var hostingView: NSHostingView<CommentSuggestionsPanelView>?
    private var currentState: CommentSuggestionsPanelView.State = .loading
    private var currentRect: TargetRect?
    private var selectedIndex: Int = 0
    nonisolated(unsafe) private var localKeyMonitor: Any?
    nonisolated(unsafe) private var localClickMonitor: Any?
    nonisolated(unsafe) private var repeatSuppressMonitor: Any?

    private static let eventTolerance: TimeInterval = 0.5

    init(model: LoginBrowserModel) {
        self.model = model
    }

    deinit {
        activeTask?.cancel()
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
        }
        if let repeatSuppressMonitor {
            NSEvent.removeMonitor(repeatSuppressMonitor)
        }
    }

    static func install(into ucc: WKUserContentController, model: LoginBrowserModel, sessionToken: Int) {
        let world = WKContentWorld.world(name: worldName)
        ucc.addUserScript(WKUserScript(source: scriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world))
        ucc.add(CommentSuggestionsHandler(model: model, sessionToken: sessionToken), contentWorld: world, name: handlerName)
    }

    func attach(webView: WKWebView) {
        self.webView = webView
    }

    func invalidateAll() {
        let frameInfo = activeTargetFrameInfo
        requestGeneration += 1
        activeTask?.cancel()
        activeTask = nil
        activeTargetToken = nil
        activeTargetFrameInfo = nil
        lastContextText = ""
        lastCommentSamples = []
        previousSuggestions = []
        currentState = .loading
        currentRect = nil
        selectedIndex = 0
        closePanel()
        if let webView {
            let world = WKContentWorld.world(name: Self.worldName)
            webView.evaluateJavaScript("window.__htdCommentSuggestions?.clear?.();", in: frameInfo, in: world) { _ in }
        }
    }

    // MARK: - Context Menu Integration

    func willOpenMenu(_ menu: NSMenu, with event: NSEvent, in webView: WKWebView) {
        self.webView = webView
        clickGeneration += 1
        let generation = clickGeneration
        pendingMenuItem = nil

        for old in menu.items where old.identifier == Self.menuItemID {
            menu.removeItem(old)
        }

        guard let currentURL = webView.url?.absoluteString else { return }

        let hasNativeEditMenu = menu.items.contains { menuItem in
            let id = menuItem.identifier?.rawValue ?? ""
            if id == "WKMenuItemIdentifierPaste"
                || id == "WKMenuItemIdentifierCut"
                || id == "WKMenuItemIdentifierPasteAndMatchStyle" {
                return true
            }
            if let action = menuItem.action {
                let selectorName = NSStringFromSelector(action)
                if selectorName == "paste:"
                    || selectorName == "cut:"
                    || selectorName == "pasteAndMatchStyle:" {
                    return true
                }
            }
            let title = menuItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return title == "붙여넣기"
                || title == "잘라내기"
                || title == "Paste"
                || title == "Cut"
                || title == "Paste and Match Style"
                || title == "붙여넣고 스타일 일치"
        }

        let item = NSMenuItem(title: "추천 댓글", action: #selector(LinkMenuWebView.requestCommentSuggestions(_:)), keyEquivalent: "")
        item.identifier = Self.menuItemID
        item.target = webView
        if let img = NSImage(systemSymbolName: "text.bubble", accessibilityDescription: "추천 댓글") {
            item.image = img
        }
        item.isHidden = !hasNativeEditMenu
        item.isEnabled = hasNativeEditMenu
        menu.addItem(item)

        let eventWall = Date().timeIntervalSince1970 - (ProcessInfo.processInfo.systemUptime - event.timestamp)
        if let c = lastContextCapture,
           abs(c.eventTime - eventWall) <= Self.eventTolerance,
           ProcessInfo.processInfo.systemUptime - c.uptime < 3 {
            lastContextCapture = nil
            item.isHidden = !c.eligible
            item.isEnabled = c.eligible
            return
        }

        pendingMenuItem = item
        pendingEventTime = eventWall
        pendingPageURL = currentURL
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak item] in
            guard let self, let item, generation == self.clickGeneration, self.pendingMenuItem === item else { return }
            self.pendingMenuItem = nil
            if !hasNativeEditMenu {
                item.isHidden = true
                item.isEnabled = false
            }
        }
    }

    func didCloseMenu() {
        clickGeneration += 1
        pendingMenuItem = nil
        lastContextCapture = nil
    }

    func triggerFromContextMenu() {
        guard let webView else { return }
        let frameInfo = lastContextFrameInfo
        lastContextFrameInfo = nil
        let world = WKContentWorld.world(name: Self.worldName)
        webView.evaluateJavaScript("window.__htdCommentSuggestions?.triggerFromContextMenu();", in: frameInfo, in: world) { _ in }
    }

    // MARK: - Message Handling

    func handleMessage(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "contextMenu":
            let eligible = body["eligible"] as? Bool ?? false
            let pageURL = body["pageURL"] as? String ?? ""
            let eventTime = body["eventTime"] as? TimeInterval ?? 0
            let now = Date().timeIntervalSince1970
            guard eventTime <= now + 1, now - eventTime < 3 else { return }

            lastContextFrameInfo = message.frameInfo
            let capture = ContextCapture(eligible: eligible, pageURL: pageURL, eventTime: eventTime, uptime: ProcessInfo.processInfo.systemUptime)
            if let item = pendingMenuItem, abs(eventTime - pendingEventTime) <= Self.eventTolerance {
                pendingMenuItem = nil
                item.isHidden = !eligible
                item.isEnabled = eligible
            } else {
                lastContextCapture = capture
            }

        case "trigger":
            guard let token = body["token"] as? String,
                  let context = body["context"] as? String,
                  let rectDict = body["rect"] as? [String: Any],
                  let x = rectDict["x"] as? Double,
                  let y = rectDict["y"] as? Double,
                  let width = rectDict["width"] as? Double,
                  let height = rectDict["height"] as? Double else { return }

            let commentSamples = (body["commentSamples"] as? [String]) ?? []
            activeTargetFrameInfo = message.frameInfo
            let rect = TargetRect(x: x, y: y, width: width, height: height)
            startSuggestionFlow(token: token, context: context, commentSamples: commentSamples, rect: rect, resetPrevious: true)

        case "dismiss":
            invalidateAll()

        default:
            break
        }
    }

    // MARK: - Generation & Panel

    private func startSuggestionFlow(
        token: String,
        context: String,
        commentSamples: [String],
        rect: TargetRect,
        resetPrevious: Bool
    ) {
        requestGeneration += 1
        let gen = requestGeneration
        activeTask?.cancel()
        activeTargetToken = token
        lastContextText = context
        lastCommentSamples = commentSamples
        if resetPrevious {
            previousSuggestions = []
        }

        showPanel(state: .loading, rect: rect)

        if let unavailableMessage = Self.availabilityErrorMessage() {
            showPanel(state: .unavailable(unavailableMessage), rect: rect)
            return
        }

        let prev = previousSuggestions
        activeTask = Task { [weak self] in
            let result = await Self.generateSuggestions(context: context, previous: prev, commentSamples: commentSamples)
            await MainActor.run {
                guard let self, gen == self.requestGeneration, self.activeTargetToken == token else { return }
                switch result {
                case .success(let items):
                    if items.isEmpty {
                        self.showPanel(state: .error("추천 댓글을 만들지 못했습니다. 다시 시도해 주세요."), rect: rect)
                    } else {
                        for item in items where !self.previousSuggestions.contains(item) {
                            self.previousSuggestions.append(item)
                        }
                        if self.previousSuggestions.count > 12 {
                            self.previousSuggestions = Array(self.previousSuggestions.suffix(12))
                        }
                        self.showPanel(state: .loaded(items), rect: rect)
                    }
                case .failure(let message):
                    self.showPanel(state: .error(message), rect: rect)
                }
            }
        }
    }

    private func regenerateSuggestions(rect: TargetRect) {
        guard let token = activeTargetToken, !lastContextText.isEmpty else { return }
        startSuggestionFlow(token: token, context: lastContextText, commentSamples: lastCommentSamples, rect: rect, resetPrevious: false)
    }

    private func insertSuggestion(_ text: String) {
        guard let webView, let token = activeTargetToken else {
            invalidateAll()
            return
        }
        let escaped: String
        if let data = try? JSONSerialization.data(withJSONObject: [text], options: []),
           let json = String(data: data, encoding: .utf8),
           json.count >= 2 {
            // Strip surrounding [ and ]
            let inner = String(json.dropFirst().dropLast())
            escaped = inner
        } else {
            invalidateAll()
            return
        }
        let tokenJSON: String
        if let data = try? JSONSerialization.data(withJSONObject: [token], options: []),
           let json = String(data: data, encoding: .utf8),
           json.count >= 2 {
            tokenJSON = String(json.dropFirst().dropLast())
        } else {
            invalidateAll()
            return
        }

        let frameInfo = activeTargetFrameInfo
        let world = WKContentWorld.world(name: Self.worldName)
        let js = "window.__htdCommentSuggestions?.insert(\(tokenJSON), \(escaped));"
        webView.evaluateJavaScript(js, in: frameInfo, in: world) { _ in }
        invalidateAll()
    }

    private static func availabilityErrorMessage() -> String? {
        guard #available(macOS 26.0, *) else {
            return "macOS 26 이상에서 사용할 수 있습니다."
        }
        #if canImport(FoundationModels)
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.deviceNotEligible):
            return "이 Mac에서는 추천 댓글을 지원하지 않습니다."
        case .unavailable(.appleIntelligenceNotEnabled):
            return "시스템 설정에서 Apple Intelligence를 켜 주세요."
        case .unavailable(.modelNotReady):
            return "기기 내 모델이 아직 준비 중입니다. 잠시 후 다시 시도해 주세요."
        @unknown default:
            return "추천 댓글을 사용할 수 없습니다."
        }
        #else
        return "이 빌드에서는 추천 댓글을 지원하지 않습니다."
        #endif
    }

    private enum GenerationResult {
        case success([String])
        case failure(String)
    }

    private static func generateSuggestions(
        context: String,
        previous: [String],
        commentSamples: [String]
    ) async -> GenerationResult {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            let guidance = CommentSuggestionPrompt.lengthGuidance(from: commentSamples)
            let useShortSchema = guidance.median <= 15
            let excluded = previous + commentSamples
            let prompt = CommentSuggestionPrompt.make(
                context: context,
                previous: previous,
                commentSamples: commentSamples
            )
            do {
                let session = LanguageModelSession(
                    model: SystemLanguageModel.default,
                    instructions: CommentSuggestionPrompt.instructions
                )
                let rawFirst: [String]
                if useShortSchema {
                    let response = try await session.respond(
                        to: prompt,
                        generating: GeneratedShortCommentSuggestions.self
                    )
                    rawFirst = [response.content.first, response.content.second, response.content.third, response.content.fourth]
                } else {
                    let response = try await session.respond(
                        to: prompt,
                        generating: GeneratedCommentSuggestions.self
                    )
                    rawFirst = [response.content.first, response.content.second, response.content.third, response.content.fourth]
                }
                if Task.isCancelled { return .failure("취소되었습니다.") }

                let firstPool = CommentSuggestionPrompt.finalize(rawFirst, excluding: excluded)
                var selected = CommentSuggestionPrompt.selectBest(firstPool, guidance: guidance)

                let needsLength = CommentSuggestionPrompt.needsLengthRetry(suggestions: selected, guidance: guidance)
                let needsPoliteness = selected.count < 4
                if needsLength || needsPoliteness {
                    let retryPrompt = CommentSuggestionPrompt.make(
                        context: context,
                        previous: previous,
                        commentSamples: commentSamples,
                        lengthRetry: needsLength,
                        politenessRetry: needsPoliteness
                    )
                    let retrySession = useShortSchema
                        ? LanguageModelSession(
                            model: SystemLanguageModel.default,
                            instructions: CommentSuggestionPrompt.instructions
                        )
                        : session
                    let rawRetry: [String]?
                    if useShortSchema {
                        rawRetry = (try? await retrySession.respond(
                            to: retryPrompt,
                            generating: GeneratedShortCommentSuggestions.self
                        )).map { [$0.content.first, $0.content.second, $0.content.third, $0.content.fourth] }
                    } else {
                        rawRetry = (try? await retrySession.respond(
                            to: retryPrompt,
                            generating: GeneratedCommentSuggestions.self
                        )).map { [$0.content.first, $0.content.second, $0.content.third, $0.content.fourth] }
                    }
                    if Task.isCancelled { return .failure("취소되었습니다.") }
                    if let rawRetry {
                        let retryPool = CommentSuggestionPrompt.finalize(rawRetry, excluding: excluded)
                        selected = CommentSuggestionPrompt.selectBest(firstPool + retryPool, guidance: guidance)
                    }
                }
                return .success(Array(selected.prefix(4)))
            } catch {
                if Task.isCancelled { return .failure("취소되었습니다.") }
                return .failure("추천 댓글을 만들지 못했습니다. 다시 시도해 주세요.")
            }
        }
        #endif
        return .failure("추천 댓글을 사용할 수 없습니다.")
    }

    // MARK: - Floating Panel UI

    private func showPanel(state: CommentSuggestionsPanelView.State, rect: TargetRect) {
        guard let webView, !webView.isHidden, let parentWindow = webView.window else { return }

        currentState = state
        currentRect = rect
        if case .loaded = state {
            selectedIndex = 0
        }

        let view = makePanelView(state: state, rect: rect, selectedIndex: selectedIndex)

        if let panel, let hostingView {
            hostingView.rootView = view
            positionPanel(panel, hostingView: hostingView, webView: webView, parentWindow: parentWindow, rect: rect)
            if !panel.isVisible {
                parentWindow.addChildWindow(panel, ordered: .above)
                panel.orderFront(nil)
            }
        } else {
            let hosting = NSHostingView(rootView: view)
            hosting.translatesAutoresizingMaskIntoConstraints = false
            let newPanel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 160),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newPanel.isFloatingPanel = true
            newPanel.becomesKeyOnlyIfNeeded = true
            newPanel.backgroundColor = .clear
            newPanel.isOpaque = false
            newPanel.hasShadow = true
            newPanel.contentView = hosting

            self.panel = newPanel
            self.hostingView = hosting
            positionPanel(newPanel, hostingView: hosting, webView: webView, parentWindow: parentWindow, rect: rect)
            parentWindow.addChildWindow(newPanel, ordered: .above)
            newPanel.orderFront(nil)
            installMonitors()
        }
    }

    private func positionPanel(
        _ panel: NSPanel,
        hostingView: NSHostingView<CommentSuggestionsPanelView>,
        webView: WKWebView,
        parentWindow: NSWindow,
        rect: TargetRect
    ) {
        let fitting = hostingView.fittingSize
        let panelWidth = max(280, min(360, fitting.width > 0 ? fitting.width : 320))
        let panelHeight = max(84, min(340, fitting.height > 0 ? fitting.height : 180))

        // WKWebView is flipped (origin top-left) in CSS coordinates.
        let viewRect = NSRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        let windowRect = webView.convert(viewRect, to: nil)
        let screenRect = parentWindow.convertToScreen(windowRect)

        let screenFrame = parentWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX = screenRect.minX
        if originX + panelWidth > screenFrame.maxX - 8 {
            originX = screenFrame.maxX - panelWidth - 8
        }
        if originX < screenFrame.minX + 8 {
            originX = screenFrame.minX + 8
        }

        // Prefer placing right above the input field.
        var originY = screenRect.maxY + 8
        if originY + panelHeight > screenFrame.maxY - 8 {
            originY = screenRect.minY - panelHeight - 8
        }
        if originY < screenFrame.minY + 8 {
            originY = screenFrame.minY + 8
        }

        panel.setFrame(NSRect(x: originX, y: originY, width: panelWidth, height: panelHeight), display: true)
    }

    private func closePanel() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
        panel = nil
        hostingView = nil
    }

    private func makePanelView(state: CommentSuggestionsPanelView.State, rect: TargetRect, selectedIndex: Int) -> CommentSuggestionsPanelView {
        CommentSuggestionsPanelView(
            state: state,
            selectedIndex: selectedIndex,
            onSelect: { [weak self] text in
                self?.insertSuggestion(text)
            },
            onRefresh: { [weak self] in
                self?.regenerateSuggestions(rect: rect)
            },
            onClose: { [weak self] in
                self?.invalidateAll()
            }
        )
    }

    private func updatePanelSelection() {
        guard let hostingView, let rect = currentRect else { return }
        hostingView.rootView = makePanelView(state: currentState, rect: rect, selectedIndex: selectedIndex)
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53 { // Esc
            invalidateAll()
            return nil
        }

        let hasModifiers = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty

        if event.keyCode == 36 || event.keyCode == 76 { // Return or Keypad Enter
            if event.isARepeat {
                return nil
            }
            if !hasModifiers, case .loaded(let items) = currentState, !items.isEmpty {
                let itemCount = min(items.count, 4)
                if selectedIndex >= 0 && selectedIndex < itemCount {
                    let targetWindow = self.webView?.window ?? event.window
                    let keyCode = event.keyCode
                    insertSuggestion(items[selectedIndex])
                    installRepeatSuppressMonitor(keyCode: keyCode, window: targetWindow)
                } else if selectedIndex == itemCount, let rect = currentRect {
                    regenerateSuggestions(rect: rect)
                }
            } else if !hasModifiers, case .error = currentState, let rect = currentRect {
                regenerateSuggestions(rect: rect)
            }
            return nil
        }

        if !hasModifiers, case .loaded(let items) = currentState, !items.isEmpty {
            let total = min(items.count, 4) + 1
            if event.keyCode == 126 { // Up Arrow
                selectedIndex = (selectedIndex - 1 + total) % total
                updatePanelSelection()
                return nil
            }
            if event.keyCode == 125 { // Down Arrow
                selectedIndex = (selectedIndex + 1) % total
                updatePanelSelection()
                return nil
            }
        }

        return event
    }

    private func installMonitors() {
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let panel = self.panel, panel.isVisible else { return event }
                guard event.window === panel || event.window === self.webView?.window else { return event }
                return self.handleKeyDown(event)
            }
        }
        if localClickMonitor == nil {
            localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let panel = self.panel else { return event }
                if event.window !== panel {
                    self.invalidateAll()
                }
                return event
            }
        }
    }

    private func installRepeatSuppressMonitor(keyCode: UInt16, window: NSWindow?) {
        removeRepeatSuppressMonitor()
        guard let window else { return }
        repeatSuppressMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self, weak window] event in
            guard let self else { return event }
            guard let window, event.window === window, event.keyCode == keyCode else {
                return event
            }
            if event.type == .keyDown {
                if event.isARepeat {
                    return nil
                }
                self.removeRepeatSuppressMonitor()
                return event
            }
            if event.type == .keyUp {
                self.removeRepeatSuppressMonitor()
                return event
            }
            return event
        }
    }

    private func removeRepeatSuppressMonitor() {
        if let repeatSuppressMonitor {
            NSEvent.removeMonitor(repeatSuppressMonitor)
            self.repeatSuppressMonitor = nil
        }
    }

    // MARK: - Isolated World Script

    private static let scriptSource: String = """
    (function() {
      if (window.__htdCommentSuggestions) return;
      const HANDLER = 'htdCommentSuggestions';
      let lastContextTarget = null;
      let activeTargets = new Map();
      let tokenSeq = 0;
      let recentBrackets = { target: null, count: 0, time: 0 };

      function post(payload) {
        try {
          window.webkit?.messageHandlers?.[HANDLER]?.postMessage(payload);
        } catch (e) {}
      }

      function isSensitiveField(el) {
        if (!el || el.nodeType !== 1) return true;
        const tag = (el.tagName || '').toLowerCase();
        if (tag === 'input') {
          const type = (el.getAttribute('type') || 'text').toLowerCase();
          if (type !== 'text' && type !== '') return true;
        } else if (tag !== 'textarea' && !el.isContentEditable) {
          return true;
        }
        if (el.disabled || el.readOnly) return true;
        if (el.getAttribute('aria-disabled') === 'true' || el.getAttribute('aria-readonly') === 'true') return true;

        const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (/(password|one-time-code|cc-|credit|card|cvv|cvc|ssn|pin)/.test(ac)) return true;

        const hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.getAttribute('aria-label') || '') + ' ' + (el.placeholder || '')).toLowerCase();
        if (/(password|passwd|passcode|otp|pin|cvv|cvc|secret|암호|비밀번호|인증번호|보안코드|핀번호|비밀코드|일회용)/.test(hint)) return true;

        return false;
      }

      function isVisible(el) {
        if (!el || !el.getClientRects) return false;
        const rects = el.getClientRects();
        if (!rects || rects.length === 0) return false;
        const style = window.getComputedStyle(el);
        return style.display !== 'none' && style.visibility !== 'hidden';
      }

      function isEligible(el) {
        return !isSensitiveField(el) && isVisible(el);
      }

      function resolveEditableTarget(start) {
        let el = start;
        while (el && el.nodeType === 1) {
          const tag = (el.tagName || '').toLowerCase();
          if (tag === 'textarea' || tag === 'input' || el.isContentEditable) {
            return el;
          }
          el = el.parentElement;
        }
        return null;
      }

      function scrubPII(text) {
        return (text || '')
          .replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}/g, '[이메일]')
          .replace(/(?:\\+?\\d{1,3}[-.\\s]?)?(?:\\(?\\d{2,4}\\)?[-.\\s]?)\\d{3,4}[-.\\s]?\\d{4}/g, '[전화번호]');
      }

      function extractBalancedContext() {
        const title = (document.title || '').trim().slice(0, 140);
        const skipTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'FORM', 'INPUT', 'TEXTAREA', 'SELECT', 'BUTTON', 'TIME', 'NAV', 'MENU', 'BLOCKQUOTE', 'Q']);
        const noisePattern = /(?:^|[-_\\s])(author|writer|nickname|nick|profile|avatar|date|time|ago|timestamp|vote|like|dislike|up|down|recomm|sympathy|count|score|menu|more|action|btn|button|control|tool|toolbar|quote|cite|reply[-_]?to|parent)(?:$|[-_\\s])/i;

        function isIgnoredElement(el, excludeNoise) {
          if (!el || el.nodeType !== 1) return false;
          if (skipTags.has(el.tagName)) return true;
          if (el.isContentEditable) return true;
          if (el.hidden || el.getAttribute('aria-hidden') === 'true') return true;
          const role = (el.getAttribute('role') || '').toLowerCase();
          if (role === 'textbox' || role === 'menu' || role === 'menubar' || role === 'toolbar') return true;
          if (!isVisible(el)) return true;
          if (excludeNoise) {
            const cls = typeof el.className === 'string' ? el.className : '';
            const id = el.id || '';
            if (noisePattern.test(cls) || noisePattern.test(id)) return true;
          }
          return false;
        }

        function cleanText(node, limit, excludeNoise) {
          if (!node) return '';
          let out = '';
          const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT, {
            acceptNode: function(n) {
              let p = n.parentElement;
              while (p && p !== node) {
                if (isIgnoredElement(p, excludeNoise)) return NodeFilter.FILTER_REJECT;
                p = p.parentElement;
              }
              return NodeFilter.FILTER_ACCEPT;
            }
          });
          let cur;
          while ((cur = walker.nextNode())) {
            const t = (cur.nodeValue || '').replace(/\\s+/g, ' ').trim();
            if (!t) continue;
            if (out.length + t.length + 1 > limit) {
              out += (out ? ' ' : '') + t.slice(0, Math.max(0, limit - out.length - 1));
              break;
            }
            out += (out ? ' ' : '') + t;
          }
          return out.trim();
        }

        const mainNode = document.querySelector('article, main, [role="main"]') || document.body;
        const bodyText = cleanText(mainNode, 1100, false);

        const commentSelectors = [
          '[class*="comment" i]',
          '[id*="comment" i]',
          '[class*="reply" i]',
          '[id*="reply" i]',
          '[class*="review" i]',
          '[data-comment-id]',
          '[data-reply-id]'
        ].join(', ');
        const rawCandidates = Array.from(document.querySelectorAll(commentSelectors)).slice(0, 60);
        const visibleCandidates = rawCandidates.filter(function(el) {
          if (!el || el.nodeType !== 1) return false;
          if (el.closest('form, input, textarea, [contenteditable="true"], [role="textbox"]')) return false;
          return isVisible(el);
        });
        const leafCandidates = visibleCandidates.filter(function(el) {
          return !visibleCandidates.some(function(other) {
            return other !== el && el.contains(other);
          });
        });

        const commentSamples = [];
        const seenComments = new Set();
        let commentsText = '';
        for (const cn of leafCandidates) {
          if (commentSamples.length >= 15) break;
          const t = scrubPII(cleanText(cn, 300, true));
          if (!t || t.length < 2) continue;
          const key = t.toLowerCase();
          if (seenComments.has(key)) continue;
          seenComments.add(key);
          if (commentsText.length + t.length + 3 > 1100) break;
          commentSamples.push(t);
          commentsText += (commentsText ? '\\n- ' : '- ') + t;
        }

        let parts = [];
        if (title) parts.push('제목: ' + title);
        if (bodyText) parts.push('본문: ' + bodyText);
        if (commentsText) parts.push('기존 댓글:\\n' + commentsText);
        const context = scrubPII(parts.join('\\n\\n')).slice(0, 2600);
        return { context: context, commentSamples: commentSamples };
      }

      function registerTarget(el) {
        tokenSeq += 1;
        const token = 't_' + tokenSeq;
        let selectionStart = null;
        let selectionEnd = null;
        const tag = (el.tagName || '').toLowerCase();
        if (tag === 'textarea' || tag === 'input') {
          selectionStart = typeof el.selectionStart === 'number' ? el.selectionStart : el.value.length;
          selectionEnd = typeof el.selectionEnd === 'number' ? el.selectionEnd : selectionStart;
        } else if (el.isContentEditable) {
          const sel = window.getSelection();
          if (sel && sel.rangeCount > 0) {
            const r = sel.getRangeAt(0);
            if (el.contains(r.startContainer)) {
              selectionStart = r.cloneRange();
            }
          }
        }
        activeTargets.set(token, { el, selectionStart, selectionEnd });
        if (activeTargets.size > 8) {
          const firstKey = activeTargets.keys().next().value;
          activeTargets.delete(firstKey);
        }
        return token;
      }

      function getAdjustedRect(el) {
        const rect = el.getBoundingClientRect();
        let x = rect.left;
        let y = rect.top;
        let win = window;
        while (win && win !== win.top) {
          try {
            const fe = win.frameElement;
            if (!fe) break;
            const fr = fe.getBoundingClientRect();
            x += fr.left;
            y += fr.top;
            win = win.parent;
          } catch (e) {
            break;
          }
        }
        return { x: x, y: y, width: rect.width, height: rect.height };
      }

      function setNativeValue(el, value) {
        const proto = el.tagName === 'TEXTAREA' ? window.HTMLTextAreaElement?.prototype : window.HTMLInputElement?.prototype;
        const desc = proto ? Object.getOwnPropertyDescriptor(proto, 'value') : null;
        if (desc && typeof desc.set === 'function') {
          desc.set.call(el, value);
        } else {
          el.value = value;
        }
      }

      function dispatchInput(el, inputType, data) {
        try {
          el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: inputType || 'insertText', data: data ?? null }));
        } catch (e) {
          el.dispatchEvent(new Event('input', { bubbles: true }));
        }
      }

      function triggerForElement(el) {
        if (!isEligible(el)) return;
        const rect = getAdjustedRect(el);
        const token = registerTarget(el);
        const extracted = extractBalancedContext();
        post({
          type: 'trigger',
          token: token,
          context: extracted.context,
          commentSamples: extracted.commentSamples,
          rect: rect
        });
      }

      document.addEventListener('contextmenu', function(e) {
        if (!e.isTrusted) return;
        const target = resolveEditableTarget(e.target);
        const eligible = !!(target && isEligible(target));
        lastContextTarget = eligible ? target : null;
        post({
          type: 'contextMenu',
          eligible: eligible,
          pageURL: window.location.href,
          eventTime: Date.now() / 1000
        });
      }, true);

      document.addEventListener('input', function(e) {
        if (!e.isTrusted) return;
        const target = resolveEditableTarget(e.target);
        if (!target || !isEligible(target)) {
          recentBrackets = { target: null, count: 0, time: 0 };
          return;
        }

        if (e.isComposing || e.inputType === 'insertFromPaste' || e.inputType === 'insertFromDrop') {
          recentBrackets = { target: null, count: 0, time: 0 };
          post({ type: 'dismiss' });
          return;
        }

        if (e.inputType === 'insertText' && e.data === ']') {
          const now = Date.now();
          if (recentBrackets.target === target && now - recentBrackets.time < 1500) {
            recentBrackets.count += 1;
          } else {
            recentBrackets = { target: target, count: 1, time: now };
          }
          recentBrackets.time = now;

          if (recentBrackets.count >= 3) {
            recentBrackets = { target: null, count: 0, time: 0 };
            const tag = (target.tagName || '').toLowerCase();
            if (tag === 'textarea' || tag === 'input') {
              const pos = typeof target.selectionStart === 'number' ? target.selectionStart : target.value.length;
              if (pos >= 3 && target.value.slice(pos - 3, pos) === ']]]') {
                const nextVal = target.value.slice(0, pos - 3) + target.value.slice(pos);
                setNativeValue(target, nextVal);
                if (typeof target.setSelectionRange === 'function') {
                  target.setSelectionRange(pos - 3, pos - 3);
                }
                dispatchInput(target, 'deleteContentBackward', null);
                triggerForElement(target);
                return;
              }
            } else if (target.isContentEditable) {
              const sel = window.getSelection();
              if (sel && sel.rangeCount > 0) {
                const range = sel.getRangeAt(0);
                const node = range.startContainer;
                const offset = range.startOffset;
                if (node && node.nodeType === 3 && offset >= 3 && node.nodeValue.slice(offset - 3, offset) === ']]]') {
                  const delRange = document.createRange();
                  delRange.setStart(node, offset - 3);
                  delRange.setEnd(node, offset);
                  delRange.deleteContents();
                  sel.removeAllRanges();
                  sel.addRange(delRange);
                  target.dispatchEvent(new Event('input', { bubbles: true }));
                  triggerForElement(target);
                  return;
                }
              }
            }
          }
        } else {
          recentBrackets = { target: null, count: 0, time: 0 };
          post({ type: 'dismiss' });
        }
      }, true);

      document.addEventListener('focusin', function(e) {
        if (activeTargets.size === 0) return;
        const target = resolveEditableTarget(e.target);
        for (const entry of activeTargets.values()) {
          if (entry.el === target) return;
        }
        recentBrackets = { target: null, count: 0, time: 0 };
        post({ type: 'dismiss' });
      }, true);

      document.addEventListener('blur', function(e) {
        if (activeTargets.size === 0) return;
        const target = resolveEditableTarget(e.target);
        for (const entry of activeTargets.values()) {
          if (entry.el === target) {
            recentBrackets = { target: null, count: 0, time: 0 };
            post({ type: 'dismiss' });
            return;
          }
        }
      }, true);

      window.addEventListener('pagehide', function() {
        recentBrackets = { target: null, count: 0, time: 0 };
        activeTargets.clear();
        post({ type: 'dismiss' });
      });

      window.addEventListener('beforeunload', function() {
        recentBrackets = { target: null, count: 0, time: 0 };
        activeTargets.clear();
        post({ type: 'dismiss' });
      });

      window.__htdCommentSuggestions = {
        clear: function() {
          activeTargets.clear();
          recentBrackets = { target: null, count: 0, time: 0 };
        },
        triggerFromContextMenu: function() {
          const target = lastContextTarget;
          lastContextTarget = null;
          if (target && target.isConnected && isEligible(target)) {
            triggerForElement(target);
          }
        },
        insert: function(token, text) {
          const entry = activeTargets.get(token);
          activeTargets.delete(token);
          if (!entry || !entry.el || !entry.el.isConnected || !isEligible(entry.el)) return;
          const el = entry.el;
          const tag = (el.tagName || '').toLowerCase();
          el.focus();
          if (tag === 'textarea' || tag === 'input') {
            const rawPos = typeof el.selectionEnd === 'number'
              ? el.selectionEnd
              : (typeof entry.selectionEnd === 'number' ? entry.selectionEnd : el.value.length);
            const pos = Math.max(0, Math.min(el.value.length, rawPos));
            const before = el.value.slice(0, pos);
            const after = el.value.slice(pos);
            const needsSpace = before.length > 0 && !/\\s$/.test(before);
            const inserted = (needsSpace ? ' ' : '') + text;
            setNativeValue(el, before + inserted + after);
            const nextPos = pos + inserted.length;
            if (typeof el.setSelectionRange === 'function') {
              el.setSelectionRange(nextPos, nextPos);
            }
            dispatchInput(el, 'insertText', inserted);
          } else if (el.isContentEditable) {
            const sel = window.getSelection();
            let range = (sel && sel.rangeCount > 0 && el.contains(sel.getRangeAt(0).startContainer))
              ? sel.getRangeAt(0).cloneRange()
              : null;
            if (!range && entry.selectionStart && entry.selectionStart instanceof Range && el.contains(entry.selectionStart.startContainer)) {
              range = entry.selectionStart.cloneRange();
            }
            if (range) {
              range.collapse(false);
              const textNode = document.createTextNode(text);
              range.insertNode(textNode);
              range.setStartAfter(textNode);
              range.collapse(true);
              if (sel) {
                sel.removeAllRanges();
                sel.addRange(range);
              }
            } else {
              el.appendChild(document.createTextNode((el.textContent ? ' ' : '') + text));
            }
            dispatchInput(el, 'insertText', text);
          }
        }
      };
    })();
    """
}

// MARK: - SwiftUI Panel View

struct CommentSuggestionsPanelView: View {
    enum State: Equatable {
        case loading
        case loaded([String])
        case unavailable(String)
        case error(String)
    }

    let state: State
    let selectedIndex: Int
    let onSelect: (String) -> Void
    let onRefresh: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch state {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("추천 댓글을 만드는 중...")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    closeButton
                }

            case .loaded(let items):
                let visibleItems = Array(items.prefix(4))
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(visibleItems.enumerated()), id: \.offset) { index, item in
                        let isSelected = selectedIndex == index
                        Button {
                            onSelect(item)
                        } label: {
                            Text(item)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.05),
                                    in: RoundedRectangle(cornerRadius: 8)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(isSelected ? Color.accentColor.opacity(0.55) : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    let isRefreshSelected = selectedIndex == visibleItems.count
                    Button("다른 댓글 추천") {
                        onRefresh()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isRefreshSelected ? Color.accentColor.opacity(0.7) : Color.clear, lineWidth: 1.5)
                    )
                    Spacer()
                    closeButton
                }

            case .unavailable(let message):
                HStack(alignment: .top, spacing: 8) {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    closeButton
                }

            case .error(let message):
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        closeButton
                    }
                    HStack {
                        Button("다시 추천") {
                            onRefresh()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                    }
                }
            }
        }
        .padding(10)
        .frame(width: 320)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    private var closeButton: some View {
        Button {
            onClose()
        } label: {
            Image(systemName: "xmark")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(4)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("닫기")
    }
}
