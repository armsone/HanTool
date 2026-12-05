import Foundation
import Combine
import CryptoKit

/// 계정에서 읽은 상태. `document == nil` = 이 계정에 아직 저장한 적이 없음.
struct ProfileRemote {
    var account: String
    var accountName: String
    var revision: Int
    var epoch: String
    var document: SyncDocument?
}

enum ProfileFetchResult {
    case ok(ProfileRemote)
    case signedOut, accountChanged, unavailable, unsupported, invalid
}

enum ProfilePushResult: Equatable {
    case saved(revision: Int, epoch: String)
    case conflict, signedOut, accountChanged, unavailable, rejected
}

@MainActor
protocol ProfileTransport: AnyObject {
    /// `expected` 계정이 아니면 아무 자료도 돌려주지 않는다.
    func fetch(expected: String?) async -> ProfileFetchResult
    func push(expected: String, baseRevision: Int, document: Data) async -> ProfilePushResult
}

enum ProfileLocalHealth {
    case ok
    /// 이전에 만든 설정 파일이 없는 상태로 시작했다.
    case fresh
    /// 설정 파일을 읽지 못했거나 일부가 빠졌다.
    case damaged
}

@MainActor
protocol ProfileLocal: AnyObject {
    func health() -> ProfileLocalHealth
    /// 지금 상태를 파일로 남기고 `fresh` 를 끝낸다.
    func acknowledgeHealth()
    func snapshot() -> SyncDocument
    func factoryDefaults() -> SyncDocument
    /// 모두 저장하거나 모두 이전으로 되돌린다.
    func apply(_ document: SyncDocument) -> Bool
}

enum ProfileSyncStatus: Equatable {
    case off
    case ready
    case syncing
    case synced(Date)
    case signedOut
    case otherAccount
    case offline
    case unsupported
    case recordDamaged
    case failed(String)

    var message: String {
        switch self {
        case .off: return "꺼짐"
        case .ready: return "켜짐 · 곧 맞춥니다"
        case .syncing: return "맞추는 중…"
        case .synced(let date):
            return "마지막으로 맞춘 시각 " + date.formatted(date: .abbreviated, time: .shortened)
        case .signedOut: return "하나 로그인이 필요합니다. 로그인하면 이어서 맞춥니다."
        case .otherAccount: return "연결한 계정과 다른 하나 계정으로 로그인되어 동기화를 멈췄습니다."
        case .offline: return "서버에 연결하지 못했습니다. 이 Mac의 변경은 남겨 두었다가 다시 보냅니다."
        case .unsupported: return "서버가 아직 계정 동기화를 지원하지 않습니다. 이 Mac 설정은 그대로입니다."
        case .recordDamaged: return "동기화 기록을 읽지 못해 멈췄습니다. 설정은 그대로입니다."
        case .failed(let why): return why
        }
    }
}

enum ProfileEnableOutcome: Equatable {
    case enabled
    /// 이 Mac 설정은 다른 계정(또는 확인할 수 없는 계정)의 것이다.
    case needsReplace(account: String, name: String)
    case failed(ProfileSyncStatus)
}

private struct ProfileSyncState: Codable, Equatable {
    var version = 1
    var enabled = false
    /// 이 Mac 설정이 속한 계정.
    var owner: String?
    var needsReplace = false
    /// 다음에는 이전 기준 없이(삭제를 전파하지 않고) 합친다.
    var rebase = false
}

private struct ProfileAccountRecord: Codable {
    var version = 1
    var account: String
    var epoch = ""
    var revision = 0
    var base: SyncDocument?
    /// 다른 계정으로 바꿀 때 보관한 이 계정의 이 Mac 설정.
    var stash: SyncDocument?
}

private struct ProfileRecordDamaged: Error {}

/// 기기별 스위치·계정별 기준·재시도를 맡는다. 네트워크 응답 뒤의 모든 적용은 같은 세대(계정·스위치)인지 확인한다.
@MainActor
final class ProfileSyncCoordinator: ObservableObject {
    @Published private(set) var status: ProfileSyncStatus = .off
    @Published private(set) var isEnabled = false
    @Published private(set) var accountName = ""
    /// 비밀값처럼 보여 이 Mac 에만 두는 항목 수.
    @Published private(set) var heldCount = 0

    private let directory: URL
    private let local: ProfileLocal
    private let transport: ProfileTransport
    private var state = ProfileSyncState()
    private var generation = 0
    private var busy = false
    private var again = false
    private var switching = false
    private var lastSettled: SyncDocument?
    private var lastNoticed: SyncDocument?
    private static let maxFileBytes = 4 * 1024 * 1024
    private static let maxBackups = 10

