import Foundation
import AppKit
import CryptoKit

// 사이트별 맞춤 설정(광고 가림 페이지·사이트 규칙)과 주소창 앱 별명을 하나 계정 보관소(`/api/browser-profile-vault/site-customizations.v1`)를 통해
// 같은 하나 계정을 쓰는 Mac 끼리 AES-GCM 으로 암호화해 자동으로 맞춘다.
//
// - Mac 마다 자기 슬롯 하나만 쓴다(기기별 스냅숏). 읽을 때는 모든 기기 슬롯을 항목별로 합쳐, 같은 항목은 나중 수정이 이긴다.
//   그래서 두 Mac 이 동시에 더한 규칙도 서로 덮어쓰지 않고, 오래 꺼져 있던 Mac 의 수정도 고친 시각으로 비교된다.
// - 각 항목은 지난번에 맞춘 기준(base)과 비교하는 3-way 병합: 추가는 추가로, 수정은 수정으로, 삭제는 기준이 있을 때만 전파한다.
//   처음 맞출 때는 아무것도 지우지 않는다. 같은 항목을 양쪽에서 고치면 나중 수정이 이기고, 수정은 삭제를 이긴다.
// - 페이지 규칙은 원래 저장 형식 그대로 주소의 SHA-256 만 담고(주소·쿼리 원문 없음), 사이트 규칙은 호스트 이름만 담는다.
// - 앱 별명은 별명·번들 ID·표시 이름만 담는다. 앱 경로·입력 단계(자동 입력)는 담지 않으며, 다른 Mac 에서 온 별명은
//   사용자가 앱을 직접 골라 추가하기 전까지 제안으로만 보인다(권한·실행 동작을 몰래 만들지 않는다).

// MARK: - 동기화 항목

/// 다른 Mac 으로 보내는 앱 별명. 경로·입력 단계는 담지 않는다.
struct SyncedAppAlias: Codable, Equatable {
    var id: String
    var alias: String
    var bundleIdentifier: String
    var displayName: String
}

/// 다른 Mac 으로 보내는 폴더 바로가기. 홈 안은 홈 기준 상대경로, 홈 밖(/Volumes 등)은 안전 검증한 절대경로. 경로 문자열만 보낸다.
struct SyncedFolderShortcut: Codable, Equatable {
    var id: String
    var alias: String
    var aliases: [String]
    /// 홈 기준 상대경로(홈 자체는 빈 문자열) 또는 "/" 로 시작하는 홈 밖 절대경로.
    var path: String
}

/// 항목 하나의 내용. 종류마다 정해진 필드만 채운다(`SiteCustomizationSync.key(for:)` 가 모양을 확인한다).
/// - 사이트 규칙: `host` + `entry`
/// - 페이지 규칙: `page`(페이지 주소 SHA-256) + `selector` (+ 확인된 `host`)
/// - 앱 별명: `app`
/// - 폴더 바로가기: `folder`
struct SiteCustomizationPayload: Codable, Equatable {
    var host: String? = nil
    var entry: AdHideSiteEntry? = nil
    var page: String? = nil
    var selector: String? = nil
    var app: SyncedAppAlias? = nil
    var folder: SyncedFolderShortcut? = nil
}

/// 공유 파일 안의 기록 하나. `payload == nil` 은 삭제(묘비).
struct SiteCustomizationRecord: Codable, Equatable {
    var v: Int
    var key: String
    /// 마지막으로 바꾼 시각(ms). 같은 항목을 양쪽에서 고쳤을 때 나중 수정을 고르는 데 쓴다.
    var clock: Int64
    /// 무작위 기기 ID(같은 시각일 때만 순서를 정한다).
    var device: String
    var payload: SiteCustomizationPayload?
}

/// 한 Mac 이 공유 폴더에 쓰는 파일 내용(암호화 전).
struct SiteCustomizationDeviceSnapshot: Codable, Equatable {
    var v: Int
    var device: String
    var records: [SiteCustomizationRecord]
}

/// `BrowserPreferences.applySyncedAdHide` 에 넘기는 페이지 하나의 최종 목록.
struct SyncedAdHidePage: Equatable {
    var selectors: [String]
    var host: String?
}

/// 다른 Mac 에서 온 앱 별명 제안. 수락하기 전에는 아무 앱도 열거나 등록하지 않는다.
struct SiteCustomizationAppOffer: Identifiable, Equatable {
    let id: String
    let alias: String
    let bundleIdentifier: String
    let displayName: String
    let clock: Int64
}

// MARK: - 기준(이 Mac 에만 저장)

struct SiteCustomizationBase: Codable, Equatable {
    var clock: Int64
    /// 맞춘 시점의 공유 값 요약(nil = 삭제됨).
    var digest: String?
    /// 그 시점 이 Mac 의 값 요약(nil = 이 Mac 에 없음: 삭제됐거나 아직 받아들이지 않은 앱 별명 제안).
    var local: String?
}

struct SiteCustomizationAccountState: Codable, Equatable {
    var enabled = false
    var base: [String: SiteCustomizationBase] = [:]
    /// 앱 별명 항목 ID → 이 Mac 의 앱 단축 ID(제안을 받아들여 새로 만든 경우).
    var appLinks: [String: String] = [:]
    /// 사용자가 닫은 제안: 항목 → 그때의 clock. 더 새로운 수정이 오면 다시 보인다.
    var dismissed: [String: Int64] = [:]
}

struct SiteCustomizationSyncState: Codable, Equatable {
    var version = 1
    var device = UUID().uuidString
    /// 키: 확인된 하나 계정 해시에서 다시 만든 해시(원문 계정 ID 는 저장하지 않는다).
    var accounts: [String: SiteCustomizationAccountState] = [:]
    /// 계정 전환 전부터 이 Mac 에 있던 항목 요약. 새 계정으로 자동 업로드하지 않는다.
    var pendingPriorOwnerHold: [String: String]? = nil
}

// MARK: - 맞추기

/// 사이트별 맞춤 설정 자동 동기화. 하나 계정이 확인되면 별도 설정 없이 자동으로 맞춰진다.
@MainActor
final class SiteCustomizationSync: ObservableObject {
    enum GateHint: Equatable {
        case off
        case signedOut
        case otherAccount
        case allowed
    }

    enum Status: Equatable {
        case off
        case ready
        case syncing
        case synced(Date)
        case waiting(String)
        case failed(String)

        var message: String {
            switch self {
            case .off: return "꺼짐"
            case .ready: return "켜짐 · 곧 맞춥니다"
            case .syncing: return "사이트별 설정 맞추는 중…"
            case .synced(let date):
                return "사이트별 설정을 마지막으로 맞춘 시각 " + date.formatted(date: .abbreviated, time: .shortened)
            case .waiting(let text), .failed(let text): return text
            }
        }
    }

    static let namespace = HanaVaultNamespace.siteCustomizations.rawValue

    /// 동작 안내 설명.
    static let optInDescription = """
    광고 가림 규칙(페이지별·사이트별), 주소창 앱 별명, 폴더 바로가기를 하나 계정에 로그인된 동안 자동으로 맞춥니다.
    페이지는 주소 원문 대신 해시로, 사이트는 호스트 이름만 저장합니다. 폴더는 홈 폴더 기준 상대경로만 보내고 \
    앱 경로와 입력 단계는 보내지 않습니다. 다른 Mac 에서 온 앱 별명은 이 Mac 에 같은 앱이 설치돼 있으면 자동으로 추가되며(앱을 실행하지는 않습니다), \
    설치돼 있지 않으면 앱을 설치하거나 직접 골라 추가할 때까지 기다립니다.
    처음 맞출 때는 이 Mac 의 지금 규칙을 합치기만 하고 아무것도 지우지 않으며, 이후 추가·수정·삭제가 항목별로 맞춰집니다.
    """

