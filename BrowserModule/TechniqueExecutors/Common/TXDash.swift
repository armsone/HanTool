import Foundation

// DASH (MPEG-DASH, `.mpd`) for a public, finished, unprotected video: the manifest alone says which files make up the
// video, so this reads the standard manifest, chooses one video and one audio representation, and hands the two fragment
// lists to the same fragment transfer, join and MP4 step the HLS path uses (`TXHLSJob.transferAndFinish`).
// Why this exists: the bundled FFmpeg has no DASH reader, so a plain MPD could not be taken by the FFmpeg path at all.
//
// Taken: static (finished) manifests with ONE period, `SegmentTemplate` (with `$Number$`, `$Time$`, `SegmentTimeline` or a
// fixed duration), `SegmentList`, or a representation that is just one file (`BaseURL`, e.g. the on-demand profile).
// Refused before any media request: `ContentProtection` (DRM/encryption), live (`type="dynamic"`), several periods, an
// open-ended timeline, and anything that would need more than the limits below. Nothing here reads keys, cookies or
// player data; it only reads the manifest the address names and the files that manifest lists.

private final class DashNode {
    let name: String
    var attrs: [String: String]
    var children: [DashNode] = []
    weak var parent: DashNode?
    init(name: String, attrs: [String: String]) { self.name = name; self.attrs = attrs }
    func child(_ n: String) -> DashNode? { children.first { $0.name == n } }
    func kids(_ n: String) -> [DashNode] { children.filter { $0.name == n } }
    var text = ""
}

private final class DashTreeBuilder: NSObject, XMLParserDelegate {
    var root: DashNode?
    private var stack: [DashNode] = []
    private(set) var nodeCount = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        nodeCount += 1
        if nodeCount > 200_000 { parser.abortParsing(); return }
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let n = DashNode(name: local, attrs: attributeDict)
        n.parent = stack.last
        stack.last?.children.append(n)
        if root == nil { root = n }
        stack.append(n)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if let top = stack.last, top.name == "BaseURL", top.text.utf8.count < 4096 { top.text += string }
    }
}

enum TXDash {
    static let maxSegments = 30_000

    struct Rep {
        var id: String
        var bandwidth: Int
        var height: Int?
        var codecs: String
        var isVideo: Bool
        var isAudio: Bool
        var media: HLSMedia
    }

    /// ISO-8601 duration (PT1H2M3.5S) -> seconds.
    static func isoDuration(_ s: String?) -> Double? {
        guard let s, s.hasPrefix("P") else { return nil }
        var total = 0.0
        var num = ""
        var inTime = false
        for ch in s.dropFirst() {
            if ch == "T" { inTime = true; continue }
            if ch.isNumber || ch == "." { num.append(ch); continue }
            guard let v = Double(num) else { return nil }
            num = ""
            switch (ch, inTime) {
            case ("D", false): total += v * 86400
            case ("H", true): total += v * 3600
            case ("M", true): total += v * 60
            case ("S", true): total += v
            default: return nil
            }
        }
        return total > 0 ? total : nil
    }

