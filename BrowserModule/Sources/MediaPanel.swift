import SwiftUI
import AppKit
import WebKit

/// 주소줄의 "영상 받기" 버튼에서 여는 "이 페이지의 영상" 팝오버.
struct MediaCandidatePanel: View {
    @ObservedObject var appModel: AppModel
    /// 다운로드 대기열을 가진 주 모델(추가 창에서도 실제 진척도를 보인다).
    @ObservedObject var queue: AppModel
    @ObservedObject var model: LoginBrowserModel
    @Environment(\.bkPalette) private var palette
    let onClose: () -> Void

    init(appModel: AppModel, model: LoginBrowserModel, onClose: @escaping () -> Void) {
        self.appModel = appModel
        self.queue = appModel.serviceOwner
        self.model = model
        self.onClose = onClose
    }

    enum PanelSize: String, CaseIterable, Identifiable {
        case small = "작게"
        case medium = "보통"
        case large = "크게"

        var id: String { rawValue }

        var dimensions: (width: CGFloat, height: CGFloat, thumbWidth: CGFloat, thumbHeight: CGFloat) {
            switch self {
            case .small: return (452, 340, 104, 60)
            case .medium: return (500, 440, 120, 68)
            case .large: return (580, 560, 148, 84)
            }
        }
    }

    @AppStorage("hanTool_mediaPicker_size") private var pickerSize: String = PanelSize.small.rawValue
    @AppStorage("hanTool_mediaPicker_customHeight_small") private var customHeightSmall: Double = 0
    @AppStorage("hanTool_mediaPicker_customHeight_medium") private var customHeightMedium: Double = 0
    @AppStorage("hanTool_mediaPicker_customHeight_large") private var customHeightLarge: Double = 0
    @State private var dragStartHeight: CGFloat?
    @State private var showSecondary = false
    @State private var showExcluded = false
    @State private var chosenHeights: [String: Int] = [:]
    @State private var sendFeedback: String?

    private var size: PanelSize { PanelSize(rawValue: pickerSize) ?? .small }

    private var listHeight: CGFloat {
        let stored: Double
        switch size {
        case .small: stored = customHeightSmall
        case .medium: stored = customHeightMedium
        case .large: stored = customHeightLarge
        }
        return clampHeight(stored > 0 ? CGFloat(stored) : size.dimensions.height)
    }

    private func clampHeight(_ target: CGFloat) -> CGFloat {
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 800
        return min(max(target, 200), max(200, visible - 300))
    }

    private func setListHeight(_ height: CGFloat) {
        let value = Double(clampHeight(height))
        switch size {
        case .small: customHeightSmall = value
        case .medium: customHeightMedium = value
        case .large: customHeightLarge = value
        }
    }

    private var isWebPage: Bool { !model.isShowingHome && model.webView != nil && model.currentURL != nil }

    private var rows: [MediaCandidate] {
        guard isWebPage else { return [] }
        var supported = model.primaryCandidates.filter(\.supported)
        if let best = model.recommendedCandidate?.id, let index = supported.firstIndex(where: { $0.id == best }), index > 0 {
            supported.insert(supported.remove(at: index), at: 0)
        }
        return supported
    }

