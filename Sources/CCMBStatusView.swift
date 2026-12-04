import AppKit
import HTTCCMB
import SwiftUI
import HTTThemeCore

public struct CCMBStatusView: View {
    @ObservedObject private var integration = CCMBIntegration.shared
    private let onOpenSettings: () -> Void

    public init(onOpenSettings: @escaping () -> Void) {
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            contentView
        }
        .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
        .background(.httPaper)
    }

    @ViewBuilder
    private var headerView: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("서버 현황")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.primary)
                Text("놀이터 서버(NAS) 및 Mac 환경의 AI 사용량·연결 상태를 확인합니다.")
                    .font(.system(size: 11))
                    .foregroundStyle(.httMuted)
            }

            Spacer()

            if !integration.isEnabled {
                Text("모니터링 꺼짐")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.httMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.httSurface2)
                    .cornerRadius(6)
            } else if isNASUnconfigured {
                Text("놀이터(NAS) · 주소 미설정")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.httWarn)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.httSurface2)
                    .cornerRadius(6)
            } else {
                HStack(spacing: 6) {
                    Text(sourceTitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.httMuted)
                    if let statusText = connectionStatusText {
                        Text("· \(statusText)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(connectionStatusColor)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.httSurface2)
                .cornerRadius(6)
            }

            Button {
                integration.showDashboard()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "macwindow.on.rectangle")
                    Text("대시보드 패널")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!integration.isEnabled)

            Button {
                if integration.dataSource == CCMBIntegration.sourceNAS {
                    integration.checkConnection()
                } else {
                    integration.restartRuntime()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.clockwise")
                    Text("상태 새로고침")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(!integration.isEnabled)

            Button {
                onOpenSettings()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape")
                    Text("설정")
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(.httCard)
    }

    private var isNASUnconfigured: Bool {
        integration.dataSource == CCMBIntegration.sourceNAS &&
        integration.serverTarget.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sourceTitle: String {
        if integration.dataSource == CCMBIntegration.sourceNAS {
            return "놀이터(NAS)"
        } else if integration.dataSource == CCMBIntegration.sourceLocalMac {
            return "로컬 Mac"
        }
        return integration.dataSource
    }

    private var connectionStatusText: String? {
        guard integration.dataSource == CCMBIntegration.sourceNAS else { return nil }
        switch integration.connectionState {
        case .idle:
            return nil
        case .checking:
            return "연결 확인 중"
        case .connected(let authenticated, _):
            return authenticated ? "연결됨" : "인증 필요"
        case .failed(let message):
            return "연결 실패: \(message)"
        }
    }

    private var connectionStatusColor: HTTStyle {
        switch integration.connectionState {
        case .idle, .checking:
            return HTTStyle(.muted)
        case .connected(let authenticated, _):
            return authenticated ? HTTStyle(.success) : HTTStyle(.warn)
        case .failed:
            return HTTStyle(.danger)
        }
    }

    @ViewBuilder
    private var contentView: some View {
        if !integration.isEnabled {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "server.rack")
                    .font(.system(size: 32))
                    .foregroundStyle(.httMuted)
                Text("서버 현황 모니터링이 꺼져 있습니다.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.httMuted)
                Button("서버 현황 설정") {
                    onOpenSettings()
                }
                .controlSize(.regular)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else if isNASUnconfigured {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "network.slash")
                    .font(.system(size: 32))
                    .foregroundStyle(.httMuted)
                Text("놀이터(NAS) 대상 서버 주소가 설정되지 않았습니다.")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.httMuted)
                Button("서버 현황 설정") {
                    onOpenSettings()
                }
                .controlSize(.regular)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else {
            VStack(spacing: 0) {
                // 빠른 상태 요약 카드 행 (3초 안에 읽힘)
                HStack(spacing: 12) {
                    summaryCard(
                        title: "연결 대상",
                        value: sourceTitle,
                        subtitle: integration.dataSource == CCMBIntegration.sourceNAS
                            ? (integration.serverTarget.isEmpty ? "주소 미설정" : integration.serverTarget)
                            : "현재 Mac 로컬 수집",
                        icon: integration.dataSource == CCMBIntegration.sourceNAS ? "server.rack" : "desktopcomputer",
                        statusColor: .httMuted
                    )

                    summaryCard(
                        title: "세션 인증 상태",
                        value: connectionStatusText ?? (integration.isEnabled ? "정상 작동 중" : "정지"),
                        subtitle: integration.dataSource == CCMBIntegration.sourceNAS ? "HTTPS API 세션" : "시스템 런타임",
                        icon: "lock.shield",
                        statusColor: connectionStatusColor
                    )

                    summaryCard(
                        title: "갱신 상태",
                        value: integration.isRunning ? "자동 수집 중" : "대기 중",
                        subtitle: "메뉴 막대: \(integration.showMenuBar ? "표시 켜짐" : "숨김")",
                        icon: "arrow.triangle.2.circlepath",
                        statusColor: integration.isRunning ? HTTStyle(.success) : HTTStyle(.warn)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 6)

                Divider()

                ScrollView([.horizontal, .vertical]) {
                    InlineStatusRepresentable()
                        .id("\(integration.isEnabled)-\(integration.dataSource)-\(integration.serverTarget)-\(integration.runtimeGeneration)")
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
    }

    private func summaryCard(title: String, value: String, subtitle: String, icon: String, statusColor: HTTStyle) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(statusColor)
                .frame(width: 28, height: 28)
                .background(.httSurface2)
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.httMuted)
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.httMuted)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.httSurface)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }
}

private struct InlineStatusRepresentable: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        if let statusView = HTTCCMBRuntime.makeInlineStatusView() {
            return statusView
        }
        let fallback = NSTextField(labelWithString: "아직 확인되지 않음/갱신 중")
        fallback.font = .systemFont(ofSize: 13, weight: .medium)
        fallback.alignment = .center
        fallback.textColor = .htt(HTTThemeSnapshot.ccmb.muted)
        return fallback
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Updates are triggered through AppDelegate updateSplitPanel notifications.
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        let width = size.width > 0 ? size.width : (proposal.width ?? 320)
        let height = size.height > 0 ? size.height : (proposal.height ?? 120)
        return CGSize(width: width, height: height)
    }
}
