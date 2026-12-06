import Foundation
import CryptoKit

/// 계정 하나가 계속 반영하기로 한 분류의 기록(전용 '라운지 공유 분류' 또는 올린 내 분류). 이 Mac 에만 저장하며 계정 동기화 대상이 아니다.
struct LoungeShelfBinding: Codable, Equatable {
    /// 사용자가 이 Mac 에서 공개하겠다고 한 즐겨찾기. 주소가 바뀌면 승인도 함께 사라진다.
    struct Approval: Codable, Equatable {
        var id: UUID
        var url: String
    }
    var account: String
    var accountName: String
    var categoryID: UUID
    var shareID: String
    var approved: [Approval]
    /// 서버에 마지막으로 반영한 내용의 지문. nil = 지금 공개한 것이 없음.
    var published: String?
    /// 묶음에 붙이는 추천 이유(선택).
    var note: String?
    /// 라운지의 7일 공유 기간이 끝났다. 사용자가 직접 다시 올릴 때까지 자동으로 보내지 않는다.
    var expired: Bool?
}

struct LoungeShelfStatus {
    var binding: LoungeShelfBinding
    /// nil = 분류가 삭제됨.
    var categoryName: String?
    /// 공개 대상(승인했고 공개 주소, 최대 9개).
    var shared: [BookmarkItem]
    /// 승인했지만 9개 한도를 넘어 순서가 오면 공개될 항목.
    var overflow: [BookmarkItem]
    /// 분류에는 있지만 이 Mac 에서 공개를 승인하지 않은 항목(동기화·가져오기로 들어온 것 등).
    var waiting: [BookmarkItem]
    /// 내부망 주소 등 공개할 수 없는 항목 수.
    var blocked: Int
    /// 서버에 반영해야 할 변경이 남음.
    var pending: Bool
}

enum LoungeShelfPlan: Equatable {
    case publish(shareID: String, body: Data, signature: String)
    case unpublish(shareID: String)
    /// 다른 곳(다른 기기 등)에서 공유를 해제했다. 다시 올리지 않는다.
    case removedElsewhere(shareID: String)
    /// 공유 기간(7일)이 끝나 내려갔다. 자동으로 다시 올리지 않는다.
    case expired(shareID: String)
}

/// 승인한 구성원만 공개한다. 이름이 같거나 비슷하다는 이유로, 또는 같은 주소가 있다는 이유로 분류를 연결하지 않는다.
/// 전용 분류는 계정마다 새로 만든 분류(새 UUID)와만 묶고, 그 밖의 분류는 사용자가 올리기를 확인한 것만 식별자로 묶는다.
@MainActor
final class LoungeShelf {
    private struct File: Codable {
        var version = 1
        /// 계정마다 하나인 전용 분류.
        var bindings: [LoungeShelfBinding]
        /// '내 분류 올리기'로 올려 계속 반영하는 분류. 1.40.0 은 이 항목을 몰라, 되돌리면 그 공유는 올린 그대로 남는다.
        var links: [LoungeShelfBinding]?
        /// 다른 회원의 모음을 담은 분류(모음 ref → 내 분류). 연결이 아니라 같은 모음을 두 번 담지 않기 위한 기록.
        var copies: [String: UUID]?
    }
    private static let maxFileBytes = 512 * 1024

    private let fileURL: URL
    private let preferences: BrowserPreferences
    private(set) var bindings: [LoungeShelfBinding] = []
    private(set) var links: [LoungeShelfBinding] = []
    private var copies: [String: UUID] = [:]

    private var all: [LoungeShelfBinding] { bindings + links }
    var isEmpty: Bool { bindings.isEmpty && links.isEmpty }
    var boundCategoryIDs: Set<UUID> { Set(all.map(\.categoryID)) }

    init(directory: URL, preferences: BrowserPreferences) {
        self.fileURL = directory.appendingPathComponent("shelf.json")
        self.preferences = preferences
        load()
    }

    func binding(account: String) -> LoungeShelfBinding? { bindings.first { $0.account == account } }

    /// 기간이 끝난 '내 분류 올리기' 연결은 제외한다(분류에서 다시 올릴 수 있다). 전용 분류는 늘 포함한다.
    func binding(categoryID: UUID?) -> LoungeShelfBinding? {
        guard let categoryID else { return nil }
        return (bindings + links.filter { $0.expired != true }).first { $0.categoryID == categoryID }
    }

    func binding(account: String, shareID: String) -> LoungeShelfBinding? {
        all.first { $0.account == account && $0.shareID == shareID }
    }

    private func isLink(_ binding: LoungeShelfBinding) -> Bool {
        links.contains { $0.account == binding.account && $0.shareID == binding.shareID }
    }

