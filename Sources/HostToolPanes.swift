import SwiftUI
import AppKit
import HTTHTDCore
import HTTThemeCore

// 왼쪽 사이드바는 이동만 맡는다. 아래 세 본문(캡처·녹화, 받아쓰기, 앱 설정)이 선택·상세·실행을 모두 담는다.
// 동작과 상태는 상단 상태 메뉴(NSMenu)와 같은 원본을 쓴다: 호스트 명령 묶음(HTDHostCommandSection)과
// 각 컨트롤러(HandyDictationController, HanCaptureStudio, HanCaptureShortcuts). 별도 상태·창은 만들지 않는다.

// MARK: - 공통 바탕

private struct HostPaneScaffold<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                content
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@MainActor
private enum HostPaneTheme {
    static func secondary(_ scheme: ColorScheme) -> Color {
        HTTAppearanceStore.shared.palette(for: scheme).text2
    }
}

/// 호스트 명령 한 줄을 본문의 기본 컨트롤(버튼·토글·글자)로 그린다. 실행은 사용자가 컨트롤을 직접 누를 때만 일어난다.
private struct HostCommandRows: View {
    let items: [HTDHostCommandItem]
    @Environment(\.colorScheme) private var colorScheme

    private var flattened: [HTDHostCommandItem] {
        var result: [HTDHostCommandItem] = []
        for item in items {
            if case .submenu(let children) = item.kind {
                result.append(contentsOf: children)
            } else {
                result.append(item)
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(flattened) { item in
                row(item)
            }
        }
    }

    @ViewBuilder
    private func row(_ item: HTDHostCommandItem) -> some View {
        switch item.kind {
        case .separator:
            Divider()
        case .info:
            Text(item.title)
                .font(.callout)
                .foregroundStyle(HostPaneTheme.secondary(colorScheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .submenu:
            EmptyView()
        case .action:
            if item.isToggle {
                Toggle(item.title, isOn: Binding(
                    get: { item.isChecked },
                    set: { _ in
                        item.perform?()
                        HTDHostExport.shared.refreshHostCommands()
                    }
                ))
                .toggleStyle(.switch)
                .disabled(!item.isEnabled)
            } else {
                HStack(spacing: 10) {
                    Button {
                        item.perform?()
                        HTDHostExport.shared.refreshHostCommands()
                    } label: {
                        Label(item.title, systemImage: item.systemImage ?? "chevron.right.circle")
                    }
                    .buttonStyle(.bordered)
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

struct AppSettingsToolPane: View {
    @ObservedObject private var hostExport = HTDHostExport.shared
    @State private var confirmQuit = false
    @State private var showsDiagnosticDetails = false
    @Environment(\.colorScheme) private var colorScheme

    private var secondary: Color { HostPaneTheme.secondary(colorScheme) }

    private var appItems: [HTDHostCommandItem] {
        hostExport.hostCommandSections.first { $0.id == "app" }?.items ?? []
    }

    private var generalIDs: [String] { ["app.settings", "app.defaultBrowser", "app.checkUpdates"] }

    private var generalItems: [HTDHostCommandItem] {
        generalIDs.compactMap { id in appItems.first { $0.id == id } }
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

    var body: some View {
        HostPaneScaffold {
            if !warningItems.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(warningItems) { item in
                            HStack(spacing: 10) {
                                Label(item.title, systemImage: item.systemImage ?? "exclamationmark.triangle")
                                    .foregroundStyle(Color.orange)
                                Spacer()
                                if item.perform != nil {
                                    Button("열기…") {
                                        item.perform?()
                                        hostExport.refreshHostCommands()
                                    }
                                    .disabled(!item.isEnabled)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                } label: {
                    Label("조치 필요", systemImage: "exclamationmark.triangle").font(.headline)
                }
            }

            GroupBox {
                HostCommandRows(items: generalItems)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } label: {
                Label("앱", systemImage: "gearshape").font(.headline)
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    Label(
                        warningItems.isEmpty ? (appItems.isEmpty ? "진단 정보가 아직 없습니다." : "표시할 경고가 없습니다.") : "확인이 필요한 항목이 \(warningItems.count)개 있습니다.",
                        systemImage: warningItems.isEmpty ? "checkmark.circle" : "exclamationmark.triangle"
                    )
                    .font(.callout)
                    .foregroundStyle(warningItems.isEmpty ? secondary : Color.orange)

                    // 단축키 등록·이벤트 탭 같은 긴 기술 내역은 기본으로 접어 둔다.
                    DisclosureGroup("진단 상세", isExpanded: $showsDiagnosticDetails) {
                        VStack(alignment: .leading, spacing: 8) {
                            if diagnosticsChildren.isEmpty {
                                Text("진단 정보를 불러오는 중입니다.")
                                    .font(.callout)
                                    .foregroundStyle(secondary)
                            } else {
                                HostCommandRows(items: diagnosticsChildren)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            } label: {
                Label("권한·연결", systemImage: "info.circle").font(.headline)
            }

            if let quit = quitItem {
                GroupBox {
                    HStack(spacing: 12) {
                        Text("한툴을 완전히 종료합니다. 누르면 한 번 더 확인합니다.")
                            .font(.callout)
                            .foregroundStyle(secondary)
                        Spacer()
                        Button(role: .destructive) {
                            confirmQuit = true
                        } label: {
                            Label(quit.title, systemImage: quit.systemImage ?? "power")
                        }
                        .buttonStyle(.bordered)
                        .disabled(!quit.isEnabled || quit.perform == nil)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                } label: {
                    Label("종료", systemImage: "power").font(.headline)
                }
                .confirmationDialog("한툴을 종료할까요?", isPresented: $confirmQuit, titleVisibility: .visible) {
                    Button("종료", role: .destructive) { quit.perform?() }
                    Button("취소", role: .cancel) {}
                }
            }
        }
        .onAppear { hostExport.refreshHostCommands() }
    }
}
