import Foundation
import Combine
import AppKit

public struct VisitHistoryItem: Identifiable, Codable, Equatable {
    public let id: UUID
    public let urlString: String
    public let title: String
    public let visitDate: Date
    public let isRedacted: Bool

    public init(id: UUID = UUID(), urlString: String, title: String, visitDate: Date = Date(), isRedacted: Bool = false) {
        self.id = id
        self.urlString = urlString
        self.title = title
        self.visitDate = visitDate
        self.isRedacted = isRedacted
    }
}

public enum VisitHistoryRetention: Equatable, Codable {
    case indefinite
    case days(Int)
}

public class VisitHistoryStore: ObservableObject {

    private struct Snapshot: Codable {
        var items: [VisitHistoryItem]
        var retention: VisitHistoryRetention
    }

    @Published public private(set) var items: [VisitHistoryItem] = []
    @Published public private(set) var retention: VisitHistoryRetention = .indefinite

    func setRetention(_ proposed: VisitHistoryRetention) {
        guard proposed != retention else { return }
        let kept = filterRetainedItems(items, retention: proposed)
        if saveProposedState(items: kept, retention: proposed) {
            items = kept
            retention = proposed
        }
    }
    @Published public var lastErrorMessage: String? = nil

    private let fileManager = FileManager.default
    private let fileURL: URL
    private var isWriteBlocked: Bool = false

    private var calendarNotificationObserver: Any?
    private var wakeNotificationObserver: Any?

    public init(fileURL: URL? = nil, directory: URL? = nil) {
        if let explicitURL = fileURL {
            self.fileURL = explicitURL
        } else if let customDir = directory {
            self.fileURL = customDir.appendingPathComponent("browser_visit_history.json")
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("HttpsDown", isDirectory: true)
            self.fileURL = dir.appendingPathComponent("browser_visit_history.json")
        }

        loadSnapshot()
        applyRetention()
        setupNotifications()
    }

    deinit {
        if let o = calendarNotificationObserver {
            NotificationCenter.default.removeObserver(o)
        }
        if let o = wakeNotificationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
    }

    private func setupNotifications() {
        calendarNotificationObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyRetention()
        }

        wakeNotificationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyRetention()
        }
    }

    public func refreshExpiry() {
        applyRetention()
    }

    public func recordVisit(urlString: String, title: String) {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme,
              !scheme.isEmpty,
              !trimmedURL.isEmpty else {
            return
        }

        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = t.isEmpty ? trimmedURL : t

        let newItem = VisitHistoryItem(
            urlString: trimmedURL,
            title: finalTitle,
            visitDate: Date(),
            isRedacted: false
        )

        var proposedItems = items
        proposedItems.insert(newItem, at: 0)
        proposedItems = filterRetainedItems(proposedItems, retention: retention)

        if saveProposedState(items: proposedItems, retention: retention) {
            self.items = proposedItems
        }
    }

    public func deleteItems(withIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let proposedItems = items.filter { !ids.contains($0.id) }
        if saveProposedState(items: proposedItems, retention: retention) {
            self.items = proposedItems
        }
    }

    public func clearAllHistory() {
        if saveProposedState(items: [], retention: retention) {
            self.items = []
        }
    }

    public func applyRetention() {
        guard case .days = retention else { return }
        let proposedItems = filterRetainedItems(items, retention: retention)
        if proposedItems.count != items.count {
            if saveProposedState(items: proposedItems, retention: retention) {
                self.items = proposedItems
            }
        }
    }

    private func filterRetainedItems(_ sourceItems: [VisitHistoryItem], retention: VisitHistoryRetention) -> [VisitHistoryItem] {
        guard case .days(let days) = retention, days > 0 else {
            return sourceItems
        }

        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        guard let cutoffDate = calendar.date(byAdding: .day, value: 1 - days, to: startOfToday) else {
            return sourceItems
        }

        return sourceItems.filter { $0.visitDate >= cutoffDate }
    }

    @discardableResult
    private func saveProposedState(items: [VisitHistoryItem], retention: VisitHistoryRetention) -> Bool {
        if isWriteBlocked {
            return false
        }

        do {
            try ensureDirectoryExists(for: fileURL)
            let snapshot = Snapshot(items: items, retention: retention)
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
            self.lastErrorMessage = nil
            return true
        } catch {
            self.lastErrorMessage = "방문 기록 저장에 실패했습니다: \(error.localizedDescription)"
            return false
        }
    }

    private func loadSnapshot() {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            // Missing file is created on demand when writing
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            self.items = snapshot.items
            self.retention = snapshot.retention
            self.lastErrorMessage = nil
            self.isWriteBlocked = false
        } catch {
            // Loading existing file failed: block subsequent writes to prevent overwriting/data loss
            self.isWriteBlocked = true
            self.lastErrorMessage = "기존 방문 기록 파일을 불러오지 못했습니다. 데이터 손실 방지를 위해 쓰기가 차단되었습니다: \(error.localizedDescription)"
        }
    }

    private func ensureDirectoryExists(for fileURL: URL) throws {
        let dir = fileURL.deletingLastPathComponent()
        if !fileManager.fileExists(atPath: dir.path) {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
    }
}