    private var preferencesReadable: Bool { preferences.syncHealth != .damaged }

    private func categoryName(_ id: UUID) -> String? { preferences.categories.first { $0.id == id }?.name }

    /// 계정 전용 분류를 만든다. 이미 있으면 그대로 돌려준다.
    func create(account: LoungeAccount) -> LoungeShelfBinding? {
        guard preferencesReadable else { return nil }
        let existing = binding(account: account.key)
        if let existing, categoryName(existing.categoryID) != nil { return existing }
        let base = String("라운지 · \(account.name)".prefix(BrowserPreferences.maxCategoryNameLength - 4))
        var name = BrowserPreferences.sanitizeCategoryName(base)
        var number = 2
        while preferences.categories.contains(where: { $0.name == name }), number < 100 {
            name = BrowserPreferences.sanitizeCategoryName("\(base) \(number)")
            number += 1
        }
        guard let category = preferences.addCategory(name: name) else { return nil }
        let next = LoungeShelfBinding(account: account.key, accountName: account.name, categoryID: category.id,
                                      shareID: existing?.shareID ?? UUID().uuidString.lowercased(), approved: [],
                                      published: existing?.published, note: existing?.note, expired: existing?.expired)
        guard save(bindings: bindings.filter { $0.account != account.key } + [next]) else { return nil }
        return next
    }

    /// 사용자가 '내 분류 올리기'를 확인해 올린 분류를 계속 반영한다. 올릴 때 보여 준 항목만 승인한다.
    @discardableResult
    func link(account: LoungeAccount, categoryID: UUID, shareID: String,
              approved: [LoungeShelfBinding.Approval], note: String) -> Bool {
        guard preferencesReadable, categoryName(categoryID) != nil else { return false }
        let next = LoungeShelfBinding(account: account.key, accountName: account.name, categoryID: categoryID,
                                      shareID: shareID, approved: approved, published: nil, note: note.isEmpty ? nil : note)
        return save(links: links.filter { !($0.account == account.key && $0.shareID == shareID) } + [next])
    }

    /// 담아 둔 분류가 아직 있으면 그 식별자.
    func copiedCategory(ref: String) -> UUID? {
        copies[ref].flatMap { categoryName($0) == nil ? nil : $0 }
    }

    @discardableResult
    func recordCopy(ref: String, categoryID: UUID) -> Bool {
        var next = copies.filter { categoryName($0.value) != nil }
        next[ref] = categoryID
        return save(copies: next)
    }

    /// 호출자는 지금 로그인한 계정이 `account` 임을 확인한 뒤에만 부른다.
    @discardableResult
    func approve(account: String, bookmarkID: UUID) -> Bool {
        guard preferencesReadable, let item = preferences.bookmarks.first(where: { $0.id == bookmarkID }),
              var next = all.first(where: { $0.account == account && $0.categoryID == item.categoryID }),
              LoungeLinkPolicy.publicURL(item.url) != nil else { return false }
        next.approved.removeAll { $0.id == bookmarkID }
        next.approved.append(.init(id: bookmarkID, url: item.url))
        return replace(next)
    }

    /// 사용자가 이 Mac 에서 직접 옮기거나 고친 즐겨찾기. 공개 승인이 필요하면 해당 기록들을 돌려준다.
    func userPlaced(before: BookmarkItem?, after: BookmarkItem) -> [LoungeShelfBinding] {
        if let before, before.categoryID != after.categoryID {
            for var old in all where old.categoryID == before.categoryID {
                old.approved.removeAll { $0.id == after.id }
                _ = replace(old)
            }
        }
        let targets = all.filter { $0.categoryID == after.categoryID }
        if before == nil || before?.categoryID != after.categoryID { return targets }
        // 공개 중인 항목의 주소를 직접 고친 경우에는 승인을 새 주소로 옮긴다.
        if let before, before.url != after.url, LoungeLinkPolicy.publicURL(after.url) != nil {
            for var target in targets {
                guard let index = target.approved.firstIndex(where: { $0.id == after.id && $0.url == before.url }) else { continue }
                target.approved[index].url = after.url
                _ = replace(target)
            }
        }
        return []
    }

    /// 분류에서 빠졌거나 주소가 바뀐 승인을 지운다(공개 범위를 줄이기만 한다).
    func prune() {
        guard preferencesReadable else { return }
        func narrowed(_ list: [LoungeShelfBinding]) -> [LoungeShelfBinding] {
            list.map { binding in
                var copy = binding
                copy.approved = binding.approved.filter { approval in
                    preferences.bookmarks.contains { $0.id == approval.id && $0.categoryID == binding.categoryID && $0.url == approval.url }
                }
                return copy
            }
        }
        let nextBindings = narrowed(bindings), nextLinks = narrowed(links)
        if nextBindings != bindings || nextLinks != links { _ = save(bindings: nextBindings, links: nextLinks) }
    }

