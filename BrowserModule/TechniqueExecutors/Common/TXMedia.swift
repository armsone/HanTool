import Foundation
import Darwin

// Tools (ffmpeg/ffprobe), child processes, and the same output checks the engine applies before it says "verified":
// owned regular file, non-empty, not an HTML/JSON/text/image document, readable media structure with real tracks,
// full decode without errors, and no protection marks. Only after that is `verified` emitted for the app.

enum TXTools {
    static func locate(_ name: String, toolsDir: String?) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let d = toolsDir { candidates.append((d as NSString).appendingPathComponent(name)) }
        if let d = ProcessInfo.processInfo.environment["HTD_TOOLS_DIR"], !d.isEmpty {
            candidates.append((d as NSString).appendingPathComponent(name))
        }
        // Next to / inside the app bundle: <app>/Contents/Helpers/TechniqueExecutors/<exe> -> <app>/Contents/Resources/...
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var dir = exe.deletingLastPathComponent()
        for _ in 0..<5 {
            for runtime in ["EngineRuntime", "StableEngineRuntime"] {
                candidates.append(dir.appendingPathComponent("Resources/\(runtime)/_internal/tools/\(name)").path)
            }
            dir = dir.deletingLastPathComponent()
        }
        candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "/usr/bin/\(name)"]
        for c in candidates where fm.isExecutableFile(atPath: c) { return c }
        return nil
    }
}

struct TXProcessResult {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut: Bool
    var signaled = false
}

enum TXProcess {
    /// Runs a child to completion (same process group as us, so the app's group sweep also reaches it).
    /// `onLine` receives stdout lines as they arrive. Cancel terminates the child.
    static func run(_ exe: String, _ args: [String], timeout: TimeInterval, captureStdout: Bool = true,
                    stdin: Data? = nil, environment: [String: String]? = nil,
                    onLine: ((String) -> Void)? = nil) throws -> TXProcessResult {
        try TXCancel.check()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let inPipe = Pipe()
        p.standardInput = stdin != nil ? inPipe : FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        for (k, v) in environment ?? [:] { env[k] = v }
        p.environment = env
        var outData = Data(), errData = Data()
        let lock = NSLock()
        var partial = ""
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { return }
            lock.lock()
            if captureStdout && outData.count < 8_000_000 { outData.append(d) }
            if let onLine {
                partial += String(decoding: d, as: UTF8.self)
                while let r = partial.range(of: "\n") {
                    let line = String(partial[partial.startIndex..<r.lowerBound])
                    partial.removeSubrange(partial.startIndex..<r.upperBound)
                    lock.unlock(); onLine(line); lock.lock()
                }
            }
            lock.unlock()
        }
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { return }
            lock.lock(); if errData.count < 2_000_000 { errData.append(d) }; lock.unlock()
        }
        do { try p.run() } catch {
            throw TXFailure.unsupported("외부 도구를 실행하지 못했습니다.")
        }
        if let stdin {
            try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
            try? inPipe.fileHandleForWriting.close()
        }
        TXCancel.onCancel { if p.isRunning { p.terminate() } }
        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while p.isRunning {
            if Date() > deadline { timedOut = true; p.terminate(); break }
            usleep(50_000)
        }
        p.waitUntilExit()
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        outData.append((try? out.fileHandleForReading.readToEnd()) ?? Data())
        errData.append((try? err.fileHandleForReading.readToEnd()) ?? Data())
        lock.unlock()
        if TXCancel.requested { throw TXFailure.cancelled() }
        TXDiag.toolEnded(exe, status: p.terminationStatus, signaled: p.terminationReason == .uncaughtSignal, timedOut: timedOut)
        return TXProcessResult(status: p.terminationStatus, stdout: String(decoding: outData, as: UTF8.self),
                               stderr: String(decoding: errData, as: UTF8.self), timedOut: timedOut,
                               signaled: p.terminationReason == .uncaughtSignal)
    }
}

struct TXProbe {
    var formatName = ""
    var duration: Double?
    var width: Int?
    var height: Int?
    var vcodec: String?
    var acodec: String?
    var hasVideo = false
    var hasAudio = false
}

enum TXMedia {
    private static let badContainers: Set<String> = ["image2", "png_pipe", "jpeg_pipe", "gif", "webp_pipe", "bmp_pipe", "tiff_pipe", "svg_pipe", "ico", "pdf", "tty", "ass", "srt", "webvtt", "microdvd"]
    private static let corruptMarkers = ["invalid data found", "error while decoding", "corrupt", "truncated", "moov atom not found",
                                         "partial file", "error splitting the input", "could not find codec parameters", "missing picture", "non-monotonous"]

