import AppKit
import SwiftUI
import WebKit

/// 라운지 왼쪽의 모아보기. 하나 앱의 모아보기 문서(`Hana/Shared/Reader/index.html`, 앱에 `HanaReader.html` 로 그대로 담음)를
/// 놀이터 `/reader` 주소의 문서로 열어, 분류·정렬·읽음·브리핑·페이지는 원본 문서와 놀이터의 `reader.js`·`reader.css` 가 담당한다.
/// 네이티브는 원본이 정해 둔 연결(`HANA_BULK_*`: 제목은 글 하나, 순번은 안 읽은 글 10개)을 받아 지금 한브라 창의 일반 탭으로 열고,
/// 화면에는 원래 있는 사진을 크게 보여 주기, 브리핑 전문 늘 보이기만 더한다.
@MainActor
final class LoungeReaderHost: NSObject, ObservableObject {
    static let maxBulk = 30
    private static let world = WKContentWorld.world(name: "HanbraLoungeReader")
    private static let paths: Set<String> = ["/reader", "/reader/briefing"]

    @Published private(set) var errorMessage: String?

    let webView: WKWebView
    var openArticles: ([LoungeLink]) -> Void = { _ in }
    /// 지금 더 열 수 있는 탭 수. 넘는 글은 받지 않아 원본 화면에서 안 읽은 채로 남는다.
    var tabRoom: () -> Int = { LoungeReaderHost.maxBulk }
    var onSessionExpired: () -> Void = {}

    private let origin: LoungeOrigin
    private let document: () -> String?
    private var account: String?
    private var theme = "light"
    private var bulkKey = ""
    private var pending: [URL]?
    private var awaitingDocument = false

