import Foundation

// MARK: - Trace (HTD_STRATEGY_TRACE=1 only, fixed identifiers only)

/// Fixed stage/strategy identifiers. Nothing else (address, title, key, header) is ever written by the trace.
enum StrategyTraceID: String {
    // Downie-style generic page -> media address extraction (yt-dlp)
    case downieExtractApply = "downie.extract.apply"
    case downieExtractStableApply = "downie.extract_stable.apply"
    // MAX-style in-app browser player / DOM / network candidate discovery
    case maxDedicatedApply = "max.dedicated.apply"
    case maxDedicatedSkip = "max.dedicated.skip"
    case maxPrimaryApply = "max.primary.apply"
    case maxPrimarySkip = "max.primary.skip"
    case maxPrimaryFound = "max.primary.found"
    case maxPrimaryNone = "max.primary.none"
    // Addoncrop-style YouTube address normalisation / quality / audio choice
    case addoncropApply = "addoncrop.youtube.apply"
    case addoncropSkip = "addoncrop.youtube.skip"
    // FetchV-style HLS master / quality choice and fragment transfer
    case fetchvHLSApply = "fetchv.hls.apply"
    case fetchvHLSSkip = "fetchv.hls.skip"
    case fetchvTransferAdaptive = "fetchv.transfer.adaptive"
    case fetchvTransferSequential = "fetchv.transfer.sequential"
    case fetchvTransferStable = "fetchv.transfer.stable"
    // Flixmate-style queue + FFmpeg merge / convert
    case flixmateQueueApply = "flixmate.queue.apply"
    case flixmateMerge = "flixmate.plan.merge"
    case flixmateConvert = "flixmate.plan.convert"
    case flixmatePassthrough = "flixmate.plan.passthrough"
    case flixmateFinalizeDone = "flixmate.finalize.done"
    // Own enhancements that must stay active
    case verifyFC2Apply = "verify.fc2.apply"
    case verifyFC2Skip = "verify.fc2.skip"
    case stableTransferBannedFC2 = "guard.fc2_stable_transfer.banned"
    case successMemoryRecorded = "memory.success.recorded"
    // Integrated first path (analysis + single-format confirmation + transfer in one engine process)
    case integratedApply = "integrated.apply"
    case integratedSkip = "integrated.skip"
    case integratedDelegate = "integrated.delegate"
    case integratedFallback = "integrated.fallback"
    // Independent technique executors (htd-tech-*): ordered recovery after the engine procedure gave up
    case executorChainStart = "executor.chain.start"
    case executorApplyAddoncrop = "executor.addoncrop.apply"
    case executorApplyFetchV = "executor.fetchv.apply"
    case executorApplyFlixmate = "executor.flixmate.apply"
    case executorApplyMax = "executor.max.apply"
    case executorApplyDownie = "executor.downie.apply"
    case executorApplyHanTool = "executor.hantool.apply"
    // Common result inspection before saving (htd-tech-hantool --inspect-file)
    case inspectStart = "inspect.start"
    case inspectOK = "inspect.ok"
    case inspectUnavailable = "inspect.unavailable"
    case inspectDefect = "inspect.defect"
    case inspectRecover = "inspect.recover"
    case executorSwitch = "executor.switch.next"
    // Delivery kinds (MediaDeliveryKind): a kind's own way started first / handed back to the general procedure
    case kindRouteStart = "kind.route.start"
    case kindRouteFallback = "kind.route.fallback"
    case executorStop = "executor.stop"
    case executorSuccess = "executor.success"
    // Switching
    case switchAnalysis = "switch.analysis.next"
    case switchTransfer = "switch.transfer.next"
    case stopBlocked = "stop.blocked"
}

enum StrategyTrace {
    private static let enabled: Bool = ProcessInfo.processInfo.environment["HTD_STRATEGY_TRACE"] == "1"

    /// Writes `HTD_STRATEGY_TRACE <fixed-id>` to stderr, only when HTD_STRATEGY_TRACE=1.
    static func emit(_ id: StrategyTraceID) {
        guard enabled else { return }
        FileHandle.standardError.write(Data(("HTD_STRATEGY_TRACE " + id.rawValue + "\n").utf8))
    }
}

// MARK: - Technique registry (each technique is an independent, replaceable engine)

enum TechniqueID: String, CaseIterable {
    case downie, maxBrowser, fetchv, addoncrop, flixmate
}

/// The two supported pages plus YouTube; everything else is "other" and only uses the generic techniques.
enum PageTarget: Equatable {
    case av19cKorea(String)
    case fc2Content(String)
    case youtube
    case other

