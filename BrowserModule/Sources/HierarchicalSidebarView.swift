import SwiftUI
import AppKit

struct HierarchicalSidebarView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var navModel: UnifiedNavigationModel
    var onRequestDownloadInput: () -> Void
    var isCompact: Bool
    var isHoverPreviewing: Bool
    var contentWidth: CGFloat?
    var onToggleSidebar: (() -> Void)?
    @ObservedObject private var workspace: SAWWorkspace
    @Environment(\.bkPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject private var audioController = PageAudioController.shared
    @ObservedObject private var bookmarkAppearance = BookmarkAppearanceManager.shared
    @ObservedObject private var torrentSession = TorrentPeerDownloadSession.shared

    #if HTT_HOST
    @ObservedObject private var hostExport = HTDHostExport.shared
    private var hostedToolID: String? { hostExport.hostedToolID }
    private func selectTool(_ id: String) { hostExport.selectToolFromSidebar(id) }
    private func clearHostedTool() { hostExport.clearHostedTool() }
    #else
    private var hostedToolID: String? { nil }
    private func selectTool(_ id: String) {}
    private func clearHostedTool() {}
    #endif

    private static let persistedExpandedKey = "HierarchicalSidebarView.expandedDestinations"
    private static let defaultExpandedDestinations: Set<MainNavDestination> = [
        .browser,
        .downloads,
        .planner,
        .translation,
        .inputHelper
    ]

    private static func destinationToID(_ dest: MainNavDestination) -> String {
        switch dest {
        case .browser: return "browser"
        case .downloads: return "downloads"
        case .planner: return "planner"
        case .translation: return "translation"
        case .inputHelper: return "inputHelper"
        case .macManagement: return "macManagement"
        case .usbDrives: return "usbDrives"
        case .server: return "server"
        case .clipboardHistory: return "clipboardHistory"
        case .settings: return "settings"
        case .help: return "help"
        }
    }

    private static func destinationFromID(_ id: String) -> MainNavDestination? {
        switch id {
        case "browser": return .browser
        case "downloads": return .downloads
        case "planner": return .planner
        case "translation": return .translation
        case "inputHelper": return .inputHelper
        case "macManagement": return .macManagement
        case "usbDrives": return .usbDrives
        case "server": return .server
        case "clipboardHistory": return .clipboardHistory
        case "settings": return .settings
        case "help": return .help
        default: return nil
        }
    }

    private static func decodeExpandedDestinations(from raw: String?) -> Set<MainNavDestination> {
        guard let raw = raw else {
            return defaultExpandedDestinations
        }
        let items = raw.split(separator: ",").map(String.init)
        var result = Set<MainNavDestination>()
        for item in items {
            if let dest = destinationFromID(item) {
                result.insert(dest)
            }
        }
        return result
    }

    private static func encodeExpandedDestinations(_ set: Set<MainNavDestination>) -> String {
        return set.map(destinationToID).sorted().joined(separator: ",")
    }

    @AppStorage(persistedExpandedKey) private var persistedExpandedRaw: String?
    @State private var expandedDestinations: Set<MainNavDestination> = []

    private static let topDestinations: [MainNavDestination] = [
        .browser,
        .downloads,
        .planner,
        .translation,
        .inputHelper,
        .macManagement,
        .usbDrives,
        .server,
        .clipboardHistory
    ]

    private static let bottomDestinations: [MainNavDestination] = [
        .help
    ]

    private var headerButtonSize: CGFloat { 24 }

    private var activeQueueCount: Int {
        appModel.jobs.filter { !$0.state.isTerminal || $0.state == .interrupted || $0.state == .selectionChanged }.count
    }

    private var isNativeDownloadLive: Bool {
        appModel.jobs.contains { $0.state.isActive }
    }

    private var isTorrentLive: Bool {
        torrentSession.tasks.contains { $0.state == .running }
    }

    private var nativeDownloadProgress: SidebarProgressState {
        SidebarProgressCalculator.calculateNative(jobs: appModel.jobs)
    }

    private var torrentProgress: SidebarProgressState {
        SidebarProgressCalculator.calculateTorrent(tasks: torrentSession.tasks)
    }

    private var downloadsAggregateProgress: SidebarProgressState {
        SidebarProgressCalculator.calculateAggregate(jobs: appModel.jobs, torrentTasks: torrentSession.tasks)
    }

    private var plannerProgress: SidebarProgressState {
        isPlannerLive ? .indeterminate : .idle
    }

    private var isPlannerLive: Bool {
        workspace.store.projects.contains { proj in
            guard !proj.archived else { return false }
            guard let sess = workspace.existingSession(for: proj.id) else { return false }
            return sess.runStatus == "running" || sess.runStatus == "userControl"
        }
    }

    private var isDownloadsAggregateLive: Bool {
        isNativeDownloadLive || isTorrentLive
    }

    init(
        appModel: AppModel,
        navModel: UnifiedNavigationModel,
        onRequestDownloadInput: @escaping () -> Void,
        isCompact: Bool = false,
        isHoverPreviewing: Bool = false,
        contentWidth: CGFloat? = nil,
        onToggleSidebar: (() -> Void)? = nil
    ) {
        self.appModel = appModel
        self.navModel = navModel
        self.onRequestDownloadInput = onRequestDownloadInput
        self.isCompact = isCompact
        self.isHoverPreviewing = isHoverPreviewing
        self.contentWidth = contentWidth
        self.onToggleSidebar = onToggleSidebar
        self._workspace = ObservedObject(wrappedValue: appModel.sawWorkspace)
    }

    private var sidebarToggleActionTitle: String {
        if isHoverPreviewing {
            return "사이드바 펼친 상태로 고정"
        }
        return isCompact ? "사이드바 펼치기" : "사이드바 접기"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let onToggleSidebar {
                HStack(spacing: 0) {
                    // 전체 펼침/접힘: 펼친 상태·접힌 레일 모두 같은 expansion state만 토글(사이드바 폭은 변경하지 않음)
                    Button(action: toggleAllExpanded) {
                        Image(systemName: allExpanded ? "minus" : "plus")
                            .frame(width: headerButtonSize, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(allExpanded ? "모두 접기" : "모두 펼치기")
                    .help(allExpanded ? "모두 접기" : "모두 펼치기")
                    Button(action: onToggleSidebar) {
                        Image(systemName: "sidebar.left")
                            .frame(width: headerButtonSize, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(sidebarToggleActionTitle)
                    .help(sidebarToggleActionTitle)
                    Spacer(minLength: 0)
                }
                // 두 번째 버튼(사이드바 토글)의 중심을 메뉴 아이콘 열에 맞춘다.
                .padding(.leading, SidebarMetrics.menuIconColumnCenter - headerButtonSize * 1.5)
                .padding(.trailing, 8)
                .frame(height: BrowserView.headerHeight)
                Rectangle()
                    .fill(palette.borderColor)
                    .frame(height: 1)
            }
            fullTreeBody
        }
        .frame(width: contentWidth, alignment: .leading)
        .frame(maxHeight: .infinity)
        .background(palette.cardColor)
        .contentShape(Rectangle())
        .urlDropTarget(appModel: appModel)
        .onAppear {
            restoreExpandedDestinationsIfNeeded()
        }
        .onChange(of: persistedExpandedRaw) { _ in
            restoreExpandedDestinationsIfNeeded()
        }
        .onChange(of: navModel.destination) { newDest in
            revealParentIfNeeded(newDest)
            revealSettingsOwnerParentIfNeeded()
        }
        .onChange(of: navModel.settingsOwner) { _ in
            revealSettingsOwnerParentIfNeeded()
        }
        .onChange(of: appModel.selectedTabID) { _ in
            if navModel.destination == .browser {
                revealParentIfNeeded(.browser)
            }
        }
        .onChange(of: workspace.selectedProjectID) { _ in
            if navModel.destination == .planner {
                revealParentIfNeeded(.planner)
            }
        }
        .onChange(of: navModel.downloadTab) { _ in
            if navModel.destination == .downloads {
                revealParentIfNeeded(.downloads)
            }
        }
        .onChange(of: navModel.activeTranslationChild) { _ in
            if navModel.destination == .translation {
                revealParentIfNeeded(.translation)
            }
        }
        .onChange(of: navModel.activeInputChild) { _ in
            if navModel.destination == .inputHelper {
                revealParentIfNeeded(.inputHelper)
            }
        }
        .onChange(of: navModel.settingsTab) { _ in
            if navModel.destination == .settings {
                revealParentIfNeeded(.settings)
            }
        }
    }

    private var fullTreeBody: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: !isCompact) {
                VStack(spacing: 3) {
                    ForEach(Self.topDestinations) { dest in
                        if dest == .browser { loungeNode }
                        destinationNode(dest)
                    }
                    gestureNode
                }
                .padding(.top, 10)
                .padding(.horizontal, 8)
            }

            SidebarUsageSection(isCompact: isCompact)
            helpFooter
        }
        .frame(minWidth: contentWidth ?? 200, maxWidth: contentWidth ?? 260, alignment: .leading)
    }

    private var helpFooter: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                navModel.navigateTo(destination: .help, appModel: appModel,
                    selectTool: selectTool, clearTool: clearHostedTool)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: MainNavDestination.help.iconName)
                        .frame(width: 14, height: 14, alignment: .center)
                    if !isCompact {
                        Text(MainNavDestination.help.rawValue)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .foregroundColor(palette.textColor)
                .padding(.leading, isCompact ? SidebarMetrics.menuIconColumnCenter - 7 : 10)
                .padding(.trailing, 10)
                .frame(maxWidth: .infinity)
                .frame(height: BrowserView.footerHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sidebarRowHover(isSelected: navModel.destination == .help, cornerRadius: 6)
            .accessibilityLabel(MainNavDestination.help.rawValue)
        }
    }

    @ViewBuilder
    private func tabIconView(tab: LoginBrowserModel, size: CGFloat = 11) -> some View {
        let urlString = tab.currentURL?.absoluteString ?? ""
        Group {
            if tab.isShowingHome {
                Image(systemName: "house")
                    .font(.system(size: size))
                    .foregroundColor(navModel.destination == .browser && tab.tabID == appModel.selectedTabID ? palette.accentColor : palette.mutedColor)
            } else if !urlString.isEmpty, let favicon = bookmarkAppearance.appearance(for: urlString)?.favicon {
                Image(nsImage: favicon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size + 2, height: size + 2)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
            } else {
                Image(systemName: "globe")
                    .font(.system(size: size))
                    .foregroundColor(navModel.destination == .browser && tab.tabID == appModel.selectedTabID ? palette.accentColor : palette.mutedColor)
            }
        }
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

    private func isExpandable(_ dest: MainNavDestination) -> Bool {
        switch dest {
        case .browser, .downloads, .planner, .translation, .inputHelper:
            return true
        default:
            return false
        }
    }

    private var expandableDestinations: Set<MainNavDestination> {
        Set((Self.topDestinations + Self.bottomDestinations).filter { isExpandable($0) })
    }

    private var allExpanded: Bool {
        expandableDestinations.isSubset(of: expandedDestinations)
    }

    private func toggleAllExpanded() {
        if allExpanded {
            expandedDestinations.subtract(expandableDestinations)
        } else {
            expandedDestinations.formUnion(expandableDestinations)
        }
        persistExplicitUserPreference()
    }

    private func toggleExpanded(_ dest: MainNavDestination) {
        if expandedDestinations.contains(dest) {
            expandedDestinations.remove(dest)
        } else {
            expandedDestinations.insert(dest)
        }
        persistExplicitUserPreference()
    }

    private func persistExplicitUserPreference() {
        persistedExpandedRaw = Self.encodeExpandedDestinations(expandedDestinations)
    }

    private func restoreExpandedDestinationsIfNeeded() {
        expandedDestinations = Self.decodeExpandedDestinations(from: persistedExpandedRaw)
    }

    private func revealParentIfNeeded(_ dest: MainNavDestination) {
        if isExpandable(dest) && !expandedDestinations.contains(dest) {
            expandedDestinations.insert(dest)
        }
    }

    private func revealSettingsOwnerParentIfNeeded() {
        if navModel.destination == .settings, let owner = navModel.settingsOwner,
           !(owner == .browser && navModel.browserSettingsPane == .gestures) {
            let parentDest = owner.correspondingDestination
            if isExpandable(parentDest) && !expandedDestinations.contains(parentDest) {
                expandedDestinations.insert(parentDest)
            }
        }
    }

    private var isLoungeShown: Bool {
        appModel.isLoungePresented && navModel.destination == .browser && hostedToolID == nil
    }

    /// '브라우저' 바로 위의 '라운지': 같은 한브라 화면에서 모아보기와 나눔을 연다. 보던 탭은 그대로 남는다.
    @ViewBuilder
    private var loungeNode: some View {
        if appModel.lounge != nil {
            let isSelected = isLoungeShown
            HStack(spacing: 4) {
                Spacer()
                    .frame(width: 16)
                Button {
                    navModel.navigateTo(destination: .browser, appModel: appModel,
                                        selectTool: selectTool, clearTool: clearHostedTool)
                    appModel.setLoungePresented(true)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "sofa")
                            .font(.system(size: 14))
                            .frame(width: 18, height: 18, alignment: .center)
                            .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                        Text("라운지")
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                            .lineLimit(1)
                            .opacity(isCompact ? 0 : 1)
                        Spacer()
                    }
                    .padding(.vertical, 5)
                    .padding(.trailing, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("라운지: 모아보기와 회원들이 나눈 즐겨찾기·메모")
                .accessibilityLabel("라운지")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            }
            .padding(.leading, 4)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isSelected, cornerRadius: 7)
        }
    }

    private var isGesturesShown: Bool {
        isBrowserPaneSelected(.gestures) && hostedToolID == nil
    }

    /// '제스쳐': 마우스 제스쳐와 단축키를 모은 한 화면.
    private var gestureNode: some View {
        let isSelected = isGesturesShown
        return HStack(spacing: 4) {
            Spacer()
                .frame(width: 16)
            Button {
                openBrowserPane(.gestures)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "hand.draw")
                        .font(.system(size: 14))
                        .frame(width: 18, height: 18, alignment: .center)
                        .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                    Text("제스쳐")
                        .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .opacity(isCompact ? 0 : 1)
                    Spacer()
                }
                .padding(.vertical, 5)
                .padding(.trailing, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("제스쳐: 마우스 제스쳐와 단축키")
            .accessibilityLabel("제스쳐")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        }
        .padding(.leading, 4)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? palette.accentSoftColor : Color.clear)
        )
        .sidebarRowHover(isSelected: isSelected, cornerRadius: 7)
    }

    @ViewBuilder
    private func destinationNode(_ dest: MainNavDestination) -> some View {
        let hasChildren = isExpandable(dest)
        let isExpanded = hasChildren && expandedDestinations.contains(dest)
        let isDestDirectSelected = (navModel.destination == dest)
        // '제스쳐' 화면은 자기 줄이 선택된다.
        let isSettingsOwnerSelected = (navModel.destination == .settings && navModel.settingsOwner?.correspondingDestination == dest)
            && !(dest == .browser && navModel.browserSettingsPane == .gestures)
        // 라운지가 보이는 동안에는 '브라우저' 대신 '라운지' 줄이 선택된다.
        let isDestSelected = (isDestDirectSelected || isSettingsOwnerSelected) && !(dest == .browser && isLoungeShown)
        // 다운로드를 펼치면 하위 줄이 진행률을 보여 주므로 상위 줄에는 표시하지 않는다.
        let parentProgress: SidebarProgressState = dest == .downloads
            ? (isExpanded ? .idle : downloadsAggregateProgress)
            : (dest == .planner ? plannerProgress : .idle)

        VStack(spacing: 1) {
            HStack(spacing: 4) {
                if hasChildren {
                    Button {
                        toggleExpanded(dest)
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(palette.mutedColor)
                            .frame(width: 16, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? "접기" : "펼치기")
                    .accessibilityLabel("\(dest.rawValue) \(isExpanded ? "접기" : "펼치기")")
                    .accessibilityAddTraits(.isButton)
                } else {
                    Spacer()
                        .frame(width: 16)
                }

                Button {
                    navModel.navigateTo(
                        destination: dest,
                        appModel: appModel,
                        selectTool: selectTool,
                        clearTool: clearHostedTool
                    )
                    // 라운지에서 '브라우저'를 고르면 보던 페이지로 돌아간다.
                    if dest == .browser && appModel.isLoungePresented { appModel.setLoungePresented(false) }
                    if hasChildren && !isExpanded {
                        expandedDestinations.insert(dest)
                        persistExplicitUserPreference()
                    }
                    if dest == .planner {
                        revealParentIfNeeded(.planner)
                    }
                } label: {
                    let iconColor: Color = isDestSelected ? palette.accentColor : palette.textColor

                    HStack(spacing: 8) {
                        Image(systemName: dest.iconName)
                            .font(.system(size: 14))
                            .frame(width: 18, height: 18, alignment: .center)
                            .foregroundColor(iconColor)

                        Text(dest.rawValue)
                            .font(.system(size: 13, weight: isDestSelected ? .semibold : .regular))
                            .foregroundColor(isDestSelected ? palette.accentColor : palette.textColor)
                            .fixedSize(horizontal: false, vertical: true)
                            .opacity(isCompact ? 0 : 1)

                        Spacer()

                        if dest == .downloads && activeQueueCount > 0 {
                            Text("\(activeQueueCount)")
                                .font(.caption.bold())
                                .foregroundColor(palette.accentColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.accentSoftColor))
                                .opacity(isCompact ? 0 : 1)
                        }
                    }
                    .padding(.vertical, 5)
                    .padding(.trailing, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(dest == .downloads && activeQueueCount > 0 ? "\(dest.rawValue) (\(activeQueueCount)개 진행 중)" : dest.rawValue)
                .accessibilityLabel(dest == .downloads && activeQueueCount > 0 ? "\(dest.rawValue), 진행 중 \(activeQueueCount)개" : dest.rawValue)
                .accessibilityValue(parentProgress.accessibilityDescription)
                .accessibilityAddTraits(isDestSelected ? [.isButton, .isSelected] : [.isButton])
            }
            .padding(.leading, 4)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isDestSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isDestSelected, cornerRadius: 7)
            .sidebarRowProgress(
                parentProgress,
                horizontalInset: 4,
                compact: isCompact
            )

            if isExpanded {
                destinationChildren(dest)
                    .padding(.bottom, 2)
            }
        }
    }

    @ViewBuilder
    private func destinationChildren(_ dest: MainNavDestination) -> some View {
        switch dest {
        case .browser:
            browserChildren
        case .downloads:
            downloadsChildren
        case .planner:
            plannerChildren
        case .translation:
            translationChildren
        case .inputHelper:
            inputHelperChildren
        case .macManagement:
            macManagementChildren
        case .server:
            serverChildren
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var browserChildren: some View {
        VStack(spacing: SidebarMetrics.childSpacing) {
            browserPaneLeaf(.history, label: "히스토리", icon: "clock")
            browserPaneLeaf(.general, label: "브라우저 및 주소창 설정", icon: "gearshape")
        }
    }

    private func isBrowserPaneSelected(_ pane: BrowserSettingsPane) -> Bool {
        navModel.destination == .settings && navModel.settingsOwner == .browser && navModel.browserSettingsPane == pane
    }

    private func openBrowserPane(_ pane: BrowserSettingsPane) {
        navModel.openBrowserSettingsPane(
            pane,
            appModel: appModel,
            currentToolID: hostedToolID,
            selectTool: selectTool,
            clearTool: clearHostedTool
        )
    }

    /// One child screen under 브라우저 (주소창 · 검색 · 실행 · 브라우저 설정), same row style as the other child leaves.
    private func browserPaneLeaf(_ pane: BrowserSettingsPane, label: String, icon: String) -> some View {
        let isSelected = isBrowserPaneSelected(pane)
        return Button {
            openBrowserPane(pane)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 14, height: 14, alignment: .center)
                    .foregroundColor(isSelected ? palette.accentColor : palette.mutedColor)
                Text(label)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(isCompact ? 0 : 1)
                Spacer()
            }
            .padding(.leading, 26)
            .padding(.trailing, 8)
            .padding(.vertical, SidebarMetrics.childRowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? palette.accentSoftColor : Color.clear)
        )
        .sidebarRowHover(isSelected: isSelected, cornerRadius: 6)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    @ViewBuilder
    private var downloadsChildren: some View {
        VStack(spacing: SidebarMetrics.childSpacing) {
            let isQueueSelected = (navModel.destination == .downloads && navModel.downloadTab == .queue)
            let queueIconColor: Color = isQueueSelected ? palette.accentColor : palette.mutedColor
            Button {
                navModel.selectDownloadTab(.queue, appModel: appModel, clearTool: clearHostedTool)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11))
                        .frame(width: 14, height: 14, alignment: .center)
                        .foregroundColor(queueIconColor)
                    Text("진행 중")
                        .font(.system(size: 12, weight: isQueueSelected ? .semibold : .regular))
                        .foregroundColor(isQueueSelected ? palette.accentColor : palette.textColor)
                        .opacity(isCompact ? 0 : 1)
                    Spacer()
                    if activeQueueCount > 0 {
                        Text("\(activeQueueCount)")
                            .font(.caption2.bold())
                            .foregroundColor(palette.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.accentSoftColor))
                            .opacity(isCompact ? 0 : 1)
                    }
                }
                .padding(.leading, 26)
                .padding(.trailing, 8)
                .padding(.vertical, SidebarMetrics.childRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isQueueSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isQueueSelected, cornerRadius: 6)
            .sidebarRowProgress(nativeDownloadProgress, horizontalInset: 26, compact: isCompact)
            .accessibilityLabel(activeQueueCount > 0 ? "진행 중, \(activeQueueCount)개" : "진행 중")
            .accessibilityValue(nativeDownloadProgress.accessibilityDescription)
            .accessibilityAddTraits(isQueueSelected ? [.isButton, .isSelected] : [.isButton])

            let isTorrentSelected = (navModel.destination == .downloads && navModel.downloadTab == .torrent)
            let torrentIconColor: Color = isTorrentSelected ? palette.accentColor : palette.mutedColor
            Button {
                navModel.selectDownloadTab(.torrent, appModel: appModel, clearTool: clearHostedTool)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 11, height: 11, alignment: .center)
                        .frame(width: 14, height: 14, alignment: .center)
                        .foregroundColor(torrentIconColor)
                    Text("토렌트")
                        .font(.system(size: 12, weight: isTorrentSelected ? .semibold : .regular))
                        .foregroundColor(isTorrentSelected ? palette.accentColor : palette.textColor)
                        .opacity(isCompact ? 0 : 1)
                    Spacer()
                }
                .padding(.leading, 26)
                .padding(.trailing, 8)
                .padding(.vertical, SidebarMetrics.childRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isTorrentSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isTorrentSelected, cornerRadius: 6)
            .sidebarRowProgress(torrentProgress, horizontalInset: 26, compact: isCompact)
            .accessibilityLabel("토렌트")
            .accessibilityValue(torrentProgress.accessibilityDescription)
            .accessibilityAddTraits(isTorrentSelected ? [.isButton, .isSelected] : [.isButton])

            let isHistorySelected = (navModel.destination == .downloads && navModel.downloadTab == .history)
            Button {
                navModel.selectDownloadTab(.history, appModel: appModel, clearTool: clearHostedTool)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                        .frame(width: 14, height: 14, alignment: .center)
                        .foregroundColor(isHistorySelected ? palette.accentColor : palette.mutedColor)
                    Text("완료 기록")
                        .font(.system(size: 12, weight: isHistorySelected ? .semibold : .regular))
                        .foregroundColor(isHistorySelected ? palette.accentColor : palette.textColor)
                        .opacity(isCompact ? 0 : 1)
                    Spacer()
                }
                .padding(.leading, 26)
                .padding(.trailing, 8)
                .padding(.vertical, SidebarMetrics.childRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHistorySelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isHistorySelected, cornerRadius: 6)
            .accessibilityLabel("완료 기록")
            .accessibilityAddTraits(isHistorySelected ? [.isButton, .isSelected] : [.isButton])

            featureSettingsLeaf(for: .downloads, label: "다운로드 설정")
        }
    }

    @ViewBuilder
    private var plannerChildren: some View {
        let activeProjects = workspace.store.projects.filter { !$0.archived }
        VStack(spacing: SidebarMetrics.childSpacing) {
            if activeProjects.isEmpty {
                Text("진행 중인 프로젝트가 없습니다.")
                    .font(.system(size: 11))
                    .foregroundColor(palette.mutedColor)
                    .padding(.leading, 26)
                    .padding(.trailing, 8)
                    .padding(.vertical, SidebarMetrics.childRowPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(isCompact ? 0 : 1)
            } else {
                ForEach(activeProjects) { proj in
                    let isProjectSelected = (navModel.destination == .planner && proj.id == workspace.selectedProjectID)
                    let isProjectLive: Bool = {
                        guard let sess = workspace.existingSession(for: proj.id) else { return false }
                        return sess.runStatus == "running" || sess.runStatus == "userControl"
                    }()
                    let projectIconColor: Color = isProjectSelected ? palette.accentColor : palette.mutedColor
                    let projectProgress: SidebarProgressState = isProjectLive ? .indeterminate : .idle

                    Button {
                        workspace.selectProject(proj.id)
                        let targetSess = workspace.session(for: proj.id)
                        if targetSess.tabs.isEmpty {
                            targetSess.newTab()
                        }
                        navModel.navigateTo(
                            destination: .planner,
                            appModel: appModel,
                            selectTool: selectTool,
                            clearTool: clearHostedTool
                        )
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                                .frame(width: 14, height: 14, alignment: .center)
                                .foregroundColor(projectIconColor)
                            Text(proj.title)
                                .font(.system(size: 12, weight: isProjectSelected ? .semibold : .regular))
                                .foregroundColor(isProjectSelected ? palette.accentColor : palette.textColor)
                                .lineLimit(1)
                                .opacity(isCompact ? 0 : 1)
                            Spacer()
                        }
                        .padding(.leading, 26)
                        .padding(.trailing, 8)
                        .padding(.vertical, SidebarMetrics.childRowPadding)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isProjectSelected ? palette.accentSoftColor : Color.clear)
                    )
                    .sidebarRowHover(isSelected: isProjectSelected, cornerRadius: 6)
                    .sidebarRowProgress(projectProgress, horizontalInset: 26, compact: isCompact)
                    .help(proj.title)
                    .accessibilityLabel("프로젝트: \(proj.title)")
                    .accessibilityValue(projectProgress.accessibilityDescription)
                    .accessibilityAddTraits(isProjectSelected ? [.isButton, .isSelected] : [.isButton])
                }
            }

            featureSettingsLeaf(for: .planner, label: "플래너 설정")
        }
    }

    @ViewBuilder
    private var translationChildren: some View {
        let items: [(id: String, label: String, icon: String)] = [
            ("mail", "메일 번역", "envelope"),
            ("screen", "화면 번역", "viewfinder"),
            ("browser", "번역 확장", "puzzlepiece.extension")
        ]
        VStack(spacing: SidebarMetrics.childSpacing) {
            ForEach(items, id: \.id) { item in
                let isSelected = (navModel.destination == .translation && navModel.activeTranslationChild == item.id)
                Button {
                    navModel.selectTranslationChild(item.id, selectTool: selectTool)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.system(size: 11))
                            .frame(width: 14, height: 14, alignment: .center)
                            .foregroundColor(isSelected ? palette.accentColor : palette.mutedColor)
                        Text(item.label)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                            .lineLimit(1)
                            .opacity(isCompact ? 0 : 1)
                        Spacer()
                    }
                    .padding(.leading, 26)
                    .padding(.trailing, 8)
                    .padding(.vertical, SidebarMetrics.childRowPadding)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? palette.accentSoftColor : Color.clear)
                )
                .sidebarRowHover(isSelected: isSelected, cornerRadius: 6)
                .help(item.label)
                .accessibilityLabel(item.label)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            }

            featureSettingsLeaf(for: .translation, label: "번역 설정")
        }
    }

    @ViewBuilder
    private var inputHelperChildren: some View {
        let items: [(id: String, label: String, icon: String)] = [
            ("input.appLanguage", "앱별 언어 전환", "character.bubble"),
            ("input.koreanTypo", "한글 오타 교정", "pencil.and.outline"),
            ("input.personalDictionary", "개인 사전", "book"),
            ("input.trackpad", "트랙패드 잠금", "hand.raised")
        ]
        VStack(spacing: SidebarMetrics.childSpacing) {
            ForEach(items, id: \.id) { item in
                let isSelected = (navModel.destination == .inputHelper && navModel.activeInputChild == item.id)
                Button {
                    navModel.selectInputChild(item.id, selectTool: selectTool)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.icon)
                            .font(.system(size: 11))
                            .frame(width: 14, height: 14, alignment: .center)
                            .foregroundColor(isSelected ? palette.accentColor : palette.mutedColor)
                        Text(item.label)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                            .lineLimit(1)
                            .opacity(isCompact ? 0 : 1)
                        Spacer()
                    }
                    .padding(.leading, 26)
                    .padding(.trailing, 8)
                    .padding(.vertical, SidebarMetrics.childRowPadding)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? palette.accentSoftColor : Color.clear)
                )
                .sidebarRowHover(isSelected: isSelected, cornerRadius: 6)
                .help(item.label)
                .accessibilityLabel(item.label)
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            }

            featureSettingsLeaf(for: .inputHelper, label: "입력 도우미 설정")
        }
    }

    @ViewBuilder
    private var macManagementChildren: some View {
        EmptyView()
    }

    @ViewBuilder
    private var serverChildren: some View {
        EmptyView()
    }

    @ViewBuilder
    private func featureSettingsLeaf(for owner: SettingsOwner, label: String) -> some View {
        let isSettingsSelected = (navModel.destination == .settings && navModel.settingsOwner == owner)
        Button {
            navModel.openFeatureSettings(
                for: owner,
                appModel: appModel,
                currentToolID: hostedToolID,
                selectTool: selectTool,
                clearTool: clearHostedTool
            )
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "gearshape")
                    .font(.system(size: 11))
                    .frame(width: 14, height: 14, alignment: .center)
                    .foregroundColor(isSettingsSelected ? palette.accentColor : palette.mutedColor)
                Text(label)
                    .font(.system(size: 12, weight: isSettingsSelected ? .semibold : .regular))
                    .foregroundColor(isSettingsSelected ? palette.accentColor : palette.textColor)
                    .lineLimit(1)
                    .opacity(isCompact ? 0 : 1)
                Spacer()
            }
            .padding(.leading, 26)
            .padding(.trailing, 8)
            .padding(.vertical, SidebarMetrics.childRowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSettingsSelected ? palette.accentSoftColor : Color.clear)
        )
        .sidebarRowHover(isSelected: isSettingsSelected, cornerRadius: 6)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSettingsSelected ? [.isButton, .isSelected] : [.isButton])
    }
}

