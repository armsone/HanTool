import CryptoKit
import Foundation
import SwiftUI
import UserNotifications

@MainActor
final class AutomaticDeepCareController: ObservableObject {
    private enum Keys {
        static let lastRunAt = "HTT.BTN.autoDeepCare.lastRunAt"
        static let pendingReview = "HTT.BTN.autoDeepCare.pendingReview"
        static let lastOutcome = "HTT.BTN.autoDeepCare.lastOutcome"
        static let didPromptNotifications = "HTT.BTN.autoDeepCare.didPromptNotifications"
    }

    private static let currentClassificationVersion = 3

    private struct PendingReviewRecord: Codable, Equatable {
        let count: Int
        let totalBytes: Int64
        let fingerprints: [String]
        let acknowledgedFingerprints: [String]
        let updatedAt: Date
        let classificationVersion: Int?
    }

    @Published private(set) var isRunning = false
    @Published private(set) var lastRunAt: Date?
    @Published private(set) var lastOutcomeSummary: String?
    @Published private(set) var pendingReviewCount: Int = 0
    @Published private(set) var pendingReviewBytes: Int64 = 0
    @Published private(set) var hasUnacknowledgedAlert = false
    @Published var isShowingPendingReview = false

    private let defaults: UserDefaults
    private var activeTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(defaults: UserDefaults = BTNPreferences.resolveHTTDefaults() ?? .standard) {
        self.defaults = defaults
        self.lastRunAt = defaults.object(forKey: Keys.lastRunAt) as? Date
        self.lastOutcomeSummary = defaults.string(forKey: Keys.lastOutcome)
        if let record = loadPendingRecord() {
            self.pendingReviewCount = record.count
            self.pendingReviewBytes = record.totalBytes
            let unacked = Set(record.fingerprints).subtracting(record.acknowledgedFingerprints)
            self.hasUnacknowledgedAlert = !unacked.isEmpty && record.count > 0
            if record.classificationVersion != Self.currentClassificationVersion {
                // Clear in-memory lastRunAt so FileCareController triggers one gate-checked sweep when enabled, without scanning on startup if disabled.
                self.lastRunAt = nil
            }
        }
    }

    func cancel() {
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        isRunning = false
    }

    func acknowledgePendingReview() {
        hasUnacknowledgedAlert = false
        guard let record = loadPendingRecord() else { return }
        let updated = PendingReviewRecord(
            count: record.count,
            totalBytes: record.totalBytes,
            fingerprints: record.fingerprints,
            acknowledgedFingerprints: Array(Set(record.acknowledgedFingerprints).union(record.fingerprints)).sorted(),
            updatedAt: Date(),
            classificationVersion: record.classificationVersion
        )
        savePendingRecord(updated)
    }

