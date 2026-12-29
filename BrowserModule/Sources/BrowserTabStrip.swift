import SwiftUI
import AppKit
import WebKit

/// Horizontal browser tab row hosted in the window title bar toolbar (beside the traffic lights).
/// The address/navigation toolbar stays in BrowserView directly below.
public struct BrowserTabStrip: View {
    public static let tabStripHeight: CGFloat = 28
    /// 툴바 항목 공통 높이(좌 탭 줄·우 컨트롤 줄 동일). 항목이 툴바 행보다 커지면 AppKit이 아래로 밀어
    /// 주소줄과 겹치므로, 52pt 고정 높이/하단 연장 대신 행 안에 들어가는 높이로 중앙 정렬한다.
    public static let titlebarHeight: CGFloat = 34
    @ObservedObject var appModel: AppModel
    /// 창 좌표 기준: 사이드바 오른쪽 경계(탭 시작 x)와 우측 기존 컨트롤 시작 x(탭 끝 한계)
    let sidebarEdgeX: CGFloat
    let rightLimitX: CGFloat
    let usesMeasuredContainerWidth: Bool
    @State private var itemMinX: CGFloat = 0
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var audioController = PageAudioController.shared
    @ObservedObject private var bookmarkAppearance = BookmarkAppearanceManager.shared
    @ObservedObject private var loungePlayer = LoungePpabangPlayerController.shared
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared

    public init(
        appModel: AppModel,
        sidebarEdgeX: CGFloat = 0,
        rightLimitX: CGFloat = 0,
        usesMeasuredContainerWidth: Bool = false
    ) {
        self.appModel = appModel
        self.sidebarEdgeX = sidebarEdgeX
        self.rightLimitX = rightLimitX
        self.usesMeasuredContainerWidth = usesMeasuredContainerWidth
    }

    /// 툴바가 배치한 위치가 사이드바 경계보다 왼쪽이면 그만큼만 오른쪽으로 밀어 사이드바 위로 침범하지 않게 한다.
    private var leadingInset: CGFloat { max(0, sidebarEdgeX - itemMinX) }
    private var stripWidth: CGFloat? {
        guard rightLimitX > 0 else { return nil }
        return max(160, rightLimitX - itemMinX)
    }

