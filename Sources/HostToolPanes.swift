import SwiftUI
import AppKit
import HTTHTDCore
import HTTThemeCore
import ServiceManagement

// 왼쪽 사이드바는 이동만 맡는다. 아래 세 본문(캡처·녹화, 받아쓰기, 앱 설정)이 선택·상세·실행을 모두 담는다.
// 동작과 상태는 상단 상태 메뉴(NSMenu)와 같은 원본을 쓴다: 호스트 명령 묶음(HTDHostCommandSection)과
// 각 컨트롤러(HandyDictationController, HanCaptureStudio, HanCaptureShortcuts). 별도 상태·창은 만들지 않는다.

// MARK: - 공통 바탕

private struct HostPaneScaffold<Content: View>: View {
    /// 지정하면 본문을 이 폭까지만 쓰고 창 가운데에 둔다. nil이면 기존처럼 전체 폭.
    var maxContentWidth: CGFloat? = nil
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    content
                }
                .padding(24)
                .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: maxContentWidth == nil ? .leading : .center)
            }
            // 진단 링크 등에서 같은 화면의 설정 행으로 스크롤만 한다(값은 바꾸지 않음).
            .onReceive(NotificationCenter.default.publisher(for: .httScrollToSettingsRow)) { note in
                guard let rowID = note.object as? String else { return }
                withAnimation { proxy.scrollTo(rowID, anchor: .top) }
            }
        }
    }
}

@MainActor
private enum HostPaneTheme {
    static func secondary(_ scheme: ColorScheme) -> Color {
        HTTAppearanceStore.shared.palette(for: scheme).text2
    }

    static func settingsTokens(envPalette: HTTPaletteTokens?) -> HTTPaletteTokens {
        envPalette ?? HTTThemeCenter.shared.paletteID.tokens
    }

    static func settingsPalette(envPalette: HTTPaletteTokens?) -> HTTThemePalette {
        HTTThemePalette(tokens: settingsTokens(envPalette: envPalette))
    }

    static func warmControlFill(_ palette: HTTThemePalette, hovered: Bool) -> Color {
        hovered ? palette.accentSoft : palette.surface
    }

    static func warmControlBorder(_ palette: HTTThemePalette, hovered: Bool) -> Color {
        hovered ? palette.accent.opacity(0.45) : palette.border2
    }
}

// MARK: - 화면 번역 동작(상태·실행·취소·원문보기)

/// 화면 번역 본문의 실행 카드. 상단 상태 메뉴와 같은 번역 명령(translationActions)을 쓴다.
struct TranslationActionsCard: View {
    var fallbackStart: () -> Void
    @ObservedObject private var hostExport = HTDHostExport.shared
    @Environment(\.colorScheme) private var colorScheme

    private static let screenItemIDs = ["tools.screenCaptureToggle", "tools.primaryAction", "tools.status"]

    private var items: [HTDHostCommandItem] {
        let all = hostExport.hostCommandSections.first { $0.id == "translationActions" }?.items ?? []
        return Self.screenItemIDs.compactMap { id in all.first { $0.id == id } }
    }

    var body: some View {
        Group {
            if items.isEmpty {
                HStack {
                    Button(action: fallbackStart) {
                        Label("캡처 모드 시작", systemImage: "viewfinder")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Spacer()
                }
            } else {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(items) { item in
                            if item.kind.isInfo {
                                Label(item.title, systemImage: "info.circle")
                                    .font(.callout)
                                    .foregroundStyle(HostPaneTheme.secondary(colorScheme))
                            } else {
                                HStack(spacing: 10) {
                                    let isStart = item.id == "tools.screenCaptureToggle"
                                    Button {
                                        item.perform?()
                                        hostExport.refreshHostCommands()
                                    } label: {
                                        Label(item.title, systemImage: item.systemImage ?? "viewfinder")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(isStart ? .large : .regular)
                                    .disabled(!item.isEnabled || item.perform == nil)
                                    if let hint = item.shortcutHint, !hint.isEmpty {
                                        Text(hint)
                                            .font(.caption)
                                            .foregroundStyle(HostPaneTheme.secondary(colorScheme))
                                    }
                                    Spacer(minLength: 0)
                                }
                                .help(item.toolTip ?? item.title)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                } label: {
                    Label("번역 동작", systemImage: "wand.and.stars")
                        .font(.headline)
                }
            }
        }
        .onAppear { hostExport.refreshHostCommands() }
    }
}

private extension HTDHostCommandItem.Kind {
    var isInfo: Bool {
        if case .info = self { return true }
        return false
    }
}

// MARK: - 캡처·녹화

struct CaptureToolPane: View {
    @ObservedObject private var shortcuts = HanCaptureShortcuts.shared
    @ObservedObject private var hostExport = HTDHostExport.shared
    @Environment(\.colorScheme) private var colorScheme

    private var secondary: Color { HostPaneTheme.secondary(colorScheme) }

    var body: some View {
        HostPaneScaffold {
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Text("편집·저장·녹화 목록을 한 곳에서 다루는 캡처 스튜디오 창을 엽니다. 이미 열려 있고 진행 중인 작업이 없으면 새로 캡처합니다.")
                        .font(.callout)
                        .foregroundStyle(secondary)
                    Button {
                        HanCaptureStudio.shared.showOrRecapture()
                    } label: {
                        Label("스튜디오 열기", systemImage: "camera.viewfinder")
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("스튜디오", systemImage: "rectangle.on.rectangle").font(.headline)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    captureRow(
                        title: "전체 화면", symbol: "macwindow.on.rectangle", hint: "⇧⌘3",
                        detail: "지금 화면 전체를 캡처합니다."
                    ) { HanCaptureStudio.shared.captureFromMenu(mode: .screen) }
                    Divider()
                    captureRow(
                        title: "영역·창", symbol: "crop", hint: "⇧⌘4",
                        detail: "영역을 끌어 고르며, 선택 중 Space를 누르면 창 선택으로 바뀝니다."
                    ) { HanCaptureStudio.shared.captureFromMenu(mode: .region) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("화면 캡처", systemImage: "camera.shutter.button").font(.headline)
            }

            // 녹화 상태는 관찰 대상이 아니므로 1초마다 다시 읽는다.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                recordingGroup
            }

            shortcutGroup
        }
        .onAppear { hostExport.refreshHostCommands() }
    }

    private func captureRow(
        title: String, symbol: String, hint: String, detail: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body)
                Text(detail).font(.callout).foregroundStyle(secondary)
            }
            Spacer(minLength: 12)
            Text(hint).font(.caption).foregroundStyle(secondary)
            Button(action: action) {
                Label("캡처", systemImage: symbol)
            }
            .buttonStyle(.bordered)
        }
    }