    static func classify(_ rawURL: String?) -> PageTarget {
        guard let raw = rawURL, let url = URL(string: raw) else { return .other }
        return classify(url)
    }

    static func classify(_ url: URL) -> PageTarget {
        if let id = LinkMediaResolver.av19cKoreaID(from: url) { return .av19cKorea(id) }
        if let id = LinkMediaResolver.fc2ContentID(from: url) { return .fc2Content(id) }
        if AddoncropYouTubeEngine.shared.normalizedAddress(url) != nil { return .youtube }
        return .other
    }
}

/// Analysis stage capability of one job (which browser based paths may run for it).
struct AnalysisCapabilities: Equatable {
    var dedicatedBrowser = false
    var primaryVideo = false
}

// MARK: Addoncrop technique: YouTube address normalisation + quality/audio choice

final class AddoncropYouTubeEngine {
    static let shared = AddoncropYouTubeEngine()
    private init() {}

    /// Canonical https://www.youtube.com/(watch?v=ID | shorts/ID | live/ID) for a YouTube video address, else nil.
    /// Same rules as the page-side YouTubeLink script: no thumbnails, no playlists, no other host.
    func normalizedAddress(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(),
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              comps.user == nil, comps.password == nil else { return nil }
        let idPattern = "^[A-Za-z0-9_-]{11}$"
        func valid(_ s: String?) -> String? {
            guard let s = s, s.range(of: idPattern, options: .regularExpression) != nil else { return nil }
            return s
        }
        var kind = "watch"
        var id: String?
        if host == "youtu.be" {
            let p = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            id = valid(p)
        } else if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if comps.path == "/watch" {
                id = valid(comps.queryItems?.first(where: { $0.name == "v" })?.value)
            } else {
                let parts = comps.path.split(separator: "/").map(String.init)
                if parts.count == 2, parts[0] == "shorts" || parts[0] == "live" {
                    kind = parts[0]
                    id = valid(parts[1])
                }
            }
        }
        guard let vid = id else { return nil }
        let s = kind == "watch" ? "https://www.youtube.com/watch?v=\(vid)" : "https://www.youtube.com/\(kind)/\(vid)"
        return URL(string: s)
    }

    /// Address handed to the extractor. The host stays the same family as the user's address (login session binding
    /// is per host), so only same-host normalisation (tracking/playlist parameters dropped) is applied; youtu.be keeps its host.
    func extractionAddress(for rawURL: String) -> String {
        guard let url = URL(string: rawURL), let canon = normalizedAddress(url),
              let host = url.host?.lowercased(), host != "youtu.be",
              (host == "www.youtube.com") else { return rawURL }
        return canon.absoluteString
    }
}

// MARK: FetchV technique: HLS master / quality choice

final class FetchVHLSEngine {
    static let shared = FetchVHLSEngine()
    private init() {}

    func applies(to formats: [MediaFormat]) -> Bool {
        formats.contains { ($0.protocolName ?? "").hasPrefix("m3u8") }
    }

    /// Quality/audio choice for a candidate saved with a quality choice. Shares the common picker; when the chosen
    /// video is an HLS variant the audio comes from an HLS audio rendition of the same master when one exists.
    func pick(_ formats: [MediaFormat], maxHeight: Int?, audioOnly: Bool)
        -> (video: String?, audio: String?, note: String?)? {
        guard var result = MediaDiscovery.pickFormats(formats, maxHeight: maxHeight, audioOnly: audioOnly) else { return nil }
        guard applies(to: formats), !audioOnly,
              let vid = result.video, let chosen = formats.first(where: { $0.formatId == vid }),
              (chosen.protocolName ?? "").hasPrefix("m3u8"), chosen.isVideoOnly else { return result }
        let hlsAudio = formats.filter { $0.isAudioOnly && ($0.protocolName ?? "").hasPrefix("m3u8") }
            .sorted { ($0.tbr ?? 0) > ($1.tbr ?? 0) }
        if let best = hlsAudio.first { result.audio = best.formatId }
        return result
    }
}

// MARK: Flixmate technique: queue + FFmpeg merge / convert plan

final class FlixmatePipelineEngine {
    static let shared = FlixmatePipelineEngine()
    private init() {}

    enum Plan { case merge, convert, passthrough }

    /// What the post-processing stage will do for the chosen components (the engine's mp4 stage does it).
    func plan(components: [MediaFormat]) -> Plan {
        if components.count > 1 { return .merge }
        guard let only = components.first else { return .passthrough }
        if only.isAudioOnly { return .passthrough }
        let proto = only.protocolName ?? ""
        return (proto.hasPrefix("m3u8") || proto.hasPrefix("http_dash") || only.ext.lowercased() != "mp4") ? .convert : .passthrough
    }

