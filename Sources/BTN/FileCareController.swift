import AppKit
import Foundation
import SwiftUI

struct FileCareTrashRequest: Identifiable {
    let id = UUID()
    let item: FileCareItem
    let duplicateKeeperPath: String?
    let duplicateExpectedSHA256: String?
    let scanGeneration: UInt64
    let rootPath: String
    let rootDev: dev_t
    let rootIno: ino_t
    let targetDev: dev_t
    let targetIno: ino_t
    let targetSize: Int64
    let targetMtimeSec: Int
    let targetMtimeNsec: Int
}

@MainActor
final class FileCareController: ObservableObject {
    private enum Keys {
        static let rootPath = "HTT.BTN.fileCare.rootPath"
        static let rootBookmark = "HTT.BTN.fileCare.rootBookmark"
        static let autoScanEnabled = "HTT.BTN.fileCare.autoScanEnabled"
        static let autoSafeCleanupEnabled = "HTT.BTN.fileCare.autoSafeCleanupEnabled"
        static let lastRunAt = "HTT.BTN.fileCare.lastRunAt"
        static let lastAutoScanAt = "HTT.BTN.fileCare.lastAutoScanAt"
    }

    static let repeatInterval: TimeInterval = 6 * 60 * 60 // 6 hours

    @Published private(set) var rootURL: URL
    @Published var isAutoScanEnabled: Bool {
        didSet {
            guard !isApplyingInternalState, isAutoScanEnabled != oldValue else { return }
            defaults.set(isAutoScanEnabled, forKey: Keys.autoScanEnabled)
            rescheduleTimer()
            if isAutoScanEnabled, isAllowed, !isScanning,
               lastAutoScanAt == nil || (nextRunAt ?? .distantFuture) <= Date() {
                runScanNow(isAutomated: true)
            } else if !isAutoScanEnabled {
                onAutoManagementDisabled?()
            }
        }
    }
    @Published var isAutoSafeCleanupEnabled: Bool {
        didSet {
            guard !isApplyingInternalState, isAutoSafeCleanupEnabled != oldValue else { return }
            defaults.set(isAutoSafeCleanupEnabled, forKey: Keys.autoSafeCleanupEnabled)
            if !isAutoSafeCleanupEnabled {
                onAutoManagementDisabled?()
            }
        }
    }
    var onAutomatedScanCompleted: (() -> Void)?
    var onAutomatedDeepScanCompleted: (() -> Void)?
    var onAutoManagementDisabled: (() -> Void)?
    var hasCompletedInitialDeepSweep: (() -> Bool)?
    @Published private(set) var isScanning = false
    @Published private(set) var lastRunAt: Date?
    @Published private(set) var nextRunAt: Date?
    @Published private(set) var report: FileCareReport?
    @Published private(set) var statusMessage: String?
    @Published var pendingTrashRequest: FileCareTrashRequest?

    private let defaults: UserDefaults
    private var lastAutoScanAt: Date?
    private var isAllowed = false
    @Published private(set) var isCleanupAllowed = false
    private var isApplyingInternalState = false
    private var activeScanTask: Task<Void, Never>?
    private var repeatTimer: Timer?
    private var scanGeneration: UInt64 = 0
    private var isTrashInProgress = false

    init(defaults: UserDefaults = BTNPreferences.resolveHTTDefaults() ?? .standard) {
        self.defaults = defaults
        self.rootURL = Self.loadRootURL(from: defaults)
        self.isAutoScanEnabled = BTNPreferences.boolValue(
            forKey: Keys.autoScanEnabled,
            default: false,
            in: defaults
        )
        self.isAutoSafeCleanupEnabled = BTNPreferences.boolValue(
            forKey: Keys.autoSafeCleanupEnabled,
            default: false,
            in: defaults
        )
        self.lastRunAt = defaults.object(forKey: Keys.lastRunAt) as? Date
        self.lastAutoScanAt = defaults.object(forKey: Keys.lastAutoScanAt) as? Date
        updateNextRunAt()
    }

    func updateManagementState(isAllowed: Bool, isCleanupAllowed: Bool) {
        self.isCleanupAllowed = isCleanupAllowed
        if !isCleanupAllowed {
            pendingTrashRequest = nil
            onAutoManagementDisabled?()
        }
        guard self.isAllowed != isAllowed else { return }
        self.isAllowed = isAllowed
        if !isAllowed {
            scanGeneration &+= 1
            activeScanTask?.cancel()
            activeScanTask = nil
            isScanning = false
            repeatTimer?.invalidate()
            repeatTimer = nil
            nextRunAt = nil
            pendingTrashRequest = nil
            report = nil
        } else {
            rescheduleTimer()
            let isDueNow = nextRunAt.map { $0 <= Date() } ?? true
            let needsInitialDeepSweep = isAutoSafeCleanupEnabled && (hasCompletedInitialDeepSweep?() == false)
            if isAutoScanEnabled {
                if isDueNow {
                    runScanNow(isAutomated: true)
                } else if needsInitialDeepSweep, isCleanupAllowed {
                    onAutomatedDeepScanCompleted?()
                }
            }
        }
    }