    @Published private(set) var status: Status = .off
    @Published private(set) var appOffers: [SiteCustomizationAppOffer] = []
    /// 한도 때문에 이번에 적용하지 못하고 다음에 다시 시도할 항목 수.
    @Published private(set) var deferredCount = 0
    /// 형식이 맞지 않아 무시한 공유 항목 수(지우지 않는다).
    @Published private(set) var ignoredCount = 0

    static let maxSyncedItems = 3000
    /// 묘비를 포함해 한 기기 슬롯에 담는 기록 수 한도.
    static let maxRecordsPerDevice = 6000
    static let maxRecordBytes = 16 * 1024
    private static let maxStateBytes = 8 * 1024 * 1024
    private static let maxClock: Int64 = 4_102_444_800_000 // 2100-01-01
    private static let maxPassesPerSync = 3
    private static let maxCasAttempts = 4
    private static let idleInterval: TimeInterval = 55

    private let stateURL: URL
    private let preferences: BrowserPreferences
    private weak var vaultTransport: HanaVaultTransport?
    private var onAuthFailure: ((SiteCredentialSyncCoordinator.VaultAuthFailure) -> Void)?
    private var gateHint: GateHint = .off
    private var confirmedOwner: String?
    private var confirmedOwnerHash: String?
    private var state = SiteCustomizationSyncState()
    /// 기록 파일을 읽지 못했으면 덮어쓰지 않는다(켤 때 따로 옮겨 두고 지우지 않는 합치기로 다시 시작).
    private var stateReadable = true
    private var generation = 0
    private var busy = false
    private var again = false
    /// 마지막으로 맞춘 이 Mac 항목 요약과 시각(메모리에만).
    private var lastSettledDigest: String?
    private var lastSettledAt: Date?

    init(storeDirectory: URL, preferences: BrowserPreferences, vaultTransport: HanaVaultTransport? = nil) {
        self.stateURL = storeDirectory.appendingPathComponent("site-customization-sync.json")
        self.preferences = preferences
        self.vaultTransport = vaultTransport
        loadState()
    }

    func configure(
        vaultTransport: HanaVaultTransport?,
        onAuthFailure: ((SiteCredentialSyncCoordinator.VaultAuthFailure) -> Void)?
    ) {
        if let vaultTransport {
            self.vaultTransport = vaultTransport
        }
        self.onAuthFailure = onAuthFailure
    }

    // MARK: 켜기 · 끄기 · 게이트

    var activeOwner: String? {
        guard gateHint == .allowed, let owner = confirmedOwner, HanaVaultCrypto.isValidOwner(owner) else { return nil }
        return owner
    }

    var activeOwnerHash: String? {
        guard gateHint == .allowed, let ownerHash = confirmedOwnerHash, Self.isValidOwner(ownerHash) else { return nil }
        return ownerHash
    }

    func isEnabled(ownerHash: String?) -> Bool {
        guard gateHint == .allowed, let ownerHash, Self.isValidOwner(ownerHash), stateReadable else { return false }
        return state.accounts[Self.scope(for: ownerHash)]?.enabled == true
    }

    /// 지금 확인된 계정에서 켜져 있는지.
    var isActive: Bool { isEnabled(ownerHash: activeOwnerHash) }

    /// 지금 확인된 계정에서 사용할 수 있는지.
    var canEnable: Bool { activeOwner != nil && activeOwnerHash != nil }

    func setGate(owner: String?, ownerHash: String?, statusHint: GateHint) {
        let cleanOwner = owner.flatMap { HanaVaultCrypto.isValidOwner($0) ? $0 : nil }
        let cleanHash = ownerHash.flatMap { Self.isValidOwner($0) ? $0 : nil }
        let changed = (gateHint != statusHint) || (confirmedOwner != cleanOwner) || (confirmedOwnerHash != cleanHash)
        gateHint = statusHint
        confirmedOwner = cleanOwner
        confirmedOwnerHash = cleanHash

        // 기록 파일이 손상됐으면 확인된 계정 로그인 때 따로 옮겨 두고 다시 시작한다(지우지 않음).
        // 어느 계정 항목인지 알 수 없으므로 지금 이 Mac 의 항목은 보류해 두고, 직접 고친 항목만 올린다.
        if statusHint == .allowed, cleanHash != nil, !stateReadable, moveDamagedStateAside() {
            var next = state
            var hold: [String: String] = [:]
            for (key, atom) in snapshot(links: [:]).atoms { hold[key] = atom.digest }
            next.pendingPriorOwnerHold = hold.isEmpty ? nil : hold
            _ = saveState(next)
        }

        if statusHint == .allowed, let cleanHash, stateReadable {
            let scope = Self.scope(for: cleanHash)
            if state.accounts[scope]?.enabled != true {
                var next = state
                var account = next.accounts[scope] ?? SiteCustomizationAccountState()
                account.enabled = true
                next.accounts[scope] = account
                _ = saveState(next)
            }
        }
        if changed && statusHint != .allowed {
            generation += 1
        }
        refreshStatus()
    }

    @discardableResult
    func enable() async -> Bool {
        guard let ownerHash = activeOwnerHash, Self.isValidOwner(ownerHash) else {
            status = .failed("먼저 하나 계정이 확인된 뒤 켜 주세요.")
            return false
        }
        generation += 1
        if !stateReadable {
            guard moveDamagedStateAside() else {
                status = .failed("사이트별 설정 동기화 기록을 옮기지 못했습니다.")
                return false
            }
        }
        var next = state
        var account = next.accounts[Self.scope(for: ownerHash)] ?? SiteCustomizationAccountState()
        account.enabled = true
        next.accounts[Self.scope(for: ownerHash)] = account
        guard saveState(next) else {
            status = .failed("사이트별 설정 동기화를 켜지 못했습니다.")
            return false
        }
        status = .ready
        await sync(force: true)
        return true
    }

    /// 이 Mac 에서만 끈다. 이 Mac 의 규칙과 서버 자료는 그대로 둔다.
    func disable() {
        generation += 1
        appOffers = []
        lastSettledDigest = nil
        guard let ownerHash = activeOwnerHash else {
            var next = state
            for key in next.accounts.keys { next.accounts[key]?.enabled = false }
            status = saveState(next) ? .off : .failed("설정을 저장하지 못했습니다.")
            return
        }
        let scope = Self.scope(for: ownerHash)
        guard var account = state.accounts[scope], account.enabled else { status = .off; return }
        account.enabled = false
        var next = state
        next.accounts[scope] = account
        status = saveState(next) ? .off : .failed("설정을 저장하지 못했습니다.")
    }

    /// 이 Mac 의 설정이 다른 하나 계정으로 바뀔 때: 기준을 지우고, 이전 계정에서 남아 있던 로컬 항목은 새 계정으로 올리지 않도록 보류한다.
    func resetForAccountChange() {
        generation += 1
        appOffers = []
        lastSettledDigest = nil
        lastSettledAt = nil
        guard stateReadable else { status = .off; return }
        let currentAtoms = snapshot(links: [:]).atoms
        var hold = state.pendingPriorOwnerHold ?? [:]
        for (key, atom) in currentAtoms {
            hold[key] = atom.digest
        }
        var next = state
        for key in next.accounts.keys {
            next.accounts[key]?.enabled = false
            next.accounts[key]?.base = [:]
            next.accounts[key]?.dismissed = [:]
        }
        next.pendingPriorOwnerHold = hold.isEmpty ? nil : hold
        _ = saveState(next)
        status = .off
    }

