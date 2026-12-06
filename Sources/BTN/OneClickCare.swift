import AppKit
import Foundation
import SwiftUI
import HTTThemeCore

struct OneClickCareStep: Identifiable, Equatable {
    enum State: Equatable {
        case pending
        case running
        case done(String)
        case skipped(String)
        case failed(String)
    }

    let id: String
    let title: String
    var state: State
}

struct OneClickCareReport: Equatable {
    let finishedAt: Date
    let macStatusLabel: String
    let macKeyCause: String
    let diskAvailableBytes: Int64?
    let fileCarePartial: Bool
    let fileCareSkippedCount: Int
    let oldInstallerCount: Int
    let oldInstallerBytes: Int64
    let largeFileCount: Int
    let duplicateGroupCount: Int
    let duplicateWastedBytes: Int64
    let appCacheCount: Int
    let appCacheBytes: Int64
    let leftoverCount: Int
    let leftoverBytes: Int64
    let cleanupExecuted: Bool
    let cleanupDisabledNote: String?
    let cleanupSummary: String?
    let cleanedCount: Int
    let cleanupFailedCount: Int
    let estimatedSafeCount: Int
    let estimatedSafeBytes: UInt64
    let moleSummary: String
    let moleFailedOrTimedOut: Bool
    let optimizeSummary: String
    let optimizeFailedOrTimedOut: Bool
    let installedAppCount: Int
}

