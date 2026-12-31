import AppKit
import SwiftUI
import HTTThemeCore

/// HTT 메인 창의 사이드바 섹션. 모든 기능이 이 한 창 안에서 목적별로 이동한다.
/// 홈, 메일·이미지 번역, 화면 번역, 브라우저 번역, 입력 도우미, Mac 관리, 사용 방법, 앱 설정으로 구성된다.
public enum SettingsSection: Hashable, CaseIterable, Identifiable {
    case home
    case mail
    case screen
    case browser
    case translationSettings
    case input
    case macManagement
    case macManagementSettings
    case cleanUSB
    case serverStatus
    case serverStatusSettings
    case clipboardHistory
    case capture
    case dictation
    case appSettings
    case help
    case general

    public var id: Self { self }

    public var title: String {
        switch self {
        case .home: return "홈"
        case .mail: return "메일 번역"
        case .screen: return "화면 번역"
        case .browser: return "번역 확장"
        case .translationSettings: return "번역 설정"
        case .input: return "입력 도우미"
        case .macManagement, .macManagementSettings: return "Mac 관리"
        case .cleanUSB: return "USB 드라이브"
        case .serverStatus, .serverStatusSettings: return "서버 현황"
        case .clipboardHistory: return "클립보드"
        case .capture: return "캡처·녹화"
        case .dictation: return "받아쓰기"
        case .appSettings: return "앱 설정"
        case .help: return "사용 안내"
        case .general: return "브라우저 설정"
        }
    }

    public var iconId: String {
        switch self {
        case .home: return "home"
        case .mail: return "mail"
        case .screen: return "screen"
        case .browser: return "browser"
        case .translationSettings: return "settings"
        case .input: return "edit"
        case .macManagement, .cleanUSB, .serverStatus: return "device_files"
        case .macManagementSettings, .serverStatusSettings: return "settings"
        case .clipboardHistory: return "device_files"
        case .capture: return "screen"
        case .dictation: return "edit"
        case .appSettings: return "settings"
        case .help: return "help"
        case .general: return "settings"
        }
    }

    /// 사이드바 카테고리 묶음
    static let overviewSections: [SettingsSection] = [.home]
    static let translationSections: [SettingsSection] = [.mail, .screen, .browser, .translationSettings]
    static let supportSections: [SettingsSection] = [.help, .general]

}

/// 입력 도우미의 하위 메뉴. 사이드바의 "입력 도우미" 아래에 항상 표시되고, 선택한 페이지가 같은 상세 영역에 나타난다.
public enum InputMatePage: Int, CaseIterable, Identifiable {
    case appLanguage
    case koreanTypo
    case personalDictionary
    case trackpad
    case general

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .appLanguage: return "앱별 입력 언어"
        case .koreanTypo: return "한글 교정 및 번역"
        case .personalDictionary: return "개인 사전"
        case .trackpad: return "트랙패드"
        case .general: return "일반·정보"
        }
    }

    public var symbolName: String {
        switch self {
        case .appLanguage: return "globe"
        case .koreanTypo: return "character.textbox"
        case .personalDictionary: return "character.book.closed"
        case .trackpad: return "hand.raised"
        case .general: return "gearshape"
        }
    }
}

/// 사이드바 목록의 선택 값: 최상위 섹션 또는 입력 도우미 하위 페이지.
private enum SidebarItem: Hashable {
    case section(SettingsSection)
    case inputPage(InputMatePage)
}

/// 메인 창의 현재 섹션과 작업 영역 상태를 보존한다. 창이 열려 있는 동안 메뉴·버튼·서비스 어디서 요청해도 같은 창에서 섹션만 바뀐다.
@MainActor
public final class SettingsSectionStore: ObservableObject {
    public static let shared = SettingsSectionStore()

    @Published public var section: SettingsSection = .home {
        didSet {
            // 사용자가 다른 섹션으로 이동하면 열려 있던 브라우저 화면은 배너로 접고, 돌아가기로 다시 볼 수 있다.
            if section != oldValue {
                showsHostedBrowser = false
                onSectionChanged?()
            }
        }
    }
    /// 섹션이 실제로 바뀔 때마다(사용자 이동·메뉴 모두) 호출 — 코디네이터가 임시로 내린 캡처를 포기하는 데 쓴다.
    var onSectionChanged: (() -> Void)?
    /// 창이 처음 만들어지기 전의 요청도 보존하며, 시트를 닫으면 바인딩이 다시 false로 바뀐다.
    @Published public var showLanguagePackSheet = false
    /// USB 정리·추출 상태를 메인 액터에 유지하여 섹션 이동 간 작업을 보존한다.
    lazy var cleanUSBState = AppState()
    /// 입력 도우미 하위 페이지. 다른 섹션으로 갔다 돌아와도 유지된다.
    @Published public var inputPage: InputMatePage = .appLanguage
    /// 메인 창 안에 올린 AI·웹 번역·로그인 브라우저 화면(여러 개면 마지막이 대표).
    @Published var hostedBrowsers: [AIBIBrowserWindow] = []
    @Published var showsHostedBrowser = false
    /// 웹 번역(메일·화면 요청, 열린 앱 창 없음)이 진행되는 동안의 숨김 웹 보기 호스트와 진행·취소 줄.
    @Published var statusPanel: WebTranslatorStatusPanel?

    var hostedBrowser: AIBIBrowserWindow? { hostedBrowsers.last }

    public init(section: SettingsSection = .home) {
        self.section = section
    }
}

