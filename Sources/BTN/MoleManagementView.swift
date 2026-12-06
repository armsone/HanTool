import AppKit
import SwiftUI

private struct MoleActionDescriptor: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let arguments: [String]
    let isMutating: Bool
    let requiresCleanup: Bool
    let permanentRemovalNote: String?
    let supportsDryRun: Bool
}

/// DetailView의 FileCare 아래에 배치되는 Mac 통합 관리(Mole) 패널.
struct MoleManagementView: View {
    let isManagementAllowed: Bool
    let isCleanupAllowed: Bool

    @State private var activeSession: MoleTerminalSession?
    @State private var pendingConfirmationAction: MoleActionDescriptor?
    @State private var copiedNotice: String?

    private let readOnlyActions: [MoleActionDescriptor] = [
        MoleActionDescriptor(
            id: "status",
            title: "시스템 상태",
            subtitle: "실시간 CPU·메모리·디스크·배터리 상태를 확인합니다.",
            arguments: ["status"],
            isMutating: false,
            requiresCleanup: false,
            permanentRemovalNote: nil,
            supportsDryRun: false
        ),
        MoleActionDescriptor(
            id: "history",
            title: "실행 기록",
            subtitle: "최근 Mole 정리·최적화 실행 기록을 확인합니다.",
            arguments: ["history"],
            isMutating: false,
            requiresCleanup: false,
            permanentRemovalNote: nil,
            supportsDryRun: false
        ),
        MoleActionDescriptor(
            id: "analyze-json",
            title: "디스크 사용량 요약 (JSON)",
            subtitle: "읽기 전용 디스크 사용량 요약을 JSON으로 출력합니다.",
            arguments: ["analyze", "--json"],
            isMutating: false,
            requiresCleanup: false,
            permanentRemovalNote: nil,
            supportsDryRun: false
        )
    ]

