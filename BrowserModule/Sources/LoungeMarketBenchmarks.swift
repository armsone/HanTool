import AppKit
import SwiftUI
import Charts

struct LoungeMarketGraphPoint: Identifiable, Equatable {
    let date: Date
    let value: Double
    /// 값이 실제로 관측된 날. 달력 날짜와 다르면 직전 관측값을 이어 온 날이다.
    var sourceDate: Date? = nil
    var id: Date { date }
    var isCarried: Bool { sourceDate.map { $0 != date } ?? false }
}

/// 시세(가격) 차트 공용: 원본 일별 이력에서 구간의 모든 달력 날짜를 직전 관측값으로 채운다.
enum LoungeDailyCarry {
    /// 안전 상한. 12개월 구간은 최대 366일이다.
    private static let maxDays = 367

    /// - 날짜는 UTC 자정 달력일로 정규화하며 같은 날 중복은 뒤의 값을 쓴다.
    /// - 구간 시작 이전 관측값이 있으면 첫날을 그 값으로 시작하고, 첫 관측 이전 날은 만들지 않는다.
    /// - 관측일에는 관측값, 빈 날(휴일·주말·오늘까지의 최근 빈 날)은 직전 값을 잇는다.
    static func series(_ observations: [(date: Date, value: Double)],
                       in domain: ClosedRange<Date>) -> [LoungeMarketGraphPoint] {
        let calendar = LoungeFXDates.calendar
        var byDay: [Date: Double] = [:]
        for observation in observations where observation.value.isFinite {
            byDay[calendar.startOfDay(for: observation.date)] = observation.value
        }
        guard !byDay.isEmpty else { return [] }
        let start = calendar.startOfDay(for: domain.lowerBound)
        let end = calendar.startOfDay(for: domain.upperBound)
        guard start <= end else { return [] }

        var carry: (value: Double, source: Date)?
        if let seed = byDay.keys.filter({ $0 < start }).max(), let value = byDay[seed] {
            carry = (value, seed)
        }
        var result: [LoungeMarketGraphPoint] = []
        var day = start
        while day <= end, result.count < maxDays {
            if let value = byDay[day] { carry = (value, day) }
            if let carry {
                result.append(LoungeMarketGraphPoint(date: day, value: carry.value, sourceDate: carry.source))
            }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return result
    }
}

/// Shared compact graph treatment for all Lounge market cards.
struct LoungeMarketGraph: View, Equatable {
    let points: [LoungeMarketGraphPoint]
    let label: String
    @Environment(\.loungeMarketGraphTint) private var color
    var formatDate: (Date) -> String = { LoungeFXDates.label($0) }
    var formatValue: (Double) -> String = {
        $0.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR")))
    }

    /// Optional shared date domain (keeps weekly layout); falls back to the data range.
    var dateDomain: ClosedRange<Date>? = nil
    /// When false the graph draws no hover overlay, so callers can supply their own.
    var showsHover = true
    /// Distinguishes formatDate/formatValue closure captures when inputs otherwise match.
    var formatID: String = ""
    /// When true the y-axis starts at 0 and tops out at the highest visible value (0...1 if none is positive).
    var zeroBased = false
    /// When true, monthly sales fit the plot to the visible first...last date instead of the
    /// shared date domain, removing trailing empty space while keeping the date filter intact.
    var fitMonthlySales = false

    @State private var hoveredDate: Date?
    @Environment(\.bkPalette) private var palette

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.points == rhs.points &&
        lhs.label == rhs.label &&
        lhs.dateDomain == rhs.dateDomain &&
        lhs.showsHover == rhs.showsHover &&
        lhs.zeroBased == rhs.zeroBased &&
        lhs.fitMonthlySales == rhs.fitMonthlySales &&
        lhs.formatID == rhs.formatID
    }

    /// Only points inside the shared domain are drawn, hovered and scaled.
    private var visiblePoints: [LoungeMarketGraphPoint] {
        guard let dateDomain else { return points }
        return points.filter { dateDomain.contains($0.date) }
    }

    private var hoveredPoint: LoungeMarketGraphPoint? {
        guard let hoveredDate else { return nil }
        return visiblePoints.min {
            abs($0.date.timeIntervalSince(hoveredDate)) < abs($1.date.timeIntervalSince(hoveredDate))
        }
    }

