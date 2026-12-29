import Foundation
import HTTThemeCore
import SwiftUI
import AppKit
import WebKit

/// Honest login status of an AI service (observed directly, never cached across app restarts).
public enum AILoginStatus: Equatable {
    case checking
    case loggedIn
    case connected
    case notLoggedIn
    case unknown

    public var label: String {
        switch self {
        case .checking: return "확인 중"
        case .loggedIn: return "로그인됨"
        case .connected: return "연결됨"
        case .notLoggedIn: return "로그인 안 됨"
        case .unknown: return "확인 안 됨"
        }
    }
}

/// Manages honest login status detection using the exact WKWebsiteDataStore configured for the AI service.
/// Follows AIBI probe rules:
/// - Real 800x680 viewport mounted in view hierarchy behind opaque surface (never 0x0 / unattached)
/// - Exact-origin scripts only, no scripts on auth / OAuth pages
/// - Positive account markers for ChatGPT/Claude/Gemini from AIBI registry
/// - Explicit logout / account sign-in evidence only; never infer authenticated from cookies, URL, composer, page load
/// - Bounded 12-20s timeout resolving to unknown
/// - No auto-probing disabled services on startup
/// - No durable cached login state across launches
@MainActor
public final class AILoginStatusStore: ObservableObject {
    public static let shared = AILoginStatusStore()

    @Published public private(set) var statuses: [String: AILoginStatus] = [:]

    private var activeProbes: [String: AILoginProbeSession] = [:]
    private var openLoginWindows: [String: NSWindow] = [:]

    private init() {}

    public func status(for serviceID: String) -> AILoginStatus {
        statuses[serviceID] ?? .unknown
    }

    public func setStatus(_ status: AILoginStatus, for serviceID: String) {
        statuses[serviceID] = status
    }

    /// Explicitly check login status for a service row.
    public func checkStatus(for service: AIService, store: WKWebsiteDataStore) {
        // Cancel any existing probe for this service
        activeProbes[service.id]?.cancel()
        activeProbes.removeValue(forKey: service.id)

        if service.isHana {
            let playground = HanstreePlaygroundStore.shared
            statuses[service.id] = playground.isConnected ? .connected : .notLoggedIn
            return
        }

        statuses[service.id] = .checking

        let session = AILoginProbeSession(service: service, store: store) { [weak self] result in
            guard let self = self else { return }
            self.activeProbes.removeValue(forKey: service.id)
            self.statuses[service.id] = result
        }
        activeProbes[service.id] = session
        session.start()
    }

    /// Opens dedicated login window for the service using the EXACT specified store and supplied OAuth child windows.
    /// The Hana playground is never opened from here: its sign-in starts only from app settings through
    /// `HanstreePlaygroundStore.beginLogin(host:)`.
    public func openLoginWindow(for service: AIService, store: WKWebsiteDataStore, onAuthSuccess: (() -> Void)? = nil) {
        guard !service.isHana else { return }
        presentLoginWindow(for: service, store: store, homeURL: nil, onAuthSuccess: onAuthSuccess)
    }

    /// Shared window implementation. `homeURL` overrides the service address; the playground passes the address it
    /// validated itself. Only code in this file (the playground store) can reach it for the Hana service.
    fileprivate func presentLoginWindow(for service: AIService, store: WKWebsiteDataStore, homeURL: URL?, onAuthSuccess: (() -> Void)? = nil) {
        if let existing = openLoginWindows[service.id] {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.applicationNameForUserAgent = SystemSafariVersion.applicationName

        PageAudioController.shared.prepareConfiguration(config)
        ScrollGestureWeb.prepare(config)
        // 공식 놀이터 로그인 창에서만 ‘자동 로그인’을 기본 선택한다(다른 서비스 로그인에는 넣지 않는다).
        if service.isHana {
            config.userContentController.addUserScript(WKUserScript(
                source: PlaygroundAutoLoginDefault.script,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: HanstreePlaygroundStore.probeWorld
            ))
        }
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 680), configuration: config)
        let coordinator = AILoginWindowCoordinator(service: service, store: store, webView: webView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(service.name) 로그인"
        window.contentView = webView
        window.isReleasedWhenClosed = false
        window.center()

        coordinator.window = window
        coordinator.onSuccess = { [weak self, weak window] in
            self?.statuses[service.id] = .loggedIn
            onAuthSuccess?()
            window?.close()
        }

        openLoginWindows[service.id] = window
        var closeObserver: NSObjectProtocol?
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            if let observer = closeObserver {
                NotificationCenter.default.removeObserver(observer)
                closeObserver = nil
            }
            self?.openLoginWindows.removeValue(forKey: service.id)
            let wasSuccess = coordinator.hasSucceeded
            coordinator.teardown()
            // Only probe on manual/unsuccessful close if attached surface is available and did not already succeed
            if !wasSuccess, AILoginProbeHiddenSurface.shared.availableHost() != nil {
                self?.checkStatus(for: service, store: store)
            }
        }

        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator

        guard let url = homeURL ?? URL(string: service.homeURL) else { return }
        webView.load(URLRequest(url: url))
        window.makeKeyAndOrderFront(nil)
        PageAudioController.shared.register(webView: webView, kind: .aiLoginWindow(window: window, serviceName: service.name))
    }

    /// Notify that visible browsing/panel observed navigation on this service origin
    public func notifyServiceNavigation(service: AIService, currentURL: URL?) {
        guard let url = currentURL, let host = url.host?.lowercased() else { return }
        guard let serviceHost = URL(string: service.homeURL)?.host?.lowercased(),
              host == serviceHost || host.hasSuffix("." + serviceHost) else { return }
        // Leave to explicit or finished nav check
    }
}

// MARK: - Attached Probe Surface (Real 800x680 Viewport behind Opaque View)

private final class AIProbeHiddenWebView: WKWebView {
    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class AILoginProbeHiddenSurface {
    static let shared = AILoginProbeHiddenSurface()
    static let probeViewport = NSSize(width: 800, height: 680)

    private final class WeakHost {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    private var hosts: [WeakHost] = []

    func register(_ view: NSView) {
        hosts.removeAll { $0.view == nil || $0.view === view }
        hosts.append(WeakHost(view))
    }

    func availableHost() -> NSView? {
        hosts.reversed().compactMap(\.view).first { v in
            guard let w = v.window else { return false }
            return w.isVisible && !w.isMiniaturized
        }
    }
}

public struct AILoginProbeSurfaceView: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: NSRect(origin: .zero, size: AILoginProbeHiddenSurface.probeViewport))
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.setAccessibilityElement(false)

