import Foundation

// htd-tech-flixmate
// Technique: "plan -> FFmpeg does the network read and the container work -> finalise".
// The address is handed to FFmpeg's own demuxers (progressive file, HLS or DASH manifest): FFmpeg reads the source,
// and the plan decides whether it merges separate video+audio inputs, converts the container, or passes the streams
// through unchanged. Manifests are scanned first and refused when encrypted/DRM-marked; the `crypto` protocol is not
// whitelisted for FFmpeg, so even a missed marker could not be decrypted. The queue is explicit: items run one at a time.

@main
struct FlixmateTech: TXTechnique {
    static let id = "flixmate"
    static let summary = "FFmpeg-driven pipeline: plan (merge / convert / passthrough), FFmpeg network input, finalise"
    static let accepts = ["direct media address (any container FFmpeg reads)", "HLS playlist", "DASH manifest without protection"]
    static func main() { TXMain.start(FlixmateTech.self) }

    enum Plan: String { case merge, convert, passthrough }

    struct Item {
        var inputs: [URL]
        var plan: Plan
        var duration: Double?
    }

    static func run(_ o: TXOptions) throws {
        let url = try TXSafety.validateInput(o.url)
        let tools = try TXMedia.requireTools(o.toolsDir)
        try TXFiles.ensureDirectory(o.outDir)
        var headers: [String: String] = [:]
        if let r = o.referer { headers["Referer"] = r }

        TXEmit.progress(phase: "analyzing", percent: 0, message: "받을 방법을 정하는 중입니다...")
        // Queue: planned items run strictly one after another.
        var queue: [Item] = []
        queue.append(try plan(url: url, options: o, headers: headers, tools: tools))
        var last: (String, TXProbe)?
        for (n, item) in queue.enumerated() {
            TXEmit.event("processing", ["message": item.plan == .merge ? "영상과 음성을 합치는 중..." : "FFmpeg로 받는 중..."])
            last = try execute(item, index: n, count: queue.count, options: o, tools: tools, url: url, headers: headers)
        }
        guard let (path, probe) = last else { throw TXFailure.unsupported("받을 항목이 없습니다.") }
        try TXMedia.emitVerified(path: path, probe: probe, completeness: "flixmate ffmpeg pipeline finished", technique: id)
    }

    // MARK: Plan

