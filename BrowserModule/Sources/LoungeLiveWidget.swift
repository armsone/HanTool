import SwiftUI
import Combine
import AppKit
import WebKit
import UniformTypeIdentifiers

/// 라이브위젯: 웹페이지의 선택한 영역을 이 Mac 에만 저장해 두고 라운지 본문의 정한 자리에 살아 있는 웹뷰로 보인다.
/// 저장하는 것은 영역·배치 정보와 세션·인증 값을 덜어낸 주소뿐이다. 라운지 서버·동기화에는 보내지 않는다.
struct LiveWidget: Codable, Identifiable, Equatable {
    var id = UUID()
    var url: String
    var title: String
    /// 고정할 때의 웹뷰 크기(point)와 페이지 확대 비율: 같은 배치를 다시 만든다.
    var viewportWidth: Double
    var viewportHeight: Double
    var pageZoom: Double
    /// 이하 CSS px. 선택 영역의 문서 좌표와 그때의 스크롤 위치.
    var documentX: Double
    var documentY: Double
    var width: Double
    var height: Double
    var scrollX: Double
    var scrollY: Double
    /// 선택 영역을 감싸던 요소의 CSS selector 와 그 요소 왼쪽 위로부터의 거리.
    var anchor: String?
    var anchorDX: Double
    var anchorDY: Double
    /// 1.47 까지의 좌표 배치. 새 자리로 옮길 때 읽기만 하며 기록은 그대로 보존한다.
    var placement: LiveWidgetPlacement? = nil
    /// 라운지 본문 흐름 안의 자리와 크기. 없으면 기본 자리(날씨·플레이어 아래)에 기본 크기로 둔다.
    /// 같은 자리 안의 순서는 저장 배열의 순서다.
    var dock: LiveWidgetDock? = nil
    /// 라운지 색상 맞춤 여부. nil(기존·신규 기본값)이면 켬.
    var matchLoungeColors: Bool? = nil

    var matchesLoungeColors: Bool { matchLoungeColors ?? true }

    /// 열 때 쓰는 주소: 이전에 저장한 기록의 경로에 남은 `;…SESSIONID=…` 같은 지난 세션 값만 덜어낸다.
    /// 그 밖의 경로 매개변수·질의·조각과 저장 파일은 그대로다.
    var pageAddress: String {
        guard var parts = URLComponents(string: url) else { return url }
        var removed = false
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map { segment -> String in
            let pieces = String(segment).replacingOccurrences(of: "%3B", with: ";", options: .caseInsensitive)
                .split(separator: ";", omittingEmptySubsequences: false)
            let kept = pieces.dropFirst().filter { !Self.isSessionParameter($0) }
            guard kept.count != pieces.count - 1 else { return String(segment) }
            removed = true
            return ([pieces[0]] + kept).joined(separator: ";")
        }
        guard removed else { return url }
        parts.percentEncodedPath = segments.joined(separator: "/")
        return parts.string ?? url
    }

    static func isSessionParameter(_ pair: Substring) -> Bool {
        let raw = String(pair.prefix { $0 != "=" })
        let name = (raw.removingPercentEncoding ?? raw).lowercased().filter { $0 != "_" && $0 != "-" && $0 != "." }
        return name.hasSuffix("sessionid") || name.hasSuffix("sessid") || name == "sid"
    }

    /// 모르는 자리 이름은 파일에 그대로 두고 기본 자리에 보인다.
    var slot: LiveWidgetSlot { dock.flatMap { LiveWidgetSlot(rawValue: $0.slot) } ?? .belowWeather }

    /// 좌표 배치만 있는 기록에 가장 가까운 자리를 정하고, 위에서 아래 순서를 지킨다.
    static func docked(_ widgets: [LiveWidget]) -> [LiveWidget] {
        func key(_ item: (offset: Int, element: LiveWidget)) -> (Int, Double, Double, Int) {
            guard item.element.dock == nil, let old = item.element.placement else { return (0, 0, 0, item.offset) }
            return (1, old.y, old.x, item.offset)
        }
        return widgets.enumerated().sorted { key($0) < key($1) }.map { item in
            var widget = item.element
            if widget.dock == nil, let old = widget.placement {
                widget.dock = LiveWidgetDock(slot: LiveWidgetSlot.nearest(old).rawValue, width: old.width)
            }
            return widget
        }
    }
}

/// 1.47 까지의 좌표 배치 값(이전 기록 호환용).
struct LiveWidgetPlacement: Codable, Equatable {
    var x: Double
    var y: Double
    /// 라운지 본문 폭에 대한 카드 폭의 비율.
    var width: Double
    var order: Int
}

struct LiveWidgetDock: Codable, Equatable {
    /// `LiveWidgetSlot` 의 이름.
    var slot: String
    /// 라운지 본문 폭에 대한 카드 폭의 비율. 없으면 선택 영역에 맞춘 기본 크기.
    var width: Double?
    /// 자리 폭을 나누는 수(1 = 전체, 2 = ½ …). 있으면 `width` 대신 쓴다. 이전 기록에는 없다.
    var span: Int? = nil
    /// 자동 정렬한 카드. 있으면 `span`·`width` 대신 지금 자리 폭으로 줄을 계산한다.
    var auto: Bool? = nil
}

/// 라운지 본문 흐름 안에서 위젯 카드를 끼워 넣는 자리.
enum LiveWidgetSlot: String, CaseIterable, Identifiable {
    case readerTop, readerBottom, sideTop, belowWeather, belowFavorites, sideBottom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readerTop: return "모아보기 위"
        case .readerBottom: return "모아보기 아래"
        case .sideTop: return "날씨·플레이어 위"
        case .belowWeather: return "날씨·플레이어 아래"
        case .belowFavorites: return "즐겨찾기 아래"
        case .sideBottom: return "지금 한마디 아래"
        }
    }

    /// 좌표 배치의 카드 가운데가 모아보기 쪽(기본 폭 비율)이면 왼쪽, 아니면 오른쪽의 같은 높이 자리.
    static func nearest(_ old: LiveWidgetPlacement) -> LiveWidgetSlot {
        let center = old.x * (1 - old.width) + old.width / 2
        if center < 0.58 { return old.y < 0.5 ? .readerTop : .readerBottom }
        switch old.y {
        case ..<0.25: return .sideTop
        case ..<0.5: return .belowWeather
        case ..<0.75: return .belowFavorites
        default: return .sideBottom
        }
    }
}

/// 라운지에서 라이브위젯을 보일지(이 Mac 에만 저장). 이전의 다른 보기 방식 값은 ‘보이기’가 된다.
enum LiveWidgetDisplay: String {
    case shown, hidden
    static let defaultsKey = "lounge.liveWidgetDisplay"
}

struct LiveWidgetError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - 저장

@MainActor
final class LiveWidgetStore: ObservableObject {
    static let shared = LiveWidgetStore(
        directory: AppConfiguration.production().storeDirectory.appendingPathComponent("LiveWidgets", isDirectory: true))

    /// 만지지 않은 카드가 화면에 있는 동안의 자동 갱신 간격.
    static let autoRefreshInterval: TimeInterval = 60

    @Published private(set) var widgets: [LiveWidget] = []
    @Published private(set) var storageProblem: String?

    private let fileURL: URL
    /// 읽지 못한 저장 파일은 덮어쓰지 않는다.
    private var writable = true
    /// 카드의 살아 있는 웹뷰(메모리에만 둔다). 화면을 다시 그리거나 라운지를 닫아도 같은 것을 다시 붙인다.
    private var sessions: [UUID: LiveWidgetSession] = [:]

    init(directory: URL) {
        fileURL = directory.appendingPathComponent("widgets.json", isDirectory: false)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            widgets = LiveWidget.docked(try JSONDecoder().decode([LiveWidget].self, from: Data(contentsOf: fileURL)))
        } catch {
            writable = false
            storageProblem = "저장된 라이브위젯을 읽지 못했습니다. 기존 파일은 그대로 두었습니다."
        }
    }

    func add(_ widget: LiveWidget) throws {
        try save(widgets + [widget])
    }

    func remove(_ id: UUID) {
        do {
            try save(widgets.filter { $0.id != id })
            sessions.removeValue(forKey: id)?.reset()
            storageProblem = nil
        } catch {
            storageProblem = "라이브위젯을 삭제하지 못했습니다: \(error.localizedDescription)"
        }
    }

    /// 가져올 영역만 바꾼다. 번호·주소·제목·자리·순서·크기는 그대로이고, 그 카드의 웹뷰만 새 좌표로 다시 만든다.
    /// `keptWidth`: 기본 크기였던 카드가 새 영역 때문에 폭이 달라지지 않게 남기는 지금 폭(본문 폭 비율).
    func replaceRegion(_ id: UUID, with source: LiveWidget, keptWidth: Double? = nil) throws {
        guard let index = widgets.firstIndex(where: { $0.id == id }) else {
            throw LiveWidgetError("편집하던 라이브위젯이 이미 삭제되었습니다.")
        }
        var next = widgets
        next[index].viewportWidth = source.viewportWidth
        next[index].viewportHeight = source.viewportHeight
        next[index].pageZoom = source.pageZoom
        next[index].documentX = source.documentX
        next[index].documentY = source.documentY
        next[index].width = source.width
        next[index].height = source.height
        next[index].scrollX = source.scrollX
        next[index].scrollY = source.scrollY
        next[index].anchor = source.anchor
        next[index].anchorDX = source.anchorDX
        next[index].anchorDY = source.anchorDY
        let dock = next[index].dock
        if let keptWidth, dock?.width == nil, dock?.span == nil, dock?.auto != true {
            next[index].dock = LiveWidgetDock(slot: dock?.slot ?? next[index].slot.rawValue, width: keptWidth)
        }
        try save(next)
        sessions.removeValue(forKey: id)?.retire()
        storageProblem = nil
    }

    func session(for widget: LiveWidget) -> LiveWidgetSession {
        if let session = sessions[widget.id] { return session }
        let session = LiveWidgetSession(widget: widget)
        sessions[widget.id] = session
        return session
    }

    func scheduleReclaimIfNeeded(for id: UUID) {
        sessions[id]?.scheduleReclaimIfNeeded()
    }

    func widgets(in slot: LiveWidgetSlot) -> [LiveWidget] {
        widgets.filter { $0.slot == slot }
    }

    /// `target` 카드 앞에 넣는다. 없으면 그 자리의 맨 뒤.
    func move(_ id: UUID, to slot: LiveWidgetSlot, before target: UUID? = nil) {
        guard target != id, let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        var next = widgets
        var widget = next.remove(at: index)
        var dock = widget.dock ?? LiveWidgetDock(slot: slot.rawValue, width: nil)
        dock.slot = slot.rawValue
        widget.dock = dock
        if let at = next.firstIndex(where: { $0.id == target && $0.slot == slot }) {
            next.insert(widget, at: at)
        } else {
            next.append(widget)
        }
        saveLayout(next)
    }

    /// 같은 자리 안에서 한 칸 위(-1)·아래(1)로 바꾼다.
    func shift(_ id: UUID, by offset: Int) {
        guard let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        let peers = widgets(in: widgets[index].slot)
        guard let position = peers.firstIndex(where: { $0.id == id }), peers.indices.contains(position + offset),
              let other = widgets.firstIndex(where: { $0.id == peers[position + offset].id }) else { return }
        var next = widgets
        next.swapAt(index, other)
        saveLayout(next)
    }

    /// 직접 정한 크기. `span` 은 한 줄에 나눠 놓는 수(1·2·3·4)이며 창 폭에 따라 다시 계산한다.
    /// 같은 자리의 자동 정렬 카드는 지금 모양(`frozen`)으로 굳혀 한 장을 바꿔도 나머지가 움직이지 않게 한다.
    /// `partners` 는 같은 줄의 다른 카드들을 함께 나눈 폭으로 바꿀 때 쓴다(한 번에 저장).
    func setSize(_ id: UUID, width: Double?, span: Int? = nil, freezing frozen: [UUID: Int] = [:],
                 partners: [(id: UUID, width: Double)] = []) {
        guard let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        var next = widgets
        for other in next.indices where next[other].dock?.auto == true {
            if let share = frozen[next[other].id] {
                next[other].dock?.auto = nil
                next[other].dock?.span = share
            }
        }
        next[index].dock = LiveWidgetDock(slot: next[index].dock?.slot ?? next[index].slot.rawValue,
                                          width: width, span: span)
        for partner in partners {
            guard let other = next.firstIndex(where: { $0.id == partner.id }) else { continue }
            next[other].dock = LiveWidgetDock(slot: next[other].dock?.slot ?? next[other].slot.rawValue,
                                              width: partner.width, span: span)
        }
        saveLayout(next)
    }

    /// 자리와 순서는 그대로 두고 모든 카드를 자리 폭에 맞는 줄로 정렬한다. 줄은 보일 때마다 지금 폭으로 계산한다.
    func autoArrange() {
        var next = widgets
        for index in next.indices {
            var dock = next[index].dock ?? LiveWidgetDock(slot: next[index].slot.rawValue, width: nil)
            dock.auto = true
            dock.span = nil
            next[index].dock = dock
        }
        saveLayout(next)
    }

    /// 모든 카드를 기본 자리·기본 크기로 되돌린다. 자리를 명시해 이전 좌표로 다시 옮겨지지 않게 한다.
    func resetLayout() {
        var next = widgets
        for index in next.indices {
            next[index].dock = LiveWidgetDock(slot: LiveWidgetSlot.belowWeather.rawValue, width: nil)
        }
        saveLayout(next)
    }

    func setMatchLoungeColors(_ id: UUID, enabled: Bool) {
        guard let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        var next = widgets
        next[index].matchLoungeColors = enabled
        saveLayout(next)
    }

    private func saveLayout(_ next: [LiveWidget]) {
        guard next != widgets else { return }
        do {
            try save(next)
            storageProblem = nil
        } catch {
            storageProblem = "라이브위젯 배치를 저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    private func save(_ next: [LiveWidget]) throws {
        guard writable else { throw LiveWidgetError("기존 라이브위젯 저장 파일을 읽지 못해 변경하지 않았습니다.") }
        let manager = FileManager.default
        try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: fileURL, options: .atomic)
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        widgets = next
    }
}

// MARK: - 고정할 때의 측정과 위치 맞춤

private final class LiveWidgetOnce<Value>: @unchecked Sendable {
    private var continuation: CheckedContinuation<Value?, Never>?
    init(_ continuation: CheckedContinuation<Value?, Never>) { self.continuation = continuation }
    func resume(_ value: Value?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
enum LiveWidgetRenderer {
    /// 페이지의 JavaScript 이름 공간과 분리된 세계. 값은 모두 callAsyncJavaScript 인자로만 넘긴다.
    private static let world = WKContentWorld.world(name: "HanLiveWidget")

    // MARK: 고정

    /// 고정할 수 없는 페이지면 이유를 돌려준다.
    static func pinProblem(model: LoginBrowserModel, webView: WKWebView) -> String? {
        guard webView.configuration.websiteDataStore.isPersistent else {
            return "비공개 세션의 페이지는 라이브위젯으로 저장하지 않습니다."
        }
        guard let raw = model.currentURL?.absoluteString, BrowserPreferences.validateWebURL(raw) != nil else {
            return "일반 웹페이지(http·https)에서만 라이브위젯을 만들 수 있습니다."
        }
        guard BrowserSessionStore.widgetURL(raw) != nil else {
            return "주소 경로 자체가 일회용 토큰이나 카드 번호여서 이 주소는 저장할 수 없습니다."
        }
        guard !model.isLoading else { return "페이지를 다 불러온 뒤 라이브위젯을 만들어 주세요." }
        guard abs(webView.magnification - 1) < 0.01 else { return "손가락 확대를 원래 크기로 되돌린 뒤 다시 선택해 주세요." }
        return nil
    }

    private static let measureScript = """
    const x = px / zoom, y = py / zoom, width = pw / zoom, height = ph / zoom;
    const root = document.documentElement, body = document.body;
    const hit = document.elementFromPoint(x + width / 2, y + height / 2);
    const usable = (node) => node && node !== body && node !== root;
    let element = hit;
    while (usable(element)) {
        const r = element.getBoundingClientRect();
        if (r.left <= x + 2 && r.top <= y + 2 && r.right >= x + width - 2 && r.bottom >= y + height - 2) break;
        element = element.parentElement;
    }
    if (!usable(element)) element = usable(hit) ? hit : null;
    let selector = '', dx = 0, dy = 0;
    if (element) {
        const parts = [];
        let node = element;
        while (node) {
            if (node === root) { parts.unshift(':root'); break; }
            if (node.id) {
                const byID = '#' + CSS.escape(node.id);
                if (document.querySelectorAll(byID).length === 1) { parts.unshift(byID); break; }
            }
            let index = 1, sibling = node;
            while ((sibling = sibling.previousElementSibling)) if (sibling.localName === node.localName) index++;
            parts.unshift(CSS.escape(node.localName) + ':nth-of-type(' + index + ')');
            node = node.parentElement;
        }
        const path = parts.join(' > ');
        if (path.length <= 1000 && document.querySelector(path) === element) {
            const r = element.getBoundingClientRect();
            selector = path; dx = x - r.left; dy = y - r.top;
        }
    }
    return { x: x, y: y, width: width, height: height, scrollX: window.scrollX, scrollY: window.scrollY,
             selector: selector, dx: dx, dy: dy };
    """

    /// `rect` 는 웹뷰 좌표(point, 왼쪽 위 기준).
    static func measure(webView: WKWebView, rect: NSRect, url: String, title: String) async throws -> LiveWidget {
        let size = webView.bounds.size
        let zoom = max(0.1, Double(webView.pageZoom))
        let value = await evaluate(webView, measureScript, arguments: [
            "px": Double(rect.minX), "py": Double(rect.minY), "pw": Double(rect.width), "ph": Double(rect.height), "zoom": zoom
        ])
        guard let value, let x = number(value["x"]), let y = number(value["y"]),
              let width = number(value["width"]), let height = number(value["height"]),
              let scrollX = number(value["scrollX"]), let scrollY = number(value["scrollY"]) else {
            throw LiveWidgetError("선택한 위치를 읽지 못했습니다. 페이지를 새로 고친 뒤 다시 시도해 주세요.")
        }
        let selector = value["selector"] as? String
        return LiveWidget(url: url, title: title,
                          viewportWidth: Double(size.width), viewportHeight: Double(size.height), pageZoom: zoom,
                          documentX: x + scrollX, documentY: y + scrollY, width: width, height: height,
                          scrollX: scrollX, scrollY: scrollY,
                          anchor: (selector?.isEmpty ?? true) ? nil : selector,
                          anchorDX: number(value["dx"]) ?? 0, anchorDY: number(value["dy"]) ?? 0)
    }

    // MARK: 위치 맞춤

    /// 지금 문서의 로그인 상태와 영역 안 용도 글자를 본다. 글자는 비교만 하고 돌려주거나 저장하지 않는다.
    private static let evidenceFunction = """
    const evidence = (purpose, left, top, width, height) => {
        const result = { authed: false, inPage: false, inRegion: false, prompt: false };
        if (!purpose || !document.body) return result;
        const squash = (text) => (text || '').replace(/\\s+/g, '').toLowerCase();
        const visible = (node) => node.getClientRects().length > 0 && getComputedStyle(node).visibility === 'visible';
        const all = (selector) => Array.from(document.querySelectorAll(selector)).filter(visible);
        const buttons = all('input[type=button], input[type=submit]');
        const labels = all('[aria-label], [title], img[alt]')
            .map((node) => node.getAttribute('aria-label') || node.getAttribute('title') || node.getAttribute('alt'));
        const page = squash([document.body.innerText, ...buttons.map((input) => input.value), ...labels].join('|'));
        result.authed = page.includes('로그아웃') || page.includes('logout');
        result.inPage = page.includes(purpose);
        result.prompt = !result.authed && buttons.concat(all('a, button, [role=button]')).some((node) =>
            [node.value, node.innerText].some((label) =>
                ['로그인', 'login', 'signin', '로그인|회원가입'].includes(squash(label))));
        const inside = (r) => r.width > 0 && r.height > 0 && r.left < left + width && r.right > left
            && r.top < top + height && r.bottom > top;
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const range = document.createRange();
        let shown = '';
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
            const parent = node.parentElement;
            if (!parent || !node.data.trim() || getComputedStyle(parent).visibility !== 'visible') continue;
            range.selectNodeContents(node);
            if (inside(range.getBoundingClientRect())) shown += node.data;
        }
        shown += '|' + buttons.filter((input) => inside(input.getBoundingClientRect())).map((input) => input.value).join('|');
        result.inRegion = squash(shown).includes(purpose);
        return result;
    };

    """

    /// 로그인 뒤 주소가 달라질 수 있어, 다른 경로를 로그인 표시와 용도 글자로 확인하는 알려진 대시보드.
    /// 저장한 주소(HTTPS, `www.` 별칭 허용)로만 고르며, 그 밖의 주소에는 빈 값(주소가 같아야 한다).
    /// 주소가 같으면 고른 영역에 어떤 글자도 요구하지 않는다.
    static func dashboardPurpose(_ saved: URL) -> String {
        guard saved.scheme?.lowercased() == "https" else { return "" }
        switch (plainHost(saved), plainPath(saved)) {
        case ("unipost.co.kr", "portal/my-service"): return "결재대기"
        case ("workflow.unipost.co.kr", "unicloud/view/approval-dashboard"): return "결재하기"
        default: return ""
        }
    }

    /// 주소 모양이 로그인·SSO 화면인지. 저장한 화면과 다른 주소의 까닭을 고를 때만 쓴다.
    static func looksLikeLogin(_ url: URL) -> Bool {
        let host = url.host?.lowercased().split(separator: ".").first.map(String.init) ?? ""
        if ["sso", "login", "auth"].contains(host) { return true }
        return url.path.lowercased().split(separator: "/").contains { segment in
            let name = segment.prefix { $0 != "." && $0 != ";" }
            return name == "sso" || name.contains("login") || name.contains("signin")
        }
    }

    static let positionScript = evidenceFunction + """
    // 이번 확인이 시작할 때의 실제 위치. 끝에서 달라졌으면 아직 자리 잡지 않은 것이다.
    const startX = window.scrollX, startY = window.scrollY;
    const viewX = documentX - scrollX, viewY = documentY - scrollY;
    let element = null;
    if (selector) { try { element = document.querySelector(selector); } catch (_) {} }
    let found = false, hidden = false, left = 0, top = 0;
    if (element) {
        let r = element.getBoundingClientRect();
        // 아직 `display:none` 등으로 크기가 없는 요소는 나타날 때까지 기다린다.
        hidden = !(r.width > 0 && r.height > 0);
        if (!hidden) {
            found = true;
            // 영역이 화면 안에 다 들어오면 스크롤을 건드리지 않고 잰 위치를 그대로 쓴다.
            // 억지로 옮긴 스크롤은 웹뷰 배치를 바꿀 때 WebKit 이 다시 제한해 어긋날 수 있다.
            const shows = () => r.left + dx >= -0.5 && r.top + dy >= -0.5
                && r.left + dx + rw <= window.innerWidth + 0.5 && r.top + dy + rh <= window.innerHeight + 0.5;
            if (!shows()) {
                window.scrollTo({ left: scrollX, top: scrollY, behavior: 'instant' });
                r = element.getBoundingClientRect();
                if (!shows()) {
                    if (r.bottom <= 0 || r.top >= window.innerHeight || r.right <= 0 || r.left >= window.innerWidth) {
                        element.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
                        r = element.getBoundingClientRect();
                    }
                    window.scrollBy({ left: r.left + dx - viewX, top: r.top + dy - viewY, behavior: 'instant' });
                    r = element.getBoundingClientRect();
                }
            }
            left = r.left + dx; top = r.top + dy;
        }
    }
    if (!found) {
        window.scrollTo({ left: scrollX, top: scrollY, behavior: 'instant' });
        left = documentX - window.scrollX; top = documentY - window.scrollY;
    }
    const moved = Math.abs(window.scrollX - startX) > 0.5 || Math.abs(window.scrollY - startY) > 0.5;
    // 숨겨 둔 비밀번호 칸(visibility·화면 밖)은 로그인 화면으로 보지 않는다.
    const login = Array.from(document.querySelectorAll('input[type=password]')).some((input) => {
        const r = input.getBoundingClientRect();
        return r.width > 1 && r.height > 1 && getComputedStyle(input).visibility === 'visible'
            && r.right + window.scrollX > 0 && r.bottom + window.scrollY > 0;
    });
    // 자리로만 만든 selector 가 밀려 용도 글자가 벗어났으면, 저장한 좌표에 그 글자가 있을 때만 좌표를 쓴다.
    let proof = evidence(purpose, left, top, rw, rh);
    let anchored = found;
    if (purpose && !proof.inRegion) {
        const x = documentX - window.scrollX, y = documentY - window.scrollY;
        const fallback = evidence(purpose, x, y, rw, rh);
        if (fallback.inRegion) { proof = fallback; left = x; top = y; anchored = false; }
    }
    // 영역 왼쪽 위의 바탕색(가장 가까운 불투명한 조상). 없으면 보내지 않는다.
    let background = null;
    for (let node = document.elementFromPoint(left + 1, top + 1); node && !background; node = node.parentElement) {
        const parts = getComputedStyle(node).backgroundColor.match(/^rgba?\\(([^)]+)\\)$/);
        const color = parts && parts[1].split(',').map(Number);
        if (color && (color.length < 4 || color[3] > 0.5)) background = color.slice(0, 3);
    }
    return { background: background, authed: proof.authed, inPage: proof.inPage, inRegion: proof.inRegion,
             prompt: proof.prompt,
             found: found, hidden: hidden, anchored: anchored, login: login, left: left, top: top, viewWidth: window.innerWidth, viewHeight: window.innerHeight,
             scrollX: window.scrollX, scrollY: window.scrollY, moved: moved,
             pageHeight: document.documentElement.scrollHeight, complete: document.readyState === 'complete',
             parsed: document.readyState !== 'loading' };
    """

    /// 스크롤 없이 영역의 지금 위치만 읽는다. 요소를 따르지 않는 배치는 저장한 문서 좌표를 쓴다.
    static let readScript = """
    let left = documentX - window.scrollX, top = documentY - window.scrollY;
    if (anchored) {
        let element = null;
        try { element = document.querySelector(selector); } catch (_) {}
        const r = element && element.getBoundingClientRect();
        if (!r || !(r.width > 0 && r.height > 0)) return null;
        left = r.left + dx; top = r.top + dy;
    }
    return { left: left, top: top, viewWidth: window.innerWidth, viewHeight: window.innerHeight,
             scrollX: window.scrollX, scrollY: window.scrollY };
    """

    /// 같은 화면인지: 호스트와 경로(`;세션` 매개변수 제외)만 본다.
    static func isSamePage(_ saved: URL, _ other: URL) -> Bool {
        plainHost(saved) == plainHost(other) && plainPath(saved) == plainPath(other)
    }

    /// 저장한 주소의 뜻 있는 질의와 `#/`·`#!` 화면 경로가 지금 주소에도 있는지. 지금 주소에 더 붙은 값은 괜찮다.
    static func keepsRoute(_ saved: URL, _ other: URL) -> Bool {
        func query(_ url: URL) -> Set<URLQueryItem> {
            Set((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).filter { item in
                let name = item.name.lowercased()
                return !["_", "ts", "timestamp", "nocache"].contains(name) && !name.hasPrefix("utm_")
                    && !LiveWidget.isSessionParameter(Substring(item.name))
            })
        }
        guard query(saved).isSubset(of: query(other)) else { return false }
        guard let route = saved.fragment, route.hasPrefix("/") || route.hasPrefix("!") else { return true }
        return other.fragment.map { $0.prefix { $0 != "?" } == route.prefix { $0 != "?" } } ?? false
    }

    private static func plainHost(_ url: URL) -> String {
        let name = url.host?.lowercased() ?? ""
        return name.hasPrefix("www.") ? String(name.dropFirst(4)) : name
    }

    private static func plainPath(_ url: URL) -> String {
        url.path.split(separator: "/").map { String($0.prefix { $0 != ";" }) }.joined(separator: "/")
    }

    /// 두 주소가 같은 HTTPS 서비스(`www.` 별칭 포함)인지. 경로가 다른 화면을 내용으로 인정할 때의 전제다.
    static func isSameSecureOrigin(_ saved: URL, _ other: URL) -> Bool {
        saved.scheme?.lowercased() == "https" && other.scheme?.lowercased() == "https"
            && saved.host != nil && plainHost(saved) == plainHost(other)
            && (saved.port ?? 443) == (other.port ?? 443)
    }

    /// 지금 배치가 화면에 그려질 때까지 기다린다(최대 1초).
    static func presented(_ webView: WKWebView) async {
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        configuration.afterScreenUpdates = true
        let _: Bool? = await bounded(1) { done in
            webView.takeSnapshot(with: configuration) { _, _ in done(true) }
        }
    }

    // MARK: 도우미

    /// 응답이 오지 않는 WebKit 호출에 기다리는 한도를 둔다.
    static func bounded<Value>(_ seconds: Double,
                               _ start: @escaping (@escaping (Value?) -> Void) -> Void) async -> Value? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            let once = LiveWidgetOnce(continuation)
            start { once.resume($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { once.resume(nil) }
        }
    }

    static func evaluate(_ webView: WKWebView, _ body: String, arguments: [String: Any],
                         timeout: Double = 5) async -> [String: Any]? {
        await bounded(timeout) { done in
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
                if case .success(let value) = result { done(value as? [String: Any]) } else { done(nil) }
            }
        }
    }

    static func number(_ value: Any?) -> Double? {
        guard let result = (value as? NSNumber)?.doubleValue, result.isFinite else { return nil }
        return result
    }
}

// MARK: - 로그인 뒤 저장한 주소로 돌아가기

/// ‘원본 열기’로 연 탭이 로그인 화면을 거쳐 첫 화면으로 보내지면, 저장한 주소를 GET 으로 한 번만 다시 연다.
/// 양식은 다시 보내지 않고, 입력 값은 읽지 않는다. 한 번 열었거나 10분이 지나면 끝난다.
@MainActor
private enum LiveWidgetLoginReturn {
    private static let stateScript = """
    const shown = (node) => {
        if (!node || node.getClientRects().length === 0) return false;
        const st = getComputedStyle(node);
        if (st.visibility !== 'visible' || st.display === 'none' || st.opacity === '0' || st.pointerEvents === 'none') return false;
        const r = node.getBoundingClientRect();
        return r.width >= 2 && r.height >= 2;
    };
    const squash = (text) => (text || '').replace(/\\s+/g, '').toLowerCase();
    const bodyText = squash(document.body ? document.body.innerText : '');
    const hasLoginForm = Array.from(document.querySelectorAll('input[type=password]')).some(shown);
    const controls = Array.from(document.querySelectorAll('a, button, [role=button], input[type=button], input[type=submit]')).filter(shown);
    const labelsOf = (node) => [
        node.value || node.innerText || node.textContent || '',
        node.getAttribute('aria-label') || '',
        node.getAttribute('title') || ''
    ].map(squash);
    const hasPrompt = controls.some((node) =>
        labelsOf(node).some((t) => ['로그인', 'login', 'signin', '로그인|회원가입'].includes(t)));
    const hasChallenge = (() => {
        const pathAndQuery = (location.pathname || '') + ' ' + (location.search || '') + ' ' + (location.hash || '');
        if (/(?:^|[\\/_\\-?&=#])(mfa|2fa|two[-_]?factor|otp|totp|captcha|turnstile|recaptcha|hcaptcha|challenge|verify[-_]?device)(?:$|[\\/_\\-?&=])/i.test(pathAndQuery)) {
            return true;
        }
        for (const inp of document.querySelectorAll('input')) {
            if (inp.disabled || inp.readOnly || !shown(inp)) continue;
            const t = (inp.getAttribute('type') || inp.type || 'text').toLowerCase();
            if (['hidden', 'submit', 'button', 'reset', 'checkbox', 'radio'].includes(t)) continue;
            const ac = (inp.getAttribute('autocomplete') || '').toLowerCase();
            if (ac.split(/\\s+/).includes('one-time-code')) return true;
            const meta = [inp.name || '', inp.id || '', inp.getAttribute('placeholder') || '', inp.getAttribute('aria-label') || ''].join(' ').toLowerCase();
            if (/(?:^|[^a-z])(otp|totp|mfa|2fa|captcha)(?:$|[^a-z])|auth.?code|verif.*code|보안문자|자동입력|인증번호|인증코드|확인코드/i.test(meta)) {
                return true;
            }
        }
        for (const fr of document.querySelectorAll('iframe')) {
            if (!shown(fr)) continue;
            const src = (fr.getAttribute('src') || '').toLowerCase();
            if (/recaptcha|hcaptcha|turnstile|challenges\\.cloudflare|arkoselabs|captcha/.test(src)) {
                const r = fr.getBoundingClientRect();
                if (r.width >= 20 && r.height >= 20) return true;
            }
        }
        for (const wg of document.querySelectorAll('.g-recaptcha, .h-captcha, .cf-turnstile, altcha-widget, [data-sitekey], img[src*="captcha" i], img[id*="captcha" i], img[class*="captcha" i], canvas[id*="captcha" i]')) {
            if (!shown(wg)) continue;
            const r = wg.getBoundingClientRect();
            if (r.width >= 20 && r.height >= 20) return true;
        }
        return false;
    })();
    const isLogoutLabel = (t) => ['로그아웃', 'logout', 'signout', 'logoff'].includes(t);
    const logoutControl = controls.some((node) => labelsOf(node).some(isLogoutLabel))
        || Array.from(document.querySelectorAll('[aria-label], [title], img[alt]')).filter(shown).some((node) =>
            [node.getAttribute('aria-label') || '', node.getAttribute('title') || '', node.getAttribute('alt') || ''].map(squash).some(isLogoutLabel));
    const cleanedBody = bodyText.replace(/로그아웃되었|로그아웃됐|로그아웃했|로그아웃완료|loggedout/g, '');
    const hasLogoutEvidence = logoutControl || cleanedBody.includes('로그아웃') || cleanedBody.includes('logout');
    const authed = !hasLoginForm && !hasPrompt && !hasChallenge && hasLogoutEvidence;
    let signInLink = null;
    if (findSignInLink && !hasLoginForm && !hasChallenge && !authed) {
        const baseTarget = (document.querySelector('base[target]')?.getAttribute('target') || '').trim().toLowerCase();
        const currentBase = location.href.split('#')[0];
        const anchors = Array.from(document.querySelectorAll('a[href]')).filter(shown);
        const primaryLinks = [];
        const otherSignInURLs = new Set();
        let invalid = false;
        for (const a of anchors) {
            const labels = labelsOf(a);
            const isPrimary = labels.includes('로그인|회원가입');
            const isOther = !isPrimary && labels.some((t) => ['로그인', 'login', 'signin'].includes(t));
            if (!isPrimary && !isOther) continue;
            if (a.hasAttribute('download') || a.getAttribute('aria-disabled') === 'true' ||
                a.hasAttribute('data-method') || a.hasAttribute('data-remote') ||
                a.hasAttribute('data-turbo-method') || a.hasAttribute('hx-get') || a.hasAttribute('hx-post')) {
                invalid = true;
                break;
            }
            const targetAttr = (a.getAttribute('target') || baseTarget).trim().toLowerCase();
            if (!['', '_self', '_top', '_parent'].includes(targetAttr)) {
                invalid = true;
                break;
            }
            let resolved;
            try { resolved = new URL(a.getAttribute('href'), document.baseURI); } catch (_) { invalid = true; break; }
            if (resolved.protocol !== 'https:' || resolved.origin !== location.origin ||
                resolved.username !== '' || resolved.password !== '' ||
                (resolved.port !== '' && resolved.port !== '443') ||
                resolved.href.split('#')[0] === currentBase) {
                invalid = true;
                break;
            }
            if (isPrimary) {
                primaryLinks.push(resolved.href);
            } else {
                otherSignInURLs.add(resolved.href);
            }
        }
        const uniquePrimary = Array.from(new Set(primaryLinks));
        if (!invalid && uniquePrimary.length === 1 &&
            (otherSignInURLs.size === 0 || (otherSignInURLs.size === 1 && otherSignInURLs.has(uniquePrimary[0])))) {
            signInLink = uniquePrimary[0];
        }
    }
    return { login: hasLoginForm, prompt: hasPrompt, challenge: hasChallenge, authed: authed,
             signInLink: signInLink, complete: document.readyState === 'complete' };
    """

