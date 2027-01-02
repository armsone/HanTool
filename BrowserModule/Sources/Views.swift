import SwiftUI
import HTTThemeCore
import AppKit
import Combine

/// 이 뷰가 속한 창의 전체화면 진입/해제를 알려 준다(다른 창의 전체화면은 무시).
fileprivate struct HTTFullScreenObserver: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onChange = onChange
    }

    final class ObserverView: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            tokens.forEach { NotificationCenter.default.removeObserver($0) }
            tokens = []
            guard let window else { return }
            let center = NotificationCenter.default
            tokens.append(center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                self?.onChange(true)
            })
            tokens.append(center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                self?.onChange(false)
            })
            let isFull = window.styleMask.contains(.fullScreen)
            DispatchQueue.main.async { [weak self] in self?.onChange(isFull) }
        }

        deinit { tokens.forEach { NotificationCenter.default.removeObserver($0) } }
    }
}

fileprivate struct SidebarDividerStyleInstaller: NSViewRepresentable {
    var onDoubleClick: () -> Void = {}
    var preferredWidth: CGFloat?
    var onSavedWidth: (CGFloat) -> Void = { _ in }

    func makeNSView(context: Context) -> StyleInspectorView {
        let view = StyleInspectorView()
        view.onDoubleClick = onDoubleClick
        return view
    }

    func updateNSView(_ nsView: StyleInspectorView, context: Context) {
        nsView.preferredWidth = preferredWidth
        nsView.onSavedWidth = onSavedWidth
        nsView.onDoubleClick = onDoubleClick
        nsView.scheduleInspection()
    }

    final class StyleInspectorView: NSView {
        private weak var observedSplit: NSSplitView?
        private let grip = PlannerNativeResizeHandle()
        private var dragStartPosition: CGFloat?
        private var lastExpandedWidth: CGFloat?
        private var wasPinned = false
        var preferredWidth: CGFloat?
        var onSavedWidth: (CGFloat) -> Void = { _ in }
        var onDoubleClick: () -> Void = {}

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            setupGrip()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setupGrip()
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            grip.removeFromSuperview()
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                NotificationCenter.default.removeObserver(self)
                grip.removeFromSuperview()
                observedSplit = nil
            } else {
                scheduleInspection()
            }
        }

        func scheduleInspection() {
            DispatchQueue.main.async { [weak self] in
                guard let self = self, let root = self.window?.contentView else { return }
                if let splitView = self.findFirstVerticalSplitView(in: root) {
                    if splitView.dividerStyle != .thin {
                        splitView.dividerStyle = .thin
                        splitView.needsLayout = true
                    }
                    if self.observedSplit !== splitView {
                        if let oldSplit = self.observedSplit {
                            NotificationCenter.default.removeObserver(
                                self,
                                name: NSSplitView.didResizeSubviewsNotification,
                                object: oldSplit
                            )
                        }
                        self.observedSplit = splitView
                        NotificationCenter.default.addObserver(
                            self,
                            selector: #selector(self.splitViewDidResizeSubviews(_:)),
                            name: NSSplitView.didResizeSubviewsNotification,
                            object: splitView
                        )
                    }
                    self.updateGripFrame()
                }
            }
        }

        @objc private func splitViewDidResizeSubviews(_ notification: Notification) {
            updateGripFrame()
        }

        private func setupGrip() {
            grip.tracksSidebarEdge = true
            grip.onDoubleClick = { [weak self] in
                guard let self = self else { return }
                let split = self.observedSplit
                let wasExpanded = (split?.arrangedSubviews.first?.frame.width ?? 0) >= 200
                if wasExpanded, let width = split?.arrangedSubviews.first?.frame.width {
                    self.lastExpandedWidth = width
                }
                self.onDoubleClick()
                guard !wasExpanded, let saved = self.preferredWidth ?? self.lastExpandedWidth else { return }
                // 접힘 -> 펼침: 마지막으로 수동 선택한 펼친 너비를 복원한다.
                for delay in [0.05, 0.2] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let split = self?.observedSplit,
                              split.arrangedSubviews.count >= 2,
                              split.arrangedSubviews[0].frame.width >= 200 else { return }
                        let target = min(max(saved, 200.0), 260.0)
                        split.setPosition(target, ofDividerAt: 0)
                        split.adjustSubviews()
                    }
                }
            }

            grip.onBegan = { [weak self] in
                guard let self = self,
                      let split = self.observedSplit,
                      split.arrangedSubviews.count >= 2 else { return }
                let firstPane = split.arrangedSubviews[0]
                self.dragStartPosition = firstPane.frame.width
            }

            grip.onChanged = { [weak self] delta in
                guard let self = self,
                      let split = self.observedSplit,
                      split.arrangedSubviews.count >= 2,
                      let start = self.dragStartPosition else { return }
                let upperBound = min(260.0, max(200.0, split.bounds.width - split.dividerThickness))
                let target = min(max(start + delta, 200.0), upperBound)
                split.setPosition(target, ofDividerAt: 0)
                split.adjustSubviews()
            }

            grip.onEnded = { [weak self] delta in
                guard let self = self else { return }
                if let split = self.observedSplit,
                   split.arrangedSubviews.count >= 2,
                   let start = self.dragStartPosition {
                    let upperBound = min(260.0, max(200.0, split.bounds.width - split.dividerThickness))
                    let target = min(max(start + delta, 200.0), upperBound)
                    split.setPosition(target, ofDividerAt: 0)
                    split.adjustSubviews()
                    let width = split.arrangedSubviews[0].frame.width
                    if width >= 200 {
                        self.lastExpandedWidth = width
                        self.onSavedWidth(width)
                    }
                }
                self.dragStartPosition = nil
                self.updateGripFrame()
            }
        }

        private func updateGripFrame() {
            guard let split = observedSplit, let splitParent = split.superview else {
                grip.isHidden = true
                return
            }
            guard split.arrangedSubviews.count >= 2 else {
                grip.isHidden = true
                return
            }
            let firstPane = split.arrangedSubviews[0]
            let pinned = firstPane.frame.width >= 200
            grip.sidebarCursorEnabled = pinned
            let container = pinned ? (split.window?.contentView ?? splitParent) : splitParent
            let restoreWidth = pinned && !wasPinned ? preferredWidth : nil
            wasPinned = pinned
            if let restoreWidth, abs(firstPane.frame.width - restoreWidth) >= 0.5 {
                split.setPosition(min(260, max(200, restoreWidth)), ofDividerAt: 0)
                split.adjustSubviews()
            }
            if firstPane.isHidden || firstPane.frame.width <= 0 || split.isSubviewCollapsed(firstPane) {
                grip.isHidden = true
                return
            }
            let dividerThickness = split.dividerThickness
            let dividerCenterX = firstPane.frame.maxX + (dividerThickness / 2.0)
            let gripWidth: CGFloat = pinned ? 28 : 16
            let splitRect = NSRect(
                x: dividerCenterX - (gripWidth / 2.0),
                y: 0,
                width: gripWidth,
                height: split.bounds.height
            )
            let parentRect = container.convert(splitRect, from: split)
            if grip.frame != parentRect {
                grip.frame = parentRect
            }
            if grip.superview !== container || (pinned && container.subviews.last !== grip) {
                container.addSubview(grip, positioned: .above, relativeTo: pinned ? nil : split)
            }
            grip.isHidden = false
        }

        private func findFirstVerticalSplitView(in view: NSView) -> NSSplitView? {
            if let sv = view as? NSSplitView, sv.isVertical {
                return sv
            }
            for subview in view.subviews {
                if let match = findFirstVerticalSplitView(in: subview) {
                    return match
                }
            }
            return nil
        }
    }
}

