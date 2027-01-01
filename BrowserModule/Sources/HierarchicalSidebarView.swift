import SwiftUI
import AppKit

/// The three explicit sidebar states offered from the existing sidebar button. `expanded` pins the full menu,
/// `collapsed` keeps the icon rail, and `hidden` removes the sidebar's layout width entirely.
enum SidebarDisplayMode: String, CaseIterable {
    case expanded
    case collapsed
    case hidden

    var menuTitle: String {
        switch self {
        case .expanded: return "사이드바 펼치기"
        case .collapsed: return "사이드바 접기"
        case .hidden: return "사이드바 숨기기"
        }
    }
}

struct HierarchicalSidebarView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var navModel: UnifiedNavigationModel
    var onRequestDownloadInput: () -> Void
    var isCompact: Bool
    var isHoverPreviewing: Bool
    var contentWidth: CGFloat?
    var onSelectSidebarMode: ((SidebarDisplayMode) -> Void)?
    @ObservedObject private var workspace: SAWWorkspace
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var torrentSession = TorrentPeerDownloadSession.shared
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared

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
    /// 처음에는 하위 메뉴를 모두 접어 둔다.
    private static let defaultExpandedDestinations: Set<MainNavDestination> = []
    /// 접힘/펼침 기본값을 바꾼 버전. 이 값보다 낮으면 이전 '전체 펼침' 저장값을 한 번 접는다.
    private static let expandedMigrationKey = "HierarchicalSidebarView.expandedMigrationVersion"
    private static let currentExpandedMigrationVersion = 1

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
        case .capture: return "capture"
        case .dictation: return "dictation"
        case .appSettings: return "appSettings"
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
        case "capture": return .capture
        case "dictation": return .dictation
        case "appSettings": return .appSettings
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
    @AppStorage(expandedMigrationKey) private var expandedMigrationVersion: Int = 0
    @State private var expandedDestinations: Set<MainNavDestination> = []
    /// '프로젝트 목록' 줄로 플래너 전체를 연 상태. 프로젝트 줄과 동시에 강조되지 않게 한다.
    @State private var plannerListActive = false

    #if HTT_HOST
    private static let persistedExpandedCommandSectionsKey = "HierarchicalSidebarView.expandedCommandSections"
    private static let defaultExpandedCommandSections: Set<String> = []
    /// 이전 버전의 '전체 펼침'이 포함하던 기본 섹션 id (마이그레이션 판별용).
    private static let legacyExpandedCommandSectionIDs: Set<String> = ["tools", "app"]
    @AppStorage(persistedExpandedCommandSectionsKey) private var persistedExpandedCommandSectionsRaw: String?
    @State private var expandedCommandSections: Set<String> = []
    #endif

    private static let topDestinations: [MainNavDestination] = [
        .browser,
        .downloads,
        .planner,
        .translation,
        .inputHelper,
        .macManagement,
        .server
    ]

    private static let bottomDestinations: [MainNavDestination] = [
        .help
    ]

    private var headerButtonSize: CGFloat { isCompact ? SidebarMetrics.compactRailWidth / 2 : 24 }

    private var activeQueueCount: Int {
        appModel.jobs.filter { !$0.state.isTerminal || $0.state == .interrupted || $0.state == .selectionChanged }.count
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

    init(
        appModel: AppModel,
        navModel: UnifiedNavigationModel,
        onRequestDownloadInput: @escaping () -> Void,
        isCompact: Bool = false,
        isHoverPreviewing: Bool = false,
        contentWidth: CGFloat? = nil,
        onSelectSidebarMode: ((SidebarDisplayMode) -> Void)? = nil
    ) {
        self.appModel = appModel
        self.navModel = navModel
        self.onRequestDownloadInput = onRequestDownloadInput
        self.isCompact = isCompact
        self.isHoverPreviewing = isHoverPreviewing
        self.contentWidth = contentWidth
        self.onSelectSidebarMode = onSelectSidebarMode
        self._workspace = ObservedObject(wrappedValue: appModel.sawWorkspace)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let onSelectSidebarMode {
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
                    Menu {
                        Button(SidebarDisplayMode.expanded.menuTitle) { onSelectSidebarMode(.expanded) }
                        Button(SidebarDisplayMode.collapsed.menuTitle) { onSelectSidebarMode(.collapsed) }
                        Button(SidebarDisplayMode.hidden.menuTitle) { onSelectSidebarMode(.hidden) }
                    } label: {
                        Image(systemName: "sidebar.left")
                            .frame(width: headerButtonSize, height: 28)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("사이드바 표시 방식")
                    .accessibilityHint("펼치기, 접기, 숨기기 중에서 선택합니다")
                    .help("사이드바 표시 방식: 펼치기, 접기, 숨기기")
                    Spacer(minLength: 0)
                }
                // 접힌 레일에서는 두 버튼(각 23pt)을 46pt 레일에 빈틈없이 둔다.
                .padding(.leading, isCompact ? 0 : SidebarMetrics.menuIconColumnCenter - headerButtonSize * 1.5)
                .padding(.trailing, isCompact ? 0 : 8)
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
            migrateLegacyExpandedStateIfNeeded()
            restoreExpandedDestinationsIfNeeded()
            #if HTT_HOST
            restoreExpandedCommandSectionsIfNeeded()
            hostExport.refreshHostCommands()
            #endif
        }
        .onChange(of: persistedExpandedRaw) { _ in
            restoreExpandedDestinationsIfNeeded()
        }
        #if HTT_HOST
        .onChange(of: persistedExpandedCommandSectionsRaw) { _ in
            restoreExpandedCommandSectionsIfNeeded()
        }
        .onChange(of: hostExport.hostedToolID) { _ in
            revealHostSectionIfNeeded()
        }
        #endif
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
                VStack(spacing: SidebarMetrics.rowSpacing) {
                    ForEach(Self.topDestinations) { dest in
                        if dest == .browser && playgroundStore.isConnected { loungeNode }
                        destinationNode(dest)
                    }
                    #if HTT_HOST
                    hostCommandSectionsView
                    #endif
                }
                .padding(.top, 10)
                .padding(.horizontal, isCompact ? SidebarMetrics.compactListInset : SidebarMetrics.listInset)
            }

            SidebarUsageSection(isCompact: isCompact) { url in
                appModel.openExternalURLs([url.absoluteString])
                navModel.navigateTo(destination: .browser, appModel: appModel,
                                    selectTool: selectTool, clearTool: clearHostedTool)
            }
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
                HStack(spacing: isCompact ? 0 : 6) {
                    Image(systemName: MainNavDestination.help.iconName)
                        .frame(width: 14, height: 14, alignment: .center)
                    if !isCompact {
                        Text(MainNavDestination.help.rawValue)
                    }
                    Spacer(minLength: 0)
                }
                .font(.caption)
                .foregroundColor(palette.textColor)
                .padding(.leading, isCompact ? (SidebarMetrics.compactRailWidth - 14) / 2 : 10)
                .padding(.trailing, isCompact ? 0 : 10)
                .frame(maxWidth: .infinity)
                .frame(height: BrowserView.footerHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sidebarRowHover(isSelected: navModel.destination == .help, cornerRadius: 6)
            .accessibilityLabel(MainNavDestination.help.rawValue)
        }
    }

    private func isExpandable(_ dest: MainNavDestination) -> Bool {
        switch dest {
        case .browser, .downloads, .planner, .translation, .inputHelper, .macManagement:
            return true
        default:
            return false
        }
    }

    private var expandableDestinations: Set<MainNavDestination> {
        Set((Self.topDestinations + Self.bottomDestinations).filter { isExpandable($0) })
    }

    private var allExpanded: Bool {
        let destinationsExpanded = expandableDestinations.isSubset(of: expandedDestinations)
        #if HTT_HOST
        return destinationsExpanded && expandableCommandSectionIDs.isSubset(of: expandedCommandSections)
        #else
        return destinationsExpanded
        #endif
    }

    private func toggleAllExpanded() {
        if allExpanded {
            expandedDestinations.subtract(expandableDestinations)
            #if HTT_HOST
            expandedCommandSections.removeAll()
            persistCommandSectionPreference()
            #endif
        } else {
            expandedDestinations.formUnion(expandableDestinations)
            #if HTT_HOST
            expandedCommandSections.formUnion(expandableCommandSectionIDs)
            persistCommandSectionPreference()
            hostExport.refreshHostCommands()
            #endif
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

    /// 제목 클릭: 그룹을 펼친 채로 두고(이미 펼쳤어도 접지 않음) 첫 하위 메뉴 동작을 그대로 실행. 다른 그룹은 건드리지 않는다.
    private func openGroupFirstChild(_ dest: MainNavDestination) {
        if !expandedDestinations.contains(dest) {
            expandedDestinations.insert(dest)
            persistExplicitUserPreference()
        }
        switch dest {
        case .browser: selectBrowserWebFirst()
        case .downloads: selectDownloadsQueueFirst()
        case .planner: selectPlannerListFirst()
        case .translation: navModel.selectTranslationChild("mail", selectTool: selectTool)
        case .inputHelper: navModel.selectInputChild("input.appLanguage", selectTool: selectTool)
        case .macManagement: selectMacHomeFirst()
        default: break
        }
    }

    private func selectBrowserWebFirst() {
        navModel.navigateTo(destination: .browser, appModel: appModel,
                            selectTool: selectTool, clearTool: clearHostedTool)
        appModel.presentWebBrowsing()
    }

    private func selectDownloadsQueueFirst() {
        navModel.selectDownloadTab(.queue, appModel: appModel, clearTool: clearHostedTool)
    }

    private func selectPlannerListFirst() {
        plannerListActive = true
        navModel.navigateTo(destination: .planner, appModel: appModel,
                            selectTool: selectTool, clearTool: clearHostedTool)
    }

    private func selectMacHomeFirst() {
        navModel.navigateTo(destination: .macManagement, appModel: appModel,
                            selectTool: selectTool, clearTool: clearHostedTool)
    }

    private func persistExplicitUserPreference() {
        persistedExpandedRaw = Self.encodeExpandedDestinations(expandedDestinations)
    }

    private func restoreExpandedDestinationsIfNeeded() {
        expandedDestinations = Self.decodeExpandedDestinations(from: persistedExpandedRaw)
    }

    /// 이전 업데이트가 저장한 '전체 펼침' 상태만 한 번 접는다. 사용자가 개별로 접거나 펼친 값은 그대로 둔다.
    private func migrateLegacyExpandedStateIfNeeded() {
        guard expandedMigrationVersion < Self.currentExpandedMigrationVersion else { return }
        if let raw = persistedExpandedRaw,
           Self.decodeExpandedDestinations(from: raw).isSuperset(of: expandableDestinations) {
            persistedExpandedRaw = ""
        }
        #if HTT_HOST
        if let raw = persistedExpandedCommandSectionsRaw,
           Set(raw.split(separator: ",").map(String.init)).isSuperset(of: Self.legacyExpandedCommandSectionIDs) {
            persistedExpandedCommandSectionsRaw = ""
        }
        #endif
        expandedMigrationVersion = Self.currentExpandedMigrationVersion
    }

    /// 하위 줄로 옮긴 목적지의 부모 줄. 부모가 없으면 자기 자신.
    private func parentDestination(of dest: MainNavDestination) -> MainNavDestination {
        switch dest {
        case .usbDrives: return .macManagement
        case .dictation, .clipboardHistory: return .inputHelper
        default: return dest
        }
    }

    private func revealParentIfNeeded(_ dest: MainNavDestination) {
        let parent = parentDestination(of: dest)
        if isExpandable(parent) && !expandedDestinations.contains(parent) {
            expandedDestinations.insert(parent)
        }
    }

    private func revealSettingsOwnerParentIfNeeded() {
        if navModel.destination == .settings, let owner = navModel.settingsOwner {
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
            HStack(spacing: isCompact ? 3 : 4) {
                if !isCompact {
                    Spacer()
                        .frame(width: 16)
                }
                Button {
                    navModel.navigateTo(destination: .browser, appModel: appModel,
                                        selectTool: selectTool, clearTool: clearHostedTool)
                    appModel.setLoungePresented(true)
                } label: {
                    HStack(spacing: isCompact ? 0 : 8) {
                        Image(systemName: "sofa")
                            .font(.system(size: 14))
                            .frame(width: 18, height: 18, alignment: .center)
                            .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                        if !isCompact {
                            Text("라운지")
                                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                                .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                                .lineLimit(1)
                        }
                        if !isCompact {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(maxWidth: isCompact ? .infinity : nil, alignment: .center)
                    .padding(.vertical, 5)
                    .padding(.trailing, isCompact ? 0 : 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("라운지: 모아보기와 회원들이 나눈 즐겨찾기·메모")
                .accessibilityLabel("라운지")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            }
            .padding(.leading, isCompact ? 0 : 4)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(isSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isSelected, cornerRadius: 7)
        }
    }

    @ViewBuilder
    private func destinationNode(_ dest: MainNavDestination) -> some View {
        let hasChildren = isExpandable(dest)
        let isExpanded = hasChildren && expandedDestinations.contains(dest)
        let isDestDirectSelected = (parentDestination(of: navModel.destination) == dest)
        let isSettingsOwnerSelected = (navModel.destination == .settings && navModel.settingsOwner?.correspondingDestination == dest)
        // 라운지가 보이는 동안에는 '브라우저' 대신 '라운지' 줄이 선택된다.
        // 펼침 부모는 자식 줄이 현재 위치를 표시하므로 절대 선택 강조를 갖지 않는다(실제 선택은 leaf 하나).
        let isDestSelected = !hasChildren && (isDestDirectSelected || isSettingsOwnerSelected)
        // 다운로드를 펼치면 하위 줄이 진행률을 보여 주므로 상위 줄에는 표시하지 않는다.
        let parentProgress: SidebarProgressState = dest == .downloads && !isExpanded ? downloadsAggregateProgress : .idle

        VStack(spacing: 1) {
            HStack(spacing: isCompact ? 3 : 4) {
                if hasChildren {
                    Button {
                        toggleExpanded(dest)
                    } label: {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(palette.mutedColor)
                            .frame(width: isCompact ? 12 : 16, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isExpanded ? "접기" : "펼치기")
                    .accessibilityLabel("\(dest.rawValue) \(isExpanded ? "접기" : "펼치기")")
                    .accessibilityAddTraits(.isButton)
                } else {
                    Spacer()
                        .frame(width: isCompact ? 12 : 16)
                }

                Button {
                    if hasChildren {
                        // 펼침 부모 제목: 항상 펼친 상태로 보장하고 첫 하위 메뉴를 실제 클릭과 같은 경로로 선택한다. 접지 않는다.
                        openGroupFirstChild(dest)
                    } else {
                        navModel.navigateTo(
                            destination: dest,
                            appModel: appModel,
                            selectTool: selectTool,
                            clearTool: clearHostedTool
                        )
                    }
                } label: {
                    let iconColor: Color = isDestSelected ? palette.accentColor : palette.textColor

                    HStack(spacing: isCompact ? 0 : 8) {
                        Image(systemName: dest.iconName)
                            .font(.system(size: 14))
                            .frame(width: 18, height: 18, alignment: .center)
                            .foregroundColor(iconColor)

                        if !isCompact {
                            Text(dest.rawValue)
                                .font(.system(size: 13, weight: isDestSelected ? .semibold : .regular))
                                .foregroundColor(isDestSelected ? palette.accentColor : palette.textColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 5)
                    .padding(.trailing, isCompact ? 0 : 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(dest.rawValue)
                .accessibilityLabel(dest.rawValue)
                .accessibilityValue(hasChildren ? (isExpanded ? "펼침" : "접힘") : parentProgress.accessibilityDescription)
                .accessibilityAddTraits(isDestSelected ? [.isButton, .isSelected] : [.isButton])

                if !isCompact, let gear = featureGearInfo(for: dest) {
                    Button {
                        gear.action()
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.system(size: 12))
                            .foregroundColor(gear.isSelected ? palette.accentColor : palette.mutedColor)
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(gear.isSelected ? palette.accentSoftColor : Color.clear)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(gear.help)
                    .accessibilityLabel(gear.axLabel)
                    .accessibilityAddTraits(gear.isSelected ? [.isButton, .isSelected] : [.isButton])
                }
            }
            .padding(.leading, isCompact ? 3 : 4)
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
                    .padding(.bottom, SidebarMetrics.groupBottomPadding)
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
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private var browserChildren: some View {
        VStack(spacing: SidebarMetrics.childSpacing) {
            // 기존 부모 제목의 본문(열린 탭·브라우저 홈)으로 가는 유일한 길.
            childLeafRow(
                label: "웹 탐색",
                icon: "safari",
                isSelected: navModel.destination == .browser && !isLoungeShown,
                help: "웹 탐색: 열린 탭 또는 브라우저 홈"
            ) {
                selectBrowserWebFirst()
            }
            childLeafRow(
                label: "방문 기록",
                icon: "clock",
                isSelected: isBrowserPaneSelected(.history),
                help: visitHistoryInstantClearEnabled
                    ? "방문 기록 (⚠️ 우클릭 시 확인 없이 전체 삭제)"
                    : nil,
                onSecondaryClick: visitHistoryInstantClearEnabled ? { instantClearVisitHistory() } : nil
            ) {
                openBrowserPane(.history)
            }
            childLeafRow(label: "아이디·비밀번호", icon: "key", isSelected: isBrowserPaneSelected(.credentials), help: "아이디·비밀번호: 사이트별 로그인 계정 관리") {
                openBrowserPane(.credentials)
            }
            childLeafRow(label: "제스쳐", icon: "hand.draw", isSelected: isBrowserPaneSelected(.gestures), help: "제스쳐: 마우스 제스쳐와 단축키") {
                openBrowserPane(.gestures)
            }
        }
    }

    @AppStorage(VisitHistoryInstantClear.defaultsKey) private var visitHistoryInstantClearEnabled: Bool = true

    /// 방문 기록 메뉴 우클릭 즉시 삭제. 기존 clearAllHistory 경로 재사용, 실패 시 무알림, 재우클릭으로 재시도.
    private func instantClearVisitHistory() {
        guard VisitHistoryInstantClear.isEnabled else { return }
        let store = appModel.visitHistory
        // 이미 비어 있어도 clearAllHistory로 쓰기 차단 여부를 확인한다. 실패 시 화면을 열지 않는다.
        // 실패 시 알림/화면 전환 없이 조용히 종료한다. 다시 우클릭하면 재시도된다.
        guard store.clearAllHistory(silently: true), store.items.isEmpty else { return }
        openBrowserPane(.history)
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

    /// 하위 메뉴 한 줄(브라우저 화면, 번역·입력 도우미 기능, 기능 설정). 같은 들여쓰기·여백·선택 표시를 쓴다.
    private func childLeafRow(
        label: String,
        icon: String,
        isSelected: Bool,
        help: String? = nil,
        onSecondaryClick: (() -> Void)? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: isCompact ? 0 : 6) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .frame(width: 14, height: 14, alignment: .center)
                    .foregroundColor(isSelected ? palette.accentColor : palette.mutedColor)
                if !isCompact {
                    Text(label)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, isCompact ? SidebarMetrics.compactChildLeadingInset : SidebarMetrics.childLeadingInset)
            .padding(.trailing, isCompact ? 0 : 8)
            .padding(.vertical, SidebarMetrics.childRowPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isSelected ? palette.accentSoftColor : Color.clear)
        )
        .sidebarRowHover(isSelected: isSelected, cornerRadius: 6)
        .overlay {
            if let onSecondaryClick {
                SidebarRightClickCatcher(action: onSecondaryClick)
            }
        }
        .help(help ?? label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    @ViewBuilder
    private var downloadsChildren: some View {
        VStack(spacing: SidebarMetrics.childSpacing) {
            let isQueueSelected = (navModel.destination == .downloads && navModel.downloadTab == .queue)
            let queueIconColor: Color = isQueueSelected ? palette.accentColor : palette.mutedColor
            Button {
                selectDownloadsQueueFirst()
            } label: {
                HStack(spacing: isCompact ? 0 : 6) {
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 11))
                        .frame(width: 14, height: 14, alignment: .center)
                        .foregroundColor(queueIconColor)
                    if !isCompact {
                        Text("진행 중")
                            .font(.system(size: 12, weight: isQueueSelected ? .semibold : .regular))
                            .foregroundColor(isQueueSelected ? palette.accentColor : palette.textColor)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, isCompact ? SidebarMetrics.compactChildLeadingInset : SidebarMetrics.childLeadingInset)
                .padding(.trailing, isCompact ? 0 : 8)
                .padding(.vertical, SidebarMetrics.childRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isQueueSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isQueueSelected, cornerRadius: 6)
            .sidebarRowProgress(nativeDownloadProgress, horizontalInset: SidebarMetrics.childLeadingInset, compact: isCompact)
            .accessibilityLabel("진행 중")
            .accessibilityValue(nativeDownloadProgress.accessibilityDescription)
            .accessibilityAddTraits(isQueueSelected ? [.isButton, .isSelected] : [.isButton])

            let isTorrentSelected = (navModel.destination == .downloads && navModel.downloadTab == .torrent)
            let torrentIconColor: Color = isTorrentSelected ? palette.accentColor : palette.mutedColor
            Button {
                navModel.selectDownloadTab(.torrent, appModel: appModel, clearTool: clearHostedTool)
            } label: {
                HStack(spacing: isCompact ? 0 : 6) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 11, height: 11, alignment: .center)
                        .frame(width: 14, height: 14, alignment: .center)
                        .foregroundColor(torrentIconColor)
                    if !isCompact {
                        Text("토렌트")
                            .font(.system(size: 12, weight: isTorrentSelected ? .semibold : .regular))
                            .foregroundColor(isTorrentSelected ? palette.accentColor : palette.textColor)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, isCompact ? SidebarMetrics.compactChildLeadingInset : SidebarMetrics.childLeadingInset)
                .padding(.trailing, isCompact ? 0 : 8)
                .padding(.vertical, SidebarMetrics.childRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isTorrentSelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isTorrentSelected, cornerRadius: 6)
            .sidebarRowProgress(torrentProgress, horizontalInset: SidebarMetrics.childLeadingInset, compact: isCompact)
            .accessibilityLabel("토렌트")
            .accessibilityValue(torrentProgress.accessibilityDescription)
            .accessibilityAddTraits(isTorrentSelected ? [.isButton, .isSelected] : [.isButton])

            let isHistorySelected = (navModel.destination == .downloads && navModel.downloadTab == .history)
            Button {
                navModel.selectDownloadTab(.history, appModel: appModel, clearTool: clearHostedTool)
            } label: {
                HStack(spacing: isCompact ? 0 : 6) {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                        .frame(width: 14, height: 14, alignment: .center)
                        .foregroundColor(isHistorySelected ? palette.accentColor : palette.mutedColor)
                    if !isCompact {
                        Text("완료")
                            .font(.system(size: 12, weight: isHistorySelected ? .semibold : .regular))
                            .foregroundColor(isHistorySelected ? palette.accentColor : palette.textColor)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, isCompact ? SidebarMetrics.compactChildLeadingInset : SidebarMetrics.childLeadingInset)
                .padding(.trailing, isCompact ? 0 : 8)
                .padding(.vertical, SidebarMetrics.childRowPadding)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHistorySelected ? palette.accentSoftColor : Color.clear)
            )
            .sidebarRowHover(isSelected: isHistorySelected, cornerRadius: 6)
            .help("완료된 다운로드 기록")
            .accessibilityLabel("완료 다운로드")
            .accessibilityAddTraits(isHistorySelected ? [.isButton, .isSelected] : [.isButton])
        }
    }

    @ViewBuilder
    private var plannerChildren: some View {
        let activeProjects = workspace.store.projects.filter { !$0.archived }
        let isListSelected = navModel.destination == .planner && (plannerListActive || activeProjects.isEmpty)
        VStack(spacing: SidebarMetrics.childSpacing) {
            // 기존 워크스페이스 전체 화면. 프로젝트가 없어도 항상 열 수 있다.
            childLeafRow(label: "프로젝트 목록", icon: "list.bullet", isSelected: isListSelected) {
                selectPlannerListFirst()
            }
            ForEach(activeProjects) { proj in
                    let isProjectSelected = (navModel.destination == .planner && !plannerListActive && proj.id == workspace.selectedProjectID)
                    let projectIconColor: Color = isProjectSelected ? palette.accentColor : palette.mutedColor
                    // 진행 표시는 오른쪽 플래너 화면에만 둔다. 왼쪽은 프로젝트 이동 줄만.
                    let projectProgress: SidebarProgressState = .idle

                    Button {
                        plannerListActive = false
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
                        HStack(spacing: isCompact ? 0 : 6) {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                                .frame(width: 14, height: 14, alignment: .center)
                                .foregroundColor(projectIconColor)
                            if !isCompact {
                                Text(proj.title)
                                    .font(.system(size: 12, weight: isProjectSelected ? .semibold : .regular))
                                    .foregroundColor(isProjectSelected ? palette.accentColor : palette.textColor)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, isCompact ? SidebarMetrics.compactChildLeadingInset : SidebarMetrics.childLeadingInset)
                        .padding(.trailing, isCompact ? 0 : 8)
                        .padding(.vertical, SidebarMetrics.childRowPadding)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isProjectSelected ? palette.accentSoftColor : Color.clear)
                    )
                    .sidebarRowHover(isSelected: isProjectSelected, cornerRadius: 6)
                    .sidebarRowProgress(projectProgress, horizontalInset: SidebarMetrics.childLeadingInset, compact: isCompact)
                    .help(proj.title)
                    .accessibilityLabel("프로젝트: \(proj.title)")
                    .accessibilityValue(projectProgress.accessibilityDescription)
                    .accessibilityAddTraits(isProjectSelected ? [.isButton, .isSelected] : [.isButton])
            }
        }
        .onChange(of: navModel.destination) { newValue in
            if newValue != .planner { plannerListActive = false }
        }
    }

    @ViewBuilder
    private var translationChildren: some View {
        VStack(spacing: SidebarMetrics.childSpacing) {
            // 한 줄 목적지: 누르면 오른쪽 본문만 바뀐다. 실행·취소·원문보기·상태는 본문에서 한다.
            translationLeaf(childID: "mail", label: "메일 번역", icon: "envelope")
            translationLeaf(childID: "screen", label: "화면 번역", icon: "viewfinder")
            translationLeaf(childID: "browser", label: "번역 확장", icon: "puzzlepiece.extension")
        }
    }

    private func translationLeaf(childID: String, label: String, icon: String) -> some View {
        childLeafRow(
            label: label,
            icon: icon,
            isSelected: navModel.destination == .translation && navModel.activeTranslationChild == childID
        ) {
            navModel.selectTranslationChild(childID, selectTool: selectTool)
        }
    }

    @ViewBuilder
    private var inputHelperChildren: some View {
        let items: [(id: String, label: String, icon: String)] = [
            ("input.appLanguage", "앱별 언어", "character.bubble"),
            ("input.koreanTypo", "한글 오타 교정", "pencil.and.outline"),
            ("input.personalDictionary", "개인 사전", "book"),
            ("input.trackpad", "트랙패드 잠금", "hand.raised")
        ]
        VStack(spacing: SidebarMetrics.childSpacing) {
            ForEach(items, id: \.id) { item in
                childLeafRow(
                    label: item.label,
                    icon: item.icon,
                    isSelected: navModel.destination == .inputHelper && navModel.activeInputChild == item.id
                ) {
                    navModel.selectInputChild(item.id, selectTool: selectTool)
                }
            }

            #if HTT_HOST
            destinationLeaf(.dictation, selected: isHostDestinationSelected(.dictation))
            #endif
            destinationLeaf(.clipboardHistory, selected: navModel.destination == .clipboardHistory, help: "클립보드: 입력 및 붙여넣기")
        }
    }

    @ViewBuilder
    private var macManagementChildren: some View {
        VStack(spacing: SidebarMetrics.childSpacing) {
            childLeafRow(label: "관리 홈", icon: "house", isSelected: navModel.destination == .macManagement) {
                selectMacHomeFirst()
            }
            destinationLeaf(.usbDrives, selected: navModel.destination == .usbDrives)
        }
    }

    /// 오른쪽 목적지로만 이동하는 하위 한 줄.
    private func destinationLeaf(_ dest: MainNavDestination, selected: Bool, help: String? = nil) -> some View {
        childLeafRow(label: dest.rawValue, icon: dest.iconName, isSelected: selected, help: help) {
            navModel.navigateTo(destination: dest, appModel: appModel,
                                selectTool: selectTool, clearTool: clearHostedTool)
        }
    }

    #if HTT_HOST
    /// 번역 실행/상태/취소 섹션 id: 오른쪽 본문(화면 번역)이 같은 명령을 보여 주므로 사이드바 하단 목록에서는 제외한다.
    private static let embeddedTranslationSectionID = "translationActions"
    /// 펼침 버튼을 가진 호스트 섹션 id. 나머지 호스트 섹션은 한 줄 목적지다.
    private static let groupedCommandSectionIDs: Set<String> = []

    private var sidebarCommandSections: [HTDHostCommandSection] {
        hostExport.hostCommandSections.filter { $0.id != Self.embeddedTranslationSectionID }
    }

    private var expandableCommandSectionIDs: Set<String> {
        Set(sidebarCommandSections.map(\.id)).intersection(Self.groupedCommandSectionIDs)
    }

    @ViewBuilder
    private var hostCommandSectionsView: some View {
        // 왼쪽은 이동 목적지만: 모두 펼침 없는 한 줄이다. 상태·설정·실행은 오른쪽 본문에서 한다.
        hostDestinationRow(.capture, title: MainNavDestination.capture.rawValue, icon: MainNavDestination.capture.iconName)
        hostDestinationRow(.appSettings, title: "앱 설정", icon: MainNavDestination.appSettings.iconName)
    }

    private func toggleCommandSection(_ id: String) {
        if expandedCommandSections.contains(id) {
            expandedCommandSections.remove(id)
        } else {
            expandedCommandSections.insert(id)
        }
        persistCommandSectionPreference()
    }

    private func persistCommandSectionPreference() {
        persistedExpandedCommandSectionsRaw = expandedCommandSections.sorted().joined(separator: ",")
    }

    private func restoreExpandedCommandSectionsIfNeeded() {
        guard let raw = persistedExpandedCommandSectionsRaw else {
            expandedCommandSections = Self.defaultExpandedCommandSections
            return
        }
        expandedCommandSections = Set(raw.split(separator: ",").map(String.init))
    }

    /// 선택한 호스트 목적지의 부모 섹션을 자동으로 펼친다.
    private func revealHostSectionIfNeeded() {
        switch hostedToolID {
        case "capture", "dictation":
            if !expandedCommandSections.contains("tools") {
                expandedCommandSections.insert("tools")
                persistCommandSectionPreference()
            }
        default:
            break
        }
    }

    private func isHostDestinationSelected(_ dest: MainNavDestination) -> Bool {
        navModel.destination == dest && hostedToolID == Self.hostToolID(for: dest)
    }

    private static func hostToolID(for dest: MainNavDestination) -> String {
        switch dest {
        case .capture: return "capture"
        case .dictation: return "dictation"
        default: return "appSettings"
        }
    }

    /// 이동만 한다: 행을 눌러도 캡처·녹화·받아쓰기·종료 같은 동작은 실행하지 않고 오른쪽 본문만 바꾼다.
    private func openHostDestination(_ dest: MainNavDestination) {
        navModel.navigateTo(
            destination: dest,
            appModel: appModel,
            selectTool: selectTool,
            clearTool: clearHostedTool
        )
    }

    /// 상위 줄과 같은 모양의 한 줄 목적지(펼침 버튼 없음).
    @ViewBuilder
    private func hostDestinationRow(_ dest: MainNavDestination, title: String, icon: String) -> some View {
        let isSelected = isHostDestinationSelected(dest)
        HStack(spacing: isCompact ? 3 : 4) {
            Spacer()
                .frame(width: isCompact ? 12 : 16)
            Button {
                openHostDestination(dest)
            } label: {
                HStack(spacing: isCompact ? 0 : 8) {
                    Image(systemName: icon)
                        .font(.system(size: 14))
                        .frame(width: 18, height: 18, alignment: .center)
                        .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                    if !isCompact {
                        Text(title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                            .foregroundColor(isSelected ? palette.accentColor : palette.textColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 5)
                .padding(.trailing, isCompact ? 0 : 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        }
        .padding(.leading, isCompact ? 3 : 4)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected ? palette.accentSoftColor : Color.clear)
        )
        .sidebarRowHover(isSelected: isSelected, cornerRadius: 7)
    }
    #endif

    /// 기능 제목 행의 독립 톱니 버튼 정보. 브라우저는 기존 일반 설정(openBrowserPane), 나머지는 기능별 설정 소유자로 이동한다.
    private func featureGearInfo(for dest: MainNavDestination) -> (help: String, axLabel: String, isSelected: Bool, action: () -> Void)? {
        let owner: SettingsOwner
        let ax: String
        switch dest {
        case .browser:
            return ("주소창·브라우저 설정", "브라우저 설정", isBrowserPaneSelected(.general), { openBrowserPane(.general) })
        case .downloads: owner = .downloads; ax = "다운로드 설정"
        case .planner: owner = .planner; ax = "플래너 설정"
        case .translation: owner = .translation; ax = "번역 설정"
        case .inputHelper: owner = .inputHelper; ax = "입력 도우미 설정"
        case .macManagement: owner = .macManagement; ax = "Mac 관리 설정"
        default: return nil
        }
        return (ax, ax, navModel.destination == .settings && navModel.settingsOwner == owner, {
            navModel.openFeatureSettings(
                for: owner,
                appModel: appModel,
                currentToolID: hostedToolID,
                selectTool: selectTool,
                clearTool: clearHostedTool
            )
        })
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
    static let compactRailWidth: CGFloat = 46
    static let compactListInset: CGFloat = 3
    /// 상위 메뉴 아이콘 중심 x: 목록 여백 + 행 여백 4 + 펼침 버튼 16 + 간격 4 + 아이콘 칸 18의 절반
    static let menuIconColumnCenter: CGFloat = listInset + 4 + 16 + 4 + 9
    /// 접힌 레일(46pt)에서의 아이콘 중심 x: 목록 여백 3 + 행 여백 3 + 펼침 버튼 12 + 간격 3 + 아이콘 칸 18의 절반
    static let compactIconColumnCenter: CGFloat = compactListInset + 3 + 12 + 3 + 9
    static let compactProgressWidth: CGFloat = 22
    /// 상위 메뉴 줄 사이 간격.
    static let rowSpacing: CGFloat = 3
    /// 펼쳐진 그룹 아래 호흡 여백: 다음 상위 메뉴와 떨어뜨린다.
    static let groupBottomPadding: CGFloat = 5
    /// 하위 메뉴 들여쓰기: 아이콘 중심이 상위 메뉴 아이콘 중심(menuIconColumnCenter)에 맞는다.
    static let childLeadingInset: CGFloat = 26
    /// 접힌 레일에서의 하위 메뉴 들여쓰기: 아이콘 중심이 compactIconColumnCenter(30)에 맞는다.
    static let compactChildLeadingInset: CGFloat = 20
    /// 하위 메뉴 줄 사이 간격과 줄의 위아래 여백. 클릭·터치 높이를 약 23pt로 확보한다.
    static let childSpacing: CGFloat = 1
    static let childRowPadding: CGFloat = 2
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
                        ? SidebarMetrics.compactIconColumnCenter - SidebarMetrics.compactListInset - width / 2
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


/// 우클릭(rightMouseDown)만 가로채는 투명 오버레이. 좌클릭·hover·툴팁은 아래 뷰로 통과한다.
private struct SidebarRightClickCatcher: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> CatcherView {
        let v = CatcherView()
        v.action = action
        return v
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.action = action
    }

    final class CatcherView: NSView {
        var action: (() -> Void)?
        private var lastFire: TimeInterval = 0

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .rightMouseDown,
                  bounds.contains(convert(point, from: superview)) else { return nil }
            return self
        }

        override func rightMouseDown(with event: NSEvent) {
            // 중복 발동 방지 (한 번의 우클릭 = 한 번의 삭제)
            guard event.timestamp - lastFire > 0.5 else { return }
            lastFire = event.timestamp
            action?()
        }

        override func menu(for event: NSEvent) -> NSMenu? { nil }
    }
}
