import AppKit
import SwiftUI
import WebKit

struct LoungeMarketQuote {
    let value: Double
    let asOf: Date
    let source: String
}

enum LoungeMarketBenchmarks {
    private struct Gold: Decodable {
        let symbol: String
        let currency: String
        let price: Double
        let updatedAt: Date
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        return URLSession(configuration: config)
    }()

    static func gold() async throws -> LoungeMarketQuote {
        let endpoint = URL(string: "https://api.gold-api.com/price/XAU")!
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
        decoder.dateDecodingStrategy = .iso8601
        let result = try decoder.decode(Gold.self, from: data)
        guard result.symbol == "XAU", result.currency == "USD", result.price.isFinite, result.price > 0 else {
            throw URLError(.cannotParseResponse)
        }
        return LoungeMarketQuote(value: result.price, asOf: result.updatedAt, source: "Gold API")
    }
}

struct LoungeMarketBenchmarkCard: View {
    enum Kind { case kospi, gold }
    let kind: Kind
    @Environment(\.bkPalette) private var palette
    @State private var quote: LoungeMarketQuote?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: kind == .kospi ? "chart.line.uptrend.xyaxis" : "scalemass").accessibilityHidden(true)
                Text(kind == .kospi ? "코스피" : "금 현물").font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                Text(kind == .kospi ? "종합지수" : "USD/트로이온스").font(.caption2).foregroundColor(palette.mutedColor)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if kind == .kospi {
                LoungeKospiTicker(dark: palette.isDark)
                    .frame(height: 72)
                Text("TradingView · 지연 시세").font(.caption2).foregroundColor(palette.mutedColor)
            } else {
                if let quote {
                    Text(quote.value.formatted(.number.precision(.fractionLength(2))))
                        .font(.system(size: 20, weight: .semibold)).monospacedDigit()
                    Text(quote.asOf.formatted(date: .numeric, time: .shortened) + " 기준")
                        .font(.caption2)
                    Text(quote.source).font(.caption2).foregroundColor(palette.mutedColor)
                } else {
                    Text(failed ? "시세를 불러올 수 없습니다" : "시세 불러오는 중…").font(.caption)
                }
                if failed {
                    Button("다시 시도") { Task { await refreshGold() } }.controlSize(.small)
                }
            }
        }
        .foregroundColor(palette.textColor)
        .padding(.horizontal, 10).padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .task {
            guard kind == .gold else { return }
            while !Task.isCancelled {
                await refreshGold()
                try? await Task.sleep(nanoseconds: 300_000_000_000)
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
}

/// TradingView의 공개 임베드가 시세와 출처를 직접 표시한다. 앱에서 피드 값을 꺼내거나 저장하지 않는다.
private struct LoungeKospiTicker: NSViewRepresentable {
    let dark: Bool
    final class Coordinator: NSObject, WKNavigationDelegate {
        var dark: Bool?
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url else { decisionHandler(.cancel); return }
            if url.scheme == "about" { decisionHandler(.allow); return }
            if action.targetFrame?.isMainFrame == false, url.scheme == "https",
               url.host == "widgets.tradingview-widget.com", url.path == "/datafeed/tv.html" {
                decisionHandler(.allow)
                return
            }
            if action.navigationType == .linkActivated, url.scheme == "https",
               let host = url.host, host == "tradingview.com" || host.hasSuffix(".tradingview.com") {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        return web
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard context.coordinator.dark != dark else { return }
        context.coordinator.dark = dark
        view.loadHTMLString("""
            <!DOCTYPE html><html lang="ko"><meta charset="utf-8">
            <style>html,body{margin:0;overflow:hidden;color-scheme:\(dark ? "dark" : "light");font:12px system-ui}
            tv-single-ticker{display:block;width:100%;height:70px}</style>
            <tv-single-ticker symbol="INDEX:KSIC" theme="\(dark ? "dark" : "light")">코스피 시세 불러오는 중…</tv-single-ticker>
            <script type="module" src="https://widgets.tradingview-widget.com/w/kr/tv-single-ticker.js"
            onerror="document.querySelector('tv-single-ticker').textContent='코스피 시세를 불러올 수 없습니다'"></script>
            <script>function fit(){let w=innerWidth,s=Math.min(1,w/232);
            if(s>0){let t=document.querySelector('tv-single-ticker');t.style.width=(w/s)+'px';t.style.transformOrigin='top left';t.style.transform='scale('+s+')';}}
            addEventListener('resize',fit);fit();</script></html>
            """, baseURL: nil)
    }
}
