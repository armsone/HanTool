import SwiftUI
import AppKit
import Foundation
import Combine
import Darwin
import Security

// MARK: - Engine Name Constant

public let kTorrentEngineDisplayName = "Copyright Act, Article 30 (Reproduction for Private Use)"

// MARK: - Torrent Download State & Message Models

struct TorrentPeerHolding: Decodable, Equatable {
    let pieces: Int
    let total: Int
    let minimum: Bool?

    var label: String {
        guard total > 0 else { return "미확인" }
        let percent = 100.0 * Double(pieces) / Double(total)
        if percent > 0 && percent < 0.1 { return minimum == true ? "최소 1조각" : "0.1% 미만" }
        let rounded = (percent * 10).rounded(.down) / 10
        return String(format: "%g%%", rounded) + (minimum == true ? " 이상" : "")
    }
}

// One anonymous connection; the number is meaningful only within the current helper process.
public struct TorrentPeerRow: Decodable, Equatable, Identifiable {
    public let id: UInt64
    let holding: TorrentPeerHolding?
    let received: Int64
    let rate: Int64
    let state: String
}

public struct TorrentPeerHealth: Decodable, Equatable {
    let found: Int?
    let receiving: Int?
    let rows: [TorrentPeerRow]?
    let connected: Int
    let choking: Int
    let requests: Int
    let useful: Int
}

public struct TorrentPeerProgressMessage: Decodable {
    public let peer_health: TorrentPeerHealth?
    public let type: String
    public let state: String?
    public let bytes_completed: Int64?
    public let total_bytes: Int64?
    public let progress: Double?
    public let download_rate: Int64?
    public let peers_count: Int?
    public let target_file: String?
    public let info_hash: String?
    public let info_hash_v2: String?
    public let title: String?
    public let message: String?
    public let no_upload_enforced: Bool?
    public let public_ip_visible: Bool?
    public let engine_name: String?
}

public enum TorrentUploadAttemptEvent: Equatable {
    case tally(TorrentUploadTally)
    case ended // output is over; a run without an applied tally is unknown
    case aborted // the helper never started
}

/// Reads the helper's stdout for both the live handler and the shutdown drain, so that a report
/// cannot be lost between them: reading and noting it happen under one lock.
final class TorrentHelperOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var line = Data()
    private var noted: TorrentUploadTally?

    var tally: TorrentUploadTally? {
        lock.lock(); defer { lock.unlock() }
        return noted
    }

    /// Nil when nothing is readable right now; empty at end of output.
    func read(_ descriptor: Int32) -> Data? {
        lock.lock(); defer { lock.unlock() }
        var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 0) > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count < 0 { return errno == EINTR || errno == EAGAIN ? nil : Data() }
        let data = Data(buffer[0..<count])
        for byte in data {
            if byte != 0x0A {
                // Reports are tiny; an oversized line is some other message.
                if line.count <= 4096 { line.append(byte) }
                continue
            }
            if noted == nil, line.count <= 4096 { noted = TorrentUploadTally.parse(line) }
            // Noted here so that live reads and the shutdown drain each see a report exactly once.
            TorrentRetryObservationStore.shared?.record(line)
            line.removeAll(keepingCapacity: true)
        }
        return data
    }
}

public enum TorrentSourceKind: String, Equatable {
    case file
    case magnet
}

public enum MagnetEnqueueOutcome: Equatable {
    case enqueued(UUID)
    case retried(UUID)
    case alreadyActive(UUID)
    case invalid(String)
    case failed(String)
}

public enum TorrentTaskState: String, Equatable {
    case queued
    case running
    case paused // held by the user (pause or stop) until explicitly resumed
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        case .queued, .running, .paused:
            return false
        }
    }
}

private extension TorrentUserHold {
    var heldStatus: String { self == .pause ? "일시 정지됨" : "중지됨" }
    var pendingStatus: String { self == .pause ? "일시 정지 중..." : "중지 중..." }
}

/// "내 IP 숨기기". The saved switch is read only when a job is added; each job keeps its own copy.
@MainActor
public enum TorrentIPPrivacy {
    public static let defaultsKey = "HanTool.TorrentHideIP"

    /// Only an administrator-required relay overrides the job choice.
    public static var isProtectionForced: Bool {
        TorrentDownloadTask.isManagedRelayRequired()
    }

    /// ON unless a stored `false` says otherwise.
    public static var hideIPForNewJob: Bool {
        guard !isProtectionForced,
              let value = UserDefaults.standard.object(forKey: defaultsKey) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return true }
        return value.boolValue
    }

    static let retryRefusal = "같은 작업이 'IP 숨기기'를 끈 상태로 남아 있습니다. 숨겨서 받으려면 목록에서 제거한 뒤 다시 추가해 주세요."
}

@MainActor
public final class TorrentDownloadTask: ObservableObject, Identifiable {
    public let id: UUID
    public let torrentFileURL: URL
    public let destinationDirectoryURL: URL
    public let sourceKind: TorrentSourceKind
    @Published public private(set) var title: String
    @Published public private(set) var torrentFileSize: Int64
    public let localTestMode: Bool
    /// Fixed for the life of the job; metadata, data, resume and restart all use it.
    public let hideIP: Bool
    public private(set) var metadataFileURL: URL?
    public let publishJournalURL: URL?
    public private(set) var metadataSHA256: String?
    public private(set) var infoHash: String?
    public private(set) var infoHashV2: String?
    public private(set) var magnetFileURL: URL?
    private let resolvingMetadataDirectory: URL?
    public let isResumedTask: Bool

    @Published public var state: TorrentTaskState = .queued {
        // Peer rows are live only; never carry them into another run.
        didSet { if state != .running { peerHealth = nil } }
    }
    @Published public var progress: Double = 0.0
    @Published public var downloadedBytes: Int64 = 0
    @Published public var totalBytes: Int64 = 0
    @Published public var downloadRate: Int64 = 0
    @Published public var peersCount: Int = 0
    @Published public private(set) var peerHealth: TorrentPeerHealth?
    @Published public var statusMessage: String = "대기 중..."
    @Published public var errorMessage: String? = nil
    @Published public var completedFileURL: URL? = nil
    // Non-nil while running means a hold was requested and the helper has not exited yet.
    @Published public private(set) var userHold: TorrentUserHold?
    /// Mirror of the persisted record, refreshed on run state changes only.
    @Published public internal(set) var uploadCoverage: TorrentUploadCoverage?
    private var helperOutput: TorrentHelperOutput?
    private var uploadAttemptOpen = false

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    public private(set) var stagingDirectoryURL: URL?
    private var activeGeneration: Int = 0
    private var receivedCompleteMessage: Bool = false
    private var receivedMetadataResolvedMessage: Bool = false
    private var resolvedMetadataTitle: String? = nil
    private var resolvedMetadataTotalBytes: Int64 = 0
    private var isResolvingMetadataPhase: Bool = false
    private var resolvingMetadataURL: URL? = nil
    private var rawBuffer: Data = Data()
    private var pipeEOFReached: Bool = false
    private var processExitCode: Int32? = nil
    private var didFinishTerminalTransition: Bool = false
    private var cancellationRequested: Bool = false
    private var hasRecordedHistory: Bool = false
    private var hasAttemptedRun: Bool = false
    private var pendingCancelTerminationWorkItem: DispatchWorkItem?
    private var pendingResolveTimeoutWorkItem: DispatchWorkItem?
    private var lastPersistedBytes: Int64 = 0
    private var lastProgressPersistDate: Date = .distantPast
    private var isAwaitingRelay: Bool = false
    // Baseline for "data actually arrived"; nil after a launch or phase message, so rechecked bytes don't count.
    private var lastReportedBytes: Int64? = nil

    public var isPendingMetadataResolution: Bool {
        metadataFileURL == nil && magnetFileURL != nil
    }

    /// Returns true once the run is marked open on disk and its report is wanted.
    public var onUploadAttemptWillStart: ((TorrentDownloadTask) -> Bool)?
    public var onUploadAttemptEvent: ((TorrentDownloadTask, TorrentUploadAttemptEvent) -> Void)?
    public var onTerminalStateChanged: ((TorrentDownloadTask) -> Void)?
    public var onCompletedSuccess: ((TorrentDownloadTask, URL) -> Void)?
    public var onProgressPersistNeeded: ((TorrentDownloadTask) -> Void)?
    public var onPromoteResolvedMetadata: ((TorrentDownloadTask, URL, String?, Int64) -> Result<(metadataURL: URL, sha256: String, finalTitle: String?, v1InfoHash: String?, v2InfoHash: String?), TorrentResumeError>)?
    public var onMetadataResolvedQueued: ((TorrentDownloadTask) -> Void)?

    public init(
        id: UUID = UUID(),
        torrentFileURL: URL,
        destinationDirectoryURL: URL,
        localTestMode: Bool = false,
        title: String? = nil,
        metadataFileURL: URL? = nil,
        publishJournalURL: URL? = nil,
        metadataSHA256: String? = nil,
        isResumedTask: Bool = false,
        initialDownloadedBytes: Int64 = 0,
        initialTotalBytes: Int64 = 0,
        initialProgress: Double = 0.0,
        initialState: TorrentTaskState = .queued,
        initialStatusMessage: String = "대기 중...",
        initialErrorMessage: String? = nil,
        sourceKind: TorrentSourceKind = .file,
        infoHash: String? = nil,
        infoHashV2: String? = nil,
        magnetFileURL: URL? = nil,
        resolvingMetadataDirectory: URL? = nil,
        hideIP: Bool = true
    ) {
        self.hideIP = hideIP
        self.id = id
        self.torrentFileURL = torrentFileURL
        self.destinationDirectoryURL = destinationDirectoryURL
        self.sourceKind = sourceKind
        self.title = title ?? torrentFileURL.deletingPathExtension().lastPathComponent
        self.localTestMode = localTestMode
        self.metadataFileURL = metadataFileURL
        self.publishJournalURL = publishJournalURL
        self.metadataSHA256 = metadataSHA256
        self.infoHash = (infoHash?.isEmpty == false) ? infoHash?.lowercased() : nil
        self.infoHashV2 = (infoHashV2?.isEmpty == false) ? infoHashV2?.lowercased() : nil
        self.magnetFileURL = magnetFileURL
        self.resolvingMetadataDirectory = resolvingMetadataDirectory
        self.isResumedTask = isResumedTask
        self.hasAttemptedRun = isResumedTask && metadataFileURL != nil
        self.stagingDirectoryURL = destinationDirectoryURL.appendingPathComponent("\(TorrentResumeStore.stagingPrefix)\(id.uuidString)")
        self.state = initialState
        self.downloadedBytes = initialDownloadedBytes
        self.totalBytes = initialTotalBytes
        self.progress = initialProgress
        self.statusMessage = initialStatusMessage
        self.errorMessage = initialErrorMessage
        self.lastPersistedBytes = initialDownloadedBytes
        let sizePath = (metadataFileURL ?? torrentFileURL).path
        if metadataFileURL != nil || sourceKind == .file,
           let attrs = try? FileManager.default.attributesOfItem(atPath: sizePath),
           let size = attrs[.size] as? Int64 {
            self.torrentFileSize = size
        } else {
            self.torrentFileSize = 0
        }
    }

    public func start() {
        guard state == .queued else { return }

        activeGeneration += 1
        let currentGen = activeGeneration

        errorMessage = nil
        completedFileURL = nil
        if !hasAttemptedRun && downloadedBytes == 0 {
            progress = 0.0
            downloadedBytes = 0
            totalBytes = 0
        }
        downloadRate = 0
        peersCount = 0
        isAwaitingRelay = false
        lastReportedBytes = nil
        receivedCompleteMessage = false
        receivedMetadataResolvedMessage = false
        resolvedMetadataTitle = nil
        resolvedMetadataTotalBytes = 0
        rawBuffer = Data()
        pipeEOFReached = false
        processExitCode = nil
        didFinishTerminalTransition = false
        cancellationRequested = false
        userHold = nil
        pendingCancelTerminationWorkItem?.cancel()
        pendingCancelTerminationWorkItem = nil
        pendingResolveTimeoutWorkItem?.cancel()
        pendingResolveTimeoutWorkItem = nil

        if metadataFileURL == nil, magnetFileURL != nil {
            startMagnetResolution(generation: currentGen)
        } else {
            launchTorrentDownload(generation: currentGen)
        }
    }

