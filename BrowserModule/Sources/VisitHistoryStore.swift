import Foundation
import Combine
import AppKit

public struct VisitHistoryItem: Identifiable, Codable, Equatable {
    public let id: UUID
    public let urlString: String
    public fileprivate(set) var title: String
    // Keep JPEGs out of the JSON rewritten on each visit.
    fileprivate var previewURL: URL?
    /// 같은 상품ID 기록의 사진을 빌려 쓰는 읽기 전용 경로 (저장하지 않음, 목록 변경 시 재계산).
    fileprivate var inheritedPreviewURL: URL?
    /// 대표사진이 아닌 방문 화면 축소본이면 true (다른 기록에 빌려주지 않음).
    fileprivate var previewIsFallback: Bool?
    /// 같은 파일을 덮어써도 UI가 다시 읽도록 하는 갱신 번호.
    fileprivate var previewRevision: Int = 0
    private enum CodingKeys: String, CodingKey { case id, urlString, title, visitDate, isRedacted, previewIsFallback }
    var thumbnailData: Data? {
        guard !isRedacted, let url = previewURL ?? inheritedPreviewURL else { return nil }
        return try? Data(contentsOf: url)
    }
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

/// 사이드바 "방문 기록" 우클릭 즉시 전체 삭제 설정 (기본 켜짐).
public enum VisitHistoryInstantClear {
    public static let defaultsKey = "hantool.visitHistory.rightClickInstantClear"
    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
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
            setItems(kept)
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

    private var previewDirectory: URL {
        fileURL.deletingPathExtension().appendingPathExtension("previews")
    }

    private func previewURL(for id: UUID) -> URL {
        previewDirectory.appendingPathComponent(id.uuidString + ".jpg")
    }