    /// 계정 상태가 바뀌었을 때 화면 상태만 고친다.
    func refreshStatus() {
        guard stateReadable else { return }
        switch gateHint {
        case .off:
            appOffers = []
            status = .off
        case .signedOut:
            appOffers = []
            status = .waiting("하나 로그인이 필요합니다. 로그인하면 사이트별 설정을 이어서 맞춥니다.")
        case .otherAccount:
            appOffers = []
            status = .waiting("하나 계정이 바뀌어 사이트별 설정 동기화를 멈췄습니다.")
        case .allowed:
            if isActive {
                switch status {
                case .off, .waiting: status = .ready
                default: break
                }
            } else {
                appOffers = []
                status = .off
            }
        }
    }

    // MARK: 맞추기

    /// 다음 `syncIfDue` 가 바뀐 것이 없어도 계정 보관소에서 읽게 한다('지금 맞추기').
    func markDue() {
        lastSettledDigest = nil
        lastSettledAt = nil
    }

    /// 자동 계기: 이 Mac 에서 바뀐 것이 있거나 마지막으로 맞춘 지 오래됐을 때만 맞춘다.
    func syncIfDue() async {
        guard let ownerHash = activeOwnerHash, isEnabled(ownerHash: ownerHash) else { refreshStatus(); return }
        let digest = localDigest(ownerHash: ownerHash)
        if digest == lastSettledDigest, let at = lastSettledAt, Date().timeIntervalSince(at) < Self.idleInterval { return }
        await sync(force: true)
    }

    /// 확인된 계정으로 맞춘다. 꺼져 있거나 계정이 준비되지 않았으면 아무것도 하지 않는다.
    func sync(force: Bool = true) async {
        guard let owner = activeOwner, let ownerHash = activeOwnerHash, isEnabled(ownerHash: ownerHash) else {
            refreshStatus()
            return
        }
        if busy { again = true; return }
        busy = true
        defer { busy = false }
        var passes = 0
        repeat {
            again = false
            passes += 1
            guard let currentOwner = activeOwner, let currentHash = activeOwnerHash, isEnabled(ownerHash: currentHash) else {
                refreshStatus()
                break
            }
            await pass(owner: currentOwner, ownerHash: currentHash)
        } while again && passes < Self.maxPassesPerSync
    }

    private struct LocalAtom {
        var payload: SiteCustomizationPayload
        var digest: String
        /// 이 Mac 에서 마지막으로 고친 시각(ms). 모르면 nil(충돌 시 이미 공유된 값을 따른다).
        var editedAt: Int64?
    }

    private struct LocalSnapshot {
        var atoms: [String: LocalAtom] = [:]
        /// 이 Mac 에 있지만 동기화하지 않는 항목(입력 단계가 있는 앱 단축 등). 보내지도, 바꾸지도, 지우지도 않는다.
        var frozen: Set<String> = []
    }

    private struct RemoteItem {
        var record: SiteCustomizationRecord
    }

    private struct PushPlan {
        var key: String
        var payload: SiteCustomizationPayload?
        var localDigest: String?
        var editedAt: Int64?
        var after: Int64
    }

    private func localDigest(ownerHash: String) -> String {
        let links = state.accounts[Self.scope(for: ownerHash)]?.appLinks ?? [:]
        let local = snapshot(links: links)
        let joined = local.atoms.keys.sorted().map { "\($0)=\(local.atoms[$0]?.digest ?? "")" }.joined(separator: "\n")
            + "\n#" + local.frozen.sorted().joined(separator: ",")
        return Self.shortHash(joined)
    }

