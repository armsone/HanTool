import Foundation
import Darwin

// MARK: - Independent technique executors (htd-tech-*)

/// The independent executables that each carry one technique (five reference techniques + HanTool Engine). Each is its own signed program in
/// `Contents/Helpers/TechniqueExecutors/`: it starts on its own, can be tested alone, can be replaced alone, and works
/// when the other four are missing. They speak the same line protocol as the engine (`ready`, `progress`, `verified`,
/// `error`), so a result is accepted through the app's existing verification and publish path.
public enum TechniqueExecutorID: String, CaseIterable, Codable {
    /// Address normalisation + static page metadata → format table → chunked range transfer.
    case addoncrop
    /// HLS playlist or finished DASH manifest → variant choice → parallel adaptive fragment transfer → ordered join.
    case fetchv
    /// FFmpeg-driven pipeline: plan (merge / convert / passthrough), FFmpeg network input.
    case flixmate
    /// Offscreen page observation (DOM + player requests), then transfer of the address the page used.
    case max
    /// Site extractor (yt-dlp family) through the existing engine runtime.
    case downie
    /// HanTool Engine: ledger transfer recovery (verified ranges / fragments, same-source pinning, adaptive parallelism)
    /// and the common inspection of every finished result (`--inspect-file`).
    case hantool

    public var executableName: String { "htd-tech-" + rawValue }

    var applyTrace: StrategyTraceID {
        switch self {
        case .addoncrop: return .executorApplyAddoncrop
        case .fetchv: return .executorApplyFetchV
        case .flixmate: return .executorApplyFlixmate
        case .max: return .executorApplyMax
        case .downie: return .executorApplyDownie
        case .hantool: return .executorApplyHanTool
        }
    }

    public var displayName: String {
        switch self {
        case .addoncrop: return "주소 정리·파일 직접 받기"
        case .fetchv: return "재생목록·DASH 조각 병렬 받기"
        case .flixmate: return "FFmpeg 변환 받기"
        case .max: return "페이지 재생 관찰 받기"
        case .downie: return "사이트 추출기 받기"
        case .hantool: return "HanTool 복구 엔진 받기"
        }
    }
}

/// What an address looks like to the executors (decides which of them can possibly take it).
enum ExecutorAddressKind: Equatable {
    case file       // a media file address (mp4/webm/...)
    case hls        // .m3u8 playlist
    case dash       // .mpd manifest
    case page       // anything else (a web page)
}

/// Per-job chain state (memory only): the order, what was tried, what runs now.
struct ExecutorChainState {
    var order: [TechniqueExecutorID]
    var tried: [TechniqueExecutorID] = []
    var current: TechniqueExecutorID?
    /// Short, fixed-vocabulary notes (never addresses) of why each executor was passed over, for the final message.
    var notes: [String] = []

    mutating func advance() -> TechniqueExecutorID? {
        let next = order.first { !tried.contains($0) }
        current = next
        if let next { tried.append(next) }
        return next
    }
}

enum TechniqueExecutorChain {
    /// The recovery engine first (it only takes finished public files and playlists, verifies every piece and never
    /// mixes sources), then simple and universal before heavier and more specific. Eligibility removes the ones that
    /// cannot take the address. A remembered success for the same host (hashed, see `DownloadStrategyRegistry`) moves
    /// that executor to the front when it is eligible.
    static let canonicalOrder: [TechniqueExecutorID] = [.hantool, .addoncrop, .fetchv, .flixmate, .max, .downie]

    // MARK: Address gate (pure)

    static func addressKind(_ url: URL) -> ExecutorAddressKind {
        switch url.pathExtension.lowercased() {
        case "m3u8": return .hls
        case "mpd": return .dash
        case "mp4", "m4v", "mov", "webm", "mkv", "m4a", "mp3", "aac", "ogg", "oga", "ogv", "wav", "flac", "mpg", "mpeg", "avi":
            return .file
        default: return .page
        }
    }

