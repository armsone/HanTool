import AppKit
import SwiftUI
import WebKit
import Charts

private struct LoungeSalesPoint: Identifiable {
    let date: Date
    let amount: Double
    var id: Date { date }
}

/// Reads only daily totals rendered in the owner's HTOMS calendar. No account or order detail leaves WebKit.
@MainActor
private final class LoungeSalesStore: NSObject, ObservableObject, WKNavigationDelegate {
    static let shared = LoungeSalesStore()

    @Published private(set) var points: [LoungeSalesPoint] = []
    @Published private(set) var month: Date?
    @Published private(set) var connected = false
    @Published private(set) var needsLogin = false
    @Published private(set) var loading = false
    @Published private(set) var failed = false

    let webView: WKWebView
    private var hasStarted = false
    private var scrapeGeneration = 0

    private override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    func connect() {
        guard !loading else { return }
        loading = true
        failed = false
        if !hasStarted {
            hasStarted = true
            webView.load(URLRequest(url: URL(string: "https://htoms.cafe24.com/data-calendar")!))
        } else {
            webView.reload()
        }
    }

    func loadIfNeeded() {
        guard !hasStarted else { return }
        connect()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url, url.scheme == "https",
              let host = url.host,
              host == "cafe24.com" || host.hasSuffix(".cafe24.com") else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url?.host == "htoms.cafe24.com" else { return }
        scrapeGeneration += 1
        readCalendar(generation: scrapeGeneration, attempt: 0)
    }

