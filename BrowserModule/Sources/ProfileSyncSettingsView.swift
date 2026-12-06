import SwiftUI

/// 브라우저 설정의 '하나 계정 동기화'.
struct ProfileSyncSettingsSection: View {
    let appModel: AppModel
    @ObservedObject var coordinator: ProfileSyncCoordinator
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared
    @State private var replacement: (account: String, name: String)?
    @State private var working = false

    var body: some View {
        if playgroundStore.isConnected {
            GroupBox("하나 계정 동기화") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("이 Mac에서 하나 계정 동기화", isOn: Binding(
                    get: { coordinator.isEnabled },
                    set: { on in
                        if on { connect() } else { coordinator.disable() }
                    }))
                    .toggleStyle(.switch)
                    .disabled(working)

                Text(coordinator.status.message)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("동기화 상태: \(coordinator.status.message)")
                if coordinator.isEnabled, !coordinator.accountName.isEmpty, coordinator.status != .signedOut {
                    Text("하나 계정: \(coordinator.accountName)").font(.caption).foregroundStyle(.secondary)
                }
                if coordinator.heldCount > 0 {
                    Text("비밀값이 들어 있어 보이는 등 보내지 않는 항목 \(coordinator.heldCount)개는 이 Mac에만 둡니다.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    if coordinator.isEnabled {
                        Button("지금 맞추기") { Task { await coordinator.sync() } }
                            .disabled(coordinator.status == .syncing)
                    }
                    if coordinator.status == .otherAccount {
                        Button("지금 계정으로 바꾸기…") { connect() }.disabled(working)
                    }
                    if coordinator.status == .recordDamaged {
                        Button("기록 보관 후 다시 맞추기") { Task { await coordinator.repairRecord() } }
                    }
                    Button("하나 로그인 열기") { openHana() }
                }

                Text("방문 기록은 이 Mac에만 저장됩니다.")
                    .font(.caption.bold())
                Text("맞추는 설정: 즐겨찾기와 순서, 시작 화면, 주소창·검색·길찾기, AI 서비스와 호출 단축키, 광고·쇼츠·사이드바, 서버현황, 입력 도우미·트랙패드·앱별 언어·개인 사전, 라운지 시세와 화면 배치, 아이콘·클립보드 모양, Apple Intelligence 설정입니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("비밀번호·로그인 세션·키체인 값, 사이트별 연결 허용, 앱 권한, 방문 기록·열린 탭, 폴더 경로와 창 크기는 이 Mac에만 둡니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
        .alert("이 Mac을 ‘\(replacement?.name ?? "")’ 계정 설정으로 바꿀까요?",
               isPresented: Binding(get: { replacement != nil }, set: { if !$0 { replacement = nil } })) {
            Button("바꾸기") {
                guard let target = replacement else { return }
                replacement = nil
                working = true
                Task {
                    _ = await coordinator.replaceLocal(with: target.account)
                    working = false
                }
            }
            Button("취소", role: .cancel) { replacement = nil }
        } message: {
            Text("지금 이 Mac의 즐겨찾기와 설정은 이 계정에 올리지 않고 이 Mac에 따로 보관합니다. 화면의 설정은 이 계정의 것으로 바뀝니다. 방문 기록과 열린 탭은 바뀌지 않습니다.")
        }
        }
    }

    private func connect() {
        working = true
        Task {
            if case .needsReplace(let account, let name) = await coordinator.enable() {
                replacement = (account, name.isEmpty ? "지금 로그인한" : name)
            }
            working = false
        }
    }

    private func openHana() {
        UnifiedNavigationModel.shared.navigateTo(destination: .browser, appModel: appModel, selectTool: { _ in }, clearTool: {})
        appModel.temporaryShowHanaPanel = true
        appModel.setAIPanelOpen(true)
    }
}