    var body: some View {
        let points = visiblePoints
        if let first = points.first, let last = points.last {
            let values = points.map(\.value)
            let low = values.min() ?? first.value
            let high = values.max() ?? first.value
            let inset = max(max((high - low) * 0.12, abs(high) * 0.001), 0.01)
            let hasSpan = fitMonthlySales ? first.date < last.date : points.count > 1
            let domain: ClosedRange<Date>? = fitMonthlySales ? (hasSpan ? first.date...last.date : nil) : dateDomain.flatMap { $0.lowerBound < $0.upperBound ? $0 : nil }
            let xStart = domain?.lowerBound ?? (hasSpan ? first.date : first.date.addingTimeInterval(-86_400))
            let xEnd = domain?.upperBound ?? (hasSpan ? last.date : last.date.addingTimeInterval(86_400))
            let yFloor = zeroBased ? 0 : low - inset
            // Keep about 4% headroom above a positive peak for monthly sales; other zero-based
            // graphs top out at the raw peak.
            let yCeil = zeroBased
                ? (high > 0 ? (fitMonthlySales ? high * 1.04 : high) : 1)
                : (high > low ? high : high + inset)
            let tickHalfSpan = max(xEnd.timeIntervalSince(xStart) * 0.025, 1_800)
            let active = hoveredPoint
            Chart {
                ForEach(points) { point in
                    if points.count > 1 {
                        AreaMark(x: .value("날짜", point.date),
                                 yStart: .value("기준", yFloor),
                                 yEnd: .value("값", point.value))
                            .foregroundStyle(LinearGradient(
                                colors: [color.opacity(0.40), color.opacity(0.035)],
                                startPoint: .top, endPoint: .bottom))
                            .alignsMarkStylesWithPlotArea()
                        LineMark(x: .value("날짜", point.date), y: .value("값", point.value))
                            .foregroundStyle(color)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                    }
                    if points.count == 1 {
                        RuleMark(
                            xStart: .value("시작", point.date.addingTimeInterval(-tickHalfSpan)),
                            xEnd: .value("끝", point.date.addingTimeInterval(tickHalfSpan)),
                            y: .value("값", point.value)
                        )
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    }
                }
                if let active {
                    RuleMark(x: .value("선택", active.date))
                        .foregroundStyle(color.opacity(0.45))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 2]))
                }
            }
            .chartXScale(domain: xStart...xEnd, range: .plotDimension(padding: 0))
            .chartYScale(domain: yFloor...yCeil, range: .plotDimension(padding: 0))
            // Round only the fill's lower corners; the line never enters the lower inset.
            .chartPlotStyle { plot in
                plot.clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 5, bottomTrailingRadius: 5))
            }
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .chartOverlay { proxy in
                if showsHover {
                GeometryReader { geo in
                    let plotRect = proxy.plotFrame.map { geo[$0] } ?? geo.frame(in: .local)
                    ZStack(alignment: badgeAlignment(for: active, in: xStart...xEnd)) {
                        Color.clear
                            .contentShape(Rectangle())
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let location):
                                    if points.count == 1 {
                                        hoveredDate = first.date
                                        return
                                    }
                                    let clampedX = min(max(location.x - plotRect.origin.x, 0), max(plotRect.width, 1))
                                    if let date: Date = proxy.value(atX: clampedX),
                                       let nearest = points.min(by: {
                                           abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
                                       }) {
                                        hoveredDate = nearest.date
                                    }
                                case .ended:
                                    hoveredDate = nil
                                }
                            }
                        if let active {
                            let carried = active.isCarried ? active.sourceDate.map { "\(formatDate($0)) 가격 유지" } : nil
                            ViewThatFits(in: .horizontal) {
                                Text("\(formatDate(active.date)) · \(formatValue(active.value))\(carried.map { " · \($0)" } ?? "")")
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(formatDate(active.date))
                                        .lineLimit(1)
                                    Text(formatValue(active.value))
                                        .lineLimit(1)
                                    if let carried {
                                        Text(carried).lineLimit(1)
                                    }
                                }
                                .minimumScaleFactor(0.85)
                            }
                            .font(.system(size: 9, weight: .medium))
                            .monospacedDigit()
                            .foregroundColor(palette.textColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(palette.cardColor.opacity(0.92)))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(palette.borderColor, lineWidth: 0.5))
                            .padding(2)
                            .allowsHitTesting(false)
                        }
                    }
                }
                }
            }
            .clipped()
            .onChange(of: points.map(\.date)) { _, _ in hoveredDate = nil }
            .accessibilityLabel(label)
        } else {
            Color.clear.accessibilityLabel(label)
        }
    }

    private func badgeAlignment(for active: LoungeMarketGraphPoint?, in range: ClosedRange<Date>) -> Alignment {
        guard let active else { return .topLeading }
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        guard span > 0 else { return .topLeading }
        let ratio = active.date.timeIntervalSince(range.lowerBound) / span
        return ratio > 0.5 ? .topLeading : .topTrailing
    }
}


struct LoungeMarketQuote {
    let value: Double
    let asOf: Date
    let source: String
    let delayedMinutes: Int
}

struct LoungeGoldPoint: Identifiable {
    let date: Date
    let krwPerDon: Double
    var id: Date { date }
}

struct LoungeMarketIndexPoint: Codable, Identifiable {
    let date: Date
    /// The provider's normalized performance series (YTD starts at 100), not a redistributed KRX close.
    let normalized: Double
    var id: Date { date }
}

@MainActor
final class LoungeMarketIndexStore: ObservableObject {
    static let shared = LoungeMarketIndexStore()
    @Published private(set) var kosdaq: [LoungeMarketIndexPoint] = []
    @Published private(set) var asOf: Date?
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    private var fetchedAt: Date?

