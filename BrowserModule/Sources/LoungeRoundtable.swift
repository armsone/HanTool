import AppKit
import Combine
import CryptoKit
import SwiftUI
import WebKit

/// 라운지 왼쪽 지면의 넥서스. 놀이터 웹의 넥서스 화면(`/roundtable.js`·`/roundtable.css`)을 그대로 쓰고,
/// 화면 뼈대도 서버의 `/roundtable` 문서에서 `#roundtableContainer` 하나만 꺼내 온다(놀이터의 다른 화면·스크립트는 싣지 않는다).
/// 로그인은 모아보기와 같은 저장소의 세션이며, 글·투표·자리 확인·개정 번호는 웹 스크립트가 `/api/roundtable` 로 처리한다.
/// 앱은 쿠키·토큰·대화 내용을 읽거나 저장하지 않는다.
@MainActor
final class LoungeRoundtableHost: NSObject, ObservableObject {
    private static let messageName = "loungeRoundtable"

    @Published private(set) var errorMessage: String?
    @Published private(set) var isLoading = false
    @Published private(set) var webView: WKWebView?

    var openLink: (LoungeLink) -> Void = { _ in }
    /// 서버가 로그인 만료·계정 전환을 알린 때.
    var onSessionChanged: () -> Void = {}

    private let origin: LoungeOrigin
    private var dataStore: WKWebsiteDataStore
    private var account: String?
    private var theme = "light"
    private var awaitingDocument = false
    private var isReady = false
    /// 사용자가 '최신 글'을 명시적으로 요청했을 때에만 맨 아래로 간다. 재진입은 저장된 읽던 위치를 되살린다.
    private var wantsLatest = false
    private var activation: AnyCancellable?
    /// 브라우저 화면이 다른 도구 뒤에 가려지지 않았는지, 바깥 스크롤에서 넥서스가 밀려나지 않았는지.
    private var surfaceActive = true
    private var inViewport = true
    private var presence: AnyCancellable?