    func chooseRootFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = rootURL
        panel.prompt = "선택"
        panel.message = "저장 공간 케어로 검사할 폴더를 선택하세요."

        guard panel.runModal() == .OK, let selected = panel.url else { return }
        if selected.standardizedFileURL.path != rootURL.standardizedFileURL.path {
            scanGeneration &+= 1
            activeScanTask?.cancel()
            activeScanTask = nil
            isScanning = false
            report = nil
            pendingTrashRequest = nil
        }
        rootURL = selected
        defaults.set(selected.path, forKey: Keys.rootPath)
        if let bookmark = try? selected.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            defaults.set(bookmark, forKey: Keys.rootBookmark)
        }
        statusMessage = "검사 폴더를 변경했습니다: \(selected.path)"
    }

    func runScanNow(isAutomated: Bool = false) {
        guard isAllowed else {
            statusMessage = "Mac 관리가 꺼져 있거나 일시 중지 상태입니다."
            return
        }
        guard !isScanning else { return }

        isScanning = true
        statusMessage = nil
        scanGeneration &+= 1
        let currentGeneration = scanGeneration
        let targetURL = rootURL

        activeScanTask = Task.detached(priority: .utility) { [weak self] in
            let didStartScope = targetURL.startAccessingSecurityScopedResource()
            defer {
                if didStartScope {
                    targetURL.stopAccessingSecurityScopedResource()
                }
            }
            let result = FileCareScanner.scan(rootURL: targetURL)
            await MainActor.run { [weak self] in
                guard let self, self.scanGeneration == currentGeneration else { return }
                self.isScanning = false
                self.activeScanTask = nil
                self.report = result
                self.lastRunAt = result.timestamp
                self.defaults.set(result.timestamp, forKey: Keys.lastRunAt)
                if isAutomated {
                    self.lastAutoScanAt = result.timestamp
                    self.defaults.set(result.timestamp, forKey: Keys.lastAutoScanAt)
                }
                self.rescheduleTimer()
                if result.partial {
                    let deniedCount = result.skippedCount(for: .accessDenied)
                    if deniedCount > 0 {
                        self.statusMessage = "일부 항목(\(result.skippedCount)개, 접근 권한 필요 \(deniedCount)개)을 건너뛰고 부분 결과를 표시합니다."
                    } else {
                        self.statusMessage = "일부 항목(\(result.skippedCount)개)을 건너뛰고 부분 결과를 표시합니다."
                    }
                }
                if isAutomated,
                   self.isAutoScanEnabled,
                   self.isAutoSafeCleanupEnabled,
                   self.isAllowed,
                   self.isCleanupAllowed {
                    if !result.partial {
                        self.onAutomatedScanCompleted?()
                    }
                    self.onAutomatedDeepScanCompleted?()
                }
            }
        }
    }

    func runScanAndWait() async -> FileCareReport? {
        if !isScanning {
            runScanNow(isAutomated: false)
        }
        await activeScanTask?.value
        return report
    }

    func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func requestTrash(item: FileCareItem, keeper: FileCareItem? = nil, sha256: String? = nil) {
        guard isAllowed, isCleanupAllowed else {
            statusMessage = "정리 기능이 꺼져 있어 휴지통으로 이동할 수 없습니다."
            return
        }
        guard !isTrashInProgress else {
            statusMessage = "다른 휴지통 이동 작업이 진행 중입니다."
            return
        }
        let didStartScope = rootURL.startAccessingSecurityScopedResource()
        defer {
            if didStartScope {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }
        let rootPath = rootURL.standardizedFileURL.path
        let targetPath = URL(fileURLWithPath: item.path).standardizedFileURL.path
        guard let rootStat = Self.lstatInfo(at: rootPath),
              let targetStat = Self.lstatInfo(at: targetPath),
              (targetStat.st_mode & S_IFMT) == S_IFREG else {
            statusMessage = "안전 확인 실패: 파일 또는 검사 폴더 상태를 확인할 수 없습니다."
            return
        }
        guard Int64(targetStat.st_size) == item.sizeBytes else {
            statusMessage = "안전 확인 실패: 파일 크기가 스캔 시점과 다릅니다."
            return
        }
        if let expectedMtime = item.modifiedAt {
            let actualMtime = Date(
                timeIntervalSince1970: TimeInterval(targetStat.st_mtimespec.tv_sec)
                    + TimeInterval(targetStat.st_mtimespec.tv_nsec) / 1_000_000_000
            )
            guard abs(actualMtime.timeIntervalSince(expectedMtime)) < 1.0 else {
                statusMessage = "안전 확인 실패: 파일 수정 시각이 스캔 시점과 다릅니다."
                return
            }
        }
        pendingTrashRequest = FileCareTrashRequest(
            item: item,
            duplicateKeeperPath: keeper?.path,
            duplicateExpectedSHA256: sha256,
            scanGeneration: scanGeneration,
            rootPath: rootPath,
            rootDev: rootStat.st_dev,
            rootIno: rootStat.st_ino,
            targetDev: targetStat.st_dev,
            targetIno: targetStat.st_ino,
            targetSize: Int64(targetStat.st_size),
            targetMtimeSec: targetStat.st_mtimespec.tv_sec,
            targetMtimeNsec: targetStat.st_mtimespec.tv_nsec
        )
    }

    func confirmTrash(_ request: FileCareTrashRequest) {
        pendingTrashRequest = nil
        guard isAllowed, isCleanupAllowed else {
            statusMessage = "정리 기능이 꺼져 있어 휴지통 이동을 취소했습니다."
            return
        }
        guard !isTrashInProgress else {
            statusMessage = "다른 휴지통 이동 작업이 진행 중입니다."
            return
        }
        guard request.scanGeneration == scanGeneration,
              request.rootPath == rootURL.standardizedFileURL.path else {
            statusMessage = "안전 확인 실패: 검사 결과가 최신 상태가 아닙니다."
            return
        }

        isTrashInProgress = true
        let scopedRootURL = rootURL

        Task.detached(priority: .userInitiated) { [weak self] in
            let didStartScope = scopedRootURL.startAccessingSecurityScopedResource()
            defer {
                if didStartScope {
                    scopedRootURL.stopAccessingSecurityScopedResource()
                }
            }

            let failureReason = Self.verifyTrashSafety(request: request)
            if let failureReason {
                await MainActor.run {
                    self?.isTrashInProgress = false
                    self?.statusMessage = failureReason
                }
                return
            }

            let gateStillValid = await MainActor.run { [weak self] in
                guard let self else { return false }
                return self.isAllowed
                    && self.isCleanupAllowed
                    && request.scanGeneration == self.scanGeneration
                    && request.rootPath == self.rootURL.standardizedFileURL.path
            }
            guard gateStillValid else {
                await MainActor.run {
                    self?.isTrashInProgress = false
                    self?.statusMessage = "안전 확인 실패: 정리 권한 또는 검사 상태가 변경되었습니다."
                }
                return
            }

            let targetURL = URL(fileURLWithPath: request.item.path).standardizedFileURL
            do {
                try FileManager.default.trashItem(at: targetURL, resultingItemURL: nil)
                await MainActor.run {
                    guard let self else { return }
                    self.isTrashInProgress = false
                    self.statusMessage = "휴지통으로 이동했습니다: \(request.item.name)"
                    self.runScanNow()
                }
            } catch {
                await MainActor.run {
                    self?.isTrashInProgress = false
                    self?.statusMessage = "휴지통 이동 실패: \(error.localizedDescription)"
                }
            }
        }
    }

    nonisolated private static func verifyTrashSafety(request: FileCareTrashRequest) -> String? {
        let rootPath = request.rootPath
        let targetPath = URL(fileURLWithPath: request.item.path).standardizedFileURL.path

        guard targetPath.hasPrefix(rootPath + "/") else {
            return "안전 확인 실패: 선택한 파일이 현재 검사 폴더 밖에 있습니다."
        }
        guard !hasSymlinkAncestor(path: rootPath), !hasSymlinkAncestor(path: targetPath) else {
            return "안전 확인 실패: 경로에 심볼릭 링크가 포함되어 있습니다."
        }
        guard let rootStat = lstatInfo(at: rootPath),
              rootStat.st_dev == request.rootDev,
              rootStat.st_ino == request.rootIno else {
            return "안전 확인 실패: 검사 폴더가 변경되었습니다."
        }
        guard let targetStat = lstatInfo(at: targetPath),
              (targetStat.st_mode & S_IFMT) == S_IFREG,
              targetStat.st_dev == request.targetDev,
              targetStat.st_ino == request.targetIno,
              Int64(targetStat.st_size) == request.targetSize,
              targetStat.st_mtimespec.tv_sec == request.targetMtimeSec,
              targetStat.st_mtimespec.tv_nsec == request.targetMtimeNsec else {
            return "안전 확인 실패: 파일이 변경되었거나 일반 파일이 아닙니다."
        }

        if let keeperPath = request.duplicateKeeperPath,
           let expectedHash = request.duplicateExpectedSHA256 {
            let keeperStdPath = URL(fileURLWithPath: keeperPath).standardizedFileURL.path
            guard keeperStdPath != targetPath,
                  keeperStdPath.hasPrefix(rootPath + "/"),
                  !hasSymlinkAncestor(path: keeperStdPath),
                  let keeperStat = lstatInfo(at: keeperStdPath),
                  (keeperStat.st_mode & S_IFMT) == S_IFREG,
                  (keeperStat.st_dev != targetStat.st_dev || keeperStat.st_ino != targetStat.st_ino) else {
                return "안전 확인 실패: 원본 유지 파일이 같은 폴더 내의 별도 파일이 아닙니다."
            }
            let keeperURL = URL(fileURLWithPath: keeperStdPath)
            let targetURL = URL(fileURLWithPath: targetPath)
            guard FileCareScanner.chunkedSHA256(at: keeperURL) == expectedHash,
                  FileCareScanner.chunkedSHA256(at: targetURL) == expectedHash else {
                return "안전 확인 실패: 중복 파일 해시 검증에 실패했습니다."
            }
            guard let finalKeeperStat = lstatInfo(at: keeperStdPath),
                  (finalKeeperStat.st_mode & S_IFMT) == S_IFREG,
                  finalKeeperStat.st_dev == keeperStat.st_dev,
                  finalKeeperStat.st_ino == keeperStat.st_ino,
                  finalKeeperStat.st_size == keeperStat.st_size,
                  finalKeeperStat.st_mtimespec.tv_sec == keeperStat.st_mtimespec.tv_sec,
                  finalKeeperStat.st_mtimespec.tv_nsec == keeperStat.st_mtimespec.tv_nsec else {
                return "안전 확인 실패: 해시 검증 후 원본 유지 파일이 변경되었습니다."
            }
        }

        guard let finalTargetStat = lstatInfo(at: targetPath),
              (finalTargetStat.st_mode & S_IFMT) == S_IFREG,
              finalTargetStat.st_dev == request.targetDev,
              finalTargetStat.st_ino == request.targetIno,
              Int64(finalTargetStat.st_size) == request.targetSize,
              finalTargetStat.st_mtimespec.tv_sec == request.targetMtimeSec,
              finalTargetStat.st_mtimespec.tv_nsec == request.targetMtimeNsec else {
            return "안전 확인 실패: 최종 확인 중 대상 파일이 변경되었습니다."
        }
        return nil
    }

    nonisolated private static func lstatInfo(at path: String) -> stat? {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        return st
    }

    nonisolated private static func hasSymlinkAncestor(path: String) -> Bool {
        var current = ""
        for component in (path as NSString).pathComponents {
            if component == "/" {
                current = "/"
                continue
            }
            current = current == "/" ? "/\(component)" : "\(current)/\(component)"
            if let st = lstatInfo(at: current), (st.st_mode & S_IFMT) == S_IFLNK {
                return true
            }
        }
        return false
    }

    func copyJSONReport() {
        guard let report, let json = FileCareReport.encodeJSON(report) else {
            statusMessage = "내보낼 검사 결과가 없습니다."
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
        statusMessage = "JSON 결과를 클립보드에 복사했습니다."
    }

    // MARK: - Private

    private func rescheduleTimer() {
        repeatTimer?.invalidate()
        repeatTimer = nil
        updateNextRunAt()
        guard isAllowed, isAutoScanEnabled, let next = nextRunAt else { return }
        let delay = max(1, next.timeIntervalSinceNow)
        repeatTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.runScanNow(isAutomated: true)
            }
        }
    }

    private func updateNextRunAt() {
        guard isAllowed, isAutoScanEnabled else {
            nextRunAt = nil
            return
        }
        if let last = lastAutoScanAt {
            nextRunAt = last.addingTimeInterval(Self.repeatInterval)
        } else {
            nextRunAt = Date()
        }
    }

    private static func loadRootURL(from defaults: UserDefaults) -> URL {
        if let bookmark = defaults.data(forKey: Keys.rootBookmark) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: .withSecurityScope,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    defaults.removeObject(forKey: Keys.rootBookmark)
                } else {
                    return url
                }
            } else {
                defaults.removeObject(forKey: Keys.rootBookmark)
            }
        }
        if let path = defaults.string(forKey: Keys.rootPath),
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }
}