    private func pass(owner: String, ownerHash: String) async {
        guard let vaultTransport else { return }
        let scope = Self.scope(for: ownerHash)
        let mine = generation
        let myFileId = HanaEncryptedSyncStorage.deviceFileId(
            ownerHash: ownerHash,
            namespace: Self.namespace,
            deviceId: state.device
        )
        guard HanaEncryptedSyncStorage.isValidOpaqueFileId(myFileId) else {
            status = .failed("사이트별 설정 기기 식별자를 확인하지 못했습니다.")
            return
        }

        for _ in 0..<Self.maxCasAttempts {
            guard mine == generation, activeOwner == owner, activeOwnerHash == ownerHash, isEnabled(ownerHash: ownerHash) else {
                refreshStatus()
                return
            }
            status = .syncing

            let fetchResult = await vaultTransport.fetchVault(namespace: .siteCustomizations, expected: owner)
            guard mine == generation, activeOwner == owner, activeOwnerHash == ownerHash, isEnabled(ownerHash: ownerHash) else {
                refreshStatus()
                return
            }

            let remoteVault: HanaVaultRemote
            switch fetchResult {
            case .ok(let value):
                remoteVault = value
            case .signedOut:
                status = .waiting("하나 로그인이 필요합니다. 로그인하면 사이트별 설정을 이어서 맞춥니다.")
                onAuthFailure?(.signedOut)
                return
            case .accountChanged:
                status = .waiting("하나 계정이 바뀌어 사이트별 설정 동기화를 멈췄습니다.")
                onAuthFailure?(.otherAccount)
                return
            case .unavailable:
                status = .failed("서버에 연결하지 못했습니다. 이 Mac 의 설정은 남겨 두었다가 다시 맞춥니다.")
                return
            case .unsupported:
                status = .failed("서버가 아직 사이트별 설정 동기화를 지원하지 않습니다. 이 Mac 의 설정은 그대로입니다.")
                return
            case .tooLarge:
                status = .failed("계정 보관소의 사이트별 설정 크기나 기기 수 한도를 넘어 적용하지 않았습니다. 이 Mac 의 설정은 그대로입니다.")
                return
            case .invalid:
                status = .failed("계정 보관소의 사이트별 설정 형식이 맞지 않아 적용하지 않았습니다. 이 Mac 의 설정은 그대로입니다.")
                return
            }

            // 기기별 슬롯을 항목별로 합친다: 같은 항목은 나중 수정(clock, 같으면 기기 ID)이 이긴다.
            let device = state.device
            var remote: [String: RemoteItem] = [:]
            var ownRecords: [String: SiteCustomizationRecord]?
            var ignored = 0
            let decoder = JSONDecoder()
            for (fileId, combined) in remoteVault.devices.sorted(by: { $0.key < $1.key }) {
                guard let plaintext = HanaVaultCrypto.decrypt(
                    combined: combined,
                    key: remoteVault.key,
                    owner: owner,
                    namespace: .siteCustomizations,
                    fileId: fileId
                ) else {
                    status = .failed("하나 계정의 암호화된 사이트별 설정을 풀지 못해 적용하지 않았습니다. 이 Mac 의 설정은 그대로입니다.")
                    return
                }
                guard let file = try? decoder.decode(SiteCustomizationDeviceSnapshot.self, from: plaintext),
                      file.v == 1, Self.isValidToken(file.device), file.records.count <= Self.maxRecordsPerDevice else {
                    ignored += 1
                    continue
                }
                var perFile: [String: SiteCustomizationRecord] = [:]
                for raw in file.records {
                    guard let record = Self.validatedRecord(raw) else { ignored += 1; continue }
                    if let existing = perFile[record.key], !Self.isNewer(record, than: existing) { continue }
                    perFile[record.key] = record
                    if let existing = remote[record.key], !Self.isNewer(record, than: existing.record) { continue }
                    remote[record.key] = RemoteItem(record: record)
                }
                if fileId == myFileId || file.device == device { ownRecords = perFile }
            }

            // 읽기를 기다린 뒤의 최신 로컬 상태로 결정한다(여기부터 적용·기준 저장까지 기다림 없음).
            var account = state.accounts[scope] ?? SiteCustomizationAccountState()
            let local = snapshot(links: account.appLinks)
            var hold = state.pendingPriorOwnerHold ?? [:]
            var pushes: [PushPlan] = []
            var applies: [(key: String, record: SiteCustomizationRecord)] = []
            var adopts: [(key: String, record: SiteCustomizationRecord)] = []
            var drops: [String] = []
            var deferred = 0
            var aliveCount = remote.values.filter { $0.record.payload != nil }.count

            let keys = Set(local.atoms.keys).union(remote.keys).union(account.base.keys)
            for key in keys.sorted() where !local.frozen.contains(key) {
                let l = local.atoms[key]
                let r = remote[key]
                let remoteDigest = r?.record.payload.map(Self.digest)

                if let heldDigest = hold[key] {
                    if account.base[key] == nil && l?.digest == heldDigest {
                        if let l, let r, remoteDigest == l.digest {
                            // 새 계정에도 같은 내용이 있으면 이전 계정 값이 새어 나가는 것이 아니므로 기준으로 삼는다.
                            hold.removeValue(forKey: key)
                            adopts.append((key: key, record: r.record))
                        }
                        // 계정 전환 전부터 있던 항목은 새 계정에 같은 키가 있어도 올리지도, 덮어쓰지도 않는다.
                        // 사용자가 전환 뒤 이 Mac에서 직접 고치면(digest 변화) 보류가 풀린다.
                        continue
                    }
                    hold.removeValue(forKey: key)
                }

                if let b = account.base[key] {
                    guard let r else {
                        if let l {
                            pushes.append(PushPlan(key: key, payload: l.payload, localDigest: l.digest, editedAt: l.editedAt,
                                                   after: b.clock))
                        } else {
                            drops.append(key)
                        }
                        continue
                    }
                    // 예전에 제안으로만 남아 있던 앱 별명(이 Mac 에 없고 닫지도 않음)은 자동으로 추가한다.
                    if l == nil, b.local == nil, r.record.payload?.app != nil, !local.frozen.contains(key),
                       (account.dismissed[key] ?? Int64.min) < r.record.clock {
                        applies.append((key: key, record: r.record))
                        continue
                    }
                    let localChanged = l?.digest != b.local
                    let remoteChanged = r.record.clock != b.clock || remoteDigest != b.digest
                    if !localChanged && !remoteChanged { continue }
                    if localChanged && l == nil && r.record.payload == nil {
                        adopts.append((key: key, record: r.record))
                    } else if localChanged && (!remoteChanged || Self.localWins(l, over: r.record, device: device)) {
                        pushes.append(PushPlan(key: key, payload: l?.payload, localDigest: l?.digest, editedAt: l?.editedAt,
                                               after: max(b.clock, r.record.clock)))
                    } else {
                        applies.append((key: key, record: r.record))
                    }
                } else if let r {
                    if let l {
                        if remoteDigest == l.digest {
                            adopts.append((key: key, record: r.record))
                        } else if Self.localWins(l, over: r.record, device: device) {
                            pushes.append(PushPlan(key: key, payload: l.payload, localDigest: l.digest, editedAt: l.editedAt,
                                                   after: r.record.clock))
                        } else {
                            applies.append((key: key, record: r.record))
                        }
                    } else {
                        applies.append((key: key, record: r.record))
                    }
                } else if let l {
                    guard aliveCount < Self.maxSyncedItems else { deferred += 1; continue }
                    aliveCount += 1
                    pushes.append(PushPlan(key: key, payload: l.payload, localDigest: l.digest, editedAt: l.editedAt, after: 0))
                }
            }

            var links = account.appLinks
            let outcome = applyRemote(applies, links: &links)
            deferred += outcome.deferred
            let after = snapshot(links: links)
            for (key, record) in applies where outcome.applied.contains(key) {
                account.base[key] = SiteCustomizationBase(clock: record.clock, digest: record.payload.map(Self.digest),
                                                          local: after.atoms[key]?.digest)
            }
            for (key, record) in adopts {
                account.base[key] = SiteCustomizationBase(clock: record.clock, digest: record.payload.map(Self.digest),
                                                          local: after.atoms[key]?.digest)
            }
            for key in drops { account.base[key] = nil }
            account.appLinks = links
            account.dismissed = account.dismissed.filter { remote[$0.key] != nil }
            var applied = state
            applied.accounts[scope] = account
            applied.pendingPriorOwnerHold = hold.isEmpty ? nil : hold
            guard saveState(applied) else {
                status = .failed("사이트별 설정 동기화 기록을 저장하지 못했습니다. 다음에 다시 맞춥니다.")
                return
            }

            let prePushDigest = localDigest(ownerHash: ownerHash)

            // 이 Mac 의 슬롯: 합친 공유 기록 전체 + 이번에 이 Mac 이 바꾼 기록. 다른 기기 슬롯은 건드리지 않는다.
            var outgoing: [String: SiteCustomizationRecord] = remote.mapValues { $0.record }
            var pushed: [String: SiteCustomizationBase] = [:]
            let now = Self.nowMillis()
            for plan in pushes {
                let stamp = min(plan.editedAt ?? now, now)
                let clock = max(stamp, plan.after + 1)
                let record = SiteCustomizationRecord(v: 1, key: plan.key, clock: clock, device: device, payload: plan.payload)
                guard let data = Self.encode(record), data.count <= Self.maxRecordBytes else { deferred += 1; continue }
                outgoing[plan.key] = record
                pushed[plan.key] = SiteCustomizationBase(clock: clock, digest: plan.localDigest, local: plan.localDigest)
            }

            var writeFailure: String?
            var retryConflict = false
            if ownRecords != outgoing {
                let file = SiteCustomizationDeviceSnapshot(v: 1, device: device,
                                                           records: outgoing.keys.sorted().compactMap { outgoing[$0] })
                if remoteVault.devices[myFileId] == nil && remoteVault.devices.count >= HanaVaultCrypto.maxDevicesPerNamespace {
                    writeFailure = "이 계정의 동기화 기기 수 한도(\(HanaVaultCrypto.maxDevicesPerNamespace)대)를 넘어 올리지 못했습니다."
                } else if file.records.count > Self.maxRecordsPerDevice {
                    writeFailure = "사이트별 설정 항목이 너무 많아 올리지 않았습니다. 이 Mac 의 설정은 그대로입니다."
                } else if let data = Self.encode(file),
                          data.count <= HanaVaultCrypto.maxPlaintextBytes,
                          let encrypted = HanaVaultCrypto.encrypt(
                              plaintext: data,
                              key: remoteVault.key,
                              owner: owner,
                              namespace: .siteCustomizations,
                              fileId: myFileId
                          ) {
                    let projected = HanaVaultCrypto.encodedDevicesBytes(
                        existing: remoteVault.devices,
                        replacingFileId: myFileId,
                        with: HanaVaultCrypto.base64EncodedLength(byteCount: encrypted.count)
                    )
                    if projected > HanaVaultCrypto.maxEncodedNamespaceBytes {
                        writeFailure = "사이트별 설정 보관소 전체 크기 한도를 넘어 올리지 않았습니다. 이 Mac 의 설정은 그대로입니다."
                    } else {
                        let pushResult = await vaultTransport.pushVault(
                            namespace: .siteCustomizations,
                            expected: owner,
                            baseRevision: remoteVault.revision,
                            fileId: myFileId,
                            encryptedCombined: encrypted
                        )
                        guard mine == generation, activeOwner == owner, activeOwnerHash == ownerHash else {
                            refreshStatus()
                            return
                        }
                        switch pushResult {
                        case .saved:
                            break
                        case .conflict:
                            retryConflict = true
                        case .signedOut:
                            status = .waiting("하나 로그인이 필요합니다. 로그인하면 사이트별 설정을 이어서 맞춥니다.")
                            onAuthFailure?(.signedOut)
                            return
                        case .accountChanged:
                            status = .waiting("하나 계정이 바뀌어 사이트별 설정 동기화를 멈췄습니다.")
                            onAuthFailure?(.otherAccount)
                            return
                        case .unavailable:
                            writeFailure = "서버에 연결하지 못했습니다. 이 Mac 의 설정은 남겨 두었다가 다시 맞춥니다."
                        case .unsupported:
                            writeFailure = "서버가 아직 사이트별 설정 동기화를 지원하지 않습니다. 이 Mac 의 설정은 그대로입니다."
                        case .rejected:
                            writeFailure = "서버가 사이트별 설정을 받지 않았습니다. 이 Mac 의 설정은 그대로입니다."
                        }
                    }
                } else {
                    writeFailure = "사이트별 설정 크기가 한도를 넘어 올리지 않았습니다. 이 Mac 의 설정은 그대로입니다."
                }
            }

            if retryConflict {
                continue
            }

            guard mine == generation, activeOwner == owner, activeOwnerHash == ownerHash else { refreshStatus(); return }
            var latest = state
            var latestAccount = latest.accounts[scope] ?? account
            if writeFailure == nil {
                for (key, base) in pushed { latestAccount.base[key] = base }
            }
            latest.accounts[scope] = latestAccount
            let saved = saveState(latest)
            appOffers = offers(remote: remote, local: snapshot(links: latestAccount.appLinks), dismissed: latestAccount.dismissed)
            deferredCount = deferred
            ignoredCount = ignored
            if let writeFailure {
                status = .failed(writeFailure)
                lastSettledDigest = nil
            } else if !saved {
                status = .failed("사이트별 설정 동기화 기록을 저장하지 못했습니다. 다음에 다시 맞춥니다.")
                lastSettledDigest = nil
            } else {
                let postDigest = localDigest(ownerHash: ownerHash)
                if postDigest != prePushDigest {
                    again = true
                    lastSettledDigest = nil
                } else {
                    lastSettledDigest = postDigest
                    lastSettledAt = Date()
                }
                status = .synced(Date())
            }
            return
        }

        status = .failed("다른 기기와 동시에 바뀌었습니다. 잠시 후 다시 맞춥니다.")
        lastSettledDigest = nil
    }

