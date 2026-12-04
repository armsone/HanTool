import Foundation
import WebKit

/// 라운지가 서버에 보낼 수 있는 요청 전부. 경로는 여기서만 만들며, 식별자는 UUID 형식만 받는다.
enum LoungeRequest: Equatable {
    case feed
    /// 내 계정의 공유 모음 접기·순서. 바꾼 항목만 보낸다.
    case layout(Data)
    case share(Data)
    case unshare(id: String)
    case post(Data)
    case editPost(id: String, Data)
    case reply(ref: String, Data)
    case deleteReply(ref: String, id: String)
    case weather(Data)

    var parts: (method: String, path: String, body: Data?)? {
        func id(_ value: String) -> String? { UUID(uuidString: value) == nil ? nil : value.lowercased() }
        switch self {
        case .feed: return ("GET", "/api/lounge", nil)
        case .layout(let body): return ("POST", "/api/lounge/layout", body)
        case .share(let body): return ("POST", "/api/lounge/share", body)
        case .unshare(let value): return id(value).map { ("DELETE", "/api/lounge/share/\($0)", nil) }
        case .post(let body): return ("POST", "/api/lounge/posts", body)
        case .editPost(let value, let body): return id(value).map { ("POST", "/api/lounge/posts/\($0)", body) }
        case .reply(let ref, let body): return id(ref).map { ("POST", "/api/lounge/threads/\($0)/replies", body) }
        case .deleteReply(let ref, let value):
            guard let thread = id(ref), let reply = id(value) else { return nil }
            return ("DELETE", "/api/lounge/threads/\(thread)/replies/\(reply)", nil)
        case .weather(let body): return ("POST", "/api/alfred/weather", body)
        }
    }
}

enum LoungeResponse: Equatable {
    case ok(account: LoungeAccount, body: Data)
    case signedOut
    case accountChanged
    /// 서버에 라운지 API 가 아직 없다.
    case unsupported
    case rejected(status: Int, message: String)
    case unavailable
}

@MainActor
protocol LoungeTransport: AnyObject {
    /// 지금 하나에 로그인한 계정. `body` 는 비어 있다.
    func identity() async -> LoungeResponse
    /// `expected` 계정의 세션일 때만 보내고, 응답도 같은 계정일 때만 돌려준다.
    func send(_ request: LoungeRequest, expected: String) async -> LoungeResponse
    /// 하나 화면이 이 Mac 에 저장한 날씨 지역.
    func savedHanaRegion() async -> LoungeRegion?
}

/// 신뢰하는 서버 화면 주소. 앱은 하나 패널의 고정 주소만 쓴다.
struct LoungeOrigin: Equatable {
    var scheme: String
    var host: String
    /// 기본 포트면 빈 문자열(`location.port` 와 같다).
    var port: String
    var path: String

    @MainActor
    static var hana: LoungeOrigin {
        LoungeOrigin(scheme: "https", host: HanaPanelHost.trustedHost, port: String(HanaPanelHost.trustedPort),
                     path: HanaPanelHost.trustedPath)
    }

    var pageURL: URL? { URL(string: "\(scheme)://\(host)\(port.isEmpty ? "" : ":" + port)\(path)") }
    var readerURL: String { "\(scheme)://\(host)\(port.isEmpty ? "" : ":" + port)/reader" }

    func trusts(_ url: URL?) -> Bool {
        guard let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme?.lowercased() == scheme && parts.host?.lowercased() == host
            && (parts.port.map(String.init) ?? "") == port && parts.path == path
            && parts.user == nil && parts.password == nil && (parts.query ?? "").isEmpty
    }
}

/// 하나 패널 웹 보기(고정 주소의 최상위 문서)에 이미 있는 로그인으로 라운지·날씨 API 를 부른다.
/// `HanaProfileTransport` 와 같은 방식: 전용 격리 영역에서만 실행하고 쿠키·토큰은 읽지 않으며,
/// 다른 사이트나 일반 브라우저 탭에는 아무것도 넣지 않는다.
@MainActor
final class HanaLoungeTransport: LoungeTransport {
    static let world = WKContentWorld.world(name: "HanaLounge")
    private static let requestTimeout: TimeInterval = 30
    private static let recoverySpacing: TimeInterval = 60

    private let origin: LoungeOrigin
    private let webViewProvider: () -> WKWebView
    private var lastRecoveryLoad = Date.distantPast

    init(origin: LoungeOrigin, webView: @escaping () -> WKWebView) {
        self.origin = origin
        self.webViewProvider = webView
    }

    convenience init() {
        self.init(origin: .hana, webView: { HanaPanelHost.shared.webView })
    }

    private static let pageGuard = """
        const L = window.location;
        const trusted = window.top === window && L.protocol === scheme + ':' && L.hostname === host &&
            L.port === port && L.pathname === pagePath && L.search === '';
        """

