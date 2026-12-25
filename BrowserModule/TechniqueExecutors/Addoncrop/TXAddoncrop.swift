import Foundation

// htd-tech-addoncrop
// Technique: "address in -> normalised address -> static metadata -> format table -> pick -> direct link transfer".
// No browser, no JavaScript, no yt-dlp, no playlists: the address is normalised (tracking parameters dropped), the page's
// own declared media (Open Graph / Twitter player stream / JSON-LD VideoObject / <video><source> / explicit file links) is
// turned into a quality table, one entry is chosen by the requested height, and that single direct file is moved with
// chunked, resumable Range requests (a server that ignores ranges is streamed once).

@main
struct AddoncropTech: TXTechnique {
    static let id = "addoncrop"
    static let summary = "address normalisation + static page metadata format table + chunked range transfer"
    static let accepts = ["direct media file address (mp4/webm/mov/m4v/mkv/m4a/mp3)", "page declaring its media in og:video / JSON-LD / <video>"]
    static func main() { TXMain.start(AddoncropTech.self) }

    struct Entry {
        var url: URL
        var height: Int?
        var mime: String?
        var source: String
    }

    private static let trackingKeys: Set<String> = [
        "fbclid", "gclid", "igshid", "igsh", "si", "feature", "ref", "ref_src", "mc_cid", "mc_eid", "yclid", "msclkid", "_hsenc", "_hsmi", "spm",
    ]

    static func normalize(_ url: URL) -> URL {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.fragment = nil
        if let items = c.queryItems {
            let kept = items.filter { !($0.name.lowercased().hasPrefix("utm_") || trackingKeys.contains($0.name.lowercased())) }
            c.queryItems = kept.isEmpty ? nil : kept
        }
        if let h = c.host { c.host = h.lowercased() }
        return c.url ?? url
    }