    static func plan(url: URL, options o: TXOptions, headers: [String: String], tools: (ffmpeg: String, ffprobe: String)) throws -> Item {
        if TXSafety.isHLSPath(url) {
            let t = try TXHLS.fetchPlaylist(url, headers: headers)
            if let why = TXSafety.hlsProtection(t.text) { throw TXFailure.protected(why) }
            switch try TXHLS.parse(t.text, base: t.finalURL) {
            case .master(let m):
                let v = TXHLS.pick(m, maxHeight: o.maxHeight)
                if let a = TXHLS.audioRendition(for: v, in: m)?.uri { return Item(inputs: [v.url, a], plan: .merge, duration: nil) }
                return Item(inputs: [v.url], plan: .convert, duration: nil)
            case .media(let media):
                guard media.ended else { throw TXFailure.unsupported("실시간 방송 재생목록이라 이 방식으로 받지 않습니다.") }
                return Item(inputs: [t.finalURL], plan: .convert, duration: media.totalDuration)
            }
        }
        if TXSafety.isDASHPath(url) {
            let t = try TXHTTP.shared.get(url, headers: headers, maxBytes: 4 * 1024 * 1024)
            let text = String(decoding: t.data, as: UTF8.self)
            if let why = TXSafety.dashProtection(text) { throw TXFailure.protected(why) }
            if text.contains("type=\"dynamic\"") { throw TXFailure.unsupported("실시간 방송 목록이라 이 방식으로 받지 않습니다.") }
            return Item(inputs: [t.finalURL], plan: .merge, duration: nil)
        }
        // Progressive address: FFmpeg's own prober reads it (its own client, its own identity), so a manifest hidden
        // behind a plain address or a page that is not media is recognised without any other HTTP client.
        let r = try TXProcess.run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", Self.whitelist, "-show_entries",
                                                  "format=format_name,duration", "-of", "json"] + headerArgs(headers) + [url.absoluteString],
                                  timeout: 60)
        if r.status != 0 {
            let err = r.stderr.lowercased()
            if err.contains("401") || err.contains("403") || err.contains("forbidden") || err.contains("unauthorized") {
                throw TXFailure.auth("서버가 접근을 허용하지 않아 중단합니다. (HTTP 403)", status: 403)
            }
            if err.contains("429") { throw TXFailure.blocked("요청이 너무 많아 서버가 거절했습니다. (HTTP 429)", status: 429) }
            if err.contains("404") || err.contains("invalid data") || err.contains("not found") {
                throw TXFailure.unsupported("영상이 아니라 문서가 내려오거나 없는 주소입니다.")
            }
            if r.timedOut { throw TXFailure.timeout("FFmpeg 확인 시간이 초과되었습니다.") }
            throw TXFailure.network("FFmpeg가 서버에 닿지 못했습니다.", detail: String(r.stderr.suffix(160)))
        }
        var probedDuration: Double?
        if let d = r.stdout.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let f = j["format"] as? [String: Any] {
            let name = (f["format_name"] as? String) ?? ""
            if name.contains("hls") || name.contains("dash") || name.contains("applehttp") {
                throw TXFailure.unsupported("재생목록 주소는 .m3u8 주소로 지정해야 합니다.")
            }
            if let ds = f["duration"] as? String { probedDuration = Double(ds) }
        }
        let ext = url.pathExtension.lowercased()
        let plan: Plan = ["mp4", "m4v", "mov"].contains(ext) ? .passthrough : .convert
        return Item(inputs: [url], plan: plan, duration: probedDuration)
    }

    // MARK: Execute

    static func execute(_ item: Item, index: Int, count: Int, options o: TXOptions, tools: (ffmpeg: String, ffprobe: String),
                        url: URL, headers: [String: String]) throws -> (String, TXProbe) {
        let base = TXFiles.baseName(options: o, url: url)
        let ext = o.audioOnly ? "m4a" : "mp4"
        let tmp = (o.outDir as NSString).appendingPathComponent(".flixmate-\(index).\(ext)")
        try? FileManager.default.removeItem(atPath: tmp)
        var finished = false
        defer { if !finished { try? FileManager.default.removeItem(atPath: tmp) } }

        // Source duration for the percentage (FFmpeg reads the manifest itself; this is only for progress).
        var duration = item.duration
        if duration == nil, let first = item.inputs.first {
            let r = try? TXProcess.run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", Self.whitelist, "-show_entries", "format=duration",
                                                       "-of", "default=nw=1:nk=1"] + headerArgs(headers) + [first.absoluteString], timeout: 60)
            if let r, r.status == 0, let d = Double(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) { duration = d }
        }

        func buildArgs(transcode: Bool) -> [String] {
            var args = ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-nostats", "-protocol_whitelist", Self.whitelist]
            for u in item.inputs {
                args += headerArgs(headers)
                args += ["-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "5"]
                args += ["-i", u.absoluteString]
            }
            if o.audioOnly {
                args += ["-map", "0:a:0?", "-vn", "-c:a", "aac", "-b:a", "192k"]
                return args + ["-f", "ipod", tmp]
            }
            if item.inputs.count > 1 && item.plan == .merge && !TXSafety.isDASHPath(url) {
                args += ["-map", "0:v:0", "-map", "1:a:0"]
            } else {
                args += ["-map", "0:v:0?", "-map", "0:a:0?"]
            }
            if transcode {
                // Convert plan when the streams cannot be carried by MP4 as they are (e.g. VP8/Vorbis): H.264 + AAC.
                args += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "21", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "160k"]
            } else {
                args += ["-c", "copy"]
            }
            return args + ["-movflags", "+faststart", "-f", "mp4", tmp]
        }

        var lastPct = -1.0
        let started = Date()
        func runFF(transcode: Bool) throws -> TXProcessResult {
            let began = Date()
            let result = try TXProcess.run(tools.ffmpeg, buildArgs(transcode: transcode), timeout: 6 * 3600, captureStdout: false) { line in
                if line.hasPrefix("out_time_us="), let us = Double(line.dropFirst("out_time_us=".count)), let d = duration, d > 0 {
                    let sec = us / 1_000_000
                    let pct = min(97, max(1, sec / d * 100))
                    if pct - lastPct >= 1 {
                        lastPct = pct
                        let el = max(0.001, Date().timeIntervalSince(started))
                        TXEmit.progress(phase: "downloading", percent: pct, speed: nil, eta: sec > 0 ? (d - sec) / (sec / el) : nil,
                                        message: item.plan == .merge ? "영상과 음성을 받아 합치는 중..." : "FFmpeg로 받는 중...")
                    }
                }
            }
            TXDiag.merge(inputs: item.inputs.count, op: transcode ? "transcode" : "copy", status: result.status,
                         signaled: result.signaled, timedOut: result.timedOut, since: began)
            return result
        }
        var r = try runFF(transcode: false)
        if r.status != 0, !o.audioOnly, r.stderr.lowercased().contains("not currently supported in container")
            || r.stderr.lowercased().contains("could not write header") {
            try? FileManager.default.removeItem(atPath: tmp)
            TXEmit.event("processing", ["message": "MP4가 담을 수 없는 형식이라 H.264/AAC로 변환합니다..."])
            lastPct = -1
            r = try runFF(transcode: true)
        }
        if r.status != 0 {
            try? FileManager.default.removeItem(atPath: tmp)
            let err = r.stderr.lowercased()
            if err.contains("401") || err.contains("403") || err.contains("forbidden") || err.contains("unauthorized") {
                throw TXFailure.auth("서버가 접근을 허용하지 않아 중단합니다. (HTTP 403)", status: 403)
            }
            if err.contains("429") { throw TXFailure.blocked("요청이 너무 많아 서버가 거절했습니다. (HTTP 429)", status: 429) }
            if err.contains("404") || err.contains("invalid data found") || err.contains("not found") || err.contains("protocol not found") || err.contains("could not find codec") {
                throw TXFailure.unsupported("FFmpeg가 이 주소를 읽지 못했습니다.", detail: String(r.stderr.suffix(160)))
            }
            if err.contains("not currently supported in container") || err.contains("could not write header") {
                throw TXFailure.unsupported("FFmpeg가 이 형식을 MP4로 옮기지 못했습니다.", detail: String(r.stderr.suffix(160)))
            }
            if err.contains("encrypt") || err.contains("crypto") || err.contains("drm") {
                throw TXFailure.protected("암호화된 스트림이라 받지 않습니다.")
            }
            if r.timedOut { throw TXFailure.timeout("FFmpeg 전송 시간이 초과되었습니다.") }
            throw TXFailure.network("FFmpeg 전송이 끝나기 전에 끊어졌습니다.", detail: String(r.stderr.suffix(160)))
        }
        let dst = TXFiles.uniquePath(dir: o.outDir, base: base, ext: ext)
        try FileManager.default.moveItem(atPath: tmp, toPath: dst)
        var verifiedOK = false
        defer { if !verifiedOK { try? FileManager.default.removeItem(atPath: dst) } }

        TXEmit.progress(phase: "verifying", percent: 99, message: "받은 파일을 확인하는 중입니다...")
        let probe = try TXMedia.verify(path: dst, workDir: o.outDir, audioOnly: o.audioOnly, tools: tools)
        if let want = duration, let got = probe.duration, want > 0, got < want * 0.95 - 1 {
            try? FileManager.default.removeItem(atPath: dst)
            throw TXFailure.incomplete("받은 영상 길이가 원본보다 짧아 완성하지 못했습니다.")
        }
        verifiedOK = true
        finished = true
        return (dst, probe)
    }

    /// Network protocols FFmpeg may use. `crypto` is deliberately absent: encrypted segments cannot be read.
    static let whitelist = "file,http,https,tcp,tls"

    static func headerArgs(_ h: [String: String]) -> [String] {
        // FFmpeg keeps its own client identity; only the referer the caller gave is passed on.
        guard let r = h["Referer"] else { return [] }
        return ["-headers", "Referer: \(r)\r\n"]
    }
}
