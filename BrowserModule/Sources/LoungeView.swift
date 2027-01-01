import SwiftUI
import AppKit
import WebKit
import ImageIO

/// 화면 글자: 제목은 앱에 담긴 명조(등록되지 않았으면 시스템 글꼴), 나머지는 시스템 글꼴.
enum LoungeType {
    static func serif(_ size: CGFloat) -> Font { .custom("NanumMyeongjo", size: size) }

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = format
        return formatter
    }
    private static let long = formatter("yyyy년 M월 d일 EEEE")
    private static let clock = formatter("a h:mm")
    private static let short = formatter("M월 d일 HH:mm")

    static func longDate(_ date: Date) -> String { long.string(from: date) }
    static func time(_ date: Date) -> String { clock.string(from: date) }
    /// 상대 표현 없이 날짜와 시각을 그대로 보인다.
    static func stamp(_ date: Date) -> String { short.string(from: date) }
    static func stamp(milliseconds: Double) -> String { stamp(Date(timeIntervalSince1970: milliseconds / 1000)) }
}

/// 라운지의 모든 둥근 사각형은 시장 시세 카드의 바깥 모서리를 같이 쓴다.
enum LoungeCorner {
    static let radius: CGFloat = 10
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: radius, style: .continuous) }
}

/// 라운지의 글자 단추: 시스템 단추는 모서리를 정할 수 없어 같은 모서리로 직접 그린다.
struct LoungeButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration, prominent: prominent)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        let prominent: Bool
        @Environment(\.bkPalette) private var palette
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var controlSize

        var body: some View {
            let small = controlSize == .small || controlSize == .mini
            let size: CGFloat = controlSize == .mini ? 10 : (small ? 11 : 13)
            configuration.label
                .font(.system(size: size, weight: prominent ? .semibold : .regular))
                .foregroundStyle(prominent ? palette.onAccentColor : palette.textColor)
                .padding(.horizontal, small ? 8 : 10)
                .padding(.vertical, controlSize == .mini ? 1 : (small ? 3 : 4))
                .background(LoungeCorner.shape.fill(fill))
                .overlay(LoungeCorner.shape.strokeBorder(prominent ? Color.clear : palette.borderColor, lineWidth: 1))
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(LoungeCorner.shape)
        }

        private var fill: Color {
            if prominent { return configuration.isPressed ? palette.accentStrongColor : palette.accentColor }
            return configuration.isPressed ? palette.surface2Color : palette.surfaceColor
        }
    }
}

extension ButtonStyle where Self == LoungeButtonStyle {
    static var lounge: LoungeButtonStyle { LoungeButtonStyle() }
    static var loungeProminent: LoungeButtonStyle { LoungeButtonStyle(prominent: true) }
}

/// 라운지의 한 줄·여러 줄 입력 칸 모양.
private struct LoungeFieldModifier: ViewModifier {
    @Environment(\.bkPalette) private var palette
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .focused($isFocused)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(LoungeCorner.shape.fill(palette.cardColor))
            .overlay(LoungeCorner.shape.strokeBorder(isFocused ? palette.accentColor : palette.borderColor,
                                                     lineWidth: isFocused ? 2 : 1))
    }
}

extension View {
    func loungeField() -> some View { modifier(LoungeFieldModifier()) }
}

/// 두 칸 이상에서 하나를 고르는 줄(시세 접기·기간).
struct LoungeSegmentedPicker<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    @Environment(\.bkPalette) private var palette

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { index in
                let option = options[index]
                let selected = selection == option.value
                Button { selection = option.value } label: {
                    Text(option.title)
                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                        .foregroundColor(selected ? palette.onAccentColor : palette.textColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(LoungeCorner.shape.fill(selected ? palette.accentColor : Color.clear))
                        .contentShape(LoungeCorner.shape)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(LoungeCorner.shape.fill(palette.surfaceColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// 네이티브 라운지: 왼쪽은 하나의 모아보기 원본 화면, 오른쪽은 시계·날씨와 회원이 나눈 즐겨찾기·메모.
/// 두 칸의 경계는 끌어서 옮기고, 두 번 누르면 반반이 된다. 글을 누르면 이 창의 일반 탭으로 열고, 보던 탭은 그대로 둔다.
struct LoungeWorkspaceView: View {
    @ObservedObject var store: LoungeStore
    @ObservedObject var preferences: BrowserPreferences
    @ObservedObject var reader: LoungeReaderHost
    var appearance: AppearanceStore
    /// 라운지를 열 때 보고 있던 페이지(주소는 사용자가 추천·붙이기를 눌러야만 보낸다).
    var currentPage: LoungeLink?
    var openLinks: ([LoungeLink]) -> Void
    var openHana: () -> Void
    /// 사용자의 닫기 동작(Esc·닫기 단추)을 이 창이 처리하게 한다. nil 이면 스토어의 기본 처리(주 창).
    var onUserClose: (() -> Void)? = nil
    /// 라이브위젯이 브라우저와 같은 연결 경로·로그인 저장소로 다시 불러올 때 쓴다.
    var appModel: AppModel
    @ObservedObject private var liveWidgets = LiveWidgetStore.shared
    @AppStorage(LiveWidgetDisplay.defaultsKey, store: HTDBrowserDefaults.standard)
    private var widgetDisplay = LiveWidgetDisplay.shown
    /// ‘배치 편집’ 중인지.
    @State private var isEditingWidgets = false
    @Environment(\.bkPalette) private var palette
    @ObservedObject private var playerController = LoungePpabangPlayerController.shared
    @AppStorage("lounge.readerShare", store: HTDBrowserDefaults.standard) private var readerShare = 0.58
    @State private var dragStartWidth: CGFloat?
    @State private var draggedWidth: CGFloat?
    /// 전환 단추가 화면 위로 넘어가면 같은 자리 맨 위에 붙여 둔다.
    @State private var isPaneSwitchPinned = false
    @State private var paneSwitchSpan = CGRect.zero
    @State private var paneScroll = LoungePaneScrollKeeper()

    private static let viewportSpace = "LoungeViewport"

    /// 모아보기 문서 안의 카드 여백과 같은 값: 첫 카드의 위치와 창 가장자리·경계 양쪽 간격을 맞춘다.
    private static let sidePadding = CGFloat(LoungeReaderHost.paneInset)
    private static let sideTopPadding = CGFloat(LoungeReaderHost.paneTopInset)
    private static let bottomPadding: CGFloat = 18
    private static let twoColumnWidth: CGFloat = 740
    private static let minReaderWidth: CGFloat = 400
    private static let minSideWidth: CGFloat = 300
    private static let handleWidth: CGFloat = 10
    private static let topAnchorID = "LoungeScrollTopAnchor"
    private static let bottomAnchorID = "LoungeScrollBottomAnchor"

    var body: some View {
        GeometryReader { geometry in
            let canvasWidth = geometry.size.width
            let widgetDocking = docking(canvasWidth: canvasWidth)
            // 두 지면의 넥서스는 왼쪽을 바깥 스크롤 밖에 두어 창 높이에 맞추고, 바깥 스크롤은 오른쪽만 맡는다.
            let fixedWidth = fixedRoundtableWidth(canvasWidth)
            let scrollWidth = fixedWidth.map { max(0, canvasWidth - $0 - Self.handleWidth) } ?? canvasWidth
            // 스크롤 막대를 늘 보이는 설정에서는 스크롤 화면이 막대만큼 넓어지므로, 왼쪽에 맞춰 제목 줄이 밀리지 않게 한다.
            VStack(alignment: .leading, spacing: 0) {
                if fixedWidth != nil { headerRows.frame(width: canvasWidth) }
                HStack(alignment: .top, spacing: 0) {
                    if let fixedWidth {
                        roundtableColumn(width: fixedWidth)
                        splitHandle(width: fixedWidth, total: canvasWidth)
                            .frame(maxHeight: .infinity)
                            .padding(.top, 8)
                    }
                    // 오른쪽 지면이 다시 만들어지지 않게 스크롤 화면은 두 보기에서 같은 자리를 지킨다.
                    ScrollViewReader { proxy in
                        ScrollView(.vertical) {
                            VStack(spacing: 0) {
                                Color.clear.frame(height: 0).id(Self.topAnchorID)
                                    .background(LoungePaneScrollAnchor(keeper: paneScroll, isContentTop: true))
                                if fixedWidth == nil { headerRows }
                                content(widgetDocking, width: canvasWidth, viewportHeight: geometry.size.height)
                                Color.clear.frame(height: 0).id(Self.bottomAnchorID)
                            }
                            .frame(width: scrollWidth)
                            .frame(minHeight: fixedWidth == nil ? geometry.size.height : 0, alignment: .top)
                            .background(palette.bgColor)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .coordinateSpace(.named(Self.viewportSpace))
                        .overlay(alignment: .topLeading) { if fixedWidth == nil { pinnedPaneSwitch } }
                        .onChange(of: store.composeRequest) { _, _ in
                            let target = store.recommendation != nil ? LoungeCommunityColumn.recommendAnchor : LoungeCommunityColumn.memoAnchor
                            withAnimation { proxy.scrollTo(target, anchor: .center) }
                        }
                    }
                }
                .frame(maxHeight: .infinity, alignment: .top)
            }
            .frame(width: canvasWidth, height: geometry.size.height, alignment: .topLeading)
            // 오른쪽 버튼 제스처에 라운지 화면임을 알린다. 라운지에서 못 하는 동작은 안내만 한다.
            .overlay(
                BrowserPageGestureOverlay(
                    surface: .lounge,
                    targetModel: { [weak appModel] in appModel?.displayedBrowser },
                    isSurfaceVisible: { [weak appModel] in
                        guard let app = appModel else { return false }
                        return app.isLoungePresented && !app.isTabOverviewPresented
                    }
                )
                .allowsHitTesting(false)
            )
        }
        .background(palette.bgColor)
        .contentShape(Rectangle())
        .foregroundColor(palette.textColor)
        .onExitCommand { if isEditing { isEditingWidgets = false } else { closeFromUser() } }
        .onChange(of: canEditWidgets) { _, can in if !can { isEditingWidgets = false } }
        .onAppear {
            reader.apply(theme: appearance.palette.id, backgroundColor: NSColor(palette.bgColor))
            reader.openArticles = openLinks
            reader.onSessionExpired = { [weak store] in
                guard let store else { return }
                Task { await store.refresh(force: true) }
            }
            playerController.loadIfNeeded()
        }
        .onChange(of: appearance.palette.id) { _, id in
            reader.apply(theme: id, backgroundColor: NSColor(palette.bgColor))
        }
        .onChange(of: palette.bgColor) { _, next in
            reader.apply(theme: appearance.palette.id, backgroundColor: NSColor(next))
        }
    }

    private func closeFromUser() {
        if let onUserClose { onUserClose() } else { store.onUserClose?() }
    }

    private var showsWidgets: Bool { widgetDisplay == .shown }
    private var canEditWidgets: Bool { showsWidgets && !liveWidgets.widgets.isEmpty }
    private var isEditing: Bool { isEditingWidgets && canEditWidgets }

    private func docking(canvasWidth: CGFloat) -> LiveWidgetDocking {
        LiveWidgetDocking(appModel: appModel, openLinks: openLinks, canvasWidth: canvasWidth,
                          isVisible: showsWidgets,
                          isEditing: Binding(get: { isEditing }, set: { isEditingWidgets = $0 }))
    }

    private func widgetBar(_ text: String, color: Color, fill: Color) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Self.sidePadding)
            .padding(.vertical, 6)
            .background(fill)
    }

    @ViewBuilder private var headerActionItems: some View {
        if store.session == .signedIn, let account = store.account {
            Text("\(account.name)님").font(.caption).foregroundColor(palette.mutedColor)
        }

        HStack(spacing: 6) {
            LiveWidgetControl(display: $widgetDisplay)
            if canEditWidgets {
                Button("자동 정렬") { liveWidgets.autoArrange() }
                    .buttonStyle(.lounge)
                    .controlSize(.small)
                    .help("자리와 순서는 그대로 두고 라이브위젯의 폭을 줄에 맞춰 정렬합니다")
                    .accessibilityLabel("라이브위젯 자동 정렬")
            }
            if isEditing {
                Button("완료") { isEditingWidgets = false }
                    .buttonStyle(.loungeProminent)
                    .controlSize(.small)
                    .help("배치 편집을 마칩니다 (Esc)")
            } else if canEditWidgets {
                Button("배치 편집") { isEditingWidgets = true }
                    .buttonStyle(.lounge)
                    .controlSize(.small)
                    .help("라이브위젯의 자리·순서·크기를 바꿉니다")
            }
        }

        HStack(spacing: 6) {
            Button {
                reader.retryIfFailed()
                LoungeFXStore.shared.refresh(force: true)
                NotificationCenter.default.post(name: .loungeCommodityRefresh, object: nil)
                refreshLoungeSales(appModel: appModel)
                Task { await store.refresh(force: true) }
            } label: {
                if store.isRefreshing {
                    ProgressView().controlSize(.small).frame(width: 22, height: 22)
                } else {
                    Image(systemName: "arrow.clockwise").frame(width: 22, height: 22)
                }
            }
            .buttonStyle(.plain)
            .help("라운지 새로 고침")
            .accessibilityLabel("라운지 새로 고침")
            Button("라운지 닫기") { closeFromUser() }
                .buttonStyle(.lounge)
                .controlSize(.small)
                .help("라운지를 닫고 보던 탭으로 돌아갑니다. 열린 탭이 없으면 새 탭을 엽니다 (Esc)")
        }
    }

    @ViewBuilder private var weatherActions: some View {
        ViewThatFits(in: .horizontal) { 
            HStack(spacing: 8) {
                headerActionItems
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .trailing, spacing: 4) {
                headerActionItems
            }
        }
    }

    /// 제목 줄과 그 아래 알림 줄.
    @ViewBuilder private var headerRows: some View {
        masthead
        if let notice = store.notice { noticeBar(notice) }
        if showsWidgets, let problem = liveWidgets.storageProblem {
            widgetBar(problem, color: palette.dangerColor, fill: palette.dangerSoftColor)
        }
        if isEditing {
            widgetBar("배치 편집 중: 카드를 끌어 자리와 순서를 바꿉니다. 크기 조절 손잡이도 끌 수 있습니다. (Esc: 완료)",
                      color: palette.textColor, fill: palette.accentSoftColor)
        }
    }

    private var masthead: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .trailing) {
                HStack(spacing: 6) {
                    Image(systemName: "sofa")
                        .font(LoungeType.serif(31).weight(.bold))
                        .accessibilityHidden(true)
                    Text("라운지")
                        .font(LoungeType.serif(28).weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                }
                .frame(maxWidth: .infinity, alignment: .center)
            
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(LoungeType.longDate(context.date))
                        .font(LoungeType.serif(12))
                        .foregroundColor(palette.mutedColor)
                }
            }
            .padding(.horizontal, Self.sidePadding)
            .frame(height: 52)
        
            // 두 지면을 보일 때는 날씨 제목 줄에 같은 단추가 있다.
            if store.session == .signedOut || store.session == .unreachable {
                weatherActions
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, Self.sidePadding)
            }
        
            Rectangle()
                .fill(palette.borderColor)
                .frame(height: 1)
                .padding(.horizontal, Self.sidePadding)
        }
        .background(palette.cardColor)
    }

    private func noticeBar(_ notice: LoungeStore.Notice) -> some View {
        HStack(spacing: 8) {
            Text(notice.text)
                .font(.caption)
                .foregroundColor(notice.isError ? palette.dangerColor : palette.textColor)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { store.dismissNotice() } label: { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.plain)
                .accessibilityLabel("알림 닫기")
        }
        .padding(.horizontal, Self.sidePadding)
        .padding(.vertical, 6)
        .background(notice.isError ? palette.dangerSoftColor : palette.accentSoftColor)
    }

    @ViewBuilder
    private func content(_ docking: LiveWidgetDocking, width: CGFloat, viewportHeight: CGFloat) -> some View {
        switch store.session {
        // 확인 중에도 처음부터 최종 두 지면에 놓는다. 한 갈래이므로 확인이 끝나도 위젯 카드는 다시 붙지 않는다.
        // 계정의 글(모아보기·즐겨찾기·메모)은 확인이 끝난 뒤에만 보인다.
        case .checking, .signedIn:
            splitContent(docking, width: width, viewportHeight: viewportHeight)
        case .signedOut:
            statusContent(docking, width: width) {
                Text("놀이터에 로그인하면 라운지를 볼 수 있습니다.").font(LoungeType.serif(17))
                Text("로그인은 앱 설정의 ‘놀이터’에서 합니다.").font(.caption).foregroundColor(palette.mutedColor)
                HStack {
                    Button("앱 설정 열기") { HTDHostExport.shared.openPlaygroundSettings() }.buttonStyle(.loungeProminent)
                    Button("다시 확인") { Task { await store.refresh(force: true) } }.buttonStyle(.lounge)
                }
            }
        case .unreachable:
            statusContent(docking, width: width) {
                Text("하나 서버에 연결하지 못했습니다.").font(LoungeType.serif(17))
                Text("네트워크와 하나 화면이 열리는지 확인해 주세요.").font(.caption).foregroundColor(palette.mutedColor)
                HStack {
                    Button("다시 시도") { Task { await store.refresh(force: true) } }.buttonStyle(.loungeProminent)
                    Button("하나 열기", action: openHana).buttonStyle(.lounge)
                }
            }
        }
    }

    private func splitReaderWidth(_ width: CGFloat) -> CGFloat {
        Self.readerWidth(draggedWidth ?? (width - Self.handleWidth) * readerShare, total: width)
    }

    /// 두 지면에서 넥서스를 볼 때의 왼쪽 폭. 모아보기·한 줄 배치·로그인 전에는 nil.
    private func fixedRoundtableWidth(_ width: CGFloat) -> CGFloat? {
        guard reader.showsRoundtable, width >= Self.twoColumnWidth,
              store.session == .signedIn, store.account != nil else { return nil }
        return splitReaderWidth(width)
    }

    /// 넥서스의 왼쪽 지면: 브리핑·전환·대화·입력창을 창 높이 안에 담는다. 스크롤은 대화 목록이 맡는다.
    /// 시세·위젯은 모아보기에서 본다.
    private func roundtableColumn(width: CGFloat) -> some View {
        readerPane(viewportHeight: nil)
            .padding(.horizontal, Self.sidePadding)
            .padding(.top, 8)
            .padding(.bottom, Self.bottomPadding)
            .frame(width: width)
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()
    }

    /// 원래 좌우 지면을 복원하고, 바깥 라운지 스크롤 하나로 두 지면을 함께 움직인다.
    /// 넥서스의 두 지면에서는 왼쪽이 `roundtableColumn` 으로 나가고 여기에는 오른쪽만 남는다.
    @ViewBuilder
    private func splitContent(_ docking: LiveWidgetDocking, width: CGFloat, viewportHeight: CGFloat) -> some View {
        Group {
            if width >= Self.twoColumnWidth {
                let readerWidth = splitReaderWidth(width)
                let communityWidth = max(0, width - readerWidth - Self.handleWidth - Self.sidePadding * 2)
                let isFixed = fixedRoundtableWidth(width) != nil
                HStack(alignment: .top, spacing: 0) {
                    if !isFixed {
                        readerColumn(width: readerWidth, docking: docking, viewportHeight: viewportHeight)
                            .frame(width: readerWidth)
                        splitHandle(width: readerWidth, total: width)
                    }
                    community(availableWidth: communityWidth, docking: docking)
                        .padding(.horizontal, Self.sidePadding)
                        .padding(.bottom, Self.bottomPadding)
                        .frame(width: communityWidth + Self.sidePadding * 2, alignment: .topLeading)
                }
                .frame(width: isFixed ? communityWidth + Self.sidePadding * 2 : width, alignment: .topLeading)
                .padding(.top, 8)
            } else {
                let contentWidth = max(0, width - Self.sidePadding * 2)
                VStack(alignment: .leading, spacing: 14) {
                    readerColumn(width: width, docking: docking, viewportHeight: viewportHeight)
                    community(availableWidth: contentWidth, docking: docking)
                        .padding(.horizontal, Self.sidePadding)
                        .padding(.top, Self.sideTopPadding)
                        .padding(.bottom, Self.bottomPadding)
                }
                .frame(width: width, alignment: .topLeading)
                .padding(.top, 8)
            }
        }
    }

    private static func readerWidth(_ wanted: CGFloat, total: CGFloat) -> CGFloat {
        max(minReaderWidth, min(total - minSideWidth - handleWidth, wanted)).rounded()
    }

    private func splitHandle(width: CGFloat, total: CGFloat) -> some View {
        PlannerNativeResizeDivider(
            onBegan: { dragStartWidth = width },
            onChanged: { delta in
                if let start = dragStartWidth { draggedWidth = Self.readerWidth(start + delta, total: total) }
            },
            onEnded: { delta in
                if let start = dragStartWidth, delta != 0 {
                    readerShare = Double(Self.readerWidth(start + delta, total: total) / (total - Self.handleWidth))
                }
                dragStartWidth = nil
                draggedWidth = nil
            },
            separatorColor: palette.border,
            accessibilityName: "라운지 모아보기 너비 조절",
            onDoubleClick: {
                dragStartWidth = nil
                draggedWidth = nil
                readerShare = 0.5
            })
            .frame(width: Self.handleWidth)
            .help("끌어서 모아보기와 나눔의 폭을 바꿉니다. 두 번 누르면 반반이 됩니다")
    }

    /// 왼쪽 지면: 시세(한통 매출 포함) 아래에 모아보기를 이어 배치한다.
    private func readerColumn(width: CGFloat, docking: LiveWidgetDocking, viewportHeight: CGFloat) -> some View {
        let leadingPadding = Self.sidePadding
        let trailingPadding = Self.sidePadding
        let innerWidth = max(0, width - leadingPadding - trailingPadding)
        return VStack(alignment: .leading, spacing: 10) {
            LiveWidgetDockView(slot: .readerTop, columnWidth: innerWidth, docking: docking)
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
            LoungeMarketPanel(appModel: appModel, lounge: store)
                .equatable()
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
            LiveWidgetDockView(slot: .readerBottom, columnWidth: innerWidth, docking: docking)
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
            readerPane(viewportHeight: viewportHeight)
                .padding(.leading, leadingPadding)
                .padding(.trailing, trailingPadding)
                .padding(.top, 4)
                .padding(.bottom, Self.bottomPadding)
        }
        .frame(width: width, alignment: .topLeading)
    }

    /// `viewportHeight` 가 nil 이면 바깥 스크롤 없이 남는 높이를 넥서스가 채운다.
    @ViewBuilder
    private func readerPane(viewportHeight: CGFloat?) -> some View {
        if store.session == .signedIn, let account = store.account {
            let switchTop = reader.switchOffset ?? 0
            VStack(spacing: 8) {
                // 브리핑 아래 자리가 생기기 전(불러오는 중·실패)에는 전환을 지면 위에 둔다.
                if reader.switchOffset == nil { paneSwitch }
                // 모아보기 원본 화면 하나가 두 보기의 브리핑을 맡으므로 다시 불러오지 않는다.
                LoungeReaderPane(host: reader, appearance: appearance, account: account.key) { paneSwitch }
                if reader.showsRoundtable {
                    LoungeRoundtablePane(host: reader.roundtable, appearance: appearance, account: account.key,
                                         height: viewportHeight.map { max(440, $0 - LoungePaneSwitch.height - 20) })
                }
            }
            .onGeometryChange(for: Bool.self) { proxy in
                guard viewportHeight != nil else { return false }
                let frame = proxy.frame(in: .named(Self.viewportSpace))
                return frame.minY + switchTop < 0 && frame.maxY > LoungePaneSwitch.height * 2
            } action: { isPaneSwitchPinned = $0 }
            // 창 높이 배치의 지면이 사라질 때 모아보기의 고정 상태를 지우지 않는다.
            .onDisappear { if viewportHeight != nil { isPaneSwitchPinned = false } }
        }
    }

    private var paneSwitch: some View {
        LoungePaneSwitch(showsRoundtable: reader.showsRoundtable, select: selectPane)
            .background(LoungePaneScrollAnchor(keeper: paneScroll))
            .accessibilityHidden(isPaneSwitchPinned)
            .onGeometryChange(for: CGRect.self) { proxy in
                let frame = proxy.frame(in: .named(Self.viewportSpace))
                return CGRect(x: frame.minX, y: 0, width: frame.width, height: 0)
            } action: { paneSwitchSpan = $0 }
    }

    @ViewBuilder private var pinnedPaneSwitch: some View {
        if isPaneSwitchPinned, store.session == .signedIn {
            LoungePaneSwitch(showsRoundtable: reader.showsRoundtable, select: selectPane)
                .frame(width: paneSwitchSpan.width)
                .padding(.vertical, 4)
                .background(palette.bgColor)
                .offset(x: paneSwitchSpan.minX)
        }
    }

    private func selectPane(_ roundtable: Bool) {
        guard roundtable != reader.showsRoundtable else { return }
        if roundtable {
            // 전환이 이미 보이면 화면을 움직이지 않아 브리핑이 그대로 남는다.
            paneScroll.willShowRoundtable(align: isPaneSwitchPinned)
        } else {
            paneScroll.willShowReader()
        }
        reader.showsRoundtable = roundtable
    }

    private func community(availableWidth: CGFloat, docking: LiveWidgetDocking) -> some View {
        LoungeCommunityColumn(store: store, preferences: preferences, playerController: playerController,
                              availableWidth: availableWidth, currentPage: currentPage, openLinks: openLinks,
                              docking: docking, headerActions: { AnyView(self.weatherActions) })
    }

    private func statusContent<Content: View>(_ docking: LiveWidgetDocking, width: CGFloat,
                                             @ViewBuilder _ message: () -> Content) -> some View {
        VStack(spacing: 14) {
            VStack(spacing: 12) { message() }
                .frame(maxWidth: .infinity)
                .padding(24)
            if showsWidgets {
                // 로그아웃·연결 실패 화면에서도 카드가 창 전체만큼 커지지 않게 한다.
                ForEach(LiveWidgetSlot.allCases) { slot in
                    LiveWidgetDockView(slot: slot,
                                       columnWidth: max(0, min(Self.twoColumnWidth, width - Self.sidePadding * 2)),
                                       docking: docking)
                        .padding(.horizontal, Self.sidePadding)
                }
            }
        }
    }
}