    private var stateURL: URL { directory.appendingPathComponent("state.json") }
    private var accountsURL: URL { directory.appendingPathComponent("accounts", isDirectory: true) }
    private var backupsURL: URL { directory.appendingPathComponent("backups", isDirectory: true) }

    init(directory: URL, local: ProfileLocal, transport: ProfileTransport) {
        self.directory = directory
        self.local = local
        self.transport = transport
        loadState()
        _ = checkHealth()
        isEnabled = state.enabled
        status = state.enabled ? .ready : .off
    }

    // MARK: - 켜기 · 끄기 · 계정 바꾸기

    func enable() async -> ProfileEnableOutcome {
        generation += 1
        let mine = generation
        guard checkHealth() else { return .failed(report(Self.damagedStatus)) }
        let result = await transport.fetch(expected: nil)
        guard mine == generation else { return .failed(status) }
        guard case .ok(let remote) = result else {
            if case .signedOut = result, !state.enabled { return .failed(report(.failed("하나에 로그인한 뒤 다시 켜 주세요."))) }
            return .failed(report(Self.status(for: result)))
        }
        accountName = remote.accountName
        if state.needsReplace || (state.owner != nil && state.owner != remote.account) {
            return .needsReplace(account: remote.account, name: remote.accountName)
        }
        var next = state
        next.owner = remote.account
        next.enabled = true
        guard save(next) else { return .failed(report(.failed("동기화 설정을 저장하지 못했습니다."))) }
        status = .ready
        await sync()
        return .enabled
    }

    func disable() {
        generation += 1
        var next = state
        next.enabled = false
        if save(next) { status = .off } else { status = .failed("동기화 설정을 저장하지 못했습니다.") }
    }

    /// 사용자가 확인한 뒤에만: 지금 설정을 원래 계정용으로 보관하고, 이 Mac 을 `account` 의 설정으로 바꾼다.
    /// 지금 설정은 `account` 로 올라가지 않는다.
    func replaceLocal(with account: String) async -> Bool {
        guard !switching else { return false }
        switching = true
        defer { switching = false }
        generation += 1
        let mine = generation
        guard checkHealth() else { _ = report(Self.damagedStatus); return false }
        let result = await transport.fetch(expected: account)
        guard mine == generation else { return false }
        guard case .ok(let remote) = result, remote.account == account else { _ = report(Self.status(for: result)); return false }
        if let document = remote.document, !ProfileSchema.isValid(document) { _ = report(Self.invalidStatus); return false }
        let current = local.snapshot()
        let failure = ProfileSyncStatus.failed("지금 설정을 보관하지 못해 계정을 바꾸지 않았습니다.")
        guard backup(current) else { _ = report(failure); return false }
        if let old = state.owner, !state.needsReplace {
            var record = readableRecord(old) ?? ProfileAccountRecord(account: old)
            record.stash = current
            if state.rebase { record.base = nil }
            guard save(record) else { _ = report(failure); return false }
        }
        // 여기서 중단되면 다음에도 '바꾸기'를 거쳐야 하므로 섞인 설정이 어느 계정에도 올라가지 않는다.
        guard save(ProfileSyncState(enabled: false, owner: nil, needsReplace: true)) else { _ = report(failure); return false }
        var record = readableRecord(account) ?? ProfileAccountRecord(account: account)
        let start: SyncDocument
        if let stash = record.stash {
            // 오래된 로컬 보관본에 새 동기화 항목이 없어도 직전 계정 값을 가져오지 않는다.
            var restored = local.factoryDefaults()
            for (key, value) in stash.settings { restored.settings[key] = value }
            for list in SyncList.allCases { restored[list] = stash[list] }
            start = restored
        } else {
            start = local.factoryDefaults()
            record.base = nil
            guard save(record) else { _ = report(failure); return false }
        }
        guard local.apply(start) else { _ = report(.failed("이 Mac 설정을 바꾸지 못했습니다. 다시 시도해 주세요.")); return false }
        guard save(ProfileSyncState(enabled: true, owner: account)) else { _ = report(failure); return false }
        record.stash = nil
        _ = save(record)
        accountName = remote.accountName
        status = .ready
        await sync()
        return true
    }

    /// 읽지 못하는 동기화 기록을 따로 남기고, 삭제를 전파하지 않는 합치기로 다시 시작한다.
    func repairRecord() async {
        guard let owner = state.owner, status == .recordDamaged else { return }
        generation += 1
        guard moveAside(recordURL(owner)) else { _ = report(.failed("동기화 기록을 옮기지 못했습니다.")); return }
        var next = state
        next.rebase = true
        guard save(next) else { return }
        status = .ready
        await sync()
    }