public struct MainView: View {
    @ObservedObject var appModel: AppModel
    @EnvironmentObject private var appearance: AppearanceStore
    @Environment(\.bkPalette) private var palette
    @State private var actualRootWidth: CGFloat = 1120
    @State private var sidebarEdgeX: CGFloat = 0
    @State private var collapsedRailWidth: CGFloat = SidebarMetrics.compactRailWidth
    @State private var expandedSidebarWidth: CGFloat = 220
    #if !HTT_HOST
    @State private var controlBarWidth: CGFloat = 0
    #endif
    #if HTT_HOST
    @AppStorage("hantool.sidebar.isExpanded") private var isSidebarExpanded: Bool = true
    @AppStorage("hantool.sidebar.preferredExpandedWidth") private var preferredSidebarWidth: Double = 0
    @State private var dragStartWidth: CGFloat?
    @State private var dragWidth: CGFloat?
    // 전체화면 기본 동작은 숨김이지만, 사용자가 명시한 표시 방식이 있으면 그 방식을 우선한다.
    @State private var isWindowFullScreen: Bool = false
    private var isPreviewing: Bool {
        effectiveSidebarMode != .expanded && (isSidebarHovered || dragStartWidth != nil)
    }
    #else
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    private var isPreviewing: Bool { effectiveSidebarMode != .expanded && isSidebarHovered }
    #endif
    /// nil이면 기존 기본 동작을 유지한다: 일반창은 isSidebarExpanded, 전체화면은 숨김.
    @AppStorage("hantool.sidebar.displayMode") private var sidebarDisplayModeRaw: String?
    @State private var isSidebarHovered = false
    @State private var sidebarHoverHideWork: DispatchWorkItem?
    @State private var sidebarPreviewOpenWork: DispatchWorkItem?
    private var explicitSidebarMode: SidebarDisplayMode? {
        guard let raw = sidebarDisplayModeRaw else { return nil }
        return SidebarDisplayMode(rawValue: raw)
    }
    private var automaticSidebarMode: SidebarDisplayMode {
        #if HTT_HOST
        return isSidebarExpanded ? .expanded : .collapsed
        #else
        return columnVisibility == .all ? .expanded : .collapsed
        #endif
    }
    private var effectiveSidebarMode: SidebarDisplayMode {
        if let explicit = explicitSidebarMode { return explicit }
        #if HTT_HOST
        if isWindowFullScreen { return .hidden }
        #endif
        return automaticSidebarMode
    }
    private var isSidebarExpandedEffective: Bool { effectiveSidebarMode == .expanded }
    private var isSidebarHiddenEffective: Bool { effectiveSidebarMode == .hidden }
    private var sidebarPreviewWidth: CGFloat {
        #if HTT_HOST
        if effectiveSidebarMode == .expanded { return expandedSidebarWidth }
        return dragWidth ?? (preferredSidebarWidth > 0 ? min(260, max(200, preferredSidebarWidth)) : expandedSidebarWidth)
        #else
        return expandedSidebarWidth
        #endif
    }
    private var sidebarOverlayWidth: CGFloat {
        if effectiveSidebarMode == .hidden {
            return isPreviewing ? sidebarPreviewWidth : 0
        }
        if effectiveSidebarMode == .expanded || isPreviewing {
            return sidebarPreviewWidth
        }
        return SidebarMetrics.compactRailWidth
    }
    private func setSidebarHover(_ hovering: Bool) {
        cancelScheduledSidebarPreviewOpen()
        sidebarHoverHideWork?.cancel()
        sidebarHoverHideWork = nil
        if hovering {
            isSidebarHovered = true
        } else {
            let work = DispatchWorkItem { isSidebarHovered = false }
            sidebarHoverHideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }
    /// 숨김 모드의 10pt 가장자리에서만 미리보기를 예약한다. 0.2초보다 짧게 지나가면
    /// 아래에서 예약이 취소되어 열지 않는다.
    private func scheduleSidebarPreviewOpen() {
        guard isSidebarHiddenEffective else { return }
        sidebarHoverHideWork?.cancel()
        sidebarHoverHideWork = nil
        guard !isSidebarHovered, sidebarPreviewOpenWork == nil else { return }
        let work = DispatchWorkItem {
            sidebarPreviewOpenWork = nil
            guard isSidebarHiddenEffective else { return }
            isSidebarHovered = true
        }
        sidebarPreviewOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }
    private func cancelScheduledSidebarPreviewOpen() {
        sidebarPreviewOpenWork?.cancel()
        sidebarPreviewOpenWork = nil
    }
    private func selectSidebarMode(_ mode: SidebarDisplayMode) {
        cancelScheduledSidebarPreviewOpen()
        sidebarHoverHideWork?.cancel()
        sidebarHoverHideWork = nil
        isSidebarHovered = false
        sidebarDisplayModeRaw = mode.rawValue
        #if HTT_HOST
        if mode == .expanded { isSidebarExpanded = true }
        else if mode == .collapsed { isSidebarExpanded = false }
        #else
        columnVisibility = mode == .expanded ? .all : .detailOnly
        #endif
    }
    private func toggleSidebarMode() {
        switch effectiveSidebarMode {
        case .expanded: selectSidebarMode(.collapsed)
        case .collapsed: selectSidebarMode(.expanded)
        case .hidden: selectSidebarMode(.expanded)
        }
    }
    private func requestSidebarExpand() {
        selectSidebarMode(.expanded)
    }
    @State private var hasOpenedSAW: Bool = false
    // 설정·다운로드 화면은 처음 열 때 한 번 만들고 그 뒤로는 그대로 둔다(상태·스크롤 유지). 열기 전에는 만들지 않아
    // 보이지 않는 화면이 AppModel 변경마다 다시 계산되거나 즐겨찾기 아이콘을 미리 받지 않는다.
    @State private var hasOpenedDownloads: Bool = false
    @State private var hasOpenedWebSettings: Bool = false
    @State private var hasOpenedDownloadSettings: Bool = false
    @State private var hasOpenedPlannerSettings: Bool = false
    @State private var projectRevealToken: Int = 0
    @ObservedObject private var adHide = BrowserAdHideManager.shared
    @ObservedObject private var rateDisplay = NetworkRateDisplayStore.shared
    #if HTT_HOST
    @ObservedObject private var hostExport = HTDHostExport.shared
    private var hostedToolID: String? { hostExport.hostedToolID }
    private func selectTool(_ id: String) { hostExport.selectToolFromSidebar(id) }
    private func clearHostedTool() { hostExport.clearHostedTool() }
    /// 번역 머리글에 붙일 메일 동작(호스트 브리지). 메일 도구가 선택된 때만 값이 있다.
    private var mailHeaderActionsForTranslation: AnyView? {
        hostedToolID == "mail" ? hostExport.hostedMailHeaderActions?() : nil
    }
    #else
    private var hostedToolID: String? { nil }
    private func selectTool(_ id: String) {}
    private func clearHostedTool() {}
    private var mailHeaderActionsForTranslation: AnyView? { nil }
    #endif
    var toolView: AnyView? = nil
    @ObservedObject private var navModel = UnifiedNavigationModel.shared

    private var activeQueueCount: Int {
        appModel.jobs.filter { !$0.state.isTerminal || $0.state == .interrupted || $0.state == .selectionChanged }.count
    }

    public init(appModel: AppModel, toolView: AnyView? = nil) {
        self.appModel = appModel
        self.toolView = toolView
    }

    public var body: some View {
        #if HTT_HOST
        ZStack(alignment: .topLeading) {
            HSplitView {
                if isSidebarHiddenEffective {
                    EmptyView()
                } else if isSidebarExpandedEffective {
                    Color.clear
                        .frame(minWidth: 200, idealWidth: 220, maxWidth: 260, maxHeight: .infinity)
                        .background(
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear {
                                        let width = geo.size.width
                                        if width > 0 { expandedSidebarWidth = width }
                                        sidebarEdgeX = geo.frame(in: .global).maxX
                                    }
                                    .onChange(of: geo.size.width) { width in
                                        if width > 0 { expandedSidebarWidth = width }
                                    }
                                    .onChange(of: geo.frame(in: .global).maxX) { sidebarEdgeX = $0 }
                            }
                        )
                } else {
                    Color.clear
                        .frame(minWidth: SidebarMetrics.compactRailWidth, idealWidth: SidebarMetrics.compactRailWidth, maxWidth: SidebarMetrics.compactRailWidth, maxHeight: .infinity)
                        .background(
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear {
                                        let width = geo.size.width
                                        if width > 0 { collapsedRailWidth = width }
                                        sidebarEdgeX = geo.frame(in: .global).maxX
                                    }
                                    .onChange(of: geo.size.width) { width in
                                        if width > 0 { collapsedRailWidth = width }
                                    }
                                    .onChange(of: geo.frame(in: .global).maxX) { sidebarEdgeX = $0 }
                            }
                        )
                }

                HStack(alignment: .top, spacing: 0) {
                    detailContentView
                        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    if appModel.hostsAssistantDock {
                        GlobalAssistantDock(appModel: appModel)
                    }
                }
            }

            HierarchicalSidebarView(appModel: appModel, navModel: navModel, onRequestDownloadInput: {
                appModel.requestDownloadInputFocus()
            }, isCompact: !isSidebarExpandedEffective && !isPreviewing, isHoverPreviewing: isPreviewing, contentWidth: (!isSidebarExpandedEffective && !isPreviewing) ? SidebarMetrics.compactRailWidth : sidebarPreviewWidth, onSelectSidebarMode: { mode in
                selectSidebarMode(mode)
            })
            .frame(width: sidebarOverlayWidth, alignment: .leading)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .clipped()
            .overlay(alignment: .trailing) {
                if isPreviewing {
                    PlannerNativeResizeDivider(
                        onBegan: { dragStartWidth = sidebarPreviewWidth },
                        onChanged: { delta in
                            if let start = dragStartWidth { dragWidth = min(260, max(200, start + delta)) }
                        },
                        onEnded: { delta in
                            if let start = dragStartWidth { preferredSidebarWidth = min(260, max(200, start + delta)) }
                            dragStartWidth = nil
                            dragWidth = nil
                        },
                        drawsSeparator: false,
                        tracksSidebarEdge: true
                    )
                    .frame(width: 20)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .accessibilityLabel("사이드바 너비 조절")
                }
            }
            .shadow(color: isPreviewing ? Color.black.opacity(0.18) : Color.clear, radius: 8, x: 3, y: 0)
            .contentShape(Rectangle())
            .onHover { hovering in
                setSidebarHover(hovering)
            }
            .zIndex(100)

            if isSidebarHiddenEffective && !isPreviewing {
                Color.clear
                    .frame(width: 10)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            scheduleSidebarPreviewOpen()
                        } else {
                            cancelScheduledSidebarPreviewOpen()
                        }
                    }
                    .zIndex(101)
                    .accessibilityHidden(true)
            }
        }
        .onDisappear {
            cancelScheduledSidebarPreviewOpen()
            isSidebarHovered = false
            sidebarHoverHideWork?.cancel()
        }
        .background(HTTFullScreenObserver { isFull in
            guard isFull != isWindowFullScreen else { return }
            cancelScheduledSidebarPreviewOpen()
            sidebarHoverHideWork?.cancel()
            isSidebarHovered = false
            isWindowFullScreen = isFull
            if isFull { sidebarEdgeX = 0 }
        }.frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true))
        .frame(minWidth: 860, idealWidth: 1120, maxWidth: .infinity,
               minHeight: 560, idealHeight: 760, maxHeight: .infinity)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        actualRootWidth = geo.size.width
                    }
                    .onChange(of: geo.size.width) { newWidth in
                        actualRootWidth = newWidth
                    }
            }
        )
        .background(SidebarDividerStyleInstaller(onDoubleClick: {
            toggleSidebarMode()
        }, preferredWidth: preferredSidebarWidth > 0 ? preferredSidebarWidth : nil, onSavedWidth: { width in
            preferredSidebarWidth = width
        }).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true))
        .background(
            HTTNativeTitlebarToolbarInstaller(
                appModel: appModel,
                showsBrowserTabs: showsBrowserTabs,
                sidebarEdgeX: sidebarEdgeX,
                isNarrowToolbar: isNarrowToolbar,
                appearance: appearance,
                palette: palette
            )
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        )
        .sheet(isPresented: $navModel.isSpeedTestPresented) {
            SpeedTestView(appModel: appModel, connection: appModel.connection) {
                navModel.isSpeedTestPresented = false
            }
        }
        .alert(isPresented: $appModel.showingAlert) {
            Alert(
                title: Text("안내"),
                message: Text(appModel.alertMessage ?? ""),
                dismissButton: .default(Text("확인"))
            )
        }
        .onAppear {
            _ = appModel.sawWorkspace
            if appModel.selectedTab == .saw {
                hasOpenedSAW = true
            }
            navModel.syncFromExternal(hostedToolID: hostedToolID, selectedTab: appModel.selectedTab)
        }
        .onReceive(appModel.$selectedTab.dropFirst()) { newTab in
            if newTab == .saw {
                hasOpenedSAW = true
            } else if newTab == .speed {
                navModel.isSpeedTestPresented = true
                clearHostedTool()
                navModel.syncFromExternal(hostedToolID: nil, selectedTab: .browser)
                return
            } else if newTab == .pageVideos {
                appModel.isMediaCandidatePresented = true
                clearHostedTool()
                navModel.syncFromExternal(hostedToolID: nil, selectedTab: .browser)
                return
            } else if newTab == .ai {
                clearHostedTool()
                navModel.syncFromExternal(hostedToolID: nil, selectedTab: .ai)
                return
            }
            navModel.syncFromExternal(hostedToolID: hostedToolID, selectedTab: newTab)
        }
        .onChange(of: appModel.selectedTab) { currentTab in
            if currentTab == .speed || currentTab == .pageVideos {
                appModel.selectedTab = .browser
            }
        }
        .onChange(of: hostExport.hostedToolID) { newID in
            navModel.syncFromExternal(hostedToolID: newID, selectedTab: appModel.selectedTab)
        }
        #else
        NavigationSplitView(columnVisibility: $columnVisibility) {
            HierarchicalSidebarView(appModel: appModel, navModel: navModel, onRequestDownloadInput: {
                appModel.requestDownloadInputFocus()
            }, onSelectSidebarMode: { mode in
                selectSidebarMode(mode)
            })
                .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            HStack(spacing: 0) {
                detailContentView
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                GlobalAssistantDock(appModel: appModel)
            }
        }
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        actualRootWidth = geo.size.width
                    }
                    .onChange(of: geo.size.width) { newWidth in
                        actualRootWidth = newWidth
                    }
            }
        )
        .background(SidebarDividerStyleInstaller(onDoubleClick: {
            toggleSidebarMode()
        }).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true))
        .overlay(alignment: .topLeading) {
            if isPreviewing {
                HierarchicalSidebarView(appModel: appModel, navModel: navModel, onRequestDownloadInput: {
                    appModel.requestDownloadInputFocus()
                }, isCompact: false, isHoverPreviewing: false, contentWidth: sidebarPreviewWidth, onSelectSidebarMode: { mode in
                    selectSidebarMode(mode)
                })
                .frame(width: sidebarPreviewWidth, alignment: .leading)
                .frame(maxHeight: .infinity, alignment: .topLeading)
                .clipped()
                .contentShape(Rectangle())
                .onHover { hovering in
                    setSidebarHover(hovering)
                }
                .zIndex(100)
            } else if isSidebarHiddenEffective {
                Color.clear
                    .frame(width: 10)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            scheduleSidebarPreviewOpen()
                        } else {
                            cancelScheduledSidebarPreviewOpen()
                        }
                    }
                    .zIndex(101)
                    .accessibilityHidden(true)
            }
        }
        .modifier(HideToolbarTitle())
        .toolbar {
            if #available(macOS 26.0, *) {
                ToolbarItem(placement: .navigation) { browserTabRow }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                ToolbarItem(placement: .automatic) { browserControlBar }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) { browserTabRow }
                ToolbarItem(placement: .automatic) { browserControlBar }
            }
        }
        .sheet(isPresented: $navModel.isSpeedTestPresented) {
            SpeedTestView(appModel: appModel, connection: appModel.connection) {
                navModel.isSpeedTestPresented = false
            }
        }
        .alert(isPresented: $appModel.showingAlert) {
            Alert(
                title: Text("안내"),
                message: Text(appModel.alertMessage ?? ""),
                dismissButton: .default(Text("확인"))
            )
        }
        .onAppear {
            _ = appModel.sawWorkspace
            if appModel.selectedTab == .saw {
                hasOpenedSAW = true
            }
            navModel.syncFromExternal(hostedToolID: hostedToolID, selectedTab: appModel.selectedTab)
        }
        .onReceive(appModel.$selectedTab.dropFirst()) { newTab in
            if newTab == .saw {
                hasOpenedSAW = true
            } else if newTab == .speed {
                navModel.isSpeedTestPresented = true
                clearHostedTool()
                navModel.syncFromExternal(hostedToolID: nil, selectedTab: .browser)
                return
            } else if newTab == .pageVideos {
                appModel.isMediaCandidatePresented = true
                clearHostedTool()
                navModel.syncFromExternal(hostedToolID: nil, selectedTab: .browser)
                return
            } else if newTab == .ai {
                clearHostedTool()
                navModel.syncFromExternal(hostedToolID: nil, selectedTab: .ai)
                return
            }
            navModel.syncFromExternal(hostedToolID: hostedToolID, selectedTab: newTab)
        }
        .onChange(of: appModel.selectedTab) { currentTab in
            if currentTab == .speed || currentTab == .pageVideos {
                appModel.selectedTab = .browser
            }
        }
        #endif
    }

    private var detailContentView: some View {
        HStack(spacing: 0) {
            #if !HTT_HOST
            if !isSidebarHiddenEffective && !isPreviewing {
                CompactSidebarRail(appModel: appModel, navModel: navModel, expand: {
                    requestSidebarExpand()
                }, onHoverPreviewStart: {
                    setSidebarHover(true)
                })
                Divider()
            }
            #endif
            GeometryReader { proxy in
            VStack(spacing: 0) {
                if navModel.destination == .downloads {
                    DownloadsHubHeaderView(
                        activeTab: $navModel.downloadTab,
                        activeQueueCount: activeQueueCount,
                        onTabChanged: { tab in
                            navModel.selectDownloadTab(tab, appModel: appModel, clearTool: clearHostedTool)
                        },
                        onStartWithURL: {
                            navModel.selectDownloadTab(.queue, appModel: appModel, clearTool: clearHostedTool)
                            appModel.requestDownloadInputFocus()
                        }
                    )
                    Divider()
                    if navModel.downloadTab != .torrent {
                        HeaderAddressBar(appModel: appModel)
                        Divider()
                    }
                } else if navModel.destination == .settings {
                    HStack(spacing: 8) {
                        Button {
                            navModel.returnFromSettings(
                                appModel: appModel,
                                selectTool: selectTool,
                                clearTool: clearHostedTool
                            )
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.backward")
                                Text("작업 복귀")
                            }
                            .font(.caption)
                            .foregroundColor(palette.textColor)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(Capsule().fill(palette.surfaceColor))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("작업으로 복귀")

                        let headerTitle: String = {
                            if navModel.settingsOwner == .browser && navModel.browserSettingsPane == .gestures {
                                return "제스쳐"
                            } else if navModel.settingsOwner == .browser && navModel.browserSettingsPane == .credentials {
                                return "아이디·비밀번호"
                            } else if navModel.settingsOwner == .browser {
                                return "브라우저 및 주소창 설정"
                            } else if navModel.settingsOwner == .server {
                                return "서버 현황 설정"
                            } else if let owner = navModel.settingsOwner {
                                return "\(owner.rawValue) 설정"
                            } else {
                                return "설정"
                            }
                        }()
                        Text(headerTitle)
                            .font(.subheadline.bold())
                            .foregroundColor(palette.textColor)

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: BrowserView.headerHeight)
                    .background(palette.cardColor)
                    Divider()
                } else if navModel.destination == .translation {
                    TranslationHeaderView(
                        activeChild: $navModel.activeTranslationChild,
                        onSelectChild: { childID in
                            navModel.selectTranslationChild(childID, selectTool: selectTool)
                        },
                        onOpenWebSettings: {
                            navModel.selectSettingsTab(.webSettings, appModel: appModel, selectTool: selectTool, clearTool: clearHostedTool)
                        },
                        mailHeaderActions: mailHeaderActionsForTranslation
                    )
                    Divider()
                } else if navModel.destination == .inputHelper {
                    InputHelperHeaderView(
                        activeChild: $navModel.activeInputChild,
                        onSelectChild: { childID in
                            navModel.selectInputChild(childID, selectTool: selectTool)
                        },
                        onOpenInputSettings: {
                            navModel.selectSettingsTab(.inputSettings, appModel: appModel, selectTool: selectTool, clearTool: clearHostedTool)
                        }
                    )
                    Divider()
                } else if navModel.destination == .macManagement {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Mac 관리")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(palette.textColor)
                            Text("시스템 상태 확인 및 개발 캐시 정리를 수행합니다.")
                                .font(.system(size: 11))
                                .foregroundColor(palette.mutedColor)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: BrowserView.headerHeight)
                    .background(palette.cardColor)
                    Divider()
                } else if navModel.destination == .usbDrives {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("USB 드라이브")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(palette.textColor)
                            Text("외장 USB 볼륨 검색, 정크 파일 정리 및 안전 추출을 수행합니다.")
                                .font(.system(size: 11))
                                .foregroundColor(palette.mutedColor)
                        }

                        Spacer()

                        Button("Mac 관리 설정") {
                            navModel.selectSettingsTab(.macSettings, appModel: appModel, selectTool: selectTool, clearTool: clearHostedTool)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 16)
                    .frame(height: BrowserView.headerHeight)
                    .background(palette.cardColor)
                    Divider()
                } else if navModel.destination == .clipboardHistory {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("클립보드")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(palette.textColor)
                            Text("복사한 텍스트와 이미지를 로컬에 안전하게 보관하고 관리합니다.")
                                .font(.system(size: 11))
                                .foregroundColor(palette.mutedColor)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: BrowserView.headerHeight)
                    .background(palette.cardColor)
                    Divider()
                } else if navModel.destination == .capture || navModel.destination == .dictation || navModel.destination == .appSettings {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(navModel.destination.rawValue)
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(palette.textColor)
                            Text(navModel.destination == .capture
                                 ? "화면 캡처와 녹화를 시작하고 상태를 확인합니다."
                                 : (navModel.destination == .dictation
                                    ? "받아쓰기 켜기, 인식 모델과 언어를 고릅니다."
                                    : "설정 열기, 권한·연결 상태, 업데이트와 종료를 관리합니다."))
                                .font(.system(size: 11))
                                .foregroundColor(palette.mutedColor)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: BrowserView.headerHeight)
                    .background(palette.cardColor)
                    Divider()
                } else if navModel.destination == .help {
                    HStack(alignment: .center, spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("사용 안내")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(palette.textColor)
                            Text("작업별 핵심 단계와 단축키, 안전 수칙을 확인합니다.")
                                .font(.system(size: 11))
                                .foregroundColor(palette.mutedColor)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(height: BrowserView.headerHeight)
                    .background(palette.cardColor)
                    Divider()
                }

                if let feedback = appModel.dropFeedback, navModel.destination == .browser || navModel.destination == .downloads {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundColor(palette.accentColor)
                        Text(feedback)
                            .font(.caption)
                            .foregroundColor(palette.textColor)
                        Spacer()
                        Button {
                            appModel.dropFeedback = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                                .foregroundColor(palette.textColor.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("안내 닫기")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(palette.accentSoftColor)
                }
                if let reason = appModel.queueBlockedReason {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundColor(palette.warnColor)
                        Text(reason).font(.caption).foregroundColor(palette.warnInkColor)
                        Spacer()
                        Button("엔진 정리 재확인") { appModel.recheckEngineCleanup() }
                            .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(palette.warnSoftColor)
                }

                ZStack(alignment: .topLeading) {
                    SAWTeamBackgroundHosts(workspace: appModel.sawWorkspace, plannerHostMounted: hasOpenedSAW || navModel.destination == .planner)
                        .allowsHitTesting(false)
                    Rectangle().fill(palette.bgColor)
                        .allowsHitTesting(false)

                    let isBrowserActive = navModel.destination == .browser && hostedToolID == nil
                    BrowserView(appModel: appModel, isSurfaceActive: isBrowserActive)
                        .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                        .zIndex(isBrowserActive ? 10 : 0)
                        .opacity(isBrowserActive ? 1 : 0)
                        .allowsHitTesting(isBrowserActive)
                        .accessibilityHidden(!isBrowserActive)
                        // 이 보기는 다른 화면 뒤에도 남아 있으므로, 실제로 보일 때만 알린다(첫 화면은 라운지).
                        .onAppear { if isBrowserActive { appModel.browserScreenDidAppear() } }
                        .onChange(of: isBrowserActive) { active in if active { appModel.browserScreenDidAppear() } }

                    let isSawActive = navModel.destination == .planner && hostedToolID == nil
                    if hasOpenedSAW || navModel.destination == .planner {
                        SAWView(workspace: appModel.sawWorkspace, projectRevealToken: projectRevealToken) {
                            requestSidebarExpand()
                        }
                        .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                        .opacity(isSawActive ? 1 : 0)
                        .allowsHitTesting(isSawActive)
                        .accessibilityHidden(!isSawActive)
                    }

                    let isAIActive = navModel.destination == .settings && navModel.settingsTab == .aiConnections && hostedToolID == nil
                    AIServiceSettingsView(appModel: appModel, isActive: isAIActive)
                        .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                        .opacity(isAIActive ? 1 : 0)
                        .allowsHitTesting(isAIActive)
                        .accessibilityHidden(!isAIActive)
                    let isDownloadsActive = navModel.destination == .downloads && hostedToolID == nil
                    if isDownloadsActive || hasOpenedDownloads {
                        Group {
                            if navModel.downloadTab == .queue {
                                QueueListView(appModel: appModel)
                            } else if navModel.downloadTab == .history {
                                HistoryListView(appModel: appModel)
                            } else if navModel.downloadTab == .torrent {
                                TorrentPeerDownloadFlowView(appModel: appModel, isEmbedded: true)
                            }
                        }
                        .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                        .opacity(isDownloadsActive ? 1 : 0)
                        .allowsHitTesting(isDownloadsActive)
                        .accessibilityHidden(!isDownloadsActive)
                        .onAppear { hasOpenedDownloads = true }
                    }

                    let currentSettingsOwner = navModel.settingsOwner ?? .browser
                    let isWebSettingsActive = navModel.destination == .settings && (currentSettingsOwner == .browser || navModel.settingsTab == .webSettings) && hostedToolID == nil
                    if isWebSettingsActive || hasOpenedWebSettings {
                        Group {
                            if isWebSettingsActive && navModel.browserSettingsPane == .history {
                                VisitHistoryView(appModel: appModel, navModel: navModel, store: appModel.visitHistory)
                            } else if navModel.browserSettingsPane == .gestures {
                                GestureCenterView(appModel: appModel)
                            } else if isWebSettingsActive && navModel.browserSettingsPane == .credentials {
                                SiteCredentialManagementView(model: appModel.displayedBrowser)
                            } else {
                                SettingsView(appModel: appModel, owner: .browser, browserPane: navModel.browserSettingsPane)
                            }
                        }
                        .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                        .opacity(isWebSettingsActive ? 1 : 0)
                        .allowsHitTesting(isWebSettingsActive)
                        .accessibilityHidden(!isWebSettingsActive)
                        .onAppear { hasOpenedWebSettings = true }
                    }

                    let isDownloadSettingsActive = navModel.destination == .settings && (currentSettingsOwner == .downloads || navModel.settingsTab == .downloadSettings) && hostedToolID == nil
                    if isDownloadSettingsActive || hasOpenedDownloadSettings {
                        SettingsView(appModel: appModel, owner: .downloads)
                            .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                            .opacity(isDownloadSettingsActive ? 1 : 0)
                            .allowsHitTesting(isDownloadSettingsActive)
                            .accessibilityHidden(!isDownloadSettingsActive)
                            .onAppear { hasOpenedDownloadSettings = true }
                    }

                    let isPlannerSettingsActive = navModel.destination == .settings && (currentSettingsOwner == .planner || navModel.settingsTab == .plannerSettings) && hostedToolID == nil
                    if isPlannerSettingsActive || hasOpenedPlannerSettings {
                        SettingsView(appModel: appModel, owner: .planner)
                            .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                            .opacity(isPlannerSettingsActive ? 1 : 0)
                            .allowsHitTesting(isPlannerSettingsActive)
                            .accessibilityHidden(!isPlannerSettingsActive)
                            .onAppear { hasOpenedPlannerSettings = true }
                    }

                    let isHostToolActive = hostedToolID != nil
                    if let hostTool = toolView {
                        hostTool
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(palette.bgColor)
                            .zIndex(isHostToolActive ? 100 : -1)
                            .opacity(isHostToolActive ? 1 : 0)
                            .allowsHitTesting(isHostToolActive)
                            .accessibilityHidden(!isHostToolActive)
                    }
                }
                .frame(width: max(proxy.size.width, 1), alignment: .topLeading)
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
            .frame(width: max(proxy.size.width, 0), height: max(proxy.size.height, 0), alignment: .topLeading)
            .background(palette.bgColor)
            .clipped()
            }
        }
    }

    private var showsBrowserTabs: Bool {
        (navModel.destination == .browser && hostedToolID == nil) || !appModel.pageTabs.isEmpty
    }

    private var isNarrowToolbar: Bool {
        actualRootWidth <= 1200
    }

    #if !HTT_HOST
    /// 컨트롤이 실제로 보였던 검증된 원래 탭 폭 여유(-56). 남는 폭은 표준 flexibleSpace가 받아 컨트롤을 오른쪽 끝에 둔다.
    private let toolbarItemChrome: CGFloat = 56

    @ViewBuilder
    private var browserTabRow: some View {
        if showsBrowserTabs {
            BrowserTabStrip(
                appModel: appModel,
                sidebarEdgeX: sidebarEdgeX,
                rightLimitX: actualRootWidth - (controlBarWidth > 0 ? controlBarWidth + toolbarItemChrome : (isNarrowToolbar ? 240 : 640))
            )
        }
    }

    private var browserControlBar: some View {
        BrowserControlBarContent(appModel: appModel, isNarrowToolbar: isNarrowToolbar)
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { controlBarWidth = geo.size.width }
                        .onChange(of: geo.size.width) { controlBarWidth = $0 }
                }
            )
    }
    #endif
}

