import SwiftUI
import AppKit
import Charts

// MARK: - 환율 자료

/// 하루의 참고환율. 두 값은 같은 관측일의 같은 응답에서 계산한다.
struct LoungeFXPoint: Codable, Equatable, Sendable {
    /// 관측일(UTC 자정).
    let date: Date
    /// 1 USD 의 원화 값.
    let usdKRW: Double
    /// 100 JPY 의 원화 값.
    let jpy100KRW: Double
    /// 선택형 통화. 이전 캐시에도 필드가 없으므로 nil 로 읽힌다.
    let php100KRW: Double?
    let eurKRW: Double?
    let cnyKRW: Double?
}

enum LoungeFXCurrency: String, CaseIterable, Identifiable {
    case usd, jpy, php, eur, cny

    var id: String { rawValue }

    var title: String {
        switch self {
        case .usd: "미국 달러"
        case .jpy: "일본 엔"
        case .php: "필리핀 페소"
        case .eur: "유로"
        case .cny: "중국 위안"
        }
    }
    var denominator: String? {
        switch self {
        case .jpy: "100엔"
        case .php: "100페소"
        case .usd, .eur, .cny: nil
        }
    }
    var symbol: String {
        switch self {
        case .usd: "dollarsign.circle"
        case .jpy: "yensign.circle"
        case .php: "pesosign.circle"
        case .eur: "eurosign.circle"
        case .cny: "yensign.circle"
        }
    }
    func value(_ point: LoungeFXPoint) -> Double? {
        switch self {
        case .usd: point.usdKRW
        case .jpy: point.jpy100KRW
        case .php: point.php100KRW
        case .eur: point.eurKRW
        case .cny: point.cnyKRW
        }
    }
}

enum LoungeFXPeriod: String, CaseIterable, Identifiable {
    case week, month, halfYear, year

    var id: String { rawValue }
    var title: String {
        switch self {
        case .week: return "주간"
        case .month: return "월간"
        case .halfYear: return "반년"
        case .year: return "연간"
        }
    }

    /// 마지막 관측일에서 거슬러 올라간 시작일.
    func start(endingAt end: Date) -> Date {
        let (component, value): (Calendar.Component, Int) = switch self {
        case .week: (.day, -7)
        case .month: (.month, -1)
        case .halfYear: (.month, -6)
        case .year: (.year, -1)
        }
        return LoungeFXDates.calendar.date(byAdding: component, value: value, to: end) ?? end
    }
}

/// 관측일은 시각이 없는 날짜라, 읽기·쓰기를 모두 UTC 로 맞춰 하루가 밀리지 않게 한다.
enum LoungeFXDates {
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func formatter(_ format: String, locale: String = "en_US_POSIX") -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: locale)
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = format
        return formatter
    }

    static let wire = formatter("yyyy-MM-dd")
    private static let full = formatter("yyyy.M.d")
    private static let monthDay = formatter("M/d")
    private static let spoken = formatter("yyyy년 M월 d일", locale: "ko_KR")

    static func label(_ date: Date) -> String { full.string(from: date) }
    static func short(_ date: Date) -> String { monthDay.string(from: date) }
    static func speech(_ date: Date) -> String { spoken.string(from: date) }
}

