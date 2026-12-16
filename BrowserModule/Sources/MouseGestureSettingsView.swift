import SwiftUI

/// '제스쳐': the one place for right-button mouse gestures and keyboard shortcuts.
struct GestureCenterView: View {
    enum Page: String, CaseIterable, Identifiable {
        case mouse = "마우스 제스쳐"
        case keyboard = "단축키"
        case trackpad = "트랙패드"
        var id: String { rawValue }
    }

    /// Narrowest content widths at which neither panel's fixed columns get cut off.
    static let mouseColumnMinWidth: CGFloat = 480
    static let keyboardColumnMinWidth: CGFloat = 380
    static let twoColumnMinWidth = mouseColumnMinWidth + 1 + keyboardColumnMinWidth

    let appModel: AppModel
    /// The page shown when there is room for only one; kept while both are shown.
    @State var page: Page = .mouse
    @State private var mouseRatio: CGFloat = 0.55
    @State private var dragStartMouseWidth: CGFloat?
    @Environment(\.bkPalette) private var palette

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let wide = width >= Self.twoColumnMinWidth && page != .trackpad
            let maxMouse = max(Self.mouseColumnMinWidth, width - 1 - Self.keyboardColumnMinWidth)
            let mouseWidth = wide ? min(maxMouse, max(Self.mouseColumnMinWidth, ((width - 1) * mouseRatio).rounded(.down))) : width
            let keyboardWidth = wide ? width - 1 - mouseWidth : width
            VStack(spacing: 0) {
                Picker("보기", selection: $page) {
                    ForEach(Page.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 420)
                .padding(.vertical, 10)
                Divider()
                // Both panels stay mounted so resizing keeps their filters and scroll positions.
                ZStack(alignment: .topLeading) {
                    column(.mouse, width: mouseWidth, wide: wide) {
                        MouseGestureSettingsView(preferences: appModel.preferences)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    column(.keyboard, width: keyboardWidth, wide: wide) {
                        KeyboardShortcutListView(appModel: appModel, addressSearch: appModel.preferences.addressSearch)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    if page == .trackpad {
                        trackpadPage
                    }
                }
                .overlay(alignment: .leading) {
                    // A Divider in a ZStack would lie flat, so the column separator is drawn directly.
                    if wide {
                        Color.clear
                            .frame(width: 9)
                            .overlay(Color(nsColor: .separatorColor).frame(width: 1))
                            .contentShape(Rectangle())
                            .onHover { hovering in
                                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                            }
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                    .onChanged { value in
                                        let base = dragStartMouseWidth ?? mouseWidth
                                        if dragStartMouseWidth == nil { dragStartMouseWidth = mouseWidth }
                                        let clamped = min(maxMouse, max(Self.mouseColumnMinWidth, base + value.translation.width))
                                        if width > 1 { mouseRatio = clamped / (width - 1) }
                                    }
                                    .onEnded { _ in dragStartMouseWidth = nil }
                            )
                            .offset(x: mouseWidth - 4)
                    }
                }
            }
        }
        .foregroundColor(palette.textColor)
        .background(palette.bgColor)
    }

    @ViewBuilder
    private var trackpadPage: some View {
        #if HTT_HOST
        if let hosted = HTDHostExport.shared.hostedFeatureSettings?("trackpadGesture") {
            hosted
        } else {
            Text("트랙패드 제스쳐 설정을 불러오지 못했습니다.").font(.caption).foregroundStyle(.secondary).padding(20)
        }
        #else
        Text("트랙패드 제스쳐는 한툴 앱에서만 설정할 수 있습니다.").font(.caption).foregroundStyle(.secondary).padding(20)
        #endif
    }

    private func column(_ kind: Page, width: CGFloat, wide: Bool, @ViewBuilder content: () -> some View) -> some View {
        let shown = page != .trackpad && (wide || page == kind)
        return VStack(spacing: 0) {
            if wide {
                Text(kind.rawValue)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                Divider()
            }
            content()
        }
        .frame(width: width)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
        .disabled(!shown)
        .accessibilityHidden(!shown)
    }
}

/// Every recognisable shape, each with its own action and on/off switch.
struct MouseGestureSettingsView: View {
    enum StateFilter: String, CaseIterable, Identifiable {
        case all = "전체"
        case assigned = "실행 중"
        case off = "꺼짐"
        case unassigned = "미지정"
        var id: String { rawValue }
    }