    /// 알리/쿠팡 상품 페이지만 "사이트:상품ID" 키를 만든다. 그 외는 nil (사이트 혼동 금지).
    private static func productKey(_ urlString: String) -> String? {
        guard let u = URL(string: urlString), u.scheme?.lowercased() == "https",
              let host = u.host?.lowercased() else { return nil }
        func id(_ pattern: String) -> String? {
            guard let r = u.path.range(of: pattern, options: .regularExpression) else { return nil }
            return u.path[r].split(whereSeparator: { !$0.isNumber }).first.map(String.init)
        }
        if host == "aliexpress.com" || host.hasSuffix(".aliexpress.com") {
            return id(#"^/item/\d+\.html$"#).map { "ali:" + $0 }
        }
        if host == "coupang.com" || host.hasSuffix(".coupang.com") {
            return id(#"^/vp/products/\d+/?$"#).map { "coupang:" + $0 }
        }
        return nil
    }

    /// 목록이 바뀔 때마다 한 번(O(n)) 계산한다. 사진 없는 상품 기록은 같은 키의 가장 최근 실제 대표사진을 빌린다.
    /// 가림 기록과 화면 축소본은 출처가 될 수 없고, 삭제된 기록은 목록에 없으므로 자동으로 제외된다.
    private func setItems(_ newItems: [VisitHistoryItem]) {
        var source: [String: URL] = [:]
        for item in newItems where !item.isRedacted && item.previewIsFallback != true {
            // 사진 경로가 있는 기록만 키를 파싱한다.
            if let url = item.previewURL, let key = Self.productKey(item.urlString), source[key] == nil {
                source[key] = url
            }
        }
        items = newItems.map { item in
            var r = item
            r.inheritedPreviewURL = nil
            if !source.isEmpty, !r.isRedacted, r.previewURL == nil, let key = Self.productKey(r.urlString) {
                r.inheritedPreviewURL = source[key]
            }
            return r
        }
    }

    func finishVisit(id: UUID, url: URL, title: String?, jpeg: Data?, isFallback: Bool = false) {
        guard !isWriteBlocked, let index = items.firstIndex(where: { $0.id == id }),
              !items[index].isRedacted, items[index].urlString == url.absoluteString else { return }
        // A record past its retention period must not gain new data (it is removed by the next retention pass).
        guard !filterRetainedItems([items[index]], retention: retention).isEmpty else {
            applyRetention()
            return
        }
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty, title != items[index].title {
            var proposed = items
            proposed[index].title = title
            if saveProposedState(items: proposed, retention: retention) { setItems(proposed) }
        }
        guard let jpeg, let idx = items.firstIndex(where: { $0.id == id }) else { return }
        // 이미 실제 대표사진이 있으면 화면 축소본으로 덮어쓰지 않는다.
        if isFallback, items[idx].previewURL != nil, items[idx].previewIsFallback != true { return }
        // 화면 축소본이면 구분값을 먼저 저장한다. 저장 실패 시 JPEG를 쓰지 않는다(재실행 후 대표사진으로 오인 방지).
        var current = items
        if isFallback, current[idx].previewIsFallback != true {
            current[idx].previewIsFallback = true
            guard saveProposedState(items: current, retention: retention) else { return }
            setItems(current)
        }
        do {
            // 미리보기 폴더/파일이 링크 등이면 따라가지 않고 중단한다.
            switch entryState(previewDirectory) {
            case .directory: break
            case .missing:
                try fileManager.createDirectory(at: previewDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
                guard entryState(previewDirectory) == .directory else { throw CocoaError(.fileWriteUnknown) }
            default: throw CocoaError(.fileWriteUnknown)
            }
            let destination = previewURL(for: id)
            let destinationState = entryState(destination)
            guard destinationState == .missing || destinationState == .regular else { throw CocoaError(.fileWriteUnknown) }
            try jpeg.write(to: destination, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            guard let now = items.firstIndex(where: { $0.id == id }) else { return }
            var proposed = items
            proposed[now].previewURL = destination
            proposed[now].previewRevision += 1
            // 대표사진으로 업그레이드: 이미지를 쓴 뒤에 구분값을 바꾼다. 저장 실패 시 안전하게 fallback 유지.
            if !isFallback, proposed[now].previewIsFallback == true {
                var upgraded = proposed
                upgraded[now].previewIsFallback = nil
                if saveProposedState(items: upgraded, retention: retention) { proposed = upgraded }
            }
            setItems(proposed)
        } catch {
            lastErrorMessage = "방문 기록 미리보기를 저장하지 못했습니다."
        }
    }

    @discardableResult
    public func recordVisit(urlString: String, title: String) -> UUID? {
        let trimmedURL = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL),
              let scheme = url.scheme,
              !scheme.isEmpty,
              !trimmedURL.isEmpty else {
            return nil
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
            setItems(proposedItems)
            return newItem.id
        }
        return nil
    }

    public func deleteItems(withIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let proposedItems = items.filter { !ids.contains($0.id) }
        if saveProposedState(items: proposedItems, retention: retention) {
            setItems(proposedItems)
        }
    }

    @discardableResult
    public func clearAllHistory(silently: Bool = false) -> Bool {
        guard saveProposedState(items: [], retention: retention) else {
            if silently { lastErrorMessage = nil }
            return false
        }
        setItems([])
        guard silently else { return true }
        lastErrorMessage = nil
        // 기록은 이미 비워졌다. 남은 본인 미리보기(UUID.jpg 일반 파일)만 재시도 삭제한다.
        return purgeOwnPreviewLeftovers()
    }

    private enum EntryState { case missing, directory, regular, other, failed }

    /// 링크를 따라가지 않고(lstat) 항목 종류를 조회한다. 실제 "없음"(ENOENT)만 .missing, 그 외 조회 오류는 .failed.
    private func entryState(_ url: URL) -> EntryState {
        var st = stat()
        if lstat(url.path, &st) != 0 { return errno == ENOENT ? .missing : .failed }
        switch st.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .regular
        default: return .other
        }
    }

    /// 미리보기 폴더가 (링크가 아닌) 실제 폴더이거나 없을 때만 true.
    private func previewDirectoryIsSafeOrMissing() -> Bool {
        let state = entryState(previewDirectory)
        return state == .missing || state == .directory
    }

    /// `<UUID>.jpg` 일반 파일 하나만 삭제한다. 실제로 없으면 성공, 조회/삭제 오류나 안전하지 않은 상위 폴더는 false.
    /// 파일 링크·디렉터리 등 일반 파일이 아닌 항목은 삭제하지 않고 건너뛴다(재귀 삭제 없음).
    private func removeOwnPreview(id: UUID) -> Bool {
        switch entryState(previewDirectory) {
        case .missing: return true
        case .directory: break
        default: return false
        }
        let url = previewURL(for: id)
        switch entryState(url) {
        case .missing, .other, .directory: return true
        case .failed: return false
        case .regular:
            do { try fileManager.removeItem(at: url); return true } catch { return false }
        }
    }

    /// previewDirectory 안의 `<UUID>.jpg` 일반 파일만 삭제한다. 심볼릭 링크/타 파일/경로는 따르지 않는다.
    private func purgeOwnPreviewLeftovers() -> Bool {
        switch entryState(previewDirectory) {
        case .missing: return true
        case .directory: break
        default: return false
        }
        guard let names = try? fileManager.contentsOfDirectory(atPath: previewDirectory.path) else { return false }
        var ok = true
        for name in names where name.hasSuffix(".jpg") {
            guard let id = UUID(uuidString: String(name.dropLast(4))), id.uuidString + ".jpg" == name else { continue }
            if !removeOwnPreview(id: id) { ok = false }
        }
        return ok
    }

    public func applyRetention() {
        guard case .days = retention else { return }
        let proposedItems = filterRetainedItems(items, retention: retention)
        if proposedItems.count != items.count {
            if saveProposedState(items: proposedItems, retention: retention) {
                setItems(proposedItems)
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
            var previewFailed = false
            if !self.items.isEmpty {
                let kept = Set(items.map(\.id))
                for old in self.items where !kept.contains(old.id) {
                    if !removeOwnPreview(id: old.id) { previewFailed = true }
                }
            }
            if previewFailed {
                lastErrorMessage = "일부 미리보기를 지우지 못했습니다."
            }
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
            // 미리보기 폴더가 링크 등 안전하지 않으면 읽지 않는다.
            let previews: Set<String> = entryState(previewDirectory) == .directory
                ? Set((try? fileManager.contentsOfDirectory(atPath: previewDirectory.path)) ?? []) : []
            let unsafePreviewDir = !previewDirectoryIsSafeOrMissing()
            setItems(snapshot.items.map { item in
                var result = item
                if !item.isRedacted, previews.contains(item.id.uuidString + ".jpg"),
                   entryState(previewURL(for: item.id)) == .regular {
                    result.previewURL = previewURL(for: item.id)
                }
                return result
            })
            self.retention = snapshot.retention
            self.lastErrorMessage = nil
            // Recover interrupted deletions only after decoding the history successfully.
            let retained = Set(items.filter { !$0.isRedacted }.map { $0.id })
            for name in previews where name.hasSuffix(".jpg") {
                guard let id = UUID(uuidString: String(name.dropLast(4))),
                      !retained.contains(id) else { continue }
                if !removeOwnPreview(id: id) { lastErrorMessage = "일부 미리보기를 지우지 못했습니다." }
            }
            if unsafePreviewDir { lastErrorMessage = "일부 미리보기를 지우지 못했습니다." }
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