/// 고정된 한 제공자에게서 기간 환율을 받는다. 쿠키·자격 증명·계정 정보는 보내지 않는다.
private enum LoungeFXClient {
    static let host = "api.frankfurter.dev"
    private static let byteLimit = 256 * 1024
    /// 1년에 휴장일을 넘길 여유를 더한다.
    private static let historyDays = 380
    private static let recentDays = 45

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        // 기본값에는 앱 이름·버전과 사용 언어가 들어가므로 일반 값으로 바꾼다.
        configuration.httpAdditionalHeaders = ["User-Agent": "market-client", "Accept-Language": "en",
                                               "Accept": "application/json"]
        return URLSession(configuration: configuration)
    }()

    private struct Response: Decodable {
        let base: String
        let rates: [String: [String: Double]]
    }

    static func history(now: Date) async throws -> [LoungeFXPoint] {
        let points = try await range(days: historyDays, now: now)
        // 제공자가 긴 기간의 표본 간격을 넓혀 보내면, 주간·월간 그래프용 최근 구간만 한 번 더 받아 합친다.
        guard let latest = points.last?.date,
              points.filter({ $0.date >= latest.addingTimeInterval(-28 * 86_400) }).count < 12,
              let recent = try? await range(days: recentDays, now: now) else { return points }
        var byDate = Dictionary(points.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
        for point in recent { byDate[point.date] = point }
        return byDate.values.sorted { $0.date < $1.date }
    }

    private static func range(days: Int, now: Date) async throws -> [LoungeFXPoint] {
        let start = now.addingTimeInterval(-Double(days) * 86_400)
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/v1/\(LoungeFXDates.wire.string(from: start))..\(LoungeFXDates.wire.string(from: now))"
        components.queryItems = [URLQueryItem(name: "base", value: "USD"),
                                 URLQueryItem(name: "symbols", value: "JPY,PHP,EUR,CNY,KRW")]
        guard let url = components.url else { throw URLError(.badURL) }

        let (bytes, response) = try await session.bytes(for: URLRequest(url: url), delegate: NoRedirect())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.host == host else {
            throw URLError(.badServerResponse)
        }
        guard http.expectedContentLength <= Int64(byteLimit) else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > byteLimit { throw URLError(.dataLengthExceedsMaximum) }
        }

        let decoded = try JSONDecoder().decode(Response.self, from: data)
        guard decoded.base == "USD" else { throw URLError(.cannotParseResponse) }
        // 달러·엔은 기존 그래프와 호환해 필수로 두고, 추가 통화는 빠진 값만 비워 둔다.
        let points = decoded.rates.compactMap { day, rates -> LoungeFXPoint? in
            guard let date = LoungeFXDates.wire.date(from: day),
                  let krw = rates["KRW"], let jpy = rates["JPY"],
                  krw.isFinite, jpy.isFinite, krw > 0, jpy > 0 else { return nil }
            func cross(_ code: String, factor: Double = 1) -> Double? {
                guard let rate = rates[code], rate.isFinite, rate > 0 else { return nil }
                return krw / rate * factor
            }
            return LoungeFXPoint(date: date, usdKRW: krw, jpy100KRW: krw / jpy * 100,
                                 php100KRW: cross("PHP", factor: 100),
                                 eurKRW: cross("EUR"), cnyKRW: cross("CNY"))
        }.sorted { $0.date < $1.date }
        guard !points.isEmpty else { throw URLError(.cannotParseResponse) }
        return points
    }
}

/// 마지막으로 받은 환율을 이 Mac 에 남겨, 새로 받지 못해도 관측일과 함께 보인다.
@MainActor
final class LoungeFXStore: ObservableObject {
    static let shared = LoungeFXStore()

    private struct Snapshot: Codable {
        let fetchedAt: Date
        let points: [LoungeFXPoint]
    }

    private static let cacheKey = "lounge.market.fx.v1"
    private static let freshFor: TimeInterval = 60 * 60
    private static let retryAfter: TimeInterval = 5 * 60
    private static let forcedInterval: TimeInterval = 60

    @Published private(set) var points: [LoungeFXPoint] = []
    @Published private(set) var fetchedAt: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    private var attemptedAt: Date?

    private init() {
        if let data = HTDBrowserDefaults.standard.data(forKey: Self.cacheKey),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            points = snapshot.points
            fetchedAt = snapshot.fetchedAt
        }
    }

    func refresh(force: Bool = false) {
        let now = Date()
        guard !isLoading else { return }
        // 시계가 뒤로 간 경우(음수 경과)는 오래된 것으로 본다.
        func within(_ date: Date?, _ interval: TimeInterval) -> Bool {
            guard let date else { return false }
            return (0..<interval).contains(now.timeIntervalSince(date))
        }
        if force {
            if within(attemptedAt, Self.forcedInterval) { return }
        } else {
            if !failed && !points.isEmpty && within(fetchedAt, Self.freshFor) { return }
            if failed && within(attemptedAt, Self.retryAfter) { return }
        }
        attemptedAt = now
        isLoading = true
        // 화면을 벗어나도 받던 요청은 끝낸다.
        Task {
            do {
                let received = try await LoungeFXClient.history(now: now)
                points = received
                fetchedAt = Date()
                failed = false
                if let data = try? JSONEncoder().encode(Snapshot(fetchedAt: Date(), points: received)) {
                    HTDBrowserDefaults.standard.set(data, forKey: Self.cacheKey)
                }
            } catch {
                failed = true
            }
            isLoading = false
        }
    }
}

