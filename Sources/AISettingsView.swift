import SwiftUI
import HTTThemeCore
import ServiceManagement
import HTTHTDCore

// 앱 설정: AISettingsView를 scope별로 재사용한다.
// .browser: 네트워크 속도 표시 위치 + 브라우저 호출 단축키 (doubletap)
// .translation: Mail 연동 + 현재 페이지 외부 번역 전송 동의 + 외부 AI 옵션(계정/동의/세션/진단)
// .macManagement: 로그인 시 자동 시작 + 잠자기 해제 시 실행

public enum AISettingsScope: Hashable, Sendable {
    case browser
    case translation
    case macManagement
}

struct AISettingsView: View {
    var scope: AISettingsScope = .browser
    var isEmbedded: Bool = false

    @State private var accounts = AIBIAccounts.shared
    @State private var webConsents = WebTranslatorConsentStore.shared
    @State private var webConsentRequest: WebTranslator?
    /// 현재 페이지 1회성 번역(Google·DeepL) 동의를 묻는 중인 서비스. 서비스마다 따로 묻고 따로 기억한다.
    @State private var pageConsentRequest: WebTranslator?
    @ObservedObject private var diagnostics = AIBIDiagnosticsStore.shared
    @ObservedObject private var networkRateDisplay = NetworkRateDisplayStore.shared
    @State private var mailButtonEnabled = MailToolbarButton.shared.isEnabled
    @State private var confirmClear = false
    @State private var loginItem = LoginItemManager()
    @State private var loginEnabled = false
    @State private var loginStatus = ""
    @State private var loginNeedsApproval = false
    @State private var wakeManager = WakeLaunchManager()
    @State private var wakeEnabled = true
    @State private var wakeStatus = ""
    @State private var wakeNeedsApproval = false
    @ObservedObject private var doubleTapShortcut = BrowserDoubleTapShortcut.shared