    func runSweepIfEligible(model: MonitorViewModel) {
        guard !isRunning,
              !isShowingPendingReview,
              model.canRunMonitoring,
              model.canExecuteCleanup,
              model.fileCare.isAutoScanEnabled,
              model.fileCare.isAutoSafeCleanupEnabled,
              !model.isCleanupBusy,
              !model.isClearingDerivedData,
              !model.isShowingCleanupConfirmation,
              !model.oneClickCare.isRunning,
              !model.oneClickCare.isShowingStartConfirmation,
              !model.oneClickCare.isShowingBundledCleanOptimizeConfirmation,
              model.oneClickCare.activeMoleSession == nil,
              model.evaluateConflictBeforeWork?() != true else {
            return
        }

        generation &+= 1
        let currentGeneration = generation
        isRunning = true

        activeTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let scanResult = DeepCareScanner.scan()
            if Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.isRunning = false
                    self.activeTask = nil
                }
                return
            }

            let canProceedAfterScan = await MainActor.run {
                self.generation == currentGeneration
                    && !self.isShowingPendingReview
                    && model.canRunMonitoring
                    && model.canExecuteCleanup
                    && model.fileCare.isAutoScanEnabled
                    && model.fileCare.isAutoSafeCleanupEnabled
                    && !model.isCleanupBusy
                    && !model.isClearingDerivedData
                    && !model.isShowingCleanupConfirmation
                    && !model.oneClickCare.isRunning
                    && !model.oneClickCare.isShowingStartConfirmation
                    && !model.oneClickCare.isShowingBundledCleanOptimizeConfirmation
                    && model.oneClickCare.activeMoleSession == nil
            }
            guard canProceedAfterScan else {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.isRunning = false
                    self.activeTask = nil
                }
                return
            }

            if let errorMessage = scanResult.errorMessage {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.isRunning = false
                    self.activeTask = nil
                    let now = Date()
                    self.lastRunAt = now
                    self.defaults.set(now, forKey: Keys.lastRunAt)
                    self.lastOutcomeSummary = "최근 자동 관리 실패 · \(errorMessage)"
                    self.defaults.set(self.lastOutcomeSummary, forKey: Keys.lastOutcome)
                }
                return
            }

            let safeItems = scanResult.candidates.filter { $0.isSelectable && $0.proof.isConfirmedSafe }
            var trashSummary: DeepCareTrashSummary?
            if !safeItems.isEmpty {
                trashSummary = await DeepCareScanner.trashSelected(safeItems) {
                    await MainActor.run {
                        self.generation == currentGeneration
                            && !self.isShowingPendingReview
                            && model.canRunMonitoring
                            && model.canExecuteCleanup
                            && model.fileCare.isAutoScanEnabled
                            && model.fileCare.isAutoSafeCleanupEnabled
                            && !model.isCleanupBusy
                            && !model.isClearingDerivedData
                            && !model.isShowingCleanupConfirmation
                            && !model.oneClickCare.isRunning
                            && !model.oneClickCare.isShowingStartConfirmation
                            && !model.oneClickCare.isShowingBundledCleanOptimizeConfirmation
                            && model.oneClickCare.activeMoleSession == nil
                    }
                }
            }

            if Task.isCancelled {
                await MainActor.run { [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.isRunning = false
                    self.activeTask = nil
                }
                return
            }

            let ambiguousItems: [(fingerprint: String, appName: String, categories: [String], sizeBytes: Int64)] = scanResult.candidates.compactMap { candidate in
                guard candidate.isSelectable,
                      case .personalContentPrompt(let appName, _, let evidence) = candidate.proof else {
                    return nil
                }
                return (
                    fingerprint: Self.fingerprint(for: candidate),
                    appName: appName,
                    categories: evidence.categories,
                    sizeBytes: candidate.sizeBytes
                )
            }
            let fingerprints = ambiguousItems.map(\.fingerprint).sorted()
            let totalAmbiguousBytes = ambiguousItems.reduce(Int64(0)) { $0 + $1.sizeBytes }
            let movedCount = trashSummary?.movedCount ?? 0

            await MainActor.run { [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                self.isRunning = false
                self.activeTask = nil

                let now = Date()
                self.lastRunAt = now
                self.defaults.set(now, forKey: Keys.lastRunAt)

                self.updatePendingReview(
                    count: ambiguousItems.count,
                    totalBytes: totalAmbiguousBytes,
                    fingerprints: fingerprints,
                    items: ambiguousItems.map { (fingerprint: $0.fingerprint, appName: $0.appName, categories: $0.categories) }
                )

                if ambiguousItems.isEmpty {
                    self.lastOutcomeSummary = movedCount > 0
                        ? "최근 자동 관리 완료 · 안전 항목 \(movedCount)개 정리"
                        : "최근 자동 관리 완료 · 확인할 항목 없음"
                } else {
                    self.lastOutcomeSummary = "최근 자동 관리 완료 · 직접 확인 필요 \(ambiguousItems.count)개"
                }
                self.defaults.set(self.lastOutcomeSummary, forKey: Keys.lastOutcome)
            }
        }
    }

    private func updatePendingReview(
        count: Int,
        totalBytes: Int64,
        fingerprints: [String],
        items: [(fingerprint: String, appName: String, categories: [String])]
    ) {
        if count == 0 || fingerprints.isEmpty {
            pendingReviewCount = 0
            pendingReviewBytes = 0
            hasUnacknowledgedAlert = false
            defaults.removeObject(forKey: Keys.pendingReview)
            return
        }

        let previous = loadPendingRecord()
        let known = Set(previous?.fingerprints ?? []).union(previous?.acknowledgedFingerprints ?? [])
        let currentSet = Set(fingerprints)
        let newlyDiscovered = currentSet.subtracting(known)

        // Retain acknowledgements only for items still present so resolved items don't accumulate.
        let retainedAck = Set(previous?.acknowledgedFingerprints ?? []).intersection(currentSet)

        let record = PendingReviewRecord(
            count: count,
            totalBytes: totalBytes,
            fingerprints: fingerprints,
            acknowledgedFingerprints: Array(retainedAck).sorted(),
            updatedAt: Date(),
            classificationVersion: Self.currentClassificationVersion
        )
        savePendingRecord(record)

        pendingReviewCount = count
        pendingReviewBytes = totalBytes
        hasUnacknowledgedAlert = !currentSet.subtracting(retainedAck).isEmpty

        if !newlyDiscovered.isEmpty {
            var newAppNames: [String] = []
            var newCategories: [String] = []
            for item in items where newlyDiscovered.contains(item.fingerprint) {
                if !newAppNames.contains(item.appName) {
                    newAppNames.append(item.appName)
                }
                for category in item.categories where !newCategories.contains(category) {
                    newCategories.append(category)
                }
            }
            notifyNewAmbiguousItems(appNames: newAppNames, categories: newCategories)
        }
    }

    private func notifyNewAmbiguousItems(appNames: [String], categories: [String]) {
        guard let firstApp = appNames.first else { return }
        let categoryText = categories.isEmpty ? "개인 자료" : categories.joined(separator: "·")
        let title: String
        let body: String
        if appNames.count == 1 {
            title = "\(firstApp) 남은 자료 확인 필요"
            body = "\(categoryText)가 남아 있습니다. 한툴에서 그대로 둘지 휴지통으로 옮길지 선택해 주세요."
        } else {
            title = "앱 \(appNames.count)개의 남은 자료 확인 필요"
            body = "\(firstApp) 외 \(appNames.count - 1)개 앱에 \(categoryText)가 남아 있습니다. 한툴에서 그대로 둘지 휴지통으로 옮길지 선택해 주세요."
        }
        let center = UNUserNotificationCenter.current()
        let deliver = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "HTT.BTN.autoDeepCare.pendingReview",
                content: content,
                trigger: nil
            )
            center.add(request, withCompletionHandler: nil)
        }
        center.getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            if status == .authorized || status == .provisional {
                deliver()
                return
            }
            guard status == .notDetermined else {
                // Denied or restricted: stored in-app fallback (PendingReviewRecord + hasUnacknowledgedAlert) is already persisted.
                return
            }
            Task { @MainActor [weak self] in
                guard let self, !self.defaults.bool(forKey: Keys.didPromptNotifications) else { return }
                self.defaults.set(true, forKey: Keys.didPromptNotifications)
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted {
                        deliver()
                    }
                }
            }
        }
    }

    private func loadPendingRecord() -> PendingReviewRecord? {
        guard let data = defaults.data(forKey: Keys.pendingReview) else { return nil }
        return try? JSONDecoder().decode(PendingReviewRecord.self, from: data)
    }

    private func savePendingRecord(_ record: PendingReviewRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Keys.pendingReview)
    }

    nonisolated private static func fingerprint(for candidate: DeepCareCandidate) -> String {
        let raw = "\(candidate.category.rawValue)|\(candidate.path)|\(candidate.sizeBytes)|\(candidate.dev)|\(candidate.ino)|\(candidate.mtimeSec)|\(candidate.mtimeNsec)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
