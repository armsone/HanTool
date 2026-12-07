import AppKit
import SwiftUI
import WebKit

struct LoungePPPoint: Codable, Equatable, Identifiable {
    /// 원문 기준일(UTC 자정).
    let date: Date
    /// 위안/톤.
    let price: Double
    var id: Date { date }
}

@MainActor
final class LoungePolypropyleneStore: ObservableObject {
    static let shared = LoungePolypropyleneStore()
    static let sourceURL = URL(string: "https://www.sunsirs.com/kr/prodetail-718.html")!
    private static let cacheKey = "lounge.market.pp.v1"
    private static let monthlyCacheKey = "lounge.market.pp.monthly.v1"
    private static let refreshInterval: TimeInterval = 30 * 60
    private static let maxCachedDays = 400
    private static let maxMonthlyHistory = 12
    private static let dailyRetryInterval: TimeInterval = 24 * 60 * 60

    @Published private(set) var points: [LoungePPPoint] = []
    @Published private(set) var monthlyPoints: [LoungePPPoint] = []
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    private var fetchedAt: Date?
    private var activeTask: Task<Void, Never>?
    private var monthlyTask: Task<Void, Never>?
    private var dailyHistoryTask: Task<Void, Never>?
    private var attemptedDailyKeys: [String: Date] = [:]
    private var monthlyByKey: [String: [LoungePPPoint]] = [:]

    private struct Snapshot: Codable {
        let points: [LoungePPPoint]
        let fetchedAt: Date
    }

    private struct MonthlySnapshot: Codable {
        let months: [String: [LoungePPPoint]]
    }

    private init() {
        if let data = HTDBrowserDefaults.standard.data(forKey: Self.cacheKey),
           let saved = try? JSONDecoder().decode(Snapshot.self, from: data) {
            points = saved.points.sorted { $0.date < $1.date }
            fetchedAt = saved.fetchedAt
        }
        if let data = HTDBrowserDefaults.standard.data(forKey: Self.monthlyCacheKey),
           let saved = try? JSONDecoder().decode(MonthlySnapshot.self, from: data) {
            monthlyByKey = saved.months
            monthlyPoints = Self.flattenMonthly(saved.months)
        }
    }

    func refresh(force: Bool = false) {
        guard !loading else { return }
        let minInterval = force ? 60 : Self.refreshInterval
        guard Date().timeIntervalSince(fetchedAt ?? .distantPast) >= minInterval else {
            refreshMonthlyIfNeeded()
            refreshRecentDailyIfNeeded()
            return
        }
        loading = true
        activeTask?.cancel()
        activeTask = Task {
            defer {
                loading = false
                activeTask = nil
            }
            do {
                let fetched = try await LoungePolypropyleneScraper.fetch(url: Self.sourceURL)
                guard !Task.isCancelled else { return }
                let merged = Self.merge(existing: points, incoming: fetched)
                points = merged
                let now = Date()
                fetchedAt = now
                failed = false
                if let data = try? JSONEncoder().encode(Snapshot(points: merged, fetchedAt: now)) {
                    HTDBrowserDefaults.standard.set(data, forKey: Self.cacheKey)
                }
                refreshMonthlyIfNeeded()
                refreshRecentDailyIfNeeded()
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                refreshMonthlyIfNeeded()
                refreshRecentDailyIfNeeded()
            }
        }
    }

    func refreshMonthlyIfNeeded() {
        guard monthlyTask == nil else { return }
        let targets = Self.recentCompletedMonths(count: Self.maxMonthlyHistory)
        let missing = targets.filter { monthlyByKey[$0.key] == nil }
        guard !missing.isEmpty else { return }

        monthlyTask = Task {
            defer { monthlyTask = nil }
            for target in missing {
                guard !Task.isCancelled else { break }
                if let fetched = try? await LoungePolypropyleneScraper.fetchMonthly(year: target.year, month: target.month),
                   !fetched.isEmpty {
                    guard !Task.isCancelled else { break }
                    monthlyByKey[target.key] = fetched
                    monthlyPoints = Self.flattenMonthly(monthlyByKey)
                    if let data = try? JSONEncoder().encode(MonthlySnapshot(months: monthlyByKey)) {
                        HTDBrowserDefaults.standard.set(data, forKey: Self.monthlyCacheKey)
                    }
                }
            }
        }
    }

