import AppKit
import SwiftUI
import Combine
import ImageIO
import HTTHTDCore

// MARK: - 병기스타일 클립보드 패널 환경설정 (Color / Opacity Live Preferences)

@MainActor
public final class ClipboardPanelPreferences: ObservableObject {
    public static let shared = ClipboardPanelPreferences()

    public static let customColorKey = "clipboardPanelCustomColorHex"
    public static let opacityKey = "clipboardPanelOpacity"
    public static let useCustomColorKey = "clipboardPanelUseCustomColor"

    @Published public var useCustomColor: Bool {
        didSet {
            UserDefaults.standard.set(useCustomColor, forKey: Self.useCustomColorKey)
        }
    }

    @Published public var customColorHex: String {
        didSet {
            UserDefaults.standard.set(customColorHex, forKey: Self.customColorKey)
        }
    }

    @Published public var opacity: Double {
        didSet {
            UserDefaults.standard.set(opacity, forKey: Self.opacityKey)
        }
    }

    private init() {
        self.useCustomColor = UserDefaults.standard.bool(forKey: Self.useCustomColorKey)
        self.customColorHex = UserDefaults.standard.string(forKey: Self.customColorKey) ?? ""
        let storedOpacity = UserDefaults.standard.object(forKey: Self.opacityKey) as? Double
        self.opacity = storedOpacity ?? 1.0
    }

    public func effectiveBackgroundColor(palette: HTTThemePalette) -> Color {
        let baseColor: Color
        if useCustomColor, let parsed = Color(hexString: customColorHex) {
            baseColor = parsed
        } else {
            baseColor = palette.bg
        }
        let clampedOpacity = min(max(opacity, 0.1), 1.0)
        return baseColor.opacity(clampedOpacity)
    }

    /// 사용자 지정 배경색이 테마 팔레트와 명암이 반대일 때 글자 가독성을 위해 기존 light/night 팔레트로 대체한다.
    public func readablePalette(_ palette: HTTThemePalette, themeIsDark: Bool) -> HTTThemePalette {
        guard useCustomColor, let dark = Color.isDarkHex(customColorHex), dark != themeIsDark else { return palette }
        return dark ? .night : .light
    }
}

private extension Color {
    static func isDarkHex(_ hex: String) -> Bool? {
        let c = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard let v = UInt64(c, radix: 16) else { return nil }
        let r, g, b: Double
        switch c.count {
        case 3: (r, g, b) = (Double((v >> 8) * 17), Double((v >> 4 & 0xF) * 17), Double((v & 0xF) * 17))
        case 6: (r, g, b) = (Double(v >> 16), Double(v >> 8 & 0xFF), Double(v & 0xFF))
        case 8: (r, g, b) = (Double(v >> 16 & 0xFF), Double(v >> 8 & 0xFF), Double(v & 0xFF))
        default: return nil
        }
        return (0.299 * r + 0.587 * g + 0.114 * b) / 255.0 < 0.5
    }

    init?(hexString: String) {
        let cleanHex = hexString.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard !cleanHex.isEmpty else { return nil }
        var int: UInt64 = 0
        guard Scanner(string: cleanHex).scanHexInt64(&int) else { return nil }
        let a, r, g, b: UInt64
        switch cleanHex.count {
        case 3:
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6:
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8:
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            return nil
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
    }
}

/// 클립보드 히스토리 패널의 키 윈도우 지원 및 키보드 조작 처리용 커스텀 NSPanel.
final class ClipboardHistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    var onEscapeKey: (() -> Void)?
    var onReturnKey: (() -> Void)?
    var onUpKey: (() -> Void)?
    var onDownKey: (() -> Void)?
    /// Left/Right: 수정자 없는 화살표로 최근/고정됨 전환 시 true 반환, 검색어/IME 조합 중이면 false로 통과.
    var onLeftKey: (() -> Bool)?
    var onRightKey: (() -> Bool)?
    var onNumberShortcut: ((Int) -> Void)?
    /// Space: 목록 키보드 탐색 중이면 true를 반환해 확정으로 소비, 아니면 false(검색 필드의 공백 입력으로 통과).
    var onSpaceKey: (() -> Bool)?
    /// 그 외 일반 문자/삭제 입력(검색 타이핑 재개) 알림.
    var onTypingKey: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

            // 1. Command + 1~9 단축키 처리
            if modifiers == .command {
                if let characters = event.charactersIgnoringModifiers,
                   let num = Int(characters), (1...9).contains(num) {
                    onNumberShortcut?(num)
                    return
                }
            }

            // 2. 방향키, Return, Esc 처리 (Shift / Cmd 등이 눌려 있어도 확인 및 이동 보장)
            switch event.keyCode {
            case 53: // Esc
                onEscapeKey?()
                return
            case 36, 76: // Return / Enter
                onReturnKey?()
                return
            case 126: // Up Arrow
                onUpKey?()
                return
            case 125: // Down Arrow
                onDownKey?()
                return
            case 123 where modifiers.isEmpty: // Unmodified Left Arrow
                if onLeftKey?() == true { return }
            case 124 where modifiers.isEmpty: // Unmodified Right Arrow
                if onRightKey?() == true { return }
            case 49 where modifiers.isDisjoint(with: [.command, .control, .option]): // Space
                if onSpaceKey?() == true { return }
                onTypingKey?()
            default:
                if modifiers.isDisjoint(with: [.command, .control, .option]),
                   let chars = event.characters, !chars.isEmpty {
                    onTypingKey?()
                }
            }
        }
        super.sendEvent(event)
    }
}

enum ClipboardHistoryPane: String, CaseIterable {
    case recent
    case pinned
}

/// 클립보드 히스토리 플로팅 창 관리자.
@MainActor
public final class ClipboardHistoryPanelController: NSObject, ObservableObject {
    public static let shared = ClipboardHistoryPanelController()

