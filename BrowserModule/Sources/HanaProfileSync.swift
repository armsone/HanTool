import AppKit
import Combine
import CryptoKit
import WebKit

/// 하나 패널 웹 보기(고정 주소 /alfred, 최상위 문서)의 기존 로그인으로 `/api/browser-profile` 과 `/api/browser-profile-vault/{namespace}` 를 읽고 쓴다.
/// 전용 격리 영역에서만 실행하며 쿠키·토큰은 읽지 않고, 다른 사이트나 일반 브라우저 탭에는 아무것도 넣지 않는다.
@MainActor
final class HanaProfileTransport: ProfileTransport, HanaVaultTransport {
    static let world = WKContentWorld.world(name: "HanaProfile")
    private static let requestTimeout: TimeInterval = 30
    private static let recoverySpacing: TimeInterval = 60
    private var lastRecoveryLoad = Date()

    private static var sessionPreludeJS: String {
        """
        const L = window.location;
        const trusted = window.top === window && L.protocol === 'https:' && L.hostname === '\(HanaPanelHost.trustedHost)' &&
            L.port === '\(HanaPanelHost.trustedPort)' && L.pathname === '\(HanaPanelHost.trustedPath)' && L.search === '';
        if (!trusted) return { state: 'unavailable' };
        const signal = AbortSignal.timeout(25000);
        const call = async (url, init) => {
            const res = await fetch(url, Object.assign({ credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal }, init || {}));
            let data = null;
            try { data = await res.json(); } catch (e) {}
            return { status: res.status, ok: res.ok, data, account: res.headers.get('X-HW-Profile-Account') };
        };
        const denied = (r) => r.status === 401 || r.status === 403;
        let accountName = '';
        // undefined: 확인 불가, null: 로그아웃/게스트/지원세션, 문자열: 계정 구분값
        const identity = async () => {
            const r = await call('/api/session');
            if (denied(r)) return null;
            if (!r.ok || !r.data || typeof r.data.authenticated !== 'boolean') return undefined;
            if (!r.data.authenticated || r.data.supportVerification || r.data.guest === true || r.data.role === 'guest') return null;
            accountName = typeof r.data.accountName === 'string' ? r.data.accountName : '';
            if (r.data.role === 'master') return 'master';
            if (typeof r.data.accountId === 'string' && r.data.accountId && !/[\\r\\n\\0|]/.test(r.data.accountId)) {
                return 'account:' + r.data.accountId;
            }
            return undefined;
        };
        const headerFor = (id) => id === 'master' ? 'master' : id.slice('account:'.length);
        """
    }

