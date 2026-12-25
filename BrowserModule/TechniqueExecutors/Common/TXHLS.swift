import Foundation

// HLS playlist parsing and fragment transfer shared by FetchV (parallel, adaptive) and MAX (in playback order).
// Encrypted/DRM playlists are refused before any segment request; this file has no key handling at all.

struct HLSVariant {
    var url: URL
    var bandwidth: Int
    var width: Int?
    var height: Int?
    var audioGroup: String?
}

struct HLSRendition {
    var type: String
    var groupID: String
    var name: String
    var uri: URL?
    var isDefault: Bool
}

struct HLSMaster {
    var variants: [HLSVariant]
    var renditions: [HLSRendition]
}

struct HLSSegment {
    var url: URL
    var duration: Double
    var rangeLength: Int64?
    var rangeOffset: Int64?
}

struct HLSMedia {
    var segments: [HLSSegment]
    var initSegment: HLSSegment?
    var ended: Bool
    var totalDuration: Double { segments.reduce(0) { $0 + $1.duration } }
    var isFragmentedMP4: Bool { initSegment != nil }
}

enum HLSPlaylist {
    case master(HLSMaster)
    case media(HLSMedia)
}

enum TXHLS {
    static func attributes(_ s: Substring) -> [String: String] {
        var out: [String: String] = [:]
        var key = "", value = ""
        var inKey = true, quoted = false
        func flush() {
            if !key.isEmpty { out[key.trimmingCharacters(in: .whitespaces).uppercased()] = value }
            key = ""; value = ""; inKey = true; quoted = false
        }
        for ch in s {
            if inKey {
                if ch == "=" { inKey = false } else { key.append(ch) }
            } else if ch == "\"" {
                quoted.toggle()
            } else if ch == "," && !quoted {
                flush()
            } else {
                value.append(ch)
            }
        }
        flush()
        return out
    }

