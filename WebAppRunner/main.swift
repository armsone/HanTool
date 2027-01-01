// 한툴 "앱으로 설치"로 만든 웹 앱의 실행기. 기본은 한툴에 앱 ID만 넘겨 한툴 브라우저의 전용 창을 열게 하고,
// 앱 이름·아이콘의 Dock 항목으로 남아 다시 누르면 그 창을 앞으로 가져온다.
// "별도 계정"을 고른 앱은 예전처럼 탭·주소창 없는 자체 창을 쓴다. 이 창의 쿠키·사이트 저장소는 앱마다(그리고 한툴과)
// 분리되며, 웹페이지에는 어떤 네이티브 브리지도 주지 않는다.
import AppKit
import WebKit
import UniformTypeIdentifiers

private struct WebAppConfig: Decodable {
    let name: String
    let url: String
    let account: String?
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
        let shown = host.isEmpty || host.lowercased() == app.startURL.host?.lowercased() ? base : "\(base) — \(host)"
        window.title = shown + " — 별도 계정"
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

private let hostIdentifier = "com.local.screentranslator"

private func appID() -> UUID? {
    let prefix = "com.hantool.webapp."
    guard let identifier = Bundle.main.bundleIdentifier, identifier.hasPrefix(prefix) else { return nil }
    return UUID(uuidString: String(identifier.dropFirst(prefix.count)))
}

private func configURL(_ id: UUID) -> URL? {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent("HanToolWebApps/\(id.uuidString).json")
}

private final class Runner: NSObject, NSApplicationDelegate {
    let config: WebAppConfig
    let startURL: URL
    private var main: Page?
    private var children: [Page] = []

    let id: UUID
    /// 지금 한툴에 전용 창을 맡긴 상태인지.
    private var hosted = false
    private var lastRequest = Date.distantPast
    private var terminationReplied = false

    init(id: UUID, config: WebAppConfig, startURL: URL) {
        self.id = id
        self.config = config
        self.startURL = startURL
    }

    /// 한툴의 "설치한 앱"에서 바꿀 수 있으므로 열 때마다 다시 읽는다.
    private var separateAccount: Bool { loadConfig()?.0.account == "separate" }

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(hostClosed(_:)),
            name: Notification.Name("com.hantool.webapp.window-closed"), object: id.uuidString,
            suspensionBehavior: .deliverImmediately)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        if separateAccount { openSeparate() } else { openInHost() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if separateAccount {
            openSeparate()
            return false
        }
        openInHost()
        return false
    }

