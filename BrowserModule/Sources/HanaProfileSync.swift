import AppKit
import Combine
import WebKit

/// 하나 패널 웹 보기(고정 주소 /alfred, 최상위 문서)의 기존 로그인으로 `/api/browser-profile` 을 읽고 쓴다.
/// 전용 격리 영역에서만 실행하며 쿠키·토큰은 읽지 않고, 다른 사이트나 일반 브라우저 탭에는 아무것도 넣지 않는다.
@MainActor
final class HanaProfileTransport: ProfileTransport {
    static let world = WKContentWorld.world(name: "HanaProfile")
    private static let requestTimeout: TimeInterval = 30
    private static let recoverySpacing: TimeInterval = 60
    private var lastRecoveryLoad = Date()

    private static var pageGuard: String {
        """
        const L = window.location;
        const trusted = window.top === window && L.protocol === 'https:' && L.hostname === '\(HanaPanelHost.trustedHost)' &&
            L.port === '\(HanaPanelHost.trustedPort)' && L.pathname === '\(HanaPanelHost.trustedPath)' && L.search === '';
        """
    }

    private static var requestScript: String {
        """
        \(pageGuard)
        if (!trusted) return { state: 'unavailable' };
        const write = mode === 'write';
        if (write && expected === '') return { state: 'unavailable' };
        const signal = AbortSignal.timeout(25000);
        const call = async (url, init) => {
            const res = await fetch(url, Object.assign({ credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal }, init || {}));
            let data = null;
            try { data = await res.json(); } catch (e) {}
            return { status: res.status, ok: res.ok, data, account: res.headers.get('X-HW-Profile-Account') };
        };
        const denied = (r) => r.status === 401 || r.status === 403;
        let accountName = '';
        // undefined: 확인 불가, null: 로그아웃, 문자열: 계정 구분값
        const identity = async () => {
            const r = await call('/api/session');
            if (denied(r)) return null;
            if (!r.ok || !r.data || typeof r.data.authenticated !== 'boolean') return undefined;
            if (!r.data.authenticated || r.data.supportVerification) return null;
            accountName = typeof r.data.accountName === 'string' ? r.data.accountName : '';
            if (r.data.role === 'master') return 'master';
            return typeof r.data.accountId === 'string' && r.data.accountId ? 'account:' + r.data.accountId : undefined;
        };
        const headerFor = (id) => id === 'master' ? 'master' : id.slice('account:'.length);
        try {
            const before = await identity();
            if (before === undefined) return { state: 'unavailable' };
            if (before === null) return { state: 'signedOut' };
            if (expected !== '' && before !== expected) return { state: 'changed' };
            const name = accountName;
            const headers = { 'X-HW-Profile-Account': headerFor(before) };
            const result = write
                ? await call('/api/browser-profile', { method: 'PATCH', headers: Object.assign({ 'Content-Type': 'application/json' }, headers),
                    body: '{"baseRevision":' + Number(baseRevision) + ',"profile":' + payload + '}' })
                : await call('/api/browser-profile', { headers });
            if (result.status === 404) return { state: 'unsupported' };
            if (denied(result)) return { state: 'signedOut' };
            const after = await identity();
            if (after === undefined) return { state: 'unavailable' };
            if (after === null) return { state: 'signedOut' };
            if (after !== before) return { state: 'changed' };
            if (result.status === 409) return { state: result.data && result.data.code === 'revision_conflict' ? 'conflict' : 'changed' };
            if (write && (result.status === 400 || result.status === 413 || result.status === 415)) return { state: 'rejected' };
            if (!result.ok || !result.data || typeof result.data !== 'object') return { state: 'unavailable' };
            // 응답이 지금 세션의 계정에 묶여 있을 때만 쓴다.
            if (result.account !== headerFor(before)) return { state: 'changed' };
            if (!Number.isSafeInteger(result.data.revision) || result.data.revision < 0) return { state: 'invalid' };
            return { state: write ? 'saved' : 'ok', account: before, name, revision: result.data.revision,
                     epoch: typeof result.data.epoch === 'string' ? result.data.epoch : '',
                     profile: !write && result.data.profile ? JSON.stringify(result.data.profile) : '' };
        } catch (e) {
            return { state: 'unavailable' };
        }
        """
    }