extension View {
    func loungeSectionHeader(palette: Palette) -> some View {
        self
            .frame(minHeight: 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(palette.borderColor)
                    .frame(height: 1)
            }
    }
}

/// 구획 제목과 얇은 구분선.
struct LoungeSectionTitle: View {
    let title: String
    var symbol: String? = nil
    var caption: String = ""
    var showsRule = true
    @Environment(\.bkPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if let symbol {
                        Image(systemName: symbol).font(LoungeType.serif(13).weight(.bold)).accessibilityHidden(true)
                    }
                    Text(title).font(LoungeType.serif(15).weight(.bold)).accessibilityAddTraits(.isHeader)
                }
                Text(caption).font(.caption).foregroundColor(palette.mutedColor)
                Spacer(minLength: 0)
            }
            if showsRule { Rectangle().fill(palette.borderColor).frame(height: 1) }
        }
    }
}

// MARK: - 오른쪽 맨 위: 시계 · 날씨 카드

/// 하나 날씨 카드(`alfred.js`)의 구성(지금 → 시간별 7칸 → 7일)을 지금 한브라 테마와 오른쪽 폭에 맞춰 그린다.
/// 7일은 주말까지 늘 모두 보인다. 없는 값은 만들지 않고 비워 둔다.
private struct LoungeWeatherCard: View {
    @ObservedObject var store: LoungeStore
    var isStacked: Bool
    var openLinks: ([LoungeLink]) -> Void
    @Environment(\.bkPalette) private var palette

    private static let headerTextHorizontalInset: CGFloat = 6

    var body: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 6) {
                if let weather = store.weather {
                    current(weather, now: context.date)
                    if !weather.hours.isEmpty {
                        divider
                        hourly(weather, now: context.date)
                    }
                    if !weather.days.isEmpty {
                        divider
                        weekly(weather, now: context.date)
                    }
                    if weather.hours.isEmpty || weather.days.isEmpty {
                        note("\(weather.hours.isEmpty ? "시간별" : "")\(weather.hours.isEmpty && weather.days.isEmpty ? "·" : "")\(weather.days.isEmpty ? "7일" : "") 예보를 받지 못했습니다.")
                    }
                    Text("\(weather.origin) · \(LoungeType.time(weather.checkedAt)) 확인 · Open-Meteo\(weather.attribution.isEmpty ? "" : " · " + weather.attribution)")
                        .font(.caption2).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Spacer(minLength: 4)
                        locationButton
                    }
                }
                if !store.weatherMessage.isEmpty { note(store.weatherMessage) }
            }
        }
        // 왼쪽 첫 카드(모아보기 조작 줄)와 같은 안쪽 여백·바탕·테두리·모서리.
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: isStacked ? nil : .infinity, alignment: .topLeading)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .contentShape(LoungeCorner.shape)
        // 카드 전체가 기상청 날씨누리를 연다. 내부의 현재 위치 단추는 자기 동작만 실행한다.
        .onTapGesture {
            openLinks([LoungeLink(title: "기상청 날씨누리", url: "https://www.weather.go.kr/w/index.do")])
        }
        .pointerStyle(.link)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("날씨")
    }

    private var locationButton: some View {
        Button(store.isLocating ? "위치 확인 중…" : "현재 위치로 날씨 확인") { Task { await store.useCurrentLocation() } }
            .buttonStyle(LoungeHeaderActionButtonStyle(palette: palette, horizontalInset: Self.headerTextHorizontalInset))
            .disabled(store.isLocating)
            .help("대략적인 위치(약 1km 단위)로 날씨를 조회합니다")
    }

    private var divider: some View { Rectangle().fill(palette.borderColor).frame(height: 1) }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
    }

    private func current(_ weather: LoungeWeather, now: Date) -> some View {
        // 받은 지 오래되었거나 새로 받지 못한 값은 점의 색으로도 알린다.
        let fresh = store.weatherMessage.isEmpty && now.timeIntervalSince(weather.checkedAt) < 3600
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(weather.place).font(.system(size: 12, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .center, spacing: 8) {
                    Text(LoungeWeather.emoji(weather.code, isDay: weather.isDay)).font(.system(size: 24)).accessibilityHidden(true)
                    Text(LoungeWeather.degrees(weather.temperature)).font(.system(size: 24, weight: .semibold)).monospacedDigit()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(weather.label).font(.system(size: 12, weight: .medium)).foregroundColor(palette.text2Color)
                        if let today = weather.days.first, weather.isToday(today, now: now) {
                            Text("최고 \(LoungeWeather.degrees(today.high)) · 최저 \(LoungeWeather.degrees(today.low))")
                                .font(.system(size: 11)).foregroundColor(palette.mutedColor)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 4) {
                locationButton
                HStack(spacing: 5) {
                    Circle().fill(fresh ? palette.successColor : palette.warnColor).frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(weather.observedStamp.isEmpty ? "\(LoungeType.stamp(weather.checkedAt)) 확인" : "\(weather.observedStamp) 기준")
                        .font(.caption2).foregroundColor(palette.mutedColor).lineLimit(1).fixedSize()
                        .accessibilityLabel(fresh ? "" : "갱신 지연")
                }
                .padding(.trailing, Self.headerTextHorizontalInset)
            }
        }
    }

    private func hourly(_ weather: LoungeWeather, now: Date) -> some View {
        HStack(alignment: .top, spacing: 2) {
            ForEach(weather.hours, id: \.time) { hour in
                let label = weather.hourLabel(hour, now: now)
                let chance = hour.precipitation.flatMap { $0 > 0 ? "\($0)%" : nil }
                VStack(spacing: 3) {
                    Text(label).font(.system(size: 11)).foregroundColor(label == "지금" ? palette.textColor : palette.mutedColor)
                    Text(LoungeWeather.emoji(hour.code, isDay: hour.isDay)).font(.system(size: 16))
                    Text(LoungeWeather.degrees(hour.temperature)).font(.system(size: 12, weight: .semibold))
                    // 강수확률 0%·미제공은 원본처럼 비워 둔다.
                    Text(chance ?? " ").font(.system(size: 10, weight: .semibold)).foregroundColor(palette.accentColor)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(label) \(LoungeWeather.label(hour.code)) \(LoungeWeather.degrees(hour.temperature))"
                                    + (hour.precipitation.map { " 강수확률 \($0)%" } ?? ""))
            }
        }
    }

    private func weekly(_ weather: LoungeWeather, now: Date) -> some View {
        // 막대는 받은 7일 전체의 최저·최고를 같은 눈금으로 쓴다.
        let lowest = weather.days.map(\.low).min() ?? 0
        let highest = weather.days.map(\.high).max() ?? 0
        return VStack(alignment: .leading, spacing: 5) {
            ForEach(weather.days, id: \.date) { day in
                dayRow(day, label: weather.dayLabel(day, now: now), scale: lowest...max(highest, lowest + 1))
            }
        }
    }

    private func dayRow(_ day: LoungeWeather.Day, label: String, scale: ClosedRange<Double>) -> some View {
        let span = scale.upperBound - scale.lowerBound
        let from = max(0, min(1, (day.low - scale.lowerBound) / span))
        let to = max(0, min(1, (day.high - scale.lowerBound) / span))
        let chance = day.precipitation.flatMap { $0 > 0 ? "\($0)%" : nil }
        return HStack(spacing: 6) {
            Text(label).font(.system(size: 12, weight: .medium)).frame(width: 28, alignment: .leading)
            Text(LoungeWeather.emoji(day.code, isDay: true)).font(.system(size: 14))
            Text(chance ?? " ").font(.system(size: 10, weight: .semibold)).foregroundColor(palette.accentColor)
                .frame(width: 30, alignment: .leading)
            Text(LoungeWeather.degrees(day.low)).font(.system(size: 12)).foregroundColor(palette.mutedColor)
                .frame(width: 30, alignment: .trailing)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.surface2Color)
                    Capsule()
                        .fill(LinearGradient(colors: [temperatureColor(day.low), temperatureColor(day.high)],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(4, (to - from) * geometry.size.width))
                        .offset(x: min(from * geometry.size.width, geometry.size.width - 4))
                }
            }
            .frame(height: 5)
            .frame(minWidth: 40)
            Text(LoungeWeather.degrees(day.high)).font(.system(size: 12, weight: .semibold))
                .frame(width: 30, alignment: .leading)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) \(LoungeWeather.label(day.code)) 최저 \(LoungeWeather.degrees(day.low)) 최고 \(LoungeWeather.degrees(day.high))"
                            + (day.precipitation.map { " 강수확률 \($0)%" } ?? ""))
    }

    /// 기온의 뜻(추움 → 더움)은 지키고, 밝은·어두운 테마에서 읽히는 색을 쓴다.
    private func temperatureColor(_ celsius: Double) -> Color {
        switch celsius {
        case ..<1: return Palette.color(palette.isDark ? 0x8ab4ff : 0x2f5f9e)
        case ..<10: return Palette.color(palette.isDark ? 0x67d0e0 : 0x1d7482)
        case ..<20: return palette.successColor
        case ..<27: return palette.warnColor
        default: return palette.dangerColor
        }
    }
}