    private struct Snapshot: Codable {
        let points: [String: [LoungeMarketIndexPoint]]
        let asOf: Date
        let fetchedAt: Date
    }

    private init() {
        if let data = HTDBrowserDefaults.standard.data(forKey: "lounge.market.index.v1"),
           let saved = try? JSONDecoder().decode(Snapshot.self, from: data) {
            kosdaq = saved.points["KOSDAQ"] ?? []
            asOf = saved.asOf
            fetchedAt = saved.fetchedAt
        }
    }

    func refresh() {
        guard !loading, Date().timeIntervalSince(fetchedAt ?? .distantPast) >= 30 * 60 else { return }
        loading = true
        Task {
            do {
                let result = try await LoungeMarketIndexClient.fetch()
                kosdaq = result.kosdaq
                asOf = result.asOf
                fetchedAt = Date()
                failed = false
                let snapshot = Snapshot(points: ["KOSDAQ": result.kosdaq],
                                        asOf: result.asOf, fetchedAt: Date())
                if let data = try? JSONEncoder().encode(snapshot) {
                    HTDBrowserDefaults.standard.set(data, forKey: "lounge.market.index.v1")
                }
            } catch {
                failed = true
            }
            loading = false
        }
    }
}

private enum LoungeMarketIndexClient {
    private struct Response: Decodable {
        struct Metadata: Decodable {
            let asOfTradingDay: String
            let license: String
            let note: String
        }
        struct Series: Decodable {
            struct Line: Decodable {
                let market: String
                let isBenchmark: Bool
                let values: [Double]
            }
            let dates: [String]
            let lines: [Line]
        }
        let meta: Metadata
        let series: Series
    }

    private static let endpoint = URL(string: "https://raw.githubusercontent.com/james-brand/korea-market-data/main/data/korea-sectors-latest.json")!
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpAdditionalHeaders = ["User-Agent": "market-client", "Accept": "application/json"]
        return URLSession(configuration: config)
    }()

    static func fetch() async throws -> (kosdaq: [LoungeMarketIndexPoint], asOf: Date) {
        let (data, response) = try await session.data(from: endpoint)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == endpoint.host, data.count <= 256 * 1024 else { throw URLError(.badServerResponse) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload = try decoder.decode(Response.self, from: data)
        guard payload.meta.license.contains("CC BY 4.0"),
              payload.meta.note.localizedCaseInsensitiveContains("Derived returns only"),
              http.url == endpoint,
              let asOf = LoungeFXDates.wire.date(from: payload.meta.asOfTradingDay),
              payload.series.dates.count >= 22, payload.series.dates.count == payload.series.lines.first(where: \.isBenchmark)?.values.count else {
            throw URLError(.cannotParseResponse)
        }
        let dates = payload.series.dates.compactMap { raw -> Date? in
            LoungeFXDates.wire.date(from: String(raw.prefix(10)))
        }
        guard dates.count == payload.series.dates.count,
              let kosdaqLine = payload.series.lines.first(where: { $0.isBenchmark && $0.market == "KOSDAQ" }),
              kosdaqLine.values.count == dates.count else {
            throw URLError(.cannotParseResponse)
        }
        func points(_ values: [Double]) throws -> [LoungeMarketIndexPoint] {
            guard values.allSatisfy({ $0.isFinite && $0 > 0 }), let first = values.first,
                  first >= 90 && first <= 110 else { throw URLError(.cannotParseResponse) }
            return zip(dates, values).map { LoungeMarketIndexPoint(date: $0.0, normalized: $0.1) }
        }
        return (try points(kosdaqLine.values), asOf)
    }
}

/// 국내 지수의 현재값. 거래 시각은 제공자가 알린 값을 그대로 쓴다.
struct LoungeIndexQuote: Sendable {
    let value: Double
    /// 전일 대비 등락률(%).
    let changePercent: Double
    let tradedAt: Date
}

/// 지수 시각은 한국 시각으로 읽고 보인다.
private enum LoungeIndexDates {
    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(identifier: "Asia/Seoul")
        formatter.dateFormat = format
        return formatter
    }

    static let wire = formatter("yyyyMMddHHmmss")
    static let dayWire = formatter("yyyyMMdd")
    static let queryParam = formatter("yyyyMMddHHmm")
    static let stamp = formatter("yyyy.M.d HH:mm")
    static let day = formatter("M/d")
    static let time = formatter("HH:mm")
}

/// 네이버 증권의 지수 현재값과 하루 분봉. 쿠키·자격 증명은 보내지 않는다.
private enum LoungeIndexClient {
    private struct Basic: Decodable {
        let closePrice: String
        let fluctuationsRatio: String
        let localTradedAt: String
    }

    private struct DayCandle: Decodable {
        let localDate: String
        let closePrice: Double
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 30
        config.httpAdditionalHeaders = ["User-Agent": "market-client", "Accept-Language": "ko",
                                        "Accept": "application/json"]
        return URLSession(configuration: config)
    }()

