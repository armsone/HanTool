import Foundation
import WebKit
import Darwin

// MARK: - Plain file downloads through WebKit, and the "download directly from the open page" way

/// Result of the local check of a file WebKit saved for a direct page download. The check only reads the finished file
/// (htd-tech-hantool --inspect-file --full-check, a local process); nothing is downloaded or sent anywhere.
enum DirectFileVerdict: Equatable {
    case ok
    /// A definite finding (damaged, cut off, not a video, protected): the file is never saved.
    case defect(String)
    /// The check could not finish (tool missing, timeout): the file is kept in its work folder, never saved.
    case unavailable(String)
    case cancelled
}

/// What the coordinator needs from the app. The app implements it with its download list; tests implement it alone.
@MainActor
protocol FileDownloadHosting: AnyObject {
    var destinationFolder: String { get }
    func showAlert(_ message: String)
    func beginFileDownload(source: String, destination: String, partDirectory: String?, partFile: String?,
                           pageURL: String?, cancel: @escaping () -> Void) -> String
    func updateFileDownload(jobId: String, downloaded: Int64, total: Int64)
    func markFileDownloadTransferred(jobId: String)
    func clearFilePart(jobId: String)
    func keepFilePart(jobId: String)
    func finishFileDownload(jobId: String, path: String, error: String?, keepPart: Bool, successMessage: String?)
    func setFileDownloadMessage(jobId: String, message: String)
    /// Checks the finished file locally and reports once. Returns a closure that stops the check (user cancel).
    /// `expectation` is what the open page announces about this video (nil = nothing announced).
    func checkDirectFile(path: String, workDirectory: String, jobId: String, expectation: DirectFileExpectation?,
                         completion: @escaping @MainActor (DirectFileVerdict) -> Void) -> () -> Void
}

/// Pure rules of "열린 페이지에서 직접 받기": which addresses are taken, which answers are refused and why.
/// The way never touches cookies, tokens, keys or request data itself: WebKit sends the page's own session with its own
/// download request, and every refusal (access denied, login, protection) is final for this way — nothing else is tried.
enum DirectPageDownload {
    enum Plan: Equatable {
        case allowed(URL)
        case refused(String)
    }

    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv", "mp3", "m4a", "aac", "ogg", "opus", "flac", "wav"]