    init(origin: LoungeOrigin, dataStore: WKWebsiteDataStore,
         document: @escaping () -> String? = LoungeReaderHost.bundledDocument) {
        self.origin = origin
        self.document = document
        let configuration = WKWebViewConfiguration()
        // 하나 화면과 같은 저장소: 그 로그인과 모아보기 설정(정렬 등)을 그대로 쓴다.
        configuration.websiteDataStore = dataStore
        // 새 창은 사용자가 누른 동작에서만 열린다.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    nonisolated static func bundledDocument() -> String? {
        Bundle.main.url(forResource: "HanaReader", withExtension: "html").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    private var readerURL: URL? { URL(string: origin.readerURL) }

    // MARK: - 불러오기

    /// 로그인이 확인된 계정의 모아보기를 보인다. 계정이 그대로면 보던 목록·위치를 유지한다.
    func show(account key: String) {
        guard key != account else { return }
        account = key
        load()
    }

    func retry() {
        guard account != nil else { return }
        load()
    }

    func retryIfFailed() {
        if errorMessage != nil { retry() }
    }

    /// 로그아웃·계정 전환: 이전 계정의 화면을 버린다.
    func reset() {
        guard account != nil else { return }
        account = nil
        bulkKey = ""
        pending = nil
        errorMessage = nil
        awaitingDocument = false
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func load() {
        errorMessage = nil
        pending = nil
        let marker = "<meta name=\"hana-native-bulk-key\" content=\"\">"
        guard let base = readerURL, let html = document(), html.contains(marker) else {
            errorMessage = "모아보기 문서를 읽을 수 없습니다."
            return
        }
        // 이번에 연 문서만 아는 값. 기사 열기 요청은 이 값이 맞을 때만 받는다.
        bulkKey = UUID().uuidString.lowercased()
        let keyed = html.replacingOccurrences(of: marker, with: "<meta name=\"hana-native-bulk-key\" content=\"\(bulkKey)\">")
        installScripts()
        awaitingDocument = true
        webView.loadHTMLString(keyed, baseURL: base)
    }

    // MARK: - 테마

    func apply(theme id: String) {
        guard ["light", "friday", "jarvis", "ultron"].contains(id), id != theme else { return }
        theme = id
        guard account != nil else { return }
        installScripts()
        webView.evaluateJavaScript(Self.themeScript(id), completionHandler: nil)
    }

    private static func themeScript(_ id: String) -> String {
        "document.documentElement.dataset.theme = '\(id)';"
            + "document.documentElement.style.colorScheme = '\(id == "jarvis" || id == "ultron" ? "dark" : "light")';"
    }

    private func installScripts() {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        // 하나 앱과 같은 표시: 앱용 한 줄 구성과 '제목 → 앱 안 읽기' 연결을 켠다.
        let marker = """
            window.__HANA_IOS_INTERNAL_BROWSER__ = true;
            document.documentElement.classList.add('hana-ios-app');
            document.addEventListener('DOMContentLoaded', () => document.body.classList.add('hana-ios-app'));
            \(Self.themeScript(theme))
            """
        controller.addUserScript(WKUserScript(source: marker, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        for source in [Self.imageScript, Self.loungeScript] {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd,
                                                  forMainFrameOnly: true, in: Self.world))
        }
    }

    /// 원래 있는 사진만 크게: 목록 썸네일과 브리핑 근거 기사의 사진에 마우스를 올리면 크게 보이고,
    /// 브리핑에는 근거 기사에 실제 사진이 있을 때만 옆에 하나 붙인다. 목록·정렬·누르기 동작은 바꾸지 않는다.
    static let imageScript = """
        (() => {
            const style = document.createElement('style');
            style.textContent = '#hanbraImagePreview{position:fixed;z-index:2000;display:none;pointer-events:none;'
                + 'max-width:320px;max-height:240px;object-fit:contain;border-radius:8px;border:1px solid var(--line);'
                + 'background:var(--card);box-shadow:0 8px 28px rgba(0,0,0,.28)}'
                + '#hanbraBriefingPhoto{float:right;width:112px;height:76px;margin:2px 0 6px 12px;border-radius:6px;'
                + 'overflow:hidden;border:1px solid var(--line)}'
                + '#hanbraBriefingPhoto img{display:block;width:100%;height:100%;object-fit:cover}';
            document.head.appendChild(style);
            const preview = document.createElement('img');
            preview.id = 'hanbraImagePreview';
            preview.alt = '';
            preview.referrerPolicy = 'no-referrer';
            document.body.appendChild(preview);
            const pictures = '.row-thumb-img, #hanbraBriefingPhoto img';
            const hide = () => { preview.style.display = 'none'; };
            document.addEventListener('mouseover', (event) => {
                const target = event.target.closest ? event.target.closest(pictures) : null;
                if (!target || !target.naturalWidth) return;
                const box = target.getBoundingClientRect();
                const width = Math.min(320, Math.max(180, target.naturalWidth));
                const height = Math.min(240, width * target.naturalHeight / target.naturalWidth);
                const right = box.right + 10;
                preview.src = target.currentSrc || target.src;
                preview.style.width = width + 'px';
                preview.style.height = height + 'px';
                preview.style.left = Math.max(8, right + width < window.innerWidth - 8 ? right : box.left - width - 10) + 'px';
                preview.style.top = Math.max(8, Math.min(box.top - height / 2, window.innerHeight - height - 8)) + 'px';
                preview.style.display = 'block';
            });
            document.addEventListener('mouseout', (event) => {
                if (event.target.closest && event.target.closest(pictures)) hide();
            });
            document.addEventListener('click', hide, true);
            document.addEventListener('scroll', hide, { capture: true, passive: true });

            const paragraph = document.getElementById('digestSummaryParagraph');
            const area = document.getElementById('digestSummaryArea');
            if (!paragraph || !area) return;
            const pageKey = (raw) => {
                try { const u = new URL(raw); u.hash = ''; return u.href.replace(/\\/+$/, ''); } catch (e) { return ''; }
            };
            const read = async (url) => {
                const response = await fetch(url, { headers: { Accept: 'application/json' }, credentials: 'same-origin' });
                return response.ok ? response.json() : null;
            };
            let shown = '';
            const decorate = async () => {
                const text = paragraph.textContent;
                if (!text || text === shown) return;
                shown = text;
                try {
                    const [digest, pool] = await Promise.all([read('/api/reader/digest'), read('/api/reader?limit=100&sort=latest')]);
                    if (shown !== text) return;
                    const lines = [].concat((digest && digest.summaryLines) || [], (digest && digest.detailLines) || []);
                    const items = (pool && pool.items) || [];
                    let found = null;
                    for (const cited of lines.flatMap((line) => (line && line.citations) || [])) {
                        const item = items.find((candidate) => candidate.id === cited.id || pageKey(candidate.url) === pageKey(cited.url));
                        if (item && /^https:\\/\\//.test(item.thumbnail || '') && /^https:\\/\\//.test(item.url || '')) { found = item; break; }
                    }
                    const old = document.getElementById('hanbraBriefingPhoto');
                    if (old) old.remove();
                    if (!found) return;
                    const link = document.createElement('a');
                    link.id = 'hanbraBriefingPhoto';
                    link.href = found.url;
                    link.target = '_blank';
                    link.rel = 'noopener noreferrer';
                    link.title = '브리핑 근거 기사 · ' + (found.sourceName || found.sourceId || '');
                    const image = document.createElement('img');
                    image.alt = link.title;
                    image.referrerPolicy = 'no-referrer';
                    image.onerror = () => link.remove();
                    image.src = found.thumbnail;
                    link.appendChild(image);
                    area.insertBefore(link, area.firstChild);
                } catch (e) {
                    shown = '';
                }
            };
            new MutationObserver(decorate).observe(paragraph, { childList: true, characterData: true, subtree: true });
            decorate();
        })();
        """

    /// 두 칸이 같이 쓰는 카드 바깥 여백(창 가장자리·가운데 경계 양쪽)과 첫 카드의 위 여백.
    static let paneInset = 16
    static let paneTopInset = 8

    /// 라운지에서만:
    /// 1) 원본이 앱의 테마 버튼 자리로 비워 둔 첫 줄 오른쪽 여백을 없앤다(테마는 한브라를 따른다).
    /// 2) 오른쪽 칸과 같은 카드 바깥 여백을 두고, 문서 스크롤 막대는 보이지 않게 한다(휠·트랙패드·키보드 스크롤은 그대로).
    /// 3) 브리핑은 늘 전문을 보인다. 원본의 줄 수 제한을 풀고 '전문 보기·접기' 단추는 화면·키보드·접근성에서 뺀다.
    ///    브리핑 제목·새로 고침·복사는 원본 그대로다.
    static let loungeScript = """
        (() => {
            const style = document.createElement('style');
            style.textContent = 'body.hana-ios-app .reader-toolbar-bar .reader-toolbar-row{padding-right:0 !important}'
                + '#digestSummaryParagraph.is-collapsed{display:block !important;-webkit-line-clamp:none !important;'
                + 'max-height:none !important;overflow:visible !important}'
                + '#digestSummaryParagraph{cursor:auto !important}'
                + '#digestToggleBtn{display:none !important}'
                + '#readerContainer{box-sizing:border-box;padding:\(paneTopInset)px \(paneInset)px 32px !important}'
                + 'html,body{scrollbar-width:none !important}'
                + 'html::-webkit-scrollbar,body::-webkit-scrollbar{display:none !important;width:0 !important;height:0 !important}';
            document.head.appendChild(style);
        })();
        """

    // MARK: - 기사 열기

    private func isTrusted(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == origin.scheme && url.host?.lowercased() == origin.host
            && (url.port.map(String.init) ?? "") == origin.port && url.user == nil && url.password == nil
    }

    private func isReaderFrame(_ frame: WKFrameInfo) -> Bool {
        let security = frame.securityOrigin
        guard frame.isMainFrame, account != nil, security.protocol.lowercased() == origin.scheme,
              security.host.lowercased() == origin.host, security.port == (Int(origin.port) ?? 0),
              let current = webView.url, isTrusted(current) else { return false }
        return Self.paths.contains(current.path)
    }

    /// 모아보기가 열 수 있는 원문: 공인 인터넷의 HTTPS 주소(놀이터 자신은 제외).
    func articleURL(_ raw: String) -> URL? {
        guard let url = LoungeLinkPolicy.publicArticleURL(raw), url.host?.lowercased() != origin.host else { return nil }
        return url
    }

    private func open(_ urls: [URL]) {
        let addresses = urls.map(\.absoluteString)
        let owner = account
        // 탭 이름으로 쓸 제목만 화면에서 읽는다.
        let titles = """
            const found = {};
            for (const link of document.querySelectorAll('a.reader-row-main, a.reader-related-link')) {
                const address = link.getAttribute('href');
                if (!addresses.includes(address)) continue;
                const title = link.querySelector('.row-title-text');
                found[address] = ((title || link).textContent || '').trim().slice(0, 300);
            }
            return found;
            """
        webView.callAsyncJavaScript(titles, arguments: ["addresses": addresses], in: nil, in: Self.world) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.account == owner else { return }
                let found = (try? result.get()) as? [String: String] ?? [:]
                self.openArticles(urls.map { url in
                    LoungeLink(title: LoungeLinkPolicy.cleanTitle(found[url.absoluteString] ?? "", fallback: url.host ?? "기사", limit: 300),
                               url: url.absoluteString)
                })
            }
        }
    }
}