    private static func data(_ address: String) async throws -> Data {
        guard let endpoint = URL(string: address) else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: endpoint)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == endpoint, data.count <= 1024 * 1024 else { throw URLError(.badServerResponse) }
        return data
    }

    static func quote(code: String) async throws -> LoungeIndexQuote {
        let payload = try await data("https://m.stock.naver.com/api/index/\(code)/basic")
        let basic = try JSONDecoder().decode(Basic.self, from: payload)
        let formatter = ISO8601DateFormatter()
        var tradedAt = formatter.date(from: basic.localTradedAt)
        if tradedAt == nil {
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            tradedAt = formatter.date(from: basic.localTradedAt)
        }
        func number(_ text: String) -> Double? {
            Double(text.replacingOccurrences(of: ",", with: ""))
        }
        guard let tradedAt, let value = number(basic.closePrice), value.isFinite, value > 0,
              let change = number(basic.fluctuationsRatio), change.isFinite else {
            throw URLError(.cannotParseResponse)
        }
        return LoungeIndexQuote(value: value, changePercent: change, tradedAt: tradedAt)
    }

    /// 최근 약 1년간의 일봉 종가를 날짜순으로 돌려준다.
    static func daily(code: String, now: Date = Date()) async throws -> [LoungeMarketGraphPoint] {
        let start = LoungeIndexDates.queryParam.string(from: now.addingTimeInterval(-380 * 86_400))
        let end = LoungeIndexDates.queryParam.string(from: now.addingTimeInterval(86_400))
        let payload = try await data("https://api.stock.naver.com/chart/domestic/index/\(code)/day?startDateTime=\(start)&endDateTime=\(end)")
        let rows = try JSONDecoder().decode([DayCandle].self, from: payload)
        var byDate: [Date: Double] = [:]
        for row in rows where row.localDate.count == 8 && row.closePrice.isFinite && row.closePrice > 0 {
            if let date = LoungeIndexDates.dayWire.date(from: row.localDate) {
                byDate[LoungeChartRange.seoulDay(date)] = row.closePrice
            }
        }
        guard !byDate.isEmpty else { throw URLError(.cannotParseResponse) }
        return byDate.sorted { $0.key < $1.key }.map { LoungeMarketGraphPoint(date: $0.key, value: $0.value) }
    }
}

enum LoungeMarketBenchmarks {
    private struct Gold: Decodable {
        let currency: String
        let timestamp: Date
        let priceGram24K: String
        let delayedMinutes: Int?

        enum CodingKeys: String, CodingKey {
            case currency, timestamp
            case priceGram24K = "price_gram_24k"
            case delayedMinutes = "delayed_minutes"
        }
    }

    private struct GoldHistory: Decodable {
        struct Point: Decodable {
            let d: String
            let c: Double
        }
        struct DataState: Decodable { let status: String }
        let symbol: String
        let interval: String
        let currency: String
        let unit: String
        let points: [Point]
        let dataState: DataState
        enum CodingKeys: String, CodingKey {
            case symbol, interval, currency, unit, points
            case dataState = "data_state"
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()

    private static let host = "api.goldprice.dev"
    private static let gramsPerDon = 3.75
    private static let gramsPerTroyOunce = 31.1034768

    static func gold() async throws -> LoungeMarketQuote {
        let endpoint = URL(string: "https://\(host)/v1/carat?currency=KRW")!
        let (bytes, response) = try await session.bytes(from: endpoint)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == endpoint,
              http.expectedContentLength <= 16_384 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 16_384 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: value) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: value) else { throw URLError(.cannotParseResponse) }
            return date
        }
        let result = try decoder.decode(Gold.self, from: data)
        guard result.currency == "KRW", let perGram = Double(result.priceGram24K),
              perGram.isFinite, perGram > 0 else {
            throw URLError(.cannotParseResponse)
        }
        return LoungeMarketQuote(value: perGram * gramsPerDon, asOf: result.timestamp,
                                 source: "goldprice.dev", delayedMinutes: result.delayedMinutes ?? 15)
    }

    static func goldHistory(fx: [LoungeFXPoint], now: Date) async throws -> [LoungeGoldPoint] {
        let endpoint = URL(string: "https://xaus.com/api/v1/history?days=370")!
        let (bytes, response) = try await session.bytes(from: endpoint)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == endpoint, http.expectedContentLength <= 256 * 1024 else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 256 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        let result = try JSONDecoder().decode(GoldHistory.self, from: data)
        guard result.symbol == "XAUUSD", result.interval == "daily", result.currency == "USD",
              result.unit == "troy_oz", result.dataState.status != "unavailable", result.points.count >= 20 else {
            throw URLError(.cannotParseResponse)
        }
        let fxSorted = fx.sorted { $0.date < $1.date }
        let fxByDate = Dictionary(fx.map { (LoungeFXDates.calendar.startOfDay(for: $0.date), $0.usdKRW) },
                                  uniquingKeysWith: { _, latest in latest })
        let points = result.points.compactMap { point -> LoungeGoldPoint? in
            guard let date = LoungeFXDates.wire.date(from: point.d), point.c.isFinite, point.c > 0 else { return nil }
            let day = LoungeFXDates.calendar.startOfDay(for: date)
            let rate = fxByDate[day] ?? fxSorted.last(where: { $0.date <= day })?.usdKRW
            guard let rate, rate.isFinite, rate > 0 else { return nil }
            return LoungeGoldPoint(date: day, krwPerDon: point.c * rate * gramsPerDon / gramsPerTroyOunce)
        }.sorted { $0.date < $1.date }
        guard points.count >= 20, points.last?.date ?? .distantPast >= now.addingTimeInterval(-14 * 86_400) else {
            throw URLError(.cannotParseResponse)
        }
        return points
    }
}