/// HTT 메인 작업 창의 내용 (SettingsView).
/// 지속되는 사이드바와 선택한 작업의 상세 영역으로 구성된다. 메일 번역(ContentView)은 섹션을 바꿔도 사라지지 않는다.
public struct SettingsView: View {
    @ObservedObject public var store: SettingsSectionStore
    public var showsSidebar: Bool = true
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var systemColorScheme

    public init(store: SettingsSectionStore, showsSidebar: Bool = true) {
        self.store = store
        self.showsSidebar = showsSidebar
    }

    private var palette: HTTThemePalette {
        appearance.palette(for: systemColorScheme)
    }

    public var body: some View {
        // NavigationSplitView의 상세 열은 창의 연결된 도구 막대(sceneBridgingOptions = [.toolbars])와 겹쳐
        // 자체 탐색 막대 영역(약 52pt 흐림 띠)을 상세 위쪽에 따로 만들었다. 탐색 컨테이너가 필요 없는 구성이므로
        // 항상 보이는 사이드바와 상세 영역을 HSplitView로 나란히 두고, 창 도구 막대는 AppKit 쪽 하나만 쓴다.
        // showsSidebar가 false인 호스트 도구 모드에서는 바깥 모듈 사이드바를 쓰고 두 번째 사이드바 없이 상세 영역만 렌더링한다.
        Group {
            if showsSidebar {
                HSplitView {
                    sidebarView
                        .frame(minWidth: 190, idealWidth: 210, maxWidth: 250, maxHeight: .infinity)
                    detailView
                        .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
                .frame(minWidth: 780, idealWidth: 1040, maxWidth: .infinity,
                       minHeight: 560, idealHeight: 760, maxHeight: .infinity)
            } else {
                detailView
                    .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }
        .preferredColorScheme(appearance.effectiveColorScheme(for: systemColorScheme))
        .environment(\.httPalette, HTTThemeCenter.shared.paletteID.tokens)
    }

    // MARK: - 사이드바 (Sidebar)

    private var sidebarView: some View {
        VStack(spacing: 0) {
            List(selection: Binding<SidebarItem?>(
                get: {
                    if store.section == .input { return .inputPage(store.inputPage) }
                    return .section(store.section)
                },
                set: { newItem in
                    switch newItem {
                    case .section(let section):
                        select(section)
                    case .inputPage(let page):
                        store.inputPage = page
                        select(.input)
                    case nil:
                        break
                    }
                }
            )) {
                Section("개요") {
                    ForEach(SettingsSection.overviewSections) { sidebarRow($0) }
                }
                Section("번역") {
                    ForEach(SettingsSection.translationSections) { sidebarRow($0) }
                }
                Section(SettingsSection.input.title) {
                    ForEach(InputMatePage.allCases) { page in
                        Label(page.title, systemImage: page.symbolName)
                            .font(.body)
                            .tag(SidebarItem.inputPage(page))
                    }
                }
                Section("도구") {
                    sidebarRow(.macManagement)
                    sidebarRow(.macManagementSettings)
                    sidebarRow(.cleanUSB)
                    sidebarRow(.serverStatus)
                    sidebarRow(.clipboardHistory)
                }
                Section("지원 및 설정") {
                    ForEach(SettingsSection.supportSections) { sidebarRow($0) }
                }
            }
            .listStyle(.sidebar)

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            HStack {
                HTTThemeButton()
                Spacer()
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                    .font(.caption2)
                    .foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.card)
        }
        .background(palette.card)
    }

    private func sidebarRow(_ section: SettingsSection) -> some View {
        // 탐색 스택이 없으므로 NavigationLink 대신 List 선택(태그)으로 이동한다. 방향키·VoiceOver 선택은 List가 그대로 처리한다.
        Label {
            Text(section.title)
                .font(.body)
        } icon: {
            HTTIconView(id: section.iconId, size: 18)
        }
        .tag(SidebarItem.section(section))
    }

    /// 사이드바 선택: Mac 관리는 표시 직전에 충돌 상태를 새로 확인한다(별도 창 없음).
    private func select(_ section: SettingsSection) {
        if section == .macManagement || section == .macManagementSettings { BTNIntegration.shared.prepareForDisplay() }
        store.section = section
    }

    // MARK: - 상세 영역 (Detail)

    private var showsBrowser: Bool {
        store.hostedBrowser != nil && store.showsHostedBrowser
    }

    private var isMailFront: Bool {
        store.section == .mail && !showsBrowser
    }

    /// 메일 번역 뷰(번역 세션·숨김 AI 표면·가져오기·알림을 소유)는 항상 한 번만 만들어 두고,
    /// 다른 섹션은 그 위를 불투명하게 덮어 보여 준다. 섹션을 바꿔도 번역 작업과 문서가 끊기지 않는다.
    /// 열린 브라우저 화면(AI 로그인·수동 진행·웹 번역 확인·OAuth 자식)은 모두 항상 붙여 두고 맨 위 하나만 보여 준다.
    /// 모든 층은 항상 같은 자리에 붙어 있는 형제 뷰이고(조건부로 다시 만들지 않아 식별자·웹 보기가 유지된다), 투명도는 쓰지 않는다.
    /// 어느 층이든 실제 크기와 불투명도 그대로이며, 앞에 보이는 층은 자체 불투명 배경으로 아래를 가린다.
    /// 앞뒤 순서는 zIndex로만 바꾼다: 웹 번역 호스트(0) / 메일 뷰와 브라우저 스택(메일이 앞이면 메일 2·스택 1, 브라우저가 앞이면 스택 3·메일 2) / 섹션 내용(4).
    @ViewBuilder
    private var detailView: some View {
        VStack(spacing: 0) {
            if store.statusPanel != nil {
                // 어느 섹션에 있든 웹 번역 진행과 취소가 보이도록 전역 줄로 둔다.
                WebTranslatorPanelContent()
                Divider()
            }
            if let browser = store.hostedBrowser, !store.showsHostedBrowser {
                hostedBrowserBanner(browser)
            }
            ZStack {
                if let panel = store.statusPanel {
                    // 숨김 웹 보기 호스트: 실제 크기로 이 창에 붙어 있고, 자체 불투명 덮개 아래라 보이지 않는다.
                    WebTranslatorStatusHost(panel: panel)
                        .frame(width: AIBIHiddenSurface.viewport.width, height: AIBIHiddenSurface.viewport.height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .clipped()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .zIndex(0)
                }
                // 불투명 배경을 가진 메일 뷰: 메일이 앞이면 브라우저 스택을 덮고, 브라우저가 앞이면 스택 아래로 내려간다.
                ContentView(isActive: isMailFront)
                    .modifier(OpaqueCover(background: palette.bg))
                    .clipped()
                    .allowsHitTesting(isMailFront)
                    // 가려진 동안 기본 버튼(Return) 같은 단축키가 메일 번역을 실행하지 않게 한다.
                    .disabled(!isMailFront)
                    .accessibilityHidden(!isMailFront)
                    .zIndex(2)
                hostedBrowserStack
                    .zIndex(showsBrowser ? 3 : 1)
                if !showsBrowser && store.section != .mail {
                    sectionContent
                        .modifier(OpaqueCover(background: palette.bg))
                        .zIndex(4)
                }
            }
        }
    }

    /// 쌓인 모든 브라우저 화면을 안정적인 식별자로 한 번씩만 마운트한다. 부모(예: OAuth 부모 웹 보기)는 자식이 올라와도,
    /// 섹션을 잠시 바꿔도 분리·재생성되지 않고 같은 크기로 붙어 있다. 입력·포커스·접근성은 맨 위 화면만 받는다.
    private var hostedBrowserStack: some View {
        ZStack {
            ForEach(store.hostedBrowsers, id: \.hostID) { browser in
                let active = showsBrowser && browser === store.hostedBrowser
                AIBIHostedBrowserPane(browser: browser, isActive: active)
                    .modifier(OpaqueCover(background: palette.bg))
                    .allowsHitTesting(active)
                    .disabled(!active)
                    .accessibilityHidden(!active)
            }
        }
    }

    @ViewBuilder
    private var sectionContent: some View {
        switch store.section {
        case .home:
            HTTHomeView(settingsStore: store)
        case .mail:
            EmptyView()
        case .screen:
            ScreenTranslationPane()
        case .browser:
            BrowserSetupView(settingsStore: store)
        case .translationSettings:
            AISettingsView(scope: .translation)
        case .input:
            InputMateSettingsView(page: store.inputPage)
        case .macManagement, .macManagementSettings:
            MacManagementPane(store: store)
        case .cleanUSB:
            CleanUSBPane()
                .environmentObject(store.cleanUSBState)
        case .serverStatus:
            CCMBStatusView(initiallyExpandedOptions: false)
        case .serverStatusSettings:
            CCMBStatusView(initiallyExpandedOptions: true)
        case .clipboardHistory:
            ClipboardHistoryBrowserPane()
        case .capture:
            CaptureToolPane()
        case .dictation:
            DictationToolPane()
        case .appSettings:
            VStack(spacing: 0) {
                HStack {
                    Label("스피커 동시 재생", systemImage: "hifispeaker.2")
                    Spacer()
                    Button("스피커 조절 창 열기…") { SpeakerWindowController.shared.show() }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()
                AppSettingsToolPane()
            }
        case .help:
            HTTGuideView(settingsStore: store)
        case .general:
            AISettingsView(scope: .browser)
        }
    }

    private func hostedBrowserBanner(_ browser: AIBIBrowserWindow) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "globe")
            Text("\(browser.title) 화면이 열려 있습니다.")
                .font(.callout)
                .lineLimit(1)
            Spacer()
            Button("돌아가기") { store.showsHostedBrowser = true }
                .buttonStyle(.borderedProminent)
            Button("닫고 작업 취소") { browser.userClose() }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(palette.warnSoft)
    }
}

/// 아래에 깔린 메일 번역 뷰(숨김 웹 보기 표면 포함)가 비치지 않도록 상세 영역을 불투명하게 덮는다.
private struct OpaqueCover: ViewModifier {
    let background: Color

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(background)
    }
}

// MARK: - 스피커 동시 재생 창

/// 한툴 본창과 별개인 스피커 창. 하나만 만들어 다시 쓰며, 닫으면 테스트를 멈춘다.
@MainActor
final class SpeakerWindowController: NSObject, NSWindowDelegate {
    static let shared = SpeakerWindowController()