// MARK: - 패널

/// 모아보기 바로 위의 시세. 선택한 통화·지수와 카드 순서를 로컬 설정에 저장한다.
struct LoungeMarketPanel: View {
    let appModel: AppModel
    /// 한통 매출을 보여도 되는지 판단할 때 라운지의 현재 로그인 계정을 함께 본다.
    @ObservedObject var lounge: LoungeStore
    @ObservedObject private var playground = HanstreePlaygroundStore.shared
    @ObservedObject private var fx = LoungeFXStore.shared
    @AppStorage("lounge.market.period", store: HTDBrowserDefaults.standard)
    private var period = LoungeFXPeriod.month
    @AppStorage("lounge.market.selected", store: HTDBrowserDefaults.standard)
    private var selectedRaw = "usd,jpy,gold,sales,kospi,kosdaq,btc,eth,pp"
    @AppStorage("lounge.market.order.v1", store: HTDBrowserDefaults.standard)
    private var orderRaw = ""
    @AppStorage("lounge.market.indices.defaulted.v1", store: HTDBrowserDefaults.standard)
    private var didDefaultIndices = false
    @AppStorage("lounge.market.sales.defaulted.v1", store: HTDBrowserDefaults.standard)
    private var didDefaultSales = false
    @AppStorage("lounge.market.crypto.defaulted.v1", store: HTDBrowserDefaults.standard)
    private var didDefaultCrypto = false
    @AppStorage("lounge.market.pp.defaulted.v1", store: HTDBrowserDefaults.standard)
    private var didDefaultPP = false
    @State private var showingSettings = false
    @State private var reorder = LoungeMarketReorderController()

    private var selected: Set<String> { Set(selectedRaw.split(separator: ",").map(String.init)) }
    private let marketOrder = ["usd", "jpy", "gold", "sales", "php", "eur", "cny", "kospi", "kosdaq", "btc", "eth", "pp"]
    private let choices: [(String, String)] = [
        ("usd", "미국 달러"), ("jpy", "일본 엔"), ("gold", "금 (원/돈)"),
        ("sales", "한통 매출"), ("php", "필리핀 페소"), ("eur", "유로"), ("cny", "중국 위안"),
        ("kospi", "코스피"), ("kosdaq", "코스닥"), ("btc", "비트코인"), ("eth", "이더리움"),
        ("pp", "폴리프로필렌")
    ]

    /// 숨긴 카드까지 포함한 전체 순서. 저장값에 없는 카드는 기본 순서대로 뒤에 둔다.
    private var order: [String] {
        var seen = Set<String>()
        let saved = orderRaw.split(separator: ",").map(String.init)
        return (saved + marketOrder).filter { marketOrder.contains($0) && seen.insert($0).inserted }
    }

    /// 끌어 놓은 카드를 대상 카드의 자리로 옮긴다. 앞·뒤 어느 방향이든 같다.
    private func move(_ source: String, to target: String) {
        var updated = order
        guard source != target, let from = updated.firstIndex(of: source),
              let to = updated.firstIndex(of: target) else { return }
        updated.remove(at: from)
        updated.insert(source, at: to)
        orderRaw = updated.joined(separator: ",")
    }

    /// 한통 매출은 놀이터 서버가 현재 세션을 확인하고 라운지가 같은 계정으로 로그인했을 때만 나온다(그 밖의 시세는 그대로).
    /// 저장된 선택값은 건드리지 않고 보이는 것만 거른다.
    private var salesAllowed: Bool {
        LoungeSalesAccess.isAllowed(playground: playground, lounge: lounge)
    }

    private func isAvailable(_ id: String) -> Bool {
        id != "sales" || salesAllowed
    }

    private var visibleOrder: [String] {
        order.filter { selected.contains($0) && isAvailable($0) }
    }

    private func moveVisible(_ id: String, by offset: Int) {
        let visible = visibleOrder
        guard let index = visible.firstIndex(of: id), visible.indices.contains(index + offset) else { return }
        move(id, to: visible[index + offset])
    }

    private func title(for id: String) -> String {
        choices.first { $0.0 == id }?.1 ?? id
    }

