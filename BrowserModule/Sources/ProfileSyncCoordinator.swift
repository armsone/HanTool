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
    case conflict, signedOut, accountChanged, unavailable
    /// `field` = 서버가 형식 검사에서 멈춘 칸 이름(설정 키·목록 이름). 값은 담지 않는다.
    case rejected(field: String)
}

@MainActor
protocol ProfileTransport: AnyObject {
    /// `expected` 계정이 아니면 아무 자료도 돌려주지 않는다.
    func fetch(expected: String?) async -> ProfileFetchResult
    func push(expected: String, baseRevision: Int, document: Data) async -> ProfilePushResult
}

enum HanaVaultNamespace: String, CaseIterable, Sendable {
    case siteCredentials = "site-credentials"
    case siteCustomizations = "site-customizations.v1"
}

struct HanaVaultRemote {
    var account: String
    var accountName: String
    var revision: Int
    /// 서버에서 내려준 계정별 암호화 키. 동기화 1회 동안 메모리에만 두고 저장·로그·UI에 남기지 않는다.
    var key: SymmetricKey
    var devices: [String: Data]
}

enum HanaVaultFetchResult {
    case ok(HanaVaultRemote)
    case signedOut
    case accountChanged
    case unavailable
    case unsupported
    case invalid
    case tooLarge
}

enum HanaVaultPushResult: Equatable {
    case saved(revision: Int)
    case conflict
    case signedOut
    case accountChanged
    case unavailable
    case unsupported
    case rejected
}

@MainActor
protocol HanaVaultTransport: AnyObject {
    func fetchVault(namespace: HanaVaultNamespace, expected: String?) async -> HanaVaultFetchResult
    func pushVault(
        namespace: HanaVaultNamespace,
        expected: String,
        baseRevision: Int,
        fileId: String,
        encryptedCombined: Data
    ) async -> HanaVaultPushResult
}

enum HanaVaultCrypto {
    static let maxRawSlotBytes = 2 * 1024 * 1024
    static let maxPlaintextBytes = maxRawSlotBytes - 28
    static let maxDevicesPerNamespace = 16
    static let maxEncodedNamespaceBytes = 12 * 1024 * 1024

    static func isValidOwner(_ owner: String) -> Bool {
        if owner == "master" { return true }
        guard owner.hasPrefix("account:") else { return false }
        let accountId = String(owner.dropFirst("account:".count))
        return !accountId.isEmpty && accountId.utf8.count <= 256 &&
            accountId.unicodeScalars.allSatisfy { scalar in
                scalar.value >= 0x20 && scalar.value != 0x7F && scalar != "|"
            }
    }

    static func buildAAD(owner: String, namespace: HanaVaultNamespace, fileId: String) -> Data? {
        guard isValidOwner(owner), HanaEncryptedSyncStorage.isValidOpaqueFileId(fileId) else { return nil }
        return Data("hanbra-v1|\(owner)|\(namespace.rawValue)|\(fileId)".utf8)
    }