    public var body: some View {
        let strip = HStack(alignment: .center, spacing: 2) {
            if !usesMeasuredContainerWidth {
                Color.clear.frame(width: leadingInset, height: 1)
            }
            // 고정 버튼 묶음: 좁은 창에서도 압축되지 않는다(남는 폭만 탭 스크롤이 줄어든다).
            HStack(spacing: 2) {
                if playgroundStore.isConnected {
                    if appModel.lounge != nil {
                        loungeButton
                    }
                    playgroundButton
                }
                tabOverviewButton
            }
            .fixedSize()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(appModel.pageTabs, id: \.tabID) { tab in
                        BrowserTabItem(
                            appModel: appModel,
                            tab: tab,
                            isSelected: !appModel.isFavoritesHomeVisible && tab.tabID == appModel.selectedTabID,
                            audioController: audioController,
                            bookmarkAppearance: bookmarkAppearance
                        )
                    }
                    trailingNewTabButton
                }
            }
            .frame(height: Self.tabStripHeight)
        }

        if usesMeasuredContainerWidth {
            strip
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Self.titlebarHeight, alignment: .center)
        } else {
            strip
                // 남은 폭 안에서만 스크롤/축소해 우측 기존 컨트롤이 » 오버플로로 밀리지 않게 한다.
                .frame(width: stripWidth)
                .frame(minWidth: stripWidth == nil ? 240 : nil, idealWidth: stripWidth == nil ? 720 : nil, maxWidth: stripWidth == nil ? .infinity : nil)
                .frame(height: Self.titlebarHeight, alignment: .center)
                .background(WindowMinXReader(minX: $itemMinX).allowsHitTesting(false))
        }
    }

    private func rollingAnchor(_ screen: RollingScreen) -> TitlebarRollingMenuAnchor {
        TitlebarRollingMenuAnchor(appModel: appModel, screen: screen, accent: palette.accentColor)
    }

    private func showRollingMenu(_ screen: RollingScreen) {
        TitlebarRollingMenuController.shared.showMenu(appModel: appModel, screen: screen)
    }

    private var tabOverviewButton: some View {
        let isActive: Bool = appModel.isTabOverviewPresented && appModel.selectedTab == .browser
        let count: Int = appModel.pageTabs.count
        let helpText: String = isActive ? "탭 전체보기 닫기 (Esc)" : "열린 탭 전체보기 (\(count)개)"
        let valueText: String = (isActive ? "열림" : "닫힘") + ", 탭 \(count)개"
        let traits: AccessibilityTraits = isActive ? [.isButton, .isSelected] : [.isButton]
        return Button {
            appModel.toggleTabOverview()
        } label: {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isActive ? palette.accentColor : palette.mutedColor)
                .frame(width: 24, height: 24)
                .modifier(TitlebarButtonChrome(isActive: isActive))
        }
        .buttonStyle(.plain)
        .background(rollingAnchor(.tabOverview))
        .accessibilityAction(named: "롤링 탭 메뉴 열기") { showRollingMenu(.tabOverview) }
        .help(helpText + "\n우클릭으로 롤링 탭 설정")
        .accessibilityLabel("열린 탭 전체보기")
        .accessibilityValue(valueText)
        .accessibilityAddTraits(traits)
    }

    private var isLoungeActive: Bool {
        appModel.isLoungePresented && appModel.selectedTab == .browser && !appModel.isTabOverviewPresented
    }

    private var loungeHelpText: String {
        var text: String = "라운지 열기"
        if isLoungeActive {
            text = appModel.pageTabs.isEmpty ? "라운지" : "라운지 닫고 페이지로 돌아가기"
        }
        if loungePlayer.isPlaying { text += " · 재생 중" }
        return text + "\n우클릭으로 롤링 탭 설정"
    }

    private var loungeValueText: String {
        let state: String = isLoungeActive ? "열림" : "닫힘"
        return loungePlayer.isPlaying ? state + ", 재생 중" : state
    }

    private var loungeTraits: AccessibilityTraits {
        isLoungeActive ? [.isButton, .isSelected] : [.isButton]
    }

    private func pressLounge() {
        if isLoungeActive {
            appModel.closeLounge()
        } else {
            appModel.selectedTab = .browser
            appModel.setLoungePresented(true)
        }
    }

    private var loungeButtonLabel: some View {
        let isActive: Bool = isLoungeActive
        let iconColor: Color = isActive ? palette.accentColor : palette.mutedColor
        return HStack(spacing: 4) {
            Image(systemName: "sofa")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(iconColor)

            if loungePlayer.isPlaying {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(palette.accentColor)
            }
        }
        .padding(.horizontal, 6)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: 24)
        .frame(height: 24)
        .modifier(TitlebarButtonChrome(isActive: isActive))
    }

    /// 고정 라운지: 닫을 수 없는 아이콘 버튼. 다시 누르면 보던 페이지로 돌아간다.
    private var loungeButton: some View {
        Button(action: pressLounge) {
            loungeButtonLabel
        }
        .buttonStyle(.plain)
        // SwiftUI contextMenu 는 타이틀바 툴바에서 우클릭을 받지 못해 AppKit 메뉴를 쓴다.
        .background(rollingAnchor(.lounge))
        .accessibilityAction(named: "롤링 탭 메뉴 열기") { showRollingMenu(.lounge) }
        .help(loungeHelpText)
        .accessibilityLabel("라운지")
        .accessibilityValue(loungeValueText)
        .accessibilityAddTraits(loungeTraits)
    }

    private var playgroundButton: some View {
        let openTab: LoginBrowserModel? = appModel.playgroundTab
        let isOpen: Bool = openTab != nil
        let isActive: Bool = openTab?.tabID == appModel.selectedTabID && appModel.selectedTab == .browser
            && !appModel.isLoungePresented && !appModel.isTabOverviewPresented && !appModel.isFavoritesHomeVisible
        let valueText: String = isActive ? "선택됨" : (isOpen ? "열림" : "닫힘")
        let traits: AccessibilityTraits = isActive ? [.isButton, .isSelected] : [.isButton]
        return Button {
            showBrowserIfNeeded()
            appModel.openPlaygroundTab()
        } label: {
            PlaygroundSproutIcon(color: isActive ? palette.accentColor : palette.mutedColor)
            .frame(width: 24, height: 24)
            .modifier(TitlebarButtonChrome(isActive: isActive))
            .overlay(alignment: .bottom) {
                if isOpen && !isActive {
                    Circle()
                        .fill(palette.accentColor)
                        .frame(width: 3, height: 3)
                        .allowsHitTesting(false)
                }
            }
        }
        .buttonStyle(.plain)
        .help(isOpen ? "열어 둔 놀이터 탭으로 이동" : "놀이터 열기")
        .accessibilityLabel("놀이터")
        .accessibilityValue(valueText)
        .accessibilityAddTraits(traits)
    }

    /// 마지막 탭 뒤(탭이 없으면 첫 자리)의 유일한 새 탭 버튼. 우클릭 메뉴가 즐겨찾기 홈·롤링 홈 설정을 맡는다.
    private var trailingNewTabButton: some View {
        let hasHome: Bool = appModel.supportsFavoritesHome
        let helpText: String = "새 탭 열기 (⌘T)"
        return Button {
            appModel.openExplicitBlankTab()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(palette.mutedColor)
                .frame(width: 24, height: 24)
                .modifier(TitlebarButtonChrome(isActive: false))
        }
        .buttonStyle(.plain)
        .background {
            if hasHome {
                TitlebarRollingMenuAnchor(appModel: appModel, screen: .home, accent: palette.accentColor, offersFavoritesHome: true)
            }
        }
        .accessibilityAction(named: "즐겨찾기 홈 열기") { appModel.selectFavoritesHome() }
        .accessibilityAction(named: "롤링 탭 메뉴 열기") { showRollingMenu(.home) }
        .help(hasHome ? helpText + "\n우클릭으로 즐겨찾기 홈·롤링 탭 설정" : helpText)
        .accessibilityLabel("새 탭 열기")
        .accessibilityAddTraits([.isButton])
    }

    /// 다른 메뉴·호스트 도구를 보는 중이면 먼저 브라우저로 돌아온다(추가 창에는 그런 화면이 없다).
    private func showBrowserIfNeeded() {
        guard !appModel.isSatellite else { return }
        #if HTT_HOST
        let isInHostedTool = HTDHostExport.shared.hostedToolID != nil
        #else
        let isInHostedTool = false
        #endif
        guard UnifiedNavigationModel.shared.destination != .browser || isInHostedTool else { return }
        UnifiedNavigationModel.shared.navigateTo(
            destination: .browser,
            appModel: appModel,
            selectTool: { _ in },
            clearTool: {
                #if HTT_HOST
                HTDHostExport.shared.clearHostedTool()
                #endif
            }
        )
    }
}

