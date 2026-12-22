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
          out.videos.push({ i: i, srcs: srcs, paused: !!v.paused, t: v.currentTime || 0, d: (isFinite(v.duration) ? v.duration : -1), w: v.videoWidth || 0, h: v.videoHeight || 0, rs: v.readyState | 0,
                            loop: !!v.loop, muted: !!v.muted, controls: !!v.controls });
        }
        try { performance.getEntriesByType('resource').forEach(function (e) { if (out.res.length < 400) out.res.push(e.name); }); } catch (e) {}
        if (window.__htdMax) { out.hooks = window.__htdMax.urls.slice(-300); out.eme = !!window.__htdMax.eme; }
        try {
          var dm = document.querySelector('meta[property="video:duration"],meta[property="og:video:duration"],meta[itemprop="duration"]');
          if (dm && dm.content) out.announced = String(dm.content).slice(0, 40);
          if (!out.announced) {
            var ld = document.querySelectorAll('script[type="application/ld+json"]');
            for (var k = 0; k < ld.length && k < 6 && !out.announced; k++) {
              var m = /"duration"\s*:\s*"?([^",}\s]{1,40})/.exec(ld[k].textContent || '');
              if (m) out.announced = m[1];
            }
          }
        } catch (e) {}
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
        /// Length (seconds) the page's own <video> element reported for this address once its metadata loaded; nil = never reported.
        var duration: Double? = nil
        /// Seen on a <video> element (the page's players), and which one (page order).
        var fromElement = false
        var player: Int? = nil
        /// A muted, looping <video> without controls: a card/hover preview of another post, never the page's own video.
        var preview = false
        /// Some real (non-preview) player or official reference used this address.
        var notPreview = false
        /// Order in which the address was first seen (a player that switches source shows the later one later).
        var order = 0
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
        // The page announced a whole-video length and this file is clearly shorter: it is a preview or lead-in, not the video.
        if let a = pageAnnouncedDuration, a >= announcedMin, let d = probe.duration, d < a * 0.95 {
            throw TXFailure.incomplete("받은 영상 길이(\(clock(d)))가 페이지가 알린 영상 길이(\(clock(a)))보다 짧아 본편이 아닌 영상으로 보고 저장하지 않았습니다.")
        }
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
        var found: [String: Candidate] = [:]
        var announced: Double? = nil
        var lastNew = Date()
        var played = false
        var nextOrder = 0
        let started = Date()
        var leadInOnly: String? = nil
        var deadline = Date().addingTimeInterval(o.observeSeconds)
        while Date() < deadline {
            try TXCancel.check()
            if let f = observer.failure { throw f }
            if !played { _ = evaluate(web, playScript); played = true }
            let rawProbe = evaluate(web, probeScript)
            TXEmit.log("probe: " + String((rawProbe ?? "nil").prefix(600)))
            if let raw = rawProbe, let probe = parseProbe(raw, base: pageURL) {
                if probe.eme { throw TXFailure.protected("DRM 키를 요구하는 재생 페이지라 받지 않습니다.") }
                if let a = probe.announced, a != announced { announced = a }
                for c in probe.candidates {
                    let key = c.kind.rawValue + "|" + c.url.absoluteString
                    if var old = found[key] {
                        let before = old
                        old.weight = max(old.weight, c.weight)
                        old.height = old.height ?? c.height
                        if let d = c.duration { old.duration = d }
                        if c.fromElement { old.fromElement = true; old.player = old.player ?? c.player }
                        if c.notPreview { old.notPreview = true; old.preview = false }
                        else if c.preview && !old.notPreview { old.preview = true }
                        if old != before { found[key] = old; lastNew = Date() }
                    } else {
                        var n = c
                        n.order = nextOrder; nextOrder += 1
                        found[key] = n; lastNew = Date()
                    }
                }
            }
            // Settled: a usable video was chosen and nothing new appeared for a while. A lead-in that the page announces
            // as shorter than its video keeps the observation going until the player switches (or the time is over).
            let picked = select(Array(found.values), announced: announced, maxHeight: o.maxHeight)
            leadInOnly = picked.leadIn
            // Only a lead-in is playing: give the player time to switch to the video (a lead-in is at most 90 s).
            if picked.best == nil, picked.leadIn != nil { deadline = max(deadline, started.addingTimeInterval(45)) }
            // A player address whose length is not reported yet is not judged yet (its metadata may still be loading).
            let judged = picked.best.map { !$0.fromElement || $0.duration != nil || Date().timeIntervalSince(started) > 8 } ?? false
            if judged, Date().timeIntervalSince(lastNew) > 2.0 { break }
            try spin(until: { false }, timeout: 0.5)
        }
        let picked = select(Array(found.values), announced: announced, maxHeight: o.maxHeight)
        guard let best = picked.best else {
            if let why = picked.leadIn ?? leadInOnly { throw TXFailure.noFormats(why) }
            throw TXFailure.noFormats("페이지가 재생에 쓰는 영상 주소를 찾지 못했습니다.")
        }
        pageAnnouncedDuration = announced
        TXEmit.log("choice: kind=\(best.kind.rawValue) weight=\(best.weight) duration=\(best.duration.map { String(Int($0)) } ?? "-") announced=\(announced.map { String(Int($0)) } ?? "-") candidates=\(found.count) previews=\(found.values.filter { $0.preview }.count)")
        return (best, pageURL)
    }

    /// The length the page announced for its video (standard metadata), kept for the finished file's length check.
    static var pageAnnouncedDuration: Double? = nil

    struct Probe { var candidates: [Candidate]; var eme: Bool; var announced: Double? }

    /// Words that only HINT a card/hover preview when they are whole tokens of the address PATH (never host or query, and
    /// never a reason to drop the address): a real player of the page (`notPreview`) always overrides the hint, and the
    /// length rules below decide the rest. A main video is never excluded by a word in its address.
    private static let previewHintTokens: Set<String> = ["preview", "sample", "trailer", "teaser", "thumb"]
    private static func pathHintsPreview(_ u: URL) -> Bool {
        u.path.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { previewHintTokens.contains(String($0)) }
    }

    static func classify(_ raw: String, base: URL, weight: Int) -> Candidate? {
        guard !raw.hasPrefix("blob:"), !raw.hasPrefix("data:"), let u = URL(string: raw, relativeTo: base)?.absoluteURL,
              let s = u.scheme?.lowercased(), s == "http" || s == "https", u.user == nil else { return nil }
        let ext = u.pathExtension.lowercased()
        let hint = pathHintsPreview(u)
        if ext == "m3u8" { var c = Candidate(url: u, kind: .hls, weight: weight, height: TXHTML.heightHint(u.lastPathComponent)); c.preview = hint; return c }
        if ["mp4", "m4v", "webm", "mov"].contains(ext) { var c = Candidate(url: u, kind: .file, weight: weight, height: TXHTML.heightHint(u.lastPathComponent)); c.preview = hint; return c }
        return nil
    }

    /// "PT1H2M3S", "3723", "1:02:03" -> seconds (same forms the app's page script reads); nil when not a usable length.
    static func parseDuration(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty, s.count <= 40 else { return nil }
        var n = 0.0
        if let m = s.range(of: #"^P(?:\d+Y)?(?:\d+M)?(?:\d+D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$"#, options: [.regularExpression, .caseInsensitive]),
           m == s.startIndex..<s.endIndex, s.uppercased().contains(where: { "HMS".contains($0) }) {
            func part(_ suffix: Character) -> Double {
                guard let t = s.uppercased().firstIndex(of: "T") else { return 0 }
                let body = s.uppercased()[s.uppercased().index(after: t)...]
                var num = ""
                for ch in body { if ch == suffix { return Double(num) ?? 0 }; num = (ch.isNumber || ch == ".") ? num + String(ch) : "" }
                return 0
            }
            n = part("H") * 3600 + part("M") * 60 + part("S")
        } else if let v = Double(s) {
            n = v
        } else {
            let p = s.split(separator: ":").map { Double($0) }
            guard p.count >= 2, p.count <= 3, !p.contains(where: { $0 == nil }) else { return nil }
            n = p.count == 3 ? p[0]! * 3600 + p[1]! * 60 + p[2]! : p[0]! * 60 + p[1]!
        }
        return n.isFinite && n > 0 && n < 1_000_000 ? n : nil
    }

    static func parseProbe(_ raw: String, base: URL) -> Probe? {
        guard !raw.isEmpty, raw.utf8.count < 400_000, let d = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        var out: [Candidate] = []
        for v in obj["videos"] as? [[String: Any]] ?? [] {
            let playing = ((v["t"] as? NSNumber)?.doubleValue ?? 0) > 0
            let height = (v["h"] as? NSNumber)?.intValue
            let length = (v["d"] as? NSNumber)?.doubleValue
            let loops = (v["loop"] as? Bool) ?? false, muted = (v["muted"] as? Bool) ?? false, controls = (v["controls"] as? Bool) ?? false
            let isPreview = loops && muted && !controls
            let player = (v["i"] as? NSNumber)?.intValue
            // The length belongs to the address the element is on NOW (its last address), not to earlier ones.
            let srcs = v["srcs"] as? [String] ?? []
            for (k, s) in srcs.enumerated() {
                if var c = classify(s, base: base, weight: playing ? 90 : 70) {
                    c.height = c.height ?? ((height ?? 0) > 0 ? height : nil)
                    c.fromElement = true; c.player = player
                    c.preview = isPreview; c.notPreview = !isPreview
                    if k == 0, let l = length, l > 0 { c.duration = l }
                    out.append(c)
                }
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
        return Probe(candidates: out, eme: (obj["eme"] as? Bool) ?? false, announced: parseDuration(obj["announced"] as? String))
    }

    // MARK: Selection (same content rules as the app's candidate list: they read only what the page reports about its
    // own players and never an address, a host or a site name)

    static let leadInMax = 90.0, announcedMin = 120.0, announcedMinForLeadIn = 300.0
    private static func matches(_ d: Double, announced: Double) -> Bool { abs(d - announced) <= max(5, announced * 0.03) }
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// `best`: the address to take; nil with `leadIn` = only a lead-in is known so far (wait for the player to switch).
    static func select(_ all: [Candidate], announced: Double?, maxHeight: Int?) -> (best: Candidate?, leadIn: String?) {
        var list = all
        // P: card/hover previews are never the page's video; kept only when nothing else exists (alone it stays listed).
        let real = list.filter { !$0.preview || $0.notPreview }
        if !real.isEmpty { list = real }
        let announcedOK = announced.flatMap { $0 >= announcedMin ? $0 : nil }
        // R1: one player reported several addresses with known lengths: the far shorter ones were its lead-in.
        var hidden = Set<String>()
        func key(_ c: Candidate) -> String { c.kind.rawValue + "|" + c.url.absoluteString }
        var groups: [Int: [Candidate]] = [:]
        for c in list where c.fromElement { if let p = c.player { groups[p, default: []].append(c) } }
        for (_, g) in groups where g.count > 1 {
            let known = g.filter { ($0.duration ?? 0) > 0 }
            guard let longest = known.max(by: { ($0.duration ?? 0) < ($1.duration ?? 0) }), let ld = longest.duration, ld >= announcedMin else { continue }
            for c in known where c.url != longest.url { if let d = c.duration, d <= leadInMax, d < ld * 0.25 { hidden.insert(key(c)) } }
        }
        // R2: an address matching the announced length exists: far shorter players are previews or other clips.
        if let a = announcedOK {
            let remaining = list.filter { $0.fromElement && !hidden.contains(key($0)) }
            if remaining.contains(where: { $0.duration.map { matches($0, announced: a) } ?? false }) {
                for c in remaining { if let d = c.duration, d > 0, !matches(d, announced: a), d < a * 0.5 { hidden.insert(key(c)) } }
            }
        }
        list = list.filter { !hidden.contains(key($0)) }
        // R3: the page announces a long video and the only known players are tiny lead-ins (the switch has not happened yet).
        var leadIn: String? = nil
        if let a = announcedOK, a >= announcedMinForLeadIn {
            let anyMatch = list.contains { $0.fromElement && ($0.duration.map { matches($0, announced: a) } ?? false) }
            if !anyMatch {
                var blocked = Set<String>()
                var shortest: Double? = nil
                for c in list where c.fromElement { if let d = c.duration, d > 0, d <= leadInMax, d * 10 <= a { blocked.insert(key(c)); shortest = shortest.map { min($0, d) } ?? d } }
                if !blocked.isEmpty {
                    list = list.filter { !blocked.contains(key($0)) }
                    leadIn = "페이지가 알린 영상 길이(\(clock(a)))보다 훨씬 짧은 영상(\(clock(shortest ?? 0)))만 재생되어 소개·예고로 보고 받지 않았습니다. 본편으로 바뀐 뒤에 다시 시도해 주세요."
                }
            }
        }
        return (rank(list, maxHeight: maxHeight), leadIn)
    }

    /// Prefer what the page's own playing element used, then what its scripts requested, then declared metadata. At the same
    /// weight a longer known length wins, a plain file wins over a playlist, and the address shown later wins (a player that
    /// switched source shows the real video after its lead-in). Segment-like playlists (media playlists) lose to masters.
    static func rank(_ list: [Candidate], maxHeight: Int?) -> Candidate? {
        func score(_ c: Candidate) -> (Int, Double, Int, Int, Int) {
            var h = c.height ?? 0
            if let cap = maxHeight, h > cap { h = -h }
            let masterBonus = c.kind == .hls && (c.url.lastPathComponent.contains("master") || c.url.lastPathComponent.contains("index")) ? 1 : 0
            return (c.weight, c.duration ?? 0, c.kind == .file ? 2 : masterBonus, h, c.order)
        }
        return list.sorted { score($0) > score($1) }.first
    }
}