    // 820×580pt (약 1146:846 비율)
    private let panelSize = NSSize(width: 820, height: 580)

    private var panel: ClipboardHistoryPanel?
    private var previousApp: NSRunningApplication?
    // 표시 중에만 등록되는 바깥 클릭 관찰자(local: 우리 앱 다른 창, global: 다른 앱). 이벤트는 소비하지 않는다.
    private var outsideLocalMonitor: Any?
    private var heldPressObserver: NSObjectProtocol?
    private var outsideGlobalMonitor: Any?
    private var shownAt: TimeInterval = 0

    private enum CloseReason { case selection, escape, outsideClick, toggle, hotkeyToggle }

    // 뷰 모델 상태
    @Published var activePane: ClipboardHistoryPane = .recent {
        didSet {
            guard oldValue != activePane else { return }
            keyboardNavigating = false
            selectedIndex = 0
            clampSelectedIndex()
        }
    }
    @Published var searchQuery: String = "" {
        didSet {
            keyboardNavigating = false
            clampSelectedIndex()
        }
    }
    @Published var selectedIndex: Int = 0
    // ↑/↓로 목록을 이동한 뒤에만 true. 표시/검색어 변경/일반 타이핑 재개 시 false → 이때 Space는 검색 공백.
    private var keyboardNavigating = false

    public var isVisible: Bool {
        panel?.isVisible ?? false
    }

    private override init() {
        super.init()
    }

    private func makeHostingView() -> NSHostingView<ClipboardHistoryContentView> {
        let hosting = NSHostingView(rootView: ClipboardHistoryContentView(controller: self))
        hosting.autoresizingMask = [.width, .height]
        return hosting
    }

    private func createPanelIfNeeded() -> ClipboardHistoryPanel {
        if let existing = panel {
            if existing.contentView == nil {
                existing.contentView = makeHostingView()
            }
            return existing
        }

        let p = ClipboardHistoryPanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isMovableByWindowBackground = true
        p.isReleasedWhenClosed = false
        p.contentView = makeHostingView()

        p.onEscapeKey = { [weak self] in
            self?.close(.escape)
        }
        p.onReturnKey = { [weak self] in
            self?.confirmSelection()
        }
        p.onUpKey = { [weak self] in
            self?.moveSelection(by: -1)
        }
        p.onDownKey = { [weak self] in
            self?.moveSelection(by: 1)
        }
        p.onLeftKey = { [weak self] in
            self?.switchPaneIfAllowed(.recent) ?? false
        }
        p.onRightKey = { [weak self] in
            self?.switchPaneIfAllowed(.pinned) ?? false
        }
        p.onSpaceKey = { [weak self] in
            guard let self, self.keyboardNavigating else { return false }
            self.confirmSelection()
            return true
        }
        p.onTypingKey = { [weak self] in
            self?.keyboardNavigating = false
        }
        p.onNumberShortcut = { [weak self] number in
            self?.selectAndConfirm(number: number)
        }

        self.panel = p
        return p
    }

    public func toggle() {
        if isVisible {
            hide()
        } else {
            showAndFocus()
        }
    }

    public func showAndFocus() {
        // 단축키/메뉴 등에서 사전 캡처되지 않은 경우 대비 캡처 보장
        ClipboardPasteCoordinator.shared.captureOriginTargetIfNeeded()
        // 단축키 실행 전 최상단 활성 앱 기억
        previousApp = NSWorkspace.shared.frontmostApplication

        let p = createPanelIfNeeded()

        // 화면 중앙에 배치
        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            let x = screenFrame.midX - panelSize.width / 2
            let y = screenFrame.midY - panelSize.height / 2
            p.setFrame(NSRect(x: x, y: y, width: panelSize.width, height: panelSize.height), display: true)
        }

        // 검색어 및 선택 초기화 (항상 최근 항목 탭으로 열림)
        activePane = .recent
        searchQuery = ""
        selectedIndex = 0
        keyboardNavigating = false