// MARK: - 오른쪽: 시계·날씨, 즐겨찾기, 메모

private struct LoungeCommunityColumn: View {
    static let recommendAnchor = "lounge.recommend"
    static let memoAnchor = "lounge.memo"

    @ObservedObject var store: LoungeStore
    @ObservedObject var preferences: BrowserPreferences
    @ObservedObject var playerController: LoungePpabangPlayerController
    var availableWidth: CGFloat
    var currentPage: LoungeLink?
    var openLinks: ([LoungeLink]) -> Void
    var docking: LiveWidgetDocking
    var headerActions: () -> AnyView

    @Environment(\.bkPalette) private var palette
    @FocusState private var focus: Field?
    @State private var showsLinkField = false
    @State private var shelfNote = ""
    @State private var pendingRemoval: LoungeThread?
    @State private var handledCompose = 0
    @State private var memoFocus = 0
    @State private var isPromoCategoryExpanded = true
    @StateObject private var reorder = LoungeCollectionDragController()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Field: Hashable { case reason }

    var body: some View {
        let isStacked = availableWidth < 592
        let topLayout = isStacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))

        VStack(alignment: .leading, spacing: 18) {
            widgetDock(.sideTop)
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        LoungeSectionTitle(title: "날씨와 음악", symbol: "cloud.sun", showsRule: false)
                            .fixedSize()
                        Spacer(minLength: 6)
                        headerActions().fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        LoungeSectionTitle(title: "날씨와 음악", symbol: "cloud.sun", showsRule: false)
                        headerActions().frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .loungeSectionHeader(palette: palette)
                topLayout {
                    LoungeWeatherCard(store: store, isStacked: isStacked, openLinks: openLinks)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    LoungePpabangPlayerCard(controller: playerController, isStacked: isStacked)
                        .frame(width: isStacked ? nil : 230)
                        .frame(maxWidth: isStacked ? .infinity : nil, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: !isStacked)
            }
            widgetDock(.belowWeather)
            // 계정을 확인하는 동안에는 받아 둔 글을 보이지 않는다.
            switch store.session == .checking ? LoungeStore.Community.loading : store.community {
            case .ready:
                favorites
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("회원들이 나눈 글을 불러오는 중입니다…").font(.caption).foregroundColor(palette.mutedColor)
                }
            case .unsupported:
                unavailable("나눔 공간은 서버 반영을 기다리고 있습니다. 모아보기와 날씨는 지금 사용할 수 있습니다.")
            case .failed(let message):
                unavailable(message)
            }
            widgetDock(.belowFavorites)
            if store.session == .signedIn, case .ready = store.community { memos }
            widgetDock(.sideBottom)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: takeComposeRequest)
        .onChange(of: store.composeRequest) { _, _ in takeComposeRequest() }
        .confirmationDialog("공유를 해제할까요?",
                            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            presenting: pendingRemoval) { thread in
            Button("공유 해제", role: .destructive) {
                pendingRemoval = nil
                Task { await store.remove(thread) }
            }
            Button("취소", role: .cancel) { pendingRemoval = nil }
        } message: { thread in
            Text(thread.replies.isEmpty ? "라운지에서 사라집니다. 내 즐겨찾기는 그대로입니다."
                 : "달린 답글 \(thread.replies.count)개도 함께 사라집니다. 내 즐겨찾기는 그대로입니다.")
        }
    }

    private func widgetDock(_ slot: LiveWidgetSlot) -> some View {
        LiveWidgetDockView(slot: slot, columnWidth: availableWidth, docking: docking)
    }

    private func takeComposeRequest() {
        guard store.composeRequest != handledCompose else { return }
        handledCompose = store.composeRequest
        let reason = store.recommendation != nil
        if !composerDraft.wrappedValue.link.isEmpty { showsLinkField = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if reason { focus = .reason } else { memoFocus += 1 }
        }
    }

    private func unavailable(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LoungeSectionTitle(title: "함께 나누기")
            Text(message).font(.callout).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
            Button("다시 확인") { Task { await store.refresh(force: true) } }.buttonStyle(.lounge).controlSize(.small)
        }
    }

    // MARK: 즐겨찾기 공유

    /// 내가 저장한 순서가 먼저다. 저장한 적이 없거나 새로 올라온 모음은, 같은 작성자의 모음이 이어지도록
    /// 최근 활동 순서에서 작성자별로 모은 순서를 따른다.
    private var collections: [LoungeThread] {
        let all = store.threads.filter { $0.kind == .collection }
        var order: [String] = []
        for thread in all where !order.contains("\(thread.mine)|\(thread.authorName)") {
            order.append("\(thread.mine)|\(thread.authorName)")
        }
        let grouped = order.flatMap { key in all.filter { "\($0.mine)|\($0.authorName)" == key } }
        let byRef = Dictionary(grouped.map { ($0.ref, $0) }, uniquingKeysWith: { first, _ in first })
        var refs = store.collectionLayout.arranged(grouped.map(\.ref))
        // 끄는 동안에는 미리보기 순서를 보인다.
        if let drag = store.collectionDrag { refs = LoungeCollectionLayout(order: drag.order).arranged(refs) }
        return refs.compactMap { byRef[$0] }
    }

    private var favorites: some View {
        let list = collections
        let refs = list.map(\.ref)
        return VStack(alignment: .leading, spacing: 10) {
            LoungeSectionTitle(title: "즐겨찾기 공유", symbol: "bookmark")
            if store.recommendation != nil { recommendationComposer }
            shelf
            promoCategory
            if list.isEmpty {
                Text("아직 나눈 즐겨찾기가 없습니다. 내 분류를 올리면 이름과 함께 보입니다.")
                    .font(.callout).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(list) { thread in
                collection(thread, visible: refs)
                    .frame(maxWidth: .infinity, alignment: .leading)
                .background(LoungeCorner.shape
                    .fill(store.collectionDrag?.ref == thread.ref ? palette.accentSoftColor : Color.clear))
                .background(LoungeCollectionRowProbe(controller: reorder, ref: thread.ref))
            }
        }
        .onDisappear { reorder.cancel() }
    }

    /// 가로 세 줄 손잡이. 마우스로 끌고, 전체 키보드 접근에서는 위·아래 화살표 키, VoiceOver 에서는 동작으로 옮긴다.
    private func dragGrip(_ thread: LoungeThread, visible: [String]) -> some View {
        let enabled = store.savesCollectionLayout
        return Image(systemName: "line.3.horizontal")
        .font(.system(size: 12, weight: .medium))
        .foregroundColor(palette.mutedColor)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityHidden(true)
        .frame(width: 15, height: 18)
        .overlay(LoungeCollectionGrip(
            label: "\(thread.authorName)님의 \(thread.title) 모음 순서 손잡이",
            help: enabled ? "끌어서 순서 바꾸기" : "서버에서 순서를 저장할 수 있을 때 옮길 수 있습니다",
            enabled: enabled,
            press: { event in
                reorder.press(thread.ref, visible: visible, event: event, store: store,
                              animation: reduceMotion ? nil : .easeInOut(duration: 0.18))
            },
            move: { offset in store.moveCollection(thread.ref, by: offset, visible: visible) }))
    }

    /// 마우스 없이 한 칸씩 옮기는 동작(제목의 오른쪽 클릭 메뉴·VoiceOver 동작).
    @ViewBuilder
    private func moveActions(_ ref: String, visible: [String]) -> some View {
        let index = visible.firstIndex(of: ref)
        Button("위로 이동") { store.moveCollection(ref, by: -1, visible: visible) }
            .disabled(!store.savesCollectionLayout || index == 0)
        Button("아래로 이동") { store.moveCollection(ref, by: 1, visible: visible) }
            .disabled(!store.savesCollectionLayout || index == visible.count - 1)
    }

    private var recommendationComposer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let current = store.recommendation {
                Text(current.title).font(LoungeType.serif(14).weight(.semibold))
                Text(current.categoryID == nil ? (current.links.first?.url ?? "")
                     : "링크 \(current.links.count)개를 지금 순서 그대로 올립니다.\(current.skipped > 0 ? " 공개할 수 없는 \(current.skipped)개는 뺐습니다." : "")")
                    .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                if current.categoryID != nil {
                    Text("올린 뒤에도 이 분류의 이름·순서·사이트 변경과 이 Mac에서 직접 넣고 뺀 것이 라운지에 반영됩니다. 동기화로 들어온 항목은 ‘공개’를 눌러야 올라갑니다. ‘공유 해제’로 끝냅니다.")
                        .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                }
                Text("처음 올린 때나 공개 내용(제목·이유·보이는 링크·순서)이 바뀐 때부터 7일이 지나면 라운지에서 내려갑니다. 댓글이나 같은 내용 다시 올리기로는 늘지 않으며, 내 즐겨찾기는 그대로입니다.")
                    .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                TextField("추천하는 이유 (선택)", text: Binding(get: { store.recommendation?.note ?? "" },
                                                          set: { store.recommendation?.note = $0 }), axis: .vertical)
                    .loungeField()
                    .focused($focus, equals: .reason)
                HStack {
                    Button("라운지에 올리기") { Task { await store.submitRecommendation() } }
                        .buttonStyle(.loungeProminent)
                        .controlSize(.small)
                        .disabled(store.sending.contains("recommendation"))
                    Button("취소") { store.cancelRecommendation() }.buttonStyle(.lounge).controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(LoungeCorner.shape.fill(palette.surfaceColor))
        .id(Self.recommendAnchor)
    }

    @ViewBuilder
    private var shelf: some View {
        if let status = store.shelfStatus, let name = status.categoryName {
            let ended = status.binding.expired == true
            if ended {
                expiredNotice("내 공유 분류 ‘\(name)’의 공유 기간(7일)이 끝났습니다.") {
                    Button("다시 공유 (새 7일)") { Task { await store.reshare(status.binding) } }
                        .buttonStyle(.lounge)
                        .controlSize(.small)
                        .disabled(status.shared.isEmpty || store.sending.contains("reshare:\(status.binding.shareID)"))
                }
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Text("즐겨찾기에서 이 분류에 직접 넣은 항목만 최대 9개까지 모두에게 보이고, 빼면 공유도 해제됩니다. 처음 올린 때나 공개 내용이 바뀐 때부터 7일 동안 보입니다.")
                        .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                    ForEach(status.shared) { item in
                        HStack {
                            Text(item.title).font(.caption).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("빼기") { store.removeFromShelf(bookmarkID: item.id) }.buttonStyle(.lounge).controlSize(.mini)
                        }
                    }
                    ForEach(status.overflow) { item in
                        HStack {
                            Text("\(item.title) · 9개 한도로 대기 중 (앞 항목을 빼면 공개됨)").font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                        }
                    }
                    ForEach(status.waiting) { item in
                        HStack {
                            Text("\(item.title) · 이 Mac에서 공개 확인 필요").font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("공개") { Task { await store.approve(status.binding, bookmarkID: item.id) } }.buttonStyle(.lounge).controlSize(.mini)
                        }
                    }
                    if status.blocked > 0 {
                        Text("내부망 주소 등 \(status.blocked)개는 공개하지 않습니다.").font(.caption).foregroundColor(palette.mutedColor)
                    }
                    HStack {
                        TextField("이 분류를 고른 이유 (선택)", text: $shelfNote)
                            .loungeField()
                            .onAppear { shelfNote = status.binding.note ?? "" }
                            .onChange(of: status.binding.account) { _, _ in shelfNote = status.binding.note ?? "" }
                        Button("저장") { store.setShelfNote(shelfNote) }
                            .buttonStyle(.lounge)
                            .controlSize(.small)
                            .disabled(shelfNote == (status.binding.note ?? ""))
                    }
                }
                .padding(.top, 6)
            } label: {
                Text("내 공유 분류 ‘\(name)’ · \(status.shared.count)개 \(ended ? "· 공유 기간 끝남" : "공유")\(status.pending ? " · 반영 대기" : "")")
                    .font(.caption.weight(.semibold))
            }
        }
        ForEach(store.expiredLinks, id: \.binding.shareID) { status in
            expiredNotice("내 분류 ‘\(status.categoryName ?? "삭제됨")’의 공유 기간(7일)이 끝났습니다.") {
                Button("다시 올리기…") { store.recommendCategory(categoryID: status.binding.categoryID) }
                    .buttonStyle(.lounge)
                    .controlSize(.small)
                Button("안내 지우기") { store.forgetExpired(status.binding) }
                    .buttonStyle(.link).font(.caption)
            }
        }
        if let problem = store.shelfProblem {
            Text(problem).font(.caption).foregroundColor(palette.dangerColor).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func expiredNotice<Actions: View>(_ text: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) { actions() }
        }
    }

    private static let sharedCollectionColumns = [
        GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 10, alignment: .top)
    ]

    /// 모음 하나: DisclosureGroup 화살표 다음에 손잡이와 제목을 두고, 사이트마다 즐겨찾기와 같은 카드를 둔다.
    private func collection(_ thread: LoungeThread, visible: [String]) -> some View {
        let links = LoungeLinkPolicy.openable(thread.links)
        let open = Binding(get: { !store.collapsedCollections.contains(thread.ref) },
                           set: { store.setCollection(thread.ref, collapsed: !$0) })
        let author = thread.mine ? "\(thread.authorName) (나)" : thread.authorName
        return DisclosureGroup(isExpanded: open) {
            VStack(alignment: .leading, spacing: 8) {
                // 올린 사람이 정한 순서가 읽는 순서다.
                LazyVGrid(columns: Self.sharedCollectionColumns,
                          alignment: .leading, spacing: 10) {
                    ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                        siteCard(link)
                    }
                }
                if thread.mine { connection(thread) }
            }
            .padding(.top, 8)
        } label: {
            // 넓으면 한 줄, 좁거나 칸이 모자라면 오른쪽 올린이·시각·동작을 같은 순서로 세로로 쌓는다.
            ViewThatFits(in: .horizontal) {
            collectionHeader(thread, links: links, author: author, open: open, visible: visible, compact: false)
                collectionHeader(thread, links: links, author: author, open: open, visible: visible, compact: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, 4)
    }

    /// 모음 머리줄: 제목·사이트 수 단추만 접고 펴며, 오른쪽 끝의 동작은 각각 따로 누른다.
    private func collectionHeader(_ thread: LoungeThread, links: [LoungeLink], author: String,
                                  open: Binding<Bool>, visible: [String], compact: Bool) -> some View {
        let trailing = compact ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            dragGrip(thread, visible: visible)
            Button { open.wrappedValue.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(thread.title).font(LoungeType.serif(13.5).weight(.bold)).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("\(links.count)곳").font(.caption2.bold()).foregroundColor(palette.mutedColor)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(palette.surfaceColor))
                        .fixedSize()
                }
                // 이상적인 폭을 정해 두어 긴 제목은 남은 폭 안에서 줄을 바꾼다.
                .frame(minWidth: 90, idealWidth: compact ? 90 : 150, maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(author)님의 \(thread.title), 사이트 \(links.count)곳")
            .accessibilityValue(open.wrappedValue ? "펼침" : "접힘")
            .accessibilityActions { moveActions(thread.ref, visible: visible) }
            .contextMenu { moveActions(thread.ref, visible: visible) }
            trailing {
                Text(author).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.accentColor)
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    if let remaining = store.remainingLabel(for: thread) {
                        Text(remaining)
                            .font(.caption2)
                            .foregroundColor(palette.mutedColor)
                    }
                }
                if links.count > 1 {
                    Button("한 번에 열기") { openLinks(links) }
                        .buttonStyle(.link)
                        .help("이 모음을 올린 순서대로 새 탭에 열고 첫 글을 보입니다")
                }
                if thread.mine {
                    Button("공유 해제") { pendingRemoval = thread }.buttonStyle(.link)
                } else {
                    copyAction(thread, author: author)
                }
            }
            .font(.caption)
            .lineLimit(1)
            .fixedSize()
        }
    }

    /// 다른 회원의 모음 전체를 내 즐겨찾기로 복사한다. 담은 분류가 남아 있으면 담았다고만 알린다.
    @ViewBuilder
    private func copyAction(_ thread: LoungeThread, author: String) -> some View {
        if let name = store.copiedCategoryName(thread) {
            Label("담음", systemImage: "checkmark")
                .font(.caption2).foregroundColor(palette.mutedColor).fixedSize()
                .help("내 즐겨찾기 ‘\(name)’ 분류에 담았습니다")
                .accessibilityLabel("\(author)님의 \(thread.title), 내 즐겨찾기에 담음")
        } else {
            Button("담기") { Task { await store.copyCollection(thread) } }
                .buttonStyle(.lounge)
                .controlSize(.mini)
                .fixedSize()
                .disabled(store.sending.contains("copy:\(thread.ref)"))
                .help("이 모음 전체를 내 즐겨찾기의 새 분류로 복사합니다. 원본과 연결하지 않습니다.")
                .accessibilityLabel("\(author)님의 \(thread.title) 모음을 내 즐겨찾기에 담기")
        }
    }

    /// 내가 올린 모음의 공개 승인·재연결 동작만 보인다(수동 상태 설명과 9개 한도 대기 줄은 숨김).
    @ViewBuilder
    private func connection(_ thread: LoungeThread) -> some View {
        if store.isShelfShare(thread) {
            EmptyView()
        } else if let status = store.linkStatus(thread),
                  !status.waiting.isEmpty || status.blocked > 0 {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(status.waiting) { item in
                    HStack {
                        Text("\(item.title) · 이 Mac에서 공개 확인 필요").fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("공개") { Task { await store.approve(status.binding, bookmarkID: item.id) } }.buttonStyle(.lounge).controlSize(.mini)
                    }
                }
                if status.blocked > 0 { Text("내부망 주소 등 \(status.blocked)개는 공개하지 않습니다.") }
            }
            .font(.caption)
            .foregroundColor(palette.mutedColor)
            .fixedSize(horizontal: false, vertical: true)
        } else if store.linkStatus(thread) == nil, let category = store.relinkableCategory(thread) {
            Button("‘\(category.name)’ 분류를 계속 반영으로 다시 올리기") { store.recommendCategory(categoryID: category.id) }
                .buttonStyle(.link)
                .font(.caption)
        }
    }

    private var promoCategory: some View {
        let items = LoungePromoAssets.items
        let links = items.map(\.link)
        let visibleItems = isPromoCategoryExpanded ? items : Array(items.prefix(3))
        return VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: $isPromoCategoryExpanded) {
                EmptyView()
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // 고정 분류도 일반 모음의 15pt 손잡이 자리 뒤에서 제목을 시작한다.
                    Color.clear.frame(width: 15, height: 18).accessibilityHidden(true)
                    Button { isPromoCategoryExpanded.toggle() } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("한통도시락")
                                .font(LoungeType.serif(13.5).weight(.bold))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("\(items.count)곳")
                                .font(.caption2.bold())
                                .foregroundColor(palette.mutedColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(palette.surfaceColor))
                                .fixedSize()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("한통도시락, 사이트 \(items.count)곳")
                    .accessibilityValue(isPromoCategoryExpanded ? "펼침" : "접힘")

                    Button("한 번에 열기") { openLinks(links) }
                        .buttonStyle(.link)
                        .font(.caption)
                        .fixedSize()
                        .help("이 모음을 올린 순서대로 새 탭에 열고 첫 글을 보입니다")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            LazyVGrid(columns: Self.sharedCollectionColumns, alignment: .leading, spacing: 10) {
                ForEach(visibleItems) { item in
                    siteCard(item.link, subtitle: item.subtitle, icon: LoungePromoAssets.image(for: item))
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func siteCard(_ link: LoungeLink, subtitle: String? = nil, icon: NSImage? = nil) -> some View {
        BookmarkTileView(item: BookmarkItem(title: link.title, url: link.url, categoryID: nil), categories: [],
                         onOpen: { openLinks([link]) }, onEdit: {}, onDelete: {}, canMoveUp: false, canMoveDown: false,
                         onMoveUp: {}, onMoveDown: {}, onAssignCategory: { _ in }, isReadOnly: true,
                         subtitle: subtitle, icon: icon,
                         cornerRadius: LoungeCorner.radius, iconCornerRadius: LoungeCorner.radius)
            .help(link.url)
    }

    private func linkButton(_ link: LoungeLink) -> some View {
        Button {
            // 다른 사람이 올린 주소도 같은 공개 주소 기준을 통과한 것만 연다.
            guard LoungeLinkPolicy.publicURL(link.url) != nil else { return }
            openLinks([link])
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "link").font(.caption2).foregroundColor(palette.mutedColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(link.title).font(.system(size: 12)).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    if link.title != link.host {
                        Text(link.host).font(.caption2).foregroundColor(palette.mutedColor)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(link.url)
    }

    // MARK: 지금 한마디

    private var memos: some View {
        let threads = store.threads.filter { $0.kind != .collection }
        return VStack(alignment: .leading, spacing: 10) {
            LoungeSectionTitle(title: "지금 한마디", symbol: "bubble.left")
            memoComposer
            if threads.isEmpty {
                Text("아직 메모가 없습니다. 제목이나 링크 없이 한 줄이면 됩니다.")
                    .font(.callout).foregroundColor(palette.mutedColor)
                    .padding(.vertical, 4)
            }
            VStack(alignment: .leading, spacing: 10) {
                ForEach(threads) { thread in
                    memo(thread)
                }
            }
        }
    }

    private var composerDraft: Binding<LoungeStore.Draft> {
        Binding(get: { store.postEdit?.draft ?? store.draft },
                set: { if store.postEdit != nil { store.postEdit?.draft = $0 } else { store.draft = $0 } })
    }

    private var memoComposer: some View {
        let draft = composerDraft
        let editing = store.postEdit != nil
        let keptLinks = store.postEdit.map { $0.linkCount > 1 ? $0.linkCount : 0 } ?? 0
        let empty = draft.wrappedValue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let blocked = empty || store.sending.contains("draft")
        let submit = { _ = Task { if await store.submitMemo() { showsLinkField = false } } }
        return VStack(alignment: .leading, spacing: 8) {
            if editing {
                HStack(spacing: 6) {
                    Label("내 한마디 고치기", systemImage: "pencil")
                        .labelStyle(LoungeInlineLabelStyle())
                        .font(.caption.weight(.semibold))
                        .foregroundColor(palette.accentColor)
                    Spacer(minLength: 0)
                    Button("취소") { store.cancelEdit(); showsLinkField = false }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
            LoungeComposeField(text: draft.text, placeholder: "지금의 생각, 겪은 일, 궁금한 것", minHeight: 42,
                               focusRequest: memoFocus, canSubmit: !blocked, onSubmit: submit)
                // 새 글과 고치기는 서로 다른 입력 칸이라 조합 중인 글자가 섞이지 않는다.
                .id(store.postEdit?.id ?? "new")
            if keptLinks > 0 {
                Label("붙어 있는 링크 \(keptLinks)개는 그대로 둡니다.", systemImage: "link")
                    .labelStyle(LoungeInlineLabelStyle())
                    .font(.caption).foregroundColor(palette.mutedColor)
            } else if showsLinkField || !draft.wrappedValue.link.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "link").font(.caption).foregroundColor(palette.mutedColor)
                    TextField("출처 주소 (선택)", text: Binding(get: { draft.wrappedValue.link }, set: {
                        var next = draft.wrappedValue
                        guard next.link != $0 else { return }
                        next.link = $0
                        next.linkTitle = ""
                        draft.wrappedValue = next
                    }))
                    .loungeField()
                    Button {
                        var next = draft.wrappedValue
                        next.link = ""
                        next.linkTitle = ""
                        draft.wrappedValue = next
                        showsLinkField = false
                    } label: { Image(systemName: "xmark.circle.fill").foregroundColor(palette.mutedColor) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("출처 주소 빼기")
                }
                if !draft.wrappedValue.linkTitle.isEmpty {
                    Text(draft.wrappedValue.linkTitle).font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                }
            }
            // 칸이 좁으면 붙이기 단추를 아이콘만 보인다(이름은 도움말·접근성에 남는다).
            ViewThatFits(in: .horizontal) {
                composerActions(draft: draft, keptLinks: keptLinks, editing: editing, blocked: blocked, compact: false, submit: submit)
                composerActions(draft: draft, keptLinks: keptLinks, editing: editing, blocked: blocked, compact: true, submit: submit)
            }
        }
        .padding(10)
        .background(LoungeCorner.shape.fill(palette.surfaceColor))
        .overlay(LoungeCorner.shape.strokeBorder(editing ? palette.accentColor.opacity(0.45) : palette.borderColor, lineWidth: 1))
        .id(Self.memoAnchor)
    }

    private func composerActions(draft: Binding<LoungeStore.Draft>, keptLinks: Int, editing: Bool, blocked: Bool,
                                 compact: Bool, submit: @escaping () -> Void) -> some View {
        let isQuestion = draft.wrappedValue.kind == .question
        return HStack(spacing: 8) {
            Button {
                draft.wrappedValue.kind = isQuestion ? .thought : .question
            } label: {
                Label("질문", systemImage: isQuestion ? "questionmark.circle.fill" : "questionmark.circle")
                    .font(.caption.weight(isQuestion ? .semibold : .regular))
                    .foregroundColor(isQuestion ? palette.accentColor : palette.mutedColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(isQuestion ? palette.accentSoftColor : palette.surface2Color))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help(isQuestion ? "질문 표시 끄기" : "질문으로 표시")
            .accessibilityLabel("질문으로 표시")
            .accessibilityValue(isQuestion ? "켜짐" : "꺼짐")
            if let page = currentPage, keptLinks == 0 {
                attachButton("보던 페이지", name: "보던 페이지 붙이기", icon: "doc.text", compact: compact,
                             help: "보던 페이지 붙이기: \(page.title)") {
                    store.compose(link: page.title, url: page.url)
                    showsLinkField = true
                }
            }
            if keptLinks == 0 && !showsLinkField && draft.wrappedValue.link.isEmpty {
                attachButton("주소 붙이기", name: "주소 붙이기", icon: "link.badge.plus", compact: compact,
                             help: "출처 주소 붙이기") { showsLinkField = true }
            }
            Spacer(minLength: 0)
            Button(action: submit) {
                Label(editing ? "고치기 저장" : "남기기", systemImage: editing ? "checkmark" : "paperplane.fill")
            }
            .buttonStyle(.loungeProminent)
            .controlSize(.small)
            .disabled(blocked)
        }
        .font(.caption)
        .labelStyle(LoungeInlineLabelStyle())
        .lineLimit(1)
    }

    private func attachButton(_ title: String, name: String, icon: String, compact: Bool, help: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if compact {
                    Image(systemName: icon).frame(width: 24, height: 22)
                } else {
                    Label(title, systemImage: icon).padding(.vertical, 4)
                }
            }
            .foregroundColor(palette.accentColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(help)
        .accessibilityLabel(name)
    }

    /// 대화 카드: 올린이·질문 표시·시각·(내 글)고치기·답글, 그리고 본문·링크·답글 계층.
    private func memo(_ thread: LoungeThread) -> some View {
        let draft = replyBinding(thread.ref)
        let cardFill = thread.mine ? palette.accentSoftColor.opacity(0.32) : palette.cardColor
        let cardBorder = thread.mine ? palette.accentColor.opacity(0.28) : palette.borderColor
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        memoAuthor(thread)
                        memoTime(thread)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) { memoAuthor(thread) }
                        memoTime(thread)
                    }
                }
                Spacer(minLength: 0)
                if thread.mine {
                    Button { store.beginEdit(thread) } label: {
                        Image(systemName: "pencil")
                            .font(.caption)
                            .foregroundColor(palette.mutedColor)
                            .frame(width: 24, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("내 한마디 고치기")
                    .accessibilityLabel("내 한마디 고치기")
                }
                Button { draft.wrappedValue.isOpen.toggle() } label: {
                    Label(thread.replies.isEmpty ? "답글" : "답글 \(thread.replies.count)", systemImage: "bubble.left")
                        .labelStyle(LoungeInlineLabelStyle())
                        .font(.caption)
                        .foregroundColor(draft.wrappedValue.isOpen ? palette.accentColor : palette.mutedColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(thread.replies.isEmpty ? "답글 달기" : "답글 \(thread.replies.count)개")
                .accessibilityLabel(thread.replies.isEmpty ? "답글" : "답글 \(thread.replies.count)개")
            }
            Text(thread.text)
                .font(LoungeType.serif(14))
                .lineSpacing(3.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if !thread.links.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(thread.links, id: \.url) { linkButton($0) }
                }
                .padding(.top, 2)
            }
            if !thread.replies.isEmpty || draft.wrappedValue.isOpen {
                replies(thread).padding(.top, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(LoungeCorner.shape.fill(cardFill))
        .overlay(LoungeCorner.shape.strokeBorder(cardBorder, lineWidth: 1))
    }

    @ViewBuilder
    private func memoAuthor(_ thread: LoungeThread) -> some View {
        Text(thread.authorName)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundColor(thread.mine ? palette.accentColor : palette.textColor)
            .fixedSize(horizontal: false, vertical: true)
        if thread.kind == .question {
            Label("질문", systemImage: "questionmark.circle.fill")
                .labelStyle(LoungeInlineLabelStyle())
                .font(.caption2.weight(.semibold))
                .foregroundColor(palette.accentColor)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Capsule().fill(palette.accentSoftColor))
                .fixedSize()
        }
    }

    private func memoTime(_ thread: LoungeThread) -> some View {
        Text(LoungeType.stamp(milliseconds: thread.createdAt))
            .font(.caption2)
            .foregroundColor(palette.mutedColor)
            .fixedSize()
    }

    // MARK: 답글

    private func replyBinding(_ ref: String) -> Binding<LoungeStore.ReplyDraft> {
        Binding(get: { store.replyDrafts[ref] ?? .init() }, set: { store.replyDrafts[ref] = $0 })
    }

    private func replies(_ thread: LoungeThread) -> some View {
        let draft = replyBinding(thread.ref)
        let blocked = draft.wrappedValue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || store.sending.contains("reply:\(thread.ref)")
        let submit = { _ = Task { await store.submitReply(to: thread) } }
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(thread.replies) { reply in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(reply.authorName)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(reply.mine ? palette.accentColor : palette.textColor)
                        Text(LoungeType.stamp(milliseconds: reply.createdAt))
                            .font(.caption2)
                            .foregroundColor(palette.mutedColor)
                        Spacer(minLength: 0)
                        if reply.mine {
                            Button("삭제") { Task { await store.remove(reply, from: thread) } }
                                .buttonStyle(.link)
                                .font(.caption2)
                        }
                    }
                    Text(reply.text)
                        .font(.system(size: 12.5))
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(reply.links, id: \.url) { linkButton($0) }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LoungeCorner.shape.fill(palette.surfaceColor))
            }
            if draft.wrappedValue.isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    LoungeComposeField(text: draft.text, placeholder: "답글: 경험을 나누거나 물어보세요",
                                       canSubmit: !blocked, onSubmit: submit)
                    HStack(spacing: 6) {
                        Image(systemName: "link").font(.caption2).foregroundColor(palette.mutedColor)
                        TextField("참고 주소 (선택)", text: draft.link).loungeField()
                    }
                    HStack {
                        Spacer(minLength: 0)
                        Button("닫기") { draft.wrappedValue.isOpen = false }.buttonStyle(.lounge).controlSize(.small)
                        Button(action: submit) {
                            Label("답글 올리기", systemImage: "paperplane.fill")
                                .labelStyle(LoungeInlineLabelStyle())
                        }
                        .buttonStyle(.loungeProminent)
                        .controlSize(.small)
                        .disabled(blocked)
                    }
                }
                .padding(8)
                .background(LoungeCorner.shape.fill(palette.surfaceColor))
                .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            Rectangle().fill(palette.borderColor).frame(width: 2)
        }
    }
}

private struct LoungePromoCardItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let url: String
    let resource: String
    let ext: String

    var link: LoungeLink { LoungeLink(title: title, url: url) }
}

