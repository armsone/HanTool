import SwiftUI
import HTTThemeCore
import AppKit
import WebKit

/// 앱 설정의 ‘AI 서비스’ 카드: 서비스별 로그인 상태·열기·비서 사용·기본 선택을 한 줄로 모은다.
/// 새 Mac 사용자가 놀이터·하나와 각 AI 서비스의 로그인 상태를 보고, 기존 로그인 창과 비서 설정으로 바로 갈 수 있게 한다.
/// 인증 로직·저장소는 새로 만들지 않고 AILoginStatusStore, AIServiceStore, 기존 로그인 창을 그대로 재사용한다.
/// 놀이터(하나) 로그인은 기존대로 앱 설정의 ‘놀이터 연결’ 카드에서만 시작한다.
public struct LoginCenterView: View {
    @ObservedObject var appModel: AppModel
    @ObservedObject private var aiStore: AIServiceStore
    @ObservedObject private var loginStatusStore = AILoginStatusStore.shared
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared
    @Environment(\.bkPalette) private var palette
    @State private var didProbe = false

    public init(appModel: AppModel) {
        self.appModel = appModel
        self.aiStore = appModel.aiServices
    }

    private var hanaService: AIService? { aiStore.allServices.first { $0.isHana } }
    private var webServices: [AIService] { aiStore.allServices.filter { !$0.isHana } }

    private var hasLoggedInWebService: Bool {
        webServices.contains { loginStatusStore.status(for: $0.id) == .loggedIn }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Label("AI 서비스", systemImage: "person.crop.circle.badge.checkmark")
                    .font(.headline)
                Spacer(minLength: 0)
                Button("전체 상태 확인") {
                    for service in webServices {
                        loginStatusStore.checkStatus(for: service, store: appModel.store(for: service))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("각 AI 서비스의 웹 세션 로그인 상태를 직접 확인합니다. 확인하기 전에는 ‘확인 안 됨’으로 표시됩니다.")
            }

            VStack(alignment: .leading, spacing: 10) {
                ForEach(visibleServices) { service in
                    serviceRow(service)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.cardColor))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderColor, lineWidth: 1))
        }
        .background(
            // 800x680 웹뷰는 실제 렌더링을 유지하되, 레이아웃 1x1 + 클리핑으로 바깥 카드를 가리지 않게 한다.
            Color.clear
                .frame(width: 1, height: 1)
                .overlay(
                    AILoginProbeSurfaceView()
                        .frame(width: 800, height: 680)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true),
                    alignment: .topLeading
                )
                .clipped()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        )
        .task {
            // 놀이터 연결 여부만 가볍게 확인한다. AI 서비스 웹 세션은 사용자가 ‘전체 상태 확인’을 눌렀을 때만 확인한다.
            guard !didProbe else { return }
            didProbe = true
            await playgroundStore.refreshEligibility()
        }
    }

    private var visibleServices: [AIService] {
        aiStore.allServices.filter { playgroundStore.isConnected || !$0.isHana }
    }

    // MARK: - 서비스 한 줄: 이름 · 상태 · 버튼 · 사용 · 기본

    private func serviceRow(_ service: AIService) -> some View {
        let status: AILoginStatus = service.isHana ? .loggedIn : loginStatusStore.status(for: service.id)
        let serviceStore = service.isHana ? nil : appModel.store(for: service)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                nameAndStatus(service, status: status)
                actionButtons(service, status: status, store: serviceStore)
                useToggle(service)
                defaultControl(service)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) {
                nameAndStatus(service, status: status)
                HStack(spacing: 10) {
                    actionButtons(service, status: status, store: serviceStore)
                    useToggle(service)
                    defaultControl(service)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func nameAndStatus(_ service: AIService, status: AILoginStatus) -> some View {
        HStack(spacing: 10) {
            Text(service.name)
                .font(.subheadline.weight(.semibold))
                .frame(width: 90, alignment: .leading)
            LoginStatusBadge(status: status, font: .caption.weight(.medium))
                .frame(width: 92, alignment: .leading)
        }
    }

    /// 하나는 앱 설정 위쪽 ‘놀이터·하나’ 카드에서 다루므로 버튼이 없다. 웹 서비스는 상태에 맞는 짧은 문구를 쓴다.
    private func actionButtons(_ service: AIService, status: AILoginStatus, store: WKWebsiteDataStore?) -> some View {
        HStack(spacing: 8) {
            if let store {
                Button(status == .notLoggedIn ? "로그인" : "열기") {
                    loginStatusStore.openLoginWindow(for: service, store: store)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("AI 대화창과 같은 전용 웹 세션 창에서 \(service.name) 공식 사이트를 엽니다.")
                Button("확인") {
                    loginStatusStore.checkStatus(for: service, store: store)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(status == .checking)
                .help("\(service.name) 로그인 상태를 다시 확인합니다.")
            }
        }
        .frame(width: 112, alignment: .leading)
    }

    private func useToggle(_ service: AIService) -> some View {
        Toggle("사용", isOn: Binding(
            get: { aiStore.isServiceEnabled(id: service.id) },
            set: { aiStore.setServiceEnabled(id: service.id, enabled: $0) }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .font(.caption)
        .help("비서 빠른 선택 메뉴에 표시합니다. 로그인 여부와는 무관한 표시 설정입니다.")
    }

    private func defaultControl(_ service: AIService) -> some View {
        let isSelected = service.id == aiStore.selectedServiceID
        let hasAnyEnabled = !aiStore.enabledServices.isEmpty
        return Group {
            if isSelected && hasAnyEnabled {
                Text("현재 기본")
                    .font(.caption.weight(.medium))
                    .foregroundColor(palette.accentColor)
            } else {
                Button("기본으로") {
                    aiStore.selectService(id: service.id)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("비서의 기본 AI로 선택합니다.")
            }
        }
        .frame(width: 72, alignment: .leading)
    }
}

/// 로그인 상태를 색 아이콘과 글자로 함께 보여 준다. 확인한 근거가 있는 상태만 ‘로그인됨’으로 표시한다.
public struct LoginStatusBadge: View {
    public let status: AILoginStatus
    public var font: Font = .caption.weight(.medium)

    public init(status: AILoginStatus, font: Font = .caption.weight(.medium)) {
        self.status = status
        self.font = font
    }

    private var text: String {
        status == .notLoggedIn ? "로그인 필요" : status.label
    }

    public var body: some View {
        HStack(spacing: 4) {
            switch status {
            case .checking:
                ProgressView().controlSize(.mini)
            case .loggedIn, .connected:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.httSuccess)
            case .notLoggedIn:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.httWarn)
            case .unknown:
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
            }
            Group {
                switch status {
                case .loggedIn, .connected:
                    Text(text).foregroundStyle(.httSuccess)
                case .notLoggedIn:
                    Text(text).foregroundStyle(.httWarn)
                default:
                    Text(text).foregroundStyle(.secondary)
                }
            }
            .font(font)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