@MainActor
final class OneClickCareController: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var steps: [OneClickCareStep] = []
    @Published private(set) var report: OneClickCareReport?
    @Published private(set) var errorMessage: String?
    @Published var isShowingStartConfirmation = false
    @Published var isShowingBundledCleanOptimizeConfirmation = false
    @Published var activeMoleSession: MoleTerminalSession?

    private var pendingDeepCleanLaunch = false
    private var pendingDeepCleanTrashSummary: DeepCareTrashSummary?

    private var activeTask: Task<Void, Never>?
    private var runGeneration: UInt64 = 0

    func requestRun(model: MonitorViewModel) {
        guard !isRunning,
              !isShowingBundledCleanOptimizeConfirmation,
              activeMoleSession == nil,
              !model.isCleanupBusy,
              !model.fileCare.isScanning,
              !model.isClearingDerivedData else { return }
        guard model.canRunMonitoring else {
            errorMessage = model.effectiveKeyCause
            return
        }
        if model.evaluateConflictBeforeWork?() == true {
            return
        }
        errorMessage = nil
        if model.canExecuteCleanup {
            isShowingStartConfirmation = true
        } else {
            startRun(model: model, includeSafeCleanup: false)
        }
    }

    func confirmAndRun(model: MonitorViewModel, includeSafeCleanup: Bool = true) {
        isShowingStartConfirmation = false
        startRun(model: model, includeSafeCleanup: includeSafeCleanup && model.canExecuteCleanup)
    }

    func requestBundledCleanAndOptimize(model: MonitorViewModel) {
        guard !isRunning,
              !isShowingBundledCleanOptimizeConfirmation,
              activeMoleSession == nil,
              !model.isCleanupBusy,
              !model.fileCare.isScanning,
              !model.isClearingDerivedData else { return }
        guard model.canRunMonitoring else {
            errorMessage = model.effectiveKeyCause
            return
        }
        guard model.canExecuteCleanup else {
            errorMessage = "정리 기능 사용이 꺼져 있어 캐시 정리와 최적화를 실행할 수 없습니다."
            return
        }
        errorMessage = nil
        isShowingBundledCleanOptimizeConfirmation = true
    }

    func confirmBundledCleanAndOptimize(model: MonitorViewModel) {
        model.automaticDeepCare.cancel()
        isShowingBundledCleanOptimizeConfirmation = false
        guard model.canRunMonitoring, model.canExecuteCleanup else {
            errorMessage = model.canRunMonitoring
                ? "정리 기능 사용이 꺼져 있어 실행할 수 없습니다."
                : model.effectiveKeyCause
            return
        }
        activeMoleSession = MoleTerminalSession(
            title: "캐시 정리와 최적화",
            commandSummary: "mole clean → mole optimize",
            argumentSequence: [["clean"], ["optimize"]],
            requiresCleanup: true,
            usesPairedCareRunner: true,
            canStartStep: { [weak model] in
                guard let model else { return false }
                return model.canRunMonitoring && model.canExecuteCleanup
            }
        )
    }

    func scheduleDeepCleanMoleAfterDismiss(trashSummary: DeepCareTrashSummary?) {
        pendingDeepCleanTrashSummary = trashSummary
        pendingDeepCleanLaunch = true
    }

    func launchPendingDeepCleanIfNeeded(model: MonitorViewModel) {
        model.automaticDeepCare.cancel()
        guard pendingDeepCleanLaunch else { return }
        pendingDeepCleanLaunch = false
        let trashSummary = pendingDeepCleanTrashSummary
        pendingDeepCleanTrashSummary = nil

        guard model.canRunMonitoring, model.canExecuteCleanup else {
            errorMessage = model.canRunMonitoring
                ? "정리 기능 사용이 꺼져 있어 실행할 수 없습니다."
                : model.effectiveKeyCause
            return
        }

        let title: String
        let commandSummary: String
        if let trashSummary {
            let bytesText = DiagnosticEngine.formatBytes(UInt64(max(0, trashSummary.movedBytes)))
            title = "깊은 청소 (휴지통 \(trashSummary.movedCount)개·\(trashSummary.skippedCount)개 건너뜀)"
            commandSummary = "휴지통 이동 \(trashSummary.movedCount)개(\(bytesText)), 건너뜀 \(trashSummary.skippedCount)개 → mole clean → mole optimize"
        } else {
            title = "캐시 정리와 최적화"
            commandSummary = "mole clean → mole optimize"
        }

        activeMoleSession = MoleTerminalSession(
            title: title,
            commandSummary: commandSummary,
            argumentSequence: [["clean"], ["optimize"]],
            requiresCleanup: true,
            usesPairedCareRunner: true,
            canStartStep: { [weak model] in
                guard let model else { return false }
                return model.canRunMonitoring && model.canExecuteCleanup
            }
        )
    }

    func cancelIfRunning() {
        runGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        isRunning = false
    }

    private func startRun(model: MonitorViewModel, includeSafeCleanup: Bool) {
        model.automaticDeepCare.cancel()
        guard !isRunning else { return }
        runGeneration &+= 1
        let currentGeneration = runGeneration
        isRunning = true
        errorMessage = nil
        report = nil
        steps = [
            OneClickCareStep(id: "status", title: "Mac 상태 확인", state: .running),
            OneClickCareStep(id: "storage", title: "저장 공간 및 앱 데이터 점검", state: .pending),
            OneClickCareStep(id: "mole", title: "시스템 도구 읽기 전용 점검", state: .pending),
            OneClickCareStep(
                id: "cleanup",
                title: "안전한 항목 정리",
                state: includeSafeCleanup ? .pending : .skipped("삭제 없이 점검만")
            )
        ]

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.runGeneration == currentGeneration {
                    self.isRunning = false
                    self.activeTask = nil
                }
            }

            // 1. Mac 상태 확인 (실제 새로고침 완료까지 대기)
            await model.refreshAndWait()
            guard !Task.isCancelled, self.runGeneration == currentGeneration, model.canRunMonitoring else {
                if self.runGeneration == currentGeneration {
                    self.updateStep("status", .failed("Mac 관리가 중지되어 중단됨"))
                    self.errorMessage = model.effectiveKeyCause
                }
                return
            }
            self.updateStep("status", .done(model.effectiveStatusLabel))

            // 2. 저장 공간 및 앱 데이터 점검 (FileCareController 수동 스캔 재사용)
            self.updateStep("storage", .running)
            let fileReport = await model.fileCare.runScanAndWait()
            guard !Task.isCancelled, self.runGeneration == currentGeneration, model.canRunMonitoring else {
                if self.runGeneration == currentGeneration {
                    self.updateStep("storage", .failed("Mac 관리가 중지되어 중단됨"))
                    self.errorMessage = model.effectiveKeyCause
                }
                return
            }
            guard let fileReport else {
                self.updateStep("storage", .failed("저장 공간 스캔을 시작하지 못했습니다"))
                self.errorMessage = model.fileCare.statusMessage ?? "저장 공간 스캔을 완료하지 못했습니다."
                return
            }
            let accessDeniedCount = fileReport.skippedCount(for: .accessDenied)
            let storageDetail: String
            if fileReport.partial {
                storageDetail = accessDeniedCount > 0
                    ? "접근 제한 \(accessDeniedCount)개 · 건너뜀 \(fileReport.skippedCount)개"
                    : "일부 건너뜀(\(fileReport.skippedCount)개)"
            } else {
                storageDetail = "완료"
            }
            self.updateStep("storage", .done(storageDetail))

            // 3. 시스템 도구 읽기 전용 점검 (선택 폴더 분석, 최적화 드라이런, 설치 앱 수 확인)
            self.updateStep("mole", .running)
            let targetPath = model.fileCare.rootURL.path
            let toolsResult = await Task.detached(priority: .utility) { () -> (
                analyzeSummary: String,
                analyzeFailed: Bool,
                optimizeSummary: String,
                optimizeFailed: Bool,
                installedAppCount: Int
            ) in
                let appDirs = [
                    "/Applications",
                    (NSHomeDirectory() as NSString).appendingPathComponent("Applications")
                ]
                let installedApps = appDirs.reduce(0) { total, dir in
                    let items = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
                    return total + items.filter { $0.hasSuffix(".app") }.count
                }

                guard let execPath = Bundle.main.executablePath else {
                    return ("실행 경로를 찾지 못해 건너뜀", true, "실행 경로를 찾지 못해 건너뜀", true, installedApps)
                }

                let analyzeSummary: String
                let analyzeFailed: Bool
                if let output = BoundedCommandRunner.run(
                    executable: execPath,
                    arguments: ["--mole", "analyze", "--json", targetPath],
                    timeout: 60,
                    includeStandardError: false
                ), output.status == 0 {
                    if let parsed = Self.parseAnalyzeJSON(output.data) {
                        analyzeSummary = parsed.partial
                            ? "일부 항목만 확인됨(\(parsed.count)개)"
                            : "폴더 구조 \(parsed.count)개 항목 확인"
                        analyzeFailed = false
                    } else {
                        analyzeSummary = "분석 결과를 해석하지 못함"
                        analyzeFailed = true
                    }
                } else {
                    analyzeSummary = "폴더 분석 시간 초과 또는 미완료"
                    analyzeFailed = true
                }

                let optimizeSummary: String
                let optimizeFailed: Bool
                if let optOutput = BoundedCommandRunner.run(
                    executable: execPath,
                    arguments: ["--mole", "optimize", "--dry-run"],
                    timeout: 60,
                    includeStandardError: false
                ), optOutput.status == 0 {
                    if let parsed = Self.parseOptimizeDryRun(optOutput.data) {
                        if parsed.wouldApply == 0 && parsed.needAttention == 0 {
                            optimizeSummary = "최적화 점검 완료(변경 없음)"
                        } else {
                            var parts: [String] = []
                            if parsed.wouldApply > 0 {
                                parts.append("적용 가능 \(parsed.wouldApply)개")
                            }
                            if parsed.needAttention > 0 {
                                parts.append("확인 필요 \(parsed.needAttention)개")
                            }
                            optimizeSummary = "최적화: " + parts.joined(separator: " · ")
                        }
                        optimizeFailed = false
                    } else {
                        optimizeSummary = "최적화 결과를 해석하지 못함"
                        optimizeFailed = true
                    }
                } else {
                    optimizeSummary = "최적화 점검 시간 초과 또는 미완료"
                    optimizeFailed = true
                }

                return (analyzeSummary, analyzeFailed, optimizeSummary, optimizeFailed, installedApps)
            }.value
            guard !Task.isCancelled, self.runGeneration == currentGeneration, model.canRunMonitoring else {
                if self.runGeneration == currentGeneration {
                    self.updateStep("mole", .failed("Mac 관리가 중지되어 중단됨"))
                    self.errorMessage = model.effectiveKeyCause
                }
                return
            }
            if toolsResult.analyzeFailed && toolsResult.optimizeFailed {
                self.updateStep("mole", .failed("\(toolsResult.analyzeSummary) · \(toolsResult.optimizeSummary)"))
            } else if toolsResult.analyzeFailed {
                self.updateStep("mole", .failed(toolsResult.analyzeSummary))
            } else if toolsResult.optimizeFailed {
                self.updateStep("mole", .failed(toolsResult.optimizeSummary))
            } else {
                self.updateStep("mole", .done("설치된 앱 \(toolsResult.installedAppCount)개 · \(toolsResult.analyzeSummary)"))
            }

            // 4. 안전한 항목 정리 또는 후보 추정
            var cleanupExecuted = false
            var cleanupDisabledNote: String?
            var cleanupSummary: String?
            var cleanedCount = 0
            var cleanupFailedCount = 0
            var estimatedSafeCount = 0
            var estimatedSafeBytes: UInt64 = 0

            if includeSafeCleanup {
                self.updateStep("cleanup", .running)
                let startedAndCompleted = await model.runAutomaticCleanupAndWait()
                guard !Task.isCancelled, self.runGeneration == currentGeneration, model.canRunMonitoring else {
                    if self.runGeneration == currentGeneration {
                        self.updateStep("cleanup", .failed("실행 중 설정이 변경되거나 중지됨"))
                    }
                    return
                }
                if !startedAndCompleted {
                    self.updateStep("cleanup", .skipped("정리 권한이 꺼졌거나 다른 정리 작업이 진행 중"))
                    cleanupDisabledNote = "정리 기능 사용이 꺼져 있거나 다른 정리 작업이 진행 중이어서 실행하지 않았습니다."
                } else {
                    cleanupExecuted = true
                    cleanedCount = model.cleanupResults.filter { $0.status == .cleaned }.count
                    cleanupFailedCount = model.cleanupResults.filter { $0.status == .failed || $0.status == .blocked }.count
                    cleanupSummary = model.automaticCleanupSummary ?? "안전한 항목 정리를 완료했습니다."
                    if cleanupFailedCount > 0 && cleanedCount == 0 {
                        self.updateStep("cleanup", .failed("정리 실패(\(cleanupFailedCount)개)"))
                    } else if cleanupFailedCount > 0 {
                        self.updateStep("cleanup", .done("\(cleanedCount)개 정리 · \(cleanupFailedCount)개 실패"))
                    } else {
                        self.updateStep("cleanup", .done("\(cleanedCount)개 완료"))
                    }
                }
            } else {
                cleanupDisabledNote = model.canExecuteCleanup
                    ? "삭제 없이 점검만 실행했습니다. 필요하면 '한 번에 관리'에서 안전한 항목 정리를 선택할 수 있습니다."
                    : "현재 '정리 기능 사용'이 꺼져 있어 점검만 실행했습니다. 한툴 설정에서 '정리 기능 사용'을 켜면 안전한 항목 정리까지 한 번에 실행할 수 있습니다."
                let protectedIDs = model.protectedCleanupIDs
                let estimate = await Task.detached(priority: .utility) { () -> (Int, UInt64) in
                    let input = CleanupEvidenceCollector.collect()
                    let proposed = CleanupPolicy.propose(input)
                    let plan = AutomaticCleanupPolicy.makePlan(
                        candidates: proposed,
                        protectedIdentifiers: protectedIDs
                    )
                    let bytes = plan.targets.reduce(0) { $0 + $1.estimatedBytes }
                    return (plan.targets.count, bytes)
                }.value
                guard !Task.isCancelled, self.runGeneration == currentGeneration else { return }
                estimatedSafeCount = estimate.0
                estimatedSafeBytes = estimate.1
            }

            let diskAvail = fileReport.volume.availableBytes > 0
                ? fileReport.volume.availableBytes
                : model.storage.map { Int64($0.volumeAvailableBytes) }

            guard self.runGeneration == currentGeneration else { return }
            self.report = OneClickCareReport(
                finishedAt: Date(),
                macStatusLabel: model.effectiveStatusLabel,
                macKeyCause: model.effectiveKeyCause,
                diskAvailableBytes: diskAvail,
                fileCarePartial: fileReport.partial,
                fileCareSkippedCount: fileReport.skippedCount,
                oldInstallerCount: fileReport.oldInstallers.count,
                oldInstallerBytes: fileReport.oldInstallers.reduce(0) { $0 + $1.sizeBytes },
                largeFileCount: fileReport.largeFiles.count,
                duplicateGroupCount: fileReport.duplicateGroups.count,
                duplicateWastedBytes: fileReport.duplicateGroups.reduce(0) { $0 + $1.wastedBytes },
                appCacheCount: fileReport.appCaches.count,
                appCacheBytes: fileReport.appCaches.reduce(0) { $0 + $1.sizeBytes },
                leftoverCount: fileReport.leftoverCandidates.count,
                leftoverBytes: fileReport.leftoverCandidates.reduce(0) { $0 + $1.sizeBytes },
                cleanupExecuted: cleanupExecuted,
                cleanupDisabledNote: cleanupDisabledNote,
                cleanupSummary: cleanupSummary,
                cleanedCount: cleanedCount,
                cleanupFailedCount: cleanupFailedCount,
                estimatedSafeCount: estimatedSafeCount,
                estimatedSafeBytes: estimatedSafeBytes,
                moleSummary: toolsResult.analyzeSummary,
                moleFailedOrTimedOut: toolsResult.analyzeFailed,
                optimizeSummary: toolsResult.optimizeSummary,
                optimizeFailedOrTimedOut: toolsResult.optimizeFailed,
                installedAppCount: toolsResult.installedAppCount
            )
        }
    }

    private nonisolated static func parseAnalyzeJSON(_ data: Data) -> (count: Int, partial: Bool)? {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let array = json as? [Any] {
            return (array.count, false)
        }
        if let dict = json as? [String: Any] {
            if let scanStatus = dict["scan_status"] as? String {
                if scanStatus == "unavailable" {
                    return nil
                }
                let partial = (scanStatus == "partial") || ((dict["partial"] as? Bool) ?? false)
                if let entries = dict["entries"] as? [Any] {
                    return (entries.count, partial)
                }
                if let count = dict["count"] as? Int {
                    return (count, partial)
                }
                if let total = dict["total_items"] as? Int {
                    return (total, partial)
                }
                return nil
            }
            let partial = (dict["partial"] as? Bool) ?? false
            if let count = dict["count"] as? Int {
                return (count, partial)
            }
            if let total = dict["total_items"] as? Int {
                return (total, partial)
            }
            for key in ["entries", "items", "children", "files"] {
                if let list = dict[key] as? [Any] {
                    return (list.count, partial)
                }
            }
            return nil
        }
        return nil
    }

    private nonisolated static func parseOptimizeDryRun(_ data: Data) -> (wouldApply: Int, needAttention: Int)? {
        guard let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        let wouldApply = firstCapturedInt(in: text, pattern: #"Would apply\s+(\d+)\s+optimization"#)
        let needAttention = firstCapturedInt(in: text, pattern: #"(\d+)\s+need attention"#)
        let hasSummaryLine = text.localizedCaseInsensitiveContains("unchanged")
            || text.localizedCaseInsensitiveContains("skipped")
            || wouldApply != nil
            || needAttention != nil
        guard hasSummaryLine else { return nil }
        return (wouldApply ?? 0, needAttention ?? 0)
    }

    private nonisolated static func firstCapturedInt(in text: String, pattern: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return Int(text[captureRange])
    }

    private func updateStep(_ id: String, _ state: OneClickCareStep.State) {
        guard let idx = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[idx].state = state
    }
}

struct OneClickCareCard: View {
    @ObservedObject var model: MonitorViewModel
    @ObservedObject var controller: OneClickCareController
    @Binding var isShowingAdditionalTools: Bool
    @Binding var isShowingDeveloperDiagnostics: Bool

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("한 번에 관리")
                            .font(.headline)
                        Text(model.canExecuteCleanup
                             ? "Mac 상태·저장 공간·앱 데이터를 점검하고 안전한 항목만 정리합니다."
                             : "Mac 상태·저장 공간·앱 데이터를 한 번에 점검합니다(정리 꺼짐).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        controller.requestRun(model: model)
                    } label: {
                        if controller.isRunning {
                            Label("진행 중...", systemImage: "hourglass")
                        } else {
                            Label("한 번에 관리", systemImage: "sparkles")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        !model.canRunMonitoring
                        || controller.isRunning
                        || model.isCleanupBusy
                        || model.fileCare.isScanning
                        || model.isClearingDerivedData
                    )
                    .accessibilityLabel("한 번에 관리")
                }

                if controller.isRunning || !controller.steps.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(controller.steps) { step in
                            stepRow(step)
                        }
                    }
                    .padding(.top, 2)
                }

                if let errorMessage = controller.errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(HTTStyle(.warn))
                }

                if let report = controller.report {
                    Divider()
                    reportSummary(report)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .alert("점검하고 안전한 항목 정리", isPresented: $controller.isShowingStartConfirmation) {
            Button("점검하고 정리 시작") {
                controller.confirmAndRun(model: model, includeSafeCleanup: true)
            }
            Button("삭제 없이 점검만") {
                controller.confirmAndRun(model: model, includeSafeCleanup: false)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("Mac 상태와 저장 공간을 점검한 뒤, 안전한 임시·캐시 항목만 자동으로 정리합니다. 개인 파일 삭제, 앱 제거, 프로젝트 정리는 자동으로 실행하지 않습니다.")
        }
        .sheet(isPresented: $controller.isShowingBundledCleanOptimizeConfirmation, onDismiss: {
            controller.launchPendingDeepCleanIfNeeded(model: model)
        }) {
            DeepCareReviewSheet(model: model, controller: controller)
        }
        .sheet(item: $controller.activeMoleSession) { session in
            MoleTerminalSheet(
                session: session,
                isAllowed: model.canRunMonitoring && model.canExecuteCleanup
            )
        }
    }

    @ViewBuilder
    private func stepRow(_ step: OneClickCareStep) -> some View {
        HStack(spacing: 6) {
            switch step.state {
            case .pending:
                Image(systemName: "circle")
                    .foregroundStyle(.secondary)
                Text(step.title)
                    .foregroundStyle(.secondary)
            case .running:
                ProgressView()
                    .controlSize(.mini)
                Text(step.title)
            case .done(let detail):
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(HTTStyle(.success))
                Text("\(step.title): \(detail)")
            case .skipped(let reason):
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
                Text("\(step.title): \(reason)")
                    .foregroundStyle(.secondary)
            case .failed(let reason):
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(HTTStyle(.warn))
                Text("\(step.title): \(reason)")
                    .foregroundStyle(HTTStyle(.warn))
            }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func reportSummary(_ report: OneClickCareReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("통합 점검 결과")
                    .font(.subheadline.bold())
                Spacer()
                if let avail = report.diskAvailableBytes {
                    Text("디스크 여유 \(DiagnosticEngine.formatBytes(UInt64(max(0, avail))))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Text("Mac 상태: \(report.macStatusLabel) · \(report.macKeyCause)")
                .font(.caption)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow {
                    Text("오래된 설치 파일")
                    Text("\(report.oldInstallerCount)개 · \(DiagnosticEngine.formatBytes(UInt64(max(0, report.oldInstallerBytes))))")
                }
                GridRow {
                    Text("중복 파일")
                    Text("\(report.duplicateGroupCount)묶음 · \(DiagnosticEngine.formatBytes(UInt64(max(0, report.duplicateWastedBytes))))")
                }
                GridRow {
                    Text("큰 파일")
                    Text("\(report.largeFileCount)개")
                }
                GridRow {
                    Text("앱 캐시")
                    Text("\(report.appCacheCount)개 · \(DiagnosticEngine.formatBytes(UInt64(max(0, report.appCacheBytes))))")
                }
                GridRow {
                    Text("남은 데이터")
                    Text("\(report.leftoverCount)개 · \(DiagnosticEngine.formatBytes(UInt64(max(0, report.leftoverBytes))))")
                }
                GridRow {
                    Text("설치된 앱")
                    Text("\(report.installedAppCount)개")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if report.fileCarePartial {
                Text("점검에서 건너뛴 항목 \(report.fileCareSkippedCount)개 · 저장 공간 점검에서 이유 확인")
                    .font(.caption2)
                    .foregroundStyle(HTTStyle(.warn))
            }

            if report.cleanupExecuted {
                if let summary = report.cleanupSummary {
                    Text("정리 결과: \(summary)")
                        .font(.caption)
                        .foregroundStyle(report.cleanupFailedCount > 0 && report.cleanedCount == 0 ? HTTStyle(.warn) : HTTStyle(.success))
                }
            } else {
                if report.estimatedSafeCount > 0 {
                    Text("안전한 정리 후보(예상): \(report.estimatedSafeCount)개 · \(DiagnosticEngine.formatBytes(report.estimatedSafeBytes))")
                        .font(.caption)
                }
                if let note = report.cleanupDisabledNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if report.moleFailedOrTimedOut || report.optimizeFailedOrTimedOut {
                Text("일부 시스템 점검이 시간 초과되었거나 완료되지 않았습니다(\(report.moleSummary) · \(report.optimizeSummary)).")
                    .font(.caption2)
                    .foregroundStyle(HTTStyle(.warn))
            } else {
                Text("시스템 점검: \(report.moleSummary) · \(report.optimizeSummary)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("다음 권장 작업")
                    .font(.caption.bold())
                Text(nextBestActionText(for: report))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if model.canExecuteCleanup {
                        Button("캐시 정리와 최적화 함께 실행") {
                            controller.requestBundledCleanAndOptimize(model: model)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(!model.canRunMonitoring || controller.isRunning || model.isCleanupBusy)
                    }

                    if report.leftoverCount > 0 || report.installedAppCount > 0 {
                        Button("추가 관리 도구 열기") {
                            isShowingAdditionalTools = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Button("개발자 진단 열기") {
                        isShowingDeveloperDiagnostics = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    private func nextBestActionText(for report: OneClickCareReport) -> String {
        if report.oldInstallerCount > 0 || report.duplicateGroupCount > 0 || report.largeFileCount > 0 {
            return "위 저장 공간 케어에서 오래된 설치 파일·중복·큰 파일을 직접 확인해 정리하세요."
        }
        if report.leftoverCount > 0 {
            return "추가 관리 도구에서 남은 앱 데이터나 앱 정리를 직접 선택할 수 있습니다."
        }
        if report.cleanupExecuted && report.cleanedCount > 0 {
            return "안전한 항목 \(report.cleanedCount)개를 정리했습니다. 추가 조치가 필요하면 아래 도구를 확인하세요."
        }
        return "현재 바로 정리가 필요한 큰 항목은 없습니다."
    }
}