@MainActor
private enum LoungePromoAssets {
    static let items: [LoungePromoCardItem] = [
        LoungePromoCardItem(
            id: "hantong-store",
            title: "한통스토어",
            subtitle: "5찬 보온식판 보기",
            url: "https://smartstore.naver.com/hantongbox/products/11618841373",
            resource: "tray",
            ext: "jpg"
        ),
        LoungePromoCardItem(
            id: "hantong-instagram",
            title: "한통도시락 인스타그램",
            subtitle: "@hantongbox",
            url: "https://www.instagram.com/hantongbox/",
            resource: "instagram",
            ext: "png"
        ),
        LoungePromoCardItem(
            id: "hantong-youtube",
            title: "한통도시락 유튜브",
            subtitle: "@hantongbox",
            url: "https://www.youtube.com/@hantongbox",
            resource: "youtube",
            ext: "png"
        ),
        LoungePromoCardItem(
            id: "hantong-ttukbaegi",
            title: "한통뚝배기",
            subtitle: "20세트 · 1박스",
            url: "https://smartstore.naver.com/hantongbox/products/4934557164",
            resource: "ttukbaegi",
            ext: "png"
        ),
        LoungePromoCardItem(
            id: "armsone-github",
            title: "GitHub · armsone",
            subtitle: "앱 만드는 비법, 여기 다 풀었어요",
            url: "https://github.com/armsone",
            resource: "armsone",
            ext: "png"
        ),
        LoungePromoCardItem(
            id: "hanstree",
            title: "한스트리",
            subtitle: "갓 지은 앱, 하나 맛보세요",
            url: "https://hanstree.com/",
            resource: "hanstree",
            ext: "png"
        )
    ]

