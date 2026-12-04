import AppKit
import SwiftUI
import Charts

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
    @Published private(set) var kospi: [LoungeMarketIndexPoint] = []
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
            kospi = saved.points["KOSPI"] ?? []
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
                kospi = result.kospi
                kosdaq = result.kosdaq
                asOf = result.asOf
                fetchedAt = Date()
                failed = false
                let snapshot = Snapshot(points: ["KOSPI": result.kospi, "KOSDAQ": result.kosdaq],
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

    static func fetch() async throws -> (kospi: [LoungeMarketIndexPoint], kosdaq: [LoungeMarketIndexPoint], asOf: Date) {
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
              let kospiLine = payload.series.lines.first(where: { $0.isBenchmark && $0.market == "KOSPI" }),
              let kosdaqLine = payload.series.lines.first(where: { $0.isBenchmark && $0.market == "KOSDAQ" }),
              kospiLine.values.count == dates.count, kosdaqLine.values.count == dates.count else {
            throw URLError(.cannotParseResponse)
        }
        func points(_ values: [Double]) throws -> [LoungeMarketIndexPoint] {
            guard values.allSatisfy({ $0.isFinite && $0 > 0 }), let first = values.first,
                  first >= 90 && first <= 110 else { throw URLError(.cannotParseResponse) }
            return zip(dates, values).map { LoungeMarketIndexPoint(date: $0.0, normalized: $0.1) }
        }
        return (try points(kospiLine.values), try points(kosdaqLine.values), asOf)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: kind == .gold ? "scalemass" : "chart.line.uptrend.xyaxis").accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                Text(kind == .gold ? "24K · 원/돈" : "등락률").font(.caption2).foregroundColor(palette.mutedColor)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if kind == .gold {
                if let quote {
                    Text(quote.value.formatted(.currency(code: "KRW").precision(.fractionLength(0))))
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
                goldChart
                HStack(spacing: 3) {
                    Text("국제 현물 1돈 환산 · 세금·매장 수수료 제외")
                    Spacer(minLength: 0)
                    Link("XAUS", destination: URL(string: "https://xaus.com/api/")!)
                }
                .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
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
                indices.refresh()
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

    private var indexPoints: [LoungeMarketIndexPoint] {
        kind == .kosdaq ? indices.kosdaq : indices.kospi
    }

    @ViewBuilder private var indexContent: some View {
        let visible = indexPoints.filter { $0.date >= period.start(endingAt: indexPoints.last?.date ?? Date()) }
        if let first = visible.first, let last = visible.last, visible.count >= 2, first.normalized > 0 {
            let change = (last.normalized / first.normalized - 1) * 100
            Text("\(change >= 0 ? "+" : "")\(change.formatted(.number.precision(.fractionLength(2))))%")
                .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                .foregroundColor(change >= 0 ? palette.dangerColor : Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e))
            indexChart(visible, first: first)
            Text("\(period.title) · 기간 시작=100 · \(indices.asOf.map(LoungeFXDates.label) ?? LoungeFXDates.label(last.date))")
                .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
            HStack(spacing: 3) {
                Text("파생 등락률 · CC BY 4.0")
                Spacer(minLength: 0)
                Link("K-Export Stars", destination: URL(string: "https://kexportstars.com/tools/")!)
            }
            .font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
        } else {
            HStack(spacing: 5) {
                Text(indices.failed ? "자료를 불러오지 못했습니다" : "등락률 자료를 불러오는 중…")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                if indices.failed { Button("다시 시도") { indices.refresh() }.controlSize(.mini) }
            }.frame(height: 54)
        }
    }

    private func indexChart(_ points: [LoungeMarketIndexPoint], first: LoungeMarketIndexPoint) -> some View {
        let normalized = points.map { $0.normalized / first.normalized * 100 }
        let low = normalized.min() ?? 100
        let high = normalized.max() ?? 100
        let padding = max((high - low) * 0.12, 0.15)
        return Chart(points) { point in
            let value = point.normalized / first.normalized * 100
            AreaMark(x: .value("거래일", point.date), y: .value("기간 시작=100", value))
                .foregroundStyle(palette.accentColor.opacity(0.12))
            LineMark(x: .value("거래일", point.date), y: .value("기간 시작=100", value))
                .foregroundStyle(palette.accentColor).lineStyle(StrokeStyle(lineWidth: 1.5))
        }
        .chartYScale(domain: (low - padding)...(high + padding))
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .frame(height: 40).clipped()
        .accessibilityLabel("\(title) \(period.title) 등락률 그래프")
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
        let values = visible.map(\.krwPerDon)
        if visible.count > 1, let low = values.min(), let high = values.max() {
            let range = max((high - low) * 0.1, high * 0.001)
            Chart(visible) { point in
                AreaMark(x: .value("관측일", point.date), y: .value("원/돈", point.krwPerDon))
                    .foregroundStyle(palette.accentColor.opacity(0.12))
                LineMark(x: .value("관측일", point.date), y: .value("원/돈", point.krwPerDon))
                    .foregroundStyle(palette.accentColor).lineStyle(StrokeStyle(lineWidth: 1.5))
            }
            .chartYScale(domain: (low - range)...(high + range))
            .chartXAxis(.hidden).chartYAxis(.hidden)
            .frame(height: 40).clipped()
            .accessibilityLabel("금 1돈 원화 현물환산 \(period.title) 그래프")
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