        p.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        installOutsideClickObservers(panel: p)
    }

    public func hide() {
        close(.toggle)
    }

    public func hideFromHotkey() {
        close(.hotkeyToggle)
    }

    /// 닫힘의 단일 경로: 관찰자 해제 + 즉시 orderOut + 숨겨진 팝업 콘텐츠 정리. 선택 확정은 대상 토큰을 건드리지 않고, 그 외는 취소로 토큰을 무효화한다.
    private func close(_ reason: CloseReason) {
        removeOutsideClickObservers()
        keyboardNavigating = false
        let wasVisible = panel?.isVisible ?? false
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        switch reason {
        case .selection:
            break
        case .escape, .hotkeyToggle:
            let target = ClipboardPasteCoordinator.shared.consumePendingTarget()
            ClipboardPasteCoordinator.shared.cancelPendingPaste()
            if wasVisible, let target = target {
                ClipboardPasteCoordinator.shared.restoreOriginFocus(target)
            }
        case .outsideClick, .toggle:
            ClipboardPasteCoordinator.shared.cancelPendingPaste()
        }
    }

    private func installOutsideClickObservers(panel p: ClipboardHistoryPanel) {
        removeOutsideClickObservers()
        shownAt = ProcessInfo.processInfo.systemUptime
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        let observe: (NSEvent) -> NSEvent? = { [weak self, weak p] event in
            MainActor.assumeIsolated {
                guard let self = self, let p = p, event.window !== p, event.timestamp > self.shownAt else { return }
                self.close(.outsideClick)
            }
            return event
        }
        outsideLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: observe)
        // A right press held back for a mouse gesture is still the user acting here.
        heldPressObserver = NotificationCenter.default.addObserver(
            forName: ScrollGestureCenter.heldRightMouseDown, object: nil, queue: nil) { note in
            if let event = note.object as? NSEvent { _ = observe(event) }
        }
        outsideGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self = self, event.timestamp > self.shownAt else { return }
                self.close(.outsideClick)
            }
        }
    }

    private func removeOutsideClickObservers() {
        if let m = outsideLocalMonitor { NSEvent.removeMonitor(m); outsideLocalMonitor = nil }
        if let o = heldPressObserver { NotificationCenter.default.removeObserver(o); heldPressObserver = nil }
        if let m = outsideGlobalMonitor { NSEvent.removeMonitor(m); outsideGlobalMonitor = nil }
    }

    public func clampSelectedIndex() {
        let count = filteredItems.count
        if count == 0 {
            selectedIndex = 0
        } else if selectedIndex >= count {
            selectedIndex = count - 1
        } else if selectedIndex < 0 {
            selectedIndex = 0
        }
    }

    public func moveSelection(by delta: Int) {
        let count = filteredItems.count
        guard count > 0 else {
            selectedIndex = 0
            return
        }
        keyboardNavigating = true
        var next = selectedIndex + delta
        if next < 0 { next = 0 }
        if next >= count { next = count - 1 }
        selectedIndex = next
    }

    public func selectAndConfirm(number: Int) {
        let index = number - 1
        let list = filteredItems
        guard index >= 0 && index < list.count else { return }
        selectedIndex = index
        confirmSelection()
    }

    public func confirmSelection() {
        let list = filteredItems
        guard selectedIndex >= 0 && selectedIndex < list.count else {
            close(.escape)
            return
        }

        let item = list[selectedIndex]
        // 1. 시스템 클립보드에 복사 (자기 재복사 억제, 히스토리 순서 보존)
        let copiedChangeCount = ClipboardHistoryStore.shared.copyToPasteboard(item: item)

        // 2. 자동 붙여넣기 대상 확보 (once-consume)
        let target = ClipboardPasteCoordinator.shared.consumePendingTarget()

        // 3. 패널 즉시 닫기 (관찰자 해제, 붙여넣기 토큰은 유지)
        close(.selection)

        // 4. 대상 앱·창·입력위치로 자동 붙여넣기 실행 (타깃 소멸/바뀜/보안입력 시 복사 상태 유지 및 중단)
        if let target = target {
            ClipboardPasteCoordinator.shared.performAutoPaste(target: target, expectedChangeCount: copiedChangeCount, for: item)
        } else if let prev = previousApp {
            prev.activate(options: .activateIgnoringOtherApps)
        }
    }

    private func switchPaneIfAllowed(_ pane: ClipboardHistoryPane) -> Bool {
        guard searchQuery.isEmpty else { return false }
        if let inputClient = panel?.firstResponder as? NSTextInputClient, inputClient.hasMarkedText() {
            return false
        }
        if activePane != pane {
            activePane = pane
            keyboardNavigating = true
        }
        return true
    }

    /// 팝업 전용 검색 결과. 브라우저 화면은 같은 `filter`를 자체 검색어로 호출해 팝업 상태를 건드리지 않는다.
    public var filteredItems: [ClipboardItem] {
        let base = activePane == .pinned
            ? ClipboardHistoryStore.shared.items.filter { $0.isPinned }
            : ClipboardHistoryStore.shared.items
        return Self.filter(base, query: searchQuery)
    }

    static func filter(_ all: [ClipboardItem], query: String) -> [ClipboardItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            return all
        }
        return all.filter { item in
            if let text = item.textContent, text.localizedCaseInsensitiveContains(q) {
                return true
            }
            if let appName = item.sourceAppName, appName.localizedCaseInsensitiveContains(q) {
                return true
            }
            if item.type == .image && "image 이미지".localizedCaseInsensitiveContains(q) {
                return true
            }
            return false
        }
    }
}

// MARK: - SwiftUI View for Clipboard History Panel
struct ClipboardHistoryContentView: View {
    @ObservedObject var controller: ClipboardHistoryPanelController
    /// 브라우저 왼쪽 메뉴 '클립보드' 화면에 삽입될 때 true: 행 클릭은 선택만 하고, 복사는 '복사' 버튼/Return으로만 한다.
    /// 검색어·선택은 아래 자체 상태를 쓰며 팝업 상태와 붙여넣기 대상은 건드리지 않는다.
    var embedded = false
    @ObservedObject var store = ClipboardHistoryStore.shared
    var onOpenInCaptureEditor: ((ClipboardItem, ClipboardHistoryStore) -> Bool)? = nil
    @ObservedObject var appearanceStore = HTTAppearanceStore.shared
    @ObservedObject var panelPrefs = ClipboardPanelPreferences.shared
    @Environment(\.colorScheme) private var systemColorScheme

    // 브라우저 화면 전용 상태 (팝업은 controller의 상태를 사용)
    @State private var embeddedPane: ClipboardHistoryPane = .recent
    @State private var embeddedQuery = ""
    @State private var embeddedSelectedID: UUID?
    @State private var copiedItemID: UUID?
    @State private var actionErrorMessage: String?
    @State private var revealRequest = 0
    @State private var listFocus = ClipboardListFocus()
    @State private var isShowingAddPinnedSheet = false
    @State private var newPinnedTextDraft = ""
    @State private var newPinnedTextError: String?

    private var currentPane: ClipboardHistoryPane {
        embedded ? embeddedPane : controller.activePane
    }

    private func setPane(_ pane: ClipboardHistoryPane) {
        if embedded {
            embeddedPane = pane
            copiedItemID = nil
            actionErrorMessage = nil
            revealRequest += 1
        } else {
            controller.activePane = pane
        }
    }

    private var visibleItems: [ClipboardItem] {
        guard embedded else { return controller.filteredItems }
        let base = embeddedPane == .pinned ? store.items.filter { $0.isPinned } : store.items
        return ClipboardHistoryPanelController.filter(base, query: embeddedQuery)
    }