    /// 이 그림을 쓰는 곳은 BookmarkTileView 의 28×28pt 아이콘 칸(.resizable().scaledToFill(), 사각형 클립) 하나뿐이다
    /// (promoCategory 카드와 loungeAccountPhoto). 그 칸이 바뀌면 아래 두 값도 함께 맞춘다.
    static let cardIconPoints: CGFloat = 28
    /// 보호할 최대 화면 배율. 맥의 실제 최대는 2x 이고 4x 까지 잡아도 한 장이 약 50~65KB 라 여유분이 싸다.
    static let maxBackingScale: CGFloat = 4

    /// 카드가 처음 그려질 때 그 카드의 그림만 읽는다(예전에는 첫 접근에서 여섯 장을 한꺼번에 읽었다).
    /// 값이 nil 이면 파일이 없다는 결과도 기억해 같은 파일을 다시 찾지 않는다.
    private static var loadedImages: [String: NSImage?] = [:]

    static func image(for item: LoungePromoCardItem) -> NSImage? {
        if let known = loadedImages[item.id] { return known }
        var image: NSImage?
        if let url = Bundle.main.url(forResource: item.resource, withExtension: item.ext, subdirectory: "LoungePromo") {
            image = cardThumbnail(at: url) ?? NSImage(contentsOf: url)
        }
        if image == nil, item.id == "hanstree" {
            image = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        }
        loadedImages[item.id] = .some(image)
        return image
    }

    /// 28pt 칸을 aspect-fill 로 채우는 데 필요한 만큼만 ImageIO 로 줄여 읽는다.
    /// - 짧은 변이 28pt × maxBackingScale(=112px) 이상이 되도록 긴 변을 정한다(세로 사진도 칸을 모자람 없이 채운다).
    /// - 원본보다 키우지 않는다(작은 아이콘은 원래 크기 그대로).
    /// - EXIF 방향은 WithTransform 으로 반영하고, 원본 전체 디코드는 캐시하지 않는다(ShouldCache=false).
    ///   썸네일만 만들 때 바로 디코드해(CacheImmediately) 그리는 순간에 큰 비트맵이 생기지 않게 한다.
    /// 실패하면 nil 을 돌려 호출한 쪽이 원래 방식(NSImage(contentsOf:))으로 대신한다.
    private static func cardThumbnail(at url: URL) -> NSImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0 else { return nil }
        let longSide = max(width, height)
        let shortSide = min(width, height)
        let neededShort = (cardIconPoints * maxBackingScale).rounded(.up)
        // 짧은 변이 neededShort 가 되는 긴 변. 이미 작으면 원본 크기를 넘지 않게 자른다.
        let maxPixel = min(longSide, (neededShort * longSide / shortSide).rounded(.up))
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixel)
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        // 점 크기는 픽셀 ÷ maxBackingScale: 화면 배율에 맞춰 SwiftUI 가 28pt 로 맞춰 그린다.
        return NSImage(cgImage: cgImage,
                       size: NSSize(width: CGFloat(cgImage.width) / maxBackingScale,
                                    height: CGFloat(cgImage.height) / maxBackingScale))
    }
}

@MainActor
var loungePromoBookmarkURLs: [String] { LoungePromoAssets.items.map(\.url) }

@MainActor
func loungeAccountPhoto(for rawURL: String) -> NSImage? {
    guard let url = URL(string: rawURL),
          let host = url.host?.lowercased(),
          ["www.instagram.com", "instagram.com"].contains(host),
          url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased() == "hantongbox",
          let account = LoungePromoAssets.items.first(where: { $0.id == "hantong-instagram" }) else { return nil }
    return LoungePromoAssets.image(for: account)
}

// MARK: - 공유 모음 끌어 옮기기

/// 손잡이를 누른 뒤의 마우스를 앱 안에서만 따라간다. 붙여넣기판을 쓰지 않아 바깥의 파일·글자는 순서에 끼어들 수 없다.
/// 행이 자리를 바꾸며 손잡이 view 가 옮겨져도 끌기가 끊기지 않도록 이벤트를 여기서 받는다.
@MainActor
private final class LoungeCollectionDragController: ObservableObject {
    private struct Session {
        let ref: String
        let visible: [String]
        let origin: NSPoint
        let animation: Animation?
        weak var window: NSWindow?
        weak var store: LoungeStore?
        var token: UUID?
        /// 마지막으로 자리를 바꾼 상대. 키가 큰 행 위에서 두 자리를 오가지 않게 한다.
        var lastTarget: String?
        var movingDown = false
        /// 자리를 바꾼 방향으로 가장 멀리 간 높이(창 좌표는 위가 +).
        var extremeY: CGFloat = 0
    }

    /// 행의 지금 위치를 읽는 view.
    let rows = NSMapTable<NSString, NSView>.strongToWeakObjects()
    private var session: Session?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    private static let threshold: CGFloat = 3
    private static let reverseDistance: CGFloat = 12
    private static let dropSlack: CGFloat = 24

    func press(_ ref: String, visible: [String], event: NSEvent, store: LoungeStore, animation: Animation?) {
        cancel()
        guard let window = event.window else { return }
        session = Session(ref: ref, visible: visible, origin: event.locationInWindow, animation: animation,
                          window: window, store: store)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .keyDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return consumed ? nil : event
        }
        // 앱·창을 벗어나 놓기를 받지 못할 수 있으면 취소한다.
        for (name, object) in [(NSApplication.didResignActiveNotification, nil as AnyObject?),
                               (NSWindow.didResignKeyNotification, window as AnyObject?)] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }
    }

    func cancel() { finish(commit: false) }

    private func finish(commit: Bool) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        guard let ended = session else { return }
        session = nil
        guard let token = ended.token else { return }
        NSCursor.arrow.set()
        withAnimation(ended.animation) { ended.store?.endCollectionDrag(token, commit: commit) }
    }

    /// 이벤트를 여기서 끝냈으면 true.
    private func handle(_ event: NSEvent) -> Bool {
        guard session != nil else { return false }
        switch event.type {
        case .leftMouseDragged:
            drag(event)
            return session?.token != nil
        case .leftMouseUp:
            // 목록 밖에서 놓으면 원래 순서로 돌아간다.
            let wasDragging = session?.token != nil
            finish(commit: isInsideList(event.locationInWindow))
            return wasDragging
        case .leftMouseDown:
            // 놓기를 놓친 경우.
            cancel()
        case .keyDown:
            // Esc: 끌기만 취소하고 라운지는 닫지 않는다.
            guard event.keyCode == 53, session?.token != nil else { return false }
            cancel()
            return true
        default:
            break
        }
        return false
    }

    private func drag(_ event: NSEvent) {
        guard var current = session, let store = current.store, event.window === current.window else { return }
        let point = event.locationInWindow
        if current.token == nil {
            guard hypot(point.x - current.origin.x, point.y - current.origin.y) >= Self.threshold else { return }
            guard let token = store.beginCollectionDrag(current.ref, visible: current.visible) else { return cancel() }
            current.token = token
            session = current
        }
        guard let token = current.token, store.collectionDrag?.token == token else { return cancel() }
        NSCursor.closedHand.set()
        // 화면 위·아래 끝으로 끌면 목록을 따라 넘긴다.
        row(current.ref)?.enclosingScrollView?.contentView.autoscroll(with: event)

        if current.lastTarget != nil {
            current.extremeY = current.movingDown ? min(current.extremeY, point.y) : max(current.extremeY, point.y)
        }
        let order = store.collectionDrag?.order ?? []
        if let target = order.first(where: { $0 != current.ref && contains($0, point) }) {
            let reversed = current.movingDown ? point.y - current.extremeY > Self.reverseDistance
                : current.extremeY - point.y > Self.reverseDistance
            if target != current.lastTarget || reversed,
               let from = order.firstIndex(of: current.ref), let to = order.firstIndex(of: target) {
                current.lastTarget = target
                current.movingDown = to > from
                current.extremeY = point.y
                withAnimation(current.animation) { _ = store.moveCollectionDrag(token, to: target) }
            }
        } else if contains(current.ref, point) {
            current.lastTarget = nil
        }
        session = current
    }

    private func row(_ ref: String) -> NSView? {
        guard let view = rows.object(forKey: ref as NSString), view.window != nil, view.window === session?.window else { return nil }
        return view
    }

    private func contains(_ ref: String, _ point: NSPoint) -> Bool {
        guard let view = row(ref) else { return false }
        // 스크롤로 가려진 부분은 맞은 것으로 보지 않는다.
        if let clip = view.enclosingScrollView?.contentView, !clip.convert(clip.bounds, to: nil).contains(point) { return false }
        return view.convert(view.bounds, to: nil).contains(point)
    }

    private func isInsideList(_ point: NSPoint) -> Bool {
        let order = session?.store?.collectionDrag?.order ?? []
        let area = order.compactMap { row($0) }.reduce(NSRect.null) { $0.union($1.convert($1.bounds, to: nil)) }
        return !area.isNull && area.insetBy(dx: -Self.dropSlack, dy: -Self.dropSlack).contains(point)
    }
}

/// 행 뒤에 깔아 지금 위치만 알려 준다(클릭은 받지 않는다).
private struct LoungeCollectionRowProbe: NSViewRepresentable {
    let controller: LoungeCollectionDragController
    let ref: String

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView { ProbeView() }

    func updateNSView(_ view: ProbeView, context: Context) {
        controller.rows.setObject(view, forKey: ref as NSString)
    }
}

/// 점 여섯 개 위에 덮어 마우스·키보드·VoiceOver 입력을 받는다.
private struct LoungeCollectionGrip: NSViewRepresentable {
    let label: String
    let help: String
    let enabled: Bool
    let press: (NSEvent) -> Void
    let move: (Int) -> Void

    final class GripView: NSView {
        var enabled = false
        var press: (NSEvent) -> Void = { _ in }
        var move: (Int) -> Void = { _ in }

        override var mouseDownCanMoveWindow: Bool { false }
        override var acceptsFirstResponder: Bool { enabled && NSApp.isFullKeyboardAccessEnabled }
        override var canBecomeKeyView: Bool { acceptsFirstResponder }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { bounds.fill() }
        override func resetCursorRects() {
            if enabled { addCursorRect(bounds, cursor: .openHand) }
        }
        override func mouseDown(with event: NSEvent) {
            if enabled { press(event) }
        }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 126 where enabled: move(-1)
            case 125 where enabled: move(1)
            default: super.keyDown(with: event)
            }
        }
        override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
            guard enabled else { return [] }
            return [("위로 이동", -1), ("아래로 이동", 1)].map { name, offset in
                NSAccessibilityCustomAction(name: name) { [weak self] in
                    self?.move(offset)
                    return true
                }
            }
        }
    }

    func makeNSView(context: Context) -> GripView {
        let view = GripView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.handle)
        return view
    }

    func updateNSView(_ view: GripView, context: Context) {
        let changed = view.enabled != enabled
        view.enabled = enabled
        view.press = press
        view.move = move
        view.toolTip = help
        view.setAccessibilityLabel(label)
        view.setAccessibilityHelp(help)
        view.setAccessibilityEnabled(enabled)
        if changed { view.window?.invalidateCursorRects(for: view) }
    }
}

/// 대화 칸의 아이콘+글자: 기본보다 붙여 좁은 폭을 아낀다.
private struct LoungeInlineLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title
        }
    }
}

/// 여러 줄 입력: Return 은 보내기, Shift+Return 은 줄바꿈. 앱의 SAW 입력 칸과 같은 키 처리를 쓴다.
private struct LoungeComposeField: View {
    @Binding var text: String
    var placeholder: String
    var minHeight: CGFloat = 32
    var focusRequest = 0
    var canSubmit: Bool
    var onSubmit: () -> Void