    private var secondaryRows: [MediaCandidate] { isWebPage ? model.secondaryCandidates.filter(\.supported) : [] }
    private var excludedRows: [(candidate: MediaCandidate, reason: String)] { isWebPage ? model.excludedCandidates : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if appModel.nextBatchMediaTarget(for: model) != nil {
                Button("다음 영상") { appModel.advanceNextBatchMediaTab(for: model) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("배치로 열린 다음 영상 탭으로 이동합니다.")
                    .accessibilityLabel("배치 목록의 다음 영상 탭으로 이동")
                    .padding(.bottom, 8)
            }
            notes
            if rows.isEmpty {
                emptyState
                extraSections
            } else {
                Divider()
                list
                sendButton(prominent: false)
                    .padding(.top, 8)
            }
            if rows.isEmpty { emptyActions }
            if let sendFeedback {
                Text(sendFeedback)
                    .font(.system(size: 11.5))
                    .foregroundColor(palette.text2Color)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 6)
            }
            Divider().padding(.top, 10)
            footer
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
        .frame(width: size.dimensions.width)
        .background(palette.cardColor)
        .foregroundColor(palette.textColor)
        .contextMenu {
            Button("다시 찾기") { model.rescan() }.disabled(!isWebPage)
            Button("로그인 상태로 받기") { model.analyzePage() }.disabled(!isWebPage || !appModel.session.isAlive)
            Picker("목록 크기", selection: $pickerSize) {
                ForEach(PanelSize.allCases) { Text($0.rawValue).tag($0.rawValue) }
            }
        }
        .onExitCommand(perform: onClose)
        .onChange(of: model.currentURL) { _, _ in
            sendFeedback = nil
            chosenHeights = [:]
        }
        .accessibilityAction(named: "영상 다시 찾기") { model.rescan() }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 8) {
            Text("이 페이지의 영상")
                .font(.system(size: 17, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            if !rows.isEmpty {
                Text("\(rows.count)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(BrowserBlue.onFill)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(BrowserBlue.fill))
            }
            Spacer()
            if !rows.isEmpty {
                Button {
                    model.saveAllCandidates(quality: chosenHeights)
                } label: {
                    Label("전체 받기", systemImage: "arrow.down.to.line")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(BrowserBlue.ink(palette), lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.bulkSendableCandidates.isEmpty)
                .opacity(model.bulkSendableCandidates.isEmpty ? 0.4 : 1)
                .help("목록의 영상을 하나씩 대기열로 보냅니다. 이미 추가했거나 받은 영상은 제외됩니다.")
            }
        }
        .frame(minHeight: 28)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var notes: some View {
        ForEach([model.discoveryProblem, model.lastError].compactMap { $0 }, id: \.self) { problem in
            Text(problem)
                .font(.system(size: 11.5))
                .foregroundColor(palette.warnColor)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
        }
        if let note = model.mediaNote {
            Text(note)
                .font(.system(size: 11.5))
                .foregroundColor(palette.text2Color)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
                .accessibilityLabel("목록 안내: \(note)")
        }
    }

    @ViewBuilder
    private var list: some View {
        let count = rows.count + (showSecondary ? secondaryRows.count : 0) + (showExcluded ? excludedRows.count : 0)
        if count <= 4 {
            VStack(spacing: 0) {
                rowStack
                extraSections
            }
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    rowStack
                    extraSections
                }
            }
            .frame(height: listHeight)
            resizeHandle
        }
    }

    private var rowStack: some View {
        ForEach(rows) { candidate in
            row(candidate)
            Divider()
        }
    }

    private func row(_ candidate: MediaCandidate) -> some View {
        MediaCandidateRow(candidate: candidate, appModel: appModel, queue: queue, model: model,
                          chosenHeight: Binding(get: { chosenHeights[candidate.id] },
                                                set: { chosenHeights[candidate.id] = $0 }),
                          thumbWidth: size.dimensions.thumbWidth, thumbHeight: size.dimensions.thumbHeight,
                          onClose: onClose)
    }

    @ViewBuilder
    private var extraSections: some View {
        if !secondaryRows.isEmpty {
            disclosure("기타 화질·형식 \(secondaryRows.count)개", isOpen: $showSecondary)
            if showSecondary {
                ForEach(secondaryRows) { row($0) }
            }
        }
        if !excludedRows.isEmpty {
            disclosure("광고·예고로 보이는 영상 \(excludedRows.count)개", isOpen: $showExcluded)
            if showExcluded {
                ForEach(excludedRows, id: \.candidate.id) { entry in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.candidate.title).font(.system(size: 12, weight: .semibold))
                        Text(entry.reason).font(.system(size: 11)).foregroundColor(palette.mutedColor)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 5)
                }
            }
        }
    }