    func fetch(expected: String?) async -> ProfileFetchResult {
        guard let value = await run(mode: "read", expected: expected ?? "", baseRevision: 0, payload: ""),
              let state = value["state"] as? String else { return .unavailable }
        switch state {
        case "ok":
            guard let account = value["account"] as? String, !account.isEmpty, expected == nil || expected == account,
                  let revision = (value["revision"] as? NSNumber)?.intValue, let epoch = value["epoch"] as? String,
                  let profile = value["profile"] as? String else { return .invalid }
            var document: SyncDocument?
            if !profile.isEmpty {
                guard profile.utf8.count <= ProfileSchema.maxDocumentBytes + 4096,
                      let decoded = try? JSONDecoder().decode(SyncDocument.self, from: Data(profile.utf8)) else { return .invalid }
                document = decoded
            }
            guard (document == nil) == (revision == 0) else { return .invalid }
            return .ok(ProfileRemote(account: account, accountName: value["name"] as? String ?? "",
                                     revision: revision, epoch: epoch, document: document))
        case "signedOut": return .signedOut
        case "changed": return .accountChanged
        case "unsupported": return .unsupported
        case "invalid": return .invalid
        default: return .unavailable
        }
    }

    func push(expected: String, baseRevision: Int, document: Data) async -> ProfilePushResult {
        guard let payload = String(data: document, encoding: .utf8),
              let value = await run(mode: "write", expected: expected, baseRevision: baseRevision, payload: payload),
              let state = value["state"] as? String else { return .unavailable }
        switch state {
        case "saved":
            guard value["account"] as? String == expected, let revision = (value["revision"] as? NSNumber)?.intValue,
                  let epoch = value["epoch"] as? String, !epoch.isEmpty else { return .unavailable }
            return .saved(revision: revision, epoch: epoch)
        case "conflict": return .conflict
        case "signedOut": return .signedOut
        case "changed": return .accountChanged
        case "rejected": return .rejected
        default: return .unavailable
        }
    }

    private func run(mode: String, expected: String, baseRevision: Int, payload: String) async -> [String: Any]? {
        let webView = HanaPanelHost.shared.webView
        if webView.url == nil, !webView.isLoading, Date().timeIntervalSince(lastRecoveryLoad) > Self.recoverySpacing {
            lastRecoveryLoad = Date()
            webView.load(URLRequest(url: HanaPanelHost.trustedURL))
        }
        guard !webView.isLoading, HanaPanelHost.isTrustedAlfredURL(webView.url) else { return nil }
        let arguments: [String: Any] = ["mode": mode, "expected": expected, "baseRevision": baseRevision, "payload": payload]
        let value: [String: Any]? = await withCheckedContinuation { continuation in
            var finished = false
            func finish(_ value: [String: Any]?) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestTimeout) { finish(nil) }
            webView.callAsyncJavaScript(Self.requestScript, arguments: arguments, in: nil, in: Self.world) { result in
                finish((try? result.get()) as? [String: Any])
            }
        }
        guard HanaPanelHost.isTrustedAlfredURL(webView.url) else { return nil }
        return value
    }
}

/// 앱의 실제 저장소·화면과 동기화 조정자를 잇고, 언제 다시 맞출지 정한다.
@MainActor
final class HanaProfileSync: NSObject, WKHTTPCookieStoreObserver {
    let coordinator: ProfileSyncCoordinator
    private var observers: Set<AnyCancellable> = []
    private var observedCookieStore: WKHTTPCookieStore?
    private var cookieRefreshScheduled = false