    static func requireTools(_ toolsDir: String?) throws -> (ffmpeg: String, ffprobe: String) {
        guard let ff = TXTools.locate("ffmpeg", toolsDir: toolsDir), let fp = TXTools.locate("ffprobe", toolsDir: toolsDir) else {
            throw TXFailure.unsupported("ffmpeg/ffprobe를 찾을 수 없어 이 방식을 쓸 수 없습니다.")
        }
        return (ff, fp)
    }

    /// First bytes look like a document, not media.
    static func sniffDocument(head: Data) -> String? {
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "영상 파일 대신 PNG 이미지가 저장되었습니다." }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "영상 파일 대신 JPEG 이미지가 저장되었습니다." }
        if head.starts(with: Data("GIF8".utf8)) { return "영상 파일 대신 GIF 이미지가 저장되었습니다." }
        if head.starts(with: Data("%PDF".utf8)) { return "영상 파일 대신 PDF 문서가 저장되었습니다." }
        if head.starts(with: Data("PK\u{3}\u{4}".utf8)) { return "영상 파일 대신 압축 파일이 저장되었습니다." }
        var body = head
        if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = body.dropFirst(3) }
        let text = String(decoding: body.prefix(2048), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for p in ["<!doctype", "<html", "<head", "<body", "<script", "<?xml", "<svg", "<error", "#extm3u"] where text.hasPrefix(p) {
            return "영상 파일 대신 HTML/XML/재생목록 문서가 저장되었습니다."
        }
        if text.hasPrefix("{") || text.hasPrefix("[") { return "영상 파일 대신 JSON 응답이 저장되었습니다." }
        let sample = body.prefix(2048)
        if !sample.isEmpty, !sample.contains(0), Double(sample.filter { ($0 >= 32 && $0 < 127) || $0 == 9 || $0 == 10 || $0 == 13 || $0 >= 0xC2 }.count) >= 0.97 * Double(sample.count) {
            return "영상 파일 대신 텍스트 문서가 저장되었습니다."
        }
        return nil
    }

    static func probe(path: String, tools: (ffmpeg: String, ffprobe: String)) throws -> TXProbe {
        let r = try TXProcess.run(tools.ffprobe, ["-v", "error", "-protocol_whitelist", "file", "-show_entries",
            "format=format_name,duration,size:stream=index,codec_type,codec_name,width,height,duration:stream_disposition=attached_pic",
            "-of", "json", "file:" + path], timeout: 60)
        if r.timedOut { throw TXFailure.verification("ffprobe 확인 시간이 초과되어 마치지 못했습니다.", incomplete: true) }
        guard r.status == 0, let data = r.stdout.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TXFailure.verification("미디어 구조를 읽을 수 없어 손상되었거나 영상이 아닌 파일로 판정했습니다.")
        }
        var p = TXProbe()
        let fmt = root["format"] as? [String: Any] ?? [:]
        p.formatName = (fmt["format_name"] as? String) ?? ""
        if let d = fmt["duration"] as? String, let v = Double(d) { p.duration = v }
        let streams = root["streams"] as? [[String: Any]] ?? []
        for s in streams {
            let kind = s["codec_type"] as? String
            let attached = ((s["disposition"] as? [String: Any])?["attached_pic"] as? NSNumber)?.intValue == 1
            if kind == "video", !attached, !p.hasVideo {
                p.hasVideo = true
                p.vcodec = s["codec_name"] as? String
                p.width = (s["width"] as? NSNumber)?.intValue
                p.height = (s["height"] as? NSNumber)?.intValue
            } else if kind == "audio", !p.hasAudio {
                p.hasAudio = true
                p.acodec = s["codec_name"] as? String
            }
        }
        return p
    }

    /// Engine-equivalent verification of the produced file. Throws on failure; returns the probe on success.
    static func verify(path: String, workDir: String, audioOnly: Bool, tools: (ffmpeg: String, ffprobe: String),
                       decodeTimeoutCeiling: Double = 900) throws -> TXProbe {
        let fm = FileManager.default
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1, st.st_uid == geteuid() else {
            throw TXFailure.verification("산출물이 일반 파일이 아닙니다.")
        }
        let realRoot = URL(fileURLWithPath: workDir).resolvingSymlinksInPath().path
        let realParent = URL(fileURLWithPath: (path as NSString).deletingLastPathComponent).resolvingSymlinksInPath().path
        guard realParent == realRoot || realParent.hasPrefix(realRoot + "/") else {
            throw TXFailure.verification("산출물이 작업 폴더 밖에 있습니다.")
        }
        guard st.st_size > 0 else { throw TXFailure.verification("산출물 파일 크기가 0바이트입니다.") }
        guard let h = FileHandle(forReadingAtPath: path) else { throw TXFailure.verification("산출물을 열 수 없습니다.") }
        let head = (try? h.read(upToCount: 4096)) ?? Data()
        try? h.close()
        if let why = sniffDocument(head: head) { throw TXFailure.verification(why) }
        _ = fm
        if let why = TXSafety.mp4ProtectionReason(path: path) { throw TXFailure.protected(why) }

        let p = try probe(path: path, tools: tools)
        if !Set(p.formatName.split(separator: ",").map(String.init)).isDisjoint(with: badContainers) {
            throw TXFailure.verification("영상 컨테이너가 아니라 이미지/문서 형식(\(p.formatName))입니다.")
        }
        if audioOnly {
            guard p.hasAudio else { throw TXFailure.verification("음원을 받으려 했지만 산출물에 오디오 트랙이 없습니다.") }
        } else if !p.hasVideo && !p.hasAudio {
            throw TXFailure.verification("산출물에 재생 가능한 영상/오디오 트랙이 없습니다.")
        }
        let timeout = min(decodeTimeoutCeiling, 120.0 + Double(st.st_size / (4 * 1024 * 1024)) * 5.0)
        let d = try TXProcess.run(tools.ffmpeg, ["-nostdin", "-v", "error", "-xerror", "-protocol_whitelist", "file", "-i", "file:" + path,
                                                 "-map", "0:v?", "-map", "0:a?", "-f", "null", "-"], timeout: timeout, captureStdout: false)
        if d.timedOut { throw TXFailure.verification("전체 디코딩 확인 시간이 초과되어 마치지 못했습니다.", incomplete: true) }
        let err = d.stderr.lowercased()
        if d.status != 0 || corruptMarkers.contains(where: { err.contains($0) }) {
            throw TXFailure.verification("미디어 전체 디코딩에 실패하여 손상되었거나 잘린 파일로 판정했습니다.")
        }
        return p
    }

    /// Emits the engine-compatible `verified` terminal event (the app validates path and size again itself).
    static func emitVerified(path: String, probe p: TXProbe, completeness: String, technique: String) throws {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        var primary: [String: Any] = [
            "path": path, "size": size, "format": String(p.formatName.prefix(60)),
            "hasVideo": p.hasVideo, "hasAudio": p.hasAudio, "completeness": completeness, "technique": technique,
        ]
        if let d = p.duration { primary["duration"] = d }
        if let w = p.width { primary["width"] = w }
        if let h = p.height { primary["height"] = h }
        if let v = p.vcodec { primary["vcodec"] = v }
        if let a = p.acodec { primary["acodec"] = a }
        TXEmit.event("verified", ["primary": primary, "subtitles": [], "subtitlesFailed": false])
    }

    /// Container remux/convert through ffmpeg (stream copy where possible). Returns when `dst` is written.
    static func remuxToMP4(inputs: [String], dst: String, tools: (ffmpeg: String, ffprobe: String),
                           totalDuration: Double?, phase: String = "converting",
                           audioOnly: Bool = false) throws {
        try? FileManager.default.removeItem(atPath: dst)
        var args = ["-nostdin", "-y", "-v", "error", "-progress", "pipe:1", "-nostats"]
        for i in inputs { args += ["-i", i] }
        if inputs.count > 1 {
            args += ["-map", "0:v:0", "-map", "1:a:0"]
        } else {
            args += ["-map", "0:v:0?", "-map", "0:a:0?"]
        }
        args += ["-c", "copy"]
        if !audioOnly { args += ["-movflags", "+faststart"] }
        args += ["-f", audioOnly ? "ipod" : "mp4", dst]
        var lastPct = -1.0
        let began = Date()
        let r = try TXProcess.run(tools.ffmpeg, args, timeout: 3600, captureStdout: false) { line in
            guard let total = totalDuration, total > 0, line.hasPrefix("out_time_us="),
                  let us = Double(line.dropFirst("out_time_us=".count)) else { return }
            let pct = min(99, max(0, us / 1_000_000 / total * 100))
            if pct - lastPct >= 2 { lastPct = pct; TXEmit.progress(phase: phase, percent: pct, message: "MP4로 정리하는 중입니다...") }
        }
        TXDiag.merge(inputs: inputs.count, op: "copy", status: r.status, signaled: r.signaled, timedOut: r.timedOut, since: began)
        if r.status != 0 {
            try? FileManager.default.removeItem(atPath: dst)
            throw TXFailure.verification("MP4로 정리하지 못했습니다. 이 방식으로는 저장하지 않았습니다.")
        }
    }
}