    static func watch(_ tab: LoginBrowserModel, target: URL, appModel: AppModel,
                      sourceSession: LiveWidgetSession? = nil, forLogin: Bool = false) {
        guard target.scheme?.lowercased() == "https" else { return }
        let isUnipostDashboard = !LiveWidgetRenderer.dashboardPurpose(target).isEmpty
        let isUnipostCard = isUnipostDashboard || isUnipostFamily(target)
        Task { @MainActor [weak tab, weak appModel, weak sourceSession] in
            let deadline = Date().addingTimeInterval(600)
            var sawLogin = false
            var followedSignInLink = false
            var navigatedToTarget = false
            var settledURL: URL?
            var settledChecks = 0
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let tab, let appModel, appModel.tabs.contains(where: { $0 === tab }) else { return }
                guard let webView = tab.webView, !webView.isLoading, let url = webView.url else { continue }
                let checkSignInLink = forLogin && isUnipostCard && !followedSignInLink && !sawLogin
                    && isUnipostFamily(url) && isHome(url, of: target, isUnipostDashboard: true)
                guard let state = await LiveWidgetRenderer.evaluate(webView, stateScript,
                                                                    arguments: ["findSignInLink": checkSignInLink]),
                      (state["complete"] as? Bool) == true, webView.url == url else { continue }

                let hasLogin = (state["login"] as? Bool) == true
                let hasChallenge = (state["challenge"] as? Bool) == true
                let isLogout = LoginBrowserModel.looksLikeLogoutURL(url)
                let isChallengeURL = LoginBrowserModel.looksLikeAuthChallengeURL(url)
                let authed = (state["authed"] as? Bool) == true && !isLogout && !isChallengeURL

                if hasLogin || LiveWidgetRenderer.looksLikeLogin(url) {
                    sawLogin = true
                    settledURL = nil
                    settledChecks = 0
                    continue
                }
                if hasChallenge || isChallengeURL || isLogout {
                    settledURL = nil
                    settledChecks = 0
                    continue
                }
                if !forLogin {
                    guard sawLogin else { continue }
                    if LiveWidgetRenderer.isSamePage(target, url), LiveWidgetRenderer.keepsRoute(target, url) {
                        settledChecks = url == settledURL ? settledChecks + 1 : 1
                        settledURL = url
                        guard settledChecks >= 2,
                              isFocusedCurrentTab(tab, webView: webView, appModel: appModel) else { continue }
                        if authed, state["prompt"] as? Bool != true, isUnipostDashboard, isUnipostFamily(url) {
                            LiveWidgetSession.wakeParkedUnipostLogins(appModel: appModel)
                        }
                        return
                    }
                    settledChecks = url == settledURL ? settledChecks + 1 : 1
                    settledURL = url
                    if isHome(url, of: target, isUnipostDashboard: isUnipostDashboard) {
                        // 늦게 그려지는 로그인 칸을 놓치지 않게 같은 첫 화면이 몇 초 이어질 때만 옮긴다.
                        guard settledChecks >= 5,
                              isFocusedCurrentTab(tab, webView: webView, appModel: appModel) else { continue }
                        if authed, state["prompt"] as? Bool != true, isUnipostDashboard, isUnipostFamily(url) {
                            LiveWidgetSession.wakeParkedUnipostLogins(appModel: appModel)
                        }
                        webView.load(URLRequest(url: target))
                        return
                    }
                    // 로그인 뒤 다른 화면에 머무르면 그만둔다. 나중에 첫 화면으로 가는 이동은 가로채지 않는다.
                    // 추가 인증 화면을 거칠 수 있어 첫 화면보다 오래 기다린다.
                    if LiveWidgetRenderer.isSameSecureOrigin(target, url), settledChecks >= 20 { return }
                    continue
                }

                if checkSignInLink, !authed,
                   let signInRaw = state["signInLink"] as? String {
                    settledChecks = url == settledURL ? settledChecks + 1 : 1
                    settledURL = url
                    guard settledChecks >= 2,
                          isFocusedCurrentTab(tab, webView: webView, appModel: appModel),
                          SiteCredentialCapture.isCommittedDocument(url, committedURL: tab.popupCommittedURL),
                          let pageOrigin = SiteCredentialStore.canonicalOrigin(for: url),
                          let signInURL = validatedSameOriginSignInURL(signInRaw, pageURL: url, pageOrigin: pageOrigin),
                          singleEnabledUnipostAccount(appModel: appModel, pageOrigin: pageOrigin) != nil else {
                        continue
                    }
                    followedSignInLink = true
                    settledURL = nil
                    settledChecks = 0
                    var request = URLRequest(url: signInURL)
                    request.httpMethod = "GET"
                    request.httpBody = nil
                    request.httpBodyStream = nil
                    webView.load(request)
                    continue
                }

                guard authed else {
                    settledURL = nil
                    settledChecks = 0
                    continue
                }
                settledChecks = url == settledURL ? settledChecks + 1 : 1
                settledURL = url
                if LiveWidgetRenderer.isSamePage(target, url), LiveWidgetRenderer.keepsRoute(target, url) {
                    guard settledChecks >= 2,
                          isFocusedCurrentTab(tab, webView: webView, appModel: appModel) else { continue }
                    finishLoginRestore(sourceSession, appModel: appModel, tabID: tab.tabID,
                                       wakesUnipost: isUnipostCard && isUnipostFamily(url))
                    return
                }
                if isHome(url, of: target, isUnipostDashboard: isUnipostDashboard) {
                    if !navigatedToTarget {
                        guard settledChecks >= 2,
                              isFocusedCurrentTab(tab, webView: webView, appModel: appModel) else { continue }
                        navigatedToTarget = true
                        settledURL = nil
                        settledChecks = 0
                        webView.load(URLRequest(url: target))
                        continue
                    } else if isUnipostDashboard {
                        guard settledChecks >= 2,
                              isFocusedCurrentTab(tab, webView: webView, appModel: appModel) else { continue }
                        finishLoginRestore(sourceSession, appModel: appModel, tabID: tab.tabID,
                                       wakesUnipost: isUnipostCard && isUnipostFamily(url))
                        return
                    }
                }
                if (LiveWidgetRenderer.isSameSecureOrigin(target, url) || (isUnipostDashboard && isUnipostFamily(url))),
                   settledChecks >= 20 {
                    return
                }
            }
        }
    }

    /// 로그인 복귀 새로 고침. 유니포스트 대시보드 전체 새로 고침이 원본 카드를 이미 포함하면 한 번만 다시 불러온다.
    private static func finishLoginRestore(_ source: LiveWidgetSession?, appModel: AppModel, tabID: UUID,
                                           wakesUnipost: Bool) {
        let refreshedAllUnipost = appModel.completeLoungeLoginRestore(tabID: tabID)
        if !(refreshedAllUnipost && source?.isUnipostDashboard == true) {
            source?.refresh()
        }
        // 표지가 없어도(refreshedAllUnipost == false) 확인된 로그인이면 멈춰 둔 유니포스트 카드를 깨운다. 이미 깨운 카드는 조건에서 빠진다.
        if wakesUnipost { LiveWidgetSession.wakeParkedUnipostLogins(appModel: appModel) }
    }

    private static func isFocusedCurrentTab(_ tab: LoginBrowserModel, webView: WKWebView, appModel: AppModel) -> Bool {
        guard appModel.selectedTab == .browser,
              appModel.browser === tab,
              !appModel.isLoungePresented,
              !appModel.isTabOverviewPresented,
              !tab.isShowingHome,
              !tab.isUnseenPreview,
              tab.webView === webView,
              let window = webView.window,
              window.isKeyWindow,
              window.isVisible,
              window.attachedSheet == nil,
              !(window.firstResponder is NSTextView) else {
            return false
        }
        return true
    }

    private static func singleEnabledUnipostAccount(appModel: AppModel, pageOrigin: String) -> SiteCredentialStore.OfferedAccount? {
        let info = SiteCredentialStore.unipostAutoLoginCandidate()
        guard info.enabled.count == 1, let only = info.enabled.first else { return nil }
        guard !appModel.isAutoLoginSuppressedByLogout(forPageOrigin: pageOrigin, storageOrigin: only.storageOrigin),
              !appModel.hasFailedAutoLogin(storageOrigin: only.storageOrigin, username: only.username) else {
            return nil
        }
        return only
    }

    private static func validatedSameOriginSignInURL(_ raw: String, pageURL: URL, pageOrigin: String) -> URL? {
        guard let url = URL(string: raw),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              SiteCredentialStore.canonicalOrigin(for: url) == pageOrigin,
              LoginBrowserModel.withoutFragment(url) != LoginBrowserModel.withoutFragment(pageURL),
              !LoginBrowserModel.looksLikeLogoutURL(url),
              !LoginBrowserModel.looksLikeAuthChallengeURL(url) else {
            return nil
        }
        return url
    }

    fileprivate static func isUnipostFamily(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return host == "unipost.co.kr" || host == "www.unipost.co.kr" || host == "workflow.unipost.co.kr"
    }

    /// 같은 서비스의 첫 화면(`/`, `/main`, `/home`, `/index.*`, 또는 유니포스트 포털)인지.
    private static func isHome(_ url: URL, of target: URL, isUnipostDashboard: Bool) -> Bool {
        let sameScope = LiveWidgetRenderer.isSameSecureOrigin(target, url) || (isUnipostDashboard && isUnipostFamily(url))
        guard sameScope,
              url.fragment.map({ ["", "/", "!/"].contains($0) }) ?? true else { return false }
        if isUnipostDashboard && LiveWidgetServiceEntry.isPortal(url) { return true }
        let trimmedPath = url.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if isUnipostDashboard && ["portal", "portal/main", "portal/home"].contains(trimmedPath) { return true }
        let name = url.path.split(separator: "/").last?.prefix { $0 != "." && $0 != ";" }.lowercased() ?? ""
        return ["", "main", "home", "index"].contains(name)
    }
}

// MARK: - 카드의 살아 있는 웹뷰