fileprivate struct BrowserControlBarContent: View {
    @ObservedObject var appModel: AppModel
    let isNarrowToolbar: Bool
    @EnvironmentObject private var appearance: AppearanceStore
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var adHide = BrowserAdHideManager.shared
    @ObservedObject private var rateDisplay = NetworkRateDisplayStore.shared
    @ObservedObject private var navModel = UnifiedNavigationModel.shared

    #if HTT_HOST
    @ObservedObject private var hostExport = HTDHostExport.shared
    private var hostedToolID: String? { hostExport.hostedToolID }
    #else
    private var hostedToolID: String? { nil }
    #endif

    var body: some View {
        HStack(spacing: 2) {
            if isNarrowToolbar {
                // Narrow layout: [현재 context 단일 번역/AI Menu+Toggle/Theme/명시 도구 Menu]
                #if HTT_HOST
                if (hostedToolID == "mail" || hostedToolID == "screen"),
                   let toolID = hostedToolID,
                   let button = hostExport.hostedTranslationControl?(toolID) {
                    button
                        .font(.caption.bold())
                        .buttonStyle(.plain)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .background(Capsule().fill(palette.surfaceColor))
                }
                #endif

                AIPanelSwitch(appModel: appModel)

                ThemeButton(store: appearance)
                    .frame(width: 26, height: 26)

                // 명시 도구 Menu (접근 보존)
                Menu {
                    // Audio
                    Section("오디오") {
                        Button {
                            PageAudioController.shared.toggleGlobalMute()
                        } label: {
                            Text(PageAudioController.shared.isGlobalMuted ? "전체 음소거 해제" : "전체 음소거")
                        }
                    }

                    // Network Rate
                    if rateDisplay.location == .appTop {
                        Section("네트워크") {
                            Button("속도 테스트 열기") {
                                navModel.isSpeedTestPresented = true
                            }
                        }
                    }

                    // Folder
                    Section("저장 폴더") {
                        Button("저장 폴더 변경…") {
                            selectDestinationFolder()
                        }
                    }

                    // Ad
                    Section("광고") {
                        Button(adHide.isEditing ? "광고 숨기기 완료" : "광고 숨기기 편집") {
                            BrowserAdHideManager.shared.toggle(appModel: appModel, model: appModel.browser)
                        }
                        Button(appModel.preferences.adBlockingEnabled ? "광고 차단 끄기" : "광고 차단 켜기") {
                            let newVal = !appModel.preferences.adBlockingEnabled
                            appModel.preferences.setAdBlockingEnabled(newVal)
                            for tab in appModel.allBrowserTabs {
                                tab.setAdBlockingEnabled(newVal)
                            }
                        }
                    }

                    // Connection Help
                    Section("연결 도움") {
                        Button(appModel.connection.enabled ? "HTTPS 연결 도움 끄기" : "HTTPS 연결 도움 켜기") {
                            appModel.setConnectionAssist(!appModel.connection.enabled)
                        }
                        .disabled(appModel.hasActiveRun || appModel.isMeasuringSpeed)
                    }

                    // Popup
                    Section("팝업") {
                        BrowserPopupSwitch(appModel: appModel, browser: appModel.browser, asMenuItem: true)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 14))
                        .foregroundColor(palette.textColor)
                        .frame(width: 26, height: 26)
                        .background(Capsule().fill(palette.surfaceColor))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("추가 브라우저 도구")
                .accessibilityLabel("추가 브라우저 도구")
            } else {
                PageAudioControls(appModel: appModel)
                    .fixedSize()
                if rateDisplay.location == .appTop {
                    Button {
                        navModel.isSpeedTestPresented = true
                    } label: {
                        NetworkRateIndicator()
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("속도 테스트 열기")
                    .help("속도 테스트 열기")
                }

                #if HTT_HOST
                if (hostedToolID == "mail" || hostedToolID == "screen"),
                   let toolID = hostedToolID,
                   let button = hostExport.hostedTranslationControl?(toolID) {
                    button
                        .font(.caption.bold())
                        .buttonStyle(.plain)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .background(Capsule().fill(palette.surfaceColor))
                }
                #endif

                Button(action: selectDestinationFolder) {
                    HStack(spacing: 4) {
                        Text("폴더")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundColor(palette.textColor)
                    .padding(.horizontal, 6)
                    .frame(height: 26)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(Capsule().fill(palette.surfaceColor))
                }
                .buttonStyle(.plain)
                .help("저장 폴더 변경")
                .accessibilityLabel("저장 폴더 변경")

                HStack(spacing: 4) {
                    Toggle("", isOn: Binding(
                        get: { appModel.preferences.adBlockingEnabled },
                        set: { newValue in
                            appModel.preferences.setAdBlockingEnabled(newValue)
                            for tab in appModel.allBrowserTabs {
                                tab.setAdBlockingEnabled(newValue)
                            }
                        }))
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                        .fixedSize()
                        .help("웹 페이지 안의 주요 서드파티 광고 도메인 연결을 차단합니다. 브라우저 화면에만 적용되며 외부 전송이나 추가 다운로드 없이 동작합니다.")
                        .accessibilityLabel("광고 차단")
                    Button {
                        BrowserAdHideManager.shared.toggle(appModel: appModel, model: appModel.browser)
                    } label: {
                        Text("광고").fixedSize()
                        .font(.caption.bold())
                        .foregroundColor(adHide.isEditing ? palette.accentColor : palette.textColor)
                    }
                    .buttonStyle(.plain)
                    .help("광고 숨기기 편집: 이 페이지에서 숨길 부분을 드래그하거나, 이미 숨긴 영역(점선)을 클릭해 해제합니다. 선택한 요소만 숨기며(안정적으로 찾을 수 있으면 같은 사이트의 다른 페이지에서도 숨김) 네트워크 요청은 바뀌지 않습니다. 체크박스와는 별개입니다.")
                    .accessibilityLabel("광고 숨기기 편집")
                }
                .frame(height: 26)
                .fixedSize()

                ConnectionHelpSwitch(appModel: appModel, connection: appModel.connection)
                    .fixedSize()

                BrowserPopupSwitch(appModel: appModel, browser: appModel.browser)
                    .fixedSize()

                AIPanelSwitch(appModel: appModel)

                ThemeButton(store: appearance)
                    .frame(width: 26, height: 26)
            }
        }
        .padding(.vertical, 2)
        .padding(.leading, 2)
        .padding(.trailing, 4)
        .modifier(BrowserControlBarBackground())
        .padding(.trailing, 5)
        .fixedSize()
        // 좌측 탭 줄과 같은 높이·중앙선을 쓴다(둘 다 툴바 행 안에 들어가 주소줄과 겹치지 않게).
        .frame(height: BrowserTabStrip.titlebarHeight, alignment: .center)
    }

    private func selectDestinationFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "선택"
        panel.directoryURL = URL(fileURLWithPath: appModel.destinationFolder)

        if panel.runModal() == .OK, let chosen = panel.url {
            appModel.setDestinationFolder(chosen.path)
        }
    }
}

#if HTT_HOST
private enum HTTTitlebarToolbarID {
    static let toolbar = NSToolbar.Identifier("com.hanstree.htt.mainTitlebarToolbar")
    static let tabStrip = NSToolbarItem.Identifier("com.hanstree.htt.browserTabs")
    static let controlBar = NSToolbarItem.Identifier("com.hanstree.htt.browserControls")
}

private final class ToolbarHostingView<Content: View>: NSHostingView<Content> {
    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsets() }
    override var mouseDownCanMoveWindow: Bool { false }
}

private final class TitlebarTabStripContainerView: NSView {
    let hostingView: ToolbarHostingView<AnyView>
    private(set) var widthConstraint: NSLayoutConstraint!
    private(set) var leadingConstraint: NSLayoutConstraint!
    var onLayoutMetricsInvalidated: (() -> Void)?

