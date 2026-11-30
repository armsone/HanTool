import SwiftUI
import AppKit
import Foundation
import Combine
import Darwin

// MARK: - Engine Name Constant

public let kTorrentEngineDisplayName = "Copyright Act, Article 30 (Reproduction for Private Use)"

// MARK: - Torrent Download State & Message Models

public struct TorrentPeerProgressMessage: Decodable {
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
    case completed
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            return true
        case .queued, .running:
            return false
        }
    }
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
    public private(set) var metadataFileURL: URL?
    public let publishJournalURL: URL?
    public private(set) var metadataSHA256: String?
    public private(set) var infoHash: String?
    public private(set) var infoHashV2: String?
    public private(set) var magnetFileURL: URL?
    private let resolvingMetadataDirectory: URL?
    public let isResumedTask: Bool

    @Published public var state: TorrentTaskState = .queued
    @Published public var progress: Double = 0.0
    @Published public var downloadedBytes: Int64 = 0
    @Published public var totalBytes: Int64 = 0
    @Published public var downloadRate: Int64 = 0
    @Published public var peersCount: Int = 0
    @Published public var statusMessage: String = "대기 중..."
    @Published public var errorMessage: String? = nil
    @Published public var completedFileURL: URL? = nil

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

    public var isPendingMetadataResolution: Bool {
        metadataFileURL == nil && magnetFileURL != nil
    }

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
        resolvingMetadataDirectory: URL? = nil
    ) {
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
        receivedCompleteMessage = false
        receivedMetadataResolvedMessage = false
        resolvedMetadataTitle = nil
        resolvedMetadataTotalBytes = 0
        rawBuffer = Data()
        pipeEOFReached = false
        processExitCode = nil
        didFinishTerminalTransition = false
        cancellationRequested = false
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

        launchHelperProcess(
            helperURL: helperURL,
            args: args,
            generation: currentGen,
            initialStatus: "파일 정보 받는 중",
            markAttemptedRun: false
        )
        if state == .running {
            let resolveTimeout = DispatchWorkItem { [weak self] in
                guard let self,
                      self.activeGeneration == currentGen,
                      !self.didFinishTerminalTransition,
                      self.isResolvingMetadataPhase,
                      !self.cancellationRequested else { return }
                self.errorMessage = "피어로부터 파일 정보(메타데이터)를 받지 못해 시간 초과되었습니다."
                self.statusMessage = "시간 초과"
                if let proc = self.process, proc.isRunning {
                    proc.terminate()
                }
            }
            pendingResolveTimeoutWorkItem = resolveTimeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 55.0, execute: resolveTimeout)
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

        launchHelperProcess(
            helperURL: helperURL,
            args: args,
            generation: currentGen,
            initialStatus: (useResumeMode || downloadedBytes > 0) ? "이어받기 준비 중..." : "다운로드 시작 중...",
            markAttemptedRun: true
        )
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

        let outHandle = outPipe.fileHandleForReading
        outHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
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
        guard state == .running, !cancellationRequested, !didFinishTerminalTransition else { return }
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
        let gen = activeGeneration
        let fallback = DispatchWorkItem { [weak self] in
            guard let self, self.activeGeneration == gen, !self.didFinishTerminalTransition else { return }
            self.process?.terminate()
        }
        pendingCancelTerminationWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: fallback)
    }

    public func resetForRetry(statusMessage: String = "다시 시도 대기 중...") {
        guard state == .failed else { return }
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
                    Thread.sleep(forTimeInterval: 0.015)
                }
                if proc.isRunning {
                    proc.terminate()
                    let termDeadline = Date().addingTimeInterval(0.4)
                    while proc.isRunning && Date() < termDeadline {
                        Thread.sleep(forTimeInterval: 0.015)
                    }
                }
            }
        }

        if let resolvingURL = resolvingMetadataURL {
            try? FileManager.default.removeItem(at: resolvingURL)
            resolvingMetadataURL = nil
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        downloadRate = 0
        peersCount = 0
        statusMessage = "일시 정지됨"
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
        if let utf8Data = line.data(using: .utf8),
           let msg = try? JSONDecoder().decode(TorrentPeerProgressMessage.self, from: utf8Data) {
            handleProgress(msg, generation: generation)
        }
    }

    private func handleProgress(_ msg: TorrentPeerProgressMessage, generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }

        let isVerifyingInfo = (msg.type == "info" && msg.state == "verifying")
        if !isVerifyingInfo {
            if let total = msg.total_bytes, total > 0 {
                self.totalBytes = total
            }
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
        case "info":
            if let text = msg.message {
                self.statusMessage = text
            }
        case "progress":
            self.statusMessage = "다운로드 중"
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

    private func evaluateTerminalTransitionIfReady(generation: Int) {
        guard generation == activeGeneration, !didFinishTerminalTransition else { return }
        guard pipeEOFReached, let exitCode = processExitCode else { return }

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
                    self.state = .queued
                    self.statusMessage = "대기 중..."
                    onMetadataResolvedQueued?(self)
                    return
                case .failure(let err):
                    self.didFinishTerminalTransition = true
                    self.state = .failed
                    self.downloadRate = 0
                    self.peersCount = 0
                    self.statusMessage = "오류 발생"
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

    private static func resolveHelperURL() -> URL? {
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
                    _ = retryTask(id: existingFailed.id)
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
                    infoHashV2: v2Hash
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
                        resolvingMetadataDirectory: resumeStore.metadataDirectory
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
            localTestMode: localTestMode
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
                resolvingMetadataDirectory: resumeStore.metadataDirectory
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
        guard let task = tasks.first(where: { $0.id == id }) else { return }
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
            isPendingMagnet = entry.isPendingMagnetMetadata
            let validationError: TorrentResumeError?
            if entry.isPendingMagnetMetadata {
                if case .failure(let err) = resumeStore.validateRestoredMagnetPendingEntry(entry) {
                    validationError = err
                } else {
                    validationError = nil
                }
            } else {
                if case .failure(let err) = resumeStore.validateRestoredEntry(entry) {
                    validationError = err
                } else {
                    validationError = nil
                }
            }
            if let err = validationError {
                task.errorMessage = err.localizedDescription
                task.statusMessage = "오류 발생"
                resumeStore.updateEntry(id: id) { $0.lastError = err.localizedDescription }
                return false
            }
            resumeStore.updateEntry(id: id) {
                $0.state = .queued
                $0.lastError = nil
            }
        }
        let retryStatus = isPendingMagnet ? "파일 정보 받는 중 대기..." : (task.downloadedBytes > 0 ? "이어받기 대기 중..." : "다시 시도 대기 중...")
        task.resetForRetry(statusMessage: retryStatus)
        pumpQueue()
        return task.state != .failed
    }

    public func removeTask(id: UUID) {
        guard let idx = tasks.firstIndex(where: { $0.id == id }) else { return }
        let task = tasks[idx]
        guard task.state.isTerminal else { return }
        if task.state == .cancelled || task.state == .failed {
            resumeStore.cleanupTaskArtifacts(
                for: task.id,
                stagingURL: task.stagingDirectoryURL,
                destinationURL: task.destinationDirectoryURL,
                removeStaging: true
            )
        }
        taskCancellables.removeValue(forKey: id)
        tasks.remove(at: idx)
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
                }
                entry.downloadedBytes = task.downloadedBytes
                entry.totalBytes = task.totalBytes
                entry.progress = task.progress
            }
        }
    }

    private func restorePersistedTasksIfNeeded() {
        guard !isShuttingDown else { return }
        let entries = resumeStore.loadEntries().sorted { $0.createdAt < $1.createdAt }
        guard !entries.isEmpty else { return }

        for entry in entries {
            if tasks.contains(where: { $0.id == entry.id }) {
                continue
            }
            let destURL = URL(fileURLWithPath: entry.destinationPath, isDirectory: true)
            let stageURL = resumeStore.stagingURL(for: entry)

            if entry.state == .cancelled {
                resumeStore.cleanupTaskArtifacts(for: entry.id, stagingURL: stageURL, destinationURL: destURL, removeStaging: true)
                continue
            }

            if let appModel = self.appModel, appModel.jobs.contains(where: { $0.id == entry.id.uuidString }) {
                resumeStore.cleanupTaskArtifacts(for: entry.id, stagingURL: stageURL, destinationURL: destURL, removeStaging: true)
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
                resumeStore.cleanupTaskArtifacts(for: entry.id, stagingURL: stageURL, destinationURL: destURL, removeStaging: true)
                continue
            }

            if entry.isPendingMagnetMetadata {
                switch resumeStore.validateRestoredMagnetPendingEntry(entry) {
                case .success(let valid):
                    let task = makeTask(
                        id: entry.id,
                        torrentFileURL: URL(fileURLWithPath: "/dev/null"),
                        destinationDirectoryURL: valid.destinationURL,
                        localTestMode: entry.localTestMode,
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
                        resolvingMetadataDirectory: resumeStore.metadataDirectory
                    )
                    tasks.append(task)
                case .failure(let err):
                    let task = makeTask(
                        id: entry.id,
                        torrentFileURL: URL(fileURLWithPath: "/dev/null"),
                        destinationDirectoryURL: destURL,
                        localTestMode: entry.localTestMode,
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
                        resolvingMetadataDirectory: resumeStore.metadataDirectory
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
                    localTestMode: entry.localTestMode,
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
                    resolvingMetadataDirectory: resumeStore.metadataDirectory
                )
                tasks.append(task)

            case .failure(let err):
                let task = makeTask(
                    id: entry.id,
                    torrentFileURL: sourceURL,
                    destinationDirectoryURL: destURL,
                    localTestMode: entry.localTestMode,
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
                    resolvingMetadataDirectory: resumeStore.metadataDirectory
                )
                tasks.append(task)
            }
        }
        pumpQueue()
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
            initialErrorMessage: message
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
        resolvingMetadataDirectory: URL? = nil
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
            resolvingMetadataDirectory: resolvingMetadataDirectory
        )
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
            resumeStore.cleanupTaskArtifacts(
                for: task.id,
                stagingURL: task.stagingDirectoryURL,
                destinationURL: task.destinationDirectoryURL,
                removeStaging: true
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
                resumeStore.cleanupTaskArtifacts(
                    for: task.id,
                    stagingURL: task.stagingDirectoryURL,
                    destinationURL: task.destinationDirectoryURL,
                    removeStaging: true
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
        guard let appModel = self.appModel else { return }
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

        appModel.recordCompletedTorrentJob(record)
    }
}

// MARK: - Embedded Torrent Page

public struct TorrentPeerDownloadFlowView: View {
    @Environment(\.bkPalette) private var palette
    @ObservedObject var appModel: AppModel
    @ObservedObject private var session = TorrentPeerDownloadSession.shared
    @ObservedObject private var watchManager = TorrentWatchFolderManager.shared
    @State private var isEngineInfoPresented = false
    @State private var magnetFeedback: (message: String, isError: Bool)? = nil

    var isEmbedded: Bool = true

    public init(appModel: AppModel, isEmbedded: Bool = true) {
        self.appModel = appModel
        self.isEmbedded = isEmbedded
    }

    private var destinationDisplayName: String {
        let name = URL(fileURLWithPath: appModel.destinationFolder).lastPathComponent
        return name.isEmpty ? appModel.destinationFolder : name
    }

    private var watchFolderDisplayName: String? {
        guard let path = watchManager.watchedFolderPath, !path.isEmpty else { return nil }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? path : name
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 10) {
                // Compact top utility bar
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        addTorrentButton
                        pasteMagnetButton
                        destinationBadge
                        watchFolderControls
                        engineInfoButton
                        Spacer(minLength: 0)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 12) {
                            addTorrentButton
                            pasteMagnetButton
                            destinationBadge
                            engineInfoButton
                            Spacer(minLength: 0)
                        }
                        HStack(spacing: 8) {
                            watchFolderControls
                            Spacer(minLength: 0)
                        }
                    }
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

                // Subdued single-line privacy & behavior notice
                Text("피어에 공인 IP가 노출되며 파일 업로드는 하지 않습니다.")
                    .font(.system(size: 11))
                    .foregroundColor(palette.mutedColor)
                    .lineLimit(2)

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
                                onCancel: { session.cancelTask(id: task.id) },
                                onRetry: { session.retryTask(id: task.id) },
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

    private var addTorrentButton: some View {
        Button("토렌트 파일 추가...") {
            pickTorrentFiles()
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.regular)
        .accessibilityLabel("토렌트 파일 추가")
    }

    private var pasteMagnetButton: some View {
        Button("마그넷 붙여넣기") {
            pasteMagnetFromClipboard()
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .help("클립보드의 마그넷 주소를 붙여넣어 바로 다운로드합니다.")
        .accessibilityLabel("마그넷 붙여넣기")
    }

    private var destinationBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "folder")
                .font(.system(size: 11))
                .foregroundColor(palette.mutedColor)
            Text("저장: \(destinationDisplayName)")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(palette.textColor)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .help("저장 위치: \(appModel.destinationFolder)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("저장 위치 \(appModel.destinationFolder)")
    }

    private var watchFolderControls: some View {
        HStack(spacing: 6) {
            Toggle(isOn: Binding(
                get: { watchManager.isEnabled },
                set: { newValue in
                    if newValue {
                        if watchManager.watchedFolderPath == nil {
                            if pickWatchFolder() {
                                watchManager.setEnabled(true, appModel: appModel)
                            }
                        } else {
                            watchManager.setEnabled(true, appModel: appModel)
                        }
                    } else {
                        watchManager.setEnabled(false, appModel: appModel)
                    }
                }
            )) {
                Text("자동 폴더 검색")
                    .font(.system(size: 12))
                    .foregroundColor(palette.textColor)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .accessibilityLabel("자동 폴더 검색")

            if watchManager.isEnabled {
                Button {
                    _ = pickWatchFolder()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.gearshape")
                            .font(.system(size: 10))
                        Text(watchFolderDisplayName ?? "폴더 선택...")
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(watchManager.watchedFolderPath ?? "감시할 폴더 선택")
                .accessibilityLabel("자동 검색 폴더: \(watchManager.watchedFolderPath ?? "선택 안 됨")")
            }
        }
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
                Text("• 이 Mac의 공인 IP는 피어 및 트래커에 정상 노출됩니다.\n• 파일 데이터 조각은 다른 피어에게 일절 전송(업로드/시딩)하지 않습니다.\n• 완료 즉시 토렌트 엔진이 닫히며 백그라운드 공유가 없습니다.")
                    .font(.system(size: 11))
                    .foregroundColor(palette.mutedColor)
                    .fixedSize(horizontal: false, vertical: true)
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
        switch session.enqueueMagnet(rawInput: pasted, destinationFolder: appModel.destinationFolder) {
        case .enqueued:
            magnetFeedback = nil
        case .retried:
            magnetFeedback = ("실패했던 마그넷 작업을 다시 시작합니다.", false)
        case .alreadyActive:
            magnetFeedback = ("이미 진행 중이거나 대기 중인 토렌트입니다.", false)
        case .invalid(let msg), .failed(let msg):
            magnetFeedback = (msg, true)
        }
    }

    @discardableResult
    private func pickWatchFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"

        if panel.runModal() == .OK, let url = panel.url {
            watchManager.setWatchedFolder(url.path, appModel: appModel)
            return true
        }
        return false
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

private struct TorrentTaskRowView: View {
    @Environment(\.bkPalette) private var palette
    @ObservedObject var task: TorrentDownloadTask
    var onCancel: () -> Void
    var onRetry: (() -> Void)? = nil
    var onRemove: () -> Void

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

                if task.state == .running || task.state == .queued {
                    Button("취소", action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    if task.state == .failed, (task.metadataFileURL != nil || task.magnetFileURL != nil), let onRetry {
                        Button("다시 시도", action: onRetry)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    if let completedURL = task.completedFileURL {
                        Button("Finder에서 보기") {
                            NSWorkspace.shared.activateFileViewerSelecting([completedURL])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button("지우기", action: onRemove)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }

                Spacer(minLength: 0)
            }

            ProgressView(value: task.progress, total: 1.0)
                .progressViewStyle(.linear)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    metricsRow
                    bytesText
                    statusText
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

            if let err = task.errorMessage {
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
        .accessibilityLabel("\(task.title), \(task.statusMessage), 진행률 \(String(format: "%.1f%%", task.progress * 100.0)), 속도 \(formatBytes(task.downloadRate))/s, 피어 \(task.peersCount)명")
    }

    private var statusText: some View {
        Text(task.statusMessage)
            .font(.system(size: 11))
            .foregroundColor(palette.mutedColor)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var bytesText: some View {
        Text("\(formatBytes(task.downloadedBytes)) / \(formatBytes(task.totalBytes))")
            .font(.system(size: 11, design: .monospaced))
            .foregroundColor(palette.mutedColor)
            .lineLimit(1)
    }

    private var metricsRow: some View {
        HStack(spacing: TorrentColumnMetrics.columnSpacing) {
            metricCell(
                label: "진행률",
                value: String(format: "%.1f%%", task.progress * 100.0),
                valueColor: palette.textColor,
                valueWeight: .bold,
                width: TorrentColumnMetrics.progressWidth
            )
            metricCell(
                label: "속도",
                value: "\(formatBytes(task.downloadRate))/s",
                valueColor: task.downloadRate > 0 ? palette.accentColor : palette.mutedColor,
                valueWeight: .regular,
                width: TorrentColumnMetrics.rateWidth
            )
            metricCell(
                label: "피어",
                value: "\(task.peersCount)명",
                valueColor: palette.mutedColor,
                valueWeight: .regular,
                width: TorrentColumnMetrics.peersWidth
            )
        }
    }

    private func metricCell(
        label: String,
        value: String,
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
            .accessibilityLabel("\(label) \(value)")
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes == 0 {
            return "0 B"
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
