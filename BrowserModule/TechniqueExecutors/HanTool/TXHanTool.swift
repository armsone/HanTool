import Foundation
import Darwin

// htd-tech-hantool  ("HanTool Engine", the eighth independent executable)
// Technique: "verified transfer recovery + one common judge of the finished file".
//   * A public, unencrypted file (or an unencrypted, finished HLS playlist) is moved as a LEDGER of pieces. Every piece is
//     checked on arrival (exact range, same source, exact length); a piece that fails is requested again - only the
//     missing part of it - while the others go on; parallel requests shrink when the server struggles and grow back;
//     every piece has a retry limit; cancel stops at once. The source is pinned (ETag / Last-Modified / size) and a change
//     in the middle never gets mixed into the file.
//   * The assembled file must pass the engine-equivalent full check AND the common inspection (readable structure, real
//     tracks, expected length, the last seconds of every track present and decodable) before `verified` is emitted.
//   * `--inspect-file PATH` runs the same common inspection on any finished file (the app uses it on the result of every
//     other engine and executor before saving) and reports `inspected`.
// Out of scope and refused as in every executor: protected targets, encrypted playlists/MP4, DRM, login, cookies.

@main
struct HanToolTech: TXTechnique {
    static let id = "hantool"
    static let summary = "ledger transfer recovery (verified ranges, same-source pinning, adaptive parallelism) + common result inspection"
    static let accepts = ["direct media file address (public, unprotected)", "finished unencrypted HLS playlist (.m3u8)",
                          "--inspect-file: inspect a finished media file"]
    static func main() { TXMain.start(HanToolTech.self) }

    static func run(_ o: TXOptions) throws {
        if let file = o.inspectFile {
            try runInspect(file, o)
            return
        }
        let url = try TXSafety.validateInput(o.url)
        let tools = try TXMedia.requireTools(o.toolsDir)
        try TXFiles.ensureDirectory(o.outDir)
        var headers: [String: String] = [:]
        if let r = o.referer { headers["Referer"] = r }
        if TXSafety.isDASHPath(url) {
            throw TXFailure.unsupported("조각으로 나뉜 스트림(DASH) 주소는 이 방식이 맡지 않습니다.")
        }
        if TXSafety.isHLSPath(url) {
            guard !o.audioOnly else { throw TXFailure.unsupported("음원만 받는 일은 재생목록 방식이 맡지 않습니다.") }
            try HTHLSRecovery.run(url: url, o: o, tools: tools, headers: headers)
        } else {
            try HTFileRecovery.run(url: url, o: o, tools: tools, headers: headers)
        }
    }

    /// Total length of a public, finished, unencrypted HLS playlist (the length the finished file must reach), or nil
    /// when the address is not such a playlist or cannot be read. Never fatal: without it the other checks still run.
    private static func playlistDuration(_ raw: String, referer: String?) -> Double? {
        guard let url = try? TXSafety.validateInput(raw), TXSafety.isHLSPath(url) else { return nil }
        var headers: [String: String] = [:]
        if let r = referer { headers["Referer"] = r }
        guard let first = try? TXHLS.fetchPlaylist(url, headers: headers), first.text.contains("#EXTM3U"),
              var parsed = try? TXHLS.parse(first.text, base: first.finalURL) else { return nil }
        if case .master(let master) = parsed {
            let v = TXHLS.pick(master, maxHeight: nil)
            guard let second = try? TXHLS.fetchPlaylist(v.url, headers: headers),
                  let p = try? TXHLS.parse(second.text, base: second.finalURL) else { return nil }
            parsed = p
        }
        guard case .media(let media) = parsed, media.ended, media.totalDuration > 0 else { return nil }
        return media.totalDuration
    }