    override init(frame frameRect: NSRect) {
        self.hostingView = ToolbarHostingView(rootView: AnyView(EmptyView()))
        let initialFrame = NSRect(x: 0, y: 0, width: 400, height: BrowserTabStrip.titlebarHeight)
        super.init(frame: frameRect.isEmpty ? initialFrame : frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 13.0, *) {
            hostingView.sizingOptions = []
        }
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hostingView)

        let width = widthAnchor.constraint(equalToConstant: 400)
        width.priority = NSLayoutConstraint.Priority(999)
        self.widthConstraint = width

        let leading = hostingView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0)
        self.leadingConstraint = leading

        let height = heightAnchor.constraint(equalToConstant: BrowserTabStrip.titlebarHeight)
        height.priority = .required

        NSLayoutConstraint.activate([
            height,
            width,
            leading,
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.centerYAnchor.constraint(equalTo: centerYAnchor),
            hostingView.heightAnchor.constraint(equalToConstant: BrowserTabStrip.titlebarHeight)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard superview != nil else { return nil }
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint), hostingView.frame.contains(localPoint) else {
            return nil
        }
        return hostingView.hitTest(localPoint)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onLayoutMetricsInvalidated?()
        }
    }

    override func layout() {
        super.layout()
        if window != nil {
            onLayoutMetricsInvalidated?()
        }
    }
}

private final class TitlebarControlBarContainerView: NSView {
    let hostingView: ToolbarHostingView<AnyView>
    var onLayoutMetricsInvalidated: (() -> Void)?

    override init(frame frameRect: NSRect) {
        self.hostingView = ToolbarHostingView(rootView: AnyView(EmptyView()))
        let initialFrame = NSRect(x: 0, y: 0, width: 200, height: BrowserTabStrip.titlebarHeight)
        super.init(frame: frameRect.isEmpty ? initialFrame : frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        if #available(macOS 13.0, *) {
            hostingView.sizingOptions = [.intrinsicContentSize]
        }
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.setContentHuggingPriority(.required, for: .horizontal)
        hostingView.setContentCompressionResistancePriority(.required, for: .horizontal)
        addSubview(hostingView)

        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)

        let height = heightAnchor.constraint(equalToConstant: BrowserTabStrip.titlebarHeight)
        height.priority = .required

        NSLayoutConstraint.activate([
            height,
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.centerYAnchor.constraint(equalTo: centerYAnchor),
            hostingView.heightAnchor.constraint(equalToConstant: BrowserTabStrip.titlebarHeight)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onLayoutMetricsInvalidated?()
        }
    }

    override func layout() {
        super.layout()
        if window != nil {
            onLayoutMetricsInvalidated?()
        }
    }
}

fileprivate struct HTTNativeTitlebarToolbarInstaller: NSViewRepresentable {
    @ObservedObject var appModel: AppModel
    let showsBrowserTabs: Bool
    let sidebarEdgeX: CGFloat
    let isNarrowToolbar: Bool
    let appearance: AppearanceStore
    let palette: Palette

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.coordinator = context.coordinator
        context.coordinator.updateContent(
            appModel: appModel,
            showsBrowserTabs: showsBrowserTabs,
            sidebarEdgeX: sidebarEdgeX,
            isNarrowToolbar: isNarrowToolbar,
            environment: context.environment,
            appearance: appearance,
            palette: palette
        )
        return view
    }

    func updateNSView(_ nsView: BridgeView, context: Context) {
        nsView.coordinator = context.coordinator
        context.coordinator.updateContent(
            appModel: appModel,
            showsBrowserTabs: showsBrowserTabs,
            sidebarEdgeX: sidebarEdgeX,
            isNarrowToolbar: isNarrowToolbar,
            environment: context.environment,
            appearance: appearance,
            palette: palette
        )
        context.coordinator.attachIfNeeded(to: nsView.window)
    }

    final class BridgeView: NSView {
        weak var coordinator: Coordinator?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            coordinator?.attachIfNeeded(to: window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSToolbarDelegate {
        let toolbar: NSToolbar
        let tabStripItem: NSToolbarItem
        let controlBarItem: NSToolbarItem
        let tabStripContainer = TitlebarTabStripContainerView()
        let controlBarContainer = TitlebarControlBarContainerView()

        private weak var attachedWindow: NSWindow?
        private var showsBrowserTabs: Bool = true
        private var sidebarEdgeX: CGFloat = 0
        private var isNarrowToolbar: Bool = false
        private var isMetricsUpdateScheduled = false
        private var pageTabCount = 0

        override init() {
            self.toolbar = NSToolbar(identifier: HTTTitlebarToolbarID.toolbar)
            self.tabStripItem = NSToolbarItem(itemIdentifier: HTTTitlebarToolbarID.tabStrip)
            self.controlBarItem = NSToolbarItem(itemIdentifier: HTTTitlebarToolbarID.controlBar)
            super.init()

            toolbar.delegate = self
            toolbar.displayMode = .iconOnly
            toolbar.allowsUserCustomization = false
            if #available(macOS 15.0, *) {
                toolbar.allowsDisplayModeCustomization = false
            }

            tabStripItem.label = "브라우저 탭"
            tabStripItem.paletteLabel = "브라우저 탭"
            tabStripItem.isBordered = false
            tabStripItem.view = tabStripContainer

            controlBarItem.label = "브라우저 도구"
            controlBarItem.paletteLabel = "브라우저 도구"
            controlBarItem.isBordered = false
            controlBarItem.visibilityPriority = .high
            controlBarItem.view = controlBarContainer

            tabStripContainer.onLayoutMetricsInvalidated = { [weak self] in
                self?.scheduleMetricsUpdate()
            }
            controlBarContainer.onLayoutMetricsInvalidated = { [weak self] in
                self?.scheduleMetricsUpdate()
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            showsBrowserTabs
                ? [HTTTitlebarToolbarID.tabStrip, .flexibleSpace, HTTTitlebarToolbarID.controlBar]
                : [.flexibleSpace, HTTTitlebarToolbarID.controlBar]
        }

        func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
            [HTTTitlebarToolbarID.tabStrip, .flexibleSpace, HTTTitlebarToolbarID.controlBar]
        }

        func toolbar(
            _ toolbar: NSToolbar,
            itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
            willBeInsertedIntoToolbar flag: Bool
        ) -> NSToolbarItem? {
            switch itemIdentifier {
            case HTTTitlebarToolbarID.tabStrip:
                return tabStripItem
            case HTTTitlebarToolbarID.controlBar:
                return controlBarItem
            default:
                return nil
            }
        }

        func attachIfNeeded(to window: NSWindow?) {
            guard let window else {
                NotificationCenter.default.removeObserver(self)
                attachedWindow = nil
                return
            }
            if attachedWindow !== window {
                NotificationCenter.default.removeObserver(self)
                attachedWindow = window
                let names: [Notification.Name] = [
                    NSWindow.didResizeNotification,
                    NSWindow.didEndLiveResizeNotification,
                    NSWindow.didBecomeKeyNotification,
                    NSWindow.didEnterFullScreenNotification,
                    NSWindow.didExitFullScreenNotification
                ]
                for name in names {
                    NotificationCenter.default.addObserver(
                        self,
                        selector: #selector(windowMetricsDidChange(_:)),
                        name: name,
                        object: window
                    )
                }
            }
            if window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
            if window.toolbarStyle != .unifiedCompact {
                window.toolbarStyle = .unifiedCompact
            }
            if window.toolbar !== toolbar {
                window.toolbar = toolbar
            }
            syncToolbarItems()
            recomputeToolbarMetrics()
        }

        func updateContent(
            appModel: AppModel,
            showsBrowserTabs: Bool,
            sidebarEdgeX: CGFloat,
            isNarrowToolbar: Bool,
            environment: EnvironmentValues,
            appearance: AppearanceStore,
            palette: Palette
        ) {
            let wasShowingTabs = self.showsBrowserTabs
            pageTabCount = appModel.pageTabs.count
            self.showsBrowserTabs = showsBrowserTabs
            self.sidebarEdgeX = sidebarEdgeX
            self.isNarrowToolbar = isNarrowToolbar

            controlBarContainer.hostingView.rootView = AnyView(
                BrowserControlBarContent(
                    appModel: appModel,
                    isNarrowToolbar: isNarrowToolbar
                )
                .environmentObject(appearance)
                .environment(\.bkPalette, palette)
                .transformEnvironment(\.self) { $0 = environment }
            )

            if showsBrowserTabs {
                tabStripContainer.hostingView.rootView = AnyView(
                    BrowserTabStrip(
                        appModel: appModel,
                        usesMeasuredContainerWidth: true
                    )
                    .environmentObject(appearance)
                    .environment(\.bkPalette, palette)
                    .transformEnvironment(\.self) { $0 = environment }
                )
            } else if wasShowingTabs {
                tabStripContainer.hostingView.rootView = AnyView(EmptyView())
            }

            if attachedWindow != nil {
                syncToolbarItems()
                scheduleMetricsUpdate()
            }
        }

        private func syncToolbarItems() {
            let identifiers = toolbar.items.map(\.itemIdentifier)
            if showsBrowserTabs {
                if !identifiers.contains(HTTTitlebarToolbarID.tabStrip) {
                    toolbar.insertItem(withItemIdentifier: HTTTitlebarToolbarID.tabStrip, at: 0)
                }
            } else if let idx = identifiers.firstIndex(of: HTTTitlebarToolbarID.tabStrip) {
                toolbar.removeItem(at: idx)
            }

            let updatedIdentifiers = toolbar.items.map(\.itemIdentifier)
            if !updatedIdentifiers.contains(.flexibleSpace) {
                let insertIndex = showsBrowserTabs ? 1 : 0
                toolbar.insertItem(withItemIdentifier: .flexibleSpace, at: min(insertIndex, toolbar.items.count))
            }
            if !updatedIdentifiers.contains(HTTTitlebarToolbarID.controlBar) {
                toolbar.insertItem(withItemIdentifier: HTTTitlebarToolbarID.controlBar, at: toolbar.items.count)
            }
        }

        @objc private func windowMetricsDidChange(_ notification: Notification) {
            recomputeToolbarMetrics()
        }

        private func scheduleMetricsUpdate() {
            guard !isMetricsUpdateScheduled else { return }
            isMetricsUpdateScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isMetricsUpdateScheduled = false
                self.recomputeToolbarMetrics()
            }
        }

        private func recomputeToolbarMetrics() {
            guard showsBrowserTabs, let window = attachedWindow else { return }
            let windowWidth = window.contentView?.bounds.width ?? window.frame.width
            guard windowWidth > 0 else { return }

            let tabStartX: CGFloat = {
                if let zoomButton = window.standardWindowButton(.zoomButton) {
                    return zoomButton.convert(zoomButton.bounds, to: nil).maxX + 16
                }
                return 88
            }()

            let measuredControlWidth = controlBarContainer.hostingView.fittingSize.width
            let controlWidth = measuredControlWidth > 1
                ? measuredControlWidth
                : (isNarrowToolbar ? 180 : 560)

            let fixedControlsWidth: CGFloat = 104
            let interItemGap: CGFloat = 12
            let trailingReserve: CGFloat = 52

            let availableWidthForTabs = max(0, floor(windowWidth - tabStartX - controlWidth - trailingReserve - interItemGap))
            let remainingSpaceAfterControls = max(0, availableWidthForTabs - fixedControlsWidth)
            let leadingOffset = min(max(0, sidebarEdgeX - tabStartX), remainingSpaceAfterControls)
            let totalTabStripBudget = min(availableWidthForTabs, leadingOffset + fixedControlsWidth + CGFloat(pageTabCount) * 224)

            let newTabStripWidth = max(0, floor(totalTabStripBudget))
            if abs(tabStripContainer.widthConstraint.constant - newTabStripWidth) > 0.5 {
                tabStripContainer.widthConstraint.constant = newTabStripWidth
            }

            let newTabStripLeading = max(0, min(leadingOffset, availableWidthForTabs))
            if abs(tabStripContainer.leadingConstraint.constant - newTabStripLeading) > 0.5 {
                tabStripContainer.leadingConstraint.constant = newTabStripLeading
            }
        }
    }
}

/// ⌘N·탭 분리로 만든 추가 브라우저 창의 내용: 제목줄의 탭 줄·도구 줄과 이 창 모델의 브라우저 화면만 둔다
/// (사이드바·호스트 도구·비서 패널은 주 창에만 있다). 모든 서비스는 주 모델과 공유한다.
struct SatelliteBrowserRootView: View {
    @ObservedObject var appModel: AppModel
    @EnvironmentObject private var appearance: AppearanceStore
    @Environment(\.bkPalette) private var palette
    @State private var actualRootWidth: CGFloat = 1040