    private static func isNewer(_ lhs: SiteCustomizationRecord, than rhs: SiteCustomizationRecord) -> Bool {
        if lhs.clock != rhs.clock { return lhs.clock > rhs.clock }
        return lhs.device > rhs.device
    }

    /// 이긴 공유 값을 이 Mac 에 적용한다. 광고 가림 규칙은 한 번에 저장하고, 앱 별명은 이름만 바꾸거나 지운다.
    private func applyRemote(_ steps: [(key: String, record: SiteCustomizationRecord)],
                             links: inout [String: String]) -> (applied: Set<String>, deferred: Int) {
        var applied = Set<String>()
        var deferred = 0
        var sites: [String: [AdHideSiteEntry]] = [:]
        var pages: [String: SyncedAdHidePage] = [:]
        var siteHosts = Set(preferences.adHideSiteRules.map { $0.host })
        var pageKeys = Set(preferences.adHideRules.map { $0.key })
        var batch: [String] = []
        let store = preferences.addressSearch

        for (key, record) in steps {
            if let parsed = Self.parseSiteKey(key) {
                var list = sites[parsed.host] ?? Self.uniqueBySelector(preferences.adHideSiteEntries(forHost: parsed.host))
                if let entry = record.payload?.entry {
                    if let index = list.firstIndex(where: { $0.selector == entry.selector }) {
                        list[index] = entry
                    } else {
                        guard list.count < BrowserPreferences.maxAdHideSelectorsPerPage,
                              siteHosts.contains(parsed.host) || siteHosts.count < BrowserPreferences.maxAdHideSites else {
                            deferred += 1
                            continue
                        }
                        list.append(entry)
                    }
                } else {
                    list.removeAll { Self.shortHash($0.selector) == parsed.hash }
                }
                sites[parsed.host] = list
                if list.isEmpty { siteHosts.remove(parsed.host) } else { siteHosts.insert(parsed.host) }
                batch.append(key)
            } else if let parsed = Self.parsePageKey(key) {
                let existing = preferences.adHideRules.first { $0.key == parsed.page }
                var page = pages[parsed.page]
                    ?? SyncedAdHidePage(selectors: Self.uniqueSelectors(existing?.selectors ?? []), host: existing?.host)
                if let payload = record.payload, let selector = payload.selector {
                    if !page.selectors.contains(selector) {
                        guard page.selectors.count < BrowserPreferences.maxAdHideSelectorsPerPage,
                              pageKeys.contains(parsed.page) || pageKeys.count < BrowserPreferences.maxAdHidePages else {
                            deferred += 1
                            continue
                        }
                        page.selectors.append(selector)
                    }
                    // 이미 확인된 호스트는 덮어쓰지 않는다.
                    if page.host == nil { page.host = payload.host }
                } else {
                    page.selectors.removeAll { Self.shortHash($0) == parsed.hash }
                }
                pages[parsed.page] = page
                if page.selectors.isEmpty { pageKeys.remove(parsed.page) } else { pageKeys.insert(parsed.page) }
                batch.append(key)
            } else if let atomID = Self.parseAppKey(key) {
                let localID = links[atomID] ?? atomID
                let shortcut = store.appShortcuts.first { $0.id == localID }
                if let app = record.payload?.app {
                    guard let shortcut else {
                        // 이 Mac 에 없는 앱 별명: 같은 앱이 설치돼 있으면 자동으로 추가한다(실행하지 않음, 입력 단계 없음).
                        if let appURL = Self.installedAppURL(for: app),
                           store.addAppShortcut(alias: app.alias, appURL: appURL) == nil,
                           let created = store.appShortcuts.first(where: {
                               AddressText.fold($0.alias) == AddressText.fold(app.alias)
                           }) {
                            links[atomID] = created.id
                            applied.insert(key)
                        } else {
                            // 앱이 없거나 별명이 겹치면 이번에는 적용하지 않고 다음에 다시 시도한다(제안은 그대로 남는다).
                            deferred += 1
                        }
                        continue
                    }
                    // 이름만 바꾼다. 앱 경로·입력 단계는 이 Mac 의 것을 그대로 둔다.
                    if shortcut.alias == app.alias
                        || store.updateAppShortcut(id: shortcut.id, alias: app.alias,
                                                   appURL: URL(fileURLWithPath: shortcut.appPath, isDirectory: true), steps: shortcut.steps) == nil {
                        applied.insert(key)
                    } else {
                        deferred += 1
                    }
                } else if let shortcut {
                    if store.deleteAppShortcut(id: shortcut.id) == nil {
                        links[atomID] = nil
                        applied.insert(key)
                    } else {
                        deferred += 1
                    }
                } else {
                    links[atomID] = nil
                    applied.insert(key)
                }
            } else if let atomID = Self.parseFolderKey(key) {
                let localID = links[atomID] ?? atomID
                let existing = store.folderShortcuts.first { $0.id == localID }
                if let folder = record.payload?.folder {
                    let target = Self.resolveFolderPath(folder.path)
                    let targetIsDirectory = target != nil
                    if let existing {
                        // 별명과 경로를 맞춘다. 폴더가 지금 없어도(미연결 NAS) 바로가기는 유지하고 연결 후 열린다.
                        let sameNames = existing.alias == folder.alias && existing.aliases == folder.aliases
                        let currentURL = URL(fileURLWithPath: existing.folderPath, isDirectory: true)
                        let nextURL = (targetIsDirectory ? target : nil) ?? currentURL
                        let samePath = currentURL.standardizedFileURL.path == nextURL.standardizedFileURL.path
                        if (sameNames && samePath)
                            || store.updateFolderShortcut(id: existing.id, alias: folder.alias,
                                                          aliasesText: folder.aliases.joined(separator: ","),
                                                          folderURL: nextURL, allowMissing: true) == nil {
                            applied.insert(key)
                        } else {
                            deferred += 1
                        }
                    } else if let target, targetIsDirectory {
                        let targetPath = target.standardizedFileURL.path
                        let linked = Set(links.values)
                        if let sameFolder = store.folderShortcuts.first(where: {
                            !linked.contains($0.id) && URL(fileURLWithPath: $0.folderPath, isDirectory: true).standardizedFileURL.path == targetPath
                        }) {
                            // 같은 폴더를 이미 따로 등록했으면 새로 만들지 않고 연결만 한다(별명은 이 Mac 것을 유지).
                            links[atomID] = sameFolder.id
                            applied.insert(key)
                        } else if store.addFolderShortcut(alias: folder.alias, aliasesText: folder.aliases.joined(separator: ","),
                                                          folderURL: target, allowMissing: true) == nil,
                                  let created = store.folderShortcuts.first(where: {
                                      URL(fileURLWithPath: $0.folderPath, isDirectory: true).standardizedFileURL.path == targetPath
                                          && AddressText.fold($0.alias) == AddressText.fold(folder.alias)
                                  }) {
                            links[atomID] = created.id
                            applied.insert(key)
                        } else {
                            deferred += 1
                        }
                    } else {
                        // 이 Mac 에 없는 폴더는 만들지 않고 다음에 다시 확인한다.
                        deferred += 1
                    }
                } else if let existing {
                    if store.deleteFolderShortcut(id: existing.id) == nil {
                        links[atomID] = nil
                        applied.insert(key)
                    } else {
                        deferred += 1
                    }
                } else {
                    links[atomID] = nil
                    applied.insert(key)
                }
            }
        }

        if !batch.isEmpty {
            if preferences.applySyncedAdHide(sites: sites, pages: pages) {
                applied.formUnion(batch)
            } else {
                deferred += batch.count
            }
        }
        return (applied, deferred)
    }