    // MARK: - 맞추기

    /// 지난번에 맞춘 뒤 이 Mac 에서 바뀐 것이 있을 때만 맞춘다.
    func syncIfLocalChanged() async {
        guard state.enabled else { return }
        // 같은 변경으로는 한 번만 시도한다. 실패하면 주기적 재시도가 이어받는다.
        let snapshot = local.snapshot()
        guard snapshot != lastSettled, snapshot != lastNoticed else { return }
        lastNoticed = snapshot
        await sync()
    }

    func sync() async {
        guard state.enabled else { return }
        if busy { again = true; return }
        busy = true
        defer { busy = false }
        repeat {
            again = false
            await pass()
        } while again && state.enabled
    }

    private func pass() async {
        guard state.enabled, !state.needsReplace, let owner = state.owner else { return }
        let mine = generation
        guard checkHealth() else { _ = report(Self.damagedStatus); return }
        for _ in 0..<4 {
            status = .syncing
            let result = await transport.fetch(expected: owner)
            guard mine == generation else { return }
            guard case .ok(let remote) = result else { _ = report(Self.status(for: result)); return }
            guard remote.account == owner else { _ = report(.otherAccount); return }
            if let document = remote.document, !ProfileSchema.isValid(document) { _ = report(Self.invalidStatus); return }
            accountName = remote.accountName

            let record: ProfileAccountRecord?
            do { record = try loadRecord(owner) } catch { _ = report(.recordDamaged); return }
            guard checkHealth() else { _ = report(Self.damagedStatus); return }
            var base = state.rebase ? nil : record?.base
            // 계정 자료가 새로 만들어졌거나 과거로 돌아갔으면 '삭제'로 해석하지 않는다.
            if let record, remote.document == nil || record.epoch != remote.epoch || remote.revision < record.revision { base = nil }

            let snapshot = local.snapshot()
            let held = ProfileSchema.held(in: snapshot)
            let merged: ProfileMergeResult
            do {
                merged = try ProfileMerge.merge(base: base, local: snapshot, remote: remote.document, held: held,
                                                defaults: local.factoryDefaults())
            } catch { _ = report(Self.status(for: error)); return }

            var revision = remote.revision, epoch = remote.epoch
            if merged.upload != remote.document {
                guard ProfileSchema.isValid(merged.upload), let data = merged.upload.encoded() else {
                    _ = report(.failed("합친 설정이 형식이나 크기 한도에 맞지 않아 보내지 않았습니다.")); return
                }
                let pushed = await transport.push(expected: owner, baseRevision: remote.revision, document: data)
                guard mine == generation else { return }
                switch pushed {
                case .saved(let r, let e): revision = r; epoch = e
                case .conflict: continue
                case .signedOut: _ = report(.signedOut); return
                case .accountChanged: _ = report(.otherAccount); return
                case .unavailable: _ = report(.offline); return
                case .rejected: _ = report(.failed("서버가 설정을 받지 않았습니다. 이 Mac 설정은 그대로입니다.")); return
                }
            }

            // 응답을 기다리는 동안 이 Mac 에서 바꾼 것은 그 위에 다시 합친다.
            let current = local.snapshot()
            var final = merged.local
            if current != snapshot {
                do {
                    final = try ProfileMerge.merge(base: merged.remappedLocal, local: ProfileMerge.remap(current, merged.idMap),
                                                   remote: merged.upload, held: ProfileSchema.held(in: current),
                                                   defaults: local.factoryDefaults()).local
                } catch { _ = report(Self.status(for: error)); return }
            }
            if final != current {
                guard backup(current) else { _ = report(.failed("지금 설정을 보관하지 못해 적용하지 않았습니다.")); return }
                guard local.apply(final) else { _ = report(.failed("이 Mac에 저장하지 못해 적용하지 않았습니다.")); return }
            }
            guard save(ProfileAccountRecord(account: owner, epoch: epoch, revision: revision, base: merged.base)) else {
                _ = report(.failed("동기화 기록을 저장하지 못했습니다.")); return
            }
            if state.rebase {
                var next = state
                next.rebase = false
                _ = save(next)
            }
            local.acknowledgeHealth()
            heldCount = held.itemCount + held.settings.count
            // 방금 적용한 상태. 왕복 중에 바꾼 것이 남아 있으면 곧 다시 보낸다.
            if current != snapshot { again = true; lastSettled = nil } else { lastSettled = local.snapshot() }
            status = .synced(Date())
            return
        }
        _ = report(.failed("다른 기기와 동시에 바뀌었습니다. 잠시 후 다시 맞춥니다."))
    }