    /// Hosts that are protected streams or subscription DRM services: never handled by any executor.
    private static let protectedHostSuffixes: [String] = [
        "av19c.com",
        "netflix.com", "nflxvideo.net", "primevideo.com", "disneyplus.com", "hulu.com", "max.com", "hbomax.com",
        "peacocktv.com", "paramountplus.com", "tving.com", "wavve.com", "watcha.com", "coupangplay.com",
        "laftel.net", "tv.apple.com", "crunchyroll.com", "viki.com", "iq.com", "hotstar.com", "jiocinema.com",
        "sonyliv.com", "zee5.com", "spotify.com", "music.apple.com",
    ]

    static func isProtectedTarget(host: String?) -> Bool {
        guard let h = host?.lowercased(), !h.isEmpty else { return false }
        return protectedHostSuffixes.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// Address checks only (the job-level checks live in AppModel, which knows the job).
    static func addressAllowed(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return !isProtectedTarget(host: url.host)
    }

    /// Executors that can take this address kind, in canonical order, restricted to the ones actually installed.
    /// `preferred` (a remembered success for this host) goes first when it is eligible; it never adds an executor.
    static func plan(for url: URL, available: Set<TechniqueExecutorID>, preferred: TechniqueExecutorID? = nil) -> [TechniqueExecutorID] {
        guard addressAllowed(url) else { return [] }
        let kind = addressKind(url)
        var order = canonicalOrder.filter { id in
            guard available.contains(id) else { return false }
            switch (id, kind) {
            case (.addoncrop, .hls), (.addoncrop, .dash): return false
            case (.fetchv, .file), (.fetchv, .page): return false
            case (.flixmate, .page), (.flixmate, .dash): return false   // the bundled FFmpeg has no DASH reader
            case (.max, .dash): return false
            case (.hantool, .dash): return false
            default: return true
            }
        }
        // An address that does not look like a file or playlist only gets the recovery engine's quick probe at the end.
        if kind == .page, let i = order.firstIndex(of: .hantool) { order.append(order.remove(at: i)) }
        if let p = preferred, let i = order.firstIndex(of: p), i > 0 { order.insert(order.remove(at: i), at: 0) }
        return order
    }

    // MARK: Failure vocabulary (shared with the executables and the existing classifier)

    /// May the chain start after the existing procedure gave up? Only plain "cannot / not now" failures: never anything
    /// the existing classifier treats as blocked (login, permission, protection, TLS, proxy, cancel, verification ...).
    static func mayStart(code: String?, category: String?, message: String?, detail: String?, httpStatus: Int?) -> Bool {
        if DownloadStrategyRegistry.hasBlockedFailureSignals(errorCode: code, message: message, detail: detail, httpStatus: httpStatus) {
            return false
        }
        let cat = (category ?? "").lowercased()
        let c = (code ?? "").lowercased()
        if ["tls", "proxy", "filesystem", "resource", "auth", "permission", "drm", "cancelled", "verification"].contains(cat) { return false }
        if let s = httpStatus { return [404, 410].contains(s) || (500...599).contains(s) }
        if ["network", "timeout", "incomplete", "unsupported", "no_formats", "dns"].contains(cat) { return true }
        // A downloader that gave up after receiving only PART of a file: its own typed wording (ContentTooShort /
        // IncompleteRead), no HTTP status and nothing blocked above. The engine may leave it untyped ("other"); it is
        // the recovery engine's own case, so the chain may start (the chain's safety gates are unchanged).
        if (c == "download_failed" || c == "extract_failed"), isPartialTransfer(message: message, detail: detail) { return true }
        return ["unsupported", "no_formats", "network_error", "timeout", "incomplete", "playlist_unsupported"].contains(c)
    }

    /// The wording of an interrupted, partial transfer (never of a refusal): bytes arrived, fewer than announced.
    static func isPartialTransfer(message: String?, detail: String?) -> Bool {
        let text = ((message ?? "") + " " + (detail ?? "")).lowercased()
        if text.contains("bytes read") && text.contains("more expected") { return true }
        return ["incompleteread", "incomplete read", "contenttooshort", "content too short", "connection broken"].contains { text.contains($0) }
    }

    enum Decision: Equatable {
        case success
        /// Pass to the next eligible executor (temporary error or "this technique cannot take it").
        case next(String)
        /// Stop the whole chain (protection, authentication, cancel, verification, unclear outcome).
        case stop(String)
    }

    /// Decides what one executor run means for the chain. Success only with the clean verified handshake.
    static func decide(terminal: String?, payload: [String: Any], result: EngineTaskResult, userStopped: Bool) -> Decision {
        if userStopped || (result.cancelled && !result.timedOut) { return .stop("cancelled") }
        let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
        if terminal == "verified" { return clean ? .success : .stop("unclean") }
        // The executable could not even be started (nothing ran): it is simply unavailable, the next one may run.
        if terminal == nil, result.spawnError != nil, !result.readyHandshake, result.groupClean { return .next("spawn") }
        // The owned process group must be gone and the pipes drained before anything else is started.
        guard result.groupClean, result.pipesDrained else { return .stop("unclean") }
        if terminal == "error" {
            let diag = payload["diag"] as? [String: Any]
            let status = (diag?["httpStatus"] as? NSNumber)?.intValue
            let category = diag?["category"] as? String
            let code = payload["code"] as? String
            let ok = mayStart(code: code, category: category, message: payload["message"] as? String,
                              detail: payload["detail"] as? String, httpStatus: status)
            return ok ? .next(code ?? category ?? "error") : .stop(code ?? category ?? "error")
        }
        if terminal != nil { return .stop(terminal ?? "terminal") }   // verification*/selectionChanged: stop as before
        // No terminal event: could not start, crashed, or timed out → this executor is unusable, try the next one.
        if result.spawnError != nil { return .next("spawn") }
        if result.timedOut { return .next("timeout") }
        return result.readyHandshake ? .next("exit") : .stop("handshake")
    }

    // MARK: Locating the executables

    /// `Contents/Helpers/TechniqueExecutors` of this app. `HTD_TECH_EXECUTORS_DIR` replaces it for development/tests;
    /// the replacement must be owned by the current user and not writable by group/others.
    static func executorsDirectory() -> String? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["HTD_TECH_EXECUTORS_DIR"], override.hasPrefix("/") {
            var st = stat()
            guard lstat(override, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == geteuid(),
                  (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 else { return nil }
            return override
        }
        guard let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/TechniqueExecutors", isDirectory: true) as URL?,
              fm.fileExists(atPath: helpers.path) else { return nil }
        return helpers.path
    }

    static func executablePath(_ id: TechniqueExecutorID) -> String? {
        guard let dir = executorsDirectory() else { return nil }
        let path = (dir as NSString).appendingPathComponent(id.executableName)
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, access(path, X_OK) == 0 else { return nil }
        return path
    }

    static func availableExecutors() -> Set<TechniqueExecutorID> {
        Set(TechniqueExecutorID.allCases.filter { executablePath($0) != nil })
    }

    /// Arguments for one run. No cookies, no login data, no proxy settings are ever passed.
    static func arguments(for id: TechniqueExecutorID, url: String, outDir: String, jobId: String, generation: Int,
                          maxHeight: Int?, referer: String?, toolsDir: String?, engineDir: String?) -> [String] {
        var a = ["--url", url, "--out-dir", outDir, "--job-id", jobId, "--generation", "\(generation)"]
        if let h = maxHeight { a += ["--max-height", "\(h)"] }
        if let r = referer, let u = URL(string: r), u.scheme?.hasPrefix("http") == true { a += ["--referer", r] }
        if let t = toolsDir { a += ["--tools-dir", t] }
        if id == .downie, let e = engineDir { a += ["--engine-dir", e] }
        return a
    }
}