    private func startMagnetResolution(generation currentGen: Int) {
        guard let helperURL = Self.resolveHelperURL() else {
            failStart("토렌트 도우미(HTTTorrentHelper)를 찾을 수 없습니다.")
            return
        }
        let validV1 = (infoHash == nil || infoHash?.count == 40)
        let validV2 = (infoHashV2 == nil || infoHashV2?.count == 64)
        guard let magnetURL = magnetFileURL,
              validV1, validV2,
              (infoHash != nil || infoHashV2 != nil) else {
            failStart("마그넷 작업 정보가 올바르지 않습니다.")
            return
        }

        var magStat = stat()
        guard lstat(magnetURL.path, &magStat) == 0,
              (magStat.st_mode & S_IFMT) == S_IFREG,
              magStat.st_uid == getuid(),
              magStat.st_nlink == 1 else {
            failStart("보관된 마그넷 입력 파일이 없거나 안전하지 않습니다.")
            return
        }

        var destStat = stat()
        guard lstat(destinationDirectoryURL.path, &destStat) == 0,
              (destStat.st_mode & S_IFMT) == S_IFDIR,
              access(destinationDirectoryURL.path, R_OK | W_OK | X_OK) == 0 else {
            failStart("저장 폴더에 접근할 수 없거나 쓰기 권한이 없습니다: \(destinationDirectoryURL.path)")
            return
        }

        let metaDir = resolvingMetadataDirectory
            ?? magnetURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("metadata", isDirectory: true)
        try? FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let resolvingURL = metaDir.appendingPathComponent("\(id.uuidString).torrent.resolving-\(currentGen)", isDirectory: false)
        try? FileManager.default.removeItem(at: resolvingURL)

        self.isResolvingMetadataPhase = true
        self.resolvingMetadataURL = resolvingURL

        var args = [
            "-resolve-magnet",
            "-magnet-file", magnetURL.path,
            "-torrent", resolvingURL.path,
            "-task-id", id.uuidString
        ]
        if let expectedV1 = infoHash {
            args.append(contentsOf: ["-expected-btih", expectedV1])
        }
        if let expectedV2 = infoHashV2 {
            args.append(contentsOf: ["-expected-btmh", expectedV2])
        }
        if localTestMode {
            args.append("-local-test")
        }
        guard appendNetworkRouteArgsIfNeeded(to: &args) else { return }

        launchHelperProcess(
            helperURL: helperURL,
            args: args,
            generation: currentGen,
            initialStatus: "파일 정보 받는 중",
            markAttemptedRun: false
        )
        // The embedded overlay bounds discovery and metadata lookup independently for each circuit.
        if state == .running && !args.contains("-public-overlay") {
            let resolveTimeout = DispatchWorkItem { [weak self] in
                guard let self,
                      self.activeGeneration == currentGen,
                      !self.didFinishTerminalTransition,
                      self.isResolvingMetadataPhase,
                      self.userHold == nil,
                      !self.cancellationRequested else { return }
                self.errorMessage = "피어로부터 파일 정보(메타데이터)를 받지 못해 시간 초과되었습니다."
                self.statusMessage = "시간 초과"
                if let proc = self.process, proc.isRunning {
                    proc.terminate()
                }
            }
            pendingResolveTimeoutWorkItem = resolveTimeout
            let timeout = args.contains("-relay-catalog") ? 85.0 : 55.0
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: resolveTimeout)
        }
    }

    private func launchTorrentDownload(generation currentGen: Int) {
        guard let helperURL = Self.resolveHelperURL() else {
            failStart("토렌트 도우미(HTTTorrentHelper)를 찾을 수 없습니다.")
            return
        }

        let effectiveTorrentURL = metadataFileURL ?? torrentFileURL
        var metaStat = stat()
        guard lstat(effectiveTorrentURL.path, &metaStat) == 0,
              (metaStat.st_mode & S_IFMT) == S_IFREG else {
            failStart("토렌트 메타데이터 파일이 없거나 안전하지 않습니다: \(effectiveTorrentURL.lastPathComponent)")
            return
        }

        var destStat = stat()
        guard lstat(destinationDirectoryURL.path, &destStat) == 0,
              (destStat.st_mode & S_IFMT) == S_IFDIR,
              access(destinationDirectoryURL.path, R_OK | W_OK | X_OK) == 0 else {
            failStart("저장 폴더에 접근할 수 없거나 쓰기 권한이 없습니다: \(destinationDirectoryURL.path)")
            return
        }

        // Staging directory path owned and exclusively created/verified by helper (0700).
        let stagingURL = destinationDirectoryURL.appendingPathComponent("\(TorrentResumeStore.stagingPrefix)\(id.uuidString)")
        self.stagingDirectoryURL = stagingURL
        self.isResolvingMetadataPhase = false
        self.resolvingMetadataURL = nil

        let useResumeMode = hasAttemptedRun
        var args = [
            "-torrent", effectiveTorrentURL.path,
            "-staging", stagingURL.path,
            "-dest", destinationDirectoryURL.path,
            "-task-id", id.uuidString
        ]
        if localTestMode {
            args.append("-local-test")
        }
        if useResumeMode {
            args.append("-resume")
        }
        if let pjURL = publishJournalURL {
            args.append(contentsOf: ["-publish-journal", pjURL.path])
        }
        guard appendNetworkRouteArgsIfNeeded(to: &args) else { return }

        launchHelperProcess(
            helperURL: helperURL,
            args: args,
            generation: currentGen,
            initialStatus: (useResumeMode || downloadedBytes > 0) ? "이어받기 준비 중..." : "다운로드 시작 중...",
            markAttemptedRun: true
        )
    }

    private static let managedRelayRequiredDefaultsKey = "HanTool.TorrentManagedRelayRequired"

    private static var managedRelayConfigURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("HanTool", isDirectory: true)
            .appendingPathComponent("ManagedRelay", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }

    public static func isManagedRelayRequired() -> Bool {
        if let path = managedRelayConfigURL?.path {
            var st = stat()
            if lstat(path, &st) == 0 || errno != ENOENT {
                if !UserDefaults.standard.bool(forKey: managedRelayRequiredDefaultsKey) {
                    UserDefaults.standard.set(true, forKey: managedRelayRequiredDefaultsKey)
                }
                return true
            }
        }
        return UserDefaults.standard.bool(forKey: managedRelayRequiredDefaultsKey)
    }

    private static func validatedManagedRelayConfigPath() -> Result<String, TorrentResumeError> {
        guard let path = managedRelayConfigURL?.path else {
            return .failure(TorrentResumeError("관리형 릴레이 설정 경로를 확인할 수 없습니다."))
        }
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return .failure(TorrentResumeError("관리형 릴레이 설정 파일이 없거나 접근할 수 없습니다. 직접 연결로 전환하지 않습니다."))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0,
              access(path, R_OK) == 0 else {
            return .failure(TorrentResumeError("관리형 릴레이 설정 파일이 유효하지 않거나 읽을 수 없습니다. 직접 연결로 전환하지 않습니다."))
        }
        return .success(path)
    }

    public static var bundledRelayPresent: Bool {
        Bundle.main.url(forResource: "HanToolRelay", withExtension: "json") != nil
    }

    // The macOS signature binds the operator catalog resource to this app's publisher.
    private static func hasTrustedRelayBundle() -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let rule = #"identifier "com.local.screentranslator" and anchor apple generic and certificate leaf[subject.OU] = "T7B4EPLHPK""# as CFString
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(rule, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static var relayIdentityDirectoryURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("HanTool", isDirectory: true)
            .appendingPathComponent("RelayIdentity", isDirectory: true)
    }

    private func appendNetworkRouteArgsIfNeeded(to args: inout [String]) -> Bool {
        if localTestMode {
            return true
        }
        if Self.isManagedRelayRequired() {
            switch Self.validatedManagedRelayConfigPath() {
            case .success(let configPath):
                args.append(contentsOf: ["-managed-relay", configPath])
                return true
            case .failure(let err):
                failStart(err.localizedDescription)
                return false
            }
        }
        if !hideIP {
            args.append("-allow-direct")
            return true
        }
        if TorrentWireGuardManager.shared.isEnabled {
            switch TorrentWireGuardManager.shared.validatedProfilePathForLaunch() {
            case .success(let profilePath):
                args.append(contentsOf: ["-wireguard-profile", profilePath])
                return true
            case .failure(let err):
                failStart(err.localizedDescription)
                return false
            }
        }
        if let catalogURL = Bundle.main.url(forResource: "HanToolRelay", withExtension: "json") {
            var st = stat()
            guard Self.hasTrustedRelayBundle(), lstat(catalogURL.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0,
                  access(catalogURL.path, R_OK) == 0 else {
                failStart("릴레이 카탈로그 파일이 없거나 읽을 수 없습니다. 직접 연결로 전환하지 않습니다.")
                return false
            }
            guard let identityDirURL = Self.relayIdentityDirectoryURL else {
                failStart("릴레이 신원 저장 경로를 확인할 수 없습니다.")
                return false
            }
            try? FileManager.default.createDirectory(
                at: identityDirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var dirStat = stat()
            guard lstat(identityDirURL.path, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR else {
                failStart("릴레이 신원 저장 폴더가 유효하지 않습니다.")
                return false
            }
            args.append(contentsOf: ["-relay-catalog", catalogURL.path, "-relay-identity-dir", identityDirURL.path])
            return true
        }
        args.append("-public-overlay")
        return true
    }

    private func failStart(_ message: String) {
        didFinishTerminalTransition = true
        state = .failed
        statusMessage = "실행 실패"
        errorMessage = message
        onTerminalStateChanged?(self)
    }

    private func launchHelperProcess(
        helperURL: URL,
        args: [String],
        generation currentGen: Int,
        initialStatus: String,
        markAttemptedRun: Bool
    ) {
        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = args

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        self.process = proc
        self.stdinPipe = inPipe
        self.stdoutPipe = outPipe
        self.state = .running
        self.statusMessage = initialStatus

        uploadAttemptOpen = onUploadAttemptWillStart?(self) ?? false
        if uploadAttemptOpen {
            var environment = ProcessInfo.processInfo.environment
            environment[TorrentUploadCoverage.environmentKey] = "1"
            proc.environment = environment
        }

        let output = TorrentHelperOutput()
        helperOutput = output
        let outHandle = outPipe.fileHandleForReading
        outHandle.readabilityHandler = { [weak self] handle in
            guard let data = output.read(handle.fileDescriptor) else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                DispatchQueue.main.async {
                    self?.handlePipeEOF(generation: currentGen)
                }
            } else {
                DispatchQueue.main.async {
                    self?.processIncomingData(data, generation: currentGen)
                }
            }
        }

        proc.terminationHandler = { [weak self] p in
            DispatchQueue.main.async {
                self?.handleProcessExit(exitCode: p.terminationStatus, generation: currentGen)
            }
        }

        do {
            try proc.run()
            if markAttemptedRun {
                self.hasAttemptedRun = true
            }
        } catch {
            self.didFinishTerminalTransition = true
            self.state = .failed
            self.statusMessage = "실행 실패"
            self.errorMessage = "도우미 실행 오류: \(error.localizedDescription)"
            if uploadAttemptOpen {
                uploadAttemptOpen = false
                onUploadAttemptEvent?(self, .aborted)
            }
            self.helperOutput = nil
            self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
            self.process?.terminationHandler = nil
            self.process = nil
            self.stdinPipe = nil
            self.stdoutPipe = nil
            if let resolvingURL = self.resolvingMetadataURL {
                try? FileManager.default.removeItem(at: resolvingURL)
                self.resolvingMetadataURL = nil
            }
            onTerminalStateChanged?(self)
        }
    }

    public func cancel() {
        if state == .queued || state == .failed {
            guard !didFinishTerminalTransition || state == .failed else { return }
            didFinishTerminalTransition = true
            cancellationRequested = true
            state = .cancelled
            statusMessage = "취소됨"
            errorMessage = nil
            downloadRate = 0
            peersCount = 0
            onTerminalStateChanged?(self)
            return
        }
        guard state == .running, userHold == nil, !cancellationRequested, !didFinishTerminalTransition else { return }
        if receivedCompleteMessage {
            return
        }
        cancellationRequested = true
        statusMessage = "취소 중..."
        if let writeHandle = stdinPipe?.fileHandleForWriting {
            if let cmdData = "CANCEL\n".data(using: .utf8) {
                try? writeHandle.write(contentsOf: cmdData)
            }
            try? writeHandle.close()
        }
        stdinPipe = nil
        let gen = activeGeneration
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.activeGeneration == gen, !self.didFinishTerminalTransition else { return }
            self.process?.terminate()
        }
        pendingCancelTerminationWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: fallback)
    }

    public var canRequestHold: Bool {
        switch state {
        case .queued, .paused:
            return true
        case .running:
            // Once the helper reported completion, completion wins.
            return !didFinishTerminalTransition && !cancellationRequested && !receivedCompleteMessage
        case .completed, .failed, .cancelled:
            return false
        }
    }

    /// Pause or stop. Partial data and metadata are kept. A running task stays `.running`
    /// (and keeps its slot) until the helper has exited and its output reached EOF.
    @discardableResult
    public func requestHold(_ hold: TorrentUserHold) -> Bool {
        guard canRequestHold, userHold != hold else { return false }
        let alreadySignalled = state == .running && userHold != nil
        userHold = hold
        guard state == .running else {
            state = .paused
            statusMessage = hold.heldStatus
            downloadRate = 0
            peersCount = 0
            onTerminalStateChanged?(self)
            return true
        }
        statusMessage = hold.pendingStatus
        if !alreadySignalled {
            sendPauseToHelper()
        }
        return true
    }

    private func sendPauseToHelper() {
        pendingResolveTimeoutWorkItem?.cancel()
        pendingResolveTimeoutWorkItem = nil
        if let writeHandle = stdinPipe?.fileHandleForWriting {
            // A helper that just exited must not raise SIGPIPE in the app.
            _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? writeHandle.write(contentsOf: Data("PAUSE\n".utf8))
            try? writeHandle.close()
        }
        stdinPipe = nil

        let gen = activeGeneration
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.activeGeneration == gen, !self.didFinishTerminalTransition else { return }
            self.process?.terminate()
            let lastResort = DispatchWorkItem { [weak self] in
                guard let self, self.activeGeneration == gen, !self.didFinishTerminalTransition,
                      let proc = self.process, proc.isRunning else { return }
                _ = Darwin.kill(proc.processIdentifier, SIGKILL)
            }
            self.pendingCancelTerminationWorkItem = lastResort
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: lastResort)
        }
        pendingCancelTerminationWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: fallback)
    }

    func restoreHold(_ hold: TorrentUserHold) {
        userHold = hold
        state = .paused
        statusMessage = hold.heldStatus
    }

    /// Fresh start after the staged data was discarded: no `-resume`, counters cleared.
    func resetForRestart(statusMessage: String) {
        guard state == .queued || state == .paused || state == .failed else { return }
        if state == .queued {
            state = .paused
        }
        resetForRetry(statusMessage: statusMessage)
        hasAttemptedRun = false
        progress = 0.0
        downloadedBytes = 0
        totalBytes = 0
        lastPersistedBytes = 0
    }

    public func resetForRetry(statusMessage: String = "다시 시도 대기 중...") {
        guard state == .failed || state == .paused else { return }
        userHold = nil
        errorMessage = nil
        completedFileURL = nil
        downloadRate = 0
        peersCount = 0
        receivedCompleteMessage = false
        receivedMetadataResolvedMessage = false
        resolvedMetadataTitle = nil
        resolvedMetadataTotalBytes = 0
        rawBuffer = Data()
        pipeEOFReached = false
        processExitCode = nil
        didFinishTerminalTransition = false
        cancellationRequested = false
        hasAttemptedRun = metadataFileURL != nil
        self.statusMessage = statusMessage
        self.state = .queued
    }

    public func pauseForAppShutdown(deadline: Date) {
        guard state == .running || state == .queued else { return }
        activeGeneration += 1
        didFinishTerminalTransition = true
        pendingCancelTerminationWorkItem?.cancel()
        pendingCancelTerminationWorkItem = nil
        pendingResolveTimeoutWorkItem?.cancel()
        pendingResolveTimeoutWorkItem = nil
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil

        if state == .running {
            if let writeHandle = stdinPipe?.fileHandleForWriting {
                if let cmdData = "PAUSE\n".data(using: .utf8) {
                    try? writeHandle.write(contentsOf: cmdData)
                }
                try? writeHandle.close()
            }
            if let proc = process {
                while proc.isRunning && Date() < deadline {
                    drainHelperOutput()
                    Thread.sleep(forTimeInterval: 0.015)
                }
                if proc.isRunning {
                    proc.terminate()
                    let termDeadline = Date().addingTimeInterval(0.4)
                    while proc.isRunning && Date() < termDeadline {
                        drainHelperOutput()
                        Thread.sleep(forTimeInterval: 0.015)
                    }
                }
            }
        }

        // Disconnecting: apply a report already written; otherwise the run is recorded as unknown.
        if uploadAttemptOpen {
            let drainDeadline = Date().addingTimeInterval(0.2)
            while !drainHelperOutput() && Date() < drainDeadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            if let tally = helperOutput?.tally {
                onUploadAttemptEvent?(self, .tally(tally))
            }
            endUploadAttempt()
        }
        TorrentRetryObservationStore.shared?.flush(timeout: 0.1)
        helperOutput = nil

        if let resolvingURL = resolvingMetadataURL {
            try? FileManager.default.removeItem(at: resolvingURL)
            resolvingMetadataURL = nil
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        downloadRate = 0
        peersCount = 0
        peerHealth = nil
        statusMessage = "일시 정지됨"
    }

    /// Consumes what is readable without blocking; true at end of output.
    @discardableResult
    private func drainHelperOutput() -> Bool {
        guard let output = helperOutput, let handle = stdoutPipe?.fileHandleForReading else { return true }
        while let data = output.read(handle.fileDescriptor) {
            if data.isEmpty { return true }
        }
        return false
    }

    private func endUploadAttempt() {
        guard uploadAttemptOpen else { return }
        uploadAttemptOpen = false
        onUploadAttemptEvent?(self, .ended)
    }

    public func terminateForAppShutdown() {
        pauseForAppShutdown(deadline: Date().addingTimeInterval(2.5))
    }

    private func processIncomingData(_ data: Data, generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }
        rawBuffer.append(data)

        while let newlineIndex = rawBuffer.firstIndex(of: 0x0A) {
            let lineData = rawBuffer.subdata(in: 0..<newlineIndex)
            rawBuffer.removeSubrange(0...newlineIndex)
            decodeAndHandleLineData(lineData, generation: generation)
        }
    }

    private func handlePipeEOF(generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }
        if !rawBuffer.isEmpty {
            let remaining = rawBuffer
            rawBuffer.removeAll(keepingCapacity: false)
            decodeAndHandleLineData(remaining, generation: generation)
        }
        pipeEOFReached = true
        evaluateTerminalTransitionIfReady(generation: generation)
    }

    private func handleProcessExit(exitCode: Int32, generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }
        processExitCode = exitCode
        evaluateTerminalTransitionIfReady(generation: generation)
    }

    private func decodeAndHandleLineData(_ lineData: Data, generation: Int) {
        guard let rawLine = String(data: lineData, encoding: .utf8) else { return }
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.hasPrefix("{") else { return }
        if let tally = TorrentUploadTally.parse(Data(line.utf8)) {
            if uploadAttemptOpen { onUploadAttemptEvent?(self, .tally(tally)) }
            return
        }
        if let utf8Data = line.data(using: .utf8),
           let msg = try? JSONDecoder().decode(TorrentPeerProgressMessage.self, from: utf8Data) {
            handleProgress(msg, generation: generation)
        }
    }

    private func handleProgress(_ msg: TorrentPeerProgressMessage, generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }

        // A relay wait is a route transition: rows from the previous connection set are stale.
        if Self.isRelayWait(msg) {
            if peerHealth != nil { peerHealth = nil }
        } else if let health = msg.peer_health {
            if peerHealth != health { peerHealth = health }
        } else if msg.type == "info" || msg.type == "error" || msg.type == "complete" {
            if peerHealth != nil { peerHealth = nil }
        }
        let isVerifyingInfo = (msg.type == "info" && msg.state == "verifying")
        // Route and error notices carry zero-valued counters without a transfer snapshot.
        if !isVerifyingInfo, let total = msg.total_bytes, total > 0 {
            self.totalBytes = total
            if let bytes = msg.bytes_completed {
                self.downloadedBytes = bytes
            }
            if let prog = msg.progress {
                self.progress = prog
            }
        }
        if let rate = msg.download_rate {
            self.downloadRate = rate
        }
        if let peers = msg.peers_count {
            self.peersCount = peers
        }

        switch msg.type {
        case "info", "waiting":
            applyPhaseStatus(msg)
        case "progress":
            applyTransferStatus(msg)
            let now = Date()
            if abs(self.downloadedBytes - lastPersistedBytes) >= 256 * 1024 ||
                now.timeIntervalSince(lastProgressPersistDate) >= 2.0 {
                lastPersistedBytes = self.downloadedBytes
                lastProgressPersistDate = now
                onProgressPersistNeeded?(self)
            }
        case "metadata_resolved":
            self.receivedMetadataResolvedMessage = true
            if let total = msg.total_bytes, total > 0 {
                self.resolvedMetadataTotalBytes = total
                self.totalBytes = total
            }
            if let resolvedName = msg.title, !resolvedName.isEmpty {
                self.resolvedMetadataTitle = TorrentMagnet.sanitizeDisplayName(resolvedName)
            }
        case "complete":
            self.receivedCompleteMessage = true
            self.downloadRate = 0
            self.peersCount = 0
            if let path = msg.target_file, !path.isEmpty {
                self.completedFileURL = URL(fileURLWithPath: path)
            }
            self.progress = 1.0
        case "error":
            self.errorMessage = msg.message ?? "알 수 없는 오류가 발생했습니다."
        default:
            break
        }
    }

    private static func isRelayWait(_ msg: TorrentPeerProgressMessage) -> Bool {
        msg.type == "waiting" || msg.state == "relay_wait"
    }

    private func enterRelayWait(_ msg: TorrentPeerProgressMessage) {
        isAwaitingRelay = true
        lastReportedBytes = nil
        downloadRate = 0
        peersCount = 0
        showStatus(msg.message ?? "릴레이 승인 대기 중...")
    }

    // A requested cancel or hold stays visible until the helper exits.
    private func showStatus(_ text: String) {
        guard !cancellationRequested, userHold == nil else { return }
        statusMessage = text
    }

    private func applyPhaseStatus(_ msg: TorrentPeerProgressMessage) {
        if Self.isRelayWait(msg) {
            enterRelayWait(msg)
            return
        }
        // The periodic metadata tick without any peer is not evidence that the relay wait ended.
        if isAwaitingRelay && msg.state == "resolving_metadata" && (msg.peers_count ?? 0) == 0 {
            return
        }
        lastReportedBytes = nil
        if msg.download_rate == nil {
            downloadRate = 0
        }
        if let text = msg.message {
            isAwaitingRelay = false
            showStatus(text)
        }
    }

    private func applyTransferStatus(_ msg: TorrentPeerProgressMessage) {
        if Self.isRelayWait(msg) {
            enterRelayWait(msg)
            return
        }
        // An omitted value in a progress report means zero, never "keep the previous one".
        downloadRate = msg.download_rate ?? 0
        peersCount = msg.peers_count ?? 0

        if msg.state == "verifying" {
            isAwaitingRelay = false
            lastReportedBytes = nil
            if let text = msg.message {
                showStatus(text)
            }
            return
        }

        let receivedData = lastReportedBytes.map { downloadedBytes > $0 } ?? false
        lastReportedBytes = downloadedBytes

        guard !isAwaitingRelay else { return }
        let currentHealth = peerHealth.flatMap { $0.connected == peersCount ? $0 : nil }

        if totalBytes > 0 && downloadedBytes >= totalBytes {
            showStatus("저장 마무리 중")
        } else if downloadRate > 0 || receivedData || (currentHealth?.receiving ?? 0) > 0 {
            showStatus("받는 중")
        } else if peersCount == 0 {
            showStatus("피어 찾는 중")
        } else if (currentHealth?.requests ?? 0) > 0 {
            showStatus("피어 응답 대기 중")
        } else {
            showStatus("피어 연결됨 · 수신 대기 중")
        }
    }

    private func evaluateTerminalTransitionIfReady(generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }
        guard pipeEOFReached, let exitCode = processExitCode else { return }

        // Settle before any completion copy, metadata promotion or cleanup reads the record.
        endUploadAttempt()
        helperOutput = nil

        pendingCancelTerminationWorkItem?.cancel()
        pendingCancelTerminationWorkItem = nil
        pendingResolveTimeoutWorkItem?.cancel()
        pendingResolveTimeoutWorkItem = nil
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        process = nil
        stdinPipe = nil
        stdoutPipe = nil

        if isResolvingMetadataPhase {
            let resolvingURL = self.resolvingMetadataURL
            self.resolvingMetadataURL = nil
            defer {
                if let resolvingURL {
                    try? FileManager.default.removeItem(at: resolvingURL)
                }
            }

            if receivedMetadataResolvedMessage && exitCode == 0 && !cancellationRequested,
               let resolvingURL,
               let promote = onPromoteResolvedMetadata {
                switch promote(self, resolvingURL, resolvedMetadataTitle, resolvedMetadataTotalBytes) {
                case .success(let promoted):
                    self.metadataFileURL = promoted.metadataURL
                    self.metadataSHA256 = promoted.sha256
                    self.infoHash = promoted.v1InfoHash
                    self.infoHashV2 = promoted.v2InfoHash
                    self.magnetFileURL = nil
                    if let finalTitle = promoted.finalTitle, !finalTitle.isEmpty {
                        self.title = finalTitle
                    }
                    if let attrs = try? FileManager.default.attributesOfItem(atPath: promoted.metadataURL.path),
                       let size = attrs[.size] as? Int64 {
                        self.torrentFileSize = size
                    }
                    self.isResolvingMetadataPhase = false
                    self.hasAttemptedRun = false
                    self.activeGeneration += 1
                    self.receivedCompleteMessage = false
                    self.receivedMetadataResolvedMessage = false
                    self.rawBuffer = Data()
                    self.pipeEOFReached = false
                    self.processExitCode = nil
                    self.didFinishTerminalTransition = false
                    self.cancellationRequested = false
                    self.downloadRate = 0
                    self.peersCount = 0
                    if let hold = userHold {
                        self.state = .paused
                        self.statusMessage = hold.heldStatus
                        self.errorMessage = nil
                        onTerminalStateChanged?(self)
                        return
                    }
                    self.state = .queued
                    self.statusMessage = "대기 중..."
                    onMetadataResolvedQueued?(self)
                    return
                case .failure(let err):
                    self.didFinishTerminalTransition = true
                    self.state = userHold == nil ? .failed : .paused
                    self.downloadRate = 0
                    self.peersCount = 0
                    self.statusMessage = userHold?.heldStatus ?? "오류 발생"
                    self.errorMessage = err.localizedDescription
                    onTerminalStateChanged?(self)
                    return
                }
            }

            self.didFinishTerminalTransition = true
            self.downloadRate = 0
            self.peersCount = 0
            if cancellationRequested {
                self.state = .cancelled
                self.statusMessage = "취소됨"
            } else if let hold = userHold {
                self.state = .paused
                self.statusMessage = hold.heldStatus
                self.errorMessage = nil
            } else {
                self.state = .failed
                self.statusMessage = exitCode != 0 ? "종료됨" : "오류 발생"
                if exitCode != 0 && errorMessage == nil {
                    errorMessage = "마그넷 메타데이터 도우미가 비정상 종료되었습니다 (코드: \(exitCode))."
                } else if errorMessage == nil {
                    errorMessage = "마그넷 파일 정보를 가져오지 못했습니다."
                }
            }
            onTerminalStateChanged?(self)
            return
        }

        didFinishTerminalTransition = true

        if receivedCompleteMessage && exitCode == 0,
           let finalURL = completedFileURL,
           Self.isValidSavedOutput(at: finalURL) {
            self.userHold = nil
            self.errorMessage = nil
            self.state = .completed
            self.statusMessage = "다운로드 완료"
            self.downloadRate = 0
            self.peersCount = 0
            self.progress = 1.0
            recordCompletionIfValid()
        } else if cancellationRequested {
            self.state = .cancelled
            self.statusMessage = "취소됨"
            self.downloadRate = 0
            self.peersCount = 0
        } else if let hold = userHold {
            self.state = .paused
            self.statusMessage = hold.heldStatus
            self.errorMessage = nil
            self.downloadRate = 0
            self.peersCount = 0
        } else {
            self.state = .failed
            self.downloadRate = 0
            self.peersCount = 0
            self.statusMessage = exitCode != 0 ? "종료됨" : "오류 발생"
            if exitCode != 0 && errorMessage == nil {
                errorMessage = "도우미 프로세스가 비정상 종료되었습니다 (코드: \(exitCode))."
            } else if !receivedCompleteMessage && errorMessage == nil {
                errorMessage = "다운로드 완료 메시지를 수신하지 못하고 프로세스가 종료되었습니다."
            } else if receivedCompleteMessage && errorMessage == nil {
                errorMessage = "저장된 출력 파일 또는 폴더를 확인할 수 없습니다."
            }
        }

        onTerminalStateChanged?(self)
    }

    func promoteReconciledCompletion(finalURL: URL) {
        self.completedFileURL = finalURL
        self.receivedCompleteMessage = true
        self.userHold = nil
        self.state = .completed
        self.statusMessage = "다운로드 완료"
        self.errorMessage = nil
        self.downloadRate = 0
        self.peersCount = 0
        self.progress = 1.0
        if self.totalBytes > 0 {
            self.downloadedBytes = self.totalBytes
        }
        recordCompletionIfValid()
    }

    private func recordCompletionIfValid() {
        guard !hasRecordedHistory,
              receivedCompleteMessage,
              let finalURL = completedFileURL,
              Self.isValidSavedOutput(at: finalURL) else {
            return
        }
        hasRecordedHistory = true
        onCompletedSuccess?(self, finalURL)
    }

    private static func isValidSavedOutput(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return false
        }
        if isDir.boolValue {
            return true
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int64 {
            return size > 0
        }
        return false
    }

    static func resolveHelperURL() -> URL? {
        if let bundledHelper = Bundle.main.url(forAuxiliaryExecutable: "HTTTorrentHelper") {
            return bundledHelper
        }
        let bundleHelpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/HTTTorrentHelper")
        if FileManager.default.fileExists(atPath: bundleHelpers.path) {
            return bundleHelpers
        }
        return nil
    }

    deinit {
        pendingCancelTerminationWorkItem?.cancel()
        pendingResolveTimeoutWorkItem?.cancel()
        try? stdinPipe?.fileHandleForWriting.close()
        process?.terminate()
    }
}

