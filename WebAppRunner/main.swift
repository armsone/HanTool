// 한툴 "앱으로 설치"로 만든 독립 웹 앱의 실행기. 탭·주소창 없는 창 하나에 지정한 주소를 연다.
// 앱마다 번들 식별자가 달라 쿠키·사이트 저장소·창 크기가 서로(그리고 한툴과) 분리된다.
// 한툴 프로세스와 무관하게 동작하며, 웹페이지에는 어떤 네이티브 브리지도 주지 않는다.
import AppKit
import WebKit
import UniformTypeIdentifiers

private struct WebAppConfig: Decodable {
    let name: String
    let url: String
}

private func webURL(_ url: URL?) -> Bool {
    guard let scheme = url?.scheme?.lowercased() else { return false }
    return scheme == "http" || scheme == "https"
}

private final class Page: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, NSWindowDelegate {
    let window: NSWindow
    let webView: WKWebView
    private var titleWatch: NSKeyValueObservation?
    private var urlWatch: NSKeyValueObservation?
    private unowned let app: Runner
    private var failedURL: URL?

    init(app: Runner, configuration: WKWebViewConfiguration, main: Bool) {
        self.app = app
        webView = WKWebView(frame: .zero, configuration: configuration)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 360, height: 300)
        window.contentView = webView
        window.delegate = self
        window.center()
        if main { window.setFrameAutosaveName("main") }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        titleWatch = webView.observe(\.title) { [weak self] _, _ in self?.updateTitle() }
        urlWatch = webView.observe(\.url) { [weak self] _, _ in self?.updateTitle() }
        updateTitle()
    }

    /// 주소창이 없으므로 시작 사이트를 벗어나면 현재 서버 이름을 창 제목에 보인다.
    private func updateTitle() {
        let host = webView.url?.host ?? ""
        let title = String((webView.title ?? "").prefix(120))
        let base = title.isEmpty ? app.config.name : title
        window.title = host.isEmpty || host.lowercased() == app.startURL.host?.lowercased() ? base : "\(base) — \(host)"
    }

    func windowWillClose(_ notification: Notification) { app.closed(self) }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return decisionHandler(.cancel) }
        if ["http", "https", "about", "blob", "data"].contains(scheme) {
            return decisionHandler(action.shouldPerformDownload ? .download : .allow)
        }
        decisionHandler(.cancel)
        guard !["file", "javascript"].contains(scheme) else { return }
        let alert = NSAlert()
        alert.messageText = "다른 앱으로 열까요?"
        alert.informativeText = "이 페이지가 ‘\(String(scheme.prefix(30)))’ 주소를 열려고 합니다."
        alert.addButton(withTitle: "취소")
        alert.addButton(withTitle: "열기")
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let attachment = disposition.lowercased().hasPrefix("attachment")
        decisionHandler(!response.canShowMIMEType || attachment ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return completionHandler(nil) }
        // 저장 창에서 바꾸기를 확인한 경우에만 기존 파일을 치운다(WebKit은 이미 있는 파일에 쓰지 않는다).
        if FileManager.default.fileExists(atPath: url.path) { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
        completionHandler(url)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        // 취소(-999)와 다운로드 전환(102)은 오류가 아니다.
        guard e.code != NSURLErrorCancelled, !(e.domain == "WebKitErrorDomain" && e.code == 102) else { return }
        failedURL = e.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        let alert = NSAlert()
        alert.messageText = "페이지를 열 수 없습니다"
        alert.informativeText = e.localizedDescription
        alert.addButton(withTitle: "다시 시도")
        alert.addButton(withTitle: "닫기")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard let self = self, answer == .alertFirstButtonReturn else { return }
            self.webView.load(URLRequest(url: self.failedURL ?? self.app.startURL))
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }

    /// NAS 등의 기본 인증. 입력한 값은 이 실행 동안만 쓰고 파일에 남기지 않는다. 인증서 검사는 시스템 기본 그대로다.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(space.authenticationMethod) else {
            return completionHandler(.performDefaultHandling, nil)
        }
        let user = NSTextField(frame: NSRect(x: 0, y: 32, width: 260, height: 24))
        let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        user.placeholderString = "사용자 이름"
        password.placeholderString = "암호"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(user)
        box.addSubview(password)
        let alert = NSAlert()
        alert.messageText = "\(space.host):\(space.port) 로그인"
        alert.informativeText = space.protocol == "https" ? "암호화된 연결입니다." : "암호화되지 않은 연결입니다."
        alert.accessoryView = box
        alert.addButton(withTitle: "로그인")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = user
        guard alert.runModal() == .alertFirstButtonReturn else { return completionHandler(.cancelAuthenticationChallenge, nil) }
        completionHandler(.useCredential, URLCredential(user: user.stringValue, password: password.stringValue, persistence: .forSession))
    }

    // MARK: UI

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let url = action.request.url
        guard url == nil || url?.absoluteString.isEmpty == true || webURL(url) || url?.scheme == "about" else { return nil }
        return app.openChild(configuration).webView
    }

    func webViewDidClose(_ webView: WKWebView) { window.close() }

    private func panel(_ message: String, _ frame: WKFrameInfo, buttons: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = frame.securityOrigin.host.isEmpty ? app.config.name : frame.securityOrigin.host
        alert.informativeText = String(message.prefix(2000))
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        panel(message, frame, buttons: ["확인"]).beginSheetModal(for: window) { _ in completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        panel(message, frame, buttons: ["확인", "취소"]).beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultText ?? ""
        let alert = panel(prompt, frame, buttons: ["확인", "취소"])
        alert.accessoryView = field
        alert.beginSheetModal(for: window) { completionHandler($0 == .alertFirstButtonReturn ? field.stringValue : nil) }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping ([URL]?) -> Void) {
        let open = NSOpenPanel()
        open.allowsMultipleSelection = parameters.allowsMultipleSelection
        open.canChooseDirectories = parameters.allowsDirectories
        open.beginSheetModal(for: window) { completionHandler($0 == .OK ? open.urls : nil) }
    }

    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                 type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.deny)
    }
}

