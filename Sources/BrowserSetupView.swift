import AppKit
import SwiftUI
import Translation

// 브라우저 연결 확인, Chrome·Whale 설치 준비, Safari 확장 켜기 안내.
// 확장 로드와 Safari 확장 켜기는 브라우저 화면에서 사용자가 직접 확인해야 한다(앱이 대신 켜지 않는다).

struct BrowserSetupView: View {
    @ObservedObject private var integration = BrowserIntegration.shared
    @ObservedObject var settingsStore: SettingsSectionStore

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("브라우저 연결")
                    Spacer()
                    Button("연결 다시 확인") { integration.recoverConnection() }
                        .help("한툴과 브라우저의 연결을 확인하고 복구합니다.")
                }
                if TranslationBackend.externalOptionsVisible {
                    HStack {
                        Text("웹 번역(DeepL·Google·Papago) 전송 동의")
                        Spacer()
                        Button("앱 설정으로 이동") { settingsStore.section = .general }
                    }
                }
            } header: {
                Text("번역 확장")
            }

            ForEach(BrowserIntegration.ChromiumBrowser.allCases) { browser in
                chromiumSection(browser)
            }

            Section {
                LabeledContent("상태", value: integration.safariState.text)
                HStack {
                    Spacer()
                    Button("상태 다시 확인") { integration.refreshSafariState() }
                    Button("Safari 확장 설정 열기") { integration.openSafariExtensionSettings() }
                        .disabled(!integration.hasBundledSafariExtension)
                }
            } header: {
                Text("Safari")
            } footer: {
                Text("Safari 번역은 macOS 26 이상과 확장 허용·언어 팩이 필요합니다.")
            }

            Section {
                Button("언어팩") { settingsStore.showLanguagePackSheet = true }
            }

            if let message = integration.lastMessage {
                Section {
                    Text(message).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            integration.refreshRegistrations()
            integration.refreshSafariState()
        }
        .sheet(isPresented: $settingsStore.showLanguagePackSheet) {
            LanguagePackDownloadView(model: LanguagePackModel())
        }
    }

    private func chromiumSection(_ browser: BrowserIntegration.ChromiumBrowser) -> some View {
        let state = integration.registrations[browser] ?? .notRegistered
        return Section {
            LabeledContent("상태", value: state.text)
            Button {
                integration.startInstall(browser)
            } label: {
                Text("설치 시작").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(state == .browserMissing)

            installSteps(browser)

            HStack {
                Text(integration.stagedExtensionURL.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button("폴더 보기") { integration.revealStagedExtension() }
                Button("경로 복사") { integration.copyStagedExtensionPath() }
                Button("확장 관리 다시 열기") { integration.openExtensionsPage(browser) }
                    .disabled(state == .browserMissing)
            }
            .controlSize(.small)

            Button("연결 해제") { integration.unregister(browser) }
                .disabled(state == .notRegistered || state == .browserMissing)
        } header: {
            Text(browser.title)
        } footer: {
            Text("설치 후 확장을 로드하고, 한툴 업데이트 뒤 새로고침하세요.")
        }
    }

    private func installSteps(_ browser: BrowserIntegration.ChromiumBrowser) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            installStep(1, "gearshape.2", "개발자 모드에서 '압축해제된 확장 로드'를 누르세요.")
            installStep(2, "folder", "폴더 선택 창에서 ⌘⇧G를 누르세요.")
            installStep(3, "doc.on.clipboard", "⌘V로 경로를 붙여넣고 엔터를 누르세요.")
            installStep(4, "checkmark.circle", "'선택'을 눌러 확장을 로드하세요.")
            installStep(5, "puzzlepiece.extension", "한툴 아이콘을 눌러 Mac 연결에 동의하세요.")
        }
        .padding(.vertical, 4)
    }

    private func installStep(_ number: Int, _ symbol: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle().fill(.tint.opacity(0.15))
                Text("\(number)").font(.caption.bold()).foregroundStyle(.tint)
            }
            .frame(width: 22, height: 22)
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(text).font(.callout)
            Spacer(minLength: 0)
        }
    }
}

