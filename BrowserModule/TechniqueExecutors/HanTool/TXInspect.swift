import Foundation
import Darwin

// HanTool Engine: common result inspection.
// One judge for every finished video, whichever executor or engine produced it. It never downloads anything and never
// changes the file. It answers: is the file readable, does it carry real tracks, is it as long as it should be, and do
// the LAST seconds of every track exist and decode (a cut-off tail is the usual silent damage of an interrupted transfer).
//
// False-positive rules (a healthy file is never rejected for looking unusual):
//  * silent audio, a static picture, a single frame video, audio-only files are all normal: nothing here looks at
//    loudness, motion or frame content, only at structure, declared-versus-present length and decode errors;
//  * a track is compared with ITS OWN declared length (a short music track under a longer video is fine);
//  * tools that are missing or time out give `unavailable`, never a defect.

struct TXFinding {
    var code: String        // fixed vocabulary, never an address or a path
    var message: String     // short Korean sentence for the user
    var numbers: [String: Int] = [:]     // whole seconds behind the message (diagnostics only)

    static func whole(_ v: Double) -> Int { v.isFinite ? Int(max(0, min(v, 10_000_000))) : 0 }
}

struct TXInspection {
    var verdict: String     // "ok" | "defect" | "unavailable"
    var findings: [TXFinding] = []
    var duration: Double?
    var tracks: [String] = []     // e.g. "video", "audio"
    var checks: [String] = []     // fixed names of the checks that really ran
}

enum TXInspect {
    static let tailWindow = 12.0
    private static let corruptMarkers = ["invalid data found", "error while decoding", "corrupt", "truncated", "moov atom not found",
                                         "partial file", "error splitting the input", "could not find codec parameters", "missing picture"]

    private struct StreamInfo {
        var index: Int
        var kind: String
        var start: Double?
        var duration: Double?
    }

    private static func num(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }

    /// Light inspection (structure + declared length + tail decode). Used on the output of every other executor and engine.
    static func inspect(path: String, expectDuration: Double?, audioOnly: Bool,
                        tools: (ffmpeg: String, ffprobe: String)) -> TXInspection {
        var result = TXInspection(verdict: "ok")
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            result.verdict = "defect"
            result.findings.append(TXFinding(code: "not_a_file", message: "결과물이 일반 파일이 아닙니다."))
            return result
        }
        if st.st_size <= 0 {
            result.verdict = "defect"
            result.findings.append(TXFinding(code: "empty", message: "결과물 파일 크기가 0바이트입니다."))
            return result
        }