/// 놀이터 아이콘(18×18pt): 크기가 다른 두 잎이 하나의 줄기로 이어지는 단색 새싹.
private struct PlaygroundSproutIcon: View {
    let color: Color

    var body: some View {
        PlaygroundSproutShape()
            .fill(color)
            .frame(width: 18, height: 18)
    }
}

/// 18×18 좌표계의 새싹 외곽선. 오른쪽 큰 잎의 잎맥은 투명하게 파낸다.
private struct PlaygroundSproutShape: Shape {
    func path(in rect: CGRect) -> Path {
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

        var sprout = Path()
        // 살짝 휜 줄기의 왼쪽을 따라 올라간다.
        sprout.move(to: point(7.2, 16.2))
        sprout.addCurve(to: point(8.15, 11.9), control1: point(7.35, 14.6), control2: point(7.7, 13.1))
        // 왼쪽 작은 잎: 둥근 아랫배에서 부드러운 끝을 돌아 안쪽 골로.
        sprout.addCurve(to: point(1.35, 6.65), control1: point(4.4, 12.5), control2: point(1.75, 10.4))
        sprout.addQuadCurve(to: point(1.75, 6.1), control: point(1.25, 6.15))
        sprout.addCurve(to: point(8.85, 10.0), control1: point(5.3, 5.55), control2: point(8.0, 7.1))
        // 오른쪽 큰 잎: 높이 솟아 끝이 좁아지고, 둥근 배를 지나 줄기로 돌아온다.
        sprout.addCurve(to: point(16.25, 1.4), control1: point(8.1, 5.0), control2: point(11.1, 1.85))
        sprout.addQuadCurve(to: point(16.9, 1.95), control: point(16.85, 1.3))
        sprout.addCurve(to: point(9.75, 11.8), control1: point(17.4, 7.8), control2: point(14.6, 11.8))
        // 줄기 오른쪽을 따라 내려와 둥글게 닫는다.
        sprout.addCurve(to: point(9.0, 16.3), control1: point(9.35, 13.1), control2: point(9.05, 14.7))
        sprout.addCurve(to: point(7.2, 16.2), control1: point(8.95, 17.45), control2: point(7.1, 17.35))
        sprout.closeSubpath()

        var vein = Path()
        vein.move(to: point(9.45, 11.0))
        vein.addCurve(to: point(13.9, 4.5), control1: point(9.9, 8.2), control2: point(11.4, 6.0))
        vein.addCurve(to: point(9.45, 11.0), control1: point(12.2, 6.5), control2: point(10.8, 8.5))
        vein.closeSubpath()

        return sprout.subtracting(vein)
            .applying(CGAffineTransform(scaleX: rect.width / 18, y: rect.height / 18))
    }
}