struct LoungeMarketBenchmarkCard: View {
    enum Kind {
        case kospi, kosdaq, gold

        var detailURL: URL {
            switch self {
            case .kospi: URL(string: "https://m.stock.naver.com/domestic/index/KOSPI/total")!
            case .kosdaq: URL(string: "https://m.stock.naver.com/domestic/index/KOSDAQ/total")!
            case .gold: URL(string: "https://stock.naver.com/marketindex/metals/M04020000/price")!
            }
        }
    }
    let kind: Kind
    var period: LoungeFXPeriod = .month
    var onOpen: (() -> Void)? = nil
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var fx = LoungeFXStore.shared
    @State private var quote: LoungeMarketQuote?
    @State private var goldPoints: [LoungeGoldPoint] = []
    @State private var failed = false
    @State private var historyFetchedAt: Date?
    @State private var historyFailed = false
    @State private var indexQuote: LoungeIndexQuote?
    @State private var dailyPoints: [LoungeMarketGraphPoint] = []
    @State private var quoteFailed = false
    @State private var dailyFailed = false
    @State private var dailyFetchedAt: Date?
    @State private var indexLoading = false

    var body: some View {
        LoungeMarketCardLayout {
            HStack(spacing: 4) {
                Image(systemName: kind == .gold ? "scalemass" : "chart.line.uptrend.xyaxis").accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if kind == .gold {
                    Text("XAUS")
                        .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                        .accessibilityLabel("XAUS 금 시세 출처")
                } else if let onOpen {
                    Button(action: onOpen) {
                        Text("네이버 증권")
                            .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("네이버 증권에서 \(title) 보기")
                } else {
                    Link("네이버 증권", destination: kind.detailURL)
                        .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                        .accessibilityLabel("네이버 증권에서 \(title) 보기")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isHeader)
            if kind == .gold {
                if let quote {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(quote.value.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR"))))
                            .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                        Text("원/돈").font(.system(size: 11)).foregroundColor(palette.text2Color)
                    }
                    .lineLimit(1).minimumScaleFactor(0.65)
                    Text(LoungeIndexDates.stamp.string(from: quote.asOf))
                        .font(.caption2).foregroundColor(palette.mutedColor)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .multilineTextAlignment(.trailing)
                        .help("국제 금 현물 24K 환산 참고값입니다. 매장 판매가에는 세금과 매장별 수수료가 더해질 수 있습니다.")
                } else {
                    Text(failed ? "시세를 불러올 수 없습니다" : "시세 불러오는 중…").font(.caption)
                        .multilineTextAlignment(.trailing)
                }
                if failed {
                    Button("다시 시도") { Task { await refreshGold() } }.buttonStyle(.lounge).controlSize(.mini)
                }
                goldChart
            } else {
                indexContent
            }
        }
        .foregroundColor(palette.textColor)
        .padding(LoungeMarketCardMetrics.inset)
        .frame(maxWidth: .infinity, alignment: .topTrailing)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .loungeMarketCardAction(onOpen)
        .task {
            if kind != .gold {
                while !Task.isCancelled {
                    await refreshIndex()
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                }
                return
            }
            fx.refresh()
            await refreshGoldHistory()
            while !Task.isCancelled {
                await refreshGold()
                await refreshGoldHistory()
                try? await Task.sleep(nanoseconds: 900_000_000_000)
            }
        }
        .onChange(of: fx.points.count) { _, _ in Task { await refreshGoldHistory() } }
    }

    private var title: String {
        switch kind {
        case .kospi: "코스피"
        case .kosdaq: "코스닥"
        case .gold: "금 현물"
        }
    }

    private var indexCode: String { kind == .kospi ? "KOSPI" : "KOSDAQ" }

    @ViewBuilder private var indexContent: some View {
        if let current = indexQuote {
            let change = current.changePercent
            let percent = abs(change).formatted(.number.precision(.fractionLength(2)))
            let priceText = Text(current.value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR"))))
                .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.65)
            let changeText = Text("\(change > 0 ? "▲" : change < 0 ? "▼" : "―")\(percent)%")
                .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .foregroundColor(change > 0 ? palette.dangerColor
                    : change < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor)
                .lineLimit(1)
                .accessibilityLabel("전일 대비 \(percent)퍼센트 \(change > 0 ? "상승" : change < 0 ? "하락" : "변동 없음")")
            VStack(alignment: .trailing, spacing: 1) {
                priceText
                changeText
            }
            indexNote("\(LoungeIndexDates.stamp.string(from: current.tradedAt))\(quoteFailed ? " · 지연" : "")")
        } else {
            indexNote(quoteFailed ? "지수를 불러오지 못했습니다" : "지수를 불러오는 중…")
        }
        let domain = period.dateDomain()
        let visibleDaily = LoungeDailyCarry.series(dailyPoints.map { (date: $0.date, value: $0.value) }, in: domain)
        if quoteFailed || dailyFailed {
            Button("다시 시도") { dailyFetchedAt = nil; Task { await refreshIndex() } }
                .buttonStyle(.lounge).controlSize(.mini).disabled(indexLoading)
        }
        if !visibleDaily.isEmpty {
            LoungeMarketGraph(
                points: visibleDaily,
                label: "\(title) \(period.title) 일봉 그래프",
                formatDate: { LoungeFXDates.short($0) },
                formatValue: { "\($0.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR"))))p" },
                dateDomain: domain)
                .equatable()
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        } else {
            indexNote(dailyFailed ? "\(period.title) 일봉 그래프를 불러오지 못했습니다" : "\(period.title) 일봉 그래프를 불러오는 중…")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        }
    }

    private func indexNote(_ text: String) -> some View {
        Text(text).font(.system(size: 9)).foregroundColor(palette.mutedColor)
            .lineLimit(1).minimumScaleFactor(0.8)
            .multilineTextAlignment(.trailing)
    }

    /// 현재값과 일봉은 따로 받아, 한쪽이 실패해도 다른 쪽과 이전 값은 남긴다.
    @MainActor private func refreshIndex() async {
        guard kind != .gold, !indexLoading else { return }
        indexLoading = true
        defer { indexLoading = false }
        let code = indexCode
        let needsDaily = dailyPoints.isEmpty || Date().timeIntervalSince(dailyFetchedAt ?? .distantPast) > 6 * 3600
        async let latest = LoungeIndexClient.quote(code: code)
        if needsDaily {
            async let points = LoungeIndexClient.daily(code: code)
            do {
                let received = try await latest
                indexQuote = received
                quoteFailed = false
            } catch {
                if !Task.isCancelled { quoteFailed = true }
            }
            do {
                let received = try await points
                dailyPoints = received
                dailyFetchedAt = Date()
                dailyFailed = false
            } catch {
                if !Task.isCancelled { dailyFailed = true }
            }
        } else {
            do {
                let received = try await latest
                indexQuote = received
                quoteFailed = false
            } catch {
                if !Task.isCancelled { quoteFailed = true }
            }
        }
    }

    @MainActor private func refreshGold() async {
        do {
            let latest = try await LoungeMarketBenchmarks.gold()
            guard !Task.isCancelled else { return }
            if latest.asOf >= (quote?.asOf ?? .distantPast) { quote = latest }
            failed = false
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    @ViewBuilder private var goldChart: some View {
        let domain = period.dateDomain()
        let visible = LoungeDailyCarry.series(goldPoints.map { (date: $0.date, value: $0.krwPerDon) }, in: domain)
        if !visible.isEmpty {
            LoungeMarketGraph(
                points: visible,
                label: "금 1돈 원화 현물환산 \(period.title) 그래프",
                formatDate: { LoungeFXDates.label($0) },
                formatValue: { "\($0.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR"))))원" },
                dateDomain: domain)
                .equatable()
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        } else {
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                if historyFailed { Button("재시도") { historyFetchedAt = nil; Task { await refreshGoldHistory() } }.buttonStyle(.lounge).controlSize(.mini) }
                Text(historyFailed ? "금 그래프를 불러오지 못했습니다" : (goldPoints.isEmpty ? "\(period.title) 그래프를 불러오는 중…" : "\(period.title) 그래프 자료 부족"))
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                    .multilineTextAlignment(.trailing)
            }.frame(maxWidth: .infinity, alignment: .trailing).layoutValue(key: LoungeMarketChartSlot.self, value: true)
        }
    }

    @MainActor private func refreshGoldHistory() async {
        guard kind == .gold, Date().timeIntervalSince(historyFetchedAt ?? .distantPast) > 6 * 3600 else { return }
        do {
            let points = try await LoungeMarketBenchmarks.goldHistory(fx: fx.points, now: Date())
            guard !Task.isCancelled else { return }
            goldPoints = points
            historyFetchedAt = Date()
            historyFailed = false
        } catch {
            if !Task.isCancelled { historyFailed = true }
        }
    }
}