    /// `kind` is `MediaCandidate.Kind.rawValue`. Only a public single file (direct address) is taken.
    static func plan(kind: String, url: URL?) -> Plan {
        switch kind {
        case "hls":
            return .refused("이 영상은 HLS 재생목록(여러 조각)으로만 제공되어 '열린 페이지에서 직접 받기'로는 받을 수 없습니다. 파일 한 개로 제공되는 영상만 직접 받을 수 있습니다.")
        case "dash":
            return .refused("이 영상은 DASH(여러 조각)로만 제공되어 '열린 페이지에서 직접 받기'로는 받을 수 없습니다. 파일 한 개로 제공되는 영상만 직접 받을 수 있습니다. 'MP4로 저장'을 고르면 DASH 조각을 받아 MP4로 합치는 방식으로 받습니다.")
        case "blob":
            return .refused("이 영상은 페이지 안에서 조각을 이어 붙여 재생하는 방식(blob)이라 받을 수 있는 공개 파일 주소가 없습니다.")
        default:
            break
        }
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            return .refused("받을 수 있는 공개 파일 주소(http/https)가 없습니다.")
        }
        let ext = url.pathExtension.lowercased()
        if ext == "m3u8" || ext == "mpd" {
            return .refused("재생목록/스트림 주소라 파일 한 개로 받을 수 없습니다.")
        }
        return .allowed(url)
    }

    /// Same video, same address: scheme/host case and the fragment do not matter.
    static func normalizedKey(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.fragment = nil
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        return c.string ?? url.absoluteString
    }

    /// The page the candidate was found on must still be the page open in this tab (same site); a different site means
    /// the tab moved on and the old list is not trusted.
    static func samePageSite(live: URL?, candidatePage: URL) -> Bool {
        guard let live, let a = live.host?.lowercased(), let b = candidatePage.host?.lowercased() else { return false }
        return a == b
    }

    /// Why the server's answer must not be saved, or nil when it looks like a video file. The wording says what was
    /// observed; an access refusal is reported as one and never retried by any other way.
    static func refusalReason(status: Int?, mime: String?, expectedLength: Int64, fileName: String) -> String? {
        if let s = status {
            switch s {
            case 200..<300:
                if s == 204 || s == 205 { return "서버가 내용 없는 응답(HTTP \(s))을 주었습니다." }
            case 401, 403, 407:
                return "서버가 접근을 거부했습니다(HTTP \(s)). 로그인·권한·보호가 필요한 파일로 보여 받지 않았고, 다른 방식으로 다시 시도하지 않습니다."
            case 404, 410:
                return "서버에 이 파일이 없습니다(HTTP \(s)). 주소가 만료되었거나 바뀌었을 수 있습니다."
            case 429, 500..<600:
                return "서버가 지금은 파일을 주지 않습니다(HTTP \(s)). 잠시 뒤 다시 시도해 주세요."
            default:
                return "서버가 파일 대신 오류(HTTP \(s))로 답했습니다."
            }
        }
        if expectedLength == 0 { return "서버가 빈 파일(0바이트)을 알렸습니다." }
        let m = (mime ?? "").lowercased().split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        if m.contains("mpegurl") { return "서버가 재생목록(HLS)을 돌려주었습니다. 파일 한 개가 아니라 받지 않았습니다." }
        if m == "application/dash+xml" { return "서버가 스트림 목록(DASH)을 돌려주었습니다. 파일 한 개가 아니라 받지 않았습니다." }
        if m.hasPrefix("video/") || m.hasPrefix("audio/") { return nil }
        let ext = (fileName as NSString).pathExtension.lowercased()
        if ["application/octet-stream", "binary/octet-stream", "application/mp4", "application/x-matroska", "application/force-download", ""].contains(m),
           videoExtensions.contains(ext) { return nil }
        if m.hasPrefix("text/") || m == "application/json" || m.contains("html") || m.contains("xml") {
            return "영상 파일 대신 웹 문서(\(m))가 왔습니다. 로그인·보호 화면이거나 만료된 주소일 수 있어 받지 않았습니다."
        }
        return "영상 파일 형식이 아닌 응답(\(m.isEmpty ? "형식 미표시" : m))이라 받지 않았습니다."
    }

    /// File name for the saved file: WebKit's suggestion, made safe, never hidden, with a media extension.
    static func fileName(suggested: String, mime: String?) -> String {
        var base = (suggested as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "_")
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "video" }
        base = String(base.prefix(200))
        let ext = (base as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return base }
        let m = (mime ?? "").lowercased()
        let mapped: String? = [
            "video/mp4": "mp4", "video/webm": "webm", "video/quicktime": "mov", "video/x-m4v": "m4v",
            "video/x-matroska": "mkv", "audio/mpeg": "mp3", "audio/mp4": "m4a", "audio/aac": "aac",
        ][m.split(separator: ";").first.map(String.init) ?? ""]
        return mapped.map { base + "." + $0 } ?? base
    }

    /// Free space check before the transfer starts (nil = enough or unknown).
    static func insufficientSpaceReason(folder: URL, expectedLength: Int64) -> String? {
        guard expectedLength > 0,
              let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        let margin: Int64 = 256 * 1024 * 1024
        guard free < expectedLength + margin else { return nil }
        let f = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
        let n = ByteCountFormatter.string(fromByteCount: expectedLength, countStyle: .file)
        return "저장할 공간이 부족합니다(필요 \(n), 남은 공간 \(f)). 받지 않았습니다."
    }
}