        let cover = NSView(frame: container.bounds)
        cover.wantsLayer = true
        cover.layer?.backgroundColor = NSColor.htt(HTTThemeSnapshot.app.paper).cgColor
        cover.autoresizingMask = [.width, .height]
        container.addSubview(cover)

        AILoginProbeHiddenSurface.shared.register(container)
        return container
    }

    public func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Bounded Probe Session

final class AILoginProbeSession: NSObject, WKNavigationDelegate {
    private let service: AIService
    private let store: WKWebsiteDataStore
    private let completion: (AILoginStatus) -> Void
    private var webView: WKWebView?
    private var timeoutTask: Task<Void, Never>?
    private var checkTimer: Timer?
    private var isCancelled = false
    private var generation: Int = 0
    private let startTime = Date()

    init(service: AIService, store: WKWebsiteDataStore, completion: @escaping (AILoginStatus) -> Void) {
        self.service = service
        self.store = store
        self.completion = completion
        super.init()
    }

    func start() {
        guard let hostView = AILoginProbeHiddenSurface.shared.availableHost() else {
            // Cannot probe without real attached surface in view hierarchy
            completion(.unknown)
            return
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.applicationNameForUserAgent = SystemSafariVersion.applicationName

        PageAudioController.shared.prepareConfiguration(config)
        let wv = AIProbeHiddenWebView(frame: NSRect(origin: .zero, size: AILoginProbeHiddenSurface.probeViewport), configuration: config)
        wv.setAccessibilityHidden(true)
        wv.navigationDelegate = self
        self.webView = wv
        PageAudioController.shared.register(webView: wv, kind: .aiProbe(serviceName: service.name))

        // Mount behind opaque cover
        hostView.addSubview(wv, positioned: .below, relativeTo: hostView.subviews.first)

        guard let url = URL(string: service.homeURL) else {
            finish(.unknown)
            return
        }

        wv.load(URLRequest(url: url))

        // Bounded 15s timeout
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self = self, !self.isCancelled else { return }
            self.finish(.unknown)
        }
    }

    func cancel() {
        isCancelled = true
        cleanup()
    }

    private func finish(_ status: AILoginStatus) {
        guard !isCancelled else { return }
        isCancelled = true
        cleanup()
        completion(status)
    }