/// 카드 한 장의 웹뷰. 카드는 고정한 화면만 보이며, 다른 화면으로 가는 이동은 브라우저의 새 탭에서 연다.
/// 스스로 다시 보내는 요청은 저장한 주소의 GET 뿐이며, 만진 카드는 자동으로 갱신하지 않는다.
@MainActor
final class LiveWidgetSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    /// 고정한 화면을 보이지 않는 까닭.
    enum Problem: Equatable {
        case login, changed, unreadable
        case failed(String)

        var message: String {
            switch self {
            case .login: return "로그인이 필요합니다"
            case .changed: return "저장한 화면과 다른 페이지입니다"
            case .unreadable: return "화면을 확인하지 못했습니다"
            case .failed(let detail): return detail
            }
        }
    }

    struct Status {
        /// 값이 바뀌면 카드가 웹뷰를 다시 붙인다.
        var generation = 0
        var hasPage = false
        /// 고정한 화면이 아니거나 확인하지 못했다: 그 페이지(와 이전 값)를 카드에 보이지 않고 까닭과 다시 시도·원본 열기를 보인다.
        var problem: Problem?
        var isUnavailable: Bool { problem != nil }
        /// 고정한 영역을 둘러싼 페이지 바탕색.
        var surround: Color?
        /// 잠시 뒤 스스로 다시 확인한다.
        var isRetrying = false
        /// 보이지 못하는 카드를 뒤에서 다시 확인하는 중: 지난 판정과 단추를 그대로 둔다.
        var isQuietCheck = false
        /// 포털의 서비스 링크를 눌러 저장한 대시보드를 여는 중.
        var isEnteringService = false
        var isLoading = false
        var updatedAt: Date?
        var error: String?
        var warning: String?
        /// 새 탭으로 옮길 수 없어 막은 이동. 카드에서 원본 열기를 제안한다.
        var notice: String?
    }

    private static let all = NSHashTable<LiveWidgetSession>.weakObjects()
    private static let linkHandlerName = "hanLiveWidgetLink"
    private static let linkWorld = WKContentWorld.world(name: "HanLiveWidgetLink")
    private static let themeWorld = WKContentWorld.world(name: "HanLiveWidgetTheme")

    private static let themeScript = """
    const STYLE_ID = 'han-live-widget-theme';
    const ATTR = 'data-han-lw-theme';
    const BG_ATTR = 'data-han-lw-bg';
    const root = document.documentElement;
    if (!root) return;
    const gen = (window.__hanLWThemeGen = (window.__hanLWThemeGen || 0) + 1);
    if (window.__hanLWThemeRaf) {
        cancelAnimationFrame(window.__hanLWThemeRaf);
        window.__hanLWThemeRaf = 0;
    }
    if (window.__hanLWThemeObserver) {
        window.__hanLWThemeObserver.disconnect();
        window.__hanLWThemeObserver = null;
    }
    if (!enabled || window.hanLiveWidgetThemeOff) {
        root.removeAttribute(ATTR);
        const existing = document.getElementById(STYLE_ID);
        if (existing) existing.remove();
        for (const el of document.querySelectorAll('[' + BG_ATTR + ']')) {
            el.removeAttribute(BG_ATTR);
        }
        for (const key of ['card', 'surface', 'surface2', 'text', 'text2', 'muted', 'accent', 'on-accent', 'border']) {
            root.style.removeProperty('--han-lw-' + key);
        }
        return;
    }
    const mode = isDark ? 'dark' : 'light';
    const css = `
    :root[${ATTR}] {
        color-scheme: ${mode} !important;
    }
    :root[${ATTR}],
    :root[${ATTR}] body {
        background-color: var(--han-lw-card) !important;
        color: var(--han-lw-text) !important;
    }
    :root[${ATTR}] :where(div, section, article, main, aside, header, footer, nav, ul, ol, li, dl, dt, dd, table, thead, tbody, tfoot, tr, th, td, form, fieldset, blockquote, pre, figure, figcaption, p, span, h1, h2, h3, h4, h5, h6, label, strong, b, em, i, small, time, address) {
        color: var(--han-lw-text) !important;
        border-color: var(--han-lw-border) !important;
    }
    :root[${ATTR}] [${BG_ATTR}="card"] {
        background-color: var(--han-lw-card) !important;
    }
    :root[${ATTR}] :where(thead, th, pre, code, blockquote) {
        background-color: var(--han-lw-surface) !important;
    }
    :root[${ATTR}] :where(a, a *) {
        color: var(--han-lw-accent) !important;
    }
    :root[${ATTR}] :where(button, input[type="button"], input[type="submit"], input[type="reset"], [role="button"]) {
        background-color: var(--han-lw-accent) !important;
        color: var(--han-lw-on-accent) !important;
        border-color: var(--han-lw-accent) !important;
    }
    :root[${ATTR}] :where(button *, [role="button"] *) {
        color: var(--han-lw-on-accent) !important;
    }
    :root[${ATTR}] :where(button:hover, input[type="button"]:hover, input[type="submit"]:hover, input[type="reset"]:hover, [role="button"]:hover) {
        opacity: 0.88 !important;
    }
    :root[${ATTR}] :where(input:not([type="button"]):not([type="submit"]):not([type="reset"]):not([type="checkbox"]):not([type="radio"]), textarea, select) {
        background-color: var(--han-lw-surface) !important;
        color: var(--han-lw-text) !important;
        border-color: var(--han-lw-border) !important;
    }
    :root[${ATTR}] ::placeholder {
        color: var(--han-lw-muted) !important;
    }
    :root[${ATTR}] hr {
        border-color: var(--han-lw-border) !important;
        background-color: var(--han-lw-border) !important;
    }
    `;
    const bgSelector = 'div, section, article, main, aside, header, footer, nav, ul, ol, li, table, tbody, tfoot, tr, td, form, fieldset';
    const isOpaqueBg = (raw) => {
        if (!raw || raw === 'transparent') return false;
        const m = raw.match(/^rgba?\\(([^)]+)\\)$/);
        if (!m) return false;
        const parts = m[1].split(',').map((s) => parseFloat(s.trim()));
        if (parts.length < 3) return false;
        return parts.length < 4 || parts[3] >= 0.5;
    };
    const markOne = (el) => {
        if (el.hasAttribute(BG_ATTR)) return;
        if (el.closest('button, [role="button"]')) return;
        const st = getComputedStyle(el);
        if (st.backgroundImage && st.backgroundImage !== 'none') return;
        if (isOpaqueBg(st.backgroundColor)) el.setAttribute(BG_ATTR, 'card');
    };
    const markAllBackgrounds = () => {
        if (window.__hanLWThemeGen !== gen || window.hanLiveWidgetThemeOff) return;
        for (const el of document.querySelectorAll(bgSelector)) {
            markOne(el);
        }
    };
    const markTreeBackgrounds = (el) => {
        if (el.matches && el.matches(bgSelector)) markOne(el);
        for (const child of el.querySelectorAll(bgSelector)) {
            markOne(child);
        }
    };
    const applyVars = () => {
        root.setAttribute(ATTR, mode);
        root.style.setProperty('--han-lw-card', card);
        root.style.setProperty('--han-lw-surface', surface);
        root.style.setProperty('--han-lw-surface2', surface2);
        root.style.setProperty('--han-lw-text', text);
        root.style.setProperty('--han-lw-text2', text2);
        root.style.setProperty('--han-lw-muted', muted);
        root.style.setProperty('--han-lw-accent', accent);
        root.style.setProperty('--han-lw-on-accent', onAccent);
        root.style.setProperty('--han-lw-border', border);
    };
    const ensureStyle = () => {
        if (window.__hanLWThemeGen !== gen || window.hanLiveWidgetThemeOff) return;
        let style = document.getElementById(STYLE_ID);
        if (!style) {
            style = document.createElement('style');
            style.id = STYLE_ID;
            (document.head || root).appendChild(style);
        }
        if (style.textContent !== css) style.textContent = css;
        if (root.getAttribute(ATTR) !== mode) applyVars();
    };
    applyVars();
    markAllBackgrounds();
    ensureStyle();
    const pendingNodes = new Set();
    const obs = new MutationObserver((mutations) => {
        if (window.__hanLWThemeGen !== gen || window.hanLiveWidgetThemeOff) return;
        for (const m of mutations) {
            for (const node of m.addedNodes) {
                if (node.nodeType === 1 && node.id !== STYLE_ID) {
                    pendingNodes.add(node);
                }
            }
        }
        const needStyle = !document.getElementById(STYLE_ID) || root.getAttribute(ATTR) !== mode;
        if (pendingNodes.size === 0 && !needStyle) return;
        if (window.__hanLWThemeRaf) return;
        window.__hanLWThemeRaf = requestAnimationFrame(() => {
            window.__hanLWThemeRaf = 0;
            if (window.__hanLWThemeGen !== gen || window.hanLiveWidgetThemeOff) {
                pendingNodes.clear();
                return;
            }
            ensureStyle();
            if (pendingNodes.size > 0) {
                const batch = Array.from(pendingNodes);
                pendingNodes.clear();
                for (const el of batch) {
                    if (!el.isConnected) continue;
                    markTreeBackgrounds(el);
                }
            }
        });
    });
    obs.observe(root, { childList: true, subtree: true });
    window.__hanLWThemeObserver = obs;
    """

    /// 카드에서 사람이 누른 페이지 링크만 가로챈다. 페이지 처리기(SPA 라우터 포함)보다 먼저 받아 카드를 그대로 둔다.
    /// 단추·메뉴·양식 요청처럼 쓰는 링크, 같은 문서의 조각(#) 이동, 새 창(`_blank`) 링크는 건드리지 않는다.
    private static let linkScript = """
    window.addEventListener('click', (event) => {
        if (!event.isTrusted || event.defaultPrevented || event.button !== 0
            || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
        const control = 'button, input, select, textarea, label, summary, [contenteditable]:not([contenteditable=false]), '
            + '[role=button], [role=tab], [role=menuitem], [role=switch], [role=checkbox], [aria-haspopup], [aria-expanded], '
            + '[aria-controls], [aria-pressed], [data-toggle], [data-bs-toggle], [data-method], [data-confirm], '
            + '[data-remote], [data-turbo-method], [hx-get], [hx-post], [download]';
        let link = null;
        for (const node of event.composedPath()) {
            if (!(node instanceof Element)) continue;
            if (node.matches(control)) return;
            if (!link && (node instanceof HTMLAnchorElement || node instanceof HTMLAreaElement)
                && node.hasAttribute('href')) link = node;
        }
        if (!link || (link.protocol !== 'http:' && link.protocol !== 'https:')) return;
        const base = document.querySelector('base[target]');
        const target = (link.getAttribute('target') || (base && base.getAttribute('target')) || '').toLowerCase();
        if (!['', '_self', '_top', '_parent'].includes(target)) return;
        if (link.href.split('#')[0] === location.href.split('#')[0]) return;
        // 보통 탭으로 넘어간 웹뷰에서는 아무것도 가로채지 않는다.
        const relay = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hanLiveWidgetLink;
        if (window.hanLiveWidgetOff || !relay) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        // 두 번 누르기의 둘째 클릭은 탭을 하나 더 열지 않는다.
        if (event.detail > 1) return;
        relay.postMessage(link.href);
    }, true);
    for (const type of ['input', 'change']) {
        window.addEventListener(type, (event) => {
            if (!event.isTrusted) return;
            const relay = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hanLiveWidgetLink;
            if (window.hanLiveWidgetOff || !relay) return;
            relay.postMessage({ use: true });
        }, true);
    }
    """
    /// 누른 뒤 이 시간 안에 시작한 이동은 그 클릭의 이동으로 본다.
    private static let clickNavigationInterval: TimeInterval = 5
    /// 확인에 실패했을 때 스스로 다시 여는 간격(초). 이만큼만 시도하고 그 뒤는 자동 갱신·사용자에게 맡긴다.
    /// 로그인·다른 화면은 첫 번만, 연결·서버 오류는 모두 시도한다.
    private static let retryDelays: [Double] = [2, 8]
    /// 만지지 않은 카드가 화면 밖이나 닫힌 라운지에 머문 뒤 웹뷰를 회수하기까지의 유예 시간.
    private static let reclaimDelay: TimeInterval = 8
    /// 같은 웹뷰에서 인플레이스 자동 갱신을 허용하는 횟수. 다음 자동 갱신에서 웹뷰를 새로 만든다.
    private static let inPlaceAutoRefreshLimit = 4
    /// 주차된 로그인 카드의 쿠키 변경 알림을 모아서 확인하는 짧은 지연(초).
    private static let parkedCookieDebounceDelay: TimeInterval = 0.5
    /// 무관한 사이트 쿠키 변경이 이어질 때 주차된 카드의 재시도 간격(초).
    private static let parkedCookieBackoffDelays: [TimeInterval] = [0, 30, 60, 120, 300]
    /// 쿠키 알림으로 관측되지 않는 인증 변화에 대한 드문 상한 폴백 간격(초)과 최대 횟수.
    private static let parkedFallbackInterval: TimeInterval = 900
    private static let parkedFallbackLimit = 2

    private struct HostState {
        weak var view: LiveWidgetMountView?
        var isVisible: Bool
        var isEditing: Bool
    }

    private static let activeMediaScriptSnippet = """
    const activeMedia = Array.from(document.querySelectorAll('audio, video')).some((m) => {
        if (!m.paused && !m.ended && m.readyState > 0) return true;
        if (m.webkitPresentationMode === 'picture-in-picture' || m.webkitPresentationMode === 'fullscreen') return true;
        if (m.srcObject && typeof m.srcObject.getTracks === 'function'
            && m.srcObject.getTracks().some((t) => t.readyState === 'live')) return true;
        return false;
    });
    const pip = !!(document.pictureInPictureElement || document.fullscreenElement || document.webkitFullscreenElement);

    """

    private static let inPlaceCheckScript = activeMediaScriptSnippet + """
    return {
        media: activeMedia || pip,
        scrollX: window.scrollX,
        scrollY: window.scrollY
    };
    """

    private static let reclaimCheckScript = activeMediaScriptSnippet + """
    const active = document.activeElement;
    const isEditable = (node) => {
        if (!node || node === document.body || node === document.documentElement) return false;
        const tag = (node.tagName || '').toUpperCase();
        return tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || !!node.isContentEditable;
    };
    const documentFocused = document.hasFocus() && !!active && active !== document.body && active !== document.documentElement;
    const focused = isEditable(active) || documentFocused;
    const dirtyInput = Array.from(document.querySelectorAll('input')).some((el) => {
        const t = (el.getAttribute('type') || el.type || 'text').toLowerCase();
        if (['hidden', 'submit', 'button', 'reset', 'image'].includes(t)) return false;
        if (t === 'checkbox' || t === 'radio') return el.checked !== el.defaultChecked;
        if (t === 'file') return !!(el.files && el.files.length > 0);
        return el.value !== el.defaultValue;
    });
    const dirtyTextArea = Array.from(document.querySelectorAll('textarea')).some((el) => el.value !== el.defaultValue);
    const isOptionDisabled = (opt, selectEl) => {
        if (opt.disabled) return true;
        for (let p = opt.parentElement; p && p !== selectEl; p = p.parentElement) {
            if ((p.tagName || '').toUpperCase() === 'OPTGROUP' && p.disabled) return true;
        }
        return false;
    };
    const dirtySelect = Array.from(document.querySelectorAll('select')).some((el) => {
        const options = Array.from(el.options);
        if (el.multiple || el.size > 1) {
            return options.some((opt) => opt.selected !== opt.defaultSelected);
        }
        let defaultIndex = -1;
        for (let i = options.length - 1; i >= 0; i--) {
            if (options[i].defaultSelected) { defaultIndex = i; break; }
        }
        if (defaultIndex === -1) {
            defaultIndex = options.findIndex((opt) => !isOptionDisabled(opt, el));
        }
        return options.some((opt, i) => opt.selected !== (i === defaultIndex));
    });
    let sessionStorageInUse = false;
    try {
        sessionStorageInUse = !!window.sessionStorage && window.sessionStorage.length > 0;
    } catch (_) {
        sessionStorageInUse = false;
    }
    return {
        focused: focused,
        documentFocused: documentFocused,
        dirty: dirtyInput || dirtyTextArea || dirtySelect,
        media: activeMedia || pip,
        sessionStorage: sessionStorageInUse,
        scrollX: window.scrollX,
        scrollY: window.scrollY
    };
    """

    /// 연결 경로나 로그인 저장소가 바뀌기 전에 모든 웹뷰를 버린다. 다음에 보일 때 새 저장소로 다시 만든다.
    static func resetAll() { all.allObjects.forEach { $0.reset() } }

    var isUnipostDashboard: Bool {
        guard let url = URL(string: widget.pageAddress) else { return false }
        return !LiveWidgetRenderer.dashboardPurpose(url).isEmpty
    }

    /// 두 유니포스트 대시보드 카드를 라운지에서 즉시 다시 불러온다.
    static func refreshUnipostDashboards() {
        for session in all.allObjects {
            guard !session.showsViewport, !session.isRetired, session.isUnipostDashboard else { continue }
            session.refresh()
        }
    }

    /// 보통 탭에서 확인된 로그인 성공 뒤, 로그인 문제로 멈춰 둔 유니포스트 카드만 깨운다.
    /// 웹뷰가 없고 멈춤 기록이 있는 카드만 대상이며, 열려 있거나 건강하거나 진행 중인 카드는 건드리지 않는다.
    /// 계정·쿠키·자동 로그인은 바꾸지 않고, 다음 보일 때 기존 흐름으로 공유 로그인을 일반 GET으로 확인한다.
    static func wakeParkedUnipostLogins(appModel: AppModel) {
        for session in all.allObjects {
            guard session.appModel === appModel,
                  !session.showsViewport, !session.isRetired,
                  session.status.problem == .login,
                  session.webView == nil,
                  session.parkedLoginSnapshot != nil,
                  session.isUnipostDashboard,
                  let url = URL(string: session.widget.pageAddress),
                  LiveWidgetLoginReturn.isUnipostFamily(url)
            else { continue }
            session.unparkLogin(resettingBackoff: true)
            session.retryCount = 0
            session.unavailableChecks = 0
            session.retry()
        }
    }

    /// 브라우저의 사이트별 자동 번역 예외가 바뀌면 같은 호스트의 라이브위젯에도 알린다.
    static func notifySiteAutoTranslateChanged(forHost host: String, appModel: AppModel) {
        for session in all.allObjects {
            guard session.appModel === appModel,
                  !session.isRetired,
                  let webView = session.webView,
                  BrowserExtensionManager.normalizedSiteHost(for: webView.url) == host else { continue }
            webView.evaluateJavaScript("document.dispatchEvent(new CustomEvent('htd-page-auto-changed'));", completionHandler: nil)
        }
    }

    /// 번역 확장이 연결되기 전에 만들어진 라이브위젯을 한 번만 다시 불러와 자동 번역 스크립트를 적용한다.
    static func handleExtensionConnected(appModel: AppModel) {
        for session in all.allObjects {
            guard session.appModel === appModel,
                  !session.showsViewport, !session.isRetired,
                  session.webView != nil,
                  !session.attachedWithConnectedExtension else { continue }
            session.attachedWithConnectedExtension = true
            guard !session.status.isUnavailable, !session.used, !session.touched else { continue }
            if session.isCurrent { session.loadPinned() } else { session.reset() }
        }
    }

    /// 번역 확장 연결이 꺼지거나 제거되면 활성 라이브위젯을 원문 상태로 다시 불러온다.
    static func handleExtensionDisconnected(appModel: AppModel) {
        for session in all.allObjects {
            guard session.appModel === appModel,
                  !session.showsViewport, !session.isRetired,
                  session.webView != nil,
                  session.attachedWithConnectedExtension else { continue }
            session.attachedWithConnectedExtension = false
            guard !session.status.isUnavailable, !session.used, !session.touched else { continue }
            if session.isCurrent { session.loadPinned() } else { session.reset() }
        }
    }

    @Published private(set) var status = Status()

    fileprivate let cropView = LiveWidgetCropView(frame: .zero)
    var menuProvider: (() -> NSMenu?)?

    private let widget: LiveWidget
    /// 영역 편집 창의 세션: 잘라 보이지 않고 저장한 크기의 화면 전체를 보인다.
    private let showsViewport: Bool
    /// 저장 영역이 바뀌어 버린 세션은 다시 불러오지 않는다.
    private var isRetired = false
    private weak var appModel: AppModel?
    fileprivate private(set) var webView: LiveWidgetWebView?
    private var route: BrowsingRoute = .direct
    /// 영역의 왼쪽 위(웹뷰 안, CSS px).
    fileprivate private(set) var origin: CGPoint
    private var settledScroll: CGPoint?
    /// 마지막 위치 맞춤이 저장 좌표가 아니라 요소를 따랐다.
    private var anchored = false
    private var lastLoad = Date.distantPast
    private var settleTicket = 0
    private var attempted = false
    /// 저장한 주소를 불러와 아직 위치를 맞추기 전.
    private var pinnedLoad = false
    private var needsPosition = false
    /// 지금 문서를 사용자가 만졌으면 더는 위치를 맞추지 않는다.
    private var touched = false
    /// 마지막으로 고정 화면을 불러온 뒤 사용자가 만졌으면 자동 갱신하지 않는다.
    private var used = false
    private var methods: [ObjectIdentifier: String] = [:]
    /// 카드에서 마지막으로 누른 때. 그 클릭의 이동을 한 번 처리하면 지운다.
    private var lastClick = Date.distantPast
    /// 카드에 지금 보이는 문서의 주소(저장한 화면을 불러오는 중에는 없다).
    private var documentURL: URL?
    /// 새 문서를 불러오기 시작해 아직 바뀌지 않았다(서버 재전송은 클릭 이동으로 보지 않는다).
    private var isProvisional = false
    private var urlObservation: NSKeyValueObservation?
    /// 사용자가 보낸 POST 의 결과를 기다린다.
    private var isPosting = false
    /// 마지막으로 새 탭을 연 때(뒤따른 이동을 알리지 않는 데만 쓴다). 중복 탭은 클릭을 한 번만 써서 막는다.
    private var lastTransfer = Date.distantPast
    /// 마지막으로 본 방문 기록 깊이(`pushState` 와 `replaceState` 를 구분한다).
    private var historyDepth = 0
    private var retryCount = 0
    /// 보이지 못하는 카드를 자동으로 다시 연 횟수. 간격을 5초에서 60초까지 늘려 확인이 되풀이되지 않게 한다.
    private var unavailableChecks = 0
    /// 지금 문서의 HTTP 응답 코드.
    private var responseStatus = 200
    /// 지금 문서가 저장한 화면으로 확인되고 위치가 안정됐다. 이때만 웹뷰를 보인다.
    private var validated = false
    /// 확인된 화면이 창에서 떨어졌다. 다시 붙으면 위치를 새로 맞춘다.
    private var stale = false
    /// 가릴 때마다 바뀌어, 그 전에 기다리던 노출을 버린다.
    private var revealTicket = 0
    private var revealingTicket: Int?
    /// 자동 갱신 동안 새 문서 위에 두는 직전 영역 그림.
    private var cover: LiveWidgetCoverView?
    /// 저장한 화면으로 마지막에 확인한 주소.
    private(set) var verifiedURL: URL?
    private var serviceEntry: LiveWidgetServiceEntry?
    /// 서비스 링크를 이미 눌렀다. 저장한 화면이 확인되거나 사용자가 새로 고침할 때까지 다시 누르지 않는다.
    private var enteredService = false
    private struct LoginChangeSnapshot: Equatable {
        var route: BrowsingRoute
        var managerGeneration: Int?
        var proxyGeneration: Int?
        var autoLoginRevision: Int
        var storeID: ObjectIdentifier?
        var loginHost: String?
    }

    private var hosts: [ObjectIdentifier: HostState] = [:]
    private var reclaimTicket = 0
    private var reclaimTask: Task<Void, Never>?
    private var visibleLoginReclaimTicket = 0
    private var visibleLoginReclaimTask: Task<Void, Never>?
    private var settlingTicket: Int?
    /// 보이는 `.login` 카드의 웹뷰를 비운 뒤, 로그인/설정/연결 상태가 실제로 바뀔 때까지 재생성을 보류한다.
    private var parkedLoginSnapshot: LoginChangeSnapshot?
    private weak var parkedCookieStore: WKHTTPCookieStore?
    private var lastParkedCheck = Date.distantPast
    private var lastParkedCookieWake = Date.distantPast
    private var hasPendingParkedCookieChange = false
    private var parkedCookieRetryCount = 0
    private var parkedFallbackCount = 0
    private var parkedCookieDebounceTask: Task<Void, Never>?
    private var isAutoRefreshing = false
    private var autoRefreshLoadsSinceCreate = 0
    private var widgetReloadCount = 0
    private var widgetBackItems = NSHashTable<WKBackForwardListItem>.weakObjects()
    /// 이 웹뷰가 생성된 뒤 사용자가 한 번이라도 조작했는지(다시 불러와도 초기화하지 않는다).
    private var hasEverInteracted = false
    /// 이 웹뷰가 한 번이라도 화면에 노출되었거나 저장 화면으로 확인되었는지.
    private var hasEverRevealed = false
    /// 이 웹뷰에서 저장한 GET 요청을 시작했는지.
    private var startedSavedRequest = false
    /// 저장한 GET 요청과 그 자동 리다이렉트 외의 이동(POST·사용자/링크/양식/뒤로·앞으로 등)이 있었는지.
    private var hasNonWidgetNavigation = false
    /// 이 웹뷰에서 포털 서비스 진입 클릭(`enterService`)을 사용했는지.
    private var hasUsedServiceEntry = false
    /// 현재 문서가 알려진 UniPost 대시보드이며 `authed` 로그인 표시가 확인되었는지.
    private var confirmedSignedInDashboard = false
    /// 새 빈 웹뷰와 공유 로그인 저장소만으로 첫 불러오기에서 로그인된 대시보드 부트스트랩이 확인되었는지.
    private var provenFreshEmptyBootstrap = false
    /// 첫 저장 요청이 로그인 증명 자격을 아직 유지하는지.
    private var firstSavedRequestEligibleForLoginProof = false
    /// 현재 웹뷰가 번역 확장 연결 완료 상태에서 생성되었는지.
    private var attachedWithConnectedExtension = false
    /// 라운지 색상 맞춤이 켜져 있을 때 적용할 현재 테마.
    private var activeTheme: LiveWidgetTheme?

    init(widget: LiveWidget, showsViewport: Bool = false) {
        self.widget = widget
        self.showsViewport = showsViewport
        origin = CGPoint(x: widget.documentX - widget.scrollX, y: widget.documentY - widget.scrollY)
        super.init()
        cropView.onLayout = { [weak self] in self?.layoutWeb() }
        // 화면 갱신 도중에 불리므로 다음 차례에 처리한다.
        cropView.onAttach = { [weak self] in Task { @MainActor [weak self] in self?.reattached() } }
        cropView.menuProvider = { [weak self] in self?.menuProvider?() }
        // 떼어 낸 칸은 곧바로 가려, 다시 붙을 때 지난 배치가 먼저 보이지 않게 한다.
        cropView.onDetach = { [weak self] in
            guard let self else { return }
            if self.validated { self.stale = true }
            self.validated = false
            self.mask()
            self.removeCover()
            self.scheduleReclaimIfNeeded()
        }
        Self.all.add(self)
    }

    var canGoBack: Bool { webView?.canGoBack ?? false }

    func goBack() {
        used = true
        hasEverInteracted = true
        cancelVisibleLoginReclaim()
        webView?.goBack()
    }

    func dismissError() { status.error = nil }

    func dismissNotice() { status.notice = nil }

    func updateTheme(_ theme: LiveWidgetTheme?) {
        guard !showsViewport else { return }
        guard activeTheme != theme else { return }
        activeTheme = theme
        if let webView { applyTheme(theme, to: webView) }
    }

    private func applyTheme(_ theme: LiveWidgetTheme?, to webView: WKWebView) {
        guard !showsViewport else { return }
        let args: [String: Any] = theme?.arguments ?? [
            "enabled": false, "isDark": false,
            "card": "", "surface": "", "surface2": "",
            "text": "", "text2": "", "muted": "",
            "accent": "", "onAccent": "", "border": ""
        ]
        webView.callAsyncJavaScript(Self.themeScript, arguments: args, in: nil, in: Self.themeWorld) { _ in }
    }

    private static func isWindowOnScreen(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return !NSApp.isHidden
            && window.isVisible
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
    }

    private func isOnScreen(_ host: HostState) -> Bool {
        host.isVisible && Self.isWindowOnScreen(host.view?.window)
    }

    private var hasOnScreenHost: Bool {
        pruneDeadHosts()
        return hosts.values.contains { isOnScreen($0) }
    }

    private var isAnyHostEditing: Bool {
        pruneDeadHosts()
        return hosts.values.contains { $0.isEditing && $0.view != nil }
    }

    private var canMountNewWebView: Bool {
        showsViewport || hasOnScreenHost
    }

    private func pruneDeadHosts() {
        hosts = hosts.filter { $0.value.view != nil }
    }

    fileprivate func updateHost(_ view: LiveWidgetMountView, appModel: AppModel,
                                isVisible: Bool, isEditing: Bool) {
        let key = ObjectIdentifier(view)
        hosts[key] = HostState(view: view, isVisible: isVisible, isEditing: isEditing)
        let attachedOnScreen = Self.isWindowOnScreen(view.window)
        if (isVisible && attachedOnScreen)
            || (!hasOnScreenHost && attachedOnScreen
                && (cropView.superview == nil || !Self.isWindowOnScreen(cropView.superview?.window))) {
            view.adopt(cropView)
        }
        if hasOnScreenHost || isAnyHostEditing {
            cancelReclaim()
        } else {
            scheduleReclaimIfNeeded()
        }
        mount(appModel: appModel)
    }

    fileprivate func hostWindowChanged(_ view: LiveWidgetMountView) {
        let key = ObjectIdentifier(view)
        guard let host = hosts[key] else { return }
        if Self.isWindowOnScreen(view.window) {
            if host.isVisible {
                cancelReclaim()
                if cropView.superview !== view { view.adopt(cropView) }
                if let appModel, webView == nil {
                    if parkedLoginSnapshot != nil {
                        checkParkedLoginRecoveryIfNeeded()
                    } else {
                        mount(appModel: appModel)
                    }
                } else if stale {
                    reattached()
                }
            } else if isAnyHostEditing {
                cancelReclaim()
            }
        } else {
            if cropView.superview === view,
               let fallback = hosts.values.first(where: { isOnScreen($0) })?.view
                ?? hosts.values.first(where: { Self.isWindowOnScreen($0.view?.window) })?.view {
                fallback.adopt(cropView)
            }
            scheduleReclaimIfNeeded()
        }
    }

    fileprivate func unregisterHost(_ view: LiveWidgetMountView) {
        hosts.removeValue(forKey: ObjectIdentifier(view))
        if cropView.superview === view {
            cropView.removeFromSuperview()
            if let fallback = hosts.values.first(where: { isOnScreen($0) })?.view
                ?? hosts.values.first(where: { Self.isWindowOnScreen($0.view?.window) })?.view {
                fallback.adopt(cropView)
            }
        }
        scheduleReclaimIfNeeded()
    }

    /// 카드가 화면에 붙거나 다시 그려질 때. 이미 있는 웹뷰는 다시 불러오지 않는다.
    func mount(appModel: AppModel) {
        guard !isRetired else { return }
        self.appModel = appModel
        if webView != nil, !isCurrent {
            Task { @MainActor [weak self] in
                guard let self, self.webView != nil, !self.isCurrent else { return }
                self.reset()
            }
            return
        }
        if webView == nil {
            guard canMountNewWebView, !attempted, parkedLoginSnapshot == nil else { return }
            attempted = true
            Task { @MainActor [weak self] in await self?.prepare() }
        } else if needsPosition, !touched {
            needsPosition = false
            Task { @MainActor [weak self] in self?.settle() }
        }
        layoutWeb()
    }

    /// 라운지로 돌아와 카드가 다시 창에 붙었다: 보이지 못하던 카드는 그 사이 로그인했을 수 있으므로 바로 다시 연다.
    /// 방금 시작한 불러오기는 겹쳐 시작하지 않는다.
    private func reattached() {
        if hasOnScreenHost { cancelReclaim() }
        guard !showsViewport, !isRetired, serviceEntry == nil, Self.isWindowOnScreen(webView?.window) else { return }
        if status.problem == nil {
            // 불러오는 중이면 진행 중인 맞춤이 확인한다.
            guard stale, !status.isLoading else { return }
            stale = false
            // 만지지 않은 카드는 떼어 둔 사이 밀린 위치를 다시 맞춘 뒤 보인다.
            if used {
                validated = true
                reveal()
            } else {
                touched = false
                settle()
            }
            return
        }
        guard hasOnScreenHost, Date().timeIntervalSince(lastLoad) >= 3 else { return }
        retryCount = 0
        unavailableChecks = 0
        if isCurrent { loadPinned() } else { reset() }
    }

    /// 사용자가 고른 새로 고침: 저장한 화면을 GET 으로 다시 연다.
    func refresh() {
        enteredService = false
        retryCount = 0
        unavailableChecks = 0
        unparkLogin(resettingBackoff: true)
        if webView == nil {
            retry()
        } else if !isCurrent {
            reset()
        } else {
            loadPinned()
        }
    }

    private func isWebViewFirstResponder(_ webView: WKWebView, in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === webView || responder.isDescendant(of: webView)
    }

    private func markUsed() {
        touched = true
        used = true
        hasEverInteracted = true
        cancelVisibleLoginReclaim()
    }

    /// 만지지 않았고 입력 중이 아닌 카드만 다시 불러온다.
    func autoRefresh() {
        guard serviceEntry == nil else { return }
        if webView == nil, parkedLoginSnapshot != nil {
            checkParkedLoginRecoveryIfNeeded()
            return
        }
        // 고정 화면이 아니던 카드는 브라우저에서 로그인하고 돌아오면 곧 다시 확인한다.
        let backoff = min(5 * pow(2, Double(min(unavailableChecks, 4))), LiveWidgetStore.autoRefreshInterval)
        let interval = status.isUnavailable ? backoff : LiveWidgetStore.autoRefreshInterval - 5
        let elapsed = Date().timeIntervalSince(lastLoad)
        guard elapsed >= interval else { return }
        // 끝났다는 알림이 오지 않은 불러오기(취소 등)는 기다리지 않고 다시 연다.
        let stalled = status.isLoading && (pinnedLoad || status.isUnavailable) && elapsed >= 45
        guard let webView else {
            if attempted, status.error != nil { retry() }
            return
        }
        guard !status.isLoading || stalled, let window = webView.window, window.attachedSheet == nil else { return }
        if status.isUnavailable {
            unavailableChecks += 1
            loadPinned()
            status.isQuietCheck = true
            return
        }
        guard !used, !touched, !isAutoRefreshing,
              !isWebViewFirstResponder(webView, in: window),
              webView.cameraCaptureState == .none,
              webView.microphoneCaptureState == .none else { return }
        let generation = status.generation
        let startedLastLoad = lastLoad
        isAutoRefreshing = true
        Task { @MainActor [weak self, weak webView] in
            defer {
                if let self, self.status.generation == generation {
                    self.isAutoRefreshing = false
                }
            }
            guard let self, let webView else { return }
            @MainActor func isStillEligibleForAutoRefresh() -> Bool {
                guard self.webView === webView,
                      self.status.generation == generation,
                      self.lastLoad == startedLastLoad,
                      !self.status.isUnavailable,
                      !self.used, !self.touched,
                      let window = webView.window,
                      window.attachedSheet == nil,
                      !self.isWebViewFirstResponder(webView, in: window),
                      webView.cameraCaptureState == .none,
                      webView.microphoneCaptureState == .none else {
                    return false
                }
                return true
            }
            guard isStillEligibleForAutoRefresh() else { return }
            let isFragmentAutoRefresh = self.isConfirmedSafeFragmentReload(webView)
            let shouldRecycle = isFragmentAutoRefresh
                || (self.autoRefreshLoadsSinceCreate >= Self.inPlaceAutoRefreshLimit
                    && self.isSynchronouslyEligibleForRefreshRecycle(webView))
            let playback: WKMediaPlaybackState? = await LiveWidgetRenderer.bounded(2) { done in
                webView.requestMediaPlaybackState { done($0) }
            }
            guard isStillEligibleForAutoRefresh(), playback != .playing else { return }
            let recycleState: [String: Any]? = shouldRecycle
                ? await LiveWidgetRenderer.evaluate(webView, Self.reclaimCheckScript, arguments: [:], timeout: 2)
                : nil
            guard isStillEligibleForAutoRefresh() else { return }
            let inspectionState: [String: Any]?
            if let recycleState {
                inspectionState = recycleState
            } else {
                inspectionState = await LiveWidgetRenderer.evaluate(webView, Self.inPlaceCheckScript,
                                                                    arguments: [:], timeout: 2)
                guard isStillEligibleForAutoRefresh() else { return }
            }
            let canRecycleNow: Bool
            let recyclesViaUnipostDashboard: Bool
            let canReloadFragmentInPlace: Bool
            if let inspectionState {
                // 제스처·손쉬운 사용으로 옮긴 스크롤도 되돌리지 않는다.
                if let settled = self.settledScroll,
                   let x = LiveWidgetRenderer.number(inspectionState["scrollX"]),
                   let y = LiveWidgetRenderer.number(inspectionState["scrollY"]),
                   abs(x - settled.x) > 2 || abs(y - settled.y) > 2 {
                    self.used = true
                    self.hasEverInteracted = true
                    return
                }
                guard (inspectionState["media"] as? Bool) == false else { return }
                if shouldRecycle, let recycleState, let playback, playback != .playing {
                    let isCleanState = (recycleState["dirty"] as? Bool) == false
                        && (recycleState["documentFocused"] as? Bool) == false
                        && (recycleState["focused"] as? Bool) == false
                        && self.isSynchronouslyEligibleForRefreshRecycle(webView)
                    let usesSessionStorage = recycleState["sessionStorage"] as? Bool
                    recyclesViaUnipostDashboard = isCleanState
                        && usesSessionStorage == true
                        && !isFragmentAutoRefresh
                        && self.canRecycleSignedInUnipostDashboard(webView)
                    canRecycleNow = isCleanState
                        && (usesSessionStorage == false || recyclesViaUnipostDashboard)
                    canReloadFragmentInPlace = isCleanState
                        && usesSessionStorage == true
                        && isFragmentAutoRefresh
                        && self.isConfirmedSafeFragmentReload(webView)
                } else {
                    canRecycleNow = false
                    recyclesViaUnipostDashboard = false
                    canReloadFragmentInPlace = false
                }
            } else {
                guard playback == WKMediaPlaybackState.none else { return }
                canRecycleNow = false
                recyclesViaUnipostDashboard = false
                canReloadFragmentInPlace = false
            }
            if isFragmentAutoRefresh, !canRecycleNow, !canReloadFragmentInPlace {
                return
            }
            await self.holdFrame(webView)
            guard isStillEligibleForAutoRefresh() else {
                if self.status.generation == generation { self.removeCover() }
                return
            }
            if canRecycleNow {
                let stillEligible = recyclesViaUnipostDashboard
                    ? self.canRecycleSignedInUnipostDashboard(webView)
                    : self.isSynchronouslyEligibleForRefreshRecycle(webView)
                guard self.cover != nil, stillEligible else {
                    if self.status.generation == generation { self.removeCover() }
                    return
                }
                self.recycleWebViewPreservingCover()
                return
            }
            if canReloadFragmentInPlace {
                guard self.isConfirmedSafeFragmentReload(webView), self.reloadPinnedInPlace() else {
                    if self.status.generation == generation { self.removeCover() }
                    return
                }
                self.autoRefreshLoadsSinceCreate += 1
                return
            }
            self.autoRefreshLoadsSinceCreate += 1
            self.loadPinned()
        }
    }

    func reset() {
        cancelReclaim()
        dropWebView()
        methods = [:]
        attempted = false
        retryCount = 0
        unparkLogin(resettingBackoff: true)
        status = Status(generation: status.generation + 1)
    }

    func retire() {
        isRetired = true
        reset()
    }

    func scheduleReclaimIfNeeded() {
        guard !showsViewport, !isRetired, webView != nil, !hasOnScreenHost, !isAnyHostEditing else { return }
        guard reclaimTask == nil else { return }
        reclaimTicket += 1
        let ticket = reclaimTicket
        let generation = status.generation
        reclaimTask = Task { @MainActor [weak self, weak webView] in
            try? await Task.sleep(nanoseconds: UInt64(Self.reclaimDelay * 1_000_000_000))
            guard let self, ticket == self.reclaimTicket else { return }
            self.reclaimTask = nil
            guard !self.isRetired, self.status.generation == generation,
                  let webView, webView === self.webView else { return }
            await self.reclaimIfEligible(webView: webView, ticket: ticket, generation: generation)
        }
    }

    private func cancelReclaim() {
        reclaimTicket += 1
        reclaimTask?.cancel()
        reclaimTask = nil
    }

    private func cancelVisibleLoginReclaim() {
        visibleLoginReclaimTicket += 1
        visibleLoginReclaimTask?.cancel()
        visibleLoginReclaimTask = nil
    }

    private func scheduleVisibleLoginReclaimIfNeeded() {
        guard !showsViewport, !isRetired, hasOnScreenHost, !isAnyHostEditing,
              status.problem == .login, !status.isRetrying, retryCount >= 1,
              let webView, isSynchronouslyEligible(webView: webView, allowVisibleLogin: true) else { return }
        guard visibleLoginReclaimTask == nil else { return }
        visibleLoginReclaimTicket += 1
        let ticket = visibleLoginReclaimTicket
        let generation = status.generation
        visibleLoginReclaimTask = Task { @MainActor [weak self, weak webView] in
            guard let self, ticket == self.visibleLoginReclaimTicket else { return }
            defer {
                if ticket == self.visibleLoginReclaimTicket {
                    self.visibleLoginReclaimTask = nil
                }
            }
            guard !self.isRetired, self.status.generation == generation,
                  let webView, webView === self.webView else { return }
            await self.reclaimIfEligible(webView: webView, ticket: ticket, generation: generation,
                                         forVisibleLogin: true)
        }
    }

    private func isSynchronouslyEligible(webView: LiveWidgetWebView, allowVisibleLogin: Bool = false) -> Bool {
        guard !showsViewport, !isRetired,
              !isAnyHostEditing,
              (allowVisibleLogin ? hasOnScreenHost : !hasOnScreenHost),
              LiveWidgetRegionEditor.editingWidgetID != widget.id,
              BrowserPreferences.validateWebURL(widget.pageAddress) != nil,
              URL(string: widget.pageAddress) != nil,
              widget.viewportWidth >= 8, widget.viewportHeight >= 8,
              widget.viewportWidth <= 10_000, widget.viewportHeight <= 10_000,
              widget.width > 0, widget.height > 0, widget.pageZoom > 0,
              !touched, !used, lastClick == .distantPast,
              !isPosting, !isProvisional,
              !pinnedLoad, settlingTicket == nil,
              !status.isLoading, !webView.isLoading,
              !status.isRetrying, !status.isEnteringService,
              serviceEntry == nil,
              !webView.canGoForward,
              webView.backForwardList.forwardList.isEmpty,
              webView.cameraCaptureState == .none,
              webView.microphoneCaptureState == .none else {
            return false
        }
        let hasNoHistory = !webView.canGoBack && historyDepth == 0
        guard hasNoHistory || canExemptAutomaticRedirectHistory(webView: webView) else {
            return false
        }
        if let window = webView.window {
            if window.attachedSheet != nil { return false }
            if let responder = window.firstResponder as? NSView,
               responder === webView || responder.isDescendant(of: webView) {
                return false
            }
        }
        if allowVisibleLogin {
            guard status.problem == .login,
                  !hasEverInteracted, !hasEverRevealed, !status.hasPage,
                  !validated, !stale, verifiedURL == nil,
                  webView.alphaValue == 0, cover == nil,
                  !needsPosition, retryCount >= 1,
                  let currentURL = webView.url, documentURL == currentURL,
                  startedSavedRequest, !hasNonWidgetNavigation,
                  methods[ObjectIdentifier(webView)] == nil || methods[ObjectIdentifier(webView)] == "GET" else {
                return false
            }
        } else if status.isUnavailable {
            guard !validated, verifiedURL == nil else { return false }
        } else if validated || stale {
            guard let verifiedURL, webView.url == verifiedURL,
                  documentURL == nil || documentURL == verifiedURL,
                  settledScroll != nil else { return false }
        } else if needsPosition {
            guard webView.url == documentURL else { return false }
        } else {
            return false
        }
        return true
    }

    /// 알려진 UniPOST 대시보드가 한 번도 노출·조작되지 않은 채 저장 GET 자동 리다이렉트만으로 실패 상태에 머문 경우만 회수 예외를 허용한다.
    private func canExemptAutomaticRedirectHistory(webView: LiveWidgetWebView) -> Bool {
        guard isUnipostDashboard,
              status.isUnavailable,
              !hasEverInteracted,
              !hasEverRevealed,
              !status.hasPage,
              !validated,
              !stale,
              verifiedURL == nil,
              webView.alphaValue == 0,
              cover == nil,
              !pinnedLoad,
              !needsPosition,
              startedSavedRequest,
              !hasNonWidgetNavigation,
              !webView.canGoForward,
              webView.backForwardList.forwardList.isEmpty,
              let currentURL = webView.url,
              let scheme = currentURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              documentURL == currentURL,
              let currentItem = webView.backForwardList.currentItem,
              currentItem.url.absoluteString == currentURL.absoluteString,
              !webView.backForwardList.backList.isEmpty,
              webView.backForwardList.backList.allSatisfy({
                  let itemScheme = $0.url.scheme?.lowercased()
                  return itemScheme == "http" || itemScheme == "https"
              }),
              methods[ObjectIdentifier(webView)] == nil || methods[ObjectIdentifier(webView)] == "GET" else {
            return false
        }
        return true
    }

    private func reclaimIfEligible(webView: LiveWidgetWebView, ticket: Int, generation: Int,
                                   forVisibleLogin: Bool = false) async {
        func stillValid() -> Bool {
            let matchesTicket = forVisibleLogin ? (ticket == visibleLoginReclaimTicket) : (ticket == reclaimTicket)
            return matchesTicket && !isRetired && status.generation == generation && webView === self.webView
                && isSynchronouslyEligible(webView: webView, allowVisibleLogin: forVisibleLogin)
        }
        guard stillValid() else { return }

        let playback: WKMediaPlaybackState? = await LiveWidgetRenderer.bounded(2) { done in
            webView.requestMediaPlaybackState { done($0) }
        }
        guard stillValid(), let playback, playback != .playing else { return }

        guard let state = await LiveWidgetRenderer.evaluate(webView, Self.reclaimCheckScript, arguments: [:]),
              stillValid() else { return }

        let allowAutoFocus = status.problem == .login && !hasEverRevealed && !hasEverInteracted && webView.alphaValue == 0
        let focused = allowAutoFocus ? (state["documentFocused"] as? Bool) : (state["focused"] as? Bool)
        guard focused == false,
              (state["dirty"] as? Bool) == false,
              (state["media"] as? Bool) == false else { return }

        if !forVisibleLogin,
           hasEverRevealed,
           (state["sessionStorage"] as? Bool) != false {
            guard isKnownSignedInUnipostDashboard(webView),
                  !hasEverInteracted,
                  !hasNonWidgetNavigation,
                  startedSavedRequest,
                  !isAnyHostEditing,
                  !isPosting,
                  !isProvisional,
                  methods[ObjectIdentifier(webView)] == "GET",
                  webView.owner == nil,
                  !status.isUnavailable else {
                return
            }
        }

        if let settled = settledScroll,
           let x = LiveWidgetRenderer.number(state["scrollX"]),
           let y = LiveWidgetRenderer.number(state["scrollY"]),
           abs(x - settled.x) > 2 || abs(y - settled.y) > 2 {
            return
        }

        if forVisibleLogin {
            guard let appModel,
                  let snapshot = currentLoginChangeSnapshot(appModel: appModel, extraHost: webView.url?.host),
                  stillValid() else { return }
            let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
            reclaim(parkingLoginSnapshot: snapshot, cookieStore: cookieStore)
        } else {
            reclaim()
        }
    }

    private func reclaim(parkingLoginSnapshot: LoginChangeSnapshot? = nil,
                         cookieStore: WKHTTPCookieStore? = nil) {
        cancelReclaim()
        cancelVisibleLoginReclaim()
        let preservedProblem: Problem? = status.problem == .login ? .login : nil
        let updatedAt = status.updatedAt
        dropWebView()
        methods = [:]
        attempted = false
        retryCount = 0
        unavailableChecks = 0
        unparkLogin(resettingBackoff: parkingLoginSnapshot == nil)
        parkedLoginSnapshot = parkingLoginSnapshot
        lastParkedCheck = parkingLoginSnapshot == nil ? .distantPast : Date()
        if parkingLoginSnapshot != nil, let cookieStore {
            parkedCookieStore = cookieStore
            LiveWidgetParkedCookieMonitor.shared.attach(self, to: cookieStore)
        }
        status = Status(generation: status.generation + 1,
                        problem: preservedProblem,
                        updatedAt: updatedAt)
    }

    private func unparkLogin(resettingBackoff: Bool) {
        parkedCookieDebounceTask?.cancel()
        parkedCookieDebounceTask = nil
        LiveWidgetParkedCookieMonitor.shared.detach(self, from: parkedCookieStore)
        parkedCookieStore = nil
        parkedLoginSnapshot = nil
        hasPendingParkedCookieChange = false
        if resettingBackoff {
            parkedCookieRetryCount = 0
            parkedFallbackCount = 0
            lastParkedCookieWake = .distantPast
            lastParkedCheck = .distantPast
        }
    }

    private func currentLoginChangeSnapshot(appModel: AppModel, extraHost: String?) -> LoginChangeSnapshot? {
        guard let url = URL(string: widget.pageAddress) else { return nil }
        let currentRoute = appModel.route(forHost: url.host)
        let managerGeneration = appModel.connectionManager(for: currentRoute)?.generation
        let primary = appModel.isPrimaryRoute(currentRoute)
        let session = appModel.session
        let proxyGeneration = primary ? session.proxyGeneration : session.alternateProxyGeneration
        let store: WKWebsiteDataStore? = primary
            ? (session.hasPrimaryStore ? session.dataStore : nil)
            : session.alternateStore
        return LoginChangeSnapshot(route: currentRoute,
                                   managerGeneration: managerGeneration,
                                   proxyGeneration: proxyGeneration,
                                   autoLoginRevision: appModel.autoLoginSettingsRevision,
                                   storeID: store.map(ObjectIdentifier.init),
                                   loginHost: extraHost?.lowercased())
    }

    fileprivate func parkedCookieStoreDidChange(_ cookieStore: WKHTTPCookieStore) {
        guard !showsViewport, !isRetired, webView == nil,
              parkedLoginSnapshot != nil, cookieStore === parkedCookieStore else { return }
        hasPendingParkedCookieChange = true
        guard hasOnScreenHost, !isAnyHostEditing,
              parkedCookieRetryCount == 0, parkedCookieDebounceTask == nil else { return }
        let generation = status.generation
        parkedCookieDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.parkedCookieDebounceDelay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.parkedCookieDebounceTask = nil
            guard self.status.generation == generation else { return }
            self.checkParkedLoginRecoveryIfNeeded()
        }
    }

    private func checkParkedLoginRecoveryIfNeeded() {
        guard !showsViewport, !isRetired, webView == nil,
              hasOnScreenHost, !isAnyHostEditing,
              let appModel, !appModel.session.isClearing,
              let parked = parkedLoginSnapshot else { return }
        let current = currentLoginChangeSnapshot(appModel: appModel, extraHost: parked.loginHost)
        if current != parked {
            unparkLogin(resettingBackoff: true)
            retryCount = 0
            unavailableChecks = 0
            retry()
            return
        }
        let now = Date()
        if hasPendingParkedCookieChange {
            let index = min(parkedCookieRetryCount, Self.parkedCookieBackoffDelays.count - 1)
            let cooldown = Self.parkedCookieBackoffDelays[index]
            guard now.timeIntervalSince(lastParkedCookieWake) >= cooldown else { return }
            unparkLogin(resettingBackoff: false)
            lastParkedCookieWake = now
            parkedCookieRetryCount += 1
            lastParkedCheck = now
            retryCount = 0
            unavailableChecks = 0
            retry()
            return
        }
        guard parkedFallbackCount < Self.parkedFallbackLimit,
              now.timeIntervalSince(lastParkedCheck) >= Self.parkedFallbackInterval else { return }
        unparkLogin(resettingBackoff: false)
        parkedFallbackCount += 1
        lastParkedCheck = now
        retryCount = 0
        unavailableChecks = 0
        retry()
    }

    private func hasOnlyKnownWidgetHistory(_ webView: LiveWidgetWebView, saved: URL) -> Bool {
        let backList = webView.backForwardList.backList
        if backList.isEmpty && historyDepth == 0 { return true }
        guard backList.count <= widgetReloadCount else { return false }
        return backList.allSatisfy { item in
            if widgetBackItems.contains(item) { return true }
            let url = item.url
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
            if url == verifiedURL || url.absoluteString == widget.pageAddress { return true }
            return LiveWidgetRenderer.isSamePage(saved, url) && LiveWidgetRenderer.keepsRoute(saved, url)
        }
    }

    private func isSynchronouslyEligibleForRefreshRecycle(_ webView: LiveWidgetWebView) -> Bool {
        guard !showsViewport, !isRetired,
              hasOnScreenHost, !isAnyHostEditing,
              LiveWidgetRegionEditor.editingWidgetID != widget.id,
              cropView.window != nil, cropView.bounds.width >= 1, cropView.bounds.height >= 1,
              isCurrent,
              BrowserPreferences.validateWebURL(widget.pageAddress) != nil,
              URL(string: widget.pageAddress) != nil,
              let saved = URL(string: widget.url),
              widget.viewportWidth >= 8, widget.viewportHeight >= 8,
              widget.viewportWidth <= 10_000, widget.viewportHeight <= 10_000,
              widget.width > 0, widget.height > 0, widget.pageZoom > 0,
              !status.isUnavailable, validated, !stale, status.hasPage,
              webView.alphaValue > 0,
              let verifiedURL, webView.url == verifiedURL,
              documentURL == nil || documentURL == verifiedURL,
              settledScroll != nil,
              !touched, !used, !hasEverInteracted, lastClick == .distantPast,
              startedSavedRequest, !hasNonWidgetNavigation,
              !isPosting, !isProvisional, !pinnedLoad, settlingTicket == nil,
              !status.isLoading, !webView.isLoading,
              !status.isRetrying, !status.isEnteringService,
              serviceEntry == nil,
              webView.owner == nil,
              methods[ObjectIdentifier(webView)] == nil || methods[ObjectIdentifier(webView)] == "GET",
              !webView.canGoForward,
              webView.backForwardList.forwardList.isEmpty,
              hasOnlyKnownWidgetHistory(webView, saved: saved),
              webView.cameraCaptureState == .none,
              webView.microphoneCaptureState == .none,
              let window = webView.window,
              Self.isWindowOnScreen(window),
              window.attachedSheet == nil else {
            return false
        }
        if let responder = window.firstResponder as? NSView,
           responder === webView || responder.isDescendant(of: webView) {
            return false
        }
        return true
    }

    private func isConfirmedSafeFragmentReload(_ webView: LiveWidgetWebView) -> Bool {
        guard isSynchronouslyEligibleForRefreshRecycle(webView),
              let pageURL = URL(string: widget.pageAddress),
              pageURL.fragment != nil,
              let verifiedURL,
              webView.url == pageURL,
              verifiedURL == pageURL,
              webView.backForwardList.currentItem?.url == pageURL,
              methods[ObjectIdentifier(webView)] == "GET" else {
            return false
        }
        return true
    }

    /// 알려진 비조각 UniPost 대시보드가 새 빈 웹뷰와 공유 로그인 저장소만으로 로그인 상태가 확인된 경우에만
    /// sessionStorage 존재와 무관하게 주기적 웹뷰 교체를 허용한다.
    private func isKnownSignedInUnipostDashboard(_ webView: LiveWidgetWebView) -> Bool {
        guard isUnipostDashboard,
              provenFreshEmptyBootstrap,
              confirmedSignedInDashboard,
              !hasUsedServiceEntry,
              appModel?.session.isClearing != true,
              let pageURL = URL(string: widget.pageAddress),
              pageURL.fragment == nil,
              let saved = URL(string: widget.url),
              saved.fragment == nil,
              !LiveWidgetRenderer.dashboardPurpose(pageURL).isEmpty,
              !LiveWidgetRenderer.dashboardPurpose(saved).isEmpty,
              let verifiedURL,
              webView.url == verifiedURL,
              (200..<300).contains(responseStatus),
              LiveWidgetRenderer.isSameSecureOrigin(saved, verifiedURL),
              !LiveWidgetRenderer.looksLikeLogin(verifiedURL),
              !LoginBrowserModel.looksLikeLogoutURL(verifiedURL),
              !LoginBrowserModel.looksLikeAuthChallengeURL(verifiedURL) else {
            return false
        }
        return true
    }

    private func canRecycleSignedInUnipostDashboard(_ webView: LiveWidgetWebView) -> Bool {
        isKnownSignedInUnipostDashboard(webView)
            && isSynchronouslyEligibleForRefreshRecycle(webView)
    }

    private func recycleWebViewPreservingCover() {
        cancelReclaim()
        cancelVisibleLoginReclaim()
        dropWebView(keepingCover: true)
        methods = [:]
        attempted = true
        retryCount = 0
        unavailableChecks = 0
        status.generation += 1
        status.error = nil
        status.warning = nil
        status.notice = nil
        status.isRetrying = false
        status.isQuietCheck = false
        status.isLoading = true
        Task { @MainActor [weak self] in await self?.prepare() }
    }

    private func retry() {
        attempted = false
        status.error = nil
        status.generation += 1
    }

    private func cancelServiceEntry() {
        serviceEntry?.cancel()
        serviceEntry = nil
        status.isEnteringService = false
    }

    private func dropWebView(keepingCover: Bool = false) {
        cancelServiceEntry()
        cancelVisibleLoginReclaim()
        settlingTicket = nil
        settleTicket += 1
        needsPosition = false
        settledScroll = nil
        urlObservation = nil
        documentURL = nil
        isProvisional = false
        isPosting = false
        historyDepth = 0
        responseStatus = 200
        lastClick = .distantPast
        revealTicket += 1
        revealingTicket = nil
        validated = false
        stale = false
        verifiedURL = nil
        hasEverInteracted = false
        hasEverRevealed = false
        startedSavedRequest = false
        firstSavedRequestEligibleForLoginProof = false
        hasNonWidgetNavigation = false
        hasUsedServiceEntry = false
        confirmedSignedInDashboard = false
        provenFreshEmptyBootstrap = false
        attachedWithConnectedExtension = false
        isAutoRefreshing = false
        autoRefreshLoadsSinceCreate = 0
        widgetReloadCount = 0
        widgetBackItems.removeAllObjects()
        if !keepingCover { removeCover() }
        guard let webView else { return }
        appModel?.extensions.widgetClosed(webView)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.linkHandlerName,
                                                                               contentWorld: Self.linkWorld)
        webView.onUse = nil
        webView.onClick = nil
        webView.menuProvider = nil
        webView.removeFromSuperview()
        self.webView = nil
    }

    // MARK: 만들기와 불러오기

    private func prepare() async {
        guard webView == nil, let appModel else { return }
        let generation = status.generation
        status.isLoading = true
        status.error = nil
        lastLoad = Date()
        do {
            guard BrowserPreferences.validateWebURL(widget.pageAddress) != nil,
                  let url = URL(string: widget.pageAddress) else {
                throw LiveWidgetError("저장된 주소를 열 수 없습니다.")
            }
            let size = NSSize(width: widget.viewportWidth, height: widget.viewportHeight)
            guard size.width >= 8, size.height >= 8, size.width <= 10_000, size.height <= 10_000,
                  widget.width > 0, widget.height > 0, widget.pageZoom > 0 else {
                throw LiveWidgetError("저장된 영역 정보가 올바르지 않습니다. 삭제한 뒤 다시 만들어 주세요.")
            }
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = try await dataStore(for: url, appModel: appModel)
            // 보통 탭처럼 사용자가 허용한 사이트만 스스로 새 창을 열 수 있다.
            configuration.preferences.javaScriptCanOpenWindowsAutomatically = PopupSitePermissions.shared.isAllowed(url: url)
            configuration.preferences.isElementFullscreenEnabled = true
            configuration.mediaTypesRequiringUserActionForPlayback = .all
            // 보통 탭과 같은 광고 차단 상태여야 배치가 같다.
            if appModel.preferences.adBlockingEnabled {
                let list: WKContentRuleList? = await LiveWidgetRenderer.bounded(5) { done in
                    BrowserAdBlocker.shared.getRuleList(.full) { done($0) }
                }
                if let list { configuration.userContentController.add(list) }
            }
            // 네이버 카페 위젯 세션에서만, 실측된 분석/태그/광고 호스트 4곳의 요청을 막는다.
            // 잘린 위젯 세션이고 광고 차단이 켜져 있을 때만 적용하며, 오류나 지연이 있으면 규칙 없이 계속한다.
            if !showsViewport, appModel.preferences.adBlockingEnabled,
               url.scheme == "https", url.host?.lowercased() == "cafe.naver.com",
               let list: WKContentRuleList = await LiveWidgetRenderer.bounded(2, { done in
                   Task { done(await Self.cafeTrackerRuleList()) }
               }) {
                configuration.userContentController.add(list)
            }
            guard generation == status.generation, !isRetired, webView == nil else { return }
            guard canMountNewWebView, parkedLoginSnapshot == nil else {
                removeCover()
                if status.hasPage { status.hasPage = false }
                attempted = false
                status.isLoading = false
                return
            }
            ScrollGestureWeb.prepare(configuration)
            appModel.extensions.attach(to: configuration)
            attachedWithConnectedExtension = appModel.extensions.isConnected
            configuration.userContentController.addUserScript(WKUserScript(
                source: Self.linkScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.linkWorld))
            configuration.userContentController.add(LiveWidgetLinkRelay(self), contentWorld: Self.linkWorld,
                                                    name: Self.linkHandlerName)
            let view = LiveWidgetWebView(frame: NSRect(origin: .zero, size: size), configuration: configuration)
            view.customUserAgent = SessionManager.userAgent
            view.pageZoom = CGFloat(widget.pageZoom)
            view.navigationDelegate = self
            view.uiDelegate = self
            view.alphaValue = 0
            view.onUse = { [weak self] in
                self?.markUsed()
            }
            view.onClick = { [weak self] in
                self?.lastClick = Date()
                self?.hasEverInteracted = true
                self?.cancelVisibleLoginReclaim()
            }
            view.menuProvider = { [weak self] in self?.menuProvider?() }
            urlObservation = view.observe(\.url, options: [.new]) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.urlChanged(view) }
            }
            if let cover, cover.superview === cropView {
                cropView.addSubview(view, positioned: .below, relativeTo: cover)
            } else {
                cropView.addSubview(view)
            }
            webView = view
            // 첫 로드 전에 확장 탭으로 알려야 로딩 완료 때 자동 번역이 적용된다. 영역 편집 창은 원문을 유지한다.
            if !showsViewport { appModel.extensions.widgetOpened(view) }
            if cover == nil { status.hasPage = false }
            layoutWeb()
            loadPinned()
        } catch {
            guard generation == status.generation, !isRetired else { return }
            removeCover()
            if status.hasPage { status.hasPage = false }
            status.problem = nil
            status.isLoading = false
            status.error = error.localizedDescription
        }
    }

    /// 실측된 호스트만 정확히 일치(대안 `|` 없음, 서브도메인 불허)시키는 차단 규칙. 식별자 조회 후 없으면 컴파일한다.
    private static let cafeTrackerRuleIdentifier = "LiveWidget.cafe.naver.com.trackers.v2"
    private static let cafeTrackerHosts = ["ntm.pstatic.net", "nam.veta.naver.com",
                                           "lcs.naver.com", "scv-cafe.io.naver.com"]

    private static func cafeTrackerRuleList() async -> WKContentRuleList? {
        let store = WKContentRuleListStore.default()
        if let found = try? await store?.contentRuleList(forIdentifier: cafeTrackerRuleIdentifier) { return found }
        let rules = cafeTrackerHosts.map { host in
            let escaped = host.replacingOccurrences(of: ".", with: "\\.")
            // 최상위 주소가 카페일 때만, 문서가 아닌 스크립트/raw/ping/fetch 요청만 막는다.
            let trigger: [String: Any] = [
                "url-filter": "^https://\(escaped)/",
                "resource-type": ["script", "raw", "ping", "fetch"],
                "if-top-url": ["^https://cafe\\.naver\\.com/"]
            ]
            return ["trigger": trigger, "action": ["type": "block"]] as [String: Any]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return try? await store?.compileContentRuleList(forIdentifier: cafeTrackerRuleIdentifier,
                                                        encodedContentRuleList: json)
    }

    private func beginPinnedLoadState(_ webView: LiveWidgetWebView) {
        cancelServiceEntry()
        cancelVisibleLoginReclaim()
        settlingTicket = nil
        settleTicket += 1
        touched = false
        used = false
        pinnedLoad = true
        needsPosition = false
        isPosting = false
        lastClick = .distantPast
        lastLoad = Date()
        status.isLoading = true
        status.error = nil
        status.warning = nil
        status.notice = nil
        status.isRetrying = false
        status.isQuietCheck = false
        responseStatus = 200
        firstSavedRequestEligibleForLoginProof = !startedSavedRequest
        startedSavedRequest = true
        confirmedSignedInDashboard = false
        if let existingItem = webView.backForwardList.currentItem,
           !hasEverInteracted, !hasNonWidgetNavigation {
            widgetBackItems.add(existingItem)
            widgetReloadCount += 1
        }
    }

    private func reloadPinnedInPlace() -> Bool {
        guard let webView, isConfirmedSafeFragmentReload(webView), webView.reload() != nil else { return false }
        beginPinnedLoadState(webView)
        return true
    }

    private func loadPinned() {
        guard let webView, let url = URL(string: widget.pageAddress) else { return }
        // 조각(#)이 있는 주소를 같은 문서에 다시 열면 새로 불러오지 않으므로 웹뷰를 새로 만든다.
        if url.fragment != nil, webView.url != nil {
            if cover != nil, !status.isUnavailable {
                recycleWebViewPreservingCover()
                return
            }
            dropWebView()
            status.hasPage = false
            status.isLoading = false
            retry()
            return
        }
        beginPinnedLoadState(webView)
        webView.load(URLRequest(url: url, timeoutInterval: 30))
    }

    /// 보통 탭과 같은 연결 경로·로그인 저장소를 쓴다. 연결 방식이 어긋나면 다른 연결로 열지 않고 실패한다.
    private func dataStore(for url: URL, appModel: AppModel) async throws -> WKWebsiteDataStore {
        let session = appModel.session
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.whenClearFinished { continuation.resume() }
        }
        route = appModel.route(forHost: url.host)
        let manager: ConnectionManager? = route == .assist ? appModel.prepareAssistRoute() : nil
        if let manager {
            let deadline = Date().addingTimeInterval(8)
            while !manager.isReady, manager.isStarting, Date() < deadline {
                try await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        let proxy = manager?.webProxyConfiguration()
        if route == .assist && proxy == nil {
            throw LiveWidgetError("HTTPS 연결 도움이 준비되지 않아 페이지를 열지 않았습니다.")
        }
        guard !session.isClearing else { throw LiveWidgetError("세션을 지우는 중입니다. 끝난 뒤 새로 고침해 주세요.") }
        let mode: Int? = manager?.generation
        let mismatch = "연결 방식이 바뀌었습니다. 브라우저에서 원본 페이지를 한 번 연 뒤 새로 고침해 주세요."
        if appModel.isPrimaryRoute(route) {
            if session.hasPrimaryStore && session.proxyGeneration != mode { throw LiveWidgetError(mismatch) }
            return session.ensureStore(proxy: proxy, generation: mode)
        }
        if session.alternateStore != nil && session.alternateProxyGeneration != mode { throw LiveWidgetError(mismatch) }
        return session.ensureAlternateStore(proxy: proxy, generation: mode)
    }

    /// 지금 웹뷰의 저장소·연결이 보통 탭이 쓸 것과 같은지(아무것도 만들거나 시작하지 않는다).
    fileprivate var isCurrent: Bool {
        guard let appModel, let webView, let host = URL(string: widget.url)?.host,
              appModel.route(forHost: host) == route else { return false }
        let manager = appModel.connectionManager(for: route)
        let primary = appModel.isPrimaryRoute(route)
        let store = primary ? appModel.session.dataStore : appModel.session.alternateStore
        let generation = primary ? appModel.session.proxyGeneration : appModel.session.alternateProxyGeneration
        return store === webView.configuration.websiteDataStore && generation == manager?.generation
    }

    // MARK: 영역 맞춤

    /// 고정 화면: 저장한 배치(CSS 크기)를 그대로 두고 확대 비율만 바꿔 선택 영역이 카드를 채우게 한다.
    private func layoutWeb() {
        guard let webView, cropView.bounds.width >= 1, cropView.bounds.height >= 1 else { return }
        let zoom: CGFloat
        let frame: NSRect
        if showsViewport {
            zoom = CGFloat(widget.pageZoom)
            frame = cropView.bounds
        } else {
            zoom = cropView.bounds.width / CGFloat(widget.width)
            let scale = zoom / CGFloat(widget.pageZoom)
            frame = NSRect(x: -origin.x * zoom, y: -origin.y * zoom,
                           width: CGFloat(widget.viewportWidth) * scale, height: CGFloat(widget.viewportHeight) * scale)
        }
        if let cover, cover.frame.size != cropView.bounds.size { removeCover() }
        // 칸 크기가 한 번에 크게 달라지면 새 배치가 그려질 때까지 가린다.
        if !showsViewport, webView.alphaValue > 0, abs(frame.width - webView.frame.width) > webView.frame.width * 0.1 {
            mask()
        }
        if abs(webView.pageZoom - zoom) > 0.0001 { webView.pageZoom = zoom }
        if webView.frame != frame { webView.frame = frame }
        if webView.alphaValue == 0 { reveal() }
    }

    private func mask() {
        revealTicket += 1
        webView?.alphaValue = 0
    }

    private func removeCover() {
        cover?.image = nil
        cover?.removeFromSuperview()
        cover = nil
    }

    /// 확인된 문서를, 칸이 창에 붙어 크기가 정해지고 그 배치가 그려진 뒤에만 보인다.
    private func reveal() {
        guard validated, !status.isUnavailable, let webView, cropView.window != nil,
              cropView.bounds.width >= 1, cropView.bounds.height >= 1 else { return }
        if webView.alphaValue > 0 {
            hasEverRevealed = true
            removeCover()
            if !status.hasPage { status.hasPage = true }
            return
        }
        guard revealingTicket != revealTicket else { return }
        revealingTicket = revealTicket
        let ticket = revealTicket
        Task { @MainActor [weak self, weak webView] in
            guard let webView else { return }
            var corrections = 0
            while true {
                let frame = webView.frame
                await LiveWidgetRenderer.presented(webView)
                guard let self, ticket == self.revealTicket, webView === self.webView else { return }
                guard webView.frame == frame else { continue }
                // 그려진 뒤의 실제 위치가 다르면 배치를 옮기고, 새 배치가 그려진 뒤 다시 잰다.
                guard corrections < 5, await self.realign(webView) else { break }
                corrections += 1
            }
            guard let self, ticket == self.revealTicket, webView === self.webView else { return }
            self.revealingTicket = nil
            guard self.validated, !self.status.isUnavailable, self.cropView.window != nil else { return }
            webView.alphaValue = 1
            self.hasEverRevealed = true
            self.removeCover()
            if !self.status.hasPage { self.status.hasPage = true }
        }
    }

    /// 스크롤하지 않고 실제 위치를 다시 재서 배치를 맞춘다. 배치를 옮겼으면 true.
    /// 영역 편집 창과 사용자가 만진 화면은 그대로 둔다.
    private func realign(_ webView: WKWebView) async -> Bool {
        guard !showsViewport, !touched, !used else { return false }
        let ticket = settleTicket
        let arguments: [String: Any] = [
            "anchored": anchored, "selector": widget.anchor ?? "", "dx": widget.anchorDX, "dy": widget.anchorDY,
            "documentX": widget.documentX, "documentY": widget.documentY
        ]
        guard let value = await LiveWidgetRenderer.evaluate(webView, LiveWidgetRenderer.readScript, arguments: arguments),
              ticket == settleTicket, webView === self.webView, !touched, !used,
              let left = LiveWidgetRenderer.number(value["left"]), let top = LiveWidgetRenderer.number(value["top"]),
              let viewWidth = LiveWidgetRenderer.number(value["viewWidth"]),
              let viewHeight = LiveWidgetRenderer.number(value["viewHeight"]),
              let x = LiveWidgetRenderer.number(value["scrollX"]),
              let y = LiveWidgetRenderer.number(value["scrollY"]) else { return false }
        settledScroll = CGPoint(x: x, y: y)
        let next = regionOrigin(left: left, top: top, viewWidth: viewWidth, viewHeight: viewHeight)
        guard abs(next.x - origin.x) > 0.5 || abs(next.y - origin.y) > 0.5 else { return false }
        origin = next
        layoutWeb()
        return true
    }

    private func regionOrigin(left: Double, top: Double, viewWidth: Double, viewHeight: Double) -> CGPoint {
        CGPoint(x: max(0, min(left, viewWidth - widget.width)), y: max(0, min(top, viewHeight - widget.height)))
    }

    /// 다시 불러오는 동안 보일 지금 영역의 그림. 확인에 실패하거나 칸이 달라지면 바로 버린다.
    private func holdFrame(_ webView: WKWebView) async {
        guard !showsViewport, webView.alphaValue > 0 else { return }
        hasEverRevealed = true
        let generation = status.generation
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.convert(cropView.bounds, from: cropView).intersection(webView.bounds)
        configuration.afterScreenUpdates = false
        guard configuration.rect.width >= 1, configuration.rect.height >= 1 else { return }
        let size = cropView.bounds.size
        let image: NSImage? = await LiveWidgetRenderer.bounded(1) { done in
            webView.takeSnapshot(with: configuration) { image, _ in done(image) }
        }
        guard let image, status.generation == generation, webView === self.webView,
              cropView.bounds.size == size, !status.isUnavailable else { return }
        removeCover()
        let view = LiveWidgetCoverView(frame: cropView.bounds)
        view.imageScaling = .scaleAxesIndependently
        view.image = image
        cropView.addSubview(view)
        cover = view
    }

    private func finishLoad() {
        reveal()
        if pinnedLoad || status.updatedAt == nil { status.updatedAt = Date() }
        pinnedLoad = false
        status.isLoading = false
        status.isQuietCheck = false
        if status.problem == nil {
            retryCount = 0
            unavailableChecks = 0
            parkedCookieRetryCount = 0
            parkedFallbackCount = 0
            lastParkedCookieWake = .distantPast
        }
        scheduleReclaimIfNeeded()
    }

    private func showProblem(_ problem: Problem) {
        if status.problem != problem { status.problem = problem }
        firstSavedRequestEligibleForLoginProof = false
        confirmedSignedInDashboard = false
        provenFreshEmptyBootstrap = false
        validated = false
        verifiedURL = nil
        settledScroll = nil
        mask()
        removeCover()
        if status.hasPage { status.hasPage = false }
    }

    /// 저장한 주소를 GET 으로 다시 연다. 그 사이 다른 불러오기가 시작되면 그만둔다.
    private func scheduleRetry(limit: Int = .max) {
        guard !showsViewport, webView != nil, retryCount < min(limit, Self.retryDelays.count) else { return }
        cancelVisibleLoginReclaim()
        let delay = Self.retryDelays[retryCount]
        retryCount += 1
        status.isRetrying = true
        let ticket = settleTicket
        let generation = status.generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, ticket == self.settleTicket, generation == self.status.generation,
                  self.webView != nil, self.status.isRetrying else { return }
            self.status.isRetrying = false
            if self.isCurrent { self.loadPinned() } else { self.reset() }
        }
    }

    /// 새 문서마다 한 번: 늦게 채워지는 페이지를 위해 위치가 두 번 연속 같아질 때까지 맞춘다. 사용자가 만지면 멈춘다.
    private func settle() {
        guard serviceEntry == nil, let saved = URL(string: widget.url) else { return }
        cancelVisibleLoginReclaim()
        settleTicket += 1
        let ticket = settleTicket
        settlingTicket = ticket
        status.isRetrying = false
        let arguments: [String: Any] = [
            "scrollX": widget.scrollX, "scrollY": widget.scrollY,
            "documentX": widget.documentX, "documentY": widget.documentY,
            "selector": widget.anchor ?? "", "dx": widget.anchorDX, "dy": widget.anchorDY,
            "rw": widget.width, "rh": widget.height,
            "purpose": LiveWidgetRenderer.dashboardPurpose(saved)
        ]
        let expectedWidth = widget.viewportWidth / max(0.1, widget.pageZoom)
        Task { @MainActor [weak self] in
            defer {
                if let self, ticket == self.settlingTicket {
                    self.settlingTicket = nil
                }
            }
            let start = Date()
            var previous: [Double] = []
            var positioned = false
            var passes = 0
            while Date().timeIntervalSince(start) < 10 {
                // 첫 확인은 바로, 처음 2초는 촘촘히 본다.
                let pause: UInt64 = passes == 0 ? 100 : (Date().timeIntervalSince(start) < 2 ? 300 : 700)
                passes += 1
                try? await Task.sleep(nanoseconds: pause * 1_000_000)
                guard let self, ticket == self.settleTicket, let webView = self.webView else { return }
                if self.touched { break }
                guard let value = await LiveWidgetRenderer.evaluate(webView, LiveWidgetRenderer.positionScript,
                                                                    arguments: arguments) else { continue }
                guard ticket == self.settleTicket, webView === self.webView else { return }
                if self.touched { break }
                let found = (value["found"] as? Bool) ?? false
                let complete = (value["complete"] as? Bool) ?? false
                let parsed = (value["parsed"] as? Bool) ?? false
                let login = (value["login"] as? Bool) ?? false
                let elapsed = Date().timeIntervalSince(start)
                // 아직 그려지는 문서는 판단하지 않는다. 찾던 요소나 로그인 칸이 보이면 바로 판단한다.
                let conclusive = (parsed && (found || login))
                    || (complete && (self.widget.anchor == nil || elapsed > 0.7)) || elapsed > 1.5
                guard conclusive else { continue }
                positioned = true
                let current = [LiveWidgetRenderer.number(value["left"]) ?? 0, LiveWidgetRenderer.number(value["top"]) ?? 0,
                               LiveWidgetRenderer.number(value["pageHeight"]) ?? 0, found ? 1 : 0,
                               (value["authed"] as? Bool) == true ? 1 : 0, (value["inRegion"] as? Bool) == true ? 1 : 0]
                // 노출은 스크롤 없이 잰 위치가 두 번 연속 같고, 찾던 요소, 저장한 화면 폭이 맞을 때(늦으면 3초 뒤의 값으로).
                // 스크롤은 늦게 반영될 수 있어, 옮긴 직후의 값은 다음 확인에서 다시 재기 전까지 믿지 않는다.
                let viewWidth = LiveWidgetRenderer.number(value["viewWidth"]) ?? 0
                let moved = (value["moved"] as? Bool) ?? true
                // 문서에 있지만 숨겨진 요소는 저장 좌표를 보이기 전에 더 기다린다.
                let hidden = (value["hidden"] as? Bool) ?? false
                let stable = !moved && current == previous
                    && (elapsed > (hidden ? 6 : 3) || ((self.widget.anchor == nil || found) && abs(viewWidth - expectedWidth) <= 24))
                self.apply(value, saved: saved, url: webView.url, stable: stable)
                if current == previous {
                    if self.status.problem == nil {
                        let anchorSettled = self.widget.anchor == nil || found || elapsed > 6
                        if elapsed > 2, anchorSettled, complete, !moved { break }
                    } else if elapsed > (self.status.problem == .changed ? 8 : 4), complete || elapsed > 8 {
                        // 늦게 채워지는 내용은 잠깐 기다리고, 그 뒤의 이동은 `didCommit`·`urlChanged` 가 다시 맞춘다.
                        break
                    }
                }
                previous = current
            }
            guard let self, ticket == self.settleTicket, let webView = self.webView else { return }
            // 위치를 읽지 못한 화면(이전 값 포함)은 보이지 않는다.
            if !positioned, !self.touched {
                if webView.window == nil {
                    // 화면에 붙을 때 다시 맞춘다.
                    self.needsPosition = true
                    webView.alphaValue = 0
                    self.status.hasPage = false
                    self.status.isLoading = false
                    self.scheduleReclaimIfNeeded()
                    return
                }
                self.showProblem(.unreadable)
            }
            // 위치가 계속 움직이는 문서도 확인이 끝나면 마지막 위치로 보인다.
            if positioned, self.status.problem == nil {
                self.validated = true
                self.hasEverRevealed = true
                self.recordFreshEmptyBootstrapIfProven()
                // 이미 보이는 카드는 마지막 배치가 그려진 뒤 위치를 한 번 더 잰다.
                if webView.alphaValue > 0 {
                    await LiveWidgetRenderer.presented(webView)
                    _ = await self.realign(webView)
                    guard ticket == self.settleTicket, webView === self.webView else { return }
                }
            }
            if ticket == self.settlingTicket { self.settlingTicket = nil }
            self.finishLoad()
            switch self.status.problem {
            case nil: self.enteredService = false
            case .changed? where self.enterService(): break
            case .login?, .changed?: self.scheduleRetry(limit: 1)
            default: self.scheduleRetry()
            }
            if self.status.problem == .login, !self.status.isRetrying, self.retryCount >= 1 {
                self.scheduleVisibleLoginReclaimIfNeeded()
            }
        }
    }

    /// 저장한 전자결재 대시보드가 포털로 돌려보내졌으면 서비스 링크를 한 번 누른 뒤 저장한 주소를 다시 연다.
    private func enterService() -> Bool {
        guard !showsViewport, !enteredService, serviceEntry == nil, let appModel,
              let webView, webView.window != nil, (200..<300).contains(responseStatus),
              let saved = URL(string: widget.pageAddress), LiveWidgetServiceEntry.isWorkflowDashboard(saved),
              let current = webView.url, LiveWidgetServiceEntry.isPortal(current) else { return false }
        cancelVisibleLoginReclaim()
        let currentRoute = route
        let generation = status.generation
        serviceEntry = LiveWidgetServiceEntry.start(
            webView: webView,
            allows: { [weak appModel] url in appModel?.route(forHost: url.host, inherited: currentRoute) == currentRoute },
            prepare: { [weak appModel] url, store in
                guard let host = url.host else { return }
                await appModel?.session.restoreSessionCookiesIfNeeded(forHost: host, store: store)
            },
            onClick: { [weak self, weak webView] in
                guard let self, self.status.generation == generation, webView === self.webView else { return }
                self.enteredService = true
                self.hasUsedServiceEntry = true
                self.status.isEnteringService = true
            },
            completion: { [weak self, weak webView] outcome in
                guard let self, self.status.generation == generation, webView === self.webView else { return }
                self.serviceEntry = nil
                self.status.isEnteringService = false
                switch outcome {
                case .clicked: self.loadPinned()
                case .notClicked: self.scheduleRetry(limit: 1)
                }
            })
        guard serviceEntry != nil else { return false }
        // 서비스를 여는 동안의 이동은 카드의 화면 확인이 따라가지 않는다.
        documentURL = nil
        return true
    }

    private func apply(_ value: [String: Any], saved: URL, url: URL?, stable: Bool) {
        guard let left = LiveWidgetRenderer.number(value["left"]), let top = LiveWidgetRenderer.number(value["top"]),
              let viewWidth = LiveWidgetRenderer.number(value["viewWidth"]),
              let viewHeight = LiveWidgetRenderer.number(value["viewHeight"]) else { return }
        let found = (value["found"] as? Bool) ?? false
        let login = (value["login"] as? Bool) ?? false
        let same = url.map { LiveWidgetRenderer.isSamePage(saved, $0) && LiveWidgetRenderer.keepsRoute(saved, $0) } ?? false
        // 알려진 대시보드는 같은 서비스의 다른 경로로 옮겨져도, 로그인 표시와 내용(영역 안의 용도 글자, 또는
        // 저장한 요소와 문서의 용도 글자)이 있으면 인정한다. 영역 편집 창은 문서의 용도 글자면 된다.
        let ruled = !LiveWidgetRenderer.dashboardPurpose(saved).isEmpty
        let inPage = (value["inPage"] as? Bool) == true
        let content = showsViewport ? inPage : (value["inRegion"] as? Bool) == true || (found && inPage)
        let redirected = ruled && !same && !login && content && (value["authed"] as? Bool) == true
            && (200..<300).contains(responseStatus)
            && (url.map { LiveWidgetRenderer.isSameSecureOrigin(saved, $0) } ?? false)
        let asksLogin = login || (ruled && (value["prompt"] as? Bool) == true)
            || (!same && (url.map { LiveWidgetRenderer.looksLikeLogin($0) } ?? false))
        let problem: Problem?
        if !found, responseStatus == 401 || responseStatus == 403 {
            problem = .login
        } else if !found, [408, 429, 500, 502, 503, 504].contains(responseStatus) {
            problem = .failed("서버 응답 오류(\(responseStatus))")
        } else if login && !(found && widget.anchor?.contains("#") == true) {
            // 같은 주소에 그린 로그인 화면은 구조만 따라간 selector 가 맞아도 보이지 않는다.
            problem = .login
        } else if ruled && (value["prompt"] as? Bool) == true {
            // 비밀번호 칸 없이 ‘로그인’ 단추만 있는 로그아웃 화면.
            problem = .login
        } else if !same && !redirected {
            // 다른 화면은 selector 가 맞아도 저장한 화면으로 보지 않는다.
            problem = asksLogin ? .login : .changed
        } else {
            problem = nil
        }
        if let problem {
            showProblem(problem)
        } else {
            if status.problem != nil { status.problem = nil }
            let parts = (value["background"] as? [Any])?.compactMap { LiveWidgetRenderer.number($0) } ?? []
            let surround = parts.count == 3
                ? Color(.sRGB, red: parts[0] / 255, green: parts[1] / 255, blue: parts[2] / 255) : nil
            if status.surround != surround { status.surround = surround }
            let outside = left < -2 || top < -2 || left + widget.width > viewWidth + 2 || top + widget.height > viewHeight + 2
            anchored = (value["anchored"] as? Bool) ?? false
            origin = regionOrigin(left: left, top: top, viewWidth: viewWidth, viewHeight: viewHeight)
            status.warning = outside ? "저장한 영역을 찾지 못했습니다. 페이지 구성이 바뀌었을 수 있습니다."
                : (widget.anchor != nil && !found ? "원래 요소를 찾지 못해 저장한 좌표를 보여 줍니다." : nil)
            settledScroll = CGPoint(x: LiveWidgetRenderer.number(value["scrollX"]) ?? 0,
                                    y: LiveWidgetRenderer.number(value["scrollY"]) ?? 0)
            verifiedURL = url
            hasEverRevealed = true
            confirmedSignedInDashboard = ruled
                && !login
                && (value["prompt"] as? Bool) != true
                && (value["authed"] as? Bool) == true
                && (200..<300).contains(responseStatus)
                && (url.map {
                    LiveWidgetRenderer.isSameSecureOrigin(saved, $0)
                        && !LiveWidgetRenderer.looksLikeLogin($0)
                        && !LoginBrowserModel.looksLikeLogoutURL($0)
                        && !LoginBrowserModel.looksLikeAuthChallengeURL($0)
                } ?? false)
            if stable {
                validated = true
                recordFreshEmptyBootstrapIfProven()
            }
        }
        layoutWeb()
        reveal()
    }

    private func recordFreshEmptyBootstrapIfProven() {
        guard isUnipostDashboard,
              confirmedSignedInDashboard,
              firstSavedRequestEligibleForLoginProof,
              !hasUsedServiceEntry,
              !hasEverInteracted,
              !hasNonWidgetNavigation,
              isCurrent,
              appModel?.session.isClearing != true else { return }
        firstSavedRequestEligibleForLoginProof = false
        provenFreshEmptyBootstrap = true
    }

    // MARK: WKNavigationDelegate

    private func owns(_ view: WKWebView) -> Bool { view === webView }

    private static let tabsFullMessage = "열린 탭이 많아 새 탭을 열지 못했습니다. 탭을 닫고 다시 눌러 주세요."

    /// 보통 탭 하나를 지금 탭 뒤에 열어 선택하고 라운지를 걷는다. 카드의 웹뷰는 그대로 남는다.
    private func openInBrowser(_ url: URL) {
        lastClick = .distantPast
        guard let appModel, BrowserWebAddress.isWeb(url.absoluteString) else { return }
        guard appModel.loungeTabRoom > 0 else {
            status.error = Self.tabsFullMessage
            return
        }
        lastTransfer = Date()
        status.notice = nil
        appModel.openLoungeLinks([LoungeLink(title: widget.title, url: url.absoluteString)])
    }

    /// 새 탭으로 옮길 수 없는 이동. 방금 탭을 연 클릭에 뒤따른 이동은 알리지 않는다.
    private func block(_ message: String) {
        if Date().timeIntervalSince(lastTransfer) > Self.clickNavigationInterval { status.notice = message }
    }

    /// 사용자가 보낸 양식의 결과를 보이는 웹뷰를 그대로 보통 탭으로 넘긴다(다시 보내지 않는다).
    /// 카드는 다음에 보일 때 저장한 주소로 새 웹뷰를 만든다.
    private func handOver(_ view: LiveWidgetWebView, method: String) -> Bool {
        guard !showsViewport, view === webView, let appModel else { return false }
        let currentRoute = route
        let mode = appModel.connectionManager(for: currentRoute)?.generation
        let primary = appModel.isPrimaryRoute(currentRoute)
        let tab = appModel.openWidgetTab { tab in
            // 이 카드의 처리기를 먼저 떼어 탭의 것만 남긴다. 지금 문서의 링크 가로채기도 끈다.
            view.configuration.userContentController.removeScriptMessageHandler(forName: Self.linkHandlerName,
                                                                              contentWorld: Self.linkWorld)
            view.evaluateJavaScript("window.hanLiveWidgetOff = true;", in: nil, in: Self.linkWorld) { _ in }
            view.evaluateJavaScript("window.hanLiveWidgetThemeOff = true;", in: nil, in: Self.themeWorld) { _ in }
            self.applyTheme(nil, to: view)
            view.onUse = nil
            view.onClick = nil
            view.menuProvider = nil
            view.removeFromSuperview()
            appModel.extensions.widgetClosed(view) // 같은 웹뷰가 두 탭이 되지 않게 먼저 뗀다.
            view.alphaValue = 1
            view.pageZoom = 1
            return tab.adoptLiveView(view, mode: mode, route: currentRoute, primaryStore: primary, method: method)
        }
        guard tab != nil else {
            appModel.extensions.widgetOpened(view)
            return false
        }
        lastTransfer = Date()
        urlObservation = nil
        webView = nil
        dropWebView()
        methods = [:]
        status.hasPage = false
        status.isLoading = false
        status.notice = nil
        status.problem = nil
        status.isRetrying = false
        retry()
        return true
    }

    private static let moveNotice = "페이지가 다른 화면으로 이동하려 했습니다."

    /// 저장한 화면을 처음부터 다시 연다. 불러오는 동안에는 다른 화면을 보이지 않는다.
    private func restorePinned() {
        validated = false
        mask()
        removeCover()
        status.hasPage = false
        loadPinned()
    }

    private func refuse(_ view: WKWebView, _ message: String) {
        status.error = message
        if view === webView { status.isLoading = false }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard owns(webView), let appModel, let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased() else { return .cancel }
        let isWeb = scheme == "http" || scheme == "https"
        guard let target = navigationAction.targetFrame else {
            // 새 창 요청: createWebViewWith 가 판단한다.
            return isWeb || url.absoluteString == "about:blank" ? .allow : .cancel
        }
        let method = navigationAction.request.httpMethod?.uppercased() ?? "GET"
        let type = navigationAction.navigationType
        if !target.isMainFrame {
            // 이미 보이던 프레임 안의 누른 이동도 새 탭에서 연다(처음 채우는 프레임은 그대로).
            if method == "GET", isWeb,
               let shown = target.request.url, shown.scheme == "http" || shown.scheme == "https",
               isUserNavigation(type, from: shown, to: url) {
                openInBrowser(url)
                return .cancel
            }
            return isWeb || ["about", "data", "blob"].contains(scheme) ? .allow : .cancel
        }
        if url.absoluteString == "about:blank" { return .allow }
        guard isWeb else {
            refuse(webView, "다른 앱이나 파일을 여는 요청은 막았습니다.")
            return .cancel
        }
        if navigationAction.navigationType == .formResubmitted
            || (navigationAction.navigationType == .backForward && method != "GET") {
            refuse(webView, "양식을 자동으로 다시 보내지 않았습니다.")
            return .cancel
        }
        guard isCurrent else {
            Task { @MainActor [weak self] in self?.reset() }
            return .cancel
        }
        if type == .backForward || type == .formSubmitted || type == .formResubmitted
            || (type == .linkActivated && serviceEntry == nil) {
            hasNonWidgetNavigation = true
        }
        let clicked = documentURL.map { isUserNavigation(type, from: $0, to: url) } ?? false
        guard appModel.route(forHost: url.host, inherited: route) == route else {
            if method == "GET", type == .linkActivated || clicked {
                openInBrowser(url)
            } else {
                refuse(webView, "다른 연결로 열도록 설정된 사이트라 카드 안에서는 열지 않았습니다. ‘원본 열기’를 사용해 주세요.")
            }
            return .cancel
        }
        if navigationAction.shouldPerformDownload {
            if method == "GET", hasRecentClick { openInBrowser(url) }
            else { refuse(webView, "이 파일은 ‘원본 열기’에서 받아 주세요.") }
            return .cancel
        }
        // 저장한 화면을 불러오는 중이거나 서버가 돌려 보내는 중.
        let continuing = isProvisional || (pinnedLoad && !hasRecentClick)
        if method != "GET" {
            // POST 는 사용자가 보낸 것만 그대로 진행하고(다시 보내지 않는다), 결과는 `didCommit` 에서 가른다.
            if hasRecentClick {
                // 결과를 담을 탭 자리가 없으면 보내기 전에 알린다(보낸 뒤 결과를 잃지 않게).
                if appModel.loungeTabRoom == 0, let saved = URL(string: widget.url),
                   !LiveWidgetRenderer.isSamePage(saved, url) {
                    refuse(webView, Self.tabsFullMessage)
                    return .cancel
                }
                lastClick = .distantPast
                isPosting = true
            } else if !continuing {
                block(Self.moveNotice)
                return .cancel
            }
        } else if clicked {
            // 누른 것 때문에 다른 화면으로 가는 이동(onclick·location·GET 양식 포함)은 새 탭에서 연다.
            openInBrowser(url)
            return .cancel
        } else if !continuing, type != .reload, type != .backForward, !LiveWidgetRenderer.looksLikeLogin(url),
                  let saved = URL(string: widget.url), !LiveWidgetRenderer.isSamePage(saved, url),
                  documentURL.map({ Self.document($0) != Self.document(url) }) ?? false {
            // 누르지 않은 이동으로는 탭을 열지 않고 고정한 화면을 지킨다.
            block(Self.moveNotice)
            return .cancel
        }
        if scheme == "https", let host = url.host {
            // 보통 탭과 같은 로그인 유지(세션 쿠키 복원).
            let store = webView.configuration.websiteDataStore
            await appModel.session.restoreSessionCookiesIfNeeded(forHost: host, store: store)
            guard owns(webView) else { return .cancel }
        }
        if method != "GET" || hasRecentClick || clicked || !startedSavedRequest {
            hasNonWidgetNavigation = true
        }
        if hasRecentClick || clicked {
            hasEverInteracted = true
        }
        methods[ObjectIdentifier(webView)] = method
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, webView === self.webView {
            // 응답은 그대로 받는다. 저장한 요소가 없을 때만 오류 화면으로 본다.
            responseStatus = (navigationResponse.response as? HTTPURLResponse)?.statusCode ?? 200
        }
        guard !navigationResponse.canShowMIMEType else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        guard navigationResponse.isForMainFrame, webView === self.webView else { return }
        isPosting = false
        refuse(webView, "이 파일은 ‘원본 열기’에서 받아 주세요.")
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView {
            isProvisional = true
            cancelVisibleLoginReclaim()
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === self.webView, let saved = URL(string: widget.url) else { return }
        cancelVisibleLoginReclaim()
        settlingTicket = nil
        isProvisional = false
        documentURL = webView.url
        historyDepth = webView.backForwardList.backList.count
        settleTicket += 1
        touched = false
        needsPosition = false
        status.error = nil
        status.warning = nil
        let same = webView.url.map { LiveWidgetRenderer.isSamePage(saved, $0) } ?? false
        if isPosting {
            isPosting = false
            // 다른 화면이 된 결과는 이 웹뷰째 새 탭으로 넘긴다. 넘기지 못하면 카드에 그대로 둔다.
            if !same, let view = webView as? LiveWidgetWebView {
                if handOver(view, method: methods[ObjectIdentifier(view)] ?? "POST") { return }
                status.error = Self.tabsFullMessage
            }
        }
        // 새 문서는 같은 주소여도 확인과 위치 맞춤이 끝날 때까지 가린다.
        confirmedSignedInDashboard = false
        validated = false
        verifiedURL = nil
        mask()
        if cover == nil, status.hasPage { status.hasPage = false }
        status.isLoading = true
        if let activeTheme { applyTheme(activeTheme, to: webView) }
        settle()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        if let activeTheme { applyTheme(activeTheme, to: webView) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(webView, error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        cancelVisibleLoginReclaim()
        settlingTicket = nil
        settleTicket += 1
        pinnedLoad = false
        refuse(webView, "페이지가 중단되었습니다. 새로 고침해 주세요.")
        showProblem(.failed("페이지가 중단되었습니다"))
        scheduleRetry()
        scheduleReclaimIfNeeded()
    }

    private func fail(_ view: WKWebView, _ error: Error) {
        let failure = error as NSError
        guard view === webView else { return }
        removeCover()
        isProvisional = false
        isPosting = false
        // 페이지가 스스로 다음 이동을 시작한 취소는 실패가 아니다.
        if failure.code == NSURLErrorCancelled { return }
        status.isLoading = false
        // 위의 정책이 막은 이동(WebKit 102)은 이미 이유를 남겼다.
        let refused = failure.domain == "WebKitErrorDomain" && failure.code == 102
        if !refused { status.error = "페이지를 불러오지 못했습니다: \(error.localizedDescription)" }
        // 저장한 화면을 다시 열지 못했으면 이전 값을 남겨 보이지 않는다.
        // 사용자가 누른 것(받기 등)을 막은 경우는 보던 화면을 그대로 둔다.
        guard pinnedLoad, !(refused && touched) else {
            scheduleReclaimIfNeeded()
            return
        }
        pinnedLoad = false
        settleTicket += 1
        showProblem(.failed(status.error ?? "페이지를 불러오지 못했습니다"))
        let transient = [NSURLErrorTimedOut, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost,
                         NSURLErrorNetworkConnectionLost, NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet]
        if failure.domain == NSURLErrorDomain, transient.contains(failure.code) { scheduleRetry() }
        scheduleReclaimIfNeeded()
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // 누르지 않은 새 창은 사이트가 허용되어 있어도 탭을 열지 않는다.
        guard webView === self.webView, isCurrent, hasRecentClick else { return nil }
        used = true
        hasEverInteracted = true
        let url = navigationAction.request.url
        let raw = url?.absoluteString ?? ""
        let isBlank = raw.isEmpty || raw == "about:blank"
        if !isBlank {
            guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
            if (navigationAction.request.httpMethod?.uppercased() ?? "GET") == "GET" {
                openInBrowser(url)
                return nil
            }
        }
        // 주소 없이 연 창(이어서 `location`·양식)과 양식의 새 창: WebKit 이 원래 요청을 새 탭의 웹뷰에서 한 번만 보낸다.
        lastClick = .distantPast
        guard let appModel else { return nil }
        if !isBlank, appModel.route(forHost: url?.host, inherited: route) != route {
            status.error = "다른 연결로 열도록 설정된 사이트라 새 창을 열지 않았습니다. ‘원본 열기’를 사용해 주세요."
            return nil
        }
        guard appModel.loungeTabRoom > 0 else {
            status.error = Self.tabsFullMessage
            return nil
        }
        let currentRoute = route
        let mode = appModel.connectionManager(for: currentRoute)?.generation
        let primary = appModel.isPrimaryRoute(currentRoute)
        let openerController = webView.configuration.userContentController
        var popup: WKWebView?
        _ = appModel.openWidgetTab { tab in
            popup = tab.adoptPopup(configuration: configuration, openerUCC: openerController,
                                   targetURL: isBlank ? nil : url, mode: mode, route: currentRoute, primaryStore: primary)
            return popup != nil
        }
        if popup != nil {
            lastTransfer = Date()
            status.notice = nil
        } else {
            status.error = "새 창을 열지 못했습니다. 다시 눌러 주세요."
        }
        return popup
    }

    // MARK: 누른 이동

    private var hasRecentClick: Bool { Date().timeIntervalSince(lastClick) < Self.clickNavigationInterval }

    /// `#/`·`#!` 는 화면 주소로 쓰는 조각이다. 그 밖의 조각 이동은 같은 문서 안의 스크롤이다.
    private static func isRouteFragment(_ fragment: String?) -> Bool {
        fragment.map { $0.hasPrefix("/") || $0.hasPrefix("!") } ?? false
    }

    private static func document(_ url: URL) -> Substring { url.absoluteString.prefix { $0 != "#" } }

    /// 누른 뒤 시작한, 다른 문서(검색어 포함)나 `#/` 화면으로 가는 이동.
    private func isUserNavigation(_ type: WKNavigationType, from current: URL, to url: URL) -> Bool {
        guard hasRecentClick, type != .reload, type != .backForward,
              current.absoluteString != url.absoluteString else { return false }
        return Self.document(current) != Self.document(url) || Self.isRouteFragment(url.fragment)
    }

    /// SPA 의 `pushState`·`replaceState` 는 이동 정책을 거치지 않는다. 누른 직후 화면 주소가 바뀌면 새 탭에서 열고
    /// 카드는 고정한 화면으로 돌린다. 검색어만 바꾸고 방문 기록을 남기지 않는 `replaceState` 는 카드 안의 동작으로 둔다.
    private func urlChanged(_ view: WKWebView) {
        guard view === webView, !isProvisional, let current = documentURL, let url = view.url,
              url != current, url.scheme == current.scheme, url.host == current.host else { return }
        documentURL = url
        let routed = url.path != current.path
            || (url.fragment != current.fragment && Self.isRouteFragment(url.fragment))
        let queried = url.query != current.query
        guard routed || queried else { return }
        let clicked = hasRecentClick
        let click = lastClick
        Task { @MainActor [weak self, weak view] in
            // 방문 기록이 갱신된 뒤에 읽는다.
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard let self, let view, view === self.webView, view.url == url else { return }
            let depth = view.backForwardList.backList.count
            let pushed = depth > self.historyDepth
            self.historyDepth = depth
            if clicked {
                self.hasEverInteracted = true
                self.hasNonWidgetNavigation = true
                // 이 클릭이 이미 탭을 열었으면 하나 더 열지 않는다.
                guard routed || pushed, click == self.lastClick else { return }
                self.openInBrowser(url)
                if pushed, view.canGoBack { view.goBack() } else { self.restorePinned() }
            } else {
                if pushed, !self.pinnedLoad {
                    self.hasNonWidgetNavigation = true
                }
                if !self.pinnedLoad, let saved = URL(string: self.widget.url),
                   self.status.isUnavailable || !LiveWidgetRenderer.isSamePage(saved, url) {
                    // 스스로 다른 화면이 되었거나 저장한 화면으로 돌아온 문서: 저장한 영역이 있는지 다시 확인한다.
                    if !LiveWidgetRenderer.isSamePage(saved, url) {
                        self.validated = false
                        self.touched = false
                        self.mask()
                        self.removeCover()
                    }
                    self.settle()
                }
            }
        }
    }

    /// 카드에서 누른 링크: 카드의 주소·입력·스크롤은 두고 브라우저의 새 탭에서 GET 으로 연다.
    fileprivate func openLink(_ message: WKScriptMessage) {
        guard let source = message.webView, source === webView else { return }
        if let payload = message.body as? [String: Any], (payload["use"] as? Bool) == true {
            markUsed()
            return
        }
        guard let raw = message.body as? String, let url = URL(string: raw) else { return }
        used = true
        hasEverInteracted = true
        openInBrowser(url)
    }

    private func dialog(_ view: WKWebView, frame: WKFrameInfo, message: String, defaultText: String?, cancellable: Bool,
                        completion: @escaping (Bool, String?) -> Void) {
        guard owns(view), let window = view.window, window.isVisible, window.attachedSheet == nil else {
            completion(false, nil)
            return
        }
        let host = frame.securityOrigin.host
        let alert = NSAlert()
        alert.messageText = host.isEmpty ? "웹 페이지의 메시지" : "\(host) 페이지의 메시지"
        alert.informativeText = message.count > 2000 ? String(message.prefix(2000)) + "…" : message
        alert.addButton(withTitle: "확인")
        if cancellable { alert.addButton(withTitle: "취소") }
        var field: NSTextField?
        if let defaultText {
            let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
            input.stringValue = defaultText
            alert.accessoryView = input
            field = input
        }
        alert.beginSheetModal(for: window) { response in
            let confirmed = response == .alertFirstButtonReturn
            completion(confirmed, confirmed ? field?.stringValue : nil)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        dialog(webView, frame: frame, message: message, defaultText: nil, cancellable: false) { _, _ in
            completionHandler()
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        dialog(webView, frame: frame, message: message, defaultText: nil, cancellable: true) { confirmed, _ in
            completionHandler(confirmed)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) {
        dialog(webView, frame: frame, message: prompt, defaultText: defaultText ?? "", cancellable: true) { _, text in
            completionHandler(text)
        }
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        guard owns(webView), let window = webView.window, window.isVisible, window.attachedSheet == nil else {
            completionHandler(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.resolvesAliases = true
        panel.beginSheetModal(for: window) { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }
}

/// userContentController 가 세션을 붙들지 않게 하는 링크 메시지 중계.
private final class LiveWidgetLinkRelay: NSObject, WKScriptMessageHandler {
    private weak var session: LiveWidgetSession?
    init(_ session: LiveWidgetSession) { self.session = session }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { session?.openLink(message) }
    }
}

/// 주차된 `.login` 카드가 같은 저장소의 쿠키 변경 알림만 받아 재확인하게 하는 공유 관찰자.
@MainActor
private final class LiveWidgetParkedCookieMonitor {
    static let shared = LiveWidgetParkedCookieMonitor()

    private final class Observer: NSObject, WKHTTPCookieStoreObserver {
        func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            let storeID = ObjectIdentifier(cookieStore)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    LiveWidgetParkedCookieMonitor.shared.notify(storeID: storeID)
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        LiveWidgetParkedCookieMonitor.shared.notify(storeID: storeID)
                    }
                }
            }
        }
    }

    private struct Entry {
        weak var store: WKHTTPCookieStore?
        let observer: Observer
        let sessions: NSHashTable<LiveWidgetSession>
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func attach(_ session: LiveWidgetSession, to cookieStore: WKHTTPCookieStore) {
        let key = ObjectIdentifier(cookieStore)
        if let existing = entries[key], existing.store === cookieStore {
            if !existing.sessions.contains(session) {
                existing.sessions.add(session)
            }
            return
        }
        if let stale = entries.removeValue(forKey: key), let oldStore = stale.store {
            oldStore.remove(stale.observer)
        }
        let observer = Observer()
        let sessions = NSHashTable<LiveWidgetSession>.weakObjects()
        sessions.add(session)
        entries[key] = Entry(store: cookieStore, observer: observer, sessions: sessions)
        cookieStore.add(observer)
    }

    func detach(_ session: LiveWidgetSession, from cookieStore: WKHTTPCookieStore?) {
        if let cookieStore {
            let key = ObjectIdentifier(cookieStore)
            if let entry = entries[key] {
                entry.sessions.remove(session)
                prune(key: key, entry: entry)
            }
            return
        }
        for (key, entry) in entries {
            entry.sessions.remove(session)
            prune(key: key, entry: entry)
        }
    }

    private func prune(key: ObjectIdentifier, entry: Entry) {
        if entry.store == nil || entry.sessions.allObjects.isEmpty {
            entry.store?.remove(entry.observer)
            entries.removeValue(forKey: key)
        }
    }

    private func notify(storeID: ObjectIdentifier) {
        guard let entry = entries[storeID], let store = entry.store else {
            entries.removeValue(forKey: storeID)
            return
        }
        let targets = entry.sessions.allObjects
        guard !targets.isEmpty else {
            store.remove(entry.observer)
            entries.removeValue(forKey: storeID)
            return
        }
        for session in targets {
            session.parkedCookieStoreDidChange(store)
        }
    }
}

/// 첫 클릭부터 페이지가 받고, 오른쪽 클릭은 카드 메뉴를 연다.
/// `owner` 가 생기면 보통 탭으로 넘어간 것이라 메뉴·Esc 는 보통 탭처럼 움직인다.
private final class LiveWidgetWebView: LinkMenuWebView {
    var onUse: (() -> Void)?
    /// 눌렀다 뗐거나 Return·Space 를 누른 때(이어지는 이동을 그 클릭의 것으로 본다).
    var onClick: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// 가려 둔 카드 화면은 눌리지 않는다.
    override func hitTest(_ point: NSPoint) -> NSView? {
        owner == nil && alphaValue == 0 ? nil : super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        onUse?()
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        onClick?()
        super.mouseUp(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        if owner != nil { super.rightMouseDown(with: event) }
        else if let menu = menuProvider?() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }

    override func scrollWheel(with event: NSEvent) {
        onUse?()
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        onUse?()
        if event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 49 { onClick?() }
        super.keyDown(with: event)
    }

    /// 페이지에서 누른 Esc 가 라운지를 닫지 않게 한다.
    override func cancelOperation(_ sender: Any?) {
        if owner != nil { nextResponder?.tryToPerform(#selector(cancelOperation(_:)), with: sender) }
    }
}

/// 다시 불러오는 동안의 직전 영역 그림. 눌리지 않는다.
private final class LiveWidgetCoverView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 웹뷰를 선택 영역만큼 잘라 보이는 칸. 칸 밖은 눌리지 않는다.
private final class LiveWidgetCropView: NSView {
    var onLayout: (() -> Void)?
    var onAttach: (() -> Void)?
    var onDetach: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onAttach?() } else { onDetach?() }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layer?.cornerRadius = LiveWidgetLayout.cornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        onLayout?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? super.hitTest(point) : nil
    }

    override func rightMouseDown(with event: NSEvent) {
        if let menu = menuProvider?() { NSMenu.popUpContextMenu(menu, with: event, for: self) }
    }
}

/// SwiftUI 가 카드를 다시 만들어도 같은 웹뷰 칸을 옮겨 붙인다.
private final class LiveWidgetMountView: NSView {
    private weak var content: NSView?
    private weak var observedWindow: NSWindow?
    weak var session: LiveWidgetSession?

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(windowVisibilityChanged),
                           name: NSApplication.didHideNotification, object: NSApp)
        center.addObserver(self, selector: #selector(windowVisibilityChanged),
                           name: NSApplication.didUnhideNotification, object: NSApp)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateWindowObservers()
        session?.hostWindowChanged(self)
    }

    private func updateWindowObservers() {
        guard observedWindow !== window else { return }
        let center = NotificationCenter.default
        if let old = observedWindow {
            center.removeObserver(self, name: nil, object: old)
        }
        observedWindow = window
        guard let window else { return }
        for name in [
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didBecomeKeyNotification
        ] {
            center.addObserver(self, selector: #selector(windowVisibilityChanged), name: name, object: window)
        }
    }

    @objc private func windowVisibilityChanged(_ notification: Notification) {
        session?.hostWindowChanged(self)
    }

    func adopt(_ view: NSView) {
        if let old = content, old !== view, old.superview === self { old.removeFromSuperview() }
        content = view
        if view.superview !== self { addSubview(view) }
        view.frame = bounds
    }

    func releaseContent(_ view: NSView? = nil) {
        let target = view ?? content
        if let target, target.superview === self { target.removeFromSuperview() }
        if target === content { content = nil }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fit()
    }

    override func layout() {
        super.layout()
        fit()
    }

    private func fit() {
        if let content, content.superview === self { content.frame = bounds }
    }
}

struct LiveWidgetTheme: Equatable {
    let isDark: Bool
    let card: String
    let surface: String
    let surface2: String
    let text: String
    let text2: String
    let muted: String
    let accent: String
    let onAccent: String
    let border: String

    init(palette: Palette) {
        isDark = palette.isDark
        card = Self.cssHex(palette.cardColor, fallback: palette.isDark ? "#1e1e1e" : "#ffffff")
        surface = Self.cssHex(palette.surfaceColor, fallback: palette.isDark ? "#2a2a2a" : "#f5f5f5")
        surface2 = Self.cssHex(palette.surface2Color, fallback: palette.isDark ? "#333333" : "#ebebeb")
        text = Self.cssHex(palette.textColor, fallback: palette.isDark ? "#f0f0f0" : "#1a1a1a")
        text2 = Self.cssHex(palette.text2Color, fallback: palette.isDark ? "#cccccc" : "#444444")
        muted = Self.cssHex(palette.mutedColor, fallback: palette.isDark ? "#999999" : "#666666")
        accent = Self.cssHex(palette.accentColor, fallback: palette.isDark ? "#66aaff" : "#0066cc")
        onAccent = Self.cssHex(palette.onAccentColor, fallback: "#ffffff")
        border = Self.cssHex(palette.borderColor, fallback: palette.isDark ? "#3a3a3a" : "#dcdcdc")
    }

    var arguments: [String: Any] {
        [
            "enabled": true,
            "isDark": isDark,
            "card": card,
            "surface": surface,
            "surface2": surface2,
            "text": text,
            "text2": text2,
            "muted": muted,
            "accent": accent,
            "onAccent": onAccent,
            "border": border
        ]
    }

    private static func cssHex(_ color: Color, fallback: String) -> String {
        guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return fallback }
        let r = Int(round(max(0, min(1, rgb.redComponent)) * 255))
        let g = Int(round(max(0, min(1, rgb.greenComponent)) * 255))
        let b = Int(round(max(0, min(1, rgb.blueComponent)) * 255))
        return String(format: "#%02x%02x%02x", r, g, b)
    }
}

private struct LiveWidgetWebHost: NSViewRepresentable {
    let session: LiveWidgetSession
    let generation: Int
    let isUnavailable: Bool
    let appModel: AppModel
    let isVisible: Bool
    let isEditing: Bool
    let theme: LiveWidgetTheme?
    let menu: () -> NSMenu

    func makeNSView(context: Context) -> LiveWidgetMountView { LiveWidgetMountView(frame: .zero) }

    func updateNSView(_ nsView: LiveWidgetMountView, context: Context) {
        if let old = nsView.session, old !== session {
            old.unregisterHost(nsView)
            nsView.releaseContent(old.cropView)
        }
        nsView.session = session
        session.menuProvider = menu
        session.updateTheme(theme)
        session.updateHost(nsView, appModel: appModel, isVisible: isVisible, isEditing: isEditing)
    }

    static func dismantleNSView(_ nsView: LiveWidgetMountView, coordinator: ()) {
        nsView.session?.unregisterHost(nsView)
        nsView.releaseContent()
        nsView.session = nil
    }
}

// MARK: - 가져올 영역 편집

/// 저장한 화면을 저장한 크기 그대로 별도 창에 열고 영역을 다시 고른다. ‘저장’ 전에는 아무것도 바꾸지 않는다.
/// 카드의 웹뷰와는 다른 세션을 쓰며, 닫으면 버린다.
@MainActor
private final class LiveWidgetRegionEditor: NSObject, NSWindowDelegate {
    private static var current: LiveWidgetRegionEditor?
    private static let barHeight: CGFloat = 72

    static var editingWidgetID: UUID? {
        guard let editor = current, !editor.closed else { return nil }
        return editor.widget.id
    }

    static func open(_ widget: LiveWidget, appModel: AppModel, keptWidth: Double? = nil) {
        current?.close()
        current = LiveWidgetRegionEditor(widget: widget, appModel: appModel)
        current?.keptWidth = keptWidth
    }

    private var keptWidth: Double?
    /// 사용자가 영역을 바꿨는지. 페이지를 다시 불러와도 남겨 둔 영역을 다시 측정한다.
    private var changed = false
    private var scrollTracking: Task<Void, Never>?

    private let widget: LiveWidget
    private let session: LiveWidgetSession
    private let window: NSWindow
    private let overlay = ScreenshotSelectionView(frame: .zero)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let saveButton = NSButton(title: "저장", target: nil, action: nil)
    private var observation: AnyCancellable?
    /// 새로 고른 영역. 저장하기 전까지는 여기에만 있다.
    private var pending: LiveWidget?
    private var ticket = 0
    private var isReady = false
    private var closed = false

    private init(widget: LiveWidget, appModel: AppModel) {
        self.widget = widget
        session = LiveWidgetSession(widget: widget, showsViewport: true)
        func side(_ value: Double) -> CGFloat { value.isFinite ? CGFloat(max(8, min(10_000, value))) : 800 }
        let viewport = NSSize(width: side(widget.viewportWidth), height: side(widget.viewportHeight))
        let host = appModel.browserWindow ?? NSApp.mainWindow
        let visible = (host?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let size = NSSize(width: max(420, min(viewport.width, visible.width * 0.94)),
                          height: max(320, min(viewport.height + LiveWidgetRegionEditor.barHeight, visible.height * 0.92)))
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        super.init()

        let content = NSView(frame: NSRect(origin: .zero, size: size))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: size.width, height: size.height - Self.barHeight))
        scroll.autoresizingMask = [.width, .height]
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        // 마우스 휠은 페이지를 움직이므로, 창보다 큰 화면은 항상 보이는 막대로 옮긴다.
        scroll.scrollerStyle = .legacy
        session.cropView.layer?.cornerRadius = 0
        session.cropView.frame = NSRect(origin: .zero, size: viewport)
        scroll.documentView = session.cropView

        let bar = NSView(frame: NSRect(x: 0, y: size.height - Self.barHeight, width: size.width, height: Self.barHeight))
        bar.autoresizingMask = [.width, .minYMargin]
        message.frame = NSRect(x: 12, y: 6, width: size.width - 190, height: Self.barHeight - 12)
        message.autoresizingMask = [.width]
        message.font = .systemFont(ofSize: 12)
        let cancel = NSButton(title: "취소", target: self, action: #selector(cancelTapped))
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSRect(x: size.width - 172, y: 20, width: 80, height: 32)
        cancel.autoresizingMask = [.minXMargin]
        saveButton.target = self
        saveButton.action = #selector(saveTapped)
        saveButton.keyEquivalent = "\r"
        saveButton.isEnabled = false
        saveButton.frame = NSRect(x: size.width - 90, y: 20, width: 80, height: 32)
        saveButton.autoresizingMask = [.minXMargin]
        [message, cancel, saveButton].forEach { bar.addSubview($0) }
        content.addSubview(scroll)
        content.addSubview(bar)

        overlay.keepsSelection = true
        overlay.isLocked = true
        overlay.hintText = ""
        overlay.autoresizingMask = [.width, .height]
        overlay.onSelect = { [weak self] rect in self?.select(rect) }
        // 웹뷰를 버리는 도중에도 불리므로 다음 차례에 닫는다.
        overlay.onCancel = { [weak self] in DispatchQueue.main.async { self?.close() } }

        window.title = "가져올 영역 편집 · \(widget.title)"
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 420, height: 320)
        window.contentView = content
        window.delegate = self
        window.level = host?.level ?? .normal
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.setFrameOrigin(NSPoint(x: visible.midX - window.frame.width / 2, y: visible.midY - window.frame.height / 2))
        window.makeKeyAndOrderFront(nil)

        message.stringValue = "저장한 화면을 불러오는 중입니다…"
        // 바뀌기 직전에 알리므로 다음 차례에 지금 상태를 읽는다.
        observation = session.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.update(self.session.status)
            }
        }
        session.mount(appModel: appModel)
        // 휠·키보드·페이지 자체의 스크롤을 따라 남겨 둔 영역을 같이 옮긴다.
        scrollTracking = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard let self, !self.closed else { return }
                if self.isReady { await self.syncScroll() }
            }
        }
    }

    @discardableResult
    private func syncScroll(moving delta: CGPoint = .zero) async -> Bool {
        guard let webView = session.webView,
              let value = await LiveWidgetRenderer.evaluate(webView, """
                  if (dx || dy) window.scrollBy({ left: dx, top: dy, behavior: 'instant' });
                  return { x: window.scrollX, y: window.scrollY };
                  """, arguments: ["dx": Double(delta.x), "dy": Double(delta.y)]),
              !closed, let x = LiveWidgetRenderer.number(value["x"]), let y = LiveWidgetRenderer.number(value["y"])
        else { return false }
        overlay.pageScroll = CGPoint(x: x, y: y)
        return true
    }

    /// 지금 보이는 문서가 저장한 화면이고 보통 탭과 같은 연결·로그인 저장소를 쓰는지.
    private var showsSavedPage: Bool {
        guard session.isCurrent, !session.status.isUnavailable, let url = session.webView?.url,
              let verified = session.verifiedURL else { return false }
        return LiveWidgetRenderer.isSamePage(verified, url)
    }

    private func update(_ status: LiveWidgetSession.Status) {
        guard !closed else { return }
        if let webView = session.webView, overlay.superview !== webView {
            overlay.widgetPage = webView
            overlay.frame = webView.bounds
            webView.addSubview(overlay)
            window.makeFirstResponder(overlay)
        }
        if let error = status.error {
            lock("\(error) 기존 영역은 그대로입니다.")
        } else if status.generation > 0 {
            lock("연결 상태가 바뀌었습니다. 닫고 다시 열어 주세요. 기존 영역은 그대로입니다.")
        } else if status.isLoading || (!status.isUnavailable && !status.hasPage) || status.updatedAt == nil {
            lock("저장한 화면을 불러오는 중입니다…")
        } else if !showsSavedPage {
            lock("로그인이 필요하거나 저장한 화면이 아니어서 영역을 바꿀 수 없습니다. 브라우저에서 원본을 확인한 뒤 다시 열어 주세요. 기존 영역은 그대로입니다.")
        } else if !isReady {
            isReady = true
            overlay.isLocked = false
            message.stringValue = "안쪽을 끌어 옮기고 손잡이로 크기를 바꾼 뒤 ‘저장’하세요. 바깥을 끌면 새로 고르고 휠로 스크롤합니다. (Esc: 취소)"
                + (status.warning.map { "\n\($0)" } ?? "")
            if overlay.keptSelection == nil { showSavedRegion() }
            else if changed, let rect = overlay.keptSelection { select(rect) }
        }
    }

    /// 지금 저장된 영역을 처음 표시로 보인다(저장 대상은 바꾼 것뿐이다).
    private func showSavedRegion() {
        Task { @MainActor [weak self] in
            guard let self, await self.syncScroll(), self.isReady, self.overlay.keptSelection == nil,
                  let webView = self.session.webView else { return }
            let zoom = webView.pageZoom
            let rect = NSRect(x: self.session.origin.x * zoom, y: self.session.origin.y * zoom,
                              width: CGFloat(self.widget.width) * zoom, height: CGFloat(self.widget.height) * zoom)
            self.overlay.keptSelection = self.overlay.convert(rect, from: webView)
            self.overlay.window?.invalidateCursorRects(for: self.overlay)
            self.session.cropView.scrollToVisible(rect)
        }
    }

    private func lock(_ text: String) {
        isReady = false
        overlay.isLocked = true
        discardPending()
        message.stringValue = text
    }

    private func discardPending() {
        ticket += 1
        pending = nil
        saveButton.isEnabled = false
    }

    private func select(_ overlayRect: NSRect) {
        discardPending()
        changed = true
        guard isReady, showsSavedPage, let webView = session.webView else { return }
        let started = ticket
        let url = webView.url
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 스크롤 위치를 새로 읽고, 화면 밖으로 걸친 영역은 보이는 곳까지 스크롤해서 측정한다.
            guard await self.syncScroll(), started == self.ticket, let kept = self.overlay.keptSelection else { return }
            let view = self.overlay.convert(kept, to: webView)
            func shortfall(_ low: CGFloat, _ high: CGFloat, _ limit: CGFloat) -> CGFloat {
                low < 0 ? low : max(0, high - limit)
            }
            let zoom = max(0.1, webView.pageZoom)
            let delta = CGPoint(x: shortfall(view.minX, view.maxX, webView.bounds.width) / zoom,
                                y: shortfall(view.minY, view.maxY, webView.bounds.height) / zoom)
            if abs(delta.x) > 0.5 || abs(delta.y) > 0.5 {
                guard await self.syncScroll(moving: delta), started == self.ticket else { return }
            }
            guard let moved = self.overlay.keptSelection else { return }
            let rect = self.overlay.convert(moved, to: webView).intersection(webView.bounds).integral
                .intersection(webView.bounds)
            guard rect.width >= 8, rect.height >= 8 else {
                self.message.stringValue = "선택 영역이 화면 밖에 있습니다. 영역이 보이도록 스크롤해 다시 골라 주세요."
                return
            }
            // 불러온 뒤에 로그인이 풀려 입력 화면이 나타났으면 고르지 않는다.
            let state = await LiveWidgetRenderer.evaluate(webView, """
                const login = Array.from(document.querySelectorAll('input[type=password]'))
                    .some((input) => input.getClientRects().length > 0);
                let found = false;
                if (selector) { try { found = !!document.querySelector(selector); } catch (_) {} }
                return { blocked: login && !found };
                """, arguments: ["selector": self.widget.anchor ?? ""])
            let measured = try? await LiveWidgetRenderer.measure(webView: webView, rect: rect,
                                                                 url: self.widget.url, title: self.widget.title)
            guard !self.closed, started == self.ticket, self.isReady, self.showsSavedPage, webView.url == url else { return }
            guard (state?["blocked"] as? Bool) == false, let measured else {
                self.message.stringValue = "선택한 위치를 읽지 못했거나 로그인 화면입니다. 기존 영역은 그대로입니다."
                return
            }
            self.pending = measured
            self.saveButton.isEnabled = true
        }
    }

    @objc private func saveTapped() {
        guard !closed, isReady, showsSavedPage, let pending else { return }
        do {
            try LiveWidgetStore.shared.replaceRegion(widget.id, with: pending, keptWidth: keptWidth)
            close()
        } catch {
            message.stringValue = "영역을 저장하지 못했습니다: \(error.localizedDescription)"
        }
    }

    @objc private func cancelTapped() { close() }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }

    private func close() {
        guard !closed else { return }
        closed = true
        scrollTracking?.cancel()
        observation = nil
        overlay.onSelect = nil
        overlay.onCancel = nil
        overlay.removeFromSuperview()
        session.retire()
        window.delegate = nil
        window.close()
        // 자기 단추의 동작 안에서 닫힐 수 있으므로 한 차례 더 붙든다.
        DispatchQueue.main.async { withExtendedLifetime(self) {} }
        if Self.current === self { Self.current = nil }
        LiveWidgetStore.shared.scheduleReclaimIfNeeded(for: widget.id)
    }
}

