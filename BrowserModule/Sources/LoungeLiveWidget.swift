import SwiftUI
import AppKit
import WebKit
import UniformTypeIdentifiers

/// 라이브위젯: 웹페이지의 선택한 영역을 이 Mac 에만 저장해 두고 라운지 본문의 정한 자리에서 다시 그려 보인다.
/// 저장하는 것은 영역·배치 정보뿐이며 화면 이미지는 메모리에만 둔다. 라운지 서버·동기화에는 보내지 않는다.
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

// MARK: - 저장과 갱신 순서

@MainActor
final class LiveWidgetStore: ObservableObject {
    static let shared = LiveWidgetStore(
        directory: AppConfiguration.production().storeDirectory.appendingPathComponent("LiveWidgets", isDirectory: true))

    struct Status {
        var image: NSImage?
        var updatedAt: Date?
        var attemptedAt: Date?
        var error: String?
        var warning: String?
        var isLoading = false
    }

    /// 카드가 화면에 있는 동안의 자동 갱신 간격.
    static let autoRefreshInterval: TimeInterval = 60
    /// 화면에 다시 나타날 때 이 시간 안에 시도한 카드는 다시 불러오지 않는다(수동 새로 고침은 항상 동작).
    private static let appearThrottle: TimeInterval = 10

    @Published private(set) var widgets: [LiveWidget] = []
    @Published private(set) var statuses: [UUID: Status] = [:]
    @Published private(set) var storageProblem: String?

