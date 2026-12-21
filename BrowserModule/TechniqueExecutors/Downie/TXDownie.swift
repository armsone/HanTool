import Foundation

// htd-tech-downie
// Technique: "page address -> site extractor (yt-dlp family) -> format list -> chosen format -> extractor-driven transfer".
// This executable drives the app's existing engine runtime (EngineRuntime / StableEngineRuntime, `htd-engine`): it runs the
// extractor on the page address, chooses video+audio (or one muxed stream) by the requested height, and has the engine
// transfer, join and verify it. The engine's own checks (container, decode, completeness) stay in force; the engine's
// events are passed through with this process's job identity. It is independent of the other four executables.

@main
struct DownieTech: TXTechnique {
    static let id = "downie"
    static let summary = "site extractor (yt-dlp family) through the existing engine runtime: extract, choose, transfer, verify"
    static let accepts = ["page address of a site the extractor family supports", "direct media or playlist address"]
    static func main() { TXMain.start(DownieTech.self) }

    struct Fmt {
        var id: String, ext: String
        var vcodec: String?, acodec: String?
        var width: Int?, height: Int?
        var fps: Double?, tbr: Double?
        var proto: String?
        var isAudioOnly: Bool { vcodec == "none" && acodec != "none" }
        var isVideoOnly: Bool { acodec == "none" && vcodec != "none" }
        var isMuxed: Bool { !isAudioOnly && !isVideoOnly && !(vcodec == "none" && acodec == "none") }
        var dict: [String: Any] {
            var d: [String: Any] = ["formatId": id]
            if let h = height { d["height"] = h }
            if let w = width { d["width"] = w }
            if let v = vcodec { d["vcodec"] = v }
            if let a = acodec { d["acodec"] = a }
            if let p = proto { d["protocol"] = p }
            return d
        }
    }

    // MARK: Engine location

    static func locateEngine(_ o: TXOptions) -> String? {
        let fm = FileManager.default
        var dirs: [String] = []
        if let d = o.engineDir { dirs.append(d) }
        if let d = ProcessInfo.processInfo.environment["HTD_ENGINE_DIR"], !d.isEmpty { dirs.append(d) }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<5 {
            let names = o.runtime == "stable" ? ["StableEngineRuntime"] : o.runtime == "current" ? ["EngineRuntime"] : ["EngineRuntime", "StableEngineRuntime"]
            for n in names { dirs.append(dir.appendingPathComponent("Resources/\(n)").path) }
            dir = dir.deletingLastPathComponent()
        }
        for d in dirs {
            let exe = (d as NSString).appendingPathComponent("htd-engine")
            if fm.isExecutableFile(atPath: exe) { return exe }
        }
        return nil
    }

    // MARK: Run