    static func run(_ o: TXOptions) throws {
        let input = try TXSafety.validateInput(o.url)
        let address = normalize(input)
        TXEmit.progress(phase: "analyzing", percent: 0, message: "주소를 정리하고 영상 정보를 확인하는 중입니다...")
        let tools = try TXMedia.requireTools(o.toolsDir)
        try TXFiles.ensureDirectory(o.outDir)

        var headers: [String: String] = [:]
        if let r = o.referer { headers["Referer"] = r }

        var pageTitle: String?
        var table: [Entry] = []
        var referer = o.referer

        if TXSafety.isHLSPath(address) || TXSafety.isDASHPath(address) {
            throw TXFailure.unsupported("조각으로 나뉜 스트림 주소라 직접 파일 방식으로는 받을 수 없습니다.")
        }
        if TXSafety.looksLikeMediaPath(address) {
            table = [Entry(url: address, height: TXHTML.heightHint(address.lastPathComponent), mime: nil, source: "address")]
        } else {
            // Probe the first bytes: a file served from an extension-less address is detected by what it is, not by its name.
            var probeHeaders = headers
            probeHeaders["Range"] = "bytes=0-2047"
            let probe = try TXHTTP.shared.get(address, headers: probeHeaders, maxBytes: 2048, allowTruncate: true)
            let ctype = (probe.headers["content-type"] ?? "").lowercased()
            if ctype.hasPrefix("video/") || ctype.hasPrefix("audio/") || mediaMagic(probe.data) {
                table = [Entry(url: probe.finalURL, height: nil, mime: ctype, source: "address")]
            } else if ctype.contains("mpegurl") || ctype.contains("dash+xml") {
                throw TXFailure.unsupported("조각으로 나뉜 스트림 주소라 직접 파일 방식으로는 받을 수 없습니다.")
            } else if ctype.contains("html") || ctype.isEmpty || ctype.contains("xml") || ctype.contains("json") {
                let page = try TXHTTP.shared.get(address, headers: headers, maxBytes: 3 * 1024 * 1024)
                guard let html = String(data: page.data, encoding: .utf8) ?? String(data: page.data, encoding: .isoLatin1) else {
                    throw TXFailure.unsupported("페이지를 읽을 수 없습니다.")
                }
                pageTitle = TXHTML.title(in: html)
                table = try candidates(html: html, base: page.finalURL)
                referer = page.finalURL.absoluteString
            } else {
                throw TXFailure.unsupported("영상 파일이나 영상 정보가 있는 페이지가 아닙니다.")
            }
        }
        guard !table.isEmpty else { throw TXFailure.noFormats("페이지에서 직접 받을 수 있는 영상 파일 정보를 찾지 못했습니다.") }
        if o.audioOnly {
            table = table.filter { ($0.mime ?? "").hasPrefix("audio/") || ["m4a", "mp3", "aac", "ogg", "oga", "wav", "flac"].contains($0.url.pathExtension.lowercased()) }
            guard !table.isEmpty else { throw TXFailure.noFormats("받을 수 있는 음원 파일을 찾지 못했습니다.") }
        }
        let chosen = pick(table, maxHeight: o.maxHeight)
        TXEmit.progress(phase: "analyzing", percent: 1, message: "받을 파일을 정했습니다. 전송을 시작합니다...")

        if let r = referer { headers["Referer"] = r }
        let ext = chosen.url.pathExtension.isEmpty ? extensionForMime(chosen.mime) : chosen.url.pathExtension.lowercased()
        let base = TXFiles.baseName(options: o, url: chosen.url, fallback: TXFiles.safeBase(pageTitle, fallback: "video"))
        let part = (o.outDir as NSString).appendingPathComponent(".addoncrop-transfer.part")
        try? FileManager.default.removeItem(atPath: part)
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(atPath: part) } }
        let total = try transfer(url: chosen.url, to: part, headers: headers)

        var finalPath = TXFiles.uniquePath(dir: o.outDir, base: base, ext: ext)
        try FileManager.default.moveItem(atPath: part, toPath: finalPath)
        succeeded = true
        var verifiedOK = false
        defer { if !verifiedOK { try? FileManager.default.removeItem(atPath: finalPath) } }
        if let t = total, (try? FileManager.default.attributesOfItem(atPath: finalPath)[.size] as? NSNumber)?.int64Value != t {
            throw TXFailure.incomplete("받은 크기가 서버가 알린 크기와 달라 완성하지 못했습니다.")
        }
        // A real MP4 is what the app saves; other containers are copied into MP4 when their streams allow it.
        if !o.audioOnly, !["mp4", "m4v", "mov"].contains(ext) {
            TXEmit.progress(phase: "converting", percent: 98, message: "MP4로 정리하는 중입니다...")
            let mp4 = TXFiles.uniquePath(dir: o.outDir, base: base, ext: "mp4")
            if (try? TXMedia.remuxToMP4(inputs: [finalPath], dst: mp4, tools: tools, totalDuration: nil)) != nil {
                try? FileManager.default.removeItem(atPath: finalPath)
                finalPath = mp4
            }
        }
        TXEmit.progress(phase: "verifying", percent: 99, message: "받은 파일을 확인하는 중입니다...")
        let probe = try TXMedia.verify(path: finalPath, workDir: o.outDir, audioOnly: o.audioOnly, tools: tools)
        try TXMedia.emitVerified(path: finalPath, probe: probe,
                                 completeness: "addoncrop chunked transfer complete" + (total != nil ? " (\(total!) bytes)" : ""),
                                 technique: id)
        verifiedOK = true
    }

    // MARK: Static candidate table

    static func candidates(html: String, base: URL) throws -> [Entry] {
        var out: [Entry] = []
        func add(_ raw: String?, height: Int? = nil, mime: String? = nil, source: String) {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
                  let u = URL(string: raw, relativeTo: base)?.absoluteURL, let s = u.scheme?.lowercased(), s == "http" || s == "https",
                  u.user == nil else { return }
            if TXSafety.isHLSPath(u) || TXSafety.isDASHPath(u) { return }
            let m = (mime ?? "").lowercased()
            let looksMedia = TXSafety.looksLikeMediaPath(u) && u.pathExtension.lowercased() != "ts"
            guard looksMedia || m.hasPrefix("video/") || m.hasPrefix("audio/") else { return }
            if m.contains("html") || m.contains("flash") { return }
            if !out.contains(where: { $0.url == u }) {
                out.append(Entry(url: u, height: height ?? TXHTML.heightHint(u.lastPathComponent), mime: m.isEmpty ? nil : m, source: source))
            }
        }
        let metas = TXHTML.tags(["meta"], in: html)
        func meta(_ keys: [String]) -> [String] {
            metas.filter { t in keys.contains((t.attrs["property"] ?? t.attrs["name"] ?? "").lowercased()) }.compactMap { $0.attrs["content"] }
        }
        let ogType = meta(["og:video:type"]).first
        let ogHeight = meta(["og:video:height"]).first.flatMap { Int($0) }
        for k in ["og:video", "og:video:url", "og:video:secure_url", "twitter:player:stream"] {
            for v in meta([k]) { add(v, height: ogHeight, mime: ogType, source: "meta") }
        }
        for block in TXHTML.jsonLD(in: html) {
            var stack: [Any] = [block]
            while let n = stack.popLast() {
                if let a = n as? [Any] { stack.append(contentsOf: a) }
                else if let d = n as? [String: Any] {
                    if let t = d["@type"] as? String, t == "VideoObject" || t == "AudioObject" {
                        add(d["contentUrl"] as? String, height: (d["height"] as? NSNumber)?.intValue, mime: d["encodingFormat"] as? String, source: "jsonld")
                    }
                    stack.append(contentsOf: Array(d.values))
                }
            }
        }
        for t in TXHTML.tags(["video", "source", "audio"], in: html) {
            let h = t.attrs["data-res"].flatMap { Int($0.filter(\.isNumber)) } ?? t.attrs["height"].flatMap { Int($0) }
                ?? t.attrs["label"].flatMap { TXHTML.heightHint($0) } ?? t.attrs["title"].flatMap { TXHTML.heightHint($0) }
                ?? t.attrs["size"].flatMap { Int($0) }
            add(t.attrs["src"], height: h, mime: t.attrs["type"], source: t.name)
        }
        for t in TXHTML.tags(["a"], in: html) {
            guard let href = t.attrs["href"], TXSafety.looksLikeMediaPath(URL(string: href, relativeTo: base) ?? base) else { continue }
            add(href, source: "link")
        }
        return out
    }

    static func pick(_ table: [Entry], maxHeight: Int?) -> Entry {
        let sorted = table.sorted { ($0.height ?? 0) > ($1.height ?? 0) }
        guard let limit = maxHeight else { return sorted[0] }
        return sorted.first(where: { ($0.height ?? 0) <= limit }) ?? sorted.last!
    }

    static func mediaMagic(_ d: Data) -> Bool {
        if d.count >= 12, d[4..<8] == Data("ftyp".utf8) { return true }
        if d.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return true }            // Matroska/WebM
        if d.starts(with: Data("ID3".utf8)) || d.starts(with: [0xFF, 0xFB]) { return true }
        if d.starts(with: Data("OggS".utf8)) || d.starts(with: Data("RIFF".utf8)) || d.starts(with: Data("fLaC".utf8)) { return true }
        return false
    }

    static func extensionForMime(_ m: String?) -> String {
        switch (m ?? "").lowercased() {
        case let x where x.contains("webm"): return "webm"
        case let x where x.contains("quicktime"): return "mov"
        case let x where x.contains("matroska"): return "mkv"
        case let x where x.contains("mpeg") && x.hasPrefix("audio"): return "mp3"
        case let x where x.contains("mp4") && x.hasPrefix("audio"): return "m4a"
        case let x where x.contains("ogg"): return "ogg"
        default: return "mp4"
        }
    }

    // MARK: Chunked transfer with resume

    /// Returns the declared total size when the server told it.
    static func transfer(url: URL, to part: String, headers: [String: String]) throws -> Int64? {
        let chunk: Int64 = 4 * 1024 * 1024
        var have: Int64 = 0
        var total: Int64?
        var rangesWork = true
        let started = Date()
        func size() -> Int64 { ((try? FileManager.default.attributesOfItem(atPath: part)[.size]) as? NSNumber)?.int64Value ?? 0 }
        var failures = 0
        TXDiag.startTrack("file", unit: "range", total: 0)
        while true {
            try TXCancel.check()
            var h = headers
            if rangesWork { h["Range"] = "bytes=\(have)-\(have + chunk - 1)" }
            do {
                let r = try TXHTTP.shared.download(url, to: part, append: have > 0, headers: h) { got in
                    let now = have + got
                    let el = max(0.001, Date().timeIntervalSince(started))
                    var pct = 2.0
                    if let t = total, t > 0 { pct = min(97, 2 + Double(now) / Double(t) * 95) }
                    TXEmit.progress(phase: "downloading", percent: pct, downloaded: now, total: total,
                                    speed: Double(now) / el, eta: total.map { Double($0 - now) / max(1, Double(now) / el) })
                }
                let ctype = (r.headers["content-type"] ?? "").lowercased()
                if ctype.contains("text/html") || ctype.contains("json") {
                    throw TXFailure.unsupported("파일 대신 문서가 내려왔습니다.")
                }
                if r.status == 206 {
                    if let cr = r.headers["content-range"], let slash = cr.lastIndex(of: "/"), let t = Int64(cr[cr.index(after: slash)...]) { total = t }
                    have = size()
                    TXDiag.pieceDone("file")
                    if let t = total { TXDiag.setTotal("file", Int(t / chunk + (t % chunk == 0 ? 0 : 1)), unit: "range") }
                    if let t = total, have >= t { return t }
                    if r.bytes == 0 { throw TXFailure.incomplete("전송이 중간에 멈췄습니다.") }
                    if total == nil && r.bytes < chunk { return nil }
                } else {
                    // 200: the server ignored the range and sent the whole body from byte 0 (the file holds all of it).
                    if have > 0 { throw TXFailure.incomplete("서버 응답이 이어받기 요청과 맞지 않습니다.") }
                    rangesWork = false
                    if let len = r.headers["content-length"], let t = Int64(len) { total = t }
                    have = size()
                    TXDiag.setTotal("file", 1, unit: "whole")
                    TXDiag.pieceDone("file")
                    return total
                }
                failures = 0
            } catch let f as TXFailure {
                if f.exit != .cancelled {
                    let again = ["network_error", "timeout", "incomplete"].contains(f.code) && failures < 3
                    TXDiag.pieceFailed("file", number: Int(have / chunk) + 1, code: f.code, wait: again ? 0.5 * Double(failures + 1) : nil)
                }
                guard ["network_error", "timeout", "incomplete"].contains(f.code), failures < 3 else { throw f }
                failures += 1
                have = size()
                usleep(UInt32(500_000 * failures))
                if !rangesWork { try? FileManager.default.removeItem(atPath: part); have = 0 }
            }
        }
    }
}