    private let managementActions: [MoleActionDescriptor] = [
        MoleActionDescriptor(
            id: "analyze",
            title: "대화형 디스크 분석",
            subtitle: "대화형 디스크 사용량 분석기를 엽니다(방향키/Enter, 삭제 기능 포함).",
            arguments: ["analyze"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "분석 화면 내에서 파일 삭제를 실행할 수 있어 정리 권한이 필요합니다.",
            supportsDryRun: false
        ),
        MoleActionDescriptor(
            id: "clean",
            title: "딥 클린 및 캐시 정리",
            subtitle: "사용자/브라우저/개발 캐시 및 로그를 정리합니다.",
            arguments: ["clean"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "선택된 캐시와 임시 파일이 영구 삭제됩니다(휴지통 이동 아님).",
            supportsDryRun: true
        ),
        MoleActionDescriptor(
            id: "uninstall",
            title: "앱 제거",
            subtitle: "앱 본체와 남은 설정·지원 파일을 찾아 제거합니다.",
            arguments: ["uninstall", "--keep-data"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "선택한 앱은 기본적으로 휴지통으로 이동되며(--keep-data 적용으로 앱 데이터 보존), 영구 삭제가 아닙니다.",
            supportsDryRun: true
        ),
        MoleActionDescriptor(
            id: "optimize",
            title: "시스템 최적화",
            subtitle: "시스템 캐시·인덱스·유지보수 작업을 실행합니다.",
            arguments: ["optimize"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "시스템 유지보수 과정에서 일부 캐시·임시 상태가 영구 정리될 수 있습니다.",
            supportsDryRun: true
        ),
        MoleActionDescriptor(
            id: "purge",
            title: "빌드 산출물 정리",
            subtitle: "node_modules, target, DerivedData 등 재생성 가능한 빌드 산출물을 정리합니다.",
            arguments: ["purge"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "선택한 프로젝트 빌드 산출물 폴더가 영구 삭제됩니다.",
            supportsDryRun: true
        ),
        MoleActionDescriptor(
            id: "installer",
            title: "설치 파일(.dmg/.pkg) 정리",
            subtitle: "다운로드 등에 남은 .dmg/.pkg 설치 파일을 찾아 정리합니다.",
            arguments: ["installer"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "선택한 설치 파일(.dmg/.pkg)이 영구 삭제됩니다.",
            supportsDryRun: true
        ),
        MoleActionDescriptor(
            id: "slim",
            title: "앱 슬리밍",
            subtitle: "지원되는 앱에서 불필요한 Intel 아키텍처 슬라이스를 제거해 용량을 줄입니다.",
            arguments: ["slim"],
            isMutating: true,
            requiresCleanup: true,
            permanentRemovalNote: "지원 앱에서 Intel 슬라이스를 제거하며 원본 앱은 휴지통에 보관됩니다. 앱 서명이 변경될 수 있습니다.",
            supportsDryRun: true
        )
    ]

    var body: some View {
        GroupBox("Mac 관리 및 정리 (Mole)") {
            VStack(alignment: .leading, spacing: 12) {
                Text("번들된 Mole CLI를 HanTool 내부 터미널에서 직접 실행합니다. 읽기 전용 미리보기(--dry-run)와 실제 실행이 분리되어 있으며, 자동 승인이나 sudo 없이 수동 확인 후 진행합니다.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if !isManagementAllowed {
                    Label("현재 Mac 관리 기능이 꺼져 있어 실행할 수 없습니다.", systemImage: "pause.circle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("상태·기록·디스크 분석 (읽기 전용)")
                        .font(.subheadline.bold())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(readOnlyActions) { action in
                            actionCard(action)
                        }
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("정리·제거·최적화 (수동 확인 필요)")
                        .font(.subheadline.bold())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 8)], alignment: .leading, spacing: 8) {
                        ForEach(managementActions) { action in
                            actionCard(action)
                        }
                    }
                }

                Divider()

                cliAndSkillBar
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .sheet(item: $activeSession) { session in
            MoleTerminalSheet(
                session: session,
                isAllowed: session.requiresCleanup ? (isManagementAllowed && isCleanupAllowed) : isManagementAllowed
            )
        }
        .alert(
            "실행 전 확인",
            isPresented: Binding(
                get: { pendingConfirmationAction != nil },
                set: { if !$0 { pendingConfirmationAction = nil } }
            ),
            presenting: pendingConfirmationAction
        ) { action in
            Button("취소", role: .cancel) {
                pendingConfirmationAction = nil
            }
            Button("직접 실행", role: .destructive) {
                let target = action
                pendingConfirmationAction = nil
                launch(title: target.title, arguments: target.arguments, requiresCleanup: target.requiresCleanup)
            }
            .disabled(action.requiresCleanup && !isCleanupAllowed)
        } message: { action in
            Text("\(action.title) 작업을 실행합니다.\n\(action.permanentRemovalNote ?? "변경 작업이 수행됩니다.")")
        }
    }

    @ViewBuilder
    private func actionCard(_ action: MoleActionDescriptor) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(action.title)
                .font(.callout.bold())
            Text(action.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let note = action.permanentRemovalNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let canLaunch = isManagementAllowed && (!action.requiresCleanup || isCleanupAllowed)
            HStack(spacing: 6) {
                if action.supportsDryRun {
                    Button("미리보기 (--dry-run)") {
                        launch(
                            title: "\(action.title) (미리보기)",
                            arguments: action.arguments + ["--dry-run"],
                            requiresCleanup: false
                        )
                    }
                    .buttonStyle(.bordered)
                    .disabled(!isManagementAllowed || activeSession != nil)
                }

                Button(action.isMutating ? "실행..." : "열기") {
                    if action.isMutating {
                        pendingConfirmationAction = action
                    } else {
                        launch(title: action.title, arguments: action.arguments, requiresCleanup: action.requiresCleanup)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canLaunch || activeSession != nil)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private var cliAndSkillBar: some View {
        HStack(spacing: 8) {
            Button("CLI 명령 복사") {
                let execPath = Bundle.main.executablePath ?? "/Applications/HanTool.app/Contents/MacOS/HanTool"
                copyToPasteboard("\(execPath) --mole status")
                copiedNotice = "CLI 경로를 복사했습니다."
            }
            .buttonStyle(.bordered)

            if let skillURL = Bundle.main.resourceURL?.appendingPathComponent("HanToolMacCare-SKILL.md") {
                Button("에이전트 가이드 경로 복사") {
                    copyToPasteboard(skillURL.path)
                    copiedNotice = "SKILL.md 경로를 복사했습니다."
                }
                .buttonStyle(.bordered)
            }

            if let copiedNotice {
                Text(copiedNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func launch(title: String, arguments: [String], requiresCleanup: Bool) {
        guard isManagementAllowed, (!requiresCleanup || isCleanupAllowed), activeSession == nil else { return }
        let summary = "mole " + arguments.joined(separator: " ")
        activeSession = MoleTerminalSession(
            title: title,
            commandSummary: summary,
            fixedArguments: arguments,
            requiresCleanup: requiresCleanup
        )
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }
}