    func refreshRecentDailyIfNeeded() {
        guard dailyHistoryTask == nil else { return }
        let cal = LoungeFXDates.calendar
        let today = cal.startOfDay(for: Date())
        let existingDays = Set(points.map { cal.startOfDay(for: $0.date) })
        let now = Date()
        let targets: [(key: String, year: Int, month: Int, day: Int)] = (0...30).compactMap { offset in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today),
                  !existingDays.contains(date) else { return nil }
            let comps = cal.dateComponents([.year, .month, .day], from: date)
            guard let year = comps.year, let month = comps.month, let day = comps.day else { return nil }
            let key = String(format: "%04d-%02d-%02d", year, month, day)
            if let lastAttempt = attemptedDailyKeys[key],
               now.timeIntervalSince(lastAttempt) < Self.dailyRetryInterval {
                return nil
            }
            return (key, year, month, day)
        }
        guard !targets.isEmpty else { return }

        dailyHistoryTask = Task {
            defer { dailyHistoryTask = nil }
            for target in targets {
                guard !Task.isCancelled else { break }
                let targetDay = cal.startOfDay(for: LoungeFXDates.wire.date(from: target.key) ?? today)
                if points.contains(where: { cal.startOfDay(for: $0.date) == targetDay }) {
                    continue
                }
                attemptedDailyKeys[target.key] = Date()
                if let fetched = try? await LoungePolypropyleneScraper.fetchDailyList(
                    year: target.year, month: target.month, day: target.day
                ), !fetched.isEmpty {
                    guard !Task.isCancelled else { break }
                    let merged = Self.merge(existing: points, incoming: fetched, overwriteExisting: false)
                    points = merged
                    if let data = try? JSONEncoder().encode(Snapshot(points: merged, fetchedAt: fetchedAt ?? Date())) {
                        HTDBrowserDefaults.standard.set(data, forKey: Self.cacheKey)
                    }
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }

    private static func recentCompletedMonths(count: Int, now: Date = Date()) -> [(key: String, year: Int, month: Int)] {
        let cal = LoungeFXDates.calendar
        let comps = cal.dateComponents([.year, .month], from: now)
        guard let firstOfCurrent = cal.date(from: comps) else { return [] }
        return (1...count).compactMap { offset in
            guard let date = cal.date(byAdding: .month, value: -offset, to: firstOfCurrent) else { return nil }
            let ym = cal.dateComponents([.year, .month], from: date)
            guard let year = ym.year, let month = ym.month else { return nil }
            return (String(format: "%04d-%02d", year, month), year, month)
        }
    }

    private static func flattenMonthly(_ months: [String: [LoungePPPoint]]) -> [LoungePPPoint] {
        var byDate: [Date: Double] = [:]
        for points in months.values {
            for point in points where point.price.isFinite && point.price > 0 {
                byDate[point.date] = point.price
            }
        }
        return byDate.map { LoungePPPoint(date: $0.key, price: $0.value) }.sorted { $0.date < $1.date }
    }

    private static func merge(existing: [LoungePPPoint], incoming: [LoungePPPoint], overwriteExisting: Bool = true) -> [LoungePPPoint] {
        var byDate = Dictionary(uniqueKeysWithValues: existing.map { ($0.date, $0.price) })
        for point in incoming where point.price.isFinite && point.price > 0 {
            if overwriteExisting || byDate[point.date] == nil {
                byDate[point.date] = point.price
            }
        }
        let sorted = byDate.map { LoungePPPoint(date: $0.key, price: $0.value) }.sorted { $0.date < $1.date }
        if sorted.count > maxCachedDays {
            return Array(sorted.suffix(maxCachedDays))
        }
        return sorted
    }
}

@MainActor
private final class LoungePolypropyleneScraper: NSObject, WKNavigationDelegate {
    private enum Mode {
        case daily
        case monthly(year: Int, month: Int)
        case dailyList(year: Int, month: Int, day: Int)
    }

    private let allowedHost = "www.sunsirs.com"
    private let mode: Mode
    private var webView: WKWebView?
    private var continuation: CheckedContinuation<[LoungePPPoint], Error>?
    private var timeoutTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    private init(mode: Mode = .daily) {
        self.mode = mode
    }

    enum ScrapeError: Error {
        case timeout
        case cancelled
        case navigationFailed
        case noData
    }

    static func fetch(url: URL) async throws -> [LoungePPPoint] {
        let scraper = LoungePolypropyleneScraper(mode: .daily)
        return try await withTaskCancellationHandler {
            try await scraper.run(url: url)
        } onCancel: {
            Task { @MainActor in scraper.finish(with: .failure(ScrapeError.cancelled)) }
        }
    }

    static func fetchMonthly(year: Int, month: Int) async throws -> [LoungePPPoint] {
        guard let url = URL(string: "https://www.sunsirs.com/kr/sdetail-month-\(year)-\(String(format: "%02d", month)).html") else {
            throw ScrapeError.navigationFailed
        }
        let scraper = LoungePolypropyleneScraper(mode: .monthly(year: year, month: month))
        return try await withTaskCancellationHandler {
            try await scraper.run(url: url)
        } onCancel: {
            Task { @MainActor in scraper.finish(with: .failure(ScrapeError.cancelled)) }
        }
    }

    static func fetchDailyList(year: Int, month: Int, day: Int) async throws -> [LoungePPPoint] {
        let mmdd = String(format: "%02d%02d", month, day)
        guard let url = URL(string: "https://www.sunsirs.com/kr/sdetail-day-\(year)-\(mmdd).html") else {
            throw ScrapeError.navigationFailed
        }
        let scraper = LoungePolypropyleneScraper(mode: .dailyList(year: year, month: month, day: day))
        return try await withTaskCancellationHandler {
            try await scraper.run(url: url)
        } onCancel: {
            Task { @MainActor in scraper.finish(with: .failure(ScrapeError.cancelled)) }
        }
    }

    private func run(url: URL) async throws -> [LoungePPPoint] {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
            view.navigationDelegate = self
            self.webView = view

            timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                self?.finish(with: .failure(ScrapeError.timeout))
            }

            view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           url.host?.lowercased() != allowedHost {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            // 정상 사이트 JS 로드 후 테이블 행이 채워질 때까지 짧게 확인한다.
            for _ in 0..<12 {
                guard !Task.isCancelled, let self, let view = self.webView else { return }
                if let points = await self.extract(from: view), !points.isEmpty {
                    self.finish(with: .success(points))
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            self?.finish(with: .failure(ScrapeError.noData))
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(with: .failure(ScrapeError.navigationFailed))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(with: .failure(ScrapeError.navigationFailed))
    }

    private func extract(from view: WKWebView) async -> [LoungePPPoint]? {
        switch mode {
        case .daily:
            return await extractDaily(from: view)
        case .monthly(let year, let month):
            return await extractMonthly(from: view, year: year, month: month)
        case .dailyList(let year, let month, let day):
            return await extractDailyList(from: view, urlYear: year, urlMonth: month, urlDay: day)
        }
    }

    private func extractDaily(from view: WKWebView) async -> [LoungePPPoint]? {
        let js = """
        (() => {
            const rows = [];
            for (const tr of document.querySelectorAll('tr')) {
                const cells = Array.from(tr.querySelectorAll('td,th')).map(c => (c.innerText || '').trim());
                if (cells.length === 4) rows.push(cells);
            }
            return rows;
        })()
        """
        guard let raw = try? await view.evaluateJavaScript(js) as? [[String]] else { return nil }
        var byDate: [Date: Double] = [:]
        for cells in raw where cells.count == 4 {
            guard cells[0].contains("폴리프로필렌") else { continue }
            let priceText = cells[2].replacingOccurrences(of: ",", with: "")
            guard let price = Double(priceText), price.isFinite, price > 0,
                  let date = LoungeFXDates.wire.date(from: cells[3]) else { continue }
            byDate[date] = price
        }
        return byDate.map { LoungePPPoint(date: $0.key, price: $0.value) }.sorted { $0.date < $1.date }
    }

    private func extractMonthly(from view: WKWebView, year: Int, month: Int) async -> [LoungePPPoint]? {
        let js = """
        (() => {
            const name = (document.querySelector('.name')?.innerText || '').trim();
            const firstRow = document.querySelector('.data-list table tr');
            const header = firstRow ? Array.from(firstRow.querySelectorAll('td,th')).map(c => (c.innerText || '').trim()) : [];
            const link = document.querySelector('.data-list table tr a[href="prodetail-718.html"]');
            const row = link ? link.closest('tr') : null;
            const cells = row ? Array.from(row.querySelectorAll('td,th')).map(c => (c.innerText || '').trim()) : [];
            return { name, header, cells };
        })()
        """
        guard let dict = try? await view.evaluateJavaScript(js) as? [String: Any],
              let name = dict["name"] as? String,
              let header = dict["header"] as? [String],
              let cells = dict["cells"] as? [String],
              header.count >= 4,
              cells.count >= 4 else { return nil }

        let monthPadded = String(format: "%02d", month)
        guard name.contains("\(year)년\(month)월") || name.contains("\(year)년\(monthPadded)월") else { return nil }

        guard let startDate = parseMonthDay(header[2], year: year, expectedMonth: month),
              let endDate = parseMonthDay(header[3], year: year, expectedMonth: month),
              let startPrice = Double(cells[2].replacingOccurrences(of: ",", with: "")),
              let endPrice = Double(cells[3].replacingOccurrences(of: ",", with: "")),
              startPrice.isFinite, startPrice > 0,
              endPrice.isFinite, endPrice > 0 else { return nil }

        var byDate: [Date: Double] = [startDate: startPrice]
        byDate[endDate] = endPrice
        return byDate.map { LoungePPPoint(date: $0.key, price: $0.value) }.sorted { $0.date < $1.date }
    }

    private func extractDailyList(from view: WKWebView, urlYear: Int, urlMonth: Int, urlDay: Int) async -> [LoungePPPoint]? {
        let js = """
        (() => {
            const name = (document.querySelector('.name')?.innerText || '').trim();
            const firstRow = document.querySelector('.data-list table tr');
            const header = firstRow ? Array.from(firstRow.querySelectorAll('td,th')).map(c => (c.innerText || '').trim()) : [];
            const link = document.querySelector('.data-list table tr a[href="prodetail-718.html"]');
            const row = link ? link.closest('tr') : null;
            const cells = row ? Array.from(row.querySelectorAll('td,th')).map(c => (c.innerText || '').trim()) : [];
            return { name, header, cells };
        })()
        """
        guard let dict = try? await view.evaluateJavaScript(js) as? [String: Any],
              let name = dict["name"] as? String,
              let header = dict["header"] as? [String],
              let cells = dict["cells"] as? [String],
              header.count >= 4,
              cells.count >= 4,
              let titleParts = parseKoreanYearMonthDay(name),
              let titleDate = LoungeFXDates.wire.date(from: String(format: "%04d-%02d-%02d", titleParts.year, titleParts.month, titleParts.day)),
              let urlDate = LoungeFXDates.wire.date(from: String(format: "%04d-%02d-%02d", urlYear, urlMonth, urlDay)) else {
            return nil
        }

        let today = LoungeFXDates.calendar.startOfDay(for: Date())
        guard titleDate <= today,
              abs(titleDate.timeIntervalSince(urlDate)) <= 3 * 86_400,
              let date2 = parseMonthDayCrossingYear(header[2], referenceYear: titleParts.year, referenceMonth: titleParts.month),
              let date3 = parseMonthDayCrossingYear(header[3], referenceYear: titleParts.year, referenceMonth: titleParts.month),
              date2 <= today, date3 <= today,
              date3 == titleDate,
              date2 <= date3,
              abs(date2.timeIntervalSince(titleDate)) <= 3 * 86_400,
              let price2 = Double(cells[2].replacingOccurrences(of: ",", with: "")),
              let price3 = Double(cells[3].replacingOccurrences(of: ",", with: "")),
              price2.isFinite, price2 > 0,
              price3.isFinite, price3 > 0 else {
            return nil
        }

        var byDate: [Date: Double] = [date2: price2]
        byDate[date3] = price3
        return byDate.map { LoungePPPoint(date: $0.key, price: $0.value) }.sorted { $0.date < $1.date }
    }

    private func parseKoreanYearMonthDay(_ text: String) -> (year: Int, month: Int, day: Int)? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d{4})년\s*(\d{1,2})월\s*(\d{1,2})일"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let yRange = Range(match.range(at: 1), in: text),
              let mRange = Range(match.range(at: 2), in: text),
              let dRange = Range(match.range(at: 3), in: text),
              let year = Int(text[yRange]),
              let month = Int(text[mRange]),
              let day = Int(text[dRange]),
              (1...12).contains(month),
              (1...31).contains(day) else { return nil }
        return (year, month, day)
    }

    private func parseMonthDayCrossingYear(_ text: String, referenceYear: Int, referenceMonth: Int) -> Date? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count == 2,
              let mm = Int(parts[0]),
              let dd = Int(parts[1]),
              (1...12).contains(mm),
              (1...31).contains(dd) else { return nil }
        let resolvedYear: Int
        if referenceMonth == 1 && mm == 12 {
            resolvedYear = referenceYear - 1
        } else if referenceMonth == 12 && mm == 1 {
            resolvedYear = referenceYear + 1
        } else {
            resolvedYear = referenceYear
        }
        return LoungeFXDates.wire.date(from: String(format: "%04d-%02d-%02d", resolvedYear, mm, dd))
    }

    private func parseMonthDay(_ text: String, year: Int, expectedMonth: Int) -> Date? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-")
        guard parts.count == 2,
              let mm = Int(parts[0]),
              let dd = Int(parts[1]),
              mm == expectedMonth,
              (1...31).contains(dd) else { return nil }
        return LoungeFXDates.wire.date(from: String(format: "%04d-%02d-%02d", year, mm, dd))
    }