    private static func runInspect(_ file: String, _ o: TXOptions) throws {
        guard let tools = try? TXMedia.requireTools(o.toolsDir) else {
            TXInspect.emit(TXInspection(verdict: "unavailable"))
            return
        }
        TXEmit.progress(phase: "verifying", message: "결과물을 최종 검사하는 중입니다...")
        var expected = o.expectDuration
        if expected == nil, let raw = o.expectPlaylist { expected = playlistDuration(raw, referer: o.referer) }
        if o.fullCheck {
            guard !o.outDir.isEmpty else {
                TXInspect.emit(TXInspection(verdict: "unavailable", findings: [TXFinding(code: "no_work_dir", message: "작업 폴더 정보가 없어 전체 검사를 하지 않았습니다.")]))
                return
            }
            do {
                _ = try TXMedia.verify(path: file, workDir: URL(fileURLWithPath: o.outDir).standardizedFileURL.path,
                                       audioOnly: o.audioOnly, tools: tools, decodeTimeoutCeiling: 3300)
            } catch let f as TXFailure where f.exit != .cancelled {
                // A check that could not finish (timeout) is "unavailable"; a definite finding is a defect. Never a silent pass.
                var r = TXInspection(verdict: f.code == "verificationIncomplete" ? "unavailable" : "defect")
                r.findings = [TXFinding(code: f.category == "drm" ? "protected" : "full_check_failed", message: f.message)]
                r.checks = ["full_check"]
                try TXCancel.check()
                TXInspect.emit(r)
                return
            }
        }
        var r = TXInspect.inspect(path: file, expectDuration: expected, audioOnly: o.audioOnly, tools: tools)
        if o.tailCheck { TXTailCheck.apply(to: &r, path: file, tools: tools) }
        if o.fullCheck { r.checks.append("full_check") }
        try TXCancel.check()
        TXInspect.emit(r)
    }
}

// MARK: Shared helpers

enum HTCommon {
    /// Runs `body`, retrying only plain transient failures (network / timeout / incomplete) a few times with a growing pause.
    static func retryTransient<T>(attempts: Int = 5, _ body: () throws -> T) throws -> T {
        var n = 0
        while true {
            try TXCancel.check()
            do { return try body() } catch let f as TXFailure {
                guard ["network_error", "timeout", "incomplete"].contains(f.code), n + 1 < attempts else { throw f }
                n += 1
                usleep(UInt32(min(3_000_000.0, 300_000.0 * pow(2.0, Double(n - 1))) + Double.random(in: 0...150_000)))
            }
        }
    }

    static func mediaMagic(_ d: Data) -> Bool {
        if d.count >= 12, d[d.startIndex + 4..<d.startIndex + 8] == Data("ftyp".utf8) { return true }
        if d.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return true }
        if d.starts(with: Data("ID3".utf8)) || d.starts(with: [0xFF, 0xFB]) { return true }
        if d.starts(with: Data("OggS".utf8)) || d.starts(with: Data("RIFF".utf8)) || d.starts(with: Data("fLaC".utf8)) { return true }
        if d.count >= 189, d[d.startIndex] == 0x47, d[d.startIndex + 188] == 0x47 { return true }   // MPEG-TS
        return false
    }

    static func ext(forMime m: String?) -> String {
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

    /// Throttled progress emitter (called from several threads).
    final class Meter {
        private let lock = NSLock()
        private var bytes: Int64 = 0
        private var last = Date.distantPast
        private let started = Date()
        let total: Int64?
        let base: Double
        let span: Double
        let message: String
        init(total: Int64?, base: Double = 2, span: Double = 93, message: String = "") {
            self.total = total; self.base = base; self.span = span; self.message = message
        }
        func add(_ n: Int64) {
            lock.lock()
            bytes += n
            let now = Date()
            let due = now.timeIntervalSince(last) >= 0.4
            if due { last = now }
            let b = bytes
            lock.unlock()
            if due { emit(b, now: now) }
        }
        func emit(_ b: Int64, now: Date = Date()) {
            let el = max(0.001, now.timeIntervalSince(started))
            var pct = base
            var eta: Double?
            if let t = total, t > 0 { pct = base + span * min(1, Double(b) / Double(t)); eta = Double(t - b) / max(1, Double(b) / el) }
            TXEmit.progress(phase: "downloading", percent: pct, downloaded: b, total: total, speed: Double(b) / el, eta: eta,
                            message: message.isEmpty ? nil : message)
        }
        var current: Int64 { lock.lock(); defer { lock.unlock() }; return bytes }
    }
}

