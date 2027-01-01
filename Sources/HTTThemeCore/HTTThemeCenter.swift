import AppKit
import Combine
import OSLog

/// 사용자가 고를 수 있는 값(서버에도 이 값 그대로 저장한다). `auto`는 기기 OS가 밝으면 라이트, 어두우면 나이트다.
public enum HTTThemeSelection: String, CaseIterable, Sendable {
    case auto, light, night, ultron

    public init(_ palette: HTTPaletteID) { self = HTTThemeSelection(rawValue: palette.rawValue) ?? .auto }

    public var palette: HTTPaletteID? { HTTPaletteID(rawValue: rawValue) }

    public var displayName: String {
        switch self {
        case .auto: return "자동"
        case .light: return "라이트"
        case .night: return "나이트"
        case .ultron: return "울트론"
        }
    }

    /// 짧게 누르기 순환. 자동은 순환에 없으며 자동에서 첫 탭은 라이트다.
    public var next: HTTThemeSelection {
        switch self {
        case .light: return .night
        case .night: return .ultron
        case .auto, .ultron: return .light
        }
    }

    /// 저장값 → 선택. 예전 값(`friday`/`medium` → `light`, `jarvis`/`dark` → `night`)은 옮기고, 모르는 값은 `auto`.
    public static func fromStored(_ raw: String?) -> HTTThemeSelection {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return .auto }
        switch raw {
        case "friday", "medium": return .light
        case "jarvis", "dark": return .night
        default: return HTTThemeSelection(rawValue: raw) ?? .auto
        }
    }
}

/// 계정 연동 상태. 메뉴·설정에 그대로 보여 "계정 확인 불가"와 "로그인됨"을 구분한다.
public enum HTTThemeAccountStatus: Equatable, Sendable {
    case unknown, signedOut, signedIn, unavailable, unsupported, saveFailed

    public var label: String {
        switch self {
        case .unknown: return "계정 확인 전 · 이 Mac 설정"
        case .signedOut: return "하나 로그아웃 상태 · 이 Mac 설정"
        case .signedIn: return "놀이터 계정 테마와 연동 중"
        case .unavailable: return "계정 확인 불가 · 현재 화면 유지"
        case .unsupported: return "서버가 계정 테마를 아직 지원하지 않음 · 이 Mac 설정"
        case .saveFailed: return "계정에 저장하지 못함 · 이 Mac에만 임시 적용"
        }
    }
}

/// 한 번의 계정 읽기/쓰기 결과. `account`는 메모리에서만 비교하는 계정 구분값이며 저장하지 않는다.
public enum HTTAccountThemeResult: Equatable, Sendable {
    case signedIn(account: String, supportsTheme: Bool, theme: HTTThemeSelection?)
    case signedOut
    /// 요청 도중 로그인 계정이 바뀌었다. 결과를 적용하지 않고 다시 읽는다.
    case accountChanged
    case unavailable
}

/// 신뢰하는 놀이터 웹 세션으로 계정 설정을 읽고 쓰는 쪽(하나 패널). 반드시 한 번 끝나야 한다.
@MainActor
public protocol HTTAccountThemeTransport: AnyObject {
    func readAccountTheme() async -> HTTAccountThemeResult
    func writeAccountTheme(_ theme: HTTThemeSelection, expectedAccount: String) async -> HTTAccountThemeResult
}

/// 그리기 코드(AppKit `draw`, 정적 색 토큰)가 어디서든 읽는 현재 값. 메인 스레드에서 `HTTThemeCenter`만 바꾼다.
public enum HTTThemeSnapshot {
    nonisolated(unsafe) public fileprivate(set) static var app: HTTPaletteTokens = .light
    nonisolated(unsafe) public fileprivate(set) static var ccmb: HTTPaletteTokens = .light
}

/// 테마의 단일 원본. 이 Mac의 선택, 로그인한 계정의 테마, 두 값의 우선순위와 계정 동기화 순서를 소유한다.
///
/// - 계정 값은 메모리에만 두고 이 Mac의 저장값에 쓰지 않는다. 로그아웃·계정 전환 때 이전 계정 값은 남지 않는다.
/// - 서버 쓰기는 `select(_:)`(사용자가 직접 고른 경우)에서만 생기며, 고른 순간의 계정에만 보낸다.
/// - 읽기·쓰기는 한 번에 하나씩 처리하고, 그 사이 새 선택이나 새 문서가 생기면 늦은 결과를 버린다.
@MainActor
public final class HTTThemeCenter: ObservableObject {
    public static let shared = HTTThemeCenter(drivesSnapshot: true)

    /// 팔레트가 바뀐 직후(동기). AppKit 화면은 이 알림에서 색을 다시 입힌다.
    public static let didChangeNotification = Notification.Name("HTTThemeCenterDidChange")
    /// 계정 저장이 서버에서 확인된 직후.
    public static let accountThemeSavedNotification = Notification.Name("HTTThemeCenterAccountThemeSaved")

    static let selectionKey = "HTTThemeSelection"
    static let unifiedKey = "HTTThemeUnifiedSelection"

