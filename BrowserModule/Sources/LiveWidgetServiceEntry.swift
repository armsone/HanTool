import AppKit
import WebKit

/// 전자결재 대시보드를 바로 열면 로그인된 포털로 돌려보내진다. 사람이 하듯 포털의 ‘전자결재’ 서비스 링크를 한 번 눌러
/// 서비스를 연 뒤, 카드가 저장한 주소를 다시 연다. 링크 하나를 누를 뿐 주소·스크립트를 만들지 않고, 양식을 보내거나
/// 입력 값·쿠키를 읽지 않는다.
@MainActor
final class LiveWidgetServiceEntry: NSObject, WKNavigationDelegate, WKUIDelegate {
    enum Outcome {
        /// 눌렀다. 서비스가 열렸는지는 저장한 주소를 다시 열어 확인한다.
        case clicked
        /// 누르지 않았다(포털이 아니거나, 로그인이 필요하거나, 링크가 하나로 정해지지 않는다).
        case notClicked
    }

    private static let world = WKContentWorld.world(name: "HanLiveWidgetServiceEntry")
    /// 여러 카드가 같은 서비스를 한꺼번에 열지 않는다.
    private static var isBusy = false

    // MARK: 믿는 주소

    private static func isSecure(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.user == nil && url.password == nil && (url.port ?? 443) == 443
    }

    private static func path(_ url: URL) -> String {
        url.path.split(separator: "/").map { String($0.prefix { $0 != ";" }) }.joined(separator: "/").lowercased()
    }

    static func isWorkflowDashboard(_ url: URL) -> Bool {
        isSecure(url) && url.host?.lowercased() == "workflow.unipost.co.kr"
            && path(url) == "unicloud/view/approval-dashboard"
    }

    static func isPortal(_ url: URL) -> Bool {
        isSecure(url) && ["unipost.co.kr", "www.unipost.co.kr"].contains(url.host?.lowercased() ?? "")
            && path(url) == "portal/my-service"
    }

    /// 서비스를 여는 동안 거쳐 갈 수 있는 주소.
    static func isTrusted(_ url: URL) -> Bool {
        guard isSecure(url), let host = url.host?.lowercased() else { return false }
        return host == "unipost.co.kr" || host.hasSuffix(".unipost.co.kr")
    }

    // MARK: 누르기