// MARK: - Sidebar Row Hover Feedback

private struct SidebarRowHoverModifier: ViewModifier {
    var isSelected: Bool
    var cornerRadius: CGFloat
    @Environment(\.bkPalette) private var palette
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(isHovered && !isSelected ? palette.accentSoftColor.opacity(0.35) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .strokeBorder(isHovered ? palette.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            )
            .onHover { hovering in
                if isHovered != hovering {
                    isHovered = hovering
                }
            }
    }
}

private extension View {
    func sidebarRowHover(isSelected: Bool, cornerRadius: CGFloat) -> some View {
        modifier(SidebarRowHoverModifier(isSelected: isSelected, cornerRadius: cornerRadius))
    }
}

extension View {
    /// `compact`는 전체 목록을 좁은 레일로 잘라 보여줄 때 쓴다. 진행바를 아이콘 아래의 보이는 폭 안에 둔다.
    func sidebarRowProgress(
        _ progress: SidebarProgressState,
        horizontalInset: CGFloat = 0,
        compact: Bool = false
    ) -> some View {
        modifier(SidebarRowProgressModifier(
            progress: progress,
            horizontalInset: horizontalInset,
            compact: compact
        ))
    }
}

enum SidebarMetrics {
    static let listInset: CGFloat = 8
    /// 상위 메뉴 아이콘 중심 x: 목록 여백 + 행 여백 4 + 펼침 버튼 16 + 간격 4 + 아이콘 칸 18의 절반
    static let menuIconColumnCenter: CGFloat = listInset + 4 + 16 + 4 + 9
    static let compactProgressWidth: CGFloat = 22
    /// 하위 메뉴 줄 사이 간격과 줄의 위아래 여백(이전 값 2·4 의 70%). 상위 제목 줄에는 쓰지 않는다.
    static let childSpacing: CGFloat = 1.4
    static let childRowPadding: CGFloat = 2.8
}