    private struct Account: Equatable {
        let key: String
        var theme: HTTThemeSelection?
        /// 계정 값보다 우선하는 이번 로그인 동안의 선택: 저장 중/저장 실패한 값.
        var override: HTTThemeSelection?
    }

    private struct PendingWrite {
        let theme: HTTThemeSelection
        let account: String
        let sequence: Int
    }

    private let defaults: UserDefaults
    private var localChoice: HTTThemeSelection
    private var ccmbLegacy: HTTPaletteID?
    private var account: Account?
    private var autoPaletteID: HTTPaletteID = .light
    /// `auto` 판단에 쓰는 이 Mac의 OS 밝기 공급원.
    private let systemIsDark: @MainActor () -> Bool
    private var appearanceKVO: NSKeyValueObservation?
    private var appearanceObservers: [NSObjectProtocol] = []

    private weak var transport: HTTAccountThemeTransport?
    /// 첫 갱신 요청 때 연결 통로를 만든다(아직 준비할 수 없으면 nil).
    public var transportProvider: (@MainActor () -> HTTAccountThemeTransport?)?
    private var documentEpoch = 0
    private var writeSequence = 0
    private var pendingWrite: PendingWrite?
    private var refreshRequested = false
    private var busy = false
    private let drivesSnapshot: Bool
    private var lastLoggedState = ""
    private static let logger = Logger(subsystem: "com.local.screentranslator", category: "ThemeSync")

    @Published public private(set) var status: HTTThemeAccountStatus = .unknown
    /// 선택·팔레트·상태가 바뀔 때마다 증가한다.
    @Published public private(set) var revision = 0

    public init(defaults: UserDefaults = .standard, systemIsDark: (@MainActor () -> Bool)? = nil, drivesSnapshot: Bool = false) {
        self.defaults = defaults
        self.drivesSnapshot = drivesSnapshot
        self.systemIsDark = systemIsDark ?? { HTTThemeCenter.systemPrefersDark() }
        let stored = defaults.string(forKey: Self.selectionKey)
        localChoice = HTTThemeSelection.fromStored(stored)
        if stored != localChoice.rawValue { defaults.set(localChoice.rawValue, forKey: Self.selectionKey) }
        self.autoPaletteID = Self.autoPalette(systemIsDark: self.systemIsDark())
        observeSystemAppearance()
        updateSnapshots()
    }

    // MARK: - 현재 값

    /// 화면에 표시하는 선택값(계정 > 이 Mac).
    public var selection: HTTThemeSelection {
        if let account {
            if let override = account.override { return override }
            if let theme = account.theme { return theme }
        }
        return localChoice
    }

    public var paletteID: HTTPaletteID {
        // `auto`는 캐시를 믿지 않고 매번 현재 OS 밝기로 계산한다(알림을 놓쳐도 맞는다).
        selection.palette ?? Self.autoPalette(systemIsDark: systemIsDark())
    }

    /// 서버 현황(CCMB)의 팔레트. 로그인 계정을 확인하기 전(오프라인·로그아웃)이고 업데이트 뒤 직접 고른 적이 없으면
    /// CCMB의 예전 선택을 그대로 둔다. 그 밖에는 앱 전체와 같다.
    public var ccmbPaletteID: HTTPaletteID {
        if account == nil, !defaults.bool(forKey: Self.unifiedKey), let ccmbLegacy { return ccmbLegacy }
        return paletteID
    }

    /// 서버 현황에 표시하는 선택값(`ccmbPaletteID`와 같은 우선순위).
    public var ccmbSelection: HTTThemeSelection {
        if account == nil, !defaults.bool(forKey: Self.unifiedKey), let ccmbLegacy { return HTTThemeSelection(ccmbLegacy) }
        return selection
    }

    public var isAccountLinked: Bool { account != nil }

    /// 계정 값이 있거나 사용자가 이 Mac에서 직접 고른 뒤에만 하나 웹 화면에도 같은 테마를 보인다.
    /// 그 전에는 웹 화면의 예전 선택을 그대로 둔다.
    public var hasUnifiedChoice: Bool {
        if let account, account.override != nil || account.theme != nil { return true }
        return defaults.bool(forKey: Self.unifiedKey)
    }

    public func registerCCMBLegacy(_ palette: HTTPaletteID?) {
        guard ccmbLegacy != palette else { return }
        ccmbLegacy = palette
        publish()
    }

    // MARK: - 사용자 선택

    /// 사용자가 테마를 직접 고른 경우에만 호출한다.
    public func select(_ choice: HTTThemeSelection) {
        if choice == .auto {
            autoPaletteID = Self.autoPalette(systemIsDark: systemIsDark())
        }
        localChoice = choice
        defaults.set(choice.rawValue, forKey: Self.selectionKey)
        defaults.set(true, forKey: Self.unifiedKey)
        if var account {
            writeSequence += 1
            account.override = choice
            self.account = account
            pendingWrite = PendingWrite(theme: choice, account: account.key, sequence: writeSequence)
        }
        publish()
        pump()
    }

    // MARK: - 계정 동기화

    public func attach(transport: HTTAccountThemeTransport) {
        self.transport = transport
        requestAccountRefresh()
    }