/// 브라우저 "언어팩" 버튼이 여는 앱 안의 설치 창.
@MainActor
enum LanguagePackWindow {
    private static var window: NSWindow?
    private static var model: LanguagePackModel?
    private static var closeObserver: NSObjectProtocol?
    private static var handledPrompts = Set<String>()
    private static var autoPrompted = Set<String>()

    /// 번역 중 실제로 없다고 확인된 언어쌍("ja→ko")의 설치를 바로 시작한다. 자동 번역은 앱 실행 중 언어쌍마다
    /// 한 번만(취소·실패 뒤 반복 없음), 직접 누른 번역은 누를 때마다 한 번 창을 연다.
    static func autoInstall(_ text: String, prompt: String) {
        let parts = text.components(separatedBy: "→")
        guard parts.count == 2 else { return }
        let pair = LanguagePackModel.Pair(source: parts[0], target: parts[1])
        if prompt == "auto" {
            guard !autoPrompted.contains(pair.id) else { return }
        } else {
            guard handledPrompts.insert("\(prompt)|\(pair.id)").inserted else { return }
        }
        autoPrompted.insert(pair.id)
        Task {
            guard await BrowserPackStatus.current(from: pair.sourceLanguage, to: pair.targetLanguage) == .supported else { return }
            show()
            model?.request(pair)
        }
    }

    static func show() {
        if let window, window.isVisible || window.isMiniaturized, let model {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            Task { await model.refresh() }
            return
        }
        window?.contentView = nil
        let newModel = LanguagePackModel()
        let newWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 480),
                                 styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        newWindow.title = "한툴 번역 언어팩"
        newWindow.isReleasedWhenClosed = false
        newWindow.contentView = NSHostingView(rootView: LanguagePackDownloadView(model: newModel))
        newWindow.center()
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        // 설치 중에 창을 닫으면 취소로 보고 대기열을 비운다.
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
                                                               object: newWindow, queue: .main) { _ in
            MainActor.assumeIsolated {
                if newModel.busy { newModel.stop() }
            }
        }
        window = newWindow
        model = newModel
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// 언어팩 설치 상태와 차례대로 받기. Apple Translation은 언어쌍 단위로만 준비하므로 쌍을 하나씩 받는다.
/// 설치 여부는 항상 LanguageAvailability로 다시 확인하며, 브라우저 번역과 같은 전략(26.4 이상 lowLatency)을 본다.
@MainActor
private final class LanguagePackModel: ObservableObject {
    struct Pair: Identifiable, Equatable {
        let source: String
        let target: String
        var id: String { "\(source)→\(target)" }
        var title: String { "\(Self.name(source)) → \(Self.name(target))" }
        var sourceLanguage: Locale.Language { AppLanguage(rawValue: source)?.localeLanguage ?? Locale.Language(identifier: source) }
        var targetLanguage: Locale.Language { AppLanguage(rawValue: target)?.localeLanguage ?? Locale.Language(identifier: target) }
        private static func name(_ code: String) -> String {
            AppLanguage(rawValue: code)?.displayNameKorean
                ?? Locale(identifier: "ko").localizedString(forIdentifier: code) ?? code
        }
    }

    @Published var rows: [Pair] = []
    @Published var statuses: [String: LanguageAvailability.Status] = [:]
    @Published var configuration: TranslationSession.Configuration?
    @Published var current: Pair?
    @Published var message = ""
    private var queue: [Pair] = []
    private var extra: [Pair] = []
    private var requested: [Pair] = []
    private var starting = false
    private(set) var attempt = 0

    var busy: Bool { current != nil || starting }
    var missing: [Pair] { rows.filter { statuses[$0.id] == .supported } }

    private func status(_ pair: Pair) async -> LanguageAvailability.Status {
        await BrowserPackStatus.current(from: pair.sourceLanguage, to: pair.targetLanguage)
    }