    private static let damagedStatus = ProfileSyncStatus.failed("이 Mac의 브라우저 설정 파일을 온전히 읽지 못해 동기화를 멈췄습니다. 파일은 지우지 않았습니다. 설정을 확인한 뒤 앱을 다시 열어 주세요.")
    private static let invalidStatus = ProfileSyncStatus.failed("계정에 저장된 자료 형식이 맞지 않아 적용하지 않았습니다.")

    private static func status(for result: ProfileFetchResult) -> ProfileSyncStatus {
        switch result {
        case .ok: return .otherAccount
        case .signedOut: return .signedOut
        case .accountChanged: return .otherAccount
        case .unavailable: return .offline
        case .unsupported: return .unsupported
        case .invalid: return invalidStatus
        }
    }

    private static func status(for error: Error) -> ProfileSyncStatus {
        if case ProfileMergeError.limit(let list) = error {
            return .failed("합치면 \(list.displayName) 한도를 넘어 아무것도 바꾸지 않았습니다. 항목을 줄인 뒤 다시 맞춰 주세요.")
        }
        return .failed("설정을 합치지 못해 아무것도 바꾸지 않았습니다.")
    }

    private func report(_ value: ProfileSyncStatus) -> ProfileSyncStatus {
        status = value
        return value
    }

    private func checkHealth() -> Bool {
        switch local.health() {
        case .ok: return true
        case .fresh:
            if state.owner != nil, !state.rebase {
                var next = state
                next.rebase = true
                guard save(next) else { return false }
            }
            if state.owner != nil { local.acknowledgeHealth() }
            return true
        case .damaged:
            if state.owner != nil, !state.rebase {
                var next = state
                next.rebase = true
                _ = save(next)
            }
            return false
        }
    }

    // MARK: - 파일

    private func loadState() {
        let exists = FileManager.default.fileExists(atPath: stateURL.path)
        if exists, let data = try? read(stateURL), let decoded = try? JSONDecoder().decode(ProfileSyncState.self, from: data), decoded.version == 1 {
            state = decoded
            return
        }
        // 상태를 알 수 없는데 흔적이 있으면 소속 계정을 추측하지 않는다.
        let accounts = (try? FileManager.default.contentsOfDirectory(atPath: accountsURL.path)) ?? []
        if exists || !accounts.isEmpty {
            if exists { _ = moveAside(stateURL) }
            _ = save(ProfileSyncState(enabled: false, owner: nil, needsReplace: true))
            state = ProfileSyncState(enabled: false, owner: nil, needsReplace: true)
        }
    }

    private func recordURL(_ account: String) -> URL {
        let name = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return accountsURL.appendingPathComponent("\(name).json")
    }

    private func loadRecord(_ account: String) throws -> ProfileAccountRecord? {
        let url = recordURL(account)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? read(url), let record = try? JSONDecoder().decode(ProfileAccountRecord.self, from: data),
              record.version == 1, record.account == account else { throw ProfileRecordDamaged() }
        return record
    }

    /// 계정을 바꿀 때: 읽지 못하는 기록은 따로 남기고 없는 것으로 본다.
    private func readableRecord(_ account: String) -> ProfileAccountRecord? {
        do { return try loadRecord(account) } catch {
            _ = moveAside(recordURL(account))
            return nil
        }
    }

    private func read(_ url: URL) throws -> Data {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        guard size <= Self.maxFileBytes else { throw ProfileRecordDamaged() }
        return try Data(contentsOf: url)
    }

    @discardableResult
    private func save(_ next: ProfileSyncState) -> Bool {
        guard write(next, to: stateURL) else { return false }
        state = next
        isEnabled = next.enabled
        return true
    }

    private func save(_ record: ProfileAccountRecord) -> Bool {
        write(record, to: recordURL(record.account))
    }

    private func backup(_ document: SyncDocument) -> Bool {
        let name = String(format: "%013.0f-%@.json", Date().timeIntervalSince1970 * 1000, String(UUID().uuidString.prefix(8)))
        guard write(document, to: backupsURL.appendingPathComponent(name)) else { return false }
        let all = ((try? FileManager.default.contentsOfDirectory(atPath: backupsURL.path)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        for old in all.dropLast(Self.maxBackups) { try? FileManager.default.removeItem(at: backupsURL.appendingPathComponent(old)) }
        return true
    }

    private func write<T: Encodable>(_ value: T, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(value).write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            NSLog("[HanProfileSync] could not write a sync file")
            return false
        }
    }

    private func moveAside(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        let target = url.appendingPathExtension("damaged-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
        return (try? FileManager.default.moveItem(at: url, to: target)) != nil
    }
}