    public func requestAccountRefresh() {
        refreshRequested = true
        if transport == nil, let made = transportProvider?() { transport = made }
        pump()
    }

    /// 하나 문서가 바뀌기 시작했다. 이전 문서에서 보낸 요청의 결과는 버린다.
    public func accountDocumentWillChange() {
        documentEpoch += 1
    }

    private func pump() {
        guard !busy, let transport else { return }
        if let write = pendingWrite {
            pendingWrite = nil
            busy = true
            let epoch = documentEpoch
            Task { @MainActor [weak self] in
                let result = await transport.writeAccountTheme(write.theme, expectedAccount: write.account)
                guard let self else { return }
                self.busy = false
                self.finishWrite(result, write: write, epoch: epoch)
                self.pump()
            }
        } else if refreshRequested {
            refreshRequested = false
            busy = true
            let epoch = documentEpoch
            let sequence = writeSequence
            Task { @MainActor [weak self] in
                let result = await transport.readAccountTheme()
                guard let self else { return }
                self.busy = false
                self.finishRead(result, epoch: epoch, sequence: sequence)
                self.pump()
            }
        }
    }

    private func finishRead(_ result: HTTAccountThemeResult, epoch: Int, sequence: Int) {
        // 읽는 동안 문서가 바뀌었거나 사용자가 새로 골랐으면 옛 결과다.
        guard epoch == documentEpoch else { return }
        guard sequence == writeSequence else { refreshRequested = true; return }
        switch result {
        case let .signedIn(key, supportsTheme, theme):
            guard supportsTheme else {
                account = nil
                pendingWrite = nil
                status = .unsupported
                break
            }
            if var current = account, current.key == key {
                // 서버(`auto` 포함)가 이긴다.
                current.override = nil
                current.theme = theme
                account = current
            } else {
                account = Account(key: key, theme: theme, override: nil)
                pendingWrite = nil
            }
            status = .signedIn
        case .signedOut:
            account = nil
            pendingWrite = nil
            status = .signedOut
        case .accountChanged:
            account = nil
            pendingWrite = nil
            status = .unknown
            refreshRequested = true
        case .unavailable:
            status = .unavailable
        }
        publish()
    }

    private func finishWrite(_ result: HTTAccountThemeResult, write: PendingWrite, epoch: Int) {
        guard epoch == documentEpoch, write.sequence == writeSequence, account?.key == write.account else {
            refreshRequested = true
            return
        }
        switch result {
        case let .signedIn(key, true, theme) where key == write.account && theme == write.theme:
            account?.theme = theme
            account?.override = nil
            status = .signedIn
            publish()
            NotificationCenter.default.post(name: Self.accountThemeSavedNotification, object: self)
        case .signedOut:
            account = nil
            status = .signedOut
            publish()
        case .accountChanged:
            account = nil
            status = .unknown
            refreshRequested = true
            publish()
        case .signedIn, .unavailable:
            // 자동 재시도하지 않는다. 다음에 서버 값을 읽으면 계정 값으로 돌아간다.
            status = .saveFailed
            publish()
        }
    }

    // MARK: - 반영

    private func publish() {
        updateSnapshots()
        // 계정 정보 없이 상태와 팔레트 이름만 남긴다.
        let state = "status=\(String(describing: status)) palette=\(paletteID.rawValue) ccmb=\(ccmbPaletteID.rawValue)"
        if drivesSnapshot, state != lastLoggedState {
            lastLoggedState = state
            Self.logger.notice("\(state, privacy: .public)")
        }
        revision &+= 1
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
    }

    private func updateSnapshots() {
        guard drivesSnapshot else { return }
        HTTThemeSnapshot.app = paletteID.tokens
        HTTThemeSnapshot.ccmb = ccmbPaletteID.tokens
    }

    // MARK: - OS 밝기를 따르는 자동 테마

    /// 기기 OS가 어두우면 나이트, 밝으면 라이트. 울트론은 고르지 않는다.
    public nonisolated static func autoPalette(systemIsDark: Bool) -> HTTPaletteID {
        systemIsDark ? .night : .light
    }

    /// 앱 수준의 유효 외관 = OS 설정. 창·메뉴·웹 보기에 입힌 테마 외관은 여기에 영향이 없다
    /// (`NSApp.appearance`를 지정하면 강제 값을 OS로 오인하므로 지정하지 않는다).
    public static func systemPrefersDark() -> Bool {
        NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// OS 밝기 전환은 즉시, 앱 복귀·잠자기 해제에서도 다시 계산한다.
    private func observeSystemAppearance() {
        appearanceKVO = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshAutoPalette() }
        }
        let sources: [(NotificationCenter, Notification.Name)] = [
            (.default, NSApplication.didBecomeActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
        ]
        for (center, name) in sources {
            appearanceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshAutoPalette() }
            })
        }
    }

    public func refreshAutoPalette() {
        let next = Self.autoPalette(systemIsDark: systemIsDark())
        guard next != autoPaletteID else { return }
        autoPaletteID = next
        if selection == .auto {
            publish()
        }
    }
}