// MARK: - Sidebar Row Progress Indicator

enum SidebarProgressState: Equatable {
    case idle
    case indeterminate
    case determinate(fraction: Double)

    var isActive: Bool {
        switch self {
        case .idle: return false
        case .indeterminate, .determinate: return true
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .idle:
            return ""
        case .indeterminate:
            return "진행 중"
        case .determinate(let fraction):
            let percent = Int(round(fraction * 100))
            return "\(percent)% 진행 중"
        }
    }
}

@MainActor
enum SidebarProgressCalculator {
    private typealias Item = (downloaded: Int64, total: Int64, fraction: Double)

    static func calculateNative(jobs: [JobRecord]) -> SidebarProgressState {
        combine(nativeItems(jobs))
    }

    static func calculateTorrent(tasks: [TorrentDownloadTask]) -> SidebarProgressState {
        combine(torrentItems(tasks))
    }

    static func calculateAggregate(jobs: [JobRecord], torrentTasks: [TorrentDownloadTask]) -> SidebarProgressState {
        combine(nativeItems(jobs) + torrentItems(torrentTasks))
    }

    private static func nativeItems(_ jobs: [JobRecord]) -> [Item] {
        jobs.filter { $0.state.isActive }
            .map { ($0.downloadedBytes, $0.totalBytes, $0.progressPercent / 100.0) }
    }

