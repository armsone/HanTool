import Foundation
import AppKit
import WebKit

/// 일반 브라우저 열린 웹 탭의 로그인 세션을 주기적으로 연장하는 중앙 관리자.
/// - 중앙 단일 타이머(4분 간격)로 동작하며, 동일 origin은 한 주기에 한 번만 시도한다.
/// - WKWebView의 격리된 `.defaultClient` content world에서 top frame 실제 URL과 정책을 재확인한 뒤
///   같은 origin 루트(`/`)에 `HEAD` 요청만 보낸다.
@MainActor
final class SiteLoginKeeper {
    static let intervalSeconds: TimeInterval = 240 // 4분
    private static let maxConsecutiveFailures = 3

    private weak var appModel: AppModel?
    private var timer: Timer?
    private var isScreenLocked = false
    private var isSystemAsleep = false
    private var consecutiveFailures: [String: Int] = [:]
    private var pausedOrigins: Set<String> = []

    nonisolated(unsafe) private var sleepObserver: NSObjectProtocol?
    nonisolated(unsafe) private var wakeObserver: NSObjectProtocol?
    nonisolated(unsafe) private var lockObserver: NSObjectProtocol?
    nonisolated(unsafe) private var unlockObserver: NSObjectProtocol?

    init(appModel: AppModel) {
        self.appModel = appModel
        registerSystemObservers()
    }

    deinit {
        timer?.invalidate()
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let sleepObserver { wsCenter.removeObserver(sleepObserver) }
        if let wakeObserver { wsCenter.removeObserver(wakeObserver) }
        let distCenter = DistributedNotificationCenter.default()
        if let lockObserver { distCenter.removeObserver(lockObserver) }
        if let unlockObserver { distCenter.removeObserver(unlockObserver) }
    }

    func start() {
        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: Self.intervalSeconds, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
        newTimer.tolerance = 10
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func resetFailureState(for url: URL?) {
        guard let origin = Self.originKey(for: url) else { return }
        consecutiveFailures.removeValue(forKey: origin)
        pausedOrigins.remove(origin)
    }

    private func registerSystemObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSystemAsleep = true
            }
        }
        wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isSystemAsleep = false
            }
        }

        let distCenter = DistributedNotificationCenter.default()
        lockObserver = distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLocked = true
            }
        }
        unlockObserver = distCenter.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isScreenLocked = false
            }
        }
    }

    func tick() {
        guard !isScreenLocked, !isSystemAsleep else { return }
        guard let appModel else { return }

        var activeOrigins = Set<String>()
        for tab in appModel.allPageTabs {
            guard !tab.isShowingHome,
                  let webView = tab.webView,
                  let url = webView.url ?? tab.currentURL,
                  let origin = Self.originKey(for: url) else {
                continue
            }
            if tab.usesPrimaryStore,
               webView.configuration.websiteDataStore.isPersistent,
               SiteLoginPolicy.isEligible(url),
               SiteLoginPolicy.isEnabled(url) {
                activeOrigins.insert(origin)
            }
        }

        consecutiveFailures = consecutiveFailures.filter { activeOrigins.contains($0.key) }
        pausedOrigins = pausedOrigins.intersection(activeOrigins)

        var seenOrigins = Set<String>()
        for tab in appModel.allPageTabs {
            guard tab.usesPrimaryStore,
                  !tab.isShowingHome,
                  !tab.isLoading,
                  let webView = tab.webView,
                  webView.configuration.websiteDataStore.isPersistent,
                  let url = webView.url ?? tab.currentURL,
                  SiteLoginPolicy.isEligible(url),
                  SiteLoginPolicy.isEnabled(url),
                  let origin = Self.originKey(for: url) else {
                continue
            }

            if pausedOrigins.contains(origin) {
                continue
            }
            guard seenOrigins.insert(origin).inserted else {
                continue
            }

            let rawPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            let expectedPath = rawPath.isEmpty ? "/" : rawPath
            attemptKeepAlive(on: tab, webView: webView, expectedOrigin: origin, expectedPath: expectedPath)
        }
    }

    private func attemptKeepAlive(
        on tab: LoginBrowserModel,
        webView: WKWebView,
        expectedOrigin: String,
        expectedPath: String
    ) {
        let script = """
        if (window !== window.top) {
            return { ok: false, skip: true };
        }
        const currentOrigin = window.location.origin;
        if (!currentOrigin || currentOrigin !== expectedOrigin) {
            return { ok: false, skip: true };
        }
        if (window.location.pathname !== expectedPath) {
            return { ok: false, skip: true };
        }
        const controller = new AbortController();
        const timeoutId = setTimeout(() => controller.abort(), 15000);
        try {
            const response = await fetch(currentOrigin + '/', {
                method: 'HEAD',
                credentials: 'same-origin',
                cache: 'no-store',
                referrerPolicy: 'no-referrer',
                redirect: 'error',
                mode: 'same-origin',
                signal: controller.signal
            });
            return { ok: response.ok, skip: false };
        } catch (_) {
            return { ok: false, skip: false };
        } finally {
            clearTimeout(timeoutId);
        }
        """

        webView.callAsyncJavaScript(
            script,
            arguments: ["expectedOrigin": expectedOrigin, "expectedPath": expectedPath],
            in: nil,
            in: .defaultClient
        ) { [weak self, weak tab, weak webView] result in
            Task { @MainActor [weak self, weak tab, weak webView] in
                guard let self,
                      let tab,
                      let webView,
                      tab.webView === webView,
                      tab.usesPrimaryStore,
                      webView.configuration.websiteDataStore.isPersistent,
                      !tab.isShowingHome,
                      let currentURL = webView.url ?? tab.currentURL,
                      Self.originKey(for: currentURL) == expectedOrigin,
                      SiteLoginPolicy.isEligible(currentURL),
                      SiteLoginPolicy.isEnabled(currentURL) else {
                    return
                }

                switch result {
                case .success(let value):
                    if let dict = value as? [String: Any] {
                        if (dict["skip"] as? Bool) == true {
                            return
                        }
                        if (dict["ok"] as? Bool) == true {
                            self.consecutiveFailures.removeValue(forKey: expectedOrigin)
                            self.pausedOrigins.remove(expectedOrigin)
                            return
                        }
                    }
                    self.recordFailure(for: expectedOrigin)
                case .failure:
                    self.recordFailure(for: expectedOrigin)
                }
            }
        }
    }

    private func recordFailure(for origin: String) {
        let count = (consecutiveFailures[origin] ?? 0) + 1
        consecutiveFailures[origin] = count
        if count >= Self.maxConsecutiveFailures {
            pausedOrigins.insert(origin)
        }
    }

    private static func originKey(for url: URL?) -> String? {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(scheme)://\(host):\(port)"
            }
        }
        return "\(scheme)://\(host)"
    }
}