// MARK: - App-Lifetime Multi-Job Controller

@MainActor
public final class TorrentPeerDownloadSession: ObservableObject {
    public static let shared = TorrentPeerDownloadSession()

    public let maxConcurrentDownloads: Int = 3
    public let maxConcurrentMetadataResolutions: Int = 3

    @Published public private(set) var tasks: [TorrentDownloadTask] = []
    public weak var appModel: AppModel?

    private let resumeStore = TorrentResumeStore()
    private var taskCancellables: [UUID: AnyCancellable] = [:]
    private var isShuttingDown: Bool = false
    private var configuredStorePath: String? = nil
    // Finished tasks whose coverage did not reach the history file: their resume record is kept.
    private var unpreservedCompletions: Set<UUID> = []

    private init() {}

    public func bind(appModel: AppModel) {
        self.appModel = appModel
        let storeDir = appModel.config.storeDirectory
        resumeStore.configure(storeDirectory: storeDir)
        let storePath = storeDir.standardizedFileURL.path
        if configuredStorePath != storePath {
            configuredStorePath = storePath
            restorePersistedTasksIfNeeded()
        }
    }

    public var hasActiveDownloads: Bool {
        tasks.contains { $0.state == .running || $0.state == .queued }
    }

    public func enqueue(torrentURLs: [URL], destinationFolder: String, localTestMode: Bool = false) {
        guard !isShuttingDown else { return }
        if configuredStorePath == nil, let appModel = self.appModel {
            bind(appModel: appModel)
        }
        let destURL = URL(fileURLWithPath: destinationFolder, isDirectory: true)
        let destValidation = resumeStore.validateDestinationDirectory(at: destURL)
        let hideIP = TorrentIPPrivacy.hideIPForNewJob

        for url in torrentURLs {
            guard url.isFileURL, url.pathExtension.lowercased() == "torrent" else { continue }
            let standardizedPath = url.standardizedFileURL.path

            // Avoid duplicating an already active/queued task by source file path
            if tasks.contains(where: { !$0.state.isTerminal && $0.sourceKind == .file && $0.torrentFileURL.standardizedFileURL.path == standardizedPath }) {
                continue
            }

            if case .failure(let destErr) = destValidation {
                appendTransientFailedTask(url: url, destURL: destURL, localTestMode: localTestMode, message: destErr.localizedDescription)
                continue
            }
            guard case .success(let validDestPath) = destValidation else { continue }

            let sourceValidation = resumeStore.validateSourceTorrent(at: url)
            switch sourceValidation {
            case .failure(let srcErr):
                appendTransientFailedTask(url: url, destURL: destURL, localTestMode: localTestMode, message: srcErr.localizedDescription)
                continue
            case .success(let validatedSource):
                let identities = TorrentMagnet.torrentIdentities(fromTorrentData: validatedSource.data)
                let v1Hash = identities?.v1
                let v2Hash = identities?.v2

                switch checkTaskConflictOrMatch(
                    incomingV1: v1Hash,
                    incomingV2: v2Hash,
                    incomingSHA256: validatedSource.sha256,
                    incomingIsCompleteTorrent: true,
                    destPath: validDestPath
                ) {
                case .conflict(let conflictMessage):
                    appendTransientFailedTask(url: url, destURL: destURL, localTestMode: localTestMode, message: conflictMessage)
                    continue
                case .alreadyActive:
                    continue
                case .failedRetryable(let existingFailed):
                    // Adding again with hiding on must never restart a direct job.
                    if hideIP && !existingFailed.hideIP {
                        appendTransientFailedTask(url: url, destURL: destURL, localTestMode: localTestMode, message: TorrentIPPrivacy.retryRefusal)
                    } else {
                        _ = retryTask(id: existingFailed.id)
                    }
                    continue
                case .none:
                    break
                }

                let taskID = UUID()
                let persisted = resumeStore.prepareAndPersistNewEntry(
                    id: taskID,
                    sourceURL: url,
                    validatedSource: validatedSource,
                    destinationPath: validDestPath,
                    localTestMode: localTestMode,
                    infoHash: v1Hash,
                    infoHashV2: v2Hash,
                    hideIP: hideIP
                )
                switch persisted {
                case .failure(let persistErr):
                    appendTransientFailedTask(url: url, destURL: destURL, localTestMode: localTestMode, message: persistErr.localizedDescription)
                case .success(let entry):
                    let task = makeTask(
                        id: entry.id,
                        torrentFileURL: url,
                        destinationDirectoryURL: URL(fileURLWithPath: validDestPath, isDirectory: true),
                        localTestMode: localTestMode,
                        title: entry.title,
                        metadataFileURL: resumeStore.metadataURL(for: entry),
                        publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
                        metadataSHA256: entry.metadataSHA256,
                        isResumedTask: false,
                        initialDownloadedBytes: 0,
                        initialTotalBytes: 0,
                        initialProgress: 0.0,
                        initialState: .queued,
                        initialStatusMessage: "대기 중...",
                        initialErrorMessage: nil,
                        sourceKind: .file,
                        infoHash: entry.infoHash,
                        infoHashV2: entry.infoHashV2,
                        magnetFileURL: nil,
                        resolvingMetadataDirectory: resumeStore.metadataDirectory,
                        hideIP: entry.hidesIP
                    )
                    tasks.append(task)
                }
            }
        }
        pumpQueue()
    }