    func trace(_ plan: Plan) {
        switch plan {
        case .merge: StrategyTrace.emit(.flixmateMerge)
        case .convert: StrategyTrace.emit(.flixmateConvert)
        case .passthrough: StrategyTrace.emit(.flixmatePassthrough)
        }
    }

    // MARK: Queue decisions (pure; processQueue only executes what is decided here)

    /// What the queue does with the picked job.
    enum QueueAction: Equatable { case publish, interruptRedacted, download, extract }

    /// Whether the queue may start anything at all right now (a speed measurement, a block reason, or a
    /// half-started helper hold the queue; jobs wait and are not lost).
    func mayRun(speedRunActive: Bool, blocked: Bool, helperStarting: Bool) -> Bool {
        !(speedRunActive || blocked || helperStarting)
    }

    /// Whether another job may start given the number of active runs and the concurrency limit.
    func hasFreeSlot(activeCount: Int, limit: Int) -> Bool { activeCount < limit }

    /// Oldest queued job that is neither waiting for automatic recovery, already running, nor already seen in this cycle.
    func nextJob(in jobs: [JobRecord], recoveryWaiting: Set<String>, running: Set<String>,
                 seenInCycle: Set<String>) -> JobRecord? {
        jobs.filter {
            $0.state == .queued &&
            !recoveryWaiting.contains($0.id) &&
            !running.contains($0.id) &&
            !seenInCycle.contains($0.id)
        }.sorted { $0.createdAt < $1.createdAt }.first
    }

    func action(for job: JobRecord) -> QueueAction {
        if job.pendingPublish { return .publish }
        if job.urlWasRedacted { return .interruptRedacted }
        if job.pendingDownload { return .download }
        return .extract
    }
}

// MARK: Downie technique: generic page -> media address extraction (replaceable paths)

/// One way of running the page extraction. The default and the stable runtime are two paths of the same technique.
protocol PageExtractionPath {
    var traceID: StrategyTraceID { get }
    var usesStableRuntime: Bool { get }
    /// Address handed to the extractor for the job's address.
    func address(for rawURL: String) -> String
}

struct DownieGenericPath: PageExtractionPath {
    var traceID: StrategyTraceID { .downieExtractApply }
    var usesStableRuntime: Bool { false }
    func address(for rawURL: String) -> String { AddoncropYouTubeEngine.shared.extractionAddress(for: rawURL) }
}

struct DownieStablePath: PageExtractionPath {
    var traceID: StrategyTraceID { .downieExtractStableApply }
    var usesStableRuntime: Bool { true }
    func address(for rawURL: String) -> String { AddoncropYouTubeEngine.shared.extractionAddress(for: rawURL) }
}

final class DownieExtractionEngine {
    static let shared = DownieExtractionEngine()
    private init() {}

    /// Path for an analysis strategy; nil for the browser based strategies (those belong to the MAX technique).
    func path(for strategy: AnalysisStrategy) -> (any PageExtractionPath)? {
        switch strategy {
        case .ytdlpDefault: return DownieGenericPath()
        case .ytdlpStable: return DownieStablePath()
        case .browserDiscovery, .browserPrimaryVideo: return nil
        }
    }

    func traceApply(_ path: any PageExtractionPath) { StrategyTrace.emit(path.traceID) }

    /// Runs the extraction of the chosen path through the engine bridge.
    func execute(_ path: any PageExtractionPath, jobId: String, generation: Int, sourceURL: String,
                 context: [String: Any],
                 onEvent: @escaping (String, [String: Any]) -> Void,
                 onExit: @escaping (EngineTaskResult) -> Void) -> EngineTaskHandle {
        EngineBridge.shared.extractInfo(
            jobId: jobId, generation: generation, url: path.address(for: sourceURL), context: context,
            useStableRuntime: path.usesStableRuntime, onEvent: onEvent, onExit: onExit)
    }
}

// MARK: MAX technique, second path: the single explicit playing main video of the same page

/// Pure, testable selection over a DOM/network probe of the page. Never picks among several videos.
enum PrimaryPlayingVideoSelector {
    struct VideoState {
        var src: String
        var paused: Bool
        var ended: Bool
        var currentTime: Double
        var duration: Double      // -1 = unknown / infinite (live)
        var readyState: Int
        var width: Double
        var height: Double
        var x: Double
        var y: Double
        var visible: Bool
    }

    struct Probe {
        var videos: [VideoState]
        var resourceHLS: [String]
        var viewWidth: Double
        var viewHeight: Double
    }

    static let minDuration = 45.0
    private static let previewMarkers = ["preview", "sample", "trailer", "teaser", "thumb"]

