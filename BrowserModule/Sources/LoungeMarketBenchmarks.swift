import AppKit
import SwiftUI
import Charts

struct LoungeMarketGraphPoint: Identifiable {
    let date: Date
    let value: Double
    var segment = 0
    var id: Date { date }
}

/// Shared compact graph treatment for all Lounge market cards.
struct LoungeMarketGraph: View {
    let points: [LoungeMarketGraphPoint]
    let label: String
    let color: Color

    var body: some View {
        if let first = points.first, let last = points.last {
            let values = points.map(\.value)
            let low = values.min() ?? first.value
            let high = values.max() ?? first.value
            let inset = max(max((high - low) * 0.12, abs(high) * 0.001), 0.01)
            let xStart = points.count > 1 ? first.date : first.date.addingTimeInterval(-86_400)
            let xEnd = points.count > 1 ? last.date : last.date.addingTimeInterval(86_400)
            Chart(points) { point in
                if points.count > 1 {
                    AreaMark(x: .value("날짜", point.date), y: .value("값", point.value),
                             series: .value("구간", point.segment))
                        .foregroundStyle(color.opacity(0.12))
                    LineMark(x: .value("날짜", point.date), y: .value("값", point.value),
                             series: .value("구간", point.segment))
                        .foregroundStyle(color)
                        .lineStyle(StrokeStyle(lineWidth: 1.5))
                } else {
                    PointMark(x: .value("날짜", point.date), y: .value("값", point.value))
                        .foregroundStyle(color)
                        .symbolSize(18)
                }
            }
            .chartXScale(domain: xStart...xEnd)
            .chartYScale(domain: (low - inset)...(high + inset))
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .frame(height: 40).clipped()
            .accessibilityLabel(label)
        } else {
            Color.clear.frame(height: 40).accessibilityLabel(label)
        }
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

    private struct Minute: Decodable {
        let localDateTime: String
        let currentPrice: Double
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

    /// 응답에서 가장 최근 거래일의 분 단위 값만 시각순으로 돌려준다.
    static func intraday(code: String) async throws -> [LoungeMarketGraphPoint] {
        let payload = try await data("https://api.stock.naver.com/chart/domestic/index/\(code)/minute?periodType=day")
        let rows = try JSONDecoder().decode([Minute].self, from: payload)
        let valid = rows.filter {
            $0.localDateTime.count == 14 && $0.currentPrice.isFinite && $0.currentPrice > 0
        }
        guard let day = valid.map({ $0.localDateTime.prefix(8) }).max() else {
            throw URLError(.cannotParseResponse)
        }
        var byDate: [Date: Double] = [:]
        for row in valid where row.localDateTime.prefix(8) == day {
            if let date = LoungeIndexDates.wire.date(from: row.localDateTime) { byDate[date] = row.currentPrice }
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
    enum Kind { case kospi, kosdaq, gold }
    let kind: Kind
    var period: LoungeFXPeriod = .month
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var fx = LoungeFXStore.shared
    @ObservedObject private var indices = LoungeMarketIndexStore.shared
    @State private var quote: LoungeMarketQuote?
    @State private var goldPoints: [LoungeGoldPoint] = []
    @State private var failed = false
    @State private var historyFetchedAt: Date?
    @State private var historyFailed = false
    @State private var indexQuote: LoungeIndexQuote?
    @State private var intraday: [LoungeMarketGraphPoint] = []
    @State private var quoteFailed = false
    @State private var intradayFailed = false
    @State private var indexLoading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: kind == .gold ? "scalemass" : "chart.line.uptrend.xyaxis").accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                Text(kind == .gold ? "24K · 원/돈" : "지수").font(.caption2).foregroundColor(palette.mutedColor)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if kind == .gold {
                if let quote {
                    Text("\(quote.value.formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR"))))원")
                        .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                    Text("\(quote.asOf.formatted(date: .numeric, time: .shortened)) · 24K 현물 · \(quote.delayedMinutes)분 지연")
                        .font(.caption2).foregroundColor(palette.mutedColor)
                        .help("국제 금 현물 환산 참고값입니다. 매장 판매가에는 세금과 매장별 수수료가 더해질 수 있습니다.")
                } else {
                    Text(failed ? "시세를 불러올 수 없습니다" : "시세 불러오는 중…").font(.caption)
                }
                if failed {
                    Button("다시 시도") { Task { await refreshGold() } }.controlSize(.small)
                }
                HStack(spacing: 3) {
                    Spacer(minLength: 0)
                    Link("XAUS", destination: URL(string: "https://xaus.com/api/")!)
                }
                .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                Spacer(minLength: 0)
                goldChart
            } else {
                indexContent
            }
        }
        .foregroundColor(palette.textColor)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .task {
            if kind != .gold {
                while !Task.isCancelled {
                    if kind == .kosdaq { indices.refresh() }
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
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(current.value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR"))))
                    .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                Text("\(change > 0 ? "▲" : change < 0 ? "▼" : "―")\(percent)%")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundColor(change > 0 ? palette.dangerColor
                        : change < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor)
                    .accessibilityLabel("전일 대비 \(percent)퍼센트 \(change > 0 ? "상승" : change < 0 ? "하락" : "변동 없음")")
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            indexNote("\(LoungeIndexDates.stamp.string(from: current.tradedAt)) 기준\(quoteFailed ? " · 갱신 지연" : "")")
        } else {
            indexNote(quoteFailed ? "지수를 불러오지 못했습니다" : "지수를 불러오는 중…")
        }
        if kind == .kosdaq { periodReturn }
        if let first = intraday.first, let last = intraday.last {
            indexNote("\(LoungeIndexDates.day.string(from: first.date)) 분봉 \(LoungeIndexDates.time.string(from: first.date))–\(LoungeIndexDates.time.string(from: last.date))\(intradayFailed ? " · 갱신 지연" : "")")
        }
        HStack(spacing: 4) {
            if quoteFailed || intradayFailed {
                Button("다시 시도") { Task { await refreshIndex() } }
                    .controlSize(.mini).disabled(indexLoading)
            }
            Spacer(minLength: 0)
            Link("네이버 증권", destination: URL(string: "https://m.stock.naver.com/domestic/index/\(indexCode)/total")!)
        }
        .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
        Spacer(minLength: 0)
        if let first = intraday.first {
            LoungeMarketGraph(
                points: intraday,
                label: "\(title) \(LoungeIndexDates.day.string(from: first.date)) 하루 중 지수 그래프",
                color: palette.accentColor)
        } else {
            indexNote(intradayFailed ? "분봉 그래프를 불러오지 못했습니다" : "분봉 그래프를 불러오는 중…")
                .frame(height: 40)
        }
    }

    /// 선택한 기간의 코스닥 등락률. 현재값과 출처·기준일이 달라 따로 적는다.
    @ViewBuilder private var periodReturn: some View {
        let end = indices.kosdaq.last?.date ?? Date()
        let visible = indices.kosdaq.filter { $0.date >= period.start(endingAt: end) }
        if let first = visible.first, let last = visible.last, visible.count >= 2, first.normalized > 0 {
            let change = (last.normalized / first.normalized - 1) * 100
            indexNote("\(period.title) \(change >= 0 ? "+" : "")\(change.formatted(.number.precision(.fractionLength(2))))% · \(LoungeFXDates.short(indices.asOf ?? last.date))까지")
            Link("K-Export Stars · CC BY 4.0", destination: URL(string: "https://kexportstars.com/tools/")!)
                .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
        } else {
            indexNote(indices.failed ? "\(period.title) 등락률을 불러오지 못했습니다" : "\(period.title) 등락률 불러오는 중…")
        }
    }

    private func indexNote(_ text: String) -> some View {
        Text(text).font(.system(size: 9)).foregroundColor(palette.mutedColor)
            .lineLimit(1).minimumScaleFactor(0.8)
    }

    /// 현재값과 분봉은 따로 받아, 한쪽이 실패해도 다른 쪽과 이전 값은 남긴다.
    @MainActor private func refreshIndex() async {
        guard kind != .gold, !indexLoading else { return }
        indexLoading = true
        defer { indexLoading = false }
        let code = indexCode
        async let latest = LoungeIndexClient.quote(code: code)
        async let points = LoungeIndexClient.intraday(code: code)
        do {
            let received = try await latest
            indexQuote = received
            quoteFailed = false
        } catch {
            if !Task.isCancelled { quoteFailed = true }
        }
        do {
            let received = try await points
            intraday = received
            intradayFailed = false
        } catch {
            if !Task.isCancelled { intradayFailed = true }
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
        let end = goldPoints.last?.date ?? Date()
        let visible = goldPoints.filter { $0.date >= period.start(endingAt: end) }
        if visible.count > 1 {
            LoungeMarketGraph(
                points: visible.map { LoungeMarketGraphPoint(date: $0.date, value: $0.krwPerDon) },
                label: "금 1돈 원화 현물환산 \(period.title) 그래프", color: palette.accentColor)
        } else {
            HStack(spacing: 4) {
                Text(historyFailed ? "금 그래프를 불러오지 못했습니다" : (goldPoints.isEmpty ? "\(period.title) 그래프를 불러오는 중…" : "\(period.title) 그래프 자료 부족"))
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                if historyFailed { Button("재시도") { historyFetchedAt = nil; Task { await refreshGoldHistory() } }.controlSize(.mini) }
            }.frame(height: 40)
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