    private var query: String { embedded ? embeddedQuery : controller.searchQuery }

    /// 브라우저 화면은 항목 ID로 선택을 유지한다(새 복사가 앞에 끼어들어도 선택이 밀리지 않음).
    private func selectedIndex(in items: [ClipboardItem]) -> Int? {
        if embedded {
            if let index = items.firstIndex(where: { $0.id == embeddedSelectedID }) { return index }
            return items.isEmpty ? nil : 0
        }
        return items.indices.contains(controller.selectedIndex) ? controller.selectedIndex : nil
    }

    private var embeddedSelectedItem: ClipboardItem? {
        let items = visibleItems
        return selectedIndex(in: items).map { items[$0] }
    }

    private func moveEmbeddedSelection(by delta: Int) {
        let items = visibleItems
        guard let current = selectedIndex(in: items) else { return }
        let next = min(max(current + delta, 0), items.count - 1)
        embeddedSelectedID = items[next].id
        copiedItemID = nil
        actionErrorMessage = nil
        revealRequest += 1
    }

    /// 이미지 파일이 없으면 복사하지 않는다(기존 시스템 클립보드가 비워지는 것을 방지).
    private func canCopy(_ item: ClipboardItem) -> Bool {
        item.type == .text || item.fileSize != nil
    }

    private func copyEmbedded(_ item: ClipboardItem?) {
        guard let item, canCopy(item) else { return }
        store.copyToPasteboard(item: item)
        embeddedSelectedID = item.id
        copiedItemID = item.id
        actionErrorMessage = nil
    }

    private func openInCaptureEditor(_ item: ClipboardItem) {
        guard item.type == .image else { return }
        actionErrorMessage = nil

        let fm = FileManager.default
        guard let url = store.imageURL(for: item),
              fm.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              NSImage(data: data) != nil else {
            actionErrorMessage = "원본 이미지 파일을 찾을 수 없어 캡처 편집기로 열 수 없습니다."
            return
        }

        if !embedded {
            controller.hide()
        }
        _ = onOpenInCaptureEditor?(item, store)
            ?? HanCaptureStudio.shared.openClipboardHistoryImage(item, from: store)
    }

    private var themeIsDark: Bool {
        appearanceStore.effectiveColorScheme(for: systemColorScheme).map { $0 == .dark } ?? (systemColorScheme == .dark)
    }

    private var palette: HTTThemePalette {
        panelPrefs.readablePalette(appearanceStore.palette(for: systemColorScheme), themeIsDark: themeIsDark)
    }

    private var customScheme: ColorScheme? {
        guard panelPrefs.useCustomColor, let dark = Color.isDarkHex(panelPrefs.customColorHex) else { return nil }
        return dark ? .dark : .light
    }