private final class Runner: NSObject, NSApplicationDelegate {
    let config: WebAppConfig
    let startURL: URL
    private var main: Page?
    private var children: [Page] = []

    init(config: WebAppConfig, startURL: URL) {
        self.config = config
        self.startURL = startURL
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.applicationNameForUserAgent = SystemSafariVersion.applicationName
        configuration.preferences.isElementFullscreenEnabled = true
        let page = Page(app: self, configuration: configuration, main: true)
        main = page
        page.webView.load(URLRequest(url: startURL))
        page.window.makeKeyAndOrderFront(nil)   // 앞으로 가져오는 것은 여는 쪽(Finder·Dock·한툴)의 활성화를 따른다.
    }

    func openChild(_ configuration: WKWebViewConfiguration) -> Page {
        let page = Page(app: self, configuration: configuration, main: false)
        page.window.setContentSize(NSSize(width: 720, height: 720))
        page.window.center()
        children.append(page)
        page.window.makeKeyAndOrderFront(nil)
        return page
    }

    func closed(_ page: Page) {
        DispatchQueue.main.async { self.children.removeAll { $0 === page } }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private var active: WKWebView? {
        ([main].compactMap { $0 } + children).first { $0.window.isKeyWindow }?.webView ?? main?.webView
    }

    @objc private func reload() { active?.reload() }
    @objc private func back() { active?.goBack() }
    @objc private func forward() { active?.goForward() }
    @objc private func goHome() {
        main?.window.makeKeyAndOrderFront(nil)
        main?.webView.load(URLRequest(url: startURL))
    }
    @objc private func zoomIn() { if let w = active { w.pageZoom = min(3, w.pageZoom * 1.1) } }
    @objc private func zoomOut() { if let w = active { w.pageZoom = max(0.5, w.pageZoom / 1.1) } }
    @objc private func zoomReset() { active?.pageZoom = 1 }

    @objc private func changeIcon() {
        let panel = NSOpenPanel()
        panel.message = "이 앱의 아이콘으로 쓸 그림 파일을 고르세요."
        panel.prompt = "아이콘 변경"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let data = try? Data(contentsOf: url), let image = WebAppIcon.image(from: data) else {
                throw WebAppIcon.Failure(message: "이 그림은 쓸 수 없습니다. 4MB·4096px 이하의 그림을 골라 주세요.")
            }
            try WebAppIcon.replace(image, in: Bundle.main.bundleURL)
            NSApp.applicationIconImage = image
        } catch {
            let alert = NSAlert()
            alert.messageText = "아이콘을 바꾸지 못했습니다"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func buildMenu() {
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            bar.addItem(item)
            return menu
        }
        func add(_ menu: NSMenu, _ title: String, _ action: Selector, _ key: String, own: Bool = false) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            if own { item.target = self }
        }
        let app = submenu(config.name)
        add(app, "아이콘 변경…", #selector(changeIcon), "", own: true)
        app.addItem(.separator())
        add(app, "\(config.name) 가리기", #selector(NSApplication.hide(_:)), "h")
        add(app, "\(config.name) 종료", #selector(NSApplication.terminate(_:)), "q")
        let edit = submenu("편집")
        add(edit, "실행 취소", Selector(("undo:")), "z")
        add(edit, "다시 실행", Selector(("redo:")), "Z")
        add(edit, "잘라내기", #selector(NSText.cut(_:)), "x")
        add(edit, "복사", #selector(NSText.copy(_:)), "c")
        add(edit, "붙여넣기", #selector(NSText.paste(_:)), "v")
        add(edit, "전체 선택", #selector(NSText.selectAll(_:)), "a")
        let view = submenu("보기")
        add(view, "새로 고침", #selector(reload), "r", own: true)
        add(view, "뒤로", #selector(back), "[", own: true)
        add(view, "앞으로", #selector(forward), "]", own: true)
        add(view, "처음 주소로", #selector(goHome), "H", own: true)
        add(view, "확대", #selector(zoomIn), "+", own: true)
        add(view, "축소", #selector(zoomOut), "-", own: true)
        add(view, "실제 크기", #selector(zoomReset), "0", own: true)
        let window = submenu("윈도우")
        add(window, "최소화", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(window, "닫기", #selector(NSWindow.performClose(_:)), "w")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = window
    }
}

/// 시작 주소는 앱 번들이 아니라 사용자 전용 파일(0600)에 있다. 앱 식별자의 마지막 부분이 파일 이름이다.
private func loadConfig() -> (WebAppConfig, URL)? {
    let prefix = "com.hantool.webapp."
    guard let identifier = Bundle.main.bundleIdentifier, identifier.hasPrefix(prefix),
          let id = UUID(uuidString: String(identifier.dropFirst(prefix.count))),
          let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
          let data = try? Data(contentsOf: support.appendingPathComponent("HanToolWebApps/\(id.uuidString).json")),
          let config = try? JSONDecoder().decode(WebAppConfig.self, from: data),
          let url = URL(string: config.url), webURL(url), url.user == nil, url.password == nil
    else { return nil }
    return (config, url)
}

let application = NSApplication.shared
application.setActivationPolicy(.regular)
if let (config, url) = loadConfig() {
    let runner = Runner(config: config, startURL: url)
    application.delegate = runner
    withExtendedLifetime(runner) { application.run() }
} else {
    let alert = NSAlert()
    alert.messageText = "이 웹 앱의 설정을 찾을 수 없습니다"
    alert.informativeText = "한툴에서 ‘앱으로 설치’를 다시 실행해 주세요."
    application.activate(ignoringOtherApps: true)
    alert.runModal()
}
