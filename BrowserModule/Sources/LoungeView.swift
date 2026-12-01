import SwiftUI
import AppKit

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
    @Environment(\.bkPalette) private var palette
    /// 좁은 창에서 보는 쪽.
    @State private var narrowSide: Side = .reader
    /// 사용자가 마지막으로 정한 모아보기 폭의 비율: 경계를 뺀 폭 기준(이 Mac 에만 저장).
    @AppStorage("lounge.readerShare", store: HTDBrowserDefaults.standard) private var readerShare = 0.58
    @State private var dragStartWidth: CGFloat?
    @State private var draggedWidth: CGFloat?

    private enum Side: Hashable { case reader, community }
    private static let twoColumnWidth: CGFloat = 740
    private static let minReaderWidth: CGFloat = 400
    private static let minSideWidth: CGFloat = 300
    private static let handleWidth: CGFloat = 10
    /// 모아보기 문서 안의 카드 여백과 같은 값: 첫 카드의 위치와 창 가장자리·경계 양쪽 간격을 맞춘다.
    private static let sidePadding = CGFloat(LoungeReaderHost.paneInset)
    private static let sideTopPadding = CGFloat(LoungeReaderHost.paneTopInset)
    private static let bottomPadding: CGFloat = 18

    var body: some View {
        VStack(spacing: 0) {
            masthead
            if let notice = store.notice { noticeBar(notice) }
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.cardColor)
        .contentShape(Rectangle())
        .foregroundColor(palette.textColor)
        .onExitCommand { store.close() }
        .onAppear {
            reader.openArticles = openLinks
            reader.onSessionExpired = { [weak store] in
                guard let store else { return }
                Task { await store.refresh(force: true) }
            }
        }
    }

    private var masthead: some View {
        VStack(spacing: 6) {
            HStack(alignment: .lastTextBaseline, spacing: 12) {
                Text("한브라 라운지")
                    .font(LoungeType.serif(22).weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(LoungeType.longDate(context.date))
                        .font(LoungeType.serif(12))
                        .foregroundColor(palette.mutedColor)
                }
                Spacer()
                if store.session == .signedIn, let account = store.account {
                    Text("\(account.name)님").font(.caption).foregroundColor(palette.mutedColor)
                }
                Button {
                    reader.retryIfFailed()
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
                Button("페이지로 돌아가기") { store.close() }
                    .controlSize(.small)
                    .help("라운지를 닫고 보던 탭으로 돌아갑니다 (Esc)")
            }
            VStack(spacing: 2) {
                Rectangle().fill(palette.textColor.opacity(0.75)).frame(height: 2)
                Rectangle().fill(palette.textColor.opacity(0.4)).frame(height: 0.5)
            }
        }
        .padding(.horizontal, Self.sidePadding)
        .padding(.top, 12)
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
    private var content: some View {
        switch store.session {
        case .checking:
            centered {
                ProgressView().controlSize(.small)
                Text("하나 로그인 계정을 확인하는 중입니다…").foregroundColor(palette.mutedColor)
            }
        case .signedOut:
            centered {
                Text("하나에 로그인하면 라운지를 볼 수 있습니다.").font(LoungeType.serif(17))
                Text("로그인은 하나 화면에서 직접 합니다.").font(.caption).foregroundColor(palette.mutedColor)
                HStack {
                    Button("하나 열기", action: openHana).buttonStyle(.bkProminent)
                    Button("다시 확인") { Task { await store.refresh(force: true) } }
                }
            }
        case .unreachable:
            centered {
                Text("하나 서버에 연결하지 못했습니다.").font(LoungeType.serif(17))
                Text("네트워크와 하나 화면이 열리는지 확인해 주세요.").font(.caption).foregroundColor(palette.mutedColor)
                HStack {
                    Button("다시 시도") { Task { await store.refresh(force: true) } }.buttonStyle(.bkProminent)
                    Button("하나 열기", action: openHana)
                }
            }
        case .signedIn:
            GeometryReader { geometry in
                if geometry.size.width >= Self.twoColumnWidth {
                    let total = geometry.size.width
                    let width = Self.readerWidth(draggedWidth ?? (total - Self.handleWidth) * readerShare, total: total)
                    HStack(spacing: 0) {
                        readerPane.frame(width: width)
                        splitHandle(width: width, total: total)
                        followingCompose {
                            community
                                .padding(.horizontal, Self.sidePadding)
                                .padding(.top, Self.sideTopPadding)
                                .padding(.bottom, Self.bottomPadding)
                        }
                    }
                    .background(palette.bgColor)
                } else {
                    // 좁은 창: 모아보기와 나눔을 번갈아 본다.
                    VStack(spacing: 0) {
                        Picker("라운지 화면", selection: $narrowSide) {
                            Text("모아보기").tag(Side.reader)
                            Text("함께 나누기").tag(Side.community)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .padding(.vertical, 8)
                        if narrowSide == .reader {
                            readerPane
                        } else {
                            followingCompose {
                                community
                                    .padding(.horizontal, Self.sidePadding)
                                    .padding(.top, Self.sideTopPadding)
                                    .padding(.bottom, Self.bottomPadding)
                            }
                        }
                    }
                    .background(palette.bgColor)
                    .onAppear { if store.recommendation != nil || store.postEdit != nil || !store.draft.isEmpty { narrowSide = .community } }
                    .onChange(of: store.composeRequest) { _, _ in narrowSide = .community }
                }
            }
            .padding(.top, 8)
        }
    }

    private static func readerWidth(_ wanted: CGFloat, total: CGFloat) -> CGFloat {
        (max(minReaderWidth, min(total - minSideWidth - handleWidth, wanted)) * 2).rounded() / 2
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
            accessibilityName: "라운지 모아보기 너비 조절",
            onDoubleClick: {
                dragStartWidth = nil
                draggedWidth = nil
                readerShare = 0.5
            })
            .frame(width: Self.handleWidth)
            .help("끌어서 모아보기와 나눔의 폭을 바꿉니다. 두 번 누르면 반반이 됩니다")
    }

    @ViewBuilder
    private var readerPane: some View {
        if let account = store.account {
            LoungeReaderPane(host: reader, appearance: appearance, account: account.key)
        }
    }

    private var community: some View {
        LoungeCommunityColumn(store: store, preferences: preferences, currentPage: currentPage, openLinks: openLinks)
    }

    /// 추천·메모 쓰기를 시작하면 그 입력 칸이 보이게 옮긴다.
    private func followingCompose<Content: View>(@ViewBuilder _ body: () -> Content) -> some View {
        let page = body()
        return ScrollViewReader { proxy in
            ScrollView { page }
            .onChange(of: store.composeRequest) { _, _ in
                let target = store.recommendation != nil ? LoungeCommunityColumn.recommendAnchor : LoungeCommunityColumn.memoAnchor
                withAnimation { proxy.scrollTo(target, anchor: .center) }
            }
        }
    }

    private func centered<Content: View>(@ViewBuilder _ body: () -> Content) -> some View {
        VStack(spacing: 12) { body() }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
    }
}

/// 구획 제목: 신문 지면처럼 가는 선 위에 명조 제목.
private struct LoungeSectionTitle: View {
    let title: String
    var caption: String = ""
    @Environment(\.bkPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Rectangle().fill(palette.textColor.opacity(0.55)).frame(height: 1)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(LoungeType.serif(15).weight(.bold)).accessibilityAddTraits(.isHeader)
                Text(caption).font(.caption).foregroundColor(palette.mutedColor)
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - 오른쪽 맨 위: 시계 · 날씨 카드

/// 하나 날씨 카드(`alfred.js`)의 구성(지금 → 시간별 7칸 → 7일)을 지금 한브라 테마와 오른쪽 폭에 맞춰 그린다.
/// 7일은 주말까지 늘 모두 보인다. 없는 값은 만들지 않고 비워 둔다.
private struct LoungeWeatherCard: View {
    @ObservedObject var store: LoungeStore
    @Environment(\.bkPalette) private var palette

    var body: some View {
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(LoungeType.time(context.date))
                        .font(LoungeType.serif(22))
                        .monospacedDigit()
                    Spacer(minLength: 4)
                    Button(store.isLocating ? "위치 확인 중…" : "현재 위치로 날씨 확인") { Task { await store.useCurrentLocation() } }
                        .controlSize(.small)
                        .disabled(store.isLocating)
                        .help("대략적인 위치(약 1km 단위)로 날씨를 조회합니다")
                }
                if let weather = store.weather {
                    divider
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
                }
                if !store.weatherMessage.isEmpty { note(store.weatherMessage) }
            }
        }
        // 왼쪽 첫 카드(모아보기 조작 줄)와 같은 안쪽 여백·바탕·테두리·모서리.
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("시계와 날씨")
    }

    private var divider: some View { Rectangle().fill(palette.borderColor).frame(height: 1) }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
    }

    private func current(_ weather: LoungeWeather, now: Date) -> some View {
        // 받은 지 오래되었거나 새로 받지 못한 값은 점의 색으로도 알린다.
        let fresh = store.weatherMessage.isEmpty && now.timeIntervalSince(weather.checkedAt) < 3600
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(weather.place).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Circle().fill(fresh ? palette.successColor : palette.warnColor).frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(weather.observedStamp.isEmpty ? "\(LoungeType.stamp(weather.checkedAt)) 확인" : "\(weather.observedStamp) 기준")
                    .font(.caption2).foregroundColor(palette.mutedColor).lineLimit(1).fixedSize()
                    .accessibilityLabel(fresh ? "" : "갱신 지연")
            }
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
                Spacer(minLength: 0)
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
    var currentPage: LoungeLink?
    var openLinks: ([LoungeLink]) -> Void

    @Environment(\.bkPalette) private var palette
    @FocusState private var focus: Field?
    @State private var showsLinkField = false
    @State private var shelfNote = ""
    @State private var pendingRemoval: LoungeThread?
    @State private var handledCompose = 0
    @State private var memoFocus = 0

    private enum Field: Hashable { case reason }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            LoungeWeatherCard(store: store)
            switch store.community {
            case .ready:
                favorites
                memos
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
            Button("다시 확인") { Task { await store.refresh(force: true) } }.controlSize(.small)
        }
    }

    // MARK: 함께 보는 즐겨찾기

    /// 같은 작성자의 모음이 이어지도록, 최근 활동 순서에서 작성자별로 모은다.
    private var collections: [LoungeThread] {
        let all = store.threads.filter { $0.kind == .collection }
        var order: [String] = []
        for thread in all where !order.contains("\(thread.mine)|\(thread.authorName)") {
            order.append("\(thread.mine)|\(thread.authorName)")
        }
        return order.flatMap { key in all.filter { "\($0.mine)|\($0.authorName)" == key } }
    }

    private var favorites: some View {
        VStack(alignment: .leading, spacing: 10) {
            LoungeSectionTitle(title: "함께 보는 즐겨찾기")
            recommendControls
            if store.recommendation != nil { recommendationComposer }
            shelf
            if collections.isEmpty {
                Text("아직 나눈 즐겨찾기가 없습니다. 보던 페이지나 내 분류를 올리면 이름과 함께 보입니다.")
                    .font(.callout).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(collections) { collection($0) }
        }
    }

    @ViewBuilder
    private var recommendControls: some View {
        if let page = currentPage {
            Button("보던 페이지 추천") { store.recommend(title: page.title, url: page.url) }
                .controlSize(.small)
                .help(page.title)
        }
    }

    private var recommendationComposer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let current = store.recommendation {
                Text(current.title).font(LoungeType.serif(14).weight(.semibold))
                Text(current.categoryID == nil ? (current.links.first?.url ?? "")
                     : "링크 \(current.links.count)개를 지금 순서 그대로 올립니다.\(current.skipped > 0 ? " 공개할 수 없는 \(current.skipped)개는 뺐습니다." : "")")
                    .font(.caption).foregroundColor(palette.mutedColor).lineLimit(2)
                if current.categoryID != nil {
                    Text("올린 뒤에도 이 분류의 이름·순서·사이트 변경과 이 Mac에서 직접 넣고 뺀 것이 라운지에 반영됩니다. 동기화로 들어온 항목은 ‘공개’를 눌러야 올라갑니다. ‘공유 해제’로 끝냅니다.")
                        .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                }
                Text("처음 올린 때부터 7일이 지나면 라운지에서 내려갑니다. 수정해도 기한은 늘지 않으며, 내 즐겨찾기는 그대로입니다.")
                    .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                TextField("추천하는 이유 (선택)", text: Binding(get: { store.recommendation?.note ?? "" },
                                                          set: { store.recommendation?.note = $0 }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...5)
                    .focused($focus, equals: .reason)
                HStack {
                    Button("라운지에 올리기") { Task { await store.submitRecommendation() } }
                        .buttonStyle(.bkProminent)
                        .controlSize(.small)
                        .disabled(store.sending.contains("recommendation"))
                    Button("취소") { store.cancelRecommendation() }.controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 6).fill(palette.surfaceColor))
        .id(Self.recommendAnchor)
    }

    @ViewBuilder
    private var shelf: some View {
        if let status = store.shelfStatus, let name = status.categoryName {
            let ended = status.binding.expired == true
            if ended {
                expiredNotice("내 공유 분류 ‘\(name)’의 공유 기간(7일)이 끝났습니다.") {
                    Button("다시 공유 (새 7일)") { Task { await store.reshare(status.binding) } }
                        .controlSize(.small)
                        .disabled(status.shared.isEmpty || store.sending.contains("reshare:\(status.binding.shareID)"))
                }
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Text("즐겨찾기에서 이 분류에 직접 넣은 항목만 모두에게 보이고, 빼면 공유도 해제됩니다. 처음 올린 때부터 7일 동안 보입니다.")
                        .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
                    ForEach(status.shared) { item in
                        HStack {
                            Text(item.title).font(.caption).lineLimit(1)
                            Spacer()
                            Button("빼기") { store.removeFromShelf(bookmarkID: item.id) }.controlSize(.mini)
                        }
                    }
                    ForEach(status.waiting) { item in
                        HStack {
                            Text("\(item.title) · 이 Mac에서 공개 확인 필요").font(.caption).foregroundColor(palette.mutedColor).lineLimit(1)
                            Spacer()
                            Button("공개") { Task { await store.approve(status.binding, bookmarkID: item.id) } }.controlSize(.mini)
                        }
                    }
                    if status.blocked > 0 {
                        Text("내부망 주소 등 \(status.blocked)개는 공개하지 않습니다.").font(.caption).foregroundColor(palette.mutedColor)
                    }
                    HStack {
                        TextField("이 분류를 고른 이유 (선택)", text: $shelfNote)
                            .textFieldStyle(.roundedBorder)
                            .onAppear { shelfNote = status.binding.note ?? "" }
                            .onChange(of: status.binding.account) { _, _ in shelfNote = status.binding.note ?? "" }
                        Button("저장") { store.setShelfNote(shelfNote) }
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

    /// 모음 하나: 머리줄의 분류 제목을 눌러 접고 펴며, 사이트마다 즐겨찾기와 같은 카드를 둔다.
    private func collection(_ thread: LoungeThread) -> some View {
        let links = LoungeLinkPolicy.openable(thread.links)
        let open = Binding(get: { !store.collapsedCollections.contains(thread.ref) },
                           set: { if $0 { store.collapsedCollections.remove(thread.ref) } else { store.collapsedCollections.insert(thread.ref) } })
        let author = thread.mine ? "\(thread.authorName) (나)" : thread.authorName
        return DisclosureGroup(isExpanded: open) {
            VStack(alignment: .leading, spacing: 8) {
                // 올린 사람이 정한 순서가 읽는 순서다.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 10, alignment: .top)],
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
                collectionHeader(thread, links: links, author: author, open: open, compact: false)
                collectionHeader(thread, links: links, author: author, open: open, compact: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.bottom, 4)
    }

    /// 모음 머리줄: 제목·사이트 수 단추만 접고 펴며, 오른쪽 끝의 동작은 각각 따로 누른다.
    private func collectionHeader(_ thread: LoungeThread, links: [LoungeLink], author: String,
                                  open: Binding<Bool>, compact: Bool) -> some View {
        let trailing = compact ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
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
            trailing {
                Text(author).font(.system(size: 12, weight: .semibold)).foregroundColor(palette.accentColor)
                Text(LoungeType.stamp(milliseconds: thread.activityAt)).font(.caption2).foregroundColor(palette.mutedColor)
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
                .controlSize(.mini)
                .fixedSize()
                .disabled(store.sending.contains("copy:\(thread.ref)"))
                .help("이 모음 전체를 내 즐겨찾기의 새 분류로 복사합니다. 원본과 연결하지 않습니다.")
                .accessibilityLabel("\(author)님의 \(thread.title) 모음을 내 즐겨찾기에 담기")
        }
    }

    /// 내가 올린 모음이 계속 반영되는지, 올린 시점 그대로인지 보인다.
    @ViewBuilder
    private func connection(_ thread: LoungeThread) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if store.isShelfShare(thread) {
                Text("라운지 공유 분류와 연결됨 · 넣고 빼면 반영됩니다.")
            } else if let status = store.linkStatus(thread) {
                Text("내 분류 ‘\(status.categoryName ?? "삭제됨")’와 연결됨 · 바꾸면 반영됩니다.\(status.pending ? " (반영 대기)" : "")")
                ForEach(status.waiting) { item in
                    HStack {
                        Text("\(item.title) · 이 Mac에서 공개 확인 필요").lineLimit(1)
                        Spacer()
                        Button("공개") { Task { await store.approve(status.binding, bookmarkID: item.id) } }.controlSize(.mini)
                    }
                }
                if status.blocked > 0 { Text("내부망 주소 등 \(status.blocked)개는 공개하지 않습니다.") }
            } else {
                Text("올린 시점 그대로입니다. 즐겨찾기를 바꿔도 반영하지 않습니다.")
                if let category = store.relinkableCategory(thread) {
                    Button("‘\(category.name)’ 분류를 계속 반영으로 다시 올리기") { store.recommendCategory(categoryID: category.id) }
                        .buttonStyle(.link)
                }
            }
        }
        .font(.caption)
        .foregroundColor(palette.mutedColor)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func siteCard(_ link: LoungeLink) -> some View {
        BookmarkTileView(item: BookmarkItem(title: link.title, url: link.url, categoryID: nil), categories: [],
                         onOpen: { openLinks([link]) }, onEdit: {}, onDelete: {}, canMoveUp: false, canMoveDown: false,
                         onMoveUp: {}, onMoveDown: {}, onAssignCategory: { _ in }, isReadOnly: true)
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
                    Text(link.title).font(.system(size: 12)).lineLimit(2).multilineTextAlignment(.leading)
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
            LoungeSectionTitle(title: "지금 한마디")
            if !store.canAddPost && store.postEdit == nil { memoLimit(threads.filter(\.mine)) }
            if store.postEdit != nil || store.canAddPost || !store.draft.isEmpty { memoComposer }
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

    /// 한도(3개)에 닿으면 새로 쓰는 대신 내 글을 골라 고친다.
    private func memoLimit(_ mine: [LoungeThread]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("한마디는 한 사람이 \(LoungeLinkPolicy.maxPostsPerAccount)개까지입니다. 새로 쓰는 대신 내 글을 골라 고쳐 주세요.")
                .font(.caption).foregroundColor(palette.mutedColor).fixedSize(horizontal: false, vertical: true)
            Menu("고칠 내 글 고르기") {
                ForEach(mine) { thread in
                    Button("\(LoungeType.stamp(milliseconds: thread.createdAt)) · \(String(thread.text.prefix(30)).replacingOccurrences(of: "\n", with: " "))") {
                        store.beginEdit(thread)
                    }
                }
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.surfaceColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderColor, lineWidth: 1))
        .id(Self.memoAnchor + ".limit")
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
        let blocked = empty || store.sending.contains("draft") || (!editing && !store.canAddPost)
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
                    .textFieldStyle(.roundedBorder)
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
                    Text(draft.wrappedValue.linkTitle).font(.caption).foregroundColor(palette.mutedColor).lineLimit(1)
                }
            }
            // 칸이 좁으면 붙이기 단추를 아이콘만 보인다(이름은 도움말·접근성에 남는다).
            ViewThatFits(in: .horizontal) {
                composerActions(draft: draft, keptLinks: keptLinks, editing: editing, blocked: blocked, compact: false, submit: submit)
                composerActions(draft: draft, keptLinks: keptLinks, editing: editing, blocked: blocked, compact: true, submit: submit)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(palette.surfaceColor))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(editing ? palette.accentColor.opacity(0.45) : palette.borderColor, lineWidth: 1))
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
            .buttonStyle(.bkProminent)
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
        .background(RoundedRectangle(cornerRadius: 10).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(cardBorder, lineWidth: 1))
    }

    @ViewBuilder
    private func memoAuthor(_ thread: LoungeThread) -> some View {
        Text(thread.authorName)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundColor(thread.mine ? palette.accentColor : palette.textColor)
            .lineLimit(1)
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
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceColor))
            }
            if draft.wrappedValue.isOpen {
                VStack(alignment: .leading, spacing: 6) {
                    LoungeComposeField(text: draft.text, placeholder: "답글: 경험을 나누거나 물어보세요",
                                       canSubmit: !blocked, onSubmit: submit)
                    HStack(spacing: 6) {
                        Image(systemName: "link").font(.caption2).foregroundColor(palette.mutedColor)
                        TextField("참고 주소 (선택)", text: draft.link).textFieldStyle(.roundedBorder)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        Button("닫기") { draft.wrappedValue.isOpen = false }.controlSize(.small)
                        Button(action: submit) {
                            Label("답글 올리기", systemImage: "paperplane.fill")
                                .labelStyle(LoungeInlineLabelStyle())
                        }
                        .buttonStyle(.bkProminent)
                        .controlSize(.small)
                        .disabled(blocked)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceColor))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(palette.borderColor, lineWidth: 1))
            }
        }
        .padding(.leading, 10)
        .overlay(alignment: .leading) {
            Rectangle().fill(palette.borderColor).frame(width: 2)
        }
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
                                canSubmit: canSubmit, onSubmit: onSubmit)
                .frame(height: max(minHeight, min(height, 160)))
                .accessibilityLabel(placeholder)
        }
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(palette.cardColor))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.borderColor, lineWidth: 1))
        .help("Return 으로 보내고 Shift+Return 으로 줄을 바꿉니다")
        .onChange(of: focusRequest) { _, _ in isFocused = true }
    }
}