    @discardableResult
    public func enqueueMagnet(rawInput: String, destinationFolder: String, localTestMode: Bool = false) -> MagnetEnqueueOutcome {
        guard !isShuttingDown else {
            return .failed("앱이 종료 중입니다.")
        }
        if configuredStorePath == nil, let appModel = self.appModel {
            bind(appModel: appModel)
        }

        let validated: ValidatedMagnetURI
        switch TorrentMagnet.parse(rawInput) {
        case .failure(let err):
            return .invalid(err.message)
        case .success(let parsed):
            validated = parsed
        }

        let hideIP = TorrentIPPrivacy.hideIPForNewJob
        let destURL = URL(fileURLWithPath: destinationFolder, isDirectory: true)
        let validDestPath: String
        switch resumeStore.validateDestinationDirectory(at: destURL) {
        case .failure(let destErr):
            return .failed(destErr.localizedDescription)
        case .success(let path):
            validDestPath = path
        }

        switch checkTaskConflictOrMatch(
            incomingV1: validated.v1InfoHashHex,
            incomingV2: validated.v2InfoHashHex,
            incomingSHA256: nil,
            incomingIsCompleteTorrent: false,
            destPath: validDestPath
        ) {
        case .conflict(let conflictMessage):
            return .failed(conflictMessage)
        case .alreadyActive(let activeID):
            return .alreadyActive(activeID)
        case .failedRetryable(let existingFailed):
            if hideIP && !existingFailed.hideIP {
                return .failed(TorrentIPPrivacy.retryRefusal)
            }
            if retryTask(id: existingFailed.id) {
                return .retried(existingFailed.id)
            }
            return .failed(existingFailed.errorMessage ?? "실패한 마그넷 작업을 다시 시작하지 못했습니다.")
        case .none:
            break
        }

        let taskID = UUID()
        switch resumeStore.prepareAndPersistNewMagnetEntry(
            id: taskID,
            validatedMagnet: validated,
            destinationPath: validDestPath,
            localTestMode: localTestMode,
            hideIP: hideIP
        ) {
        case .failure(let persistErr):
            return .failed(persistErr.localizedDescription)
        case .success(let entry):
            let task = makeTask(
                id: entry.id,
                torrentFileURL: URL(fileURLWithPath: "/dev/null"),
                destinationDirectoryURL: URL(fileURLWithPath: validDestPath, isDirectory: true),
                localTestMode: localTestMode,
                title: entry.title,
                metadataFileURL: nil,
                publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
                metadataSHA256: nil,
                isResumedTask: false,
                initialDownloadedBytes: 0,
                initialTotalBytes: 0,
                initialProgress: 0.0,
                initialState: .queued,
                initialStatusMessage: "파일 정보 받는 중 대기...",
                initialErrorMessage: nil,
                sourceKind: .magnet,
                infoHash: entry.infoHash,
                infoHashV2: entry.infoHashV2,
                magnetFileURL: resumeStore.magnetURL(for: entry.id),
                resolvingMetadataDirectory: resumeStore.metadataDirectory,
                hideIP: entry.hidesIP
            )
            tasks.append(task)
            pumpQueue()
            return .enqueued(entry.id)
        }
    }

    private enum IdentityCheckOutcome {
        case none
        case alreadyActive(UUID)
        case failedRetryable(TorrentDownloadTask)
        case conflict(String)
    }

    private func evaluateIdentityAgainstTask(
        incomingV1: String?,
        incomingV2: String?,
        incomingSHA256: String?,
        incomingIsCompleteTorrent: Bool,
        task: TorrentDownloadTask
    ) -> (matched: Bool, conflict: String?) {
        let inV1 = (incomingV1?.isEmpty == false) ? incomingV1?.lowercased() : nil
        let inV2 = (incomingV2?.isEmpty == false) ? incomingV2?.lowercased() : nil
        let tV1 = (task.infoHash?.isEmpty == false) ? task.infoHash?.lowercased() : nil
        let tV2 = (task.infoHashV2?.isEmpty == false) ? task.infoHashV2?.lowercased() : nil

        let sharesV1 = (inV1 != nil && tV1 != nil && inV1 == tV1)
        let sharesV2 = (inV2 != nil && tV2 != nil && inV2 == tV2)
        let sameSHA = (incomingSHA256 != nil && !incomingSHA256!.isEmpty && task.metadataSHA256 == incomingSHA256)

        guard sharesV1 || sharesV2 || sameSHA else {
            return (false, nil)
        }

        if let inV1, let tV1, inV1 != tV1 {
            return (true, "공유된 해시와 일치하지 않는 v1 infohash가 포함된 충돌 요청입니다.")
        }
        if let inV2, let tV2, inV2 != tV2 {
            return (true, "공유된 해시와 일치하지 않는 v2 infohash(btmh)가 포함된 충돌 요청입니다.")
        }

        if task.isPendingMetadataResolution {
            if inV1 != tV1 || inV2 != tV2 {
                return (true, "진행 중인 마그넷의 메타데이터 검증이 완료되기 전에는 다른 해시 조합과 병합할 수 없습니다.")
            }
        } else {
            if (inV1 != nil && tV1 == nil) || (inV2 != nil && tV2 == nil) {
                return (true, "기존 토렌트 메타데이터와 일치하지 않는 v1/v2 해시 조합입니다.")
            }
            if incomingIsCompleteTorrent && (inV1 != tV1 || inV2 != tV2) {
                return (true, "기존 작업과 일치하지 않는 하이브리드 해시 조합입니다.")
            }
        }
        return (true, nil)
    }

    private func checkTaskConflictOrMatch(
        incomingV1: String?,
        incomingV2: String?,
        incomingSHA256: String?,
        incomingIsCompleteTorrent: Bool,
        destPath: String
    ) -> IdentityCheckOutcome {
        for task in tasks where !task.state.isTerminal && task.destinationDirectoryURL.standardizedFileURL.path == destPath {
            let res = evaluateIdentityAgainstTask(
                incomingV1: incomingV1,
                incomingV2: incomingV2,
                incomingSHA256: incomingSHA256,
                incomingIsCompleteTorrent: incomingIsCompleteTorrent,
                task: task
            )
            if let conflict = res.conflict {
                return .conflict(conflict)
            }
            if res.matched {
                return .alreadyActive(task.id)
            }
        }
        for task in tasks where task.state == .failed && (task.metadataFileURL != nil || task.magnetFileURL != nil) && task.destinationDirectoryURL.standardizedFileURL.path == destPath {
            let res = evaluateIdentityAgainstTask(
                incomingV1: incomingV1,
                incomingV2: incomingV2,
                incomingSHA256: incomingSHA256,
                incomingIsCompleteTorrent: incomingIsCompleteTorrent,
                task: task
            )
            if let conflict = res.conflict {
                return .conflict(conflict)
            }
            if res.matched {
                return .failedRetryable(task)
            }
        }
        return .none
    }

    public func cancelTask(id: UUID) {
        guard let task = tasks.first(where: { $0.id == id }), task.userHold == nil else { return }
        if task.state == .running || task.state == .queued || task.state == .failed {
            resumeStore.updateEntry(id: id) { $0.state = .cancelled }
        }
        task.cancel()
        pumpQueue()
    }

    @discardableResult
    public func retryTask(id: UUID) -> Bool {
        guard !isShuttingDown,
              let task = tasks.first(where: { $0.id == id }),
              task.state == .failed else { return false }
        var isPendingMagnet = task.metadataFileURL == nil && task.magnetFileURL != nil
        if let entry = resumeStore.loadEntries().first(where: { $0.id == id }) {
            if completeIfCommitted(task, entry: entry) { return true }
            isPendingMagnet = entry.isPendingMagnetMetadata
            if let err = validationError(for: entry) {
                task.errorMessage = err.localizedDescription
                task.statusMessage = "오류 발생"
                resumeStore.updateEntry(id: id) { $0.lastError = err.localizedDescription }
                return false
            }
            resumeStore.updateEntry(id: id) {
                $0.state = .queued
                $0.userHold = nil
                $0.lastError = nil
            }
        }
        let retryStatus = isPendingMagnet ? "파일 정보 받는 중 대기..." : (task.downloadedBytes > 0 ? "이어받기 대기 중..." : "다시 시도 대기 중...")
        task.resetForRetry(statusMessage: retryStatus)
        pumpQueue()
        return task.state != .failed
    }

    public func pauseTask(id: UUID) {
        holdTask(id: id, hold: .pause)
    }

    public func stopTask(id: UUID) {
        holdTask(id: id, hold: .stop)
    }