    /// What a row shows: the chosen action and whether drawing the shape runs it. Never on without an action.
    static func setting(_ shape: MouseGestureShape, entry: MouseGestureBinding?) -> (action: MouseGestureAction?, enabled: Bool) {
        guard let entry else { return (shape.defaultAction, shape.defaultAction != nil) }
        return (entry.action, entry.enabled && entry.action != nil)
    }

    /// 실행 중 · 꺼짐 (an action is chosen but switched off) · 미지정 (no action) do not overlap.
    static func includes(_ filter: StateFilter, action: MouseGestureAction?, enabled: Bool) -> Bool {
        switch filter {
        case .all: return true
        case .assigned: return action != nil && enabled
        case .off: return action != nil && !enabled
        case .unassigned: return action == nil
        }
    }

    private struct Group: Identifiable {
        let title: String
        let shapes: [MouseGestureShape]
        var id: String { title }
    }

    @ObservedObject var preferences: BrowserPreferences
    @Environment(\.bkPalette) private var palette

    @State private var query = ""
    @State private var stateFilter: StateFilter = .all
    /// 0 = every length.
    @State private var length = 0
    @State private var confirmingReset = false

    var body: some View {
        let entries = Dictionary(preferences.mouseGestureBindings.map { ($0.strokes, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = Self.groups(entries: entries, query: query, state: stateFilter, length: length)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                header
                filters
                if groups.isEmpty {
                    Text("조건에 맞는 모양이 없습니다.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(groups) { group in
                    Text("\(group.title) (\(group.shapes.count))")
                        .font(.headline)
                        .padding(.top, 10)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.shapes) { shape in
                        row(shape, entry: entries[shape.code])
                        Divider()
                    }
                }
                footer
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .foregroundColor(palette.textColor)
        .background(palette.bgColor)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("마우스 제스쳐 사용", isOn: Binding(
                get: { preferences.mouseGesturesEnabled },
                set: { preferences.setMouseGesturesEnabled($0) }
            ))
            .toggleStyle(.switch)
            Text("한툴의 스크롤되는 모든 곳에서 마우스 오른쪽 버튼을 누른 채 화살표 모양으로 끌고 놓으면 실행됩니다. 맨 위로·맨 아래로는 누른 자리의 스크롤 영역에 적용됩니다. 끌지 않고 누르면 원래 오른쪽 메뉴가 열립니다. 한 번 또는 두 번 긋는 모양 \(MouseGestureShape.all.count)가지가 아래에 있습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("방향을 여러 번 바꾸면 마지막 두 방향만 인식합니다. 예: ↑↓→는 ↓→, ↑→←↑는 ←↑, →←→는 ←→. 같은 방향을 이어서 끌면 한 번으로 칩니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("모양마다 아래에서 정한 동작만 실행됩니다. ‘지정 안 함’이거나 ‘사용’을 끈 모양은 다른 모양의 동작으로 넘어가지 않고 원래 오른쪽 메뉴가 열립니다. 새 모양은 동작을 고른 다음 ‘사용’을 켜세요. 마지막 두 방향에 동작이 없어도 앞서 그은 방향이나 한 방향 제스쳐로 대신하지 않습니다. 읽힌 방향이 하나 이하인 비스듬한 끌기는 시작과 끝 위치로 위·아래·왼쪽·오른쪽을 판단할 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !preferences.mouseGesturesEnabled {
                Text("지금은 꺼져 있어 아래 제스쳐가 모두 실행되지 않습니다.")
                    .font(.caption.bold())
                    .foregroundColor(palette.warnColor)
            }
            if let error = preferences.errorMessage {
                Text(error).font(.caption).foregroundColor(palette.dangerColor)
            }
        }
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("찾기: ↓← · DL · 아래 왼쪽 · 새 탭", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("제스쳐 찾기")
            HStack(spacing: 12) {
                Picker("상태", selection: $stateFilter) {
                    ForEach(StateFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
                Picker("긋는 횟수", selection: $length) {
                    Text("전체").tag(0)
                    ForEach(1...MouseGestureShape.maxStrokes, id: \.self) { Text("\($0)번").tag($0) }
                }
                .fixedSize()
                Spacer(minLength: 0)
                Button("모두 기본값으로…") { confirmingReset = true }
                    .disabled(preferences.mouseGestureBindings.isEmpty)
                    .confirmationDialog("제스쳐 설정을 모두 기본값으로 되돌릴까요?", isPresented: $confirmingReset) {
                        Button("되돌리기", role: .destructive) { preferences.resetMouseGestures() }
                    } message: {
                        Text("직접 지정하거나 끈 설정이 지워집니다.")
                    }
            }
        }
    }

    private var footer: some View {
        Text("""
        실행되지 않는 곳: 한 줄 입력칸에서 시작한 끌기, 스크롤되지 않는 화면(브라우저의 웹페이지·시작 화면·라운지는 \
        예외), 다른 앱. 뒤로·앞으로·새로고침·탭 닫기·탭 이동은 위에 적힌 브라우저 화면에서만 실행됩니다. 한 번 긋기는 \
        40pt 이상, 두 번 이상 그을 때는 각 획이 30pt 이상이어야 하고, 비스듬한 선은 획으로 읽지 않습니다. 지원하지 않는 곳에서 \
        그리면 안내가 잠깐 표시됩니다. 제스쳐 설정은 이 Mac에만 저장됩니다.
        """)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 8)
    }

    private func row(_ shape: MouseGestureShape, entry: MouseGestureBinding?) -> some View {
        let (action, enabled) = Self.setting(shape, entry: entry)
        return HStack(alignment: .top, spacing: 10) {
            Text(shape.arrows)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 44, alignment: .leading)
                .accessibilityLabel(shape.spokenName)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.detail(shape, action: action, enabled: enabled, changed: entry != nil))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker("\(shape.spokenName) 동작", selection: Binding(
                get: { action },
                set: { preferences.setMouseGesture(shape.code, action: $0, enabled: enabled) }
            )) {
                Text("지정 안 함").tag(MouseGestureAction?.none)
                ForEach(MouseGestureAction.allCases) { option in
                    Text(option == shape.defaultAction ? "\(option.title) (기본)" : option.title)
                        .tag(MouseGestureAction?.some(option))
                }
            }
            .labelsHidden()
            .frame(width: 190)
            Toggle("\(shape.spokenName) 사용", isOn: Binding(
                get: { enabled },
                set: { preferences.setMouseGesture(shape.code, action: action, enabled: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .disabled(action == nil)
            .help(action == nil ? "동작을 먼저 고르세요" : enabled ? "이 모양 끄기" : "이 모양 켜기")
        }
    }

    private static func detail(_ shape: MouseGestureShape, action: MouseGestureAction?, enabled: Bool, changed: Bool) -> String {
        var lines: [String] = []
        if let action, enabled {
            lines.append("\(action.explanation) 적용: \(action.availabilityText)")
        } else if action != nil {
            lines.append("꺼짐 — ‘사용’을 켜야 실행됩니다.")
        } else {
            lines.append("지정 안 함 — 아무 동작도 하지 않습니다. 동작을 고른 뒤 ‘사용’을 켜세요.")
        }
        if shape.isShake { lines.append("좌우 흔들기 · 여러 번 흔들면 마지막 두 방향으로 정해집니다.") }
        if changed { lines.append("직접 바꾼 설정") }
        return lines.joined(separator: "\n")
    }

    // MARK: Filtering

    /// Shapes with a built-in action or a user setting come first; the unused ones follow, grouped by stroke count.
    private static func groups(entries: [String: MouseGestureBinding], query: String,
                               state: StateFilter, length: Int) -> [Group] {
        let shapes = MouseGestureShape.all.filter { shape in
            let (action, enabled) = setting(shape, entry: entries[shape.code])
            guard length == 0 || shape.strokes.count == length,
                  includes(state, action: action, enabled: enabled) else { return false }
            return matches(shape, action: action, query: query)
        }
        let isFirst = { (shape: MouseGestureShape) in shape.defaultAction != nil || entries[shape.code] != nil }
        var result = [Group(title: "기본·지정한 제스쳐", shapes: shapes.filter(isFirst))]
        for count in 1...MouseGestureShape.maxStrokes {
            result.append(Group(title: "\(count)번 긋기 · 미지정",
                                shapes: shapes.filter { !isFirst($0) && $0.strokes.count == count }))
        }
        return result.filter { !$0.shapes.isEmpty }
    }

    /// Arrows, U/D/L/R or Korean direction words match the start of a shape; any text also matches the action name.
    static func matches(_ shape: MouseGestureShape, action: MouseGestureAction?, query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        var code = text.uppercased()
        for (word, letter) in [("오른쪽", "R"), ("왼쪽", "L"), ("아래", "D"), ("위", "U"),
                               ("→", "R"), ("←", "L"), ("↓", "D"), ("↑", "U"), (" ", ""), (",", "")] {
            code = code.replacingOccurrences(of: word, with: letter)
        }
        if !code.isEmpty, code.allSatisfy({ "UDLR".contains($0) }) { return shape.code.hasPrefix(code) }
        return action?.title.localizedCaseInsensitiveContains(text) ?? false
    }
}

// MARK: - Keyboard shortcuts

/// The app-wide shortcuts come from the host (it owns their registration and controls); the browser keys are here.
struct KeyboardShortcutListView: View {
    let appModel: AppModel
    @ObservedObject var addressSearch: AddressSearchStore
    @Environment(\.bkPalette) private var palette

    /// Fixed keys handled by `MainWindowKeyMonitor` and the views named in each group.
    private static let browserKeys: [(title: String, rows: [(keys: String, what: String)])] = [
        ("브라우저 (바꿀 수 없음)", [
            ("⌘T", "새 탭 (브라우저·플래너)"),
            ("⌘W", "현재 탭 닫기 · AI 패널에 입력 중이면 패널 닫기"),
            ("⌘L", "주소창으로 이동 (브라우저·플래너)"),
            ("⌘← · ⌘[", "뒤로 가기 (브라우저·플래너)"),
            ("⌘+ · ⌘−", "페이지 확대·축소 (브라우저·플래너)"),
            ("⌘0", "페이지 원래 크기 (웹페이지에서는 메뉴의 ⌘0보다 먼저 적용)"),
            ("마우스 옆 뒤로 버튼", "뒤로 가기")
        ]),
        ("주소창 추천 목록·탭 모아 보기 (바꿀 수 없음)", [
            ("↑ · ↓", "주소창 추천 항목 이동"),
            ("Return", "추천 항목 열기 · 탭 모아 보기에서 첫 번째 탭 열기"),
            ("Esc", "추천 목록·탭 모아 보기 닫기")
        ])
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                #if HTT_HOST
                if let hosted = HTDHostExport.shared.hostedFeatureSettings?("shortcuts") {
                    hosted
                } else {
                    Text("한툴 공통 단축키 정보를 불러오지 못했습니다.").font(.caption).foregroundStyle(.secondary)
                }
                #endif

                ForEach(Self.browserKeys, id: \.title) { group in
                    GroupBox(group.title) {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(group.rows, id: \.keys) { item in
                                HStack(alignment: .top, spacing: 10) {
                                    Text(item.keys).font(.body.weight(.semibold)).frame(width: 150, alignment: .leading)
                                    Text(item.what).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                        .padding(8)
                    }
                }

                GroupBox("주소창 앱 단축키 (바꿀 수 있음)") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("주소창에 별명을 입력해 앱을 실행하는 단축키입니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if addressSearch.appShortcuts.isEmpty {
                            Text("등록한 항목이 없습니다.").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(addressSearch.appShortcuts) { shortcut in
                            HStack(spacing: 10) {
                                Text(shortcut.alias).font(.body.weight(.semibold)).frame(width: 150, alignment: .leading)
                                Text(shortcut.displayName)
                            }
                        }
                        Button("추가·수정…") {
                            #if HTT_HOST
                            UnifiedNavigationModel.shared.openBrowserSettingsPane(
                                .address, appModel: appModel,
                                selectTool: { HTDHostExport.shared.selectToolFromSidebar($0) },
                                clearTool: { HTDHostExport.shared.clearHostedTool() })
                            #else
                            UnifiedNavigationModel.shared.openBrowserSettingsPane(
                                .address, appModel: appModel, selectTool: { _ in }, clearTool: {})
                            #endif
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .foregroundColor(palette.textColor)
        .background(palette.bgColor)
    }
}