    private func members(_ binding: LoungeShelfBinding) -> [BookmarkItem] {
        guard categoryName(binding.categoryID) != nil else { return [] }
        return Array(preferences.bookmarks.filter { item in
            item.categoryID == binding.categoryID && LoungeLinkPolicy.publicURL(item.url) != nil
                && binding.approved.contains { $0.id == item.id && $0.url == item.url }
        }.prefix(LoungeLinkPolicy.maxLinksPerShare))
    }

    private func content(_ binding: LoungeShelfBinding) -> (title: String, links: [LoungeLink], signature: String)? {
        let items = members(binding)
        guard !items.isEmpty, let name = categoryName(binding.categoryID) else { return nil }
        let title = LoungeLinkPolicy.cleanTitle(name, fallback: "라운지 공유", limit: LoungeLinkPolicy.maxShareTitle)
        let links = items.map { LoungeLink(title: LoungeLinkPolicy.cleanTitle($0.title, fallback: $0.host), url: $0.url) }
        let source = ([title, binding.note ?? ""] + links.flatMap { [$0.title, $0.url] }).joined(separator: "\u{0}")
        let signature = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        return (title, links, signature)
    }

    private func isPending(_ binding: LoungeShelfBinding) -> Bool { content(binding)?.signature != binding.published }

    var needsSync: Bool { preferencesReadable && all.contains { $0.expired != true && isPending($0) } }

    private func status(_ binding: LoungeShelfBinding) -> LoungeShelfStatus {
        let name = categoryName(binding.categoryID)
        let items = name == nil ? [] : preferences.bookmarks.filter { $0.categoryID == binding.categoryID }
        let shared = members(binding)
        let sharedIDs = Set(shared.map(\.id))
        let publishable = items.filter { LoungeLinkPolicy.publicURL($0.url) != nil }
        let approved = publishable.filter { item in
            !sharedIDs.contains(item.id) && binding.approved.contains { $0.id == item.id && $0.url == item.url }
        }
        let unapproved = publishable.filter { item in
            !sharedIDs.contains(item.id) && !binding.approved.contains { $0.id == item.id && $0.url == item.url }
        }
        return LoungeShelfStatus(binding: binding, categoryName: name, shared: shared,
                                 overflow: approved,
                                 waiting: unapproved,
                                 blocked: items.count - publishable.count,
                                 pending: binding.expired != true && isPending(binding))
    }

    /// 전용 분류의 상태.
    func status(account: String) -> LoungeShelfStatus? { binding(account: account).map(status) }

    /// 계속 반영하는 내 분류의 상태.
    func linkStatus(account: String, shareID: String) -> LoungeShelfStatus? {
        links.first { $0.account == account && $0.shareID == shareID }.map(status)
    }

    /// 기간이 끝난 '내 분류 올리기' 연결(다시 올리기 안내용).
    func expiredLinks(account: String) -> [LoungeShelfStatus] {
        links.filter { $0.account == account && $0.expired == true && categoryName($0.categoryID) != nil }.map(status)
    }

    /// `serverShareIDs`: 지금 로그인한 `account` 의 서버 공유 식별자. `expiredShareIDs`: 기간이 끝난 식별자.
    func plans(account: String, serverShareIDs: Set<String>, expiredShareIDs: Set<String> = []) -> [LoungeShelfPlan] {
        guard preferencesReadable else { return [] }
        prune()
        return all.filter { $0.account == account }.compactMap {
            plan($0, onServer: serverShareIDs.contains($0.shareID), ended: expiredShareIDs.contains($0.shareID))
        }
    }

    private func plan(_ original: LoungeShelfBinding, onServer: Bool, ended: Bool) -> LoungeShelfPlan? {
        var binding = original
        if binding.expired == true {
            if categoryName(binding.categoryID) == nil { remove(binding); return nil }
            // 주인이 직접 다시 올려 서버에 살아 있을 때만 평소 반영을 잇는다.
            guard onServer else { return nil }
            binding.expired = nil
            _ = replace(binding)
        } else if ended && !onServer {
            return .expired(shareID: binding.shareID)
        }
        guard let content = content(binding) else {
            if onServer { return .unpublish(shareID: binding.shareID) }
            if isLink(binding) {
                remove(binding)
            } else if categoryName(binding.categoryID) == nil {
                remove(binding)
            } else if binding.published != nil {
                binding.published = nil
                _ = replace(binding)
            }
            return nil
        }
        if binding.published != nil && !onServer { return .removedElsewhere(shareID: binding.shareID) }
        if content.signature == binding.published && onServer { return nil }
        guard let body = payload(binding, content.title, content.links, renew: false) else { return nil }
        return .publish(shareID: binding.shareID, body: body, signature: content.signature)
    }

