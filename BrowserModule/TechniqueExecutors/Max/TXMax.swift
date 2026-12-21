import Foundation
import AppKit
import WebKit

// htd-tech-max
// Technique: "load the page like a player would -> watch what the player and the page actually request -> take the media
// address the page itself used -> transfer it with the page as referer".
// An offscreen, non-persistent WKWebView (no cookies, no stored logins) loads the address. A document-start hook records the
// media addresses the page's own scripts ask for (fetch / XHR / media element sources); after load the live DOM is read
// (<video>/<source> state, resource timing, Open Graph tags) and a single standard muted playback is started when the page
// has exactly one <video>. The one address the page used is then moved: a plain file as one streamed request, an HLS
// playlist fragment by fragment in playback order. Pages that ask for DRM key systems are refused.

@main
struct MaxTech: TXTechnique {
    static let id = "max"
    static let summary = "offscreen browser page observation (DOM + player requests), then transfer of the address the page used"
    static let accepts = ["page whose player loads a plain video file or an HLS playlist", "direct media address"]
    static func main() { TXMain.start(MaxTech.self) }

    static let hookScript = #"""
    (function () {
      if (window.__htdMax) return;
      var S = { urls: [], eme: false };
      window.__htdMax = S;
      function note(u, t) { try { if (!u || typeof u !== 'string') return; S.urls.push([new URL(u, location.href).href, t || '']); if (S.urls.length > 400) S.urls.shift(); } catch (e) {} }
      var of = window.fetch;
      if (of) { window.fetch = function (i, n) { try { note(typeof i === 'string' ? i : (i && i.url), 'fetch'); } catch (e) {} return of.apply(this, arguments); }; }
      var ox = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (m, u) { try { note(String(u), 'xhr'); } catch (e) {} return ox.apply(this, arguments); };
      try {
        var d = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (d && d.set) Object.defineProperty(HTMLMediaElement.prototype, 'src', { get: d.get, configurable: true,
          set: function (v) { try { note(String(v), 'src'); } catch (e) {} return d.set.call(this, v); } });
      } catch (e) {}
      try {
        if (navigator.requestMediaKeySystemAccess) {
          var r = navigator.requestMediaKeySystemAccess.bind(navigator);
          navigator.requestMediaKeySystemAccess = function () { S.eme = true; return r.apply(navigator, arguments); };
        }
      } catch (e) {}
    })();
    """#

    static let probeScript = #"""
    (function () {
      try {
        var out = { videos: [], res: [], hooks: [], meta: [], eme: false, title: document.title || '' };
        var vs = document.querySelectorAll('video,audio');
        for (var i = 0; i < vs.length && i < 16; i++) {
          var v = vs[i], srcs = [];
          if (v.currentSrc) srcs.push(v.currentSrc);
          if (v.getAttribute('src')) srcs.push(v.src);
          v.querySelectorAll('source').forEach(function (s) { if (s.src) srcs.push(s.src); });
          out.videos.push({ srcs: srcs, paused: !!v.paused, t: v.currentTime || 0, d: (isFinite(v.duration) ? v.duration : -1), w: v.videoWidth || 0, h: v.videoHeight || 0, rs: v.readyState | 0 });
        }
        try { performance.getEntriesByType('resource').forEach(function (e) { if (out.res.length < 400) out.res.push(e.name); }); } catch (e) {}
        if (window.__htdMax) { out.hooks = window.__htdMax.urls.slice(-300); out.eme = !!window.__htdMax.eme; }
        document.querySelectorAll('meta[property="og:video"],meta[property="og:video:url"],meta[property="og:video:secure_url"],meta[name="twitter:player:stream"]').forEach(function (m) { if (m.content) out.meta.push(m.content); });
        return JSON.stringify(out);
      } catch (e) { return ''; }
    })();
    """#

    static let playScript = #"""
    (function () {
      var vs = document.querySelectorAll('video');
      if (vs.length !== 1) return;
      try { vs[0].muted = true; var p = vs[0].play(); if (p && p.catch) p.catch(function () {}); } catch (e) {}
    })();
    """#

    struct Candidate: Hashable {
        enum Kind: String { case file, hls }
        var url: URL
        var kind: Kind
        var weight: Int          // higher = more trustworthy (element in use > request > meta)
        var height: Int?
    }

    // MARK: Observer

    final class Observer: NSObject, WKNavigationDelegate, WKUIDelegate {
        var finished = false
        var failure: TXFailure?
        var directMedia = false
        var finalURL: URL?

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let u = navigationAction.request.url, let s = u.scheme?.lowercased(), s == "http" || s == "https" || s == "about" else {
                decisionHandler(.cancel); return
            }
            if let host = u.host, let name = TXSafety.protectedTargetName(host: host) {
                failure = TXFailure.protected("보호된 서비스(\(name))의 영상은 이 방식으로 받지 않습니다.")
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                     decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if navigationResponse.isForMainFrame, let r = navigationResponse.response as? HTTPURLResponse {
                if r.statusCode >= 400 { failure = TXHTTP.mapStatus(r.statusCode); decisionHandler(.cancel); return }
                let mime = (r.mimeType ?? "").lowercased()
                if mime.hasPrefix("video/") || mime.hasPrefix("audio/") {
                    directMedia = true; finalURL = r.url
                    decisionHandler(.cancel); finished = true; return
                }
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { record(error) }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { record(error) }
        private func record(_ error: Error) {
            if directMedia || failure != nil { return }
            if (error as NSError).code == NSURLErrorCancelled && (error as NSError).domain == NSURLErrorDomain { return }
            failure = TXHTTP.map(error)
            finished = true
        }

        func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                     completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            // Server trust is evaluated by the system as usual; password/credential requests are never answered.
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                failure = TXFailure.auth("로그인이 필요한 주소입니다.")
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        // No popups, no dialogs, no media capture, no downloads.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping () -> Void) { completionHandler() }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (Bool) -> Void) { completionHandler(false) }
        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (String?) -> Void) { completionHandler(nil) }
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
                     type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) { decisionHandler(.deny) }
    }

    static func spin(until done: () -> Bool, timeout: TimeInterval) throws {
        let end = Date().addingTimeInterval(timeout)
        while !done() && Date() < end {
            if TXCancel.requested { throw TXFailure.cancelled() }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if TXCancel.requested { throw TXFailure.cancelled() }
    }

    static func evaluate(_ web: WKWebView, _ js: String) -> String? {
        var result: String?
        var done = false
        web.evaluateJavaScript(js) { v, _ in result = v as? String; done = true }
        try? spin(until: { done }, timeout: 8)
        return result
    }

    // MARK: Run

    static func run(_ o: TXOptions) throws {
        let input = try TXSafety.validateInput(o.url)
        let tools = try TXMedia.requireTools(o.toolsDir)
        try TXFiles.ensureDirectory(o.outDir)
        guard !o.audioOnly else { throw TXFailure.unsupported("음원만 받는 일은 이 방식이 맡지 않습니다.") }

        var pageReferer: String? = o.referer
        var chosen: Candidate
        if TXSafety.isHLSPath(input) {
            chosen = Candidate(url: input, kind: .hls, weight: 100, height: nil)
        } else if TXSafety.looksLikeMediaPath(input) {
            chosen = Candidate(url: input, kind: .file, weight: 100, height: nil)
        } else {
            TXEmit.progress(phase: "analyzing", percent: 0, message: "페이지를 열고 재생되는 영상을 살펴보는 중입니다...")
            let (c, page) = try observePage(input, options: o)
            chosen = c
            pageReferer = page.absoluteString
        }
        TXEmit.progress(phase: "analyzing", percent: 2, message: "페이지가 사용한 영상 주소를 찾았습니다. 전송을 시작합니다...")

        var headers: [String: String] = [:]
        if let r = pageReferer { headers["Referer"] = r }
        if let r = pageReferer, let u = URL(string: r), let s = u.scheme, let h = u.host {
            headers["Origin"] = "\(s)://\(h)" + (u.port.map { ":\($0)" } ?? "")
        }

        switch chosen.kind {
        case .hls:
            // Fragments in playback order, one at a time (as a player would buffer them).
            try TXHLSJob.run(url: chosen.url, o: o, tools: tools, headers: headers, workers: 1, adaptive: false, technique: id, label: "재생 순서 조각")
        case .file:
            try downloadFile(chosen.url, options: o, headers: headers, tools: tools)
        }
    }

    static func downloadFile(_ url: URL, options o: TXOptions, headers: [String: String], tools: (ffmpeg: String, ffprobe: String)) throws {
        let part = (o.outDir as NSString).appendingPathComponent(".max-transfer.part")
        try? FileManager.default.removeItem(atPath: part)
        var moved = false
        defer { if !moved { try? FileManager.default.removeItem(atPath: part) } }
        let started = Date()
        var h = headers
        h["Accept"] = "video/*,*/*;q=0.8"
        let r = try TXHTTP.shared.download(url, to: part, headers: h) { got in
            let el = max(0.001, Date().timeIntervalSince(started))
            TXEmit.progress(phase: "downloading", percent: nil, downloaded: got, speed: Double(got) / el, message: "영상 파일을 받는 중...")
        }
        let ctype = (r.headers["content-type"] ?? "").lowercased()
        if ctype.contains("text/html") || ctype.contains("json") { throw TXFailure.unsupported("파일 대신 문서가 내려왔습니다.") }
        if let len = r.headers["content-length"], let want = Int64(len), r.status == 200, want != r.bytes {
            throw TXFailure.incomplete("받은 크기가 서버가 알린 크기와 달라 완성하지 못했습니다.")
        }
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()
        let base = TXFiles.baseName(options: o, url: url)
        var finalPath = TXFiles.uniquePath(dir: o.outDir, base: base, ext: ext)
        try FileManager.default.moveItem(atPath: part, toPath: finalPath)
        moved = true
        var verifiedOK = false
        defer { if !verifiedOK { try? FileManager.default.removeItem(atPath: finalPath) } }
        if !["mp4", "m4v", "mov"].contains(ext) {
            TXEmit.progress(phase: "converting", percent: 98, message: "MP4로 정리하는 중입니다...")
            let mp4 = TXFiles.uniquePath(dir: o.outDir, base: base, ext: "mp4")
            if (try? TXMedia.remuxToMP4(inputs: [finalPath], dst: mp4, tools: tools, totalDuration: nil)) != nil {
                try? FileManager.default.removeItem(atPath: finalPath)
                finalPath = mp4
            }
        }
        TXEmit.progress(phase: "verifying", percent: 99, message: "받은 파일을 확인하는 중입니다...")
        let probe = try TXMedia.verify(path: finalPath, workDir: o.outDir, audioOnly: false, tools: tools)
        try TXMedia.emitVerified(path: finalPath, probe: probe, completeness: "max streamed file complete (\(r.bytes) bytes)", technique: id)
        verifiedOK = true
    }

    // MARK: Page observation

    static func observePage(_ url: URL, options o: TXOptions) throws -> (Candidate, URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore.nonPersistent()
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: hookScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController = ucc

        let frame = NSRect(x: -20000, y: -20000, width: 1280, height: 720)
        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.level = .normal
        win.alphaValue = 0.0
        win.ignoresMouseEvents = true
        let web = WKWebView(frame: NSRect(origin: .zero, size: frame.size), configuration: cfg)
        web.customUserAgent = TXHTTPDefaults.userAgent
        let observer = Observer()
        web.navigationDelegate = observer
        web.uiDelegate = observer
        win.contentView = web
        win.orderBack(nil)
        defer { web.stopLoading(); web.navigationDelegate = nil; web.uiDelegate = nil; win.orderOut(nil); win.close() }
        TXCancel.onCancel { DispatchQueue.main.async { web.stopLoading() } }

        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30))
        try spin(until: { observer.finished || observer.failure != nil }, timeout: 40)
        if let f = observer.failure { throw f }
        if observer.directMedia, let u = observer.finalURL {
            return (Candidate(url: u, kind: TXSafety.isHLSPath(u) ? .hls : .file, weight: 100, height: nil), url)
        }
        guard observer.finished else { throw TXFailure.timeout("페이지를 여는 시간이 초과되었습니다.") }
        TXEmit.progress(phase: "analyzing", percent: 1, message: "재생되는 영상 주소를 찾는 중입니다...")

        let pageURL = web.url ?? url
        var found: [Candidate: Bool] = [:]
        var lastNew = Date()
        var played = false
        let deadline = Date().addingTimeInterval(o.observeSeconds)
        while Date() < deadline {
            try TXCancel.check()
            if let f = observer.failure { throw f }
            if !played { _ = evaluate(web, playScript); played = true }
            let rawProbe = evaluate(web, probeScript)
            TXEmit.log("probe: " + String((rawProbe ?? "nil").prefix(600)))
            if let raw = rawProbe, let probe = parseProbe(raw, base: pageURL) {
                if probe.eme { throw TXFailure.protected("DRM 키를 요구하는 재생 페이지라 받지 않습니다.") }
                for c in probe.candidates where found[c] == nil { found[c] = true; lastNew = Date() }
            }
            // Settled: something usable was seen and nothing new appeared for a while.
            if !found.isEmpty, Date().timeIntervalSince(lastNew) > 2.0 { break }
            try spin(until: { false }, timeout: 0.5)
        }
        let list = Array(found.keys)
        guard let best = choose(list, maxHeight: o.maxHeight) else {
            throw TXFailure.noFormats("페이지가 재생에 쓰는 영상 주소를 찾지 못했습니다.")
        }
        return (best, pageURL)
    }

    struct Probe { var candidates: [Candidate]; var eme: Bool }

    private static let previewMarkers = ["preview", "sample", "trailer", "teaser", "thumb"]

    static func classify(_ raw: String, base: URL, weight: Int) -> Candidate? {
        guard !raw.hasPrefix("blob:"), !raw.hasPrefix("data:"), let u = URL(string: raw, relativeTo: base)?.absoluteURL,
              let s = u.scheme?.lowercased(), s == "http" || s == "https", u.user == nil else { return nil }
        let lower = u.absoluteString.lowercased()
        if previewMarkers.contains(where: { lower.contains($0) }) { return nil }
        let ext = u.pathExtension.lowercased()
        if ext == "m3u8" { return Candidate(url: u, kind: .hls, weight: weight, height: TXHTML.heightHint(u.lastPathComponent)) }
        if ["mp4", "m4v", "webm", "mov"].contains(ext) { return Candidate(url: u, kind: .file, weight: weight, height: TXHTML.heightHint(u.lastPathComponent)) }
        return nil
    }

    static func parseProbe(_ raw: String, base: URL) -> Probe? {
        guard !raw.isEmpty, raw.utf8.count < 400_000, let d = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        var out: [Candidate] = []
        for v in obj["videos"] as? [[String: Any]] ?? [] {
            let playing = ((v["t"] as? NSNumber)?.doubleValue ?? 0) > 0
            let height = (v["h"] as? NSNumber)?.intValue
            for s in v["srcs"] as? [String] ?? [] {
                if var c = classify(s, base: base, weight: playing ? 90 : 70) { c.height = c.height ?? ((height ?? 0) > 0 ? height : nil); out.append(c) }
            }
        }
        for e in obj["hooks"] as? [[Any]] ?? [] {
            if let s = e.first as? String, let c = classify(s, base: base, weight: 60) { out.append(c) }
        }
        for s in obj["res"] as? [String] ?? [] {
            if let c = classify(s, base: base, weight: 50) { out.append(c) }
        }
        for s in obj["meta"] as? [String] ?? [] {
            if let c = classify(s, base: base, weight: 30) { out.append(c) }
        }
        return Probe(candidates: out, eme: (obj["eme"] as? Bool) ?? false)
    }

    /// Prefer what the page's own playing element used, then what its scripts requested, then declared metadata.
    /// A plain file wins over a playlist at the same weight; segment-like playlists (media playlists) lose to masters.
    static func choose(_ list: [Candidate], maxHeight: Int?) -> Candidate? {
        func rank(_ c: Candidate) -> (Int, Int, Int) {
            var h = c.height ?? 0
            if let cap = maxHeight, h > cap { h = -h }
            let masterBonus = c.kind == .hls && (c.url.lastPathComponent.contains("master") || c.url.lastPathComponent.contains("index")) ? 1 : 0
            return (c.weight, c.kind == .file ? 2 : masterBonus, h)
        }
        return list.sorted { rank($0) > rank($1) }.first
    }
}