    private func holdTask(id: UUID, hold: TorrentUserHold) {
        guard !isShuttingDown, let task = tasks.first(where: { $0.id == id }) else { return }
        // Idle tasks persist through the terminal callback; a running one records the intent now.
        if task.requestHold(hold), task.state == .running {
            if !resumeStore.updateEntry(id: id, mutate: { $0.userHold = hold.rawValue }) {
                task.errorMessage = "요청한 상태를 저장하지 못했습니다."
            }
        }
    }

    @discardableResult
    public func resumeTask(id: UUID) -> Bool {
        guard !isShuttingDown,
              let task = tasks.first(where: { $0.id == id }),
              task.state == .paused else { return false }
        guard let entry = resumeStore.loadEntries().first(where: { $0.id == id }) else {
            task.errorMessage = "이어받기 작업 기록을 찾을 수 없습니다."
            return false
        }
        if completeIfCommitted(task, entry: entry) { return true }
        if let err = validationError(for: entry) {
            task.errorMessage = err.localizedDescription
            resumeStore.updateEntry(id: id) { $0.lastError = err.localizedDescription }
            return false
        }
        guard resumeStore.updateEntry(id: id, mutate: {
            $0.state = .queued
            $0.userHold = nil
            $0.lastError = nil
        }) else {
            task.errorMessage = "이어받기 상태를 저장하지 못했습니다."
            return false
        }
        let status = entry.isPendingMagnetMetadata ? "파일 정보 받는 중 대기..." : "이어받기 대기 중..."
        task.resetForRetry(statusMessage: status)
        pumpQueue()
        return true
    }

    /// Destructive: the caller must have confirmed. Idle tasks only.
    @discardableResult
    public func restartTask(id: UUID) -> Bool {
        guard !isShuttingDown,
              let task = tasks.first(where: { $0.id == id }),
              task.state == .queued || task.state == .paused || task.state == .failed,
              let entry = resumeStore.loadEntries().first(where: { $0.id == id }) else { return false }
        if completeIfCommitted(task, entry: entry) { return false }
        // Check that a restart is possible before anything is deleted.
        if let err = validationError(for: entry) {
            task.errorMessage = err.localizedDescription
            return false
        }
        guard discardData(of: task, entry: entry) else { return false }
        guard resumeStore.updateEntry(id: id, mutate: {
            $0.state = .queued
            $0.userHold = nil
            $0.lastError = nil
            $0.publishedTargetPath = nil
            $0.downloadedBytes = 0
            $0.totalBytes = 0
            $0.progress = 0.0
        }) else {
            task.errorMessage = "다시 받기 상태를 저장하지 못했습니다."
            return false
        }
        task.resetForRestart(statusMessage: entry.isPendingMagnetMetadata ? "파일 정보 받는 중 대기..." : "대기 중...")
        pumpQueue()
        return true
    }

    /// Destructive for incomplete tasks: the caller must have confirmed. A running task must be stopped first.
    @discardableResult
    public func removeTask(id: UUID) -> Bool {
        guard !isShuttingDown,
              let task = tasks.first(where: { $0.id == id }),
              task.state != .running else { return false }
        if task.state != .completed,
           let entry = resumeStore.loadEntries().first(where: { $0.id == id }) {
            guard discardData(of: task, entry: entry) else { return false }
            resumeStore.cleanupTaskArtifacts(for: id, stagingURL: nil, destinationURL: nil, removeStaging: false)
        }
        taskCancellables.removeValue(forKey: id)
        tasks.removeAll { $0.id == id }
        pumpQueue()
        return true
    }

    private func discardData(of task: TorrentDownloadTask, entry: TorrentResumeEntry) -> Bool {
        switch resumeStore.discardIncompleteData(for: entry) {
        case .discarded:
            return true
        case .committed(let finalURL):
            finishCommitted(task, finalURL: finalURL)
            return false
        case .refused(let message):
            task.errorMessage = message
            return false
        }
    }

    private func completeIfCommitted(_ task: TorrentDownloadTask, entry: TorrentResumeEntry) -> Bool {
        guard case .committed(let finalURL) = resumeStore.reconcilePublishJournal(for: entry) else { return false }
        finishCommitted(task, finalURL: finalURL)
        return true
    }

    private func finishCommitted(_ task: TorrentDownloadTask, finalURL: URL) {
        task.promoteReconciledCompletion(finalURL: finalURL)
        cleanupCompletedArtifacts(
            for: task.id,
            stagingURL: task.stagingDirectoryURL,
            destinationURL: task.destinationDirectoryURL
        )
        pumpQueue()
    }

    /// Keeps the resume record and publish journal, for the next launch to retry, while the
    /// finished record that should carry the coverage has not been saved.
    private func cleanupCompletedArtifacts(for id: UUID, stagingURL: URL?, destinationURL: URL?) {
        guard !unpreservedCompletions.contains(id) else { return }
        resumeStore.cleanupTaskArtifacts(for: id, stagingURL: stagingURL, destinationURL: destinationURL, removeStaging: true)
    }

    private func validationError(for entry: TorrentResumeEntry) -> TorrentResumeError? {
        if entry.isPendingMagnetMetadata {
            if case .failure(let err) = resumeStore.validateRestoredMagnetPendingEntry(entry) { return err }
        } else {
            if case .failure(let err) = resumeStore.validateRestoredEntry(entry) { return err }
        }
        return nil
    }

    public func shutdownAll() {
        isShuttingDown = true
        persistAllActiveSnapshots(markPaused: true)
        let sharedDeadline = Date().addingTimeInterval(3.5)
        for task in tasks where task.state == .running || task.state == .queued {
            task.pauseForAppShutdown(deadline: sharedDeadline)
        }
        persistAllActiveSnapshots(markPaused: true)
    }

    private func persistAllActiveSnapshots(markPaused: Bool) {
        for task in tasks where !task.state.isTerminal {
            resumeStore.updateEntry(id: task.id) { entry in
                if markPaused && entry.state != .cancelled {
                    entry.state = .paused
                    entry.userHold = task.userHold?.rawValue
                }
                entry.downloadedBytes = task.downloadedBytes
                entry.totalBytes = task.totalBytes
                entry.progress = task.progress
            }
        }
    }

    private func restorePersistedTasksIfNeeded() {
        guard !isShuttingDown else { return }
        resumeStore.settleInterruptedUploadAttempts(excluding: Set(tasks.map(\.id)))
        let entries = resumeStore.loadEntries().sorted { $0.createdAt < $1.createdAt }
        guard !entries.isEmpty else { return }

        for entry in entries {
            if tasks.contains(where: { $0.id == entry.id }) {
                continue
            }
            let destURL = URL(fileURLWithPath: entry.destinationPath, isDirectory: true)
            let stageURL = resumeStore.stagingURL(for: entry)

            if let appModel = self.appModel, appModel.jobs.contains(where: { $0.id == entry.id.uuidString }) {
                cleanupCompletedArtifacts(for: entry.id, stagingURL: stageURL, destinationURL: destURL)
                continue
            }

            if case .committed(let finalURL) = resumeStore.reconcilePublishJournal(for: entry) {
                recordCompletedJob(
                    jobID: entry.id.uuidString,
                    title: entry.title,
                    destinationPath: entry.destinationPath,
                    downloadedBytes: entry.totalBytes > 0 ? entry.totalBytes : entry.downloadedBytes,
                    totalBytes: entry.totalBytes > 0 ? entry.totalBytes : entry.downloadedBytes,
                    finalURL: finalURL
                )
                cleanupCompletedArtifacts(for: entry.id, stagingURL: stageURL, destinationURL: destURL)
                continue
            }

            // User holds stay held. A leftover cancelled entry is kept as stopped instead of being deleted.
            let storedHold = entry.userHold.map { TorrentUserHold(rawValue: $0) ?? .stop }
            if let hold = storedHold ?? (entry.state == .cancelled ? TorrentUserHold.stop : nil) {
                restoreHeldTask(entry, hold: hold)
                continue
            }

            if entry.isPendingMagnetMetadata {
                switch resumeStore.validateRestoredMagnetPendingEntry(entry) {
                case .success(let valid):
                    let task = makeTask(
                        id: entry.id,
                        torrentFileURL: URL(fileURLWithPath: "/dev/null"),
                        destinationDirectoryURL: valid.destinationURL,
                        localTestMode: false,
                        title: entry.title,
                        metadataFileURL: nil,
                        publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
                        metadataSHA256: nil,
                        isResumedTask: true,
                        initialDownloadedBytes: 0,
                        initialTotalBytes: 0,
                        initialProgress: 0.0,
                        initialState: .queued,
                        initialStatusMessage: "파일 정보 받는 중 대기...",
                        initialErrorMessage: nil,
                        sourceKind: .magnet,
                        infoHash: valid.infoHash,
                        infoHashV2: valid.infoHashV2,
                        magnetFileURL: valid.magnetURL,
                        resolvingMetadataDirectory: resumeStore.metadataDirectory,
                        hideIP: entry.hidesIP
                    )
                    tasks.append(task)
                case .failure(let err):
                    let task = makeTask(
                        id: entry.id,
                        torrentFileURL: URL(fileURLWithPath: "/dev/null"),
                        destinationDirectoryURL: destURL,
                        localTestMode: false,
                        title: entry.title,
                        metadataFileURL: nil,
                        publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
                        metadataSHA256: nil,
                        isResumedTask: true,
                        initialDownloadedBytes: 0,
                        initialTotalBytes: 0,
                        initialProgress: 0.0,
                        initialState: .failed,
                        initialStatusMessage: "오류 발생",
                        initialErrorMessage: err.localizedDescription,
                        sourceKind: .magnet,
                        infoHash: entry.infoHash,
                        infoHashV2: entry.infoHashV2,
                        magnetFileURL: resumeStore.magnetURL(for: entry.id),
                        resolvingMetadataDirectory: resumeStore.metadataDirectory,
                        hideIP: entry.hidesIP
                    )
                    tasks.append(task)
                }
                continue
            }

            let sourceURL = entry.originalSourcePath.isEmpty ? URL(fileURLWithPath: "/dev/null") : URL(fileURLWithPath: entry.originalSourcePath)
            let restoredKind: TorrentSourceKind = entry.sourceKind == "magnet" ? .magnet : .file
            switch resumeStore.validateRestoredEntry(entry) {
            case .success(let valid):
                let derivedIdentities = (entry.infoHash == nil && entry.infoHashV2 == nil)
                    ? (try? Data(contentsOf: valid.metadataURL)).flatMap { TorrentMagnet.torrentIdentities(fromTorrentData: $0) }
                    : nil
                let derivedInfoHash = entry.infoHash ?? derivedIdentities?.v1
                let derivedInfoHashV2 = entry.infoHashV2 ?? derivedIdentities?.v2
                let task = makeTask(
                    id: entry.id,
                    torrentFileURL: sourceURL,
                    destinationDirectoryURL: valid.destinationURL,
                    localTestMode: false,
                    title: entry.title,
                    metadataFileURL: valid.metadataURL,
                    publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
                    metadataSHA256: entry.metadataSHA256,
                    isResumedTask: true,
                    initialDownloadedBytes: entry.downloadedBytes,
                    initialTotalBytes: entry.totalBytes,
                    initialProgress: entry.progress,
                    initialState: .queued,
                    initialStatusMessage: entry.downloadedBytes > 0 ? "이어받기 대기 중..." : "대기 중...",
                    initialErrorMessage: nil,
                    sourceKind: restoredKind,
                    infoHash: derivedInfoHash,
                    infoHashV2: derivedInfoHashV2,
                    magnetFileURL: nil,
                    resolvingMetadataDirectory: resumeStore.metadataDirectory,
                    hideIP: entry.hidesIP
                )
                tasks.append(task)

            case .failure(let err):
                let task = makeTask(
                    id: entry.id,
                    torrentFileURL: sourceURL,
                    destinationDirectoryURL: destURL,
                    localTestMode: false,
                    title: entry.title,
                    metadataFileURL: resumeStore.metadataURL(for: entry),
                    publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
                    metadataSHA256: entry.metadataSHA256,
                    isResumedTask: true,
                    initialDownloadedBytes: entry.downloadedBytes,
                    initialTotalBytes: entry.totalBytes,
                    initialProgress: entry.progress,
                    initialState: .failed,
                    initialStatusMessage: "오류 발생",
                    initialErrorMessage: err.localizedDescription,
                    sourceKind: restoredKind,
                    infoHash: entry.infoHash,
                    infoHashV2: entry.infoHashV2,
                    magnetFileURL: nil,
                    resolvingMetadataDirectory: resumeStore.metadataDirectory,
                    hideIP: entry.hidesIP
                )
                tasks.append(task)
            }
        }
        pumpQueue()
    }

    // Files are not validated here, so a disconnected volume cannot drop the hold; resume validates.
    private func restoreHeldTask(_ entry: TorrentResumeEntry, hold: TorrentUserHold) {
        let isPending = entry.isPendingMagnetMetadata
        let metadataURL = isPending ? nil : resumeStore.metadataURL(for: entry)
        let task = makeTask(
            id: entry.id,
            torrentFileURL: URL(fileURLWithPath: entry.originalSourcePath.isEmpty ? "/dev/null" : entry.originalSourcePath),
            destinationDirectoryURL: URL(fileURLWithPath: entry.destinationPath, isDirectory: true),
            localTestMode: false,
            title: entry.title,
            metadataFileURL: metadataURL,
            publishJournalURL: resumeStore.publishJournalURL(for: entry.id),
            metadataSHA256: isPending ? nil : entry.metadataSHA256,
            isResumedTask: true,
            initialDownloadedBytes: entry.downloadedBytes,
            initialTotalBytes: entry.totalBytes,
            initialProgress: entry.progress,
            initialState: .paused,
            initialStatusMessage: "",
            initialErrorMessage: entry.lastError,
            sourceKind: entry.sourceKind == "magnet" ? .magnet : .file,
            infoHash: entry.infoHash,
            infoHashV2: entry.infoHashV2,
            magnetFileURL: isPending ? resumeStore.magnetURL(for: entry.id) : nil,
            resolvingMetadataDirectory: resumeStore.metadataDirectory,
            hideIP: entry.hidesIP
        )
        task.restoreHold(hold)
        tasks.append(task)
        resumeStore.updateEntry(id: entry.id) {
            $0.state = .paused
            $0.userHold = hold.rawValue
        }
    }