// MARK: - 카드 메뉴

private struct LiveWidgetMenuAction {
    var title: String
    var enabled = true
    var checked = false
    var destructive = false
    var run: () -> Void
}

private enum LiveWidgetMenuEntry {
    case note(String)
    case divider
    case action(LiveWidgetMenuAction)
    case submenu(String, [LiveWidgetMenuAction])
}

private final class LiveWidgetMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ item: LiveWidgetMenuAction) {
        run = item.run
        super.init(title: item.title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = item.enabled
        state = item.checked ? .on : .off
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func fire() { run() }
}

// MARK: - 자동 갱신

/// 다시 나타날 때와 화면에 있는 동안 주기적으로, 만지지 않은 카드만 갱신한다.
private struct LiveWidgetAutoRefresh: ViewModifier {
    private struct TaskKey: Equatable {
        let sessionID: ObjectIdentifier
        let isVisible: Bool
    }

    let session: LiveWidgetSession
    let appModel: AppModel
    let isVisible: Bool

    func body(content: Content) -> some View {
        content
            .onAppear {
                if isVisible { session.autoRefresh() }
            }
            // 다른 창에서 로그인하고 돌아오면 바로 확인한다. 간격 제한은 `autoRefresh` 가 지킨다.
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if isVisible { session.autoRefresh() }
            }
            // 카드가 사라지거나 화면 밖으로 벗어나면 SwiftUI 가 이 작업을 취소한다.
            .task(id: TaskKey(sessionID: ObjectIdentifier(session), isVisible: isVisible)) {
                guard isVisible else { return }
                session.autoRefresh()
                let tick = LiveWidgetStore.autoRefreshInterval / 4
                let stagger = TimeInterval(UInt(bitPattern: ObjectIdentifier(session).hashValue) % 5)
                var firstSleep = true
                while !Task.isCancelled {
                    let delay = firstSleep ? max(1, tick - stagger) : tick
                    firstSleep = false
                    do {
                        // 보이지 못하는 카드는 곧 다시 확인한다. 정상 카드의 간격은 `autoRefresh` 가 지킨다.
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        return
                    }
                    // 앱이 뒤에 있거나 숨겨졌거나 창이 보이지 않으면 이번 차례는 건너뛴다.
                    guard NSApp.isActive, !NSApp.isHidden,
                          let window = appModel.browserWindow ?? NSApp.mainWindow,
                          !window.isMiniaturized, window.occlusionState.contains(.visible) else { continue }
                    session.autoRefresh()
                }
            }
    }
}
// MARK: - 제목 줄의 라이브위젯 단추