    static func resolve(_ ref: String, base: URL) throws -> URL {
        guard let u = URL(string: ref, relativeTo: base)?.absoluteURL, let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https", u.host?.isEmpty == false, u.user == nil else {
            throw TXFailure.unsupported("재생목록에 받을 수 없는 주소가 들어 있습니다.")
        }
        return u
    }

    /// Parses a playlist after refusing protected ones. Live (no end marker) playlists are not handled here.
    static func parse(_ text: String, base: URL) throws -> HLSPlaylist {
        guard text.hasPrefix("#EXTM3U") || text.contains("#EXTM3U") else {
            throw TXFailure.unsupported("재생목록 형식이 아닙니다.")
        }
        if let why = TXSafety.hlsProtection(text) { throw TXFailure.protected(why) }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }

        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            var variants: [HLSVariant] = []
            var renditions: [HLSRendition] = []
            var pending: [String: String]?
            for l in lines {
                if l.hasPrefix("#EXT-X-MEDIA:") {
                    let a = attributes(l.dropFirst("#EXT-X-MEDIA:".count))
                    let uri = try a["URI"].map { try resolve($0, base: base) }
                    renditions.append(HLSRendition(type: (a["TYPE"] ?? "").uppercased(), groupID: a["GROUP-ID"] ?? "",
                                                   name: a["NAME"] ?? "", uri: uri, isDefault: (a["DEFAULT"] ?? "") == "YES"))
                } else if l.hasPrefix("#EXT-X-STREAM-INF:") {
                    pending = attributes(l.dropFirst("#EXT-X-STREAM-INF:".count))
                } else if !l.hasPrefix("#"), !l.isEmpty, let a = pending {
                    pending = nil
                    var w: Int?, h: Int?
                    if let r = a["RESOLUTION"] {
                        let p = r.lowercased().split(separator: "x").compactMap { Int($0) }
                        if p.count == 2 { w = p[0]; h = p[1] }
                    }
                    variants.append(HLSVariant(url: try resolve(l, base: base),
                                               bandwidth: Int(a["AVERAGE-BANDWIDTH"] ?? a["BANDWIDTH"] ?? "") ?? 0,
                                               width: w, height: h, audioGroup: a["AUDIO"]))
                }
            }
            guard !variants.isEmpty else { throw TXFailure.noFormats("재생목록에서 받을 화질을 찾지 못했습니다.") }
            return .master(HLSMaster(variants: variants, renditions: renditions))
        }

        var segments: [HLSSegment] = []
        var initSeg: HLSSegment?
        var duration = 0.0
        var pendingRange: (Int64, Int64?)?
        var nextOffset: Int64 = 0
        var ended = false
        for l in lines {
            if l.hasPrefix("#EXTINF:") {
                let v = l.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                duration = Double(v) ?? 0
            } else if l.hasPrefix("#EXT-X-BYTERANGE:") {
                let v = l.dropFirst("#EXT-X-BYTERANGE:".count).split(separator: "@")
                if let len = Int64(v.first ?? "") {
                    let off = v.count > 1 ? Int64(v[1]) : nil
                    pendingRange = (len, off)
                }
            } else if l.hasPrefix("#EXT-X-MAP:") {
                let a = attributes(l.dropFirst("#EXT-X-MAP:".count))
                guard let uri = a["URI"] else { continue }
                var seg = HLSSegment(url: try resolve(uri, base: base), duration: 0)
                if let br = a["BYTERANGE"] {
                    let v = br.split(separator: "@")
                    if let len = Int64(v.first ?? ""), v.count == 2, let off = Int64(v[1]) { seg.rangeLength = len; seg.rangeOffset = off }
                }
                initSeg = seg
            } else if l.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            } else if !l.hasPrefix("#"), !l.isEmpty {
                var seg = HLSSegment(url: try resolve(l, base: base), duration: duration)
                if let (len, off) = pendingRange {
                    let o = off ?? nextOffset
                    seg.rangeLength = len; seg.rangeOffset = o
                    nextOffset = o + len
                    pendingRange = nil
                }
                segments.append(seg)
                duration = 0
            }
        }
        guard !segments.isEmpty else { throw TXFailure.noFormats("재생목록에 받을 조각이 없습니다.") }
        return .media(HLSMedia(segments: segments, initSegment: initSeg, ended: ended))
    }

    /// Variant choice: highest quality not above `maxHeight` (or the best when no limit); lowest when all exceed it.
    static func pick(_ master: HLSMaster, maxHeight: Int?) -> HLSVariant {
        func score(_ v: HLSVariant) -> (Int, Int) { (v.height ?? 0, v.bandwidth) }
        let sorted = master.variants.sorted { score($0) > score($1) }
        guard let limit = maxHeight else { return sorted[0] }
        if let ok = sorted.first(where: { ($0.height ?? 0) <= limit && ($0.height ?? 0) > 0 }) { return ok }
        if let unknown = sorted.first(where: { ($0.height ?? 0) == 0 }) { return unknown }
        return sorted.last!
    }

    /// A separate audio playlist when the chosen variant names an audio group whose rendition has its own address.
    static func audioRendition(for v: HLSVariant, in master: HLSMaster) -> HLSRendition? {
        guard let g = v.audioGroup else { return nil }
        let group = master.renditions.filter { $0.type == "AUDIO" && $0.groupID == g && $0.uri != nil }
        return group.first(where: { $0.isDefault }) ?? group.first
    }

    static func fetchPlaylist(_ url: URL, headers: [String: String]) throws -> (text: String, finalURL: URL) {
        let r = try TXHTTP.shared.get(url, headers: headers, maxBytes: 8 * 1024 * 1024)
        guard let text = String(data: r.data, encoding: .utf8) ?? String(data: r.data, encoding: .isoLatin1) else {
            throw TXFailure.unsupported("재생목록을 읽을 수 없습니다.")
        }
        return (text, r.finalURL)
    }
}

// MARK: Segment transfer

final class TXSegmentTransfer {
    struct Config {
        var workers: Int
        var adaptive: Bool
        var headers: [String: String]
        var label: String          // progress phase text prefix
        var track = "video"        // diagnostics only: video | audio
    }

    private let media: HLSMedia
    private let dir: String
    private let config: Config
    private let lock = NSLock()
    private var nextIndex = 0
    private var failure: TXFailure?
    private var doneCount = 0
    private var bytes: Int64 = 0
    private var allowedWorkers: Int
    private var consecutiveFailures = 0
    private var lastReport = Date.distantPast
    private let started = Date()
    private var paths: [String?]
    private let progressBase: Double
    private let progressSpan: Double

    init(media: HLSMedia, dir: String, config: Config, progressBase: Double = 0, progressSpan: Double = 100) {
        self.media = media
        self.dir = dir
        self.config = config
        self.allowedWorkers = max(1, config.workers)
        self.paths = Array(repeating: nil, count: media.segments.count)
        self.progressBase = progressBase
        self.progressSpan = progressSpan
    }

