import SwiftUI
import AppKit

struct VisitHistoryView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject var navModel: UnifiedNavigationModel
    @ObservedObject var store: VisitHistoryStore
    @Environment(\.bkPalette) private var palette

    @AppStorage(VisitHistoryInstantClear.defaultsKey) private var rightClickInstantClear: Bool = true
    @State private var showingClearConfirmation = false
    @State private var customDaysText: String = ""
    @State private var isSelectionMode: Bool = false
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var hoveredItemID: UUID? = nil
    @State private var searchText: String = ""
    @State private var openNotice: String? = nil
    @State private var siteFilter: VisitSiteFilter = .all

    private let gridColumns: [GridItem] = [
        GridItem(.adaptive(minimum: 150), spacing: 12)
    ]

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private let sectionDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ko_KR")
        f.dateFormat = "yyyy년 M월 d일 EEEE"
        return f
    }()

    private let sectionIDFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    init(
        appModel: AppModel,
        navModel: UnifiedNavigationModel,
        store: VisitHistoryStore
    ) {
        self.appModel = appModel
        self.navModel = navModel
        self.store = store
    }

    private var filteredItems: [VisitHistoryItem] {
        let tokens = searchText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty || siteFilter != .all else { return store.items }
        return store.items.filter { item in
            guard !item.isRedacted else { return false }
            let site = VisitSiteFilter.site(forURLString: item.urlString)
            if siteFilter != .all, site != siteFilter { return false }
            return tokens.allSatisfy { token in
                item.title.localizedCaseInsensitiveContains(token) ||
                item.urlString.localizedCaseInsensitiveContains(token) ||
                (site?.matchesAlias(token) ?? false)
            }
        }
    }

    private var groupedItems: [(sectionID: String, dateTitle: String, items: [VisitHistoryItem])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: filteredItems) { item -> Date in
            calendar.startOfDay(for: item.visitDate)
        }
        let sortedDates = grouped.keys.sorted(by: >)
        return sortedDates.map { date in
            let secID = sectionIDFormatter.string(from: date)
            let dateTitle = sectionDateFormatter.string(from: date)
            let sortedItems = grouped[date]!.sorted { $0.visitDate > $1.visitDate }
            return (sectionID: secID, dateTitle: dateTitle, items: sortedItems)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let errorMsg = store.lastErrorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.red)
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundColor(.red)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.1))
                Divider()
            }

            if store.items.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("방문 기록이 없습니다.")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if groupedItems.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("검색 결과가 없습니다.")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 24) {
                        ForEach(groupedItems, id: \.sectionID) { group in
                            VStack(alignment: .leading, spacing: 10) {
                                Text(group.dateTitle)
                                    .font(.headline)
                                    .padding(.horizontal, 4)

                                LazyVGrid(columns: gridColumns, spacing: 12) {
                                    ForEach(group.items) { item in
                                        itemCard(item)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .padding(.bottom, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(palette.bgColor)
        .onAppear {
            store.refreshExpiry()
            syncCustomDaysField()
        }
        .onChange(of: searchText) { _ in
            pruneHiddenSelections()
        }
        .onChange(of: siteFilter) { _ in
            pruneHiddenSelections()
        }
        .onChange(of: store.items) { newItems in
            // 사이드바 즉시 삭제 등 외부 삭제 후 오래된 선택 상태 제거
            let existing = Set(newItems.map(\.id))
            selectedItemIDs.formIntersection(existing)
            if newItems.isEmpty {
                isSelectionMode = false
                selectedItemIDs.removeAll()
                searchText = ""
                showingClearConfirmation = false
            }
        }
        .confirmationDialog(
            "방문 기록을 모두 삭제하시겠습니까?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("전체 기록 삭제", role: .destructive) {
                store.clearAllHistory()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("삭제된 방문 기록은 복구할 수 없습니다.")
        }
    }

    private var headerBar: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("방문 기록")
                    .font(.title2)
                    .fontWeight(.bold)
                ViewThatFits(in: .horizontal) {
                    headerActions
                    ScrollView(.horizontal, showsIndicators: false) {
                        headerActions
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
            .padding(.horizontal, 16)

            if let notice = openNotice {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)

                ForEach(VisitSiteFilter.allCases) { option in
                    if siteFilter == option {
                        Button(option.title) { siteFilter = option }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button(option.title) { siteFilter = option }
                            .buttonStyle(.bordered)
                    }
                }

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }

                TextField("제목, 주소, 알리·쿠팡 검색", text: $searchText)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .frame(minWidth: 60)

            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .background(palette.cardColor)
    }

    private var headerActions: some View {
        HStack(spacing: 8) {
            if isSelectionMode {
                Button {
                    openSelected()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.forward.app")
                        Text("선택 열기 (\(openableSelectedItems.count))")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(openableSelectedItems.isEmpty)

                Button("선택 완료") { exitSelectionMode() }
                    .buttonStyle(.bordered)

                Button("선택 해제") { selectedItemIDs.removeAll() }
                    .buttonStyle(.bordered)
                    .disabled(selectedItemIDs.isEmpty)

                Button(role: .destructive) {
                    deleteSelected()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("선택 삭제 (\(selectedItemIDs.count))")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(selectedItemIDs.isEmpty)
            } else {
                retentionControl

                Button {
                    isSelectionMode = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark.circle")
                        Text("선택")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(store.items.isEmpty)

                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                        Text("전체 삭제")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(store.items.isEmpty)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var openableSelectedItems: [VisitHistoryItem] {
        groupedItems.flatMap { $0.items }.filter {
            selectedItemIDs.contains($0.id) && !$0.isRedacted
        }
    }

    private func exitSelectionMode() {
        isSelectionMode = false
        selectedItemIDs.removeAll()
    }

    private func pruneHiddenSelections() {
        let visibleIDs = Set(groupedItems.flatMap { $0.items.map(\.id) })
        selectedItemIDs.formIntersection(visibleIDs)
    }

    private func deleteSelected() {
        guard !selectedItemIDs.isEmpty else { return }
        store.deleteItems(withIDs: selectedItemIDs)
        selectedItemIDs.removeAll()
        if store.items.isEmpty {
            isSelectionMode = false
        }
    }

    private func openSelected() {
        var seen = Set<String>()
        let urls = openableSelectedItems.map(\.urlString).filter { seen.insert($0).inserted }
        guard !urls.isEmpty else { return }
        navModel.navigateTo(
            destination: .browser,
            appModel: appModel,
            selectTool: { _ in },
            clearTool: {}
        )
        let result = appModel.openHistoryURLs(urls)
        let message: String? = result.skipped > 0
            ? "\(result.opened)개를 열었고 \(result.skipped)개는 탭 한도 등으로 열지 못했습니다."
            : nil
        openNotice = message
        if let message { appModel.browser.notice = message }
        exitSelectionMode()
    }

    private var retentionControl: some View {
        HStack(spacing: 6) {
            Picker("보관 기간", selection: Binding<Int?>(
                get: {
                    switch store.retention {
                    case .indefinite:
                        return nil
                    case .days(let d):
                        if [7, 30, 90].contains(d) {
                            return d
                        } else {
                            return -1 // custom
                        }
                    }
                },
                set: { newValue in
                    if let val = newValue {
                        if val > 0 {
                            store.setRetention(.days(val))
                            customDaysText = ""
                        }
                    } else {
                        store.setRetention(.indefinite)
                        customDaysText = ""
                    }
                }
            )) {
                Text("제한 없음 (기본값)").tag(nil as Int?)
                Text("7일").tag(Optional(7))
                Text("30일").tag(Optional(30))
                Text("90일").tag(Optional(90))
                if case .days(let d) = store.retention, ![7, 30, 90].contains(d) {
                    Text("직접 지정 (\(d)일)").tag(Optional(-1))
                }
            }
            .pickerStyle(MenuPickerStyle())
            .frame(width: 150)

            Toggle("우클릭 즉시 전체 삭제", isOn: $rightClickInstantClear)
                .toggleStyle(.checkbox)
                .help("켜면 왼쪽 사이드바의 '방문 기록'을 오른쪽 클릭할 때 확인 없이 방문 기록과 썸네일을 모두 삭제합니다. 끄면 우클릭해도 아무 일도 일어나지 않습니다.")

            HStack(spacing: 4) {
                TextField("일수", text: $customDaysText)
                    .textFieldStyle(RoundedBorderTextFieldStyle())
                    .frame(width: 50)

                Button("적용") {
                    applyCustomDays()
                }
                .buttonStyle(.bordered)
                .disabled((Int(customDaysText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) <= 0)
            }
        }
    }

    private func applyCustomDays() {
        let trimmed = customDaysText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let days = Int(trimmed), days > 0 {
            store.setRetention(.days(days))
        }
    }

    private func syncCustomDaysField() {
        if case .days(let d) = store.retention, ![7, 30, 90].contains(d) {
            customDaysText = "\(d)"
        }
    }

    @ViewBuilder
    private func itemCard(_ item: VisitHistoryItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            thumbnail(for: item)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.isRedacted ? "가려진 항목" : item.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(item.isRedacted ? .secondary : .primary)
                    .lineLimit(2)

                if !item.isRedacted {
                    Text(item.urlString)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Text(timeFormatter.string(from: item.visitDate))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(palette.cardColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    hoveredItemID == item.id
                        ? Color.secondary.opacity(0.35)
                        : Color.secondary.opacity(0.12),
                    lineWidth: 1
                )
        )
        .overlay(alignment: .topTrailing) {
            Image(systemName: selectedItemIDs.contains(item.id) ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 22))
                .foregroundColor(selectedItemIDs.contains(item.id) ? .accentColor : .secondary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.secondary.opacity(0.12)))
                .contentShape(Circle())
                .onTapGesture {
                    isSelectionMode = true
                    toggleSelection(item.id)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.isRedacted ? "가려진 항목 선택" : "\(item.title) 선택")
                .accessibilityAddTraits(.isButton)
                .accessibilityAddTraits(selectedItemIDs.contains(item.id) ? .isSelected : [])
                .accessibilityValue(selectedItemIDs.contains(item.id) ? "선택됨" : "선택 안 됨")
                .accessibilityAction {
                    isSelectionMode = true
                    toggleSelection(item.id)
                }
                .padding(6)
        }
        .contentShape(Rectangle())
        .contextMenu {
            if !item.isRedacted {
                Button("주소 복사") {
                    copyURLToClipboard(item.urlString)
                }
            }
            Button(role: .destructive) {
                deleteSingleItem(item)
            } label: {
                Text("이 기록 삭제")
            }
        }
        .onHover { isHovered in
            if isHovered {
                hoveredItemID = item.id
            } else if hoveredItemID == item.id {
                hoveredItemID = nil
            }
        }
        .onTapGesture {
            if isSelectionMode {
                toggleSelection(item.id)
            } else {
                reopenVisit(item)
            }
        }
    }

    private func thumbnail(for item: VisitHistoryItem) -> some View {
        HistoryThumbnail(item: item)
    }

    private func toggleSelection(_ id: UUID) {
        if selectedItemIDs.contains(id) {
            selectedItemIDs.remove(id)
        } else {
            selectedItemIDs.insert(id)
        }
    }

    private func deleteSingleItem(_ item: VisitHistoryItem) {
        store.deleteItems(withIDs: [item.id])
        guard !store.items.contains(where: { $0.id == item.id }) else { return }
        selectedItemIDs.remove(item.id)
        if store.items.isEmpty {
            isSelectionMode = false
        }
    }

    private func reopenVisit(_ item: VisitHistoryItem) {
        guard !item.isRedacted else { return }
        navModel.navigateTo(
            destination: .browser,
            appModel: appModel,
            selectTool: { _ in },
            clearTool: {}
        )
        appModel.openExternalURLs([item.urlString])
    }

    private func copyURLToClipboard(_ urlString: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        _ = pasteboard.setString(urlString, forType: .string)
    }
}

/// 간편 필터. 도메인은 호스트가 정확히 일치하거나 그 하위 도메인일 때만 인정한다(예: notaliexpress.com 제외).
enum VisitSiteFilter: String, CaseIterable, Identifiable {
    case all, ali, coupang
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "전체"
        case .ali: return "알리"
        case .coupang: return "쿠팡"
        }
    }

    private var domain: String? {
        switch self {
        case .all: return nil
        case .ali: return "aliexpress.com"
        case .coupang: return "coupang.com"
        }
    }

    private var aliases: [String] {
        switch self {
        case .all: return []
        case .ali: return ["알리", "알리익스프레스"]
        case .coupang: return ["쿠팡"]
        }
    }

    static func site(forURLString urlString: String) -> VisitSiteFilter? {
        guard let host = URL(string: urlString)?.host?.lowercased() else { return nil }
        for option in [VisitSiteFilter.ali, .coupang] {
            if let d = option.domain, host == d || host.hasSuffix("." + d) { return option }
        }
        return nil
    }

    func matchesAlias(_ token: String) -> Bool {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 2 else { return false }
        return aliases.contains { $0.hasPrefix(t) }
    }
}

/// 실제 사진이 없는 카드에 쓰는 사이트별 고정 색. 같은 호스트는 항상 같은 색이 나오도록 FNV-1a 해시를 사용한다.
private enum HistoryThumbnailPalette {
    static func stableColor(for host: String) -> Color {
        let normalized = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var hash: UInt64 = 146_959_810_393_466_560_3
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        let hue = Double(hash % 360) / 360.0
        let saturation = 0.55 + Double((hash >> 11) % 18) / 100.0
        let brightness = 0.46 + Double((hash >> 19) % 12) / 100.0
        return Color(hue: hue, saturation: saturation, brightness: brightness)
    }
}

private struct HistoryThumbnail: View {
    let item: VisitHistoryItem

    @Environment(\.bkPalette) private var palette
    @State private var thumbnailImage: NSImage? = nil
    @State private var fallback: ThumbnailFallback? = nil

    /// 대표사진 디코드가 끝난 뒤에만 같은 주소의 실제 페이지 사진/캐시 아이콘을 찾는다.
    private enum ThumbnailFallback {
        case pagePreview(NSImage)
        case favicon(NSImage, siteColor: Color?)
        case generated
    }

    private var domain: String {
        URL(string: item.urlString)?.host ?? ""
    }

    private var siteLabel: String {
        let host = domain.lowercased()
        if host.hasPrefix("www.") { return String(host.dropFirst(4)) }
        return host.isEmpty ? "페이지" : host
    }

    /// 제목이 주소(쿼리 포함) 형태이면 노출하지 않고 사이트 이름만 쓴다.
    private var safeTitle: String {
        let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        if t.isEmpty || lower.hasPrefix("http://") || lower.hasPrefix("https://") || t.contains("?") || t.contains("://") {
            return siteLabel
        }
        return t
    }

    private var initial: String {
        guard let candidate = domain.first(where: { $0.isLetter || $0.isNumber }) else { return "?" }
        return String(candidate).uppercased()
    }

    private var fallbackTint: Color {
        HistoryThumbnailPalette.stableColor(for: domain)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.10))

            if item.isRedacted {
                Image(systemName: "lock.fill")
                    .font(.title2)
                    .foregroundColor(.secondary)
            } else if let thumbnailImage {
                Image(nsImage: thumbnailImage)
                    .resizable()
                    .scaledToFit()
            } else if let fallback {
                fallbackContent(fallback)
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text(siteLabel)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(8)
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(4.0 / 3.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: item) {
            guard !item.isRedacted else {
                thumbnailImage = nil
                fallback = nil
                return
            }
            thumbnailImage = nil
            fallback = nil

            let work = Task.detached(priority: .utility) { () -> NSImage? in
                guard let data = item.thumbnailData else { return nil }
                guard let image = NSImage(data: data),
                      image.size.width > 0,
                      image.size.height > 0 else { return nil }
                return image
            }
            let loaded = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled else { return }

            if let loaded {
                thumbnailImage = loaded
                return
            }

            // 이미지가 없거나 디코드에 실패한 경우에만 이미 보관된 같은 주소의 페이지를 조회한다. 네트워크 요청은 하지 않는다.
            let result = await MainActor.run { () -> ThumbnailFallback? in
                let manager = BookmarkAppearanceManager.shared
                if let pagePreview = manager.pagePreview(for: item.urlString) {
                    return .pagePreview(pagePreview)
                }
                let appearance = manager.appearance(for: item.urlString)
                if let favicon = appearance?.favicon {
                    return .favicon(favicon, siteColor: appearance?.siteColor)
                }
                return .generated
            }
            guard !Task.isCancelled else { return }
            fallback = result
        }
    }

    @ViewBuilder
    private func fallbackContent(_ fallback: ThumbnailFallback) -> some View {
        switch fallback {
        case .pagePreview(let image):
            pagePreview(image)
        case .favicon(let image, let siteColor):
            favicon(image, siteColor: siteColor)
        case .generated:
            generatedFallback
        }
    }

    private func pagePreview(_ image: NSImage) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(palette.cardColor)
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
        }
    }

    @ViewBuilder
    private func favicon(_ image: NSImage, siteColor: Color?) -> some View {
        let accent = siteColor ?? fallbackTint
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(accent.opacity(0.20))
            VStack(spacing: 4) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 42, height: 42)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.white.opacity(0.55), lineWidth: 0.75)
                    )
                Text(siteLabel)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(palette.mutedColor)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(safeTitle)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(palette.textColor)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var generatedFallback: some View {
        let accent = fallbackTint
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    LinearGradient(
                        colors: [accent.opacity(0.30), accent.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(accent)
                    Text(initial)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.white)
                }
                .frame(width: 42, height: 42)

                Text(siteLabel)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundColor(palette.mutedColor)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(safeTitle)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundColor(palette.textColor)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
