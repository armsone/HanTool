import AppKit
import Combine
import CryptoKit
import WebKit

/// 라운지 화면의 상태. 모든 서버 응답은 요청을 보낸 계정(`epoch`)이 그대로일 때만 적용한다.
/// 사용자가 게시·답글·삭제를 누르거나 전용 공유 분류에 직접 넣은 것만 서버로 보낸다. 지금 보는 페이지 주소는 보내지 않는다.
@MainActor
final class LoungeStore: NSObject, ObservableObject, WKHTTPCookieStoreObserver {
    enum Session: Equatable { case checking, signedOut, signedIn, unreachable }
    enum Community: Equatable { case loading, ready, unsupported, failed(String) }

    struct Notice: Equatable {
        var text: String
        var isError: Bool
    }

    /// 추천: 즐겨찾기 분류를 그 시점 그대로 붙인 모음, 또는 사이트 하나. 이유는 선택이다.
    struct Recommendation: Equatable {
        /// nil = 사이트 하나 추천.
        var categoryID: UUID?
        var title: String
        var links: [LoungeLink]
        /// 공개할 수 없어 뺀 항목 수.
        var skipped: Int
        var note = ""
        /// 분류를 올릴 때 보여 준 항목. 올린 뒤 계속 반영할 때 이 항목만 승인한다.
        var approvals: [LoungeShelfBinding.Approval] = []
    }

    struct Draft: Equatable {
        var kind: LoungeThreadKind = .thought
        var text = ""
        var link = ""
        var linkTitle = ""

        var isEmpty: Bool { text.isEmpty && link.isEmpty }
    }

    struct ReplyDraft: Equatable {
        var isOpen = false
        var text = ""
        var link = ""
        var linkTitle = ""
    }

    /// 내 한마디를 고치는 중인 내용. 새 글 초안(`draft`)과 따로 둔다.
    struct PostEdit: Equatable {
        var id: String
        var draft: Draft
        /// 고치기 시작할 때의 링크. 그대로면 보내지 않아 서버의 링크를 유지한다.
        var originalLink: String
        /// 붙은 링크 수. 둘 이상이면 링크는 바꾸지 않는다.
        var linkCount: Int
    }

    @Published private(set) var isOpen = false
    /// 추가 브라우저 창이 라운지를 보이는 중인 수. 주 창의 `isOpen` 과 따로 세며, 하나라도 보이면 주기 갱신·계정 확인을 이어 간다.
    private var extraPresenters = 0
    private var isShownAnywhere: Bool { isOpen || extraPresenters > 0 }
    @Published var isExpanded = false
    @Published private(set) var session: Session = .checking
    @Published private(set) var community: Community = .loading
    @Published private(set) var account: LoungeAccount?
    @Published private(set) var threads: [LoungeThread] = []
    @Published private(set) var weather: LoungeWeather?
    @Published private(set) var weatherMessage = ""
    @Published private(set) var isLocating = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var notice: Notice?
    @Published private(set) var shelfProblem: String?
    @Published private(set) var shelfRevision = 0
    @Published private(set) var sending: Set<String> = []
    /// 작성 칸에 초점을 옮겨 달라는 요청 번호.
    @Published private(set) var composeRequest = 0
    @Published var draft = Draft()
    @Published var recommendation: Recommendation?
    @Published var replyDrafts: [String: ReplyDraft] = [:]
    @Published var postEdit: PostEdit?
    /// 끌고 있는 모음의 미리보기 순서. 놓기 전에는 저장하지 않는다.
    struct CollectionDrag: Equatable {
        let token = UUID()
        let ref: String
        /// 끌기를 시작한 계정 세대. 계정이 바뀌면 저장하지 않는다.
        let epoch: Int
        let start: [String]
        var order: [String]
    }

    @Published private(set) var collectionDrag: CollectionDrag?
    /// 화면에 적용한 공유 모음 접기·순서(서버 확인값에 아직 저장 중인 변경을 얹은 것).
    @Published private(set) var collectionLayout = LoungeCollectionLayout()
    /// 서버가 보기 설정을 계정에 저장하는지. 아니면 접기는 이 화면에서만 유지하고 순서는 바꾸지 않는다.
    @Published private(set) var savesCollectionLayout = false
    var collapsedCollections: Set<String> { Set(collectionLayout.collapsed) }
    /// 왼쪽 모아보기 화면(앱이 붙인다). 계정이 바뀌면 비운다.
    var reader: LoungeReaderHost?
    /// 라운지가 닫혀 있을 때도 공개·실패를 알려 준다.
    var onNotice: ((String) -> Void)?
    /// false: 돌아갈 페이지가 없어 라운지를 닫지 않는다.
    var canClose: () -> Bool = { true }
    /// 사용자의 닫기 동작(머리글 버튼·Esc). 돌아갈 페이지가 없을 때의 처리는 앱이 정한다.
    var onUserClose: (() -> Void)?

    let origin: LoungeOrigin
    let shelf: LoungeShelf
    private let transport: LoungeTransport
    private let preferences: BrowserPreferences
    private let defaults: UserDefaults
    private let locate: @MainActor () async -> LoungeRegion?
    private var epoch = 0
    private var refreshAgain = false
    private var weatherAt = Date.distantPast
    /// 같은 내용의 재시도는 같은 식별자를 써 중복 게시를 막는다.
    private var pendingIDs: [String: (signature: String, id: String)] = [:]
    private var draftOwner: String?
    private var draftStash: [String: (Draft, Recommendation?, [String: ReplyDraft], PostEdit?)] = [:]
    /// 모음마다 이 Mac 의 연속 시계로 정한 만료 시점. 벽시계를 바꾸거나 잠들어도 서버가 정한 남은 시간을 따른다.
    private var deadlines: [String: ContinuousClock.Instant] = [:]
    private var expiryTask: Task<Void, Never>?
    private var noticeGeneration: UInt64 = 0
    private var noticeDismissTask: Task<Void, Never>?
    /// 직접 올리기가 성공한 횟수. 그보다 먼저 요청한 목록으로는 공유 분류를 맞추지 않는다.
    private var shareWrites = 0
    /// 서버가 마지막으로 확인해 준 보기 설정.
    private var confirmedLayout = LoungeCollectionLayout()
    /// 아직 저장하지 못한 변경.
    private var pendingCollapsed: [String]?
    private var pendingOrder: [String]?
    private var isSavingLayout = false
    /// 보기 설정을 바꾸거나 저장이 끝날 때마다 늘린다. 그 전에 요청한 목록의 설정은 적용하지 않는다.
    private var layoutRevision = 0
    /// 점검에서만 바꾼다.
    var clock: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var observers: Set<AnyCancellable> = []
    private var observedCookieStore: WKHTTPCookieStore?
    private var cookieCheckScheduled = false

    private static let feedInterval: TimeInterval = 60
    private static let weatherInterval: TimeInterval = 30 * 60