    /// `ready`: 포털 문서에서 ‘전자결재’ 링크가 정확히 하나일 때만 누른다. `login`: 로그아웃 화면이면 아무것도 하지 않는다.
    static let clickScript = """
    if (location.protocol !== 'https:' || !['unipost.co.kr', 'www.unipost.co.kr'].includes(location.hostname)
        || location.pathname.split(';')[0].replace(/\\/+$/, '').toLowerCase() !== '/portal/my-service') return 'other';
    if (document.readyState !== 'complete') return 'wait';
    const clean = (text) => (text || '').replace(/\\s+/g, ' ').trim();
    const visible = (node) => {
        const r = node.getBoundingClientRect();
        if (!(r.width > 1 && r.height > 1) || getComputedStyle(node).visibility !== 'visible') return false;
        // 화면 왼쪽·위 밖에 숨긴 건너뛰기 링크는 보이는 것으로 치지 않는다.
        if (r.right + window.scrollX <= 0 || r.bottom + window.scrollY <= 0) return false;
        for (let n = node; n; n = n.parentElement) {
            const style = getComputedStyle(n);
            if (Number(style.opacity) === 0 || n.getAttribute('aria-hidden') === 'true' || n.hasAttribute('inert')) return false;
        }
        return true;
    };
    const controls = Array.from(document.querySelectorAll('a, button, [role=link], [role=button], [role=menuitem]'))
        .filter(visible);
    const password = Array.from(document.querySelectorAll('input[type=password]')).some(visible);
    const loginControl = controls.some((node) =>
        ['로그인', 'login', 'signin'].includes(clean(node.innerText).replace(/ /g, '').toLowerCase()));
    if (password || loginControl) return 'login';
    const labels = Array.from(document.querySelectorAll('[aria-label], [title], img[alt]')).filter(visible)
        .map((node) => node.getAttribute('aria-label') || node.getAttribute('title') || node.getAttribute('alt'));
    const page = [document.body.innerText, ...labels].join('|').replace(/\\s+/g, '').toLowerCase();
    if (!['로그아웃', 'logout', '결재대기'].some((mark) => page.includes(mark))) return 'wait';
    // 보이는 글자와 aria-label 이 있으면 모두 정확히 ‘전자결재’여야 한다.
    const named = (node) => {
        const names = [clean(node.getAttribute('aria-label')), clean(node.innerText)].filter((name) => name);
        if (!names.length) {
            const image = node.querySelector('img[alt]');
            names.push(clean(node.getAttribute('title') || (image && image.getAttribute('alt'))));
        }
        return names.every((name) => name === '전자결재');
    };
    const trusted = (node) => {
        const raw = (node.getAttribute('href') || '').trim();
        if (!raw || raw.startsWith('#') || /^javascript:/i.test(raw)) return true;
        let url;
        try { url = new URL(node.href); } catch (_) { return false; }
        return url.protocol === 'https:' && !url.username && !url.password && !url.port
            && (url.hostname === 'unipost.co.kr' || url.hostname.endsWith('.unipost.co.kr'));
    };
    let matches = controls.filter((node) => named(node) && !node.closest('form') && !node.hasAttribute('form')
        && !node.hasAttribute('download') && !node.disabled && node.getAttribute('aria-disabled') !== 'true');
    matches = matches.filter((node) => !matches.some((other) => other !== node && other.contains(node)));
    if (!matches.length) return 'wait';
    // 같은 https 주소를 가리키는 겹친 링크만 하나로 본다.
    const destination = (node) => node.protocol === 'https:' && !(node.getAttribute('href') || '').startsWith('#')
        ? node.href : null;
    if (matches.length > 1 && !(destination(matches[0])
        && matches.every((node) => destination(node) === destination(matches[0])))) return 'ambiguous';
    if (!trusted(matches[0])) return 'ambiguous';
    matches[0].click();
    return 'clicked';
    """

    // MARK: 실행

    private weak var webView: WKWebView?
    private weak var previousNavigation: WKNavigationDelegate?
    private weak var previousUI: WKUIDelegate?
    private var popup: WKWebView?
    private var task: Task<Void, Never>?
    private var completion: ((Outcome) -> Void)?
    private var clicked = false
    /// 누른 뒤 전자결재 문서를 마지막으로 다 불러온 때. 다시 이동하면 지운다.
    private var arrived: Date?
    private let allows: (URL) -> Bool
    private let prepare: (URL, WKWebsiteDataStore) async -> Void

    private init(webView: WKWebView, allows: @escaping (URL) -> Bool,
                 prepare: @escaping (URL, WKWebsiteDataStore) async -> Void,
                 completion: @escaping (Outcome) -> Void) {
        self.webView = webView
        self.allows = allows
        self.prepare = prepare
        self.completion = completion
        previousNavigation = webView.navigationDelegate
        previousUI = webView.uiDelegate
        super.init()
    }

    /// 로그인된 포털을 보이고 있는 카드 웹뷰를 잠시 맡는다. 다른 카드가 여는 중이면 `nil`.
    /// `allows` 는 카드와 같은 연결 경로인지, `prepare` 는 보통 탭과 같은 로그인 유지를 맡는다.
    /// `onClick` 은 한 번만, `completion` 은 취소하지 않으면 한 번 불린다.
    static func start(webView: WKWebView, allows: @escaping (URL) -> Bool,
                      prepare: @escaping (URL, WKWebsiteDataStore) async -> Void,
                      onClick: @escaping () -> Void,
                      completion: @escaping (Outcome) -> Void) -> LiveWidgetServiceEntry? {
        guard !isBusy else { return nil }
        isBusy = true
        let entry = LiveWidgetServiceEntry(webView: webView, allows: allows, prepare: prepare, completion: completion)
        webView.navigationDelegate = entry
        webView.uiDelegate = entry
        entry.task = Task { @MainActor [weak entry] in await entry?.run(onClick: onClick) }
        return entry
    }