    // MARK: 앱 별명 제안

    /// 사용자가 고른 앱으로 제안을 추가한다. 주소창의 일반 추가 검사를 그대로 거친다. nil = 추가함.
    /// 사용자가 고른 `.app` 번들만 받는다. 제안에 번들 ID 가 있으면 같은 앱이어야 한다.
    func acceptAppOffer(_ offerID: String, appURL: URL) -> String? {
        guard let ownerHash = activeOwnerHash, isEnabled(ownerHash: ownerHash), let offer = appOffers.first(where: { $0.id == offerID }),
              let atomID = Self.parseAppKey(offerID) else {
            return "제안을 찾을 수 없습니다. 다시 맞춘 뒤 시도해 주세요."
        }
        var isDirectory: ObjCBool = false
        guard appURL.pathExtension.lowercased() == "app",
              FileManager.default.fileExists(atPath: appURL.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let bundle = Bundle(url: appURL) else {
            return "응용 프로그램(.app)을 골라 주세요."
        }
        if !offer.bundleIdentifier.isEmpty, bundle.bundleIdentifier != offer.bundleIdentifier {
            return "고른 앱이 다른 Mac 의 '\(offer.displayName)'(\(offer.bundleIdentifier))과 다릅니다. 같은 앱을 골라 주세요."
        }
        let store = preferences.addressSearch
        if let error = store.addAppShortcut(alias: offer.alias, appURL: appURL) { return error }
        appOffers.removeAll { $0.id == offerID }
        let folded = AddressText.fold(offer.alias.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let created = store.appShortcuts.first(where: { AddressText.fold($0.alias) == folded }) else { return nil }
        let scope = Self.scope(for: ownerHash)
        var next = state
        var account = next.accounts[scope] ?? SiteCustomizationAccountState()
        account.appLinks[atomID] = created.id
        if var base = account.base[offerID] {
            base.local = snapshot(links: account.appLinks).atoms[offerID]?.digest
            account.base[offerID] = base
        }
        next.accounts[scope] = account
        if !saveState(next) {
            status = .failed("앱 별명은 추가했지만 동기화 기록을 저장하지 못했습니다.")
        }
        return nil
    }

    /// 제안을 닫는다. 다른 Mac 에서 그 별명을 다시 고치면 다시 보인다.
    func dismissAppOffer(_ offerID: String) {
        guard let ownerHash = activeOwnerHash, isEnabled(ownerHash: ownerHash), let offer = appOffers.first(where: { $0.id == offerID }) else { return }
        let scope = Self.scope(for: ownerHash)
        var next = state
        var account = next.accounts[scope] ?? SiteCustomizationAccountState()
        account.dismissed[offerID] = offer.clock
        next.accounts[scope] = account
        if saveState(next) { appOffers.removeAll { $0.id == offerID } }
    }

    /// 제안된 앱이 이 Mac 에 설치돼 있으면 그 위치를 돌려준다(열지 않는다). 번들 ID 가 있으면 같은 앱이어야 한다.
    static func installedAppURL(for app: SyncedAppAlias) -> URL? {
        func matches(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            guard url.pathExtension.lowercased() == "app",
                  FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue,
                  let bundle = Bundle(url: url) else { return false }
            return app.bundleIdentifier.isEmpty || bundle.bundleIdentifier == app.bundleIdentifier
        }
        if !app.bundleIdentifier.isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleIdentifier), matches(url) {
            return url
        }
        let name = app.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let roots = [URL(fileURLWithPath: "/Applications", isDirectory: true), URL(fileURLWithPath: "/System/Applications", isDirectory: true),
                     URL(fileURLWithPath: "/Applications/Utilities", isDirectory: true), home.appendingPathComponent("Applications")]
        for root in roots {
            let candidate = root.appendingPathComponent(name + ".app")
            if matches(candidate) { return candidate }
        }
        return nil
    }

    /// 홈 기준 상대경로를 이 Mac 의 절대경로로 푼다. 홈 밖으로 나가는 경로는 거부한다.
    static func resolveHomeRelative(_ relative: String) -> URL? {
        guard isValidRelativePath(relative) else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let url = relative.isEmpty ? home : home.appendingPathComponent(relative).standardizedFileURL
        guard url.path == home.path || url.path.hasPrefix(home.path + "/") else { return nil }
        return url
    }

    /// 이 Mac 의 절대경로를 홈 기준 상대경로로 바꾼다. 홈 밖이면 nil.
    static func homeRelativePath(_ absolute: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let path = URL(fileURLWithPath: absolute, isDirectory: true).standardizedFileURL.path
        if path == home { return "" }
        guard path.hasPrefix(home + "/") else { return nil }
        let relative = String(path.dropFirst(home.count + 1))
        return isValidRelativePath(relative) ? relative : nil
    }

    static func isValidRelativePath(_ value: String) -> Bool {
        guard value.utf8.count <= 1024, !value.hasPrefix("/"), !value.hasPrefix("~"),
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        if value.isEmpty { return true }
        return !value.split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// 동기화 경로를 이 Mac 의 절대경로로 푼다. "/" 로 시작하면 홈 밖 절대경로(/Volumes 등), 아니면 홈 기준 상대경로.
    /// 폴더가 지금 없어도(미연결 NAS 등) 풀어 준다. 형식이 안전하지 않으면 nil.
    static func resolveFolderPath(_ path: String) -> URL? {
        if path.hasPrefix("/") {
            guard isValidAbsolutePath(path) else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        }
        return resolveHomeRelative(path)
    }

    /// 이 Mac 의 절대경로를 동기화 경로로 바꾼다. 홈 안이면 상대경로, 홈 밖이면 안전한 절대경로. 안전하지 않으면 nil.
    static func syncFolderPath(_ absolute: String) -> String? {
        if let relative = homeRelativePath(absolute) { return relative }
        guard absolute.hasPrefix("/") else { return nil }
        let path = URL(fileURLWithPath: absolute, isDirectory: true).standardizedFileURL.path
        return isValidAbsolutePath(path) ? path : nil
    }

    /// 파일 내용·권한 없이 경로 문자열만 검증한다. 루트("/"), ".", "..", 빈 구성요소, 제어문자는 거부한다.
    static func isValidAbsolutePath(_ value: String) -> Bool {
        guard value.hasPrefix("/"), value.count > 1, value.utf8.count <= 1024,
              value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return false }
        return !value.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// 확인용으로만 이 Mac 에서 같은 번들 ID 의 앱 위치를 찾는다(열지 않는다). 사용자가 직접 확인·선택해야 한다.
    static func suggestedAppURL(for offer: SiteCustomizationAppOffer) -> URL? {
        guard !offer.bundleIdentifier.isEmpty else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: offer.bundleIdentifier)
    }

    private func offers(remote: [String: RemoteItem], local: LocalSnapshot,
                        dismissed: [String: Int64]) -> [SiteCustomizationAppOffer] {
        let store = preferences.addressSearch
        var used = Set(store.appShortcuts.map { AddressText.fold($0.alias) })
        for service in store.services {
            for name in service.allNames { used.insert(AddressText.fold(name)) }
        }
        var result: [SiteCustomizationAppOffer] = []
        for (key, item) in remote.sorted(by: { $0.key < $1.key }) {
            guard let app = item.record.payload?.app, local.atoms[key] == nil, !local.frozen.contains(key),
                  (dismissed[key] ?? Int64.min) < item.record.clock,
                  used.insert(AddressText.fold(app.alias)).inserted else { continue }
            result.append(SiteCustomizationAppOffer(id: key, alias: app.alias, bundleIdentifier: app.bundleIdentifier,
                                                    displayName: app.displayName, clock: item.record.clock))
        }
        return result
    }

    // MARK: 이 Mac 의 항목

    private func snapshot(links: [String: String]) -> LocalSnapshot {
        var out = LocalSnapshot()
        for rule in preferences.adHideSiteRules {
            for entry in rule.entries {
                let payload = SiteCustomizationPayload(host: rule.host, entry: entry)
                guard let key = Self.key(for: payload), Self.isValid(payload, key: key) else { continue }
                out.atoms[key] = LocalAtom(payload: payload, digest: Self.digest(payload), editedAt: Self.millis(rule.updatedAt))
            }
        }
        for rule in preferences.adHideRules {
            for selector in rule.selectors {
                let payload = SiteCustomizationPayload(host: rule.host, page: rule.key, selector: selector)
                guard let key = Self.key(for: payload), Self.isValid(payload, key: key) else { continue }
                out.atoms[key] = LocalAtom(payload: payload, digest: Self.digest(payload), editedAt: Self.millis(rule.updatedAt))
            }
        }
        var atomForLocal: [String: String] = [:]
        for (atomID, localID) in links { atomForLocal[localID] = atomID }
        for shortcut in preferences.addressSearch.appShortcuts {
            let atomID = atomForLocal[shortcut.id] ?? shortcut.id
            guard Self.isValidToken(atomID) else { continue }
            let key = "a|\(atomID)"
            let bundle = Self.isValidBundleIdentifier(shortcut.bundleIdentifier) ? shortcut.bundleIdentifier : ""
            let app = SyncedAppAlias(id: atomID, alias: shortcut.alias, bundleIdentifier: bundle,
                                     displayName: Self.sanitizedDisplayName(shortcut.displayName))
            let payload = SiteCustomizationPayload(app: app)
            // 입력 단계가 있는 단축(자동 입력)이나 규칙에 맞지 않는 별명은 보내지도 바꾸지도 않는다.
            guard shortcut.steps.isEmpty, Self.isValid(payload, key: key) else {
                out.frozen.insert(key)
                continue
            }
            out.atoms[key] = LocalAtom(payload: payload, digest: Self.digest(payload), editedAt: nil)
        }
        for folder in preferences.addressSearch.folderShortcuts {
            let atomID = atomForLocal[folder.id] ?? folder.id
            guard Self.isValidToken(atomID) else { continue }
            let key = "f|\(atomID)"
            // 안전하지 않은 경로나 규칙에 맞지 않는 별명은 보내지도 바꾸지도 않는다(홈 밖 절대경로는 허용).
            guard let relative = Self.syncFolderPath(folder.folderPath) else {
                out.frozen.insert(key)
                continue
            }
            let payload = SiteCustomizationPayload(folder: SyncedFolderShortcut(id: atomID, alias: folder.alias,
                                                                                aliases: folder.aliases, path: relative))
            guard Self.isValid(payload, key: key) else {
                out.frozen.insert(key)
                continue
            }
            out.atoms[key] = LocalAtom(payload: payload, digest: Self.digest(payload), editedAt: nil)
        }
        return out
    }

    /// 같은 selector 가 두 번 저장된 경우 첫 항목만 남긴다(불러올 때와 같은 규칙).
    private static func uniqueBySelector(_ entries: [AdHideSiteEntry]) -> [AdHideSiteEntry] {
        var seen = Set<String>()
        return entries.filter { seen.insert($0.selector).inserted }
    }

    private static func uniqueSelectors(_ selectors: [String]) -> [String] {
        var seen = Set<String>()
        return selectors.filter { seen.insert($0).inserted }
    }

    private static func localWins(_ local: LocalAtom?, over remote: SiteCustomizationRecord, device: String) -> Bool {
        guard let local else { return false }            // 수정은 삭제를 이긴다(공유된 수정 유지)
        guard remote.payload != nil else { return true } // 이 Mac 의 수정은 공유된 삭제를 이긴다
        guard let edited = local.editedAt else { return false }
        return edited > remote.clock || (edited == remote.clock && device > remote.device)
    }

    // MARK: 형식

    static func scope(for owner: String) -> String {
        String(hex(SHA256.hash(data: Data("HanTool.siteCustomization|\(owner)".utf8))).prefix(32))
    }

    static func isValidOwner(_ owner: String) -> Bool {
        HanaEncryptedSyncStorage.isValidOwnerHash(owner)
    }

    static func shortHash(_ text: String) -> String {
        String(hex(SHA256.hash(data: Data(text.utf8))).prefix(32))
    }

    static func digest(_ payload: SiteCustomizationPayload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(payload)) ?? Data()
        return String(hex(SHA256.hash(data: data)).prefix(40))
    }

