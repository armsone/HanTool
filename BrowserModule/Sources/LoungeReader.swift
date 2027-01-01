import AppKit
import Combine
import SwiftUI
import WebKit

/// 라운지 왼쪽의 모아보기. 하나 앱의 모아보기 문서(`Hana/Shared/Reader/index.html`, 앱에 `HanaReader.html` 로 그대로 담음)를
/// 놀이터 `/reader` 주소의 문서로 열어, 분류·정렬·읽음·브리핑·페이지는 원본 문서와 놀이터의 `reader.js`·`reader.css` 가 담당한다.
/// 네이티브는 원본이 정해 둔 연결(`HANA_BULK_*`: 제목은 글 하나, 순번은 안 읽은 글 10개)을 받아 지금 한브라 창의 일반 탭으로 열고,
/// 화면에는 원래 있는 사진을 크게 보여 주기, 브리핑 전문 늘 보이기, 원본 데스크톱 배치만 더한다.
/// 모아보기는 라운지 문서의 한 부분이다. WebKit이 마우스 휠을 먼저 소비하지 않도록
/// 라운지 바깥 NSScrollView로 전달해, 포인터가 이 영역 위에 있어도 페이지 전체가 움직이게 한다.
private final class LoungeReaderWebView: WKWebView {
    override init(frame frameRect: NSRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frameRect, configuration: configuration)
        hideInnerScrollChrome()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        hideInnerScrollChrome()
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        hideInnerScrollChrome()
    }

    /// 지면을 옮길 때 사라지는 쪽 화면에 다시 붙었다가 함께 떨어져 나간 경우를 알린다.
    var onDetached: () -> Void = {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyLayerBackground()
        hideInnerScrollChrome()
        guard window == nil else { return }
        DispatchQueue.main.async { [weak self] in
            if let self, self.window == nil { self.onDetached() }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyLayerBackground()
    }

    override func layout() {
        super.layout()
        applyLayerBackground()
    }

    func applyBackingColor(_ color: NSColor) {
        underPageBackgroundColor = color
        applyLayerBackground(color)
        hideInnerScrollChrome()
    }

    private func applyLayerBackground(_ color: NSColor? = nil) {
        let resolved = color ?? underPageBackgroundColor ?? .clear
        wantsLayer = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = resolved.cgColor
        }
    }

    private func hideInnerScrollChrome() {
        func hide(in view: NSView) {
            if let scrollView = view as? NSScrollView {
                scrollView.hasVerticalScroller = false
                scrollView.hasHorizontalScroller = false
                scrollView.borderType = .noBorder
                scrollView.drawsBackground = false
                scrollView.backgroundColor = .clear
                scrollView.contentView.drawsBackground = false
                scrollView.contentView.backgroundColor = .clear
            }
            view.subviews.forEach(hide(in:))
        }
        hide(in: self)
    }

    override func scrollWheel(with event: NSEvent) {
        guard let scrollView = loungeScrollView() else {
            super.scrollWheel(with: event)
            return
        }
        // The reader document deliberately expands to its full height. Forward its wheel
        // directly to the lounge's outer scroll view so the whole newspaper page moves.
        scrollView.scrollWheel(with: event)
    }

    private func loungeScrollView() -> NSScrollView? {
        guard window != nil else { return nil }
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? NSScrollView { return scrollView }
            ancestor = view.superview
        }
        return nil
    }
}

@MainActor
final class LoungeReaderHost: NSObject, ObservableObject {
    static let maxBulk = 30
    private static let world = WKContentWorld.world(name: "HanbraLoungeReader")
    private static let paths: Set<String> = ["/reader", "/reader/briefing"]

    @Published private(set) var errorMessage: String?
    @Published private(set) var documentHeight: CGFloat = 480

    @Published private(set) var webView: WKWebView?
    /// 값이 바뀌면 지금 보이는 지면이 같은 모아보기 화면을 다시 붙인다(새로 불러오지 않는다).
    @Published private(set) var mountGeneration = 0
    /// 같은 지면에서 모아보기 대신 원탁회의를 보는가. 모아보기 화면은 그대로 두고 브리핑 아래만 가린다.
    @Published var showsRoundtable = false { didSet { applyPaneMode() } }
    /// 브리핑 아래에 비워 둔 전환 단추 자리의 문서 내 위치. 자리가 아직 없으면 nil.
    @Published private(set) var switchOffset: CGFloat?
    /// 모아보기와 같은 로그인 저장소를 쓰며, 계정·저장소가 바뀌면 함께 비운다.
    let roundtable: LoungeRoundtableHost
    var openArticles: ([LoungeLink]) -> Void = { _ in }
    /// 지금 더 열 수 있는 탭 수. 넘는 글은 받지 않아 원본 화면에서 안 읽은 채로 남는다.
    var tabRoom: () -> Int = { LoungeReaderHost.maxBulk }
    var onSessionExpired: () -> Void = {}

    private let origin: LoungeOrigin
    private var dataStore: WKWebsiteDataStore
    private let document: () -> String?
    private var account: String?
    private var theme = "light"
    private var backgroundColor = LoungeReaderHost.fallbackBackgroundColor(for: "light")
    private var bulkKey = ""
    private var pending: [URL]?
    private var awaitingDocument = false
    private let heightHandler = LoungeReaderHeightHandler()
    private var storeCancellable: AnyCancellable?

