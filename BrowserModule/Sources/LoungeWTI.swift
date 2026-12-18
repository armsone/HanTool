import SwiftUI

extension Notification.Name {
    static let loungeCommodityRefresh = Notification.Name("loungeCommodityRefresh")
}

struct LoungeWTICard: View {
    let period: LoungeFXPeriod
    let onOpen: (() -> Void)?

    @State private var quote: WTIQuote?
    private static let cacheKey = "lounge.market.wti.v1"
    @State private var error: String?
    @State private var isLoading = false
    @Environment(\.bkPalette) private var palette

    struct WTIQuote: Codable {
        let price: Double
        let time: Date
        let changePercent: Double?
        let fetchedAt: Date
        let history: [Date: Double]

        func isValid(at now: Date) -> Bool {
            time.timeIntervalSince1970 > 0 && time <= now && fetchedAt <= now &&
            history.count <= 400 && history.keys.allSatisfy { $0 <= now && $0.timeIntervalSince1970 > 0 }
        }
    }

    private var visiblePoints: [LoungeMarketGraphPoint] {
        let domain = period.dateDomain()
        let points = (quote?.history ?? [:]).sorted { $0.key < $1.key }
        return LoungeDailyCarry.series(points.map { (date: $0.key, value: $0.value) }, in: domain)
    }

    var body: some View {
        LoungeMarketCardLayout {
            HStack(spacing: 4) {
                Text("WTI 원유 선물")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                Button {
                    onOpen?()
                } label: {
                    Text("상세 ↗")
                        .font(.system(size: 9))
                        .foregroundColor(palette.mutedColor)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Investing.com에서 WTI 원유 선물 보기")
                .help("Investing.com에서 상세 보기")
            }

            if let quote {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(quote.price.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR"))))
                        .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("USD/배럴")
                        .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                        .lineLimit(1)
                }
                if let raw = quote.changePercent {
                    let percent = abs(raw).formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR")))
                    let change = percent == "0.00" ? 0 : raw
                    Text("\(change > 0 ? "▲" : change < 0 ? "▼" : "―")\(percent)%")
                        .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundColor(change > 0 ? palette.dangerColor
                            : change < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor)
                        .lineLimit(1)
                }
                let delayed = error != nil || Date().timeIntervalSince(quote.time) > 86400
                Text("Yahoo · \(Self.stamp.string(from: quote.time))\(delayed ? " · 지연" : "")")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .help("Yahoo Finance(CL=F)")
            } else if error == nil {
                Text("시세를 불러오는 중…")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
            }

            if let error, quote == nil {
                Text(error)
                    .font(.system(size: 9)).foregroundColor(palette.dangerColor)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Button("다시 시도") {
                    Task { await load(force: true) }
                }
                .buttonStyle(.lounge).controlSize(.mini).disabled(isLoading)
            }

            if !visiblePoints.isEmpty {
                LoungeMarketGraph(
                    points: visiblePoints,
                    label: "WTI 원유 선물 \(period.title) 그래프",
                    dateDomain: period.dateDomain())
                    .equatable()
                    .layoutValue(key: LoungeMarketChartSlot.self, value: true)
            }
        }
        .foregroundColor(palette.textColor)
        .padding(LoungeMarketCardMetrics.inset)
        .frame(maxWidth: .infinity, alignment: .topTrailing)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("WTI 원유 선물")
        .loungeMarketCardAction(onOpen)
        .onReceive(NotificationCenter.default.publisher(for: .loungeCommodityRefresh)) { _ in
            Task { await load(force: true) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await load() }
        }
        .task {
            while !Task.isCancelled {
                await load()
                if Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
            }
        }
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "MM/dd HH:mm"
        return f
    }()

    @MainActor private func load(force: Bool = false) async {
        guard !isLoading else { return }
        let now = Date()
        if quote == nil, let data = HTDBrowserDefaults.standard.data(forKey: Self.cacheKey),
           let cached = try? JSONDecoder().decode(WTIQuote.self, from: data), cached.isValid(at: now) {
            quote = cached
        }
        if let quote, quote.isValid(at: now), !force, error == nil,
           now.timeIntervalSince(quote.fetchedAt) < 15 * 60 { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await Self.fetch()
            if Task.isCancelled { return }
            if let quote, quote.isValid(at: Date()), result.time < quote.time {
                throw URLError(.cannotParseResponse)
            }
            quote = result
            if let data = try? JSONEncoder().encode(result) {
                HTDBrowserDefaults.standard.set(data, forKey: Self.cacheKey)
            }
            error = nil
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            self.error = "WTI 시세를 불러오지 못했습니다"
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    private static func fetch() async throws -> WTIQuote {
        guard let url = URL(string: "https://query1.finance.yahoo.com/v8/finance/chart/CL%3DF?interval=1d&range=1y") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirect())
        defer { bytes.task.cancel() }
        let limit = 256 * 1024
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, http.expectedContentLength <= Int64(limit) else {
            throw URLError(.badServerResponse)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return try decode(data, now: Date())
    }

    private static func decode(_ data: Data, now: Date) throws -> WTIQuote {
        let decoded = try JSONDecoder().decode(YahooResponse.self, from: data)
        guard let item = decoded.chart.result?.first,
              item.meta.symbol == "CL=F",
              item.meta.currency == "USD",
              let price = item.meta.regularMarketPrice, price.isFinite else {
            throw URLError(.cannotParseResponse)
        }
        guard let timestamp = item.meta.regularMarketTime, timestamp > 0,
              timestamp <= now.timeIntervalSince1970 else { throw URLError(.cannotParseResponse) }
        let time = Date(timeIntervalSince1970: timestamp)
        let change = item.meta.regularMarketChangePercent.flatMap { $0.isFinite ? $0 : nil }

        let closes = item.indicators?.quote?.first?.close ?? []
        // 거래소 세션일(현지 달력 날짜)을 UTC 자정으로 옮긴다. 장중인 오늘 봉도 오늘로 둔다.
        let zone = item.meta.exchangeTimezoneName.flatMap { TimeZone(identifier: $0) }
            ?? item.meta.gmtoffset.flatMap { TimeZone(secondsFromGMT: $0) }
            ?? TimeZone(identifier: "America/New_York")!
        var byDay: [Date: Double] = [:]
        for (stamp, close) in zip(item.timestamp ?? [], closes) {
            guard let close, close.isFinite, stamp > 0, stamp <= now.timeIntervalSince1970 else { continue }
            byDay[LoungeChartRange.civilDay(Date(timeIntervalSince1970: stamp), in: zone)] = close
        }
        let result = WTIQuote(price: price, time: time, changePercent: change, fetchedAt: now, history: byDay)
        guard result.isValid(at: now) else { throw URLError(.cannotParseResponse) }
        return result
    }

    // MARK: - Codable
    private struct YahooResponse: Decodable {
        let chart: Chart

        struct Chart: Decodable {
            let result: [Item]?
        }

        struct Item: Decodable {
            let meta: Meta
            let timestamp: [TimeInterval]?
            let indicators: Indicators?
        }

        struct Meta: Decodable {
            let symbol: String?
            let currency: String?
            let regularMarketPrice: Double?
            let regularMarketTime: TimeInterval?
            let regularMarketChangePercent: Double?
            let exchangeTimezoneName: String?
            let gmtoffset: Int?
        }

        struct Indicators: Decodable {
            let quote: [Quote]?
        }

        struct Quote: Decodable {
            let close: [Double?]?
        }
    }
}