    /// Fetches the init segment (if any) and every media segment. Returns the part paths in playback order.
    func run() throws -> [String] {
        var ordered: [String] = []
        TXDiag.startTrack(config.track, unit: "fragment", total: media.segments.count + (media.initSegment == nil ? 0 : 1))
        if let initSeg = media.initSegment {
            let p = (dir as NSString).appendingPathComponent("init.part")
            try fetch(initSeg, to: p, number: 0)
            if let why = TXSafety.mp4ProtectionReason(path: p) { throw TXFailure.protected(why) }
            ordered.append(p)
        }
        let total = media.segments.count
        let group = DispatchGroup()
        let workerCount = max(1, min(config.workers, total))
        for w in 0..<workerCount {
            group.enter()
            Thread.detachNewThread { [self] in
                defer { group.leave() }
                while true {
                    lock.lock()
                    if failure != nil || TXCancel.requested || nextIndex >= total { lock.unlock(); return }
                    // Adaptive: when the server struggles, surplus workers retire so the rest can finish steadily.
                    if config.adaptive && w >= allowedWorkers { lock.unlock(); return }
                    let i = nextIndex
                    nextIndex += 1
                    lock.unlock()
                    let part = (dir as NSString).appendingPathComponent(String(format: "seg_%06d.part", i))
                    do {
                        try fetch(media.segments[i], to: part, number: i + 1)
                        lock.lock()
                        paths[i] = part
                        doneCount += 1
                        consecutiveFailures = 0
                        lock.unlock()
                        report(final: false)
                    } catch let f as TXFailure {
                        lock.lock()
                        if failure == nil { failure = f }
                        lock.unlock()
                        return
                    } catch {
                        lock.lock()
                        if failure == nil { failure = .network("조각을 받지 못했습니다.") }
                        lock.unlock()
                        return
                    }
                }
            }
        }
        group.wait()
        if TXCancel.requested { throw TXFailure.cancelled() }
        if let f = failure { throw f }
        guard paths.allSatisfy({ $0 != nil }) else { throw TXFailure.incomplete("일부 조각을 받지 못해 완성하지 못했습니다.") }
        report(final: true)
        return ordered + paths.compactMap { $0 }
    }

    private func report(final: Bool) {
        lock.lock()
        let now = Date()
        if !final && now.timeIntervalSince(lastReport) < 0.4 { lock.unlock(); return }
        lastReport = now
        let done = doneCount, total = media.segments.count, b = bytes
        let elapsed = max(0.001, now.timeIntervalSince(started))
        lock.unlock()
        let frac = Double(done) / Double(max(1, total))
        let speed = Double(b) / elapsed
        let eta = done > 0 ? elapsed / Double(done) * Double(total - done) : nil
        TXEmit.progress(phase: "downloading", percent: progressBase + progressSpan * frac * 0.97, downloaded: b,
                        total: nil, speed: speed, eta: eta, message: "\(config.label) \(done)/\(total)")
    }

    /// Playback second where a fragment starts (diagnostics only, worked out when it fails).
    private func startSecond(_ number: Int) -> Double? {
        number > 0 ? media.segments.prefix(number - 1).reduce(0) { $0 + $1.duration } : nil
    }