    init(origin: LoungeOrigin, dataStore: WKWebsiteDataStore,
         document: @escaping () -> String? = LoungeReaderHost.bundledDocument) {
        self.origin = origin
        self.dataStore = dataStore
        self.document = document
        self.roundtable = LoungeRoundtableHost(origin: origin, dataStore: dataStore)
        super.init()
        heightHandler.host = self
        roundtable.openLink = { [weak self] link in
            guard let self, self.tabRoom() > 0 else { return }
            self.openArticles([link])
        }
        roundtable.onSessionChanged = { [weak self] in self?.onSessionExpired() }
        self.storeCancellable = HanstreePlaygroundStore.shared.$activeStore
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] newStore in
                self?.rebindStore(newStore)
            }
    }

    private static func makeWebView(dataStore: WKWebsiteDataStore, heightHandler: LoungeReaderHeightHandler,
                                    backgroundColor: NSColor) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 하나 화면과 같은 저장소: 그 로그인과 모아보기 설정(정렬 등)을 그대로 쓴다.
        configuration.websiteDataStore = dataStore
        // 새 창은 사용자가 누른 동작에서만 열린다.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        ScrollGestureWeb.prepare(configuration)
        let wv = LoungeReaderWebView(frame: .zero, configuration: configuration)
        wv.applyBackingColor(backgroundColor)
        configuration.userContentController.add(heightHandler, contentWorld: Self.world, name: "loungeReaderHeight")
        return wv
    }

    private func ensureWebView() -> WKWebView {
        if let webView { return webView }
        let created = Self.makeWebView(dataStore: dataStore, heightHandler: heightHandler, backgroundColor: backgroundColor)
        (created as? LoungeReaderWebView)?.onDetached = { [weak self] in self?.mountGeneration += 1 }
        created.navigationDelegate = self
        created.uiDelegate = self
        webView = created
        return created
    }

    private func disposeWebView() {
        guard let current = webView else { return }
        current.navigationDelegate = nil
        current.uiDelegate = nil
        let controller = current.configuration.userContentController
        controller.removeScriptMessageHandler(forName: "loungeReaderHeight", contentWorld: Self.world)
        controller.removeAllUserScripts()
        current.stopLoading()
        webView = nil
        switchOffset = nil
    }

    func rebindStore(_ store: WKWebsiteDataStore) {
        roundtable.rebindStore(store)
        let storeChanged = dataStore !== store || (webView != nil && webView?.configuration.websiteDataStore !== store)
        guard storeChanged else { return }
        dataStore = store
        bulkKey = ""
        pending = nil
        awaitingDocument = false
        disposeWebView()
        if account != nil {
            load()
        }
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
        roundtable.retryIfFailed()
    }

    /// 로그아웃·계정 전환: 이전 계정의 화면을 버린다.
    func reset() {
        roundtable.reset()
        guard account != nil || webView != nil else { return }
        account = nil
        bulkKey = ""
        pending = nil
        errorMessage = nil
        awaitingDocument = false
        disposeWebView()
    }

    private func load() {
        errorMessage = nil
        pending = nil
        bulkKey = ""
        awaitingDocument = false
        switchOffset = nil
        let marker = "<meta name=\"hana-native-bulk-key\" content=\"\">"
        guard let base = readerURL, let html = document(), html.contains(marker) else {
            disposeWebView()
            errorMessage = "모아보기 문서를 읽을 수 없습니다."
            return
        }
        let wv = ensureWebView()
        // 이번에 연 문서만 아는 값. 기사 열기 요청은 이 값이 맞을 때만 받는다.
        bulkKey = UUID().uuidString.lowercased()
        let keyed = html.replacingOccurrences(of: marker, with: "<meta name=\"hana-native-bulk-key\" content=\"\(bulkKey)\">")
        installScripts(on: wv)
        awaitingDocument = true
        wv.loadHTMLString(keyed, baseURL: base)
    }

    // MARK: - 테마

    func apply(theme id: String, backgroundColor: NSColor? = nil) {
        let mapped = id == "night" ? "jarvis" : id
        let resolvedColor = backgroundColor ?? Self.fallbackBackgroundColor(for: mapped)
        self.backgroundColor = resolvedColor
        (webView as? LoungeReaderWebView)?.applyBackingColor(resolvedColor)
        guard ["light", "friday", "jarvis", "ultron"].contains(mapped), mapped != theme else { return }
        theme = mapped
        guard account != nil, let webView else { return }
        installScripts(on: webView)
        webView.evaluateJavaScript(Self.themeScript(mapped), completionHandler: nil)
    }

    private static func fallbackBackgroundColor(for id: String) -> NSColor {
        if id == "jarvis" || id == "ultron" || id == "night" {
            return NSColor(srgbRed: 0x1a / 255.0, green: 0x18 / 255.0, blue: 0x16 / 255.0, alpha: 1)
        }
        return NSColor(srgbRed: 0xf7 / 255.0, green: 0xf3 / 255.0, blue: 0xeb / 255.0, alpha: 1)
    }

    private static func themeScript(_ id: String) -> String {
        "document.documentElement.dataset.theme = '\(id)';"
            + "document.documentElement.style.colorScheme = '\(id == "jarvis" || id == "ultron" || id == "night" ? "dark" : "light")';"
    }

    private var paneModeScript: String {
        "document.body.classList.toggle('hanbra-roundtable', \(showsRoundtable));"
    }

    private func applyPaneMode() {
        guard account != nil, let webView else { return }
        installScripts(on: webView)
        webView.evaluateJavaScript(paneModeScript, completionHandler: nil)
    }

    private func installScripts(on webView: WKWebView) {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        controller.addUserScript(WKUserScript(source: Self.pageSizeScript, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
        // 하나 앱과 같은 표시: 앱용 한 줄 구성과 '제목 → 앱 안 읽기' 연결을 켠다.
        let marker = """
            window.__HANA_IOS_INTERNAL_BROWSER__ = true;
            document.documentElement.classList.add('hana-ios-app');
            document.addEventListener('DOMContentLoaded', () => document.body.classList.add('hana-ios-app'));
            \(Self.themeScript(theme))
            """
        controller.addUserScript(WKUserScript(source: marker, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        for source in [Self.imageScript, Self.loungeScript, Self.promoBannerScript, Self.cornerScript, Self.heightScript] {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentEnd,
                                                  forMainFrameOnly: true, in: Self.world))
        }
        controller.addUserScript(WKUserScript(source: paneModeScript, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: true, in: Self.world))
    }

    /// 라운지에서는 기사 목록을 한 페이지에 50개씩 보이고 순번도 페이지에 맞춘다.
    private static let pageSizeScript = #"""
        (() => {
          let grouping;
          const install = (value) => {
            if (!value || typeof value.buildGroupPage !== 'function') return value;
            const original = value.buildGroupPage;
            Object.defineProperty(value, 'buildGroupPage', {
              configurable: true,
              value(items, options) { return original.call(this, items, { ...(options || {}), pageSize: 50 }); }
            });
            return value;
          };
          Object.defineProperty(window, 'HanstreeReaderGrouping', {
            configurable: true,
            get() { return grouping; },
            set(value) { grouping = install(value); }
          });
          const renumber = () => {
            const page = Number((document.getElementById('readerPageInfo')?.textContent || '').split('/')[0]) || 1;
            document.querySelectorAll('#readerList .reader-group-item .row-ordinal').forEach((button, index) => {
              const ordinal = (page - 1) * 50 + index + 1;
              if (button.textContent !== String(ordinal)) button.textContent = String(ordinal);
              button.setAttribute('aria-label', `${ordinal}번 - 안 읽은 글 최대 20개 일괄 열기`);
            });
          };
          const observe = () => {
            const list = document.getElementById('readerList');
            const page = document.getElementById('readerPageInfo');
            if (!list || !page) return false;
            new MutationObserver(renumber).observe(list, { childList: true });
            new MutationObserver(renumber).observe(page, { childList: true });
            renumber();
            return true;
          };
          if (!observe()) new MutationObserver((_, observer) => { if (observe()) observer.disconnect(); })
            .observe(document.documentElement, { childList: true, subtree: true });
        })();
        """#

    fileprivate func updateDocumentHeight(_ value: Double, slot: Double, from sourceWebView: WKWebView?,
                                          hasSourceWebView: Bool, controllerID: ObjectIdentifier) {
        guard account != nil, let current = webView else { return }
        if hasSourceWebView {
            guard sourceWebView === current else { return }
        } else {
            guard ObjectIdentifier(current.configuration.userContentController) == controllerID else { return }
        }
        guard value.isFinite, value > 0 else { return }
        let height = CGFloat(min(100_000, max(180, value)))
        if abs(documentHeight - height) > 2 { documentHeight = height }
        let offset: CGFloat? = slot.isFinite && slot >= 0 ? CGFloat(min(100_000, slot)) : nil
        if switchOffset != offset { switchOffset = offset }
    }

    private static let heightScript = """
        (() => {
          const root = document.documentElement;
          const body = document.body;
          if (!root || !body) return;

          const containerIds = new Set(['readerContainer', 'readerMainView', 'readerList', 'readerDigestPanel', 'digestSummaryArea']);
          const num = (value) => {
            const parsed = parseFloat(value);
            return Number.isFinite(parsed) ? parsed : 0;
          };
          const isVisible = (el) => {
            if (!el || el.nodeType !== 1) return false;
            const cs = getComputedStyle(el);
            if (cs.display === 'none' || cs.position === 'fixed') return false;
            const rect = el.getBoundingClientRect();
            return rect.width > 0 || rect.height > 0;
          };

          const measureBox = (el, originTop, containerNodes) => {
            if (!isVisible(el)) return { edge: 0, margin: 0 };
            const cs = getComputedStyle(el);
            const isContainer = el === body || containerIds.has(el.id)
              || containerNodes.some((node) => el !== node && el.contains(node));
            if (!isContainer) {
              return { edge: el.getBoundingClientRect().bottom - originTop, margin: num(cs.marginBottom) };
            }
            let innerEdge = 0;
            let innerMargin = 0;
            let hasChild = false;
            for (const child of el.children) {
              const res = measureBox(child, originTop, containerNodes);
              if (res.edge <= 0) continue;
              hasChild = true;
              if (res.edge + res.margin > innerEdge + innerMargin) {
                innerEdge = res.edge;
                innerMargin = res.margin;
              }
            }
            if (!hasChild) {
              if (el.textContent && el.textContent.trim()) {
                const range = document.createRange();
                range.selectNodeContents(el);
                const textRect = range.getBoundingClientRect();
                if (textRect.width > 0 || textRect.height > 0) innerEdge = textRect.bottom - originTop;
              }
              if (innerEdge === 0) {
                innerEdge = el.getBoundingClientRect().top - originTop + num(cs.paddingTop) + num(cs.borderTopWidth);
              }
            }
            const foot = num(cs.paddingBottom) + num(cs.borderBottomWidth);
            const ownMargin = num(cs.marginBottom);
            if (foot > 0) return { edge: innerEdge + innerMargin + foot, margin: ownMargin };
            return { edge: innerEdge, margin: Math.max(innerMargin, ownMargin) };
          };

          let rafId = 0;
          let lastHeight = 0;
          let lastSlot = -1;
          let lastWidth = root.clientWidth;
          const observed = new WeakSet();
          const contentObserver = new ResizeObserver(() => scheduleFit());
          const watchContent = () => {
            for (const id of containerIds) {
              const el = document.getElementById(id);
              if (el && !observed.has(el)) {
                observed.add(el);
                contentObserver.observe(el);
              }
            }
            const banner = document.getElementById('hanbraLoungePromoBanner');
            if (banner && !observed.has(banner)) {
              observed.add(banner);
              contentObserver.observe(banner);
            }
          };

          const fit = () => {
            watchContent();
            const containerNodes = [];
            for (const id of containerIds) {
              const el = document.getElementById(id);
              if (el) containerNodes.push(el);
            }
            const originTop = root.getBoundingClientRect().top;
            const measured = measureBox(body, originTop, containerNodes);
            const height = Math.ceil(measured.edge + measured.margin);
            const gap = document.getElementById('hanbraPaneSlot');
            const slot = gap && isVisible(gap) ? Math.round(gap.getBoundingClientRect().top - originTop) : -1;
            if (height > 0 && (height !== lastHeight || slot !== lastSlot)) {
              lastHeight = height;
              lastSlot = slot;
              window.webkit.messageHandlers.loungeReaderHeight.postMessage({ height, slot });
            }
          };

          const scheduleFit = () => {
            if (rafId) return;
            rafId = requestAnimationFrame(() => {
              rafId = 0;
              fit();
            });
          };

          new ResizeObserver(() => {
            const width = root.clientWidth;
            if (width !== lastWidth) {
              lastWidth = width;
              scheduleFit();
            }
          }).observe(root);

          new MutationObserver((mutations) => {
            for (const mutation of mutations) {
              const target = mutation.target && mutation.target.nodeType === 1
                ? mutation.target
                : mutation.target && mutation.target.parentElement;
              if (!target || !target.closest || !target.closest('#hanbraImagePreview')) {
                scheduleFit();
                return;
              }
            }
          }).observe(body, {
            childList: true,
            subtree: true,
            characterData: true,
            attributes: true,
            attributeFilter: ['class', 'style', 'hidden']
          });

          document.addEventListener('load', scheduleFit, true);
          document.addEventListener('error', scheduleFit, true);
          window.addEventListener('load', scheduleFit);
          if (document.fonts && document.fonts.ready) document.fonts.ready.then(scheduleFit);
          fit();
        })();
        """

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
            let retries = 0;
            let retryTimer = 0;
            const scheduleRetry = (text) => {
                if (retries >= 4 || retryTimer) return;
                retries += 1;
                retryTimer = window.setTimeout(() => {
                    retryTimer = 0;
                    if (paragraph.textContent === text) decorate();
                }, 1500);
            };
            const decorate = async () => {
                const text = paragraph.textContent;
                if (!text) return;
                if (text !== shown) {
                    shown = text;
                    retries = 0;
                    if (retryTimer) window.clearTimeout(retryTimer);
                    retryTimer = 0;
                } else if (document.getElementById('hanbraBriefingPhoto')) {
                    return;
                }
                try {
                    const [digest, pool] = await Promise.all([read('/api/reader/digest'), read('/api/reader?limit=100&sort=latest')]);
                    if (paragraph.textContent !== text) return;
                    const lines = [].concat((digest && digest.summaryLines) || [], (digest && digest.detailLines) || []);
                    const items = (pool && pool.items) || [];
                    let found = null;
                    for (const cited of lines.flatMap((line) => (line && line.citations) || [])) {
                        const item = items.find((candidate) => candidate.id === cited.id || pageKey(candidate.url) === pageKey(cited.url));
                        if (item && /^https:\\/\\//.test(item.thumbnail || '') && /^https:\\/\\//.test(item.url || '')) { found = item; break; }
                    }
                    const old = document.getElementById('hanbraBriefingPhoto');
                    if (old) old.remove();
                    if (!found) { scheduleRetry(text); return; }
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
                    scheduleRetry(text);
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
    ///    브리핑 칸은 분류·정렬 줄 위로 옮기고, 다시 생성·복사 단추는 작은 아이콘으로 보인다(누르기 동작은 원본 그대로).
    /// 4) 목록·단추는 창이 좁아도 공개 모아보기의 데스크톱 배치(한 줄 36pt, 작성자·댓글 수 표시)를 쓴다.
    static let loungeScript = """
        (() => {
            // 아이콘 그림. 따옴표를 부호화해 아래 CSS 문자열과 섞이지 않게 한다.
            const glyph = (shape) => 'url("data:image/svg+xml,' + encodeURIComponent(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" fill="none" stroke="black" stroke-width="1.5" '
                + 'stroke-linecap="round" stroke-linejoin="round">' + shape + '</svg>') + '")';
            const style = document.createElement('style');
            style.textContent = 'body.hana-ios-app .reader-toolbar-bar .reader-toolbar-row{padding-right:0 !important}'
                + '.app-compact-toolbar .reader-toolbar-row{display:none !important}'
                + '.app-compact-toolbar .reader-subtoolbar-row{padding-top:0 !important;margin-top:0 !important;border-top:0 !important}'
                + '.app-compact-toolbar .reader-bulk-group .reader-bulk-btn:first-of-type::before{content:none}'
                + '#digestSummaryParagraph.is-collapsed{display:block !important;-webkit-line-clamp:none !important;'
                + 'max-height:none !important;overflow:visible !important}'
                + '#digestSummaryParagraph{cursor:auto !important}'
                + '#digestToggleBtn{display:none !important}'
                // 브리핑 제목 왼쪽의 요약 문서 그림. 빈 content 라 제목 글자와 접근성 이름은 그대로다.
                + '#readerDigestPanel .digest-title::before{content:"";display:inline-block;width:0.9em;height:0.9em;'
                + 'margin-right:5px;vertical-align:-0.08em;background:currentColor;-webkit-mask:'
                + glyph('<path d="M4 1.75h5l3 3v9.5H4a1.5 1.5 0 0 1-1.5-1.5v-9.5A1.5 1.5 0 0 1 4 1.75z"/>'
                    + '<path d="M9 1.75v3h3M5 7h5M5 9.5h5M5 12h3"/>') + ' center/contain no-repeat}'
                + '#readerDigestPanel .digest-header-actions{gap:4px}'
                + '#readerDigestPanel .digest-header-actions button{position:relative;width:26px;height:26px;'
                + 'min-width:0;min-height:0;padding:0;font-size:0}'
                + '#readerDigestPanel .digest-header-actions button::before{content:"";width:14px;height:14px;'
                + 'background:currentColor;-webkit-mask:var(--hanbra-glyph) center/contain no-repeat}'
                + '#btnRegenerateDigest{--hanbra-glyph:'
                + glyph('<path d="M13.5 8a5.5 5.5 0 1 1-1.4-3.7"/><path d="M13.5 2.5v2.8h-2.8"/>') + '}'
                + '#btnRegenerateDigest:disabled::before{animation:hanbraSpin 1s linear infinite}'
                + '@keyframes hanbraSpin{to{transform:rotate(360deg)}}'
                + '#btnCopyDigest{--hanbra-glyph:'
                + glyph('<rect x="5.5" y="5.5" width="8" height="8" rx="1.5"/>'
                    + '<path d="M3.5 10.5H3A1.5 1.5 0 0 1 1.5 9V3A1.5 1.5 0 0 1 3 1.5h6A1.5 1.5 0 0 1 10.5 3v.5"/>') + '}'
                // 복사 결과는 원본이 바꾸는 접근성 이름(…완료·…실패)을 따라 그림과 말풍선으로 보인다.
                + '#btnCopyDigest[aria-label$="완료"]{--hanbra-glyph:' + glyph('<path d="M3 8.5l3.2 3.2L13 4.5"/>') + '}'
                + '#btnCopyDigest[aria-label$="실패"]{--hanbra-glyph:' + glyph('<path d="M4 4l8 8M12 4l-8 8"/>') + '}'
                + '#btnCopyDigest:is([aria-label$="완료"],[aria-label$="실패"])::after{content:attr(aria-label);'
                + 'position:absolute;right:0;top:calc(100% + 2px);z-index:1;padding:3px 6px;border:1px solid var(--line-2);'
                + 'border-radius:4px;white-space:nowrap;font-size:12px;line-height:1.25;background:var(--surface);color:var(--ink)}'
                + '#readerContainer{box-sizing:border-box;padding:\(paneTopInset)px 0 32px !important}'
                // 브리핑 카드와 목록 사이에 앱의 모아보기·원탁회의 전환 자리를 비우고, 원탁회의에서는 그 아래를 가린다.
                // 가리기만 하므로 목록의 배치·필터·페이지는 그대로다.
                + '#hanbraPaneSlot{flex:0 0 auto;height:\(Int(LoungePaneSwitch.height))px;margin:8px 0}'
                + 'body.hanbra-roundtable #hanbraPaneSlot~*{visibility:hidden !important}'
                // 원탁회의에서는 대화 자리를 위해 브리핑을 두 줄로 줄이고 배너·사진은 접는다. '펼치기'로 전문을 본다.
                + 'body.hanbra-roundtable #hanbraLoungePromoBanner{display:none !important}'
                + 'body.hanbra-roundtable #readerDigestPanel{padding-top:8px !important;padding-bottom:8px !important}'
                + 'body.hanbra-roundtable:not(.hanbra-digest-open) #digestSummaryParagraph{display:-webkit-box !important;'
                + '-webkit-box-orient:vertical;-webkit-line-clamp:2 !important;overflow:hidden !important}'
                + 'body.hanbra-roundtable:not(.hanbra-digest-open) #hanbraBriefingPhoto{display:none}'
                + '#readerDigestPanel .digest-header-actions #hanbraDigestToggle{width:auto;padding:0 8px;font-size:12px}'
                + '#readerDigestPanel .digest-header-actions #hanbraDigestToggle::before{content:none}'
                + 'body:not(.hanbra-roundtable) #hanbraDigestToggle{display:none !important}'
                // 목록 행의 원본 좌우 들여쓰기를 없애 기사 카드 가장자리를 모아보기 폭 안에서 맞춘다.
                + '#readerList>*{box-sizing:border-box!important;width:100%!important;margin-left:0!important;margin-right:0!important}'
                // 정렬 바와 목록을 하나의 공통 카드로 묶어 외곽/배경/모서리를 한 번만 그리고, 얇은 구분선 아래 첫 글을 둔다.
                + '#hanbraReaderCard{background:var(--card);border:1px solid var(--line);border-radius:10px;overflow:hidden}'
                + '#hanbraReaderCard .reader-toolbar-bar{background:transparent !important;border:0 !important;'
                + 'border-bottom:1px solid var(--line) !important;border-radius:0 !important;margin:0 !important;'
                + 'padding:8px 14px !important;box-shadow:none !important}'
                + '#hanbraReaderCard .reader-subtoolbar-row{display:flex;align-items:center;justify-content:space-between;gap:8px;flex-wrap:wrap}'
                + '#hanbraReaderCard .reader-toolbar-bar button,#hanbraReaderCard .reader-toolbar-bar .btn{'
                + 'border:0 !important;background:transparent !important;box-shadow:none !important;border-radius:6px;'
                + 'padding:4px 8px;color:var(--muted,var(--ink));font-weight:500}'
                + '#hanbraReaderCard .reader-toolbar-bar button:hover{color:var(--ink);'
                + 'background:color-mix(in srgb,var(--ink) 6%,transparent) !important}'
                + '#hanbraReaderCard .reader-toolbar-bar button:focus-visible{outline:2px solid var(--ink);outline-offset:1px}'
                + '#hanbraReaderCard .reader-toolbar-bar button:is(.is-active,.active,[aria-pressed="true"],[aria-selected="true"]){'
                + 'color:var(--ink) !important;font-weight:700 !important;background:color-mix(in srgb,var(--ink) 10%,transparent) !important}'
                + '#hanbraReaderCard .reader-bulk-group{display:inline-flex;align-items:center;gap:2px;white-space:nowrap;flex-wrap:nowrap}'
                + '#hanbraReaderCard .reader-bulk-group .reader-bulk-btn{padding:3px 6px;font-size:12px}'
                + '#hanbraReaderCard #readerList.reader-list{background:transparent !important;border:0 !important;'
                + 'border-radius:0 !important;margin-top:0 !important;box-shadow:none !important}'
                // 원본 목록의 높이 제한·내부 스크롤을 풀어 목록 전체 높이가 라운지 페이지에 포함되게 한다.
                + '#readerContainer,#readerMainView,#readerList{height:auto !important;min-height:0 !important;'
                + 'max-height:none !important;flex:0 0 auto !important;overflow:visible !important}'
                + 'html,body{height:auto !important;min-height:0 !important;max-height:none !important;'
                + 'overflow:hidden !important;scrollbar-width:none !important}'
                + 'html::-webkit-scrollbar,body::-webkit-scrollbar{display:none !important;width:0 !important;height:0 !important}'
                // 원본 문서가 바꿔 둔 글꼴을 공개 모아보기의 글꼴로.
                + 'body{font-family:var(--sans)}';
            document.head.appendChild(style);
            // 원본 문서·`reader.css` 의 앱 전용(휴대폰) 분기와 좁은 폭 분기만 걷어 공개 모아보기의 데스크톱 규칙을 그대로 쓴다.
            // 값은 여기에 옮겨 적지 않으며, 앱 연결에 필요한 DOM·스크립트는 건드리지 않는다.
            const desktop = () => {
                for (const sheet of document.styleSheets) {
                    let rules;
                    try { rules = sheet.cssRules; } catch (e) { continue; }
                    const reader = String(sheet.href).includes('/reader.css');
                    for (let i = rules.length - 1; i >= 0; i--) {
                        const rule = rules[i];
                        const selector = rule.selectorText || '';
                        if ((reader && rule.media && rule.media.mediaText.includes('max-width'))
                            || selector.includes('#adapterAssetFallback') || selector.includes('.app-adapted')) {
                            sheet.deleteRule(i);
                        } else if (selector.includes('.app-compact-toolbar') && rule.style.minHeight) {
                            // 앱의 손가락 크기 단추 대신 원본 단추 크기. 공용 `.btn` 의 최소 높이가 올라오지 않게 0 으로 둔다.
                            rule.style.setProperty('min-height', '0');
                            rule.style.removeProperty('font-size');
                        }
                    }
                }
            };
            desktop();
            // 늦게 도착하거나 다시 받은 스타일에도 같게 적용한다.
            document.addEventListener('load', desktop, true);

            // 정렬 바와 목록을 하나의 공통 카드(#hanbraReaderCard)로 묶고, 브리핑과 라운지 배너는
            // 별도의 공통 카드(#hanbraLoungeCard)로 묶는다(재실행 안전).
            const mainView = document.getElementById('readerMainView');
            const digestPanel = document.getElementById('readerDigestPanel');
            const toolbar = mainView ? mainView.querySelector('.reader-toolbar-bar') : null;
            const list = document.getElementById('readerList');
            let card = document.getElementById('hanbraReaderCard');
            if (mainView && toolbar && list && !card) {
                card = document.createElement('div');
                card.id = 'hanbraReaderCard';
                mainView.insertBefore(card, toolbar);
                card.appendChild(toolbar);
                card.appendChild(list);
            }
            if (mainView && digestPanel) {
                let lounge = document.getElementById('hanbraLoungeCard');
                if (!lounge) {
                    lounge = document.createElement('div');
                    lounge.id = 'hanbraLoungeCard';
                }
                const anchor = card && card.parentNode === mainView ? card : (toolbar && toolbar.parentNode === mainView ? toolbar : null);
                const loungeInMain = lounge.parentNode === mainView;
                const loungeAfterAnchor = loungeInMain && anchor !== null && !lounge.contains(anchor) &&
                    (anchor.compareDocumentPosition(lounge) & Node.DOCUMENT_POSITION_FOLLOWING) !== 0;
                if (anchor && (!loungeInMain || loungeAfterAnchor)) {
                    mainView.insertBefore(lounge, anchor);
                } else if (!anchor && !loungeInMain) {
                    const reference = digestPanel.parentNode === mainView ? digestPanel : null;
                    mainView.insertBefore(lounge, reference);
                }
                // 브리핑은 항상 배너보다 위인 카드의 첫 자식으로 유지한다.
                if (digestPanel.parentNode !== lounge || lounge.firstElementChild !== digestPanel) {
                    lounge.insertBefore(digestPanel, lounge.firstElementChild);
                }
                if (!document.getElementById('hanbraPaneSlot')) {
                    const slot = document.createElement('div');
                    slot.id = 'hanbraPaneSlot';
                    slot.setAttribute('aria-hidden', 'true');
                    lounge.after(slot);
                }
            }

            // 아이콘만 보이므로 이름과 툴팁을 채운다. 복사 단추는 `reader.js` 가 나중에 만들고
            // 이름(완료·실패 포함)도 직접 바꾸므로, 그 이름은 덮어쓰지 않고 툴팁만 맞춘다.
            const actions = digestPanel ? digestPanel.querySelector('.digest-header-actions') : null;
            if (!actions) return;
            const set = (button, name, value) => { if (button.getAttribute(name) !== value) button.setAttribute(name, value); };
            const describe = () => {
                const regen = actions.querySelector('#btnRegenerateDigest');
                if (regen) {
                    const label = regen.disabled ? '브리핑 다시 생성 중' : '브리핑 다시 생성';
                    set(regen, 'aria-label', label);
                    set(regen, 'title', label);
                }
                const copy = actions.querySelector('#btnCopyDigest');
                if (copy) set(copy, 'title', copy.getAttribute('aria-label') || '브리핑 복사');
            };
            new MutationObserver(describe).observe(actions, {
                childList: true, subtree: true, attributes: true, attributeFilter: ['aria-label', 'disabled']
            });
            describe();

            // 원탁회의에서 두 줄로 줄인 브리핑을 펼치고 접는다.
            if (actions.querySelector('#hanbraDigestToggle')) return;
            const toggle = document.createElement('button');
            toggle.id = 'hanbraDigestToggle';
            toggle.type = 'button';
            toggle.className = 'btn small ghost';
            const label = () => {
                const open = document.body.classList.contains('hanbra-digest-open');
                toggle.textContent = open ? '접기' : '펼치기';
                set(toggle, 'aria-expanded', String(open));
                set(toggle, 'aria-label', open ? '브리핑 접기' : '브리핑 전체 펼치기');
            };
            toggle.addEventListener('click', () => {
                document.body.classList.toggle('hanbra-digest-open');
                label();
            });
            label();
            actions.prepend(toggle);
        })();
        """

    /// 모아보기 문서(브리핑·목록·단추·입력·썸네일·배너)의 둥근 사각형도 시세 카드와 같은 값을 쓴다.
    /// 원본 선택자를 옮겨 적지 않고 스타일 규칙의 모서리 값만 바꾼다. 각진 모서리(0), 2px 이하의 작은 막대,
    /// 원(%)·알약(20px 이상), 스위치류는 그대로 둔다.
    private static let cornerScript = """
        (() => {
            const radius = '\(Int(LoungeCorner.radius))px';
            const names = ['border-top-left-radius', 'border-top-right-radius',
                'border-bottom-right-radius', 'border-bottom-left-radius'];
            const excluded = /switch|slider|pill|avatar|spinner|progress|scrollbar/i;
            const keep = (token) => {
                let value = token.trim();
                const reference = value.match(/^var\\(\\s*(--[\\w-]+)\\s*(?:,\\s*([^()]*))?\\)$/);
                if (reference) {
                    value = (getComputedStyle(document.documentElement).getPropertyValue(reference[1])
                        || reference[2] || '').trim();
                    if (!value) return false;
                }
                if (value === '' || value === '/' || value === 'inherit' || value.includes('%')) return true;
                const plain = value.match(/^([\\d.]+)(px|em|rem)?$/);
                if (!plain) return false;
                const size = parseFloat(plain[1]) * (plain[2] && plain[2] !== 'px' ? 16 : 1);
                return size <= 2 || size >= 20;
            };
            // 괄호 안의 빈칸은 나누지 않는다.
            const split = (value) => {
                const tokens = [];
                let depth = 0, current = '';
                for (const character of value) {
                    if (character === '(') depth += 1;
                    if (character === ')') depth -= 1;
                    if (depth === 0 && /\\s/.test(character)) {
                        if (current) tokens.push(current);
                        current = '';
                    } else {
                        current += character;
                    }
                }
                if (current) tokens.push(current);
                return tokens;
            };
            const replace = (style, name) => {
                const value = style.getPropertyValue(name).trim();
                if (!value) return false;
                const next = split(value).map((token) => keep(token) ? token : radius).join(' ');
                if (next !== value) style.setProperty(name, next, style.getPropertyPriority(name));
                return true;
            };
            const walk = (rules) => {
                for (const rule of rules) {
                    if (rule.cssRules && rule.cssRules.length) walk(rule.cssRules);
                    if (!rule.style || excluded.test(rule.selectorText || '')) continue;
                    if (!replace(rule.style, 'border-radius')) {
                        for (const name of names) replace(rule.style, name);
                    }
                }
            };
            const unify = () => {
                for (const sheet of document.styleSheets) {
                    try { walk(sheet.cssRules); } catch (e) { continue; }
                }
            };
            unify();
            document.addEventListener('load', unify, true);
            new MutationObserver(unify).observe(document.head, { childList: true, subtree: true, characterData: true });
        })();
        """

    private static let bannerPhotoDataURL = promoDataURL(resource: "banner-photo", extension: "png", mimeType: "image/png")
    private static let logoPromoDataURL = promoDataURL(resource: "logo", extension: "png", mimeType: "image/png")

    private static func promoDataURL(resource: String, extension ext: String, mimeType: String) -> String? {
        guard let url = Bundle.main.url(forResource: resource, withExtension: ext, subdirectory: "LoungePromo"),
              let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }

    private static let promoBannerScript: String = {
        let photoSrc = bannerPhotoDataURL ?? ""
        let logoSrc = logoPromoDataURL ?? ""
        let packagePhoto = promoDataURL(resource: "package", extension: "jpg", mimeType: "image/jpeg") ?? ""
        let potPhoto = promoDataURL(resource: "pot", extension: "jpg", mimeType: "image/jpeg") ?? ""
        let greyPhoto = promoDataURL(resource: "grey", extension: "jpg", mimeType: "image/jpeg") ?? ""
        let rotation = Bundle.main.url(forResource: "rotation", withExtension: "js", subdirectory: "LoungePromo")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        return """
        (() => {
            if (document.getElementById('hanbraLoungePromoBanner')) return;
            const mainView = document.getElementById('readerMainView');
            if (!mainView) return;
            const digestPanel = document.getElementById('readerDigestPanel');
            const toolbar = mainView.querySelector('.reader-toolbar-bar');

            const chevron = 'url("data:image/svg+xml,' + encodeURIComponent(
                '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 12 12" fill="none" stroke="black" '
                + 'stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"><path d="M3 9L9 3M4.5 3H9v4.5"/></svg>')
                + '")';
            const style = document.createElement('style');
            style.id = 'hanbraLoungePromoStyle';
            style.textContent = '#hanbraLoungeCard{box-sizing:border-box;width:100%;margin:0;padding:0;'
                + 'border:1px solid var(--line);border-radius:10px;background:var(--card);overflow:hidden}'
                + '#hanbraLoungeCard #readerDigestPanel{margin:0;border:0;border-radius:0}'
                + '#hanbraLoungePromoBanner{display:flex;align-items:center;gap:14px;box-sizing:border-box;'
                + 'width:100%;height:94px;margin:4px 0;padding:8px;overflow:hidden;'
                + 'border:1px solid var(--line);border-radius:10px;'
                + 'background:var(--card);color:var(--ink);'
                + 'text-decoration:none;cursor:pointer;transition:border-color .15s ease,background-color .15s ease}'
                + '#hanbraLoungeCard #hanbraLoungePromoBanner{margin:0;border:0;border-top:1px solid var(--line);border-radius:0}'
                + '#hanbraLoungePromoBanner:hover{border-color:var(--line-2,var(--line))}'
                + '#hanbraLoungePromoBanner:focus-visible{outline:2px solid var(--ink);outline-offset:2px}'
                + '#hanbraLoungeCard #hanbraLoungePromoBanner:focus-visible{outline-offset:-3px}'
                + '#hanbraLoungePromoPhoto{flex:0 0 auto;height:76px;width:auto;max-width:100%;aspect-ratio:750/660;'
                + 'border-radius:6px;overflow:hidden}'
                + '#hanbraLoungePromoPhotoMain{display:block;width:100%;height:100%;object-fit:contain;object-position:center}'
                + '#hanbraLoungePromoBody{flex:1 1 0;min-width:0;display:flex;flex-direction:column;'
                + 'justify-content:center;align-items:flex-start;gap:4px}'
                + '#hanbraLoungePromoLogoWrap{display:inline-flex;align-items:center;max-width:100%}'
                + 'html[data-theme="jarvis"] #hanbraLoungePromoLogoWrap,'
                + 'html[data-theme="ultron"] #hanbraLoungePromoLogoWrap{background:rgba(255,255,255,.92);padding:2px 7px;border-radius:6px}'
                + '#hanbraLoungePromoLogo{display:block;width:88px;height:34px;max-width:100%;'
                + 'object-fit:contain;object-position:left center;mix-blend-mode:multiply}'
                + '#hanbraLoungePromoFallbackBrand{font-size:16px;font-weight:700;line-height:1.2;color:var(--ink)}'
                + '#hanbraLoungePromoSubtitle{font-size:13px;font-weight:600;line-height:1.3;'
                + 'color:var(--ink);word-break:keep-all}'
                + '#hanbraLoungePromoCta{flex:0 0 auto;display:inline-flex;align-items:center;gap:5px;'
                + 'margin-right:19px;color:#4a3728;font-size:13px;font-weight:500;letter-spacing:-0.01em;'
                + 'line-height:1.2;white-space:nowrap;transition:color .15s ease}'
                + '#hanbraLoungePromoCta>span{text-decoration:underline;text-decoration-thickness:1px;'
                + 'text-underline-offset:3px;text-decoration-color:transparent;transition:text-decoration-color .15s ease}'
                + '#hanbraLoungePromoCta::after{content:"";display:inline-block;width:11px;height:11px;flex:0 0 auto;'
                + 'background:#6f5643;-webkit-mask:' + chevron + ' center/contain no-repeat;'
                + 'transition:background-color .15s ease}'
                + '#hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta{color:#2f2116}'
                + '#hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta>span{'
                + 'text-decoration-color:color-mix(in srgb,currentColor 55%,transparent)}'
                + '#hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta::after{background:#4a3728}'
                + 'html[data-theme="jarvis"] #hanbraLoungePromoCta,'
                + 'html[data-theme="ultron"] #hanbraLoungePromoCta{color:var(--ink)}'
                + 'html[data-theme="jarvis"] #hanbraLoungePromoCta::after,'
                + 'html[data-theme="ultron"] #hanbraLoungePromoCta::after{'
                + 'background:var(--muted,color-mix(in srgb,var(--ink) 72%,transparent))}'
                + 'html[data-theme="jarvis"] #hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta,'
                + 'html[data-theme="ultron"] #hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta{'
                + 'color:color-mix(in srgb,var(--ink) 88%,#fff)}'
                + 'html[data-theme="jarvis"] #hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta::after,'
                + 'html[data-theme="ultron"] #hanbraLoungePromoBanner:is(:hover,:focus-visible) #hanbraLoungePromoCta::after{'
                + 'background:var(--ink)}'
                + '@media (prefers-reduced-motion:reduce){'
                + '#hanbraLoungePromoBanner,#hanbraLoungePromoCta,#hanbraLoungePromoCta::after,'
                + '#hanbraLoungePromoCta>span{transition:none}}'
                + '@media (max-width:400px){'
                + '#hanbraLoungePromoBanner{height:auto;min-height:94px;flex-wrap:wrap;gap:8px 10px;padding:8px}'
                + '#hanbraLoungePromoBody{flex:1 1 110px}'
                + '#hanbraLoungePromoLogo{width:78px;height:30px}'
                + '#hanbraLoungePromoCta{align-self:auto;margin-left:auto}}';
            if (!document.getElementById('hanbraLoungePromoStyle')) document.head.appendChild(style);

            const banner = document.createElement('a');
            banner.id = 'hanbraLoungePromoBanner';
            banner.href = 'https://smartstore.naver.com/hantongbox';
            banner.target = '_blank';
            banner.rel = 'noopener noreferrer';
            banner.dataset.hanbraTitle = '한통도시락 · 배달전용 보온식판';
            banner.setAttribute('aria-label', '한통도시락 배달전용 보온식판 스토어 보기');

            const photoSrc = '\(photoSrc)';
            if (photoSrc) {
                const photoBox = document.createElement('span');
                photoBox.id = 'hanbraLoungePromoPhoto';
                photoBox.setAttribute('aria-hidden', 'true');
                const photo = document.createElement('img');
                photo.id = 'hanbraLoungePromoPhotoMain';
                photo.src = photoSrc;
                photo.alt = '';
                photoBox.appendChild(photo);
                banner.appendChild(photoBox);
            }

            const body = document.createElement('span');
            body.id = 'hanbraLoungePromoBody';
            body.setAttribute('aria-hidden', 'true');

            const logoWrap = document.createElement('span');
            logoWrap.id = 'hanbraLoungePromoLogoWrap';
            const logoSrc = '\(logoSrc)';
            if (logoSrc) {
                const logo = document.createElement('img');
                logo.id = 'hanbraLoungePromoLogo';
                logo.src = logoSrc;
                logo.alt = '';
                logoWrap.appendChild(logo);
            } else {
                const fallback = document.createElement('span');
                fallback.id = 'hanbraLoungePromoFallbackBrand';
                fallback.textContent = '한통도시락';
                logoWrap.appendChild(fallback);
            }
            body.appendChild(logoWrap);

            const subtitle = document.createElement('span');
            subtitle.id = 'hanbraLoungePromoSubtitle';
            subtitle.textContent = '배달전용 보온식판';
            body.appendChild(subtitle);
            banner.appendChild(body);

            const cta = document.createElement('span');
            cta.id = 'hanbraLoungePromoCta';
            cta.setAttribute('aria-hidden', 'true');
            const ctaText = document.createElement('span');
            ctaText.textContent = '스토어 보기';
            cta.appendChild(ctaText);
            banner.appendChild(cta);

            const anchor = document.getElementById('hanbraReaderCard') || toolbar;
            let lounge = digestPanel ? document.getElementById('hanbraLoungeCard') : null;
            if (digestPanel && !lounge) {
                lounge = document.createElement('div');
                lounge.id = 'hanbraLoungeCard';
            }
            if (digestPanel && lounge) {
                if (mainView && lounge.parentNode !== mainView) {
                    const card = document.getElementById('hanbraReaderCard');
                    if (card && card.parentNode === mainView) {
                        mainView.insertBefore(lounge, card);
                    } else if (digestPanel.parentNode === mainView) {
                        mainView.insertBefore(lounge, digestPanel);
                    } else {
                        mainView.appendChild(lounge);
                    }
                }
                // 브리핑은 카드의 첫 자식으로 두고, 배너는 그 아래에만 둔다.
                if (digestPanel.parentNode !== lounge || lounge.firstElementChild !== digestPanel) {
                    lounge.insertBefore(digestPanel, lounge.firstElementChild);
                }
                if (banner.parentNode !== lounge) {
                    lounge.insertBefore(banner, digestPanel.nextElementSibling);
                }
            } else if (anchor && anchor.parentNode === mainView) {
                mainView.insertBefore(banner, anchor);
            } else if (digestPanel && digestPanel.parentNode === mainView) {
                digestPanel.after(banner);
            } else if (mainView) {
                mainView.insertBefore(banner, mainView.firstChild);
            }
            const packagePhoto = '\(packagePhoto)';
            const potPhoto = '\(potPhoto)';
            const greyPhoto = '\(greyPhoto)';
            \(rotation)
        })();
        """
    }()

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
              let current = webView?.url, isTrusted(current) else { return false }
        return Self.paths.contains(current.path)
    }

    /// 모아보기가 열 수 있는 원문: 공인 인터넷의 HTTPS 주소(놀이터 자신은 제외).
    func articleURL(_ raw: String) -> URL? {
        guard let url = LoungeLinkPolicy.publicArticleURL(raw), url.host?.lowercased() != origin.host else { return nil }
        return url
    }

    private func open(_ urls: [URL]) {
        guard let activeWebView = webView, let owner = account else { return }
        let activeBulkKey = bulkKey
        let addresses = urls.map(\.absoluteString)
        // 탭 이름으로 쓸 제목만 화면에서 읽는다.
        let titles = """
            const found = {};
            for (const link of document.querySelectorAll('a.reader-row-main, a.reader-related-link, a#hanbraLoungePromoBanner')) {
                const address = link.getAttribute('href');
                if (!addresses.includes(address)) continue;
                const title = link.querySelector('.row-title-text');
                found[address] = (link.getAttribute('data-hanbra-title') || (title || link).textContent || '').trim().slice(0, 300);
            }
            return found;
            """
        activeWebView.callAsyncJavaScript(titles, arguments: ["addresses": addresses], in: nil, in: Self.world) { [weak self, weak activeWebView] result in
            MainActor.assumeIsolated {
                guard let self,
                      let activeWebView,
                      self.webView === activeWebView,
                      self.account == owner,
                      self.bulkKey == activeBulkKey else { return }
                let found = (try? result.get()) as? [String: String] ?? [:]
                self.openArticles(urls.map { url in
                    LoungeLink(title: LoungeLinkPolicy.cleanTitle(found[url.absoluteString] ?? "", fallback: url.host ?? "기사", limit: 300),
                               url: url.absoluteString)
                })
            }
        }
    }
}

private final class LoungeReaderHeightHandler: NSObject, WKScriptMessageHandler {
    weak var host: LoungeReaderHost?

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "loungeReaderHeight", let body = message.body as? [String: NSNumber],
              let value = body["height"]?.doubleValue, let slot = body["slot"]?.doubleValue else { return }
        let hasMessageWebView = message.webView != nil
        let controllerID = ObjectIdentifier(userContentController)
        Task { @MainActor [weak host, weak sourceWebView = message.webView] in
            host?.updateDocumentHeight(value, slot: slot, from: sourceWebView, hasSourceWebView: hasMessageWebView, controllerID: controllerID)
        }
    }
}

extension LoungeReaderHost: WKUIDelegate {
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        guard webView === self.webView, isReaderFrame(frame), !bulkKey.isEmpty, defaultText == bulkKey else {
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
        guard webView === self.webView else { return nil }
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
        guard webView === self.webView else { return decisionHandler(.cancel) }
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

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error, webView: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error, webView: webView)
    }

    private func failed(_ error: Error, webView: WKWebView) {
        guard webView === self.webView else { return }
        let failure = error as NSError
        // 위에서 막은 이동(취소·WebKit 102)은 오류가 아니다.
        guard failure.code != NSURLErrorCancelled, !(failure.domain == "WebKitErrorDomain" && failure.code == 102),
              account != nil else { return }
        errorMessage = "모아보기를 불러오지 못했습니다. 네트워크와 하나 로그인을 확인해 주세요."
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView, account != nil else { return }
        load()
    }
}

/// 원본 모아보기 화면. 테마 버튼은 따로 두지 않고 지금 한브라 테마를 바로 따른다.
struct LoungeReaderPane<PaneSwitch: View>: View {
    @ObservedObject var host: LoungeReaderHost
    @ObservedObject var appearance: AppearanceStore
    var account: String
    /// 브리핑 아래 비워 둔 자리에 얹는 모아보기·원탁회의 전환.
    @ViewBuilder var paneSwitch: () -> PaneSwitch
    @Environment(\.bkPalette) private var palette

    /// 원탁회의에서는 브리핑과 전환까지만 차지하고 나머지 목록은 잘라 둔다.
    private var height: CGFloat {
        guard host.showsRoundtable else { return host.documentHeight }
        guard let top = host.switchOffset else { return min(host.documentHeight, 240) }
        return top + LoungePaneSwitch.height
    }

    var body: some View {
        ZStack {
            Color.clear
            if let webView = host.webView {
                LoginWebViewRepresentable(webView: webView)
                    .id(ObjectIdentifier(webView))
                    .id(host.mountGeneration)
            }
            if let message = host.errorMessage {
                VStack(spacing: 10) {
                    Text(message).multilineTextAlignment(.center)
                    Button("다시 시도") { host.retry() }.buttonStyle(.loungeProminent)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.cardColor, in: LoungeCorner.shape)
            }
        }
        .background(palette.bgColor)
        .frame(height: height)
        .overlay(alignment: .top) {
            if let top = host.switchOffset {
                paneSwitch().padding(.top, top)
            }
        }
        .onAppear {
            host.apply(theme: appearance.palette.id, backgroundColor: NSColor(palette.bgColor))
            host.show(account: account)
        }
        .onChange(of: account) { _, next in host.show(account: next) }
        .onChange(of: appearance.palette.id) { _, id in
            host.apply(theme: id, backgroundColor: NSColor(palette.bgColor))
        }
        .onChange(of: palette.bgColor) { _, next in
            host.apply(theme: appearance.palette.id, backgroundColor: NSColor(next))
        }
    }
}
