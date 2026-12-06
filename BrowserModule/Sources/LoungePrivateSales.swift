import AppKit
import SwiftUI
import WebKit
import Charts
import Combine

private struct LoungeSalesPoint: Identifiable {
    let date: Date
    let amount: Double
    var id: Date { date }
}

/// Reads only daily and monthly totals from the owner's authenticated HTOMS session.
/// Sales data stays in this Mac app and is never sent to another service.
@MainActor
private final class LoungeSalesStore: NSObject, ObservableObject, WKNavigationDelegate {
    static let shared = LoungeSalesStore()

    @Published private(set) var weekPoints: [LoungeSalesPoint] = []
    @Published private(set) var monthPoints: [LoungeSalesPoint] = []
    @Published private(set) var yearPoints: [LoungeSalesPoint] = []
    @Published private(set) var month: Date?
    @Published private(set) var todayAmount: Double?
    @Published private(set) var monthTotal: Double?
    @Published private(set) var connected = false
    @Published private(set) var hasYearData = false
    @Published private(set) var needsLogin = false
    @Published private(set) var loading = false
    @Published private(set) var failed = false

    @Published private(set) var webView: WKWebView?
    private var scrapeGeneration = 0
    private var sessionIsClearing = false
    private weak var observedSession: SessionManager?
    private var sessionClearingCancellable: AnyCancellable?
    private let salesURL = URL(string: "https://htoms.cafe24.com/data-calendar")!

    private override init() { super.init() }

    func connect(appModel: AppModel, presentLogin: Bool = false) {
        observeSessionClearing(appModel)
        if appModel.session.isClearing {
            sessionClearingChanged(true, appModel: appModel)
            return
        }
        guard !loading || presentLogin else { return }
        guard let dataStore = salesDataStore(appModel: appModel) else {
            loading = false
            failed = true
            return
        }
        loading = true
        connected = false
        failed = false
        needsLogin = false
        weekPoints = []
        monthPoints = []
        yearPoints = []
        todayAmount = nil
        monthTotal = nil
        hasYearData = false
        scrapeGeneration += 1
        let generation = scrapeGeneration
        let source = appModel.allBrowserTabs
            .sorted { left, right in
                let leftPreferred = left.isCurrentActiveBrowser || left.webView?.url?.path == "/data-calendar"
                let rightPreferred = right.isCurrentActiveBrowser || right.webView?.url?.path == "/data-calendar"
                return leftPreferred && !rightPreferred
            }
            .filter { $0.webView?.url?.host == salesURL.host }
            .first { $0.webView?.configuration.websiteDataStore === dataStore }
        if let source {
            if presentLogin, let view = makeWebView(dataStore: dataStore) {
                if view.url?.host == salesURL.host {
                    readSales(in: view, generation: generation, attempt: 0)
                } else {
                    view.load(URLRequest(url: salesURL))
                }
            } else if let sourceView = source.webView {
                readSales(in: sourceView, generation: generation, attempt: 0)
            } else {
                loading = false
                failed = true
            }
            return
        }
        guard let view = makeWebView(dataStore: dataStore) else {
            loading = false
            failed = true
            return
        }
        if view.url == nil || (presentLogin && view.url?.path != salesURL.path) {
            view.load(URLRequest(url: salesURL))
        } else {
            readSales(in: view, generation: generation, attempt: 0)
        }
    }

    func loginSheetClosed() {
        if loading && webView?.isLoading == false { loading = false }
    }

    func sessionClearingChanged(_ isClearing: Bool, appModel: AppModel) {
        sessionIsClearing = isClearing
        guard !isClearing else {
            scrapeGeneration += 1
            clearDisplayedSales()
            loading = false
            needsLogin = false
            failed = true
            return
        }
        connect(appModel: appModel)
    }

    private func observeSessionClearing(_ appModel: AppModel) {
        guard observedSession !== appModel.session else { return }
        observedSession = appModel.session
        sessionClearingCancellable = appModel.session.$isClearing
            .dropFirst()
            .sink { [weak self, weak appModel] isClearing in
                Task { @MainActor [weak self, weak appModel] in
                    guard let self, let appModel else { return }
                    self.sessionClearingChanged(isClearing, appModel: appModel)
                }
            }
    }

