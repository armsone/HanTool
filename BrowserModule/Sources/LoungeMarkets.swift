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
    var detailURL: URL {
        URL(string: "https://stock.naver.com/marketindex/exchange/FX_\(rawValue.uppercased())KRW/price")!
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

    /// 모든 카드가 공유하는 X 범위. 서울의 오늘을 기준으로 하며 마지막 관측일과 무관하다.
    func dateDomain(now: Date = Date()) -> ClosedRange<Date> { LoungeChartRange.domain(for: self, now: now) }
}

/// 차트 날짜는 달력 하루를 UTC 자정으로 표현한다. (표시·필터 모두 같은 기준)
enum LoungeChartRange {
    static let seoul = TimeZone(identifier: "Asia/Seoul") ?? TimeZone(secondsFromGMT: 9 * 3600)!

    /// `zone` 에서의 달력 날짜를 UTC 자정으로 옮긴다.
    static func civilDay(_ date: Date, in zone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return LoungeFXDates.calendar.date(from: parts) ?? date
    }

    static func seoulDay(_ date: Date) -> Date { civilDay(date, in: seoul) }

    static func domain(for period: LoungeFXPeriod, now: Date = Date()) -> ClosedRange<Date> {
        let calendar = LoungeFXDates.calendar
        let end = seoulDay(now)
        let start: Date
        switch period {
        case .week:
            start = calendar.date(byAdding: .day, value: -6, to: end) ?? end
        case .month:
            start = calendar.date(byAdding: .day, value: -29, to: end) ?? end
        case .halfYear, .year:
            let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: end)) ?? end
            start = calendar.date(byAdding: .month, value: period == .halfYear ? -5 : -11, to: monthStart) ?? monthStart
        }
        return start...end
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
struct LoungeMarketPanel: View, Equatable {
    let appModel: AppModel
    /// 한통 매출을 보여도 되는지 판단할 때 라운지의 현재 로그인 계정을 함께 본다.
    @ObservedObject var lounge: LoungeStore

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.appModel === rhs.appModel && lhs.lounge === rhs.lounge
    }
    @ObservedObject private var playground = HanstreePlaygroundStore.shared
    @ObservedObject private var fx = LoungeFXStore.shared
    @AppStorage("lounge.market.period", store: HTDBrowserDefaults.standard)
    private var period = LoungeFXPeriod.month
    @AppStorage("lounge.market.selected", store: HTDBrowserDefaults.standard)
    private var selectedRaw = "usd,jpy,gold,sales,kospi,kosdaq,btc,eth,pp,wti"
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
    @AppStorage("lounge.market.wti.defaulted.v1", store: HTDBrowserDefaults.standard)
    private var didDefaultWTI = false
    @State private var showingSettings = false
    @AppStorage("lounge.market.collapsed", store: HTDBrowserDefaults.standard) private var collapsed = false

    @State private var visibleColumns = 1

    private var cardGrid: some View {
        let ordered = shown(visibleOrder, reorder)
        return LoungeMarketRowLayout(collapsed: collapsed) {
            ForEach(Array(ordered.enumerated()), id: \.element) { index, id in
                let hidden = collapsed && index >= visibleColumns
                card(id)
                    .environment(\.loungeMarketGraphTint, LoungeMarketChartTint.color(for: id))
                    .modifier(LoungeMarketReorder(
                        id: id, controller: reorder,
                        titleGrip: LoungeMarketGrip(
                            controller: reorder, id: id,
                            label: "\(title(for: id)) 카드 순서 이동",
                            hint: "제목 줄을 끌어 순서를 바꿉니다. 키보드로는 설정의 손잡이를 쓰세요",
                            order: visibleOrder, commit: commit,
                            click: { openCard(id) },
                            nudge: { nudge(id, by: $0, in: visibleOrder, reorder) })))
                    .opacity(hidden ? 0 : 1)
                    .allowsHitTesting(!hidden)
                    .accessibilityHidden(hidden)
            }
        }
        .animation(reflow, value: shown(visibleOrder, reorder))
        .modifier(LoungeMarketReorderSpace(controller: reorder))
    }
    /// 카드 순서 이동과 설정 목록 순서 이동은 같은 저장 순서를 쓰되 추적은 따로 한다.
    @StateObject private var reorder = LoungeMarketReorderController()
    @StateObject private var options = LoungeMarketReorderController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.bkPalette) private var palette

    private var selected: Set<String> { Set(selectedRaw.split(separator: ",").map(String.init)) }
    private let marketOrder = ["usd", "jpy", "gold", "sales", "php", "eur", "cny", "kospi", "kosdaq", "btc", "eth", "pp", "wti"]
    private let choices: [(String, String)] = [
        ("usd", "미국 달러"), ("jpy", "일본 엔"), ("gold", "금 (원/돈)"),
        ("sales", "한통 매출"), ("php", "필리핀 페소"), ("eur", "유로"), ("cny", "중국 위안"),
        ("kospi", "코스피"), ("kosdaq", "코스닥"), ("btc", "비트코인"), ("eth", "이더리움"),
        ("pp", "폴리프로필렌"), ("wti", "WTI 원유 선물")
    ]

    /// 숨긴 카드까지 포함한 전체 순서. 저장값에 없는 카드는 기본 순서대로 뒤에 둔다.
    private var order: [String] {
        var seen = Set<String>()
        let saved = orderRaw.split(separator: ",").map(String.init)
        return (saved + marketOrder).filter { marketOrder.contains($0) && seen.insert($0).inserted }
    }

    /// 확정한 배열(보이는 카드 또는 선택 가능한 전체)을 저장 순서에 한 번 반영한다.
    /// 배열에 없는 숨은 카드는 제자리에 두고, 배열의 자리만 새 순서로 채운다.
    private func commit(_ arranged: [String]) {
        let members = Set(arranged)
        var queue = arranged
        let updated = order.map { members.contains($0) ? queue.removeFirst() : $0 }
        guard updated != order else { return }
        orderRaw = updated.joined(separator: ",")
    }

    /// 끌기 중이면 미리보기 배열, 아니면 저장 순서. 목록 구성이 달라졌으면 미리보기를 쓰지 않는다.
    private func shown(_ list: [String], _ controller: LoungeMarketReorderController) -> [String] {
        guard let preview = controller.preview, preview.count == list.count, Set(preview) == Set(list) else { return list }
        return preview
    }

    private var reflow: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.16)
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

    /// 설정과 순서 이동에 함께 쓰는 순서. 숨긴 카드도 자리를 바꿀 수 있어야 한다.
    private var availableOrder: [String] {
        order.filter(isAvailable)
    }

    /// 보조기술의 앞·뒤 이동. 한 칸 옮겨 바로 확정하고 결과를 한 번 알린다.
    private func nudge(_ id: String, by offset: Int, in list: [String], _ controller: LoungeMarketReorderController) {
        guard let index = list.firstIndex(of: id), list.indices.contains(index + offset) else { return }
        var arranged = list
        arranged.swapAt(index, index + offset)
        commit(arranged)
        controller.announceDone(id, in: arranged)
    }

    private func title(for id: String) -> String {
        choices.first { $0.0 == id }?.1 ?? id
    }

    private func destinationURL(for id: String) -> URL? {
        if let currency = LoungeFXCurrency(rawValue: id) {
            return currency.detailURL
        }
        switch id {
        case "gold": return LoungeMarketBenchmarkCard.Kind.gold.detailURL
        case "kospi": return LoungeMarketBenchmarkCard.Kind.kospi.detailURL
        case "kosdaq": return LoungeMarketBenchmarkCard.Kind.kosdaq.detailURL
        case "btc": return LoungeCryptoCoin.btc.upbitURL
        case "eth": return LoungeCryptoCoin.eth.upbitURL
        case "pp": return LoungePolypropyleneStore.sourceURL
        case "wti": return URL(string: "https://kr.investing.com/commodities/crude-oil")!
        case "sales": return salesAllowed ? LoungeSalesAccess.salesURL : nil
        default: return nil
        }
    }

    private func openCard(_ id: String) {
        guard isAvailable(id), let url = destinationURL(for: id) else { return }
        let opened = appModel.openExternalURLs([url.absoluteString])
        if opened.opened > 0 {
            appModel.setLoungePresented(false)
        }
    }

    @ViewBuilder private func card(_ id: String) -> some View {
        if let currency = LoungeFXCurrency(rawValue: id) {
            LoungeFXCard(currency: currency, period: period, store: fx, onOpen: { openCard(id) })
        } else if id == "gold" {
            LoungeMarketBenchmarkCard(kind: .gold, period: period, onOpen: { openCard(id) })
        } else if id == "kospi" {
            LoungeMarketBenchmarkCard(kind: .kospi, period: period, onOpen: { openCard(id) })
        } else if id == "kosdaq" {
            LoungeMarketBenchmarkCard(kind: .kosdaq, period: period, onOpen: { openCard(id) })
        } else if id == "btc" {
            LoungeCryptoCard(coin: .btc, period: period, onOpen: { openCard(id) })
        } else if id == "eth" {
            LoungeCryptoCard(coin: .eth, period: period, onOpen: { openCard(id) })
        } else if id == "pp" {
            LoungePolypropyleneCard(period: period, onOpenSource: { openCard(id) })
        } else if id == "wti" {
            LoungeWTICard(period: period, onOpen: { openCard(id) })
        } else if id == "sales", salesAllowed {
            LoungePrivateSalesCard(period: period, appModel: appModel, onOpen: { openCard(id) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                LoungeSectionTitle(title: "시장 시세", symbol: "chart.line.uptrend.xyaxis", showsRule: false)
                Spacer(minLength: 4)
                LoungeSegmentedPicker(title: "시세 표시", options: [(true, "접기"), (false, "펴기")],
                                      selection: $collapsed)
                .fixedSize()
                Button { showingSettings.toggle() } label: {
                    Image(systemName: "gearshape").frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("표시할 시장 시세 선택")
                .accessibilityLabel("시장 시세 선택")
                .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("표시할 시세").font(.headline)
                        let list = shown(availableOrder, options)
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(list.enumerated()), id: \.element) { index, id in
                                HStack(spacing: 6) {
                                    // 손잡이에서만 끌기가 시작되고, 체크박스는 따로 동작한다.
                                    Image(systemName: "line.3.horizontal")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundColor(palette.mutedColor)
                                        .frame(width: 18, height: 18)
                                        .accessibilityHidden(true)
                                        .overlay {
                                            LoungeMarketGrip(
                                                controller: options, id: id,
                                                label: "\(title(for: id)) 순서 이동",
                                                hint: "끌어서 순서를 바꾸거나 눌러서 이동할 위치를 고릅니다",
                                                order: availableOrder, commit: commit,
                                                click: {
                                                    if options.moving == id {
                                                        if let arranged = options.finishMove() { commit(arranged) }
                                                    } else {
                                                        options.beginMove(id, order: availableOrder)
                                                    }
                                                },
                                                nudge: { nudge(id, by: $0, in: availableOrder, options) })
                                        }
                                    Toggle(title(for: id), isOn: Binding(
                                        get: { selected.contains(id) },
                                        set: { enabled in
                                            var updated = selected
                                            if enabled { updated.insert(id) } else { updated.remove(id) }
                                            selectedRaw = marketOrder.filter(updated.contains).joined(separator: ",")
                                        }))
                                    .toggleStyle(.checkbox)
                                    .font(.system(size: 12))
                                    Spacer(minLength: 4)
                                    if let moving = options.moving, moving != id {
                                        Button("여기로") { options.place(index) }
                                            .buttonStyle(.lounge)
                                            .controlSize(.small)
                                            .accessibilityLabel("\(title(for: moving))을(를) \(title(for: id)) 자리 \(index + 1)번째로 이동")
                                    }
                                }
                                .modifier(LoungeMarketReorder(id: id, controller: options))
                            }
                        }
                        .animation(reflow, value: list)
                        .modifier(LoungeMarketReorderSpace(controller: options))
                        if let moving = options.moving {
                            HStack {
                                Spacer()
                                Button("취소") { options.cancel() }
                                    .buttonStyle(.lounge)
                                    .accessibilityLabel("\(title(for: moving)) 이동 취소")
                                Button("완료") {
                                    if let arranged = options.finishMove() { commit(arranged) }
                                }
                                .buttonStyle(.loungeProminent)
                                .keyboardShortcut(.defaultAction)
                                .accessibilityLabel("\(title(for: moving)) 이동 완료")
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .frame(width: 240)
                    .onDisappear { options.cancel() }
                }
                    LoungeSegmentedPicker(title: "기간",
                                          options: LoungeFXPeriod.allCases.map { (value: $0, title: $0.title) },
                                          selection: $period)
                    .fixedSize()
                    .help("시세 그래프 기간")
            }
            .loungeSectionHeader(palette: palette)
            cardGrid
        }
        .onGeometryChange(for: Int.self) { geometry in
            LoungeMarketRowLayout.capacity(geometry.size.width)
        } action: { visibleColumns = $0 }
        .onAppear {
            // `title(for:)` 를 그대로 넘기면 View(=이 컨트롤러를 가진 StateObject)를 붙잡아 순환 참조가 된다.
            let name: (String) -> String = { [choices] id in choices.first { $0.0 == id }?.1 ?? id }
            reorder.title = name
            options.title = name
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
            if !didDefaultWTI {
                updated.insert("wti")
                didDefaultWTI = true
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

/// 카드와 설정 목록이 함께 쓰는 순서 이동 추적기. 끌기와 이동 모드 모두 `preview` 만 바꾸고,
/// 놓기·완료에서만 호출한 쪽이 설정에 한 번 쓴다. 취소하면 `preview` 만 버린다.
@MainActor
private final class LoungeMarketReorderController: ObservableObject {
    /// 끌고 있는 항목.
    @Published private(set) var source: String?
    /// 클릭·키보드로 이동 중인 항목.
    @Published private(set) var moving: String?
    /// 놓기 전에 보여 줄 임시 배열. 없으면 저장된 순서를 그대로 보인다.
    @Published private(set) var preview: [String]?
    /// 포인터를 따라가는 항목 모습과 목록 안 왼쪽 위 기준 위치.
    @Published private(set) var floating: (image: NSImage, origin: CGPoint)?
    /// 항목 id 의 안내용 이름.
    var title: (String) -> String = { $0 }
    /// 항목과 목록 전체의 지금 위치를 읽는 view, 그리고 손잡이 view(포커스 복귀용).
    let items = NSMapTable<NSString, NSView>.strongToWeakObjects()
    let grips = NSMapTable<NSString, NSView>.strongToWeakObjects()
    weak var container: NSView?
    /// 끌기·이동을 시작한 때의 순서.
    private var order: [String] = []
    /// 시작 때 잰 자리들. 이웃이 움직여도 바뀌지 않아 떨림이 없다.
    private var slots: [CGRect] = []
    private var grab = CGPoint.zero
    private var image: NSImage?
    private var pressed: (id: String, origin: NSPoint, window: NSWindow)?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    func press(_ id: String, order base: [String], event: NSEvent) {
        guard let window = event.window else { return }
        if moving != id {
            cancel()
            order = base
        }
        pressed = (id, event.locationInWindow, window)
        installGuards(window)
    }

    func drag(_ event: NSEvent) {
        guard let pressed, moving == nil, event.window === pressed.window, let container else { return }
        let point = event.locationInWindow
        if source == nil {
            guard hypot(point.x - pressed.origin.x, point.y - pressed.origin.y) >= 3,
                  begin(pressed.id, origin: pressed.origin, in: container) else { return }
        }
        NSCursor.closedHand.set()
        // 한 열 배치에서 화면 끝으로 끌면 따라 넘긴다.
        items.object(forKey: pressed.id as NSString)?.enclosingScrollView?.contentView.autoscroll(with: event)
        let local = local(point, in: container)
        if let image { floating = (image, CGPoint(x: local.x - grab.x, y: local.y - grab.y)) }
        // 범위 밖이면 원래 순서. 자리 사이 틈에서는 직전 미리보기를 유지한다.
        var next = order
        if contains(point, in: container) {
            if let index = slots.firstIndex(where: { $0.contains(local) }) {
                next = arranged(pressed.id, to: index, in: order)
            } else {
                next = preview ?? order
            }
        }
        if preview != next { preview = next }
    }

    enum ReleaseOutcome {
        case commit([String])
        case click
        case cancel
    }

    /// 끌지 않고 놓으면 클릭. 끌었다면 범위 안에서 놓을 때만 확정하고, 밖이면 저장 없이 취소한다.
    func release(_ event: NSEvent) -> ReleaseOutcome {
        guard let pressed, event.window === pressed.window else {
            cancel()
            return .cancel
        }
        guard source != nil else {
            self.pressed = nil
            if moving == nil { removeGuards() }
            return .click
        }
        guard let container, contains(event.locationInWindow, in: container), let result = preview else {
            cancel()
            return .cancel
        }
        if let arranged = finish(pressed.id, result: result) { return .commit(arranged) }
        return .cancel
    }

    /// 클릭·키보드로 이동 모드에 들어간다. 이웃은 `place`·`step` 으로 고른 자리에 맞춰 미리 움직인다.
    func beginMove(_ id: String, order base: [String]) {
        cancel()
        order = base
        moving = id
        preview = base
        if let window = grips.object(forKey: id as NSString)?.window { installGuards(window) }
        restoreFocus(id)
        announce("\(title(id)) 이동 모드. \(spoken(id, in: base))")
    }

    /// 이동 모드에서 항목을 목록의 `index` 번째로 옮겨 미리 본다.
    func place(_ index: Int) {
        guard let moving, !order.isEmpty else { return }
        let next = arranged(moving, to: min(max(index, 0), order.count - 1), in: order)
        guard next != preview else { return }
        preview = next
        announce(spoken(moving, in: next))
    }

    func step(_ offset: Int) {
        guard let moving, let index = preview?.firstIndex(of: moving) else { return }
        place(index + offset)
    }

    /// 이동 모드의 완료. 바뀐 순서가 있으면 돌려준다.
    func finishMove() -> [String]? {
        guard let moving else { return nil }
        return finish(moving, result: preview ?? order)
    }

    /// 순서를 바로 바꾼 쪽(접근성 동작)에서 결과를 알린다.
    func announceDone(_ id: String, in list: [String]) {
        announce("이동 완료. \(spoken(id, in: list))")
    }

    /// Esc·바깥에서 놓기·창 이탈·취소 버튼. 저장은 하지 않는다.
    func cancel() {
        let id = source ?? moving
        let original = order
        endTracking()
        guard let id else { return }
        announce("이동 취소. \(spoken(id, in: original))")
        restoreFocus(id)
    }

    private func finish(_ id: String, result: [String]) -> [String]? {
        let original = order
        endTracking()
        announceDone(id, in: result)
        restoreFocus(id)
        return result != original ? result : nil
    }

    private func begin(_ id: String, origin: NSPoint, in container: NSView) -> Bool {
        let views = order.compactMap { items.object(forKey: $0 as NSString) }
        guard views.count == order.count, let index = order.firstIndex(of: id) else { return false }
        slots = views.map { frame(of: $0, in: container) }
        let start = local(origin, in: container)
        grab = CGPoint(x: start.x - slots[index].minX, y: start.y - slots[index].minY)
        // 숨기기 전에 실제로 그려진 모습을 떠 둔다.
        image = snapshot(views[index])
        source = id
        preview = order
        return true
    }

    private func endTracking() {
        removeGuards()
        pressed = nil
        slots = []
        image = nil
        if floating != nil { floating = nil }
        if preview != nil { preview = nil }
        if moving != nil { moving = nil }
        if source != nil {
            source = nil
            NSCursor.arrow.set()
        }
    }

    private func installGuards(_ window: NSWindow) {
        guard monitor == nil else { return }
        // Esc: 끌기·이동만 취소하고 라운지는 닫지 않는다.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isEscape = event.keyCode == 53
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard isEscape, let self, self.source != nil || self.moving != nil else { return false }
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

    private func removeGuards() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }

    /// `id` 를 `index` 번째로 옮긴 배열.
    private func arranged(_ id: String, to index: Int, in list: [String]) -> [String] {
        var result = list
        guard let from = result.firstIndex(of: id) else { return list }
        result.remove(at: from)
        result.insert(id, at: min(max(index, 0), result.count))
        return result
    }

    private func spoken(_ id: String, in list: [String]) -> String {
        "\(title(id)), 전체 \(list.count)개 중 \((list.firstIndex(of: id) ?? 0) + 1)번째"
    }

    /// 사건마다 한 번만 읽히도록 호출한 곳에서만 부른다.
    private func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text,
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func restoreFocus(_ id: String) {
        guard let grip = grips.object(forKey: id as NSString), let window = grip.window else { return }
        window.makeFirstResponder(grip)
        grip.scrollToVisible(grip.bounds)
    }

    /// 실제로 그려진 항목을 그림으로 뜬다.
    private func snapshot(_ view: NSView) -> NSImage? {
        guard let content = view.window?.contentView else { return nil }
        let rect = view.convert(view.bounds, to: content)
        guard let rep = content.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        content.cacheDisplay(in: rect, to: rep)
        let image = NSImage(size: rect.size)
        image.addRepresentation(rep)
        return image
    }

    /// 창 좌표를 목록 안 왼쪽 위 기준 좌표로 바꾼다.
    private func local(_ point: NSPoint, in container: NSView) -> CGPoint {
        let converted = container.convert(point, from: nil)
        return CGPoint(x: converted.x, y: container.isFlipped ? converted.y : container.bounds.height - converted.y)
    }

    private func frame(of view: NSView, in container: NSView) -> CGRect {
        let rect = view.convert(view.bounds, to: container)
        return CGRect(x: rect.minX, y: container.isFlipped ? rect.minY : container.bounds.height - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    /// 목록 안이고 스크롤로 가려지지 않은 곳인지.
    private func contains(_ point: NSPoint, in container: NSView) -> Bool {
        guard container.convert(container.bounds, to: nil).contains(point) else { return false }
        if let clip = container.enclosingScrollView?.contentView {
            return clip.bounds.contains(clip.convert(point, from: nil))
        }
        return true
    }
}

/// 항목이나 목록 뒤에 깔아 지금 위치만 알려 준다(클릭은 받지 않는다). `id` 가 없으면 목록 전체.
private struct LoungeMarketProbe: NSViewRepresentable {
    let controller: LoungeMarketReorderController
    let id: String?

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        if let id {
            controller.items.setObject(view, forKey: id as NSString)
        } else {
            controller.container = view
        }
    }
}

/// 목록 위에 포인터를 따라가는 항목 그림을 얹는다.
private struct LoungeMarketReorderSpace: ViewModifier {
    @ObservedObject var controller: LoungeMarketReorderController

    func body(content: Content) -> some View {
        content
            .background(LoungeMarketProbe(controller: controller, id: nil))
            .overlay(alignment: .topLeading) {
                if let floating = controller.floating {
                    Image(nsImage: floating.image)
                        .frame(width: floating.image.size.width, height: floating.image.size.height)
                        .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                        .offset(x: floating.origin.x, y: floating.origin.y)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// 끌기 손잡이. 카드는 제목 줄 위에, 설정 항목은 손잡이 그림 위에 덮는다.
/// 끌면 이동, 끌지 않고 누르면 `click`(카드는 열기, 설정 항목은 이동 모드).
private struct LoungeMarketGrip: NSViewRepresentable {
    let controller: LoungeMarketReorderController
    let id: String
    let label: String
    let hint: String
    /// 끌기 시작 때의 저장된 순서(미리보기가 아님).
    let order: [String]
    let commit: ([String]) -> Void
    let click: () -> Void
    let nudge: (Int) -> Void

    final class GripView: NSView {
        var controller: LoungeMarketReorderController?
        var id = ""
        var order: [String] = []
        var commit: ([String]) -> Void = { _ in }
        var click: () -> Void = {}
        var nudge: (Int) -> Void = { _ in }

        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: LoungeCorner.radius, yRadius: LoungeCorner.radius).fill() }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func mouseDown(with event: NSEvent) { controller?.press(id, order: order, event: event) }
        override func mouseDragged(with event: NSEvent) { controller?.drag(event) }
        override func mouseUp(with event: NSEvent) {
            switch controller?.release(event) {
            case .commit(let arranged): commit(arranged)
            case .click: click()
            case .cancel, nil: break
            }
        }
        /// 스페이스·Return 은 `click`, 이동 모드에서는 방향키로 자리를 고른다.
        override func keyDown(with event: NSEvent) {
            let moving = controller?.moving == id
            switch event.keyCode {
            case 49, 36, 76: click()
            case 126, 123: if moving { controller?.step(-1) } else { super.keyDown(with: event) }
            case 125, 124: if moving { controller?.step(1) } else { super.keyDown(with: event) }
            default: super.keyDown(with: event)
            }
        }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil, window != nil { controller?.cancel() }
        }
        override func accessibilityPerformPress() -> Bool {
            click()
            return true
        }
        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            [("앞으로 이동", -1), ("뒤로 이동", 1)].map { name, offset in
                NSAccessibilityCustomAction(name: name) { [weak self] in
                    self?.nudge(offset)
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
        view.order = order
        view.commit = commit
        view.click = click
        view.nudge = nudge
        view.toolTip = hint
        view.setAccessibilityLabel(label)
        controller.grips.setObject(view, forKey: id as NSString)
    }
}

/// 항목의 지금 위치를 알리고, 끄는 동안의 자리 표시와 이동 모드 표시를 맡는다.
/// 카드는 제목 줄만 손잡이로 덮어 카드 안의 버튼·링크를 가리지 않는다.
private struct LoungeMarketReorder: ViewModifier {
    let id: String
    @ObservedObject var controller: LoungeMarketReorderController
    /// 카드의 제목 줄 손잡이. 설정 항목은 행 안에 손잡이가 따로 있어 nil.
    var titleGrip: LoungeMarketGrip?
    @Environment(\.bkPalette) private var palette

    /// 카드 위 여백과 제목 한 줄의 높이.
    private static let handleHeight: CGFloat = 23

    private static func trailingActionWidth(for id: String) -> CGFloat {
        switch id {
        case "pp", "gold", "btc", "eth", "wti": 48
        case "kospi", "kosdaq", "usd", "jpy", "php", "eur", "cny": 60
        default: 0
        }
    }

    func body(content: Content) -> some View {
        content
            .opacity(controller.source == id ? 0.35 : 1)
            .background(LoungeMarketProbe(controller: controller, id: id))
            .overlay(alignment: .top) {
                if let titleGrip {
                    titleGrip
                        .frame(maxWidth: .infinity)
                        .frame(height: Self.handleHeight)
                        .padding(.trailing, Self.trailingActionWidth(for: id))
                }
            }
            .overlay {
                if controller.moving == id {
                    LoungeCorner.shape.strokeBorder(palette.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension View {
    @ViewBuilder
    func loungeMarketCardAction(_ onOpen: (() -> Void)?) -> some View {
        if let onOpen {
            self
                .contentShape(LoungeCorner.shape)
                .onTapGesture(perform: onOpen)
                .accessibilityAction { onOpen() }
        } else {
            self
        }
    }
}

/// 5개까지 한 줄에 배치하고, 6번째부터 다음 줄에 배치한다.
/// 스크롤 안에서 높이를 바르게 잴 수 있도록 제안받은 폭만으로 배치를 정한다.
private struct LoungeMarketRowLayout: Layout {
    let collapsed: Bool
    private static let fallbackCardWidth: CGFloat = 135
    private static let maximumColumns = 5
    private static let spacing: CGFloat = 8

    private func frames(width proposed: CGFloat?, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        guard !subviews.isEmpty else { return (.zero, []) }
        let itemCount = subviews.count
        let fallbackColumns = min(itemCount, Self.maximumColumns)
        let fallbackWidth = CGFloat(fallbackColumns) * Self.fallbackCardWidth
            + CGFloat(max(0, fallbackColumns - 1)) * Self.spacing
        let width = proposed.flatMap { $0.isFinite ? $0 : nil } ?? fallbackWidth
        let columns = min(itemCount, Self.capacity(width))
        let cardWidth = (width - CGFloat(columns - 1) * Self.spacing) / CGFloat(columns)
        // 접어 둔 행도 같은 폭으로 측정해 접기 전후에 카드 크기가 달라지지 않게 한다.
        let proposal = ProposedViewSize(width: cardWidth, height: nil)
        let height = subviews.map { $0.sizeThatFits(proposal).height }.max() ?? 0
        let frames = subviews.indices.map { index in
            CGRect(x: CGFloat(index % columns) * (cardWidth + Self.spacing),
                   y: CGFloat(index / columns) * (height + Self.spacing),
                   width: cardWidth, height: height)
        }
        let rows = collapsed ? 1 : (itemCount + columns - 1) / columns
        return (CGSize(width: width, height: CGFloat(rows) * (height + Self.spacing) - Self.spacing), frames)
    }

    static func capacity(_ width: CGFloat) -> Int {
        let maxFittingColumns = max(1, Int((width + Self.spacing) / (Self.fallbackCardWidth + Self.spacing)))
        return min(Self.maximumColumns, maxFittingColumns)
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

extension EnvironmentValues {
    @Entry var loungeMarketGraphTint: Color = Palette.color(0x4285F4)
}

enum LoungeMarketChartTint {
    static func color(for id: String) -> Color {
        switch id {
        case "usd", "pp": return Palette.color(0x10A37F)
        case "btc", "php", "wti": return Palette.color(0xFF6034)
        case "eur", "kospi", "eth": return Palette.color(0x4285F4)
        case "jpy", "cny", "sales": return Palette.color(0xEA4335)
        case "gold", "kosdaq": return Palette.color(0xFBBC04)
        default: return Palette.color(0x4285F4)
        }
    }
}

enum LoungeMarketCardMetrics {
    static let inset: CGFloat = 8
}

/// 그래프와 빈 그래프 안내는 위쪽 정보가 실제 차지하는 높이를 함께 쓴다.
struct LoungeMarketChartSlot: LayoutValueKey {
    static let defaultValue = false
}

struct LoungeMarketCardLayout: Layout {
    private let spacing: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let textProposal = ProposedViewSize(width: proposal.width, height: nil)
        let labels = subviews.filter { !$0[LoungeMarketChartSlot.self] }
        let textHeight = labels.reduce(CGFloat.zero) { $0 + $1.sizeThatFits(textProposal).height }
            + CGFloat(max(0, labels.count - 1)) * spacing
        return CGSize(width: proposal.width ?? 0, height: proposal.height ?? (textHeight * 2 + spacing))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let textProposal = ProposedViewSize(width: bounds.width, height: nil)
        let halfHeight = max(0, (bounds.height - spacing) / 2)
        var y = bounds.minY
        for subview in subviews {
            if subview[LoungeMarketChartSlot.self] {
                subview.place(at: CGPoint(x: bounds.maxX, y: bounds.maxY - halfHeight), anchor: .topTrailing,
                              proposal: ProposedViewSize(width: bounds.width, height: halfHeight))
            } else {
                let height = subview.sizeThatFits(textProposal).height
                subview.place(at: CGPoint(x: bounds.maxX, y: y), anchor: .topTrailing,
                              proposal: ProposedViewSize(width: bounds.width, height: height))
                y += height + spacing
            }
        }
    }
}

// MARK: - 환율 카드

private struct LoungeFXCard: View {
    let currency: LoungeFXCurrency
    let period: LoungeFXPeriod
    @ObservedObject var store: LoungeFXStore
    let onOpen: () -> Void
    @Environment(\.bkPalette) private var palette

    var body: some View {
        LoungeMarketCardLayout {
            HStack(spacing: 4) {
                Image(systemName: currency.symbol).accessibilityHidden(true)
                Text(currency.title).font(.system(size: 12, weight: .semibold))
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if currency != .php, let denominator = currency.denominator {
                    Text(denominator).font(.caption2).monospacedDigit().foregroundColor(palette.mutedColor)
                }
                Text("Frankfurter")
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
        .padding(LoungeMarketCardMetrics.inset)
        .frame(maxWidth: .infinity, alignment: .topTrailing)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(currency.title) 환율")
        .loungeMarketCardAction(onOpen)
    }

    @ViewBuilder private var placeholder: some View {
        Text("—").font(.system(size: 20, weight: .semibold)).foregroundColor(palette.mutedColor)
            .accessibilityLabel("환율 값 없음")
        VStack(alignment: .trailing, spacing: 8) {
            if store.isLoading || !store.failed {
                ProgressView().controlSize(.small)
                note("환율을 불러오는 중입니다")
            } else {
                note("환율을 받지 못했습니다")
                Button("다시 시도") { store.refresh(force: true) }.buttonStyle(.lounge).controlSize(.small)
                    .help("마지막 시도 1분 뒤부터 다시 받습니다")
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .layoutValue(key: LoungeMarketChartSlot.self, value: true)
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
        let domain = period.dateDomain()
        let start = domain.lowerBound
        let visible = samples(in: domain)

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

        if let first = visible.first, visible.last != nil {
            // 휴일을 넘는 여유보다 늦게 시작하면 기간 일부만 있다고 알린다.
            if first.date.timeIntervalSince(start) > 7 * 86_400 {
                note("일부 · \(LoungeFXDates.short(first.date))~")
            }
            chart(visible, domain: domain)
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        } else {
            note("\(period.title) 그래프에 필요한 관측값이 부족합니다")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        }
    }

    private func chart(_ samples: [LoungeMarketGraphPoint], domain: ClosedRange<Date>) -> some View {
        let first = samples.first?.date ?? Date()
        let last = samples.last?.date ?? first
        return LoungeMarketGraph(
            points: samples,
            label: "\(currency.title) \(period.title) 그래프, \(LoungeFXDates.speech(first))부터 \(LoungeFXDates.speech(last))까지",
            formatDate: { LoungeFXDates.label($0) },
            formatValue: { "\(number($0))원" },
            dateDomain: domain)
            .equatable()
    }

    /// 원본 전체 이력에서 일별로 직전 관측값을 이어, 휴일·주말·최근 빈 날도 값을 가진다.
    private func samples(in domain: ClosedRange<Date>) -> [LoungeMarketGraphPoint] {
        LoungeDailyCarry.series(store.points.compactMap { point in
            currency.value(point).map { (date: point.date, value: $0) }
        }, in: domain)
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