// MARK: - 가상자산 (업비트)

enum LoungeCryptoCoin: String, CaseIterable, Identifiable, Codable {
    case btc, eth

    var id: String { rawValue }
    var market: String {
        switch self {
        case .btc: "KRW-BTC"
        case .eth: "KRW-ETH"
        }
    }
    var title: String {
        switch self {
        case .btc: "비트코인"
        case .eth: "이더리움"
        }
    }
    var unit: String {
        switch self {
        case .btc: "BTC · KRW"
        case .eth: "ETH · KRW"
        }
    }
    var symbol: String {
        switch self {
        case .btc: "bitcoinsign.circle"
        case .eth: "e.circle"
        }
    }
    var upbitURL: URL {
        URL(string: "https://upbit.com/exchange?code=CRIX.UPBIT.\(market)")!
    }
}

struct LoungeCryptoQuote: Codable, Sendable {
    let price: Double
    let changeRate: Double
    let tradedAt: Date
}

struct LoungeCryptoPoint: Codable, Identifiable, Sendable {
    let date: Date
    let price: Double
    var id: Date { date }
}

private enum LoungeCryptoClient {
    private struct TickerRow: Decodable {
        let market: String
        let trade_price: Double
        let signed_change_rate: Double
        let trade_timestamp: Int64
    }