/// What a direct page download carries besides WebKit's own download object.
struct DirectPageDownloadContext {
    /// Normalized address: one transfer per address at a time.
    let key: String
    let pageURL: String
    /// What the open page announces about this video (standard metadata); nil = nothing.
    var expectation: DirectFileExpectation? = nil
    /// Called once the list entry exists (job id) so the tab can show it.
    let started: @MainActor (String) -> Void
    /// Called with the reason when the transfer was not started or was refused by the server's answer.
    let refused: @MainActor (String) -> Void
}

/// Owns WebKit's WKDownload objects for ordinary files (not tied to a browser tab, so closing the tab keeps the
/// transfer and its list entry consistent). Progress, success and failure are mirrored into AppModel.jobs.
///
/// A *direct page download* is the same machinery started from the web view that has the page open
/// (`WKWebView.startDownload(using:)`, the official WebKit API): same view, same session, no other process or URLSession
/// carries the transfer. The finished file is checked locally before it is moved to its final name.
@MainActor
final class FileDownloadCoordinator: NSObject, WKDownloadDelegate {
    private unowned let app: FileDownloadHosting
    /// `workDir` is a fresh, uniquely named directory created by this coordinator next to the final folder: WebKit writes
    /// only inside it, and only this directory is ever deleted. The finished file is then moved to its final name
    /// without replacing anything (see `moveWithoutReplacing`).
    private struct Entry {
        var jobId: String?; var folder: URL?; var name = ""; var workDir: URL?; var partial: URL?
        var pageURL: String?
        var cancelRequested = false; var observers: [NSKeyValueObservation] = []
        var direct: DirectPageDownloadContext?
        var expectedLength: Int64 = -1
        /// The finished file is being checked locally (direct downloads only).
        var checking = false
        var checkCancel: (() -> Void)?
    }
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var activeDirectKeys: Set<String> = []

    init(app: FileDownloadHosting) { self.app = app }

    func adopt(_ download: WKDownload) {
        download.delegate = self
        let fileURL = download.originalRequest?.url?.absoluteString
        let pageURL = [download.webView?.url, download.originalRequest?.mainDocumentURL]
            .compactMap { $0?.absoluteString }
            .first { $0 != fileURL }
        entries[ObjectIdentifier(download)] = Entry(pageURL: pageURL)
    }

    /// Starts the direct page download in `webView` (the view that has the page open) and nowhere else.
    /// Returns false (after reporting the reason) when this address is already being received.
    @discardableResult
    func startDirect(in webView: WKWebView, request: URLRequest, context: DirectPageDownloadContext) -> Bool {
        guard activeDirectKeys.insert(context.key).inserted else {
            context.refused("같은 영상을 이미 받는 중입니다. 진행 상황은 '다운로드 > 진행 중'에서 볼 수 있습니다.")
            return false
        }
        // The delegate must be set before this handler returns: WebKit asks for the destination right after it, and a
        // download without a delegate at that moment is cancelled by WebKit itself ("cancelled", no list entry).
        // Hopping to another main-actor task here made that a race that a busy or background app can lose.
        webView.startDownload(using: request) { [weak self] download in
            let attach: @MainActor (FileDownloadCoordinator?) -> Void = { owner in
                guard let owner else { download.cancel { _ in }; return }
                download.delegate = owner
                owner.entries[ObjectIdentifier(download)] = Entry(pageURL: context.pageURL, direct: context)
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { attach(self) }
            } else {
                DispatchQueue.main.sync { MainActor.assumeIsolated { attach(self) } }
            }
        }
        return true
    }