    static let requestScript = """
        \(pageGuard)
        if (!trusted) return { state: 'unavailable' };
        const allowed = /^\\/api\\/lounge(\\/(layout|share(\\/[0-9a-f-]{36})?|posts(\\/[0-9a-f-]{36})?|threads\\/[0-9a-f-]{36}\\/replies(\\/[0-9a-f-]{36})?))?$/;
        const lounge = allowed.test(path);
        if (path !== '' && !lounge && path !== '/api/alfred/weather') return { state: 'unavailable' };
        if (path !== '' && expected === '') return { state: 'unavailable' };
        const signal = AbortSignal.timeout(25000);
        const call = async (url, init) => {
            const res = await fetch(url, Object.assign({ credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal }, init || {}));
            const text = await res.text();
            let data = null;
            try { data = JSON.parse(text); } catch (e) {}
            return { status: res.status, ok: res.ok, data, text, account: res.headers.get('X-HW-Lounge-Account') };
        };
        let accountName = '';
        // undefined: 확인 불가, null: 로그아웃(고객센터 확인 세션 포함), 문자열: 계정 값
        const identity = async () => {
            const r = await call('/api/session');
            if (r.status === 401 || r.status === 403) return null;
            if (!r.ok || !r.data || typeof r.data.authenticated !== 'boolean') return undefined;
            if (!r.data.authenticated || r.data.supportVerification) return null;
            accountName = typeof r.data.accountName === 'string' ? r.data.accountName : '';
            if (r.data.role === 'master') return 'master';
            return typeof r.data.accountId === 'string' && /^[a-f0-9]{16}$/.test(r.data.accountId) ? r.data.accountId : undefined;
        };
        try {
            const before = await identity();
            if (before === undefined) return { state: 'unavailable' };
            if (before === null) return { state: 'signedOut' };
            if (expected !== '' && before !== expected) return { state: 'changed' };
            const name = accountName;
            if (path === '') return { state: 'ok', account: before, name, body: '' };
            const headers = {};
            if (lounge) headers['X-HW-Lounge-Account'] = before;
            const init = { method, headers };
            if (payload !== '') { headers['Content-Type'] = 'application/json'; init.body = payload; }
            const result = await call(path, init);
            if (result.status === 401) return { state: 'signedOut' };
            const after = await identity();
            if (after === undefined) return { state: 'unavailable' };
            if (after === null) return { state: 'signedOut' };
            if (after !== before) return { state: 'changed' };
            if (result.status === 409 && result.data && result.data.code === 'account_mismatch') return { state: 'changed' };
            if (path === '/api/lounge' && result.status === 404) return { state: 'unsupported' };
            if (!result.ok || !result.data || typeof result.data !== 'object') {
                if (result.status >= 500 && !(result.data && typeof result.data.error === 'string')) return { state: 'unavailable' };
                return { state: 'rejected', status: result.status,
                         message: result.data && typeof result.data.error === 'string' ? result.data.error.slice(0, 300) : '' };
            }
            // 라운지 응답은 지금 세션의 계정에 묶여 있을 때만 쓴다.
            if (lounge && result.account !== before) return { state: 'changed' };
            if (result.text.length > 12000000) return { state: 'unavailable' };
            return { state: 'ok', account: before, name, body: result.text };
        } catch (e) {
            return { state: 'unavailable' };
        }
        """

    static let regionScript = """
        \(pageGuard)
        if (!trusted) return '';
        try { return String(window.localStorage.getItem('af-weather-region') || '').slice(0, 400); } catch (e) { return ''; }
        """

    func identity() async -> LoungeResponse {
        await run(method: "GET", path: "", body: nil, expected: "")
    }

    func send(_ request: LoungeRequest, expected: String) async -> LoungeResponse {
        guard !expected.isEmpty, let parts = request.parts else { return .unavailable }
        return await run(method: parts.method, path: parts.path, body: parts.body, expected: expected)
    }

    func savedHanaRegion() async -> LoungeRegion? {
        guard let value = await evaluate(Self.regionScript, arguments: [:]) as? String,
              let region = try? JSONDecoder().decode(LoungeRegion.self, from: Data(value.utf8)), region.isValid else { return nil }
        return .rounded(latitude: region.latitude, longitude: region.longitude, name: region.name)
    }

    private func run(method: String, path: String, body: Data?, expected: String) async -> LoungeResponse {
        let payload = body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let arguments: [String: Any] = ["method": method, "path": path, "payload": payload, "expected": expected]
        guard let value = await evaluate(Self.requestScript, arguments: arguments) as? [String: Any],
              let state = value["state"] as? String else { return .unavailable }
        switch state {
        case "ok":
            guard let account = value["account"] as? String, !account.isEmpty, expected.isEmpty || expected == account,
                  let text = value["body"] as? String else { return .unavailable }
            let name = LoungeLinkPolicy.cleanTitle(value["name"] as? String ?? "", fallback: "이름 없는 계정", limit: 60)
            return .ok(account: LoungeAccount(key: account, name: name), body: Data(text.utf8))
        case "signedOut": return .signedOut
        case "changed": return .accountChanged
        case "unsupported": return .unsupported
        case "rejected":
            let status = (value["status"] as? NSNumber)?.intValue ?? 0
            let message = value["message"] as? String ?? ""
            return .rejected(status: status, message: message.isEmpty ? "서버가 요청을 받지 않았습니다 (\(status))." : message)
        default: return .unavailable
        }
    }

    private func evaluate(_ script: String, arguments: [String: Any]) async -> Any? {
        let webView = webViewProvider()
        if webView.url == nil, !webView.isLoading, Date().timeIntervalSince(lastRecoveryLoad) > Self.recoverySpacing,
           let page = origin.pageURL {
            lastRecoveryLoad = Date()
            webView.load(URLRequest(url: page))
        }
        // 앱을 막 연 직후에는 하나 화면이 아직 열리는 중일 수 있다.
        for _ in 0..<20 where webView.isLoading {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard !webView.isLoading, origin.trusts(webView.url) else { return nil }
        var all = arguments
        all["scheme"] = origin.scheme
        all["host"] = origin.host
        all["port"] = origin.port
        all["pagePath"] = origin.path
        let value: Any? = await withCheckedContinuation { continuation in
            var finished = false
            func finish(_ value: Any?) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.requestTimeout) { finish(nil) }
            webView.callAsyncJavaScript(script, arguments: all, in: nil, in: Self.world) { result in
                finish(try? result.get())
            }
        }
        guard origin.trusts(webView.url) else { return nil }
        return value
    }
}
