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
    private var probeTask: Task<Void, Never>?

    /// `.dedicated`: the existing page-specific discovery (Beeg / av19c frame messages), unchanged.
    /// `.primaryPlaying`: second MAX-style path for the same page: the single explicit playing main video only.
    enum Mode { case dedicated, primaryPlaying }
    private let mode: Mode

    enum ResolverError: LocalizedError {
        case scriptUnavailable
        case cancelled
        case timedOut
        case navigationFailed(String)
        case noMediaFound
        case pageChanged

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
            case .pageChanged:
                return "요청한 페이지가 아닌 다른 페이지로 이동되어 탐색을 중단했습니다."
            }
        }
    }

    init(pageURL: URL, mode: Mode = .dedicated) {
        self.pageURL = pageURL
        self.mode = mode
        super.init()
    }

    func start(dataStore: WKWebsiteDataStore, timeoutSeconds: TimeInterval = 20, completion: @escaping (Result<ResolvedMedia, Error>) -> Void) {
        guard !isFinished else { return }
        self.completion = completion

        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        if mode == .dedicated {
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
            config.userContentController = contentController
        }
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
        probeTask?.cancel()
        probeTask = nil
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

    nonisolated static func av19cKoreaID(from url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased(), (host == "av19c.com" || host == "www.av19c.com"),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.user == nil, comps.password == nil,
              (comps.port == nil || comps.port == 443) else {
            return nil
        }
        let path = comps.percentEncodedPath
        guard let regex = try? NSRegularExpression(pattern: "^/korea/([0-9]+)/?$"),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let range = Range(match.range(at: 1), in: path) else {
            return nil
        }
        return String(path[range])
    }

    nonisolated static func fc2ContentID(from url: URL) -> String? {
        guard isExactHttpsHost(url, host: "video.fc2.com"),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = comps.percentEncodedPath
        guard let regex = try? NSRegularExpression(pattern: "^/a/content/([A-Za-z0-9_-]{4,64})/?$"),
              let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
              let range = Range(match.range(at: 1), in: path) else {
            return nil
        }
        return String(path[range])
    }

    /// True while the hidden view is still on the exact page that was asked for (same kind, same id).
    private func isRequestedPage(_ url: URL) -> Bool {
        if let id = Self.av19cKoreaID(from: pageURL) { return Self.av19cKoreaID(from: url) == id }
        if let id = Self.fc2ContentID(from: pageURL) { return Self.fc2ContentID(from: url) == id }
        return false
    }

    private func startPrimaryProbing() {
        guard mode == .primaryPlaying, probeTask == nil else { return }
        probeTask = Task { @MainActor [weak self] in
            var previous: String?
            for _ in 0..<30 {
                if Task.isCancelled { return }
                guard let self = self, !self.isFinished, let view = self.webView else { return }
                if let current = view.url, !self.isRequestedPage(current) {
                    StrategyTrace.emit(.maxPrimaryNone)
                    self.finish(.failure(ResolverError.pageChanged))
                    return
                }
                let raw: String? = await withCheckedContinuation { cont in
                    view.evaluateJavaScript(PrimaryPlayingVideoSelector.probeScript) { result, _ in
                        cont.resume(returning: result as? String)
                    }
                }
                if Task.isCancelled || self.isFinished { return }
                if let probe = PrimaryPlayingVideoSelector.parse(raw),
                   let media = PrimaryPlayingVideoSelector.select(probe) {
                    // Same single answer on two consecutive looks = stable playback, not a transient preview/ad.
                    if previous == media.absoluteString {
                        let current = view.url ?? self.pageURL
                        let title = (view.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        StrategyTrace.emit(.maxPrimaryFound)
                        self.finish(.success(ResolvedMedia(mediaURL: media, pageURL: current, refererURL: nil, title: title)))
                        return
                    }
                    previous = media.absoluteString
                } else {
                    previous = nil
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let self = self, !self.isFinished else { return }
            StrategyTrace.emit(.maxPrimaryNone)
            self.finish(.failure(ResolverError.noMediaFound))
        }
    }

    nonisolated private static func isExactHttpsHost(_ url: URL, host expectedHost: String) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https",
              let host = url.host?.lowercased(), host == expectedHost,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.user == nil, comps.password == nil,
              (comps.port == nil || comps.port == 443) else {
            return false
        }
        return true
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !isFinished,
              message.name == MediaDiscovery.handlerName,
              let body = message.body as? [String: Any],
              let items = body["items"] as? [[String: Any]],
              let frameURL = message.frameInfo.request.url else {
            return
        }

        let currentPageURL = webView?.url ?? pageURL
        let isBeeg: Bool
        if let expectedWatchID = Self.beegWatchID(from: pageURL) {
            guard message.frameInfo.isMainFrame,
                  Self.beegWatchID(from: frameURL) == expectedWatchID,
                  Self.beegWatchID(from: currentPageURL) == expectedWatchID else {
                return
            }
            isBeeg = true
        } else if let expectedKoreaID = Self.av19cKoreaID(from: pageURL) {
            guard !message.frameInfo.isMainFrame,
                  Self.av19cKoreaID(from: currentPageURL) == expectedKoreaID,
                  Self.isExactHttpsHost(frameURL, host: "p.nnvivi.site") else {
                return
            }
            isBeeg = false
        } else {
            return
        }
        let pageTitle = (webView?.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        for item in items.prefix(MediaDiscovery.maxItemsPerMessage) {
            guard let rawURL = item["url"] as? String,
                  let reportedKind = item["kind"] as? String,
                  let source = item["source"] as? String,
                  let (validatedURL, kind) = MediaDiscovery.validate(rawURL: rawURL, reportedKind: reportedKind, source: source),
                  kind == .hls,
                  validatedURL.scheme?.lowercased() == "https" else {
                continue
            }

            if isBeeg {
                guard let mediaHost = validatedURL.host?.lowercased(),
                      (mediaHost == "video.beeg.com" || mediaHost.hasSuffix(".video.beeg.com")) else {
                    continue
                }
            } else {
                guard Self.isExactHttpsHost(validatedURL, host: "k.vdnext.com"),
                      validatedURL.path.lowercased().hasSuffix(".html") else {
                    continue
                }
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
        if mode == .primaryPlaying {
            webView.evaluateJavaScript(PrimaryPlayingVideoSelector.singleVideoPlayScript, completionHandler: nil)
            startPrimaryProbing()
            return
        }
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
