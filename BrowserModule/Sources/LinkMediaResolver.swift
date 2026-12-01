import Foundation
import WebKit

/// Resolves a watch page URL (such as Beeg watch pages) to a verified HLS media URL
/// using a hidden WKWebView and the existing MediaDiscovery script, without opening
/// any visible window, tab, or candidate panel.
@MainActor
final class LinkMediaResolver: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    struct ResolvedMedia {
        let mediaURL: URL
        let pageURL: URL
        let refererURL: URL?
        let title: String
    }

    private var webView: WKWebView?
    private var ucc: WKUserContentController?
    private var timeoutTask: Task<Void, Never>?
    private var completion: ((Result<ResolvedMedia, Error>) -> Void)?
    private var isFinished = false
    private let pageURL: URL

    enum ResolverError: LocalizedError {
        case scriptUnavailable
        case cancelled
        case timedOut
        case navigationFailed(String)
        case noMediaFound

        var errorDescription: String? {
            switch self {
            case .scriptUnavailable:
                return "미디어 탐색 스크립트를 불러올 수 없습니다."
            case .cancelled:
                return "작업이 취소되었습니다."
            case .timedOut:
                return "페이지에서 영상 주소를 찾는 시간이 초과되었습니다."
            case .navigationFailed(let reason):
                return "페이지를 불러오지 못했습니다: \(reason)"
            case .noMediaFound:
                return "페이지에서 다운로드할 수 있는 영상 주소를 찾지 못했습니다."
            }
        }
    }

    init(pageURL: URL) {
        self.pageURL = pageURL
        super.init()
    }

    func start(dataStore: WKWebsiteDataStore, timeoutSeconds: TimeInterval = 20, completion: @escaping (Result<ResolvedMedia, Error>) -> Void) {
        guard !isFinished else { return }
        self.completion = completion

        guard let scriptSource = MediaDiscovery.scriptSource() else {
            finish(.failure(ResolverError.scriptUnavailable))
            return
        }

        let contentController = WKUserContentController()
        let world = WKContentWorld.world(name: MediaDiscovery.worldName)
        let userScript = WKUserScript(
            source: scriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: world
        )
        contentController.addUserScript(userScript)
        contentController.add(self, contentWorld: world, name: MediaDiscovery.handlerName)
        self.ucc = contentController

        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        config.userContentController = contentController
        config.mediaTypesRequiringUserActionForPlayback = []

        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720), configuration: config)
        view.customUserAgent = SessionManager.userAgent
        view.navigationDelegate = self
        self.webView = view

        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            guard let self = self, !self.isFinished else { return }
            self.finish(.failure(ResolverError.timedOut))
        }

        view.load(URLRequest(url: pageURL))
    }

    func cancel() {
        finish(.failure(ResolverError.cancelled))
    }

    private func finish(_ result: Result<ResolvedMedia, Error>) {
        guard !isFinished else { return }
        isFinished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        ucc?.removeScriptMessageHandler(forName: MediaDiscovery.handlerName, contentWorld: .world(name: MediaDiscovery.worldName))
        ucc?.removeAllUserScripts()
        ucc = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView = nil
        let cb = completion
        completion = nil
        cb?(result)
    }

    static func beegWatchID(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), (scheme == "http" || scheme == "https"),
              let host = url.host?.lowercased(), (host == "beeg.com" || host == "www.beeg.com"),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = comps.percentEncodedPath
        guard let regex = try? NSRegularExpression(pattern: "^/(?:video/)?(-?[0-9]+)/?$"),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let range = Range(match.range(at: 1), in: path) else {
            return nil
        }
        return String(path[range])
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !isFinished,
              message.name == MediaDiscovery.handlerName,
              message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any],
              let items = body["items"] as? [[String: Any]] else {
            return
        }

        let currentPageURL = webView?.url ?? pageURL
        guard let expectedWatchID = Self.beegWatchID(from: pageURL),
              let frameURL = message.frameInfo.request.url,
              Self.beegWatchID(from: frameURL) == expectedWatchID,
              Self.beegWatchID(from: currentPageURL) == expectedWatchID else {
            return
        }
        let pageTitle = (webView?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        for item in items.prefix(MediaDiscovery.maxItemsPerMessage) {
            guard let rawURL = item["url"] as? String,
                  let reportedKind = item["kind"] as? String,
                  let source = item["source"] as? String,
                  let (validatedURL, kind) = MediaDiscovery.validate(rawURL: rawURL, reportedKind: reportedKind, source: source),
                  kind == .hls,
                  validatedURL.scheme?.lowercased() == "https",
                  let mediaHost = validatedURL.host?.lowercased(),
                  (mediaHost == "video.beeg.com" || mediaHost.hasSuffix(".video.beeg.com")) else {
                continue
            }

            let itemTitle = (item["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedTitle = (itemTitle?.isEmpty == false ? itemTitle : nil) ?? pageTitle
            let resolved = ResolvedMedia(
                mediaURL: validatedURL,
                pageURL: currentPageURL,
                refererURL: frameURL,
                title: resolvedTitle
            )
            finish(.success(resolved))
            return
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !isFinished else { return }
        let js = """
        (function() {
            var videos = document.querySelectorAll('video');
            for (var i = 0; i < videos.length; i++) {
                videos[i].muted = true;
                try { var p = videos[i].play(); if (p && p.catch) p.catch(function(){}); } catch (e) {}
            }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !isFinished else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        finish(.failure(ResolverError.navigationFailed(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !isFinished else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        finish(.failure(ResolverError.navigationFailed(error.localizedDescription)))
    }
}