        // 1. Structure.
        guard let probe = try? TXProcess.run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", "file", "-show_entries",
            "format=format_name,duration:stream=index,codec_type,start_time,duration:stream_disposition=attached_pic",
            "-of", "json", "file:" + path], timeout: 90) else {
            result.verdict = "unavailable"
            return result
        }
        if probe.timedOut { result.verdict = "unavailable"; return result }
        result.checks.append("structure")
        guard probe.status == 0, let data = probe.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            result.verdict = "defect"
            result.findings.append(TXFinding(code: "unreadable", message: "영상 구조를 읽을 수 없어 손상되었거나 잘린 파일로 판정했습니다."))
            return result
        }
        let format = root["format"] as? [String: Any] ?? [:]
        let duration = num(format["duration"])
        // Bare audio/video streams (mp3, adts aac, ac3, raw h264 ...) carry no real length: the tool only estimates it from
        // the bit rate, so "the file ends before the declared length" cannot be judged on them.
        let formatNames = Set((format["format_name"] as? String ?? "").split(separator: ",").map(String.init))
        let lengthIsEstimated = !formatNames.isDisjoint(with: ["mp3", "aac", "ac3", "eac3", "dts", "mpegvideo", "h264", "hevc", "mp2", "mpeg"])
        result.duration = duration
        var streams: [StreamInfo] = []
        for s in root["streams"] as? [[String: Any]] ?? [] {
            let kind = s["codec_type"] as? String ?? ""
            guard kind == "video" || kind == "audio" else { continue }
            let attached = ((s["disposition"] as? [String: Any])?["attached_pic"] as? NSNumber)?.intValue == 1
            if attached { continue }
            streams.append(StreamInfo(index: (s["index"] as? NSNumber)?.intValue ?? 0, kind: kind,
                                      start: num(s["start_time"]), duration: num(s["duration"])))
        }
        result.tracks = Array(Set(streams.map { $0.kind })).sorted()
        if streams.isEmpty {
            result.verdict = "defect"
            result.findings.append(TXFinding(code: "no_tracks", message: "재생 가능한 영상·음성 트랙이 없습니다."))
            return result
        }
        if audioOnly && !streams.contains(where: { $0.kind == "audio" }) {
            result.verdict = "defect"
            result.findings.append(TXFinding(code: "no_audio", message: "음원을 받으려 했지만 오디오 트랙이 없습니다."))
            return result
        }

        // 2. Length against what the caller expects (playlist length, extractor length). Only when the caller knows it.
        if let expected = expectDuration, expected > 0, let d = duration {
            result.checks.append("expected_duration")
            if d < expected * 0.95 - 1 {
                result.findings.append(TXFinding(code: "short_duration",
                    message: "영상 길이(\(Int(d))초)가 예상 길이(\(Int(expected))초)보다 짧아 끝부분이 빠진 것으로 보입니다.",
                    numbers: ["expectedSec": TXFinding.whole(expected), "actualSec": TXFinding.whole(d)]))
            }
        }

        // 3. Last seconds of every track: present, and as long as the track itself declares.
        guard let total = duration, total > 0 else {
            result.checks.append("tail_unknown_duration")
            result.verdict = result.findings.isEmpty ? "ok" : "defect"
            return result
        }
        let from = total > tailWindow * 2 ? total - tailWindow : 0
        var lastEnds: [Double] = []
        let judgeTail = !lengthIsEstimated
        var anyTailRead = false
        for s in streams {
            let r = try? TXProcess.run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", "file", "-select_streams", "\(s.index)",
                "-read_intervals", String(format: "%.3f%%", from), "-show_entries", "packet=pts_time,dts_time,duration_time",
                "-of", "csv=p=0", "file:" + path], timeout: 120)
            guard let out = r, !out.timedOut, out.status == 0 else { continue }
            anyTailRead = true
            var last: Double?
            for line in out.stdout.split(separator: "\n") {
                let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 1 else { continue }
                let t = Double(f[0]) ?? (f.count > 1 ? Double(f[1]) : nil)
                guard let pts = t, pts.isFinite else { continue }
                let dur = f.count > 2 ? (Double(f[2]) ?? 0) : 0
                last = max(last ?? -Double.infinity, pts + max(0, dur))
            }
            if let l = last { lastEnds.append(l) }
            // Only a track that declares its own length can be judged on its own (mp4/mov); others share the file length.
            if judgeTail, let sd = s.duration, sd > 0 {
                let declaredEnd = (s.start ?? 0) + sd
                let tol = max(2.5, declaredEnd * 0.02)
                if last == nil || last! + tol < declaredEnd {
                    result.findings.append(TXFinding(code: "tail_truncated_" + s.kind,
                        message: (s.kind == "video" ? "영상" : "음성") + " 트랙의 끝부분이 빠져 있습니다. (선언 \(Int(declaredEnd))초, 실제 \(Int(last ?? 0))초)",
                        numbers: ["expectedSec": TXFinding.whole(declaredEnd), "actualSec": TXFinding.whole(last ?? 0)]))
                }
            }
        }
        if anyTailRead && judgeTail {
            result.checks.append("tail_packets")
            // File-level: the file says it lasts `total`, but nothing at all reaches near the end.
            if let best = lastEnds.max(), best + max(2.5, total * 0.02) < total,
               !result.findings.contains(where: { $0.code.hasPrefix("tail_truncated_") }) {
                result.findings.append(TXFinding(code: "tail_truncated_media",
                    message: "파일이 알리는 길이(\(Int(total))초)의 끝까지 내용이 이어지지 않습니다. (실제 \(Int(best))초)",
                    numbers: ["expectedSec": TXFinding.whole(total), "actualSec": TXFinding.whole(best)]))
            }
        }

        // 3b. Holes inside the timeline. Audio is dense (even silence is stored as packets), so a stretch of seconds without
        // any audio packet means that part of the media never arrived (a skipped fragment). Video is not judged alone:
        // a still picture may legitimately store no frames for a long time. Opus (DTX) may pause packets on purpose.
        if let a = streams.first(where: { $0.kind == "audio" }), !streams.isEmpty {
            let scan = try? TXProcess.run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", "file", "-select_streams", "\(a.index)",
                "-show_entries", "packet=pts_time,duration_time:stream=codec_name", "-of", "csv=p=0", "file:" + path], timeout: 180)
            if let out = scan, !out.timedOut, out.status == 0 {
                var pts: [(Double, Double)] = []
                var codec = ""
                for line in out.stdout.split(separator: "\n") {
                    let f = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                    if f.count == 1, Double(f[0]) == nil { codec = f[0]; continue }
                    guard let t = Double(f[0]), t.isFinite else { continue }
                    pts.append((t, f.count > 1 ? (Double(f[1]) ?? 0) : 0))
                }
                if codec != "opus", pts.count > 2 {
                    result.checks.append("audio_timeline")
                    pts.sort { $0.0 < $1.0 }
                    var missing = 0.0
                    var firstGap: Double?
                    for i in 1..<pts.count {
                        // Distance between neighbouring packet times (a muxer may stretch the declared duration of the packet
                        // before a hole over the whole hole, so only the times themselves are trusted).
                        let gap = pts[i].0 - pts[i - 1].0
                        if gap > 3.0 { missing += gap; if firstGap == nil { firstGap = pts[i - 1].0 } }
                    }
                    if missing > 0 {
                        result.findings.append(TXFinding(code: "timeline_gap",
                            message: "음성이 이어지지 않는 빈 구간이 모두 약 \(Int(missing.rounded()))초 있어 중간 구간이 빠진 것으로 보입니다. (첫 빈 구간 \(Int(firstGap ?? 0))초 근처)",
                            numbers: ["gapSec": TXFinding.whole(missing), "atSec": TXFinding.whole(firstGap ?? 0)]))
                    }
                }
            }
        }

        // 4. The last seconds really decode (cut-off or damaged data at the end shows up as decode errors).
        let decode = try? TXProcess.run(tools.ffmpeg, ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file",
            "-ss", String(format: "%.3f", from), "-i", "file:" + path, "-map", "0:v:0?", "-map", "0:a:0?", "-f", "null", "-"],
            timeout: 240, captureStdout: false)
        if let d = decode, !d.timedOut {
            result.checks.append("tail_decode")
            let err = d.stderr.lowercased()
            if d.status != 0 || corruptMarkers.contains(where: { err.contains($0) }) {
                result.findings.append(TXFinding(code: "tail_decode_error",
                    message: "영상 끝부분을 끝까지 재생(디코딩)하지 못해 잘렸거나 손상된 파일로 판정했습니다."))
            }
        }
        result.verdict = result.findings.isEmpty ? "ok" : "defect"
        return result
    }

    /// Own transfers: the engine-equivalent full check first (document sniff, protection marks, full decode), then the
    /// same inspection every other result gets, so a HanTool Engine result is never judged more leniently.
    static func inspectOwn(path: String, workDir: String, audioOnly: Bool, expectDuration: Double?,
                           tools: (ffmpeg: String, ffprobe: String)) throws -> TXProbe {
        let probe = try TXMedia.verify(path: path, workDir: workDir, audioOnly: audioOnly, tools: tools)
        var r = inspect(path: path, expectDuration: expectDuration, audioOnly: audioOnly, tools: tools)
        if !audioOnly { TXTailCheck.apply(to: &r, path: path, tools: tools) }   // content check: a cut-off delivery is not fixed by receiving it again
        TXDiag.inspected(verdict: r.verdict, findings: r.findings.map { ["code": $0.code, "numbers": $0.numbers] }, checks: r.checks, tracks: r.tracks)
        if r.verdict == "defect" {
            let why = r.findings.map { $0.message }.joined(separator: " ")
            throw TXFailure.incomplete("받은 파일 검사에서 문제가 확인되어 저장하지 않았습니다. " + why)
        }
        return probe
    }

    static func emit(_ r: TXInspection) {
        var payload: [String: Any] = [
            "verdict": r.verdict,
            "findings": r.findings.map { ["code": $0.code, "message": $0.message, "numbers": $0.numbers] },
            "tracks": r.tracks,
            "checks": r.checks,
        ]
        if let d = r.duration { payload["duration"] = d }
        TXEmit.event("inspected", payload)
    }
}