    private func fetch(_ seg: HLSSegment, to path: String, number: Int) throws {
        var headers = config.headers
        if let len = seg.rangeLength, let off = seg.rangeOffset { headers["Range"] = "bytes=\(off)-\(off + len - 1)" }
        var attempt = 0
        var lastError: TXFailure = .network("조각을 받지 못했습니다.")
        while attempt < 4 {
            try TXCancel.check()
            if attempt > 0 {
                usleep(UInt32(400_000 * (1 << (attempt - 1))))
            }
            try? FileManager.default.removeItem(atPath: path)
            do {
                let r = try TXHTTP.shared.download(seg.url, to: path, headers: headers, timeout: 30)
                guard r.bytes > 0 else { throw TXFailure.network("빈 조각을 받았습니다.") }
                if let len = seg.rangeLength, r.bytes != len { throw TXFailure.incomplete("조각 길이가 맞지 않습니다.") }
                // An error page served as a fragment is not a fragment.
                if let h = FileHandle(forReadingAtPath: path) {
                    let head = (try? h.read(upToCount: 512)) ?? Data()
                    try? h.close()
                    let t = String(decoding: head.prefix(64), as: UTF8.self).lowercased()
                    if t.contains("<html") || t.contains("<!doctype") || t.hasPrefix("{") {
                        throw TXFailure.unsupported("조각 대신 문서가 내려왔습니다.")
                    }
                }
                lock.lock(); bytes += r.bytes; lock.unlock()
                TXDiag.pieceDone(config.track)
                return
            } catch let f as TXFailure {
                // Only plain network/timeout/incomplete failures retry; everything else is final and propagates.
                let again = ["network_error", "timeout", "incomplete"].contains(f.code) && attempt < 3
                if f.exit != .cancelled {
                    TXDiag.pieceFailed(config.track, number: number, code: f.code, atSec: startSecond(number),
                                       wait: again ? 0.4 * Double(1 << attempt) : nil)
                }
                guard ["network_error", "timeout", "incomplete"].contains(f.code) else { throw f }
                lastError = f
                lock.lock()
                consecutiveFailures += 1
                if config.adaptive && consecutiveFailures >= 3 && allowedWorkers > 1 {
                    allowedWorkers = max(1, allowedWorkers / 2)
                    TXDiag.parallel(config.track, min: allowedWorkers)
                    consecutiveFailures = 0
                }
                lock.unlock()
                attempt += 1
            }
        }
        throw lastError
    }

    /// Joins parts in order into one file (streamed in 4 MiB blocks), then removes them.
    static func concatenate(_ parts: [String], to dst: String) throws {
        let fm = FileManager.default
        guard fm.createFile(atPath: dst, contents: nil, attributes: [.posixPermissions: 0o600]),
              let out = FileHandle(forWritingAtPath: dst) else { throw TXFailure.filesystem("파일을 만들 수 없습니다.") }
        defer { try? out.close() }
        for p in parts {
            try TXCancel.check()
            guard let h = FileHandle(forReadingAtPath: p) else { throw TXFailure.incomplete("받은 조각을 읽을 수 없습니다.") }
            while true {
                let chunk = (try? h.read(upToCount: 4 * 1024 * 1024)) ?? Data()
                if chunk.isEmpty { break }
                do { try out.write(contentsOf: chunk) } catch { TXDiag.storage("join", errno: TXDiag.posix(error)); throw TXFailure.filesystem("파일에 쓰지 못했습니다.") }
            }
            try? h.close()
            try? fm.removeItem(atPath: p)
        }
    }
}

// MARK: Whole HLS job (playlist -> variant -> fragments -> join -> MP4 -> verify -> verified)

enum TXHLSJob {
    /// Shared by the techniques that move HLS fragments themselves. The only differences between them are the pool
    /// (FetchV: parallel and adaptive; MAX: one fragment at a time, in playback order) and the identity they report.
    static func run(url: URL, o: TXOptions, tools: (ffmpeg: String, ffprobe: String), headers: [String: String],
                    workers: Int, adaptive: Bool, technique: String, label: String) throws {
        if TXSafety.looksLikeMediaPath(url) && !TXSafety.isHLSPath(url) {
            throw TXFailure.unsupported("재생목록이 아니라 영상 파일 주소입니다.")
        }
        TXEmit.progress(phase: "analyzing", percent: 0, message: "재생목록을 읽는 중입니다...")
        let first = try TXHLS.fetchPlaylist(url, headers: headers)
        guard first.text.contains("#EXTM3U") else { throw TXFailure.unsupported("재생목록이 아닌 주소입니다.") }
        var audioURL: URL?
        var parsed = try TXHLS.parse(first.text, base: first.finalURL)
        if case .master(let master) = parsed {
            let v = TXHLS.pick(master, maxHeight: o.maxHeight)
            audioURL = TXHLS.audioRendition(for: v, in: master)?.uri
            TXEmit.progress(phase: "analyzing", percent: 1, message: "화질을 정했습니다: \(v.height.map { "\($0)p" } ?? "자동")")
            let second = try TXHLS.fetchPlaylist(v.url, headers: headers)
            parsed = try TXHLS.parse(second.text, base: second.finalURL)
        }
        guard case .media(let video) = parsed else { throw TXFailure.unsupported("받을 조각 목록을 찾지 못했습니다.") }
        guard video.ended else { throw TXFailure.unsupported("실시간 방송 재생목록이라 이 방식으로 받지 않습니다.") }
        var audio: HLSMedia?
        if let au = audioURL {
            let t = try TXHLS.fetchPlaylist(au, headers: headers)
            if case .media(let m) = try TXHLS.parse(t.text, base: t.finalURL) {
                guard m.ended else { throw TXFailure.unsupported("실시간 방송 재생목록이라 이 방식으로 받지 않습니다.") }
                audio = m
            }
        }

        try transferAndFinish(url: url, o: o, tools: tools, headers: headers, video: video, audio: audio, workers: workers,
                              adaptive: adaptive, technique: technique, label: label, source: "fragments")
    }