    private func disclosure(_ title: String, isOpen: Binding<Bool>) -> some View {
        Button {
            isOpen.wrappedValue.toggle()
        } label: {
            HStack {
                Text(title).font(.system(size: 12))
                Spacer()
                Image(systemName: isOpen.wrappedValue ? "chevron.up" : "chevron.down").font(.system(size: 10))
            }
            .foregroundColor(palette.text2Color)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen.wrappedValue ? "펼침" : "접힘")
    }

    private var resizeHandle: some View {
        Capsule()
            .fill(palette.mutedColor.opacity(0.5))
            .frame(width: 36, height: 4)
            .frame(maxWidth: .infinity, minHeight: 10)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStartHeight ?? listHeight
                    dragStartHeight = start
                    setListHeight(start + value.translation.height)
                }
                .onEnded { _ in dragStartHeight = nil })
            .help("아래로 드래그하여 목록 높이를 조절합니다")
            .accessibilityLabel("목록 높이 조절 핸들")
    }

    private var emptyState: some View {
        let searching = isWebPage && (model.isLoading || model.discoveryPhase == .searching)
        return VStack(spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Image(systemName: "film").font(.system(size: 52, weight: .light))
                    Image(systemName: "play.fill").font(.system(size: 13))
                }
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 30, weight: .medium))
                    .background(Circle().fill(palette.cardColor).padding(2))
                    .offset(x: 12, y: 10)
            }
            .foregroundColor(BrowserBlue.ink(palette))
            .padding(.bottom, 12)
            .accessibilityHidden(true)
            Text(searching ? "영상을 찾는 중입니다" : "영상을 찾지 못했습니다")
                .font(.system(size: 20, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text(isWebPage ? "다운로더가 현재 주소에서 직접 찾아봅니다." : "웹페이지를 열면 영상을 찾을 수 있습니다.")
                .font(.system(size: 12.5))
                .foregroundColor(palette.mutedColor)
            if searching { ProgressView().controlSize(.small) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .padding(.bottom, 14)
    }

    private var emptyActions: some View {
        VStack(spacing: 2) {
            sendButton(prominent: true)
            HStack(spacing: 18) {
                Button {
                    model.rescan()
                } label: {
                    Label("다시 찾기", systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .medium))
                        .frame(height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isWebPage)
                .help("브라우저에서 이 페이지의 영상을 다시 찾습니다.")
                if isWebPage, appModel.session.isAlive {
                    Button {
                        model.analyzePage()
                        sendFeedback = "로그인 상태로 페이지 분석을 요청했습니다."
                    } label: {
                        Label("로그인 상태로 받기", systemImage: "person.badge.key")
                            .font(.system(size: 13, weight: .medium))
                            .frame(height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("이 브라우저의 로그인 상태를 붙여 현재 페이지를 분석해 받습니다.")
                }
            }
            .foregroundColor(palette.text2Color)
        }
        .padding(.top, 2)
    }

    private func sendButton(prominent: Bool) -> some View {
        Button(action: sendCurrentAddress) {
            Label("현재 주소를 다운로더로 보내기", systemImage: prominent ? "arrow.down.to.line" : "link")
                .font(.system(size: prominent ? 15 : 13, weight: .bold))
                .foregroundColor(prominent ? BrowserBlue.onFill : palette.textColor)
                .frame(maxWidth: .infinity, minHeight: prominent ? 44 : 34)
                .background(RoundedRectangle(cornerRadius: 9)
                    .fill(prominent ? BrowserBlue.fill : BrowserBlue.fill.opacity(0.14)))
                .overlay(RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(BrowserBlue.ink(palette).opacity(prominent ? 0 : 0.5), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.downloaderPageAddress == nil)
        .opacity(model.downloaderPageAddress == nil ? 0.4 : 1)
        .help("지금 열린 페이지 주소를 다운로더에 입력해 등록합니다.")
    }

    /// 누르는 순간의 페이지 주소를 읽는다. 주소창에 입력 중인 글자는 쓰지 않는다.
    private func sendCurrentAddress() {
        guard let address = model.downloaderPageAddress else {
            sendFeedback = "보낼 수 있는 웹페이지 주소가 없습니다."
            return
        }
        sendFeedback = appModel.sendPageAddressToDownloader(address).message
    }

    private var footer: some View {
        let active = queue.jobs.filter { $0.state.isActive }
        let waiting = queue.jobs.filter { $0.state == .queued }.count
        let failed = queue.jobs.filter { $0.state == .failed }.count
        let progress = active.isEmpty ? nil : active.reduce(0.0) { $0 + min(100, max(0, $1.progressPercent)) } / Double(active.count)
        return Button {
            onClose()
            UnifiedNavigationModel.shared.navigateTo(destination: .downloads, appModel: appModel,
                                                     selectTool: { _ in }, clearTool: {})
        } label: {
            HStack(spacing: 10) {
                Label("다운로드 목록", systemImage: "arrow.down.to.line")
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize()
                if let progress {
                    ProgressView(value: progress, total: 100)
                        .progressViewStyle(.linear)
                        .tint(BrowserBlue.fill)
                    Text("\(Int(progress))%")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundColor(palette.text2Color)
                } else {
                    Spacer()
                    if waiting > 0 { Text("대기 \(waiting)건").font(.system(size: 11.5)).foregroundColor(palette.mutedColor) }
                }
                if failed > 0 {
                    Text("실패 \(failed)건").font(.system(size: 11.5)).foregroundColor(palette.dangerColor)
                }
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("다운로드 목록에서 진행 상황을 보고 실패한 항목을 다시 시도합니다.")
    }
}

struct MediaCandidateRow: View {
    let candidate: MediaCandidate
    @ObservedObject var appModel: AppModel
    @ObservedObject var queue: AppModel
    @ObservedObject var model: LoginBrowserModel
    @Binding var chosenHeight: Int?
    var thumbWidth: CGFloat
    var thumbHeight: CGFloat
    let onClose: () -> Void
    @Environment(\.bkPalette) private var palette
    @State private var showingPreview = false

    private var thumbnailImage: NSImage? {
        guard let raw = candidate.thumbnailDataURL, let comma = raw.firstIndex(of: ","),
              let data = Data(base64Encoded: String(raw[raw.index(after: comma)...])) else { return nil }
        return NSImage(data: data)
    }

    /// 실제로 알려진 값만 보인다(길이·크기는 추정하지 않는다).
    private var detail: String {
        var parts: [String] = []
        if let seconds = candidate.reportedDuration, seconds.isFinite, seconds >= 1 {
            let total = Int(seconds.rounded())
            parts.append(total >= 3600
                         ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
                         : String(format: "%02d:%02d", total / 60, total % 60))
        }
        if let size = candidate.sizeLabel { parts.append(size) }
        return parts.joined(separator: " · ")
    }

    private var knownHeights: [Int] { model.knownHeights(for: candidate) }

    private var qualityLabel: String {
        if let chosenHeight { return knownHeights.count >= 2 ? "\(chosenHeight)p" : "최대 \(chosenHeight)p" }
        if let top = knownHeights.first { return "\(top)p" }
        return candidate.qualityBadge ?? "최고 화질"
    }

    private var previewURL: URL? {
        guard candidate.kind != .dash, let url = candidate.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    var body: some View {
        HStack(spacing: 10) {
            thumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(candidate.title.isEmpty ? (model.pageTitle.isEmpty ? "영상" : model.pageTitle) : candidate.title)
                    .font(.system(size: 14, weight: .bold))
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 11.5)).foregroundColor(palette.mutedColor)
                }
                if let why = model.mediaRefusal(for: candidate) {
                    Text(why).font(.system(size: 10.5)).foregroundColor(palette.warnColor)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.mediaRefusal(for: candidate) == nil {
                qualityMenu
                stateControl.frame(minWidth: 62)
            }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .contain)
    }

    private var thumbnail: some View {
        Button {
            if previewURL != nil { showingPreview = true }
            else { model.highlightCandidateOnPage(candidate) }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 6).fill(palette.surface2Color)
                if let image = thumbnailImage {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: thumbWidth, height: thumbHeight)
                        .clipped()
                }
                Image(systemName: "play.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.black.opacity(0.55)))
            }
            .frame(width: thumbWidth, height: thumbHeight)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(previewURL != nil ? "미리보기 재생" : "페이지에서 영상 위치 보기")
        .accessibilityLabel("\(candidate.title) \(previewURL != nil ? "미리보기 재생" : "페이지에서 위치 보기")")
        .popover(isPresented: $showingPreview, arrowEdge: .leading) {
            if let media = previewURL, let webView = model.webView {
                VideoPreviewView(media: media, page: candidate.frameURL ?? candidate.pageURL,
                                 dataStore: webView.configuration.websiteDataStore, userAgent: webView.customUserAgent)
                    .frame(width: 400, height: 225)
            }
        }
    }

    private var qualityMenu: some View {
        let choices = MediaDiscovery.qualityChoices(known: knownHeights)
        return Menu {
            Button("최고 화질") { chosenHeight = nil }
            Section(choices.isCap ? "화질 상한 (그 이하 중 가장 좋은 화질)" : "화질 선택") {
                ForEach(choices.heights, id: \.self) { height in
                    Button(choices.isCap ? "최대 \(height)p" : "\(height)p") { chosenHeight = height }
                }
            }
            Divider()
            Button("음원만 저장 (원본 음성 형식 · MP3 변환 아님)") { model.saveCandidate(candidate, audioOnly: true) }
            if case .refused = DirectPageDownload.plan(kind: candidate.kind.rawValue, url: candidate.url) {
                Button("열린 페이지에서 직접 받기 (파일 한 개로 제공되지 않아 불가)") {}.disabled(true)
            } else {
                Button("열린 페이지에서 직접 받기") { model.directSaveCandidate(candidate) }
            }
            if candidate.canHighlightOnPage {
                Button("페이지에서 보기") { model.highlightCandidateOnPage(candidate) }
            }
            Divider()
            Text("\(candidate.typeLabel) · \(candidate.provenanceLabel)")
        } label: {
            HStack(spacing: 5) {
                Text(qualityLabel).font(.system(size: 12, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .foregroundColor(palette.textColor)
            .frame(minWidth: 68)
            .padding(.horizontal, 6)
            .frame(height: 28)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(palette.mutedColor.opacity(0.7), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .id("quality|\(candidate.id)|\(choices.heights)|\(choices.isCap)|\(chosenHeight ?? 0)")
        .accessibilityLabel("\(candidate.title) 화질 선택, 현재 \(qualityLabel)")
    }

    @ViewBuilder
    private var stateControl: some View {
        if let job = model.downloadJob(forVideo: candidate, in: queue.jobs) {
            switch job.state {
            case .completed, .completedWithSubtitleFailure:
                Label("받음", systemImage: "checkmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(palette.successColor)
            case .failed, .cancelled, .interrupted, .selectionChanged, .verificationIncomplete:
                primaryButton("다시 시도") { queue.retryJob(jobId: job.id) }
                    .help(job.stateMessage ?? job.state.displayName)
            default:
                Button {
                    onClose()
                    appModel.selectedTab = .queue
                } label: {
                    Text(job.state == .downloading && job.progressPercent > 0
                         ? "\(Int(job.progressPercent))%" : job.state.displayName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(BrowserBlue.ink(palette))
                        .multilineTextAlignment(.center)
                        .frame(width: 62)
                        .frame(minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("다운로드 목록에서 진행 상황을 봅니다.")
            }
        } else {
            primaryButton("받기") { model.saveCandidate(candidate, quality: chosenHeight) }
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(BrowserBlue.onFill)
                .frame(width: 62, height: 28)
                .background(RoundedRectangle(cornerRadius: 7).fill(BrowserBlue.fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(candidate.title) \(title)")
    }
}