    /// 영어·일본어·중국어(간체)·한국어 기본 줄, 웹 번역에서 없다고 확인된 쌍, 사용자가 고른 쌍을 다시 검사한다.
    func refresh() async {
        let context = BrowserLanguagePackContext.shared.snapshot()
        let target = AppLanguage(rawValue: context.target) ?? .korean
        var pairs: [Pair] = ["en", "ja", "zh-Hans", "ko"].compactMap { code in
            guard let language = AppLanguage(rawValue: code) else { return nil }
            let partner: AppLanguage = language == target ? (target == .english ? .korean : .english) : target
            return Pair(source: language.rawValue, target: partner.rawValue)
        }
        let reported: [Pair] = context.missing.compactMap { text in
            let parts = text.components(separatedBy: "→")
            guard parts.count == 2 else { return nil }
            return Pair(source: parts[0], target: parts[1])
        }
        for pair in reported + extra where !pairs.contains(pair) { pairs.append(pair) }
        rows = pairs
        for pair in pairs { update(pair, await status(pair)) }
    }

    private func update(_ pair: Pair, _ value: LanguageAvailability.Status) {
        if value == .installed, statuses[pair.id] != .installed { BrowserLanguagePackContext.shared.packsChanged() }
        statuses[pair.id] = value
    }

    var ready: Bool { !rows.isEmpty && !busy && rows.allSatisfy { statuses[$0.id] == .installed } }

    /// 창이나 앱이 다시 활성화될 때: 설정에서 받은 팩을 반영하고, 지난 실패 안내는 지운다.
    func activated() async {
        guard !busy else { return }
        await refresh()
        if missing.isEmpty { message = "" }
    }

    func recheck() async {
        message = "설치 상태를 다시 확인하는 중…"
        await refresh()
        if !requested.isEmpty, requested.allSatisfy({ statuses[$0.id] == .installed }) {
            message = "설치가 끝났습니다. 브라우저에서 '번역'을 다시 누르세요."
            return
        }
        message = missing.isEmpty ? ""
            : "아직 \(missing.count)개가 없습니다. '받기'를 눌러 주세요."
    }

    func add(source: AppLanguage, target: AppLanguage) {
        guard !busy else { return }
        guard source != target else {
            message = "원문과 번역 언어가 같습니다. 다른 언어를 골라 주세요."
            return
        }
        let pair = Pair(source: source.rawValue, target: target.rawValue)
        if !extra.contains(pair) { extra.append(pair) }
        Task {
            await refresh()
            install([pair])
        }
    }

    func install(_ pairs: [Pair]) {
        guard !busy else { return }
        guard !pairs.isEmpty else { return }
        queue = pairs
        starting = true
        Task { await startNext() }
    }

    /// 번역이 요청한 언어쌍. 이미 받는 중이면 겹치지 않게 뒤에 줄 세운다.
    func request(_ pair: Pair) {
        if !extra.contains(pair) { extra.append(pair) }
        if !requested.contains(pair) { requested.append(pair) }
        if !busy {
            install([pair])
        } else if current != pair, !queue.contains(pair) {
            queue.append(pair)
        }
        Task { await refresh() }
    }

    func stop() {
        attempt += 1
        queue = []
        starting = false
        current = nil
        configuration = nil
        message = "중지했습니다. '받기'를 눌러 다시 시도할 수 있습니다."
    }

    private func startNext() async {
        starting = false
        while !queue.isEmpty {
            let pair = queue.removeFirst()
            current = pair
            let now = await status(pair)
            update(pair, now)
            guard current == pair else { return }
            if now == .supported {
                attempt += 1
                message = "\(pair.title): macOS 창이 뜨면 '다운로드'를 누르고 끝날 때까지 이 창을 닫지 마세요."
                configuration = TranslationBackend.system.makeConfiguration(source: pair.sourceLanguage,
                                                                            target: pair.targetLanguage)
                return
            }
        }
        current = nil
        configuration = nil
        await recheck()
    }