    @ViewBuilder private func card(_ id: String) -> some View {
        if let currency = LoungeFXCurrency(rawValue: id) {
            LoungeFXCard(currency: currency, period: period, store: fx)
        } else if id == "gold" {
            LoungeMarketBenchmarkCard(kind: .gold, period: period)
        } else if id == "kospi" {
            LoungeMarketBenchmarkCard(kind: .kospi, period: period)
        } else if id == "kosdaq" {
            LoungeMarketBenchmarkCard(kind: .kosdaq, period: period)
        } else if id == "btc" {
            LoungeCryptoCard(coin: .btc, period: period)
        } else if id == "eth" {
            LoungeCryptoCard(coin: .eth, period: period)
        } else if id == "pp" {
            LoungePolypropyleneCard(period: period) {
                let opened = appModel.openExternalURLs([LoungePolypropyleneStore.sourceURL.absoluteString])
                if opened.opened > 0 {
                    appModel.setLoungePresented(false)
                }
            }
        } else if id == "sales", salesAllowed {
            LoungePrivateSalesCard(period: period, appModel: appModel)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom) {
                LoungeSectionTitle(title: "시장 시세", symbol: "chart.line.uptrend.xyaxis", showsRule: false)
                Spacer(minLength: 4)
                Button { showingSettings.toggle() } label: {
                    Image(systemName: "gearshape").frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("표시할 시장 시세 선택")
                .accessibilityLabel("시장 시세 선택")
                .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("표시할 시세").font(.headline)
                        ForEach(choices.filter { isAvailable($0.0) }, id: \.0) { id, title in
                            Toggle(title, isOn: Binding(
                                get: { selected.contains(id) },
                                set: { enabled in
                                    var updated = selected
                                    if enabled { updated.insert(id) } else { updated.remove(id) }
                                    selectedRaw = marketOrder.filter(updated.contains).joined(separator: ",")
                                }))
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                        }
                    }
                    .padding(12)
                    .frame(width: 190)
                }
                    Picker("기간", selection: $period) {
                        ForEach(LoungeFXPeriod.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                    .help("시세 그래프 기간")
            }
            LoungeMarketRowLayout {
                ForEach(visibleOrder, id: \.self) { id in
                    card(id).modifier(LoungeMarketReorder(
                        id: id, title: title(for: id), controller: reorder,
                        move: { move(id, to: $0) },
                        step: { moveVisible(id, by: $0) }))
                }
            }
        }
        .onAppear {
            // 기존 선택값을 유지하며 한통 매출과 코스피·코스닥은 각각 처음 한 번만 보탠다.
            var updated = selected
            if !didDefaultSales {
                updated.insert("sales")
                didDefaultSales = true
            }
            if !didDefaultIndices {
                updated.formUnion(["kospi", "kosdaq"])
                didDefaultIndices = true
            }
            if !didDefaultCrypto {
                updated.formUnion(["btc", "eth"])
                didDefaultCrypto = true
            }
            if !didDefaultPP {
                updated.insert("pp")
                didDefaultPP = true
            }
            let normalized = marketOrder.filter(updated.contains).joined(separator: ",")
            if selectedRaw != normalized { selectedRaw = normalized }
        }
        .task {
            while !Task.isCancelled {
                fx.refresh()
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            fx.refresh()
        }
    }
}

/// 제목 줄의 마우스를 직접 추적한다. 순서는 다른 카드 위에서 놓을 때만 바꾸므로 취소하면 그대로다.
@MainActor
private final class LoungeMarketReorderController: ObservableObject {
    @Published private(set) var source: String?
    @Published private(set) var target: String?
    /// 카드 전체의 지금 위치를 읽는 view.
    let cards = NSMapTable<NSString, NSView>.strongToWeakObjects()
    private var pressed: (id: String, origin: NSPoint, window: NSWindow)?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    func press(_ id: String, event: NSEvent) {
        cancel()
        guard let window = event.window else { return }
        pressed = (id, event.locationInWindow, window)
        // Esc: 끌기만 취소하고 라운지는 닫지 않는다.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isEscape = event.keyCode == 53
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard isEscape, let self, self.source != nil else { return false }
                self.cancel()
                return true
            }
            return consumed ? nil : event
        }
        // 앱·창을 벗어나 놓기를 받지 못할 수 있으면 취소한다.
        for (name, object) in [(NSApplication.didResignActiveNotification, nil as AnyObject?),
                               (NSWindow.didResignKeyNotification, window as AnyObject?)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }
    }

    func drag(_ event: NSEvent) {
        guard let pressed, event.window === pressed.window else { return }
        let point = event.locationInWindow
        if source == nil {
            guard hypot(point.x - pressed.origin.x, point.y - pressed.origin.y) >= 3 else { return }
            source = pressed.id
        }
        NSCursor.closedHand.set()
        // 한 열 배치에서 화면 끝으로 끌면 따라 넘긴다.
        cards.object(forKey: pressed.id as NSString)?.enclosingScrollView?.contentView.autoscroll(with: event)
        let hit = card(at: point)
        let next = hit == pressed.id ? nil : hit
        if target != next { target = next }
    }

    /// 놓은 곳이 다른 카드의 보이는 영역이면 그 카드 id.
    func release(_ event: NSEvent) -> String? {
        defer { cancel() }
        guard let pressed, let source, event.window === pressed.window,
              let hit = card(at: event.locationInWindow), hit != source else { return nil }
        return hit
    }

    func cancel() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        pressed = nil
        if target != nil { target = nil }
        if source != nil {
            source = nil
            NSCursor.arrow.set()
        }
    }

    private func card(at point: NSPoint) -> String? {
        guard let window = pressed?.window, let content = window.contentView,
              content.convert(content.bounds, to: nil).contains(point) else { return nil }
        for case let id as NSString in cards.keyEnumerator() {
            guard let view = cards.object(forKey: id), view.window === window, !view.isHiddenOrHasHiddenAncestor,
                  view.convert(view.bounds, to: nil).contains(point) else { continue }
            // 스크롤로 가려진 부분은 맞은 것으로 보지 않는다.
            if let clip = view.enclosingScrollView?.contentView,
               !clip.convert(clip.bounds, to: nil).contains(point) { continue }
            return id as String
        }
        return nil
    }
}