    /// `$RepresentationID$`, `$Bandwidth$`, `$Number$`, `$Time$` (each optionally `%0Nd`), and `$$`.
    static func expand(_ template: String, id: String, bandwidth: Int, number: Int?, time: Int64?) throws -> String {
        var out = ""
        var i = template.startIndex
        while i < template.endIndex {
            let ch = template[i]
            guard ch == "$" else { out.append(ch); i = template.index(after: i); continue }
            guard let close = template[template.index(after: i)...].firstIndex(of: "$") else {
                throw TXFailure.unsupported("DASH 주소 규칙을 읽지 못했습니다.")
            }
            let token = String(template[template.index(after: i)..<close])
            i = template.index(after: close)
            if token.isEmpty { out.append("$"); continue }
            var name = token
            var width = 0
            if let pct = token.firstIndex(of: "%") {
                name = String(token[..<pct])
                let fmt = token[token.index(after: pct)...]
                guard fmt.hasSuffix("d"), let w = Int(fmt.dropLast()), w >= 0, w <= 20 else {
                    throw TXFailure.unsupported("DASH 주소 규칙을 읽지 못했습니다.")
                }
                width = w
            }
            func padded(_ v: Int64) -> String {
                let s = String(v)
                return s.count >= width ? s : String(repeating: "0", count: width - s.count) + s
            }
            switch name {
            case "RepresentationID": out += id
            case "Bandwidth": out += padded(Int64(bandwidth))
            case "Number": guard let n = number else { throw TXFailure.unsupported("DASH 주소 규칙을 읽지 못했습니다.") }; out += padded(Int64(n))
            case "Time": guard let t = time else { throw TXFailure.unsupported("DASH 주소 규칙을 읽지 못했습니다.") }; out += padded(t)
            default: throw TXFailure.unsupported("DASH 주소 규칙을 읽지 못했습니다.")
            }
        }
        return out
    }

    /// Reads a static manifest and returns the chosen video and audio fragment lists plus the total length.
    static func choose(manifest text: String, manifestURL: URL, maxHeight: Int?) throws -> (video: Rep, audio: Rep?, duration: Double) {
        if let why = TXSafety.dashProtection(text) { throw TXFailure.protected(why) }
        guard let data = text.data(using: .utf8) else { throw TXFailure.unsupported("DASH 목록을 읽을 수 없습니다.") }
        let builder = DashTreeBuilder()
        let parser = XMLParser(data: data)
        parser.delegate = builder
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), let mpd = builder.root, mpd.name == "MPD" else { throw TXFailure.unsupported("DASH 목록 형식이 아닙니다.") }
        if (mpd.attrs["type"] ?? "static").lowercased() == "dynamic" { throw TXFailure.unsupported("실시간 방송 목록이라 이 방식으로 받지 않습니다.") }
        let periods = mpd.kids("Period")
        guard periods.count == 1, let period = periods.first else {
            throw TXFailure.unsupported(periods.isEmpty ? "DASH 목록에 재생 구간이 없습니다." : "재생 구간이 여러 개인 DASH 목록은 이 방식으로 받지 않습니다.")
        }
        let total = isoDuration(period.attrs["duration"]) ?? isoDuration(mpd.attrs["mediaPresentationDuration"])

        func base(of node: DashNode, relativeTo parentBase: URL) throws -> URL {
            guard let b = node.child("BaseURL") else { return parentBase }
            let t = b.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? parentBase : try TXHLS.resolve(t, base: parentBase)
        }
        let mpdBase = try base(of: mpd, relativeTo: manifestURL)
        let periodBase = try base(of: period, relativeTo: mpdBase)