    private func cleanup() {
        generation += 1
        timeoutTask?.cancel()
        timeoutTask = nil
        checkTimer?.invalidate()
        checkTimer = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        generation += 1
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        scheduleDomChecks()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.unknown)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.unknown)
    }

    private func scheduleDomChecks() {
        checkTimer?.invalidate()
        var attempts = 0
        let currentGen = self.generation
        checkTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self = self, !self.isCancelled, self.generation == currentGen else {
                timer.invalidate()
                return
            }
            attempts += 1
            Task { @MainActor in
                guard !self.isCancelled, self.generation == currentGen else { return }
                if let status = await self.evaluateDOM() {
                    guard !self.isCancelled, self.generation == currentGen else { return }
                    timer.invalidate()
                    self.finish(status)
                } else if attempts >= 6 {
                    guard !self.isCancelled, self.generation == currentGen else { return }
                    timer.invalidate()
                    self.finish(.unknown)
                }
            }
        }
    }

    private func evaluateDOM() async -> AILoginStatus? {
        guard let wv = webView, let currentURL = wv.url else { return nil }
        guard !isCancelled else { return nil }
        let currentGen = self.generation
        let expectedHref = currentURL.absoluteString
        let sid = service.id.lowercased()

        // 1. Curated providers ChatGPT / Claude / Gemini
        if sid == "chatgpt" || sid == "claude" || sid == "gemini" {
            guard let config = AIBIResourceLoader.providerConfig(for: sid),
                  (config["status"] as? String) == "active",
                  let providerID = config["id"] as? String, providerID.lowercased() == sid,
                  let allowedOrigins = config["allowedScriptOrigins"] as? [String] else {
                return nil
            }
            // Claude /login must not block whole origin, but scripts must not run on auth origins
            if let authOrigins = config["allowedAuthOrigins"] as? [String] {
                for auth in authOrigins {
                    if AIOriginValidator.matchesAuthOrigin(candidate: currentURL, authEntry: auth) {
                        return .notLoggedIn
                    }
                }
            }
            if AIOriginValidator.isCommonAuthPath(currentURL.path) {
                return .notLoggedIn
            }
            guard allowedOrigins.contains(where: { AIOriginValidator.matchesAllowedScriptOrigin(candidate: currentURL, allowedEntry: $0) }) else {
                return nil
            }

            let selectors = config["selectors"] as? [String: [String]] ?? [:]
            var authenticatedSelectors = selectors["authenticatedIndicator"] ?? []
            if sid == "gemini", !authenticatedSelectors.contains(where: { $0.contains("SignOutOptions") }) {
                authenticatedSelectors.append("a[href*='SignOutOptions']")
            }
            let arguments: [String: Any] = [
                "expectedHref": expectedHref,
                "serviceID": sid,
                "authenticated": authenticatedSelectors,
                "login": selectors["loginIndicator"] ?? [],
                "challenge": selectors["challengeIndicator"] ?? []
            ]

            let script = """
            if (window.location.href !== expectedHref) return null;
            const visible = (el) => {
              if (!el) return false;
              const style = window.getComputedStyle(el);
              if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return false;
              const rect = el.getBoundingClientRect();
              return rect.width > 0 && rect.height > 0;
            };
            const any = (list) => {
              for (const selector of (list || [])) {
                try { for (const el of document.querySelectorAll(selector)) { if (visible(el)) return true; } } catch (_) {}
              }
              return false;
            };
            if (any(challenge)) return 'challenge';
            if (any(authenticated)) return 'authenticated';
            if (any(login)) return 'login';
            for (const el of document.querySelectorAll('a, button')) {
              if (!visible(el)) continue;
              const text = String(el.innerText || el.getAttribute('aria-label') || '').trim().toLowerCase();
              if (['log in', 'login', 'sign in', '로그인', '로그인하기'].includes(text)) return 'login';
            }
            if (serviceID === 'gemini' && !window.__httLoginMenuExpanded) {
              const candidates = [];
              for (const b of document.querySelectorAll('button')) {
                if (!visible(b)) continue;
                const label = (b.getAttribute('aria-label') || '').trim();
                if (label === '기본 메뉴' || label === 'Main menu') {
                  const exp = b.getAttribute('aria-expanded');
                  if (exp !== 'true') candidates.push(b);
                }
              }
              if (candidates.length === 1) {
                window.__httLoginMenuExpanded = true;
                candidates[0].click();
              }
            }
            return 'pending';
            """

            return await withCheckedContinuation { continuation in
                wv.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self, weak wv] result in
                    guard let self = self, !self.isCancelled, self.generation == currentGen,
                          let targetWV = self.webView, targetWV === wv,
                          targetWV.url?.absoluteString == expectedHref else {
                        continuation.resume(returning: nil)
                        return
                    }
                    switch result {
                    case .success(let val):
                        let str = val as? String
                        if str == "authenticated" { continuation.resume(returning: .loggedIn) }
                        else if str == "login" { continuation.resume(returning: .notLoggedIn) }
                        else { continuation.resume(returning: nil) }
                    case .failure:
                        continuation.resume(returning: nil)
                    }
                }
            }
        } else if service.isHana {
            // Hana Alfred on NAS: check login / session
            return nil
        } else if sid == "grok" {
            if AIOriginValidator.isCommonAuthPath(currentURL.path) {
                return .notLoggedIn
            }
            guard GrokAuthVerifier.isExactOrigin(currentURL) else {
                return nil
            }
            let arguments: [String: Any] = ["expectedHref": expectedHref]
            return await withCheckedContinuation { continuation in
                wv.callAsyncJavaScript(GrokAuthVerifier.script, arguments: arguments, in: nil, in: .defaultClient) { [weak self, weak wv] result in
                    guard let self = self, !self.isCancelled, self.generation == currentGen,
                          let targetWV = self.webView, targetWV === wv,
                          targetWV.url?.absoluteString == expectedHref else {
                        continuation.resume(returning: nil)
                        return
                    }
                    switch result {
                    case .success(let val):
                        let str = val as? String
                        if str == "authenticated" { continuation.resume(returning: .loggedIn) }
                        else if str == "login" { continuation.resume(returning: .notLoggedIn) }
                        else { continuation.resume(returning: nil) }
                    case .failure:
                        continuation.resume(returning: nil)
                    }
                }
            }
        } else {
            // Curated other & custom services: conservative visible account evidence
            if AIOriginValidator.isCommonAuthPath(currentURL.path) {
                return .notLoggedIn
            }
            guard AIOriginValidator.matchesAllowedScriptOrigin(candidate: currentURL, allowedEntry: service.homeURL) else {
                return nil
            }

            let arguments: [String: Any] = [
                "expectedHref": expectedHref,
                "isGrok": (sid == "grok"),
                "isPerplexity": (sid == "perplexity")
            ]
            let script = """
            if (window.location.href !== expectedHref) return null;
            const visible = (el) => {
              if (!el) return false;
              const style = window.getComputedStyle(el);
              if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return false;
              const rect = el.getBoundingClientRect();
              return rect.width > 0 && rect.height > 0;
            };
            for (const el of document.querySelectorAll("iframe[src*='challenges.cloudflare.com'], #challenge-running, #challenge-stage")) {
              if (visible(el)) return 'unknown';
            }
            let hasLoginOrChallenge = false;
            const isLogoutMatch = (t) => {
              if (['logout', 'log out', 'sign out', '로그아웃'].includes(t)) return true;
              return /^(logout|log out|sign out|로그아웃)(\\s|[\\u2190-\\u21ff\\u2300-\\u23ff\\u2460-\\u25ff\\u2b00-\\u2bff]|$)/i.test(t);
            };
            for (const el of document.querySelectorAll('a, button, [role="menuitem"]')) {
              if (!visible(el)) continue;
              const rawAria = el.getAttribute('aria-label');
              const raw = (rawAria && rawAria.trim().length > 0) ? rawAria : (el.innerText || el.textContent || '');
              const firstLine = String(raw).trim().split('\\n')[0].trim();
              const text = firstLine.toLowerCase();
              if (isLogoutMatch(text)) return 'authenticated';
              if (['login', 'log in', 'sign in', '로그인'].includes(text)) {
                hasLoginOrChallenge = true;
              }
            }
            if (hasLoginOrChallenge) return 'login';
            if (isGrok && !window.__httLoginMenuExpanded) {
              const candidates = [];
              for (const b of document.querySelectorAll('button, [role="button"]')) {
                if (!visible(b)) continue;
                const label = (b.getAttribute('aria-label') || '').trim();
                if (label.startsWith('계정 메뉴') || label.startsWith('Account menu')) {
                  candidates.push(b);
                }
              }
              if (candidates.length === 1) {
                window.__httLoginMenuExpanded = true;
                candidates[0].click();
              }
            } else if (isPerplexity && !window.__httLoginMenuExpanded) {
              const candidates = [];
              for (const b of document.querySelectorAll('button, [role="button"]')) {
                if (!visible(b)) continue;
                const aria = (b.getAttribute('aria-label') || '').trim();
                let matches = (aria === '프로필 아바타' || aria === 'Profile avatar');
                if (!matches) {
                  for (const img of b.querySelectorAll('img')) {
                    const alt = (img.getAttribute('alt') || '').trim();
                    if (alt === '프로필 아바타' || alt === 'Profile avatar') {
                      matches = true;
                      break;
                    }
                  }
                }
                if (matches) {
                  candidates.push(b);
                }
              }
              if (candidates.length === 1) {
                window.__httLoginMenuExpanded = true;
                candidates[0].dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, cancelable: true, pointerType: 'mouse', button: 0, isPrimary: true }));
                candidates[0].dispatchEvent(new PointerEvent('pointerup', { bubbles: true, cancelable: true, pointerType: 'mouse', button: 0, isPrimary: true }));
              }
            }
            return 'unknown';
            """
            return await withCheckedContinuation { continuation in
                wv.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self, weak wv] result in
                    guard let self = self, !self.isCancelled, self.generation == currentGen,
                          let targetWV = self.webView, targetWV === wv,
                          targetWV.url?.absoluteString == expectedHref else {
                        continuation.resume(returning: nil)
                        return
                    }
                    switch result {
                    case .success(let val):
                        let str = val as? String
                        if str == "authenticated" { continuation.resume(returning: .loggedIn) }
                        else if str == "login" { continuation.resume(returning: .notLoggedIn) }
                        else { continuation.resume(returning: nil) }
                    case .failure:
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
}

// MARK: - Shared Origin-Bound Grok Verifier

private enum GrokAuthVerifier {
    static func isExactOrigin(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "grok.com" else {
            return false
        }
        return (url.port ?? 443) == 443
    }

    static let script = """
    if (window.location.href !== expectedHref) return null;
    const visible = (el) => {
      if (!el) return false;
      const style = window.getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return false;
      const rect = el.getBoundingClientRect();
      return rect.width > 0 && rect.height > 0;
    };
    for (const el of document.querySelectorAll("iframe[src*='challenges.cloudflare.com'], #challenge-running, #challenge-stage")) {
      if (visible(el)) return 'unknown';
    }
    const isLogoutMatch = (t) => {
      if (['logout', 'log out', 'sign out', '로그아웃'].includes(t)) return true;
      return /^(logout|log out|sign out|로그아웃)(\\s|[\\u2190-\\u21ff\\u2300-\\u23ff\\u2460-\\u25ff\\u2b00-\\u2bff]|$)/i.test(t);
    };
    let hasLogin = false;
    for (const el of document.querySelectorAll('a, button, [role="menuitem"]')) {
      if (!visible(el)) continue;
      const rawAria = el.getAttribute('aria-label');
      const raw = (rawAria && rawAria.trim().length > 0) ? rawAria : (el.innerText || el.textContent || '');
      const firstLine = String(raw).trim().split('\\n')[0].trim();
      const text = firstLine.toLowerCase();
      if (isLogoutMatch(text)) return 'authenticated';
      if (['login', 'log in', 'sign in', '로그인', '로그인하기'].includes(text)) {
        hasLogin = true;
      }
    }
    if (hasLogin) return 'login';
    const resolveLabel = (el) => {
      const aria = (el.getAttribute('aria-label') || '').trim();
      if (aria.length > 0) return aria;
      const labelledBy = (el.getAttribute('aria-labelledby') || '').trim();
      if (!labelledBy) return '';
      return labelledBy.split(/\\s+/).map((id) => {
        const ref = document.getElementById(id);
        return ref ? (ref.textContent || '').trim() : '';
      }).filter(Boolean).join(' ').trim();
    };
    const guestPlaceholders = new Set(['', 'guest', '게스트', 'anonymous', '익명', 'sign in', 'log in', 'login', '로그인', 'account', '계정', 'user', '사용자']);
    const markers = ['계정 메뉴', 'account menu'];
    const candidates = [];
    for (const b of document.querySelectorAll('button, [role="button"], [role="combobox"], [aria-haspopup]')) {
      if (!visible(b)) continue;
      const label = resolveLabel(b);
      if (!label) continue;
      const lower = label.toLowerCase();
      let matched = null;
      for (const m of markers) {
        if (lower.startsWith(m) || lower.endsWith(m)) {
          matched = m;
          break;
        }
      }
      if (!matched) continue;
      const namePart = (lower.startsWith(matched) ? label.slice(matched.length) : label.slice(0, label.length - matched.length))
        .replace(/^[\\s,:\\-·]+|[\\s,:\\-·]+$/g, '');
      if (namePart.length > 0 && !guestPlaceholders.has(namePart.toLowerCase())) {
        return 'authenticated';
      }
      candidates.push(b);
    }
    if (!window.__httLoginMenuExpanded && candidates.length === 1) {
      window.__httLoginMenuExpanded = true;
      candidates[0].dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, cancelable: true, pointerType: 'mouse', button: 0, isPrimary: true }));
      candidates[0].dispatchEvent(new PointerEvent('pointerup', { bubbles: true, cancelable: true, pointerType: 'mouse', button: 0, isPrimary: true }));
      candidates[0].click();
    }
    return 'unknown';
    """
}

// MARK: - Playground Auto-Login Default

/// 공식 놀이터 로그인 양식의 ‘이 기기에 로그인 정보 저장’(`#loginForm #rememberLoginInfo`)을
/// 양식이 실제로 표시될 때 한 번만 켠다. 사용자가 직접 해제하면 같은 창에서는 다시 켜지 않는다.
/// 입력값은 읽거나 보관하지 않는다.
private enum PlaygroundAutoLoginDefault {
    static let script = """
    (() => {
      if (window.location.origin !== "\(HanstreePlaygroundStore.canonicalOriginString)") return;
      const optOutKey = "hantool.autoLogin.optOut";
      const selector = '#loginForm #rememberLoginInfo';
      const handled = new WeakSet();
      let optedOut = false;
      try { optedOut = sessionStorage.getItem(optOutKey) === "1"; } catch (_) {}

      // 양식은 처음에 hidden 이므로 화면에 실제로 그려진 뒤에만 처리한다.
      const isShown = (el) => {
        const form = el.closest('#loginForm');
        return !!form && form.getClientRects().length > 0 && window.getComputedStyle(form).visibility !== "hidden";
      };

      document.addEventListener("change", (event) => {
        const el = event.target;
        if (!event.isTrusted || !(el instanceof Element) || !el.matches(selector)) return;
        handled.add(el);
        optedOut = !el.checked;
        try { sessionStorage.setItem(optOutKey, optedOut ? "1" : "0"); } catch (_) {}
      }, true);

      const apply = () => {
        const el = document.querySelector(selector);
        if (!el || handled.has(el) || el.disabled || !isShown(el)) return;
        handled.add(el);
        if (!optedOut && !el.checked) el.click();
      };
      new MutationObserver(apply).observe(document.documentElement, {
        childList: true, subtree: true, attributes: true, attributeFilter: ["hidden", "style", "class", "disabled"]
      });
      apply();
    })();
    """
}

// MARK: - Login Window Coordinator (WebKit Child Popup & Positive Auth Dismissal)

final class AILoginWindowCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    let service: AIService
    let store: WKWebsiteDataStore
    let webView: WKWebView
    weak var window: NSWindow?
    var onSuccess: (() -> Void)?
    private(set) var hasSucceeded = false
    private var isClosed = false
    private var generation: Int = 0
    private var childPopups: [NSWindow] = []
    private var checkTimer: Timer?
    /// 앞선 인증 확인이 끝나기 전에는 새 확인 요청을 보내지 않는다.
    private var isCheckingAuth = false

    init(service: AIService, store: WKWebsiteDataStore, webView: WKWebView) {
        self.service = service
        self.store = store
        self.webView = webView
        super.init()
    }

    func teardown() {
        isClosed = true
        generation += 1
        checkTimer?.invalidate()
        checkTimer = nil
        for w in childPopups { w.close() }
        childPopups.removeAll()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // Only advance navigation generation for main login webView
        if webView === self.webView {
            generation += 1
        }
    }

    /// The playground sign-in window stays on the trusted playground origin: any move elsewhere (including a
    /// redirect or a new window) is refused, so the sign-in can never be carried to another site.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if service.isHana, navigationAction.targetFrame?.isMainFrame != false,
           !HanstreePlaygroundStore.isCanonicalOrigin(navigationAction.request.url) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Child OAuth views only trigger scheduleCheck on MAIN webView, never evaluate DOM in child
        scheduleCheck()
    }

    // 놀이터 창은 취소·실패한 이동 뒤에도 현재 화면의 로그인 확인을 이어 간다(성공 판정은 서버 세션만 사용).
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if service.isHana { scheduleCheck() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if service.isHana { scheduleCheck() }
    }

    private func scheduleCheck() {
        guard !hasSucceeded, !isClosed else { return }
        checkTimer?.invalidate()
        var count = 0
        let currentGen = self.generation
        checkTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] timer in
            guard let self = self, !self.isClosed, !self.hasSucceeded, self.generation == currentGen else {
                timer.invalidate()
                return
            }
            guard !self.isCheckingAuth else { return }
            self.isCheckingAuth = true
            count += 1
            Task { @MainActor in
                defer { self.isCheckingAuth = false }
                guard !self.isClosed, !self.hasSucceeded, self.generation == currentGen else { return }
                let res = await self.checkAuth()
                guard !self.isClosed, !self.hasSucceeded, self.generation == currentGen else { return }
                if res == .loggedIn {
                    timer.invalidate()
                    self.hasSucceeded = true
                    self.onSuccess?()
                } else if count >= 10, !self.service.isHana {
                    // 놀이터는 화면 이동 없이 로그인되고 입력이 오래 걸릴 수 있어, 창이 열려 있는 동안 계속 확인한다.
                    timer.invalidate()
                }
            }
        }
    }

    private func checkAuth() async -> AILoginStatus? {
        guard !isClosed, !hasSucceeded else { return nil }
        guard let url = webView.url else { return nil }
        let currentGen = self.generation
        let expectedHref = url.absoluteString
        let sid = service.id.lowercased()

        if sid == "chatgpt" || sid == "claude" || sid == "gemini" {
            guard let config = AIBIResourceLoader.providerConfig(for: sid),
                  (config["status"] as? String) == "active",
                  let providerID = config["id"] as? String, providerID.lowercased() == sid,
                  let allowedOrigins = config["allowedScriptOrigins"] as? [String] else {
                return nil
            }
            if let authOrigins = config["allowedAuthOrigins"] as? [String] {
                for auth in authOrigins {
                    if AIOriginValidator.matchesAuthOrigin(candidate: url, authEntry: auth) { return .notLoggedIn }
                }
            }
            if AIOriginValidator.isCommonAuthPath(url.path) { return .notLoggedIn }
            guard allowedOrigins.contains(where: { AIOriginValidator.matchesAllowedScriptOrigin(candidate: url, allowedEntry: $0) }) else {
                return nil
            }

            let selectors = config["selectors"] as? [String: [String]] ?? [:]
            var authenticatedSelectors = selectors["authenticatedIndicator"] ?? []
            if sid == "gemini", !authenticatedSelectors.contains(where: { $0.contains("SignOutOptions") }) {
                authenticatedSelectors.append("a[href*='SignOutOptions']")
            }
            let arguments: [String: Any] = [
                "expectedHref": expectedHref,
                "serviceID": sid,
                "authenticated": authenticatedSelectors,
                "login": selectors["loginIndicator"] ?? [],
                "challenge": selectors["challengeIndicator"] ?? []
            ]
            let script = """
            if (window.location.href !== expectedHref) return false;
            const visible = (el) => {
              if (!el) return false;
              const style = window.getComputedStyle(el);
              if (style.display === 'none' || style.visibility === 'hidden' || style.opacity === '0') return false;
              const rect = el.getBoundingClientRect();
              return rect.width > 0 && rect.height > 0;
            };
            const any = (list) => {
              for (const selector of (list || [])) {
                try { for (const el of document.querySelectorAll(selector)) { if (visible(el)) return true; } } catch (_) {}
              }
              return false;
            };
            if (any(authenticated)) return true;
            let hasLoginOrChallenge = any(challenge) || any(login);
            if (!hasLoginOrChallenge) {
              for (const el of document.querySelectorAll('a, button')) {
                if (!visible(el)) continue;
                const text = String(el.innerText || el.getAttribute('aria-label') || '').trim().toLowerCase();
                if (['log in', 'login', 'sign in', '로그인', '로그인하기'].includes(text)) {
                  hasLoginOrChallenge = true;
                  break;
                }
              }
            }
            if (!hasLoginOrChallenge && serviceID === 'gemini' && !window.__httLoginMenuExpanded) {
              const candidates = [];
              for (const b of document.querySelectorAll('button')) {
                if (!visible(b)) continue;
                const label = (b.getAttribute('aria-label') || '').trim();
                if (label === '기본 메뉴' || label === 'Main menu') {
                  const exp = b.getAttribute('aria-expanded');
                  if (exp !== 'true') candidates.push(b);
                }
              }
              if (candidates.length === 1) {
                window.__httLoginMenuExpanded = true;
                candidates[0].click();
              }
            }
            return false;
            """
            return await withCheckedContinuation { continuation in
                self.webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self] res in
                    guard let self = self, !self.isClosed, !self.hasSucceeded, self.generation == currentGen,
                          self.webView.url?.absoluteString == expectedHref else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if case .success(let val) = res, (val as? Bool) == true {
                        continuation.resume(returning: .loggedIn)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        if service.isHana {
            guard HanstreePlaygroundStore.isCanonicalOrigin(url) else { return nil }
            let js = """
            return await (async () => {
              if (location.origin !== "\(HanstreePlaygroundStore.canonicalOriginString)") return false;
              const res = await fetch("/api/session", { credentials: "same-origin", redirect: "error", cache: "no-store", signal: AbortSignal.timeout(10000) });
              if (!res.ok) return false;
              const data = await res.json();
              return Boolean(data && data.authenticated === true && data.supportVerification !== true);
            })();
            """
            return await withCheckedContinuation { continuation in
                self.webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: HanstreePlaygroundStore.probeWorld) { [weak self] res in
                    guard let self = self, !self.isClosed, !self.hasSucceeded, self.generation == currentGen,
                          HanstreePlaygroundStore.isCanonicalOrigin(self.webView.url) else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if case .success(let val) = res, (val as? Bool) == true {
                        continuation.resume(returning: .loggedIn)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        if sid == "grok" {
            if AIOriginValidator.isCommonAuthPath(url.path) {
                return .notLoggedIn
            }
            guard GrokAuthVerifier.isExactOrigin(url) else {
                return nil
            }
            let arguments: [String: Any] = ["expectedHref": expectedHref]
            return await withCheckedContinuation { continuation in
                self.webView.callAsyncJavaScript(GrokAuthVerifier.script, arguments: arguments, in: nil, in: .defaultClient) { [weak self] res in
                    guard let self = self, !self.isClosed, !self.hasSucceeded, self.generation == currentGen,
                          self.webView.url?.absoluteString == expectedHref else {
                        continuation.resume(returning: nil)
                        return
                    }
                    if case .success(let val) = res, (val as? String) == "authenticated" {
                        continuation.resume(returning: .loggedIn)
                    } else {
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        return nil
    }

    // MARK: WKUIDelegate (OAuth Popups)

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard childPopups.count < 4, !service.isHana else { return nil }
        PageAudioController.shared.prepareConfiguration(configuration)
        ScrollGestureWeb.prepare(configuration)
        let child = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 680), configuration: configuration)
        child.navigationDelegate = self
        child.uiDelegate = self

        let popupWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 680),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        popupWindow.title = navigationAction.request.url?.host ?? "로그인 연결"
        popupWindow.contentView = child
        popupWindow.isReleasedWhenClosed = false

        childPopups.append(popupWindow)
        NotificationCenter.default.addObserver(self, selector: #selector(childPopupWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: popupWindow)

        popupWindow.center()
        popupWindow.makeKeyAndOrderFront(nil)
        PageAudioController.shared.register(webView: child, kind: .popup(window: popupWindow, title: popupWindow.title))
        return child
    }

    @objc private func childPopupWillClose(_ notification: Notification) {
        guard let popup = notification.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: popup)
        childPopups.removeAll { $0 === popup }
        scheduleCheck()
    }

    func webViewDidClose(_ webView: WKWebView) {
        childPopups.first { $0.contentView === webView }?.close()
    }
}

// MARK: - Unified Hanstree-AI Playground Connection

/// Single source of truth for Hanstree-AI playground eligibility across Hana, Lounge, Profile Sync, and CCMB.
/// Reuses `WKWebsiteDataStore.default()` and validates `/api/session` only against the exact canonical origin.
@MainActor
public final class HanstreePlaygroundStore: NSObject, ObservableObject, WKHTTPCookieStoreObserver {
    public static let shared = HanstreePlaygroundStore()
    public static let canonicalOriginString = "https://hanstree.synology.me:5443"
    public static let canonicalOrigin = URL(string: canonicalOriginString)!
    static let probeWorld = WKContentWorld.world(name: "HanstreePlaygroundProbe")
    private static let canonicalHost = "hanstree.synology.me"
    private static let canonicalPort = 5443
    /// Only a hint that this Mac signed in before. It is never read as authorization: `isConnected` starts false on
    /// every launch and turns true only after the canonical server confirms the session (`/api/session`).
    private static let persistedConnectedKey = "hanstreePlaygroundConnected"
    private static let periodicVerificationInterval: TimeInterval = 5 * 60
    private static let activationVerificationSpacing: TimeInterval = 60

    /// True only while the canonical server has confirmed the current session in this launch (and not since refuted it).
    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var isChecking: Bool = false
    @Published public private(set) var role: String? = nil
    /// Server-confirmed account identity (`master` or the 16-hex account id); nil when unconfirmed or not reported.
    @Published public private(set) var accountKey: String? = nil
    /// Increases whenever the confirmed session starts, ends or changes account. Cached per-account data must not
    /// outlive the revision it was read under.
    @Published public private(set) var sessionRevision: Int = 0
    @Published public private(set) var activeStore: WKWebsiteDataStore = .default()
    /// When the canonical server last confirmed a signed-in session (nil until it does in this launch).
    public private(set) var lastConfirmedAt: Date?

    private var probeGeneration: UInt64 = 0
    private var cookieDebounceTask: Task<Void, Never>?
    private var activeProbe: PlaygroundSessionProbe?
    private var lastProbeFinishedAt: Date = .distantPast
    private var pendingCookieRecheck = false
    private var observedStoreIDs: Set<ObjectIdentifier> = []
    private var verificationTimer: Timer?
    private var activationObserver: NSObjectProtocol?

    private override init() {
        super.init()
        observeCandidateCookieStores()
        // A stored "connected" flag or a leftover cookie only starts a server check; an existing valid sign-in migrates
        // solely by the canonical server confirming it.
        let hadPriorSignIn = UserDefaults.standard.bool(forKey: Self.persistedConnectedKey)
        Task { @MainActor [weak self] in
            guard let self else { return }
            if hadPriorSignIn {
                await self.refreshEligibility()
            } else if await self.hasAnyCanonicalCookie() {
                await self.refreshEligibility()
            }
        }
        startPeriodicVerification()
    }

    /// An expired or revoked session must not stay "connected" until the next cookie event: re-ask the server on a slow
    /// timer and when the app becomes active again.
    private func startPeriodicVerification() {
        verificationTimer = Timer.scheduledTimer(withTimeInterval: Self.periodicVerificationInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestReverification(minimumSpacing: Self.periodicVerificationInterval / 2) }
        }
        verificationTimer?.tolerance = 30
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestReverification(minimumSpacing: Self.activationVerificationSpacing) }
        }
    }

    /// Asks the server again, but only while connected (or recovering a persisted prior sign-in) and not more often than `minimumSpacing`.
    public func requestReverification(minimumSpacing: TimeInterval = 30) {
        guard isConnected || UserDefaults.standard.bool(forKey: Self.persistedConnectedKey),
              !isChecking,
              Date().timeIntervalSince(lastProbeFinishedAt) >= minimumSpacing else { return }
        Task { @MainActor [weak self] in
            await self?.refreshEligibility()
        }
    }

    /// Asks the canonical server right now and returns the confirmed account identity, or nil when the server did not
    /// confirm a signed-in session. Stored flags, cookies and earlier results are never used as the answer.
    public func confirmCurrentSession() async -> String? {
        let started = Date()
        await refreshEligibility()
        // This call may have been superseded by a newer check; wait for the latest one to finish.
        var waits = 0
        while isChecking && waits < 60 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            waits += 1
        }
        guard isConnected, let confirmed = lastConfirmedAt, confirmed >= started else { return nil }
        return accountKey
    }

    private func candidateStores() -> [WKWebsiteDataStore] {
        var result: [WKWebsiteDataStore] = []
        var seen = Set<ObjectIdentifier>()
        for store in [.default()] + SessionManager.existingCandidateStores {
            let id = ObjectIdentifier(store)
            if seen.insert(id).inserted {
                result.append(store)
            }
        }
        return result
    }

    private func observeCandidateCookieStores() {
        for store in candidateStores() {
            let id = ObjectIdentifier(store)
            if observedStoreIDs.insert(id).inserted {
                store.httpCookieStore.add(self)
            }
        }
    }

    nonisolated public func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in
            self?.handleCookiesChanged()
        }
    }

    private func handleCookiesChanged() {
        if isChecking {
            pendingCookieRecheck = true
            return
        }
        scheduleCookieRecheck()
    }

    private func scheduleCookieRecheck() {
        cookieDebounceTask?.cancel()
        let elapsed = Date().timeIntervalSince(lastProbeFinishedAt)
        let delaySeconds = max(0.25, 2.0 - elapsed)
        cookieDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            if self.isChecking {
                self.pendingCookieRecheck = true
                return
            }
            self.pendingCookieRecheck = false
            if self.isConnected {
                await self.refreshEligibility()
            } else if await self.hasAnyCanonicalCookie() {
                await self.refreshEligibility()
            }
        }
    }

    private func hasAnyCanonicalCookie() async -> Bool {
        for store in candidateStores() {
            if await hasCanonicalCookie(in: store) {
                return true
            }
        }
        return false
    }

    private func hasCanonicalCookie(in store: WKWebsiteDataStore) async -> Bool {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { cookies in
                let found = cookies.contains { cookie in
                    let domain = cookie.domain.lowercased()
                    let normalized = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
                    return normalized == Self.canonicalHost || Self.canonicalHost.hasSuffix("." + normalized)
                }
                continuation.resume(returning: found)
            }
        }
    }

    /// Records a session the canonical server just confirmed.
    private func markConnected(role: String?, accountKey key: String?) {
        let changedIdentity = !isConnected || accountKey != key
        self.role = role
        self.accountKey = key
        self.lastConfirmedAt = Date()
        if changedIdentity { sessionRevision &+= 1 }
        self.isConnected = true
        UserDefaults.standard.set(true, forKey: Self.persistedConnectedKey)
    }

    /// Records that the canonical server no longer confirms a signed-in session.
    private func markDisconnected() {
        let wasConfirmed = isConnected || accountKey != nil
        self.role = nil
        self.accountKey = nil
        self.lastConfirmedAt = nil
        if wasConfirmed { sessionRevision &+= 1 }
        self.isConnected = false
        UserDefaults.standard.set(false, forKey: Self.persistedConnectedKey)
    }

    // MARK: - Sign-in (started only from app settings → 놀이터)

    public enum LoginHostValidation: Equatable {
        case empty
        case valid(URL)
        case invalid(String)

        public var errorMessage: String? {
            if case .invalid(let message) = self { return message }
            return nil
        }
    }

    /// Checks a host name the user typed by hand against the trusted Hana host. Only a bare host name is accepted (no
    /// scheme, port, path or account part). A match yields the app's own fixed address; the typed text itself is never
    /// used to build a request, so a login can only ever go to the trusted origin.
    public static func validateLoginHost(_ input: String) -> LoginHostValidation {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
        guard trimmed.count <= 253, trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return .invalid("호스트 이름만 입력해 주세요.")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = trimmed.lowercased()
        components.port = HanaPanelHost.trustedPort
        components.path = HanaPanelHost.trustedPath
        guard let candidate = components.url,
              HanaPanelHost.isTrustedAlfredURL(candidate),
              HanaPanelHost.isSameOrigin(candidate),
              isCanonicalOrigin(candidate) else {
            return .invalid("신뢰하는 놀이터 호스트가 아닙니다.")
        }
        return .valid(HanaPanelHost.trustedURL)
    }

    /// True when `host` is the trusted playground host (any port). Used to keep other features from treating it as a
    /// separate custom server.
    public static func isPlaygroundHost(_ host: String?) -> Bool {
        host?.lowercased() == canonicalHost
    }

    /// The only way to start the built-in playground sign-in. Called from app settings → 놀이터 only; every other
    /// screen just points there. The login window opens the app's fixed trusted address, never the typed text.
    @discardableResult
    public func beginLogin(host: String, onSuccess: (() -> Void)? = nil) -> LoginHostValidation {
        let validation = Self.validateLoginHost(host)
        guard case .valid(let url) = validation else { return validation }
        guard let hana = CuratedAIServices.all.first(where: { $0.isHana }) else {
            return .invalid("놀이터 로그인을 열 수 없습니다.")
        }
        let targetStore = isConnected ? activeStore : .default()
        AILoginStatusStore.shared.presentLoginWindow(for: hana, store: targetStore, homeURL: url) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.revalidateStore(targetStore)
                if self.isConnected, self.activeStore === targetStore {
                    onSuccess?()
                }
            }
        }
        return validation
    }

    private func revalidateStore(_ store: WKWebsiteDataStore) async {
        probeGeneration &+= 1
        let gen = probeGeneration
        observeCandidateCookieStores()

        isChecking = true
        defer {
            lastProbeFinishedAt = Date()
            if gen == self.probeGeneration {
                isChecking = false
                if pendingCookieRecheck {
                    pendingCookieRecheck = false
                    scheduleCookieRecheck()
                }
            }
        }

        let outcome = await probeViaDedicatedWebView(store: store)
        guard gen == self.probeGeneration else { return }
        switch outcome {
        case .authenticated(let role, let key):
            if activeStore !== store {
                activeStore = store
            }
            markConnected(role: role, accountKey: key)
        case .unauthenticated:
            if activeStore !== store {
                activeStore = store
            }
            markDisconnected()
        case .transientFailure:
            break
        }
    }

    public static func isCanonicalOrigin(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == canonicalHost else {
            return false
        }
        let effectivePort = url.port ?? 443
        return effectivePort == canonicalPort
    }

    public static func isCanonicalSessionURL(_ url: URL?) -> Bool {
        guard isCanonicalOrigin(url), let url else { return false }
        return url.path == "/api/session"
    }

    /// Validates eligibility against `<canonicalOrigin>/api/session` using native WebKit session state only.
    public func refreshEligibility() async {
        probeGeneration &+= 1
        let gen = probeGeneration
        observeCandidateCookieStores()

        isChecking = true
        defer {
            lastProbeFinishedAt = Date()
            if gen == self.probeGeneration {
                isChecking = false
                if pendingCookieRecheck {
                    pendingCookieRecheck = false
                    scheduleCookieRecheck()
                }
            }
        }

        var sawTransientFailure = false
        let hanaWebView = HanaPanelHost.shared.webView
        if Self.isCanonicalOrigin(hanaWebView.url) {
            let hanaOutcome = await probeViaHanaWebView(hanaWebView)
            guard gen == self.probeGeneration else { return }
            switch hanaOutcome {
            case .authenticated(let role, let key):
                let currentStore = hanaWebView.configuration.websiteDataStore
                if activeStore !== currentStore {
                    activeStore = currentStore
                }
                markConnected(role: role, accountKey: key)
                return
            case .unauthenticated:
                break
            case .transientFailure:
                sawTransientFailure = true
            }
        }

        for store in candidateStores() {
            guard gen == self.probeGeneration else { return }
            let hasCookie = await hasCanonicalCookie(in: store)
            guard gen == self.probeGeneration else { return }
            if !hasCookie && store !== activeStore {
                continue
            }
            let outcome = await probeViaDedicatedWebView(store: store)
            guard gen == self.probeGeneration else { return }
            switch outcome {
            case .authenticated(let role, let key):
                if activeStore !== store {
                    activeStore = store
                }
                markConnected(role: role, accountKey: key)
                return
            case .unauthenticated:
                continue
            case .transientFailure:
                sawTransientFailure = true
            }
        }

        guard gen == self.probeGeneration else { return }
        if !sawTransientFailure {
            if activeStore !== WKWebsiteDataStore.default() {
                activeStore = .default()
            }
            markDisconnected()
        }
    }

    fileprivate static func probeSession(in webView: WKWebView) async -> PlaygroundProbeOutcome {
        guard isCanonicalOrigin(webView.url) else { return .transientFailure }
        let js = """
        return await (async () => {
          if (location.origin !== "\(canonicalOriginString)") return { ok: false, reason: "origin_mismatch" };
          const res = await fetch("/api/session", { credentials: "same-origin", redirect: "error", cache: "no-store" });
          if (res.status === 401 || res.status === 403) return { ok: true, authenticated: false };
          if (!res.ok) return { ok: false, status: res.status };
          const data = await res.json();
          if (!data || typeof data.authenticated !== "boolean") return { ok: false };
          if (!data.authenticated || data.supportVerification === true) return { ok: true, authenticated: false };
          // Same account identity rule the lounge uses: `master`, or the server's 16-hex account id.
          let key = null;
          if (data.role === "master") key = "master";
          else if (typeof data.accountId === "string" && /^[a-f0-9]{16}$/.test(data.accountId)) key = data.accountId;
          return { ok: true, authenticated: true, role: (typeof data.role === "string") ? data.role : null, accountKey: key };
        })();
        """
        do {
            let raw = try await webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: probeWorld)
            guard isCanonicalOrigin(webView.url),
                  let dict = raw as? [String: Any],
                  let ok = dict["ok"] as? Bool, ok,
                  let authenticated = dict["authenticated"] as? Bool else {
                return .transientFailure
            }
            if authenticated {
                return .authenticated(role: dict["role"] as? String, accountKey: dict["accountKey"] as? String)
            } else {
                return .unauthenticated
            }
        } catch {
            return .transientFailure
        }
    }

    private func probeViaHanaWebView(_ webView: WKWebView) async -> PlaygroundProbeOutcome {
        await Self.probeSession(in: webView)
    }

    private func probeViaDedicatedWebView(store: WKWebsiteDataStore) async -> PlaygroundProbeOutcome {
        activeProbe?.cancel()
        let probe = PlaygroundSessionProbe(store: store)
        activeProbe = probe
        let result = await probe.run()
        if activeProbe === probe {
            activeProbe = nil
        }
        return result
    }
}