    /// Script evaluated in the page: reports every <video> (bounded) and the HLS resources the page itself loaded.
    static let probeScript = #"""
    (function () {
      try {
        var out = { videos: [], hls: [], w: window.innerWidth || 0, h: window.innerHeight || 0 };
        var vs = document.querySelectorAll('video');
        for (var i = 0; i < vs.length && i < 16; i++) {
          var v = vs[i], r = v.getBoundingClientRect(), cs = getComputedStyle(v);
          out.videos.push({ src: String(v.currentSrc || v.src || ''), paused: !!v.paused, ended: !!v.ended,
            t: v.currentTime || 0, d: (isFinite(v.duration) ? v.duration : -1), rs: v.readyState | 0,
            w: r.width, h: r.height, x: r.left, y: r.top,
            vis: cs.visibility !== 'hidden' && cs.display !== 'none' && parseFloat(cs.opacity || '1') > 0 });
        }
        var es = performance.getEntriesByType('resource');
        for (var j = 0; j < es.length && out.hls.length < 40; j++) {
          var n = es[j].name;
          if (typeof n === 'string' && /\.m3u8(\?|#|$)/i.test(n)) out.hls.push(n);
        }
        return JSON.stringify(out);
      } catch (e) { return ''; }
    })();
    """#

    /// Starts standard playback only when the page has exactly one <video> (so nothing is picked among several).
    static let singleVideoPlayScript = #"""
    (function () {
      var vs = document.querySelectorAll('video');
      if (vs.length !== 1) return;
      try { vs[0].muted = true; var p = vs[0].play(); if (p && p.catch) p.catch(function () {}); } catch (e) {}
    })();
    """#

    static func parse(_ raw: String?) -> Probe? {
        guard let raw = raw, !raw.isEmpty, raw.utf8.count < 200_000,
              let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        var videos: [VideoState] = []
        for item in (obj["videos"] as? [[String: Any]] ?? []).prefix(16) {
            videos.append(VideoState(
                src: item["src"] as? String ?? "",
                paused: item["paused"] as? Bool ?? true,
                ended: item["ended"] as? Bool ?? false,
                currentTime: num(item["t"]), duration: num(item["d"]),
                readyState: (item["rs"] as? NSNumber)?.intValue ?? 0,
                width: num(item["w"]), height: num(item["h"]), x: num(item["x"]), y: num(item["y"]),
                visible: item["vis"] as? Bool ?? false))
        }
        let hls = (obj["hls"] as? [String] ?? []).prefix(40).map { $0 }
        return Probe(videos: videos, resourceHLS: Array(hls), viewWidth: num(obj["w"]), viewHeight: num(obj["h"]))
    }

    static func isPlayingMain(_ v: VideoState, in probe: Probe) -> Bool {
        guard !v.paused, !v.ended, v.currentTime >= 1.0, v.readyState >= 3, v.visible,
              v.width >= 240, v.height >= 135, v.duration >= minDuration else { return false }
        return v.x < probe.viewWidth && v.y < probe.viewHeight && v.x + v.width > 0 && v.y + v.height > 0
    }

    private static func usable(_ raw: String, reportedKind: String, source: String) -> (URL, MediaCandidate.Kind)? {
        guard let (url, kind) = MediaDiscovery.validate(rawURL: raw, reportedKind: reportedKind, source: source),
              url.scheme?.lowercased() == "https", kind == .hls || kind == .file else { return nil }
        let lower = url.absoluteString.lowercased()
        if previewMarkers.contains(where: { lower.contains($0) }) { return nil }
        return (url, kind)
    }

    /// Exactly one playing, visible, long-enough main video; its own address when it is a plain https address,
    /// otherwise (MediaSource/blob) the one single distinct HLS address the page itself loaded. Anything ambiguous = nil.
    static func select(_ probe: Probe) -> URL? {
        let playing = probe.videos.filter { isPlayingMain($0, in: probe) }
        guard playing.count == 1, let main = playing.first else { return nil }
        if !main.src.isEmpty, !main.src.lowercased().hasPrefix("blob:") {
            let ext = (URL(string: main.src)?.pathExtension ?? "").lowercased()
            let kind = ext == "m3u8" ? "hls" : "file"
            return usable(main.src, reportedKind: kind, source: "element")?.0
        }
        var distinct: [String: URL] = [:]
        for raw in probe.resourceHLS {
            guard let (url, kind) = usable(raw, reportedKind: "hls", source: "resource"), kind == .hls else { continue }
            distinct[url.absoluteString] = url
        }
        guard distinct.count == 1 else { return nil }
        return distinct.values.first
    }
}