    init(origin: LoungeOrigin, dataStore: WKWebsiteDataStore) {
        self.origin = origin
        self.dataStore = dataStore
        super.init()
        // 다른 앱에 다녀오면 그 사이 웹 배포가 바뀌었는지 확인한다(재진입 여부는 화면 가시성이 정한다).
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.checkForUpdate() } }
        presence = Publishers.MergeMany([
            NSApplication.didBecomeActiveNotification,
            NSApplication.didHideNotification, NSApplication.didUnhideNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ].map { NotificationCenter.default.publisher(for: $0) })
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.syncActivity() } }
    }

    func setSurfaceActive(_ active: Bool) {
        surfaceActive = active
        syncActivity()
    }

    func setInViewport(_ visible: Bool) {
        inViewport = visible
        syncActivity()
    }

    /// 넥서스가 화면에 보이는지 웹에 알린다. 다른 앱을 눌러 비활성이 되거나 입력 초점이 옮겨져도 보이면 보는 중이다.
    /// 감춤·최소화·완전히 가려짐·다른 화면이나 탭으로 이동은 부재다. 읽음 처리는 웹이 맡는다.
    private func syncActivity() {
        guard isReady, let webView else { return }
        var viewed = false
        if surfaceActive, inViewport, !NSApp.isHidden, let window = webView.window {
            viewed = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }
        webView.evaluateJavaScript(Self.activityScript(viewed), completionHandler: nil)
    }

    /// 넥서스 스크립트가 등록된 문서에만, 값이 바뀔 때에만 알린다.
    private static func activityScript(_ viewed: Bool) -> String {
        """
        (() => {
          const root = document.documentElement;
          const next = '\(viewed ? "1" : "0")';
          if (!window.HanstreeRoundtable || root.dataset.htRoundtableActive === next) return;
          root.dataset.htRoundtableActive = next;
          window.dispatchEvent(new Event('ht-roundtable-activity'));
        })();
        """
    }

    private var documentURL: URL? {
        URL(string: "\(origin.scheme)://\(origin.host)\(origin.port.isEmpty ? "" : ":" + origin.port)/roundtable")
    }

    // MARK: - 수명

    /// 로그인이 확인된 계정의 넥서스를 보인다. 계정이 그대로면 쓰던 글과 읽던 위치를 유지한다.
    func show(account key: String) {
        guard key != account || webView == nil else { return }
        if key != account { disposeWebView() }
        account = key
        load()
    }

    func showLatestOnNextAppearance() {
        wantsLatest = true
        syncPresence()
    }

    func retry() {
        guard account != nil else { return }
        load()
    }

    func retryIfFailed() {
        if errorMessage != nil { retry() } else { syncPresence() }
    }

    /// 로그아웃·계정 전환: 이전 계정의 화면과 초안을 버린다.
    func reset() {
        account = nil
        errorMessage = nil
        isLoading = false
        wantsLatest = false
        disposeWebView()
    }

    func rebindStore(_ store: WKWebsiteDataStore) {
        guard dataStore !== store else { return }
        dataStore = store
        disposeWebView()
        if account != nil { load() }
    }

    /// 웹 `styles.css` 가 아는 이름(light·night·ultron)만 넘긴다. 모르는 이름은 기본 크림색으로 떨어진다.
    func apply(theme id: String) {
        guard ["light", "night", "ultron"].contains(id), id != theme else { return }
        theme = id
        guard let webView else { return }
        installScripts(on: webView)
        webView.evaluateJavaScript(Self.themeScript(id), completionHandler: nil)
    }

    private func ensureWebView() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(LoungeRoundtableMessageRelay(host: self), contentWorld: .page,
                                                name: Self.messageName)
        let created = LoungeRoundtableWebView(frame: .zero, configuration: configuration)
        // 지면 폭이 바뀌면 같은 화면이 다른 자리로 옮겨 붙는다. 옮기는 순간의 '창 없음'을 이탈로 알리지 않도록 자리 잡은 뒤에 읽는다.
        created.onPresenceChange = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self?.syncPresence() }
        }
        created.navigationDelegate = self
        created.uiDelegate = self
        webView = created
        return created
    }

    private func disposeWebView() {
        isReady = false
        awaitingDocument = false
        guard let current = webView else { return }
        (current as? LoungeRoundtableWebView)?.onPresenceChange = {}
        current.navigationDelegate = nil
        current.uiDelegate = nil
        let controller = current.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.messageName, contentWorld: .page)
        controller.removeAllUserScripts()
        current.stopLoading()
        webView = nil
    }

    private func load() {
        guard let base = documentURL else { return fail() }
        errorMessage = nil
        isLoading = true
        isReady = false
        let view = ensureWebView()
        installScripts(on: view)
        awaitingDocument = true
        view.loadHTMLString(Self.document, baseURL: base)
    }

    private func fail() {
        isLoading = false
        isReady = false
        errorMessage = "넥서스를 불러오지 못했습니다. 네트워크와 놀이터 로그인을 확인해 주세요."
    }

    /// 창에 올라와 있을 때만 새 글을 읽는다. 지면을 바꾸거나 라운지를 닫으면 읽기를 멈추고 화면은 남긴다.
    private func syncPresence() {
        guard isReady, let webView else { return }
        syncActivity()
        guard webView.window != nil else {
            webView.evaluateJavaScript("window.HanstreeRoundtable.close();", completionHandler: nil)
            return
        }
        // '최신 글' 단추와 같은 동작. 재진입은 저장해 둔 읽던 위치를 되살린다.
        let latest = wantsLatest
        wantsLatest = false
        let latestAction = latest ? " if (window.__HanToolRoundtableScrollLatest) window.__HanToolRoundtableScrollLatest();" : ""
        webView.evaluateJavaScript("window.HanstreeRoundtable.open();" + latestAction, completionHandler: nil)
        checkForUpdate()
    }

    /// 화면은 앱이 켜져 있는 동안 남으므로, 다시 들어올 때 웹 배포가 바뀌었는지 확인한다.
    private func checkForUpdate() {
        guard isReady, let webView, webView.window != nil else { return }
        webView.evaluateJavaScript("void window.__HanToolRoundtableCheck?.();", completionHandler: nil)
    }

    fileprivate func receive(_ message: WKScriptMessage) {
        guard message.webView === webView, account != nil, isTrusted(frame: message.frameInfo),
              let state = message.body as? String else { return }
        switch state {
        case "ready":
            isReady = true
            isLoading = false
            errorMessage = nil
            // 문서를 여는 중에 바뀐 테마가 빠지지 않게 한 번 더 맞춘다.
            webView?.evaluateJavaScript(Self.themeScript(theme), completionHandler: nil)
            syncPresence()
        case "failed":
            fail()
        case "update":
            if isReady { load() }
        case "session":
            onSessionChanged()
        default:
            break
        }
    }

    // MARK: - 문서

    // 대기 아이콘·점 3개·새 글 줄별 노출·아이콘 위치·발언량 등 대화 모양과 표시는 놀이터 웹 공통 원본
    // `/roundtable.js`·`/roundtable.css` 한 곳에서만 고친다. 여기에는 호스트 크기와 모서리만 둔다.
    private static let document = """
        <!doctype html>
        <html lang="ko">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' https: data:; connect-src 'self'; base-uri 'none'; form-action 'none'">
        <title>넥서스</title>
        <link rel="stylesheet" href="/styles.css">
        <link rel="stylesheet" href="/roundtable.css">
        <style>
        html, body { height: 100%; margin: 0; padding: 0; overflow: hidden; }
        body { display: flex; flex-direction: column; }
        #roundtableContainer.rt { flex: 1 1 0; min-height: 0; border-radius: \(Int(LoungeCorner.radius))px; }
        </style>
        </head>
        <body></body>
        </html>
        """

    private static let startScript = """
        (() => {
          const post = (state) => window.webkit.messageHandlers.loungeRoundtable.postMessage(state);
          document.addEventListener('error', (event) => { if (event.target.tagName === 'LINK' && !event.target.dataset.htSwap) post('failed'); }, true);
          const original = window.fetch.bind(window);
          window.fetch = async (input, init) => {
            const response = await original(input, init);
            if (input === '/api/roundtable') {
              if (response.status === 401) post('session');
              else if (response.status === 409) {
                response.clone().json().then((value) => { if (value && value.code === 'account_mismatch') post('session'); }, () => {});
              }
            }
            return response;
          };
        })();
        """

    /// 이전에 읽은 글 id 만 웹에 넘긴다. 예전 기록이 맨 아래였으면 anchorId 는 화면 맨 위 글이라,
    /// 넘기면 이미 본 글이 다시 새 글이 되므로 넘기지 않는다(웹의 읽음 기준을 따른다).
    private static func mountScript(_ key: String) -> String {
        """
        (() => {
          const post = (state) => window.webkit.messageHandlers.loungeRoundtable.postMessage(state);
          const previousReadId = () => {
            try {
              const saved = JSON.parse(window.localStorage.getItem('hantool:roundtable:read:\(key)'));
              if (typeof saved?.readId === 'string') return saved.readId;
              return saved?.atBottom === false && typeof saved.anchorId === 'string' ? saved.anchorId : '';
            } catch { return ''; }
          };
          (async () => {
            const page = await fetch('/roundtable', { credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal: AbortSignal.timeout(20000) });
            if (!page.ok) return post('failed');
            const source = new DOMParser().parseFromString(await page.text(), 'text/html').getElementById('roundtableContainer');
            if (!source) return post('failed');
            const previous = '\(key)' ? previousReadId() : '';
            if (previous) source.querySelector('#rtList')?.setAttribute('data-previous-read-id', previous);
            document.body.appendChild(document.importNode(source, true));
            const script = document.createElement('script');
            script.src = '/roundtable.js';
            script.onload = () => post(window.HanstreeRoundtable ? 'ready' : 'failed');
            script.onerror = () => post('failed');
            document.body.appendChild(script);
          })().catch(() => post('failed'));
        })();
        """
    }

    /// 계정 원문 대신 쓰는 비식별 키. 같은 계정은 같은 저장소 키를, 다른 계정은 다른 키를 얻는다.
    private static func readKey(for account: String) -> String {
        let digest = SHA256.hash(data: Data(account.utf8))
        return digest.prefix(16).map { String(format: "%02x", Int($0)) }.joined()
    }

    /// 재진입 때 화면 뼈대·스크립트·스타일을 다시 받아 불러온 것과 비교한다(최소 20초 간격).
    /// 스타일만 바뀌면 그 자리에서 갈아 끼우고, 코드가 바뀌면 쓰던 것이 없을 때에만 다시 연다.
    /// 읽음 기준은 웹이 저장한 것을 그대로 쓰며, 다시 열 때는 맨 위에 보이던 글의 id 와 위치만 잠깐 남긴다.
    private static func updateScript(_ key: String) -> String {
        ##"""
        (() => {
          const post = (state) => window.webkit.messageHandlers.loungeRoundtable.postMessage(state);
          const ANCHOR = 'hantool:roundtable:anchor:__KEY__';
          const GAP = 20000;
          const nativeTop = Object.getOwnPropertyDescriptor(Element.prototype, 'scrollTop');
          const get = (id) => document.getElementById(id);
          const rows = (list) => [...list.children].filter((node) => node.dataset.id);

          let writing = 0;
          const request = window.fetch;
          window.fetch = (input, init) => {
            if (input !== '/api/roundtable' || init?.method !== 'POST') return request(input, init);
            writing++;
            return request(input, init).finally(() => writing--);
          };

          let limitDirty = false;
          const inLimit = (event) => !!event.target.closest?.('#rtLimitForm');
          document.addEventListener('input', (event) => { if (inLimit(event)) limitDirty = true; }, true);
          document.addEventListener('submit', (event) => { if (inLimit(event)) limitDirty = false; }, true);
          const typed = (id) => !!String(get(id)?.value || '').trim();
          const shown = (id) => { const node = get(id); return !!node && !node.hidden; };
          const busy = () => writing > 0 || limitDirty || ['rtText', 'rtOptions', 'rtSearch'].some(typed)
            || shown('rtReplyBar') || shown('rtOwnForm');

          const read = async (path) => {
            const response = await request(path, { credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal: AbortSignal.timeout(20000) });
            if (!response.ok) throw new Error('unavailable');
            return response.text();
          };
          const snapshot = async () => {
            const [page, script, ...styles] = await Promise.all(['/roundtable', '/roundtable.js', '/roundtable.css', '/styles.css'].map(read));
            const markup = new DOMParser().parseFromString(page, 'text/html').getElementById('roundtableContainer')?.outerHTML;
            if (!markup) throw new Error('unavailable');
            return { code: markup + '\n' + script, styles: styles.join('\n') };
          };

          // 코드가 그대로면 모양만 바꿔 끼운다(화면·초안·스크롤은 그대로).
          const restyle = () => {
            for (const link of [...document.querySelectorAll('link[rel="stylesheet"]')]) {
              const next = link.cloneNode();
              next.dataset.htSwap = '1';
              next.href = link.getAttribute('href').split('?')[0] + '?at=' + Date.now();
              next.onload = () => link.remove();
              next.onerror = () => next.remove();
              link.after(next);
            }
          };
          // 다시 열어야 할 때는 맨 위에 보이던 글의 id 와 상대 위치만 남긴다.
          const keepPlace = () => {
            const list = get('rtList');
            if (!list || !list.clientHeight || list.scrollTop < 24) return;
            const top = list.getBoundingClientRect().top;
            const first = rows(list).find((node) => node.getBoundingClientRect().bottom > top);
            if (!first) return;
            try { localStorage.setItem(ANCHOR, JSON.stringify({ id: first.dataset.id, offset: first.getBoundingClientRect().top - top, at: Date.now() })); } catch {}
          };
          const restorePlace = () => {
            let saved = null;
            try { saved = JSON.parse(localStorage.getItem(ANCHOR)); localStorage.removeItem(ANCHOR); } catch {}
            if (!saved || !(Date.now() - saved.at < 60000)) return;
            let tries = 0;
            let touched = false;
            for (const type of ['wheel', 'pointerdown', 'keydown']) window.addEventListener(type, () => { touched = true; }, { capture: true, once: true, passive: true });
            const step = () => {
              if (touched) return;
              const list = get('rtList');
              const node = list && list.clientHeight && rows(list).find((row) => row.dataset.id === saved.id);
              if (node) nativeTop.set.call(list, nativeTop.get.call(list) + node.getBoundingClientRect().top - list.getBoundingClientRect().top - saved.offset);
              else if (++tries < 150) window.setTimeout(step, 100);
            };
            step();
          };

          let loaded = null;
          let checkedAt = Date.now();
          let checking = false;
          snapshot().then((value) => { loaded = value; }, () => {});
          window.__HanToolRoundtableCheck = async () => {
            if (checking || Date.now() - checkedAt < GAP) return;
            checking = true;
            checkedAt = Date.now();
            try {
              const next = await snapshot();
              if (!loaded) loaded = next;
              else if (next.code !== loaded.code) {
                // 쓰던 글이 있으면 그대로 두고 다음에 다시 확인한다.
                if (!busy()) { keepPlace(); post('update'); }
              } else if (next.styles !== loaded.styles) { restyle(); loaded = next; }
            } catch {} finally { checking = false; }
          };
          restorePlace();
        })();
        """##
            .replacingOccurrences(of: "__KEY__", with: key)
    }

    /// `/roundtable.js`가 그린 목록 위에서 읽던 위치를 계정별로 되살리는 스크립트.
    /// `#rtList[data-order="newest"]` 인 웹은 위치·읽음·경계를 스스로 관리하므로 전부 물러난다.
    /// 저장하는 것은 글 id와 상대 위치뿐이며, 본문·쿠키·토큰은 읽거나 저장하지 않는다.
    /// 목록의 직계 자식 `[data-id]`만 글로 세고, 경계 표시는 별도 행이 아니라 글 요소의 CSS 의사요소로 그린다.
    private static func resumeScript(_ key: String) -> String {
        """
        (() => {
          'use strict';
          const KEY = '\(key)';
          if (!KEY) return;
          const STORE_PREFIX = 'hantool:roundtable:read:';
          const STORE_KEY = STORE_PREFIX + KEY;
          const LIST_ID = 'rtList';
          const SEARCH_ID = 'rtSearch';
          const MARKER_CLASS = 'ht-roundtable-new-marker';
          const STYLE_ID = 'ht-roundtable-new-marker-style';
          const SAVE_DELAY = 180;
          const HOLD_DELAY = 140;
          const RESTORE_GAP = 90;
          const RESTORE_STEPS = 26;
          const READ_LINE = 12;
          const EDGE = 8;
          // 방문을 연 뒤 이만큼 지나 맨 아래에서 지켜보던 중 들어온 글에는 경계를 만들지 않는다.
          const WATCHING_AFTER = 8000;

          if (window.__HanToolRoundtableResume) return;
          window.__HanToolRoundtableResume = true;

          let list = null;
          let stored = null;
          let lastSignature = '';
          let lastNodes = [];
          let initialized = false;
          let restoring = false;
          let ignoreScrollUntil = 0;
          let lastUserScrollAt = 0;
          let emptyRestoreTries = 0;
          let lastScrollHeight = 0;
          let saveTimer = 0;
          let holdTimer = 0;
          let restoreTimer = 0;
          let latestTimer = 0;
          let forceLatest = false;
          let filterActive = false;
          let filterTimer = 0;
          let searchInput = null;
          let observer = null;
          let bodyObserver = null;
          let bootTries = 0;
          let retired = false;
          // 이번 방문을 열 때까지 읽은 글과 그 다음의 첫 새 글. 스크롤로는 바뀌지 않는다.
          let visitSeed = null;
          let boundaryId = null;
          let visitStartedAt = 0;
          let away = false;

          function webManaged(node) {
            return !!node && node.getAttribute('data-order') === 'newest';
          }

          function retire() {
            if (retired) return;
            retired = true;
            // 웹은 이 표시가 남아 있으면 구버전으로 보고 목록의 scrollTop 을 막는다. 웹이 실행되기 전에 내린다.
            window.__HanToolRoundtableResume = false;
            if (observer) observer.disconnect();
            if (bodyObserver) bodyObserver.disconnect();
            [saveTimer, holdTimer, restoreTimer, latestTimer, filterTimer].forEach(function (id) { window.clearTimeout(id); });
            restoring = false;
            const style = document.getElementById(STYLE_ID);
            if (style) style.remove();
            articles().forEach(function (node) { node.classList.remove(MARKER_CLASS); });
          }

          function isNarrowed() {
            return filterActive || !!document.querySelector('#rtFindToggle.narrowed, #rtMoreToggle.narrowed');
          }

          function startVisit() {
            boundaryId = null;
            visitStartedAt = Date.now();
            visitSeed = !stored ? null : (stored.readId || (stored.atBottom ? null : stored.anchorId));
          }

          // 읽은 끝은 앞으로만 간다. 거르는 중에는 목록이 일부라 바꾸지 않는다.
          function furthestRead(nodes, scrollerNode) {
            const kept = stored && typeof stored.readId === 'string' ? stored.readId : null;
            if (isNarrowed() || !scrollerNode) return kept;
            const bottom = scrollerNode.getBoundingClientRect().bottom + EDGE;
            let seen = -1;
            for (let i = 0; i < nodes.length && nodes[i].getBoundingClientRect().bottom <= bottom; i++) seen = i;
            if (seen < 0) return kept;
            const before = nodes.findIndex(function (node) { return node.getAttribute('data-id') === kept; });
            return before > seen ? kept : nodes[seen].getAttribute('data-id');
          }

          function articles() {
            if (!list || !list.isConnected) return [];
            const nodes = list.children ? Array.prototype.slice.call(list.children) : [];
            return nodes.filter(function (node) {
              return node && node.hasAttribute && node.hasAttribute('data-id');
            });
          }

          function articleById(id) {
            if (!id) return null;
            const nodes = articles();
            for (let i = 0; i < nodes.length; i++) {
              if (nodes[i].getAttribute('data-id') === id) return nodes[i];
            }
            return null;
          }

          function scrollParentOf(el) {
            let node = el;
            while (node && node !== document.body && node !== document.documentElement) {
              const style = window.getComputedStyle ? window.getComputedStyle(node) : null;
              const overflow = style ? style.overflowY : '';
              if ((overflow === 'auto' || overflow === 'scroll' || overflow === 'overlay') &&
                  node.scrollHeight > node.clientHeight + 1) {
                return node;
              }
              node = node.parentElement;
            }
            return document.scrollingElement || document.documentElement;
          }

          function currentScroller() {
            if (!list || !list.isConnected) return document.scrollingElement || document.documentElement;
            return scrollParentOf(list);
          }

          function isAtBottom(scrollerNode) {
            if (!scrollerNode) return true;
            const max = Math.max(0, scrollerNode.scrollHeight - scrollerNode.clientHeight);
            return max - (scrollerNode.scrollTop || 0) <= EDGE;
          }

          function anchorAtReadLine(scrollerNode) {
            const nodes = articles();
            if (!nodes.length) return null;
            if (!scrollerNode) return nodes[0];
            const line = scrollerNode.getBoundingClientRect().top + READ_LINE;
            let chosen = nodes[0];
            for (let i = 0; i < nodes.length; i++) {
              const rect = nodes[i].getBoundingClientRect();
              if (rect.bottom <= line + 1) {
                chosen = nodes[i];
              } else if (rect.top <= line) {
                chosen = nodes[i];
                break;
              } else {
                break;
              }
            }
            return chosen;
          }

          function ensureStyle() {
            if (document.getElementById(STYLE_ID)) return;
            const style = document.createElement('style');
            style.id = STYLE_ID;
            style.type = 'text/css';
            style.textContent = '.' + MARKER_CLASS + '::before {' +
              'content: "여기부터 새 글";' +
              'display: block;' +
              'margin: 10px 0;' +
              'padding: 6px 12px;' +
              'border-radius: 999px;' +
              'background: var(--olive-soft);' +
              'color: var(--olive-deep);' +
              'font-size: 12px;' +
              'line-height: 1.3;' +
              'text-align: center;' +
              'white-space: nowrap;' +
              'pointer-events: none;' +
              '}';
            const host = document.head || document.documentElement;
            if (host) host.appendChild(style);
          }

          function readStored() {
            try {
              const raw = window.localStorage.getItem(STORE_KEY);
              if (!raw) return null;
              const value = JSON.parse(raw);
              if (!value || typeof value !== 'object' || typeof value.anchorId !== 'string') return null;
              if (typeof value.viewportOffset !== 'number' || !isFinite(value.viewportOffset)) return null;
              return value;
            } catch (error) {
              return null;
            }
          }

          function writeStored(value) {
            stored = value || null;
            try {
              if (!stored || !stored.anchorId) window.localStorage.removeItem(STORE_KEY);
              else window.localStorage.setItem(STORE_KEY, JSON.stringify(stored));
            } catch (error) {}
          }

          function refreshMarker() {
            if (retired || !list || !list.isConnected || isNarrowed()) return;
            const nodes = articles();
            if (!boundaryId && visitSeed) {
              const read = nodes.findIndex(function (node) { return node.getAttribute('data-id') === visitSeed; });
              if (read >= 0 && nodes[read + 1]) boundaryId = nodes[read + 1].getAttribute('data-id');
            }
            const boundary = articleById(boundaryId);
            nodes.forEach(function (node) {
              if (node.classList.contains(MARKER_CLASS) === (node === boundary)) return;
              ignoreScrollUntil = Math.max(ignoreScrollUntil, Date.now() + 120);
              node.classList.toggle(MARKER_CLASS, node === boundary);
            });
          }

          // 지면을 떠나며 화면이 숨거나 크기를 잡기 전에는 모든 글의 위치가 0이라 '맨 아래'로 잘못 읽힌다.
          function isLaidOut() {
            return !!list && list.clientHeight > 0 && window.innerWidth >= 200 && window.innerHeight >= 200;
          }

          function saveState() {
            if (retired || !isLaidOut()) return;
            const nodes = articles();
            if (!nodes.length) return;
            const scrollerNode = currentScroller();
            const anchor = anchorAtReadLine(scrollerNode);
            if (!anchor) return;
            const index = nodes.indexOf(anchor);
            const next = nodes[index + 1] || null;
            const prev = nodes[index - 1] || null;
            const rect = anchor.getBoundingClientRect();
            const viewRect = scrollerNode ? scrollerNode.getBoundingClientRect() : null;
            const viewportOffset = viewRect ? Math.round(rect.top - viewRect.top) : 0;
            writeStored({
              v: 1,
              anchorId: anchor.getAttribute('data-id'),
              beforeId: prev ? prev.getAttribute('data-id') : null,
              afterId: next ? next.getAttribute('data-id') : null,
              viewportOffset: viewportOffset,
              atBottom: scrollerNode ? isAtBottom(scrollerNode) : true,
              readId: furthestRead(nodes, scrollerNode),
              savedAt: Date.now()
            });
            if (scrollerNode) lastScrollHeight = scrollerNode.scrollHeight;
            refreshMarker();
          }

          function holdPosition() {
            if (retired || !list || !stored || stored.atBottom || filterActive || restoring) return;
            if (Date.now() - lastUserScrollAt < 350) return;
            let anchor = articleById(stored.anchorId);
            let offset = stored.viewportOffset;
            if (!anchor && stored.afterId) {
              anchor = articleById(stored.afterId);
              offset = 0;
            }
            if (!anchor) return;
            const scrollerNode = scrollParentOf(anchor) || currentScroller();
            const rect = anchor.getBoundingClientRect();
            const viewRect = scrollerNode.getBoundingClientRect();
            const delta = (rect.top - viewRect.top) - offset;
            if (Math.abs(delta) > 4) scrollerNode.scrollTop += delta;
          }

          function followLatest() {
            scrollToBottom();
            saveState();
          }

          function scrollToBottom() {
            if (retired) return;
            const scrollerNode = currentScroller();
            if (!scrollerNode) return;
            scrollerNode.scrollTop = scrollerNode.scrollHeight;
          }

          function reassertPosition() {
            if (!list || !list.isConnected || restoring || filterActive) return;
            if (!stored || stored.atBottom) return;
            holdPosition();
          }

          function onScroll() {
            if (!list || !list.isConnected) return;
            if (restoring || Date.now() < ignoreScrollUntil) return;
            if (filterActive || !isLaidOut()) return;
            lastUserScrollAt = Date.now();
            if (saveTimer) window.clearTimeout(saveTimer);
            saveTimer = window.setTimeout(function () {
              saveTimer = 0;
              if (!restoring && !filterActive) saveState();
            }, SAVE_DELAY);
          }

          function bindEvents() {
            if (window.__HanToolRoundtableResumeBound) return;
            window.__HanToolRoundtableResumeBound = true;
            document.addEventListener('scroll', onScroll, true);
            document.addEventListener('visibilitychange', function () {
              if (document.visibilityState === 'hidden' && !restoring && !filterActive) saveState();
            });
            window.addEventListener('pagehide', function () {
              if (!restoring && !filterActive) saveState();
            });
          }

          function bindSearch() {
            const input = document.getElementById(SEARCH_ID);
            if (!input || input.__htResumeSearchBound) return;
            input.__htResumeSearchBound = true;
            searchInput = input;
            input.addEventListener('input', function () {
              filterActive = true;
              if (filterTimer) window.clearTimeout(filterTimer);
              filterTimer = window.setTimeout(function () {
                if (searchInput && !String(searchInput.value || '').trim()) {
                  filterActive = false;
                  filterTimer = 0;
                  refreshMarker();
                }
              }, 500);
            });
            input.addEventListener('keyup', function (event) {
              if (event.key === 'Escape') {
                filterActive = false;
                searchInput.value = '';
                refreshMarker();
              }
            });
          }

          function observe() {
            if (!list || !list.isConnected || observer) return;
            observer = new MutationObserver(function () {
              if (webManaged(list)) return retire();
              const nodes = articles();
              const signature = nodes.map(function (node) {
                return node.getAttribute('data-id');
              }).join('|');
              const nodesChanged = nodes.length !== lastNodes.length ||
                nodes.some(function (node, index) { return node !== lastNodes[index]; });
              const changed = signature !== lastSignature;
              lastSignature = signature;
              lastNodes = nodes.slice();
              if (!changed && !nodesChanged) return;
              if (filterActive) return;
              if (restoring) return;
              if (!stored) {
                if (isAtBottom(currentScroller())) {
                  if (holdTimer) window.clearTimeout(holdTimer);
                  holdTimer = window.setTimeout(followLatest, 120);
                }
                return;
              }
              if (stored.atBottom) {
                const scrollerNode = currentScroller();
                const recentUserScroll = Date.now() - lastUserScrollAt < 500;
                if (!recentUserScroll &&
                    (isAtBottom(scrollerNode) || scrollerNode.scrollHeight > lastScrollHeight + 1)) {
                  if (holdTimer) window.clearTimeout(holdTimer);
                  holdTimer = window.setTimeout(followLatest, 120);
                }
                if (changed && !boundaryId && nodes.length && !isNarrowed() && Date.now() - visitStartedAt > WATCHING_AFTER) {
                  visitSeed = nodes[nodes.length - 1].getAttribute('data-id');
                }
                refreshMarker();
                return;
              }
              refreshMarker();
              if (!changed) return;
              if (holdTimer) window.clearTimeout(holdTimer);
              holdTimer = window.setTimeout(holdPosition, HOLD_DELAY);
            });
            observer.observe(list, { childList: true, subtree: true, characterData: true,
                                     attributes: true, attributeFilter: ['data-order'] });
          }

          function ensureList() {
            if (retired) return false;
            if (list && list.isConnected) return true;
            const found = document.getElementById(LIST_ID);
            if (webManaged(found)) {
              retire();
              return false;
            }
            if (found) {
              if (list && list !== found && observer) {
                observer.disconnect();
                observer = null;
              }
              list = found;
              lastSignature = '';
              lastNodes = [];
              bindSearch();
              observe();
              if (stored && !restoring) scheduleRestore();
              return true;
            }
            list = null;
            return false;
          }

          function watchList() {
            if (retired || bodyObserver || !document.body) return;
            bodyObserver = new MutationObserver(function () {
              if (!list || !list.isConnected) {
                if (ensureList() && stored) {
                  bindEvents();
                  bindSearch();
                  if (!restoring) scheduleRestore();
                }
              }
            });
            bodyObserver.observe(document.body, { childList: true, subtree: true });
          }

          function wrapOpen() {
            const api = window.HanstreeRoundtable;
            if (!api || api.__htResumeOpenWrapped) return;
            api.__htResumeOpenWrapped = true;
            const original = api.open;
            if (typeof original !== 'function') {
              scheduleRestore();
              return;
            }
            api.open = function () {
              if (away) {
                away = false;
                startVisit();
              }
              const result = original.apply(this, arguments);
              if (!retired) {
                refreshMarker();
                if (!forceLatest) scheduleRestore();
              }
              return result;
            };
            const close = api.close;
            if (typeof close === 'function') {
              api.close = function () {
                away = true;
                return close.apply(this, arguments);
              };
            }
          }

          function waitForApi() {
            if (window.HanstreeRoundtable) {
              wrapOpen();
              return;
            }
            window.setTimeout(waitForApi, 50);
          }

          window.__HanToolRoundtableScrollLatest = function () {
            const current = document.getElementById(LIST_ID);
            if (webManaged(current)) {
              const api = window.HanstreeRoundtable;
              if (api && typeof api.latest === 'function') api.latest();
              else current.scrollTop = 0;
              return;
            }
            forceLatest = true;
            if (latestTimer) window.clearTimeout(latestTimer);
            latestTimer = window.setTimeout(function () {
              latestTimer = 0;
              forceLatest = false;
              const nodes = articles();
              if (nodes.length) {
                const last = nodes[nodes.length - 1];
                const prev = nodes.length > 1 ? nodes[nodes.length - 2] : null;
                writeStored({
                  v: 1,
                  anchorId: last.getAttribute('data-id'),
                  beforeId: prev ? prev.getAttribute('data-id') : null,
                  afterId: null,
                  viewportOffset: 0,
                  atBottom: true,
                  readId: last.getAttribute('data-id'),
                  savedAt: Date.now()
                });
              }
              scrollToBottom();
              refreshMarker();
              restoring = false;
              ignoreScrollUntil = Date.now() + 400;
            }, 80);
          };

          function scheduleRestore() {
            if (!list || !list.isConnected) return;
            if (restoreTimer) window.clearTimeout(restoreTimer);
            restoreTimer = window.setTimeout(function () {
              restoreTimer = 0;
              runRestore();
            }, 24);
          }

          function runRestore() {
            if (retired || !list || !list.isConnected) return;
            if (restoring || forceLatest) return;
            if (lastUserScrollAt && Date.now() - lastUserScrollAt < 350) return;
            const initial = articles();
            if (!initial.length) {
              if (emptyRestoreTries < 60) {
                emptyRestoreTries++;
                scheduleRestore();
              }
              return;
            }
            emptyRestoreTries = 0;
            restoring = true;
            let attempts = 0;
            let stable = 0;
            const step = function () {
              if (retired || !list || !list.isConnected) {
                restoring = false;
                return;
              }
              const nodes = articles();
              if (!nodes.length) {
                attempts++;
                if (attempts < RESTORE_STEPS) window.setTimeout(step, RESTORE_GAP);
                else restoring = false;
                return;
              }
              const scrollerNode = currentScroller();
              if (!scrollerNode) {
                restoring = false;
                return;
              }
              let settled = false;
              if (stored && stored.atBottom) {
                const max = Math.max(0, scrollerNode.scrollHeight - scrollerNode.clientHeight);
                const delta = max - (scrollerNode.scrollTop || 0);
                if (Math.abs(delta) <= 2) settled = true;
                else scrollerNode.scrollTop = max;
              } else if (stored) {
                let anchor = articleById(stored.anchorId);
                let offset = stored.viewportOffset;
                if (!anchor && stored.afterId) {
                  anchor = articleById(stored.afterId);
                  offset = 0;
                }
                if (!anchor) {
                  scrollToBottom();
                  settled = false;
                } else {
                  const rect = anchor.getBoundingClientRect();
                  const viewRect = scrollerNode.getBoundingClientRect();
                  const delta = (rect.top - viewRect.top) - offset;
                  if (Math.abs(delta) <= 2) settled = true;
                  else scrollerNode.scrollTop += delta;
                }
              } else {
                const max = Math.max(0, scrollerNode.scrollHeight - scrollerNode.clientHeight);
                const delta = max - (scrollerNode.scrollTop || 0);
                if (Math.abs(delta) <= 2) settled = true;
                else scrollerNode.scrollTop = max;
              }
              if (settled) stable++;
              else stable = 0;
              attempts++;
              if (stable >= 4 || attempts >= RESTORE_STEPS) {
                restoring = false;
                ignoreScrollUntil = Date.now() + 500;
                const scrollerNode = currentScroller();
                if (scrollerNode) lastScrollHeight = scrollerNode.scrollHeight;
                if (!stored || stored.atBottom) saveState();
                refreshMarker();
                window.setTimeout(reassertPosition, 1200);
              } else {
                window.setTimeout(step, RESTORE_GAP);
              }
            };
            step();
          }

          function init() {
            if (!ensureList()) return;
            if (initialized) return;
            initialized = true;
            ensureStyle();
            stored = readStored();
            startVisit();
            const nodes = articles();
            lastSignature = nodes.map(function (node) { return node.getAttribute('data-id'); }).join('|');
            lastNodes = nodes.slice();
            bindEvents();
            bindSearch();
            observe();
            wrapOpen();
            waitForApi();
            if (stored) scheduleRestore();
          }

          function boot() {
            init();
            if (!initialized && bootTries < 50) {
              bootTries++;
              window.setTimeout(boot, 120);
            }
          }

          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', boot);
          } else {
            boot();
          }
          watchList();
        })();
        """
    }

    private static func themeScript(_ id: String) -> String {
        "document.documentElement.dataset.theme = '\(id)';"
            + "document.documentElement.style.colorScheme = '\(id == "light" ? "light" : "dark")';"
    }

    private func installScripts(on webView: WKWebView) {
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        let readKey = account.map(Self.readKey(for:)) ?? ""
        controller.addUserScript(WKUserScript(source: Self.themeScript(theme) + Self.startScript,
                                              injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: Self.mountScript(readKey),
                                              injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: Self.updateScript(readKey),
                                              injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
        controller.addUserScript(WKUserScript(source: Self.resumeScript(readKey),
                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .page))
    }

    // MARK: - 신뢰 확인

    private func isTrusted(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == origin.scheme && url.host?.lowercased() == origin.host
            && (url.port.map(String.init) ?? "") == origin.port && url.user == nil && url.password == nil
    }

    private func isTrusted(frame: WKFrameInfo) -> Bool {
        let security = frame.securityOrigin
        return frame.isMainFrame && security.protocol.lowercased() == origin.scheme
            && security.host.lowercased() == origin.host && security.port == (Int(origin.port) ?? 0)
            && isTrusted(webView?.url)
    }

    /// 대화의 링크는 사람이 누른 공인 HTTPS 주소만 일반 탭으로 연다.
    private func open(_ action: WKNavigationAction) {
        guard action.navigationType == .linkActivated, isTrusted(frame: action.sourceFrame),
              let raw = action.request.url?.absoluteString,
              let url = LoungeLinkPolicy.publicArticleURL(raw), url.host?.lowercased() != origin.host else { return }
        openLink(LoungeLink(title: LoungeLinkPolicy.cleanTitle("", fallback: url.host ?? "링크", limit: 300),
                            url: url.absoluteString))
    }
}

extension LoungeRoundtableHost: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard webView === self.webView, account != nil, let url = navigationAction.request.url else {
            return decisionHandler(.cancel)
        }
        // 새 창 요청은 createWebViewWith 가 판단한다.
        guard let target = navigationAction.targetFrame else { return decisionHandler(.allow) }
        guard target.isMainFrame else { return decisionHandler(.cancel) }
        // 앱이 담은 빈 문서만 한 번 통과시킨다. 다른 이동은 하지 않는다.
        if awaitingDocument, url == documentURL {
            awaitingDocument = false
            return decisionHandler(.allow)
        }
        decisionHandler(.cancel)
        open(navigationAction)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if webView === self.webView { open(navigationAction) }
        return nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error, webView: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error, webView: webView)
    }

    private func failed(_ error: Error, webView: WKWebView) {
        let failure = error as NSError
        guard webView === self.webView, account != nil, failure.code != NSURLErrorCancelled,
              !(failure.domain == "WebKitErrorDomain" && failure.code == 102) else { return }
        fail()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView, account != nil else { return }
        load()
    }
}

private final class LoungeRoundtableMessageRelay: NSObject, WKScriptMessageHandler {
    weak var host: LoungeRoundtableHost?

    init(host: LoungeRoundtableHost) {
        self.host = host
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { host?.receive(message) }
    }
}

/// 대화 목록은 이 화면 안에서 스크롤하므로 모아보기와 달리 휠을 바깥으로 넘기지 않는다.
private final class LoungeRoundtableWebView: WKWebView {
    var onPresenceChange: () -> Void = {}

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onPresenceChange()
    }
}

struct LoungeRoundtablePane: View {
    @ObservedObject var host: LoungeRoundtableHost
    @ObservedObject var appearance: AppearanceStore
    var account: String
    /// nil 이면 남는 높이를 채운다.
    var height: CGFloat?
    @Environment(\.bkPalette) private var palette
    @Environment(\.loungeSurfaceActive) private var surfaceActive

    var body: some View {
        ZStack {
            palette.surfaceColor
            if let webView = host.webView {
                LoginWebViewRepresentable(webView: webView)
                    .id(ObjectIdentifier(webView))
            }
            if let message = host.errorMessage {
                VStack(spacing: 10) {
                    Text(message).multilineTextAlignment(.center)
                    Button("다시 시도") { host.retry() }.buttonStyle(.loungeProminent)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.cardColor)
            } else if host.isLoading {
                ProgressView("넥서스를 여는 중…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.cardColor)
            }
        }
        .frame(height: height)
        .frame(maxHeight: height == nil ? .infinity : nil)
        .clipShape(LoungeCorner.shape)
        .onAppear {
            applyTheme()
            host.setSurfaceActive(surfaceActive)
            host.show(account: account)
        }
        .onChange(of: surfaceActive) { _, next in host.setSurfaceActive(next) }
        // 한 줄 배치에서 바깥 스크롤로 넥서스가 절반 넘게 밀려나면 보고 있지 않은 것으로 본다.
        .onGeometryChange(for: Bool.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView) else { return true }
            let shown = viewport.intersection(CGRect(origin: .zero, size: proxy.size))
            return !shown.isNull && shown.height >= min(proxy.size.height, viewport.height) / 2
        } action: { host.setInViewport($0) }
        .onChange(of: account) { _, next in host.show(account: next) }
        .onChange(of: appearance.palette.id) { _, _ in applyTheme() }
    }

    private func applyTheme() {
        host.apply(theme: appearance.palette.id)
    }
}

extension EnvironmentValues {
    /// 라운지를 담은 브라우저 화면이 지금 앞에 있는지(다른 도구 뒤에 남아 있으면 false).
    @Entry var loungeSurfaceActive = true
}

/// 왼쪽 지면의 모아보기 / 넥서스 전환.
struct LoungePaneSwitch: View {
    static let height: CGFloat = 36
    var showsRoundtable: Bool
    var select: (Bool) -> Void
    @Environment(\.bkPalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            segment("모아보기", roundtable: false) { Image(systemName: "newspaper") }
            segment("넥서스", roundtable: true) {
                NexusPyramidIcon()
                    .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                    .frame(width: 16, height: 14)
                    .accessibilityHidden(true)
            }
        }
        .padding(3)
        .frame(height: Self.height)
        .background(LoungeCorner.shape.fill(palette.surfaceColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("모아보기·넥서스 전환")
    }

    private func segment(_ title: String, roundtable: Bool, @ViewBuilder icon: () -> some View) -> some View {
        let mark = icon()
        let selected = showsRoundtable == roundtable
        return Button { select(roundtable) } label: {
            Label { Text(title) } icon: { mark }
                .font(LoungeType.serif(13).weight(selected ? .bold : .regular))
                .foregroundColor(selected ? palette.textColor : palette.mutedColor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LoungeCorner.shape.fill(selected ? palette.accentSoftColor : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("왼쪽 지면에 \(title) 보기")
        .pointerStyle(.link)
    }
}

/// 넥서스 표식: 비스듬히 내려다본 사각뿔 선 그림. 위 꼭짓점, 마름모꼴 밑면, 앞의 두 면을 가르는 모서리.
private struct NexusPyramidIcon: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }
        let apex = point(0.5, 0.03), left = point(0.03, 0.70), front = point(0.58, 0.97)
        let right = point(0.97, 0.65), back = point(0.46, 0.48)
        var path = Path()
        path.addLines([apex, left, front, right])
        path.closeSubpath()
        path.move(to: apex)
        path.addLine(to: front)
        // 뒤쪽 밑면 모서리는 점선처럼 끊어 그려 앞면과 구분한다.
        for (start, end) in [(left, back), (back, right)] {
            for (from, to) in [(0.18, 0.40), (0.62, 0.84)] as [(CGFloat, CGFloat)] {
                path.move(to: CGPoint(x: start.x + (end.x - start.x) * from, y: start.y + (end.y - start.y) * from))
                path.addLine(to: CGPoint(x: start.x + (end.x - start.x) * to, y: start.y + (end.y - start.y) * to))
            }
        }
        return path
    }
}

/// 지면을 바꿀 때 라운지 바깥 스크롤을 다룬다. 모아보기로 돌아오면 읽던 위치를 되찾는다.
/// 한 줄 배치에서는 목록을 읽다가(전환이 위에 고정된 때) 넥서스를 열면 전환 단추를 화면 맨 위에 맞춘다.
/// 두 지면의 넥서스는 왼쪽이 바깥 스크롤 밖이라 맞출 것이 없고, 오른쪽은 보던 위치 그대로다.
@MainActor
final class LoungePaneScrollKeeper {
    /// 전환 단추 자리.
    fileprivate weak var anchor: NSView?
    /// 바깥 스크롤 내용의 맨 위. 두 보기에서 늘 스크롤 안에 있다.
    fileprivate weak var content: NSView?
    private var readerOffset: CGFloat?
    private var generation = 0

    func willShowRoundtable(align: Bool) {
        generation += 1
        readerOffset = content?.enclosingScrollView?.contentView.bounds.origin.y
        guard align else { return }
        let current = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.generation == current, let anchor = self.anchor,
                  let document = anchor.enclosingScrollView?.documentView else { return }
            let frame = anchor.convert(anchor.bounds, to: document)
            self.settle(document.isFlipped ? frame.minY : document.bounds.height - frame.maxY,
                        generation: current, attempts: 10)
        }
    }

    func willShowReader() {
        generation += 1
        guard let offset = readerOffset else { return }
        let current = generation
        DispatchQueue.main.async { [weak self] in self?.settle(offset, generation: current, attempts: 10) }
    }

    /// 지면 높이가 배치에 반영되기 전에는 끝까지 못 가므로 잠깐 다시 시도한다.
    private func settle(_ y: CGFloat, generation: Int, attempts: Int) {
        guard generation == self.generation, let scrollView = content?.enclosingScrollView,
              let document = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let limit = max(0, document.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: min(max(0, y), limit)))
        scrollView.reflectScrolledClipView(clip)
        guard y > limit + 1, attempts > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.settle(y, generation: generation, attempts: attempts - 1)
        }
    }
}

struct LoungePaneScrollAnchor: NSViewRepresentable {
    let keeper: LoungePaneScrollKeeper
    var isContentTop = false

    final class Anchor: NSView {
        weak var keeper: LoungePaneScrollKeeper?
        var isContentTop = false
        func register() {
            guard window != nil else { return }
            if isContentTop { keeper?.content = self } else { keeper?.anchor = self }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            register()
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        view.keeper = keeper
        view.isContentTop = isContentTop
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) {
        view.keeper = keeper
        view.isContentTop = isContentTop
        view.register()
    }
}