        var reps: [Rep] = []
        for set in period.kids("AdaptationSet") {
            let setBase = try base(of: set, relativeTo: periodBase)
            for r in set.kids("Representation") {
                let mime = (r.attrs["mimeType"] ?? set.attrs["mimeType"] ?? "").lowercased()
                let content = (set.attrs["contentType"] ?? "").lowercased()
                let codecs = (r.attrs["codecs"] ?? set.attrs["codecs"] ?? "").lowercased()
                let isVideo = mime.hasPrefix("video") || content == "video" || codecs.contains("avc") || codecs.contains("hvc") || codecs.contains("hev") || codecs.contains("vp9") || codecs.contains("av01")
                let isAudio = !isVideo && (mime.hasPrefix("audio") || content == "audio" || codecs.contains("mp4a") || codecs.contains("opus") || codecs.contains("ac-3") || codecs.contains("ec-3"))
                guard isVideo || isAudio else { continue }
                let id = r.attrs["id"] ?? ""
                let bw = Int(r.attrs["bandwidth"] ?? "") ?? 0
                let repBase = try base(of: r, relativeTo: setBase)
                let media = try segments(rep: r, set: set, id: id, bandwidth: bw, base: repBase, total: total)
                reps.append(Rep(id: id, bandwidth: bw, height: Int(r.attrs["height"] ?? set.attrs["height"] ?? ""), codecs: codecs,
                                isVideo: isVideo, isAudio: isAudio, media: media))
            }
        }
        let videos = reps.filter { $0.isVideo }
        guard !videos.isEmpty else { throw TXFailure.noFormats("DASH 목록에서 받을 영상을 찾지 못했습니다.") }
        func score(_ r: Rep) -> (Int, Int) { (r.height ?? 0, r.bandwidth) }
        let sorted = videos.sorted { score($0) > score($1) }
        var pick = sorted[0]
        if let limit = maxHeight {
            if let ok = sorted.first(where: { ($0.height ?? 0) <= limit && ($0.height ?? 0) > 0 }) { pick = ok }
            else if let unknown = sorted.first(where: { ($0.height ?? 0) == 0 }) { pick = unknown }
            else { pick = sorted.last! }
        }
        // A video representation that already carries sound needs no separate audio.
        let muxed = pick.codecs.contains("mp4a") || pick.codecs.contains("opus")
        let audio = muxed ? nil : reps.filter { $0.isAudio }.max { $0.bandwidth < $1.bandwidth }
        let duration = total ?? pick.media.totalDuration
        return (pick, audio, duration)
    }

    private static func segments(rep r: DashNode, set: DashNode, id: String, bandwidth: Int, base: URL, total: Double?) throws -> HLSMedia {
        if let list = r.child("SegmentList") ?? set.child("SegmentList") {
            var initSeg: HLSSegment?
            if let i = list.child("Initialization"), let src = i.attrs["sourceURL"] {
                initSeg = HLSSegment(url: try TXHLS.resolve(src, base: base), duration: 0)
            }
            let scale = Double(list.attrs["timescale"] ?? "") ?? 1
            let dur = (Double(list.attrs["duration"] ?? "") ?? 0) / max(scale, 1)
            var segs: [HLSSegment] = []
            for u in list.kids("SegmentURL") {
                guard let m = u.attrs["media"] else { throw TXFailure.unsupported("DASH 조각 목록을 읽지 못했습니다.") }
                var s = HLSSegment(url: try TXHLS.resolve(m, base: base), duration: dur)
                if let range = u.attrs["mediaRange"] {
                    let p = range.split(separator: "-").compactMap { Int64($0) }
                    guard p.count == 2, p[1] >= p[0] else { throw TXFailure.unsupported("DASH 조각 범위를 읽지 못했습니다.") }
                    s.rangeOffset = p[0]; s.rangeLength = p[1] - p[0] + 1
                }
                segs.append(s)
                if segs.count > maxSegments { throw TXFailure.unsupported("DASH 조각이 너무 많아 이 방식으로 받지 않습니다.") }
            }
            guard !segs.isEmpty else { throw TXFailure.noFormats("DASH 목록에 받을 조각이 없습니다.") }
            return HLSMedia(segments: segs, initSegment: initSeg, ended: true)
        }

        if let t = r.child("SegmentTemplate") ?? set.child("SegmentTemplate") {
            guard let mediaTemplate = t.attrs["media"] else { throw TXFailure.unsupported("DASH 조각 주소 규칙이 없습니다.") }
            let scale = max(Double(t.attrs["timescale"] ?? "") ?? 1, 1)
            let start = Int(t.attrs["startNumber"] ?? "") ?? 1
            var initSeg: HLSSegment?
            if let i = t.attrs["initialization"] {
                initSeg = HLSSegment(url: try TXHLS.resolve(try expand(i, id: id, bandwidth: bandwidth, number: nil, time: nil), base: base), duration: 0)
            }
            var segs: [HLSSegment] = []
            if let timeline = t.child("SegmentTimeline") {
                var number = start
                var time: Int64 = 0
                for s in timeline.kids("S") {
                    guard let d = Int64(s.attrs["d"] ?? ""), d > 0 else { throw TXFailure.unsupported("DASH 시간표를 읽지 못했습니다.") }
                    if let tt = Int64(s.attrs["t"] ?? "") { time = tt }
                    let repeats = Int(s.attrs["r"] ?? "0") ?? 0
                    guard repeats >= 0 else { throw TXFailure.unsupported("끝이 정해지지 않은 DASH 시간표라 이 방식으로 받지 않습니다.") }
                    for _ in 0...repeats {
                        let name = try expand(mediaTemplate, id: id, bandwidth: bandwidth, number: number, time: time)
                        segs.append(HLSSegment(url: try TXHLS.resolve(name, base: base), duration: Double(d) / scale))
                        number += 1
                        time += d
                        if segs.count > maxSegments { throw TXFailure.unsupported("DASH 조각이 너무 많아 이 방식으로 받지 않습니다.") }
                    }
                }
            } else {
                guard let d = Double(t.attrs["duration"] ?? ""), d > 0, let total, total > 0 else {
                    throw TXFailure.unsupported("DASH 조각 길이나 전체 길이를 알 수 없어 이 방식으로 받지 않습니다.")
                }
                let segDur = d / scale
                let count = Int((total / segDur).rounded(.up))
                guard count > 0, count <= maxSegments else { throw TXFailure.unsupported("DASH 조각 수가 범위를 벗어나 이 방식으로 받지 않습니다.") }
                for k in 0..<count {
                    let name = try expand(mediaTemplate, id: id, bandwidth: bandwidth, number: start + k, time: Int64(Double(k) * d))
                    segs.append(HLSSegment(url: try TXHLS.resolve(name, base: base), duration: min(segDur, total - Double(k) * segDur)))
                }
            }
            guard !segs.isEmpty else { throw TXFailure.noFormats("DASH 목록에 받을 조각이 없습니다.") }
            return HLSMedia(segments: segs, initSegment: initSeg, ended: true)
        }

        // The representation is one file (BaseURL only, e.g. the on-demand profile with SegmentBase/sidx): that file is the track.
        guard r.child("BaseURL") != nil else { throw TXFailure.unsupported("이 DASH 구성은 이 방식으로 받을 수 없습니다.") }
        return HLSMedia(segments: [HLSSegment(url: base, duration: total ?? 0)], initSegment: nil, ended: true)
    }
}

