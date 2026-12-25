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
        let strip = HStack(alignment: .center, spacing: 4) {
            if !usesMeasuredContainerWidth {
                Color.clear.frame(width: leadingInset, height: 1)
            }
            if playgroundStore.isConnected && appModel.lounge != nil {
                loungeButton
            }
            tabOverviewButton
            newTabButton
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
                    if !appModel.pageTabs.isEmpty {
                        trailingNewTabButton
                    }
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

    private var tabOverviewButton: some View {
        let isActive = appModel.isTabOverviewPresented && appModel.selectedTab == .browser
        return Button {
            appModel.toggleTabOverview()
        } label: {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isActive ? palette.accentColor : palette.mutedColor)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(isActive ? palette.accentSoftColor : palette.surfaceColor.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(isActive ? palette.accentColor.opacity(0.45) : Color.clear, lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(isActive ? "탭 전체보기 닫기 (Esc)" : "열린 탭 전체보기 (\(appModel.pageTabs.count)개)")
        .accessibilityLabel("열린 탭 전체보기")
        .accessibilityValue(isActive ? "열림, 탭 \(appModel.pageTabs.count)개" : "닫힘, 탭 \(appModel.pageTabs.count)개")
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : [.isButton])
    }

    /// 고정 라운지: 닫을 수 없는 아이콘 버튼. 다시 누르면 보던 페이지로 돌아간다.
    private var loungeButton: some View {
        let isActive = appModel.isLoungePresented && appModel.selectedTab == .browser && !appModel.isTabOverviewPresented
        let isPlaying = loungePlayer.isPlaying
        return Button {
            if isActive {
                appModel.closeLounge()
            } else {
                appModel.selectedTab = .browser
                appModel.setLoungePresented(true)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "sofa")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isActive ? palette.accentColor : palette.mutedColor)

                if isPlaying {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundColor(palette.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? palette.accentSoftColor : palette.surfaceColor.opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isActive ? palette.accentColor.opacity(0.45) : Color.clear, lineWidth: 0.75)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help((isActive ? (appModel.pageTabs.isEmpty ? "라운지" : "라운지 닫고 페이지로 돌아가기") : "라운지 열기") + (isPlaying ? " · 재생 중" : ""))
        .accessibilityLabel("라운지")
        .accessibilityValue((isActive ? "열림" : "닫힘") + (isPlaying ? ", 재생 중" : ""))
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : [.isButton])
    }

    private var newTabButton: some View {
        let active = appModel.isFavoritesHomeVisible
        let label = active || !appModel.supportsFavoritesHome ? "새 탭 열기" : "즐겨찾기 홈 열기"
        return Button {
            appModel.pressFavoritesButton()
        } label: {
            Image(systemName: active ? "bookmark.fill" : "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(active ? palette.accentColor : palette.mutedColor)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(active ? palette.accentSoftColor : palette.surfaceColor.opacity(0.6)))
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(active ? "즐겨찾기 홈 · 새 탭 열기 (⌘T)" : label)
        .accessibilityLabel(label)
        .accessibilityValue(active ? "즐겨찾기 홈 선택됨" : "")
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : [.isButton])
    }

    private var trailingNewTabButton: some View {
        Button {
            appModel.openExplicitBlankTab()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(palette.mutedColor)
                .frame(width: 24, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(palette.surfaceColor.opacity(0.6))
                )
                .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help("마지막 탭 뒤에 새 탭 열기")
        .accessibilityLabel("마지막 탭 뒤에 새 탭 열기")
        .accessibilityAddTraits([.isButton])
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
        .help(tab.tabTitle)
        .accessibilityLabel("탭: \(displayTitle)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
        .contextMenu {
            Button("새 탭") {
                appModel.openExplicitBlankTab()
            }

            if canClose {
                Divider()

                Button("탭 닫기") {
                    appModel.closeTabFromUser(tab.tabID)
                }
            }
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