/// 카드 뒤에 깔아 지금 위치만 알려 준다(클릭은 받지 않는다).
private struct LoungeMarketCardProbe: NSViewRepresentable {
    let controller: LoungeMarketReorderController
    let id: String

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        controller.cards.setObject(view, forKey: id as NSString)
    }
}

/// 제목 줄 위에 덮는 손잡이.
private struct LoungeMarketGrip: NSViewRepresentable {
    let controller: LoungeMarketReorderController
    let id: String
    let title: String
    let move: (String) -> Void
    let step: (Int) -> Void

    final class GripView: NSView {
        var controller: LoungeMarketReorderController?
        var id = ""
        var move: (String) -> Void = { _ in }
        var step: (Int) -> Void = { _ in }

        override var mouseDownCanMoveWindow: Bool { false }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) { controller?.press(id, event: event) }
        override func mouseDragged(with event: NSEvent) { controller?.drag(event) }
        override func mouseUp(with event: NSEvent) {
            if let target = controller?.release(event) { move(target) }
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil, window != nil { controller?.cancel() }
        }
        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            [("앞으로 이동", -1), ("뒤로 이동", 1)].map { name, offset in
                NSAccessibilityCustomAction(name: name) { [weak self] in
                    self?.step(offset)
                    return true
                }
            }
        }
    }

    func makeNSView(context: Context) -> GripView {
        let view = GripView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.handle)
        return view
    }

    func updateNSView(_ view: GripView, context: Context) {
        view.controller = controller
        view.id = id
        view.move = move
        view.step = step
        view.toolTip = "제목을 끌어 다른 카드에 놓으면 순서가 바뀝니다"
        view.setAccessibilityLabel("\(title) 카드 순서 이동")
    }
}

/// 카드 제목 줄만 끌기 손잡이로 덮고, 놓기는 카드 전체에서 받는다. 카드 안의 버튼은 가리지 않는다.
private struct LoungeMarketReorder: ViewModifier {
    let id: String
    let title: String
    @ObservedObject var controller: LoungeMarketReorderController
    /// 놓은 대상 카드 id 를 받는다.
    let move: (String) -> Void
    let step: (Int) -> Void
    @Environment(\.bkPalette) private var palette

    /// 카드 위 여백과 제목 한 줄의 높이.
    private static let handleHeight: CGFloat = 23

    private static func trailingActionWidth(for id: String) -> CGFloat {
        switch id {
        case "pp", "gold", "btc", "eth": 48
        case "kospi", "kosdaq", "usd", "jpy", "php", "eur", "cny": 60
        default: 0
        }
    }