    private var window: NSWindow?

    func show() {
        let controller = MultiSpeakerController.shared
        controller.startListening()
        if window == nil {
            let host = NSHostingController(rootView: SpeakerWindowView { [weak self] in
                self?.window?.performClose(nil)
            })
            host.sizingOptions = [] // 내용이 바뀌어도 사용자가 정한 창 크기를 유지한다.
            let created = NSWindow(contentViewController: host)
            created.title = "한툴 스피커"
            created.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            created.isReleasedWhenClosed = false
            created.tabbingMode = .disallowed
            created.contentMinSize = NSSize(width: 460, height: 480)
            // 작은 화면에서는 화면 안에 들어가게 줄이고 나머지는 스크롤한다.
            let available = NSScreen.main?.visibleFrame.height ?? 800
            created.setContentSize(NSSize(width: 640, height: max(480, min(760, available - 60))))
            created.center()
            created.setFrameAutosaveName("HanToolSpeakerWindow")
            created.delegate = self
            window = created
        }
        controller.objectWillChange.send() // 닫혀 있던 동안의 연결 변화를 반영한다.
        NSApp.activate(ignoringOtherApps: true)
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        SpeakerTestPlayer.shared.stop()
    }
}

private struct SpeakerWindowView: View {
    let close: () -> Void
    @ObservedObject private var controller = MultiSpeakerController.shared
    @ObservedObject private var testPlayer = SpeakerTestPlayer.shared
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var explainsMix = false
    @State private var confirmsMixOff = false

