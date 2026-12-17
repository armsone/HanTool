import SwiftUI
import HTTThemeCore
import HTTCCMB
import HTTHTDCore

/// HTT 설정 창 내의 '서버 현황' 설정 화면.
/// - CCMB 원본 대시보드(팝업, 그래프, 카드, 옵션)를 재그리지 않고 모듈 런타임의 `showDashboard()`를 통해 원본 그대로 엽니다.
/// - 기능 활성화 토글, 메뉴 막대 요약 표시 토글, 데이터 소스 선택(놀이터 서버 / 이 Mac), SSH 대상 서버 설정(초안 및 적용)을 제공합니다.
public struct CCMBSettingsView: View {
    @ObservedObject private var integration = CCMBIntegration.shared
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var showCustomNASAdvanced = false

    public init() {}

    private var palette: HTTThemePalette {
        appearance.palette(for: systemColorScheme)
    }

    private var targetValidation: CCMBIntegration.TargetValidationResult {
        CCMBIntegration.validateTarget(integration.targetDraft)
    }

    private var isApplyDisabled: Bool {
        !targetValidation.isValid || integration.targetDraft == integration.serverTarget
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                targetAndAuthCard
                monitoringAndDisplayCard
                lifecycleProtectionNote
            }
            .padding(20)
        }
        .background(palette.bg)
    }

    // MARK: - 1. 대상 및 연결·인증 그룹 (Target & Authentication)

    private var targetAndAuthCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                HTTIconView(id: "device_files", size: 18)
                Text("수집 대상 및 서버 연결")
                    .font(.subheadline.bold())
                    .foregroundStyle(palette.text)
                Spacer()
            }

            Group {
                VStack(alignment: .leading, spacing: 8) {
                    Text("데이터 소스")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.muted)

                    Picker("데이터 소스", selection: Binding(
                        get: { integration.dataSource },
                        set: { integration.setDataSource($0) }
                    )) {
                        Text("놀이터 서버").tag(CCMBIntegration.sourceNAS)
                        Text("이 Mac (로컬 수집)").tag(CCMBIntegration.sourceLocalMac)
                    }
                    .pickerStyle(.segmented)

                    Text(integration.dataSource == CCMBIntegration.sourceNAS
                         ? "놀이터 서버의 웹 연결을 통해 AI 사용량과 작업 상태를 수집합니다."
                         : "이 Mac에서 사용 중인 AI 도구의 상태를 직접 확인합니다. Gemini·Grok은 별도 도구를 설치하지 않아도 앱 안 제공사 화면에서 볼 수 있습니다.")
                        .font(.caption2)
                        .foregroundStyle(palette.muted)
                }
            }

            if integration.dataSource == CCMBIntegration.sourceNAS && !integration.isNASAvailable {
                VStack(alignment: .leading, spacing: 6) {
                    Text("놀이터 연결 대기 중입니다. 앱 설정의 ‘놀이터’에서 로그인하면 수집을 시작하며, 이 Mac에서는 자동으로 수집하지 않습니다.")
                        .font(.caption2)
                        .foregroundStyle(palette.muted)
                    Button("놀이터 설정 열기") {
                        HTDHostExport.shared.openPlaygroundSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // 별도 NAS 지정은 놀이터 로그인과 무관하게 쓸 수 있다.
            if integration.dataSource == CCMBIntegration.sourceNAS {
                Divider()

                if playgroundStore.isConnected && !integration.hasCustomTarget {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.httSuccess)
                        Text("Hanstree-AI 놀이터 연결됨 · 기존 놀이터 수집 대상을 바로 사용합니다.")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.httSuccess)
                    }
                }

                DisclosureGroup("고급 설정: 사용자 지정 NAS 주소", isExpanded: $showCustomNASAdvanced) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("놀이터와는 별개인 NAS 주소를 직접 지정할 때만 사용합니다. 놀이터 로그인은 앱 설정에서 합니다.")
                            .font(.caption2)
                            .foregroundStyle(palette.muted)

                        HStack(spacing: 8) {
                            TextField("https://nas.example.com:8443", text: $integration.targetDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.body)

                            Button("적용") {
                                integration.applyTargetDraft()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(isApplyDisabled)
                        }

                        HStack(spacing: 8) {
                            Button("연결 확인") {
                                integration.checkConnection()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!targetValidation.isValid)

                            Button("NAS 로그인") {
                                integration.openLoginWindow()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!targetValidation.isValid)

                            Spacer()
                        }

                        connectionStatusView

                        if case .invalid(let message) = targetValidation {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.httDanger)
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.httDanger)
                            }
                        } else if integration.targetDraft != integration.serverTarget {
                            Text("수정된 주소가 아직 적용되지 않았습니다. '적용' 버튼을 눌러주세요.")
                                .font(.caption2)
                                .foregroundStyle(.httWarn)
                        } else if !integration.serverTarget.isEmpty {
                            Text("현재 적용된 사용자 지정 주소: \(integration.serverTarget)")
                                .font(.caption2)
                                .foregroundStyle(palette.muted)
                        }
                    }
                    .padding(.top, 6)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.muted)
                .onAppear {
                    if integration.hasCustomTarget {
                        showCustomNASAdvanced = true
                    }
                }
            }
        }
        .padding(16)
        .background(palette.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - 2. 모니터링 및 화면 표시 그룹 (Monitoring & Display)

    private var monitoringAndDisplayCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "gauge.with.dots.needle.bottom.50percent")
                    .font(.system(size: 16))
                    .foregroundStyle(palette.accent)
                Text("모니터링 및 표시 제어")
                    .font(.subheadline.bold())
                    .foregroundStyle(palette.text)
                Spacer()
            }

            // 통합 상태 및 대시보드 진입 뷰
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: integration.isEnabled ? "server.rack" : "pause.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(integration.isEnabled ? palette.accent : palette.muted)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(integration.statusSummary)
                            .font(.subheadline.bold())
                        if integration.isEnabled {
                            Text(integration.isRunning ? "동작 중" : "일시 정지")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background((integration.isRunning ? HTTStyle(.success) : HTTStyle(.warn)).opacity(0.15))
                                .foregroundStyle(integration.isRunning ? HTTStyle(.success) : HTTStyle(.warn))
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    Text(integration.statusDescription)
                        .font(.caption2)
                        .foregroundStyle(palette.muted)
                }

                Spacer()

                Button {
                    integration.showDashboard()
                } label: {
                    Label("대시보드 패널 열기", systemImage: "macwindow.on.rectangle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!integration.isEnabled)
                .help("서버 현황 모니터링 창을 엽니다. 메뉴 막대 아이콘이 숨겨져 있어도 열 수 있습니다.")
            }
            .padding(12)
            .background(palette.bg.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: Binding(
                    get: { integration.isEnabled },
                    set: { integration.setEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("서버 현황 모니터링 켜기")
                            .font(.body.weight(.medium))
                        Text("백그라운드에서 주기적으로 서버 상태를 수집합니다. 끄면 모든 수집 및 관련 창이 종료됩니다.")
                            .font(.caption2)
                            .foregroundStyle(palette.muted)
                    }
                }
                .toggleStyle(.checkbox)

                Divider()

                Toggle(isOn: Binding(
                    get: { integration.showMenuBar },
                    set: { integration.setShowMenuBar($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("메뉴 막대에 상태 아이콘 표시")
                            .font(.body.weight(.medium))
                        Text("macOS 메뉴 막대에 AI 사용량·남은 한도 요약 아이콘을 표시합니다. 끄더라도 모니터링은 유지되며 위 버튼으로 대시보드를 열 수 있습니다.")
                            .font(.caption2)
                            .foregroundStyle(palette.muted)
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
        .padding(16)
        .background(palette.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder
    private var connectionStatusView: some View {
        switch integration.connectionState {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("놀이터 서버 연결 확인 중...")
                    .font(.caption)
                    .foregroundStyle(palette.muted)
            }
        case .connected(let authenticated, let role):
            HStack(spacing: 6) {
                Image(systemName: authenticated ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(authenticated ? HTTStyle(.success) : HTTStyle(.warn))
                if authenticated {
                    let roleSuffix = role.map { " (역할: \($0))" } ?? ""
                    Text("연결 성공 · 로그인 완료\(roleSuffix)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.httSuccess)
                } else {
                    Text("연결 성공 · 로그인이 필요합니다. 'NAS 로그인' 버튼을 눌러 로그인해 주세요.")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.httWarn)
                }
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.httDanger)
                Text("연결 실패: \(message)")
                    .font(.caption)
                    .foregroundStyle(.httDanger)
            }
        }
    }

    // MARK: - 수명주기 보호 안내

    private var lifecycleProtectionNote: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "shield.lefthalf.filled")
                .font(.title3)
                .foregroundStyle(palette.muted)
            VStack(alignment: .leading, spacing: 4) {
                Text("서버 현황 창 동작 안내")
                    .font(.subheadline.weight(.medium))
                Text("서버 현황 창의 종료·다시 시작은 이 기능만 제어하며, 한툴 앱과 플래너 작업은 중단 없이 계속 실행됩니다.")
                    .font(.caption)
                    .foregroundStyle(palette.muted)
            }
            Spacer()
        }
        .padding(14)
        .background(palette.card.opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

/// 서버 현황 화면 내부의 접이식 '연결 및 표시 옵션' 패널.
/// 중첩 스크롤과 중복 대시보드/안내 블록 없이 핵심 연결·모니터링·메뉴막대 제어만 제공한다.
public struct CCMBInlineOptionsView: View {
    @ObservedObject private var integration = CCMBIntegration.shared
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared
    @ObservedObject private var appearance = HTTAppearanceStore.shared
    @Environment(\.colorScheme) private var systemColorScheme
    @State private var showCustomNASAdvanced = false

    public init() {}

    private var palette: HTTThemePalette {
        appearance.palette(for: systemColorScheme)
    }

    private var targetValidation: CCMBIntegration.TargetValidationResult {
        CCMBIntegration.validateTarget(integration.targetDraft)
    }

    private var isApplyDisabled: Bool {
        !targetValidation.isValid || integration.targetDraft == integration.serverTarget
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Group {
                VStack(alignment: .leading, spacing: 8) {
                    Text("데이터 소스")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.muted)

                    Picker("데이터 소스", selection: Binding(
                        get: { integration.dataSource },
                        set: { integration.setDataSource($0) }
                    )) {
                        Text("놀이터 서버").tag(CCMBIntegration.sourceNAS)
                        Text("이 Mac (로컬 수집)").tag(CCMBIntegration.sourceLocalMac)
                    }
                    .pickerStyle(.segmented)
                }
            }

            if integration.dataSource == CCMBIntegration.sourceNAS && !integration.isNASAvailable {
                VStack(alignment: .leading, spacing: 6) {
                    Text("놀이터 연결 대기 중입니다. 앱 설정의 ‘놀이터’에서 로그인하면 수집을 시작하며, 이 Mac에서는 자동으로 수집하지 않습니다.")
                        .font(.caption2)
                        .foregroundStyle(palette.muted)
                    Button("놀이터 설정 열기") {
                        HTDHostExport.shared.openPlaygroundSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // 별도 NAS 지정은 놀이터 로그인과 무관하게 쓸 수 있다.
            if integration.dataSource == CCMBIntegration.sourceNAS {
                Divider()

                if playgroundStore.isConnected && !integration.hasCustomTarget {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.httSuccess)
                        Text("Hanstree-AI 놀이터 연결됨 · 기존 놀이터 수집 대상을 바로 사용합니다.")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.httSuccess)
                    }
                }

                DisclosureGroup("고급 설정: 사용자 지정 NAS 주소", isExpanded: $showCustomNASAdvanced) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("놀이터와는 별개인 NAS 주소를 직접 지정할 때만 사용합니다. 놀이터 로그인은 앱 설정에서 합니다.")
                            .font(.caption2)
                            .foregroundStyle(palette.muted)

                        HStack(spacing: 8) {
                            TextField("https://nas.example.com:8443", text: $integration.targetDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.body)

                            Button("적용") {
                                integration.applyTargetDraft()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(isApplyDisabled)

                            Button("연결 확인") {
                                integration.checkConnection()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                            .disabled(!targetValidation.isValid)

                            Button("NAS 로그인") {
                                integration.openLoginWindow()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(!targetValidation.isValid)
                        }

                        if case .invalid(let message) = targetValidation {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.httDanger)
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(.httDanger)
                            }
                        } else if integration.targetDraft != integration.serverTarget {
                            Text("수정된 주소가 아직 적용되지 않았습니다. '적용' 버튼을 눌러주세요.")
                                .font(.caption2)
                                .foregroundStyle(.httWarn)
                        } else if !integration.serverTarget.isEmpty {
                            Text("현재 적용된 사용자 지정 주소: \(integration.serverTarget)")
                                .font(.caption2)
                                .foregroundStyle(palette.muted)
                        }

                        inlineConnectionStatusView
                    }
                    .padding(.top, 6)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.muted)
                .onAppear {
                    if integration.hasCustomTarget {
                        showCustomNASAdvanced = true
                    }
                }
            }

            Divider()

            HStack(spacing: 16) {
                Toggle("서버 현황 모니터링 켜기", isOn: Binding(
                    get: { integration.isEnabled },
                    set: { integration.setEnabled($0) }
                ))
                .toggleStyle(.checkbox)

                Toggle("메뉴 막대에 상태 아이콘 표시", isOn: Binding(
                    get: { integration.showMenuBar },
                    set: { integration.setShowMenuBar($0) }
                ))
                .toggleStyle(.checkbox)

                Spacer(minLength: 8)

                if integration.dataSource != CCMBIntegration.sourceNAS {
                    Button {
                        integration.restartRuntime()
                    } label: {
                        Label("상태 새로고침", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(!integration.isEnabled)
                }

                Button {
                    integration.showDashboard()
                } label: {
                    Label("대시보드 패널", systemImage: "macwindow.on.rectangle")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(!integration.isEnabled)
            }
        }
    }

    @ViewBuilder
    private var inlineConnectionStatusView: some View {
        switch integration.connectionState {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("놀이터 서버 연결 확인 중...")
                    .font(.caption)
                    .foregroundStyle(palette.muted)
            }
        case .connected(let authenticated, let role):
            HStack(spacing: 6) {
                Image(systemName: authenticated ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(authenticated ? HTTStyle(.success) : HTTStyle(.warn))
                if authenticated {
                    let roleSuffix = role.map { " (역할: \($0))" } ?? ""
                    Text("연결 성공 · 로그인 완료\(roleSuffix)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.httSuccess)
                } else {
                    Text("연결 성공 · 로그인이 필요합니다. 'NAS 로그인' 버튼을 눌러 로그인해 주세요.")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.httWarn)
                }
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.httDanger)
                Text("연결 실패: \(message)")
                    .font(.caption)
                    .foregroundStyle(.httDanger)
            }
        }
    }
}