    private func run(onClick: () -> Void) async {
        // 늦게 그려지는 메뉴를 8초까지 기다린다.
        let searchDeadline = Date().addingTimeInterval(8)
        while !clicked, Date() < searchDeadline {
            guard !Task.isCancelled, let webView else { return }
            // 누르는 순간의 새 창도 받을 수 있게 먼저 표시한다.
            clicked = true
            let result = await evaluateClick(webView)
            guard !Task.isCancelled else { return }
            // 답이 없으면(시간 초과·이동) 눌렸을 수 있으므로 다시 누르지 않는다.
            if result == nil || result == "clicked" { break }
            clicked = false
            if result != "wait" { break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        guard !Task.isCancelled else { return }
        guard clicked else { return finish(.notClicked) }
        onClick()
        // 서비스 문서가 2초 동안 그대로면 끝낸다. 화면 이동이 없는 서비스 열기도 15초 뒤에는 확인한다.
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            if let arrived, Date().timeIntervalSince(arrived) >= 2 { break }
        }
        finish(.clicked)
    }

    private func evaluateClick(_ webView: WKWebView) async -> String? {
        await LiveWidgetRenderer.bounded(3) { done in
            webView.callAsyncJavaScript(Self.clickScript, arguments: [:], in: nil, in: Self.world) { result in
                done((try? result.get()) as? String)
            }
        }
    }

    /// 새 창을 닫고 카드 웹뷰를 돌려준다. `completion` 은 부르지 않는다.
    func cancel() {
        guard completion != nil else { return }
        completion = nil
        task?.cancel()
        release()
    }

    private func finish(_ outcome: Outcome) {
        guard let completion else { return }
        self.completion = nil
        release()
        completion(outcome)
    }

    private func release() {
        popup?.stopLoading()
        popup?.navigationDelegate = nil
        popup?.uiDelegate = nil
        popup = nil
        if let webView {
            webView.stopLoading()
            webView.navigationDelegate = previousNavigation
            webView.uiDelegate = previousUI
        }
        Self.isBusy = false
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard completion != nil, let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased() else { return .cancel }
        if url.absoluteString == "about:blank" { return .allow }
        if navigationAction.targetFrame?.isMainFrame == false {
            return ["https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel
        }
        // 누르기 전에는 아무 데도 가지 않는다. 양식 재전송·받기는 하지 않는다.
        guard clicked, Self.isTrusted(url), allows(url), !navigationAction.shouldPerformDownload,
              navigationAction.navigationType != .formResubmitted else { return .cancel }
        arrived = nil
        await prepare(url, webView.configuration.websiteDataStore)
        return completion != nil ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(navigationResponse.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard clicked, let url = webView.url, Self.isTrusted(url),
              url.host?.lowercased() == "workflow.unipost.co.kr",
              !LiveWidgetRenderer.looksLikeLogin(url) else { return }
        arrived = Date()
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // 누른 서비스 링크의 새 창 하나만. 화면에 붙이지 않고 서비스를 연 뒤 닫는다.
        guard completion != nil, clicked, popup == nil, webView === self.webView else { return nil }
        if let url = navigationAction.request.url, !url.absoluteString.isEmpty, url.absoluteString != "about:blank",
           !(Self.isTrusted(url) && allows(url)) { return nil }
        let view = WKWebView(frame: webView.bounds, configuration: configuration)
        view.customUserAgent = webView.customUserAgent
        view.navigationDelegate = self
        view.uiDelegate = self
        popup = view
        return view
    }

    func webViewDidClose(_ webView: WKWebView) {
        // 서비스를 연 새 창이 스스로 닫혔다.
        if webView === popup { arrived = Date() }
    }
}
