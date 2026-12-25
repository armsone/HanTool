import Foundation
import Darwin

// HanTool Engine: one extra, content-based check of the common file inspection (`--inspect-file … --tail-check`).
// It only reads the finished local file: it never downloads, never contacts a server and never changes the file. It looks
// at what is IN the file, never at where it came from.
//
// A file whose picture AND sound both stay frozen/silent from some point to the end (at least 60 s and at least half of
// the video) is a truncated or placeholder delivery: the container announces a long video but only its first part is
// real (the same rule `engine.py` applies to FC2 results, here for every finished file). Guards against false alarms:
//   * both a picture and a sound track must exist (a silent video or a picture-less audio file is never judged);
//   * the part before the freeze must be at least 10 s long (a file that is a still picture with silence from its first
//     seconds on is a normal still/slide video, not a cut-off one);
//   * a short file (under 60 s) is never judged;
//   * a check that cannot finish (tool missing, timeout) adds no verdict at all: the general inspection stands alone.

enum TXTailCheck {
    static let minTail = 60.0
    static let minLeadIn = 10.0

    static func apply(to r: inout TXInspection, path: String, tools: (ffmpeg: String, ffprobe: String)) {
        guard r.verdict != "defect", r.tracks.contains("video"), r.tracks.contains("audio"),
              let dur = r.duration, dur >= minTail else { return }
        var st = stat()
        let size = lstat(path, &st) == 0 ? Int(st.st_size) : 0
        let timeout = TimeInterval(min(600, 120 + size / (4 * 1024 * 1024) * 5))
        guard let p = try? TXProcess.run(tools.ffmpeg, ["-nostdin", "-nostats", "-v", "info", "-protocol_whitelist", "file",
                                                        "-i", "file:" + path,
                                                        "-vf", "scale=128:72,freezedetect=n=-50dB:d=5",
                                                        "-af", "silencedetect=n=-55dB:d=5",
                                                        "-f", "null", "-"], timeout: timeout, captureStdout: false),
              !p.timedOut, p.status == 0 else {
            r.checks.append("tail_check_skipped")
            return
        }
        r.checks.append("tail_check")
        var freezeOpen: Double?, lastFreeze: (Double, Double)?
        var silenceOpen: Double?, lastSilence: (Double, Double)?
        func value(_ key: String, in line: Substring) -> Double? {
            guard let range = line.range(of: key + ":") else { return nil }
            let rest = line[range.upperBound...].drop(while: { $0 == " " })
            return Double(rest.prefix(while: { $0.isNumber || $0 == "." }))
        }
        for line in (p.stderr + "\n" + p.stdout).split(separator: "\n") {
            if let v = value("freeze_start", in: line) { freezeOpen = v; continue }
            if let v = value("freeze_end", in: line) { if let o = freezeOpen { lastFreeze = (o, v); freezeOpen = nil }; continue }
            if let v = value("silence_start", in: line) { silenceOpen = v; continue }
            if let v = value("silence_end", in: line) { if let o = silenceOpen { lastSilence = (o, v); silenceOpen = nil }; continue }
        }
        // A freeze/silence still open at the end, or one that ended within the last 2 s, runs to the end.
        let freezeStart = freezeOpen ?? ((lastFreeze.map { $0.1 >= dur - 2.0 } ?? false) ? lastFreeze?.0 : nil)
        let silenceStart = silenceOpen ?? ((lastSilence.map { $0.1 >= dur - 2.0 } ?? false) ? lastSilence?.0 : nil)
        guard let f = freezeStart, let s = silenceStart else { return }
        let start = max(f, s)
        let common = dur - start
        if start >= minLeadIn, common >= minTail, common >= dur * 0.5 {
            r.verdict = "defect"
            r.findings.append(TXFinding(code: "frozen_silent_tail",
                message: "약 \(Int(start.rounded()))초부터 끝까지 화면과 소리가 멈춰 있어 영상 전체가 아니라 앞부분만 받아진 파일로 보입니다.",
                numbers: ["atSec": TXFinding.whole(start), "actualSec": TXFinding.whole(dur)]))
        }
    }
}