/// 어디에 있고 어떻게 만드는지 알려 주고, 카드를 보이거나 숨긴다.
struct LiveWidgetControl: View {
    @Binding var display: LiveWidgetDisplay
    @ObservedObject private var store = LiveWidgetStore.shared
    @Environment(\.bkPalette) private var palette
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Label(store.widgets.isEmpty ? "라이브위젯" : "라이브위젯 \(store.widgets.count)",
                  systemImage: store.storageProblem == nil ? "pin" : "exclamationmark.triangle")
        }
        .buttonStyle(.lounge)
        .controlSize(.small)
        .help("라이브위젯 만들기 안내와 보이기")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) { guide }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("라이브위젯").font(.headline)
            note("만들기: 라운지를 닫고 원하는 웹페이지를 연 뒤, 브라우저 도구 막대의 카메라 메뉴에서 ‘라이브위젯’을 고릅니다.")
            note("영역 선택: 마우스를 올리면 자석처럼 강조되는 영역을 클릭하거나, 원하는 만큼 자유롭게 드래그합니다. (Esc: 취소) 이 Mac에만 저장하며, 주소의 세션·인증 값은 저장하지 않습니다.")
            note("사용: 카드 안에서 바로 스크롤하고 단추·링크를 누를 수 있습니다. 브라우저의 로그인을 그대로 쓰며, 페이지 링크는 카드를 두고 브라우저의 새 탭에서 엽니다.")
            note("갱신: 카드를 오른쪽 클릭해 ‘새로 고침’을 고르면 고정한 화면을 다시 불러옵니다. 만지지 않은 카드는 화면에 보이는 동안 약 1분마다 자동으로 갱신합니다.")
            if let problem = store.storageProblem {
                Text(problem).font(.caption).foregroundColor(palette.dangerColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !store.widgets.isEmpty {
                Toggle("라운지에 카드 보이기", isOn: Binding(get: { display == .shown },
                                                    set: { display = $0 ? .shown : .hidden }))
                note("영역 바꾸기: 카드를 오른쪽 클릭하거나 ‘배치 편집’에서 ‘가져올 영역 편집’을 고릅니다.")
                note("배치: ‘배치 편집’을 누른 뒤 카드의 ‘끌어서 이동’을 점선 자리에 놓고, ‘크기 조절’을 끌어 크기를 바꿉니다. 카드를 오른쪽 클릭해서도 할 수 있습니다.")
                Button("카드 자리·크기 처음대로") { store.resetLayout() }
                    .buttonStyle(.lounge)
                    .controlSize(.small)
            }
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 본문 흐름 안의 카드

private enum LiveWidgetLayout {
    static let minWidth: CGFloat = 220
    /// 좁은 칸에서 두 장을 나란히 둘 때의 가장 작은 폭.
    static let narrowFloor: CGFloat = 120
    /// 카드 사이의 가로·세로 간격.
    static let spacing: CGFloat = 10
    static let defaultMaxWidth: CGFloat = 340
    /// 기본 폭을 정할 때 선택 영역 폭에 더하는 값(이전 카드 폭 유지).
    static let widthAllowance: CGFloat = 16
    static let maxImageHeight: CGFloat = 640
    /// 영역 화면 모서리(continuous).
    static let cornerRadius = LoungeCorner.radius

    static func aspect(_ widget: LiveWidget) -> CGFloat {
        let value = widget.width / widget.height
        return value.isFinite && value > 0 ? CGFloat(value) : 1.6
    }

    /// 간격을 빼고 두 장이 나란히 들어가는 폭.
    static func halfWidth(column: CGFloat) -> CGFloat { max(1, ((column - spacing) / 2).rounded(.down)) }

    /// 칸보다 넓지 않고, 영역 화면이 너무 길어지지 않는 카드 폭.
    static func clampedWidth(_ wanted: CGFloat, widget: LiveWidget, column: CGFloat) -> CGFloat {
        let upper = max(1, min(column, max(minWidth, maxImageHeight * aspect(widget) + widthAllowance)))
        let half = halfWidth(column: column)
        let lower = min(upper, minWidth, max(narrowFloor, half))
        // 칸의 절반쯤인 폭은 간격만큼 줄여 두 장이 한 줄에 놓이게 한다.
        let fitted = wanted > half && wanted <= column / 2 + spacing ? half : wanted
        return min(upper, max(lower, fitted)).rounded(.down)
    }

    static func cardWidth(_ widget: LiveWidget, column: CGFloat, canvasWidth: CGFloat, autoSpan: Int? = nil) -> CGFloat {
        if let span = autoSpan ?? widget.dock?.span { return presetWidth(span, widget: widget, column: column) }
        let natural = min(defaultMaxWidth, CGFloat(widget.width * widget.pageZoom) + widthAllowance)
        let wanted = widget.dock?.width.map { CGFloat($0) * canvasWidth } ?? natural
        return clampedWidth(wanted.isFinite ? wanted : natural, widget: widget, column: column)
    }

    static let presets = [1, 2, 3, 4]

    static func presetTitle(_ span: Int) -> String {
        switch span {
        case 1: return "전체"
        case 2: return "½"
        case 3: return "⅓"
        default: return "¼"
        }
    }

    /// 간격을 빼고 `span` 장이 나란히 들어가는 폭.
    static func spanWidth(_ span: Int, column: CGFloat) -> CGFloat {
        let count = CGFloat(max(1, span))
        return max(1, ((column - spacing * (count - 1)) / count * 2).rounded(.down) / 2)
    }

    /// 좁은 자리에서는 가장 작은 폭을 지키는 만큼만 나눈다.
    static func fittingSpan(_ span: Int, column: CGFloat) -> Int {
        var count = max(1, min(4, span))
        while count > 1, spanWidth(count, column: column) < narrowFloor { count -= 1 }
        return count
    }

    /// 비율을 지키며 영역 화면이 너무 길어지지 않는 선에서의 나눈 폭.
    static func presetWidth(_ span: Int, widget: LiveWidget, column: CGFloat) -> CGFloat {
        min(spanWidth(fittingSpan(span, column: column), column: column),
            max(minWidth, maxImageHeight * aspect(widget) + widthAllowance))
    }

    /// 자동 정렬 카드의 줄 나눔(카드마다 1 = 한 줄 전체, 2 = 반). 순서는 바꾸지 않고, 이어진 자동 카드 안에서
    /// 높이가 비슷한 둘을 한 줄에 둔다. 반 폭이 `minWidth` 보다 좁으면 한 장씩 놓는다.
    static func autoSpans(_ items: [LiveWidget], column: CGFloat) -> [UUID: Int] {
        var result: [UUID: Int] = [:]
        var run: [LiveWidget] = []
        let pairs = spanWidth(2, column: column) >= minWidth
        func flush() {
            // best[i]: i 번째부터 끝까지의 가장 작은 비용과 첫 줄의 장수.
            var best = [(cost: Double, count: Int)](repeating: (0, 1), count: run.count + 1)
            for index in run.indices.reversed() {
                best[index] = (0.5 + best[index + 1].cost, 1)
                if pairs, index + 1 < run.count {
                    // 같은 폭에서 두 장의 높이 차이.
                    let a = Double(aspect(run[index])), b = Double(aspect(run[index + 1]))
                    let cost = 1 - min(a, b) / max(a, b) + best[index + 2].cost
                    if cost <= best[index].cost { best[index] = (cost, 2) }
                }
            }
            var index = 0
            while index < run.count {
                let count = best[index].count
                for offset in 0..<count { result[run[index + offset].id] = count }
                index += count
            }
            run = []
        }
        for widget in items {
            if widget.dock?.auto == true { run.append(widget) } else { flush() }
        }
        flush()
        return result
    }

    /// 실제로 한 줄에 놓이는 카드들의 같은 화면 높이(카드마다). 자동·직접 정한 폭을 가리지 않으며,
    /// 줄 나눔 조건은 `LiveWidgetFlowLayout` 과 같다.
    static func rowHeights(_ items: [LiveWidget], spans: [UUID: Int], column: CGFloat,
                           canvasWidth: CGFloat) -> [UUID: CGFloat] {
        var result: [UUID: CGFloat] = [:]
        for row in rows(items, spans: spans, column: column, canvasWidth: canvasWidth) {
            let height = row.map { widget in
                imageHeight(widget, width: cardWidth(widget, column: column, canvasWidth: canvasWidth,
                                                     autoSpan: spans[widget.id]))
            }.max() ?? 0
            row.forEach { result[$0.id] = height }
        }
        return result
    }

    /// 지금 화면의 줄 나눔.
    static func rows(_ items: [LiveWidget], spans: [UUID: Int], column: CGFloat,
                     canvasWidth: CGFloat) -> [[LiveWidget]] {
        var result: [[LiveWidget]] = []
        var row: [LiveWidget] = []
        var x: CGFloat = 0
        for widget in items {
            let width = cardWidth(widget, column: column, canvasWidth: canvasWidth, autoSpan: spans[widget.id])
            if x > 0, x + width > column + 0.5 {
                result.append(row)
                row = []
                x = 0
            }
            row.append(widget)
            x += width + spacing
        }
        if !row.isEmpty { result.append(row) }
        return result
    }

    /// ½·⅓ 을 함께 적용할 같은 줄의 다른 카드들. 그 줄의 장수가 나누는 수(2 또는 3)와 같을 때만 있다.
    static func rowPartners(of id: UUID, span: Int, in items: [LiveWidget], spans: [UUID: Int], column: CGFloat,
                            canvasWidth: CGFloat) -> [LiveWidget] {
        guard span == 2 || span == 3 else { return [] }
        let row = rows(items, spans: spans, column: column, canvasWidth: canvasWidth)
            .first { $0.contains { $0.id == id } }
        guard let row, row.count == span else { return [] }
        return row.filter { $0.id != id }
    }

    static func imageHeight(_ widget: LiveWidget, width: CGFloat) -> CGFloat {
        min(maxImageHeight, width / aspect(widget))
    }

    /// 저장하는 값: 라운지 본문 폭에 대한 비율.
    static func widthShare(_ width: CGFloat, canvasWidth: CGFloat) -> Double {
        Double(max(0, min(1, width / max(1, canvasWidth))))
    }
}

/// 라운지의 모든 자리가 같이 쓰는 값.
struct LiveWidgetDocking {
    var appModel: AppModel
    var openLinks: ([LoungeLink]) -> Void
    /// 라운지 본문 폭: 저장한 크기 비율의 기준.
    var canvasWidth: CGFloat
    var isVisible: Bool
    var isEditing: Binding<Bool>
}

/// 끌어 옮길 때 위젯 번호만 담는 전용 형식(주소·글자·파일이 아니라 다른 곳에 놓아도 아무 일이 없다).
private let liveWidgetDragContent = UTType(exportedAs: "com.hanstree.HttpsDown.live-widget-id", conformingTo: .data)
private let liveWidgetDragType = liveWidgetDragContent.identifier

/// 한 자리의 카드들. 본문 흐름 안에서 제 높이를 차지하며, 비었고 편집 중이 아니면 아무것도 두지 않는다.
struct LiveWidgetDockView: View {
    let slot: LiveWidgetSlot
    let columnWidth: CGFloat
    let docking: LiveWidgetDocking
    @ObservedObject private var store = LiveWidgetStore.shared
    /// 편집 중에 크기를 끌 때 맞추는 이웃 카드의 위치(이 자리 안의 좌표).
    @State private var frames: [UUID: CGRect] = [:]

    var body: some View {
        let items = store.widgets(in: slot)
        let autoSpans = LiveWidgetLayout.autoSpans(items, column: columnWidth)
        let rowHeights = LiveWidgetLayout.rowHeights(items, spans: autoSpans, column: columnWidth,
                                                     canvasWidth: docking.canvasWidth)
        let editing = docking.isEditing.wrappedValue
        if docking.isVisible && columnWidth > 0 && (editing || !items.isEmpty) {
            // 줄 나눔은 배치에서만 정한다. 카드는 한 목록에 있으므로 줄이 바뀌어도 같은 화면으로 남는다.
            LiveWidgetFlowLayout(width: columnWidth) {
                ForEach(items) { widget in
                    LiveWidgetCard(widget: widget, session: store.session(for: widget),
                                   columnWidth: columnWidth, docking: docking,
                                   autoSpans: autoSpans, rowHeight: rowHeights[widget.id], neighbors: frames)
                        .background(GeometryReader { proxy in
                            Color.clear.preference(key: LiveWidgetFrames.self,
                                                   value: editing ? [widget.id: proxy.frame(in: .named(slot.rawValue))] : [:])
                        })
                }
                if editing {
                    LiveWidgetDropTarget(slot: slot, before: nil,
                                         label: items.isEmpty ? slot.title : "\(slot.title) · 맨 뒤")
                        .layoutValue(key: LiveWidgetFillsRow.self, value: true)
                }
            }
            .frame(width: columnWidth, alignment: .leading)
            .coordinateSpace(name: slot.rawValue)
            .onPreferenceChange(LiveWidgetFrames.self) { frames = $0 }
        }
    }
}

private struct LiveWidgetFrames: PreferenceKey {
    static var defaultValue: [UUID: CGRect] { [:] }
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 크기를 끌 때 달라붙는 폭.
private struct LiveWidgetGuide {
    var width: CGFloat
    var label: String
    /// 나눈 폭이면 비율 대신 나눈 수를 저장한다.
    var span: Int?
}

/// 카드 위에 다른 카드를 끌어 놓기: 가까운 가장자리(앞·뒤)에 달라붙는 선을 보이고 그 순서로 옮긴다.
private struct LiveWidgetCardDrop: DropDelegate {
    let widget: LiveWidget
    let size: CGSize
    /// 넓은 카드는 위아래, 좁은 카드는 좌우로 앞뒤를 가른다.
    let stacked: Bool
    @Binding var edge: Edge?

    private func nearest(_ location: CGPoint) -> Edge {
        stacked ? (location.y < size.height / 2 ? .top : .bottom)
            : (location.x < size.width / 2 ? .leading : .trailing)
    }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [liveWidgetDragContent]) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let next = nearest(info.location)
        if edge != next {
            edge = next
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) { edge = nil }

    func performDrop(info: DropInfo) -> Bool {
        let after = nearest(info.location) == .trailing || nearest(info.location) == .bottom
        edge = nil
        guard let provider = info.itemProviders(for: [liveWidgetDragContent]).first else { return false }
        let target = widget
        provider.loadDataRepresentation(forTypeIdentifier: liveWidgetDragType) { data, _ in
            guard let data, data.count <= 64, let text = String(data: data, encoding: .utf8),
                  let id = UUID(uuidString: text) else { return }
            DispatchQueue.main.async {
                let store = LiveWidgetStore.shared
                guard id != target.id else { return }
                var before: UUID? = target.id
                if after {
                    let peers = store.widgets(in: target.slot).filter { $0.id != id }
                    before = peers.firstIndex { $0.id == target.id }
                        .flatMap { peers.indices.contains($0 + 1) ? peers[$0 + 1].id : nil }
                }
                store.move(id, to: target.slot, before: before)
            }
        }
        return true
    }
}

/// 줄의 남은 폭을 채우는 항목(맨 뒤에 놓는 자리).
private struct LiveWidgetFillsRow: LayoutValueKey {
    static let defaultValue = false
}

/// 왼쪽부터 들어가는 만큼 나란히 놓고 넘치면 다음 줄로 내린다. 줄 안에서는 위를 맞춘다.
private struct LiveWidgetFlowLayout: Layout {
    let width: CGFloat
    /// 맨 뒤 자리가 남은 폭에 들어가는 최소 폭.
    private static let minFill: CGFloat = 110

    private func frames(_ subviews: Subviews) -> [CGRect] {
        let spacing = LiveWidgetLayout.spacing
        var result: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let fills = subview[LiveWidgetFillsRow.self]
            var size = fills ? CGSize.zero : subview.sizeThatFits(.unspecified)
            let needed = fills ? Self.minFill : size.width
            if x > 0, x + needed > width + 0.5 {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            if fills {
                let remaining = max(0, width - x)
                size = CGSize(width: remaining,
                              height: subview.sizeThatFits(ProposedViewSize(width: remaining, height: nil)).height)
            }
            result.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: width, height: frames(subviews).map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// 편집 중에만 보이는 점선 자리.
private struct LiveWidgetDropTarget: View {
    let slot: LiveWidgetSlot
    let before: UUID?
    let label: String
    @Environment(\.bkPalette) private var palette
    @State private var isTargeted = false

    var body: some View {
        let shape = LoungeCorner.shape
        Label("여기에 놓기: \(label)", systemImage: "plus.rectangle.on.rectangle")
            .font(.caption.weight(isTargeted ? .bold : .regular))
            .foregroundColor(palette.accentColor)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36)
            .background(shape.fill(palette.accentSoftColor.opacity(isTargeted ? 1 : 0.35)))
            .overlay(shape.strokeBorder(palette.accentColor,
                                        style: StrokeStyle(lineWidth: isTargeted ? 2.5 : 1, dash: [5, 4])))
            .contentShape(shape)
            .onDrop(of: [liveWidgetDragType], isTargeted: $isTargeted) { providers in
                guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(liveWidgetDragType) })
                else { return false }
                let destination = slot, anchor = before
                provider.loadDataRepresentation(forTypeIdentifier: liveWidgetDragType) { data, _ in
                    guard let data, data.count <= 64, let text = String(data: data, encoding: .utf8),
                          let id = UUID(uuidString: text) else { return }
                    DispatchQueue.main.async { LiveWidgetStore.shared.move(id, to: destination, before: anchor) }
                }
                return true
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("놓을 자리: \(label)")
    }
}

private struct LiveWidgetCard: View {
    let widget: LiveWidget
    @ObservedObject var session: LiveWidgetSession
    let columnWidth: CGFloat
    let docking: LiveWidgetDocking
    let autoSpans: [UUID: Int]
    /// 같은 줄에 놓인 카드와 맞추는 화면 높이.
    let rowHeight: CGFloat?
    let neighbors: [UUID: CGRect]
    @ObservedObject private var store = LiveWidgetStore.shared
    @Environment(\.bkPalette) private var palette
    /// 크기를 끄는 동안의 맞춤 대상(시작할 때 한 번 정해 끄는 중의 줄 바뀜에 흔들리지 않는다)과 달라붙은 대상.
    @State private var guides: [LiveWidgetGuide] = []
    @State private var snapped: LiveWidgetGuide?
    @State private var dropEdge: Edge?
    @State private var cardSize = CGSize.zero
    /// 크기를 끄는 동안의 시작 폭과 지금 폭. 저장은 놓을 때 한 번만 한다.
    @State private var dragStartWidth: CGFloat?
    @State private var draggedWidth: CGFloat?
    @State private var confirmsRemoval = false
    @State private var autoLoginRevision = 0
    @State private var isVisible = false
    @State private var hasBeenVisible = false

    private var unipostSingleSavedAccount: (account: SiteCredentialStore.OfferedAccount, enabled: Bool)? {
        _ = autoLoginRevision
        guard session.isUnipostDashboard else { return nil }
        let info = SiteCredentialStore.unipostAutoLoginCandidate()
        guard info.accounts.count == 1, let only = info.accounts.first else { return nil }
        return (only, info.enabled.contains(only))
    }

    private var isEditing: Bool { docking.isEditing.wrappedValue }
    private var savedWidth: CGFloat {
        LiveWidgetLayout.cardWidth(widget, column: columnWidth, canvasWidth: docking.canvasWidth,
                                   autoSpan: autoSpans[widget.id])
    }
    private var shownWidth: CGFloat { draggedWidth ?? savedWidth }
    private var currentSpan: Int? { autoSpans[widget.id] ?? widget.dock?.span }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isEditing {
                LiveWidgetDropTarget(slot: widget.slot, before: widget.id,
                                     label: "\(widget.slot.title) · ‘\(widget.title)’ 앞")
                moveHandle
                regionButton
                presetBar
            }
            screen
            if isEditing { resizeHandle }
        }
        .frame(width: shownWidth, alignment: .leading)
        .contentShape(Rectangle())
        .background(GeometryReader { proxy in
            Color.clear.onAppear { cardSize = proxy.size }.onChange(of: proxy.size) { _, size in cardSize = size }
        })
        .overlay(alignment: dropAlignment) { dropIndicator }
        .onDrop(of: isEditing ? [liveWidgetDragContent] : [],
                delegate: LiveWidgetCardDrop(widget: widget, size: cardSize,
                                             stacked: shownWidth > columnWidth * 0.75, edge: $dropEdge))
        .contextMenu { contextItems }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("라이브위젯 \(widget.title)")
        .onScrollVisibilityChange(threshold: 0.01) { visible in
            isVisible = visible
            if visible {
                hasBeenVisible = true
            }
        }
        .modifier(LiveWidgetAutoRefresh(session: session, appModel: docking.appModel, isVisible: isVisible))
        .onReceive(docking.appModel.$autoLoginSettingsRevision) { rev in
            autoLoginRevision = rev
        }
        .confirmationDialog("라이브위젯을 삭제할까요?", isPresented: $confirmsRemoval) {
            Button("삭제", role: .destructive) { store.remove(widget.id) }
            Button("취소", role: .cancel) {}
        } message: {
            Text(widget.title)
        }
    }
    private var moveHandle: some View {
        let id = widget.id
        return Label("끌어서 이동", systemImage: "line.3.horizontal")
            .font(.caption.weight(.semibold))
            .foregroundColor(palette.accentColor)
            .frame(maxWidth: .infinity, minHeight: 26)
            .background(LoungeCorner.shape.fill(palette.accentSoftColor))
            .contentShape(LoungeCorner.shape)
            .onDrag {
                let provider = NSItemProvider()
                provider.registerDataRepresentation(forTypeIdentifier: liveWidgetDragType, visibility: .ownProcess) { done in
                    done(Data(id.uuidString.utf8), nil)
                    return nil
                }
                return provider
            } preview: {
                Label(widget.title, systemImage: "rectangle.on.rectangle")
                    .lineLimit(1)
                    .padding(8)
                    .frame(maxWidth: 240)
            }
            .help("끌어서 점선 자리에 놓습니다")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(widget.title) 끌어서 이동")
            .accessibilityHint("카드를 오른쪽 클릭해서도 옮길 수 있습니다")
    }

    private var regionButton: some View {
        Button { editRegion() } label: {
            Text("가져올 영역 편집")
                .font(.caption.weight(.semibold))
                .foregroundColor(palette.accentColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity)
                .background(LoungeCorner.shape.fill(palette.accentSoftColor))
                .contentShape(LoungeCorner.shape)
        }
        .buttonStyle(.plain)
        .help("저장한 화면을 열어 가져올 영역을 다시 고릅니다")
        .accessibilityLabel("\(widget.title) 가져올 영역 편집")
    }

    private func editRegion() {
        LiveWidgetRegionEditor.open(widget, appModel: docking.appModel,
                                    keptWidth: LiveWidgetLayout.widthShare(savedWidth, canvasWidth: docking.canvasWidth))
    }

    private var dropAlignment: Alignment {
        switch dropEdge {
        case .top: return .top
        case .bottom: return .bottom
        case .trailing: return .trailing
        default: return .leading
        }
    }

    @ViewBuilder private var dropIndicator: some View {
        if let dropEdge, isEditing {
            let horizontal = dropEdge == .top || dropEdge == .bottom
            Capsule()
                .fill(palette.accentColor)
                .frame(width: horizontal ? nil : 4, height: horizontal ? 4 : nil)
                .allowsHitTesting(false)
        }
    }

    private var presetBar: some View {
        HStack(spacing: 3) {
            ForEach(LiveWidgetLayout.presets, id: \.self) { span in
                let selected = currentSpan == span
                Button { resize(span: span) } label: {
                    Text(LiveWidgetLayout.presetTitle(span))
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundColor(selected ? palette.textColor : palette.accentColor)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .background(LoungeCorner.shape
                            .fill(palette.accentSoftColor.opacity(selected ? 1 : 0.4)))
                        .overlay(LoungeCorner.shape
                            .strokeBorder(palette.accentColor, lineWidth: selected ? 1.5 : 0))
                        .contentShape(LoungeCorner.shape)
                }
                .buttonStyle(.plain)
                .disabled(!fits(span))
                .opacity(fits(span) ? 1 : 0.4)
                .help("자리 폭의 \(LiveWidgetLayout.presetTitle(span)) 크기")
                .accessibilityLabel("\(widget.title) 폭 \(span == 1 ? "전체" : "\(span)분의 1")")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func fits(_ span: Int) -> Bool { LiveWidgetLayout.fittingSpan(span, column: columnWidth) == span }

    /// 카드 메뉴의 항목. 웹 화면 위(NSMenu)와 나머지 부분(SwiftUI)이 같이 쓴다.
    private var menuEntries: [LiveWidgetMenuEntry] {
        let peers = store.widgets(in: widget.slot)
        let notes: [String] = [session.status.error ?? session.status.problem?.message ?? session.status.warning,
                               session.status.updatedAt.map { "\(LoungeType.stamp($0)) 갱신" }].compactMap { $0 }
        var entries: [LiveWidgetMenuEntry] = notes.map { LiveWidgetMenuEntry.note($0) }
        if !notes.isEmpty { entries.append(.divider) }
        let places: [LiveWidgetMenuAction] = LiveWidgetSlot.allCases.map { slot -> LiveWidgetMenuAction in
            LiveWidgetMenuAction(title: slot.title, checked: slot == widget.slot) {
                if slot != widget.slot { store.move(widget.id, to: slot) }
            }
        }
        let widths: [LiveWidgetMenuAction] = LiveWidgetLayout.presets.map { span -> LiveWidgetMenuAction in
            LiveWidgetMenuAction(title: LiveWidgetLayout.presetTitle(span), enabled: fits(span),
                                 checked: currentSpan == span) { resize(span: span) }
        }
        var actions: [LiveWidgetMenuEntry] = [
            .action(LiveWidgetMenuAction(title: session.status.isLoading ? "갱신 중…" : "새로 고침",
                                         enabled: !session.status.isLoading) { session.refresh() }),
            .action(LiveWidgetMenuAction(title: "뒤로", enabled: session.canGoBack) { session.goBack() }),
            .action(LiveWidgetMenuAction(title: "원본 열기") {
                docking.openLinks([LoungeLink(title: widget.title, url: widget.pageAddress)])
            }),
            .action(LiveWidgetMenuAction(title: "가져올 영역 편집") { editRegion() }),
            .action(LiveWidgetMenuAction(title: "테마 맞추기", checked: widget.matchesLoungeColors) {
                store.setMatchLoungeColors(widget.id, enabled: !widget.matchesLoungeColors)
            }),
            .divider,
            .submenu("위치", places),
            .action(LiveWidgetMenuAction(title: "순서 앞으로", enabled: peers.first?.id != widget.id) {
                store.shift(widget.id, by: -1)
            }),
            .action(LiveWidgetMenuAction(title: "순서 뒤로", enabled: peers.last?.id != widget.id) {
                store.shift(widget.id, by: 1)
            }),
            .divider,
            .action(LiveWidgetMenuAction(title: "크게") { resize(to: savedWidth * 1.2) }),
            .action(LiveWidgetMenuAction(title: "작게") { resize(to: savedWidth / 1.2) }),
            .submenu("폭 맞춤", widths),
            .action(LiveWidgetMenuAction(title: "기본 크기") {
                store.setSize(widget.id, width: nil, freezing: autoSpans)
            }),
            .divider,
            .action(LiveWidgetMenuAction(title: isEditing ? "배치 편집 완료" : "배치 편집") {
                docking.isEditing.wrappedValue.toggle()
            }),
            .action(LiveWidgetMenuAction(title: "삭제…", destructive: true) { confirmsRemoval = true })
        ]
        if let candidate = unipostSingleSavedAccount {
            let item: LiveWidgetMenuEntry = candidate.enabled
                ? .action(LiveWidgetMenuAction(title: "자동 로그인 끄기 (\(candidate.account.username))") {
                    docking.appModel.setAutoLoginEnabled(false, origin: candidate.account.storageOrigin,
                                                         username: candidate.account.username)
                })
                : .action(LiveWidgetMenuAction(title: "자동 로그인 켜고 로그인 (\(candidate.account.username))") {
                    docking.appModel.setAutoLoginEnabled(true, origin: candidate.account.storageOrigin,
                                                         username: candidate.account.username)
                    openOriginal(forLogin: true)
                })
            actions.insert(item, at: 3)
        }
        return entries + actions
    }

    @ViewBuilder
    private var contextItems: some View {
        ForEach(Array(menuEntries.enumerated()), id: \.offset) { _, entry in
            switch entry {
            case .note(let text): Text(text)
            case .divider: Divider()
            case .action(let item): button(item)
            case .submenu(let title, let items):
                Menu(title) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in button(item) }
                }
            }
        }
    }

    private func button(_ item: LiveWidgetMenuAction) -> some View {
        Button(role: item.destructive ? .destructive : nil, action: { item.run() }) {
            if item.checked {
                Label(item.title, systemImage: "checkmark")
            } else {
                Text(item.title)
            }
        }
        .disabled(!item.enabled)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in menuEntries {
            switch entry {
            case .note(let text):
                let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            case .divider:
                menu.addItem(.separator())
            case .action(let item):
                menu.addItem(LiveWidgetMenuItem(item))
            case .submenu(let title, let items):
                let child = NSMenu(title: title)
                child.autoenablesItems = false
                for item in items { child.addItem(LiveWidgetMenuItem(item)) }
                let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                parent.submenu = child
                menu.addItem(parent)
            }
        }
        return menu
    }

    private func resize(to wanted: CGFloat) {
        let width = LiveWidgetLayout.clampedWidth(wanted, widget: widget, column: columnWidth)
        store.setSize(widget.id, width: LiveWidgetLayout.widthShare(width, canvasWidth: docking.canvasWidth),
                      freezing: autoSpans)
    }

    private func resize(span: Int) {
        // 이전 버전도 비슷한 크기로 보이도록 지금 폭의 비율을 같이 남긴다.
        let width = LiveWidgetLayout.presetWidth(span, widget: widget, column: columnWidth)
        // ½·⅓ 은 누르기 직전에 그 수만큼 한 줄이던 다른 카드들도 함께 같은 크기로 저장한다.
        let partners = LiveWidgetLayout.rowPartners(of: widget.id, span: span, in: store.widgets(in: widget.slot),
                                                    spans: autoSpans, column: columnWidth,
                                                    canvasWidth: docking.canvasWidth)
        store.setSize(widget.id, width: LiveWidgetLayout.widthShare(width, canvasWidth: docking.canvasWidth),
                      span: span, freezing: autoSpans, partners: partners.map { other in
            let otherWidth = LiveWidgetLayout.presetWidth(span, widget: other, column: columnWidth)
            return (other.id, LiveWidgetLayout.widthShare(otherWidth, canvasWidth: docking.canvasWidth))
        })
    }

    /// 선택 영역 비율의 칸에 살아 있는 웹 화면을 잘라 보인다.
    private var screen: some View {
        let status = session.status
        // 크기는 저장한 영역·사용자가 정한 폭·같은 줄 카드로만 정한다. 불러오기·클릭·이동 상태는 크기를 바꾸지 않는다.
        let imageHeight = LiveWidgetLayout.imageHeight(widget, width: shownWidth)
        // 낮은 영역은 비율 그대로 바깥 칸 가운데에 둔다.
        let height = draggedWidth == nil ? max(imageHeight, rowHeight ?? 0) : imageHeight
        return ZStack(alignment: .bottom) {
            if hasBeenVisible {
                LiveWidgetWebHost(session: session, generation: status.generation, isUnavailable: status.isUnavailable,
                                  appModel: docking.appModel, isVisible: isVisible,
                                  isEditing: isEditing || draggedWidth != nil,
                                  theme: widget.matchesLoungeColors ? LiveWidgetTheme(palette: palette) : nil,
                                  menu: { makeMenu() })
                    // 영역을 바꿔 세션이 새로 생기면 이전 웹뷰 칸을 남기지 않는다.
                    .id(ObjectIdentifier(session))
                    .frame(width: shownWidth, height: imageHeight)
                    .frame(maxHeight: .infinity)
            } else {
                Color.clear
                    .frame(width: shownWidth, height: imageHeight)
                    .frame(maxHeight: .infinity)
            }
            if let problem = status.problem {
                // 다시 확인하는 동안에는 지난 판정을 보이지 않는다.
                // 로그인 판정도 같다: 화면을 맞추는 중이나 자동 재확인 중에는 아직 확정이 아니므로(늦게 그려지는 화면은
                // 나중 확인에서 `apply` 가 판정을 거둔다) "로그인이 필요합니다" 를 보이지 않는다. 확인은 끝나는 대로 판정이
                // 다시 보이고, 로그인·다시 시도 단추는 확인 중에도 그대로 둔다. 뒤에서 하는 조용한 확인은 안내도 그대로 둔다.
                let needsLogin = problem == .login
                let checking = (status.isLoading && !status.isQuietCheck) || status.isRetrying
                stateBar(status.isEnteringService ? "전자결재 서비스 여는 중…" : checking ? "화면 확인 중…" : problem.message,
                         retries: needsLogin || !status.isLoading || status.isQuietCheck)
            } else if !status.hasPage, let error = status.error {
                stateBar(error, retries: true)
            } else if !status.hasPage {
                Text("화면을 불러오는 중입니다…")
                    .font(.caption)
                    .foregroundColor(palette.mutedColor)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            } else if let error = status.error {
                Button { session.dismissError() } label: {
                    Text(error).font(.caption2).foregroundColor(palette.dangerColor)
                        .lineLimit(3)
                        .padding(6)
                        .frame(maxWidth: .infinity)
                        .background(palette.dangerSoftColor, in: LoungeCorner.shape)
                }
                .buttonStyle(.plain)
                .help("눌러서 닫기")
            } else if let notice = status.notice {
                HStack(spacing: 4) {
                    Button { openOriginal() } label: {
                        Text("원본 열기")
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(palette.accentColor)
                            .lineLimit(1)
                    }
                    Button { session.dismissNotice() } label: {
                        Image(systemName: "xmark").font(.caption2).foregroundColor(palette.mutedColor)
                    }
                    .accessibilityLabel("알림 닫기")
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(palette.accentSoftColor))
                .help(notice)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(2)
            }
        }
        .frame(width: shownWidth, height: height)
        // 낮은 화면의 위·아래 남는 칸은 페이지의 바탕색으로 채운다.
        .background {
            if status.hasPage, status.problem == nil {
                RoundedRectangle(cornerRadius: LiveWidgetLayout.cornerRadius, style: .continuous)
                    .fill(widget.matchesLoungeColors ? palette.cardColor : (status.surround ?? .white))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: LiveWidgetLayout.cornerRadius, style: .continuous)
                .strokeBorder(snapped == nil ? palette.borderColor : palette.accentColor,
                              lineWidth: snapped == nil ? 1 : 2)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            if snapped != nil {
                Rectangle().fill(palette.accentColor).frame(width: 2, height: height + 24).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .top) {
            if let snapped {
                Text(snapped.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(palette.textColor)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.accentSoftColor))
                    .padding(.top, 4)
                    .allowsHitTesting(false)
            }
        }
    }

    /// 낮은 카드(수십 point)에도 들어가는 한 줄: 까닭, 다시 시도, 원본 열기. 아래의 보이지 않는 화면은 눌리지 않는다.
    private func stateBar(_ message: String, retries: Bool) -> some View {
        HStack(spacing: 8) {
            Text(message)
                .foregroundColor(palette.textColor)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .help(message)
            if retries {
                Button("다시 시도") { session.refresh() }
                    .fixedSize()
                    .help("저장한 페이지를 카드에서 다시 불러옵니다")
            }
            if session.status.problem == .login,
               let candidate = unipostSingleSavedAccount, !candidate.enabled {
                Button("자동 로그인") {
                    docking.appModel.setAutoLoginEnabled(true, origin: candidate.account.storageOrigin,
                                                         username: candidate.account.username)
                    openOriginal(forLogin: true)
                }
                .fixedSize()
                .help("저장된 계정(\(candidate.account.username))으로 자동 로그인을 켜고 새 탭에서 로그인한 뒤 카드를 다시 불러옵니다")
            }
            // 다시 로그인이 필요하면 보통 탭에서 로그인한다. 라운지로 돌아오면 카드가 스스로 다시 연다.
            Button(session.status.problem == .login ? "로그인" : "원본 열기") {
                openOriginal(forLogin: session.status.problem == .login)
            }
                .fixedSize()
                .help(session.status.problem == .login
                      ? "새 탭에서 로그인한 뒤 라운지로 돌아오면 카드를 다시 불러옵니다"
                      : "저장한 페이지를 브라우저의 새 탭에서 엽니다")
        }
        .font(.caption)
        .buttonStyle(.plain)
        .foregroundColor(palette.accentColor)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.accentSoftColor, in: LoungeCorner.shape)
        .contentShape(LoungeCorner.shape)
    }

    private func openOriginal(forLogin: Bool = false) {
        session.dismissNotice()
        let appModel = docking.appModel
        let before = appModel.browser.tabID
        docking.openLinks([LoungeLink(title: widget.title, url: widget.pageAddress)])
        // 새 탭이 열렸을 때만, 로그인 뒤 첫 화면으로 보내지면 저장한 주소로 한 번 돌아온다.
        if appModel.browser.tabID != before, let target = URL(string: widget.pageAddress) {
            if forLogin {
                appModel.markLoungeLoginRestoreTab(appModel.browser.tabID)
            }
            LiveWidgetLoginReturn.watch(appModel.browser, target: target, appModel: appModel,
                                        sourceSession: session, forLogin: forLogin)
        }
    }

    private var resizeHandle: some View {
        Label("크기 조절", systemImage: "arrow.up.left.and.arrow.down.right")
            .font(.caption2.weight(.semibold))
            .foregroundColor(palette.accentColor)
            .fixedSize()
            .padding(.vertical, 3)
            .accessibilityHidden(true)
            .overlay {
                LiveWidgetResizeHandle(name: "\(widget.title) 크기 조절", onChanged: dragResize,
                                       onEnded: endResize)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// 가로·세로 중 더 많이 끈 쪽을 따른다. 비율은 선택 영역 그대로다.
    private func dragged(from start: CGFloat, by translation: CGSize) -> CGFloat {
        let vertical = translation.height * LiveWidgetLayout.aspect(widget)
        let delta = abs(translation.width) >= abs(vertical) ? translation.width : vertical
        return LiveWidgetLayout.clampedWidth(start + delta, widget: widget, column: columnWidth)
    }

    private func dragResize(_ translation: CGSize) {
        if dragStartWidth == nil {
            dragStartWidth = savedWidth
            guides = snapGuides()
        }
        guard let start = dragStartWidth else { return }
        let free = dragged(from: start, by: translation)
        let guide = guides.min { abs($0.width - free) < abs($1.width - free) }
            .flatMap { abs($0.width - free) <= 10 ? $0 : nil }
        if let guide, guide.label != snapped?.label {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        snapped = guide
        draggedWidth = guide?.width ?? free
    }

    private func endResize(_ translation: CGSize) {
        if translation != .zero {
            dragResize(translation)
            if let span = snapped?.span {
                resize(span: span)
            } else if let width = draggedWidth {
                // 이웃에 맞춘 폭은 최소 폭 보정 없이 그대로 남긴다.
                store.setSize(widget.id, width: LiveWidgetLayout.widthShare(width, canvasWidth: docking.canvasWidth),
                              freezing: autoSpans)
            }
        }
        dragStartWidth = nil
        draggedWidth = nil
        snapped = nil
        guides = []
    }

    /// 나눈 폭, 이웃 카드와 같은 폭, 이웃의 가장자리에 닿는 폭. 모두 지금 카드가 가질 수 있는 범위 안만 쓴다.
    private func snapGuides() -> [LiveWidgetGuide] {
        var result: [LiveWidgetGuide] = LiveWidgetLayout.presets.filter(fits).map { span in
            LiveWidgetGuide(width: LiveWidgetLayout.presetWidth(span, widget: widget, column: columnWidth),
                            label: "\(LiveWidgetLayout.presetTitle(span)) 폭에 맞춤", span: span)
        }
        let lower = LiveWidgetLayout.clampedWidth(1, widget: widget, column: columnWidth)
        let upper = LiveWidgetLayout.clampedWidth(columnWidth, widget: widget, column: columnWidth)
        func add(_ width: CGFloat, _ label: String) {
            if width >= lower - 0.5, width <= upper + 0.5 { result.append(LiveWidgetGuide(width: width, label: label)) }
        }
        let own = neighbors[widget.id]
        for peer in store.widgets(in: widget.slot) where peer.id != widget.id {
            guard let frame = neighbors[peer.id] else { continue }
            add(frame.width, "옆 카드와 같은 폭")
            guard let own else { continue }
            add(frame.maxX - own.minX, "카드 가장자리에 맞춤")
            add(frame.minX - LiveWidgetLayout.spacing - own.minX, "옆 카드 앞에 맞춤")
        }
        return result
    }
}

/// 카드 크기가 바뀌어도 흔들리지 않도록 창 좌표로 끈 거리를 잰다. 거리는 오른쪽·아래가 양수다.
private struct LiveWidgetResizeHandle: NSViewRepresentable {
    var name: String
    var onChanged: (CGSize) -> Void
    var onEnded: (CGSize) -> Void

    func makeNSView(context: Context) -> LiveWidgetResizeHandleView {
        let view = LiveWidgetResizeHandleView(frame: .zero)
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.handle)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: LiveWidgetResizeHandleView, context: Context) {
        nsView.toolTip = "끌어서 비율을 유지한 채 크기를 바꿉니다"
        nsView.setAccessibilityLabel(name)
        nsView.setAccessibilityHelp("마우스로 끕니다. 카드를 오른쪽 클릭해서도 바꿀 수 있습니다.")
        nsView.onChanged = onChanged
        nsView.onEnded = onEnded
    }
}

private final class LiveWidgetResizeHandleView: NSView {
    var onChanged: ((CGSize) -> Void)?
    var onEnded: ((CGSize) -> Void)?
    private var start: NSPoint?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func mouseDown(with event: NSEvent) { start = event.locationInWindow }

    override func mouseDragged(with event: NSEvent) {
        if let translation = translation(event) { onChanged?(translation) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let translation = translation(event) else { return }
        start = nil
        onEnded?(translation)
    }

    private func translation(_ event: NSEvent) -> CGSize? {
        guard let start else { return nil }
        let point = event.locationInWindow
        return CGSize(width: point.x - start.x, height: start.y - point.y)
    }
}