    /// 사용자가 '다시 공유'를 누른 경우에만 보내는 본문. `renew` 가 있어야 서버가 새 7일로 시작한다.
    func renewal(account: String, shareID: String) -> (body: Data, signature: String)? {
        guard preferencesReadable, let binding = binding(account: account, shareID: shareID),
              let content = content(binding), let body = payload(binding, content.title, content.links, renew: true) else { return nil }
        return (body, content.signature)
    }

    private func payload(_ binding: LoungeShelfBinding, _ title: String, _ links: [LoungeLink], renew: Bool) -> Data? {
        let items = links.map { ["title": $0.title, "url": $0.url] }
        var payload: [String: Any] = ["id": binding.shareID, "title": title, "links": items]
        if let note = binding.note, !note.isEmpty { payload["note"] = note }
        if renew { payload["renew"] = true }
        return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    /// 기간 만료를 기록한다. 즐겨찾기와 승인은 그대로 둔다. 새로 기록했으면 true.
    @discardableResult
    func markExpired(account: String, shareID: String) -> Bool {
        guard var next = binding(account: account, shareID: shareID), next.expired != true else { return false }
        if isLink(next), categoryName(next.categoryID) == nil { remove(next); return false }
        next.expired = true
        return replace(next)
    }

    /// 호출자는 지금 로그인한 계정이 `account` 임을 확인한 뒤에만 부른다.
    @discardableResult
    func setNote(account: String, note: String) -> Bool {
        guard var next = binding(account: account) else { return false }
        next.note = note.isEmpty ? nil : note
        return replace(next)
    }

    func markPublished(account: String, shareID: String, signature: String) {
        guard var next = binding(account: account, shareID: shareID) else { return }
        next.published = signature
        next.expired = nil
        _ = replace(next)
    }

    /// 비었거나 분류가 사라져 내렸다. 올린 내 분류의 연결은 여기서 끝나고, 전용 분류는 분류가 있으면 남는다.
    func markUnpublished(account: String, shareID: String) {
        guard var next = binding(account: account, shareID: shareID) else { return }
        next.published = nil
        if isLink(next) || categoryName(next.categoryID) == nil { remove(next) } else { _ = replace(next) }
    }

    /// 공개를 멈춘다. 즐겨찾기는 그대로 둔다. 올린 내 분류는 연결을 지우고, 전용 분류는 승인만 지운다.
    @discardableResult
    func stop(account: String, shareID: String) -> Bool {
        guard var next = binding(account: account, shareID: shareID) else { return true }
        if isLink(next) { return remove(next) }
        next.approved = []
        next.published = nil
        next.expired = nil
        return replace(next)
    }

    @discardableResult
    private func remove(_ binding: LoungeShelfBinding) -> Bool {
        if isLink(binding) {
            return save(links: links.filter { !($0.account == binding.account && $0.shareID == binding.shareID) })
        }
        return save(bindings: bindings.filter { $0.account != binding.account })
    }

    private func replace(_ binding: LoungeShelfBinding) -> Bool {
        if isLink(binding) {
            return save(links: links.map { $0.account == binding.account && $0.shareID == binding.shareID ? binding : $0 })
        }
        return save(bindings: bindings.map { $0.account == binding.account ? binding : $0 })
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.intValue ?? 0
        if size <= Self.maxFileBytes, let data = try? Data(contentsOf: fileURL),
           let file = try? JSONDecoder().decode(File.self, from: data), file.version == 1 {
            bindings = file.bindings
            links = file.links ?? []
            copies = file.copies ?? [:]
            return
        }
        // 읽지 못한 기록은 남겨 두고, 아무것도 공개하지 않는 상태로 시작한다.
        let aside = fileURL.appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970))")
        try? FileManager.default.moveItem(at: fileURL, to: aside)
    }

    private func save(bindings nextBindings: [LoungeShelfBinding]? = nil, links nextLinks: [LoungeShelfBinding]? = nil,
                      copies nextCopies: [String: UUID]? = nil) -> Bool {
        let file = File(bindings: nextBindings ?? bindings, links: nextLinks ?? links, copies: nextCopies ?? copies)
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(file)
            guard data.count <= Self.maxFileBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            bindings = file.bindings
            links = file.links ?? []
            copies = file.copies ?? [:]
            return true
        } catch {
            NSLog("[HanLounge] could not write the shelf record")
            return false
        }
    }
}