    static func encrypt(
        plaintext: Data,
        key: SymmetricKey,
        owner: String,
        namespace: HanaVaultNamespace,
        fileId: String
    ) -> Data? {
        guard plaintext.count <= maxPlaintextBytes,
              let aad = buildAAD(owner: owner, namespace: namespace, fileId: fileId) else { return nil }
        let nonce = AES.GCM.Nonce()
        guard let sealed = try? AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad),
              let combined = sealed.combined,
              combined.count >= 28,
              combined.count <= maxRawSlotBytes else { return nil }
        return combined
    }

    static func decrypt(
        combined: Data,
        key: SymmetricKey,
        owner: String,
        namespace: HanaVaultNamespace,
        fileId: String
    ) -> Data? {
        guard combined.count >= 28, combined.count <= maxRawSlotBytes,
              let aad = buildAAD(owner: owner, namespace: namespace, fileId: fileId),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(box, using: key, authenticating: aad),
              plaintext.count <= maxPlaintextBytes else { return nil }
        return plaintext
    }

    static func encodedDevicesBytes(existing: [String: Data], replacingFileId: String, with payloadBase64Count: Int) -> Int {
        var total = 2
        var replaced = false
        for (fileId, raw) in existing {
            let valueLen = (fileId == replacingFileId) ? payloadBase64Count : base64EncodedLength(byteCount: raw.count)
            if fileId == replacingFileId { replaced = true }
            total += fileId.utf8.count + valueLen + 6
        }
        if !replaced {
            total += replacingFileId.utf8.count + payloadBase64Count + 6
        }
        return total
    }

    static func base64EncodedLength(byteCount: Int) -> Int {
        guard byteCount > 0 else { return 0 }
        return ((byteCount + 2) / 3) * 4
    }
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
    /// 사용자가 직접 일시정지했는지. nil 이면 예전 기록(계정이 있었는데 끈 경우만 일시정지로 본다).
    var userPaused: Bool? = nil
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
    /// 이 Mac 에만 두는 설정의 이름(값은 담지 않는다).
    @Published private(set) var heldSettingNames: [String] = []
    /// 가장 최근 성공한 동기화의 계정 식별자.
    @Published private(set) var lastSyncedAccount: String?
    /// 가장 최근 성공한 동기화의 첫 유효 fetch에서 원격 백업 문서가 있었는지 여부.
    @Published private(set) var lastSyncedHadRemoteBackup: Bool?
    /// 가장 최근 성공한 동기화 완료 시각.
    @Published private(set) var lastSyncedAt: Date?
    /// 이 실행에서 백업이 없던 계정에 우리가 만든 원격 문서. 이것은 '기존 백업'으로 세지 않는다.
    private struct OwnUpload { let account: String; let epoch: String; let revision: Int }
    private var ownUpload: OwnUpload?
    let credentialSync: SiteCredentialSyncCoordinator
    /// 사이트별 맞춤 설정·앱 별명 동기화. 앱이 만든 뒤 넣어 준다.
    var siteCustomization: SiteCustomizationSync? {
        didSet {
            configureSiteCustomization()
            siteCustomization?.refreshStatus()
        }
    }

    private let directory: URL
    private let local: ProfileLocal
    private let transport: ProfileTransport
    private weak var vaultTransport: HanaVaultTransport?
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

    init(directory: URL, local: ProfileLocal, transport: ProfileTransport, vaultTransport: HanaVaultTransport? = nil) {
        self.directory = directory
        self.local = local
        self.transport = transport
        self.vaultTransport = vaultTransport ?? (transport as? HanaVaultTransport)
        self.credentialSync = SiteCredentialSyncCoordinator(directory: directory, vaultTransport: self.vaultTransport)
        loadState()
        _ = checkHealth()
        if state.needsReplace || state.owner == nil {
            credentialSync.clearConsentForAccountChange()
        }
        isEnabled = state.enabled
        status = state.enabled ? .ready : .off
        configureCredentialSyncCallbacks()
        refreshCredentialSyncGate()
    }

    var isExplicitlyPaused: Bool {
        if let paused = state.userPaused { return paused }
        return !state.enabled && state.owner != nil
    }

    var canAutoEnable: Bool {
        !state.enabled && !state.needsReplace && !isExplicitlyPaused
    }

    // MARK: - 켜기 · 끄기 · 계정 바꾸기

    func syncOrAutoEnable() async {
        if state.enabled {
            await sync()
        } else if canAutoEnable {
            await autoEnableIfSignedIn()
        }
    }

    /// 첫 유효한 하나 로그인 때 별도 설정 없이 자동으로 동기화를 켠다. 사용자가 일시정지했거나 다른 계정 전환 확인이 필요하면 켜지 않는다.
    func autoEnableIfSignedIn() async {
        guard canAutoEnable, !busy, !switching else { return }
        generation += 1
        let mine = generation
        guard checkHealth() else { _ = report(Self.damagedStatus); return }
        let result = await transport.fetch(expected: nil)
        guard mine == generation, canAutoEnable else { return }
        guard case .ok(let remote) = result else {
            if case .signedOut = result {
                _ = report(.signedOut)
            } else if case .unavailable = result {
                _ = report(.offline)
            } else {
                _ = report(Self.status(for: result))
            }
            return
        }
        accountName = remote.accountName
        if let existingOwner = state.owner, existingOwner != remote.account {
            _ = report(.otherAccount)
            return
        }
        var next = state
        next.owner = remote.account
        next.enabled = true
        next.userPaused = false
        guard save(next) else { _ = report(.failed("동기화 설정을 저장하지 못했습니다.")); return }
        status = .ready
        refreshCredentialSyncGate()
        await sync()
    }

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
            // 사용자가 '바꾸기'를 확인할 때(replaceLocal)만 이전 계정 보류 상태를 정리한다. 취소하면 그대로 둔다.
            return .needsReplace(account: remote.account, name: remote.accountName)
        }
        var next = state
        next.owner = remote.account
        next.enabled = true
        next.userPaused = false
        guard save(next) else { return .failed(report(.failed("동기화 설정을 저장하지 못했습니다."))) }
        status = .ready
        refreshCredentialSyncGate()
        await sync()
        return .enabled
    }

    func disable() {
        generation += 1
        credentialSync.cancelPending()
        var next = state
        next.enabled = false
        next.userPaused = true
        if save(next) { status = .off } else { status = .failed("동기화 설정을 저장하지 못했습니다.") }
        refreshCredentialSyncGate()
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
        credentialSync.clearConsentForAccountChange(preserveExistingLocalHold: true)
        siteCustomization?.resetForAccountChange()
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
        guard save(ProfileSyncState(enabled: true, owner: account, userPaused: false)) else { _ = report(failure); return false }
        record.stash = nil
        _ = save(record)
        lastSyncedAccount = nil
        lastSyncedHadRemoteBackup = nil
        lastSyncedAt = nil
        accountName = remote.accountName
        status = .ready
        refreshCredentialSyncGate()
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
        refreshCredentialSyncGate()
        await sync()
    }

    /// 안내 유예를 건너뛰고 지금 맞추거나, 일시정지한 사이트 계정 동기화를 다시 켠다.
    func approveFirstCredentialUpload() async {
        refreshCredentialSyncGate()
        guard credentialSync.approveFirstUpload() else { return }
        await syncCredentialsNow()
    }

    /// 이 Mac에서 사이트 아이디·비밀번호 동기화만 멈춘다. 브라우저 설정·사이트별 설정 동기화는 그대로 둔다.
    func pauseCredentialSync() {
        refreshCredentialSyncGate()
        credentialSync.pauseCredentialSync()
    }

    func syncCredentialsNow() async {
        refreshCredentialSyncGate()
        guard state.enabled, credentialSync.isSyncPermitted else { return }
        if busy {
            again = true
            credentialSync.markAgainIfBusy()
            return
        }
        await credentialSync.sync()
    }

    /// '지금 맞추기'(사이트별 설정): 계정을 다시 확인하고 바뀐 것이 없어도 계정 보관소에서 읽는다.
    func syncSiteCustomizationNow() async {
        refreshCredentialSyncGate()
        guard state.enabled, let siteCustomization, siteCustomization.isActive else { return }
        siteCustomization.markDue()
        if busy {
            again = true
            return
        }
        await siteCustomization.syncIfDue()
    }

    /// 이 Mac 의 광고 가림 규칙·앱 별명이 바뀌었을 때. 이미 확인된 계정으로만 맞춘다.
    func syncSiteCustomizationIfChanged() async {
        refreshCredentialSyncGate()
        guard state.enabled, !state.needsReplace, let siteCustomization, siteCustomization.isActive else { return }
        if busy {
            // 맞추는 중에 바뀐 것은 놓치지 않고 이번 맞추기가 끝난 뒤 한 번 더 맞춘다.
            siteCustomization.markDue()
            again = true
            return
        }
        guard local.health() != .damaged else { return }
        switch status {
        case .ready, .synced, .offline, .unsupported, .failed, .recordDamaged: await siteCustomization.syncIfDue()
        default: break
        }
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
            let mine = generation
            await pass()
            // 사이트별 설정은 자체 계정 보관소로 계정을 다시 확인하므로, 브라우저 설정 문서 맞추기가 실패해도(서버 형식·한도·오프라인 등)
            // 같은 확인된 계정이면 이어서 맞춘다. 이 Mac 설정 파일이 손상됐으면 빠진 항목이 삭제로 전파되지 않게 건너뛴다.
            if mine == generation, state.enabled, !state.needsReplace, local.health() != .damaged,
               let siteCustomization, siteCustomization.isActive {
                await siteCustomization.syncIfDue()
            }
        } while again && state.enabled
    }

    private func pass() async {
        guard state.enabled, !state.needsReplace, let owner = state.owner else {
            refreshCredentialSyncGate()
            return
        }
        let mine = generation
        guard checkHealth() else { _ = report(Self.damagedStatus); return }
        var sawRemoteBackupDocument = false
        for _ in 0..<4 {
            status = .syncing
            let result = await transport.fetch(expected: owner)
            guard mine == generation else { return }
            guard case .ok(let remote) = result else { _ = report(Self.status(for: result)); return }
            guard remote.account == owner else { _ = report(.otherAccount); return }
            if let document = remote.document, !ProfileSchema.isValid(document) { _ = report(Self.invalidStatus); return }
            let isOwnUpload = ownUpload?.account == owner && ownUpload?.epoch == remote.epoch
                && ownUpload?.revision == remote.revision
            if remote.document != nil && !isOwnUpload {
                sawRemoteBackupDocument = true
            }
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
                case .saved(let r, let e):
                    revision = r; epoch = e
                    ownUpload = remote.document == nil || isOwnUpload ? OwnUpload(account: owner, epoch: e, revision: r) : nil
                case .conflict: continue
                case .signedOut: _ = report(.signedOut); return
                case .accountChanged: _ = report(.otherAccount); return
                case .unavailable: _ = report(.offline); return
                case .rejected(let field):
                    let where_ = field.isEmpty ? "" : " (서버 검사 항목: \(ProfileSchema.settingDisplayName(field)))"
                    _ = report(.failed("서버가 설정을 받지 않았습니다\(where_). 이 Mac 설정은 그대로입니다.")); return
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
            heldSettingNames = held.settings.sorted().map(ProfileSchema.settingDisplayName)
            // 방금 적용한 상태. 왕복 중에 바꾼 것이 남아 있으면 곧 다시 보낸다.
            if current != snapshot { again = true; lastSettled = nil } else { lastSettled = local.snapshot() }
            let syncedDate = Date()
            lastSyncedAccount = owner
            lastSyncedHadRemoteBackup = sawRemoteBackupDocument
            lastSyncedAt = syncedDate
            status = .synced(syncedDate)
            refreshCredentialSyncGate()
            if credentialSync.isSyncPermitted, mine == generation {
                await credentialSync.sync()
            }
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
        if case ProfileMergeError.aliasLimit = error {
            return .failed("한 사이트의 별칭이 합쳐서 10개를 넘어 동기화를 멈췄습니다. 별칭을 줄인 뒤 다시 맞춰 주세요.")
        }
        if case ProfileMergeError.limit(let list) = error {
            return .failed("합치면 \(list.displayName) 한도를 넘어 아무것도 바꾸지 않았습니다. 항목을 줄인 뒤 다시 맞춰 주세요.")
        }
        return .failed("설정을 합치지 못해 아무것도 바꾸지 않았습니다.")
    }

    private func report(_ value: ProfileSyncStatus) -> ProfileSyncStatus {
        status = value
        refreshCredentialSyncGate()
        return value
    }

    private static func ownerHash(for account: String) -> String {
        SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func configureCredentialSyncCallbacks() {
        credentialSync.onFirstUploadGraceElapsed = { [weak self] in
            guard let self else { return }
            Task { @MainActor in await self.syncCredentialsNow() }
        }
        credentialSync.onAuthFailure = { [weak self] failure in
            guard let self else { return }
            switch failure {
            case .signedOut:
                _ = self.report(.signedOut)
            case .otherAccount:
                _ = self.report(.otherAccount)
            }
        }
    }

    private func configureSiteCustomization() {
        siteCustomization?.configure(vaultTransport: vaultTransport) { [weak self] failure in
            guard let self else { return }
            switch failure {
            case .signedOut:
                _ = self.report(.signedOut)
            case .otherAccount:
                _ = self.report(.otherAccount)
            }
        }
    }

    private func refreshCredentialSyncGate() {
        applyCredentialSyncGate()
        applySiteCustomizationGate()
    }

    private func applyCredentialSyncGate() {
        if !state.enabled || state.needsReplace || state.owner == nil || state.owner?.isEmpty == true {
            if state.needsReplace {
                credentialSync.clearConsentForAccountChange()
            }
            credentialSync.setGate(.hanaSyncOff, confirmedOwner: nil, confirmedOwnerHash: nil)
            return
        }
        guard let owner = state.owner, !owner.isEmpty else {
            credentialSync.setGate(.hanaSyncOff, confirmedOwner: nil, confirmedOwnerHash: nil)
            return
        }
        let ownerHash = Self.ownerHash(for: owner)
        switch status {
        case .off:
            credentialSync.setGate(.hanaSyncOff, confirmedOwner: nil, confirmedOwnerHash: nil)
        case .signedOut:
            credentialSync.setGate(.signedOut, confirmedOwner: owner, confirmedOwnerHash: ownerHash)
        case .otherAccount:
            // 잠시 다른 계정으로 로그인한 상태: 멈추기만 한다. 이 Mac 설정의 계정이 실제로 바뀔 때만 정리한다.
            credentialSync.setGate(.otherAccount, confirmedOwner: nil, confirmedOwnerHash: nil)
        case .ready, .syncing, .synced, .offline, .unsupported, .recordDamaged, .failed:
            credentialSync.setGate(.allowed, confirmedOwner: owner, confirmedOwnerHash: ownerHash)
        }
    }

    private func applySiteCustomizationGate() {
        guard let siteCustomization else { return }
        if !state.enabled || state.needsReplace || state.owner == nil || state.owner?.isEmpty == true {
            siteCustomization.setGate(owner: nil, ownerHash: nil, statusHint: .off)
            return
        }
        guard let owner = state.owner, !owner.isEmpty else {
            siteCustomization.setGate(owner: nil, ownerHash: nil, statusHint: .off)
            return
        }
        let ownerHash = Self.ownerHash(for: owner)
        switch status {
        case .off:
            siteCustomization.setGate(owner: nil, ownerHash: nil, statusHint: .off)
        case .signedOut:
            siteCustomization.setGate(owner: nil, ownerHash: nil, statusHint: .signedOut)
        case .otherAccount:
            siteCustomization.setGate(owner: nil, ownerHash: nil, statusHint: .otherAccount)
        case .ready, .syncing, .synced, .offline, .unsupported, .recordDamaged, .failed:
            siteCustomization.setGate(owner: owner, ownerHash: ownerHash, statusHint: .allowed)
        }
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
        refreshCredentialSyncGate()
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