extension LoungeReaderHost: WKUIDelegate {
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard isReaderFrame(frame), !bulkKey.isEmpty, defaultText == bulkKey else {
            completionHandler(nil)
            return
        }
        let prefix = "HANA_BULK_OPEN:"
        if prompt == "HANA_BULK_BEGIN" {
            pending = []
            completionHandler("HANA_BULK_BEGIN_ACK")
        } else if prompt == "HANA_BULK_END" {
            let urls = pending ?? []
            pending = nil
            completionHandler("HANA_BULK_END_ACK")
            if !urls.isEmpty { open(urls) }
        } else if prompt.hasPrefix(prefix), let count = pending?.count, count < min(Self.maxBulk, tabRoom()),
                  let url = articleURL(String(prompt.dropFirst(prefix.count))) {
            pending?.append(url)
            completionHandler("HANA_BULK_ACK")
        } else {
            completionHandler(nil)
        }
    }

    /// 새 창으로 여는 링크를 사람이 누른 경우(브리핑 사진 등)도 일반 탭으로 연다.
    /// 스크립트의 `window.open` 은 원본의 묶음 연결로만 받으므로 여기서는 열지 않는다.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.navigationType == .linkActivated, isReaderFrame(navigationAction.sourceFrame), let raw = navigationAction.request.url?.absoluteString,
           let url = articleURL(raw) {
            open([url])
        }
        return nil
    }
}

