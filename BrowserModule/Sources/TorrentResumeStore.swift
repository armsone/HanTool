import Foundation
import CryptoKit
import Darwin

public enum TorrentResumeState: String, Codable, Equatable {
    case queued
    case downloading
    case paused
    case publishing
    case published
    case failed
    case cancelled
}

public struct TorrentResumeEntry: Codable, Identifiable, Equatable {
    public let id: UUID
    public var title: String
    public var originalSourcePath: String
    public var metadataFileName: String
    public var metadataSHA256: String
    public var destinationPath: String
    public var stagingDirName: String
    public var localTestMode: Bool
    public var state: TorrentResumeState
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var progress: Double
    public var publishedTargetPath: String?
    public var lastError: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var sourceKind: String?
    public var infoHash: String?
    public var infoHashV2: String?
    public var magnetFileName: String?

    public init(
        id: UUID,
        title: String,
        originalSourcePath: String,
        metadataFileName: String,
        metadataSHA256: String,
        destinationPath: String,
        stagingDirName: String,
        localTestMode: Bool,
        state: TorrentResumeState = .queued,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        progress: Double = 0.0,
        publishedTargetPath: String? = nil,
        lastError: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        sourceKind: String? = nil,
        infoHash: String? = nil,
        infoHashV2: String? = nil,
        magnetFileName: String? = nil
    ) {
        self.id = id
        self.title = title
        self.originalSourcePath = originalSourcePath
        self.metadataFileName = metadataFileName
        self.metadataSHA256 = metadataSHA256
        self.destinationPath = destinationPath
        self.stagingDirName = stagingDirName
        self.localTestMode = localTestMode
        self.state = state
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.progress = progress
        self.publishedTargetPath = publishedTargetPath
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.sourceKind = sourceKind
        self.infoHash = infoHash
        self.infoHashV2 = infoHashV2
        self.magnetFileName = magnetFileName
    }

    public var isPendingMagnetMetadata: Bool {
        sourceKind == "magnet" && metadataFileName.isEmpty
    }
}

public struct TorrentPublishJournalRecord: Codable {
    public let task_id: String?
    public let state: String
    public let candidate_target: String?
    public let target_file: String?
    public let staging_source: String?
    public let total_bytes: Int64?
    public let updated_at: String?
}

public struct TorrentStagingOwnerMarker: Codable {
    public let task_id: String?
    public let info_hash: String
    public let info_hash_v2: String?
    public let best_name: String
    public let dest_real_path: String
    public let created_at: String
}

public enum TorrentPublishReconcileOutcome {
    case committed(targetURL: URL)
    case notCommitted
}

public struct TorrentResumeError: LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
    public init(_ message: String) {
        self.message = message
    }
}

@MainActor
public final class TorrentResumeStore {
    public static let maxMetadataBytes: Int64 = 20 * 1024 * 1024
    public static let stagingPrefix = ".ht_torrent_staging_"
    public static let ownerMarkerFileName = ".ht_torrent_owner.json"

    private var storeDirectory: URL
    private var entriesCache: [TorrentResumeEntry] = []
    private var loaded: Bool = false

    public init(storeDirectory: URL? = nil) {
        self.storeDirectory = storeDirectory ?? Self.defaultStoreDirectory()
    }

    public static func defaultStoreDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["HTTPSDOWN_APP_SUPPORT_DIR"], override.hasPrefix("/") {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support", isDirectory: true)
        return support.appendingPathComponent("HttpsDown", isDirectory: true)
    }

    public var currentStoreDirectory: URL {
        storeDirectory
    }

    public var resumeBaseDirectory: URL {
        storeDirectory.appendingPathComponent("torrent-resume", isDirectory: true)
    }

    public var journalURL: URL {
        resumeBaseDirectory.appendingPathComponent("journal.json", isDirectory: false)
    }

    public var metadataDirectory: URL {
        resumeBaseDirectory.appendingPathComponent("metadata", isDirectory: true)
    }

    public var publishDirectory: URL {
        resumeBaseDirectory.appendingPathComponent("publish", isDirectory: true)
    }

    public var magnetsDirectory: URL {
        resumeBaseDirectory.appendingPathComponent("magnets", isDirectory: true)
    }

    public func magnetURL(for id: UUID) -> URL {
        magnetsDirectory.appendingPathComponent("\(id.uuidString).magnet", isDirectory: false)
    }