    private func clearDisplayedSales() {
        connected = false
        weekPoints = []
        monthPoints = []
        yearPoints = []
        todayAmount = nil
        monthTotal = nil
        hasYearData = false
    }

    private func isCurrentSessionStore(_ candidate: WKWebsiteDataStore) -> Bool {
        if let current = observedSession?.dataStore, current === candidate { return true }
        if let current = observedSession?.alternateStore, current === candidate { return true }
        return false
    }

    private func salesDataStore(appModel: AppModel) -> WKWebsiteDataStore? {
        let route = appModel.route(forHost: salesURL.host)
        let helper = route == .assist ? appModel.prepareAssistRoute() : nil
        guard helper?.isReady != false else { return nil }
        let proxy = route == .assist ? helper?.webProxyConfiguration() : nil
        let mode = helper?.generation
        if appModel.isPrimaryRoute(route) {
            if let existing = appModel.session.dataStore { return existing }
            return appModel.session.ensureStore(proxy: proxy, generation: mode)
        }
        if let existing = appModel.session.alternateStore { return existing }
        return appModel.session.ensureAlternateStore(proxy: proxy, generation: mode)
    }

    private func makeWebView(dataStore: WKWebsiteDataStore) -> WKWebView? {
        if let webView, webView.configuration.websiteDataStore === dataStore { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        ScrollGestureWeb.prepare(configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        webView = view
        return view
    }

    func loadIfNeeded(appModel: AppModel) {
        guard !loading else { return }
        connect(appModel: appModel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme == "https",
              let host = url.host,
              host == "cafe24.com" || host.hasSuffix(".cafe24.com") else {
            decisionHandler(.cancel)
            return
        }
        guard let session = observedSession else {
            decisionHandler(.cancel)
            return
        }
        let targetStore = webView.configuration.websiteDataStore
        Task { @MainActor [weak self, weak webView] in
            await session.restoreSessionCookiesIfNeeded(forHost: host, store: targetStore)
            guard let self, let webView, !self.sessionIsClearing,
                  self.isCurrentSessionStore(targetStore),
                  webView.configuration.websiteDataStore === targetStore else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !sessionIsClearing, isCurrentSessionStore(webView.configuration.websiteDataStore),
              webView.url?.host == salesURL.host else { return }
        loading = true
        failed = false
        scrapeGeneration += 1
        readSales(in: webView, generation: scrapeGeneration, attempt: 0)
    }

    /// Fetches Cafe24's own per-day and per-month summaries with the account already logged in to this WebView.
    private func readSales(in source: WKWebView, generation: Int, attempt: Int) {
        guard !sessionIsClearing, generation == scrapeGeneration,
              isCurrentSessionStore(source.configuration.websiteDataStore),
              source.url?.host == salesURL.host else { return }
        let now = Date()
        let calendar = Calendar.autoupdatingCurrent
        let monthFormatter = DateFormatter()
        monthFormatter.calendar = calendar
        monthFormatter.timeZone = .autoupdatingCurrent
        monthFormatter.locale = Locale(identifier: "en_US_POSIX")
        monthFormatter.dateFormat = "yyyy-MM"
        let currentMonth = monthFormatter.string(from: now)
        let script = """
        const getJSON = async path => {
          const headers = { Accept: 'application/json' };
          const token = (localStorage.getItem('keep-signed-in') === 'true'
            ? localStorage.getItem('token') : null) || sessionStorage.getItem('token');
          if (token) headers.Authorization = 'Bearer ' + token;
          try {
            const response = await fetch(path, { credentials: 'include', headers });
            const body = response.ok ? await response.json().catch(() => null) : null;
            return { status: response.status, redirected: response.redirected,
                     responsePath: new URL(response.url).pathname,
                     contentType: response.headers.get('content-type') || '', body };
          } catch (_) {
            return { status: 0, responsePath: '', contentType: '', body: null };
          }
        };
        const results = await Promise.all([
          getJSON('/api/data-view/sales-chart-data/30'),
          getJSON('/api/dynamic-crud/v_monthly_sales_amount/all')
        ]);
        return { path: location.pathname, currentDaily: results[0], monthly: results[1] };
        """
        source.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { [weak self] result in
            Task { @MainActor in
                guard let self, !self.sessionIsClearing, generation == self.scrapeGeneration,
                      self.isCurrentSessionStore(source.configuration.websiteDataStore) else { return }
                guard let payload = (try? result.get()) as? [String: Any] else {
                    self.loading = false
                    self.failed = true
                    return
                }
                let path = payload["path"] as? String ?? ""
                let currentResponse = payload["currentDaily"] as? [String: Any]
                let currentStatus = currentResponse?["status"] as? Int
                let currentPath = currentResponse?["responsePath"] as? String ?? ""
                let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
                let currentRecords = Self.records(payload["currentDaily"])
                let allDailyPoints = currentRecords.flatMap(Self.chartPoints)
                // A surviving login-page URL can coexist with a valid authenticated API response.
                // Trust usable current-month data first; only treat the page URL as a login state
                // when it did not yield valid sales records.
                self.needsLogin = currentPath.localizedCaseInsensitiveContains("login")
                    || currentStatus == 401 || currentStatus == 403
                    || (path.localizedCaseInsensitiveContains("login") && allDailyPoints == nil)
                guard !self.needsLogin else {
                    self.loading = false
                    return
                }

                guard let allDailyPoints else {
                    if attempt < 8 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                            self?.readSales(in: source, generation: generation, attempt: attempt + 1)
                        }
                        return
                    }
                    self.loading = false
                    self.failed = true
                    return
                }

                let current = Self.dailyPoints(allDailyPoints, month: monthStart, now: now)
                let dailyMonthTotal = current.reduce(0) { $0 + $1.amount }
                let monthlyRecords = Self.records(payload["monthly"])
                let parsedMonthly = monthlyRecords.flatMap(Self.monthlyAmountsByKey)
                var seoulCalendar = Calendar(identifier: .gregorian)
                seoulCalendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .autoupdatingCurrent
                let isKoreanDay31 = seoulCalendar.component(.day, from: now) == 31
                let resolvedMonthTotal = isKoreanDay31
                    ? (parsedMonthly?[currentMonth] ?? dailyMonthTotal)
                    : dailyMonthTotal
                let yearly = parsedMonthly.map {
                    Self.yearPoints($0, monthStart: monthStart, yearMonth: currentMonth,
                                    currentMonthTotal: resolvedMonthTotal)
                } ?? []
                let today = calendar.startOfDay(for: now)
                self.weekPoints = Self.rollingDailyPoints(allDailyPoints, endingAt: today, days: 7, calendar: calendar)
                self.monthPoints = Self.rollingDailyPoints(allDailyPoints, endingAt: today, days: 30, calendar: calendar)
                self.yearPoints = yearly
                self.hasYearData = !yearly.isEmpty
                self.month = monthStart
                self.todayAmount = current.first(where: { calendar.isDate($0.date, inSameDayAs: today) })?.amount ?? 0
                self.monthTotal = resolvedMonthTotal
                self.loading = false
                self.connected = true
                self.failed = false
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        scrapeGeneration += 1
        loading = false
        failed = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        scrapeGeneration += 1
        loading = false
        failed = true
    }

    private static func amount(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            let result = number.doubleValue
            return result.isFinite && result >= 0 ? result : nil
        }
        if let string = value as? String {
            let normalized = string.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "원", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let result = Double(normalized), result.isFinite, result >= 0 { return result }
        }
        return nil
    }

    /// Cafe24 endpoints may return rows directly or inside a small JSON envelope.
    private static func records(_ value: Any?, depth: Int = 0) -> [[String: Any]]? {
        guard depth < 4, let response = value as? [String: Any],
              let body = response["body"] else { return nil }
        if let rows = body as? [[String: Any]] { return rows }
        guard let object = body as? [String: Any] else { return nil }
        if let rows = object["chartData"] as? [[String: Any]] { return rows }
        for key in ["data", "items", "results", "rows", "list"] {
            if let rows = object[key] as? [[String: Any]] { return rows }
            if let nested = object[key],
               let rows = records(["body": nested], depth: depth + 1) { return rows }
        }
        return nil
    }

    private static func chartPoints(_ records: [[String: Any]]) -> [LoungeSalesPoint]? {
        let calendar = Calendar.autoupdatingCurrent
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = .autoupdatingCurrent
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var byDate: [Date: Double] = [:]
        for record in records {
            guard let rawDate = (record["dateTime"] ?? record["date"] ?? record["sales_date"] ?? record["calendar_date"] ?? record["day"]) as? String,
                  let date = formatter.date(from: String(rawDate.prefix(10))),
                  let amount = amount(record["sales"] ?? record["sales_amount"] ?? record["daily_sales_amount"] ?? record["amount"]) else { continue }
            byDate[calendar.startOfDay(for: date)] = amount
        }
        guard records.isEmpty || !byDate.isEmpty else { return nil }
        return byDate.keys.sorted().compactMap { date in
            byDate[date].map { LoungeSalesPoint(date: date, amount: $0) }
        }
    }

    private static func dailyPoints(_ points: [LoungeSalesPoint], month: Date, now: Date) -> [LoungeSalesPoint] {
        let calendar = Calendar.autoupdatingCurrent
        let byDate = Dictionary(uniqueKeysWithValues: points
            .filter { calendar.isDate($0.date, equalTo: month, toGranularity: .month) }
            .map { ($0.date, $0.amount) })
        let endDay = calendar.isDate(now, equalTo: month, toGranularity: .month)
            ? calendar.component(.day, from: now)
            : (calendar.range(of: .day, in: .month, for: month)?.count ?? 31)
        return (1...max(1, endDay)).compactMap { day in
            guard let date = calendar.date(byAdding: .day, value: day - 1, to: month) else { return nil }
            let start = calendar.startOfDay(for: date)
            return LoungeSalesPoint(date: start, amount: byDate[start] ?? 0)
        }
    }

    private static func rollingDailyPoints(_ points: [LoungeSalesPoint], endingAt today: Date,
                                           days: Int, calendar: Calendar) -> [LoungeSalesPoint] {
        let byDate = Dictionary(
            points.map { (calendar.startOfDay(for: $0.date), $0.amount) },
            uniquingKeysWith: { _, latest in latest }
        )
        return (-(days - 1)...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { return nil }
            let start = calendar.startOfDay(for: date)
            return LoungeSalesPoint(date: start, amount: byDate[start] ?? 0)
        }
    }

    private static func monthlyAmountsByKey(_ records: [[String: Any]]) -> [String: Double]? {
        let calendar = Calendar.autoupdatingCurrent
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = .autoupdatingCurrent
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        var byMonth: [String: Double] = [:]
        for record in records {
            guard let rawMonth = (record["year_month"] ?? record["month"]) as? String else { continue }
            let key = String(rawMonth.prefix(7))
            guard formatter.date(from: key) != nil,
                  let total = amount(record["monthly_sales_amount"] ?? record["sales_amount"] ?? record["amount"]) else { continue }
            byMonth[key] = total
        }
        if !records.isEmpty && byMonth.isEmpty { return nil }
        return byMonth
    }

    private static func yearPoints(_ parsedMonthly: [String: Double], monthStart: Date,
                                   yearMonth: String, currentMonthTotal: Double) -> [LoungeSalesPoint] {
        let calendar = Calendar.autoupdatingCurrent
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = .autoupdatingCurrent
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM"
        var byMonth = parsedMonthly
        byMonth[yearMonth] = currentMonthTotal
        return (-11...0).compactMap { offset in
            guard let date = calendar.date(byAdding: .month, value: offset, to: monthStart) else { return nil }
            let start = calendar.startOfDay(for: date)
            let key = formatter.string(from: start)
            return LoungeSalesPoint(date: start, amount: byMonth[key] ?? 0)
        }
    }
}

@MainActor
func refreshLoungeSales(appModel: AppModel) {
    LoungeSalesStore.shared.connect(appModel: appModel)
}

struct LoungePrivateSalesCard: View {
    @ObservedObject private var store = LoungeSalesStore.shared
    @Environment(\.bkPalette) private var palette
    @State private var showingLogin = false

    let period: LoungeFXPeriod
    let appModel: AppModel

    private var chartPoints: [LoungeSalesPoint] {
        switch period {
        case .week: store.weekPoints
        case .month: store.monthPoints
        case .year: store.yearPoints
        }
    }

    private var periodCaption: String {
        switch period {
        case .week: "최근 7일 · 날짜별 매출"
        case .month: "최근 30일 · 날짜별 매출"
        case .year: "최근 12개월 · 월별 매출"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: "chart.bar.xaxis").accessibilityHidden(true)
                Text("한통 매출").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                Text("만원").font(.caption2).monospacedDigit().foregroundColor(palette.mutedColor)
            }
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)

            if store.connected {
                metric(label: "이번 달", value: store.monthTotal)
                metric(label: "오늘", value: store.todayAmount)
                Text(periodCaption).font(.system(size: 9)).foregroundColor(palette.mutedColor).lineLimit(1)
                Spacer(minLength: 0)
                if !chartPoints.isEmpty {
                    LoungeMarketGraph(
                        points: chartPoints.map { LoungeMarketGraphPoint(date: $0.date, value: $0.amount / 10_000) },
                        label: "한통 \(period.title) 매출 그래프 (만원 단위)", color: palette.accentColor)
                } else {
                    HStack(spacing: 4) {
                        Text(emptyChartMessage).font(.system(size: 9)).foregroundColor(palette.mutedColor)
                        Spacer(minLength: 0)
                        Button("재시도") { store.connect(appModel: appModel) }.controlSize(.mini)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: 40)
                }
            } else {
                HStack(spacing: 8) {
                    Text(store.needsLogin ? "한통 로그인 후 매출을 불러옵니다" : (store.failed ? "한통 매출 자료를 읽지 못했습니다" : "로그인한 계정의 매출만 이 Mac에서 표시합니다"))
                        .font(.system(size: 10)).foregroundColor(palette.mutedColor)
                    Spacer(minLength: 2)
                    Button(store.needsLogin ? "계속 로그인" : "한통 연결") {
                        showingLogin = true
                        store.connect(appModel: appModel, presentLogin: true)
                    }
                        .controlSize(.small)
                }
            }
        }
        .foregroundColor(palette.textColor)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .onAppear { store.loadIfNeeded(appModel: appModel) }
        .sheet(isPresented: $showingLogin, onDismiss: { store.loginSheetClosed() }) {
            VStack(spacing: 0) {
                HStack {
                    Text("한통 매출 연결").font(.headline)
                    Spacer()
                    Button("완료") { showingLogin = false }
                }.padding(10)
                if let webView = store.webView {
                    LoungeSalesWebView(webView: webView).frame(minWidth: 620, minHeight: 440)
                } else {
                    ProgressView("한통 연결을 준비하고 있습니다…").frame(minWidth: 620, minHeight: 440)
                }
            }
        }
    }

    private func metric(label: String, value: Double?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(label).font(.system(size: 9)).foregroundColor(palette.mutedColor)
            Spacer(minLength: 2)
            Text(value.map { Self.manwon($0).formatted(.number.precision(.fractionLength(0))) } ?? "—")
                .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityLabel("\(label) 매출 \(value.map { String(Int(Self.manwon($0))) } ?? "자료 없음")\(value == nil ? "" : "만원")")
        }
    }

    /// 화면 표시 전용: 원 단위 값을 만원 단위(500만원 = 500)로 환산한다. 저장·계산 값은 원 그대로 둔다.
    private static func manwon(_ won: Double) -> Double { (won / 10_000).rounded() }

    private var emptyChartMessage: String {
        if period == .week { return "주간 매출 자료가 부족합니다" }
        if period == .year && !store.hasYearData { return "연간 매출 자료를 읽지 못했습니다" }
        return "그래프 자료를 불러오는 중입니다"
    }
}

private struct LoungeSalesWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