// MARK: Direct file: ledger of verified byte ranges

enum HTFileRecovery {
    struct Probe {
        var url: URL
        var total: Int64?
        var validator: HTValidator
        var rangeOK: Bool
        var contentType: String
    }

    static func probe(_ url: URL, headers: [String: String]) throws -> Probe {
        var h = headers
        h["Range"] = "bytes=0-1023"
        let r = try HTCommon.retryTransient { try TXHTTP.shared.get(url, headers: h, maxBytes: 1024, allowTruncate: true) }
        let ctype = (r.headers["content-type"] ?? "").lowercased()
        if ctype.contains("html") || ctype.contains("json") || ctype.contains("mpegurl") || ctype.contains("dash+xml") || ctype.contains("xml") {
            throw TXFailure.unsupported("영상 파일이 아니라 페이지·재생목록 주소입니다.")
        }
        if let why = TXMedia.sniffDocument(head: r.data.prefix(2048)) { throw TXFailure.unsupported(why) }
        let mediaLike = TXSafety.looksLikeMediaPath(url) || ctype.hasPrefix("video/") || ctype.hasPrefix("audio/")
            || HTCommon.mediaMagic(r.data) || ctype.contains("octet-stream") || ctype.contains("mp4")
        guard mediaLike else { throw TXFailure.unsupported("영상 파일로 보이지 않는 주소입니다.") }
        var total: Int64?
        var rangeOK = false
        if r.status == 206, let cr = r.headers["content-range"], let p = HTFetch.parseContentRange(cr), p.start == 0 {
            total = p.total
            rangeOK = p.total != nil
        } else if let cl = r.headers["content-length"], let n = Int64(cl), n > 0 {
            total = n
        }
        return Probe(url: r.finalURL, total: total, validator: HTValidator(headers: r.headers), rangeOK: rangeOK, contentType: ctype)
    }