    private let fileURL: URL
    /// 읽지 못한 저장 파일은 덮어쓰지 않는다.
    private var writable = true
    private var queue: [UUID] = []
    private var isWorking = false
    private weak var appModel: AppModel?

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
            queue.removeAll { $0 == id }
            statuses[id] = nil
            storageProblem = nil
        } catch {
            storageProblem = "라이브위젯을 삭제하지 못했습니다: \(error.localizedDescription)"
        }
    }

    func widgets(in slot: LiveWidgetSlot) -> [LiveWidget] {
        widgets.filter { $0.slot == slot }
    }

    /// `target` 카드 앞에 넣는다. 없으면 그 자리의 맨 뒤.
    func move(_ id: UUID, to slot: LiveWidgetSlot, before target: UUID? = nil) {
        guard target != id, let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        var next = widgets
        var widget = next.remove(at: index)
        widget.dock = LiveWidgetDock(slot: slot.rawValue, width: widget.dock?.width)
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

    func setWidth(_ id: UUID, _ width: Double?) {
        guard let index = widgets.firstIndex(where: { $0.id == id }) else { return }
        var next = widgets
        next[index].dock = LiveWidgetDock(slot: next[index].dock?.slot ?? next[index].slot.rawValue, width: width)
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

    func refresh(_ id: UUID, appModel: AppModel, manual: Bool) {
        self.appModel = appModel
        var status = statuses[id] ?? Status()
        guard !status.isLoading else { return }
        if !manual, let last = status.attemptedAt, Date().timeIntervalSince(last) < Self.appearThrottle { return }
        status.isLoading = true
        statuses[id] = status
        queue.append(id)
        runNext()
    }

    /// 웹뷰는 한 번에 하나만 만든다.
    private func runNext() {
        guard !isWorking, !queue.isEmpty else { return }
        let id = queue.removeFirst()
        guard let widget = widgets.first(where: { $0.id == id }) else { runNext(); return }
        isWorking = true
        Task { @MainActor in
            var status = statuses[id] ?? Status()
            do {
                guard let appModel = appModel else { throw LiveWidgetError("브라우저를 사용할 수 없습니다.") }
                let result = try await LiveWidgetRenderer().render(widget, appModel: appModel)
                status.image = result.image
                status.warning = result.warning
                status.error = nil
                status.updatedAt = Date()
            } catch {
                status.error = error.localizedDescription
                status.warning = nil
            }
            status.attemptedAt = Date()
            status.isLoading = false
            if widgets.contains(where: { $0.id == id }) { statuses[id] = status }
            isWorking = false
            runNext()
        }
    }
}

// MARK: - 고정할 때의 측정과 다시 그리기

private final class LiveWidgetOnce<Value>: @unchecked Sendable {
    private var continuation: CheckedContinuation<Value?, Never>?
    init(_ continuation: CheckedContinuation<Value?, Never>) { self.continuation = continuation }
    func resume(_ value: Value?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

@MainActor
final class LiveWidgetRenderer: NSObject, WKNavigationDelegate {
    /// 페이지의 JavaScript 이름 공간과 분리된 세계. 값은 모두 callAsyncJavaScript 인자로만 넘긴다.
    private static let world = WKContentWorld.world(name: "HanLiveWidget")

    private var committed = false
    private var finished = false
    private var problem: String?
    private var route: BrowsingRoute = .direct
    private weak var appModel: AppModel?

    // MARK: 고정

    /// 고정할 수 없는 페이지면 이유를 돌려준다.
    static func pinProblem(model: LoginBrowserModel, webView: WKWebView) -> String? {
        guard webView.configuration.websiteDataStore.isPersistent else {
            return "비공개 세션의 페이지는 라이브위젯으로 저장하지 않습니다."
        }
        guard let raw = model.currentURL?.absoluteString, let valid = BrowserPreferences.validateWebURL(raw) else {
            return "일반 웹페이지(http·https)에서만 라이브위젯을 만들 수 있습니다."
        }
        guard let entry = model.sessionEntry, entry.url == valid else {
            return "로그인·결제·전송 결과 화면이나 비밀값이 든 주소는 라이브위젯으로 저장하지 않습니다."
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

    // MARK: 다시 그리기

    private static let positionScript = """
    window.scrollTo({ left: scrollX, top: scrollY, behavior: 'instant' });
    const viewX = documentX - scrollX, viewY = documentY - scrollY;
    let element = null;
    if (selector) { try { element = document.querySelector(selector); } catch (_) {} }
    let found = false, left = 0, top = 0;
    if (element) {
        let r = element.getBoundingClientRect();
        if (r.width > 0 && r.height > 0) {
            found = true;
            if (r.bottom <= 0 || r.top >= window.innerHeight || r.right <= 0 || r.left >= window.innerWidth) {
                element.scrollIntoView({ block: 'center', inline: 'nearest', behavior: 'instant' });
                r = element.getBoundingClientRect();
            }
            window.scrollBy({ left: r.left + dx - viewX, top: r.top + dy - viewY, behavior: 'instant' });
            r = element.getBoundingClientRect();
            left = r.left + dx; top = r.top + dy;
        }
    }
    if (!found) { left = documentX - window.scrollX; top = documentY - window.scrollY; }
    return { found: found, left: left, top: top, viewWidth: window.innerWidth, viewHeight: window.innerHeight,
             pageHeight: document.documentElement.scrollHeight, complete: document.readyState === 'complete' };
    """

    func render(_ widget: LiveWidget, appModel: AppModel) async throws -> (image: NSImage, warning: String?) {
        guard BrowserPreferences.validateWebURL(widget.url) != nil, let url = URL(string: widget.url) else {
            throw LiveWidgetError("저장된 주소를 열 수 없습니다.")
        }
        let size = NSSize(width: widget.viewportWidth, height: widget.viewportHeight)
        guard size.width >= 8, size.height >= 8, size.width <= 10_000, size.height <= 10_000,
              widget.width > 0, widget.height > 0, widget.pageZoom > 0 else {
            throw LiveWidgetError("저장된 영역 정보가 올바르지 않습니다. 삭제한 뒤 다시 만들어 주세요.")
        }
        guard let content = (appModel.browserWindow ?? NSApp.mainWindow)?.contentView else {
            throw LiveWidgetError("앱 창을 찾지 못했습니다. 새로 고침을 눌러 주세요.")
        }
        self.appModel = appModel

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = try await dataStore(for: url, appModel: appModel)
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.inactiveSchedulingPolicy = WKPreferences.InactiveSchedulingPolicy.none
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        // 보통 탭과 같은 광고 차단 상태여야 배치가 같다.
        if appModel.preferences.adBlockingEnabled {
            let list: WKContentRuleList? = await Self.bounded(5) { done in
                BrowserAdBlocker.shared.getRuleList(.full) { done($0) }
            }
            if let list { configuration.userContentController.add(list) }
        }

        // 창 안에 있어야 페이지가 그려지므로, 보이지 않고 눌리지 않는 칸을 맨 아래에 둔다.
        let host = LiveWidgetOffstageView(frame: NSRect(origin: .zero, size: size))
        host.alphaValue = 0
        host.setAccessibilityHidden(true)
        ScrollGestureWeb.prepare(configuration)
        let webView = WKWebView(frame: host.bounds, configuration: configuration)
        webView.pageZoom = CGFloat(widget.pageZoom)
        webView.navigationDelegate = self
        host.addSubview(webView)
        content.addSubview(host, positioned: .below, relativeTo: content.subviews.first)
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.removeFromSuperview()
            host.removeFromSuperview()
        }

        webView.load(URLRequest(url: url, timeoutInterval: 30))
        let loadDeadline = Date().addingTimeInterval(25)
        while !finished, problem == nil, Date() < loadDeadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        if let problem { throw LiveWidgetError(problem) }
        guard finished || committed else { throw LiveWidgetError("페이지를 불러오는 시간이 초과되었습니다.") }

        let arguments: [String: Any] = [
            "scrollX": widget.scrollX, "scrollY": widget.scrollY,
            "documentX": widget.documentX, "documentY": widget.documentY,
            "selector": widget.anchor ?? "", "dx": widget.anchorDX, "dy": widget.anchorDY
        ]
        // 늦게 채워지는 페이지: 위치가 두 번 연속 같아질 때까지, 최대 10초 기다린다.
        let start = Date()
        var previous: [Double] = []
        var position: [String: Any]?
        while Date().timeIntervalSince(start) < 10 {
            try await Task.sleep(nanoseconds: 700_000_000)
            if let problem { throw LiveWidgetError(problem) }
            guard let value = await Self.evaluate(webView, Self.positionScript, arguments: arguments) else { continue }
            position = value
            let found = (value["found"] as? Bool) ?? false
            let current = [Self.number(value["left"]) ?? 0, Self.number(value["top"]) ?? 0,
                           Self.number(value["pageHeight"]) ?? 0, found ? 1 : 0]
            let elapsed = Date().timeIntervalSince(start)
            let anchorSettled = widget.anchor == nil || found || elapsed > 6
            if current == previous, elapsed > 2, anchorSettled, (value["complete"] as? Bool) == true { break }
            previous = current
        }

        guard let final = webView.url, Self.isSamePage(url, final) else {
            throw LiveWidgetError("다른 페이지로 이동되었습니다. 로그인이 필요할 수 있으니 원본을 열어 확인해 주세요.")
        }
        guard let position, let left = Self.number(position["left"]), let top = Self.number(position["top"]),
              let viewWidth = Self.number(position["viewWidth"]), let viewHeight = Self.number(position["viewHeight"]),
              left >= -2, top >= -2, left + widget.width <= viewWidth + 2, top + widget.height <= viewHeight + 2 else {
            throw LiveWidgetError("저장한 영역을 찾지 못했습니다. 페이지 구성이 바뀌었을 수 있습니다.")
        }

        let zoom = widget.pageZoom
        let rect = NSRect(x: left * zoom, y: top * zoom, width: widget.width * zoom, height: widget.height * zoom)
            .intersection(webView.bounds)
        guard rect.width >= 1, rect.height >= 1 else { throw LiveWidgetError("저장한 영역이 화면 밖에 있습니다.") }
        let snapshot = WKSnapshotConfiguration()
        snapshot.rect = rect
        snapshot.afterScreenUpdates = true
        let image: NSImage? = await Self.bounded(8) { done in
            webView.takeSnapshot(with: snapshot) { image, _ in done(image) }
        }
        guard let image else { throw LiveWidgetError("영역 화면을 만들지 못했습니다.") }
        let missingAnchor = widget.anchor != nil && (position["found"] as? Bool) != true
        return (image, missingAnchor ? "원래 요소를 찾지 못해 저장한 좌표를 보여 줍니다." : nil)
    }

    /// 보통 탭과 같은 연결 경로·로그인 저장소를 쓴다. 연결 방식이 어긋나면 다른 연결로 열지 않고 실패한다.
    private func dataStore(for url: URL, appModel: AppModel) async throws -> WKWebsiteDataStore {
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
        let session = appModel.session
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

    private static func isSamePage(_ saved: URL, _ final: URL) -> Bool {
        func host(_ url: URL) -> String {
            let name = url.host?.lowercased() ?? ""
            return name.hasPrefix("www.") ? String(name.dropFirst(4)) : name
        }
        func path(_ url: URL) -> String { url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        return host(saved) == host(final) && path(saved) == path(final)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? false
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.cancel)
            return
        }
        if !mainFrame {
            decisionHandler(["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel)
            return
        }
        guard scheme == "http" || scheme == "https",
              appModel?.route(forHost: url.host, inherited: route) == route else {
            problem = "페이지가 이 위젯에서 열 수 없는 주소로 이동했습니다."
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame {
            if let status = (navigationResponse.response as? HTTPURLResponse)?.statusCode, status >= 400 {
                problem = "페이지를 열지 못했습니다 (서버 응답 \(status))."
                decisionHandler(.cancel)
                return
            }
        }
        if !navigationResponse.canShowMIMEType {
            if navigationResponse.isForMainFrame { problem = "화면으로 볼 수 없는 파일 주소입니다." }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committed = true
        finished = false
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { problem = "페이지가 중단되었습니다." }

    private func fail(_ error: Error) {
        // 페이지가 스스로 다음 이동을 시작한 취소는 실패가 아니다.
        guard (error as NSError).code != NSURLErrorCancelled, problem == nil else { return }
        problem = "페이지를 불러오지 못했습니다: \(error.localizedDescription)"
    }

    // MARK: 도우미

    /// 응답이 오지 않는 WebKit 호출에 기다리는 한도를 둔다.
    private static func bounded<Value>(_ seconds: Double,
                                       _ start: @escaping (@escaping (Value?) -> Void) -> Void) async -> Value? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            let once = LiveWidgetOnce(continuation)
            start { once.resume($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { once.resume(nil) }
        }
    }

    private static func evaluate(_ webView: WKWebView, _ body: String, arguments: [String: Any]) async -> [String: Any]? {
        await bounded(5) { done in
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: world) { result in
                if case .success(let value) = result { done(value as? [String: Any]) } else { done(nil) }
            }
        }
    }

    private static func number(_ value: Any?) -> Double? {
        guard let result = (value as? NSNumber)?.doubleValue, result.isFinite else { return nil }
        return result
    }
}

private final class LiveWidgetOffstageView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - 자동 갱신

/// 나타날 때 한 번, 화면에 있는 동안 주기적으로 다시 그린다.
private struct LiveWidgetAutoRefresh: ViewModifier {
    let id: UUID
    let appModel: AppModel

    func body(content: Content) -> some View {
        content
            .onAppear { LiveWidgetStore.shared.refresh(id, appModel: appModel, manual: false) }
            // 카드가 사라지면(라운지를 벗어나거나 삭제·숨기면) SwiftUI 가 이 작업을 취소한다.
            .task(id: id) {
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: UInt64(LiveWidgetStore.autoRefreshInterval * 1_000_000_000))
                    } catch {
                        return
                    }
                    // 앱이 뒤에 있거나 숨겨졌거나 창이 보이지 않으면 이번 차례는 건너뛴다.
                    guard NSApp.isActive, !NSApp.isHidden,
                          let window = appModel.browserWindow ?? NSApp.mainWindow,
                          !window.isMiniaturized, window.occlusionState.contains(.visible) else { continue }
                    LiveWidgetStore.shared.refresh(id, appModel: appModel, manual: false)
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
        .controlSize(.small)
        .help("라이브위젯 만들기 안내와 보이기")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) { guide }
    }

    private var guide: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("라이브위젯").font(.headline)
            note("만들기: 라운지를 닫고 원하는 웹페이지를 연 뒤, 브라우저 도구 막대의 카메라 메뉴에서 ‘라이브위젯’을 고릅니다.")
            note("영역 선택: 마우스를 올리면 자석처럼 강조되는 영역을 클릭하거나, 원하는 만큼 자유롭게 드래그합니다. (Esc: 취소) 이 Mac에만 저장합니다.")
            note("갱신: 카드를 오른쪽 클릭해 ‘새로 고침’을 고르면 바로 갱신합니다. 카드가 화면에 보이는 동안에는 약 1분마다 자동으로 갱신합니다.")
            if let problem = store.storageProblem {
                Text(problem).font(.caption).foregroundColor(palette.dangerColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !store.widgets.isEmpty {
                Toggle("라운지에 카드 보이기", isOn: Binding(get: { display == .shown },
                                                    set: { display = $0 ? .shown : .hidden }))
                note("배치: ‘배치 편집’을 누른 뒤 카드의 ‘끌어서 이동’을 점선 자리에 놓고, ‘크기 조절’을 끌어 크기를 바꿉니다. 카드를 오른쪽 클릭해서도 할 수 있습니다.")
                Button("카드 자리·크기 처음대로") { store.resetLayout() }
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
    static let defaultMaxWidth: CGFloat = 340
    /// 기본 폭을 정할 때 선택 영역 폭에 더하는 값(이전 카드 폭 유지).
    static let widthAllowance: CGFloat = 16
    static let minImageHeight: CGFloat = 60
    static let maxImageHeight: CGFloat = 640
    /// 영역 화면 모서리(continuous).
    static var imageShape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    static func aspect(_ widget: LiveWidget) -> CGFloat {
        let value = widget.width / widget.height
        return value.isFinite && value > 0 ? CGFloat(value) : 1.6
    }

    /// 칸보다 넓지 않고, 영역 화면이 너무 길어지지 않는 카드 폭.
    static func clampedWidth(_ wanted: CGFloat, widget: LiveWidget, column: CGFloat) -> CGFloat {
        let upper = max(1, min(column, max(minWidth, maxImageHeight * aspect(widget) + widthAllowance)))
        return min(upper, max(min(minWidth, upper), wanted)).rounded(.down)
    }

    static func cardWidth(_ widget: LiveWidget, column: CGFloat, canvasWidth: CGFloat) -> CGFloat {
        let natural = min(defaultMaxWidth, CGFloat(widget.width * widget.pageZoom) + widthAllowance)
        let wanted = widget.dock?.width.map { CGFloat($0) * canvasWidth } ?? natural
        return clampedWidth(wanted.isFinite ? wanted : natural, widget: widget, column: column)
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
private let liveWidgetDragType = UTType(exportedAs: "com.hanstree.HttpsDown.live-widget-id", conformingTo: .data).identifier

/// 한 자리의 카드들. 본문 흐름 안에서 제 높이를 차지하며, 비었고 편집 중이 아니면 아무것도 두지 않는다.
struct LiveWidgetDockView: View {
    let slot: LiveWidgetSlot
    let columnWidth: CGFloat
    let docking: LiveWidgetDocking
    @ObservedObject private var store = LiveWidgetStore.shared

    var body: some View {
        let items = store.widgets(in: slot)
        let editing = docking.isEditing.wrappedValue
        if docking.isVisible && columnWidth > 0 && (editing || !items.isEmpty) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(items) { widget in
                    if editing {
                        LiveWidgetDropTarget(slot: slot, before: widget.id, label: "\(slot.title) · ‘\(widget.title)’ 앞")
                    }
                    LiveWidgetCard(widget: widget, columnWidth: columnWidth, docking: docking)
                }
                if editing {
                    LiveWidgetDropTarget(slot: slot, before: nil,
                                         label: items.isEmpty ? slot.title : "\(slot.title) · 맨 뒤")
                }
            }
            .frame(width: columnWidth, alignment: .leading)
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
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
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
    let columnWidth: CGFloat
    let docking: LiveWidgetDocking
    @ObservedObject private var store = LiveWidgetStore.shared
    @Environment(\.bkPalette) private var palette
    /// 크기를 끄는 동안의 시작 폭과 지금 폭. 저장은 놓을 때 한 번만 한다.
    @State private var dragStartWidth: CGFloat?
    @State private var draggedWidth: CGFloat?
    @State private var confirmsRemoval = false

    private var status: LiveWidgetStore.Status { store.statuses[widget.id] ?? LiveWidgetStore.Status() }
    private var isEditing: Bool { docking.isEditing.wrappedValue }
    private var savedWidth: CGFloat {
        LiveWidgetLayout.cardWidth(widget, column: columnWidth, canvasWidth: docking.canvasWidth)
    }
    private var shownWidth: CGFloat {
        draggedWidth.map { LiveWidgetLayout.clampedWidth($0, widget: widget, column: columnWidth) } ?? savedWidth
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if isEditing { moveHandle }
            screen
            if isEditing { resizeHandle }
        }
        .frame(width: shownWidth, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu { menuItems }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("라이브위젯 \(widget.title)")
        .modifier(LiveWidgetAutoRefresh(id: widget.id, appModel: docking.appModel))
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
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.accentSoftColor))
            .contentShape(Rectangle())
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

    /// 이전 화면을 보이는 동안의 오류, 또는 좌표 경고.
    private var notice: String? {
        guard status.image != nil else { return status.error }
        return status.error.map { "\($0) 이전 화면입니다." } ?? status.warning
    }

    /// 화면에는 두지 않는 갱신 상태: 도움말과 손쉬운 사용에서만 읽는다.
    private var statusSummary: String {
        [status.isLoading ? "갱신 중" : nil, notice,
         status.updatedAt.map { "\(LoungeType.stamp($0)) 갱신" }]
            .compactMap { $0 }.joined(separator: "\n")
    }

    @ViewBuilder
    private var menuItems: some View {
        let peers = store.widgets(in: widget.slot)
        if let notice {
            Text(notice)
            Divider()
        }
        Button(status.isLoading ? "갱신 중…" : "새로 고침") {
            store.refresh(widget.id, appModel: docking.appModel, manual: true)
        }
        .disabled(status.isLoading)
        Button("원본 열기") {
            docking.openLinks([LoungeLink(title: widget.title, url: widget.url)])
        }
        Divider()
        Menu("위치") {
            ForEach(LiveWidgetSlot.allCases) { slot in
                Button {
                    if slot != widget.slot { store.move(widget.id, to: slot) }
                } label: {
                    if slot == widget.slot {
                        Label(slot.title, systemImage: "checkmark")
                    } else {
                        Text(slot.title)
                    }
                }
            }
        }
        Button("순서 앞으로") { store.shift(widget.id, by: -1) }
            .disabled(peers.first?.id == widget.id)
        Button("순서 뒤로") { store.shift(widget.id, by: 1) }
            .disabled(peers.last?.id == widget.id)
        Divider()
        Button("크게") { resize(to: savedWidth * 1.2) }
        Button("작게") { resize(to: savedWidth / 1.2) }
        Button("칸 너비에 맞춤") { resize(to: columnWidth) }
        Button("기본 크기") { store.setWidth(widget.id, nil) }
        Divider()
        Button(isEditing ? "배치 편집 완료" : "배치 편집") { docking.isEditing.wrappedValue.toggle() }
        Button("삭제…", role: .destructive) { confirmsRemoval = true }
    }

    private func resize(to wanted: CGFloat) {
        let width = LiveWidgetLayout.clampedWidth(wanted, widget: widget, column: columnWidth)
        store.setWidth(widget.id, LiveWidgetLayout.widthShare(width, canvasWidth: docking.canvasWidth))
    }

    /// 화면은 캡처한 비율 그대로 카드 폭에 채운다. 아직 없으면 선택 영역 비율의 칸을 잡아 둔다.
    private var screen: some View {
        let ratio = status.image.map { $0.size.width / $0.size.height } ?? LiveWidgetLayout.aspect(widget)
        let height = min(LiveWidgetLayout.maxImageHeight, shownWidth / ratio)
        return ZStack {
            if let image = status.image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(LiveWidgetLayout.imageShape)
            } else if let error = status.error {
                Text(error).font(.caption).foregroundColor(palette.dangerColor)
                    .multilineTextAlignment(.center)
            } else {
                Text("화면을 불러오는 중입니다…").font(.caption).foregroundColor(palette.mutedColor)
            }
        }
        .frame(width: shownWidth,
               height: status.image == nil ? max(LiveWidgetLayout.minImageHeight, height) : height)
        .contentShape(Rectangle())
        .help([widget.title, statusSummary].filter { !$0.isEmpty }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(widget.title) 선택 영역 화면")
        .accessibilityValue(statusSummary)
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
        let start = dragStartWidth ?? savedWidth
        dragStartWidth = start
        draggedWidth = dragged(from: start, by: translation)
    }

    private func endResize(_ translation: CGSize) {
        let start = dragStartWidth ?? savedWidth
        if translation != .zero { resize(to: dragged(from: start, by: translation)) }
        dragStartWidth = nil
        draggedWidth = nil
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