    private func appendTransientFailedTask(url: URL, destURL: URL, localTestMode: Bool, message: String) {
        let task = makeTask(
            id: UUID(),
            torrentFileURL: url,
            destinationDirectoryURL: destURL,
            localTestMode: localTestMode,
            title: url.deletingPathExtension().lastPathComponent,
            metadataFileURL: nil,
            publishJournalURL: nil,
            metadataSHA256: nil,
            isResumedTask: false,
            initialDownloadedBytes: 0,
            initialTotalBytes: 0,
            initialProgress: 0.0,
            initialState: .failed,
            initialStatusMessage: "오류 발생",
            initialErrorMessage: message,
            hideIP: true
        )
        tasks.append(task)
    }

    private func makeTask(
        id: UUID,
        torrentFileURL: URL,
        destinationDirectoryURL: URL,
        localTestMode: Bool,
        title: String,
        metadataFileURL: URL?,
        publishJournalURL: URL?,
        metadataSHA256: String?,
        isResumedTask: Bool,
        initialDownloadedBytes: Int64,
        initialTotalBytes: Int64,
        initialProgress: Double,
        initialState: TorrentTaskState,
        initialStatusMessage: String,
        initialErrorMessage: String?,
        sourceKind: TorrentSourceKind = .file,
        infoHash: String? = nil,
        infoHashV2: String? = nil,
        magnetFileURL: URL? = nil,
        resolvingMetadataDirectory: URL? = nil,
        hideIP: Bool
    ) -> TorrentDownloadTask {
        let task = TorrentDownloadTask(
            id: id,
            torrentFileURL: torrentFileURL,
            destinationDirectoryURL: destinationDirectoryURL,
            localTestMode: localTestMode,
            title: title,
            metadataFileURL: metadataFileURL,
            publishJournalURL: publishJournalURL,
            metadataSHA256: metadataSHA256,
            isResumedTask: isResumedTask,
            initialDownloadedBytes: initialDownloadedBytes,
            initialTotalBytes: initialTotalBytes,
            initialProgress: initialProgress,
            initialState: initialState,
            initialStatusMessage: initialStatusMessage,
            initialErrorMessage: initialErrorMessage,
            sourceKind: sourceKind,
            infoHash: infoHash,
            infoHashV2: infoHashV2,
            magnetFileURL: magnetFileURL,
            resolvingMetadataDirectory: resolvingMetadataDirectory,
            hideIP: hideIP
        )
        task.uploadCoverage = resumeStore.uploadCoverage(for: id)
        task.onUploadAttemptWillStart = { [weak self] startingTask in
            guard let self else { return false }
            let measured = self.resumeStore.beginUploadAttempt(id: startingTask.id)
            startingTask.uploadCoverage = self.resumeStore.uploadCoverage(for: startingTask.id)
            return measured
        }
        task.onUploadAttemptEvent = { [weak self] runningTask, event in
            guard let self else { return }
            switch event {
            case .tally(let tally): self.resumeStore.finishUploadAttempt(id: runningTask.id, tally: tally)
            case .ended: self.resumeStore.finishUploadAttempt(id: runningTask.id, tally: nil)
            case .aborted: self.resumeStore.abortUploadAttempt(id: runningTask.id)
            }
            runningTask.uploadCoverage = self.resumeStore.uploadCoverage(for: runningTask.id)
        }
        task.onTerminalStateChanged = { [weak self] finishedTask in
            self?.handleTaskTerminalState(finishedTask)
        }
        task.onCompletedSuccess = { [weak self] completedTask, finalURL in
            self?.recordCompletedJob(task: completedTask, finalURL: finalURL)
        }
        task.onProgressPersistNeeded = { [weak self] progressTask in
            self?.resumeStore.updateEntry(id: progressTask.id) { entry in
                guard entry.state != .cancelled else { return }
                entry.downloadedBytes = progressTask.downloadedBytes
                entry.totalBytes = progressTask.totalBytes
                entry.progress = progressTask.progress
            }
        }
        task.onPromoteResolvedMetadata = { [weak self] resolvedTask, resolvingURL, resolvedTitle, resolvedTotalBytes in
            guard let self, !self.isShuttingDown else {
                return .failure(TorrentResumeError("앱이 종료 중이어서 마그넷 메타데이터 전환을 중단했습니다."))
            }
            guard resolvedTask.infoHash != nil || resolvedTask.infoHashV2 != nil else {
                return .failure(TorrentResumeError("마그넷 정보 해시가 없어 메타데이터를 검증할 수 없습니다."))
            }
            return self.resumeStore.promoteResolvedMagnetMetadata(
                id: resolvedTask.id,
                resolvingURL: resolvingURL,
                expectedInfoHash: resolvedTask.infoHash,
                expectedInfoHashV2: resolvedTask.infoHashV2,
                resolvedTitle: resolvedTitle,
                resolvedTotalBytes: resolvedTotalBytes
            )
        }
        task.onMetadataResolvedQueued = { [weak self] _ in
            self?.pumpQueue()
        }
        taskCancellables[task.id] = task.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        return task
    }

    private func handleTaskTerminalState(_ task: TorrentDownloadTask) {
        switch task.state {
        case .completed:
            cleanupCompletedArtifacts(
                for: task.id,
                stagingURL: task.stagingDirectoryURL,
                destinationURL: task.destinationDirectoryURL
            )
        case .cancelled:
            resumeStore.cleanupTaskArtifacts(
                for: task.id,
                stagingURL: task.stagingDirectoryURL,
                destinationURL: task.destinationDirectoryURL,
                removeStaging: true
            )
        case .failed:
            if let entry = resumeStore.loadEntries().first(where: { $0.id == task.id }),
               case .committed(let finalURL) = resumeStore.reconcilePublishJournal(for: entry) {
                task.promoteReconciledCompletion(finalURL: finalURL)
                cleanupCompletedArtifacts(
                    for: task.id,
                    stagingURL: task.stagingDirectoryURL,
                    destinationURL: task.destinationDirectoryURL
                )
            } else {
                resumeStore.updateEntry(id: task.id) { entry in
                    guard entry.state != .cancelled else { return }
                    entry.state = .failed
                    entry.lastError = task.errorMessage
                    entry.downloadedBytes = task.downloadedBytes
                    entry.totalBytes = task.totalBytes
                    entry.progress = task.progress
                }
            }
        case .paused:
            if let entry = resumeStore.loadEntries().first(where: { $0.id == task.id }),
               completeIfCommitted(task, entry: entry) {
                return
            }
            let saved = resumeStore.updateEntry(id: task.id) { entry in
                entry.state = .paused
                entry.userHold = task.userHold?.rawValue
                entry.lastError = task.errorMessage
                entry.downloadedBytes = task.downloadedBytes
                entry.totalBytes = task.totalBytes
                entry.progress = task.progress
            }
            if !saved {
                task.errorMessage = "정지 상태를 저장하지 못했습니다. 앱을 다시 열면 자동으로 이어받을 수 있습니다."
            }
        case .queued, .running:
            break
        }
        pumpQueue()
    }

    private func pumpQueue() {
        guard !isShuttingDown else { return }
        let runningPayloadCount = tasks.filter { $0.state == .running && !$0.isPendingMetadataResolution }.count
        var availablePayloadSlots = max(0, maxConcurrentDownloads - runningPayloadCount)
        if availablePayloadSlots > 0 {
            for task in tasks where task.state == .queued && !task.isPendingMetadataResolution {
                guard availablePayloadSlots > 0, !isShuttingDown else { break }
                task.start()
                if task.state == .running {
                    resumeStore.updateEntry(id: task.id) { entry in
                        guard entry.state != .cancelled else { return }
                        entry.state = .downloading
                        entry.lastError = nil
                    }
                    availablePayloadSlots -= 1
                }
            }
        }

        let runningResolveCount = tasks.filter { $0.state == .running && $0.isPendingMetadataResolution }.count
        var availableResolveSlots = max(0, maxConcurrentMetadataResolutions - runningResolveCount)
        if availableResolveSlots > 0 {
            for task in tasks where task.state == .queued && task.isPendingMetadataResolution {
                guard availableResolveSlots > 0, !isShuttingDown else { break }
                task.start()
                if task.state == .running {
                    resumeStore.updateEntry(id: task.id) { entry in
                        guard entry.state != .cancelled else { return }
                        entry.state = .downloading
                        entry.lastError = nil
                    }
                    availableResolveSlots -= 1
                }
            }
        }
    }

    private func recordCompletedJob(task: TorrentDownloadTask, finalURL: URL) {
        recordCompletedJob(
            jobID: task.id.uuidString,
            title: task.title,
            destinationPath: task.destinationDirectoryURL.path,
            downloadedBytes: task.downloadedBytes,
            totalBytes: task.totalBytes,
            finalURL: finalURL
        )
    }

    private func recordCompletedJob(
        jobID: String,
        title: String,
        destinationPath: String,
        downloadedBytes: Int64,
        totalBytes: Int64,
        finalURL: URL
    ) {
        let taskID = UUID(uuidString: jobID)
        let coverage = taskID.flatMap { resumeStore.uploadCoverage(for: $0) }
        guard let appModel = self.appModel else {
            if let taskID, coverage != nil { unpreservedCompletions.insert(taskID) }
            return
        }
        // Idempotent: never insert duplicate JobRecord for the same task UUID
        guard !appModel.jobs.contains(where: { $0.id == jobID }) else { return }

        let savedBasename = finalURL.lastPathComponent.isEmpty ? title : finalURL.lastPathComponent
        var record = JobRecord(
            id: jobID,
            generation: 1,
            sourceURL: "torrent://local/\(jobID)",
            destinationFolder: destinationPath,
            title: savedBasename
        )
        record.state = .completed
        record.stateMessage = "다운로드 완료"
        record.publishedMediaPath = finalURL.path
        record.downloadedBytes = downloadedBytes
        record.totalBytes = totalBytes > 0 ? totalBytes : downloadedBytes
        record.progressPercent = 100.0
        record.updatedAt = Date()
        // A copy, never an addition, so repeating completion cannot count a run twice.
        record.uploadCoverage = coverage

        if !appModel.recordCompletedTorrentJob(record), let taskID, coverage != nil {
            unpreservedCompletions.insert(taskID)
        }
    }
}

// MARK: - Embedded WireGuard Profile Manager

@MainActor
public final class TorrentWireGuardManager: ObservableObject {
    public static let shared = TorrentWireGuardManager()

    private static let enabledDefaultsKey = "HanTool.TorrentWireGuardEnabled"
    private static let maxProfileBytes = 64 * 1024