    /// prepareTranslation()이 끝난 뒤: 성공·실패 말과 상관없이 실제 설치 상태로 판정한다.
    func finish(_ finished: Int, failure: String?) async {
        guard finished == attempt, let pair = current else { return }
        var now = await status(pair)
        // 승인 뒤 내려받기가 뒤에서 이어질 수 있어 최대 2분 동안 다시 확인한다.
        var tries = 0
        while failure == nil, now == .supported, tries < 60 {
            message = "\(pair.title): 내려받기를 확인하는 중…"
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard finished == attempt else { return }
            now = await status(pair)
            tries += 1
        }
        guard finished == attempt else { return }
        update(pair, now)
        configuration = nil
        if now != .installed {
            queue = []
            current = nil
            message = "\(pair.title) 설치가 확인되지 않았습니다(취소 또는 실패). '받기'로 다시 시도하거나 '상태 다시 확인'을 누르세요."
                + (failure.map { " (\($0))" } ?? "")
            return
        }
        // 위에서 세션 설정을 비워 지금 작업이 취소될 수 있으므로 다음 쌍은 새 작업에서 시작한다.
        Task { await startNext() }
    }
}

/// 언어팩 다운로드 전용 화면: 원문은 항상 자동 인식되며, 여기서는 받을 번역 언어팩만 고른다
/// (소스 언어 자동 인식 동작을 바꾸지 않는다).
private struct LanguagePackDownloadView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isPresented) private var isPresented
    @StateObject private var model: LanguagePackModel
    @State private var packSource: AppLanguage = .english
    @State private var packTarget: AppLanguage = .korean

    init(model: LanguagePackModel) {
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        Form {
            Section {
                if model.ready {
                    Label("준비 완료", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(.green)
                    Text("브라우저에서 '번역'을 누르세요.").font(.callout)
                } else {
                    Text("① '빠진 기본팩 모두 받기' → ② macOS 창에서 '다운로드' → ③ 브라우저에서 '번역'")
                        .font(.callout)
                }
                ForEach(model.rows) { pair in
                    HStack {
                        Text(pair.title)
                        Spacer()
                        statusView(pair)
                    }
                }
                if !model.ready {
                    HStack {
                        Button("빠진 기본팩 모두 받기") { model.install(model.missing) }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.busy || model.missing.isEmpty)
                        Button("상태 다시 확인") { Task { await model.recheck() } }
                            .disabled(model.busy)
                        if model.busy {
                            ProgressView().controlSize(.small)
                            Button("중지") { model.stop() }
                        }
                    }
                }
                if !model.message.isEmpty {
                    Text(model.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text("번역 언어팩")
            }

            Section {
                HStack {
                    Picker("", selection: $packSource) {
                        ForEach(AppLanguage.allCases) { Text($0.displayNameKorean).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary)
                    Picker("", selection: $packTarget) {
                        ForEach(AppLanguage.allCases) { Text($0.displayNameKorean).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 130)
                    Button("받기") { model.add(source: packSource, target: packTarget) }
                        .disabled(model.busy)
                }
            } header: {
                Text("다른 언어")
            }

            if isPresented {
                Button("닫기") { dismiss() }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 480)
        .task { await model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.activated() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            Task { await model.activated() }
        }
        .translationTask(model.configuration) { session in
            let attempt = await model.attempt
            var failure: String?
            do {
                try await session.prepareTranslation()
            } catch {
                failure = error.localizedDescription
            }
            await model.finish(attempt, failure: failure)
        }
    }

    @ViewBuilder
    private func statusView(_ pair: LanguagePackModel.Pair) -> some View {
        switch model.statuses[pair.id] {
        case .installed?:
            Label("설치됨", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .supported?:
            Button("받기") { model.install([pair]) }.disabled(model.busy)
        case .unsupported?:
            Text("지원 안 함").foregroundStyle(.secondary)
        default:
            Text("확인 중").foregroundStyle(.secondary)
        }
    }
}