private enum PlaygroundProbeOutcome {
    case authenticated(role: String?, accountKey: String?)
    case unauthenticated
    case transientFailure
}

@MainActor
private final class PlaygroundSessionProbe: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private var continuation: CheckedContinuation<PlaygroundProbeOutcome, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var finished = false

    init(store: WKWebsiteDataStore) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        self.webView.navigationDelegate = self
    }

    func run() async -> PlaygroundProbeOutcome {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                self?.finish(with: .transientFailure)
            }
            var request = URLRequest(url: HanaPanelHost.trustedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.httpMethod = "GET"
            self.webView.load(request)
        }
    }

    func cancel() {
        finish(with: .transientFailure)
    }

    private func finish(with outcome: PlaygroundProbeOutcome) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        continuation?.resume(returning: outcome)
        continuation = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              HanstreePlaygroundStore.isCanonicalOrigin(navigationAction.request.url) else {
            decisionHandler(.cancel)
            finish(with: .transientFailure)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard let http = navigationResponse.response as? HTTPURLResponse,
              HanstreePlaygroundStore.isCanonicalOrigin(http.url) else {
            decisionHandler(.cancel)
            finish(with: .transientFailure)
            return
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            decisionHandler(.cancel)
            finish(with: .unauthenticated)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            decisionHandler(.cancel)
            finish(with: .transientFailure)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard HanstreePlaygroundStore.isCanonicalOrigin(webView.url) else {
            finish(with: .transientFailure)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await HanstreePlaygroundStore.probeSession(in: webView)
            self.finish(with: outcome)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(with: .transientFailure)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation: WKNavigation!, withError error: Error) {
        finish(with: .transientFailure)
    }
}