    init(appModel: AppModel, directory: URL) {
        var hooks = ProfileSyncHooks()
        hooks.networkRate = { NetworkRateDisplayStore.shared.location.rawValue }
        hooks.setNetworkRate = { raw in
            if let location = NetworkRateDisplayLocation(rawValue: raw) { NetworkRateDisplayStore.shared.location = location }
        }
        hooks.maxConcurrentJobs = { appModel.maxConcurrentJobs }
        hooks.setMaxConcurrentJobs = { appModel.maxConcurrentJobs = $0 }
        hooks.shortcuts = { HTDHostExportAccess.shortcuts?.read() }
        hooks.setShortcuts = { HTDHostExportAccess.shortcuts?.write($0) }
        hooks.didApply = { [weak appModel] changed in
            guard let appModel else { return }
            if let on = changed["adBlocking"]?.boolValue {
                for tab in appModel.allBrowserTabs { tab.setAdBlockingEnabled(on) }
            }
            if changed["autoRetryTLS"] != nil {
                appModel.setBrowserAutoRetryTLS(appModel.preferences.autoRetryTLS)
            }
            if let on = changed["autoShorts"]?.boolValue {
                for tab in appModel.allBrowserTabs where AutoShorts.isShortsURL(tab.webView?.url) || AutoShorts.isYouTubeHost(tab.webView?.url?.host) {
                    tab.webView?.evaluateJavaScript("window.__htdAutoShorts?.setEnabled(\(on));", completionHandler: nil)
                }
            }
        }
        hooks.didApplyHostSettings = { HTDHostExportAccess.settingsSyncApply?($0) ?? true }
        let store = ProfileSyncLocalStore(preferences: appModel.preferences, aiServices: appModel.aiServices,
                                          suite: HTDBrowserDefaults.standard, standard: .standard, hooks: hooks)
        coordinator = ProfileSyncCoordinator(directory: directory.appendingPathComponent("profile-sync", isDirectory: true),
                                             local: store, transport: HanaProfileTransport())
        super.init()

        // 이 Mac 에서 바꾼 것은 잠시 모아 보낸다.
        appModel.preferences.objectWillChange.map { _ in () }
            .merge(with: appModel.preferences.addressSearch.objectWillChange.map { _ in () },
                   appModel.aiServices.objectWillChange.map { _ in () },
                   NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in () })
            .debounce(for: .seconds(3), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.run { await $0.syncIfLocalChanged() } }
            }
            .store(in: &observers)
        // 다른 Mac 의 변경과 오프라인 재시도.
        Timer.publish(every: 60, tolerance: 10, on: .main, in: .common).autoconnect()
            .map { _ in () }
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in () }
                .throttle(for: .seconds(10), scheduler: RunLoop.main, latest: true))
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.run { await $0.sync() } }
            }
            .store(in: &observers)
        // 하나 화면이 열리기를 기다렸다가 처음 맞춘다.
        for delay in [4.0, 15.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                if delay == 4.0 { self.bindCookieStore(HanaPanelHost.shared.webView.configuration.websiteDataStore.httpCookieStore) }
                self.run { await $0.sync() }
            }
        }
        HanstreePlaygroundStore.shared.$activeStore
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] newStore in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.bindCookieStore(newStore.httpCookieStore)
                    self.run { await $0.sync() }
                }
            }
            .store(in: &observers)
    }

    private func bindCookieStore(_ cookieStore: WKHTTPCookieStore) {
        guard observedCookieStore !== cookieStore else { return }
        observedCookieStore?.remove(self)
        observedCookieStore = cookieStore
        cookieStore.add(self)
    }

    private func run(_ action: @escaping @MainActor (ProfileSyncCoordinator) async -> Void) {
        let coordinator = coordinator
        guard coordinator.isEnabled else { return }
        Task { @MainActor in await action(coordinator) }
    }

    /// 로그인·로그아웃·계정 전환의 계기. 쿠키 내용은 읽지 않는다.
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.scheduleCookieRefresh() }
    }

    private func scheduleCookieRefresh() {
        guard !cookieRefreshScheduled, coordinator.isEnabled else { return }
        cookieRefreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self else { return }
            self.cookieRefreshScheduled = false
            self.run { await $0.sync() }
        }
    }
}

/// 조정자를 만드는 시점(AppModel 초기화 중)에는 `HTDHostExport.shared` 가 아직 준비 중이므로 호스트가 넘긴 값만 따로 둔다.
@MainActor
enum HTDHostExportAccess {
    static var shortcuts: (read: () -> [String: String], write: ([String: String]) -> Void)?
    static var settingsSyncApply: ((Set<String>) -> Bool)?
}