    static func run(url: URL, o: TXOptions, tools: (ffmpeg: String, ffprobe: String), headers: [String: String]) throws {
        TXEmit.progress(phase: "analyzing", percent: 0, message: "주소를 확인하는 중입니다...")
        var generation = 0
        var summary = ""
        var partPath = ""
        var probeResult: Probe
        let part = (o.outDir as NSString).appendingPathComponent(".hantool-transfer.part")
        var succeeded = false
        defer { if !succeeded { try? FileManager.default.removeItem(atPath: part) } }
        _ = partPath
        while true {
            probeResult = try probe(url, headers: headers)
            if let t = probeResult.total, let free = TXFiles.freeBytes(at: o.outDir), free < t + 64 * 1024 * 1024 {
                TXDiag.storage("space", needBytes: t + 64 * 1024 * 1024)
                throw TXFailure.filesystem("저장 공간이 부족합니다.")
            }
            do {
                if probeResult.rangeOK, let total = probeResult.total {
                    summary = try transferRanges(probe: probeResult, total: total, part: part, headers: headers, o: o)
                } else {
                    summary = try transferWhole(probe: probeResult, part: part, headers: headers)
                }
                break
            } catch let f as TXFailure where f.code == "source_changed" && generation == 0 {
                // The server's file changed under us: nothing received so far is kept. Start once, cleanly, from the new file.
                generation += 1
                try? FileManager.default.removeItem(atPath: part)
                TXEmit.progress(phase: "analyzing", percent: 1, message: "서버의 원본이 바뀌어 처음부터 다시 받습니다...")
            }
        }
        partPath = part

        let ctype = probeResult.contentType
        let pathExt = probeResult.url.pathExtension.lowercased()
        let ext = (TXSafety.looksLikeMediaPath(probeResult.url) && pathExt != "ts") ? pathExt : HTCommon.ext(forMime: ctype)
        let base = TXFiles.baseName(options: o, url: probeResult.url)
        var finalPath = TXFiles.uniquePath(dir: o.outDir, base: base, ext: ext)
        try FileManager.default.moveItem(atPath: part, toPath: finalPath)
        succeeded = true
        var verifiedOK = false
        defer { if !verifiedOK { try? FileManager.default.removeItem(atPath: finalPath) } }

        if !o.audioOnly, !["mp4", "m4v", "mov"].contains(ext) {
            TXEmit.progress(phase: "converting", percent: 97, message: "MP4로 정리하는 중입니다...")
            let mp4 = TXFiles.uniquePath(dir: o.outDir, base: base, ext: "mp4")
            if (try? TXMedia.remuxToMP4(inputs: [finalPath], dst: mp4, tools: tools, totalDuration: nil)) != nil {
                try? FileManager.default.removeItem(atPath: finalPath)
                finalPath = mp4
            }
        }
        TXEmit.progress(phase: "verifying", percent: 99, message: "받은 파일을 검사하는 중입니다...")
        let probe = try TXInspect.inspectOwn(path: finalPath, workDir: o.outDir, audioOnly: o.audioOnly, expectDuration: nil, tools: tools)
        try TXMedia.emitVerified(path: finalPath, probe: probe, completeness: "hantool " + summary, technique: HanToolTech.id)
        verifiedOK = true
    }