    private static var requestScript: String {
        """
        \(sessionPreludeJS)
        const write = mode === 'write';
        if (write && expected === '') return { state: 'unavailable' };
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
            if (result.status === 409) {
                if (result.data && result.data.code === 'revision_conflict' && result.account === headerFor(before)) {
                    return { state: 'conflict' };
                }
                return { state: 'changed' };
            }
            if (write && (result.status === 400 || result.status === 413 || result.status === 415)) {
                // 서버가 알려 주는 것은 어느 칸인지(설정 키·목록 이름)뿐이다. 값은 받지도 보이지도 않는다.
                const field = result.data && typeof result.data.field === 'string' && /^[A-Za-z][A-Za-z.]{0,63}$/.test(result.data.field)
                    ? result.data.field : '';
                return { state: 'rejected', field };
            }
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

    private static var vaultRequestScript: String {
        """
        \(sessionPreludeJS)
        if (namespace !== 'site-credentials' && namespace !== 'site-customizations.v1') {
            return { state: 'invalid' };
        }
        const write = mode === 'write';
        if (write && expected === '') return { state: 'unavailable' };
        try {
            const before = await identity();
            if (before === undefined) return { state: 'unavailable' };
            if (before === null) return { state: 'signedOut' };
            if (expected !== '' && before !== expected) return { state: 'changed' };
            const name = accountName;
            const url = '/api/browser-profile-vault/' + namespace;
            const headers = { 'X-HW-Profile-Account': headerFor(before) };
            const result = write
                ? await call(url, { method: 'PATCH', headers: Object.assign({ 'Content-Type': 'application/json' }, headers), body: payload })
                : await call(url, { method: 'GET', headers });
            if (result.status === 404) return { state: 'unsupported' };
            if (denied(result)) return { state: 'signedOut' };
            const after = await identity();
            if (after === undefined) return { state: 'unavailable' };
            if (after === null) return { state: 'signedOut' };
            if (after !== before) return { state: 'changed' };
            if (result.status === 409) {
                if (result.data && result.data.code === 'revision_conflict' && result.account === headerFor(before)) {
                    return { state: 'conflict' };
                }
                return { state: 'changed' };
            }
            if (result.status === 400 || result.status === 413 || result.status === 415) {
                return { state: write ? 'rejected' : 'invalid' };
            }
            if (!result.ok || !result.data || typeof result.data !== 'object' || Array.isArray(result.data)) {
                return { state: 'unavailable' };
            }
            if (result.account !== headerFor(before)) return { state: 'changed' };
            if (!Number.isSafeInteger(result.data.revision) || result.data.revision < 0) return { state: 'invalid' };
            if (write) {
                return { state: 'saved', account: before, revision: result.data.revision };
            }
            if (typeof result.data.key !== 'string' || result.data.key.length === 0 || result.data.key.length > 128) {
                return { state: 'invalid' };
            }
            if (!result.data.devices || typeof result.data.devices !== 'object' || Array.isArray(result.data.devices)) {
                return { state: 'invalid' };
            }
            const keys = Object.keys(result.data.devices);
            if (keys.length > 16) return { state: 'tooLarge' };
            if (result.data.revision === 0 && keys.length > 0) return { state: 'invalid' };
            let totalBytes = 2;
            const devices = {};
            for (const k of keys) {
                if (!/^[0-9a-f]{32}$/.test(k)) return { state: 'invalid' };
                const v = result.data.devices[k];
                if (typeof v !== 'string') return { state: 'invalid' };
                if (v.length > 2796204) return { state: 'tooLarge' };
                totalBytes += k.length + v.length + 6;
                if (totalBytes > 12582912) return { state: 'tooLarge' };
                devices[k] = v;
            }
            return { state: 'ok', account: before, name, revision: result.data.revision, key: result.data.key, devices };
        } catch (e) {
            return { state: 'unavailable' };
        }
        """
    }

    private struct VaultPatchBody: Encodable {
        let baseRevision: Int
        let fileId: String
        let payload: String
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
        case "rejected": return .rejected(field: value["field"] as? String ?? "")
        default: return .unavailable
        }
    }

    func fetchVault(namespace: HanaVaultNamespace, expected: String?) async -> HanaVaultFetchResult {
        if let expected, !HanaVaultCrypto.isValidOwner(expected) { return .invalid }
        guard let value = await runWebViewScript(
            Self.vaultRequestScript,
            arguments: ["mode": "read", "namespace": namespace.rawValue, "expected": expected ?? "", "payload": ""]
        ),
        let state = value["state"] as? String else { return .unavailable }
        switch state {
        case "ok":
            guard let account = value["account"] as? String,
                  HanaVaultCrypto.isValidOwner(account),
                  expected == nil || expected == account,
                  let revision = (value["revision"] as? NSNumber)?.intValue,
                  revision >= 0,
                  let keyBase64 = value["key"] as? String,
                  var keyData = Data(base64Encoded: keyBase64),
                  keyData.count == 32,
                  let rawDevices = value["devices"] as? [String: String],
                  rawDevices.count <= HanaVaultCrypto.maxDevicesPerNamespace else { return .invalid }
            if revision == 0 && !rawDevices.isEmpty { return .invalid }
            let key = SymmetricKey(data: keyData)
            keyData.resetBytes(in: 0..<keyData.count)

            var devices: [String: Data] = [:]
            devices.reserveCapacity(rawDevices.count)
            var totalEncodedBytes = 2
            for (fileId, payloadBase64) in rawDevices {
                guard HanaEncryptedSyncStorage.isValidOpaqueFileId(fileId),
                      let combined = Data(base64Encoded: payloadBase64),
                      combined.count >= 28 else { return .invalid }
                guard combined.count <= HanaVaultCrypto.maxRawSlotBytes else { return .tooLarge }
                totalEncodedBytes += fileId.utf8.count + payloadBase64.utf8.count + 6
                guard totalEncodedBytes <= HanaVaultCrypto.maxEncodedNamespaceBytes else { return .tooLarge }
                devices[fileId] = combined
            }
            return .ok(HanaVaultRemote(
                account: account,
                accountName: value["name"] as? String ?? "",
                revision: revision,
                key: key,
                devices: devices
            ))
        case "signedOut": return .signedOut
        case "changed": return .accountChanged
        case "unsupported": return .unsupported
        case "tooLarge": return .tooLarge
        case "invalid": return .invalid
        default: return .unavailable
        }
    }

    func pushVault(
        namespace: HanaVaultNamespace,
        expected: String,
        baseRevision: Int,
        fileId: String,
        encryptedCombined: Data
    ) async -> HanaVaultPushResult {
        guard HanaVaultCrypto.isValidOwner(expected),
              HanaEncryptedSyncStorage.isValidOpaqueFileId(fileId),
              baseRevision >= 0,
              encryptedCombined.count >= 28,
              encryptedCombined.count <= HanaVaultCrypto.maxRawSlotBytes else { return .rejected }
        let body = VaultPatchBody(
            baseRevision: baseRevision,
            fileId: fileId,
            payload: encryptedCombined.base64EncodedString()
        )
        guard let bodyData = try? JSONEncoder().encode(body),
              let bodyString = String(data: bodyData, encoding: .utf8),
              let value = await runWebViewScript(
                  Self.vaultRequestScript,
                  arguments: ["mode": "write", "namespace": namespace.rawValue, "expected": expected, "payload": bodyString]
              ),
              let state = value["state"] as? String else { return .unavailable }
        switch state {
        case "saved":
            guard value["account"] as? String == expected,
                  let revision = (value["revision"] as? NSNumber)?.intValue,
                  revision >= 0 else { return .unavailable }
            return .saved(revision: revision)
        case "conflict": return .conflict
        case "signedOut": return .signedOut
        case "changed": return .accountChanged
        case "unsupported": return .unsupported
        case "rejected": return .rejected
        default: return .unavailable
        }
    }

    private func run(mode: String, expected: String, baseRevision: Int, payload: String) async -> [String: Any]? {
        await runWebViewScript(
            Self.requestScript,
            arguments: ["mode": mode, "expected": expected, "baseRevision": baseRevision, "payload": payload]
        )
    }

    private func runWebViewScript(_ script: String, arguments: [String: Any]) async -> [String: Any]? {
        let webView = HanaPanelHost.shared.webView
        if webView.url == nil, !webView.isLoading, Date().timeIntervalSince(lastRecoveryLoad) > Self.recoverySpacing {
            lastRecoveryLoad = Date()
            webView.load(URLRequest(url: HanaPanelHost.trustedURL))
        }
        guard !webView.isLoading, HanaPanelHost.isTrustedAlfredURL(webView.url) else { return nil }
        let value: [String: Any]? = await withCheckedContinuation { continuation in
            var finished = false
            func finish(_ value: [String: Any]?) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestTimeout) { finish(nil) }
            webView.callAsyncJavaScript(script, arguments: arguments, in: nil, in: Self.world) { result in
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
    private var promptedFirstUploadOwners: Set<String> = []
    private var isShowingFirstUploadPrompt = false
    private var firstUploadNoticeAlert: NSAlert?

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
        let hanaTransport = HanaProfileTransport()
        let syncDirectory = directory.appendingPathComponent("profile-sync", isDirectory: true)
        coordinator = ProfileSyncCoordinator(directory: syncDirectory, local: store, transport: hanaTransport, vaultTransport: hanaTransport)
        coordinator.siteCustomization = SiteCustomizationSync(
            storeDirectory: syncDirectory,
            preferences: appModel.preferences,
            vaultTransport: hanaTransport
        )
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
        // 저장된 사이트 아이디·비밀번호 변경(추가·수정·삭제)은 승인된 경우에만 잠시 모아 맞춘다.
        NotificationCenter.default.publisher(for: SiteCredentialStore.didChangeNotification)
            .debounce(for: .seconds(1.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.coordinator.isEnabled, self.coordinator.credentialSync.isSyncPermitted else { return }
                    self.run { await $0.syncCredentialsNow() }
                }
            }
            .store(in: &observers)
        // 광고 가림 규칙·앱 별명 변경은 자동 동기화가 켜진 경우 잠시 모아 맞춘다.
        appModel.preferences.objectWillChange.map { _ in () }
            .merge(with: appModel.preferences.addressSearch.objectWillChange.map { _ in () })
            .debounce(for: .seconds(4), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.coordinator.siteCustomization?.isActive == true else { return }
                    self.run { await $0.syncSiteCustomizationIfChanged() }
                }
            }
            .store(in: &observers)
        // 기존 저장 계정이 있는 상태에서 처음 로그인했을 때: 승인 없이 자동으로 이어 가되, 올리기 전 짧은 유예 동안 안내하고 일시정지할 수 있게 한다.
        coordinator.credentialSync.$status
            .map { status -> Bool in
                if case .awaitingFirstUploadApproval = status { return true }
                return false
            }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] inGrace in
                MainActor.assumeIsolated {
                    if inGrace {
                        self?.presentFirstCredentialUploadPromptIfNeeded()
                    } else {
                        self?.dismissFirstCredentialUploadNotice()
                    }
                }
            }
            .store(in: &observers)
        // 다른 Mac 의 변경·로그인 확인·오프라인 재시도.
        Timer.publish(every: 60, tolerance: 10, on: .main, in: .common).autoconnect()
            .map { _ in () }
            .merge(with: NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification).map { _ in () }
                .throttle(for: .seconds(10), scheduler: RunLoop.main, latest: true))
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.runOrAutoEnable { await $0.syncOrAutoEnable() }
                    self?.presentFirstCredentialUploadPromptIfNeeded()
                }
            }
            .store(in: &observers)
        // 하나 화면이 열리기를 기다렸다가 로그인 상태를 확인해 자동 동기화한다.
        for delay in [4.0, 15.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                if delay == 4.0 { self.bindCookieStore(HanaPanelHost.shared.webView.configuration.websiteDataStore.httpCookieStore) }
                self.runOrAutoEnable { await $0.syncOrAutoEnable() }
            }
        }
        HanstreePlaygroundStore.shared.$activeStore
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] newStore in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.bindCookieStore(newStore.httpCookieStore)
                    self.runOrAutoEnable { await $0.syncOrAutoEnable() }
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

    private func runOrAutoEnable(_ action: @escaping @MainActor (ProfileSyncCoordinator) async -> Void) {
        let coordinator = coordinator
        guard coordinator.isEnabled || coordinator.canAutoEnable else { return }
        Task { @MainActor in await action(coordinator) }
    }

    /// 안내만 한다. 답하지 않아도 유예가 끝나면 자동으로 이어서 맞춘다.
    private func presentFirstCredentialUploadPromptIfNeeded() {
        let credSync = coordinator.credentialSync
        guard coordinator.isEnabled,
              credSync.isInFirstUploadGrace,
              let ownerHash = credSync.pendingApprovalOwnerHash,
              !promptedFirstUploadOwners.contains(ownerHash),
              !isShowingFirstUploadPrompt else { return }
        // 상태 막대·패널처럼 시트가 보이지 않는 창에는 띄우지 않는다. 표시되지 않으면 업로드도 계속 보류된다.
        let canShowSheet: (NSWindow) -> Bool = {
            $0.isVisible && !$0.isMiniaturized && $0.styleMask.contains(.titled) && $0.level == .normal && !($0 is NSPanel)
        }
        let candidates = [NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 } + NSApp.windows
        guard let window = candidates.first(where: canShowSheet),
              window.attachedSheet == nil else {
            return
        }
        promptedFirstUploadOwners.insert(ownerHash)
        isShowingFirstUploadPrompt = true
        let count = credSync.pendingFirstUploadCount
        let name = coordinator.accountName.isEmpty ? "지금 로그인한" : coordinator.accountName
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "하나 계정 자동 동기화 안내"
        alert.informativeText = "‘\(name)’ 하나 계정에 로그인되어 브라우저 설정, 사이트별 설정, 앱 별명을 같은 계정의 Mac과 자동으로 맞추고 있습니다. 이 Mac에 저장된 사이트 아이디·비밀번호 \(count)개도 약 \(Int(SiteCredentialSyncCoordinator.firstUploadGraceSeconds))초 뒤 하나 서버가 관리하는 키로 암호화해 같은 계정으로 맞춥니다. 따로 할 일은 없습니다.\n\n원하지 않으면 지금 사이트 계정 동기화만 일시정지할 수 있습니다(저장된 항목은 그대로 유지). 동기화 설정에서 언제든 다시 켜거나 멈출 수 있습니다."
        alert.addButton(withTitle: "확인")
        alert.addButton(withTitle: "사이트 계정 동기화 일시정지")
        firstUploadNoticeAlert = alert
        credSync.markFirstUploadNoticeShown()
        alert.beginSheetModal(for: window) { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isShowingFirstUploadPrompt = false
                self.firstUploadNoticeAlert = nil
                if response == .alertSecondButtonReturn {
                    self.coordinator.pauseCredentialSync()
                }
            }
        }
    }

    private func dismissFirstCredentialUploadNotice() {
        guard let alert = firstUploadNoticeAlert, let sheetParent = alert.window.sheetParent else { return }
        sheetParent.endSheet(alert.window, returnCode: .alertFirstButtonReturn)
    }

    /// 로그인·로그아웃·계정 전환의 계기. 쿠키 내용은 읽지 않는다.
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.scheduleCookieRefresh() }
    }

    private func scheduleCookieRefresh() {
        guard !cookieRefreshScheduled, coordinator.isEnabled || coordinator.canAutoEnable else { return }
        cookieRefreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self else { return }
            self.cookieRefreshScheduled = false
            self.runOrAutoEnable { await $0.syncOrAutoEnable() }
        }
    }
}

/// 조정자를 만드는 시점(AppModel 초기화 중)에는 `HTDHostExport.shared` 가 아직 준비 중이므로 호스트가 넘긴 값만 따로 둔다.
@MainActor
enum HTDHostExportAccess {
    static var shortcuts: (read: () -> [String: String], write: ([String: String]) -> Void)?
    static var settingsSyncApply: ((Set<String>) -> Bool)?
}