    private static func torrentItems(_ tasks: [TorrentDownloadTask]) -> [Item] {
        tasks.filter { $0.state == .running }
            .map { ($0.downloadedBytes, $0.totalBytes, $0.progress) }
    }

    /// 모든 작업의 크기를 알면 바이트 가중 비율, 작업이 하나뿐이면 그 작업의 실제 비율을 쓴다.
    /// 그 밖에 크기를 모르는 작업이 하나라도 있으면 비율을 만들지 않는다.
    private static func combine(_ items: [Item]) -> SidebarProgressState {
        guard !items.isEmpty else { return .idle }
        if items.allSatisfy({ $0.total > 0 }) {
            let total = items.reduce(0.0) { $0 + Double($1.total) }
            let done = items.reduce(0.0) { $0 + Double(min(max($1.downloaded, 0), $1.total)) }
            return .determinate(fraction: done / total)
        }
        if items.count == 1, items[0].fraction > 0 {
            return .determinate(fraction: min(items[0].fraction, 1.0))
        }
        return .indeterminate
    }
}

private struct SidebarRowProgressModifier: ViewModifier {
    var progress: SidebarProgressState
    var horizontalInset: CGFloat
    var compact: Bool

    @Environment(\.bkPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if progress.isActive {
                GeometryReader { geo in
                    let width = compact ? SidebarMetrics.compactProgressWidth : max(geo.size.width - (horizontalInset * 2), 0)
                    let leading = compact
                        ? SidebarMetrics.menuIconColumnCenter - SidebarMetrics.listInset - width / 2
                        : horizontalInset
                    if width > 0 {
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(palette.accentColor.opacity(0.18))

                            switch progress {
                            case .determinate(let fraction):
                                Capsule()
                                    .fill(palette.accentColor)
                                    .frame(width: max(width * CGFloat(min(max(fraction, 0.0), 1.0)), 2))
                            case .indeterminate:
                                if reduceMotion {
                                    Capsule()
                                        .fill(palette.accentColor.opacity(0.6))
                                } else {
                                    SidebarIndeterminateSegment(trackWidth: width, color: palette.accentColor)
                                        .id(width)
                                }
                            case .idle:
                                EmptyView()
                            }
                        }
                        .frame(width: width, height: 2)
                        .clipShape(Capsule())
                        .offset(x: leading, y: geo.size.height - 2)
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

private struct SidebarIndeterminateSegment: View {
    let trackWidth: CGFloat
    let color: Color
    @State private var moved = false

    var body: some View {
        let segment = max(trackWidth * 0.35, 8)
        Capsule()
            .fill(color)
            .frame(width: segment)
            .offset(x: moved ? trackWidth : -segment)
            .onAppear {
                withAnimation(.linear(duration: 1.1).repeatForever(autoreverses: false)) {
                    moved = true
                }
            }
    }
}