    @Environment(\.bkPalette) private var palette
    @State private var isFocused = false
    @State private var height: CGFloat = 32

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder).font(.system(size: 13)).foregroundColor(palette.mutedColor)
                    .padding(.horizontal, 2).padding(.vertical, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            SAWNativeTextEditor(text: $text, isFocused: $isFocused, calculatedHeight: $height,
                                textColor: NSColor(palette.textColor), isActive: true,
                                canSubmit: canSubmit, maxHeight: nil, allowsInnerScroll: false,
                                onSubmit: onSubmit)
                .frame(height: max(minHeight, height))
                .accessibilityLabel(placeholder)
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .help("Return 으로 보내고 Shift+Return 으로 줄을 바꿉니다")
        .onChange(of: focusRequest) { _, _ in isFocused = true }
    }
}

// MARK: - 오른쪽 위: 빠방넷 미니 플레이어 카드

private struct LoungePpabangPlayerCard: View {
    @ObservedObject var controller: LoungePpabangPlayerController
    var isStacked: Bool
    @Environment(\.bkPalette) private var palette
    @State private var isCategoryMenuPresented = false

    private var currentFeedAccessibilityValue: String {
        guard let label = controller.currentFeedLabel, !label.isEmpty else { return "선택 안 됨" }
        return label
    }

    private static let controlHeight: CGFloat = 26
    private static let iconButtonWidth: CGFloat = 40
    private static let controlSpacing: CGFloat = 6

    var body: some View {
        let videoAspect: CGFloat = isStacked ? (16.0 / 9.0) : 1.0
        VStack(alignment: .leading, spacing: 8) {
            LoungeSplitFlapClock()

            ZStack {
                // 사용자가 요청하기 전에는 웹뷰 없이 같은 크기의 빈 칸만 둔다.
                Group {
                    if controller.webView != nil {
                        LoungePpabangWebView(controller: controller)
                    } else {
                        LoungeCorner.shape
                            .fill(palette.surfaceColor)
                            .overlay {
                                Text("재생을 누르면 음악을 불러옵니다")
                                    .font(.caption2)
                                    .foregroundColor(palette.mutedColor)
                                    .multilineTextAlignment(.center)
                                    .padding(8)
                            }
                    }
                }
                    .aspectRatio(videoAspect, contentMode: .fit)
                    .clipShape(LoungeCorner.shape)
                    .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))

                if controller.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .padding(6)
                        .background(Circle().fill(palette.cardColor.opacity(0.85)))
                }

                if let errorMessage = controller.errorMessage {
                    VStack(spacing: 6) {
                        Text(errorMessage)
                            .font(.caption2)
                            .foregroundColor(palette.textColor)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                        Button("다시 시도") { controller.reload() }
                            .controlSize(.mini)
                            .buttonStyle(.loungeProminent)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(LoungeCorner.shape.fill(palette.cardColor.opacity(0.94)))
                    .accessibilityElement(children: .contain)
                }
            }
            .aspectRatio(videoAspect, contentMode: .fit)

            HStack(spacing: Self.controlSpacing) {
                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: Self.iconButtonWidth, height: Self.controlHeight)
                }
                .buttonStyle(LoungePlayerControlButtonStyle(palette: palette, isProminent: true))
                .disabled(controller.webView != nil && !controller.isPlayerReady)
                .help(controller.isPlaying ? "일시정지" : "플레이")
                .accessibilityLabel(controller.isPlaying ? "일시정지" : "플레이")
                .accessibilityValue(controller.isPlaying ? "재생 중" : "일시정지")
                .accessibilityHint("재생하거나 일시정지합니다")

                Button {
                    controller.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: Self.iconButtonWidth, height: Self.controlHeight)
                }
                .buttonStyle(LoungePlayerControlButtonStyle(palette: palette, isProminent: false))
                .disabled(!controller.isPlayerReady)
                .help("다음 영상으로 넘어갑니다")
                .accessibilityLabel("넘기기")
                .accessibilityHint("다음 영상으로 넘어갑니다")

                Button {
                    isCategoryMenuPresented.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text(controller.currentFeedLabel.flatMap { $0.isEmpty ? nil : $0 } ?? "카테고리")
                            .font(.caption)
                            .foregroundColor(palette.textColor)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(palette.mutedColor)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, minHeight: Self.controlHeight)
                    .background(LoungeCorner.shape.fill(palette.surfaceColor))
                    .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
                    .contentShape(LoungeCorner.shape)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("카테고리")
                .accessibilityValue(currentFeedAccessibilityValue)
                .accessibilityHint("재생할 피드 카테고리를 고릅니다")
                .popover(isPresented: $isCategoryMenuPresented, arrowEdge: .top) {
                    LoungeCategoryMenuView(
                        feeds: controller.webView == nil ? [] : controller.orderedFeeds,
                        currentFeedID: controller.currentFeedID,
                        loadTitle: controller.webView == nil ? "카테고리 불러오기" : nil,
                        onLoad: {
                            // 불러오기 전의 선택은 재생 없이 사이트만 연다.
                            controller.loadIfNeeded()
                            isCategoryMenuPresented = false
                        },
                        onSelect: { feedID in
                            guard controller.webView != nil,
                                  controller.feeds.contains(where: { $0.id == feedID }) else { return }
                            controller.selectFeed(feedID)
                            isCategoryMenuPresented = false
                        },
                        onReorder: { controller.saveFeedOrder($0) })
                }
                .frame(maxWidth: .infinity, minHeight: Self.controlHeight)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: isStacked ? nil : .infinity, alignment: .topLeading)
        .background(LoungeCorner.shape.fill(palette.cardColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("빠방넷 미니 플레이어")
    }
}

/// 미니 플레이어의 카테고리 선택: 한 줄에 세 개씩 놓는 팝오버. 손잡이를 끌거나 눌러 바로 순서를 바꾼다.
private struct LoungeCategoryMenuView: View {
    typealias Feed = LoungePpabangPlayerController.Feed

    /// 진행 중인 이동. `original`은 취소 때 되돌릴 순서다.
    private struct Move {
        let feed: Feed
        let original: [Feed]
        /// 끌기일 때만 있다(손잡이를 눌러 옮기는 중이면 nil).
        var location: CGPoint?
        var grabOffset: CGSize = .zero
        var isOutside = false
    }

    let feeds: [Feed]
    let currentFeedID: String?
    let loadTitle: String?
    let onLoad: () -> Void
    let onSelect: (String) -> Void
    let onReorder: ([String]) -> Void

    @Environment(\.bkPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var orderedFeeds: [Feed]
    @State private var move: Move?
    /// Esc로 취소한 끌기는 손을 뗄 때까지 다시 시작하지 않는다.
    @State private var ignoresDrag = false
    @GestureState private var isDragging = false
    @FocusState private var focusedID: String?

    private static let columnCount = 3
    private static let rowHeight: CGFloat = 40
    private static let spacing: CGFloat = 8
    private static let visibleRows = 6
    private static let width: CGFloat = 360
    private static let inset: CGFloat = 14
    private static let gridSpace = "loungeCategoryGrid"

    private static var cellWidth: CGFloat {
        (width - inset * 2 - CGFloat(columnCount - 1) * spacing) / CGFloat(columnCount)
    }

    private static var scrollHeight: CGFloat {
        CGFloat(visibleRows) * rowHeight + CGFloat(visibleRows - 1) * spacing + spacing * 2
    }

    init(feeds: [Feed], currentFeedID: String?, loadTitle: String?,
         onLoad: @escaping () -> Void, onSelect: @escaping (String) -> Void,
         onReorder: @escaping ([String]) -> Void) {
        self.feeds = feeds
        self.currentFeedID = currentFeedID
        self.loadTitle = loadTitle
        self.onLoad = onLoad
        self.onSelect = onSelect
        self.onReorder = onReorder
        _orderedFeeds = State(initialValue: feeds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            // 6행 이하는 내용 높이 그대로, 더 긴 목록만 스크롤한다.
            if orderedFeeds.count > Self.columnCount * Self.visibleRows {
                ScrollView(.vertical) {
                    gridContent
                }
                .frame(height: Self.scrollHeight)
            } else {
                gridContent
            }
        }
        .frame(width: Self.width)
        .padding(.top, 10)
        .background { moveShortcuts }
        .onChange(of: feeds) { _, incoming in
            move = nil
            orderedFeeds = incoming
        }
        .onChange(of: isDragging) { _, dragging in
            guard !dragging else { return }
            ignoresDrag = false
            // onEnded 없이 끝난 끌기는 시스템의 입력 중단이므로 저장하지 않는다.
            if move?.location != nil { cancelMove() }
        }
        .onDisappear { move = nil }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(move.map { "‘\($0.feed.label)’ 옮기는 중" } ?? "카테고리")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(palette.textColor)
                .lineLimit(1)
            Spacer(minLength: 6)
            if let move, move.location == nil {
                Button("취소") { cancelMove() }
                    .accessibilityLabel("\(move.feed.label) 이동 취소")
                Button("완료") { commitMove() }
                    .foregroundColor(palette.accentColor)
                    .accessibilityLabel("\(move.feed.label) 이동 완료")
            }
        }
        .buttonStyle(.plain)
        .font(.caption.weight(.semibold))
        .foregroundColor(palette.textColor)
        .frame(height: 28)
        .padding(.horizontal, Self.inset)
    }

    /// 이동 중의 키보드 조작: 방향키로 자리 이동, Return 확정, Esc 취소.
    @ViewBuilder private var moveShortcuts: some View {
        if move != nil {
            Group {
                Button("") { cancelMove() }.keyboardShortcut(.cancelAction)
                if move?.location == nil {
                    Button("") { commitMove() }.keyboardShortcut(.defaultAction)
                    Button("") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                    Button("") { step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                    Button("") { step(-Self.columnCount) }.keyboardShortcut(.upArrow, modifiers: [])
                    Button("") { step(Self.columnCount) }.keyboardShortcut(.downArrow, modifiers: [])
                }
            }
            .opacity(0)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var gridContent: some View {
        if orderedFeeds.isEmpty && loadTitle == nil {
            Text("카테고리를 불러오는 중…")
                .font(.caption)
                .foregroundColor(palette.mutedColor)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight)
                .padding(.horizontal, Self.inset)
                .padding(.vertical, Self.spacing)
        } else {
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cellWidth), spacing: Self.spacing),
                                     count: Self.columnCount),
                      spacing: Self.spacing) {
                if let loadTitle {
                    Button {
                        onLoad()
                    } label: {
                        loadRow(loadTitle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("카테고리 불러오기")
                    .accessibilityHint("플레이어를 열고 카테고리 목록을 엽니다")
                } else {
                    ForEach(orderedFeeds) { feed in
                        feedRow(feed)
                    }
                }
            }
            .coordinateSpace(name: Self.gridSpace)
            .overlay(alignment: .topLeading) { dragPreview }
            .padding(.horizontal, Self.inset)
            .padding(.vertical, Self.spacing)
        }
    }

    private func loadRow(_ title: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(palette.textColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            Image(systemName: "arrow.down")
                .font(.system(size: 10))
                .foregroundColor(palette.mutedColor)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 6)
        .frame(width: Self.cellWidth, height: Self.rowHeight, alignment: .leading)
        .background(LoungeCorner.shape.fill(palette.surfaceColor))
        .overlay(LoungeCorner.shape.strokeBorder(palette.borderColor, lineWidth: 1))
        .contentShape(Rectangle())
    }

    private func leadingMark(_ feed: Feed) -> some View {
        Image(systemName: "checkmark")
            .font(.system(size: 11, weight: .bold))
            .foregroundColor(palette.accentColor)
            .accessibilityHidden(true)
            .opacity(feed.id == currentFeedID ? 1 : 0)
            .frame(width: 20, height: Self.rowHeight)
            .contentShape(Rectangle())
    }

    private func feedLabel(_ feed: Feed, highlighted: Bool) -> some View {
        HStack(spacing: 4) {
            Text(feed.label)
                .font(.system(size: 13, weight: highlighted ? .semibold : .regular))
                .foregroundColor(palette.textColor)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func feedRow(_ feed: Feed) -> some View {
        let isCurrent = feed.id == currentFeedID
        let isMoving = feed.id == move?.feed.id
        let position = (orderedFeeds.firstIndex(of: feed) ?? 0) + 1
        return HStack(spacing: 0) {
            Button {
                if move == nil {
                    beginMove(feed)
                } else if isMoving {
                    commitMove()
                } else {
                    place(at: position - 1)
                }
            } label: {
                leadingMark(feed)
            }
            .buttonStyle(.plain)
            .focused($focusedID, equals: feed.id)
            .focusEffectDisabled()
            .highPriorityGesture(dragGesture(feed))
            .help("끌거나 눌러서 순서 이동")
            .accessibilityLabel("\(feed.label) 순서 이동")
            .accessibilityValue("전체 \(orderedFeeds.count)개 중 \(position)번째")

            Button {
                if move == nil {
                    onSelect(feed.id)
                } else {
                    place(at: position - 1)
                }
            } label: {
                feedLabel(feed, highlighted: isCurrent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(feed.label)
            .accessibilityHint(move == nil ? "이 카테고리를 재생합니다" : "옮기는 항목을 이 자리에 놓습니다")
            .accessibilityValue(isCurrent ? "현재 선택" : "")
            .accessibilityAddTraits(isCurrent ? AccessibilityTraits.isSelected : AccessibilityTraits())
        }
        .frame(width: Self.cellWidth, height: Self.rowHeight)
        .background(LoungeCorner.shape.fill(isCurrent ? palette.accentSoftColor : Color.clear))
        // 끄는 동안 원래 칸은 놓일 자리 표시가 된다.
        .opacity(isMoving && move?.location != nil ? 0.2 : 1)
        .overlay(LoungeCorner.shape.strokeBorder(isMoving ? palette.accentColor : Color.clear,
                                                style: StrokeStyle(lineWidth: 1.5,
                                                                   dash: move?.location == nil ? [] : [4, 3])))
    }

    @ViewBuilder private var dragPreview: some View {
        if let move, let location = move.location {
            HStack(spacing: 0) {
                leadingMark(move.feed)
                feedLabel(move.feed, highlighted: move.feed.id == currentFeedID)
            }
            .frame(width: Self.cellWidth, height: Self.rowHeight)
            .background(LoungeCorner.shape.fill(palette.cardColor))
            .overlay(LoungeCorner.shape.strokeBorder(palette.accentColor, lineWidth: 1.5))
            .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            .offset(x: location.x - move.grabOffset.width, y: location.y - move.grabOffset.height)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func dragGesture(_ feed: Feed) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.gridSpace))
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { value in updateDrag(feed, value: value) }
            .onEnded { _ in
                defer { ignoresDrag = false }
                guard let current = move, current.location != nil else { return }
                if current.isOutside { cancelMove() } else { commitMove() }
            }
    }

    private func updateDrag(_ feed: Feed, value: DragGesture.Value) {
        guard !ignoresDrag else { return }
        if move?.location == nil || move?.feed.id != feed.id {
            if move != nil { cancelMove() }
            guard let index = orderedFeeds.firstIndex(of: feed) else { return }
            let origin = cellOrigin(index)
            move = Move(feed: feed, original: orderedFeeds, location: value.location,
                        grabOffset: CGSize(width: value.startLocation.x - origin.x,
                                           height: value.startLocation.y - origin.y))
        }
        guard var current = move else { return }
        let rows = (orderedFeeds.count + Self.columnCount - 1) / Self.columnCount
        let point = value.location
        let size = CGSize(width: Self.width - Self.inset * 2,
                          height: CGFloat(rows) * (Self.rowHeight + Self.spacing) - Self.spacing)
        current.location = point
        current.isOutside = !CGRect(origin: .zero, size: size).insetBy(dx: -Self.spacing, dy: -Self.spacing)
            .contains(point)
        move = current
        if current.isOutside {
            show(current.original)
        } else {
            let column = min(Self.columnCount - 1,
                             max(0, Int(point.x / (Self.cellWidth + Self.spacing))))
            let row = max(0, Int(point.y / (Self.rowHeight + Self.spacing)))
            show(reordered(current, to: row * Self.columnCount + column))
        }
    }

    private func cellOrigin(_ index: Int) -> CGPoint {
        CGPoint(x: CGFloat(index % Self.columnCount) * (Self.cellWidth + Self.spacing),
                y: CGFloat(index / Self.columnCount) * (Self.rowHeight + Self.spacing))
    }

    private func reordered(_ move: Move, to index: Int) -> [Feed] {
        var result = move.original.filter { $0.id != move.feed.id }
        result.insert(move.feed, at: min(max(0, index), result.count))
        return result
    }

    private func show(_ list: [Feed]) {
        guard list != orderedFeeds else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { orderedFeeds = list }
    }

    private func beginMove(_ feed: Feed) {
        move = Move(feed: feed, original: orderedFeeds)
        focusedID = feed.id
        announce(feed, "이동 시작")
    }

    private func place(at index: Int) {
        guard let current = move else { return }
        let list = reordered(current, to: index)
        guard list != orderedFeeds else { return }
        show(list)
        focusedID = current.feed.id
        announce(current.feed, "이동")
    }

    private func step(_ offset: Int) {
        guard let current = move,
              let index = orderedFeeds.firstIndex(of: current.feed) else { return }
        place(at: index + offset)
    }

    /// 보이는 순서를 확정하고, 바뀐 경우에만 한 번 저장한다.
    private func commitMove() {
        guard let current = move else { return }
        move = nil
        focusedID = current.feed.id
        if orderedFeeds != current.original { onReorder(orderedFeeds.map(\.id)) }
        announce(current.feed, "이동 완료")
    }

    private func cancelMove() {
        guard let current = move else { return }
        if current.location != nil && isDragging { ignoresDrag = true }
        move = nil
        show(current.original)
        focusedID = current.feed.id
        announce(current.feed, "이동 취소")
    }

    private func announce(_ feed: Feed, _ event: String) {
        guard let index = orderedFeeds.firstIndex(of: feed) else { return }
        AccessibilityNotification.Announcement(
            "\(feed.label) \(event), 전체 \(orderedFeeds.count)개 중 \(index + 1)번째").post()
    }
}

struct LoungeHeaderActionButtonStyle: ButtonStyle {
    let palette: Palette
    let horizontalInset: CGFloat
    var font: Font = .caption
    var height: CGFloat? = nil
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(font)
            .foregroundColor(isEnabled ? palette.textColor : palette.mutedColor)
            .padding(.horizontal, horizontalInset)
            .padding(.vertical, height == nil ? 3 : 0)
            .frame(height: height)
            .background(
                LoungeCorner.shape
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            )
            .overlay(
                LoungeCorner.shape
                    .strokeBorder(palette.borderColor.opacity(isEnabled ? 1 : 0.6), lineWidth: 1)
            )
            .contentShape(LoungeCorner.shape)
            .onHover { isHovered = $0 }
            .opacity(isEnabled ? 1 : 0.7)
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if !isEnabled { return palette.surfaceColor.opacity(0.5) }
        if isPressed { return palette.surface2Color }
        if isHovered { return palette.surfaceColor }
        return palette.surfaceColor.opacity(0.65)
    }
}

private struct LoungePlayerControlButtonStyle: ButtonStyle {
    let palette: Palette
    let isProminent: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(foregroundColor)
            .background(
                LoungeCorner.shape
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            )
            .overlay(
                LoungeCorner.shape
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .contentShape(LoungeCorner.shape)
            .onHover { isHovered = $0 }
            .opacity(isEnabled ? 1 : 0.55)
    }

    private var foregroundColor: Color {
        if isProminent { return .white }
        return isEnabled ? palette.textColor : palette.mutedColor
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isProminent {
            if !isEnabled { return palette.accentColor.opacity(0.45) }
            if isPressed { return palette.accentColor.opacity(0.75) }
            if isHovered { return palette.accentColor.opacity(0.9) }
            return palette.accentColor
        }
        if !isEnabled { return palette.surfaceColor.opacity(0.5) }
        if isPressed { return palette.surface2Color }
        if isHovered { return palette.surface2Color.opacity(0.7) }
        return palette.surfaceColor
    }

    private var borderColor: Color {
        isProminent ? palette.accentColor.opacity(isEnabled ? 0.9 : 0.45) : palette.borderColor
    }
}

// MARK: - 스플릿 플랩 시계

private struct LoungeSplitFlapClock: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.bkPalette) private var palette