    static func key(for payload: SiteCustomizationPayload) -> String? {
        if let folder = payload.folder, payload.host == nil, payload.entry == nil, payload.page == nil,
           payload.selector == nil, payload.app == nil {
            return "f|\(folder.id)"
        }
        if let entry = payload.entry, let host = payload.host,
           payload.page == nil, payload.selector == nil, payload.app == nil, payload.folder == nil {
            return "s|\(host)|\(shortHash(entry.selector))"
        }
        if let page = payload.page, let selector = payload.selector, payload.entry == nil, payload.app == nil, payload.folder == nil {
            return "p|\(page)|\(shortHash(selector))"
        }
        if let app = payload.app, payload.host == nil, payload.entry == nil, payload.page == nil, payload.selector == nil,
           payload.folder == nil {
            return "a|\(app.id)"
        }
        return nil
    }

    static func isValid(_ payload: SiteCustomizationPayload, key: String) -> Bool {
        guard Self.key(for: payload) == key else { return false }
        if let app = payload.app { return isValidApp(app) }
        if let folder = payload.folder { return isValidFolder(folder) }
        if let entry = payload.entry, let host = payload.host {
            return BrowserPreferences.isValidAdHideHost(host) && BrowserPreferences.isValidAdHideSiteEntry(entry)
        }
        if let page = payload.page, let selector = payload.selector {
            return BrowserPreferences.isValidAdHideKey(page) && BrowserPreferences.isValidAdHideSelector(selector)
                && (payload.host.map { BrowserPreferences.isValidAdHideHost($0) } ?? true)
        }
        return false
    }