    private struct CandleRow: Decodable {
        let candle_date_time_utc: String
        let trade_price: Double
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 30
        config.httpAdditionalHeaders = ["User-Agent": "market-client", "Accept": "application/json"]
        return URLSession(configuration: config)
    }()

    private static func fetch(_ address: String) async throws -> Data {
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, data.count <= 512 * 1024 else { throw URLError(.badServerResponse) }
        return data
    }

    static func tickers() async throws -> [LoungeCryptoCoin: LoungeCryptoQuote] {
        let data = try await fetch("https://api.upbit.com/v1/ticker?markets=KRW-BTC,KRW-ETH")
        let rows = try JSONDecoder().decode([TickerRow].self, from: data)
        var result: [LoungeCryptoCoin: LoungeCryptoQuote] = [:]
        for row in rows {
            guard let coin = LoungeCryptoCoin.allCases.first(where: { $0.market == row.market }),
                  row.trade_price.isFinite, row.trade_price > 0, row.signed_change_rate.isFinite else { continue }
            result[coin] = LoungeCryptoQuote(
                price: row.trade_price,
                changeRate: row.signed_change_rate,
                tradedAt: Date(timeIntervalSince1970: Double(row.trade_timestamp) / 1000)
            )
        }
        guard !result.isEmpty else { throw URLError(.cannotParseResponse) }
        return result
    }

    /// 업비트 일봉은 1회 최대 200개이므로 2페이지를 받아 약 1년치를 합친다.
    static func candles(market: String) async throws -> [LoungeCryptoPoint] {
        let firstData = try await fetch("https://api.upbit.com/v1/candles/days?market=\(market)&count=200")
        let firstRows = try JSONDecoder().decode([CandleRow].self, from: firstData)
        var allRows = firstRows
        if let oldest = firstRows.last?.candle_date_time_utc, !oldest.isEmpty {
            let toParam = oldest.hasSuffix("Z") ? oldest : "\(oldest)Z"
            if let encoded = toParam.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               let secondData = try? await fetch("https://api.upbit.com/v1/candles/days?market=\(market)&count=200&to=\(encoded)"),
               let secondRows = try? JSONDecoder().decode([CandleRow].self, from: secondData) {
                allRows.append(contentsOf: secondRows)
            }
        }
        var byDate: [Date: Double] = [:]
        for row in allRows where row.trade_price.isFinite && row.trade_price > 0 {
            if let date = LoungeFXDates.wire.date(from: String(row.candle_date_time_utc.prefix(10))) {
                byDate[date] = row.trade_price
            }
        }
        guard !byDate.isEmpty else { throw URLError(.cannotParseResponse) }
        return byDate.sorted { $0.key < $1.key }.map { LoungeCryptoPoint(date: $0.key, price: $0.value) }
    }
}

@MainActor
final class LoungeCryptoStore: ObservableObject {
    static let shared = LoungeCryptoStore()

    private struct Snapshot: Codable {
        let quotes: [String: LoungeCryptoQuote]
        let candles: [String: [LoungeCryptoPoint]]
        let quoteFetchedAt: Date?
        let candleFetchedAt: Date?
    }

    private static let cacheKey = "lounge.market.crypto.v1"
    @Published private(set) var quotes: [LoungeCryptoCoin: LoungeCryptoQuote] = [:]
    @Published private(set) var candles: [LoungeCryptoCoin: [LoungeCryptoPoint]] = [:]
    @Published private(set) var quoteFailed = false
    @Published private(set) var candleFailed = false
    @Published private(set) var isLoading = false
    private var quoteFetchedAt: Date?
    private var candleFetchedAt: Date?
    private var attemptedAt: Date?

    private init() {
        if let data = HTDBrowserDefaults.standard.data(forKey: Self.cacheKey),
           let saved = try? JSONDecoder().decode(Snapshot.self, from: data) {
            for coin in LoungeCryptoCoin.allCases {
                if let q = saved.quotes[coin.rawValue] { quotes[coin] = q }
                if let c = saved.candles[coin.rawValue] { candles[coin] = c }
            }
            quoteFetchedAt = saved.quoteFetchedAt
            candleFetchedAt = saved.candleFetchedAt
        }
    }