    private static let tileWidth: CGFloat = 34
    private static let tileHeight: CGFloat = 46

    var body: some View {
        TimelineView(.everyMinute) { context in
            let parts = timeParts(for: context.date)
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Text(parts.period)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(palette.text2Color)
                        .frame(width: 24, alignment: .leading)

                    HStack(spacing: 3) {
                        SplitFlapDigitTile(digit: parts.h1, width: Self.tileWidth, height: Self.tileHeight, reduceMotion: reduceMotion)
                        SplitFlapDigitTile(digit: parts.h2, width: Self.tileWidth, height: Self.tileHeight, reduceMotion: reduceMotion)
                    }

                    VStack(spacing: 6) {
                        Circle()
                            .fill(palette.mutedColor.opacity(0.8))
                            .frame(width: 3, height: 3)
                        Circle()
                            .fill(palette.mutedColor.opacity(0.8))
                            .frame(width: 3, height: 3)
                    }
                    .frame(width: 10)

                    HStack(spacing: 3) {
                        SplitFlapDigitTile(digit: parts.m1, width: Self.tileWidth, height: Self.tileHeight, reduceMotion: reduceMotion)
                        SplitFlapDigitTile(digit: parts.m2, width: Self.tileWidth, height: Self.tileHeight, reduceMotion: reduceMotion)
                    }
                }
                .fixedSize()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                LoungeCorner.shape
                    .fill(
                        LinearGradient(
                            colors: [
                                palette.surfaceColor,
                                palette.surface2Color
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            )
            .overlay(
                LoungeCorner.shape
                    .strokeBorder(palette.borderColor, lineWidth: 1)
            )
            .shadow(color: palette.isDark ? Color.black.opacity(0.28) : palette.textColor.opacity(0.08), radius: 2, x: 0, y: 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("현재 시각 \(LoungeType.time(context.date))")
        }
    }

    private func timeParts(for date: Date) -> (period: String, h1: String, h2: String, m1: String, m2: String) {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        let hour24 = comps.hour ?? 0
        let minute = comps.minute ?? 0
        let period = hour24 >= 12 ? "오후" : "오전"
        let hour12 = hour24 % 12 == 0 ? 12 : hour24 % 12
        let h1 = String(hour12 / 10)
        let h2 = String(hour12 % 10)
        let m1 = String(minute / 10)
        let m2 = String(minute % 10)
        return (period, h1, h2, m1, m2)
    }
}

private struct SplitFlapDigitTile: View {
    private struct FlipTransition: Equatable {
        let oldDigit: String
        let newDigit: String
        let startDate: Date
        let token: Int
    }

    private static let flipDuration: TimeInterval = 0.34

    let digit: String
    let width: CGFloat
    let height: CGFloat
    let reduceMotion: Bool

    @Environment(\.bkPalette) private var palette
    @State private var lastDigit: String
    @State private var transition: FlipTransition?
    @State private var flipToken = 0

    init(digit: String, width: CGFloat, height: CGFloat, reduceMotion: Bool) {
        self.digit = digit
        self.width = width
        self.height = height
        self.reduceMotion = reduceMotion
        _lastDigit = State(initialValue: digit)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: transition == nil)) { context in
            ZStack {
                if let active = transition {
                    let elapsed = context.date.timeIntervalSince(active.startDate)
                    let progress = min(max(elapsed / Self.flipDuration, 0), 1)

                    // Stationary top: new digit
                    flapHalf(digit: active.newDigit, isTop: true)
                        .frame(width: width, height: height / 2)
                        .offset(y: -height / 4)

                    // Stationary bottom: old digit
                    flapHalf(digit: active.oldDigit, isTop: false)
                        .frame(width: width, height: height / 2)
                        .offset(y: height / 4)

                    if progress < 0.5 {
                        // Early phase: old top rotating down toward center edge
                        let phase = progress / 0.5
                        let eased = phase * phase
                        let topAngle = -90.0 * eased
                        flapHalf(digit: active.oldDigit, isTop: true)
                            .frame(width: width, height: height / 2)
                            .rotation3DEffect(.degrees(topAngle), axis: (x: 1, y: 0, z: 0), anchor: .bottom, perspective: 0.35)
                            .offset(y: -height / 4)
                    } else {
                        // Late phase: new bottom rotating from center edge to settle
                        let phase = (progress - 0.5) / 0.5
                        let eased = 1.0 - pow(1.0 - phase, 2.0)
                        let bottomAngle = 90.0 * (1.0 - eased)
                        flapHalf(digit: active.newDigit, isTop: false)
                            .frame(width: width, height: height / 2)
                            .rotation3DEffect(.degrees(bottomAngle), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.35)
                            .offset(y: height / 4)
                    }
                } else {
                    flapHalf(digit: digit, isTop: true)
                        .frame(width: width, height: height / 2)
                        .offset(y: -height / 4)

                    flapHalf(digit: digit, isTop: false)
                        .frame(width: width, height: height / 2)
                        .offset(y: height / 4)
                }

                // Center seam & subtle mechanical hinge pins
                ZStack {
                    Rectangle()
                        .fill(palette.border2Color.opacity(0.9))
                        .frame(height: 1)
                    Rectangle()
                        .fill(palette.surfaceColor.opacity(0.5))
                        .frame(height: 0.5)
                        .offset(y: 0.75)
                    HStack {
                        RoundedRectangle(cornerRadius: 0.5)
                            .fill(palette.mutedColor.opacity(0.45))
                            .frame(width: 2, height: 3)
                        Spacer()
                        RoundedRectangle(cornerRadius: 0.5)
                            .fill(palette.mutedColor.opacity(0.45))
                            .frame(width: 2, height: 3)
                    }
                    .padding(.horizontal, 1.5)
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(LoungeCorner.shape)
        .overlay(
            LoungeCorner.shape
                .strokeBorder(palette.borderColor, lineWidth: 0.75)
        )
        .onChange(of: digit) { _, newDigit in
            guard newDigit != lastDigit else { return }
            let oldDigit = lastDigit
            lastDigit = newDigit
            flipToken += 1

            if reduceMotion {
                transition = nil
                return
            }

            transition = FlipTransition(
                oldDigit: oldDigit,
                newDigit: newDigit,
                startDate: Date(),
                token: flipToken
            )
        }
        .task(id: flipToken) {
            guard let active = transition, active.token == flipToken else { return }
            try? await Task.sleep(nanoseconds: UInt64((Self.flipDuration + 0.03) * 1_000_000_000))
            guard !Task.isCancelled, transition?.token == active.token else { return }
            transition = nil
        }
    }

    private func flapHalf(digit: String, isTop: Bool) -> some View {
        let topColor = palette.cardColor
        let bottomColor = palette.surfaceColor

        return ZStack {
            Rectangle()
                .fill(isTop ? topColor : bottomColor)

            Text(digit)
                .font(.system(size: 31, weight: .semibold, design: .monospaced))
                .foregroundColor(palette.textColor)
                .frame(width: width, height: height, alignment: .center)
                .offset(y: isTop ? height / 4 : -height / 4)
        }
        .frame(width: width, height: height / 2)
        .clipped()
    }
}

private struct LoungePpabangWebView: NSViewRepresentable {
    let controller: LoungePpabangPlayerController

    func makeNSView(context: Context) -> LoungePlayerContainerView {
        let container = LoungePlayerContainerView(frame: .zero)
        container.controller = controller
        return container
    }

    func updateNSView(_ nsView: LoungePlayerContainerView, context: Context) {
        controller.attach(to: nsView)
    }

    static func dismantleNSView(_ nsView: LoungePlayerContainerView, coordinator: ()) {
        nsView.controller?.park(from: nsView)
    }
}

/// 창에 붙은 뒤에 웹뷰를 넘겨받아, 웹뷰가 잠시라도 창 밖으로 나가지 않게 한다.
private final class LoungePlayerContainerView: NSView {
    weak var controller: LoungePpabangPlayerController?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        controller?.attach(to: self)
    }
}

/// 라운지가 닫혀 있는 동안 재생 중인 웹뷰를 창 안에 보이지 않게 둔다.
private final class LoungePlayerParkingView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 앱에 하나뿐인 플레이어: 라운지를 닫거나 탭·화면을 옮겨도 같은 웹뷰에서 이어서 재생한다.
@MainActor
final class LoungePpabangPlayerController: NSObject, ObservableObject {
    static let shared = LoungePpabangPlayerController()

    struct Feed: Identifiable, Equatable {
        let id: String
        let label: String
    }

    @Published private(set) var isPlaying = false
    @Published private(set) var isPlayerReady = false
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var feeds: [Feed] = []
    @Published private(set) var currentFeedID: String?
    @Published private(set) var currentFeedLabel: String?

    /// 사용자가 처음 재생·카테고리를 요청하기 전에는 만들지 않는다(웹·YouTube 프로세스 절약).
    @Published private(set) var webView: WKWebView?
    private var readinessTimeoutTask: Task<Void, Never>?
    /// 웹뷰가 준비되기 전에 누른 재생 요청.
    private var pendingPlay = false
    private var startPlaybackTask: Task<Void, Never>?
    private weak var hostWindow: NSWindow?
    private let parkingView: NSView = {
        let view = LoungePlayerParkingView(frame: .zero)
        view.alphaValue = 0
        view.setAccessibilityHidden(true)
        return view
    }()

    private static let siteURL = URL(string: "https://ppabang.net/")!
    private static let allowedHost = "ppabang.net"
    private static let handlerName = "loungePlayer"
    /// 사용자가 고른 마지막 카테고리의 ID만 담는 앱 전용 저장소 키.
    private static let lastFeedDefaultsKey = "lounge.ppabang.lastFeedID"
    /// 사용자가 직접 정한 피드 순서. 현재 피드 선택과는 분리해 두어 재생 중 사이트가 순서를 바꿔도 유지된다.
    private static let feedOrderDefaultsKey = "lounge.ppabang.feedOrder.v1"

    /// 저장된 순서를 현재 목록에 적용한 값. 현재 목록에 없는 ID는 무시하고, 새로 나타난 항목은 원래 순서로 뒤에 붙인다.
    var orderedFeeds: [Feed] {
        let stored = UserDefaults.standard.stringArray(forKey: Self.feedOrderDefaultsKey) ?? []
        var seen = Set<String>()
        var result: [Feed] = []
        let byID = Dictionary(feeds.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in stored where !id.isEmpty && seen.insert(id).inserted {
            if let feed = byID[id] { result.append(feed) }
        }
        for feed in feeds where seen.insert(feed.id).inserted {
            result.append(feed)
        }
        return result
    }

    /// 사용자가 정한 순서를 즉시 저장한다. 중복·현재 목록에 없는 ID는 버리고, 목록이 비어 있으면 저장하지 않는다.
    func saveFeedOrder(_ ids: [String]) {
        guard !feeds.isEmpty else { return }
        let known = Set(feeds.map(\.id))
        var seen = Set<String>()
        var ordered: [String] = []
        for id in ids where known.contains(id) && seen.insert(id).inserted {
            ordered.append(id)
        }
        UserDefaults.standard.set(ordered, forKey: Self.feedOrderDefaultsKey)
    }

    private override init() {
        super.init()
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.inactiveSchedulingPolicy = WKPreferences.InactiveSchedulingPolicy.none

        let userContentController = WKUserContentController()
        let script = WKUserScript(source: Self.bridgeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        userContentController.addUserScript(script)
        userContentController.addUserScript(WKUserScript(source: Self.feedSelectionSeedScript,
                                                        injectionTime: .atDocumentStart,
                                                        forMainFrameOnly: true))
        userContentController.addUserScript(YouTubeLink.disableCaptionsScript)
        configuration.userContentController = userContentController

        ScrollGestureWeb.prepare(configuration)
        let view = WKWebView(frame: .zero, configuration: configuration)

        userContentController.add(WeakScriptMessageHandler(self), name: Self.handlerName)
        view.navigationDelegate = self
        view.uiDelegate = self
        return view
    }

    func loadIfNeeded() {
        guard webView == nil else { return }
        loadSite()
    }

    func reload() {
        loadSite()
    }

    func attach(to container: NSView) {
        guard let webView, let window = container.window else { return }
        hostWindow = window
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        parkingView.removeFromSuperview()
    }

    /// 플레이어 칸이 사라질 때: 다른 칸이 이미 가져갔으면 그대로 두고, 아니면 같은 창에 크기를 유지해 둔다.
    func park(from container: NSView) {
        guard let webView, webView.superview === container, let content = hostWindow?.contentView else { return }
        parkingView.frame = NSRect(origin: .zero, size: webView.frame.size)
        content.addSubview(parkingView, positioned: .below, relativeTo: content.subviews.first)
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = parkingView.bounds
        parkingView.addSubview(webView)
    }

    /// 곡과 위치를 그대로 두고 일시정지만 한다.
    func pause() {
        cancelPendingPlay()
        webView?.pauseAllMediaPlayback(completionHandler: nil)
    }

    func togglePlayPause() {
        guard let webView else {
            pendingPlay = true
            loadSite()
            return
        }
        cancelPendingPlay()
        let js = """
        (() => {
            const startCover = document.getElementById('startCover');
            if (startCover && !startCover.hidden && startCover.offsetParent !== null) {
                startCover.click();
                return;
            }
            const resumeCover = document.getElementById('resumeCover');
            if (resumeCover && !resumeCover.hidden && resumeCover.offsetParent !== null) {
                resumeCover.click();
                return;
            }
            const player = (window.YT && typeof window.YT.get === 'function' ? window.YT.get('player') : null) || window.player;
            if (player && typeof player.getPlayerState === 'function') {
                const state = player.getPlayerState();
                if (state === 1 || state === 3) {
                    if (typeof player.pauseVideo === 'function') player.pauseVideo();
                } else if (typeof player.playVideo === 'function') {
                    player.playVideo();
                }
                return;
            }
            const iframe = document.querySelector('#player iframe') || (document.getElementById('player')?.tagName === 'IFRAME' ? document.getElementById('player') : null);
            if (iframe && iframe.contentWindow && iframe.src) {
                try {
                    const origin = new URL(iframe.src).origin;
                    if (origin === 'https://www.youtube.com' || origin === 'https://www.youtube-nocookie.com') {
                        const cmd = window.__loungePpabangIsPlaying ? 'pauseVideo' : 'playVideo';
                        iframe.contentWindow.postMessage(JSON.stringify({ event: 'command', func: cmd, args: '' }), origin);
                    }
                } catch (_) {}
            }
        })();
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func next() {
        let js = "document.getElementById('nextButton')?.click();"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func selectFeed(_ feedID: String) {
        guard !feedID.isEmpty else { return }
        // 사이트의 기본 탭이 다음에 덮어쓰지 않도록, 사용자가 직접 고른 ID를 앱 저장소에 남긴다.
        UserDefaults.standard.set(feedID, forKey: Self.lastFeedDefaultsKey)
        let js = """
        const tabs = document.querySelectorAll('.feed-tabs [data-feed]');
        for (const tab of tabs) {
            if (tab.getAttribute('data-feed') === feedID) {
                tab.click();
                break;
            }
        }
        """
        webView?.callAsyncJavaScript(js, arguments: ["feedID": feedID], in: nil, in: .page, completionHandler: nil)
    }

    /// 저장된 카테고리로 첫 문서를 연다. 값은 쿼리로 안전하게 인코딩하고, 문서 시작 스크립트가
    /// 사이트의 기존 localStorage 키로 같은 값을 옮겨 앱의 초기화와 순서를 맞추게 한다.
    private static func siteURL(for feedID: String?) -> URL {
        guard let feedID, !feedID.isEmpty else { return siteURL }
        var components = URLComponents(url: siteURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "category", value: feedID)]
        return components?.url ?? siteURL
    }

    /// 토글이 아니라 ‘재생 상태로 만들기’라서 여러 번 실행해도 멈추지 않는다.
    private static let startPlaybackScript = """
    (() => {
        const player = (window.YT && typeof window.YT.get === 'function' ? window.YT.get('player') : null) || window.player;
        const state = player && typeof player.getPlayerState === 'function' ? player.getPlayerState() : null;
        if (state === 1 || state === 3) return;
        for (const id of ['startCover', 'resumeCover']) {
            const cover = document.getElementById(id);
            // 덮개는 position: fixed라 offsetParent 대신 그려진 영역으로 확인한다.
            if (cover && !cover.hidden && cover.getClientRects().length > 0 && getComputedStyle(cover).visibility !== 'hidden') {
                cover.click();
                return;
            }
        }
        if (player && typeof player.playVideo === 'function') player.playVideo();
    })();
    """

    /// 재생이 확인되면 바로 멈추고, 확인되지 않아도 다섯 번에서 그친다.
    private func startPendingPlayback() {
        startPlaybackTask = Task { [weak self] in
            for _ in 0..<5 {
                guard !Task.isCancelled else { return }
                self?.webView?.evaluateJavaScript(Self.startPlaybackScript, completionHandler: nil)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            self?.cancelPendingPlay()
        }
    }

    private func cancelPendingPlay() {
        pendingPlay = false
        startPlaybackTask?.cancel()
        startPlaybackTask = nil
    }

    private func loadSite() {
        let webView = self.webView ?? makeWebView()
        if self.webView == nil { self.webView = webView }
        // 대기 중인 재생 요청은 남겨 두어 ‘다시 시도’ 뒤에 이어서 시작한다.
        startPlaybackTask?.cancel()
        startPlaybackTask = nil
        readinessTimeoutTask?.cancel()
        readinessTimeoutTask = nil
        errorMessage = nil
        isPlayerReady = false
        isPlaying = false
        isLoading = true
        let storedFeedID = UserDefaults.standard.string(forKey: Self.lastFeedDefaultsKey)
        webView.load(URLRequest(url: Self.siteURL(for: storedFeedID)))
        readinessTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard !Task.isCancelled, let self, !self.isPlayerReady, self.errorMessage == nil else { return }
            self.isLoading = false
            self.errorMessage = "플레이어 준비 시간이 초과되었습니다."
        }
    }

    /// 문서 초기화보다 먼저 URL의 ?category= 값을 사이트의 기존 복원 키로 복사한다.
    /// 값은 이 스크립트에 굽지 않고 매 로드의 URL에서 읽으므로 첫 값으로 고정되지 않으며,
    /// URLSearchParams와 localStorage API만 사용해 JS 문자열 조합도 피한다.
    private static let feedSelectionSeedScript = """
    (() => {
        try {
            if (location.hostname !== "ppabang.net") return;
            const feedID = new URLSearchParams(location.search).get("category");
            if (feedID) localStorage.setItem("ppabang.last-feed.v1", feedID);
        } catch (_) {}
    })();
    """

    private static let bridgeScript = """
    (() => {
        if (window.__loungePpabangInstalled) return;
        window.__loungePpabangInstalled = true;
        window.__loungePpabangIsPlaying = false;

        const style = document.createElement('style');
        style.textContent = `
            html, body {
                margin: 0 !important;
                padding: 0 !important;
                width: 100% !important;
                height: 100% !important;
                overflow: hidden !important;
                background: #000 !important;
            }
            header, .queue, .player-help, .skip-toast {
                display: none !important;
            }
            #playerToolbar, .player-toolbar {
                opacity: 0 !important;
                pointer-events: none !important;
                position: absolute !important;
                width: 1px !important;
                height: 1px !important;
                overflow: hidden !important;
            }
            .shorts-shell, .stage, .player-frame, .video-surface, #player, iframe#player, #player iframe {
                position: fixed !important;
                inset: 0 !important;
                width: 100vw !important;
                height: 100vh !important;
                min-width: 0 !important;
                min-height: 0 !important;
                max-width: none !important;
                max-height: none !important;
                margin: 0 !important;
                padding: 0 !important;
                border: 0 !important;
                border-radius: 0 !important;
                aspect-ratio: auto !important;
                transform: none !important;
            }
            .start-cover, .resume-cover {
                position: fixed !important;
                inset: 0 !important;
                width: 100vw !important;
                height: 100vh !important;
                z-index: 10 !important;
            }
        `;
        (document.head || document.documentElement).appendChild(style);

        let lastStateKey = '';
        let boundPlayer = null;

        let getYTPlayer = () => {
            return (window.YT && typeof window.YT.get === 'function' ? window.YT.get('player') : null) || window.player || null;
        };

        let isReady = false;

        const checkPlayerReady = () => {
            if (isReady) return true;
            const player = getYTPlayer();
            if (player && typeof player.getPlayerState === 'function') {
                const state = player.getPlayerState();
                if (typeof state === 'number' && !Number.isNaN(state)) {
                    isReady = true;
                }
            }
            return isReady;
        };

        const postState = () => {
            try {
                const tabs = Array.from(document.querySelectorAll('.feed-tabs [data-feed]')).map(el => ({
                    id: el.getAttribute('data-feed') || '',
                    label: el.getAttribute('data-label') || el.textContent.trim(),
                    selected: el.getAttribute('aria-selected') === 'true'
                })).filter(t => t.id.length > 0);
                const selected = tabs.find(t => t.selected) || null;
                checkPlayerReady();
                const player = getYTPlayer();
                if (player && typeof player.getPlayerState === 'function') {
                    const state = player.getPlayerState();
                    if (typeof state === 'number' && !Number.isNaN(state)) {
                        window.__loungePpabangIsPlaying = (state === 1 || state === 3);
                    }
                }
                const payload = {
                    ready: isReady,
                    playing: !!window.__loungePpabangIsPlaying,
                    feeds: tabs.map(({ id, label }) => ({ id, label })),
                    currentFeedID: selected ? selected.id : null,
                    currentFeedLabel: selected ? selected.label : null
                };
                const key = JSON.stringify(payload);
                if (key === lastStateKey) return;
                lastStateKey = key;
                window.webkit?.messageHandlers?.loungePlayer?.postMessage(payload);
            } catch (_) {}
        };

        const bindPlayerEvents = () => {
            const player = getYTPlayer();
            if (player && player !== boundPlayer && typeof player.addEventListener === 'function') {
                boundPlayer = player;
                try {
                    player.addEventListener('onReady', () => {
                        isReady = true;
                        postState();
                    });
                    player.addEventListener('onStateChange', (event) => {
                        isReady = true;
                        const state = event && typeof event.data === 'number' ? event.data : -1;
                        window.__loungePpabangIsPlaying = (state === 1 || state === 3);
                        postState();
                    });
                } catch (_) {}
            }
        };

        window.addEventListener('message', (event) => {
            if (event.origin !== 'https://www.youtube.com' && event.origin !== 'https://www.youtube-nocookie.com') return;
            try {
                const data = typeof event.data === 'string' ? JSON.parse(event.data) : event.data;
                if (!data || typeof data !== 'object') return;
                if (data.event === 'onReady') {
                    isReady = true;
                    postState();
                    return;
                }
                let state = null;
                if (data.event === 'onStateChange' && typeof data.info === 'number') {
                    state = data.info;
                } else if (data.event === 'infoDelivery' && data.info && typeof data.info.playerState === 'number') {
                    state = data.info.playerState;
                }
                if (state !== null) {
                    isReady = true;
                    window.__loungePpabangIsPlaying = (state === 1 || state === 3);
                    postState();
                }
            } catch (_) {}
        });

        const feedTabs = document.querySelector('.feed-tabs');
        if (feedTabs) {
            const feedObserver = new MutationObserver(() => {
                bindPlayerEvents();
                postState();
            });
            feedObserver.observe(feedTabs, { attributes: true, attributeFilter: ['aria-selected'], childList: true, subtree: true });
        }

        const frame = document.getElementById('playerFrame');
        if (frame) {
            const frameObserver = new MutationObserver(() => {
                bindPlayerEvents();
                postState();
            });
            frameObserver.observe(frame, { childList: true, subtree: true });
        }

        document.addEventListener('click', (event) => {
            if (event.target && event.target.closest('#startCover, #resumeCover, #nextButton, #prevButton, .feed-tabs')) {
                setTimeout(() => {
                    bindPlayerEvents();
                    postState();
                }, 100);
            }
        }, true);

        bindPlayerEvents();
        postState();

        let readyProbeCount = 0;
        const readyProbeTimer = setInterval(() => {
            bindPlayerEvents();
            checkPlayerReady();
            if (isReady) {
                clearInterval(readyProbeTimer);
                postState();
                return;
            }
            readyProbeCount += 1;
            if (readyProbeCount >= 40) {
                clearInterval(readyProbeTimer);
            }
        }, 250);
    })();
    """
}

extension LoungePpabangPlayerController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame?.isMainFrame == true {
            if url.scheme == "https", url.host == Self.allowedHost {
                decisionHandler(.allow)
            } else if navigationAction.navigationType == .linkActivated,
                      Self.isTrustedOrigin(navigationAction.sourceFrame),
                      let verifiedURL = Self.verifiedYouTubeExternalURL(url) {
                NSWorkspace.shared.open(verifiedURL)
                decisionHandler(.cancel)
            } else {
                decisionHandler(.cancel)
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        errorMessage = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        readinessTimeoutTask?.cancel()
        readinessTimeoutTask = nil
        isLoading = false
        isPlayerReady = false
        isPlaying = false
        errorMessage = "플레이어를 불러오지 못했습니다."
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        readinessTimeoutTask?.cancel()
        readinessTimeoutTask = nil
        isLoading = false
        isPlayerReady = false
        isPlaying = false
        errorMessage = "플레이어가 중단되었습니다."
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        readinessTimeoutTask?.cancel()
        readinessTimeoutTask = nil
        isLoading = false
        isPlayerReady = false
        errorMessage = "플레이어에 연결하지 못했습니다."
    }
}

extension LoungePpabangPlayerController: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .other,
              Self.isTrustedOrigin(navigationAction.sourceFrame),
              let url = navigationAction.request.url,
              let verifiedURL = Self.verifiedYouTubeExternalURL(url) else {
            return nil
        }
        NSWorkspace.shared.open(verifiedURL)
        return nil
    }

    private static let trustedSourceHosts: Set<String> = [
        allowedHost,
        "www.youtube.com",
        "youtube.com",
        "m.youtube.com",
        "www.youtube-nocookie.com",
        "youtube-nocookie.com"
    ]

    private static func isTrustedOrigin(_ frame: WKFrameInfo) -> Bool {
        let origin = frame.securityOrigin
        return origin.protocol.lowercased() == "https" && trustedSourceHosts.contains(origin.host.lowercased())
    }

    private static func verifiedYouTubeExternalURL(_ url: URL) -> URL? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host?.lowercased() else {
            return nil
        }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch host {
        case "youtu.be":
            guard let videoID = parts.first, !videoID.isEmpty else { return nil }
            return url
        case "youtube.com", "www.youtube.com", "m.youtube.com":
            if parts == ["watch"] {
                let hasVideoID = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?
                    .contains { $0.name == "v" && !($0.value ?? "").isEmpty } ?? false
                return hasVideoID ? url : nil
            }
            if parts.count >= 2, parts[0] == "shorts" || parts[0] == "live", !parts[1].isEmpty {
                return url
            }
            return nil
        default:
            return nil
        }
    }
}

extension LoungePpabangPlayerController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.handlerName,
              message.webView === webView,
              message.frameInfo.isMainFrame,
              message.frameInfo.securityOrigin.protocol == "https",
              message.frameInfo.securityOrigin.host == Self.allowedHost,
              let body = message.body as? [String: Any] else {
            return
        }
        if let ready = body["ready"] as? Bool, isPlayerReady != ready {
            isPlayerReady = ready
            if ready {
                readinessTimeoutTask?.cancel()
                readinessTimeoutTask = nil
            }
        }
        if let playing = body["playing"] as? Bool, isPlaying != playing {
            isPlaying = playing
        }
        if let rawFeeds = body["feeds"] as? [[String: Any]] {
            let parsed = rawFeeds.compactMap { item -> Feed? in
                guard let id = item["id"] as? String, !id.isEmpty,
                      let label = item["label"] as? String, !label.isEmpty else { return nil }
                return Feed(id: id, label: label)
            }
            if parsed != feeds {
                feeds = parsed
            }
        }
        let nextID = body["currentFeedID"] as? String
        if currentFeedID != nextID { currentFeedID = nextID }
        let nextLabel = body["currentFeedLabel"] as? String
        if currentFeedLabel != nextLabel { currentFeedLabel = nextLabel }

        if body["playing"] as? Bool == true {
            cancelPendingPlay()
        } else if pendingPlay, isPlayerReady, errorMessage == nil, startPlaybackTask == nil {
            startPendingPlayback()
        }
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}