    /// ⌘Tab 등으로 돌아온 경우. 한툴이 끝나면서 넘어온 활성화로 한툴을 다시 켜지 않도록 잠시 뒤 확인한다.
    func applicationDidBecomeActive(_ notification: Notification) {
        guard hosted, !separateShown else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard self.hosted, NSApp.isActive, !self.runningHosts().isEmpty else { return }
            self.openInHost()
        }
    }

    private var separateShown: Bool { main.map { $0.window.isVisible || $0.window.isMiniaturized } ?? false }

    private func runningHosts() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: hostIdentifier).filter { !$0.isTerminated }
    }

    private func hostURL() -> URL? {
        if let running = runningHosts().compactMap(\.bundleURL).first { return running }
        let installed = [URL(fileURLWithPath: "/Applications/HanTool.app"),
                         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/HanTool.app")]
        return installed.first { Bundle(url: $0)?.bundleIdentifier == hostIdentifier }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: hostIdentifier)
    }

    /// 한툴에는 동작과 앱 ID만 보낸다(주소·로그인 정보는 보내지 않는다).
    private func send(_ action: String, activates: Bool, completion: @escaping (Bool) -> Void) {
        guard let host = hostURL(), let url = URL(string: "hantool-webapp://\(action)/\(id.uuidString)") else {
            return completion(false)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activates
        configuration.addsToRecentItems = false
        configuration.arguments = ["--webapp-launch"]
        if activates { NSApp.yieldActivation(toApplicationWithBundleIdentifier: hostIdentifier) }
        NSWorkspace.shared.open([url], withApplicationAt: host, configuration: configuration) { _, error in
            DispatchQueue.main.async { completion(error == nil) }
        }
    }

    private func openInHost() {
        guard Date().timeIntervalSince(lastRequest) > 1 else { return }
        lastRequest = Date()
        hosted = true
        send("open", activates: true) { ok in
            guard !ok else { return }
            self.hosted = false
            let alert = NSAlert()
            alert.messageText = "한툴을 열 수 없습니다"
            alert.informativeText = "한툴을 설치하거나 다시 실행해 주세요. 별도 계정의 기본 창으로는 지금 열 수 있습니다(한툴의 로그인·기능 없음)."
            alert.addButton(withTitle: "닫기")
            alert.addButton(withTitle: "별도 계정 창 열기")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn { self.openSeparate() } else { NSApp.terminate(nil) }
        }
    }

    @objc private func hostClosed(_ notification: Notification) {
        guard hosted else { return }
        hosted = false
        if !separateShown { NSApp.terminate(nil) }
    }

    @objc private func appTerminated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleIdentifier == hostIdentifier, runningHosts().isEmpty else { return }
        hostClosed(notification)
    }

    /// 앱을 종료하면 한툴의 전용 창도 닫는다.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard hosted, !runningHosts().isEmpty else { return .terminateNow }
        hosted = false
        terminationReplied = false
        // send 는 한툴을 못 찾으면 바로 콜백하므로, terminateLater 를 돌려준 뒤에 응답하도록 메인 큐로 미룬다.
        send("close", activates: false) { _ in DispatchQueue.main.async { self.replyToTermination() } }
        // 콜백이 오지 않아도 종료가 멈춰 있지 않게 한다.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.replyToTermination() }
        return .terminateLater
    }

    /// 콜백과 제한 시간 중 먼저 온 쪽만 응답한다(둘 다 메인 스레드).
    private func replyToTermination() {
        guard !terminationReplied else { return }
        terminationReplied = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    @objc private func showWindow() {
        if separateAccount { openSeparate() } else { openInHost() }
    }

    @objc private func openSeparate() {
        NSApp.activate(ignoringOtherApps: true)
        if let main {
            if main.window.isMiniaturized { main.window.deminiaturize(nil) }
            else if !main.window.isVisible { main.webView.load(URLRequest(url: startURL)) }
            main.window.makeKeyAndOrderFront(nil)
            return
        }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.applicationNameForUserAgent = SystemSafariVersion.applicationName
        configuration.preferences.isElementFullscreenEnabled = true
        WebVideoPlayback.prepare(configuration)
        let page = Page(app: self, configuration: configuration, main: true)
        main = page
        page.webView.load(URLRequest(url: startURL))
        page.window.makeKeyAndOrderFront(nil)   // 앞으로 가져오는 것은 여는 쪽(Finder·Dock·한툴)의 활성화를 따른다.
    }

    @objc private func toggleSeparate() {
        let separate = !separateAccount
        // 기존 설정의 웹 주소를 확인하지 못하면 덮어쓰지 않는다.
        guard let url = configURL(id), let data = try? Data(contentsOf: url),
              var values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = values["url"] as? String, let address = URL(string: raw), webURL(address),
              address.host?.isEmpty == false, address.user == nil, address.password == nil
        else { return NSSound.beep() }
        values["account"] = separate ? "separate" : "shared"
        do {
            try JSONSerialization.data(withJSONObject: values).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { return NSSound.beep() }
        if separate {
            let wasHosted = hosted
            hosted = false
            openSeparate()
            if wasHosted { send("close", activates: false) { _ in } }
        } else {
            lastRequest = .distantPast
            openInHost()          // 먼저 맡긴 상태가 되어야 자체 창을 닫아도 끝나지 않는다.
            main?.window.close()
        }
    }

    private func addAccountItems(_ menu: NSMenu) {
        let show = menu.addItem(withTitle: "창 열기", action: #selector(showWindow), keyEquivalent: "")
        show.target = self
        let other = menu.addItem(withTitle: "별도 계정 창 열기 (한툴 기능 없음)", action: #selector(openSeparate), keyEquivalent: "")
        other.target = self
        let always = menu.addItem(withTitle: "항상 별도 계정으로 열기", action: #selector(toggleSeparate), keyEquivalent: "")
        always.target = self
        always.state = separateAccount ? .on : .off
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        addAccountItems(menu)
        return menu
    }

    func openChild(_ configuration: WKWebViewConfiguration) -> Page {
        WebVideoPlayback.prepare(configuration)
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

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !hosted }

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
    @objc private func zoomIn() {
        guard let webView = active else { return }
        webView.pageZoom = min(3, webView.pageZoom * 1.1)
    }

    @objc private func zoomOut() {
        guard let webView = active else { return }
        webView.pageZoom = max(0.5, webView.pageZoom / 1.1)
    }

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
        addAccountItems(app)
        app.addItem(.separator())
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
    guard let id = appID(), let file = configURL(id), let data = try? Data(contentsOf: file),
          let config = try? JSONDecoder().decode(WebAppConfig.self, from: data),
          let url = URL(string: config.url), webURL(url), url.user == nil, url.password == nil
    else { return nil }
    return (config, url)
}

let application = NSApplication.shared
application.setActivationPolicy(.regular)
if let id = appID(), let (config, url) = loadConfig() {
    let runner = Runner(id: id, config: config, startURL: url)
    application.delegate = runner
    withExtendedLifetime(runner) { application.run() }
} else {
    let alert = NSAlert()
    alert.messageText = "이 웹 앱의 설정을 찾을 수 없습니다"
    alert.informativeText = "한툴에서 ‘앱으로 설치’를 다시 실행해 주세요."
    application.activate(ignoringOtherApps: true)
    alert.runModal()
}