    private var recordingGroup: some View {
        let isRecording = HanCaptureStudio.shared.isRecordingActive
        return GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: isRecording ? "record.circle.fill" : "record.circle")
                        .foregroundStyle(isRecording ? Color.red : secondary)
                    Text(isRecording ? "녹화 중입니다." : "녹화 중이 아닙니다.")
                        .font(.body)
                    Spacer()
                    Text("⇧⌘5").font(.caption).foregroundStyle(secondary)
                }
                HStack(spacing: 10) {
                    Button {
                        HanCaptureStudio.shared.startRecordingPicker(fromHotkey: false)
                    } label: {
                        Label("녹화 선택", systemImage: "record.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(isRecording)
                    Button {
                        HanCaptureStudio.shared.stopRecordingFromMenu()
                    } label: {
                        Label("녹화 완료", systemImage: "stop.circle.fill")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isRecording)
                    Spacer()
                }
                Text("녹화 영역(영역·디스플레이)은 선택 창에서 고릅니다. 화면 녹화 권한이 없으면 시스템 설정 안내가 나타납니다.")
                    .font(.callout)
                    .foregroundStyle(secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: {
            Label("화면 녹화", systemImage: "video").font(.headline)
        }
    }

    private var shortcutGroup: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(shortcuts.statuses) { status in
                    HStack(spacing: 10) {
                        Text(status.action.keyDisplay)
                            .font(.system(.body, design: .monospaced))
                            .frame(width: 48, alignment: .leading)
                        Text(status.action.title).font(.body)
                        Spacer()
                        Text(status.shortBadge)
                            .font(.caption)
                            .foregroundStyle(status.isAvailable ? Color.green : Color.orange)
                    }
                    .help(status.statusDescription)
                }
                if let banner = shortcuts.statusSummaryBanner, !banner.isEmpty {
                    Label(banner, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(Color.orange)
                }
                if shortcuts.needsPermissionForFallback {
                    Button {
                        shortcuts.openAccessibilitySettings()
                    } label: {
                        Label("손쉬운 사용 권한 열기…", systemImage: "lock.shield")
                    }
                    .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        } label: {
            Label("단축키 상태", systemImage: "keyboard").font(.headline)
        }
    }
}

// MARK: - 받아쓰기

struct DictationToolPane: View {
    /// 컨트롤러 상태가 바뀔 때마다 상태 메뉴와 같은 경로(onMenuStateChanged → 명령 새로고침)로 본문도 다시 그려진다.
    @ObservedObject private var hostExport = HTDHostExport.shared
    @Environment(\.colorScheme) private var colorScheme

    private var secondary: Color { HostPaneTheme.secondary(colorScheme) }

    var body: some View {
        let controller = HandyDictationController.shared
        let state = controller.state
        let selected = controller.selectedModel
        let isDownloading: Bool = {
            if case .downloading = state { return true }
            return false
        }()

        HostPaneScaffold {
            // 사용·상태
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: Binding(
                        get: { controller.menuIsOn },
                        set: { _ in
                            controller.toggleEnabled()
                            hostExport.refreshHostCommands()
                        }
                    )) {
                        Text("받아쓰기 사용").font(.body)
                    }
                    .toggleStyle(.switch)
                    .disabled(isDownloading)

                    Label(statusText(state), systemImage: statusSymbol(state))
                        .font(.callout)
                        .foregroundStyle(statusColor(state))

                    if state == .needsModel {
                        Button {
                            controller.toggleEnabled()
                        } label: {
                            Label("모델 복구", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.bordered)
                    }

                    if let notice = controller.lastNotice {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: notice.isError ? "exclamationmark.triangle.fill" : "info.circle")
                                .foregroundStyle(notice.isError ? Color.orange : secondary)
                            Text(notice.message)
                                .font(.callout)
                                .foregroundStyle(notice.isError ? Color.orange : secondary)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                            Text(notice.date, style: .time)
                                .font(.caption)
                                .foregroundStyle(secondary)
                        }
                    }

                    Text("🌐(Fn) 키를 두 번 탭하면 녹음을 시작하고, 녹음 중 한 번 탭하면 끝내고 받아씁니다. Esc는 취소입니다. 인식은 이 Mac 안에서만 이루어집니다.")
                        .font(.callout)
                        .foregroundStyle(secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("받아쓰기", systemImage: "mic").font(.headline)
            }

            // 모델 설치·선택
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("인식 모델", selection: Binding<HandyDictationModel>(
                        get: { controller.selectedModel },
                        set: { model in
                            controller.selectModel(model)
                            hostExport.refreshHostCommands()
                        }
                    )) {
                        ForEach(HandyDictationModel.allCases, id: \.self) { model in
                            Text("\(model.koreanName) · \(model.sizeLabel)\(controller.isModelInstalled(model) ? " · 설치됨" : "")")
                                .tag(model)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .disabled(!controller.canChangeModel)

                    Text(selected.detail)
                        .font(.callout)
                        .foregroundStyle(secondary)

                    if case .downloading(let percent) = state {
                        let target = controller.downloadingModel ?? selected
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("\(target.shortName) 내려받는 중 \(percent)%")
                                    .font(.callout)
                                Spacer()
                                Button("취소") {
                                    controller.toggleEnabled()
                                    hostExport.refreshHostCommands()
                                }
                                .controlSize(.small)
                            }
                            ProgressView(value: Double(percent), total: 100)
                        }
                    } else if !controller.canChangeModel {
                        Text("녹음·변환·내려받기 중에는 모델을 바꿀 수 없습니다.")
                            .font(.callout)
                            .foregroundStyle(secondary)
                    } else {
                        Text("설치되지 않은 모델을 고르면 내려받기 확인창이 나타납니다. 저장 공간 제한(1GB) 때문에 모델은 하나만 설치됩니다.")
                            .font(.callout)
                            .foregroundStyle(secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("인식 모델", systemImage: "slider.horizontal.3").font(.headline)
            }

            // 언어
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("인식 언어", selection: Binding<HandyDictationLanguage>(
                        get: { controller.selectedLanguage },
                        set: { language in
                            controller.selectLanguage(language)
                            hostExport.refreshHostCommands()
                        }
                    )) {
                        ForEach(HandyDictationLanguage.allCases, id: \.self) { language in
                            Text(language.koreanName).tag(language)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("인식 언어", systemImage: "globe").font(.headline)
            }

            // 마지막 받아쓰기 복사
            GroupBox {
                HStack(spacing: 12) {
                    if let text = controller.lastTranscript, !text.isEmpty {
                        Text("마지막 받아쓰기 \(text.count)자")
                            .font(.body)
                    } else {
                        Text("아직 받아쓴 내용이 없습니다.")
                            .font(.body)
                            .foregroundStyle(secondary)
                    }
                    Spacer()
                    Button {
                        controller.copyLastTranscript()
                        hostExport.refreshHostCommands()
                    } label: {
                        Label("마지막 받아쓰기 복사", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .disabled((controller.lastTranscript ?? "").isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("복사", systemImage: "doc.on.clipboard").font(.headline)
            }
        }
        .onAppear { hostExport.refreshHostCommands() }
    }

    private func statusText(_ state: HandyDictationController.State) -> String {
        switch state {
        case .off: return "꺼져 있습니다."
        case .idle: return "켜져 있습니다. 🌐(Fn)를 두 번 눌러 시작하세요."
        case .downloading(let percent): return "모델을 내려받는 중입니다 (\(percent)%)."
        case .needsModel: return "선택한 모델 파일이 없어 복구가 필요합니다."
        case .recording: return "녹음 중입니다. 🌐를 한 번 누르면 끝내고, Esc는 취소합니다."
        case .transcribing: return "변환 중입니다. Esc로 취소할 수 있습니다."
        }
    }

    private func statusSymbol(_ state: HandyDictationController.State) -> String {
        switch state {
        case .off: return "mic.slash"
        case .idle: return "mic"
        case .downloading: return "arrow.down.circle"
        case .needsModel: return "exclamationmark.triangle"
        case .recording: return "record.circle.fill"
        case .transcribing: return "waveform"
        }
    }

    private func statusColor(_ state: HandyDictationController.State) -> Color {
        switch state {
        case .needsModel: return .orange
        case .recording: return .red
        default: return secondary
        }
    }
}

// MARK: - 앱 설정·진단

extension Notification.Name {
    static let httScrollToSettingsRow = Notification.Name("HTTScrollToSettingsRow")
}

private struct DiagnosticsWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private enum DiagnosticBadgeTone {
    case positive
    case warning
    case neutral

    func foreground(in tokens: HTTPaletteTokens) -> Color {
        switch self {
        case .positive: return .htt(tokens.olive)
        case .warning: return .htt(tokens.warnInk)
        case .neutral: return .htt(tokens.ink2)
        }
    }

    func background(in tokens: HTTPaletteTokens) -> Color {
        switch self {
        case .positive: return .htt(tokens.oliveSoft)
        case .warning: return .htt(tokens.orangeSoft)
        case .neutral: return .htt(tokens.surface2)
        }
    }

    func border(in tokens: HTTPaletteTokens) -> Color {
        switch self {
        case .positive: return .htt(tokens.olive).opacity(0.30)
        case .warning: return .htt(tokens.warnLine)
        case .neutral: return .htt(tokens.line2)
        }
    }
}

/// 항목별 실제 진단 결과. 색만으로 구분하지 않도록 기호와 짧은 한국어 문구를 함께 쓴다.
private enum DiagnosticState {
    case ok, off, warning, failure, unknown

    var symbol: String {
        switch self {
        case .ok: return "checkmark.circle.fill"
        case .off: return "minus.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    func color(in tokens: HTTPaletteTokens) -> Color {
        // 테마 강조색(갈색 계열)으로 치환되지 않도록 상태 의미색을 직접 지정한다.
        let dark = tokens.isDark
        switch self {
        case .ok: return Color(red: dark ? 0.29 : 0.10, green: dark ? 0.87 : 0.50, blue: dark ? 0.50 : 0.23)
        case .warning: return Color(red: dark ? 1.00 : 0.78, green: dark ? 0.66 : 0.37, blue: dark ? 0.29 : 0.00)
        case .failure: return Color(red: dark ? 1.00 : 0.78, green: dark ? 0.42 : 0.10, blue: dark ? 0.42 : 0.10)
        case .off, .unknown: return .htt(tokens.ink2)
        }
    }
}

private struct DiagnosticStateLabel: View {
    let state: DiagnosticState
    let text: String
    @Environment(\.httPalette) private var envPalette

    var body: some View {
        let color = state.color(in: HostPaneTheme.settingsTokens(envPalette: envPalette))
        HStack(spacing: 4) {
            Image(systemName: state.symbol)
                .font(.system(size: 12, weight: .semibold))
                .accessibilityHidden(true)
            Text(text)
                .font(.callout.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .fixedSize(horizontal: true, vertical: false)
        .frame(width: 92, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("상태: \(text)")
    }
}

private struct DiagnosticRowEntry: Identifiable {
    let id: String
    let label: String
    let badge: String
    let tone: DiagnosticBadgeTone
    let detail: String
    let actionTitle: String?
    let actionEnabled: Bool
    let performAction: (() -> Void)?
    /// 짧은 경로 안내(예: 한툴 안의 켜는 위치). 없으면 숨김.
    var hint: String? = nil
    /// 설정 화면으로 이동만 하는 링크(권한·설정 값을 바꾸지 않음).
    var links: [DiagnosticLink] = []
    /// 있으면 배지 대신 네이티브 스위치를 보여준다(사용자 클릭 때만 perform).
    var toggle: DiagnosticToggle? = nil
    /// 단축키 값처럼 이름 옆에 보조색으로 보여줄 짧은 값.
    var value: String? = nil
    /// 실제 진단 결과에서 정한 상태. 값을 못 얻으면 미확인.
    var state: DiagnosticState = .unknown
    var stateText: String = "미확인"
}

private struct DiagnosticToggle {
    let isOn: Bool
    let isEnabled: Bool
    let perform: () -> Void
}

private struct DiagnosticSwitchRow: View {
    let label: String
    let toggle: DiagnosticToggle
    @State private var busy = false

    var body: some View {
        Toggle(label, isOn: Binding(
            get: { toggle.isOn },
            set: { _ in
                guard !busy else { return }
                busy = true
                toggle.perform()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { busy = false }
            }
        ))
        .labelsHidden()
        .toggleStyle(.switch)
        .controlSize(.small)
        .disabled(!toggle.isEnabled || busy)
        .accessibilityLabel(label)
    }
}

private struct DiagnosticLink: Identifiable {
    let title: String
    let systemImage: String
    let perform: () -> Void
    var id: String { title }
}

private struct DiagnosticStatusBadge: View {
    let text: String
    let tone: DiagnosticBadgeTone

    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.httPalette) private var envPalette

    private var tokens: HTTPaletteTokens {
        HostPaneTheme.settingsTokens(envPalette: envPalette)
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(tone.foreground(in: tokens))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: 78, height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tone.background(in: tokens))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(tone.border(in: tokens), lineWidth: 0.75)
            )
            .accessibilityLabel(text)
    }
}

private struct SquareIconControlButton: View {
    let accessibilityName: String
    let systemImage: String
    let helpText: String
    let isEnabled: Bool
    let action: () -> Void

    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.httPalette) private var envPalette
    @State private var isHovered = false

    private var palette: HTTThemePalette {
        HostPaneTheme.settingsPalette(envPalette: envPalette)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isEnabled ? palette.text : palette.muted)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(HostPaneTheme.warmControlFill(palette, hovered: isEnabled && isHovered))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(HostPaneTheme.warmControlBorder(palette, hovered: isEnabled && isHovered), lineWidth: 0.85)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.45)
        .disabled(!isEnabled)
        .onHover { isHovered = $0 }
        .accessibilityLabel(accessibilityName)
        .help(helpText)
    }
}

private struct WarmSettingsCard<Content: View, Accessory: View>: View {
    let title: String
    let systemImage: String
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    init(
        title: String,
        systemImage: String,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accessory = accessory()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label(title, systemImage: systemImage)
                    .font(.headline)
                    .foregroundStyle(HTTStyle(.ink))
                accessory
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(HTTStyle(.card))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(HTTStyle(.line), lineWidth: 1)
            )
        }
    }
}

private extension WarmSettingsCard where Accessory == EmptyView {
    init(title: String, systemImage: String, @ViewBuilder content: () -> Content) {
        self.init(title: title, systemImage: systemImage, accessory: { EmptyView() }, content: content)
    }
}

struct AppSettingsToolPane: View {
    @ObservedObject private var hostExport = HTDHostExport.shared
    @ObservedObject private var shortcuts = HanCaptureShortcuts.shared
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @State private var confirmQuit = false
    @State private var confirmRestart = false
    @State private var diagnosticsWidth: CGFloat = 0
    @Environment(\.httPalette) private var envPalette

    private var currentTokens: HTTPaletteTokens {
        HostPaneTheme.settingsTokens(envPalette: envPalette)
    }

    private var palette: HTTThemePalette {
        HTTThemePalette(tokens: currentTokens)
    }

    private var secondary: Color { palette.text2 }

    private var appItems: [HTDHostCommandItem] {
        hostExport.hostCommandSections.first { $0.id == "app" }?.items ?? []
    }

    private var settingsItem: HTDHostCommandItem? {
        appItems.first { $0.id == "app.settings" }
    }

    private var defaultBrowserItem: HTDHostCommandItem? {
        appItems.first { $0.id == "app.defaultBrowser" }
    }

    private var checkUpdatesItem: HTDHostCommandItem? {
        appItems.first { $0.id == "app.checkUpdates" }
    }

    private var autoUpdateItem: HTDHostCommandItem? {
        appItems.first { $0.id == "app.autoUpdate" }
            ?? diagnosticsChildren.first { $0.id == "diag.autoUpdate" }
    }

    private var warningItems: [HTDHostCommandItem] {
        appItems.filter { $0.id.hasPrefix("app.warning") }
    }

    private var diagnosticsChildren: [HTDHostCommandItem] {
        if case .submenu(let children)? = appItems.first(where: { $0.id == "app.diagnostics" })?.kind {
            return children
        }
        return []
    }

    private var quitItem: HTDHostCommandItem? {
        appItems.first { $0.id == "app.quit" }
    }

    private var restartItem: HTDHostCommandItem? {
        appItems.first { $0.id == "app.restart" }
    }

    private var diagnosticEntries: [DiagnosticRowEntry] {
        let loginAction = diagnosticsChildren.first { $0.id == "diag.loginItemSettings" }
        let loginToggle = diagnosticsChildren.first { $0.id == "diag.loginItemToggle" }
        let macManagementAction = diagnosticsChildren.first { $0.id == "diag.macManagementEnable" }
        let accessibilityAction = diagnosticsChildren.first { $0.id == "diag.accessibilitySettings" }

        return diagnosticsChildren.compactMap { item -> DiagnosticRowEntry? in
            guard case .info = item.kind else { return nil }
            let parsed = splitDiagnosticTitle(item.title)

            if item.id.hasPrefix("diag.captureShortcut."),
               let indexString = item.id.split(separator: ".").last,
               let index = Int(indexString),
               index >= 0, index < shortcuts.statuses.count {
                let status = shortcuts.statuses[index]
                let needsFallbackPermission = !status.isAvailable && shortcuts.needsPermissionForFallback
                let badge: String
                let tone: DiagnosticBadgeTone
                let detail: String
                let state: DiagnosticState
                let stateText: String
                switch status.method {
                case .carbonExclusive, .hidHeadTap, .sessionHeadTap:
                    badge = "등록됨"
                    state = .ok
                    stateText = "등록됨"
                    tone = .positive
                    detail = "\(status.action.keyDisplay) 등록됨 · \(status.userStatusDescription)"
                case .unregistered:
                    badge = status.shortBadge
                    state = .unknown
                    stateText = "등록 대기"
                    tone = .neutral
                    detail = "\(status.action.keyDisplay) · \(status.userStatusDescription)"
                case .unavailable:
                    badge = status.shortBadge
                    state = needsFallbackPermission ? .warning : .failure
                    stateText = needsFallbackPermission ? "권한 필요" : "등록 실패"
                    tone = .warning
                    detail = "\(status.action.keyDisplay) · \(status.userStatusDescription)"
                }
                return DiagnosticRowEntry(
                    id: item.id,
                    label: "\(status.action.title) 단축키",
                    badge: badge,
                    tone: tone,
                    detail: detail,
                    actionTitle: needsFallbackPermission ? "손쉬운 사용 권한 열기" : nil,
                    actionEnabled: needsFallbackPermission,
                    performAction: needsFallbackPermission ? { shortcuts.openAccessibilitySettings() } : nil,
                    hint: status.isAvailable ? nil : "앱 설정 > 캡처·녹화에서 확인",
                    links: [toolLink("캡처·녹화 열기", "capture", "camera.viewfinder")],
                    value: status.action.keyDisplay,
                    state: state,
                    stateText: stateText
                )
            }

            if item.id == "diag.loginItem", let loginToggle {
                // 정상: 제목 + 스위치만. 실패/승인 필요/설치 위치 문제일 때만 사유와 버튼을 덧붙인다.
                let isError = item.isWarning && loginAction == nil
                let needsApproval = loginAction != nil
                let notInstalled = !loginToggle.isEnabled
                let showDetail = isError || needsApproval || notInstalled
                return DiagnosticRowEntry(
                    id: item.id,
                    label: "로그인 항목",
                    badge: "",
                    tone: (isError || needsApproval) ? .warning : .neutral,
                    detail: showDetail ? parsed.detail : "",
                    actionTitle: needsApproval ? loginAction?.title : (isError ? "다시 시도" : nil),
                    actionEnabled: true,
                    performAction: needsApproval
                        ? loginAction?.perform.map { perform in { perform() } }
                        : (isError ? loginToggle.perform.map { perform in { perform(); hostExport.refreshHostCommands() } } : nil),
                    toggle: DiagnosticToggle(
                        isOn: loginToggle.isChecked,
                        isEnabled: loginToggle.isEnabled,
                        perform: { loginToggle.perform?(); hostExport.refreshHostCommands() }
                    ),
                    state: needsApproval ? .warning
                        : (isError ? .failure
                        : (loginToggle.isChecked ? .ok
                        : (item.shortcutHint == "꺼짐" ? .off : .unknown))),
                    stateText: needsApproval ? "승인 필요"
                        : (isError ? "오류"
                        : (loginToggle.isChecked ? "켜짐"
                        : (item.shortcutHint == "꺼짐" ? "꺼짐" : "미확인")))
                )
            }

            let attachedAction: HTDHostCommandItem? = {
                switch item.id {
                case "diag.macManagement": return macManagementAction
                case "diag.inputMate": return accessibilityAction
                default: return nil
                }
            }()

            let badgeInfo = diagnosticBadge(for: item, hasAttachedAction: attachedAction != nil && !(attachedAction?.id.hasSuffix("Enable") ?? false) && attachedAction?.id != "diag.loginItemManage")
            let guide = diagnosticGuide(for: item, badge: badgeInfo.badge)
            let stateInfo = diagnosticState(for: item, badge: badgeInfo.badge, tone: badgeInfo.tone)

            return DiagnosticRowEntry(
                id: item.id,
                label: parsed.label,
                badge: badgeInfo.badge,
                tone: badgeInfo.tone,
                detail: parsed.detail,
                actionTitle: attachedAction.map { cleanActionTitle($0.title) },
                actionEnabled: attachedAction?.isEnabled ?? false,
                performAction: attachedAction?.perform.map { perform in
                    {
                        perform()
                        hostExport.refreshHostCommands()
                    }
                },
                hint: guide.hint,
                links: guide.links,
                value: {
                    let keys: [String: String] = [
                        "diag.hotKey": GlobalHotKey.displayString,
                        "diag.mailHotKey": GlobalHotKey.mailDisplayString,
                        "diag.browserHotKey": GlobalHotKey.browserDisplayString
                    ]
                    // title은 "이름: <단축키> 사용 중" 형태 → 실제 조합만 표시(상태 문구에 키가 없으면 비움)
                    guard let key = keys[item.id], item.title.contains(key) else { return nil }
                    return key
                }(),
                state: stateInfo.state,
                stateText: stateInfo.text
            )
        }
    }

    /// 사이드바 이동만 한다(설정값·권한은 바꾸지 않음). 기존 사이드바 항목 ID를 그대로 쓴다.
    private func toolLink(_ title: String, _ toolID: String, _ symbol: String) -> DiagnosticLink {
        DiagnosticLink(title: title, systemImage: symbol) {
            hostExport.selectToolFromSidebar(toolID)
        }
    }

    /// 진단 항목별 실제 설정 화면 링크와 짧은 경로 안내.
    private func diagnosticGuide(for item: HTDHostCommandItem, badge: String) -> (hint: String?, links: [DiagnosticLink]) {
        let isIssue = item.isWarning || !item.isChecked
        switch item.id {
        case "diag.hotKey":
            return (isIssue ? "앱 설정 > 화면 번역에서 확인" : nil,
                    [toolLink("화면 번역 열기", "screen", "rectangle.dashed")])
        case "diag.mailHotKey":
            return (isIssue ? "앱 설정 > 메일 번역에서 확인" : nil,
                    [toolLink("메일 번역 열기", "mail", "envelope")])
        case "diag.browserHotKey":
            return (isIssue ? "앱 설정 > 번역 확장에서 확인" : nil,
                    [toolLink("번역 확장 열기", "browser", "globe")])
        case "diag.loginItem":
            // 켜기·다시 시도·승인 열기는 카드의 버튼이 직접 처리한다. 다른 화면 안내 문구는 두지 않는다.
            return (nil, [])
        case "diag.inputMate":
            return (badge == "꺼짐" ? "한툴 > 입력 도우미에서 켜기"
                    : (isIssue ? "한툴 > 입력 도우미에서 확인" : nil),
                    [toolLink("입력 도우미 열기", "input.general", "keyboard")])
        case "diag.macManagement":
            return (nil, [toolLink("Mac 관리 열기", "macManagement", "macwindow")])
        case "diag.updater":
            let update = DiagnosticLink(title: "업데이트 항목 보기", systemImage: "arrow.down.circle") {
                NotificationCenter.default.post(name: .httScrollToSettingsRow, object: "settings.update")
            }
            return (isIssue ? "업데이트를 쓸 수 없음 · 앱을 /Applications에 설치했는지 확인" : nil, [update])
        default:
            return (nil, [])
        }
    }

    private var extraDiagnosticActions: [HTDHostCommandItem] {
        let handledIDs: Set<String> = [
            "diag.autoUpdate",
            "diag.loginItemSettings",
            "diag.loginItemToggle",
            "diag.macManagementEnable",
            "diag.accessibilitySettings"
        ]
        return diagnosticsChildren.filter { item in
            if case .action = item.kind, !handledIDs.contains(item.id) {
                return true
            }
            return false
        }
    }

    @State private var showFirstRunAdvancedSettings = false

    var body: some View {
        HostPaneScaffold(maxContentWidth: 680) {
            // 0. 초기 설정 다시 열기
            WarmSettingsCard(title: "초기 설정", systemImage: "sparkles") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("놀이터 연결과 권한을 다시 확인합니다.")
                            .font(.callout)
                            .foregroundStyle(secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 12)
                    Button("세부 설정") {
                        showFirstRunAdvancedSettings = true
                    }
                    .buttonStyle(.bordered)
                    Button("초기 설정 열기") {
                        FirstRunSetupCoordinator.shared.presentFromSettings()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .sheet(isPresented: $showFirstRunAdvancedSettings) {
                    FirstRunAdvancedSettingsSheet(coordinator: FirstRunSetupCoordinator.shared)
                }
            }

            // 1. 놀이터·하나 로그인과 비서 설정
            PlaygroundLoginSettingsCard()

            ProfileSyncSettingsCard(appModel: hostExport.appModel)

            LoginCenterView(appModel: hostExport.appModel)

            // 1. 일반
            WarmSettingsCard(title: "일반", systemImage: "gearshape") {
                actionRow(
                    title: "설정",
                    systemImage: settingsItem?.systemImage ?? "gearshape",
                    buttonTitle: "열기",
                    shortcutHint: settingsItem?.shortcutHint,
                    helpText: settingsItem?.toolTip ?? "지금 열린 메뉴의 설정을 엽니다",
                    item: settingsItem
                )
                rowDivider
                actionRow(
                    title: "기본 브라우저",
                    systemImage: defaultBrowserItem?.systemImage ?? "globe",
                    buttonTitle: "지정",
                    shortcutHint: nil,
                    helpText: defaultBrowserItem?.toolTip ?? "한툴을 기본 브라우저로 지정합니다",
                    item: defaultBrowserItem
                )
                rowDivider
                actionRow(
                    title: "업데이트",
                    systemImage: checkUpdatesItem?.systemImage ?? "arrow.down.circle",
                    buttonTitle: "확인",
                    shortcutHint: nil,
                    helpText: checkUpdatesItem?.toolTip ?? "새 업데이트가 있는지 확인합니다",
                    item: checkUpdatesItem
                )
                .id("settings.update")
                rowDivider
                autoUpdateRow
            }

            // 2. 권한·연결 (상시 펼침: 경고 요약 + 진단 상세)
            WarmSettingsCard(title: "권한·연결", systemImage: "checkmark.shield") {
                warningSummarySection

                if diagnosticEntries.isEmpty {
                    Text("진단 정보를 불러오는 중입니다.")
                        .font(.callout)
                        .foregroundStyle(secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                } else {
                    ForEach(Array(diagnosticEntries.enumerated()), id: \.element.id) { index, entry in
                        if index > 0 || hasPermissionWarnings { rowDivider }
                        diagnosticCell(entry)
                    }
                }

                if !extraDiagnosticActions.isEmpty {
                    rowDivider
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        ForEach(extraDiagnosticActions) { action in
                            Button(cleanActionTitle(action.title)) {
                                action.perform?()
                                hostExport.refreshHostCommands()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!action.isEnabled || action.perform == nil)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                }
            }

            // 3. 앱 실행
            WarmSettingsCard(title: "앱 실행", systemImage: "power") {
                HStack(spacing: 10) {
                    Button {
                        confirmQuit = true
                    } label: {
                        Label("종료", systemImage: quitItem?.systemImage ?? "power")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!((quitItem?.isEnabled ?? false) && quitItem?.perform != nil))
                    .help("한툴 종료")

                    Button {
                        confirmRestart = true
                    } label: {
                        Label("다시 시작", systemImage: restartItem?.systemImage ?? "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .disabled(!((restartItem?.isEnabled ?? false) && restartItem?.perform != nil))
                    .help("한툴 다시 시작")

                    Spacer(minLength: 0)
                }
                .padding(12)
            }
            .confirmationDialog("한툴을 종료할까요?", isPresented: $confirmQuit, titleVisibility: .visible) {
                Button("종료", role: .destructive) { quitItem?.perform?() }
                Button("취소", role: .cancel) {}
            }
            .confirmationDialog("한툴을 다시 시작할까요?", isPresented: $confirmRestart, titleVisibility: .visible) {
                Button("다시 시작") { restartItem?.perform?() }
                Button("취소", role: .cancel) {}
            }
        }
        .environment(\.httPalette, currentTokens)
        .tint(palette.accent)
        .onAppear { hostExport.refreshHostCommands() }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(HTTStyle(.line))
            .frame(height: 1)
            .padding(.leading, 12)
    }

    private func actionRow(
        title: String,
        systemImage: String,
        buttonTitle: String,
        shortcutHint: String?,
        helpText: String,
        item: HTDHostCommandItem?
    ) -> some View {
        let enabled = (item?.isEnabled ?? false) && item?.perform != nil
        return HStack(spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.body)
                .foregroundStyle(palette.text)
                .frame(width: 150, alignment: .leading)
            Button(buttonTitle) {
                item?.perform?()
                hostExport.refreshHostCommands()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!enabled)
            if let hint = shortcutHint, !hint.isEmpty {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .help(helpText)
    }

    private var autoUpdateRow: some View {
        let item = autoUpdateItem
        let enabled = (item?.isEnabled ?? false) && item?.perform != nil
        return HStack(spacing: 10) {
            Label("자동 업데이트", systemImage: "arrow.triangle.2.circlepath")
                .font(.body)
                .foregroundStyle(palette.text)
                .frame(width: 150, alignment: .leading)
            Toggle("자동 업데이트", isOn: Binding(
                get: { item?.isChecked ?? false },
                set: { _ in
                    item?.perform?()
                    hostExport.refreshHostCommands()
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!enabled)
            .accessibilityLabel("자동 업데이트")
            if item?.isEnabled == false {
                Text("사용 불가")
                    .font(.caption)
                    .foregroundStyle(secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .help(item?.toolTip ?? "업데이트를 자동으로 확인합니다")
    }

    private var warningSummarySection: some View {
        let captureBanner = shortcuts.statusSummaryBanner.flatMap { $0.isEmpty ? nil : $0 }
        let hasDiagnosticWarnings = diagnosticEntries.contains { $0.tone == .warning }
        let hasWarnings = !warningItems.isEmpty || captureBanner != nil || hasDiagnosticWarnings

        return VStack(alignment: .leading, spacing: 8) {
            if hasWarnings {
                ForEach(warningItems) { item in
                    HStack(spacing: 10) {
                        Label(item.title, systemImage: item.systemImage ?? "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(HTTStyle(.warn))
                        Spacer(minLength: 12)
                        if let perform = item.perform {
                            Button(item.id == "app.warning.accessibility" ? "손쉬운 사용 설정 열기" : "로그인 항목 설정 열기") {
                                perform()
                                hostExport.refreshHostCommands()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!item.isEnabled)
                        }
                    }
                }

                if let captureBanner {
                    HStack(spacing: 10) {
                        Label(captureBanner, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(HTTStyle(.warn))
                        Spacer(minLength: 12)
                        if shortcuts.needsPermissionForFallback {
                            Button("손쉬운 사용 권한 열기") {
                                shortcuts.openAccessibilitySettings()
                                hostExport.refreshHostCommands()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                } else if warningItems.isEmpty {
                    Label("확인이 필요한 진단 항목이 있습니다.", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(HTTStyle(.warn))
                }
            }
        }
        .padding(.horizontal, hasWarnings ? 12 : 0)
        .padding(.vertical, hasWarnings ? 9 : 0)
    }

    private var hasPermissionWarnings: Bool {
        !warningItems.isEmpty
            || shortcuts.statusSummaryBanner.flatMap { $0.isEmpty ? nil : $0 } != nil
            || diagnosticEntries.contains { $0.tone == .warning }
    }

    private func diagnosticCell(_ entry: DiagnosticRowEntry) -> some View {
        let isWarning = entry.tone == .warning
        let isNormal = entry.tone == .positive
        let showDetail = !entry.detail.isEmpty && !isNormal && entry.toggle == nil || (entry.toggle != nil && !entry.detail.isEmpty)
        let detailColor = isWarning ? palette.warn : secondary
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(entry.label)
                    .font(.body)
                    .foregroundStyle(palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let value = entry.value, !value.isEmpty {
                    Text(value)
                        .font(.callout)
                        .foregroundStyle(secondary)
                }
                Spacer(minLength: 8)
                if let actionTitle = entry.actionTitle, let performAction = entry.performAction {
                    Button(actionTitle, action: performAction)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!entry.actionEnabled)
                }
                // 상태 열: 오른쪽 버튼/스위치 바로 왼쪽, 모든 행에서 같은 폭
                DiagnosticStateLabel(state: entry.state, text: entry.stateText)
                HStack(spacing: 6) {
                    Spacer(minLength: 0)
                    ForEach(entry.links) { link in
                        Button(link.title.hasSuffix("보기") ? "보기" : "열기", action: link.perform)
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel(link.title)
                            .help(link.title)
                    }
                    if let toggle = entry.toggle {
                        DiagnosticSwitchRow(label: entry.label, toggle: toggle)
                    }
                }
                .frame(width: 56, alignment: .trailing)
            }

            if showDetail {
                Text(entry.detail)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let hint = entry.hint, !isNormal {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(detailColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .contain)
    }

    private func cleanActionTitle(_ title: String) -> String {
        title.replacingOccurrences(of: "…", with: "")
    }

    private func splitDiagnosticTitle(_ title: String) -> (label: String, detail: String) {
        guard let colon = title.firstIndex(of: ":") else {
            return (title, title)
        }
        let label = String(title[..<colon]).trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = String(title[title.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (label.isEmpty ? title : label, detail.isEmpty ? title : detail)
    }

    /// AppDelegate가 만든 진단 항목(isChecked/isWarning/shortcutHint)에서만 상태를 정한다. 추정 정상은 없다.
    private func diagnosticState(
        for item: HTDHostCommandItem,
        badge: String,
        tone: DiagnosticBadgeTone
    ) -> (state: DiagnosticState, text: String) {
        switch item.id {
        case "diag.hotKey", "diag.mailHotKey", "diag.browserHotKey":
            if item.isWarning { return (.failure, "등록 실패") }
            if item.isChecked { return (.ok, "등록됨") }
            return (.unknown, "등록 대기")
        case "diag.inputMate":
            switch badge {
            case "준비됨": return (.ok, "준비됨")
            case "꺼짐": return (.off, "꺼짐")
            case "권한 필요": return (.warning, "권한 필요")
            case "사용 불가": return (.failure, "사용 불가")
            default: return (.unknown, "미확인")
            }
        case "diag.macManagement":
            if item.isWarning { return (.failure, "오류") }
            if item.isChecked { return (.ok, "실행 중") }
            if badge.hasPrefix("꺼짐") { return (.off, "꺼짐") }
            if badge.hasPrefix("일시 중지") { return (.warning, "일시 중지") }
            if badge.hasPrefix("중지") { return (.warning, "중지됨") }
            return (.unknown, "미확인")
        case "diag.updater":
            return item.isChecked ? (.ok, "사용 가능") : (.warning, "사용 불가")
        default:
            if item.isWarning { return (.warning, "확인 필요") }
            return (.unknown, "미확인")
        }
    }

    private func diagnosticBadge(
        for item: HTDHostCommandItem,
        hasAttachedAction: Bool
    ) -> (badge: String, tone: DiagnosticBadgeTone) {
        if item.isWarning || hasAttachedAction {
            let fallback: String
            switch item.id {
            case "diag.hotKey", "diag.mailHotKey", "diag.browserHotKey":
                fallback = "등록 실패"
            case "diag.loginItem":
                fallback = hasAttachedAction ? "승인 필요" : "오류"
            case "diag.inputMate":
                fallback = "권한 필요"
            default:
                fallback = "확인 필요"
            }
            return (item.shortcutHint ?? fallback, .warning)
        }
        if item.isChecked {
            let fallback: String
            switch item.id {
            case "diag.hotKey", "diag.mailHotKey", "diag.browserHotKey":
                fallback = "등록됨"
            case "diag.loginItem", "diag.inputMate":
                fallback = "켜짐"
            case "diag.updater":
                fallback = "준비됨"
            default:
                fallback = "정상"
            }
            return (item.shortcutHint ?? fallback, .positive)
        }
        let fallback: String
        switch item.id {
        case "diag.hotKey", "diag.mailHotKey", "diag.browserHotKey":
            fallback = "등록 전"
        case "diag.loginItem", "diag.inputMate":
            fallback = "꺼짐"
        case "diag.updater":
            fallback = "사용 불가"
        default:
            fallback = "확인됨"
        }
        return (item.shortcutHint ?? fallback, .neutral)
    }
}

struct PlaygroundLoginSettingsCard: View {
    var showExternalShortcuts: Bool = true

    @ObservedObject private var playground = HanstreePlaygroundStore.shared
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @State private var address = ""
    @State private var validationMessage: String?
    @State private var showDetails = false
    @State private var awaitingWebAuthReturn = false
    @Environment(\.httPalette) private var envPalette

    private var palette: HTTThemePalette {
        HostPaneTheme.settingsPalette(envPalette: envPalette)
    }

    /// 실제 연결 확인 결과에서만 상태를 만든다.
    private var status: AILoginStatus {
        if playground.isChecking { return .checking }
        return playground.isConnected ? .loggedIn : .notLoggedIn
    }

    var body: some View {
        let canSignIn = !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        WarmSettingsCard(title: "놀이터·하나", systemImage: "square.3.layers.3d", accessory: {
            LoginStatusBadge(status: status, font: .callout.weight(.semibold))
        }) {
            VStack(alignment: .leading, spacing: 10) {
                if showExternalShortcuts {
                    HStack(spacing: 10) {
                        if playground.isConnected {
                            Button("하나 열기") {
                                HTDHostExport.shared.showHanaInBrowser()
                            }
                            .buttonStyle(.bordered)
                            Button("놀이터 열기") {
                                HTDHostExport.shared.openPlaygroundWeb()
                            }
                            .buttonStyle(.bordered)
                        }
                        Button("비서 설정 열기") {
                            HTDHostExport.shared.openAssistantSettings()
                        }
                        .buttonStyle(.bordered)
                        Spacer(minLength: 0)
                    }
                    if playground.isConnected {
                        DisclosureGroup("다시 로그인·서버 주소 입력", isExpanded: $showDetails) {
                            addressForm(canSignIn: canSignIn)
                                .padding(.top, 6)
                        }
                        .font(.callout)
                    } else {
                        addressForm(canSignIn: canSignIn)
                    }
                } else {
                    inlineStatusBanner

                    if !playground.isConnected {
                        HStack(spacing: 10) {
                            Button(action: signInWithCanonicalOrigin) {
                                Text("하나 로그인")
                                    .foregroundStyle(playground.isChecking ? palette.muted : palette.onAccent)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(playground.isChecking)

                            if awaitingWebAuthReturn {
                                Text("인증 창을 닫았다면 ‘하나 로그인’으로 다시 시도할 수 있습니다.")
                                    .font(.caption)
                                    .foregroundStyle(palette.text2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                    }

                    DisclosureGroup("서버 주소 직접 입력 (고급)", isExpanded: $showDetails) {
                        addressForm(canSignIn: canSignIn)
                            .padding(.top, 6)
                    }
                    .font(.caption)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: playground.isConnected) { _, connected in
            if connected {
                awaitingWebAuthReturn = false
                validationMessage = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if awaitingWebAuthReturn && !playground.isConnected {
                awaitingWebAuthReturn = false
            }
        }
    }

    @ViewBuilder
    private var inlineStatusBanner: some View {
        if playground.isChecking {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("놀이터 연결 상태를 확인하고 있습니다…")
                    .font(.callout)
                    .foregroundStyle(palette.text2)
            }
        } else if playground.isConnected {
            Label("놀이터·하나에 연결되어 있습니다.", systemImage: "checkmark.circle.fill")
                .font(.callout)
                .foregroundStyle(Color.green)
                .fixedSize(horizontal: false, vertical: true)
        } else if awaitingWebAuthReturn {
            Label("공식 웹 로그인 창이 열렸습니다. 로그인을 마치면 연결 상태가 자동으로 반영됩니다.", systemImage: "arrow.uturn.backward.circle")
                .font(.callout)
                .foregroundStyle(palette.accent)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text("‘하나 로그인’을 누르면 공식 웹 로그인 창으로 바로 연결됩니다. 비밀번호는 공식 페이지에서만 입력합니다.")
                .font(.callout)
                .foregroundStyle(palette.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func addressForm(canSignIn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("서버 주소 입력 (예: example.synology.me)", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("놀이터 서버 주소")
                    .autocorrectionDisabled()
                    .onSubmit(signIn)
                    .onChange(of: address) { _, _ in validationMessage = nil }
                Button(action: signIn) {
                    Text(playground.isConnected ? "다시 로그인" : "하나 로그인")
                        .foregroundStyle(canSignIn ? palette.onAccent : palette.muted)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSignIn || playground.isChecking)
            }
            Text("프로토콜(https://)과 포트 없이 호스트 이름만 입력하세요. 예: example.synology.me")
                .font(.caption)
                .foregroundStyle(palette.text2)
                .fixedSize(horizontal: false, vertical: true)
            if let validationMessage {
                Label(validationMessage, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(HTTStyle(.warn))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func signInWithCanonicalOrigin() {
        guard !playground.isConnected, !playground.isChecking else { return }
        guard let host = HanstreePlaygroundStore.canonicalOrigin.host, !host.isEmpty else {
            validationMessage = "공식 서버 주소를 확인할 수 없습니다."
            return
        }
        switch playground.beginLogin(host: host, onSuccess: {
            awaitingWebAuthReturn = false
        }) {
        case .empty:
            awaitingWebAuthReturn = false
            validationMessage = "서버 주소를 확인할 수 없습니다."
        case .invalid(let message):
            awaitingWebAuthReturn = false
            validationMessage = message
        case .valid:
            validationMessage = nil
            awaitingWebAuthReturn = true
        }
    }

    private func signIn() {
        switch playground.beginLogin(host: address, onSuccess: {
            address = ""
            awaitingWebAuthReturn = false
        }) {
        case .empty:
            awaitingWebAuthReturn = false
            validationMessage = "서버 주소를 입력해 주세요."
        case .invalid(let message):
            awaitingWebAuthReturn = false
            validationMessage = message
        case .valid:
            validationMessage = nil
            awaitingWebAuthReturn = true
        }
    }
}

/// 놀이터·하나 바로 아래의 하나 계정 자동 동기화. 하나에 로그인되어 있을 때만 보인다.
private struct ProfileSyncSettingsCard: View {
    let appModel: HTTHTDCore.AppModel
    @ObservedObject private var playground = HanstreePlaygroundStore.shared

    var body: some View {
        if playground.isConnected {
            WarmSettingsCard(title: "하나 계정 자동 동기화", systemImage: "arrow.triangle.2.circlepath") {
                ProfileSyncAppSettingsContent(appModel: appModel)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