extension LoungeReaderHost: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        // 새 창 요청은 위의 createWebViewWith 가 판단한다.
        guard let target = navigationAction.targetFrame else { return decisionHandler(.allow) }
        guard target.isMainFrame else { return decisionHandler(.cancel) }
        // 비우기는 계정이 없을 때만, 앱이 담은 문서는 앱이 열 때 한 번만 통과시킨다. `/reader` 를 네트워크로 열지 않는다.
        if account == nil {
            return decisionHandler(url.absoluteString == "about:blank" ? .allow : .cancel)
        }
        if awaitingDocument, url == readerURL {
            awaitingDocument = false
            return decisionHandler(.allow)
        }
        if let current = webView.url, url.fragment != nil, isTrusted(url), url.path == current.path {
            return decisionHandler(.allow)
        }
        decisionHandler(.cancel)
        if isTrusted(url) {
            switch url.path {
            case "/", "/alfred":
                errorMessage = "하나 로그인이 필요합니다. 하나에 로그인한 뒤 다시 시도해 주세요."
                onSessionExpired()
            case "/reader":
                retry()
            case "/reader/briefing":
                webView.evaluateJavaScript("window.HanstreeReader && window.HanstreeReader.openBriefing();", completionHandler: nil)
            default:
                break
            }
        } else if navigationAction.navigationType == .linkActivated, isReaderFrame(navigationAction.sourceFrame),
                  let article = articleURL(url.absoluteString) {
            open([article])
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }

    private func failed(_ error: Error) {
        let failure = error as NSError
        // 위에서 막은 이동(취소·WebKit 102)은 오류가 아니다.
        guard failure.code != NSURLErrorCancelled, !(failure.domain == "WebKitErrorDomain" && failure.code == 102),
              account != nil else { return }
        errorMessage = "모아보기를 불러오지 못했습니다. 네트워크와 하나 로그인을 확인해 주세요."
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if account != nil { load() }
    }
}

/// 원본 모아보기 화면. 테마 버튼은 따로 두지 않고 지금 한브라 테마를 바로 따른다.
struct LoungeReaderPane: View {
    @ObservedObject var host: LoungeReaderHost
    @ObservedObject var appearance: AppearanceStore
    var account: String
    @Environment(\.bkPalette) private var palette

    var body: some View {
        ZStack {
            LoginWebViewRepresentable(webView: host.webView)
            if let message = host.errorMessage {
                VStack(spacing: 10) {
                    Text(message).multilineTextAlignment(.center)
                    Button("다시 시도") { host.retry() }.buttonStyle(.bkProminent)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.cardColor)
            }
        }
        .onAppear {
            host.apply(theme: appearance.palette.id)
            host.show(account: account)
        }
        .onChange(of: account) { _, next in host.show(account: next) }
        .onChange(of: appearance.palette.id) { _, id in host.apply(theme: id) }
    }
}