/// 타이틀바 고정 버튼의 공통 바탕. 포인터를 올리면 은은하게 강조하고, 활성 상태는 강조색·테두리로 구분한다.
private struct TitlebarButtonChrome: ViewModifier {
    let isActive: Bool
    @Environment(\.bkPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        content
            .background {
                shape.fill(isActive ? palette.accentSoftColor : palette.surfaceColor.opacity(0.6))
                shape.fill(palette.textColor.opacity(isHovering ? 0.1 : 0))
            }
            .overlay(shape.stroke(isActive ? palette.accentColor.opacity(0.45) : Color.clear, lineWidth: 0.75))
            .contentShape(shape)
            .onHover { isHovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: isHovering)
    }
}

// MARK: - 타이틀바 우클릭 메뉴

/// 탭·고정 화면 아이콘의 화면 자리를 알려 주는 투명 NSView.
/// 마우스를 가로채지 않으므로 좌클릭·닫기 단추·끌기는 그대로 동작한다.
final class TitlebarRollingMenuAnchorView: NSView {
    weak var appModel: AppModel?
    var screen: RollingScreen = .lounge
    var accent: Color = .accentColor
    /// 탭 줄의 + 자리: 메뉴에 '즐겨찾기 홈 열기'를 함께 둔다.
    var offersFavoritesHome = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        MainActor.assumeIsolated {
            if window != nil { TitlebarRollingMenuController.shared.register(self) }
        }
    }
}

struct TitlebarRollingMenuAnchor: NSViewRepresentable {
    let appModel: AppModel
    let screen: RollingScreen
    let accent: Color
    var offersFavoritesHome = false

    func makeNSView(context: Context) -> TitlebarRollingMenuAnchorView {
        let view = TitlebarRollingMenuAnchorView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: TitlebarRollingMenuAnchorView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: TitlebarRollingMenuAnchorView) {
        view.appModel = appModel
        view.screen = screen
        view.accent = accent
        view.offersFavoritesHome = offersFavoritesHome
    }
}

@MainActor
private final class RollingMenuAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

/// 타이틀바 툴바는 우클릭을 SwiftUI 뷰에 넘기지 않으므로, 앱 내부 이벤트 감시에서 직접 자리를 확인해 NSMenu 를 띄운다.
/// 설정 팝오버도 여기서 NSPopover 로 창에 붙여, 툴바 내용이 다시 그려져도 닫히지 않게 한다.
@MainActor
private final class TitlebarRollingMenuController: NSObject, NSPopoverDelegate {
    static let shared = TitlebarRollingMenuController()

    private struct WeakAnchor { weak var view: TitlebarRollingMenuAnchorView? }
    private var anchors: [WeakAnchor] = []
    private var monitor: Any?
    private var popover: NSPopover?
    private weak var popoverRollingTabs: RollingTabs?