    private func release(_ entry: Entry) {
        if let key = entry.direct?.key { activeDirectKeys.remove(key) }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let folder: URL
        if !app.destinationFolder.isEmpty {
            folder = URL(fileURLWithPath: (app.destinationFolder as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        }
        let key = ObjectIdentifier(download)
        let direct = entries[key]?.direct
        if let direct {
            let http = response as? HTTPURLResponse
            let candidateName = DirectPageDownload.fileName(suggested: suggestedFilename, mime: response.mimeType)
            let reason = DirectPageDownload.refusalReason(status: http?.statusCode, mime: response.mimeType,
                                                          expectedLength: response.expectedContentLength, fileName: candidateName)
                ?? DirectPageDownload.insufficientSpaceReason(folder: folder, expectedLength: response.expectedContentLength)
            if let reason {
                if let e = entries.removeValue(forKey: key) { release(e) }
                direct.refused(reason)
                completionHandler(nil)
                return
            }
        } else if let http = response as? HTTPURLResponse, (400...599).contains(http.statusCode) {
            entries.removeValue(forKey: key)
            app.showAlert("서버가 파일 대신 오류(HTTP \(http.statusCode))로 답해 받지 않았습니다.")
            completionHandler(nil)
            return
        }
        let name = direct != nil ? DirectPageDownload.fileName(suggested: suggestedFilename, mime: response.mimeType)
                                 : Self.safeFileName(suggestedFilename)
        let workDir = folder.appendingPathComponent(".HanTool-\(UUID().uuidString).part", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            // Not `withIntermediateDirectories`: this fails if the name already exists, so the directory is certainly new.
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: false)
        } catch {
            if let e = entries.removeValue(forKey: key) { release(e) }
            let text = "파일을 받을 폴더를 준비하지 못했습니다: \(error.localizedDescription)"
            if let direct { direct.refused(text) } else { app.showAlert(text) }
            completionHandler(nil)
            return
        }
        let partial = workDir.appendingPathComponent(name)

        let jobId = app.beginFileDownload(source: download.originalRequest?.url?.absoluteString ?? response.url?.absoluteString ?? "",
                                          destination: folder.appendingPathComponent(name).path,
                                          partDirectory: workDir.path, partFile: partial.path,
                                          pageURL: entries[key]?.pageURL) { [weak self, weak download] in
            self?.requestCancel(key: key, download: download)
        }
        var entry = entries[key] ?? Entry()
        entry.jobId = jobId
        entry.folder = folder
        entry.name = name
        entry.workDir = workDir
        entry.partial = partial
        entry.expectedLength = response.expectedContentLength
        let progress = download.progress
        let expected = response.expectedContentLength
        let push: @Sendable (Progress) -> Void = { [weak self] p in
            let done = p.completedUnitCount
            let total = p.totalUnitCount > 0 ? p.totalUnitCount : expected
            Task { @MainActor in self?.app.updateFileDownload(jobId: jobId, downloaded: done, total: total) }
        }
        entry.observers = [
            progress.observe(\.completedUnitCount, options: [.new]) { p, _ in push(p) },
            progress.observe(\.totalUnitCount, options: [.new]) { p, _ in push(p) }
        ]
        entries[key] = entry
        direct?.started(jobId)
        completionHandler(partial)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = ObjectIdentifier(download)
        guard let entry = entries[key] else { return }
        if entry.cancelRequested { return }   // the cancel completion cleans up
        guard let jobId = entry.jobId, let folder = entry.folder, let partial = entry.partial else {
            entries[key] = nil
            release(entry)
            return
        }
        app.markFileDownloadTransferred(jobId: jobId)
        if entry.direct != nil {
            beginDirectCheck(key: key, entry: entry, jobId: jobId, partial: partial)
            return
        }
        entries[key] = nil
        if let final = Self.moveWithoutReplacing(partial, intoFolder: folder, name: entry.name) {
            let gone = removeOwnedWorkDir(entry)
            app.finishFileDownload(jobId: jobId, path: final.path, error: nil, keepPart: !gone, successMessage: nil)
        } else {
            // The finished file stays in our work directory (not deleted) so nothing already received is lost.
            app.finishFileDownload(jobId: jobId, path: partial.path,
                                   error: "받은 파일을 \(folder.path) 폴더에 저장하지 못했습니다. 완성된 파일은 여기에 보존되어 있습니다: \(partial.path)",
                                   keepPart: true, successMessage: nil)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        guard let entry = entries[key] else { return }
        if entry.cancelRequested { return }   // the cancel completion cleans up
        entries[key] = nil
        release(entry)
        let gone = removeOwnedWorkDir(entry)
        guard let jobId = entry.jobId, let folder = entry.folder else {
            // The server answered but WebKit stopped before a destination was chosen (no list entry yet).
            entry.direct?.refused("영상을 받지 못했습니다: \(error.localizedDescription)")
            return
        }
        (app as? AppModel)?.noteFileDownloadError(jobId: jobId, error: error)
        let left = gone ? "" : " 받던 임시 폴더는 자동 삭제하지 않고 보존했습니다: \(entry.workDir?.path ?? "")"
        app.finishFileDownload(jobId: jobId, path: folder.appendingPathComponent(entry.name).path,
                               error: "파일을 받지 못했습니다: \(error.localizedDescription)" + left, keepPart: !gone, successMessage: nil)
    }

    // MARK: Direct downloads: local check of the finished file, then the final move

    private func beginDirectCheck(key: ObjectIdentifier, entry: Entry, jobId: String, partial: URL) {
        // WebKit's finish is not proof of a whole file when the server announced a length: it must match exactly.
        let size = ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size]) as? NSNumber)?.int64Value ?? -1
        if entry.expectedLength > 0, size != entry.expectedLength {
            entries[key] = nil
            release(entry)
            let gone = removeOwnedWorkDir(entry)
            app.finishFileDownload(jobId: jobId, path: partial.path,
                                   error: "받은 크기(\(max(size, 0))바이트)가 서버가 알린 크기(\(entry.expectedLength)바이트)와 달라 저장하지 않았습니다."
                                        + (gone ? "" : " 받은 파일은 임시 폴더에 보존했습니다: \(partial.path)"),
                                   keepPart: !gone, successMessage: nil)
            return
        }
        guard let work = entry.workDir else { return }
        var e = entry
        e.checking = true
        entries[key] = e
        app.setFileDownloadMessage(jobId: jobId, message: "받은 영상을 저장하기 전에 끝까지 검사하는 중입니다...")
        let cancel = app.checkDirectFile(path: partial.path, workDirectory: work.path, jobId: jobId,
                                         expectation: entry.direct?.expectation) { [weak self] verdict in
            self?.directCheckDone(key: key, verdict: verdict)
        }
        if var again = entries[key] { again.checkCancel = cancel; entries[key] = again } else { cancel() }
    }

    private func directCheckDone(key: ObjectIdentifier, verdict: DirectFileVerdict) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        release(entry)
        guard let jobId = entry.jobId, let folder = entry.folder, let partial = entry.partial else { return }
        if entry.cancelRequested || verdict == .cancelled {
            // The job is already marked cancelled by the app; only our own work folder goes.
            let gone = removeOwnedWorkDir(entry)
            if gone { app.clearFilePart(jobId: jobId) } else { app.keepFilePart(jobId: jobId) }
            return
        }
        switch verdict {
        case .ok:
            if let final = Self.moveWithoutReplacing(partial, intoFolder: folder, name: entry.name) {
                let gone = removeOwnedWorkDir(entry)
                app.finishFileDownload(jobId: jobId, path: final.path, error: nil, keepPart: !gone,
                                       successMessage: "열린 페이지에서 직접 받아 끝까지 검사한 뒤 저장했습니다.")
            } else {
                app.finishFileDownload(jobId: jobId, path: partial.path,
                                       error: "검사를 마친 영상을 \(folder.path) 폴더에 저장하지 못했습니다. 완성된 파일은 여기에 보존되어 있습니다: \(partial.path)",
                                       keepPart: true, successMessage: nil)
            }
        case .defect(let why):
            let gone = removeOwnedWorkDir(entry)
            app.finishFileDownload(jobId: jobId, path: partial.path,
                                   error: "받은 영상을 검사했더니 문제가 있어 저장하지 않았습니다. \(why) "
                                        + "다른 방식으로 다시 받지 않았습니다."
                                        + (gone ? "" : " 임시 폴더는 보존했습니다: \(partial.path)"),
                                   keepPart: !gone, successMessage: nil)
        case .unavailable(let why):
            app.finishFileDownload(jobId: jobId, path: partial.path,
                                   error: "받은 영상을 끝까지 검사하지 못해 저장하지 않았습니다. \(why) 받은 파일은 지우지 않고 임시 폴더에 보존했습니다: \(partial.path)",
                                   keepPart: true, successMessage: nil)
        case .cancelled:
            break
        }
    }

    /// User cancel: the job is already marked cancelled by AppModel. The entry (and so the work directory) stays owned
    /// until WebKit reports the cancel as completed; only then is our own work directory removed.
    private func requestCancel(key: ObjectIdentifier, download: WKDownload?) {
        guard var entry = entries[key], !entry.cancelRequested else { return }
        if entry.checking {
            // The transfer is over; stop the local check. Its end removes our work folder.
            entry.cancelRequested = true
            entries[key] = entry
            entry.checkCancel?()
            return
        }
        guard let download else { return }
        entry.cancelRequested = true
        entries[key] = entry
        download.cancel { [weak self] _ in
            Task { @MainActor in
                guard let self, let done = self.entries.removeValue(forKey: key) else { return }
                self.release(done)
                let gone = self.removeOwnedWorkDir(done)
                if let jobId = done.jobId {
                    if gone { self.app.clearFilePart(jobId: jobId) } else { self.app.keepFilePart(jobId: jobId) }
                }
            }
        }
    }

    /// Only the directory this coordinator created for this transfer (never a path that merely had a chosen name).
    /// Returns whether the directory is confirmed gone; only then may the record forget its location.
    @discardableResult
    private func removeOwnedWorkDir(_ entry: Entry) -> Bool {
        guard let dir = entry.workDir else { return true }
        do {
            try FileManager.default.removeItem(at: dir)
            return true
        } catch {
            // A failed removal (e.g. NAS dropped mid-transfer) is "gone" only if the folder is positively confirmed absent.
            return Self.isPartFolderConfirmedAbsent(dir.path)
        }
    }

    /// Final name " (2)", " (3)", ... when taken. `renamex_np(RENAME_EXCL)` fails instead of replacing, so a file another
    /// app or the user created in the meantime is never overwritten.
    static func moveWithoutReplacing(_ source: URL, intoFolder folder: URL, name: String) -> URL? {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for n in 1...10_000 {
            let leaf = n == 1 ? name : (ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            let target = folder.appendingPathComponent(leaf)
            if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            if errno != EEXIST { return nil }
        }
        return nil
    }

    private static func safeFileName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "_")
        return base.isEmpty || base == "." || base == ".." ? "download" : String(base.prefix(200))
    }

    /// True only when `lstat` reports ENOENT while the parent folder is readable and, for `/Volumes/<name>/…` paths,
    /// the volume itself is a live mount. Any other outcome (permission error, detached volume, unreadable parent) is
    /// "unknown" and must keep the record.
    static func isPartFolderConfirmedAbsent(_ dir: String) -> Bool {
        var st = stat()
        guard lstat(dir, &st) != 0, errno == ENOENT else { return false }
        let parent = (dir as NSString).deletingLastPathComponent
        var parentStat = stat()
        guard stat(parent, &parentStat) == 0, (parentStat.st_mode & S_IFMT) == S_IFDIR,
              access(parent, R_OK | X_OK) == 0 else { return false }
        let comps = (dir as NSString).pathComponents
        if comps.count >= 3, comps[0] == "/", comps[1] == "Volumes" {
            let volume = "/Volumes/" + comps[2]
            var volStat = stat(), volumesStat = stat()
            guard stat(volume, &volStat) == 0, stat("/Volumes", &volumesStat) == 0,
                  volStat.st_dev != volumesStat.st_dev else { return false }
        }
        return true
    }
}