    public func resolvingMetadataURL(for id: UUID, generation: Int) -> URL {
        metadataDirectory.appendingPathComponent("\(id.uuidString).torrent.resolving-\(generation)", isDirectory: false)
    }

    public func configure(storeDirectory: URL) {
        if self.storeDirectory.standardizedFileURL.path != storeDirectory.standardizedFileURL.path {
            self.storeDirectory = storeDirectory
            self.entriesCache = []
            self.loaded = false
        }
    }

    /// Read-only startup check: returns true if a durable resume journal exists with any pending/resumable entries.
    public static func hasPendingEntries(storeDirectory: URL? = nil) -> Bool {
        let base = (storeDirectory ?? defaultStoreDirectory()).appendingPathComponent("torrent-resume", isDirectory: true)
        let journal = base.appendingPathComponent("journal.json", isDirectory: false)
        var st = stat()
        guard lstat(journal.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        guard let data = try? Data(contentsOf: journal),
              let entries = try? makeDecoder().decode([TorrentResumeEntry].self, from: data) else {
            return false
        }
        return !entries.isEmpty
    }

    public func metadataURL(for entry: TorrentResumeEntry) -> URL {
        metadataDirectory.appendingPathComponent("\(entry.id.uuidString).torrent", isDirectory: false)
    }

    public func publishJournalURL(for id: UUID) -> URL {
        publishDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }

    public func stagingURL(for entry: TorrentResumeEntry) -> URL {
        URL(fileURLWithPath: entry.destinationPath, isDirectory: true)
            .appendingPathComponent("\(Self.stagingPrefix)\(entry.id.uuidString)", isDirectory: true)
    }

    public func loadEntries() -> [TorrentResumeEntry] {
        if loaded {
            return entriesCache
        }
        loaded = true
        let fm = FileManager.default
        guard fm.fileExists(atPath: journalURL.path) else {
            entriesCache = []
            return []
        }
        var st = stat()
        guard lstat(journalURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              let data = try? Data(contentsOf: journalURL),
              let decoded = try? Self.makeDecoder().decode([TorrentResumeEntry].self, from: data) else {
            // Preserve unreadable journal aside instead of clobbering user state
            let aside = resumeBaseDirectory.appendingPathComponent("journal.unreadable-\(Int(Date().timeIntervalSince1970)).json")
            try? fm.moveItem(at: journalURL, to: aside)
            entriesCache = []
            return []
        }
        entriesCache = decoded
        return decoded
    }

    @discardableResult
    public func saveEntries(_ entries: [TorrentResumeEntry]) -> Bool {
        entriesCache = entries
        loaded = true
        do {
            try ensureDirectories()
            let data = try Self.makeEncoder().encode(entries)
            try data.write(to: journalURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
            return true
        } catch {
            return false
        }
    }

    public func updateEntry(id: UUID, mutate: (inout TorrentResumeEntry) -> Void) {
        var entries = loadEntries()
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        mutate(&entries[idx])
        entries[idx].updatedAt = Date()
        _ = saveEntries(entries)
    }

    public func removeEntry(id: UUID) {
        var entries = loadEntries()
        let before = entries.count
        entries.removeAll { $0.id == id }
        if entries.count != before {
            _ = saveEntries(entries)
        }
    }

    public func validateSourceTorrent(at url: URL) -> Result<(data: Data, sha256: String, standardizedPath: String), TorrentResumeError> {
        guard url.isFileURL else {
            return .failure(TorrentResumeError("유효한 로컬 토렌트 파일 경로가 아닙니다."))
        }
        let path = url.standardizedFileURL.path
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return .failure(TorrentResumeError("원본 토렌트 파일을 찾을 수 없습니다: \(url.lastPathComponent)"))
        }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFREG else {
            return .failure(TorrentResumeError("원본 토렌트 파일이 안전한 일반 파일이 아닙니다: \(url.lastPathComponent)"))
        }
        let size = Int64(st.st_size)
        guard size > 0, size <= Self.maxMetadataBytes else {
            return .failure(TorrentResumeError("토렌트 파일 크기가 비어 있거나 안전 한도(20MB)를 초과합니다: \(url.lastPathComponent)"))
        }
        guard access(path, R_OK) == 0, let data = try? Data(contentsOf: url) else {
            return .failure(TorrentResumeError("토렌트 파일을 읽을 수 없습니다: \(url.lastPathComponent)"))
        }
        guard Int64(data.count) == size, Self.isValidTorrentMetadata(data) else {
            return .failure(TorrentResumeError("손상되었거나 지원하지 않는 토렌트 메타데이터입니다: \(url.lastPathComponent)"))
        }
        return .success((data, Self.sha256Hex(data), path))
    }

    public func validateDestinationDirectory(at url: URL) -> Result<String, TorrentResumeError> {
        let path = url.standardizedFileURL.path
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return .failure(TorrentResumeError("저장 폴더를 찾을 수 없거나 연결되어 있지 않습니다: \(path)"))
        }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFDIR else {
            return .failure(TorrentResumeError("저장 폴더가 안전하지 않거나 디렉토리가 아닙니다: \(path)"))
        }
        let comps = (path as NSString).pathComponents
        if comps.count >= 3, comps[0] == "/", comps[1] == "Volumes" {
            let volume = "/Volumes/" + comps[2]
            var volStat = stat()
            var volumesStat = stat()
            guard stat(volume, &volStat) == 0,
                  stat("/Volumes", &volumesStat) == 0,
                  volStat.st_dev != volumesStat.st_dev else {
                return .failure(TorrentResumeError("저장 볼륨이 연결되어 있지 않습니다: \(volume)"))
            }
        }
        guard access(path, R_OK | W_OK | X_OK) == 0 else {
            return .failure(TorrentResumeError("저장 폴더에 읽기/쓰기 권한이 없습니다: \(path)"))
        }
        return .success(path)
    }

    public func prepareAndPersistNewEntry(
        id: UUID,
        sourceURL: URL,
        validatedSource: (data: Data, sha256: String, standardizedPath: String),
        destinationPath: String,
        localTestMode: Bool,
        infoHash: String? = nil,
        infoHashV2: String? = nil
    ) -> Result<TorrentResumeEntry, TorrentResumeError> {
        do {
            try ensureDirectories()
        } catch {
            return .failure(TorrentResumeError("이어받기 저장소를 준비하지 못했습니다: \(error.localizedDescription)"))
        }

        let metaFileName = "\(id.uuidString).torrent"
        let metaURL = metadataDirectory.appendingPathComponent(metaFileName, isDirectory: false)
        do {
            try validatedSource.data.write(to: metaURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaURL.path)
        } catch {
            try? FileManager.default.removeItem(at: metaURL)
            return .failure(TorrentResumeError("토렌트 메타데이터 사본을 저장하지 못했습니다: \(error.localizedDescription)"))
        }

        let title = sourceURL.deletingPathExtension().lastPathComponent
        let derived = (infoHash == nil && infoHashV2 == nil) ? TorrentMagnet.torrentIdentities(fromTorrentData: validatedSource.data) : nil
        let resolvedV1 = infoHash?.lowercased() ?? derived?.v1
        let resolvedV2 = infoHashV2?.lowercased() ?? derived?.v2
        let entry = TorrentResumeEntry(
            id: id,
            title: title.isEmpty ? "토렌트 다운로드" : title,
            originalSourcePath: validatedSource.standardizedPath,
            metadataFileName: metaFileName,
            metadataSHA256: validatedSource.sha256,
            destinationPath: destinationPath,
            stagingDirName: "\(Self.stagingPrefix)\(id.uuidString)",
            localTestMode: localTestMode,
            state: .queued,
            sourceKind: "file",
            infoHash: resolvedV1,
            infoHashV2: resolvedV2,
            magnetFileName: nil
        )

        var entries = loadEntries()
        entries.append(entry)
        guard saveEntries(entries) else {
            try? FileManager.default.removeItem(at: metaURL)
            return .failure(TorrentResumeError("이어받기 작업 기록을 저장하지 못했습니다."))
        }
        return .success(entry)
    }

    public func prepareAndPersistNewMagnetEntry(
        id: UUID,
        validatedMagnet: ValidatedMagnetURI,
        destinationPath: String,
        localTestMode: Bool
    ) -> Result<TorrentResumeEntry, TorrentResumeError> {
        do {
            try ensureDirectories()
        } catch {
            return .failure(TorrentResumeError("마그넷 저장소를 준비하지 못했습니다: \(error.localizedDescription)"))
        }

        let magFileName = "\(id.uuidString).magnet"
        let magURL = magnetURL(for: id)
        guard let magData = validatedMagnet.canonicalURI.data(using: .utf8),
              magData.count > 0,
              magData.count <= TorrentMagnet.maxMagnetLength else {
            return .failure(TorrentResumeError("정규화된 마그넷 주소가 허용 크기(8KB)를 초과합니다."))
        }
        do {
            try magData.write(to: magURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: magURL.path)
        } catch {
            try? FileManager.default.removeItem(at: magURL)
            return .failure(TorrentResumeError("마그넷 작업 정보를 저장하지 못했습니다: \(error.localizedDescription)"))
        }

        let entry = TorrentResumeEntry(
            id: id,
            title: TorrentMagnet.defaultDisplayTitle(for: validatedMagnet),
            originalSourcePath: "",
            metadataFileName: "",
            metadataSHA256: "",
            destinationPath: destinationPath,
            stagingDirName: "\(Self.stagingPrefix)\(id.uuidString)",
            localTestMode: localTestMode,
            state: .queued,
            sourceKind: "magnet",
            infoHash: validatedMagnet.v1InfoHashHex,
            infoHashV2: validatedMagnet.v2InfoHashHex,
            magnetFileName: magFileName
        )

        var entries = loadEntries()
        entries.append(entry)
        guard saveEntries(entries) else {
            try? FileManager.default.removeItem(at: magURL)
            return .failure(TorrentResumeError("마그넷 이어받기 기록을 저장하지 못했습니다."))
        }
        return .success(entry)
    }

    public func promoteResolvedMagnetMetadata(
        id: UUID,
        resolvingURL: URL,
        expectedInfoHash: String?,
        expectedInfoHashV2: String? = nil,
        resolvedTitle: String?,
        resolvedTotalBytes: Int64
    ) -> Result<(metadataURL: URL, sha256: String, finalTitle: String?, v1InfoHash: String?, v2InfoHash: String?), TorrentResumeError> {
        var entries = loadEntries()
        guard let idx = entries.firstIndex(where: { $0.id == id }) else {
            return .failure(TorrentResumeError("마그넷 작업 기록을 찾을 수 없습니다."))
        }
        let existing = entries[idx]
        let expV1 = (expectedInfoHash?.isEmpty == false) ? expectedInfoHash?.lowercased() : nil
        let expV2 = (expectedInfoHashV2?.isEmpty == false) ? expectedInfoHashV2?.lowercased() : nil
        let existingV1 = (existing.infoHash?.isEmpty == false) ? existing.infoHash?.lowercased() : nil
        let existingV2 = (existing.infoHashV2?.isEmpty == false) ? existing.infoHashV2?.lowercased() : nil

        guard existing.state != .cancelled,
              existing.isPendingMagnetMetadata,
              (expV1 != nil || expV2 != nil),
              existingV1 == expV1,
              existingV2 == expV2 else {
            return .failure(TorrentResumeError("이미 처리되었거나 취소된 마그넷 메타데이터 전환입니다."))
        }

        var st = stat()
        guard lstat(resolvingURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1,
              Int64(st.st_size) > 0,
              Int64(st.st_size) <= Self.maxMetadataBytes,
              let metaData = try? Data(contentsOf: resolvingURL),
              let summary = TorrentMagnet.inspectTorrentMetadata(fromTorrentData: metaData) else {
            return .failure(TorrentResumeError("수신한 마그넷 메타데이터의 무결성 또는 형식 검증에 실패했습니다."))
        }

        if let expV1, (!summary.isV1 || summary.v1InfoHashHex != expV1) {
            return .failure(TorrentResumeError("수신한 메타데이터의 v1 정보 해시(btih)가 일치하지 않습니다."))
        }
        if let expV2, (!summary.isV2 || summary.v2InfoHashHex != expV2) {
            return .failure(TorrentResumeError("수신한 메타데이터의 v2 정보 해시(btmh)가 일치하지 않습니다."))
        }

        let sha256 = Self.sha256Hex(metaData)
        let finalMetaName = "\(id.uuidString).torrent"
        let finalMetaURL = metadataDirectory.appendingPathComponent(finalMetaName, isDirectory: false)
        do {
            try ensureDirectories()
            try metaData.write(to: finalMetaURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: finalMetaURL.path)
        } catch {
            try? FileManager.default.removeItem(at: finalMetaURL)
            return .failure(TorrentResumeError("검증된 토렌트 메타데이터를 저장하지 못했습니다: \(error.localizedDescription)"))
        }

        let sanitizedTitle = resolvedTitle.flatMap { TorrentMagnet.sanitizeDisplayName($0) }
        entries[idx].metadataFileName = finalMetaName
        entries[idx].metadataSHA256 = sha256
        entries[idx].infoHash = summary.v1InfoHashHex
        entries[idx].infoHashV2 = summary.v2InfoHashHex
        entries[idx].magnetFileName = nil
        if let sanitizedTitle, !sanitizedTitle.isEmpty {
            entries[idx].title = sanitizedTitle
        }
        if resolvedTotalBytes > 0 {
            entries[idx].totalBytes = resolvedTotalBytes
        }
        entries[idx].state = .queued
        entries[idx].lastError = nil
        entries[idx].updatedAt = Date()

        guard saveEntries(entries) else {
            try? FileManager.default.removeItem(at: finalMetaURL)
            return .failure(TorrentResumeError("전환된 메타데이터 작업 기록을 저장하지 못했습니다."))
        }

        let magURL = magnetURL(for: id)
        var magStat = stat()
        if lstat(magURL.path, &magStat) == 0, (magStat.st_mode & S_IFMT) == S_IFREG {
            try? FileManager.default.removeItem(at: magURL)
        }
        try? FileManager.default.removeItem(at: resolvingURL)
        return .success((finalMetaURL, sha256, sanitizedTitle, summary.v1InfoHashHex, summary.v2InfoHashHex))
    }

    public func validateRestoredMagnetPendingEntry(_ entry: TorrentResumeEntry) -> Result<(magnetURL: URL, infoHash: String?, infoHashV2: String?, destinationURL: URL), TorrentResumeError> {
        let expectedV1 = (entry.infoHash?.isEmpty == false) ? entry.infoHash?.lowercased() : nil
        let expectedV2 = (entry.infoHashV2?.isEmpty == false) ? entry.infoHashV2?.lowercased() : nil
        let validV1 = (expectedV1 == nil || expectedV1?.count == 40)
        let validV2 = (expectedV2 == nil || expectedV2?.count == 64)
        guard entry.isPendingMagnetMetadata,
              validV1, validV2,
              (expectedV1 != nil || expectedV2 != nil),
              entry.magnetFileName == "\(entry.id.uuidString).magnet",
              entry.stagingDirName == "\(Self.stagingPrefix)\(entry.id.uuidString)" else {
            return .failure(TorrentResumeError("저장된 마그넷 대기 작업 식별자 형식이 올바르지 않습니다."))
        }

        let magURL = magnetURL(for: entry.id)
        var magStat = stat()
        guard lstat(magURL.path, &magStat) == 0,
              (magStat.st_mode & S_IFMT) == S_IFREG,
              magStat.st_uid == getuid(),
              magStat.st_nlink == 1,
              Int64(magStat.st_size) > 0,
              Int64(magStat.st_size) <= Int64(TorrentMagnet.maxMagnetLength),
              let magData = try? Data(contentsOf: magURL),
              let magStr = String(data: magData, encoding: .utf8),
              case .success(let parsed) = TorrentMagnet.parse(magStr),
              parsed.v1InfoHashHex == expectedV1,
              parsed.v2InfoHashHex == expectedV2 else {
            return .failure(TorrentResumeError("보관된 마그넷 입력이 손상되었거나 정보 해시가 일치하지 않아 복구할 수 없습니다."))
        }

        let destURL = URL(fileURLWithPath: entry.destinationPath, isDirectory: true)
        switch validateDestinationDirectory(at: destURL) {
        case .failure(let err):
            return .failure(err)
        case .success:
            break
        }

        let stageURL = stagingURL(for: entry)
        var stageStat = stat()
        if lstat(stageURL.path, &stageStat) == 0 {
            return .failure(TorrentResumeError("메타데이터 미완료 단계에 예기치 않은 스테이징 경로가 있어 보호를 위해 중단했습니다."))
        } else if errno != ENOENT {
            return .failure(TorrentResumeError("임시 스테이징 폴더 상태를 확인할 수 없습니다 (오류 코드: \(errno))."))
        }

        return .success((magURL, expectedV1, expectedV2, destURL))
    }

    public func validateRestoredEntry(_ entry: TorrentResumeEntry) -> Result<(metadataURL: URL, destinationURL: URL), TorrentResumeError> {
        let expectedMetaName = "\(entry.id.uuidString).torrent"
        guard entry.metadataFileName == expectedMetaName,
              entry.stagingDirName == "\(Self.stagingPrefix)\(entry.id.uuidString)" else {
            return .failure(TorrentResumeError("저장된 작업 식별자 형식이 올바르지 않습니다."))
        }

        let metaURL = metadataURL(for: entry)
        var metaStat = stat()
        guard lstat(metaURL.path, &metaStat) == 0,
              (metaStat.st_mode & S_IFMT) == S_IFREG,
              metaStat.st_uid == getuid(),
              metaStat.st_nlink == 1,
              Int64(metaStat.st_size) > 0,
              Int64(metaStat.st_size) <= Self.maxMetadataBytes,
              let metaData = try? Data(contentsOf: metaURL),
              Self.sha256Hex(metaData) == entry.metadataSHA256,
              let summary = TorrentMagnet.inspectTorrentMetadata(fromTorrentData: metaData) else {
            return .failure(TorrentResumeError("앱이 보관한 토렌트 메타데이터가 없거나 손상되어 이어받을 수 없습니다."))
        }
        if let expectedHash = entry.infoHash, !expectedHash.isEmpty {
            guard summary.isV1, summary.v1InfoHashHex == expectedHash.lowercased() else {
                return .failure(TorrentResumeError("저장된 토렌트 v1 정보 해시가 일치하지 않아 보호를 위해 중단했습니다."))
            }
        }
        if let expectedHashV2 = entry.infoHashV2, !expectedHashV2.isEmpty {
            guard summary.isV2, summary.v2InfoHashHex == expectedHashV2.lowercased() else {
                return .failure(TorrentResumeError("저장된 토렌트 v2 정보 해시가 일치하지 않아 보호를 위해 중단했습니다."))
            }
        }

        let destURL = URL(fileURLWithPath: entry.destinationPath, isDirectory: true)
        switch validateDestinationDirectory(at: destURL) {
        case .failure(let err):
            return .failure(err)
        case .success:
            break
        }

        let stageURL = stagingURL(for: entry)
        var stageStat = stat()
        if lstat(stageURL.path, &stageStat) == 0 {
            guard Self.isVerifiedOwnedStagingDirectory(stagingURL: stageURL, destinationURL: destURL, taskID: entry.id) else {
                return .failure(TorrentResumeError("임시 스테이징 폴더 소유권 또는 안전성 검증에 실패해 보호를 위해 중단했습니다."))
            }
        } else if errno != ENOENT {
            return .failure(TorrentResumeError("임시 스테이징 폴더 상태를 확인할 수 없습니다 (오류 코드: \(errno))."))
        }

        return .success((metaURL, destURL))
    }

    public func reconcilePublishJournal(for entry: TorrentResumeEntry) -> TorrentPublishReconcileOutcome {
        let pjURL = publishJournalURL(for: entry.id)
        var st = stat()
        guard lstat(pjURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1,
              let data = try? Data(contentsOf: pjURL),
              let pj = try? JSONDecoder().decode(TorrentPublishJournalRecord.self, from: data),
              pj.task_id == entry.id.uuidString else {
            return .notCommitted
        }

        let destURL = URL(fileURLWithPath: entry.destinationPath, isDirectory: true)
        guard let destReal = Self.realPath(destURL.path) else {
            return .notCommitted
        }

        if pj.state == "committed", let targetPath = pj.target_file, !targetPath.isEmpty {
            let targetURL = URL(fileURLWithPath: targetPath)
            if Self.isPathDirectChild(targetURL.path, ofRealParent: destReal),
               Self.isValidPublishedOutput(at: targetURL) {
                return .committed(targetURL: targetURL)
            }
        }

        if pj.state == "publishing",
           let candidatePath = pj.candidate_target, !candidatePath.isEmpty,
           let stagingSource = pj.staging_source, !stagingSource.isEmpty {
            var srcStat = stat()
            let sourceMovedAway = (lstat(stagingSource, &srcStat) != 0 && errno == ENOENT)
            let targetURL = URL(fileURLWithPath: candidatePath)
            if sourceMovedAway,
               Self.isPathDirectChild(targetURL.path, ofRealParent: destReal),
               Self.isValidPublishedOutput(at: targetURL) {
                return .committed(targetURL: targetURL)
            }
        }

        return .notCommitted
    }

    public func cleanupTaskArtifacts(for id: UUID, stagingURL: URL?, destinationURL: URL?, removeStaging: Bool) {
        if removeStaging, let stagingURL, let destinationURL {
            if Self.isVerifiedOwnedStagingDirectory(stagingURL: stagingURL, destinationURL: destinationURL, taskID: id) {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        }
        let metaURL = metadataDirectory.appendingPathComponent("\(id.uuidString).torrent", isDirectory: false)
        var metaStat = stat()
        if lstat(metaURL.path, &metaStat) == 0, (metaStat.st_mode & S_IFMT) == S_IFREG {
            try? FileManager.default.removeItem(at: metaURL)
        }
        let pjURL = publishJournalURL(for: id)
        var pjStat = stat()
        if lstat(pjURL.path, &pjStat) == 0, (pjStat.st_mode & S_IFMT) == S_IFREG {
            try? FileManager.default.removeItem(at: pjURL)
        }
        let magURL = magnetURL(for: id)
        var magStat = stat()
        if lstat(magURL.path, &magStat) == 0, (magStat.st_mode & S_IFMT) == S_IFREG {
            try? FileManager.default.removeItem(at: magURL)
        }
        if let metaItems = try? FileManager.default.contentsOfDirectory(at: metadataDirectory, includingPropertiesForKeys: nil) {
            let prefix = "\(id.uuidString).torrent.resolving-"
            for item in metaItems where item.lastPathComponent.hasPrefix(prefix) {
                var itemStat = stat()
                if lstat(item.path, &itemStat) == 0, (itemStat.st_mode & S_IFMT) == S_IFREG {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
        removeEntry(id: id)
    }

    public static func isVerifiedOwnedStagingDirectory(stagingURL: URL, destinationURL: URL, taskID: UUID) -> Bool {
        let expectedName = "\(stagingPrefix)\(taskID.uuidString)"
        guard stagingURL.lastPathComponent == expectedName else { return false }

        var stageStat = stat()
        guard lstat(stagingURL.path, &stageStat) == 0,
              (stageStat.st_mode & S_IFMT) == S_IFDIR,
              stageStat.st_uid == getuid(),
              (stageStat.st_mode & 0o077) == 0 else {
            return false
        }

        guard let destReal = realPath(destinationURL.path),
              let stageReal = realPath(stagingURL.path),
              stageReal == (destReal as NSString).appendingPathComponent(expectedName) else {
            return false
        }

        let markerURL = stagingURL.appendingPathComponent(ownerMarkerFileName, isDirectory: false)
        var markerStat = stat()
        guard lstat(markerURL.path, &markerStat) == 0,
              (markerStat.st_mode & S_IFMT) == S_IFREG,
              markerStat.st_uid == getuid(),
              markerStat.st_nlink == 1,
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(TorrentStagingOwnerMarker.self, from: data),
              marker.task_id == taskID.uuidString,
              marker.dest_real_path == destReal else {
            return false
        }

        return isTreeSafeInsideStaging(rootPath: stagingURL.path, ownerUID: getuid())
    }

    private static func isTreeSafeInsideStaging(rootPath: String, ownerUID: uid_t) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: rootPath, isDirectory: true),
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in false }
        ) else {
            return false
        }
        for case let itemURL as URL in enumerator {
            var st = stat()
            guard lstat(itemURL.path, &st) == 0 else { return false }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                return false
            }
            if st.st_uid != ownerUID {
                return false
            }
            if kind == S_IFREG {
                if st.st_nlink != 1 { return false }
            } else if kind != S_IFDIR {
                return false
            }
        }
        return true
    }

    private static func isPathDirectChild(_ path: String, ofRealParent realParent: String) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        guard let resolvedParent = realPath(parent) else { return false }
        return resolvedParent == realParent
    }

    public static func isValidPublishedOutput(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFDIR {
            return true
        }
        if kind == S_IFREG {
            return st.st_size > 0
        }
        return false
    }

    public static func realPath(_ path: String) -> String? {
        guard let cStr = Darwin.realpath(path, nil) else { return nil }
        defer { free(cStr) }
        return String(cString: cStr)
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func isValidTorrentMetadata(_ data: Data) -> Bool {
        return TorrentMagnet.inspectTorrentMetadata(fromTorrentData: data) != nil
    }

    public static func isValidV1TorrentMetadata(_ data: Data) -> Bool {
        return TorrentMagnet.inspectTorrentMetadata(fromTorrentData: data)?.isV1 == true
    }

    private func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: storeDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: resumeBaseDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: metadataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: publishDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: magnetsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