    func register(_ view: TitlebarRollingMenuAnchorView) {
        anchors.removeAll { $0.view == nil || $0.view === view }
        anchors.append(WeakAnchor(view: view))
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            nonisolated(unsafe) let input = event
            let consumed = MainActor.assumeIsolated { self?.handle(input) ?? false }
            return consumed ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        // 왼쪽 단추는 Control-클릭만 우클릭으로 본다.
        if event.type == .leftMouseDown && !event.modifierFlags.contains(.control) { return false }
        guard let window = event.window, window.attachedSheet == nil else { return false }
        let hit = anchors.lazy.compactMap(\.view).first { view in
            guard view.window === window, !view.isHiddenOrHasHiddenAncestor else { return false }
            // macOS 14 이후 visibleRect 는 bounds 밖까지 넓을 수 있어, 자기 자리(bounds)와 겹치는 부분만 본다.
            let point = view.convert(event.locationInWindow, from: nil)
            return view.bounds.contains(point) && view.visibleRect.contains(point)
        }
        guard let view = hit, let rollingTabs = view.appModel?.rollingTabs else { return false }
        // 메뉴를 다음 차례에 열기 전에 먼저 멈춰, 그 사이에도 탭이 넘어가지 않게 한다.
        rollingTabs.isMenuPresented = true
        let location = window.convertPoint(toScreen: event.locationInWindow)
        // 이벤트 처리 안에서 메뉴 추적 루프를 돌리지 않도록 다음 차례에 연다.
        // @Sendable 클로저에는 weak 변수를 넘기지 않고 상수만 붙든다(한 번 실행하고 바로 놓는다).
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                // 그 사이 항목이 사라져 메뉴를 못 열어도 멈춤 상태는 반드시 푼다.
                defer { rollingTabs.isMenuPresented = false }
                TitlebarRollingMenuController.shared.popUpMenu(for: view, at: location)
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return true
    }

    /// 손쉬운 사용 동작: 해당 항목 아래에 같은 메뉴를 연다.
    func showMenu(appModel: AppModel, screen: RollingScreen) {
        let matches = anchors.compactMap(\.view).filter {
            $0.appModel === appModel && $0.screen == screen && $0.window != nil
        }
        guard let view = matches.first(where: { $0.offersFavoritesHome }) ?? matches.first,
              let window = view.window else { return }
        let rect = window.convertToScreen(view.convert(view.bounds, to: nil))
        popUpMenu(for: view, at: NSPoint(x: rect.minX, y: rect.minY))
    }

    private func popUpMenu(for view: TitlebarRollingMenuAnchorView, at screenPoint: NSPoint) {
        guard let appModel = view.appModel, let window = view.window else { return }
        let rollingTabs = appModel.rollingTabs
        rollingTabs.isMenuPresented = true
        // popUp 은 메뉴가 닫힐 때까지 돌아오지 않는다. 돌아오면 유휴 시간을 처음부터 다시 잰다.
        defer { rollingTabs.isMenuPresented = false }
        closeSettings()

        // 설정 팝오버는 탭이 닫혀도 남도록 창 뼈대 뷰에 붙인다. 자리는 우클릭한 시점의 것을 쓴다.
        let host = window.contentView?.superview ?? window.contentView
        let anchorRect = host?.convert(view.convert(view.bounds, to: nil), from: nil) ?? .zero
        let accent = view.accent
        let openSettings: () -> Void = { [weak appModel, weak host] in
            // weak 값은 여기서 상수로 바꾼 뒤 다음 차례로 넘긴다.
            guard let appModel, let host else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    TitlebarRollingMenuController.shared.showSettings(
                        appModel: appModel, accent: accent, rect: anchorRect, in: host)
                }
            }
        }

        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, checked: Bool = false, _ run: @escaping () -> Void) {
            let action = RollingMenuAction(run)
            let item = NSMenuItem(title: title, action: #selector(RollingMenuAction.fire), keyEquivalent: "")
            item.target = action
            item.representedObject = action // target 은 약한 참조라 여기서 붙들어 둔다.
            item.state = checked ? .on : .off
            menu.addItem(item)
        }

        let screen = view.screen
        if case .tab = screen {
            add("새 탭") { [weak appModel] in appModel?.openExplicitBlankTab() }
        }
        if view.offersFavoritesHome {
            add("즐겨찾기 홈 열기") { [weak appModel] in appModel?.selectFavoritesHome() }
        }
        // 선택 중인 화면이 아니라 우클릭한 이 항목만 넣거나 뺀다.
        let included = rollingTabs.isIncluded(screen)
        add("롤링 탭에 포함", checked: included) { [weak rollingTabs] in
            rollingTabs?.setIncluded(screen, !included)
        }
        add("롤링 탭 설정…", openSettings)
        if case .tab(let tabID) = screen, appModel.tabs.count > 1 || appModel.lounge != nil {
            menu.addItem(.separator())
            add("탭 닫기") { [weak appModel] in appModel?.closeTabFromUser(tabID) }
        }

        menu.popUp(positioning: nil, at: screenPoint, in: nil)
    }

    private func showSettings(appModel: AppModel, accent: Color, rect: NSRect, in host: NSView) {
        guard host.window != nil else { return }
        closeSettings()
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.delegate = self
        popover.appearance = host.window?.effectiveAppearance
        let content = NSHostingController(rootView: RollingTabsSettingsPopover(
            appModel: appModel,
            rollingTabs: appModel.rollingTabs,
            close: { [weak popover] in popover?.performClose(nil) }
        ).tint(accent))
        if #available(macOS 13.0, *) {
            content.sizingOptions = [.preferredContentSize]
        }
        popover.contentViewController = content
        // 펼친 높이를 표시 전에 정해 두어, 첫 표시부터 잘리지 않게 한다.
        if #available(macOS 13.0, *) {
            popover.contentSize = content.sizeThatFits(in: CGSize(width: 280, height: 10_000))
        }
        self.popover = popover
        popoverRollingTabs = appModel.rollingTabs
        appModel.rollingTabs.isSettingsPresented = true
        popover.show(relativeTo: rect, of: host, preferredEdge: host.isFlipped ? .maxY : .minY)
    }

    private func closeSettings() {
        guard let old = popover else { return }
        finishSettings()
        old.close()
    }

    private func finishSettings() {
        popoverRollingTabs?.isSettingsPresented = false
        popoverRollingTabs = nil
        popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        finishSettings()
    }
}