    var body: some View {
        VStack(spacing: 0) {
            if let feedback = appModel.dropFeedback {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundColor(palette.accentColor)
                    Text(feedback)
                        .font(.caption)
                        .foregroundColor(palette.textColor)
                    Spacer()
                    Button {
                        appModel.dropFeedback = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundColor(palette.textColor.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("안내 닫기")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(palette.accentSoftColor)
            }
            HStack(alignment: .top, spacing: 0) {
                BrowserView(appModel: appModel, isSurfaceActive: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // 비서 대화창은 주 창과 같은 패널을 쓰며, 이 창이 호출 대상일 때만 이 창에 붙는다(한 번에 한 창).
                if appModel.hostsAssistantDock {
                    GlobalAssistantDock(appModel: appModel)
                }
            }
        }
        .background(palette.bgColor)
        .frame(minWidth: 640, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { actualRootWidth = geo.size.width }
                    .onChange(of: geo.size.width) { newWidth in actualRootWidth = newWidth }
            }
        )
        .background(MainWindowKeyMonitor(appModel: appModel))
        .background {
            // 웹 앱 전용 창은 탭 줄·도구 줄을 달지 않고 기본 제목 막대(앱 이름)만 쓴다.
            if appModel.webAppID == nil {
                HTTNativeTitlebarToolbarInstaller(
                    appModel: appModel,
                    showsBrowserTabs: true,
                    sidebarEdgeX: 0,
                    isNarrowToolbar: actualRootWidth <= 1200,
                    appearance: appearance,
                    palette: palette
                )
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .alert(isPresented: $appModel.showingAlert) {
            Alert(
                title: Text("안내"),
                message: Text(appModel.alertMessage ?? ""),
                dismissButton: .default(Text("확인"))
            )
        }
    }
}
#endif

// MARK: - Compact sidebar rail

/// Icon-only rail shown when the native sidebar is collapsed (`.detailOnly`). Native 6+2 navigation.
struct CompactSidebarRail: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var navModel: UnifiedNavigationModel
    var expand: () -> Void
    var onRevealProject: (() -> Void)? = nil
    /// Collapsed-rail hover peek: the host draws the full sidebar over this rail while this is true.
    var onHoverPreviewStart: (() -> Void)? = nil
    @Environment(\.bkPalette) private var palette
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

    private static let topDestinations: [MainNavDestination] = [
        .browser, .downloads, .planner, .translation, .inputHelper, .macManagement, .usbDrives, .server, .clipboardHistory
    ]
    private static let bottomDestinations: [MainNavDestination] = [
        .settings, .help
    ]

    private var activeQueueCount: Int {
        appModel.jobs.filter { !$0.state.isTerminal || $0.state == .interrupted || $0.state == .selectionChanged }.count
    }

    private var isNativeDownloadLive: Bool {
        appModel.jobs.contains { $0.state.isActive }
    }

    private var isTorrentLive: Bool {
        torrentSession.tasks.contains { $0.state == .running }
    }

    private var downloadsAggregateProgress: SidebarProgressState {
        SidebarProgressCalculator.calculateAggregate(jobs: appModel.jobs, torrentTasks: torrentSession.tasks)
    }

    private var plannerProgress: SidebarProgressState {
        isPlannerLive ? .indeterminate : .idle
    }

    private var isPlannerLive: Bool {
        appModel.sawWorkspace.store.projects.contains { proj in
            guard !proj.archived else { return false }
            guard let sess = appModel.sawWorkspace.existingSession(for: proj.id) else { return false }
            return sess.runStatus == "running" || sess.runStatus == "userControl"
        }
    }

    private var isDownloadsAggregateLive: Bool {
        isNativeDownloadLive || isTorrentLive
    }

    var body: some View {
        VStack(spacing: 0) {
            Button(action: expand) {
                Image(systemName: "sidebar.left")
                    .frame(width: 36, height: 32)
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .help("사이드바 펼치기")
            .accessibilityLabel("사이드바 펼치기")
            .padding(.top, 8)

            VStack(spacing: 6) {
                ForEach(Self.topDestinations) { dest in
                    railButton(dest)
                }
            }
            .padding(.top, 6)

            Spacer()

            Divider()
                .frame(width: 28)
                .padding(.vertical, 2)

            VStack(spacing: 6) {
                ForEach(Self.bottomDestinations) { dest in
                    railButton(dest)
                }
            }
            .padding(.bottom, 10)
        }
        .frame(width: 56)
        .frame(maxHeight: .infinity)
        .background(palette.cardColor)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                onHoverPreviewStart?()
            }
        }
        .urlDropTarget(appModel: appModel)
    }

    @ViewBuilder
    private func railButton(_ dest: MainNavDestination) -> some View {
        let isSelected = navModel.destination == dest
        let iconColor: Color = isSelected ? palette.accentColor : palette.textColor.opacity(0.8)
        let rowProgress: SidebarProgressState = {
            switch dest {
            case .downloads: return downloadsAggregateProgress
            case .planner: return plannerProgress
            default: return .idle
            }
        }()

        Button {
            navModel.navigateTo(
                destination: dest,
                appModel: appModel,
                selectTool: selectTool,
                clearTool: clearHostedTool
            )
        } label: {
            Image(systemName: dest.iconName)
                .font(.system(size: 16))
                .foregroundColor(iconColor)
                .frame(width: 40, height: 36, alignment: .center)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(isSelected ? palette.accentSoftColor : Color.clear)
                )
                .sidebarRowProgress(rowProgress, horizontalInset: 4)
                .overlay(alignment: .topTrailing) {
                    if dest == .downloads && activeQueueCount > 0 {
                        Text("\(activeQueueCount)")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(palette.accentColor)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(palette.accentSoftColor))
                    }
                }
        }
        .buttonStyle(.plain)
        .help(dest == .downloads && activeQueueCount > 0 ? "다운로드 (\(activeQueueCount)개 진행 중)" : dest.rawValue)
        .accessibilityLabel(dest == .downloads && activeQueueCount > 0 ? "\(dest.rawValue), 진행 중 \(activeQueueCount)개" : dest.rawValue)
        .accessibilityValue(rowProgress.accessibilityDescription)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }
}
private struct CompactProjectRailSection: View {
    @ObservedObject var workspace: SAWWorkspace
    @ObservedObject var appModel: AppModel
    var onRevealProject: (() -> Void)?
    @Environment(\.bkPalette) private var palette

    #if HTT_HOST
    private func clearHostedTool() { HTDHostExport.shared.clearHostedTool() }
    #else
    private func clearHostedTool() {}
    #endif