    var body: some View {
        VStack(spacing: 0) {
            // 1. 상단 검색창: 팝업은 높이 52pt/26pt Light, 브라우저 화면은 표준 크기 검색 필드
            if embedded {
                ClipboardSearchField(
                    text: $embeddedQuery,
                    onMove: { moveEmbeddedSelection(by: $0) },
                    onReturn: { copyEmbedded(embeddedSelectedItem) }
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            } else {
                searchHeaderView
                    .frame(height: 52)
            }

            Divider()
                .background(palette.border)

            // 2. 좌우 50:50 분할 본문 영역
            HStack(spacing: 0) {
                // 좌측 목록 (~410pt)
                VStack(spacing: 0) {
                    paneSwitcherView
                    Divider()
                        .background(palette.border)
                    itemListView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if embedded {
                        ClipboardListKeyCatcher(
                            focus: listFocus,
                            onMove: { moveEmbeddedSelection(by: $0) },
                            onReturn: { copyEmbedded(embeddedSelectedItem) }
                        )
                    }
                }

                Rectangle()
                    .fill(palette.border)
                    .frame(width: 1)

                // 우측 미리보기 (~410pt)
                previewPaneView
                    .frame(maxWidth: .infinity)
            }
            .frame(maxHeight: .infinity)

            if embedded {
                Divider()
                usageStatusView
            }
        }
        .background(panelPrefs.effectiveBackgroundColor(palette: palette))
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.border2.opacity(0.8), lineWidth: 1)
        )
        .preferredColorScheme(customScheme ?? appearanceStore.effectiveColorScheme(for: systemColorScheme))
        .onChange(of: visibleItems.count) { _, _ in
            if !embedded {
                controller.clampSelectedIndex()
            }
        }
        .sheet(isPresented: $isShowingAddPinnedSheet) {
            addPinnedTextSheetView
        }
    }

    // MARK: - Search Header
    private var searchHeaderView: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .light))
                .foregroundColor(palette.muted)
                .padding(.leading, 16)

            TextField("", text: $controller.searchQuery, prompt: Text("클립보드 검색...").foregroundColor(palette.muted))
                .textFieldStyle(PlainTextFieldStyle())
                .font(.system(size: 26, weight: .light))
                .foregroundColor(palette.text)
                .accentColor(palette.accent)
                .accessibilityLabel("클립보드 검색")

            if !controller.searchQuery.isEmpty {
                Button(action: { controller.searchQuery = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(palette.muted)
                        .font(.system(size: 16))
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("검색어 지우기")
                .padding(.trailing, 16)
            } else {
                Spacer().frame(width: 16)
            }
        }
    }

    // MARK: - Pane Switcher (최근 / 고정)
    private var paneSwitcherView: some View {
        let pinnedCount = store.items.filter { $0.isPinned }.count

        return HStack(spacing: 6) {
            paneTabButton(title: "최근", systemImage: "clock", pane: .recent)
            paneTabButton(
                title: pinnedCount > 0 ? "고정 \(pinnedCount)" : "고정",
                systemImage: "pin.fill",
                pane: .pinned
            )
            Spacer(minLength: 0)
            if embedded {
                Button {
                    newPinnedTextError = nil
                    isShowingAddPinnedSheet = true
                } label: {
                    Label("문구 추가", systemImage: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .help("자주 쓰는 문구를 직접 입력해 고정 탭에 추가합니다")
                .accessibilityLabel("문구 추가")
            } else {
                Text("← / →")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(palette.muted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.surface2.opacity(0.6))
                    .cornerRadius(4)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(palette.card.opacity(0.25))
    }

    private var addPinnedTextSheetView: some View {
        let isSaveDisabled = newPinnedTextDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 12) {
            Text("고정 문구 추가")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(palette.text)

            Text("입력한 문구는 고정 탭에 바로 저장되며 시스템 클립보드는 변경되지 않습니다.")
                .font(.system(size: 12))
                .foregroundColor(palette.muted)

            TextEditor(text: $newPinnedTextDraft)
                .font(.system(size: 13))
                .frame(minWidth: 380, minHeight: 160)
                .padding(6)
                .background(palette.card)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(palette.border2, lineWidth: 1)
                )

            if let newPinnedTextError {
                Text(newPinnedTextError)
                    .font(.system(size: 11.5))
                    .foregroundColor(.red)
            }

            HStack {
                Spacer()
                Button("취소") {
                    newPinnedTextError = nil
                    isShowingAddPinnedSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("저장") {
                    if let saved = store.addPinnedText(newPinnedTextDraft) {
                        embeddedQuery = ""
                        embeddedPane = .pinned
                        embeddedSelectedID = saved.id
                        copiedItemID = nil
                        actionErrorMessage = nil
                        revealRequest += 1
                        newPinnedTextDraft = ""
                        newPinnedTextError = nil
                        isShowingAddPinnedSheet = false
                    } else {
                        newPinnedTextError = "문구를 저장하지 못했습니다. 입력한 내용은 유지됩니다."
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaveDisabled)
            }
        }
        .padding(16)
        .frame(minWidth: 420)
        .background(palette.bg)
        .preferredColorScheme(customScheme ?? appearanceStore.effectiveColorScheme(for: systemColorScheme))
    }

    private func paneTabButton(title: String, systemImage: String, pane: ClipboardHistoryPane) -> some View {
        let isActive = currentPane == pane

        return Button {
            setPane(pane)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 12, weight: isActive ? .semibold : .regular))
            }
            .foregroundColor(isActive ? palette.text : palette.muted)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? palette.accentSoft.opacity(0.6) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(isActive ? palette.accent.opacity(0.75) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(PlainButtonStyle())
        .focusEffectDisabled()
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - Left Item List
    private var itemListView: some View {
        let items = visibleItems
        let selected = selectedIndex(in: items)

        return Group {
            if items.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: currentPane == .pinned && query.isEmpty ? "pin.slash" : "doc.on.clipboard")
                        .font(.system(size: 32, weight: .light))
                        .foregroundColor(palette.muted)
                    Text(
                        !query.isEmpty
                            ? "검색 결과가 없습니다."
                            : (currentPane == .pinned ? "고정된 항목이 없습니다." : "클립보드 기록이 없습니다.")
                    )
                        .font(.system(size: 14))
                        .foregroundColor(palette.muted)
                    Spacer()
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                row(item: item, index: index, isSelected: index == selected)
                                    .id(item.id)
                                    .onTapGesture { activateRow(item: item, index: index) }
                                    .contextMenu {
                                        Button {
                                            store.togglePin(id: item.id)
                                        } label: {
                                            Label(
                                                item.isPinned ? "고정 해제" : "고정",
                                                systemImage: item.isPinned ? "pin.slash" : "pin"
                                            )
                                        }
                                        if item.type == .image {
                                            Button {
                                                openInCaptureEditor(item)
                                            } label: {
                                                Label("캡처 편집기로 열기", systemImage: "square.and.pencil")
                                            }
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                    .accessibilityAddTraits(index == selected ? [.isButton, .isSelected] : .isButton)
                                    .accessibilityAction { activateRow(item: item, index: index) }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: controller.selectedIndex) { _, newIdx in
                        actionErrorMessage = nil
                        let current = controller.filteredItems
                        guard !embedded, current.indices.contains(newIdx) else { return }
                        withAnimation(.easeInOut(duration: 0.1)) {
                            proxy.scrollTo(current[newIdx].id, anchor: .center)
                        }
                    }
                    .onChange(of: controller.searchQuery) { _, _ in
                        actionErrorMessage = nil
                    }
                    // 브라우저 화면: 방향키/검색/기록 변화 후 선택 행이 보이도록 최소한만 스크롤
                    .onChange(of: revealRequest) { _, _ in revealEmbeddedSelection(proxy) }
                    .onChange(of: embeddedQuery) { _, _ in
                        copiedItemID = nil
                        actionErrorMessage = nil
                        revealEmbeddedSelection(proxy)
                    }
                    // 검색 결과 없음 → 있음으로 목록이 다시 생길 때도 선택 행을 보여 준다.
                    .onAppear { revealEmbeddedSelection(proxy) }
                }
            }
        }
    }

    private func revealEmbeddedSelection(_ proxy: ScrollViewProxy) {
        guard embedded, let id = embeddedSelectedItem?.id else { return }
        proxy.scrollTo(id)
    }

    private func activateRow(item: ClipboardItem, index: Int) {
        actionErrorMessage = nil
        if embedded {
            embeddedSelectedID = item.id
            copiedItemID = nil
            listFocus.focus()
        } else {
            controller.selectedIndex = index
            controller.confirmSelection()
        }
    }

    @ViewBuilder
    private func row(item: ClipboardItem, index: Int, isSelected: Bool) -> some View {
        if embedded {
            embeddedRow(item: item, isSelected: isSelected)
        } else {
            listItemRow(item: item, index: index, palette: palette)
        }
    }

    /// 브라우저 화면 행: 이미지는 비율을 유지한 썸네일 + 출처 앱 + 복사 시각 + 실제 파일 크기.
    private func embeddedRow(item: ClipboardItem, isSelected: Bool) -> some View {
        HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isSelected ? palette.accent : Color.clear)
                .frame(width: 3, height: 18)
                .padding(.leading, 2)

            if item.type == .image {
                fittedThumbnail(item: item)
                    .frame(width: 72, height: 52)
                    .background(palette.surface2)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                leadingIconView(item: item, palette: palette)
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundColor(isSelected ? palette.text : palette.text2)
                    .lineLimit(1)
                Text("\(sourceName(item)) · \(formattedRelativeDate(item.copiedAt))")
                    .font(.system(size: 11))
                    .foregroundColor(palette.muted)
                    .lineLimit(1)
                if item.type == .image {
                    Text(fileSizeLabel(item))
                        .font(.system(size: 11))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? palette.accentSoft.opacity(0.35) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(isSelected ? palette.accent.opacity(0.7) : Color.clear, lineWidth: 1.5)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func fittedThumbnail(item: ClipboardItem) -> some View {
        if let thumb = store.loadThumbnail(for: item), let rep = thumb.representations.first,
           rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            // 저장소 썸네일의 NSImage.size는 정사각형이므로 실제 픽셀 비율을 지정해 찌그러짐을 막는다.
            Image(nsImage: thumb)
                .renderingMode(.original)
                .resizable()
                .aspectRatio(CGSize(width: rep.pixelsWide, height: rep.pixelsHigh), contentMode: .fit)
                .accessibilityLabel("이미지 미리 보기")
        } else {
            Image(systemName: "photo")
                .foregroundColor(palette.muted)
                .accessibilityLabel("이미지 미리 보기 없음")
        }
    }

    private func sourceName(_ item: ClipboardItem) -> String {
        if let name = item.sourceAppName, !name.isEmpty { return name }
        return "알 수 없는 앱"
    }

    /// `fileSize`는 저장소가 저장 파일의 resourceValues로 맞춘 값이다(여기서 파일을 읽지 않음).
    private func fileSizeLabel(_ item: ClipboardItem) -> String {
        guard let bytes = item.fileSize else { return "파일 크기 확인 불가" }
        return "파일 크기 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))"
    }

    private var usageStatusView: some View {
        let imageCount = store.items.filter { $0.type == .image }.count
        let total = ByteCountFormatter.string(
            fromByteCount: store.items.compactMap { $0.fileSize }.reduce(0, +), countStyle: .file)
        let matches = query.isEmpty ? "" : "검색 \(visibleItems.count)개 · "

        return Text("\(matches)텍스트 \(store.items.count - imageCount)개 · 이미지 \(imageCount)개 · 이미지 파일 디스크 합계 \(total)")
            .font(.system(size: 11))
            .foregroundColor(palette.muted)
            .lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }

    private func listItemRow(item: ClipboardItem, index: Int, palette: HTTThemePalette) -> some View {
        let isSelected = (index == controller.selectedIndex)

        return HStack(spacing: 8) {
            // 좌측 선택 마커 (인디케이터 바)
            RoundedRectangle(cornerRadius: 1.5)
                .fill(isSelected ? palette.accent : Color.clear)
                .frame(width: 3, height: 18)
                .padding(.leading, 2)

            // 앱 아이콘 또는 타입 아이콘 (24×24, R5)
            leadingIconView(item: item, palette: palette)
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            // 1줄 말줄임 제목 (14.5pt) - 반전 없이 조화로운 텍스트 색상
            Text(item.displayTitle)
                .font(.system(size: 14.5, weight: isSelected ? .medium : .regular))
                .foregroundColor(isSelected ? palette.text : palette.text2)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer()

            // 우측 단축키 힌트: 선택 행은 ↩ 기호, 상위 1~9는 ⌘1~9
            if isSelected {
                Text("↩")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(palette.text)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accentSoft)
                    .cornerRadius(4)
            } else if index < 9 {
                Text("⌘\(index + 1)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(palette.muted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.surface2.opacity(0.6))
                    .cornerRadius(4)
            }
        }
        .padding(.trailing, 10)
        .frame(height: 38)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? palette.accentSoft.opacity(0.35) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(isSelected ? palette.accent.opacity(0.7) : Color.clear, lineWidth: 1.5)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func leadingIconView(item: ClipboardItem, palette: HTTThemePalette) -> some View {
        if item.type == .image {
            if let thumb = store.loadThumbnail(for: item) {
                Image(nsImage: thumb)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 14))
                    .foregroundColor(palette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.surface2)
            }
        } else {
            if let bundleID = item.sourceAppBundleID,
               let icon = appIcon(for: bundleID) {
                Image(nsImage: icon)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
            } else {
                Image(systemName: "doc.text")
                    .font(.system(size: 14))
                    .foregroundColor(palette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.surface2)
            }
        }
    }

    private func appIcon(for bundleID: String) -> NSImage? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return nil
    }

    // MARK: - Right Preview Pane
    private var previewPaneView: some View {
        let items = visibleItems
        let selectedItem: ClipboardItem? = selectedIndex(in: items).map { items[$0] }

        return Group {
            if let item = selectedItem {
                VStack(spacing: 0) {
                    // 미리보기 본문 (텍스트 또는 이미지)
                    previewContentView(item: item, palette: palette)
                        .id(item.id)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider()
                        .background(palette.border)

                    if let actionErrorMessage, item.type == .image {
                        Text(actionErrorMessage)
                            .font(.system(size: 11))
                            .foregroundColor(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                            .background(palette.card.opacity(0.6))
                    }

                    // 하단 푸터 (단어/글자수 또는 해상도, 복사 시간)
                    if embedded {
                        embeddedFooterView(item: item)
                    } else {
                        previewFooterView(item: item, palette: palette)
                            .frame(minHeight: item.type == .image ? 36 : 32)
                            .padding(.horizontal, 14)
                            .background(palette.card.opacity(0.5))
                    }
                }
                .background(palette.card.opacity(0.3))
                .overlay(
                    Rectangle()
                        .stroke(palette.accent.opacity(0.45), lineWidth: 1.5)
                        .allowsHitTesting(false)
                )
            } else {
                VStack {
                    Spacer()
                    Text(items.isEmpty ? "미리 볼 항목이 없습니다." : "항목을 선택하면 미리보기가 표시됩니다.")
                        .font(.system(size: 13.5))
                        .foregroundColor(palette.muted)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .background(palette.card.opacity(0.2))
            }
        }
    }

    @ViewBuilder
    private func previewContentView(item: ClipboardItem, palette: HTTThemePalette) -> some View {
        switch item.type {
        case .text:
            ScrollView(.vertical, showsIndicators: true) {
                Text(item.textContent ?? "")
                    .font(.system(size: 13.5))
                    .foregroundColor(palette.text)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(16)
                    .textSelection(.enabled)
            }
        case .image:
            ClipboardImagePreviewView(url: store.imageURL(for: item), palette: palette)
        }
    }

    private func previewFooterView(item: ClipboardItem, palette: HTTThemePalette) -> some View {
        HStack(spacing: 8) {
            if item.type == .text {
                if let stats = item.textStats {
                    Text("\(stats.words) words; \(stats.chars) chars")
                        .font(.system(size: 11.5))
                        .foregroundColor(palette.text2)
                }

                Spacer()

                if let appName = item.sourceAppName, !appName.isEmpty {
                    Text(appName)
                        .font(.system(size: 11.5))
                        .foregroundColor(palette.muted)
                    Text("•")
                        .foregroundColor(palette.border2)
                }

                Text("Copied \(formattedRelativeDate(item.copiedAt))")
                    .font(.system(size: 11.5))
                    .foregroundColor(palette.text2)
            } else if item.type == .image {
                let w = item.imageWidth ?? 0
                let h = item.imageHeight ?? 0
                let appSuffix = (item.sourceAppName.flatMap { $0.isEmpty ? nil : $0 }).map { " · \($0)" } ?? ""
                Text("\(w) × \(h) · \(fileSizeLabel(item))\(appSuffix) · \(formattedRelativeDate(item.copiedAt))")
                    .font(.system(size: 11))
                    .foregroundColor(palette.text2)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Button {
                    openInCaptureEditor(item)
                } label: {
                    Label("캡처 편집기로 열기", systemImage: "square.and.pencil")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("선택한 이미지를 캡처 편집기에서 엽니다")
                .accessibilityLabel("캡처 편집기로 열기")
            }
        }
    }

    /// 좁은 폭에서도 잘리지 않도록 정보와 '복사' 버튼을 배치한 브라우저 화면 전용 푸터.
    private func embeddedFooterView(item: ClipboardItem) -> some View {
        let detail: String
        if item.type == .image {
            detail = "\(item.imageWidth ?? 0) × \(item.imageHeight ?? 0) · \(fileSizeLabel(item))"
        } else {
            detail = item.textStats.map { "단어 \($0.words)개 · 글자 \($0.chars)자" } ?? ""
        }

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(detail)
                    .foregroundColor(palette.text2)
                Text("\(sourceName(item)) · 복사 \(formattedRelativeDate(item.copiedAt))")
                    .foregroundColor(palette.muted)
            }
            .font(.system(size: 11))
            .lineLimit(2)

            Spacer(minLength: 0)

            if item.type == .image {
                Button {
                    openInCaptureEditor(item)
                } label: {
                    Label("캡처 편집기로 열기", systemImage: "square.and.pencil")
                }
                .fixedSize()
                .help("선택한 이미지를 캡처 편집기에서 엽니다")
                .accessibilityLabel("캡처 편집기로 열기")
            }

            Button {
                copyEmbedded(item)
            } label: {
                Label(copiedItemID == item.id ? "복사됨" : "복사",
                      systemImage: copiedItemID == item.id ? "checkmark" : "doc.on.doc")
            }
            .fixedSize()
            .disabled(!canCopy(item))
            .help("선택한 항목을 클립보드에 복사합니다 (Return)")
            .accessibilityLabel("선택한 항목 복사")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.card.opacity(0.5))
    }

    private func formattedRelativeDate(_ date: Date) -> String {
        let calendar = Calendar.autoupdatingCurrent
        let now = Date()
        let startToday = calendar.startOfDay(for: now)
        let startTarget = calendar.startOfDay(for: date)
        let dayDiff = calendar.dateComponents([.day], from: startTarget, to: startToday).day ?? 0

        let timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "ko_KR")
        timeFormatter.dateFormat = "HH:mm"

        let timeStr = timeFormatter.string(from: date)

        if dayDiff == 0 {
            return timeStr
        } else if dayDiff == 1 {
            return "어제 \(timeStr)"
        } else {
            let fullFormatter = DateFormatter()
            fullFormatter.locale = Locale(identifier: "ko_KR")
            fullFormatter.dateFormat = "MM/dd(EEE) HH:mm"
            return fullFormatter.string(from: date)
        }
    }
}