    private struct Row: Identifiable {
        let id: String
        let name: String
        let connected: Bool
        let hasVolume: Bool
        let symbol: String
    }

    /// 연결된 출력과, 선택해 두었지만 지금 연결되지 않은 출력.
    private var rows: [Row] {
        let outputs = MultiSpeakerHAL.physicalOutputs()
        let connected = Set(outputs.map(\.uid))
        return outputs.map { output -> Row in
            let hasVolume = MultiSpeakerHAL.volume(of: output.id) != nil
            let symbol: String
            if MultiSpeakerHAL.isAirPlay(output.id) {
                symbol = "airplayaudio"
            } else if MultiSpeakerHAL.isBluetooth(output.id) {
                symbol = "headphones"
            } else if MultiSpeakerHAL.isBuiltIn(output.id) {
                symbol = output.name.contains("MacBook") ? "laptopcomputer" : "hifispeaker"
            } else {
                // 하드웨어 음량이 없는 출력은 대부분 HDMI·DisplayPort 모니터다.
                symbol = hasVolume ? "hifispeaker" : "display"
            }
            return Row(id: output.uid, name: output.name, connected: true, hasVolume: hasVolume, symbol: symbol)
        } + controller.selectedUIDs.subtracting(connected).sorted().map {
            Row(id: $0, name: controller.preference(for: $0).name, connected: false, hasVolume: true,
                symbol: "speaker.badge.exclamationmark")
        }
    }

    var body: some View {
        let rows = self.rows
        let selected = controller.selectedUIDs
        // 지연 기준과 테스트에 쓰는 출력: 지금 듣는 출력과 기억해 둔 '골라 듣기' 조합.
        let chosen = rows.filter { selected.contains($0.id) || controller.isListening(uid: $0.id) }
        let readyCount = rows.filter { $0.connected && selected.contains($0.id) }.count
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerSection
                    masterControl
                    deviceList(rows)
                    Divider()
                    layoutSection(rows)
                    Divider()
                    delaySection(chosen)
                    Divider()
                    videoSection
                    Divider()
                    mixSection
                    Divider()
                    testSection(readyCount: readyCount)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            bottomBar
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .tint(.blue)
        .preferredColorScheme(appearance.effectiveColorScheme(for: systemColorScheme))
        .environment(\.httPalette, HTTThemeCenter.shared.paletteID.tokens)
        .alert("시스템 소리 접근이 필요합니다", isPresented: $explainsMix) {
            Button("켜기") { controller.softwareMixEnabled = true }
            Button("취소", role: .cancel) {}
        } message: {
            Text("좌우 배치·음량·지연 보정을 적용하려면 다른 앱의 재생 소리를 받아 선택한 스피커로 다시 내보내야 합니다. 소리는 저장하거나 외부로 보내지 않습니다. 동시 재생 중에 macOS가 허용 여부를 묻고, 거절하면 기본 동시 재생이 유지됩니다.")
        }
    }

