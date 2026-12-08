import SwiftUI

struct LoungeWTICard: View {
    let period: LoungeFXPeriod
    let onOpen: (() -> Void)?

    @State private var quote: WTIQuote?
    @State private var points: [LoungeMarketGraphPoint] = []
    @State private var error: String?
    @State private var isLoading = false
    @Environment(\.bkPalette) private var palette

    struct WTIQuote: Equatable {
        let price: Double
        let time: Date?
        let changePercent: Double?
    }

    private var visiblePoints: [LoungeMarketGraphPoint] {
        let domain = period.dateDomain()
        return LoungeDailyCarry.series(points.map { (date: $0.date, value: $0.value) }, in: domain)
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Text("WTI 원유 선물")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                Button {
                    onOpen?()
                } label: {
                    Text("Investing.com")
                        .font(.system(size: 9))
                        .foregroundColor(palette.mutedColor)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Investing.com에서 WTI 원유 선물 보기")
            }

            if let quote {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(quote.price.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR"))))
                        .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("USD/배럴")
                        .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let change = quote.changePercent {
                        let percent = abs(change).formatted(.number.precision(.fractionLength(2)))
                        Text("\(change > 0 ? "▲" : change < 0 ? "▼" : "―")\(percent)%")
                            .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .foregroundColor(change > 0 ? palette.dangerColor
                                : change < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor)
                            .lineLimit(1)
                    }
                }
                Text("\(quote.time.map { "\(Self.stamp.string(from: $0)) 기준 · " } ?? "")Yahoo Finance(CL=F)\(error != nil ? " · 지연" : "")")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
                    .lineLimit(1).minimumScaleFactor(0.8)
            } else if error == nil {
                Text("시세를 불러오는 중…")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
            }

            if let error {
                Text(error)
                    .font(.system(size: 9)).foregroundColor(palette.dangerColor)
                    .lineLimit(1).minimumScaleFactor(0.8)
                Button("다시 시도") {
                    Task { await load() }
                }
                .controlSize(.mini).disabled(isLoading)
            }

            Spacer(minLength: 0)
            if !visiblePoints.isEmpty {
                LoungeMarketGraph(
                    points: visiblePoints,
                    label: "WTI 원유 선물 \(period.title) 그래프",
                    dateDomain: period.dateDomain())
                    .frame(height: LoungeMarketCardMetrics.chartHeight)
            }
        }
        .foregroundColor(palette.textColor)
        .padding(LoungeMarketCardMetrics.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("WTI 원유 선물")
        .loungeMarketCardAction(onOpen)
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

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let result = try await Self.fetch()
            if Task.isCancelled { return }
            quote = result.quote
            points = result.points
            error = nil
        } catch is CancellationError {
            return
        } catch let urlError as URLError where urlError.code == .cancelled {
            return
        } catch {
            self.error = "WTI 시세를 불러오지 못했습니다"
        }
    }

    private static func fetch() async throws -> (quote: WTIQuote, points: [LoungeMarketGraphPoint]) {
        guard let url = URL(string: "https://query1.finance.yahoo.com/v8/finance/chart/CL%3DF?interval=1d&range=1y") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let decoded = try JSONDecoder().decode(YahooResponse.self, from: data)
        guard let item = decoded.chart.result?.first,
              item.meta.symbol == "CL=F",
              item.meta.currency == "USD",
              let price = item.meta.regularMarketPrice, price.isFinite else {
            throw URLError(.cannotParseResponse)
        }
        let time = item.meta.regularMarketTime.map { Date(timeIntervalSince1970: $0) }
        let change = item.meta.regularMarketChangePercent.flatMap { $0.isFinite ? $0 : nil }

        let closes = item.indicators?.quote?.first?.close ?? []
        // 거래소 세션일(현지 달력 날짜)을 UTC 자정으로 옮긴다. 장중인 오늘 봉도 오늘로 둔다.
        let zone = item.meta.exchangeTimezoneName.flatMap { TimeZone(identifier: $0) }
            ?? item.meta.gmtoffset.flatMap { TimeZone(secondsFromGMT: $0) }
            ?? TimeZone(identifier: "America/New_York")!
        var byDay: [Date: Double] = [:]
        for (stamp, close) in zip(item.timestamp ?? [], closes) {
            guard let close, close.isFinite else { continue }
            byDay[LoungeChartRange.civilDay(Date(timeIntervalSince1970: stamp), in: zone)] = close
        }
        let history = byDay.sorted { $0.key < $1.key }.map { LoungeMarketGraphPoint(date: $0.key, value: $0.value) }
        return (WTIQuote(price: price, time: time, changePercent: change), history)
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