// MARK: Whole DASH job

enum TXDashJob {
    static func run(url: URL, o: TXOptions, tools: (ffmpeg: String, ffprobe: String), headers: [String: String],
                    workers: Int, adaptive: Bool, technique: String, label: String) throws {
        TXEmit.progress(phase: "analyzing", percent: 0, message: "DASH 목록을 읽는 중입니다...")
        let r = try TXHTTP.shared.get(url, headers: headers, maxBytes: 4 * 1024 * 1024)
        guard let text = String(data: r.data, encoding: .utf8) else { throw TXFailure.unsupported("DASH 목록을 읽을 수 없습니다.") }
        let plan = try TXDash.choose(manifest: text, manifestURL: r.finalURL, maxHeight: o.maxHeight)
        TXEmit.progress(phase: "analyzing", percent: 1, message: "화질을 정했습니다: \(plan.video.height.map { "\($0)p" } ?? "자동")")
        var video = plan.video.media
        // Total length for the completeness check: the manifest's own, never longer than what the fragments add up to.
        if video.totalDuration <= 0 { video.segments[0].duration = plan.duration }
        try TXHLSJob.transferAndFinish(url: url, o: o, tools: tools, headers: headers, video: video, audio: plan.audio?.media,
                                       workers: workers, adaptive: adaptive, technique: technique, label: label,
                                       source: "dash", forceMP4Parts: true)
    }
}