    // MARK: 상태·듣기 방식·전체 음량(메뉴와 같은 구성)

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "hifispeaker.2.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                Text(controller.outputSummary).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                SpeakerHelpButton(title: "듣기 방식 안내",
                                  text: "'한 대만'은 고른 출력을 시스템 기본 출력으로 씁니다. '골라 듣기'는 체크한 출력을 함께 재생하며 조합을 기억합니다. '모두 듣기'는 연결된 모든 출력을 함께 재생합니다.")
            }
            Picker("듣기 방식", selection: Binding(
                get: { controller.listenMode },
                set: { mode in controller.setListenMode(mode) { controller.report($0) } }
            )) {
                ForEach(MultiSpeakerController.ListenMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(controller.isSwitching)
            .accessibilityLabel("듣기 방식")
            if let message = controller.lastMessage { warning(message) }
        }
    }

    /// 함께 들을 때는 가운데가 원래 출력(100%)이고, 한 대만 들을 때는 그 출력의 음량이다.
    private var masterControl: some View {
        let volume = controller.outputVolume
        let shown = volume ?? controller.masterVolume
        let enabled = volume != nil && !controller.isSwitching
        let muted = controller.isOutputMuted
        let percent = Int((shown * 100).rounded())
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(controller.isActive ? "전체 조절" : "전체 음량").font(.headline)
                Spacer()
                Text("\(percent)%")
                    .font(.title3.bold())
                    .monospacedDigit()
                    .accessibilityHidden(true)
                Button("100%") { controller.setOutputVolume(1) }
                    .disabled(!enabled || shown == 1)
                    .help("원래 출력(100%)으로 되돌리기")
                    .accessibilityLabel("전체 음량 100퍼센트로 되돌리기")
            }
            HStack(spacing: 8) {
                Button { controller.toggleOutputMute() } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
                }
                .buttonStyle(.borderless)
                .disabled(!controller.canMuteOutput)
                .help(muted ? "전체 음소거 해제" : "전체 음소거")
                .accessibilityLabel("전체 음소거")
                .accessibilityValue(muted ? "켜짐" : "꺼짐")
                Slider(value: Binding(get: { Double(shown) },
                                      set: { controller.setOutputVolume(Float($0)) }),
                       in: 0...Double(MultiSpeakerController.maxLevel))
                    .disabled(!enabled)
                    .accessibilityLabel("전체 음량")
                    .accessibilityValue("\(percent)퍼센트")
            }
            if !enabled {
                if !controller.isSwitching { caption("이 출력은 여기에서 음량을 조절할 수 없습니다.") }
            } else if controller.isActive {
                if !controller.softwareMixEnabled {
                    if shown > 1 {
                        warning("정밀 믹싱이 꺼져 있어 100%까지만 적용됩니다.")
                    } else {
                        caption("100%를 넘겨 키우려면 아래 정밀 믹싱을 켜 주세요.")
                    }
                } else if shown > 1 && !controller.isMixApplied {
                    warning("정밀 믹싱 적용 전이라 지금은 100%까지만 나옵니다.")
                } else if shown > 1 {
                    caption("모든 스피커를 같은 배율로 증폭 중 · 큰 소리는 리미터가 눌러 음색이 달라질 수 있습니다.")
                }
            }
            if let message = controller.hardwareWarning { warning(message) }
        }
    }

    // MARK: 기기 목록

    private func deviceList(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rows) { deviceRow($0) }
            if rows.isEmpty { caption("연결된 출력이 없습니다.") }
        }
    }

    private func status(of row: Row) -> String {
        let preference = controller.preference(for: row.id)
        if !row.connected { return "연결 안 됨" }
        if !controller.isListening(uid: row.id) { return "선택 안 함" }
        if preference.muted {
            return controller.isPlaying && controller.canSilence(uid: row.id) ? "음소거" : "음소거 대기"
        }
        if controller.soloUID == row.id { return "단독 듣기" }
        if controller.soloUID != nil { return "잠시 꺼짐" }
        if controller.isSwitching { return "전환 중" }
        if preference.layout != .stereo && controller.isActive && !controller.isMixApplied { return "배치 대기" }
        return "재생 출력"
    }

    private func deviceRow(_ row: Row) -> some View {
        let preference = controller.preference(for: row.id)
        let listening = controller.isListening(uid: row.id)
        // 내장 출력은 비율이 아니라 지금의 실제 음량을 보여 주고 그대로 조절한다.
        let actual = controller.deviceVolumeTarget(uid: row.id) == nil ? nil : controller.actualVolume(uid: row.id)
        let gain = preference.gain
        let shown = actual ?? gain
        let percent = Int((shown * 100).rounded())
        // 개별 몫이 100%를 넘는 경우. 전체 100% 초과는 위 전체 음량에서 안내한다.
        let effective = controller.masterVolume * gain
        let ownBoost = actual == nil && min(1, controller.masterVolume) * gain > 1
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                selectionControl(row, listening: listening)
                Image(systemName: row.symbol)
                    .frame(width: 22)
                    .foregroundStyle(listening ? Color.blue : Color.secondary)
                    .accessibilityHidden(true)
                Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                Text(status(of: row)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Text(actual == nil ? controller.shareText(uid: row.id) : "음량 \(percent)%")
                    .monospacedDigit().accessibilityHidden(true)
                if actual == nil {
                    Button("100") { update(row) { $0.gain = 1 } }
                        .controlSize(.small)
                        .disabled(gain == 1)
                        .help("이 스피커 비율을 100%로 되돌리기")
                        .accessibilityLabel("\(row.name) 상대 음량 100퍼센트로 되돌리기")
                }
            }
            HStack(spacing: 8) {
                Button { update(row) { $0.muted.toggle() } } label: {
                    Image(systemName: preference.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 18)
                }
                .buttonStyle(.borderless)
                .help(preference.muted ? "음소거 해제" : "음소거")
                .accessibilityLabel("\(row.name) 음소거")
                .accessibilityValue(preference.muted ? "켜짐" : "꺼짐")
                Slider(value: Binding(
                    get: { Double(shown) },
                    set: { value in
                        if actual != nil {
                            controller.setDeviceVolume(Float(value), uid: row.id)
                        } else {
                            update(row) { $0.gain = controller.adjustedLevel(Float(value)) }
                        }
                    }
                ), in: 0...Double(actual == nil ? MultiSpeakerController.maxLevel : 1))
                .help(actual == nil ? "전체 조절에 대한 이 스피커의 비율 · 함께 들을 때 적용되며 실제 출력은 최대 200%"
                      : "이 스피커의 현재 실제 음량")
                .accessibilityLabel(actual == nil ? "\(row.name) 상대 음량" : "\(row.name) 음량")
                .accessibilityValue("\(percent)퍼센트")
            }
            .opacity(listening ? 1 : 0.4)
            if listening && controller.isActive {
                if actual == nil && effective > MultiSpeakerController.maxLevel {
                    caption("전체 × 개별이 상한을 넘어 200%로 제한됩니다.")
                } else if ownBoost && !controller.isMixApplied {
                    caption("전체 × 개별 \(Int((effective * 100).rounded()))% · 증폭 적용 전이라 100%까지만 나옵니다.")
                }
                if preference.muted && row.connected && !controller.canSilence(uid: row.id) {
                    warning("음소거를 지원하지 않는 출력이라 정밀 믹싱이 적용되어야 꺼집니다.")
                } else if !row.hasVolume && !controller.softwareMixEnabled {
                    caption("하드웨어 음량 없음 · 음량 조절에는 정밀 믹싱이 필요합니다.")
                }
            }
        }
    }

    /// '한 대만'은 라디오, 나머지는 체크. '모두 듣기'와 전환 중에는 바꾸지 않는다.
    @ViewBuilder
    private func selectionControl(_ row: Row, listening: Bool) -> some View {
        let mode = controller.listenMode
        let choose: (Bool) -> Void = { value in
            controller.chooseOutput(uid: row.id, name: row.name, selected: value) { controller.report($0) }
        }
        if mode == .single {
            Button { choose(true) } label: {
                Image(systemName: listening ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(listening ? Color.blue : Color.secondary)
                    .frame(width: 16)
            }
            .buttonStyle(.borderless)
            .disabled(!row.connected || controller.isSwitching)
            .accessibilityLabel("\(row.name)로 출력")
            .accessibilityAddTraits(listening ? .isSelected : [])
        } else {
            Toggle("\(row.name) 선택", isOn: Binding(get: { listening || (!row.connected && mode == .pick) },
                                                     set: { choose($0) }))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .frame(width: 16)
                .disabled(mode == .all || controller.isSwitching)
        }
    }

    private func update(_ row: Row, _ change: (inout MultiSpeakerController.Preference) -> Void) {
        var updated = controller.preference(for: row.id)
        updated.name = row.name
        change(&updated)
        controller.setPreference(updated, for: row.id)
    }

    // MARK: 좌우 배치

    private func layoutSection(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("좌우 배치", help: "각 스피커에서 낼 소리를 고릅니다. '왼쪽·오른쪽'은 함께 듣는 중에 정밀 믹싱이 적용되어야 들립니다. 헤드폰 단추는 함께 듣는 중에 그 스피커만 듣고, 다시 누르면 전체로 돌아옵니다.")
            ForEach(rows) { row in
                HStack(spacing: 8) {
                    Text(row.name).lineLimit(1).truncationMode(.middle).help(row.name)
                    Spacer(minLength: 4)
                    layoutPicker(row)
                    soloButton(row)
                }
            }
            if !controller.isMixApplied && rows.contains(where: { controller.preference(for: $0.id).layout != .stereo }) {
                warning("정밀 믹싱 적용 전이라 지금은 양쪽 소리가 그대로 나옵니다.")
            }
        }
    }

    private func layoutPicker(_ row: Row) -> some View {
        Picker("\(row.name) 채널 배치", selection: Binding(
            get: { controller.preference(for: row.id).layout },
            set: { layout in update(row) { $0.layout = layout } }
        )) {
            Text("왼쪽").tag(SpeakerLayout.left)
            Text("양쪽").tag(SpeakerLayout.stereo)
            Text("오른쪽").tag(SpeakerLayout.right)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("채널 배치: 이 스피커에서 낼 소리")
    }

    private func soloButton(_ row: Row) -> some View {
        let solo = controller.soloUID == row.id
        let help: String
        if solo {
            help = "전체 스피커 듣기"
        } else if !controller.isPlaying {
            help = "함께 듣는 중에 한 대만 들을 수 있습니다."
        } else if controller.canSolo(uid: row.id) {
            help = "이 스피커만 듣기"
        } else {
            help = "다른 출력 중 음소거를 지원하지 않는 것이 있어 정밀 믹싱이 필요합니다."
        }
        return Toggle(isOn: Binding(get: { solo }, set: { _ in controller.toggleSolo(uid: row.id) })) {
            Image(systemName: "headphones").frame(width: 18)
        }
        .toggleStyle(.button)
        .disabled(!solo && !controller.canSolo(uid: row.id))
        .help(help)
        .accessibilityLabel("\(row.name)만 듣기")
    }

    // MARK: 시간 맞추기

    /// 늦게 들리는 스피커를 기준으로 고르고, 나머지를 함께 늦춘다.
    private func delaySection(_ rows: [Row]) -> some View {
        let reference = controller.delayReferenceUID
        let delay = reference.map { controller.delayMilliseconds(for: $0) } ?? 0
        // AirPlay가 하나뿐이면 추천만 한다. 이미 고른 값은 바꾸지 않는다.
        let airPlay = rows.filter { row in
            row.connected && MultiSpeakerHAL.device(uid: row.id).map(MultiSpeakerHAL.isAirPlay) == true
        }
        return section("스피커 지연", help: "늦게 들리는 스피커를 기준으로 고르면 나머지 스피커를 늦춥니다. 두 소리가 겹쳐 들릴 때까지 늘려 주세요. 그만큼 영상이 소리보다 빨라지는 것은 '한툴 영상 자동 맞추기'가 보정합니다. 무선 연결은 지연이 바뀌면 다시 맞춰야 합니다.") {
            HStack(spacing: 12) {
                Picker("늦는 장치", selection: Binding(
                    get: { reference ?? "" },
                    set: { controller.delayReferenceUID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("지정 안 함").tag("")
                    ForEach(rows) { Text($0.name).tag($0.id) }
                    if let reference, !rows.contains(where: { $0.id == reference }) {
                        Text("\(controller.preference(for: reference).name) (선택 안 됨)").tag(reference)
                    }
                }
                .frame(maxWidth: 340)
                Spacer(minLength: 0)
                Text("\(delay) ms")
                    .font(.title.bold())
                    .monospacedDigit()
                    .fixedSize()
                    .foregroundStyle(reference == nil ? Color.secondary : Color.primary)
                    .accessibilityLabel("지연 \(delay)밀리초")
            }
            // 늦는 장치를 고르기 전에도 조절부는 자리를 지키고 흐리게만 둔다.
            VStack(alignment: .leading, spacing: 8) {
                Slider(value: Binding(
                    get: { Double(delay) },
                    set: { value in
                        if let reference { controller.setDelayMilliseconds(Int(value.rounded()), for: reference) }
                    }
                ), in: 0...Double(SpeakerMixEngine.maxDelayMilliseconds))
                .accessibilityLabel("나머지 스피커 지연")
                .accessibilityValue("\(delay)밀리초")
                HStack(spacing: 4) {
                    ForEach([-100, -10, -1, 1, 10, 100], id: \.self) { step in
                        Button(step > 0 ? "+\(step)" : "\(step)") {
                            if let reference { controller.setDelayMilliseconds(delay + step, for: reference) }
                        }
                        .monospacedDigit()
                        .accessibilityLabel("지연 \(abs(step))밀리초 \(step > 0 ? "늘리기" : "줄이기")")
                    }
                    Spacer(minLength: 4)
                    Button("초기화") {
                        if let reference { controller.setDelayMilliseconds(0, for: reference) }
                    }
                    .disabled(delay == 0)
                }
            }
            .disabled(reference == nil)
            if reference != nil {
                if !controller.softwareMixEnabled {
                    warning("저장만 됩니다. 소리에 반영하려면 아래 정밀 믹싱을 켜 주세요.")
                } else if !controller.isPlaying {
                    caption("테스트나 전체 그룹 재생 중에 적용됩니다.")
                } else if !controller.isDelayReferencePlaying {
                    warning("기준 스피커가 재생 그룹에 없어 지연을 적용하지 않습니다.")
                } else if !controller.isMixApplied {
                    warning("아직 적용 전입니다. 시스템 오디오 녹음이 허용되고 소리가 재생되어야 적용됩니다.")
                } else {
                    Label("지연 적용 중", systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if airPlay.count == 1, let suggestion = airPlay.first {
                Button("추천: '\(suggestion.name)'(AirPlay)를 늦는 스피커로 선택") {
                    controller.delayReferenceUID = suggestion.id
                }
            } else {
                caption("한쪽 소리가 늦게 들리면 그 스피커를 고르세요.")
            }
        }
    }

    // MARK: 영상 맞추기·정밀 믹싱

    private var videoSection: some View {
        VStack(alignment: .leading, spacing: 8) { videoSyncControls }
    }

    private var mixSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("정밀 믹싱").font(.headline)
                SpeakerHelpButton(title: "정밀 믹싱 안내",
                                  text: "좌우 배치, 지연 보정, 하드웨어 음량이 없는 출력(HDMI·DisplayPort 등)의 음량 조절에 필요합니다. 꺼져 있으면 해당 출력은 음량을 조절할 수 없습니다. 무선 출력은 지연되어 어긋날 수 있고, 보호된 콘텐츠나 마이크가 함께 있는 출력은 지원이 제한됩니다.")
                Spacer()
                Toggle("정밀 믹싱", isOn: Binding(
                    get: { controller.softwareMixEnabled },
                    set: { enabled in
                        if enabled {
                            explainsMix = true
                        } else if controller.turningMixOffRaisesVolume {
                            confirmsMixOff = true
                        } else {
                            controller.softwareMixEnabled = false
                        }
                    }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .alert("소리가 갑자기 커질 수 있습니다", isPresented: $confirmsMixOff) {
                    Button("정밀 믹싱 끄기", role: .destructive) { controller.softwareMixEnabled = false }
                    Button("취소", role: .cancel) {}
                } message: {
                    Text("하드웨어 음량이 없는 출력(HDMI·DisplayPort 등)은 원래 크기로 재생되고 음소거가 풀릴 수 있습니다. 먼저 재생 중인 앱의 음량을 낮춰 주세요.")
                }
            }
            if let status = controller.mixStatus { caption(status) }
        }
    }

    /// 영상 화면만 늦춘다. 소리와 스피커 지연 저장값은 바꾸지 않는다.
    @ViewBuilder
    private var videoSyncControls: some View {
        HStack(spacing: 6) {
            Text("영상 자동 맞춤").font(.headline)
            SpeakerHelpButton(title: "영상 자동 맞추기 안내",
                              text: "한툴 브라우저에서 영상을 재생하면 자동으로 맞춥니다. 화면이 늦으면 −, 소리가 늦으면 +를 누릅니다. 보호(DRM) 영상, 브라우저 기본 자막 표시 중, PIP, 영상 자체 전체 화면, 숨긴 탭, 화면 복사가 되지 않는 영상은 원본 화면 그대로입니다. 기본 재생 막대가 있는 영상은 막대를 조작하는 동안 원본 화면을 보입니다. 화면 지연은 최대 \(BrowserVideoSync.maxDelayMilliseconds) ms입니다.")
            Spacer()
            Toggle("한툴 영상 자동 맞추기", isOn: Binding(
                get: { controller.videoSyncEnabled },
                set: { controller.videoSyncEnabled = $0 }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
        }
        let enabled = controller.videoSyncEnabled
        let delay = controller.videoDelayMilliseconds
        let trim = controller.videoSyncTrimMilliseconds
        caption(!enabled ? "영상 자동 맞춤이 꺼져 있습니다."
                : delay > 0 ? "화면 지연 \(delay) ms 적용" : "스피커 지연이 적용되면 자동으로 시작합니다.")
        HStack(spacing: 4) {
            Text("화면 미세 조절 \(trim > 0 ? "+" : "")\(trim) ms").monospacedDigit().lineLimit(1)
            Spacer(minLength: 4)
            ForEach([-50, -10, 10, 50], id: \.self) { step in
                Button(step > 0 ? "+\(step)" : "\(step)") { controller.videoSyncTrimMilliseconds = trim + step }
                    .monospacedDigit()
                    .accessibilityLabel("화면 지연 \(abs(step))밀리초 \(step > 0 ? "늘리기" : "줄이기")")
            }
            Button("초기화") { controller.videoSyncTrimMilliseconds = 0 }.disabled(trim == 0)
        }
        .disabled(!enabled)
    }

    // MARK: 테스트 음악

    private func testSection(readyCount: Int) -> some View {
        let canStart = !controller.isSwitching && (controller.isActive || readyCount >= 2)
        let status: String
        if testPlayer.isPreparing {
            status = "스피커 그룹을 준비하는 중…"
        } else if testPlayer.isPlaying {
            status = "32초 테스트 음악 재생 중"
        } else if !canStart && !controller.isSwitching {
            status = "'골라 듣기'에서 스피커를 2개 이상 선택하세요 (지금 \(readyCount)개)"
        } else {
            status = "테스트 준비됨"
        }
        return VStack(alignment: .leading, spacing: 8) {
            sectionTitle("테스트 음악",
                         help: testPlayer.track.guide.replacingOccurrences(of: "고급의 ", with: ""))
            Picker("테스트 곡", selection: $testPlayer.track) {
                ForEach(SpeakerTestTrack.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("테스트 곡")
            HStack(spacing: 8) {
                Button { testPlayer.start() } label: { Label("재생", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent)
                    .disabled(testPlayer.isRunning || !canStart)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("테스트 시작 (⌘↩)")
                Button { testPlayer.stop() } label: { Label("정지", systemImage: "stop.fill") }
                    .disabled(!testPlayer.isRunning)
                Toggle(isOn: $testPlayer.repeats) { Label("반복", systemImage: "repeat") }
                    .toggleStyle(.button)
                Spacer(minLength: 0)
            }
            caption(status)
            if let message = testPlayer.errorMessage { warning(message) }
        }
    }

    // MARK: 아래 줄과 공통 모양

    private var bottomBar: some View {
        HStack {
            if controller.isActive || controller.isSwitching {
                Button("전체 연결 해제") { controller.stop() }
            }
            Spacer()
            Button("닫기", action: close).keyboardShortcut(.cancelAction)
        }
    }

    private func sectionTitle(_ title: String, help: String) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            SpeakerHelpButton(title: "\(title) 안내", text: help)
        }
    }

    private func section<Content: View>(_ title: String, help: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle(title, help: help)
            content()
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// 색만으로 알리지 않도록 기호를 함께 둔다. 글자는 읽기 쉬운 기본색.
    private func warning(_ text: String) -> some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.callout)
    }
}

/// 긴 설명은 눌러서 본다. 마우스를 올려도 같은 글이 보인다.
private struct SpeakerHelpButton: View {
    let title: String
    let text: String
    @State private var isPresented = false

    var body: some View {
        Button { isPresented.toggle() } label: {
            Image(systemName: "questionmark.circle")
        }
        .buttonStyle(.borderless)
        .help(text)
        .accessibilityLabel(title)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 280, alignment: .leading)
                .padding(14)
        }
    }
}

// MARK: - Mac 관리

private struct MacManagementPane: View {
    @ObservedObject var store: SettingsSectionStore
    @ObservedObject private var integration = BTNIntegration.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: integration.statusSymbolName)
                    .foregroundStyle(integration.statusColor)
                Text(integration.statusSummary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(integration.modeBadgeTitle)
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .background(.httCard)
            Divider()
            if store.section == .macManagement {
                DetailView(model: integration.model)
            } else {
                VStack(spacing: 0) {
                    BTNSettingsView(integration: integration)
                    Divider()
                    AISettingsView(scope: .macManagement)
                }
            }
        }
        .onAppear { integration.prepareForDisplay() }
    }
}

// MARK: - 화면 번역 (임시 캡처 모드 안내와 시작)

private struct ScreenTranslationPane: View {
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var colorScheme

    private var palette: HTTThemePalette {
        appearance.palette(for: colorScheme)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("화면 위에 투명한 캡처 영역을 띄워 그 안의 글자를 번역합니다.", systemImage: "text.viewfinder")
                            .font(.headline)
                        Text("캡처 모드가 시작되면 현재 웹페이지나 작업 창 위에 바로 투명한 캡처 영역이 나타납니다. 영역의 닫기 버튼이나 Esc로 캡처를 끝낼 수 있습니다.")
                            .font(.callout)
                            .foregroundStyle(palette.text2)
                        Text("다른 앱을 보는 중이라면 전역 단축키 \(GlobalHotKey.displayString)으로 바로 캡처 모드를 열 수 있습니다(이 경우 끝낸 뒤 작업 창을 자동으로 열지 않습니다).")
                            .font(.callout)
                            .foregroundStyle(palette.text2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                // 실행·취소·원문보기·상태: 상단 상태 메뉴와 같은 명령(translationActions)을 그대로 쓴다.
                // 명령이 아직 준비되지 않았으면 기존 시작 버튼만 보인다.
                TranslationActionsCard(
                    fallbackStart: { MailWindowCoordinator.shared.startCaptureModeFromWorkbench() }
                )
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