    func refresh(force: Bool = false) {
        let now = Date()
        guard !isLoading else { return }
        if force, let attemptedAt, now.timeIntervalSince(attemptedAt) < 15 { return }
        let needsQuote = force || quotes.count < LoungeCryptoCoin.allCases.count
            || now.timeIntervalSince(quoteFetchedAt ?? .distantPast) >= 60
        let needsCandles = force || LoungeCryptoCoin.allCases.contains(where: { (candles[$0] ?? []).isEmpty })
            || now.timeIntervalSince(candleFetchedAt ?? .distantPast) >= 6 * 3600
        guard needsQuote || needsCandles else { return }

        attemptedAt = now
        isLoading = true
        Task {
            if needsQuote {
                do {
                    let received = try await LoungeCryptoClient.tickers()
                    for (coin, quote) in received { quotes[coin] = quote }
                    quoteFetchedAt = Date()
                    quoteFailed = false
                } catch {
                    quoteFailed = true
                }
            }
            if needsCandles {
                do {
                    async let btc = LoungeCryptoClient.candles(market: LoungeCryptoCoin.btc.market)
                    async let eth = LoungeCryptoClient.candles(market: LoungeCryptoCoin.eth.market)
                    candles[.btc] = try await btc
                    candles[.eth] = try await eth
                    candleFetchedAt = Date()
                    candleFailed = false
                } catch {
                    candleFailed = true
                }
            }
            save()
            isLoading = false
        }
    }

    private func save() {
        let snapshot = Snapshot(
            quotes: Dictionary(uniqueKeysWithValues: quotes.map { ($0.key.rawValue, $0.value) }),
            candles: Dictionary(uniqueKeysWithValues: candles.map { ($0.key.rawValue, $0.value) }),
            quoteFetchedAt: quoteFetchedAt,
            candleFetchedAt: candleFetchedAt
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            HTDBrowserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }
}

struct LoungeCryptoCard: View {
    let coin: LoungeCryptoCoin
    var period: LoungeFXPeriod = .month
    var onOpen: (() -> Void)? = nil
    @ObservedObject private var store = LoungeCryptoStore.shared
    @Environment(\.bkPalette) private var palette

    var body: some View {
        LoungeMarketCardLayout {
            HStack(spacing: 4) {
                Image(systemName: coin.symbol).accessibilityHidden(true)
                Text(coin.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                if let onOpen {
                    Button(action: onOpen) {
                        Text("업비트")
                            .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("업비트에서 \(coin.title) 보기")
                } else {
                    Link("업비트", destination: coin.upbitURL)
                        .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                        .accessibilityLabel("업비트에서 \(coin.title) 보기")
                }
            }
            .lineLimit(1)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isHeader)

            if let quote = store.quotes[coin] {
                let change = quote.changeRate * 100
                let percent = abs(change).formatted(.number.precision(.fractionLength(2)))
                let priceText = Text("\(quote.price.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR"))))원")
                    .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
                let changeText = Text("\(change > 0 ? "▲" : change < 0 ? "▼" : "―")\(percent)%")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundColor(change > 0 ? palette.dangerColor
                        : change < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor)
                    .lineLimit(1)
                VStack(alignment: .trailing, spacing: 1) {
                    priceText
                    changeText
                }
                Text("\(LoungeIndexDates.stamp.string(from: quote.tradedAt))\(store.quoteFailed ? " · 지연" : "")")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .multilineTextAlignment(.trailing)
            } else {
                Text(store.quoteFailed ? "시세를 불러오지 못했습니다" : "시세를 불러오는 중…")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .multilineTextAlignment(.trailing)
            }

            if store.quoteFailed || store.candleFailed {
                Button("다시 시도") { store.refresh(force: true) }
                    .buttonStyle(.lounge).controlSize(.mini).disabled(store.isLoading)
            }

            chart
        }
        .foregroundColor(palette.textColor)
        .padding(LoungeMarketCardMetrics.inset)
        .frame(maxWidth: .infinity, alignment: .topTrailing)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(coin.title)
        .loungeMarketCardAction(onOpen)
        .task {
            while !Task.isCancelled {
                store.refresh()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    @ViewBuilder private var chart: some View {
        let points = store.candles[coin] ?? []
        let domain = period.dateDomain()
        let visible = LoungeDailyCarry.series(points.map { (date: $0.date, value: $0.price) }, in: domain)
        if !visible.isEmpty {
            LoungeMarketGraph(
                points: visible,
                label: "\(coin.title) \(period.title) 원화 시세 그래프",
                formatDate: { LoungeFXDates.label($0) },
                formatValue: { "\($0.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR"))))원" },
                dateDomain: domain)
                .equatable()
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        } else {
            Text(store.candleFailed ? "\(period.title) 그래프를 불러오지 못했습니다" : "\(period.title) 그래프를 불러오는 중…")
                .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .layoutValue(key: LoungeMarketChartSlot.self, value: true)
        }
    }
}