    var body: some View {
        Group {
            if scope == .browser && isEmbedded {
                embeddedBrowserBody
            } else {
                Form {
                    switch scope {
                    case .browser:
                        browserSections
                    case .translation:
                        translationSections
                    case .macManagement:
                        macManagementSections
                    }
                }
                .formStyle(.grouped)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .aibiHiddenSurface()
        .confirmationDialog("외부 AI·웹 번역 로그인을 모두 지울까요?", isPresented: $confirmClear) {
            Button("모두 지우기", role: .destructive) {
                Task { await accounts.clearAllSessions() }
            }
        } message: {
            Text("ChatGPT·Claude·Gemini에 다시 로그인해야 합니다. 지금 진행 중인 외부 AI 번역과 웹 번역(DeepL·Google 번역·Papago)도 모두 취소됩니다.")
        }
        .alert(webConsentRequest.map { "\($0.title) 전송에 동의할까요?" } ?? "",
               isPresented: Binding(get: { webConsentRequest != nil }, set: { if !$0 { webConsentRequest = nil } }),
               presenting: webConsentRequest) { translator in
            Button("동의") { webConsents.grant(translator) }
            Button("취소", role: .cancel) {}
        } message: { translator in
            Text(WebTranslatorConsentStore.message(for: translator))
        }
        .alert(pageConsentRequest.map { "\($0 == .deepl ? "DeepL로" : "Google 번역으로") 현재 페이지를 전송할까요?" } ?? "",
               isPresented: Binding(get: { pageConsentRequest != nil }, set: { if !$0 { pageConsentRequest = nil } }),
               presenting: pageConsentRequest) { translator in
            Button("동의") { webConsents.grant(translator) }
            Button("취소", role: .cancel) {}
        } message: { translator in
            Text(WebTranslatorConsentStore.pageMessage(for: translator))
        }
        .onAppear {
            switch scope {
            case .browser:
                doubleTapShortcut.updateAccessibilityStatus()
            case .translation:
                mailButtonEnabled = MailToolbarButton.shared.isEnabled
                if TranslationBackend.externalOptionsVisible { accounts.refreshAll() }
            case .macManagement:
                refreshLoginStatus()
                refreshWakeStatus()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if scope == .macManagement {
                refreshWakeStatus()
            }
        }
    }

    // MARK: - .browser Sections

    private var embeddedBrowserBody: some View {
        VStack(alignment: .leading, spacing: 16) {
            GroupBox("네트워크 속도") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("네트워크 속도 표시 위치")
                        Spacer()
                        Picker("", selection: $networkRateDisplay.location) {
                            Text("한툴 상단").tag(NetworkRateDisplayLocation.appTop)
                            Text("macOS 메뉴 막대").tag(NetworkRateDisplayLocation.menuBar)
                        }
                        .pickerStyle(.menu)
                        .frame(width: 170)
                    }
                    Text("실시간 네트워크 속도를 한툴 상단 또는 macOS 메뉴 막대에 표시합니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }

            GroupBox("한브라·비서 호출 단축키") {
                VStack(alignment: .leading, spacing: 8) {
                    DoubleTapShortcutRows()
                    Text("기존 단축키(⇧⌃⌥⌘B)는 그대로 쓸 수 있습니다. 한브라와 비서에 각각 Shift 두 번 또는 Command 두 번을 정해 두면, 키를 두 번 누를 때마다 바로 열립니다. 둘 다 같은 키로 정하면 누를 때마다 한브라 주소창과 비서 패널이 번갈아 열리고, 비서 키를 한 번 더 누르면 열린 비서 패널이 닫힙니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var browserSections: some View {
        Section {
            HStack {
                Text("네트워크 속도 표시 위치")
                Spacer()
                Picker("", selection: $networkRateDisplay.location) {
                    Text("한툴 상단").tag(NetworkRateDisplayLocation.appTop)
                    Text("macOS 메뉴 막대").tag(NetworkRateDisplayLocation.menuBar)
                }
                .pickerStyle(.menu)
                .frame(width: 170)
            }
        } header: {
            Text("네트워크 속도")
        } footer: {
            Text("실시간 네트워크 속도를 한툴 상단 또는 macOS 메뉴 막대에 표시합니다.")
        }

        Section {
            DoubleTapShortcutRows()
        } header: {
            Text("한브라·비서 호출 단축키")
        } footer: {
            Text("기존 단축키(⇧⌃⌥⌘B)는 그대로 쓸 수 있습니다. 한브라와 비서에 각각 Shift 두 번 또는 Command 두 번을 정해 두면, 키를 두 번 누를 때마다 바로 열립니다. 둘 다 같은 키로 정하면 누를 때마다 한브라 주소창과 비서 패널이 번갈아 열리고, 비서 키를 한 번 더 누르면 열린 비서 패널이 닫힙니다.")
        }
    }

    // MARK: - .translation Sections

    @ViewBuilder
    private var translationSections: some View {
        Section {
            Toggle("Mail 위에 번역 버튼 표시", isOn: Binding(
                get: { mailButtonEnabled },
                set: { enabled in
                    if enabled { MailToolbarButton.shared.enable() } else { MailToolbarButton.shared.disable() }
                    mailButtonEnabled = MailToolbarButton.shared.isEnabled
                }
            ))
        } header: {
            Text("Mail 연동")
        } footer: {
            Text("Mail에서 선택한 메일을 번역하는 버튼입니다.")
        }

        Section {
            ForEach(WebTranslatorConsentStore.pageTranslators) { translator in
                HStack {
                    Text(translator.title).frame(width: 90, alignment: .leading)
                    Text(webConsents.hasConsent(translator) ? "동의함" : "아직 동의하지 않음")
                        .foregroundStyle(.secondary)
                    Spacer()
                    if webConsents.hasConsent(translator) {
                        Button("동의 철회") { webConsents.revoke(translator) }
                    } else {
                        Button("동의…") { pageConsentRequest = translator }
                    }
                }
            }
        } header: {
            Text("열려 있는 페이지 번역 전송 동의")
        } footer: {
            Text("브라우저 확장의 '구글'·'DeepL' 버튼을 누를 때만 필요하며, 서비스마다 따로 동의하고 언제든 철회할 수 있습니다. 동의하면 보고 있는 페이지의 글자와 이미지에서 이 Mac이 읽은 글자만 고른 서비스의 공식 웹페이지로 보냅니다. 화면 캡처·이미지·페이지 주소는 이 Mac 밖으로 나가지 않습니다. 동의해도 자동 번역이나 다른 외부 AI 설정은 바뀌지 않습니다.")
        }

        if TranslationBackend.externalOptionsVisible {
            Section {
                ForEach(AIProvider.allCases) { provider in
                    HStack {
                        Text(provider.title).frame(width: 80, alignment: .leading)
                        statusLabel(accounts.statuses[provider])
                        Spacer()
                        Button(accounts.statuses[provider] == .authenticated ? "로그인 화면 열기" : "로그인…") {
                            accounts.openLogin(provider)
                        }
                        .disabled(accounts.isClearing)
                    }
                }
                HStack {
                    Spacer()
                    Button("상태 다시 확인") { accounts.refreshAll() }
                        .disabled(accounts.isClearing || accounts.statuses.values.contains(.checking))
                }
            } header: {
                Text("외부 AI 웹 계정")
            } footer: {
                Text("각 서비스에 직접 로그인하며, 비밀번호는 저장하지 않습니다.")
            }

            Section {
                Toggle("AI 브라우저 항상 보기", isOn: $accounts.alwaysShowBrowser)
            } header: {
                Text("표시 방식")
            } footer: {
                Text("켜면 번역 시작부터 브라우저를 표시합니다.")
            }

            Section {
                ForEach(AIProvider.allCases) { provider in
                    HStack {
                        Text(provider.title).frame(width: 80, alignment: .leading)
                        Text(accounts.hasConsent(provider) ? "동의함" : "아직 동의하지 않음")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("동의 철회") { accounts.revokeConsent(provider) }
                            .disabled(!accounts.hasConsent(provider))
                    }
                }
            } header: {
                Text("외부 AI 전송 동의")
            } footer: {
                Text("동의한 AI에 메일·화면의 글자만 전송합니다.")
            }

            Section {
                ForEach(WebTranslator.allCases) { translator in
                    HStack {
                        Text(translator.title).frame(width: 90, alignment: .leading)
                        Text(webConsents.hasConsent(translator) ? "동의함" : "아직 동의하지 않음")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if webConsents.hasConsent(translator) {
                            Button("동의 철회") { webConsents.revoke(translator) }
                        } else {
                            Button("동의…") { webConsentRequest = translator }
                        }
                    }
                }
            } header: {
                Text("웹 번역 전송 동의")
            } footer: {
                Text("선택하고 동의한 번역 서비스에 글자만 전송합니다.")
            }

            Section {
                Button("모든 외부 AI·웹 번역 로그인 지우기…", role: .destructive) { confirmClear = true }
                    .disabled(accounts.isClearing)
            } header: {
                Text("로그인 정보 지우기")
            } footer: {
                Text("ChatGPT·Claude·Gemini와 웹 번역 로그인 정보를 이 앱에서 지우고, 지금 진행 중인 번역도 모두 멈춥니다.")
            }

            Section {
                if let url = diagnostics.exportURL {
                    ShareLink(item: url) { Label("최근 외부 AI 진단 로그 공유…", systemImage: "square.and.arrow.up") }
                } else {
                    Text("아직 기록된 외부 AI 실행이 없습니다.").foregroundStyle(.secondary)
                }
                if let error = diagnostics.storageError {
                    Text(error).foregroundStyle(.httWarn)
                }
            } header: {
                Text("진단")
            } footer: {
                Text("내용을 제외한 최근 10회 실행 정보를 기기에 보관합니다.")
            }
        }
    }

    // MARK: - .macManagement Sections

    @ViewBuilder
    private var macManagementSections: some View {
        Section {
            Toggle("로그인 시 자동 시작", isOn: Binding(
                get: { loginEnabled },
                set: { enabled in
                    loginItem.setEnabled(enabled)
                    refreshLoginStatus()
                }
            ))
            .disabled(!loginItem.isInstalledInApplications)
            if loginNeedsApproval {
                Button("로그인 항목 설정 열기") { loginItem.openSystemSettings() }
            }

            Toggle("잠자기에서 깨어날 때 꺼진 한툴 실행",isOn: Binding(
                get: { wakeEnabled },
                set: { enabled in
                    wakeManager.setEnabled(enabled)
                    refreshWakeStatus()
                }
            ))
            .disabled(!wakeManager.isInstalledInApplications)
            if wakeNeedsApproval {
                Button("로그인 항목 설정 열기") { wakeManager.openSystemSettings() }
            }
        } header: {
            Text("시작")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(loginStatus)
                Text("잠자기에서 깨어났을 때 한툴이 꺼져 있으면 실행합니다. 이미 실행 중인 한툴은 재시작하지 않고 그대로 둡니다. (\(wakeStatus))")
            }
        }
    }

    private func refreshLoginStatus() {
        loginEnabled = loginItem.status == .enabled || loginItem.status == .requiresApproval
        loginNeedsApproval = loginItem.status == .requiresApproval
        loginStatus = loginItem.userFailureReason ?? loginItem.statusDescription
    }

    private func refreshWakeStatus() {
        wakeEnabled = wakeManager.isPreferenceEnabled
        wakeNeedsApproval = wakeManager.status == .requiresApproval
        wakeStatus = wakeManager.lastError ?? wakeManager.statusDescription
    }

    @ViewBuilder
    private func statusLabel(_ status: AIBILoginStatus?) -> some View {
        switch status {
        case .authenticated?:
            Label(AIBILoginStatus.authenticated.label, systemImage: "checkmark.circle.fill").foregroundStyle(.httSuccess)
        case .loginRequired?:
            Label(AIBILoginStatus.loginRequired.label, systemImage: "exclamationmark.circle.fill").foregroundStyle(.httDanger)
        case .checking?:
            HStack(spacing: 4) { ProgressView().controlSize(.mini); Text(AIBILoginStatus.checking.label) }.foregroundStyle(.secondary)
        case .unknown?, nil:
            Label(AIBILoginStatus.unknown.label, systemImage: "questionmark.circle").foregroundStyle(.secondary)
        }
    }
}