    init(transport: LoungeTransport, origin: LoungeOrigin, preferences: BrowserPreferences, directory: URL,
         defaults: UserDefaults, locate: @escaping @MainActor () async -> LoungeRegion?) {
        self.transport = transport
        self.origin = origin
        self.preferences = preferences
        self.defaults = defaults
        self.locate = locate
        self.shelf = LoungeShelf(directory: directory, preferences: preferences)
        super.init()

        preferences.onUserPlacement = { [weak self] before, after in self?.userPlaced(before: before, after: after) }
        // 공유 분류의 구성이 바뀌면(빼기·삭제 포함) 서버에도 반영한다.
        preferences.$bookmarks.map { _ in () }.merge(with: preferences.$categories.map { _ in () })
            .dropFirst(2)
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.shelf.isEmpty else { return }
                    self.shelf.prune()
                    self.shelfRevision += 1
                    if self.shelf.needsSync { Task { await self.refresh() } }
                }
            }
            .store(in: &observers)
    }

    /// 앱에서만 부른다: 주기 갱신·로그인 변화·남은 공개 해제를 이어받는다. 패널이 닫혀 있고 반영할 것이 없으면 통신하지 않는다.
    func start(cookieStore: WKHTTPCookieStore) {
        bindCookieStore(cookieStore)
        HanstreePlaygroundStore.shared.$activeStore
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] newStore in
                MainActor.assumeIsolated { self?.handleStoreSwitch(newStore) }
            }
            .store(in: &observers)
        Timer.publish(every: Self.feedInterval, tolerance: 5, on: .main, in: .common).autoconnect()
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.pruneExpired()
                    guard let self, self.isShownAnywhere, NSApp.isActive else { return }
                    Task { await self.refresh() }
                }
            }
            .store(in: &observers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.pruneExpired() }
            }
            .store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .throttle(for: .seconds(10), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isShownAnywhere || self.shelf.needsSync else { return }
                    Task { await self.refresh() }
                }
            }
            .store(in: &observers)
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.shelf.needsSync else { return }
            Task { await self.refresh() }
        }
    }

    private func bindCookieStore(_ cookieStore: WKHTTPCookieStore) {
        guard observedCookieStore !== cookieStore else { return }
        observedCookieStore?.remove(self)
        observedCookieStore = cookieStore
        cookieStore.add(self)
    }

    private func handleStoreSwitch(_ newStore: WKWebsiteDataStore) {
        bindCookieStore(newStore.httpCookieStore)
        epoch &+= 1
        dismissNotice()
        account = nil
        threads = []
        session = .checking
        reader?.reset()
        if isShownAnywhere || shelf.needsSync {
            Task { await self.refresh() }
        }
    }

    /// 로그인·로그아웃·계정 전환의 계기. 쿠키 내용은 읽지 않는다.
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor [weak self] in self?.scheduleAccountCheck() }
    }

    private func scheduleAccountCheck() {
        guard !cookieCheckScheduled, isShownAnywhere || shelf.needsSync else { return }
        cookieCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.cookieCheckScheduled = false
            Task { await self.checkAccount() }
        }
    }

    /// 계정이 그대로면 아무것도 다시 받지 않는다.
    func checkAccount() async {
        let before = account
        let mine = epoch
        let response = await transport.identity()
        guard mine == epoch else { return }
        if case .ok(let current, _) = response, current.key == before?.key, session == .signedIn { return }
        await refresh()
    }

    // MARK: - 열기 · 닫기

    func open() {
        pruneExpired()
        guard !isOpen else { return }
        isOpen = true
        // 닫혀 있는 동안 계정이 바뀌었을 수 있으므로 확인한 뒤에 보여 준다.
        session = .checking
        Task { await refresh() }
    }

    /// 추가 브라우저 창이 자기 화면에 라운지를 보일 때(창마다 한 번). 주 창의 열림 상태(`isOpen`)는 건드리지 않는다.
    func windowDidPresent() {
        pruneExpired()
        extraPresenters += 1
        if !isOpen { session = .checking }
        Task { await refresh() }
    }

    /// 추가 브라우저 창이 라운지를 걷거나 닫힐 때(`windowDidPresent` 와 짝).
    func windowDidDismiss() {
        extraPresenters = max(0, extraPresenters - 1)
    }

    func close() {
        guard canClose() else { return }
        isOpen = false
        isExpanded = false
    }

    func dismissNotice() {
        noticeDismissTask?.cancel()
        noticeDismissTask = nil
        noticeGeneration &+= 1
        notice = nil
    }

    private func showNotice(_ text: String, isError: Bool) {
        noticeDismissTask?.cancel()
        noticeGeneration &+= 1
        let mine = noticeGeneration
        notice = Notice(text: text, isError: isError)
        noticeDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5), clock: .continuous)
            guard !Task.isCancelled, let self, self.noticeGeneration == mine else { return }
            self.notice = nil
            self.noticeDismissTask = nil
        }
        if !isOpen { onNotice?(text) }
    }

    private func say(_ text: String) {
        showNotice(text, isError: false)
    }
    private func warn(_ text: String) {
        showNotice(text, isError: true)
    }

    // MARK: - 읽기

    func refresh(force: Bool = false) async {
        if force { weatherAt = .distantPast }
        if isRefreshing { refreshAgain = true; return }
        isRefreshing = true
        defer { isRefreshing = false }
        var rounds = 0
        repeat {
            refreshAgain = false
            await pass()
            rounds += 1
        } while refreshAgain && rounds < 3
    }

    private func pass() async {
        // 연결이 없어도 기간이 끝난 모음은 먼저 거둔다.
        pruneExpired()
        let mine = epoch
        let response = await transport.identity()
        guard mine == epoch, adopt(response) else { return }
        guard isShownAnywhere else { await loadCommunity(); return }
        // 날씨는 라운지 서버 상태와 관계없이 따로 채운다(모아보기는 원본 화면이 스스로 갱신한다).
        async let feed: Void = loadCommunity()
        async let dashboard: Void = loadDashboard()
        _ = await (feed, dashboard)
    }

    /// 계정 확인 결과를 반영한다. 로그인된 계정이 확인되면 true.
    private func adopt(_ response: LoungeResponse) -> Bool {
        switch response {
        case .ok(let current, _):
            if account?.key != current.key { switchAccount(current) } else { account = current }
            session = .signedIn
            return true
        case .signedOut:
            switchAccount(nil)
            session = .signedOut
            // 로그인 상태의 기준은 중앙 놀이터 세션 하나다: 라운지가 로그아웃으로 보면 서버에 다시 확인해 모두 함께 맞춘다.
            HanstreePlaygroundStore.shared.requestReverification()
        case .accountChanged:
            refreshAgain = true
            HanstreePlaygroundStore.shared.requestReverification(minimumSpacing: 5)
        case .unavailable, .unsupported, .rejected:
            if account == nil {
                session = .unreachable
            } else {
                session = .signedIn
                warn("서버에 연결하지 못해 이전 내용을 보여 줍니다.")
            }
        }
        return false
    }

    /// 계정이 바뀌거나 로그아웃하면 이전 계정의 글·작성 중인 내용·날씨를 화면에서 지운다.
    /// 작성 중인 내용은 그 계정 몫으로만 메모리에 보관해, 같은 계정이 돌아오면 돌려준다.
    private func switchAccount(_ next: LoungeAccount?) {
        epoch += 1
        if let owner = draftOwner, owner != next?.key {
            draftStash[owner] = (draft, recommendation, replyDrafts, postEdit)
            draft = Draft()
            recommendation = nil
            replyDrafts = [:]
            postEdit = nil
            draftOwner = nil
        }
        if let key = next?.key {
            // 로그인 확인 전에 붙여 둔 내용이 있으면 그것을 우선한다.
            if draft.isEmpty, recommendation == nil, let kept = draftStash[key] { (draft, recommendation, replyDrafts, postEdit) = kept }
            draftStash[key] = nil
            draftOwner = key
        }
        if account?.key != next?.key { reader?.reset() }
        account = next
        threads = []
        deadlines = [:]
        expiryTask?.cancel()
        weather = nil
        weatherMessage = ""
        dismissNotice()
        shelfProblem = nil
        collectionDrag = nil
        collectionLayout = LoungeCollectionLayout()
        confirmedLayout = LoungeCollectionLayout()
        savesCollectionLayout = false
        pendingCollapsed = nil
        pendingOrder = nil
        isSavingLayout = false
        pendingIDs = [:]
        sending = []
        isLocating = false
        community = .loading
        weatherAt = .distantPast
    }

    private func loadCommunity() async {
        for _ in 0..<2 {
            guard let account else { return }
            let mine = epoch
            // 보내기 전 시각을 기준으로 삼아, 늦은 응답 때문에 기한이 뒤로 밀리지 않게 한다.
            let asked = clock()
            let writes = shareWrites
            let revision = layoutRevision
            let response = await transport.send(.feed, expected: account.key)
            guard mine == epoch else { return }
            switch response {
            case .ok(_, let body):
                guard let feed = try? JSONDecoder().decode(LoungeFeed.self, from: body), feed.viewer.accountKey == account.key else {
                    fail("라운지 자료 형식을 읽지 못했습니다.")
                    return
                }
                var next: [String: ContinuousClock.Instant] = [:]
                if let serverNow = feed.now {
                    for share in feed.shares {
                        guard let expires = share.expiresAt else { continue }
                        next[share.ref] = asked.advanced(by: .milliseconds(Int64(max(0, expires - serverNow))))
                    }
                }
                deadlines = next
                adoptLayout(feed.collectionLayout, requestedAt: revision)
                let merged = LoungeThread.merged(feed).filter { !isExpired($0.ref) }
                if merged != threads { threads = merged }
                scheduleExpiry()
                community = .ready
                if writes != shareWrites { refreshAgain = true; return }
                if await syncShelf(account: account.key, serverShareIDs: Set(feed.myShareIds),
                                   expiredShareIDs: Set(feed.myExpiredShareIds ?? [])) { continue }
            case .unsupported:
                community = .unsupported
                threads = []
            case .signedOut, .accountChanged:
                _ = adopt(response)
            case .rejected(_, let message):
                fail(message)
            case .unavailable:
                fail("라운지에 연결하지 못했습니다.")
            }
            return
        }
    }

    // MARK: - 공유 모음 보기 설정

    /// 저장 중이거나 요청한 뒤에 설정이 바뀌었으면 늦은 값이므로 버린다.
    private func adoptLayout(_ layout: LoungeCollectionLayout?, requestedAt revision: Int) {
        guard revision == layoutRevision, !isSavingLayout, pendingCollapsed == nil, pendingOrder == nil else { return }
        savesCollectionLayout = layout != nil
        guard let layout else { return }
        confirmedLayout = layout
        if collectionLayout != layout { collectionLayout = layout }
    }

    func setCollection(_ ref: String, collapsed: Bool) {
        guard session == .signedIn, account != nil, collapsedCollections.contains(ref) != collapsed else { return }
        var next = collectionLayout.collapsed.filter { $0 != ref }
        if collapsed { next.append(ref) }
        next = LoungeCollectionLayout.bounded(next, keeping: Set(threads.map(\.ref)))
        collectionLayout.collapsed = next
        guard savesCollectionLayout else { return }
        pendingCollapsed = next
        queueLayoutSave()
    }

    /// `visible` 은 지금 화면의 모음 순서. 위는 -1, 아래는 1.
    func moveCollection(_ ref: String, by offset: Int, visible: [String]) {
        guard session == .signedIn, account != nil, savesCollectionLayout,
              let next = collectionLayout.moving(ref, by: offset, visible: visible) else { return }
        collectionLayout.order = next
        pendingOrder = next
        queueLayoutSave()
    }

    /// 끌기를 시작한다. `visible` 은 지금 화면의 모음 순서. 순서를 저장할 수 없으면 nil.
    func beginCollectionDrag(_ ref: String, visible: [String]) -> UUID? {
        guard session == .signedIn, account != nil, savesCollectionLayout,
              visible.contains(ref), threads.contains(where: { $0.ref == ref }) else { return nil }
        let drag = CollectionDrag(ref: ref, epoch: epoch, start: visible, order: visible)
        collectionDrag = drag
        return drag.token
    }

    /// 끄는 모음을 `target` 자리로 옮겨 보인다(화면만 바꾼다). 순서가 바뀌었으면 true.
    @discardableResult
    func moveCollectionDrag(_ token: UUID, to target: String) -> Bool {
        guard var drag = collectionDrag, drag.token == token, drag.ref != target,
              let from = drag.order.firstIndex(of: drag.ref), let to = drag.order.firstIndex(of: target) else { return false }
        drag.order.remove(at: from)
        drag.order.insert(drag.ref, at: to)
        collectionDrag = drag
        return true
    }

    /// 놓으면(`commit`) 마지막 순서를 한 번만 저장하고, 취소하면 미리보기를 버린다.
    func endCollectionDrag(_ token: UUID, commit: Bool) {
        guard let drag = collectionDrag, drag.token == token else { return }
        collectionDrag = nil
        guard commit, drag.epoch == epoch, session == .signedIn, account != nil, savesCollectionLayout,
              drag.order != drag.start else { return }
        // 끄는 사이에 사라진 모음은 뺀다.
        let present = Set(threads.map(\.ref))
        let next = collectionLayout.reordered(drag.order.filter { present.contains($0) })
        guard next != collectionLayout.order else { return }
        collectionLayout.order = next
        pendingOrder = next
        queueLayoutSave()
    }

    private func queueLayoutSave() {
        layoutRevision += 1
        Task { await saveLayout() }
    }

    /// 한 번에 하나만 보내 순서를 지킨다. 보내는 동안 쌓인 변경은 마지막 값만 이어 보낸다.
    private func saveLayout() async {
        guard !isSavingLayout, let account else { return }
        let mine = epoch
        isSavingLayout = true
        while pendingCollapsed != nil || pendingOrder != nil {
            let collapsed = pendingCollapsed
            let order = pendingOrder
            var payload: [String: Any] = [:]
            if let collapsed { payload["collapsed"] = collapsed }
            if let order { payload["order"] = order }
            var response = LoungeResponse.unavailable
            if let body = try? JSONSerialization.data(withJSONObject: payload) {
                response = await transport.send(.layout(body), expected: account.key)
            }
            // 계정이 바뀌었으면 새 계정의 상태를 건드리지 않는다.
            guard mine == epoch else { return }
            layoutRevision += 1
            guard case .ok(_, let data) = response,
                  let reply = try? JSONDecoder().decode(LoungeLayoutReply.self, from: data) else {
                await discardLayoutChanges(response)
                return
            }
            confirmedLayout = reply.collectionLayout
            if pendingCollapsed == collapsed { pendingCollapsed = nil }
            if pendingOrder == order { pendingOrder = nil }
            collectionLayout = LoungeCollectionLayout(collapsed: pendingCollapsed ?? confirmedLayout.collapsed,
                                                      order: pendingOrder ?? confirmedLayout.order)
        }
        isSavingLayout = false
    }

    /// 저장에 실패하면 나중에 낡은 값을 다시 보내지 않도록 버리고, 서버 값을 다시 받는다.
    private func discardLayoutChanges(_ response: LoungeResponse) async {
        pendingCollapsed = nil
        pendingOrder = nil
        isSavingLayout = false
        collectionLayout = confirmedLayout
        if case .signedOut = response {
            _ = adopt(response)
            return
        }
        let mine = epoch
        await refresh()
        guard mine == epoch else { return }
        let message: String
        if case .rejected(_, let reason) = response { message = reason } else { message = "서버의 응답을 확인하지 못했습니다." }
        warn("모음의 접기·순서를 저장하지 못했을 수 있습니다. \(message) 화면을 확인한 뒤 다시 눌러 주세요.")
    }

    // MARK: - 공유 기간

    /// 공유 모음의 남은 기간 표시(예: `7일 남음`, `6일 남음`, `1일 남음`). 만료 시각 정보가 없는 이전 서버 응답이면 nil.
    func remainingLabel(for thread: LoungeThread, at now: ContinuousClock.Instant? = nil) -> String? {
        guard thread.kind == .collection, let deadline = deadlines[thread.ref] else { return nil }
        let remaining = (now ?? clock()).duration(to: deadline)
        guard remaining > .zero else { return "만료됨" }
        let seconds = remaining.components.seconds + (remaining.components.attoseconds > 0 ? 1 : 0)
        let days = (seconds + 86_399) / 86_400
        return "\(days)일 남음"
    }

    private func isExpired(_ ref: String) -> Bool {
        deadlines[ref].map { clock() >= $0 } ?? false
    }

    /// 받아 둔 화면에서 기간이 끝난 라운지 모음만 거둔다. 내 즐겨찾기와 담아 둔 사본은 건드리지 않는다.
    func pruneExpired() {
        let live = threads.filter { !isExpired($0.ref) }
        let removed = live.count != threads.count
        if removed { threads = live }
        scheduleExpiry()
        if removed, isShownAnywhere || shelf.needsSync { Task { await self.refresh() } }
    }

    /// 다음 만료 시점에 한 번만 깨어난다(앱이 켜져 있는 동안).
    private func scheduleExpiry() {
        expiryTask?.cancel()
        guard let next = threads.compactMap({ deadlines[$0.ref] }).min() else { return }
        let wait = max(.milliseconds(50), clock().duration(to: next))
        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: wait, clock: .continuous)
            guard !Task.isCancelled else { return }
            self?.pruneExpired()
        }
    }

    private func fail(_ message: String) {
        if community == .ready { warn("\(message) 이전 내용을 보여 줍니다.") } else { community = .failed(message) }
    }

    /// 서버의 공유 분류를 맞춘다. 서버 내용이 바뀌었으면 true.
    private func syncShelf(account key: String, serverShareIDs: Set<String>, expiredShareIDs: Set<String>) async -> Bool {
        let mine = epoch
        var changed = false
        for plan in shelf.plans(account: key, serverShareIDs: serverShareIDs, expiredShareIDs: expiredShareIDs) {
            switch plan {
            case .expired(let shareID):
                noteExpiry(account: key, shareID: shareID)
            case .removedElsewhere(let shareID):
                shelf.stop(account: key, shareID: shareID)
                shelfRevision += 1
                say("다른 곳에서 공유를 해제해 이 Mac의 계속 반영을 멈췄습니다. 다시 올리려면 직접 올리거나 항목별로 공개를 눌러 주세요.")
            case .publish(let shareID, let body, let signature):
                // 앞선 요청을 기다리는 동안 해제했으면 보내지 않는다.
                guard shelf.binding(account: key, shareID: shareID) != nil else { continue }
                let response = await transport.send(.share(body), expected: key)
                guard mine == epoch else { return false }
                if case .rejected(410, _) = response { noteExpiry(account: key, shareID: shareID); continue }
                guard case .ok(_, let data) = response else { shelfProblem = shelfFailure(response); continue }
                changed = true
                // 보내는 사이에 해제했으면 방금 올라간 것을 내린다.
                guard shelf.binding(account: key, shareID: shareID) != nil else {
                    _ = await transport.send(.unshare(id: shareID), expected: key)
                    guard mine == epoch else { return false }
                    continue
                }
                shelf.markPublished(account: key, shareID: shareID, signature: signature)
                shelfProblem = nil
                shelfRevision += 1
                // 서버가 같은 내용이라고 답하면 알릴 변화가 없다.
                if ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["changed"] as? Bool != false {
                    say("라운지 공유 분류의 변경을 공개했습니다.")
                }
            case .unpublish(let shareID):
                let response = await transport.send(.unshare(id: shareID), expected: key)
                guard mine == epoch else { return false }
                if case .rejected(410, _) = response { noteExpiry(account: key, shareID: shareID); continue }
                if case .ok = response {} else if case .rejected(404, _) = response {} else { shelfProblem = shelfFailure(response); continue }
                changed = true
                shelf.markUnpublished(account: key, shareID: shareID)
                shelfProblem = nil
                shelfRevision += 1
                say("라운지 공유 분류의 공개를 해제했습니다.")
            }
        }
        return changed
    }

    private func noteExpiry(account key: String, shareID: String) {
        guard shelf.markExpired(account: key, shareID: shareID) else { return }
        shelfProblem = nil
        shelfRevision += 1
        say("공유 기간(7일)이 끝나 라운지에서 내려갔습니다. 즐겨찾기는 그대로이며, 라운지에서 직접 다시 올려야 다시 보입니다.")
    }

    private func shelfFailure(_ response: LoungeResponse) -> String {
        if case .rejected(_, let message) = response { return "공유 분류를 반영하지 못했습니다. \(message)" }
        return "공유 분류를 아직 반영하지 못했습니다. 연결되면 다시 시도합니다."
    }

    // MARK: - 날씨

    private func loadDashboard() async {
        if Date().timeIntervalSince(weatherAt) > Self.weatherInterval { await loadWeather() }
    }

    private func regionKey(_ account: String) -> String {
        "lounge.weather." + SHA256.hash(data: Data(account.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func ownRegion(_ account: String) -> LoungeRegion? {
        guard let data = defaults.data(forKey: regionKey(account)),
              let region = try? JSONDecoder().decode(LoungeRegion.self, from: data), region.isValid else { return nil }
        return region
    }

    /// 이 계정이 라운지에서 확인한 지역이 먼저이고, 없으면 이 Mac 의 하나 화면에 저장된 지역을 쓴다.
    private func loadWeather() async {
        guard let account else { return }
        weatherAt = Date()
        let mine = epoch
        var origin = "라운지에서 확인한 내 지역"
        var region = ownRegion(account.key)
        if region == nil {
            region = await transport.savedHanaRegion()
            origin = "이 Mac의 하나 날씨 지역"
        }
        guard mine == epoch else { return }
        guard let region else {
            weatherAt = .distantPast
            weather = nil
            weatherMessage = "저장된 날씨 지역이 없습니다. ‘현재 위치로 확인’을 누르면 대략적인 위치(약 1km 단위)로 조회합니다."
            return
        }
        _ = await showWeather(region, origin: origin)
    }

    /// 시간별·7일 예보가 있는 상세 응답을 받는다. 서버가 상세 응답을 만들지 못하면 지금 날씨만이라도 받는다.
    private func showWeather(_ region: LoungeRegion, origin: String) async -> LoungeRegion? {
        guard let account else { return nil }
        func request(details: Bool) async -> LoungeResponse {
            var payload: [String: Any] = ["latitude": region.latitude, "longitude": region.longitude]
            if details { payload["details"] = true }
            guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return .unavailable }
            return await transport.send(.weather(body), expected: account.key)
        }
        let mine = epoch
        if weather == nil { weatherMessage = "날씨를 확인하는 중입니다…" }
        var response = await request(details: true)
        guard mine == epoch else { return nil }
        // 이미 예보를 보이고 있으면 지금 날씨만 받은 값으로 덮지 않고 이전 값을 남긴다.
        if case .rejected = response, weather?.hours.isEmpty != false {
            response = await request(details: false)
            guard mine == epoch else { return nil }
        }
        guard case .ok(_, let data) = response,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let temperature = (object["temperature_2m"] as? NSNumber)?.doubleValue,
              let code = (object["weather_code"] as? NSNumber)?.intValue else {
            weatherAt = .distantPast
            if case .rejected(_, let message) = response {
                weatherMessage = message
            } else {
                weatherMessage = weather == nil ? "날씨를 가져오지 못했습니다." : "새 날씨를 가져오지 못해 이전 값을 보여 줍니다."
            }
            return nil
        }
        let found = LoungeLinkPolicy.cleanTitle(object["regionName"] as? String ?? "", fallback: region.name.isEmpty ? "저장한 위치" : region.name, limit: 80)
        var next = LoungeWeather(temperature: temperature, code: code, isDay: (object["is_day"] as? NSNumber)?.intValue == 1,
                                 place: found, origin: origin, attribution: object["photonAttribution"] as? String ?? "", checkedAt: Date())
        next.readForecast(object)
        weather = next
        weatherMessage = ""
        // 예보가 빠졌으면 30분을 기다리지 않고 5분 뒤에 다시 받는다.
        if next.hours.isEmpty || next.days.isEmpty { weatherAt = Date().addingTimeInterval(300 - Self.weatherInterval) }
        return LoungeRegion(latitude: region.latitude, longitude: region.longitude, name: found)
    }

    /// 사용자가 누른 경우에만 현재 위치를 확인하고, 반올림한 좌표만 보낸다.
    func useCurrentLocation() async {
        guard let account, !isLocating else { return }
        isLocating = true
        let mine = epoch
        let found = await locate()
        guard mine == epoch else { return }
        defer { if mine == epoch { isLocating = false } }
        guard let found, found.isValid else {
            weatherMessage = "위치를 확인하지 못했습니다. 시스템 설정의 위치 권한을 확인해 주세요."
            return
        }
        weatherAt = Date()
        let rounded = LoungeRegion.rounded(latitude: found.latitude, longitude: found.longitude)
        if let saved = await showWeather(rounded, origin: "라운지에서 확인한 내 지역"), mine == epoch,
           let data = try? JSONEncoder().encode(saved) {
            defaults.set(data, forKey: regionKey(account.key))
        }
    }

    // MARK: - 쓰기

    /// 페이지 주소를 출처로 붙여 메모·질문 쓰기를 시작한다. 게시는 사용자가 따로 누른다.
    func compose(link title: String, url: String, kind: LoungeThreadKind? = nil) {
        open()
        guard let valid = publishable(url) else { return }
        var next = postEdit?.draft ?? draft
        next.link = valid
        next.linkTitle = LoungeLinkPolicy.cleanTitle(title, fallback: URLComponents(string: valid)?.host ?? "링크")
        if let kind { next.kind = kind }
        if postEdit != nil { postEdit?.draft = next } else { draft = next }
        composeRequest += 1
    }

    private func publishable(_ url: String) -> String? {
        guard let valid = LoungeLinkPolicy.publicURL(url) else {
            warn("이 주소는 라운지에 올릴 수 없습니다. 내부망·IP 주소나 로그인 정보·비밀값이 든 주소는 공개하지 않습니다.")
            return nil
        }
        return valid
    }

    /// 사이트 하나를 추천하기 시작한다. 이유는 비워 둘 수 있고, 게시는 사용자가 따로 누른다.
    func recommend(title: String, url: String) {
        open()
        guard let valid = publishable(url) else { return }
        let name = LoungeLinkPolicy.cleanTitle(title, fallback: URLComponents(string: valid)?.host ?? "링크", limit: LoungeLinkPolicy.maxShareTitle)
        recommendation = Recommendation(categoryID: nil, title: name, links: [LoungeLink(title: name, url: valid)], skipped: 0)
        composeRequest += 1
    }

    func recommendCategory(categoryID: UUID) {
        open()
        guard let category = preferences.categories.first(where: { $0.id == categoryID }) else { return }
        // 기간이 끝난 '내 분류 올리기' 연결은 막지 않는다. 그때의 추천 이유를 이어 쓴다.
        let ended = account.flatMap { shelf.expiredLinks(account: $0.key).first { $0.binding.categoryID == categoryID }?.binding }
        guard shelf.binding(categoryID: categoryID) == nil else {
            warn("이미 라운지와 연결된 분류입니다. 항목을 넣고 빼면 반영됩니다.")
            return
        }
        let all = preferences.bookmarks.filter { $0.categoryID == categoryID }
        let publishable = all.filter { LoungeLinkPolicy.publicURL($0.url) != nil }
        guard !publishable.isEmpty else {
            warn("이 분류에는 라운지에 올릴 수 있는 공개 주소가 없습니다.")
            return
        }
        let chosen = publishable.prefix(LoungeLinkPolicy.maxLinksPerShare)
        var next = Recommendation(categoryID: categoryID,
                                  title: LoungeLinkPolicy.cleanTitle(category.name, fallback: "즐겨찾기 모음", limit: LoungeLinkPolicy.maxShareTitle),
                                  links: chosen.map { LoungeLink(title: LoungeLinkPolicy.cleanTitle($0.title, fallback: $0.host), url: $0.url) },
                                  skipped: all.count - publishable.count)
        next.approvals = publishable.map { .init(id: $0.id, url: $0.url) }
        // 같은 분류를 전에 올렸으면 그때의 추천 이유를 이어 쓴다.
        if let account {
            let shareID = LoungeLinkPolicy.stableUUID(Self.categoryShareSeed(account: account.key, categoryID: categoryID))
            let activeShareIDs = Set(threads.filter { $0.mine && $0.kind == .collection && !isExpired($0.ref) }.map { $0.itemID.lowercased() })
            if !activeShareIDs.contains(shareID) && activeShareIDs.count >= LoungeLinkPolicy.maxActiveSharesPerAccount {
                warn("한 사람이 동시에 공유할 수 있는 모음은 최대 \(LoungeLinkPolicy.maxActiveSharesPerAccount)개입니다. 기존 모음의 공유를 해제한 뒤 다시 올려 주세요.")
                return
            }
            next.note = threads.first { $0.mine && $0.kind == .collection && $0.itemID.lowercased() == shareID }?.text ?? ended?.note ?? ""
        }
        recommendation = next
        composeRequest += 1
    }

    func cancelRecommendation() { recommendation = nil }

    @discardableResult
    func submitRecommendation() async -> Bool {
        guard let account, community == .ready, !sending.contains("recommendation"), let current = recommendation else { return false }
        let request: LoungeRequest
        let seed = current.categoryID.map { Self.categoryShareSeed(account: account.key, categoryID: $0) }
            ?? "lounge-page|\(account.key)|\(LoungeLinkPolicy.pageKey(current.links.first?.url ?? ""))"
        let shareID = LoungeLinkPolicy.stableUUID(seed)
        let activeShareIDs = Set(threads.filter { $0.mine && $0.kind == .collection && !isExpired($0.ref) }.map { $0.itemID.lowercased() })
        if !activeShareIDs.contains(shareID) && activeShareIDs.count >= LoungeLinkPolicy.maxActiveSharesPerAccount {
            warn("한 사람이 동시에 공유할 수 있는 모음은 최대 \(LoungeLinkPolicy.maxActiveSharesPerAccount)개입니다. 기존 모음의 공유를 해제한 뒤 다시 올려 주세요.")
            return false
        }
        let note: String
        do {
            note = try content(text: current.note, link: "", linkTitle: "", textRequired: false).text
            var payload: [String: Any] = [
                "id": shareID,
                "title": current.title,
                "links": current.links.map { ["title": $0.title, "url": $0.url] },
                // 직접 누른 올리기: 기간이 끝난 식별자면 새 7일로 시작하고, 살아 있으면 기한은 그대로다.
                "renew": true,
            ]
            if !note.isEmpty { payload["note"] = note }
            request = .share(try JSONSerialization.data(withJSONObject: payload))
        } catch {
            warn((error as? Rejection)?.message ?? "추천할 내용을 만들지 못했습니다.")
            return false
        }
        guard await write("recommendation", request, account: account.key) else { return false }
        shareWrites += 1
        if recommendation == current { recommendation = nil }
        // 분류를 올린 것은 계속 반영한다. 사이트 하나의 추천은 올린 그대로 둔다.
        var linked = true
        if let categoryID = current.categoryID {
            linked = shelf.link(account: account, categoryID: categoryID, shareID: shareID,
                                approved: current.approvals, note: note)
            shelfRevision += 1
        }
        if linked {
            say(current.categoryID == nil ? "라운지에 추천을 올렸습니다." : "라운지에 올렸습니다. 이 분류의 변경이 계속 반영됩니다.")
        } else {
            warn("올렸지만 계속 반영 연결을 저장하지 못했습니다. 올린 시점 그대로 남습니다.")
        }
        await refresh()
        return true
    }

    private static func categoryShareSeed(account: String, categoryID: UUID) -> String {
        "lounge-category|\(account)|\(categoryID.uuidString)"
    }

    private func stableID(_ key: String, _ signature: [String]) -> String {
        let joined = signature.joined(separator: "\u{0}")
        if let kept = pendingIDs[key], kept.signature == joined { return kept.id }
        let id = UUID().uuidString.lowercased()
        pendingIDs[key] = (joined, id)
        return id
    }

    private struct Rejection: Error { var message: String }

    private func content(text raw: String, link: String, linkTitle: String, textRequired: Bool) throws -> (text: String, links: [[String: String]]) {
        let text = LoungeLinkPolicy.cleanText(raw)
        if textRequired && text.isEmpty { throw Rejection(message: "내용을 적어 주세요.") }
        if text.unicodeScalars.count > LoungeLinkPolicy.maxText { throw Rejection(message: "내용은 \(LoungeLinkPolicy.maxText)자까지 쓸 수 있습니다.") }
        if ProfileSafety.containsSecretFormat(text) { throw Rejection(message: "비밀키·토큰처럼 보이는 값이 있어 게시하지 않았습니다.") }
        let address = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return (text, []) }
        guard let valid = LoungeLinkPolicy.publicURL(address) else {
            throw Rejection(message: "출처는 공개 웹 주소(http·https)만 붙일 수 있습니다.")
        }
        let host = URLComponents(string: valid)?.host ?? "링크"
        return (text, [["title": LoungeLinkPolicy.cleanTitle(linkTitle, fallback: host), "url": valid]])
    }

    // MARK: 내 한마디

    func beginEdit(_ thread: LoungeThread) {
        guard thread.mine, thread.kind != .collection, !sending.contains("draft") else { return }
        if postEdit?.id != thread.itemID {
            let link = thread.links.first
            postEdit = PostEdit(id: thread.itemID,
                                draft: Draft(kind: thread.kind, text: thread.text, link: link?.url ?? "", linkTitle: link?.title ?? ""),
                                originalLink: link?.url ?? "", linkCount: thread.links.count)
        }
        composeRequest += 1
    }

    func cancelEdit() { postEdit = nil }

    /// 작성 칸의 보내기: 고치는 중이면 저장, 아니면 새 글.
    @discardableResult
    func submitMemo() async -> Bool {
        postEdit == nil ? await submitDraft() : await submitEdit()
    }

    private func submitEdit() async -> Bool {
        guard let account, community == .ready, !sending.contains("draft"), let current = postEdit else { return false }
        let request: LoungeRequest
        do {
            let value = current.draft
            let keepsLinks = current.linkCount > 1 || value.link == current.originalLink
            let parts = try content(text: value.text, link: keepsLinks ? "" : value.link, linkTitle: value.linkTitle, textRequired: true)
            var payload: [String: Any] = ["kind": value.kind == .question ? "question" : "thought", "text": parts.text]
            if !keepsLinks { payload["links"] = parts.links }
            request = .editPost(id: current.id, try JSONSerialization.data(withJSONObject: payload))
        } catch {
            warn((error as? Rejection)?.message ?? "고칠 내용을 만들지 못했습니다.")
            return false
        }
        guard await write("draft", request, account: account.key) else { return false }
        // 보내는 동안 이어 고친 내용은 남긴다.
        if postEdit == current { postEdit = nil }
        say("한마디를 고쳤습니다.")
        await refresh()
        return true
    }

    @discardableResult
    func submitDraft() async -> Bool {
        guard let account, community == .ready, !sending.contains("draft") else { return false }
        let current = draft
        let request: LoungeRequest
        do {
            let parts = try content(text: current.text, link: current.link, linkTitle: current.linkTitle, textRequired: true)
            let kind = current.kind == .question ? "question" : "thought"
            let id = stableID("draft", [kind, parts.text] + parts.links.flatMap { [$0["title"] ?? "", $0["url"] ?? ""] })
            request = .post(try JSONSerialization.data(withJSONObject: ["id": id, "kind": kind, "text": parts.text, "links": parts.links]))
        } catch {
            warn((error as? Rejection)?.message ?? "게시할 내용을 만들지 못했습니다.")
            return false
        }
        let done = await write("draft", request, account: account.key)
        guard done else { return false }
        pendingIDs["draft"] = nil
        // 보내는 동안 이어 쓴 내용은 남긴다.
        if draft == current { draft = Draft() }
        say("라운지에 올렸습니다.")
        await refresh()
        return true
    }

    @discardableResult
    func submitReply(to thread: LoungeThread) async -> Bool {
        let key = "reply:\(thread.ref)"
        guard let account, !sending.contains(key), let current = replyDrafts[thread.ref] else { return false }
        guard !isExpired(thread.ref) else {
            warn("공유 기간이 끝난 모음에는 답글을 달 수 없습니다.")
            pruneExpired()
            return false
        }
        let request: LoungeRequest
        do {
            let parts = try content(text: current.text, link: current.link, linkTitle: current.linkTitle, textRequired: true)
            let id = stableID(key, [parts.text] + parts.links.flatMap { [$0["title"] ?? "", $0["url"] ?? ""] })
            request = .reply(ref: thread.ref, try JSONSerialization.data(withJSONObject: ["id": id, "text": parts.text, "links": parts.links]))
        } catch {
            warn((error as? Rejection)?.message ?? "답글을 만들지 못했습니다.")
            return false
        }
        guard await write(key, request, account: account.key) else { return false }
        pendingIDs[key] = nil
        if replyDrafts[thread.ref] == current { replyDrafts[thread.ref] = nil }
        say("답글을 올렸습니다.")
        await refresh()
        return true
    }

    /// 내 모음 공유만 해제한다. 한마디는 지우지 않고 고친다.
    func remove(_ thread: LoungeThread) async {
        guard let account, thread.mine, thread.kind == .collection else { return }
        // 연결된 분류의 공유를 해제하면 다시 자동으로 올라가지 않도록 연결부터 끊는다.
        if shelf.binding(account: account.key, shareID: thread.itemID.lowercased()) != nil {
            guard shelf.stop(account: account.key, shareID: thread.itemID.lowercased()) else {
                warn("이 Mac의 공유 분류 기록을 저장하지 못해 해제하지 않았습니다.")
                return
            }
            shelfRevision += 1
        }
        guard await write("remove:\(thread.ref)", .unshare(id: thread.itemID), account: account.key) else { return }
        say("공유를 해제했습니다.")
        await refresh()
    }

    func remove(_ reply: LoungeReply, from thread: LoungeThread) async {
        guard let account, reply.mine else { return }
        guard await write("remove:\(reply.id)", .deleteReply(ref: thread.ref, id: reply.id), account: account.key) else { return }
        say("답글을 삭제했습니다.")
        await refresh()
    }

    private func write(_ key: String, _ request: LoungeRequest, account: String) async -> Bool {
        guard !sending.contains(key) else { return false }
        sending.insert(key)
        let mine = epoch
        let response = await transport.send(request, expected: account)
        guard mine == epoch else { return false }
        sending.remove(key)
        switch response {
        case .ok:
            return true
        case .signedOut:
            _ = adopt(response)
        case .accountChanged:
            await refresh()
            warn("로그인 계정이 바뀌어 보내지 않았습니다. 계정을 확인해 주세요.")
        case .unsupported:
            warn("서버에 라운지 기능이 아직 반영되지 않았습니다.")
        case .rejected(let status, let message):
            // 사라졌거나(404) 한도(409)·기간(410)에 걸렸으면 지금 상태를 다시 받는다.
            if [404, 409, 410].contains(status) { await refresh() }
            warn(message)
        case .unavailable:
            warn("서버에 연결하지 못했습니다. 작성한 내용은 남아 있으니 다시 시도해 주세요.")
        }
        return false
    }

    // MARK: - 모음 담기

    func copiedCategoryName(_ thread: LoungeThread) -> String? {
        guard let id = shelf.copiedCategory(ref: thread.ref) else { return nil }
        return preferences.categories.first { $0.id == id }?.name
    }

    /// 다른 회원의 모음을 내 즐겨찾기의 새 분류 하나로 복사한다(올린 순서·제목 그대로, 새 식별자).
    /// 연결을 남기지 않아 어느 쪽을 바꿔도 서로 바뀌지 않으며, 담은 분류가 남아 있는 동안에는 다시 만들지 않는다.
    func copyCollection(_ thread: LoungeThread) async {
        let key = "copy:\(thread.ref)"
        guard session == .signedIn, let account, thread.kind == .collection, !thread.mine, !sending.contains(key) else { return }
        sending.insert(key)
        let mine = epoch
        let response = await transport.identity()
        guard mine == epoch else { return }
        sending.remove(key)
        guard case .ok(let current, _) = response, current.key == account.key else {
            warn("로그인 계정을 확인하지 못해 담지 않았습니다. 계정을 확인한 뒤 다시 눌러 주세요.")
            await refresh()
            return
        }
        if let name = copiedCategoryName(thread) {
            say("이미 ‘\(name)’ 분류에 담았습니다. 내 사본은 바꾸지 않았습니다.")
            return
        }
        guard !isExpired(thread.ref) else {
            warn("공유 기간이 끝나 담지 않았습니다.")
            pruneExpired()
            return
        }
        let items = LoungeLinkPolicy.openable(thread.links).map { (title: $0.title, url: $0.url) }
        guard let category = preferences.addCopiedCategory(name: thread.title, author: thread.authorName, items: items) else {
            warn(preferences.errorMessage ?? "모음을 담지 못했습니다.")
            return
        }
        let recorded = shelf.recordCopy(ref: thread.ref, categoryID: category.id)
        shelfRevision += 1
        say("‘\(category.name)’ 분류로 \(items.count)곳을 담았습니다. 원본과 연결하지 않아 서로 바뀌지 않습니다."
            + (recorded ? "" : " 담은 기록은 저장하지 못했습니다."))
    }

    // MARK: - 내가 올린 모음의 연결

    func isShelfShare(_ thread: LoungeThread) -> Bool {
        guard let account else { return false }
        return shelf.binding(account: account.key)?.shareID == thread.itemID.lowercased()
    }

    func linkStatus(_ thread: LoungeThread) -> LoungeShelfStatus? {
        account.flatMap { shelf.linkStatus(account: $0.key, shareID: thread.itemID.lowercased()) }
    }

    /// 올린 시점 그대로인 내 모음 가운데, 올릴 때 쓴 내 분류가 식별자로 확인되는 것(이름·주소로 짐작하지 않는다).
    func relinkableCategory(_ thread: LoungeThread) -> BookmarkCategory? {
        guard let account, thread.mine, thread.kind == .collection else { return nil }
        let shareID = thread.itemID.lowercased()
        return preferences.categories.first {
            shelf.binding(categoryID: $0.id) == nil
                && LoungeLinkPolicy.stableUUID(Self.categoryShareSeed(account: account.key, categoryID: $0.id)) == shareID
        }
    }

    // MARK: - 라운지 공유 분류

    var shelfStatus: LoungeShelfStatus? { account.flatMap { shelf.status(account: $0.key) } }

    /// 확인된 지금 계정의 공유 분류.
    var myShelfCategoryID: UUID? {
        guard session == .signedIn, let account else { return nil }
        return shelf.binding(account: account.key)?.categoryID
    }

    func setShelfNote(_ raw: String) {
        guard session == .signedIn, let account else { return }
        let note = LoungeLinkPolicy.cleanText(raw)
        guard note.unicodeScalars.count <= LoungeLinkPolicy.maxText, !ProfileSafety.containsSecretFormat(note) else {
            warn("추천 이유가 너무 길거나 비밀값처럼 보이는 내용이 있어 저장하지 않았습니다.")
            return
        }
        guard shelf.setNote(account: account.key, note: note) else {
            warn("추천 이유를 저장하지 못했습니다.")
            return
        }
        shelfRevision += 1
        if shelf.binding(account: account.key)?.expired == true { say("저장했습니다. ‘다시 공유’를 눌러야 라운지에 올라갑니다.") }
        Task { await refresh() }
    }

    /// 기간이 끝난 내 분류들(다시 올리기 안내).
    var expiredLinks: [LoungeShelfStatus] { account.map { shelf.expiredLinks(account: $0.key) } ?? [] }

    /// 기간이 끝난 내 분류의 안내를 치운다. 즐겨찾기는 그대로다.
    func forgetExpired(_ binding: LoungeShelfBinding) {
        guard session == .signedIn, account?.key == binding.account, shelf.stop(account: binding.account, shareID: binding.shareID) else { return }
        shelfRevision += 1
    }

    /// 전용 분류의 기간이 끝난 뒤 사용자가 '다시 공유'를 누른 경우에만 새 7일로 올린다.
    func reshare(_ binding: LoungeShelfBinding) async {
        guard let account, account.key == binding.account, community == .ready else { return }
        shelf.prune()
        guard let next = shelf.renewal(account: account.key, shareID: binding.shareID) else {
            warn("다시 공유할 항목이 없습니다. 분류에 공개할 항목을 넣어 주세요.")
            return
        }
        guard await write("reshare:\(binding.shareID)", .share(next.body), account: account.key) else { return }
        shareWrites += 1
        shelf.markPublished(account: account.key, shareID: binding.shareID, signature: next.signature)
        shelfProblem = nil
        shelfRevision += 1
        say("새로 7일 동안 라운지에 올렸습니다.")
        await refresh()
    }

    func createShelf() {
        guard session == .signedIn, let account else { return }
        if shelf.create(account: account) != nil {
            shelfRevision += 1
            say("즐겨찾기에 라운지 공유 분류를 만들었습니다. 이 분류에 직접 넣은 항목만 공개합니다.")
        } else {
            warn(preferences.errorMessage ?? "공유 분류를 만들지 못했습니다.")
        }
    }

    /// 즐겨찾기를 지금 로그인한 계정의 공유 분류로 옮긴다(공개). 계정을 새로 확인한다.
    func addToShelf(bookmarkID: UUID) async {
        let response = await transport.identity()
        guard case .ok(let current, _) = response, let binding = shelf.binding(account: current.key),
              preferences.categories.contains(where: { $0.id == binding.categoryID }) else {
            warn("로그인한 계정의 라운지 공유 분류를 확인하지 못해 공개하지 않았습니다. 라운지에서 로그인과 공유 분류를 확인해 주세요.")
            return
        }
        guard let item = preferences.bookmarks.first(where: { $0.id == bookmarkID }) else { return }
        guard LoungeLinkPolicy.publicURL(item.url) != nil else {
            warn("내부망·IP 주소나 비밀값이 든 주소는 공유 분류에 공개할 수 없습니다.")
            return
        }
        if item.categoryID == binding.categoryID {
            await approve(binding, bookmarkID: bookmarkID)
        } else if !preferences.moveBookmark(id: bookmarkID, toCategory: binding.categoryID, atCategoryIndex: Int.max) {
            warn(preferences.errorMessage ?? "공유 분류로 옮기지 못했습니다.")
        }
    }

    /// 공유 분류에서 빼면 공개도 해제한다. 즐겨찾기는 미분류로 남는다.
    func removeFromShelf(bookmarkID: UUID) {
        guard let item = preferences.bookmarks.first(where: { $0.id == bookmarkID }), shelf.binding(categoryID: item.categoryID) != nil else { return }
        preferences.moveBookmark(id: bookmarkID, toCategory: nil, atCategoryIndex: Int.max)
    }

    private func userPlaced(before: BookmarkItem?, after: BookmarkItem) {
        for binding in shelf.userPlaced(before: before, after: after) {
            Task { await approve(binding, bookmarkID: after.id) }
        }
    }

    /// 지금 로그인한 계정이 분류의 주인인지 새로 확인한 뒤에만 공개를 승인한다.
    func approve(_ binding: LoungeShelfBinding, bookmarkID: UUID) async {
        let response = await transport.identity()
        guard case .ok(let current, _) = response, current.key == binding.account else {
            warn("‘\(binding.accountName)’ 계정으로 로그인한 것을 확인하지 못해 공개하지 않았습니다. 로그인한 뒤 라운지에서 공개를 눌러 주세요.")
            return
        }
        guard shelf.approve(account: current.key, bookmarkID: bookmarkID) else {
            warn("이 항목은 공개할 수 없습니다. 공개 웹 주소인지 확인해 주세요.")
            return
        }
        shelfRevision += 1
        if shelf.binding(account: current.key, shareID: binding.shareID)?.expired == true {
            say("공유 기간이 끝난 분류라 아직 공개하지 않았습니다. 라운지에서 직접 다시 올려 주세요.")
        }
        await refresh()
    }
}