    static func run(_ o: TXOptions) throws {
        let url = try TXSafety.validateInput(o.url)
        try TXFiles.ensureDirectory(o.outDir)
        guard !o.audioOnly else { throw TXFailure.unsupported("음원만 받는 일은 이 방식이 맡지 않습니다.") }
        guard let engine = locateEngine(o) else {
            throw TXFailure.unsupported("엔진 런타임을 찾을 수 없어 이 방식을 쓸 수 없습니다.")
        }
        let engineJob = "tx-" + String(UUID().uuidString.prefix(8))

        // 1) Extraction
        TXEmit.progress(phase: "analyzing", percent: 0, message: "사이트 추출기로 영상 정보를 확인하는 중입니다...")
        var extractPayload: [String: Any]?
        var engineError: [String: Any]?
        let extractReq = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString, "context": [String: Any]()])
        let ex = try TXProcess.run(engine, ["extract", "--job-id", engineJob, "--generation", "1"], timeout: 240,
                                   stdin: extractReq) { line in
            guard let (event, payload) = parse(line) else { return }
            if event == "formatsExtracted" { extractPayload = payload }
            else if event == "error" { engineError = payload }
        }
        if let err = engineError { throw failure(from: err) }
        guard let payload = extractPayload else {
            if ex.timedOut { throw TXFailure.timeout("영상 정보를 확인하는 시간이 초과되었습니다.") }
            throw TXFailure.network("영상 정보를 받지 못했습니다.")
        }
        if (payload["isLive"] as? Bool) == true { throw TXFailure.unsupported("실시간 방송은 이 방식으로 받지 않습니다.") }
        var formats: [Fmt] = []
        for f in payload["formats"] as? [[String: Any]] ?? [] {
            guard let fid = f["formatId"] as? String, let ext = f["ext"] as? String else { continue }
            formats.append(Fmt(id: fid, ext: ext, vcodec: f["vcodec"] as? String, acodec: f["acodec"] as? String,
                               width: (f["width"] as? NSNumber)?.intValue, height: (f["height"] as? NSNumber)?.intValue,
                               fps: (f["fps"] as? NSNumber)?.doubleValue, tbr: (f["tbr"] as? NSNumber)?.doubleValue,
                               proto: f["protocolName"] as? String))
        }
        guard let comps = choose(formats, maxHeight: o.maxHeight) else { throw TXFailure.noFormats("받을 수 있는 영상 형식을 찾지 못했습니다.") }
        TXEmit.progress(phase: "analyzing", percent: 2, message: "받을 형식을 정했습니다. 전송을 시작합니다...")

        // 2) Transfer + engine verification
        var expected: [String: Any] = ["components": comps.map { $0.dict }, "intent": "video"]
        if let e = payload["extractor"] as? String, !e.isEmpty { expected["extractor"] = e }
        if let m = payload["mediaId"] as? String, !m.isEmpty { expected["mediaId"] = m }
        let spec: [String: Any] = ["mode": "full", "outputDir": o.outDir, "formatId": comps.map { $0.id }.joined(separator: "+"),
                                   "expected": expected, "subtitles": [[String: Any]](), "transferMode": "adaptive"]
        let dlReq = try JSONSerialization.data(withJSONObject: ["url": url.absoluteString, "spec": spec, "context": [String: Any]()])
        var terminal: (String, [String: Any])?
        let dl = try TXProcess.run(engine, ["download", "--job-id", engineJob, "--generation", "1"], timeout: 6 * 3600,
                                   stdin: dlReq) { line in
            guard let (event, p) = parse(line) else { return }
            switch event {
            case "progress", "processing":
                TXEmit.event(event, p)
            case "verified", "verificationIncomplete", "verificationFailed", "selectionChanged", "error":
                terminal = (event, p)
            default: break
            }
        }
        guard let (event, p) = terminal else {
            if dl.timedOut { throw TXFailure.timeout("전송 시간이 초과되었습니다.") }
            throw TXFailure.network("전송이 끝나기 전에 끊어졌습니다.")
        }
        if event == "verified" {
            // Same payload the engine produced (its own verification), re-emitted under this job identity.
            TXEmit.event("verified", p)
            return
        }
        if event == "error" { throw failure(from: p) }
        let reason = (p["reason"] as? String) ?? "확인을 마치지 못했습니다."
        throw TXFailure.verification(reason, incomplete: event == "verificationIncomplete")
    }

    static func parse(_ line: String) -> (String, [String: Any])? {
        guard let d = line.data(using: .utf8), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let e = j["event"] as? String else { return nil }
        return (e, j["payload"] as? [String: Any] ?? [:])
    }

    static func failure(from p: [String: Any]) -> TXFailure {
        let diag = p["diag"] as? [String: Any]
        let category = (diag?["category"] as? String) ?? "other"
        let code = (p["code"] as? String) ?? "extract_failed"
        let status = (diag?["httpStatus"] as? NSNumber)?.intValue
        var exit = TXExit.failed
        switch category.lowercased() {
        case "network", "timeout", "incomplete", "dns": exit = .transient
        case "unsupported", "no_formats": exit = .unsupported
        case "auth", "http", "permission": exit = .auth
        case "drm": exit = .protected
        case "tls", "proxy": exit = .auth
        case "filesystem", "resource": exit = .filesystem
        default: exit = .failed
        }
        if code == "no_formats" || code == "unsupported" { exit = .unsupported }
        return TXFailure(code: code, category: category, message: (p["message"] as? String) ?? "추출에 실패했습니다.",
                         detail: (p["detail"] as? String) ?? "", httpStatus: status, exit: exit)
    }

    /// Same choice rule as the app's own analysis result: best video-only + best audio, or best muxed; capped by height.
    static func choose(_ formats: [Fmt], maxHeight: Int?) -> [Fmt]? {
        let order: (Fmt, Fmt) -> Bool = { a, b in
            if (a.height ?? 0) != (b.height ?? 0) { return (a.height ?? 0) > (b.height ?? 0) }
            if (a.fps ?? 0) != (b.fps ?? 0) { return (a.fps ?? 0) > (b.fps ?? 0) }
            return (a.tbr ?? 0) > (b.tbr ?? 0)
        }
        let audios = formats.filter { $0.isAudioOnly }.sorted { ($0.tbr ?? 0) > ($1.tbr ?? 0) }
        var videos = formats.filter { $0.isVideoOnly }.sorted(by: order)
        var muxed = formats.filter { $0.isMuxed }.sorted(by: order)
        if let cap = maxHeight {
            let all = (videos + muxed).filter { ($0.height ?? 0) > 0 }.sorted(by: order)
            guard !all.isEmpty else { return nil }
            let pick = all.first(where: { ($0.height ?? 0) <= cap }) ?? all.last!
            if pick.isVideoOnly { return audios.first.map { [pick, $0] } ?? [pick] }
            return [pick]
        }
        videos = videos.sorted(by: order); muxed = muxed.sorted(by: order)
        if let v = videos.first, let a = audios.first, (v.height ?? 0) >= (muxed.first?.height ?? 0) || muxed.isEmpty { return [v, a] }
        if let m = muxed.first { return [m] }
        if let v = videos.first { return [v] }
        return nil
    }
}
