import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 브라우저 설정의 '하나 계정 자동 동기화'.
struct ProfileSyncSettingsSection: View {
    let appModel: AppModel
    @ObservedObject var coordinator: ProfileSyncCoordinator
    @ObservedObject private var playgroundStore = HanstreePlaygroundStore.shared
    @State private var replacement: (account: String, name: String)?
    @State private var working = false

    var body: some View {
        if playgroundStore.isConnected {
            GroupBox("하나 계정 자동 동기화") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("이 Mac에서 하나 계정 자동 동기화", isOn: Binding(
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
                        Text("하나 계정: \(coordinator.accountName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if coordinator.heldCount > 0 {
                        Text("비밀값이 들어 있어 보이거나 서버가 아직 받지 않는 값 등 보내지 않는 항목 \(coordinator.heldCount)개는 이 Mac에만 둡니다."
                             + (coordinator.heldSettingNames.isEmpty ? "" : " 설정: \(coordinator.heldSettingNames.joined(separator: ", "))"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: 8) {
                        if coordinator.isEnabled {
                            Button("지금 맞추기") {
                                coordinator.siteCustomization?.markDue()
                                Task { await coordinator.sync() }
                            }
                            .disabled(coordinator.status == .syncing || working)

                            Button("동기화 일시정지") {
                                coordinator.disable()
                            }
                            .disabled(working)
                        } else if coordinator.status != .otherAccount && coordinator.status != .signedOut {
                            Button("자동 동기화 다시 켜기") { connect() }
                                .disabled(working)
                        }

                        if coordinator.status == .otherAccount {
                            Button("지금 계정으로 바꾸기…") { connect() }.disabled(working)
                        }
                        if coordinator.status == .recordDamaged {
                            Button("기록 보관 후 다시 맞추기") { Task { await coordinator.repairRecord() } }
                        }
                        // 로그인은 앱 설정의 놀이터에서만 시작한다. 로그아웃으로 확인될 때만 그곳으로 안내한다.
                        if coordinator.status == .signedOut {
                            Button("놀이터 설정 열기") { HTDHostExport.shared.openPlaygroundSettings() }
                        }
                    }

                    Text("하나 계정에 로그인하면 별도 공유 폴더나 Apple 계정, 추가 암호 없이 브라우저 설정·즐겨찾기·저장된 사이트 로그인 정보·사이트별 설정(광고 가림 규칙·주소창 앱 별명)이 자동으로 동기화되고 합쳐집니다. 언제든 일시정지할 수 있으며 멈춰도 이 Mac에 저장된 정보는 그대로 유지됩니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("방문 기록은 이 Mac에만 저장됩니다.")
                        .font(.caption.bold())
                    Text("맞추는 설정: 즐겨찾기와 순서, 시작 화면, 주소창·검색·길찾기, AI 서비스와 호출 단축키, 광고·쇼츠·사이드바, 서버현황, 입력 도우미·트랙패드·앱별 언어·개인 사전, 라운지 시세와 화면 배치, 아이콘·클립보드 모양, Apple Intelligence 설정입니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("방문 기록·열린 탭·쿠키·로그인 세션·사이트별 연결 허용·앱 권한·자동 로그인 설정·폴더 경로·창 크기는 이 Mac에만 둡니다. 예전에 쓰던 암호화 공유 폴더 자료는 건드리거나 지우지 않습니다.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()

                    SiteCredentialSyncStatusSection(
                        coordinator: coordinator,
                        credentialSync: coordinator.credentialSync,
                        working: working
                    )
                    if let siteCustomization = coordinator.siteCustomization {
                        Divider()
                        SiteCustomizationSyncSection(
                            coordinator: coordinator,
                            siteCustomization: siteCustomization,
                            working: working
                        )
                    }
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
                Text("지금 이 Mac의 즐겨찾기와 설정은 이 계정에 올리지 않고 이 Mac에 따로 보관합니다. 기존에 저장된 사이트 로그인 정보와 사이트별 규칙도 지우지 않고 이 Mac에만 남겨 두며 새 계정에 올리지 않습니다. 방문 기록과 열린 탭은 바뀌지 않습니다.")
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
}

private struct SiteCredentialSyncStatusSection: View {
    @ObservedObject var coordinator: ProfileSyncCoordinator
    @ObservedObject var credentialSync: SiteCredentialSyncCoordinator
    let working: Bool

    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("저장된 사이트 아이디·비밀번호")
                .font(.subheadline.weight(.medium))

            Text(credentialSync.status.message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("아이디·비밀번호 동기화 상태: \(credentialSync.status.message)")

            if credentialSync.hasConfirmedOwner && credentialSync.isInFirstUploadGrace {
                HStack(spacing: 8) {
                    Button("지금 맞추기") {
                        busy = true
                        Task {
                            await coordinator.approveFirstCredentialUpload()
                            busy = false
                        }
                    }
                    .disabled(working || busy)
                    Button("사이트 계정 동기화 일시정지") {
                        coordinator.pauseCredentialSync()
                    }
                    .disabled(working || busy)
                }
            } else if credentialSync.needsPauseSaveRetry {
                Button("일시정지 다시 저장") {
                    credentialSync.retryPauseSave()
                }
                .disabled(working || busy)
            } else if credentialSync.hasConfirmedOwner && credentialSync.isPausedForCurrentOwner {
                Button("사이트 계정 동기화 다시 켜기") {
                    busy = true
                    Task {
                        await coordinator.approveFirstCredentialUpload()
                        busy = false
                    }
                }
                .disabled(working || busy)
            } else if credentialSync.credentialsEnabled && coordinator.isEnabled {
                Button("사이트 계정 동기화 일시정지") {
                    coordinator.pauseCredentialSync()
                }
                .controlSize(.small)
                .disabled(working || busy)
            }

            Text("하나 계정에 로그인하면 별도 설정 없이 자동으로 맞춥니다. 앱에 직접 저장한 사이트 아이디·비밀번호만 계정별로 보호되는 서버 암호화 키를 이용해 AES-GCM으로 암호화해 맞춥니다. 로그인 세션·쿠키·자동 로그인 설정은 맞추지 않으며, 일시정지해도 이 Mac의 저장 항목은 그대로 유지됩니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 사이트별 맞춤 설정(광고 가림 규칙)과 주소창 앱 별명 자동 동기화.
private struct SiteCustomizationSyncSection: View {
    @ObservedObject var coordinator: ProfileSyncCoordinator
    @ObservedObject var siteCustomization: SiteCustomizationSync
    let working: Bool

    @State private var offerError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("사이트별 설정(광고 가림 규칙)과 주소창 앱 별명")
                .font(.subheadline.weight(.medium))

            Text(siteCustomization.status.message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("사이트별 설정 동기화 상태: \(siteCustomization.status.message)")

            if siteCustomization.deferredCount > 0 {
                Text("한도(사이트·페이지 200개, 각 30개 규칙) 때문에 \(siteCustomization.deferredCount)개 항목은 이번에 적용하지 않았습니다. 지우지 않고 다음에 다시 시도합니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if siteCustomization.ignoredCount > 0 {
                Text("형식이 맞지 않는 공유 항목 \(siteCustomization.ignoredCount)개는 적용하지 않았습니다(지우지 않음).")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if siteCustomization.isActive && !siteCustomization.appOffers.isEmpty {
                Text("다른 Mac에서 온 앱 별명")
                    .font(.caption.weight(.medium))
                Text("이 Mac에서 앱을 직접 골라야 추가됩니다. 고르기 전에는 아무 앱도 열거나 등록하지 않습니다.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(siteCustomization.appOffers) { offer in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(offer.alias).font(.caption.weight(.medium))
                            Text(offer.bundleIdentifier.isEmpty ? offer.displayName : "\(offer.displayName) · \(offer.bundleIdentifier)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        Button("앱 골라 추가…") { accept(offer) }
                            .disabled(working)
                        Button("닫기") { siteCustomization.dismissAppOffer(offer.id) }
                            .disabled(working)
                    }
                }
                if let offerError {
                    Text(offerError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("맞추는 것: 광고 가림 편집기로 만든 페이지별·사이트별 규칙, 주소창 앱 별명(별명·앱 이름·번들 ID, 같은 앱이 설치된 Mac 에는 자동 추가), 폴더 바로가기(홈 폴더 기준 경로). 페이지 주소 원문, 앱 경로, 입력 단계가 있는 앱 단축은 보내지 않습니다.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func accept(_ offer: SiteCustomizationAppOffer) {
        offerError = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.treatsFilePackagesAsDirectories = false
        panel.prompt = "추가"
        panel.message = "‘\(offer.alias)’ 별명으로 열 앱을 고르세요. 다른 Mac의 앱: \(offer.displayName)"
        if let suggested = SiteCustomizationSync.suggestedAppURL(for: offer) {
            panel.directoryURL = suggested.deletingLastPathComponent()
        } else {
            panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        offerError = siteCustomization.acceptAppOffer(offer.id, appURL: url)
    }
}