    /// Ledger transfer of a source that answers byte ranges. Returns a short fixed-vocabulary summary (no addresses).
    private static func transferRanges(probe: Probe, total: Int64, part: String, headers: [String: String], o: TXOptions) throws -> String {
        let workers = min(8, max(1, o.workers ?? 4))
        var chunk: Int64 = 4 * 1024 * 1024
        if total < 32 * 1024 * 1024 { chunk = max(256 * 1024, (total / 8 / 65536 + 1) * 65536) }
        if total > 8 * 1024 * 1024 * 1024 { chunk = 16 * 1024 * 1024 }
        let count = Int((total + chunk - 1) / chunk)

        try? FileManager.default.removeItem(atPath: part)
        let fd = open(part, O_RDWR | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { TXDiag.storage("create", errno: errno); throw TXFailure.filesystem("받을 파일을 만들 수 없습니다.") }
        var fdOpen = true
        defer { if fdOpen { close(fd) } }
        guard ftruncate(fd, off_t(total)) == 0 else { TXDiag.storage("reserve", errno: errno, needBytes: total); throw TXFailure.filesystem("저장 공간을 확보하지 못했습니다.") }

        let lock = NSLock()
        var received = Array(repeating: Int64(0), count: count)      // validated prefix of every chunk
        let meter = HTCommon.Meter(total: total, message: "구간 \(count)개를 확인하며 받는 중입니다...")
        let pool = HTLedgerPool(count: count, limits: .init(maxWorkers: workers))
        let url = probe.url
        let validator = probe.validator

        try pool.run { idx in
            let start = Int64(idx) * chunk
            let end = min(total - 1, start + chunk - 1)
            lock.lock(); let have = received[idx]; lock.unlock()
            if start + have > end { return }
            var attempt: HTFetch.Attempt?
            do {
                try HTFetch.shared.fetch(url, expect: .range(start: start + have, end: end, total: total, validator: validator, rangeKnownToWork: true),
                                         fd: fd, offset: start + have, extraHeaders: headers,
                                         progress: { n in meter.add(n) }, attemptOut: { attempt = $0 })
                lock.lock(); received[idx] = end - start + 1; lock.unlock()
            } catch {
                if let a = attempt, a.written > 0 {
                    // The validated prefix stays; only a real step forward (4 KiB or more) resets the give-up counter.
                    lock.lock(); received[idx] += a.written; lock.unlock()
                    if a.written >= 4096 { pool.noteProgress(idx) }
                }
                throw error
            }
        }
        // Every piece is in place. Make sure the file is exactly the announced size and the source is still the same one.
        guard fsync(fd) == 0 else { TXDiag.storage("sync", errno: errno); throw TXFailure.filesystem("받은 파일을 디스크에 기록하지 못했습니다.") }
        close(fd); fdOpen = false
        let size = (try? FileManager.default.attributesOfItem(atPath: part)[.size] as? NSNumber)?.int64Value ?? -1
        guard size == total else { throw TXFailure.incomplete("받은 크기가 서버가 알린 크기와 달라 완성하지 못했습니다.") }
        var again = headers
        again["Range"] = "bytes=0-0"
        let check = try HTCommon.retryTransient { try TXHTTP.shared.get(url, headers: again, maxBytes: 16, allowTruncate: true) }
        if check.status == 206, let cr = check.headers["content-range"], let p = HTFetch.parseContentRange(cr), let t = p.total, t != total {
            throw TXFailure.sourceChanged()
        }
        if !validator.matches(check.headers) { throw TXFailure.sourceChanged() }
        meter.emit(total)
        return "range ledger \(count) pieces, \(pool.repaired) repaired, \(pool.retries) retried, min parallel \(pool.minWorkersSeen)"
    }

    /// A source without ranges (or with unknown length): one body, whole attempts only, length checked against the announced length.
    private static func transferWhole(probe: Probe, part: String, headers: [String: String]) throws -> String {
        let meter = HTCommon.Meter(total: probe.total, message: "파일을 받는 중입니다...")
        var attemptsUsed = 0
        let maxAttempts = 4
        TXDiag.startTrack("file", unit: "whole", total: 1)
        while true {
            try TXCancel.check()
            try? FileManager.default.removeItem(atPath: part)
            let fd = open(part, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { throw TXFailure.filesystem("받을 파일을 만들 수 없습니다.") }
            defer { close(fd) }
            do {
                let n = try HTFetch.shared.fetch(probe.url, expect: .whole, fd: fd, offset: 0, extraHeaders: headers,
                                                 timeout: 30, progress: { meter.add($0) })
                if let t = probe.total, n != t { throw TXFailure.incomplete("받은 크기가 서버가 알린 크기와 달라 다시 받습니다.") }
                guard fsync(fd) == 0 else { TXDiag.storage("sync", errno: errno); throw TXFailure.filesystem("받은 파일을 디스크에 기록하지 못했습니다.") }
                TXDiag.pieceDone("file")
                return "whole body, \(attemptsUsed) retried"
            } catch let f as TXFailure {
                let again = ["network_error", "timeout", "incomplete"].contains(f.code) && attemptsUsed + 1 < maxAttempts
                if f.exit != .cancelled { TXDiag.pieceFailed("file", number: 1, code: f.code, wait: again ? 0.5 * Double(attemptsUsed + 1) : nil) }
                guard ["network_error", "timeout", "incomplete"].contains(f.code), attemptsUsed + 1 < maxAttempts else { throw f }
                attemptsUsed += 1
                usleep(UInt32(500_000 * attemptsUsed))
            }
        }
    }
}

// MARK: Finished HLS playlist: ledger of verified fragments

enum HTHLSRecovery {
    static func run(url: URL, o: TXOptions, tools: (ffmpeg: String, ffprobe: String), headers: [String: String]) throws {
        TXEmit.progress(phase: "analyzing", percent: 0, message: "재생목록을 읽는 중입니다...")
        let first = try HTCommon.retryTransient { try TXHLS.fetchPlaylist(url, headers: headers) }
        guard first.text.contains("#EXTM3U") else { throw TXFailure.unsupported("재생목록이 아닌 주소입니다.") }
        var audioURL: URL?
        var parsed = try TXHLS.parse(first.text, base: first.finalURL)
        if case .master(let master) = parsed {
            let v = TXHLS.pick(master, maxHeight: o.maxHeight)
            audioURL = TXHLS.audioRendition(for: v, in: master)?.uri
            TXEmit.progress(phase: "analyzing", percent: 1, message: "화질을 정했습니다: \(v.height.map { "\($0)p" } ?? "자동")")
            let second = try HTCommon.retryTransient { try TXHLS.fetchPlaylist(v.url, headers: headers) }
            parsed = try TXHLS.parse(second.text, base: second.finalURL)
        }
        guard case .media(let video) = parsed else { throw TXFailure.unsupported("받을 조각 목록을 찾지 못했습니다.") }
        guard video.ended else { throw TXFailure.unsupported("실시간 방송 재생목록이라 이 방식으로 받지 않습니다.") }
        var audio: HLSMedia?
        if let au = audioURL {
            let t = try HTCommon.retryTransient { try TXHLS.fetchPlaylist(au, headers: headers) }
            if case .media(let m) = try TXHLS.parse(t.text, base: t.finalURL) {
                guard m.ended else { throw TXFailure.unsupported("실시간 방송 재생목록이라 이 방식으로 받지 않습니다.") }
                audio = m
            }
        }
        let workers = min(8, max(1, o.workers ?? 6))
        let work = (o.outDir as NSString).appendingPathComponent(".hantool-fragments")
        try? FileManager.default.removeItem(atPath: work)
        try TXFiles.ensureDirectory(work)
        var verifiedOK = false
        var outPath: String?
        defer {
            try? FileManager.default.removeItem(atPath: work)
            if !verifiedOK, let p = outPath { try? FileManager.default.removeItem(atPath: p) }
        }
        let videoSpan = audio == nil ? 94.0 : 66.0
        var stats = (repaired: 0, retries: 0, pieces: 0)
        let v = try transfer(media: video, dir: work, workers: workers, headers: headers, base: 2, span: videoSpan, label: "조각")
        stats.repaired += v.repaired; stats.retries += v.retries; stats.pieces += v.pieces
        let videoRaw = (work as NSString).appendingPathComponent(video.isFragmentedMP4 ? "video.mp4" : "video.ts")
        try TXSegmentTransfer.concatenate(v.parts, to: videoRaw)
        var inputs = [videoRaw]
        if let a = audio {
            let adir = (work as NSString).appendingPathComponent("audio")
            try TXFiles.ensureDirectory(adir)
            let t = try transfer(media: a, dir: adir, workers: workers, headers: headers, base: 2 + videoSpan, span: 94 - videoSpan, label: "음성 조각", track: "audio")
            stats.repaired += t.repaired; stats.retries += t.retries; stats.pieces += t.pieces
            let aRaw = (work as NSString).appendingPathComponent(a.isFragmentedMP4 ? "audio.mp4" : "audio.ts")
            try TXSegmentTransfer.concatenate(t.parts, to: aRaw)
            inputs.append(aRaw)
        }
        let base = TXFiles.baseName(options: o, url: url)
        let dst = TXFiles.uniquePath(dir: o.outDir, base: base, ext: "mp4")
        outPath = dst
        TXEmit.progress(phase: "converting", percent: 97, message: "조각을 하나의 MP4로 합치는 중입니다...")
        try TXMedia.remuxToMP4(inputs: inputs, dst: dst, tools: tools, totalDuration: video.totalDuration)
        try? FileManager.default.removeItem(atPath: work)

        TXEmit.progress(phase: "verifying", percent: 99, message: "받은 파일을 검사하는 중입니다...")
        let probe = try TXInspect.inspectOwn(path: dst, workDir: o.outDir, audioOnly: false,
                                             expectDuration: video.totalDuration, tools: tools)
        try TXMedia.emitVerified(path: dst, probe: probe,
                                 completeness: "hantool fragment ledger \(stats.pieces) pieces, \(stats.repaired) repaired, \(stats.retries) retried",
                                 technique: HanToolTech.id)
        verifiedOK = true
    }

    private static func transfer(media: HLSMedia, dir: String, workers: Int, headers: [String: String],
                                 base: Double, span: Double, label: String, track: String = "video") throws -> (parts: [String], repaired: Int, retries: Int, pieces: Int) {
        var pieces: [HLSSegment] = []
        if let i = media.initSegment { pieces.append(i) }
        pieces.append(contentsOf: media.segments)
        let hasInit = media.initSegment != nil
        let paths = (0..<pieces.count).map { (dir as NSString).appendingPathComponent(String(format: "seg_%06d.part", $0)) }
        let meter = HTCommon.Meter(total: nil, base: base, span: span)
        let pool = HTLedgerPool(count: pieces.count, limits: .init(maxWorkers: workers), track: track, unit: "fragment",
                                firstNumber: hasInit ? 0 : 1,
                                second: { i in hasInit && i == 0 ? nil : pieces.prefix(i).reduce(0) { $0 + $1.duration } })
        let doneLock = NSLock()
        var doneBytes: Int64 = 0
        var lastReport = Date.distantPast
        try pool.run { idx in
            let seg = pieces[idx]
            let path = paths[idx]
            try? FileManager.default.removeItem(atPath: path)
            let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o600)
            guard fd >= 0 else { TXDiag.storage("create", errno: errno); throw TXFailure.filesystem("조각 파일을 만들 수 없습니다.") }
            defer { close(fd) }
            let expect: HTExpect
            if let len = seg.rangeLength, let off = seg.rangeOffset {
                expect = .range(start: off, end: off + len - 1, total: nil, validator: HTValidator(headers: [:]), rangeKnownToWork: false)
            } else {
                expect = .whole
            }
            let n = try HTFetch.shared.fetch(seg.url, expect: expect, fd: fd, offset: 0, extraHeaders: headers, timeout: 30)
            guard n > 0 else { throw TXFailure.network("빈 조각을 받았습니다.") }
            try checkFragment(path: path, size: n)
            doneLock.lock()
            doneBytes += n
            let now = Date()
            let due = now.timeIntervalSince(lastReport) >= 0.4
            if due { lastReport = now }
            let doneCount = pool.doneTotal + 1
            doneLock.unlock()
            if due {
                let frac = Double(doneCount) / Double(max(1, pieces.count))
                TXEmit.progress(phase: "downloading", percent: base + span * frac, downloaded: doneBytes,
                                message: "\(label) \(doneCount)/\(pieces.count)")
            }
        }
        _ = meter
        if hasInit, let why = TXSafety.mp4ProtectionReason(path: paths[0]) { throw TXFailure.protected(why) }
        return (paths, pool.repaired, pool.retries, pieces.count)
    }

    /// A fragment must be media, not a document, and a transport-stream fragment must hold whole packets.
    private static func checkFragment(path: String, size: Int64) throws {
        guard let h = FileHandle(forReadingAtPath: path) else { throw TXFailure.incomplete("받은 조각을 읽을 수 없습니다.") }
        let head = (try? h.read(upToCount: 512)) ?? Data()
        try? h.close()
        let t = String(decoding: head.prefix(64), as: UTF8.self).lowercased()
        if t.contains("<html") || t.contains("<!doctype") || t.hasPrefix("{") {
            throw TXFailure.unsupported("조각 대신 문서가 내려왔습니다.")
        }
        if head.count > 188, head[head.startIndex] == 0x47, head[head.startIndex + 188] == 0x47, size % 188 != 0 {
            throw TXFailure.incomplete("조각이 중간에 끊겨 다시 받습니다.")
        }
    }
}