    static func isValidApp(_ app: SyncedAppAlias) -> Bool {
        isValidToken(app.id)
            && app.alias == app.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            && AddressSearchStore.aliasProblem(app.alias) == nil
            && isValidBundleIdentifier(app.bundleIdentifier)
            && app.displayName == sanitizedDisplayName(app.displayName)
    }

    static func isValidFolder(_ folder: SyncedFolderShortcut) -> Bool {
        guard isValidToken(folder.id), isValidRelativePath(folder.path) || isValidAbsolutePath(folder.path),
              folder.alias == folder.alias.trimmingCharacters(in: .whitespacesAndNewlines),
              AddressSearchStore.aliasProblem(folder.alias) == nil,
              folder.aliases.count <= AddressSearchStore.maxAliasesPerService else { return false }
        return folder.aliases.allSatisfy {
            $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) && AddressSearchStore.aliasProblem($0) == nil
        }
    }

    static func isValidBundleIdentifier(_ value: String) -> Bool {
        value.isEmpty || value.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]{0,154}$"#, options: .regularExpression) != nil
    }

    static func sanitizedDisplayName(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .replacingOccurrences(of: "/", with: "-")
        return String(filtered.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
    }

    static func isValidToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 64
            && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 }
    }

    private static func isHex(_ value: Substring, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    static func parseSiteKey(_ key: String) -> (host: String, hash: String)? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "s", BrowserPreferences.isValidAdHideHost(String(parts[1])),
              isHex(parts[2], length: 32) else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    static func parsePageKey(_ key: String) -> (page: String, hash: String)? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "p", BrowserPreferences.isValidAdHideKey(String(parts[1])),
              isHex(parts[2], length: 32) else { return nil }
        return (String(parts[1]), String(parts[2]))
    }

    static func parseAppKey(_ key: String) -> String? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "a", isValidToken(String(parts[1])) else { return nil }
        return String(parts[1])
    }

    static func parseFolderKey(_ key: String) -> String? {
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "f", isValidToken(String(parts[1])) else { return nil }
        return String(parts[1])
    }

    /// 공유 기록 하나를 검사한다. 맞지 않으면 무시만 한다(지우거나 덮어쓰지 않는다).
    static func validatedRecord(_ record: SiteCustomizationRecord) -> SiteCustomizationRecord? {
        guard record.v == 1, record.clock > 0, record.clock < maxClock, isValidToken(record.device),
              record.key.utf8.count <= 512 else { return nil }
        if let payload = record.payload {
            guard isValid(payload, key: record.key), let data = encode(record), data.count <= maxRecordBytes else { return nil }
            return record
        }
        let shaped = parseSiteKey(record.key) != nil || parsePageKey(record.key) != nil || parseAppKey(record.key) != nil
            || parseFolderKey(record.key) != nil
        return shaped ? record : nil
    }

    static func encode<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(value)
    }

    static func message(for error: HanaEncryptedSyncStorage.StorageError) -> String {
        switch error {
        case .authenticationFailed:
            return "동기화 암호가 맞지 않거나 이 Mac 키체인에 암호가 없어 맞추지 못했습니다. 위에서 동기화 암호를 다시 입력해 주세요. 이 Mac 의 설정과 공유 파일은 그대로입니다."
        case .folderUnavailable:
            return "공유 폴더를 찾거나 열 수 없어 맞추지 못했습니다. 위에서 폴더를 다시 선택해 주세요. 이 Mac 의 설정은 그대로입니다."
        case .invalidOwnerScope:
            return "암호화 공유 폴더가 설정되고 하나 계정이 확인되면 이어서 맞춥니다."
        case .inputTooLarge:
            return "공유 폴더의 파일 크기나 기기 수가 한도를 넘어 맞추지 못했습니다. 이 Mac 의 설정은 그대로입니다."
        case .invalidFormat:
            return "공유 폴더의 파일 형식이 맞지 않아 맞추지 못했습니다. 이 Mac 의 설정은 그대로입니다."
        case .ioFailed:
            return "공유 폴더를 읽거나 쓰지 못했습니다. 폴더 접근 권한과 여유 공간을 확인해 주세요. 이 Mac 의 설정은 그대로입니다."
        case .invalidPassphrase, .invalidNamespace, .invalidDeviceId, .cryptoFailed:
            return "암호화 처리 중 오류가 나 맞추지 못했습니다. 이 Mac 의 설정은 그대로입니다."
        }
    }

    private static func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func millis(_ seconds: Double) -> Int64? {
        guard seconds.isFinite, seconds > 0, seconds < Double(maxClock) / 1000 else { return nil }
        return Int64((seconds * 1000).rounded())
    }

    private static func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    // MARK: 기록 파일

    private func loadState() {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return }
        guard let data = try? Data(contentsOf: stateURL), data.count <= Self.maxStateBytes,
              let decoded = try? JSONDecoder().decode(SiteCustomizationSyncState.self, from: data),
              decoded.version == 1, Self.isValidToken(decoded.device) else {
            stateReadable = false
            status = .failed("사이트별 설정 동기화 기록을 읽지 못했습니다. 다시 켜면 기록을 따로 옮겨 두고 지우지 않는 합치기로 시작합니다.")
            return
        }
        state = decoded
        if gateHint == .allowed, let ownerHash = activeOwnerHash, isEnabled(ownerHash: ownerHash) {
            status = .ready
        }
    }

    private func saveState(_ next: SiteCustomizationSyncState) -> Bool {
        guard stateReadable else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(next), data.count <= Self.maxStateBytes else { return false }
        do {
            try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: stateURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateURL.path)
            state = next
            return true
        } catch {
            NSLog("[HttpsDown] failed to save site-customization-sync: \(error.localizedDescription)")
            return false
        }
    }

    /// 읽지 못한 기록은 지우지 않고 옆에 옮겨 둔다. 새 기록은 기준이 없으므로 다음 맞추기는 아무것도 지우지 않는다.
    private func moveDamagedStateAside() -> Bool {
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = stateURL.deletingLastPathComponent()
            .appendingPathComponent("site-customization-sync.damaged-\(stamp)-\(UUID().uuidString.prefix(8)).json")
        do {
            try FileManager.default.moveItem(at: stateURL, to: aside)
        } catch {
            return false
        }
        stateReadable = true
        state = SiteCustomizationSyncState()
        return true
    }
}