    /// Fragment lists (video, optional separate audio) -> transfer -> ordered join -> MP4 -> verify -> `verified`.
    /// Shared by the HLS and the DASH fragment paths: only how the lists were read differs. `forceMP4Parts` is for lists
    /// whose parts are always fragmented MP4 / MP4 files (DASH).
    static func transferAndFinish(url: URL, o: TXOptions, tools: (ffmpeg: String, ffprobe: String), headers: [String: String],
                                  video: HLSMedia, audio: HLSMedia?, workers: Int, adaptive: Bool, technique: String, label: String,
                                  source: String, forceMP4Parts: Bool = false) throws {
        let work = (o.outDir as NSString).appendingPathComponent(".\(technique)-fragments")
        try? FileManager.default.removeItem(atPath: work)
        try TXFiles.ensureDirectory(work)
        var verifiedOK = false
        let outBase = TXFiles.baseName(options: o, url: url)
        var outPath: String?
        defer {
            try? FileManager.default.removeItem(atPath: work)
            if !verifiedOK, let p = outPath { try? FileManager.default.removeItem(atPath: p) }
        }
        _ = outBase
        let videoSpan = audio == nil ? 96.0 : 70.0
        let vt = TXSegmentTransfer(media: video, dir: work,
                                   config: .init(workers: workers, adaptive: adaptive, headers: headers, label: label),
                                   progressBase: 2, progressSpan: videoSpan)
        let videoParts = try vt.run()
        let videoRaw = (work as NSString).appendingPathComponent(forceMP4Parts || video.isFragmentedMP4 ? "video.mp4" : "video.ts")
        try TXSegmentTransfer.concatenate(videoParts, to: videoRaw)

        var inputs = [videoRaw]
        if let a = audio {
            let adir = (work as NSString).appendingPathComponent("audio")
            try TXFiles.ensureDirectory(adir)
            let at = TXSegmentTransfer(media: a, dir: adir,
                                       config: .init(workers: workers, adaptive: adaptive, headers: headers, label: label + "(음성)", track: "audio"),
                                       progressBase: 2 + videoSpan, progressSpan: 96 - videoSpan)
            let aParts = try at.run()
            let aRaw = (work as NSString).appendingPathComponent(forceMP4Parts || a.isFragmentedMP4 ? "audio.mp4" : "audio.ts")
            try TXSegmentTransfer.concatenate(aParts, to: aRaw)
            inputs.append(aRaw)
        }

        let base = TXFiles.baseName(options: o, url: url)
        let dst = TXFiles.uniquePath(dir: o.outDir, base: base, ext: "mp4")
        outPath = dst
        TXEmit.progress(phase: "converting", percent: 97, message: "조각을 하나의 MP4로 합치는 중입니다...")
        try TXMedia.remuxToMP4(inputs: inputs, dst: dst, tools: tools, totalDuration: video.totalDuration)
        try? FileManager.default.removeItem(atPath: work)

        TXEmit.progress(phase: "verifying", percent: 99, message: "받은 파일을 확인하는 중입니다...")
        let probe = try TXMedia.verify(path: dst, workDir: o.outDir, audioOnly: false, tools: tools)
        if let d = probe.duration, video.totalDuration > 0, d < video.totalDuration * 0.95 - 1 {
            try? FileManager.default.removeItem(atPath: dst)
            throw TXFailure.incomplete("받은 영상 길이가 재생목록의 길이보다 짧아 완성하지 못했습니다.")
        }
        try TXMedia.emitVerified(path: dst, probe: probe,
                                 completeness: "\(technique) \(source) \(video.segments.count)/\(video.segments.count) joined",
                                 technique: technique)
        verifiedOK = true
    }
}