    /// HTOMS가 로그인 뒤 달력 자료를 비동기로 채우므로, 첫 화면이 비어 있으면 짧게 재확인한다.
    private func readCalendar(generation: Int, attempt: Int) {
        guard generation == scrapeGeneration, webView.url?.host == "htoms.cafe24.com" else { return }
        let script = """
        (() => {
          const visible = e => !!(e && e.getClientRects().length);
          const password = [...document.querySelectorAll('input[type=password]')].some(visible);
          const isCalendar = location.pathname === '/data-calendar' && !password;
          const headings = [...document.querySelectorAll('h1,h2,h3,h4,[role=heading]')].map(e => (e.innerText || '').trim()).filter(Boolean);
          const cells = isCalendar ? [...new Set(document.querySelectorAll('td,[role=gridcell],[role=cell],.ant-picker-cell'))].map(e => ({
            text: (e.innerText || e.textContent || '').replace(/\\s+/g, ' ').trim(),
            date: e.getAttribute('data-date') || e.getAttribute('aria-label') || e.getAttribute('title') || e.querySelector('[aria-label]')?.getAttribute('aria-label') || ''
          })) : [];
          return { password, path: location.pathname, headings, cells };
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                guard generation == self.scrapeGeneration else { return }
                guard error == nil, let payload = result as? [String: Any] else {
                    self.loading = false
                    self.failed = true
                    return
                }
                let path = payload["path"] as? String ?? ""
                let hasPassword = payload["password"] as? Bool ?? false
                self.needsLogin = hasPassword || path.localizedCaseInsensitiveContains("login")
                guard path == "/data-calendar", !self.needsLogin else {
                    self.loading = false
                    return
                }
                let headings = payload["headings"] as? [String] ?? []
                let records = payload["cells"] as? [[String: String]] ?? []
                let parsed = Self.parse(records, headings: headings, now: Date())
                guard !parsed.points.isEmpty else {
                    if attempt < 12 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                            self?.readCalendar(generation: generation, attempt: attempt + 1)
                        }
                        return
                    }
                    self.loading = false
                    self.failed = true
                    return
                }
                self.loading = false
                self.month = parsed.month
                self.points = parsed.points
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

    private static func parse(_ records: [[String: String]], headings: [String], now: Date) -> (month: Date, points: [LoungeSalesPoint]) {
        let calendar = Calendar(identifier: .gregorian)
        let heading = headings.joined(separator: " ")
        let yearMatch = heading.range(of: #"20\d{2}"#, options: .regularExpression).map { String(heading[$0]) }
        let monthMatch = heading.range(of: #"\b(0?[1-9]|1[0-2])월\b"#, options: .regularExpression).map { String(heading[$0]) }
        let year = yearMatch.flatMap(Int.init) ?? calendar.component(.year, from: now)
        let monthNumber = monthMatch.flatMap { text in
            text.range(of: #"\d+"#, options: .regularExpression).flatMap { Int(text[$0]) }
        } ?? calendar.component(.month, from: now)
        var monthParts = DateComponents()
        monthParts.year = year
        monthParts.month = monthNumber
        monthParts.day = 1
        let monthDate = calendar.date(from: monthParts) ?? now

        var byDate: [Date: Double] = [:]
        for record in records {
            let text = record["text"] ?? ""
            let hint = record["date"] ?? ""
            let explicitDate = (hint + " " + text).range(of: #"20\d{2}[-/.](0?[1-9]|1[0-2])[-/.](0?[1-9]|[12]\d|3[01])"#, options: .regularExpression)
            let day: Int
            let tail: String
            if let explicitDate {
                let raw = String((hint + " " + text)[explicitDate])
                let parts = raw.split(whereSeparator: { "-/.".contains($0) }).compactMap { Int($0) }
                guard parts.count == 3, parts[0] == year, parts[1] == monthNumber else { continue }
                day = parts[2]
                if let labelDate = text.range(of: #"20\d{2}[-/.](0?[1-9]|1[0-2])[-/.](0?[1-9]|[12]\d|3[01])"#, options: .regularExpression) {
                    tail = String(text[labelDate.upperBound...]).trimmingCharacters(in: .whitespaces)
                } else if let labelDay = text.range(of: #"^\s*(0?[1-9]|[12]\d|3[01])\b"#, options: .regularExpression) {
                    tail = String(text[labelDay.upperBound...]).trimmingCharacters(in: .whitespaces)
                } else {
                    tail = text
                }
            } else {
                guard let match = text.range(of: #"^\s*(0?[1-9]|[12]\d|3[01])\b"#, options: .regularExpression),
                      let parsedDay = Int(text[match].trimmingCharacters(in: .whitespaces)) else { continue }
                day = parsedDay
                tail = String(text[match.upperBound...]).trimmingCharacters(in: .whitespaces)
            }
            let amountMatch = tail.range(of: #"[0-9][0-9,]*(?:\.[0-9]+)?\s*(?:원)?\s*$"#, options: .regularExpression)
            let amount: Double
            if let amountMatch {
                let rawAmount = String(tail[amountMatch]).replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "원", with: "").trimmingCharacters(in: .whitespaces)
                guard let parsed = Double(rawAmount), parsed.isFinite, parsed >= 0 else { continue }
                amount = parsed
            } else if tail.isEmpty {
                amount = 0
            } else {
                continue
            }
            guard let date = calendar.date(from: DateComponents(year: year, month: monthNumber, day: day)) else { continue }
            byDate[calendar.startOfDay(for: date)] = amount
        }
        guard !byDate.isEmpty else { return (monthDate, []) }
        let sameMonthAsNow = calendar.component(.year, from: now) == year && calendar.component(.month, from: now) == monthNumber
        let monthDayCount = calendar.range(of: .day, in: .month, for: monthDate)?.count ?? 31
        let endDay = sameMonthAsNow ? min(calendar.component(.day, from: now), monthDayCount) : monthDayCount
        let points = (1...endDay).compactMap { day -> LoungeSalesPoint? in
            guard let date = calendar.date(from: DateComponents(year: year, month: monthNumber, day: day)) else { return nil }
            let start = calendar.startOfDay(for: date)
            return LoungeSalesPoint(date: start, amount: byDate[start] ?? 0)
        }
        return (monthDate, points)
    }
}

struct LoungePrivateSalesCard: View {
    @ObservedObject private var store = LoungeSalesStore.shared
    @Environment(\.bkPalette) private var palette
    @State private var showingLogin = false

    private var total: Double { store.points.reduce(0) { $0 + $1.amount } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "chart.bar.xaxis").accessibilityHidden(true)
                Text("한통 매출").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                if store.connected {
                    Text(total.formatted(.number.precision(.fractionLength(0))))
                        .font(.system(size: 16, weight: .semibold)).monospacedDigit()
                    Text("월 합계").font(.caption2).foregroundColor(palette.mutedColor)
                }
            }
            if store.connected, !store.points.isEmpty {
                Chart(store.points) { point in
                    AreaMark(x: .value("날짜", point.date), y: .value("일매출", point.amount))
                        .foregroundStyle(palette.accentColor.opacity(0.12))
                    LineMark(x: .value("날짜", point.date), y: .value("일매출", point.amount))
                        .foregroundStyle(palette.accentColor).lineStyle(StrokeStyle(lineWidth: 1.5))
                }
                .chartXAxis(.hidden).chartYAxis(.hidden)
                .frame(height: 42)
                .accessibilityLabel("한통 월간 일매출 그래프")
                Text("\(store.month?.formatted(.dateTime.year().month(.wide).locale(Locale(identifier: "ko_KR"))) ?? "월별") · 달력 표기 단위")
                    .font(.system(size: 9)).foregroundColor(palette.mutedColor)
            } else {
                HStack(spacing: 8) {
                    Text(store.needsLogin ? "한통 로그인 후 매출을 불러옵니다" : (store.failed ? "한통 매출 자료를 읽지 못했습니다" : "로그인한 계정의 매출만 이 Mac에서 표시합니다"))
                        .font(.system(size: 10)).foregroundColor(palette.mutedColor)
                    Spacer(minLength: 2)
                    Button(store.needsLogin ? "계속 로그인" : "한통 연결") { showingLogin = true; store.connect() }
                        .controlSize(.small)
                }
            }
        }
        .foregroundColor(palette.textColor)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .onAppear { store.loadIfNeeded() }
        .sheet(isPresented: $showingLogin) {
            VStack(spacing: 0) {
                HStack {
                    Text("한통 매출 연결").font(.headline)
                    Spacer()
                    Button("완료") { showingLogin = false }
                }.padding(10)
                LoungeSalesWebView(webView: store.webView)
                    .frame(minWidth: 620, minHeight: 440)
            }
        }
    }
}

private struct LoungeSalesWebView: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