    private func finish(with result: Result<[LoungePPPoint], Error>) {
        guard let cont = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        pollTask?.cancel()
        pollTask = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        cont.resume(with: result)
    }
}

private struct LoungePPDailyPoint: Equatable {
    let date: Date
    let price: Double?
    let sourceDate: Date?
    let isObserved: Bool
}

struct LoungePolypropyleneCard: View {
    let period: LoungeFXPeriod
    let onOpenSource: () -> Void
    @ObservedObject private var store = LoungePolypropyleneStore.shared
    @Environment(\.bkPalette) private var palette

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 4) {
                Text("폴리프로필렌")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 2)
                Button(action: onOpenSource) {
                    Text("원문 ↗")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(palette.accentColor)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("원문 보기")
                .help("SunSirs 원문에서 장기 그래프 보기")
            }

            if let latest = store.points.last {
                content(latest)
            } else {
                placeholder
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("폴리프로필렌 시세")
        .task {
            while !Task.isCancelled {
                store.refresh()
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            store.refresh()
        }
    }

    private var placeholder: some View {
        VStack(alignment: .trailing, spacing: 5) {
            Text("—").font(.system(size: 20, weight: .semibold)).foregroundColor(palette.mutedColor)
            VStack(alignment: .trailing, spacing: 8) {
                if store.loading || !store.failed {
                    ProgressView().controlSize(.small)
                    note("시세를 불러오는 중입니다")
                } else {
                    note("시세를 받지 못했습니다")
                    Button("다시 시도") { store.refresh(force: true) }.controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .frame(height: 52)
        }
    }

    @ViewBuilder
    private func content(_ latest: LoungePPPoint) -> some View {
        let cal = LoungeFXDates.calendar
        let end = cal.startOfDay(for: latest.date)
        let weeklyDates: [Date]? = period == .week
            ? (-6...0).compactMap { cal.date(byAdding: .day, value: $0, to: end) }
            : nil
        let start = weeklyDates?.first ?? cal.startOfDay(for: period.start(endingAt: latest.date))
        let (dailySeries, hasMonthly) = buildDailySeries(from: start, to: end)
        let validPoints: [(date: Date, price: Double)] = dailySeries.compactMap { pt in
            guard let price = pt.price else { return nil }
            return (pt.date, price)
        }

        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Text(number(latest.price)).font(.system(size: 18, weight: .semibold)).monospacedDigit()
            Text("위안/톤").font(.system(size: 11)).foregroundColor(palette.text2Color)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)

        HStack(spacing: 4) {
            note(LoungeFXDates.short(latest.date))
            if store.points.count >= 2 {
                let prev = store.points[store.points.count - 2]
                changeText(from: prev.price, to: latest.price, prefix: "직전")
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)

        if weeklyDates != nil {
            if validPoints.isEmpty {
                Spacer(minLength: 0)
                note("자료 없음")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .frame(height: 40)
            } else {
                weeklyStatusText(validPoints: validPoints, hasMissingDays: validPoints.count < dailySeries.count)

                LoungePPChartView(
                    points: dailySeries,
                    isWeekly: true,
                    startDate: start,
                    endDate: end,
                    accessibilityLabel: weeklyAccessibilitySummary(points: dailySeries)
                )
                .help(hasMonthly ? "월초·월말 자료 포함" : "")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let first = validPoints.first, let last = validPoints.last {
            periodChangeText(from: first.price, to: last.price)

            LoungePPChartView(
                points: dailySeries,
                isWeekly: false,
                startDate: start,
                endDate: end,
                accessibilityLabel: "폴리프로필렌 \(period.title) 그래프, \(LoungeFXDates.speech(start))부터 \(LoungeFXDates.speech(end))까지 (\(dailySeries.count)일), 최근 \(number(last.price))위안"
            )
            .help(hasMonthly ? "월초·월말 자료 포함" : "")
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Spacer(minLength: 0)
            note("확보된 날짜 데이터가 부족합니다")
                .frame(maxWidth: .infinity, alignment: .trailing)
                .frame(height: 40)
        }
    }

    @ViewBuilder
    private func weeklyStatusText(validPoints: [(date: Date, price: Double)], hasMissingDays: Bool) -> some View {
        let suffix = hasMissingDays ? " · 확인일 기준" : ""
        if validPoints.count == 1 {
            note("비교 자료 부족")
        } else if let first = validPoints.first, let last = validPoints.last {
            let prices = validPoints.map(\.price)
            let allEqual = (prices.max() ?? 0) - (prices.min() ?? 0) < 0.005
            if allEqual {
                Text("주간 변동 없음 (0.00%\(suffix))")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(palette.mutedColor)
                    .lineLimit(1)
            } else if abs(last.price - first.price) < 0.005 {
                Text("주간 순변동 0위안 (0.00%\(suffix))")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(palette.mutedColor)
                    .lineLimit(1)
            } else {
                periodChangeText(from: first.price, to: last.price, suffix: suffix)
            }
        }
    }

    private func weeklyAccessibilitySummary(points: [LoungePPDailyPoint]) -> String {
        let items = points.map { pt in
            let label = LoungeFXDates.short(pt.date)
            if let price = pt.price {
                if !pt.isObserved, let sourceDate = pt.sourceDate {
                    return "\(label) \(number(price))위안(\(LoungeFXDates.short(sourceDate)) 유지)"
                }
                return "\(label) \(number(price))위안"
            }
            return "\(label) 자료 없음"
        }
        return "폴리프로필렌 주간 그래프, " + items.joined(separator: ", ")
    }

    private func periodChangeText(from base: Double, to current: Double, suffix: String = "") -> some View {
        let diff = current - base
        let pct = base > 0 ? (diff / base * 100) : 0
        let dir = abs(diff) < 0.005 ? 0 : diff > 0 ? 1 : -1
        let sign = dir > 0 ? "+" : dir < 0 ? "-" : ""
        let color = dir > 0 ? palette.dangerColor
            : dir < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor
        return Text("기간 \(sign)\(wholeNumber(abs(diff)))위안 (\(sign)\(number(abs(pct)))%\(suffix))")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(color)
            .lineLimit(2)
            .minimumScaleFactor(0.85)
            .multilineTextAlignment(.trailing)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func changeText(from base: Double, to current: Double, prefix: String) -> some View {
        let diff = current - base
        let pct = base > 0 ? (diff / base * 100) : 0
        let dir = abs(diff) < 0.005 ? 0 : diff > 0 ? 1 : -1
        let mark = dir > 0 ? "▲" : dir < 0 ? "▼" : "―"
        let color = dir > 0 ? palette.dangerColor
            : dir < 0 ? Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e) : palette.mutedColor
        return Text("\(prefix) \(mark)\(number(abs(pct)))%")
            .font(.system(size: 10, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(color)
    }

    private func buildDailySeries(from start: Date, to end: Date) -> ([LoungePPDailyPoint], Bool) {
        let cal = LoungeFXDates.calendar
        var byDay: [Date: (price: Double, isMonthly: Bool)] = [:]
        for point in store.monthlyPoints {
            byDay[cal.startOfDay(for: point.date)] = (point.price, true)
        }
        for point in store.points {
            byDay[cal.startOfDay(for: point.date)] = (point.price, false)
        }

        let priorObs = byDay
            .filter { $0.key < start }
            .max { $0.key < $1.key }
        var carryPrice: Double? = priorObs?.value.price
        var carrySourceDate: Date? = priorObs?.key
        var hasMonthly = false
        var series: [LoungePPDailyPoint] = []

        var day = start
        while day <= end {
            if let obs = byDay[day] {
                carryPrice = obs.price
                carrySourceDate = day
                if obs.isMonthly {
                    hasMonthly = true
                }
                series.append(LoungePPDailyPoint(date: day, price: obs.price, sourceDate: day, isObserved: true))
            } else {
                series.append(LoungePPDailyPoint(date: day, price: carryPrice, sourceDate: carrySourceDate, isObserved: false))
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return (series, hasMonthly)
    }

    private func wholeNumber(_ value: Double) -> String {
        value.rounded().formatted(.number.precision(.fractionLength(0)).locale(Locale(identifier: "ko_KR")))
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

private struct LoungePPChartView: View {
    let points: [LoungePPDailyPoint]
    let isWeekly: Bool
    let startDate: Date
    let endDate: Date
    let accessibilityLabel: String
    @Environment(\.bkPalette) private var palette
    @State private var hoveredIndex: Int?

    private var plotInsetX: CGFloat {
        4
    }

    private var priceBounds: (min: Double, max: Double) {
        let prices = points.compactMap(\.price)
        let rawMin = prices.min() ?? 0
        let rawMax = prices.max() ?? 0
        if rawMax - rawMin < 0.01 {
            let pad = max(1, rawMin * 0.01)
            return (rawMin - pad, rawMax + pad)
        }
        return (rawMin, rawMax)
    }

    var body: some View {
        let bounds = priceBounds

        GeometryReader { geo in
            let size = geo.size
            let coords = slotCoordinates(in: size, minPrice: bounds.min, maxPrice: bounds.max)

            ZStack(alignment: .topLeading) {
                Canvas { context, canvasSize in
                    drawGrid(in: &context, size: canvasSize)
                    drawStepSeries(in: &context, coords: coords)
                    drawObservedPoints(in: &context, coords: coords, size: canvasSize)
                }

                if let idx = hoveredIndex, points.indices.contains(idx) {
                    hoverBadge(hoverText(for: points[idx]))
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    hoveredIndex = nearestSlotIndex(to: location.x, width: size.width, count: points.count)
                case .ended:
                    hoveredIndex = nil
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 56, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private func hoverBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8, weight: .semibold))
            .monospacedDigit()
            .foregroundColor(palette.textColor)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(palette.cardColor.opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(palette.borderColor, lineWidth: 0.5)
            )
            .allowsHitTesting(false)
    }

    private func hoverText(for pt: LoungePPDailyPoint) -> String {
        let dayLabel = LoungeFXDates.short(pt.date)
        guard let price = pt.price else {
            return "\(dayLabel) · 자료 없음"
        }
        if pt.isObserved {
            return "\(dayLabel) · \(formatPrice(price))"
        }
        if let sourceDate = pt.sourceDate {
            return "\(dayLabel) · \(LoungeFXDates.short(sourceDate)) 가격 유지 · \(formatPrice(price))"
        }
        return "\(dayLabel) · \(formatPrice(price))"
    }

    private func slotCoordinates(in size: CGSize, minPrice: Double, maxPrice: Double) -> [CGPoint?] {
        guard !points.isEmpty, size.width > 0, size.height > 0 else { return [] }
        let insetX = plotInsetX
        let insetY: CGFloat = 4
        let plotW = max(1, size.width - insetX * 2)
        let plotH = max(1, size.height - insetY * 2)
        let denom = CGFloat(max(1, points.count - 1))
        let priceSpan = max(0.0001, maxPrice - minPrice)

        return points.enumerated().map { idx, pt in
            guard let price = pt.price else { return nil }
            let x = points.count == 1
                ? size.width / 2
                : insetX + (CGFloat(idx) / denom) * plotW
            let yRatio = CGFloat((price - minPrice) / priceSpan)
            let y = insetY + (1 - yRatio) * plotH
            return CGPoint(x: x, y: y)
        }
    }

    private func drawStepSeries(in context: inout GraphicsContext, coords: [CGPoint?]) {
        guard coords.count >= 2 else { return }
        let lineColor = palette.accentColor
        let style = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round)
        for i in 0..<(coords.count - 1) {
            guard let start = coords[i], let end = coords[i + 1] else { continue }
            var segment = Path()
            segment.move(to: start)
            segment.addLine(to: CGPoint(x: end.x, y: start.y))
            if abs(end.y - start.y) > 0.1 {
                segment.addLine(to: end)
            }
            context.stroke(segment, with: .color(lineColor), style: style)
        }
    }

    private func drawObservedPoints(in context: inout GraphicsContext, coords: [CGPoint?], size: CGSize) {
        let insetX = plotInsetX
        let plotW = max(1, size.width - insetX * 2)
        let denom = CGFloat(max(1, coords.count - 1))
        let tickStyle = StrokeStyle(lineWidth: 1.5, lineCap: .round)

        for (idx, coord) in coords.enumerated() {
            if idx == hoveredIndex {
                let x = coord?.x ?? (coords.count == 1 ? size.width / 2 : insetX + (CGFloat(idx) / denom) * plotW)
                var guide = Path()
                guide.move(to: CGPoint(x: x, y: 0))
                guide.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(guide, with: .color(palette.mutedColor.opacity(0.5)), lineWidth: 0.75)
            }
            guard let pt = coord else { continue }
            let hasPrev = idx > 0 && coords[idx - 1] != nil
            let hasNext = idx + 1 < coords.count && coords[idx + 1] != nil
            if !hasPrev && !hasNext {
                var tick = Path()
                tick.move(to: CGPoint(x: pt.x - 3, y: pt.y))
                tick.addLine(to: CGPoint(x: pt.x + 3, y: pt.y))
                context.stroke(tick, with: .color(palette.accentColor), style: tickStyle)
            }
        }
    }

    private func nearestSlotIndex(to x: CGFloat, width: CGFloat, count: Int) -> Int? {
        guard count > 0, width > 0 else { return nil }
        let insetX = plotInsetX
        let plotW = max(1, width - insetX * 2)
        let ratio = min(1, max(0, (x - insetX) / plotW))
        return Int((ratio * CGFloat(max(1, count - 1))).rounded())
    }

    private func formatPrice(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ko_KR")))
    }

    private func drawGrid(in context: inout GraphicsContext, size: CGSize) {
        let insetY: CGFloat = 4
        let plotH = max(1, size.height - insetY * 2)
        let gridColor = palette.borderColor.opacity(0.55)
        for ratio in [CGFloat(0), 0.5, 1] {
            let y = insetY + ratio * plotH
            var path = Path()
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(path, with: .color(gridColor), lineWidth: 0.5)
        }
    }
}