/// 브라우저 왼쪽 메뉴 '클립보드' 화면: 설정 도구 막대 아래에 검색·목록·미리보기를 함께 보여 준다.
struct ClipboardHistoryBrowserPane: View {
    @ObservedObject private var appearanceStore = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var systemColorScheme

    private var palette: HTTThemePalette {
        appearanceStore.palette(for: systemColorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            ClipboardHistorySettingsView()
            Divider()
            ClipboardHistoryContentView(controller: ClipboardHistoryPanelController.shared, embedded: true)
        }
        .background(palette.bg)
    }
}

// MARK: - 브라우저 화면 키보드 처리 (검색 필드/목록이 first responder일 때만 동작)

/// 행을 클릭하면 목록 키 처리 뷰로 키보드 포커스를 옮기기 위한 참조.
@MainActor
private final class ClipboardListFocus {
    weak var view: NSView?

    func focus() {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
    }
}

private struct ClipboardListKeyCatcher: NSViewRepresentable {
    let focus: ClipboardListFocus
    let onMove: (Int) -> Void
    let onReturn: () -> Void

    final class CatcherView: NSView {
        var onMove: ((Int) -> Void)?
        var onReturn: (() -> Void)?

        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func keyDown(with event: NSEvent) {
            guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
                super.keyDown(with: event)
                return
            }
            switch event.keyCode {
            case 126: onMove?(-1)
            case 125: onMove?(1)
            case 36, 76: onReturn?()
            case 48: // Tab
                if event.modifierFlags.contains(.shift) {
                    window?.selectPreviousKeyView(self)
                } else {
                    window?.selectNextKeyView(self)
                }
            default: super.keyDown(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> CatcherView {
        CatcherView()
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onMove = onMove
        view.onReturn = onReturn
        focus.view = view
    }
}

/// 표준 크기 검색 필드. 입력 중에도 ↑/↓는 목록 선택, Return은 복사로 전달한다.
private struct ClipboardSearchField: NSViewRepresentable {
    @Binding var text: String
    let onMove: (Int) -> Void
    let onReturn: () -> Void

    /// 화면이 열려 창에 붙을 때 한 번만 검색 필드에 포커스를 준다(다시 그리기에서는 호출되지 않음).
    /// 창이 보일 때만 적용하며, 창을 앞으로 올리거나 키 윈도우로 만들지 않는다.
    final class AutoFocusSearchField: NSSearchField {
        private var didRequestFocus = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !didRequestFocus else { return }
            didRequestFocus = true
            // 사이드바 클릭 처리와 SwiftUI 레이아웃이 끝난 다음 차례에 적용한다.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, window.isVisible,
                      window.attachedSheet == nil, !self.isHiddenOrHasHiddenAncestor else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: ClipboardSearchField

        init(_ parent: ClipboardSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        /// 검색 필드의 지우기(x) 버튼 반영.
        @objc func searchFieldAction(_ field: NSSearchField) {
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.insertNewline(_:)): parent.onReturn()
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = AutoFocusSearchField()
        field.placeholderString = "클립보드 검색"
        field.setAccessibilityLabel("클립보드 검색")
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.searchFieldAction(_:))
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
        }
    }
}

private actor ClipboardImagePreviewDecoder {
    static let shared = ClipboardImagePreviewDecoder()
    static let maxAllowedPixelSize = 2048

    func decodeThumbnail(url: URL, maxPixelSize: Int) -> CGImage? {
        guard !Task.isCancelled, maxPixelSize > 0 else { return nil }
        let clampedMax = min(maxPixelSize, Self.maxAllowedPixelSize)
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              !Task.isCancelled else {
            return nil
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedMax,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              !Task.isCancelled else {
            return nil
        }
        return cgImage
    }
}

private struct ClipboardImagePreviewView: View {
    let url: URL?
    let palette: HTTThemePalette

    @Environment(\.displayScale) private var displayScale
    @State private var loadedKey: DecodeKey?
    @State private var loadedImage: NSImage?
    @State private var failedURL: URL?

    private struct DecodeKey: Equatable, Sendable {
        let url: URL
        let maxPixelSize: Int
    }

    var body: some View {
        if let url {
            GeometryReader { geo in
                let targetWidth = max(0, geo.size.width - 32)
                let targetHeight = max(0, geo.size.height - 32)
                let bucketedPixels = Self.bucketedPixelSize(
                    width: targetWidth,
                    height: targetHeight,
                    scale: displayScale
                )
                let key = bucketedPixels > 0 ? DecodeKey(url: url, maxPixelSize: bucketedPixels) : nil

                Group {
                    if let loadedImage, loadedKey?.url == url {
                        Image(nsImage: loadedImage)
                            .renderingMode(.original)
                            .resizable()
                            .scaledToFit()
                            .frame(width: targetWidth, height: targetHeight)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if failedURL == url {
                        failureView
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Color.clear
                    }
                }
                .task(id: key) {
                    guard let key else { return }
                    if loadedKey == key, loadedImage != nil { return }
                    let cgImage = await ClipboardImagePreviewDecoder.shared.decodeThumbnail(
                        url: key.url,
                        maxPixelSize: key.maxPixelSize
                    )
                    guard !Task.isCancelled else { return }
                    if let cgImage {
                        loadedKey = key
                        loadedImage = NSImage(
                            cgImage: cgImage,
                            size: NSSize(width: cgImage.width, height: cgImage.height)
                        )
                        failedURL = nil
                    } else {
                        loadedKey = nil
                        loadedImage = nil
                        failedURL = key.url
                    }
                }
            }
        } else {
            failureView
        }
    }

    private var failureView: some View {
        VStack(spacing: 8) {
            Image(systemName: "photo")
                .font(.system(size: 36))
                .foregroundColor(palette.muted)
            Text("이미지를 로드할 수 없습니다.")
                .font(.system(size: 13))
                .foregroundColor(palette.muted)
        }
    }

    private static func bucketedPixelSize(width: CGFloat, height: CGFloat, scale: CGFloat) -> Int {
        guard width > 0, height > 0 else { return 0 }
        let rawPixels = Int(ceil(max(width, height) * max(scale, 1.0)))
        let bucketStep = 256
        let bucketed = ((rawPixels + bucketStep - 1) / bucketStep) * bucketStep
        return min(ClipboardImagePreviewDecoder.maxAllowedPixelSize, max(bucketStep, bucketed))
    }
}