    @Published public private(set) var isEnabled: Bool
    @Published public private(set) var hasProfile: Bool = false
    @Published public private(set) var isValidating: Bool = false
    @Published public private(set) var statusText: String = "사용 안 함"
    @Published public private(set) var errorMessage: String? = nil

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        refreshProfileStatus()
    }

    private var wireGuardDirectoryURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("HanTool", isDirectory: true)
            .appendingPathComponent("WireGuard", isDirectory: true)
    }

    private var profileFileURL: URL? {
        wireGuardDirectoryURL?.appendingPathComponent("profile.conf", isDirectory: false)
    }

    public func refreshProfileStatus(preserveError: Bool = false) {
        let validOnDisk = checkStoredProfileOnDisk()
        hasProfile = validOnDisk
        if isValidating {
            statusText = "설정 확인 중"
            return
        }
        if isEnabled {
            if validOnDisk {
                statusText = "프로필 선택됨"
                if !preserveError {
                    errorMessage = nil
                }
            } else {
                statusText = "프로필 필요"
                if !preserveError || errorMessage == nil {
                    errorMessage = "WireGuard 보호가 켜져 있지만 유효한 설정 파일(.conf)이 없습니다."
                }
            }
        } else {
            statusText = validOnDisk ? "프로필 저장됨 (꺼짐)" : "사용 안 함"
            if !preserveError {
                errorMessage = nil
            }
        }
    }

    public func setEnabled(_ enabled: Bool, hasActiveTransfers: Bool) {
        guard !isValidating else {
            errorMessage = "WireGuard 프로필을 확인하는 중에는 설정을 변경할 수 없습니다."
            return
        }
        guard !hasActiveTransfers else {
            errorMessage = "진행 중이거나 대기 중인 작업이 있어 WireGuard 설정을 변경할 수 없습니다."
            return
        }
        UserDefaults.standard.set(enabled, forKey: Self.enabledDefaultsKey)
        isEnabled = enabled
        refreshProfileStatus()
    }

    public func removeProfile(hasActiveTransfers: Bool) {
        guard !isValidating else {
            errorMessage = "WireGuard 프로필을 확인하는 중에는 프로필을 삭제할 수 없습니다."
            return
        }
        guard !hasActiveTransfers else {
            errorMessage = "진행 중이거나 대기 중인 작업이 있어 프로필을 삭제할 수 없습니다."
            return
        }
        if let path = profileFileURL?.path {
            var st = stat()
            if lstat(path, &st) == 0 {
                guard (st.st_mode & S_IFMT) == S_IFREG,
                      st.st_uid == getuid(),
                      st.st_nlink == 1 else {
                    errorMessage = "보관된 프로필 파일이 안전하지 않아 삭제할 수 없습니다."
                    refreshProfileStatus(preserveError: true)
                    return
                }
                if unlink(path) != 0 {
                    errorMessage = "프로필 파일을 삭제하지 못했습니다."
                    refreshProfileStatus(preserveError: true)
                    return
                }
            } else if errno != ENOENT {
                errorMessage = "프로필 파일을 삭제하지 못했습니다."
                refreshProfileStatus(preserveError: true)
                return
            }
        }
        refreshProfileStatus()
    }

    public func importProfile(from sourceURL: URL, hasActiveTransfers: Bool) {
        guard !isValidating else {
            errorMessage = "WireGuard 프로필을 확인하는 중입니다. 잠시 후 다시 시도해 주세요."
            return
        }
        guard !hasActiveTransfers else {
            errorMessage = "진행 중이거나 대기 중인 작업이 있어 프로필을 변경할 수 없습니다."
            return
        }
        guard sourceURL.isFileURL, sourceURL.pathExtension.lowercased() == "conf" else {
            errorMessage = ".conf 형식의 WireGuard 설정 파일만 가져올 수 있습니다."
            return
        }

        let srcFD = open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard srcFD >= 0 else {
            errorMessage = "설정 파일을 열 수 없습니다."
            return
        }
        defer { _ = close(srcFD) }

        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0,
              (srcStat.st_mode & S_IFMT) == S_IFREG else {
            errorMessage = "일반 파일 형식의 WireGuard 설정 파일만 가져올 수 있습니다."
            return
        }

        guard srcStat.st_size > 0, srcStat.st_size <= Int64(Self.maxProfileBytes) else {
            errorMessage = "설정 파일이 비어 있거나 64KiB 제한을 초과합니다."
            return
        }

        var boundedData = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while boundedData.count <= Self.maxProfileBytes {
            let n = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return -1 }
                return read(srcFD, base, rawBuf.count)
            }
            if n > 0 {
                boundedData.append(buffer, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                errorMessage = "설정 파일을 읽을 수 없습니다."
                return
            }
        }

        guard !boundedData.isEmpty,
              boundedData.count <= Self.maxProfileBytes,
              Int64(boundedData.count) == srcStat.st_size else {
            errorMessage = "설정 파일이 비어 있거나 64KiB 제한을 초과합니다."
            return
        }

        guard let dirURL = ensurePrivateWireGuardDirectory(),
              let finalURL = profileFileURL else {
            errorMessage = "안전한 WireGuard 보관 폴더(0700)를 준비하지 못했습니다."
            return
        }

        guard let helperURL = TorrentDownloadTask.resolveHelperURL() else {
            errorMessage = "토렌트 도우미(HTTTorrentHelper)를 찾을 수 없어 프로필을 검증할 수 없습니다."
            return
        }

        let tempURL = dirURL.appendingPathComponent(".import-\(UUID().uuidString).conf", isDirectory: false)
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            errorMessage = "임시 프로필 파일을 안전하게 생성하지 못했습니다."
            return
        }

        let writeOK: Bool = boundedData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var offset = 0
            while offset < rawBuf.count {
                let written = write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
        _ = fsync(fd)
        _ = close(fd)

        guard writeOK else {
            _ = unlink(tempURL.path)
            errorMessage = "프로필 파일 저장에 실패했습니다."
            return
        }

        isValidating = true
        statusText = "설정 확인 중"
        errorMessage = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let proc = Process()
            proc.executableURL = helperURL
            proc.arguments = ["-validate-wireguard-profile", tempURL.path]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice

            var exitCode: Int32 = -1
            do {
                try proc.run()
                let deadline = Date().addingTimeInterval(5.0)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if proc.isRunning {
                    proc.terminate()
                } else {
                    exitCode = proc.terminationStatus
                }
            } catch {
                exitCode = -1
            }

            DispatchQueue.main.async {
                self.isValidating = false
                if exitCode == 0 {
                    if rename(tempURL.path, finalURL.path) == 0 {
                        self.refreshProfileStatus()
                    } else {
                        _ = unlink(tempURL.path)
                        self.errorMessage = "검증된 프로필을 저장 위치로 이동하지 못했습니다."
                        self.refreshProfileStatus(preserveError: true)
                    }
                } else {
                    _ = unlink(tempURL.path)
                    self.errorMessage = "유효하지 않은 WireGuard 설정 파일(.conf)입니다."
                    self.refreshProfileStatus(preserveError: true)
                }
            }
        }
    }

    public func validatedProfilePathForLaunch() -> Result<String, TorrentResumeError> {
        if isValidating {
            let msg = "WireGuard 프로필을 확인하는 중에는 다운로드를 시작할 수 없습니다. 확인이 끝난 뒤 다시 시도해 주세요."
            errorMessage = msg
            return .failure(TorrentResumeError(msg))
        }
        guard checkStoredProfileOnDisk(), let path = profileFileURL?.path else {
            hasProfile = false
            statusText = "프로필 필요"
            let msg = "WireGuard 보호가 켜져 있지만 유효한 설정 파일(.conf)이 없습니다. 설정을 확인해 주세요."
            errorMessage = msg
            return .failure(TorrentResumeError(msg))
        }
        return .success(path)
    }

    private func ensurePrivateWireGuardDirectory() -> URL? {
        guard let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let dirURL = wireGuardDirectoryURL else {
            return nil
        }
        let appSubdirURL = appSupportURL.appendingPathComponent("HanTool", isDirectory: true)
        if mkdir(appSubdirURL.path, 0o700) != 0 && errno != EEXIST {
            return nil
        }
        var appSubdirStat = stat()
        guard lstat(appSubdirURL.path, &appSubdirStat) == 0,
              (appSubdirStat.st_mode & S_IFMT) == S_IFDIR,
              appSubdirStat.st_uid == getuid() else {
            return nil
        }
        if mkdir(dirURL.path, 0o700) != 0 && errno != EEXIST {
            return nil
        }
        let dirFD = open(dirURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { return nil }
        defer { _ = close(dirFD) }

        var st = stat()
        guard fstat(dirFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              fchmod(dirFD, 0o700) == 0 else {
            return nil
        }
        return dirURL
    }

    private func checkStoredProfileOnDisk() -> Bool {
        guard let path = profileFileURL?.path else { return false }
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              st.st_nlink == 1,
              st.st_size > 0,
              st.st_size <= Self.maxProfileBytes,
              (st.st_mode & 0o077) == 0 else {
            return false
        }
        return true
    }
}

// MARK: - Embedded Torrent Page

public struct TorrentPeerDownloadFlowView: View {
    @Environment(\.bkPalette) private var palette
    @ObservedObject var appModel: AppModel
    @ObservedObject private var session = TorrentPeerDownloadSession.shared
    @ObservedObject private var watchManager = TorrentWatchFolderManager.shared
    @ObservedObject private var wireGuard = TorrentWireGuardManager.shared
    @State private var isEngineInfoPresented = false
    @State private var magnetFeedback: (message: String, isError: Bool)? = nil
    @AppStorage(TorrentIPPrivacy.defaultsKey) private var hideIPPreference = true

    var isEmbedded: Bool = true

    public init(appModel: AppModel, isEmbedded: Bool = true) {
        self.appModel = appModel
        self.isEmbedded = isEmbedded
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    addTorrentButton
                    pasteMagnetButton
                    privacySwitch
                    if !hidesNewJobs {
                        privacyExposureWarning
                    }
                    engineInfoButton
                    Spacer(minLength: 0)
                    autoImportSwitch
                }

                if let feedback = magnetFeedback {
                    HStack(spacing: 6) {
                        Image(systemName: feedback.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                            .font(.system(size: 11))
                            .foregroundColor(feedback.isError ? palette.dangerColor : palette.accentColor)
                        Text(feedback.message)
                            .font(.system(size: 11))
                            .foregroundColor(feedback.isError ? palette.dangerColor : palette.textColor)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        Button {
                            magnetFeedback = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10))
                                .foregroundColor(palette.mutedColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("알림 닫기")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(feedback.isError ? palette.dangerSoftColor : palette.accentSoftColor)
                    )
                }

                // WireGuard controls are offered only for an existing configuration
                if !TorrentDownloadTask.isManagedRelayRequired() && (wireGuard.isEnabled || wireGuard.hasProfile) {
                    wireGuardControlsRow
                }

                Divider()
                    .overlay(palette.borderColor)

                // Active / Queued / Recent Tasks List
                if session.tasks.isEmpty {
                    Text("진행 중인 토렌트가 없습니다.")
                        .font(.system(size: 12))
                        .foregroundColor(palette.mutedColor)
                        .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        TorrentTaskColumnHeaderView()
                        ForEach(session.tasks) { task in
                            TorrentTaskRowView(
                                task: task,
                                onPause: { session.pauseTask(id: task.id) },
                                onStop: { session.stopTask(id: task.id) },
                                onResume: { session.resumeTask(id: task.id) },
                                onRetry: { session.retryTask(id: task.id) },
                                onRestart: { session.restartTask(id: task.id) },
                                onRemove: { session.removeTask(id: task.id) }
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.bgColor)
        .onAppear {
            session.bind(appModel: appModel)
        }
    }

    private var hidesNewJobs: Bool {
        TorrentIPPrivacy.hideIPForNewJob
    }

    private var privacySwitch: some View {
        Toggle("내 IP 숨기기", isOn: Binding(
            get: { hidesNewJobs },
            set: { hideIPPreference = $0 }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .fixedSize()
        .disabled(TorrentIPPrivacy.isProtectionForced)
    }

    private var privacyExposureWarning: some View {
        HStack(spacing: 3) {
            Image(systemName: "exclamationmark.triangle.fill")
            Text("IP 노출")
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(palette.dangerColor)
        .fixedSize()
        .help(localRouteNotice)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("IP 노출 경고: \(localRouteNotice)")
    }

    private var localRouteNotice: String {
        if !hidesNewJobs { return "피어와 트래커에 내 IP가 보일 수 있습니다." }
        if TorrentIPPrivacy.isProtectionForced { return "관리자가 지정한 보호 중계를 사용합니다." }
        return "보호 연결이 끊기면 다운로드를 멈춥니다."
    }

    private var engineInfoText: String {
        if !hidesNewJobs {
            return "새 작업은 직접 연결합니다. 피어와 트래커에 내 IP가 보일 수 있습니다. 이미 추가한 작업은 처음 선택한 방식을 유지합니다."
        }
        if TorrentDownloadTask.isManagedRelayRequired() {
            return "한툴이 임시 키로 중계에 연결합니다. 중계를 확인할 수 없으면 다운로드를 시작하지 않습니다."
        }
        if !wireGuard.isEnabled && TorrentDownloadTask.bundledRelayPresent {
            return "승인된 기기만 한툴 보호 중계로 연결합니다."
        }
        if !wireGuard.isEnabled {
            return "무료 자원봉사 중계 두 곳을 거칩니다. 선택할 때 찾은 출구 중 공개 주소가 국가 자료상 한국 밖인 곳을 IP별로 같은 확률로 고릅니다. 상대가 보는 실제 송신 IP의 국가는 다를 수 있습니다. 첫 중계는 내 IP를, 토렌트 상대는 출구 중계의 IP를 볼 수 있습니다. 중계가 바뀌면 받은 조각을 검사하고 이어받습니다. 다른 피어에게 파일 조각을 업로드하지 않습니다."
        }
        return "• 파일 데이터 조각을 다른 피어에게 업로드(시딩)하지 않습니다.\n• 완료되면 토렌트 엔진을 닫으며 백그라운드 공유가 없습니다."
    }

    private var addTorrentButton: some View {
        Button("가져오기") {
            pickTorrentFiles()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .fixedSize()
        .help("받을 .torrent 파일을 선택합니다.")
        .accessibilityLabel("가져오기")
    }

    private var pasteMagnetButton: some View {
        Button("마그넷 붙여넣기") {
            pasteMagnetFromClipboard()
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .fixedSize()
        .help("클립보드의 마그넷 주소를 붙여넣어 바로 다운로드합니다.")
        .accessibilityLabel("마그넷 붙여넣기")
    }

    private var autoImportSwitch: some View {
        Toggle("자동추가", isOn: Binding(
            get: { watchManager.isEnabled },
            set: { watchManager.setEnabled($0, appModel: appModel) }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .fixedSize()
        .help("브라우저 저장 폴더(\(appModel.destinationFolder))에 있는 .torrent 파일을 자동으로 추가합니다. 하위 폴더는 찾지 않습니다.")
    }

    private var engineInfoButton: some View {
        Button {
            isEngineInfoPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(.system(size: 13))
                .foregroundColor(palette.mutedColor)
        }
        .buttonStyle(.plain)
        .help(kTorrentEngineDisplayName)
        .accessibilityLabel("토렌트 엔진 정보")
        .popover(isPresented: $isEngineInfoPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                Text(kTorrentEngineDisplayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(palette.textColor)
                    .textSelection(.enabled)
                Text("새 작업에만 적용 · 파일 조각 업로드 안 함\n\(localRouteNotice)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(palette.textColor)
                    .fixedSize(horizontal: false, vertical: true)
                Text(engineInfoText)
                    .font(.system(size: 11))
                    .foregroundColor(palette.mutedColor)
                    .fixedSize(horizontal: false, vertical: true)
                Link("IP Geolocation by DB-IP · 2026년 12월", destination: URL(string: "https://db-ip.com")!)
                    .font(.system(size: 10))
                ForEach(session.tasks.filter { $0.state == .running }) { task in
                    TorrentPeerHealthDetail(task: task)
                }
            }
            .padding(12)
            .frame(width: 320, alignment: .leading)
        }
    }

    private func pickTorrentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.init(filenameExtension: "torrent") ?? .data]
        panel.prompt = "열기"

        if panel.runModal() == .OK, !panel.urls.isEmpty {
            magnetFeedback = nil
            session.bind(appModel: appModel)
            session.enqueue(torrentURLs: panel.urls, destinationFolder: appModel.destinationFolder)
        }
    }

    private func pasteMagnetFromClipboard() {
        guard let pasted = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !pasted.isEmpty else {
            magnetFeedback = ("클립보드에 마그넷 주소가 없습니다.", true)
            return
        }
        session.bind(appModel: appModel)
        let outcome = session.enqueueMagnet(rawInput: pasted, destinationFolder: appModel.destinationFolder)
        switch outcome {
        case .enqueued:
            magnetFeedback = nil
        case .retried:
            magnetFeedback = ("실패했던 마그넷 작업을 다시 시작합니다.", false)
        case .alreadyActive(let activeID):
            if session.tasks.first(where: { $0.id == activeID })?.state == .paused {
                magnetFeedback = ("일시 정지하거나 중지한 토렌트입니다. 목록에서 이어받기를 눌러 주세요.", false)
            } else {
                magnetFeedback = ("이미 진행 중이거나 대기 중인 토렌트입니다.", false)
            }
        case .invalid(let msg), .failed(let msg):
            magnetFeedback = (msg, true)
        }
    }

    private var wireGuardControlsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(
                    get: { wireGuard.isEnabled },
                    set: { newValue in
                        wireGuard.setEnabled(newValue, hasActiveTransfers: session.hasActiveDownloads)
                    }
                )) {
                    Text("WireGuard 보호")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(palette.textColor)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(session.hasActiveDownloads || wireGuard.isValidating)
                .help("켜면 HanTool 토렌트 통신만 선택한 WireGuard 터널을 거칩니다. (별도 VPN 제공자 .conf 필요)")

                Text(wireGuard.statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(wireGuard.errorMessage != nil ? palette.dangerColor : palette.mutedColor)

                Button(wireGuard.hasProfile ? "프로필 교체..." : "프로필 가져오기...") {
                    pickWireGuardProfile()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(session.hasActiveDownloads || wireGuard.isValidating)

                if wireGuard.hasProfile {
                    Button("삭제") {
                        wireGuard.removeProfile(hasActiveTransfers: session.hasActiveDownloads)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(session.hasActiveDownloads || wireGuard.isValidating)
                }

                if session.hasActiveDownloads {
                    Text("진행/대기 중 변경 불가")
                        .font(.system(size: 10))
                        .foregroundColor(palette.mutedColor)
                }

                Spacer(minLength: 0)
            }

            if let wgError = wireGuard.errorMessage {
                Text(wgError)
                    .font(.system(size: 11))
                    .foregroundColor(palette.dangerColor)
                    .lineLimit(2)
            }
        }
    }

    private func pickWireGuardProfile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.init(filenameExtension: "conf") ?? .data]
        panel.prompt = "가져오기"

        if panel.runModal() == .OK, let url = panel.url {
            wireGuard.importProfile(from: url, hasActiveTransfers: session.hasActiveDownloads)
        }
    }
}

private enum TorrentColumnMetrics {
    static let rowHorizontalInset: CGFloat = 12
    static let columnSpacing: CGFloat = 10
    static let progressWidth: CGFloat = 56
    static let rateWidth: CGFloat = 78
    static let peersWidth: CGFloat = 46
    static let alignment: Alignment = .trailing
}

private struct TorrentTaskColumnHeaderView: View {
    @Environment(\.bkPalette) private var palette

    var body: some View {
        HStack(spacing: TorrentColumnMetrics.columnSpacing) {
            Text("진행률")
                .frame(width: TorrentColumnMetrics.progressWidth, alignment: TorrentColumnMetrics.alignment)
            Text("속도")
                .frame(width: TorrentColumnMetrics.rateWidth, alignment: TorrentColumnMetrics.alignment)
            Text("피어")
                .frame(width: TorrentColumnMetrics.peersWidth, alignment: TorrentColumnMetrics.alignment)
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(palette.mutedColor)
        .lineLimit(1)
        .padding(.horizontal, TorrentColumnMetrics.rowHorizontalInset)
        .accessibilityHidden(true)
    }
}

private struct TorrentPeerHealthDetail: View {
    @ObservedObject var task: TorrentDownloadTask

    var body: some View {
        if let status = task.peerHealth {
            Divider()
            Text(task.title).font(.caption.bold()).lineLimit(1)
            Text("연결 \(status.connected)명 · 전송 보류 \(status.choking)명")
            Text("최근 30초 데이터를 준 피어 \(status.useful)명")
            Text("응답을 기다리는 조각 요청 \(status.requests)개")
        }
    }
}

private struct TorrentPeerListView: View {
    @Environment(\.bkPalette) private var palette
    let health: TorrentPeerHealth?
    let isRunning: Bool

    private static let rowHeight: CGFloat = 18
    private static let maxVisibleRows = 8

    var body: some View {
        if !isRunning {
            notice("다운로드 중일 때만 피어 상태를 표시합니다.")
        } else if let health {
            notice("속도는 최근 약 2초간 새로 받은 파일 데이터 기준입니다. 중복 데이터는 제외하며, 조각 검증은 이후에 진행됩니다. 보유율은 상대 피어가 알린 값입니다.")
            if let found = health.found, found > health.connected {
                notice("연결 전 \(found - health.connected)명 · 속도와 보유율 미확인")
            }
            if let rows = health.rows {
                if rows.isEmpty {
                    if (health.found ?? 0) == 0 { notice("아직 찾은 피어가 없습니다.") }
                } else {
                    list(rows)
                }
            } else {
                notice("현재 엔진은 연결별 피어 상태를 제공하지 않습니다.")
            }
        } else {
            notice("연결 준비·전환 중이거나 피어 상태를 아직 받지 못했습니다.")
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(palette.mutedColor)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func list(_ rows: [TorrentPeerRow]) -> some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(rows) { row in
                    HStack(spacing: 8) {
                        Text("피어 \(row.id)")
                            .frame(width: 64, alignment: .leading)
                        Text(stateText(row.state))
                            .frame(width: 64, alignment: .leading)
                        Text("보유 \(row.holding?.label ?? "미확인")")
                        Text("받음 \(bytes(row.received))")
                        Spacer(minLength: 0)
                        Text("\(bytes(row.rate))/s")
                    }
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundColor(row.state == "sending" ? palette.textColor : palette.mutedColor)
                    .frame(height: Self.rowHeight)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("연결 \(row.id), \(stateText(row.state)), 받은 데이터 \(bytes(row.received)), 속도 초당 \(bytes(row.rate)), 보유율 \(row.holding?.label ?? "미확인")")
                }
            }
        }
        .frame(height: Self.rowHeight * CGFloat(min(rows.count, Self.maxVisibleRows)))
    }

    private func stateText(_ state: String) -> String {
        switch state {
        case "sending": return "받는 중"
        case "idle": return "유휴"
        case "choked": return "전송 보류"
        case "closed": return "연결 닫힘"
        default: return "알 수 없음"
        }
    }

    private func bytes(_ value: Int64) -> String {
        value == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private struct TorrentTaskRowView: View {
    @Environment(\.bkPalette) private var palette
    @ObservedObject var task: TorrentDownloadTask
    var onPause: () -> Void
    var onStop: () -> Void
    var onResume: () -> Void
    var onRetry: (() -> Void)? = nil
    var onRestart: () -> Void
    var onRemove: () -> Void
    @State private var openFailureMessage: String? = nil
    @State private var isPeerListExpanded = false
    @State private var pendingConfirmation: Confirmation? = nil

    private enum Confirmation {
        case restart
        case remove

        var title: String {
            self == .restart ? "처음부터 다시 받을까요?" : "목록에서 제거할까요?"
        }
        var actionLabel: String {
            self == .restart ? "처음부터 다시 받기" : "제거"
        }
        var message: String {
            let kept = "원본 토렌트 파일과 저장이 끝난 파일은 지우지 않습니다."
            return self == .restart
                ? "지금까지 받은 임시 데이터를 삭제하고 처음부터 다시 받습니다. \(kept)"
                : "이 작업과 지금까지 받은 임시 데이터를 삭제합니다. \(kept)"
        }
    }

    private var hasTaskData: Bool {
        task.metadataFileURL != nil || task.magnetFileURL != nil
    }

    private var canRetry: Bool {
        task.state == .failed && hasTaskData
    }

    // Finished, cancelled and never-persisted rows have no partial data to protect.
    private var isRemovableDirectly: Bool {
        task.state == .completed || task.state == .cancelled || (task.state == .failed && !hasTaskData)
    }

    private var displayStatus: String {
        canRetry ?"\(task.statusMessage) · 다시 시도 가능" : task.statusMessage
    }

    private var speedText: String {
        task.state == .running && task.downloadRate > 0 ? "\(formatBytes(task.downloadRate))/s" : "—"
    }

    private var peersText: String {
        task.state == .running && task.peersCount > 0 ? "\(task.peersCount)명" : "—"
    }

    private var accessibilitySummary: String {
        var parts = [task.title, displayStatus, "진행률 \(progressLabels.spoken)"]
        if !task.hideIP && !TorrentIPPrivacy.isProtectionForced { parts.append("내 IP 보임") }
        if speedText != "—" { parts.append("속도 \(speedText)") }
        if peersText != "—" { parts.append("피어 \(peersText)") }
        return parts.joined(separator: ", ")
    }

    // A small positive progress on a large torrent must not read as 0.0%.
    private var progressLabels: (display: String, spoken: String) {
        let percent = task.progress * 100.0
        if percent > 0 && percent < 0.1 {
            return ("<0.1%", "0.1% 미만")
        }
        let text = String(format: "%.1f%%", percent)
        return (text, text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "arrow.down.doc")
                    .font(.system(size: 13))
                    .foregroundColor(palette.accentColor)
                    .accessibilityHidden(true)

                Text(task.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.textColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)

                if !task.hideIP && !TorrentIPPrivacy.isProtectionForced {
                    Text("내 IP 보임")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(palette.dangerColor)
                        .fixedSize()
                        .help("'내 IP 숨기기'를 끄고 추가한 작업입니다. 직접 연결합니다.")
                }

                if task.state == .running || task.state == .queued {
                    Button("일시 정지", action: onPause)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(task.userHold != nil)
                } else if task.state == .paused {
                    Button("이어받기", action: onResume)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    if canRetry, let onRetry {
                        Button("다시 시도", action: onRetry)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if task.state == .completed, let completedURL = task.completedFileURL {
                        Button("파일 열기") {
                            openCompletedFile(completedURL)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if let completedURL = task.completedFileURL {
                        Button("Finder에서 보기") {
                            NSWorkspace.shared.activateFileViewerSelecting([completedURL])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                if isRemovableDirectly {
                    Button("지우기", action: onRemove)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    moreMenu
                }

                Spacer(minLength: 0)
            }

            ProgressView(value: task.progress, total: 1.0)
                .progressViewStyle(.linear)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    metricsRow
                    statusText
                    bytesText
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 3) {
                    metricsRow
                    HStack(spacing: 8) {
                        statusText
                        bytesText
                        Spacer(minLength: 0)
                    }
                }
            }

            DisclosureGroup(isExpanded: $isPeerListExpanded) {
                VStack(alignment: .leading, spacing: 3) {
                    // The policy is a setting; only the second part is something that was measured.
                    Text("업로드 차단 설정 · \(TorrentUploadCoverage.confirmedText(task.uploadCoverage))")
                        .font(.system(size: 11))
                        .foregroundColor(palette.mutedColor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    TorrentPeerListView(health: task.peerHealth, isRunning: task.state == .running)
                }
            } label: {
                Text(task.peerHealth.flatMap { status in
                    guard let found = status.found, let receiving = status.receiving else { return nil }
                    return "피어 · 찾음 \(found)명 · 수신 중 \(receiving)명"
                } ?? "피어 목록")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(palette.mutedColor)
            }

            if let err = openFailureMessage ?? task.errorMessage {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, TorrentColumnMetrics.rowHorizontalInset)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(palette.surfaceColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(palette.borderColor, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilitySummary)
        .alert(
            pendingConfirmation?.title ?? "",
            isPresented: Binding(
                get: { pendingConfirmation != nil },
                set: { if !$0 { pendingConfirmation = nil } }
            ),
            presenting: pendingConfirmation
        ) { confirmation in
            Button(confirmation.actionLabel, role: .destructive) {
                switch confirmation {
                case .restart: onRestart()
                case .remove: onRemove()
                }
            }
            Button("취소", role: .cancel) {}
        } message: { confirmation in
            Text("\(task.title)\n\(confirmation.message)")
        }
    }

    private var moreMenu: some View {
        Menu {
            if task.state == .running || task.state == .queued || task.state == .paused {
                Button("중지", action: onStop)
                    .disabled(task.userHold == .stop)
            }
            if task.state == .running {
                Text("중지한 뒤 다시 받기·제거를 할 수 있습니다.")
            } else {
                Button("처음부터 다시 받기...") { pendingConfirmation = .restart }
                Button("목록에서 제거...", role: .destructive) { pendingConfirmation = .remove }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help("더보기")
        .accessibilityLabel("\(task.title) 더보기")
    }

    // Runs only from the button, so a finished download is never opened on its own.
    private func openCompletedFile(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            openFailureMessage = "저장된 파일을 찾을 수 없습니다. 이동했거나 삭제되었는지 확인해 주세요."
            return
        }
        openFailureMessage = NSWorkspace.shared.open(url) ? nil : "파일을 열 수 없습니다."
    }

    private var statusText: some View {
        Text(displayStatus)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(task.state == .failed ? palette.dangerColor : (task.state == .completed ? palette.accentColor : palette.textColor))
            .lineLimit(1)
            .truncationMode(.tail)
    }

    @ViewBuilder
    private var bytesText: some View {
        // An unknown size is not shown as "0 B / 0 B".
        if task.totalBytes > 0 || task.downloadedBytes > 0 {
            Text("\(formatBytes(task.downloadedBytes)) / \(task.totalBytes > 0 ? formatBytes(task.totalBytes) : "—")")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(palette.mutedColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
                .help(exactBytesText)
                .accessibilityLabel(exactBytesText)
        }
    }

    private var exactBytesText: String {
        func exact(_ bytes: Int64) -> String {
            "\(NumberFormatter.localizedString(from: NSNumber(value: bytes), number: .decimal))바이트"
        }
        return "받은 크기 \(exact(task.downloadedBytes)), 전체 크기 \(task.totalBytes > 0 ? exact(task.totalBytes) : "알 수 없음")"
    }

    private var metricsRow: some View {
        HStack(spacing: TorrentColumnMetrics.columnSpacing) {
            metricCell(
                label: "진행률",
                value: progressLabels.display,
                spokenValue: progressLabels.spoken,
                valueColor: palette.textColor,
                valueWeight: .bold,
                width: TorrentColumnMetrics.progressWidth
            )
            metricCell(
                label: "속도",
                value: speedText,
                valueColor: task.state == .running && task.downloadRate > 0 ? palette.accentColor : palette.mutedColor,
                valueWeight: .regular,
                width: TorrentColumnMetrics.rateWidth
            )
            metricCell(
                label: "피어",
                value: peersText,
                valueColor: palette.mutedColor,
                valueWeight: .regular,
                width: TorrentColumnMetrics.peersWidth
            )
        }
    }

    private func metricCell(
        label: String,
        value: String,
        spokenValue: String? = nil,
        valueColor: Color,
        valueWeight: Font.Weight,
        width: CGFloat
    ) -> some View {
        Text(value)
            .font(.system(size: 11, weight: valueWeight, design: .monospaced))
            .monospacedDigit()
            .foregroundColor(valueColor)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .frame(width: width, alignment: TorrentColumnMetrics.alignment)
            .accessibilityLabel("\(label) \(spokenValue ?? value)")
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes == 0 {
            return "0 B"
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