    func body(content: Content) -> some View {
        content
            .opacity(controller.source == id ? 0.6 : 1)
            .background(LoungeMarketCardProbe(controller: controller, id: id))
            .overlay(alignment: .top) {
                LoungeMarketGrip(controller: controller, id: id, title: title, move: move, step: step)
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.handleHeight)
                    .padding(.trailing, Self.trailingActionWidth(for: id))
            }
            .overlay {
                if controller.target == id {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(palette.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// 5개까지 한 줄에 배치하고, 6번째부터 다음 줄에 배치한다.
/// 스크롤 안에서 높이를 바르게 잴 수 있도록 제안받은 폭만으로 배치를 정한다.
private struct LoungeMarketRowLayout: Layout {
    private static let fallbackCardWidth: CGFloat = 135
    private static let maximumColumns = 5
    private static let spacing: CGFloat = 8
    private static let minimumCardHeight: CGFloat = 132

    private func frames(width proposed: CGFloat?, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        let itemCount = subviews.count
        let fallbackColumns = min(itemCount, Self.maximumColumns)
        let fallbackWidth = CGFloat(fallbackColumns) * Self.fallbackCardWidth
            + CGFloat(max(0, fallbackColumns - 1)) * Self.spacing
        let width = proposed.flatMap { $0.isFinite ? $0 : nil } ?? fallbackWidth
        let maxFittingColumns = max(1, Int((width + Self.spacing) / (Self.fallbackCardWidth + Self.spacing)))
        let columns = min(itemCount, Self.maximumColumns, maxFittingColumns)
        let cardWidth = (width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns)
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height }
        let cardHeight = max(heights.max() ?? 0, Self.minimumCardHeight)
        let rows = (itemCount + columns - 1) / columns
        let frames = subviews.indices.map { index in
            let row = index / columns
            let column = index % columns
            return CGRect(x: CGFloat(column) * (cardWidth + Self.spacing),
                          y: CGFloat(row) * (cardHeight + Self.spacing),
                          width: cardWidth, height: cardHeight)
        }
        let height = CGFloat(rows) * cardHeight + CGFloat(max(0, rows - 1)) * Self.spacing
        return (CGSize(width: width, height: height), frames)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        frames(width: proposal.width, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews).frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

// MARK: - 환율 카드

private struct LoungeFXCard: View {
    let currency: LoungeFXCurrency
    let period: LoungeFXPeriod
    @ObservedObject var store: LoungeFXStore
    @Environment(\.bkPalette) private var palette

    private static let chartHeight: CGFloat = 40
    /// 이 간격을 넘게 비면 선을 잇지 않는다.
    private static let gapLimit: TimeInterval = 10 * 86_400

    private struct Sample: Identifiable {
        let date: Date
        let value: Double
        let segment: Int
        var id: Date { date }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: currency.symbol).accessibilityHidden(true)
                Text(currency.title).font(.system(size: 12, weight: .semibold))
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if currency != .php, let denominator = currency.denominator {
                    Text(denominator).font(.caption2).monospacedDigit().foregroundColor(palette.mutedColor)
                }
                Link("Frankfurter", destination: URL(string: "https://\(LoungeFXClient.host)")!)
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                    .accessibilityLabel("Frankfurter 환율 출처")
            }
            .lineLimit(1)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isHeader)

            if let latest = store.points.last {
                content(latest)
            } else {
                placeholder
            }
        }
        // 날씨 카드와 같은 바탕·테두리·모서리.
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(currency.title) 환율")
    }

    private var placeholder: some View {
        VStack(alignment: .trailing, spacing: 5) {
            Text("—").font(.system(size: 20, weight: .semibold)).foregroundColor(palette.mutedColor)
                .accessibilityLabel("환율 값 없음")
            VStack(alignment: .trailing, spacing: 8) {
                if store.isLoading || !store.failed {
                    ProgressView().controlSize(.small)
                    note("환율을 불러오는 중입니다")
                } else {
                    note("환율을 받지 못했습니다")
                    Button("다시 시도") { store.refresh(force: true) }.controlSize(.small)
                        .help("마지막 시도 1분 뒤부터 다시 받습니다")
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .frame(height: Self.chartHeight + 12)
        }
    }

    @ViewBuilder
    private func content(_ latest: LoungeFXPoint) -> some View {
        if let value = currency.value(latest) {
            content(latest, value: value)
        } else {
            note("\(currency.title) 환율 자료가 없습니다")
        }
    }

    @ViewBuilder private func content(_ latest: LoungeFXPoint, value: Double) -> some View {
        let start = period.start(endingAt: latest.date)
        let visible = samples(from: start)

        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(number(value)).font(.system(size: 18, weight: .semibold)).monospacedDigit()
            Text("원").font(.system(size: 12)).foregroundColor(palette.text2Color)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(currency.denominator ?? currency.title) \(number(value))원, \(LoungeFXDates.speech(latest.date)) 관측")

        note(currency == .php ? "\(LoungeFXDates.short(latest.date)) 100페소 기준" : LoungeFXDates.short(latest.date))
            .help("Frankfurter 가 제공하는 일별 참고환율입니다. 실시간 거래 시세가 아닙니다.")

        if visible.count >= 2, let first = visible.first, let last = visible.last {
            // 휴일을 넘는 여유보다 늦게 시작하면 기간 일부만 있다고 알린다.
            if first.date.timeIntervalSince(start) > 7 * 86_400 {
                note("일부 · \(LoungeFXDates.short(first.date))~")
            }
            Spacer(minLength: 0)
            chart(visible)
        } else {
            Spacer(minLength: 0)
            note("\(period.title) 그래프에 필요한 관측값이 부족합니다")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .frame(height: Self.chartHeight)
        }
    }

    private func status(_ latest: LoungeFXPoint) -> some View {
        let age = store.fetchedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        let delayed = store.failed || age > 24 * 3600
        // 주말·연휴보다 오래된 관측일도 지연으로 알린다.
        let old = Date().timeIntervalSince(latest.date) > 7 * 86_400
        return VStack(alignment: .trailing, spacing: 2) {
            note("\(LoungeFXDates.label(latest.date)) 일별 참고환율")
            if delayed || old {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    Text(delayed ? "갱신 지연\(store.fetchedAt.map { " · \(LoungeType.stamp($0)) 받음" } ?? "")" : "오래된 관측값")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption2)
                .foregroundColor(palette.warnColor)
            }
        }
        .help("Frankfurter 가 제공하는 일별 참고환율입니다. 실시간 거래 시세가 아닙니다.")
    }

    private func change(from first: Sample, to last: Sample) -> some View {
        let difference = last.value - first.value
        let percent = difference / first.value * 100
        // 표시 자릿수에서 0 이면 보합.
        let direction = abs(difference) < 0.005 ? 0 : difference > 0 ? 1 : -1
        let mark = direction > 0 ? "▲" : direction < 0 ? "▼" : "―"
        let color = direction > 0 ? palette.dangerColor
            : direction < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor
        return Text("\(mark) \(number(abs(difference)))원 (\(number(abs(percent)))%)")
            .font(.system(size: 11, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(color)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .help("\(LoungeFXDates.label(first.date)) 대비")
            .accessibilityLabel("\(LoungeFXDates.speech(first.date))보다 \(number(abs(difference)))원, \(number(abs(percent)))퍼센트 \(direction > 0 ? "상승" : direction < 0 ? "하락" : "변동 없음")")
    }

    private func chart(_ samples: [Sample]) -> some View {
        let first = samples.first?.date ?? Date()
        let last = samples.last?.date ?? first
        return LoungeMarketGraph(
            points: samples.map { LoungeMarketGraphPoint(date: $0.date, value: $0.value, segment: $0.segment) },
            label: "\(currency.title) \(period.title) 그래프, \(LoungeFXDates.speech(first))부터 \(LoungeFXDates.speech(last))까지",
            color: palette.accentColor,
            formatDate: { LoungeFXDates.label($0) },
            formatValue: { "\(number($0))원" })
    }

    private func samples(from start: Date) -> [Sample] {
        var segment = 0
        var previous: Date?
        return store.points.filter { $0.date >= start }.compactMap { point in
            if let previous, point.date.timeIntervalSince(previous) > Self.gapLimit { segment += 1 }
            previous = point.date
            guard let value = currency.value(point) else { return nil }
            return Sample(date: point.date, value: value, segment: segment)
        }
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR")))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundColor(palette.mutedColor)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.trailing)
    }
}