/// 롤링 탭 설정 팝오버. 떠 있는 동안에는 자동 전환을 멈춘다.
private struct RollingTabsSettingsPopover: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var rollingTabs: RollingTabs
    let close: () -> Void
    /// 설정을 열 때마다 팝오버를 새로 만들므로, 탭 선택은 늘 펼친 상태로 시작한다.
    @State private var isSelectionExpanded = true

    private static let tabRowHeight: CGFloat = 22
    private static let maxTabListHeight: CGFloat = 220

    private static func durationText(_ seconds: Int) -> String {
        let minutes = seconds / 60
        let rest = seconds % 60
        if minutes == 0 { return "\(rest)초" }
        return rest == 0 ? "\(minutes)분" : "\(minutes)분 \(rest)초"
    }

    /// Slider 의 step 은 눈금 수백 개를 그리므로 쓰지 않고, 값을 1초 단위로 반올림해 저장한다.
    private func durationSlider(_ title: String, seconds: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(Self.durationText(seconds.wrappedValue))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            Slider(
                value: Binding(
                    get: { Double(seconds.wrappedValue) },
                    set: { seconds.wrappedValue = Int($0.rounded()) }
                ),
                in: Double(RollingTabs.minAdjustableSeconds)...Double(RollingTabs.maxAdjustableSeconds)
            )
            .accessibilityLabel(title)
            .accessibilityValue(Self.durationText(seconds.wrappedValue))
        }
    }

    /// 지금 이 창에서 고를 수 있는 화면(고정 화면과 열린 일반 탭).
    private var availableScreens: [RollingScreen] {
        var screens: [RollingScreen] = [.lounge, .tabOverview, .home]
        screens += appModel.pageTabs.map { RollingScreen.tab($0.tabID) }
        return screens.filter { rollingTabs.isAvailable($0) }
    }

    /// 펼침 제목에 보여 줄 선택 수.
    private var selectionCount: Int {
        availableScreens.filter { rollingTabs.isIncluded($0) }.count
    }

    /// 누른 시점에 고를 수 있는 화면만 고른다. 이후에 여는 탭은 포함하지 않는다.
    private func selectAll() {
        for screen in availableScreens {
            rollingTabs.setIncluded(screen, true)
        }
    }

    /// 고정 화면은 지금 고를 수 없어도 해제하고, 일반 탭은 이 창에 열린 탭을 모두 해제한다.
    private func deselectAll() {
        let fixedScreens: [RollingScreen] = [.lounge, .tabOverview, .home]
        for screen in fixedScreens + appModel.pageTabs.map({ RollingScreen.tab($0.tabID) }) {
            rollingTabs.setIncluded(screen, false)
        }
    }

    private var selectionList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button("전체 선택") { selectAll() }
                Button("전체 해제") { deselectAll() }
            }
            .controlSize(.small)
            Toggle("라운지", isOn: $rollingTabs.includeLounge)
                .disabled(appModel.lounge == nil)
            Toggle("열린 탭 전체보기", isOn: $rollingTabs.includeTabOverview)
            Toggle("즐겨찾기 홈", isOn: $rollingTabs.includeHome)
                .disabled(!appModel.supportsFavoritesHome)
            if appModel.pageTabs.isEmpty {
                Text("열린 일반 탭이 없습니다")
                    .foregroundColor(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(appModel.pageTabs, id: \.tabID) { tab in
                            RollingTabSelectionRow(rollingTabs: rollingTabs, tab: tab)
                                .frame(height: Self.tabRowHeight)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: min(CGFloat(appModel.pageTabs.count) * Self.tabRowHeight, Self.maxTabListHeight))
            }
            // 안내가 나타나고 사라져도 높이가 바뀌지 않도록 자리는 항상 차지한다.
            Text("넘기려면 2개 이상 선택하세요")
                .font(.caption)
                .foregroundColor(.secondary)
                .opacity(rollingTabs.needsMoreSelection ? 1 : 0)
                .accessibilityHidden(!rollingTabs.needsMoreSelection)
        }
        .toggleStyle(.checkbox)
        .padding(.top, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("롤링 탭 켜기", isOn: $rollingTabs.enabled)
                .toggleStyle(.switch)

            durationSlider("대기 시간", seconds: $rollingTabs.idleDelaySeconds)
            durationSlider("롤링 시간", seconds: $rollingTabs.intervalSeconds)

            DisclosureGroup("탭 선택 (\(selectionCount)개)", isExpanded: $isSelectionExpanded) {
                selectionList
            }

            HStack {
                Spacer()
                Button("완료") { close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}

/// 팝오버의 열린 탭 한 줄. 탭 제목 변화를 따라간다.
private struct RollingTabSelectionRow: View {
    @ObservedObject var rollingTabs: RollingTabs
    @ObservedObject var tab: LoginBrowserModel

    var body: some View {
        Toggle(isOn: Binding(
            get: { rollingTabs.isTabSelected(tab.tabID) },
            set: { rollingTabs.setTabSelection(tab.tabID, selected: $0) }
        )) {
            Text(tab.tabTitle.isEmpty ? "새 탭" : tab.tabTitle)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// A single tab item in the top horizontal tab strip.
private struct BrowserTabItem: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var tab: LoginBrowserModel
    let isSelected: Bool
    @ObservedObject var audioController: PageAudioController
    @ObservedObject var bookmarkAppearance: BookmarkAppearanceManager
    @Environment(\.bkPalette) private var palette
    @State private var isHovering = false
    @State private var isCloseHovering = false

    private var displayTitle: String {
        tab.tabTitle.isEmpty ? "새 탭" : tab.tabTitle
    }

    /// 라운지가 있으면 마지막 탭(빈 '새 탭' 포함)도 닫을 수 있다. 라운지가 없으면 하나뿐인 탭에는 닫기를 두지 않는다.
    private var canClose: Bool {
        appModel.tabs.count > 1 || appModel.lounge != nil
    }

    private var tabShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8, bottomTrailingRadius: 8, topTrailingRadius: 8)
    }

    var body: some View {
        let audioState = audioController.audioState(for: tab.webView)

        Button {
            #if HTT_HOST
            let isInHostedTool = HTDHostExport.shared.hostedToolID != nil
            #else
            let isInHostedTool = false
            #endif
            // 추가 브라우저 창에는 호스트 도구·사이드바 이동이 없다(주 창의 화면 상태를 바꾸지 않는다).
            let isOutsideBrowser = !appModel.isSatellite
                && (UnifiedNavigationModel.shared.destination != .browser || isInHostedTool)
            if isOutsideBrowser {
                // navigateTo(.browser)가 clearTool을 정확히 한 번 호출한다.
                UnifiedNavigationModel.shared.navigateTo(
                    destination: .browser,
                    appModel: appModel,
                    selectTool: { _ in },
                    clearTool: {
                        #if HTT_HOST
                        HTDHostExport.shared.clearHostedTool()
                        #endif
                    }
                )
            }
            // 다른 메뉴·라운지·탭 전체보기에서 눌렀거나 비선택 탭이면 해당 웹 페이지로 전환한다.
            if isOutsideBrowser || !isSelected || appModel.isTabOverviewPresented || appModel.isLoungePresented {
                appModel.selectTab(tab.tabID)
            }
        } label: {
            HStack(spacing: 6) {
                tabFaviconView(size: 12)

                Text(displayTitle)
                    .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
                    .foregroundColor(isSelected ? palette.textColor : palette.textColor.opacity(0.7))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 2)

                if audioState == .playingAudible {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 8))
                        .foregroundColor(palette.accentColor)
                } else if audioState == .playingMuted {
                    Image(systemName: "speaker.slash.fill")
                        .font(.system(size: 8))
                        .foregroundColor(palette.warnColor)
                }

                if canClose {
                    Button {
                        appModel.closeTabFromUser(tab.tabID)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(isCloseHovering ? palette.textColor : palette.mutedColor)
                            .frame(width: 16, height: 16)
                            .background(
                                Circle()
                                    .fill(isCloseHovering ? palette.surfaceColor : Color.clear)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isCloseHovering = $0 }
                    .help("탭 닫기 (⌘W)")
                    .accessibilityLabel("탭 닫기: \(tab.tabTitle)")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: BrowserTabStrip.tabStripHeight)
            .frame(minWidth: 90, idealWidth: 160, maxWidth: 220)
            .contentShape(tabShape)
        }
        .buttonStyle(.plain)
        .background {
            if isSelected {
                tabShape.fill(palette.cardColor)
                tabShape.fill(palette.accentColor.opacity(0.23))
            } else if isHovering {
                tabShape.fill(palette.surfaceColor.opacity(0.5))
            }
        }
        .overlay(alignment: .top) {
            if isSelected {
                Capsule()
                    .fill(palette.accentColor)
                    .frame(height: 2)
                    .padding(.horizontal, 8)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if tab.isLoading {
                GeometryReader { geo in
                    palette.accentColor
                        .frame(width: geo.size.width * CGFloat(max(0, min(1, tab.progress))), height: 2)
                }
                .frame(height: 2)
                .allowsHitTesting(false)
            }
        }
        #if HTT_HOST
        // 탭을 끌어 정렬하거나 다른 창으로 옮기거나 새 창으로 분리한다(마우스는 가로채지 않는다).
        .background(BrowserTabDragProbe(appModel: appModel, tab: tab))
        #endif
        .onHover { isHovering = $0 }
        .help("\(displayTitle)\n우클릭으로 롤링 탭 설정")
        .accessibilityLabel("탭: \(displayTitle)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .background(TitlebarRollingMenuAnchor(appModel: appModel, screen: .tab(tab.tabID), accent: palette.accentColor))
        .accessibilityAction(named: "롤링 탭 메뉴 열기") {
            TitlebarRollingMenuController.shared.showMenu(appModel: appModel, screen: .tab(tab.tabID))
        }
    }

    @ViewBuilder
    private func tabFaviconView(size: CGFloat) -> some View {
        let urlString = tab.currentURL?.absoluteString ?? ""
        Group {
            if tab.isShowingHome {
                Image(systemName: "house")
                    .font(.system(size: size))
                    .foregroundColor(isSelected ? palette.accentColor : palette.mutedColor)
            } else if !urlString.isEmpty, let favicon = bookmarkAppearance.appearance(for: urlString)?.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size + 2, height: size + 2)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
            } else {
                Image(systemName: "globe")
                    .font(.system(size: size))
                    .foregroundColor(isSelected ? palette.accentColor : palette.mutedColor)
            }
        }
        .frame(width: size + 2, height: size + 2)
        .onAppear {
            if !tab.isShowingHome && !urlString.isEmpty {
                bookmarkAppearance.loadIfNeeded(for: urlString)
            }
        }
        .task(id: urlString) {
            if !tab.isShowingHome && !urlString.isEmpty {
                bookmarkAppearance.loadIfNeeded(for: urlString)
            }
        }
    }
}

/// 뷰의 창 좌표 minX를 보고한다(툴바 항목의 실제 배치 x 측정용).
private struct WindowMinXReader: NSViewRepresentable {
    @Binding var minX: CGFloat

    final class Probe: NSView {
        var onChange: ((CGFloat) -> Void)?
        override func layout() {
            super.layout()
            guard window != nil else { return }
            let x = convert(bounds, to: nil).minX
            DispatchQueue.main.async { [weak self] in self?.onChange?(x) }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let v = Probe()
        v.onChange = { x in if abs(x - minX) > 0.5 { minX = x } }
        return v
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        nsView.onChange = { x in if abs(x - minX) > 0.5 { minX = x } }
        nsView.needsLayout = true
    }
}