    var body: some View {
        VStack(spacing: 4) {
            ForEach(workspace.store.projects.filter { !$0.archived }) { project in
                if let session = workspace.existingSession(for: project.id) {
                    CompactProjectSessionRow(
                        project: project,
                        workspace: workspace,
                        appModel: appModel,
                        session: session,
                        onRevealProject: onRevealProject
                    )
                } else {
                    let isSelected = workspace.selectedProjectID == project.id && appModel.selectedTab == .saw
                    let title = sawDisplayProjectTitle(project)
                    let rawStatus = workspace.runs(for: project.id).first?.status ?? "queued"
                    let status = sawStatusKorean(rawStatus)
                    let summary = meaningfulSummary(session: nil, project: project).components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
                    let tooltipText = "\(sawTestProjectPrefix(project))\(title) · \(status) · \(summary)"
                    Button(action: {
                        clearHostedTool()
                        workspace.selectProject(project.id)
                        appModel.selectedTab = .saw
                        let sess = workspace.session(for: project.id)
                        if sess.tabs.isEmpty { sess.newTab() }
                        onRevealProject?()
                    }) {
                        compactProjectStatusIcon(rawStatus, palette: palette)
                            .frame(width: 40, height: 32)
                            .background(RoundedRectangle(cornerRadius: 6).fill(isSelected ? palette.accentSoftColor : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .help(tooltipText)
                    .accessibilityLabel(tooltipText)
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                }
            }
            Button {
                clearHostedTool()
                appModel.selectedTab = .saw
                let p = workspace.createProject(title: "새 프로젝트", goal: "")
                let sess = workspace.session(for: p.id)
                if sess.tabs.isEmpty { sess.newTab() }
                onRevealProject?()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(palette.textColor.opacity(0.7))
                    .frame(width: 40, height: 32)
                    .background(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.cardColor, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("새 프로젝트")
            .accessibilityLabel("새 프로젝트")
        }
    }
}

@ViewBuilder
private func compactProjectStatusIcon(_ status: String, palette: Palette) -> some View {
    let color = sawStatusColor(status, palette: palette)
    switch status {
    case "running":
        ProgressView()
            .progressViewStyle(.circular)
            .controlSize(.small)
    case "paused", "userControl":
        Image(systemName: "pause.fill")
            .font(.system(size: 11, weight: .medium))
            .foregroundColor(color)
    case "completed":
        Image(systemName: "circle.fill")
            .font(.system(size: 12))
            .foregroundColor(color)
    case "failed", "interrupted", "needsUser":
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundColor(color)
    default:
        Image(systemName: "circle")
            .font(.system(size: 11))
            .foregroundColor(color)
    }
}

private struct CompactProjectSessionRow: View {
    let project: SAWProject
    @ObservedObject var workspace: SAWWorkspace
    @ObservedObject var appModel: AppModel
    @ObservedObject var session: SAWProjectSession
    var onRevealProject: (() -> Void)?
    @Environment(\.bkPalette) private var palette

    #if HTT_HOST
    private func clearHostedTool() { HTDHostExport.shared.clearHostedTool() }
    #else
    private func clearHostedTool() {}
    #endif

    private var isSelected: Bool {
        workspace.selectedProjectID == project.id && appModel.selectedTab == .saw
    }

    private var tooltipText: String {
        let title = sawDisplayProjectTitle(project)
        let kor = sawStatusKorean(session.runStatus)
        let rawSummary = meaningfulSummary(session: session, project: project)
        let summary = rawSummary.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return "\(sawTestProjectPrefix(project))\(title) · \(kor) · \(summary)"
    }

    var body: some View {
        Button {
            clearHostedTool()
            workspace.selectProject(project.id)
            appModel.selectedTab = .saw
            let sess = workspace.session(for: project.id)
            if sess.tabs.isEmpty { sess.newTab() }
            onRevealProject?()
        } label: {
            compactProjectStatusIcon(session.runStatus, palette: palette)
                .frame(width: 40, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isSelected ? palette.accentSoftColor : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(tooltipText)
        .accessibilityLabel(tooltipText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Header Address Bar

struct HeaderAddressBar: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var session: SessionManager
    @ObservedObject var connection: ConnectionManager
    @Environment(\.bkPalette) private var palette
    @FocusState private var isFieldFocused: Bool

    init(appModel: AppModel) {
        self.appModel = appModel
        self.session = appModel.session
        self.connection = appModel.connection
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if appModel.selectedTab != .browser {
                HStack(spacing: 8) {
                    TextField("다운로드할 웹 주소(URL)를 입력하세요", text: $appModel.urlInput)
                        .textFieldStyle(.roundedBorder)
                        .focused($isFieldFocused)
                        .onSubmit {
                            appModel.addJobFromInput()
                        }
                        .accessibilityLabel("다운로드할 웹 주소")
                        .onAppear {
                            if appModel.downloadInputFocusRequest > 0 {
                                isFieldFocused = true
                            }
                        }
                        .onChange(of: appModel.downloadInputFocusRequest) { _ in
                            isFieldFocused = true
                        }

                    Button(action: {
                        appModel.addJobFromInput()
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                            Text("다운로드")
                        }
                        .padding(.horizontal, 6)
                    }
                    .buttonStyle(.bkProminent)
                    .disabled(appModel.urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button(action: { appModel.openLoginWindowFromInput() }) {
                        HStack(spacing: 4) {
                            Image(systemName: "person.badge.key")
                            Text("로그인")
                        }
                    }
                    .buttonStyle(.bordered)
                    .help("앱 안 '브라우저'에서 사이트에 직접 로그인합니다. 주소창에 입력한 주소가 있으면 그 페이지를 엽니다.")
                    .accessibilityLabel("앱 안 브라우저에서 로그인")

                    Button(action: { appModel.pasteLinksFromClipboard() }) {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.clipboard")
                            Text("링크 붙여넣고 받기")
                        }
                    }
                    .buttonStyle(.bordered)
                    .help("클립보드에 복사된 웹 주소를 눌렀을 때만 읽어 바로 다운로드합니다.")
                    .accessibilityLabel("링크 붙여넣고 받기")
                }

                if session.isAlive {
                    HStack(spacing: 12) {
                        Toggle("이 주소에 로그인 세션 사용", isOn: $appModel.useLoginSessionForInput)
                            .toggleStyle(.checkbox)
                            .font(.caption)
                            .accessibilityLabel("입력한 주소에 앱 전용 로그인 세션 사용")
                        Text("해당 사이트의 로그인 정보만 이 작업에 쓰입니다.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
            }

            if case .failed = connection.status {
                Text(connection.statusText)
                    .font(.caption2)
                    .foregroundColor(palette.warnColor)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(palette.cardColor)
        .urlDropTarget(appModel: appModel)
    }
}
// MARK: - HTTPS 연결 도움 (the one switch + blocked-connection recovery)

/// The only user control of connection assist: proxy + TLS first-record split together. Shown in the header of
/// the sidebar settings section, with the real helper state next to it (never "사용 중" before the helper is ready with the split).
struct ConnectionHelpSwitch: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var connection: ConnectionManager
    @Environment(\.bkPalette) var palette

    var body: some View {
        HStack(spacing: 4) {
            Toggle("HTTPS 연결 도움", isOn: Binding(
                get: { connection.enabled },
                set: { appModel.setConnectionAssist($0) }))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .fixedSize()
                .disabled(appModel.hasActiveRun || appModel.isMeasuringSpeed)
                .help(appModel.isMeasuringSpeed ? "속도 측정 중에는 연결 방식을 바꿀 수 없습니다."
                      : "켜면 이 앱의 분석·다운로드와 앱 안 브라우저가 앱 전용 연결 경로를 거치고, 첫 TLS 메시지를 나눠 보냅니다. "
                      + "다른 앱이나 시스템 설정은 바꾸지 않습니다. 연결을 바꾸면 페이지가 다시 열리고 로그인 데이터는 유지됩니다. "
                      + "모든 사이트의 접속을 보장하지는 않습니다.")
                .accessibilityLabel("HTTPS 연결 도움")
            Text("우회").fixedSize()
                .font(.caption.bold())
                .foregroundColor(palette.textColor)
        }
        .frame(height: 26)
        .accessibilityElement(children: .contain)
        .accessibilityValue("HTTPS 연결 도움 상태: \(connection.shortStatus)")
    }
}

struct BrowserPopupSwitch: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var browser: LoginBrowserModel
    @ObservedObject var permissions = PopupSitePermissions.shared
    var asMenuItem: Bool = false
    @Environment(\.bkPalette) var palette

    private var currentHost: String? {
        guard appModel.selectedTab == .browser,
              appModel.browser === browser,
              !browser.isShowingHome,
              let scheme = browser.popupCommittedURL?.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = browser.popupCommittedURL?.host,
              let normalized = PopupSitePermissions.normalizeHost(rawHost) else {
            return nil
        }
        return normalized
    }

    var body: some View {
        let host = currentHost
        let binding = Binding<Bool>(
            get: {
                guard let host = host else { return false }
                return permissions.isAllowed(host: host)
            },
            set: { allow in
                guard let host = host, host == currentHost else { return }
                if allow {
                    permissions.add(input: host)
                } else {
                    permissions.remove(host: host)
                }
            })

        if asMenuItem {
            Toggle("이 사이트 팝업 허용", isOn: binding)
                .disabled(host == nil)
        } else {
            HStack(spacing: 4) {
                Toggle("팝업 허용", isOn: binding)
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .disabled(host == nil)
                    .accessibilityLabel("팝업 허용")
                Text("팝업").fixedSize()
                    .font(.caption.bold())
                    .foregroundColor(palette.textColor)
            }
            .frame(height: 26)
            .help("현재 사이트의 팝업을 허용합니다. 끄면 팝업을 열 때 물어봅니다.")
        }
    }
}

struct AIPanelSwitch: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var aiStore: AIServiceStore
    @ObservedObject private var navModel = UnifiedNavigationModel.shared
    @Environment(\.bkPalette) var palette

    #if HTT_HOST
    private var hostedToolID: String? { HTDHostExport.shared.hostedToolID }
    private func selectTool(_ id: String) { HTDHostExport.shared.selectToolFromSidebar(id) }
    private func clearHostedTool() { HTDHostExport.shared.clearHostedTool() }
    #else
    private var hostedToolID: String? { nil }
    private func selectTool(_ id: String) {}
    private func clearHostedTool() {}
    #endif

    init(appModel: AppModel) {
        self.appModel = appModel
        self.aiStore = appModel.aiServices
    }

    private var hasAnyEnabled: Bool {
        !aiStore.enabledServices.isEmpty
    }

    private var selectedName: String {
        hasAnyEnabled ? aiStore.selectedService.name : "사용 안 함"
    }

    private func setPanelOpen(_ val: Bool) {
        if val && !hasAnyEnabled {
            navModel.openAISettings(appModel: appModel, currentToolID: hostedToolID, selectTool: selectTool, clearTool: clearHostedTool)
        } else {
            appModel.setAIPanelOpen(val)
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Toggle("", isOn: Binding(
                get: { appModel.isAIPanelOpen },
                set: { setPanelOpen($0) }
            ))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .fixedSize()
                .help(hasAnyEnabled
                      ? "비서 대화창을 열거나 닫습니다 (\(selectedName)). 닫아도 대화 내용은 유지됩니다."
                      : "켜져 있는 AI 서비스가 없습니다. 클릭하면 설정 > AI 연결로 이동합니다.")
                .accessibilityLabel("비서 대화창 토글 (\(selectedName))")

            Menu {
                Button {
                    setPanelOpen(!appModel.isAIPanelOpen)
                } label: {
                    Label(
                        appModel.isAIPanelOpen ? "비서 대화창 닫기" : "비서 대화창 열기",
                        systemImage: appModel.isAIPanelOpen ? "sidebar.right" : "sidebar.leading"
                    )
                }

                Divider()

                if aiStore.enabledServices.isEmpty {
                    Text("설정 > AI 연결에서 사용할 AI를 켜 주세요")
                        .font(.caption)

                    Divider()
                } else {
                    ForEach(aiStore.enabledServices) { service in
                        Button {
                            chooseService(service.id)
                        } label: {
                            if service.id == aiStore.selectedServiceID {
                                Label(service.name, systemImage: "checkmark")
                            } else {
                                Text(service.name)
                            }
                        }
                    }

                    Divider()
                }

                Button {
                    navModel.openAISettings(appModel: appModel, currentToolID: hostedToolID, selectTool: selectTool, clearTool: clearHostedTool)
                } label: {
                    Label("설정", systemImage: "gearshape")
                }
            } label: {
                HStack(spacing: 3) {
                    Text("비서").fixedSize().font(.caption.bold())
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }
                .foregroundColor(palette.textColor)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("기본 AI 서비스 빠른 선택 (\(selectedName))")
            .accessibilityLabel("기본 AI 서비스 빠른 선택 메뉴 (\(selectedName))")
        }
        .frame(height: 26)
        .fixedSize()
    }

    private func chooseService(_ id: String) {
        aiStore.selectService(id: id)
        appModel.temporaryShowHanaPanel = false
        appModel.setAIPanelOpen(true)
    }
}

// MARK: - Page Audio Controls

fileprivate struct RightClickBlockerView: NSViewRepresentable {
    var onRightClick: () -> Void

    func makeNSView(context: Context) -> RightClickCatcherView {
        let view = RightClickCatcherView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ nsView: RightClickCatcherView, context: Context) {
        nsView.onRightClick = onRightClick
    }

    final class RightClickCatcherView: NSView {
        var onRightClick: (() -> Void)?
        private var localMonitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                setupMonitor()
            } else {
                teardownMonitor()
            }
        }

        private func setupMonitor() {
            teardownMonitor()
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown]) { [weak self] event in
                guard let self = self,
                      let targetWindow = self.window,
                      let eventWindow = event.window,
                      eventWindow === targetWindow else {
                    return event
                }
                let rectInWindow = self.convert(self.bounds, to: nil)
                if rectInWindow.contains(event.locationInWindow) {
                    self.onRightClick?()
                    return nil
                }
                return event
            }
        }

        private func teardownMonitor() {
            if let monitor = localMonitor {
                NSEvent.removeMonitor(monitor)
                localMonitor = nil
            }
        }

        deinit {
            teardownMonitor()
        }
    }
}

struct PageAudioControls: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject private var audioController = PageAudioController.shared
    @Environment(\.bkPalette) var palette

    var body: some View {
        Menu {
            Button {
                audioController.toggleGlobalMute()
            } label: {
                Text(audioController.isGlobalMuted ? "전체 음소거 해제" : "전체 음소거")
            }
            Divider()
            if audioController.activeAudioEntries.isEmpty {
                Text("재생 중인 페이지 없음")
                    .disabled(true)
            } else {
                ForEach(audioController.activeAudioEntries) { entry in
                    Button {
                        entry.jump(appModel: appModel)
                    } label: {
                        HStack {
                            Text(entry.displayLabel)
                            if entry.isAudible {
                                Text("🔊")
                            } else {
                                Text("🔇")
                            }
                        }
                    }
                    .disabled(!entry.canJump)
                }
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: audioController.isGlobalMuted ? "speaker.slash" : "speaker.wave.2")
                    .font(.caption2)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
            }
            .foregroundColor(audioController.isGlobalMuted ? palette.warnColor : palette.textColor)
            .padding(.horizontal, 6)
            .frame(height: 26)
            .background(Capsule().fill(palette.surfaceColor))
        }
        .overlay(
            RightClickBlockerView {
                audioController.toggleGlobalMute()
            }
        )
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help((audioController.isGlobalMuted ? "전체 음소거 해제 (재생 유지)" : "모든 웹 페이지 전체 음소거 (재생 유지)") + " · 우클릭: 전체 음소거 즉시 토글")
        .accessibilityLabel("페이지 소리 관리")
        .accessibilityHint(audioController.isGlobalMuted ? "클릭 시 메뉴 열기, 우클릭 시 전체 음소거 즉시 해제" : "클릭 시 메뉴 열기, 우클릭 시 전체 음소거 즉시 적용")
    }
}

struct HanaPanelSwitch: View {
    @ObservedObject var host = HanaPanelHost.shared
    @Environment(\.bkPalette) var palette

    var body: some View {
        HStack(spacing: 6) {
            Text("하나").fixedSize()
                .font(.caption.bold())
                .foregroundColor(palette.textColor)
            Toggle("하나 대화창", isOn: Binding(
                get: { host.isPanelOpen },
                set: { host.isPanelOpen = $0 }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(Capsule().fill(palette.surfaceColor))
        .help("하나 대화창을 열거나 닫습니다. 닫아도 대화 내용은 유지됩니다.")
        .accessibilityLabel("하나 대화창 토글")
    }
}

// MARK: - Browser Control Bar Outer Styling & macOS 26+ Compatibility

private struct BrowserControlBarBackground: ViewModifier {
    @Environment(\.bkPalette) var palette

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(palette.bgColor)
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(palette.cardColor.opacity(0.6), lineWidth: 1)
                        )
                )
        } else {
            content
        }
    }
}

/// Connections the helper refused for one failed job or the current browser page. Only exact hosts refused as
/// "not allowed" get the allow action, and the button allows exactly the hosts listed above it.
struct ConnectionRecoveryBox: View {
    let allowable: [String]
    let omitted: Int
    let others: [ConnectionRecovery.Refusal]
    let busy: Bool
    let problem: String?
    let actionHelp: String
    let action: () -> Void
    @Environment(\.bkPalette) var palette

    // Bounded lines / fixed-height scroll, never fixedSize: this box also sits in the non-scrolling browser column,
    // where an unbounded wrap at the split view's near-zero probe width pushed the whole window content off-screen.
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("HTTPS 연결 도움이 막은 연결", systemImage: "hand.raised.fill")
                .font(.caption.bold())
                .foregroundColor(palette.warnColor)
            if !allowable.isEmpty {
                let hostList = "이번 실행에서 아직 허용하지 않은 주소: " + allowable.joined(separator: ", ")
                if hostList.count > 100 {
                    // Long list: every host stays readable (and selectable) in a short scroll area.
                    ScrollView {
                        Text(hostList)
                            .font(.caption)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 48)
                } else {
                    Text(hostList)
                        .font(.caption)
                        .textSelection(.enabled)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(hostList)
                }
                if omitted > 0 {
                    Text("그 밖의 주소 \(omitted)개는 이 버튼으로 허용하지 않습니다 (설정 및 진단의 차단 목록에서 확인).")
                        .font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            ForEach(others) { r in
                Text("\(r.host): \(r.reason)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help("\(r.host): \(r.reason)")
            }
            if let problem = problem {
                Text(problem).font(.caption2).foregroundColor(palette.dangerColor).lineLimit(3).help(problem)
            }
            if !allowable.isEmpty {
                HStack(spacing: 8) {
                    let note = "버튼을 누르면 위에 적힌 주소 \(allowable.count)개만 이번 실행 동안 허용합니다. 사이트 전체나 다른 주소는 허용하지 않습니다."
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(note)
                    Button(action: action) {
                        HStack(spacing: 4) {
                            if busy { ProgressView().controlSize(.mini) }
                            Text("허용 후 다시 시도")
                        }
                    }
                    .buttonStyle(.bkProminent)
                    .controlSize(.small)
                    .disabled(busy)
                    .help(actionHelp)
                    .accessibilityLabel("\(allowable.joined(separator: ", ")) 허용 후 다시 시도")
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(palette.warnSoftColor))
    }
}

// MARK: - Queue List View

struct QueueListView: View {
    @ObservedObject var appModel: AppModel
    @Environment(\.bkPalette) var palette

    var queueJobs: [JobRecord] {
        appModel.jobs.filter {
            $0.state != .completed && $0.state != .completedWithSubtitleFailure
        }
    }

    var activeRunningCount: Int {
        appModel.jobs.filter {
            $0.state == .downloading || $0.state == .extracting || $0.state == .verifying || $0.state == .publishing || $0.state == .processing || $0.state == .recording
        }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("진행 \(activeRunningCount) / 동시 최대 \(appModel.maxConcurrentJobs)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("전체 다운로드 시작") {
                    appModel.bulkStartReady()
                }
                .buttonStyle(.bordered)
                .disabled(!appModel.canBulkStartReady)
                .help("화질이 이미 선택된 대기 작업을 모두 시작합니다. 라이브(녹화) 작업은 제외됩니다.")
                .accessibilityLabel("선택 완료된 작업 전체 다운로드 시작")

                Button("대기열 지우기") {
                    appModel.bulkClearQueue()
                }
                .buttonStyle(.bordered)
                .disabled(!appModel.canBulkClear)
                .help("완료된 작업을 제외한 모든 대기열 작업을 삭제합니다.")
                .accessibilityLabel("대기열 전체 지우기")

                Button("브라우저 열기") {
                    appModel.bulkOpenInBrowser()
                }
                .buttonStyle(.bordered)
                .disabled(!appModel.canBulkOpenInBrowser)
                .help("실패하거나 중단된 작업의 원래 페이지 또는 주소를 브라우저 새 탭에서 엽니다.")
                .accessibilityLabel("실패한 작업 브라우저에서 열기")

                Button("다시 시도") {
                    appModel.bulkRetryQueue()
                }
                .buttonStyle(.bordered)
                .disabled(!appModel.canBulkRetry)
                .help("실패하거나 중단된 작업을 다시 시도합니다.")
                .accessibilityLabel("실패한 작업 전체 다시 시도")

                Button("로그 저장") {
                    appModel.exportDiagnostics()
                }
                .buttonStyle(.bordered)
                .disabled(appModel.diagnosticsExportBusy)
                .help("최근 전체 작업의 진단 기록을 ZIP 하나로 저장")
                .accessibilityLabel("진단 로그를 ZIP 파일로 저장")

                Button("분석용 복사") {
                    appModel.copyDiagnosticsSummary()
                }
                .buttonStyle(.bordered)
                .disabled(appModel.diagnosticsExportBusy)
                .help("실패 원인 파악에 필요한 핵심 요약만 클립보드에 복사")
                .accessibilityLabel("분석용 요약 클립보드 복사")
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

            Group {
                if queueJobs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("대기 중인 다운로드가 없습니다.")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text("상단 주소 입력창에 영상 주소를 입력하고 '다운로드'를 누르면 분석 후 바로 다운로드합니다.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(queueJobs) { job in
                                JobCardView(job: job, appModel: appModel)
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
        .urlDropTarget(appModel: appModel)
    }
}

// MARK: - Job Card View


struct JobCardView: View {
    let job: JobRecord
    @ObservedObject var appModel: AppModel
    @Environment(\.bkPalette) var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 0) {
                JobThumbnailView(job: job, directory: appModel.thumbnailDirectory)
                    .id(job.id)
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.title)
                        .font(.headline)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        if job.isLive {
                            Text("실시간")
                                .font(.caption2.bold())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.dangerSoftColor))
                                .foregroundColor(palette.dangerColor)
                                .accessibilityLabel("실시간 방송")
                        }
                        if job.useLoginSession {
                            Image(systemName: "person.badge.key")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .help("앱 전용 로그인 세션(\(job.loginSite ?? "사이트"))을 사용합니다.")
                                .accessibilityLabel("로그인 세션 사용")
                        }
                        if let extractor = job.extractor {
                            Text(extractor)
                                .font(.caption2.bold())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.accentSoftColor))
                                .foregroundColor(palette.accentColor)
                        }
                        Text(job.redactedURL)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.trailing, 8)
                Spacer(minLength: 8)

                StateBadgeView(state: job.state)
            }

            if !job.stateMessage.isNilOrEmpty {
                Text(job.stateMessage ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            // Progress bar
            if job.state == .recording {
                VStack(spacing: 4) {
                    ProgressView(value: job.progressPercent, total: 100.0)
                        .progressViewStyle(.linear)
                        .accessibilityLabel("녹화 시간 진행")
                    HStack {
                        Label("녹화 중 \(formatClock(job.recordedSeconds)) / 최대 \(formatClock(Double(job.recordLimitSeconds)))",
                              systemImage: "record.circle")
                            .font(.caption2)
                            .foregroundColor(palette.dangerColor)
                        Spacer()
                        if job.downloadedBytes > 0 {
                            Text(String(format: "%.1f MB 녹화됨", Double(job.downloadedBytes) / 1048576.0))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else if job.state.isActive || job.state == .downloading || job.state == .processing || job.state == .verifying {
                VStack(spacing: 4) {
                    if appModel.isFileDownload(job) && job.totalBytes <= 0 {
                        // The server gave no size: indeterminate bar, bytes so far only.
                        ProgressView()
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView(value: job.progressPercent, total: 100.0)
                            .progressViewStyle(.linear)
                    }
                    HStack {
                        if job.totalBytes > 0 {
                            Text(String(format: "%.1f / %.1f MB", Double(job.downloadedBytes) / 1048576.0, Double(job.totalBytes) / 1048576.0))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if appModel.isFileDownload(job) {
                            Text(String(format: "%.1f MB 받음 (전체 크기 알 수 없음)", Double(job.downloadedBytes) / 1048576.0))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if job.speed > 0 {
                            Text(String(format: "%.2f MB/s", job.speed / 1048576.0))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            // Selection Controls (when awaitingSelection)
            if job.state == .awaitingSelection {
                SelectionPanel(job: job, appModel: appModel)
            }

            // Action Buttons
            HStack(spacing: 8) {
                Spacer()

                Button("로그 저장") {
                    appModel.exportDiagnostics(jobId: job.id)
                }
                .buttonStyle(.bordered)
                .disabled(appModel.diagnosticsExportBusy)
                .help("이 작업의 진단 기록만 ZIP 하나로 저장")
                .accessibilityLabel("선택한 작업의 진단 로그만 저장")

                Button("분석용 복사") {
                    appModel.copyDiagnosticsSummary(jobId: job.id)
                }
                .buttonStyle(.bordered)
                .disabled(appModel.diagnosticsExportBusy)
                .help("이 작업의 실패 원인 파악에 필요한 핵심 요약만 클립보드에 복사")
                .accessibilityLabel("선택한 작업의 분석용 요약 복사")

                if appModel.canOpenJobStartPage(job) {
                    Button("페이지 열기") {
                        appModel.openJobInBrowser(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                    .help("다운로드를 시작한 페이지를 새 탭에서 엽니다.")
                    .accessibilityLabel("페이지 열기")
                }

                switch job.state {
                case .recording:
                    Button(action: { appModel.finishRecording(jobId: job.id) }) {
                        HStack(spacing: 4) {
                            Image(systemName: "stop.circle.fill")
                            Text("녹화 마치고 저장")
                        }
                    }
                    .buttonStyle(.bkProminent)
                    .help("지금까지 녹화한 구간을 마무리해 저장합니다.")
                    .accessibilityLabel("녹화 마치고 지금까지 녹화한 구간 저장")

                    Button("녹화 취소", role: .destructive) {
                        appModel.cancelJob(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                    .help("녹화를 멈추고 아무것도 저장하지 않습니다.")
                    .accessibilityLabel("녹화 취소, 저장하지 않음")
                case .extracting, .downloading, .processing, .verifying:
                    if !(job.isLive && job.pendingDownload) && !appModel.isFileDownload(job) {
                        Button("일시 정지") {
                            appModel.pauseJob(jobId: job.id)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("취소") {
                        appModel.cancelJob(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                case .publishing:
                    Button("저장 취소") {
                        appModel.cancelJob(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                case .queued:
                    Button("취소") {
                        appModel.cancelJob(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                case .awaitingSelection:
                    Button("삭제") {
                        appModel.deleteJob(jobId: job.id, removeFile: false)
                    }
                    .buttonStyle(.bordered)
                case .paused:
                    Button("재개 (처음부터)") {
                        appModel.resumeJob(jobId: job.id)
                    }
                    .buttonStyle(.bkProminent)

                    Button("취소") {
                        appModel.cancelJob(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                case .cancelled, .failed, .interrupted, .selectionChanged, .verificationIncomplete:
                    if !appModel.isFileDownload(job) {
                        Button(job.pendingPublish ? "저장 다시 시도" : "다시 시도") {
                            appModel.retryJob(jobId: job.id)
                        }
                        .buttonStyle(.bkProminent)
                    }

                    if appModel.canRetryWithoutAssist(job) {
                        Button("연결 도움 없이 다시 받기") {
                            appModel.retryJobWithoutAssist(jobId: job.id)
                        }
                        .buttonStyle(.bordered)
                        .help("이 작업만 직접 연결로 받습니다. 연결 도움 설정은 바뀌지 않습니다.")
                    }

                    Button("삭제") {
                        appModel.deleteJob(jobId: job.id, removeFile: false)
                    }
                    .buttonStyle(.bordered)
                case .completed, .completedWithSubtitleFailure:
                    EmptyView()
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(palette.surfaceColor)
                .shadow(color: Color.black.opacity(0.04), radius: 3, x: 0, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(palette.borderColor, lineWidth: 1)
        )
    }
}

// MARK: - Selection Panel

struct SelectionPanel: View {
    let job: JobRecord
    @ObservedObject var appModel: AppModel
    @Environment(\.bkPalette) var palette

    var videoFormats: [MediaFormat] {
        job.availableFormats.filter { $0.isVideoOnly || $0.isMuxed }
    }

    var audioFormats: [MediaFormat] {
        job.availableFormats.filter { $0.isAudioOnly }
    }

    private var videoBinding: Binding<String> {
        Binding(
            get: { job.selectedVideoFormatId ?? "" },
            set: { newVal in
                if let idx = appModel.jobs.firstIndex(where: { $0.id == job.id }) {
                    appModel.jobs[idx].selectedVideoFormatId = newVal.isEmpty ? nil : newVal
                }
            }
        )
    }

    private var audioBinding: Binding<String> {
        Binding(
            get: { job.selectedAudioFormatId ?? "" },
            set: { newVal in
                if let idx = appModel.jobs.firstIndex(where: { $0.id == job.id }) {
                    appModel.jobs[idx].selectedAudioFormatId = newVal.isEmpty ? nil : newVal
                }
            }
        )
    }

    /// One subtitle track per job (manual or auto-generated), so provenance is never silently swapped.
    private var subtitleBinding: Binding<String> {
        Binding(
            get: { job.selectedSubtitleIds.first ?? "" },
            set: { newVal in
                if let idx = appModel.jobs.firstIndex(where: { $0.id == job.id }) {
                    appModel.jobs[idx].selectedSubtitleIds = newVal.isEmpty ? [] : [newVal]
                }
            }
        )
    }

    /// Source format facts (codec/transport/size) plus the final MP4 note.
    private func videoLabel(_ fmt: MediaFormat) -> String {
        var s = "\(fmt.resolutionDisplay) (\(fmt.vcodec ?? fmt.ext))"
        if let p = fmt.protocolLabel { s += " · \(p)" }
        if !job.isLive { s += " - \(fmt.sizeDisplay)" }
        return s + " \(fmt.mp4VideoNote)"
    }

    private func audioLabel(_ fmt: MediaFormat) -> String {
        var s = fmt.acodec ?? fmt.ext
        if let p = fmt.protocolLabel { s += " · \(p)" }
        if !job.isLive { s += " (\(fmt.sizeDisplay))" }
        if !videoFormats.isEmpty, let note = fmt.mp4AudioNote { s += " \(note)" }   // audio-only downloads keep their format
        return s
    }

    private var selectedVideoIsVideoOnly: Bool {
        guard let vid = job.selectedVideoFormatId else { return false }
        return job.availableFormats.first { $0.formatId == vid }?.isVideoOnly ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()

            Text("화질 및 저장 옵션 선택")
                .font(.subheadline.bold())

            // Video Format Picker
            if !videoFormats.isEmpty {
                HStack {
                    Text("영상 화질:")
                        .font(.caption)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: videoBinding) {
                        ForEach(videoFormats) { fmt in
                            Text(videoLabel(fmt)).tag(fmt.formatId)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("영상 화질")
                }
            }

            // Audio Format Picker (separate audio track, or audio-only download when no video exists)
            if !audioFormats.isEmpty && (selectedVideoIsVideoOnly || videoFormats.isEmpty) {
                HStack {
                    Text(videoFormats.isEmpty ? "음원:" : "음성 트랙:")
                        .font(.caption)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: audioBinding) {
                        if !videoFormats.isEmpty { Text("기본 최적 오디오").tag("") }
                        ForEach(audioFormats) { fmt in
                            Text(audioLabel(fmt)).tag(fmt.formatId)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("음성 트랙")
                }
            }

            if !videoFormats.isEmpty {
                Text("영상은 MP4로 저장합니다. 위 코덱은 원본 형식 그대로이며, MP4에 담을 수 있는 코덱은 화질 변화 없이 옮겨 담고 담을 수 없는 트랙(VP9·Opus 등)만 H.264/AAC로 변환합니다. 변환은 영상 길이에 따라 시간이 더 걸리고 재인코딩이라 화질이 조금 달라질 수 있습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if job.isLive {
                HStack {
                    Text("녹화 시간:")
                        .font(.caption)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: Binding(
                        get: { job.recordLimitSeconds },
                        set: { appModel.setRecordLimit(jobId: job.id, seconds: $0) })) {
                        ForEach(recordingLimitChoices, id: \.seconds) { choice in
                            Text("최대 \(choice.label)").tag(choice.seconds)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(maxWidth: 220)
                    .accessibilityLabel("최대 녹화 시간")
                }
                Text("시작한 시점부터 녹화합니다. 정한 시간이 되거나 '녹화 마치고 저장'을 누르면 그때까지의 구간을 저장합니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            // Subtitle Options
            if !job.availableSubtitles.isEmpty {
                HStack {
                    Text("자막:")
                        .font(.caption)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: subtitleBinding) {
                        Text("자막 없음").tag("")
                        ForEach(job.availableSubtitles) { sub in
                            Text(sub.displayTitle).tag(sub.id)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }

            if !appModel.hasUsableSourceForStart(job) {
                Text("원본 주소 재입력 필요: 보안을 위해 주소가 저장되지 않아 시작할 수 없습니다. 주소를 다시 입력해 분석해 주세요.")
                    .font(.caption)
                    .foregroundStyle(.httWarn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button(action: {
                    appModel.confirmSelectionAndDownload(jobId: job.id)
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: job.isLive ? "record.circle" : "arrow.down.circle.fill")
                        Text(job.isLive ? "녹화 시작" : "다운로드 시작")
                    }
                    .padding(.horizontal, 8)
                }
                .buttonStyle(.bkProminent)
                .disabled(!appModel.hasUsableSourceForStart(job))
                .accessibilityLabel(job.isLive ? "녹화 시작" : "다운로드 시작")
            }
        }
        .padding(10)
        .background(palette.surface2Color)
        .cornerRadius(8)
    }
}

// MARK: - History List View

struct HistoryListView: View {
    @ObservedObject var appModel: AppModel
    @State private var showingClearConfirm = false

    var completedJobs: [JobRecord] {
        appModel.jobs.filter {
            $0.state == .completed || $0.state == .completedWithSubtitleFailure
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Spacer()

                Button("목록지우기") {
                    appModel.bulkClearHistory()
                }
                .buttonStyle(.bordered)
                .disabled(!appModel.canBulkClearHistory)
                .help("완료된 다운로드 기록만 목록에서 지웁니다. 저장된 파일은 그대로 남습니다.")
                .accessibilityLabel("목록지우기")

                Button("파일지우기") {
                    showingClearConfirm = true
                }
                .buttonStyle(.bordered)
                .disabled(!appModel.canBulkClearHistory)
                .help("완료 기록과 저장된 영상·자막 파일을 휴지통으로 옮깁니다.")
                .accessibilityLabel("파일지우기")
                .confirmationDialog(
                    "완료 기록 \(appModel.historyClearableRecordCount)개와 파일 \(appModel.historyPublishedFileCount)개를 지울까요?",
                    isPresented: $showingClearConfirm,
                    titleVisibility: .visible
                ) {
                    Button("파일지우기", role: .destructive) {
                        appModel.bulkClearHistoryWithFiles()
                    }
                    Button("취소", role: .cancel) {}
                } message: {
                    Text("이 기록이 저장한 영상·자막 파일만 휴지통으로 이동하며 휴지통에서 복구할 수 있습니다.")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

            Group {
                if completedJobs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                        Text("완료된 다운로드 기록이 없습니다.")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(completedJobs) { job in
                                HistoryCardView(job: job, appModel: appModel)
                            }
                        }
                        .frame(maxWidth: 760, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 20)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }
        }
        .urlDropTarget(appModel: appModel)
    }
}

struct HistoryCardView: View {
    let job: JobRecord
    @ObservedObject var appModel: AppModel
    @Environment(\.bkPalette) var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 0) {
                JobThumbnailView(job: job, directory: appModel.thumbnailDirectory)
                    .id(job.id)
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.title)
                        .font(.headline)
                    if let path = job.publishedMediaPath {
                        Text(path)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                StateBadgeView(state: job.state)
            }

            if let manifest = job.manifest, manifest.isRecording == true {
                HStack(spacing: 6) {
                    Text("녹화 구간 저장")
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.dangerSoftColor))
                        .foregroundColor(palette.dangerColor)
                    Text("녹화 길이 \(formatClock(manifest.recordedSeconds ?? manifest.duration ?? 0))"
                         + (manifest.recordingEndDescription.map { " · \($0)" } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("원본 방송 전체가 아니라 녹화한 구간만 저장되었습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if let manifest = job.manifest {
                HStack(spacing: 10) {
                    if let fmt = manifest.formatName {
                        Text("형식: \(fmt)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let w = manifest.width, let h = manifest.height {
                        Text("\(w)x\(h)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let dur = manifest.duration {
                        Text(String(format: "%02d:%02d", Int(dur) / 60, Int(dur) % 60))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let basis = manifest.completeness {
                    Text("전송 완전성 근거: \(basis)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let msg = job.stateMessage, job.state == .completedWithSubtitleFailure {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(palette.warnColor)
            }
            if job.sourceURL.hasPrefix("torrent://") {
                Text(TorrentUploadCoverage.confirmedText(job.uploadCoverage))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 8) {
                Button("열기") {
                    appModel.openFile(jobId: job.id)
                }
                .buttonStyle(.bkProminent)

                Button("Finder에서 보기") {
                    appModel.openInFinder(jobId: job.id)
                }
                .buttonStyle(.bordered)

                if !job.sourceURL.hasPrefix("torrent://") {
                    Button("주소 복사") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(job.sourceURL, forType: .string)
                        appModel.alertMessage = job.urlWasRedacted
                            ? "보안을 위해 일부가 제거된 주소가 복사되었습니다. 원래 주소와 다를 수 있습니다."
                            : "원본 주소가 클립보드에 복사되었습니다."
                        appModel.showingAlert = true
                    }
                    .buttonStyle(.bordered)
                }

                Button("로그 저장") {
                    appModel.exportDiagnostics(jobId: job.id)
                }
                .buttonStyle(.bordered)
                .disabled(appModel.diagnosticsExportBusy)
                .help("이 작업의 진단 기록만 ZIP 하나로 저장")
                .accessibilityLabel("선택한 작업의 진단 로그만 저장")

                Button("분석용 복사") {
                    appModel.copyDiagnosticsSummary(jobId: job.id)
                }
                .buttonStyle(.bordered)
                .disabled(appModel.diagnosticsExportBusy)
                .help("이 작업의 실패 원인 파악에 필요한 핵심 요약만 클립보드에 복사")
                .accessibilityLabel("선택한 작업의 분석용 요약 복사")

                if appModel.canOpenJobStartPage(job) {
                    Button("페이지 열기") {
                        appModel.openJobInBrowser(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                    .help("다운로드를 시작한 페이지를 새 탭에서 엽니다.")
                    .accessibilityLabel("페이지 열기")
                }

                if job.state == .completedWithSubtitleFailure {
                    Button("자막만 다시 받기") {
                        appModel.retrySubtitleOnly(jobId: job.id)
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                Menu("삭제...") {
                    Button("기록만 삭제") {
                        appModel.deleteJob(jobId: job.id, removeFile: false)
                    }
                    Button("파일도 함께 휴지통으로 이동", role: .destructive) {
                        appModel.deleteJob(jobId: job.id, removeFile: true)
                    }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(palette.surfaceColor)
                .shadow(color: Color.black.opacity(0.04), radius: 3, x: 0, y: 1)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(palette.borderColor, lineWidth: 1)
        )
    }
}

// MARK: - Settings & Diagnostics View

struct SettingsView: View {
    @ObservedObject var appModel: AppModel
    var owner: SettingsOwner = .browser
    var browserPane: BrowserSettingsPane = .general
    @Environment(\.bkPalette) var palette
    @State private var showingPlannerToolSettings: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch owner {
                case .browser:
                    VStack(alignment: .leading, spacing: 16) {
                        if let sync = appModel.profileSync {
                            ProfileSyncSettingsSection(appModel: appModel, coordinator: sync.coordinator)
                        }

                        // Section: 주소창 명령 (Directly reachable & clearly labeled)
                        GroupBox("주소창 명령") {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("주소창 검색 엔진, 길찾기 설정, 앱 바로가기 및 사이트 바로가기를 관리합니다.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                AddressSearchSettingsView(store: appModel.preferences.addressSearch)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                        }

                        // Connection assist
                        ConnectionSettingsSection(appModel: appModel, connection: appModel.connection)

                        // Login session
                        LoginSettingsSection(appModel: appModel, session: appModel.session)

                        // Cache cleanup
                        CacheSettingsSection(appModel: appModel)

                        // Popups & Redirection
                        PopupSitePermissionsSection()

                        #if HTT_HOST
                        if let hostedSettings = HTDHostExport.shared.hostedFeatureSettings?("browser") {
                            hostedSettings
                        }
                        #endif
                    }

                case .downloads:
                    // Section 1b: Video queue concurrency & fragment concurrency
                    GroupBox("다운로드") {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("동시에 처리할 동영상 개수:")
                                    .font(.subheadline.bold())
                                Spacer()
                                Stepper("\(appModel.maxConcurrentJobs)개", value: $appModel.maxConcurrentJobs, in: 1...8)
                                    .accessibilityLabel("동시에 처리할 동영상 개수")
                            }
                            Text("동시에 처리할 동영상 수입니다 (1~8개, 기본값 3개). 값을 낮추면 다음 시작부터 적용되며 이미 실행 중인 동영상은 중단되지 않습니다.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            Divider()

                            Text("조각 수신 자동 최적화")
                                .font(.subheadline.bold())
                            Text("HLS·DASH 조각 영상은 동시 수신 1개로 시작해, 실제 측정한 전체 수신 속도가 의미 있게 빨라질 때만 1개씩 늘립니다. 속도가 나아지지 않거나 오류가 나면 직전의 안정된 개수로 돌아가 더 늘리지 않습니다. 짧은 영상은 측정할 자료가 부족해 1개로 끝날 수 있습니다. 일반 단일 파일과 실시간 녹화에는 적용되지 않습니다.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(8)
                    }

                    // Section 5: Engine status & diagnostics
                    GroupBox("엔진 상태 및 진단") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("전체 엔진 상태:")
                                    .font(.subheadline.bold())
                                if !appModel.engineHealth.checked {
                                    Label("확인 중...", systemImage: "hourglass")
                                        .foregroundStyle(.secondary)
                                } else if appModel.engineHealth.healthy {
                                    Label("정상 작동 가능", systemImage: "checkmark.circle.fill")
                                        .foregroundStyle(.httSuccess)
                                } else {
                                    Label(appModel.engineHealth.failureReason ?? "점검 필요", systemImage: "exclamationmark.triangle.fill")
                                        .foregroundColor(palette.warnColor)
                                }
                            }

                            Divider()

                            let h = appModel.engineHealth
                            LabeledContent("엔진 분류", value: h.engineType)
                            LabeledContent("Python 실행기", value: h.pythonPath)
                            LabeledContent("Python 버전", value: h.pythonVersion.isEmpty ? "확인 중" : h.pythonVersion)
                            LabeledContent("yt-dlp", value: h.ytdlpAvailable ? "사용 가능 (버전 \(h.ytdlpVersion))" : "미설치/로드 실패")
                            LabeledContent("FFmpeg", value: h.ffmpegAvailable ? "\(h.ffmpegVersion) · \(h.ffmpegPath ?? "")" : "미설치")
                            LabeledContent("ffprobe", value: h.ffprobeAvailable ? (h.ffprobePath ?? "사용 가능") : "미설치")
                            LabeledContent("Deno (JS 런타임)", value: h.denoAvailable ? "\(h.denoVersion) · \(h.denoPath ?? "")" : "미설치 (일부 사이트에서 필요)")
                            LabeledContent("EJS (yt-dlp-ejs)", value: h.ejsAvailable ? "설치됨" : "미설치 (일부 사이트에서 필요)")
                            Text(BrowserExtensionManager.embeddingHTTApp != nil
                                 ? "통합 한툴이 엔진, yt-dlp, FFmpeg, ffprobe, Deno를 하나의 번들로 함께 제공합니다. 별도로 내려받거나 설치할 필요가 없으며, 이 번들의 업데이트는 한툴 메뉴의 '업데이트 확인…'으로 합니다."
                                 : "독립 실행 중입니다. 엔진은 자동으로 업데이트되거나 설치되지 않으며, 필요한 도구는 직접 준비해야 합니다.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)

                            HStack {
                                Spacer()
                                Button("엔진 상태 다시 확인") {
                                    appModel.refreshEngineHealth()
                                }
                                .buttonStyle(.bordered)
                            }
                            Text("앱에 문제가 생겼을 때 개발자에게 보여 줄 진단 정보를 ZIP 파일 하나로 저장합니다. 단계·오류 종류·도구 버전 같은 기록만 담기고 영상, 제목, 파일 이름, 주소의 경로·쿼리, 로그인 정보는 담기지 않습니다. 저장만 하며 자동으로 전송하지 않습니다.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(8)
                    }

                case .planner:
                    SAWTeamSettingsSection(workspace: appModel.sawWorkspace)

                    GroupBox("도구 설정") {
                        VStack(alignment: .leading, spacing: 8) {
                            if appModel.sawWorkspace.selectedProjectID != nil {
                                HStack {
                                    Text("선택된 프로젝트의 도구 설정을 확인하고 관리합니다.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button("도구 설정 열기") {
                                        showingPlannerToolSettings = true
                                    }
                                    .buttonStyle(.bordered)
                                    .accessibilityLabel("도구 설정 열기")
                                }
                            } else {
                                Text("선택된 프로젝트가 없습니다. 플래너에서 프로젝트를 선택해 주세요.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(8)
                    }
                    .sheet(isPresented: $showingPlannerToolSettings) {
                        if let projectID = appModel.sawWorkspace.selectedProjectID {
                            let session = appModel.sawWorkspace.session(for: projectID)
                            SAWToolSettingsView(workspace: appModel.sawWorkspace, session: session)
                        }
                    }

                default:
                    EmptyView()
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .urlDropTarget(appModel: appModel)
    }
}

// MARK: - Cache cleanup settings

struct CacheSettingsSection: View {
    @ObservedObject var appModel: AppModel

    var body: some View {
        GroupBox("캐시") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("브라우저 캐시, 미리보기 이미지, 즐겨찾기 아이콘")
                        .font(.subheadline.bold())
                    Spacer()
                    if appModel.isClearingCache { ProgressView().controlSize(.small) }
                    Button("캐시 정리") { appModel.clearCaches() }
                        .disabled(appModel.isClearingCache)
                        .accessibilityLabel("캐시 정리")
                }
                HStack(spacing: 6) {
                    Text("정리할 수 있는 임시 파일(미리보기 이미지·즐겨찾기 아이콘)")
                    if appModel.isMeasuringCache {
                        ProgressView().controlSize(.small)
                    } else if let bytes = appModel.measuredCacheBytes {
                        Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)).bold()
                    } else {
                        Text("확인할 수 없음").bold()
                    }
                }
                .font(.caption)
                Text("브라우저가 웹페이지를 빨리 열려고 저장해 둔 임시 파일도 함께 지워지지만, 시스템 제한으로 위 용량에는 잡히지 않습니다. 진행 중이거나 다시 시도할 수 있는 작업의 미리보기는 지우지 않습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = appModel.cacheCleanupMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("브라우저의 임시 웹 파일, 목록 미리보기 이미지, 시작 화면 즐겨찾기 아이콘과 대표 색상만 지웁니다. 로그인·쿠키·사이트 저장 데이터, 내려받은 파일, 기록, 작업 폴더는 그대로 남으며, 진행 중이거나 다시 시도할 수 있는 작업의 미리보기도 건드리지 않습니다. 사이트는 다음에 열 때 필요한 것만 다시 받습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .onAppear { appModel.refreshCacheUsage() }
    }
}

// MARK: - Connection assist settings

struct ConnectionSettingsSection: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var connection: ConnectionManager
    @Environment(\.bkPalette) var palette

    var body: some View {
        GroupBox("HTTPS 연결 도움") {
            VStack(alignment: .leading, spacing: 8) {
                Text("켜고 끄기는 왼쪽 메뉴 아래 '설정'의 'HTTPS 연결 도움' 스위치 하나로 합니다. 여기서는 상태와 진단만 보여 줍니다.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    switch connection.status {
                    case .off:
                        Label(connection.statusText, systemImage: "network").foregroundStyle(.secondary)
                    case .starting:
                        Label(connection.statusText, systemImage: "hourglass").foregroundStyle(.secondary)
                    case .ready:
                        Label(connection.statusText, systemImage: "checkmark.shield.fill").foregroundStyle(.httSuccess)
                    case .failed:
                        Label(connection.statusText, systemImage: "exclamationmark.triangle.fill").foregroundColor(palette.warnColor)
                    }
                    Spacer()
                    if connection.enabled {
                        Button("다시 시작") { appModel.restartConnectionAssist() }
                            .disabled(appModel.hasActiveRun || appModel.isMeasuringSpeed)
                            .accessibilityLabel("연결 도움 다시 시작")
                    }
                }
                .font(.caption)

                Text("켜면 한툴 안의 분석·다운로드·녹화와 브라우저 연결만 앱 전용 경로로 보냅니다. 다른 앱이나 Mac 전체 네트워크 설정은 바꾸지 않습니다. 사용자가 연 사이트와 그 사이트에 꼭 필요한 주소만 연결하며, 다운로드나 브라우저에서 추가 서버가 막히면 그 주소만 자동으로 허용해 다시 시도합니다(한 번에 최대 \(AppModel.autoRecoveryMaxRounds)회·서버 \(AppModel.autoRecoveryMaxHosts)개). 자동으로 풀 수 없으면 이유를 화면에 보여 줍니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("일부 네트워크에서 접속이 나아질 수 있지만 모든 사이트의 접속을 보장하지는 않습니다. 인증서 확인 등 보안 검사는 그대로 유지됩니다. 앱 안 브라우저는 암호화되지 않은 http:// 페이지도 열 수 있으나 중요한 정보는 입력하지 마세요. 분석·다운로드·녹화에는 http:// 주소를 쓸 수 없으며(자동으로 https로 바꾸지 않음), 진행 중인 작업이 있으면 이 설정을 바꿀 수 없습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if connection.enabled {
                    LabeledContent("첫 TLS 메시지 나눠 보내기",
                                   value: connection.splitConfirmed ? "적용 중 (연결 도움이 확인함)" : "확인 전")
                        .font(.caption)
                    if !connection.splitFallbacks.isEmpty {
                        DisclosureGroup("나눠 보내지 않고 그대로 전달한 연결 \(connection.splitFallbacks.reduce(0) { $0 + $1.count })개") {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(connection.splitFallbacks) { f in
                                    Text("\(f.host)\(f.count > 1 ? " ×\(f.count)" : ""): \(f.reason)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                }

                if connection.enabled {
                    Divider()
                    HStack {
                        Text("차단된 연결").font(.subheadline.bold())
                        Spacer()
                        if !connection.blocked.isEmpty {
                            Button("목록 비우기") { connection.clearBlocked() }
                                .accessibilityLabel("차단된 연결 목록 비우기")
                        }
                    }
                    if connection.blocked.isEmpty {
                        Text("차단된 연결이 없습니다.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        BlockedHostsList(connection: connection)
                        Text("허용은 이번 실행 동안만 유지됩니다. 앱을 다시 열면 처음 상태로 돌아갑니다.")
                            .font(.caption2).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !connection.allowedDomains.isEmpty {
                        DisclosureGroup("이번 세션에 허용된 사이트 \(connection.allowedDomains.count)개") {
                            Text(connection.allowedDomains.joined(separator: ", "))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.caption)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }
}

// MARK: - Login session settings

struct LoginSettingsSection: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var session: SessionManager

    var body: some View {
        GroupBox("전용 로그인") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(session.isAlive ? "로그인 창 열림" : "로그인 창 닫힘",
                          systemImage: session.isAlive ? "person.crop.circle.badge.checkmark" : "person.crop.circle")
                        .font(.subheadline.bold())
                    Spacer()
                    Button("브라우저 열기") { appModel.openLoginWindow() }
                        .accessibilityLabel("앱 안 브라우저 열기")
                    Button("로그인 정보 지우기", role: .destructive) { appModel.clearLoginSession() }
                        .accessibilityLabel("로그인 정보 지우기")
                }
                if session.isAlive && !session.visitedSites.isEmpty {
                    Text("이번에 로그인 창에서 연 사이트: \(session.visitedSites.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("로그인은 앱 안 '브라우저'에서 직접 합니다. 사파리·크롬 등 브라우저의 쿠키나 키체인은 읽지 않으며, 로그인은 이 앱 전용 저장소에 남아 앱을 종료해도 유지되며 '로그인 정보 지우기'로만 지워집니다. 작업에는 그 작업 주소의 사이트 로그인 정보만 전달됩니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("'로그인 창 열림'은 창이 열렸다는 뜻일 뿐, 사이트에 로그인되었다는 확인은 아닙니다. 로그인 여부는 사이트 화면에서 확인해 주세요.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }
}

// MARK: - Popups & Redirection Settings

struct PopupSitePermissionsSection: View {
    @ObservedObject var permissions = PopupSitePermissions.shared
    @Environment(\.bkPalette) var palette
    @State private var inputHost = ""
    @State private var inputError: String?

    var body: some View {
        GroupBox("팝업 및 리디렉션") {
            VStack(alignment: .leading, spacing: 10) {
                Text("한브라에서 팝업을 바로 열 수 있는 사이트를 관리합니다. 허용하지 않은 사이트는 창을 열기 전에 물어봅니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("안내: 다른 주소로 자동 이동하더라도 기존 HTTPS 연결 규칙과 보안 검사는 그대로 적용됩니다. 팝업 창이 열릴 때도 'HTTPS 연결 도움' 등 보안 검사는 똑같이 동작합니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    TextField("예: https://aagag.com/ 또는 aagag.com", text: $inputHost)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addSite() }

                    Button("추가") {
                        addSite()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(inputHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let err = inputError {
                    Text(err)
                        .font(.caption2)
                        .foregroundColor(palette.warnColor)
                }

                Divider()

                HStack {
                    Text("자동 팝업 허용 목록 (\(permissions.allowedHosts.count)개)")
                        .font(.subheadline.bold())
                    Spacer()
                }

                if permissions.allowedHosts.isEmpty {
                    Text("허용된 사이트가 없습니다. 기본적으로 모든 자동 팝업 창이 차단됩니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(permissions.allowedHosts, id: \.self) { host in
                            HStack {
                                Text(host)
                                    .font(.caption.monospaced())
                                Spacer()
                                Button(role: .destructive) {
                                    permissions.remove(host: host)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption2)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .accessibilityLabel("\(host) 허용 삭제")
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func addSite() {
        inputError = nil
        let trimmed = inputHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let result = permissions.add(input: trimmed)
        if result.success {
            inputHost = ""
            inputError = nil
        } else {
            inputError = "유효하지 않거나 모호한 웹 주소입니다. 정확한 HTTP(S) 도메인을 입력해 주세요 (예: https://aagag.com/ 또는 aagag.com)."
        }
    }
}

// MARK: - State Badge View

struct StateBadgeView: View {
    let state: JobState
    @Environment(\.bkPalette) var palette

    var color: Color {
        switch state {
        case .completed: return .green
        case .completedWithSubtitleFailure: return .teal
        case .recording: return palette.dangerColor
        case .downloading, .extracting, .verifying, .publishing, .processing: return palette.accentColor
        case .awaitingSelection: return .purple
        case .queued: return palette.mutedColor
        case .paused: return palette.warnColor
        case .cancelled, .interrupted: return palette.mutedColor
        case .selectionChanged, .verificationIncomplete: return palette.warnColor
        case .failed: return palette.dangerColor
        }
    }

    var body: some View {
        Text(state.displayName)
            .font(.caption2.bold())
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

extension Optional where Wrapped == String {
    var isNilOrEmpty: Bool {
        return self == nil || self?.isEmpty == true
    }
}

#if !HTT_HOST
private struct HideToolbarTitle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.toolbar(removing: .title)
        } else {
            content
        }
    }
}
#endif
